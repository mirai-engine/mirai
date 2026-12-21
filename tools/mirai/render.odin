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
import img "mirai:cook/image"
import "mirai:cook/workspace"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/jobs"
import "mirai:std/serial"
import "mirai:std/subprocess"

RENDER_USAGE :: "render check [project] [--base main|<ref>|<checkout>|<report.json>|none] [--checkout C] [--views a,b] [--sizes WxH,...] [--scales 100,67] [--rerun <report.json>] [--fast] [--quality] [--release] [--fresh-base] [--out folder] | render compare <base.json> <report.json>"

// mirai render check: the views of render_check.mirai of a project as its
// editor shows them, built dev (--release for the figures of the CPU, which
// an optimized build alone gives) and measured alone among the checkouts:
// the cost of the frame and of each GPU pass, how much the image changes
// between captures of a still view, its mean luminance and the captures. It
// measures the build of --base the same way, alternating the two, and fails
// when the frame costs RENDER_COST_LIMIT more, the image changes
// RENDER_STABILITY_LIMIT times as much or the luminance moves RENDER_LUMA_LIMIT
// stops, from the base or from the art direction of the view. A view that
// flies (Render_Fly) also measures how much brighter the image is right after
// flying than once settled there, the trail, judged as the change between
// captures, and the blotches of light it shows on smooth surfaces right after
// flying and RENDER_MOTTLE_AFTER frames later (img.image_mottle), judged the
// same way. A view that pushes an entity while its camera stays (Render_Push)
// measures how far the image is from the same pose settled midway through the
// push, judged as the change between captures, and how many frames after it
// stops the image takes to come within 10 % and 1 % of settled. It warns
// when another program of the engine is open, and does not assert a cost
// measured while something else loaded the GPU. A cost past the limit is measured again
// alone, both builds alternating, before the verdict. The measures of a base
// built from a commit are saved for the next checks against it (Render_Saved).
// --scales measures each view at each percent of the lines it spans (100:
// Native, the default; 67 a lower internal resolution the antialiasing
// brings up to them), with an editor of its own each, and sets them side by
// side. Each measure has the counts of what its frames recorded and the
// bytes their passes read and write by what they declare (Render_Metrics).
// Each view is also captured alone, its image before the tonemap kept, and
// compared with that of the base by FLIP (HDR-FLIP when both kept it): the
// view regresses past its limits of the mean error and of the error 1 % of
// its pixels pass (Render_Flip_Limit), and its error map goes beside the report.
// --quality measures all but the cost, which needs no measurement lock: the headless editor draws every frame with the
// same dt, so the images do not depend on the load. The report and the
// captures go to --out.
// mirai render compare: the same verdicts between two reports.

RENDER_PLAN_FILE :: "render_check.mirai"
RENDER_COST_LIMIT :: 0.10     // a frame 10 % longer
RENDER_STABILITY_LIMIT :: 2.0 // twice the change between captures
RENDER_STABILITY_FLOOR :: 0.05 // luma MAE, over 0..255 of linear light, below which no change shows
RENDER_MOTTLE_FLOOR :: 0.1     // percent of the light below which no blotch shows
RENDER_MOTTLE_AFTER :: 10      // frames after a flight when the blotches are measured again
RENDER_LUMA_LIMIT :: 0.5      // stops
RENDER_TILES :: 4             // the region is split in RENDER_TILES² for the worst local change
RENDER_PORT :: 7970           // the first port tried for the editors measured
RENDER_TIMEOUT_MS :: 600000
RENDER_FLY_EVENTS :: 200      // editor.input events per call, within the API_INPUT_EVENTS of the editor
RENDER_SAVED :: "render-base" // the folder of the shared cache with the measures of the bases, a file per commit
RENDER_SAVED_VERSION :: 5     // of how a measure is taken and what it holds: a saved one of another version is not read
RENDER_SAVED_COST_HOURS :: 24 // a saved base gives the cost only this long after it was measured
// Frame caps of --fast: fewer profile and capture frames per view for quick checks.
RENDER_FAST_FRAMES :: 60
RENDER_FAST_INTERVAL :: 30
RENDER_FAST_CAPTURES :: 2

Render_View :: struct {
    name,scene:string,
    position,target:[]f64,
    fov:f64,           // degrees, vertical; 0 keeps the camera of the editor
    play:[]Render_Step, // play.step calls before the camera is placed, in order
    luma:f64,          // mean linear luminance its art direction gives the view; 0: none
    fly:Render_Fly,
    push:Render_Push,
    flip:Render_Flip_Limit,
}

// The FLIP of a view against the base past which it regresses: of the mean
// error, and of the error 1 % of its pixels pass. 0 takes RENDER_FLIP_MEAN or
// RENDER_FLIP_P99: a view whose GI or particles differ from one capture to the
// next more than they allow raises its own.
Render_Flip_Limit :: struct {mean,p99:f64}

// A call of play.step with its params; repeat: that many times, one without it.
Render_Step :: struct {
    repeat:int `mirai:"optional"`,
    step:serial.Json,
}

// An entity of the scene pushed from one place to another while the camera
// of the view stays, as a body that is pushed or falls: one step a frame.
// The moves are edits of the document, which the check never saves.
Render_Push :: struct {
    entity:string,  // its id in the scene, in hexadecimal as the API gives it
    from,to:[]f64,  // its position, relative to its parent
    frames:int,     // 0: the view pushes nothing
    ev100:f64,      // manual exposure all along, so that only the light is compared and not the eye adapting
}

// Frames after a push stops when the image is captured and compared with
// the same pose settled.
RENDER_PUSH_AFTER :: [?]int{1, 2, 4, 8, 16, 32, 64, 128}

// A flight of the camera of the editor from the place of the view, as a
// person flies it: the right button held with keys, one frame each.
Render_Fly :: struct {
    keys:[]string, // held all along: W A S D Q E
    frames:int,    // 0: the view does not fly
    turn:[2]f64,   // mouse_delta of each frame, points
    ev100:f64,     // manual exposure all along, so that only the light is compared and not the eye adapting
}

Render_Plan :: struct {
    sizes:[][2]int,
    warmup:int,   // frames drawn before measuring
    frames:int,   // frames profile.capture records
    interval:int, // frames between two captures
    captures:int,
    views:[]Render_View,
    fit:bool `mirai:"transient"`, // named cameras specify the scene size, excluding editor panels
}

Render_Pass :: struct {name:string,ms:f64}

Render_Measure :: struct {
    view:string,
    size:[2]int,
    scale:int,               // percent of the lines the view spans it drew the scene at; 100: Native
    render:[2]int,           // pixels the renderer drew
    preload_frames:int,      // frames spent loading before reopening the scene for the take
    frame_ms,frame_p95_ms:f64, // median and 95th percentile of the frame
    gpu_ms,cpu_ms:f64,       // means
    passes:[]Render_Pass,
    stability:f64,           // luma MAE between consecutive captures over the region
    stability_worst:f64,     // that of the tile that changes most
    luma:f64,                // mean linear luminance of the region in the first capture, 0..1
    luma_target:f64,
    flown:bool,              // the view flew: trail holds
    trail:f64,               // mean of how much brighter the image is right after flying than settled there, luma over 0..255 of linear light
    trail_map:string,        // that excess, amplified
    mottle:f64,              // blotches of light right after flying, percent of the light of the smooth surfaces
    mottle_after:f64,        // the same RENDER_MOTTLE_AFTER frames later
    mottle_map:string,       // those right after flying, amplified
    pushed:bool,             // the view pushed an entity: push_* hold
    push_error:f64,          // luma MAE midway through the push against the same pose settled
    push_step:f64,           // the same right after it stops, against where it stops settled
    push_settle:[2]int,      // frames after it stops until the image stays within 10 % and 1 % of push_step; -1: not within RENDER_PUSH_AFTER
    region:[4]int,           // x, y, w, h in pixels: the window less the bar and the panels
    images:[]string,
    diff_map:string,         // the change between the first two captures, amplified
    failure:string,          // why the view could not be measured
    scene_missing:bool,      // the build has no such scene
    memory_used_mb,memory_budget_mb:f64, // of the GPU, after the profile: what the editor holds and what the system lets it hold; 0: the driver does not say
    metrics:Render_Metrics,  // what the frames of the profile recorded and declared, the same on any machine
    scene_image:string,      // the scene alone after the captures, as capture writes it with hdr: a PNG, and the OpenEXR of the same name beside it
    flip:Render_Flip,        // of head: its scene against that of the base
}

// The scene alone of a view of head against that of the base.
Render_Flip :: struct {
    limit:Render_Flip_Limit, // those of the view, the defaults filled in
    compared,hdr:bool,       // hdr: both kept the image before the tonemap
    mean,p99:f64,
    error_map:string,     // the error map, beside the report, of a view past a limit
    problem:string,          // why it was not compared
}

// Of its budget of memory of the GPU, what the editor may hold while it measures: past it the
// system pages some of it out, and the passes that read what went out (a history, a target)
// cost several times as much, in one session and not in the next.
RENDER_MEMORY_SHARE :: 0.95

Render_Run :: struct {
    name:string, // head or base
    checkout,project,commit,editor:string,
    quality:bool,          // measured without the cost (--quality)
    dev:bool,              // built dev
    loaded:bool,           // something else loaded the GPU while it measured
    conditions:serial.Json, // of the first profile.capture
    notes:[dynamic]string,
    measures:[dynamic]Render_Measure,
    repeats:[dynamic]Render_Measure, // the views whose cost was measured again, alone
}

Render_Verdict :: struct {
    view:string,
    size:[2]int,
    scale:int,
    metric:string,  // cost, stability, stability_worst, trail, mottle, mottle_after, push, luma, art or base (the base did not measure it)
    base,head:f64,
    change:f64,     // cost: the fraction it grew; stability: head over base; luma, art: stops
    failed:bool,
    note:string,
    repeated:bool,  // cost: judged on the repeat
    first:[2]f64,   // cost: the frame of base and head the first time, when repeated
}

Render_Key :: struct {view:string,size:[2]int,scale:int}

Render_Options :: struct {
    folder,base,checkout,views,sizes,out,rerun:string,
    scales:[]int, // percents of the lines of the views: 100 alone unless --scales
    quality,fast,fresh_base,release:bool,
}

// A measure of a base saved in the shared cache, valid for the checks that
// would measure the same thing (render_base_key).
Render_Saved :: struct {
    key:string,
    date:i64,     // unix seconds
    quality:bool, // without the cost
    measure:Render_Measure,
}

Render_Report :: struct {
    project,date,device:string,
    warnings:[dynamic]string,
    runs:[dynamic]Render_Run,
    verdicts:[dynamic]Render_Verdict,
    regressions:int,
    failed_views:int,
}

Render_Target :: struct {name,checkout,project,editor:string}

Render_Editor :: struct {
    using headless:Headless_Editor,
    run:^Render_Run,
}

cmd_render :: proc(root:string,args:[]string) -> int {
    if len(args)>0 && args[0]=="check" {return render_check(root,args[1:])}
    if len(args)==3 && args[0]=="compare" {
        if code:=positionals_only("render compare",args[1:]);code!=0 {return code}
        return render_compare_files(args[1],args[2])
    }
    fmt.eprintfln("Usage: mirai %s",RENDER_USAGE)
    return 2
}

@(private="file")
render_check :: proc(root:string,args:[]string) -> int {
    o,problem:=render_options_parse(args)
    if problem!="" {fmt.eprintfln("mirai render: %s\nUsage: mirai %s",problem,RENDER_USAGE);return 2}
    // Both builds measure what the project asks for, not what this computer chose.
    _=os.set_env(project.SETTINGS_NO_MACHINE_ENV,"1")
    folder,out:=o.folder,o.out
    if !os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        fmt.eprintfln("mirai render: %s is not a project (%s is missing); pass the folder of the project",folder,project.PROJECT_FILE)
        return 2
    }
    folder=project.path_absolute(folder)
    relative,inside:=measure_project_path(root,folder)
    views,sizes:=o.views,o.sizes
    if o.rerun!="" {
        marked,marked_ok:=render_report_load(o.rerun)
        if !marked_ok {return 2}
        if marked.project!=relative {fmt.eprintfln("mirai render: %s is a check of %s, not of %s",o.rerun,marked.project,relative);return 2}
        names,marked_sizes,marked_scales:=render_flagged(marked)
        if len(names)==0 {fmt.printfln("mirai render: %s flagged no views: there is nothing to measure again",o.rerun);return 0}
        texts:=make([dynamic]string,context.temp_allocator)
        for size in marked_sizes {append(&texts,fmt.tprintf("%dx%d",size.x,size.y))}
        views,sizes,o.scales=strings.join(names,","),strings.join(texts[:],","),marked_scales
    }
    plan,plan_ok:=render_plan_load(folder,views,sizes)
    if !plan_ok {return 2}
    if o.fast {plan=render_plan_fast(plan)}
    if out=="" {out=join(root,"bin","render-check",render_stamp(true))}
    out=project.path_absolute(out)
    if os.make_directory_all(out)!=nil && !os.is_dir(out) {fmt.eprintfln("mirai render: could not create %s",out);return 1}
    // One check at a time on the machine: the base checkout is shared.
    lock,_:=workspace.lock_acquire(workspace.lock_path(root,"render-check.lock",context.temp_allocator),fmt.tprintf("pid %d, mirai render check in %s",os.get_pid(),root),proc(holder:string) {
        fmt.eprintfln("mirai render: waiting for another check to finish (%s)",holder!=""?holder:"another process")
    })
    defer workspace.lock_release(&lock)
    if inside && o.checkout=="" {
        if file,alive:=session_find(folder);alive {
            fmt.eprintfln("mirai render: a session of the project is open (pid %d) and holds the GPU and its port file; close it with mirai session stop %s",file.pid,relative)
            return 1
        }
    }

    report:Render_Report
    report.project=relative
    report.date=render_stamp(false)
    head:=Render_Target{name="head"}
    if o.checkout!="" {
        prepared:bool
        head,prepared=render_other_checkout("head",project.path_absolute(o.checkout),relative,o.release)
        if !prepared {return 1}
    } else {
        head.checkout,head.project=root,folder
        if !inside {
            head.project=bench_copy(root,folder)
            if problem:=bench_mirror(root,folder,head.project,head=true);problem!="" {fmt.eprintfln("mirai render: %s",problem);return 1}
        }
        mode:=Build_Mode.Release if o.release else .Dev
        if code:=measure_build_editor(root,head.project,mode);code!=0 {return code}
        head.editor=project_engine_paths(root,head.project,mode).editor_program
    }
    // A commit identifies the base assets only for a project in that tree.
    device:=render_device() if inside else ""
    base_target:Render_Target
    base_run:Maybe(Render_Run)
    // A base built from a commit: its measures are saved under it, and those
    // saved spare building and measuring it again.
    base_ref,base_commit:string
    cached:=make([dynamic]Render_Measure)
    missing:=make([dynamic]Render_Key)
    switch {
    case o.base=="none":
    case strings.has_suffix(o.base,".json"):
        loaded,ok:=render_report_load(o.base)
        if !ok {return 2}
        run,found:=render_run_named(loaded,"head")
        if !found {fmt.eprintfln("mirai render: %s has no head run",o.base);return 2}
        run.name="base"
        base_run=run
        if !o.quality && !run.quality && run.dev==o.release {
            append(&report.warnings,fmt.aprintf("%s was built %s and this check %s: the cost is not compared",o.base,render_mode_name(!run.dev),render_mode_name(o.release)))
        }
    case os.is_dir(o.base):
        prepared:bool
        base_target,prepared=render_other_checkout("base",project.path_absolute(o.base),relative,o.release,other=head.checkout)
        if !prepared {return 1}
    case:
        commit,resolved,same:=render_base_resolve(root,o.base)
        if !resolved {return 1}
        if same {
            append(&report.warnings,fmt.aprintf("the sources are those of %s: no base build, only the art direction",o.base))
        } else {
            base_ref,base_commit=o.base,commit
            saved:[dynamic]Render_Saved
            if device!="" && !o.fresh_base {saved=render_saved_load(render_saved_path(root,commit))}
            now:=time.time_to_unix(time.now())
            for size in plan.sizes {
                for scale in o.scales {
                    for view in plan.views {
                        m,found:=render_saved_find(saved[:],render_base_key(relative,device,plan,view,size,scale,!o.release),o.quality,now)
                        if found {append(&cached,m)} else {append(&missing,Render_Key{view.name,size,scale})}
                    }
                }
            }
            if len(missing)>0 {
                target,ok,_:=render_base_prepare(root,o.base,relative,o.release)
                if !ok {return 1}
                base_target=target
            } else {
                fmt.eprintfln("mirai render: the base %s (%s) is already measured in %s: it is neither built nor measured",o.base,commit[:10],render_saved_path(root,commit))
            }
        }
    }

    // The editors are part of the measurement (MEASURE_ENV), which each
    // session takes once its editor is open (render_session).
    if !o.quality {measure_env_set()}
    layers_isolate(root)

    has_base:=base_target.editor!="" || base_ref!=""
    append(&report.runs,Render_Run{name="head",checkout=head.checkout,project=head.project,editor=head.editor,commit=render_commit(head.checkout),quality=o.quality,dev=!o.release})
    if has_base {
        commit:=base_target.checkout!=""?render_commit(base_target.checkout):base_commit[:10]
        append(&report.runs,Render_Run{name="base",checkout=base_target.checkout,project=base_target.project,editor=base_target.editor,commit=commit,quality=o.quality,dev=!o.release})
    }
    if run,loaded:=base_run.?;loaded {append(&report.runs,run)}
    targets:=[2]Render_Target{head,base_target}
    turn:=0
    for size in plan.sizes {
        for scale in o.scales {
            // The order alternates so that neither build always measures first.
            order:=turn%2==0?[2]int{1,0}:[2]int{0,1}
            turn+=1
            for i in order {
                if targets[i].editor=="" {continue}
                sub:=i==1 && base_ref!=""?render_plan_only(plan,missing[:],size,scale):plan
                if i==1 && inside {sub=render_plan_moved(root,relative,base_commit!=""?base_commit:targets[1].checkout,sub)}
                if len(sub.views)==0 {continue}
                if !render_session(root,&report,&report.runs[i],targets[i],sub,size,scale,out,false) {
                    fmt.eprintfln("mirai render: could not measure %s at %s; see %s",targets[i].name,render_size_text(size,scale),render_log(out,targets[i].name,size,scale))
                    return 1
                }
            }
        }
    }
    fresh:=0
    if has_base {
        base:=&report.runs[1]
        fresh=len(base.measures)
        if len(cached)>0 {
            append(&base.measures,..cached[:])
            append(&base.notes,fmt.aprintf("%d of its measures are the ones saved in %s",len(cached),render_saved_path(root,base_commit)))
        }
    }
    render_flip(&report,out)
    render_judge(&report)

    // The cost of a view varies from one session to the next with what the
    // machine does: a cost past the limit is measured again, alone in a
    // session of each build, and the verdict is that of the repeat.
    if repeat:=render_repeat_list(report);len(repeat)>0 {
        if !has_base {
            append(&report.warnings,fmt.aprintf("the base is the report %s: the flagged cost was not measured again",o.base))
        } else {
            if targets[1].editor=="" {
                // The base was saved: built now.
                target,ok,_:=render_base_prepare(root,base_ref,relative,o.release)
                if !ok {return 1}
                targets[1]=target
                base:=&report.runs[1]
                base.checkout,base.project,base.editor=target.checkout,target.project,target.editor
            }
            names:=make([dynamic]string,context.temp_allocator)
            for key in repeat {append(&names,fmt.tprintf("%s %s",key.view,render_size_text(key.size,key.scale)))}
            fmt.eprintfln("mirai render: the cost of %s is past the limit: it is measured again, alone, with the two builds alternating",strings.join(names[:],", ",context.temp_allocator))
            turn=0
            for size in plan.sizes {
                for scale in o.scales {
                    sub:=render_plan_only(plan,repeat,size,scale)
                    if len(sub.views)==0 {continue}
                    // The other build first this time.
                    order:=turn%2==0?[2]int{0,1}:[2]int{1,0}
                    turn+=1
                    for i in order {
                        if !render_session(root,&report,&report.runs[i],targets[i],sub,size,scale,out,true) {
                            fmt.eprintfln("mirai render: could not measure %s again at %s; see %s",targets[i].name,render_size_text(size,scale),render_log(out,fmt.tprintf("%s-repeat",targets[i].name),size,scale))
                            return 1
                        }
                    }
                }
            }
            render_judge(&report)
        }
    }
    if base_ref!="" && device!="" {render_base_save(root,report,base_commit,device,plan,fresh)}
    if report.device=="" {report.device=device}
    render_montages(&report,out)
    return render_finish(&report,join(out,"report.json"))
}

// The options of mirai render check; problem says what is wrong with them.
render_options_parse :: proc(args:[]string) -> (o:Render_Options,problem:string) {
    o.folder,o.base=".","main"
    for i:=0;i<len(args);i+=1 {
        option:^string
        switch args[i] {
        case "--base":       option=&o.base
        case "--checkout":   option=&o.checkout
        case "--views":      option=&o.views
        case "--sizes":      option=&o.sizes
        case "--scales":
            if i+1>=len(args) || args[i+1]=="" {return o,"--scales needs a value"}
            i+=1
            scales,problem:=render_scales_parse(args[i])
            if problem!="" {return o,problem}
            o.scales=scales
            continue
        case "--out":        option=&o.out
        case "--rerun":      option=&o.rerun
        case "--quality":    o.quality=true;continue
        case "--fast":       o.fast=true;continue
        case "--release":    o.release=true;continue
        case "--fresh-base": o.fresh_base=true;continue
        }
        if option!=nil {
            if i+1>=len(args) || args[i+1]=="" {return o,fmt.tprintf("%s needs a value",args[i])}
            i+=1
            option^=args[i]
            continue
        }
        if strings.has_prefix(args[i],"-") {return o,fmt.tprintf("there is no option %s",args[i])}
        if o.folder!="." {return o,fmt.tprintf("one project only, not %s and %s",o.folder,args[i])}
        o.folder=args[i]
    }
    if o.rerun!="" && (o.views!="" || o.sizes!="" || o.scales!=nil) {return o,"--rerun picks the views, the sizes and the scales: leave out --views, --sizes and --scales"}
    if o.scales==nil {o.scales=slice.clone([]int{100})}
    return o,""
}

// Caps the profile and capture frames of plan for --fast so every view runs
// in fewer frames while keeping its own saved-base keys (render_base_key).
// The frames before the first capture stay those of plan (warmup+frames):
// fewer leave the histories and the GI gathering, and base and checkout
// would differ by that alone.
render_plan_fast :: proc(plan:Render_Plan) -> Render_Plan {
    fast:=plan
    fast.frames=min(fast.frames,RENDER_FAST_FRAMES)
    fast.warmup=plan.warmup+plan.frames-fast.frames
    fast.interval=min(fast.interval,RENDER_FAST_INTERVAL)
    fast.captures=min(fast.captures,RENDER_FAST_CAPTURES)
    return fast
}

// The plan with only the views keys names at size and scale.
render_plan_only :: proc(plan:Render_Plan,keys:[]Render_Key,size:[2]int,scale:int) -> Render_Plan {
    only:=plan
    views:=make([dynamic]Render_View)
    for view in plan.views {
        if slice.contains(keys,Render_Key{view.name,size,scale}) {append(&views,view)}
    }
    only.views=views[:]
    return only
}

// The plan as the base names its scenes: a scene that git sees moved after
// the base (a commit, or the HEAD of a checkout) is opened at the path the
// base has it, so a view keeps comparing across the move.
render_plan_moved :: proc(root,relative,base:string,plan:Render_Plan) -> Render_Plan {
    if base=="" {return plan}
    from:=base
    if os.is_dir(base) {
        head,found:=render_git(base,"rev-parse","HEAD")
        if !found {return plan}
        from=head
    }
    assets,_:=strings.replace_all(project.folder_path(relative,.Assets,context.temp_allocator),"\\","/",context.temp_allocator)
    assets=strings.trim_prefix(assets,"./")
    // Commit by commit, the newest first: a scene changed since the base and
    // moved in a commit of its own is a rename there, not across the range.
    listed,ok:=render_git(root,"log","--format=","--name-status","-M","--diff-filter=R",strings.concatenate({from,"..HEAD"},context.temp_allocator),"--",assets)
    if !ok || listed=="" {return plan}
    moved:=plan
    views:=make([dynamic]Render_View)
    for view in plan.views {
        v:=view
        for line in strings.split_lines(listed,context.temp_allocator) {
            fields:=strings.split(line,"\t",context.temp_allocator)
            if len(fields)!=3 {continue}
            was,now:=strings.trim_prefix(fields[1],assets),strings.trim_prefix(fields[2],assets)
            if strings.trim_prefix(now,"/")==v.scene {v.scene=strings.clone(strings.trim_prefix(was,"/"))}
        }
        append(&views,v)
    }
    moved.views=views[:]
    return moved
}

// What a report marked: the views of its regressions and those it could not
// measure, and their sizes and scales.
render_flagged :: proc(report:Render_Report) -> (views:[]string,sizes:[][2]int,scales:[]int) {
    names:=make([dynamic]string)
    list:=make([dynamic][2]int)
    percents:=make([dynamic]int)
    mark :: proc(names:^[dynamic]string,list:^[dynamic][2]int,percents:^[dynamic]int,view:string,size:[2]int,scale:int) {
        if !slice.contains(names[:],view) {append(names,view)}
        if !slice.contains(list[:],size) {append(list,size)}
        if !slice.contains(percents[:],scale) {append(percents,scale)}
    }
    for v in report.verdicts {
        if v.failed {mark(&names,&list,&percents,v.view,v.size,v.scale)}
    }
    if head,found:=render_run_named(report,"head");found {
        for m in head.measures {
            if m.failure!="" {mark(&names,&list,&percents,m.view,m.size,m.scale)}
        }
    }
    return names[:],list[:],percents[:]
}

// The views whose cost the verdicts call a regression and that were not
// measured again yet.
render_repeat_list :: proc(report:Render_Report) -> []Render_Key {
    list:=make([dynamic]Render_Key)
    for v in report.verdicts {
        if v.metric=="cost" && v.failed && !v.repeated && v.note=="" {append(&list,Render_Key{v.view,v.size,v.scale})}
    }
    return list[:]
}

// The GPU of this machine as rhi names it (mirai doctor --probe-gpu, in a
// process of its own); empty when there is none.
@(private="file")
render_device :: proc() -> string {
    self,error:=os.get_executable_path(context.temp_allocator)
    if error!=nil {return ""}
    state,printed,_,exec_error:=subprocess.exec({command={self,"doctor","--probe-gpu"}},context.temp_allocator)
    line:=strings.trim_space(string(printed))
    if exec_error!=nil || state.exit_code!=0 || !strings.has_prefix(line,"device=") {return ""}
    return strings.clone(line[len("device="):])
}

// Where the measures of the base at commit are saved, for every checkout of
// the repository.
@(private="file")
render_saved_path :: proc(root,commit:string) -> string {
    return join(workspace.cache_folder(root,RENDER_SAVED,context.temp_allocator),fmt.tprintf("%s.json",commit))
}

// What a measure of a build depends on besides its commit: the tool that
// takes it, the project, the GPU, the view, its size and scale and the frames
// of the plan, and whether it was built dev. Two checks with the same key
// measure the same images.
render_base_key :: proc(project,device:string,plan:Render_Plan,view:Render_View,size:[2]int,scale:int,dev:=false) -> string {
    Keyed :: struct {
        version:int,
        project,device:string,
        size:[2]int,
        scale:int,
        warmup,frames,interval,captures:int,
        view:Render_View,
    }
    keyed:=Keyed{RENDER_SAVED_VERSION,project,device,size,scale,plan.warmup,plan.frames,plan.interval,plan.captures,view}
    text,_:=serial.text_encode(keyed,.Line,context.temp_allocator)
    return fmt.aprintf("%s%s%016x",dev?"dev-":"",plan.fit?"scene-":"",hash.fnv64a(text))
}

@(private="file")
render_saved_load :: proc(path:string) -> (saved:[dynamic]Render_Saved) {
    data,error:=os.read_entire_file(path,context.temp_allocator)
    if error!=nil {return}
    // One that cannot be read is measured again and written over.
    if serial.text_decode(string(data),&saved)!="" {return {}}
    return
}

// The measure saved under key that serves a check: any one for the quality
// alone; with the cost, one that measured it less than
// RENDER_SAVED_COST_HOURS ago.
render_saved_find :: proc(saved:[]Render_Saved,key:string,quality:bool,now:i64) -> (m:Render_Measure,found:bool) {
    for entry in saved {
        if entry.key!=key {continue}
        if !quality && (entry.quality || now-entry.date>RENDER_SAVED_COST_HOURS*3600) {continue}
        return entry.measure,true
    }
    return
}

// Puts entry in place of the one saved with its key, unless that one has the
// cost and entry does not.
render_saved_merge :: proc(saved:^[dynamic]Render_Saved,entry:Render_Saved) {
    for &old in saved {
        if old.key!=entry.key {continue}
        if entry.quality && !old.quality {return}
        old=entry
        return
    }
    append(saved,entry)
}

// Saves what the base measured in this check (the first fresh measures and
// the repeats) for the next checks against commit: only when nothing else
// loaded the GPU and the checkout measured is that commit. A view the base
// has no scene for is saved too: it stays so in that commit.
@(private="file")
render_base_save :: proc(root:string,report:Render_Report,commit,device:string,plan:Render_Plan,fresh:int) {
    base,found:=render_run_named(report,"base")
    if !found || base.loaded || base.checkout=="" {return}
    if measured,_:=render_git(base.checkout,"rev-parse","HEAD");measured!=commit {return}
    path:=render_saved_path(root,commit)
    saved:=render_saved_load(path)
    now:=time.time_to_unix(time.now())
    count:=0
    for list in ([2][]Render_Measure{base.measures[:fresh],base.repeats[:]}) {
        for m in list {
            if m.failure!="" && !m.scene_missing {continue}
            for view in plan.views {
                if view.name!=m.view {continue}
                render_saved_merge(&saved,{key=render_base_key(report.project,device,plan,view,m.size,m.scale,base.dev),date=now,quality=base.quality,measure=m})
                count+=1
            }
        }
    }
    if count==0 {return}
    text,_:=serial.text_encode(saved[:],.Pretty,context.temp_allocator)
    folder:=filepath.dir(path)
    if os.make_directory_all(folder)!=nil && !os.is_dir(folder) || os.write_entire_file(path,text)!=nil {
        fmt.eprintfln("mirai render: could not save the base in %s",path)
    }
}

// The time of now, UTC: for a folder name, or to read.
render_stamp :: proc(folder:bool) -> string {
    now:=time.now()
    y,mo,d:=time.date(now)
    h,mi,s:=time.clock_from_time(now)
    if folder {return fmt.aprintf("%04d%02d%02d-%02d%02d%02d",y,int(mo),d,h,mi,s)}
    return fmt.aprintf("%04d-%02d-%02d %02d:%02d:%02d UTC",y,int(mo),d,h,mi,s)
}

// The plan of the project, with only the views and sizes asked for.
render_plan_load :: proc(folder,views,sizes:string) -> (plan:Render_Plan,ok:bool) {
    path:=project.path(folder,RENDER_PLAN_FILE,allocator=context.temp_allocator)
    if !os.exists(path) && os.is_file(join(folder,CAPTURE_PLAN_FILE)) {
        cameras,problem:=capture_views_load(folder)
        if problem!="" {fmt.eprintfln("mirai render: %s",problem);return}
        path=cameras.path
        // Keep the camera's settling time, including the frames before the first shot.
        plan.fit=true
        plan.sizes=make([][2]int,1)
        plan.sizes[0]=cameras.plan.size
        plan.frames,plan.interval,plan.captures=BENCH_FRAMES,60,3
        plan.warmup=max(BENCH_WARMUP,cameras.plan.frames-plan.frames)
        plan.views=make([]Render_View,len(cameras.plan.views))
        for v,i in cameras.plan.views {
            plan.views[i]={name=v.name,scene=v.scene,position=v.position,target=v.target,fov=v.fov}
        }
    } else {
        data,error:=os.read_entire_file(path,context.allocator)
        if error!=nil {fmt.eprintfln("mirai render: could not read %s: provide %s or named cameras in %s",path,RENDER_PLAN_FILE,CAPTURE_PLAN_FILE);return}
        if problem:=serial.text_decode(string(data),&plan);problem!="" {fmt.eprintfln("mirai render: %s: %s",path,problem);return}
    }
    if sizes!="" {
        list:=make([dynamic][2]int)
        for text in strings.split(sizes,",",context.temp_allocator) {
            size,valid:=render_size_parse(text)
            if !valid {fmt.eprintfln("mirai render: --sizes is WxH sizes separated by commas, not '%s'",text);return}
            append(&list,size)
        }
        plan.sizes=list[:]
    }
    if views!="" {
        wanted:=strings.split(views,",",context.temp_allocator)
        kept:=make([dynamic]Render_View)
        for name in wanted {
            found:=false
            for view in plan.views {
                if view.name==name {append(&kept,view);found=true}
            }
            if !found {fmt.eprintfln("mirai render: %s has no view '%s'",path,name);return}
        }
        plan.views=kept[:]
    }
    switch {
    case len(plan.sizes)==0:    fmt.eprintfln("mirai render: %s: sizes is a list of [width, height]",path);return
    case len(plan.views)==0:    fmt.eprintfln("mirai render: %s: views is empty",path);return
    case plan.captures<2:       fmt.eprintfln("mirai render: %s: captures is 2 or more: the stability compares consecutive captures",path);return
    case plan.interval<1 || plan.frames<1 || plan.warmup<0: fmt.eprintfln("mirai render: %s: interval and frames are 1 or more, and warmup 0 or more",path);return
    }
    for size in plan.sizes {
        if size.x<64 || size.y<64 || size.x>4096 || size.y>4096 {fmt.eprintfln("mirai render: %s: the size %dx%d is not between 64 and 4096",path,size.x,size.y);return}
    }
    for view,i in plan.views {
        if !vcs.part_valid(view.name) || !vcs.path_valid(view.scene) {fmt.eprintfln("mirai render: %s: view %d needs a file name and a relative scene path",path,i+1);return}
        if len(view.position)!=len(view.target) || len(view.position)!=0 && len(view.position)!=3 {
            fmt.eprintfln("mirai render: %s: %s: position and target go together, with three numbers each",path,view.name)
            return
        }
        for step in view.play {
            if _,is_object:=api.json_members(string(step.step));!is_object {fmt.eprintfln("mirai render: %s: %s: each step of play has the params of play.step in step",path,view.name);return}
        }
        if view.fly.frames<0 || view.fly.frames>0 && len(view.position)!=3 {
            fmt.eprintfln("mirai render: %s: %s: fly.frames is 0 or more, and a view that flies needs position and target",path,view.name)
            return
        }
        if view.push.frames<0 || view.push.frames==1 || view.push.frames>1 && (len(view.position)!=3 || len(view.push.from)!=3 || len(view.push.to)!=3 || view.push.entity=="") {
            fmt.eprintfln("mirai render: %s: %s: push.frames is 0, or 2 or more, and a view that pushes needs position and target, push.entity and push.from and push.to with three numbers each",path,view.name)
            return
        }
    }
    return plan,true
}

render_size_parse :: proc(text:string) -> (size:[2]int,ok:bool) {
    cut:=strings.index_byte(text,'x')
    if cut<=0 {return}
    w,w_ok:=strconv.parse_int(strings.trim_space(text[:cut]),10)
    h,h_ok:=strconv.parse_int(strings.trim_space(text[cut+1:]),10)
    return {w,h},w_ok && h_ok
}

// What selects the mode of a build on the command line, after the command: dev unless --release.
@(private)
render_mode_flag :: proc(release:bool) -> string {return " --release" if release else ""}

@(private)
render_mode_name :: proc(release:bool) -> string {return "release" if release else "dev"}

// The editor a checkout built in that mode: --release also where builds
// before the modes left it.
@(private="file")
render_editor_program :: proc(checkout:string,release:bool) -> string {
    if !release {
        candidate:=project.path(checkout,".mirai","engine","dev",strings.concatenate({"mirai-editor",project.EXECUTABLE_SUFFIX},context.temp_allocator),allocator=context.temp_allocator)
        return strings.clone(candidate) if os.is_file(candidate) else ""
    }
    for candidate in ([2]string{
        project.path(checkout,".mirai","engine","release",strings.concatenate({"mirai-editor",project.EXECUTABLE_SUFFIX},context.temp_allocator),allocator=context.temp_allocator),
        project.path(checkout,".mirai","engine",strings.concatenate({"mirai-editor",project.EXECUTABLE_SUFFIX},context.temp_allocator),allocator=context.temp_allocator),
    }) {
        if os.is_file(candidate) {return strings.clone(candidate)}
    }
    return ""
}

render_git :: proc(folder:string,args:..string) -> (out:string,ok:bool) {
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,"git","-C",folder)
    append(&command,..args)
    state,stdout,_,error:=subprocess.exec({command=command[:]},context.allocator)
    return strings.trim_space(string(stdout)),error==nil && state.exit_code==0
}

render_same_folder :: proc(a,b:string) -> bool {
    x,_:=strings.replace_all(strings.trim_right(a,"/\\"),"\\","/",context.temp_allocator)
    y,_:=strings.replace_all(strings.trim_right(b,"/\\"),"\\","/",context.temp_allocator)
    return strings.equal_fold(x,y)
}

// The commit of a checkout, marked when its tracked files changed.
render_commit :: proc(checkout:string) -> string {
    commit,_:=render_git(checkout,"rev-parse","--short=10","HEAD")
    if changes,ok:=render_git(checkout,"status","--porcelain","--untracked-files=no");ok && changes!="" {return fmt.aprintf("%s+changes",commit)}
    return commit
}

// The commit of ref the check measures as its base. same: this checkout holds
// the sources of ref, so there is nothing to compare.
@(private="file")
render_base_resolve :: proc(root,ref:string) -> (commit:string,ok,same:bool) {
    ref:=ref
    // The pull requests land on the remote: a local main behind it is not main.
    if _,behind:=render_git(root,"merge-base","--is-ancestor",ref,strings.concatenate({"origin/",ref},context.temp_allocator));behind {
        ref=strings.concatenate({"origin/",ref})
    }
    found:bool
    commit,found=render_git(root,"rev-parse","--verify",strings.concatenate({ref,"^{commit}"},context.temp_allocator))
    if !found {fmt.eprintfln("mirai render: '%s' is neither a commit nor a branch; --base is a branch, a commit, a .json report or none",ref);return}
    ours,_:=render_git(root,"rev-parse","HEAD^{tree}")
    theirs,_:=render_git(root,"rev-parse",strings.concatenate({commit,"^{tree}"},context.temp_allocator))
    changes,_:=render_git(root,"status","--porcelain","--untracked-files=no")
    return commit,true,ours==theirs && changes==""
}

// The checkout of ref the check measures as its base, with the editor of the
// project at relative built in the mode of the check: render_base_checkout and
// render_base_build. same: this checkout holds the sources of ref, so there is
// nothing to compare.
render_base_prepare :: proc(root,ref,relative:string,release:=false) -> (target:Render_Target,ok,same:bool) {
    folder,commit,checked,sources:=render_base_checkout(root,ref)
    if !checked || sources {return {},checked,sources}
    target,ok=render_other_checkout("base",folder,relative,release,fmt.tprintf("%s (%s)",ref,commit[:10]))
    return target,ok,false
}

// An existing checkout may already have built its own project. External
// assets move independently of the checkout. Give that build its own copy,
// in its source format, even if the head migrates its copy.
render_other_checkout :: proc(name,checkout,id:string,release:bool,what:="",other:="") -> (target:Render_Target,ok:bool) {
    target.name,target.checkout=name,checkout
    if filepath.is_abs(id) {
        if problem:=measure_checkout_problem(checkout,id,other);problem!="" {
            fmt.eprintfln("mirai render: %s",problem)
            return
        }
        target.project=bench_copy(checkout,id)
        if problem:=session_mirror(id,target.project);problem!="" {fmt.eprintfln("mirai render: %s",problem);return}
    } else {
        target.project=join(checkout,id)
        if what=="" {
            target.editor=render_editor_program(checkout,release)
            if target.editor=="" {fmt.eprintfln("mirai render: %s has no built editor; build it there (mirai build editor %s%s)",checkout,id,render_mode_flag(release))}
            return target,target.editor!=""
        }
    }
    target.editor,ok=render_base_build(checkout,what if what!="" else checkout,target.project,release,migrate_copy=name=="head" && filepath.is_abs(id))
    return
}

// <main>/.worktrees/render-base, moved to the commit of ref. same: this
// checkout holds the sources of ref, so there is nothing to compare.
render_base_checkout :: proc(root,ref:string) -> (folder,commit:string,ok,same:bool) {
    resolved,sources:bool
    commit,resolved,sources=render_base_resolve(root,ref)
    if !resolved {return}
    if sources {return "",commit,true,true}
    folder=join(project.shared_root(root,context.temp_allocator),".worktrees","render-base")
    if !os.exists(folder) {
        if run(root,{"git","worktree","add","--quiet","--detach",folder,commit})!=0 {fmt.eprintfln("mirai render: git did not create the worktree %s",folder);return}
    } else if top,_:=render_git(folder,"rev-parse","--show-toplevel");!render_same_folder(top,folder) {
        // A folder left without its .git would move the checkout that holds it.
        fmt.eprintfln("mirai render: %s is not a worktree of the repository; remove it with rm -rf and run again",folder)
        return
    } else if _,moved:=render_git(folder,"checkout","--quiet","--detach","--force",commit);!moved {
        fmt.eprintfln("mirai render: %s did not move to %s; if it is not a worktree of the repository, remove it with git worktree remove or rm -rf",folder,commit)
        return
    }
    return folder,commit,true,false
}

// The editor of the checkout at folder, with the project at project (relative
// to it, or absolute) built by the checkout's own tool in the mode of the
// check: it rebuilds nothing that is current. what names the checkout.
render_base_build :: proc(folder,what,project_folder:string,release:=false,migrate_copy:=false) -> (editor:string,ok:bool) {
    launcher:=join(folder,"mirai")
    if !os.is_file(launcher) {
        fmt.eprintfln("mirai render: %s has no ./mirai; build it by hand and pass its report or its checkout (--checkout)",what)
        return
    }
    shell,_:=shell_executable()
    fmt.eprintfln("mirai render: building %s in %s",what,folder)
    slashed,_:=strings.replace_all(launcher,"\\","/",context.temp_allocator)
    if migrate_copy && run(folder,{shell,slashed,"migrate",project_folder})!=0 {return}
    if run(folder,{shell,slashed,"build","editor",project_folder,"--release"} if release else {shell,slashed,"build","editor",project_folder})!=0 {fmt.eprintfln("mirai render: could not build the editor of %s",what);return}
    editor=render_editor_program(folder,release)
    return editor,editor!=""
}

@(private="file")
render_log :: proc(out,name:string,size:[2]int,scale:int) -> string {
    return join(out,fmt.tprintf("%s-%s.log",name,render_size_name(size,scale)))
}

// Opens the editor of target at size, measures every view and closes it. A
// repeat goes to r.repeats, beside the first measures. The cost is measured
// alone among the checkouts of root: the measurement is taken once the editor
// is open and held until it closes.
@(private="file")
render_session :: proc(root:string,report:^Render_Report,r:^Render_Run,target:Render_Target,plan:Render_Plan,size:[2]int,scale:int,out:string,repeat:bool) -> bool {
    label:=repeat?fmt.tprintf("%s-repeat",target.name):target.name
    port:=RENDER_PORT
    e:=Render_Editor{run=r}
    measure:workspace.Lock
    defer workspace.lock_release(&measure)
    // Once its editor closed, the scenes it edited go with it.
    defer os.remove_all(render_copies(e.run.project))
    defer headless_close(&e)
    open:=headless_fit if plan.fit else headless_open
    if !open(&e,"render",label,target.editor,target.project,target.checkout,render_log(out,label,size,scale),size,&port,nil,0,scale) {
        if !e.scale_refused {return false}
        append(&report.warnings,fmt.aprintf("%s is older than --render-scale: it is not measured at %d %%",label,scale))
        return true
    }
    // The load matters only to the cost.
    if !r.quality {
        measure=measure_lock(root,"render check")
        if workspace.gpu_load(&report.warnings,{e.process.pid},fmt.tprintf("%s at %s, at the start",label,render_size_text(size,scale)),true) {r.loaded=true}
    }
    defer if !r.quality && workspace.gpu_load(&report.warnings,{e.process.pid},fmt.tprintf("%s at %s, at the end",label,render_size_text(size,scale)),false) {r.loaded=true}
    measured:=time.now()
    defer if !r.quality && workspace.builds_since(target.checkout,measured) {
        append(&report.warnings,fmt.aprintf("%s at %s: a build ran at low priority while it measured: the CPU cost may be noisy",label,render_size_text(size,scale)))
        r.loaded=true
    }
    folder:=join(out,label,render_size_name(size,scale))
    if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {return false}
    measures:=repeat?&r.repeats:&r.measures
    for view in plan.views {
        m:=render_measure(&e,plan,view,size,folder)
        m.scale=scale
        render_thermal_check(report,r,label,m)
        if !r.quality && m.memory_budget_mb>0 && m.memory_used_mb>RENDER_MEMORY_SHARE*m.memory_budget_mb {
            append(&report.warnings,fmt.aprintf("%s %s %s: the editor held %.0f MB of the GPU with a budget of %.0f MB: the system pages memory out and the cost does not count",label,render_size_text(size,scale),view.name,m.memory_used_mb,m.memory_budget_mb))
            r.loaded=true
        }
        switch {
        case m.failure!="":
            fmt.eprintfln("mirai render: %s %s: %s",label,view.name,m.failure)
        case r.quality:
            fmt.eprintfln("mirai render: %s %s %s: stability %.3f (worst %.3f), luminance %.4f",label,render_size_text(size,scale),view.name,m.stability,m.stability_worst,m.luma)
        case:
            fmt.eprintfln("mirai render: %s %s %s: frame %.2f ms, GPU %.2f ms, stability %.3f (worst %.3f), luminance %.4f",label,render_size_text(size,scale),view.name,m.frame_ms,m.gpu_ms,m.stability,m.stability_worst,m.luma)
        }
        if report.device=="" {report.device,_=api.json_string(api.json_member(string(r.conditions),"device"))}
        append(measures,m)
    }
    Status :: struct {validation_errors,asset_errors:int}
    status:Status
    if text,ok:=render_call(&e,"engine.status",struct{}{});ok {serial.text_decode(text,&status,skip_unknown=true)}
    if status.validation_errors>0 || status.asset_errors>0 {
        append(&r.notes,fmt.aprintf("%s: %d validation errors and %d asset errors (engine.diagnostics describes them)",render_size_text(size,scale),status.validation_errors,status.asset_errors))
    }
    return true
}

// <project>/.mirai/tmp/render-<pid>: the scenes the views of this run edit,
// apart from those of another run of the same project.
@(private="file")
render_copies :: proc(folder:string) -> string {
    return project.path(folder,".mirai","tmp",fmt.tprintf("render-%d",os.get_pid()),allocator=context.temp_allocator)
}

// One call; a field an older build does not take is left out, and the run
// says so.
@(private="file")
render_call :: proc(e:^Render_Editor,method:string,params:any) -> (result:string,ok:bool) {
    response,err,called,dropped:=headless_call(e,method,params)
    for field in dropped {
        note:=fmt.aprintf("%s does not take %s in this build: measured without it",method,field)
        if !slice.contains(e.run.notes[:],note) {append(&e.run.notes,note)}
    }
    if !called {fmt.eprintfln("mirai render: %s: %s",method,api.error_text(err,context.temp_allocator));return "",false}
    return response,true
}

// A capture of the window with the interface, frames after the last call.
@(private="file")
render_capture :: proc(e:^Render_Editor,path:string,frames:int) -> bool {
    _,ok:=render_call(e,"capture",struct{path:string,ui:bool,frames:int}{path,true,frames})
    return ok
}

// A warm view starts immediately. After loading, check twice so a completed
// asset can request its programs and pipelines. Mip selection continues during warmup.
render_load_step :: proc(text:string,frames,limit:int,was_clear:bool) -> (step:int,clear:bool,problem:string) {
    pending:=Measure_Pending{-1,-1,-1}
    if serial.text_decode(api.json_member(text,"pending"),&pending,skip_unknown=true)!="" ||
       min(pending.assets,pending.programs,pending.pipelines)<0 {
        return 0,false,"could not read pending work from engine.status"
    }
    clear=pending=={}
    if clear && (frames==0 || was_clear) {return}
    if frames>=limit {
        return 0,clear,fmt.aprintf("scene did not settle in %d frames: %v",frames,pending)
    }
    return min(MEASURE_SETTLE_CHUNK,limit-frames),clear,""
}

// Indirect light must start with the scene's geometry, not its stand-ins.
@(private="file")
render_preload :: proc(e:^Render_Editor,limit:int) -> (frames:int,problem:string) {
    clear:=false
    for {
        text,ok:=render_call(e,"engine.status",struct{}{})
        if !ok {return frames,"engine.status failed while loading the scene"}
        n:int
        n,clear,problem=render_load_step(text,frames,limit,clear)
        if n==0 {return}
        if !headless_step(e,n) {return frames,"engine.step failed while loading the scene"}
        frames+=n
    }
}

// A view of the plan: its scene (and its Play), its camera with the exposure
// of the scene, the frames that settle it, a profile, the captures and what
// they say.
@(private="file")
render_measure :: proc(e:^Render_Editor,plan:Render_Plan,view:Render_View,size:[2]int,folder:string) -> (m:Render_Measure) {
    m.view,m.size,m.luma_target=view.name,size,view.luma
    scene:=view.scene
    // A view that pushes an entity edits its scene, which the editor writes at once: it runs on a copy.
    if view.push.frames>0 {
        source:=project.path(project.folder_path(e.run.project,.Assets,context.temp_allocator),view.scene,allocator=context.temp_allocator)
        copied:=project.path_absolute(project.path(render_copies(e.run.project),filepath.base(view.scene),allocator=context.temp_allocator),context.temp_allocator)
        data,read:=os.read_entire_file(source,context.temp_allocator)
        if read==nil {
            _=os.make_directory_all(filepath.dir(copied))
            if serial.file_write_atomic(copied,data)==.None {scene=copied}
        }
        if scene==view.scene {m.failure="could not copy the scene for the push";return}
    }
    playing:=false
    defer if playing {_,_=render_call(e,"play.stop",struct{}{})}
    for {
        if _,ok:=render_call(e,"scene.open",struct{path:string}{scene});!ok {
            m.scene_missing=!os.is_file(project.path(project.folder_path(e.run.project,.Assets,context.temp_allocator),view.scene,allocator=context.temp_allocator))
            m.failure=m.scene_missing?fmt.aprintf("this build has no scene %s",view.scene):"scene.open failed"
            return
        }
        if len(view.play)>0 {
            if _,ok:=render_call(e,"play.start",struct{}{});!ok {m.failure="play.start failed";return}
            playing=true
            for step in view.play {
                for _ in 0..<max(step.repeat,1) {
                    if _,ok:=render_call(e,"play.step",step.step);!ok {m.failure="play.step failed";return}
                }
            }
        }
        if len(view.position)==3 {
            if _,ok:=render_call(e,"camera.set",Camera_Set{position=view.position,target=view.target,fov=view.fov,exposure="scene"});!ok {m.failure="camera.set failed";return}
        }
        // A camera cut restarts jitter. Start the clock for waves and paused games too.
        if _,stepped:=render_call(e,"engine.step",struct{frames:int,seconds:f64}{1,0});!stepped {m.failure="engine.step failed";return}
        // Play steps are stateful. Run their script only once.
        if playing || m.preload_frames!=0 {break}
        m.preload_frames,m.failure=render_preload(e,max(BENCH_WARMUP,plan.warmup+plan.frames))
        if m.failure!="" {return}
        if m.preload_frames==0 {break}
    }
    // Keep the measured take a fixed length. profile.capture runs by the clock and comes last.
    if !headless_step(e,plan.warmup+plan.frames-1) {m.failure="engine.step failed";return}
    Status :: struct {render_width,render_height:int,gpu_memory:struct {used_mb,budget_mb:f64},pending:Measure_Pending}
    status:Status
    if status_text,ok:=render_call(e,"engine.status",struct{}{});!ok || serial.text_decode(status_text,&status,skip_unknown=true)!="" {
        m.failure="could not read engine.status before the captures"
        return
    }
    if status.pending!={} {m.failure=fmt.aprintf("stand-ins after warmup: %v",status.pending);return}
    m.render={status.render_width,status.render_height}
    m.memory_used_mb,m.memory_budget_mb=status.gpu_memory.used_mb,status.gpu_memory.budget_mb
    images:=make([dynamic]string)
    for i in 0..<plan.captures {
        path:=join(folder,fmt.tprintf("%s-%d.png",view.name,i+1))
        path,_=strings.replace_all(path,"\\","/")
        if !render_capture(e,path,i==0?1:plan.interval) {m.failure="capture failed";return}
        append(&images,path)
    }
    m.images=images[:]
    render_scene_capture(e,view,folder,&m)
    if m.scene_image=="" {m.failure="scene capture failed";return}
    Rects :: struct {window:struct {size:[2]f64},layout:struct {bar,left,right,bottom:[4]f64}}
    rects:Rects
    if inspect,ok:=render_call(e,"editor.inspect",struct{}{});ok {serial.text_decode(inspect,&rects,skip_unknown=true)}
    m.diff_map=join(folder,fmt.tprintf("%s-diff.png",view.name))
    m.diff_map,_=strings.replace_all(m.diff_map,"\\","/")
    region,measured:=render_images(&m,rects.window.size,rects.layout.bar,rects.layout.left,rects.layout.right,rects.layout.bottom)
    m.region={region.x,region.y,region.w,region.h}
    if !measured {m.failure="the captures could not be read or compared";return}
    if !e.run.quality {
        text,profiled:=render_call(e,"profile.capture",Profile_Capture{frames=plan.frames,advance=true,label=view.name,top=max(min(plan.frames/2,64),1),details=true})
        if !profiled {m.failure="profile.capture failed";return}
        summary:Bench_Summary
        if serial.text_decode(text,&summary,skip_unknown=true)!="" {m.failure="profile.capture gave no summary";return}
        if problem:=bench_problem(summary,plan.frames);problem!="" {m.failure=strings.clone(problem);return}
        m.frame_ms,m.frame_p95_ms,m.gpu_ms,m.cpu_ms=summary.frame.p50_ms,summary.frame.p95_ms,summary.frame.gpu_ms,summary.frame.cpu_ms
        passes:=make([]Render_Pass,len(summary.gpu))
        for pass,i in summary.gpu {passes[i]={pass.name,pass.mean_ms}}
        m.passes=passes
        m.metrics=render_metrics_of(text)
        if e.run.conditions=="" {e.run.conditions=summary.conditions}
    }
    if view.fly.frames>0 {
        free:=render_free_region(rects.window.size,int(rects.window.size.x),int(rects.window.size.y),rects.layout.bar,rects.layout.left,rects.layout.right,rects.layout.bottom)
        m.failure=render_fly(e,plan,view,folder,{f64(free.x)+0.5*f64(free.w),f64(free.y)+0.5*f64(free.h)},region,&m)
    }
    if view.push.frames>0 && m.failure=="" {m.failure=render_push(e,plan,view,folder,region,&m)}
    return
}

// Pushes the entity of the view a step a frame, capturing midway and
// RENDER_PUSH_AFTER frames after it stops, then lets the image settle where it
// stopped and midway: what each capture has against the same pose settled is
// what the histories leave behind a moving shadow, and how fast it goes.
@(private="file")
render_push :: proc(e:^Render_Editor,plan:Render_Plan,view:Render_View,folder:string,region:img.Region,m:^Render_Measure) -> string {
    push:=view.push
    if _,ok:=render_call(e,"camera.set",Camera_Set{view.position,view.target,view.fov,"manual",push.ev100});!ok {return "camera.set failed before the push"}
    place :: proc(e:^Render_Editor,push:Render_Push,share:f64) -> bool {
        at:=make([]f64,3,context.temp_allocator)
        for i in 0..<3 {at[i]=push.from[i]+(push.to[i]-push.from[i])*share}
        Moved :: struct {position:[]f64}
        _,ok:=render_call(e,"scene.write",struct{root:string,entities:[]Moved}{push.entity,{{at}}})
        return ok
    }
    capture :: proc(e:^Render_Editor,folder,name:string,frames:int) -> (path:string,ok:bool) {
        path,_=strings.replace_all(join(folder,name),"\\","/")
        return path,render_capture(e,path,frames)
    }
    if !place(e,push,0) || !headless_step(e,plan.warmup) {return "the push could not start"}
    midway:=push.frames/2
    moving:string
    for k in 1..=push.frames {
        if !place(e,push,f64(k)/f64(push.frames)) {return "scene.write failed during the push"}
        if k==midway {
            ok:bool
            if moving,ok=capture(e,folder,fmt.tprintf("%s-push-moving.png",view.name),1);!ok {return "capture failed during the push"}
        } else if !headless_step(e,1) {return "engine.step failed during the push"}
    }
    frames:=RENDER_PUSH_AFTER
    after:[len(frames)]string
    for count,i in frames {
        ok:bool
        if after[i],ok=capture(e,folder,fmt.tprintf("%s-push-after-%d.png",view.name,count),count-(i>0?frames[i-1]:0));!ok {return "capture failed after the push"}
    }
    settled,settled_ok:=capture(e,folder,fmt.tprintf("%s-push-settled.png",view.name),plan.warmup)
    if !settled_ok {return "capture failed once the push settled"}
    if !place(e,push,f64(midway)/f64(push.frames)) {return "scene.write failed going back midway"}
    moving_settled,moving_ok:=capture(e,folder,fmt.tprintf("%s-push-moving-settled.png",view.name),plan.warmup)
    if !moving_ok {return "capture failed midway settled"}
    _=place(e,push,0)
    distance :: proc(a,b:string,region:img.Region) -> (mae:f64,ok:bool) {
        first,first_error:=img.image_load(a)
        defer img.image_destroy(&first)
        second,second_error:=img.image_load(b)
        defer img.image_destroy(&second)
        if first_error!=.None || second_error!=.None {return}
        diff,error:=img.image_diff(first,second,region)
        return diff.mae,error==.None
    }
    ok:bool
    if m.push_error,ok=distance(moving,moving_settled,region);!ok {return "the captures of the push could not be compared"}
    distances:[len(frames)]f64
    for path,i in after {
        if distances[i],ok=distance(path,settled,region);!ok {return "the captures of the push could not be compared"}
    }
    m.pushed,m.push_step=true,distances[0]
    m.push_settle={render_settle_frames(distances[:],frames[:],0.1),render_settle_frames(distances[:],frames[:],0.01)}
    return ""
}

// The first of frames after which every distance stays within share of the
// first one, or the floor no change shows below (RENDER_STABILITY_FLOOR); -1
// when the last one does not.
render_settle_frames :: proc(distances:[]f64,frames:[]int,share:f64) -> int {
    if len(distances)==0 {return -1}
    limit:=max(share*distances[0],RENDER_STABILITY_FLOOR)
    settled:=-1
    for i:=len(distances)-1;i>=0;i-=1 {
        if distances[i]>limit {break}
        settled=frames[i]
    }
    return settled
}

// Flies from the place of the view and captures right after and
// RENDER_MOTTLE_AFTER frames later, then settles there and captures again:
// what the first has over the last is the trail the histories leave behind a
// moving camera, and the blotches of the first two against the last are those
// of light that has not gathered its samples yet.
@(private="file")
render_fly :: proc(e:^Render_Editor,plan:Render_Plan,view:Render_View,folder:string,center:[2]f64,region:img.Region,m:^Render_Measure) -> string {
    fly:=view.fly
    if _,ok:=render_call(e,"camera.set",Camera_Set{view.position,view.target,view.fov,"manual",fly.ev100});!ok {return "camera.set failed before the flight"}
    if !headless_step(e,plan.warmup) {return "engine.step failed before the flight"}
    // A mouse_position or a mouse_delta left out keeps the pointer; keys and buttons listed are those held.
    Event :: struct {
        mouse_position:[]f64 `mirai:"optional"`,
        mouse_buttons,keys:[]string,
        mouse_delta:[]f64 `mirai:"optional"`,
    }
    at,turn:=center,fly.turn
    right:=[]string{"right"}
    events:=make([dynamic]Event,0,fly.frames+2,context.temp_allocator)
    append(&events,Event{mouse_position=at[:],mouse_buttons=right})
    for _ in 0..<fly.frames {append(&events,Event{mouse_buttons=right,keys=fly.keys,mouse_delta=turn[:]})}
    append(&events,Event{})
    for start:=0;start<len(events);start+=RENDER_FLY_EVENTS {
        if _,ok:=render_call(e,"editor.input",struct{events:[]Event}{events[start:min(start+RENDER_FLY_EVENTS,len(events))]});!ok {return "editor.input failed during the flight"}
    }
    paths:[3]string
    for name,i in ([3]string{"moving","after","settled"}) {
        if i==2 && !headless_step(e,plan.warmup) {return "engine.step failed after the flight"}
        path,_:=strings.replace_all(join(folder,fmt.tprintf("%s-%s.png",view.name,name)),"\\","/")
        if !render_capture(e,path,i==1?RENDER_MOTTLE_AFTER-1:1) {return "capture failed during the flight"}
        paths[i]=path
    }
    images:[3]img.Image
    defer {for &image in images {img.image_destroy(&image)}}
    for path,i in paths {
        error:img.Error
        if images[i],error=img.image_load(path);error!=.None {return "the captures of the flight could not be read"}
    }
    trail_map:img.Image
    diff,error:=img.image_diff(images[0],images[2],region,img.DEFAULT_PIXEL_THRESHOLD,&trail_map)
    if error!=.None {return "the captures of the flight could not be compared"}
    defer img.image_destroy(&trail_map)
    m.flown,m.trail=true,diff.excess
    m.trail_map,_=strings.replace_all(join(folder,fmt.tprintf("%s-trail.png",view.name)),"\\","/")
    if img.image_write(m.trail_map,trail_map)!=.None {m.trail_map=""}
    mottle_map:img.Image
    moving,moving_error:=img.image_mottle(images[0],images[2],region,&mottle_map)
    if moving_error!=.None {return "the blotches of the flight could not be measured"}
    defer img.image_destroy(&mottle_map)
    after,after_error:=img.image_mottle(images[1],images[2],region)
    if after_error!=.None {return "the blotches of the flight could not be measured"}
    m.mottle,m.mottle_after=moving.mean,after.mean
    m.mottle_map,_=strings.replace_all(join(folder,fmt.tprintf("%s-mottle.png",view.name)),"\\","/")
    if img.image_write(m.mottle_map,mottle_map)!=.None {m.mottle_map=""}
    return ""
}

// The part of the window the bar and the panels leave to the scene, as the
// editor finds it (free_region), in pixels of an image width wide.
render_free_region :: proc(window:[2]f64,width,height:int,bar,left,right,bottom:[4]f64) -> img.Region {
    size:=window
    if size.x<=0 || size.y<=0 {size={f64(width),f64(height)}}
    x0,x1:=16.0,size.x-16
    y0,y1:=bar[3]+16,size.y-16
    if left[2]>0 && left[3]>0 {x0=max(x0,left[0]+left[2]+16)}
    if right[2]>0 && right[3]>0 {x1=min(x1,right[0]-16)}
    if bottom[2]>0 && bottom[3]>0 {y1=min(y1,bottom[1]-16)}
    if x1-x0<64 {x0,x1=16,size.x-16}
    if y1-y0<64 {y0,y1=bar[3]+16,size.y-16}
    scale:=f64(width)/size.x
    return {int(x0*scale),int(y0*scale),max(int((x1-x0)*scale),1),max(int((y1-y0)*scale),1)}
}

// Stability and luminance of the captures of m over the free region.
@(private="file")
render_images :: proc(m:^Render_Measure,window:[2]f64,bar,left,right,bottom:[4]f64) -> (region:img.Region,ok:bool) {
    images:=make([]img.Image,len(m.images))
    defer {for &image in images {img.image_destroy(&image)}}
    for path,i in m.images {
        error:img.Error
        images[i],error=img.image_load(path)
        if error!=.None {return}
    }
    first:=images[0]
    region=render_free_region(window,first.width,first.height,bar,left,right,bottom)
    if resolved,error:=img.region_resolve(first,region);error==.None {region=resolved} else {return}
    stats,stats_error:=img.image_stats(first,region)
    if stats_error!=.None {return}
    m.luma=f64(stats.mean_luma)
    tiles:[RENDER_TILES*RENDER_TILES]f64
    pairs:=0
    for i in 1..<len(images) {
        diff_map:img.Image
        diff,error:=img.image_diff(images[i-1],images[i],region,img.DEFAULT_PIXEL_THRESHOLD,i==1?&diff_map:nil)
        if error!=.None {return}
        if i==1 {
            if img.image_write(m.diff_map,diff_map)!=.None {m.diff_map=""}
            img.image_destroy(&diff_map)
        }
        m.stability+=diff.mae
        for &tile,t in tiles {
            tx,ty:=t%RENDER_TILES,t/RENDER_TILES
            area:=img.Region{region.x+tx*region.w/RENDER_TILES,region.y+ty*region.h/RENDER_TILES,region.w/RENDER_TILES,region.h/RENDER_TILES}
            local,local_error:=img.image_diff(images[i-1],images[i],area)
            if local_error!=.None {return}
            tile+=local.mae
        }
        pairs+=1
    }
    m.stability/=f64(pairs)
    for tile in tiles {m.stability_worst=max(m.stability_worst,tile/f64(pairs))}
    return region,true
}

render_run_named :: proc(report:Render_Report,name:string) -> (run:Render_Run,found:bool) {
    for r in report.runs {
        if r.name==name {return r,true}
    }
    return
}

render_measure_find :: proc(list:[]Render_Measure,view:string,size:[2]int,scale:int) -> (m:Render_Measure,found:bool) {
    for candidate in list {
        if candidate.view==view && candidate.size==size && candidate.scale==scale {return candidate,true}
    }
    return
}

@(private="file")
render_report_load :: proc(path:string) -> (report:Render_Report,ok:bool) {
    data,error:=os.read_entire_file(path,context.allocator)
    if error!=nil {fmt.eprintfln("mirai render: could not read %s",path);return}
    if problem:=serial.text_decode(string(data),&report);problem!="" {fmt.eprintfln("mirai render: %s is not a report of mirai render check: %s",path,problem);return}
    return report,true
}

// The verdicts of head against base and against the art direction. The cost
// is judged where both measured it, on the repeat when both repeated it. A
// view the base has no scene for is not compared; one it failed to measure
// leaves the check without its answer, so it does not pass.
render_judge :: proc(report:^Render_Report) {
    clear(&report.verdicts)
    report.regressions,report.failed_views=0,0
    add :: proc(report:^Render_Report,verdict:Render_Verdict) {
        append(&report.verdicts,verdict)
        if verdict.failed {report.regressions+=1}
    }
    stops :: proc(a,b:f64) -> f64 {return math.log2(max(b,1e-6)/max(a,1e-6))}
    stability :: proc(report:^Render_Report,m:Render_Measure,metric:string,base,head:f64,floor:f64=RENDER_STABILITY_FLOOR) {
        ratio:=head/max(base,1e-6)
        add(report,{view=m.view,size=m.size,scale=m.scale,metric=metric,base=base,head=head,change=ratio,failed=ratio>RENDER_STABILITY_LIMIT && head-base>floor})
    }
    head,has_head:=render_run_named(report^,"head")
    if !has_head {return}
    base,has_base:=render_run_named(report^,"base")
    for m in head.measures {
        if m.failure!="" {report.failed_views+=1;continue}
        b,found:=render_measure_find(base.measures[:],m.view,m.size,m.scale)
        if m.luma_target>0 {
            change:=stops(m.luma_target,m.luma)
            // Off its art direction in the base too, it is not this change.
            inherited:=found && b.failure=="" && abs(stops(m.luma_target,b.luma))>RENDER_LUMA_LIMIT
            add(report,{view=m.view,size=m.size,scale=m.scale,metric="art",base=m.luma_target,head=m.luma,change=change,failed=abs(change)>RENDER_LUMA_LIMIT && !inherited,note=inherited?"also in the base":""})
        }
        if !has_base {continue}
        if !found || b.failure!="" {
            if found && !b.scene_missing {report.failed_views+=1}
            add(report,{view=m.view,size=m.size,scale=m.scale,metric="base",note=found?fmt.aprintf("not measured in the base: %s",b.failure):"not measured: the base has no such view"})
            continue
        }
        if !head.quality && !base.quality && head.dev==base.dev {
            h,c:=m,b
            again,head_again:=render_measure_find(head.repeats[:],m.view,m.size,m.scale)
            before,base_again:=render_measure_find(base.repeats[:],m.view,m.size,m.scale)
            repeated:=head_again && base_again && again.failure=="" && before.failure==""
            if repeated {h,c=again,before}
            first:=repeated?[2]f64{b.frame_ms,m.frame_ms}:{}
            if c.render!=h.render {
                add(report,{view=m.view,size=m.size,scale=m.scale,metric="cost",base=c.frame_ms,head=h.frame_ms,failed=true,note=fmt.aprintf("they drew %dx%d and %dx%d: not comparable",c.render.x,c.render.y,h.render.x,h.render.y),repeated=repeated,first=first})
            } else {
                change:=h.frame_ms/max(c.frame_ms,1e-6)-1
                add(report,{view=m.view,size=m.size,scale=m.scale,metric="cost",base=c.frame_ms,head=h.frame_ms,change=change,failed=change>RENDER_COST_LIMIT,repeated=repeated,first=first})
            }
        }
        stability(report,m,"stability",b.stability,m.stability)
        stability(report,m,"stability_worst",b.stability_worst,m.stability_worst)
        if m.flown && b.flown {
            stability(report,m,"trail",b.trail,m.trail)
            stability(report,m,"mottle",b.mottle,m.mottle,RENDER_MOTTLE_FLOOR)
            stability(report,m,"mottle_after",b.mottle_after,m.mottle_after,RENDER_MOTTLE_FLOOR)
        }
        if m.pushed && b.pushed {stability(report,m,"push",b.push_error,m.push_error)}
        render_flip_verdicts(report,m)
        change:=stops(b.luma,m.luma)
        // Back to its art direction from a base away from it: the change mends it.
        mended:=m.luma_target>0 && abs(stops(m.luma_target,m.luma))<=RENDER_LUMA_LIMIT && abs(stops(m.luma_target,b.luma))>RENDER_LUMA_LIMIT
        add(report,{view=m.view,size=m.size,scale=m.scale,metric="luma",base=b.luma,head=m.luma,change=change,failed=abs(change)>RENDER_LUMA_LIMIT && !mended,note=mended?"back to its art direction":""})
    }
}

// The first capture of base and of head side by side, per view and size.
@(private="file")
render_montages :: proc(report:^Render_Report,out:string) {
    head,has_head:=render_run_named(report^,"head")
    base,has_base:=render_run_named(report^,"base")
    if !has_head || !has_base {return}
    for m in head.measures {
        for b in base.measures {
            if b.view!=m.view || b.size!=m.size || b.scale!=m.scale || len(b.images)==0 || len(m.images)==0 {continue}
            if !os.is_file(b.images[0]) || !os.is_file(m.images[0]) {continue}
            path:=join(out,fmt.tprintf("%s-%s.png",m.view,render_size_name(m.size,m.scale)))
            _,_=img.image_montage({b.images[0],m.images[0]},path)
        }
    }
}

// Writes the report and says what it found; 1 with a regression or a view
// that could not be measured.
@(private="file")
render_finish :: proc(report:^Render_Report,path:string) -> int {
    text,_:=serial.text_encode(report^,.Pretty,context.temp_allocator)
    if os.write_entire_file(path,text)!=nil {fmt.eprintfln("mirai render: could not write %s",path)}
    head,_:=render_run_named(report^,"head")
    base,has_base:=render_run_named(report^,"base")
    fmt.printfln("Render check of %s on %s",report.project,report.device!=""?report.device:"an unnamed GPU")
    fmt.printfln("  head %s, built %s",head.commit,render_mode_name(!head.dev))
    if has_base {fmt.printfln("  base %s",base.commit!=""?base.commit:"(report)")}
    fmt.println()
    fmt.printfln("%-16s %-14s %-34s %-30s %s","view","size","frame ms (p50)","stability (luma MAE)","mean luminance")
    for m in head.measures {
        if m.failure!="" {fmt.printfln("%-16s %-14s not measured: %s",m.view,render_size_text(m.size,m.scale),m.failure);continue}
        cells:[3]string
        art:string
        cells[0]=head.quality?"no cost":fmt.tprintf("%.2f",m.frame_ms)
        cells[1]=fmt.tprintf("%.3f (worst %.3f)",m.stability,m.stability_worst)
        trail:=m.flown?fmt.tprintf("; trail %.3f",m.trail):""
        mottle:=m.flown?fmt.tprintf("; blotches %.2f %%, at %d frames %.2f %%",m.mottle,RENDER_MOTTLE_AFTER,m.mottle_after):""
        pushed:=m.pushed?fmt.tprintf("; push %.3f from settled, settles 90 %% in %d and 99 %% in %d frames",m.push_error,m.push_settle[0],m.push_settle[1]):""
        flip:=""
        cells[2]=fmt.tprintf("%.4f",m.luma)
        for v in report.verdicts {
            if v.view!=m.view || v.size!=m.size || v.scale!=m.scale {continue}
            mark:=v.failed?" REGRESSION":""
            switch v.metric {
            case "base":
                cells[0]=v.note
            case "cost":
                cells[0]=v.note!=""?fmt.tprintf("%s%s",v.note,mark):fmt.tprintf("%.2f → %.2f (%+.0f %%)%s",v.base,v.head,v.change*100,mark)
                if v.repeated {cells[0]=fmt.tprintf("%s; before %.2f → %.2f",cells[0],v.first[0],v.first[1])}
            case "stability":
                cells[1]=fmt.tprintf("%.3f → %.3f (×%.1f)%s",v.base,v.head,v.change,mark)
            case "luma":
                cells[2]=fmt.tprintf("%.4f → %.4f (%+.2f stops)%s",v.base,v.head,v.change,mark)
            case "art":
                art=fmt.tprintf("; art %.4f (%+.2f stops)%s",v.base,v.change,v.note!=""?fmt.tprintf(", %s",v.note):mark)
            case "stability_worst":
                if v.failed {cells[1]=fmt.tprintf("%s; worst %.3f → %.3f REGRESSION",cells[1],v.base,v.head)}
            case "trail":
                trail=fmt.tprintf("; trail %.3f → %.3f (×%.1f)%s",v.base,v.head,v.change,mark)
            case "mottle":
                mottle=fmt.tprintf("; blotches %.2f → %.2f %% (×%.1f)%s",v.base,v.head,v.change,mark)
            case "mottle_after":
                mottle=fmt.tprintf("%s, at %d frames %.2f → %.2f %% (×%.1f)%s",strings.split(mottle,", at ",context.temp_allocator)[0],RENDER_MOTTLE_AFTER,v.base,v.head,v.change,mark)
            case "push":
                pushed=fmt.tprintf("; push %.3f → %.3f from settled (×%.1f)%s, settles 90 %% in %d and 99 %% in %d frames",v.base,v.head,v.change,mark,m.push_settle[0],m.push_settle[1])
            case "flip","flip_p99":
                flip=fmt.tprintf("%s; %s%s",flip,render_verdict_text(v),mark)
            }
        }
        fmt.printfln("%-16s %-14s %-34s %-30s %s%s%s%s%s%s",m.view,render_size_text(m.size,m.scale),cells[0],cells[1],cells[2],art,trail,mottle,pushed,flip)
    }
    render_metrics_print(report^)
    for run in report.runs {
        for note in run.notes {fmt.printfln("  %s: %s",run.name,note)}
    }
    if len(report.warnings)>0 {
        fmt.println()
        for warning in report.warnings {fmt.printfln("WARNING: %s",warning)}
    }
    fmt.println()
    fmt.printfln("Report: %s",path)
    fmt.println()
    for line in render_summary(report^) {fmt.println(line)}
    return report.failed_views>0 || report.regressions>0?1:0
}

// The end of what the check says: each view that regressed with every metric
// that did and its change, and the GPU pass that changed most; the views it
// could not measure or compare; and what that means for the change.
render_summary :: proc(report:Render_Report) -> []string {
    lines:=make([dynamic]string)
    head,_:=render_run_named(report,"head")
    base,_:=render_run_named(report,"base")
    regressed:=make([dynamic]Render_Key,context.temp_allocator)
    for v in report.verdicts {
        key:=Render_Key{v.view,v.size,v.scale}
        if v.failed && !slice.contains(regressed[:],key) {append(&regressed,key)}
    }
    for key in regressed {
        b:=strings.builder_make()
        fmt.sbprintf(&b,"REGRESSION %s %s:",key.view,render_size_text(key.size,key.scale))
        first:=true
        for v in report.verdicts {
            if !v.failed || v.view!=key.view || v.size!=key.size || v.scale!=key.scale {continue}
            fmt.sbprintf(&b,"%s %s",first?"":";",render_verdict_text(v))
            first=false
        }
        h,has_head:=render_measure_find(head.repeats[:],key.view,key.size,key.scale)
        if !has_head {h,has_head=render_measure_find(head.measures[:],key.view,key.size,key.scale)}
        c,has_base:=render_measure_find(base.repeats[:],key.view,key.size,key.scale)
        if !has_base {c,has_base=render_measure_find(base.measures[:],key.view,key.size,key.scale)}
        if has_head && has_base {
            if name,before,after,changed:=render_pass_change(c.passes,h.passes);changed {
                fmt.sbprintf(&b,"; the pass that changed most: %s, %.2f → %.2f ms (%+.2f)",name,before,after,after-before)
            }
        }
        append(&lines,strings.to_string(b))
    }
    for v in report.verdicts {
        if v.metric=="base" {append(&lines,fmt.aprintf("Not compared %s %s: %s",v.view,render_size_text(v.size,v.scale),v.note))}
    }
    for m in head.measures {
        if m.failure!="" {append(&lines,fmt.aprintf("Not measured %s %s: %s",m.view,render_size_text(m.size,m.scale),m.failure))}
    }
    if head.quality {append(&lines,"Quality only (--quality): stability, luminance, trail and blotches; the cost was neither measured nor judged.")}
    switch {
    case report.failed_views>0:
        append(&lines,fmt.aprintf("%d views were not measured: the check does not pass.",report.failed_views))
    case report.regressions>0:
        append(&lines,fmt.aprintf("%d regressions: the change is not accepted.",report.regressions))
    case len(report.warnings)>0:
        append(&lines,"No regressions, with the warnings above: if the GPU had another load, measure again without it.")
    case:
        append(&lines,"No regressions.")
    }
    return lines[:]
}

// A verdict as the summary says it.
@(private="file")
render_verdict_text :: proc(v:Render_Verdict) -> string {
    switch v.metric {
    case "cost":
        if v.note!="" {return fmt.tprintf("frame: %s",v.note)}
        text:=fmt.tprintf("frame %.2f → %.2f ms (%+.0f %%)",v.base,v.head,v.change*100)
        if v.repeated {text=fmt.tprintf("%s on the repeat; the first time %.2f → %.2f ms",text,v.first[0],v.first[1])}
        return text
    case "stability":       return fmt.tprintf("stability %.3f → %.3f (×%.1f)",v.base,v.head,v.change)
    case "stability_worst": return fmt.tprintf("worst tile %.3f → %.3f (×%.1f)",v.base,v.head,v.change)
    case "trail":           return fmt.tprintf("trail %.3f → %.3f (×%.1f)",v.base,v.head,v.change)
    case "mottle":          return fmt.tprintf("blotches %.2f → %.2f %% (×%.1f)",v.base,v.head,v.change)
    case "mottle_after":    return fmt.tprintf("blotches at %d frames %.2f → %.2f %% (×%.1f)",RENDER_MOTTLE_AFTER,v.base,v.head,v.change)
    case "push":            return fmt.tprintf("push %.3f → %.3f from settled (×%.1f)",v.base,v.head,v.change)
    case "luma":            return fmt.tprintf("luminance %.4f → %.4f (%+.2f stops)",v.base,v.head,v.change)
    case "art":             return fmt.tprintf("luminance %.4f against %.4f of its art direction (%+.2f stops)",v.head,v.base,v.change)
    case "flip","flip_p99": return render_flip_text(v)
    }
    return v.metric
}

// The GPU pass whose time changed most from base to head, by name; one that
// only one of them draws counts from zero.
render_pass_change :: proc(base,head:[]Render_Pass) -> (name:string,before,after:f64,found:bool) {
    most:=-1.0
    time_of :: proc(passes:[]Render_Pass,name:string) -> (ms:f64,found:bool) {
        for pass in passes {
            if pass.name==name {return pass.ms,true}
        }
        return
    }
    for pass in head {
        ms,_:=time_of(base,pass.name)
        if abs(pass.ms-ms)>most {name,before,after,most,found=pass.name,ms,pass.ms,abs(pass.ms-ms),true}
    }
    for pass in base {
        if _,drawn:=time_of(head,pass.name);!drawn && pass.ms>most {name,before,after,most,found=pass.name,pass.ms,0,pass.ms,true}
    }
    return
}

// mirai render compare: the head run of a report against the head run of another.
@(private="file")
render_compare_files :: proc(base_path,head_path:string) -> int {
    base,base_ok:=render_report_load(base_path)
    head,head_ok:=render_report_load(head_path)
    if !base_ok || !head_ok {return 2}
    base_run,base_found:=render_run_named(base,"head")
    head_run,head_found:=render_run_named(head,"head")
    if !base_found || !head_found {fmt.eprintln("mirai render: both reports need a head run");return 2}
    base_run.name="base"
    report:=Render_Report{project=head.project,device=head.device,date=render_stamp(false)}
    append(&report.warnings,..head.warnings[:])
    append(&report.warnings,..base.warnings[:])
    append(&report.runs,head_run,base_run)
    render_flip(&report,filepath.dir(head_path))
    render_judge(&report)
    return render_finish(&report,join(filepath.dir(head_path),"compare.json"))
}

// The default limits of FLIP between head and base (Render_Flip_Limit).
// Two captures of one build of a foggy view whose GI differs give a mean of
// 0.017 and a 99th percentile of 0.095; 3 % less light over most of a view
// gives a mean of 0.04, and 15 % more or less light over 3 % of it a 99th
// percentile of 0.18 and above.
RENDER_FLIP_MEAN :: 0.03
RENDER_FLIP_P99 :: 0.15

// The scene alone of the view after its captures, at the size of the
// viewport, with its image before the tonemap; an older build that writes no
// OpenEXR leaves only the PNG.
@(private="file")
render_scene_capture :: proc(e:^Render_Editor,view:Render_View,folder:string,m:^Render_Measure) {
    m.flip.limit={view.flip.mean>0?view.flip.mean:RENDER_FLIP_MEAN,view.flip.p99>0?view.flip.p99:RENDER_FLIP_P99}
    path,_:=strings.replace_all(join(folder,fmt.tprintf("%s-scene.png",view.name)),"\\","/")
    if _,ok:=render_call(e,"capture",struct{path,of:string,frames:int,hdr:bool}{path,"Scene",1,true});ok {m.scene_image=path}
}

// FLIP of the scene alone of each view of head against that of the base,
// HDR-FLIP when both kept their image before the tonemap; the error map of a
// view past a limit goes to out.
render_flip :: proc(report:^Render_Report,out:string) {
    base,has_base:=render_run_named(report^,"base")
    if !has_base {return}
    head:^Render_Run
    for &r in report.runs {if r.name=="head" {head=&r}}
    if head==nil {return}
    js:jobs.Job_System
    pool:^jobs.Job_System
    if jobs.system_init(&js,{threads=jobs.THREADS_AUTO}) {pool=&js}
    defer if pool!=nil {jobs.system_destroy(pool)}
    for &m in head.measures {
        b,found:=render_measure_find(base.measures[:],m.view,m.size,m.scale)
        if m.failure!="" || !found || b.failure!="" {continue}
        path,_:=strings.replace_all(join(out,fmt.tprintf("%s-%s-flip.png",m.view,render_size_name(m.size,m.scale))),"\\","/")
        m.flip=render_flip_pair(b.scene_image,m.scene_image,m.flip.limit,path,pool)
        if !m.flip.compared && b.scene_image!="" && m.scene_image!="" {m.failure=m.flip.problem}
    }
}

// FLIP between two scene captures, the base the reference; past a limit its
// error map is written to map_path.
@(private="file")
render_flip_pair :: proc(base,head:string,limit:Render_Flip_Limit,map_path:string,js:^jobs.Job_System) -> (f:Render_Flip) {
    f.limit=limit
    if base=="" || head=="" {f.problem="the base has no capture of the scene alone: measure it again with --fresh-base";return}
    exr :: proc(png:string) -> string {return fmt.tprintf("%s.exr",strings.trim_suffix(png,".png"))}
    error_map:img.Image
    defer img.image_destroy(&error_map)
    result:img.Image_Flip
    error:img.Error
    if os.is_file(exr(base)) && os.is_file(exr(head)) {
        images:[2]img.Image_Wide
        defer for &image in images {img.image_wide_destroy(&image)}
        for path,i in ([2]string{exr(base),exr(head)}) {
            if images[i],error=img.image_wide_load(path);error!=.None {f.problem=fmt.aprintf("%s: %s",path,img.error_message(error));return}
        }
        result,error=img.image_flip_hdr(images[0],images[1],{},&error_map,js)
    } else {
        images:[2]img.Image
        defer for &image in images {img.image_destroy(&image)}
        for path,i in ([2]string{base,head}) {
            if images[i],error=img.image_load(path);error!=.None {f.problem=fmt.aprintf("%s: %s",path,img.error_message(error));return}
        }
        result,error=img.image_flip(images[0],images[1],{},&error_map,js)
    }
    if error!=.None {f.problem=fmt.aprintf("against the base: %s",img.error_message(error));return}
    f.compared,f.hdr,f.mean,f.p99=true,result.hdr,result.mean,result.p99
    if (f.mean>limit.mean || f.p99>limit.p99) && img.image_write(map_path,error_map)==.None {f.error_map=strings.clone(map_path)}
    return
}

// The verdicts of FLIP of m against the base: of its mean and of the error
// 1 % of its pixels pass, each against its limit (base); a view not compared
// says why and does not fail.
@(private="file")
render_flip_verdicts :: proc(report:^Render_Report,m:Render_Measure) {
    f:=m.flip
    if !f.compared {
        if f.problem!="" {append(&report.verdicts,Render_Verdict{view=m.view,size=m.size,scale=m.scale,metric="flip",note=f.problem})}
        return
    }
    kind:=f.hdr?"HDR":"LDR"
    for v in ([2]Render_Verdict{
        {view=m.view,size=m.size,scale=m.scale,metric="flip",base=f.limit.mean,head=f.mean,failed=f.mean>f.limit.mean,note=kind},
        {view=m.view,size=m.size,scale=m.scale,metric="flip_p99",base=f.limit.p99,head=f.p99,failed=f.p99>f.limit.p99,note=kind},
    }) {
        verdict:=v
        if verdict.failed && f.error_map!="" {verdict.note=fmt.aprintf("%s, error map %s",kind,f.error_map)}
        append(&report.verdicts,verdict)
        if verdict.failed {report.regressions+=1}
    }
}

@(private="file")
render_flip_text :: proc(v:Render_Verdict) -> string {
    if v.metric=="flip" && v.head==0 && v.base==0 {return fmt.tprintf("FLIP not compared: %s",v.note)}
    what:=v.metric=="flip"?"mean":"99th percentile"
    return fmt.tprintf("FLIP %s %.4f (limit %.4f, %s)",what,v.head,v.base,v.note)
}
