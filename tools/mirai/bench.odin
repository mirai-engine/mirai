package main

import "core:fmt"
import "core:hash"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:cook/build"
import "mirai:cook/migrate"
import "mirai:cook/workspace"
import "mirai:editor/api"
import "mirai:project"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:std/subprocess"

BENCH_USAGE :: "bench compare [project] [--base main|<ref>|<checkout>] [--scene S] [--camera x,y,z,tx,ty,tz[,fov]] [--size WxH] [--scale P] [--pairs N] [--frames N] [--warmup N] [--release] [--out folder]"

// mirai bench compare: the cost of the frames of a project in this checkout
// against --base, both built alike (dev unless --release) and measured alone among the checkouts
// in headless editors, which pace nothing and validate nothing. The two
// editors stay open and take turns, head, base, base, head..., so that what
// drifts while they measure (clocks, heat, the rest of the machine) falls on
// both. For the frame, the parts of the frame, the GPU passes and the
// functions that changed the most, the table has the median of the captures
// of each build with how much they spread, and the median of the differences
// of the pairs with their range. It warns when something else loads the GPU.
// The table goes to stdout and to --out, with the summaries of every capture.

// Enough to tell a change of a few percent from what two openings of one
// build differ by; a smaller change takes more (--pairs).
BENCH_PAIRS :: 3
BENCH_FRAMES :: 240
BENCH_WARMUP :: 600         // frames each editor runs before its first capture: shaders, streaming and the light settle
BENCH_RESUME :: 60          // frames before every capture: the GPU comes back to speed after the other editor measured
BENCH_ZONES :: 12           // functions in the table: those that changed the most
BENCH_LINE :: 100           // characters of a line of prose in the table
BENCH_SIZE :: [2]int{1920,1080} // pixels the views render

Bench_Options :: struct {
    folder,base,scene,out:string,
    camera:[]f64, // position and target, and the vertical fov in degrees when there is a seventh
    size:[2]int,  // pixels the view of each editor renders, at scale 100
    scale:int,    // percent of the lines of the view it draws the scene at: 100 Native (--scale)
    pairs,frames,warmup:int,
    release:bool, // both builds at --release; dev otherwise, as a render check
}

Bench_Section :: enum u8 {Frame,Counts,Parts,Passes,Zones}

BENCH_TITLES :: [Bench_Section]string{
    .Frame="Frame, ms",.Counts="Frame counts",.Parts="CPU by part of the frame, ms",
    .Passes="GPU by pass, ms",
    .Zones="Functions that changed most, self time in ms",
}

// What the editor answers to profile.capture that the comparison reads.
Bench_Loss :: struct {code,text:string}
Bench_Memory :: struct {world_mb,private_mb,gpu_mb:f64}

Bench_Summary :: struct {
    state:string,
    comparable:bool,
    frames_requested,frames_recorded:int,
    lost_zones,lost_passes,lost_transfers:u64,
    losses:[]Bench_Loss,
    frame:struct {
        count,gpu_frames,over_budget:int,
        mean_ms,p50_ms,p95_ms,p99_ms,max_ms,cpu_ms,gpu_ms,budget_ms:f64,
        longest_block:struct {first,frames:int,ms:f64},
    },
    memory:Bench_Memory,
    conditions:serial.Json,
    run:serial.Json,
    notes:[]string,
    parts:[]struct {name:string,mean_ms:f64},
    gpu:[]Bench_Pass,
    zones:[]struct {name,thread:string,self_ms:f64},
    commands:rhi.Pass_Commands, // the most a frame recorded over all its passes
    command_buffers:int,
    traffic:Bench_Traffic,
}

Bench_Pass :: struct {name:string,mean_ms:f64}

// What the passes of the last frame of a capture read and write by what they
// declare (profile.capture: traffic), in MiB: analytic.
Bench_Traffic :: struct {
    views:int,
    read_mb,written_mb:f64,
    passes:[]struct {name:string,read_mb,written_mb:f64},
}

// A zero count or duration is evidence only if the editor actually sent it.
bench_summary :: proc(text:string) -> (s:Bench_Summary,problem:string) {
    s.frame.mean_ms,s.frame.p50_ms,s.frame.p95_ms,s.frame.p99_ms,s.frame.max_ms=-1,-1,-1,-1,-1
    s.frame.over_budget=-1
    s.frame.longest_block={-2,-1,-1}
    problem=serial.text_decode(text,&s,skip_unknown=true)
    return
}

// Read the verdict of the capture owner. A missing verdict cannot certify a comparison.
bench_problem :: proc(s:Bench_Summary,frames:int) -> string {
    switch {
    case s.lost_zones>0: return fmt.tprintf("%d zones lost",s.lost_zones)
    case s.lost_passes>0: return fmt.tprintf("%d GPU pass details lost",s.lost_passes)
    case s.lost_transfers>0: return fmt.tprintf("%d transfer events lost",s.lost_transfers)
    case len(s.losses)>0: return fmt.tprintf("%s: %s",s.losses[0].code,s.losses[0].text)
    case s.state!="Done" || s.frames_requested!=frames || s.frames_recorded!=frames || s.frame.count!=frames:
        return fmt.tprintf("capture %s with %d of %d frames",s.state,s.frames_recorded,frames)
    case s.frame.gpu_frames!=frames: return fmt.tprintf("GPU times for %d of %d frames",s.frame.gpu_frames,frames)
    case !s.comparable: return "the profiler marked the capture non-comparable (see its notes)"
    case s.conditions=="": return "missing measurement conditions"
    }
    return ""
}

// One measure across the captures: of head and of base, one per pair; NaN
// where that capture does not have it.
Bench_Row :: struct {
    section:Bench_Section,
    name,thread:string, // thread: of a function, main or workers
    values:[2][]f64,
}

Bench_Stat :: struct {
    median:f64,
    spread:f64, // the median of the distances to the median
    count:int,
}

Bench_Line :: struct {
    section:Bench_Section,
    name,thread:string,
    base,head:Bench_Stat,
    delta:f64,     // the median of the differences of the pairs, head less base
    delta_pct:f64, // that over the median of the base
    low,high:f64,  // the smallest and the largest of those differences
    pairs:int,     // pairs where both captures have it
}

Bench_Build :: struct {
    name,checkout,project,commit,editor:string,
    memory:Bench_Memory `mirai:"optional"`, // one separate frame after all timed pairs
}

Bench_Capture :: struct {
    run:string,
    pair:int,
    summary:serial.Json, // as profile.capture answered it
}

Bench_Report :: struct {
    project,date,device:string,
    release:bool,
    runs:[2]Bench_Build, // head and base
    scene:string,
    camera:[]f64,
    size:[2]int,
    scale:int,
    rendered:[2][2]int, // what head and base said their view rendered once they settled
    pairs,frames,warmup:int,
    captures:[dynamic]Bench_Capture, // in the order they were measured
    comparable:bool,
    lines:[]Bench_Line,
    notes:[dynamic]string,
    warnings:[dynamic]string,
}

cmd_bench :: proc(root:string,args:[]string) -> int {
    if len(args)>0 && args[0]=="compare" {return bench_compare(root,args[1:])}
    if len(args)>0 && args[0]=="flight" {return bench_flight(root,args[1:])}
    if len(args)>0 && args[0]=="pipelines" {return bench_pipelines(root,args[1:])}
    fmt.eprintfln("Usage: mirai %s\n       mirai %s\n       mirai %s",BENCH_USAGE,BENCH_FLIGHT_USAGE,BENCH_PIPELINES_USAGE)
    return 2
}

// The options of mirai bench compare; error says what is wrong with them.
bench_options :: proc(args:[]string) -> (o:Bench_Options,error:string) {
    o={folder=".",base="main",size=BENCH_SIZE,scale=100,pairs=BENCH_PAIRS,frames=BENCH_FRAMES,warmup=BENCH_WARMUP}
    folder_given:=false
    for i:=0;i<len(args);i+=1 {
        option:=args[i]
        if positional(option) {
            if folder_given {return o,fmt.tprintf("'%s' is one too many: the comparison takes a single project",option)}
            o.folder,folder_given=option,true
            continue
        }
        if option=="--release" {o.release=true;continue}
        switch option {
        case "--base","--scene","--out","--camera","--size","--scale","--pairs","--frames","--warmup":
        case: return o,fmt.tprintf("there is no option %s",option)
        }
        if i+1>=len(args) || args[i+1]=="" {return o,fmt.tprintf("%s needs a value",option)}
        i+=1
        value:=args[i]
        switch option {
        case "--base":  o.base=value
        case "--scene": o.scene=value
        case "--out":   o.out=value
        case "--camera":
            parts:=strings.split(value,",",context.temp_allocator)
            if len(parts)!=6 && len(parts)!=7 {return o,"--camera is x,y,z,tx,ty,tz: the position and the point it looks at, then optionally the vertical fov in degrees"}
            camera:=make([]f64,len(parts))
            for part,k in parts {
                number,ok:=strconv.parse_f64(strings.trim_space(part))
                if !ok {return o,fmt.tprintf("--camera: '%s' is not a number",part)}
                camera[k]=number
            }
            if len(camera)==7 && (camera[6]<=0 || camera[6]>=180) {return o,"--camera: the fov goes between 0 and 180 degrees"}
            o.camera=camera
        case "--size":
            size,ok:=render_size_parse(value)
            if !ok || size.x<64 || size.y<64 || size.x>4096 || size.y>4096 {return o,fmt.tprintf("--size is WxH, each between 64 and 4096, not '%s'",value)}
            o.size=size
        case "--scale":
            scales,problem:=render_scales_parse(value)
            if problem!="" || len(scales)!=1 {return o,fmt.tprintf("--scale is one percent of the lines of the view, from 25 to 100, not '%s'",value)}
            o.scale=scales[0]
        case "--pairs","--frames","--warmup":
            number,ok:=strconv.parse_int(value,10)
            switch {
            case !ok: return o,fmt.tprintf("%s is a number, not '%s'",option,value)
            case option=="--pairs" && (number<2 || number>50): return o,"--pairs goes from 2 to 50: one pair has no spread"
            case option=="--frames" && (number<30 || number>3600): return o,"--frames goes from 30 to 3600: with fewer the percentiles say nothing"
            case option=="--warmup" && (number<0 || number>36000): return o,"--warmup goes from 0 to 36000"
            }
            switch option {
            case "--pairs":  o.pairs=number
            case "--frames": o.frames=number
            case "--warmup": o.warmup=number
            }
        }
    }
    return o,""
}

// The runs in the order they measure, 0 head and 1 base: head, base, base,
// head, ..., so that neither always measures first nor always after the other.
bench_order :: proc(pairs:int,allocator:=context.allocator) -> []int {
    order:=make([]int,2*pairs,allocator)
    for pair in 0..<pairs {
        first:=pair%2
        order[2*pair],order[2*pair+1]=first,1-first
    }
    return order
}

@(private="file")
bench_compare :: proc(root:string,args:[]string) -> int {
    o,error:=bench_options(args)
    if error!="" {fmt.eprintfln("mirai bench: %s\nUsage: mirai %s",error,BENCH_USAGE);return 2}
    if !os.is_file(project.path(o.folder,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        fmt.eprintfln("mirai bench: %s is not a project (%s is missing); pass the folder of the project",o.folder,project.PROJECT_FILE)
        return 2
    }
    folder:=project.path_absolute(o.folder)
    relative,inside:=measure_project_path(root,folder)
    out:=o.out
    if out=="" {out=join(root,"bin","bench",render_stamp(true))}
    out=project.path_absolute(out)
    if os.make_directory_all(out)!=nil && !os.is_dir(out) {fmt.eprintfln("mirai bench: could not create %s",out);return 1}
    // The base checkout is the one of mirai render check: one of them at a time moves it.
    lock,_:=workspace.lock_acquire(workspace.lock_path(root,"render-check.lock",context.temp_allocator),fmt.tprintf("pid %d, mirai bench compare in %s",os.get_pid(),root),proc(holder:string) {
        fmt.eprintfln("mirai bench: waiting for a render check or another comparison to finish (%s)",holder!=""?holder:"another process")
    })
    defer workspace.lock_release(&lock)

    // Each engine measures its own copy of the project, which it builds: the
    // project and an editor open on it are never touched. A project of the
    // engine is the one of the base checkout in the base.
    prepared:=time.tick_now()
    mode:=Build_Mode.Release if o.release else Build_Mode.Dev
    report:=Bench_Report{release=o.release,project=relative,date=render_stamp(false),scene=o.scene,camera=o.camera,size=o.size,scale=o.scale,pairs=o.pairs,frames=o.frames,warmup=o.warmup}
    head:=Bench_Build{name="head",checkout=root,project=bench_copy(root,folder)}
    if problem:=bench_mirror(root,folder,head.project,head=true);problem!="" {fmt.eprintfln("mirai bench: %s",problem);return 1}
    if code:=measure_build_editor(root,head.project,mode);code!=0 {return code}
    head.editor=project_engine_paths(root,head.project,mode).editor_program
    base:=Bench_Build{name="base",checkout=project.path_absolute(o.base)}
    what:=base.checkout
    if !os.is_dir(o.base) {
        commit:string
        ok,same:bool
        if base.checkout,commit,ok,same=render_base_checkout(root,o.base);!ok {return 1}
        if same {fmt.eprintfln("mirai bench: this checkout has the sources of %s: there is nothing to compare",o.base);return 1}
        what=fmt.tprintf("%s (%s)",o.base,commit[:10])
    }
    base.project=join(base.checkout,relative) if inside else bench_copy(base.checkout,folder)
    if !inside {
        if problem:=measure_checkout_problem(base.checkout,folder,head.checkout);problem!="" {
            fmt.eprintfln("mirai bench: %s",problem)
            return 2
        }
        if problem:=bench_mirror(base.checkout,folder,base.project,head=false);problem!="" {fmt.eprintfln("mirai bench: %s",problem);return 1}
    }
    built:bool
    if base.editor,built=render_base_build(base.checkout,what,base.project,o.release);!built {return 1}
    fmt.eprintfln("mirai bench: prepared in %.0f s: head in %s and base %s in %s, each built against its engine",time.duration_seconds(time.tick_since(prepared)),head.project,what,base.project)
    head.commit,base.commit=render_commit(head.checkout),render_commit(base.checkout)
    report.runs={head,base}

    // The editors opened are part of this measurement (MEASURE_ENV); they
    // open before it takes its turn, which other measurements, compilations
    // and the GPU work of others wait for, and which it holds from the first
    // frame they draw to their end. The card is given to both at once: one
    // that held its room while it waited for the other's would starve.
    measure_env_set()
    bench_settings_isolate()
    layers_isolate(root)
    editors:[2]Headless_Editor
    defer {for &e in editors {headless_close(&e)}}
    turns:[2]workspace.Lock
    defer {for &turn in turns {workspace.lock_release(&turn)}}
    charges:=[2]i64{workspace.gpu_charge(root,head.project),workspace.gpu_charge(root,base.project)}
    if !gpu_turns(root,fmt.tprintf("bench compare, head and base in %s",relative),charges[:],turns[:]) {return 1}
    port:=RENDER_PORT
    for &e,i in editors {
        b:=report.runs[i]
        if !headless_fit(&e,"bench",b.name,b.editor,b.project,b.checkout,join(out,fmt.tprintf("%s.log",b.name)),o.size,&port,&turns[i],charges[i],o.scale) {return 1}
    }
    measure:=measure_lock(root,"bench compare")
    defer workspace.lock_release(&measure)

    // What else uses the GPU while the editors draw nothing, before and after.
    own:=[]int{editors[0].process.pid,editors[1].process.pid}
    load:Render_Report
    busy:=workspace.gpu_load(&load.warnings,own,"at the start",true)
    measured:=time.now()
    for &e,i in editors {
        if !bench_prepare(&e,o) {return 1}
        report.rendered[i],_,_=view_sizes(e.port)
    }
    if problem:=bench_sizes_problem(o.size,report.rendered,o.scale);problem!="" {fmt.eprintfln("mirai bench: %s",problem);return 1}
    summaries:[2][dynamic]Bench_Summary
    first:map[string]string
    report.comparable=true
    for run,k in bench_order(o.pairs) {
        name,pair:=report.runs[run].name,k/2+1
        text,ok:=bench_capture(&editors[run],o,fmt.tprintf("%s %d",name,pair))
        if !ok {return 1}
        append(&report.captures,Bench_Capture{name,pair,serial.Json(text)})
        summary,problem:=bench_summary(text)
        label:=fmt.tprintf("%s pair %d",name,pair)
        if problem!="" {
            report.comparable=false
            append(&report.warnings,fmt.aprintf("%s: unreadable profile.capture: %s",label,problem))
            continue
        }
        append(&summaries[run],summary)
        fields:=bench_conditions(&report,first,summary,label,o.frames)
        if k==0 {first=fields}
        fmt.eprintfln("mirai bench: %s %d/%d: frame %.3f ms, CPU %.3f ms, GPU %.3f ms",name,pair,o.pairs,summary.frame.p50_ms,summary.frame.cpu_ms,summary.frame.gpu_ms)
    }
    // Asking the driver and the OS for memory costs time. Keep it out of every timed pair.
    if report.comparable {
        for &e,i in editors {
            label:=fmt.tprintf("%s memory",report.runs[i].name)
            params:=Bench_Capture_Params{frames=1,advance=true,memory=true,label=label,top=1}
            text,ok:=bench_call(&e,"profile.capture",params)
            sample,problem:=bench_summary(text)
            if !ok || problem!="" || sample.memory=={} {
                report.comparable=false
                append(&report.warnings,fmt.aprintf("%s: missing memory sample",label))
                continue
            }
            bench_conditions(&report,first,sample,label,1)
            report.runs[i].memory=sample.memory
        }
    }
    if workspace.gpu_load(&load.warnings,own,"at the end",true) || busy {report.comparable=false}
    for &e in editors {headless_close(&e)}
    workspace.lock_release(&measure)
    if workspace.builds_since(root,measured) {append(&load.warnings,"a build ran at low priority while it measured: the CPU cost may be noisy")}
    append(&report.warnings,..load.warnings[:])
    if report.comparable {report.lines=bench_lines(bench_rows(summaries[0][:],summaries[1][:]))}

    markdown:=bench_markdown(report)
    json_path,markdown_path:=join(out,"bench.json"),join(out,"bench.md")
    text,_:=serial.text_encode(report,.Pretty,context.temp_allocator,sparse=true)
    if os.write_entire_file(json_path,text)!=nil {fmt.eprintfln("mirai bench: could not write %s",json_path)}
    if os.write_entire_file(markdown_path,transmute([]u8)markdown)!=nil {fmt.eprintfln("mirai bench: could not write %s",markdown_path)}
    fmt.print(markdown)
    fmt.println()
    fmt.printfln("Table: %s",markdown_path)
    fmt.printfln("Captures: %s",json_path)
    if !report.comparable {fmt.eprintln("mirai bench: comparison rejected, see the capture warnings");return 1}
    return 0
}

// Keeps the settings file of this machine out of the editors this process
// opens from now on, as mirai render check does, so that what it measures is
// what the project asks for; one who sets SETTINGS_NO_MACHINE_ENV to 0 keeps it.
bench_settings_isolate :: proc() {
    if _,found:=os.lookup_env(project.SETTINGS_NO_MACHINE_ENV,context.temp_allocator);!found {_=os.set_env(project.SETTINGS_NO_MACHINE_ENV,"1")}
}

// An engine project follows its checkout. Both builds of an external game
// instead start with the same files, identified by the game's absolute path.
measure_project_path :: proc(root,folder:string) -> (name:string,inside:bool) {
    if !path_inside(folder,root) {return folder,false}
    relative,error:=filepath.rel(root,folder,context.temp_allocator)
    if error!=nil {return folder,false}
    relative,_=strings.replace_all(relative,"\\","/",context.temp_allocator)
    return relative,true
}

// Check the destination before creating anything. A mistaken --base . can name the game.
measure_checkout_problem :: proc(checkout,game:string,other:="") -> string {
    if project.path_same(checkout,other) {return "the two builds need separate checkouts for their project copies"}
    if project.path_same(checkout,game) || path_inside(checkout,game) {
        return "the engine checkout cannot be the game or a folder inside it"
    }
    if !project.engine_root_is(checkout) || !os.is_file(join(checkout,"mirai")) {
        return fmt.tprintf("%s is not an engine checkout with a mirai launcher",checkout)
    }
    return ""
}

// Brings the project at folder into the copy that an engine measures. The
// copy of the head has assets of its own, brought to the asset versions of its
// engine (cook/migrate), so that a comparison spans a change of asset version
// the base still reads; the copy of the base shares the project's assets.
bench_mirror :: proc(root,folder,copy:string,head:bool) -> (problem:string) {
    if problem=session_mirror(folder,copy,read_only_assets=!head);problem!="" || !head {return}
    p,error:=project.open(copy,root)
    if error.code!=.None {return project_error_text(copy,error)}
    defer project.close(&p)
    _,problem=migrate.run(&p)
    return
}

// <checkout>/.mirai/bench/<name>-<hash of its path>: the copy of the project
// at folder that the engine of checkout measures, kept from one comparison to
// the next so that what it built stays (session_mirror).
bench_copy :: proc(checkout,folder:string) -> string {
    key,_:=strings.replace_all(strings.to_lower(folder,context.temp_allocator),"\\","/",context.temp_allocator)
    return join(checkout,project.FOLDER_NAMES[.Generated],"bench",fmt.tprintf("%s-%08x",os.base(key),hash.fnv32a(transmute([]u8)key)))
}

// What is wrong with a comparison whose editors, head and base, rendered
// rendered when size was asked; "" when both rendered it.
bench_sizes_problem :: proc(size:[2]int,rendered:[2][2]int,scale:=100) -> string {
    if rendered[0]==size && rendered[1]==size {return ""}
    if scale<100 && rendered[0]==rendered[1] && rendered[0].x>0 && rendered[0].x<size.x {return ""}
    if rendered[0]!=rendered[1] {return fmt.tprintf("head renders %dx%d and base %dx%d: they do not measure the same pixels",rendered[0].x,rendered[0].y,rendered[1].x,rendered[1].y)}
    return fmt.tprintf("both render %dx%d, not the %dx%d asked",rendered[0].x,rendered[0].y,size.x,size.y)
}

@(private="file")
bench_call :: proc(e:^Headless_Editor,method:string,params:any) -> (result:string,ok:bool) {
    response,err,called,dropped:=headless_call(e,method,params)
    if len(dropped)>0 {
        fmt.eprintfln("mirai bench: %s: %s did not apply %v",e.label,method,dropped)
        return "",false
    }
    if !called {fmt.eprintfln("mirai bench: %s: %s: %s",e.label,method,api.error_text(err,context.temp_allocator));return "",false}
    return response,true
}

// The scene and the camera of the comparison, and the frames that settle them.
@(private="file")
bench_prepare :: proc(e:^Headless_Editor,o:Bench_Options) -> bool {
    if o.scene!="" {
        if _,ok:=bench_call(e,"scene.open",struct{path:string}{o.scene});!ok {return false}
    }
    if len(o.camera)>0 {
        camera:=Camera_Set{position=o.camera[0:3],target=o.camera[3:6],exposure="scene"}
        if len(o.camera)==7 {camera.fov=o.camera[6]}
        if _,ok:=bench_call(e,"camera.set",camera);!ok {return false}
    }
    return headless_step(e,o.warmup)
}

Bench_Capture_Params :: struct {frames:int,advance,allow_limited,memory:bool,label:string,top:int}

// A capture of o.frames frames after BENCH_RESUME more; the summary as the editor wrote it.
@(private="file")
bench_capture :: proc(e:^Headless_Editor,o:Bench_Options,label:string) -> (text:string,ok:bool) {
    if !headless_step(e,BENCH_RESUME) {return}
    return bench_call(e,"profile.capture",Profile_Capture{frames=o.frames,advance=true,label=label,top=64,details=true})
}

// Compare the drawn view independently of the spelling and order of its JSON fields.
bench_camera :: proc(run:serial.Json) -> string {
    context.allocator=context.temp_allocator
    camera:struct {position,forward,up:[]f32,fov_deg:f32}
    if serial.text_decode(api.json_member(string(run),"camera"),&camera)!="" ||
       len(camera.position)!=3 || len(camera.forward)!=3 || len(camera.up)!=3 ||
       !(camera.fov_deg>0 && camera.fov_deg<180) {return ""}
    text,ok:=serial.text_encode(camera,.Line)
    return string(text) if ok else ""
}

// Every capture must describe the same work as head pair 1, including later pairs of head.
bench_conditions :: proc(
    report:^Bench_Report,first:map[string]string,s:Bench_Summary,label:string,frames:int,
) -> map[string]string {
    reject :: proc(r:^Bench_Report,label,problem:string) {
        r.comparable=false
        append(&r.warnings,fmt.aprintf("%s: %s",label,problem))
    }
    if problem:=bench_problem(s,frames);problem!="" {reject(report,label,problem)}
    f:=s.frame
    block:=f.longest_block
    if !(f.mean_ms>=0 && f.p50_ms>=0 && f.p95_ms>=f.p50_ms && f.p99_ms>=f.p95_ms &&
         f.max_ms>=f.p99_ms && f.max_ms>=f.mean_ms) {
        reject(report,label,"missing or invalid frame times")
    }
    if !(abs(f.budget_ms-base.PROFILE_BUDGET_MS)<0.0005) || f.over_budget<0 ||
       f.over_budget>frames || block.frames<0 || block.frames>f.over_budget ||
       !(block.ms>=0) || (f.over_budget==0 && block!={first=-1}) ||
       (f.over_budget>0 && (block.frames==0 || block.first<0 || block.first>frames-block.frames ||
                           block.ms<f.budget_ms-0.001)) {
        reject(report,label,"missing or invalid frame.budget_ms, over_budget or longest_block")
    }
    values:=make(map[string]string,context.temp_allocator)
    for raw,i in ([2]serial.Json{s.conditions,s.run}) {
        prefix:=i==0?"conditions.":"run."
        members,ok:=api.json_members(string(raw))
        if !ok || len(members)==0 {
            reject(report,label,i==0?"unreadable capture conditions":"missing or unreadable run")
            return values
        }
        for m in members {
            key:=fmt.tprintf("%s%s",prefix,m.name)
            if key in values || m.value=="null" {reject(report,label,fmt.tprintf("invalid %s",key))}
            values[key]=api.json_compact(m.value)
        }
    }
    // A memory sample can list just its top pass. Whole-frame timing reports only "frame".
    passes:=len(s.gpu)>0
    for p in s.gpu {
        if p.name=="" || p.name=="frame" {passes=false;break}
    }
    if !passes {
        reject(report,label,"missing named GPU passes")
    } else if mode,sent:=values["conditions.frame_only"];sent && mode!="false" {
        reject(report,label,"conditions.frame_only conflicts with named GPU passes")
    } else {
        values["conditions.frame_only"]="false"
    }
    if mode,sent:=values["conditions.samples"];sent && mode!="false" {
        reject(report,label,"conditions.samples must be false for a timing comparison")
    } else {
        values["conditions.samples"]="false"
    }
    // Unknown and an absent sensor both give no reading. Keep every measured state distinct.
    if "conditions.thermal" not_in values {values["conditions.thermal"]=`"Unknown"`}
    for key in ([?]string{
        "conditions.optimization","conditions.debug","conditions.write_checks",
        "conditions.validation","conditions.device_type","conditions.refresh_hz",
        "conditions.backend","conditions.device","conditions.mode","conditions.headless",
        "conditions.manual","conditions.window","conditions.render","conditions.preset",
        "conditions.resolution","conditions.vsync","conditions.frame_limit","conditions.document",
        "run.pipeline_store","run.tick_before","run.resized","run.camera",
    }) {
        if key not_in values || values[key]==`""` {
            reject(report,label,fmt.tprintf("missing %s",key))
            return values
        }
    }
    if values["conditions.validation"]!="false" {reject(report,label,"graphics validation enabled")}
    if values["run.resized"]!="false" {reject(report,label,"run.resized during recording")}
    values["run.camera"]=bench_camera(s.run)
    if values["run.camera"]=="" {reject(report,label,"incomplete run.camera")}
    if first==nil {
        report.device,_=api.json_string(values["conditions.device"])
        return values
    }
    keys:=make([dynamic]string,context.temp_allocator)
    for key in first {append(&keys,key)}
    for key in values {if key not_in first {append(&keys,key)}}
    slice.sort(keys[:])
    for key in keys {
        if first[key]==values[key] {continue}
        message:=fmt.tprintf("%s changed from %s to %s vs head pair 1",key,first[key],values[key])
        switch key {
        case "conditions.entities","conditions.workers","run.engine","run.project":
            if !slice.contains(report.notes[:],message) {append(&report.notes,strings.clone(message))}
        case: reject(report,label,message)
        }
    }
    return values
}

// The measures of the captures by name: the i-th capture of head and the
// i-th of base make the pair i.
bench_rows :: proc(head,base:[]Bench_Summary) -> []Bench_Row {
    pairs:=max(len(head),len(base))
    rows:=make([dynamic]Bench_Row)
    index:=make(map[string]int,context.temp_allocator)
    put :: proc(rows:^[dynamic]Bench_Row,index:^map[string]int,pairs:int,section:Bench_Section,name,thread:string,run,pair:int,value:f64) {
        key:=fmt.tprintf("%v %s %s",section,thread,name)
        at,found:=index[key]
        if !found {
            at=len(rows)
            index[key]=at
            row:=Bench_Row{section=section,name=name,thread=thread}
            for &values in row.values {
                values=make([]f64,pairs)
                for &v in values {v=math.nan_f64()}
            }
            append(rows,row)
        }
        rows[at].values[run][pair]=value
    }
    for summaries,run in ([2][]Bench_Summary{head,base}) {
        for s,pair in summaries {
            put(&rows,&index,pairs,.Frame,"frame p50","",run,pair,s.frame.p50_ms)
            put(&rows,&index,pairs,.Frame,"frame p95","",run,pair,s.frame.p95_ms)
            put(&rows,&index,pairs,.Frame,"frame p99","",run,pair,s.frame.p99_ms)
            put(&rows,&index,pairs,.Frame,"mean frame","",run,pair,s.frame.mean_ms)
            put(&rows,&index,pairs,.Frame,"worst frame","",run,pair,s.frame.max_ms)
            put(&rows,&index,pairs,.Frame,"longest block over 60 Hz","",run,pair,
                s.frame.longest_block.ms)
            put(&rows,&index,pairs,.Counts,"frames over 16.667 ms","",run,pair,
                f64(s.frame.over_budget))
            for count in bench_counts(s) {put(&rows,&index,pairs,.Counts,count.name,"",run,pair,count.value)}
            put(&rows,&index,pairs,.Frame,"CPU of the main thread","",run,pair,s.frame.cpu_ms)
            put(&rows,&index,pairs,.Frame,"GPU","",run,pair,s.frame.gpu_ms)
            for part in s.parts {put(&rows,&index,pairs,.Parts,part.name,"",run,pair,part.mean_ms)}
            for pass in s.gpu {put(&rows,&index,pairs,.Passes,pass.name,"",run,pair,pass.mean_ms)}
            for zone in s.zones {put(&rows,&index,pairs,.Zones,zone.name,zone.thread,run,pair,zone.self_ms)}
        }
    }
    return rows[:]
}

// The counts of a capture that are the same on any machine for the same
// frames: what its frames recorded and what their passes declare they read
// and write.
bench_counts :: proc(s:Bench_Summary) -> [10]struct {name:string,value:f64} {
    c:=s.commands
    return {
        {"draws and indirect records",f64(c.draws+c.indirect_records)},{"dispatches",f64(c.dispatches+c.indirect_dispatches)},
        {"pipeline binds",f64(c.pipeline_binds)},{"barriers",f64(c.barriers)},{"render passes",f64(c.render_passes)},
        {"encoders",f64(c.encoders)},{"command buffers",f64(s.command_buffers)},
        {"MiB read, analytic",s.traffic.read_mb},{"MiB written, analytic",s.traffic.written_mb},{"views",f64(s.traffic.views)},
    }
}

@(private="file")
bench_median :: proc(values:[]f64) -> f64 {
    slice.sort(values)
    n:=len(values)
    return n%2==1?values[n/2]:(values[n/2-1]+values[n/2])/2
}

// The median of the values that are there and the median of their distances to it.
bench_stat :: proc(values:[]f64) -> (s:Bench_Stat) {
    kept:=make([dynamic]f64,0,len(values),context.temp_allocator)
    for v in values {if !math.is_nan(v) {append(&kept,v)}}
    s.count=len(kept)
    if s.count==0 {return}
    s.median=bench_median(kept[:])
    for &v in kept {v=abs(v-s.median)}
    s.spread=bench_median(kept[:])
    return
}

bench_line :: proc(row:Bench_Row) -> (l:Bench_Line) {
    l.section,l.name,l.thread=row.section,row.name,row.thread
    l.head,l.base=bench_stat(row.values[0]),bench_stat(row.values[1])
    differences:=make([dynamic]f64,context.temp_allocator)
    for h,i in row.values[0] {
        if b:=row.values[1][i];!math.is_nan(h) && !math.is_nan(b) {append(&differences,h-b)}
    }
    l.pairs=len(differences)
    if l.pairs==0 {return}
    l.low,l.high=slice.min(differences[:]),slice.max(differences[:])
    l.delta=bench_median(differences[:])
    if l.base.median>0 {l.delta_pct=l.delta/l.base.median*100}
    return
}

// The lines of the table: the frame as it comes; the parts and the passes by
// their larger median; the functions that every capture has, by how much
// they changed, at most BENCH_ZONES. What neither build spends a microsecond
// on says nothing.
bench_lines :: proc(rows:[]Bench_Row) -> []Bench_Line {
    by_section:[Bench_Section][dynamic]Bench_Line
    for &list in by_section {list=make([dynamic]Bench_Line,context.temp_allocator)}
    for row in rows {
        l:=bench_line(row)
        if row.section>.Counts && max(l.base.median,l.head.median)<0.001 {continue}
        if row.section==.Zones && (l.pairs<len(row.values[0]) || l.head.count<len(row.values[0]) || l.base.count<len(row.values[1])) {continue}
        append(&by_section[row.section],l)
    }
    slice.sort_by(by_section[.Parts][:],proc(a,b:Bench_Line) -> bool {return max(a.base.median,a.head.median)>max(b.base.median,b.head.median)})
    slice.sort_by(by_section[.Passes][:],proc(a,b:Bench_Line) -> bool {return max(a.base.median,a.head.median)>max(b.base.median,b.head.median)})
    slice.sort_by(by_section[.Zones][:],proc(a,b:Bench_Line) -> bool {return abs(a.delta)>abs(b.delta)})
    resize(&by_section[.Zones],min(len(by_section[.Zones]),BENCH_ZONES))
    lines:=make([dynamic]Bench_Line)
    for list in by_section {append(&lines,..list[:])}
    return lines[:]
}

// Three decimals also preserve half-frame medians with an even number of pairs.
@(private="file")
bench_ms :: proc(value:f64,signed:=false) -> string {
    text:=signed?fmt.tprintf("%+.3f",value):fmt.tprintf("%.3f",value)
    if text=="-0.000" || text=="+0.000" {text=signed?"±0.000":"0.000"}
    return text
}

@(private="file")
bench_cell :: proc(s:Bench_Stat) -> string {
    if s.count==0 {return "—"}
    return fmt.tprintf("%s ± %s",bench_ms(s.median),bench_ms(s.spread))
}

// text in lines of at most width characters, the ones after the first indented by indent.
bench_wrap :: proc(b:^strings.Builder,text:string,width:int,indent:="") {
    column:=0
    for word in strings.fields(text,context.temp_allocator) {
        size:=strings.rune_count(word)
        if column>0 && column+1+size>width {
            strings.write_byte(b,'\n')
            strings.write_string(b,indent)
            column=len(indent)
        } else if column>0 {
            strings.write_byte(b,' ')
            column+=1
        }
        strings.write_string(b,word)
        column+=size
    }
    strings.write_byte(b,'\n')
}

// The table of a comparison, ready for a report: how it was measured,
// a table per kind of measure and the warnings.
bench_markdown :: proc(r:Bench_Report) -> string {
    b:=strings.builder_make()
    head,base:=r.runs[0],r.runs[1]
    fmt.sbprintfln(&b,"## %s: `%s` against `%s`",r.project,head.commit,base.commit)
    strings.write_byte(&b,'\n')
    scene:=r.scene!=""?fmt.tprintf("scene `%s`",r.scene):"the start scene of the project"
    camera:="the camera of the editor"
    if len(r.camera)>0 {
        numbers:=make([]string,len(r.camera),context.temp_allocator)
        for v,i in r.camera {numbers[i]=fmt.tprintf("%g",v)}
        camera=fmt.tprintf("camera `%s`",strings.join(numbers,",",context.temp_allocator))
    }
    device:=r.device!=""?r.device:"an unnamed GPU"
    bench_wrap(&b,fmt.tprintf("`mirai bench compare` on %s with %s. "+
        "%d alternating pairs (head, base, base, head…) of %d frames at %dx%d on head "+
        "and %dx%d on base, %s and %s, after %d frames of warmup. Headless `%s` editors.",
        r.date,device,r.pairs,r.frames,r.rendered[0].x,r.rendered[0].y,r.rendered[1].x,
        r.rendered[1].y,scene,camera,r.warmup,render_mode_name(r.release)),BENCH_LINE)
    if r.comparable {
        bench_wrap(&b,"Cells show the median ± median absolute deviation. "+
            "Δ is the median of paired head minus base differences. "+
            "The last column spans those differences. A range crossing zero has both signs.",
            BENCH_LINE)
    } else {
        strings.write_string(&b,"\nComparison rejected. See warnings and captures in bench.json.\n")
    }
    titles:=BENCH_TITLES
    for section in Bench_Section {
        first:=true
        for l in r.lines {
            if l.section!=section {continue}
            if first {
                fmt.sbprintfln(&b,"\n| %s | base | head | Δ | Δ %% | Δ per pair |",titles[section])
                strings.write_string(&b,"| --- | ---: | ---: | ---: | ---: | ---: |\n")
                first=false
            }
            name:=l.name
            if section>.Counts {name=fmt.tprintf("`%s`%s",l.name,l.thread=="workers"?" (workers)":"")}
            delta,pct,range:="—","—","—"
            if l.pairs>0 {
                delta=bench_ms(l.delta,true)
                range=fmt.tprintf("%s to %s",bench_ms(l.low,true),bench_ms(l.high,true))
                if l.base.median>0 {pct=fmt.tprintf("%+.1f %%",l.delta_pct)}
            }
            fmt.sbprintfln(&b,"| %s | %s | %s | %s | %s | %s |",name,bench_cell(l.base),bench_cell(l.head),delta,pct,range)
        }
    }
    if r.comparable && head.memory!={} && base.memory!={} {
        strings.write_string(&b,"\nMemory sampled in one frame per build after all pairs.\n")
        bench_memory_header(&b)
        bench_memory_row(&b,"base",base.memory)
        bench_memory_row(&b,"head",head.memory)
    }
    if len(r.notes)>0 {
        strings.write_string(&b,"\nInformational differences\n\n")
        for note in r.notes {bench_wrap(&b,fmt.tprintf("- %s",note),BENCH_LINE,"  ")}
    }
    if len(r.warnings)>0 {
        strings.write_string(&b,"\nWarnings:\n\n")
        for warning in r.warnings {bench_wrap(&b,fmt.tprintf("- %s",warning),BENCH_LINE,"  ")}
    }
    return strings.to_string(b)
}

bench_memory_header :: proc(b:^strings.Builder) {
    strings.write_string(b,"\n| Sample | World MiB | Private MiB | GPU MiB |\n"+
                           "| --- | ---: | ---: | ---: |\n")
}

bench_memory_row :: proc(b:^strings.Builder,label:string,m:Bench_Memory) {
    fmt.sbprintfln(b,"| %s | %.2f | %.2f | %.2f |",label,m.world_mb,m.private_mb,m.gpu_mb)
}
