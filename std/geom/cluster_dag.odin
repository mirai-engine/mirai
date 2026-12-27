package geom

import "base:runtime"
import "core:math"

// The DAG of clusters of a mesh, made when it is cooked: a port of the
// builder of demo/clusterlod.h of meshoptimizer 1.3 (MIT, Arseny
// Kapoulkine) on simplify, meshlets_build and clusters_partition, after
// Karis, Nanite: a deep dive (2021).
//
// Level 0 is the mesh in clusters, those of each submesh apart. While a
// level has more than one cluster, or one of more than CLUSTER_ROOT_TRIANGLES
// (a small mesh, a clump of grass, the last cluster of a large one), its
// clusters are partitioned in groups;
// the triangles of each group are simplified to CLUSTER_SIMPLIFY_RATIO of
// them with the vertices it shares with other groups locked, and split again
// in clusters, which make the next level. Where the seams of attributes stop
// the simplifier short of its target, it runs again with Permissive; the
// outlines between submeshes are protected, and vertex_lock protects the
// other seams that must stay. A group that still keeps more than
// CLUSTER_SIMPLIFY_STUCK of its triangles (faceted pieces, a seam on every
// edge) runs once more crossing the seams vertex_lock protects, its error
// that of the attributes it loses too, though no more than
// CLUSTER_ERROR_EDGE_LIMIT times its longest edge: where its triangles are
// within the threshold, what their attributes lose is too. If that is stuck
// as well, the group stops there.
//
// The error of a group is its own simplification error or that of its
// clusters, whichever is larger, in a sphere around theirs: both grow from
// the leaves to the roots, so the cut of clusters whose own error projects
// within a threshold and whose parent's does not is a whole surface, and
// the locked borders join its clusters without cracks. The places of a
// group that stops stay locked in every level above, since its clusters are
// drawn next to any of them.

CLUSTER_MAX_TRIANGLES :: 128
// Local indices are bytes. The renderer draws CLUSTER_MAX_TRIANGLES*3
// corners per cluster whatever its size, so a cluster should be full: with
// seams of attributes 128 triangles can need more than 128 vertices, and up
// to 256 keeps such clusters full.
CLUSTER_MAX_VERTICES :: 256
CLUSTER_MIN_TRIANGLES :: CLUSTER_MAX_TRIANGLES/3 // a cluster is cut where the next triangle is far only once it has this many
CLUSTER_SPLIT_FACTOR :: 2                       // far: beyond this many expected radii of a cluster
CLUSTER_GROUP_SIZE :: 16                        // clusters a group aims at; it may have a third more
CLUSTER_SIMPLIFY_RATIO :: 0.5
// A level of a lone cluster with more triangles is simplified once more: what
// is far enough draws a root this small, a mesh of one cluster included.
CLUSTER_ROOT_TRIANGLES :: CLUSTER_MAX_TRIANGLES/4
CLUSTER_SIMPLIFY_STUCK :: 0.85
// Of the longest edge of the triangles of a group (the short edge of each, or
// half its long one for a sliver), the most its attributes add to its error.
CLUSTER_ERROR_EDGE_LIMIT :: 1
// The order of the triangles of a cluster: how many edge matches
// meshlet_optimize weighs before it takes one.
CLUSTER_OPTIMIZE_LEVEL :: 1

// A sphere and the error of the geometry it bounds, both in the units of
// the positions: the cull projects the error at the nearest point of the
// sphere.
Cluster_Lod :: struct {center:Vec3,radius:f32,error:f32}

// A cluster: its vertices are Cluster_Dag.vertices[first_vertex:][:vertex_count],
// vertices of the mesh, and its triangles
// Cluster_Dag.triangles[first_triangle*3:][:triangle_count*3], indices into
// those. It is drawn where own projects within the threshold and parent does
// not: own is reached by this cluster (error 0 at level 0), parent by the
// group it belongs to, which every cluster of the group shares, with error
// max(f32) at a root. The clusters of a group are contiguous, and those of
// a level come after the levels before.
Cluster :: struct {
    first_vertex,vertex_count:u32,
    first_triangle,triangle_count:u32,
    bounds:Cluster_Bounds, // of its own triangles, for culling
    own,parent:Cluster_Lod,
    group:u32,     // the clusters that share its parent
    generator:u32, // the group it was simplified from, its children; NONE at level 0
    level:u32,
    submesh:u32,
}

Cluster_Dag :: struct {
    clusters:[dynamic]Cluster,
    vertices:[dynamic]u32,      // of the positions it was built from, then of made past them
    made:[dynamic]Cluster_Made, // the vertices of the islands of its clusters
    triangles:[dynamic]u8,
    groups:int,
    levels:int,
}

// The triangles of indices[first_index:][:index_count], all of submesh.
Cluster_Range :: struct {first_index,index_count,submesh:u32}

// What the DAG is built from. attributes and attribute_weights are those of
// simplify; vertex_lock, empty or one per vertex, adds its flags (Protect
// for the seams that Permissive must keep) to the locks of each level.
// islands are pruned instead (cluster_islands.odin): their triangles are
// their outlines, of island_indices, and none of ranges.
Cluster_Source :: struct {
    positions:[]Vec3,
    indices:[]u32,
    ranges:[]Cluster_Range, // the submeshes; a vertex is of one only
    attributes:[]f32,
    attribute_weights:[]f32,
    vertex_lock:[]Simplify_Vertex,
    islands:[]Cluster_Island,
    island_rungs:[]Cluster_Island_Rung,
    island_indices:[]u32,
}

Cluster_Error :: enum u8 {None,Invalid_Mesh,Invalid_Attributes,Out_Of_Memory}

cluster_dag_destroy :: proc(dag:^Cluster_Dag) {
    delete(dag.clusters);delete(dag.vertices);delete(dag.triangles);delete(dag.made)
    dag^={}
}

// A cluster of a level being built: its mesh indices are
// indices[index_offset:][:index_count].
@(private)
Pending :: struct {
    index_offset,index_count:u32,
    own:Cluster_Lod,
    generator:u32, // the group it was simplified from, NONE at level 0
    submesh:u32,
}

@(private)
Dag_Builder :: struct {
    source:Cluster_Source,
    dag:^Cluster_Dag,
    // Of each vertex: where it is in the part meshlets_build is given, NONE elsewhere.
    local_of:[]u32,
    local_positions:[dynamic]Vec3,
    local_indices:[dynamic]u32,
    globals:[dynamic]u32,
    meshlets:[dynamic]Meshlet,
    meshlet_vertices:[dynamic]u32,
    meshlet_triangles:[dynamic]u8,
    // The triangles of a cluster in the order of meshlet_optimize; level 0 alone keeps the order
    // it is given in, which decoding it gives back.
    reorder:bool,
}

// Splits the triangles of indices (all of submesh) in clusters appended to
// pending, their indices to cluster_indices.
@(private="file")
clusterize :: proc(b:^Dag_Builder,indices:[]u32,submesh:u32,own:Cluster_Lod,generator:u32,pending:^[dynamic]Pending,cluster_indices:^[dynamic]u32) -> Cluster_Error #no_bounds_check {
    if len(indices)==0 {return .None}
    // The part numbered by first use, so the work is that of the part and not of the mesh.
    clear(&b.local_positions);clear(&b.globals)
    if resize(&b.local_indices,len(indices))!=nil {return .Out_Of_Memory}
    for index,i in indices {
        if b.local_of[index]==NONE {
            b.local_of[index]=u32(len(b.globals))
            _,no_global:=append(&b.globals,index)
            _,no_position:=append(&b.local_positions,b.source.positions[index])
            if no_global!=nil || no_position!=nil {return .Out_Of_Memory}
        }
        b.local_indices[i]=b.local_of[index]
    }
    for index in b.globals {b.local_of[index]=NONE}
    bound:=meshlets_bound(len(indices),CLUSTER_MAX_VERTICES,CLUSTER_MIN_TRIANGLES)
    if resize(&b.meshlets,bound)!=nil || resize(&b.meshlet_vertices,len(indices))!=nil || resize(&b.meshlet_triangles,len(indices))!=nil {return .Out_Of_Memory}
    count,failed:=meshlets_build(b.meshlets[:],b.meshlet_vertices[:],b.meshlet_triangles[:],b.local_indices[:],b.local_positions[:],CLUSTER_MAX_VERTICES,CLUSTER_MIN_TRIANGLES,CLUSTER_MAX_TRIANGLES,0,CLUSTER_SPLIT_FACTOR)
    if failed==.Out_Of_Memory {return .Out_Of_Memory}
    if failed!=.None {return .Invalid_Mesh}
    for meshlet in b.meshlets[:count] {
        // In an order that reuses vertices: what the coding of its page and the fetches of its pixels gain.
        if b.reorder {meshlet_optimize(b.meshlet_vertices[meshlet.vertex_offset:][:meshlet.vertex_count],b.meshlet_triangles[meshlet.triangle_offset:][:meshlet.triangle_count*3],CLUSTER_OPTIMIZE_LEVEL)}
        offset:=u32(len(cluster_indices))
        for k in 0..<meshlet.triangle_count*3 {
            local:=b.meshlet_vertices[meshlet.vertex_offset+u32(b.meshlet_triangles[meshlet.triangle_offset+k])]
            if _,err:=append(cluster_indices,b.globals[local]);err!=nil {return .Out_Of_Memory}
        }
        if _,err:=append(pending,Pending{offset,meshlet.triangle_count*3,own,generator,submesh});err!=nil {return .Out_Of_Memory}
    }
    return .None
}

// Appends the clusters of a group to the DAG; returns its index. False
// without memory.
@(private)
group_output :: proc(b:^Dag_Builder,clusters:[]Pending,cluster_indices:[]u32,positions:[]Vec3,parent:Cluster_Lod,level:int) -> (group:u32,ok:bool) #no_bounds_check {
    dag:=b.dag
    group=u32(dag.groups)
    dag.groups+=1
    dag.levels=max(dag.levels,level+1)
    for c in clusters {
        indices:=cluster_indices[c.index_offset:][:c.index_count]
        cluster:=Cluster{
            first_vertex=u32(len(dag.vertices)),first_triangle=u32(len(dag.triangles)/3),triangle_count=c.index_count/3,
            bounds=cluster_bounds(indices,positions),own=c.own,parent=parent,group=group,generator=c.generator,level=u32(level),submesh=c.submesh,
        }
        vertices:[MESHLET_MAX_VERTICES]u32
        first_triangle:=len(dag.triangles)
        // Grown by doubling: resize takes exactly what it is asked for, and
        // an allocator that keeps what it gave (an importer's arena) would
        // keep a copy of every length the triangles ever had.
        if reserve_more(&dag.triangles,len(indices))!=nil || resize(&dag.triangles,first_triangle+len(indices))!=nil {return 0,false}
        count:=max(meshlet_local_indices(vertices[:],dag.triangles[first_triangle:],indices),0)
        cluster.vertex_count=u32(count)
        if _,error:=append(&dag.vertices,..vertices[:count]);error!=nil {return 0,false}
        if _,error:=append(&dag.clusters,cluster);error!=nil {return 0,false}
    }
    return group,true
}

@(private)
lod_merge :: proc(lods:[]Cluster_Lod,scratch:runtime.Allocator) -> (merged:Cluster_Lod,ok:bool) {
    centers,no_centers:=make([]Vec3,len(lods),scratch)
    radii,no_radii:=make([]f32,len(lods),scratch)
    if no_centers!=nil || no_radii!=nil {return}
    for lod,i in lods {
        centers[i],radii[i]=lod.center,lod.radius
        // As large as any of its clusters: the error never shrinks towards the roots.
        merged.error=max(merged.error,lod.error)
    }
    merged.center,merged.radius=spheres_bound(centers,radii)
    return merged,true
}

@(private="file")
source_valid :: proc(source:Cluster_Source) -> Cluster_Error {
    vertex_count:=len(source.positions)
    if len(source.indices)%3!=0 || vertex_count>=int(NONE) || len(source.vertex_lock)!=0 && len(source.vertex_lock)!=vertex_count {return .Invalid_Mesh}
    for index in source.indices {
        if int(index)>=vertex_count || !finite3(source.positions[index]) {return .Invalid_Mesh}
    }
    for r in source.ranges {
        if r.index_count%3!=0 || r.first_index%3!=0 || int(r.first_index)+int(r.index_count)>len(source.indices) {return .Invalid_Mesh}
    }
    for island in source.islands {
        if island.rung_count==0 || u64(island.first_rung)+u64(island.rung_count)>u64(len(source.island_rungs)) || !finite3(island.center) || !(island.radius>=0) || island.radius-island.radius!=0 {return .Invalid_Mesh}
    }
    for rung in source.island_rungs {
        if rung.index_count==0 || rung.index_count%3!=0 || u64(rung.first_index)+u64(rung.index_count)>u64(len(source.island_indices)) || !(rung.error>=0) || rung.error-rung.error!=0 {return .Invalid_Mesh}
    }
    for index in source.island_indices {
        if int(index)>=vertex_count || !finite3(source.positions[index]) {return .Invalid_Mesh}
    }
    if len(source.attribute_weights)>SIMPLIFY_MAX_ATTRIBUTES || len(source.attributes)!=vertex_count*len(source.attribute_weights) {return .Invalid_Attributes}
    for w in source.attribute_weights {
        if !(w>=0) || w-w!=0 {return .Invalid_Attributes}
    }
    for a in source.attributes {
        if a-a!=0 {return .Invalid_Attributes}
    }
    return .None
}

// Builds the DAG of clusters of a mesh into dag (cleared first; its memory
// in allocator). The triangles of each range are clusters of its submesh; a
// vertex used by two ranges of different submeshes is Invalid_Mesh, since a
// simplified triangle takes the submesh of its vertices. Equal input gives
// an identical DAG. Scratch memory comes from context.temp_allocator. An
// error leaves the DAG empty.
cluster_dag_build :: proc(dag:^Cluster_Dag,source:Cluster_Source,allocator:=context.allocator) -> (error:Cluster_Error) #no_bounds_check {
    cluster_dag_destroy(dag)
    dag.clusters=make([dynamic]Cluster,allocator)
    dag.vertices=make([dynamic]u32,allocator)
    dag.triangles=make([dynamic]u8,allocator)
    dag.made=make([dynamic]Cluster_Made,allocator)
    defer if error!=.None {dag_empty(dag)}
    if failed:=source_valid(source);failed!=.None {return failed}
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore=temp_is(allocator))
    scratch:=context.temp_allocator
    vertex_count:=len(source.positions)
    ranges:=source.ranges
    whole:=[1]Cluster_Range{{0,u32(len(source.indices)),0}}
    if len(ranges)==0 {ranges=whole[:]}

    // The submesh of each vertex.
    submesh_of:=make([]u32,vertex_count,scratch)
    if submesh_of==nil && vertex_count>0 {return .Out_Of_Memory}
    for &s in submesh_of {s=NONE}
    for r in ranges {
        for index in source.indices[r.first_index:][:r.index_count] {
            if submesh_of[index]!=NONE && submesh_of[index]!=r.submesh {return .Invalid_Mesh}
            submesh_of[index]=r.submesh
        }
    }
    // The first vertex at the position of each: the boundaries between groups are found by place.
    remap:=make([]u32,vertex_count,scratch)
    locks:=make([]Simplify_Vertex,vertex_count,scratch)
    // The outlines between submeshes stay, also where a stuck group crosses seams: no triangle
    // takes vertices of two.
    outline:=make([]Simplify_Vertex,vertex_count,scratch)
    // The locks of a level without the Protect of vertex_lock, for its stuck groups.
    relaxed:=make([]Simplify_Vertex,vertex_count,scratch)
    b:=Dag_Builder{source=source,dag=dag,reorder=true}
    b.local_of=make([]u32,vertex_count,scratch)
    if (remap==nil || locks==nil || outline==nil || relaxed==nil || b.local_of==nil) && vertex_count>0 {return .Out_Of_Memory}
    positions_weld(source.positions,0,remap)
    for v in 0..<vertex_count {
        if submesh_of[v]!=submesh_of[remap[v]] {
            outline[v]={.Protect}
            outline[remap[v]]={.Protect}
        }
    }
    copy(locks,outline)
    for &l in b.local_of {l=NONE}
    b.local_positions=make([dynamic]Vec3,scratch)
    b.local_indices=make([dynamic]u32,scratch)
    b.globals=make([dynamic]u32,scratch)
    b.meshlets=make([dynamic]Meshlet,scratch)
    b.meshlet_vertices=make([dynamic]u32,scratch)
    b.meshlet_triangles=make([dynamic]u8,scratch)

    clusters:=make([dynamic]Pending,scratch)
    cluster_indices:=make([dynamic]u32,scratch)
    for r in ranges {
        if failed:=clusterize(&b,source.indices[r.first_index:][:r.index_count],r.submesh,{},NONE,&clusters,&cluster_indices);failed!=.None {return failed}
    }
    // Level 0 is measured exactly; the levels above take the spheres of their groups, which keeps them growing.
    for &c in clusters {
        bounds:=cluster_bounds(cluster_indices[c.index_offset:][:c.index_count],source.positions)
        c.own={bounds.center,bounds.radius,0}
    }

    pending:=make([dynamic]Pending,scratch)
    pending_indices:=make([dynamic]u32,scratch)
    merged:=make([dynamic]u32,scratch)
    simplified:=make([dynamic]u32,scratch)
    by_submesh:=make([dynamic]u32,scratch)
    counts:=make([dynamic]u32,scratch)
    order:=make([dynamic]u32,scratch)
    group_of:=make([dynamic]u32,scratch)
    generators:=make([dynamic]u32,scratch)
    partition_indices:=make([dynamic]u32,scratch)
    sorted:=make([dynamic]Pending,scratch)
    seen:=make([]bool,vertex_count,scratch)
    // The places of the groups that stopped: their clusters stay drawn next to any level above.
    retired:=make([]bool,vertex_count,scratch)
    if (seen==nil || retired==nil) && vertex_count>0 {return .Out_Of_Memory}
    // A level and each of its groups take their scratch from an arena of
    // their own, let go after them: the temp allocator of the caller may be
    // one that frees nothing until it ends (an importer's), where the groups
    // of a mesh of millions of triangles would add up to tens of gigabytes.
    work:runtime.Arena
    defer runtime.arena_destroy(&work)
    depth:=0
    for len(clusters)>1 || len(clusters)==1 && clusters[0].index_count>CLUSTER_ROOT_TRIANGLES*3 {
        level_temp:=runtime.arena_temp_begin(&work)
        defer runtime.arena_temp_end(level_temp)
        context.temp_allocator=runtime.arena_allocator(&work)
        // The groups of this level, as runs of sorted.
        group_count:=1
        if resize(&group_of,len(clusters))!=nil {return .Out_Of_Memory}
        if len(clusters)>CLUSTER_GROUP_SIZE {
            clear(&partition_indices)
            corners:=0
            for c in clusters {corners+=int(c.index_count)}
            if resize(&counts,len(clusters))!=nil || resize(&generators,len(clusters))!=nil || reserve(&partition_indices,corners)!=nil {return .Out_Of_Memory}
            for c,i in clusters {
                for index in cluster_indices[c.index_offset:][:c.index_count] {append(&partition_indices,remap[index])}
                counts[i]=c.index_count
                generators[i]=c.generator
            }
            count,failed:=clusters_partition(group_of[:],partition_indices[:],counts[:],source.positions,CLUSTER_GROUP_SIZE,generators[:])
            if failed==.Out_Of_Memory {return .Out_Of_Memory}
            if failed!=.None {return .Invalid_Mesh}
            group_count=count
        } else {
            for &g in group_of {g=0}
        }
        offsets:=make([]u32,group_count+1,context.temp_allocator)
        if offsets==nil {return .Out_Of_Memory}
        for g in group_of {offsets[g+1]+=1}
        for g in 0..<group_count {offsets[g+1]+=offsets[g]}
        if resize(&sorted,len(clusters))!=nil || resize(&order,group_count)!=nil {return .Out_Of_Memory}
        copy(order[:],offsets[:group_count])
        for c,i in clusters {
            sorted[order[group_of[i]]]=c
            order[group_of[i]]+=1
        }

        // A place used by more than one group, or by one that stopped, is locked; vertex_lock and Protect stay.
        for &l,v in locks {
            if retired[v] {l+={.Lock}} else {l-={.Lock}}
        }
        for &s in seen {s=false}
        for g in 0..<group_count {
            group:=sorted[offsets[g]:offsets[g+1]]
            for c in group {
                for index in cluster_indices[c.index_offset:][:c.index_count] {
                    if seen[remap[index]] {locks[remap[index]]+={.Lock}}
                }
            }
            for c in group {
                for index in cluster_indices[c.index_offset:][:c.index_count] {seen[remap[index]]=true}
            }
        }
        for v in 0..<vertex_count {
            l:=locks[v]-{.Lock}
            if .Lock in locks[remap[v]] {l+={.Lock}}
            if len(source.vertex_lock)>0 {l+=source.vertex_lock[v]}
            locks[v]=l
        }

        clear(&pending);clear(&pending_indices)
        relaxed_made:=false
        for g in 0..<group_count {
            group_temp:=runtime.arena_temp_begin(&work)
            defer runtime.arena_temp_end(group_temp)
            group:=sorted[offsets[g]:offsets[g+1]]
            clear(&merged)
            corners:=0
            for c in group {corners+=int(c.index_count)}
            if reserve(&merged,corners)!=nil {return .Out_Of_Memory}
            for c in group {append(&merged,..cluster_indices[c.index_offset:][:c.index_count])}
            target:=int(f32(len(merged)/3)*CLUSTER_SIMPLIFY_RATIO)*3
            lods:=make([]Cluster_Lod,len(group),context.temp_allocator)
            for c,at in group {if lods!=nil {lods[at]=c.own}}
            bounds,bounded:=lod_merge(lods,context.temp_allocator)
            if !bounded || resize(&simplified,len(merged))!=nil {return .Out_Of_Memory}
            options:=Simplify_Options{.Sparse,.Error_Absolute}
            result,failed:=simplify(simplified[:],merged[:],source.positions,target,max(f32),options,source.attributes,source.attribute_weights,locks)
            if failed==.None && result.index_count>target {
                result,failed=simplify(simplified[:],merged[:],source.positions,target,max(f32),options+{.Permissive},source.attributes,source.attribute_weights,locks)
            }
            error:=result.position_error
            if failed==.None && f32(result.index_count)>f32(len(merged))*CLUSTER_SIMPLIFY_STUCK {
                if !relaxed_made {
                    for l,v in locks {relaxed[v]=l-{.Protect}+outline[v]}
                    relaxed_made=true
                }
                // Clamped, the error of the attributes reads as a distance, which the cut must see.
                result,failed=simplify(simplified[:],merged[:],source.positions,target,max(f32),options+{.Permissive,.Error_Clamped},source.attributes,source.attribute_weights,relaxed)
                error=max(result.position_error,min(result.result_error,group_edge(merged[:],source.positions)*CLUSTER_ERROR_EDGE_LIMIT))
            }
            if failed==.Out_Of_Memory {return .Out_Of_Memory}
            if failed!=.None {return .Invalid_Mesh}
            // Nothing is left empty: a group that loses every triangle keeps its largest, and
            // its error covers what it lost, as the side of a square of that area.
            if result.index_count==0 && len(merged)>0 {
                kept,lost:=group_largest(merged[:],source.positions)
                copy(simplified[:3],kept[:])
                result.index_count=3
                error=max(error,lost)
            }
            if f32(result.index_count)>f32(len(merged))*CLUSTER_SIMPLIFY_STUCK {
                // Stuck: the group is a root.
                bounds.error=max(f32)
                for c in group {
                    for index in cluster_indices[c.index_offset:][:c.index_count] {retired[remap[index]]=true}
                }
                if _,written:=group_output(&b,group[:],cluster_indices[:],source.positions,bounds,depth);!written {return .Out_Of_Memory}
                continue
            }
            kept:=simplified[:result.index_count]
            bounds.error=max(bounds.error,error,group_extent_loss(merged[:],kept,source.positions))
            id,written:=group_output(&b,group[:],cluster_indices[:],source.positions,bounds,depth)
            if !written {return .Out_Of_Memory}
            // The triangles that remain, by submesh, each split in clusters of the next level.
            if resize(&by_submesh,len(kept))!=nil {return .Out_Of_Memory}
            first:=0
            for first<len(kept) {
                submesh:=submesh_of[kept[first]]
                n:=0
                for t:=first;t<len(kept);t+=3 {
                    if submesh_of[kept[t]]==submesh {
                        copy(by_submesh[n:n+3],kept[t:t+3])
                        n+=3
                    }
                }
                if failed:=clusterize(&b,by_submesh[:n],submesh,bounds,id,&pending,&pending_indices);failed!=.None {return failed}
                // The next submesh not taken yet; taken triangles are marked by a repeated corner.
                for t:=first;t<len(kept);t+=3 {
                    if submesh_of[kept[t]]==submesh {kept[t+1]=kept[t];kept[t+2]=kept[t]}
                }
                for first<len(kept) && kept[first]==kept[first+1] && kept[first]==kept[first+2] {first+=3}
            }
        }
        clusters,pending=pending,clusters
        cluster_indices,pending_indices=pending_indices,cluster_indices
        depth+=1
    }
    if len(clusters)==1 {
        root:=clusters[0].own
        root.error=max(f32)
        if _,written:=group_output(&b,clusters[:],cluster_indices[:],source.positions,root,depth);!written {return .Out_Of_Memory}
    }
    return islands_dag(&b,source)
}

// Collapsing a short edge can erase a whole distant patch. No point of the
// remaining surface can be closer than the box of the surviving triangles.
@(private)
group_extent_loss :: proc "contextless" (indices,kept:[]u32,positions:[]Vec3) -> f32 #no_bounds_check {
    lo:=positions[kept[0]]
    hi:=lo
    for i in kept[1:] {
        p:=positions[i]
        lo={min(lo.x,p.x),min(lo.y,p.y),min(lo.z,p.z)}
        hi={max(hi.x,p.x),max(hi.y,p.y),max(hi.z,p.z)}
    }
    furthest:f32
    for i in indices {
        p:=positions[i]
        x,y,z:=max(lo.x-p.x,p.x-hi.x,0),max(lo.y-p.y,p.y-hi.y,0),max(lo.z-p.z,p.z-hi.z,0)
        furthest=max(furthest,x*x+y*y+z*z)
    }
    return math.sqrt(furthest)
}

// The longest edge of the triangles of indices, of each its shortest, or
// half its longest where that is more (a sliver keeps its length).
@(private)
group_edge :: proc "contextless" (indices:[]u32,positions:[]Vec3) -> f32 #no_bounds_check {
    longest:f32
    for t:=0;t+2<len(indices);t+=3 {
        a,b,c:=positions[indices[t]],positions[indices[t+1]],positions[indices[t+2]]
        ab,ac,bc:=b-a,c-a,c-b
        eab,eac,ebc:=ab.x*ab.x+ab.y*ab.y+ab.z*ab.z,ac.x*ac.x+ac.y*ac.y+ac.z*ac.z,bc.x*bc.x+bc.y*bc.y+bc.z*bc.z
        longest=max(longest,min(eab,eac,ebc),max(eab,eac,ebc)/4)
    }
    return math.sqrt(longest)
}

// The largest triangle of indices, which a group that would lose every one
// keeps, and how far that is from them all: the side of a square of the area
// the others had.
@(private)
group_largest :: proc "contextless" (indices:[]u32,positions:[]Vec3) -> (kept:[3]u32,lost:f32) {
    largest,largest_area,total:=0,f32(-1),f32(0)
    for t:=0;t+2<len(indices);t+=3 {
        a,b,c:=positions[indices[t]],positions[indices[t+1]],positions[indices[t+2]]
        u,v:=b-a,c-a
        n:=Vec3{u.y*v.z-u.z*v.y,u.z*v.x-u.x*v.z,u.x*v.y-u.y*v.x}
        area:=0.5*math.sqrt(n.x*n.x+n.y*n.y+n.z*n.z)
        total+=area
        if area>largest_area {largest,largest_area=t,area}
    }
    if len(indices)>=3 {kept={indices[largest],indices[largest+1],indices[largest+2]}}
    return kept,math.sqrt(max(total-largest_area,0))
}

// Nothing of a DAG that did not end stays: its last group would be cut short.
@(private="file")
dag_empty :: proc(dag:^Cluster_Dag) {
    clear(&dag.clusters);clear(&dag.vertices);clear(&dag.triangles);clear(&dag.made)
    dag.groups,dag.levels=0,0
}

// Builds the clusters of level 0 alone in the format of the DAG: one group
// whose clusters share the sphere of the mesh as own and parent sphere, with
// no error of their own and nothing that replaces them (max(f32)), so every
// view draws them. An error leaves the DAG empty.
cluster_level_build :: proc(dag:^Cluster_Dag,positions:[]Vec3,indices:[]u32,ranges:[]Cluster_Range,allocator:=context.allocator) -> (result:Cluster_Error) #no_bounds_check {
    cluster_dag_destroy(dag)
    dag.clusters=make([dynamic]Cluster,allocator)
    dag.vertices=make([dynamic]u32,allocator)
    dag.triangles=make([dynamic]u8,allocator)
    dag.made=make([dynamic]Cluster_Made,allocator)
    defer if result!=.None {dag_empty(dag)}
    if failed:=source_valid({positions=positions,indices=indices,ranges=ranges});failed!=.None {return failed}
    if len(ranges)==0 {return .None}
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore=temp_is(allocator))
    scratch:=context.temp_allocator
    corners:=0
    for r in ranges {corners+=int(r.index_count)}
    points:=make([dynamic]Vec3,0,corners,scratch)
    for r in ranges {
        for index in indices[r.first_index:][:r.index_count] {append(&points,positions[index])}
    }
    center,radius:=spheres_bound(points[:])
    b:=Dag_Builder{source={positions=positions,indices=indices},dag=dag}
    b.local_of=make([]u32,len(positions),scratch)
    if b.local_of==nil && len(positions)>0 {return .Out_Of_Memory}
    for &l in b.local_of {l=NONE}
    b.local_positions=make([dynamic]Vec3,scratch)
    b.local_indices=make([dynamic]u32,scratch)
    b.globals=make([dynamic]u32,scratch)
    b.meshlets=make([dynamic]Meshlet,scratch)
    b.meshlet_vertices=make([dynamic]u32,scratch)
    b.meshlet_triangles=make([dynamic]u8,scratch)
    clusters:=make([dynamic]Pending,scratch)
    cluster_indices:=make([dynamic]u32,0,corners,scratch)
    // In the scratch of the caller, who may keep it for its next mesh.
    work:=runtime.Arena{backing_allocator=scratch,minimum_block_size=1<<18}
    defer runtime.arena_destroy(&work)
    for r in ranges {
        // The scratch of a range goes with it (cluster_dag_build says why).
        range_temp:=runtime.arena_temp_begin(&work)
        defer runtime.arena_temp_end(range_temp)
        context.temp_allocator=runtime.arena_allocator(&work)
        if failed:=clusterize(&b,indices[r.first_index:][:r.index_count],r.submesh,{center,radius,0},NONE,&clusters,&cluster_indices);failed!=.None {return failed}
    }
    if _,written:=group_output(&b,clusters[:],cluster_indices[:],positions,{center,radius,max(f32)},0);!written {return .Out_Of_Memory}
    return .None
}
