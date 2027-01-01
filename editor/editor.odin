package editor

import "core:fmt"
import "core:log"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:cook/build"
import "mirai:cook/author"
import "mirai:cook/textures"
import "mirai:core"
import "mirai:editor/history"
import eaudio "mirai:engine/audio"
import input "mirai:engine/input"
import erender "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/jobs"
import "mirai:std/subprocess"
import "mirai:store"
import "mirai:ui"

// The editor of a project: the application with its window, the World that
// is edited, the World of a Play and the Editor_World of the editor and of
// the editor packages of its plugins. Everything it does in a frame are
// steps of the editor loop over the World shown (editor_begin, editor_tools,
// editor_panels, editor_end); what replaces a World (Play, Stop, opening a
// scene, the restart after a build) is asked for in Session.requests and
// done by run between frames.

EDITOR_BACKGROUND_FPS :: 10 // frames per second at most of a window without focus out of Play

EDITOR_OK :: 0
EDITOR_FAILED :: 1  // the application could not be created
EDITOR_USAGE :: 2
EDITOR_SCENE :: 3   // the scene asked for could not be opened
EDITOR_CAPTURE :: 4 // the capture could not be written
EDITOR_API :: 5     // headless and manual, without the API it is driven by
EDITOR_GPU_LOST :: 7 // the GPU stopped working again right after the editor started again for it
EDITOR_SHADERS :: 8  // headless, it started with shaders that failed to generate or lack a stage a pass asks for: what it measured would not be the project

ASSETS_FOLDER :: "assets"
TOAST_SECONDS :: f32(2.5)
TOAST_BYTES :: 160
HEADLESS_DT :: f32(1.0/60)

// Watch shows the run of an agent without editing it; the game of the user,
// if any, goes on unseen.
Mode :: enum u8 {Edit,Play,Paused,Simulate,Simulation_Paused,Watch}

Request :: enum u8 {
    Play,    // copy the edited World and run its game loop
    Stop,    // discard the World of the Play
    Resume_Here, // from the frame the history went back to, dropping what came after it
    New,     // an empty scene, without asking
    Open,    // Session.open_path, without asking
    Restart, // the executable Build_State.output with the scene as it is
    Quit,    // ends without asking
    Document_Switch,
    Document_Close,
    Asset_Switch,  // Session.asset_request comes to the front; -1: the scene
    Asset_Close,   // Session.asset_request closes
    Quit_Check,
}
Requests :: bit_set[Request;u64]

EDITOR_RUNS :: 1+AI_WORKER_CAPACITY*PLAYER_PROCESSES

// A World that a game runs on. The run of the user is the
// one the editor shows while it plays; the run of an AI task is not shown and
// advances one tick for each step it asks for, with only the input it gives.
Run :: struct {
    world:rawptr,               // nil: the place is free
    load_id:u64,                // Play measurement owned by this run
    id:u64,                     // what play.history and play.seek take as run; from 1, never reused in a session
    player:int,                 // 0: the run of its owner; more: another player of its game on the network, a client of the first (an agent's)
    owner:int,                  // the AI task that keeps it alive; 0: the user
    step:bool,                  // one tick was asked for it
    input:core.Input,           // that the tick it was asked for sees
    has_input:bool,
    held_keys:core.Keys,        // by the last step, for the edges of the next
    held_buttons:core.Mouse_Buttons,
    held_pads:[core.GAMEPAD_CAPACITY]platform.Gamepad_Buttons,
    pointer:[2]f32,             // where the last step left the pointer, in points of the window
    pointer_set:bool,           // a step placed it: the UI of the game has a pointer, and steps give it what they hold
    ui:ui.Input,                // what the steps give the UI of the game; the size and the scale are those of the window
    frame_dt:f64,               // >0: the step asked for is a frame that lasts this long, as a recording advances it
    history:^Run_History,       // its past, once it kept a copy
    rollback:^host.Rollback_Check, // present only while a scenario checks fixed ticks
    history_off:bool,           // it keeps none: its ring could not be made
    document:u64,               // edits_scene_state of the document it copied
    quit_asked:bool,            // the game asked to quit since what holds it last looked
    quit_held:bool,             // a plugin drives it: asking to quit does not end it
}

@(private)
USAGE_TEXT :: `Usage: [--project <folder>] [--scene <path>] [--headless] [--hidden] [--no-gpu] [--frames <n>] [--capture <png>] [--validation]
     [--width <points>] [--height <points>] [--density <x>] [--engine <folder>] [--api-port <port>] [--no-api]
     [--share [port]] [--join <invitation>] [--name <name>] [--preferences] [--store <folder>] [--native-resolution | --render-scale <percent>]
  --api-port    port of the agent API (JSON-RPC and MCP); 7940 if missing, or a free one when it is taken; 0: a free one, never 7940
  --no-api      without the agent API
  --share       shares the scene with other editors; port 7950 if missing. Prints the invitation code
  --join        joins the session of another editor with its invitation code
  --name        name in the shared session
  --project     project folder; the current one if missing
  --scene       scene to open: a file or a path relative to the assets folder
  --headless    without a window: draws off screen with steps of 1/60 s; without the editor preferences
  --preferences with --headless: reads the editor preferences, like one with a window; only a window a person drives writes them
  --no-gpu      with --headless: run the game and its UI without the editor loop or renderer
  --density     with --headless: pixels per UI point (1.25, 1.5...), like on a scaled screen; 1 if missing
  --native-resolution with --headless: the views draw the scene at the lines they span, whatever the
                settings say; no settings file changes
  --render-scale with --headless: the views draw the scene at this percent (25 to 100) of the lines they
                span, whatever the settings say; 100 is --native-resolution; no settings file changes
  --frames      ends after n frames
  --capture     writes the last frame as a PNG at the end
  --validation  turns on the validation of the graphics API
  --engine      engine root for Build; if missing, MIRAI_ROOT or the engine above the executable or the working folder
  --store       the store whose caches imports keep their built textures and meshes in; the machine's if missing`

// The arguments the editor was started with.
Options :: struct {
    project,scene,engine,capture:string,
    store:string,    // the store of the library; "": the machine's
    documents:string, // the tabs a restart left (documents_restore)
    gpu_lost:string, // what stopped the GPU of the editor whose restart this is
    built:bool,      // a Build of the editor whose restart this is succeeded: its library is the one loaded
    reopen:Live_Reopen,
    view:string,     // the camera: "x,y,z,yaw,pitch,distance"
    select:string,   // Ids of the entities selected, in hexadecimal, separated by commas
    frames,width,height:int,
    density:f32,     // headless: pixels per point; 0: 1
    headless,no_gpu,validation,hidden:bool,
    preferences:bool, // a headless editor keeps the preferences of the editor too
    render_scale:int, // headless: the percent of the lines the views span they draw at, whatever the settings (settings_apply_scale); 100: Native; 0: as the settings say
    api_port:int,    // of the agent API; 0: the default one
    api_port_any:bool, // --api-port 0: a free one the system picks, never the default, which stays the user's editor's
    no_api:bool,
    check_api:bool,  // registers project and plugin API methods without opening scenes or assets, then exits
    name:string,     // in a shared session
    share:int,       // >0: hosts a live session of the project's repository on this UDP port; <0: the default one
    join:string,     // joins the live session of the project's repository its host hosts: a name, name@device or hex digits of its key; "-" the only one
    launcher:bool,   // only the projects of the machine, to open one (projects.odin)
    play_only:bool,  // Mirai Play: Explore, Friends, Account and Settings only, never the editor
    from_launcher:bool, // a launcher opened it: a Cancel of the shaders it starts with goes back to one
    gpu_turn:uintptr, // the handle of the turn of the GPU the tool gave it (gpu_turn.odin)
}

@(private) Store_Box :: ^store.Store

// The editor while it runs. The other storages of the editor are reachable
// from here for code that works on the whole editor: the API, the restart.
@(storage,shared)
Session :: struct {
    app:^host.App,
    info:^core.World_Info,
    live,live_next:^Live_Open,
    live_return:bool,
    libraries:[dynamic]Reloaded_Project, // loaded by Builds after the first: they stay until the editor ends
    library_generation:int,
    cards:[CARD_CAPACITY]Card,                   // of cards(): those of the editor and of the plugins of the library in use
    card_tables:[CARD_CAPACITY]^core.Table_Info, // of the component each one is the icon of
    card_count:int,
    cards_editor:int,                            // the first card of a plugin
    cards_library:int,                           // library_generation+1 of the cards held
    recipes:[]author.Recipe,
    recipes_library:int,                         // library_generation+1 of the recipes held
    providers:Providers,                         // of the plugins of the library in use
    edit_world:rawptr,   // the World being edited
    runs:[EDITOR_RUNS]Run,
    run_serial:u64,      // the id of the newest run
    save_asks:u64,       // the tag of the last save request the API asked a game (api_save_ask)
    replay:Run,          // the last Play of the user after it stopped, with its history (play_review)
    paused_view:core.View, // what the camera of the game saw at the tick a Play the user paused is at (view_write)
    watch:Watch,
    edit_orbit:Orbit,
    edit_selection:history.Selection, // that of the document while the editor shows a game
    flush:Files_Flush,
    events:platform.Crash_Events, // what the crash report names before a fault (events.odin)
    events_turns:u64,             // the turns of the history whose steps were noted
    editor_world:rawptr,
    mode:Mode,
    scene_only_capture:bool,
    edit_relative_mouse:bool,
    play_input_released,play_capture_click:bool,
    play_stepped:bool, // paused by play.step or play.record: the viewport keeps the view of the game
    play_camera_held:bool, // camera.set while the game is viewed: the camera of the editor shows the game until Play stops or camera.set gives the view back (game)
    camera_run:Camera_Preview_Run,
    edit_layout:Layout,
    edit_chat_open,play_chat_open,play_chat_input_released:bool,
    play_chat_over_profiler:bool, // the chat of a pause opened over the Profiler, which comes back when it closes
    requests:Requests,
    project_root:string, // absolute, with forward slashes
    engine_root:string,  // empty when unknown: Build cannot run
    program:string,      // the executable it started from, as named then, with forward slashes: a build that moves the running binaries aside (build.engine_unlock) leaves the new ones there
    engine_stamp:string, // of the binaries of the engine it runs (build.engine_stamp_of): a build of the engine afterwards changes the one beside them
    library_stamp:string, // of the library of the project it loaded last (build.target_stamp_of)
    plugins_stamp:u64,    // of the list of the plugin libraries it runs the builds of (plugins_stamp_here)
    assets_root:string,
    // The machine store whose caches imports keep their built textures and
    // meshes in (--store, else the machine's); its root is "" when the
    // machine has none.
    store_error:store.Error,
    store:store.Store,
    store_box:Store_Box, // heap-owned store kept alive past host.app_destroy when backing virtual assets
    has_project:bool,    // the folder has a project.mirai
    settings_unsaved:bool, // a setting changed that the file of its layer does not have yet
    settings_layer:project.Settings_Layer, // the one the settings dialog edits
    settings_engine:[]project.Setting,     // the settings dialog: the values of the code and of the file of the engine (settings.odin)
    settings_machine:string,               // the engine layer an editor no person drives keeps in place of its file (machine_kept); "": the file
    render_scale:int,                      // --render-scale (100: --native-resolution): headless views draw at that share of their lines over any settings layer; 0: none; cleared by editor.show
    settings_plugins:[dynamic]Settings_Plugin,     // the settings dialog: the plugins the project can activate (settings.odin)
    settings_project:Settings_Project,     // the settings dialog: project.mirai as it edits it (project_settings.odin)
    plugins_git:Plugins_Git,               // plugins from git and the catalog: what git does for them (plugins_git.odin)
    settings_dialog:Settings_Dialog,       // what the settings dialog shows: its category, section and search
    headless,hidden,no_gpu:bool,
    args:[dynamic]string, // what a restart passes on besides the scene
    gpu_lost_before:string, // --gpu-lost: what stopped the GPU of the editor that started this one
    gpu:Gpu_Turn,           // the turn of the GPU it holds and what it learns of the card (gpu_turn.odin)
    ready_ns:u64,           // platform.clock_ns when open finished
    gpu_failure:Gpu_Failure_Reaction, // what the editor did once its GPU stopped working (gpu_failure.odin)
    shaders_failed:bool,    // headless, it ends with EDITOR_SHADERS (shaders_failure_react)
    open_path:[1024]u8,open_length:int,
    open_confirmed:bool, // the scene of open_path replaces the open one: the question was answered
    open_shown:bool,     // a frame drew the tab of open_path loading: the open runs at the end of the next
    start_documents:string, // the tabs a restart left, read at the end of the first frame (start_deferred)
    start_select:string,    // --select, once the scene of the start is open
    new_prefab:bool,     // what New makes: a prefab, or a scene
    new_path:[DOCUMENT_PATH_BYTES]u8, // the file New was given
    new_length:int,
    frame:u64,
    quit:bool,
    frames:int,          // frames to run before it ends; 0: until it is asked to
    capture:string,      // a PNG of the last frame written when it ends
    view_cut:bool,       // the World shown changed: the history of the image goes
    studio_shown:bool,   // the renderer has the studio light in place of the sun and the sky of the world
    recording:[2]i32,    // pixels of the frames play.record draws while it records; zero: none
    play_strip:Timeline, // of the past of the Play of the user (play_history_bar)
    history_seek:u64,    // the tick the strip asked to go back to, plus one; 0: none
    history_playback:History_Playback,
    play_asked:scene.Play_Origin, // where Play from here puts player 1; the next play_start takes it
    toast:[TOAST_BYTES]u8,toast_length:int,
    toast_seconds:f32,
    id_state:u64,        // of the ids given to new entities, assets and rows of tables
    selection:^history.Selection,
    copied:[dynamic]base.Entity_Id, // by Copy: the ids of the roots that Paste duplicates
    edits:^history.Edits,
    document:^Document,
    documents:[dynamic]Document_Tab,
    active_document,document_request:int,
    asset_documents:[dynamic]Asset_Document,
    asset_shown:int,   // the asset document in front of the scenes, as its index+1; 0: the scene
    asset_request:int,
    viewport:^Viewport,
    gui:^Editor_Ui,
    console:^Console,
    build:^Build_State,
    outliner:^Outliner,
    inspector:^Inspector,
    content:^Content,
    dropped:Asset_Drop, // what a plugin takes (asset_drop_take)
    heard:eaudio.Sound_Voices, // what Play sound of the content browser or of Details, or audio.play, plays
    heard_sound:eaudio.Audio_Source, // as it was set when it started, or last changed
    mix:Mix_Preview, // the snapshot the buses blend to while nothing plays
    materials:^Materials,
    thumbnails:^Thumbnails,
    graphics:^Graphics,
    preferences:^Preferences,
    importer:^Importer,
    import_gpu:textures.Gpu_Context,
    finder:^Finder,
    ai:^Ai,
    play_players:^Play_Players,
    play_history:^Play_History,
    processes:^Player_Processes,
    view_modes:^View_Modes,
    panels:^Project_Panels,
    kai:^Kai,
    kai_authorship:^Kai_Authorship,
    projects:^Projects,
    api:^Api,
    profiles:Profiles,
    profiler:^Live_Profiler,
}

// The World the editor shows and edits this frame: that of the run of the
// user while it plays, or the one being watched. The runs of agents are shown
// only while they are watched.
shown_world :: proc(s:^Session) -> core.World_Ref {
    if s.mode==.Watch {
        if w:=watch_world(s);w!=nil {return core.world_ref(w,s.info)}
        return core.world_ref(s.edit_world,s.info)
    }
    if r:=run_find(s,0);r!=nil && s.mode!=.Edit {return core.world_ref(r.world,s.info)}
    return core.world_ref(s.edit_world,s.info)
}

// The World of the document: what undo, scenes and Build work on.
edited_world :: proc(s:^Session) -> core.World_Ref {return core.world_ref(s.edit_world,s.info)}

// The world an edit writes: the document inside a transaction, which a call
// of the API holds on it whatever plays, and otherwise what the view shows.
editing_world :: proc(s:^Session) -> core.World_Ref {
    if s.edits!=nil && s.edits.open {return edited_world(s)}
    return shown_world(s)
}

playing :: proc "contextless" (s:^Session) -> bool {return s.mode!=.Edit}

// The selection of the document: the one in sight in Edit, the one kept for
// Stop while the editor shows a game. Edits of the document go with it.
document_selection :: proc(s:^Session) -> ^history.Selection {return &s.edit_selection if playing(s) else s.selection}

// The run of an owner: the user (0) or an AI task. nil without one.
run_find :: proc "contextless" (s:^Session,owner:int) -> ^Run {return run_player(s,owner,0)}

// A run of an owner by player: 0 is its run, the others join the game of it on the network.
run_player :: proc "contextless" (s:^Session,owner,player:int) -> ^Run {
    for &r in s.runs {
        if r.world!=nil && r.owner==owner && r.player==player {return &r}
    }
    return nil
}

// The World of a run; none without one.
run_ref :: proc(s:^Session,r:^Run) -> core.World_Ref {
    if r==nil {return {}}
    return core.world_ref(r.world,s.info)
}

// The run whose World this is, shown or not.
run_of_world :: proc "contextless" (s:^Session,world:rawptr) -> ^Run {
    for &r in s.runs {
        if world!=nil && r.world==world {return &r}
    }
    return nil
}

// Some run exists, of the user or of an agent.
running :: proc "contextless" (s:^Session) -> bool {
    for r in s.runs {if r.world!=nil {return true}}
    return false
}

// Ends every run, and the last Play kept: the document they copied is about to change.
runs_stop :: proc(s:^Session) {
    if s.watch.task!=0 {watch_stop(s)}
    play_stop(s,true)
    if play_plugin_active(s) {play_plugin_stop(s)}
    for &r in s.runs {
        if r.world!=nil {run_free(s,&r)}
    }
    replay_free(s)
}

// One line at the bottom of the window for a while.
notify :: proc(s:^Session,text:string) {
    s.toast_length=copy(s.toast[:],text)
    s.toast_seconds=TOAST_SECONDS
}

// What the editor is doing, for whoever drives it: an agent, a test.
Status :: struct {
    mode:Mode,
    document:string,  // path of the scene; empty before it has a file
    entities:int,     // alive in the World shown
    selected:int,
    active:core.Entity,
    undo,redo:int,    // steps the user can undo and redo
    building:bool,
    build:Build_Phase,
    fps:f32,
    frame:u64,
}

status :: proc(s:^Session) -> (st:Status) {
    st.mode=s.mode
    st.document=document_path(s.document)
    st.entities=core.world_entities(shown_world(s)).alive
    st.selected=len(s.selection.entities)
    st.active=history.selection_active(s.selection)
    st.undo,st.redo=history.edits_undo_count(s.edits),history.edits_redo_count(s.edits)
    st.building=s.build.phase==.Running
    st.build=s.build.phase
    st.fps,st.frame=s.app.stats.fps,s.frame
    return
}

// Writes the last frame drawn as a PNG, with the UI. Between frames, or from
// a step: it is the frame that was on screen.
capture :: proc(s:^Session,path:string) -> bool {return host.app_capture(s.app,path)}

// One application in the window. Its project can change only after close.
open :: proc(info:^core.World_Info,args:[]string,options:Options,owner:^Editor_Window) -> (s:^Session,code:int) {
    started:=time.tick_now()
    root:=options.project
    engine:=project.engine_root_find(options.engine,context.temp_allocator)
    assets:=project.path(root,ASSETS_FOLDER,allocator=context.temp_allocator)
    if owner.live==nil && !os.is_dir(assets) {_=os.make_directory_all(assets)}
    // Read-only session copies link the assets folder. Resolve it once, as scene_file does.
    assets=project.path_absolute(assets,context.temp_allocator)

    window:=platform.Window_Desc{
        title="Mirai",chrome=.Custom,size={i32(options.width),i32(options.height)},hidden=options.hidden,density=options.density,
        maximized=!options.headless && options.width==0 && options.height==0,
    }
    if options.launcher && options.width==0 && options.height==0 {window.size,window.fixed_size,window.maximized=PROJECTS_WINDOW,true,false}
    has_project:=false
    store_root:=options.store!=""?project.path_absolute(options.store,context.temp_allocator):store.default_root(context.temp_allocator)
    if p,error:=project.open(root,engine,context.temp_allocator);error.code==.None {
        has_project=true
        if title:=project.window_title(&p.manifest);title!="" {window.title=strings.clone(title,context.temp_allocator)}
    }
    if options.play_only {window.title="Mirai Play"}
    // Open the store before host.app_create so virtual guest assets can borrow
    // a stable ^store.Store that outlives host.app_destroy.
    store_error:store.Error
    store_box:^store.Store
    defer if store_box!=nil {
        store.close(store_box)
        free(store_box)
    }
    if !options.check_api && store_root!="" {
        if opened,error:=store.open(store_root);error==.None {
            if box,alloc_err:=new(store.Store);alloc_err==nil {
                box^=opened
                store_box=box
            } else {
                store_error=.Out_Of_Memory
                store.close(&opened)
            }
        } else {
            store_error=error
            log.warnf("the store at %s does not open (%v): imports build their textures and meshes again each time",store_root,error)
        }
    }
    store_entries:[]asset.Registry_Store_Entry
    if !options.check_api && owner.live!=nil {
        if store_box==nil {
            fmt.eprintln("mirai: the live guest session requires an open store")
            return nil,EDITOR_FAILED
        }
        entries,entries_err:=live_tree_asset_entries(store_box,owner.live.revision,ASSETS_FOLDER,context.temp_allocator)
        if entries_err!=.None {
            fmt.eprintfln("mirai: the live guest assets could not be listed from the store (%v)",entries_err)
            return nil,EDITOR_FAILED
        }
        store_entries=entries
    }
    mounts:=[1]asset.Registry_Mount{{folder=project.path(engine,EDITOR_ASSETS,allocator=context.temp_allocator),prefix=EDITOR_ASSETS_PREFIX}}
    windowed:=!options.headless
    back:Launcher_Return
    if owner.platform==nil && options.from_launcher && engine!="" {
        program,_:=os.get_executable_path(context.temp_allocator)
        back={program=program,template=build.template_folder(engine,allocator=context.temp_allocator),args=options_passed(args)}
    }
    app,app_error,cause:=host.app_create({
        info=info,root=root,engine_root=engine,threads=jobs.THREADS_AUTO,
        window=windowed,gpu=!options.no_gpu,gpu_validation=options.validation,
        platform_slot=&owner.platform,window_desc=window,gamepads=true,vsync=windowed,fixed_dt=windowed?0:HEADLESS_DT,
        // Without a window the mixer plays to nowhere, in real time: what play.record mixes is there.
        audio=windowed || !options.no_gpu?.Device:.None,audio_driver=windowed?"":"dummy",
        assets_root=!options.check_api && (owner.live!=nil || os.is_dir(assets))?assets:"",
        assets_cache=owner.live==nil?project.cache_path(root,project.REGISTRY_CACHE,allocator=context.temp_allocator):"",
        assets_store=owner.live!=nil?store_box:nil,
        assets_store_entries=owner.live!=nil?store_entries:nil,
        animation_cache=project.cache_path(root,project.ANIMATION_CACHE,allocator=context.temp_allocator),
        collision_cache=project.content_cache_path(root,project.COLLISION_CACHE,allocator=context.temp_allocator),
        asset_mounts=mounts[:],shaders_root=root,
        pipeline_cache=project.path(project.machine_folder(engine,context.temp_allocator),project.PIPELINES_FILE,allocator=context.temp_allocator) if engine!="" else "",
        gpu_late_record=project.path(root,".mirai",GPU_LATE_RECORD,allocator=context.temp_allocator) if has_project else "",
        on_pipelines_cancel=launcher_return if back.program!="" else nil,on_pipelines_cancel_user=&back,
        // The launcher shows its screen alone: no scene is opened or drawn behind it.
        render_ui_only=options.launcher,
        render_later={.Previews,.Debug,.Glass,.Decals},
    })
    if app==nil {
        fmt.eprintfln("mirai: the editor could not start (%v): %s",app_error,cause)
        return nil,EDITOR_FAILED
    }
    edit_world:=host.app_world_create(app)
    editor_world:=host.app_editor_create(app)
    if editor_world!=nil {s=core.world_storage_of(core.world_ref(editor_world,info,.Editor),Session)}
    if edit_world==nil || s==nil || !session_init(s,app,edit_world,editor_world) {
        fmt.eprintln("mirai: the editor worlds could not be created: generate the project again")
        if editor_world!=nil {host.app_editor_free(app,editor_world)}
        if edit_world!=nil {host.app_world_free(app,edit_world)}
        host.app_destroy(app)
        return nil,EDITOR_FAILED
    }
    s.store_error=store_error
    s.live=owner.live
    // Libraries outlive app_destroy, including the allocation counter inside App.
    s.libraries.allocator=context.allocator
    s.project_root=strings.clone(root)
    s.engine_root=strings.clone(engine)
    s.import_gpu.engine_root=s.engine_root
    program,_:=os.get_executable_path(context.temp_allocator)
    // replace_all gives back its input when nothing changes: the clone owns it either way.
    forward,_:=strings.replace_all(program,"\\","/",context.temp_allocator)
    s.program=strings.clone(forward)
    s.engine_stamp=engine_stamp_here(s)
    s.library_stamp=library_stamp_here(s)
    s.plugins_stamp=plugins_stamp_here(s)
    s.assets_root=strings.clone(assets)
    if store_box!=nil {
        s.store_box=store_box
        s.store=store_box^
        store_box=nil
    }
    s.has_project=has_project
    if has_project {s.build.sources=code_fingerprint(root)}
    s.headless,s.hidden,s.render_scale=options.headless,options.hidden,options.render_scale
    s.no_gpu=options.no_gpu
    if s.render_scale>0 {settings_apply_scale(s,settings_all(s))}
    s.frames=options.frames
    s.capture=strings.clone(options.capture)
    s.gpu_lost_before=strings.clone(options.gpu_lost)
    // build.status of the editor that restarted on a Build says it ended, as the one before would have.
    if options.built {s.build.phase=.Built}
    for arg in options_passed(args) {append(&s.args,strings.clone(arg))}
    if !options.headless {
        for arg in s.args {
            if arg=="--headless" {restart_args_windowed(s);break}
        }
    }
    gpu_turn_take(s,options.gpu_turn)
    preferences_open(s,options)
    if s.live==nil {events_open(s)}
    s.projects.launcher=options.launcher
    s.projects.play_only=options.play_only
    if options.play_only {s.projects.view=.Explore}
    if options.launcher {projects_show(s)} else if has_project && !options.headless && s.live==nil {projects_remember(s)}

    if !options.check_api {
        if options.view!="" {view_parse(&s.viewport.orbit,options.view)}
        scene:=options.scene
        if s.live==nil && owner.tabs==nil && scene=="" && options.documents=="" && has_project && !options.launcher {scene=project.start_scene(root,context.temp_allocator)}
        host.load_startup(app,time.duration_nanoseconds(time.tick_since(started)))
        // The window of a person shows from the first frame, which draws the scene
        // loading: what the start opens is read at the end of that frame.
        deferred:=start_deferred(options)
        switch {
        case s.live==nil && owner.tabs!=nil:
            if why:=documents_restore_data(s,owner.tabs);why!="" {notify(s,why);log.error(why)}
            delete(owner.tabs)
            owner.tabs=nil
        case options.documents!="" && deferred:
            s.start_documents=strings.clone(options.documents)
        case options.documents!="":
            if why:=documents_restore(s,options.documents);why!="" {
                log.errorf("The document tabs could not all be opened again: %s",why)
                if options.reopen.device!={} {
                    live_reopen_failed(s,"The previous documents could not all be restored")
                }
            }
        case scene!="" && deferred:
            start_open(s,scene)
        case scene!="":
            if error:=scene_open(s,scene);error!=.None {
                fmt.eprintfln("mirai: could not open the scene %s: %s",scene,document_error_text(error,scene_file(s,scene)))
                if options.scene!="" {
                    close(s)
                    return nil,EDITOR_SCENE
                }
            }
        }
        if options.select!="" {
            if deferred {s.start_select=strings.clone(options.select)} else {select_ids(s,options.select)}
        }
    }
    if options.headless && shaders_failure_react(s) {
        close(s,owner)
        return nil,EDITOR_SHADERS
    }
    // A headless editor is driven through its API: one that cannot open it ends.
    if !services_open(s,options,owner) && (options.headless || s.live!=nil) {
        close(s,owner)
        return nil,EDITOR_API
    }
    if options.check_api {s.quit=true}
    s.ready_ns=platform.clock_ns()
    return s,EDITOR_OK
}

// Whether what the start opens waits for the first frame: a window a person
// looks at draws before the scene is read. Without a window, hidden or for a
// count of frames, whoever drives it finds the scene open once open returns.
start_deferred :: proc(options:Options) -> bool {
    return !options.headless && !options.hidden && options.frames==0 && options.reopen.device=={}
}

// The scene of the start opens after the first frame. Nobody can lose
// anything in the document it replaces: it never asks first, though an agent
// already drives the editor.
start_open :: proc(s:^Session,path:string) {
    file_open_path(s,path)
    s.open_confirmed=true
}

// What the start left for after the first frame: the tabs of a restart, and
// the selection of --select once the scene is open.
@(private)
start_run :: proc(s:^Session) {
    if s.start_documents!="" {
        if why:=documents_restore(s,s.start_documents);why!="" {log.errorf("The document tabs could not all be opened again: %s",why)}
        delete(s.start_documents)
        s.start_documents=""
    }
    if s.start_select!="" && .Open not_in s.requests {
        select_ids(s,s.start_select)
        delete(s.start_select)
        s.start_select=""
    }
}

// One frame: the game loop of a Play, the loop of the editor over the World
// shown, the draw, and what has to happen between frames. False once the
// editor ends.
advance :: proc(s:^Session) -> bool {
    return editor_frame(s,!s.headless && s.frames==0)
}

@(private)
editor_frame :: proc(s:^Session,interactive:bool) -> bool {
    app:=s.app
    context.allocator=app.allocator
    if api_idle(s) {return !s.quit}
    // Behind other windows, out of Play and without an agent driving it, the editor runs slow:
    // the transfers of its session go on in their own thread (collab_project.odin).
    background:=u32(0) if playing(s) || api_active(s) else EDITOR_BACKGROUND_FPS
    if app.platform.background!=background {platform.set_background(app.platform,background)}
    if !host.app_frame_begin(app) {
        app.quit=false
        quit_request(s)
    }
    session_loops(s)
    // A window submission between recorded images would break the history
    // of the recording's view, even with a stationary camera.
    host.app_frame_end(app,on_demand=interactive && s.mode==.Edit && !play_plugin_active(s),
                       draw=s.recording=={})
    between_frames(s)
    gpu_failure_react(s)
    shaders_failure_react(s)
    services_poll(s)
    if s.frames>0 && int(s.frame)>=s.frames {s.quit=true}
    return !s.quit
}

@(private)
session_loops :: proc(s:^Session) {
    app:=s.app
    play_input_update(s)
    camera_preview_frame(s)
    player_processes_input(s)
    app.game_input_excluded=run_find(s,0)!=nil?{.F1}:{}
    editor_input:=app.ui_input
    if (s.mode==.Play || simulating(s)) && app.game_input_blocked {
        app.ui_input={size=editor_input.size,scale=editor_input.scale,safe=editor_input.safe,dt=editor_input.dt,pointer=editor_input.pointer,pointer_absent=true,view=editor_input.view}
    }
    if playing(s) {app.ui_input.safe[1]=max(app.ui_input.safe[1],s.gui.rects.bar.h)}
    game_frame(s)
    app.ui_input=editor_input
    if s.no_gpu || s.recording!={} {return}
    host.ui_input_gamepad(&app.ui_input,{})
    play_tab_take(s)
    if simulating(s) {
        platform.window_set_relative_mouse(app.platform,false)
        app.extras.layer_count=0
    }
    // A player of another process that has the input keeps the mouse it asked for.
    if s.play_input_released && !player_processes_captured(s) {platform.window_set_relative_mouse(app.platform,false)}
    // A document in front of the scene covers it: it is not drawn, nor given
    // to the renderer. The launcher has no scene.
    app.ui_only=scene_covered(s) || s.projects.launcher
    shown:=shown_world(s).data
    host.app_editor_frame(app,shown,s.editor_world,shown!=s.edit_world)
    if simulating(s) {host.app_views_set(app,nil,nil,0)}
}

// Ends the editor: the capture the arguments asked for, the Worlds and the
// application. Returns the exit code.
close :: proc(s:^Session,owner:^Editor_Window=nil) -> int {
    code:=EDITOR_OK
    if owner==nil && s.capture!="" && !host.app_capture(s.app,s.capture) {
        fmt.eprintfln("mirai: could not write %s",s.capture)
        code=EDITOR_CAPTURE
    }
    if s.gpu_failure==.Ended {code=EDITOR_GPU_LOST}
    if s.shaders_failed {code=EDITOR_SHADERS}
    runs_stop(s)
    tools_release(s)
    preferences_close(s)
    services_close(s,owner)
    events_close(s)
    exiting:=owner==nil && s.live==nil
    app,edit_world,editor_world:=s.app,s.edit_world,s.editor_world
    // World destruction still calls into each loaded generation.
    libraries:=s.libraries
    s.libraries=nil
    defer libraries_free(libraries)
    // Virtual store-backed assets hold a borrowed pointer to store_box until app_destroy finishes.
    store_box:=s.store_box
    if store_box!=nil {
        s.store_box=nil
        s.store={}
    }
    defer if store_box!=nil {
        store.close(store_box)
        free(store_box)
    }
    session_destroy(s)
    host.app_world_free(app,edit_world)
    host.app_editor_free(app,editor_world)
    if exiting {host.app_quit_compiling(app,code)}
    host.app_destroy(app)
    return code
}

// The game loops of the runs: that of the user every frame while it plays,
// or one tick when a paused one is stepped; that of each agent one tick when
// it steps it, after the user's, so the input of the window reaches only the
// game the user plays. While the editor watches another run, the game of the
// user goes on as it was, without input. What a run that is not shown adds to
// the frame (layers of its UI, views) is dropped. A game of the user that
// quits stops the Play.
game_frame :: proc(s:^Session) {
    app:=s.app
    phases:=host.ALL_PHASES-{.Render}
    shown:=shown_world(s).data
    sources:host.Gamepad_Sources
    if s.mode==.Play || s.processes!=nil && s.processes.opened {sources=play_gamepads(s)}
    if r:=run_find(s,0);r!=nil {
        mode:=s.mode==.Watch?s.watch.from:s.mode
        if mode==.Simulate || mode==.Simulation_Paused {app.has_script_input=false;app.script_input={};app.script_frame_input={};r.has_input=false}
        kept:=extras_mark(app)
        switch mode {
        case .Edit,.Watch:
        case .Play,.Simulate:
            history_before(s,r)
            run_input_give(s,r)
            record:host.Frame_Record
            routes:^host.Gamepad_Sources
            if s.mode==.Play {
                routes=&sources
                pad:platform.Gamepad_State
                if sources[0]!=0 {pad=platform.input_frame(app.platform).gamepads[sources[0]-1]}
                host.ui_input_gamepad(&app.ui_input,pad)
            }
            host.app_game_frame(app,r.world,phases,record=&record,gamepads=routes)
            history_frame(s,r,&record)
        case .Paused,.Simulation_Paused:
            stepped:=r.step
            game_tick(s,r,phases)
            if !stepped && mode==.Paused && s.play_stepped {game_ui_frame(s,r)}
        }
        if r.world!=shown {extras_drop(app,kept)}
        if app.quit {
            app.quit=false
            r.quit_asked=true
            if s.mode!=.Watch && !r.quit_held {s.requests+={.Stop}}
        }
    }
    blocked:=app.game_input_blocked
    app.game_input_blocked=true
    for &r in s.runs {
        if r.world==nil || r.owner==0 {continue}
        kept:=extras_mark(app)
        game_tick(s,&r,phases)
        if app.quit {r.quit_asked,app.quit=true,false}
        if r.world!=shown {extras_drop(app,kept)}
    }
    app.game_input_blocked=blocked
    // A game an agent plays that asks to quit ends where it is.
    app.quit=false
}

@(private)
Extras_Mark :: struct {layers,panels,debug,instances,views:int}

@(private)
extras_mark :: proc(app:^host.App) -> Extras_Mark {
    e:=&app.extras
    return {e.layer_count,e.panel_count,e.debug_count,len(e.instances),app.view_count}
}

@(private)
extras_drop :: proc(app:^host.App,mark:Extras_Mark) {
    e:=&app.extras
    e.layer_count,e.panel_count,e.debug_count=mark.layers,mark.panels,mark.debug
    resize(&e.instances,mark.instances)
    app.view_count=mark.views
}

// The input a step gave to a run, for the next frame of its game loop alone:
// with its pointer, its gamepads and its device in place of the window's.
@(private)
run_input_give :: proc(s:^Session,r:^Run) {
    if !r.has_input {return}
    host.app_input_add(s.app,r.input,devices=true)
    r.input,r.has_input={},false
}

// The UI of the game of a turn sees only what its steps give, never the
// window of the user; that of the user in the frames a step gave input to, and
// from the moment one placed the pointer.
@(private)
run_ui_scripted :: proc "contextless" (r:^Run) -> bool {return r.owner!=0 || r.pointer_set || r.has_input}

// What the UI of the game of a run sees in its next frame: what its steps
// gave, over the surface of the window.
@(private)
run_ui_input :: proc "contextless" (r:^Run,window:ui.Input) -> (input:ui.Input) {
    input=r.ui
    input.size,input.scale,input.safe,input.dt=window.size,window.scale,window.safe,window.dt
    input.pointer,input.pointer_absent=r.pointer,!r.pointer_set
    input.center_aim=!r.pointer_set
    return
}

// Between the frames of an editor driven by the API, which draws none of its
// own, the network of every run goes on as in a paused game: a player that
// joins in the meantime is answered.
@(private)
runs_pump :: proc(s:^Session) {
    p:=providers(s)
    if !p.plays || p.play.pump==nil {return}
    for &r in s.runs {
        if r.world!=nil {p.play.pump(run_ref(s,&r),s.app)}
    }
}

// One tick of a run that only advances when it is stepped. Between steps its
// network goes on.
@(private)
game_tick :: proc(s:^Session,r:^Run,phases:core.Phases) {
    app:=s.app
    if !r.step {
        if p:=providers(s);p.plays && p.play.pump!=nil {p.play.pump(run_ref(s,r),app)}
        return
    }
    r.step=false
    history_before(s,r)
    scripted:=run_ui_scripted(r)
    run_input_give(s,r)
    record:host.Frame_Record
    window:=app.ui_input
    if scripted {app.ui_input=run_ui_input(r,window)}
    if r.frame_dt>0 {
        // A frame of a recording: what the window does reaches no game.
        blocked:=app.game_input_blocked
        app.game_input_blocked=true
        host.app_game_frame(app,r.world,phases,dt=r.frame_dt,record=&record,rollback=r.rollback)
        app.game_input_blocked=blocked
        r.frame_dt=0
    } else {host.app_game_frame(app,r.world,phases,step=true,record=&record,rollback=r.rollback)}
    app.ui_input=window
    ui.input_next_frame(&r.ui)
    app.has_script_input,app.script_input,app.script_frame_input=false,{},{}
    if r.owner==0 {platform.window_set_relative_mouse(app.platform,false)}
    history_frame(s,r,&record)
}

// A frame of the interfaces of a game that play.step holds paused, between its
// steps: they are drawn and route the pointer the steps left, as in the tick
// that built them, while no tick runs and the window reaches no game.
@(private)
game_ui_frame :: proc(s:^Session,r:^Run) {
    app:=s.app
    window,blocked:=app.ui_input,app.game_input_blocked
    app.ui_input=run_ui_input(r,window)
    app.game_input_blocked=true
    host.app_game_frame(app,r.world,{.Ui},dt=0)
    app.ui_input=window
    app.game_input_blocked=blocked
}

// What replaces a World or ends the editor, and the jobs that run beside it.
@(private)
between_frames :: proc(s:^Session) {
    s.frame+=1
    thumbnail_scene_capture(s)
    thumbnail_picture_draw(s)
    asset_document_between(s)
    build_poll(s)
    import_poll(s)
    kai_poll(s)
    projects_poll(s)
    plugins_git_poll(s)
    requests_run(s)
    play_history_seek(s)
    watch_update(s)
    play_plugin_poll(s)
    events_steps(s)
    files_flush(s)
    gpu_watch(s)
    asset_documents_retain(s)
}

@(private)
requests_run :: proc(s:^Session) {
    requests:=s.requests
    s.requests-={.Play,.Stop,.Resume_Here,.New,.Open,.Restart,.Quit,.Document_Switch,.Document_Close,.Asset_Switch,.Asset_Close,.Quit_Check}
    if .Stop in requests {shown_stop(s)}
    if .Play in requests {
        if playing(s) || play_plugin_active(s) {s.play_asked={}}
        else if !play_build_first(s,{request=true}) {
            if error:=play_begin(s,0,0,-1,-1);error!="" {notify(s,error)}
        }
    }
    if .Resume_Here in requests && play_paused(s) {play_pause(s,false,here=true)}
    if (.New in requests || .Open in requests) && !collab_can_open(s) {
        notify(s,COLLAB_HOST_SCENE)
        requests-={.New,.Open}
        s.new_length,s.open_length=0,0
        s.open_shown,s.open_confirmed=false,false
    }
    if .New in requests {
        runs_stop(s)
        asset_document_activate(s,-1)
        scene_new(s,s.new_prefab)
        if s.new_length>0 {
            if error:=document_file_give(s,string(s.new_path[:s.new_length]));error!=.None {notify(s,document_error_text(error))}
            s.new_length=0
        }
    }
    if .Open in requests {open_run(s)}
    if .Document_Switch in requests {
        asset_document_activate(s,-1)
        document_activate(s,s.document_request)
    }
    if .Document_Close in requests {document_close(s,s.document_request)}
    if .Asset_Switch in requests {asset_document_activate(s,s.asset_request)}
    if .Asset_Close in requests {asset_document_close(s,s.asset_request)}
    asset_documents_prune(s)
    if .Quit_Check in requests {documents_quit(s)}
    if .Restart in requests {restart(s,{"--built"})}
    if .Quit in requests {s.quit=true}
    start_run(s)
}

// Ends what the editor shows in place of the document: the watch of another
// run, the game of the user, or the one a plugin plays.
shown_stop :: proc(s:^Session) {
    switch {
    case s.mode==.Watch:        watch_stop(s)
    case playing(s):            play_stop(s)
    case play_plugin_active(s): play_plugin_stop(s)
    }
}

// Opens the scene of open_path, or asks first what the open one would lose.
open_run :: proc(s:^Session) {
    path:=string(s.open_path[:s.open_length])
    scene:=document_scene_tab(s)
    // Another scene takes the place of the one open: who would lose what
    // they do is asked about first.
    replaces:=open_replaces(s)
    if replaces && !s.open_confirmed {
        asset_document_activate(s,-1)
        document_activate(s,scene)
        if open_asks(s) {
            confirm_open(s,.Open_Scene)
            return
        }
    }
    // A frame shows the tab loading before the open, which reads the scene at once.
    if !s.open_shown && !document_holds_file(s,path) {
        s.open_shown=true
        s.requests+={.Open}
        return
    }
    s.open_shown=false
    s.open_confirmed=false
    runs_stop(s)
    asset_document_activate(s,-1)
    if error:=document_open_tab(s,path);error!=.None {notify(s,fmt.tprintf("%s: %s",filepath.base(path),document_error_text(error,scene_file(s,path))))}
}

// The scene of open_path takes the place of the scene open.
@(private)
open_replaces :: proc(s:^Session) -> bool {
    path:=string(s.open_path[:s.open_length])
    return document_scene_tab(s)>=0 && !path_is_prefab(s,path) && !document_holds_file(s,path)
}

// The open of open_path asks first: others would lose what they do.
@(private)
open_asks :: proc(s:^Session) -> bool {
    return open_replaces(s) && !s.open_confirmed && scene_switch_interrupts(s)
}

// A run with its own clock from the edited World or a host snapshot. The
// run of the user is shown: the editor plays it and Stop restores the editing
// view and selection. The run of an agent is not: the editor stays as it is
// and the run advances only when that agent steps it. True when the owner has
// its run; the user can only have one at a time.
play_start :: proc(s:^Session,simulate:=false,owner:int=0,players:=0,snapshot:^asset.Asset=nil) -> bool {
    if live_waiting(s) {return false}
    asked:=owner==0 && !simulate?s.play_asked:{}
    if owner==0 {s.play_asked={}}
    if run_find(s,owner)!=nil {return owner!=0}
    if simulate && play_plugin_active(s) {return false}
    load_id:=host.load_open(s.app,.Play,document_path(s.document))
    stopping:=host.load_phase_begin(s.app,.Editor)
    if owner==0 && s.mode==.Watch {watch_stop(s)}
    if owner==0 && !simulate {replay_free(s)}
    // The game of the user is shown: the scene comes to the front.
    if owner==0 {asset_document_activate(s,-1)}
    if owner==0 {tools_release(s)}
    host.load_phase_end(s.app,stopping)
    seats:=players
    if owner==0 && seats==0 {seats=s.play_players!=nil?s.play_players.players:PLAY_PLAYERS_DEFAULT.players}
    if snapshot==nil {play_animations_load(s,edited_world(s),wait=true)}
    copying:=host.load_phase_begin(s.app,.World_Copy)
    r:=run_create(s,owner,0,seats,snapshot)
    entities:=core.world_entities(run_ref(s,r)).alive if r!=nil else 0
    host.load_phase_end(s.app,copying,entities)
    if r==nil {
        host.load_fail(s.app,.Play,snapshot!=nil?"the host scene could not be opened":"the document could not be copied: no room for another run, an edit was refused, or no memory")
        return false
    }
    if snapshot!=nil {play_animations_load(s,run_ref(s,r),wait=true)}
    r.load_id=load_id
    if owner!=0 {
        host.load_ready(s.app,.Play,entities)
        log.info("Play of an agent")
        return true
    }
    // A body with no spawn point to appear at appears at the camera; player 1 where Play from here asked.
    if origin:=core.world_storage_of(run_ref(s,r),scene.Play_Origin);snapshot==nil && origin!=nil {origin^=asked.asked?asked:camera_origin(s)}
    starting:=host.load_phase_begin(s.app,.Plugins)
    p:=providers(s)
    ready:=!p.plays || p.play.play_begin==nil || p.play.play_begin(s,r)
    host.load_phase_end(s.app,starting)
    if !ready {
        host.load_fail(s.app,.Play,"the plugin could not open the game")
        run_free(s,r)
        return false
    }
    host.load_ready(s.app,.Play,entities)
    play_view_enter(s,simulate)
    s.mode=simulate?.Simulate:.Play
    log.info("Play")
    return true
}

// The .anim the starting world can play, directly or through its prefabs and other assets, start
// their first load. Play waits for these libraries, including edits still being compressed,
// before the first tick can use their clips.
play_animations_load :: proc(s:^Session,w:core.World_Ref,wait:bool) {
    waiting:=host.load_phase_begin(s.app,.Animations)
    defer host.load_phase_end(s.app,waiting)
    ids:=make([dynamic]base.Asset_Id,context.temp_allocator)
    host.world_asset_ids(w,&ids)
    animations:=make([dynamic]base.Asset_Id,context.temp_allocator)
    host.content_animations_start(s.app,ids[:],&animations)
    if wait {_=host.content_animations_pending(s.app,animations[:],wait=true)}
}

// The editor shows the run of the user: what Stop puts back is kept.
@(private)
play_view_enter :: proc(s:^Session,simulate:bool) {
    s.edit_orbit=s.viewport.orbit
    history.selection_set(&s.edit_selection,s.selection.entities[:])
    s.edit_relative_mouse=platform.window_relative_mouse(s.app.platform)
    s.play_input_released,s.play_capture_click,s.play_stepped,s.play_camera_held=false,false,false,false
    if !simulate {
        s.edit_layout=s.gui.layout
        s.edit_chat_open=ai_chat_open(s.ai)
        // The game takes the place of the panels, but of the Profiler: open, it stays to measure the game.
        s.gui.layout.left_open=s.gui.layout.left_open && library_tab_shown(s)==.Profiler
        ai_chat_show(s.ai,false);ai_chat_focus(s.ai,false)
        s.play_chat_open,s.play_chat_input_released,s.play_chat_over_profiler=false,false,false
        if s.gui.ctx!=nil {s.gui.ctx.edit={};ui.popup_close(s.gui.ctx)}
    }
    s.app.has_script_input,s.app.script_input,s.app.script_frame_input=false,{},{}
    s.view_cut=true
}

// The last Play of the user, kept after Stop, is shown again paused at the
// frame it was at: its past can be looked at and played on from there. False
// without one, or while the editor shows another game.
play_review :: proc(s:^Session) -> bool {
    if s.mode!=.Edit || s.replay.world==nil || play_plugin_active(s) {return false}
    r:^Run
    for &place in s.runs {
        if place.world==nil {r=&place;break}
    }
    if r==nil {return false}
    asset_document_activate(s,-1)
    tools_release(s)
    r^=s.replay
    s.replay={}
    play_view_enter(s,false)
    platform.window_set_relative_mouse(s.app.platform,false)
    s.mode=.Paused
    r.history.held=true
    log.info("Play opened again")
    return true
}

// Every local or online run has its own World. Only the primary run commits
// edits. Guests and the first dedicated client load the frozen Play scene.
run_create :: proc(s:^Session,owner,player,players:int,snapshot:^asset.Asset=nil) -> ^Run {
    if run_player(s,owner,player)!=nil || snapshot!=nil && s.app.assets==nil {return nil}
    r:^Run
    for &place in s.runs {
        if place.world==nil {r=&place;break}
    }
    if r==nil {return nil}
    if player==0 && (snapshot==nil || s.edits.open || s.edits.commit) {
        if !history.edits_commit(s.edits,edited_world(s),s.selection) && s.edits.error!=.No_Change {notify(s,history.edits_error_text(s.edits.error));return nil}
        if snapshot==nil {files_flush(s,true)}
    }
    world:=document_world_copy(s,snapshot)
    if world==nil {return nil}
    ref:=core.world_ref(world,s.info)
    if seats:=core.world_storage_of(ref,input.Run_Players);seats!=nil {seats.count=players}
    if preview:=core.world_storage_of(ref,erender.Environment_Preview);preview!=nil {preview^={}}
    if bindings:=core.world_storage_of(ref,input.Input_Map);bindings!=nil && !bindings.built && bindings.declared==0 {
        settings:=core.world_storage_of(ref,input.Input_Settings)
        input.input_map_make(bindings,s.info,settings,host.app_world_storage(s.app,world,core.Problems))
    }
    s.run_serial+=1
    r^={world=world,id=s.run_serial,owner=owner,player=player,document=history.edits_scene_state(s.edits)}
    return r
}

// A fresh World from the document or a validated scene snapshot.
@(private)
document_world_copy :: proc(s:^Session,snapshot:^asset.Asset=nil) -> rawptr {
    world:=host.app_world_create(s.app)
    if world==nil {return nil}
    if snapshot!=nil {
        if _,error:=scene.replace(host.app_world_ref(s.app,world),s.app,snapshot,&s.app.assets.types);error!=.None {
            host.app_world_free(s.app,world)
            return nil
        }
    } else if !core.world_copy(s.info,world,s.edit_world) {
        host.app_world_free(s.app,world)
        return nil
    }
    // Prepare the Play copy in game mode so it loads collision without editor picking rows.
    if clock:=core.world_storage_of(host.app_world_ref(s.app,world),core.Time);clock!=nil {
        clock.playing=true
    }
    _=host.world_prepare(s.app,world)
    return world
}

// Ends the run of the user and returns to Edit. A turn that began inside it
// and has no run of its own keeps it instead: the agent goes on playing that
// copy while the editor is back in Edit.
play_stop :: proc(s:^Session,force:=false) {
    if s.panels!=nil {clear(&s.panels.tweaks)}
    r:=run_find(s,0)
    if r==nil {return}
    // A live session belongs to its owner and ends with the World, even
    // before its first tick has set the network role.
    networked:=play_plugin_active(s)
    if p:=providers(s);p.plays && p.play.play_end!=nil {p.play.play_end(s)}
    if !force && !networked {
        if owner:=play_heir(s);owner!=0 {
            r.owner=owner
            // Watching another, the view returns when the watch ends.
            if s.mode!=.Watch {play_view_restore(s)}
            log.info("Play left to an agent")
            return
        }
    }
    if s.mode!=.Watch {tools_release(s)}
    // A Play that kept its past stays, with its World, until the next Play;
    // its voices stop as those of a World that is freed.
    if !networked && (s.mode==.Play || s.mode==.Paused) && r.history!=nil && r.history.count>0 {
        eaudio.audio_release(host.app_world_storage(s.app,r.world,eaudio.Voices),s.app.mixer)
        replay_free(s)
        run_tell_ended(s,r)
        s.replay=r^
        r^={}
    } else {
        run_free(s,r)
    }
    if s.mode!=.Watch {play_view_restore(s)}
    s.viewport.look=core.NONE // it may be of the World that goes
    log.info("Stop")
}

// Drops the last Play kept after Stop.
replay_free :: proc(s:^Session) {
    if s.replay.world!=nil {run_free(s,&s.replay)}
}

// Ends the runs of an AI task, which the editor does not show.
run_stop :: proc(s:^Session,owner:int) {
    if owner==0 {return}
    for &r in s.runs {
        if r.world!=nil && r.owner==owner {run_free(s,&r)}
    }
}

@(private)
run_free :: proc(s:^Session,r:^Run) {
    run_tell_ended(s,r)
    history_free(s,r)
    host.app_world_free(s.app,r.world)
    r^={}
}

// The agent that inherits a run the user leaves: a turn of this document that
// began inside it, has not ended and has no run of its own.
@(private)
play_heir :: proc(s:^Session) -> int {
    if s.mode==.Edit {return 0}
    for &task in ai_tasks(s.ai) {
        if task.play && !ai_task_finished(&task) && ai_task_current(s,&task) && run_find(s,task.id)==nil {return task.id}
    }
    return 0
}

// The editor returns to Edit: its layout, camera, selection and input.
@(private)
play_view_restore :: proc(s:^Session) {
    if s.mode==.Edit {return}
    if !simulating(s) {
        // The panels come back as editing left them, at the width the left one was dragged to meanwhile.
        left_width:=s.gui.layout.left_width
        s.gui.layout=s.edit_layout
        s.gui.layout.left_width=left_width
        ai_chat_show(s.ai,s.edit_chat_open);ai_chat_focus(s.ai,false)
        s.play_chat_open,s.play_chat_input_released,s.play_chat_over_profiler=false,false,false
        if s.gui.ctx!=nil {s.gui.ctx.edit={};ui.popup_close(s.gui.ctx)}
    }
    tools_release(s)
    s.paused_view={}
    s.viewport.orbit=s.edit_orbit
    viewport_camera(s.viewport)
    history.selection_set(s.selection,s.edit_selection.entities[:])
    history.selection_clear(&s.edit_selection)
    platform.window_set_relative_mouse(s.app.platform,s.edit_relative_mouse)
    s.app.game_input_excluded={}
    s.app.has_script_input,s.app.script_input,s.app.script_frame_input=false,{},{}
    s.app.player_tile_count=0
    s.play_input_released,s.play_capture_click,s.play_stepped,s.play_camera_held=false,false,false,false
    s.mode=.Edit
    s.view_cut=true
    history.selection_prune(s.selection,edited_world(s))
}

// Asks to end: while agents work the editor asks first.
quit_request :: proc(s:^Session) {s.requests+={.Quit_Check}}

// The editor starts again on the library a Build left, with the scene as
// it is: written to a file the new one reads and removes. extra: arguments
// for the new one alone. False when this one goes on.
@(private)
restart :: proc(s:^Session,extra:[]string=nil) -> bool {
    if s.live!=nil {
        base.text_set(collab_of(s).failure[:],"The editor needs a restart. Returning to your project")
        s.live_return=true
        return false
    }
    exe:=s.program
    if exe=="" {
        notify(s,"The editor program could not be found")
        return false
    }
    runs_stop(s)
    tools_release(s)
    if !history.edits_commit(s.edits,edited_world(s),s.selection) && s.edits.error!=.No_Change {notify(s,history.edits_error_text(s.edits.error));return false}
    folder:=project.folder_path(s.project_root,.Generated,context.temp_allocator)
    _=os.make_directory_all(folder)
    file,kept:=documents_save_restart(s,folder)
    if !kept {
        notify(s,"The documents could not be kept: the editor goes on")
        return false
    }
    // The new editor reads them as this one leaves them.
    preferences_save(s)
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,exe,"--project",s.project_root,"--documents",file)
    for arg in s.args {append(&command,arg)}
    append(&command,..extra)
    reopen:=live_reopen_pass(s,extra,&command)
    if st:=collab_state(s);!reopen && len(extra)==1 && extra[0]=="--built" &&
       st!=nil && st.role==.Host && (len(st.live.pending)>0 || len(st.live.accepted)>0) {
        notify(s,"Cannot preserve the live proposals. The editor will stay open.")
        return false
    }
    turn:=gpu_turn_pass(s,&command)
    process,error:=subprocess.detached({command=command[:],stdin=os.stdin,stdout=os.stdout,stderr=os.stderr},turn)
    if error!=nil {
        log.errorf("%s could not be started: %v",exe,error)
        notify(s,"The built editor could not be started")
        return false
    }
    session_record_follow(s,process.pid)
    gpu_turn_handed(s,process.pid)
    if reopen {
        if st:=collab_state(s);st.build_pending {live_activation_end(s,st,"")}
        collab_destroy(s,.Restart)
    }
    log.infof("restarting with %s",exe)
    s.quit=true
    return true
}

// The Ids of the selected entities, as --select takes them.
@(private)
selected_ids :: proc(s:^Session) -> string {
    w:=edited_world(s)
    b:=strings.builder_make(context.temp_allocator)
    for e in s.selection.entities {
        id,_:=entity_get(w,e,core.Id)
        if id.value==0 {continue}
        if strings.builder_len(b)>0 {strings.write_byte(&b,',')}
        buffer:[16]u8
        strings.write_string(&b,base.entity_id_format(id.value,buffer[:]))
    }
    return strings.to_string(b)
}

// Selects the entities whose Ids a list names.
@(private)
select_ids :: proc(s:^Session,text:string) {
    es:=core.world_entities(edited_world(s))
    picked:=make([dynamic]core.Entity,context.temp_allocator)
    rest:=text
    for part in strings.split_iterator(&rest,",") {
        id,ok:=base.entity_id_parse(strings.trim_space(part))
        if e:=core.entity_of(es,id);ok && e!=core.NONE {append(&picked,e)}
    }
    history.selection_set(s.selection,picked[:])
}

@(private)
session_init :: proc(s:^Session,app:^host.App,edit_world,editor_world:rawptr) -> bool {
    s.app,s.info=app,app.info
    s.edit_world,s.editor_world=edit_world,editor_world
    s.id_state=platform.clock_ns()~0x6d697261695f6964
    if !session_bind(s) {return false}
    viewport_init(s.viewport)
    if !gui_init(s.gui,app) {return false}
    history.edits_rebase(s.edits,edited_world(s))
    document_session_reset(s)
    documents_ensure(s)
    return true
}

// The storages of the editor the session reaches, where the Editor_World holds them.
@(private)
session_bind :: proc(s:^Session) -> bool {
    ref:=core.world_ref(s.editor_world,s.info,.Editor)
    s.selection=core.world_storage_of(ref,history.Selection)
    s.edits=core.world_storage_of(ref,history.Edits)
    s.document=core.world_storage_of(ref,Document)
    s.viewport=core.world_storage_of(ref,Viewport)
    s.gui=core.world_storage_of(ref,Editor_Ui)
    s.console=core.world_storage_of(ref,Console)
    s.build=core.world_storage_of(ref,Build_State)
    s.outliner=core.world_storage_of(ref,Outliner)
    s.inspector=core.world_storage_of(ref,Inspector)
    s.content=core.world_storage_of(ref,Content)
    s.materials=core.world_storage_of(ref,Materials)
    s.thumbnails=core.world_storage_of(ref,Thumbnails)
    s.graphics=core.world_storage_of(ref,Graphics)
    s.preferences=core.world_storage_of(ref,Preferences)
    s.importer=core.world_storage_of(ref,Importer)
    s.finder=core.world_storage_of(ref,Finder)
    s.ai=core.world_storage_of(ref,Ai)
    s.play_players=core.world_storage_of(ref,Play_Players)
    s.play_history=core.world_storage_of(ref,Play_History)
    s.processes=core.world_storage_of(ref,Player_Processes)
    s.view_modes=core.world_storage_of(ref,View_Modes)
    s.panels=core.world_storage_of(ref,Project_Panels)
    s.kai=core.world_storage_of(ref,Kai)
    s.kai_authorship=core.world_storage_of(ref,Kai_Authorship)
    s.projects=core.world_storage_of(ref,Projects)
    s.api=core.world_storage_of(ref,Api)
    s.profiler=core.world_storage_of(ref,Live_Profiler)
    return !(s.profiler==nil || s.selection==nil || s.edits==nil || s.document==nil || s.viewport==nil || s.gui==nil || s.console==nil || s.build==nil || s.outliner==nil || s.inspector==nil || s.content==nil || s.materials==nil || s.thumbnails==nil || s.graphics==nil || s.preferences==nil || s.importer==nil || s.finder==nil || s.ai==nil || s.play_players==nil || s.play_history==nil || s.processes==nil || s.view_modes==nil || s.panels==nil || s.kai==nil || s.kai_authorship==nil || s.projects==nil)
}

// What Session holds that core.value_free cannot free: the arenas of the
// captures and the block of the settings dialog, whose names and values point
// into it. Runs as well after session_destroy.
session_free :: proc(s:^Session) {
    profiles_destroy(s)
    settings_engine_free(s)
    libraries_free(s.libraries)
    s.libraries=nil
    core.value_free(s,type_info_of(Session))
}

@(private)
session_destroy :: proc(s:^Session) {
    gpu_watch_end(s)
    profiles_destroy(s)
    asset_documents_free(s)
    documents_free(s)
    play_plugin_stop(s)
    player_launch_stop(s)
    player_processes_close(s)
    build_cancel(s)
    import_end(s)
    projects_cancel(s)
    plugins_git_free(s)
    kai_close(s)
    ai_destroy(s)
    thumbnails_destroy(s)
    editor_ui_free(s.gui)
    document_previous_free(s.document)
    history.edits_free(s.edits)
    delete(s.edit_selection.entities)
    s.edit_selection={}
    delete(s.copied)
    s.copied=nil
    author.recipes_free(s.recipes)
    s.recipes=nil
    console_destroy(s.console)
    settings_engine_free(s)
    delete(s.settings_machine)
    s.settings_machine=""
    if s.store_box!=nil {
        store.close(s.store_box)
        free(s.store_box)
        s.store_box=nil
        s.store={}
    } else if s.store.root!="" {
        store.close(&s.store)
        s.store={}
    }
    delete(s.project_root);delete(s.engine_root);delete(s.program);delete(s.engine_stamp);delete(s.library_stamp);delete(s.assets_root);delete(s.capture);delete(s.gpu_lost_before);delete(s.start_documents);delete(s.start_select)
    for arg in s.args {delete(arg)}
    delete(s.args)
    s.project_root,s.engine_root,s.program,s.assets_root,s.capture,s.gpu_lost_before,s.args="","","","","","",{}
    s.start_documents,s.start_select="",""
}

@(private)
options_read :: proc(args:[]string) -> (o:Options,ok:bool) {
    for i:=0;i<len(args);i+=1 {
        value :: proc(args:[]string,i:^int) -> (string,bool) {
            if i^+1>=len(args) {return "",false}
            i^+=1
            return args[i^],true
        }
        number :: proc(args:[]string,i:^int) -> (n:int,ok:bool) {
            text:=value(args,i) or_return
            n=strconv.parse_int(text,10) or_return
            return n,n>0
        }
        switch args[i] {
        case "--project":    o.project=value(args,&i) or_return
        case "--scene":      o.scene=value(args,&i) or_return
        case "--engine":     o.engine=value(args,&i) or_return
        case "--store":      o.store=value(args,&i) or_return
        case "--capture":    o.capture=value(args,&i) or_return
        case "--documents":  o.documents=value(args,&i) or_return
        case "--gpu-lost":   o.gpu_lost=value(args,&i) or_return
        case "--gpu-turn":
            text:=value(args,&i) or_return
            handle,parsed:=strconv.parse_u64(text,10)
            if !parsed || handle==0 {return o,false}
            o.gpu_turn=uintptr(handle)
        case "--built":      o.built=true
        case "--resume-live":
            text:=value(args,&i) or_return
            if !live_reopen_read(&o.reopen,text) {return o,false}
        case "--view":       o.view=value(args,&i) or_return
        case "--select":     o.select=value(args,&i) or_return
        case "--frames":     o.frames=number(args,&i) or_return
        case "--width":      o.width=number(args,&i) or_return
        case "--height":     o.height=number(args,&i) or_return
        case "--density":
            text:=value(args,&i) or_return
            density,parsed:=strconv.parse_f32(text)
            if !parsed || !(density>=0.5 && density<=4) {return o,false}
            o.density=density
        case "--headless":   o.headless=true
        case "--hidden":     o.hidden=true
        case "--preferences": o.preferences=true
        case "--native-resolution":
            if o.render_scale!=0 && o.render_scale!=100 {return o,false}
            o.render_scale=100
        case "--render-scale":
            scale:=number(args,&i) or_return
            if scale<25 || scale>100 || o.render_scale!=0 && o.render_scale!=scale {return o,false}
            o.render_scale=scale
        case "--no-gpu":     o.no_gpu=true
        case "--validation": o.validation=true
        case "--api-port":
            text:=value(args,&i) or_return
            port,parsed:=strconv.parse_int(text,10)
            if !parsed || port<0 || port>65535 {return o,false}
            if port==0 {o.api_port_any=true} else {o.api_port=port}
        case "--no-api":     o.no_api=true
        case "--check-api":  o.check_api,o.headless,o.no_gpu,o.no_api=true,true,true,true
        case "--name":       o.name=value(args,&i) or_return
        case "--launcher":   o.launcher=true
        case "--play-only":  o.launcher,o.play_only=true,true
        case "--from-launcher": o.from_launcher=true
        case "--join":       o.join=value(args,&i) or_return
        case "--share":
            o.share=-1
            if i+1<len(args) {
                if port,numeric:=strconv.parse_int(args[i+1],10);numeric && port>0 && port<65536 {
                    o.share=port
                    i+=1
                }
            }
        case:                return o,false
        }
    }
    if !o.headless && (o.no_gpu || o.density>0 || o.render_scale>0) {return o,false}
    if o.reopen.device!={} {
        if !o.built || o.documents=="" || o.join!="" || o.share!=0 || o.gpu_lost!="" {return o,false}
        o.share=int(o.reopen.port)
    }
    return o,true
}

// The arguments a restart gives the new editor again: those that are not
// about the scene, the project or the frames to run.
@(private)
options_passed :: proc(args:[]string) -> []string {
    kept:=make([dynamic]string,context.temp_allocator)
    for i:=0;i<len(args);i+=1 {
        switch args[i] {
        case "--validation","--no-api","--headless","--no-gpu","--hidden","--preferences","--native-resolution","--play-only": append(&kept,args[i])
        case "--engine","--width","--height","--density","--api-port","--name","--store","--render-scale":
            if i+1<len(args) {append(&kept,args[i],args[i+1])}
            i+=1
        case "--project","--scene","--documents","--gpu-lost","--gpu-turn","--view","--select","--frames","--capture","--join","--resume-live":
            i+=1
        }
    }
    return kept[:]
}

