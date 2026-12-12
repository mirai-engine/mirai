package animation_editor

import "core:fmt"
import "core:strings"
import "core:testing"
import "mirai:core"
import "mirai:editor/api"
import erender "mirai:engine/render"
import "mirai:std/base"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"

result_shape_mismatch :: proc($T:typeid,text:string) -> string {return api.result_mismatch(T,text)}

@(test)
inspectors_read_every_definition_kind_and_the_parts_of_an_instance :: proc(t:^testing.T) {
    f:=new(Pose_Bake_Test);defer free(f);if !pose_bake_test_init(f,t,"inspect") {return};defer pose_bake_test_destroy(f)
    library:=setup_test_character(f,t)
    a:=&f.authoring
    setup_defaults:=Setup_Params{want=SETUP_ALL};asset_defaults:=Asset_Inspect_Params{limit=128};instance_defaults:=Instance_Inspect_Params{limit=128}
    authoring_test_register(a,t,"setup",Setup_Params,setup,&setup_defaults)
    authoring_test_register(a,t,"asset",Asset_Inspect_Params,asset_inspect,&asset_defaults)
    authoring_test_register(a,t,"instance",Instance_Inspect_Params,instance_inspect,&instance_defaults)
    preview_defaults:=new(Preview_Params,context.temp_allocator);preview_defaults.dt,preview_defaults.limit,preview_defaults.trace_limit=1.0/60,256,16;request_rows_defaults(preview_defaults)
    authoring_test_register(a,t,"preview",Preview_Params,preview,preview_defaults)
    test_locomotion_modes(&f.info)
    result:=authoring_test_execute(a,"setup",fmt.tprintf(`{{"entity":"0000000000000011","library":"%s","folder":"c"}}`,authoring_test_id_text(library)))
    if !testing.expectf(t,result.code==0,"%s %s",result.message,result.data) {return}
    testing.expect_value(t,result_shape_mismatch(Setup_Result,api.json_compact(string(serial_bytes(a)))),"")
    expect :: proc(t:^testing.T,a:^Authoring_Test,request:string,needles:..string,loc:=#caller_location) {
        result:=authoring_test_execute(a,"asset",request)
        if !testing.expectf(t,result.code==0,"%s: %s %s",request,result.message,result.data,loc=loc) {return}
        text:=api.json_compact(string(serial_bytes(a)))
        for needle in needles {testing.expectf(t,strings.contains(text,needle),"%s lacks %s",request,needle,loc=loc)}
        testing.expect_value(t,result_shape_mismatch(Asset_Inspect_Result,text),"",loc=loc)
    }
    id :: proc(a:^Authoring_Test,path:string) -> string {return authoring_test_id_text(authoring_test_id(a,path))}
    expect(t,a,fmt.tprintf(`{{"asset":"%s","clip":"Walk"}}`,authoring_test_id_text(library)),`"path"`,`"Walk"`)
    expect(t,a,fmt.tprintf(`{{"asset":"%s","clip":"Walk","section":"Track","target":"root","property":"Position"}}`,authoring_test_id_text(library)),`"keys"`)
    expect(t,a,fmt.tprintf(`{{"asset":"%s","section":"Body"}}`,id(a,"figure.skeleton")),`"part":"Head"`,`"stored":true`)
    expect(t,a,fmt.tprintf(`{{"asset":"%s"}}`,id(a,"figure.skeleton")),`"bones_total"`)
    expect(t,a,fmt.tprintf(`{{"asset":"%s","table":"Look"}}`,id(a,"c/figure.character")),`"look"`,`"match_clips":[{"clip":"Idle"`,`"modes":["WALKING"]`,`"warp"`,`"Wave Arm_R"`)
    result=authoring_test_execute(a,"asset",fmt.tprintf(`{{"asset":"%s"}}`,id(a,"figure.mesh")))
    testing.expect(t,result.code==api.INVALID_PARAMS && strings.contains(result.data,"Invalid_Kind"))
    result=authoring_test_execute(a,"instance",`{"entity":"0000000000000011"}`)
    if !testing.expectf(t,result.code==0,"%s %s",result.message,result.data) {return}
    text:=api.json_compact(string(serial_bytes(a)))
    testing.expectf(t,strings.contains(text,`"rig":{"clips"`) && strings.contains(text,`"match":{"code":"Not_Running"`) && strings.contains(text,`"modifiers":{`),"instance %s",text)
    testing.expect_value(t,result_shape_mismatch(Instance_Inspect_Result,text),"")
    result=authoring_test_execute(a,"instance",`{"entity":"0000000000000011","diagnostics":true}`)
    testing.expect(t,result.code==0)
    testing.expect_value(t,result_shape_mismatch(Instance_Inspect_Result,api.json_compact(string(serial_bytes(a)))),"")
    result=authoring_test_execute(a,"instance",`{"entity":"0000000000000011","parts":["Match"]}`)
    testing.expect(t,result.code==0 && !strings.contains(api.json_compact(string(serial_bytes(a))),`"rig"`))
    // A preview plays the locomotion of the .character on a copy: it builds the database of the
    // skeleton, and an action of the set plays over it at the tick asked.
    result=authoring_test_execute(a,"preview",`{"entity":"0000000000000011","ticks":2,"trace":true,"actions":[{"name":"Wave","tick":1}]}`)
    if !testing.expectf(t,result.code==0,"%s %s",result.message,result.data) {return}
    text=api.json_compact(string(serial_bytes(a)))
    testing.expectf(t,strings.contains(text,`"match":{"available":true`) && strings.contains(text,`"kind":"Started","action":"Wave"`),"preview %s",text)
    testing.expect_value(t,result_shape_mismatch(Preview_Result,text),"")
    expect(t,a,fmt.tprintf(`{{"asset":"%s"}}`,id(a,"c/figure.character")),`"databases":[{"rows":`,`"error":"None"`)

    // The Pose part: names that do not exist fail the call; a rig that has not posed says so.
    result=authoring_test_execute(a,"instance",`{"entity":"0000000000000011","parts":["Pose"],"names":["@hand_r","baton"]}`)
    testing.expect(t,result.code==0 && strings.contains(api.json_compact(string(serial_bytes(a))),`"pose":{"code":"Not_Posed"`))
    result=authoring_test_execute(a,"instance",`{"entity":"0000000000000011","parts":["Pose"],"names":["@hand_r","batton"]}`)
    testing.expectf(t,result.code==api.INVALID_PARAMS && strings.contains(result.data,"Missing_Name") && strings.contains(result.data,"batton") && strings.contains(result.data,"animation.asset.inspect"),"%s %s",result.message,result.data)
    result=authoring_test_execute(a,"instance",`{"entity":"0000000000000011","parts":["Pose"]}`)
    testing.expect(t,result.code==api.INVALID_PARAMS && strings.contains(result.data,"Missing_Names"))
    // It poses with the entity at x=10 and every bone at rest: the hand is where the skeleton has it,
    // and the world adds where the entity stands.
    bones:=body_test_figure()
    state:=anim.Playing{entity=f.rig,skeleton=base.Asset_Id{840,2},pose_ready=true}
    resize(&state.parents,len(bones)+1);anim.playing_pose_resize(&state,len(bones)+1)
    state.parents[0],anim.playing_pose(&state,.Local)[0]=-1,mm.TRANSFORM_IDENTITY
    for bone,i in bones {state.parents[i+1]=bone.parent+1;anim.playing_pose(&state,.Local)[i+1]={position=bone.translation,rotation=1,scale={1,1,1}}}
    append(&f.world.playback.states,state)
    row:=core.entity_index(f.rig);resize(&f.world.playback.rows,row+1);f.world.playback.rows[row]=1
    core.add(&f.world.transforms,f.rig,core.from_math(mm.Transform{position={10,0,0},rotation=1,scale={1,1,1}}));core.settle(&f.info,&f.world,nil)
    result=authoring_test_execute(a,"instance",`{"entity":"0000000000000011","parts":["Pose"],"names":["@hand_r","baton","root/pelvis"]}`)
    if !testing.expectf(t,result.code==0,"%s %s",result.message,result.data) {return}
    text=api.json_compact(string(serial_bytes(a)))
    for needle in ([]string{`"name":"@hand_r","kind":"Bone"`,`"world":{"position":[10.7,1.45,0]`,`"entity":{"position":[0.7,1.45,0]`,`"name":"baton","kind":"Socket"`,`"entity":{"position":[0,1,0]`}) {testing.expectf(t,strings.contains(text,needle),"pose lacks %s in %s",needle,text)}
    testing.expect_value(t,result_shape_mismatch(Instance_Inspect_Result,text),"")

    // A capture between ticks interpolates both the rig and the bones in its local pose.
    core.add(&f.world.worlds,f.rig,{previous=mm.TRANSFORM_IDENTITY,
        transform={position={10,0,0},rotation=1,scale=1}})
    core.settle(&f.info,&f.world,nil)
    previous,current:=anim.playing_pose(&state,.Previous),anim.playing_pose(&state,.Local)
    copy(previous,current)
    previous[1].position.x=-2
    current[1].position.x=2
    f.world.playback.states[0].changed=f.world.playback.frame
    for alpha in ([3]f32{0,0.25,1}) {
        f.world.frame.alpha=alpha
        vertices:[256]erender.Debug_Vertex
        lines:=erender.debug_lines_make(vertices[:])
        skeleton_capture_draw(&a.session,core.world_ref(&f.world,&f.info),&lines)
        if !testing.expect(t,lines.count>=2) {return}
        center:=(vertices[0].position+vertices[1].position)*0.5
        testing.expect_value(t,center.x,14*alpha-2)
    }
}

@(test)
inspecting_a_rig_the_game_made_names_it_by_its_handle_and_reads_the_last_search_of_its_matching :: proc(t:^testing.T) {
    f:=new(Pose_Bake_Test);defer free(f);if !pose_bake_test_init(f,t,"inspect-handle") {return};defer pose_bake_test_destroy(f)
    library:=setup_test_character(f,t)
    a:=&f.authoring
    setup_defaults:=Setup_Params{want=SETUP_ALL};instance_defaults:=Instance_Inspect_Params{limit=128}
    authoring_test_register(a,t,"setup",Setup_Params,setup,&setup_defaults)
    authoring_test_register(a,t,"instance",Instance_Inspect_Params,instance_inspect,&instance_defaults)
    test_locomotion_modes(&f.info)
    result:=authoring_test_execute(a,"setup",fmt.tprintf(`{{"entity":"0000000000000011","library":"%s","folder":"c"}}`,authoring_test_id_text(library)))
    if !testing.expectf(t,result.code==0,"%s %s",result.message,result.data) {return}
    // Without its id the rig is as one the game made: only its handle names it.
    core.remove(&f.world.ids,f.rig);core.settle(&f.info,&f.world,nil)
    // As an inspect of the game gives it.
    handle:=fmt.tprintf("0x%016x",u64(f.rig))
    missing:=authoring_test_execute(a,"instance",`{"entity":"Nobody"}`)
    testing.expectf(t,missing.code==api.INVALID_PARAMS && strings.contains(missing.message,"names no entity of the scene"),"%s",missing.message)
    a.session.mode=.Play
    world:=core.world_ref(&f.world,&f.info)
    // At 60 Hz the sixth tick is still inside the 0.1 s hold. The seventh searches again.
    for _ in 0..<5 {
        anim.match_goal(&f.world.requests,{rig=f.rig,mode=1,velocity={0,0,-1},desired={0,0,-1},facing={0,0,-1},acceleration=10,braking=10})
        testing.expect(t,anim.animation_evaluate(world,&a.app,1.0/60))
    }
    missing=authoring_test_execute(a,"instance",`{"entity":"Nobody"}`)
    testing.expectf(t,missing.code==api.INVALID_PARAMS && strings.contains(missing.message,"names no entity of the game; scene.inspect with world Game"),"%s",missing.message)
    result=authoring_test_execute(a,"instance",fmt.tprintf(`{{"entity":"%s","parts":["Rig","Match"]}}`,handle))
    if !testing.expectf(t,result.code==0,"%s %s",result.message,result.data) {return}
    text:=api.json_compact(string(serial_bytes(a)))
    for needle in ([]string{`"rig":{"clips"`,`"match":{"available":true`,`"ranges":[{"clip":"Idle"`,`"modes":["WALKING"]`,`"travel":[`,`"search":{"search":1,"mode":"WALKING","entry":false,"candidates":[{"range":`,`"costs":{"foot_position":`,`"reason":"None"`,`"reason":"Stationary"`}) {
        testing.expectf(t,strings.contains(text,needle),"inspect lacks %s in %s",needle,text)
    }
    testing.expect_value(t,result_shape_mismatch(Instance_Inspect_Result,text),"")
    // What moves the body: its velocity and travel; no trajectory unless asked, and a rig that
    // runs everything has no lod.
    for needle in ([]string{`"searches":1,"jumps":1,"velocity":[`,`"lod":{"period":1}`}) {testing.expectf(t,strings.contains(text,needle),"match lacks %s",needle)}
    for needle in ([]string{`"trajectory":{`,`"candidate_trajectory":{`}) {testing.expectf(t,!strings.contains(text,needle),"%s unasked",needle)}
    // A far rig: the lod of its last tick says why it stopped posing.
    playback:=&f.world.playback
    for &state in playback.states {if state.entity==f.rig {state.lod={period=4,wait=true,skip=true};state.skipped=3}}
    result=authoring_test_execute(a,"instance",fmt.tprintf(`{{"entity":"%s","parts":["Rig","Match"],"trajectory":true}}`,handle))
    if !testing.expectf(t,result.code==0,"%s %s",result.message,result.data) {return}
    text=api.json_compact(string(serial_bytes(a)))
    for needle in ([]string{`"lod":{"period":4,"wait":true,"skip":true,"skipped":3}`,`"trajectory":{"velocity":[`,`"candidate_trajectory":{"velocity":[`,`"positions":[[`,`"directions":[[`}) {
        testing.expectf(t,strings.contains(text,needle),"inspect lacks %s",needle)
    }
    testing.expect_value(t,result_shape_mismatch(Instance_Inspect_Result,text),"")
    // The overlay match of capture draws both trajectories over the image.
    testing.expect_value(t,MATCH_CAPTURE_DEFAULT.provider.name,"match")
    storage:[512]erender.Debug_Vertex
    lines:=erender.debug_lines_make(storage[:],depth_test=false)
    match_capture_draw(&a.session,world,&lines)
    query,candidate:=0,0
    for vertex in storage[:lines.count] {
        switch vertex.color {
        case mm.rgba8_pack(MATCH_CAPTURE_QUERY):     query+=1
        case mm.rgba8_pack(MATCH_CAPTURE_CANDIDATE): candidate+=1
        }
    }
    // The past, three points ahead and where it faces at each: seven lines of two vertices.
    testing.expect_value(t,query,14)
    testing.expect_value(t,candidate,14)
    // The request can turn between searches. The last search still describes the old input.
    anim.match_goal(&f.world.requests,{rig=f.rig,mode=1,velocity={0,0,-1},desired={1,0,0}})
    testing.expect(t,anim.animation_evaluate(world,&a.app,1.0/60))
    moving,ok:=preview_match(world,&a.app,f.rig)
    testing.expect(t,ok)
    testing.expect_value(t,moving.result.requested.desired,mm.Vec3{1,0,0})
    testing.expect_value(t,moving.result.searches,1)
    testing.expect(t,moving.result.outcome==.Selected)
    anim.match_goal(&f.world.requests,{rig=f.rig,mode=1,velocity={0,0,-1},desired={1,0,0}})
    testing.expect(t,anim.animation_evaluate(world,&a.app,1.0/60))
    turned,found:=preview_match(world,&a.app,f.rig)
    testing.expect(t,found && turned.result.searches==2 && turned.result.requested.desired==mm.Vec3{1,0,0})
    // The set has no swimming clip. The walk still plays, even though it lost eligibility.
    anim.match_goal(&f.world.requests,{rig=f.rig,mode=3,desired={0,0,-2}})
    testing.expect(t,anim.animation_evaluate(world,&a.app,1.0/60))
    details,available:=preview_match(world,&a.app,f.rig)
    testing.expect(t,available && details.result.outcome==.Missing_Mode &&
        base.text_get(details.result.requested.mode[:])=="SWIMMING" &&
        base.text_get(details.result.clip[:])=="Walk")
    result=authoring_test_execute(a,"instance",fmt.tprintf(`{{"entity":"%s","parts":["Match"]}}`,handle))
    if !testing.expect_value(t,result.code,0) {return}
    text=api.json_compact(string(serial_bytes(a)))
    for needle in ([]string{`"requested":{"mode":"SWIMMING","desired":[0,0,-2]}`,
        `"outcome":"Missing_Mode"`,`"clip":"Walk","mode":"WALKING"`,`"reason":"Mode"`}) {
        testing.expectf(t,strings.contains(text,needle),"inspect lacks %s in %s",needle,text)
    }
    testing.expect_value(t,result_shape_mismatch(Instance_Inspect_Result,text),"")
}
