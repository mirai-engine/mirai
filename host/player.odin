package host

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:reflect"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:audio"
import "mirai:core"
import "mirai:platform"
import "mirai:project"
import render "mirai:render"
import "mirai:render/abi"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/jobs"
import "mirai:ui"
import stbi "vendor:stb/image"

// The player: opens a project, loads its start scene into the world and
// runs the game loop until it quits. It is the whole main of the game of a
// project, which the generator writes.

PLAYER_OK :: 0
PLAYER_FAILED :: 1  // the application could not be created
PLAYER_USAGE :: 2   // an argument it does not understand
PLAYER_SCENE :: 3   // the start scene failed or a loaded asset is invalid
PLAYER_CAPTURE :: 4 // the capture could not be written
PLAYER_VALIDATION :: 6 // --validation and the graphics API reported errors
PLAYER_GPU_LOST :: 7   // the GPU device stopped working (app_gpu_failure)
// 5 is left to a library that ends the player (app_exit) for a reason of its own.

PLAYER_ASSETS :: "assets"
// The record of a late GPU submission of the player (App_Desc.gpu_late_record),
// in its user folder: the next run prints what one left.
PLAYER_GPU_LATE_RECORD :: "gpu_late.txt"
PLAYER_LOAD_TOP :: 5 // slowest assets and loop functions of each load the player prints

@(private)
Player_Options :: struct {
    project:string,
    scene:string,
    capture:string,
    input:string,
    frames:int,
    players:int,        // local players; 0 lets the network role decide
    window:[4]i32,      // where the window goes, in screen coordinates; zero: centered
    surface:[3]f32,     // pixels and density of the image another process shows (player_surface.odin); zero: none
    arguments:[dynamic]string, // what it does not read itself, for the libraries
    headless,no_gpu,validation,attached,gamepad_stdin:bool,
    dedicated:bool, // a server nobody plays on; the flag also stays in arguments, for the plugin of the network
    show_window:bool, // a window also for a run that --frames, --input or --capture would have run without one
}

// Input held from a frame to another, both included.
@(private)
Player_Script_Line :: struct {
    first,last:int,
    keys:core.Keys,
    mouse:core.Mouse_Buttons,
    look:[2]f32, // mouse movement of every frame
    pointer:[2]f32, // where the pointer goes on the first frame, in window points
    points:bool,    // the line places the pointer
}

@(private)
Player_Script :: struct {lines:[dynamic]Player_Script_Line}

@(private)
PLAYER_MEMORY_TEXT :: "mirai: out of memory to start the game"

@(private)
PLAYER_USAGE_TEXT :: `Usage: [--project <folder>] [--scene <path>] [--headless] [--no-gpu] [--dedicated] [--frames <n>] [--capture <png>]
     [--validation] [--input <script>] [--players <n>] [--show-window] [--window <x>,<y>,<width>,<height>]
     [--surface <width>,<height>,<density>] [--attached] [--gamepad-stdin] [arguments of the project's plugins]
  --scene       start scene, relative to the project's assets folder, or the absolute path of a .scene file
  --headless    no window: draws offscreen with 1/60 s steps; what --frames, --input and --capture imply
  --no-gpu      no window or renderer: only simulates
  --dedicated   a server nobody plays on: no window, renderer, audio or local players, at the pace of its
                ticks and without the phases ui and render; the plugin of the network serves the game
  --frames      exits after n frames, reporting startup separately from frame times and memory; no window
  --capture     writes the last frame as a PNG on exit; no window
  --validation  enables graphics API validation; exits with code 6 if there are errors
  --input       input script: lines "<first frame> <last frame> <what>...", with keys (W, Space),
                buttons (mouse:Left), mouse movement per frame (look:dx,dy) and the position of the
                pointer in window points (pointer:x,y), which stays there until another line moves it.
                In a headless real-time session, each fixed tick plays one script frame.
  --players     local split-screen players, from 1 to 4; default one, none on headless servers
  --show-window  a window also with --frames, --input or --capture
  --window      window position and size, frame included, in screen coordinates; with --frames, --input
                or --capture also give --show-window
  --surface     no window: draws into shared textures shown by the process that opened it,
                which sends it input through stdin (used by the editor)
  --gamepad-stdin  take the gamepad of this window only from stdin (used by the editor)
  --attached    exits when its stdin closes: when the process that opened it is gone (used by the editor)`

@(private)
player_options :: proc(args:[]string) -> (options:Player_Options,ok:bool) {
    for i:=0;i<len(args);i+=1 {
        value :: proc(args:[]string,i:^int) -> (string,bool) {
            if i^+1>=len(args) {return "",false}
            i^+=1
            return args[i^],true
        }
        switch args[i] {
        case "--project":    options.project=value(args,&i) or_return
        case "--scene":      options.scene=value(args,&i) or_return
        case "--capture":    options.capture=value(args,&i) or_return
        case "--frames":
            text:=value(args,&i) or_return
            options.frames=strconv.parse_int(text,10) or_return
            if options.frames<=0 || options.frames>max(int)/(2*size_of(f64)) {return options,false}
        case "--headless":   options.headless=true
        case "--no-gpu":     options.no_gpu=true
        case "--show-window": options.show_window=true
        case "--dedicated":
            options.dedicated=true
            append(&options.arguments,args[i])
        case "--validation": options.validation=true
        case "--input":      options.input=value(args,&i) or_return
        case "--gamepad-stdin": options.gamepad_stdin=true
        case "--attached":    options.attached=true
        case "--players":
            text:=value(args,&i) or_return
            options.players=strconv.parse_int(text,10) or_return
            if options.players<1 || options.players>4 {return options,false}
        case "--window":
            text:=value(args,&i) or_return
            parts:=strings.split(text,",",context.temp_allocator)
            if len(parts)!=4 {return options,false}
            for part,k in parts {options.window[k]=i32(strconv.parse_int(strings.trim_space(part),10) or_return)}
            if options.window[2]<=0 || options.window[3]<=0 {return options,false}
        case "--surface":
            text:=value(args,&i) or_return
            parts:=strings.split(text,",",context.temp_allocator)
            if len(parts)!=3 {return options,false}
            for part,k in parts {options.surface[k]=strconv.parse_f32(strings.trim_space(part)) or_return}
            if options.surface[0]<1 || options.surface[1]<1 || options.surface[2]<=0 {return options,false}
        case:                append(&options.arguments,args[i])
        }
    }
    return options,true
}

// Says the options that do not go together, and otherwise what they imply: a
// run --frames, --input or --capture automate has no window unless asked for.
// "" or why it cannot run.
@(private)
player_options_settle :: proc(options:^Player_Options) -> string {
    if options.dedicated && (options.headless || options.capture!="" || options.validation || options.input!="" || options.players>0 || options.window.z>0 || options.surface[0]>0 || options.show_window) {
        return "--dedicated is a server nobody plays on, without a window, a renderer or local players: it does not go with --headless, --capture, --validation, --input, --players, --window, --show-window or --surface"
    }
    if options.gamepad_stdin && (!options.attached || options.dedicated) {return "--gamepad-stdin requires an attached player with a local seat"}
    automated:=options.frames>0 || options.input!="" || options.capture!=""
    switch {
    case options.show_window && (options.headless || options.no_gpu || options.surface[0]>0):
        return "--show-window opens a window, and --headless, --no-gpu and --surface run without one: leave one of them out"
    case automated && options.window.z>0 && !options.show_window:
        return "--window places a window, and --frames, --input and --capture run without one: add --show-window to see it, or leave --window out"
    case automated && !options.show_window && !options.dedicated:
        options.headless=true
    }
    // The input system defaults to one local seat except on a server. A
    // window or shared surface also needs a seat when hosting a match.
    if options.players==0 && !options.dedicated && !options.no_gpu &&
       (!options.headless || options.surface[0]>0) {options.players=1}
    return ""
}

// Reads a script, whose lines are of the context allocator. On failure, line is the number of the line
// it does not understand, or 0 without memory.
@(private)
player_script_parse :: proc(text:string,script:^Player_Script) -> (line:int,ok:bool) {
    clear(&script.lines)
    rest:=text
    for row in strings.split_lines_iterator(&rest) {
        line+=1
        fields:=strings.fields(row,context.temp_allocator)
        if len(fields)==0 || strings.has_prefix(fields[0],"#") {continue}
        if len(fields)<3 {return line,false}
        entry:Player_Script_Line
        entry.first=strconv.parse_int(fields[0],10) or_return
        entry.last=strconv.parse_int(fields[1],10) or_return
        if entry.first<0 || entry.last<entry.first {return line,false}
        for field in fields[2:] {
            switch {
            case strings.has_prefix(field,"mouse:"):
                button:=reflect.enum_from_name(core.Mouse_Button,field[6:]) or_return
                entry.mouse+={button}
            case strings.has_prefix(field,"look:"):
                x,_,y:=strings.partition(field[5:],",")
                entry.look.x=strconv.parse_f32(x) or_return
                entry.look.y=strconv.parse_f32(y) or_return
            case strings.has_prefix(field,"pointer:"):
                x,_,y:=strings.partition(field[8:],",")
                entry.pointer.x=strconv.parse_f32(x) or_return
                entry.pointer.y=strconv.parse_f32(y) or_return
                if math.is_nan(entry.pointer.x) || math.is_inf(entry.pointer.x) || math.is_nan(entry.pointer.y) || math.is_inf(entry.pointer.y) {return line,false}
                entry.points=true
            case:
                key:=reflect.enum_from_name(core.Key,field) or_return
                entry.keys+={key}
            }
        }
        if _,error:=append(&script.lines,entry);error!=nil {return 0,false}
    }
    return 0,true
}

// What the script holds in a frame, with the edges of what starts and of what ended in the frame before.
@(private)
player_script_input :: proc(script:^Player_Script,frame:int) -> (input:core.Input) {
    for &line in script.lines {
        if frame>=line.first && frame<=line.last {
            input.keys_down+=line.keys
            input.mouse_down+=line.mouse
            input.mouse_delta+=line.look
        }
        if frame==line.first {
            input.keys_pressed+=line.keys
            input.mouse_pressed+=line.mouse
        }
        if frame==line.last+1 {
            input.keys_released+=line.keys
            input.mouse_released+=line.mouse
        }
    }
    return
}

// Where the script has left the pointer by a frame: the line that started
// last places it, and it stays after the line ends so that a release lands
// where the press did.
@(private)
player_script_pointer :: proc(script:^Player_Script,frame:int) -> (pointer:[2]f32,points:bool) {
    latest:=-1
    for &line in script.lines {
        if line.points && line.first<=frame && line.first>=latest {pointer,points,latest=line.pointer,true,line.first}
    }
    return
}

// The first tick takes the frame's input. A paced headless client can then
// run more ticks before the next frame. Replace only what the script held.
@(private)
player_script_next :: proc(frame:^Frame_Script,input:^core.Input,n:int) {
    input.keys_down-=frame.input.keys_down
    input.mouse_down-=frame.input.mouse_down
    frame.input=player_script_input(frame.clocked,frame.at+n)
    core.input_join(input,frame.input)
    if pointer,placed:=player_script_pointer(frame.clocked,frame.at+n);placed {
        input.mouse_position=pointer
    }
}

// Adds what the script does in a frame to the input of the UI, which reads
// keys and buttons as a window gives them.
@(private)
player_script_ui :: proc(input:^ui.Input,scripted:core.Input,pointer:[2]f32,points:bool) {
    frame:=input_frame_of(scripted)
    given:=ui_input_from_platform(&frame)
    input.down+=given.down
    input.pressed+=given.pressed
    input.released+=given.released
    input.clicks=max(input.clicks,given.clicks)
    input.keys_down+=given.keys_down
    input.keys_pressed+=given.keys_pressed
    input.keys_repeated+=given.keys_repeated
    input.modifiers+=given.modifiers
    if points {input.pointer,input.pointer_absent=pointer,false}
}

// Why app_capture failed, which only says that it did.
@(private)
player_capture_problem :: proc(app:^App,path:string) -> string {
    context.allocator=context.temp_allocator
    if app.renderer==nil {return "nothing is drawn with --no-gpu or --dedicated"}
    if folder:=filepath.dir(path);!os.is_directory(folder) {return fmt.tprintf("the folder %s does not exist",folder)}
    existed:=os.exists(path)
    file,error:=os.open(path,{.Write,.Create})
    if error!=nil {return os.error_string(error)}
    os.close(file)
    if !existed {_=os.remove(path)}
    return "the renderer had no frame to read, or the PNG could not be encoded"
}

// What a run with --frames says at its exit: how long a frame took and the
// size it drew at, with the file of the player's options when one applied, so
// that a run those options changed shows at once.
// presents: the display intervals the device recorded, then as many of scratch.
@(private)
player_run_summary :: proc(app:^App,times:[]f64,first_ms:f64,requested:int,presents:[]f64=nil) -> string {
    size:[2]u32
    if app.renderer!=nil {size,_=render.renderer_window_views(app.renderer)}
    file:=project.settings_file(.Player,app.root,app.engine_root,context.temp_allocator,player=app.options)
    applied:=file!="" && os.exists(file)?fmt.tprintf(", player options %s",file):", no player options"
    spread:=base.profile_times(times)
    measured:="no frames after startup"
    if spread.worst>=0 {
        measured=fmt.tprintf("%d frames, mean frame time %.2f ms, p95 %.2f ms, p99 %.2f ms, worst %.2f ms at frame %d, %d over 60 Hz budget",
            len(times),spread.mean,spread.p95,spread.p99,spread.max,spread.worst+2,spread.over.frames)
        if spread.over.frames>0 {
            measured=fmt.tprintf("%s, longest block %.2f ms across %d frames from frame %d",measured,
                spread.over.block_ms,spread.over.block_frames,spread.over.block_first+2)
        }
    }
    memory:=base.process_memory()
    device:="none"
    if app.device!=nil {device=rhi.device_info(app.device).name}
    pipelines:=""
    if app.renderer!=nil {
        s:=rhi.device_stats(app.renderer.device)
        pipelines=fmt.tprintf("\n  pipelines: %d made (%d kept), %.0f ms in the driver, longest %.1f ms, store %v; %d frames late",
            s.pipelines_made,s.pipelines_kept,f64(s.pipeline_ns)/1e6,f64(s.pipeline_longest_ns)/1e6,s.pipeline_store,render.renderer_pipelines_late(app.renderer))
    }
    shown:=""
    if app.device!=nil && len(presents)>0 {
        recorded:=rhi.present_record(app.device,nil)
        target:=platform.pacing_budget_ns(platform.pacing(app.platform),true,platform.window_refresh_rate(app.platform))
        written:=presents[:recorded.written]
        shown=player_present_summary(written,presents[len(presents)/2:][:len(written)],recorded,rhi.present_stats(app.device),f64(target)/1e6)
    }
    return fmt.tprintf("mirai: player %v on %s, requested %d frames, first frame %.2f ms, %s, drawn at %vx%v%s, private %d bytes, resident %d bytes%s%s",
        ODIN_OPTIMIZATION_MODE,device,requested,first_ms,measured,size.x,size.y,applied,memory.private,memory.resident,pipelines,shown)
}

// The final display intervals a run with --frames also reports apart, once loading and approach are over.
PLAYER_SETTLED_INTERVALS :: 1800

// What a run with --frames says of when the display showed its images: the
// spread of the intervals between them (scratch as long as intervals), those
// over 1.5 target intervals and their longest burst, for the whole run and its
// settled tail. Intervals timed when the CPU gave images are only counted.
@(private)
player_present_summary :: proc(intervals,scratch:[]f64,recorded:rhi.Present_Recorded,stats:rhi.Present_Stats,target_ms:f64) -> string {
    if stats.presented==0 {return "\n  presented: nothing, no window"}
    if len(intervals)==0 {
        return fmt.tprintf("\n  presented: %d images, no display times: %d intervals timed when the CPU gave them%s",
            stats.presented,stats.intervals," through the pacing thread" if stats.paced else "")
    }
    long_ms:=1.5*target_ms if target_ms>0 else max(f64)
    part :: proc(intervals,scratch:[]f64,from:int,long_ms:f64) -> string {
        copy(scratch,intervals)
        s:=base.profile_times(scratch[:len(intervals)],long_ms)
        text:=fmt.tprintf("mean %.3f ms (%.2f fps), p95 %.2f ms, p99 %.2f ms, worst %.2f ms",
            s.mean,1000/s.mean if s.mean>0 else 0,s.p95,s.p99,s.max)
        if long_ms<max(f64) {
            text=fmt.tprintf("%s, %d long",text,s.over.frames)
            if s.over.frames>0 {text=fmt.tprintf("%s, longest burst %d (%.2f ms) from interval %d",text,s.over.block_frames,s.over.block_ms,from+s.over.block_first+1)}
        }
        return text
    }
    target:=fmt.tprintf("target %.2f ms, long over %.2f ms",target_ms,long_ms) if target_ms>0 else "no target interval"
    text:=fmt.tprintf("\n  presented (display times): %d intervals, %s, %s, %d dropped, %d past the record",
        len(intervals),target,part(intervals,scratch,0,long_ms),recorded.dropped,recorded.full)
    if tail:=len(intervals)-PLAYER_SETTLED_INTERVALS;tail>0 {
        text=fmt.tprintf("%s; final %d: %s",text,PLAYER_SETTLED_INTERVALS,part(intervals[tail:],scratch,tail,long_ms))
    }
    return text
}

// The icon of the window: a PNG, read as 8 bits per channel with alpha.
@(private)
player_icon_set :: proc(app:^App,file:string) -> bool {
    width,height,channels:c.int
    pixels:=stbi.load(strings.clone_to_cstring(file,context.temp_allocator),&width,&height,&channels,4)
    if pixels==nil {return false}
    defer stbi.image_free(pixels)
    return platform.window_set_icon(app.platform,pixels[:width*height*4],i32(width),i32(height))
}

// The features the renderer of a game leaves for a frame that needs them:
// the previews and debug views of the editor, glass and decals, but the glass and decals a
// shipped game's assets draw (project.RENDER_FEATURES_FILE), which it starts
// with. One that draws all the same is made then.
@(private)
player_render_later :: proc(root:string) -> render.Render_Features {
    later:=render.Render_Features{.Previews,.Debug,.Glass,.Decals}
    text,read_error:=os.read_entire_file(project.path(root,project.RENDER_FEATURES_FILE,allocator=context.temp_allocator),context.temp_allocator)
    if read_error==nil {later-={.Glass,.Decals}&abi.render_features_parse(string(text))}
    return later
}

// engine_root: the engine the player runs with, whose general settings lie
// under those of the project; empty in a shipped game, which carries them merged.
player_run :: proc(info:^core.World_Info,project_root,engine_root:string,args:[]string) -> int {
    platform.crash_handler_install()
    options,understood:=player_options(args)
    defer delete(options.arguments)
    if !understood {
        fmt.eprintln(PLAYER_USAGE_TEXT)
        return PLAYER_USAGE
    }
    if problem:=player_options_settle(&options);problem!="" {
        fmt.eprintfln("mirai: %s",problem)
        return PLAYER_USAGE
    }
    script,script_error:=new(Player_Script)
    if script_error!=nil {
        fmt.eprintln(PLAYER_MEMORY_TEXT)
        return PLAYER_FAILED
    }
    defer {delete(script.lines);free(script)}
    if options.input!="" {
        path:=project.path_absolute(options.input,context.temp_allocator)
        text,read_error:=os.read_entire_file(path,context.allocator)
        if read_error!=nil {
            fmt.eprintfln("mirai: could not read %s: %s",path,os.error_string(read_error))
            return PLAYER_USAGE
        }
        defer delete(text)
        if line,parsed:=player_script_parse(string(text),script);!parsed {
            if line==0 {
                fmt.eprintln(PLAYER_MEMORY_TEXT)
                return PLAYER_FAILED
            }
            fmt.eprintfln("mirai: %s, line %d: expected \"<first frame> <last frame> <keys, mouse:Button, look:dx,dy or pointer:x,y>...\"",path,line)
            return PLAYER_USAGE
        }
    }
    root:=options.project!=""?options.project:(project_root!=""?project_root:".")
    assets,no_assets:=filepath.join({root,PLAYER_ASSETS},context.allocator)
    if no_assets!=nil {
        fmt.eprintln(PLAYER_MEMORY_TEXT)
        return PLAYER_FAILED
    }
    defer delete(assets)

    window:=platform.Window_Desc{title=filepath.base(root),rect=options.window}
    surfaced:=options.surface[0]>0
    if surfaced {
        options.headless=true
        window.density=options.surface[2]
    }
    icon:=""
    if manifest,manifest_error:=project.manifest_read(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator));manifest_error.code==.None {
        window.version=strings.clone(base.text_get(manifest.version[:]),context.temp_allocator)
        window.identifier=strings.clone(base.text_get(manifest.identifier[:]),context.temp_allocator)
        if path:=base.text_get(manifest.icon[:]);path!="" {icon=project.path(root,path,allocator=context.temp_allocator)}
        if title:=base.text_get(manifest.window.title[:]);title!="" {window.title=strings.clone(title,context.temp_allocator)}
        else if name:=base.text_get(manifest.name[:]);name!="" {window.title=strings.clone(name,context.temp_allocator)}
        if manifest.window.width>0 && manifest.window.height>0 {window.size={manifest.window.width,manifest.window.height}}
        if options.window.z<=0 {
            window.fullscreen=manifest.window.mode==.Fullscreen
            window.maximized=manifest.window.mode==.Maximized
        }
    }
    if surfaced {window.size={max(i32(options.surface[0]/options.surface[2]+0.5),1),max(i32(options.surface[1]/options.surface[2]+0.5),1)}}
    gpu:=!options.no_gpu && !options.dedicated
    windowed:=!options.headless && gpu
    started:=time.tick_now()
    user:=project.user_folder(root,context.temp_allocator)
    animation_cache:=""
    if engine_root!="" {
        animation_cache=project.cache_path(root,project.ANIMATION_CACHE,allocator=context.temp_allocator)
    } else if user!="" {
        animation_cache=project.path(user,project.ANIMATION_CACHE,allocator=context.temp_allocator)
    }
    app,error,cause:=app_create({
        info=info,root=root,engine_root=engine_root,options=user,threads=jobs.THREADS_AUTO,
        // Only a game in a window of its own that no --frames, --input or --capture drives plays for a person.
        options_kept=windowed && options.frames==0 && options.input=="" && options.capture=="",
        gpu_late_record=project.path(user,PLAYER_GPU_LATE_RECORD,allocator=context.temp_allocator) if user!="" else "",
        window=windowed,shown=surfaced,gamepads=windowed && !options.gamepad_stdin,gpu=gpu,gpu_validation=options.validation,
        window_desc=window,vsync=windowed,game_window=options.window.z<=0, // a window an editor places (--window) keeps its place
        fixed_dt=windowed || options.dedicated?0:1.0/60,
        audio=windowed || surfaced?.Device:.None,
        assets_root=os.is_directory(assets)?assets:"",
        animation_cache=animation_cache,
        // A cooked game carries the pieces of its meshes: it decomposes none.
        collision_cache="" if os.exists(project.path(assets,asset.REGISTRY_INDEX,allocator=context.temp_allocator)) else project.content_cache_path(root,project.COLLISION_CACHE,allocator=context.temp_allocator),
        shaders_root=root,
        render_later=player_render_later(root),
        // A player of an engine checkout shares the pipelines of its editor; a shipped game keeps its own in user.
        pipeline_cache=project.path(project.machine_folder(engine_root,context.temp_allocator),project.PIPELINES_FILE,allocator=context.temp_allocator) if engine_root!="" else "",
    })
    if app==nil {
        fmt.eprintfln("mirai: could not start the application (%v): %s",error,cause)
        return PLAYER_FAILED
    }
    defer app_destroy(app)
    if late:=app_gpu_late_before(app);late!="" {fmt.eprintfln("mirai: the last run of this game stopped on the GPU and never saw it finish: %s",late)}
    if icon!="" && windowed && !player_icon_set(app,icon) {fmt.eprintfln("mirai: %s is not a PNG the window can show; the game runs without its icon",icon)}
    if app.world=app_world_create(app);app.world==nil {
        fmt.eprintln("mirai: could not create the world")
        return PLAYER_FAILED
    }
    load_startup(app,time.duration_nanoseconds(time.tick_since(started)))
    // Nobody watches a dedicated server: its frames last a tick, and the
    // generator keeps the game from depending on what ui and render do.
    phases:=ALL_PHASES
    if options.dedicated {
        phases-={.Ui,.Render}
        platform.set_pacing(app.platform,{limit=u32(1/app.tick_dt+0.5)})
    }
    if options.scene=="" {options.scene=project.start_scene(root,context.temp_allocator)}
    taken,taken_error:=make([]bool,len(options.arguments))
    if taken_error!=nil {
        fmt.eprintln(PLAYER_MEMORY_TEXT)
        return PLAYER_FAILED
    }
    defer delete(taken)
    scene,scene_error:=strings.clone(options.scene,app.allocator)
    if scene_error!=nil {fmt.eprintln(PLAYER_MEMORY_TEXT);return PLAYER_FAILED}
    defer delete(scene,app.allocator)
    app.launch={scene=scene,players=options.players,arguments=options.arguments[:],taken=taken}
    shared_surface:Player_Surface
    surface:^Player_Surface
    if surfaced {
        shared_surface.density=app.density
        surface=&shared_surface
        if !surface_textures(app,surface,app.drawable) {
            surface_textures_free(app,surface)
            fmt.eprintln("mirai: could not create the shared textures")
            return PLAYER_FAILED
        }
        if app.mixer!=nil {_=audio.bus_set_mute(app.mixer,audio.BUS_MASTER,true)}
    }
    defer if surface!=nil {surface_textures_free(app,surface)}
    attached:^Player_Attached
    if options.attached || surfaced {
        attached_error:runtime.Allocator_Error
        if attached,attached_error=new(Player_Attached);attached_error!=nil {
            fmt.eprintln(PLAYER_MEMORY_TEXT)
            return PLAYER_FAILED
        }
        if !attached_open(attached,surfaced || options.gamepad_stdin) {
            free(attached)
            fmt.eprintln("mirai: could not watch standard input")
            return PLAYER_FAILED
        }
    }

    code:=PLAYER_OK
    scripted,last_scripted:=0,-1
    times:[]f64
    if options.frames>1 {
        // Only scripted runs collect timings. Allocate before measuring the first frame.
        err:runtime.Allocator_Error
        times,err=make([]f64,options.frames-1)
        if err!=nil {fmt.eprintln(PLAYER_MEMORY_TEXT);return PLAYER_FAILED}
    }
    defer delete(times)
    // The display intervals of the run, then as much scratch for their summary.
    presents:[]f64
    if options.frames>1 && app.device!=nil {
        err:runtime.Allocator_Error
        presents,err=make([]f64,2*options.frames)
        if err!=nil {fmt.eprintln(PLAYER_MEMORY_TEXT);return PLAYER_FAILED}
        rhi.present_record(app.device,presents[:options.frames])
    }
    defer if presents!=nil {
        if app.device!=nil {rhi.present_record(app.device,nil)}
        delete(presents)
    }
    first_ms:f64
    timed_from:=time.tick_now()
    timed:=0
    opening:Player_Opening
    defer player_opening_end(app)
    for frame:=1;;frame+=1 {
        starting:=frame==1 || app.restart_player
        if app.restart_player {
            app.restart_player,app.script_hold=false,false
            app_world_free(app,app.world)
            app.world=app_world_create(app)
            if app.world==nil {fmt.eprintln(PLAYER_MEMORY_TEXT);return PLAYER_FAILED}
        }
        if starting && (windowed || surfaced) && info.loops[.Game][.Render]!=nil {
            player_opening_end(app)
            opening={wait={app=app,started=app.start_ns if frame==1 else platform.clock_ns(),ctx=app_ui_context_create(app)}}
            if opening.wait.ctx==nil {fmt.eprintln(PLAYER_MEMORY_TEXT);return PLAYER_FAILED}
            app.opening=&opening
        }
        played:=len(script.lines)>0 && !app.script_hold
        adds:=Frame_Script{at=scripted}
        ticks:=app.stats.ticks
        if played {
            if app.platform.headless && app.platform.fixed_dt==0 {adds.clocked=script}
            adds.input=player_script_input(script,scripted)
            adds.pointer,adds.points=player_script_pointer(script,scripted)
            if adds.points {adds.input.mouse_position=adds.pointer}
            // Without a tick the edges are still queued for the first one.
            if last_scripted==scripted {input_settle(&adds.input)}
            app_input_add(app,adds.input,devices=adds.points)
            last_scripted=scripted
        }
        if attached!=nil && !attached_frame(attached,app,surface) {break}
        if surface!=nil {surface_frame_begin(app,surface)}
        running:=app_frame(app,phases,played?&adds:nil,wait_geometry=starting && !windowed && !surfaced)
        if failure,text:=app_gpu_failure(app);failure!=.None {
            fmt.eprintfln("mirai: %s",text)
            code=PLAYER_GPU_LOST
            break
        }
        if problem:=assets_load_problem(app.assets);problem!="" {
            fmt.eprintfln("mirai: %s",problem)
            code=PLAYER_SCENE
            break
        }
        if !running {code=app.exit_code;break}
        if played {scripted+=adds.clocked!=nil ? int(app.stats.ticks-ticks):1}
        if surface!=nil {surface_frame_end(app,surface)}
        // Where the seconds of each load went, once it is resident.
        if text:=load_profile_text(app,PLAYER_LOAD_TOP,context.temp_allocator);text!="" {fmt.eprint(text)}
        if frame==1 {
            if untaken:=launch_untaken(&app.launch);untaken!="" {
                fmt.eprintfln("mirai: no plugin of the project reads the argument %s",untaken)
                fmt.eprintln(PLAYER_USAGE_TEXT)
                return PLAYER_USAGE
            }
        }
        if options.frames>0 {
            now:=time.tick_now()
            ms:=time.duration_milliseconds(time.tick_diff(timed_from,now))
            if frame==1 {first_ms=ms} else {times[timed]=ms;timed+=1}
            timed_from=now
        }
        if options.frames>0 && frame>=options.frames {break}
    }
    if code==PLAYER_OK && options.frames>0 {fmt.println(player_run_summary(app,times[:timed],first_ms,options.frames,presents))}
    if code==PLAYER_OK && options.capture!="" {
        path:=project.path_absolute(options.capture,context.temp_allocator)
        if !app_capture(app,path) {
            fmt.eprintfln("mirai: could not write %s: %s",path,player_capture_problem(app,path))
            code=PLAYER_CAPTURE
        }
    }
    if options.validation && app.device!=nil {
        if errors:=rhi.device_validation_errors(app.device);errors>0 {
            fmt.eprintfln("mirai: validation errors %d; last: %s",errors,rhi.device_validation_message(app.device))
            if code==PLAYER_OK {code=PLAYER_VALIDATION}
        }
    }
    app_quit_compiling(app,code)
    return code
}
