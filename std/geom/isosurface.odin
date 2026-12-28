package geom

// values may hold a window of the grid: extent samples on each axis from
// first, which are those a region reads (isosurface checks it). Zero extent:
// every sample.
Scalar_Grid :: struct {
    samples:[3]int,
    cell,origin:Vec3,
    values:[]f32,
    first,extent:[3]int,
    end:[3]int,  // with trim, the sample that stands nearer the one before it than a cell, as do those after it
    trim:Vec3,   // by how much; zero: every sample is a cell from the next
}

Iso_Error :: enum u8 {None,Invalid_Grid,Invalid_Region,Out_Of_Memory}

// The level of a region and of what it shares with the regions around it:
// level k reads every 2^k-th sample. faces: -X,+X,-Y,+Y,-Z,+Z. edges: those
// along X at -Y-Z,+Y-Z,-Y+Z,+Y+Z, along Y at -X-Z,+X-Z,-X+Z,+X+Z and along Z
// at -X-Y,+X-Y,-X+Y,+X+Y. Two regions that give the same level to what they
// share build the same triangles on it.
Iso_Lod :: struct {level:u8,faces:[6]u8,edges:[12]u8}

ISO_LEVELS_MAX :: 16

@(private="file") TETRAHEDRA :: [6][4]int{{0,1,3,7},{0,3,2,7},{0,2,6,7},{0,6,4,7},{0,4,5,7},{0,5,1,7}}

@(private="file")
scalar_index :: #force_inline proc "contextless" (g:^Scalar_Grid,p:[3]int) -> int {
    q:=p-g.first
    return q.x+g.extent.x*(q.y+g.extent.y*q.z)
}

@(private="file")
scalar_gradient :: #force_inline proc "contextless" (g:^Scalar_Grid,p:[3]int,step:int) -> (normal:Vec3,ok:bool) #no_bounds_check {
    gradient:[3]f64
    for axis in 0..<3 {
        lo,hi:=p,p
        lo[axis]=max(p[axis]-step,0);hi[axis]=min(p[axis]+step,g.samples[axis]-1)
        a,b:=g.values[scalar_index(g,lo)],g.values[scalar_index(g,hi)]
        if a-a!=0 || b-b!=0 {return {},false}
        gradient[axis]=(f64(b)-f64(a))/(f64(hi[axis]-lo[axis])*f64(g.cell[axis]))
    }
    scale:=max(abs(gradient.x),max(abs(gradient.y),abs(gradient.z)))
    if scale>0 {normal={f32(gradient.x/scale),f32(gradient.y/scale),f32(gradient.z/scale)}}
    return normal,true
}

// The region being extracted, with the level of each of its parts. Points
// are in half samples of the grid (twice the sample coordinates), so the
// center of a cell or of a face is one too.
@(private="file")
Iso_Region :: struct {
    g:Scalar_Grid,
    low,size:[3]int,
    level:int,
    faces:[6]int,
    edges:[12]int,
    isolevel:f32,
    out:^Mesh_Buffer,
    bare:bool,
    error:Iso_Error,
}

// at: in half samples. Its point and gradient are read once a triangle needs
// them (iso_grade): most of a grid is far from its surface.
@(private="file")
Iso_Vertex :: struct {point,gradient:Vec3,value:f32,graded:bool,at:[3]int}

// The level of what a point of the region (in samples, relative to low) lies
// on: the inside, a face, an edge, or a corner (0). For a segment along an
// axis, that axis is not looked at.
@(private)
iso_part_level :: proc "contextless" (r:^Iso_Region,p:[3]int,along:=-1) -> int {
    face_of:[3]int
    count:=0
    for axis in 0..<3 {
        face_of[axis]=-1
        if axis==along {continue}
        if p[axis]==0 {face_of[axis]=axis*2} else if p[axis]==r.size[axis] {face_of[axis]=axis*2+1}
        if face_of[axis]>=0 {count+=1}
    }
    switch count {
    case 0: return r.level
    case 1: for axis in 0..<3 {if face_of[axis]>=0 {return r.faces[face_of[axis]]}}
    case 2:
        a:=0
        for axis in 0..<3 {if face_of[axis]<0 {a=axis}}
        b,c:=(a+1)%3,(a+2)%3
        if b>c {b,c=c,b}
        return r.edges[4*a+(face_of[b]&1)+2*(face_of[c]&1)]
    }
    return 0
}

// The step between the points of a segment along axis through p: that of
// what it lies on.
@(private="file")
iso_segment_step :: proc "contextless" (r:^Iso_Region,axis:int,p:[3]int) -> int {
    return 1<<uint(iso_part_level(r,p,axis))
}

@(private="file")
iso_segment_split :: proc "contextless" (r:^Iso_Region,axis:int,p:[3]int,from,to:int) -> bool {
    step:=iso_segment_step(r,axis,p)
    return (from/step+1)*step<to
}

// The value of a point in half samples: that of a sample, or between samples
// the mean of those around it.
@(private="file")
iso_vertex :: proc "contextless" (r:^Iso_Region,half:[3]int) -> (v:Iso_Vertex,ok:bool) #no_bounds_check {
    v.at=half
    if half.x&1==0 && half.y&1==0 && half.z&1==0 {
        v.value=r.g.values[scalar_index(&r.g,half/2)]
        return v,v.value-v.value==0
    }
    count:=0
    value:f64
    for dz in 0..=half.z&1 {for dy in 0..=half.y&1 {for dx in 0..=half.x&1 {
        sample:=r.g.values[scalar_index(&r.g,half/2+{dx,dy,dz})]
        if sample-sample!=0 {return}
        value+=f64(sample)
        count+=1
    }}}
    v.value=f32(value/f64(count))
    return v,true
}

// The point of a vertex and its gradient: that of a sample over the step of
// what it lies on, so the regions that share it agree.
@(private="file")
iso_grade :: proc "contextless" (r:^Iso_Region,v:^Iso_Vertex) -> bool {
    if v.graded {return true}
    g:=&r.g
    count:=0
    gradient:Vec3
    for dz in 0..=v.at.z&1 {for dy in 0..=v.at.y&1 {for dx in 0..=v.at.x&1 {
        p:=v.at/2+{dx,dy,dz}
        if !r.bare {gradient+=scalar_gradient(g,p,r.level==0?1:1<<uint(iso_part_level(r,p-r.low))) or_return}
        count+=1
    }}}
    v.point=g.origin+(count==1?[3]f32{f32(v.at.x/2),f32(v.at.y/2),f32(v.at.z/2)}:[3]f32{f32(v.at.x),f32(v.at.y),f32(v.at.z)}*0.5)*g.cell
    if g.trim!={} {for axis in 0..<3 {
        // Between two samples a point is in their middle.
        if v.at[axis]>=2*g.end[axis] {v.point[axis]-=g.trim[axis]} else if v.at[axis]>2*(g.end[axis]-1) {v.point[axis]-=g.trim[axis]*0.5}
    }}
    v.gradient=count==1?gradient:gradient/f32(count)
    v.graded=true
    return true
}

// Before in the order of the grid: z, then y, then x.
@(private)
iso_before :: proc "contextless" (a,b:[3]int) -> bool {
    if a.z!=b.z {return a.z<b.z}
    if a.y!=b.y {return a.y<b.y}
    return a.x<b.x
}

// The surface through a tetrahedron.
@(private="file")
iso_tetrahedron :: #force_inline proc(r:^Iso_Region,corners:[4]^Iso_Vertex) #no_bounds_check {
    inside,outside:[4]^Iso_Vertex
    ni,no:=0,0
    for v in corners {if v.value<r.isolevel {inside[ni]=v;ni+=1} else {outside[no]=v;no+=1}}
    if ni==0 || no==0 {return}
    for v in corners {if !iso_grade(r,v) {r.error=.Invalid_Grid;return}}
    sum_inside,sum_outside:DVec3
    for v in inside[:ni] {sum_inside+=dvec(v.point)}
    for v in outside[:no] {sum_outside+=dvec(v.point)}
    toward:=sum_outside/f64(no)-sum_inside/f64(ni)
    edge :: proc(a,b:^Iso_Vertex,isolevel:f32,bare:bool) -> (point,normal:Vec3) {
        a,b:=a,b
        if iso_before(b.at,a.at) {a,b=b,a}
        t:=f32(clamp((f64(isolevel)-f64(a.value))/(f64(b.value)-f64(a.value)),0,1))
        point=a.point+(b.point-a.point)*t
        if !bare {normal=fnormalize(a.gradient+(b.gradient-a.gradient)*t,{0,1,0})}
        return
    }
    emit :: proc(r:^Iso_Region,positions,normals:[3]Vec3,toward:DVec3) {
        out,positions,normals:=r.out,positions,normals
        cross:=dcross(dvec(positions[1])-dvec(positions[0]),dvec(positions[2])-dvec(positions[0]))
        if ddot(cross,cross)==0 {return}
        if ddot(cross,toward)<0 {positions[1],positions[2]=positions[2],positions[1];normals[1],normals[2]=normals[2],normals[1]}
        first:=u32(len(out.positions))
        if append(&out.positions,..positions[:])!=3 || !r.bare && append(&out.normals,..normals[:])!=3 || append(&out.indices,first,first+1,first+2)!=3 {r.error=.Out_Of_Memory}
    }
    p,n:[4]Vec3
    if ni==1 || no==1 {
        root:=ni==1?inside[0]:outside[0]
        others:=ni==1?outside:inside
        for i in 0..<3 {p[i],n[i]=edge(root,others[i],r.isolevel,r.bare)}
        emit(r,{p[0],p[1],p[2]},{n[0],n[1],n[2]},toward)
    } else {
        for a in 0..<2 {for b in 0..<2 {i:=a*2+b;p[i],n[i]=edge(inside[a],outside[b],r.isolevel,r.bare)}}
        emit(r,{p[0],p[1],p[3]},{n[0],n[1],n[3]},toward)
        emit(r,{p[0],p[3],p[2]},{n[0],n[3],n[2]},toward)
    }
}

// A cell whose faces all split along their diagonal from the lowest corner:
// six tetrahedra around that of the cell, which its neighbors share.
@(private="file")
iso_cell_regular :: proc "contextless" (r:^Iso_Region,lo,hi:[3]int) -> bool {
    if r.level==0 {return true}
    inner:=true
    for axis in 0..<3 {inner&&=lo[axis]>0 && hi[axis]<r.size[axis]}
    if inner {return true}
    for axis in 0..<3 {
        b,c:=(axis+1)%3,(axis+2)%3
        for corner in 0..<4 {
            p:=lo
            if corner&1!=0 {p[b]=hi[b]}
            if corner&2!=0 {p[c]=hi[c]}
            if iso_segment_split(r,axis,p,lo[axis],hi[axis]) {return false}
        }
        // A face on a face of the region at a finer level is several squares.
        for side in 0..<2 {
            at:=side==0?lo[axis]:hi[axis]
            if at!=0 && at!=r.size[axis] {continue}
            step:=1<<uint(r.faces[axis*2+(at==0?0:1)])
            if (lo[b]/step+1)*step<hi[b] || (lo[c]/step+1)*step<hi[c] {return false}
        }
    }
    return true
}

// The triangles of a face of a cell, in half samples, coned to center: the
// face perpendicular to axis at at, from lo to hi on the other two. On a face
// of the region it is made of the squares of that face's level; a square
// whose sides have points between its corners is coned from its center, and
// any other splits along its diagonal from the lowest corner.
@(private="file")
iso_face :: proc(r:^Iso_Region,axis,at:int,lo,hi:[3]int,center:^Iso_Vertex) {
    b,c:=(axis+1)%3,(axis+2)%3
    if b>c {b,c=c,b}
    step:=r.size[b]+r.size[c]+1
    if at==0 || at==r.size[axis] {step=1<<uint(r.faces[axis*2+(at==0?0:1)])}
    for v0:=lo[c];v0<hi[c]; {
        v1:=min(v0+step,hi[c])
        for u0:=lo[b];u0<hi[b]; {
            u1:=min(u0+step,hi[b])
            iso_square(r,axis,at,b,c,{u0,v0},{u1,v1},center)
            if r.error!=.None {return}
            u0=u1
        }
        v0=v1
    }
}

@(private="file")
iso_square :: proc(r:^Iso_Region,axis,at,b,c:int,low,high:[2]int,center:^Iso_Vertex) {
    point :: proc "contextless" (r:^Iso_Region,axis,at,b,c,u,v:int) -> (p:[3]int) {
        p[axis],p[b],p[c]=at,u,v
        return
    }
    vertex :: proc(r:^Iso_Region,local:[3]int) -> (v:Iso_Vertex,ok:bool) {
        return iso_vertex(r,(r.low+local)*2)
    }
    // Its sides: along b at low v and at high v, along c at low u and at high u.
    split:=iso_segment_split(r,b,point(r,axis,at,b,c,low.x,low.y),low.x,high.x) ||
        iso_segment_split(r,b,point(r,axis,at,b,c,low.x,high.y),low.x,high.x) ||
        iso_segment_split(r,c,point(r,axis,at,b,c,low.x,low.y),low.y,high.y) ||
        iso_segment_split(r,c,point(r,axis,at,b,c,high.x,low.y),low.y,high.y)
    if !split {
        a,ok0:=vertex(r,point(r,axis,at,b,c,low.x,low.y))
        e,ok1:=vertex(r,point(r,axis,at,b,c,high.x,low.y))
        f,ok2:=vertex(r,point(r,axis,at,b,c,high.x,high.y))
        d,ok3:=vertex(r,point(r,axis,at,b,c,low.x,high.y))
        if !ok0 || !ok1 || !ok2 || !ok3 {r.error=.Invalid_Grid;return}
        iso_tetrahedron(r,{center,&a,&e,&f})
        iso_tetrahedron(r,{center,&a,&f,&d})
        return
    }
    middle:=point(r,axis,at,b,c,low.x+high.x,low.y+high.y)
    middle[axis]=at*2
    apex,known:=iso_vertex(r,r.low*2+middle)
    if !known {r.error=.Invalid_Grid;return}
    // Around the square: its points in order, each with the next.
    corners:=[5][2]int{{low.x,low.y},{high.x,low.y},{high.x,high.y},{low.x,high.y},{low.x,low.y}}
    previous:Iso_Vertex
    started:=false
    for side in 0..<4 {
        from,to:=corners[side],corners[side+1]
        along:=from.x!=to.x?b:c
        p:=point(r,axis,at,b,c,min(from.x,to.x),min(from.y,to.y))
        step:=iso_segment_step(r,along,p)
        start,end:=along==b?from.x:from.y,along==b?to.x:to.y
        forward:=end>start
        for at_along:=start;true; {
            local:=along==b?point(r,axis,at,b,c,at_along,from.y):point(r,axis,at,b,c,from.x,at_along)
            current,ok:=vertex(r,local)
            if !ok {r.error=.Invalid_Grid;return}
            if started && previous.at!=current.at {iso_tetrahedron(r,{center,&apex,&previous,&current})}
            previous,started=current,true
            if at_along==end {break}
            at_along=forward?min((at_along/step+1)*step,end):max(((at_along-1)/step)*step,end)
            if r.error!=.None {return}
        }
    }
}

// Whether every sample of a cell, its sides included, is on one side of the
// surface: then so is any point between them, whatever levels its sides are at.
@(private="file")
iso_cell_uniform :: proc "contextless" (r:^Iso_Region,lo,hi:[3]int) -> bool #no_bounds_check {
    g:=&r.g
    count:=0
    for z in lo.z..=hi.z {for y in lo.y..=hi.y {
        row:=g.values[scalar_index(g,r.low+{lo.x,y,z}):][:hi.x-lo.x+1]
        for value in row {count+=int(value<r.isolevel)}
        // A value that is not finite is left to the walk that reads it.
        for value in row {if value-value!=0 {return false}}
        if count!=0 && count!=(hi.x-lo.x+1)*(y-lo.y+1+(z-lo.z)*(hi.y-lo.y+1)) {return false}
    }}
    return true
}

// Cells use [low,high); all six tetrahedra share their face diagonals with
// adjacent cells. Gradients read the full grid, including a chunk's halo.
// lod: the level of the region, and of its faces and edges; what a face or
// an edge shares takes the finer of its level and those around it. joined:
// adds to what out holds, else in its place; an error leaves out empty.
// bare: without normals, whose gradients it does not read; the same triangles.
isosurface :: proc(g:Scalar_Grid,low,high:[3]int,out:^Mesh_Buffer,isolevel:f32=0,lod:=Iso_Lod{},joined:=false,bare:=false) -> (error:Iso_Error) {
    if !joined {mesh_buffer_clear(out)}
    defer if error!=.None {mesh_buffer_clear(out)}
    if isolevel-isolevel!=0 {return .Invalid_Grid}
    g:=g
    if g.extent=={} {g.first,g.extent={},g.samples}
    if int(lod.level)>ISO_LEVELS_MAX {return .Invalid_Region}
    // The gradients of what the region shares reach a step of its level past it.
    reach:=bare?0:1<<uint(lod.level)
    count:=1
    for axis in 0..<3 {
        n,first,extent:=g.samples[axis],g.first[axis],g.extent[axis]
        if n<2 || first<0 || extent<1 || first>n-extent || extent>max(int)/count || !(g.cell[axis]>0) || g.cell[axis]-g.cell[axis]!=0 || g.origin[axis]-g.origin[axis]!=0 {return .Invalid_Grid}
        count*=extent
        end:=g.origin[axis]+f32(n-1)*g.cell[axis]
        if end-end!=0 {return .Invalid_Grid}
        if low[axis]<0 || high[axis]>n-1 || low[axis]>high[axis] {return .Invalid_Region}
        if max(low[axis]-reach,0)<first || min(high[axis]+reach,n-1)>first+extent-1 {return .Invalid_Region}
    }
    if len(g.values)!=count {return .Invalid_Grid}
    r:=Iso_Region{g=g,low=low,size=high-low,level=int(lod.level),isolevel=isolevel,out=out,bare=bare}
    for &face,i in r.faces {face=min(int(lod.faces[i]),r.level)}
    for &edge,i in r.edges {
        axis:=i/4
        b,c:=(axis+1)%3,(axis+2)%3
        if b>c {b,c=c,b}
        edge=min(int(lod.edges[i]),r.faces[b*2+(i&1)],r.faces[c*2+((i>>1)&1)])
    }
    iso_cells(&r)
    return r.error
}

// One walk over the cells: along a row each takes the side its neighbor read,
// and one whose corners are all in or all out is passed over there.
@(private="file")
iso_cells :: proc(r:^Iso_Region) #no_bounds_check {
    // The values of the corners of a cell at x, by corner>>1, and as bits which of them are inside.
    side :: #force_inline proc "contextless" (r:^Iso_Region,x:int,y,z:[2]int) -> (values:[4]f32,inside:u8,finite:bool) #no_bounds_check {
        rest:f32
        for &value,k in values {
            value=r.g.values[scalar_index(&r.g,r.low+{x,y[k&1],z[k>>1]})]
            inside|=u8(value<r.isolevel)<<uint(k)
            rest+=value-value
        }
        return values,inside,rest==0
    }
    if r.size.x==0 {return}
    step:=1<<uint(r.level)
    for z0:=0;z0<r.size.z;z0+=step {
        z:=[2]int{z0,min(z0+step,r.size.z)}
        for y0:=0;y0<r.size.y;y0+=step {
            y:=[2]int{y0,min(y0+step,r.size.y)}
            far,far_in,finite:=side(r,0,y,z)
            if !finite {r.error=.Invalid_Grid;return}
            for x0:=0;x0<r.size.x;x0+=step {
                lo,hi:=[3]int{x0,y0,z0},[3]int{min(x0+step,r.size.x),y[1],z[1]}
                near,near_in:=far,far_in
                far,far_in,finite=side(r,hi.x,y,z)
                if !finite {r.error=.Invalid_Grid;return}
                uniform:=near_in==far_in && (near_in==0 || near_in==0xf)
                if iso_cell_regular(r,lo,hi) {
                    if uniform {continue}
                    corners:[8]Iso_Vertex=---
                    for &corner,k in corners {
                        corner={value=k&1!=0?far[k>>1]:near[k>>1],at=(r.low+{k&1!=0?hi.x:lo.x,k&2!=0?hi.y:lo.y,k&4!=0?hi.z:lo.z})*2}
                    }
                    for tetra in TETRAHEDRA {iso_tetrahedron(r,{&corners[tetra[0]],&corners[tetra[1]],&corners[tetra[2]],&corners[tetra[3]]})}
                } else {
                    if uniform && iso_cell_uniform(r,lo,hi) {continue}
                    // Coned from its center onto its faces, as each face is shared.
                    center,known:=iso_vertex(r,r.low*2+lo+hi)
                    if !known {r.error=.Invalid_Grid;return}
                    for axis in 0..<3 {
                        iso_face(r,axis,lo[axis],lo,hi,&center)
                        iso_face(r,axis,hi[axis],lo,hi,&center)
                    }
                }
                if r.error!=.None {return}
            }
        }
    }
}
