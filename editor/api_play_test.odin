package editor

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import img "mirai:cook/image"
import "mirai:core"
import "mirai:editor/api"
import "mirai:editor/history"
import input "mirai:engine/input"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:platform"
import gpu "mirai:render"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:ui"

@(private) Probe_Health :: struct {points:f32,target:core.Entity}
@(private) Probe_State :: enum u8 {Waiting,Playing,Won}
@(private) Probe_Score :: struct {points:int,state:Probe_State,seen:core.Seen,shapes:[2]core.Shape}
@(private) Probe_Link :: struct {open:struct {jitter:f64,loss:f32,other:int,stepped:bool}}
@(private) Probe_Ping :: struct {entity:core.Entity,amount:int}
@(private) Probe_Pings :: struct {queue:core.Queue(Probe_Ping)}
@(private) Probe_Ping_Events :: struct {using queue:core.Events(Probe_Ping)}
@(private) Probe_Standing :: struct {standing:bool `mirai:"transient"`}
// on: the driven body runs and jumps over probe_level_top as a character would.
@(private) Probe_Climb :: struct {on:bool,velocity,rise:f32,platform:core.Entity}
// What a plugin that moves bodies says of the size of the hero; 0: nothing.
@(private) Probe_Body :: struct {height:f32}
@(private="file") PROBE_MOVE :: input.Action(0)
@(private="file") PROBE_JUMP :: input.Action(2)

// A game whose tick adds a point to its score, and what its pings push.
@(private)
@(test_world,shared="Probe_Shared",editor="Probe_Editor")
Probe_World :: struct {
    using world:Test_World,
    using scene_tables:Test_Scene,
    health:core.Table(Probe_Health) `mirai:"game"`,
    seats:core.Table(input.Seat),
    seat_runtime:input.Seat_States,
    moves:core.Table(input.Move_Input),
    standings:core.Table(Probe_Standing),
    players:input.Seats,
    graphics:erender.Graphics_Settings,
    local:input.Run_Players,
    bindings:input.Input_Map,
    holds:input.Hold_Requests,
    time:core.Time,
    input:core.Input,
    frame:core.Frame_Time,
    places:core.Places,
    jumps:core.Jumps,
    score:Probe_Score,
    link:Probe_Link,
    pings:Probe_Pings,
    ping_events:Probe_Ping_Events,
    view:core.View,
    queries:core.World_Queries,
    climb:Probe_Climb,
    body:Probe_Body,
    id:core.World_Id,
}
@(private) Probe_Shared :: struct {problems:core.By_World(core.Problems),ui:Probe_UI}
@(private) Probe_UI :: struct {provider:host.UI_Bind_Provider}
@(private) PROBE_UI_DEFAULT :: Probe_UI{provider={namespace="probe",resolve=probe_binding}}

@(private)
probe_binding :: proc(_: ^core.World_Info,path:string) -> (host.UI_Bind,bool) {
    switch path {
    case "health":
        return {read=proc(w:core.World_Read,e:core.Entity,_:int,_:^core.Record_Set) ->
            (host.UI_Bind_Value,bool) {
            health,ok:=core.view(core.world_table_read(w,Probe_Health),e)
            if !ok {return {},false}
            return {number=health.points},true
        }},true
    case "item.apple":
        return {kind=.Flag,record=core.Record(Probe_Ping),name=base.name_hash("apple"),
            read=proc(_:core.World_Read,_:core.Entity,key:int,set:^core.Record_Set) ->
                (host.UI_Bind_Value,bool) {
                return {flag=base.text_get(set.rows[key].name[:])=="apple"},true
            }},true
    case "score":
        return {kind=.Count,read=proc(w:core.World_Read,_:core.Entity,_:int,_:^core.Record_Set) ->
            (host.UI_Bind_Value,bool) {
            return {count=i64(core.world_storage_read_of(w,Probe_Score).points)},true
        }},true
    }
    return {},false
}
@(private) Probe_Editor :: struct {api:Api,session:^Session}

// The ground of a body that climbs over x, the only axis it uses: a floor that
// ends at x 2 and starts again at x 7 with a gap between, and past it a
// platform with its top at y 2.9. The top under from.y or at it; found is false
// over the gap.
@(private="file")
probe_level_top :: proc(w:^Probe_World,x,from:f32) -> (top:f32,entity:core.Entity,found:bool) {
    if x>=12.5 && x<=14.5 && from>=2.9 {return 2.9,w.climb.platform,true}
    if (x<2 || x>=7) && from>=0 {return 0,core.NONE,true}
    return
}

@(private="file")
probe_query_open :: proc(w:core.World_Read) -> (core.World_Query,bool) {
    return {user=w.data,probe=probe_query_probe},true
}

// Down rays only: over probe_level_top.
@(private="file")
probe_query_probe :: proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:core.Entity,mask:u32) -> (found:core.World_Hit,ok:bool) {
    world:=cast(^Probe_World)user
    if !world.climb.on || direction.y>=0 {return}
    top,entity,there:=probe_level_top(world,origin.x,origin.y)
    if !there || origin.y-top>length {return}
    return {point={origin.x,top,origin.z},normal={0,1,0},distance=origin.y-top,entity=entity},true
}

// What a plugin that moves bodies says of those of the test (Body_Provider).
@(private="file")
probe_standing :: proc(w:core.World_Ref,body:core.Entity) -> (standing,known:bool) {
    state:=core.get(&(cast(^Probe_World)w.data).standings,body) or_return
    return state.standing,true
}

@(private="file")
probe_measure :: proc(w:core.World_Ref,body:core.Entity) -> (measure:Body_Measure,known:bool) {
    height:=(cast(^Probe_World)w.data).body.height
    return {height=height},height>0
}

// A character of a test: it runs at 5 m/s, a jump held rises at 6 m/s for up to
// 0.6 s and it falls at 30 m/s2, so a jump let go early goes short.
@(private="file")
probe_climb_tick :: proc(w:^Probe_World,hero,seat:core.Entity) {
    dt:=f32(1.0/60)
    climb:=&w.climb
    place:=core.edit(&w.transforms,hero)
    standing:=&core.edit(&w.standings,hero).standing
    jump:=input.seat_action(core.ref(&w.seat_runtime),seat,PROBE_JUMP)
    if jump.pressed && standing^ {climb.velocity,climb.rise=6,0.6}
    if jump.down && climb.rise>0 {
        climb.velocity=6
        climb.rise-=dt
    } else {
        climb.rise=0
        climb.velocity-=30*dt
    }
    place.position.x+=input.seat_action(core.ref(&w.seat_runtime),seat,PROBE_MOVE).vector.x*5*dt
    from:=place.position.y
    place.position.y+=climb.velocity*dt
    top,_,there:=probe_level_top(w,place.position.x,from)
    standing^=there && place.position.y<=top && climb.velocity<=0
    if standing^ {place.position.y,climb.velocity=top,0}
}

// The seats take their holds and the devices of the tick, as engine/input runs them.
@(private="file")
probe_tick :: proc(data,shared,editor,app:rawptr) {
    w:=cast(^Probe_World)data
    // Its storages are written: their revisions move, as when a function of the loop receives them.
    core.revisions_moved(core.world_revisions(core.world_ref(data,(cast(^host.App)app).info)))
    input.input_holds(core.read(&w.seats),&w.seat_runtime,&w.holds,w.time,nil)
    for row in 0..<core.count(&w.seats) {
        input.seat_feed(input.seat_runtime_edit(&w.seat_runtime,core.entity_at(&w.seats,row)),&w.input,&w.bindings,false,w.time.dt)
    }
    w.score.points+=1
    for ping in core.take(&w.pings.queue) {w.score.points+=ping.amount}
    if w.score.points>=10 {w.score.state=.Won}
    // A driven body walks by the move action until a wall at x 6, and the jump
    // action drops it 5 meters.
    seat,hero:=core.NONE,core.NONE
    for value,row in w.seats.values {
        if value.body!=core.NONE {seat,hero=w.seats.entities[row],value.body}
    }
    if hero==core.NONE {return}
    if w.climb.on {
        probe_climb_tick(w,hero,seat)
        return
    }
    move:=input.seat_action(core.ref(&w.seat_runtime),seat,PROBE_MOVE)
    core.edit(&w.moves,hero).move={move.vector.x,0,-move.vector.y}
    place:=core.edit(&w.transforms,hero)
    place.position.x=clamp(place.position.x+move.vector.x,-100,6)
    if input.seat_action(core.ref(&w.seat_runtime),seat,PROBE_JUMP).pressed {place.position.y-=5}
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
    using edited:Test_Session,
    build:Build_State,
    editor:Probe_Editor,
    out:serial.Writer,
}

@(private="file",deferred_out=probe_close)
probe_open :: proc(t:^testing.T,with_history:=false) -> ^Probe {
    f:=new(Probe)
    ok:bool
    f.info,ok=test_info(t,Probe_World)
    if !ok {free(f);return nil}
    error:platform.Error
    f.p,error=platform.create({headless=true,fixed_dt=0.1,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,error,platform.Error.None) || f.p==nil {
        test_info_destroy(&f.info)
        free(f)
        return nil
    }
    f.names={{type=input.Action,value=i64(PROBE_MOVE),name="move"},{type=input.Action,value=i64(PROBE_JUMP),name="jump"}}
    f.info.names=f.names[:]
    test_info_index(&f.info)
    f.info.loops[.Game][.Fixed]=probe_tick
    f.app={info=&f.info,shared=&f.shared,platform=f.p,allocator=context.allocator,tick_dt=1.0/60,max_ticks=8}
    f.data=host.app_world_create(&f.app)
    world:=cast(^Probe_World)f.data
    f.info.world_query_open=probe_query_open
    world.queries.ready=true
    f.hero,f.foe=core.create(&world.entities),core.create(&world.entities)
    core.add(&world.ids,f.hero,core.Id{1});core.add(&world.ids,f.foe,core.Id{2})
    core.add(&world.names,f.hero,core.name_make("Hero"));core.add(&world.names,f.foe,core.name_make("Foe"))
    core.add(&world.transforms,f.hero,core.Transform{{1,0,0},1,{1,1,1}})
    core.add(&world.transforms,f.foe,core.Transform{{5,0,0},1,{1,1,1}})
    core.add(&world.health,f.hero,Probe_Health{points=3})
    f.seat=core.create(&world.entities)
    core.add(&world.seats,f.seat,input.Seat{})
    world.players.local_count=1
    input.input_map_action(&world.bindings,PROBE_MOVE,.Axis2)
    input.input_map_action(&world.bindings,PROBE_JUMP,.Button)
    input.input_map_bind(&world.bindings,PROBE_JUMP,input.binding_key(.Space))
    input.input_map_compile(&world.bindings)
    core.settle(&f.info,f.data,nil)
    f.viewport={orbit=ORBIT_DEFAULT}
    f.gui={layout={left_open=true,right_open=true,library_tab=.Content,bottom_open=true}}
    test_session_open(&f.edited,core.world_ref(f.data,&f.info))
    f.s.app,f.s.editor_world,f.s.build=&f.app,&f.editor,&f.build
    serial.writer_init(&f.out)
    api_opened,api_problem:=api_open(&f.s,0,true)
    if !testing.expectf(t,api_opened==.None,"%v: %s",api_opened,api_problem) {probe_close(f);return nil}
    api_state(&f.s).poll_temp=context.temp_allocator
    if !testing.expect(t,play_start(&f.s)) {probe_close(f);return nil}
    if with_history {test_history_on(&f.edited)}
    return f
}

@(private="file")
probe_close :: proc(f:^Probe) {
    if f==nil {return}
    serial.writer_destroy(&f.out)
    runs_stop(&f.s)
    api_close(&f.s)
    test_session_close(&f.edited)
    delete(f.s.edit_selection.entities)
    host.app_world_scratch_free(&f.app)
    host.app_world_free(&f.app,f.data)
    delete(f.app.worlds)
    core.world_destroy(&f.info,.Shared,&f.shared)
    platform.destroy(f.p)
    test_info_destroy(&f.info)
    free(f)
}

@(private="file")
probe_call :: proc(f:^Probe,name,params:string) -> (error:api.Error,text:string) {
    st:=api_state(&f.s)
    base.arena_reset(&st.server.scratch);serial.writer_reset(&f.out)
    error,_=api.method_execute(&st.server,api.method_find(&st.server,name),params,&f.out)
    return error,string(serial.writer_bytes(&f.out))
}

@(private="file")
probe_refused :: proc(t:^testing.T,f:^Probe,method:string,cases:[]struct{params,says:string},loc:=#caller_location) {
    for c in cases {
        err,_:=probe_call(f,method,c.params)
        testing.expectf(t,err.code==api.INVALID_PARAMS && strings.contains(err.message,c.says),"%s: %v",c.params,err,loc=loc)
    }
}

@(test)
the_game_that_plays_is_changed_and_read_by_its_storages_and_conditions :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    running:=cast(^Probe_World)run_find(&f.s,0).world
    hero:=fmt.tprintf("%016x",u64(f.hero))
    // Storages of the game, by name.
    error,text:=probe_call(f,"scene.inspect",`{"world":"Game","storage":"Probe_*","limit":1}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(text,`"storages": {"Probe_Score": {"points": 0, "state": "Waiting", "seen": {"version": 0, "gone": 0}, "shapes": [0, 0]}`),text)
    testing.expect(t,strings.contains(text,`"entities": []`) && strings.contains(text,`"matched": 0`) && strings.contains(text,`"left_out"`),"a storage named answers no entities")
    error,text=probe_call(f,"scene.inspect",`{"world":"Game","storage":"Probe_*","name":"Hero"}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(text,`"name": "Hero"`) && strings.contains(text,`"storages"`),"entities named too keep them")
    error,_=probe_call(f,"scene.inspect",`{"world":"Game","storage":"Score"}`)
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
    // A component and a teleport of the game, by the handle of its entity, without the document.
    error,text=probe_call(f,"scene.write",strings.concatenate({`{"world":"Game","entities":[{"id":"`,hero,`","position":[4,5,6],"components":{"Probe_Health":{"target":"`,fmt.tprintf("%016x",u64(f.foe)),`"}}}]}`},context.temp_allocator))
    testing.expectf(t,error.code==0,"%v",error)
    health,_:=core.get(&running.health,f.hero)
    testing.expect_value(t,health,Probe_Health{points=3,target=f.foe})
    testing.expect_value(t,entity_world(run_ref(&f.s,run_find(&f.s,0)),f.hero).position,[3]f32{4,5,6})
    testing.expect_value(t,len(running.jumps.queue.items),1)
    testing.expect_value(t,entity_local(edited_world(&f.s),f.hero).position,[3]f32{1,0,0})
    // A failure changes nothing: the teleport it had asked for is taken back.
    error,_=probe_call(f,"scene.write",strings.concatenate({`{"world":"Game","entities":[{"id":"`,hero,`","position":[9,9,9],"components":{"Probe_Health":{"points":"many"}}}]}`},context.temp_allocator))
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
    testing.expect_value(t,entity_world(run_ref(&f.s,run_find(&f.s,0)),f.hero).position,[3]f32{4,5,6})
    health,_=core.get(&running.health,f.hero)
    testing.expect_value(t,health,Probe_Health{points=3,target=f.foe})
    // An entity it makes, a copy, and what it takes away, as the game does between two ticks.
    alive:=running.entities.alive
    error,text=probe_call(f,"scene.write",`{"world":"Game","entities":[{"name":"Spark","position":[0,3,0],"components":{"Probe_Health":{"points":9}}},{"copy":"Hero","name":"Twin"},{"name":"Foe","delete":true}]}`)
    testing.expectf(t,error.code==0 && strings.contains(text,`"made": 2`) && strings.contains(text,`"removed": 1`) && running.entities.alive==alive+1,"%v %s",error,text)
    testing.expect_value(t,core.world_entities(edited_world(&f.s)).alive,alive)
    refused:=[?]struct{params,says:string}{
        {`{"world":"Game","entities":[{"id":"00000000000000ff","position":[0,0,0]}]}`,"00000000000000ff"},
        {`{"world":"Game","replace":true,"entities":[]}`,"replace and kind are of the document"},
        {`{"world":"Game","kind":"Prefab","entities":[{"name":"Hero"}]}`,"replace and kind are of the document"},
    }
    for c in refused {
        wrong,_:=probe_call(f,"scene.write",c.params)
        testing.expectf(t,wrong.code==api.INVALID_PARAMS && strings.contains(wrong.message,c.says) && running.entities.alive==alive+1,"%s: %v",c.params,wrong)
    }
    // Requests pushed to a queue, read by the next tick.
    error,text=probe_call(f,"play.push",strings.concatenate({`{"storage":"Probe_Pings","items":[{"entity":"`,hero,`","amount":4},{"amount":2}]}`},context.temp_allocator))
    testing.expect_value(t,error.code,0)
    testing.expect_value(t,len(running.pings.queue.items),2)
    error,_=probe_call(f,"play.push",`{"storage":"Probe_Score","items":[{}]}`)
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
    probe_tick(running,nil,nil,&f.app)
    testing.expect_value(t,running.score.points,7)
    // Conditions, as assertions.
    error,text=probe_call(f,"play.check",`{"conditions":[{"storage":"Probe_Score","field":"points","compare":"At_Least","number":7},{"entity":"Hero","field":"Probe_Health.points","compare":"Below","number":3},{"entity":"Hero","field":"world_position.1","compare":"Equal","number":5},{"storage":"Probe_Score","field":"state","compare":"Equal","text":"Waiting"},{"entity":"Nobody","compare":"Gone"}]}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.has_prefix(api.json_compact(text),`{"passed":false`),text)
    testing.expect(t,strings.contains(api.json_compact(text),`"results":[{"passed":true,"value":7},{"passed":false,"value":3},{"passed":true,"value":5},{"passed":true,"value":"Waiting"},{"passed":true,"value":null}]`),text)
    error,_=probe_call(f,"play.check",`{"conditions":[{"storage":"Probe_Score","field":"lives","compare":"Equal","number":1}]}`)
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
    testing.expect(t,strings.contains(error.message,"points") && strings.contains(error.message,"state"),error.message)
    error,_=probe_call(f,"play.check",`{"conditions":[{"storage":"Probe_Score","field":"state","compare":"Below","text":"Won"}]}`)
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
}

@(test)
play_conditions_share_semantic_and_raw_queries :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    api_state(&f.s).step_frame=probe_frame
    assets:host.Assets
    rows:[2]core.Record_Row
    base.text_set(rows[1].name[:],"apple")
    f.info.records={{ref=core.Record(Probe_Ping)}}
    f.app.assets=&assets
    f.app.records={scanned=true,files=make([dynamic]host.Record_File,context.temp_allocator),
                   sets={{loaded=true,set={rows=rows[:]}}}}
    defer {f.app.assets=nil;f.app.records={};f.info.records=nil}
    for row in ([]struct {method,params,want:string}{
        {"play.check",`{"conditions":[
            {"entity":"Hero","field":"@probe.health","compare":"Equal","number":3},
            {"entity":"Foe","field":"@probe.health","compare":"Gone"},
            {"entity":"Hero","field":"@probe.item.apple","compare":"Equal","value":true},
            {"entity":"Hero","field":"Probe_Health.points","compare":"Equal","number":3}
        ]}`,"passed"},
        {"play.step",`{"for":5,"until":[
            {"entity":"Hero","field":"@probe.score","compare":"Equal","number":2},
            {"storage":"Probe_Score","field":"points","compare":"Equal","number":2}
        ]}`,"met"},
    }) {
        err,text:=probe_call(f,row.method,row.params)
        testing.expectf(t,err.code==0 && api.json_member(text,row.want)=="true","%v %s",err,text)
    }
    err,_:=probe_call(f,"play.check",
        `{"conditions":[{"entity":"Foe","field":"@probe.bad","compare":"Gone"}]}`)
    testing.expect(t,err.code==api.INVALID_PARAMS && strings.contains(err.message,"@probe.bad"))
}

@(test)
play_conditions_match_multiple_entities_and_wait_with_the_same_comparisons :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    api_state(&f.s).step_frame=probe_frame
    r:=run_find(&f.s,0)
    w:=run_ref(&f.s,r)
    running:=cast(^Probe_World)w.data
    core.edit(&running.names,f.foe)^=core.name_make("Hero")
    core.add(&running.standings,f.hero,Probe_Standing{standing=true})
    core.settle(&f.info,w.data,nil)
    cases:=[?]struct {condition:string,passed:bool}{
        {`{"entity":"Hero","count":true,"compare":"Equal","value":2}`,true},
        {`{"entity":"Hero","count":true,"compare":"At_Least","number":2}`,true},
        {`{"entity":"Hero","count":true,"compare":"At_Most","number":1}`,false},
        {`{"entity":"Hero","component":"Probe_Health","count":true,"compare":"Equal","value":1}`,true},
        {`{"component":"Probe_Health","count":true,"compare":"Equal","value":1}`,true},
        {`{"entity":"Hero","field":"Transform"}`,false},
        {`{"entity":"Hero","match":"any","field":"Probe_Health"}`,true},
        {`{"entity":"Hero","match":"All","field":"Probe_Health"}`,false},
        {`{"entity":"Hero","match":"Any","field":"Probe_Standing.standing","compare":"Equal","value":true}`,true},
        {`{"entity":"Hero","match":"Any","field":"Probe_Health","compare":"Gone"}`,true},
        {`{"entity":"Unknown","match":"All","field":"Probe_Health","compare":"Gone"}`,false},
        {`{"entity":"Hero","match":"Any","field":"Transform.position","compare":"Approx","value":[1.01,0,0],"tolerance":0.02}`,true},
        {`{"entity":"Hero","match":"All","field":"Name.text","compare":"Contains","value":"er"}`,true},
    }
    for c in cases {
        params:=fmt.tprintf(`{{"conditions":[%s]}}`,c.condition)
        error,text:=probe_call(f,"play.check",params)
        testing.expectf(t,error.code==0 && api.json_member(text,"passed")==fmt.tprintf("%v",c.passed),
            "%s -> %v %s",c.condition,error,text)
        api_result_shape_expect(t,text,Api_Play_Check_Result)
    }

    error,text:=probe_call(f,"play.step",`{"for":3,"until":[
        {"entity":"Hero","match":"All","field":"Transform.position.x","compare":"Above","value":20}
    ]}`)
    testing.expectf(t,error.code==0 && api.json_member(text,"met")=="false" && running.time.tick==3,
        "%v %s",error,text)
    for part in ([]string{"until[0]","matched 2 entities","Transform.position.x","expected","> 20","got"," = 1"," = 5"}) {
        testing.expect(t,strings.contains(text,part),text)
    }
    api_result_shape_expect(t,text,Api_Play_Step_Result)
}

@(test)
play_conditions_read_queue_events_and_runtime_problems_without_consuming_them :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    r:=run_find(&f.s,0)
    w:=run_ref(&f.s,r)
    running:=cast(^Probe_World)w.data
    core.push(&running.pings.queue,Probe_Ping{amount=7})
    core.push(&running.ping_events.queue,Probe_Ping{amount=8})
    problems:=host.app_world_storage(f.s.app,w.data,core.Problems)
    conditions:=`{"conditions":[
        {"storage":"Probe_Pings","field":"queue.items","length":true,"compare":"Equal","value":1},
        {"storage":"Probe_Ping_Events","field":"queue.log.items.0.amount","compare":"Equal","value":8},
        {"storage":"Probe_Ping_Events","field":"queue.log.items.1","compare":"Gone"},
        {"problem":"probe.broken","compare":"Gone"},
        {"no_problems":true}
    ]}`
    revisions:=slice.clone(core.world_revisions(w),context.temp_allocator)
    error,text:=probe_call(f,"play.check",conditions)
    testing.expectf(t,error.code==0 && api.json_member(text,"passed")=="true","%v %s",error,text)
    testing.expect(t,slice.equal(core.world_revisions(w),revisions),"condition reads leave revisions alone")
    core.report(problems,core.NONE,"probe.broken","Place the test fixture")
    error,text=probe_call(f,"play.check",conditions)
    testing.expectf(t,error.code==0 && api.json_member(text,"passed")=="false","%v %s",error,text)
    testing.expect(t,strings.contains(text,"probe.broken") && strings.contains(text,"Place the test fixture"),text)
    error,text=probe_call(f,"play.check",`{"conditions":[{"problem":"probe.broken"}]}`)
    testing.expectf(t,error.code==0 && api.json_member(text,"passed")=="true","%v %s",error,text)
    core.problems_clear(problems)
    error,_=probe_call(f,"play.check",`{"conditions":[{"problem":"probe.broken","compare":"Gone"}]}`)
    testing.expect(t,error.code==api.INVALID_PARAMS && strings.contains(error.message,"no longer retained"))
    error,text=probe_call(f,"play.check",`{"conditions":[{"no_problems":true}]}`)
    testing.expectf(t,error.code==0 && api.json_member(text,"passed")=="false","%v %s",error,text)
}

// The structs of its params and of its result are the only description of a
// method: each method of the editor gives a JSON Schema of both from them, a
// method takes a struct or nothing, and none answers JSON it does not declare.
@(test)
every_method_of_the_editor_is_described_by_its_types :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    server:=&api_state(&f.s).server
    testing.expect(t,server.method_count>100,"the methods of the editor are registered")
    buffer:=make([]u8,256*1024,context.temp_allocator)
    for &method in server.methods[:server.method_count] {
        if method.params!=serial.TYPE_NONE {
            testing.expectf(t,server.schema.types[method.params].kind==.Struct,"%s: its params are a struct",method.name)
        }
        if method.result!=serial.TYPE_NONE {
            testing.expectf(t,server.schema.types[method.result].kind!=.Json,"%s answers JSON whose shape it does not declare: give its result a struct",method.name)
        } else {
            testing.expectf(t,!method.writes_result,"%s writes a result without a type",method.name)
        }
        for result in ([2]bool{false,true}) {
            w:serial.Writer
            serial.writer_init_fixed(&w,buffer)
            api.method_schema_write(&w,server,&method,result)
            text:=string(serial.writer_bytes(&w))
            testing.expectf(t,w.overflow==0 && api.json_valid(context.temp_allocator,text) && api.json_member(text,"type")!="","%s: %s",method.name,text[:min(len(text),200)])
        }
    }
    // A method that has no params type takes none, and one whose handler writes what it does not declare fails.
    error,_:=probe_call(f,"play.status",`{"anything":1}`)
    testing.expect(t,error.code==api.INVALID_PARAMS && strings.contains(error.message,"play.status takes no params"),error.message)
    // What the state of the editor does not allow now has one code, with the method that changes it.
    error,_=probe_call(f,"play.stop",`{}`)
    testing.expect_value(t,error.code,0)
    for c in ([][2]string{{"play.player",`{}`},{"scene.inspect",`{"world":"Game"}`},{"scene.write",`{"world":"Game","entities":[{"name":"Hero"}]}`}}) {
        method:=c[0]
        error,_=probe_call(f,method,c[1])
        testing.expectf(t,error.code==api.NOT_NOW && error.message==API_NO_GAME && error.data==`{"fix":"play.start"}`,"%s: %v",method,error)
    }
}

@(test)
a_write_of_the_game_takes_an_entity_by_its_name_and_a_parameter_it_does_not_know_is_refused_by_name :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    placed :: proc(f:^Probe) -> [3]f32 {return entity_world(run_ref(&f.s,run_find(&f.s,0)),f.hero).position}
    error,_:=probe_call(f,"scene.write",`{"world":"Game","root":"Hero","entities":[{"position":[7,8,9]}]}`)
    testing.expect_value(t,error.code,0)
    testing.expect_value(t,placed(f),[3]f32{7,8,9})
    refused:=[?]struct{method,params,says:string}{
        {"scene.write",`{"world":"Game","root":"Nobody","entities":[{"position":[0,0,0]}]}`,"Nobody"},
        {"scene.write",`{"world":"Game","root":"Hero","entities":[{"position":[0,0,0]}],"speed":3}`,"speed"},
        {"play.check",`{"conditions":[{"storage":"Probe_Score"}],"speed":3}`,"speed"},
    }
    for c in refused {
        wrong,_:=probe_call(f,c.method,c.params)
        testing.expectf(t,wrong.code==api.INVALID_PARAMS && strings.contains(wrong.message,c.says),"%s: %v",c.params,wrong)
    }
    testing.expect_value(t,placed(f),[3]f32{7,8,9})
}

@(test)
one_value_of_an_entity_of_the_game_is_read_as_an_inspect_and_a_check_name_it :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    hero:=fmt.tprintf("%016x",u64(f.hero))
    start:=(cast(^Probe_World)run_find(&f.s,0).world).time.tick
    testing.expect(t,probe_steps(f,2),"two ticks")
    error,text:=probe_call(f,"scene.inspect",`{"world":"Game","entity":"Hero","components":["Probe_Health"]}`)
    testing.expect_value(t,error.code,0)
    api_result_shape_expect(t,text,Api_Inspect_Result)
    parsed,_:=json.parse_string(text,allocator=context.temp_allocator)
    result,_:=parsed.(json.Object)
    testing.expect_value(t,u64(result["tick"].(json.Float)),start+2)
    entity,_:=result["entities"].(json.Array)[0].(json.Object)
    testing.expect_value(t,entity["entity"].(json.String),fmt.tprintf("0x%s",hero))
    testing.expect_value(t,entity["components"].(json.Object)["Probe_Health"].(json.Object)["points"].(json.Float),3)
    read:=[?]struct{condition,value:string}{
        {strings.concatenate({`{"entity":"`,hero,`","field":"Probe_Health.points"}`},context.temp_allocator),`"value":3`},
        {`{"entity":"Hero","field":"world_position[0]"}`,`"value":1`},
        {`{"entity":"Foe","field":"position.0"}`,`"value":5`},
        {`{"entity":"Hero","field":"name"}`,`"value":"Hero"`},
        {`{"entity":"Hero","field":"Transform.position.0"}`,`"value":1`},
        {`{"entity":"Hero","field":"Transform.position[0]"}`,`"value":1`},
        {`{"entity":"Foe","field":"Probe_Health.points"}`,`"value":null`},
    }
    for c in read {
        error,text=probe_call(f,"play.check",strings.concatenate({`{"conditions":[`,c.condition,`]}`},context.temp_allocator))
        testing.expectf(t,error.code==0 && strings.contains(api.json_compact(text),c.value),"%s: %v %s",c.condition,error,text)
    }
    error,text=probe_call(f,"play.check",`{"conditions":[{"entity":"Hero","field":"Transform.position.0","compare":"Equal","number":1},{"entity":"Hero","field":"Transform.position[0]","compare":"Equal","number":1},{"entity":"Foe","field":"Probe_Health.points","compare":"Gone"}]}`)
    testing.expectf(t,error.code==0 && strings.contains(api.json_compact(text),`"passed":true`),"%v %s",error,text)
    refused:=[?]struct{condition,says:string}{
        {`{"entity":"Hero","field":"components.Probe_Health.points"}`,"named by itself"},
        {`{"entity":"Hero","field":"Probe_Health.lives"}`,"points"},
        {`{"entity":"Hero","field":"nothing"}`,"world_position"},
    }
    for c in refused {
        wrong,_:=probe_call(f,"play.check",strings.concatenate({`{"conditions":[`,c.condition,`]}`},context.temp_allocator))
        testing.expectf(t,wrong.code==api.INVALID_PARAMS && strings.contains(wrong.message,c.says),"%s: %v",c.condition,wrong)
    }
}

@(test)
a_step_gives_the_run_the_pointer_the_gamepads_and_the_text_of_its_ui :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    r:=run_find(&f.s,0)
    unplaced:=run_ui_input(r,{})
    testing.expect(t,unplaced.center_aim && unplaced.pointer_absent)
    step:=Api_Step_Input{ticks=1,keys={.Enter},buttons={.Left},mouse_position={120,80},placed=true,text="go"}
    step.gamepads[1]={connected=true,down={.South}}
    step.gamepads[1].axes[.Left_X]=0.5
    play_pause(&f.s,true)
    api_step_tick(&f.s,0,0,&step,0)
    testing.expect(t,r.pointer_set && r.pointer==[2]f32{120,80})
    testing.expect(t,!run_ui_input(r,{}).center_aim)
    testing.expect(t,.Left in r.ui.pressed && r.ui.clicks==1 && r.ui.pointer==[2]f32{120,80})
    testing.expect_value(t,string(r.ui.text[:r.ui.text_count]),"go")
    platform.frame_begin(f.p)
    play_input_update(&f.s)
    game_frame(&f.s)
    running:=cast(^Probe_World)r.world
    testing.expect_value(t,running.input.mouse_position,[2]f32{120,80})
    testing.expect(t,running.input.gamepads[1].connected && .South in running.input.gamepads[1].pressed)
    testing.expect_value(t,running.input.gamepads[1].axes[.Left_X],f32(0.5))
    testing.expect(t,running.input.device.gamepad && running.input.device.slot==1 || .Enter in running.input.keys_pressed)
    testing.expect(t,r.ui.pressed=={} && r.ui.text_count==0 && .Left in r.ui.down,"the edges of the UI last one tick")
    // The next step holds what it held: no edges.
    step.placed,step.text=false,""
    api_step_tick(&f.s,0,0,&step,1)
    testing.expect(t,r.ui.pressed=={} && r.pointer==[2]f32{120,80})
    testing.expect(t,.South not_in r.input.gamepads[1].pressed && .South in r.input.gamepads[1].down)
    // Run until a condition: met before running runs nothing.
    error,_:=probe_call(f,"play.step",`{"until":[{"storage":"Probe_Score","field":"points","compare":"At_Least","number":0}]}`)
    testing.expect_value(t,error.code,0)
    error,_=probe_call(f,"play.step",`{"until":[{"storage":"Probe_Score","field":"nothing"}]}`)
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
    error,_=probe_call(f,"play.step",`{"gamepads":[{"slot":1},{"slot":1}]}`)
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
    error,_=probe_call(f,"play.step",`{"text":"tab\t"}`)
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
}

// Actions held by name reach the seat from the next tick play.step runs, for
// their ticks or until released; what does not fit the action or the seat is
// refused with what to give instead, and changes nothing.
@(test)
play_input_holds_actions_of_a_seat_by_name_for_the_ticks_that_run :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    running:=cast(^Probe_World)run_find(&f.s,0).world
    // One tick as play.step runs it, without the frame of a window.
    step :: proc(f:^Probe) {
        held:=Api_Step_Input{ticks=1}
        api_step_tick(&f.s,0,0,&held,0)
        platform.frame_begin(f.p)
        play_input_update(&f.s)
        game_frame(&f.s)
    }
    play_pause(&f.s,true)
    probe_refused(t,f,"play.input",{
        {`{"actions":[{"name":"jmp"}]}`,"move, jump"},
        {`{"actions":[{"name":"jump","value":1}]}`,"Button"},
        {`{"actions":[{"name":"move","value":1}]}`,"Axis2"},
        {`{"actions":[{"name":"move","vector":[0,0]}]}`,"not both 0"},
        {`{"actions":[{"name":"jump"}],"slot":2}`,"slot 2"},
        {`{}`,"release_all"},
    })
    testing.expect_value(t,len(running.holds.queue.items),0)
    error,text:=probe_call(f,"play.input",`{"actions":[{"name":"jump","for":1},{"name":"move","vector":[0,1]}]}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(text,fmt.tprintf(`"0x%016x"`,u64(f.seat))) && strings.contains(text,`"queued": 2`),text)
    testing.expect(t,!input.seat_action(core.ref(&running.seat_runtime),f.seat,PROBE_JUMP).down,"nothing acts before the next tick")
    step(f)
    testing.expect(t,input.seat_action(core.ref(&running.seat_runtime),f.seat,PROBE_JUMP).pressed)
    testing.expect_value(t,input.seat_action(core.ref(&running.seat_runtime),f.seat,PROBE_MOVE).vector,[2]f32{0,1})
    step(f)
    testing.expect(t,input.seat_action(core.ref(&running.seat_runtime),f.seat,PROBE_JUMP).released && input.seat_action(core.ref(&running.seat_runtime),f.seat,PROBE_MOVE).down,"jump for one tick, move until released")
    error,_=probe_call(f,"play.input",`{"release_all":true}`)
    testing.expect_value(t,error.code,0)
    step(f)
    testing.expect(t,input.seat_action(core.ref(&running.seat_runtime),f.seat,PROBE_MOVE).released)
    // A fresh run with an unbuilt Input_Map compiles it at tick 0 instead of
    // rejecting declared actions, and at tick 0 before seats exist asks to step first.
    play_stop(&f.s,true)
    (cast(^Probe_World)f.data).bindings={}
    testing.expect(t,play_start(&f.s))
    running=cast(^Probe_World)run_find(&f.s,0).world
    testing.expect(t,running.bindings.built,"run_create builds an unbuilt Input_Map before tick 1")
    error,_=probe_call(f,"play.input",`{"actions":[{"name":"jump","for":1}]}`)
    testing.expect_value(t,error.code,0)
    running.players.local_count=0
    error,_=probe_call(f,"play.input",`{"actions":[{"name":"jump","for":1}]}`)
    testing.expectf(t,error.code==api.INVALID_PARAMS && strings.contains(error.message,"play.step one tick first"),"%v",error)
}

// Keys named by consecutive calls are one hold, as a person keeps a key down:
// the first call presses it, the ones after go on with no release between
// them, and the call that omits it lets go.
@(test)
a_key_named_by_consecutive_calls_stays_held_and_a_call_that_omits_it_lets_go :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    api_state(&f.s).step_frame=probe_frame
    running:=cast(^Probe_World)run_find(&f.s,0).world
    call :: proc(t:^testing.T,f:^Probe,params:string) {
        error,_:=probe_call(f,"play.step",params)
        testing.expect_value(t,error.code,0)
    }
    call(t,f,`{"keys":["Space"]}`)
    jump:=input.seat_action(core.ref(&running.seat_runtime),f.seat,PROBE_JUMP)
    testing.expect(t,jump.pressed && jump.down,"the first call presses it")
    call(t,f,`{"keys":["Space"],"for":3}`)
    jump=input.seat_action(core.ref(&running.seat_runtime),f.seat,PROBE_JUMP)
    testing.expect(t,jump.down && !jump.pressed && !jump.released && running.input.keys_released=={},"the next call goes on holding it")
    call(t,f,`{"keys":["Space"]}`)
    jump=input.seat_action(core.ref(&running.seat_runtime),f.seat,PROBE_JUMP)
    testing.expect(t,jump.down && !jump.pressed && !jump.released,"also over a third call")
    call(t,f,`{"for":1}`)
    jump=input.seat_action(core.ref(&running.seat_runtime),f.seat,PROBE_JUMP)
    testing.expect(t,jump.released && !jump.down && .Space in running.input.keys_released,"a call that omits it lets go")
}

// A frame that also counts the moves asked of the seat for its tick, into the int of the context.
@(private="file")
probe_frame_moves :: proc(s:^Session) -> bool {
    requests:=core.world_storage_of(run_ref(s,run_find(s,0)),input.Hold_Requests)
    for r in requests.queue.items {
        if r.action==PROBE_MOVE {(cast(^int)context.user_ptr)^+=1}
    }
    return probe_frame(s)
}

// A drive steers the focused player by the move action of the game to its
// target, and says where it ended and why: within its distance, at its ticks
// or at its until; blocked it jumps and at last gives up, not spending
// the ticks left. Going straight it asks its move once, not every tick.
@(test)
a_drive_steers_the_focused_player_to_its_target_and_says_where_and_why_it_stopped :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    probe_drive(f)
    running:=cast(^Probe_World)run_find(&f.s,0).world
    place:=core.edit(&running.transforms,f.hero)
    moves:=0
    context.user_ptr=&moves
    api_state(&f.s).step_frame=probe_frame_moves
    error,text:=probe_call(f,"play.step",`{"drive":{"entity":"Foe","within":0.5,"move":"move"},"for":300}`)
    api_state(&f.s).step_frame=probe_frame
    testing.expectf(t,error.code==0,"%v",error)
    api_result_shape_expect(t,text,Api_Play_Step_Result)
    testing.expect(t,strings.contains(text,`"drive": {"stopped": "Arrived"`) && strings.contains(text,`"ran": 4`),text)
    testing.expect_value(t,place.position.x,5)
    testing.expect_value(t,moves,1)
    // The limit of the step, and the conditions of the step stop it too.
    place.position={1,0,0}
    error,text=probe_call(f,"play.step",`{"drive":{"position":[5,0,0],"move":"move"},"for":2}`)
    testing.expect(t,error.code==0 && strings.contains(text,`"stopped": "Ticks"`) && strings.contains(text,`"ran": 2`),text)
    place.position={1,0,0}
    points:=running.score.points+2
    error,text=probe_call(f,"play.step",fmt.tprintf(`{{"drive":{{"position":[5,0,0],"move":"move"}},"for":100,"until":[{{"storage":"Probe_Score","field":"points","compare":"At_Least","number":%d}}]}}`,points))
    testing.expect(t,error.code==0 && strings.contains(text,`"stopped": "Until"`) && strings.contains(text,`"met": true`),text)
    // Behind the wall at x 6: it jumps, sidesteps and stops getting closer, its ticks left over.
    place.position={1,0,0}
    error,text=probe_call(f,"play.step",`{"drive":{"position":[9,0,0],"move":"move"}}`)
    testing.expect(t,error.code==0 && strings.contains(text,`"stopped": "Stuck"`) && !strings.contains(text,`"ran": 1800`),text)
    testing.expect(t,place.position.x==6 && place.position.y<0,"it reached the wall and jumped")
    probe_refused(t,f,"play.step",{
        {`{"drive":{}}`,"name where it goes"},
        {`{"drive":{"entity":"Foe","position":[1,0,0]}}`,"give one"},
        {`{"drive":{"entity":"Nobody"}}`,"Nobody"},
        {`{"drive":{"position":[0,0,0]},"segments":[{"for":1}]}`,"without segments or press"},
        {`{"drive":{"position":[0,0,0],"move":"nothing"}}`,"is not a Axis2 action"},
        {`{"look_at":{}}`,"name what it looks at"},
        {`{"look_at":{"entity":"Foe"},"mouse_delta":[1,0]}`,"leave mouse_delta out"},
        {`{"look_at":{"entity":"Foe"}}`,"Camera_Follow"},
    })
}

@(test)
look_at_turns_a_mounted_camera_through_the_focused_seat :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    probe_drive(f)
    w:=cast(^Probe_World)run_find(&f.s,0).world
    LOOK :: input.Action(1)
    f.info.actions=[]core.Actions_Info{{type=input.Look_Action,base=i64(LOOK)}}
    input.input_map_action(&w.bindings,LOOK,.Axis2)
    input.input_map_compile(&w.bindings)
    mount,eye:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.parents,mount,core.Parent{entity=f.hero})
    core.add(&w.parents,eye,core.Parent{entity=mount})
    core.settle(&f.info,w,nil)
    w.view.camera=eye
    w.view.position={1,1,-2}
    params:=`{"look_at":{"position":[2,1,-2]}}`
    error,_:=probe_call(f,"play.step",params)
    testing.expectf(t,error.code==0,"%v",error)
    turn:=input.seat_action(core.ref(&w.seat_runtime),f.seat,LOOK).vector
    testing.expectf(t,abs(turn.x*input.LOOK_SPEED-math.PI/2)<1e-4 && turn.y==0,"look: %v",turn)
    // A client of a network acts on its input late: the turn on its way is not asked again.
    f.s.providers={library=f.s.library_generation+1,plays=true,play={input_delay=proc(w:core.World_Ref,app:^host.App) -> int {return 2}}}
    error,_=probe_call(f,"play.step",`{"look_at":{"position":[2,1,-2]},"for":3}`)
    testing.expectf(t,error.code==0,"%v",error)
    turn=input.seat_action(core.ref(&w.seat_runtime),f.seat,LOOK).vector
    testing.expectf(t,linalg.length(turn)<1e-4,"look asked while the first turn is on its way: %v",turn)
    w.view.camera=f.foe
    probe_refused(t,f,"play.step",{{params,"Camera_Follow"}})
}

// With a way of a plugin it heads for the next point of it, not at the target.
@(test)
a_drive_heads_for_the_next_point_of_the_way_a_plugin_gives :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    probe_drive(f)
    way :: proc(s:^Session,w:core.World_Ref,body:core.Entity,goal:[3]f32) -> Route {
        at:=entity_world(w,body).position
        return at.x<2?Route{state=.Found,next={8,0,0},left=9-at.x}:{}
    }
    f.s.providers={library=f.s.library_generation+1,route={next=way},routes=true}
    running:=cast(^Probe_World)run_find(&f.s,0).world
    place:=core.edit(&running.transforms,f.hero)
    place.position={0,0,0}
    error,text:=probe_call(f,"play.step",`{"drive":{"position":[-4,0,0],"move":"move"},"for":2}`)
    testing.expect(t,error.code==0 && strings.contains(text,`"stopped": "Ticks"`),text)
    testing.expectf(t,place.position.x>0,"along the way, away from its target: %v",place.position)
}

// Over a gap a drive takes off at the edge and holds the jump for all it needs,
// and a platform raised over its feet it arrives at standing on it, not under it.
// Whether its body stands is what the plugin that moves it says, and nothing
// without one.
@(test)
a_drive_holds_its_jump_across_a_gap_and_stands_on_a_raised_platform :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    probe_drive(f)
    running:=cast(^Probe_World)run_find(&f.s,0).world
    platform:=core.create(&running.entities)
    core.add(&running.names,platform,core.name_make("Platform"))
    core.add(&running.transforms,platform,core.Transform{{13.5,2.9,0},1,{1,1,1}})
    core.add(&running.standings,f.hero,Probe_Standing{standing=true})
    core.settle(&f.info,running,nil)
    w:=run_ref(&f.s,run_find(&f.s,0))
    testing.expect_value(t,play_stance(&f.s,w,f.hero),Stance.Unknown)
    f.s.providers={library=f.s.library_generation+1,bodies={0={standing=probe_standing}},body_count=1}
    testing.expect_value(t,play_stance(&f.s,w,f.hero),Stance.Standing)
    testing.expect_value(t,play_stance(&f.s,w,f.foe),Stance.Unknown)
    running.climb.on,running.climb.platform=true,platform
    place:=core.edit(&running.transforms,f.hero)
    place.position={0,0,0}
    error,text:=probe_call(f,"play.step",`{"drive":{"position":[10,0,0],"within":0.5,"move":"move"},"for":"5s"}`)
    testing.expectf(t,error.code==0,"%v",error)
    testing.expect(t,strings.contains(text,`"stopped": "Arrived"`),text)
    testing.expect(t,place.position.y==0 && abs(place.position.x-10)<=0.6,"over the gap, on the far floor")
    testing.expect_value(t,play_stance(&f.s,run_ref(&f.s,run_find(&f.s,0)),f.hero),Stance.Standing)
    error,text=probe_call(f,"play.step",`{"drive":{"entity":"Platform","move":"move"},"for":"5s"}`)
    testing.expectf(t,error.code==0,"%v",error)
    testing.expect(t,strings.contains(text,`"stopped": "Arrived"`),text)
    testing.expectf(t,place.position.y==2.9 && place.position.x>=12.5 && place.position.x<=14.5,"on its top: %v",place.position)
}

// What is at hand to a drive is measured by the body it steers: a point over
// the head of a small one is not, as it is to a person, which a body that
// does not say its size is taken for.
@(test)
a_drive_measures_what_is_at_hand_by_the_body_it_steers :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    probe_drive(f)
    f.s.providers={library=f.s.library_generation+1,bodies={0={measure=probe_measure}},body_count=1}
    running:=cast(^Probe_World)run_find(&f.s,0).world
    place:=core.edit(&running.transforms,f.hero)
    cases:=[?]struct{height:f32,stopped:string}{{0,"Arrived"},{BODY_PERSON.height*0.1,"Ticks"}}
    for c in cases {
        place.position={1,0,0}
        running.body.height=c.height
        error,text:=probe_call(f,"play.step",`{"drive":{"position":[4,1.5,0],"move":"move"},"for":10}`)
        testing.expectf(t,error.code==0 && strings.contains(text,fmt.tprintf(`"stopped": "%s"`,c.stopped)),"a body %v m tall: %s",c.height,text)
    }
}

// A frame of the editor as a step runs it, without the window.
@(private="file")
probe_frame :: proc(s:^Session) -> bool {
    platform.frame_begin(s.app.platform)
    play_input_update(s)
    game_frame(s)
    return true
}

@(test)
a_paused_step_consumes_camera_motion_only_after_showing_the_game :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    renderer:=new(gpu.Renderer)
    defer {f.app.renderer=nil;free(renderer)}
    frame :: proc(s:^Session) -> bool {
        probe_frame(s)
        world:=cast(^Probe_World)run_find(s,0).world
        world.view.carried=linalg.matrix4_translate_f32({100,0,0})
        if s.app.renderer!=nil {s.app.stats.frames_drawn+=1;s.app.ui_only=false}
        return true
    }
    for draw in ([2]bool{false,true}) {
        f.app.renderer=draw?renderer:nil
        timeline:=[]Api_Step_Input{{ticks=1,draw=draw}}
        run:=Api_Step_Run{timeline=timeline}
        ran,_,problem:=api_step_run(&f.s,&run,frame)
        testing.expect_value(t,problem,"")
        testing.expect_value(t,ran,1)
        world:=cast(^Probe_World)run_find(&f.s,0).world
        testing.expect_value(t,world.view.carried=={},draw)
    }
}

// What the game of a run took in each tick and the tick of each sample.
@(private="file")
Probe_Seen :: struct {
    key_only:bool,
    keys,pressed,released:[64]core.Keys,
    deltas:[64][2]f32,
    ticks:[64]u64,
    seat:core.Entity, // whose jump it reads
    jumps:[64]input.Action_State,
    count:int,
}

@(private="file")
probe_seen :: proc(seen:^Probe_Seen,w:core.World_Ref) {
    given:=core.world_storage_of(w,core.Input)
    seen.keys[seen.count],seen.deltas[seen.count]=given.keys_down,given.mouse_delta
    seen.pressed[seen.count],seen.released[seen.count]=given.keys_pressed,given.keys_released
    if seen.seat!=core.NONE {seen.jumps[seen.count]=input.seat_action(core.ref(core.world_storage_of(w,input.Seat_States)),seen.seat,PROBE_JUMP)}
    seen.ticks[seen.count]=core.world_storage_of(w,core.Time).tick
    seen.count+=1
}

// A frame that also reads what the game took, into the Probe_Seen of the context.
@(private="file")
probe_frame_seen :: proc(s:^Session) -> bool {
    r:=run_find(s,0)
    seen:=cast(^Probe_Seen)context.user_ptr
    if seen.count==0 {seen.key_only=r.has_input && !r.pointer_set && run_ui_scripted(r)}
    probe_frame(s)
    probe_seen(seen,run_ref(s,r))
    return true
}

@(test)
a_step_holds_each_segment_for_its_ticks_in_order_with_its_edges_at_its_first :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    seen:=new(Probe_Seen,context.temp_allocator)
    seen.seat=f.seat
    timeline:=[]Api_Step_Input{{ticks=2,keys={.Space},mouse_delta={3,0}},{ticks=1},{ticks=1,tap_keys={.Space}},{ticks=1,keys={.Enter}}}
    run:=Api_Step_Run{timeline=timeline}
    context.user_ptr=seen
    ran,_,problem:=api_step_run(&f.s,&run,probe_frame_seen)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,ran,5)
    testing.expect_value(t,seen.count,5)
    testing.expect(t,slice.equal(seen.keys[:5],[]core.Keys{{.Space},{.Space},{},{},{.Enter}}),"each segment for its ticks in order")
    testing.expect(t,seen.deltas[0]==[2]f32{1.5,0} && seen.deltas[1]==[2]f32{1.5,0} && seen.deltas[2]=={},"the motion is spread over the ticks of its segment")
    testing.expect(t,.Space in seen.pressed[3] && .Space in seen.released[3] && .Space not_in seen.keys[3],"a tap is pressed and released inside its tick, never down")
    // The keys reach the action as those of a person: a hold of two ticks, and a tap shorter than a tick.
    j:=seen.jumps
    testing.expect(t,j[0].pressed && j[1].down && !j[1].pressed && j[2].released && abs(j[2].released_held-2.0/60)<1e-5,"held two ticks")
    testing.expect(t,j[3].pressed && j[3].released && j[3].tapped && !j[3].down,"tapped inside one tick")
    testing.expect(t,!j[4].down && !j[4].pressed,"let go")
    // A press is the pointer over the button, the button held, and let go.
    pressed:=api_timeline_presses([]Api_Step_Input{{ticks=0,press="Start"}},context.temp_allocator)
    if testing.expect_value(t,len(pressed),3) {
        testing.expect(t,pressed[0].ticks==1 && pressed[0].press=="Start" && pressed[0].buttons=={},"the pointer first, for hover")
        testing.expect(t,pressed[1].ticks==API_PRESS_HELD && pressed[1].buttons=={.Left},"then held")
        testing.expect(t,pressed[2].ticks==1 && pressed[2].buttons=={},"then let go")
    }
    // A hold given in seconds is the nearest whole ticks, and at least one.
    call:=api.Call{allocator=context.temp_allocator}
    given:[API_STEP_SEGMENTS]Api_Play_Segment
    copy(given[0].duration[:],"0.8s");copy(given[1].duration[:],"0.001s")
    held,read:=api_segments_read(&call,given[:],`[{"for":"0.8s"},{"for":"0.001s"}]`,1.0/60)
    testing.expect(t,read && len(held)==2 && held[0].ticks==48 && held[1].ticks==1,call.error.message)
    probe_refused(t,f,"play.step",{
        {`{"segments":[{"for":1}],"keys":["Space"]}`,"keys goes inside each of segments"},
        {`{"segments":[{"for":3000},{"for":1000}]}`,"segments run 4000 ticks"},
        {`{"segments":[]}`,"segments is empty"},
        {`{"segments":[{"for":1,"text":"a\tb"}]}`,"segments[0].text"},
        {`{"segments":[{"for":"0s"}]}`,"segments[0].for"},
        {`{"segments":[{"keys":["Space"]}]}`,"segments[0].for: give how long"},
        {`{"segments":[{"keys":["Space"]}]}`,"or seconds"},
        {`{"segments":[{"for":1,"keys":["Space"],"tap_keys":["Space"]}]}`,"held or tapped"},
        {`{"segments":[{"for":1,"gamepads":[{"slot":0,"buttons":["South"],"tapped":["South"]}]}]}`,"held or tapped"},
        {`{"for":"100s"}`,"outside 1 to 3600 ticks"},
        {`{"for":"soon"}`,"for takes ticks as a number"},
        {`{"for":1.5}`,"for takes ticks as a number"},
        {`{"press":"Start","keys":["Space"]}`,"press is a whole click"},
        {`{"press":"Start"}`,"no screen"},
    })
}

// The devices of the segments of a step go through the path of real input: a
// tap shorter than a tick, a press of 0.05 s and a hold of 0.8 s reach the
// action as a person's, and nothing is held after them.
@(test)
a_step_plays_the_devices_of_a_person_tick_by_tick :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    seen:=new(Probe_Seen,context.temp_allocator)
    seen.seat=f.seat
    testing.expect(t,!run_ui_scripted(run_find(&f.s,0)),"Play keeps the window before a step gives input")
    timeline:=[]Api_Step_Input{{ticks=1,tap_keys={.Space}},{ticks=2},{ticks=3,keys={.Space}},{ticks=2},{ticks=48,keys={.Space}},{ticks=2}}
    run:=Api_Step_Run{timeline=timeline}
    context.user_ptr=seen
    ran,_,problem:=api_step_run(&f.s,&run,probe_frame_seen)
    testing.expect_value(t,problem,"")
    if !testing.expect_value(t,ran,58) {return}
    testing.expect(t,seen.key_only,"a key reaches the UI even if a step never placed the pointer")
    j:=seen.jumps
    testing.expect(t,j[0].pressed && j[0].released && j[0].tapped && !j[0].down,"a tap inside the first tick")
    testing.expect(t,!j[1].down && !j[2].down)
    testing.expect(t,j[3].pressed && j[5].down && abs(j[5].held-3.0/60)<1e-5 && j[6].released && j[6].tapped && abs(j[6].released_held-3.0/60)<1e-5,"0.05 s is three ticks, a tap")
    testing.expect(t,j[8].pressed && !j[36].holding && j[37].hold_started && j[55].holding,"0.8 s holds past the hold threshold")
    testing.expect(t,j[56].released && !j[56].tapped && abs(j[56].released_held-48.0/60)<1e-4,"let go after 48 ticks")
    testing.expect(t,!j[57].down && !j[57].pressed && seen.keys[57]=={},"nothing is held after the segments")
}

@(test)
a_trace_reads_a_row_before_the_first_tick_every_some_ticks_and_after_the_last :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    r:=run_find(&f.s,0)
    running:=cast(^Probe_World)r.world
    call:=api.Call{allocator=context.temp_allocator,out=&f.out}
    p:=Api_Play_Trace{every=2}
    copy(p.entity[:],"Hero")
    copy(p.fields[0][:],"world_position[0]")
    copy(p.fields[1][:],"Probe_Health.points")
    trace:Api_Trace
    testing.expect_value(t,api_trace_read(&f.s,&call,run_ref(&f.s,r),&p,`{"entity":"Hero","fields":["",""]}`,5,&trace),"")
    score:=Api_Play_Trace{every=2}
    copy(score.storage[:],"Probe_Score")
    copy(score.fields[0][:],"points")
    scores:Api_Trace
    testing.expect_value(t,api_trace_read(&f.s,&call,run_ref(&f.s,r),&score,`{"fields":[""]}`,5,&scores),"")
    run:=Api_Step_Run{timeline=[]Api_Step_Input{{ticks=5}},sampler=&scores,every=2}
    start,points:=running.time.tick,running.score.points
    ran,_,problem:=api_step_run(&f.s,&run,probe_frame)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,ran,5)
    rows:=[4]u64{0,2,4,5}
    expected:=strings.builder_make(context.temp_allocator)
    for at,i in rows {fmt.sbprintf(&expected,`%s{{"tick":%d,"values":[%d]}}`,i>0?",":"",start+at,points+int(at))}
    testing.expect_value(t,trace_rows_text(&scores),strings.to_string(expected))
    testing.expect_value(t,api_trace_take(&f.s,&trace,run_ref(&f.s,r),ran),"")
    testing.expect(t,strings.has_suffix(trace_rows_text(&trace),fmt.tprintf(`{{"tick":%d,"values":[1,3]}}`,start+5)),trace_rows_text(&trace))
    table:=api_trace_table(&f.s,&trace)
    testing.expect(t,len(table.columns)>0 && table.columns[0].entity==f.hero && table.columns[0].name=="Hero" && table.columns[0].field=="world_position[0]")
    probe_refused(t,f,"play.step",{
        {`{"trace":{"storage":"Probe_Score","fields":["lives"]}}`,"it has"},
        {`{"trace":{"fields":["points"]}}`,"name what it reads"},
        {`{"trace":{"storage":"Probe_Score","fields":[]}}`,"trace.fields is empty"},
        {`{"for":3600,"trace":{"storage":"Probe_Score","fields":["points"]}}`,"give every 15 or more"},
        {`{"trace":{"entity":"Hero","fields":["Nothing.x"]}}`,"Nothing"},
        {`{"trace":{"entity":"Hero","fields":["components.Probe_Health.points"]}}`,"named by itself"},
    })
}

@(test)
a_filmstrip_cell_comes_before_the_first_tick_and_every_every_ticks_around_its_entity :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    r:=run_find(&f.s,0)
    running:=cast(^Probe_World)r.world
    call:=api.Call{allocator=context.temp_allocator,raw=`{"every":3,"count":4,"segments":[{"for":2,"keys":["Space"]},{"for":7}],"follow":"Hero"}`}
    p:=Api_Capture_Params{dt=HEADLESS_DT,seconds=-1,frames=1,count=4,size={64,32}}
    copy(p.every[:],"3")
    p.segments[0]={keys={.Space}}
    copy(p.segments[0].duration[:],"2");copy(p.segments[1].duration[:],"7")
    copy(p.follow[:],"Hero")
    strip,ok:=api_filmstrip_read(&f.s,&call,r,true,&p)
    testing.expect(t,ok && strip!=nil && strip.follow==f.hero,call.error.message)
    if strip==nil {return}
    testing.expect_value(t,len(strip.run.timeline),2)
    testing.expect(t,strip.run.timeline[0].keys=={.Space} && strip.run.timeline[1].ticks==7 && strip.run.timeline[1].keys=={},"the segments as they are")
    testing.expect(t,slice.equal(strip.ticks,[]int{0,3,6,9}),"a cell before the first tick and every 3")
    // The cells without the GPU: what each one sees.
    seen:Probe_Seen
    strip.run.sampler=nil
    context.user_ptr=&seen
    start:=running.time.tick
    probe_seen(&seen,run_ref(&f.s,r))
    ran,_,problem:=api_step_run(&f.s,&strip.run,probe_frame_seen)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,ran,9)
    testing.expect_value(t,running.time.tick,start+9)
    // Where the entity shows and the cell around it, kept beside the image when it is far off.
    camera:=core.View{position={0,0,10},rotation=1,fov=90*math.RAD_PER_DEG,near=0.1}
    at,shown:=api_view_project(camera,{100,50,200,100},{0,0,0})
    testing.expect(t,shown && abs(at.x-200)<1e-3 && abs(at.y-100)<1e-3,"the centre of the view")
    at,shown=api_view_project(camera,{100,50,200,100},{5,0,0})
    testing.expect(t,shown && abs(at.x-225)<1e-3,"a quarter of the half width to the right")
    _,shown=api_view_project(camera,{100,50,200,100},{0,0,20})
    testing.expect(t,!shown,"behind the camera")
    testing.expect_value(t,api_filmstrip_region({225,100},{64,32},{400,300}),img.Region{193,84,64,32})
    testing.expect_value(t,api_filmstrip_region({1e9,-1e9},{64,32},{400,300}),img.Region{432,-48,64,32})
    testing.expect_value(t,api_filmstrip_region({f32(math.nan_f32()),0},{64,32},{400,300}),img.Region{168,134,64,32})
    // The answer beside the image is JSON a client reads: its grid and each cell's tick and place.
    cells:=[2]Api_Filmstrip_Cell{{tick=3,at={1,2},seen=true},{tick=6}}
    sheet:=img.Sheet{image={width=128,height=32},columns=2,rows=1,tile={64,32}}
    answer:=api_filmstrip_result("strip.png",sheet,cells[:],true,context.temp_allocator,Api_Capture_Seen{textures_pending=1})
    testing.expect(t,answer.cell==[2]int{64,32} && len(answer.cells)==2 && len(answer.cells[0].at)==2 && answer.cells[1].at==nil && answer.textures_pending==1)
    // Segments say how long it runs: nothing else is padded or refused.
    spread:=[?]struct{given,every,count:int,ticks:[]int}{
        {30,0,4,{0,10,20,30}},
        {32,0,4,{0,11,21,32}},
        {3,0,10,{0,1,2,3}},
        {7,0,1,{0}},
        {32,10,0,{0,10,20,30}},
        {8,3,4,{0,3,6}},
        {9,3,2,{0,3}},
        {-1,3,4,{0,3,6,9}},
    }
    for c in spread {testing.expectf(t,slice.equal(api_filmstrip_ticks(c.given,c.every,c.count,64,context.temp_allocator),c.ticks),"%v",c)}
    testing.expect_value(t,len(api_filmstrip_ticks(3600,1,0,64,context.temp_allocator)),64)
    evenly:=api.Call{allocator=context.temp_allocator,raw=`{"count":3,"segments":[{"for":5}]}`}
    even:=Api_Capture_Params{dt=HEADLESS_DT,seconds=-1,frames=1,count=3,size={64,32}}
    copy(even.segments[0].duration[:],"5")
    testing.expect(t,api_filmstrip_spread(&evenly,&even),"a count with segments is a filmstrip")
    from_count,given_count:=api_filmstrip_read(&f.s,&evenly,r,true,&even)
    testing.expect(t,given_count && from_count!=nil && slice.equal(from_count.ticks,[]int{0,3,5}),evenly.error.message)
    long:=api.Call{allocator=context.temp_allocator,raw=`{"every":3,"count":2,"segments":[{"for":5}]}`}
    longer:=Api_Capture_Params{dt=HEADLESS_DT,seconds=-1,frames=1,count=2,size={64,32}}
    copy(longer.every[:],"3")
    copy(longer.segments[0].duration[:],"5")
    from_every,given_every:=api_filmstrip_read(&f.s,&long,r,true,&longer)
    testing.expect(t,given_every && from_every!=nil && api_timeline_ticks(from_every.run.timeline)==5 && slice.equal(from_every.ticks,[]int{0,3}),long.error.message)
    probe_refused(t,f,"capture",{
        {`{"count":4}`,"count is of a filmstrip"},
        {`{"ui":true,"count":4}`,"count is of a filmstrip"}, // ui is a field of the capture, whatever it draws
        {`{"every":3}`,"count: give the cells"},
        {`{"every":100,"count":64}`,"lower every or count"},
        {`{"every":3,"count":4,"follow":"Nobody"}`,"names no entity"},
        {`{"every":3,"count":2,"follow":"Hero","region":[0,0,10,10]}`,"not both"},
        {`{"every":3,"count":2,"size":[100,100]}`,"give follow"},
        {`{"every":3,"count":2,"region":[0,0,0,10]}`,"region takes"},
        {`{"ui":true,"width":64}`,"size the image alone"},
        {`{"every":3,"count":2,"width":64}`,"size one image"},
    })
}

// Steps the run of the user ticks times, sampling every tick into trace when given.
@(private="file")
probe_steps :: proc(f:^Probe,ticks:int,trace:^Api_Trace=nil) -> bool {
    run:=Api_Step_Run{timeline=[]Api_Step_Input{{ticks=ticks}}}
    if trace!=nil {run.sampler,run.every=trace,1}
    ran,_,problem:=api_step_run(&f.s,&run,probe_frame)
    return ran==ticks && problem==""
}

@(private="file")
PROBE_HISTORY_TRACE :: `{"entity":"Hero","fields":["world_position[0]","Probe_Health.points"]}`

@(private="file")
probe_problem_tick :: proc(data,shared,editor,app:rawptr) {
    probe_tick(data,shared,editor,app)
    w:=cast(^Probe_World)data
    tick:=w.time.tick+1
    core.edit_at(&w.transforms,0).position={f32(tick)-2,0,0}
    w.view.position={1,2,3}
    log:=host.app_world_storage(cast(^host.App)app,data,core.Problems)
    if tick==2 || tick==4 {
        core.report(log,core.entity_at(&w.ids,0),"probe.blocked","Clear the path")
    }
    if tick==3 {core.report(log,core.NONE,"probe.world","Check the scene")}
}

@(test)
history_records_problem_updates_at_their_positions_and_discards_a_branch :: proc(t:^testing.T) {
    f:=probe_open(t,with_history=true);if f==nil {return}
    f.info.loops[.Game][.Fixed]=probe_problem_tick
    r:=run_find(&f.s,0)
    testing.expect(t,probe_steps(f,5))
    Result :: struct {
        events:[]Api_Play_History_Event `mirai:"optional"`,
        events_total:int `mirai:"optional"`,
        events_truncated:bool `mirai:"optional"`,
    }
    for row in ([]struct {params:string,first,count,total:int}{
        {`{}`,0,0,0},
        {`{"events":true}`,2,3,3},
        {`{"events":true,"from":3,"to":4}`,3,2,2},
        {`{"events":true,"from":4,"to":4,"verify":true}`,4,1,1},
        {`{"events":true,"from":5}`,0,0,0},
        {`{"events":true,"max_events":2}`,3,2,3},
        {`{"events":true,"max_events":0}`,4,1,3},
    }) {
        error,text:=probe_call(f,"play.history",row.params)
        if !testing.expectf(t,error.code==0,"%s: %v",row.params,error) {continue}
        api_result_shape_expect(t,text,Api_Play_History_Result)
        result:Result
        problem:=serial.text_decode(text,&result,context.temp_allocator,skip_unknown=true)
        if !testing.expect(t,problem=="",problem) {continue}
        testing.expect_value(t,len(result.events),row.count)
        testing.expect_value(t,result.events_total,row.total)
        testing.expect_value(t,result.events_truncated,row.total>row.count)
        for event,i in result.events {
            testing.expect_value(t,event.tick,u64(row.first+i))
            testing.expect_value(t,event.kind,"problem")
            if event.tick==3 {
                testing.expect(t,event.code=="probe.world" && len(event.position)==0)
            } else {
                testing.expect(t,event.entity==f.hero && event.name=="Hero",text)
                testing.expect(t,event.code=="probe.blocked" && event.message=="Clear the path")
                testing.expect(t,slice.equal(event.position,[]f32{f32(event.tick)-2,0,0}),text)
            }
        }
    }
    log:=host.app_world_storage(f.s.app,r.world,core.Problems)
    error,text:=probe_call(f,"play.seek",`{"to":2}`)
    if !testing.expect_value(t,error.code,0) {return}
    api_result_shape_expect(t,text,Api_Play_Seek_Result)
    seek:Api_Play_Seek_Result
    testing.expect_value(t,serial.text_decode(text,&seek,context.temp_allocator),"")
    testing.expect(t,len(seek.events)==1 && seek.events[0].tick==2 &&
        seek.events[0].code=="probe.blocked",text)
    testing.expect_value(t,log.serial,u64(3))
    f.info.loops[.Game][.Fixed]=probe_tick
    core.create(core.world_entities(run_ref(&f.s,r)))
    testing.expect(t,probe_steps(f,3))
    error,text=probe_call(f,"play.history",`{"events":true}`)
    testing.expect_value(t,error.code,0)
    result:Result
    problem:=serial.text_decode(text,&result,context.temp_allocator,skip_unknown=true)
    testing.expect_value(t,problem,"")
    testing.expect(t,len(result.events)==2 && result.events[0].tick==2 &&
        result.events[1].kind=="entities" && result.events[1].tick==3,text)
}

@(test)
history_records_only_the_start_of_each_problem_streak :: proc(t:^testing.T) {
    f:=probe_open(t,with_history=true);if f==nil {return}
    f.info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {
        probe_tick(data,shared,editor,app)
        w:=cast(^Probe_World)data
        if w.time.tick==20 {return}
        log:=host.app_world_storage(cast(^host.App)app,data,core.Problems)
        core.report(log,core.NONE,"probe.repeat","Repeated")
    }
    if !testing.expect(t,probe_steps(f,20)) {return}
    h:=run_find(&f.s,0).history
    testing.expect_value(t,h.event_count,1)
    testing.expect_value(t,history_event_at(h,0).tick,u64(1))
    testing.expect(t,probe_steps(f,3))
    testing.expect_value(t,h.event_count,2)
    testing.expect_value(t,history_event_at(h,1).tick,u64(22))
}

@(test)
history_wraps_its_event_ring_without_allocating :: proc(t:^testing.T) {
    f:=probe_open(t,with_history=true);if f==nil {return}
    f.info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {
        probe_tick(data,shared,editor,app)
        w:=cast(^Probe_World)data
        log:=host.app_world_storage(cast(^host.App)app,data,core.Problems)
        entity:=core.entity_at(&w.ids,0) if w.time.tick%2==0 else core.NONE
        core.report(log,entity,"probe.repeat","Repeated")
    }
    testing.expect(t,probe_steps(f,1))
    r:=run_find(&f.s,0)
    h:=r.history
    h.interval=1024 // Keep keyframe copies out of the measured ticks.
    heap,temp:mem.Tracking_Allocator
    mem.tracking_allocator_init(&heap,context.allocator)
    defer mem.tracking_allocator_destroy(&heap)
    mem.tracking_allocator_init(&temp,context.temp_allocator)
    defer mem.tracking_allocator_destroy(&temp)
    ran:bool
    {
        context.allocator=mem.tracking_allocator(&heap)
        context.temp_allocator=mem.tracking_allocator(&temp)
        ran=probe_steps(f,len(h.events)+6)
    }
    testing.expect(t,ran)
    testing.expect_value(t,heap.total_allocation_count,0)
    testing.expect_value(t,temp.total_allocation_count,0)
    testing.expect_value(t,h.event_count,len(h.events))
    for i in 0..<h.event_count {testing.expect_value(t,history_event_at(h,i).tick,u64(i+8))}
    for row in ([]struct {params:string,count:int}{
        {`{"events":true}`,64},{`{"events":true,"max_events":999}`,256},
    }) {
        error,text:=probe_call(f,"play.history",row.params)
        if !testing.expect_value(t,error.code,0) {return}
        result:Api_Play_History_Result
        problem:=serial.text_decode(text,&result,context.temp_allocator,skip_unknown=true)
        if !testing.expect_value(t,problem,"") {return}
        testing.expect_value(t,len(result.info.events),row.count)
        testing.expect_value(t,result.info.events_total,len(h.events))
        testing.expect(t,result.info.events_truncated)
    }
}

@(test)
the_history_reads_what_a_live_trace_read_and_a_rewound_run_steps_the_same_again :: proc(t:^testing.T) {
    f:=probe_open(t,with_history=true);if f==nil {return}
    r:=run_find(&f.s,0)
    running:=cast(^Probe_World)r.world
    // The hero moves with the score, so that its position says each tick.
    f.info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {
        probe_tick(data,shared,editor,app)
        w:=cast(^Probe_World)data
        core.edit_at(&w.transforms,0).position.x=f32(w.score.points)
    }
    testing.expect(t,probe_steps(f,1))
    r.history.interval=4
    call:=api.Call{allocator=context.temp_allocator,out=&f.out}
    p:=Api_Play_Trace{every=1}
    copy(p.entity[:],"Hero")
    copy(p.fields[0][:],"world_position[0]")
    copy(p.fields[1][:],"Probe_Health.points")
    live:Api_Trace
    start:=running.time.tick
    testing.expect_value(t,api_trace_read(&f.s,&call,run_ref(&f.s,r),&p,PROBE_HISTORY_TRACE,12,&live),"")
    testing.expect(t,probe_steps(f,12,&live))
    rows:=trace_rows_text(&live)
    newest,points:=running.time.tick,running.score.points
    // The same rows from the past, and the game where it was.
    error,text:=probe_call(f,"play.history",fmt.tprintf(`{{"from":%d,"to":%d,"trace":%s}}`,start,newest,PROBE_HISTORY_TRACE))
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(api.json_compact(text),fmt.tprintf(`"rows":[%s]}}`,rows)),text)
    api_result_shape_expect(t,text,Api_Play_History_Result)
    testing.expect(t,running.time.tick==newest && running.score.points==points && r.history.at==r.history.serial)
    // Every other tick from tick 7 on.
    error,text=probe_call(f,"play.history",`{"from":7,"trace":{"entity":"Hero","fields":["world_position[0]"],"every":2}}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(api.json_compact(text),`"rows":[{"tick":7,"values":[7]},{"tick":9,"values":[9]},{"tick":11,"values":[11]},{"tick":13,"values":[13]}]`),text)
    // Rewound to tick 5, the run steps the same ticks again.
    error,_=probe_call(f,"play.seek",`{"to":5}`)
    testing.expect_value(t,error.code,0)
    again:Api_Trace
    testing.expect_value(t,api_trace_read(&f.s,&call,run_ref(&f.s,r),&p,PROBE_HISTORY_TRACE,8,&again),"")
    testing.expect(t,probe_steps(f,8,&again))
    testing.expect(t,strings.has_suffix(rows,trace_rows_text(&again)),trace_rows_text(&again))
    // More rows than a call holds go on from next.
    testing.expect(t,probe_steps(f,300))
    error,text=probe_call(f,"play.history",`{"trace":{"storage":"Probe_Score","fields":["points"]}}`)
    testing.expect_value(t,error.code,0)
    oldest,last,_,_,_:=history_span(r.history)
    next:=oldest+API_TRACE_ROWS
    testing.expect(t,strings.contains(text,fmt.tprintf(`"next": %d`,next)) && strings.count(text,`{"tick":`)==API_TRACE_ROWS,text)
    error,text=probe_call(f,"play.history",fmt.tprintf(`{{"from":%d,"trace":{{"storage":"Probe_Score","fields":["points"]}}}}`,next))
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(text,`"next": 0`) && strings.count(text,`{"tick":`)==int(last-next)+1,text)
    // An edit while paused is where the frames after it start, not where the ones before lead.
    core.edit(&running.health,f.hero).points=9
    testing.expect(t,probe_steps(f,1))
    error,text=probe_call(f,"play.history",`{"verify":true}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(text,`"diverged": false`),text)
    probe_refused(t,f,"play.history",{
        {`{"from":9,"to":8,"trace":{"storage":"Probe_Score","fields":["points"]}}`,"from 9 is after to 8"},
        {`{"from":"soon","trace":{"storage":"Probe_Score","fields":["points"]}}`,"from takes ticks as a number"},
        {`{"trace":{"storage":"Probe_Score","fields":["lives"]}}`,"it has"},
    })
}

// The viewport can take the camera between steps. A fixed tick, for instance
// one that anticipates terrain, sees that view before the next camera update.
@(test)
history_repeats_the_view_the_editor_gave_a_tick :: proc(t:^testing.T) {
    f:=probe_open(t,with_history=true);if f==nil {return}
    r:=run_find(&f.s,0)
    f.info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {
        w:=cast(^Probe_World)data
        core.edit_at(&w.transforms,0).position=w.view.position
        w.view={camera=core.entity_at(&w.transforms,0),position={0,1,2}}
    }
    testing.expect(t,probe_steps(f,1))
    r.history.interval=4
    f.s.play_camera_held=true
    for x in 1..=2 {
        f.viewport.orbit.target.x=f32(x*20)
        view_write(&f.s,run_ref(&f.s,r))
        testing.expect(t,probe_steps(f,1))
        w:=cast(^Probe_World)r.world
        testing.expect_value(t,core.at(&w.transforms,0).position,orbit_position(f.viewport.orbit))
    }
    testing.expect(t,probe_steps(f,3))
    error,text:=probe_call(f,"play.history",`{"verify":true}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(text,`"diverged": false`),text)
}

// What a storage of events reported: in the last frame, or in each frame of the history read by
// playing it again, those that hold an entity when one is named, at most limit; a storage that
// reports nothing, or none, says which ones do.
@(test)
play_events_reads_what_a_storage_reported_now_and_in_the_history :: proc(t:^testing.T) {
    f:=probe_open(t,with_history=true);if f==nil {return}
    r:=run_find(&f.s,0)
    running:=cast(^Probe_World)r.world
    // Each tick pings the hero on even ticks and the foe on odd ones, by the tick it runs, which
    // the time of the game counts past once it ran.
    f.info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {
        probe_tick(data,shared,editor,app)
        w:=cast(^Probe_World)data
        tick:=int(w.time.tick)
        core.push(&w.ping_events.queue,Probe_Ping{entity=core.entity_at(&w.ids,tick%2),amount=tick})
    }
    testing.expect(t,probe_steps(f,1))
    start:=running.time.tick+1
    testing.expect(t,probe_steps(f,6))
    newest:=running.time.tick
    Event :: struct {tick:u64,log:string,event:struct {entity:string,amount:int}}
    Result :: struct {storage:string,logs:[]string,events:[]Event,dropped:int,next:u64}
    read :: proc(t:^testing.T,f:^Probe,params:string) -> (out:Result) {
        error,text:=probe_call(f,"play.events",params)
        if !testing.expectf(t,error.code==0,"%s: %v",params,error) {return}
        api_result_shape_expect(t,text,Api_Play_Events)
        problem:=serial.text_decode(text,&out,context.temp_allocator,skip_unknown=true)
        testing.expect(t,problem=="",problem)
        return
    }
    hero:=api_handle_text(f.hero)
    now:=read(t,f,`{"storage":"Probe_Ping_Events"}`)
    testing.expect(t,now.storage=="Probe_Ping_Events" && len(now.logs)==1 && now.logs[0]=="queue")
    if testing.expect(t,len(now.events)>=1) {
        last:=now.events[len(now.events)-1]
        testing.expect(t,last.tick==newest && last.event.amount==int(newest)-1 && last.log=="queue",fmt.tprint(now))
    }
    for e in read(t,f,`{"storage":"Probe_Ping_Events","entity":"Hero"}`).events {testing.expect_value(t,e.event.entity,hero)}
    // Each tick of the history, once, as it reported it.
    past:=read(t,f,fmt.tprintf(`{{"storage":"Probe_Ping_Events","from":%d,"to":%d}}`,start,newest))
    if testing.expect_value(t,len(past.events),int(newest-start)+1) {
        for e,i in past.events {testing.expectf(t,e.tick==start+u64(i) && e.event.amount==int(e.tick)-1,"%d: %v",i,e)}
    }
    foe:=read(t,f,fmt.tprintf(`{{"storage":"Probe_Ping_Events","entity":"Foe","from":%d,"to":%d}}`,start,newest))
    testing.expect(t,len(foe.events)>0)
    for e in foe.events {testing.expectf(t,e.event.amount%2==1 && e.event.entity==api_handle_text(f.foe),"%v",e)}
    limited:=read(t,f,fmt.tprintf(`{{"storage":"Probe_Ping_Events","from":%d,"limit":2}}`,start))
    testing.expect(t,len(limited.events)==2 && limited.dropped==int(newest-start)-1,fmt.tprint(limited))
    testing.expect(t,running.time.tick==newest,"the game stays where it was")
    probe_refused(t,f,"play.events",{
        {`{"storage":"Probe_Score"}`,"reports no events"},
        {`{"storage":"Nothing"}`,"Probe_Ping_Events"},
        {`{"storage":"Probe_Ping_Events","entity":"Nobody"}`,"Nobody"},
    })
}

@(test)
the_last_play_keeps_its_history_after_stop_until_the_next_play :: proc(t:^testing.T) {
    f:=probe_open(t,with_history=true);if f==nil {return}
    id:=run_find(&f.s,0).id
    testing.expect(t,probe_steps(f,1))
    run_find(&f.s,0).history.interval=4
    testing.expect(t,probe_steps(f,10))
    error,text:=probe_call(f,"play.stop",`{}`)
    testing.expect(t,error.code==0 && f.s.mode==.Edit && run_find(&f.s,0)==nil)
    // Its past answers without a game playing, and the document does not change.
    error,text=probe_call(f,"play.history",`{"verify":true}`)
    testing.expect_value(t,error.code,0)
    expected:=`"on": true, "stopped": true, "tick": 11, "oldest": 1, "newest": 11`
    testing.expect(t,strings.contains(text,expected),text)
    testing.expect(t,strings.contains(text,`"diverged": false`),text)
    api_result_shape_expect(t,text,Api_Play_History_Result)
    edited:=cast(^Probe_World)f.data
    testing.expect(t,edited.time.tick==0 && history.edits_scene_state(&f.edits)==f.document.written,"Edit is as it was")
    // play.seek opens it again, paused at that tick.
    error,text=probe_call(f,"play.seek",`{"to":6}`)
    testing.expect_value(t,error.code,0)
    r:=run_find(&f.s,0)
    reopened:=r!=nil && r.id==id && f.s.mode==.Paused && (cast(^Probe_World)r.world).time.tick==6
    testing.expect(t,reopened,text)
    testing.expect(t,strings.contains(text,`"tick": 6`),text)
    // The next Play discards it.
    error,_=probe_call(f,"play.stop",`{}`)
    testing.expect(t,play_start(&f.s))
    testing.expect(t,run_find(&f.s,0).id!=id && f.s.replay.world==nil)
}

@(test)
verify_says_the_first_tick_and_field_where_playing_the_past_again_differs :: proc(t:^testing.T) {
    f:=probe_open(t,with_history=true);if f==nil {return}
    r:=run_find(&f.s,0)
    running:=cast(^Probe_World)r.world
    // Its seventh tick reads the ticks the application ran and its eleventh moves the hero by
    // them: played again, they are more.
    f.info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {
        probe_tick(data,shared,editor,app)
        w:=cast(^Probe_World)data
        ran:=(cast(^host.App)app).stats.ticks
        if w.time.tick==6 {w.score.points+=int(ran)}
        // A change cursor, which reads otherwise in a World restored from a copy, is no difference.
        if w.time.tick==3 {w.score.seen.gone=u64(ran);w.score.shapes[0]=core.Shape(ran)}
        if w.time.tick==10 {core.edit_at(&w.transforms,0).position.x+=f32(ran)}
    }
    testing.expect(t,probe_steps(f,1))
    r.history.interval=4
    testing.expect(t,probe_steps(f,15))
    newest,points:=running.time.tick,running.score.points
    error,text:=probe_call(f,"play.history",`{"to":5,"verify":true}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(text,`"verify": {"frames": 4, "diverged": false`),text)
    // The score differs at the copy of tick 9, where the frames from tick 5 lead.
    error,text=probe_call(f,"play.history",`{"verify":true}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(text,`"diverged": true, "tick": 9, "since": 5, "compared": 9`),text)
    testing.expect(t,strings.contains(text,`"storage": "Probe_Score", "field": "points"`),text)
    // The hero, at the first tick its transforms differ.
    error,text=probe_call(f,"play.history",`{"from":10,"verify":true}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,strings.contains(text,`"diverged": true, "tick": 11, "since": 9, "compared": 13`),text)
    testing.expect(t,strings.contains(text,fmt.tprintf(`"entity": "0x%016x", "name": "Hero"`,u64(f.hero))),text)
    testing.expect(t,strings.contains(text,`position[0]"`),text)
    api_result_shape_expect(t,text,Api_Play_History_Result)
    testing.expect(t,running.time.tick==newest && running.score.points==points && r.history.at==r.history.serial)
}

// A scenario file plays the game from its first tick through its steps as
// calls of the play methods and stops it: it passes when every step does,
// ends at the first that fails (a check that does not hold, an until that
// runs out of ticks, a call that fails) and refuses a file whose steps its
// methods would not take before the game starts.
@(test)
a_scenario_plays_its_steps_in_order_from_the_first_tick_and_ends_at_the_first_that_fails :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    api_state(&f.s).step_frame=probe_frame
    error,_:=probe_call(f,"play.stop",`{}`)
    testing.expect_value(t,error.code,0)
    folder:=base.test_folder(t,"scenarios")
    if folder=="" {return}
    write :: proc(folder,name,text:string) -> string {
        path:=fmt.tprintf("%s/%s",folder,name)
        _=os.write_entire_file(path,transmute([]u8)text)
        return path
    }
    hero:=fmt.tprintf("%016x",u64(f.hero))
    health :: proc(compare:string,points:int) -> string {
        return strings.concatenate({`{"entity":"Hero","field":"Probe_Health.points","compare":"`,compare,`","number":`,fmt.tprint(points),`}`},context.temp_allocator)
    }
    write(folder,"a_weakens.mirai",strings.concatenate({`{"steps":[`,
        `{"name":"weaken","method":"scene.write","params":{"world":"Game","entities":[{"id":"`,hero,`","components":{"Probe_Health":{"points":1}}}]}},`,
        `{"method":"play.check","params":{"conditions":[`,health("Equal",1),`]}},`,
        `{"method":"play.step","params":{"for":5,"until":[`,health("Below",2),`]}},`,
        `{"method":"play.check","params":{"conditions":[{"storage":"Probe_Score","field":"points","compare":"Equal","number":0}]}}]}`},context.temp_allocator))
    write(folder,"b_misses.mirai",strings.concatenate({`{"steps":[`,
        `{"name":"fresh","method":"play.check","params":{"conditions":[`,health("Equal",3),`]}},`,
        `{"method":"play.check","params":{"conditions":[{"storage":"Probe_Score","field":"points","compare":"Equal","number":5}]}},`,
        `{"method":"scene.write","params":{"world":"Game","entities":[{"id":"`,hero,`","position":[0,0,0]}]}}]}`},context.temp_allocator))
    write(folder,"notes.txt","not a scenario")
    text:string
    error,text=probe_call(f,"play.scenario.run",strings.concatenate({`{"path":"`,folder,`"}`},context.temp_allocator))
    testing.expectf(t,error.code==0,"%v",error)
    api_result_shape_expect(t,text,Api_Play_Scenario_Result)
    Step :: struct {method,name:string,passed:bool,tick:u64,result:json.Value}
    Report :: struct {path:string,passed:bool,failure:string,tick:u64,steps:int,ran:[]Step}
    Result :: struct {passed:bool,total,failed:int,scenarios:[]Report}
    result:Result
    testing.expect(t,json.unmarshal_string(text,&result,allocator=context.temp_allocator)==nil,text)
    testing.expect(t,!result.passed && result.total==2 && result.failed==1 && len(result.scenarios)==2,text)
    if len(result.scenarios)==2 {
        weakens,misses:=result.scenarios[0],result.scenarios[1]
        testing.expect(t,strings.has_suffix(weakens.path,"a_weakens.mirai") && weakens.passed && weakens.failure=="" && len(weakens.ran)==4,text)
        testing.expect(t,len(weakens.ran)==4 && weakens.ran[0].name=="weaken" && weakens.ran[2].passed && weakens.tick==0,text)
        testing.expect(t,!misses.passed && misses.steps==3 && len(misses.ran)==2 && misses.ran[0].passed && !misses.ran[1].passed,text)
        for part in ([]string{"steps[1]","tick 0","Probe_Score","expected == 5","got 0"}) {
            testing.expect(t,strings.contains(misses.failure,part),misses.failure)
        }
        if len(misses.ran)==2 {
            body,object:=misses.ran[1].result.(json.Object)
            rows,list:=body["results"].(json.Array)
            if testing.expect(t,object && list && len(rows)==1,text) {
                row:=rows[0].(json.Object)
                testing.expect_value(t,row["value"].(json.Integer),0)
            }
        }
    }
    testing.expect(t,run_find(&f.s,0)==nil,"the game stops after each scenario")
    // A step that fails, an until that runs out and files the methods would not take.
    cases:=[?]struct{text,says:string}{
        {`{"steps":[{"method":"play.check","params":{"conditions":[{"storage":"Nothing"}]}}]}`,"steps[0] play.check (tick 0): conditions[0]"},
        {`{"steps":[{"method":"play.step","params":{"drive":{"position":[100,0,0],"move":"move"},"for":2}}]}`,"the drive did not arrive"},
        {`{"steps":[{"method":"play.step","params":{"ticks":"many"}}]}`,"steps[0].params"},
        {`{"steps":[{"method":"scene.open","params":{"path":"other.scene"}}]}`,"steps are play methods"},
        {`{"steps":[{"method":"scene.write","params":{"entities":[]}}]}`,`give scene.write "world": "Game"`},
        {`{"steps":[{"method":"play.start"}]}`,"leave it out"},
        {`{"steps":[{"method":"play.nothing"}]}`,"is not a method"},
        {`{"start":{"players":9},"steps":[{"method":"play.step"}]}`,"start:"},
        {`{"steps":[{"method":"play.step","wait":1}]}`,`"wait" is not a field`},
        {`{"steps":[]}`,"steps: give the steps"},
        {`{"scene":"scenes/none.scene","steps":[{"method":"play.step"}]}`,"is not there"},
    }
    for c in cases {
        path:=write(folder,"case.mirai",c.text)
        error,text=probe_call(f,"play.scenario.run",strings.concatenate({`{"path":"`,path,`"}`},context.temp_allocator))
        result={}
        _=json.unmarshal_string(text,&result,allocator=context.temp_allocator)
        failure:=len(result.scenarios)==1?result.scenarios[0].failure:""
        testing.expectf(t,error.code==0 && !result.passed && strings.contains(failure,c.says),"%s: %s",c.text,text)
    }
    error,_=probe_call(f,"play.scenario.run",strings.concatenate({`{"path":"`,folder,`/none"}`},context.temp_allocator))
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
    testing.expect(t,run_find(&f.s,0)==nil)
}

@(test)
scenario_run_omits_passing_step_results_by_default_and_keeps_failures_and_capture_paths :: proc(t:^testing.T) {
    // Capture keeps only its output path when compact; failing and verbose steps keep full results.
    capture_answer:=`{"path":"/tmp/shot.png","width":1280,"height":720,"instances_drawn":42}`
    testing.expect_value(t,string(scenario_step_result("capture",capture_answer,true,true,false,context.temp_allocator)),`{"path":"/tmp/shot.png"}`)
    testing.expect_value(t,string(scenario_step_result("capture",capture_answer,true,true,true,context.temp_allocator)),capture_answer)
    testing.expect_value(t,string(scenario_step_result("play.step",`{"ran":5}`,true,true,false,context.temp_allocator)),"")
    testing.expect_value(t,string(scenario_step_result("play.step",`{"ran":5}`,true,true,true,context.temp_allocator)),`{"ran":5}`)
    testing.expect_value(t,string(scenario_step_result("play.check",`{"passed":false,"failure":"nope"}`,false,true,false,context.temp_allocator)),`{"passed":false,"failure":"nope"}`)
    testing.expect_value(t,string(scenario_step_result("play.check","",false,false,false,context.temp_allocator)),"null")

    f:=probe_open(t);if f==nil {return}
    probe_drive(f)
    f.info.loops[.Game][.Fixed]=probe_problem_tick
    error,_:=probe_call(f,"play.stop",`{}`)
    testing.expect_value(t,error.code,0)
    folder:=base.test_folder(t,"scenarios-compact")
    if folder=="" {return}
    write :: proc(folder,name,text:string) -> string {
        path:=fmt.tprintf("%s/%s",folder,name)
        _=os.write_entire_file(path,transmute([]u8)text)
        return path
    }
    write(folder,"a_pass.mirai",`{"steps":[`+
        `{"name":"step_walk","method":"play.step","params":{"for":3}},`+
        `{"name":"check_score","method":"play.check","params":{"conditions":[{"storage":"Probe_Score","field":"points","compare":"Equal","number":3}]}}]}`)
    write(folder,"b_fail.mirai",`{"steps":[`+
        `{"name":"ok_step","method":"play.step","params":{"for":2}},`+
        `{"name":"bad_check","method":"play.check","params":{"conditions":[{"storage":"Probe_Score","field":"points","compare":"Equal","number":99}]}}]}`)

    // Default (include_step_results=false): passing steps omit result; failing step keeps full result.
    compact_text:string
    error,compact_text=probe_call(f,"play.scenario.run",strings.concatenate({
        `{"path":"`,folder,`","capture_on_fail":true}`},context.temp_allocator))
    testing.expectf(t,error.code==0,"%v",error)
    api_result_shape_expect(t,compact_text,Api_Play_Scenario_Result)
    parsed,parse_err:=json.parse(transmute([]u8)compact_text,parse_integers=true,allocator=context.temp_allocator)
    if !testing.expect_value(t,parse_err,json.Error.None) {return}
    scenarios:=parsed.(json.Object)["scenarios"].(json.Array)
    testing.expect(t,"evidence" not_in scenarios[0].(json.Object))
    evidence,there:=scenarios[1].(json.Object)["evidence"].(json.Object)
    if !testing.expect(t,there,compact_text) {return}
    testing.expect(t,evidence["tick"].(json.Integer)==2 && evidence["seconds"].(json.Float)>0)
    testing.expect(t,evidence["step_index"].(json.Integer)==1 &&
        evidence["step_name"].(json.String)=="bad_check" &&
        evidence["method"].(json.String)=="play.check")
    testing.expect_value(t,evidence["entities"].(json.Integer),3)
    testing.expect(t,"capture_path" not_in evidence)
    for key in ([]string{"problems","recent_events"}) {
        events:=evidence[key].(json.Array)
        if !testing.expect_value(t,len(events),1) {continue}
        e:=events[0].(json.Object)
        testing.expect(t,e["tick"].(json.Integer)==2 && e["code"].(json.String)=="probe.blocked" &&
            e["name"].(json.String)=="Hero",compact_text)
    }
    for row in ([]struct{key:string,pos:[3]f32}{
        {"player_position",{0,0,0}},{"camera_position",{1,2,3}},
    }) {
        testing.expect(t,row.key in evidence,compact_text)
        pos:[3]f32
        testing.expect_value(t,serial.text_decode(api_json_text(evidence[row.key]),&pos),"")
        testing.expect_value(t,pos,row.pos)
    }
    pass_ran:=scenarios[0].(json.Object)["ran"].(json.Array)
    testing.expect_value(t,len(pass_ran),2)
    for step_val in pass_ran {
        step_obj:=step_val.(json.Object)
        _,has_result:=step_obj["result"]
        testing.expectf(t,!has_result,"passing step must omit result by default: %v",step_obj)
    }
    fail_ran:=scenarios[1].(json.Object)["ran"].(json.Array)
    testing.expect_value(t,len(fail_ran),2)
    _,ok_has_result:=fail_ran[0].(json.Object)["result"]
    testing.expect(t,!ok_has_result,"passing step before failure omits result")
    fail_result,fail_has_obj:=fail_ran[1].(json.Object)["result"].(json.Object)
    testing.expectf(t,fail_has_obj && len(fail_result["results"].(json.Array))==1,"failing step keeps full result: %s",compact_text)

    // include_step_results=true: all steps include their full result and payload is larger.
    full_text:string
    error,full_text=probe_call(f,"play.scenario.run",strings.concatenate({`{"path":"`,folder,`","include_step_results":true}`},context.temp_allocator))
    testing.expectf(t,error.code==0,"%v",error)
    api_result_shape_expect(t,full_text,Api_Play_Scenario_Result)
    parsed,parse_err=json.parse(transmute([]u8)full_text,parse_integers=true,allocator=context.temp_allocator)
    if !testing.expect_value(t,parse_err,json.Error.None) {return}
    scenarios=parsed.(json.Object)["scenarios"].(json.Array)
    pass_ran=scenarios[0].(json.Object)["ran"].(json.Array)
    for step_val in pass_ran {
        _,has_obj:=step_val.(json.Object)["result"].(json.Object)
        testing.expectf(t,has_obj,"include_step_results=true keeps passing step result: %v",step_val)
    }
    testing.expectf(t,len(compact_text)<len(full_text),"compact (%d) should be smaller than full (%d)",len(compact_text),len(full_text))
}

@(test)
scenario_evidence_limits_active_problems_and_recent_events_independently :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    api_state(&f.s).step_frame=probe_frame
    error,_:=probe_call(f,"play.stop",`{}`)
    testing.expect_value(t,error.code,0)
    f.info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {
        w:=cast(^Probe_World)data
        if w.time.tick>=20 {return}
        log:=host.app_world_storage(cast(^host.App)app,data,core.Problems)
        code:[32]u8
        core.report(log,core.NONE,fmt.bprintf(code[:],"probe.%d",w.time.tick+1),"Stopped")
    }
    folder:=base.test_folder(t,"scenario-window")
    if folder=="" {return}
    path:=fmt.tprintf("%s/window.mirai",folder)
    for row in ([]struct {tick,count,first:int}{{20,16,5},{79,1,20},{80,0,0}}) {
        scenario:=strings.concatenate({
            `{"steps":[{"method":"play.step","params":{"for":`,fmt.tprint(row.tick),
            `}},{"method":"play.check","params":{"conditions":[{"no_problems":true}]}}]}`,
        },context.temp_allocator)
        if !testing.expect(t,os.write_entire_file(path,transmute([]u8)scenario)==nil) {return}
        params,_:=serial.text_encode(struct{path:string}{path},.Line,context.temp_allocator)
        err,text:=probe_call(f,"play.scenario.run",string(params))
        if !testing.expect_value(t,err.code,0) {return}
        api_result_shape_expect(t,text,Api_Play_Scenario_Result)
        result:Api_Play_Scenario_Result
        problem:=serial.text_decode(text,&result,context.temp_allocator)
        if !testing.expect_value(t,problem,"") {return}
        if !testing.expect_value(t,len(result.scenarios),1) {return}
        e:=result.scenarios[0].evidence
        testing.expect_value(t,e.tick,u64(row.tick))
        testing.expect_value(t,len(e.player_position),0)
        testing.expect(t,len(e.problems)==16 && e.problems[0].code=="probe.20")
        for event,i in e.problems {testing.expect_value(t,event.tick,u64(20-i))}
        testing.expect_value(t,len(e.recent_events),row.count)
        for event,i in e.recent_events {testing.expect_value(t,event.tick,u64(row.first+i))}
    }
}

// The hero becomes the body of the seat, in the document and in the game
// that plays, and the ticks of a step run without a window.
@(private="file")
probe_drive :: proc(f:^Probe) {
    worlds:=[2]^Probe_World{cast(^Probe_World)f.data,cast(^Probe_World)run_find(&f.s,0).world}
    for world in worlds {
        core.edit(&world.seats,f.seat).body=f.hero
        core.add(&world.moves,f.hero,input.Move_Input{})
        world.view=core.View{rotation=1,fov=90*math.RAD_PER_DEG,near=0.1,size={800,600}}
        core.settle(&f.info,world,nil)
    }
    history.edits_rebase(&f.edits,edited_world(&f.s))
    api_state(&f.s).step_frame=probe_frame
}

// With a game already playing, play.start says how it goes; when the document
// changed since it started, it starts again, and another owner's run stays.
// Once none plays, what needs a game asks for play.start.
@(test)
play_start_restarts_on_a_changed_document_and_without_a_game_calls_say_so :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    world:=run_find(&f.s,0).world
    error,text:=probe_call(f,"play.start",`{}`)
    testing.expect_value(t,error.code,0)
    says :: proc(text,field:string) -> bool {
        tight,_:=strings.remove_all(text," ",context.temp_allocator)
        return strings.contains(tight,field)
    }
    testing.expect(t,says(text,`"playing":true`),text)
    testing.expect(t,run_find(&f.s,0).world==world,"a game already playing is not started again")
    testing.expect(t,play_start(&f.s,false,7))
    other:=run_find(&f.s,7).world
    error,_=probe_call(f,"scene.write",`{"root":"Hero","entities":[{"name":"Renamed"}]}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,run_find(&f.s,0).world==world,"an edit alone does not touch the run")
    error,_=probe_call(f,"play.start",`{}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,run_find(&f.s,7).world==other,"the run of another owner stays")
    running:=run_ref(&f.s,run_find(&f.s,0))
    testing.expect_value(t,entity_name(running,f.hero),"Renamed")
    restarted:=run_find(&f.s,0).id
    error,_=probe_call(f,"play.start",`{}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,run_find(&f.s,0).id==restarted,"played again unchanged, it goes on")
    error,_=probe_call(f,"play.stop",`{}`)
    testing.expect_value(t,error.code,0)
    testing.expect(t,run_find(&f.s,0)==nil)
    changes:=[?]struct{method,params:string}{
        {"scene.inspect",`{"world":"Game"}`},
        {"play.player",`{}`},
        {"play.view",`{}`},
        {"play.ui",`{}`},
        {"play.audio",`{}`},
        {"play.events",`{"storage":"Probe_Ping_Events"}`},
        {"play.check",`{"conditions":[{"storage":"Probe_Score","field":"points","compare":"At_Least","number":7}]}`},
        {"play.step",`{"for":1}`},
        {"play.pause",`{}`},
        {"scene.write",`{"world":"Game","entities":[{"name":"Hero","delete":true}]}`},
    }
    for c in changes {
        error,_=probe_call(f,c.method,c.params)
        testing.expectf(t,error.code!=0 && strings.contains(error.message,"play.start"),"%s: %v",c.method,error)
    }
}

// The players play.start asks for are of that game: however often it is
// called, the Play menu keeps its own. A guest plays the game of its host,
// which play.start neither takes for a game of the document nor restarts.
@(test)
play_start_keeps_the_play_menu_and_the_game_of_a_guest :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    menu:=Play_Players{players=1,devices={1=.Gamepad_2}}
    f.s.play_players=&menu
    for params in ([]string{`{"players":2}`,`{"players":2}`,`{"players":3,"online":0,"ping_ms":90}`}) {
        error,_:=probe_call(f,"play.stop",`{}`)
        testing.expect_value(t,error.code,0)
        for _ in 0..<2 {
            error,_=probe_call(f,"play.start",params)
            testing.expect_value(t,error.code,0)
        }
        testing.expect(t,run_find(&f.s,0)!=nil && menu==Play_Players{players=1,devices={1=.Gamepad_2}},params)
    }
    f.s.providers={library=f.s.library_generation+1,plays=true,play={joined=proc(s:^Session) -> bool {return true}}}
    guest:=run_find(&f.s,0).world
    error,_:=probe_call(f,"scene.write",`{"root":"Hero","entities":[{"name":"Renamed"}]}`)
    testing.expect_value(t,error.code,0)
    for params in ([]string{`{}`,`{"players":2}`}) {
        error,_=probe_call(f,"play.start",params)
        testing.expect(t,error.code!=0 && strings.contains(error.message,"guest"),error.message)
        testing.expect(t,run_find(&f.s,0).world==guest && f.s.mode==.Play,"the game of the host goes on")
    }
}

// A game copies the world: what the API edits is the document, whatever the view shows.
@(test)
the_api_edits_the_document_while_a_game_plays :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    running:=run_ref(&f.s,run_find(&f.s,0))
    document:=edited_world(&f.s)
    error,_:=probe_call(f,"scene.write",`{"root":"Hero","entities":[{"name":"Renamed","position":[9,0,0]}]}`)
    testing.expect_value(t,error.code,0)
    hero:=api_entity(document,1)
    testing.expect_value(t,entity_name(document,hero),"Renamed")
    testing.expect_value(t,entity_name(running,f.hero),"Hero")
    testing.expect(t,f.edits.cursor==1 && history.edits_scene_state(&f.edits)!=f.document.written,"a step of the document, written when the game stops")
}

// editor.input refuses the events no frame takes before it runs one.
@(test)
editor_input_refuses_what_no_frame_takes :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    cases:=[?]struct{params,says:string}{
        {`{"events":[]}`,"1 to 256"},
        {`{"events":[{"keys":["Nope"]}]}`,"platform.Key"},
        {`{"events":[{"mouse_position":[1,2],"mouse_delta":[1,0]}]}`,"exclude each other"},
        {`{"events":[{"mouse_position":[1]}]}`,"x and y"},
        {`{"events":[{"repeat_keys":["B"]}]}`,"held in keys"},
        {`{"events":[{"text":"\u00e9"}]}`,"printable ASCII"},
    }
    for c in cases {
        error,_:=probe_call(f,"editor.input",c.params)
        testing.expectf(t,error.code==api.INVALID_PARAMS && strings.contains(error.message,c.says),"%s: %v",c.params,error)
    }
    f.s.headless,f.s.no_gpu=true,true
    error,_:=probe_call(f,"editor.input",`{"events":[{"keys":["W"]}]}`)
    testing.expect(t,error.code==api.SERVER_ERROR && strings.contains(error.message,"--no-gpu"))
    testing.expect_value(t,f.s.frame,u64(0))
}

// engine.step from given seconds starts the clock of the window there
// whatever frames ran before, with a game paused too: the renderer draws what
// moves by itself (waves) by it, so two builds show a view at the same time.
// Without them the clock goes on.
@(test)
engine_step_from_seconds_starts_the_clock_there_whatever_ran_before :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    viewport_init(&f.viewport);defer viewport_free(&f.viewport)
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    f.gui.ctx=&ctx
    defer delete(f.gui.draws)
    projects:Projects
    processes:Player_Processes
    thumbnails:Thumbnails
    importer_state:Importer
    kai_state:Kai
    play_history:Play_History
    panels:Project_Panels
    f.s.projects,f.s.processes,f.s.thumbnails,f.s.importer=&projects,&processes,&thumbnails,&importer_state
    f.s.kai,f.s.play_history,f.s.panels=&kai_state,&play_history,&panels
    f.editor.session=&f.s
    f.s.headless=true
    f.app.density,f.app.drawable=1,{1440,900}
    f.p.input.frame.window.size,f.p.input.frame.window.pixel_size,f.p.input.frame.window.density={1440,900},{1440,900},1
    f.info.loops[.Editor][.Input]=probe_editor_input
    f.info.loops[.Editor][.Frame]=probe_editor_frame
    f.info.loops[.Editor][.Ui]=probe_editor_ui
    error,_:=probe_call(f,"play.step",`{"for":2}`)
    if !testing.expect_value(t,error.code,0) {return}
    cases:=[?]struct{name,before,from:string,same:bool}{
        {"from zero",`{"frames":7}`,`{"frames":3,"seconds":0}`,true},
        {"from zero after more",`{"frames":19}`,`{"frames":3,"seconds":0}`,true},
        {"from 5 s",`{"frames":2}`,`{"frames":3,"seconds":5}`,true},
        {"going on",`{"frames":4}`,`{"frames":3}`,false},
    }
    for c in cases {
        times:[2]f64
        for &shown in times {
            if error,_=probe_call(f,"engine.step",c.before);!testing.expectf(t,error.code==0,"%s: %v",c.name,error) {return}
            if error,_=probe_call(f,"engine.step",c.from);!testing.expectf(t,error.code==0,"%s: %v",c.name,error) {return}
            shown=f.app.seconds
        }
        testing.expectf(t,(times[0]==times[1])==c.same,"%s: %v",c.name,times)
    }
    error,_=probe_call(f,"engine.step",`{"frames":3,"seconds":5}`)
    testing.expectf(t,error.code==0 && abs(f.app.seconds-(5+3*f64(HEADLESS_DT)))<1e-6,"three frames from 5 s end at %v",f.app.seconds)
    clock:=core.world_storage_of(run_ref(&f.s,run_find(&f.s,0)),core.Time)
    testing.expect(t,clock!=nil && clock.tick==2,"the paused game ran no tick of its own")
    error,_=probe_call(f,"engine.step",`{"seconds":-2}`)
    testing.expect_value(t,error.code,api.INVALID_PARAMS)
    // profile.capture records from its seconds however many frames settled it.
    if api.method_find(&api_state(&f.s).server,"profile.capture")==nil {profile_api_register(&f.s,api_state(&f.s))}
    // The recorder keeps its memory for as long as the application, which here has no end: it goes with the arena.
    arena:vmem.Arena
    if !testing.expect(t,vmem.arena_init_growing(&arena)==nil) {return}
    f.app.allocator=vmem.arena_allocator(&arena)
    defer {
        profiles_destroy(&f.s)
        f.app.profiler,f.app.counter.profile,f.app.load_profile.zones={},nil,nil
        f.app.allocator=context.allocator
        vmem.arena_destroy(&arena)
    }
    ends:[2]f64
    for &end in ends {
        if error,_=probe_call(f,"engine.step",`{"frames":5}`);!testing.expect_value(t,error.code,0) {return}
        if error,_=probe_call(f,"profile.capture",`{"frames":3,"seconds":5}`);!testing.expectf(t,error.code==0,"%v",error) {return}
        end=f.app.seconds
    }
    testing.expectf(t,ends[0]==ends[1] && ends[0]>=5+3*f64(HEADLESS_DT)-1e-6,"captures from 5 s end at %v",ends)
    error,_=probe_call(f,"profile.capture",`{"frames":3,"seconds":5,"advance":false}`)
    testing.expect(t,error.code==api.INVALID_PARAMS && strings.contains(error.message,"advance"),"without advance the frames run elsewhere")
}

@(private="file")
probe_editor_input :: proc(data,shared,editor,app:rawptr) {
    s:=(cast(^Probe_Editor)editor).session
    editor_begin(s,s.gui,s.viewport,s.selection,core.world_ref(data,(cast(^host.App)app).info),cast(^host.App)app)
}

@(private="file")
probe_editor_frame :: proc(data,shared,editor,app:rawptr) {
    s:=(cast(^Probe_Editor)editor).session
    editor_tools(s,s.gui,s.viewport,core.world_ref(data,(cast(^host.App)app).info))
}

@(private="file")
probe_editor_ui :: proc(data,shared,editor,app:rawptr) {
    s:=(cast(^Probe_Editor)editor).session
    g:=s.gui
    ctx:=g.ctx
    if !g.begun || ctx==nil {return}
    bar_h:=ui.metric(ctx,"bar_height")+toolbar_height(g)
    g.rects.bar={0,0,ctx.size.x,bar_h}
    g.rects.left={0,bar_h,320,max(ctx.size.y-bar_h,0)}
    if ui.box(ctx,{id=shell_id(g,"bar"),width=ui.fixed(g.rects.bar.w),height=ui.fixed(g.rects.bar.h),float={to=.Surface,offset={0,0},layer=ui.LAYER_BAR},block=true}) {}
    if ui.box(ctx,{id=shell_id(g,"left"),width=ui.fixed(g.rects.left.w),height=ui.fixed(g.rects.left.h),float={to=.Surface,offset={0,bar_h},layer=ui.LAYER_PANEL},block=true}) {}
    _=ui.frame_end(ctx)
    g.begun=false
}

// One batched editor.input call moves the viewport fly camera smoothly and
// deterministically: without a prior mouse_position it targets the viewport
// rather than the top bar, RMB+W flies from the first frame without firing
// editor shortcuts or opening a context menu, and flight-style delta turns work.
@(test)
editor_input_batch_flies_camera_smoothly_and_deterministically :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    play_stop(&f.s,force=true)
    viewport_init(&f.viewport);defer viewport_free(&f.viewport)
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    f.gui.ctx=&ctx
    defer delete(f.gui.draws)
    projects:Projects
    processes:Player_Processes
    thumbnails:Thumbnails
    importer_state:Importer
    kai_state:Kai
    play_history:Play_History
    panels:Project_Panels
    f.s.projects=&projects
    f.s.processes=&processes
    f.s.thumbnails=&thumbnails
    f.s.importer=&importer_state
    f.s.kai=&kai_state
    f.s.play_history=&play_history
    f.s.panels=&panels
    f.editor.session=&f.s
    f.s.headless=true
    f.app.density=1
    f.app.drawable={1440,900}
    f.p.input.frame.window.size={1440,900}
    f.p.input.frame.window.pixel_size={1440,900}
    f.p.input.frame.window.density=1
    f.info.loops[.Editor][.Input]=probe_editor_input
    f.info.loops[.Editor][.Frame]=probe_editor_frame
    f.info.loops[.Editor][.Ui]=probe_editor_ui
    // One warm-up frame lays out the top bar and left panel in ctx.previous.
    platform.input_inject(f.p,platform.Gamepad_Device_Event{connected=true})
    platform.input_inject(f.p,platform.Gamepad_Button_Event{button=.East,down=true})
    platform.input_inject(f.p,platform.Gamepad_Axis_Event{axis=.Right_Y,value=1})
    if !testing.expect_value(t,api_frames(&f.s,1,HEADLESS_DT),1) {return}
    testing.expect(t,.East in platform.input_frame(f.p).gamepads[0].pressed)
    testing.expect(t,ctx.input.pad=={} && ctx.input.scroll=={},"a controller cannot cancel or scroll the editor UI")
    testing.expect(t,f.gui.rects.bar.h>0 && !platform.input_frame(f.p).mouse_inside)

    // 1) Batched RMB + W without mouse_position on a fresh session flies all 10 frames.
    f.viewport.orbit={target={0,2,0},yaw=0,pitch=0,distance=5,fov=ORBIT_DEFAULT.fov}
    start_pos:=orbit_position(f.viewport.orbit)
    forward,_,_:=orbit_basis(f.viewport.orbit)
    dt:=f32(0.05)
    b:=strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b,`{{"dt":%g,"events":[`,dt)
    for i in 0..<10 {
        if i>0 {strings.write_byte(&b,',')}
        strings.write_string(&b,`{"mouse_buttons":["right"],"keys":["W"]}`)
    }
    strings.write_string(&b,`,{}]}`)
    err,_:=probe_call(f,"editor.input",strings.to_string(b))
    testing.expect_value(t,err.code,0)
    expected_pos:=start_pos+forward*(VIEW_FLY_SPEED*dt*10)
    testing.expectf(t,linalg.length(orbit_position(f.viewport.orbit)-expected_pos)<1e-3,
        "expected %v, got %v",expected_pos,orbit_position(f.viewport.orbit))
    testing.expect_value(t,f.viewport.capture,Capture.None)
    testing.expect_value(t,ctx.popup.count,0)

    // 2) RMB + W on frame 0 does not trigger W's Move shortcut or drop fly under a lending plugin tool.
    f.viewport.tool=.Scale
    tool_set(&f.s,"paint",true)
    tool_lend(&f.s,"paint")
    start_pos=orbit_position(f.viewport.orbit)
    strings.builder_reset(&b)
    fmt.sbprintf(&b,`{{"dt":%g,"events":[`,dt)
    for i in 0..<6 {
        if i>0 {strings.write_byte(&b,',')}
        if i==0 {
            strings.write_string(&b,`{"mouse_position":[900,450],"mouse_buttons":["right"],"keys":["W"]}`)
        } else {
            strings.write_string(&b,`{"mouse_buttons":["right"],"keys":["W"]}`)
        }
    }
    strings.write_string(&b,`,{}]}`)
    err,_=probe_call(f,"editor.input",strings.to_string(b))
    testing.expect_value(t,err.code,0)
    expected_pos=start_pos+forward*(VIEW_FLY_SPEED*dt*6)
    testing.expectf(t,linalg.length(orbit_position(f.viewport.orbit)-expected_pos)<1e-3,
        "lending tool fly expected %v, got %v",expected_pos,orbit_position(f.viewport.orbit))
    testing.expect_value(t,f.viewport.tool,Tool.Scale)
    testing.expect(t,!tool_aside(&f.s,"paint"))
    tool_leave(&f.s)

    // 3) Plain RMB click without movement still opens the viewport context menu;
    //    flight-style press + delta turn + W moves and turns deterministically.
    err,_=probe_call(f,"editor.input",`{"events":[{"mouse_position":[900,450],"mouse_buttons":["right"]},{}]}`)
    testing.expect_value(t,err.code,0)
    testing.expect(t,ctx.popup.count>0,"plain right-click still opens the viewport menu")
    ui.popup_close(&ctx)
    yaw_before:=f.viewport.orbit.yaw
    pos_before:=orbit_position(f.viewport.orbit)
    err,_=probe_call(f,"editor.input",`{"dt":0.05,"events":[{"mouse_position":[900,450],"mouse_buttons":["right"]},{"mouse_buttons":["right"],"keys":["W"],"mouse_delta":[10,0]},{"mouse_buttons":["right"],"keys":["W"],"mouse_delta":[10,0]},{}]}`)
    testing.expect_value(t,err.code,0)
    testing.expect(t,abs(f.viewport.orbit.yaw-(yaw_before-20*VIEW_LOOK_SPEED))<1e-4,"mouse_delta turns yaw")
    testing.expect(t,linalg.length(orbit_position(f.viewport.orbit)-pos_before)>1.0,"camera flew forward while turning")
    testing.expect_value(t,ctx.popup.count,0)
}

// The rows of a trace as JSON without spaces, separated by commas.
trace_rows_text :: proc(trace:^Api_Trace) -> string {
    text,_:=serial.text_encode(struct{rows:[]Api_Play_Trace_Row}{trace.rows[:]},.Line,context.temp_allocator)
    compact:=api.json_compact(string(text))
    return compact[len(`{"rows":[`):len(compact)-2]
}

@(test)
step_draw_requires_a_renderer_and_leaves_cpu_steps_available :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    api_state(&f.s).step_frame=probe_frame
    for params in ([]string{
        `{"for":2,"draw":true}`,
        `{"draw":true,"segments":[{"for":2}]}`,
        `{"segments":[{"for":2,"draw":true}]}`,
    }) {
        error,_:=probe_call(f,"play.step",params)
        testing.expectf(t,error.code==api.INVALID_PARAMS && strings.contains(error.message,"requires a GPU"),"%s: %v",params,error)
    }
    error,text:=probe_call(f,"play.step",`{"for":2,"draw":false}`)
    testing.expectf(t,error.code==0 && api.json_member(text,"ran")=="2" && api.json_member(text,"tick")=="2","%v %s",error,text)
}

@(test)
history_replays_requests_between_ticks_once_without_copying_on_inspection :: proc(t:^testing.T) {
    f:=probe_open(t,with_history=true);if f==nil {return}
    r:=run_find(&f.s,0)
    running:=cast(^Probe_World)r.world
    testing.expect(t,probe_steps(f,4))
    error,text:=probe_call(f,"play.push",`{"storage":"Probe_Pings","items":[{"amount":9}]}`)
    testing.expectf(t,error.code==0,"%s %v",text,error)
    testing.expect(t,probe_steps(f,3))
    testing.expect_value(t,running.score.points,16)
    testing.expect_value(t,r.history.count,2)
    core.world_storage_of(run_ref(&f.s,r),Probe_Pings)
    testing.expect(t,probe_steps(f,1))
    testing.expect_value(t,r.history.count,2)
    error,text=probe_call(f,"play.history",`{"trace":{"storage":"Probe_Score","fields":["points"]},"verify":true}`)
    testing.expectf(t,error.code==0 && strings.contains(api.json_compact(text),`{"tick":5,"values":[14]}`) && strings.contains(api.json_compact(text),`{"tick":8,"values":[17]}`),"%s %v",text,error)
    testing.expect_value(t,running.score.points,17)
}

@(test)
scenarios_leave_the_scene_bytes_and_history_alone :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    s:=&f.s
    api_state(s).step_frame=probe_frame
    probe_call(f,"play.stop","{}")
    root:=base.test_folder(t,"scenario-scene")
    if root=="" {return}
    s.assets_root=fmt.tprintf("%s/assets",root)
    os.make_directory_all(s.assets_root)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=s.assets_root,capacity=8})) {return}
    defer host.assets_destroy(&assets)
    f.app.assets=&assets
    defer f.app.assets=nil
    defer host.app_content_destroy(&f.app)
    if !testing.expect_value(t,test_document_write(s,"main.scene"),Document_Error.None) {return}
    file:=document_file(s.document)
    before,read:=os.read_entire_file(file,context.temp_allocator)
    if !testing.expect(t,read==nil && len(before)>0) {return}
    path:=fmt.tprintf("%s/play.mirai",root)
    // A prepare step can resolve authored component values from the assets it loads.
    prepare :: proc(data,shared,editor,app:rawptr) {
        world:=cast(^Probe_World)data
        core.edit_at(&world.transforms,0).position.x=42 if world.time.playing else 7
    }
    f.info.steps=[]core.Step_Info{{prepare=true,call=prepare}}
    f.info.order[.Game][.Fixed]=[]i32{0}
    scenario:=`{"scene":"main.scene","steps":[
        {"method":"play.step","params":{"for":2}},
        {"method":"play.check","params":{"conditions":[
            {"entity":"Hero","field":"Transform.position.x","compare":"Equal","value":42}
        ]}}
    ]}`
    if !testing.expect(t,os.write_entire_file(path,scenario)==nil) {return}
    for rollback in ([]bool{false,true}) {
        err,result:=probe_call(f,"play.scenario.run",fmt.tprintf(
            `{{"path":%s,"rollback":%v}}`,serial.text_quote(path),rollback))
        testing.expect(t,err.code==0 && api.json_member(result,"passed")=="true",result)
        world:=cast(^Probe_World)f.data
        testing.expect_value(t,core.at(&world.transforms,0).position.x,f32(1))
        after,read_error:=os.read_entire_file(file,context.temp_allocator)
        testing.expect(t,read_error==nil && slice.equal(before,after),"Play rewrote main.scene")
        testing.expect_value(t,len(f.edits.steps),0)
    }
}

@(test)
scenario_batches_release_each_world_and_restart_at_tick_zero :: proc(t:^testing.T) {
    f:=probe_open(t,with_history=true);if f==nil {return}
    api_state(&f.s).step_frame=probe_frame
    probe_call(f,"play.stop","{}")
    folder:=base.test_folder(t,"scenario-batch")
    if folder=="" {return}
    for i in 0..<6 {
        path:=fmt.tprintf("%s/%d.mirai",folder,i)
        text:=fmt.tprintf(`{{"steps":[{{"method":"play.step","params":{{"for":2}}}},
            {{"method":"play.check","params":{{"conditions":[{{"storage":"Probe_Score",
            "field":"points","compare":"Equal","value":%d}}]}}}}]}}`,i==3?99:2)
        if !testing.expect(t,os.write_entire_file(path,transmute([]u8)text)==nil) {return}
        err,result:=probe_call(f,"play.scenario.run",fmt.tprintf(`{{"path":%s}}`,serial.text_quote(path)))
        testing.expect_value(t,err.code,0)
        testing.expect(t,api.json_member(result,"passed")==(i==3?"false":"true"),result)
        testing.expect(t,!running(&f.s) && f.s.replay.world==nil && f.s.mode==.Edit)
    }
    err,result:=probe_call(f,"play.scenario.run",fmt.tprintf(`{{"path":%s}}`,serial.text_quote(folder)))
    testing.expect_value(t,err.code,0)
    testing.expect(t,api.json_member(result,"total")=="6" && api.json_member(result,"failed")=="1",result)
    testing.expect(t,!running(&f.s) && f.s.replay.world==nil)
}

@(test)
network_scenarios_step_all_peers_and_drive_and_check_only_the_selected_player :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    probe_drive(f)
    probe_call(f,"play.stop","{}")
    folder:=base.test_folder(t,"scenario-peers")
    path:=fmt.tprintf("%s/peers.mirai",folder)
    run :: proc(t:^testing.T,f:^Probe,path,steps:string,rollback:=false) -> string {
        text:=fmt.tprintf(`{{"network":{{"clients":2,"latency_ms":35}},"steps":[%s]}}`,steps)
        testing.expect(t,os.write_entire_file(path,transmute([]u8)text)==nil)
        err,result:=probe_call(f,"play.scenario.run",fmt.tprintf(
            `{{"path":%s,"rollback":%v}}`,serial.text_quote(path),rollback))
        testing.expect_value(t,err.code,0)
        testing.expect(t,!running(&f.s) && !api_state(&f.s).network_scenario && f.s.mode==.Edit)
        return result
    }
    step :: `{"method":"play.step","params":{"player":2,"for":1}}`
    result:=run(t,f,path,step)
    testing.expect(t,strings.contains(result,"multiplayer"),result)
    // The provider owns transport. The real Play loop advances all three independent worlds.
    for &storage in f.info.storages {
        if storage.type==Probe_Link {storage.name="Session_Request"}
    }
    p:=providers(&f.s)
    p.plays=true
    p.play.start=proc(s:^Session,players,online,ping:int) -> (bool,string) {
        return false,"the interactive player launcher must not run"
    }
    p.play.turn=proc(s:^Session,r:^Run,online,ping:int) -> string {
        if r.owner==0 || online!=2 || ping!=70 {return "wrong network settings"}
        if (cast(^Probe_World)r.world).local.count!=1 {return "missing listen player"}
        for i in 1..=online {
            client:=run_create(s,r.owner,i,1)
            if client==nil {return "client not created"}
            (cast(^Probe_World)client.world).link.open.other=i
        }
        return ""
    }
    result=run(t,f,path,step,true)
    testing.expect(t,strings.contains(result,"standalone"),result)
    result=run(t,f,path,`{"method":"play.step","params":{"player":3,"for":1}}`)
    testing.expect(t,strings.contains(result,"steps[0].params.player"),result)
    steps :: `{"method":"play.step","params":{"player":2,"for":8,"until":[{"storage":"Probe_Score","field":"points","compare":"Equal","number":2}]}},
        {"method":"play.step","params":{"player":1,"for":10,"drive":{"entity":"Foe","within":0.5,"move":"move"}}},
        {"method":"play.check","params":{"player":1,"conditions":[{"entity":"Hero","field":"world_position.0","compare":"Equal","number":5}]}},
        {"method":"play.check","params":{"player":2,"conditions":[{"entity":"Hero","field":"world_position.0","compare":"Equal","number":1}]}},
        {"method":"play.check","params":{"player":0,"conditions":[{"storage":"Probe_Score","field":"points","compare":"Equal","number":6}]}}`
    result=run(t,f,path,steps)
    testing.expect(t,api.json_member(result,"passed")=="true",result)
    result=run(t,f,path,steps+`,{"method":"play.check","params":{"player":2,"conditions":[{"storage":"Probe_Score","field":"points","compare":"Equal","number":9}]}}`)
    testing.expect(t,strings.contains(result,"player 2") && strings.contains(result,"got 6"),result)
    f.info.loops[.Game][.Fixed]=proc(data,shared,editor,app:rawptr) {
        w:=cast(^Probe_World)data
        link:=w.link.open
        if link.stepped && (link.other==0 && link.jitter==0 && link.loss==0 ||
           link.other!=0 && link.jitter==0.008 && link.loss==0.015) {w.score.points+=1}
        if w.link.open.jitter==0.01 && w.link.open.loss==0.025 && w.link.open.other==2 {
            core.report(host.app_world_storage(cast(^host.App)app,data,core.Problems),
                core.NONE,"probe.link","impaired client")
        }
    }
    text:=`{"network":{"clients":2,"latency_ms":35,"loss_percent":2.5,"jitter_ms":10},
        "steps":[{"method":"play.step","params":{"for":3}},
        {"method":"play.check","params":{"conditions":[{"no_problems":true}]}},
        {"method":"play.check","params":{"player":2,"conditions":[{"no_problems":true}]}}]}`
    if !testing.expect(t,os.write_entire_file(path,transmute([]u8)text)==nil) {return}
    err,answer:=probe_call(f,"play.scenario.run",fmt.tprintf(`{{"path":%s}}`,serial.text_quote(path)))
    testing.expect_value(t,err.code,0)
    report:Api_Play_Scenario_Result
    if !testing.expect_value(t,serial.text_decode(answer,&report,context.temp_allocator),"") {return}
    if !testing.expect_value(t,len(report.scenarios),1) {return}
    failed:=report.scenarios[0]
    testing.expect(t,strings.contains(failed.failure,"player 2"),answer)
    testing.expect(t,len(failed.evidence.recent_events)>0 &&
        failed.evidence.recent_events[0].code=="probe.link",answer)
    text=`{"network":{"clients":2,"latency_ms":35,"loss_percent":1.5,"jitter_ms":8},
        "steps":[{"method":"play.step","params":{"for":180}},
        {"method":"play.check","params":{"player":0,"conditions":[{"storage":"Probe_Score","field":"points","value":180}]}},
        {"method":"play.check","params":{"player":2,"conditions":[{"storage":"Probe_Score","field":"points","value":180}]}}]}`
    if !testing.expect(t,os.write_entire_file(path,transmute([]u8)text)==nil) {return}
    err,answer=probe_call(f,"play.scenario.run",fmt.tprintf(`{{"path":%s}}`,serial.text_quote(path)))
    testing.expect_value(t,err.code,0)
    testing.expect(t,api.json_member(answer,"passed")=="true",answer)
}

@(test)
play_preset_changes_the_run_without_writing_the_document :: proc(t:^testing.T) {
    f:=probe_open(t);if f==nil {return}
    document:=cast(^Probe_World)f.data
    before:=document.graphics
    for quality in ([]erender.Graphics_Quality{.Low,.Medium,.High,.Ultra}) {
        err,result:=probe_call(f,"play.preset",fmt.tprintf(`{{"preset":"%v"}}`,quality))
        testing.expectf(t,err.code==0,"%v",err)
        testing.expect_value(t,api.json_member(result,"preset"),fmt.tprintf(`"%v"`,quality))
        running:=cast(^Probe_World)run_find(&f.s,0).world
        testing.expect_value(t,erender.graphics_quality_of(running.graphics),quality)
        testing.expect(t,document.graphics==before)
    }
    err,_:=probe_call(f,"play.preset",`{"preset":"Custom"}`)
    testing.expect_value(t,err.code,api.INVALID_PARAMS)
}
