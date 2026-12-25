package host

import "base:runtime"
import "mirai:asset"
import "mirai:std/base"
import "mirai:std/jobs"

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
content_file :: proc(app:^App,files:^[dynamic]^$T,id:base.Asset_Id,kind:asset.Fourcc,
    work:proc(data:^T,worker:int),ready:proc(app:^App,data:^T)=nil) -> ^T {
    if app==nil || app.assets==nil || files==nil || work==nil {return nil}
    stamp:=file_stamp(app.assets,id)
    for item in files^ {if item.id==id && item.stamp==stamp {return item}}
    context.allocator=runtime.heap_allocator()
    item,err:=new(T)
    if err!=nil {return nil}
    if append(files,item)!=1 {free(item);return nil}
    item.id,item.stamp=id,stamp
    if record,ok:=asset.registry_find(&app.assets.registry,id);ok && record.kind==kind {
        if !content_submit(app,&item.ticket,work,item,ready,{{id,&item.file}}) {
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
    files:[dynamic]Content_Dependency,
    counter:jobs.Counter,
    system:^jobs.Job_System,
    next:^Content_Job,
    link:^^Content_Job,
    start:jobs.Job_Proc,
    data:rawptr,
    ready:proc(app:^App,data:rawptr),
}

content_submit :: proc(app:^App,job:^Content_Job,work:proc(data:^$T,worker:int),data:^T,ready:proc(app:^App,data:^T)=nil,inputs:[]Content_Input=nil) -> (ok:bool) {
    if app==nil || job==nil || job.link!=nil || work==nil || data==nil {return false}
    c:=app_content(app)
    if c==nil {return false}
    // Track the file independently of the many cuts, collider kinds and
    // scales that can ask for it. A different recipe is not a reload.
    files:[dynamic]Content_Dependency
    replaced:=false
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
    job^={files=files,replaces=replaced,system=&app.jobs,next=c.pending,link=&c.pending,data=data,start=cast(jobs.Job_Proc)work}
    job.ready=cast(proc(app:^App,data:rawptr))ready
    if job.next!=nil {job.next.link=&job.next}
    c.pending=job
    return true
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

// Between frames, for a world about to start: waits for one job and publishes
// it. Every job asked for goes on meanwhile. False when it was not pending.
content_wait :: proc(app:^App,job:^Content_Job) -> bool {
    if job.link==nil {return false}
    content_jobs_start(app.content)
    jobs.wait(job.system,jobs.OWNER,&job.counter)
    content_job_adopt(app,app.content,job)
    return true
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
