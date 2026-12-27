package host

import "base:intrinsics"
import "base:runtime"
import "core:log"
import "mirai:core"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/jobs"

// Where the content a World asks for loads. A frame of the clock never waits:
// a job loads it, and the ticks after the one that asked have it. An explicit
// step has it in the tick that asks, so that its ticks repeat whatever the
// time a job takes and whatever was loaded before, but for what is asked for
// ahead: nothing in the World names it yet, and no tick waits. That of a scene whose first
// tick is to come loads in jobs and is waited for (world_prepare).
Content_Policy :: enum u8 {Async,Sync_Simulation}

File_Stamp :: struct {size,time:i64,found:bool}

file_stamp :: proc(a:^Assets,id:base.Asset_Id) -> File_Stamp {
    if a==nil || id=={} {return {}}
    f,ok:=asset.registry_find(&a.registry,id)
    if !ok {return {}}
    return {f.size,f.time,true}
}

Content_Input :: struct {id:base.Asset_Id,source:^Assets_Source}
@(private)
Content_Dependency :: struct {id:base.Asset_Id,stamp:File_Stamp}
Content_File :: struct {id:base.Asset_Id,stamp:File_Stamp,file:Assets_Source,ticket:Content_Job}

// A file with one result per version. Entries stay at stable addresses
// while the world, earlier predictions or workers can still read them.
// ahead: for what the World will name, as a section that still loads.
content_file :: proc(app:^App,files:^[dynamic]^$T,id:base.Asset_Id,kind:asset.Fourcc,
    work:proc(data:^T,worker:int),ready:proc(app:^App,data:^T)=nil,replaces:=false,ahead:=false) -> ^T {
    if app==nil || app.assets==nil || files==nil || work==nil {return nil}
    stamp:=file_stamp(app.assets,id)
    for item in files^ {
        if item.id!=id || item.stamp!=stamp {continue}
        if !ahead {content_due(app,&item.ticket)}
        return item
    }
    context.allocator=runtime.heap_allocator()
    item,err:=new(T)
    if err!=nil {return nil}
    if append(files,item)!=1 {free(item);return nil}
    item.id,item.stamp=id,stamp
    if record,ok:=asset.registry_find(&app.assets.registry,id);ok && record.kind==kind {
        if !content_submit(app,&item.ticket,work,item,ready,{{id,&item.file}},replaces,ahead) {
            pop(files)
            free(item)
            return nil
        }
    }
    return item
}

content_file_free :: proc(f:^Content_File) {
    content_cancel(&f.ticket)
    assets_source_free(&f.file)
}

// Embed in an address-stable host cache entry. The job writes only its result.
// The owning thread publishes it between frames and keeps its generation.
Content_Job :: struct {
    adopted:u32,
    replaces:bool, // invalidates snapshots of the file version it replaces
    ahead:bool,    // nothing in the World names it yet
    files:[dynamic]Content_Dependency,
    counter:jobs.Counter,
    system:^jobs.Job_System,
    next:^Content_Job,
    link:^^Content_Job,
    start:jobs.Job_Proc,
    data:rawptr,
    ready:proc(app:^App,data:rawptr),
}

// Under .Sync_Simulation the job ran and its result is there when it returns: ask content_available. replaces:
// it is made again of something else than its files, and invalidates snapshots as a new version of them does.
content_submit :: proc(app:^App,job:^Content_Job,work:proc(data:^$T,worker:int),data:^T,ready:proc(app:^App,data:^T)=nil,inputs:[]Content_Input=nil,replaces:=false,ahead:=false) -> (ok:bool) {
    if app==nil || job==nil || job.link!=nil || work==nil || data==nil {return false}
    c:=app_content(app)
    if c==nil {return false}
    // Track the file independently of the many cuts, collider kinds and
    // scales that can ask for it. A different recipe is not a reload.
    files:[dynamic]Content_Dependency
    replaced:=replaces
    if c.allocator.procedure!=nil {context.allocator=c.allocator}
    defer if !ok {delete(files);for input in inputs {assets_source_free(input.source)}}
    for input in inputs {
        if input.id=={} {continue}
        found:bool
        input.source^,found=assets_source(app.assets,input.id,runtime.heap_allocator())
        if !found {return false}
        stamp:=file_stamp(app.assets,input.id)
        prior,known:=c.files[input.id]
        if prior==stamp {continue}
        // Reserve space now, but a cancelled job never publishes a stamp.
        if !known {if _,err:=map_insert(&c.files,input.id,{});err!=nil {return false}}
        if append(&files,Content_Dependency{input.id,stamp})!=1 {return false}
        replaced||=prior.found
    }
    job^={files=files,replaces=replaced,ahead=ahead,system=&app.jobs,next=c.pending,link=&c.pending,data=data,start=cast(jobs.Job_Proc)work}
    job.ready=cast(proc(app:^App,data:rawptr))ready
    if job.next!=nil {job.next.link=&job.next}
    c.pending=job
    if app.content_policy==.Sync_Simulation && !ahead {
        context.allocator=c.allocator if c.allocator.procedure!=nil else context.allocator
        job.start=nil
        work(data,jobs.OWNER)
        content_job_adopt(app,c,job)
        // Made in the tick, it is there whenever that tick plays again.
        job.adopted=0
    }
    return true
}

// The World names what was asked for ahead: an explicit step has it from the tick that does.
@(private)
content_due :: proc(app:^App,job:^Content_Job) {
    if job.link==nil || !job.ahead {return}
    job.ahead=false
    if app.content_policy!=.Sync_Simulation {return}
    content_jobs_start(app.content)
    jobs.wait(job.system,jobs.OWNER,&job.counter)
    content_job_adopt(app,app.content,job)
    job.adopted=0
}

// Synchronous geometry made from the World has no task and is always available.
content_available :: proc "contextless" (app:^App,job:^Content_Job) -> bool {
    return job.link==nil && (job.adopted==0 || job.adopted<=content_generation(app))
}

@(private)
content_unlink :: proc(job:^Content_Job) {
    delete(job.files);job.files=nil
    job.link^=job.next
    if job.next!=nil {job.next.link=job.link}
    job.link,job.next=nil,nil
}

// Shutdown only. In-flight work owns the output until the counter reaches zero.
content_cancel :: proc(job:^Content_Job) {
    if job==nil || job.link==nil {return}
    if job.start==nil {jobs.wait(job.system,jobs.OWNER,&job.counter)}
    content_unlink(job)
    job^={}
}

@(private)
content_jobs_adopt :: proc(app:^App,c:^Content) {
    content_jobs_start(c)
    for job:=c.pending;job!=nil; {
        next:=job.next
        if !jobs.pending(&job.counter) {content_job_adopt(app,c,job)}
        job=next
    }
}

// Outside the steps of a loop: waits for everything the content loads in jobs
// and publishes it, also what publishing it asks for. ahead: what nothing in
// the World names yet too. False without any.
content_barrier :: proc(app:^App,ahead:=true) -> (loaded:bool) {
    c:=app.content
    if c==nil {return}
    for {
        content_jobs_start(c)
        job:=c.pending
        for job!=nil && job.ahead && !ahead {job=job.next}
        if job==nil {break}
        jobs.wait(job.system,jobs.OWNER,&job.counter)
        content_job_adopt(app,c,job)
        loaded=true
    }
    for &entry in c.animations {
        if entry.load==nil {continue}
        jobs.wait(&app.jobs,jobs.OWNER,&entry.load.counter)
        content_animation_finish(app,&entry,job=true)
        loaded=true
    }
    return
}

// Passes world_prepare runs at most: a file, its tree and its body take three, and a map with more bodies than
// a pass makes takes one for each batch.
@(private) WORLD_PREPARE_PASSES :: 256

// Outside the steps of a loop, readies a World whose first tick is to come: runs the fixed steps that make what
// the simulation stands on (@(step,prepare)), of these libraries when given, with a dt of zero, and waits for
// the content they ask for until they ask for no more and none is busy (load_report). The first tick is then the
// same whether or not something loaded that content before. A World a scene replaced is readied by its next tick
// (app_game_frame): that of a player, a dedicated server or a run of the editor. False when it could not run the
// steps, or they never ended.
world_prepare :: proc(app:^App,world:rawptr,libraries:[]string=nil) -> bool {
    if app==nil || app.info==nil || world==nil {return false}
    zone:=profile_part(app,"world prepare")
    defer base.profile_end(zone)
    if at:=world_slot_of(app,world);at>=0 {app.worlds[at].replaced=false}
    policy:=app.content_policy
    app.content_policy=.Async
    defer app.content_policy=policy
    // Played again, it has the content it waited for, which came after what its frame saw.
    c:=app_content(app)
    seen:Maybe(u32)
    if c!=nil {seen,c.replay=c.replay,nil}
    defer if c!=nil {c.replay=seen}
    ref:=app_world_ref(app,world)
    time:core.Time
    if clock:=core.world_storage_read_of(core.world_read(ref),core.Time);clock.ptr!=nil {time=clock.ptr^}
    time.dt=0
    // Of what the libraries report as busy, only the last pass counts for the frame.
    busy:=&app.load_profile.reported_busy
    others:=intrinsics.atomic_exchange(busy,0)
    defer intrinsics.atomic_or(busy,others)
    for _ in 0..<WORLD_PREPARE_PASSES {
        // Bind the arena we rewind. The caller may belong to another Odin runtime.
        context.temp_allocator=runtime.default_context().temp_allocator
        runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        intrinsics.atomic_store(busy,0)
        if !core.world_run(ref,app.shared,nil,app,.Game,.Fixed,libraries,time,prepare=true) {return false}
        if !content_barrier(app) && intrinsics.atomic_load(busy)==0 {return true}
    }
    log.warnf("the simulation was still loading after %d passes: the world starts with what is ready",WORLD_PREPARE_PASSES)
    return false
}

// Dispatch outside simulation. With no helpers or a full deque the caller
// itself can execute a background job.
@(private="file")
content_jobs_start :: proc(c:^Content) {
    for job:=c.pending;job!=nil;job=job.next {
        if job.start==nil {continue}
        if jobs.worker_count(job.system)>1 {
            jobs.run(job.system,jobs.OWNER,.Background,job.start,job.data,&job.counter)
        } else {job.start(job.data,jobs.OWNER)}
        job.start=nil
    }
}

@(private="file")
content_job_adopt :: proc(app:^App,c:^Content,job:^Content_Job) {
    for file in job.files {
        prior:=&c.files[file.id]
        job.replaces||=prior.found && prior^!=file.stamp
        prior^=file.stamp
    }
    content_unlink(job)
    if job.ready!=nil {job.ready(app,job.data)}
    c.generations+=1
    job.adopted=c.generations
    if job.replaces {c.reloaded=c.generations}
}
