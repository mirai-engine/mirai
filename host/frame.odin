package host

import "base:runtime"
import "core:c"
import "core:fmt"
import "core:log"
import "core:math"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:time"
import audio "mirai:audio"
import "mirai:core"
import "mirai:platform"
import "mirai:project"
import render "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/jobs"
import "mirai:ui"
import stbi "vendor:stb/image"

// A frame of the application:
//
//   app_frame_begin          platform events, resize, watches of assets and shaders
//   app_game_frame           the game loop of a world: input, fixed ticks, frame, late, ui, render
//   app_editor_frame         the editor loop of a world and the Editor_World
//   app_frame_end            mixer, the draw of the frame, pacing
//
// app_frame does the three for the player's world. What libraries add to a
// frame (layers, panels, lines, the camera) lasts for that frame.

FRAME_LAYER_CAPACITY :: 16
FRAME_PANEL_CAPACITY :: 1024
FRAME_DEBUG_CAPACITY :: 8
// Room made once for the instances of a frame; there may be more, and the list grows.
FRAME_INSTANCE_RESERVE :: 256
FRAME_UI_TEXTURE_CAPACITY :: 32
FRAME_EFFECT_VIEW_CAPACITY :: 16
FRAME_TEXTURE_WRITES :: 16
TEXTURE_VIEW_CAPACITY :: 8

CAMERA_DEFAULT :: render.Camera{position={0,2,6},forward={0,-1,-6},up={0,1,0},fov_y=60,near=0.1}

ALL_PHASES :: core.Phases{.Input,.Fixed,.Frame,.Late,.Ui,.Render}

// What libraries add to a frame of the application, which draws it and
// starts the next one without it. A function that adds to the frame
// receives it by itself.
Frame_Extras :: struct {
    layers:[FRAME_LAYER_CAPACITY]render.Ui_Layer,
    layer_count:int,
    panels:[FRAME_PANEL_CAPACITY]render.World_Panel,
    panel_count:int,
    debug:[FRAME_DEBUG_CAPACITY]render.Debug_Lines,
    debug_count:int,
    instances:[dynamic]render.Instance_Desc, // no limit: every animated actor may add skinned copies
    ui_textures:[FRAME_UI_TEXTURE_CAPACITY]render.Ui_Texture_Draw,
    ui_texture_count:int,
    effect_views:[FRAME_EFFECT_VIEW_CAPACITY]render.Effect_View,
    effect_view_count:int,
    probes:[render.DEPTH_PROBE_CAPACITY]render.Depth_Probe,
    probe_count:int,
    texture_views:[TEXTURE_VIEW_CAPACITY]render.Frame_View, // the views this frame draws into a texture
    texture_view_count:int,
    texture_writes:[FRAME_TEXTURE_WRITES]render.Texture_Write, // rows of dynamic textures this frame writes
    texture_write_count:int,
    dropped:u64, // what did not fit in its frame and was not drawn, since the application started
}

// The atlas the renderer holds: that of the font all the UI contexts of the
// application borrow, at a revision.
@(private)
Font_Key :: struct {
    revision:u32,
    valid:bool,
}

@(private)
app_gpu_create :: proc(app:^App,desc:App_Desc) -> (App_Error,string) {
    p:=app.platform
    source:=platform.surface_source(p)
    app.density=platform.input_frame(p).window.density
    app.pixel_density=platform.input_frame(p).window.pixel_density
    app.drawable={i32(max(source.width,1)),i32(max(source.height,1))}
    // Compiled once, the pipelines of a project are read back from its user
    // folder: building them all again takes the GPU driver many seconds.
    pipelines:=os.get_env(project.PIPELINES_PATH_ENV,context.temp_allocator)
    if pipelines=="" {pipelines=desc.pipeline_cache}
    if pipelines=="" {
        if folder:=project.user_folder(app.root,context.temp_allocator);folder!="" {
            pipelines,_=filepath.join({folder,project.PIPELINES_FILE},context.temp_allocator)
        }
    }
    app_gpu_late_take(app,desc.gpu_late_record)
    surface:rhi.Surface_Desc
    if desc.window {
        surface={
            vulkan_create=source.vulkan_create,vulkan_user=source.vulkan_user,metal_layer=source.metal_layer,
            width=u32(app.drawable.x),height=u32(app.drawable.y),vsync=desc.vsync,
        }
    }
    device,device_error:=rhi.device_create({
        app_name="Mirai",validation=desc.gpu_validation,allow_hardware_ray_tracing=true,
        vulkan_instance_extensions=platform.vulkan_instance_extensions(p),
        upload_bytes_per_frame=32<<20,allocator=app.allocator,
        on_message=desc.gpu_message!=nil?desc.gpu_message:rhi.message_print,
        loader_lock=desc.gpu_loader_lock,
        pipeline_cache_path=pipelines,
        late_record=desc.gpu_late_record,
        surface=surface,
    })
    if device==nil {
        return .Device_Failed,fmt.tprintf("GPU device: %s",device_error)
    }
    app.device=device
    renderer,allocation_error:=new(render.Renderer,app.allocator)
    if allocation_error!=nil {return .Out_Of_Memory,"out of memory for the renderer"}
    app.renderer=renderer
    generation:render.Shader_Assets
    shaders,opened:=app_shaders_open(app,desc,&generation)
    if !opened {
        app.renderer=nil
        free(renderer,app.allocator)
        return .Out_Of_Memory,"out of memory for the shaders"
    }
    wait:=Pipelines_Wait{app=app,started=platform.clock_ns(),chrome=desc.window_desc.chrome,cancel=desc.on_pipelines_cancel,cancel_user=desc.on_pipelines_cancel_user}
    initialized:=render.renderer_init(renderer,{
        device=device,width=u32(app.drawable.x),height=u32(app.drawable.y),
        settings=desc.render_settings,allocator=app.allocator,shaders=shaders,
        // The pages of streamed meshes decode in the jobs of the app, from this thread, its owner.
        jobs=&app.jobs if jobs.worker_count(&app.jobs)>0 else nil,
        // A window or a surface shows each frame to someone, who would see one
        // wait for the driver; without them, what a frame draws does not depend on that time.
        pipeline_thread=desc.window || desc.shown,
        // Zeroed until a recording or a request reserves its rings: it records nothing until then.
        profile=&app.profiler.profile,
        on_pipelines=pipelines_wait_report if desc.window else pipelines_log_report,on_pipelines_user=&wait,
        later=desc.render_later,ui_only=desc.render_ui_only,
        pipeline_keys=pipeline_keys_read(app) if !desc.render_ui_only else nil,
    })
    pipelines_wait_end(&wait)
    if !initialized {
        return .Renderer_Failed,fmt.tprintf("renderer: %s",renderer.error)
    }
    rhi.device_pipelines_keep(device)
    render.renderer_resize(renderer,u32(app.drawable.x),u32(app.drawable.y),app.density,app.pixel_density)
    app.camera=CAMERA_DEFAULT
    return .None,""
}

@(private)
app_gpu_destroy :: proc(app:^App) {
    app_shaders_close(app)
    if app.renderer!=nil {
        if app.renderer.device!=nil && !app.renderer.ui_only {pipeline_keys_write(app)}
        if app.renderer.device!=nil {render.renderer_destroy(app.renderer)}
        free(app.renderer,app.allocator)
        app.renderer=nil
    }
    if app.device!=nil {
        rhi.device_destroy(app.device)
        app.device=nil
    }
}

// Gives an application made without a window the one window describes, from
// the next frame on: its device presents to it, its frames last what the
// clock says at the pace of the display and its mixer plays on the output of
// the system. The worlds and what the GPU holds stay. On an error it goes on
// without a window, as it was.
app_window_open :: proc(app:^App,window:platform.Window_Desc) -> App_Error {
    p:=app.platform
    if p==nil || !p.headless {return .None}
    if platform.window_attach(p,window,gamepads=true)!=.None {return .Platform_Failed}
    if app.device!=nil {
        source:=platform.surface_source(p)
        surface:=rhi.Surface_Desc{vulkan_create=source.vulkan_create,vulkan_user=source.vulkan_user,metal_layer=source.metal_layer,width=source.width,height=source.height,vsync=true}
        if !rhi.swapchain_attach(app.device,surface) {
            log.errorf("GPU device: %s",rhi.device_error(app.device))
            platform.window_detach(p)
            return .Device_Failed
        }
    }
    if app.renderer!=nil {render.renderer_pipelines_async(app.renderer)}
    app.window=window
    app.paced=true
    p.fixed_dt=0
    platform.set_pacing(p,{limit=platform.FRAME_PACING_DEFAULT.limit,vsync=true})
    if app.mixer!=nil && platform.audio_device_is_open(p) {
        platform.audio_device_close(p)
        if platform.audio_device_open(p,app.mixer)!=.None {log.warn("the window opened without sound: the audio output of the system could not open")}
    }
    return .None
}

// Ends the player at the end of this frame with code as its exit status; the
// first library that asks decides it.
app_exit :: proc(app:^App,code:int) {
    if app.quit {return}
    app.quit,app.exit_code=true,code
}

// What a script of the player adds to the input of the UI of a frame, once the
// frame has built it from the devices.
Frame_Script :: struct {
    input:core.Input,
    pointer:[2]f32,
    points:bool, // pointer is a place of the script
    clocked:^Player_Script, // paced headless runs can simulate several script steps per frame
    at:int,
}

// The player's frame, with the phases of the game loop it runs. False once
// the application was asked to end.
app_frame :: proc(app:^App,phases:=ALL_PHASES,script:^Frame_Script=nil,wait_geometry:=false) -> bool {
    context.allocator=app.allocator
    if !app_frame_begin(app) {
        profile_frame_close(app)
        return false
    }
    if script!=nil {
        player_script_ui(&app.ui_input,script.input,script.pointer,script.points)
        if script.points {ui_input_camera(&app.ui_input,app.camera,app_scene_points(app))}
    }
    if app.world!=nil {
        blocked:=app.game_input_blocked
        step:=app.opening!=nil && player_opening_step(app)
        app_game_frame(app,app.world,phases,step=step,script=script)
        if app.opening!=nil {
            app.game_input_blocked=blocked
            player_opening_draw(app)
        }
    }
    // Extraction can add generated meshes. Finish them before the first
    // counted image without replaying the tick, input or render extensions.
    if r:=app.renderer;wait_geometry && render.renderer_geometry_needs_drain(r) {
        if !render.renderer_commit_geometry(r) || render.renderer_geometry_pending(r) {
            problem:=r.error if r.error!="" else "required mesh uploads are still pending"
            fmt.eprintfln("mirai: could not finish opening geometry: %s",problem)
            app_exit(app,PLAYER_FAILED)
            profile_frame_close(app)
            return false
        }
    }
    app_frame_end(app)
    return !app.quit
}

// Events of the platform and what follows the window. False once the application was asked to end.
app_frame_begin :: proc(app:^App) -> bool {
    app.counted={sync.atomic_load(&app.counter.count),sync.atomic_load(&app.counter.bytes)}
    profile_frame_open(app)
    started:=time.tick_now()
    app.stats.platform_ms=0
    zone:=profile_part(app,"platform")
    platform.frame_begin(app.platform)
    frame:=platform.input_frame(app.platform)
    app.ui_input=ui_input_from_platform(frame)
    app.cursor.discard_mouse=false
    if app.world!=nil && !app.platform.headless {player_mouse_begin(app,frame)}
    app.seconds+=f64(frame.dt)
    polled:=time.tick_now()
    app.stats.platform_ms=f32(time.duration_milliseconds(time.tick_diff(started,polled)))
    base.profile_end(zone)
    zone=profile_part(app,"watch")
    defer base.profile_end(zone)
    app_resize(app,frame.window)
    app_assets_watch(app,frame.dt)
    app_assets_mark(app)
    app_textures_stream(app)
    app_assets_releases_step(app)
    app_content_adopt(app)
    app_ui_fonts_apply(app)
    // The faces the contexts asked for, between their frames: text at those sizes is drawn sharp.
    if app.ui_font.ready {_=ui.font_faces_add(&app.ui_font)}
    app_shaders_watch(app)
    ui_input_camera(&app.ui_input,app.camera,app_scene_points(app))
    app.played_count=0
    app.building=0
    app.first_view={}
    app.stats.watch_ms=f32(time.duration_milliseconds(time.tick_since(polled)))
    if frame.window.close_requested {app.quit=true}
    return !app.quit
}

@(private)
game_clock_speed :: proc(world:core.World_Ref,frame:^core.Frame_Time) -> f64 {
    speed:=max(1+f64(frame.dilation),0)
    if clock:=core.world_storage_read_of(core.world_read(world),core.Clock);clock.ptr!=nil {
        speed=clock.paused?0:speed*f64(clock.scale)
    }
    return speed
}

// The loop of the game for one world: its input phase, the fixed ticks that
// the time of the frame completes, and the phases of the frame. The time of
// the frame counts faster or slower by Frame_Time.dilation and by the
// core.Clock the game asked for (none while paused); step runs one
// tick whatever the frame lasted, for a world that advances only when asked;
// a dt of zero or more is how long the frame lasts instead of what the
// platform measured, for a world recorded at a fixed rate. record keeps what
// the frame gave the world; replay gives it what a recorded frame did, in
// place of the platform and the clock, with the content it had loaded, and
// the frame runs the same again.
// The editor leaves Render out of a world it also runs its own loop on.
app_game_frame :: proc(app:^App,world:rawptr,phases:=ALL_PHASES,step:=false,dt:=f64(-1),record:^Frame_Record=nil,replay:^Frame_Record=nil,gamepads:^Gamepad_Sources=nil,rollback:^Rollback_Check=nil,script:^Frame_Script=nil) {
    started:=time.tick_now()
    defer app.stats.game_ms=f32(time.duration_milliseconds(time.tick_since(started)))
    zone:=profile_part(app,"game",.Game)
    defer base.profile_end(zone)
    app.profiler.memory_world=world
    // An explicit step has in its tick the content it asks for, and what others asked for before it: its ticks
    // do not depend on how long a job takes. A frame that plays again follows what it did.
    if replay!=nil?replay.stepped:step {app.content_policy=.Sync_Simulation}
    defer app.content_policy=.Async
    if app.content_policy==.Sync_Simulation && replay==nil {_=content_barrier(app,ahead=false)}
    loop:=core.Loop.Game
    frame:=platform.input_frame(app.platform)
    ref:=app_world_ref(app,world)
    t,f:=core.world_storage_of(ref,core.Time),core.world_storage_of(ref,core.Frame_Time)
    if t==nil || f==nil {return}
    if frame.events_dropped>0 || frame.text_dropped>0 {
        core.report(app_world_storage(app,world,core.Problems),core.NONE,"input.events","%d input events and %d characters of text of a frame were lost: more arrived in one frame than the platform lists (Platform_Desc.event_capacity, 256 by default, and %d characters); the keys and the mouse kept their state. Raise event_capacity, or inject fewer events in one frame",frame.events_dropped,frame.text_dropped,platform.TEXT_CAPACITY)
    }
    speed:=game_clock_speed(ref,f)
    shown:=core.world_storage_of(ref,core.Frame_Input)
    // The editor renders its local Play in the editor loop after the game loop.
    waiting:=shown!=nil && !shown.view_ready && app.renderer!=nil && app.renderer.pipelines_async &&
        (.Render in phases ? app.info.loops[loop][.Render]!=nil :
            .Ui in phases && !app.game_input_blocked && app.info.loops[.Editor][.Render]!=nil)
    if (replay!=nil?replay.frame_input.awaiting_view:waiting) && !step && local_clock(ref) {speed=0}
    lasted:=dt>=0?dt:f64(frame.dt)
    tick:=f64(app.tick_dt)
    due,dropped:int
    if replay!=nil {
        lasted,f.accumulator,f.lag,due=replay.dt,replay.accumulator,replay.lag,replay.ticks
    } else {
        if step {f.accumulator=tick} else {f.accumulator+=lasted*speed}
        due=int(f.accumulator/tick)
        if due>app.max_ticks {
            dropped=due-app.max_ticks
            f.accumulator-=f64(dropped)*tick
            due,f.lag=app.max_ticks,0
        } else if step {f.lag=0} else {due=speed>0?ticks_steady(f,tick,lasted*speed):0}
    }
    if c:=app.content;c!=nil && replay!=nil {c.replay=replay.content}
    defer if c:=app.content;c!=nil {c.replay=nil}
    if record!=nil {record.content=content_generation(app)}
    tick_input:core.Input
    devices:=app.script_devices
    app.script_devices=false
    if input:=shown;input!=nil {
        input.preparing=false
        if replay!=nil {input.input=replay.frame_input} else {
            input.input=input_from_platform(frame^,app.game_input_blocked,gamepads,app.cursor.discard_mouse)
            core.input_join(&input.input,app.script_frame_input)
            if devices {input_devices_take(&input.input,app.script_frame_input)}
            input.keys_down-=app.game_input_excluded
            input.keys_pressed-=app.game_input_excluded
            input.keys_released-=app.game_input_excluded
            input.window_size={f32(frame.window.size.x),f32(frame.window.size.y)}
            input.awaiting_view=waiting
        }
    }
    if replay==nil {app.script_frame_input={}}
    if due>0 && replay==nil {
        tick_input=input_from_platform(platform.input_tick_take(app.platform),app.game_input_blocked,gamepads,app.cursor.discard_mouse)
        if app.has_script_input {
            core.input_join(&tick_input,app.script_input)
            if devices {input_devices_take(&tick_input,app.script_input)}
            app.has_script_input=false
        }
    }
    input:=core.world_storage_of(ref,core.Input)
    // The input phase sees the input of the first tick of the frame; a frame without ticks keeps what is held, without its edges.
    if input!=nil && replay!=nil {input^=replay.input} else if input!=nil {
        if due>0 {input^=tick_input} else {
            if app.game_input_blocked {
                held,device:=input.gamepads,input.device
                input^={mouse_position=input.mouse_position,pressure=1}
                if gamepads!=nil {
                    input.gamepads=held
                    if device.gamepad {input.device=device}
                }
            } else if app.cursor.discard_mouse {
                input.mouse_down,input.pressure,input.eraser={},1,false
            }
            input_settle(input)
        }
        input.keys_down-=app.game_input_excluded
        input.keys_pressed-=app.game_input_excluded
        input.keys_released-=app.game_input_excluded
        input.window_size={f32(frame.window.size.x),f32(frame.window.size.y)}
    }
    t.playing,f.dt=true,f32(lasted)
    if app.played_count<len(app.played) {app.played[app.played_count]={world,phases};app.played_count+=1}
    run_phase(app,loop,.Input,phases,world,nil)
    // Scene requests can replace the world during Input. Replay and rollback use the
    // decision sampled here, even if the driver has since finished compiling.
    if shown!=nil {
        // A new root can start waiting during Input, after the clock has advanced.
        if !waiting && shown.awaiting_view && replay==nil && !step && local_clock(ref) {
            due,dropped,speed,f.accumulator,f.lag=0,0,0,0,0
        }
        if input!=nil && replay==nil {input.awaiting_view=shown.awaiting_view}
        if record!=nil {record.frame_input=shown.input}
        if shown.awaiting_view && due==0 && replay==nil {
            _=platform.input_tick_take(app.platform)
            app.has_script_input=false
        }
    }
    if at:=world_slot_of(app,world);due>0 && at>=0 && app.worlds[at].replaced {
        _=world_prepare(app,world)
        if record!=nil {record.content=content_generation(app)}
    }
    app.stats.ticks_dropped+=u64(dropped)
    // A paused frame leaves the counts of the frames that ran, so they hold after it.
    if due>0 || speed>0 {
        for i:=core.TICK_HISTORY-1;i>0;i-=1 {f.ran[i]=f.ran[i-1]+i32(due)}
        f.ran[0]=i32(due)
        f.seen=min(f.seen+1,core.TICK_HISTORY)
        for &typical,i in f.typical {typical=clamp(typical,f.ran[i]-1,f.ran[i])}
    }
    stepped:=replay!=nil?replay.stepped:step
    if record!=nil {
        record.stepped=stepped
        record.dt,record.accumulator,record.lag,record.ticks=lasted,f.accumulator,f.lag,due
        if input!=nil {record.input=input^}
    }
    for n in 0..<due {
        if n>0 && input!=nil {
            next:=core.world_storage_of(ref,core.Input)
            input_settle(next)
            if script!=nil && script.clocked!=nil {
                player_script_next(script,next,n)
                next.keys_down-=app.game_input_excluded
                next.keys_pressed-=app.game_input_excluded
                next.keys_released-=app.game_input_excluded
            }
        }
        t.dt=app.tick_dt
        if rollback!=nil && !rollback.failed && .Fixed in phases {
            if check:=core.world_storage_of(ref,core.Sync_Check);check!=nil {check.on=true}
            index:=int(rollback.checked%len(rollback.block))
            rollback.block[index].content=content_generation(app)
            core.prediction_boundary(ref,rollback.block[index].entry)
            rollback.failed=!core.prediction_save(&rollback.history,index,ref)
        }
        run_phase(app,loop,.Fixed,phases,world,nil)
        f.accumulator-=tick
        // A snapshot taken during the tick must see this write on restore.
        core.time_advance(core.world_storage_of(ref,core.Time))
        if rollback!=nil && !rollback.failed && .Fixed in phases {
            rollback_compare(app,world,rollback,t.tick)
        }
        app.stats.ticks+=1
    }
    // A manual step shows the tick it just ran. UI redraws between steps keep that sample.
    if stepped {f.alpha=1}
    else if phases!={.Ui} {f.alpha=f32(clamp((f.accumulator-f.lag)/tick,0,1))}
    for phase in ([3]core.Phase{.Frame,.Late,.Ui}) {run_phase(app,loop,phase,phases,world,nil)}
    if .Render in phases {extract_part(app,&zone)}
    run_phase(app,loop,.Render,phases,world,nil)
    if app.info.events_age!=nil {app.info.events_age(world,due>0)}
}

// How far before or after its time, in ticks, a tick may run to keep the count of ticks per frame
// steady: frames that last a tick, give or take the jitter of the clock, run one each.
TICK_JITTER_FIX :: 0.5

// The ticks a frame that added step to the accumulator runs: those it completes, unless the last
// frames ran a steady count and the accumulator is within TICK_JITTER_FIX of a tick of keeping it.
// Frame_Time.lag becomes how far the shown time trails the accumulator, so the shown time moves
// at the typical rate and stays between the last two ticks. From Godot's MainTimerSync
// advance_core, advance_checked and get_average_physics_steps (main/main_timer_sync.cpp, MIT).
@(private)
ticks_steady :: proc "contextless" (f:^core.Frame_Time,tick,step:f64) -> int {
    exact:=f.accumulator/tick
    due:=int(math.floor(exact))
    // The counts that keep the ticks of the last 1 to seen frames typical.
    low,high:=0,max(int)
    for i in 0..<int(f.seen) {
        left:=int(f.typical[i])-(i>0?int(f.ran[i-1]):0)
        if left>high || left+1<low {break}
        low,high=max(low,left),min(high,left+1)
    }
    if due<low {due=min(low,int(math.floor(exact+TICK_JITTER_FIX)))}
    else if due>high {due=max(high,int(math.floor(exact-TICK_JITTER_FIX)))}
    due=max(due,0)

    owed:=step+f.lag
    base:=owed-(f.accumulator-f64(due)*tick) // the shown step that leaves the shown time on the last tick
    shown:=owed
    // The ticks per frame the typical counts allow, while they agree over more than 3 frames.
    least,most:=f64(f.typical[0]),f64(f.typical[0])+1
    agree:=int(f.seen)
    for i in 1..<int(f.seen) {
        lower:=f64(f.typical[i])/f64(i+1)
        if lower>most {agree=i;break}
        least=max(least,lower)
        upper:=(f64(f.typical[i])+1)/f64(i+1)
        if upper<least {agree=i;break}
        most=min(most,upper)
    }
    if agree>3 {shown=clamp(shown,least*tick,most*tick)}
    shown=clamp(shown,owed-TICK_JITTER_FIX*tick,owed+TICK_JITTER_FIX*tick)
    shown=max(clamp(shown,base,base+tick),step/8)
    if over:=shown-base;over>tick {due+=int(over/tick)}
    f.lag=owed-shown
    return due
}

// A fixed tick of a world that already ran, again, from inside the phase that
// runs: a correction of the network replays the ticks after an older copy.
// content is the generation the tick saw when it ran (content_generation): it
// finds pending a first load a job made after, as a frame played again does.
// The clock advances as after any tick and the frame goes on in its phase.
app_tick_replay :: proc(app:^App,world:rawptr,content:u32) {
    seen:Maybe(u32)
    if c:=app.content;c!=nil {seen,c.replay=c.replay,content}
    defer if c:=app.content;c!=nil {c.replay=seen}
    ref:=app_world_ref(app,world)
    f,t:=core.world_storage_of(ref,core.Frame_Time),core.world_storage_of(ref,core.Time)
    // A problem the tick reports again does not count again.
    problems:=app_world_storage(app,world,core.Problems)
    if problems!=nil {problems.resimulating=t!=nil && t.resimulating}
    running:=f!=nil?f.phase:core.Phase.Fixed
    run_phase(app,.Game,.Fixed,ALL_PHASES,world,nil)
    if problems!=nil {problems.resimulating=false}
    if f!=nil {f.phase=running}
    if t!=nil {core.time_advance(t)}
}

// The loop of the editor for one world: every phase once, the fixed one with
// dt 0. A world the game loop also runs (played) keeps its time and its
// input, and its fixed phase is the game's alone.
app_editor_frame :: proc(app:^App,world,editor:rawptr,played:=false) {
    started:=time.tick_now()
    defer app.stats.editor_ms=f32(time.duration_milliseconds(time.tick_since(started)))
    zone:=profile_part(app,"editor",.Editor)
    if !played && app.profiler.memory_world==nil {app.profiler.memory_world=world}
    defer base.profile_end(zone)
    loop:=core.Loop.Editor
    if played {
        // A function of both loops already ran in the phases the game ran this frame: again, it
        // would see its own work as a change (a source that moved by nothing) and the frame would
        // not repeat when the game replays its record. Render is the editor's alone.
        ran:core.Phases
        for played in app.played[:app.played_count] {if played.world==world {ran+=played.phases}}
        for phase in core.Phase {
            if phase==.Render {extract_part(app,&zone)}
            switch {
            case phase==.Fixed:
            case phase in ran && phase!=.Render: run_editor_only(app,phase,world,editor)
            case: run_phase(app,loop,phase,ALL_PHASES,world,editor)
            }
        }
        return
    }
    frame:=platform.input_frame(app.platform)
    ref:=app_world_ref(app,world)
    if t:=core.world_storage_of(ref,core.Time);t!=nil {t.dt,t.playing=0,false}
    if f:=core.world_storage_of(ref,core.Frame_Time);f!=nil {f.dt,f.alpha=frame.dt,1}
    if input:=core.world_storage_of(ref,core.Input);input!=nil {
        tick:=input_from_platform(platform.input_tick_take(app.platform))
        if app.has_script_input {
            core.input_join(&tick,app.script_input)
            app.has_script_input=false
        }
        input^=tick
    }
    for phase in core.Phase {
        if phase==.Render {extract_part(app,&zone)}
        run_phase(app,loop,phase,ALL_PHASES,world,editor)
    }
    if app.info.events_age!=nil {app.info.events_age(world,true)}
}

// What a world gives the renderer (its Render phase) costs the same in a game
// as in the editor: it is a part of the frame by itself, after that of the loop.
@(private)
extract_part :: proc(app:^App,zone:^base.Profile_Scope) {
    base.profile_end(zone^)
    zone^=profile_part(app,"extract")
}

// The functions of the editor loop in a phase that the game loop does not also call, in order.
@(private)
run_editor_only :: proc(app:^App,phase:core.Phase,world,editor:rawptr) {
    info:=app.info
    if info==nil {return}
    if f:=core.world_storage_of(app_world_ref(app,world),core.Frame_Time);f!=nil {f.phase=phase}
    for index in info.order[.Editor][phase] {
        if index<0 || int(index)>=len(info.steps) {continue}
        step:=info.steps[index]
        if .Game in step.loops || step.call==nil {continue}
        step.call(world,app.shared,editor,app)
    }
}

@(private)
run_phase :: proc(app:^App,loop:core.Loop,phase:core.Phase,phases:core.Phases,world,editor:rawptr) {
    run:=app.info.loops[loop][phase]
    if phase not_in phases || run==nil {return}
    ref:=app_world_ref(app,world)
    if f:=core.world_storage_of(ref,core.Frame_Time);f!=nil {f.phase=phase}
    if phase==.Render {frame_view(app,ref)}
    fixed:base.Profile_Scope
    if loop==.Game && phase==.Fixed {
        fixed=profile_part(app,"fixed",.Simulation)
        if app.load_profile.control_pending && app.played_count==1 {app.load_profile.driven,app.load_profile.colliding=core.NONE,core.NONE}
    }
    run(world,app.shared,editor,app)
    base.profile_end(fixed)
}

// The camera and the time the frame is drawn with: those of the View, the
// Time and the Frame_Time of the World whose render phase runs.
@(private)
frame_view :: proc(app:^App,w:core.World_Ref) {
    app.first_view={}
    if input:=core.world_storage_read_of(core.world_read(w),core.Frame_Input);input.ptr!=nil && input.awaiting_view && !input.view_ready {
        if id:=core.world_storage_read_of(core.world_read(w),core.World_Id);id.ptr!=nil {app.first_view=id.ptr^}
    }
    if view:=core.world_storage_of(w,core.View);view!=nil {app_camera_set(app,camera_from_view(view^),view.cut,view.carried)}
    t,f:=core.world_storage_of(w,core.Time),core.world_storage_of(w,core.Frame_Time)
    if t!=nil && f!=nil {app.time=t.playing?f32(t.seconds)+f.alpha*t.dt:f32(app.seconds)}
}

// A world the window does not show is drawn relative to an origin near its
// own eye, as the window is: the origin follows that of its View before its
// render phase gives the renderer its places. The next frame of the window
// takes it back to its own eye.
@(private)
offscreen_origin :: proc(app:^App,w:core.World_Ref) {
    if view:=core.world_storage_of(w,core.View);view!=nil && app.renderer!=nil {render.renderer_origin_follow(app.renderer,view.position)}
}

@(private)
input_settle :: proc "contextless" (input:^core.Input) {
    input.keys_pressed,input.keys_released={},{}
    input.mouse_pressed,input.mouse_released={},{}
    input.mouse_delta,input.wheel={},{}
    for &pad in input.gamepads {pad.pressed,pad.released={},{}}
}

// Mixer, draw and pacing.
app_frame_end :: proc(app:^App,on_demand:=false) {
    started:=time.tick_now()
    zone:=profile_part(app,"audio")
    if app.mixer!=nil {audio.mixer_update(app.mixer)}
    base.profile_end(zone)
    frame:=platform.input_frame(app.platform)
    zone=profile_part(app,"render")
    profile_gpu_want(app)
    reused:=render.renderer_stats(app.renderer).views_reused if app.renderer!=nil else 0
    drawn:=app_draw(app,frame.window,on_demand && !profile_active(app))
    if app.first_view!={} {
        first_view_drawn(app,drawn,render.renderer_pipelines_pending(app.renderer))
    }
    app_gpu_failure_check(app)
    capacities_frame(app)
    base.profile_end(zone)
    app.extras.layer_count,app.extras.panel_count,app.extras.debug_count=0,0,0
    clear(&app.extras.instances)
    app.extras.ui_texture_count,app.extras.effect_view_count,app.extras.probe_count,app.extras.texture_write_count=0,0,0,0
    app.camera_cut=false
    app.camera_carried={}
    app.inspection={}
    app.view_count=0
    app.extras.texture_view_count=0
    app.stats.frames+=1
    images:=u32(2) if drawn && app.renderer!=nil && render.renderer_stats(app.renderer).generated else 1
    // Counting an overlay by itself would make the FPS label trigger its own frames.
    if app.renderer==nil || drawn && render.renderer_stats(app.renderer).views_reused==reused {
        app.stats.fps_frames+=int(images)
    }
    app.stats.fps_seconds+=f64(frame.dt)
    if app.stats.fps_seconds>=0.5 {
        app.stats.fps=f32(f64(app.stats.fps_frames)/app.stats.fps_seconds)
        app.stats.fps_frames,app.stats.fps_seconds=0,0
    }
    app_cursor_apply(app)
    free_all(context.temp_allocator)
    zone=profile_part(app,"pacing")
    platform.frame_end(app.platform,drawn || app.renderer==nil,images,on_demand)
    base.profile_end(zone)
    app.stats.frame_ms=app.stats.platform_ms+app.stats.watch_ms+app.stats.game_ms+app.stats.editor_ms+f32(time.duration_milliseconds(time.tick_since(started)))
    profile_frame_end(app,drawn)
}

// Input the next tick sees besides that of the platform: keys and buttons
// held, their edges and the movement of the mouse. For an application driven
// by a script or an agent instead of a device. With devices, the pointer, the
// gamepads and the device of input replace those of the window in that frame.
app_input_add :: proc(app:^App,input:core.Input,devices:=false) {
    if !app.has_script_input {app.script_input={}}
    core.input_join(&app.script_input,input)
    core.input_join(&app.script_frame_input,input)
    app.has_script_input=true
    if devices {
        input_devices_take(&app.script_input,input)
        input_devices_take(&app.script_frame_input,input)
        app.script_devices=true
    }
}

@(private)
input_devices_take :: proc "contextless" (target:^core.Input,from:core.Input) {
    target.gamepads=from.gamepads
    target.mouse_position,target.device=from.mouse_position,from.device
}

// UI layout also uses the drawable of a virtual window without a renderer.
@(private)
app_resize :: proc(app:^App,window:platform.Window_Frame) {
    if window.pixel_size.x<=0 || window.pixel_size.y<=0 {return}
    if window.pixel_size==app.drawable && window.density==app.density && window.pixel_density==app.pixel_density {return}
    app.drawable,app.density=window.pixel_size,window.density
    app.pixel_density=window.pixel_density
    if app.ui_font.ready {ui.font_set_density(&app.ui_font,window.density)}
    if app.renderer!=nil {
        render.renderer_resize(app.renderer,u32(window.pixel_size.x),u32(window.pixel_size.y),window.density,window.pixel_density)
    }
}

@(private)
app_draw :: proc(app:^App,window:platform.Window_Frame,on_demand:bool) -> bool {
    r:=app.renderer
    if r==nil {return false}
    // A failed device draws nothing again: its frames would only fail.
    if failure,_:=rhi.device_failure(app.device);failure!=.None {
        app.stats.frames_skipped+=1
        return false
    }
    if window.minimized || window.pixel_size.x<=0 || window.pixel_size.y<=0 {
        app.stats.frames_skipped+=1
        return false
    }
    extras:=&app.extras
    // One player that shares the screen draws in its tile.
    if app.view_count==0 && app.player_tile_count>0 {
        app.views[0]={camera=app.camera,camera_cut=app.camera_cut,rect=app.player_tiles[0]}
        app.view_count=1
    }
    // The camera alone draws only where it is seen.
    if app.view_count==0 && app.scene.z>0 && app.scene.w>0 {
        app.views[0]={camera=app.camera,camera_cut=app.camera_cut,carried=app.camera_carried,inspection=app.inspection,rect=app.scene}
        app.views[0].camera.shift+=app.scene_shift
        app.view_count=1
    }
    started:=time.tick_now()
    // The views of the window and, after them, those drawn into a texture.
    views:[render.VIEW_CAPACITY+TEXTURE_VIEW_CAPACITY]render.Frame_View
    count:=copy(views[:],app.views[:app.view_count])
    count+=copy(views[count:],extras.texture_views[:extras.texture_view_count])
    drawn:=render.renderer_frame(r,{
        camera=app.camera,detail=app.detail,ui=extras.layers[:extras.layer_count],camera_cut=app.camera_cut,carried=app.camera_carried,inspection=app.inspection,time=app.time,
        views=views[:count],
        panels=extras.panels[:extras.panel_count],debug=extras.debug[:extras.debug_count],
        ui_textures=extras.ui_textures[:extras.ui_texture_count],effect_views=extras.effect_views[:extras.effect_view_count],
        probes=extras.probes[:extras.probe_count],texture_writes=extras.texture_writes[:extras.texture_write_count],
        output=app.output,ui_only=app.ui_only,
        // Generated meshes can arrive only after the launch load gives back its budget.
        urgent_geometry=app.first_view!={} || assets_load_urgent(app.assets),
        on_demand=on_demand && !window.resized && !window.focus_gained && !window.exposed && app_pending(app)=={},
        refresh_hz=app.platform.window.refresh_hz if app.platform!=nil else 0,
    })
    app.stats.render_ms=f32(time.duration_milliseconds(time.tick_since(started)))
    if !drawn {
        app.stats.frames_skipped+=1
        return false
    }
    app.stats.frames_drawn+=1
    return true
}

// A screen layer for this frame, drawn over the layers added before it.
extras_ui_layer_add :: proc(extras:^Frame_Extras,layer:render.Ui_Layer) -> bool {
    if extras.layer_count>=len(extras.layers) {
        extras.dropped+=1
        return false
    }
    extras.layers[extras.layer_count]=layer
    extras.layer_count+=1
    return true
}

extras_world_panel_add :: proc(extras:^Frame_Extras,panel:render.World_Panel) -> bool {
    if extras.panel_count>=len(extras.panels) {
        extras.dropped+=1
        return false
    }
    extras.panels[extras.panel_count]=panel
    extras.panel_count+=1
    return true
}

// A world panel drawn into a texture of render.ui_texture_add in this frame.
extras_ui_texture_draw :: proc(extras:^Frame_Extras,draw:render.Ui_Texture_Draw) -> bool {
    if extras.ui_texture_count>=len(extras.ui_textures) {extras.dropped+=1;return false}
    extras.ui_textures[extras.ui_texture_count]=draw
    extras.ui_texture_count+=1
    return true
}

// Rows of a dynamic texture (render.texture_add_dynamic) this frame writes
// before its passes: rows is the first and how many, zero all of them, and
// texels are tightly packed from the top. The texels are read when the frame
// is drawn: keep them until then (the temp allocator lasts). The renderer
// checks the write again and reports a bad one in its error. False without
// room for another write in the frame.
extras_texture_write :: proc(extras:^Frame_Extras,handle:render.Texture_Handle,texels:[]u8,rows:=[2]u32{}) -> bool {
    if handle==0 || len(texels)==0 || extras.texture_write_count>=len(extras.texture_writes) {extras.dropped+=1;return false}
    extras.texture_writes[extras.texture_write_count]={handle,texels,rows}
    extras.texture_write_count+=1
    return true
}

// Draws UI into a texture of render.ui_texture_add in a frame of its own,
// without the scene or the window, and reads it back (RGBA8; the caller
// frees it). Between frames.
app_ui_texture_capture :: proc(app:^App,draw:render.Ui_Texture_Draw,allocator:=context.allocator) -> (pixels:[]u8,width,height:int,ok:bool) {
    r:=app.renderer
    if r==nil {return}
    draws:=[1]render.Ui_Texture_Draw{draw}
    if !render.renderer_frame(r,{offscreen=true,ui_only=true,ui_textures=draws[:],time=app.time,
        urgent_geometry=assets_load_urgent(app.assets)}) {return}
    return render.ui_texture_capture(r,draw.texture,allocator)
}

// What extensions draw at the Effect stage into a texture of
// render.ui_texture_add, in this frame.
extras_effect_view_add :: proc(extras:^Frame_Extras,view:render.Effect_View) -> bool {
    if extras.effect_view_count>=len(extras.effect_views) {extras.dropped+=1;return false}
    extras.effect_views[extras.effect_view_count]=view
    extras.effect_view_count+=1
    return true
}

// A pixel whose depth this frame reads back (render.renderer_depth_probes).
extras_depth_probe_add :: proc(extras:^Frame_Extras,probe:render.Depth_Probe) -> bool {
    if extras.probe_count>=len(extras.probes) {extras.dropped+=1;return false}
    extras.probes[extras.probe_count]=probe
    extras.probe_count+=1
    return true
}

extras_debug_lines_add :: proc(extras:^Frame_Extras,lines:render.Debug_Lines) -> bool {
    if extras.debug_count>=len(extras.debug) {
        extras.dropped+=1
        return false
    }
    extras.debug[extras.debug_count]=lines
    extras.debug_count+=1
    return true
}

// Visual instances for this frame, without entities in a world.
extras_instance_add :: proc(extras:^Frame_Extras,instances:..render.Instance_Desc) -> bool {
    if _,error:=append(&extras.instances,..instances);error!=nil {extras.dropped+=u64(len(instances));return false}
    return true
}

extras_instances :: proc(extras:^Frame_Extras) -> []render.Instance_Desc {return extras.instances[:]}

// Frees what the extras of the frames hold; app_destroy does it.
extras_free :: proc(extras:^Frame_Extras) {
    delete(extras.instances)
    extras.instances=nil
}

// What the next frame is drawn from. cut: the view jumped and the history of
// the image goes. carried: the rigid transform that carried the camera since
// the last frame with what it sees, which keeps that history instead.
app_camera_set :: proc(app:^App,camera:render.Camera,cut:=false,carried:=render.Mat4{}) {
    app.camera=camera
    if cut {app.camera_cut=true}
    if carried!={} {app.camera_carried=carried}
}

// A view this frame draws into a texture of render.view_texture_add, before
// the views of the window. False without room for another one.
extras_texture_view_add :: proc(extras:^Frame_Extras,view:render.Frame_View) -> bool {
    if extras.texture_view_count>=len(extras.texture_views) || view.texture==0 {extras.dropped+=1;return false}
    extras.texture_views[extras.texture_view_count]=view
    extras.texture_view_count+=1
    return true
}

// Frames in a row a view of a split screen may wait for the camera of its
// slot before that is a problem: the body of a seat that just joined and its
// camera come ticks after the seat.
VIEW_CAMERA_WAIT :: 30

// Several views in this frame instead of the camera, each in its rectangle
// of the drawable, in pixels; the UI takes the pointer through the one at
// input_index. A view without a camera stays empty, and one of a split
// screen that stays so VIEW_CAMERA_WAIT frames is reported once to problems,
// those of the world the views are of, until it has a camera again. The
// camera of each one stays in local_cameras for the UI of the frames that follow.
app_views_set :: proc(app:^App,views:[]core.View,rects:[][4]i32,input_index:int,problems:^core.Problems=nil) {
    app.view_count=min(len(views),len(rects),len(app.views))
    waiting:[PLAYER_TILES]bool
    for i in 0..<app.view_count {
        view:=views[i]
        if slot:=int(view.slot)-1;app.view_count>1 && view.camera==core.NONE && slot>=0 && slot<len(waiting) {
            waiting[slot]=true
            if app.view_waits[slot]<VIEW_CAMERA_WAIT {
                app.view_waits[slot]+=1
                if app.view_waits[slot]==VIEW_CAMERA_WAIT {
                    buffer:[core.PROBLEM_CODE]u8
                    core.report(problems,core.NONE,fmt.bprintf(buffer[:],"camera.missing_slot_%d",slot),
                        "Local slot %d has no camera, so its split-screen view shows only the HUD. "+
                        "Add a Camera to the seat's body or one of its children.",slot)
                }
            }
        }
        app.views[i]={camera=camera_from_view(view),camera_cut=view.cut,rect=rects[i],disabled=view.camera==core.NONE,carried=view.carried}
    }
    for wait,slot in waiting {if !wait {app.view_waits[slot]=0}}
    app.local_camera_count=min(app.view_count,len(app.local_cameras))
    for i in 0..<app.local_camera_count {app.local_cameras[i]=app.views[i].camera}
    rect:[4]f32
    if app.view_count>1 {
        tile:=app.views[clamp(input_index,0,app.view_count-1)].rect
        rect={f32(tile.x),f32(tile.y),f32(tile.z),f32(tile.w)}
        rect/=max(app.density,0.01)
    }
    ui_input_camera(&app.ui_input,app.camera,rect)
}

PLAYER_TILES :: 4

// The part of a surface of size that tile index of count takes: halves for two, quarters for three and four.
split_rect :: proc "contextless" (size:[2]i32,count,index:int) -> [4]i32 {
    columns:=count>1?i32(2):i32(1)
    rows:=count>2?i32(2):i32(1)
    x,y:=i32(index)%columns,i32(index)/columns
    left,top:=size.x*x/columns,size.y*y/rows
    return {left,top,size.x*(x+1)/columns-left,size.y*(y+1)/rows-top}
}

// Where the local player of slot, of count, of the world on screen draws, in
// pixels: the tile it was given, or its part of the drawable.
app_player_rect :: proc "contextless" (app:^App,slot,count:int) -> [4]i32 {
    if slot>=0 && slot<app.player_tile_count {return app.player_tiles[slot]}
    // What the editor keeps around the view (its bars and panels) is no player's.
    area:=[4]i32{0,0,app.drawable.x,app.drawable.y}
    if app.scene.z>0 && app.scene.w>0 {area=app.scene}
    rect:=split_rect(area.zw,max(count,1),slot)
    rect.xy+=area.xy
    return rect
}

// Window size in points, also before the first frame supplies UI input.
app_ui_size :: proc "contextless" (app:^App) -> [2]f32 {
    size:=app.ui_input.size
    if size.x>0 && size.y>0 {return size}
    return {f32(app.drawable.x),f32(app.drawable.y)}/max(app.density,0.01)
}

// The size in pixels of what the camera draws: its part of the drawable.
app_scene_size :: proc "contextless" (app:^App) -> [2]f32 {
    if app.scene.z>0 && app.scene.w>0 {return {f32(app.scene.z),f32(app.scene.w)}}
    return {f32(app.drawable.x),f32(app.drawable.y)}
}

// The part of the window the camera draws in, in points; zero: all of it.
app_scene_points :: proc "contextless" (app:^App) -> [4]f32 {
    if app.scene.z<=0 || app.scene.w<=0 {return {}}
    return {f32(app.scene.x),f32(app.scene.y),f32(app.scene.z),f32(app.scene.w)}/max(app.density,0.01)
}

// A render camera from a core.View.
camera_from_view :: proc "contextless" (view:core.View) -> render.Camera {
    forward:=core.view_forward(view)
    up:=quat_up(view)
    fov:=view.fov>0?view.fov*57.29577951308232:60
    projection:=render.Projection.Perspective
    switch view.projection {
    case .Perspective:
    case .Orthographic: projection=.Orthographic
    case .Custom:       projection=.Custom
    }
    return {
        position=view.position,forward=forward,up=up,
        fov_y=fov,near=view.near>0?view.near:0.1,far=max(view.far,0),
        projection=projection,height=view.height,shift=view.shift,custom=view.custom,clip_plane=view.clip_plane,layers=view.layers,own=view.own,fade=view.fade,own_hidden=view.own_hidden,slot=view.slot,focus=view.focus,
        exposure=render_exposure(view.exposure),cinematic=view.cinematic,
    }
}

// The exposure of the renderer for that of a core.View.
render_exposure :: proc "contextless" (e:core.View_Exposure) -> render.Exposure {
    return {mode=e.mode==.Manual?.Manual:.Auto,ev100=e.ev100,compensation=e.compensation,range=e.range,adaptation=e.adaptation,own=e.own,tint=e.tint}
}

@(private)
quat_up :: proc "contextless" (view:core.View) -> [3]f32 {
    q:=view.rotation
    v:=[3]f32{0,1,0}
    u:=[3]f32{imag(q),jmag(q),kmag(q)}
    s:=real(q)
    cross :: proc "contextless" (a,b:[3]f32) -> [3]f32 {return {a.y*b.z-a.z*b.y,a.z*b.x-a.x*b.z,a.x*b.y-a.y*b.x}}
    dot :: proc "contextless" (a,b:[3]f32) -> f32 {return a.x*b.x+a.y*b.y+a.z*b.z}
    return 2*dot(u,v)*u+(s*s-dot(u,u))*v+2*s*cross(u,v)
}

// Writes the last frame drawn as a PNG (RGBA8 at the size of the drawable).
// Between frames; it waits for the GPU.
app_capture :: proc(app:^App,path:string) -> bool {
    if app.renderer==nil {return false}
    pixels,width,height,ok:=render.renderer_capture(app.renderer,app.allocator)
    if !ok {return false}
    defer delete(pixels,app.allocator)
    file:=strings.clone_to_cstring(path,context.temp_allocator)
    return stbi.write_png(file,c.int(width),c.int(height),4,raw_data(pixels),c.ptrdiff_t(width*4))!=0
}

// What the frames draw a stand-in for because it is still being made or
// loaded: the materials of a program as their rows, a pass without its
// pipeline, a material without its texture, a mesh not at all. An image or a
// measurement taken meanwhile is not that of the scene. The levels of a
// texture finer than those it has are not in it: Stats.textures_pending.
App_Pending :: struct {
    programs:int `mirai:"label=Shaders of the material programs of the project being compiled or made, by generation; their materials draw as their rows until they are in place"`,
    pipelines:int `mirai:"label=Pipelines missing from the last draw that required a substitute material or an omitted pass"`,
    assets:int `mirai:"label=Meshes and textures frames asked for that are arriving or still going to the GPU; meanwhile a mesh is not drawn and a material shows without its texture"`,
}

// What the frames of the application wait for now. The editor adds the
// programs it compiles itself.
app_pending :: proc(app:^App) -> (pending:App_Pending) {
    if app.renderer==nil {return}
    pending.programs=len(app.shaders.loads)
    pending.pipelines=render.renderer_pipelines_pending(app.renderer)
    pending.assets=pending_assets(app)
    return
}

@(private)
pending_assets :: proc(app:^App) -> int {
    return app_assets_arriving(app)+len(app.asset_releases.uploading)
}

// Draws a world the window does not show, with the camera and the UI its
// game gives it, into the image of the renderer without presenting it, and
// reads that image back (RGBA8; the caller frees it). frames are drawn so that what builds up over
// time settles; the edges of its input are cleared first so that its UI does
// not act twice on a press its game already took. The light probes keep the
// world that is shown, and the next frame shown starts a new history.
// The world and its UI take the whole image, not the part of the window that
// app.scene gives the view of the editor.
// A size, in pixels, draws the world alone through the camera of its view
// into an image of that size, with the inspection its render phase asks for:
// no screen UI, world panels, debug lines or outlines. editor is the World of
// the editor when its loop is the one that draws world, as the window does.
// wait above 0: its frames stream the textures of what it sees and it goes on
// past frames, up to that long, while one is pending or a piece of the world
// is still built (App.building), then frames more for them to settle. A world
// of the editor out of Play also steps, with its clocks where they are, so
// that its terrain goes on being built. debug: lines of the caller drawn over
// every frame, with a size too. wide, with a size: also the image before the
// tonemap, linear
// RGBA 32-bit float (render.View_Wide.Scene), in allocator. False:
// app_draw_problem says why. Between frames.
app_capture_world :: proc(app:^App,world:rawptr,frames:=8,size:=[2]i32{},editor:rawptr=nil,allocator:=context.allocator,wait:=time.Duration(0),debug:[]render.Debug_Lines=nil,wide:^[]f32=nil) -> (pixels:[]u8,width,height:int,ok:bool) {
    return app_offscreen_world(app,world,frames,size,editor,allocator,wait,debug,true,wide)
}

// Draws one offscreen game frame without reading pixels or waiting for pipelines.
app_draw_world :: proc(app:^App,world:rawptr) -> bool {
    _,_,_,ok:=app_offscreen_world(app,world,1,{},nil,context.temp_allocator,0,nil,false)
    return ok
}

@(private)
app_offscreen_world :: proc(app:^App,world:rawptr,frames:int,size:[2]i32,editor:rawptr,allocator:runtime.Allocator,wait:time.Duration,debug:[]render.Debug_Lines,readback:bool,wide:^[]f32=nil) -> (pixels:[]u8,width,height:int,ok:bool) {
    r:=app.renderer
    if r==nil || world==nil || app.drawable.x<=0 || app.drawable.y<=0 || size.x<0 || size.y<0 || wide!=nil && size=={} {return}
    ui_only:=app.ui_only
    app.ui_only=false
    defer app.ui_only=ui_only
    scene,shift:=app.scene,app.scene_shift
    app.scene,app.scene_shift={},{}
    defer app.scene,app.scene_shift=scene,shift
    ui_size:=app.ui_input.size
    app.ui_input.size=app_ui_size(app)
    defer app.ui_input.size=ui_size
    alone:=size!={}
    texture:render.Texture_Handle
    if alone {texture=render.view_texture_add(r,u32(size.x),u32(size.y),"capture") or_return}
    defer if texture!=0 {render.view_texture_remove(r,texture)}
    ref:=app_world_ref(app,world)
    if readback && !alone {
        if input:=core.world_storage_of(ref,core.Input);input!=nil {input_settle(input)}
        if input:=core.world_storage_of(ref,core.Frame_Input);input!=nil {input_settle(&input.input)}
    }
    loop:=editor!=nil?core.Loop.Editor:.Game
    extras:=&app.extras
    drawn:=false
    settle:=max(frames,1)
    count:=settle
    light_limit:=max(settle,CAPTURE_LIGHT_MAX)
    started:=time.tick_now()
    for frame:=0;frame<count;frame+=1 {
        // Offscreen frames skip app_frame_end. Keep the caller's scratch through readback.
        context.temp_allocator=runtime.default_context().temp_allocator
        runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        if wait>0 {
            // Its frames are frames of the budget the loads share.
            app.stats.frames+=1
            app_textures_stream(app)
            app_assets_releases_step(app)
        }
        app.building=0
        if editor!=nil {world_edit_step(app,ref,editor)}
        if readback && !alone {run_phase(app,loop,.Ui,{.Ui},world,editor)}
        offscreen_origin(app,ref)
        run_phase(app,loop,.Render,{.Render},world,editor)
        if !alone {for lines in debug {extras_debug_lines_add(extras,lines)}}
        desc:=render.Frame_Desc{
            camera=app.camera,ui=extras.layers[:extras.layer_count],camera_cut=frame==0,inspection=app.inspection,time=app.time,
            views=app.views[:app.view_count],panels=extras.panels[:extras.panel_count],debug=extras.debug[:extras.debug_count],
            ui_textures=extras.ui_textures[:extras.ui_texture_count],effect_views=extras.effect_views[:extras.effect_view_count],
            texture_writes=extras.texture_writes[:extras.texture_write_count],
            offscreen=true,streamed=wait>0,settle_gi=wait>0,detail=app.detail,
            urgent_geometry=assets_load_urgent(app.assets),
        }
        seen:=[1]render.Frame_View{{camera=app.camera,camera_cut=frame==0,rect={0,0,size.x,size.y},texture=texture,inspection=app.inspection,wide=wide!=nil?.Scene:.None}}
        if alone {desc.ui,desc.views,desc.panels,desc.debug=nil,seen[:],nil,debug}
        drawn=render.renderer_frame(r,desc)
        extras.layer_count,extras.panel_count,extras.debug_count=0,0,0
        clear(&extras.instances)
        extras.ui_texture_count,extras.effect_view_count,extras.probe_count,extras.texture_write_count=0,0,0,0
        app.camera_cut=false
        app.inspection={}
        app.view_count=0
        if !drawn {break}
        if wait>0 {
            pending:=render.textures_update(r)+pending_assets(app)+app.building
            count=capture_frames_settle(count,frame,settle,pending,render.renderer_gi_settling(r) || render.renderer_exposure_settling(r),&light_limit,time.tick_since(started),wait)
        }
        // The last frame drew a program as its rows while its pipelines were made: one more with them.
        if readback && frame==count-1 && render.renderer_pipelines_pending(r)>0 {
            render.renderer_pipelines_wait(r)
            count+=1
        }
    }
    render.renderer_camera_cut(r)
    if !readback {return nil,0,0,drawn}
    if !drawn {return}
    if !alone {return render.renderer_capture(r,allocator)}
    if wide!=nil {
        linear,error:=make([]f32,int(size.x)*int(size.y)*4,allocator)
        if error!=nil {return}
        if !render.view_texture_wide(r,texture,linear) {delete(linear,allocator);return}
        wide^=linear
    }
    pixels,width,height,ok=render.view_texture_capture(r,texture,allocator)
    if !ok && wide!=nil {delete(wide^,allocator);wide^=nil}
    return
}

// Maximum frames past texture streaming that an automatic capture (wait > 0)
// waits for the probe volume and the exposure to settle.
CAPTURE_LIGHT_MAX :: 48

// The frames an automatic capture draws in all after frame: settle more after
// the last frame that still found textures pending (while wait lasts), then
// frames while GI probes still gather or the exposure still adapts
// (light_settling) up to light_limit in all.
capture_frames_settle :: proc "contextless" (count,frame,settle,pending:int,light_settling:bool,light_limit:^int,waited,wait:time.Duration) -> int {
    next:=count
    if pending>0 && waited<wait {
        next=max(next,frame+1+settle)
        if light_limit!=nil {light_limit^=max(light_limit^,next+CAPTURE_LIGHT_MAX)}
        return next
    }
    if light_settling && (light_limit==nil || frame+1<light_limit^) {
        next=max(next,frame+2)
    }
    return next
}

// The fixed phase of a world out of Play in a frame of its own, as the loop of
// the editor runs it, with its clocks where they are.
@(private)
world_edit_step :: proc(app:^App,ref:core.World_Ref,editor:rawptr) {
    t,f:=core.world_storage_of(ref,core.Time),core.world_storage_of(ref,core.Frame_Time)
    if t==nil || f==nil || t.playing {return}
    kept:=f.dt
    t.dt,f.dt=0,0
    run_phase(app,.Editor,.Fixed,{.Fixed},ref.data,editor)
    core.world_events_age(ref)
    if after:=core.world_storage_of(ref,core.Frame_Time);after!=nil {after.dt=kept}
}

// Why the renderer drew nothing or an image could not be read, for whoever
// just saw it fail.
app_draw_problem :: proc(app:^App) -> string {
    if app.renderer==nil {return "the application has no renderer"}
    if _,text:=app_gpu_failure(app);text!="" {return text}
    if window:=platform.input_frame(app.platform).window;window.minimized || window.pixel_size.x<=0 || window.pixel_size.y<=0 || app.drawable.x<=0 || app.drawable.y<=0 {
        return "the window is minimized or has no size, so nothing is drawn"
    }
    if app.renderer.error!="" {return app.renderer.error}
    return "the renderer skipped the frame without saying why"
}

// Draws a world the window does not show into a texture of
// render.view_texture_add of size pixels, alone through the camera of its
// View, in frames between those of the window: each one dt seconds after the
// one before, its clocks moved by the fixed phase of the loop of the editor
// (editor: the Editor_World), as the editor moves those of the World it
// shows, and drawn by the render phase of its game. cut: the first frame
// starts a new history. The camera and the time of the window stay as they
// were. False when a frame was not drawn.
app_world_draw :: proc(app:^App,world,editor:rawptr,texture:render.Texture_Handle,size:[2]i32,frames:int,dt:f32,cut:bool) -> (drawn:bool) {
    r:=app.renderer
    if r==nil || world==nil || editor==nil || texture==0 || size.x<=0 || size.y<=0 {return}
    ref:=app_world_ref(app,world)
    t,f:=core.world_storage_of(ref,core.Time),core.world_storage_of(ref,core.Frame_Time)
    if t==nil || f==nil {return}
    camera:=app.camera
    camera_cut,carried,inspection,shown,ui_only:=app.camera_cut,app.camera_carried,app.inspection,app.time,app.ui_only
    defer {
        app.camera=camera
        app.camera_cut,app.camera_carried,app.inspection,app.time,app.ui_only=camera_cut,carried,inspection,shown,ui_only
        app.view_count,app.extras.texture_view_count=0,0
    }
    app.ui_only=false
    extras:=&app.extras
    for frame in 0..<max(frames,1) {
        context.temp_allocator=runtime.default_context().temp_allocator
        runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
        t.dt,t.playing=0,false
        f.dt,f.alpha=max(dt,0),1
        run_phase(app,.Editor,.Fixed,{.Fixed},world,editor)
        core.world_events_age(ref)
        offscreen_origin(app,ref)
        run_phase(app,.Game,.Render,{.Render},world,nil)
        seen:=[1]render.Frame_View{{camera=app.camera,camera_cut=cut && frame==0,rect={0,0,size.x,size.y},texture=texture}}
        drawn=render.renderer_frame(r,{camera=app.camera,camera_cut=cut && frame==0,time=app.time+f32(frame)*max(dt,0),views=seen[:],texture_writes=extras.texture_writes[:extras.texture_write_count],offscreen=true,
            urgent_geometry=assets_load_urgent(app.assets)})
        extras.layer_count,extras.panel_count,extras.debug_count=0,0,0
        clear(&extras.instances)
        extras.ui_texture_count,extras.effect_view_count,extras.probe_count,extras.texture_write_count=0,0,0,0
        if !drawn {return}
    }
    return
}

// A PNG a job of the application writes: compressing it takes long enough
// that a frame would wait for it. The pixels belong to the write until it is
// collected.
Png_Write :: struct {
    path:string,
    pixels:[]u8, // RGBA8, of the allocator of the application
    width,height:int,
    quality:int, // above 0: a JPEG of that quality, from 1 to 100, without its alpha
    error:os.Error, // why the file is not there; none once it is
    busy:bool,
    counter:jobs.Counter,
}

// Starts writing pixels, allocated with the allocator of the application, as
// the PNG at path, or the JPEG of quality; the write takes them. Without
// memory for the path nothing is written and the write ends with that error.
app_png_write_start :: proc(app:^App,w:^Png_Write,path:string,pixels:[]u8,width,height:int,quality:=0) {
    kept,no_path:=strings.clone(path,app.allocator)
    w^={path=kept,pixels=pixels,width=width,height=height,quality=quality,busy=true}
    if no_path!=nil {
        w.error=no_path
        return
    }
    jobs.run(&app.jobs,jobs.OWNER,.Background,png_write,w,&w.counter)
}

@(private="file")
Png_File :: struct {
    file:^os.File,
    error:os.Error,
}

@(private="file")
png_file_write :: proc "c" (out,data:rawptr,size:c.int) {
    context=runtime.default_context()
    file:=(^Png_File)(out)
    if file.error==nil {_,file.error=os.write(file.file,([^]u8)(data)[:size])}
}

@(private)
png_write :: proc(w:^Png_Write,worker:int) {
    file,opened:=os.open(w.path,{.Write,.Create,.Trunc})
    if opened!=nil {w.error=opened;return}
    out:=Png_File{file=file}
    encoded:c.int
    if w.quality>0 {
        encoded=stbi.write_jpg_to_func(png_file_write,&out,c.int(w.width),c.int(w.height),4,raw_data(w.pixels),c.int(clamp(w.quality,1,100)))
    } else {
        encoded=stbi.write_png_to_func(png_file_write,&out,c.int(w.width),c.int(w.height),4,raw_data(w.pixels),c.ptrdiff_t(w.width*4))
    }
    if closed:=os.close(file);out.error==nil {out.error=closed}
    // stb fails only without memory for the image it compresses.
    if encoded==0 && out.error==nil {out.error=runtime.Allocator_Error.Out_Of_Memory}
    w.error=out.error
    if w.error!=nil {os.remove(w.path)}
}

// Whether the write ended; then it is collected: its pixels are freed and
// error says why the file is not there, none when it is. Without worker
// threads the job runs here.
app_png_write_poll :: proc(app:^App,w:^Png_Write) -> (finished:bool,error:os.Error) {
    if !w.busy {return true,w.error}
    if jobs.worker_count(&app.jobs)==1 {jobs.wait(&app.jobs,jobs.OWNER,&w.counter)}
    if jobs.pending(&w.counter) {return false,nil}
    delete(w.pixels,app.allocator);delete(w.path,app.allocator)
    w.pixels,w.path,w.busy=nil,"",false
    return true,w.error
}

// Waits for the write to end and collects it: why the file is not there, or none.
app_png_write_wait :: proc(app:^App,w:^Png_Write) -> os.Error {
    if w.busy {jobs.wait(&app.jobs,jobs.OWNER,&w.counter)}
    _,error:=app_png_write_poll(app,w)
    return error
}

// The pixels of the last frame drawn; the caller frees them with the allocator.
// generated: the image shown before that of the last frame, which frame generation drew.
app_capture_pixels :: proc(app:^App,allocator:=context.allocator,generated:=false) -> (pixels:[]u8,width,height:int,ok:bool) {
    if app.renderer==nil {return}
    if generated {return render.renderer_capture_generated(app.renderer,allocator)}
    return render.renderer_capture(app.renderer,allocator)
}

// A UI context of the application: its fonts and density are those every
// other context has, so one atlas serves all of them.
// panels: the world panels it builds in a frame; 0: those of ui.
app_ui_context_create :: proc(app:^App,panels:=0) -> ^ui.Context {
    ctx,error:=new(ui.Context,app.allocator)
    if error!=nil {return nil}
    desc:=app_ui_context_desc(app)
    desc.max_panels=panels
    if !ui.context_init(ctx,desc) {
        free(ctx,app.allocator)
        return nil
    }
    return ctx
}

app_ui_context_destroy :: proc(app:^App,ctx:^ui.Context) {
    if ctx==nil {return}
    ui.context_destroy(ctx)
    free(ctx,app.allocator)
}
