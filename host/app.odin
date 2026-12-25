package host

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "mirai:asset"
import audio "mirai:audio"
import "mirai:core"
import "mirai:platform"
import "mirai:project"
import render "mirai:render"
import "mirai:rhi"
import "mirai:ui"
import "mirai:std/base"
import "mirai:std/jobs"
import "mirai:store"

// The application: the platform, the job system, the GPU device and the
// renderer when asked for, the mixer, the assets and the worlds of the
// project it runs. Three ways to run:
//
//   window          a window, a device that presents to it and a renderer
//   gpu alone       a device and a renderer that draw off screen: captures and tests
//   neither         no GPU: simulation tests and dedicated servers

App_Error :: enum u8 {None,Out_Of_Memory,Platform_Failed,Jobs_Failed,World_Failed,Device_Failed,Renderer_Failed,Audio_Failed,Assets_Failed}

Audio_Output :: enum u8 {
    None,
    Device, // a mixer played by the default output of the system
    Memory, // a mixer nobody plays: whoever owns the app renders it with audio.mixer_render
}

App_Desc :: struct {
    info:^core.World_Info,       // of the project: generated
    allocator:runtime.Allocator, // context.allocator when unset
    threads:int,                 // job threads besides the caller. 0: none. jobs.THREADS_AUTO: one per remaining core
    fixed_dt:f32,                // >0: every frame lasts this long and is not paced (deterministic runs)
    max_ticks_per_frame:int,     // 0: 8

    window:bool,                 // opens a window; implies gpu
    shown:bool,                  // without a window, its frames still reach someone: a surface another process shows (the player's --surface)
    gpu:bool,                    // creates the device and the renderer
    window_desc:platform.Window_Desc,
    // Optional caller-owned slot. The first application creates the platform.
    // Subsequent applications borrow it until the caller calls platform.destroy.
    platform_slot:^^platform.Platform,
    gamepads:bool, // read controllers from this window
    game_window:bool,            // the window is the game's, as the player opens it: what the player chose of it applies (Display_Settings of the render library)
    video_driver:string,
    vsync:bool,
    gpu_validation:bool,
    gpu_message:rhi.Message_Proc,
    gpu_loader_lock:^sync.Mutex,
    render_settings:Maybe(render.Settings),
    render_later:render.Render_Features, // the features the renderer makes the pipelines of when a frame first needs them (render.Renderer_Desc.later); {}: it starts with all
    render_ui_only:bool,         // the renderer draws screen UI alone, as a window that holds no scene (render.Renderer_Desc.ui_only)
    // The file where the device records a GPU submission that is late
    // (rhi.Device_Desc.late_record); what a run before left in it is read and
    // removed at start (app_gpu_late_before). "": none.
    gpu_late_record:string,
    ui_font_sizes:[]i32,         // point sizes of every UI context of the application; those of the editor when empty

    audio:Audio_Output,
    audio_driver:string,

    root:string,                 // the project: its manifest and its settings
    engine_root:string,          // the engine whose general settings lie under those of the project; empty: only the project's, as in a shipped game
    options:string,              // folder of the options the player chose (settings of the machine and input bindings) over those of the project; "": none, as in the editor
    options_kept:bool,           // a person plays: what they change of the options is written to that folder; else it lasts until the game ends (project/settings.odin)
    assets_root:string,          // folder of cooked assets; its changes are reloaded
    assets_cache:string,         // file where the registry of assets_root keeps what it saw; "": none
    animation_cache:string,      // folder where the content keeps the .anim it compressed; "": none
    retarget_budget:int,         // bytes the content may hold of retargets it made (content_retarget.odin); 0: CONTENT_RETARGET_BUDGET
    collision_cache:string,      // folder where the convex pieces of meshes are kept (asset.mesh_collision_pieces); "": none
    shaders_root:string,         // folder whose shader generation is loaded; "": the one that holds assets_root
    pipeline_cache:string,       // file where Vulkan keeps compiled pipelines across runs, unless MIRAI_PIPELINES_PATH names one; "": user_folder/pipelines.bin
    // Called when the person cancels the pipelines the renderer starts with
    // (Cancel or Escape on the screen that shows them), after what is made is
    // written and before the application ends; not when the window closes.
    on_pipelines_cancel:proc(user:rawptr),
    on_pipelines_cancel_user:rawptr,
    asset_mounts:[]asset.Registry_Mount, // besides those of the plugins of the project root, which the application mounts
    assets_store:^store.Store,           // optional borrowed store backing assets_root virtually instead of disk
    assets_store_entries:[]asset.Registry_Store_Entry, // virtual root entries when assets_store != nil
}

// What the player was asked for at launch: libraries read it (the first
// scene, the local players). Each library takes from arguments the ones it
// reads (launch_flag, launch_value); one that none took after the first frame
// is an argument the player does not understand.
Launch :: struct {
    scene:string,
    players:int,        // --players: the local players of the run (input.Run_Players); 0: not asked
    arguments:[]string, // what the player does not read itself
    taken:[]bool,       // by argument: a library read it
}

// Whether the launch has flag, which is then taken, and where.
launch_flag :: proc(launch:^Launch,flag:string) -> (index:int,found:bool) {
    for argument,i in launch.arguments {
        if argument!=flag {continue}
        launch.taken[i]=true
        return i,true
    }
    return -1,false
}

// The argument after the one at index when it is not another flag, which is then taken.
launch_value :: proc(launch:^Launch,index:int) -> (value:string,found:bool) {
    next:=index+1
    if index<0 || next>=len(launch.arguments) || len(launch.arguments[next])>=2 && launch.arguments[next][:2]=="--" {return}
    launch.taken[next]=true
    return launch.arguments[next],true
}

// The first argument no library took; empty when all were.
launch_untaken :: proc(launch:^Launch) -> string {
    for argument,i in launch.arguments {
        if !launch.taken[i] {return argument}
    }
    return ""
}

// From now on frames last what the clock says, at the pace of the clock: what
// a library that talks to other processes needs (a session on a network) in a
// run that stepped a fixed dt without a window.
app_real_time :: proc(app:^App) {
    if app.platform==nil || app.platform.fixed_dt<=0 {return}
    app.platform.fixed_dt=0
    app.platform.pacing=platform.FRAME_PACING_DEFAULT
}

App_Stats :: struct {
    frames:u64,
    frames_drawn:u64,
    frames_skipped:u64,
    watch_slices:u64,
    ticks:u64,
    ticks_dropped:u64, // ticks a slow frame could not simulate
    // Time of the main thread in the parts of the last frame, in ms.
    platform_ms:f32,
    watch_ms:f32,
    game_ms:f32,     // the loop of the game
    editor_ms:f32,   // the loop of the editor
    render_ms:f32,   // render.renderer_frame, with its waits for the GPU
    frame_ms:f32,
    fps:f32,         // fresh images/s over the last half second, including generated images, excluding recomposition
    fps_frames:int,
    fps_seconds:f64,
    // What the allocator of the application gave in the last frame, from
    // app_frame_begin to app_frame_end, on every thread: a stable frame gives
    // nothing. The temporary allocator is not in it.
    allocations:u64,
    allocated_bytes:u64,
}

// Counts successful nonempty allocations and resizes on every thread.
// Bytes are requested sizes, including the full new size of a resize.
Allocation_Counter :: struct {
    inner:runtime.Allocator,
    count,bytes:u64,
    profile:^base.Profile, // published once the rings are bound to their threads
}

allocation_counter_proc :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    c:=(^Allocation_Counter)(data)
    inner:=c.inner
    memory,error:=inner.procedure(inner.data,mode,size,alignment,old_memory,old_size,loc)
    #partial switch mode {
    case .Alloc,.Alloc_Non_Zeroed,.Resize,.Resize_Non_Zeroed:
        if error==nil && size>0 {
            sync.atomic_add(&c.count,1)
            sync.atomic_add(&c.bytes,u64(size))
            when base.PROFILE_COMPILED {
                base.profile_allocation(sync.atomic_load(&c.profile),u64(size),context.user_index)
            }
        }
    }
    return memory,error
}

App :: struct {
    allocator:runtime.Allocator, // counted by counter: what the code of a frame takes, its context.allocator
    counter:Allocation_Counter,
    counted:[2]u64, // the count and bytes of counter when the frame began
    // What the window opened with, its title aside: what a choice of the
    // player left at zero goes back to. Before the field platform, which hides the package.
    window:platform.Window_Desc,
    game_window:bool, // App_Desc.game_window
    platform:^platform.Platform,
    borrowed_platform:bool,
    jobs:jobs.Job_System,
    info:^core.World_Info,
    shared:rawptr,   // the Shared of the project: one per application
    world:rawptr,    // the World the player runs
    worlds:[dynamic]World_Slot, // the Worlds it made, by the index of their core.World_Id
    reserved:map[rawptr]int,    // the address space of each struct of a place it made (world_alloc)
    scratch:rawptr,  // a World app_world_replace prepares the replacements in; made the first time
    scratch_mixed:bool, // it holds parts of several Worlds, which a replacement of what changed left: to copy over or to clear, never to run
    root,engine_root,options:string, // those of App_Desc
    options_kept:bool,               // App_Desc.options_kept
    animation_cache:string,          // App_Desc.animation_cache
    retarget_budget:int,             // App_Desc.retarget_budget
    collision_cache:string,          // App_Desc.collision_cache
    start_ns:u64,
    seconds:f64, // the frames so far, each as long as its dt: the fixed one in a manual run
    quit:bool,
    exit_code:int,    // of the player once a library quits it (app_exit)
    script_hold:bool, // the scripted input of the player waits: what it drives is not ready (a client before it joins)
    paced:bool, // a window at the pace of the clock: the graphics settings set its frame rate
    stats:App_Stats,
    texture_streaming:Texture_Streaming, // the reads of the levels of textures under way
    asset_releases:Assets_Releases, // what jobs read for the loads, freed in jobs
    step_ns:[]u64, // the time of each function of info.steps since whoever reads it last cleared it, settle included
    profiler:Profiler, // the frames someone asked to record (profile.odin)
    load_profile:Load_Profile, // what the last loads took (load_profile.odin)
    capacities:Capacities,     // what the lists of the renderer asked for in each scene (capacities.odin)

    tick_dt:f32,
    max_ticks:int,
    // The worlds whose game loop ran in this frame and its phases: over them the editor loop runs
    // only its own functions in those phases.
    played:[GAME_FRAMES_KEPT]Played_World,
    played_count:int,
    content_policy:Content_Policy, // where the content the simulation asks for loads: app_game_frame sets it for the frame it runs
    first_view:core.World_Id, // world waiting for this frame's draw before local play
    opening:^Player_Opening, // the player is drawing its launch scene behind the loading screen

    device:^rhi.Device,
    gpu_failure:[GPU_FAILURE_TEXT]u8, // what app_gpu_failure says once the device failed
    gpu_failure_length:int,
    gpu_late_before:[rhi.WATCHDOG_REPORT_BYTES]u8, // what the record of App_Desc.gpu_late_record held at start (app_gpu_late_before)
    gpu_late_before_length:int,
    renderer:^render.Renderer, // nil without gpu
    drawable:[2]i32,           // device pixels
    density:f32,               // device pixels per window point
    pixel_density:f32,
    camera:render.Camera,      // what the next frame is drawn from: the render library sets it
    output:rhi.Texture,        // where the frame also goes: the shared texture of a player another process shows
    building:int,              // pieces of the world of this frame that jobs still make, which its steps add (a terrain): a capture that waits goes on while there are any
    ui_only:bool,              // the next frame draws only the screen UI: something covers the scene
    camera_cut:bool,
    camera_carried:render.Mat4, // the camera was carried with what it sees since the last frame; zero: it was not
    inspection:render.View_Inspection, // what the view of the camera shows in the next frame instead of its lit image: the editor sets it
    detail:render.Frame_Detail, // the camera that chooses the detail of the views of the window in the next frame: the editor sets it
    // The part of the drawable the camera draws in, in pixels: what is not
    // always covered (the editor leaves out its bars). Zero: all of it.
    scene:[4]i32,
    scene_shift:[2]f32, // where the center of the view of the camera is, in halves of scene: what surrounds scene is part of the view, not drawn
    time:f32,                 // seconds of the world the next frame shows: the render library sets it
    views:[render.VIEW_CAPACITY]render.Frame_View,
    view_count:int,
    view_waits:[PLAYER_TILES]u8, // frames in a row the view of each local slot of a split screen had no camera (app_views_set)
    // The camera of each local player in the last frame the screen was split,
    // which stays for the UI of the next one (app_views_set).
    local_cameras:[PLAYER_TILES]render.Camera,
    local_camera_count:int,
    // Where each local player of the world on screen draws, in pixels, when
    // the screen is shared with others (the players of other processes an
    // editor shows); none: they split the drawable among them.
    player_tiles:[PLAYER_TILES][4]i32,
    player_tile_count:int,
    ui_font_sizes:[]i32,
    // The font every UI context of the application borrows, on demand: the
    // application rasterizes what they ask for (app_ui_font_sync).
    ui_font:ui.Font,
    ui_revision:u64,
    font:Font_Key,
    extras:Frame_Extras,
    ui_input:ui.Input,    // of the pointer and the keyboard this frame, for the UI of the game

    mixer:^audio.Mixer, // nil without audio

    assets:^Assets,       // nil without assets_root
    assets_watch:Assets_Watch,
    asset_marks:Assets_Marks,
    shaders:App_Shaders,
    content:^Content,
    records:App_Records, // the rows of the record types of the world, read once a function asks for them
    texts:App_Texts,     // every .strings of the assets, read once something asks for a text

    launch:Launch,
    restart_player:bool, // recreate the game world between player frames
    script_input:core.Input,
    script_frame_input:core.Input,
    has_script_input:bool,
    script_devices:bool, // script_input holds the pointer, the gamepads and the device: they replace those of the window
    game_input_blocked:bool, // only explicitly routed controllers and scripted input reach the game
    game_mouse_off:bool,     // the editor has the mouse (Play paused or released, Simulate, Watch): the game does not capture it
    game_input_excluded:core.Keys,
    cursor:App_Cursor, // what the pointer of the window shows (cursor.odin)
}

// A World the application made, at the index of its core.World_Id. A free
// slot keeps the generation of the last World it held, so the id of a freed
// World names no other.
World_Slot :: struct {
    data:rawptr, // nil while free
    generation:u32,
    replaced:bool, // a scene replaced it: world_prepare readies it before its next tick
}

// cause: what failed and why, in the temporary allocator; empty with no error.
app_create :: proc(desc:App_Desc) -> (app:^App,error:App_Error,cause:string) {
    allocator:=desc.allocator.procedure!=nil?desc.allocator:context.allocator
    allocation_error:runtime.Allocator_Error
    // Before the threads of the application take from the heap.
    base.process_heap_give_back()
    if app,allocation_error=new(App,allocator);allocation_error!=nil {return nil,.Out_Of_Memory,"out of memory"}
    app.counter.inner=allocator
    app.allocator={allocation_counter_proc,&app.counter}
    allocator=app.allocator
    app.info=desc.info
    if app.info!=nil {
        if app.step_ns,allocation_error=make([]u64,len(app.info.steps),allocator);allocation_error!=nil {
            app_destroy(app)
            return nil,.Out_Of_Memory,"out of memory"
        }
    }
    app.density=1
    app.pixel_density=1
    texts:[5]runtime.Allocator_Error
    app.root,texts[0]=strings.clone(desc.root,allocator)
    app.engine_root,texts[1]=strings.clone(desc.engine_root,allocator)
    app.options,texts[2]=strings.clone(desc.options,allocator)
    app.options_kept=desc.options_kept
    app.animation_cache,texts[3]=strings.clone(desc.animation_cache,allocator)
    app.collision_cache,texts[4]=strings.clone(desc.collision_cache,allocator)
    for text in texts {
        if text!=nil {
            app_destroy(app)
            return nil,.Out_Of_Memory,"out of memory"
        }
    }
    app.retarget_budget=desc.retarget_budget
    app.paced=desc.window && desc.fixed_dt<=0
    app.game_window=desc.window && desc.game_window
    app.window=desc.window_desc
    app.window.title,app.window.version,app.window.identifier="","",""
    app.tick_dt=1/f32(core.SIMULATION_SETTINGS_DEFAULT.tick_rate)
    app.max_ticks=desc.max_ticks_per_frame>0?desc.max_ticks_per_frame:8
    app.worlds=make([dynamic]World_Slot,allocator)
    if app.extras.instances,allocation_error=make([dynamic]render.Instance_Desc,0,FRAME_INSTANCE_RESERVE,allocator);allocation_error!=nil {
        app_destroy(app)
        return nil,.Out_Of_Memory,"out of memory"
    }
    app.borrowed_platform=desc.platform_slot!=nil
    if app.borrowed_platform && desc.platform_slot^!=nil {
        p:=desc.platform_slot^
        if p.headless==desc.window {
            app_destroy(app)
            return nil,.Platform_Failed,"window mode differs from the existing platform"
        }
        app.platform=p
        platform.window_set_title(p,desc.window_desc.title)
    } else {
        // The platform of several applications must outlive this allocation counter.
        platform_desc:=platform.Platform_Desc{
            headless=!desc.window,window=desc.window_desc,video_driver=desc.video_driver,
            gamepads=desc.gamepads,fixed_dt=desc.fixed_dt,
            allocator=app.counter.inner if app.borrowed_platform else allocator,
        }
        if desc.fixed_dt>0 {platform_desc.pacing=platform.Frame_Pacing{}}
        else if desc.vsync {platform_desc.pacing=platform.Frame_Pacing{limit=platform.FRAME_PACING_DEFAULT.limit,vsync=true}}
        platform_error:platform.Error
        if app.platform,platform_error=platform.create(platform_desc);platform_error!=.None {
            app_destroy(app)
            return nil,.Platform_Failed,fmt.tprintf("the platform did not start: %v",platform_error)
        }
        if app.borrowed_platform {desc.platform_slot^=app.platform}
    }
    {
        // Workers inherit the caller's context for their jobs.
        context.allocator=app.allocator
        if !jobs.system_init(&app.jobs,{threads=desc.threads,allocator=allocator}) {
            app_destroy(app)
            return nil,.Jobs_Failed,"the job threads did not start"
        }
    }
    if len(desc.ui_font_sizes)>0 {
        if app.ui_font_sizes,allocation_error=make([]i32,len(desc.ui_font_sizes),allocator);allocation_error!=nil {
            app_destroy(app)
            return nil,.Out_Of_Memory,"out of memory"
        }
        copy(app.ui_font_sizes,desc.ui_font_sizes)
    }
    app.start_ns=platform.clock_ns()
    if desc.window || desc.gpu {
        if error,cause=app_gpu_create(app,desc);error!=.None {
            app_destroy(app)
            return nil,error,cause
        }
    } else {
        app_resize(app,platform.input_frame(app.platform).window)
    }
    if desc.audio!=.None {
        audio_error:audio.Error
        if app.mixer,audio_error=audio.mixer_create({allocator=allocator,decoder_thread=desc.audio==.Device});audio_error!=.None {
            app_destroy(app)
            return nil,.Audio_Failed,fmt.tprintf("the mixer was not created: %v",audio_error)
        }
        if desc.audio==.Device {
            if opened:=platform.audio_device_open(app.platform,app.mixer,{driver=desc.audio_driver});opened!=.None {
                app_destroy(app)
                return nil,.Audio_Failed,fmt.tprintf("the audio device did not open: %v",opened)
            }
        }
    }
    if desc.assets_root!="" || desc.assets_store!=nil {
        if error,cause=app_assets_create(app,desc);error!=.None {
            app_destroy(app)
            return nil,error,cause
        }
    }
    if app.info!=nil {
        if app.shared=world_alloc(app,.Shared);app.shared==nil {
            app_destroy(app)
            return nil,.World_Failed,"out of memory for the shared world"
        }
    }
    return app,.None,""
}

app_destroy :: proc(app:^App) {
    if app==nil {return}
    if app.world!=nil {app_world_free(app,app.world)}
    app_world_scratch_free(app)
    if app.shared!=nil {world_free(app,app.shared,.Shared)}
    delete(app.worlds)
    delete(app.reserved)
    delete(app.step_ns,app.allocator)
    delete(app.ui_font_sizes,app.allocator)
    ui.font_destroy(&app.ui_font)
    if app.mixer!=nil {
        if app.platform!=nil {platform.audio_device_close(app.platform)}
        audio.mixer_destroy(app.mixer)
    }
    app_content_destroy(app)
    app_records_destroy(app)
    app_texts_destroy(app)
    assets_marks_free(&app.asset_marks)
    app_assets_destroy(app)
    app_gpu_destroy(app)
    if jobs.worker_count(&app.jobs)>0 {jobs.system_destroy(&app.jobs)}
    load_profile_destroy(app)
    profile_release(app)
    if app.platform!=nil {
        if app.borrowed_platform {
            app.platform.frame_context=context
            app.platform.frame_context.allocator=app.platform.allocator
            platform.window_set_relative_mouse(app.platform,false)
            platform.window_set_regions(app.platform,nil)
        } else {platform.destroy(app.platform)}
    }
    delete(app.root,app.allocator);delete(app.engine_root,app.allocator);delete(app.options,app.allocator)
    delete(app.animation_cache,app.allocator)
    delete(app.collision_cache,app.allocator)
    extras_free(&app.extras)
    free(app,app.counter.inner)
}

// A World of the project, initialized, with its id: the player's, the
// editor's and the one of its Play. nil without memory.
app_world_create :: proc(app:^App) -> rawptr {
    at:=world_slot_free(app)
    if at<0 {return nil}
    data:=world_alloc(app,.World)
    if data==nil {return nil}
    if !world_register(app,at,data) {
        world_unregister(app,data)
        world_free(app,data,.World)
        return nil
    }
    tick_rate_follow(app,data)
    return data
}

// The fixed step the Worlds made from now on advance by: the tick rate of the
// Simulation_Settings of the new World, which Project Settings changes.
@(private)
tick_rate_follow :: proc(app:^App,data:rawptr) {
    if settings:=core.world_storage_of(core.world_ref(data,app.info),core.Simulation_Settings);settings!=nil && settings.tick_rate>0 {
        app.tick_dt=1/f32(settings.tick_rate)
    }
}

// Frees a World: first its release phase, where the storages of the
// application let go of what they hold for it.
app_world_free :: proc(app:^App,data:rawptr) {
    if data==nil {return}
    run_phase(app,.Game,.Release,{.Release},data,nil)
    if app.profiler.memory_world==data {app.profiler.memory_world=nil}
    world_unregister(app,data)
    world_free(app,data,.World)
}

// The id of a World the application made; zero for another.
app_world_id :: proc(app:^App,data:rawptr) -> core.World_Id {
    at:=world_slot_of(app,data)
    if at<0 {return {}}
    return {u32(at),app.worlds[at].generation}
}

// The World of an id; nil once that World was freed.
app_world_of :: proc(app:^App,id:core.World_Id) -> rawptr {
    if id.generation==0 || int(id.index)>=len(app.worlds) {return nil}
    slot:=&app.worlds[id.index]
    return slot.generation==id.generation?slot.data:nil
}

// The Worlds the application holds.
app_world_count :: proc(app:^App) -> (count:int) {
    for slot in app.worlds {if slot.data!=nil {count+=1}}
    return
}

// The storage T of a World as its functions receive it: in the World, or its
// own value of a by_world storage of the Shared. nil without one, or without
// the layout of the Worlds (no game loaded).
app_world_storage :: proc(app:^App,data:rawptr,$T:typeid) -> ^T {
    if app.info==nil {return nil}
    if value:=core.world_storage_of(app_world_ref(app,data),T);value!=nil {return value}
    if app.shared==nil {return nil}
    for s in app.info.storages {
        if s.type==T && s.place==.Shared && s.by_world {return core.by_world_get(cast(^core.By_World(T))(uintptr(app.shared)+s.offset),app_world_id(app,data))}
    }
    return nil
}

@(private)
world_slot_of :: proc(app:^App,data:rawptr) -> int {
    if data==nil {return -1}
    for slot,at in app.worlds {if slot.data==data {return at}}
    return -1
}

// Where the next World goes: a free slot, or room for one more. -1 without memory.
@(private)
world_slot_free :: proc(app:^App) -> int {
    for slot,at in app.worlds {if slot.data==nil {return at}}
    if reserve(&app.worlds,len(app.worlds)+1)!=nil {return -1}
    return len(app.worlds)
}

// Gives the World the slot world_slot_free found, a new generation of it, its
// id and the values of the by_world storages. False without memory for them.
@(private)
world_register :: proc(app:^App,at:int,data:rawptr) -> bool {
    if at==len(app.worlds) {append(&app.worlds,World_Slot{})}
    slot:=&app.worlds[at]
    slot.generation+=1
    if slot.generation==0 {slot.generation=1}
    slot.data,slot.replaced=data,false
    if id:=core.world_storage_of(app_world_ref(app,data),core.World_Id);id!=nil {id^={u32(at),slot.generation}}
    return core.world_attach(app.info,data,app.shared,app.allocator)
}

// Takes the World out of its slot with the values of its by_world storages.
@(private)
world_unregister :: proc(app:^App,data:rawptr) {
    if app.allocator.procedure!=nil {context.allocator=app.allocator}
    core.world_detach(app.info,data,app.shared)
    if at:=world_slot_of(app,data);at>=0 {app.worlds[at].data=nil}
}

// Makes the World dst a copy of src, all of it or nothing: src is copied into
// a World of the application, which then trades its contents with dst
// without allocating. False when memory ran out: dst stays as it was. What
// the World does not copy (transient) stays in dst. The traded contents wait
// in that World for the next replacement, which copies over them without
// allocating when they fit. marks: when src is a copy core.world_copy_changed
// keeps of dst, its marks: only what dst changed since that copy is copied
// and traded, and the readers of the rest see no change (core.world_restore).
app_world_replace :: proc(app:^App,dst,src:rawptr,marks:[]core.Copy_Mark=nil) -> bool {
    if dst==src {return true}
    if dst==nil || src==nil {return false}
    if app.scratch==nil {
        if app.scratch=app_world_create(app);app.scratch==nil {return false}
    }
    context.allocator=app.allocator
    ok,mixed:=core.world_restore(app.info,dst,src,app.scratch,marks)
    app.scratch_mixed=mixed
    return ok
}

// Only a structural or allocating change needs staging. The same scratch
// world serves document replacements and corrections.
app_prediction_restore :: proc(app:^App,world:rawptr,h:^core.Prediction_History,index:int,parked:[]core.Copy_Mark=nil) -> bool {
    if app==nil || world==nil || h==nil || h.info!=app.info {return false}
    if app.scratch==nil {
        if app.scratch=app_world_create(app);app.scratch==nil {return false}
    }
    app.scratch_mixed=true
    return core.prediction_restore(h,index,app_world_ref(app,world),app.scratch,parked)
}

// Frees the World app_world_replace keeps: what a replacement that happens
// seldom, as opening a scene, need not hold until the next one.
app_world_scratch_free :: proc(app:^App) {
    if app.scratch==nil {return}
    // Parts of several Worlds are no World to run a release phase on: it runs on it cleared.
    if app.scratch_mixed && !core.world_clear(app.info,app.scratch) {
        world_unregister(app,app.scratch)
        world_free(app,app.scratch,.World)
    } else {app_world_free(app,app.scratch)}
    app.scratch,app.scratch_mixed=nil,false
}

// An Editor_World of the project, initialized.
app_editor_create :: proc(app:^App) -> rawptr {return world_alloc(app,.Editor)}
app_editor_free :: proc(app:^App,data:rawptr) {world_free(app,data,.Editor)}

// The address space of a struct of a place: what a library whose worlds lay
// out larger grows it into, where it is (app_worlds_migrate). Only what it
// holds takes memory.
WORLD_RESERVE :: 256<<20
GAME_FRAMES_KEPT :: 8 // the user's run and those of the agents that step in one frame
Played_World :: struct {world:rawptr,phases:core.Phases}

@(private)
world_alloc :: proc(app:^App,place:core.Place) -> rawptr {
    info:=app.info
    size:=max(info.sizes[place],1)
    if info.aligns[place]>PAGE {return nil}
    reserved:=max(WORLD_RESERVE,page_round(size)*4)
    block,error:=virtual.reserve(uint(reserved))
    if error!=nil {return nil}
    data:=raw_data(block)
    if virtual.commit(data,uint(page_round(size)))!=nil {
        virtual.release(data,uint(reserved))
        return nil
    }
    app.reserved.allocator=app.allocator
    app.reserved[data]=reserved
    if !core.world_init(info,place,data,app.allocator) {
        world_free(app,data,place)
        return nil
    }
    if place==.World {app_settings_load(app,data)}
    return data
}

@(private)
world_free :: proc(app:^App,data:rawptr,place:core.Place) {
    context.allocator=app.allocator
    core.world_destroy(app.info,place,data)
    _,reserved:=delete_key(&app.reserved,data)
    virtual.release(data,uint(reserved))
    if len(app.reserved)==0 {
        delete(app.reserved)
        app.reserved=nil
    }
}

@(private) PAGE :: 4096

@(private)
page_round :: proc "contextless" (size:int) -> int {return (size+PAGE-1)&~(PAGE-1)}

// Moves the Worlds, Shared and Editor_World to the new layout at their
// existing addresses. The caller settles every World first. A failed
// preparation leaves their contents and layout unchanged.
app_worlds_migrate :: proc(
    app:^App,m:^core.World_Migration,editor:rawptr,memory_error:^mem.Allocator_Error=nil,
) -> (ok:bool) {
    context.allocator=app.allocator
    if memory_error!=nil {memory_error^=.None}
    to:=m.to
    for place in m.places {
        if to.aligns[place]>PAGE {return false}
    }
    fits :: proc(app:^App,data:rawptr,size:int) -> bool {
        return data==nil || page_round(size)<=(app.reserved[data] or_else 0)
    }
    if .World in m.places {
        for slot in app.worlds {if !fits(app,slot.data,to.sizes[.World]) {return false}}
    }
    if .Shared in m.places && !fits(app,app.shared,to.sizes[.Shared]) {return false}
    if .Editor in m.places && !fits(app,editor,to.sizes[.Editor]) {return false}

    defer if !ok {
        if memory_error!=nil {memory_error^=.Out_Of_Memory}
        else {log.warn("out of memory preparing world migration; the loaded worlds were kept")}
    }
    prepared,error:=make([]Place_Replacement,len(app.worlds)+2,app.allocator)
    if error!=nil {return false}
    defer delete(prepared,app.allocator)
    next:=0
    if .Shared in m.places && app.shared!=nil {
        prepared[next]={place=.Shared,data=app.shared}
        next+=1
    }
    if .Editor in m.places && editor!=nil {
        prepared[next]={place=.Editor,data=editor}
        next+=1
    }
    if .World in m.places {
        for slot in app.worlds {
            if slot.data==nil {continue}
            prepared[next]={place=.World,data=slot.data}
            next+=1
        }
    }
    prepared=prepared[:next]
    defer for &p in prepared {
        if p.fresh==nil {continue}
        core.world_destroy(to,p.place,p.fresh)
        mem.free(p.fresh,app.allocator)
    }
    for &p in prepared {
        size:=max(to.sizes[p.place],1)
        p.fresh,error=mem.alloc(size,max(to.aligns[p.place],1),app.allocator)
        if error!=nil || !core.world_init(to,p.place,p.fresh,app.allocator) {return false}
        if page_round(size)>page_round(max(m.from.sizes[p.place],1)) {
            if virtual.commit(p.data,uint(page_round(size)))!=nil {return false}
        }
    }
    if .Shared in m.places && app.shared!=nil {
        for slot in app.worlds {
            if slot.data==nil {continue}
            id:=core.world_storage_of(app_world_ref(app,slot.data),core.World_Id)
            if id!=nil && !core.by_world_new(m,prepared[0].fresh,id^,app.allocator) {return false}
        }
    }
    app.info=to
    if app.assets!=nil {app.assets.types.defaults=&to.schema.schema if to.schema!=nil else nil}
    for &p in prepared {
        place_replace(app,m,p.place,p.data,p.fresh)
        mem.free(p.fresh,app.allocator)
        p.fresh=nil
    }
    return true
}

@(private="file")
Place_Replacement :: struct {place:core.Place,data,fresh:rawptr}

@(private="file")
place_replace :: proc(app:^App,m:^core.World_Migration,place:core.Place,data,fresh:rawptr) {
    if place==.World {app_settings_load(app,fresh)}
    core.place_migrate(m,place,data,fresh,app.allocator)
    core.world_destroy(m.from,place,data)
    size,old:=max(m.to.sizes[place],1),max(m.from.sizes[place],1)
    mem.copy(data,fresh,size)
    if old>size {mem.zero(rawptr(uintptr(data)+uintptr(size)),old-size)}
}

app_world_ref :: proc(app:^App,data:rawptr) -> core.World_Ref {return core.world_ref(data,app.info)}

// Seconds of real time since the application was created.
app_seconds :: proc(app:^App) -> f64 {return f64(platform.clock_ns()-app.start_ns)/1e9}
