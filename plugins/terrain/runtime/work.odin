package terrain

import "base:intrinsics"
import "base:runtime"
import "core:slice"
import "core:time"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"
import phys "plugins:physics/runtime"

// Builds of chunks and readings of pages run in std/jobs. A job reads the
// live source: whatever changes or frees it (an edit, a reading of its file,
// a copy of the World over it) waits for the jobs that read it. Each keeps
// the epoch of the data, the source, the chunk or page and the change it
// read; a result whose chunk changed meanwhile is let go. A piece that shows
// is taken once its job ended, nearest first within PUBLISH_VERTICES and
// PUBLISH_TIME a call, and no call waits for it but for a piece where
// nothing shows (urgent): what showed there shows meanwhile. What collides
// is apart (Ground, Solid): the fixed call that chose it takes it, waiting
// for its job where the simulation needs it in that tick, so that when it
// collides does not depend on the threads nor on what shows.

Work_Kind :: enum u8 {
    None,
    Build,
    Page,
    Ground, // the samples a chunk of a Heightfield collides with (chunk_ground_build)
    Solid,  // the triangles a node of a Volume collides with, and their tree (volume_ground_build)
}

Work_Slot :: struct {
    counter:jobs.Counter,
    kind:Work_Kind,
    urgent:bool,      // taken in the call that made it
    patient:bool,     // Build: a piece shown in its levels (piece_levels) that no call waits for: they are a job of their own after the one that reads the source
    reads:bool,       // its job reads the source: what writes the source waits for it
    background:bool,  // its job runs as a background job (work_slot counts those of builds)
    ground:bool,      // kept for what the terrains collide with (Ground, Solid): a build or a page never takes it
    due:u32,          // Ground, Solid: the call that takes it, waiting for it (Terrain_Resident.pass); until then it reads ahead
    asked:u32,        // Ground, Solid: the last call that asked for it: one no call asks for is let go once it ended
    system:^jobs.Job_System, // that runs its job; nil: it ran where it was made
    phase:core.Phase, // of the call that made it
    epoch:u32,        // of the data then
    source:^Source,
    id:base.Asset_Id,
    owner:core.Entity, // Build: the terrain whose piece it is
    index:int,        // of the chunk or node, or the id of the page in its grid
    version:u32,      // Build: the change of the chunk or node it read; Ground, Solid: the edits of its node (data_edits)
    key:Chunk_Key,
    limits:host.Assets_Limits, // Build: of the assets its mesh goes to
    ok:bool,
    mesh:Chunk_Mesh,  // Build, Ground, Solid
    tree:phys.Collider_Tree, // Solid: the tree of its triangles at scale, until the physics takes it (phys.collider_tree_give)
    scale:[3]f32,     // Solid: of its terrain in the world when it was asked
    border:Piece_Border, // Build of a node: its border as it was asked for
    join:Chunk_Join,     // Build: what it reads of the joins of its terrain, its cuts in cuts
    cuts:[dynamic]Join_Cut,
    grid:Grid_Kind,   // Page
    block:Page_Block, // Page: the block it reads, its own borrowed
    file:string,      // Page: borrowed from the source
    read:Page_Reader, // Page: room for a block
    page:[]u8,        // Page: the values it decodes, until they go to the grid (shared_make)
    band:f32,         // Page of a Volume: how far its distances may reach
    allocator:runtime.Allocator,      // of the slot
    timing:Work_Timing,
}

// When a job was asked for, began and ended, for what it cost (Terrain_Job_Stats).
Work_Timing :: struct {asked,began,ended:time.Tick}

@(private)
work_timing_begin :: #force_inline proc "contextless" (timing:^Work_Timing) {timing.began=time.tick_now()}
@(private)
work_timing_end :: #force_inline proc "contextless" (timing:^Work_Timing) {timing.ended=time.tick_now()}

// Counts a job that ended, as a call takes it.
@(private)
work_timing_count :: proc "contextless" (stats:^Terrain_Job_Stats,timing:Work_Timing) {
    ran:=u64(max(time.tick_diff(timing.began,timing.ended),0))
    stats.count+=1
    stats.queued_ns+=u64(max(time.tick_diff(timing.asked,timing.began),0))
    stats.ran_ns+=ran
    stats.held_ns+=u64(max(time.tick_since(timing.ended),0))
    stats.longest_ns=max(stats.longest_ns,ran)
}

// A zone of a job of the terrain on the ring of the worker that runs it, in
// the profile its job system records its jobs in; base.profile_end ends it.
@(private)
work_zone :: #force_inline proc "contextless" (js:^jobs.Job_System,worker:int,name:string) -> base.Profile_Scope {
    if js==nil {return {}}
    return base.profile_begin(intrinsics.atomic_load_explicit(&js.profile,.Acquire),worker,name)
}

// Waits for the jobs of a counter, and counts it for the call of
// terrain_update that runs: how long the main thread stood there.
@(private)
work_await :: proc(data:^Terrain_Data,js:^jobs.Job_System,counter:^jobs.Counter) {
    if !jobs.pending(counter) {return}
    if data.phase==nil {jobs.wait(js,jobs.OWNER,counter);return}
    start:=time.tick_now()
    jobs.wait(js,jobs.OWNER,counter)
    data.phase.waited+=1
    data.phase.wait_ns+=u64(time.tick_since(start))
}

// Of every slot, at most this share runs jobs that can wait: the rest stays
// for chunks that cannot.
@(private) WORK_SLOTS_MIN :: 16
@(private) WORK_SLOTS_MAX :: 32
// The builds of the terrain that run as background jobs take at most one
// worker in this many, at least one: a build is long and cannot stop, and
// the jobs of a frame keep the other workers. The reading of a page is short.
WORK_BACKGROUND_SHARE :: 4

// The slots of the data, made the first time a world of it runs its jobs, and
// the job system its jobs run on: none for a single thread, where each runs
// when it is made.
@(private)
work_ready :: proc(data:^Terrain_Data,job_system:^jobs.Job_System,allocator:runtime.Allocator) -> bool {
    workers:=jobs.worker_count(job_system)
    data.jobs=workers>1?job_system:nil
    if len(data.work)>0 {return true}
    count:=clamp(2*workers,WORK_SLOTS_MIN,WORK_SLOTS_MAX)+GROUND_SLOTS
    block,error:=make([]Work_Slot,count,allocator)
    if error!=nil {return false}
    slots,no_slots:=make([]^Work_Slot,count,allocator)
    if no_slots!=nil {delete(block,allocator);return false}
    for &slot,at in block {
        chunk_mesh_init(&slot.mesh,allocator);slot.allocator=allocator
        for i in 0..<4 {slot.border.sides[i]=make([dynamic]u8,allocator);slot.border.corners[i]=make([dynamic]u8,allocator)}
        slot.ground=at>=count-GROUND_SLOTS
        slots[at]=&slot
    }
    data.work=slots
    return true
}

@(private)
work_free :: proc(data:^Terrain_Data) {
    for slot in data.work {
        chunk_mesh_destroy(&slot.mesh)
        phys.collider_tree_free(&slot.tree)
        piece_border_destroy(&slot.border)
        delete(slot.cuts)
        page_reader_destroy(&slot.read,slot.allocator)
        shared_free(slot.page)
    }
    if len(data.work)>0 {
        allocator:=data.work[0].allocator
        free(data.work[0],allocator) // the block of every slot
        delete(data.work,allocator)
    }
    data.work=nil
}

// Waits for the jobs that read source, or every one for nil.
@(private)
work_wait :: proc(data:^Terrain_Data,source:^Source) {
    for slot in data.work {
        if slot.kind==.None || source!=nil && (!slot.reads || slot.source!=source && slot.join.ground!=source && !edges_read(&slot.join,source)) {continue}
        work_await(data,data.jobs,&slot.counter)
    }
}

// Whether a slot holds a job or a result over source, nil for any. reading:
// only what still reads it.
@(private)
work_busy :: proc(data:^Terrain_Data,source:^Source,reading:=false) -> bool {
    for slot in data.work {
        if slot.kind==.None || !(source==nil || slot.source==source || slot.join.ground==source || edges_read(&slot.join,source)) {continue}
        // The ground a job read waits in its slot for the call that takes it, and reads nothing by then.
        if reading && (slot.kind==.Ground || slot.kind==.Solid) && !jobs.pending(&slot.counter) {continue}
        return true
    }
    return false
}

// Whether a job that can wait finds a slot (work_slot): it leaves half of
// them free. Without one it neither reads nor builds in this call.
@(private)
work_room :: proc "contextless" (data:^Terrain_Data) -> bool {
    used,all:=0,0
    for slot in data.work {
        if slot.ground {continue}
        all+=1
        if slot.kind!=.None && !slot.urgent {used+=1}
    }
    return 2*used<all
}

// A free slot; urgent may take any, the others leave half of them free. One
// for a build in the background, while fewer of them than the share of the
// workers WORK_BACKGROUND_SHARE gives run or wait to run.
@(private)
work_slot :: proc(data:^Terrain_Data,urgent,background:bool) -> ^Work_Slot {
    used,running,all:=0,0,0
    for slot in data.work {
        if slot.ground {continue}
        all+=1
        if slot.kind!=.None && !slot.urgent {used+=1}
        // A read that finished since work_due still needs its job for the levels.
        if slot.kind==.Build && slot.background {
            if jobs.pending(&slot.counter) || slot.patient && slot.reads && slot.ok {running+=1}
        }
    }
    if !urgent && 2*used>=all {return nil}
    if background && data.jobs!=nil && running>=max(jobs.worker_count(data.jobs)/WORK_BACKGROUND_SHARE,1) {return nil}
    for slot in data.work {if slot.kind==.None && !slot.ground {return slot}}
    return nil
}

// A free slot for a page read ahead of what a call takes soon (the ground of
// a chunk): any but the last quarter, which stays for what a call builds
// itself, a root where nothing shows.
@(private)
work_slot_ahead :: proc "contextless" (data:^Terrain_Data) -> ^Work_Slot {
    free,all:=0,0
    found:^Work_Slot
    for slot in data.work {
        if slot.ground {continue}
        all+=1
        if slot.kind!=.None {continue}
        free+=1
        if found==nil {found=slot}
    }
    return 4*free>all?found:nil
}

// Slots kept for what the terrains collide with: a fixed call reads the
// ground of this many chunks at a time, takes them and goes on, whatever
// the builds and pages that hold the others.
GROUND_SLOTS :: 8

// A free slot of those, or none.
@(private)
ground_slot :: proc "contextless" (data:^Terrain_Data) -> ^Work_Slot {
    for slot in data.work {if slot.ground && slot.kind==.None {return slot}}
    return nil
}

@(private)
work_start :: proc(data:^Terrain_Data,slot:^Work_Slot) {
    slot.background=false
    slot.system=data.jobs
    slot.timing.asked=time.tick_now()
    if data.jobs==nil {work_run(slot,jobs.OWNER);return}
    // What a call waits for is a job of the frame; the rest is taken once it ended.
    frame:=slot.urgent || slot.kind==.Ground
    slot.background=!frame
    jobs.run(data.jobs,jobs.OWNER,.Frame if frame else .Background,work_run,slot,&slot.counter)
}

// The build of a chunk or a node, from its source as it is now; a node of a
// Heightfield takes a copy of its border.
@(private)
work_build :: proc(data:^Terrain_Data,slot:^Work_Slot,entry:^Data_Source,owner:core.Entity,index:int,key:Chunk_Key,urgent:bool,phase:core.Phase,limits:host.Assets_Limits,border:^Piece_Border=nil,join:^Terrain_Join=nil,edges:[4]Edge_Read={}) -> bool {
    // Before the slot is taken: without room for the border it stays free.
    if border!=nil {for i in 0..<4 {
        if resize(&slot.border.sides[i],len(border.sides[i]))!=nil || resize(&slot.border.corners[i],len(border.corners[i]))!=nil {return false}
        copy(slot.border.sides[i][:],border.sides[i][:])
        copy(slot.border.corners[i][:],border.corners[i][:])
    }}
    slot.owner=owner
    slot.kind,slot.urgent,slot.phase,slot.epoch,slot.limits=.Build,urgent,phase,data.epoch,limits
    slot.source,slot.id,slot.index,slot.version,slot.key,slot.ok=&entry.source,entry.id,index,data_version(entry,index),key,false
    slot.reads=true
    // What a call waits for shows without its levels, and is built again with them (Resident_Chunk.bare).
    slot.patient=!key.preview && piece_levels(&entry.source,&entry.quad,index) && !urgent
    work_join(data,slot,join,key.join,edges)
    work_start(data,slot)
    return true
}

// What the job of a slot reads of the joins of its terrain: none without a key of them.
@(private)
work_join :: proc(data:^Terrain_Data,slot:^Work_Slot,join:^Terrain_Join,key:u64,edges:[4]Edge_Read) {
    slot.join={}
    clear(&slot.cuts)
    if join!=nil && key!=0 {
        if join.ground!={} {
            if ground:=data_find(data,join.ground);ground!=nil && ground.source.kind==.Heightfield {slot.join={ground=&ground.source,offset=join.offset,lift=join.lift}}
        } else {append(&slot.cuts,..join.cuts[:])}
    }
    slot.join.cuts=slot.cuts[:]
    slot.join.edges=edges
}

// The reading of what chunk index of a Heightfield collides with
// (chunk_ground_build), in a slot kept for it: grounds_update takes it in
// the call that needs it.
@(private)
work_ground :: proc(data:^Terrain_Data,slot:^Work_Slot,entry:^Data_Source,owner:core.Entity,index:int,key:u64,phase:core.Phase,join:^Terrain_Join,edges:[4]Edge_Read) {
    slot.owner=owner
    slot.kind,slot.urgent,slot.patient,slot.reads,slot.phase,slot.epoch=.Ground,false,false,true,phase,data.epoch
    slot.source,slot.id,slot.index,slot.version,slot.key,slot.ok=&entry.source,entry.id,index,data_edits(entry,index),Chunk_Key{join=key},false
    slot.due,slot.asked=0,0
    work_join(data,slot,join,key,edges)
    work_start(data,slot)
}

// The build of what node index of a Volume collides with
// (volume_ground_build) and of its tree at scale, in a slot kept for the
// ground: volumes_update takes it. now: the call that asks waits for it, a
// job of the frame; else it reads ahead in the background.
@(private)
work_solid :: proc(data:^Terrain_Data,slot:^Work_Slot,entry:^Data_Source,owner:core.Entity,index:int,key:u64,now:bool,scale:[3]f32,phase:core.Phase,join:^Terrain_Join) {
    slot.owner=owner
    slot.kind,slot.urgent,slot.patient,slot.reads,slot.phase,slot.epoch=.Solid,now,false,true,phase,data.epoch
    slot.source,slot.id,slot.index,slot.version,slot.key,slot.ok=&entry.source,entry.id,index,data_edits(entry,index),Chunk_Key{join=key},false
    slot.due,slot.asked,slot.scale=0,0,scale
    work_join(data,slot,join,key,{})
    slot.join.coarse=index>=entry.quad.first[1]
    work_start(data,slot)
}

// The reading of page index of a grid of a source from its block. False
// without memory for its values.
@(private)
work_page :: proc(data:^Terrain_Data,slot:^Work_Slot,entry:^Data_Source,grid:Grid_Kind,index:int,phase:core.Phase) -> bool {
    s:=&entry.source
    if slot.read.block==nil && !page_reader_init(&slot.read,slot.allocator) {return false}
    block:Page_Block
    size,count:=4,0
    switch grid {
    case .Field:   block=grid_block(&s.field,index);_,count=grid_page_extent(&s.field,index)
    case .Weights: block=grid_block(&s.weights,index);_,count=grid_page_extent(&s.weights,index)
    case .Holes:   block,size=grid_block(&s.holes,index),1;_,count=grid_page_extent(&s.holes,index)
    case .Paint:   block,size=grid_block(&s.paint,index),size_of(Paint);_,count=grid_page_extent(&s.paint,index)
    }
    made:bool
    if slot.page,made=shared_make(u8,count*size,s.allocator);!made {return false}
    slot.band=field_limit(s.info)
    slot.kind,slot.urgent,slot.patient,slot.reads,slot.phase,slot.epoch=.Page,false,false,true,phase,data.epoch
    slot.source,slot.id,slot.index,slot.grid,slot.block,slot.file,slot.ok=s,entry.id,index,grid,block,s.file,false
    work_start(data,slot)
    return true
}

// Whether a job reads page index of a grid of source.
@(private)
work_reading :: proc(data:^Terrain_Data,source:^Source,grid:Grid_Kind,index:int) -> bool {
    for slot in data.work {if slot.kind==.Page && slot.source==source && slot.grid==grid && slot.index==index {return true}}
    return false
}

@(private)
work_run :: proc(slot:^Work_Slot,worker:int) {
    work_timing_begin(&slot.timing)
    defer work_timing_end(&slot.timing)
    switch slot.kind {
    case .None:
    case .Build:
        if !slot.reads {
            zone:=work_zone(slot.system,worker,"terrain levels")
            chunk_render_prepare(&slot.mesh,slot.limits,true)
            base.profile_end(zone)
            return
        }
        s:=slot.source
        q:=quad_of(s)
        zone:=work_zone(slot.system,worker,slot.index<q.first[1]?"terrain chunk build":"terrain node build")
        if slot.index<q.first[1] {
            slot.ok=chunk_build(s,chunk_coord(s,slot.index),&slot.mesh,slot.key.lod,slot.join)
        } else {
            slot.ok=node_build(s,&q,slot.index,slot.key.lod,&slot.border,&slot.mesh,slot.join,slot.key.tiles,slot.key.preview)
        }
        base.profile_end(zone)
        if slot.ok && !slot.patient {
            zone=work_zone(slot.system,worker,"terrain render geometry")
            chunk_render_prepare(&slot.mesh,slot.limits)
            base.profile_end(zone)
        }
    case .Ground:
        zone:=work_zone(slot.system,worker,"terrain ground build")
        slot.ok=chunk_ground_build(slot.source,chunk_coord(slot.source,slot.index),&slot.mesh,slot.join)
        base.profile_end(zone)
    case .Solid:
        zone:=work_zone(slot.system,worker,"terrain volume ground build")
        q:=quad_of(slot.source)
        slot.ok=volume_ground_build(slot.source,&q,slot.index,&slot.mesh,slot.join)
        base.profile_end(zone)
        m:=&slot.mesh.geometry
        if slot.ok && len(m.indices)>0 {
            zone=work_zone(slot.system,worker,"terrain volume ground tree")
            slot.ok=phys.collider_tree_build(&slot.tree,m.positions[:],m.indices[:],slot.mesh.disabled_edges[:],slot.scale)
            base.profile_end(zone)
        }
    case .Page:
        zone:=work_zone(slot.system,worker,"terrain page")
        defer base.profile_end(zone)
        slot.ok=page_load(slot.block,slot.file,&slot.read,slot.page)
        if !slot.ok {break}
        switch slot.grid {
        case .Field:   slot.ok=values_within(slice.reinterpret([]f32,slot.page),slot.band)
        case .Weights: slot.ok=page_valid(slice.reinterpret([]Weights,slot.page),weights_full)
        case .Holes:   slot.ok=page_valid(slot.page,hole_valid)
        case .Paint:   slot.ok=page_valid(slice.reinterpret([]Paint,slot.page),paint_valid)
        }
    }
}

// Whether a piece shows in the levels of its clusters: a piece of a
// Heightfield. One of a Volume, a chunk or a node extracted at its level
// (node_build), shows as it is built.
@(private)
piece_levels :: #force_inline proc "contextless" (s:^Source,q:^Quad,index:int) -> bool {return s.kind==.Heightfield}

// Lets go of what a slot holds; it is free again.
@(private)
work_release :: proc(slot:^Work_Slot) {
    phys.collider_tree_free(&slot.tree)
    shared_free(slot.page)
    slot.page=nil
    slot.kind,slot.source,slot.file=.None,nil,""
    slot.join={}
}

// A piece stays with the phase that requested it. Its levels read only the
// finished geometry, so either phase can start that work without waiting.
@(private)
work_due :: proc(data:^Terrain_Data,slot:^Work_Slot,phase:core.Phase) -> bool {
    if slot.kind==.None || slot.kind==.Ground || slot.kind==.Solid {return false}
    due:=slot.phase==phase || slot.urgent
    if !due && (data.jobs==nil || !slot.patient || !slot.reads) {return false}
    // A piece shown in its levels is taken once it ended, and its levels are
    // a job of their own that reads no source: an edit does not wait for them.
    for {
        if jobs.pending(&slot.counter) {
            if !slot.urgent {return false}
            work_await(data,data.jobs,&slot.counter)
        }
        if !slot.patient || !slot.reads || !slot.ok {return due}
        // One whose piece changed meanwhile is let go without its levels.
        if entry:=data_find(data,slot.id);slot.epoch!=data.epoch || entry==nil || &entry.source!=slot.source || data_version(entry,slot.index)!=slot.version {return due}
        if data.counts!=nil {work_timing_count(&data.counts.builds,slot.timing)}
        slot.reads=false
        work_start(data,slot)
    }
}
