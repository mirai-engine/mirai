package pcg

import "base:runtime"
import "core:slice"
import "mirai:core"
import volume "mirai:engine/volume"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"
import "mirai:std/spatial"

// Generate the nearest changed cells within one deterministic budget per tick.
// Results are immutable. Restored selections bind to them before gameplay.
GENERATE_POINTS :: 1 << 18 // candidate points a tick builds, at least one cell
CELL_COST_MIN :: 64        // points a cell counts for, however few it scatters

@(storage,life="world_host",replay_driver)
Pcg_Generated :: struct {
    cache:map[u64]^Result,
    epoch:u64,
    graphs:[dynamic]Generated_Graph,
    workers:[dynamic]Pcg_Scratch, // by job worker
    seen:Zone_Changes,
    ids:core.Seen,
    zones_hash:u64, // change detector only, never part of a cell's cache key
    index:Zone_Index,
    allocator:runtime.Allocator,
    stats:Pcg_Generated_Stats,
}
Pcg_Generated_Stats :: struct {builds,cells,placed:u64}
Generated_Graph :: struct {using state:Graph_State,cells:[dynamic]Generated_Cell}
Graph_State :: struct {
    entity:core.Entity,
    key:u64,        // of what all its cells are built from: its source, seed, frame and Volume
    zones:u64,      // the inputs last compared against the cells
    ground:u32,     // the revision of its ground owner, and of the cells it wants, when its cells were last compared
    wants:u32,      // membership only; ground_wants supplies current build priorities
    suppressed:u64, // the hash of what was taken out of it then
    revision:u32,   // raised when one of its cells places otherwise
    pending:bool,   // some cells wait for the budget of a tick
}
Cell_State :: struct {
    coord:[2]i32,
    key:u64,        // graph key and the zones and spline spans that reach this cell
    ground:u32,     // the revision of its tile then
    suppressed:u64, // the hash of what was taken out of it then
    built:bool,
    revision:u32,   // raised each time it places otherwise
}
Generated_Cell :: struct {
    using state:Cell_State,
    content:u64,
    placed:[dynamic]Placed,
    occupied:Occupancy, // with Micro layers in its source: where its Macro and Meso points stand, suppressed ones too
    occupied_hash:u64,  // of occupied; 0 when nothing is covered
}

pcg_generated_free :: proc(g:^Pcg_Generated) {
    for &graph in g.graphs {graph_cells_free(&graph)}
    for _,r in g.cache {release(r)}
    delete(g.cache)
    for &ch in g.index.channels {
        spatial.dynamic_tree_destroy(&ch.tree)
        delete(ch.proxies)
    }
    delete(g.index.hashes)
    delete(g.index.rows)
    for &w in g.workers {scratch_destroy(&w)}
    delete(g.graphs);delete(g.workers)
    g^={}
}

@(private)
graph_cells_free :: proc(graph:^Generated_Graph) {
    for &cell in graph.cells {if cell.content==0 {delete(cell.placed)}}
    delete(graph.cells)
    graph.cells={}
}

generated_graph :: proc "contextless" (g:^Pcg_Generated,e:core.Entity) -> ^Generated_Graph {
    if g==nil {return nil}
    for &graph in g.graphs {if graph.entity==e {return &graph}}
    return nil
}

// The cell of a coordinate a graph built; nil when it is not built.
generated_cell :: proc "contextless" (graph:^Generated_Graph,coord:[2]i32) -> ^Generated_Cell {
    if graph==nil {return nil}
    at:=coord_lower(graph.cells[:],coord)
    if at<len(graph.cells) && graph.cells[at].coord==coord && graph.cells[at].built {return &graph.cells[at]}
    return nil
}

// What a cell of a graph places, in the frame of the graph (graph_frame), and
// its revision. Borrow the placement only until the next update or restore.
pcg_cell :: proc "contextless" (g:^Pcg_Generated,e:core.Entity,coord:[2]i32) -> (placed:[]Placed,revision:u32,ok:bool) {
    cell:=generated_cell(generated_graph(g,e),coord)
    if cell==nil {return}
    return cell.placed[:],cell.revision,true
}

// The zones that give masks in the world, in the order they apply, and the
// spans of the Splines of all the zones, by graph frame later.
Zone_Inputs :: struct {
    zones:[dynamic]Pcg_Zone_Placed,
    splines:[dynamic]Zone_Spline,
}
Zone_Spline :: struct {entity:u64,channel:u32,pose:mm.Transform,points:[]mm.Path_Point}

zone_inputs :: proc(zones:^core.Table(Pcg_Zone,$A),at:volume.Where,ids:^core.Table(core.Id,$B),problems:^core.Problems) -> (z:Zone_Inputs) {
    z.zones=make([dynamic]Pcg_Zone_Placed,context.temp_allocator)
    z.splines=make([dynamic]Zone_Spline,context.temp_allocator)
    if zones==nil {return}
    for row in 0..<core.count(zones) {
        e:=core.entity_at(zones,row)
        zone:=core.at(zones,row)
        if zone.exclude {continue}
        if v,pose,outline,ok:=volume.placed(at,e);ok {
            weight:=zone.weight>0?min(zone.weight,1):0
            append(&z.zones,Pcg_Zone_Placed{region={v,pose,outline},zone=zone.zone,channel=zone.channel,weight=weight,box=volume.bounds(v,pose,outline)})
        }
        if at.splines==nil || !core.has(at.splines,e) {continue}
        world,placed:=core.get(at.worlds,e)
        if !placed {continue}
        id:=core.id_of(ids,e)
        if id==0 {
            core.report(problems,e,"pcg.grammar","the Spline of this Pcg_Zone places no grammar: the entity has no Id, which names its modules; give it an Id, as the entities of a scene have")
            continue
        }
        points:=volume.spline_outline(at.splines,e)
        append(&z.splines,Zone_Spline{u64(id),zone.channel,world.transform,points})
    }
    slice.sort_by(z.zones[:],proc(a,b:Pcg_Zone_Placed) -> bool {
        if a.zone.priority!=b.zone.priority {return a.zone.priority<b.zone.priority}
        return volume.size(a.region.volume,a.region.pose,a.region.outline)>volume.size(b.region.volume,b.region.pose,b.region.outline)
    })
    return
}

Zone_Changes :: struct {zones,volumes,splines,sections,parents,worlds:core.Seen}

@(private)
zones_changed :: proc(
    seen:^Zone_Changes,zones:^core.Table(Pcg_Zone,.Read),at:volume.Where,
) -> bool {
    return core.touched(zones,&seen.zones) | core.touched(at.volumes,&seen.volumes) |
        core.touched(at.splines,&seen.splines) | core.touched(at.sections,&seen.sections) |
        core.touched(at.parents,&seen.parents) |
        volume.poses_changed(at.worlds,zones,at.sections,&seen.worlds)
}

// Leaves name rows in blend order. Only values and boxes persist, never
// borrowed spline points. A changed pose normally moves just one leaf.
Zone_Index :: struct {
    channels:[MASKS_MAX]struct {tree:spatial.Dynamic_Tree,proxies:[dynamic]i32},
    hashes:[dynamic]u64,
    rows:[dynamic]u32, // scratch for one cell
}

@(private)
zone_index :: proc(ix:^Zone_Index,z:^Zone_Inputs) -> (hash:u64,ok:bool) {
    n:=len(z.zones)
    if resize(&ix.hashes,n)!=nil || reserve(&ix.rows,n)!=nil {return}
    counts:[MASKS_MAX]int
    for &zone in z.zones {if zone.channel<MASKS_MAX {counts[zone.channel]+=1}}
    for &ch,i in ix.channels {
        count:=counts[i]
        for len(ch.proxies)>count {spatial.dynamic_tree_remove(&ch.tree,pop(&ch.proxies))}
        if len(ch.proxies)>=count {continue}
        if len(ch.tree.nodes)==0 {
            if !spatial.dynamic_tree_init(&ch.tree,{proxy_capacity=count}) {return}
        } else if !spatial.dynamic_tree_reserve(&ch.tree,count) {return}
        if reserve(&ch.proxies,count)!=nil {return}
    }
    counts={}
    h:=base.HASH_SEED
    for &zone,row in z.zones {
        if zone.channel>=MASKS_MAX {continue}
        ch:=&ix.channels[zone.channel]
        i:=counts[zone.channel]
        counts[zone.channel]+=1
        if i==len(ch.proxies) {
            proxy,inserted:=spatial.dynamic_tree_insert(&ch.tree,zone.box,u64(row))
            if !inserted {return}
            append(&ch.proxies,proxy)
        } else {
            proxy:=ch.proxies[i]
            if ch.tree.nodes[proxy].aabb!=zone.box {
                spatial.dynamic_tree_move(&ch.tree,proxy,zone.box)
            }
            spatial.dynamic_tree_set_user(&ch.tree,proxy,u64(row))
        }
        Fixed :: struct {v:volume.Volume,pose:mm.Transform,zone:volume.Zone,channel:u32,weight:f32}
        fixed:=Fixed{zone.region.volume,zone.region.pose,zone.zone,zone.channel,zone.weight}
        stamp:=base.hash64(([^]byte)(&fixed)[:size_of(fixed)])
        outline:=zone.region.outline
        bytes:=([^]byte)(raw_data(outline))[:len(outline)*size_of(mm.Path_Point)]
        ix.hashes[row]=base.hash64(bytes,stamp)
        h=base.hash_mix(h,ix.hashes[row])
    }
    for &sp in z.splines {
        Fixed :: struct {entity:u64,channel:u32,pose:mm.Transform}
        fixed:=Fixed{sp.entity,sp.channel,sp.pose}
        h=base.hash64(([^]byte)(&fixed)[:size_of(fixed)],h)
        h=base.hash64(([^]byte)(raw_data(sp.points))[:len(sp.points)*size_of(mm.Path_Point)],h)
    }
    return h,true
}

@(private)
Zone_Use :: struct {masks,grammar:u8,margin:f32}

@(private)
zone_use :: proc(s:^Pcg_Source) -> (use:Zone_Use) {
    for &c,i in s.compiled {
        l:=&s.layers[i]
        if l.tier==.Micro {continue}
        use.masks|=c.masks
        if c.has_grammar {use.grammar|=1<<u8(l.channel)}
        if l.kind==.Cascade && c.masks!=0 {
            // Children of a middle-cell scatter point can reach beyond its spacing margin.
            parent,_:=source_layer(s,l.parent_layer)
            a,b:=parent.radius*parent.scale[1],l.radius*l.scale[1]
            use.margin=max(use.margin,a+b+2*max(a,b,0.5))
        }
    }
    use.margin=max(use.margin,scatter_margin(s))
    return
}

// Recompute the ordered local key. A zone that left a cell is absent from
// its new key, one that arrived is absent from its old key.
@(private)
cell_zones :: proc(
    ix:^Zone_Index,use:Zone_Use,cin:^Pcg_Cell_Input,key:u64,
) -> (h:u64,ends:[MASKS_MAX]int) {
    h=key
    clear(&ix.rows)
    if cin.ground.absent {return}
    size:=cin.source.info.cell_size
    corner:=cell_corner(size,cin.coord)
    if use.grammar!=0 {
        for &span in cin.spans {
            if span.channel>=MASKS_MAX || use.grammar&(1<<u8(span.channel))==0 {continue}
            if span_reaches(span,corner,size) {h=base.hash64(([^]byte)(&span)[:size_of(span)],h)}
        }
    }
    if use.masks==0 {return}
    lo:=corner+[3]f32{-use.margin,cin.ground.low,-use.margin}
    hi:=corner+[3]f32{size+use.margin,cin.ground.high,size+use.margin}
    box:=mm.aabb_transform({lo,hi},cin.frame)
    // Include rounding of the bilinear heights and the frame transform at the boundary.
    for axis in 0..<3 {
        pad:=abs(cin.frame[axis,3])+1
        for k in 0..<3 {pad+=abs(cin.frame[axis,k])*max(abs(lo[k]),abs(hi[k]))}
        box.min[axis]-=pad*4e-6
        box.max[axis]+=pad*4e-6
    }
    for &ch,i in ix.channels {
        if use.masks&(1<<u8(i))!=0 {
            first:=len(ix.rows)
            query:=spatial.dynamic_tree_query(&ch.tree,box)
            for _,row in spatial.tree_query_next(&query) {append(&ix.rows,u32(row))}
            slice.sort(ix.rows[first:])
            for row in ix.rows[first:] {h=base.hash_mix(h,ix.hashes[row])}
        }
        ends[i]=len(ix.rows)
    }
    return
}

// The spans of the zone splines in the frame of a graph.
@(private)
frame_spans :: proc(z:^Zone_Inputs,frame_local:mm.Mat4) -> []Pcg_Span {
    spans:=make([dynamic]Pcg_Span,context.temp_allocator)
    for sp in z.splines {
        for i in 1..<len(sp.points) {
            a:=mm.mat4_point(frame_local,mm.transform_point(sp.pose,sp.points[i-1].position))
            b:=mm.mat4_point(frame_local,mm.transform_point(sp.pose,sp.points[i].position))
            append(&spans,Pcg_Span{entity=sp.entity,span=u32(i-1),channel=sp.channel,a=a,b=b})
        }
    }
    return spans[:]
}

// The points a cell of a source counts for in the budget.
@(private)
cell_cost :: proc "contextless" (s:^Pcg_Source,share:f32) -> int {
    cost:=0
    for u in s.units {cost+=unit_count_max(s,u,share)*(u.reach>0?9:1)}
    for l in s.layers {
        if l.kind!=.Cascade {continue}
        if parent,_:=source_layer(s,l.parent_layer);parent!=nil {
            cost+=int(f64(parent.density)*f64(s.info.cell_size)*f64(s.info.cell_size)*f64(share)*f64(l.density))+1
        }
    }
    return max(cost,CELL_COST_MIN)
}

@(private)
Build :: struct {
    graph,cell:int, // indices in Pcg_Generated
    input:Pcg_Cell_Input,
    ground:u32,     // the revision of its tile
    suppressed:u64, // the hash of what is taken out of it
    near:f32,
    result:^Result,
    cell_key,key:u64,
    ok:bool,
}

@(private)
build_before :: proc(a,b:Build) -> bool {
    if a.near!=b.near {return a.near<b.near}
    if a.graph!=b.graph {return a.graph<b.graph}
    return coord_before(a.input.coord,b.input.coord)
}

@(step="fixed",loops="game editor",stage="simulate",stale="World_Transform")
pcg_update :: proc(
    generated:^Pcg_Generated,selection:^Pcg_Selection,data:core.Ref(Pcg_Data),grounds:core.Ref(Pcg_Ground),suppressions:core.Ref(Pcg_Suppressions),
    graphs:^core.Table(Pcg_Graph,.Read),zones:^core.Table(Pcg_Zone,.Read),ids:^core.Table(core.Id,.Read),at:volume.Where,
    time:core.Time,frame:core.Frame_Time,job_system:^jobs.Job_System,allocator:runtime.Allocator,problems:^core.Problems,
) {
    g:=generated
    // A rollback comparison can park the world between begin and simulate.
    if g.epoch!=selection.epoch {
        pcg_bind(g,core.ref(selection),allocator)
        if g.epoch!=selection.epoch {
            core.report(problems,core.NONE,"pcg.memory","out of memory restoring generated cells")
            return
        }
    }
    changed:=false
    defer {
        if changed && !selection_keep(selection,g) {core.report(problems,core.NONE,"pcg.memory","out of memory keeping generated cells")}
    }
    if g.allocator.procedure==nil {g.allocator=allocator}
    context.allocator=g.allocator
    // The graphs that are gone go with their cells.
    for i:=len(g.graphs)-1;i>=0;i-=1 {
        if core.has(graphs,g.graphs[i].entity) {continue}
        changed=true
        graph_cells_free(&g.graphs[i])
        unordered_remove(&g.graphs,i)
    }
    inputs_made:=false
    z:Zone_Inputs
    // A table they are made of changed: they changed when what they hold did.
    if zones_changed(&g.seen,zones,at) | core.touched(ids,&g.ids) {
        z,inputs_made=zone_inputs(zones,at,ids,problems),true
        hash,ok:=zone_index(&g.index,&z)
        if !ok {
            g.seen,g.ids={},{}
            core.report(problems,core.NONE,"pcg.memory","out of memory indexing placement zones")
            return
        }
        g.zones_hash=hash
    }
    if data.ptr==nil || grounds.ptr==nil {return}
    builds:=make([dynamic]Build,context.temp_allocator)
    for row in 0..<core.count(graphs) {
        e:=core.entity_at(graphs,row)
        graph_value:=core.at(graphs,row)
        entry:=data_find(data.ptr,graph_value.source)
        owner:=ground_owner(grounds.ptr,e)
        world,placed:=core.get(at.worlds,e)
        if entry==nil || owner.row==nil || !placed {continue}
        s:=&entry.source
        if len(s.compiled)!=len(s.layers) {continue}
        frame_pose:=graph_frame(graph_value,world.transform)
        frame_local,inverted:=mm.transform_inverse_matrix(frame_pose)
        if !inverted {continue}
        _,_,domain,domain_hash:=graph_domain(at,e,frame_local)
        seed:=graph_seed(s.info.seed,graph_value.seed)
        key:=base.hash_mix(base.hash_mix(base.HASH_SEED,entry.epoch),u64(entry.loads)|u64(seed)<<32)
        key=base.hash64(([^]byte)(&entry.id)[:size_of(entry.id)],base.hash_mix(key,domain_hash))
        key=base.hash_mix(base.hash_mix(key,u64(entry.stamp.time)),u64(entry.stamp.size))
        key=base.hash64(([^]byte)(&frame_pose)[:size_of(frame_pose)],key)
        gone:=suppressed_owner(suppressions.ptr,e)
        gone_hash:=gone.row!=nil?gone.hash:0
        graph:=generated_graph(g,e)
        if graph==nil {
            if _,error:=append(&g.graphs,Generated_Graph{state={entity=e}});error!=nil {
                core.report(problems,e,"pcg.memory","out of memory for what this Pcg_Graph places; it is tried again: free memory")
                continue
            }
            graph=&g.graphs[len(g.graphs)-1]
            graph.pending=true
        }
        if !graph.pending && graph.key==key && graph.zones==g.zones_hash &&
            graph.ground==owner.revision && graph.wants==owner.cells_revision &&
            graph.suppressed==gone_hash {continue}
        changed=true
        // The cells it wants, each kept with what it placed.
        if graph.wants!=owner.cells_revision || len(graph.cells)!=len(ground_wanted(owner)) {
            kept:=0
            for cell in graph.cells {
                if _,wanted:=ground_wants(owner,cell.coord);wanted {graph.cells[kept]=cell;kept+=1}
            }
            base.truncate(&graph.cells,kept)
            for want in ground_wanted(owner) {
                at_cell:=coord_lower(graph.cells[:],want.coord)
                if at_cell<len(graph.cells) && graph.cells[at_cell].coord==want.coord {continue}
                if _,error:=inject_at(&graph.cells,at_cell,Generated_Cell{state={coord=want.coord}});error!=nil {break}
            }
        }
        graph.key,graph.ground,graph.wants,graph.suppressed=key,owner.revision,owner.cells_revision,gone_hash
        graph.pending=false
        if !inputs_made {z=zone_inputs(zones,at,ids,problems);inputs_made=true}
        graph.zones=g.zones_hash
        use:=zone_use(s)
        spans:[]Pcg_Span
        if use.grammar!=0 {spans=frame_spans(&z,frame_local)}
        share:=generated_share(s)
        frame_world:=mm.transform_matrix(frame_pose)
        index:=int(uintptr(graph)-uintptr(raw_data(g.graphs)))/size_of(Generated_Graph)
        for &cell,k in graph.cells {
            tile,revision:=ground_cell(owner,cell.coord)
            ids_gone,hash:=suppressed_cell(gone,cell.coord)
            paint:=source_cell(s,cell.coord)
            input:=Pcg_Cell_Input{
                source=s,seed=seed,coord=cell.coord,ground=tile,paint=paint,frame=frame_world,
                domain=domain,zones=z.zones[:],spans=spans,suppressed=ids_gone,share=share,
            }
            local_key,ends:=cell_zones(&g.index,use,&input,key)
            if cell.built && cell.key==local_key && cell.ground==revision &&
                cell.suppressed==hash {continue}
            has_points:=paint!=nil && len(paint.points)>0
            if tile.absent && !has_points {
                // No ground known yet and no authored points: it waits for its tile, and places nothing.
                if cell.built && (len(cell.placed)>0 || cell.occupied_hash!=0) {cell.revision+=1;graph.revision+=1}
                cell_bind(&cell,0,nil)
                cell.built,cell.key,cell.ground,cell.suppressed=true,local_key,revision,hash
                continue
            }
            if len(g.index.rows)>0 {
                rows,err:=make([]u32,len(g.index.rows),context.temp_allocator)
                groups,alloc:=new([MASKS_MAX][]u32,context.temp_allocator)
                if err!=nil || alloc!=nil {
                    core.report(problems,e,"pcg.memory","out of memory keeping cell zones")
                    graph.pending=true
                    continue
                }
                copy(rows,g.index.rows[:])
                start:=0
                for end,i in ends {groups[i]=rows[start:end];start=end}
                input.zone_rows=groups
            } else {input.zones=nil}
            near,_:=ground_wants(owner,cell.coord)
            build:=Build{graph=index,cell=k,cell_key=local_key,input=input,
                ground=revision,suppressed=hash,near=near}
            if _,err:=append(&builds,build);err!=nil {
                core.report(problems,e,"pcg.memory","out of memory queuing cells")
                graph.pending=true
                break
            }
        }
        if share<1 {
            core.report(problems,e,"pcg.cell_points","the densities of the layers of the source of this Pcg_Graph give a cell more than CELL_GENERATED_MAX (%d) points, so each layer places %d%% of its own; lower the densities of its layers",CELL_GENERATED_MAX,int(share*100))
        }
    }
    if len(builds)==0 {return}
    // The nearest first, within the points of this tick; one goes while some are left.
    slice.sort_by(builds[:],build_before)
    left:=GENERATE_POINTS
    taken:=0
    for &b in builds {
        if left<=0 {break}
        cost:=cell_cost(b.input.source,b.input.share)
        left-=cost
        taken+=1
    }
    for b in builds[taken:] {g.graphs[b.graph].pending=true}
    if taken==0 {return}
    builds_now:=builds[:taken]
    workers:=job_system!=nil?max(jobs.worker_count(job_system),1):1
    for len(g.workers)<workers {
        w:Pcg_Scratch
        if !scratch_init(&w,runtime.heap_allocator()) {
            core.report(problems,core.NONE,"pcg.memory","out of memory for the work of placing cells; they wait: free memory")
            for b in builds_now {g.graphs[b.graph].pending=true}
            return
        }
        append(&g.workers,w)
    }
    for &b in builds_now {
        b.key=build_key(b.cell_key,&b)
        b.result=g.cache[b.key]
        if b.result!=nil {b.ok=true;continue}
        allocation:runtime.Allocator_Error
        b.result,allocation=new(Result,g.allocator)
        if allocation==nil {b.result^={holders=1,allocator=g.allocator}}
    }
    Building :: struct {g:^Pcg_Generated,builds:[]Build}
    build :: proc(x:^Building,first,last:int,worker:int) {
        scratch:=&x.g.workers[worker]
        context.allocator=runtime.heap_allocator()
        for &b in x.builds[first:last] {
            if b.ok || b.result==nil {continue}
            cell:=b.result
            b.ok=cell_generate(&b.input,scratch,&cell.placed)
            cell.occupied=scratch.occupied
            cell.occupied_hash=scratch.occupied_hash
        }
    }
    building:=Building{g,builds_now}
    if job_system!=nil && workers>1 && len(builds_now)>1 {
        jobs.parallel_for(job_system,jobs.OWNER,len(builds_now),1,build,&building)
    } else {build(&building,0,len(builds_now),jobs.OWNER)}
    for &b in builds_now {
        graph:=&g.graphs[b.graph]
        cell:=&graph.cells[b.cell]
        if b.ok {
            if held:=g.cache[b.key];held==nil {
                _,err:=map_insert(&g.cache,b.key,b.result)
                if err==nil {g.stats.builds+=1} else {b.ok=false}
            } else if held!=b.result {release(b.result)}
        }
        if !b.ok {
            release(b.result)
            graph.pending=true
            core.report(problems,graph.entity,"pcg.memory","out of memory placing cell %v of this Pcg_Graph; it is tried again: free memory, or lower the densities of its layers",cell.coord)
            continue
        }
        cell_bind(cell,b.key,g.cache[b.key])
        cell.built=true
        cell.key,cell.ground,cell.suppressed=b.cell_key,b.ground,b.suppressed
        cell.revision+=1
        graph.revision+=1
        g.stats.placed+=u64(len(cell.placed))
    }
}
