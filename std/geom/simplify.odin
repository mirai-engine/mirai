package geom

import "base:intrinsics"
import "base:runtime"
import "core:math"

// Simplification by edge collapse with double-precision quadric error metrics,
// local volume preservation, and optimal interior vertex placement.
//
// Vertices with one position are the wedges of one place: a seam of attributes
// splits them. Each place has a kind (manifold, border, seam, complex, fringe,
// locked) that says what it may collapse onto; a collapse moves every wedge of
// a place onto a wedge of another. Without out_positions, output indices name
// input vertices at their original positions (subset mode). With out_positions,
// manifold-to-manifold collapses solve for a volume-preserving optimal position
// (with safe fallback through unconstrained Q^-1, edge segment, and endpoints)
// while locked, border, seam, complex, and fringe places keep their positions.
// Each pass ranks allowed collapses by quadric error (plus attribute quadrics),
// counting-sorts by the top bits of the error, and applies non-overlapping,
// flip-free collapses until the target, error limit, or pass goal is reached.
// Simplify_Poses adds to the error of a collapse its error in each pose the mesh
// takes, so a skinned mesh keeps what its bends need and its shape at rest hides.

Simplify_Option :: enum u8 {
    // Vertices on a border (an edge with a single triangle) do not move.
    Lock_Border,
    // The indices name a small part of the vertices: the work is that of the
    // part, and a relative error is relative to the extent of the part.
    Sparse,
    // target_error and the error returned are distances in the units of the
    // positions instead of shares of their extent.
    Error_Absolute,
    // Pieces of the mesh that do not touch go away whole once their size is
    // within the error, whatever stops collapses inside them.
    Prune,
    // More even triangles, at some cost in geometry and attributes.
    Regularize,
    Regularize_Light,
    // Collapses also cross the seams of attributes, except at vertices
    // flagged Protect.
    Permissive,
    // The error of the attributes of a place is at most the area it stands
    // for, so it reads as a distance as that of the positions does.
    Error_Clamped,
    // No collapse joins parts of the surface that only meet at it: it makes no
    // edge of more than two triangles and no triangle twice (the link condition).
    // Those already there stay. No piece goes whole, so more than the target may.
    Keep_Manifold,
}
Simplify_Options :: bit_set[Simplify_Option;u32]

Simplify_Vertex_Flag :: enum u8 {
    Lock,     // the vertex does not move
    Protect,  // its seam of attributes stays, also with Permissive
    Priority, // collapses away from it cost more
}
Simplify_Vertex :: bit_set[Simplify_Vertex_Flag;u8]

SIMPLIFY_MAX_ATTRIBUTES :: 32

// The joints of a vertex and their weights, of 255; those of weight 0 do not count.
Simplify_Skin :: struct {
    joints:[8]u16,
    weights:[8]u8,
}

// The mesh in the poses it is seen in, which weigh with its shape at rest.
Simplify_Poses :: struct {
    positions:[]Vec3,    // one per vertex of the mesh, pose after pose
    normals:[]Vec3,      // of unit length: empty, or as many
    skin:[]Simplify_Skin, // empty, or one per vertex: collapses between vertices the joints move apart cost more
}

// What the mean of the poses weighs against the shape at rest.
@(private="file") POSES_WEIGHT :: 3
// The shares of the extent of the mesh a change of 1 in a posed normal, and
// one of all the weight of a vertex to another joint, cost as moves.
@(private="file") POSES_NORMAL :: 0.024
@(private="file") POSES_SKIN :: 0.014

Simplify_Result :: struct {
    index_count:int,    // written to destination
    // The largest error of a collapse made, of positions, weighted attributes
    // and poses, by vertex_costs, in the units of target_error.
    result_error:f32,
    // That of the positions at rest alone, in the same units: how far the
    // surface moved. With nothing else to weigh it is result_error.
    position_error:f32,
}

Simplify_Error :: enum u8 {None,Invalid_Mesh,Invalid_Attributes,Invalid_Poses,Out_Of_Memory}

@(private="file") KIND_MANIFOLD :: u8(0) // on no seam and no border
@(private="file") KIND_BORDER   :: u8(1) // on no seam, with exactly two open edges
@(private="file") KIND_SEAM     :: u8(2) // on a seam of attributes with exactly two seam edges
@(private="file") KIND_COMPLEX  :: u8(3) // moves only with all its wedges onto one target
@(private="file") KIND_FRINGE   :: u8(4) // complex on a border: moves only onto another fringe
@(private="file") KIND_LOCKED   :: u8(5)
@(private="file") KIND_COUNT    :: 6

// Collapsing a place of the row kind onto one of the column kind keeps the
// kind of the target.
@(private="file")
CAN_COLLAPSE :: [KIND_COUNT][KIND_COUNT]u8{
    {1,1,1,1,1,1},
    {0,1,0,0,1,1},
    {0,0,1,0,0,1},
    {0,0,0,1,1,1},
    {0,0,0,0,1,0},
    {0,0,0,0,0,0},
}

// Whether an edge between places of these kinds is seen from both sides
// (on a seam, from the other side of the position-only surface).
@(private="file")
HAS_OPPOSITE :: [KIND_COUNT][KIND_COUNT]u8{
    {1,1,1,1,1,1},
    {1,0,1,0,0,0},
    {1,1,1,0,0,1},
    {1,0,0,0,0,0},
    {1,0,0,0,0,0},
    {1,0,1,0,0,0},
}

@(private="file") Adjacent :: struct {next,prev:u32}
// The half-edges that leave each vertex: those of v are data[offsets[v]:offsets[v+1]].
@(private="file") Edge_Adjacency :: struct {offsets:[]u32,data:[]Adjacent}

@(private="file") Vec3d :: [3]f64
// a00*x^2 + a11*y^2 + a22*z^2 + 2*(a10*xy + a20*xz + a21*yz) + 2*(b0*x + b1*y + b2*z) + c, of weight w
@(private="file") Quadric :: struct {a00,a11,a22,a10,a20,a21,b0,b1,b2,c,w:f64}
// gx*x + gy*y + gz*z + gw
@(private="file") Quadric_Grad :: struct {gx,gy,gz,gw:f64}
// Four f64 lanes: keeps the hot loops fast in unoptimized builds.
@(private="file") F4 :: #simd[4]f64

// v0 onto v1; bits holds whether both directions are allowed until the
// collapse is ranked, and then its error as f32 bits.
@(private="file") Collapse :: struct {v0,v1:u32,bits:u32}

@(private="file")
finite64 :: #force_inline proc "contextless" (x:f64) -> bool {return x-x==0}

@(private="file")
vec3d_dot :: #force_inline proc "contextless" (a,b:Vec3d) -> f64 {return a.x*b.x+a.y*b.y+a.z*b.z}

@(private="file")
vec3d_cross :: #force_inline proc "contextless" (a,b:Vec3d) -> Vec3d {
    return {a.y*b.z-a.z*b.y,a.z*b.x-a.x*b.z,a.x*b.y-a.y*b.x}
}

@(private="file")
error_to_bits :: #force_inline proc "contextless" (e:f64) -> u32 {
    if !(e>=0) || e>=f64(max(f32)) {return transmute(u32)max(f32)}
    return transmute(u32)f32(e)
}

@(private="file")
adjacency_update :: proc "contextless" (adjacency:^Edge_Adjacency,indices:[]u32,vertex_count:int,remap:[]u32) #no_bounds_check {
    offsets:=adjacency.offsets[1:]
    data:=adjacency.data
    for &count in offsets[:vertex_count] {count=0}
    for index in indices {
        v:=len(remap)>0?remap[index]:index
        offsets[v]+=1
    }
    offset:u32
    for i in 0..<vertex_count {
        count:=offsets[i]
        offsets[i]=offset
        offset+=count
    }
    for t in 0..<len(indices)/3 {
        a,b,c:=indices[t*3],indices[t*3+1],indices[t*3+2]
        if len(remap)>0 {a,b,c=remap[a],remap[b],remap[c]}
        data[offsets[a]]={b,c};offsets[a]+=1
        data[offsets[b]]={c,a};offsets[b]+=1
        data[offsets[c]]={a,b};offsets[c]+=1
    }
    adjacency.offsets[0]=0
}

@(private="file")
edges_of :: #force_inline proc "contextless" (adjacency:^Edge_Adjacency,v:u32) -> []Adjacent #no_bounds_check {
    return adjacency.data[adjacency.offsets[v]:adjacency.offsets[v+1]]
}

@(private="file")
hash_buckets :: proc "contextless" (count:int) -> int {
    buckets:=1
    for buckets<count+count/4 {buckets*=2}
    return buckets
}

@(private="file")
position_bits_hash :: #force_inline proc "contextless" (p:Vec3) -> u32 {
    x,y,z:=transmute(u32)p.x,transmute(u32)p.y,transmute(u32)p.z
    // Negative zero hashes as zero.
    x=x==0x80000000?0:x
    y=y==0x80000000?0:y
    z=z==0x80000000?0:z
    // Integer coordinates get entropy in the low bits.
    x~=x>>17
    y~=y>>17
    z~=z>>17
    return (x*73856093)~(y*19349663)~(z*83492791)
}

@(private="file")
sparse_position :: #force_inline proc "contextless" (positions:[]Vec3,sparse:[]u32,i:u32) -> Vec3 #no_bounds_check {
    return positions[len(sparse)>0?sparse[i]:i]
}

// remap[i] is the first vertex with the position of i; wedge[i] the next
// vertex with that position, in a cycle.
@(private="file")
position_remap_build :: proc(remap,wedge:[]u32,positions:[]Vec3,sparse:[]u32,scratch:runtime.Allocator) -> bool #no_bounds_check {
    vertex_count:=len(remap)
    table_size:=hash_buckets(vertex_count)
    table,failed:=make([]u32,table_size,scratch)
    if failed!=nil {return false}
    defer delete(table,scratch)
    for &entry in table {entry=NONE}
    hashmod:=table_size-1
    for i in 0..<vertex_count {
        p:=sparse_position(positions,sparse,u32(i))
        bucket:=int(position_bits_hash(p))&hashmod
        for probe in 0..=hashmod {
            item:=table[bucket]
            if item==NONE {
                table[bucket]=u32(i)
                remap[i]=u32(i)
                break
            }
            q:=sparse_position(positions,sparse,item)
            if q.x==p.x && q.y==p.y && q.z==p.z {
                remap[i]=item
                break
            }
            bucket=(bucket+probe+1)&hashmod
        }
    }
    if len(wedge)==0 {return true}
    for &w,i in wedge {w=u32(i)}
    for i in 0..<vertex_count {
        if remap[i]!=u32(i) {
            r:=remap[i]
            wedge[i]=wedge[r]
            wedge[r]=u32(i)
        }
    }
    return true
}

// Rewrites indices to the vertices they use, numbered in their first use,
// and gives the vertex each of those is.
@(private="file")
sparse_remap_build :: proc(indices:[]u32,vertex_count:int,scratch:runtime.Allocator) -> (remap:[]u32,ok:bool) #no_bounds_check {
    filter,failed:=make([]u8,(vertex_count+7)/8,scratch)
    if failed!=nil {return}
    unique:=0
    for index in indices {
        bit:=u8(1)<<(index%8)
        if filter[index/8]&bit==0 {unique+=1}
        filter[index/8]|=bit
    }
    delete(filter,scratch)
    remap,failed=make([]u32,unique,scratch)
    if failed!=nil {return}
    revremap_size:=hash_buckets(unique)
    revremap:[]u32
    revremap,failed=make([]u32,revremap_size,scratch)
    if failed!=nil {return}
    defer delete(revremap,scratch)
    for &entry in revremap {entry=NONE}
    hashmod:=revremap_size-1
    offset:u32
    for &index in indices {
        bucket:=int(index*0x5bd1e995)&hashmod
        for probe in 0..=hashmod {
            item:=revremap[bucket]
            if item==NONE {
                remap[offset]=index
                revremap[bucket]=offset
                index=offset
                offset+=1
                break
            }
            if remap[item]==index {
                index=item
                break
            }
            bucket=(bucket+probe+1)&hashmod
        }
    }
    return remap,true
}

@(private="file")
has_edge :: proc "contextless" (adjacency:^Edge_Adjacency,a,b:u32) -> bool #no_bounds_check {
    for edge in edges_of(adjacency,a) {
        if edge.next==b {return true}
    }
    return false
}

@(private="file")
has_edge_wedges :: proc "contextless" (adjacency:^Edge_Adjacency,a,b:u32,remap,wedge:[]u32) -> bool #no_bounds_check {
    v:=a
    for {
        for edge in edges_of(adjacency,v) {
            if remap[edge.next]==remap[b] {return true}
        }
        v=wedge[v]
        if v==a {break}
    }
    return false
}

@(private="file")
vertex_lock_of :: #force_inline proc "contextless" (vertex_lock:[]Simplify_Vertex,sparse:[]u32,i:u32) -> Simplify_Vertex #no_bounds_check {
    if len(vertex_lock)==0 {return {}}
    return vertex_lock[len(sparse)>0?sparse[i]:i]
}

@(private="file")
classify_vertices :: proc "contextless" (result:[]u8,loop,loopback:[]u32,adjacency:^Edge_Adjacency,remap,wedge:[]u32,vertex_lock:[]Simplify_Vertex,sparse:[]u32,options:Simplify_Options) #no_bounds_check {
    vertex_count:=len(result)
    for &l in loop {l=NONE}
    for &l in loopback {l=NONE}
    // Incoming and outgoing open edges: NONE without one, the vertex itself with more than one.
    openinc:=loopback
    openout:=loop
    for i in 0..<vertex_count {
        vertex:=u32(i)
        for edge in edges_of(adjacency,vertex) {
            target:=edge.next
            if target==vertex {
                // A degenerate triangle: its self edge would close the open edge of another.
                openinc[vertex]=vertex
                openout[vertex]=vertex
            } else if !has_edge(adjacency,target,vertex) {
                openinc[target]=openinc[target]==NONE?vertex:target
                openout[vertex]=openout[vertex]==NONE?target:vertex
            }
        }
    }
    for i in 0..<vertex_count {
        if remap[i]==u32(i) {
            if wedge[i]==u32(i) {
                openi,openo:=openinc[i],openout[i]
                if openi==NONE && openo==NONE {
                    result[i]=KIND_MANIFOLD
                } else if openi!=NONE && openo!=NONE && remap[openi]==remap[openo] && openi!=u32(i) {
                    // A half-seam: one vertex joined to both vertices of a seam.
                    result[i]=KIND_SEAM
                } else if openi!=u32(i) && openo!=u32(i) {
                    result[i]=KIND_BORDER
                } else {
                    result[i]=KIND_LOCKED
                }
            } else if wedge[wedge[i]]==u32(i) {
                w:=wedge[i]
                openiv,openov:=openinc[i],openout[i]
                openiw,openow:=openinc[w],openout[w]
                // A seam has one open half-edge per wedge, and they meet after remapping.
                if openiv!=NONE && openiv!=u32(i) && openov!=NONE && openov!=u32(i) &&
                   openiw!=NONE && openiw!=w && openow!=NONE && openow!=w &&
                   remap[openiv]==remap[openow] && remap[openov]==remap[openiw] && remap[openiv]!=remap[openov] {
                    result[i]=KIND_SEAM
                } else {
                    result[i]=KIND_LOCKED
                }
            } else {
                result[i]=KIND_LOCKED
            }
        } else {
            result[i]=result[remap[i]]
        }
    }
    if .Permissive in options {
        for i in 0..<vertex_count {
            if result[i]!=KIND_SEAM && result[i]!=KIND_LOCKED {continue}
            if remap[i]!=u32(i) {
                result[i]=result[remap[i]]
                continue
            }
            v:=u32(i)
            // Protect on any wedge keeps the place as it is.
            protect:=false
            for {
                protect||=.Protect in vertex_lock_of(vertex_lock,sparse,v)
                v=wedge[v]
                if v==u32(i) {break}
            }
            // An edge without its opposite puts the place on a border.
            border:=false
            for {
                for edge in edges_of(adjacency,v) {
                    border||=!has_edge_wedges(adjacency,edge.next,v,remap,wedge)
                }
                v=wedge[v]
                if v==u32(i) {break}
            }
            if !protect {result[i]=border?KIND_FRINGE:KIND_COMPLEX}
        }
    }
    if len(vertex_lock)>0 {
        // A lock on any wedge locks the place and all its wedges.
        for i in 0..<vertex_count {
            if .Lock in vertex_lock_of(vertex_lock,sparse,u32(i)) {result[remap[i]]=KIND_LOCKED}
        }
        for i in 0..<vertex_count {
            if result[remap[i]]==KIND_LOCKED {result[i]=KIND_LOCKED}
        }
    }
    if .Lock_Border in options {
        for &kind in result {
            if kind==KIND_BORDER || kind==KIND_FRINGE {kind=KIND_LOCKED}
        }
    }
}

// The positions in the box of the vertices scaled to [0,1] in f64 by its
// largest extent, which is returned with the corner of the box.
@(private="file")
rescale_positions :: proc "contextless" (result:[]Vec3d,positions:[]Vec3,vertex_count:int,sparse:[]u32) -> (extent:f64,offset:Vec3d) #no_bounds_check {
    minv:=Vec3d{max(f64),max(f64),max(f64)}
    maxv:=Vec3d{-max(f64),-max(f64),-max(f64)}
    for i in 0..<vertex_count {
        vp:=sparse_position(positions,sparse,u32(i))
        v:=Vec3d{f64(vp.x),f64(vp.y),f64(vp.z)}
        if len(result)>0 {result[i]=v}
        for j in 0..<3 {
            vj:=v[j]
            minv[j]=minv[j]>vj?vj:minv[j]
            maxv[j]=maxv[j]<vj?vj:maxv[j]
        }
    }
    extent=(maxv[0]-minv[0])<extent?extent:(maxv[0]-minv[0])
    extent=(maxv[1]-minv[1])<extent?extent:(maxv[1]-minv[1])
    extent=(maxv[2]-minv[2])<extent?extent:(maxv[2]-minv[2])
    if len(result)>0 {
        scale:=extent==0?f64(0):1/extent
        for &p in result[:vertex_count] {
            p.x=(p.x-minv[0])*scale
            p.y=(p.y-minv[1])*scale
            p.z=(p.z-minv[2])*scale
        }
    }
    return extent,minv
}

@(private="file")
quadric_add :: #force_inline proc "contextless" (q:^Quadric,r:Quadric) #no_bounds_check {
    r:=r
    to,from:=(^[11]f64)(q),(^[11]f64)(&r)
    intrinsics.unaligned_store((^F4)(&to[0]),intrinsics.unaligned_load((^F4)(&to[0]))+intrinsics.unaligned_load((^F4)(&from[0])))
    intrinsics.unaligned_store((^F4)(&to[4]),intrinsics.unaligned_load((^F4)(&to[4]))+intrinsics.unaligned_load((^F4)(&from[4])))
    to[8]+=from[8];to[9]+=from[9];to[10]+=from[10]
}

@(private="file")
grads_add :: #force_inline proc "contextless" (g,r:[]Quadric_Grad) #no_bounds_check {
    for k in 0..<len(g) {intrinsics.unaligned_store((^F4)(&g[k]),intrinsics.unaligned_load((^F4)(&g[k]))+intrinsics.unaligned_load((^F4)(&r[k])))}
}

@(private="file")
quadric_eval :: #force_inline proc "contextless" (q:^Quadric,v:Vec3d) -> f64 {
    rx:=(q.b0+q.a10*v.y)*2
    ry:=(q.b1+q.a21*v.z)*2
    rz:=(q.b2+q.a20*v.x)*2
    rx+=q.a00*v.x
    ry+=q.a11*v.y
    rz+=q.a22*v.z
    return q.c+rx*v.x+ry*v.y+rz*v.z
}

@(private="file")
quadric_error :: #force_inline proc "contextless" (q:^Quadric,v:Vec3d) -> f64 {
    r:=quadric_eval(q,v)
    if !finite64(r) {return max(f64)}
    s:=q.w==0?f64(0):1/q.w
    return r>0?r*s:0
}

@(private="file")
quadric_error_attributes :: #force_inline proc "contextless" (q:^Quadric,g:[]Quadric_Grad,v:Vec3d,va:[]f64,clamped:bool) -> f64 #no_bounds_check {
    r:=quadric_eval(q,v)
    // The terms of (eval(pos)-attr)^2 that depend on attr, four attributes
    // per lane group, each added to r in turn.
    k:=0
    position:=F4{v.x,v.y,v.z,1}
    for ;k+4<=len(g);k+=4 {
        gk:F4
        #unroll for j in 0..<4 {
            p:=intrinsics.unaligned_load((^F4)(&g[k+j]))*position
            gk=intrinsics.simd_replace(gk,j,intrinsics.simd_extract(p,0)+intrinsics.simd_extract(p,1)+intrinsics.simd_extract(p,2)+intrinsics.simd_extract(p,3))
        }
        a:=intrinsics.unaligned_load((^F4)(&va[k]))
        t:=a*(a*F4(q.w)-2*gk)
        r+=intrinsics.simd_extract(t,0)
        r+=intrinsics.simd_extract(t,1)
        r+=intrinsics.simd_extract(t,2)
        r+=intrinsics.simd_extract(t,3)
    }
    for ;k<len(g);k+=1 {
        a:=va[k]
        gk:=v.x*g[k].gx+v.y*g[k].gy+v.z*g[k].gz+g[k].gw
        r+=a*(a*q.w-2*gk)
    }
    // Not normalized by the weight, which keeps the scale of the edges.
    e:=finite64(r)?(r>0?r:0):max(f64)
    return clamped?(e<q.w?e:q.w):e
}

// Evaluates the attribute quadric at v using the analytic minimizing attributes
// s_k = (g_k . v + gw_k) / q.w.
@(private="file")
quadric_error_attributes_optimal :: #force_inline proc "contextless" (q:^Quadric,g:[]Quadric_Grad,v:Vec3d,clamped:bool) -> f64 #no_bounds_check {
    if !(q.w>1e-18) {return 0}
    r:=quadric_eval(q,v)
    inv_w:=1/q.w
    for k in 0..<len(g) {
        pgd:=v.x*g[k].gx+v.y*g[k].gy+v.z*g[k].gz+g[k].gw
        r-=(pgd*pgd)*inv_w
    }
    e:=finite64(r)?(r>0?r:0):max(f64)
    return clamped?(e<q.w?e:q.w):e
}

@(private="file")
quadric_from_plane :: #force_inline proc "contextless" (a,b,c,d,w:f64) -> (q:Quadric) {
    aw,bw,cw,dw:=a*w,b*w,c*w,d*w
    q.a00=a*aw;q.a11=b*bw;q.a22=c*cw
    q.a10=a*bw;q.a20=a*cw;q.a21=b*cw
    q.b0=a*dw;q.b1=b*dw;q.b2=c*dw
    q.c=d*dw
    q.w=w
    return
}

@(private="file")
quadric_from_point :: #force_inline proc "contextless" (x,y,z,w:f64) -> (q:Quadric) {
    q.a00,q.a11,q.a22=w,w,w
    q.b0=-x*w;q.b1=-y*w;q.b2=-z*w
    q.c=(x*x+y*y+z*z)*w
    q.w=w
    return
}

@(private="file")
normalize_f64 :: #force_inline proc "contextless" (v:^Vec3d) -> f64 {
    length:=math.sqrt(v.x*v.x+v.y*v.y+v.z*v.z)
    if length>0 {
        v.x/=length
        v.y/=length
        v.z/=length
    }
    return length
}

@(private="file")
quadric_from_triangle :: proc "contextless" (p0,p1,p2:Vec3d,weight:f64) -> Quadric {
    p10:=Vec3d{p1.x-p0.x,p1.y-p0.y,p1.z-p0.z}
    p20:=Vec3d{p2.x-p0.x,p2.y-p0.y,p2.z-p0.z}
    normal:=vec3d_cross(p10,p20)
    area:=normalize_f64(&normal)
    distance:=vec3d_dot(normal,p0)
    // The square root of the area scales the error linearly, which keeps silhouettes.
    return quadric_from_plane(normal.x,normal.y,normal.z,-distance,math.sqrt(area)*weight)
}

@(private="file")
quadric_from_triangle_edge :: proc "contextless" (p0,p1,p2:Vec3d,weight:f64) -> Quadric {
    p10:=Vec3d{p1.x-p0.x,p1.y-p0.y,p1.z-p0.z}
    lengthsq:=vec3d_dot(p10,p10)
    length:=math.sqrt(lengthsq)
    // The projection of p2-p0 on the unnormalized p1-p0, corrected by scaling p2-p0.
    p20:=Vec3d{p2.x-p0.x,p2.y-p0.y,p2.z-p0.z}
    p20p:=vec3d_dot(p20,p10)
    perp:=Vec3d{p20.x*lengthsq-p10.x*p20p,p20.y*lengthsq-p10.y*p20p,p20.z*lengthsq-p10.z*p20p}
    normalize_f64(&perp)
    distance:=vec3d_dot(perp,p0)
    // Weighted by the length of the edge, as a triangle by the square root of its area.
    return quadric_from_plane(perp.x,perp.y,perp.z,-distance,length*weight)
}

// The quadric of (eval(pos)-attr)^2 for each attribute, eval interpolating it
// over the triangle, weighted by the area: a change of 1 in a weighted
// attribute over a distance d costs about as a move of d.
@(private="file")
quadric_from_attributes :: proc "contextless" (g:[]Quadric_Grad,p0,p1,p2:Vec3d,va0,va1,va2:[]f64) -> (q:Quadric) #no_bounds_check {
    p10:=Vec3d{p1.x-p0.x,p1.y-p0.y,p1.z-p0.z}
    p20:=Vec3d{p2.x-p0.x,p2.y-p0.y,p2.z-p0.z}
    normal:=vec3d_cross(p10,p20)
    area:=math.sqrt(vec3d_dot(normal,normal))*0.5
    w:=area
    // Gradients from barycentric coordinates.
    v0:=p10
    v1:=p20
    d00:=vec3d_dot(v0,v0)
    d01:=vec3d_dot(v0,v1)
    d11:=vec3d_dot(v1,v1)
    denom:=d00*d11-d01*d01
    denomr:=denom==0?f64(0):1/denom
    gx1:=(d11*v0.x-d01*v1.x)*denomr
    gx2:=(d00*v1.x-d01*v0.x)*denomr
    gy1:=(d11*v0.y-d01*v1.y)*denomr
    gy2:=(d00*v1.y-d01*v0.y)*denomr
    gz1:=(d11*v0.z-d01*v1.z)*denomr
    gz2:=(d00*v1.z-d01*v0.z)*denomr
    q.w=w
    // a00,a11,a22,a10 and a20,a21,b0,b1 in lanes, each summed over the attributes in order.
    first,second:F4
    weight:=F4(w)
    for k in 0..<len(g) {
        a0,a1,a2:=va0[k],va1[k],va2[k]
        gx:=gx1*(a1-a0)+gx2*(a2-a0)
        gy:=gy1*(a1-a0)+gy2*(a2-a0)
        gz:=gz1*(a1-a0)+gz2*(a2-a0)
        gw:=a0-p0.x*gx-p0.y*gy-p0.z*gz
        first+=weight*(F4{gx,gy,gz,gy}*F4{gx,gy,gz,gx})
        second+=weight*(F4{gz,gz,gx,gy}*F4{gx,gy,gw,gw})
        q.b2+=w*(gz*gw)
        q.c+=w*(gw*gw)
        // The terms that depend on attr are added when the error is evaluated.
        intrinsics.unaligned_store((^F4)(&g[k]),weight*F4{gx,gy,gz,gw})
    }
    q.a00,q.a11,q.a22,q.a10=intrinsics.simd_extract(first,0),intrinsics.simd_extract(first,1),intrinsics.simd_extract(first,2),intrinsics.simd_extract(first,3)
    q.a20,q.a21,q.b0,q.b1=intrinsics.simd_extract(second,0),intrinsics.simd_extract(second,1),intrinsics.simd_extract(second,2),intrinsics.simd_extract(second,3)
    return
}

@(private="file")
fill_face_quadrics :: proc "contextless" (vertex_quadrics:[]Quadric,indices:[]u32,positions:[]Vec3d,remap:[]u32) #no_bounds_check {
    for t in 0..<len(indices)/3 {
        i0,i1,i2:=indices[t*3],indices[t*3+1],indices[t*3+2]
        q:=quadric_from_triangle(positions[i0],positions[i1],positions[i2],1)
        quadric_add(&vertex_quadrics[remap[i0]],q)
        quadric_add(&vertex_quadrics[remap[i1]],q)
        quadric_add(&vertex_quadrics[remap[i2]],q)
    }
}

// A small point quadric per place steadies the triangulation without
// changing the shape or the error.
@(private="file")
fill_vertex_quadrics :: proc "contextless" (vertex_quadrics:[]Quadric,positions:[]Vec3d,remap:[]u32,vertex_lock:[]Simplify_Vertex,sparse:[]u32,options:Simplify_Options) #no_bounds_check {
    factor:=.Regularize_Light in options?f64(1e-2):(.Regularize in options?f64(1e-1):f64(1e-7))
    for i in 0..<len(remap) {
        if remap[i]!=u32(i) {continue}
        priority:=.Priority in vertex_lock_of(vertex_lock,sparse,u32(i))
        p:=positions[i]
        w:=vertex_quadrics[i].w*(priority?1:factor)
        quadric_add(&vertex_quadrics[i],quadric_from_point(p.x,p.y,p.z,w))
    }
}

@(private="file")
fill_edge_quadrics :: proc "contextless" (vertex_quadrics:[]Quadric,indices:[]u32,positions:[]Vec3d,remap:[]u32,vertex_kind:[]u8,loop,loopback:[]u32) #no_bounds_check {
    NEXT :: [4]int{1,2,0,1}
    next:=NEXT
    for t in 0..<len(indices)/3 {
        i:=t*3
        for e in 0..<3 {
            i0:=indices[i+e]
            i1:=indices[i+next[e]]
            k0,k1:=vertex_kind[i0],vertex_kind[i1]
            // A manifold vertex is never on a border.
            if k0==KIND_MANIFOLD || k1==KIND_MANIFOLD {continue}
            if k0!=KIND_BORDER && k0!=KIND_SEAM && k0!=KIND_FRINGE && k1!=KIND_BORDER && k1!=KIND_SEAM && k1!=KIND_FRINGE {continue}
            // Border and seam ends must be on the same loop; edges to locked ends count too, for the error at corners.
            if (k0==KIND_BORDER || k0==KIND_SEAM) && loop[i0]!=i1 {continue}
            if (k1==KIND_BORDER || k1==KIND_SEAM) && loopback[i1]!=i0 {continue}
            // Fringes have no loops: their edges to fringes or locked ends get the quadric.
            if (k0==KIND_FRINGE || k1==KIND_FRINGE) && (k0==KIND_COMPLEX || k1==KIND_COMPLEX) {continue}
            i2:=indices[i+next[e+1]]
            // Borders keep their shape; seams may move more freely (the weight counts twice, once per side).
            EDGE_WEIGHT_SEAM :: 0.5
            EDGE_WEIGHT_BORDER :: 10
            edge_weight:=f64(EDGE_WEIGHT_SEAM if k0==KIND_SEAM || k1==KIND_SEAM else EDGE_WEIGHT_BORDER)
            q:=quadric_from_triangle_edge(positions[i0],positions[i1],positions[i2],edge_weight)
            qt:=quadric_from_triangle(positions[i0],positions[i1],positions[i2],edge_weight)
            // Mixed with the plane of the triangle to steady collapses both ways; both weigh as the edge.
            qt.w=0
            quadric_add(&q,qt)
            quadric_add(&vertex_quadrics[remap[i0]],q)
            quadric_add(&vertex_quadrics[remap[i1]],q)
        }
    }
}

@(private="file")
fill_attribute_quadrics :: proc "contextless" (attribute_quadrics:[]Quadric,attribute_gradients:[]Quadric_Grad,indices:[]u32,positions:[]Vec3d,attributes:[]f64,attribute_count:int) #no_bounds_check {
    g:[SIMPLIFY_MAX_ATTRIBUTES]Quadric_Grad
    n:=attribute_count
    for t in 0..<len(indices)/3 {
        i0,i1,i2:=int(indices[t*3]),int(indices[t*3+1]),int(indices[t*3+2])
        qa:=quadric_from_attributes(g[:n],positions[i0],positions[i1],positions[i2],attributes[i0*n:][:n],attributes[i1*n:][:n],attributes[i2*n:][:n])
        quadric_add(&attribute_quadrics[i0],qa)
        quadric_add(&attribute_quadrics[i1],qa)
        quadric_add(&attribute_quadrics[i2],qa)
        grads_add(attribute_gradients[i0*n:][:n],g[:n])
        grads_add(attribute_gradients[i1*n:][:n],g[:n])
        grads_add(attribute_gradients[i2*n:][:n],g[:n])
    }
}

// Whether triangle abc turns over when c moves to d.
@(private="file")
has_triangle_flip :: #force_inline proc "contextless" (a,b,c,d:Vec3d) -> bool {
    eb:=Vec3d{b.x-a.x,b.y-a.y,b.z-a.z}
    ec:=Vec3d{c.x-a.x,c.y-a.y,c.z-a.z}
    ed:=Vec3d{d.x-a.x,d.y-a.y,d.z-a.z}
    nbc:=vec3d_cross(eb,ec)
    nbd:=vec3d_cross(eb,ed)
    ndp:=vec3d_dot(nbc,nbd)
    abc:=vec3d_dot(nbc,nbc)
    abd:=vec3d_dot(nbd,nbd)
    // cos 75 degrees: at 90 a series of collapses could turn a triangle over.
    return ndp<=0.25*math.sqrt(abc*abd)
}

@(private="file")
has_triangle_flips :: proc "contextless" (adjacency:^Edge_Adjacency,positions:[]Vec3d,collapse_remap,remap:[]u32,i0,i1:u32) -> bool #no_bounds_check {
    v0,v1:=positions[i0],positions[i1]
    for edge in edges_of(adjacency,i0) {
        a,b:=remap[collapse_remap[edge.next]],remap[collapse_remap[edge.prev]]
        // Triangles this collapse or an earlier one removes.
        if a==i1 || b==i1 || a==b {continue}
        if has_triangle_flip(positions[a],positions[b],v0,v1) {return true}
    }
    return false
}

// Checks flips on both rings when both i0 and i1 move to p (before any collapses in the pass).
@(private="file")
has_triangle_flips_candidate :: proc "contextless" (adjacency:^Edge_Adjacency,positions:[]Vec3d,i0,i1:u32,p:Vec3d) -> bool #no_bounds_check {
    v0,v1:=positions[i0],positions[i1]
    for edge in edges_of(adjacency,i0) {
        a,b:=edge.next,edge.prev
        if a==i1 || b==i1 || a==b {continue}
        if has_triangle_flip(positions[a],positions[b],v0,p) {return true}
    }
    for edge in edges_of(adjacency,i1) {
        a,b:=edge.next,edge.prev
        if a==i0 || b==i0 || a==b {continue}
        if has_triangle_flip(positions[a],positions[b],v1,p) {return true}
    }
    return false
}

// Checks flips on both rings when both i0 and i1 move to p (accounting for earlier collapses in the pass).
@(private="file")
has_triangle_flips_pair :: proc "contextless" (adjacency:^Edge_Adjacency,positions:[]Vec3d,collapse_remap,remap:[]u32,i0,i1:u32,p:Vec3d) -> bool #no_bounds_check {
    v0,v1:=positions[i0],positions[i1]
    for edge in edges_of(adjacency,i0) {
        a,b:=remap[collapse_remap[edge.next]],remap[collapse_remap[edge.prev]]
        if a==i1 || b==i1 || a==b {continue}
        if has_triangle_flip(positions[a],positions[b],v0,p) {return true}
    }
    for edge in edges_of(adjacency,i1) {
        a,b:=remap[collapse_remap[edge.next]],remap[collapse_remap[edge.prev]]
        if a==i0 || b==i0 || a==b {continue}
        if has_triangle_flip(positions[a],positions[b],v1,p) {return true}
    }
    return false
}

@(private="file")
lup_factorize :: proc "contextless" ($N:int,a:^[N*N]f64,pivot:^[N]int,tol:f64) -> bool #no_bounds_check {
    for i in 0..<N {pivot[i]=i}
    for i in 0..<N {
        max_val:=abs(a[i*N+i])
        max_row:=i
        for r in i+1..<N {
            v:=abs(a[r*N+i])
            if v>max_val {
                max_val=v
                max_row=r
            }
        }
        if !(max_val>tol) {return false}
        if max_row!=i {
            pivot[i],pivot[max_row]=pivot[max_row],pivot[i]
            for c in 0..<N {
                a[i*N+c],a[max_row*N+c]=a[max_row*N+c],a[i*N+c]
            }
        }
        inv_diag:=1/a[i*N+i]
        for r in i+1..<N {
            a[r*N+i]*=inv_diag
            factor:=a[r*N+i]
            for c in i+1..<N {
                a[r*N+c]-=factor*a[i*N+c]
            }
        }
    }
    return true
}

@(private="file")
lup_solve :: proc "contextless" ($N:int,lu:^[N*N]f64,pivot:^[N]int,b:^[N]f64,x:^[N]f64) #no_bounds_check {
    for i in 0..<N {
        sum:=b[pivot[i]]
        for j in 0..<i {sum-=lu[i*N+j]*x[j]}
        x[i]=sum
    }
    for i:=N-1;i>=0;i-=1 {
        sum:=x[i]
        for j in i+1..<N {sum-=lu[i*N+j]*x[j]}
        x[i]=sum/lu[i*N+i]
    }
}

// Solves orig*x = b via partial-pivoting LUP with one iterative refinement pass.
// Rejects singular or severely ill-conditioned matrices using a scale-relative pivot floor.
@(private="file")
lup_solve_refined :: proc "contextless" ($N:int,orig:^[N*N]f64,b:^[N]f64,x:^[N]f64) -> bool #no_bounds_check {
    max_abs:f64
    for v in orig {
        av:=abs(v)
        if av>max_abs {max_abs=av}
    }
    if !(max_abs>1e-18) {return false}
    lu:=orig^
    pivot:[N]int
    if !lup_factorize(N,&lu,&pivot,max_abs*1e-10) {return false}
    lup_solve(N,&lu,&pivot,b,x)
    residual:[N]f64
    for i in 0..<N {
        sum:f64
        for j in 0..<N {sum+=orig[i*N+j]*x[j]}
        residual[i]=b[i]-sum
    }
    dx:[N]f64
    lup_solve(N,&lu,&pivot,&residual,&dx)
    for i in 0..<N {
        x[i]+=dx[i]
        if !finite64(x[i]) {return false}
    }
    return true
}

@(private="file")
in_neighborhood :: #force_inline proc "contextless" (p,bmin,bmax:Vec3d,diag_sq:f64) -> bool {
    if !finite64(p.x) || !finite64(p.y) || !finite64(p.z) {return false}
    dx:=p.x<bmin.x?bmin.x-p.x:(p.x>bmax.x?p.x-bmax.x:0)
    dy:=p.y<bmin.y?bmin.y-p.y:(p.y>bmax.y?p.y-bmax.y:0)
    dz:=p.z<bmin.z?bmin.z-p.z:(p.z>bmax.z?p.z-bmax.z:0)
    return dx*dx+dy*dy+dz*dz<=diag_sq
}

// The wedge of the place of target that a wedge v of a complex place moves
// to: the one its open edges lead to, guided by the loops.
@(private="file")
complex_target :: #force_inline proc "contextless" (v,target:u32,remap,loop,loopback:[]u32) -> u32 #no_bounds_check {
    r:=remap[target]
    if loop[v]!=NONE && remap[loop[v]]==r {return loop[v]}
    if loopback[v]!=NONE && remap[loopback[v]]==r {return loopback[v]}
    return target
}

@(private="file")
bound_edge_collapses :: proc "contextless" (adjacency:^Edge_Adjacency,vertex_count,index_count:int,vertex_kind:[]u8) -> int #no_bounds_check {
    dual_count:=0
    for i in 0..<vertex_count {
        k:=vertex_kind[i]
        e:=int(adjacency.offsets[i+1]-adjacency.offsets[i])
        dual_count+=(k==KIND_MANIFOLD || k==KIND_SEAM)?e:0
    }
    // Padded by 3 so that overflow is checked once per triangle.
    return (index_count-dual_count/2)+3
}

@(private="file")
pick_edge_collapses :: proc "contextless" (collapses:[]Collapse,indices:[]u32,remap:[]u32,vertex_kind:[]u8,loop,loopback:[]u32) -> int #no_bounds_check {
    can_collapse:=CAN_COLLAPSE
    has_opposite:=HAS_OPPOSITE
    NEXT :: [3]int{1,2,0}
    next:=NEXT
    collapse_count:=0
    for t in 0..<len(indices)/3 {
        // The bound is never reached; past it the rest is dropped.
        if collapse_count+3>len(collapses) {break}
        for e in 0..<3 {
            i0:=indices[t*3+e]
            i1:=indices[t*3+next[e]]
            // A zero-length edge, or what a collapse of complex topology leaves: kept, it holds the mesh together.
            if remap[i0]==remap[i1] {continue}
            k0,k1:=vertex_kind[i0],vertex_kind[i1]
            if can_collapse[k0][k1]|can_collapse[k1][k0]==0 {continue}
            // An edge seen from both sides is taken once.
            if has_opposite[k0][k1]!=0 && remap[i1]>remap[i0] {continue}
            // Ends on a border or a seam without an edge between them are on two loops.
            if (k0==KIND_BORDER || k0==KIND_SEAM) && k1!=KIND_MANIFOLD && loop[i0]!=i1 {continue}
            if (k1==KIND_BORDER || k1==KIND_SEAM) && k0!=KIND_MANIFOLD && loopback[i1]!=i0 {continue}
            if can_collapse[k0][k1]&can_collapse[k1][k0]!=0 {
                collapses[collapse_count]={i0,i1,1}
            } else {
                e0:=can_collapse[k0][k1]!=0?i0:i1
                e1:=can_collapse[k0][k1]!=0?i1:i0
                collapses[collapse_count]={e0,e1,0}
            }
            collapse_count+=1
        }
    }
    return collapse_count
}

// What the poses add to a collapse of a vertex onto another, once per place:
// how far the surface moves in them and how differently the joints move the two.
@(private="file")
rank_pose_error :: proc "contextless" (r:^Rank,v,target:u32) -> (error:f64) #no_bounds_check {
    for &pose in r.poses {error+=quadric_error(&pose.vertex_quadrics[r.remap[v]],pose.positions[target])}
    error*=r.pose_weight
    if len(r.skin)>0 {error+=skin_distance_squared(r.skin[v],r.skin[target])*(POSES_SKIN*POSES_SKIN)}
    return
}

// Half the squared distance between the weights two vertices give the joints: 1 between two of a joint each.
@(private="file")
skin_distance_squared :: proc "contextless" (a,b:Simplify_Skin) -> f64 {
    sum:=0
    for wa,i in a.weights {
        sum+=int(wa)*int(wa)
        for wb,j in b.weights {
            if a.joints[i]==b.joints[j] {sum-=2*int(wa)*int(wb)}
        }
    }
    for wb in b.weights {sum+=int(wb)*int(wb)}
    return f64(max(sum,0))/(2*255*255)
}

// The mesh in one of its poses, in the units of the positions at rest.
@(private="file")
Pose :: struct {
    positions:[]Vec3d,
    vertex_quadrics:[]Quadric, // of places
    // With normals: three weighted values per vertex and their quadrics.
    normals:[]f64,
    normal_quadrics:[]Quadric,
    normal_gradients:[]Quadric_Grad,
}

@(private="file")
Rank :: struct {
    adjacency:^Edge_Adjacency,
    positions:[]Vec3d,
    attributes:[]f64,
    vertex_quadrics:[]Quadric,
    attribute_quadrics:[]Quadric,
    attribute_gradients:[]Quadric_Grad,
    attribute_count:int,
    remap,wedge:[]u32,
    vertex_kind:[]u8,
    loop,loopback:[]u32,
    collapse_positions:[]Vec3d,
    collapse_placed:[]u8,
    poses:[]Pose,
    pose_weight:f64, // of each
    skin:[]Simplify_Skin,
    costs:[]f32,     // of vertices, by which their squared error is multiplied
    clamped:bool,
    update_positions:bool,
    update_attributes:bool,
}

// The error of what a wedge holds of its own when it takes that of target: its attributes, and its normals in the poses.
@(private="file")
rank_attribute_error :: #force_inline proc "contextless" (r:^Rank,v,target:u32) -> (error:f64) #no_bounds_check {
    n:=r.attribute_count
    if n>0 {error=quadric_error_attributes(&r.attribute_quadrics[v],r.attribute_gradients[int(v)*n:][:n],r.positions[target],r.attributes[int(target)*n:][:n],r.clamped)}
    for &pose in r.poses {
        if len(pose.normals)==0 {continue}
        error+=r.pose_weight*quadric_error_attributes(&pose.normal_quadrics[v],pose.normal_gradients[int(v)*3:][:3],pose.positions[target],pose.normals[int(target)*3:][:3],r.clamped)
    }
    return
}

// Evaluates combined position + attribute error at candidate point p for a
// manifold pair (i0, i1). When attributes are not updated, selects whichever
// endpoint's attributes yield lower error (setting keep_i0 accordingly).
@(private="file")
eval_placed_error :: #force_inline proc "contextless" (r:^Rank,q:^Quadric,qa:^Quadric,ga:[]Quadric_Grad,i0,i1:u32,p:Vec3d) -> (err:f64,keep_i0:bool) #no_bounds_check {
    err=quadric_error(q,p)
    if r.attribute_count>0 {
        if r.update_attributes {
            err+=quadric_error_attributes_optimal(qa,ga,p,r.clamped)
        } else {
            n:=r.attribute_count
            e1:=quadric_error_attributes(qa,ga,p,r.attributes[int(i1)*n:][:n],r.clamped)
            e0:=quadric_error_attributes(qa,ga,p,r.attributes[int(i0)*n:][:n],r.clamped)
            if e0<e1 {
                err+=e0
                keep_i0=true
            } else {
                err+=e1
            }
        }
    }
    return
}

// Solves optimal interior placement for a manifold-to-manifold collapse (i0, i1):
// 1) Volume-preserving 4x4 KKT solve on the exact local 2-ring volume hyperplane,
// 2) Unconstrained 3x3 Q^-1 solve,
// 3) Optimal point along edge segment [p0, p1],
// 4) Midpoint / best endpoint fallback.
@(private="file")
optimize_collapse_position :: proc "contextless" (r:^Rank,i0,i1:u32) -> (p_best:Vec3d,err_best:f64,placed:bool,keep_i0:bool) #no_bounds_check {
    p0,p1:=r.positions[i0],r.positions[i1]
    mid:=Vec3d{(p0.x+p1.x)*0.5,(p0.y+p1.y)*0.5,(p0.z+p1.z)*0.5}

    q:=r.vertex_quadrics[i0]
    quadric_add(&q,r.vertex_quadrics[i1])

    qa:Quadric
    ga:[SIMPLIFY_MAX_ATTRIBUTES]Quadric_Grad
    n:=r.attribute_count
    if n>0 {
        qa=r.attribute_quadrics[i0]
        quadric_add(&qa,r.attribute_quadrics[i1])
        g0:=r.attribute_gradients[int(i0)*n:][:n]
        g1:=r.attribute_gradients[int(i1)*n:][:n]
        for k in 0..<n {
            intrinsics.unaligned_store((^F4)(&ga[k]),intrinsics.unaligned_load((^F4)(&g0[k]))+intrinsics.unaligned_load((^F4)(&g1[k])))
        }
    }

    // Baseline endpoint errors (target stays at original position).
    ep1_pos:=quadric_error(&q,p1)
    ep0_pos:=quadric_error(&q,p0)
    ep1:=ep1_pos+(n>0?quadric_error_attributes(&qa,ga[:n],p1,r.attributes[int(i1)*n:][:n],r.clamped):0)
    ep0:=ep0_pos+(n>0?quadric_error_attributes(&qa,ga[:n],p0,r.attributes[int(i0)*n:][:n],r.clamped):0)
    if ep0<ep1 {
        p_best,err_best,keep_i0=p0,ep0,true
    } else {
        p_best,err_best,keep_i0=p1,ep1,false
    }
    max_ep_pos:=ep0_pos>ep1_pos?ep0_pos:ep1_pos

    if !(q.w>1e-18) {return}

    // Single pass over both rings: 1-ring AABB, boundary adjacency, and exact
    // local volume constraint nv . (p - mid) = vol_old (each 2-ring triangle once).
    bmin:=Vec3d{p0.x<p1.x?p0.x:p1.x,p0.y<p1.y?p0.y:p1.y,p0.z<p1.z?p0.z:p1.z}
    bmax:=Vec3d{p0.x>p1.x?p0.x:p1.x,p0.y>p1.y?p0.y:p1.y,p0.z>p1.z?p0.z:p1.z}
    nv:Vec3d
    vol_old:f64
    area_sum:f64
    touches_constraint:=false
    q0:=Vec3d{p0.x-mid.x,p0.y-mid.y,p0.z-mid.z}
    q1:=Vec3d{p1.x-mid.x,p1.y-mid.y,p1.z-mid.z}
    for edge in edges_of(r.adjacency,i0) {
        a,b:=edge.next,edge.prev
        if r.vertex_kind[a]!=KIND_MANIFOLD || r.vertex_kind[b]!=KIND_MANIFOLD {touches_constraint=true}
        pa,pb:=r.positions[a],r.positions[b]
        if pa.x<bmin.x {bmin.x=pa.x};if pa.x>bmax.x {bmax.x=pa.x}
        if pa.y<bmin.y {bmin.y=pa.y};if pa.y>bmax.y {bmax.y=pa.y}
        if pa.z<bmin.z {bmin.z=pa.z};if pa.z>bmax.z {bmax.z=pa.z}
        qa_v:=Vec3d{pa.x-mid.x,pa.y-mid.y,pa.z-mid.z}
        qb_v:=Vec3d{pb.x-mid.x,pb.y-mid.y,pb.z-mid.z}
        cr:=vec3d_cross(qa_v,qb_v)
        vol_old+=vec3d_dot(q0,cr)
        if a!=i1 && b!=i1 && a!=b {
            nv.x+=cr.x;nv.y+=cr.y;nv.z+=cr.z
            e1:=Vec3d{pa.x-p0.x,pa.y-p0.y,pa.z-p0.z}
            e2:=Vec3d{pb.x-p0.x,pb.y-p0.y,pb.z-p0.z}
            tn:=vec3d_cross(e1,e2)
            area_sum+=math.sqrt(vec3d_dot(tn,tn))
        }
    }
    for edge in edges_of(r.adjacency,i1) {
        a,b:=edge.next,edge.prev
        if r.vertex_kind[a]!=KIND_MANIFOLD || r.vertex_kind[b]!=KIND_MANIFOLD {touches_constraint=true}
        pa,pb:=r.positions[a],r.positions[b]
        if pa.x<bmin.x {bmin.x=pa.x};if pa.x>bmax.x {bmax.x=pa.x}
        if pa.y<bmin.y {bmin.y=pa.y};if pa.y>bmax.y {bmax.y=pa.y}
        if pa.z<bmin.z {bmin.z=pa.z};if pa.z>bmax.z {bmax.z=pa.z}
        if a==i0 || b==i0 || a==b {continue}
        qa_v:=Vec3d{pa.x-mid.x,pa.y-mid.y,pa.z-mid.z}
        qb_v:=Vec3d{pb.x-mid.x,pb.y-mid.y,pb.z-mid.z}
        cr:=vec3d_cross(qa_v,qb_v)
        vol_old+=vec3d_dot(q1,cr)
        nv.x+=cr.x;nv.y+=cr.y;nv.z+=cr.z
        e1:=Vec3d{pa.x-p1.x,pa.y-p1.y,pa.z-p1.z}
        e2:=Vec3d{pb.x-p1.x,pb.y-p1.y,pb.z-p1.z}
        tn:=vec3d_cross(e1,e2)
        area_sum+=math.sqrt(vec3d_dot(tn,tn))
    }
    diag:=Vec3d{bmax.x-bmin.x,bmax.y-bmin.y,bmax.z-bmin.z}
    diag_sq:=vec3d_dot(diag,diag)
    if !(diag_sq>1e-18) {return}
    // Keep vertices adjacent to borders/seams/locks strictly inside their 1-ring AABB
    // so they cannot overhang a seam or boundary; free interior pairs may lift slightly
    // along the outward normal to conserve volume.
    box_tol_sq:=touches_constraint?f64(0):diag_sq*0.0625
    edge_vec:=Vec3d{p1.x-p0.x,p1.y-p0.y,p1.z-p0.z}
    edge_len_sq:=vec3d_dot(edge_vec,edge_vec)
    max_move_sq:=edge_len_sq>1e-18?edge_len_sq:diag_sq

    // Combined 3x3 Hessian M and RHS for M*p = rhs, in distance^2 units.
    inv_w:=1/q.w
    m00,m11,m22:=q.a00*inv_w,q.a11*inv_w,q.a22*inv_w
    m01,m02,m12:=q.a10*inv_w,q.a20*inv_w,q.a21*inv_w
    rhs:=Vec3d{-q.b0*inv_w,-q.b1*inv_w,-q.b2*inv_w}
    if n>0 && r.update_attributes && qa.w>1e-12 {
        // Schur complement eliminating optimal attributes s = (g . p + gw) / qa.w.
        inv_aw:=1/qa.w
        bb00,bb11,bb22,bb01,bb02,bb12:f64
        bd0,bd1,bd2:f64
        for k in 0..<n {
            gk:=ga[k]
            bb00+=gk.gx*gk.gx;bb11+=gk.gy*gk.gy;bb22+=gk.gz*gk.gz
            bb01+=gk.gx*gk.gy;bb02+=gk.gx*gk.gz;bb12+=gk.gy*gk.gz
            bd0+=gk.gx*gk.gw;bd1+=gk.gy*gk.gw;bd2+=gk.gz*gk.gw
        }
        m00+=qa.a00-bb00*inv_aw;m11+=qa.a11-bb11*inv_aw;m22+=qa.a22-bb22*inv_aw
        m01+=qa.a10-bb01*inv_aw;m02+=qa.a20-bb02*inv_aw;m12+=qa.a21-bb12*inv_aw
        rhs.x+=bd0*inv_aw-qa.b0;rhs.y+=bd1*inv_aw-qa.b1;rhs.z+=bd2*inv_aw-qa.b2
    }

    // Rebase to d = p - mid to eliminate offset cancellation in the linear solve.
    m_mid:=Vec3d{
        m00*mid.x+m01*mid.y+m02*mid.z,
        m01*mid.x+m11*mid.y+m12*mid.z,
        m02*mid.x+m12*mid.y+m22*mid.z,
    }
    rhs_d:=Vec3d{rhs.x-m_mid.x,rhs.y-m_mid.y,rhs.z-m_mid.z}

    // 1) Volume-preserving 4x4 KKT solve when the 2-ring normal is well-conditioned.
    nv_sq:=vec3d_dot(nv,nv)
    if nv_sq>1e-6*area_sum*area_sum && nv_sq>1e-24 {
        m_scale:=(abs(m00)+abs(m11)+abs(m22))*(1.0/3.0)
        if m_scale>1e-18 {
            inv_nv:=1/math.sqrt(nv_sq)
            // Equilibrate constraint row/col to M's scale for resolution-independent conditioning.
            vx,vy,vz:=nv.x*inv_nv*m_scale,nv.y*inv_nv*m_scale,nv.z*inv_nv*m_scale
            vrhs:=(vol_old*inv_nv)*m_scale
            mat4:=[16]f64{
                m00,m01,m02,vx,
                m01,m11,m12,vy,
                m02,m12,m22,vz,
                vx, vy, vz, 0,
            }
            rhs4:=[4]f64{rhs_d.x,rhs_d.y,rhs_d.z,vrhs}
            sol4:[4]f64
            if lup_solve_refined(4,&mat4,&rhs4,&sol4) {
                d:=Vec3d{sol4[0],sol4[1],sol4[2]}
                p:=Vec3d{mid.x+d.x,mid.y+d.y,mid.z+d.z}
                if vec3d_dot(d,d)<=max_move_sq && in_neighborhood(p,bmin,bmax,box_tol_sq) && !has_triangle_flips_candidate(r.adjacency,r.positions,i0,i1,p) {
                    pos_err:=quadric_error(&q,p)
                    // Reject pathological volume-constraint fights on sharp folds.
                    if pos_err<=4*max_ep_pos+1e-12 {
                        err,k0:=eval_placed_error(r,&q,&qa,ga[:n],i0,i1,p)
                        if r.attribute_count==0 || r.update_attributes || err<=err_best {
                            return p,err,true,k0
                        }
                    }
                }
            }
        }
    }

    // 2) Unconstrained 3x3 Q^-1 solve.
    mat3:=[9]f64{
        m00,m01,m02,
        m01,m11,m12,
        m02,m12,m22,
    }
    rhs3:=[3]f64{rhs_d.x,rhs_d.y,rhs_d.z}
    sol3:[3]f64
    if lup_solve_refined(3,&mat3,&rhs3,&sol3) {
        d:=Vec3d{sol3[0],sol3[1],sol3[2]}
        p:=Vec3d{mid.x+d.x,mid.y+d.y,mid.z+d.z}
        if vec3d_dot(d,d)<=max_move_sq && in_neighborhood(p,bmin,bmax,box_tol_sq) && !has_triangle_flips_candidate(r.adjacency,r.positions,i0,i1,p) {
            err,k0:=eval_placed_error(r,&q,&qa,ga[:n],i0,i1,p)
            if err<=err_best {return p,err,true,k0}
        }
    }

    // 3) Optimal point along the edge segment [p0, p1].
    e:=Vec3d{p1.x-p0.x,p1.y-p0.y,p1.z-p0.z}
    me:=Vec3d{
        m00*e.x+m01*e.y+m02*e.z,
        m01*e.x+m11*e.y+m12*e.z,
        m02*e.x+m12*e.y+m22*e.z,
    }
    denom:=vec3d_dot(e,me)
    if denom>1e-18 {
        mp0:=Vec3d{
            m00*p0.x+m01*p0.y+m02*p0.z,
            m01*p0.x+m11*p0.y+m12*p0.z,
            m02*p0.x+m12*p0.y+m22*p0.z,
        }
        t:=vec3d_dot(e,Vec3d{rhs.x-mp0.x,rhs.y-mp0.y,rhs.z-mp0.z})/denom
        if finite64(t) {
            if t<0 {t=0} else if t>1 {t=1}
            if t>1e-6 && t<1-1e-6 {
                p:=Vec3d{p0.x+e.x*t,p0.y+e.y*t,p0.z+e.z*t}
                if !has_triangle_flips_candidate(r.adjacency,r.positions,i0,i1,p) {
                    err,k0:=eval_placed_error(r,&q,&qa,ga[:n],i0,i1,p)
                    if err<err_best {return p,err,true,k0}
                }
            }
        }
    }

    // 4) Midpoint fallback if strictly better than both endpoints and flip-free.
    if !has_triangle_flips_candidate(r.adjacency,r.positions,i0,i1,mid) {
        err,k0:=eval_placed_error(r,&q,&qa,ga[:n],i0,i1,mid)
        if err<err_best {return mid,err,true,k0}
    }

    return
}

@(private="file")
rank_edge_collapses :: proc "contextless" (r:^Rank,collapses:[]Collapse) #no_bounds_check {
    for &c,idx in collapses {
        i0,i1:=c.v0,c.v1
        bidi:=c.bits!=0
        if r.update_positions {r.collapse_placed[idx]=0}
        // Only free interior manifold pairs move off input vertex positions;
        // locked, border, seam, complex, and fringe targets keep their exact positions.
        if r.update_positions && bidi && r.vertex_kind[i0]==KIND_MANIFOLD {
            p,err,placed,keep_i0:=optimize_collapse_position(r,i0,i1)
            if len(r.costs)>0 {err*=f64(max(r.costs[r.remap[i0]],r.costs[r.remap[i1]]))}
            c.v0=keep_i0?i1:i0
            c.v1=keep_i0?i0:i1
            c.bits=error_to_bits(err)
            if placed {
                r.collapse_positions[idx]=p
                r.collapse_placed[idx]=1
            }
            continue
        }
        ei:=quadric_error(&r.vertex_quadrics[r.remap[i0]],r.positions[i1])
        ej:=bidi?quadric_error(&r.vertex_quadrics[r.remap[i1]],r.positions[i0]):max(f64)
        if len(r.poses)>0 {
            ei+=rank_pose_error(r,i0,i1)
            ej+=bidi?rank_pose_error(r,i1,i0):0
        }
        if r.attribute_count>0 || len(r.poses)>0 {
            ei+=rank_attribute_error(r,i0,i1)
            ej+=bidi?rank_attribute_error(r,i1,i0):0
            if r.vertex_kind[i0]==KIND_SEAM {
                // The other side of the seam: the loops find it, as the target may be locked with more than two wedges.
                s0:=r.wedge[i0]
                s1:=r.loop[i0]==i1?r.loopback[s0]:r.loop[s0]
                s1=s1!=NONE?s1:r.wedge[i1]
                ei+=rank_attribute_error(r,s0,s1)
                ej+=bidi?rank_attribute_error(r,s1,s0):0
            } else {
                // Every wedge of a complex place moves, each to its own target.
                if r.vertex_kind[i0]==KIND_COMPLEX || r.vertex_kind[i0]==KIND_FRINGE {
                    for v:=r.wedge[i0];v!=i0;v=r.wedge[v] {
                        ei+=rank_attribute_error(r,v,complex_target(v,i1,r.remap,r.loop,r.loopback))
                    }
                }
                if (r.vertex_kind[i1]==KIND_COMPLEX || r.vertex_kind[i1]==KIND_FRINGE) && bidi {
                    for v:=r.wedge[i1];v!=i1;v=r.wedge[v] {
                        ej+=rank_attribute_error(r,v,complex_target(v,i0,r.remap,r.loop,r.loopback))
                    }
                }
            }
        }
        if len(r.costs)>0 {
            ei*=f64(r.costs[r.remap[i0]])
            ej*=f64(r.costs[r.remap[i1]])
        }
        rev:=bidi && ej<ei
        c.v0=rev?i1:i0
        c.v1=rev?i0:i1
        c.bits=error_to_bits(ej<ei?ej:ei)
    }
}

// A counting sort by the top 12 bits of the error (8 of exponent, 4 of
// mantissa); errors far above 1 share the last bin.
@(private="file")
sort_edge_collapses :: proc "contextless" (sort_order:[]u32,collapses:[]Collapse) #no_bounds_check {
    SORT_BITS :: 12
    SORT_BINS :: 2048+512
    histogram:[SORT_BINS]u32
    for c in collapses {
        key:=(c.bits<<1)>>(32-SORT_BITS)
        key=key<SORT_BINS?key:SORT_BINS-1
        histogram[key]+=1
    }
    sum:u32
    for &count in histogram {
        n:=count
        count=sum
        sum+=n
    }
    for c,i in collapses {
        key:=(c.bits<<1)>>(32-SORT_BITS)
        key=key<SORT_BINS?key:SORT_BINS-1
        sort_order[histogram[key]]=u32(i)
        histogram[key]+=1
    }
}

@(private="file")
collapse_error :: #force_inline proc "contextless" (c:Collapse) -> f64 {return f64(transmute(f32)c.bits)}

// Whether the collapse of place u onto v joins only triangles around their edge,
// after the collapses of the pass so far: every place next to both is across
// the edge in one of its triangles, and no triangle of u has its other two
// corners in one of v. fringe: u is on a border, which its loops do not follow.
@(private="file")
link_holds :: proc "contextless" (adjacency:^Edge_Adjacency,collapse_remap,remap:[]u32,u,v:u32,fringe:bool) -> bool #no_bounds_check {
    across:=[2]u32{NONE,NONE}
    count:=0
    for edge in edges_of(adjacency,u) {
        a,b:=remap[collapse_remap[edge.next]],remap[collapse_remap[edge.prev]]
        if a==b || a!=v && b!=v {continue}
        if count==2 {return false}
        across[count]=a==v?b:a
        count+=1
    }
    // An edge inside the surface between two places of its border would pinch it.
    if count==0 || across[0]==across[1] || count==2 && fringe {return false}
    others:=false
    for edge in edges_of(adjacency,u) {
        a,b:=remap[collapse_remap[edge.next]],remap[collapse_remap[edge.prev]]
        if a==b || a==v || b==v {continue}
        others=true
        for other in edges_of(adjacency,v) {
            c,d:=remap[collapse_remap[other.next]],remap[collapse_remap[other.prev]]
            if c==d || c==u || d==u {continue}
            on_a,on_b:=a==c || a==d,b==c || b==d
            if on_a && on_b {return false}
            if on_a && a!=across[0] && a!=across[1] || on_b && b!=across[0] && b!=across[1] {return false}
        }
    }
    if others {return true}
    // A piece does not go whole: v keeps a triangle.
    for edge in edges_of(adjacency,v) {
        a,b:=remap[collapse_remap[edge.next]],remap[collapse_remap[edge.prev]]
        if a!=b && a!=u && b!=u {return true}
    }
    return false
}

@(private="file")
perform_edge_collapses :: proc "contextless" (collapse_remap:[]u32,collapse_locked:[]u8,collapses:[]Collapse,collapse_order:[]u32,remap,wedge:[]u32,vertex_kind:[]u8,loop,loopback:[]u32,positions:[]Vec3d,collapse_positions:[]Vec3d,collapse_placed,vertex_moved,moved_pass:[]u8,adjacency:^Edge_Adjacency,triangle_collapse_goal:int,error_limit:f64,keep_manifold:bool,result_error:^f64) -> int #no_bounds_check {
    collapse_count:=len(collapses)
    edge_collapses:=0
    triangle_collapses:=0
    // Most collapses remove two triangles: an estimate that bounds the error of the pass.
    edge_collapse_goal:=triangle_collapse_goal/2
    for i in 0..<collapse_count {
        idx:=collapse_order[i]
        c:=collapses[idx]
        error:=collapse_error(c)
        if error>error_limit {break}
        if triangle_collapses>=triangle_collapse_goal {break}
        // Collapses that share places with one made are skipped, so the error a pass accepts grows by a factor.
        error_goal:=edge_collapse_goal<collapse_count?1.5*collapse_error(collapses[collapse_order[edge_collapse_goal]]):max(f64)
        // Each collapse locks about 6 others: a pass ends early only past a sixth of its goal.
        if error>error_goal && error>result_error^ && triangle_collapses>triangle_collapse_goal/6 {break}
        i0,i1:=c.v0,c.v1
        r0,r1:=remap[i0],remap[i1]
        kind:=vertex_kind[i0]
        // A place moves once per pass, and nothing moves onto a place that moved.
        if collapse_locked[r0]|collapse_locked[r1]!=0 {continue}
        if keep_manifold && !link_holds(adjacency,collapse_remap,remap,r0,r1,kind==KIND_FRINGE) {
            edge_collapse_goal+=1
            continue
        }
        placed:=len(collapse_placed)>0 && collapse_placed[idx]!=0
        if placed {
            if has_triangle_flips_pair(adjacency,positions,collapse_remap,remap,r0,r1,collapse_positions[idx]) {
                edge_collapse_goal+=1
                continue
            }
        } else {
            if has_triangle_flips(adjacency,positions,collapse_remap,remap,r0,r1) {
                // An invalid collapse does not count towards the goal.
                edge_collapse_goal+=1
                continue
            }
        }
        if kind==KIND_COMPLEX || kind==KIND_FRINGE {
            collapse_remap[i0]=i1
            for v:=wedge[i0];v!=i0;v=wedge[v] {collapse_remap[v]=complex_target(v,i1,remap,loop,loopback)}
        } else if kind==KIND_SEAM {
            // Both sides of the seam move together.
            s0:=wedge[i0]
            s1:=loop[i0]==i1?loopback[s0]:loop[s0]
            s1=s1!=NONE?s1:wedge[i1]
            collapse_remap[i0]=i1
            collapse_remap[s0]=s1
        } else {
            collapse_remap[i0]=i1
            if placed {
                positions[r1]=collapse_positions[idx]
                vertex_moved[r1]=1
                moved_pass[r1]=1
            }
        }
        collapse_locked[r0]=1
        collapse_locked[r1]=1
        // A border collapse removes one triangle; fringes count as two to be safe.
        triangle_collapses+=kind==KIND_BORDER?1:2
        edge_collapses+=1
        result_error^=result_error^<error?error:result_error^
    }
    return edge_collapses
}

@(private="file")
update_quadrics :: proc "contextless" (collapse_remap:[]u32,vertex_quadrics,attribute_quadrics:[]Quadric,attribute_gradients:[]Quadric_Grad,vertex_attributes:[]f64,attribute_count:int,positions:[]Vec3d,remap:[]u32,moved_pass:[]u8,update_attributes:bool,vertex_error:^f64=nil) #no_bounds_check {
    n:=attribute_count
    for i in 0..<len(collapse_remap) {
        if collapse_remap[i]==u32(i) {continue}
        i0:=u32(i)
        i1:=collapse_remap[i]
        r0,r1:=remap[i0],remap[i1]
        // The quadric of a place is added once, with its first vertex.
        if i0==r0 {quadric_add(&vertex_quadrics[r1],vertex_quadrics[r0])}
        moved:=len(moved_pass)>0 && moved_pass[r1]!=0
        if n>0 {
            quadric_add(&attribute_quadrics[i1],attribute_quadrics[i0])
            grads_add(attribute_gradients[int(i1)*n:][:n],attribute_gradients[int(i0)*n:][:n])
            if moved && update_attributes && attribute_quadrics[i1].w>1e-12 {
                inv_w:=1/attribute_quadrics[i1].w
                p:=positions[r1]
                g:=attribute_gradients[int(i1)*n:][:n]
                va:=vertex_attributes[int(i1)*n:][:n]
                for k in 0..<n {
                    s:=(p.x*g[k].gx+p.y*g[k].gy+p.z*g[k].gz+g[k].gw)*inv_w
                    if finite64(s) {va[k]=s}
                }
            }
        }
        if vertex_error!=nil && i0==r0 {
            derr:=moved?quadric_error(&vertex_quadrics[r1],positions[r1]):quadric_error(&vertex_quadrics[r0],positions[r1])
            vertex_error^=vertex_error^<derr?derr:vertex_error^
        }
    }
}

@(private="file")
remap_index_buffer :: proc "contextless" (indices:[]u32,collapse_remap,remap:[]u32) -> int #no_bounds_check {
    write:=0
    for t in 0..<len(indices)/3 {
        v0:=collapse_remap[indices[t*3]]
        v1:=collapse_remap[indices[t*3+1]]
        v2:=collapse_remap[indices[t*3+2]]
        // Triangles without area go even when their corners differ: collapses onto a seam pair leave them.
        r0,r1,r2:=remap[v0],remap[v1],remap[v2]
        if r0!=r1 && r0!=r2 && r1!=r2 {
            indices[write]=v0
            indices[write+1]=v1
            indices[write+2]=v2
            write+=3
        }
    }
    return write
}

@(private="file")
remap_edge_loops :: proc "contextless" (loop,collapse_remap:[]u32) #no_bounds_check {
    for i in 0..<len(loop) {
        // Vertices that moved keep their loops: the remapping still reads them.
        if loop[i]==NONE {continue}
        l:=loop[i]
        r:=collapse_remap[l]
        // The seam edge collapsed against the direction of the loop.
        if u32(i)==r {
            loop[i]=loop[l]!=NONE?collapse_remap[loop[l]]:NONE
        } else {
            loop[i]=r
        }
    }
}

@(private="file")
component_follow :: proc "contextless" (parents:[]u32,index:u32) -> u32 #no_bounds_check {
    index:=index
    for index!=parents[index] {
        parent:=parents[index]
        parents[index]=parents[parent]
        index=parent
    }
    return index
}

@(private="file")
build_components :: proc "contextless" (components:[]u32,indices:[]u32,remap:[]u32) -> int #no_bounds_check {
    vertex_count:=len(components)
    for &c,i in components {c=u32(i)}
    NEXT :: [3]int{1,2,0}
    next:=NEXT
    // Union-find whose root is the smallest index of a component.
    for t in 0..<len(indices)/3 {
        for e in 0..<3 {
            r0:=component_follow(components,remap[indices[t*3+e]])
            r1:=component_follow(components,remap[indices[t*3+next[e]]])
            if r0!=r1 {components[r0<r1?r1:r0]=r0<r1?r0:r1}
        }
    }
    for i in 0..<vertex_count {
        if remap[i]==u32(i) {components[i]=component_follow(components,u32(i))}
    }
    next_component:u32
    for i in 0..<vertex_count {
        if remap[i]==u32(i) {
            root:=components[i]
            if root==u32(i) {
                components[i]=next_component
                next_component+=1
            } else {
                components[i]=components[root]
            }
        } else {
            components[i]=components[remap[i]]
        }
    }
    return int(next_component)
}

// The squared radius of each component around the mean of its vertices,
// in the units of the quadrics. component_errors holds 4 per component.
@(private="file")
measure_components :: proc "contextless" (component_errors:[]f64,component_count:int,components:[]u32,positions:[]Vec3d) #no_bounds_check {
    for &e in component_errors[:component_count*4] {e=0}
    for i in 0..<len(components) {
        c:=components[i]
        v:=positions[i]
        component_errors[c*4]+=v.x
        component_errors[c*4+1]+=v.y
        component_errors[c*4+2]+=v.z
        component_errors[c*4+3]+=1
    }
    for i in 0..<component_count {
        w:=component_errors[i*4+3]
        iw:=w==0?f64(0):1/w
        component_errors[i*4]*=iw
        component_errors[i*4+1]*=iw
        component_errors[i*4+2]*=iw
        component_errors[i*4+3]=0
    }
    for i in 0..<len(components) {
        c:=components[i]
        dx:=positions[i].x-component_errors[c*4]
        dy:=positions[i].y-component_errors[c*4+1]
        dz:=positions[i].z-component_errors[c*4+2]
        r:=dx*dx+dy*dy+dz*dz
        component_errors[c*4+3]=component_errors[c*4+3]<r?r:component_errors[c*4+3]
    }
    for i in 0..<component_count {component_errors[i]=component_errors[i*4+3]}
}

@(private="file")
prune_components :: proc "contextless" (indices:[]u32,components:[]u32,component_errors:[]f64,error_cutoff:f64,nexterror:^f64) -> int #no_bounds_check {
    write:=0
    min_error:=max(f64)
    for t in 0..<len(indices)/3 {
        v0,v1,v2:=indices[t*3],indices[t*3+1],indices[t*3+2]
        c:=components[v0]
        if component_errors[c]>error_cutoff {
            min_error=min_error>component_errors[c]?component_errors[c]:min_error
            indices[write]=v0
            indices[write+1]=v1
            indices[write+2]=v2
            write+=3
        }
    }
    nexterror^=min_error
    return write
}

// The poses of the vertices simplified and their quadrics, for a rank. False without memory.
@(private="file")
poses_build :: proc(rank:^Rank,given:Simplify_Poses,indices:[]u32,stride:int,sparse:[]u32,offset:Vec3d,extent:f64,scratch:runtime.Allocator) -> bool #no_bounds_check {
    count:=len(rank.remap)
    failed:[6]runtime.Allocator_Error
    rank.poses,failed[0]=make([]Pose,len(given.positions)/stride,scratch)
    rank.skin,failed[1]=make([]Simplify_Skin,len(given.skin)>0?count:0,scratch)
    if failed!={} {return false}
    rank.pose_weight=POSES_WEIGHT/f64(len(rank.poses))
    for &skin,i in rank.skin {skin=given.skin[len(sparse)>0?int(sparse[i]):i]}
    scale:=extent==0?f64(0):1/extent
    for &pose,k in rank.poses {
        lanes:=len(given.normals)>0?count:0
        pose.positions,failed[0]=make([]Vec3d,count,scratch)
        pose.vertex_quadrics,failed[1]=make([]Quadric,count,scratch)
        pose.normals,failed[2]=make([]f64,lanes*3,scratch)
        pose.normal_quadrics,failed[3]=make([]Quadric,lanes,scratch)
        pose.normal_gradients,failed[4]=make([]Quadric_Grad,lanes*3,scratch)
        if failed!={} {return false}
        for i in 0..<count {
            at:=k*stride+(len(sparse)>0?int(sparse[i]):i)
            for axis in 0..<3 {
                pose.positions[i][axis]=(f64(given.positions[at][axis])-offset[axis])*scale
                if lanes>0 {pose.normals[i*3+axis]=f64(given.normals[at][axis])*POSES_NORMAL}
            }
        }
        fill_face_quadrics(pose.vertex_quadrics,indices,pose.positions,rank.remap)
        if lanes>0 {fill_attribute_quadrics(pose.normal_quadrics,pose.normal_gradients,indices,pose.positions,pose.normals,3)}
    }
    return true
}

@(private="file")
poses_valid :: proc "contextless" (poses:Simplify_Poses,indices:[]u32,vertex_count:int) -> bool #no_bounds_check {
    if len(poses.positions)==0 {return len(poses.normals)==0 && len(poses.skin)==0}
    if vertex_count==0 || len(poses.positions)%vertex_count!=0 {return false}
    if len(poses.normals)!=0 && len(poses.normals)!=len(poses.positions) {return false}
    if len(poses.skin)!=0 && len(poses.skin)!=vertex_count {return false}
    for first:=0;first<len(poses.positions);first+=vertex_count {
        for index in indices {
            if !finite3(poses.positions[first+int(index)]) || len(poses.normals)>0 && !finite3(poses.normals[first+int(index)]) {return false}
        }
    }
    return true
}

// The extent of the positions: what a relative error is a share of.
simplify_scale :: proc "contextless" (positions:[]Vec3) -> f32 {
    extent,_:=rescale_positions(nil,positions,len(positions),nil)
    return f32(extent)
}

// Writes to destination (at least as long as indices; it may be indices
// itself) the indices of the mesh with at most target_index_count of them,
// or as close as topology and target_error allow. When out_positions is nil
// (subset mode), no vertex moves and output indices name original input
// vertices. When out_positions is provided (at least as long as positions;
// may alias positions), interior manifold collapses solve for volume-preserving
// optimal vertex positions while locked, border, seam, complex, and fringe
// vertices keep their original positions; out_attributes (optional, may alias
// attributes) receives updated attributes for moved vertices. target_error is
// a share of the extent of the positions (simplify_scale), or a distance with
// Error_Absolute, and the errors of the result are in the same units.
// attributes holds len(attribute_weights) values per vertex, which weigh
// against the positions as their weight says; vertex_lock is empty or one per
// vertex. poses weigh in subset mode alone: they say nothing of a vertex that
// moves. vertex_costs is empty or one per vertex: what the error of moving it
// counts times, above 1 for a small feature (a rim, a bend) that must keep more
// triangles than its size earns. Scratch memory comes from
// context.temp_allocator and is freed before returning. Invalid input returns
// Invalid_Mesh, Invalid_Attributes or Invalid_Poses and writes nothing.
simplify :: proc(destination,indices:[]u32,positions:[]Vec3,target_index_count:int,target_error:f32,options:Simplify_Options={},attributes:[]f32=nil,attribute_weights:[]f32=nil,vertex_lock:[]Simplify_Vertex=nil,out_positions:[]Vec3=nil,out_attributes:[]f32=nil,poses:=Simplify_Poses{},vertex_costs:[]f32=nil) -> (result:Simplify_Result,error:Simplify_Error) #no_bounds_check {
    orig_vertex_count:=len(positions)
    vertex_count:=orig_vertex_count
    if len(indices)%3!=0 || len(destination)<len(indices) || vertex_count>=int(NONE) || target_index_count<0 || !(target_error>=0) {return {},.Invalid_Mesh}
    if len(vertex_lock)!=0 && len(vertex_lock)!=vertex_count {return {},.Invalid_Mesh}
    if raw_data(out_positions)!=nil && len(out_positions)<vertex_count {return {},.Invalid_Mesh}
    for index in indices {
        if int(index)>=vertex_count || !finite3(positions[index]) {return {},.Invalid_Mesh}
    }
    if !poses_valid(poses,indices,vertex_count) || len(poses.positions)>0 && len(out_positions)>0 {return {},.Invalid_Poses}
    if len(vertex_costs)!=0 && len(vertex_costs)!=vertex_count {return {},.Invalid_Attributes}
    for cost in vertex_costs {
        if !(cost>=0) || cost-cost!=0 {return {},.Invalid_Attributes}
    }
    if len(attribute_weights)>SIMPLIFY_MAX_ATTRIBUTES || len(attributes)!=vertex_count*len(attribute_weights) {return {},.Invalid_Attributes}
    if raw_data(out_attributes)!=nil {
        if len(out_attributes)<len(attributes) || (len(out_attributes)>0 && (len(attribute_weights)==0 || raw_data(out_positions)==nil)) {return {},.Invalid_Attributes}
    }
    for weight in attribute_weights {
        if !(weight>=0) || weight-weight!=0 {return {},.Invalid_Attributes}
    }
    if len(attribute_weights)>0 {
        stride:=len(attribute_weights)
        for index in indices {
            for a in attributes[int(index)*stride:][:stride] {
                if a-a!=0 {return {},.Invalid_Attributes}
            }
        }
    }
    update_positions:=len(out_positions)>=orig_vertex_count && orig_vertex_count>0
    update_attributes:=update_positions && len(out_attributes)>=len(attributes) && len(attribute_weights)>0

    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    scratch:=context.temp_allocator
    out:=destination[:len(indices)]
    copy(out,indices)
    index_count:=len(indices)

    sparse:[]u32
    if .Sparse in options {
        ok:bool
        sparse,ok=sparse_remap_build(out,vertex_count,scratch)
        if !ok {return {},.Out_Of_Memory}
        vertex_count=len(sparse)
    }

    adjacency:Edge_Adjacency
    remap,wedge,loop,loopback:[]u32
    vertex_kind:[]u8
    vertex_positions:[]Vec3d
    vertex_quadrics:[]Quadric
    {
        failed:runtime.Allocator_Error
        alloc :: proc(failed:^runtime.Allocator_Error,$T:typeid,count:int,scratch:runtime.Allocator) -> []T {
            out,err:=make([]T,count,scratch)
            if err!=nil {failed^=err}
            return out
        }
        adjacency.offsets=alloc(&failed,u32,vertex_count+1,scratch)
        adjacency.data=alloc(&failed,Adjacent,index_count,scratch)
        remap=alloc(&failed,u32,vertex_count,scratch)
        wedge=alloc(&failed,u32,vertex_count,scratch)
        vertex_kind=alloc(&failed,u8,vertex_count,scratch)
        loop=alloc(&failed,u32,vertex_count,scratch)
        loopback=alloc(&failed,u32,vertex_count,scratch)
        vertex_positions=alloc(&failed,Vec3d,vertex_count,scratch)
        vertex_quadrics=alloc(&failed,Quadric,vertex_count,scratch)
        if failed!=nil {return {},.Out_Of_Memory}
    }
    adjacency_update(&adjacency,out,vertex_count,nil)
    if !position_remap_build(remap,wedge,positions,sparse,scratch) {return {},.Out_Of_Memory}
    classify_vertices(vertex_kind,loop,loopback,&adjacency,remap,wedge,vertex_lock,sparse,options)

    vertex_scale,vertex_offset:=rescale_positions(vertex_positions,positions,vertex_count,sparse)

    // Only attributes of weight above 0 enter the quadrics.
    attribute_count:=0
    attribute_remap:[SIMPLIFY_MAX_ATTRIBUTES]int
    vertex_attributes:[]f64
    attribute_quadrics:[]Quadric
    attribute_gradients:[]Quadric_Grad
    if len(attribute_weights)>0 {
        for weight,i in attribute_weights {
            if weight>0 {
                attribute_remap[attribute_count]=i
                attribute_count+=1
            }
        }
        stride:=len(attribute_weights)
        failed,failed_quadrics,failed_gradients:runtime.Allocator_Error
        vertex_attributes,failed=make([]f64,vertex_count*attribute_count,scratch)
        attribute_quadrics,failed_quadrics=make([]Quadric,attribute_count>0?vertex_count:0,scratch)
        attribute_gradients,failed_gradients=make([]Quadric_Grad,vertex_count*attribute_count,scratch)
        if failed!=nil || failed_quadrics!=nil || failed_gradients!=nil {return {},.Out_Of_Memory}
        for i in 0..<vertex_count {
            ri:=len(sparse)>0?int(sparse[i]):i
            for k in 0..<attribute_count {
                rk:=attribute_remap[k]
                vertex_attributes[i*attribute_count+k]=f64(attributes[ri*stride+rk])*f64(attribute_weights[rk])
            }
        }
    }

    fill_face_quadrics(vertex_quadrics,out,vertex_positions,remap)
    fill_vertex_quadrics(vertex_quadrics,vertex_positions,remap,vertex_lock,sparse,options)
    fill_edge_quadrics(vertex_quadrics,out,vertex_positions,remap,vertex_kind,loop,loopback)
    if attribute_count>0 {fill_attribute_quadrics(attribute_quadrics,attribute_gradients,out,vertex_positions,vertex_attributes,attribute_count)}

    components:[]u32
    component_errors:[]f64
    component_count:=0
    component_nexterror:f64
    if .Prune in options {
        failed:runtime.Allocator_Error
        components,failed=make([]u32,vertex_count,scratch)
        if failed!=nil {return {},.Out_Of_Memory}
        component_count=build_components(components,out,remap)
        // Four per component while they are measured.
        component_errors,failed=make([]f64,component_count*4,scratch)
        if failed!=nil {return {},.Out_Of_Memory}
        measure_components(component_errors,component_count,components,vertex_positions)
        component_nexterror=max(f64)
        for e in component_errors[:component_count] {component_nexterror=component_nexterror>e?e:component_nexterror}
    }

    collapse_capacity:=bound_edge_collapses(&adjacency,vertex_count,index_count,vertex_kind)
    edge_collapses,failed_collapses:=make([]Collapse,collapse_capacity,scratch)
    collapse_order,failed_order:=make([]u32,collapse_capacity,scratch)
    collapse_remap,failed_remap:=make([]u32,vertex_count,scratch)
    collapse_locked,failed_locked:=make([]u8,vertex_count,scratch)
    if failed_collapses!=nil || failed_order!=nil || failed_remap!=nil || failed_locked!=nil {return {},.Out_Of_Memory}

    collapse_positions:[]Vec3d
    collapse_placed:[]u8
    vertex_moved:[]u8
    moved_pass:[]u8
    if update_positions {
        f1,f2,f3,f4:runtime.Allocator_Error
        collapse_positions,f1=make([]Vec3d,collapse_capacity,scratch)
        collapse_placed,f2=make([]u8,collapse_capacity,scratch)
        vertex_moved,f3=make([]u8,vertex_count,scratch)
        moved_pass,f4=make([]u8,vertex_count,scratch)
        if f1!=nil || f2!=nil || f3!=nil || f4!=nil {return {},.Out_Of_Memory}
    }

    result_count:=index_count
    result_error_sq:f64
    vertex_error:f64
    // target_error is linear and the quadrics measure squares.
    error_scale:=.Error_Absolute in options?vertex_scale:f64(1)
    error_limit:f64
    if error_scale==0 {
        error_limit=target_error>0?max(f64):0
    } else {
        scaled:=f64(target_error)/error_scale
        error_limit=scaled*scaled
    }

    rank:=Rank{
        adjacency=&adjacency,positions=vertex_positions,attributes=vertex_attributes,vertex_quadrics=vertex_quadrics,
        attribute_quadrics=attribute_quadrics,attribute_gradients=attribute_gradients,attribute_count=attribute_count,
        remap=remap,wedge=wedge,vertex_kind=vertex_kind,loop=loop,loopback=loopback,
        collapse_positions=collapse_positions,collapse_placed=collapse_placed,
        clamped=.Error_Clamped in options,update_positions=update_positions,update_attributes=update_attributes,
    }
    weighed:=attribute_count>0 || len(poses.positions)>0 || len(vertex_costs)>0
    if len(poses.positions)>0 && !poses_build(&rank,poses,out,orig_vertex_count,sparse,vertex_offset,vertex_scale,scratch) {return {},.Out_Of_Memory}
    if len(vertex_costs)>0 {
        failed:runtime.Allocator_Error
        rank.costs,failed=make([]f32,vertex_count,scratch)
        if failed!=nil {return {},.Out_Of_Memory}
        // A place costs what the dearest of its wedges does, squared as the errors are.
        for i in 0..<vertex_count {
            cost:=vertex_costs[len(sparse)>0?sparse[i]:u32(i)]
            rank.costs[remap[i]]=max(rank.costs[remap[i]],cost*cost)
        }
    }
    for result_count>target_index_count {
        // The adjacency follows the welded topology of the result so far.
        adjacency_update(&adjacency,out[:result_count],vertex_count,remap)
        edge_collapse_count:=pick_edge_collapses(edge_collapses,out[:result_count],remap,vertex_kind,loop,loopback)
        // Topology allows no more collapses.
        if edge_collapse_count==0 {break}
        picked:=edge_collapses[:edge_collapse_count]
        rank_edge_collapses(&rank,picked)
        sort_edge_collapses(collapse_order,picked)
        triangle_collapse_goal:=(result_count-target_index_count)/3
        for &r,i in collapse_remap {r=u32(i)}
        for &l in collapse_locked {l=0}
        if update_positions {for &m in moved_pass {m=0}}
        collapses:=perform_edge_collapses(collapse_remap,collapse_locked,picked,collapse_order,remap,wedge,vertex_kind,loop,loopback,vertex_positions,collapse_positions,collapse_placed,vertex_moved,moved_pass,&adjacency,triangle_collapse_goal,error_limit,.Keep_Manifold in options,&result_error_sq)
        // The error limit or the goal stop every collapse.
        if collapses==0 {break}
        // Where more than the positions weighs, the collapses do not track their distance: it is measured.
        update_quadrics(collapse_remap,vertex_quadrics,attribute_quadrics,attribute_gradients,vertex_attributes,attribute_count,vertex_positions,remap,moved_pass,update_attributes,weighed?&vertex_error:nil)
        if !weighed {vertex_error=result_error_sq}
        for &pose in rank.poses {
            update_quadrics(collapse_remap,pose.vertex_quadrics,pose.normal_quadrics,pose.normal_gradients,pose.normals,len(pose.normals)>0?3:0,pose.positions,remap,nil,false)
        }
        // Loops can still point at a vertex no longer joined, which does not change any collapse.
        remap_edge_loops(loop,collapse_remap)
        remap_edge_loops(loopback,collapse_remap)
        result_count=remap_index_buffer(out[:result_count],collapse_remap,remap)
        if .Prune in options && result_count>target_index_count && component_nexterror<=vertex_error {
            result_count=prune_components(out[:result_count],components,component_errors,vertex_error,&component_nexterror)
        }
    }

    // component_nexterror may name a component that collapses already removed.
    component_nextstale:=true
    // Short of the target: prune more, up to the error limit.
    prune:=.Prune in options
    for prune && result_count>target_index_count && component_nexterror<=error_limit {
        component_cutoff:=component_nexterror*1.5<error_limit?component_nexterror*1.5:error_limit
        component_maxerror:f64
        for e in component_errors[:component_count] {
            if e>component_maxerror && e<=component_cutoff {component_maxerror=e}
        }
        new_count:=prune_components(out[:result_count],components,component_errors,component_cutoff,&component_nexterror)
        if new_count==result_count && !component_nextstale {break}
        component_nextstale=false
        result_count=new_count
        result_error_sq=result_error_sq<component_maxerror?component_maxerror:result_error_sq
        vertex_error=vertex_error<component_maxerror?component_maxerror:vertex_error
    }

    if update_positions {
        if raw_data(out_positions)!=raw_data(positions) {copy(out_positions[:orig_vertex_count],positions)}
        if update_attributes && raw_data(out_attributes)!=raw_data(attributes) {copy(out_attributes[:len(attributes)],attributes)}
        stride:=len(attribute_weights)
        for i in 0..<vertex_count {
            if vertex_moved[i]==0 {continue}
            orig:=len(sparse)>0?int(sparse[i]):i
            p:=vertex_positions[i]
            out_positions[orig]=Vec3{
                f32(p.x*vertex_scale+vertex_offset.x),
                f32(p.y*vertex_scale+vertex_offset.y),
                f32(p.z*vertex_scale+vertex_offset.z),
            }
            if update_attributes {
                for k in 0..<attribute_count {
                    rk:=attribute_remap[k]
                    out_attributes[orig*stride+rk]=f32(vertex_attributes[i*attribute_count+k]/f64(attribute_weights[rk]))
                }
            }
        }
    }

    if len(sparse)>0 {
        for &index in out[:result_count] {index=sparse[index]}
    }
    return {result_count,f32(math.sqrt(result_error_sq)*error_scale),f32(math.sqrt(vertex_error)*error_scale)},.None
}
