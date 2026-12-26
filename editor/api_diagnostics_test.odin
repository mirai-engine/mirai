package editor

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:cook/workspace"
import "mirai:core"
import "mirai:editor/api"
import "mirai:editor/history"
import "mirai:host"
import gpu "mirai:render"
import "mirai:rhi"
import "mirai:std/base"
import "mirai:std/serial"

Api_Diagnostics_Test_Editor :: struct {api:Api}

@(private)
@(test_world,editor="Api_Diagnostics_Test_Editor")
Api_Diagnostics_Test_World :: struct {using world:Test_World}

@(private="file")
api_diagnostics_session :: proc(t:^testing.T,world:^Api_Diagnostics_Test_Editor,edits:^history.Edits,info:^core.World_Info) -> (s:Session,ok:bool) {
    info^=test_info(t,Api_Diagnostics_Test_World) or_return
    return {info=info,editor_world=world,edits=edits},true
}

@(test)
editor_api_registers_every_method_and_refuses_loudly_when_full :: proc(t:^testing.T) {
    world:Api_Diagnostics_Test_Editor
    edits:history.Edits
    info:core.World_Info
    session,described:=api_diagnostics_session(t,&world,&edits,&info)
    if !described {return}
    defer test_info_destroy(&info)
    api_opened,api_problem:=api_open(&session,0,true)
    if !testing.expectf(t,api_opened==.None,"%v: %s",api_opened,api_problem) {return}
    defer api_close(&session)
    state:=api_state(&session)
    testing.expect_value(t,state.refused,0)
    testing.expect_value(t,state.count+1,state.server.method_count)
    // Reading counters and errors must still work while another editor owns the GPU.
    for name in ([]string{"engine.status","engine.diagnostics","ui.audit"}) {
        method:=api.method_find(&state.server,name)
        testing.expectf(t,method!=nil && .Read_Only in method.flags &&
            method.flags&{.As_User,.Draws}=={},"%s must not queue for a frame",name)
    }
    capture:=api.method_find(&state.server,"capture")
    testing.expect(t,capture!=nil && .Draws in capture.flags)
    for name in AI_PROMPT_TOOLS {
        method:=api.method_find(&state.server,name)
        testing.expectf(t,method!=nil && .Core in method.flags,"the instructions name %s as a tool: it must be listed",name)
    }
    // The plugins of a project register through providers, after the methods of the editor.
    PLUGIN_METHODS :: 64
    testing.expectf(t,state.count+PLUGIN_METHODS<=API_METHOD_CAPACITY,"the editor registers %d of %d methods; raise API_METHOD_CAPACITY",state.count,API_METHOD_CAPACITY)
    for state.count<API_METHOD_CAPACITY {
        if !testing.expectf(t,api_register(&session,state,{name=fmt.tprintf("fill.m%d",state.count),run=proc(s:^Session,call:^api.Call) {}}),"%s",state.refusal) {return}
    }
    testing.expect_value(t,state.refused,0)
    testing.expect(t,!api_register(&session,state,{name="fill.over",run=proc(s:^Session,call:^api.Call) {}}))
    testing.expect_value(t,state.refused,1)
    testing.expect(t,strings.contains(state.refusal,"API_METHOD_CAPACITY") && strings.contains(state.refusal,"fill.over"),state.refusal)
    testing.expect_value(t,state.count+1,state.server.method_count)
}

@(test)
editor_engine_diagnostics_lists_the_console_after_a_serial :: proc(t:^testing.T) {
    world:Api_Diagnostics_Test_Editor
    edits:history.Edits
    info:core.World_Info
    console:Console
    resize(&console.entries,CONSOLE_CAPACITY)
    defer console_destroy(&console)
    session,described:=api_diagnostics_session(t,&world,&edits,&info)
    if !described {return}
    defer test_info_destroy(&info)
    session.console=&console
    api_opened,api_problem:=api_open(&session,0,true)
    if !testing.expectf(t,api_opened==.None,"%v: %s",api_opened,api_problem) {return}
    defer api_close(&session)
    state:=api_state(&session)
    state.poll_temp=context.temp_allocator
    console_add(&console,.Info,"loaded")
    console_add(&console,.Error,"first failure")
    mark:=console.serial
    console_add(&console,.Warning,"disk slow")
    console_add(&console,.Warning,"slow frame")
    console_add(&console,.Warning,"slow frame")
    console_add(&console,.Debug,"noise")
    console_add(&console,.Error,"second failure")
    console_add(&console,.Error,"third failure")
    method:=api.method_find(&state.server,"engine.diagnostics")
    if !testing.expect(t,method!=nil) {return}
    out:serial.Writer
    serial.writer_init(&out)
    defer serial.writer_destroy(&out)
    error,ok:=api.method_execute(&state.server,method,fmt.tprintf(`{{"since":%d,"min_level":"Warning","limit":3}}`,mark),&out)
    if !testing.expectf(t,ok,"%v",error) {return}
    value,parsed:=json.parse(serial.writer_bytes(&out),allocator=context.temp_allocator)
    if !testing.expect_value(t,parsed,json.Error.None) {return}
    root:=value.(json.Object)
    console_object:=root["console"].(json.Object)
    entries:=console_object["entries"].(json.Array)
    testing.expect_value(t,int(console_object["omitted"].(json.Float)),1)
    testing.expect_value(t,int(console_object["serial"].(json.Float)),int(console.serial))
    if testing.expect_value(t,len(entries),3) {
        testing.expect_value(t,entries[0].(json.Object)["text"].(json.String),"slow frame")
        testing.expect_value(t,int(entries[0].(json.Object)["repeats"].(json.Float)),1)
        testing.expect_value(t,entries[1].(json.Object)["text"].(json.String),"second failure")
        testing.expect_value(t,entries[2].(json.Object)["text"].(json.String),"third failure")
        testing.expect_value(t,entries[1].(json.Object)["level"].(json.String),"Error")
    }
    validation:=root["validation"].(json.Object)
    testing.expect_value(t,int(validation["errors"].(json.Float)),0)
    testing.expect_value(t,len(validation["messages"].(json.Array)),0)
    testing.expect_value(t,len(root["asset_errors"].(json.Array)),0)
    testing.expect_value(t,root["build"].(json.Object)["phase"].(json.String),"Idle")
    testing.expect_value(t,len(root["problems"].(json.Array)),0)
}

@(private)
@(test_world)
Problems_Test_World :: struct {using world:Test_World,ids:core.Table(core.Id),names:core.Table(core.Name)}

@(test)
editor_engine_diagnostics_names_the_entity_of_each_problem :: proc(t:^testing.T) {
    world:Problems_Test_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    hero:=core.create(&world.entities)
    name:core.Name
    base.text_set(name.text[:],"Hero")
    core.add(&world.ids,hero,{value=7})
    core.add(&world.names,hero,name)
    test_world_settle(&world)
    problems:core.Problems
    core.report(&problems,core.NONE,"scene.spawn","The prefab 'props/crate.scene' did not spawn: the file is missing. Import it again.")
    core.report(&problems,hero,"animation.clip","Animation.clip is '%s', which the skeleton does not have; name one of its clips.","run")
    core.report(&problems,hero,"animation.clip","Animation.clip is '%s', which the skeleton does not have; name one of its clips.","walk")
    listed:=api_problems_of(test_world_ref(&world),&problems,"edit",context.temp_allocator)
    text,_:=serial.text_encode(listed,.Line,context.temp_allocator)
    value,parsed:=json.parse(text,allocator=context.temp_allocator)
    if !testing.expectf(t,parsed==.None,"%v: %s",parsed,string(text)) {return}
    root:=value.(json.Object)
    testing.expect_value(t,int(root["serial"].(json.Float)),3)
    testing.expect_value(t,int(root["evicted"].(json.Float)),0)
    entries:=root["entries"].(json.Array)
    if !testing.expect_value(t,len(entries),2) {return}
    spawn,clip:=entries[0].(json.Object),entries[1].(json.Object)
    testing.expect_value(t,spawn["code"].(json.String),"scene.spawn")
    testing.expect(t,spawn["id"].(json.String)=="" && spawn["entity"].(json.String)=="" && !spawn["alive"].(json.Boolean),"a problem about no entity names none")
    testing.expect_value(t,clip["code"].(json.String),"animation.clip")
    testing.expect_value(t,clip["id"].(json.String),"0x0000000000000007")
    testing.expect_value(t,clip["entity"].(json.String),fmt.tprintf("0x%016x",u64(hero)))
    testing.expect_value(t,clip["name"].(json.String),"Hero")
    testing.expect(t,clip["alive"].(json.Boolean))
    testing.expect_value(t,clip["message"].(json.String),"Animation.clip is 'run', which the skeleton does not have; name one of its clips.")
    testing.expect_value(t,int(clip["count"].(json.Float)),2)
    testing.expect_value(t,int(clip["first"].(json.Float)),2)
    testing.expect_value(t,int(clip["last"].(json.Float)),3)
}

@(test)
a_cpu_only_session_does_not_wait_for_the_gpu_to_shut_down :: proc(t:^testing.T) {
    root:=base.test_folder(t,"cpu-only")
    if root=="" {return}
    lock,taken,_,_:=workspace.measure_try(root,"other editor")
    if !testing.expect(t,taken) {return}
    defer workspace.lock_release(&lock)
    app:host.App
    session:=Session{app=&app,engine_root=root}
    ready,_:=gpu_work_begin(&session,"",time.Millisecond)
    testing.expect(t,ready)
}

@(test)
a_manual_editor_closes_after_idle_monotonic_or_wall_time :: proc(t:^testing.T) {
    world:Api_Diagnostics_Test_Editor
    edits:history.Edits
    info:core.World_Info
    session,described:=api_diagnostics_session(t,&world,&edits,&info)
    if !described {return}
    defer test_info_destroy(&info)
    api_opened,api_problem:=api_open(&session,0,true,listen=false)
    if !testing.expectf(t,api_opened==.None,"%v: %s",api_opened,api_problem) {return}
    defer api_close(&session)
    st:=api_state(&session)
    dummy_device:=new(rhi.Device)
    defer free(dummy_device)
    app:host.App
    session.app=&app
    Case :: struct {
        name:string,
        manual,device,in_call:bool,
        tick_ago,wall_ago:time.Duration,
        quits:bool,
    }
    over:=api.SESSION_IDLE+time.Second
    cases:=[]Case{
        {name="monotonic idle past limit",manual=true,device=true,tick_ago=over,wall_ago=time.Second,quits=true},
        {name="wall idle past limit after sleep",manual=true,device=true,tick_ago=time.Second,wall_ago=over,quits=true},
        {name="recent call stays open",manual=true,device=true,tick_ago=time.Minute,wall_ago=time.Minute,quits=false},
        {name="no GPU device stays open",manual=true,device=false,tick_ago=over,wall_ago=over,quits=false},
        {name="windowed editor stays open",manual=false,device=true,tick_ago=over,wall_ago=over,quits=false},
        {name="active call stays open",manual=true,device=true,in_call=true,tick_ago=over,wall_ago=over,quits=false},
    }
    for c in cases {
        session.quit=false
        app.device=dummy_device if c.device else nil
        st.manual=c.manual
        st.in_call=1 if c.in_call else 0
        now_tick:=time.tick_now()
        now_wall:=time.now()
        st.opened=time.Tick{_nsec=now_tick._nsec-i64(c.tick_ago)}
        st.opened_wall=time.Time{_nsec=now_wall._nsec-i64(c.wall_ago)}
        st.last_call={}
        st.last_call_wall={}
        api_idle_close(&session)
        testing.expectf(t,session.quit==c.quits,"%s: quit=%v want %v",c.name,session.quit,c.quits)
    }
}

@(test)
editor_engine_status_compact_by_default_and_exposes_host_memory :: proc(t:^testing.T) {
    world:Api_Diagnostics_Test_Editor
    edits:history.Edits
    info:core.World_Info
    session,described:=api_diagnostics_session(t,&world,&edits,&info)
    if !described {return}
    defer test_info_destroy(&info)
    steps:=[8]core.Step_Info{
        {name="step0"},{name="step1"},{name="step2"},{name="step3"},
        {name="step4"},{name="step5"},{name="step6"},{name="step7"},
    }
    info.steps=steps[:]
    app:host.App
    renderer:=new(gpu.Renderer,context.temp_allocator)
    app.renderer=renderer
    step_ns:=[8]u64{1e6,8e6,2e6,7e6,3e6,6e6,4e6,5e6}
    app.step_ns=step_ns[:]
    app.stats.frames=10
    app.stats.fps=60
    renderer.stats.gpu_ms=4.5
    renderer.stats.host_memory=3
    renderer.stats.render_width,renderer.stats.render_height=1280,720
    renderer.stats.visible_kinds[.Static]={instances=12,clusters=40,triangles=8000}
    renderer.stats.tested_kinds[.Static]={instances=20,clusters=80,triangles=16000}
    renderer.stats.rastered_triangles[.Static]=5000
    renderer.stats.small_triangles[.Static]=120
    renderer.stats.shadow.maps=2
    renderer.scene.light_grid={size={4,5,6},cell=1.5,words=700}
    renderer.scene.light_grid_placed=12
    renderer.stats.light_lists={cells=50,entries=75,longest=8,walked=3}
    renderer.stats.cull_dropped[.Chunks]=4
    counter:gpu.Extension_Counter
    base.text_set(counter.name[:],"custom")
    counter.values={1,2,3,4}
    renderer.stats.counters=make([]gpu.Extension_Counter,1,context.temp_allocator)
    renderer.stats.counters[0]=counter
    timings:=[8]rhi.Gpu_Timing{
        {name="pass0",ms=0.2,commands={draws=1}},
        {name="pass1",ms=3.5,commands={draws=2}},
        {name="pass2",ms=0.4,commands={draws=3}},
        {name="pass3",ms=2.8,commands={draws=4}},
        {name="pass4",ms=1.1,commands={draws=5}},
        {name="pass5",ms=4.2,commands={draws=6}},
        {name="pass6",ms=0.9,commands={draws=7}},
        {name="pass7",ms=1.9,commands={draws=8}},
    }
    renderer.stats.timings=timings[:]
    gui:Editor_Ui
    edit_world:Api_Diagnostics_Test_World
    document:Document
    selection:history.Selection
    build:Build_State
    session.app=&app
    session.gui=&gui
    session.edit_world=&edit_world
    session.document=&document
    session.selection=&selection
    session.build=&build
    api_opened,api_problem:=api_open(&session,0,true,listen=false)
    if !testing.expectf(t,api_opened==.None,"%v: %s",api_opened,api_problem) {return}
    defer api_close(&session)
    state:=api_state(&session)
    state.poll_temp=context.temp_allocator
    method:=api.method_find(&state.server,"engine.status")
    if !testing.expect(t,method!=nil) {return}

    run_status :: proc(t:^testing.T,state:^Api_State,method:^api.Method,params:string) -> json.Object {
        out:serial.Writer
        serial.writer_init(&out)
        defer serial.writer_destroy(&out)
        base.arena_reset(&state.server.scratch)
        error,ok:=api.method_execute(&state.server,method,params,&out)
        testing.expectf(t,ok,"%s: %v",params,error)
        value,parsed:=json.parse(serial.writer_bytes(&out),allocator=context.temp_allocator)
        testing.expectf(t,parsed==.None,"%v",parsed)
        return value.(json.Object)
    }

    // Default compact payload omits heavy render breakdowns and caps gpu_timings/functions to top 5.
    compact:=run_status(t,state,method,"{}")
    testing.expect_value(t,compact["gpu_ms"].(json.Float),4.5)
    gm:=compact["gpu_memory"].(json.Object)
    testing.expect_value(t,int(gm["host_memory"].(json.Float)),3)
    for heavy in ([]string{"tested_kinds","visible_kinds","rastered_triangles","small_triangles","light_grid","light_lists","shadow_maps","counters","cull_dropped"}) {
        testing.expectf(t,heavy not_in compact,"compact engine.status must omit %s",heavy)
    }
    compact_gpu:=compact["gpu_timings"].(json.Array)
    if testing.expect_value(t,len(compact_gpu),API_STATUS_COMPACT_TOP) {
        testing.expect_value(t,compact_gpu[0].(json.Object)["name"].(json.String),"pass5")
        testing.expect_value(t,compact_gpu[1].(json.Object)["name"].(json.String),"pass1")
        testing.expect(t,"commands" not_in compact_gpu[0].(json.Object),"compact gpu_timings omit commands")
    }
    compact_fn:=compact["functions"].(json.Array)
    testing.expect_value(t,len(compact_fn),API_STATUS_COMPACT_TOP)

    // Restore step_ns for detail:true check.
    for v,i in ([8]u64{1e6,8e6,2e6,7e6,3e6,6e6,4e6,5e6}) {app.step_ns[i]=v}
    app.stats.frames=20
    detailed:=run_status(t,state,method,`{"detail":true}`)
    for heavy in ([]string{"tested_kinds","visible_kinds","rastered_triangles","small_triangles","light_grid","light_lists","shadow_maps","counters","cull_dropped"}) {
        testing.expectf(t,heavy in detailed,"detail engine.status must include %s",heavy)
    }
    if grid,ok:=detailed["light_grid"].(json.Object); testing.expect(t,ok) {
        testing.expect_value(t,int(grid["placements"].(json.Float)),12)
        testing.expect_value(t,grid["cell_m"].(json.Float),1.5)
        testing.expect_value(t,int(grid["words"].(json.Float)),700)
        for n,i in ([3]int{4,5,6}) {testing.expect_value(t,int(grid["size"].(json.Array)[i].(json.Float)),n)}
    }
    lists:=detailed["light_lists"].(json.Object)
    testing.expect_value(t,int(lists["cells"].(json.Float)),50)
    testing.expect_value(t,int(lists["walked"].(json.Float)),3)
    detailed_gpu:=detailed["gpu_timings"].(json.Array)
    if testing.expect_value(t,len(detailed_gpu),8) {
        testing.expect_value(t,detailed_gpu[0].(json.Object)["name"].(json.String),"pass0")
        testing.expect(t,"commands" in detailed_gpu[0].(json.Object),"detail gpu_timings include commands")
    }
    testing.expect_value(t,len(detailed["functions"].(json.Array)),8)
    testing.expect_value(t,int(detailed["gpu_memory"].(json.Object)["host_memory"].(json.Float)),3)
}

@(test)
manual_polls_release_scratch_without_a_window_frame :: proc(t:^testing.T) {
    state:=Api_State{manual=true}
    api_storage:=Api{state=&state}
    app:=host.App{allocator=context.allocator}
    build:Build_State
    importer:Importer
    s:=Session{app=&app,api=&api_storage,build=&build,importer=&importer}
    p:=providers(&s)
    p.plays=true
    p.play.poll=proc(s:^Session) {
        scratch:=make([]u8,128<<10,context.temp_allocator)
        s.app.stats.allocated_bytes+=u64(len(scratch))
    }
    temp:runtime.Default_Temp_Allocator
    runtime.default_temp_allocator_init(&temp,256<<10,context.allocator)
    defer runtime.default_temp_allocator_destroy(&temp)
    context.temp_allocator=runtime.default_temp_allocator(&temp)
    for _ in 0..<32 {if !api_idle(&s) {break}}
    testing.expect_value(t,app.stats.allocated_bytes,32*(128<<10))
    testing.expect_value(t,temp.arena.total_used,0)
}
