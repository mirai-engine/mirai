package terrain

import "base:intrinsics"
import "base:runtime"
import "core:math/linalg"
import "core:slice"
import "core:time"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"
import phys "plugins:physics/runtime"
import "mirai:std/serial"

// Builds of chunks and readings of pages run in std/jobs. A job reads the
// live source through views of its own (Work_Slot.views), which hold where
// its grids are, not its place in the table of the sources: the table grows
// and moves under it. Whatever changes or frees a source (an edit, a reading
// of its file, a copy of the World over it) waits for the jobs that read
// that one: those of a Volume read copies of their own (work_views_own), but
// for a collider that a call waits for. Each keeps
// the epoch of the data, the id of the source, the chunk or page and the change it
// read; a result whose chunk changed meanwhile is let go. A piece that shows
// is taken once its job ended, nearest first within PUBLISH_VERTICES and
// PUBLISH_TIME a call: what showed there shows meanwhile. One where nothing
// shows (urgent) is taken first; only a call that shows a first view or a
// jump waits for it (Terrain_Resident.wait), and only then is it a job of the
// frame: a wait of the main thread for other jobs would run one, and a build
// is long. What collides
// is apart (Ground): the fixed call that chose it takes it, waiting
// for its job where the simulation needs it in that tick, so that when it
// collides does not depend on the threads nor on what shows.

Work_Kind :: enum u8 {
    None,
    Build,
    Page,
    Ground, // the samples a chunk of a Heightfield collides with (chunk_ground_build), or a tile of a Volume (volume_ground_build)
}

Work_Slot :: struct {
    counter:jobs.Counter,
    kind:Work_Kind,
    urgent:bool,      // it covers where nothing shows: a call that waits (Terrain_Resident.wait) ends with it
    covers:bool,      // of a piece where nothing shows, or its pages: it takes any free slot, and counts against none of those that can wait (work_slot)
    patient:bool,     // Build: a piece shown in its levels (piece_levels) that no call waits for: they are a job of their own after the one that reads the source
    reads:bool,       // its job reads the source: what writes the source waits for it
    background:bool,  // its job runs as a background job (work_slot counts those of builds)
    ground:bool,      // kept for what the terrains collide with (Ground): a build or a page never takes it
    due:u32,          // Ground: the call that takes it, waiting for it (Terrain_Resident.pass); until then it reads ahead
    asked:u32,        // Ground: the last call that asked for it: one no call asks for is let go once it ended
    system:^jobs.Job_System, // that runs its job; nil: it ran where it was made
    phase:core.Phase, // of the call that made it
    epoch:u32,        // of the data then
    id:base.Asset_Id,  // of its source
    views:[WORK_VIEWS]Source, // what its job reads: its source, then the ground its Volume joins or the sources across its sides. They share the grids of the live ones
    reading:[WORK_VIEWS]base.Asset_Id, // the live source of each; none: no view
    private:bool,      // of a Volume: views are copies that read their own pages (work_views_own), and nothing waits for its job but what writes a ground the piece it builds joins
    regions:[WORK_VIEWS][2][3]int, // private: the samples its job reads of each view that is a copy, those reading does not name
    grids:Grid_Kinds,  // private: those its job reads of them
    memo:^Page_Memo,   // of its data: what its job has decoded pages from
    samples:int,       // Build of a Volume: what its job reads, of Terrain_Settings.samples (terrain_schedule)
    owner:core.Entity, // Build: the terrain whose piece it is
    index:int,        // of the chunk or node, or the id of the page in its grid
    version:u32,      // Build: the change of the chunk or node it read; Ground: the edits of its node (data_edits)
    key:Chunk_Key,
    limits:host.Assets_Limits, // Build: of the assets its mesh goes to
    ok:bool,
    mesh:Chunk_Mesh,  // Build, Ground
    room:int,         // the bytes its mesh and its scratch held when it was let go, of Terrain_Data.room
    scratch:runtime.Arena, // Build: what the making of its render geometry asks for and lets go (work_render)
    volume:phys.Collider_Volume, // Ground of a Volume: its distances, until the physics takes them (phys.collider_volume_give)
    border:Piece_Border, // Build of a node: its border as it was asked for
    join:Chunk_Join,     // Build: what it reads of the joins of its terrain, its cuts in cuts
    cuts:[dynamic]Join_Cut,
    edges:[PIECE_EDGES_MAX]Edge_Read, // those of join
    grid:Grid_Kind,   // Page
    block:Page_Block, // Page: the block it reads, its own borrowed
    file:string,      // Page: borrowed from the source
    read:serial.Page_Reader, // Page: room for a block
    page:[]u8,        // Page: the values it decodes, until they go to the grid (shared_make)
    band:f32,         // Page of a Volume: how far its distances may reach
    allocator:runtime.Allocator,      // of the slot
    timing:Work_Timing,
}

WORK_VIEWS :: 1+PIECE_READS_MAX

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
    if js==nil || !jobs.pending(counter) {return}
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
// Those that cover where nothing shows (Work_Slot.covers) come first and take
// up to one worker in this many, at least WORK_COVERS_MIN builds, counted until
// they are taken: a call never starts more, and the frame keeps the others.
WORK_COVERS_SHARE :: 2
WORK_COVERS_MIN :: 2
// The bytes the buffers of the slots may hold together between builds: within
// it a slot builds in the room its last build had, past it that room goes.
WORK_ROOM :: 64<<20
// The bytes the scratch of a slot grows by, at least.
@(private) WORK_SCRATCH_BLOCK :: 1<<18

// The slots of the data, made the first time a world of it runs its jobs, and
// the job system its jobs run on: none for a single thread, where each runs
// when it is made.
@(private)
work_pending :: proc "contextless" (slot:^Work_Slot) -> bool {return slot.system!=nil && jobs.pending(&slot.counter)}

@(private)
work_ready :: proc(data:^Terrain_Data,job_system:^jobs.Job_System,allocator:runtime.Allocator) -> bool {
    workers:=job_system!=nil?jobs.worker_count(job_system):1
    data.jobs=workers>1?job_system:nil
    // Without memory for it every page is decoded where it is read.
    if data.memo==nil {data.memo=page_memo_make()}
    if len(data.work)>0 {return true}
    count:=clamp(2*workers,WORK_SLOTS_MIN,WORK_SLOTS_MAX)+GROUND_SLOTS
    block,error:=make([]Work_Slot,count,allocator)
    if error!=nil {return false}
    slots,no_slots:=make([]^Work_Slot,count,allocator)
    if no_slots!=nil {delete(block,allocator);return false}
    for &slot,at in block {
        chunk_mesh_init(&slot.mesh,workers>1?runtime.heap_allocator():allocator);slot.allocator=allocator
        slot.scratch={backing_allocator=slot.mesh.uv1s.allocator,minimum_block_size=WORK_SCRATCH_BLOCK}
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
        work_views_free(slot)
        runtime.arena_destroy(&slot.scratch)
        chunk_mesh_destroy(&slot.mesh)
        phys.collider_volume_free(&slot.volume)
        piece_border_destroy(&slot.border)
        delete(slot.cuts)
        serial.page_reader_destroy(&slot.read,slot.allocator)
        shared_free(slot.page)
    }
    if len(data.work)>0 {
        allocator:=data.work[0].allocator
        free(data.work[0],allocator) // the block of every slot
        delete(data.work,allocator)
    }
    page_memo_let_go(data.memo)
    data.work,data.room,data.memo=nil,0,nil
}

// Whether the job of a slot reads the live source id.
@(private)
work_reads :: proc "contextless" (slot:^Work_Slot,id:base.Asset_Id) -> bool {
    if slot.kind==.None {return false}
    for read in slot.reading {if read==id {return true}}
    return false
}

// Waits for the jobs that read the source id, or every one for none.
@(private)
work_wait :: proc(data:^Terrain_Data,id:=base.Asset_Id{}) {
    for slot in data.work {
        if slot.kind==.None || id!={} && !(slot.reads && work_reads(slot,id)) {continue}
        work_await(data,data.jobs,&slot.counter)
    }
}

// Waits for the jobs of a source that goes, whatever they do, and lets go
// of what they made of it.
@(private)
work_drop :: proc(data:^Terrain_Data,id:base.Asset_Id) {
    work_wait(data,id)
    for slot in data.work {
        if slot.kind==.None || slot.id!=id {continue}
        work_await(data,data.jobs,&slot.counter)
        work_release(data,slot)
    }
}

// Whether a slot holds a job or a result.
@(private)
work_busy :: proc "contextless" (data:^Terrain_Data) -> bool {
    for slot in data.work {if slot.kind!=.None {return true}}
    return false
}

// Whether a job of what shows, whose blocks come back once it is taken, holds a slot.
@(private)
work_drawing :: proc "contextless" (data:^Terrain_Data) -> bool {
    for slot in data.work {if slot.kind!=.None && !slot.ground {return true}}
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
        if slot.kind!=.None && !slot.covers {used+=1}
    }
    return 2*used<all
}

// A free slot; what covers may take any, the others leave half of them free. One
// for a build in the background, while fewer of its kind run than the share of
// the workers they have (WORK_BACKGROUND_SHARE, WORK_COVERS_SHARE). A build
// takes the slot with the most room, a page the one with the least.
@(private)
work_slot :: proc(data:^Terrain_Data,covers,background:bool,build:=false) -> (found:^Work_Slot) {
    used,running,covering,all:=0,0,0,0
    for slot in data.work {
        if slot.ground {continue}
        all+=1
        if slot.kind!=.None && !slot.covers {used+=1}
        if slot.kind!=.Build || !slot.background {continue}
        // A read that finished since work_due still needs its job for the levels.
        if slot.covers {covering+=1} else if work_pending(slot) || slot.patient && slot.reads && slot.ok {running+=1}
    }
    if !covers && 2*used>=all {return nil}
    if background {
        workers:=data.jobs!=nil?jobs.worker_count(data.jobs):1
        if covers?covering>=max(workers/WORK_COVERS_SHARE,WORK_COVERS_MIN):data.jobs!=nil && running>=max(workers/WORK_BACKGROUND_SHARE,1) {return nil}
    }
    for slot in data.work {
        if slot.kind!=.None || slot.ground {continue}
        if found==nil || (build?slot.room>found.room:slot.room<found.room) {found=slot}
    }
    return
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
GROUND_SLOTS :: 24

// A free slot of those, or none.
@(private)
ground_slot :: proc "contextless" (data:^Terrain_Data) -> ^Work_Slot {
    for slot in data.work {if slot.ground && slot.kind==.None {return slot}}
    return nil
}

// waited: this call waits for it, so it is a job of the frame.
@(private)
work_start :: proc(data:^Terrain_Data,slot:^Work_Slot,waited:bool) {
    slot.background=!waited
    slot.system=data.jobs
    slot.timing.asked=time.tick_now()
    if data.jobs==nil {work_run(slot,jobs.OWNER);return}
    jobs.run(data.jobs,jobs.OWNER,.Frame if waited else .Background,work_run,slot,&slot.counter)
}

// The build of a chunk or a node, from its source as it is now; a node of a
// Heightfield takes a copy of its border, and a piece of a Volume reads its
// own pages. False without memory for them.
@(private)
work_build :: proc(data:^Terrain_Data,slot:^Work_Slot,entry:^Data_Source,owner:core.Entity,index:int,key:Chunk_Key,covers,urgent:bool,phase:core.Phase,limits:host.Assets_Limits,border:^Piece_Border=nil,join:^Terrain_Join=nil,edges:[]Edge_Read=nil,open:=Side_Set{},waited:=false) -> bool {
    // Before the slot is taken: without room for the border it stays free.
    if border!=nil {for i in 0..<4 {
        if resize(&slot.border.sides[i],len(border.sides[i]))!=nil || resize(&slot.border.corners[i],len(border.corners[i]))!=nil {return false}
        copy(slot.border.sides[i][:],border.sides[i][:])
        copy(slot.border.corners[i][:],border.corners[i][:])
    }}
    slot.owner=owner
    slot.kind,slot.covers,slot.urgent,slot.phase,slot.epoch,slot.limits=.Build,covers,urgent,phase,data.epoch,limits
    slot.index,slot.version,slot.key,slot.ok=index,data_version(entry,index),key,false
    slot.reads=true
    // What a call waits for shows without its levels, and is built again with them (Resident_Chunk.bare).
    slot.patient=!key.preview && piece_levels(&entry.source,&entry.quad,index) && !urgent
    work_views(data,slot,entry,join,key.join,edges,open)
    if entry.source.kind==.Volume {
        low,high:=piece_pages_region(&entry.source,&entry.quad,index)
        work_views_own(data,slot,entry,{low,high},edges) or_return
    }
    work_start(data,slot,waited)
    return true
}

// The views the job of a slot reads: of its source and, with a key of its
// joins, of what they read.
@(private)
work_views :: proc(data:^Terrain_Data,slot:^Work_Slot,entry:^Data_Source,join:^Terrain_Join,key:u64,edges:[]Edge_Read,open:=Side_Set{}) {
    slot.id,slot.reading=entry.id,{0=entry.id}
    slot.views[0]=entry.source
    slot.join={}
    clear(&slot.cuts)
    if join!=nil && key!=0 {
        if join.ground!={} {
            if ground:=data_find(data,join.ground);ground!=nil && ground.source.kind==.Heightfield {
                slot.reading[1],slot.views[1]=ground.id,ground.source
                slot.join={ground=&slot.views[1],offset=join.offset,lift=join.lift}
            }
        } else {append(&slot.cuts,..join.cuts[:])}
    }
    slot.join.cuts=slot.cuts[:]
    // A Volume that joins a ground has no source across its sides.
    slot.join.edges,slot.join.open=slot.edges[:copy(slot.edges[:],edges)],open
    for &edge,k in slot.join.edges {
        if edge.s==nil {continue}
        slot.reading[1+k],slot.views[1+k]=edge.id,edge.s^
        edge.s=&slot.views[1+k]
    }
}

// Makes the views of a slot of a Volume copies of its own, whose pages over
// region, and those the piece reads across the edges, its job reads
// (work_views_read): neither an edit nor a World copied over this one waits
// for it. The ground a piece joins stays that of the World, and what collides,
// which reads the field alone, has a copy of it too. False without memory for
// the copies, with the slot free.
@(private)
work_views_own :: proc(data:^Terrain_Data,slot:^Work_Slot,entry:^Data_Source,region:[2][3]int,edges:[]Edge_Read) -> bool {
    context.allocator=slot.mesh.uv1s.allocator
    slot.private,slot.reads,slot.regions=true,slot.kind==.Build && slot.join.ground!=nil,{}
    slot.grids,slot.memo=slot.kind==.Build?GRIDS_ALL:{.Field},data.memo
    slot.views[0],slot.reading[0],slot.regions[0]={},{},region
    // A node reads the coarse grids alone, and a chunk those too where a node is beside it.
    node:=region[1].x<region[0].x
    coarse:=slot.kind==.Build && (node || slot.key.border!=0)
    if node {slot.grids={}}
    held:=source_clone(&slot.views[0],&entry.source,region=region,grids=slot.grids) && (!coarse || coarse_copy(&slot.views[0].coarse,&entry.source.coarse,context.allocator))
    for &edge,k in edges {
        if edge.s==nil {continue}
        slot.views[1+k],slot.reading[1+k]={},{}
        // One the piece does not reach still covers what is there: nothing of it is read.
        from,to,reached:=edge_region(&entry.source,&edge,region[0],region[1])
        slot.regions[1+k]={from,to} if reached else {{},-1}
        held=held && source_clone(&slot.views[1+k],edge.s,region=reached?{from,to}:{},grids=slot.grids) && (!coarse || coarse_copy(&slot.views[1+k].coarse,&edge.s.coarse,context.allocator))
    }
    if g:=slot.join.ground;g!=nil && !slot.reads {
        // Under the samples it reads.
        size:=[2]int{int(g.samples.x),int(g.samples.z)}-1
        low,high:=linalg.clamp(slot.join.offset+region[0].xz,0,size),linalg.clamp(slot.join.offset+region[1].xz,0,size)
        live:=g^
        slot.views[1],slot.reading[1],slot.regions[1]={},{},{{low.x,0,low.y},{high.x,0,high.y}}
        held=held && source_clone(&slot.views[1],&live,region=slot.regions[1],grids=slot.grids)
    }
    if !held {work_views_free(slot);slot.kind=.None}
    return held
}

// Reads the pages of the views of a slot that are copies of its own; what its job does first.
@(private)
work_views_read :: proc(slot:^Work_Slot) -> bool {
    if !slot.private {return true}
    for &view,k in slot.views {
        region:=slot.regions[k]
        if slot.reading[k]!={} || view.field.size=={} || region[1].x<0 {continue}
        source_region_read(&view,region[0],region[1],grids=slot.grids,memo=slot.memo) or_return
    }
    return true
}

// Lets go of the views of a slot, with those that are copies of its own.
@(private)
work_views_free :: proc(slot:^Work_Slot) {
    if slot.private {for &view,k in slot.views {if slot.reading[k]=={} {source_destroy(&view)}}}
    slot.views,slot.reading,slot.private,slot.join={},{},false,{}
}

// The reading of what chunk index of a Heightfield collides with
// (chunk_ground_build), in a slot kept for it: grounds_update takes it in
// the call that needs it.
@(private)
work_ground :: proc(data:^Terrain_Data,slot:^Work_Slot,entry:^Data_Source,owner:core.Entity,index:int,key:u64,phase:core.Phase,join:^Terrain_Join,edges:[]Edge_Read) {
    slot.owner=owner
    slot.kind,slot.urgent,slot.patient,slot.reads,slot.phase,slot.epoch=.Ground,false,false,true,phase,data.epoch
    slot.index,slot.version,slot.key,slot.ok=index,data_edits(entry,index),Chunk_Key{join=key},false
    slot.due,slot.asked=0,0
    work_views(data,slot,entry,join,key,edges)
    work_start(data,slot,true)
}

// The build of what tile index of a Volume collides with (volume_ground_build),
// in a slot kept for the ground. Its job reads the pages of region into copies
// of its own (work_views_own), also those of the ground it joins: it may
// outlive the tick, and which pages the World holds does not follow when it
// ends. now: this call waits for it, a job of the frame. False without memory
// for the copies.
@(private)
work_volume :: proc(data:^Terrain_Data,slot:^Work_Slot,entry:^Data_Source,owner:core.Entity,index:int,key:u64,phase:core.Phase,join:^Terrain_Join,edges:[]Edge_Read,open:Side_Set,region:[2][3]int,now:bool) -> bool {
    slot.owner=owner
    slot.kind,slot.urgent,slot.patient,slot.reads,slot.phase,slot.epoch=.Ground,now,false,false,phase,data.epoch
    slot.index,slot.version,slot.key,slot.ok=index,data_edits(entry,index),Chunk_Key{join=key},false
    slot.due,slot.asked=0,0
    work_views(data,slot,entry,join,key,edges,open)
    work_views_own(data,slot,entry,region,edges) or_return
    work_start(data,slot,now)
    return true
}

// The reading of page index of a grid of a source from its block. False
// without memory for its values.
@(private)
work_page :: proc(data:^Terrain_Data,slot:^Work_Slot,entry:^Data_Source,grid:Grid_Kind,index:int,phase:core.Phase,urgent:=false,waited:=false) -> bool {
    s:=&entry.source
    if slot.read.block==nil && !serial.page_reader_init(&slot.read,slot.allocator) {return false}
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
    slot.kind,slot.covers,slot.urgent,slot.patient,slot.reads,slot.phase,slot.epoch=.Page,urgent,urgent,false,true,phase,data.epoch
    slot.id,slot.reading,slot.index,slot.grid,slot.block,slot.file,slot.ok=entry.id,{0=entry.id},index,grid,block,s.file,false
    work_start(data,slot,waited)
    return true
}

// The job reading page index of a grid of the source id, if any.
@(private)
work_page_find :: proc(data:^Terrain_Data,id:base.Asset_Id,grid:Grid_Kind,index:int) -> ^Work_Slot {
    for slot in data.work {if slot.kind==.Page && slot.id==id && slot.grid==grid && slot.index==index {return slot}}
    return nil
}

// Makes the render geometry of the mesh of a slot with the scratch of the slot,
// which keeps one block that holds what it asked for: the next asks for none.
@(private)
work_render :: proc(slot:^Work_Slot,levels:bool) {
    arena:=&slot.scratch
    {
        context.temp_allocator=runtime.arena_allocator(arena)
        chunk_render_prepare(&slot.mesh,slot.limits,levels)
    }
    if arena.curr_block==nil || arena.curr_block.prev==nil {runtime.arena_free_all(arena);return}
    size,allocator:=arena.total_capacity,arena.backing_allocator
    runtime.arena_destroy(arena)
    if runtime.arena_init(arena,size,allocator)!=nil {arena^={backing_allocator=allocator}}
    arena.minimum_block_size=WORK_SCRATCH_BLOCK
}

@(private)
work_run :: proc(slot:^Work_Slot,worker:int) {
    work_timing_begin(&slot.timing)
    defer work_timing_end(&slot.timing)
    switch slot.kind {
    case .None:
    case .Build:
        if slot.patient && !slot.reads {
            zone:=work_zone(slot.system,worker,"terrain levels")
            work_render(slot,true)
            base.profile_end(zone)
            return
        }
        s:=&slot.views[0]
        q:=quad_of(s)
        zone:=work_zone(slot.system,worker,slot.index<q.first[1]?"terrain chunk build":"terrain node build")
        if !work_views_read(slot) {
            slot.ok=false
        } else if slot.index<q.first[1] {
            slot.ok=chunk_build(s,chunk_coord(s,slot.index),&slot.mesh,slot.key.lod,slot.join,s.kind==.Volume?Volume_Beside(slot.key.border):{})
        } else {
            slot.ok=node_build(s,&q,slot.index,slot.key.lod,&slot.border,&slot.mesh,slot.join,slot.key.tiles,slot.key.preview)
        }
        base.profile_end(zone)
        if slot.ok && !slot.patient {
            zone=work_zone(slot.system,worker,"terrain render geometry")
            work_render(slot,false)
            base.profile_end(zone)
        }
    case .Ground:
        zone:=work_zone(slot.system,worker,"terrain ground build")
        if s:=&slot.views[0];s.kind==.Volume {
            q:=quad_of(s)
            slot.ok=work_views_read(slot) && volume_ground_build(s,&q,slot.index,&slot.mesh.samples,slot.join,&slot.volume)
        } else {slot.ok=chunk_ground_build(s,chunk_coord(s,slot.index),&slot.mesh,slot.join)}
        base.profile_end(zone)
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

// Lets go of what a slot holds; it is free again, with the room of its
// buffers for the next build while the slots hold WORK_ROOM together.
@(private)
work_release :: proc(data:^Terrain_Data,slot:^Work_Slot) {
    chunk_mesh_let_go(&slot.mesh)
    bytes:=chunk_mesh_bytes(&slot.mesh)+int(slot.scratch.total_capacity)
    if data.room-slot.room+bytes>WORK_ROOM {
        allocator:=slot.mesh.uv1s.allocator
        chunk_mesh_destroy(&slot.mesh)
        chunk_mesh_init(&slot.mesh,allocator)
        runtime.arena_destroy(&slot.scratch)
        bytes=0
    }
    data.room+=bytes-slot.room
    slot.room=bytes
    phys.collider_volume_free(&slot.volume)
    shared_free(slot.page)
    slot.page=nil
    work_views_free(slot)
    slot.kind,slot.samples,slot.file=.None,0,""
}

// A piece stays with the phase that requested it. Its levels read only the
// finished geometry, so either phase can start that work without waiting.
@(private)
work_due :: proc(data:^Terrain_Data,slot:^Work_Slot,phase:core.Phase) -> bool {
    if slot.kind==.None || slot.kind==.Ground {return false}
    due:=slot.phase==phase || slot.urgent
    if !due && (data.jobs==nil || !slot.patient || !slot.reads) {return false}
    // A piece shown in its levels is taken once it ended, and its levels are
    // a job of their own that reads no source: an edit does not wait for them.
    for {
        if jobs.pending(&slot.counter) {return false}
        if !slot.patient || !slot.reads || !slot.ok {return due}
        // One whose piece changed meanwhile is let go without its levels.
        if entry:=data_find(data,slot.id);slot.epoch!=data.epoch || entry==nil || data_version(entry,slot.index)!=slot.version {return due}
        if data.counts!=nil {work_timing_count(&data.counts.builds,slot.timing)}
        slot.reads=false
        work_start(data,slot,false)
    }
}
