package editor

import "core:fmt"
import "core:math"
import vmem "core:mem/virtual"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:platform"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/jobs"

// Captures of frames that the profile.* methods record and answer about. A
// capture keeps, in its own arena, every frame with its zones and the times of
// the renderer and the GPU, and the conditions it was measured in: two
// captures only compare when those are the same.

PROFILE_CAPTURES :: 8
PROFILE_DEPTH_MAX :: 64
// The zones of the frame itself, children of "frame" on the main thread.
PROFILE_PARTS :: [?]string{"platform","watch","game","editor","audio","render","pacing","memory","extract"}

// A GPU that idled runs its first frames at a lower clock, in steps of a few
// hundred ms, and lowers it again after a second or two without frames: a
// capture that advances records once the frames that ran back to back up to
// it stopped getting faster.
PROFILE_IGNORED :: 16 // zones and parts left out of the totals at once
PROFILE_RECENT :: 1024                      // frames the API ran last that are kept to tell
PROFILE_SETTLE_SPAN :: time.Second          // of those frames, longer than a step of the clock
PROFILE_SETTLE_FRAMES :: 8                  // at least, when they take longer
PROFILE_SETTLE_GAP :: 500*time.Millisecond  // between two frames, past which the earlier do not count
PROFILE_SETTLE_TOLERANCE :: 0.03            // the later half of the span may be faster than the earlier by this fraction
PROFILE_SETTLE_MAX :: 5*time.Second         // of frames run to settle before recording anyway

Profile_State :: enum u8 {Recording,Done,Stopped}

Profile_Conditions :: struct {
    optimization:string, // of the engine: None, Minimal, Size, Speed, Aggressive
    debug:bool,
    write_checks:bool,   // MIRAI_CHECK_WRITES: every function of the loops checks what it writes
    validation:bool,     // of the graphics API
    samples:bool,        // CPU stack sampling was requested, even if unavailable
    frame_only:bool,     // one GPU interval for the frame, without timing individual passes
    backend,device,device_type:string,
    mode:string,
    headless,manual:bool,
    window:[2]int,       // pixels of the drawable
    render:[2]int,       // pixels the scene is rendered at
    preset:string,
    ray_tracing:string,  // effective ray tracer: Hardware or Software
    resolution:u32,
    vsync:bool,
    frame_limit:u32,
    refresh_hz:f32,      // of the display the window is on; 0 when unknown
    document:string,
    entities:int,
    workers:int,         // threads of the job system besides the main one
    pending:host.App_Pending, // what the frames drew stand-ins for when the recording began or ended (view_pending)
    thermal:platform.Thermal_State, // the hottest the system said it ran when the recording began or ended (macOS); past Nominal it lowers the clocks
}

// Identifies the run separately from the settings that must match across builds.
Profile_Run :: struct {
    engine,project:string, // fingerprints of the binaries loaded by this session
    pipeline_store:string, // what the device read at startup, not a hit for each variant
    camera:Record_Manifest_Camera,
    tick_before:u64,
    resized:bool,
    library_generation:int, // of the code of this session when it began: a reload after it moves the code its samples name
}

Profile_Frame_Record :: struct {
    start_ns,ns:i64,    // the frame zone, since the first frame began
    between_ns:i64,     // from its end to the start of the next one: what runs between frames
    pacing_ns:i64,
    wait_ms,gpu_ms:f32, // the wait for a frame slot, and the sum of its own GPU passes
    gpu_measured:bool,  // every submission of the frame gave back its passes
    submissions:int,    // of the frame to the GPU whose passes came back, a command buffer each
    render_prepare_ms,render_record_ms,render_end_ms:f32,
    drawn:bool,
    generated:bool,     // it drew an image shown before its own
    presented,intervals:int, // images given to the display since the frame before, and the intervals between them
    interval_total_ms,interval_square:f64, // their sum and the sum of their squares
    latency_ms:f32,
    zone_first,zone_count:int, // its zones of the main thread, by start
    pass_first,pass_count:int,
    worker_ns,job_wait_ns:i64, // worker activity and main-thread counter waits
    workers:[]Profile_Worker,
    job_waits:[]Profile_Job_Wait,
    waits:rhi.Frame_Waits,
    waited_frame:int, // previous submission in this capture, -1 if outside it
    jobs:int,
    memory:host.Profile_Memory, // at its end, of a capture with memory
    counted:bool,       // counts came back with its passes
    counts:gpu.Frame_Counts,
    allocations,allocated_bytes:u64, // what the allocator of the application gave in it
    sources:[]Profile_Allocation,
    load:host.Load_Frame,
    transfers:gpu.Transfer_Report,
    lost_zones,lost_passes:u64,
}

Profile_Job_Wait :: struct {
    frame,thread:int,
    activity:host.Profile_Activity,
    step:string, // empty when the counter was awaited outside a known step
    start_ns,ns:i64, // relative to the start of the capture, whole interval
}

Profile_Worker :: struct {busy_ns,wait_ns:i64}

// Exclusive requests of a finished zone. A worker's step is its submitter, even when
// another step waited for that job. The frame is the one in which the zone closed.
Profile_Allocation :: struct {
    frame,thread:int,
    activity:host.Profile_Activity,
    operation,step,plugin:string,
    count,bytes:u64,
}

Profile_Zone_Record :: struct {
    name,frame,thread,depth:int,
    start_ns,ns,self_ns:i64,
}

Profile_Pass_Record :: struct {
    name:int,
    start_ns,ns:i64, // where it ran on the GPU, on the clock of the zones
    commands:rhi.Pass_Commands,
    pressure:rhi.Pipeline_Pressure,
}

// A stack sample: when, on which ring, and its addresses, the innermost first.
Profile_Stack_Record :: struct {
    ns:i64, // on the clock of the zones of its capture
    thread:int,
    frames:[]uintptr,
}

Profile_Capture :: struct {
    arena:vmem.Arena,
    id:int, // 0: the slot is free
    label:string,
    state:Profile_State,
    requested:int,
    memory:bool, // it sampled the memory at the end of each frame
    conditions:Profile_Conditions,
    run:Profile_Run,
    frames:[]Profile_Frame_Record,
    zones:[]Profile_Zone_Record, // the main thread frame by frame, then the other threads
    names:[]string,
    owners:[]Profile_Zone_Owner, // by name: who declares the loop function of that name
    passes:[]Profile_Pass_Record,
    pass_names:[]string,
    threads:int,
    lost:u64,
    lost_passes:u64,
    largest_sources:[]Profile_Allocation, // capture-wide, limited to the API maximum
    source_count:int,
    samples:[]Profile_Stack_Record, // stacks of the threads with rings, when it asked for them (profile.samples)
    sampled:bool,                   // it asked for them and the sampler ran
    sampling_failed:bool,           // it asked for them and the sampler could not start
    samples_lost:int,
    sample_period_us:int,
    sample_stopped_ns:i64, // the sampler's cost, summed over the samples: threads stopped
    sample_unwind_ns:i64,  // and unwinding, on the sampler's thread
    warmup:int,      // frames run before recording until they stopped getting faster
    unsettled:bool,  // they were still getting faster after PROFILE_SETTLE_MAX
    cold:int,        // frames that began more than PROFILE_SETTLE_GAP after the previous frame ended
    after_ns:i64,    // a manual editor: when the frame the API ran before the first ended, from when the first began
    loaded:[]string, // what else loaded the GPU when the frames began (workspace.gpu_load)
    traffic:[]gpu.Pass_Traffic, // what the passes of the views of the last frame read and write by what they declare (gpu.renderer_traffic)
    traffic_views:int,
    asset_problem:string, // a load failed during this recording
    reading:Profile_Reading, // what it says, read once it is built (profile_read)
}

Profile_Sample :: struct {end:time.Tick,ms,gpu_ms:f32} // a frame the API ran

Profiles :: struct {
    graph:^Profiler_Graph, // allocated on the first call graph, stable through frame_end
    baseline:^Profile_Memory_Snapshot,
    captures:[PROFILE_CAPTURES]Profile_Capture,
    next_id:int,
    recording:int, // id of the capture being recorded; 0: none
    recent:[PROFILE_RECENT]Profile_Sample, // a ring, the newest at (recent_count-1)%PROFILE_RECENT
    recent_count:int,
    // The zones and parts of the main thread left out of the totals of the
    // panel and of the answers, by their names cut as the panel cuts them.
    ignored:[PROFILE_IGNORED][PROFILER_NAME]u8,
    ignored_length:[PROFILE_IGNORED]u8,
    ignored_count:int,
    ignored_revision:u64,
}

// A name as the panel keeps it: its first PROFILER_NAME bytes.
@(private)
profile_ignored_key :: proc "contextless" (name:string) -> string {return name[:min(len(name),PROFILER_NAME)]}

// Whether name is left out of the totals.
profile_is_ignored :: proc(p:^Profiles,name:string) -> bool {
    key:=profile_ignored_key(name)
    for i in 0..<p.ignored_count {
        if string(p.ignored[i][:p.ignored_length[i]])==key {return true}
    }
    return false
}

// Leaves name out of the totals, or takes it back; false when PROFILE_IGNORED are left out already.
profile_ignore :: proc(p:^Profiles,name:string,ignore:bool) -> bool {
    key:=profile_ignored_key(name)
    for i in 0..<p.ignored_count {
        if string(p.ignored[i][:p.ignored_length[i]])!=key {continue}
        if !ignore {
            last:=p.ignored_count-1
            p.ignored[i],p.ignored_length[i]=p.ignored[last],p.ignored_length[last]
            p.ignored_count=last
            p.ignored_revision+=1
        }
        return true
    }
    if !ignore || key=="" {return true}
    if p.ignored_count==PROFILE_IGNORED {return false}
    p.ignored_length[p.ignored_count]=u8(copy(p.ignored[p.ignored_count][:],key))
    p.ignored_count+=1
    p.ignored_revision+=1
    return true
}

profile_include_all :: proc(p:^Profiles) {
    if p.ignored_count==0 {return}
    p.ignored_count=0
    p.ignored_revision+=1
}

// The names left out of the totals, in the temporary allocator.
profile_ignored_names :: proc(p:^Profiles) -> []string {
    names:=make([]string,p.ignored_count,context.temp_allocator)
    for &name,i in names {name=strings.clone(string(p.ignored[i][:p.ignored_length[i]]),context.temp_allocator)}
    return names
}

// Whether name is one of names, cut as the panel cuts it.
profile_name_in :: proc "contextless" (names:[]string,name:string) -> bool {
    key:=profile_ignored_key(name)
    for other in names {if other==key {return true}}
    return false
}

profiles_destroy :: proc(s:^Session) {
    if pg:=s.profiles.graph;pg!=nil {free(pg,pg.owner)}
    profile_snapshot_free(s.profiles.baseline)
    for &c in s.profiles.captures {profile_capture_free(&c)}
    s.profiles={}
}

@(private)
profile_capture_free :: proc(c:^Profile_Capture) {
    if c.id!=0 {vmem.arena_destroy(&c.arena)}
    c^={}
}

// Keeps with the capture what else loaded the GPU when its frames began.
profile_loaded_set :: proc(c:^Profile_Capture,warnings:[]string) {
    if len(warnings)==0 {return}
    c.loaded=make([]string,len(warnings),vmem.arena_allocator(&c.arena))
    for warning,i in warnings {c.loaded[i]=strings.clone(warning,vmem.arena_allocator(&c.arena))}
}

profile_find :: proc(s:^Session,id:int) -> ^Profile_Capture {
    ps:=&s.profiles
    best:^Profile_Capture
    for &c in ps.captures {
        if c.id==0 {continue}
        if id>0 && c.id==id {return &c}
        if id<=0 && c.state!=.Recording && (best==nil || c.id>best.id) {best=&c}
    }
    return id<=0?best:nil
}

// Starts recording frames into a new capture, which replaces the oldest when
// all are taken. Fails while another records.
profile_begin :: proc(s:^Session,frames:int,label:string,memory:=false,samples:=false,frame_only:=false) -> (c:^Profile_Capture,error:string) {
    profile_collect(s)
    ps:=&s.profiles
    if ps.recording!=0 {return nil,fmt.tprintf("Capture %d is still recording; profile.stop ends it",ps.recording)}
    if problem:=host.assets_load_problem(s.app.assets);problem!="" {return nil,problem}
    for &slot in ps.captures {
        if slot.id==0 {c=&slot;break}
        if c==nil || slot.id<c.id {c=&slot}
    }
    profile_capture_free(c)
    if vmem.arena_init_growing(&c.arena)!=nil {return nil,"No memory for a capture"}
    ps.next_id+=1
    c.id=ps.next_id
    c.requested,c.memory=frames,memory
    context.allocator=vmem.arena_allocator(&c.arena)
    c.label=strings.clone(label)
    c.conditions=profile_conditions(s)
    c.conditions.samples,c.conditions.frame_only=samples,frame_only
    c.run=profile_run(s)
    if !host.profile_start(s.app,frames,memory=memory,samples=samples,frame_only=frame_only) {
        profile_capture_free(c)
        return nil,"The recorder could not reserve its memory"
    }
    ps.recording=c.id
    // On the clock of the zones until profile_build moves it to the first frame; none ran: since time began.
    before:time.Tick
    if ps.recent_count>0 {before=ps.recent[(ps.recent_count-1)%PROFILE_RECENT].end}
    c.after_ns=time.duration_nanoseconds(time.tick_diff({},before))-host.profile_epoch_ns(s.app)
    return c,""
}

// Turns a recording that ended into its capture.
profile_collect :: proc(s:^Session) {
    ps:=&s.profiles
    if ps.recording==0 || s.app.profiler.recording {return}
    c:=profile_find(s,ps.recording)
    ps.recording=0
    if c==nil {return}
    recording:=host.profile_recording(s.app)
    c.state=recording.complete?.Done:.Stopped
    // What the last frames asked for and found being made, as what the first ones found.
    end:=view_pending(s)
    c.conditions.pending={max(c.conditions.pending.programs,end.programs),max(c.conditions.pending.pipelines,end.pipelines),max(c.conditions.pending.assets,end.assets)}
    c.conditions.thermal=max(c.conditions.thermal,platform.thermal_state())
    context.allocator=vmem.arena_allocator(&c.arena)
    c.asset_problem=strings.clone(host.assets_load_problem(s.app.assets))
    profile_traffic_keep(c,s.app.renderer)
    profile_build(c,recording,s.app)
}

// What the passes of the last frame read and write, kept with the capture:
// the frames of a capture draw the same views, so the last one says it of all.
@(private)
profile_traffic_keep :: proc(c:^Profile_Capture,r:^gpu.Renderer) {
    if r==nil {return}
    traffic:[gpu.RENDER_PASS_CAPACITY*2]gpu.Pass_Traffic
    count,views:=gpu.renderer_traffic(r,traffic[:])
    c.traffic=make([]gpu.Pass_Traffic,count)
    for pass,i in traffic[:count] {c.traffic[i]=pass;c.traffic[i].name=strings.clone(pass.name)}
    c.traffic_views=views
}

@(private)
profile_conditions :: proc(s:^Session) -> (c:Profile_Conditions) {
    app:=s.app
    c.optimization=fmt.aprint(ODIN_OPTIMIZATION_MODE)
    c.debug=ODIN_DEBUG
    c.write_checks=core.CHECK_WRITES
    c.mode=fmt.aprint(s.mode)
    c.headless=s.headless
    if st:=api_state(s);st!=nil {c.manual=st.manual}
    c.window={int(app.drawable.x),int(app.drawable.y)}
    if app.platform!=nil {c.refresh_hz=platform.window_refresh_rate(app.platform)}
    if app.device!=nil {
        info:=rhi.device_info(app.device)
        c.backend,c.device,c.device_type=fmt.aprint(info.backend),strings.clone(info.name),fmt.aprint(info.type)
        c.validation=info.features.validation
    }
    if app.renderer!=nil {
        stats:=gpu.renderer_stats(app.renderer)
        c.render={int(stats.render_width),int(stats.render_height)}
        c.ray_tracing=strings.clone("Hardware" if app.renderer.hardware_rt else "Software")
    }
    if g:=graphics_settings(s);g!=nil {
        c.preset=strings.clone(graphics_quality_label(erender.graphics_quality_of(g^)))
        c.resolution,c.vsync,c.frame_limit=g.resolution,g.vsync,g.frame_limit
    }
    current:=status(s)
    c.document,c.entities=strings.clone(current.document),current.entities
    c.workers=max(jobs.worker_count(&app.jobs)-1,0)
    c.pending=view_pending(s)
    c.thermal=platform.thermal_state()
    return
}

@(private)
profile_run :: proc(s:^Session) -> (run:Profile_Run) {
    if s.engine_stamp!="" {run.engine=fmt.aprintf("%016x",base.hash64(transmute([]u8)s.engine_stamp))}
    if s.library_stamp!="" {run.project=fmt.aprintf("%016x",base.hash64(transmute([]u8)s.library_stamp))}
    run.library_generation=s.library_generation
    if d:=s.app.device;d!=nil {run.pipeline_store=fmt.aprint(rhi.device_stats(d).pipeline_store)}
    if r:=run_find(s,0);r!=nil {
        if t:=core.world_storage_of(run_ref(s,r),core.Time);t!=nil {run.tick_before=t.tick}
    }
    return
}

// What a recording left, ordered and with the time of every zone without its children.
@(private)
profile_build :: proc(c:^Profile_Capture,recording:host.Profile_Recording,app:^host.App) {
    c.threads,c.lost=recording.threads,recording.lost
    c.lost_passes=recording.lost_passes
    numbers:=make(map[u32]int,len(recording.frames),context.temp_allocator)
    for frame,i in recording.frames {numbers[frame.number]=i}
    c.frames=make([]Profile_Frame_Record,len(recording.frames))
    epoch:=i64(max(i64))
    for zone in recording.zones {
        if zone.thread==0 && zone.depth==0 && zone.name=="frame" {epoch=min(epoch,zone.start)}
    }
    if epoch==max(i64) {
        for zone in recording.zones {epoch=min(epoch,zone.start)}
    }
    c.after_ns-=epoch
    // Stacks on the clock of the zones, moved as they are to the first frame.
    c.sampled=recording.samples_asked && !recording.samples_failed
    c.sampling_failed=recording.samples_asked && recording.samples_failed
    c.samples_lost,c.sample_period_us=max(recording.samples_lost,0),recording.sample_period_us
    c.sample_stopped_ns,c.sample_unwind_ns=recording.sample_stopped_ns,recording.sample_unwind_ns
    if app!=nil && len(recording.samples)>0 {
        c.samples=make([]Profile_Stack_Record,len(recording.samples))
        for &sample,i in recording.samples {
            c.samples[i]={
                ns=base.profile_clock_ns(&app.profiler.profile,sample.clock)-epoch,
                thread=int(sample.slot),
                frames=slice.clone(sample.frames[:sample.depth]),
            }
        }
    }

    // Zones end inner first, so what the children of a zone took is known when it ends.
    selfs:=make([]i64,len(recording.zones),context.temp_allocator)
    children:=make([][PROFILE_DEPTH_MAX]i64,max(c.threads,1),context.temp_allocator)
    for zone,i in recording.zones {
        if int(zone.thread)>=len(children) {continue}
        depth:=min(int(zone.depth),PROFILE_DEPTH_MAX-2)
        sums:=&children[zone.thread]
        selfs[i]=max(zone.duration-sums[depth+1],0)
        sums[depth+1]=0
        sums[depth]+=zone.duration
    }

    ids:=make(map[string]int,64,context.temp_allocator)
    names:=make([dynamic]string)
    name_of :: proc(ids:^map[string]int,names:^[dynamic]string,name:string) -> int {
        if index,found:=ids[name];found {return index}
        index:=len(names)
        copied:=strings.clone(name)
        append(names,copied)
        ids[copied]=index
        return index
    }
    main:=make([dynamic]Profile_Zone_Record,0,len(recording.zones),context.temp_allocator)
    workers:=make([dynamic]Profile_Zone_Record,0,len(recording.zones),context.temp_allocator)
    sources:=make([dynamic]Profile_Allocation,context.temp_allocator)
    waits:=make([dynamic]Profile_Job_Wait,context.temp_allocator)
    for zone,i in recording.zones {
        frame,found:=numbers[zone.frame]
        if !found || zone.duration<0 {continue}
        if zone.allocations!=0 || zone.name==jobs.WAIT_ZONE {
            origin:=host.profile_origin(zone)
            step,plugin:string
            if app!=nil && app.info!=nil && origin.step_id>0 && int(origin.step_id)<=len(app.info.steps) {
                caller:=app.info.steps[origin.step_id-1]
                at:=name_of(&ids,&names,caller.name)
                step,plugin=names[at],caller.plugin
            }
            if zone.allocations!=0 {
                operation:=name_of(&ids,&names,zone.name)
                append(&sources,Profile_Allocation{frame,int(zone.thread),origin.activity,
                    names[operation],step,strings.clone(plugin),zone.allocations,zone.allocated_bytes})
            }
            if zone.name==jobs.WAIT_ZONE {
                append(&waits,Profile_Job_Wait{frame,int(zone.thread),origin.activity,step,zone.start-epoch,zone.duration})
            }
        }
        if zone.thread==0 && zone.depth==0 && zone.name=="frame" {
            c.frames[frame].start_ns,c.frames[frame].ns=zone.start-epoch,zone.duration
            continue
        }
        record:=Profile_Zone_Record{name_of(&ids,&names,zone.name),frame,int(zone.thread),int(zone.depth),zone.start-epoch,zone.duration,selfs[i]}
        if zone.name==jobs.WAIT_ZONE {record.self_ns=0}
        if zone.thread==0 {
            append(&main,record)
            if zone.depth==1 && zone.name=="pacing" {c.frames[frame].pacing_ns+=zone.duration}
            if zone.name==jobs.WAIT_ZONE {c.frames[frame].job_wait_ns+=zone.duration}
        } else {
            append(&workers,record)
        }
    }
    // A worker can finish between the drain of its ring and the next frame.
    if len(waits)>0 {
        slice.stable_sort_by(waits[:],proc(a,b:Profile_Job_Wait) -> bool {
            if a.frame!=b.frame {return a.frame<b.frame}
            if a.thread==0 && b.thread!=0 {return true}
            if a.thread!=0 && b.thread==0 {return false}
            return a.ns>b.ns
        })
        kept:=slice.clone(waits[:])
        for wait,i in kept {
            f:=&c.frames[wait.frame]
            f.job_waits=kept[i-len(f.job_waits):i+1]
        }
    }
    if len(sources)>0 {
        slice.stable_sort_by(sources[:],proc(a,b:Profile_Allocation) -> bool {
            if a.frame!=b.frame {return a.frame<b.frame}
            return a.bytes>b.bytes
        })
        by_frame:=slice.clone(sources[:])
        for source,i in by_frame {
            f:=&c.frames[source.frame]
            f.sources=by_frame[i-len(f.sources):i+1]
        }
        c.source_count=len(sources)
        slice.stable_sort_by(sources[:],proc(a,b:Profile_Allocation) -> bool {return a.bytes>b.bytes})
        c.largest_sources=slice.clone(sources[:min(len(sources),64)])
    }
    slice.sort_by(main[:],proc(a,b:Profile_Zone_Record) -> bool {
        if a.frame!=b.frame {return a.frame<b.frame}
        if a.start_ns!=b.start_ns {return a.start_ns<b.start_ns}
        return a.depth<b.depth
    })
    c.zones=make([]Profile_Zone_Record,len(main)+len(workers))
    copy(c.zones,main[:])
    copy(c.zones[len(main):],workers[:])
    c.names=names[:]
    c.owners=make([]Profile_Zone_Owner,len(names))
    if app!=nil && app.info!=nil {
        // The plugin is kept in the capture: the library that named it may be reloaded.
        for name,i in names {
            c.owners[i]=profile_zone_owner(app.info.steps,name)
            c.owners[i].plugin=strings.clone(c.owners[i].plugin)
            c.owners[i].file=strings.clone(c.owners[i].file) // the library that wrote it can be reloaded
        }
    }
    // Renderer stats describe the last submission, even when a frame drew several views.
    begin,has_begin:=ids["frame begin"]
    charged:=-1
    #reverse for &zone,i in c.zones[:len(main)] {
        frame:=&c.frames[zone.frame]
        if has_begin && zone.name==begin && charged!=zone.frame {
            waits:=recording.frames[zone.frame].waits
            zone.self_ns=max(zone.self_ns-waits.slot_ns-waits.image_ns,0)
            charged=zone.frame
        }
        frame.zone_first=i
        frame.zone_count+=1
    }

    pass_ids:=make(map[int]int,64,context.temp_allocator)
    pass_names:=make([dynamic]string)
    c.passes=make([]Profile_Pass_Record,len(recording.passes))
    for pass,i in recording.passes {
        index,found:=pass_ids[pass.name]
        if !found {
            index=len(pass_names)
            append(&pass_names,strings.clone(host.profile_pass_name(app,pass.name)))
            pass_ids[pass.name]=index
        }
        c.passes[i]={index,pass.start_ns-epoch,max(pass.end_ns-pass.start_ns,0),pass.commands,pass.pressure}
    }
    c.pass_names=pass_names[:]
    camera:=recording.first_camera
    c.run.camera={camera.position,camera.forward,camera.up,camera.fov_y}
    sized:=false
    prior:=0
    for frame,i in recording.frames {
        // The previous frame can belong to another viewport, e.g. on entering Play.
        if frame.drawn && frame.render_width>0 {
            size:=[2]int{int(frame.render_width),int(frame.render_height)}
            if !sized {c.conditions.render=size;sized=true}
            if c.conditions.render!=size {c.run.resized=true}
        }
        record:=&c.frames[i]
        record.waits,record.waited_frame=frame.waits,-1
        if frame.waits.submitted {
            n:=frame.waits.submission
            for prior<i && recording.frames[prior].device_end<=n {prior+=1}
            if prior<i && recording.frames[prior].device_first<=n {record.waited_frame=prior}
        }
        record.wait_ms,record.gpu_ms,record.gpu_measured=frame.render_wait_ms,frame.gpu_ms,host.profile_gpu_measured(frame)
        record.submissions=int(frame.gpu_submissions)
        record.render_prepare_ms,record.render_record_ms,record.render_end_ms=frame.render_prepare_ms,frame.render_record_ms,frame.render_end_ms
        record.drawn=frame.drawn
        record.generated,record.presented,record.intervals=frame.generated,int(frame.presented),int(frame.intervals)
        record.interval_total_ms,record.interval_square,record.latency_ms=frame.interval_total_ms,frame.interval_square,frame.latency_ms
        record.pass_first,record.pass_count=frame.pass_first,frame.pass_count
        record.memory=frame.memory
        record.load=frame.load
        record.transfers=frame.transfers
        if len(frame.transfers.events)>0 {
            record.transfers.events=slice.clone(frame.transfers.events)
        }
        record.lost_zones,record.lost_passes=frame.lost_zones,frame.lost_passes
        record.counted=frame.counted
        record.counts=frame.counts
        record.allocations,record.allocated_bytes=frame.allocations,frame.allocated_bytes
    }
    profile_cold_count(c)
    // A manual editor waits for the next request between frames: that is not part of a frame.
    if !c.conditions.manual {
        for i in 0..<len(c.frames)-1 {
            record:=&c.frames[i]
            record.between_ns=max(c.frames[i+1].start_ns-(record.start_ns+record.ns),0)
        }
    }
    profile_worker_times(c,workers[:])
    profile_read(c)
}

// Jobs close on the frame in which they finish. Charge each frame only its overlap,
// excluding counter waits and the gaps between requests of a manual editor.
@(private)
profile_worker_times :: proc(c:^Profile_Capture,zones:[]Profile_Zone_Record) {
    count:=max(c.threads-1,0)
    if count==0 {return}
    times:=make([]Profile_Worker,count*len(c.frames))
    for &f,i in c.frames {f.workers=times[i*count:][:count]}
    for z in zones {
        waiting:=c.names[z.name]==jobs.WAIT_ZONE
        if z.thread>count || z.thread<=0 || z.depth!=0 && !waiting {continue}
        if z.depth==0 && !waiting {c.frames[z.frame].jobs+=1}
        for i:=z.frame;i>=0;i-=1 {
            f:=&c.frames[i]
            end:=f.start_ns+f.ns+f.between_ns
            if end<=z.start_ns {break}
            ns:=max(min(end,z.start_ns+z.ns)-max(f.start_ns,z.start_ns),0)
            w:=&f.workers[z.thread-1]
            if waiting {
                w.wait_ns+=ns
                if z.depth>0 {w.busy_ns-=ns}
            } else {w.busy_ns+=ns}
        }
    }
    for &f in c.frames {
        for &w in f.workers {
            // A parent still running at capture stop has no completed zone.
            w.busy_ns=max(w.busy_ns,0)
            f.worker_ns+=w.busy_ns
        }
    }
}

// Counts in c.cold the frames that began more than PROFILE_SETTLE_GAP after
// the end of the one before: those a manual editor ran call by call (engine.step,
// editor.input, play.step), after which the GPU may have slowed. In a
// manual editor the first one counts after the frame before the capture too.
@(private)
profile_cold_count :: proc(c:^Profile_Capture) {
    c.cold=0
    gap:=i64(PROFILE_SETTLE_GAP/time.Nanosecond)
    if c.conditions.manual && len(c.frames)>0 && c.frames[0].start_ns-c.after_ns>gap {c.cold+=1}
    for i in 1..<len(c.frames) {
        if c.frames[i].start_ns-(c.frames[i-1].start_ns+c.frames[i-1].ns)>gap {c.cold+=1}
    }
}

// ---------------------------------------------------------------- settling

// Keeps a frame the API ran, which began at start.
profile_sample :: proc(s:^Session,start:time.Tick) {
    ps:=&s.profiles
    end:=time.tick_now()
    sample:=Profile_Sample{end=end,ms=f32(time.duration_milliseconds(time.tick_diff(start,end)))}
    if s.app.renderer!=nil {sample.gpu_ms=gpu.renderer_stats(s.app.renderer).gpu_ms}
    ps.recent[ps.recent_count%PROFILE_RECENT]=sample
    ps.recent_count+=1
}

// Runs frames until those that ran back to back up to now stopped getting
// faster, for up to PROFILE_SETTLE_MAX: how many it ran and whether they did.
@(private)
profile_settle :: proc(s:^Session,dt:f32) -> (frames:int,settled:bool) {
    start:=time.tick_now()
    for {
        if profile_settled(profile_recent(s),time.tick_now()) {return frames,true}
        // The frames free the temporary memory: nothing above outlives them.
        if time.tick_since(start)>=PROFILE_SETTLE_MAX || api_frames(s,1,dt)==0 || s.quit {return frames,false}
        frames+=1
    }
}

// The frames the API ran last, oldest first.
@(private)
profile_recent :: proc(s:^Session) -> []Profile_Sample {
    ps:=&s.profiles
    kept:=min(ps.recent_count,PROFILE_RECENT)
    recent:=make([]Profile_Sample,kept,context.temp_allocator)
    for &sample,i in recent {sample=ps.recent[(ps.recent_count-kept+i)%PROFILE_RECENT]}
    return recent
}

// Whether a manual editor lacks a recent stretch of settled, consecutive frames.
profile_cold :: proc(manual:bool,recent:[]Profile_Sample) -> bool {
    return manual && (len(recent)==0 || !profile_settled(recent,recent[len(recent)-1].end))
}

// Whether the frames that ran back to back up to now, oldest first, stopped
// getting faster: over the last PROFILE_SETTLE_SPAN of them, or all of them
// when PROFILE_RECENT fill less, the medians of the frame and GPU times of the
// later half are not below those of the earlier by more than PROFILE_SETTLE_TOLERANCE.
profile_settled :: proc(samples:[]Profile_Sample,now:time.Tick) -> bool {
    n:=len(samples)
    if n<PROFILE_SETTLE_FRAMES || time.tick_diff(samples[n-1].end,now)>PROFILE_SETTLE_GAP {return false}
    duration :: proc(ms:f32) -> time.Duration {return time.Duration(f64(ms)*f64(time.Millisecond))}
    first:=n-1
    for {
        span:=time.tick_diff(samples[first].end,samples[n-1].end)+duration(samples[first].ms)
        if span>=PROFILE_SETTLE_SPAN && n-first>=PROFILE_SETTLE_FRAMES {break}
        if first==0 {
            if n<PROFILE_RECENT {return false}
            break
        }
        if time.tick_diff(samples[first-1].end,samples[first].end)-duration(samples[first].ms)>PROFILE_SETTLE_GAP {return false}
        first-=1
    }
    medians :: proc(samples:[]Profile_Sample) -> (ms,gpu_ms:f64) {
        frame,gpu:=make([]f64,len(samples),context.temp_allocator),make([]f64,len(samples),context.temp_allocator)
        for sample,i in samples {frame[i],gpu[i]=f64(sample.ms),f64(sample.gpu_ms)}
        return profile_spread(frame).p50,profile_spread(gpu).p50
    }
    middle:=(first+n)/2
    earlier_ms,earlier_gpu:=medians(samples[first:middle])
    later_ms,later_gpu:=medians(samples[middle:])
    keep:=1-PROFILE_SETTLE_TOLERANCE
    return later_ms>=earlier_ms*keep && later_gpu>=earlier_gpu*keep
}

// ---------------------------------------------------------------- analysis

Profile_Bound :: enum u8 {Cpu,Gpu,Paced,Jobs}

// The milliseconds of a frame as the one who plays sees it: the frame and what ran until the next.
profile_frame_ms :: proc(f:Profile_Frame_Record) -> f64 {return f64(f.ns+f.between_ns)/1e6}

// The largest measured wait when it took at least a quarter of the frame.
profile_frame_bound :: proc(f:Profile_Frame_Record) -> Profile_Bound {
    total:=profile_frame_ms(f)
    if total<=0 {return .Cpu}
    pacing,blocked,gpu:=f64(f.pacing_ns)/1e6,f64(f.job_wait_ns)/1e6,profile_sane(f64(f.wait_ms))
    if max(pacing,blocked,gpu)<total/4 {return .Cpu}
    if pacing>=max(blocked,gpu) {return .Paced}
    if blocked>=gpu {return .Jobs}
    return .Gpu
}

// The time of the main thread that was not waiting.
profile_frame_cpu_ms :: proc(f:Profile_Frame_Record) -> f64 {
    return max(profile_frame_ms(f)-f64(f.pacing_ns+f.job_wait_ns)/1e6-f64(f.wait_ms),0)
}

profile_spread :: proc(values:[]f64) -> base.Profile_Times {
    return base.profile_times(slice.clone(values,context.temp_allocator))
}

// Rounded to the microsecond, which is what a time in milliseconds needs and keeps the answer short.
profile_ms :: proc(ms:f64) -> f32 {return f32(math.round(ms*1000)/1000)}

// The zones of one name and thread kind, frame by frame.
Profile_Aggregate :: struct {
    name:int,
    worker:bool,      // on the threads of the job system besides the main one
    calls:int,
    frames_present:int,
    total,self:[]f64, // ms per frame
}

profile_aggregate :: proc(c:^Profile_Capture,allocator:=context.temp_allocator) -> []Profile_Aggregate {
    context.allocator=allocator
    index:=make(map[int]int,len(c.names)*2)
    list:=make([dynamic]Profile_Aggregate)
    for zone in c.zones {
        key:=zone.name*2+(zone.thread!=0?1:0)
        at,found:=index[key]
        if !found {
            at=len(list)
            append(&list,Profile_Aggregate{name=zone.name,worker=zone.thread!=0,total=make([]f64,len(c.frames)),self=make([]f64,len(c.frames))})
            index[key]=at
        }
        a:=&list[at]
        a.calls+=1
        if a.total[zone.frame]==0 && zone.ns>0 {a.frames_present+=1}
        a.total[zone.frame]+=f64(zone.ns)/1e6
        a.self[zone.frame]+=f64(zone.self_ns)/1e6
    }
    return list[:]
}

profile_is_part :: proc(name:string) -> bool {
    parts:=PROFILE_PARTS
    for part in parts {if part==name {return true}}
    return false
}

// The time of each pass of the GPU in each frame whose GPU times came back.
profile_passes_by_name :: proc(c:^Profile_Capture,allocator:=context.temp_allocator) -> [][]f64 {
    context.allocator=allocator
    measured:=profile_gpu_frames(c)
    values:=make([][]f64,len(c.pass_names))
    for &v in values {v=make([]f64,measured)}
    i:=0
    for frame in c.frames {
        if !frame.gpu_measured {continue}
        for pass in c.passes[frame.pass_first:][:frame.pass_count] {values[pass.name][i]+=f64(pass.ns)/1e6}
        i+=1
    }
    return values
}

// Of each pass by name, the most commands of each kind a frame recorded in
// it and the worst that its pipelines asked of a core.
profile_pass_commands :: proc(c:^Profile_Capture,allocator:=context.temp_allocator) -> (most:[]rhi.Pass_Commands,pressure:[]rhi.Pipeline_Pressure) {
    most=make([]rhi.Pass_Commands,len(c.pass_names),allocator)
    pressure=make([]rhi.Pipeline_Pressure,len(c.pass_names),allocator)
    for frame in c.frames {
        for pass in c.passes[frame.pass_first:][:frame.pass_count] {
            most[pass.name]=rhi.pass_commands_add(most[pass.name],pass.commands,most=true)
            pressure[pass.name]=rhi.pipeline_pressure_worst(pressure[pass.name],pass.pressure)
        }
    }
    return
}

// Of the frames, the most commands of each kind one recorded over all its
// passes, and the most command buffers one submitted.
profile_frame_commands :: proc(c:^Profile_Capture) -> (most:rhi.Pass_Commands,command_buffers:int) {
    for frame in c.frames {
        sum:rhi.Pass_Commands
        for pass in c.passes[frame.pass_first:][:frame.pass_count] {sum=rhi.pass_commands_add(sum,pass.commands)}
        most=rhi.pass_commands_add(most,sum,most=true)
        command_buffers=max(command_buffers,frame.submissions)
    }
    return
}


profile_gpu_frames :: proc(c:^Profile_Capture) -> (measured:int) {
    for frame in c.frames {if frame.gpu_measured {measured+=1}}
    return
}

// The GPU time of each frame whose GPU times came back.
profile_gpu_ms :: proc(c:^Profile_Capture,allocator:=context.temp_allocator) -> []f64 {
    values:=make([dynamic]f64,0,len(c.frames),allocator)
    for frame in c.frames {if frame.gpu_measured {append(&values,f64(frame.gpu_ms))}}
    return values[:]
}

// Who declares the loop function a zone measures: the game of the project,
// a plugin or the engine. A zone that measures no loop function (a part of
// the frame, a job) has none: zero.
Profile_Owner :: enum u8 {Game=1,Plugin,Engine}
// file and line: where its procedure is (core.Step_Info), when the build wrote it.
Profile_Zone_Owner :: struct {owner:Profile_Owner,plugin:string,file:string,line:int}

profile_zone_owner :: proc(steps:[]core.Step_Info,name:string) -> Profile_Zone_Owner {
    for step in steps {
        if step.name!=name {continue}
        if step.game {return {owner=.Game,file=step.file,line=step.line}}
        if step.plugin!="" {return {.Plugin,step.plugin,step.file,step.line}}
        return {owner=.Engine,file=step.file,line=step.line}
    }
    return {}
}
