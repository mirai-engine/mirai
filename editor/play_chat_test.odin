package editor

import "core:testing"
import "mirai:core"
import "mirai:host"
import "mirai:platform"
import "mirai:ui"

@(private)
@(test_world)
Play_Chat_Input_World :: struct {using world:Test_World,time:core.Time,input:core.Input,frame:core.Frame_Input,frame_time:core.Frame_Time}

@(test)
play_waits_for_a_scene_click_after_a_desktop_capture :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/60})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    ctx:ui.Context
    gui:=Editor_Ui{ctx=&ctx}
    gui.rects.bar={0,0,800,40}
    app:=host.App{platform=p,density=2,scene={0,80,800,720}}
    s:=Session{mode=.Play,app=&app,gui=&gui}
    update :: proc(s:^Session) {
        app:=s.app
        platform.frame_begin(app.platform)
        app.ui_input=host.ui_input_from_platform(platform.input_frame(app.platform))
        play_input_update(s)
    }
    click :: proc(p:^platform.Platform,point:[2]f32) {
        platform.input_inject(p,platform.Mouse_Button_Event{button=.Left,down=true,position=point})
        platform.input_inject(p,platform.Mouse_Button_Event{button=.Left,position=point})
    }
    Window :: platform.Window_Event
    Key :: platform.Key_Event
    for pair in ([][2]platform.Input_Event{
        {Window{kind=.Focus_Lost},Window{kind=.Focus_Gained}},
        {Window{kind=.Mouse_Left},Window{kind=.Mouse_Entered}},
        {Window{kind=.Minimized},Window{kind=.Restored}},
        {Window{kind=.Hidden},Window{kind=.Shown}},
        {Window{kind=.Occluded},Window{kind=.Exposed}},
        // Command interrupts capture even if the desktop tool never takes focus.
        {Key{key=.Left_Super,down=true},Key{key=.Left_Super}},
    }) {
        platform.window_set_relative_mouse(p,true)
        platform.input_inject(p,Key{key=.Left_Shift,down=true})
        update(&s)
        testing.expect(t,!s.play_input_released && platform.window_relative_mouse(p))
        for event in pair {platform.input_inject(p,event)}
        platform.input_inject(p,Key{key=.Left_Shift})
        click(p,{20,85})
        update(&s)
        testing.expect(t,s.play_input_released && app.game_input_blocked && !platform.window_relative_mouse(p))
        for point in ([][2]f32{{20,5},{410,85}}) {
            click(p,point)
            update(&s)
            testing.expect(t,s.play_input_released,"Only a click inside the scene restores capture")
        }
        platform.input_inject(p,platform.Mouse_Button_Event{button=.Left,down=true,position={20,85}})
        update(&s)
        testing.expect(t,s.play_capture_click && !s.play_input_released && app.game_input_blocked)
        press:=platform.input_tick_take(p)
        testing.expect(t,press.mouse_pressed=={} && press.mouse_delta=={})
        platform.input_inject(p,platform.Mouse_Button_Event{button=.Left,position={40,60}})
        update(&s)
        testing.expect(t,!s.play_capture_click && !app.game_input_blocked && app.cursor.discard_mouse)
        release:=platform.input_tick_take(p)
        testing.expect(t,release.mouse_released=={} && release.mouse_delta=={})
    }
}

// While the game plays with the input Tab is its own and the chat stays
// closed; in the pause Tab opens it, and resuming closes it and gives the
// capture back. With the input released Tab is the editor's again.
@(test)
the_chat_opens_only_while_the_game_is_paused :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    testing.expect_value(t,error,platform.Error.None)
    if p==nil {return}
    defer platform.destroy(p)
    ctx:ui.Context
    testing.expect(t,test_ui_init(&ctx,{}))
    defer ui.context_destroy(&ctx)
    world:Play_Chat_Input_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    info:=test_world_info(&world)
    app:=host.App{info=info,platform=p,tick_dt=1.0/60,max_ticks=8,game_input_excluded={.F1}}
    defer delete(app.worlds)
    viewport:Viewport
    gui:=Editor_Ui{ctx=&ctx}
    ai:=new(Ai);defer free(ai)
    s:=Session{mode=.Play,app=&app,info=info,gui=&gui,ai=ai,viewport=&viewport}
    s.runs[0]={world=&world}
    key :: proc(s:^Session,p:^platform.Platform,key:core.Key,down:bool) {
        platform.input_inject(p,platform.Key_Event{key=key,down=down})
        platform.frame_begin(p)
        s.app.ui_input=host.ui_input_from_platform(platform.input_frame(p))
        play_input_update(s)
    }
    platform.window_set_relative_mouse(p,true)
    platform.input_inject(p,platform.Key_Event{key=.W,down=true})
    key(&s,p,.Tab,true)
    testing.expect(t,!s.play_chat_open && !ai.chat_open && !s.play_input_released && !app.game_input_blocked)
    game_frame(&s)
    testing.expect(t,.Tab in world.input.keys_down && .W in world.input.keys_down)
    play_tab_take(&s)
    testing.expect(t,.Tab not_in app.ui_input.keys_pressed && .Tab not_in app.ui_input.keys_down,"the Tab of the game does not move the focus of the editor's panels")
    // The AI action, or a chat asked from elsewhere, does not open it either.
    play_chat_set(&s,true)
    testing.expect(t,!s.play_chat_open && !ai.chat_open && platform.window_relative_mouse(p))
    key(&s,p,.Tab,false)

    play_pause(&s,true)
    key(&s,p,.Tab,true)
    testing.expect(t,s.play_chat_open && ai.chat_open && ai.focus)
    testing.expect(t,gui.layout.left_open && gui.layout.library_tab==.Ai)
    testing.expect(t,s.play_input_released && app.game_input_blocked && !platform.window_relative_mouse(p))
    testing.expect(t,.Tab not_in app.ui_input.keys_repeated)
    shortcuts_run(&s,{.Tab},{})
    testing.expect(t,gui.layout.left_open,"Tab is not the key of the content browser in the pause")
    key(&s,p,.Tab,false)
    ctx.edit.id=0x1234
    play_pause(&s,false)
    testing.expect(t,!s.play_chat_open && !ai.chat_open && !gui.layout.left_open && ctx.edit.id==0)
    testing.expect(t,s.mode==.Play && !s.play_input_released && !platform.window_relative_mouse(p))
    // Playing again the mouse is the game's, which captures it in its frame.
    testing.expect(t,app.game_mouse_off,"the frame that resumed is still the editor's")
    key(&s,p,.Tab,false)
    testing.expect(t,!app.game_mouse_off)
    // Released, Tab is for the panel that has the focus, and the game gets none of it.
    play_release_input(&s)
    key(&s,p,.Tab,true)
    play_tab_take(&s)
    testing.expect(t,app.game_input_blocked && .Tab in app.ui_input.keys_pressed,"with the input released Tab is the editor's")
}
