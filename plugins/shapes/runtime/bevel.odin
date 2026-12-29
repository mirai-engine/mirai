package shapes

import "core:math"
import "core:math/linalg"
import "core:slice"
import "mirai:std/geom"

// The bevel of an Outline. Each corner of its source moves its cap point in
// along its bisector, offsetting both its edges by its inset, and the arc of a
// round corner goes with it, tighter or wider by the inset. The rings of the
// profile lie on the line from each point to its cap point, past the point
// where the profile goes out of the polygon, and fall along Z by the drop, the
// bevel or most of half the depth when that is less, the same for every point
// so the bands do not twist along an edge; where an inset is clamped its
// profile is steeper. The insets are clamped so every cap, and the ring
// furthest out, keeps part of each edge and of each gap across the shape, and
// checked: a band that turns over or edges that meet halve the insets of their
// corners, and a bevel that still does not fit after a few halvings is left out.

// How far a cap point may move along the bisector, in insets: sharper corners are inset less than their edges.
@(private) MITER_LIMIT :: 4
// The part of an edge, of a gap across the shape and of the depth that a clamped bevel leaves.
@(private) BEVEL_KEEP :: 0.1
// How far the chords of a Round bevel without a count of its own run inside its arc, m: what the eye finds no corner in at arm's length.
@(private) BEVEL_TOLERANCE :: f32(0.001)
@(private) BEVEL_SEGMENTS_LEAST :: 2
@(private) BEVEL_TRIES :: 10
// The least cosine of the turn from a flat face, a cap or a side, at which a bevel takes its normal.
@(private) FLAT_COS :: 0.1
// The least cosine between an edge of a ring and its side: past it the band between them faces away from its normals.
@(private) EDGE_COS :: 0.5
// Edge passes after which insets that still collapse an edge are halved by the check.
@(private) BEVEL_PASSES :: 64

// A point of the profile and its normal in the plane across the rim: across
// in from the polygon (1 at the cap) and along from the cap (1 at the side), the
// normal out from the side and up from the cap. Where the profile creases, two
// at one place.
@(private)
Bevel_Ring :: struct {across,along,out,up:f32}

// The segments of a Round bevel: its count, or without one, the fewest whose chords stay within
// BEVEL_TOLERANCE of a quarter circle of its size, 1-cos(pi/4n) of it.
@(private)
bevel_segments_of :: proc "contextless" (s:^Shape) -> int {
    if s.bevel_segments>0 {return int(s.bevel_segments)}
    for n in BEVEL_SEGMENTS_LEAST..<BEVEL_SEGMENTS {
        if s.bevel*(1-math.cos(0.25*math.PI/f32(n)))<=BEVEL_TOLERANCE {return n}
    }
    return BEVEL_SEGMENTS
}

// The rings of the profile of an Outline from the cap to the side, in
// temporary memory; none without a bevel. smooth: smooth_cos_of the shape.
@(private)
bevel_rings :: proc(s:^Shape,smooth:f32) -> (rings:[]Bevel_Ring,error:Shape_Error) {
    if !(s.bevel>=0 && s.bevel<max(f32)) {return nil,.Invalid}
    if s.bevel==0 {return nil,.None}
    switch s.bevel_profile {
    case .Round:
        n:=bevel_segments_of(s)
        if n>BEVEL_SEGMENTS {return nil,.Invalid}
        rings=make([]Bevel_Ring,n+1,context.temp_allocator)
        for k in 0..=n {
            a:=0.5*math.PI*f64(k)/f64(n)
            sin,cos:=f32(math.sin(a)),f32(math.cos(a))
            rings[k]={1-sin,1-cos,sin,cos}
        }
        rings[0]={1,0,0,1}
        rings[n]={0,1,1,0}
        return rings,.None
    case .Chamfer: return bevel_polyline(nil,smooth)
    case .Points:
        if int(s.bevel_point_count)>BEVEL_POINTS {return nil,.Invalid}
        return bevel_polyline(s.bevel_points[:s.bevel_point_count],smooth)
    }
    return nil,.Invalid
}

// The rings of a polyline from the cap to the side through points. Two parts
// that turn no more than smooth share the normal between them; one that meets
// the cap or the side so takes its normal, which stays flat.
@(private)
bevel_polyline :: proc(points:[]geom.Vec2,smooth:f32) -> ([]Bevel_Ring,Shape_Error) {
    path:=make([dynamic]geom.Vec2,0,len(points)+2,context.temp_allocator)
    append(&path,geom.Vec2{1,0})
    for p in points {
        if !(p.x>=-1 && p.x<=1 && p.y>=0 && p.y<=1) {return nil,.Invalid}
        append(&path,p)
    }
    if path[len(path)-1].y<1 {append(&path,geom.Vec2{0,1})}
    parts:=len(path)-1
    // Out and up, of each part.
    normals:=make([]geom.Vec2,parts,context.temp_allocator)
    for &normal,k in normals {
        out,down:=path[k].x-path[k+1].x,path[k+1].y-path[k].y
        // Each part has length, never goes up, and does not go back over a level one.
        if down<0 || out==0 && down==0 || k>0 && down==0 && normals[k-1].x==0 && out*normals[k-1].y<0 {return nil,.Invalid}
        normal=linalg.normalize(geom.Vec2{down,out})
    }
    rings:=make([dynamic]Bevel_Ring,0,2*len(path),context.temp_allocator)
    CAP,SIDE :: geom.Vec2{0,1},geom.Vec2{1,0}
    for p,k in path {
        above:=normals[k-1] if k>0 else CAP
        below:=normals[k] if k<parts else SIDE
        turn:=linalg.dot(above,below)
        switch {
        case k==0:     n:=above if turn>=max(smooth,FLAT_COS) else below;append(&rings,Bevel_Ring{p.x,p.y,n.x,n.y})
        case k==parts: n:=below if turn>=max(smooth,FLAT_COS) else above;append(&rings,Bevel_Ring{p.x,p.y,n.x,n.y})
        case turn>=max(smooth,-0.99): n:=linalg.normalize(above+below);append(&rings,Bevel_Ring{p.x,p.y,n.x,n.y})
        case: append(&rings,Bevel_Ring{p.x,p.y,above.x,above.y},Bevel_Ring{p.x,p.y,below.x,below.y})
        }
    }
    return rings[:],.None
}

// What a bevel moves: per corner of the source of an outline, its inset, the
// distance its edges move in, and the way its cap point goes for an inset of one.
@(private)
Bevel_Insets :: struct {
    miters:[]geom.Vec2,
    insets:[]f32,
}

// The insets of a bevel of size over an outline, clamped where the
// shape is smaller than it, in temporary memory. bulge: how far out of the
// polygon its profile goes, in insets.
@(private)
bevel_insets :: proc(o:^Outline,size,bulge:f32) -> Bevel_Insets {
    points,n:=o.source,len(o.source)
    b:=Bevel_Insets{
        miters=make([]geom.Vec2,n,context.temp_allocator),
        insets=make([]f32,n,context.temp_allocator),
    }
    next:=make([]int,n,context.temp_allocator) // the next point of the loop of each
    reaches:=[2]f32{1,-bulge}
    moves:=reaches[:bulge>0?2:1]
    inward:=make([]geom.Vec2,n,context.temp_allocator) // of the edge that starts at each point
    first:=0
    for size_of_loop in o.source_sizes {
        for i in 0..<size_of_loop {
            next[first+i]=first+(i+1)%size_of_loop
            inward[first+i]=-edge_normal(points[first+i],points[next[first+i]])
        }
        for i in 0..<size_of_loop {
            before,after:=inward[first+(i+size_of_loop-1)%size_of_loop],inward[first+i]
            // Offsets both edges by one: a bisector of length 1/cos of half the turn.
            m:=(before+after)/max(1+linalg.dot(before,after),1e-6)
            // An arc does not reach the point of its corner, and needs where that would be.
            if o.radii[first+i]==0 && !(linalg.length(m)<=MITER_LIMIT) {m=linalg.normalize0(before+after)*MITER_LIMIT}
            b.miters[first+i]=m
        }
        first+=size_of_loop
    }
    for &r in b.insets {r=size}
    // A point moving in must stay in front of each edge across from it as
    // that edge moves in too, keeping part of the gap between them; moving
    // out, behind each edge across the gap outside.
    for p,i in points {
        for e in 0..<n {
            f:=next[e]
            if e==i || f==i {continue}
            a,c:=points[e],points[f]
            length:=linalg.length(c-a)
            if !(length>0) {continue}
            along:=linalg.dot(p-a,c-a)/(length*length)
            closing:=1-linalg.dot(b.miters[i],inward[e])
            if along<0 || along>1 || !(closing>0) {continue}
            for reach in moves {
                gap:=linalg.dot(p-a,inward[e])/reach
                if !(gap>0) {continue}
                limit:=(1-BEVEL_KEEP)*gap/closing
                b.insets[i]=min(b.insets[i],limit)
                b.insets[e]=min(b.insets[e],limit)
                b.insets[f]=min(b.insets[f],limit)
            }
        }
    }
    // Every edge of a cap, and of the ring furthest out, keeps part of its length.
    for _ in 0..<BEVEL_PASSES {
        changed:=false
        for i in 0..<n {
            j:=next[i]
            d:=points[j]-points[i]
            length:=linalg.length(d)
            if !(length>0) {continue}
            d/=length
            for reach in moves {
                shrink:=reach*(b.insets[i]*linalg.dot(b.miters[i],d)-b.insets[j]*linalg.dot(b.miters[j],d))
                if shrink>(1-BEVEL_KEEP)*length {
                    scale:=(1-BEVEL_KEEP)*length/shrink
                    b.insets[i]*=scale
                    b.insets[j]*=scale
                    changed=true
                }
            }
        }
        if !changed {break}
    }
    return b
}

// The offset of the cap point of each point of an outline into offsets. The
// arc of a corner moves with it and its radius takes the inset, less where
// the corner sticks out and more where it goes in; it keeps part of itself at
// the cap and at the ring furthest out, so it never closes to a point.
@(private)
bevel_offsets :: proc(o:^Outline,b:Bevel_Insets,bulge:f32,offsets:[]geom.Vec2) {
    for p,i in o.points {
        c:=o.marks[i].corner
        inset,r:=b.insets[c],o.radii[c]
        offsets[i]=b.miters[c]*inset
        if r>0 {
            offsets[i]-=(p-o.source[c])*min(inset/r,1-BEVEL_KEEP)
        } else if r<0 {
            offsets[i]+=(p-o.source[c])*min(-inset/r,bulge>0?(1-BEVEL_KEEP)/bulge:max(f32))
        }
    }
}

// Whether the loops of the ring at across are those of a valid shape: every
// band between a loop and its ring keeps its turn and faces about where its
// side does, and the loops of the ring
// meet nowhere, keep their turn and nest as those of the outline do. Marks in
// bad the corners whose insets take part in what does not.
@(private)
bevel_fits :: proc(o:^Outline,offsets:[]geom.Vec2,across:f32,bad:[]bool) -> bool {
    caps:Shape
    caps.point_count,caps.loop_count=u16(len(o.points)),u8(len(o.sizes))
    for size,l in o.sizes {caps.loops[l]=u16(size)}
    fits:=true
    for p,i in o.points {
        q:=ring_point(p,offsets[i],across)
        caps.points[i]=q
        if !finite2(q) {bad[o.marks[i].corner],fits=true,false}
    }
    if !fits {return false}
    way:=f64(math.sign(across))
    first:=0
    for size in o.sizes {
        for i in first..<first+size {
            j:=first+(i-first+1)%size
            a,c,d,e:=dvec(o.points[i]),dvec(o.points[j]),dvec(caps.points[j]),dvec(caps.points[i])
            along:=linalg.dot(c-a,d-e)
            if !(way*orient(a,c,d)>0 && way*orient(c,d,e)>0 && way*orient(d,e,a)>0 && way*orient(e,a,c)>0) ||
               !(along>EDGE_COS*linalg.length(c-a)*linalg.length(d-e)) {
                bad[o.marks[i].corner],bad[o.marks[j].corner],fits=true,true,false
            }
        }
        before,after:=loop_area(o.points[first:first+size]),loop_area(caps.points[first:first+size])
        if after==0 || (after>0)!=(before>0) {
            for mark in o.marks[first:first+size] {bad[mark.corner]=true}
            fits=false
        }
        first+=size
    }
    // Two edges that meet each fail their own check.
    for edge in 0..<len(o.points) {
        if !edge_clear(&caps,edge) {
            a,c:=edge_ends(&caps,edge)
            bad[o.marks[a].corner],bad[o.marks[c].corner],fits=true,true,false
        }
    }
    if fits && !loops_nested(&caps) {
        slice.fill(bad[o.source_sizes[0]:],true)
        fits=false
    }
    return fits
}

@(private)
ring_point :: #force_inline proc "contextless" (p,offset:geom.Vec2,across:f32) -> geom.Vec2 {
    return p+offset*across
}

// The height of a front ring: the back is its negative.
@(private)
ring_z :: #force_inline proc "contextless" (h,along,drop:f32) -> f32 {
    return h-along*drop
}

// Builds the drawn mesh of an Outline with a bevel into g.mesh: its caps
// inset, the rings of the profile on its front and back rims and its sides
// between them. The triangles of the caps, which come first; 0, with nothing
// built, when no inset fits.
@(private)
outline_bevel_build :: proc(s:^Shape,o:^Outline,rings:[]Bevel_Ring,smooth:f32,k:[2]f32,g:^Shape_Geometry) -> (cap_triangles:int) {
    h:=0.5*s.depth
    points,count:=o.points,len(rings)
    bulge:f32
    for ring in rings {bulge=max(bulge,-ring.across)}
    b:=bevel_insets(o,s.bevel,bulge)
    offsets:=make([]geom.Vec2,len(points),context.temp_allocator)
    caps:=make([]geom.Vec2,len(points),context.temp_allocator)
    triangles:=make([dynamic]u32,context.temp_allocator)
    bad:=make([]bool,len(o.source),context.temp_allocator)
    fits:=false
    for _ in 0..<BEVEL_TRIES {
        bevel_offsets(o,b,bulge,offsets)
        slice.fill(bad,false)
        if bevel_fits(o,offsets,1,bad) && (bulge==0 || bevel_fits(o,offsets,-bulge,bad)) {
            for p,i in points {caps[i]=ring_point(p,offsets[i],1)}
            clear(&triangles)
            if geom.polygon_triangulate(caps,o.sizes,&triangles)>0 {
                fits=true
                break
            }
            slice.fill(bad,true)
        }
        for halve,i in bad {
            if halve {b.insets[i]*=0.5}
        }
    }
    if !fits {return 0}
    drop:=min(s.bevel,(1-BEVEL_KEEP)*h)
    top:=ring_z(h,1,drop)
    // Per point and ring, the length of the profile from the side.
    arcs:=make([]f32,len(points)*count,context.temp_allocator)
    for i in 0..<len(points) {
        arc:=arcs[i*count:][:count]
        for r:=count-2;r>=0;r-=1 {
            step:=geom.Vec2{(rings[r].across-rings[r+1].across)*b.insets[o.marks[i].corner],(rings[r+1].along-rings[r].along)*drop}
            arc[r]=arc[r+1]+linalg.length(step)
        }
    }
    m:=&g.mesh
    n:=u32(len(points))
    for q in caps {
        append(&m.positions,geom.Vec3{q.x,q.y,h});append(&m.normals,geom.Vec3{0,0,1});append(&m.uvs,geom.Vec2{q.x,-q.y}*k)
    }
    for q in caps {
        append(&m.positions,geom.Vec3{q.x,q.y,-h});append(&m.normals,geom.Vec3{0,0,-1});append(&m.uvs,geom.Vec2{-q.x,-q.y}*k)
    }
    for i:=0;i<len(triangles);i+=3 {
        a,c,d:=triangles[i],triangles[i+1],triangles[i+2]
        append(&m.indices,a,c,d,n+a,n+d,n+c)
    }
    cap_triangles=len(m.indices)/3
    first:=0
    for size in o.sizes {
        for i in 0..<size {
            side:=outline_side(o,first,size,i,smooth)
            base:=u32(len(m.positions))
            for at,e in side.ends {
                p,out,u:=ring_point(points[at],offsets[at],rings[count-1].across),side.normals[e],side.u[e]*k.x
                append(&m.positions,geom.Vec3{p.x,p.y,-top},geom.Vec3{p.x,p.y,top})
                append(&m.normals,geom.Vec3{out.x,out.y,0},geom.Vec3{out.x,out.y,0})
                append(&m.uvs,geom.Vec2{u,2*top*k.y},geom.Vec2{u,0})
            }
            append(&m.indices,base,base+2,base+3,base,base+3,base+1)
            // The front band, then the back one: a vertex per ring and end.
            for face in 0..<2 {
                sign:=f32(1) if face==0 else -1
                base=u32(len(m.positions))
                for ring,r in rings {
                    for at,e in side.ends {
                        p,out:=ring_point(points[at],offsets[at],ring.across),side.normals[e]
                        // The normal of the profile scaled by the inset across and the drop along.
                        normal:=linalg.normalize0(geom.Vec3{out.x*ring.out*drop,out.y*ring.out*drop,sign*ring.up*b.insets[o.marks[at].corner]})
                        arc:=arcs[at*count+r]
                        v:=-arc*k.y if face==0 else (2*top+arc)*k.y
                        append(&m.positions,geom.Vec3{p.x,p.y,sign*ring_z(h,ring.along,drop)})
                        append(&m.normals,normal)
                        append(&m.uvs,geom.Vec2{side.u[e]*k.x,v})
                    }
                }
                for r in 0..<count-1 {
                    // A crease has two rings at one place.
                    if rings[r].across==rings[r+1].across && rings[r].along==rings[r+1].along {continue}
                    // Front: ring r is above r+1; back: below it.
                    lo,hi:=base+2*u32(r+1),base+2*u32(r)
                    if face==1 {lo,hi=hi,lo}
                    append(&m.indices,lo,lo+1,hi+1,lo,hi+1,hi)
                }
            }
        }
        first+=size
    }
    return
}
