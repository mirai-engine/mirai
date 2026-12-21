package host

import "base:runtime"
import "core:sync"
import "core:time"
import "mirai:core"
import "mirai:platform"
import render "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/jobs"

// A recording of frames for whoever measures the application (the profile.*
// methods of the editor): on the main thread a zone for the frame and one for
// each of its parts, and one for each function of the loops, which the world
// opens with profile_step_begin; on the ring of each worker of the job
// system its jobs; and per frame what the zones do not carry, the times of
// the renderer and the GPU passes of every submission of the frame, which
// come back rhi.MAX_FRAMES_IN_FLIGHT submissions later. Rings are drained at
// the end of every frame, so a ring only has to hold one frame. While nothing records a zone costs a
// branch and the GPU reports only its whole frame. The first profile_start
// reserves the memory; a recording allocates nothing. Whoever reads the zones
// as they happen (a profiler plugin) asks for them every frame with
// profile_request and reads the rings with profile_read.

PROFILE_RING :: 1<<13          // zones one thread can finish within a frame
PROFILE_ZONES :: 1<<18         // zones of a whole recording
PROFILE_FRAMES_MAX :: 3600
#assert(PROFILE_ZONES>=PROFILE_FRAMES_MAX)
PROFILE_PASSES :: 1<<17        // GPU pass times of a whole recording
PROFILE_PASS_NAMES :: 128      // the last one names every pass that did not fit
PROFILE_PASS_NAME_BYTES :: 32
PROFILE_MAIN :: jobs.OWNER     // the ring of the main thread, worker 0 of the job system
PROFILE_GPU_LATE :: rhi.MAX_FRAMES_IN_FLIGHT+2 // frames a recording runs past its last one for the GPU times of that one
PROFILE_LIVE_PASSES :: 128     // GPU passes of one frame kept by name for whoever reads them as they happen; the last one takes those that did not fit

// The work a zone was doing, also on workers that ran jobs it submitted.
// Other includes unclassified application work. Simulation is Game's fixed phase.
Profile_Activity :: enum u32 {Other,Game,Simulation,Editor,Load,Measurement}

Profile_Origin :: struct {
    activity:Profile_Activity,
    step_id:u32, // index in app.info.steps plus one, zero outside a generated step
}

// Only zones from this application's rings carry this tag. Allocation counts
// belong to the innermost zone on its thread, not to every zone of the step.
profile_origin :: #force_inline proc "contextless" (zone:base.Profile_Zone) -> Profile_Origin {
    return transmute(Profile_Origin)zone.tag
}

Profile_Frame :: struct {
    number:u32,       // the frame of base.Profile that the zones of this frame carry
    drawn:bool,
    render_prepare_ms:f32, // of the renderer, when it drew
    waits:rhi.Frame_Waits, // of the draw, like the other renderer CPU times
    render_wait_ms:f32,    // slot and image waits combined
    render_record_ms:f32,
    render_end_ms:f32,
    gpu_ms:f32,            // the sum of its own passes
    device_first,device_end:u64, // the rhi frames it submitted, [first,end)
    gpu_submissions:u32,   // of them, those whose passes came back
    render_width,render_height:u32,
    generated:bool,        // it drew an image shown before its own (frame generation)
    presented:u32,         // images given to the display since the frame before
    intervals:u32,         // between them, with their sum and the sum of their squares, in ms
    interval_total_ms,interval_square:f64,
    latency_ms:f32,        // from the start of the last frame shown to its image going to the display
    pass_first,pass_count:int,
    memory:Profile_Memory, // of a recording with memory
    load:Load_Frame,
    transfers:render.Transfer_Report,
    counted:bool,          // counts came back with its passes
    counts:render.Frame_Counts,
    allocations,allocated_bytes:u64, // App_Stats of the frame
    lost_zones:u64, // zones missed while draining this frame (a worker may span frames)
    lost_passes:u64, // GPU timings without room for detail, still in gpu_ms
}

// The memory at the end of a frame, in bytes. world: what the tables and
// storages of the World that ran last in the frame hold (the game loop's,
// else the editor's), as core.world_memory measures it.
Profile_Memory :: struct {
    world:i64,
    process:base.Process_Memory,
    gpu:u64, // of the device, as its driver says
}

Profile_Pass :: struct {
    name:int, // into the names of the pass of the Profiler
    start_ns,end_ns:i64, // on the clock of the zones
    commands:rhi.Pass_Commands,
    pressure:rhi.Pipeline_Pressure,
}

// A GPU pass of the frames whose timings came back last, by name: the sum of
// the passes of that name.
Profile_Live_Pass :: struct {
    name:[PROFILE_PASS_NAME_BYTES]u8,
    name_length:u8,
    ms:f32,
    commands:rhi.Pass_Commands,
    pressure:rhi.Pipeline_Pressure,
}

// The GPU passes of the submissions that came back in the last frame that got
// any, for whoever shows them as they happen (profile_request) without a
// recording: kept in place, so a frame that keeps them allocates nothing.
Profile_Live :: struct {
    serial:u64,   // frames that kept passes: one that differs from the last one read has new passes
    gpu_ms:f32,   // the sum of the passes
    passes:[PROFILE_LIVE_PASSES]Profile_Live_Pass,
    count:int,
    counted:bool, // counts came back with the passes
    counts:render.Frame_Counts,
}

// Whether every submission of the frame gave back its GPU passes.
profile_gpu_measured :: proc "contextless" (f:Profile_Frame) -> bool {
    return f.device_end>f.device_first && u64(f.gpu_submissions)==f.device_end-f.device_first
}

Profiler :: struct {
    profile:base.Profile,
    rings_ready:bool, // the base.Profile rings, which profile_request needs without the recording buffers
    reserved:bool,    // the recording buffers below
    recording:bool,
    starting:bool,    // wait for the next frame boundary, even when started inside a live zone
    memory:bool,      // the recording samples the memory at the end of each frame, in the zone memory
    frame_only:bool,  // the recording times the GPU by whole frame, not by pass, so Metal keeps its encoders merged
    memory_world:rawptr, // the World of the frame that ran last
    late:int,         // >0: the frames asked for were recorded and the recording waits for the GPU times of the last ones, this many frames at most
    requested:u8,     // frames profile_request keeps the zones and the GPU passes on
    wanted:int,                // frames the recording ends after
    frames:[]Profile_Frame,
    frame_count:int,
    transfers:[]render.Transfer_Event,
    transfer_count:int,
    first_camera:render.Camera, // the primary view on the first drawn frame
    camera_recorded:bool,
    zones:[]base.Profile_Zone, // in nanoseconds since the Profile was made
    zone_count:int,
    lost:u64,                  // zones overwritten in a ring or that did not fit in zones
    lost_passes:u64,
    cursors:[]u64,             // per ring: the next zone to drain
    passes:[]Profile_Pass,
    pass_count:int,
    gpu_next:int,              // the first frame that may still get GPU passes
    device_first:u64,          // rhi.frame_number when the frame being recorded began
    pass_names:[][PROFILE_PASS_NAME_BYTES]u8, // the GPU reuses the memory of its names every frame
    pass_name_lengths:[]u8,
    pass_name_count:int,
    frame_zone:base.Profile_Scope,
    presented:rhi.Present_Stats, // as the frame before left them
    live:Profile_Live,
    // Stacks of the threads with rings, while a recording that asks for them runs.
    sampler:platform.Sampler,
    stack_samples:[]platform.Stack_Sample, // PROFILE_SAMPLES_MAX, reserved by the first recording that samples
    sampled:[platform.SAMPLER_THREADS]platform.Sampler_Thread, // what the sampler reads while it samples
    sampling:bool,
    samples_asked:bool,   // the recording asked for stacks
    sampling_failed:bool, // and the sampler could not start
}

PROFILE_SAMPLES_MAX :: 65536 // a recording's stack samples: 17 threads at 1 kHz for nearly 4 s
PROFILE_SAMPLE_PERIOD_US :: 1000

// A stack sample of a recording, its time in nanoseconds as the zones'.
Profile_Stack_Sample :: struct {
    ns:i64,
    thread:int, // ring
    frames:[]uintptr, // the innermost first
}

// What a recording left, until the next profile_start. Zones of the main
// thread end in the order of the frame, inner zones before the one around them.
Profile_Recording :: struct {
    first_camera:render.Camera,
    frames:[]Profile_Frame,
    zones:[]base.Profile_Zone,
    passes:[]Profile_Pass,
    threads:int,
    lost:u64,
    lost_passes:u64, // pass timings omitted across all frames, separate from lost CPU zones
    complete:bool, // it reached the frames asked for
    samples:[]platform.Stack_Sample, // of profile_start with samples; times on base.profile_clock
    samples_asked:bool,  // profile_start asked for them
    samples_failed:bool, // and the sampler could not start: no samples, whatever lost says
    samples_lost:int,    // that found no room
    sample_period_us:int,
    sample_stopped_ns:i64, // summed over the samples: their threads stood still this long
    sample_unwind_ns:i64,  // summed: unwinding them, after the threads ran again
}

// Records the next frames up to PROFILE_FRAMES_MAX. Memory records usage after each frame.
// CPU stack sampling and whole-frame GPU timing are independent and opt-in.
// False while another recording runs, or when the memory cannot be reserved.
profile_start :: proc(app:^App,frames:int,memory:=false,samples:=false,frame_only:=false) -> bool {
    p:=&app.profiler
    if !base.PROFILE_COMPILED || p.recording || frames<=0 {return false}
    if !p.reserved && !profile_reserve(app) {return false}
    p.wanted=min(frames,PROFILE_FRAMES_MAX)
    p.memory,p.frame_only=memory,frame_only
    p.first_camera={}
    p.camera_recorded=false
    p.frame_count,p.zone_count,p.pass_count,p.lost,p.gpu_next,p.late=0,0,0,0,0,0
    p.transfer_count=0
    p.lost_passes=0
    p.pass_name_count=0
    p.recording,p.starting=true,true
    // sampler_start zeroes what the sampler counts, before its thread runs.
    p.sampling=samples && profile_sampler_start(app)
    p.sampling_failed=samples && !p.sampling
    if !p.sampling {p.sampler.count,p.sampler.lost,p.sampler.stopped_ns,p.sampler.unwind_ns=0,0,0,0}
    p.samples_asked=samples
    return true
}

// The threads with rings, sampled at PROFILE_SAMPLE_PERIOD_US on the clock of the zones.
@(private)
profile_sampler_start :: proc(app:^App) -> bool {
    if !platform.SAMPLER_SUPPORTED {return false}
    p:=&app.profiler
    if p.stack_samples==nil {
        buffer,error:=make([]platform.Stack_Sample,PROFILE_SAMPLES_MAX,app.allocator)
        if error!=nil {return false}
        p.stack_samples=buffer
    }
    count:=0
    for id,ring in p.profile.thread_ids {
        if id==0 || count==len(p.sampled) {continue}
        p.sampled[count]={os_id=id,slot=ring}
        count+=1
    }
    clock :: proc "contextless" (data:rawptr) -> i64 {return base.profile_now((^base.Profile)(data))}
    return platform.sampler_start(&p.sampler,{threads=p.sampled[:count],period_us=PROFILE_SAMPLE_PERIOD_US,samples=p.stack_samples,clock=clock,clock_data=&p.profile})
}

// Ends a recording before its last frame. Between frames.
profile_stop :: proc(app:^App) {
    p:=&app.profiler
    if !p.recording {return}
    // An early stop can leave GPU work in flight just like a completed manual route.
    if app.renderer!=nil && p.frame_count>0 {
        end:=p.frames[p.frame_count-1].device_end
        for number in end-min(end,u64(rhi.MAX_FRAMES_IN_FLIGHT))..<end {
            if submission,ok:=render.renderer_gpu_finish(app.renderer,number);ok {
                profile_gpu_add(p,submission,profile_epoch_ns(app))
            }
        }
    }
    base.profile_set_enabled(&p.profile,false)
    if p.sampling {platform.sampler_stop(&p.sampler)}
    p.sampling=false
    p.recording,p.starting,p.late,p.frame_only=false,false,0,false
}

profile_recording :: proc(app:^App) -> Profile_Recording {
    p:=&app.profiler
    return {
        first_camera=p.first_camera,
        frames=p.frames[:p.frame_count],zones=p.zones[:p.zone_count],passes=p.passes[:p.pass_count],
        threads=len(p.cursors),lost=p.lost,lost_passes=p.lost_passes,
        complete=!p.recording && p.wanted>0 && p.frame_count>=p.wanted,
        samples=p.stack_samples[:p.sampler.count] if !p.sampling && p.stack_samples!=nil else nil,
        samples_asked=p.samples_asked,samples_failed=p.sampling_failed,
        samples_lost=p.sampler.lost,sample_period_us=PROFILE_SAMPLE_PERIOD_US,
        sample_stopped_ns=p.sampler.stopped_ns,sample_unwind_ns=p.sampler.unwind_ns,
    }
}

// Keeps the zones of the threads and the GPU timings of the passes recorded
// through the next frame: call it every frame while reading them. The first
// call reserves the rings; false without memory.
profile_request :: proc(app:^App) -> bool {
    p:=&app.profiler
    if !profile_reserve_rings(app) {return false}
    p.requested=2
    return true
}

// Whether the zones and the GPU passes are being recorded.
profile_active :: proc "contextless" (app:^App) -> bool {
    p:=&app.profiler
    return p.rings_ready && ((p.recording && p.late==0) || p.requested>0)
}

// The rings: one per thread, the main one first.
profile_threads :: proc(app:^App) -> int {return len(app.profiler.profile.threads)}

// The zones a thread finished since the cursor since, oldest first, with
// their times in nanoseconds since profile_epoch_ns; as base.profile_read_since.
// The editor recording reads the same rings with cursors of its own.
profile_read :: proc(app:^App,thread:int,since:u64,out:[]base.Profile_Zone) -> (count:int,next:u64,lost:u64) {
    p:=&app.profiler
    if !p.rings_ready {return 0,since,0}
    return base.profile_read_since(&p.profile,thread,since,out)
}

// The time of time.tick_now, in nanoseconds, the times of the zones count from.
profile_epoch_ns :: proc(app:^App) -> i64 {
    return time.duration_nanoseconds(time.tick_diff({},app.profiler.profile.epoch_tick))
}

// The GPU passes of the last frame whose timings came back while
// profile_request or a recording kept them on, summed by name in the order
// the frame ran them, with their sum. serial changes when they do. They stay
// until the end of the next frame.
profile_live_passes :: proc(app:^App) -> (passes:[]Profile_Live_Pass,gpu_ms:f32,serial:u64) {
    live:=&app.profiler.live
    return live.passes[:live.count],live.gpu_ms,live.serial
}

// What the GPU counted of that frame; false when its counts did not come back with its passes.
profile_live_counts :: proc(app:^App) -> (counts:render.Frame_Counts,counted:bool) {
    live:=&app.profiler.live
    return live.counts,live.counted
}

profile_live_pass_name :: proc "contextless" (pass:^Profile_Live_Pass) -> string {return string(pass.name[:pass.name_length])}

profile_pass_name :: proc(app:^App,index:int) -> string {
    p:=&app.profiler
    if index<0 || index>=p.pass_name_count {return ""}
    return string(p.pass_names[index][:p.pass_name_lengths[index]])
}

// The zone of a function of the loops, by its index in info.steps: the world
// opens one around each call, on the thread of the loop.
profile_step_begin :: #force_inline proc "contextless" (app:^App,index:int) -> base.Profile_Scope {
    if !profile_active(app) {return {}}
    return profile_step_open(app,index)
}
profile_step_end :: #force_inline proc "contextless" (zone:base.Profile_Scope) {
    base.profile_end(zone)
}
profile_step_open :: proc "contextless" (app:^App,index:int) -> base.Profile_Scope {
    if app.info==nil || index<0 || index>=len(app.info.steps) {return {}}
    zone:=base.profile_begin(&app.profiler.profile,PROFILE_MAIN,app.info.steps[index].name)
    origin:=transmute(Profile_Origin)zone.outer.tag
    origin.step_id=u32(index+1)
    base.profile_tag_set(zone,transmute(u64)origin)
    return zone
}

// A named operation within the current step. Only the activity changes.
profile_activity_begin :: proc "contextless" (
    p:^base.Profile,thread:int,name:string,activity:Profile_Activity,
) -> base.Profile_Scope {
    zone:=base.profile_begin(p,thread,name)
    origin:=transmute(Profile_Origin)zone.outer.tag
    origin.activity=activity
    base.profile_tag_set(zone,transmute(u64)origin)
    return zone
}

// A part of a frame or step on the main thread, named by a literal. End it with
// base.profile_end. A nested zone inherits the enclosing step and activity by default.
profile_part :: #force_inline proc "contextless" (
    app:^App,name:string,activity:=Profile_Activity.Other,
) -> base.Profile_Scope {
    if app==nil || !profile_active(app) {return {}}
    if activity!=.Other {
        return profile_activity_begin(&app.profiler.profile,PROFILE_MAIN,name,activity)
    }
    return base.profile_begin(&app.profiler.profile,PROFILE_MAIN,name)
}

@(private)
profile_frame_open :: proc(app:^App) {
    p:=&app.profiler
    active:=profile_active(app)
    if p.rings_ready {base.profile_set_enabled(&p.profile,active)}
    p.memory_world=nil
    if !active {return}
    if p.starting {
        // A live frame may have been open when Record was pressed. Its zones
        // still close normally and belong to the live view alone.
        p.starting=false
        if app.device!=nil {p.presented=rhi.present_stats(app.device)}
        out:[0]base.Profile_Zone
        for &cursor,thread in p.cursors {_,cursor,_=base.profile_read_since(&p.profile,thread,0,out[:])}
    }
    if p.recording && p.late==0 && app.renderer!=nil {
        report:=&p.frames[p.frame_count].transfers
        report^={events=p.transfers[p.transfer_count:]}
        app.renderer.transfers=report
    }
    if app.device!=nil {p.device_first=rhi.frame_number(app.device)}
    base.profile_frame(&p.profile)
    p.frame_zone=base.profile_begin(&p.profile,PROFILE_MAIN,"frame")
}

@(private)
profile_frame_close :: proc(app:^App) {
    p:=&app.profiler
    if app.renderer!=nil {app.renderer.transfers=nil}
    base.profile_end(p.frame_zone)
    p.frame_zone={}
}

// Whether the frame about to be drawn records the GPU time of each pass. A
// frame_only recording keeps the one interval of the whole frame, also for a
// live reader of the same frames.
profile_gpu_passes :: proc "contextless" (app:^App) -> bool {
    return profile_active(app) && !(app.profiler.recording && app.profiler.frame_only)
}

@(private)
profile_gpu_want :: proc(app:^App) {
    if app.device!=nil {rhi.timestamps_want(app.device,profile_gpu_passes(app))}
}

// Closes the frame, keeps what the renderer measured and drains the rings.
@(private)
profile_frame_end :: proc(app:^App,drawn:bool) {
    load:=load_profile_frame(app,drawn)
    p:=&app.profiler
    opened:=p.frame_zone.profile!=nil
    sample:Profile_Memory
    if opened && p.recording && !p.starting && p.late==0 && p.memory {
        zone:=profile_part(app,"memory",.Measurement)
        sample=profile_memory_sample(app)
        base.profile_end(zone)
    }
    if opened {profile_frame_close(app)}
    app.stats.allocations=sync.atomic_load(&app.counter.count)-app.counted[0]
    app.stats.allocated_bytes=sync.atomic_load(&app.counter.bytes)-app.counted[1]
    // Asked for or recorded, the passes that came back are kept for whoever reads them live.
    if r:=app.renderer;r!=nil && (p.requested>0 || p.recording) {profile_live_keep(&p.live,render.renderer_gpu_submissions(r))}
    if p.requested>0 {p.requested-=1}
    if !p.recording || p.starting {
        if app.renderer!=nil {render.renderer_gpu_clear(app.renderer)}
        return
    }
    if opened && p.late==0 && p.frame_count<len(p.frames) {
        if drawn && !p.camera_recorded {p.first_camera,p.camera_recorded=app.camera,true}
        frame:=&p.frames[p.frame_count]
        transfers:=frame.transfers
        if app.renderer==nil {transfers={}}
        transfers.events=transfers.events[:transfers.count]
        p.transfer_count+=transfers.count
        frame^={
            transfers=transfers,
            number=p.profile.frame,drawn=drawn,pass_first=p.pass_count,memory=sample,load=load,
            allocations=app.stats.allocations,allocated_bytes=app.stats.allocated_bytes,
        }
        if app.device!=nil {
            frame.device_first,frame.device_end=p.device_first,rhi.frame_number(app.device)
            shown:=rhi.present_stats(app.device)
            frame.presented,frame.intervals=u32(shown.presented-p.presented.presented),u32(shown.intervals-p.presented.intervals)
            frame.interval_total_ms=shown.interval_total_ms-p.presented.interval_total_ms
            frame.interval_square=shown.interval_square-p.presented.interval_square
            frame.latency_ms=shown.latency_ms
            p.presented=shown
        }
        if r:=app.renderer;r!=nil {
            stats:=render.renderer_stats(r)
            frame.generated=stats.generated
            frame.render_width,frame.render_height=stats.render_width,stats.render_height
            if drawn {
                frame.render_prepare_ms,frame.waits=stats.cpu_prepare_ms,stats.waits
                frame.render_wait_ms=rhi.waits_ms(frame.waits)
                frame.render_record_ms,frame.render_end_ms=stats.cpu_record_ms,stats.cpu_end_ms
            }
        }
        p.frame_count+=1
        // Keep room for every future frame. The main ring drains first and
        // keeps the newest entries, so even its last available slot holds the root.
        end:=len(p.zones)-(p.wanted-p.frame_count)
        for &cursor,thread in p.cursors {
            out:=p.zones[p.zone_count:end]
            count,next,lost:=base.profile_read_since(&p.profile,thread,cursor,out)
            p.zone_count+=count
            p.lost+=lost
            frame.lost_zones+=lost
            cursor=next
        }
    }
    if r:=app.renderer;r!=nil {
        epoch:=profile_epoch_ns(app)
        for submission in render.renderer_gpu_submissions(r) {profile_gpu_add(p,submission,epoch)}
        render.renderer_gpu_clear(r)
    }
    if p.frame_count<p.wanted {return}
    // The frames asked for are in: the frames that wait for the GPU are not sampled.
    if p.sampling {platform.sampler_stop(&p.sampler);p.sampling=false}
    // The last frames get their GPU passes once the GPU reused their slots: a
    // later batch, or none within PROFILE_GPU_LATE frames, ends the wait.
    waiting:=false
    if app.renderer!=nil {
        for f in p.frames[p.gpu_next:p.frame_count] {
            if f.device_end>f.device_first && !profile_gpu_measured(f) {waiting=true;break}
        }
    }
    if !waiting || p.late>=PROFILE_GPU_LATE {profile_stop(app);return}
    p.late+=1
}

// Keeps the GPU passes of the submissions of a frame, summed by name. A
// frame none came back in leaves those of the one before.
profile_live_keep :: proc "contextless" (live:^Profile_Live,submissions:[]render.Gpu_Submission) {
    if len(submissions)==0 {return}
    live.serial+=1
    live.count,live.gpu_ms,live.counted=0,0,false
    for submission in submissions {
        if submission.counted {live.counted,live.counts=true,submission.counts}
        for timing in submission.timings {
            live.gpu_ms+=timing.ms
            name:=timing.name[:min(len(timing.name),PROFILE_PASS_NAME_BYTES)]
            at:=-1
            for &pass,i in live.passes[:live.count] {
                if string(pass.name[:pass.name_length])==name {at=i;break}
            }
            if at<0 {
                // The last one takes every pass that does not fit.
                at=min(live.count,PROFILE_LIVE_PASSES-1)
                if at==live.count {
                    live.count+=1
                    live.passes[at]={}
                    live.passes[at].name_length=u8(copy(live.passes[at].name[:],"other" if at==PROFILE_LIVE_PASSES-1 else name))
                }
            }
            pass:=&live.passes[at]
            pass.ms+=timing.ms
            pass.commands=rhi.pass_commands_add(pass.commands,timing.commands)
            pass.pressure=rhi.pipeline_pressure_worst(pass.pressure,timing.pressure)
        }
    }
}

// The memory now: of the World that ran last in the frame, of the process and
// of the device. It reads the process and asks the driver, so whoever shows
// it live samples it every few frames, not every one.
profile_memory_sample :: proc(app:^App) -> (m:Profile_Memory) {
    if world:=app.profiler.memory_world;world!=nil && app.info!=nil {
        m.world=i64(core.world_memory(app.info,world))
    }
    m.process=base.process_memory()
    if app.device!=nil {m.gpu,_=rhi.device_memory(app.device)}
    return
}

// Gives the GPU timings of the rhi frame to the recorded frame that
// submitted it. Batches come in the order they were submitted, so the passes
// of a frame stay together; those of a submission between frames, or of
// one before the recording, belong to no frame and are left out.
profile_gpu_add :: proc(p:^Profiler,submission:render.Gpu_Submission,epoch_ns:i64) {
    frame,timings:=submission.frame,submission.timings
    for p.gpu_next<p.frame_count {
        f:=&p.frames[p.gpu_next]
        if frame<f.device_first {return}
        if frame>=f.device_end {p.gpu_next+=1;continue}
        if f.gpu_submissions==0 {f.pass_first=p.pass_count}
        for timing in timings {
            f.gpu_ms+=timing.ms
            if p.pass_count>=len(p.passes) {
                f.lost_passes+=1
                p.lost_passes+=1
                continue
            }
            p.passes[p.pass_count]={profile_pass_intern(p,timing.name),timing.start_ns-epoch_ns,timing.end_ns-epoch_ns,timing.commands,timing.pressure}
            p.pass_count+=1
        }
        f.pass_count=p.pass_count-f.pass_first
        if submission.counted {f.counted=true;f.counts=submission.counts}
        f.gpu_submissions+=1
        return
    }
}

@(private)
profile_pass_intern :: proc(p:^Profiler,name:string) -> int {
    for i in 0..<p.pass_name_count {
        if string(p.pass_names[i][:p.pass_name_lengths[i]])==name {return i}
    }
    if len(p.pass_names)<PROFILE_PASS_NAMES {return 0}
    if p.pass_name_count==PROFILE_PASS_NAMES-1 {
        other:=PROFILE_PASS_NAMES-1
        p.pass_name_lengths[other]=u8(copy(p.pass_names[other][:],"other"))
        return other
    }
    if p.pass_name_count>=PROFILE_PASS_NAMES {return PROFILE_PASS_NAMES-1}
    index:=p.pass_name_count
    p.pass_name_lengths[index]=u8(copy(p.pass_names[index][:],name))
    p.pass_name_count+=1
    return index
}

// The rings are all profile_request needs: the recording buffers below
// are only for an editor recording. Idempotent.
@(private)
profile_reserve_rings :: proc(app:^App) -> bool {
    p:=&app.profiler
    if p.rings_ready {return true}
    threads:=max(jobs.worker_count(&app.jobs),1)
    if !base.profile_init(&p.profile,{threads=threads,zones_per_thread=PROFILE_RING,allocator=app.allocator}) {return false}
    base.profile_set_enabled(&p.profile,false)
    p.rings_ready=true
    if jobs.worker_count(&app.jobs)>0 {jobs.system_profile_set(&app.jobs,&p.profile)}
    else {p.profile.thread_ids[PROFILE_MAIN]=sync.current_thread_id()}
    sync.atomic_store(&app.load_profile.zones,&p.profile)
    sync.atomic_store(&app.counter.profile,&p.profile)
    return true
}

@(private)
profile_reserve :: proc(app:^App) -> bool {
    p:=&app.profiler
    if !profile_reserve_rings(app) {return false}
    zone:=profile_part(app,"profile.reserve",.Measurement)
    defer base.profile_end(zone)
    threads:=max(jobs.worker_count(&app.jobs),1)
    error:runtime.Allocator_Error
    p.frames,error=make([]Profile_Frame,PROFILE_FRAMES_MAX,app.allocator)
    if error==nil {p.transfers,error=make([]render.Transfer_Event,1<<14,app.allocator)}
    if error==nil {p.zones,error=make([]base.Profile_Zone,PROFILE_ZONES,app.allocator)}
    if error==nil {p.cursors,error=make([]u64,threads,app.allocator)}
    if error==nil {p.passes,error=make([]Profile_Pass,PROFILE_PASSES,app.allocator)}
    if error==nil {p.pass_names,error=make([][PROFILE_PASS_NAME_BYTES]u8,PROFILE_PASS_NAMES,app.allocator)}
    if error==nil {p.pass_name_lengths,error=make([]u8,PROFILE_PASS_NAMES,app.allocator)}
    if error!=nil {
        // Live scopes and workers may still be writing into the rings.
        profile_buffers_free(app)
        return false
    }
    p.reserved=true
    return true
}

// After the job system stopped: no worker records any more.
@(private)
profile_release :: proc(app:^App) {
    p:=&app.profiler
    sync.atomic_store(&app.load_profile.zones,nil)
    sync.atomic_store(&app.counter.profile,nil)
    profile_buffers_free(app)
    if p.rings_ready {base.profile_destroy(&p.profile)}
    p^={}
}

@(private)
profile_buffers_free :: proc(app:^App) {
    p:=&app.profiler
    delete(p.transfers,app.allocator)
    p.transfers=nil
    delete(p.frames,app.allocator)
    delete(p.zones,app.allocator)
    delete(p.cursors,app.allocator)
    delete(p.passes,app.allocator)
    delete(p.pass_names,app.allocator)
    delete(p.pass_name_lengths,app.allocator)
    if p.sampling {platform.sampler_stop(&p.sampler);p.sampling=false}
    delete(p.stack_samples,app.allocator)
    p.stack_samples=nil
    p.frames,p.zones,p.cursors,p.passes=nil,nil,nil,nil
    p.pass_names,p.pass_name_lengths=nil,nil
}
