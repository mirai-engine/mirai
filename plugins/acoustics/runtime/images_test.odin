package acoustics

import "core:math"
import "core:testing"
import "mirai:core"
import mixer "mirai:audio"
import audio "mirai:engine/audio"

// The inside of a box about the origin as a world: each of its six faces a body (entity 1 to 6: -x, +x, -y, +y, -z,
// +z). With a doorway, its +z face has a hole between door_min and door_max (x and y); with an obstacle, a box
// between obstacle_min and obstacle_max stands inside (entity 8).
@(private="file")
Room :: struct {
    half:[3]f32,
    doorway:bool,
    door_min,door_max:[2]f32,
    obstacle:bool,
    obstacle_min,obstacle_max:[3]f32,
}

@(private="file")
room_probe :: proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:core.Entity,mask:u32) -> (hit:core.World_Hit,found:bool) {
    r:=(^Room)(user)
    best:=max(f32)
    for axis in 0..<3 {
        d:=direction[axis]
        if d==0 {continue}
        t:=((r.half[axis] if d>0 else -r.half[axis])-origin[axis])/d
        face:=axis*2+(1 if d>0 else 0)
        if t<0 || t>=best || core.entity_make(face+1,1)==ignore {continue}
        p:=origin+direction*t
        if r.doorway && face==5 && p.x>r.door_min.x && p.x<r.door_max.x && p.y>r.door_min.y && p.y<r.door_max.y {continue}
        best,found=t,true
        hit={distance=t,point=p,entity=core.entity_make(face+1,1)}
        hit.normal[axis]=-1 if d>0 else 1
    }
    if r.obstacle && core.entity_make(8,1)!=ignore {
        // Slabs: where the ray is inside all three.
        near,far:=f32(0),max(f32)
        normal:[3]f32
        inside:=true
        for axis in 0..<3 {
            if direction[axis]==0 {
                inside&&=origin[axis]>r.obstacle_min[axis] && origin[axis]<r.obstacle_max[axis]
                continue
            }
            a:=(r.obstacle_min[axis]-origin[axis])/direction[axis]
            b:=(r.obstacle_max[axis]-origin[axis])/direction[axis]
            sign:=f32(-1)
            if a>b {a,b=b,a;sign=1}
            if a>near {near=a;normal={};normal[axis]=sign}
            far=min(far,b)
        }
        if inside && near<=far && near<best {
            best,found=near,true
            hit={distance=near,point=origin+direction*near,normal=normal,entity=core.entity_make(8,1)}
        }
    }
    if !found || hit.distance>length {return {},false}
    return
}

@(private="file") ABSORPTION :: [BANDS]f32{0.19,0.36,0.51} // walls that give back 0.9, 0.8 and 0.7 of the pressure
@(private="file")
walls :: proc(user:rawptr,body:core.Entity) -> Surface {return {absorption=ABSORPTION}}

@(private="file") HALF :: [3]f32{3,1.5,2}
@(private="file") LISTENER :: [3]f32{1,0.2,-0.5}
@(private="file") SOURCE :: [3]f32{-1.2,-0.3,0.8}

// The planes of a room as rays from the listener find them.
@(private="file")
room_planes :: proc(t:^testing.T,room:^Room) -> (planes:Reflectors) {
    echogram:=new(Echogram)
    defer free(echogram)
    trace(echogram,{user=room,probe=room_probe},{origin=LISTENER,receiver=LISTENER,detector=0.5,speed=343,seconds=0.1,floor=1e-6,seed=3,count=256},walls,nil,&planes)
    return
}

// Where the box mirrors a source by n walls along each axis: the lattice of Allen and Berkley 1979 (their eqs. 6,
// 7): x + 4 h k for n = 2k, and 2 h - x + 4 h k, reflected, for n = 2k + 1.
@(private="file")
lattice :: proc(source,half:[3]f32,n:[3]int) -> (p:[3]f32) {
    for axis in 0..<3 {
        k:=n[axis]
        if k%2==0 {
            p[axis]=source[axis]+2*half[axis]*f32(k)
        } else {
            p[axis]=2*half[axis]*f32(k)-source[axis]
        }
    }
    return
}

// The walls the rays find are the nodes of the scattering network of the mixer: each where the listener's own
// reflection meets it, the foot of the perpendicular from the listener, with what the wall absorbs.
@(test)
the_walls_of_a_box_are_its_scattering_nodes :: proc(t:^testing.T) {
    room:=Room{half=HALF}
    planes:=room_planes(t,&room)
    nodes:=reflectors_nodes(&planes,LISTENER)
    testing.expect_value(t,nodes.count,6)
    half,listener,absorption:=HALF,LISTENER,ABSORPTION
    for at,k in nodes.at[:nodes.count] {
        // The foot of each wall: along one axis, as far as that wall is from the listener.
        found:=false
        for axis in 0..<3 {
            for sign in ([2]f32{-1,1}) {
                want:[3]f32
                want[axis]=sign*half[axis]-listener[axis]
                d:=at-want
                found||=d.x*d.x+d.y*d.y+d.z*d.z<1e-6
            }
        }
        testing.expectf(t,found,"node %d at %v",k,at)
        for a,b in nodes.absorption[k] {testing.expectf(t,abs(a-absorption[b])<1e-6,"node %d absorbs %v",k,nodes.absorption[k])}
    }
}

// The rays from the listener find the six walls of a box and nothing else, their normals inward.
@(test)
the_rays_find_the_walls_of_a_box :: proc(t:^testing.T) {
    room:=Room{half=HALF}
    planes:=room_planes(t,&room)
    testing.expect_value(t,planes.count,6)
    half:=HALF
    for p in planes.planes[:planes.count] {
        axis:=0
        for a in 0..<3 {if abs(p.normal[a])>0.5 {axis=a}}
        testing.expectf(t,abs(abs(p.normal[axis])-1)<1e-6 && abs(p.offset+half[axis])<1e-4 && p.hits>0,"%v",p)
    }
}

// In a box room every point of the lattice of images within two reflections is audible from any point inside, and
// by exactly one of the orders of its walls (Vorländer 2008, 11.3.3, footnote 52): 6 images of the first order and
// 18 of the second, each where the lattice puts it, giving back 0.9, 0.8 and 0.7 of each band at each wall, its
// path leaving the source toward its first wall (a unit vector; one of the first order toward the wall it mirrors in).
@(test)
a_box_room_has_one_image_for_each_point_of_its_lattice :: proc(t:^testing.T) {
    room:=Room{half=HALF}
    planes:=room_planes(t,&room)
    images:=new([IMAGES_TRIED]Image)
    defer free(images)
    count:=images_find({user=&room,probe=room_probe},&planes,{listener=LISTENER,source=SOURCE,order=2},walls,nil,images)
    testing.expect_value(t,count,24)
    found:=make([]bool,count,context.temp_allocator)
    for nx in -2..=2 do for ny in -2..=2 do for nz in -2..=2 {
        order:=abs(nx)+abs(ny)+abs(nz)
        if order==0 || order>2 {continue}
        want:=lattice(SOURCE,HALF,{nx,ny,nz})
        matches:=0
        for image,i in images[:count] {
            d:=image.reflection.position-want
            if d.x*d.x+d.y*d.y+d.z*d.z>1e-6 {continue}
            matches+=1
            found[i]=true
            leaves:=image.reflection.leaves
            testing.expectf(t,abs(leaves.x*leaves.x+leaves.y*leaves.y+leaves.z*leaves.z-1)<1e-4,"%v leaves %v",want,leaves)
            if order==1 {
                n:=[3]int{nx,ny,nz}
                for axis in 0..<3 {if n[axis]!=0 {testing.expectf(t,f32(n[axis])*leaves[axis]>0,"%v leaves %v, not toward its wall",want,leaves)}}
            }
            absorption:=ABSORPTION
            for band in 0..<BANDS {
                r:=math.pow(math.sqrt(1-absorption[band]),f32(order))
                testing.expectf(t,abs(image.reflection.reflectance[band]-r)<1e-5,"%v: band %d gives back %v, not %v",want,band,image.reflection.reflectance[band],r)
            }
        }
        testing.expectf(t,matches==1,"the image at %v (%d %d %d) is found %d times",want,nx,ny,nz,matches)
    }
    for f,i in found {testing.expectf(t,f,"image %v is none of the lattice",images[i])}
    once:=images_find({user=&room,probe=room_probe},&planes,{listener=LISTENER,source=SOURCE,order=1},walls,nil,images)
    testing.expect_value(t,once,6)
}

// Where the path of an image crosses the plane of a wall in its doorway it meets no wall: that image is not heard.
// Moved so that it crosses the wall beside the doorway, it is.
@(test)
a_doorway_reflects_nothing :: proc(t:^testing.T) {
    room:=Room{half=HALF,doorway=true,door_min={-0.5,-1.5},door_max={0.5,0.6}}
    planes:=room_planes(t,&room)
    images:=new([IMAGES_TRIED]Image)
    defer free(images)
    listener,source:=[3]f32{0,0,0},[3]f32{0,0,1}
    door:=lattice(source,HALF,{0,0,1})
    heard :: proc(images:[]Image,at:[3]f32) -> bool {
        for image in images {
            d:=image.reflection.position-at
            if d.x*d.x+d.y*d.y+d.z*d.z<1e-6 {return true}
        }
        return false
    }
    count:=images_find({user=&room,probe=room_probe},&planes,{listener=listener,source=source,order=1},walls,nil,images)
    testing.expect(t,!heard(images[:count],door),"through the doorway")
    testing.expect_value(t,count,5)
    listener,source={1.5,0,0},{1.5,0,1}
    count=images_find({user=&room,probe=room_probe},&planes,{listener=listener,source=source,order=1},walls,nil,images)
    testing.expect(t,heard(images[:count],lattice(source,HALF,{0,0,1})),"beside the doorway")
}

// What stands in the way of the path of an image hides it: a box between the floor and the source hides the image
// in the floor, and only it.
@(test)
what_stands_in_the_way_hides_an_image :: proc(t:^testing.T) {
    room:=Room{half=HALF}
    planes:=room_planes(t,&room)
    images:=new([IMAGES_TRIED]Image)
    defer free(images)
    listener,source:=[3]f32{0,0,0},[3]f32{2,0,0}
    open:=images_find({user=&room,probe=room_probe},&planes,{listener=listener,source=source,order=1},walls,nil,images)
    testing.expect_value(t,open,6)
    // The floor reflects at (1, -1.5, 0); the box stands on the path from there up to the source.
    room.obstacle,room.obstacle_min,room.obstacle_max=true,{1.3,-1.1,-0.2},{1.5,-0.7,0.2}
    count:=images_find({user=&room,probe=room_probe},&planes,{listener=listener,source=source,order=1},walls,nil,images)
    testing.expect_value(t,count,5)
    floor:=lattice(source,HALF,{0,-1,0})
    for image in images[:count] {
        d:=image.reflection.position-floor
        testing.expectf(t,d.x*d.x+d.y*d.y+d.z*d.z>1e-6,"the floor's image is heard past the box")
    }
}

// An image a source had keeps its slot; a new one takes the first free; the slots between hold silence. The same
// images again change nothing.
@(test)
images_keep_their_slots :: proc(t:^testing.T) {
    image :: proc(key:u32) -> Image {return {reflection={position={f32(key),0,0},reflectance={1,1,1}},key=key}}
    entry:audio.Reflecting_Source
    testing.expect(t,slots_assign(&entry,{image(1),image(2),image(3)}))
    testing.expect(t,entry.count==3 && entry.keys[0]==1 && entry.keys[1]==2 && entry.keys[2]==3)
    testing.expect(t,slots_assign(&entry,{image(2),image(4)}))
    testing.expect(t,entry.count==2 && entry.keys[0]==4 && entry.keys[1]==2,"the new one takes the slot of the one gone")
    testing.expect(t,slots_assign(&entry,{image(2)}))
    testing.expect(t,entry.count==2 && entry.keys[0]==0 && entry.images[0]=={} && entry.keys[1]==2,"silence before it")
    testing.expect(t,!slots_assign(&entry,{image(2)}))
    many:[mixer.REFLECTIONS_MAX+4]Image
    for &m,i in many {m=image(u32(i+10));m.strength=f32(i)}
    kept:=images_strongest(many[:])
    testing.expect_value(t,len(kept),mixer.REFLECTIONS_MAX)
    for m,i in kept {testing.expectf(t,m.key==u32(i+14),"%d: %v",i,m.key)}
}

// The sources heard with their reflections are the nearest to their listener: as many as asked, nearest first,
// whatever order they come in.
@(test)
the_nearest_sources_are_reflected :: proc(t:^testing.T) {
    distances:=[?]f32{7,2,9,1,5,3,8}
    kept:=0
    candidates:[3]Candidate
    for d,i in distances {kept=candidate_keep(candidates[:],kept,{e=core.entity_make(i+1,1),distance=d})}
    testing.expect_value(t,kept,3)
    testing.expectf(t,candidates[0].distance==1 && candidates[1].distance==2 && candidates[2].distance==3,"%v",candidates)
    testing.expect_value(t,candidate_keep(candidates[:0],0,{distance=1}),0)
}
