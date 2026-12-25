package host

import "core:testing"
import "mirai:core"
import "mirai:platform"
import render "mirai:render"

@(test_world)
Input_Test_World :: struct {
    using world:Test_World,
    id:core.World_Id,
    time:core.Time,
    network:core.Network,
    input:core.Input,
    frame:core.Frame_Input,
    frame_time:core.Frame_Time,
    tick_delta:[2]f32,
    presses:int,
}

@(test)
local_actions_wait_for_a_draw_of_their_world_and_replay_the_decision :: proc(t:^testing.T) {
    info,ok:=test_info(t,Input_Test_World)
    if !ok {return}
    defer test_info_destroy(&info)
    info.loops[.Game][.Fixed]=input_test_tick
    info.loops[.Game][.Render]=proc(_,_,_,_:rawptr) {}
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    app:=App{info=&info,allocator=context.allocator,platform=p,tick_dt=1.0/60,max_ticks=8}
    defer delete(app.worlds)
    defer app_content_destroy(&app)
    app.world=app_world_create(&app)
    if !testing.expect(t,app.world!=nil) {return}
    defer app_world_free(&app,app.world)
    w:=cast(^Input_Test_World)app.world
    platform.frame_begin(p)
    app_game_frame(&app,w,step=true)
    testing.expect(t,!w.input.awaiting_view,"without GPU")
    r:=new(render.Renderer)
    defer free(r)
    app.renderer=r
    app_game_frame(&app,w,step=true)
    testing.expect(t,!w.input.awaiting_view,"synchronous headless")
    r.pipelines_async=true
    app_game_frame(&app,w,{.Input,.Fixed},step=true)
    testing.expect(t,!w.input.awaiting_view,"simulation alone")
    info.loops[.Game][.Render]=nil
    app_game_frame(&app,w,step=true)
    testing.expect(t,!w.input.awaiting_view,"a world without a render loop")
    info.loops[.Game][.Render]=proc(_,_,_,_:rawptr) {}
    waiting,playing:Frame_Record
    app_input_add(&app,{keys_pressed={.Space}})
    app_game_frame(&app,w,step=true,record=&waiting)
    testing.expect(t,app.stats.ticks==5 && w.frame.awaiting_view && w.input.awaiting_view)
    testing.expect(t,.Space in w.frame.keys_pressed && app.first_view==w.id)
    first_view_drawn(&app,false,0)
    app.ui_only=true
    first_view_drawn(&app,true,0)
    app.ui_only=false
    first_view_drawn(&app,true,1)
    testing.expect(t,!w.frame.view_ready)
    append(&app.asset_releases.uploading,Assets_Prepared{kind=.Mesh,mesh_upload={mesh=1,serial=1}})
    defer delete(app.asset_releases.uploading)
    first_view_drawn(&app,true,0)
    testing.expect(t,!w.frame.view_ready,"a deferred mesh has not exposed its material yet")
    clear(&app.asset_releases.uploading)
    app.assets=new(Assets)
    defer free(app.assets)
    app.texture_streaming.arrivals[0].busy=true
    first_view_drawn(&app,true,0)
    testing.expect(t,!w.frame.view_ready,"an arriving material may require a new pipeline")
    app.texture_streaming.arrivals[0].busy=false
    w.frame.preparing=true
    first_view_drawn(&app,true,0)
    testing.expect(t,!w.frame.view_ready,"collision is still being prepared")
    for role in core.Network_Role {
        w.network.role=role
        ticks:=app.stats.ticks
        for _ in 0..<12 {app_game_frame(&app,w,dt=f64(app.tick_dt))}
        testing.expectf(t,app.stats.ticks-ticks==(0 if role==.Standalone else 12),"%v advanced %d ticks",role,app.stats.ticks-ticks)
    }
    w.network.role=.Standalone
    held:Frame_Record
    dropped:=app.stats.ticks_dropped
    app_game_frame(&app,w,dt=3,record=&held)
    testing.expect(t,held.ticks==0 && held.frame_input.awaiting_view && app.stats.ticks_dropped==dropped)
    platform.input_inject(p,platform.Mouse_Motion_Event{delta={100,0}})
    platform.frame_begin(p)
    app_input_add(&app,{mouse_delta={50,0}})
    app_game_frame(&app,w,dt=0)
    testing.expect(t,w.frame.mouse_delta=={150,0} && w.frame.awaiting_view)
    load:=Shaders_Load{ticket=1}
    defer delete(app.shaders.loads)
    append(&app.shaders.loads,&load)
    first_view_drawn(&app,true,0)
    testing.expect(t,!w.frame.view_ready,"a replacement generation can still arrive")
    app_shaders_drop(&app,load.ticket)
    app.shaders.state=.Failed
    first_view_drawn(&app,true,0)
    testing.expect(t,w.frame.view_ready,"a failed generation is no longer pending")
    app_game_frame(&app,w,replay=&held)
    testing.expect(t,w.input.awaiting_view && w.frame.awaiting_view)
    platform.frame_begin(p)
    app_input_add(&app,{mouse_delta={1,2}})
    app_game_frame(&app,w,dt=f64(app.tick_dt),record=&playing)
    testing.expect_value(t,playing.ticks,1)
    testing.expect(t,!w.input.awaiting_view && !w.frame.awaiting_view && w.tick_delta=={1,2})
    testing.expect(t,app.first_view=={},"later turns do not poll or block again")
    app_game_frame(&app,w,replay=&waiting)
    testing.expect(t,w.input.awaiting_view && w.frame.awaiting_view)
    info.loops[.Game][.Input]=proc(data,_,_,a:rawptr) {
        app_scene_replaced(cast(^App)a,app_world_ref(cast(^App)a,data))
    }
    before:=w.frame_time
    app_game_frame(&app,w,dt=3,record=&held)
    info.loops[.Game][.Input]=nil
    testing.expect(t,held.ticks==0 && held.frame_input.awaiting_view && held.accumulator==0)
    testing.expect(t,app.stats.ticks_dropped==dropped && before.ran==w.frame_time.ran)
    app_game_frame(&app,w,replay=&playing)
    testing.expect(t,!w.input.awaiting_view && !w.frame.awaiting_view)
    app_game_frame(&app,w,step=true)
    testing.expect(t,w.input.awaiting_view && w.frame.awaiting_view)
    id:=app.first_view
    app_world_free(&app,app.world)
    app.world=app_world_create(&app)
    if !testing.expect(t,app.world!=nil) {return}
    first_view_drawn(&app,true,0)
    next:=cast(^Input_Test_World)app.world
    testing.expect(t,id!=next.id && !next.frame.view_ready,"the previous world's draw expired")
}

input_test_tick :: proc(data,shared,editor,app:rawptr) {
    w:=cast(^Input_Test_World)data
    w.tick_delta+=w.input.mouse_delta
    if .Space in w.input.keys_pressed {w.presses+=1}
}

@(test)
desktop_mouse_motion_and_the_return_click_never_reach_gameplay :: proc(t:^testing.T) {
    for interruption in ([]platform.Window_Event_Kind{
        .Focus_Lost,.Mouse_Left,.Occluded,.Hidden,.Minimized,
    }) {
        p,error:=platform.create({headless=true,fixed_dt=1.0/60})
        if !testing.expect_value(t,error,platform.Error.None) {return}
        defer platform.destroy(p)
        w:Input_Test_World
        if !test_world_init(t,&w) {return}
        defer test_world_destroy(&w)
        app:=App{info=test_world_info(&w),platform=p,world=&w,tick_dt=1.0/60,max_ticks=8}
        defer delete(app.worlds)
        app.cursor.game_hidden=true
        platform.window_set_relative_mouse(p,true)
        frame:=platform.input_frame(p)
        step :: proc(t:^testing.T,app:^App,w:^Input_Test_World,step:bool,want:bool) {
            p:=app.platform
            app_frame_begin(app)
            frame:=platform.input_frame(p)
            player_mouse_begin(app,frame)
            app_game_frame(app,w,step=step,dt=0)
            testing.expect(t,app.ui_input.pointer_absent && app.ui_input.down=={} &&
                           app.ui_input.pressed=={} && app.ui_input.released=={})
            testing.expect(t,w.frame.mouse_delta=={} && w.frame.wheel=={} &&
                           w.frame.mouse_down=={} && w.frame.mouse_pressed=={} && w.frame.mouse_released=={})
            testing.expect(t,w.input.mouse_delta=={} && w.input.wheel=={} &&
                           w.input.mouse_down=={} && w.input.mouse_pressed=={} && w.input.mouse_released=={})
            capture:=player_mouse_end(&app.cursor,frame,true,false)
            testing.expect_value(t,capture,want)
            platform.window_set_relative_mouse(p,capture)
            app_cursor_apply(app)
            if !want {testing.expect(t,app_cursor_shown(app).shape==.Default)}
        }
        platform.input_inject(p,platform.Mouse_Button_Event{button=.Right,down=true})
        platform.frame_begin(p)
        app_game_frame(&app,&w,step=true)
        testing.expect(t,.Right in w.input.mouse_down)
        platform.input_inject(p,platform.Mouse_Motion_Event{delta={17,-4}})
        platform.input_inject(p,platform.Window_Event{kind=interruption})
        if interruption==.Focus_Lost {
            platform.input_inject(p,platform.Window_Event{kind=.Focus_Gained})
        }
        step(t,&app,&w,false,false)
        platform.input_inject(p,platform.Mouse_Button_Event{button=.Right})
        platform.input_inject(p,platform.Window_Event{kind=.Restored})
        platform.input_inject(p,platform.Window_Event{kind=.Shown})
        platform.input_inject(p,platform.Mouse_Motion_Event{position={100,200},delta={220,-140}})
        platform.input_inject(p,platform.Mouse_Wheel_Event{delta={0,1}})
        platform.input_inject(p,platform.Gamepad_Device_Event{connected=true})
        platform.input_inject(p,platform.Gamepad_Button_Event{button=.East,down=true})
        platform.input_inject(p,platform.Key_Event{key=.Escape,down=true})
        step(t,&app,&w,true,false)
        testing.expect(t,.Escape in w.input.keys_pressed && .Escape in w.frame.keys_pressed)
        testing.expect(t,.East in w.input.gamepads[0].pressed && .East in w.frame.gamepads[0].pressed)
        platform.input_inject(p,platform.Mouse_Button_Event{button=.Left,down=true,position={55,35}})
        step(t,&app,&w,true,false)
        platform.input_inject(p,platform.Mouse_Button_Event{button=.Left,position={82,10}})
        step(t,&app,&w,false,true)
        platform.input_inject(p,platform.Mouse_Motion_Event{position={720,450},delta={2,1}})
        app_frame_begin(&app)
        player_mouse_begin(&app,frame)
        app_game_frame(&app,&w,step=true)
        testing.expect(t,w.frame.mouse_delta=={2,1} && w.input.mouse_delta=={2,1})
        testing.expect(t,w.input.mouse_pressed=={} && w.input.mouse_released=={})
    }
}

@(test)
frame_input_is_immediate_without_consuming_or_repeating_tick_input :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/240,pacing=platform.Frame_Pacing{}})
    testing.expect_value(t,error,platform.Error.None)
    if p==nil {return}
    defer platform.destroy(p)
    w:Input_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    info:=test_world_info(&w)
    info.loops[.Game][.Fixed]=input_test_tick
    app:=App{info=info,platform=p,tick_dt=1.0/60,max_ticks=8}
    defer delete(app.worlds)
    for i in 0..<8 {
        platform.input_inject(p,platform.Mouse_Motion_Event{delta={2,-1}})
        if i==0 {platform.input_inject(p,platform.Key_Event{key=.Space,down=true})}
        platform.frame_begin(p)
        app_game_frame(&app,&w)
        testing.expect_value(t,w.frame.mouse_delta,([2]f32{2,-1}))
        testing.expect_value(t,.Space in w.frame.keys_pressed,i==0)
    }
    testing.expect_value(t,w.presses,1)
    platform.frame_begin(p)
    app_input_add(&app,{mouse_delta={3,5}})
    app_game_frame(&app,&w)
    testing.expect_value(t,w.frame.mouse_delta,([2]f32{3,5}))
    for _ in 0..<3 {
        platform.frame_begin(p)
        app_game_frame(&app,&w)
        testing.expect_value(t,w.frame.mouse_delta,([2]f32{}))
    }
    // A frame of three ticks takes what the frames without ticks left, once.
    p.fixed_dt=1.0/20
    platform.input_inject(p,platform.Mouse_Motion_Event{delta={4,2}})
    platform.frame_begin(p)
    app_game_frame(&app,&w)
    testing.expect_value(t,w.frame.mouse_delta,([2]f32{4,2}))
    testing.expect_value(t,w.tick_delta,([2]f32{23,-1}))
    app.game_input_blocked=true
    platform.input_inject(p,platform.Mouse_Motion_Event{delta={20,30}})
    platform.frame_begin(p)
    app_game_frame(&app,&w)
    testing.expect_value(t,w.frame.mouse_delta,([2]f32{}))
    testing.expect_value(t,w.tick_delta,([2]f32{23,-1}))
    testing.expect_value(t,w.frame.window_size,w.input.window_size)
    app.game_input_blocked=false
    app.game_input_excluded={.Space}
    platform.frame_begin(p)
    app_game_frame(&app,&w)
    testing.expect(t,.Space not_in w.input.keys_down && .Space not_in w.frame.keys_down)
}

@(test)
the_game_routes_controllers_before_scripts_for_frames_and_ticks :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/60})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    w:Input_Test_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    app:=App{info=test_world_info(&w),platform=p,tick_dt=1.0/60,max_ticks=8,game_input_blocked=true}
    defer delete(app.worlds)
    sources:=Gamepad_Sources{3,1,0,0}
    platform.input_inject(p,platform.Key_Event{key=.A,down=true})
    for button,i in ([3]platform.Gamepad_Button{.East,.North,.South}) {
        platform.input_inject(p,platform.Gamepad_Device_Event{gamepad=u8(i),connected=true})
        platform.input_inject(p,platform.Gamepad_Button_Event{gamepad=u8(i),button=button,down=true})
    }
    platform.frame_begin(p)
    platform.input_tick_discard_keyboard_mouse(p)
    app_game_frame(&app,&w,step=true,gamepads=&sources)
    for input in ([2]core.Input{w.input,w.frame.input}) {
        testing.expect(t,input.keys_down=={} && input.keys_pressed=={})
        testing.expect(t,input.device.gamepad && input.device.slot==0)
        testing.expect(t,input.gamepads[0].pressed=={.South} && input.gamepads[1].pressed=={.East})
        testing.expect(t,input.gamepads[2]=={} && input.gamepads[3]=={})
    }
    app.game_input_blocked=false
    platform.frame_begin(p)
    app_game_frame(&app,&w,step=true,gamepads=&sources)
    testing.expect(t,w.input.gamepads[0].down=={.South} && w.input.gamepads[0].pressed=={})
    testing.expect(t,.A in w.input.keys_down && .A in w.frame.keys_down)
    script:core.Input
    script.gamepads[3]={connected=true,pressed={.West}}
    app_input_add(&app,script,devices=true)
    app_game_frame(&app,&w,step=true,gamepads=&sources)
    testing.expect(t,w.input.gamepads==script.gamepads && w.frame.gamepads==script.gamepads)
    platform.input_inject(p,platform.Gamepad_Button_Event{gamepad=2,button=.South,down=false})
    platform.frame_begin(p)
    app_game_frame(&app,&w,dt=3*f64(app.tick_dt),gamepads=&sources)
    testing.expect(t,w.frame.gamepads[0].released=={.South} && w.input.gamepads[0].released=={})
    // Blocked for the keyboard and the mouse, a frame without a tick keeps the
    // routed controller and the device used last, as the tick left them.
    app.game_input_blocked=true
    platform.input_inject(p,platform.Gamepad_Button_Event{gamepad=2,button=.North,down=true})
    platform.frame_begin(p)
    app_game_frame(&app,&w,step=true,gamepads=&sources)
    platform.frame_begin(p)
    app_game_frame(&app,&w,dt=0,gamepads=&sources)
    testing.expect(t,w.input.gamepads[0].down=={.North} && w.input.gamepads[0].pressed=={})
    testing.expect(t,w.input.device.gamepad && w.input.device.slot==0)
}
