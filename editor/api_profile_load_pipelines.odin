package editor

import "core:strings"
import "core:time"
import "mirai:host"
import "mirai:render"
import "mirai:render/abi"

// profile.load with variants: each pipeline the renderer was asked for since
// the load began (render.Pipeline_Record), with its times since the load
// began. Read only for the call that asks.

Api_Profile_Load_Variant :: struct {
    name:string `mirai:"label=Its stage, or the shader of its program, then its constants"`,
    asker:render.Pipeline_Asker `mirai:"label=Who asked first: Frame a pass that needed it to draw; Ahead what arrived in the scene, before a draw needed it; Readback a draw read back at once; Start the start of the renderer; Feature the first frame that needed a feature left for later; Tracer a change of the tracer of the rays; Deferred a generic stage no run bound, made after the start behind the frames"`,
    feature:string `mirai:"label=The optional feature it is made for (glass, decals, previews, debug); empty for none"`,
    state:render.Pipeline_Record_State,
    cache_hit:bool `mirai:"label=The driver confirmed it came from the pipelines kept across runs; false is a compile, or a backend that confirms none"`,
    after_resident:bool `mirai:"label=Asked for after the load ended: by the route after it"`,
    asked_ms:f32 `mirai:"label=Since the load began. Negative times belong to startup before the first scene opened"`,
    needed_ms:f32 `mirai:"label=A frame first needed it; 0: none did before it was in place"`,
    started_ms,ended_ms:f32 `mirai:"label=Into and out of the driver; 0 while not"`,
    placed_ms:f32 `mirai:"label=Where the frames find it; 0 while not"`,
    used_ms:f32 `mirai:"label=First bind in a command list, measured from load start. Zero when no bind was observed"`,
    driver_ms:f32 `mirai:"label=What the driver took for it, on its own thread"`,
    waited_ms:f32 `mirai:"label=What the thread of the frames waited for it; several of a batch wait at once, so their sum is not wall time"`,
    missing_frames:int `mirai:"label=Frames drawn without it after one needed it, when none waited for it: up to the frame it went in place, or to the last frame drawn while it is not; 0 once refused or dropped"`,
}
Api_Profile_Load_Variants :: struct {
    asked:int `mirai:"label=Pipelines asked for across the load and route, including lost records"`,
    after_resident:int `mirai:"label=Of the retained records, asked for after the load ended"`,
    blocked_ms:f32 `mirai:"label=Wall time the thread of the frames waited for the driver since the load began: overlapping waits count once"`,
    blocked_after_ms:f32 `mirai:"label=Of it, after the load ended"`,
    lost:int `mirai:"label=Records the renderer no longer keeps: it keeps the last 1024"`,
    list:[]Api_Profile_Load_Variant `mirai:"label=In the order they were asked for"`,
}

// A record as profile.load lists it, in the allocator of the context. started:
// when the load began. now and frames: the time and the frames the renderer
// had drawn (render.renderer_frames) when the record was read.
@(private)
profile_load_variant :: proc(r:^render.Pipeline_Record,started,now:time.Tick,frames:u64) -> (v:Api_Profile_Load_Variant) {
    ms :: proc(started,at:time.Tick) -> f32 {return f32(time.duration_milliseconds(time.tick_diff(started,at))) if at!={} else 0}
    names:=abi.RENDER_FEATURE_NAMES
    v.name=strings.clone(render.pipeline_record_name(r))
    v.asker,v.state,v.cache_hit=r.asker,r.state,r.kept
    if r.featured {v.feature=names[r.feature]}
    v.asked_ms,v.needed_ms=ms(started,r.asked),ms(started,r.needed)
    v.started_ms,v.ended_ms,v.placed_ms,v.used_ms=ms(started,r.started),ms(started,r.ended),ms(started,r.placed),ms(started,r.used)
    ended:=r.ended if r.ended!={} else now
    if r.started!={} {v.driver_ms=f32(time.duration_milliseconds(time.tick_diff(r.started,ended)))}
    if r.waited!={} {v.waited_ms=f32(time.duration_milliseconds(time.tick_diff(r.waited,ended)))}
    // One refused or dropped will not be in place: it stops counting frames.
    if r.waited=={} && r.needed!={} {
        #partial switch r.state {
        case .Placed:              v.missing_frames=int(r.placed_frame-r.needed_frame)
        case .Asked,.Making,.Made: v.missing_frames=int(frames-r.needed_frame)
        }
    }
    return
}

// The pipelines asked for since the last load of kind began, in the temporary allocator.
@(private)
profile_load_variants :: proc(s:^Session,kind:host.Load_Kind,resident_ms:f32,done:bool) -> (out:Api_Profile_Load_Variants) {
    context.allocator=context.temp_allocator
    records,lost,started:=host.load_pipeline_records(s.app,kind,since=true)
    now,frames:=time.tick_now(),render.renderer_frames(s.app.renderer)
    out.asked,out.lost=len(records)+int(lost),int(lost)
    out.list=make([]Api_Profile_Load_Variant,len(records))
    after:=len(records)
    for &r,i in records {
        out.list[i]=profile_load_variant(&r,started,now,frames)
        out.list[i].after_resident=done && out.list[i].asked_ms>resident_ms
        if out.list[i].after_resident && after==len(records) {after=i}
    }
    out.after_resident=len(records)-after
    out.blocked_ms=f32(time.duration_milliseconds(render.pipeline_records_summary(records,now).blocked))
    out.blocked_after_ms=f32(time.duration_milliseconds(render.pipeline_records_summary(records[after:],now).blocked))
    return
}
