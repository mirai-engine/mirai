package geom

import "core:math"
import "core:fmt"
import "core:testing"
import "mirai:std/base"
import mm "mirai:std/math"

// A closed torus welded by position, in two parts its outer half of submesh 1
// with vertices of its own on the outline between the halves, and a uv per
// vertex: attributes are the normal and the uv. Faceted, as a crystal: each
// triangle has vertices of its own with its flat normal and a uv chart of
// its own, so a protected seam runs along every edge.
@(private="file")
Two_Part_Torus :: struct {
    positions:[dynamic]Vec3,
    indices:[dynamic]u32,
    attributes:[dynamic]f32,
    ranges:[2]Cluster_Range,
    protect:[dynamic]Simplify_Vertex, // Protect on every vertex of a faceted one
}

@(private="file")
two_part_torus :: proc(out:^Two_Part_Torus,segments,sides:int,faceted:=false,parts:=2) {
    raw:Mesh_Buffer
    mesh_buffer_init(&raw,context.temp_allocator)
    torus_build(&raw,1,0.35,segments,sides)
    welded:Mesh_Buffer
    mesh_buffer_init(&welded,context.temp_allocator)
    mesh_weld({positions=raw.positions[:],indices=raw.indices[:]},0,&welded)
    out.positions=make([dynamic]Vec3,context.temp_allocator)
    out.indices=make([dynamic]u32,context.temp_allocator)
    out.attributes=make([dynamic]f32,context.temp_allocator)
    out.protect=make([dynamic]Simplify_Vertex,context.temp_allocator)
    if faceted {
        for part in 0..<2 {
            out.ranges[part]={u32(len(out.indices)),0,u32(part)}
            for t:=0;t<len(welded.indices);t+=3 {
                p0,p1,p2:=welded.positions[welded.indices[t]],welded.positions[welded.indices[t+1]],welded.positions[welded.indices[t+2]]
                c:=(p0+p1+p2)/3
                if (parts==2 && c.x*c.x+c.z*c.z>1)!=(part==1) {continue}
                e1,e2:=p1-p0,p2-p0
                n:=Vec3{e1.y*e2.z-e1.z*e2.y,e1.z*e2.x-e1.x*e2.z,e1.x*e2.y-e1.y*e2.x}
                n*=1/math.sqrt(n.x*n.x+n.y*n.y+n.z*n.z)
                chart:=f32(t/3%61)
                for p in ([]Vec3{p0,p1,p2}) {
                    append(&out.indices,u32(len(out.positions)))
                    append(&out.positions,p)
                    append(&out.attributes,n.x,n.y,n.z,p.x*0.25+chart,p.z*0.25)
                    append(&out.protect,Simplify_Vertex{.Protect})
                }
            }
            out.ranges[part].index_count=u32(len(out.indices))-out.ranges[part].first_index
        }
        return
    }
    // The vertex of each welded one in each part.
    of:=make([][2]u32,len(welded.positions),context.temp_allocator)
    for &o in of {o={NONE,NONE}}
    for part in 0..<2 {
        out.ranges[part]={u32(len(out.indices)),0,u32(part)}
        for t:=0;t<len(welded.indices);t+=3 {
            c:=(welded.positions[welded.indices[t]]+welded.positions[welded.indices[t+1]]+welded.positions[welded.indices[t+2]])/3
            outer:=parts==2 && c.x*c.x+c.z*c.z>1
            if outer!=(part==1) {continue}
            for index in welded.indices[t:t+3] {
                if of[index][part]==NONE {
                    of[index][part]=u32(len(out.positions))
                    p:=welded.positions[index]
                    append(&out.positions,p)
                    ring:=Vec3{p.x,0,p.z}*(1/math.sqrt(p.x*p.x+p.z*p.z))
                    n:=p-ring
                    n*=1/math.sqrt(n.x*n.x+n.y*n.y+n.z*n.z)
                    append(&out.attributes,n.x,n.y,n.z,p.x*0.25+f32(part),p.z*0.25)
                }
                append(&out.indices,of[index][part])
            }
        }
        out.ranges[part].index_count=u32(len(out.indices))-out.ranges[part].first_index
    }
}

// The edges by position used an odd number of times: a surface without
// cracks has none. A root may fold over itself, using an edge four times.
@(private="file")
open_edges :: proc(positions:[]Vec3,indices:[]u32) -> int {
    weld:=make([]u32,len(positions),context.temp_allocator)
    positions_weld(positions,0,weld)
    uses:=make(map[[2]u32]int,context.temp_allocator)
    for t:=0;t<len(indices);t+=3 {
        for k in 0..<3 {
            a,b:=weld[indices[t+k]],weld[indices[t+(k+1)%3]]
            uses[{min(a,b),max(a,b)}]+=1
        }
    }
    open:=0
    for _,n in uses {if n%2!=0 {open+=1}}
    return open
}

@(private="file")
projected :: proc(lod:Cluster_Lod,camera:Vec3) -> f32 {
    d:=lod.center-camera
    distance:=math.sqrt(d.x*d.x+d.y*d.y+d.z*d.z)-lod.radius
    return lod.error/max(distance,0.01)
}

// The mesh indices of the clusters the cut at threshold from camera draws.
@(private="file")
cut :: proc(dag:^Cluster_Dag,camera:Vec3,threshold:f32) -> [dynamic]u32 {
    indices:=make([dynamic]u32,context.temp_allocator)
    for c in dag.clusters {
        if projected(c.own,camera)<=threshold && projected(c.parent,camera)>threshold {
            for k in 0..<c.triangle_count*3 {append(&indices,dag.vertices[c.first_vertex+u32(dag.triangles[c.first_triangle*3+k])])}
        }
    }
    return indices
}

@(test)
meshlets_hold_every_triangle_once_within_their_limits :: proc(t:^testing.T) {
    torus:Two_Part_Torus
    two_part_torus(&torus,96,48)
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
    torus:Two_Part_Torus
    two_part_torus(&torus,96,48)
    meshlets:=make([]Meshlet,meshlets_bound(len(torus.indices),CLUSTER_MAX_VERTICES,CLUSTER_MIN_TRIANGLES),context.temp_allocator)
    vertices:=make([]u32,len(torus.indices),context.temp_allocator)
    triangles:=make([]u8,len(torus.indices),context.temp_allocator)
    count,_:=meshlets_build(meshlets,vertices,triangles,torus.indices[:],torus.positions[:],CLUSTER_MAX_VERTICES,CLUSTER_MIN_TRIANGLES,CLUSTER_MAX_TRIANGLES,0,CLUSTER_SPLIT_FACTOR)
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
    torus:Two_Part_Torus
    two_part_torus(&torus,64,32)
    meshlets:=make([]Meshlet,meshlets_bound(len(torus.indices),CLUSTER_MAX_VERTICES,CLUSTER_MIN_TRIANGLES),context.temp_allocator)
    vertices:=make([]u32,len(torus.indices),context.temp_allocator)
    triangles:=make([]u8,len(torus.indices),context.temp_allocator)
    count,_:=meshlets_build(meshlets,vertices,triangles,torus.indices[:],torus.positions[:],CLUSTER_MAX_VERTICES,CLUSTER_MIN_TRIANGLES,CLUSTER_MAX_TRIANGLES,0.5)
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

// The checks a DAG passes whatever the mesh: limits, submeshes, errors that
// grow to the roots, group borders kept, and cuts without cracks.
@(private)
dag_check :: proc(t:^testing.T,dag:^Cluster_Dag,positions:[]Vec3,indices:[]u32,ranges:[]Cluster_Range,closed:bool,loc:=#caller_location) {
    submesh_of:=make(map[u32]u32,context.temp_allocator)
    for r in ranges {for index in indices[r.first_index:][:r.index_count] {submesh_of[index]=r.submesh}}
    triangles_of_level0:=0
    for c in dag.clusters {
        if c.triangle_count>CLUSTER_MAX_TRIANGLES || c.vertex_count>CLUSTER_MAX_VERTICES || c.triangle_count==0 {testing.expectf(t,false,"a cluster of %d triangles and %d vertices",c.triangle_count,c.vertex_count,loc=loc);return}
        for v in dag.vertices[c.first_vertex:][:c.vertex_count] {
            if submesh_of[v]!=c.submesh {testing.expect(t,false,"a cluster crosses submeshes",loc=loc);return}
        }
        if c.level==0 {triangles_of_level0+=int(c.triangle_count)}
        // The parent is reached later, by a sphere around this one.
        d:=c.parent.center-c.own.center
        if !(c.own.error<=c.parent.error) || math.sqrt(d.x*d.x+d.y*d.y+d.z*d.z)+c.own.radius>c.parent.radius*1.0001+1e-6 {
            testing.expectf(t,false,"cluster of level %d: own %v, parent %v",c.level,c.own,c.parent,loc=loc)
            return
        }
    }
    testing.expect_value(t,triangles_of_level0,len(indices)/3,loc=loc)
    // Levels in order, the clusters of a group contiguous, and the generator
    // of a cluster a group of the level before whose parent is its own.
    group_parent:=make(map[u32]Cluster_Lod,context.temp_allocator)
    group_level:=make(map[u32]u32,context.temp_allocator)
    for c,at in dag.clusters {
        if at>0 {
            previous:=dag.clusters[at-1]
            if c.level<previous.level || c.group!=previous.group && c.group in group_parent {testing.expectf(t,false,"cluster %d is out of the order of levels and groups",at,loc=loc);return}
        }
        group_parent[c.group]=c.parent
        group_level[c.group]=c.level
        if c.level==0 {
            if c.generator!=NONE {testing.expect(t,false,"a cluster of level 0 has a generator",loc=loc);return}
        } else if parent,known:=group_parent[c.generator];!known || group_level[c.generator]+1!=c.level || parent!=c.own {
            testing.expectf(t,false,"cluster %d of level %d names a generator that did not make it",at,c.level,loc=loc)
            return
        }
    }
    // Every group keeps its border: what it was simplified into has the open
    // edges it had. Groups whose clusters have one parent are taken together,
    // since what they were simplified into is found by that parent.
    done:=make(map[Cluster_Lod]bool,context.temp_allocator)
    for g in dag.clusters {
        if g.parent.error==max(f32) || g.parent in done {continue}
        done[g.parent]=true
        before,after:=make([dynamic]u32,context.temp_allocator),make([dynamic]u32,context.temp_allocator)
        for c in dag.clusters {
            if c.level==g.level && c.parent==g.parent {
                for k in 0..<c.triangle_count*3 {append(&before,dag.vertices[c.first_vertex+u32(dag.triangles[c.first_triangle*3+k])])}
            }
            if c.level==g.level+1 && c.own==g.parent {
                for k in 0..<c.triangle_count*3 {append(&after,dag.vertices[c.first_vertex+u32(dag.triangles[c.first_triangle*3+k])])}
            }
        }
        if !edges_open_equal(positions,before[:],after[:]) {testing.expectf(t,false,"group %d at level %d moved its border",g.group,g.level,loc=loc);return}
    }
    // Cuts from cameras near and far, at thresholds fine and coarse.
    rng:=base.rng_make(11)
    for _ in 0..<24 {
        camera:=mm.random_in_sphere(&rng)*f32(1+rng_int(&rng,40))
        threshold:=f32(rng_int(&rng,6))*0.02
        drawn:=cut(dag,camera,threshold)
        if closed {
            if open:=open_edges(positions,drawn[:]);open!=0 {testing.expectf(t,false,"a cut from %v at %f has %d open edges",camera,threshold,open,loc=loc);return}
        } else if !edges_open_equal(positions,indices,drawn[:],ends_only=true) {
            testing.expectf(t,false,"a cut from %v at %f opens an edge inside the surface",camera,threshold,loc=loc)
            return
        }
    }
}

@(private="file")
rng_int :: proc(r:^base.Rng,below:int) -> int {return int(base.rng_u32(r)%u32(below))}

// Whether two triangle lists have the same open edges by position; with
// ends_only, whether every open edge of b joins places on open edges of a.
@(private)
edges_open_equal :: proc(positions:[]Vec3,a,b:[]u32,ends_only:=false) -> bool {
    weld:=make([]u32,len(positions),context.temp_allocator)
    positions_weld(positions,0,weld)
    open :: proc(weld,indices:[]u32) -> map[[2]u32]int {
        uses:=make(map[[2]u32]int,context.temp_allocator)
        for t:=0;t<len(indices);t+=3 {
            for k in 0..<3 {
                p,q:=weld[indices[t+k]],weld[indices[t+(k+1)%3]]
                if p!=q {uses[{min(p,q),max(p,q)}]+=1}
            }
        }
        result:=make(map[[2]u32]int,context.temp_allocator)
        for edge,n in uses {if n==1 {result[edge]=1}}
        return result
    }
    oa,ob:=open(weld,a),open(weld,b)
    if ends_only {
        ends:=make(map[u32]bool,context.temp_allocator)
        for edge in oa {ends[edge[0]]=true;ends[edge[1]]=true}
        for edge in ob {if !ends[edge[0]] || !ends[edge[1]] {return false}}
        return true
    }
    if len(oa)!=len(ob) {return false}
    for edge in oa {if edge not_in ob {return false}}
    return true
}

@(test)
cluster_dag_of_a_closed_mesh_cuts_without_cracks_and_is_deterministic :: proc(t:^testing.T) {
    weights:=[]f32{0.5,0.5,0.5,1,1}
    // Smooth, no group stops; faceted, the groups its seams stop cross them,
    // and what their attributes lose adds no more to an error than the
    // longest edge of the group. Each ends in roots of a few clusters, those
    // of two parts with every place of the outline between them, which stays.
    cases:=[]struct{name:string,faceted:bool,parts:int,roots:int}{
        {"smooth",false,2,CLUSTER_MAX_TRIANGLES},
        {"faceted",true,1,CLUSTER_MAX_TRIANGLES},
        {"faceted in two parts",true,2,5*CLUSTER_MAX_TRIANGLES},
    }
    torus:Two_Part_Torus
    source:Cluster_Source
    for c in cases {
        two_part_torus(&torus,128,64,c.faceted,c.parts)
        source={positions=torus.positions[:],indices=torus.indices[:],ranges=torus.ranges[:],attributes=torus.attributes[:],attribute_weights=weights,vertex_lock=torus.protect[:]}
        dag:Cluster_Dag
        defer cluster_dag_destroy(&dag)
        failed:=cluster_dag_build(&dag,source)
        testing.expect_value(t,failed,Cluster_Error.None)
        testing.expectf(t,dag.levels>=4,"%s: %d levels",c.name,dag.levels)
        root_triangles,stopped:=0,0
        for cluster in dag.clusters {
            if cluster.parent.error==max(f32) {
                root_triangles+=int(cluster.triangle_count)
                if cluster.level+1<u32(dag.levels) {stopped+=int(cluster.triangle_count)}
            }
        }
        testing.expectf(t,root_triangles<=c.roots,"%s: the roots have %d triangles of %d",c.name,root_triangles,len(torus.indices)/3)
        testing.expectf(t,stopped==0,"%s: groups of %d triangles stop below the top level",c.name,stopped)
        dag_check(t,&dag,torus.positions[:],torus.indices[:],torus.ranges[:],true)
        done:=make(map[Cluster_Lod]bool,context.temp_allocator)
        for g in dag.clusters {
            if g.parent.error==max(f32) || g.parent in done {continue}
            done[g.parent]=true
            corners:=make([dynamic]u32,context.temp_allocator)
            children:f32
            for k in dag.clusters {
                if k.level!=g.level || k.parent!=g.parent {continue}
                children=max(children,k.own.error)
                for corner in dag.triangles[k.first_triangle*3:][:k.triangle_count*3] {append(&corners,dag.vertices[k.first_vertex+u32(corner)])}
            }
            limit:=max(children,group_edge(corners[:],torus.positions[:])*CLUSTER_ERROR_EDGE_LIMIT)
            if g.parent.error>limit*1.0001 {testing.expectf(t,false,"%s: a group of level %d has an error of %f, its edge %f",c.name,g.level,g.parent.error,limit);break}
        }
        again:Cluster_Dag
        defer cluster_dag_destroy(&again)
        cluster_dag_build(&again,source)
        testing.expect(t,bytes_equal(again.clusters[:],dag.clusters[:]) && bytes_equal(again.vertices[:],dag.vertices[:]) && bytes_equal(again.triangles[:],dag.triangles[:]))
    }
    two_part_torus(&torus,128,64)
    source={positions=torus.positions[:],indices=torus.indices[:],ranges=torus.ranges[:],attributes=torus.attributes[:],attribute_weights=weights}
    again:Cluster_Dag
    defer cluster_dag_destroy(&again)
    // Locked vertices stop the groups around them, whose borders stay next to every level above.
    lock:=make([]Simplify_Vertex,len(torus.positions),context.temp_allocator)
    for p,v in torus.positions {if p.x>0.3 {lock[v]={.Lock}}}
    locked:=source
    locked.vertex_lock=lock
    testing.expect_value(t,cluster_dag_build(&again,locked),Cluster_Error.None)
    stuck:=false
    for c in again.clusters {stuck||=c.parent.error==max(f32) && c.level+1<u32(again.levels)}
    testing.expect(t,stuck,"some groups stop below the top level")
    dag_check(t,&again,torus.positions[:],torus.indices[:],torus.ranges[:],true)
    // A vertex of two submeshes is refused.
    shared:=torus.ranges
    shared[1].first_index-=3
    shared[1].index_count+=3
    testing.expect_value(t,cluster_dag_build(&again,{positions=torus.positions[:],indices=torus.indices[:],ranges=shared[:]}),Cluster_Error.Invalid_Mesh)
}

@(test)
cluster_level_is_drawn_whole_by_every_view :: proc(t:^testing.T) {
    ball:Mesh_Buffer
    mesh_buffer_init(&ball,context.temp_allocator)
    welded(&ball,proc(out:^Mesh_Buffer) {icosphere_build(out,1,5)})
    dag:Cluster_Dag
    defer cluster_dag_destroy(&dag)
    ranges:=[]Cluster_Range{{0,u32(len(ball.indices)),0}}
    testing.expect_value(t,cluster_level_build(&dag,ball.positions[:],ball.indices[:],ranges),Cluster_Error.None)
    testing.expect(t,dag.levels==1 && dag.groups==1 && len(dag.clusters)>1)
    triangles:u32
    for c in dag.clusters {
        triangles+=c.triangle_count
        testing.expect(t,c.level==0 && c.own.error==0 && c.parent.error==max(f32),"a cluster of level 0 alone has no error and nothing replaces it")
    }
    testing.expect_value(t,int(triangles)*3,len(ball.indices))
    rng:=base.rng_make(5)
    for _ in 0..<64 {
        camera:=mm.random_in_sphere(&rng)*f32(2+rng_int(&rng,60))
        threshold:=f32(rng_int(&rng,10))*0.002
        for c in dag.clusters {
            testing.expect(t,projected(c.own,camera)<=threshold && projected(c.parent,camera)>threshold,"a view leaves a cluster of level 0 alone out")
        }
    }
    // Without ranges there is nothing to build, and one outside the indices is refused.
    testing.expect_value(t,cluster_level_build(&dag,ball.positions[:],ball.indices[:],nil),Cluster_Error.None)
    testing.expect_value(t,len(dag.clusters),0)
    testing.expect_value(t,cluster_level_build(&dag,ball.positions[:],ball.indices[:],{{3,u32(len(ball.indices)),0}}),Cluster_Error.Invalid_Mesh)
}

// A cloud of cards of two triangles in two octaves of size a quarter of a
// metre apart, as the leaves of a crown, each an island of one outline, and
// a camera next to it: the DAG prunes them by group. No
// card is split between clusters, the errors grow to the roots in spheres
// around the clusters, every group draws in the clusters it was reduced into
// the area of its own within 2 %, and a camera at its edge draws fewer triangles
// than with all of the cloud as near.
@(test)
cluster_dag_prunes_a_cloud_of_islands_by_group :: proc(t:^testing.T) {
    CARDS :: 16384
    positions:=make([dynamic]Vec3,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    islands:=make([dynamic]Cluster_Island,context.temp_allocator)
    rungs:=make([dynamic]Cluster_Island_Rung,context.temp_allocator)
    rng:=base.rng_make(3)
    for card in 0..<CARDS {
        center:=mm.random_in_sphere(&rng)*4
        size:=f32(0.1) if card%4!=0 else 0.25
        first:=u32(len(positions))
        for corner in ([4][2]f32{{0,0},{1,0},{0,1},{1,1}}) {append(&positions,center+{(corner.x-0.5)*size,0,(corner.y-0.5)*size})}
        append(&rungs,Cluster_Island_Rung{u32(len(indices)),6,0})
        append(&indices,first,first+2,first+1,first+1,first+2,first+3)
        append(&islands,Cluster_Island{first_rung=u32(card),rung_count=1,class=0 if size<0.2 else 1,center=center,radius=size*math.SQRT_TWO/2,order=u64(base.rng_u32(&rng))})
    }
    source:=Cluster_Source{positions=positions[:],islands=islands[:],island_rungs=rungs[:],island_indices=indices[:]}
    dag:Cluster_Dag
    defer cluster_dag_destroy(&dag)
    if !testing.expect_value(t,cluster_dag_build(&dag,source),Cluster_Error.None) {return}
    testing.expectf(t,dag.levels>=4,"%d levels",dag.levels)
    // The place of a vertex of the DAG, and the card it is of.
    place :: proc(dag:^Cluster_Dag,positions:[]Vec3,v:u32) -> (Vec3,u32) {
        if int(v)<len(positions) {return positions[v],v/4}
        made:=dag.made[int(v)-len(positions)]
        return made.position,made.vertex/4
    }
    area :: proc(dag:^Cluster_Dag,positions:[]Vec3,c:Cluster) -> (sum:f32) {
        for k:=u32(0);k<c.triangle_count*3;k+=3 {
            p0,_:=place(dag,positions,dag.vertices[c.first_vertex+u32(dag.triangles[c.first_triangle*3+k])])
            p1,_:=place(dag,positions,dag.vertices[c.first_vertex+u32(dag.triangles[c.first_triangle*3+k+1])])
            p2,_:=place(dag,positions,dag.vertices[c.first_vertex+u32(dag.triangles[c.first_triangle*3+k+2])])
            a,b:=p1-p0,p2-p0
            n:=Vec3{a.y*b.z-a.z*b.y,a.z*b.x-a.x*b.z,a.x*b.y-a.y*b.x}
            sum+=0.5*math.sqrt(n.x*n.x+n.y*n.y+n.z*n.z)
        }
        return
    }
    for c in dag.clusters {
        if c.triangle_count>CLUSTER_MAX_TRIANGLES || c.vertex_count>CLUSTER_MAX_VERTICES || c.triangle_count==0 {testing.expectf(t,false,"a cluster of %d triangles",c.triangle_count);return}
        corners:=make(map[u32]int,context.temp_allocator)
        for k in 0..<c.triangle_count*3 {
            _,card:=place(&dag,positions[:],dag.vertices[c.first_vertex+u32(dag.triangles[c.first_triangle*3+k])])
            corners[card]+=1
        }
        for _,n in corners {if n!=6 {testing.expect(t,false,"a card is split between clusters");return}}
        d:=c.parent.center-c.own.center
        if !(c.own.error<=c.parent.error) || math.sqrt(d.x*d.x+d.y*d.y+d.z*d.z)+c.own.radius>c.parent.radius*1.0001+1e-6 {testing.expectf(t,false,"cluster of level %d: own %v, parent %v",c.level,c.own,c.parent);return}
    }
    // Each group against what it was reduced into.
    done:=make(map[Cluster_Lod]bool,context.temp_allocator)
    for g in dag.clusters {
        if g.parent.error==max(f32) || g.parent in done {continue}
        done[g.parent]=true
        before,after:f32
        for c in dag.clusters {
            if c.level==g.level && c.parent==g.parent {before+=area(&dag,positions[:],c)}
            if c.level==g.level+1 && c.own==g.parent {after+=area(&dag,positions[:],c)}
        }
        if abs(after-before)>0.02*before {testing.expectf(t,false,"a group of level %d draws %f, reduced %f",g.level,before,after);return}
    }
    // A camera at the edge of the cloud against the cut with all of it as near.
    SLOPE :: 0.04
    camera:=Vec3{4.5,0,0}
    near,all:u32
    for c in dag.clusters {
        if projected(c.own,camera)<=SLOPE && projected(c.parent,camera)>SLOPE {near+=c.triangle_count}
        allowed:=f32(SLOPE*0.5)
        if c.own.error<=allowed && !(c.parent.error<=allowed) {all+=c.triangle_count}
    }
    for c in dag.clusters {if c.first_vertex%40==0 {fmt.println(c.level,c.own.radius,c.own.error,c.parent.radius,c.parent.error,c.parent.center)}}
    testing.expectf(t,f32(near)<0.75*f32(all),"from the edge the cloud draws %d triangles, all of it as near %d",near,all)
    again:Cluster_Dag
    defer cluster_dag_destroy(&again)
    cluster_dag_build(&again,source)
    testing.expect(t,bytes_equal(again.clusters[:],dag.clusters[:]) && bytes_equal(again.vertices[:],dag.vertices[:]) && bytes_equal(again.made[:],dag.made[:]),"the same cloud gives the same DAG")
}

// A group of tiny disjoint triangles that would lose every one keeps the
// largest, and its error covers the area the others had.
@(test)
a_group_that_loses_every_triangle_keeps_its_largest :: proc(t:^testing.T) {
    Case :: struct {sides:[]f32,largest:int}
    cases:=[]Case{{{0.01,0.03,0.02},1},{{0.05},0},{{0.001,0.001,0.004,0.002},2}}
    for c in cases {
        positions:=make([dynamic]Vec3,context.temp_allocator)
        indices:=make([dynamic]u32,context.temp_allocator)
        total:f32
        for side,k in c.sides {
            first:=u32(len(positions))
            at:=Vec3{f32(k),0,0}
            append(&positions,at,at+{side,0,0},at+{0,side,0})
            append(&indices,first,first+1,first+2)
            total+=0.5*side*side
        }
        kept,lost:=group_largest(indices[:],positions[:])
        side:=c.sides[c.largest]
        testing.expectf(t,kept==[3]u32{u32(c.largest)*3,u32(c.largest)*3+1,u32(c.largest)*3+2},"%v keeps %v",c.sides,kept)
        testing.expectf(t,abs(lost-math.sqrt(total-0.5*side*side))<1e-6,"%v loses %f",c.sides,lost)
    }
}

// A mesh of one cluster (a clump of grass, a small prop) is simplified into
// coarser levels of one cluster each, about half the triangles of the one
// before, down to CLUSTER_ROOT_TRIANGLES: far away its cut draws that root,
// near it level 0. Each level reaches farther than the one before, and one
// already that small has no other.
@(test)
a_lone_cluster_is_simplified_into_coarser_levels :: proc(t:^testing.T) {
    positions:=make([dynamic]Vec3,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    Case :: struct {name:string,blades,grid:int,levels:[2]int}
    cases:=[?]Case{{"clump of 15 blades",15,0,{2,3}},{"plane of 8 by 8 quads",0,8,{2,3}},{"clump of 4 blades",4,0,{1,1}}}
    for c in cases {
        clear(&positions);clear(&indices)
        rng:=base.rng_make(7)
        // Blades of 5 triangles, tapering to a tip, a disc of them.
        for b in 0..<c.blades {
            angle:=f32(b)*2.4
            r:=0.5*math.sqrt((f32(b)+0.5)/f32(c.blades))
            base_at:=Vec3{r*math.cos(angle),0,r*math.sin(angle)}
            face:=f32(base.rng_u32(&rng)%628)*0.01
            across:=Vec3{math.cos(face),0,math.sin(face)}*0.04
            h:=0.35+f32(base.rng_u32(&rng)%25)*0.01
            first:=u32(len(positions))
            for step in 0..<3 {
                y:=f32(step)/3*h
                w:=1-0.4*f32(step)/3
                append(&positions,base_at-across*w+{0,y,0},base_at+across*w+{0,y,0})
            }
            append(&positions,base_at+{0,h,0})
            for k in u32(0)..<2 {
                a,bb,cc,d:=first+2*k,first+2*k+1,first+2*k+2,first+2*k+3
                append(&indices,a,bb,d,a,d,cc)
            }
            append(&indices,first+4,first+5,first+6)
        }
        // A plane of quads.
        n:=c.grid
        for z in 0..=n {for x in 0..=n {append(&positions,Vec3{f32(x),0.05*f32((x*7+z*3)%5),f32(z)})}}
        for z in 0..<n {
            for x in 0..<n {
                a:=u32(z*(n+1)+x)
                append(&indices,a,a+u32(n+1),a+1,a+1,a+u32(n+1),a+u32(n+2))
            }
        }
        dag:Cluster_Dag
        defer cluster_dag_destroy(&dag)
        if !testing.expect_value(t,cluster_dag_build(&dag,{positions=positions[:],indices=indices[:]}),Cluster_Error.None) {continue}
        testing.expectf(t,dag.levels>=c.levels[0] && dag.levels<=c.levels[1],"%s: %d levels",c.name,dag.levels)
        if dag.clusters[0].level!=0 || dag.clusters[0].triangle_count!=u32(len(indices)/3) {testing.expectf(t,false,"%s: level 0 is one cluster of the mesh",c.name);continue}
        before:=dag.clusters[0]
        for k in 1..<len(dag.clusters) {
            l:=dag.clusters[k]
            testing.expectf(t,l.level==before.level+1 && l.generator==before.group && l.own==before.parent,"%s: level %d follows the one before",c.name,l.level)
            testing.expectf(t,l.triangle_count<before.triangle_count && l.triangle_count*3>=before.triangle_count,"%s: %d triangles after %d",c.name,l.triangle_count,before.triangle_count)
            testing.expectf(t,before.parent.error>0 && before.parent.error<max(f32) && before.own.error<=before.parent.error,"%s: level %d reaches farther than the one before (%v, %v)",c.name,before.level,before.own,before.parent)
            before=l
        }
        root:=dag.clusters[len(dag.clusters)-1]
        testing.expectf(t,root.parent.error==max(f32) && (root.triangle_count<=CLUSTER_ROOT_TRIANGLES || len(dag.clusters)==1),"%s: a root of %d triangles",c.name,root.triangle_count)
        far,near:=cut(&dag,{0,0,1000},0.01),cut(&dag,{0,0,0.5},0.0001)
        testing.expectf(t,len(far)==int(root.triangle_count)*3 && len(near)==len(indices),"%s: far it draws %d corners, near %d",c.name,len(far),len(near))
    }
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
