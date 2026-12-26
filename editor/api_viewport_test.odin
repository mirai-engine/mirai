package editor

import "core:encoding/json"
import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:testing"
import "mirai:core"
import "mirai:editor/api"
import "mirai:editor/history"
import erender "mirai:engine/render"
import "mirai:project"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"

@(test)
scene_only_capture_omits_editor_ghosts :: proc(t:^testing.T) {
    session:=Session{mode=.Edit}
    testing.expect(t,ghosts_shown(&session))
    session.scene_only_capture=true
    testing.expect(t,!ghosts_shown(&session))
}

@(test)
view_viewport_returns_the_requested_message_snapshot_without_recapturing :: proc(t:^testing.T) {
    root:=base.test_folder(t,"view-viewport")
    if root=="" {return}
    saved:=[2]string{"first message image","second message image"}
    requests:=[2]string{"12-0","12-2"}
    for request,index in requests {
        folder:=project.path(root,fmt.tprintf(".mirai/ai/%s",request),allocator=context.temp_allocator)
        testing.expect(t,os.make_directory_all(folder)==nil)
        testing.expect(t,os.write_entire_file(project.path(folder,AI_FILE_IMAGE,allocator=context.temp_allocator),saved[index])==nil)
    }
    s:=Session{project_root=root}
    server:=api.Server{}
    method:=api.Method{params_id=Api_Viewport_Params,result_id=Api_Viewport_Result}
    params:Api_Viewport_Params
    for request,index in requests {
        base.text_set(params.request[:],request)
        result:Api_Viewport_Result
        call:=api.Call{server=&server,method=&method,params=&params,result=&result,allocator=context.temp_allocator}
        api_view_viewport(&s,&call)
        testing.expect(t,!call.failed)
        testing.expect_value(t,call.image,result.path)
        shown,read:=os.read_entire_file(call.image,context.temp_allocator)
        testing.expect(t,read==nil)
        testing.expect_value(t,string(shown),saved[index])
    }
    for request in ([]string{"../12-0","12-0/../../secret","12--2","0-0","12-3"}) {
        base.text_set(params.request[:],request)
        result:Api_Viewport_Result
        call:=api.Call{server=&server,method=&method,params=&params,result=&result,allocator=context.temp_allocator}
        api_view_viewport(&s,&call)
        testing.expect(t,call.failed)
        testing.expect_value(t,result.path,"")
    }
    // Without a request it is the turn of the caller; outside a turn it says so.
    base.text_set(params.request[:],"")
    answer:Api_Viewport_Result
    outside:=api.Call{server=&server,method=&method,params=&params,result=&answer,allocator=context.temp_allocator}
    api_view_viewport(&s,&outside)
    testing.expect(t,outside.failed && outside.error.code==api.INVALID_PARAMS,outside.error.message)
    m:=new(Ai,context.temp_allocator)
    m.task_count=1
    base.text_set(m.tasks[0].name[:],requests[1])
    s.ai=m
    turn:=api.Call{server=&server,method=&method,params=&params,result=&answer,allocator=context.temp_allocator,client_tag=requests[1]}
    api_view_viewport(&s,&turn)
    testing.expect(t,!turn.failed && answer.path!="",turn.error.message)
}

@(private)
@(test_world,editor="Camera_Editor")
Camera_World :: struct {
    using world:Test_World,
    using scene_tables:Test_Scene,
    cameras:core.Table(erender.Camera),
}
@(private) Camera_Editor :: struct {api:Api}

@(test)
camera_set_takes_a_fov_and_looks_through_a_camera_of_the_scene_without_editing_it :: proc(t:^testing.T) {
    world:Camera_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    rig,eye,cube,flat:=core.create(&world.entities),core.create(&world.entities),core.create(&world.entities),core.create(&world.entities)
    forward:=linalg.normalize([3]f32{-1,-0.5,0})
    core.add(&world.ids,rig,{value=1});core.add(&world.ids,eye,{value=2});core.add(&world.ids,cube,{value=3});core.add(&world.ids,flat,{value=4})
    core.add(&world.transforms,rig,core.Transform{position={10,0,0},rotation=1,scale={1,1,1}})
    core.add(&world.transforms,eye,core.Transform{position={0,2,5},rotation=mm.quat_look(forward,{0,1,0}),scale={1,1,1}})
    core.add(&world.transforms,cube,core.Transform{rotation=1,scale={1,1,1}})
    core.add(&world.transforms,flat,core.Transform{rotation=1,scale={1,1,1}})
    core.add(&world.parents,eye,core.Parent{entity=rig})
    core.add(&world.cameras,eye,erender.Camera{fov=40*mm.RAD_PER_DEG,near=0.1,active=true})
    core.add(&world.cameras,flat,erender.Camera{projection=.Orthographic,height=10,active=true})
    test_world_settle(&world)
    selection:history.Selection;defer delete(selection.entities)
    viewport:Viewport
    viewport_init(&viewport);defer viewport_free(&viewport)
    viewport.size={1280,720}
    gui:Editor_Ui;edits:history.Edits;defer history.edits_free(&edits)
    document:Document
    editor:Camera_Editor
    session:=Session{info=test_world_info(&world),edit_world=&world,editor_world=&editor,selection=&selection,viewport=&viewport,gui=&gui,edits=&edits,document=&document}
    history.edits_rebase(&edits,edited_world(&session))
    api_opened,api_problem:=api_open(&session,0,true)
    if !testing.expectf(t,api_opened==.None,"%v: %s",api_opened,api_problem) {return};defer api_close(&session)
    state:=api_state(&session);state.poll_temp=context.temp_allocator
    out:serial.Writer;serial.writer_init(&out);defer serial.writer_destroy(&out)
    execute :: proc(state:^Api_State,out:^serial.Writer,params:string) -> (error:api.Error,result:Api_Camera_Result) {
        base.arena_reset(&state.server.scratch);serial.writer_reset(out)
        error,_=api.method_execute(&state.server,api.method_find(&state.server,"camera.set"),params,out)
        if error.code==0 {json.unmarshal(serial.writer_bytes(out),&result,allocator=context.temp_allocator)}
        return
    }
    near :: proc(a,b:[3]f32) -> bool {return linalg.length(a-b)<1e-3}
    scene_state,transforms,cameras:=history.edits_scene_state(&edits),world.transforms.version,world.cameras.version

    error,result:=execute(state,&out,"{}")
    testing.expect_value(t,error.code,0)
    testing.expect_value(t,result.fov_y,VIEW_FOV)
    error,result=execute(state,&out,`{"fov":30}`)
    testing.expect_value(t,error.code,0)
    testing.expect_value(t,result.fov_y,f32(30))
    testing.expect_value(t,viewport.camera.fov_y,f32(30))
    for wrong in ([]string{`{"fov":0.5}`,`{"fov":171}`,`{"fov":"wide"}`}) {
        error,_=execute(state,&out,wrong)
        testing.expect_value(t,error.code,api.INVALID_PARAMS)
    }
    testing.expect_value(t,viewport.orbit.fov,f32(30*mm.RAD_PER_DEG))

    error,result=execute(state,&out,`{"entity":"0000000000000002"}`)
    testing.expect_value(t,error.code,0)
    testing.expectf(t,near(orbit_position(viewport.orbit),{10,2,5}) && near(result.position,{10,2,5}),"the eye of the camera, under its parent: %v",result.position)
    testing.expectf(t,near(linalg.normalize(viewport.orbit.target-orbit_position(viewport.orbit)),forward),"where the camera looks: %v",viewport.orbit.target)
    testing.expect(t,abs(result.fov_y-40)<1e-3 && abs(viewport.camera.fov_y-40)<1e-3,"the fov of the camera, in degrees")
    error,result=execute(state,&out,`{"entity":"0000000000000002","fov":70,"distance":4}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,near(result.position,{10,2,5}) && result.fov_y==70 && abs(result.distance-4)<1e-4,"fov and distance apply over the camera")
    for wrong in ([]string{`{"entity":"0000000000000002","position":[0,0,0]}`,`{"entity":"0000000000000002","yaw":1}`,`{"entity":"0000000000000003"}`,`{"entity":"0000000000000004"}`,`{"entity":"0000000000000063"}`}) {
        error,_=execute(state,&out,wrong)
        testing.expectf(t,error.code==api.INVALID_PARAMS,"%s: %v",wrong,error)
    }
    testing.expect_value(t,viewport.orbit.fov,f32(70*mm.RAD_PER_DEG))
    testing.expect_value(t,history.edits_scene_state(&edits),scene_state)
    testing.expect_value(t,world.transforms.version,transforms)
    testing.expect_value(t,world.cameras.version,cameras)
    testing.expect_value(t,len(edits.steps),0)
    // While the game is viewed, a camera set holds the view over the game's camera until game gives it back;
    // editing, it holds nothing.
    testing.expect(t,!session.play_camera_held)
    session.mode=.Play
    error,_=execute(state,&out,`{"position":[1,2,3],"target":[0,0,0]}`)
    testing.expect(t,error.code==0 && session.play_camera_held,"a camera set while playing holds the view")
    error,_=execute(state,&out,`{"game":true,"position":[1,2,3],"target":[0,0,0]}`)
    testing.expect(t,error.code!=0 && session.play_camera_held,"game places no camera")
    error,_=execute(state,&out,`{"game":true}`)
    testing.expect(t,error.code==0 && !session.play_camera_held,"game gives the view back")
    error,_=execute(state,&out,`{}`)
    testing.expect(t,error.code==0 && !session.play_camera_held,"a camera set that places nothing holds nothing")
    // Paused by the user, the editor's camera shows the scene already: a camera set holds nothing past a resume.
    session.mode,session.play_stepped=.Paused,false
    error,_=execute(state,&out,`{"position":[1,2,3],"target":[0,0,0]}`)
    testing.expect(t,error.code==0 && !session.play_camera_held,"paused by the user, a camera set holds nothing")
    session.mode=.Edit
}
