package editor

import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:core"
import input "mirai:engine/input"
import "mirai:host"
import "mirai:platform"
import "mirai:std/subprocess"
import gpu "mirai:render"
import "mirai:ui"

@(test)
an_embedded_player_draws_its_image_without_a_tint :: proc(t:^testing.T) {
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    renderer:=new(gpu.Renderer)
    defer free(renderer)
    append(&renderer.textures.textures,1)
    defer delete(renderer.textures.textures)
    renderer.textures.count=1
    app:=host.App{renderer=renderer}
    gui:=Editor_Ui{ctx=&ctx}
    processes:=Player_Processes{embedded=true,opened=true,first=1,count=1}
    processes.processes[0].handle.pid=1
    processes.processes[0].images[0]=1
    s:=Session{app=&app,gui=&gui,processes=&processes}
    player_surface_line(&s,&processes.processes[0],"frame 0")
    ui.frame_begin(&ctx,{size={1280,800},pointer_absent=true})
    player_processes_view_build(&s)
    testing.expect_value(t,player_process_at(&s,{960,400}),1)
    processes.processes[0].handle.pid=0
    testing.expect_value(t,player_process_at(&s,{960,400}),0)
    frame:=ui.frame_end(&ctx)
    for v in frame.vertices {
        if ui.quad_kind(v.quad)!=.Image {continue}
        testing.expect(t,v.color=={1,1,1,1})
        return
    }
    testing.expect(t,false,"the frame has a label but no player image")
}

@(test)
an_embedded_player_waits_for_a_fresh_click_after_losing_pointer_focus :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    read,write,err:=os.pipe()
    if !testing.expect(t,err==nil) {return}
    defer os.close(read)
    defer os.close(write)
    app:=host.App{platform=p,density=1}
    ctx:=ui.Context{size={1000,600}}
    gui:=Editor_Ui{ctx=&ctx}
    processes:=Player_Processes{opened=true,embedded=true,first=1,count=1}
    process:=&processes.processes[0]
    process.handle.pid,process.handle.stdin=1,write
    process.asked,process.relative={500,600},true
    s:=Session{mode=.Play,gui=&gui,app=&app,processes=&processes}
    update :: proc(t:^testing.T,s:^Session,read:^os.File,want:string,captured:bool) {
        app:=s.app
        platform.frame_begin(app.platform)
        app.ui_input=host.ui_input_from_platform(platform.input_frame(app.platform))
        play_input_update(s)
        player_processes_input(s)
        testing.expect_value(t,player_processes_captured(s),captured)
        testing.expect_value(t,platform.window_relative_mouse(app.platform),captured)
        ready,_:=subprocess.pipe_has_data(read)
        if !testing.expect_value(t,ready,want!="") || !ready {return}
        buffer:[256]u8
        n,_:=os.read(read,buffer[:])
        testing.expect_value(t,string(buffer[:n]),want)
    }
    for kind in ([]platform.Window_Event_Kind{.Focus_Lost,.Mouse_Left}) {
        platform.input_inject(p,platform.Mouse_Button_Event{button=.Left,down=true,position={750,200}})
        update(t,&s,read,"focus 1\n",true)
        platform.input_inject(p,platform.Mouse_Motion_Event{delta={120,40}})
        platform.input_inject(p,platform.Mouse_Button_Event{button=.Left,position={820,230}})
        update(t,&s,read,"",true)
        platform.input_inject(p,platform.Window_Event{kind=kind})
        if kind==.Focus_Lost {platform.input_inject(p,platform.Window_Event{kind=.Focus_Gained})}
        update(t,&s,read,"focus 0\n",false)
        player_surface_line(&s,process,"relative 1")
        update(t,&s,read,"",false)
    }
}

@(test)
player_processes_run_the_game_of_the_library_of_the_editor :: proc(t:^testing.T) {
    app:host.App
    app.density=1
    gui:Editor_Ui
    processes:Player_Processes
    s:=Session{app=&app,gui=&gui,processes=&processes,project_root="/game"}
    s.store.root="/store"
    player_processes_reserve(&s,1,2)
    for embedded in ([2]bool{false,true}) {
        processes.embedded=embedded
        command:=player_process_command(&s,"mirai-player",{"--connect","code"},1,{0,0,1920,1080},true)
        // Attached to this editor, before the arguments of the plugin.
        testing.expect(t,slice.equal(command[:4],[]string{"mirai-player","--attached","--connect","code"}),strings.join(command," ",context.temp_allocator))
        testing.expect(t,slice.contains(command,embedded?"--surface":"--window"),strings.join(command," ",context.temp_allocator))
        testing.expect(t,slice.contains(command,"--gamepad-stdin")==!embedded)
    }
    testing.expect(t,processes.processes[1].asked.x>0,"a surfaced process is told the pixels of its tile")
}

@(test)
each_visible_player_reserves_at_most_one_controller :: proc(t:^testing.T) {
    for c in ([]struct{players:Play_Players,want:host.Gamepad_Sources}{
        {PLAY_PLAYERS_DEFAULT,{1,2,3,4}},
        {{players=1,devices={0=.Keyboard_Mouse}},{}},
        {{players=1,devices={0=.Gamepad_3}},{3,0,0,0}},
        {{players=2},{1,2,0,0}},
        {{players=2,devices={1=.Gamepad_1}},{2,1,0,0}},
        {{players=2,devices={0=.Keyboard_Mouse,2=.Gamepad_1}},{0,1,0,0}},
        {{players=3,devices={0=.Gamepad_4,1=.Gamepad_4}},{4,0,1,0}},
        {{players=4,devices={0=.Gamepad_3,2=.Keyboard_Mouse,3=.Gamepad_1}},{3,2,0,1}},
    }) {
        players:=c.players
        s:=Session{play_players=&players}
        testing.expect_value(t,play_gamepads(&s),c.want)
    }
    // The game playing counts its own seats, not the menu's: a guest plays
    // alone with split screen selected, play.start gives two over a menu of one.
    info:=core.World_Info{storages={{place=.World,type=input.Run_Players}}}
    for c in ([]struct{menu,seats:int,want:host.Gamepad_Sources}{{3,1,{1,2,3,4}},{1,2,{2,1,0,0}}}) {
        menu:=Play_Players{players=c.menu,devices={1=.Gamepad_1}}
        seats:=input.Run_Players{count=c.seats}
        playing:=Session{mode=.Play,info=&info,play_players=&menu}
        playing.runs[0].world=&seats
        testing.expect_value(t,play_gamepads(&playing),c.want)
    }
    players:=Play_Players{players=2,devices={0=.Gamepad_1}}
    play_device_set(&players,1,.Gamepad_1)
    testing.expect(t,players.devices[0]==.Automatic && players.devices[1]==.Gamepad_1)
}

@(test)
two_clients_receive_separate_gamepads_regardless_of_keyboard_focus :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    app:=host.App{platform=p}
    players:=Play_Players{players=1,devices={0=.Keyboard_Mouse,1=.Gamepad_2,2=.Gamepad_1}}
    processes:=Player_Processes{opened=true}
    s:=Session{app=&app,processes=&processes,play_players=&players}
    player_processes_reserve(&s,1,2)
    pipes:[2]^os.File
    defer for file,i in pipes {
        if file!=nil {os.close(file);os.close(processes.processes[i].handle.stdin)}
    }
    for &process,i in processes.processes[:2] {
        read,write,err:=os.pipe()
        if !testing.expect(t,err==nil) {return}
        process.handle.pid,process.handle.stdin=1,write
        pipes[i]=read
        platform.input_inject(p,platform.Gamepad_Device_Event{gamepad=u8(i),connected=true})
        platform.input_inject(p,platform.Gamepad_Axis_Event{gamepad=u8(i),axis=.Left_X,value=f32(i)-0.5})
    }
    platform.frame_begin(p)
    expect_line :: proc(t:^testing.T,file:^os.File,pad:platform.Gamepad_State) {
        buffer,want:[256]u8
        ready,_:=subprocess.pipe_has_data(file)
        if !testing.expect(t,ready) {return}
        n,_:=os.read(file,buffer[:])
        testing.expect_value(t,string(buffer[:n]),host.player_gamepad_line(want[:],pad))
    }
    for embedded,i in ([2]bool{false,true}) {
        processes.focus,processes.embedded=i+1,embedded
        for k in 0..<2 {platform.input_inject(p,platform.Gamepad_Button_Event{gamepad=u8(k),button=.South,down=i==0})}
        platform.frame_begin(p)
        testing.expect_value(t,play_gamepads(&s),host.Gamepad_Sources{})
        for file,k in pipes {expect_line(t,file,platform.input_frame(p).gamepads[1-k])}
    }
    platform.input_inject(p,platform.Gamepad_Device_Event{gamepad=1,connected=false})
    platform.frame_begin(p)
    _=play_gamepads(&s)
    expect_line(t,pipes[0],{})
    ready,_:=subprocess.pipe_has_data(pipes[1])
    testing.expect(t,!ready,"unchanged controllers stay quiet")
    play_device_set(&players,0,.Gamepad_3)
    testing.expect_value(t,play_gamepads(&s),host.Gamepad_Sources{3,0,0,0})
}

@(test)
the_play_menu_has_a_device_choice_for_each_visible_player :: proc(t:^testing.T) {
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    gui:=Editor_Ui{ctx=&ctx}
    players:=PLAY_PLAYERS_DEFAULT
    s:=Session{gui=&gui,play_players=&players}
    for count in 1..=PLAYER_PROCESSES {
        ui.frame_begin(&ctx,{size={800,600},pointer_absent=true})
        if ui.box(&ctx,{width=ui.fixed(215),height=ui.FIT,direction=.Column}) {play_devices_menu(&s,count)}
        frame:=ui.frame_end(&ctx)
        testing.expect(t,!frame.overflow && ctx.stats.layout_errors==0)
        for i in 1..=PLAYER_PROCESSES {
            _,found:=ui.widget_rect(&ctx,ui.id(&ctx,"run_device",i))
            testing.expect_value(t,found,i<=count)
        }
    }
}
