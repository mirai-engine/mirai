package mirai_physics

import cmath "core:math"
import "core:mem"
import "mirai:std/base"
import "mirai:std/spatial"
import math "mirai:std/math"

// Static surface held as distances: negative is solid, and it collides from the air. Its triangles are
// those of its cells, each split in the six tetrahedra around its diagonal from the lowest corner, as
// geom.isosurface makes them, and are made where something asks: nothing is kept of them. Sample p of
// cells stands at p*cell. One more sample around them tells how the surface goes on past its sides, so
// grids side by side that hold the same distances there meet as one.
Sdf_Grid :: struct {
    cells:[3]int,
    counts:[3]int,      // blocks along each axis, over samples -1 to cells+1
    low,high:[3]int,    // the cells its surface crosses are within them, inclusive
    cell:Vec3,          // m; a negative axis mirrors
    aabb:Aabb,
    directory:[]i32,    // by place: its block, SDF_AIR or SDF_SOLID
    blocks:[]Sdf_Block, // those a cell the surface crosses reads, alone
    allocator:mem.Allocator,
    share:^Geometry_Share, // nil while one holds it
}
SDF_BLOCK :: 16 // samples a side
SDF_PART :: 4   // cells a side of what a bit of Sdf_Block.cuts tells
Sdf_Block :: struct {
    values:[SDF_BLOCK*SDF_BLOCK*SDF_BLOCK]i16, // of SDF_ONE a cell; 0 is on the surface, as air
    cuts:u64, // a bit by part of the cells whose lowest sample is here: the surface crosses one, also between this block and the next
}
@(private) SDF_AIR :: i32(-1)
@(private) SDF_SOLID :: i32(-2)
// How far the distances reach, in cells: i16 over it holds them to an eight thousandth of a cell.
SDF_BAND :: 4
@(private) SDF_ONE :: f32(max(i16))/SDF_BAND
// Nearer than this (a thousandth of a cell) the surface passes through the sample: no sliver is left beside it.
@(private) SDF_SNAP :: 8

Sdf_Desc :: struct {
    cells:[3]int,
    first,extent:[3]int, // the samples values holds, from first: x, then y, then z. Past them there is air
    values:[]f32,        // distances in units of unit
    unit:f32,            // m, a cell
    cell:Vec3,
}

@(private)
sdf_value :: #force_inline proc "contextless" (value,scale:f32) -> i16 {
    steps:=i32(clamp(value*scale,-f32(max(i16)),f32(max(i16))))
    return abs(steps)<=SDF_SNAP?0:i16(steps)
}

// Builds a grid outside any world, on any thread. False for a description that is not valid or without
// memory; a grid no cell of which the surface crosses has no blocks, and no shape is made of it.
sdf_build :: proc(g:^Sdf_Grid,desc:Sdf_Desc,allocator:mem.Allocator) -> (ok:bool) {
    g^={}
    count:=1
    for axis in 0..<3 {
        if desc.cells[axis]<1 || desc.cells[axis]>1<<10 || desc.extent[axis]<1 || desc.extent[axis]>max(int)/count || abs(desc.first[axis])>1<<20 {return false}
        count*=desc.extent[axis]
    }
    if len(desc.values)!=count || !(desc.unit>0) || !finite(desc.unit) || !sdf_scale_valid(desc.cell) {return false}
    rest:f32
    for value in desc.values {rest+=value-value}
    if rest!=0 {return false}
    g.cells,g.counts,g.cell,g.allocator=desc.cells,(desc.cells+3+SDF_BLOCK-1)/SDF_BLOCK,desc.cell,allocator
    g.low,g.high=desc.cells,{-1,-1,-1}
    places:=g.counts.x*g.counts.y*g.counts.z
    error:mem.Allocator_Error
    if g.directory,error=make([]i32,places,allocator);error!=nil {return false}
    defer if !ok {sdf_release(g,allocator)}
    cuts,no_cuts:=make([]u64,places,allocator)
    if no_cuts!=nil {return false}
    defer delete(cuts,allocator)
    // The samples x to x+SDF_BLOCK of a row that are solid, as bits: what sdf_value makes negative.
    solid :: #force_inline proc "contextless" (desc:^Sdf_Desc,scale:f32,x,y,z:int) -> (bits:u32) #no_bounds_check {
        q:=[2]int{y,z}-desc.first.yz
        if q.x<0 || q.y<0 || q.x>=desc.extent.y || q.y>=desc.extent.z {return}
        row:=desc.extent.x*(q.x+desc.extent.y*q.y)-desc.first.x
        for at in max(x,desc.first.x)..=min(x+SDF_BLOCK,desc.first.x+desc.extent.x-1) {
            bits|=u32(desc.values[row+at]*scale<=-(SDF_SNAP+1))<<uint(at-x)
        }
        return
    }
    desc:=desc
    scale:=SDF_ONE/desc.unit
    KEPT :: max(i32)
    kept:=0
    for bz in 0..<g.counts.z {for by in 0..<g.counts.y {for bx in 0..<g.counts.x {
        place:=bx+g.counts.x*(by+g.counts.y*bz)
        from:=[3]int{bx,by,bz}*SDF_BLOCK-1
        rows:[SDF_BLOCK+1][SDF_BLOCK+1]u32=---
        either,both:=u32(0),max(u32)
        for z in 0..=SDF_BLOCK {for y in 0..=SDF_BLOCK {
            row:=solid(&desc,scale,from.x,from.y+y,from.z+z)
            rows[z][y]=row
            either|=row
            both&=row
        }}
        if g.directory[place]!=KEPT {g.directory[place]=rows[0][0]&1!=0?SDF_SOLID:SDF_AIR}
        if either==0 || both==1<<(SDF_BLOCK+1)-1 {continue}
        // The cells one past each side too: they tell how the edges on it go on.
        within:=u32(1)<<uint(clamp(g.cells.x+1-from.x,0,SDF_BLOCK))-1
        for z in 0..<min(SDF_BLOCK,g.cells.z+1-from.z) {for y in 0..<min(SDF_BLOCK,g.cells.y+1-from.y) {
            some:=rows[z][y]|rows[z][y+1]|rows[z+1][y]|rows[z+1][y+1]
            all:=rows[z][y]&rows[z][y+1]&rows[z+1][y]&rows[z+1][y+1]
            crossed:=(some|some>>1)&~(all&(all>>1))&within
            if crossed==0 {continue}
            // Every block its corners are in.
            for corner in 0..<8 {
                on:=[3]int{corner&1,corner>>1&1,corner>>2}
                if on.x==1 && crossed>>(SDF_BLOCK-1)==0 || on.y==1 && y<SDF_BLOCK-1 || on.z==1 && z<SDF_BLOCK-1 {continue}
                q:=[3]int{bx,by,bz}+on
                if q.x>=g.counts.x || q.y>=g.counts.y || q.z>=g.counts.z {continue}
                other:=&g.directory[q.x+g.counts.x*(q.y+g.counts.y*q.z)]
                if other^!=KEPT {other^=KEPT;kept+=1}
            }
            at:=from+{0,y,z}
            if at.y<0 || at.z<0 || at.y>=g.cells.y || at.z>=g.cells.z {continue}
            for x in 0..<SDF_BLOCK {
                if crossed>>uint(x)&1==0 || at.x+x<0 || at.x+x>=g.cells.x {continue}
                cuts[place]|=1<<uint(x/SDF_PART+SDF_PART*(y/SDF_PART+SDF_PART*(z/SDF_PART)))
                for axis in 0..<3 {
                    c:=at[axis]+(axis==0?x:0)
                    g.low[axis],g.high[axis]=min(g.low[axis],c),max(g.high[axis],c)
                }
            }
        }}
    }}}
    if g.high.x<0 {
        delete(g.directory,allocator)
        g^={}
        return true
    }
    if g.blocks,error=make([]Sdf_Block,kept,allocator);error!=nil {return false}
    next:=0
    for &entry,place in g.directory {
        if entry!=KEPT {continue}
        entry=i32(next)
        block:=&g.blocks[next]
        next+=1
        block.cuts=cuts[place]
        from:=[3]int{place%g.counts.x,place/g.counts.x%g.counts.y,place/(g.counts.x*g.counts.y)}*SDF_BLOCK-1-desc.first
        for &value,k in block.values {
            q:=from+{k%SDF_BLOCK,k/SDF_BLOCK%SDF_BLOCK,k/(SDF_BLOCK*SDF_BLOCK)}
            inside:=q.x>=0 && q.y>=0 && q.z>=0 && q.x<desc.extent.x && q.y<desc.extent.y && q.z<desc.extent.z
            value=inside?sdf_value(desc.values[q.x+desc.extent.x*(q.y+desc.extent.y*q.z)],scale):max(i16)
        }
    }
    g.aabb=sdf_box(g,g.low,g.high-g.low+1)
    return true
}

@(private)
sdf_scale_valid :: proc "contextless" (cell:Vec3) -> bool {return finite(cell) && cell.x!=0 && cell.y!=0 && cell.z!=0}

// The box of size cells from cell from on.
@(private)
sdf_box :: #force_inline proc "contextless" (g:^Sdf_Grid,from,size:[3]int) -> Aabb {
    a:=Vec3{f32(from.x),f32(from.y),f32(from.z)}*g.cell
    b:=Vec3{f32(from.x+size.x),f32(from.y+size.y),f32(from.z+size.z)}*g.cell
    return {vmin(a,b),vmax(a,b)}
}

// A holder of what sdf_build made lets go of it; the last frees it. allocator: the one it was built
// with, for a grid never held twice.
sdf_release :: proc(g:^Sdf_Grid,allocator:mem.Allocator) {
    if a,last:=share_release(&g.share,allocator);last {delete(g.directory,a);delete(g.blocks,a)}
    g^={}
}

// One more holder of a grid, to give back with sdf_release. False without memory to count them.
sdf_hold :: proc(g:^Sdf_Grid) -> (held:Sdf_Grid,ok:bool) {
    if !share_hold(&g.share,g.allocator) {return}
    return g^,true
}

// Registers a built grid with its cells scaled, held with its source: nothing is computed or copied.
volume_create_held :: proc(w:^World,source:^Sdf_Grid,scale:Vec3) -> (Volume_Handle,bool) {
    if len(source.blocks)==0 || !sdf_scale_valid(source.cell*scale) {return {},false}
    for &slot,index in w.volumes {
        if slot.generation&1!=0 {continue}
        held,ok:=sdf_hold(source)
        if !ok {return {},false}
        held.cell*=scale
        held.aabb=sdf_box(&held,held.low,held.high-held.low+1)
        slot.grid=held
        slot.generation+=1
        slot.refs=0
        return Volume_Handle(base.handle_make(u32(index),slot.generation)),true
    }
    w.stats.geometry_capacity_exhausted+=1
    return {},false
}

// Fails while a shape uses the volume.
volume_destroy :: proc(w:^World,h:Volume_Handle) -> bool {
    slot,_:=volume_slot(w,h)
    if slot==nil || slot.refs>0 {return false}
    sdf_release(&slot.grid,w.allocator)
    slot.generation+=1
    return true
}

volume_geometry :: proc(w:^World,h:Volume_Handle) -> ^Sdf_Grid {
    slot,_:=volume_slot(w,h)
    return slot!=nil?&slot.grid:nil
}

// The distance of a sample from -1 to cells+1.
@(private)
sdf_sample :: #force_inline proc "contextless" (g:^Sdf_Grid,p:[3]int) -> i32 #no_bounds_check {
    q:=p+1
    at:=g.directory[q.x/SDF_BLOCK+g.counts.x*(q.y/SDF_BLOCK+g.counts.y*(q.z/SDF_BLOCK))]
    if at<0 {return at==SDF_SOLID?-i32(max(i16)):i32(max(i16))}
    q&=SDF_BLOCK-1
    return i32(g.blocks[at].values[q.x+SDF_BLOCK*(q.y+SDF_BLOCK*q.z)])
}

// A tetrahedron of a cell: its corners go from the lowest of the cell to the highest, one axis at a time.
@(private) Sdf_Tetra :: struct {cell,axes:[3]int}
@(private) SDF_AXES :: [6][3]int{{0,1,2},{1,0,2},{1,2,0},{2,1,0},{2,0,1},{0,2,1}}

@(private)
sdf_corner :: #force_inline proc "contextless" (t:Sdf_Tetra,corner:int) -> (p:[3]int) #no_bounds_check {
    p=t.cell
    for k in 0..<corner {p[t.axes[k]]+=1}
    return
}

// The tetrahedron across the face opposite a corner, whose corner opposite that face is 3-corner for the
// ends and the same for the two between.
@(private)
sdf_across :: proc "contextless" (t:Sdf_Tetra,corner:int) -> (other:Sdf_Tetra,entry:int) #no_bounds_check {
    other=t
    a:=t.axes
    switch corner {
    case 0: other.cell[a.x]+=1;other.axes={a.y,a.z,a.x};entry=3
    case 1: other.axes={a.y,a.x,a.z};entry=1
    case 2: other.axes={a.x,a.z,a.y};entry=2
    case 3: other.cell[a.z]-=1;other.axes={a.z,a.x,a.y};entry=0
    }
    return
}

// The surface through a tetrahedron, which is flat: a triangle or a quad, its points in the order that faces the air.
// Those at a sample of distance 0 are one, so it can be two: a segment that neighbors go on from, without area.
@(private)
Sdf_Section :: struct {
    values:[4]i32,
    count:int,
    points:[4][2]u8, // the corners its edge joins: the solid one, then the other
    across:[4]u8,    // the corner opposite the face the edge from this point to the next is on
}

@(private)
sdf_section :: proc "contextless" (g:^Sdf_Grid,t:Sdf_Tetra,values:[4]i32,s:^Sdf_Section) #no_bounds_check {
    solid,air:[4]u8
    ns,na:=0,0
    s.values=values
    for corner in 0..<4 {if s.values[corner]<0 {solid[ns]=u8(corner);ns+=1} else {air[na]=u8(corner);na+=1}}
    s.count=0
    if ns==0 || na==0 {return}
    // Whether the corners, in the order they are taken, turn as those of a cell not mirrored.
    turned:=(t.axes.y-t.axes.x+3)%3!=1
    turned~=(g.cell.x<0)~(g.cell.y<0)~(g.cell.z<0)
    points:[4][2]u8=---
    across:[4]u8=---
    n:=3
    if ns==2 {
        n=4
        points={{solid[0],air[0]},{solid[0],air[1]},{solid[1],air[1]},{solid[1],air[0]}}
        across={solid[1],air[0],solid[0],air[1]}
        for a in solid[:2] {for b in air[:2] {turned~=a>b}}
    } else {
        root:=ns==1?solid[0]:air[0]
        others:=ns==1?air:solid
        for i in 0..<3 {
            points[i]=ns==1?{root,others[i]}:{others[i],root}
            across[i]=others[(i+2)%3]
        }
        turned~=(root&1!=0)~(na==1)
    }
    for i in 0..<n {
        at:=turned?(n-i)%n:i
        next:=turned?(n-i-1)%n:(i+1)%n
        // The next is the same point: at a sample on the surface.
        if points[at][1]==points[next][1] && s.values[points[at][1]]==0 {continue}
        s.points[s.count],s.across[s.count]=points[at],across[turned?next:at]
        s.count+=1
    }
}

// A point of a section. Its edge goes from its lower corner, so every tetrahedron and grid that shares it finds the same bits.
@(private)
sdf_point :: #force_inline proc "contextless" (g:^Sdf_Grid,t:Sdf_Tetra,s:^Sdf_Section,point:int,origin:=[3]int{}) -> Vec3 #no_bounds_check {
    ends:=s.points[point]
    a,b:=int(min(ends[0],ends[1])),int(max(ends[0],ends[1]))
    along:=f32(s.values[a])/f32(s.values[a]-s.values[b])
    from:=sdf_corner(t,a)-origin
    p:=Vec3{f32(from.x),f32(from.y),f32(from.z)}
    for k in a..<b {p[t.axes[k]]+=along}
    return p*g.cell
}

// Whether the edge from a point of a section to the next can be hit (mesh_edge_active): by the first section
// with area found turning around it. Those without only lead to the next. It is told from the cell, not
// the grid, so that rounding is the same in every grid that holds it.
@(private)
sdf_edge_active :: proc "contextless" (g:^Sdf_Grid,t:Sdf_Tetra,s:^Sdf_Section,edge:int,points:[]Vec3,normal:Vec3) -> bool #no_bounds_check {
    at,corner:=t,int(s.across[edge])
    // No more tetrahedra than this meet at an edge.
    for _ in 0..<8 {
        entry:int
        at,entry=sdf_across(at,corner)
        other:Sdf_Section=---
        sdf_section(g,at,{sdf_sample(g,at.cell),sdf_sample(g,sdf_corner(at,1)),sdf_sample(g,sdf_corner(at,2)),sdf_sample(g,at.cell+1)},&other)
        from:=0
        for from<other.count && int(other.across[from])!=entry {from+=1}
        if from==other.count {return true}
        if other.count>2 {return mesh_edge_active(normal,points[edge],points[(edge+1)%s.count],sdf_point(g,at,&other,(from+2)%other.count,t.cell))}
        corner=int(other.across[1-from])
    }
    return true
}

// A triangle of a grid, good until the visit ends. sdf_edges tells which of its edges can be hit.
@(private)
Sdf_Triangle :: struct {
    points:[3]Vec3,
    index:u32, // the same while its cell is
    grid:^Sdf_Grid,
    tetra:Sdf_Tetra,
    section:^Sdf_Section,
    half:int, // of a quad
}
@(private) Sdf_Visit :: #type proc(data:rawptr,t:^Sdf_Triangle) -> bool

// Which edges of a triangle can be hit, as Mesh.flags.
@(private)
sdf_edges :: proc "contextless" (t:^Sdf_Triangle) -> (flags:u8) #no_bounds_check {
    s,i:=t.section,t.half
    p:[4]Vec3=---
    for j in 0..<s.count {p[j]=sdf_point(t.grid,t.tetra,s,j,t.tetra.cell)}
    normal:=normalize(cross(p[i+1]-p[0],p[i+2]-p[0]))
    for e in 0..<3 {
        // The one between the two triangles of a quad is flat.
        if e==0 && i==1 || e==2 && i==0 && s.count==4 {continue}
        if sdf_edge_active(t.grid,t.tetra,s,e==0?0:i+e,p[:],normal) {flags|=1<<uint(e)}
    }
    return
}

// A box and its way, in cells.
@(private="file")
Sdf_Way :: struct {low,high,along,inverse:Vec3,moving:bool}

// The cells of those from first to last that the box may meet on the part of its way up to reach over them.
@(private="file")
sdf_way_cells :: #force_inline proc "contextless" (w:^Sdf_Way,first,last:[3]int,reach:f32) -> (c0,c1:[3]int,ok:bool) #no_bounds_check {
    enter,leave:=f32(0),reach
    low,high:=w.low,w.high
    if w.moving {
        for axis in 0..<3 {
            a,b:=f32(first[axis])-w.high[axis],f32(last[axis]+1)-w.low[axis]
            if w.along[axis]==0 {
                if a>0 || b<0 {return}
                continue
            }
            a,b=a*w.inverse[axis],b*w.inverse[axis]
            enter,leave=max(enter,min(a,b)),min(leave,max(a,b))
        }
        if enter>leave {return}
        from,to:=w.along*enter,w.along*leave
        low,high=low+vmin(from,to),high+vmax(from,to)
    }
    ok=true
    for axis in 0..<3 {
        a,b:=max(low[axis],f32(first[axis])),min(high[axis],f32(last[axis]+1))
        if a>b {return {},{},false}
        c0[axis],c1[axis]=int(a),min(int(b),last[axis])
    }
    return
}

// Calls visit for the triangles whose boxes meet box as it moves by reach^ of translation, which visit can lower, until it
// returns false. Only the blocks, the parts of them and the cells on the way of the box are looked at,
// about from where it comes, whatever the box around the whole way holds.
@(private)
sdf_visit :: proc(g:^Sdf_Grid,box:Aabb,translation:Vec3,reach:^f32,data:rawptr,visit:Sdf_Visit) #no_bounds_check {
    swept:=spatial.aabb_translate_extend(box,translation)
    if !math.aabb_overlaps(swept,g.aabb) {return}
    way:=Sdf_Way{along=translation/g.cell,moving=translation!={}}
    a,b:=box.min/g.cell,box.max/g.cell
    // A box that only touches a cell meets it, however it rounds.
    TOUCH :: 1e-3
    way.low,way.high=vmin(a,b)-TOUCH,vmax(a,b)+TOUCH
    for axis in 0..<3 {if way.along[axis]!=0 {way.inverse[axis]=1/way.along[axis]}}
    low,high,met:=sdf_way_cells(&way,g.low,g.high,reach^)
    if !met {return}
    first,last:=(low+1)/SDF_BLOCK,(high+1)/SDF_BLOCK
    span:=last-first
    for kz in 0..=span.z {for ky in 0..=span.y {for kx in 0..=span.x {
        q:=[3]int{way.along.x<0?last.x-kx:first.x+kx,way.along.y<0?last.y-ky:first.y+ky,way.along.z<0?last.z-kz:first.z+kz}
        at:=g.directory[q.x+g.counts.x*(q.y+g.counts.y*q.z)]
        if at<0 {continue}
        block:=&g.blocks[at]
        if block.cuts==0 {continue}
        from:=q*SDF_BLOCK-1
        b0,b1:[3]int
        for axis in 0..<3 {b0[axis],b1[axis]=max(from[axis],low[axis]),min(from[axis]+SDF_BLOCK-1,high[axis])}
        if b0,b1,met=sdf_way_cells(&way,b0,b1,reach^);!met {continue}
        p0,p1:=(b0-from)/SDF_PART,(b1-from)/SDF_PART
        for pz in p0.z..=p1.z {for py in p0.y..=p1.y {for px in p0.x..=p1.x {
            if block.cuts>>uint(px+SDF_PART*(py+SDF_PART*pz))&1==0 {continue}
            c0,c1:[3]int
            part:=from+[3]int{px,py,pz}*SDF_PART
            for axis in 0..<3 {c0[axis],c1[axis]=max(part[axis],b0[axis]),min(part[axis]+SDF_PART-1,b1[axis])}
            if way.moving {if c0,c1,met=sdf_way_cells(&way,c0,c1,reach^);!met {continue}}
            for z in c0.z..=c1.z {
            s0,s1:=[3]int{c0.x,c0.y,z},[3]int{c1.x,c1.y,z}
            if way.moving && c0.z!=c1.z {if s0,s1,met=sdf_way_cells(&way,s0,s1,reach^);!met {continue}}
            for y in s0.y..=s1.y {for x in s0.x..=s1.x {
                cell:=[3]int{x,y,z}
                l:=cell-from
                values:[8]i32=---
                solid:=u32(0)
                if l.x<SDF_BLOCK-1 && l.y<SDF_BLOCK-1 && l.z<SDF_BLOCK-1 {
                    // Its corners are in this block.
                    row:=([^]i16)(&block.values[l.x+SDF_BLOCK*(l.y+SDF_BLOCK*l.z)])
                    U,V :: SDF_BLOCK,SDF_BLOCK*SDF_BLOCK
                    values={i32(row[0]),i32(row[1]),i32(row[U]),i32(row[U+1]),i32(row[V]),i32(row[V+1]),i32(row[V+U]),i32(row[V+U+1])}
                } else {
                    for &value,corner in values {value=sdf_sample(g,cell+{corner&1,corner>>1&1,corner>>2})}
                }
                for value,corner in values {solid|=u32(value<0)<<uint(corner)}
                if solid==0 || solid==0xff {continue}
                if !sdf_cell_visit(g,cell,&values,solid,box,translation,swept,reach,data,visit) {return}
            }}}
        }}}
    }}}
}

@(private="file")
sdf_cell_visit :: proc(g:^Sdf_Grid,cell:[3]int,values:^[8]i32,solid:u32,box:Aabb,translation:Vec3,swept:Aabb,reach:^f32,data:rawptr,visit:Sdf_Visit) -> bool #no_bounds_check {
    all:=SDF_AXES
    for axes,k in all {
        // The corners of the cell those of the tetrahedron are.
        b:=1<<uint(axes.x)
        c:=b|1<<uint(axes.y)
        corners:=u32(1|1<<uint(b)|1<<uint(c)|1<<7)
        if solid&corners==0 || solid&corners==corners {continue}
        t:=Sdf_Tetra{cell,axes}
        s:Sdf_Section=---
        sdf_section(g,t,{values[0],values[b],values[c],values[7]},&s)
        if s.count<3 {continue}
        p:[4]Vec3=---
        for i in 0..<s.count {p[i]=sdf_point(g,t,&s,i)}
        for i in 0..<s.count-2 {
            a,b,c:=p[0],p[i+1],p[i+2]
            bounds:=Aabb{vmin(a,vmin(b,c)),vmax(a,vmax(b,c))}
            if !math.aabb_overlaps(swept,bounds) {continue}
            if translation!={} {if _,met:=spatial.aabb_sweep(bounds,box,translation,reach^);!met {continue}}
            n:=cross(b-a,c-a)
            // As mesh_sanitize: its height over its longest edge below 1e-6.
            longest:=max(dot(b-a,b-a),dot(c-b,c-b),dot(a-c,a-c))
            if !(dot(n,n)>1e-12*longest*longest) {continue}
            triangle:=Sdf_Triangle{{a,b,c},u32(12*(cell.x+g.cells.x*(cell.y+g.cells.y*cell.z))+2*k+i),g,t,&s,i}
            if !visit(data,&triangle) {return false}
        }
    }
    return true
}

@(private)
volume_collide :: proc(w:^World,g:^Sdf_Grid,shape:^Shape,xf:Transform,speculative:f32,out:^[1+EXTRA_MANIFOLDS]Local_Manifold) -> int {
    // What it collides with is made ready at the first triangle: most of what a volume pairs with is in its open air.
    Visit :: struct {
        w:^World,shape:^Shape,xf:Transform,speculative:f32,box:Aabb,begun:bool,
        storage:Box_Hull,scaled:Scaled_Hull,points:[8]Vec3,body:Convex,collector:Triangle_Collector,
    }
    v:Visit=---
    v.w,v.shape,v.xf,v.speculative,v.begun=w,shape,xf,speculative,false
    v.box=math.aabb_expand(shape_aabb_at(w,shape,xf),speculative)
    reach:=f32(1)
    sdf_visit(g,v.box,{},&reach,&v,proc(data:rawptr,t:^Sdf_Triangle) -> bool {
        v:=(^Visit)(data)
        if !v.begun {
            v.begun=true
            v.body.type=v.shape.type
            if v.shape.type>=.Box {v.body=convex_of(v.w,v.shape,&v.points,&v.storage,&v.scaled)}
            collector_begin(&v.collector,&v.body,v.xf)
        }
        triangle_collide(v.w,&v.collector,v.shape,&v.body,v.xf,t.points[0],t.points[1],t.points[2],0,t.index,0,v.speculative,v.box,t)
        return true
    })
    return v.begun?collector_finish(&v.collector,speculative,out):0
}

@(private)
ray_volume :: proc(g:^Sdf_Grid,o,d:Vec3,max_fraction:f32) -> (t:f32,normal:Vec3,hit:bool) {
    Visit :: struct {o,d:Vec3,best:f32,normal:Vec3,hit:bool}
    v:=Visit{o=o,d=d,best=max_fraction}
    sdf_visit(g,{o,o},d,&v.best,&v,proc(data:rawptr,t:^Sdf_Triangle) -> bool {
        v:=(^Visit)(data)
        if fraction,ok:=ray_triangle(v.o,v.d,t.points[0],t.points[1],t.points[2],v.best);ok {
            v.best,v.hit,v.normal=fraction,true,normalize(cross(t.points[1]-t.points[0],t.points[2]-t.points[0]))
        }
        return true
    })
    return v.hit?v.best:0,v.normal,v.hit
}

// Each triangle with corners of its own, as those of a mesh: in the order of the cells.
@(private)
volume_triangles :: proc(out:^Triangle_Out,g:^Sdf_Grid,xf:Transform,box:Aabb) -> bool {
    Visit :: struct {out:^Triangle_Out,xf:Transform,box:Aabb,fits:bool}
    v:=Visit{out,xf,box,true}
    reach:=f32(1)
    sdf_visit(g,box_in_frame(xf,box),{},&reach,&v,proc(data:rawptr,t:^Sdf_Triangle) -> bool {
        v:=(^Visit)(data)
        a,b,c:=xf_point(v.xf,t.points[0]),xf_point(v.xf,t.points[1]),xf_point(v.xf,t.points[2])
        if !math.aabb_overlaps(triangle_box(a,b,c),v.box) {return true}
        v.fits=triangles_fit(v.out,3,1)
        if !v.fits {return false}
        first:=u32(v.out.vertex_count)
        vertex_add(v.out,a);vertex_add(v.out,b);vertex_add(v.out,c)
        triangle_add(v.out,first,first+1,first+2)
        return true
    })
    return v.fits
}
