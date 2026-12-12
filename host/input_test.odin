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
    platform.frame_begin(p)
    app_input_add(&app,{mouse_delta={1,2}})
    app_game_frame(&app,w,step=true,record=&playing)
    testing.expect(t,!w.input.awaiting_view && !w.frame.awaiting_view && w.tick_delta=={1,2})
    testing.expect(t,app.first_view=={},"later turns do not poll or block again")
    app_game_frame(&app,w,replay=&waiting)
    testing.expect(t,w.input.awaiting_view && w.frame.awaiting_view)
    app_scene_replaced(app_world_ref(&app,w))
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
