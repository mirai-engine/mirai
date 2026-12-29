package gui

import "core:fmt"
import "core:testing"
import "mirai:asset"
import "mirai:std/serial"
import "mirai:core"
import scene_lib "mirai:engine/scene"
import audio "mirai:engine/audio"
import inp "mirai:engine/input"
import render "mirai:engine/render"
import volume "mirai:engine/volume"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:ui"

// What a HUD on the body of a player shows.
@(private)
Player_Test_Hud :: struct {coins:i32,goal:core.Entity,point:[3]f32}

// The world of a split window: the seats, the bodies they drive with a HUD
// on each, and what a frame of the interfaces reads.
@(private)
@(test_world)
Players_Test_World :: struct {
    using world:Test_World,
    screens:core.Table(UI_Screen),
    widgets:core.Table(World_Widget),
    worlds:core.Table(core.World_Transform),
    hidden:core.Table(render.Hidden),
    parents:core.Table(core.Parent),
    meshes:core.Table(render.Mesh_Renderer),
    seats:core.Table(inp.Seat),
    moves:core.Table(inp.Move_Input),
    cameras:core.Table(render.Camera),
    view_volumes:core.Table(render.View_Volume),
    volumes:core.Table(volume.Volume),
    huds:core.Table(Player_Test_Hud),
}

@(private="file") HUD_ID :: base.Asset_Id{0x4d,1}

@(private="file")
Players_Fixture :: struct {
    w:Players_Test_World,
    assets:host.Assets,
    app:host.App,
    gui:Gui,
    state:inp.Seats,
    bindings:inp.Input_Map,
    actions:inp.Frame_Actions,
    requests:UI_Requests,
    signals:scene_lib.Signal_Requests,
    effects:UI_Effects,
    sounds:audio.Sound_Requests,
    seat_requests:inp.Seat_Requests,
    contexts:inp.Input_Contexts,
    context_requests:inp.Context_Requests,
    problems:core.Problems,
    frame:core.Frame_Time,
    draws:render.Draw_Transforms,
}

// One frame of the interfaces of the world, as the loop runs its ui phase.
@(private="file")
players_frame :: proc(f:^Players_Fixture) {
    w:=&f.w
    world:=core.world_read(test_world_ref(w))
    frame_begin({
        world=world,screens=core.read(&w.screens),widgets=core.read(&w.widgets),
        regions={volumes=core.read(&w.volumes),worlds=core.read(&w.worlds),parents=core.read(&w.parents)},
        hidden=core.read(&w.hidden),meshes=core.read(&w.meshes),
        settings=UI_SETTINGS_DEFAULT,preferences=UI_PREFERENCES_DEFAULT,
        seat_state=core.ref(&f.state),seats=core.read(&w.seats),moves=core.read(&w.moves),
        bindings=core.ref(&f.bindings),actions=core.ref(&f.actions),cameras=core.read(&w.cameras),
        view_volumes=core.read(&w.view_volumes),
        requests=&f.requests,effects=&f.effects,sounds=&f.sounds,gui=&f.gui,app=&f.app,
        problems=&f.problems,frame=f.frame,draws=core.ref(&f.draws),
    },false)
    widgets_build(test_world_ref(w),&f.gui,&f.app,&f.problems)
}

@(private="file")
players_frame_end :: proc(f:^Players_Fixture) {
    gui_frame_end(&f.gui,&f.app,{},core.ref(&f.state),core.read(&f.w.seats),&f.seat_requests,
        core.ref(&f.contexts),&f.context_requests,&f.problems,core.read(&f.w.screens))
}

// The texts a context drew in the frame it is building.
@(private="file")
context_shows :: proc(ctx:^ui.Context,text:string) -> bool {
    if ctx==nil {return false}
    for &paint in ctx.paints[:ctx.paint_count] {if paint.text==text {return true}}
    return false
}

// A UI_Screen that names no player, on the body a seat drives, shows in the
// part of the window of the player of that seat: with two local players each
// HUD is built in the context of its own, with the values of its own body,
// and nothing of them in the window's. A body nobody drives, or one a player
// of another end drives, shows none; a screen on any other entity is the
// window's. With one player the bodies' are the window's too. Idle, every
// context shows its last frame again.
@(test)
a_screen_on_the_body_of_a_player_shows_in_the_part_of_that_player :: proc(t:^testing.T) {
    f:=new(Players_Fixture)
    defer free(f)
    hud :: `{"version":1,"id":"000000000000004d0000000000000001","nodes":[
        {"name":"hud","kind":"Box","bind_visible":"Player_Test_Hud.coins","children":[
        {"name":"coins","kind":"Text","look":{"size":14,"color":"#ffffff"},"text":"{Player_Test_Hud.coins}"}]}]}`
    defer players_destroy(f)
    if !players_init(t,f,hud) {return}
    w:=&f.w
    seats:[2]core.Entity
    bodies:[2]core.Entity
    for slot in 0..<2 {
        seats[slot],bodies[slot]=core.create(&w.entities),core.create(&w.entities)
        core.add(&w.seats,seats[slot],inp.Seat{slot=u8(slot),body=bodies[slot]})
        core.add(&w.screens,bodies[slot],UI_Screen{asset=HUD_ID})
        core.add(&w.huds,bodies[slot],Player_Test_Hud{coins=i32(3+4*slot)})
    }
    // A body no player drives, which its AI asks to move, one a player of another end drives, the
    // body of a player away (its seat is off) and the screen of the scene.
    empty,other,remote,scene:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    away,left:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.moves,empty,inp.Move_Input{world_velocity=true})
    core.add(&w.screens,empty,UI_Screen{asset=HUD_ID})
    core.add(&w.huds,empty,Player_Test_Hud{coins=50})
    core.add(&w.seats,other,inp.Seat{slot=1,remote=true,body=remote})
    core.add(&w.seats,away,inp.Seat{body=left})
    core.add(&w.screens,remote,UI_Screen{asset=HUD_ID})
    core.add(&w.huds,remote,Player_Test_Hud{coins=60})
    core.add(&w.screens,scene,UI_Screen{asset=HUD_ID})
    core.add(&w.huds,scene,Player_Test_Hud{coins=90})
    test_world_settle(w)
    core.raw_disable(core.raw(&w.seats),away)
    test_world_settle(w)

    inp.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&f.state,&f.problems)
    defer core.value_free(&f.state,type_info_of(inp.Seats))
    owner :: proc(w:^Players_Test_World,state:core.Ref(inp.Seats),e:core.Entity) -> (slot:int,owned,local:bool) {
        return screen_owner(core.read(&w.seats),state,core.read(&w.moves),core.read(&w.parents),e)
    }
    Case :: struct {e:core.Entity,slot:int,owned,local:bool}
    cases:=[]Case{{bodies[0],0,true,true},{bodies[1],1,true,true},{seats[1],1,true,true},{empty,0,true,false},{remote,1,true,false},{left,0,true,false},{scene,0,false,false},{core.NONE,0,false,false},{core.entity_make(900,3),0,false,false}}
    for c in cases {
        slot,owned,local:=owner(w,core.ref(&f.state),c.e)
        testing.expectf(t,slot==c.slot && owned==c.owned && local==c.local,"entity %v: slot %d owned %v local %v",c.e,slot,owned,local)
    }

    f.state.local_count=2
    players_frame(f)
    first,second,window:=&f.gui.surfaces[1],&f.gui.surfaces[2],&f.gui.surfaces[0]
    if !testing.expect(t,first.open && second.open && window.open,"Each player and the window build their own") {
        for &problem in f.problems.entries[:f.problems.count] {testing.expectf(t,false,"%s: %s",base.text_get(problem.code[:]),base.text_get(problem.text[:]))}
        players_frame_end(f)
        return
    }
    testing.expect(t,context_shows(first.ctx,"3") && !context_shows(first.ctx,"7"),"The first player sees the HUD of its body")
    testing.expect(t,context_shows(second.ctx,"7") && !context_shows(second.ctx,"3"),"The second player sees the HUD of its own")
    testing.expect(t,context_shows(window.ctx,"90") && !context_shows(window.ctx,"3") && !context_shows(window.ctx,"7"),"The screen of the scene is the window's")
    for s in ([]^Surface{first,second,window}) {testing.expect(t,!context_shows(s.ctx,"50") && !context_shows(s.ctx,"60"),"A body no local player drives shows no screen")}
    testing.expect(t,first.rect!=second.rect && first.rect.z<f32(800) && second.rect.z<f32(800),"Each is built in its part of the window")
    for entry in f.gui.plan {
        want:=0
        if entry.entity==bodies[0] {want=1} else if entry.entity==bodies[1] {want=2}
        testing.expect_value(t,entry.player,want)
    }
    testing.expect_value(t,len(f.gui.plan),3)
    players_frame_end(f)

    // Idle: once nothing of a frame differs from the last, no context is built.
    skipped:=f.gui.skipped
    for _ in 0..<4 {
        players_frame(f)
        players_frame_end(f)
    }
    left_revision,right_revision:=first.layer.revision,second.layer.revision
    testing.expect(t,left_revision!=0 && right_revision!=0 && left_revision!=right_revision)
    before:=f.gui.skipped
    players_frame(f)
    testing.expect(t,first.skipped && second.skipped && window.skipped && !first.open && !second.open,"Idle, each context shows its last frame")
    players_frame_end(f)
    testing.expect(t,first.layer.revision==left_revision && second.layer.revision==right_revision)
    testing.expect(t,f.gui.skipped==before+3 && before>skipped,"The frames skipped are counted")

    // What one body shows changes: its player builds again, the other does not.
    core.edit(&w.huds,bodies[1]).coins=8
    test_world_settle(w)
    players_frame(f)
    testing.expect(t,second.open && context_shows(second.ctx,"8") && first.skipped,"Only the player whose HUD changed is built")
    players_frame_end(f)

    testing.expect(t,first.layer.revision==left_revision && second.layer.revision>right_revision)

    // One player: the screen of its body is the window's.
    f.state.local_count=1
    players_frame(f)
    testing.expect(t,window.open && context_shows(window.ctx,"3") && context_shows(window.ctx,"90") && !context_shows(window.ctx,"8"),"With one player the HUD of its body is in the window")
    testing.expect(t,!first.open && !second.open)
    players_frame_end(f)

    // The game asks for its cursor only while it has the input: otherwise the editor's shows.
    Cursor_Case :: struct {blocked,mouse_off,want:bool}
    for c in ([]Cursor_Case{{want=true},{blocked=true},{mouse_off=true}}) {
        f.app.cursor={}
        f.app.game_input_blocked,f.app.game_mouse_off=c.blocked,c.mouse_off
        players_frame(f)
        gui_frame_end(&f.gui,&f.app,{hidden=true},core.ref(&f.state),core.read(&f.w.seats),
            &f.seat_requests,core.ref(&f.contexts),&f.context_requests,&f.problems,
            core.read(&w.screens))
        testing.expectf(t,f.app.cursor.game_hidden==c.want,"blocked %v, mouse off %v: the game hides the cursor %v",c.blocked,c.mouse_off,f.app.cursor.game_hidden)
    }
    f.app.game_input_blocked,f.app.game_mouse_off=false,false

    // The editor view moves, captures the full drawable and returns without a window resize.
    for area in ([][4]i32{{44,84,700,300},{24,64,700,300},{},{24,64,700,300}}) {
        f.app.scene=area
        players_frame(f)
        testing.expect(t,window.open && context_shows(window.ctx,"3"),"The idle HUD follows the view")
        testing.expect_value(t,window.key.rect,window.rect)
        players_frame_end(f)
    }

    // Hiding a root releases a modal screen even when its entity stays enabled.
    screen:=core.edit(&w.screens,scene)
    screen.input,screen.pause=.Modal,true
    for coins in ([]i32{90,0,0,90}) {
        core.edit(&w.huds,scene).coins=coins
        test_world_settle(w)
        players_frame(f)
        players_frame_end(f)
        testing.expect_value(t,f.gui.pausing,coins!=0)
        testing.expect_value(t,f.gui.modal_up,coins!=0)
    }
}

@(private="file")
players_init :: proc(t:^testing.T,f:^Players_Fixture,hud:string) -> bool {
    root:=base.test_folder(t,"gui-players")
    if root=="" {return false}
    path:=fmt.tprintf("%s/hud.ui",root)
    testing.expect(t,serial.file_write_atomic(path,transmute([]u8)hud)==.None) or_return
    testing.expect(t,host.assets_init(&f.assets,{root=root,capacity=8})) or_return
    host.assets_scan(&f.assets)
    f.app={assets=&f.assets,allocator=context.allocator,drawable={800,400},density=1}
    f.frame.alpha=1
    f.app.ui_input={size={800,400},scale=1,dt=1.0/60,pointer_absent=true}
    testing.expect(t,ui.font_init(&f.app.ui_font,nil,nil,1,f.app.allocator,on_demand=true)) or_return
    test_world_init(t,&f.w) or_return
    f.app.info=test_world_info(&f.w)
    return true
}

@(private="file")
players_destroy :: proc(f:^Players_Fixture) {
    render.draw_transforms_free(&f.draws)
    gui_free(&f.gui)
    delete(f.requests.items);delete(f.effects.items);delete(f.seat_requests.items)
    delete(f.context_requests.items);delete(f.signals.items)
    if f.app.info!=nil {test_world_destroy(&f.w)}
    ui.font_destroy(&f.app.ui_font)
    host.app_content_destroy(&f.app)
    host.app_texts_destroy(&f.app)
    host.assets_destroy(&f.assets)
}

@(test)
screen_and_world_buttons_send_signals_to_live_targets :: proc(t:^testing.T) {
    hud :: `{"version":1,"id":"000000000000004d0000000000000001","nodes":[
        {"kind":"Box","width":"grow","height":"grow","direction":"column","children":[
          {"kind":"Button","width":"grow","height":"grow","bind_target":"Player_Test_Hud.goal",
           "signal":{"action":"Activate","component":1,"index":2}},
          {"kind":"Button","width":"grow","height":"grow","bind_target":"Player_Test_Hud.goal",
           "signal":{"action":"Toggle"}},
          {"kind":"Button","width":"grow","height":"grow","signal":{"action":"Reset"}},
          {"kind":"Button","width":"grow","height":"grow","signal":{"action":"Deactivate"}}
        ]}]}`
    for panel in ([2]bool{false,true}) {
        f:=new(Players_Fixture)
        defer free(f)
        defer players_destroy(f)
        if !players_init(t,f,hud) {return}
        w:=&f.w
        owner,goal:=core.create(&w.entities),core.create(&w.entities)
        core.add(&w.huds,owner,Player_Test_Hud{goal=goal})
        if panel {
            f.app.camera={forward={0,0,-1},up={0,1,0},fov_y=90}
            core.add(&w.widgets,owner,World_Widget{asset=HUD_ID,size={800,400},pivot=.Center,
                                                  facing=.Billboard,scale=0.01})
            core.add(&w.worlds,owner,core.World_Transform{transform={position={0,0,-2}}})
        } else {core.add(&w.screens,owner,UI_Screen{asset=HUD_ID})}
        test_world_settle(w)
        f.app.ui_input.pointer_absent=false
        events:UI_Events
        defer delete(events.items)
        clock:=core.CLOCK_DEFAULT
        for expected,i in ([]scene_lib.Signal{
            {owner,goal,scene_lib.SIGNAL_MOVER,.Activate,2},{owner,goal,0,.Toggle,-1},
            {owner,owner,0,.Reset,-1},{owner,owner,0,.Deactivate,-1},{},
        }) {
            if expected=={} {
                core.edit(&w.huds,owner).goal=core.entity_make(core.entity_index(goal),77)
                test_world_settle(w)
            }
            for tick in 0..<3 {
                input:=&f.app.ui_input
                input.pointer={400,50+100*f32(i%4)}
                input.down,input.pressed,input.released={},{},{}
                if tick==1 {input.down,input.pressed={.Left},{.Left}}
                if tick==2 {input.released={.Left}}
                players_frame(f)
                players_frame_end(f)
            }
            testing.expect_value(t,len(f.signals.items),0)
            gui_events_frame(&events,&f.gui,core.ref(&clock))
            tick:=u64(i+1)
            for replay in ([2]bool{false,true}) {
                gui_events_deliver(&events,&f.gui,{tick=tick,resimulating=replay},&f.signals)
                if testing.expectf(t,len(f.signals.items)==int(expected!={}),
                    "panel %v, button %d, problems %d",panel,i,f.problems.count) && expected!={} {
                    testing.expect_value(t,f.signals.items[0],expected)
                }
                clear(&f.signals.items)
            }
        }
    }
}

// A panel in the world is where the frame draws its entity: between the ticks around it, and with
// the placement the frame gives it, as a bone of the arms in view, or gives what it hangs from.
@(test)
a_world_widget_is_where_the_frame_draws_its_entity :: proc(t:^testing.T) {
    hud :: `{"version":1,"id":"000000000000004d0000000000000001","nodes":[{"kind":"Box","width":10,"height":10}]}`
    f:=new(Players_Fixture)
    defer free(f)
    defer players_destroy(f)
    if !players_init(t,f,hud) {return}
    w:=&f.w
    f.app.camera={forward={0,0,-1},up={0,1,0},fov_y=90}
    bone,panel:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.widgets,panel,World_Widget{asset=HUD_ID,size={80,40},pivot=.Center,facing=.Billboard,scale=0.01})
    core.add(&w.parents,panel,core.Parent{entity=bone})
    at :: proc(x:f32) -> mm.Transform {return {position={x,0,-2},rotation=1,scale=1}}
    core.add(&w.worlds,bone,core.World_Transform{transform=at(0.2),previous=at(0)})
    core.add(&w.worlds,panel,core.World_Transform{transform=at(0.3),previous=at(0.1)})
    test_world_settle(w)
    for c in ([]struct {alpha:f32,drawn:core.Entity,x,want:f32}{
        {1,core.NONE,0,0.3},{0.5,core.NONE,0,0.2},{0.5,panel,0.7,0.7},{0.5,bone,0.6,0.7},
    }) {
        f.frame.alpha=c.alpha
        core.entity_map_clear(&f.draws.roots)
        if c.drawn!=core.NONE {core.entity_map_put(&f.draws.roots,c.drawn,render.Draw_Transform{transform=at(c.x)})}
        players_frame(f)
        if testing.expect_value(t,len(f.gui.plan),1) {
            testing.expectf(t,abs(f.gui.plan[0].panel.position.x-c.want)<1e-5,"%v: %v",c,f.gui.plan[0].panel.position)
        }
        testing.expect(t,f.gui.surfaces[0].open,"one that moved is built again")
        players_frame_end(f)
    }
}

@(test)
markers_follow_transform_camera_and_position_without_world_panels :: proc(t:^testing.T) {
    hud :: `{"version":1,"id":"000000000000004d0000000000000001","nodes":[
        {"kind":"Box","children":[
            {"name":"entity","kind":"WorldMarker","bind_target":"Player_Test_Hud.goal",
             "text":"Airlock","show_distance":true,"clamp_to_screen":true,"margin":12},
            {"name":"point","kind":"WorldMarker","bind_position":"Player_Test_Hud.point",
             "text":"Exit","show_distance":true}]}]}`
    f:=new(Players_Fixture)
    defer free(f)
    defer players_destroy(f)
    if !players_init(t,f,hud) {return}
    w:=&f.w
    owner,goal:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.huds,owner,Player_Test_Hud{goal=goal,point={0,0,-3}})
    core.add(&w.screens,owner,UI_Screen{asset=HUD_ID})
    core.add(&w.worlds,goal,core.World_Transform{transform={position={0,0,-10}}})
    test_world_settle(w)
    f.app.camera={forward={0,0,-1},up={0,1,0},fov_y=90}
    for i in 0..<4 {
        if i==1 {core.edit(&w.worlds,goal).position={0,0,5}}
        if i==2 {f.app.camera.forward.z=1}
        if i==3 {core.edit(&w.huds,owner).goal=core.entity_make(core.entity_index(goal),44)}
        test_world_settle(w)
        players_frame(f)
        ctx:=f.gui.surfaces[0].ctx
        testing.expect_value(t,context_shows(ctx,"Airlock"),i!=3)
        testing.expect_value(t,context_shows(ctx,"Exit"),i<2)
        testing.expect_value(t,context_shows(ctx,"10 m"),i==0)
        testing.expect_value(t,context_shows(ctx,"5 m"),i==1 || i==2)
        bearing:=false
        for &p in ctx.paints[:ctx.paint_count] {bearing||=p.kind==.Bearing}
        testing.expect_value(t,bearing,i==1)
        players_frame_end(f)
        if i<3 {
            instance:=instance_find(&f.gui,owner,0)
            tree:=&f.gui.plan[0].content.tree
            rect,seen:=screen_node_rect(ctx,tree,&instance.instance,owner,1)
            testing.expect(t,seen && rect.w>0 && rect.h>0)
            if i==1 {
                testing.expect_value(t,rect.y+rect.h,f32(388))
            } else {
                testing.expect(t,abs(rect.x+rect.w*0.5-400)<=1 && abs(rect.y+rect.h*0.5-200)<=1)
            }
        }
    }
}

@(test)
paused_clicks_do_not_send_signals_on_resume :: proc(t:^testing.T) {
    gui:Gui
    events:UI_Events
    signals:scene_lib.Signal_Requests
    defer {delete(gui.pending);delete(events.items);delete(signals.items)}
    clock:=core.Clock{paused=true}
    for i in 0..<3 {
        append(&gui.pending,UI_Event{kind=.Clicked,signal={target=core.entity_make(1,1)}})
        gui_events_frame(&events,&gui,core.ref(&clock))
        testing.expect(t,len(gui.pending)==0 && len(events.items)==i+1)
    }
    clock.paused=false
    for replay in ([2]bool{false,true}) {
        gui_events_deliver(&events,&gui,{tick=1,resimulating=replay},&signals)
        testing.expect(t,len(signals.items)==0 && gui.delivered_count==0)
    }
}

@(test)
closing_a_pause_screen_returns_the_mouse_and_gameplay_on_the_next_tick :: proc(t:^testing.T) {
    hud :: `{"version":1,"id":"000000000000004d0000000000000001","nodes":[
        {"kind":"Box","width":"grow","height":"grow","bind_visible":"Player_Test_Hud.coins",
         "children":[{"kind":"Button","name":"resume","width":"grow","height":"grow",
                      "set":{"Player_Test_Hud.coins":0}}]}]}`
    LOOK :: inp.Action(0)
    ESCAPE :: inp.Action(1)
    MENU :: inp.Input_Context(1)
    f:=new(Players_Fixture)
    defer free(f)
    defer players_destroy(f)
    if !players_init(t,f,hud) {return}
    w:=&f.w
    seat,body,screen:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.seats,seat,inp.Seat{body=body})
    core.add(&w.screens,screen,UI_Screen{asset=HUD_ID,input=.Modal,pause=true})
    core.add(&w.huds,screen,Player_Test_Hud{})
    test_world_settle(w)
    inp.input_map_action(&f.bindings,LOOK,.Axis2)
    inp.input_map_bind(&f.bindings,LOOK,inp.binding_mouse_delta())
    inp.input_map_action(&f.bindings,ESCAPE,.Button)
    f.bindings.actions[ESCAPE]=menu_action_defaults()[.Menu]
    inp.input_map_compile(&f.bindings)
    runtime:inp.Seat_States
    defer core.value_free(&runtime,type_info_of(inp.Seat_States))
    defer core.value_free(&f.state,type_info_of(inp.Seats))
    clock:=core.CLOCK_DEFAULT
    requests:core.Clock_Requests
    defer delete(requests.queue.items)
    events:UI_Events
    defer delete(events.items)
    tick :: proc(f:^Players_Fixture,runtime:^inp.Seat_States,network:^core.Network) {
        w:=&f.w
        es:=core.ref(&w.entities)
        run:=inp.Run_Players{count=1}
        inp.input_contexts(es,core.read(&w.seats),runtime,&f.contexts,&f.context_requests,
            &f.problems)
        inp.input_seats({entities=&w.entities},&f.app,&w.seats,&f.state,&run,runtime,
            {mouse_delta={3,0}},{},core.ref(&f.bindings),core.ref(network),nil,{dt=1.0/60})
        inp.input_drive(es,&w.moves,&w.seats,&f.state,runtime,&f.seat_requests,
            core.ref(network),nil,nil,nil,{},&f.problems)
    }
    frame :: proc(f:^Players_Fixture,clock:^core.Clock,r:^core.Clock_Requests,n:^core.Network,
                  runtime:^inp.Seat_States,escape:=false) {
        input:core.Frame_Input
        if escape {input.keys_down,input.keys_pressed={.Escape},{.Escape}}
        seats:=core.read(&f.w.seats)
        inp.input_frame_actions_update(core.ref(&f.bindings),&f.actions,input,
            core.ref(&f.state),seats,core.ref(runtime),{dt=1.0/60})
        players_frame(f)
        players_frame_end(f)
        gui_window_apply(&f.gui,&f.app,{actions=core.ref(&f.actions),base=ESCAPE},{base=LOOK},
            seats,core.ref(&f.state),core.ref(runtime),core.ref(&f.bindings),
            core.ref(clock),r,core.ref(n))
        core.clock_requests(r,clock,core.ref(n),&f.problems)
    }
    Case :: struct {role:core.Network_Role,ctx:inp.Input_Context,frames:int,click:bool}
    for c in ([]Case{
        {.Standalone,inp.CONTEXT_BASE,1,false}, {.Standalone,inp.CONTEXT_BASE,320,true},
        {.Standalone,MENU,320,false}, {.Client,MENU,320,true}, {.Server,inp.CONTEXT_BASE,320,false},
    }) {
        network:=core.Network{role=c.role}
        tick(f,&runtime,&network)
        core.edit(&w.screens,screen).input_context=c.ctx
        core.edit(&w.huds,screen).coins=1
        test_world_settle(w)
        pointer:=&f.app.ui_input
        pointer.pointer_absent=!c.click
        pointer.pointer={400,200}
        for i in 0..<c.frames {
            if i>0 && !clock.paused {tick(f,&runtime,&network)}
            frame(f,&clock,&requests,&network,&runtime,!c.click && i==c.frames-1)
        }
        testing.expect_value(t,clock.paused,c.role==.Standalone)
        testing.expect(t,f.gui.modal_up && f.gui.pausing)
        saved_blocks,saved_contexts:=f.state.blocks,f.contexts
        if c.click {
            pointer.down,pointer.pressed={.Left},{.Left}
            frame(f,&clock,&requests,&network,&runtime)
            pointer.down,pointer.pressed,pointer.released={},{},{.Left}
            frame(f,&clock,&requests,&network,&runtime)
            pointer.released={}
        }
        gui_events_frame(&events,&f.gui,core.ref(&clock))
        if menu_pressed(core.ref(&events)) {core.edit(&w.huds,screen).coins=0}
        clear(&events.items)
        test_world_settle(w)
        frame(f,&clock,&requests,&network,&runtime)
        testing.expect(t,!clock.paused && !f.gui.pausing && !f.gui.modal_up)
        testing.expect_value(t,f.seat_requests.dropped,0)
        testing.expect_value(t,f.context_requests.dropped,0)
        tick(f,&runtime,&network)
        frame(f,&clock,&requests,&network,&runtime)
        source:=inp.seat_runtime(core.ref(&runtime),seat)
        testing.expect(t,source.blocked==0 && source.contexts.count==0)
        testing.expect(t,!inp.in_context(&f.contexts,screen))
        testing.expect(t,mouse_wanted(core.read(&w.seats),&f.state,core.ref(&runtime),
            &f.bindings,LOOK,f.gui.modal_up))
        testing.expect_value(t,inp.seat_action(core.ref(&runtime),seat,LOOK).vector,[2]f32{3,0})
        testing.expect_value(t,f.problems.count,0)

        // A correction restores the tick's input state, but the UI stays closed.
        if c.role!=.Standalone {
            f.state.blocks,f.contexts=saved_blocks,saved_contexts
            tick(f,&runtime,&network)
            testing.expect(t,source.blocked!=0 || source.contexts.count!=0)
            inp.input_block(&f.seat_requests,body,core.NONE)
            inp.input_context_enter(&f.context_requests,body,core.NONE,MENU,modal=true)
            tick(f,&runtime,&network)
            frame(f,&clock,&requests,&network,&runtime)
            tick(f,&runtime,&network)
            testing.expect(t,inp.blocking(core.ref(&f.state),body))
            testing.expect(t,inp.in_context(&f.contexts,body))
            inp.input_unblock(&f.seat_requests,body)
            inp.input_context_leave(&f.context_requests,body)
            tick(f,&runtime,&network)
            testing.expect(t,source.blocked==0 && source.contexts.count==0)
        }
    }
}
