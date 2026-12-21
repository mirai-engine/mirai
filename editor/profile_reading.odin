package editor

import "core:fmt"
import "core:slice"
import vmem "core:mem/virtual"
import "mirai:std/base"
import "core:strings"
import "mirai:host"

// The reading of a capture: what its frames say, made once when the capture is
// built and kept in its arena. The profile.* methods answer it and the
// Profiler shows it, so whoever reads an answer and whoever looks at the panel
// name the same frame, the same cause and the same losses.

PROFILE_BUDGET_MS :: base.PROFILE_BUDGET_MS // of a frame at 60 fps: frames are told over it when no other budget is asked for
PROFILE_CAUSE_MS :: 0.3           // ms over its usual time from which what a frame took is an outlier

// What a capture lacks (frames, zones, GPU times) or was measured under (a GPU
// that idled, a wait for the display, a graphics API that checks every call,
// frames that drew stand-ins) that keeps its times from being the cost of its
// frames. With any of them it is not comparable.
Profile_Loss :: enum u8 {No_Frames,Stopped,Zones_Lost,Passes_Lost,Resized,Gpu_Unmeasured,Cold,Vsync,Frame_Limit,Validation,Stand_Ins,Transfers_Lost,Asset_Error}
Profile_Losses :: bit_set[Profile_Loss;u16]

// Where the wall time of a frame went, in ms: wall = work + wait + unknown.
Profile_Split :: struct {
    wall:f64,     // from its start to the start of the next frame
    work:f64,     // of the main thread inside its zones, without its waits
    wait:f64,     // of the main thread for jobs, pacing and a frame slot of the GPU
    unknown:f64,  // inside no zone: in the frame outside its parts, and between frames
    parallel:f64, // summed over the other threads in their jobs: beside the wall time, no part of it
}

Profile_Cause_Kind :: enum u8 {None,Zone,Gpu_Wait,Job_Wait,Pacing,Unknown}

// What a frame took its time in: the zone of the main thread whose own time
// is the most over its usual one, or what the frame waited for, or the time
// no zone covers. Zones nested in another count in the innermost alone, and
// the jobs of the other threads in none.
Profile_Cause :: struct {
    kind:Profile_Cause_Kind,
    frame:int,       // -1: no frame
    name:int,        // Zone index into the names of the capture, -1 without one
    ms,usual_ms:f64, // what it took in the frame, and the median of that over the frames
    outlier:bool,    // ms is over usual_ms by PROFILE_CAUSE_MS; else the frame took what its frames take
    confirmed:bool,  // measured inside what it names; else a hypothesis: nothing names the time, or zones were lost
}

Profile_Reading :: struct {
    losses:Profile_Losses,
    lost_transfers:int,
    loss_texts:[]string, // of each loss in losses, in the order of Profile_Loss
    notes:[]string,      // what else to know before reading the numbers
    spread:base.Profile_Times, // of the wall time of a frame
    worst:int,           // the slowest frame, the first of those that tie; -1 without frames
    bound:[Profile_Bound]int, // frames by what they waited for
    spikes:int,          // frames over twice the median
    gpu_frames:int,      // frames whose GPU times came back
    gpu_unmeasured:int,  // drawn frames of a device whose GPU times did not
    split:Profile_Split, // the mean of the frames
    usual_self:[]f64,    // by name: the median over the frames of the own time of its zones of the main thread
    usual_pass:[]f64,    // by pass name: the median over the frames whose GPU times came back
    usual_wait,usual_jobs,usual_pacing,usual_unknown:f64,
    cause:Profile_Cause, // of the worst frame
}

// Reads the capture again: after it is built, or changed by hand.
profile_read :: proc(c:^Profile_Capture) {
    context.allocator=vmem.arena_allocator(&c.arena)
    r:=&c.reading
    r^={worst=-1,cause={frame=-1,name=-1}}
    n:=len(c.frames)
    r.losses=profile_limits(c.conditions)
    if c.asset_problem!="" {r.losses+={.Asset_Error}}
    if n==0 {r.losses+={.No_Frames}}
    if c.state==.Stopped {r.losses+={.Stopped}}
    if c.lost>0 {r.losses+={.Zones_Lost}}
    if c.lost_passes>0 {r.losses+={.Passes_Lost}}
    if c.run.resized {r.losses+={.Resized}}
    if c.cold>0 {r.losses+={.Cold}}
    drawn:=0
    for f in c.frames {
        r.lost_transfers+=f.transfers.lost
        if f.drawn {drawn+=1}
        if f.gpu_measured {r.gpu_frames+=1}
        r.bound[profile_frame_bound(f)]+=1
    }
    if r.lost_transfers>0 {r.losses+={.Transfers_Lost}}
    if c.conditions.backend!="" && r.gpu_frames<drawn {
        r.gpu_unmeasured=drawn-r.gpu_frames
        r.losses+={.Gpu_Unmeasured}
    }
    r.usual_self=make([]f64,len(c.names))
    r.usual_pass=make([]f64,len(c.pass_names))
    if n>0 {
        walls,wait,pacing,unknown:=make([]f64,n,context.temp_allocator),make([]f64,n,context.temp_allocator),make([]f64,n,context.temp_allocator),make([]f64,n,context.temp_allocator)
        blocked:=make([]f64,n,context.temp_allocator)
        for f,i in c.frames {
            blocked[i]=f64(f.job_wait_ns)/1e6
            split:=profile_frame_split(c,i)
            walls[i],unknown[i]=split.wall,split.unknown
            wait[i],pacing[i]=profile_sane(f64(f.wait_ms)),f64(f.pacing_ns)/1e6
            r.split.wall+=split.wall/f64(n)
            r.split.work+=split.work/f64(n)
            r.split.wait+=split.wait/f64(n)
            r.split.unknown+=split.unknown/f64(n)
            r.split.parallel+=split.parallel/f64(n)
        }
        r.spread=base.profile_times(walls)
        r.worst=r.spread.worst
        for wall in walls {if wall>2*r.spread.p50 {r.spikes+=1}}
        r.usual_wait,r.usual_pacing,r.usual_unknown=base.profile_times(wait).p50,base.profile_times(pacing).p50,base.profile_times(unknown).p50
        r.usual_jobs=base.profile_times(blocked).p50
        // The lower median is zero unless more than half the frames have work.
        // Allocate a dense row only for names that can reach that threshold.
        zones:=c.zones[:profile_main_zones(c)]
        rows:=make([]int,len(c.names),context.temp_allocator)
        for z in zones {if z.self_ns>0 {rows[z.name]+=1}}
        count:=0
        for &row in rows {
            if row<=n/2 {row=-1;continue}
            row=count*n
            count+=1
        }
        own:=make([]f64,count*n,context.temp_allocator)
        for z in zones {
            if at:=rows[z.name];at>=0 {own[at+z.frame]+=f64(z.self_ns)/1e6}
        }
        for at,name in rows {
            if at>=0 {r.usual_self[name]=base.profile_times(own[at:][:n]).p50}
        }
        for values,i in profile_passes_by_name(c) {r.usual_pass[i]=profile_spread(values).p50}
        r.cause=profile_frame_cause(c,r.worst)
    }
    reading_texts(c)
}

// The zones of the main thread come first in a capture, frame by frame.
profile_main_zones :: proc(c:^Profile_Capture) -> (count:int) {
    for f in c.frames {count+=f.zone_count}
    return min(count,len(c.zones))
}

// A time a recorder gave, or zero when it is none.
@(private)
profile_sane :: proc "contextless" (ms:f64) -> f64 {return ms if ms>=0 && ms<1e12 else 0}

profile_frame_split :: proc(c:^Profile_Capture,index:int) -> (s:Profile_Split) {
    f:=c.frames[index]
    covered:i64
    for zone in c.zones[f.zone_first:][:f.zone_count] {
        if zone.depth==1 {covered+=zone.ns}
    }
    s.wall=profile_frame_ms(f)
    s.wait=clamp(f64(f.pacing_ns+f.job_wait_ns)/1e6+profile_sane(f64(f.wait_ms)),0,s.wall)
    s.work=max(f64(clamp(covered,0,f.ns))/1e6-s.wait,0)
    s.unknown=max(s.wall-s.work-s.wait,0)
    s.parallel=f64(f.worker_ns)/1e6
    return
}

profile_frame_cause :: proc(c:^Profile_Capture,index:int) -> (cause:Profile_Cause) {
    r:=&c.reading
    cause={frame=index,name=-1}
    if index<0 || index>=len(c.frames) {cause.frame=-1;return}
    f:=c.frames[index]
    switch profile_frame_bound(f) {
    case .Paced:
        cause.kind,cause.ms,cause.usual_ms=.Pacing,f64(f.pacing_ns)/1e6,r.usual_pacing
    case .Jobs:
        cause.kind,cause.ms,cause.usual_ms=.Job_Wait,f64(f.job_wait_ns)/1e6,r.usual_jobs
    case .Gpu:
        cause.kind,cause.ms,cause.usual_ms=.Gpu_Wait,profile_sane(f64(f.wait_ms)),r.usual_wait
    case .Cpu:
        if len(r.usual_self)!=len(c.names) {break}
        own:=make([]f64,len(c.names),context.temp_allocator)
        for zone in c.zones[f.zone_first:][:f.zone_count] {own[zone.name]+=f64(zone.self_ns)/1e6}
        over,most:=-1,-1
        for ms,i in own {
            if ms<=0 || c.names[i]=="pacing" {continue}
            if over<0 || ms-r.usual_self[i]>own[over]-r.usual_self[over] {over=i}
            if most<0 || ms>own[most] {most=i}
        }
        unknown:=profile_frame_split(c,index).unknown
        zone:=over
        if over<0 || max(own[over]-r.usual_self[over],unknown-r.usual_unknown)<PROFILE_CAUSE_MS {
            // No outlier: what took the most of the frame.
            zone=most
            if most>=0 && own[most]>=unknown {unknown=0}
        } else if own[over]-r.usual_self[over]>=unknown-r.usual_unknown {
            unknown=0
        }
        switch {
        case unknown>0:
            cause.kind,cause.ms,cause.usual_ms=.Unknown,unknown,r.usual_unknown
        case zone>=0:
            cause.kind,cause.name,cause.ms,cause.usual_ms=.Zone,zone,own[zone],r.usual_self[zone]
        }
        // A smaller wait can still account for the largest increase in the frame.
        blocked,slot:=f64(f.job_wait_ns)/1e6,profile_sane(f64(f.wait_ms))
        if blocked-r.usual_jobs>=PROFILE_CAUSE_MS && blocked-r.usual_jobs>cause.ms-cause.usual_ms {
            cause.kind,cause.name,cause.ms,cause.usual_ms=.Job_Wait,-1,blocked,r.usual_jobs
        }
        if slot-r.usual_wait>=PROFILE_CAUSE_MS && slot-r.usual_wait>cause.ms-cause.usual_ms {
            cause.kind,cause.name,cause.ms,cause.usual_ms=.Gpu_Wait,-1,slot,r.usual_wait
        }
    }
    if cause.kind==.Job_Wait && len(f.job_waits)>0 && f.job_waits[0].thread==0 {
        if at,ok:=slice.linear_search(c.names,f.job_waits[0].step);ok {cause.name=at}
    }
    cause.confirmed=c.lost==0 && cause.kind!=.Unknown && cause.kind!=.None
    cause.outlier=cause.ms-cause.usual_ms>=PROFILE_CAUSE_MS
    return
}

profile_over :: proc(c:^Profile_Capture,budget_ms:f32) -> (o:base.Profile_Over) {
    if budget_ms==PROFILE_BUDGET_MS && c.reading.spread.over.budget_ms>0 {return c.reading.spread.over}
    o.budget_ms=f64(budget_ms) if budget_ms>0 else PROFILE_BUDGET_MS
    o.block_first=-1
    block:base.Profile_Block
    for f,i in c.frames {base.profile_over_add(&o,&block,i,profile_frame_ms(f))}
    return
}

// The numbers a cause rests on and the call that confirms or refutes it, in
// the temporary allocator.
profile_cause_text :: proc(c:^Profile_Capture,cause:Profile_Cause) -> (evidence,next:string) {
    if cause.frame<0 || cause.frame>=len(c.frames) || cause.kind==.None {return}
    wall:=profile_frame_ms(c.frames[cause.frame])
    b:=strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b,"Frame %d took %.2f ms",cause.frame,wall)
    switch cause.kind {
    case .Zone:
        fmt.sbprintf(&b,"; %s took %.2f ms of its own in it",c.names[cause.name],cause.ms)
        if cause.outlier {fmt.sbprintf(&b,", %.2f over its usual %.2f",cause.ms-cause.usual_ms,cause.usual_ms)} else {fmt.sbprintf(&b,", as it usually does (%.2f): the frame is no outlier",cause.usual_ms)}
        strings.write_string(&b,". The zones inside it and the jobs of other threads do not count in it")
        next=fmt.tprintf(`profile.zone {{"id":%d,"name":"%s"}} lists the zones inside it and the frames where it took the longest; profile.frames {{"id":%d,"first":%d}} shows the frame zone by zone`,c.id,c.names[cause.name],c.id,cause.frame)
    case .Job_Wait:
        fmt.sbprintf(&b,". The main thread waited %.2f ms for jobs (usual %.2f)",cause.ms,cause.usual_ms)
        if cause.name>=0 {
            w:=c.frames[cause.frame].job_waits[0]
            fmt.sbprintf(&b,". The longest wait was %.2f ms in %s",f64(w.ns)/1e6,w.step)
        } else {strings.write_string(&b,". The waiting step is unknown")}
        next=fmt.tprintf(`profile.frames {{"id":%d,"first":%d,"count":1}} shows job waits and worker activity`,c.id,cause.frame)
    case .Gpu_Wait:
        f:=&c.frames[cause.frame]
        fmt.sbprintf(&b,". The main thread waited %.2f ms (usual %.2f)",cause.ms,cause.usual_ms)
        if f.waits.submitted {
            fmt.sbprintf(&b,". Frame slot for submission %d took %.2f ms",f.waits.submission,f64(f.waits.slot_ns)/1e6)
            if f.waited_frame>=0 {fmt.sbprintf(&b," from frame %d",f.waited_frame)}
        }
        if f.waits.image_ns>0 {fmt.sbprintf(&b,". Image acquisition took %.2f ms",f64(f.waits.image_ns)/1e6)}
        strings.write_string(&b,". No individual GPU pass is proven responsible")
        if f.waited_frame>=0 && f.waits.submitted {
            next=fmt.tprintf(`profile.frames {{"id":%d,"first":%d,"count":1}} shows the earlier submission's work`,c.id,f.waited_frame)
        } else {next="Record from earlier in the route and compare with presentation disabled"}
    case .Pacing:
        fmt.sbprintf(&b,"; %.2f of them waited for the frame limit or the display (usual %.2f): its time is the limit, not a cost",cause.ms,cause.usual_ms)
        next="Record without VSync or a frame limit (settings.set), or in a headless editor"
    case .Unknown:
        fmt.sbprintf(&b,"; %.2f of them ran inside no zone (usual %.2f): in the frame outside its parts, or between frames. Nothing says what ran",cause.ms,cause.usual_ms)
        next=fmt.tprintf(`profile.export {{"id":%d}} writes the trace to read around that frame; the tracy plugin records the zones as they happen`,c.id)
    case .None:
    }
    if c.lost>0 {
        fmt.sbprintf(&b,". A hypothesis: %d zones were lost, and the time of a lost zone counts in the one around it or in none",c.lost)
        next="Record fewer frames so that no zone is lost, and read the cause again"
    }
    return strings.to_string(b),next
}

// What keeps the frame time of a capture from being the cost of its frames:
// waiting for the display or for a limit, a graphics API that checks every
// call, or frames that draw stand-ins. A window paces its frames as the
// graphics settings say; a headless editor does not pace them.
profile_limits :: proc(k:Profile_Conditions) -> (limits:Profile_Losses) {
    if !k.headless && k.vsync {limits+={.Vsync}}
    if !k.headless && k.frame_limit>0 {limits+={.Frame_Limit}}
    if k.validation {limits+={.Validation}}
    if k.pending!={} {limits+={.Stand_Ins}}
    return
}

@(private="file") LIFT_VSYNC :: `settings.set {"settings":{"Graphics_Settings":{"vsync":false}}} turns it off`
@(private="file") LIFT_FRAME_LIMIT :: `settings.set {"settings":{"Graphics_Settings":{"frame_limit":0}}} lifts the limit`

// Why profile.capture does not measure with limits, and how to lift each; "" without them.
profile_refusal :: proc(limits:Profile_Losses) -> string {
    if limits=={} {return ""}
    lifts:=make([dynamic]string,context.temp_allocator)
    if .Vsync in limits {append(&lifts,"VSync is on: " + LIFT_VSYNC)}
    if .Frame_Limit in limits {append(&lifts,"frames are limited: " + LIFT_FRAME_LIMIT)}
    if .Validation in limits {append(&lifts,"graphics API validation is on: open the editor without --validation")}
    if .Stand_Ins in limits {append(&lifts,"the frames draw stand-ins for what is still being made, the pending of engine.status: advance waits for it, or wait until it is 0")}
    return fmt.tprintf("The frame time would not be the cost of the frame: %s. A headless editor (mirai session start) paces nothing; allow_limited:true measures anyway, with comparable:false",strings.join(lifts[:],"; ",context.temp_allocator))
}

// What a loss of the capture says and how to record without it, in the allocator of the context.
@(private="file")
loss_text :: proc(c:^Profile_Capture,loss:Profile_Loss) -> string {
    k:=c.conditions
    switch loss {
    case .No_Frames: return "No frame was recorded: in a manual editor frames only run when asked to (advance, engine.step, editor.input)"
    case .Stopped: return fmt.aprintf("Stopped after %d of %d frames: what the rest would have said is missing; record again and let it end",len(c.frames),c.requested)
    case .Zones_Lost: return fmt.aprintf("%d zones were lost: their time counts in the zone around them or in none, so no cause is confirmed; record fewer frames",c.lost)
    case .Passes_Lost: return fmt.aprintf("%d GPU pass details lost. Record fewer frames.",c.lost_passes)
    case .Asset_Error: return c.asset_problem
    case .Transfers_Lost: return fmt.aprintf("%d transfer events lost. Byte totals remain available. Record fewer frames.",c.reading.lost_transfers)
    case .Resized: return "Render size changed during recording. Keep the viewport size fixed."
    case .Gpu_Unmeasured: return fmt.aprintf("%d drawn frames lack GPU times (a submission did not come back): gpu_ms and gpu leave them out",c.reading.gpu_unmeasured)
    case .Cold: return fmt.aprintf("%d of %d frames began more than %v after the previous frame ended. The GPU may have slowed while idle. Use profile.capture with advance to warm up and record consecutive frames",c.cold,len(c.frames),PROFILE_SETTLE_GAP)
    case .Vsync: return "VSync was on: the frame time includes the wait for the display; " + LIFT_VSYNC
    case .Frame_Limit: return fmt.aprintf("Frames were limited to %d a second: the frame time is the limit, not the cost; %s",k.frame_limit,LIFT_FRAME_LIMIT)
    case .Validation: return "Graphics API validation was on: CPU and GPU times are inflated; open the editor without --validation"
    case .Stand_Ins: return fmt.aprintf("The frames drew stand-ins for %s: neither the times nor what was drawn are those of the scene; advance waits for it",api_pending_text(k.pending))
    }
    return ""
}

// The losses of the capture and what else to know before reading its numbers.
@(private="file")
reading_texts :: proc(c:^Profile_Capture) {
    r:=&c.reading
    k:=c.conditions
    frames:=len(c.frames)
    losses:=make([dynamic]string)
    for loss in Profile_Loss {
        if loss in r.losses {append(&losses,loss_text(c,loss))}
    }
    r.loss_texts=losses[:]
    notes:=make([dynamic]string)
    if k.optimization!="Speed" && k.optimization!="Aggressive" {
        append(&notes,fmt.aprintf("The engine is built with -o:%s: times are not those of a release; mirai build engine --release builds it at Speed before measuring",strings.to_lower(k.optimization,context.temp_allocator)))
    }
    if k.write_checks {append(&notes,"MIRAI_CHECK_WRITES is on: every function of the loops checks what it writes")}
    if k.thermal>.Nominal {append(&notes,fmt.aprintf("The system ran %v while it recorded: it lowers the clocks of the CPU and the GPU, so the times are not the cost of the frames; let it cool and record again",k.thermal))}
    append(&notes,..c.loaded)
    if k.headless && !k.manual {append(&notes,"Headless: no display, so pacing and vsync do not apply")}
    if k.manual {append(&notes,"Manual editor: frames run on request, so the wait between them is left out and a frame time is the work of that frame")}
    if k.backend=="" {append(&notes,"No GPU: render and gpu are empty")}
    if c.unsettled {
        append(&notes,fmt.aprintf("The frames were still getting faster after %d frames (%v) run to let the GPU reach its clock: another program loads it or the scene gets cheaper as it runs; a second capture says whether the time holds",c.warmup,PROFILE_SETTLE_MAX))
    } else if c.warmup>0 {
        append(&notes,fmt.aprintf("%d frames ran before recording, until their times settled",c.warmup))
    }
    if frames>0 && r.bound[.Paced]*2>=frames {
        append(&notes,fmt.aprintf("%d of %d frames wait for pacing (frame_limit %d, vsync %v): the frame time is the limit, not the cost; read cpu_ms, or lift the limit with settings.set",r.bound[.Paced],frames,k.frame_limit,k.vsync))
    } else if frames>0 && r.bound[.Gpu]*2>=frames {
        append(&notes,fmt.aprintf("%d of %d frames spent at least a quarter of their time waiting for a frame slot or image. Check profile.frames for the earlier submission and acquisition time",r.bound[.Gpu],frames))
        if .Vsync in r.losses {append(&notes,"VSync may contribute to the wait. Repeat with VSync disabled to isolate presentation.")}
    }
    if len(c.pass_names)==1 && c.pass_names[0]=="frame" {append(&notes,"The GPU of this backend is measured per frame, not per pass: gpu has the whole frame only")}
    if r.spikes>0 {append(&notes,fmt.aprintf("%d frames took more than twice the median: profile.frames shows the worst with their zones",r.spikes))}
    if frames>0 && frames<30 {append(&notes,"Fewer than 30 frames: percentiles are rough")}
    r.notes=notes[:]
}

// ---------------------------------------------------------------- loads

// What the Profiler shows of a load beside the notes profile.load gives of it.
Profile_Load_Reading :: struct {
    ready_ms,resident_ms,elapsed_ms:f64, // wall time since it began
    control_frame:int,
    control_ms:f64,
    summed_ms:f64, // of the phases timed on several job workers at once: beside the wall time, no part of it
}

profile_load_reading :: proc(l:host.Load_Summary) -> (r:Profile_Load_Reading) {
    r.ready_ms,r.resident_ms,r.elapsed_ms=l.ready_ms,l.resident_ms,l.elapsed_ms
    r.control_frame,r.control_ms=l.control_frame,l.control_ms
    for phase in l.phases {
        if phase.summed {r.summed_ms+=phase.ms}
    }
    return
}
