package host

import "core:fmt"
import "core:strings"
import "core:time"
import render "mirai:render"

// What a load says of its pipelines one by one: the records the renderer
// keeps of those asked for between its open and its end
// (render/pipeline_log.odin). They are read when someone asks about the load,
// never by a frame.

// Where a load lies among the records of the pipelines of the renderer.
Load_Pipeline_Span :: struct {
    from:u64,  // render.renderer_pipelines_asked as it opened; 0 for the first of a player, which counts the start of the renderer
    until:u64, // as it ended; 0 while it loads
    missing_at_control:int, // at the first frame with local control: pipelines its frames had asked for, and shaders of programs, not in place
}

@(private)
load_pipelines_open :: proc(app:^App,r:^Load_Record) {r.pipeline_span.from=render.renderer_pipelines_asked(app.renderer)}

@(private)
load_pipelines_close :: proc(app:^App,r:^Load_Record) {r.pipeline_span.until=render.renderer_pipelines_asked(app.renderer)}

// The first frame with local control: what it drew a stand-in for.
@(private)
load_pipelines_control :: proc(app:^App,r:^Load_Record) {
    pending:=app_pending(app)
    r.pipeline_span.missing_at_control=pending.programs+pending.pipelines
}

// The records of the pipelines asked for while the last load of kind loaded,
// the oldest first, in allocator. since: those asked for after it ended too,
// up to now, which is what the route after it asked for. lost: those of them
// the renderer no longer keeps. started: the tick the times of the load count
// from.
load_pipeline_records :: proc(app:^App,kind:Load_Kind,since:=false,allocator:=context.temp_allocator) -> (records:[]render.Pipeline_Record,lost:u64,started:time.Tick) {
    r:=&app.load_profile.records[kind]
    if r.state==.None || app.renderer==nil {return}
    started=r.started
    from,until:=r.pipeline_span.from,r.pipeline_span.until
    if since || r.state==.Loading {until=render.renderer_pipelines_asked(app.renderer)}
    if until<=from {return}
    out,error:=make([]render.Pipeline_Record,min(int(until-from),render.PIPELINE_RECORDS),allocator)
    if error!=nil {return nil,until-from,started}
    count:int
    count,lost=render.renderer_pipeline_records(app.renderer,from,until,out)
    return out[:count],lost,started
}

// What a load says of the waits for its pipelines, in the temporary
// allocator; "" when no frame waited or went without one and none was asked
// ahead.
load_pipeline_waits_note :: proc(s:Load_Summary) -> string {
    v:=s.pipeline_records
    b:=strings.builder_make(context.temp_allocator)
    sentence :: proc(b:^strings.Builder,format:string,args:..any) {
        if strings.builder_len(b^)>0 {strings.write_string(b,". ")}
        fmt.sbprintf(b,format,..args)
    }
    if v.waited>0 {
        sentence(&b,"The thread of the frames waited %.0f ms for the driver to make %d pipelines (wall time; the driver took %.0f ms over its threads)",
            time.duration_milliseconds(v.blocked),v.waited,time.duration_milliseconds(v.driver))
    }
    if v.late>0 {
        sentence(&b,"%d pipelines went in place after a frame needed them, which drew without them for up to %.0f ms",v.late,time.duration_milliseconds(v.without))
    }
    if v.ahead>0 {
        sentence(&b,"%d were asked ahead of the frames",v.ahead)
        if v.ahead_idle>0 {fmt.sbprintf(&b,", %d of them taken by no pass yet",v.ahead_idle)}
    }
    if v.pending>0 {sentence(&b,"%d are still being made",v.pending)}
    if s.control_frame>0 && s.pipelines_missing_at_control>0 {
        sentence(&b,"At the first frame with control %d pipelines or programs were not in place: their materials drew as their rows",s.pipelines_missing_at_control)
    }
    if s.pipeline_records_lost>0 {sentence(&b,"%d older records of its pipelines are gone",s.pipeline_records_lost)}
    return strings.to_string(b)
}
