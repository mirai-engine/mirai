package editor

import "core:fmt"
import "core:io"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:core"
import "mirai:cook/workspace"
import "mirai:editor/api"
import erender "mirai:engine/render"
import "mirai:editor/history"
import "mirai:host"
import "mirai:platform"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/geom"
import "mirai:std/serial"
import "mirai:std/x86"

@(private="file")
MS :: i64(1_000_000)

@(private="file")
zone_at :: proc(name:string,frame:u32,thread,depth:int,start,ns:i64) -> base.Profile_Zone {
    return {name=name,start=start,duration=ns,frame=frame,depth=u16(depth),thread=u16(thread)}
}

// Two frames as the recorder drains them: the main thread in the order its
// zones end, then the worker. The first frame takes 9 ms and 2 ms pass
// until the next; in the second the function a takes a_ms instead of 4.
@(private="file")
recording_fixture :: proc(a_ms:i64) -> host.Profile_Recording {
    zones:=make([dynamic]base.Profile_Zone,context.temp_allocator)
    frame_start:=[2]i64{1*MS,12*MS}
    a:=[2]i64{4*MS,a_ms*MS}
    for f in 0..<2 {
        t:=frame_start[f]
        number:=u32(5+f)
        editor:=a[f]+2*MS
        append(&zones,
            zone_at("job",number,0,3,t+2*MS,1*MS),
            zone_at("a",number,0,2,t+1*MS,a[f]),
            zone_at("b",number,0,2,t+1*MS+a[f]+MS/2,1*MS),
            zone_at("editor",number,0,1,t+MS/2,editor),
            zone_at("pacing",number,0,1,t+MS/2+editor,2*MS),
            zone_at("frame",number,0,0,t,editor+3*MS),
            zone_at("job",number,1,0,t+2*MS,2*MS),
        )
    }
    frames:=make([]host.Profile_Frame,2,context.temp_allocator)
    // The second submitted twice and only one came back.
    frames[0]={number=5,drawn=true,render_wait_ms=0.5,gpu_ms=3,device_first=1,device_end=2,gpu_submissions=1}
    frames[1]={number=6,drawn=true,render_wait_ms=0.5,gpu_ms=1,device_first=2,device_end=4,gpu_submissions=1}
    return {frames=frames,zones=zones[:],threads=2,complete=true}
}

@(private="file")
capture_fixture :: proc(c:^Profile_Capture,id:int,a_ms:i64,preset:="Ultra",manual:=false) -> bool {
    if vmem.arena_init_growing(&c.arena)!=nil {return false}
    c.id,c.requested,c.state=id,2,.Done
    context.allocator=vmem.arena_allocator(&c.arena)
    c.conditions={optimization="Speed",mode="Edit",preset=preset,window={800,600},render={800,600},workers=1,manual=manual}
    profile_build(c,recording_fixture(a_ms),nil)
    return true
}

@(test)
profile_exposes_only_exclusive_allocations_and_links_the_load_by_id :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    app:=new(host.App)
    app.info=new(core.World_Info)
    app.info.steps={{name="spawn",plugin="spawn"},{name="world_tick",game=true}}
    recording:=recording_fixture(4)
    recording.frames[0].load={id=9,frame=3,ready=true,busy={.Navigation},reported={.Physics}}
    recording.frames[0].allocations,recording.frames[0].allocated_bytes=4,103
    recording.frames[0].transfers={count=1,events=[]gpu.Transfer_Event{{kind=.Mesh,bytes=4096}}}
    recording.frames[1].waits={submitted=true,submission=1,slot_ns=500000}
    recording.frames[0].lost_passes,recording.lost_passes=1,1
    for &z in recording.zones {
        if z.frame!=5 || z.name!="job" {continue}
        tag:=host.Profile_Origin{.Simulation,2} if z.thread==0 else host.Profile_Origin{.Load,1}
        z.name="jobs.wait"
        z.own={allocations=1,allocated_bytes=z.thread==0?50:51,tag=transmute(u64)tag}
    }
    c:=Profile_Capture{id=1,state=.Done,requested=2}
    if !testing.expect(t,vmem.arena_init_growing(&c.arena)==nil) {return}
    defer profile_capture_free(&c)
    {
        context.allocator=vmem.arena_allocator(&c.arena)
        profile_build(&c,recording,app)
    }
    recording.frames[0].transfers.events[0]={}
    testing.expect_value(t,c.frames[0].transfers.events[0].bytes,u64(4096))
    frame:=profile_frame_out(&c,0,1,0)
    testing.expect_value(t,len(frame.transfers.events),0)
    testing.expect_value(t,c.frames[1].waited_frame,0)
    testing.expect_value(t,c.frames[0].waited_frame,-1)
    if testing.expect_value(t,len(frame.job_waits),2) {
        testing.expect(t,frame.job_waits[0].step=="world_tick" && frame.job_waits[0].ns==MS)
        testing.expect(t,frame.job_waits[1].step=="spawn" && frame.job_waits[1].thread==1)
    }
    testing.expect_value(t,frame.allocations,Api_Allocations{4,103})
    if !testing.expect_value(t,len(frame.allocation_sources),2) {return}
    a,b:=frame.allocation_sources[0],frame.allocation_sources[1]
    testing.expect(t,a.thread==1 && a.step=="spawn" && a.plugin=="spawn" && a.activity==.Load && a.bytes==51)
    testing.expect(t,b.thread==0 && b.step=="world_tick" && b.activity==.Simulation && b.bytes==50)
    testing.expect_value(t,len(c.frames[1].sources),0)
    summary:=profile_summary(&c,1)
    testing.expect(t,!summary.comparable && summary.lost_passes==1 && summary.hidden_allocation_sources==1)
    testing.expect_value(t,summary.allocation_sources[0],a)
    l:=profile_load_out(nil,{id=9,kind=.Play,first_tick_frame=2,physics_clear_frame=3,
        waits={{busy=.Navigation,first_frame=2,last_frame=3,frames=2,first_ms=24,until_ms=31,longest_ms=7}}},true)
    testing.expect(t,frame.load.id==l.id && l.first_tick_frame==2 && l.physics_clear_frame==frame.load.frame)
    testing.expect(t,l.waits[0].longest_ms==7 && l.waits[0].first_frame==2 && l.waits[0].last_frame==3)
    // What the frames lost to the pipelines of a load, as its records add up.
    waited:=profile_load_out(nil,{id=10,kind=.Play,control_frame=102,pipelines_missing_at_control=2,
        pipeline_records={asked=9,waited=3,late=2,ahead=4,ahead_idle=1,blocked=250*time.Millisecond,without=1500*time.Millisecond}},true)
    testing.expect_value(t,waited.pipelines,Api_Profile_Load_Pipelines{blocked_ms=250,waited=3,late=2,missing_ms=1500,ahead=4,ahead_idle=1,missing_at_control=2})
    said:=false
    for note in waited.notes {said||=strings.contains(note,"waited 250 ms") && strings.contains(note,"At the first frame with control 2") && strings.contains(note,"profile.load with variants lists each")}
    testing.expect(t,said,"its notes say what the frames waited for and went without, and where each is listed")
}

// profile.load with variants says how many frames were drawn without each
// pipeline after one needed it: up to the frame it went in place, up to the
// last frame drawn for one still asked for, and none for one the frames
// waited for, one no frame needed, or one that will never be in place (the
// device refused it, the shaders it was asked from went).
@(test)
profile_load_variants_count_the_frames_drawn_without_each_pipeline :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    at :: proc(ms:i64) -> time.Tick {return {_nsec=1_000_000_000+ms*1_000_000}}
    Case :: struct {name:string,record:gpu.Pipeline_Record,missing:int,driver_ms,waited_ms:f32}
    cases:=[]Case{
        {"in place three frames after one needed it",{state=.Placed,asked=at(0),needed=at(10),needed_frame=14,started=at(10),ended=at(40),placed=at(50),placed_frame=17},3,30,0},
        {"still in the driver: missing up to the last frame drawn",{state=.Making,asked=at(0),needed=at(10),needed_frame=14,started=at(10)},6,190,0},
        {"asked of a thread that has not taken it",{state=.Asked,asked=at(0),needed=at(10),needed_frame=18},2,0,0},
        {"asked ahead and needed by no frame yet",{state=.Asked,asker=.Ahead,asked=at(0)},0,0,0},
        {"the frames waited for it",{state=.Placed,asked=at(0),needed=at(0),needed_frame=14,started=at(0),waited=at(0),ended=at(40),placed=at(40),placed_frame=14},0,40,40},
        {"refused: it will not be in place, and counts no frame",{state=.Refused,asked=at(0),needed=at(10),needed_frame=14,started=at(10),ended=at(15)},0,5,0},
        {"dropped with the shaders it was asked from",{state=.Dropped,asked=at(0),needed=at(10),needed_frame=14},0,0,0},
    }
    for &c in cases {
        v:=profile_load_variant(&c.record,at(0),at(200),20)
        testing.expectf(t,v.missing_frames==c.missing,"%s: %d frames without it, not %d",c.name,v.missing_frames,c.missing)
        testing.expectf(t,v.driver_ms==c.driver_ms && v.waited_ms==c.waited_ms && v.state==c.record.state,"%s: driver %.0f ms, waited %.0f ms, %v",c.name,v.driver_ms,v.waited_ms,v.state)
    }
}

@(test)
capture_shares_worker_intervals_across_frames_without_nested_work_or_idle_gaps :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    frames:=[]Profile_Frame_Record{{ns=4*MS},{start_ns=7*MS,ns=5*MS,job_wait_ns=2*MS}}
    c:=Profile_Capture{frames=frames,threads=3,names={"job","jobs.wait","range"}}
    profile_worker_times(&c,{
        {name=1,thread=1,frame=1,start_ns=3*MS,ns=5*MS,depth=1},
        {name=2,thread=1,frame=1,start_ns=8*MS,ns=MS,depth=1},
        {name=0,thread=1,frame=1,start_ns=MS,ns=9*MS},
        {name=0,thread=2,frame=1,start_ns=7*MS,ns=5*MS},
    })
    a,b:=profile_frame_out(&c,0,1,0),profile_frame_out(&c,1,1,0)
    testing.expect_value(t,a.workers[0],Api_Profile_Worker{2,1})
    testing.expect_value(t,b.workers[0],Api_Profile_Worker{2,1})
    testing.expect_value(t,b.workers[1],Api_Profile_Worker{5,0})
    testing.expect_value(t,b.workers_busy_ms,f32(7))
    testing.expect_value(t,b.jobs,2)
    testing.expect_value(t,b.job_wait_ms,f32(2))
    testing.expect_value(t,b.cpu_ms,f32(3))
}

@(test)
profile_uses_the_drawn_view_and_compares_the_same_route_across_builds :: proc(t:^testing.T) {
    c:=Profile_Capture{id=1,state=.Done,requested=2,conditions={render={800,600}}}
    if !testing.expect(t,vmem.arena_init_growing(&c.arena)==nil) {return}
    defer profile_capture_free(&c)
    recording:=recording_fixture(4)
    recording.frames[1].gpu_submissions=2
    recording.first_camera={position={1,2,3},forward={0,0,-1},up={0,1,0},fov_y=55}
    recording.frames[0].render_width,recording.frames[0].render_height=1280,720
    recording.frames[1].render_width,recording.frames[1].render_height=960,540
    {
        context.allocator=vmem.arena_allocator(&c.arena)
        profile_build(&c,recording,nil)
    }
    out:=profile_summary(&c,5)
    testing.expect_value(t,out.conditions.render,([2]int{1280,720}))
    testing.expect_value(t,out.run.camera.position,([3]f32{1,2,3}))
    testing.expect(t,out.run.resized && !out.comparable)
    c.run.resized=false
    profile_read(&c)
    a:=profile_digest(&c)
    for i in 0..<5 {
        b:=a
        switch i {
        case 0: b.run.engine="another"
        case 1: b.run.camera.position.x+=1
        case 2: b.run.tick_before+=1
        case 3: b.run.pipeline_store="Read"
        case 4: b.run.resized=true;b.losses+={.Resized}
        }
        testing.expect_value(t,profile_compare(&a,&b,5).comparable,i==0)
    }
}

@(test)
a_capture_keeps_each_zone_with_its_own_time_and_each_frame_with_its_waits :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,4)) {return}
    defer profile_capture_free(&c)

    testing.expect_value(t,len(c.frames),2)
    testing.expect_value(t,c.frames[0].ns,9*MS)
    testing.expect_value(t,c.frames[0].between_ns,2*MS)
    testing.expect_value(t,c.frames[0].pacing_ns,2*MS)
    testing.expect_value(t,c.frames[0].worker_ns,2*MS)
    testing.expect_value(t,c.frames[0].jobs,1)
    testing.expect_value(t,profile_frame_ms(c.frames[0]),11.0)
    testing.expect_value(t,profile_frame_bound(c.frames[0]),Profile_Bound.Cpu)
    testing.expect_value(t,profile_frame_cpu_ms(c.frames[0]),8.5)

    // The main zones of a frame come by start, the zone around before the ones inside.
    zones:=c.zones[c.frames[0].zone_first:][:c.frames[0].zone_count]
    testing.expect_value(t,len(zones),5)
    order:=[?]string{"editor","a","job","b","pacing"}
    for name,i in order {testing.expect_value(t,c.names[zones[i].name],name)}
    testing.expect_value(t,zones[1].self_ns,3*MS) // a without the job it ran
    testing.expect_value(t,zones[0].self_ns,1*MS) // editor without a and b
}

@(test)
the_summary_ranks_zones_by_their_own_time_and_reads_what_bounds_the_frames :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    summary:=profile_summary(&c,4)

    testing.expect_value(t,summary.frame.count,2)
    testing.expect_value(t,summary.frame.max_ms,17.0)
    testing.expect_value(t,summary.frame.worst[0],1)
    testing.expect_value(t,summary.zones[0].name,"a")
    testing.expect_value(t,summary.zones[0].thread,"main")
    testing.expect_value(t,summary.zones[0].self_ms,7.0)   // (3+11)/2
    testing.expect_value(t,summary.zones[0].total_ms,8.0)  // (4+12)/2
    testing.expect_value(t,summary.zones[0].calls_per_frame,1.0)
    workers:=false
    for z in summary.zones {if z.name=="job" && z.thread=="workers" {workers=true}}
    testing.expect(t,workers,"the jobs of the workers are a zone of their own")
    parts:=map[string]bool{}
    defer delete(parts)
    for part in summary.parts {parts[part.name]=true}
    testing.expect(t,parts["editor"] && parts["pacing"] && parts["other"] && parts["between"],"the parts of the frame, what they leave and what runs between frames")
    testing.expect_value(t,summary.frame.bound.cpu,2)
    testing.expect_value(t,summary.frame.gpu_frames,1)
    testing.expect_value(t,summary.frame.gpu_ms,3.0) // the partial frame is left out
    testing.expect_value(t,summary.workers.threads,1)
    testing.expect_value(t,summary.workers.busy_ms,2.0)
    testing.expect(t,len(summary.notes)>0,"two frames are too few for percentiles")
}

// profile.samples: a sample counts in the function on top of its stack and
// once in each function of it, inside the zones open on its thread when it
// was taken.
@(test)
the_samples_of_a_capture_name_the_functions_inside_its_zones :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    context.allocator=vmem.arena_allocator(&c.arena)
    // The first zone of a name on a thread, and a time a quarter into it.
    at :: proc(c:^Profile_Capture,name:string,thread:int) -> i64 {
        for z in c.zones {
            if z.thread==thread && c.names[z.name]==name {return z.start_ns+z.ns/4}
        }
        return -1
    }
    in_a,in_job,in_b,in_worker:=at(&c,"a",0),at(&c,"job",0),at(&c,"b",0),at(&c,"job",1)
    in_a+=2_000_000 // past the job a holds
    testing.expect(t,in_a>=0 && in_job>=0 && in_b>=0 && in_worker>=0)
    stack :: proc(frames:..uintptr) -> []uintptr {return slice.clone(frames)}
    c.samples=[]Profile_Stack_Record{
        {ns=in_a,thread=0,frames=stack(0x10,0x20,0x30)},
        {ns=in_job,thread=0,frames=stack(0x40,0x20,0x30)},
        {ns=in_b,thread=0,frames=stack(0x10,0x50,0x30)},
        {ns=-1_000_000,thread=0,frames=stack(0x60)}, // before the first frame: in no zone
        {ns=in_worker,thread=1,frames=stack(0x40,0x70,0x70)},
    }
    c.sampled,c.sample_period_us=true,1000
    symbolize :: proc(address:uintptr,returned:bool) -> (name,file:string,line:int,ok:bool) {
        switch address {
        case 0x10: return "hot","hot.odin",7,true
        case 0x20: return "caller","",0,true
        case 0x30: return "main","",0,true
        case 0x40: return "job_fn","",0,true
        case 0x50: return "other","",0,true
        case 0x70: return "worker_loop","",0,true
        }
        return
    }
    find :: proc(out:Api_Profile_Samples,name:string) -> Api_Profile_Function {
        for f in out.functions {if f.name==name {return f}}
        return {}
    }
    all,error:=profile_samples_out(&c,"","",16,symbolize)
    testing.expect(t,error=="" && all.samples==4 && all.outside==1)
    hot:=find(all,"hot")
    testing.expect(t,hot.self==2 && hot.inclusive==2 && hot.file=="hot.odin" && hot.line==7 && all.functions[0].self==2)
    testing.expect(t,find(all,"main").self==0 && find(all,"main").inclusive==3 && find(all,"0x60").name=="","outside every zone: counted apart, in no function")
    testing.expect(t,find(all,"worker_loop").inclusive==1,"a function twice in one stack counts once")
    testing.expect_value(t,hot.self_ms,profile_ms(2.0/f64(len(c.frames))))

    in_zone,_:=profile_samples_out(&c,"a","",16,symbolize)
    testing.expect(t,in_zone.samples==2 && find(in_zone,"hot").self==1 && find(in_zone,"job_fn").self==1,"a holds job: both its samples, none of the worker's")
    jobs,_:=profile_samples_out(&c,"job","",16,symbolize)
    testing.expect_value(t,jobs.samples,2)
    workers,_:=profile_samples_out(&c,"","workers",16,symbolize)
    testing.expect(t,workers.samples==1 && workers.functions[0].name=="job_fn")
    // Ignored (profile.ignore), a function on top leaves the count with its samples, and the list.
    ignoring,_:=profile_samples_out(&c,"","",16,symbolize,[]string{"hot"})
    testing.expect(t,ignoring.samples==2 && ignoring.ignored_samples==2 && find(ignoring,"hot").name=="" && find(ignoring,"job_fn").self==2 && find(ignoring,"job_fn").share==profile_ms(1))
    // Who calls a function and what it calls, a stack once each.
    callers,callees,edges_error:=profile_samples_edges(&c,"","","caller",16,symbolize)
    testing.expect(t,edges_error=="" && len(callers)==1 && callers[0].name=="main" && callers[0].samples==2 && callers[0].share==1)
    testing.expect(t,len(callees)==2 && callees[0].name=="hot" && callees[0].samples==1 && callees[1].name=="job_fn" && callees[0].share==profile_ms(0.5))
    root_callers,root_callees,_:=profile_samples_edges(&c,"","","main",16,symbolize)
    testing.expect(t,len(root_callers)==0 && len(root_callees)==2 && root_callees[0].name=="caller" && root_callees[0].samples==2)
    _,_,edges_error=profile_samples_edges(&c,"","","nope",16,symbolize)
    testing.expect(t,edges_error!="")
    // The call graph of the functions of the stacks with caller.
    graph:=strings.builder_make(context.temp_allocator)
    nodes,graph_error:=profile_function_dot(&c,strings.to_writer(&graph),"caller",symbolize)
    text:=strings.to_string(graph)
    testing.expectf(t,graph_error=="" && nodes==4 && strings.count(text," -> ")==3,"main, caller, hot and job_fn; main to caller, caller to both:\n%s",text)
    testing.expect(t,strings.contains(text,"caller\\n2 stacks, 0 on top") && strings.contains(text,`style="filled,bold"`))
    // A thread by its number, which threads lists with its samples.
    testing.expect(t,len(all.threads)==2 && all.threads[0]=={0,3} && all.threads[1]=={1,1})
    one_thread,_:=profile_samples_out(&c,"","1",16,symbolize)
    testing.expect(t,one_thread.samples==1 && one_thread.functions[0].name=="job_fn")
    _,error=profile_samples_out(&c,"","-1",16,symbolize)
    testing.expect(t,error!="")
    _,error=profile_samples_out(&c,"nope","",16,symbolize)
    testing.expect(t,error!="")
    one,_:=profile_samples_out(&c,"","",1,symbolize)
    testing.expect(t,len(one.functions)==1 && one.functions[0].name==all.functions[0].name,"top 1 lists the first")
    c.sampled=false
    _,error=profile_samples_out(&c,"","",16,symbolize)
    testing.expect(t,error!="" && strings.contains(error,"samples:true"),"a capture without samples says how to record them")
    c.sampling_failed=true
    _,error=profile_samples_out(&c,"","",16,symbolize)
    testing.expect(t,strings.contains(error,"could not start"),"a capture whose sampler did not start says so")
}

// profile.instructions: the self samples of one function, by the instruction
// of its code they stopped at, the code decoded as the function runs it.
@(test)
the_samples_of_a_function_fall_on_its_instructions :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    context.allocator=vmem.arena_allocator(&c.arena)
    in_a:=i64(-1)
    for z in c.zones {
        if z.thread==0 && c.names[z.name]=="a" {in_a=z.start_ns+z.ns/4+2_000_000;break}
    }
    testing.expect(t,in_a>=0)
    // f: push rbp; mov rbp, rsp; add eax, 0x1; pop rbp; ret, at 0x1000.
    stack :: proc(frames:..uintptr) -> []uintptr {return slice.clone(frames)}
    c.samples=[]Profile_Stack_Record{
        {ns=in_a,thread=0,frames=stack(0x1004,0x20)},
        {ns=in_a,thread=0,frames=stack(0x1004,0x20)},
        {ns=in_a,thread=0,frames=stack(0x1007,0x20)},
        {ns=in_a,thread=0,frames=stack(0x1002,0x20)}, // inside mov: no start of an instruction
        {ns=in_a,thread=0,frames=stack(0x20,0x1004)}, // f returned to, not on top
    }
    c.sampled,c.sample_period_us=true,1000
    symbolize :: proc(address:uintptr,returned:bool) -> (name,file:string,line:int,ok:bool) {
        if address>=0x1000 && address<0x1009 {return "f","f.odin",int(address-0x1000)+10,true}
        return "caller","",0,true
    }
    code_of :: proc(address:uintptr) -> (code:[]u8,begin:uintptr,ok:bool) {
        @(static) f:=[9]u8{0x55,0x48,0x89,0xE5,0x83,0xC0,0x01,0x5D,0xC3}
        if address<0x1000 || address>=0x1009 {return}
        return f[:],0x1000,true
    }
    out,error:=profile_instructions_out(&c,"f","","",0,symbolize,code_of)
    testing.expect_value(t,error,"")
    testing.expect(t,out.samples==4 && out.outside==1 && out.size==9 && out.file=="f.odin")
    if !testing.expect_value(t,len(out.instructions),5) {return}
    texts:=[5]string{"push rbp","mov rbp, rsp","add eax, 0x1","pop rbp","ret"}
    counts:=[5]int{0,0,2,1,0}
    offsets:=[5]int{0,1,4,7,8}
    for instruction,i in out.instructions {
        testing.expect_value(t,instruction.text,texts[i])
        testing.expect_value(t,instruction.samples,counts[i])
        testing.expect_value(t,instruction.offset,offsets[i])
        testing.expect_value(t,instruction.line,offsets[i]+10)
    }
    testing.expect_value(t,out.instructions[2].share,profile_ms(0.5))
    // By line: lines 14 and 17 (add and pop), the add's twice.
    testing.expect(t,len(out.lines)==2 && out.lines[0]=={14,2,profile_ms(0.5)} && out.lines[1].line==17 && out.lines[1].samples==1)
    hot,_:=profile_instructions_out(&c,"f","","",1,symbolize,code_of)
    testing.expect(t,len(hot.instructions)==1 && hot.instructions[0].text=="add eax, 0x1","top keeps the hottest")
    _,error=profile_instructions_out(&c,"caller","","",0,symbolize,code_of)
    testing.expect(t,error!="","no code known for it")
    _,error=profile_instructions_out(&c,"nope","","",0,symbolize,code_of)
    testing.expect(t,error!="","no sample stopped in it")
}

// A function whose cold part the compiler moved away from the rest: its
// samples count in both pieces, each instruction saying which; a sample in
// code with no unwind data counts outside.
@(test)
the_pieces_of_a_function_are_joined :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    context.allocator=vmem.arena_allocator(&c.arena)
    stack :: proc(frames:..uintptr) -> []uintptr {return slice.clone(frames)}
    // Hot at 0x3000: add eax, 0x1; ret. Cold at 0x1000, below it: ud2.
    // 0x5000 is named f too, but no unwind data covers it.
    c.samples=[]Profile_Stack_Record{
        {thread=0,frames=stack(0x3000)},
        {thread=0,frames=stack(0x3003)},
        {thread=0,frames=stack(0x1000)},
        {thread=0,frames=stack(0x5000)},
    }
    for &sample in c.samples {sample.ns=c.zones[0].start_ns+1}
    c.sampled,c.sample_period_us=true,1000
    symbolize :: proc(address:uintptr,returned:bool) -> (name,file:string,line:int,ok:bool) {
        return "f","f.odin",int(address),true
    }
    code_of :: proc(address:uintptr) -> (code:[]u8,begin:uintptr,ok:bool) {
        @(static) hot:=[4]u8{0x83,0xC0,0x01,0xC3}
        @(static) cold:=[2]u8{0x0F,0x0B}
        if address>=0x3000 && address<0x3004 {return hot[:],0x3000,true}
        if address>=0x1000 && address<0x1002 {return cold[:],0x1000,true}
        return
    }
    out,error:=profile_instructions_out(&c,"f","","",0,symbolize,code_of)
    testing.expect_value(t,error,"")
    testing.expect(t,out.samples==4 && out.pieces==2 && out.outside==1 && out.size==6)
    if !testing.expect_value(t,len(out.instructions),3) {return}
    texts:=[3]string{"ud2","add eax, 0x1","ret"}
    pieces:=[3]int{0,1,1}
    offsets:=[3]int{0,0,3}
    lines:=[3]int{0x1000,0x3000,0x3003}
    for instruction,i in out.instructions {
        testing.expect_value(t,instruction.text,texts[i])
        testing.expect_value(t,instruction.piece,pieces[i])
        testing.expect_value(t,instruction.offset,offsets[i])
        testing.expect_value(t,instruction.samples,1)
        testing.expect_value(t,instruction.line,lines[i])
    }
    hot,_:=profile_instructions_out(&c,"f","","",2,symbolize,code_of)
    testing.expect(t,len(hot.instructions)==2 && hot.instructions[0].piece==0 && hot.instructions[1].piece==1,"top keeps the order of the pieces")
}

// The code of a function of this process, as profile.instructions reads it:
// every byte of profile_instructions_out decodes to instructions LLVM wrote,
// end to end.
@(test)
the_code_of_a_function_of_this_process_decodes_end_to_end :: proc(t:^testing.T) {
    when ODIN_OS!=.Windows {return}
    code,begin,ok:=profile_code_of(uintptr(rawptr(profile_instructions_out))+16)
    if !testing.expect(t,ok,"its module has unwind data for it") {return}
    testing.expect(t,begin<=uintptr(rawptr(profile_instructions_out)) && len(code)>64)
    tables,error:=x86.tables_make()
    if !testing.expect(t,error==nil) {return}
    defer x86.tables_destroy(tables)
    at,count:=0,0
    for at<len(code) {
        instruction,decoded:=x86.decode(tables,code[at:],u64(begin)+u64(at))
        if !testing.expectf(t,decoded && instruction.mnemonic!="(bad)","an instruction at +%d: % x",at,code[at:min(at+8,len(code))]) {return}
        at+=instruction.length
        count+=1
    }
    testing.expect_value(t,at,len(code))
    testing.expect(t,count>16)
}

// What is ignored leaves its own time out of the frame the shares divide and
// out of the lists, and every answer says what it left out.
@(test)
what_is_ignored_leaves_its_own_time_out_of_the_totals :: proc(t:^testing.T) {
    s:Session
    defer for &c in s.profiles.captures {profile_capture_free(&c)}
    before,after:=&s.profiles.captures[0],&s.profiles.captures[1]
    if !testing.expect(t,capture_fixture(before,1,12)) {return}
    if !testing.expect(t,capture_fixture(after,2,4)) {return}
    plain:=profile_summary(before,8)
    testing.expect_value(t,len(plain.ignored),0)
    testing.expect_value(t,plain.zones[0].share,profile_ms(7/f64(plain.frame.mean_ms)))

    testing.expect(t,profile_ignore(&s.profiles,"pacing",true) && profile_ignore(&s.profiles,"b",true))
    names:=profile_ignored_names(&s.profiles)
    summary:=profile_summary(before,8,ignored=names)
    for z in summary.zones {testing.expectf(t,z.name!="b","b is ignored, yet listed")}
    for part in summary.parts {testing.expectf(t,part.name!="pacing","pacing is ignored, yet listed")}
    testing.expect(t,len(summary.ignored)==2 && summary.ignored[0].name=="pacing" && summary.ignored[0].mean_ms==2 && summary.ignored[1].name=="b" && summary.ignored[1].mean_ms==1)
    // The frame itself is what it took: only the shares leave them out.
    testing.expect_value(t,summary.frame.mean_ms,plain.frame.mean_ms)
    whole:=f64(plain.frame.mean_ms)-3
    a:=summary.zones[0]
    testing.expect(t,a.name=="a" && a.share==profile_ms(7/whole) && a.total_share==profile_ms(8/whole))

    detail,error:=profile_zone_detail(before,"a","",1,names)
    testing.expect(t,error=="" && !detail.ignored && detail.share==a.share && detail.total_share==a.total_share)
    detail,error=profile_zone_detail(before,"b","",1,names)
    testing.expect(t,error=="" && detail.ignored)

    x,y:=profile_digest(before),profile_digest(after)
    result:=profile_compare(&x,&y,8,names)
    for z in result.zones {testing.expectf(t,z.name!="b","b is ignored, yet compared")}
    testing.expect(t,len(result.ignored)==2 && result.zones[0].name=="a")

    // Taken back, b counts again; a name past the panel's cut is the name it cuts.
    testing.expect(t,profile_ignore(&s.profiles,"b",false) && !profile_is_ignored(&s.profiles,"b") && profile_is_ignored(&s.profiles,"pacing"))
    long:="a_zone_whose_name_runs_past_what_the_panel_keeps_of_it"
    testing.expect(t,profile_ignore(&s.profiles,long,true) && profile_is_ignored(&s.profiles,long[:PROFILER_NAME]) && s.profiles.ignored_count==2)
    // At most PROFILE_IGNORED at once, and the one past them is refused.
    names_buffer:[PROFILE_IGNORED][4]u8
    for i in 0..<PROFILE_IGNORED-2 {
        names_buffer[i]={'z',u8('a'+i/26),u8('a'+i%26),'x'}
        testing.expect(t,profile_ignore(&s.profiles,string(names_buffer[i][:]),true))
    }
    testing.expect(t,!profile_ignore(&s.profiles,"one more",true) && s.profiles.ignored_count==PROFILE_IGNORED)

    // The method: clear takes all back, include needs a name.
    params:=Api_Profile_Ignore_Params{clear=true}
    copy(params.name[:],"editor")
    profile_answer_expect(t,&s,api_profile_ignore,&params,Api_Profile_Ignore_Params,Api_Profile_Ignore)
    testing.expect(t,s.profiles.ignored_count==1 && profile_is_ignored(&s.profiles,"editor"))
}

// A pass keeps the commands it recorded: a frame answers the sum of its
// passes, and the summary and the panel the most a frame recorded in each.
@(test)
the_passes_of_a_capture_keep_the_commands_they_recorded :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,4)) {return}
    defer profile_capture_free(&c)
    context.allocator=context.temp_allocator
    names:=[]string{"cull","shadows"}
    passes:=[]Profile_Pass_Record{
        {name=0,ns=MS,commands={dispatches=3,pipeline_binds=2,encoders=1},pressure={threads=1024}},
        {name=1,ns=MS,commands={indirect_draws=4,indirect_records=12,pipeline_binds=1,render_passes=2},pressure={registers=40}},
        {name=0,ns=MS,commands={dispatches=5,indirect_dispatches=1,pipeline_binds=1,barriers=4},pressure={threads=512,registers=64}},
    }
    c.pass_names,c.passes=names,passes
    c.frames[0].pass_first,c.frames[0].pass_count,c.frames[0].gpu_measured,c.frames[0].submissions=0,2,true,1
    c.frames[1].pass_first,c.frames[1].pass_count,c.frames[1].gpu_measured,c.frames[1].submissions=2,1,true,2
    Case :: struct {pass:string,most:rhi.Pass_Commands,pressure:rhi.Pipeline_Pressure}
    cases:=[]Case{
        {"cull",{dispatches=5,indirect_dispatches=1,pipeline_binds=2,barriers=4,encoders=1},{registers=64,threads=512}},
        {"shadows",{indirect_draws=4,indirect_records=12,pipeline_binds=1,render_passes=2},{registers=40}},
    }
    most,pressure:=profile_pass_commands(&c)
    compact:=profile_summary(&c,4)
    detailed:=profile_summary(&c,4,details=true)
    for w,i in cases {
        testing.expect_value(t,most[i],w.most)
        testing.expect_value(t,pressure[i],w.pressure)
        for pass in compact.gpu {if pass.name==w.pass {testing.expect(t,pass.commands=={} && pass.pressure=={})}}
        for pass in detailed.gpu {if pass.name==w.pass {testing.expect_value(t,pass.commands,w.most);testing.expect_value(t,pass.pressure,w.pressure)}}
    }
    // With details the summary has the most a frame recorded over all its
    // passes, and the most command buffers one submitted.
    testing.expect_value(t,detailed.commands,rhi.Pass_Commands{indirect_draws=4,indirect_records=12,dispatches=5,indirect_dispatches=1,pipeline_binds=3,barriers=4,render_passes=2,encoders=1})
    testing.expect_value(t,detailed.command_buffers,2)
    testing.expect(t,compact.commands=={} && compact.command_buffers==0)
    // The analytic bytes the capture kept, in MiB, summed.
    c.traffic=[]gpu.Pass_Traffic{{name="geometry",stage=.Geometry,read=1<<20,written=3<<20},{name="taa",stage=.Custom,read=2<<20}}
    c.traffic_views=1
    traffic:=profile_summary(&c,4,details=true).traffic
    testing.expect(t,traffic.views==1 && traffic.read_mb==3 && traffic.written_mb==3 && len(traffic.passes)==2 && traffic.passes[1].name=="taa" && traffic.passes[1].read_mb==2)
    // A system that lowered its clocks for heat while it recorded says so; one that ran cool or does not say, nothing.
    for state in platform.Thermal_State {
        c.conditions.thermal=state
        profile_read(&c)
        said:=strings.contains(strings.join(c.reading.notes,"\n",context.temp_allocator),"lowers the clocks")
        testing.expectf(t,said==(state>.Nominal),"%v: %v",state,c.reading.notes)
    }
    // A frame lists every pass as it ran, and what the GPU counted of it.
    c.frames[0].counted=true
    c.frames[0].counts.small_triangles[.Grass]=7
    c.frames[0].counts.shadow.small[.Terrain]=3
    frame:=profile_frame_out(&c,0,2,0)
    testing.expect_value(t,frame.commands,rhi.Pass_Commands{indirect_draws=4,indirect_records=12,dispatches=3,pipeline_binds=3,render_passes=2,encoders=1})
    if testing.expect_value(t,len(frame.gpu),2) {
        testing.expect_value(t,frame.gpu[0].name,"cull")
        testing.expect_value(t,frame.gpu[1].name,"shadows")
    }
    testing.expect_value(t,frame.drawn.small_triangles.grass,7)
    testing.expect_value(t,frame.drawn.shadow.small_triangles.terrain,3)
    // A frame that allocated says so, and the summary counts it.
    c.frames[1].allocations,c.frames[1].allocated_bytes=2,96
    testing.expect_value(t,profile_frame_out(&c,1,2,0).allocations,Api_Allocations{2,96})
    testing.expect_value(t,profile_summary(&c,4).allocating_frames,1)
}

@(test)
frames_and_zones_answer_where_a_slow_frame_went :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    // As the API calls them: what they answer lives until the end of the call.
    context.allocator=context.temp_allocator

    frame:=profile_frame_out(&c,1,2,0)
    testing.expect_value(t,frame.index,1)
    testing.expect_value(t,frame.ms,17.0)
    testing.expect_value(t,len(frame.zones),4)
    testing.expect_value(t,frame.hidden_zones,1) // the job, one level deeper than asked
    testing.expect_value(t,frame.zones[1].name,"a")
    testing.expect_value(t,frame.zones[1].start_ms,1.0)
    testing.expect_value(t,frame.zones[1].self_ms,11.0)

    detail,error:=profile_zone_detail(&c,"a","")
    testing.expect_value(t,error,"")
    testing.expect_value(t,detail.thread,"main")
    testing.expect_value(t,detail.calls,2)
    testing.expect_value(t,detail.total.max_ms,12.0)
    testing.expect_value(t,detail.parents[0].name,"editor")
    testing.expect_value(t,detail.children[0].name,"job")
    testing.expect_value(t,detail.worst_frames[0].index,1)

    detail,error=profile_zone_detail(&c,"job","workers")
    testing.expect_value(t,error,"")
    testing.expect_value(t,detail.thread,"workers")
    _,error=profile_zone_detail(&c,"jo","")
    testing.expect(t,strings.contains(error,"job"),"an unknown zone suggests the close names")
    _,error=profile_zone_detail(&c,"a","gpu")
    testing.expect(t,error!="")
}

@(test)
two_captures_compare_zone_by_zone_and_say_when_they_were_measured_apart :: proc(t:^testing.T) {
    before,after,other:Profile_Capture
    if !testing.expect(t,capture_fixture(&before,1,12)) {return}
    defer profile_capture_free(&before)
    if !testing.expect(t,capture_fixture(&after,2,4)) {return}
    defer profile_capture_free(&after)
    if !testing.expect(t,capture_fixture(&other,3,4,"Low")) {return}
    defer profile_capture_free(&other)

    result:=compare_of(&before,&after)
    testing.expect(t,result.comparable,"same conditions")
    testing.expect_value(t,len(result.differences),0)
    testing.expect_value(t,result.zones[0].name,"a")
    testing.expect_value(t,result.zones[0].delta_ms,-4.0) // own time 7 -> 3
    testing.expect_value(t,result.mean_ms.delta,-4.0)
    testing.expect(t,result.mean_ms.delta_pct<0)

    result=compare_of(&after,&other)
    testing.expect(t,!result.comparable,"another preset changes the times by itself")
    testing.expect_value(t,result.differences[0].field,"preset")
    testing.expect(t,len(result.notes)>0)

    before.conditions.ray_tracing,after.conditions.ray_tracing="Hardware","Software"
    result=compare_of(&before,&after)
    testing.expect(t,!result.comparable && len(result.differences)==1 && result.differences[0].field=="ray_tracing","another ray tracer changes the times by itself")
}

// A window paces its frames as the graphics settings say and a headless
// editor paces none; validation inflates both, and frames that draw stand-ins
// for what is being made are not those of the scene. The refusal says how to
// lift each.
@(test)
a_capture_refuses_what_keeps_the_frame_time_from_being_the_cost :: proc(t:^testing.T) {
    testing.expect_value(t,profile_limits({vsync=true}),Profile_Losses{.Vsync})
    testing.expect_value(t,profile_limits({frame_limit=60}),Profile_Losses{.Frame_Limit})
    testing.expect_value(t,profile_limits({headless=true,vsync=true}),Profile_Losses{})
    testing.expect_value(t,profile_limits({headless=true,frame_limit=60}),Profile_Losses{})
    testing.expect_value(t,profile_limits({headless=true,validation=true}),Profile_Losses{.Validation})
    for pending in ([]host.App_Pending{{programs=1},{pipelines=2},{assets=3}}) {
        testing.expect_value(t,profile_limits({headless=true,pending=pending}),Profile_Losses{.Stand_Ins})
    }
    refusal:=profile_refusal({.Vsync,.Frame_Limit,.Validation,.Stand_Ins})
    testing.expect(t,strings.contains(refusal,`"vsync":false`),refusal)
    testing.expect(t,strings.contains(refusal,`"frame_limit":0`),refusal)
    testing.expect(t,strings.contains(refusal,"--validation"),refusal)
    testing.expect(t,strings.contains(refusal,"engine.status"),refusal)
    testing.expect(t,strings.contains(refusal,"allow_limited"),refusal)
    testing.expect_value(t,profile_refusal({}),"")
}

// What was measured with limits anyway says so, and so does a comparison with it.
@(test)
a_capture_measured_with_limits_is_not_comparable :: proc(t:^testing.T) {
    free,limited,other:Profile_Capture
    if !testing.expect(t,capture_fixture(&free,1,4)) {return}
    defer profile_capture_free(&free)
    if !testing.expect(t,capture_fixture(&limited,2,4)) {return}
    defer profile_capture_free(&limited)
    if !testing.expect(t,capture_fixture(&other,3,4)) {return}
    defer profile_capture_free(&other)
    limited.conditions.vsync,other.conditions.vsync=true,true
    profile_read(&limited)

    testing.expect(t,profile_summary(&free,4).comparable)
    testing.expect(t,!profile_summary(&limited,4).comparable)
    other.conditions.vsync=false
    other.lost=1
    profile_read(&other)
    testing.expect(t,!profile_summary(&other,4).comparable)
    testing.expect(t,!compare_of(&free,&other).comparable)
    other.lost=0
    other.conditions.vsync=true
    profile_read(&other)
    // One whose frames drew stand-ins says so in its conditions and its losses.
    free.conditions.pending={pipelines=1}
    profile_read(&free)
    drew:=profile_summary(&free,4)
    testing.expect(t,!drew.comparable && drew.conditions.pending.pipelines==1)
    testing.expect(t,len(drew.losses)==1 && drew.losses[0].code==.Stand_Ins && strings.contains(drew.losses[0].text,"stand-ins"))
    free.conditions.pending={}
    profile_read(&free)
    // Frames a manual editor ran call by call, apart by more than the GPU keeps its clock.
    stepped:Profile_Capture
    if !testing.expect(t,capture_fixture(&stepped,4,4,manual=true)) {return}
    defer profile_capture_free(&stepped)
    testing.expect(t,stepped.cold==0 && profile_summary(&stepped,4).comparable)
    second:=i64(time.Second/time.Nanosecond)
    // Apart from one another, or the first from the frame the API ran before the capture.
    gaps:=[]struct{frame,after:i64}{{frame=second},{after=-second}}
    for gap in gaps {
        stepped.frames[1].start_ns+=gap.frame
        stepped.after_ns+=gap.after
        profile_cold_count(&stepped)
        profile_read(&stepped)
        cold:=profile_summary(&stepped,4)
        testing.expect(t,!compare_of(&stepped,&stepped).comparable)
        testing.expectf(t,stepped.cold==1 && !cold.comparable,"%v: %d cold",gap,stepped.cold)
        testing.expect(t,len(cold.losses)==1 && cold.losses[0].code==.Cold && strings.contains(cold.losses[0].text,"The GPU may have slowed"))
        stepped.frames[1].start_ns-=gap.frame
        stepped.after_ns-=gap.after
    }
    result:=compare_of(&limited,&other)
    testing.expect_value(t,len(result.differences),0)
    testing.expect(t,!result.comparable,"both waited for the display")
    testing.expect(t,strings.contains(strings.join(result.notes,"\n",context.temp_allocator),"allow_limited"))
    testing.expect(t,compare_of(&free,&free).comparable)
}

// What an exporter writes, as text.
@(private="file")
export_text :: proc(c:^Profile_Capture,write:proc(c:^Profile_Capture,w:io.Writer) -> int) -> (text:string,count:int) {
    b:=strings.builder_make(context.temp_allocator)
    count=write(c,strings.to_writer(&b))
    return strings.to_string(b),count
}

// The file profile.export writes, as it writes it, is what the exporter makes.
@(test)
the_export_writes_the_file_as_it_makes_it :: proc(t:^testing.T) {
    s:Session
    defer for &c in s.profiles.captures {profile_capture_free(&c)}
    c:=&s.profiles.captures[0]
    if !testing.expect(t,capture_fixture(c,1,12)) {return}
    folder,_:=os.make_directory_temp("","mirai-export-*",context.temp_allocator)
    defer os.remove_all(folder)
    for format in Profile_Export_Format {
        params:=Api_Profile_Export_Params{id=1,format=format}
        path:=fmt.tprintf("%s/out",folder)
        copy(params.path[:],path)
        method:=api.Method{params_id=Api_Profile_Export_Params,result_id=Api_Profile_Export}
        result:Api_Profile_Export
        call:=api.Call{method=&method,params=&params,result=&result,allocator=context.temp_allocator}
        api_profile_export(&s,&call)
        if !testing.expectf(t,!call.failed,"%v: %s",format,call.error.message) {continue}
        written,_:=os.read_entire_file(path,context.temp_allocator)
        writers:=[Profile_Export_Format]proc(c:^Profile_Capture,w:io.Writer) -> int{.Chrome=profile_trace,.Folded=profile_folded,.Dot=profile_dot}
        text,count:=export_text(c,writers[format])
        testing.expectf(t,string(written)==text && result.bytes==len(text) && result.events==count,"%v: %d bytes written, %d made",format,result.bytes,len(text))
    }
}

@(test)
a_capture_exports_as_a_trace_event_file :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,4)) {return}
    defer profile_capture_free(&c)
    text,events:=export_text(&c,profile_trace)
    // Two thread names, two events per frame and every zone that is not a frame.
    testing.expect_value(t,events,2+2*2+len(c.zones))
    testing.expect(t,strings.contains(text,`"name":"a","ph":"X","pid":1,"tid":0`))
    testing.expect(t,strings.contains(text,`"args":{"name":"worker 1"}`))
    testing.expect(t,strings.has_suffix(text,"]}\n"))
}

// profile.zone follows the zones around and inside one as many levels as asked,
// and each inside names the zone it is right inside.
@(test)
a_zone_answers_the_levels_around_and_inside_it :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    near,error:=profile_zone_detail(&c,"editor","main")
    testing.expect(t,error=="" && len(near.children)==2 && near.children[0].name=="a" && near.children[0].parent=="editor" && near.children[0].depth==1 && near.children[1].name=="b")
    testing.expect_value(t,len(near.parents),0) // a part of the frame: the frame zone bounds the frames and is none
    deep,_:=profile_zone_detail(&c,"editor","main",2)
    testing.expect(t,len(deep.children)==3 && deep.children[2].name=="job" && deep.children[2].parent=="a" && deep.children[2].depth==2 && deep.children[2].total_ms==1)
    job,_:=profile_zone_detail(&c,"job","main",3)
    testing.expect(t,len(job.parents)==2 && job.parents[0].name=="a" && job.parents[0].depth==1 && job.parents[1].name=="editor" && job.parents[1].depth==2 && job.parents[0].calls_per_frame==1)
}

// The call graph of a capture: a box a zone and kind of thread, an arrow a
// zone right inside another, and those that carry little of the frame dotted.
@(test)
a_capture_exports_as_a_call_graph :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    text,nodes:=export_text(&c,profile_dot)
    testing.expect_value(t,nodes,6) // editor, a, b, job, pacing; the job of the worker apart
    testing.expect_value(t,strings.count(text," -> "),3) // editor to a and b, a to job
    testing.expect(t,strings.has_prefix(text,"digraph \"capture 1\" {\n") && strings.has_suffix(text,"}\n"))
    testing.expect(t,strings.contains(text,"subgraph cluster_main {") && strings.contains(text,"subgraph cluster_workers {"))
    testing.expect(t,strings.contains(text,"a\\nself 7.000 ms, total 8.000 ms"),"a takes 7 ms of its own and 8 in all a frame")
    testing.expectf(t,strings.count(text,"style=dotted")==2,"b and the job inside a carry 1 ms a frame each:\n%s",text)
    // What the DOT writes is the graph the Call graph of the profiler draws.
    g:=profile_zone_graph(&c,nil)
    testing.expect(t,len(g.nodes)==6 && len(g.edges)==3)
    testing.expect(t,!g.nodes[0].worker && g.nodes[5].worker,"the zones of the main thread first")
    for n in g.nodes {
        if n.name=="a" && !n.worker {testing.expect(t,abs(n.ms-8)<1e-6 && abs(n.self_ms-7)<1e-6 && n.heat>0)}
    }
    // A name keeps its quotes inside the label.
    c.names[c.zones[0].name]=`say "hi"`
    text,_=export_text(&c,profile_dot)
    testing.expect(t,strings.contains(text,`say \"hi\"`))
}

// A sampled capture exports the functions under the zones: each sample inside
// a zone adds the period under that zone's path, and the zone keeps the rest.
@(test)
a_sampled_capture_exports_its_functions_under_the_zones :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,4)) {return}
    defer profile_capture_free(&c)
    context.allocator=vmem.arena_allocator(&c.arena)
    // Two samples a quarter into the first a of the main thread, one in a worker's job, one in no zone.
    in_a,in_worker:=i64(-1),i64(-1)
    for z in c.zones {
        if z.thread==0 && c.names[z.name]=="a" && in_a<0 {in_a=z.start_ns+z.ns*3/4}
        if z.thread==1 && c.names[z.name]=="job" && in_worker<0 {in_worker=z.start_ns+z.ns/2}
    }
    stack :: proc(frames:..uintptr) -> []uintptr {return slice.clone(frames)}
    c.samples=[]Profile_Stack_Record{
        {ns=in_a,thread=0,frames=stack(0x10,0x20)},
        {ns=in_a+1,thread=0,frames=stack(0x10,0x20)},
        {ns=in_worker,thread=1,frames=stack(0x30)},
        {ns=-5_000_000,thread=0,frames=stack(0x40)},
    }
    c.sampled,c.sample_period_us=true,1000
    symbolize :: proc(address:uintptr,returned:bool) -> (name,file:string,line:int,ok:bool) {
        switch address {
        case 0x10: return "hot","",0,true
        case 0x20: return "caller","",0,true
        case 0x30: return "work;er","",0,true
        }
        return
    }
    b:=strings.builder_make(context.temp_allocator)
    paths:=profile_folded_sampled(&c,strings.to_writer(&b),symbolize)
    text:=strings.to_string(b)
    testing.expect_value(t,paths,8)
    testing.expectf(t,strings.contains(text,"main;editor;a;caller;hot 2000000\n"),"two samples of 1 ms under a, outermost first:\n%s",text)
    testing.expectf(t,strings.contains(text,"main;editor;a 4000000\n"),"a keeps its 6 ms less the 2 its samples took:\n%s",text)
    testing.expectf(t,strings.contains(text,"worker 1;job;work_er 1000000\n") && strings.contains(text,"worker 1;job 3000000\n"),"%s",text)
    testing.expect(t,!strings.contains(text,"0x40"),"a sample in no zone is left out")
    plain,_:=export_text(&c,profile_folded)
    testing.expect(t,strings.contains(plain,"main;editor;a 6000000\n") && !strings.contains(plain,"hot"),"without symbols, the zones alone")
}

@(test)
a_capture_exports_as_folded_stacks :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,4)) {return}
    defer profile_capture_free(&c)
    // Per frame: editor 6 ms holds a 4 ms (holding job 1 ms) and b 1 ms; pacing 2 ms; a worker job 2 ms.
    // Self times summed over the two frames, in ns.
    text,paths:=export_text(&c,profile_folded)
    testing.expect_value(t,paths,6)
    testing.expect_value(t,text,
        "main;editor 2000000\n"+
        "main;editor;a 6000000\n"+
        "main;editor;a;job 2000000\n"+
        "main;editor;b 2000000\n"+
        "main;pacing 4000000\n"+
        "worker 1;job 4000000\n")

    // Without its parent a zone still lands under the outer zone that held it.
    kept:=make([dynamic]Profile_Zone_Record,context.temp_allocator)
    for zone in c.zones {
        if c.names[zone.name]!="a" {append(&kept,zone)}
    }
    all:=c.zones
    c.zones=kept[:]
    lost,_:=export_text(&c,profile_folded)
    c.zones=all
    testing.expect(t,strings.contains(lost,"main;editor;?;job 2000000\n"),lost)
    testing.expect(t,!strings.contains(lost,";a"),lost)
}

@(test)
a_manual_editor_leaves_the_wait_between_frames_out :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,4,manual=true)) {return}
    defer profile_capture_free(&c)
    testing.expect_value(t,c.frames[0].between_ns,i64(0))
    testing.expect_value(t,profile_frame_ms(c.frames[0]),9.0)
}

// Frames back to back after the last, or after a pause of after_ms, of ms
// each, the GPU taking gpu_ms (ms when negative).
@(private="file")
frames_add :: proc(samples:^[dynamic]Profile_Sample,count:int,ms:f32,gpu_ms:=f32(-1),after_ms:=f32(0)) {
    end:=len(samples)>0?samples[len(samples)-1].end._nsec:0
    end+=i64(after_ms*f32(MS))
    for _ in 0..<count {
        end+=i64(ms*f32(MS))
        append(samples,Profile_Sample{end={end},ms=ms,gpu_ms=gpu_ms<0?ms:gpu_ms})
    }
}

@(private="file")
tick_after :: proc(samples:[]Profile_Sample,ms:i64) -> time.Tick {return {samples[len(samples)-1].end._nsec+ms*MS}}

// The last frame of a manual editor reads cold unless the frames up to it ran
// back to back until they stopped getting faster; a live editor never does.
@(test)
the_last_frame_of_stepped_calls_reads_cold :: proc(t:^testing.T) {
    stepped,warm:=make([dynamic]Profile_Sample,context.temp_allocator),make([dynamic]Profile_Sample,context.temp_allocator)
    for _ in 0..<20 {frames_add(&stepped,1,4.5,after_ms=600)}
    frames_add(&warm,300,4.5)
    cases:=[]struct{name:string,manual:bool,recent:[]Profile_Sample,cold:bool}{
        {name="no frame ran",manual=true,cold=true},
        {name="one frame per call",manual=true,recent=stepped[:],cold=true},
        {name="frames back to back that settled",manual=true,recent=warm[:],cold=false},
        {name="a live editor",manual=false,recent=stepped[:],cold=false},
    }
    for c in cases {testing.expectf(t,profile_cold(c.manual,c.recent)==c.cold,"%s",c.name)}
}

@(test)
a_capture_records_once_the_frames_that_ran_back_to_back_stop_getting_faster :: proc(t:^testing.T) {
    samples:=make([dynamic]Profile_Sample,context.temp_allocator)
    frames_add(&samples,100,4.5)
    testing.expect(t,!profile_settled(samples[:],tick_after(samples[:],1)),"less than a span ran")

    // A GPU that idled: its clock rises in the middle of the span.
    clear(&samples)
    frames_add(&samples,100,6)
    frames_add(&samples,90,4.5)
    testing.expect(t,!profile_settled(samples[:],tick_after(samples[:],1)),"the later half is faster")
    frames_add(&samples,200,4.5)
    testing.expect(t,profile_settled(samples[:],tick_after(samples[:],1)))
    testing.expect(t,!profile_settled(samples[:],tick_after(samples[:],600)),"no frame ran for longer than the gap")

    // Frames paced to the display that the GPU draws faster as its clock rises.
    clear(&samples)
    frames_add(&samples,30,16.7,9)
    frames_add(&samples,31,16.7,4.5)
    testing.expect(t,!profile_settled(samples[:],tick_after(samples[:],1)),"the GPU got faster")

    // Frames that get slower are measured as they are.
    clear(&samples)
    frames_add(&samples,120,4.5)
    frames_add(&samples,120,6)
    testing.expect(t,profile_settled(samples[:],tick_after(samples[:],1)))

    // Those before a pause do not count.
    clear(&samples)
    frames_add(&samples,300,4.5)
    frames_add(&samples,50,4.5,after_ms=600)
    testing.expect(t,!profile_settled(samples[:],tick_after(samples[:],1)),"a pause cut the frames")

    // Frames faster than PROFILE_RECENT fill the span settle on all of them.
    clear(&samples)
    frames_add(&samples,PROFILE_RECENT,0.5)
    testing.expect(t,profile_settled(samples[:],tick_after(samples[:],1)))
}

// A capture waits for the probe volume to gather the light of a world shown
// anew, and never for ever: where lights move it stops after PROFILE_GI_STEADY.
@(test)
a_capture_waits_for_the_indirect_light_and_never_for_ever :: proc(t:^testing.T) {
    // The renderer warms for the first warm frames and gathers for busy in all; flicker: every third later frame too.
    cases:=[?]struct {name:string,warm,busy:int,flicker:bool,frames:int,settled:bool}{
        {"quiet",0,0,false,PROFILE_GI_QUIET-1,true},
        {"a world shown anew at the least budget",1024,1030,false,1030+PROFILE_GI_QUIET-1,true},
        {"lights that move",0,max(int),false,PROFILE_GI_STEADY-1,false},
        {"lights that move after the warm-up",500,max(int),false,500+PROFILE_GI_STEADY-1,false},
        {"work that comes and goes",0,0,true,3*(PROFILE_GI_STEADY-1),false},
        {"a warm-up that never ends",max(int),max(int),false,PROFILE_GI_MAX,false},
    }
    for c in cases {
        w:Profile_Gi_Wait
        ran:=0
        for ran<=2*PROFILE_GI_MAX && profile_gi_next(&w,ran<c.busy || c.flicker && ran%3==0,ran<c.warm) {ran+=1}
        testing.expectf(t,ran==c.frames && w.frames==ran && (w.quiet>=PROFILE_GI_QUIET)==c.settled,"%s: %d frames, %v",c.name,ran,w)
    }
}

// The clock of the GPU stays with the capture when it is read, is answered with
// it, and a performance state below that of a GPU that draws is said.
@(test)
a_capture_answers_the_clock_of_the_gpu :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    cases:=[?]struct {clock:workspace.Gpu_Clock,said:bool}{{{},false},{{2625,0},false},{{2500,2},false},{{810,5},true},{{1800,-1},false}}
    for k in cases {
        c:Profile_Capture
        if !testing.expect(t,capture_fixture(&c,1,4)) {return}
        defer profile_capture_free(&c)
        c.reading.clock=k.clock
        profile_read(&c)
        summary:=profile_summary(&c,4)
        testing.expect_value(t,summary.gpu_clock,k.clock)
        testing.expectf(t,strings.contains(strings.join(summary.notes,"\n"),"below its clock")==k.said,"%v: %v",k.clock,summary.notes)
        text,_:=serial.text_encode(summary,.Line,sparse=true)
        testing.expectf(t,strings.contains(string(text),`"gpu_clock"`)==(k.clock.mhz>0),"%v",k.clock)
    }
}

@(private="file")
profile_answer_expect :: proc(t:^testing.T,s:^Session,run:Api_Handler,params:rawptr,params_id,shape:typeid,loc:=#caller_location) {
    method:=api.Method{params_id=params_id,result_id=shape}
    result:=make([]u8,type_info_of(shape).size,context.temp_allocator)
    call:=api.Call{method=&method,params=params,result=raw_data(result),allocator=context.temp_allocator}
    run(s,&call)
    testing.expectf(t,!call.failed,"%s",call.error.message,loc=loc)
}

// The profile methods answer of a capture without frames too.
@(test)
the_answers_of_the_profile_methods_have_the_shape_they_declare :: proc(t:^testing.T) {
    s:Session
    defer for &c in s.profiles.captures {profile_capture_free(&c)}
    if !testing.expect(t,capture_fixture(&s.profiles.captures[0],1,4)) {return}
    if !testing.expect(t,capture_fixture(&s.profiles.captures[1],2,12,"Low")) {return}
    empty:=&s.profiles.captures[2]
    if !testing.expect(t,vmem.arena_init_growing(&empty.arena)==nil) {return}
    empty.id,empty.requested,empty.state,empty.conditions=3,5,.Stopped,{optimization="Speed",mode="Edit"}
    profile_read(empty)

    for id in 1..=3 {
        summary:=Api_Profile_Id_Params{id=id,top=12}
        profile_answer_expect(t,&s,api_profile_summary,&summary,Api_Profile_Id_Params,Api_Profile_Summary)
    }
    profile_answer_expect(t,&s,api_profile_list,nil,nil,Api_Profile_List)
    worst:=Api_Profile_Frames_Params{id=2,worst=5,first=-1,count=1,depth=3,min_ms=0.02}
    profile_answer_expect(t,&s,api_profile_frames,&worst,Api_Profile_Frames_Params,Api_Profile_Frames)
    span:=Api_Profile_Frames_Params{id=1,first=0,count=2,depth=1}
    profile_answer_expect(t,&s,api_profile_frames,&span,Api_Profile_Frames_Params,Api_Profile_Frames)
    for thread in ([]string{"main","workers"}) {
        zone:=Api_Profile_Zone_Params{id=2}
        base.text_set(zone.name[:],"job")
        base.text_set(zone.thread[:],thread)
        profile_answer_expect(t,&s,api_profile_zone,&zone,Api_Profile_Zone_Params,Api_Profile_Zone_Detail)
    }
    compare:=Api_Profile_Compare_Params{base=1,id=2,top=12}
    profile_answer_expect(t,&s,api_profile_compare,&compare,Api_Profile_Compare_Params,Api_Profile_Compare)

    // A load still waiting, and one that ended, with what it counted.
    app:host.App
    s.app=&app
    defer host.load_profile_destroy(&app)
    host.load_open(&app,.Play,"scenes/lab.scene")
    host.load_phase_add(&app,.World_Copy,4e6,12)
    host.load_phase_add(&app,.Nav_Tiles,9e6,3)
    host.load_asset_done(&app.load_profile,{1,2},.Mesh,1<<20,2e6,5e6,false)
    host.load_ready(&app,.Play,12)
    host.load_profile_frame(&app,true)
    load:=Api_Profile_Load_Params{top=8}
    profile_answer_expect(t,&s,api_profile_load,&load,Api_Profile_Load_Params,Api_Profile_Loads)
    testing.expect_value(t,app.load_profile.records[.Play].state,host.Load_State.Loading)
    state:=Api_State{manual=true}
    state.step_frame=proc(s:^Session) -> bool {
        host.load_profile_frame(s.app,false)
        return true
    }
    service:=Api{state=&state}
    s.api,s.headless,s.no_gpu=&service,true,true
    load.kind=.Play
    profile_answer_expect(t,&s,api_profile_load,&load,Api_Profile_Load_Params,Api_Profile_Loads)
    testing.expect_value(t,app.load_profile.records[.Play].state,host.Load_State.Done)
}

// A count of a frame answers the meshes and materials that cost something,
// the costliest first and no more than asked for, with a total of every mesh.
@(test)
profile_cost_answers_the_costliest_first :: proc(t:^testing.T) {
    meshes:=[]gpu.Cost_Row{
        {},{instances=1,triangles=10,pixels=5},{instances=2,triangles=4,shadow_triangles=30},
        {instances=1,triangles=2,translucent_fragments=8},
    }
    materials:=[]gpu.Cost_Row{{triangles=10,pixels=5},{},
        {triangles=1,pixels=9},{triangles=30,pixels=5,translucent_fragments=8}}
    out:=profile_cost_answer(nil,{},{frame=7,meshes=meshes,materials=materials},2,context.temp_allocator)
    testing.expect_value(t,out.frame,7)
    testing.expect(t,out.total.instances==4 && out.total.triangles==16 && out.total.shadow_triangles==30 && out.total.pixels==5)
    testing.expect_value(t,out.total.translucent_fragments,8)
    if testing.expect_value(t,len(out.meshes),2) {
        testing.expect(t,out.meshes[0].asset=="mesh 2" && out.meshes[1].asset=="mesh 1")
    }
    if testing.expect_value(t,len(out.materials),2) {
        testing.expect_value(t,out.materials[0].asset,"material row 3")
        testing.expect_value(t,out.materials[1].asset,"material row 2")
        testing.expect_value(t,out.materials[0].translucent_fragments,8)
    }
    all:=profile_cost_answer(nil,{},{meshes=meshes,materials=materials},64,context.temp_allocator)
    testing.expect(t,len(all.meshes)==3 && len(all.materials)==3 && all.materials[2].asset=="the default material")
}

// profile.cost runs frames as the user would: the camera the user flies with
// the pointer goes on flying through them, as it does through engine.step.
@(test)
profile_cost_leaves_the_camera_flying :: proc(t:^testing.T) {
    world:Simulation_Test_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    edits:history.Edits
    selection:history.Selection
    viewport:Viewport
    gui:Editor_Ui
    app:host.App
    s:=Session{info=test_world_info(&world),edit_world=&world,edits=&edits,selection=&selection,viewport=&viewport,gui=&gui,app=&app}
    history.edits_rebase(&edits,edited_world(&s))
    defer history.edits_free(&edits)
    defer delete(selection.entities)
    commands:Api
    if !test_commands_open(t,&s,&commands) {return}
    defer test_commands_close(&s)
    state:=api_state(&s)
    out:serial.Writer
    serial.writer_init(&out)
    defer serial.writer_destroy(&out)
    for name in ([]string{"profile.cost","engine.step"}) {
        viewport.capture,edits.open=.Look,true
        method:=api.method_find(&state.server,name)
        if !testing.expectf(t,method!=nil,"%s is registered",name) {continue}
        base.arena_reset(&state.server.scratch)
        serial.writer_reset(&out)
        api.method_execute(&state.server,method,"{}",&out)
        testing.expectf(t,viewport.capture==.Look,"%s let go of the camera the pointer flies",name)
    }
    edits.open=false
}

// A mesh made at run time has no file: profile.cost names it by what its
// maker says it is and by the entity that shows it, the nearest one with a
// name over it, and that one by its handle.
@(test)
profile_cost_names_a_generated_mesh_by_what_it_is_and_whose :: proc(t:^testing.T) {
    f:=new(Spatial_Fixture);defer free(f)
    if !spatial_open(t,f) {return}
    defer spatial_close(f)
    positions:=[3]geom.Vec3{{0,0,0},{1,0,0},{0,0,1}}
    indices:=[3]u32{0,1,2}
    chunk,made:=host.assets_mesh_generate(&f.assets,{positions=positions[:],indices=indices[:]},options={no_lods=true,label="terrain chunk"})
    alone,made_alone:=host.assets_mesh_generate(&f.assets,{positions=positions[:],indices=indices[:]},options={no_lods=true})
    if !testing.expect(t,made && made_alone) {return}
    // Without a renderer they have no handle: these stand for theirs.
    f.assets.meshes[f.assets.index[chunk].index].handle=1
    f.assets.meshes[f.assets.index[alone].index].handle=2
    e:=core.create(&f.w.entities)
    core.add(&f.w.meshes,e,erender.Mesh_Renderer{mesh=chunk})
    core.add(&f.w.parents,e,core.Parent{entity=f.lid})
    w:=test_world_ref(&f.w)
    test_world_settle(&f.w)
    rows:=[]gpu.Cost_Row{{},{instances=1,triangles=4},{instances=1,triangles=2}}
    out:=profile_cost_answer(&f.assets,w,{meshes=rows},8,context.temp_allocator)
    if !testing.expect_value(t,len(out.meshes),2) {return}
    testing.expect_value(t,out.meshes[0].asset,fmt.tprintf("terrain chunk of Crate/Lid (entity handle 0x%016x)",u64(e)))
    text:[base.ASSET_ID_TEXT]u8
    testing.expect_value(t,out.meshes[1].asset,fmt.tprintf("generated mesh %s, shown by no entity",base.asset_id_format(alone,text[:])))
}

@(private="file")
compare_of :: proc(a,b:^Profile_Capture) -> Api_Profile_Compare {
    x,y:=profile_digest(a),profile_digest(b)
    return profile_compare(&x,&y,8)
}

// A zone of a loop function belongs to whoever declares it: the game, a
// plugin or the engine. A zone of no loop function has no owner, and its
// answer leaves owner out.
@(test)
a_zone_belongs_to_whoever_declares_its_function :: proc(t:^testing.T) {
    Want :: struct {zone:string,owner:Profile_Owner,plugin:string}
    Case :: struct {steps:[]core.Step_Info,wants:[]Want}
    cases:=[]Case{
        {{{name="a",game=true},{name="b",plugin="terrain"}},{{"a",.Game,""},{"b",.Plugin,"terrain"},{"job",{},""}}},
        {{{name="job"}},{{"job",.Engine,""},{"a",{},""}}},
    }
    capture:Profile_Capture
    if !testing.expect(t,capture_fixture(&capture,1,12)) {return}
    defer profile_capture_free(&capture)
    for c in cases {
        for name,i in capture.names {capture.owners[i]=profile_zone_owner(c.steps,name)}
        zones:=profile_summary(&capture,8).zones
        for want in c.wants {
            at:=-1
            for zone,i in zones {if zone.name==want.zone {at=i}}
            if !testing.expectf(t,at>=0,"%s is in the summary",want.zone) {continue}
            zone:=zones[at]
            testing.expectf(t,zone.owner==want.owner && zone.plugin==want.plugin,"%s: %v %q",zone.name,zone.owner,zone.plugin)
            text,encoded:=serial.text_encode(zone,.Line,context.temp_allocator,sparse=true)
            testing.expect(t,encoded)
            testing.expectf(t,strings.contains(string(text),`"owner"`)==(want.owner!=Profile_Owner(0)),"%s: %s",zone.name,text)
        }
    }
}

// profile.compare takes a capture or a baseline to compare against, not
// both, and a baseline only in a project.
@(test)
profile_compare_refuses_two_bases_and_a_baseline_without_project :: proc(t:^testing.T) {
    s:Session
    defer for &c in s.profiles.captures {profile_capture_free(&c)}
    if !testing.expect(t,capture_fixture(&s.profiles.captures[0],1,4)) {return}
    if !testing.expect(t,capture_fixture(&s.profiles.captures[1],2,12)) {return}
    Case :: struct {base:int,has_project:bool,code:int,says:string}
    for c in ([]Case{{1,true,api.INVALID_PARAMS,"one or the other"},{0,false,api.SERVER_ERROR,"Without a project"}}) {
        params:=Api_Profile_Compare_Params{base=c.base,id=2,top=8}
        base.text_set(params.baseline[:],"before")
        s.has_project=c.has_project
        method:=api.Method{params_id=Api_Profile_Compare_Params,result_id=Api_Profile_Compare}
        result:=make([]u8,size_of(Api_Profile_Compare),context.temp_allocator)
        call:=api.Call{method=&method,params=&params,result=raw_data(result),allocator=context.temp_allocator}
        api_profile_compare(&s,&call)
        testing.expectf(t,call.failed && call.error.code==c.code && strings.contains(call.error.message,c.says),"%v: %v",c,call.error)
    }
}

// A baseline keeps what compare reads of a capture: compared after it is
// read again, nothing changed. A file that is not one, or of another format,
// is refused with what to do.
@(test)
a_baseline_keeps_what_compare_reads_and_refuses_another_file :: proc(t:^testing.T) {
    root:=base.test_folder(t,"profile-baseline")
    if root=="" {return}
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    context.allocator=context.temp_allocator
    c.memory,c.sampled=true,true
    c.conditions.samples,c.conditions.frame_only=true,true
    digest:=profile_digest(&c)
    digest.run={engine="abc",project="123",camera={position={9,8,7},fov_deg=30},tick_before=70}
    path,error:=profile_baseline_save(root,"before",digest)
    if !testing.expect_value(t,error,"") {return}
    _,error=profile_baseline_save(root,"../out",digest)
    testing.expect(t,error!="","a name that is not a file name is refused")
    loaded,load_error:=profile_baseline_load(root,"before")
    if !testing.expect_value(t,load_error,"") {return}
    testing.expect_value(t,loaded.run,digest.run)
    testing.expect(t,loaded.memory && loaded.sampled && loaded.conditions.frame_only && loaded.version==PROFILE_BASELINE_VERSION)
    detailed:=digest
    detailed.conditions.frame_only=false
    mismatch:=profile_compare(&loaded,&detailed,8)
    testing.expect(t,!mismatch.comparable && mismatch.verdict==.Invalid && mismatch.mean_ms=={})
    testing.expect(t,len(mismatch.differences)==1 && mismatch.differences[0].field=="frame_only" && mismatch.differences[0].blocking)
    unsampled:=digest
    unsampled.sampled=false
    mismatch=profile_compare(&loaded,&unsampled,8)
    testing.expect(t,!mismatch.comparable && mismatch.verdict==.Invalid && mismatch.mean_ms=={})
    testing.expect(t,len(mismatch.differences)==1 && mismatch.differences[0].field=="samples" &&
                   mismatch.differences[0].blocking)
    // The sampler was requested but could not start on one platform.
    unavailable:=unsampled
    unsampled.conditions.samples=false
    testing.expect(t,!profile_compare(&unavailable,&unsampled,8).comparable)
    unsampled.conditions.frame_only=false
    both:=profile_compare(&loaded,&unsampled,8)
    testing.expect(t,!both.comparable && len(both.differences)==2)
    plain:=digest
    plain.memory=false
    plain.mean_ms*=0.8
    for compared in ([2]Api_Profile_Compare{profile_compare(&loaded,&plain,8),profile_compare(&plain,&digest,8)}) {
        testing.expect(t,!compared.comparable && compared.verdict==.Invalid && compared.mean_ms=={})
        testing.expect(t,len(compared.differences)==1 && compared.differences[0].field=="memory" && compared.differences[0].blocking)
    }
    result:=profile_compare(&loaded,&digest,8)
    testing.expect(t,result.comparable && result.baseline=="before")
    testing.expect_value(t,result.mean_ms.delta,0)
    testing.expect_value(t,len(result.only_in_base)+len(result.only_in_id),0)
    names:=profile_baselines(root)
    testing.expect(t,len(names)==1 && names[0]=="before")

    digest.losses={.Zones_Lost,.Stand_Ins}
    _,save_error:=profile_baseline_save(root,"before",digest)
    testing.expect_value(t,save_error,"")
    incomplete,read_error:=profile_baseline_load(root,"before")
    testing.expect_value(t,read_error,"")
    testing.expect_value(t,incomplete.losses,digest.losses)
    testing.expect(t,!profile_compare(&loaded,&incomplete,8).comparable)
    Case :: struct {text,says:string}
    v:=PROFILE_BASELINE_VERSION
    cases:=[]Case{
        {fmt.tprintf(`{{"version":%d,"frames":2,"mean_ms":5}}`,v-1),"format"},
        {fmt.tprintf(`{{"version":%d,"frames":`,v),"is not a baseline"},
        {fmt.tprintf(`{{"version":%d,"frames":0,"mean_ms":5}}`,v),"is not a baseline"},
        {fmt.tprintf(`{{"version":%d,"frames":2,"mean_ms":-1}}`,v),"is not a baseline"},
        {fmt.tprintf(`{{"version":%d,"frames":2,"mean_ms":5,"zones":[{{"name":"","self_ms":1}}]}}`,v),"is not a baseline"},
        // More frames over the budget than frames, and a loss this editor does not know.
        {fmt.tprintf(`{{"version":%d,"frames":2,"mean_ms":5,"over_budget":3}}`,v),"is not a baseline"},
        {fmt.tprintf(`{{"version":%d,"frames":2,"mean_ms":5,"losses":32768}}`,v),"is not a baseline"},
        {`{"frames":2,"mean_ms":5}`,"is not a baseline"},
        {`{"version":-1,"frames":2,"mean_ms":5}`,"is not a baseline"},
        {fmt.tprintf(`{{"version":%d,"frames":2,"mean_ms":5}}`,v+1),"format"},
        // A later format may rename or drop the fields this one reads.
        {fmt.tprintf(`{{"version":%d,"frames":{{"count":2}},"zones":"elsewhere"}}`,v+1),"format"},
    }
    for kase in cases {
        testing.expect(t,os.write_entire_file(path,transmute([]u8)kase.text)==nil)
        _,refused:=profile_baseline_load(root,"before")
        testing.expectf(t,strings.contains(refused,kase.says) && strings.contains(refused,"profile.save"),"%s: %q",kase.text,refused)
    }
}

// A capture whose frame 1 takes the function a 12 ms, a job nested in it and
// a job of a worker beside it: the reading of the capture names what that
// frame took its time in. A nested zone counts in the innermost alone, and
// what another thread ran in none.
@(test)
a_frame_names_what_it_took_its_time_in :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        a_ms:i64,
        change:proc(c:^Profile_Capture),
        kind:Profile_Cause_Kind,
        zone:string,
        ms,usual_ms:f64,
        outlier,confirmed:bool,
        says:string, // in its evidence
    }
    cases:=[]Case{
        {"the function that took longer",12,nil,.Zone,"a",11,3,true,true,"8.00 over its usual 3.00"},
        {"a worker that ran half a second beside it",12,proc(c:^Profile_Capture) {
            c.frames[1].worker_ns=500*MS
            for &zone in c.zones[profile_main_zones(c):] {zone.ns,zone.self_ns=500*MS,500*MS}
        },.Zone,"a",11,3,true,true,"jobs of other threads do not count"},
        {"frames that cost alike",4,proc(c:^Profile_Capture) {c.frames[0].between_ns=0},.Zone,"a",3,3,false,true,"no outlier"},
        {"a wait for the GPU",12,proc(c:^Profile_Capture) {c.frames[1].wait_ms=10},.Gpu_Wait,"",10,0.5,true,true,"No individual GPU pass"},
        {"a slot wait that grew more than uncovered time",4,proc(c:^Profile_Capture) {
            c.frames[1].between_ns=3*MS
            c.frames[1].wait_ms=2.5
        },.Gpu_Wait,"",2.5,0.5,true,true,"No individual GPU pass"},
        {"a job wait that grew more than uncovered time",4,proc(c:^Profile_Capture) {
            c.frames[1].between_ns=3*MS
            c.frames[1].job_wait_ns=5*MS/2
        },.Job_Wait,"",2.5,0,true,true,"waiting step is unknown"},
        {"a wait for the display",12,proc(c:^Profile_Capture) {c.frames[1].pacing_ns=8*MS},.Pacing,"",8,2,true,true,"not a cost"},
        {"time no zone covers",12,proc(c:^Profile_Capture) {c.frames[1].between_ns=30*MS},.Unknown,"",31,3,true,false,"Nothing says what ran"},
        {"zones lost",12,proc(c:^Profile_Capture) {c.lost=5},.Zone,"a",11,3,true,false,"A hypothesis: 5 zones were lost"},
    }
    for k in cases {
        c:Profile_Capture
        if !testing.expect(t,capture_fixture(&c,1,k.a_ms)) {return}
        defer profile_capture_free(&c)
        if k.change!=nil {
            k.change(&c)
            profile_read(&c)
        }
        cause:=c.reading.cause
        testing.expectf(t,cause.frame==c.reading.worst && cause.kind==k.kind && cause.outlier==k.outlier && cause.confirmed==k.confirmed,"%s: %v",k.name,cause)
        testing.expectf(t,abs(cause.ms-k.ms)<1e-9 && abs(cause.usual_ms-k.usual_ms)<1e-9,"%s: %v ms, usual %v",k.name,cause.ms,cause.usual_ms)
        out:=profile_cause_out(&c,cause)
        testing.expectf(t,out.zone==k.zone && strings.contains(out.evidence,k.says) && out.next!="","%s: %q %q",k.name,out.zone,out.evidence)
        // The wall time of every frame is its work, its waits and what nothing covers; the workers are beside it.
        for _,i in c.frames {
            split:=profile_frame_split(&c,i)
            testing.expectf(t,abs(split.wall-split.work-split.wait-split.unknown)<1e-9 && split.work>=0 && split.wait>=0 && split.unknown>=0,"%s, frame %d: %v",k.name,i,split)
        }
    }
    // Work submitted after a slot wait cannot have caused it.
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    context.allocator=context.temp_allocator
    c.pass_names=[]string{"cull","shadows"}
    c.passes=[]Profile_Pass_Record{{name=0,ns=MS},{name=1,ns=MS},{name=0,ns=2*MS},{name=1,ns=9*MS}}
    c.frames[0].pass_first,c.frames[0].pass_count,c.frames[0].gpu_measured=0,2,true
    c.frames[1].pass_first,c.frames[1].pass_count,c.frames[1].gpu_measured=2,2,true
    c.frames[1].wait_ms=10
    c.frames[1].waits={slot_ns=9*MS,image_ns=MS,submitted=true,submission=1}
    c.frames[1].waited_frame=0
    c.conditions.vsync=true
    for headless in ([]bool{true,false}) {
        c.conditions.headless=headless
        profile_read(&c)
        notes:=strings.join(c.reading.notes,"\n",context.temp_allocator)
        testing.expectf(t,strings.contains(notes,"frame slot or image") && strings.contains(notes,"VSync may contribute")==!headless,"%s",notes)
    }
    out:=profile_cause_out(&c,c.reading.cause)
    testing.expectf(t,out.code==.Gpu_Wait && out.zone=="" && strings.contains(out.evidence,"from frame 0") && strings.contains(out.evidence,"Image acquisition"),"%v",out)
}

// The frames over a budget and the longest run of consecutive ones; a budget
// that is none is that of 60 frames a second.
@(test)
the_frames_over_a_budget_and_their_longest_block :: proc(t:^testing.T) {
    c:Profile_Capture
    ms:=[]i64{10,20,20,10,30,10,18,18,18}
    frames:=make([]Profile_Frame_Record,len(ms),context.temp_allocator)
    for &f,i in frames {f.ns=ms[i]*MS}
    c.frames=frames
    nan:=f32(0)
    nan/=nan
    Case :: struct {budget:f32,over,first,count:int,block_ms:f64}
    cases:=[]Case{
        {PROFILE_BUDGET_MS,6,6,3,54},
        {25,1,4,1,30},
        {100,0,-1,0,0},
        {0,6,6,3,54},
        {-5,6,6,3,54},
        {nan,6,6,3,54},
    }
    for k in cases {
        over:=profile_over(&c,k.budget)
        testing.expectf(t,over.frames==k.over && over.block_first==k.first && over.block_frames==k.count && abs(over.block_ms-k.block_ms)<1e-9 && over.budget_ms>0,"%v: %v",k,over)
    }
    c.frames=nil
    testing.expect_value(t,profile_over(&c,PROFILE_BUDGET_MS),base.Profile_Over{budget_ms=f64(f32(PROFILE_BUDGET_MS)),block_first=-1})
}

// A capture that lacks something, or was measured under what keeps its times
// from being a cost, says which, is not comparable, and a comparison with it
// gives no change in time.
@(test)
a_capture_that_lacks_something_says_what_and_compares_with_none :: proc(t:^testing.T) {
    whole:Profile_Capture
    if !testing.expect(t,capture_fixture(&whole,1,4)) {return}
    defer profile_capture_free(&whole)
    Case :: struct {loss:Profile_Loss,change:proc(c:^Profile_Capture),says:string}
    cases:=[]Case{
        {.No_Frames,proc(c:^Profile_Capture) {c.frames,c.zones=nil,nil},"No frame was recorded"},
        {.Stopped,proc(c:^Profile_Capture) {c.state=.Stopped},"Stopped after 2 of 2"},
        {.Zones_Lost,proc(c:^Profile_Capture) {c.lost=62885},"62885 zones were lost"},
        {.Gpu_Unmeasured,proc(c:^Profile_Capture) {c.conditions.backend="Vulkan"},"1 drawn frames lack GPU times"},
        {.Cold,proc(c:^Profile_Capture) {c.cold=1},"The GPU may have slowed"},
        {.Vsync,proc(c:^Profile_Capture) {c.conditions.vsync=true},`"vsync":false`},
        {.Frame_Limit,proc(c:^Profile_Capture) {c.conditions.frame_limit=60},`"frame_limit":0`},
        {.Validation,proc(c:^Profile_Capture) {c.conditions.validation=true},"--validation"},
        {.Asset_Error,proc(c:^Profile_Capture) {c.asset_problem="1 invalid asset. prop.mesh"},"prop.mesh"},
        {.Stand_Ins,proc(c:^Profile_Capture) {c.conditions.pending={assets=2}},"stand-ins"},
    }
    for k in cases {
        c:Profile_Capture
        if !testing.expect(t,capture_fixture(&c,2,12)) {return}
        defer profile_capture_free(&c)
        k.change(&c)
        profile_read(&c)
        summary:=profile_summary(&c,4)
        testing.expectf(t,c.reading.losses==Profile_Losses{k.loss} && !summary.comparable,"%v: %v",k.loss,c.reading.losses)
        testing.expectf(t,len(summary.losses)==1 && summary.losses[0].code==k.loss && strings.contains(summary.losses[0].text,k.says),"%v: %v",k.loss,summary.losses)
        // Against it, and it against another: the losses and no change.
        for result,side in ([2]Api_Profile_Compare{compare_of(&whole,&c),compare_of(&c,&whole)}) {
            testing.expectf(t,!result.comparable && result.verdict==.Invalid && result.mean_ms=={} && result.max_ms=={} && len(result.zones)==0 && len(result.gpu)==0,"%v: %v",k.loss,result)
            testing.expectf(t,len(result.losses)==1 && result.losses[0].code==k.loss && result.losses[0].capture==(side==0?"id":"base"),"%v: %v",k.loss,result.losses)
            testing.expectf(t,strings.contains(strings.join(result.notes,"\n",context.temp_allocator),"No change in time"),"%v: %v",k.loss,result.notes)
        }
    }
}

// Improvements count only when neither the mean nor any hitch measure gets worse.
@(test)
a_comparison_says_a_saving_only_when_no_hitch_is_worse :: proc(t:^testing.T) {
    digest :: proc(mean,p99,worst,block:f64,over:=0) -> Profile_Digest {
        return {frames=1000,mean_ms=mean,p95_ms=mean,p99_ms=p99,max_ms=worst,block_ms=block,
                cpu_ms=mean,gpu_ms=mean,over_budget=over}
    }
    Case :: struct {name:string,base,id:Profile_Digest,verdict:Profile_Verdict}
    cases:=[]Case{
        {"shorter, hitches alike",digest(10,12,14,0),digest(8,12,14,0),.Saving},
        {"shorter and no hitch longer",digest(10,12,20,40),digest(8,11,15,0),.Saving},
        {"shorter with a worse worst frame",digest(10,12,14,0),digest(8,12,40,40),.Mixed},
        {"shorter with a worse worst frame within the budget",digest(10,12,13,0),digest(8,12,16,0),.Saving},
        {"shorter with a longer block",digest(10,18,20,40),digest(8,18,20,90),.Mixed},
        {"shorter with more isolated hitches",digest(10,12,20,20,1),digest(9.5,12,20,20,5),.Mixed},
        {"the only hitch is gone",digest(10,12,40,40,1),digest(9.97,12,12,0),.Saving},
        {"fewer hitches alone",digest(10,12,20,20,5),digest(10,12,20,20,1),.Saving},
        {"one more over budget",digest(10,20,20,20,99),digest(10,20,20,20,100),.Regression},
        {"shorter block alone",digest(10,12,20,40,2),digest(10,12,20,20,2),.Saving},
        {"more but shorter",digest(10,12,40,40,1),digest(10,12,20,20,2),.Mixed},
        {"longer",digest(10,12,14,0),digest(12,12,14,0),.Regression},
        {"alike with a worse p99",digest(10,12,14,0),digest(10,17,14,0),.Regression},
        {"within the noise",digest(10,12,14,0),digest(10.2,12.2,13.8,0),.Unchanged},
    }
    for k in cases {
        base,id:=k.base,k.id
        result:=profile_compare(&base,&id,4)
        testing.expectf(t,result.comparable && result.verdict==k.verdict,"%s: %v",k.name,result.verdict)
        notes:=strings.join(result.notes,"\n",context.temp_allocator)
        testing.expectf(t,(k.verdict==.Mixed)==strings.contains(notes,"no saving") && (k.verdict!=.Unchanged)==strings.contains(notes,"one capture a side"),"%s: %v",k.name,result.notes)
    }
    a,b:=digest(10,12,20,20,2),digest(9,12,20,20,1)
    b.frames=a.frames/2
    for result in ([2]Api_Profile_Compare{profile_compare(&a,&b,4),profile_compare(&b,&a,4)}) {
        testing.expect(t,!result.comparable && result.verdict==.Invalid)
        testing.expect(t,result.mean_ms=={} && result.over_budget=={} && result.longest_block_ms=={})
        testing.expect(t,len(result.differences)==1 && result.differences[0].field=="frames" &&
                       result.differences[0].blocking)
    }
}

// What a recorder or a file can hand over that is no time: the reading stays
// in its bounds and names no cause it cannot.
@(test)
a_reading_of_hostile_frames_stays_in_bounds :: proc(t:^testing.T) {
    nan:=f32(0)
    nan/=nan
    Case :: struct {name:string,change:proc(c:^Profile_Capture,nan:f32)}
    cases:=[]Case{
        {"a wait that is no number",proc(c:^Profile_Capture,nan:f32) {c.frames[1].wait_ms=nan}},
        {"a negative wait",proc(c:^Profile_Capture,nan:f32) {c.frames[0].wait_ms=-40}},
        {"a wait longer than the frame",proc(c:^Profile_Capture,nan:f32) {c.frames[1].wait_ms=1e30}},
        {"a pacing longer than the frame",proc(c:^Profile_Capture,nan:f32) {c.frames[1].pacing_ns=900*MS}},
        {"zones longer than their frame",proc(c:^Profile_Capture,nan:f32) {for &zone in c.zones {zone.ns,zone.self_ns=5000*MS,5000*MS}}},
        {"frames without their own zone",proc(c:^Profile_Capture,nan:f32) {for &f in c.frames {f.ns,f.between_ns=0,0}}},
        {"no zone at all",proc(c:^Profile_Capture,nan:f32) {
            c.zones,c.names=nil,nil
            for &f in c.frames {f.zone_first,f.zone_count=0,0}
        }},
        {"no frame",proc(c:^Profile_Capture,nan:f32) {c.frames,c.zones=nil,nil}},
    }
    for k in cases {
        c:Profile_Capture
        if !testing.expect(t,capture_fixture(&c,1,12)) {return}
        defer profile_capture_free(&c)
        k.change(&c,nan)
        profile_read(&c)
        r:=&c.reading
        testing.expectf(t,r.worst>=-1 && r.worst<len(c.frames) && (r.worst<0)==(len(c.frames)==0) && r.cause.frame==r.worst,"%s: worst %d, cause %v",k.name,r.worst,r.cause)
        for _,i in c.frames {
            split:=profile_frame_split(&c,i)
            cause:=profile_frame_cause(&c,i)
            testing.expectf(t,abs(split.wall-split.work-split.wait-split.unknown)<=1e-9*max(split.wall,1) && split.work>=0 && split.wait>=0 && split.unknown>=0,"%s, frame %d: %v",k.name,i,split)
            testing.expectf(t,cause.ms>=0 && cause.usual_ms>=0 && (cause.kind!=.Zone || (cause.name>=0 && cause.name<len(c.names))),"%s, frame %d: %v",k.name,i,cause)
        }
        // The answers of a capture read so have their shape.
        context.allocator=context.temp_allocator
        summary:=profile_summary(&c,4)
        _,encoded:=serial.text_encode(summary,.Line,context.temp_allocator,sparse=true)
        testing.expectf(t,encoded && summary.frame.over_budget<=len(c.frames),"%s",k.name)
    }
    // A frame the capture does not have has no cause, and no text.
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    for index in ([]int{-1,2,max(int),min(int)}) {
        cause:=profile_frame_cause(&c,index)
        evidence,next:=profile_cause_text(&c,cause)
        testing.expectf(t,cause.kind==.None && cause.frame==-1 && evidence=="" && next=="","%d: %v",index,cause)
    }
}

@(test)
a_wait_is_never_self_work_even_below_the_frame_bound_threshold :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    app:=new(host.App)
    app.info=new(core.World_Info)
    app.info.steps={{name="physics_step",plugin="physics"}}
    for counter in ([]bool{true,false}) {
        c:=Profile_Capture{id=7,state=.Done,requested=2}
        if !testing.expect(t,vmem.arena_init_growing(&c.arena)==nil) {return}
        defer profile_capture_free(&c)
        frames:=[]host.Profile_Frame{{number=1},{number=2}}
        zones:=make([dynamic]base.Profile_Zone)
        for &frame,i in frames {
            start:=i64(i)*12*MS
            d:=12*MS
            if counter && i==1 {
                z:=zone_at("jobs.wait",frame.number,0,2,start,10*MS)
                z.own.tag=transmute(u64)host.Profile_Origin{.Simulation,1}
                append(&zones,z)
                d+=z.duration
            }
            append(&zones,zone_at("physics_step",frame.number,0,1,start,d))
            if !counter && i==1 {
                frame.waits={slot_ns=MS,image_ns=3500000,submitted=true}
                frame.render_wait_ms=rhi.waits_ms(frame.waits)
                append(&zones,zone_at("frame begin",frame.number,0,1,start+d,400000),
                    zone_at("frame begin",frame.number,0,1,start+d+400000,4600000),
                    zone_at("other",frame.number,0,1,start+d+5*MS,3*MS))
                d=20*MS
            }
            append(&zones,zone_at("frame",frame.number,0,0,start,d))
        }
        {
            context.allocator=vmem.arena_allocator(&c.arena)
            profile_build(&c,{frames=frames,zones=zones[:],threads=1,complete=true},app)
        }
        out:=profile_frame_out(&c,1,4,0)
        if counter {
            testing.expect(t,out.bound==.Jobs && out.cause.code==.Job_Wait && out.cause.ms==10)
            testing.expect(t,out.cause.zone=="physics_step" && out.cause.plugin=="physics")
            testing.expect(t,strings.contains(out.cause.evidence,"10.00 ms in physics_step"))
        } else {
            testing.expect(t,out.bound==.Cpu && out.cause.code==.Gpu_Wait && out.cause.ms==4.5)
        }
        for z in c.zones {
            if c.names[z.name]=="jobs.wait" {testing.expect_value(t,z.self_ns,i64(0))}
            if c.names[z.name]=="frame begin" {testing.expect_value(t,z.self_ns,i64(100000) if z.ns==4600000 else z.ns)}
        }
    }
}

@(test)
large_late_simulation_allocations_stay_visible_after_a_busy_first_frame :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    c:=Profile_Capture{id=1,state=.Done,requested=2}
    if !testing.expect(t,vmem.arena_init_growing(&c.arena)==nil) {return}
    defer profile_capture_free(&c)
    zones:=make([dynamic]base.Profile_Zone)
    for i in 0..<13 {
        z:=zone_at("work",1 if i<12 else 2,0,1,i64(i)*MS,MS)
        z.own={allocations=1,allocated_bytes=32 if i<12 else 1<<20,
            tag=transmute(u64)host.Profile_Origin{.Load if i<12 else .Simulation,0}}
        append(&zones,z)
    }
    {
        context.allocator=vmem.arena_allocator(&c.arena)
        profile_build(&c,{frames={{number=1},{number=2}},zones=zones[:],threads=1,complete=true},nil)
    }
    summary:=profile_summary(&c,5)
    if !testing.expect_value(t,len(summary.allocation_sources),5) {return}
    first:=summary.allocation_sources[0]
    testing.expect(t,first.frame==1 && first.activity==.Simulation && first.bytes==1<<20)
    testing.expect(t,summary.hidden_allocation_sources==8 && len(c.frames[0].sources)==12)
    testing.expect_value(t,c.frames[1].sources[0],first)
}

@(test)
profile_summary_slims_default_payload_and_always_exposes_gpu_memory :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,4,manual=true)) {return}
    defer profile_capture_free(&c)
    c.conditions.headless=true
    c.warmup=12
    c.pass_names=[]string{"cull"}
    c.passes=[]Profile_Pass_Record{{name=0,ns=MS,commands={dispatches=4,pipeline_binds=2}}}
    c.frames[0].pass_first,c.frames[0].pass_count,c.frames[0].gpu_measured=0,1,true
    c.frames[0].latency_ms=2.5 // non-zero latency with images==0 must still omit presentation
    c.largest_sources=make([]Profile_Allocation,7,context.temp_allocator)
    for &s,i in c.largest_sources {s={frame=0,operation="alloc",bytes=u64(1000-i*10)}}
    c.source_count=7
    profile_read(&c)

    app:=new(host.App,context.temp_allocator)
    renderer:=new(gpu.Renderer,context.temp_allocator)
    renderer.stats.host_memory=4
    app.renderer=renderer

    // Default slim summary (top=8, details=false):
    // - parts omit 0 ms rows ("between" is 0 in manual mode)
    // - presentation is omitted when images==0
    // - per-pass commands omitted unless details=true
    // - allocation_sources capped to 5 even when top=8
    // - boilerplate notes dropped while non-obvious warnings stay
    // - gpu_memory is always populated even when memory=false
    slim:=profile_summary(&c,PROFILE_SUMMARY_TOP,app=app)
    testing.expect_value(t,slim.gpu_memory.host_memory,4)
    testing.expect_value(t,len(slim.allocation_sources),PROFILE_SUMMARY_ALLOC_CAP)
    testing.expect_value(t,slim.hidden_allocation_sources,2)
    for part in slim.parts {
        testing.expectf(t,part.name!="between" && (part.mean_ms>0 || part.p95_ms>0 || part.max_ms>0),"0 ms part %s should be omitted",part.name)
    }
    testing.expect_value(t,slim.presentation,Api_Profile_Presentation{})
    if testing.expect_value(t,len(slim.gpu),1) {
        testing.expect_value(t,slim.gpu[0].commands,rhi.Pass_Commands{})
    }
    for note in slim.notes {
        testing.expectf(t,!strings.has_prefix(note,"Headless: ") && !strings.has_prefix(note,"Manual editor: ") &&
            !strings.has_prefix(note,"No GPU: ") && !strings.has_suffix(note,"until their times settled"),"boilerplate note kept: %s",note)
    }
    has_few_frames:=false
    for note in slim.notes {if strings.contains(note,"Fewer than 30 frames") {has_few_frames=true}}
    testing.expect(t,has_few_frames,"non-obvious warning must be kept")
    text,encoded:=serial.text_encode(slim,.Line,context.temp_allocator,sparse=true)
    testing.expect(t,encoded)
    json_text:=string(text)
    testing.expect(t,!strings.contains(json_text,`"presentation"`),json_text)
    testing.expect(t,!strings.contains(json_text,`"commands"`),json_text)
    testing.expect(t,strings.contains(json_text,`"gpu_memory"`),json_text)
    testing.expect(t,strings.contains(json_text,`"host_memory": 4`),json_text)

    // With details=true and presented images > 0: commands, presentation, and uncapped allocation_sources appear.
    c.frames[0].presented=1
    detailed:=profile_summary(&c,PROFILE_SUMMARY_TOP,details=true,app=app)
    testing.expect_value(t,len(detailed.allocation_sources),7)
    testing.expect_value(t,detailed.hidden_allocation_sources,0)
    testing.expect_value(t,detailed.presentation.images,1)
    if testing.expect_value(t,len(detailed.gpu),1) {
        testing.expect_value(t,detailed.gpu[0].commands,rhi.Pass_Commands{dispatches=4,pipeline_binds=2})
    }
}

@(test)
profile_memory_snapshots_diff_all_groups_and_tracked_sites :: proc(t:^testing.T) {
    app:host.App
    s:=Session{app=&app}
    method:=api.Method{params_id=Api_Profile_Gpu_Memory_Params,result_id=Api_Profile_Gpu_Memory}
    params:=Api_Profile_Gpu_Memory_Params{baseline="diff",top=1}
    result:Api_Profile_Gpu_Memory
    call:=api.Call{method=&method,params=&params,result=&result,allocator=context.temp_allocator}
    api_profile_gpu_memory(&s,&call)
    testing.expect(t,call.failed && strings.contains(call.error.message,"No memory baseline"))

    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    app.counter.inner=mem.tracking_allocator(&tracker)
    defer profiles_destroy(&s)
    old:=rhi.Memory_Report{driver_bytes=1000,held_bytes=800,resource_bytes=600,groups={
        {kind=.Buffer,name="same",bytes=300},{kind=.Texture,name="same",bytes=200},
        {kind=.Accel,name="gone",bytes=90},{name="unchanged",bytes=10},
        {kind=.Buffer,name="staging",host_bytes=50},{kind=.Buffer,name="upload",host_bytes=80},
    }}
    now:=rhi.Memory_Report{driver_bytes=1050,held_bytes=700,resource_bytes=570,groups={
        {kind=.Buffer,name="same",bytes=200},{kind=.Texture,name="same",bytes=340},
        {kind=.Buffer,name="new",bytes=20},{name="unchanged",bytes=10},
        {kind=.Buffer,name="staging",host_bytes=60},{kind=.Buffer,name="upload",host_bytes=40},
    }}
    s.profiles.baseline=profile_snapshot(&s,&old,3)
    data:=make([]u8,123,app.counter.inner)
    defer delete(data,app.counter.inner)
    current:=profile_snapshot(&s,&now,1)
    defer profile_snapshot_free(current)
    if !testing.expect(t,current!=nil && s.profiles.baseline!=nil) {return}
    profile_memory_diff(&result,s.profiles.baseline,current,4,context.temp_allocator)
    testing.expect_value(t,result.delta_driver_bytes,i64(50))
    testing.expect_value(t,result.delta_held_bytes,i64(-100))
    testing.expect_value(t,result.delta_resource_bytes,i64(-30))
    testing.expect_value(t,result.delta_host_memory,-2)
    testing.expect(t,current.cpu_source=="tracked_live" && result.cpu_comparable)
    testing.expect_value(t,result.delta_cpu_bytes,i64(123))
    testing.expect(t,len(result.cpu_growth)==1 && result.cpu_growth[0].delta_bytes==123 &&
        strings.contains(result.cpu_growth[0].site,"profile_test.odin"))
    if !testing.expect(t,len(result.growing)==3 && len(result.shrinking)==3) {return}
    testing.expect_value(t,result.growing[0],Api_Profile_Memory_Change{"same",.Texture,140})
    testing.expect_value(t,result.growing[1],Api_Profile_Memory_Change{"new",.Buffer,20})
    testing.expect_value(t,result.growing[2],Api_Profile_Memory_Change{"staging",.Buffer,10})
    testing.expect_value(t,result.shrinking[0],Api_Profile_Memory_Change{"same",.Buffer,-100})
    testing.expect_value(t,result.shrinking[1],Api_Profile_Memory_Change{"gone",.Accel,-90})
    testing.expect_value(t,result.shrinking[2],Api_Profile_Memory_Change{"upload",.Buffer,-40})
    profile_memory_diff(&result,s.profiles.baseline,current,1,context.temp_allocator)
    testing.expect(t,len(result.growing)==1 && len(result.shrinking)==1)
}

@(test)
profile_memory_compares_only_matching_cpu_measures_per_frame :: proc(t:^testing.T) {
    app:host.App
    s:=Session{app=&app}
    report:=rhi.Memory_Report{driver_bytes=100,group_count=1,groups={{name="mesh",bytes=40}}}
    method:=api.Method{params_id=Api_Profile_Gpu_Memory_Params,result_id=Api_Profile_Gpu_Memory}
    params:=Api_Profile_Gpu_Memory_Params{top=1,baseline="save"}
    result:Api_Profile_Gpu_Memory
    call:=api.Call{method=&method,params=&params,result=&result,allocator=context.temp_allocator}
    capture:=&s.profiles.captures[0]
    capture.id,capture.state=1,.Done
    frames:=make([]Profile_Frame_Record,120,context.temp_allocator)
    for &frame in frames {frame.sources={{operation="load",bytes=24},{operation="load",bytes=8}}}
    capture.frames=frames[:30]
    profile_memory_report(&s,&call,&report,0)
    defer profile_snapshot_free(s.profiles.baseline)
    if !testing.expect(t,!call.failed && s.profiles.baseline!=nil,call.error.message) {return}
    testing.expect_value(t,result.cpu_source,"profile.capture_per_frame")
    testing.expect_value(t,result.cpu_bytes,i64(32))
    capture.frames=frames
    params.baseline="diff"
    profile_memory_report(&s,&call,&report,0)
    testing.expect(t,result.cpu_comparable && result.cpu_bytes==32 && result.delta_cpu_bytes==0)
    testing.expect_value(t,len(result.cpu_growth),0)

    for source in ([]string{"tracked_live","unavailable"}) {
        s.profiles.baseline.cpu_source=source
        s.profiles.baseline.cpu_bytes=0
        clear(&s.profiles.baseline.cpu)
        profile_memory_report(&s,&call,&report,0)
        testing.expect(t,!result.cpu_comparable && result.delta_cpu_bytes==0 && len(result.cpu_growth)==0)
        text,ok:=serial.text_encode(result,.Line,context.temp_allocator,sparse=true)
        testing.expect(t,ok && api.json_member(string(text),"delta_cpu_bytes")=="" &&
            api.json_member(string(text),"cpu_growth")=="",string(text))
    }
    capture.frames=nil
    profile_memory_report(&s,&call,&report,0)
    testing.expect(t,result.cpu_source=="unavailable" && !result.cpu_comparable)

    params.baseline=""
    profile_memory_report(&s,&call,&report,0)
    text,ok:=serial.text_encode(result,.Line,context.temp_allocator,sparse=true)
    if !testing.expect(t,ok && api.json_member(string(text),"driver_bytes")=="100",string(text)) {return}
    for field in ([]string{"baseline","delta_driver_bytes","delta_held_bytes","delta_resource_bytes",
        "delta_host_memory","growing","shrinking","cpu_source","cpu_comparable","cpu_bytes",
        "delta_cpu_bytes","cpu_growth"}) {
        testing.expect_value(t,api.json_member(string(text),field),"")
    }
}

// A reload of the code after a capture began: its addresses may hold other
// code, so its samples are not named.
@(test)
a_capture_begun_before_a_reload_is_not_named :: proc(t:^testing.T) {
    s:=new(Session)
    defer free(s)
    c:Profile_Capture
    c.run.library_generation=s.library_generation
    testing.expect(t,!profile_code_reloaded(s,&c))
    s.library_generation+=1
    testing.expect(t,profile_code_reloaded(s,&c))
}

// The Functions section of the profiler keeps, of the function opened, the
// hottest instructions profile.instructions gives, or why it gave none.
@(test)
the_instructions_of_a_function_opened_are_kept :: proc(t:^testing.T) {
    p:=new(Live_Profiler)
    defer free(p)
    out:=Api_Profile_Instructions{samples=5,outside=1,pieces=2}
    list:=make([]Api_Profile_Instruction,PROFILER_INSTRUCTIONS+3,context.temp_allocator)
    for &instruction,i in list {instruction={piece=i%2,offset=i*4,text="add eax, 0x1",samples=1,line=10+i}}
    out.instructions=list
    profiler_instructions_take(p,out,2,"")
    testing.expect_value(t,p.instruction_count,PROFILER_INSTRUCTIONS)
    cold:=Api_Profile_Instructions{samples=1,instructions=[]Api_Profile_Instruction{{text="push rbp"},{offset=1,text="ret",samples=1}}}
    profiler_instructions_take(p,cold,2,"")
    testing.expect(t,p.instruction_count==1 && p.instructions[0].offset==1,"an instruction no sample stopped at is left out")
    profiler_instructions_take(p,out,2,"")
    testing.expect(t,p.instruction_samples==5 && p.instruction_outside==1 && p.instruction_pieces==2 && p.instruction_error_length==0)
    third:=p.instructions[2]
    testing.expect(t,string(third.text[:third.length])=="add eax, 0x1" && third.offset==8 && third.piece==0 && third.line==12)
    profiler_instructions_take(p,{},2,"No sample of capture 1 stopped in \"f\"")
    testing.expect(t,p.instruction_count==0 && string(p.instruction_error[:p.instruction_error_length])=="No sample of capture 1 stopped in \"f\"","why it gave none replaces them")
}

// profile.ignore leaves its zones out of the levels of profile.zone and of the
// call graph: what an ignored zone holds hangs from the zone around it.
@(test)
the_zone_graph_leaves_out_what_is_ignored :: proc(t:^testing.T) {
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    ignored:=[]string{"a"}
    deep,error:=profile_zone_detail(&c,"editor","main",2,ignored)
    testing.expect_value(t,error,"")
    testing.expect_value(t,deep.left_out,1)
    names:=make([dynamic]string,context.temp_allocator)
    for child in deep.children {
        append(&names,child.name)
        if child.name=="job" {testing.expect(t,child.parent=="editor" && child.depth==2,"the job inside a hangs from editor")}
    }
    has_a:=false
    for name in names {has_a||=name=="a"}
    testing.expectf(t,len(deep.children)==2 && !has_a,"children: %v",names[:])
    job,_:=profile_zone_detail(&c,"job","main",3,ignored)
    testing.expect(t,job.left_out==1 && len(job.parents)==1 && job.parents[0].name=="editor" && job.parents[0].depth==2)
    b:=strings.builder_make(context.temp_allocator)
    nodes,left_out:=profile_dot_ignoring(&c,strings.to_writer(&b),ignored)
    text:=strings.to_string(b)
    testing.expect(t,nodes==5 && left_out==1,"editor, b, job, pacing and the job of the worker")
    testing.expectf(t,strings.count(text," -> ")==2 && strings.contains(text,"less 1 zones left out (profile.ignore)"),"editor to b and to job:\n%s",text)
}

// A zone that measures a loop function says where that function is, as the
// build wrote it in its core.Step_Info: in profile.summary, profile.zone and
// the args of the Chrome export. A zone of no loop function says nothing.
@(test)
a_zone_of_a_loop_function_says_where_it_is :: proc(t:^testing.T) {
    steps:=[]core.Step_Info{{name="a",game=true,file="game/a.odin",line=12},{name="b",plugin="nav",file="plugins/nav/b.odin",line=7}}
    owner:=profile_zone_owner(steps,"a")
    testing.expect(t,owner.owner==.Game && owner.file=="game/a.odin" && owner.line==12)
    testing.expect(t,profile_zone_owner(steps,"b")=={.Plugin,"nav","plugins/nav/b.odin",7})
    testing.expect(t,profile_zone_owner(steps,"editor")==Profile_Zone_Owner{})
    c:Profile_Capture
    if !testing.expect(t,capture_fixture(&c,1,12)) {return}
    defer profile_capture_free(&c)
    for name,i in c.names {if name=="a" {c.owners[i]=owner}}
    summary:=profile_summary(&c,16)
    found:=false
    for zone in summary.zones {
        if zone.name=="a" {found=true;testing.expect(t,zone.file=="game/a.odin" && zone.line==12)}
        if zone.name=="b" {testing.expect(t,zone.file=="" && zone.line==0)}
    }
    testing.expect(t,found)
    detail,error:=profile_zone_detail(&c,"a","")
    testing.expect(t,error=="" && detail.file=="game/a.odin" && detail.line==12)
    text,_:=export_text(&c,profile_trace)
    testing.expect(t,strings.contains(text,`"name":"a","ph":"X"`) && strings.contains(text,`"args":{"file":"game/a.odin","line":12}}`))
    testing.expect_value(t,strings.count(text,`"file":`),strings.count(text,`"name":"a","ph":"X"`))
}

// A zone two levels inside another with none between them (a lost zone):
// it hangs from the zone open above it, not from one of an earlier branch.
@(test)
a_zone_after_a_lost_one_hangs_from_the_zone_around_it :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    recording:=recording_fixture(4)
    zones:=make([dynamic]base.Profile_Zone)
    append(&zones,..recording.zones)
    // In frame 5, after a ended (at 5 ms) and before b began: depth 3 under editor.
    append(&zones,zone_at("late",5,0,3,6*MS+MS/5,MS/5))
    recording.zones=zones[:]
    c:=Profile_Capture{id=1,state=.Done,requested=2}
    if !testing.expect(t,vmem.arena_init_growing(&c.arena)==nil) {return}
    defer profile_capture_free(&c)
    {
        context.allocator=vmem.arena_allocator(&c.arena)
        profile_build(&c,recording,nil)
    }
    deep,error:=profile_zone_detail(&c,"editor","main",2)
    testing.expect_value(t,error,"")
    found:=false
    for child in deep.children {
        if child.name!="late" {continue}
        found=true
        testing.expectf(t,child.parent=="editor","late hangs from %q",child.parent)
    }
    testing.expect(t,found)
    around,_:=profile_zone_detail(&c,"late","main",2)
    testing.expectf(t,len(around.parents)==1 && around.parents[0].name=="editor" && around.parents[0].depth==2,"%v",around.parents)
}
