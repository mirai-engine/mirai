package main

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"
import "mirai:rhi"
import "mirai:std/serial"

// What the frames of the profile of a view recorded and declared: the same
// on any machine for the same frames, so a change of the cost on one GPU can
// be told from a change of the work, and two GPUs compared by it.
Render_Metrics :: struct {
    commands:rhi.Pass_Commands, // the most a frame recorded over all its passes
    command_buffers:int,        // the most a frame submitted
    traffic:Bench_Traffic,      // analytic: what the passes of the last frame declare they read and write
    passes:[]Render_Pass_Counts, // the GPU passes of Render_Measure.passes, in their order
    thermal:string,             // the hottest the system said it ran while it measured (macOS): Nominal, Fair, Serious, Critical; Unknown elsewhere
}

Render_Pass_Counts :: struct {
    name:string,
    commands:rhi.Pass_Commands,    // the most a frame recorded in it
    pressure:rhi.Pipeline_Pressure, // the worst a pipeline bound in it asks of a core
}

// The metrics of the summary profile.capture gave with details.
render_metrics_of :: proc(summary:string) -> (m:Render_Metrics) {
    Read :: struct {
        conditions:struct {thermal:string},
        commands:rhi.Pass_Commands,
        command_buffers:int,
        traffic:Bench_Traffic,
        gpu:[]Render_Pass_Counts,
    }
    read:Read
    if serial.text_decode(summary,&read,skip_unknown=true)!="" {return}
    return {read.commands,read.command_buffers,read.traffic,read.gpu,read.conditions.thermal}
}

// A measure taken while the system lowered its clocks for heat: its cost is
// not that of the frames. Fair warns; Serious and Critical also keep the
// run from being saved as a base.
render_thermal_check :: proc(report:^Render_Report,r:^Render_Run,label:string,m:Render_Measure) {
    switch m.metrics.thermal {
    case "","Unknown","Nominal": return
    case "Fair":
    case: r.loaded=true
    }
    append(&report.warnings,fmt.aprintf("%s %s %s: the system ran %s while it measured and lowers the clocks for heat: the cost is not that of the frames; let it cool and measure again",label,render_size_text(m.size,m.scale),m.view,m.metrics.thermal))
}

// The percents of --scales: from 25 to 100, each once.
render_scales_parse :: proc(text:string) -> (scales:[]int,problem:string) {
    list:=make([dynamic]int)
    for part in strings.split(text,",",context.temp_allocator) {
        scale,ok:=strconv.parse_int(strings.trim_space(part),10)
        if !ok || scale<25 || scale>100 {return nil,fmt.tprintf("--scales are percents of the lines of the views from 25 to 100 (100: Native), not '%s'",part)}
        if slice.contains(list[:],scale) {return nil,fmt.tprintf("--scales has %d twice",scale)}
        append(&list,scale)
    }
    return list[:],""
}

// A size and a scale as the check says them, and as it names files.
render_size_text :: proc(size:[2]int,scale:int) -> string {
    if scale>=100 || scale==0 {return fmt.tprintf("%dx%d",size.x,size.y)}
    return fmt.tprintf("%dx%d %d%%",size.x,size.y,scale)
}

render_size_name :: proc(size:[2]int,scale:int) -> string {
    if scale>=100 || scale==0 {return fmt.tprintf("%dx%d",size.x,size.y)}
    return fmt.tprintf("%dx%d-%d",size.x,size.y,scale)
}

// After the table: what each view recorded and declares against the base,
// and each view at its scales side by side.
render_metrics_print :: proc(report:Render_Report) {
    for line in render_metrics_lines(report) {fmt.println(line)}
}

render_metrics_lines :: proc(report:Render_Report) -> []string {
    lines:=make([dynamic]string)
    head,_:=render_run_named(report,"head")
    base,_:=render_run_named(report,"base")
    if head.quality {return lines[:]}
    counted:=false
    for m in head.measures {
        if m.failure!="" {continue}
        if !counted {append(&lines,"","Counts of a frame, the same on any machine; bytes analytic, by what the passes declare:");counted=true}
        text:=render_counts_text(m.metrics)
        if b,found:=render_measure_find(base.measures[:],m.view,m.size,m.scale);found && b.failure=="" && render_counts_text(b.metrics)!=text {
            text=fmt.tprintf("%s; base %s",text,render_counts_text(b.metrics))
        }
        append(&lines,fmt.aprintf("  %-16s %-14s %s",m.view,render_size_text(m.size,m.scale),text))
    }
    // Each view and size at every scale it was measured at, the first first.
    Shot :: struct {view:string,size:[2]int}
    shots:=make([dynamic]Shot,context.temp_allocator)
    scales:=make([dynamic]int,context.temp_allocator)
    for m in head.measures {
        if !slice.contains(shots[:],Shot{m.view,m.size}) {append(&shots,Shot{m.view,m.size})}
        if !slice.contains(scales[:],m.scale) {append(&scales,m.scale)}
    }
    if len(scales)<2 {return lines[:]}
    append(&lines,"","By scale: the frame, the GPU and the passes that cost most at each, against the first:")
    for shot in shots {
        first:Render_Measure
        has_first:=false
        for scale in scales {
            m,found:=render_measure_find(head.measures[:],shot.view,shot.size,scale)
            if !found || m.failure!="" {continue}
            b:=strings.builder_make(context.temp_allocator)
            fmt.sbprintf(&b,"  %-16s %-14s drew %dx%d: frame %.2f ms, GPU %.2f ms",shot.view,render_size_text(shot.size,scale),m.render.x,m.render.y,m.frame_ms,m.gpu_ms)
            if has_first && first.gpu_ms>0 {fmt.sbprintf(&b," (%.2f× the GPU of %d %%)",m.gpu_ms/first.gpu_ms,first.scale)}
            passes:=slice.clone(m.passes,context.temp_allocator)
            slice.sort_by(passes,proc(a,b:Render_Pass) -> bool {return a.ms>b.ms})
            for pass,i in passes[:min(len(passes),3)] {
                fmt.sbprintf(&b,"%s %s %.2f",i==0?"; most":",",pass.name,pass.ms)
                if has_first {
                    for before in first.passes {if before.name==pass.name && before.ms>0 {fmt.sbprintf(&b," (%.2f×)",pass.ms/before.ms)}}
                }
            }
            append(&lines,strings.clone(strings.to_string(b)))
            if !has_first {first,has_first=m,true}
        }
    }
    return lines[:]
}

// The counts of a frame of a measure on one line.
render_counts_text :: proc(m:Render_Metrics) -> string {
    c:=m.commands
    return fmt.tprintf("%d draws (+%d indirect, %d records), %d dispatches (+%d indirect), %d binds, %d barriers, %d render passes, %d encoders, %d command buffers; %.1f MiB read, %.1f MiB written over %d views",
        c.draws,c.indirect_draws,c.indirect_records,c.dispatches,c.indirect_dispatches,c.pipeline_binds,c.barriers,c.render_passes,c.encoders,m.command_buffers,m.traffic.read_mb,m.traffic.written_mb,m.traffic.views)
}
