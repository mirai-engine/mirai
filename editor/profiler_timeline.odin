package editor

import "core:fmt"
import "core:hash"
import "mirai:std/jobs"
import mm "mirai:std/math"
import "mirai:ui"

// The timeline of the frame shown of a capture, a section of the Profiler
// that folds: in the CPU tab the zones of the main thread by depth and, under
// them, a row for each other thread that ran in the frame; in the GPU tab the
// passes of the frame where they ran. Its bars are read once when the frame
// or the tab changes, and a press on one spreads it over the track.

PROFILER_BARS :: 512         // bars of a timeline; the zones past them are counted, not drawn
PROFILER_TIMELINE_DEPTH :: 8 // rows of the main thread, one a depth; deeper zones are those of profile.frames

@(private="file") ROW :: f32(14)    // of a row, in points
@(private="file") STEP :: ROW+1     // from a row to the next
@(private="file") RULER :: f32(14)  // of the times under the rows
@(private="file") GUTTER :: f32(30) // of the names of the threads
@(private="file") INK :: ui.Color{20,22,26,255}

Profiler_Bar :: struct {
    name:i32,       // into the names of the capture; of a pass, into its pass names
    row:u8,
    category:Profiler_Category, // of a pass
    idle:bool,      // a wait for a job counter or for the pacing: no work
    start,end:f32,  // ms since the frame began, cut to what the timeline spans
    ms,self_ms:f32, // of the whole zone or pass, which can begin before the frame and end after it
}

Profiler_Timeline :: struct {
    capture,frame:int, // what it is of; capture 0: nothing read
    gpu:bool,          // the passes of the frame, else its zones
    count:int,
    main_rows:int,     // of the main thread
    rows:int,          // with one for each other thread that ran in the frame
    threads:[PROFILER_WORKERS]u8, // the thread of each of those rows
    start,span:f32,    // ms since the frame began: what the track spans
    zoom:[2]f32,       // ms since the frame began: what the track shows of it; equal: all
    hot:int,           // the bar under the pointer; -1: none
    hidden:int,        // zones with no row or no room among the bars
    bars:[PROFILER_BARS]Profiler_Bar,
}

// Reads the bars of a frame of the capture when the timeline holds another.
// The jobs of the other threads close in the frame they end in: the frame
// takes those that overlap it, cut to it, so a job that spans frames shows in
// each, and their waits for a counter are bars of their own over them.
@(private)
profiler_timeline_read :: proc(p:^Live_Profiler,c:^Profile_Capture,frame:int,gpu:bool) {
    t:=&p.timeline
    if t.capture==c.id && t.frame==frame && t.gpu==gpu {return}
    t.capture,t.frame,t.gpu=c.id,frame,gpu
    t.count,t.main_rows,t.rows,t.start,t.span,t.zoom,t.hot,t.hidden=0,0,0,0,0,{},-1,0
    if frame<0 || frame>=len(c.frames) {return}
    f:=&c.frames[frame]
    add :: proc(t:^Profiler_Timeline,bar:Profiler_Bar) {
        if t.count>=PROFILER_BARS {t.hidden+=1;return}
        t.bars[t.count]=bar
        t.count+=1
    }
    ms :: proc "contextless" (ns:i64) -> f32 {return f32(f64(ns)/1e6)}
    if gpu {
        passes:=c.passes[f.pass_first:][:f.pass_count]
        if len(passes)==0 {return}
        first,last:=max(i64),min(i64)
        for pass in passes {first,last=min(first,pass.start_ns),max(last,pass.start_ns+pass.ns)}
        t.start,t.span,t.rows=ms(first-f.start_ns),ms(last-first),1
        // One bar a pass, in their order: a bar and its pass share their place.
        for pass in passes {
            add(t,{name=i32(pass.name),category=profiler_category(c.pass_names[pass.name]),start=ms(pass.start_ns-f.start_ns),end=ms(pass.start_ns+pass.ns-f.start_ns),ms=ms(pass.ns)})
        }
        return
    }
    span:=f.ns+f.between_ns
    t.span=ms(span)
    for zone in c.zones[f.zone_first:][:f.zone_count] {
        row:=zone.depth-1
        if row<0 || row>=PROFILER_TIMELINE_DEPTH {t.hidden+=1;continue}
        start,end:=clamp(zone.start_ns-f.start_ns,0,span),clamp(zone.start_ns+zone.ns-f.start_ns,0,span)
        if end<=start {continue}
        name:=c.names[zone.name]
        add(t,{name=i32(zone.name),row=u8(row),idle=name==jobs.WAIT_ZONE || (zone.depth==1 && name==PROFILE_PARTS[PROFILER_PART_PACING]),start=ms(start),end=ms(end),ms=ms(zone.ns),self_ms=ms(zone.self_ns)})
        t.main_rows=max(t.main_rows,row+1)
    }
    used:[PROFILER_THREADS]bool
    workers:=t.count
    for zone in c.zones[profile_main_zones(c):] {
        waiting:=c.names[zone.name]==jobs.WAIT_ZONE
        if zone.thread<=0 || zone.depth!=0 && !waiting {continue}
        start,end:=max(zone.start_ns,f.start_ns),min(zone.start_ns+zone.ns,f.start_ns+span)
        if end<=start {continue}
        if zone.thread>=PROFILER_THREADS {t.hidden+=1;continue}
        used[zone.thread]=true
        // Its thread until the rows are known.
        add(t,{name=i32(zone.name),row=u8(zone.thread),idle=waiting,start=ms(start-f.start_ns),end=ms(end-f.start_ns),ms=ms(zone.ns),self_ms=ms(zone.self_ns)})
    }
    // A row for each thread that ran in the frame and no other, in their order.
    NONE :: 255
    rows:[PROFILER_THREADS]u8
    t.rows=t.main_rows
    for thread in 1..<PROFILER_THREADS {
        rows[thread]=NONE
        if !used[thread] || t.rows-t.main_rows>=PROFILER_WORKERS {continue}
        t.threads[t.rows-t.main_rows]=u8(thread)
        rows[thread]=u8(t.rows)
        t.rows+=1
    }
    kept:=workers
    for bar in t.bars[workers:t.count] {
        row:=rows[bar.row]
        if row==NONE {t.hidden+=1;continue}
        t.bars[kept]=bar
        t.bars[kept].row=row
        kept+=1
    }
    t.count=kept
}

// What the track shows, in ms since the frame began.
@(private)
profiler_timeline_range :: proc "contextless" (t:^Profiler_Timeline) -> (from,to:f32) {
    if t.zoom[1]>t.zoom[0] {return t.zoom[0],t.zoom[1]}
    return t.start,t.start+max(t.span,1e-6)
}

// Where the bars go in the rect of the timeline: beside the names of the
// threads and over the times.
@(private)
profiler_timeline_track :: proc "contextless" (t:^Profiler_Timeline,rect:ui.Rect) -> ui.Rect {
    gutter:=f32(0) if t.gpu else GUTTER
    return {rect.x+gutter,rect.y,max(rect.w-gutter,1),f32(t.rows)*STEP}
}

@(private)
profiler_timeline_height :: proc "contextless" (t:^Profiler_Timeline) -> f32 {return f32(t.rows)*STEP+RULER}

// Where a bar is drawn in the track, cut to it: a pixel wide at least, and
// never past its edges. false when the track shows none of it.
@(private)
profiler_bar_rect :: proc "contextless" (t:^Profiler_Timeline,bar:^Profiler_Bar,track:ui.Rect) -> (rect:ui.Rect,shown:bool) {
    from,to:=profiler_timeline_range(t)
    start,end:=max(bar.start,from),min(bar.end,to)
    if end<=start {return}
    scale:=track.w/(to-from)
    width:=clamp((end-start)*scale,1,track.w)
    x:=clamp(track.x+(start-from)*scale,track.x,track.x+track.w-width)
    return {x,track.y+f32(bar.row)*STEP,width,ROW},true
}

// The bar under a point of the track: of two at it, the wait over the job it is in; -1 when none.
@(private)
profiler_timeline_hit :: proc "contextless" (t:^Profiler_Timeline,track:ui.Rect,point:[2]f32) -> int {
    hit:=-1
    for &bar,i in t.bars[:t.count] {
        rect,shown:=profiler_bar_rect(t,&bar,track)
        if !shown || !ui.rect_contains(rect,point) {continue}
        if hit<0 || bar.idle && !t.bars[hit].idle {hit=i}
    }
    return hit
}

// What a bar says under the pointer: its whole time, and of a pass what it sent to the GPU.
@(private)
profiler_bar_text :: proc(c:^Profile_Capture,t:^Profiler_Timeline,index:int) -> string {
    bar:=&t.bars[index]
    f:=&c.frames[t.frame]
    if t.gpu {
        return fmt.tprintf("%s: %.3f ms, %s",c.pass_names[bar.name],bar.ms,profiler_commands_detail(c.passes[f.pass_first+index].commands))
    }
    name:=c.names[bar.name]
    switch {
    case name==jobs.WAIT_ZONE: return fmt.tprintf("%s: %.3f ms waiting for a job counter",name,bar.ms)
    case bar.idle:             return fmt.tprintf("%s: %.3f ms waiting for the frame limit or the display",name,bar.ms)
    case int(bar.row)>=t.main_rows:
        thread:=t.threads[int(bar.row)-t.main_rows]
        // A job that began before the frame or ended after it.
        if bar.end-bar.start<bar.ms-0.0005 {return fmt.tprintf("%s on worker %d: %.3f ms, %.3f of them in this frame",name,thread,bar.ms,bar.end-bar.start)}
        return fmt.tprintf("%s on worker %d: %.3f ms",name,thread,bar.ms)
    }
    owner:=profiler_owner_name(c.owners[bar.name].owner,c.owners[bar.name].plugin) if int(bar.name)<len(c.owners) else ""
    if owner!="" {return fmt.tprintf("%s (%s): %.3f ms, %.3f of its own",name,owner,bar.ms,bar.self_ms)}
    return fmt.tprintf("%s: %.3f ms, %.3f of its own",name,bar.ms,bar.self_ms)
}

// The section: its title folds it, and folded it takes its title alone. The
// bar under the pointer says its name and its time, and a press spreads it
// over the track; a press on it again, or on no bar, shows the whole frame.
@(private)
profiler_timeline_rows :: proc(s:^Session,c:^Profile_Capture) {
    p:=s.profiler
    g:=s.gui
    ctx:=g.ctx
    frame:=int(p.shown.number)
    if frame>=len(c.frames) {return}
    f:=&c.frames[frame]
    gpu:=g.layout.profiler_tab==.Gpu
    note:=fmt.tprintf("index %d, %s ms",frame,profiler_ms_text(f.gpu_ms if gpu else f32(profile_frame_ms(f^))))
    if !profiler_fold(s,.Timeline,"GPU timeline" if gpu else "Timeline",note) {return}
    profiler_timeline_read(p,c,frame,gpu)
    t:=&p.timeline
    small,faint:=ui.metric(ctx,"font_small"),ui.tone(ctx,"text_faint")
    if gpu && !f.gpu_measured {ui.label(ctx,"A submission of the frame did not come back",small,faint)}
    if t.count==0 {
        ui.label(ctx,"The GPU reported no passes of this frame" if gpu else "The frame kept no zones",small,faint)
        return
    }
    id:=ui.id(ctx,"profiler_timeline")
    it:=drawing(g,id,ui.GROW,ui.fixed(profiler_timeline_height(t)),profiler_timeline_draw,s)
    t.hot=-1
    if rect,found:=ui.widget_rect(ctx,id);found && it.hot {
        t.hot=profiler_timeline_hit(t,profiler_timeline_track(t,rect),ctx.pointer)
        if t.hot>=0 {ui.tooltip(ctx,profiler_bar_text(c,t,t.hot))}
    }
    if it.clicked {profiler_timeline_zoom(t,t.hot)}
    if t.hidden>0 {ui.label(ctx,fmt.tprintf("%d more zones in profile.frames",t.hidden),ui.metric(ctx,"font_caption"),faint)}
}

// Spreads a bar over the track; the bar the track already shows alone, or none, shows the whole frame again.
@(private)
profiler_timeline_zoom :: proc "contextless" (t:^Profiler_Timeline,bar:int) {
    zoom:[2]f32
    if bar>=0 && bar<t.count {zoom={t.bars[bar].start,t.bars[bar].end}}
    t.zoom={} if zoom==t.zoom else zoom
}

// A color of its own for each name, among muted hues.
@(private="file")
zone_color :: proc(name:string) -> ui.Color {
    return ui.rgb_color(mm.hsv_to_rgb({f32(hash.fnv32a(transmute([]u8)name)%360)/360,0.45,0.78}))
}

@(private)
profiler_timeline_draw :: proc(ctx:^ui.Context,rect:ui.Rect,user:rawptr) {
    s:=(^Session)(user)
    t:=&s.profiler.timeline
    c:=profile_find(s,t.capture) if t.capture>0 else nil
    if c==nil || t.count==0 {return}
    track:=profiler_timeline_track(t,rect)
    axis:=ui.metric(ctx,"font_axis")
    faint:=ui.tone(ctx,"text_faint")
    ui.draw_rounded(ctx,track,ui.metric(ctx,"radius_control"),ui.tone(ctx,"well"))
    for i in 1..<4 {ui.draw_rect(ctx,{track.x+track.w*f32(i)/4,track.y,1,track.h},ui.color_alpha(faint,40))}
    if !t.gpu {
        if t.main_rows>0 {ui.draw_text(ctx,"main",rect.x,track.y+2,axis,faint)}
        for thread,k in t.threads[:t.rows-t.main_rows] {
            ui.draw_text(ctx,fmt.tprintf("w%d",thread),rect.x,track.y+f32(t.main_rows+k)*STEP+2,axis,faint)
        }
        if t.main_rows>0 && t.rows>t.main_rows {ui.draw_rect(ctx,{track.x,track.y+f32(t.main_rows)*STEP-1,track.w,1},ui.tone(ctx,"row_rule"))}
    }
    names:=c.pass_names if t.gpu else c.names
    colors:=PROFILER_CATEGORY_COLORS
    // The work first: a wait for a counter shows over the job it is in.
    for idle in ([2]bool{false,true}) {
        for &bar,i in t.bars[:t.count] {
            if bar.idle!=idle || int(bar.name)>=len(names) {continue}
            r,shown:=profiler_bar_rect(t,&bar,track)
            if !shown {continue}
            name:=names[bar.name]
            color:=colors[bar.category] if t.gpu else zone_color(name)
            if idle {color=profiler_mix(ui.tone(ctx,"well"),faint,0.55)}
            // Neighbors that have the room part by a pixel.
            ui.draw_rect(ctx,{r.x,r.y,r.w-1 if r.w>=3 else r.w,r.h},color)
            if ui.text_width(&ctx.font,name,axis)+7<r.w {ui.draw_text(ctx,name,r.x+3,r.y+2,axis,ui.tone(ctx,"text") if idle else INK)}
            if i==t.hot {ui.draw_rect_lines(ctx,r,1,ui.tone(ctx,"text"))}
        }
    }
    from,to:=profiler_timeline_range(t)
    y:=track.y+track.h+3
    ui.draw_text(ctx,fmt.tprintf("%.2f",from),track.x,y,axis,faint)
    end:=fmt.tprintf("%.2f ms",to)
    ui.draw_text(ctx,end,track.x+track.w-ui.text_width(&ctx.font,end,axis),y,axis,faint)
}
