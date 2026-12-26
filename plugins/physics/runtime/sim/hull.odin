package mirai_physics

import "core:mem"
import "core:simd"
import "base:intrinsics"
import "base:runtime"
import "mirai:std/geom"

// dot(n,p)==d on the plane; n points out of the solid.
Plane :: struct {n:Vec3,d:f32}

// Half edge of a convex polyhedron. The twin of edge e is e~1.
Half_Edge :: struct {next:u16,origin:u8,face:u8}

HULL_MAX_VERTICES :: 255
HULL_MAX_FACES :: 255
HULL_MAX_HALF_EDGES :: 1024

// Convex polyhedron in its own frame. Immutable once built.
Hull :: struct {
    vertices:[]Vec3,
    planes:[]Plane,
    face_edges:[]u16, // first half edge of each face
    edges:[]Half_Edge,
    center:Vec3,      // center of mass
    volume:f32,
    inertia:Mat3,     // about the center, for unit density
    aabb:Aabb,
    reach:Hull_Reach,
    inner_radius:f32, // largest sphere centered at `center` that fits inside
    // Collisions see `core`, every face moved in by convex_radius, inflated by it: the faces stay where
    // they are and the edges are rounded. The rest (bounds, mass, debug lines) is the hull as given.
    convex_radius:f32,
    core:^Hull, // nil without a convex radius
    // The same as lanes, for collisions; nil in the hulls made for one of them (boxes, triangles, scaled hulls).
    lanes:[]f32, // x, y and z of the vertices, then of the normals (hull_lanes)
    edge_lanes:[]Hull_Edge_Lanes,
    share:^Geometry_Share, // nil while one holds it; that of its core stays nil
}

// The box of a hull as a row of eight floats, and the ball about its center that holds it.
Hull_Reach :: struct {center:Vec3,radius:f32,half:Vec3,_:f32}

// The planes of the two faces of eight edges, half edges 2k and 2k+1, and the cosine between them.
@(private) Hull_Edge_Lanes :: struct {n1:[3]Wide,d1:Wide,n2:[3]Wide,d2,cosine:Wide}

// Vectors as lanes. Past the last one up to a whole group come copies of the first one.
@(private) Lane_Vectors :: struct {x,y,z:[^]f32}
@(private)
lane_vectors_at :: #force_inline proc "contextless" (v:Lane_Vectors,at:int) -> [3]Wide {return {wide_at(v.x,at),wide_at(v.y,at),wide_at(v.z,at)}}
@(private) lanes_whole :: #force_inline proc "contextless" (count:int) -> int {return (count+WIDE-1)/WIDE*WIDE}

@(private) Hull_Lanes :: struct {vertices,normals:Lane_Vectors}
@(private) HULL_LANES_MAX :: 3*(HULL_MAX_VERTICES+1)+3*(HULL_MAX_FACES+1)
@(private) Hull_Lane_Storage :: [HULL_LANES_MAX]f32

@(private)
hull_lanes_fill :: proc "contextless" (hull:^Hull,out:[^]f32) #no_bounds_check {
    vertices,faces:=lanes_whole(len(hull.vertices)),lanes_whole(len(hull.planes))
    for i in 0..<vertices {
        v:=hull.vertices[i<len(hull.vertices)?i:0]
        out[i],out[vertices+i],out[2*vertices+i]=v.x,v.y,v.z
    }
    for i in 0..<faces {
        n:=hull.planes[i<len(hull.planes)?i:0].n
        out[3*vertices+i],out[3*vertices+faces+i],out[3*vertices+2*faces+i]=n.x,n.y,n.z
    }
}

// The lanes of a hull, its own or, without them, made in storage.
@(private)
hull_lanes :: #force_inline proc "contextless" (hull:^Hull,storage:^Hull_Lane_Storage) -> Hull_Lanes #no_bounds_check {
    vertices,faces:=lanes_whole(len(hull.vertices)),lanes_whole(len(hull.planes))
    base:=([^]f32)(raw_data(hull.lanes))
    if base==nil {
        base=raw_data(storage[:])
        hull_lanes_fill(hull,base)
    }
    normals:=base[3*vertices:]
    return {{base,base[vertices:],base[2*vertices:]},{normals,normals[faces:],normals[2*faces:]}}
}

@(private)
hull_lanes_make :: proc(hull:^Hull,allocator:mem.Allocator) -> bool {
    error:mem.Allocator_Error
    if hull.lanes,error=make([]f32,3*lanes_whole(len(hull.vertices))+3*lanes_whole(len(hull.planes)),allocator);error!=nil {return false}
    if hull.edge_lanes,error=make([]Hull_Edge_Lanes,lanes_whole(len(hull.edges)/2)/WIDE,allocator);error!=nil {return false}
    hull_lanes_fill(hull,raw_data(hull.lanes))
    for i in 0..<len(hull.edges)/2 {
        group,lane:=&hull.edge_lanes[i/WIDE],i%WIDE
        a,b:=hull.planes[hull.edges[2*i].face],hull.planes[hull.edges[2*i+1].face]
        lane_set3(&group.n1,lane,a.n)
        lane_set3(&group.n2,lane,b.n)
        lane_set(&group.d1,lane,a.d)
        lane_set(&group.d2,lane,b.d)
        lane_set(&group.cosine,lane,dot(a.n,b.n))
    }
    return true
}

// Faces are loops of vertex indices, counter-clockwise seen from outside: face i has face_counts[i]
// indices, consecutive in face_indices. Every edge must be shared by exactly two faces.
Hull_Desc :: struct {vertices:[]Vec3,face_counts:[]u8,face_indices:[]u8}

@(private) plane_distance :: #force_inline proc "contextless" (p:Plane,point:Vec3) -> f32 {return dot(p.n,point)-p.d}

// Builds the half edges of a closed polyhedron given by face loops. `edges` needs one entry per loop index.
@(private)
hull_topology_build :: proc(vertex_count:int,face_counts,face_indices:[]u8,edges:[]Half_Edge,face_edges:[]u16) -> bool {
    total:=0
    for count in face_counts {
        if count<3 {return false}
        total+=int(count)
    }
    if total!=len(face_indices) || total!=len(edges) || total>HULL_MAX_HALF_EDGES || total%2!=0 {return false}
    // Directed edge a->b to its half edge plus one; zero is unseen.
    seen:=make([]u16,vertex_count*vertex_count,context.temp_allocator)
    pairs:=0
    cursor:=0
    for count,face in face_counts {
        loop:=face_indices[cursor:][:count]
        first,previous:=-1,-1
        for i in 0..<int(count) {
            a:=int(loop[i]);b:=int(loop[(i+1)%int(count)])
            if a>=vertex_count || b>=vertex_count || a==b || seen[a*vertex_count+b]!=0 {return false}
            index:int
            if twin:=seen[b*vertex_count+a];twin!=0 {
                index=int(twin-1)+1
            } else {
                index=2*pairs
                pairs+=1
            }
            seen[a*vertex_count+b]=u16(index+1)
            edges[index]={next=0,origin=u8(a),face=u8(face)}
            if previous>=0 {edges[previous].next=u16(index)} else {first=index}
            previous=index
        }
        edges[previous].next=u16(first)
        face_edges[face]=u16(first)
        cursor+=int(count)
    }
    if 2*pairs!=total {return false}
    for a in 0..<vertex_count {
        for b in 0..<vertex_count {
            if (seen[a*vertex_count+b]!=0)!=(seen[b*vertex_count+a]!=0) {return false}
        }
    }
    return true
}

// Planes by Newell's method, mass properties by signed tetrahedra, bounds and inner radius.
@(private)
hull_finish :: proc "contextless" (hull:^Hull) -> bool {
    reference:=hull.vertices[0]
    volume:f32
    center:Vec3
    covariance:Mat3
    canonical:=Mat3{1.0/60,1.0/120,1.0/120, 1.0/120,1.0/60,1.0/120, 1.0/120,1.0/120,1.0/60}
    for first,face in hull.face_edges {
        normal,centroid:Vec3
        count:=0
        edge:=first
        for {
            e:=hull.edges[edge]
            a:=hull.vertices[e.origin]-reference
            b:=hull.vertices[hull.edges[e.next].origin]-reference
            normal+={(a.y-b.y)*(a.z+b.z),(a.z-b.z)*(a.x+b.x),(a.x-b.x)*(a.y+b.y)}
            centroid+=a
            count+=1
            edge=e.next
            if edge==first {break}
        }
        normal=normalize(normal)
        if normal=={} {return false}
        centroid=centroid/f32(count)+reference
        hull.planes[face]={normal,dot(normal,centroid)}
        a:=hull.vertices[hull.edges[first].origin]-reference
        edge=hull.edges[first].next
        for hull.edges[edge].next!=first {
            b:=hull.vertices[hull.edges[edge].origin]-reference
            c:=hull.vertices[hull.edges[hull.edges[edge].next].origin]-reference
            det:=dot(a,cross(b,c))
            volume+=det/6
            center+=(det/24)*(a+b+c)
            m:=mat3_columns(a,b,c)
            covariance+=det*(m*canonical*intrinsics.transpose(m))
            edge=hull.edges[edge].next
        }
    }
    if volume<=1e-12 {return false}
    center/=volume
    trace:=covariance[0,0]+covariance[1,1]+covariance[2,2]
    inertia:=mat3_diagonal({trace,trace,trace})-covariance
    hull.inertia=inertia-mat3_point_inertia(volume,center)
    hull.center=center+reference
    hull.volume=volume
    hull.aabb={hull.vertices[0],hull.vertices[0]}
    for v in hull.vertices {hull.aabb={vmin(hull.aabb.min,v),vmax(hull.aabb.max,v)}}
    hull.inner_radius=max(f32)
    tolerance:=1e-3*length(hull.aabb.max-hull.aabb.min)+1e-5
    for plane in hull.planes {
        hull.inner_radius=min(hull.inner_radius,-plane_distance(plane,hull.center))
        for v in hull.vertices {
            if plane_distance(plane,v)>tolerance {return false}
        }
    }
    return hull.inner_radius>0
}

// Validates and builds a hull from vertices and face loops, rounded by convex_radius, which must be below its
// inner radius. Allocates: a transaction, not a per-tick path.
hull_init :: proc(hull:^Hull,desc:Hull_Desc,allocator:mem.Allocator,convex_radius:f32=0) -> bool {
    hull^={}
    if !(convex_radius>=0 && convex_radius<max(f32)) {return false}
    vertex_count:=len(desc.vertices);face_count:=len(desc.face_counts)
    if vertex_count<4 || vertex_count>HULL_MAX_VERTICES || face_count<4 || face_count>HULL_MAX_FACES {return false}
    for v in desc.vertices {
        if !finite(v) {return false}
    }
    error:mem.Allocator_Error
    if hull.vertices,error=make([]Vec3,vertex_count,allocator);error!=nil {return false}
    if hull.planes,error=make([]Plane,face_count,allocator);error!=nil {hull_free(hull,allocator);return false}
    if hull.face_edges,error=make([]u16,face_count,allocator);error!=nil {hull_free(hull,allocator);return false}
    if hull.edges,error=make([]Half_Edge,len(desc.face_indices),allocator);error!=nil {hull_free(hull,allocator);return false}
    copy(hull.vertices,desc.vertices)
    if !hull_topology_build(vertex_count,desc.face_counts,desc.face_indices,hull.edges,hull.face_edges) || !hull_finish(hull) || !hull_lanes_make(hull,allocator) {
        hull_free(hull,allocator)
        return false
    }
    hull.reach={center=0.5*(hull.aabb.min+hull.aabb.max),half=0.5*(hull.aabb.max-hull.aabb.min)}
    for v in hull.vertices {hull.reach.radius=max(hull.reach.radius,length(v-hull.reach.center))}
    if convex_radius>0 && !hull_core_build(hull,convex_radius,allocator) {
        hull_free(hull,allocator)
        return false
    }
    return true
}

// The intersection of the planes of the hull moved in by the radius. Its vertices are the faces of the hull of
// the dual points n/(d-radius-n·center), and its faces come from the hull of those vertices.
@(private)
hull_core_build :: proc(hull:^Hull,radius:f32,allocator:mem.Allocator) -> bool {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    if !(radius<hull.inner_radius) {return false}
    dual:=make([]Vec3,len(hull.planes),context.temp_allocator)
    for plane,i in hull.planes {
        height:=plane.d-radius-dot(plane.n,hull.center)
        if !(height>1e-6*hull.inner_radius) {return false}
        dual[i]=plane.n/height
    }
    faces,dual_error:=geom.hull_build(dual,{},context.temp_allocator)
    if dual_error!=.None || geom.hull_is_flat(faces) {return false}
    corners:=make([]Vec3,len(faces.planes),context.temp_allocator)
    for plane,i in faces.planes {
        if !(plane.d>0) {return false}
        corners[i]=hull.center+plane.normal/plane.d
    }
    built,error:=geom.hull_build(corners,{},context.temp_allocator)
    if error!=.None || geom.hull_is_flat(built) || len(built.vertices)>HULL_MAX_VERTICES || len(built.faces)>HULL_MAX_FACES || len(built.face_vertices)>HULL_MAX_HALF_EDGES {return false}
    counts:=make([]u8,len(built.faces),context.temp_allocator)
    indices:=make([]u8,len(built.face_vertices),context.temp_allocator)
    for face,i in built.faces {
        if face.vertex_count>255 {return false}
        counts[i]=u8(face.vertex_count)
    }
    for vertex,i in built.face_vertices {indices[i]=u8(vertex)}
    core,core_error:=new(Hull,allocator)
    if core_error!=nil {return false}
    if !hull_init(core,{built.vertices,counts,indices},allocator) {
        free(core,allocator)
        return false
    }
    hull.core,hull.convex_radius=core,radius
    return true
}

// A holder of a hull lets go of it; the last frees it. allocator: the one it was made with, for a hull
// never held twice.
hull_free :: proc(hull:^Hull,allocator:mem.Allocator) {
    if a,last:=share_release(&hull.share,allocator);last {
        delete(hull.vertices,a);delete(hull.planes,a)
        delete(hull.face_edges,a);delete(hull.edges,a)
        delete(hull.lanes,a);delete(hull.edge_lanes,a)
        if hull.core!=nil {
            hull_free(hull.core,a)
            free(hull.core,a)
        }
    }
    hull^={}
}

// One more holder of a hull made with allocator, to give back with hull_free. False without memory to
// count them.
hull_hold :: proc(hull:^Hull,allocator:mem.Allocator) -> (held:Hull,ok:bool) {
    if !share_hold(&hull.share,allocator) {return}
    return hull^,true
}

// What collisions see of a hull: its core, or the hull itself without a convex radius.
@(private)
hull_core :: #force_inline proc "contextless" (hull:^Hull) -> ^Hull {return hull.core!=nil?hull.core:hull}

// Where a hull scaled along its axes is made while it is used: the same topology, its points and planes here.
// Without padding (docs/ODIN_WORKAROUNDS.md, padded_undefined): a local one is not to cost its 7 KB of zeros.
Scaled_Hull :: struct {
    vertices:[HULL_MAX_VERTICES+1]Vec3,
    planes:[HULL_MAX_FACES]Plane,
    hull:Hull,
}
#assert(size_of(Scaled_Hull)==(HULL_MAX_VERTICES+1)*size_of(Vec3)+HULL_MAX_FACES*size_of(Plane)+size_of(Hull))

// A hull scaled along its own axes, each scale above 0: hull itself at scale 1, otherwise made in out.
// Its convex radius scales by the least of them, so the rounded hull stays within the scaled one; its core
// is not made (scale hull_core(hull) for it).
@(private)
hull_scaled :: proc "contextless" (hull:^Hull,scale:Vec3,out:^Scaled_Hull) -> ^Hull #no_bounds_check {
    if scale=={1,1,1} {return hull}
    h:=&out.hull
    h^=hull^
    h.vertices,h.planes,h.core=out.vertices[:len(hull.vertices)],out.planes[:len(hull.planes)],nil
    h.lanes,h.edge_lanes=nil,nil
    for v,i in hull.vertices {h.vertices[i]=v*scale}
    inverse:=1/scale
    for plane,i in hull.planes {
        n:=normalize(plane.n*inverse)
        h.planes[i]={n,dot(n,h.vertices[hull.edges[hull.face_edges[i]].origin])}
    }
    // Inertia about the center from its covariance, which a scale takes to S C S times the change of volume.
    det:=scale.x*scale.y*scale.z
    i:=hull.inertia
    half:=0.5*(i[0,0]+i[1,1]+i[2,2])
    s:=mat3_diagonal(scale)
    covariance:=det*(s*(mat3_diagonal({half,half,half})-i)*s)
    trace:=covariance[0,0]+covariance[1,1]+covariance[2,2]
    h.inertia=mat3_diagonal({trace,trace,trace})-covariance
    h.center,h.volume=hull.center*scale,hull.volume*det
    h.aabb={hull.aabb.min*scale,hull.aabb.max*scale}
    h.reach={center=hull.reach.center*scale,radius=hull.reach.radius*max(scale.x,scale.y,scale.z),half=hull.reach.half*scale}
    least:=min(scale.x,scale.y,scale.z)
    h.inner_radius,h.convex_radius=hull.inner_radius*least,hull.convex_radius*least
    return h
}

// The hull of a shape of type Hull at its scale, or its core with core: hull of the world itself, or made in out.
@(private)
shape_hull_of :: #force_inline proc "contextless" (w:^World,shape:^Shape,core:bool,out:^Scaled_Hull) -> ^Hull {
    hull:=&w.hulls[shape.resource].hull
    return hull_scaled(core?hull_core(hull):hull,shape.size,out)
}

@(private) hull_proxy :: #force_inline proc "contextless" (hull:^Hull) -> Proxy {return {hull.vertices,0,0}}

// The greatest of values that come eight at a time, the first of equal ones.
@(private) Lane_Farthest :: struct {most,at:Wide,some:bool}
@(private)
lane_farthest_add :: #force_inline proc "contextless" (f:^Lane_Farthest,value:Wide,from:int) {
    index:=Wide{0,1,2,3,4,5,6,7}+Wide(f32(from))
    if !f.some {f^={value,index,true};return}
    better:=simd.lanes_gt(value,f.most)
    f.most,f.at=simd.select(better,value,f.most),simd.select(better,index,f.at)
}
@(private)
lane_farthest_index :: #force_inline proc "contextless" (f:^Lane_Farthest) -> int {
    bits:=transmute(u8)simd.extract_msbs(simd.lanes_eq(f.most,Wide(simd.reduce_max(f.most))))
    if bits==0 {return 0} // nothing is the greatest of what does not compare
    index:=lane_get(&f.at,int(intrinsics.count_trailing_zeros(bits)))
    for bits&=bits-1;bits!=0;bits&=bits-1 {index=min(index,lane_get(&f.at,int(intrinsics.count_trailing_zeros(bits))))}
    return int(index)
}
@(private)
lanes_farthest :: #force_inline proc "contextless" (v:Lane_Vectors,count:int,direction:Vec3) -> int #no_bounds_check {
    way:=wide3_of(direction)
    farthest:Lane_Farthest
    for i:=0;i<count;i+=WIDE {lane_farthest_add(&farthest,dot4(lane_vectors_at(v,i),way),i)}
    return lane_farthest_index(&farthest)
}

// The vertex farthest along a direction, the first of equal ones.
@(private)
hull_support :: proc "contextless" (hull:^Hull,direction:Vec3) -> int #no_bounds_check {
    if hull.lanes!=nil {
        return lanes_farthest(hull_lanes(hull,nil).vertices,len(hull.vertices),direction)
    }
    best:=0
    best_value:=dot(hull.vertices[0],direction)
    for i in 1..<len(hull.vertices) {
        value:=dot(hull.vertices[i],direction)
        if value>best_value {best_value=value;best=i}
    }
    return best
}

// Box vertex i has +x for bit 0, +y for bit 1, +z for bit 2. Faces: -x,+x,-y,+y,-z,+z.
BOX_FACE_COUNTS :: [6]u8{4,4,4,4,4,4}
BOX_FACE_INDICES :: [24]u8{0,4,6,2, 1,3,7,5, 0,1,5,4, 2,6,7,3, 0,2,3,1, 4,5,7,6}

@(private,rodata) BOX_EDGES:=[24]Half_Edge{
    {2,0,0},{16,4,2},{4,4,0},{19,6,5},{6,6,0},{20,2,3},{0,2,0},{23,0,4},
    {10,1,1},{17,3,4},{12,3,1},{22,7,3},{14,7,1},{21,5,5},{8,5,1},{18,1,2},
    {15,0,2},{7,1,4},{1,5,2},{13,4,5},{11,6,3},{3,7,5},{5,3,3},{9,2,4},
}
@(private,rodata) BOX_FACE_EDGES:=[6]u16{0,8,16,5,7,19}

// Storage of a box seen as a hull, built per use on the stack.
Box_Hull :: struct {vertices:[8]Vec3,planes:[6]Plane}

@(private)
box_hull :: proc "contextless" (storage:^Box_Hull,half:Vec3) -> Hull #no_bounds_check {
    for i in 0..<8 {
        storage.vertices[i]={i&1!=0?half.x:-half.x,i&2!=0?half.y:-half.y,i&4!=0?half.z:-half.z}
    }
    storage.planes={{{-1,0,0},half.x},{{1,0,0},half.x},{{0,-1,0},half.y},{{0,1,0},half.y},{{0,0,-1},half.z},{{0,0,1},half.z}}
    return {
        vertices=storage.vertices[:],planes=storage.planes[:],face_edges=BOX_FACE_EDGES[:],edges=BOX_EDGES[:],
        volume=8*half.x*half.y*half.z,aabb={-half,half},reach={radius=length(half),half=half},inner_radius=min(half.x,half.y,half.z),
    }
}

// Triangle seen as a two-sided hull: face 0 is the front (a,b,c counter-clockwise), face 1 the back.
@(private,rodata) TRIANGLE_EDGES:=[6]Half_Edge{{2,0,0},{5,1,1},{4,1,0},{1,2,1},{0,2,0},{3,0,1}}
@(private,rodata) TRIANGLE_FACE_EDGES:=[2]u16{0,5}

Triangle_Hull :: struct {vertices:[3]Vec3,planes:[2]Plane}

@(private)
triangle_hull :: proc "contextless" (storage:^Triangle_Hull,a,b,c:Vec3) -> Hull #no_bounds_check {
    storage.vertices={a,b,c}
    n:=normalize(cross(b-a,c-a))
    storage.planes={{n,dot(n,a)},{-n,-dot(n,a)}}
    return {
        vertices=storage.vertices[:],planes=storage.planes[:],face_edges=TRIANGLE_FACE_EDGES[:],edges=TRIANGLE_EDGES[:],
        center=(a+b+c)/3,aabb={vmin(a,vmin(b,c)),vmax(a,vmax(b,c))},
    }
}
