package host

import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:core"
import "mirai:platform"
import "mirai:project"
import render "mirai:render"
import "mirai:rhi"
import "mirai:std/base"

// --frames, --input and --capture run without a window unless --show-window
// asks for one, and the options that do not go together say so; a server is
// not given a --headless it does not go with.
@(test)
automation_options_imply_no_window_and_what_cannot_combine_says_so :: proc(t:^testing.T) {
    for c in ([]struct{args:[]string,headless:bool,says:string}{
        {{"--frames","3"},true,""},
        {{"--input","run.txt"},true,""},
        {{"--capture","a.png"},true,""},
        {{},false,""},
        {{"--scene","a.scene"},false,""},
        {{"--frames","3","--show-window"},false,""},
        {{"--frames","3","--show-window","--window","10,20,640,360"},false,""},
        {{"--window","10,20,640,360"},false,""},
        {{"--attached","--gamepad-stdin"},false,""},
        {{"--gamepad-stdin"},false,"--gamepad-stdin"},
        {{"--attached","--dedicated","--gamepad-stdin"},false,"--gamepad-stdin"},
        {{"--dedicated","--frames","3"},false,""},
        {{"--no-gpu","--frames","3"},true,""},
        {{"--surface","640,360,1","--frames","3"},true,""},
        {{"--frames","3","--window","10,20,640,360"},false,"--show-window"},
        {{"--show-window","--headless"},false,"--show-window"},
        {{"--show-window","--no-gpu"},false,"--show-window"},
        {{"--show-window","--surface","640,360,1"},false,"--show-window"},
        {{"--dedicated","--show-window"},false,"--dedicated"},
        {{"--dedicated","--headless"},false,"--dedicated"},
        {{"--dedicated","--capture","a.png"},false,"--dedicated"},
    }) {
        options,ok:=player_options(c.args)
        defer delete(options.arguments)
        testing.expectf(t,ok,"%v is read",c.args)
        problem:=player_options_settle(&options)
        if c.says=="" {
            testing.expectf(t,problem=="" && options.headless==c.headless,"%v: %q, headless %v",c.args,problem,options.headless)
        } else {
            testing.expectf(t,problem!="" && strings.contains(problem,c.says),"%v: %q",c.args,problem)
        }
    }
    _,ok:=player_options({"--frames","0"})
    testing.expect(t,!ok,"a number of frames below 1 is not understood")
}

@(test)
interactive_hosts_default_to_one_seat_and_headless_servers_leave_it_unset :: proc(t:^testing.T) {
    for c in ([]struct{args:[]string,players:int}{
        {{},1},
        {{"--surface","640,360,1"},1},
        {{"--surface","640,360,1","--players","3"},3},
        {{"--server","--show-window","--frames","1"},1},
        {{"--server","--frames","1"},0},
        {{"--server","--no-gpu"},0},
        {{"--server","--headless","--players","2"},2},
        {{"--dedicated"},0},
    }) {
        options,ok:=player_options(c.args)
        defer delete(options.arguments)
        if testing.expect(t,ok && player_options_settle(&options)=="") {
            testing.expect_value(t,options.players,c.players)
        }
    }
}

// A game leaves the tools of the editor, glass and decals for later; a
// shipped one starts with the glass and decals its assets draw, by the file
// its build wrote, and never with the tools.
@(test)
a_game_leaves_for_later_the_tools_and_what_its_shipped_assets_never_draw :: proc(t:^testing.T) {
    root:=base.test_folder(t,"player-later")
    if root=="" {return}
    testing.expect_value(t,player_render_later(root),render.Render_Features{.Previews,.Debug,.Glass,.Decals})
    file:=project.path(root,project.RENDER_FEATURES_FILE,allocator=context.temp_allocator)
    for c in ([]struct{text:string,later:render.Render_Features}{
        {"",{.Previews,.Debug,.Glass,.Decals}},
        {"glass\n",{.Previews,.Debug,.Decals}},
        {"decals\nglass\nunknown\n",{.Previews,.Debug}},
        {"previews\ndebug\n",{.Previews,.Debug,.Glass,.Decals}},
    }) {
        testing.expect(t,os.write_entire_file(file,c.text)==nil)
        testing.expectf(t,player_render_later(root)==c.later,"%q: %v",c.text,player_render_later(root))
    }
}

@(test)
player_reports_frame_numbers_after_the_initial_load :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    app:=new(App)
    for c in ([]struct {times:[]f64,want:string}{
        {nil,"no frames after startup"},
        {{18,19,3,24},"longest block 37.00 ms across 2 frames from frame 2"},
        {{1,23,3,23},"worst 23.00 ms at frame 3, 2 over 60 Hz budget"},
    }) {
        got:=player_run_summary(app,c.times,97,1+len(c.times))
        testing.expect(t,strings.contains(got,"first frame 97.00 ms") && strings.contains(got,c.want),got)
    }
    _,ok:=player_options({"--frames","9223372036854775807"})
    testing.expect(t,!ok)
}

// Display times alone make the spread of the presented intervals; the final
// PLAYER_SETTLED_INTERVALS are reported apart once a run has more.
@(test)
player_reports_display_intervals_apart_from_cpu_times :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    settled:=make([]f64,PLAYER_SETTLED_INTERVALS+200)
    for &v,i in settled {v=40 if i==10 || i==11 else 16.7}
    cases:=[]struct{intervals:[]f64,stats:rhi.Present_Stats,target:f64,want:[]string,not:string}{
        {nil,{},16.67,{"presented: nothing, no window"},"display"},
        {nil,{presented=10,intervals=9},16.67,{"no display times: 9 intervals timed when the CPU gave them"},"p95"},
        {nil,{presented=10,intervals=9,paced=true},16.67,{"through the pacing thread"},"p95"},
        {{16.7,16.7,40,30,16.7},{presented=6,intervals=5},16,{"display times): 5 intervals","long over 24.00 ms",
            "worst 40.00 ms, 2 long, longest burst 2 (70.00 ms) from interval 3","1 dropped, 2 past the record"},"final"},
        {{16.7,40},{presented=3,intervals=2},0,{"no target interval","worst 40.00 ms, 1 dropped"},"long"},
        {settled,{presented=2001,intervals=2000},16.67,{"2000 intervals","2 long, longest burst 2 (80.00 ms) from interval 11",
            "final 1800: mean 16.700 ms (59.88 fps), p95 16.70 ms, p99 16.70 ms, worst 16.70 ms, 0 long"},"from interval 201"},
    }
    for c in cases {
        source:=slice.clone(c.intervals)
        got:=player_present_summary(source,make([]f64,len(source)),{dropped=1,full=2},c.stats,c.target)
        for want in c.want {testing.expectf(t,strings.contains(got,want),"%q lacks %q",got,want)}
        testing.expectf(t,!strings.contains(got,c.not),"%q has %q",got,c.not)
        testing.expect(t,slice.equal(source,c.intervals),"the summary keeps the order of the intervals")
    }
}

// Providers which depend on the first tick (physics volumes, a game camera)
// cannot request their passes during the initial draw of the static scene.
@(test)
player_opens_on_the_complete_draw_after_the_first_update :: proc(t:^testing.T) {
    info,ok:=test_info(t,Input_Test_World)
    if !ok {return}
    defer test_info_destroy(&info)
    info.loops[.Game][.Fixed]=input_test_tick
    info.loops[.Game][.Render]=proc(_,_,_,_:rawptr) {}
    p,error:=platform.create({headless=true,fixed_dt=1.0/60})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    r:=new(render.Renderer)
    defer free(r)
    r.pipelines_async=true
    app:=App{info=&info,allocator=context.allocator,platform=p,tick_dt=1.0/60,max_ticks=8,renderer=r}
    defer delete(app.worlds)
    app.world=app_world_create(&app)
    if !testing.expect(t,app.world!=nil) {return}
    defer app_world_free(&app,app.world)
    w:=cast(^Input_Test_World)app.world
    opening:=Player_Opening{wait={app=&app}}
    app.opening=&opening
    frame :: proc(app:^App,pending:int) {
        platform.frame_begin(app.platform)
        step:=player_opening_step(app)
        app_game_frame(app,app.world,step=step,dt=f64(app.tick_dt))
        app.game_input_blocked=false
        if app.first_view!={} {first_view_drawn(app,true,pending)}
    }
    frame(&app,1)
    testing.expect(t,!w.frame.view_ready && w.input.awaiting_view && app.stats.ticks==0)
    w.frame.preparing=true
    frame(&app,1)
    testing.expect(t,!w.frame.view_ready && app.stats.ticks==0,"collision is still preparing")
    platform.input_inject(p,platform.Key_Event{key=.Space,down=true})
    frame(&app,1)
    testing.expect(t,w.input.awaiting_view && !w.frame.view_ready && app.stats.ticks==1,
                   "the first update can issue its own requests alongside those of the static scene")
    for _ in 0..<4 {frame(&app,1)}
    testing.expect(t,w.input.awaiting_view && app.stats.ticks==1 && w.presses==0)
    app.building=1
    frame(&app,0)
    testing.expect(t,!w.frame.view_ready && app.stats.ticks==1,"the terrain is still building")
    app.building=0
    frame(&app,0)
    testing.expect(t,w.frame.view_ready && app.stats.ticks==1)
    frame(&app,0)
    testing.expect(t,app.opening==nil && !w.input.awaiting_view && app.stats.ticks==2 && w.presses==0)
    for role in core.Network_Role {
        w.network.role=role
        w.frame.awaiting_view=true
        w.frame_time.dilation=role==.Standalone?-1:0
        opening.ticked=false
        app.opening=&opening
        testing.expect(t,!player_opening_step(&app) && app.opening==nil && w.frame.view_ready,
                       "a stopped clock or a network session needs no extra tick")
    }
}

@(test)
the_player_waits_for_page_requests_from_a_complete_view_with_a_bound :: proc(t:^testing.T) {
    info,ok:=test_info(t,Input_Test_World)
    if !ok {return}
    defer test_info_destroy(&info)
    info.loops[.Game][.Fixed]=input_test_tick
    r:=new(render.Renderer)
    defer free(r)
    opening:Player_Opening
    app:=App{info=&info,allocator=context.allocator,renderer=r,opening=&opening}
    defer delete(app.worlds)
    app.world=app_world_create(&app)
    if !testing.expect(t,app.world!=nil) {return}
    defer app_world_free(&app,app.world)
    w:=cast(^Input_Test_World)app.world
    w.frame.awaiting_view=true
    app.first_view=w.id
    st:=&r.scene.pages
    st.pages_out,st.unit_count,st.request_capacity=3,render.PAGE_BLOCK_UNITS,1
    r.frame=10
    first_view_drawn(&app,true,0)
    testing.expect(t,!w.frame.view_ready && player_opening_step(&app))
    r.frame=11
    first_view_drawn(&app,true,0)
    r.frame,st.feedback_frame=12,10
    first_view_drawn(&app,true,0)
    testing.expect(t,!w.frame.view_ready,"the static camera's feedback came before the tick's")
    r.frame,st.feedback_frame=13,11
    first_view_drawn(&app,true,1)
    r.frame,st.feedback_frame=14,12
    first_view_drawn(&app,true,0)
    testing.expect(t,!w.frame.view_ready,"the first complete draw after a missing pass must report back")
    r.frame,st.feedback_frame=16,14
    first_view_drawn(&app,true,0)
    testing.expect(t,w.frame.view_ready,"the first quiet reply lets the player in")
    w.frame.view_ready=false
    opening={}
    st.requested=1
    for _ in 0..<CAPTURE_LIGHT_MAX+1 {
        r.frame+=1
        first_view_drawn(&app,true,0)
        if w.frame.view_ready {break}
    }
    testing.expect(t,w.frame.view_ready && opening.page_wait==CAPTURE_LIGHT_MAX,"a looping request is bounded")
    // Generated meshes never go through the host's asset arrival list.
    w.frame.view_ready=false
    resize(&r.scene.meshes,1)
    defer delete(r.scene.meshes)
    r.scene.meshes[0].first_instance=0
    upload:=&r.scene.uploads.entries[0]
    upload.active=true
    first_view_drawn(&app,true,0)
    testing.expect(t,!w.frame.view_ready,"the detail limit cannot release an undrawn mesh")
    upload.refinement=true
    r.scene.uploads.builds_left=true
    r.scene.meshes[0].blas_waiting=true
    first_view_drawn(&app,true,0)
    testing.expect(t,!w.frame.view_ready,"direct meshes also wait for their mandatory build")
    r.scene.meshes[0].blas_waiting=false
    first_view_drawn(&app,true,0)
    testing.expect(t,w.frame.view_ready,"an optional ray cut does not hold the opening")
}

@(test)
the_loading_screen_covers_the_scene_even_without_a_font :: proc(t:^testing.T) {
    p,error:=platform.create({headless=true,window={size={640,360}},fixed_dt=1.0/60})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    platform.frame_begin(p)
    app:=App{allocator=context.allocator,platform=p,density=1,first_view={1,1}}
    opening:=Player_Opening{wait={app=&app,ctx=app_ui_context_create(&app)}}
    if !testing.expect(t,opening.wait.ctx!=nil) {return}
    app.opening=&opening
    defer player_opening_end(&app)
    size:=platform.input_frame(p).window.size
    for count in ([]int{0,len(app.extras.layers)}) {
        app.extras.layer_count=count
        opening.wait.started=platform.clock_ns() if count==0 else platform.clock_ns()-PIPELINES_WAIT_SHOWN_NS
        player_opening_draw(&app)
        if !testing.expect(t,app.extras.layer_count==min(count+1,len(app.extras.layers))) {return}
        layer:=app.extras.layers[app.extras.layer_count-1]
        if !testing.expect(t,len(layer.vertices)>=6 && len(layer.shapes)>0 && !app.ui_only) {return}
        background:=layer.shapes[0]
        testing.expect(t,background.bounds=={0,0,f32(size.x),f32(size.y)} && background.fill.a==1,
                       "the opaque layer spans the player's window")
    }
}
