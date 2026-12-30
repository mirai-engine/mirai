package playtest_editor

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:editor/history"
import egui "mirai:engine/gui"
import input "mirai:engine/input"
import erender "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:ui"
import "mirai:host"
import "mirai:platform"
import gpu "mirai:render"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"

@(private) Probe_Health :: struct {points:f32,target:core.Entity}
@(private) Collider :: struct {}
@(private) Probe_State :: enum u8 {Waiting,Playing,Won}
@(private) Probe_Score :: struct {points:int,state:Probe_State,seen:core.Seen}
@(private) Probe_Ping :: struct {entity:core.Entity,amount:int}
@(private) Probe_Pings :: struct {queue:core.Queue(Probe_Ping)}
// What a plugin that moves bodies says of the hero.
@(private) Probe_Stance :: struct {hero:editor.Stance,routes:int}
@(private="file") PROBE_MOVE :: input.Action(0)
@(private="file") PROBE_JUMP :: input.Action(2)

// A game whose tick adds a point to its score, and what its pings push.
@(private)
@(test_world,shared="Probe_Shared",editor="Probe_Editor")
Probe_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
    meshes:core.Table(erender.Mesh_Renderer),
    slots:core.Table(erender.Material_Slots),
    values:core.Table(erender.Material_Values),
    points:core.Table(erender.Point_Light),
    spots:core.Table(erender.Spot_Light),
    interactables:core.Table(scene.Interactable),
    colliders:core.Table(Collider),
    health:core.Table(Probe_Health) `mirai:"game"`,
    seats:core.Table(input.Seat),
    seat_runtime:input.Seat_States,
    moves:core.Table(input.Move_Input),
    players:input.Seats,
    bindings:input.Input_Map,
    holds:input.Hold_Requests,
    time:core.Time,
    frame:core.Frame_Time,
    input:core.Input,
    places:core.Places,
    jumps:core.Jumps,
    score:Probe_Score,
    pings:Probe_Pings,
    id:core.World_Id,
    view:core.View,
    quit_at:int, // the points at which the game asks to quit; 0: never
    stance:Probe_Stance,
    cam_frozen:bool,
    cam_yaw:f32,
    rig_snap:bool,
}
@(private) Probe_Shared :: struct {problems:core.By_World(core.Problems),gui:core.By_World(egui.Gui)}
@(private) Probe_Bodies :: struct {provider:editor.Body_Provider}
@(private) probe_bodies_default :: proc() -> Probe_Bodies {return {provider={standing=probe_standing}}}
@(private) Probe_Routes :: struct {provider:editor.Route_Provider}
@(private) probe_routes_default :: proc() -> Probe_Routes {return {provider={next=probe_route}}}
@(private) Probe_Rigs :: struct {provider:editor.Rig_Provider}
@(private) probe_rigs_default :: proc() -> Probe_Rigs {return {provider={poses=probe_rig_poses}}}
@(private) Probe_Editor :: struct {api:editor.Api,playtest:Playtest,provider:Playtest_Api,listener:Playtest_Listener,bodies:Probe_Bodies,routes:Probe_Routes,rigs:Probe_Rigs}

@(private="file")
probe_rig_poses :: proc(s:^editor.Session,w:core.World_Ref,out:^[dynamic]editor.Rig_Pose,allocator:=context.temp_allocator) {
    pw:=cast(^Probe_World)w.data
    if !pw.rig_snap && pw.cam_yaw==0 {return}
    _,hero:=editor.play_focused(w)
    if hero==core.NONE {return}
    bones:=make([][3]f32,2,allocator)
    names:=make([]string,2,allocator)
    bones[0]={0,0,0}
    wiggle:=f32(pw.time.tick%10)*0.02
    bones[1]=pw.rig_snap?[3]f32{0,2.2,0}:[3]f32{0,0.8+wiggle,0}
    names[0],names[1]="root","hand"
    append(out,editor.Rig_Pose{entity=hero,reference=hero,placement=mm.TRANSFORM_IDENTITY,bones=bones,names=names,playing=true})
}

// A plugin that knows no way and counts the times a drive asks it for one.
@(private="file")
probe_route :: proc(s:^editor.Session,w:core.World_Ref,body:core.Entity,goal:[3]f32) -> editor.Route {
    (cast(^Probe_World)w.data).stance.routes+=1
    return {}
}

@(private="file")
probe_standing :: proc(w:core.World_Ref,body:core.Entity) -> (standing,known:bool) {
    stance:=(cast(^Probe_World)w.data).stance.hero
    return stance==.Standing,stance!=.Unknown
}

// The seats take their holds and the devices of the tick, as engine/input runs them.
@(private="file")
probe_tick :: proc(data,shared,editor,app:rawptr) {
    w:=cast(^Probe_World)data
    if !w.bindings.built {probe_bindings(&w.bindings)}
    input.input_holds(core.read(&w.seats),&w.seat_runtime,&w.holds,w.time,nil)
    for row in 0..<core.count(&w.seats) {
        input.seat_feed(input.seat_runtime_edit(&w.seat_runtime,core.entity_at(&w.seats,row)),&w.input,&w.bindings,false,1.0/60)
    }
    w.score.points+=1
    for ping in core.take(&w.pings.queue) {w.score.points+=ping.amount}
    if w.score.points>=10 {w.score.state=.Won}
    if w.quit_at>0 && w.score.points==w.quit_at {host.app_exit(cast(^host.App)app,0)}
    // A driven body walks by the move action until a wall at x 6, and the jump
    // action drops it 5 meters.
    seat,hero:=core.NONE,core.NONE
    for value,row in w.seats.values {
        if value.body!=core.NONE {seat,hero=w.seats.entities[row],value.body}
    }
    if hero==core.NONE {return}
    move:=input.seat_action(core.ref(&w.seat_runtime),seat,PROBE_MOVE)
    core.edit(&w.moves,hero).move={move.vector.x,0,-move.vector.y}
    place:=core.edit(&w.transforms,hero)
    place.position.x=clamp(place.position.x+move.vector.x,-100,6)
    if input.seat_action(core.ref(&w.seat_runtime),seat,PROBE_JUMP).pressed {place.position.y-=5}
    if w.view.camera!=core.NONE && !w.cam_frozen && w.input.mouse_delta!={} {
        w.cam_yaw-=w.input.mouse_delta.x*0.01
        w.view.rotation=mm.quat_axis_angle({0,1,0},w.cam_yaw)
    }
}

// As a game's, the map is built by a tick: a run that never ticked has none.
@(private="file")
probe_bindings :: proc(m:^input.Input_Map) {
    input.input_map_action(m,PROBE_MOVE,.Axis2)
    input.input_map_action(m,PROBE_JUMP,.Button)
    input.input_map_bind(m,PROBE_JUMP,input.binding_key(.Space))
    input.input_map_compile(m)
    m.built=true
}

@(private="file")
Probe :: struct {
    p:^platform.Platform,
    names:[2]core.Name_Info,
    info:core.World_Info,
    shared:Probe_Shared,
    app:host.App,
    data:rawptr,
    hero,foe,seat:core.Entity,
    edits:history.Edits,
    selection:history.Selection,
    viewport:editor.Viewport,
    gui:editor.Editor_Ui,
    document:editor.Document,
    build:editor.Build_State,
    tools:Probe_Editor,
    s:editor.Session,
    out:serial.Writer,
}

@(private="file")
probe_open :: proc(t:^testing.T,f:^Probe) -> bool {
    error:platform.Error
    f.p,error=platform.create({headless=true,fixed_dt=0.1,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,error,platform.Error.None) || f.p==nil {return false}
    f.info=test_info(t,Probe_World) or_return
    f.names={{type=input.Action,value=i64(PROBE_MOVE),name="move"},{type=input.Action,value=i64(PROBE_JUMP),name="jump"}}
    f.info.names=f.names[:]
    test_info_index(&f.info)
    f.info.loops[.Game][.Fixed]=probe_tick
    f.app={info=&f.info,shared=&f.shared,platform=f.p,allocator=context.allocator,tick_dt=1.0/60,max_ticks=8}
    f.data=host.app_world_create(&f.app)
    world:=cast(^Probe_World)f.data
    f.hero,f.foe=core.create(&world.entities),core.create(&world.entities)
    core.add(&world.ids,f.hero,core.Id{1});core.add(&world.ids,f.foe,core.Id{2})
    core.add(&world.names,f.hero,core.name_make("Hero"));core.add(&world.names,f.foe,core.name_make("Foe"))
    core.add(&world.transforms,f.hero,core.Transform{{1,0,0},1,{1,1,1}})
    core.add(&world.transforms,f.foe,core.Transform{{5,0,0},1,{1,1,1}})
    core.add(&world.health,f.hero,Probe_Health{points=3})
    f.seat=core.create(&world.entities)
    core.add(&world.seats,f.seat,input.Seat{})
    world.players.local_count=1
    probe_bindings(&world.bindings)
    core.settle(&f.info,f.data,nil)
    f.viewport={orbit=editor.ORBIT_DEFAULT}
    f.gui={layout={left_open=true,right_open=true,library_tab=.Content,bottom_open=true}}
    f.s={app=&f.app,info=&f.info,edit_world=f.data,editor_world=&f.tools,edits=&f.edits,selection=&f.selection,viewport=&f.viewport,gui=&f.gui,document=&f.document,build=&f.build}
    history.edits_rebase(&f.edits,editor.edited_world(&f.s))
    api_opened,api_problem:=editor.api_open(&f.s,0,true)
    if !testing.expectf(t,api_opened==.None,"%v: %s",api_opened,api_problem) {return false}
    editor.api_state(&f.s).poll_temp=context.temp_allocator
    serial.writer_init(&f.out)
    return testing.expect(t,editor.play_start(&f.s))
}

@(private="file")
probe_close :: proc(f:^Probe) {
    serial.writer_destroy(&f.out)
    editor.runs_stop(&f.s)
    editor.api_close(&f.s)
    history.edits_free(&f.edits)
    delete(f.selection.entities)
    delete(f.s.edit_selection.entities)
    host.app_world_scratch_free(&f.app)
    host.app_world_free(&f.app,f.data)
    delete(f.app.worlds)
    core.world_destroy(&f.info,.Shared,&f.shared)
    test_info_destroy(&f.info)
    platform.destroy(f.p)
}

@(private="file")
probe_call :: proc(f:^Probe,name,params:string) -> (error:api.Error,text:string) {
    st:=editor.api_state(&f.s)
    base.arena_reset(&st.server.scratch);serial.writer_reset(&f.out)
    error,_=api.method_execute(&st.server,api.method_find(&st.server,name),params,&f.out)
    return error,string(serial.writer_bytes(&f.out))
}

// A frame of the editor as a step runs it, without the window.
@(private="file")
probe_frame :: proc(s:^editor.Session) -> bool {
    platform.frame_begin(s.app.platform)
    editor.play_input_update(s)
    editor.game_frame(s)
    return true
}

// The hero becomes the body of the seat, in the document and in the game
// that plays, and the ticks of a step run without a window.
@(private="file")
probe_drive :: proc(f:^Probe) {
    worlds:=[2]^Probe_World{cast(^Probe_World)f.data,cast(^Probe_World)editor.run_find(&f.s,0).world}
    for world in worlds {
        core.edit(&world.seats,f.seat).body=f.hero
        core.add(&world.moves,f.hero,input.Move_Input{})
        world.view=core.View{rotation=1,fov=90*math.RAD_PER_DEG,near=0.1,size={800,600}}
        core.settle(&f.info,world,nil)
    }
    history.edits_rebase(&f.edits,editor.edited_world(&f.s))
    editor.api_state(&f.s).step_frame=probe_frame
}

@(private="file")
probe_json :: proc(t:^testing.T,text:string) -> json.Object {
    value,error:=json.parse_string(text,allocator=context.temp_allocator)
    testing.expect_value(t,error,json.Error.None)
    object,_:=value.(json.Object)
    return object
}

// One answer has what a decision needs, and it is small: the state of the
// body, the problems new since the last one, and the nearest targets to the
// camera. With step it answers the same after those ticks.
@(test)
play_observe_says_in_one_small_answer_what_a_decision_needs :: proc(t:^testing.T) {
    f:=new(Probe);defer free(f)
    if !probe_open(t,f) {return}
    defer probe_close(f)
    probe_drive(f)
    running:=cast(^Probe_World)editor.run_find(&f.s,0).world
    error,text:=probe_call(f,"play.observe",`{"targets":["Foe","Hero"],"nearest":2}`)
    testing.expectf(t,error.code==0,"%v",error)
    testing.expect_value(t,api.result_mismatch(Api_Play_Observe,text),"")
    answer:=probe_json(t,text)
    player,_:=answer["player"].(json.Object)
    position,_:=player["position"].(json.Array)
    testing.expect(t,len(position)==3 && position[0].(json.Float)==1,text)
    testing.expect(t,"stance" not_in player,"a body no plugin moves does not say")
    targets,_:=answer["targets"].(json.Array)
    if testing.expect_value(t,len(targets),1) {
        foe,_:=targets[0].(json.Object)
        testing.expect_value(t,foe["name"].(json.String) or_else "","Foe")
        testing.expect_value(t,foe["distance"].(json.Float) or_else 0,5)
        testing.expect_value(t,foe["bearing"].(json.Float) or_else 0,90)
        testing.expect(t,!(foe["on_screen"].(json.Boolean) or_else true),text)
    }
    core.report(host.app_world_storage(&f.app,running,core.Problems),f.hero,"test.broken","The hero is broken: fix it.")
    running.stance.hero=.Airborne
    error,text=probe_call(f,"play.observe",`{"step":{"for":2},"targets":["Foe"]}`)
    testing.expectf(t,error.code==0,"%v",error)
    testing.expect_value(t,api.result_mismatch(Api_Play_Observe,text),"")
    seen:=probe_json(t,text)
    stance,said:=seen["player"].(json.Object)["stance"].(json.String)
    testing.expect(t,said && stance!="Standing","in the air, as the plugin that moves it says")
    testing.expect_value(t,seen["ran"].(json.Float) or_else 0,2)
    testing.expect(t,"playing" not_in seen,"the state of the game is left out")
    problems,_:=seen["problems"].(json.Array)
    testing.expect_value(t,len(problems),1)
    error,text=probe_call(f,"play.observe",`{}`)
    testing.expect(t,error.code==0 && "problems" not_in probe_json(t,text),"a problem is said once")
    // Asking to move without moving, past the wall: stuck.
    error,_=probe_call(f,"play.input",`{"actions":[{"name":"move","vector":[1,0]}]}`)
    testing.expectf(t,error.code==0,"%v",error)
    for _ in 0..<3 {
        error,text=probe_call(f,"play.observe",`{"step":{"for":60}}`)
        testing.expectf(t,error.code==0,"%v",error)
    }
    testing.expect(t,(probe_json(t,text)["stuck"].(json.Boolean) or_else false),text)
    error,_=probe_call(f,"play.stop",`{}`)
    testing.expect_value(t,error.code,0)
    error,_=probe_call(f,"play.observe",`{}`)
    testing.expect(t,error.code!=0 && strings.contains(error.message,"play.start"),error.message)
}

// The monitors see the ticks of a step: a violation has its tick, the place of
// the body and its severity, and one that goes on counts in its record.
@(test)
the_monitors_report_a_violation_with_its_tick_place_and_severity :: proc(t:^testing.T) {
    f:=new(Probe);defer free(f)
    if !probe_open(t,f) {return}
    defer probe_close(f)
    probe_drive(f)
    error,text:=probe_call(f,"play.qa.report",`{}`)
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
    testing.expect(t,qa_of(&f.s,editor.run_find(&f.s,0))==nil,"nothing is reserved before play.qa.start")
    error,text=probe_call(f,"play.qa.start",`{"fall_below":-2,"stuck_seconds":0.5,"frame_ms":50}`)
    testing.expectf(t,error.code==0,"%v",error)
    testing.expect(t,strings.contains(text,`"repro": true`),text)
    f.app.stats.frame_ms=80
    running:=cast(^Probe_World)editor.run_find(&f.s,0).world
    transforms:=core.edit(&running.transforms,f.foe)
    transforms.scale.y=f32(math.inf_f32(1))
    error,_=probe_call(f,"play.step",`{"segments":[{"for":2,"keys":["Space"]},{"for":3}]}`)
    testing.expectf(t,error.code==0,"%v",error)
    transforms.scale.y=1
    error,_=probe_call(f,"play.input",`{"actions":[{"name":"move","vector":[1,0]}]}`)
    testing.expectf(t,error.code==0,"%v",error)
    error,_=probe_call(f,"play.step",`{"for":90}`)
    testing.expectf(t,error.code==0,"%v",error)
    error,text=probe_call(f,"play.qa.report",`{}`)
    testing.expectf(t,error.code==0,"%v",error)
    testing.expect_value(t,api.result_mismatch(Api_Play_Qa_Report,text),"")
    Violation :: struct {kind,severity:string,tick,count:int,position:[3]f32}
    Report :: struct {passed:bool,violations:[]Violation}
    report:Report
    testing.expect(t,json.unmarshal_string(text,&report,allocator=context.temp_allocator)==nil,text)
    testing.expect(t,!report.passed,text)
    kinds:[Api_Qa_Kind]int
    for v in report.violations {
        kind,named:=fmt.string_to_enum_value(Api_Qa_Kind,v.kind)
        testing.expect(t,named,v.kind)
        kinds[kind]+=1
        if kind==.Fell {
            testing.expect_value(t,v.severity,"Error")
            testing.expect_value(t,v.position.y,f32(-5))
            testing.expect(t,v.tick==1,text)
        }
    }
    testing.expectf(t,kinds[.Fell]==1 && kinds[.Stuck]==1 && kinds[.Frame_Time]==1 && kinds[.Non_Finite]==1,"%v %s",kinds,text)
}

// A repro plays what the run received from its first tick to the violation
// and fails there; fixed, it would pass.
// Whenever the monitors started: the log of the inputs starts with the run, and
// the repro starts them where the run did.
@(test)
a_repro_replays_the_inputs_of_a_run_and_fails_at_the_same_tick :: proc(t:^testing.T) {
    for late in ([]bool{false,true}) {repro_replay_case(t,late)}
}

@(private="file")
repro_replay_case :: proc(t:^testing.T,late:bool) {
    f:=new(Probe);defer free(f)
    if !probe_open(t,f) {return}
    defer probe_close(f)
    probe_drive(f)
    root:=base.test_folder(t,"playtest-qa")
    if root=="" {return}
    error:api.Error
    text:string
    if late {
        error,_=probe_call(f,"play.step",`{"for":1}`)
        testing.expectf(t,error.code==0,"%v",error)
    }
    error,text=probe_call(f,"play.qa.start",`{"fall_below":-2,"stuck_seconds":0,"non_finite":false,"problems":false}`)
    testing.expectf(t,error.code==0,"%v",error)
    testing.expect(t,strings.contains(text,`"repro": true`),text)
    error,_=probe_call(f,"play.input",`{"actions":[{"name":"move","vector":[1,0],"for":3}]}`)
    testing.expectf(t,error.code==0,"%v",error)
    error,_=probe_call(f,"play.step",`{"for":4}`)
    testing.expectf(t,error.code==0,"%v",error)
    error,_=probe_call(f,"play.step",`{"segments":[{"for":2},{"for":1,"keys":["Space"]},{"for":4}]}`)
    testing.expectf(t,error.code==0,"%v",error)
    f.s.project_root=root
    error,text=probe_call(f,"play.qa.report",`{"violation":0,"repro":true}`)
    f.s.project_root=""
    testing.expectf(t,error.code==0,"%v",error)
    Report :: struct {repro:string,violations:[]struct{kind:string,tick:u64}}
    report:Report
    testing.expect(t,json.unmarshal_string(text,&report,allocator=context.temp_allocator)==nil,text)
    if !testing.expect(t,len(report.violations)==1 && report.violations[0].kind=="Fell",text) {return}
    failing:=report.violations[0].tick
    testing.expect_value(t,report.repro,fmt.tprintf("tests/scenarios/bug_%d.mirai",failing))
    written,read_error:=os.read_entire_file(fmt.tprintf("%s/%s",root,report.repro),context.temp_allocator)
    testing.expect(t,read_error==nil,report.repro)
    scenario:editor.Scenario
    testing.expect_value(t,serial.text_decode(string(written),&scenario,context.temp_allocator),"")
    first_step,monitors,moves:=-1,-1,false
    for step,i in scenario.steps {
        if step.method=="play.step" && first_step<0 {first_step=i}
        if step.method=="play.qa.start" && monitors<0 {monitors=i}
        moves||=step.method=="play.input" && strings.contains(string(step.params),`"move"`)
    }
    testing.expect(t,len(scenario.steps)>0 && scenario.steps[len(scenario.steps)-1].method=="play.qa.report" && moves,string(written))
    testing.expectf(t,late==(first_step>=0 && first_step<monitors),"late %v: %s",late,string(written))
    error,_=probe_call(f,"play.stop",`{}`)
    testing.expect_value(t,error.code,0)
    error,text=probe_call(f,"play.scenario.run",fmt.tprintf(`{{"path":"%s/%s"}}`,root,report.repro))
    testing.expectf(t,error.code==0,"%v",error)
    Step :: struct {method:string,passed:bool,tick:u64}
    Replay :: struct {passed:bool,scenarios:[]struct{passed:bool,failure:string,tick:u64,ran:[]Step}}
    replay:Replay
    testing.expect(t,json.unmarshal_string(text,&replay,allocator=context.temp_allocator)==nil,text)
    if !testing.expect(t,!replay.passed && len(replay.scenarios)==1,text) {return}
    played:=replay.scenarios[0]
    testing.expect(t,strings.contains(played.failure,"play.qa.report"),text)
    testing.expect(t,len(played.ran)>0 && played.ran[len(played.ran)-1].tick==failing,text)
    testing.expectf(t,played.tick==failing,"tick %d of %d: %s",played.tick,failing,text)
}

// Without fall_below the monitors take a height under the lowest of the
// scene, and falls false turns them off.
@(test)
the_monitors_take_the_height_of_a_fall_from_the_scene :: proc(t:^testing.T) {
    f:=new(Probe);defer free(f)
    if !probe_open(t,f) {return}
    defer probe_close(f)
    probe_drive(f)
    error,_:=probe_call(f,"play.qa.start",`{}`)
    testing.expectf(t,error.code==0,"%v",error)
    q:=qa_of(&f.s,editor.run_find(&f.s,0))
    testing.expect(t,q.limits.falls && q.limits.fall_below==-QA_FALL_MARGIN,"under the entities of the scene, at height 0")
    error,_=probe_call(f,"play.qa.start",`{"falls":false}`)
    testing.expectf(t,error.code==0,"%v",error)
    testing.expect(t,!q.limits.falls)
    error,_=probe_call(f,"play.qa.start",`{"fall_below":-2}`)
    testing.expectf(t,error.code==0,"%v",error)
    testing.expect(t,q.limits.falls && q.limits.fall_below==-2)
}

// The audit names what is broken in the game that plays, errors first, each
// with its entity; the document has none of it, and with no game play.audit
// says how to start one while scene.audit reads the document.
@(test)
the_audit_flags_what_is_broken_with_its_entity_errors_first :: proc(t:^testing.T) {
    f:=new(Probe);defer free(f)
    if !probe_open(t,f) {return}
    defer probe_close(f)
    probe_drive(f)
    Flag :: struct {severity,area,code,entity:string}
    Audit :: struct {passed:bool,flags:[]Flag,summary:struct {problems:int}}
    audit :: proc(t:^testing.T,f:^Probe,method,params:string) -> (answer:Audit) {
        error,text:=probe_call(f,method,params)
        if !testing.expectf(t,error.code==0,"%s: %v",method,error) {return}
        testing.expect_value(t,api.result_mismatch(Api_Audit,text),"")
        testing.expect(t,json.unmarshal_string(text,&answer,allocator=context.temp_allocator)==nil,text)
        return
    }
    // It draws and times frames, so it takes its turn on the GPU as capture does; scene.audit only reads.
    methods:=&editor.api_state(&f.s).server
    testing.expect(t,.Draws in api.method_find(methods,"play.audit").flags,"play.audit must wait for the GPU work of others")
    testing.expect(t,.Draws not_in api.method_find(methods,"scene.audit").flags,"scene.audit must not queue for a frame")
    testing.expect(t,audit(t,f,"play.audit",`{}`).passed,"a sound game passes")
    running:=cast(^Probe_World)editor.run_find(&f.s,0).world
    core.report(host.app_world_storage(&f.app,running,core.Problems),f.hero,"test.broken","The hero is broken: fix it.")
    core.report(host.app_world_storage(&f.app,running,core.Problems),f.hero,"gui.bind","Unknown field")
    core.edit(&running.transforms,f.foe).scale.y=math.inf_f32(1)
    f.app.stats.frame_ms=80
    found:=audit(t,f,"play.audit",`{"frame_ms_budget":50}`)
    testing.expect(t,!found.passed && found.summary.problems==2)
    seen:map[string]Flag
    seen.allocator=context.temp_allocator
    for flag in found.flags {seen[flag.code]=flag}
    testing.expect(t,len(found.flags)>0 && found.flags[0].severity=="Error","errors first")
    testing.expect_value(t,seen["gui.bind"],Flag{"Error","Problems","gui.bind","Hero"})
    testing.expect_value(t,seen["test.broken"],Flag{"Error","Problems","test.broken","Hero"})
    testing.expect_value(t,seen["physics.non_finite_transform"].entity,"Foe")
    testing.expect_value(t,seen["performance.frame_over_budget"].severity,"Warn")
    testing.expect(t,audit(t,f,"scene.audit",`{"world":"Document"}`).passed,"the document has neither")
    testing.expect(t,!audit(t,f,"scene.audit",`{}`).passed,"Auto reads the game that plays")
    core.edit(&running.transforms,f.foe).scale.y=1
    stepped:=audit(t,f,"play.audit",`{"ticks":3,"frame_ms_budget":0}`)
    for flag in stepped.flags {testing.expect(t,flag.code!="physics.non_finite_transform" && flag.area!="Performance",flag.code)}
    error,_:=probe_call(f,"play.stop",`{}`)
    testing.expect_value(t,error.code,0)
    error,_=probe_call(f,"play.audit",`{}`)
    testing.expect(t,error.code!=0 && strings.contains(error.message,"play.start"),error.message)
    error,_=probe_call(f,"scene.audit",`{"world":"Game"}`)
    testing.expect(t,error.code!=0,"no game to read")
    testing.expect(t,audit(t,f,"scene.audit",`{}`).passed,"without a game Auto reads the document")
}

// The bot moves over the cells of the world, the same with the same seed,
// and its bugs come with repros; a game that asks to quit does not end it.
// It goes to each cell as a drive does: by the way a plugin gives.
@(test)
the_bot_explores_the_same_with_the_same_seed_and_a_quit_does_not_end_it :: proc(t:^testing.T) {
    f:=new(Probe);defer free(f)
    if !probe_open(t,f) {return}
    defer probe_close(f)
    probe_drive(f)
    root:=base.test_folder(t,"playtest-qa")
    if root=="" {return}
    params:=`{"seed":7,"for":150,"move":"move","jump":"jump","cell":1}`
    play :: proc(t:^testing.T,f:^Probe,root,params:string) -> string {
        error,_:=probe_call(f,"play.stop",`{}`)
        testing.expect_value(t,error.code,0)
        error,_=probe_call(f,"play.start",`{}`)
        testing.expect_value(t,error.code,0)
        running:=cast(^Probe_World)editor.run_find(&f.s,0).world
        running.quit_at=40
        running.bindings={} // the bot reads the actions once the first tick built them
        error,_=probe_call(f,"play.qa.start",`{"fall_below":-2,"stuck_seconds":0,"non_finite":false,"problems":false}`)
        testing.expect_value(t,error.code,0)
        text:string
        f.s.project_root=root
        error,text=probe_call(f,"play.explore",params)
        f.s.project_root=""
        testing.expectf(t,error.code==0,"%v",error)
        return strings.clone(text,context.temp_allocator)
    }
    first:=play(t,f,root,params)
    testing.expect_value(t,api.result_mismatch(Api_Play_Explore_Result,first),"")
    testing.expect(t,editor.run_find(&f.s,0)!=nil,"the run goes on after the game asks to quit")
    testing.expect_value(t,play(t,f,root,params),first)
    answer:=probe_json(t,first)
    testing.expect_value(t,answer["ran"].(json.Float) or_else 0,150)
    testing.expect_value(t,answer["stopped"].(json.String) or_else "","Ticks")
    testing.expect(t,(answer["cells"].(json.Float) or_else 0)>1,first)
    exits,_:=answer["exits"].(json.Array)
    testing.expect_value(t,len(exits),1)
    violations,_:=answer["violations"].(json.Array)
    repros,_:=answer["repros"].(json.Array)
    testing.expect(t,len(violations)>0 && len(repros)==1,first)
    testing.expect(t,!strings.contains(first,`"repro_error"`),first)
    testing.expect(t,(cast(^Probe_World)editor.run_find(&f.s,0).world).stance.routes>0,"it asks for the way to its cell")
    error,_:=probe_call(f,"play.explore",`{"for":10,"move":"nothing"}`)
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
}

// The nearest cell it was never in, whatever the tie-breaks of the seed, one
// it missed after the others and, turning back, only where it has been; a
// page presses what it never pressed and goes back by what led to others.
@(test)
the_bot_goes_toward_new_cells_and_presses_every_button_of_a_menu_once :: proc(t:^testing.T) {
    keys:[128][2]i32
    visits:[128]u16
    misses:[128]u8
    cells:=Explore_Cells{keys=keys[:],visits=visits[:],misses=misses[:]}
    for x in -3..=3 {
        for z in -3..=0 {explore_cell_enter(&cells,{i32(x),i32(z)})}
    }
    been:=cells.count
    testing.expect_value(t,explore_cell_of({-1,0,-0.5},1),[2]i32{-1,-1})
    testing.expect_value(t,explore_cell_middle({-1,2},2,5),[3]f32{-1,5,5})
    for seed in 1..=4 {
        rng:=base.rng_make(u64(seed))
        testing.expect_value(t,explore_target(&cells,{0,0},false,&rng).y,i32(1))
        for x in -1..=1 {
            for _ in 0..<2 {explore_cell_miss(&cells,{i32(x),1})}
        }
        target:=explore_target(&cells,{0,0},false,&rng)
        testing.expectf(t,target.y>=1 && (target.y>1 || abs(target.x)>1),"a cell it missed twice comes after those it did not: %v",target)
        testing.expectf(t,explore_target(&cells,{0,0},true,&rng).y<=0,"turning back, only where it has been")
        misses={}
    }
    testing.expect_value(t,cells.count,been)

    nodes:[16]Explore_Ui_Node
    pages:[8]Explore_Ui_Page
    edges:[8]Explore_Ui_Edge
    u:=Explore_Ui{nodes=nodes[:],pages=pages[:],edges=edges[:]}
    main:=[?]Explore_Ui_Button{{"ui/main.ui|start",true},{"ui/main.ui|options",true},{"ui/main.ui|locked",false}}
    options:=[?]Explore_Ui_Button{{"ui/options.ui|back",true},{"ui/options.ui|sound",true}}
    press :: proc(u:^Explore_Ui,buttons:[]Explore_Ui_Button,choice:Explore_Ui_Choice) -> int {
        node:=explore_ui_node_of(u,buttons[choice.button].key)
        u.nodes[node].activated=true
        return node
    }
    a:=explore_ui_page_of(&u,main[:])
    choice:=explore_ui_choose(&u,a,main[:])
    testing.expect_value(t,choice,Explore_Ui_Choice{kind=.Press,button=0})
    press(&u,main[:],choice)
    choice=explore_ui_choose(&u,a,main[:])
    testing.expect_value(t,choice,Explore_Ui_Choice{kind=.Press,button=1})
    node:=press(&u,main[:],choice)
    b:=explore_ui_page_of(&u,options[:])
    explore_ui_edge_note(&u,a,b,node)
    testing.expect_value(t,explore_ui_page_of(&u,main[:]),a)
    for i in 0..<2 {
        choice=explore_ui_choose(&u,b,options[:])
        testing.expect_value(t,choice,Explore_Ui_Choice{kind=.Press,button=i})
        press(&u,options[:],choice)
    }
    // Every button is pressed and only going back is left, then nothing.
    testing.expect_value(t,explore_ui_choose(&u,b,options[:]).kind,Explore_Ui_Choice_Kind.Back)
    testing.expect_value(t,explore_ui_choose(&u,b,options[:]).kind,Explore_Ui_Choice_Kind.Back)
    testing.expect_value(t,explore_ui_choose(&u,b,options[:]).kind,Explore_Ui_Choice_Kind.Done)
    testing.expect(t,!u.nodes[explore_ui_node_of(&u,"ui/main.ui|locked")].activated)
}


@(test)
the_audit_reads_screen_geometry_even_without_a_gpu :: proc(t:^testing.T) {
    f:=new(Probe);defer free(f)
    if !probe_open(t,f) {return}
    defer probe_close(f)
    g:=host.app_world_storage(&f.app,editor.run_find(&f.s,0).world,egui.Gui)
    if !testing.expect(t,g!=nil) {return}
    content:=host.Content_Ui{id={2,1},generation=1}
    tree:=&content.tree
    if !testing.expect(t,ui.tree_init(tree)) {return}
    defer ui.tree_destroy(tree)
    style,_:=ui.tree_style(tree,{text={size=14,color={255,255,255,255},ellipsis=true}})
    pane:=ui.tree_node(tree,-1,{kind=.Box,clip=true,layout={width=ui.fixed(100),height=ui.fixed(40)}})
    ui.tree_node(tree,pane,{kind=.Button,name="one",layout={width=ui.fixed(100),height=ui.fixed(40)}})
    ui.tree_node(tree,pane,{kind=.Button,name="two",layout={width=ui.fixed(100),height=ui.fixed(40)}})
    ui.tree_node(tree,-1,{kind=.Button,name="top",float={to=.Surface},layout={width=ui.fixed(100),height=ui.fixed(40)}})
    ui.tree_node(tree,-1,{kind=.Text,name="label",text="Inventory",style=style,layout={width=ui.fixed(12),height=ui.fixed(24)}})
    ctx:ui.Context
    if !testing.expect(t,ui.context_init(&ctx,{navigation=true})) {return}
    defer ui.context_destroy(&ctx)
    g.surfaces[0]={ctx=&ctx,shown=true,rect={0,0,800,600}}
    append(&g.instances,egui.Instance{entity=f.hero,asset=content.id,generation=1,shown=true,top=true})
    append(&g.plan,egui.Planned{entity=f.hero,content=&content,top=true,input=.Menu})
    defer {delete(g.instances);delete(g.plan);g^={}}
    inst:=&g.instances[0].instance
    if !testing.expect(t,ui.tree_instance_init(inst,tree,nil)) {return}
    defer ui.tree_instance_destroy(inst)
    for broken in ([2]bool{true,false}) {
        if !broken {
            tree.nodes[pane].layout.width=ui.fixed(200)
            tree.nodes[3].float.offset.x=300
            tree.nodes[4].layout.width=ui.fixed(140)
        }
        ui.frame_begin(&ctx,{size={800,600},scale=1,pointer_absent=true})
        ui.id_push(&ctx,egui.screen_scope(&ctx,f.hero))
        ui.tree_build(&ctx,tree,inst,{})
        ui.id_pop(&ctx)
        ui.frame_end(&ctx)
        err,text:=probe_call(f,"play.audit",`{"frame_ms_budget":0}`)
        if !testing.expectf(t,err.code==0,"%v",err) {return}
        for code in ([]string{"ui.control_clipped","ui.control_overlap","ui.text_overflow"}) {
            testing.expectf(t,strings.contains(text,code)==broken,"%s: %s",code,text)
        }
        if !broken {testing.expect(t,!strings.contains(text,`"Ui"`),text)}
    }
}

@(test)
the_audit_flags_vram_spill_placeholders_invalid_reach_and_shadow_lights :: proc(t:^testing.T) {
    f:=new(Probe);defer free(f)
    if !probe_open(t,f) {return}
    defer probe_close(f)
    running:=cast(^Probe_World)editor.run_find(&f.s,0).world

    // 1. Placeholders: gameplay component or non-primitive name flagged; whitebox/material/mesh not flagged.
    core.add(&running.meshes,f.hero,erender.MESH_RENDERER_DEFAULT) // Hero has Probe_Health (game component)
    chest:=core.create(&running.entities)
    core.add(&running.names,chest,core.name_make("TreasureChest"))
    core.add(&running.meshes,chest,erender.MESH_RENDERER_DEFAULT)
    wall:=core.create(&running.entities)
    core.add(&running.names,wall,core.name_make("Wall_North_01"))
    core.add(&running.meshes,wall,erender.MESH_RENDERER_DEFAULT)
    colored:=core.create(&running.entities)
    core.add(&running.names,colored,core.name_make("AuthoredProp"))
    core.add(&running.meshes,colored,erender.Mesh_Renderer{shape=.Cube,material={1,2},shadows=true})
    tinted:=core.create(&running.entities)
    core.add(&running.names,tinted,core.name_make("WhiteboxTable"))
    core.add(&running.meshes,tinted,erender.MESH_RENDERER_DEFAULT)
    core.add(&running.values,tinted,erender.Material_Values{color={0.4,0.3,0.2,1}})

    Interaction_Case :: struct {name:string,item:scene.Interactable,collider,warn:bool}
    cases:=[]Interaction_Case{
        {"ConePickup",{reach=2,mode=.Look,sight=true,enabled=true},false,false},
        {"ZeroReachLever",{mode=.Look,sight=true,enabled=true},true,true},
        {"BehindGlass",{reach=2,mode=.Look,enabled=true},false,false},
        {"ProximityPickup",{reach=2,mode=.Proximity,sight=true,enabled=true},false,false},
        {"NegativeReach",{reach=-1,mode=.Proximity,enabled=true},false,true},
        {"Disabled",{mode=.Look,sight=true},false,false},
    }
    for c in cases {
        e:=core.create(&running.entities)
        core.add(&running.names,e,core.name_make(c.name))
        core.add(&running.interactables,e,c.item)
        if c.collider {core.add(&running.colliders,e,Collider{})}
    }

    // 3. Shadow lights: 17 shadow-casting Point_Light / Spot_Light entities flagged.
    for i in 0..<10 {
        e:=core.create(&running.entities)
        core.add(&running.points,e,erender.Point_Light{shadows=true})
    }
    for i in 0..<7 {
        e:=core.create(&running.entities)
        core.add(&running.spots,e,erender.Spot_Light{shadows=true})
    }
    core.settle(&f.info,running,nil)
    core.hierarchy_settle(&running.hierarchy,&running.parents,&running.entities)

    // 4. VRAM spill + GPU time + >2x frame budget -> Error (passed=false).
    renderer:=new(gpu.Renderer,context.temp_allocator)
    renderer.stats.host_memory=2
    renderer.stats.gpu_ms=12.5
    f.app.renderer=renderer
    f.app.stats.frame_ms=110
    defer {f.app.renderer=nil}

    err,text:=probe_call(f,"play.audit",`{"frame_ms_budget":50}`)
    if !testing.expectf(t,err.code==0,"%v",err) {return}
    testing.expect_value(t,api.result_mismatch(Api_Audit,text),"")

    Flag :: struct {severity,area,code,entity:string}
    Summary :: struct {gpu_ms:f32,host_memory:int}
    Result :: struct {passed:bool,flags:[]Flag,total_errors,total_warnings,truncated:int,summary:Summary}
    res:Result
    if !testing.expect(t,json.unmarshal_string(text,&res,allocator=context.temp_allocator)==nil,text) {return}
    testing.expect(t,!res.passed,"VRAM spill and >2x frame budget must fail audit")
    testing.expect_value(t,res.summary.host_memory,2)
    testing.expect_value(t,res.summary.gpu_ms,f32(12.5))

    has_flag :: proc(flags:[]Flag,code,entity,severity:string) -> bool {
        for f in flags {
            if f.code==code && (entity=="" || f.entity==entity) && (severity=="" || f.severity==severity) {return true}
        }
        return false
    }
    testing.expect(t,has_flag(res.flags,"render.vram_spilled","","Error"),text)
    testing.expect(t,has_flag(res.flags,"performance.frame_over_budget","","Error"),text)
    testing.expect(t,has_flag(res.flags,"render.placeholder_mesh","Hero","Warn"),text)
    testing.expect(t,has_flag(res.flags,"render.placeholder_mesh","TreasureChest","Warn"),text)
    testing.expect(t,!has_flag(res.flags,"render.placeholder_mesh","Wall_North_01",""),"whitebox wall must not flag")
    testing.expect(t,!has_flag(res.flags,"render.placeholder_mesh","AuthoredProp",""),"authored material must not flag")
    testing.expect(t,!has_flag(res.flags,"render.placeholder_mesh","WhiteboxTable",""),"tinted whitebox cube must not flag")
    testing.expect(t,!has_flag(res.flags,"interaction.look_without_collider","",""),text)
    for c in cases {
        testing.expectf(t,has_flag(res.flags,"interaction.invalid_reach",c.name,"Warn")==c.warn,
            "%s: %s",c.name,text)
    }
    testing.expect(t,has_flag(res.flags,"render.shadow_lights_many","","Warn"),text)

    for i in 0..<AUDIT_FLAGS {
        e:=core.create(&running.entities)
        core.add(&running.names,e,core.name_make(fmt.tprintf("TreasureChest%d",i)))
        core.add(&running.meshes,e,erender.MESH_RENDERER_DEFAULT)
    }
    core.settle(&f.info,running,nil)
    err,text=probe_call(f,"play.audit",`{"frame_ms_budget":0}`)
    if !testing.expectf(t,err.code==0,"%v",err) {return}
    capped:Result
    if !testing.expect(t,json.unmarshal_string(text,&capped,allocator=context.temp_allocator)==nil) {return}
    testing.expect(t,!capped.passed && capped.total_errors==1 && capped.total_warnings>=AUDIT_FLAGS)
    testing.expect_value(t,len(capped.flags),AUDIT_FLAGS)
    testing.expect_value(t,capped.truncated,capped.total_warnings+1-AUDIT_FLAGS)
    testing.expect(t,has_flag(capped.flags,"render.vram_spilled","","Error"))

    renderer.stats.host_memory=0
    err,text=probe_call(f,"play.audit",`{"frame_ms_budget":0}`)
    if !testing.expectf(t,err.code==0,"%v",err) {return}
    cleared:Result
    decoded:=json.unmarshal_string(text,&cleared,allocator=context.temp_allocator)
    if !testing.expect(t,decoded==nil,text) {return}
    testing.expect(t,cleared.passed && cleared.summary.host_memory==0,text)
    testing.expect(t,!has_flag(cleared.flags,"render.vram_spilled","",""),text)
}

// Continuous QA monitors catch a frozen camera, a detached/collapsed camera
// and an active bone snap during stepped play, while clean controls pass.
@(test)
play_qa_catches_camera_frozen_detached_and_bone_snap :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        start_params:string,
        cam_pos:[3]f32,
        ahead:f32, // m along X a portal took the camera by, before its body
        cam_frozen,rig_snap:bool,
        step_params:string,
        expect_kind:string, // "" means expect pass
    }
    cases:=[?]Case{
        {name="clean_look",start_params=`{"camera_min_distance":0.35,"camera_max_distance":8}`,cam_pos={1,1.5,3},step_params=`{"for":4,"mouse_delta":[40,0]}`,expect_kind=""},
        {name="camera_frozen",start_params=`{"camera_min_distance":0.35,"camera_max_distance":8}`,cam_pos={1,1.5,3},cam_frozen=true,step_params=`{"for":4,"mouse_delta":[40,0]}`,expect_kind="Camera_Frozen"},
        {name="camera_detached_15m",start_params=`{}`,cam_pos={1,1.5,16},step_params=`{"for":2}`,expect_kind="Camera_Detached"},
        {name="camera_through_a_portal",start_params=`{}`,cam_pos={101,1.5,3},ahead=100,step_params=`{"for":2}`,expect_kind=""},
        {name="camera_detached_past_a_portal",start_params=`{}`,cam_pos={101,1.5,16},ahead=100,step_params=`{"for":2}`,expect_kind="Camera_Detached"},
        {name="camera_left_behind_by_a_portal",start_params=`{}`,cam_pos={101,1.5,3},step_params=`{"for":2}`,expect_kind="Camera_Detached"},
        {name="camera_collapsed_floor",start_params=`{"camera_min_distance":0.35}`,cam_pos={1,0.1,0},step_params=`{"for":2}`,expect_kind="Camera_Detached"},
        {name="bone_snap",start_params=`{}`,cam_pos={1,1.5,3},rig_snap=true,step_params=`{"for":2}`,expect_kind="Bone_Snap"},
    }
    Violation :: struct {kind,severity:string,tick:int,value,limit:f32}
    Report :: struct {passed:bool,violations:[]Violation}

    for c in cases {
        f:=new(Probe);defer free(f)
        if !probe_open(t,f) {return}
        defer probe_close(f)
        probe_drive(f)
        running:=cast(^Probe_World)editor.run_find(&f.s,0).world
        cam:=core.create(&running.entities)
        core.add(&running.names,cam,core.name_make("PlayerCamera"))
        running.view.camera=cam
        running.view.position={1,1.5,3}
        running.cam_yaw=0.001 // enable rig provider baseline pose before arming
        core.settle(&f.info,running,nil)

        err,obs:=probe_call(f,"play.observe",`{}`)
        if !testing.expectf(t,err.code==0,"%s observe: %v",c.name,err) {continue}
        testing.expect(t,strings.contains(obs,`"camera"`),obs)

        err,_=probe_call(f,"play.qa.start",c.start_params)
        if !testing.expectf(t,err.code==0,"%s start: %v",c.name,err) {continue}

        running.view.position=c.cam_pos
        if c.ahead!=0 {running.view.ahead=mm.transform_matrix({position={c.ahead,0,0},rotation=1,scale={1,1,1}})}
        running.cam_frozen=c.cam_frozen
        running.rig_snap=c.rig_snap
        err,_=probe_call(f,"play.step",c.step_params)
        if !testing.expectf(t,err.code==0,"%s step: %v",c.name,err) {continue}

        text:string
        err,text=probe_call(f,"play.qa.report",`{}`)
        if !testing.expectf(t,err.code==0,"%s report: %v",c.name,err) {continue}
        report:Report
        testing.expect(t,json.unmarshal_string(text,&report,allocator=context.temp_allocator)==nil,text)
        if c.expect_kind=="" {
            testing.expectf(t,report.passed,"%s expected pass: %s",c.name,text)
        } else {
            found:=false
            for v in report.violations {
                if v.kind==c.expect_kind && v.severity=="Error" {found=true;break}
            }
            testing.expectf(t,!report.passed && found,"%s expected %s: %s",c.name,c.expect_kind,text)
        }
    }
}
