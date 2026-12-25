package acoustics

import "core:slice"
import "core:strconv"
import "core:strings"
import "mirai:core"

// A room of planar polygons read from a test file, one polygon a line: its group, its material, its corner count and
// its corners, x y z in meters. The rays find its planes through a bounding volume hierarchy.

Polygon_Plane :: struct {
    material:int,   // index into the names the room was read with
    normal:[3]f32,
    offset:f32,
    axis:int,       // the axis left out to see the polygon flat
    flat:[][2]f32,  // its corners on the other two
    lo,hi:[3]f32,   // the box about it
}

// A node is a leaf of order[first:first+count] when count > 0, else the parent of left and right.
Polygon_Node :: struct {lo,hi:[3]f32,first,count,left,right:int}

Polygon_Room :: struct {
    planes:[dynamic]Polygon_Plane,
    surfaces:[]Surface, // of each plane, by its entity index - 1
    nodes:[dynamic]Polygon_Node,
    order:[]int,
}

@(private="file") POLYGON_LEAF :: 4
// m the boxes of the planes reach past them, as a flat plane has a box of no thickness.
@(private="file") POLYGON_SLACK :: f32(1e-3)

@(private="file")
polygon_build :: proc(room:^Polygon_Room,first,count:int) -> int {
    node:=Polygon_Node{lo=max(f32),hi=min(f32),first=first}
    for i in room.order[first:first+count] {
        node.lo={min(node.lo.x,room.planes[i].lo.x),min(node.lo.y,room.planes[i].lo.y),min(node.lo.z,room.planes[i].lo.z)}
        node.hi={max(node.hi.x,room.planes[i].hi.x),max(node.hi.y,room.planes[i].hi.y),max(node.hi.z,room.planes[i].hi.z)}
    }
    at:=len(room.nodes)
    append(&room.nodes,node)
    if count<=POLYGON_LEAF {
        room.nodes[at].count=count
        return at
    }
    size:=node.hi-node.lo
    axis:=0 if size.x>=size.y && size.x>=size.z else (1 if size.y>=size.z else 2)
    Key :: struct {room:^Polygon_Room,axis:int}
    key:=Key{room,axis}
    context.user_ptr=&key
    slice.sort_by(room.order[first:first+count],proc(a,b:int) -> bool {
        k:=(^Key)(context.user_ptr)
        pa,pb:=k.room.planes[a],k.room.planes[b]
        return pa.lo[k.axis]+pa.hi[k.axis]<pb.lo[k.axis]+pb.hi[k.axis]
    })
    half:=count/2
    left:=polygon_build(room,first,half)
    right:=polygon_build(room,first+half,count-half)
    room.nodes[at].left,room.nodes[at].right=left,right
    return at
}

// The polygons of text whose group is "all" or the one given; names are the materials, in the order of their index.
polygon_room :: proc(text:string,group:string,names:[]string) -> (room:Polygon_Room) {
    text:=text
    for line in strings.split_lines_iterator(&text) {
        if len(line)==0 || line[0]=='#' {continue}
        fields:=strings.fields(line,context.temp_allocator)
        if fields[0]!="all" && fields[0]!=group {continue}
        material,found:=slice.linear_search(names,fields[1])
        if !found {panic(fields[1])}
        n,_:=strconv.parse_int(fields[2])
        corners:=make([][3]f32,n,context.temp_allocator)
        for &c,i in corners {
            for axis in 0..<3 {
                v,_:=strconv.parse_f32(fields[3+3*i+axis])
                c[axis]=v
            }
        }
        // Newell's normal, good for any planar polygon whatever its winding and concavity.
        normal:[3]f32
        middle:[3]f32
        for c,i in corners {
            d:=corners[(i+1)%n]
            normal+={(c.y-d.y)*(c.z+d.z),(c.z-d.z)*(c.x+d.x),(c.x-d.x)*(c.y+d.y)}
            middle+=c/f32(n)
        }
        normal=normalize3(normal)
        axis:=0
        for k in 1..<3 {if abs(normal[k])>abs(normal[axis]) {axis=k}}
        flat:=make([][2]f32,n)
        for c,i in corners {flat[i]={c[(axis+1)%3],c[(axis+2)%3]}}
        lo,hi:=corners[0],corners[0]
        for c in corners {
            lo={min(lo.x,c.x),min(lo.y,c.y),min(lo.z,c.z)}
            hi={max(hi.x,c.x),max(hi.y,c.y),max(hi.z,c.z)}
        }
        append(&room.planes,Polygon_Plane{material,normal,dot3(normal,middle),axis,flat,lo-POLYGON_SLACK,hi+POLYGON_SLACK})
    }
    room.surfaces=make([]Surface,len(room.planes))
    room.order=make([]int,len(room.planes))
    for &o,i in room.order {o=i}
    polygon_build(&room,0,len(room.planes))
    return
}

polygon_room_free :: proc(room:^Polygon_Room) {
    for p in room.planes {delete(p.flat)}
    delete(room.planes)
    delete(room.surfaces)
    delete(room.nodes)
    delete(room.order)
}

// Its planes and nodes were checked as the room was built.
polygon_probe :: proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:core.Entity,mask:u32) -> (hit:core.World_Hit,found:bool) #no_bounds_check {
    room:=(^Polygon_Room)(user)
    best:=length
    inverse:=[3]f32{1/direction.x,1/direction.y,1/direction.z}
    stack:[64]int
    top:=1
    for top>0 {
        top-=1
        node:=room.nodes[stack[top]]
        // The slabs of its box: the ray crosses it between near and far.
        a,b:=(node.lo-origin)*inverse,(node.hi-origin)*inverse
        near:=max(min(a.x,b.x),min(a.y,b.y),min(a.z,b.z),0)
        far:=min(max(a.x,b.x),max(a.y,b.y),max(a.z,b.z),best)
        if !(near<=far) {continue}
        if node.count==0 {
            stack[top],stack[top+1]=node.left,node.right
            top+=2
            continue
        }
        for i in room.order[node.first:node.first+node.count] {
            p:=&room.planes[i]
            entity:=core.entity_make(i+1,1)
            if entity==ignore {continue}
            across:=dot3(p.normal,direction)
            if abs(across)<1e-8 {continue}
            t:=(p.offset-dot3(p.normal,origin))/across
            if !(t>=0) || t>best {continue}
            at:=origin+direction*t
            u,v:=at[(p.axis+1)%3],at[(p.axis+2)%3]
            // Even-odd: inside when a line from the point crosses its edges an odd number of times.
            inside:=false
            for e,k in p.flat {
                f:=p.flat[(k+1)%len(p.flat)]
                if (e.y>v)!=(f.y>v) && u<e.x+(v-e.y)*(f.x-e.x)/(f.y-e.y) {inside=!inside}
            }
            if !inside {continue}
            best=t
            hit={point=at,normal=p.normal,distance=t,entity=entity}
            found=true
        }
    }
    return
}

polygon_surface :: proc(user:rawptr,body:core.Entity) -> Surface {
    room:=(^Polygon_Room)(user)
    return room.surfaces[core.entity_index(body)-1]
}

// The surfaces of the planes in three octaves from first, in the three bands, from the absorption and scattering of
// each material per octave; the scattering, one for all bands, that of the middle one.
polygon_room_octaves :: proc(room:^Polygon_Room,first:int,absorption,scattering:[][6]f32) {
    for p,i in room.planes {
        for b in 0..<BANDS {room.surfaces[i].absorption[b]=absorption[p.material][first+b]}
        room.surfaces[i].scattering=scattering[p.material][first+1]
    }
}
