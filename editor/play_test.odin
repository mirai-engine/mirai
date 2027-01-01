package editor

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import "mirai:editor/history"
import "mirai:host"
import "mirai:platform"
import mm "mirai:std/math"

@(test_world)
Play_Test_World :: struct {
    using world:Test_World,
    using scene_tables:Test_Scene,
    time:core.Time,
    frame:core.Frame_Time,
    input:core.Input,
    view:core.View,
    ticks:Play_Test_Ticks,
}

Play_Test_Ticks :: struct {count,ui,render:int}

// The ticks of a World, to write: its revision moves, as when a function of the loop receives it.
play_test_ticks :: proc(data,app:rawptr) -> ^Play_Test_Ticks {
    return core.world_storage_of(core.world_ref(data,(cast(^host.App)app).info),Play_Test_Ticks)
}

play_test_tick :: proc(data,shared,editor,app:rawptr) {play_test_ticks(data,app).count+=1}

// An editor without a window or a renderer over a world with one entity, and
// a game loop that counts its ticks.
Play_Test :: struct {
    p:^platform.Platform,
    info:core.World_Info,
    app:host.App,
    data:rawptr,
    original:core.Entity,
    using edited:Test_Session,
}

@(deferred_out=play_test_close)
play_test_open :: proc(t:^testing.T) -> ^Play_Test {
    f:=new(Play_Test)
    ok:bool
    f.info,ok=test_info(t,Play_Test_World)
    if !ok {free(f);return nil}
    error:platform.Error
    f.p,error=platform.create({headless=true,fixed_dt=0.1,pacing=platform.Frame_Pacing{}})
    testing.expect_value(t,error,platform.Error.None)
    if f.p==nil {
        test_info_destroy(&f.info)
        free(f)
        return nil
    }
    f.info.loops[.Game][.Fixed]=play_test_tick
    f.app={info=&f.info,platform=f.p,allocator=context.allocator,tick_dt=1.0/60,max_ticks=8}
    f.data=host.app_world_create(&f.app)
    world:=cast(^Play_Test_World)f.data
    f.original=core.create(&world.entities)
    core.add(&world.ids,f.original,core.Id{1})
    core.add(&world.transforms,f.original,core.Transform{{1,0,0},1,{1,1,1}})
    core.settle(&f.info,f.data,nil)
    f.viewport={orbit=ORBIT_DEFAULT}
    f.gui={layout={left_open=true,right_open=true,library_tab=.Content,bottom_open=true}}
    test_session_open(&f.edited,core.world_ref(f.data,&f.info))
    f.s.app=&f.app
    if !test_commands_open(t,&f.s,&f.commands) {play_test_close(f);return nil}
    return f
}

play_test_close :: proc(f:^Play_Test) {
    if f==nil {return}
    runs_stop(&f.s)
    test_commands_close(&f.s)
    test_session_close(&f.edited)
    delete(f.s.edit_selection.entities)
    host.app_world_scratch_free(&f.app)
    host.app_world_free(&f.app,f.data)
    host.app_content_destroy(&f.app)
    delete(f.app.worlds)
    platform.destroy(f.p)
    test_info_destroy(&f.info)
    free(f)
}

@(test)
headless_skips_only_the_editor_loop_while_recording_or_without_gpu :: proc(t:^testing.T) {
    f:=play_test_open(t);if f==nil {return}
    projects:Projects
    processes:Player_Processes
    f.s.projects,f.s.processes,f.s.headless=&projects,&processes,true
    f.info.loops[.Game][.Ui]=proc(data,shared,editor,app:rawptr) {
        play_test_ticks(data,app).ui+=1
    }
    f.info.loops[.Editor][.Render]=proc(data,shared,editor,app:rawptr) {
        play_test_ticks(data,app).render+=1
    }
    for mode in ([]struct{no_gpu:bool,recording:[2]i32,draws:int}{
        {true,{},0},{false,{640,480},0},{false,{},1},
    }) {
        f.s.no_gpu,f.s.recording=mode.no_gpu,mode.recording
        if !testing.expect(t,play_start(&f.s)) {return}
        play_pause(&f.s,true,stepped=true)
        r:=run_find(&f.s,0)
        r.step=true
        platform.frame_begin(f.p)
        session_loops(&f.s)
        ticks:=play_test_ticks(r.world,&f.app)
        testing.expect_value(t,ticks.count,1)
        testing.expect_value(t,ticks.ui,1)
        testing.expect_value(t,ticks.render,mode.draws)
        play_stop(&f.s)
    }
}

@(test)
play_and_simulation_keep_the_document_and_step_exactly_one_tick :: proc(t:^testing.T) {
    f:=play_test_open(t);if f==nil {return}
    s,app,gui,viewport,selection,edits,original,p:=&f.s,&f.app,&f.gui,&f.viewport,&f.selection,&f.edits,f.original,f.p
    world:=cast(^Play_Test_World)f.data
    layout:=gui.layout
    history.selection_set(selection,{original})
    for simulate in ([2]bool{false,true}) {
        testing.expect(t,play_start(s,simulate))
        running:=cast(^Play_Test_World)run_find(s,0).world
        testing.expect(t,running!=world && host.app_world_count(app)==2)
        testing.expect_value(t,gui.layout.left_open,simulate)
        play_pause(s,true)
        platform.frame_begin(p)
        play_input_update(s)
        host.app_input_add(app,{keys_down={.W},keys_pressed={.W}})
        run_find(s,0).step=true
        game_frame(s)
        testing.expect_value(t,running.ticks.count,1)
        testing.expect_value(t,running.time.tick,u64(1))
        testing.expect_value(t,app.stats.ticks_dropped,u64(0))
        testing.expect_value(t,.W in running.input.keys_down,!simulate)
        testing.expect_value(t,world.ticks.count,0)
        game_frame(s)
        testing.expect_value(t,running.ticks.count,1)
        core.edit(&running.transforms,original).position.x=5
        viewport.orbit.target={8,9,10}
        history.selection_clear(selection)
        if simulate {
            history.selection_set(selection,{original})
            // The entry runs between frames, where the calls of agents do.
            testing.expect(t,command_run(s,"apply_simulation"))
            testing.expect(t,run_find(s,0).world==running)
            commands_run(s)
            testing.expect_value(t,entity_local(edited_world(s),original).position.x,f32(5))
            testing.expect_value(t,edits.cursor,1)
            testing.expect(t,history.undo(edits,edited_world(s),selection))
        } else {play_stop(s)}
        testing.expect(t,run_find(s,0)==nil && s.mode==.Edit && host.app_world_count(app)==1)
        testing.expect_value(t,gui.layout,layout)
        testing.expect_value(t,viewport.orbit,ORBIT_DEFAULT)
        testing.expect_value(t,history.selection_active(selection),original)
        testing.expect_value(t,entity_local(edited_world(s),original).position.x,f32(1))
        testing.expect_value(t,world.ticks.count,0)
    }
}

@(test)
the_user_and_agents_play_their_own_runs_at_once :: proc(t:^testing.T) {
    f:=play_test_open(t);if f==nil {return}
    s,app:=&f.s,&f.app
    world:=cast(^Play_Test_World)f.data
    // Two agents open runs of their own: the editor stays in Edit.
    testing.expect(t,play_start(s,false,7) && play_start(s,false,8))
    testing.expect(t,play_start(s,false,7),"a turn that has its run keeps it")
    testing.expect(t,s.mode==.Edit && shown_world(s).data==f.data && running(s))
    first,second:=run_find(s,7),run_find(s,8)
    testing.expect(t,first!=nil && second!=nil && first.world!=second.world && host.app_world_count(app)==3)
    // The user plays besides them: a run of its own, shown.
    testing.expect(t,play_start(s))
    testing.expect(t,!play_start(s),"the user plays one game at a time")
    user:=run_find(s,0)
    testing.expect(t,s.mode==.Play && shown_world(s).data==user.world && host.app_world_count(app)==4)
    a,b,u:=cast(^Play_Test_World)first.world,cast(^Play_Test_World)second.world,cast(^Play_Test_World)user.world
    client:=run_create(s,7,1,1)
    if !testing.expect(t,client!=nil && client.world!=first.world) {return}
    c:=cast(^Play_Test_World)client.world
    // A step advances the entire group, with input only on the target run.
    // The game of the user goes on with the time of the frame.
    runs_tick_ask(s,7,0,{.W},{},{},{})
    platform.frame_begin(f.p)
    play_input_update(s)
    game_frame(s)
    testing.expect_value(t,a.ticks.count,1)
    testing.expect(t,.W in a.input.keys_down)
    testing.expect(t,c.ticks.count==1 && .W not_in c.input.keys_down)
    testing.expect_value(t,b.ticks.count,0)
    testing.expect(t,u.ticks.count>0 && .W not_in u.input.keys_down,"the input of a turn does not reach the game of the user")
    played:=u.ticks.count
    second.step=true
    platform.frame_begin(f.p)
    game_frame(s)
    testing.expect(t,a.ticks.count==1 && b.ticks.count==1 && .W not_in b.input.keys_down && u.ticks.count>played)
    testing.expect_value(t,world.ticks.count,0)
    testing.expect_value(t,c.ticks.count,1)
    runs_tick_ask(s,7,1,{.A},{},{},{})
    platform.frame_begin(f.p)
    game_frame(s)
    testing.expect(t,c.ticks.count==2 && a.ticks.count==2 && b.ticks.count==1)
    testing.expect(t,.A in c.input.keys_down && .A not_in a.input.keys_down && .A not_in u.input.keys_down)
    // A turn that ends takes all its runs. The others go on.
    run_stop(s,7)
    testing.expect(t,run_find(s,7)==nil && run_find(s,8)!=nil && run_find(s,0)!=nil && host.app_world_count(app)==3)
    // Stop ends the game of the user and leaves the agent its own.
    play_stop(s)
    testing.expect(t,s.mode==.Edit && run_find(s,0)==nil && run_find(s,8)!=nil)
    // A change of document ends them all.
    runs_stop(s)
    testing.expect(t,!running(s) && host.app_world_count(app)==1)
}

@(private) @(test_world) Detail_World :: struct {using world:Test_World,view:core.View}

@(test)
pausing_takes_the_game_eye_once_and_stop_restores_the_document_camera :: proc(t:^testing.T) {
    f:=play_test_open(t);if f==nil {return}
    s,v:=&f.s,&f.viewport
    v.size={1280,720}
    v.orbit.target={30,5,-1}
    v.orbit.roll=-.3
    edit:=v.orbit
    if !testing.expect(t,play_start(s)) {return}
    w:=shown_world(s)
    view:=core.world_storage_of(w,core.View)
    game:=core.View{camera=f.original,position={.017,3.42,-5.2},fov=1.371,
        rotation=mm.quat_axis_angle({0,1,0},.72)*mm.quat_axis_angle({1,0,0},-.4)*
                 mm.quat_axis_angle({0,0,1},.13)}
    for stepped in ([2]bool{false,true}) {
        game.position.x+=1
        if stepped {game.fov=175*mm.RAD_PER_DEG}
        view^=game
        if stepped {
            play_pause(s,true,stepped=true)
            view_write(s,w)
            testing.expect(t,view^==game && s.play_stepped)
            s.play_camera_held=true
            view_write(s,w)
            testing.expect(t,view.camera==core.NONE)
        }
        play_pause(s,true)
        testing.expect(t,!s.play_camera_held && !s.play_stepped)
        for _ in 0..<2 {
            viewport_camera(v)
            view_write(s,w)
            testing.expect(t,view.camera==core.NONE && linalg.distance(view.position,game.position)<1e-5 &&
                mm.quat_angle(view.rotation,game.rotation)<1e-5 && view.fov==game.fov)
            testing.expect(t,v.camera.position==view.position &&
                linalg.distance(v.camera.forward,mm.quat_forward(game.rotation))<1e-5 &&
                linalg.distance(v.camera.up,mm.quat_rotate(game.rotation,{0,1,0}))<1e-5)
            testing.expect(t,abs(v.orbit.yaw-.72)<1e-5 && abs(v.orbit.pitch-.4)<1e-5 &&
                abs(v.orbit.roll-.13)<1e-5)
        }
        initial:=view^
        orbit_fly(&v.orbit,{0,0,1},.1,4,false)
        view_write(s,w)
        testing.expect(t,linalg.distance(view.position,game.position+mm.quat_forward(game.rotation)*.4)<1e-5 &&
            view.rotation==initial.rotation && view.fov==initial.fov)
        eye:=view.position
        orbit_look(&v.orbit,{1,0})
        viewport_camera(v)
        view_write(s,w)
        testing.expect(t,linalg.distance(view.position,eye)<1e-5 && view.fov==initial.fov &&
            abs(mm.quat_angle(view.rotation,game.rotation)-VIEW_LOOK_SPEED)<1e-5 &&
            abs(v.orbit.roll-.13)<1e-5)
        orbit_look(&v.orbit,{30,20})
        orbit_fly(&v.orbit,{0,0,1},.1,4,false)
        moved:=v.orbit
        play_pause(s,true)
        view_write(s,w)
        testing.expect(t,view.position==orbit_position(moved) && view.position!=game.position &&
            view.rotation!=game.rotation && s.paused_view==game)
        // A manual step updates the game's detail camera without taking the controls back.
        view^=game
        view.position.z+=1
        view_write(s,w)
        testing.expect(t,v.orbit==moved && s.paused_view.position.z==game.position.z+1)
        if !stepped {
            play_pause(s,false)
            testing.expect(t,s.mode==.Play && v.orbit==moved)
        }
    }
    play_stop(s)
    testing.expect(t,s.mode==.Edit && v.orbit==edit && v.camera.position==orbit_position(edit))
}

@(test)
a_paused_play_draws_the_detail_its_camera_saw_while_the_editor_looks_elsewhere :: proc(t:^testing.T) {
    world:Detail_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    ref:=test_world_ref(&world)
    app:host.App
    v:Viewport;defer viewport_free(&v)
    v.orbit=ORBIT_DEFAULT
    s:=Session{app=&app,viewport=&v,mode=.Paused}
    game:=[3]f32{4,2,9}
    world.view={camera=core.Entity(7),position=game,rotation=1,fov=1,near=0.1}
    cases:=[?]struct{mode:Mode,on,detail:bool}{
        {.Paused,false,false},{.Paused,true,true},{.Paused,true,true},{.Play,true,false},{.Edit,true,false},
    }
    for c,i in cases {
        s.mode,v.game_detail=c.mode,c.on
        if c.mode!=.Paused {world.view.camera=core.Entity(7)}
        view_write(&s,ref)
        testing.expectf(t,app.detail.on==c.detail,"case %d: detail of the game camera %v",i,c.detail)
        if c.detail {testing.expectf(t,app.detail.camera.position==game,"case %d: from where the game camera was",i)}
        if c.mode==.Paused {
            testing.expect(t,world.view.camera==core.NONE && (world.view.position==game)==(i==0))
            v.orbit.target.x+=1
        }
    }
}

// While Play is viewed, the game's camera shows it, unless camera.set held the editor's: then the view is the
// editor's until camera.set gives it back (game) or Play stops.
@(test)
a_camera_set_while_playing_holds_the_view_until_given_back :: proc(t:^testing.T) {
    world:Detail_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    ref:=test_world_ref(&world)
    app:host.App
    v:Viewport;defer viewport_free(&v)
    v.orbit=ORBIT_DEFAULT
    s:=Session{app=&app,viewport=&v,mode=.Play}
    game:=[3]f32{4,2,9}
    cases:=[?]struct{held,editor:bool}{{false,false},{true,true},{false,false}}
    for c,i in cases {
        world.view={camera=core.Entity(7),position=game,rotation=1,fov=1,near=0.1,cinematic=true}
        s.play_camera_held=c.held
        view_write(&s,ref)
        testing.expect_value(t,world.view.cinematic,!c.editor)
        testing.expectf(t,(world.view.camera==core.NONE)==c.editor,"case %d: the editor's camera %v",i,c.editor)
        testing.expectf(t,(world.view.position==orbit_position(v.orbit))==c.editor,"case %d: seen from the editor's camera %v",i,c.editor)
    }
}

@(test)
shot_previews_keep_the_orbit_of_each_viewport :: proc(t:^testing.T) {
    world:Detail_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    ref:=test_world_ref(&world)
    app:host.App
    s:=Session{app=&app,mode=.Edit}
    a,b:=ORBIT_DEFAULT,ORBIT_DEFAULT
    b.distance=5
    first,second:=Viewport{orbit=a},Viewport{orbit=b}
    defer viewport_free(&first)
    defer viewport_free(&second)
    for c in ([]struct{v:^Viewport,shot:Maybe(Orbit),seen:Orbit}{
        {&first,b,b},{&second,nil,b},{&second,a,a},{&first,a,a},{&first,b,b},
        {&second,nil,b},{&first,nil,a},
    }) {
        s.viewport=c.v
        viewport_shot(c.v,c.shot)
        view_write(&s,ref)
        testing.expect_value(t,world.view.cinematic,c.shot!=nil)
        testing.expect_value(t,world.view.position,orbit_position(c.seen))
    }
}

// Paused by play.step, the game ticks no camera until the next step: given back, the view is the one its
// camera saw at the pause, not the editor's.
@(test)
a_camera_given_back_while_stepped_shows_what_the_game_saw :: proc(t:^testing.T) {
    world:Detail_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    ref:=test_world_ref(&world)
    app:host.App
    v:Viewport;defer viewport_free(&v)
    v.orbit=ORBIT_DEFAULT
    s:=Session{app=&app,viewport=&v,mode=.Paused,play_stepped=true,play_camera_held=true}
    game:=[3]f32{4,2,9}
    world.view={camera=core.Entity(7),position=game,rotation=1,fov=1,near=0.1}
    view_write(&s,ref)
    testing.expect(t,world.view.camera==core.NONE && world.view.position==orbit_position(v.orbit),"held, the editor's camera shows the game")
    s.play_camera_held=false
    for _ in 0..<2 {
        view_write(&s,ref)
        testing.expect(t,world.view.camera==core.Entity(7) && world.view.position==game,"given back, the game's camera shows it")
    }
}
