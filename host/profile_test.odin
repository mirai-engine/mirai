package host

import "core:sync"
import "core:testing"
import "mirai:platform"
import render "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/jobs"

@(test)
unavailable_sampling_keeps_the_recording_without_reserving_stacks :: proc(t:^testing.T) {
    when platform.SAMPLER_SUPPORTED || !base.PROFILE_COMPILED {return}
    app:=App{allocator=context.allocator}
    defer profile_release(&app)
    if !testing.expect(t,profile_start(&app,1,samples=true)) {return}
    profile_frame_open(&app)
    profile_frame_end(&app,false)
    r:=profile_recording(&app)
    testing.expect(t,r.complete && r.samples_asked && r.samples_failed)
    testing.expect(t,app.profiler.stack_samples==nil && len(r.samples)==0)
}

// A request reserves only the rings, not the buffers that only an
// editor recording reads, and lasts through the next frame.
@(test)
a_request_reserves_the_rings_and_lasts_a_frame :: proc(t:^testing.T) {
    app: App
    app.allocator = context.allocator
    defer profile_release(&app)

    testing.expect(t, profile_part(nil, "detached").profile == nil)
    testing.expect(t, !profile_active(&app))
    if !testing.expect(t, profile_request(&app)) {return}
    testing.expect(t, app.profiler.rings_ready)
    testing.expect(t, !app.profiler.reserved)
    testing.expect_value(t, len(app.profiler.zones), 0)
    testing.expect_value(t, profile_threads(&app), 1)
    for frame in 0 ..< 2 {
        testing.expectf(t, profile_active(&app), "frame %d after the request records", frame)
        profile_frame_open(&app)
        zone := profile_part(&app, "work")
        base.profile_end(zone)
        profile_frame_end(&app, false)
    }
    testing.expect(t, !profile_active(&app), "without a new request the frame after the next records nothing")
    zones: [8]base.Profile_Zone
    count, _, _ := profile_read(&app, 0, 0, zones[:])
    testing.expect_value(t, count, 4)
}

@(test)
overflow_keeps_every_frame_root_and_counts_each_missing_zone_once :: proc(t:^testing.T) {
    app:=App{allocator=context.allocator}
    defer profile_release(&app)
    p:=&app.profiler
    FRAMES :: 4
    if !testing.expect(t,profile_start(&app,FRAMES)) {return}
    capacity:=p.zones
    defer p.zones=capacity
    p.zones=capacity[:FRAMES+2]
    // Lose to both the ring and the recording in the first frame.
    work:=[FRAMES]int{PROFILE_RING+5,1,9,0}
    for n,i in work {
        profile_frame_open(&app)
        for _ in 0..<n {base.profile_end(profile_part(&app,"detail"))}
        profile_frame_end(&app,false)
        testing.expect_value(t,p.frames[i].lost_zones,u64(n-(i==0?2:0)))
    }
    recording:=profile_recording(&app)
    testing.expect(t,recording.complete && len(recording.frames)==FRAMES)
    testing.expect_value(t,recording.lost,u64(PROFILE_RING+13))
    if !testing.expect_value(t,len(recording.zones),FRAMES+2) {return}
    for frame,i in recording.frames {
        zone:=recording.zones[i+2]
        testing.expect(t,zone.name=="frame" && zone.depth==0 && zone.frame==frame.number)
        testing.expect(t,zone.start>=0 && zone.duration>=0)
    }
    testing.expect(t,profile_start(&app,1))
    profile_frame_open(&app)
    profile_frame_end(&app,false)
    testing.expect_value(t,profile_recording(&app).lost,u64(0))
}

@(test)
lost_gpu_detail_still_counts_toward_its_submission_and_frame :: proc(t:^testing.T) {
    frames:=[1]Profile_Frame{{device_first=7,device_end=9}}
    passes:[1]Profile_Pass
    p:=Profiler{frames=frames[:],frame_count=1,passes=passes[:]}
    for n in 7..=8 {
        profile_gpu_add(&p,{frame=u64(n),timings={{name="a",ms=1},{name="b",ms=2}}},0)
    }
    testing.expect(t,profile_gpu_measured(frames[0]))
    testing.expect_value(t,frames[0].gpu_ms,f32(6))
    testing.expect_value(t,frames[0].pass_count,1)
    testing.expect(t,p.lost_passes==3 && frames[0].lost_passes==3 && p.lost==0)
}

@(test)
failed_recording_reserve_leaves_the_live_scopes_and_workers_attached :: proc(t:^testing.T) {
    budget:=World_Create_Allocation{owner=context.allocator,remaining=-1}
    app:=App{allocator={world_create_allocator,&budget}}
    defer profile_release(&app)
    if !testing.expect(t,profile_request(&app)) {return}
    profile_frame_open(&app)
    zone:=profile_part(&app,"panel")
    budget.remaining=1
    testing.expect(t,!profile_start(&app,1))
    base.profile_end(zone)
    profile_frame_end(&app,false)
    read:[3]base.Profile_Zone
    count,_,lost:=profile_read(&app,0,0,read[:])
    testing.expect(t,count==3 && lost==0 && read[1].name=="panel" && read[2].name=="frame")
    testing.expect(t,profile_origin(read[0]).activity==.Measurement)
    budget.remaining=-1
    testing.expect(t,profile_start(&app,1))
    profile_frame_open(&app)
    profile_frame_end(&app,false)
    testing.expect(t,profile_recording(&app).complete)
}

// A job submitted by A allocates while B's inner scope is open. It must still
// belong to A on the worker, even when the job is no longer nested under A.
@(test)
an_allocation_belongs_only_to_its_own_thread_zone_and_submitting_step :: proc(t:^testing.T) {
    Work :: struct {started,go:sync.Sema}
    take :: proc(app:^App,n:int) {
        data:=make([]byte,n,app.allocator)
        delete(data,app.allocator)
    }
    other :: proc(w:^Work,worker:int) {
        sync.sema_post(&w.started)
        sync.sema_wait(&w.go)
        data:=make([]byte,101)
        delete(data)
    }
    inject :: proc(_,_,_,data:rawptr) {
        app:=cast(^App)data
        w:Work
        counter:jobs.Counter
        a:=profile_step_begin(app,0)
        jobs.run(&app.jobs,jobs.OWNER,.Background,other,&w,&counter)
        sync.sema_wait(&w.started)
        profile_step_end(a)
        b:=profile_step_begin(app,1)
        take(app,17)
        inner:=profile_part(app,"nested")
        sync.sema_post(&w.go)
        take(app,23)
        jobs.wait(&app.jobs,jobs.OWNER,&counter)
        base.profile_end(inner)
        loading:=load_phase_begin(app,.Read)
        take(app,29)
        load_phase_end(app,loading)
        take(app,19)
        profile_step_end(b)
    }
    info,ok:=test_info(t,Clock_Test_World)
    if !ok {return}
    defer test_info_destroy(&info)
    info.steps={{name="a"},{name="b"}}
    info.loops[.Game][.Fixed]=inject
    app,error,_:=app_create({info=&info,fixed_dt=1.0/60,threads=1})
    if !testing.expectf(t,app!=nil,"create: %v",error) {return}
    defer app_destroy(app)
    app.world=app_world_create(app)
    if !testing.expect(t,app.world!=nil && profile_start(app,1)) {return}
    testing.expect(t,app_frame_begin(app))
    app_game_frame(app,app.world,step=true)
    for activity in ([]Profile_Activity{.Editor,.Measurement}) {
        scoped:=profile_part(app,"same name",activity)
        take(app,31)
        base.profile_end(scoped)
    }
    app_frame_end(app)
    recording:=profile_recording(app)
    Case :: struct {name:string,activity:Profile_Activity,step:u32,thread:u16,count,bytes:u64}
    cases:=[]Case{
        {"job",.Simulation,1,1,1,101},{"b",.Simulation,2,0,2,36},
        {"nested",.Simulation,2,0,1,23},{"load.read",.Load,2,0,1,29},
        {"same name",.Editor,0,0,1,31},{"same name",.Measurement,0,0,1,31},
    }
    total:u64
    for zone in recording.zones {total+=zone.allocated_bytes}
    testing.expect_value(t,total,u64(251))
    testing.expect_value(t,recording.frames[0].allocated_bytes,total)
    testing.expect_value(t,recording.frames[0].allocations,u64(7))
    for c in cases {
        found:=0
        for zone in recording.zones {
            origin:=profile_origin(zone)
            if zone.name!=c.name || origin.activity!=c.activity {continue}
            found+=1
            testing.expect(t,origin.step_id==c.step && zone.thread==c.thread)
            testing.expect(t,zone.allocations==c.count && zone.allocated_bytes==c.bytes)
        }
        testing.expectf(t,found==1,"expected one %v, got %d",c,found)
    }
}

// The rings are reserved once; starting a recording adds its buffers without
// initializing or leaking the rings.
@(test)
a_recording_adds_its_buffers_to_ready_rings :: proc(t:^testing.T) {
    app: App
    app.allocator = context.allocator
    defer profile_release(&app)

    if !testing.expect(t, profile_reserve_rings(&app)) {return}
    profile := &app.profiler.profile
    if !testing.expect(t, profile_reserve(&app)) {return}
    testing.expect(t, &app.profiler.profile == profile)
    testing.expect(t, app.profiler.reserved)
    testing.expect_value(t, len(app.profiler.frames), PROFILE_FRAMES_MAX)
    testing.expect_value(t, len(app.profiler.zones), PROFILE_ZONES)
    testing.expect_value(t, len(app.profiler.passes), PROFILE_PASSES)
    testing.expect_value(t, len(app.profiler.cursors), 1)
}

@(test)
recording_from_inside_a_live_panel_keeps_the_next_frame_at_depth_zero :: proc(t:^testing.T) {
    app: App
    app.allocator = context.allocator
    defer profile_release(&app)
    if !testing.expect(t, profile_request(&app)) {return}
    profile_frame_open(&app)
    panel := profile_part(&app, "panel")
    if !testing.expect(t, profile_start(&app, 2)) {return}
    base.profile_end(panel)
    profile_frame_end(&app, false)
    testing.expect_value(t, len(profile_recording(&app).frames), 0)
    for _ in 0 ..< 2 {
        profile_frame_open(&app)
        base.profile_end(profile_part(&app, "work"))
        profile_frame_end(&app, false)
    }
    recording := profile_recording(&app)
    testing.expect(t, recording.complete)
    if !testing.expect_value(t, len(recording.zones), 4) {return}
    for frame, i in recording.frames {
        work, root := recording.zones[2*i], recording.zones[2*i+1]
        testing.expect(t, work.name == "work" && work.depth == 1)
        testing.expect(t, root.name == "frame" && root.depth == 0 && root.frame == frame.number)
    }
}

// Memory is sampled only by a recording that asks for it, inside the frame:
// its zone memory is a part of the frame, not time between frames.
@(test)
a_recording_samples_the_memory_only_when_asked_inside_the_frame :: proc(t:^testing.T) {
    app: App
    app.allocator = context.allocator
    defer profile_release(&app)
    for memory in ([]bool{true, false}) {
        if !testing.expect(t, profile_start(&app, 2, memory=memory)) {return}
        for _ in 0 ..< 2 {
            profile_frame_open(&app)
            profile_frame_end(&app, false)
        }
        recording := profile_recording(&app)
        testing.expect_value(t, len(recording.frames), 2)
        sampled := false
        for zone in recording.zones {
            if zone.name == "memory" {
                sampled = true
                testing.expect_value(t, zone.depth, u16(1))
            }
        }
        testing.expect_value(t, sampled, memory)
        testing.expect_value(t, recording.frames[1].memory.process.private > 0, memory)
    }
}

// The passes read live are those of the submissions of one frame, summed by
// name in the order they ran; a frame none came back in keeps those before.
@(test)
the_live_passes_are_the_submissions_of_a_frame_summed_by_name :: proc(t:^testing.T) {
    live:=new(Profile_Live)
    defer free(live)
    first:=[?]rhi.Gpu_Timing{{name="cull",ms=1,commands={dispatches=2}},{name="resolve",ms=3,commands={draws=1}}}
    second:=[?]rhi.Gpu_Timing{{name="cull",ms=0.5,commands={dispatches=1}},{name="ui",ms=0.25,commands={draws=4}}}
    profile_live_keep(live,{{frame=7,timings=first[:]},{frame=8,timings=second[:],counted=true,counts={culled_instances=9}}})
    testing.expect_value(t,live.serial,u64(1))
    testing.expect_value(t,live.count,3)
    testing.expect_value(t,live.gpu_ms,f32(4.75))
    testing.expect_value(t,profile_live_pass_name(&live.passes[0]),"cull")
    testing.expect_value(t,live.passes[0].ms,f32(1.5))
    testing.expect_value(t,live.passes[0].commands.dispatches,u32(3))
    testing.expect_value(t,profile_live_pass_name(&live.passes[2]),"ui")
    testing.expect(t,live.counted && live.counts.culled_instances==9)
    profile_live_keep(live,{})
    testing.expect(t,live.serial==1 && live.count==3,"a frame without submissions leaves the passes of the one before")
    // Past the capacity the last pass takes the rest under one name.
    names:[PROFILE_LIVE_PASSES+8][8]u8
    many:[PROFILE_LIVE_PASSES+8]rhi.Gpu_Timing
    for &timing,i in many {
        names[i]={'p',u8('0'+i/100),u8('0'+i/10%10),u8('0'+i%10),0,0,0,0}
        timing={name=string(names[i][:4]),ms=1}
    }
    profile_live_keep(live,{{frame=9,timings=many[:]}})
    testing.expect_value(t,live.count,PROFILE_LIVE_PASSES)
    testing.expect_value(t,profile_live_pass_name(&live.passes[PROFILE_LIVE_PASSES-1]),"other")
    testing.expect_value(t,live.passes[PROFILE_LIVE_PASSES-1].ms,f32(9))
    testing.expect_value(t,live.gpu_ms,f32(PROFILE_LIVE_PASSES+8))
}

@(test)
transfer_events_are_bounded_by_the_recording_and_owned_by_their_frame :: proc(t:^testing.T) {
    r:=new(render.Renderer)
    defer free(r)
    app:=App{allocator=context.allocator,renderer=r}
    defer profile_release(&app)
    if !testing.expect(t,profile_start(&app,2)) {return}
    p:=&app.profiler
    storage:=p.transfers
    defer p.transfers=storage
    p.transfers=storage[:1]
    for i in 0..<2 {
        profile_frame_open(&app)
        render.transfer_event(r,.Mesh,u32(i),256)
        r.transfers.geometry_bytes=u64(i+1)*256
        profile_frame_end(&app,false)
        testing.expect(t,r.transfers==nil)
    }
    frames:=profile_recording(&app).frames
    if !testing.expect(t,len(frames)==2 && len(frames[0].transfers.events)==1) {return}
    testing.expect_value(t,frames[0].transfers.events[0].handle,u32(0))
    testing.expect_value(t,frames[1].transfers.geometry_bytes,u64(512))
    testing.expect_value(t,frames[1].transfers.lost,1)
    testing.expect(t,profile_start(&app,1))
    profile_frame_open(&app)
    render.transfer_event(r,.Mesh,3,256)
    profile_frame_end(&app,false)
    testing.expect_value(t,profile_recording(&app).frames[0].transfers.events[0].handle,u32(3))
}

// frame_only keeps the whole-frame GPU interval for its recording alone: a
// live request, a stop and the next recording time each pass again.
@(test)
a_frame_only_recording_times_whole_frames_until_it_ends :: proc(t:^testing.T) {
    app:=App{allocator=context.allocator}
    defer profile_release(&app)
    p:=&app.profiler
    testing.expect(t,!profile_gpu_passes(&app))
    if !testing.expect(t,profile_start(&app,1,frame_only=true)) {return}
    testing.expect(t,p.frame_only && !p.samples_asked && !p.sampling && p.stack_samples==nil)
    testing.expect(t,profile_active(&app) && !profile_gpu_passes(&app))
    testing.expect(t,profile_request(&app))
    testing.expect(t,!profile_gpu_passes(&app),"a live reader of a frame_only recording gets whole frames")
    profile_frame_open(&app)
    profile_frame_end(&app,false)
    recording:=profile_recording(&app)
    testing.expect(t,recording.complete && len(recording.frames)==1)
    testing.expect(t,!p.recording && !p.frame_only,"the end of the recording resets the mode")
    testing.expect(t,profile_active(&app) && profile_gpu_passes(&app),"the live request times passes again")
    if !testing.expect(t,profile_start(&app,2,samples=true,frame_only=true)) {return}
    testing.expect(t,p.frame_only && p.samples_asked && (p.sampling || p.sampling_failed))
    profile_stop(&app)
    testing.expect(t,!p.frame_only,"a stop resets the mode")
    if !testing.expect(t,profile_start(&app,1)) {return}
    testing.expect(t,!p.frame_only && !p.samples_asked && !p.sampling && !p.sampling_failed && profile_gpu_passes(&app))
    profile_stop(&app)
}
