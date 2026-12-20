package geom

import "core:math"
import "core:testing"
import "mirai:std/base"
import mm "mirai:std/math"

@(private="file")
test_torus :: proc(segments,sides:int) -> (welded:Mesh_Buffer) {
    raw:Mesh_Buffer
    mesh_buffer_init(&raw,context.temp_allocator)
    torus_build(&raw,1,0.35,segments,sides)
    mesh_buffer_init(&welded,context.temp_allocator)
    mesh_weld({positions=raw.positions[:],indices=raw.indices[:]},0,&welded)
    return
}

@(test)
meshlets_hold_every_triangle_once_within_their_limits :: proc(t:^testing.T) {
    torus:=test_torus(96,48)
    meshlets:=make([]Meshlet,meshlets_bound(len(torus.indices),64,20),context.temp_allocator)
    vertices:=make([]u32,len(torus.indices),context.temp_allocator)
    triangles:=make([]u8,len(torus.indices),context.temp_allocator)
    count,failed:=meshlets_build(meshlets,vertices,triangles,torus.indices[:],torus.positions[:],64,20,64,0.25,2)
    testing.expect_value(t,failed,Meshlet_Error.None)
    seen:=make(map[[3]u32]int,context.temp_allocator)
    for m in meshlets[:count] {
        testing.expect(t,m.vertex_count<=64 && m.triangle_count<=64 && m.triangle_count>0)
        for k in 0..<m.triangle_count {
            local:=triangles[m.triangle_offset+k*3:][:3]
            testing.expect(t,u32(local[0])<m.vertex_count && u32(local[1])<m.vertex_count && u32(local[2])<m.vertex_count)
            seen[{vertices[m.vertex_offset+u32(local[0])],vertices[m.vertex_offset+u32(local[1])],vertices[m.vertex_offset+u32(local[2])]}]+=1
        }
    }
    for i:=0;i<len(torus.indices);i+=3 {
        key:=[3]u32{torus.indices[i],torus.indices[i+1],torus.indices[i+2]}
        if seen[key]!=1 {testing.expectf(t,false,"triangle %d is in %d clusters",i/3,seen[key]);return}
    }
    again:=make([]Meshlet,len(meshlets),context.temp_allocator)
    again_count,_:=meshlets_build(again,vertices,triangles,torus.indices[:],torus.positions[:],64,20,64,0.25,2)
    testing.expect(t,again_count==count && bytes_equal(again[:count],meshlets[:count]))
    // Limits out of range and short outputs are refused.
    _,failed=meshlets_build(meshlets,vertices,triangles,torus.indices[:],torus.positions[:],257,20,64)
    testing.expect_value(t,failed,Meshlet_Error.Invalid_Settings)
    _,failed=meshlets_build(meshlets[:1],vertices,triangles,torus.indices[:],torus.positions[:],64,20,64)
    testing.expect_value(t,failed,Meshlet_Error.Invalid_Settings)
    _,failed=meshlets_build(meshlets,vertices,triangles,{0,1,99999},torus.positions[:],64,20,64)
    testing.expect_value(t,failed,Meshlet_Error.Invalid_Mesh)
}

// Each meshlet of a torus, optimized, keeps every triangle with its winding,
// numbers its vertices in their first use, and names fewer of them from
// further back than the few triangles before than the builder's order does:
// corners the coding of a page and the fetches of a pixel find near.
@(test)
meshlet_optimize_keeps_each_triangle_and_reuses_vertices_sooner :: proc(t:^testing.T) {
    torus:=test_torus(96,48)
    meshlets:=make([]Meshlet,meshlets_bound(len(torus.indices),256,128/3),context.temp_allocator)
    vertices:=make([]u32,len(torus.indices),context.temp_allocator)
    triangles:=make([]u8,len(torus.indices),context.temp_allocator)
    count,_:=meshlets_build(meshlets,vertices,triangles,torus.indices[:],torus.positions[:],256,128/3,128,0,2)
    // The triangles as mesh vertices, from the lowest, and the corners that
    // name a vertex more than a triangle's worth of new ones back.
    shape :: proc(vertices:[]u32,triangles:[]u8) -> (set:map[[3]u32]int,far:int) {
        set=make(map[[3]u32]int,context.temp_allocator)
        for k:=0;k<len(triangles);k+=3 {
            v:=[3]u32{vertices[triangles[k]],vertices[triangles[k+1]],vertices[triangles[k+2]]}
            for v[0]>v[1] || v[0]>v[2] {v={v[1],v[2],v[0]}}
            set[v]+=1
        }
        first:[MESHLET_MAX_VERTICES]int
        for &f in first {f=-1}
        met:=0
        for corner in triangles {
            if first[corner]<0 {first[corner]=met;met+=1} else {far+=int(met-first[corner]>3)}
        }
        return
    }
    for level in ([]int{0,1,3}) {
        built_far,optimized_far:=0,0
        for m in meshlets[:count] {
            local:=make([]u8,m.triangle_count*3,context.temp_allocator)
            copy(local,triangles[m.triangle_offset:][:m.triangle_count*3])
            own:=make([]u32,m.vertex_count,context.temp_allocator)
            copy(own,vertices[m.vertex_offset:][:m.vertex_count])
            before,far_before:=shape(own,local)
            meshlet_optimize(own,local,level)
            after,far_after:=shape(own,local)
            built_far+=far_before
            optimized_far+=far_after
            if len(before)!=len(after) {testing.expectf(t,false,"level %d: a meshlet has %d triangles, optimized %d",level,len(before),len(after));return}
            for key,n in before {
                if after[key]!=n {testing.expectf(t,false,"level %d: a triangle changed",level);return}
            }
            next:=u8(0)
            for corner in local {
                if corner>next {testing.expectf(t,false,"level %d: vertex %d comes before %d",level,corner,next);return}
                if corner==next {next+=1}
            }
        }
        testing.expectf(t,f32(optimized_far)<0.9*f32(built_far),"level %d: %d corners from far back, built %d",level,optimized_far,built_far)
    }
}

@(test)
cluster_bounds_hold_their_vertices_and_the_cone_culls_only_back_faces :: proc(t:^testing.T) {
    torus:=test_torus(64,32)
    meshlets:=make([]Meshlet,meshlets_bound(len(torus.indices),256,128/3),context.temp_allocator)
    vertices:=make([]u32,len(torus.indices),context.temp_allocator)
    triangles:=make([]u8,len(torus.indices),context.temp_allocator)
    count,_:=meshlets_build(meshlets,vertices,triangles,torus.indices[:],torus.positions[:],256,128/3,128,0.5)
    rng:=base.rng_make(3)
    culled:=0
    for m in meshlets[:count] {
        indices:=make([]u32,m.triangle_count*3,context.temp_allocator)
        for k in 0..<len(indices) {indices[k]=vertices[m.vertex_offset+u32(triangles[m.triangle_offset+u32(k)])]}
        b:=cluster_bounds(indices,torus.positions[:])
        for index in indices {
            d:=torus.positions[index]-b.center
            if math.sqrt(d.x*d.x+d.y*d.y+d.z*d.z)>b.radius*(1+1e-5) {testing.expect(t,false,"a vertex is outside the sphere of its cluster");return}
        }
        for _ in 0..<32 {
            camera:=mm.random_in_sphere(&rng)*4
            d:=b.cone_apex-camera
            l:=math.sqrt(d.x*d.x+d.y*d.y+d.z*d.z)
            if l==0 || (d.x*b.cone_axis.x+d.y*b.cone_axis.y+d.z*b.cone_axis.z)/l<b.cone_cutoff {continue}
            culled+=1
            for i:=0;i<len(indices);i+=3 {
                p0,p1,p2:=torus.positions[indices[i]],torus.positions[indices[i+1]],torus.positions[indices[i+2]]
                n:=Vec3{(p1-p0).y*(p2-p0).z-(p1-p0).z*(p2-p0).y,(p1-p0).z*(p2-p0).x-(p1-p0).x*(p2-p0).z,(p1-p0).x*(p2-p0).y-(p1-p0).y*(p2-p0).x}
                v:=p0-camera
                if n.x*v.x+n.y*v.y+n.z*v.z<-1e-6 {testing.expect(t,false,"the cone culls a cluster with a front face");return}
            }
        }
    }
    testing.expect(t,culled>0,"some cameras see clusters from behind")
    center,radius:=spheres_bound({{0,0,0},{4,0,0},{0,3,0}},{1,0.5,2})
    for s in ([3][2]Vec3{{{0,0,0},{1,0,0}},{{4,0,0},{0.5,0,0}},{{0,3,0},{2,0,0}}}) {
        d:=s[0]-center
        testing.expect(t,math.sqrt(d.x*d.x+d.y*d.y+d.z*d.z)+s[1].x<=radius*(1+1e-5),"the sphere holds every sphere")
    }
    local_vertices:[8]u32
    local_triangles:[6]u8
    testing.expect_value(t,meshlet_local_indices(local_vertices[:],local_triangles[:],{7,9,7,9,3,5}),4)
    testing.expect(t,local_vertices[local_triangles[4]]==3 && local_vertices[local_triangles[2]]==7)
}

@(test)
partition_makes_groups_of_about_the_target_and_joins_near_pieces :: proc(t:^testing.T) {
    // Small cubes in a grid that touch nothing: only places join them.
    positions:=make([dynamic]Vec3,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    counts:=make([dynamic]u32,context.temp_allocator)
    cube:Mesh_Buffer
    mesh_buffer_init(&cube,context.temp_allocator)
    cube_build(&cube,{0.2,0.2,0.2})
    for x in 0..<10 {for z in 0..<10 {
        first:=u32(len(positions))
        for p in cube.positions {append(&positions,p+Vec3{f32(x),0,f32(z)})}
        for index in cube.indices {append(&indices,first+index)}
        append(&counts,u32(len(cube.indices)))
    }}
    groups:=make([]u32,len(counts),context.temp_allocator)
    count,failed:=clusters_partition(groups,indices[:],counts[:],positions[:],8)
    testing.expect_value(t,failed,Partition_Error.None)
    sizes:=make([]int,count,context.temp_allocator)
    for g in groups {sizes[g]+=1}
    for s in sizes {testing.expect(t,s>=1 && s<=8+8/3)}
    testing.expectf(t,count<=len(counts)/4,"%d groups of %d pieces",count,len(counts))
    // Each group is a patch of neighbors, not pieces from across the grid.
    for g in 0..<count {
        lo,hi:=Vec3{max(f32),max(f32),max(f32)},Vec3{-max(f32),-max(f32),-max(f32)}
        for group,c in groups {
            if int(group)!=g {continue}
            p:=positions[c*len(cube.positions)]
            lo,hi={min(lo.x,p.x),0,min(lo.z,p.z)},{max(hi.x,p.x),0,max(hi.z,p.z)}
        }
        testing.expectf(t,hi.x-lo.x<=4 && hi.z-lo.z<=4,"group %d spans %v",g,hi-lo)
    }
    again:=make([]u32,len(counts),context.temp_allocator)
    clusters_partition(again,indices[:],counts[:],positions[:],8)
    testing.expect(t,bytes_equal(again,groups))
    _,failed=clusters_partition(groups,indices[:],counts[:2],positions[:],8)
    testing.expect_value(t,failed,Partition_Error.Invalid_Clusters)
}

// A chain with only its newest vertex live crosses every word of the
// frontier. At local index 255 even a point triangle must come before
// the detached island nearer the center of the meshlet.
@(test)
meshlets_follow_the_last_live_vertex_before_a_nearer_island :: proc(t:^testing.T) {
    positions:[259]Vec3
    for &p,i in positions {p={f32(i),f32(i%2),0}}
    for &p in positions[256:] {p={100,0,1}}
    indices:[130*3]u32
    for i in 0..<128 {
        v:=u32(i*2)
        indices[i*3]=v-1 if i>0 else 0
        indices[i*3+1]=v
        indices[i*3+2]=v+1
    }
    copy(indices[128*3:],[]u32{255,255,255,256,257,258})
    out:=make([]Meshlet,meshlets_bound(len(indices),256,1),context.temp_allocator)
    vertices:[len(indices)]u32
    triangles:[len(indices)]u8
    count,err:=meshlets_build(out,vertices[:],triangles[:],indices[:],positions[:],256,1,512)
    testing.expect_value(t,err,Meshlet_Error.None)
    if !testing.expect_value(t,count,2) {return}
    testing.expect_value(t,out[0].vertex_count,u32(256))
    testing.expect_value(t,out[0].triangle_count,u32(129))
    for m in out[:count] {
        for k in m.triangle_offset..<m.triangle_offset+3*m.triangle_count {
            testing.expect_value(t,vertices[m.vertex_offset+u32(triangles[k])],indices[k])
        }
    }
}
