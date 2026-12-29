package multiplayer

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:mem"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import input "mirai:engine/input"
import "mirai:engine/scene"
import "mirai:engine/render"
import "mirai:engine/audio"
import "mirai:host"
import wire "mirai:net"
import "mirai:transport"
import phys "plugins:physics/runtime"
import "mirai:std/base"

@(private="file") LEVEL_A :: base.Asset_Id{0xa,1}
@(private="file") LEVEL_B :: base.Asset_Id{0xb,1}
@(private="file") LEAD :: 8 // ticks the client runs ahead of the server

@(test)
status_lists_escaped_problems_and_the_headless_log_reports_each_code_once :: proc(t:^testing.T) {
    reader,writer,err:=os.pipe()
    if !testing.expect(t,err==nil) {return}
    defer os.close(reader)
    problems:core.Problems
    s:=new(Net_Session)
    defer free(s)
    s.status_file=writer
    core.report(&problems,core.NONE,"net.scene","a\\b\r\nend\t%v",5)
    info:core.World_Info
    status_write(s,{info=&info},0,0,&problems)
    problems_log(writer,&s.told,&problems)
    core.report(&problems,core.NONE,"net.scene","repeated")
    core.report(&problems,1,"net.scene","another entity")
    core.report(&problems,2,"net.new","new problem")
    problems_log(writer,&s.told,&problems)
    problems_log(writer,&s.told,&problems)
    os.close(writer)
    buffer:[2048]u8
    n,_:=os.read(reader,buffer[:])
    output:=string(buffer[:n])
    line :: `problem net.scene a\\b\r\nend\t5`+"\n"
    testing.expect(t,strings.contains(output," problems=1 "))
    testing.expect(t,strings.has_suffix(output,line+"end\n"+line+"problem net.new new problem\n"),output)
}

// A server (0) and a client (1) of worlds the generator would make: the
// messages of the session in the protocol, replicated seats, the scene of
// each and what its loads would do.
@(private="file")
Pair :: struct {
    info:core.World_Info,
    worlds:[2]Net_Test_World,
    shares:[2]Net_Test_Shared,
    apps:[2]host.App,
    sessions:[2]Net_Session,
    problems:[2]core.Problems,
    network:transport.Sim_Network,
    bindings:input.Input_Map,
    now:f64,
    tick:u64,
}

// A message of 6 KB, 4 KB of it an array of bytes, from a client: more than a datagram carries.
@(private="file")
Net_Test_Big :: struct {values:[511]u32,count:u32,bytes:[4096]u8}

// A message of the server about an entity: the level its Net_Test_Value has from the tick it is sent in.
@(private="file")
Net_Test_Said :: struct {level:f32}

// game adds an owner request, a large client message and a server broadcast.
@(private="file")
pair_init :: proc(t:^testing.T,p:^Pair,server_scene,client_scene:base.Asset_Id,follows:=true,game:=false) -> bool {
    p.info=net_test_info(t,follows=follows) or_return
    if game {
        messages:=make([]core.Message_Info,len(p.info.messages)+3)
        copy(messages,p.info.messages)
        messages[len(messages)-3]={name="Net_Test_Late",type=Net_Test_Late,info=type_info_of(Net_Test_Late),from=.Owner,reliable=true}
        messages[len(messages)-2]={name="Net_Test_Big",library="multiplayer",type=Net_Test_Big,info=type_info_of(Net_Test_Big),from=.Client,reliable=true}
        messages[len(messages)-1]={name="Net_Test_Said",library="multiplayer",type=Net_Test_Said,info=type_info_of(Net_Test_Said),from=.Server,reliable=true}
        delete(p.info.messages)
        p.info.messages=messages
    }
    for &world,index in p.worlds {
        net_test_init(&world,&p.info)
        p.shares[index].info=&p.info
        p.apps[index]={info=&p.info,allocator=context.allocator,tick_dt=1.0/60,shared=&p.shares[index]}
        net_test_physics(&world,&p.shares[index],&p.apps[index])
        world.root={scene=index==0?server_scene:client_scene,changes=1}
    }
    if !testing.expect(t,transport.sim_init(&p.network,2,31)) {return false}
    for &session,index in p.sessions {
        if !testing.expect(t,net_test_session(&session,&p.worlds[index],&p.info,&p.apps[index],&p.network,index,index==0?.Server:.Client)) {return false}
        if !testing.expect_value(t,session.follows,follows) {return false}
        session.problems=&p.problems[index]
        p.shares[index].session=&session
    }
    p.worlds[1].identity.secret={42,0}
    return testing.expect_value(t,wire.host_connect(&p.sessions[1].host,transport.address_memory(0)),wire.Error.None)
}

@(private="file")
pair_destroy :: proc(p:^Pair) {
    for &session in p.sessions {session_destroy(&session);delete(session.reason_text)}
    transport.sim_destroy(&p.network)
    for &world in p.worlds {core.world_destroy(&p.info,.World,&world)}
    for &app in p.apps {host.app_world_scratch_free(&app);delete(app.worlds)}
    for &share in p.shares {phys.collider_meshes_free(&share.colliders)}
    delete(p.info.messages)
    test_info_destroy(&p.info)
}

// A frame of both ends as the loop runs it: what arrived, the seats of the
// server and, unless paused, a tick each.
@(private="file")
pair_frame :: proc(p:^Pair,ticks:=true,reconcile:=false) {
    p.now+=1.0/60
    p.network.now=p.now
    for &session in p.sessions {
        if session.host_ready {wire.host_update(&session.host,p.now)}
    }
    server,client:=&p.worlds[0],&p.worlds[1]
    refs:=[2]core.World_Ref{core.world_ref(server,&p.info),core.world_ref(client,&p.info)}
    for &session,index in p.sessions {
        session.now=p.now
        world_follow(&session,refs[index])
    }
    server_commands(&p.sessions[0],refs[0],p.apps[0].assets,wire.host_poll(&p.sessions[0].host),&server.remote)
    if p.sessions[1].host_ready {
        client_commands(&p.sessions[1],refs[1],p.apps[1].assets,p.apps[1].allocator,wire.host_poll(&p.sessions[1].host))
        if reconcile {client_reconcile(&p.sessions[1],refs[1],&p.apps[1],1.0/60)}
        if !p.sessions[1].ended {client_clock(&p.sessions[1],refs[1],&p.apps[1])}
        core.clock_requests(&client.clock_requests,&client.clock,core.ref(&client.network),&p.problems[1])
    }
    net_seats({entities=&server.entities},&server.seats,&server.nets,&server.players,&server.seat_runtime,&server.absents,&server.disabled,&server.objects,&server.transforms,nil,core.read(&server.links),core.read(&server.remotes),
        core.ref(&p.bindings),core.ref(&server.seat_state),core.ref(&server.remote),core.ref(&server.network),core.ref(&p.sessions[0]),{},server.time)
    core.settle(&p.info,server,nil)
    if ticks {
        p.tick+=1
        server.time.tick=p.tick
        net_test_fixed(server,&p.shares[0],nil,&p.apps[0])
        if p.sessions[1].host_ready && !p.sessions[1].ended {
            client.time.tick=p.tick+LEAD
            net_test_fixed(client,&p.shares[1],nil,&p.apps[1])
        }
    }
    server_world_update(&p.sessions[0])
    server_clock(&p.sessions[0],refs[0],false)
    for &session in p.sessions {
        if session.host_ready {wire.host_update(&session.host,p.now)}
    }
}

// An entity of the scene that replicates to every connection.
@(private="file")
pair_thing :: proc(w:^Net_Test_World,info:^core.World_Info,id:base.Entity_Id,replicated:bool) -> core.Entity {
    e:=core.create(&w.entities)
    core.add(&w.identities,e,core.Id{id})
    core.add(&w.transforms,e,core.Transform{position={f32(id),0,0},rotation=1,scale={1,1,1}})
    if replicated {core.add(&w.objects,e,net_test_replicate(audience=.Always))}
    core.settle(info,w,nil)
    return e
}

// What a load of the scene does to the world of an end: a World of its own
// with the scene, the run and the entities kept from the world it replaces
// (scene.load_end), and then the one in the other's place.
@(private="file")
pair_load :: proc(p:^Pair,index:int,id:base.Asset_Id,thing:base.Entity_Id) {
    w:=&p.worlds[index]
    loaded:=new(Net_Test_World)
    defer free(loaded)
    net_test_init(loaded,&p.info)
    defer core.world_destroy(&p.info,.World,loaded)
    pair_thing(loaded,&p.info,thing,index==0)
    to,from:=core.world_ref(loaded,&p.info),core.world_ref(w,&p.info)
    core.world_run_copy(to,from)
    kept:=make([dynamic]core.Entity,context.temp_allocator)
    if index==0 {append(&kept,..w.seats.entities[:])}
    if len(kept)>0 {core.world_union(to,from,core.NONE,nil,kept[:])}
    core.settle(&p.info,loaded,nil)
    loaded.root={scene=id,changes=w.root.changes+1}
    core.world_swap(&p.info,w,loaded)
}

// The entities of a world the network links to objects.
@(private="file")
linked :: proc(w:^Net_Test_World) -> int {return core.count(&w.links)}

@(test)
joining_while_either_scene_loads_waits_for_both_worlds :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    for first in 0..<2 {
        p:=new(Pair)
        defer free(p)
        if !pair_init(t,p,{},{}) {return}
        defer pair_destroy(p)
        for &w in p.worlds {w.loading={phase=.Reading,scene=LEVEL_A}}
        for _ in 0..<30 {pair_frame(p)}
        c:=&p.sessions[1].client
        testing.expect(t,p.sessions[1].status==.Connected && !c.heard && !c.answered)
        pair_load(p,first,LEVEL_A,11)
        p.worlds[first].loading={}
        p.worlds[1-first].loading.phase=.Warming
        for _ in 0..<30 {pair_frame(p)}
        testing.expect(t,c.heard==(first==0) && !c.answered)
        testing.expect_value(t,len(p.worlds[1].scene_requests.queue.items),0)
        pair_load(p,1-first,LEVEL_A,11)
        p.worlds[1-first].loading={}
        for _ in 0..<30 {pair_frame(p)}
        testing.expect(t,c.answered && linked(&p.worlds[1])>0)
        for &problems in p.problems {testing.expect_value(t,problems.count,0)}
        // Only a local replacement after the handshake violates the server's choice.
        pair_load(p,1,LEVEL_B,12)
        pair_frame(p)
        testing.expect(t,core.problem_find(&p.problems[1],core.NONE,"net.scene")!=nil)
    }
}

// The scene of the server replaces its world while a client is connected: the
// connection and its replicated seat stay, nothing of the old world names an
// entity of the new one, the client loads the scene, and only once it says so
// does the new world reach it.
@(test)
a_scene_change_keeps_the_players_and_replicates_the_new_world_once_the_client_loaded_it :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    pair_thing(server,&p.info,1,true)
    adopted:=pair_thing(client,&p.info,1,false)
    for _ in 0..<60 {pair_frame(p)}
    if !testing.expect(t,p.sessions[1].client.answered,"a client already in the scene of its server says so") {return}
    connection:Connection
    for &peer in p.sessions[0].server.peers {if peer.connection!=0 {connection=peer.connection}}
    testing.expect_value(t,own_connection(core.ref(&p.sessions[1])),connection)
    testing.expect(t,core.has(&client.links,adopted),"the replica takes the entity of the scene with its Id")
    if !testing.expect_value(t,core.count(&server.seats),1) {return}
    testing.expect_value(t,core.at(&server.nets,0).player,player_id({42,0}))
    // Net_Seat stays on the server: on the client the replica of the seat is its one seat of this
    // machine, slot 0.
    mirrored,own:=false,0
    for row in 0..<core.count(&client.seats) {
        value:=core.at(&client.seats,row)
        if !input.seat_local(value) || value.slot!=0 {continue}
        own+=1
        mirrored ||= core.has(&client.links,core.entity_at(&client.seats,row))
    }
    testing.expect(t,mirrored && own==1,"the seat of the player reaches the client as its one seat of this machine, without its id")

    pair_load(p,0,LEVEL_B,2)
    // The client is still loading: the new world does not reach it.
    for _ in 0..<20 {pair_frame(p)}
    testing.expect_value(t,len(client.scene_requests.queue.items),1)
    testing.expect_value(t,linked(client),0)
    testing.expect_value(t,core.count(&server.seats),1)
    testing.expect_value(t,core.at(&server.nets,0).connection,connection)
    testing.expect_value(t,len(server.remote.entries),1)
    for &slot in p.sessions[0].server.objects {
        if slot.object!=0 {testing.expect(t,slot.entity==core.NONE || core.has(&server.objects,slot.entity),"no object of the old world names an entity of the new one")}
    }

    core.queue_clear(&client.scene_requests.queue)
    pair_load(p,1,LEVEL_B,2)
    for _ in 0..<60 {pair_frame(p)}
    testing.expect(t,p.sessions[1].client.answered)
    thing:=core.entity_of(&client.entities,2)
    testing.expect(t,thing!=core.NONE && core.has(&client.links,thing),"the new world reaches the client, on the entities of its scene")
    testing.expect_value(t,linked(client),2)

    // Reloading the same asset still replaces the world. An in-flight request has
    // left the queue, but the old matching root must not acknowledge the new world.
    pair_load(p,0,LEVEL_B,3)
    for _ in 0..<20 {pair_frame(p)}
    testing.expect_value(t,len(client.scene_requests.queue.items),1)
    core.queue_clear(&client.scene_requests.queue)
    client.loading={phase=.Reading,scene=LEVEL_B}
    for _ in 0..<20 {pair_frame(p)}
    testing.expect(t,!p.sessions[1].client.answered && len(client.scene_requests.queue.items)==0)
    pair_load(p,1,LEVEL_B,3)
    client.loading={}
    for _ in 0..<30 {pair_frame(p)}
    testing.expect(t,p.sessions[1].client.answered && core.has(&client.links,core.entity_of(&client.entities,3)))
    testing.expect_value(t,p.problems[0].count,0)
    testing.expect_value(t,p.problems[1].count,0)
}

// The players of a server that plays too, two on a split screen, are players to a
// client, by the seat of their body, also in the scene that comes after. A seat a save
// brought of a player of another end keeps the name it had.
@(test)
a_client_reads_the_name_of_its_host_through_its_body :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    base.text_set(p.sessions[0].wanted.guest_name[:],"Ada")
    base.text_set(p.sessions[1].wanted.guest_name[:],"Kim")
    saved:=core.create(&server.entities)
    core.add(&server.seats,saved,input.Seat{})
    core.add(&server.nets,saved,Net_Seat{player=7})
    core.add(&server.players,saved,Seat_Player{name={0='S'}})
    seats:[2]core.Entity
    for &seat,slot in seats {
        seat=core.create(&server.entities)
        core.add(&server.seats,seat,input.Seat{slot=u8(slot)})
    }
    core.settle(&p.info,server,nil)
    for _ in 0..<2 {pair_frame(p)} // the saved seat goes off
    for level,change in ([2]base.Asset_Id{LEVEL_A,LEVEL_B}) {
        if change>0 {
            pair_load(p,0,level,30)
            for _ in 0..<20 {pair_frame(p)}
            core.queue_clear(&client.scene_requests.queue)
            pair_load(p,1,level,30)
        }
        // As input_seats leaves it.
        server.seat_state.local_count=len(seats)
        for slot in 0..<len(seats) {
            seat:=input.local_seat(&server.seats,slot)
            body:=pair_thing(server,&p.info,base.Entity_Id(10*(change+1)+slot),true)
            core.edit(&server.seats,seat).body=body
        }
        for _ in 0..<60 {pair_frame(p)}
        client_seats({entities=&client.entities},&client.seats,core.read(&client.links),core.read(&client.remotes))
        core.settle(&p.info,client,nil)
        for slot in 0..<len(seats) {
            body:=core.entity_of(&client.entities,base.Entity_Id(10*(change+1)+slot))
            seat:=input.seat_of(core.ref(&client.seat_state),body)
            player,known:=core.get(&client.players,seat)
            testing.expectf(t,known && base.text_get(player.name[:])=="Ada" && !player.away,"scene %d, slot %d: body %v, seat %v, %s",change,slot,body,seat,base.text_get(player.name[:]))
            testing.expect(t,!input.seat_local(core.get(&client.seats,seat) or_else {}),"it plays at another end")
            testing.expect(t,!core.has(&server.nets,input.local_seat(&server.seats,slot)))
        }
        own:=input.local_seat(&client.seats,0)
        player,_:=core.get(&client.players,own)
        testing.expect_value(t,base.text_get(player.name[:]),"Kim")
        for e,row in server.nets.entities {
            if server.nets.values[row].player!=7 {continue}
            kept:=(^Seat_Player)(core.raw_find(core.raw(&server.players),type_info_of(Seat_Player),e))
            testing.expect(t,kept!=nil && kept.away && base.text_get(kept.name[:])=="S")
        }
    }
}

// A client that cannot load the scene of its server leaves, saying which scene
// it lacked and that it needs the assets of its server.
@(test)
a_client_without_the_scene_of_its_server_leaves_saying_so :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_B,LEVEL_A) {return}
    defer pair_destroy(p)
    client:=&p.worlds[1]
    asked:=false
    for _ in 0..<60 {
        pair_frame(p)
        if r:=client.scene_requests.queue.items;len(r)>0 {
            asked=r[0].scene==LEVEL_B
            core.queue_clear(&client.scene_requests.queue)
            core.push(&client.scene_results.queue,scene.Scene_Result{scene=LEVEL_B,error=.Not_Found})
        }
        if p.sessions[1].ended {break}
    }
    testing.expect(t,asked,"a client in another scene asks for that of its server")
    s:=&p.sessions[1]
    testing.expect(t,s.ended && s.reason==.Scene_Missing)
    testing.expect(t,strings.contains(s.reason_text,"000000000000000b") && strings.contains(s.reason_text,"assets of its server"),s.reason_text)
    left:=false
    for _ in 0..<30 {
        pair_frame(p,false)
        for event in net_test_arrived(&p.sessions[0]) {left ||= event.kind==.Disconnected && event.reason==.Scene_Missing}
    }
    testing.expect(t,left,"the server hears why")
}

// The server pauses and scales the time of the session: the clients follow it,
// and the tick a client estimates of the server stands still while it pauses.
@(test)
a_client_follows_the_pause_and_the_time_scale_of_its_server :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,{},{}) {return}
    defer pair_destroy(p)
    for _ in 0..<60 {pair_frame(p)}
    client:=&p.worlds[1]
    if !testing.expect(t,wire.clock_state(&p.sessions[1].host).synced) {return}
    p.worlds[0].clock.paused=true
    for _ in 0..<10 {pair_frame(p,false)}
    testing.expect(t,client.clock.paused,"the client pauses with its server")
    estimated:=wire.clock_state(&p.sessions[1].host).server
    for _ in 0..<60 {pair_frame(p,false)}
    testing.expectf(t,wire.clock_state(&p.sessions[1].host).server<=estimated+1,"the server stands at its tick: estimated %v, then %v",estimated,wire.clock_state(&p.sessions[1].host).server)
    p.worlds[0].clock={scale=0.5}
    for _ in 0..<10 {pair_frame(p)}
    testing.expect(t,!client.clock.paused && client.clock.scale==0.5)
    // A client asking for its own clock is refused.
    requests:core.Clock_Requests
    defer delete(requests.queue.items)
    core.pause(&requests)
    core.clock_requests(&requests,&client.clock,core.ref(&client.network),&p.problems[1])
    testing.expect(t,!client.clock.paused && p.problems[1].count==1)
}

// Who arrives and who leaves, and the messages that arrive, reach the fixed
// functions in the first tick after them, once, however many frames go
// without a tick; a tick run again has those it had.
@(test)
the_connections_and_the_messages_that_arrive_reach_the_first_tick_after_them :: proc(t:^testing.T) {
    info,described:=net_test_info(t)
    if !described {return}
    defer test_info_destroy(&info)
    world:Net_Test_World
    net_test_init(&world,&info)
    defer core.world_destroy(&info,.World,&world)
    app:=host.App{info=&info,allocator=context.allocator,tick_dt=1.0/60}
    s:Net_Session
    // One message of the game, as protocol_build leaves it.
    received:[1]Pending_Messages
    s.received=received[:]
    defer {delete(s.arrived);delete(received[0].blocks)}
    ref:=core.world_ref(&world,&info)
    // The connection events a reader of each tick gets, and the messages the tick has.
    seen:u64
    arrived:[]Connection_Event
    tick :: proc(ref:core.World_Ref,app:^host.App,s:^Net_Session,w:^Net_Test_World,seen:^u64,arrived:^[]Connection_Event) -> [2]int {
        net_tick_head(ref,app,s,&w.remote,&w.connections,&w.messages,nil)
        arrived^,_=core.log_since(w.connections.log,seen)
        return {len(arrived^),len(core.inbox(&w.messages,0,u32).items)}
    }
    // As event_deliver leaves it.
    message :: proc(s:^Net_Session,value:u32) {
        p:=&s.received[0]
        if resize(&p.blocks,((p.count+1)*size_of(core.Message(u32))+15)/16)!=nil {return}
        ([^]core.Message(u32))(raw_data(p.blocks))[p.count]={value=value,sender=4}
        p.count+=1
        p.size=p.count*size_of(core.Message(u32))
    }
    append(&s.arrived,Connection_Event{kind=.Connected,connection=1})
    message(&s,10)
    testing.expect_value(t,tick(ref,&app,&s,&world,&seen,&arrived),[2]int{1,1})
    testing.expect_value(t,tick(ref,&app,&s,&world,&seen,&arrived),[2]int{0,0})
    // Two frames without a tick.
    append(&s.arrived,Connection_Event{kind=.Connected,connection=2})
    message(&s,11)
    append(&s.arrived,Connection_Event{kind=.Disconnected,connection=1,reason=.Timeout})
    message(&s,12)
    // The input phase leaves them in the World, which the copy a tick runs again from has.
    net_local(ref,&s,&world.outbox,&world.pending,world.time,nil)
    entry:=slice.clone(world.pending.runs[:],context.temp_allocator)
    entry_bytes:=slice.clone(world.pending.bytes[:],context.temp_allocator)
    testing.expect_value(t,tick(ref,&app,&s,&world,&seen,&arrived),[2]int{2,2})
    testing.expect_value(t,arrived[1],Connection_Event{kind=.Disconnected,connection=1,reason=.Timeout})
    second:=core.inbox(&world.messages,0,u32).items[1]
    testing.expect(t,second.value==12 && second.sender==4,"in the order they arrived, with who sent them")
    world.time.resimulating=true
    append(&world.pending.runs,..entry)
    append(&world.pending.bytes,..entry_bytes)
    append(&s.arrived,Connection_Event{kind=.Connected,connection=3})
    message(&s,13)
    testing.expect_value(t,tick(ref,&app,&s,&world,&seen,&arrived),[2]int{0,2})
    world.time.resimulating=false
    testing.expect_value(t,tick(ref,&app,&s,&world,&seen,&arrived),[2]int{1,1})
}

// A message of 6 KB with an array of 4 KB of bytes a client sends reaches the
// inbox of its type on the server whole, with the connection that sent it.
@(test)
a_typed_message_of_6_kb_with_4_kb_of_bytes_reaches_the_inbox_of_its_type_whole :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A,game=true) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    for _ in 0..<60 {pair_frame(p)}
    if !testing.expect(t,p.sessions[1].client.answered) {return}
    connection:=own_connection(core.ref(&p.sessions[1]))
    value:Net_Test_Big
    for &v,i in value.values {v=u32(i*2654435761)}
    for &b,i in value.bytes {b=u8(i*31+i/256)}
    value.count=len(value.values)
    testing.expect(t,send(&client.outbox,value))
    events_send(&p.sessions[1],&client.outbox)
    testing.expect(t,len(client.outbox.queue.items)==0 && len(client.outbox.bytes)==0,"what was sent leaves the outbox")
    index:=len(p.info.messages)-2
    for _ in 0..<60 {
        pair_frame(p)
        messages_fill(&p.sessions[0],&server.pending,&server.messages)
        if items:=core.inbox(&server.messages,index,Net_Test_Big).items;len(items)>0 {
            testing.expect(t,len(items)==1 && items[0].value==value && Connection(items[0].sender)==connection && items[0].about==core.NONE,"whole, once, from its client")
            testing.expect_value(t,p.problems[0].count,0)
            return
        }
    }
    testing.expect(t,false,"the message arrives")
}

// A message the server sends about an entity in the tick it changes a
// component of it reaches a client, over a link that loses, repeats and
// reorders, never before the replica shows that change; one sent about it in
// a tick that changes nothing arrives too.
@(test)
a_message_about_an_entity_is_read_after_the_state_of_its_tick :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A,game=true) {return}
    defer pair_destroy(p)
    for index in 0..<2 {p.network.endpoints[index].line.conditions={latency=0.04,jitter=0.01,loss=0.2,duplicate=0.1,reorder=0.1,reorder_delay=0.03}}
    server,client:=&p.worlds[0],&p.worlds[1]
    p.shares[0].outbox=&server.outbox
    thing:=pair_thing(server,&p.info,7,true)
    core.add(&server.values,thing,Net_Test_Value{})
    core.settle(&p.info,server,nil)
    for i:=0;i<600 && core.count(&client.values)==0;i+=1 {pair_frame(p)}
    if !testing.expect(t,p.sessions[1].client.answered && core.count(&client.values)==1) {return}
    said:=len(p.info.messages)-1
    sent,read,local:=0,0,0
    for frame in 0..<400 {
        // Every fourth frame the level rises with a message; between them, a message with the level it has.
        if frame<200 && frame%2==0 {
            level:=f32(frame/4+1)
            if frame%4==0 {core.edit(&server.values,thing).force=level}
            sent+=int(send(&server.outbox,Net_Test_Said{level},about=thing))
        }
        pair_frame(p)
        messages_fill(&p.sessions[1],&client.pending,&client.messages)
        messages_fill(&p.sessions[0],&server.pending,&server.messages)
        for item in core.inbox(&server.messages,said,Net_Test_Said).items {
            testing.expect(t,item.about==thing && item.sender==0)
            local+=1
        }
        for item in core.inbox(&client.messages,said,Net_Test_Said).items {
            shown,_:=core.get(&client.values,item.about)
            testing.expectf(t,shown.force>=item.value.level,"the message of level %v is read when the replica shows %v",item.value.level,shown.force)
            read+=1
        }
    }
    testing.expect_value(t,read,sent)
    testing.expect_value(t,local,sent)
    testing.expect_value(t,p.problems[1].count,0)
}

// A replicated status that comes and goes on a lent object travels as its
// presence in the pose: the client that holds it toggles it ten times, the
// server follows, and nothing is re-typed or taken back. A component the type
// never listed widens it once, and the holder keeps it.
@(test)
a_status_that_comes_and_goes_on_a_lent_object_keeps_its_type_and_its_holder :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    thing:=pair_thing(server,&p.info,7,true)
    core.edit(&server.objects,thing).simulation=.Lent
    core.add(&server.lates,thing,Net_Test_Late{level=1})
    core.settle(&p.info,server,nil)
    for _ in 0..<120 {pair_frame(p)}
    if !testing.expect(t,p.sessions[1].client.answered) {return}
    object:=wire.object_of_user(&p.sessions[0].host,u64(thing))
    connection:=own_connection(core.ref(&p.sessions[1]))
    testing.expect_value(t,wire.authority_grant(&p.sessions[0].host,object,connection),wire.Error.None)
    for _ in 0..<30 {pair_frame(p)}
    r:=replica_with(&p.sessions[1],7)
    if !testing.expect(t,r!=nil && r.role==.Held && core.has(&client.lates,r.entity),"the client holds the replica, with its status") {return}
    held:=r.entity
    for toggle in 0..<10 {
        if toggle%2==0 {core.remove(&client.lates,held)} else {core.add(&client.lates,held,Net_Test_Late{level=1})}
        core.settle(&p.info,client,nil)
        for _ in 0..<12 {pair_frame(p)}
        testing.expectf(t,core.has(&server.lates,thing)==core.has(&client.lates,held),"toggle %d: the server follows the status of the holder",toggle)
    }
    slot:=&p.sessions[0].server.objects[object_index(object)]
    testing.expect(t,p.sessions[0].stats.retyped==0 && slot.holder==connection && r.role==.Held && r.entity==held,"no re-type, and the holder keeps it")
    // A component the type never listed: it widens once, and the holder keeps it and takes the component.
    core.add(&server.values,thing,Net_Test_Value{force=2})
    core.settle(&p.info,server,nil)
    for _ in 0..<30 {pair_frame(p)}
    value,has_value:=core.get(&client.values,held)
    testing.expect(t,p.sessions[0].stats.retyped==1 && slot.holder==connection && r.role==.Held && has_value && value.force==2,"widened once, still held, with the new component")
    testing.expect_value(t,p.problems[0].count,0)
    testing.expect_value(t,p.problems[1].count,0)
}

@(test)
a_predicted_character_walks_on_a_replicated_moving_hull :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    hulls,walkers:[2]core.Entity
    for &w,index in p.worlds {
        hulls[index]=pair_thing(&w,&p.info,11,index==0)
        walkers[index]=pair_thing(&w,&p.info,12,index==0)
        hull,walker:=hulls[index],walkers[index]
        core.edit_at(&w.gravities,0).acceleration=9.81
        core.edit(&w.transforms,hull).position={0,-0.25,0}
        core.add(&w.rigids,hull,phys.RIGID_BODY_KINEMATIC)
        core.add(&w.colliders,hull,phys.collider_box({4,0.25,5}))
        core.edit(&w.transforms,walker).position={0,0.25,0}
        core.add(&w.parents,walker,core.Parent{entity=hull})
        core.add(&w.characters,walker,phys.character_default())
        core.add(&w.moves,walker,phys.Character_Move{value={ground={velocity={0,0,1},force=3200}}})
        core.add(&w.colliders,walker,phys.collider_character())
        if index==0 {core.edit(&w.objects,walker).predict=true}
        core.settle(&p.info,&w,nil)
        core.hierarchy_settle(&w.hierarchy,core.read(&w.parents),&w.entities)
    }
    for _ in 0..<90 {pair_frame(p,reconcile=true)}
    server,client:=&p.worlds[0],&p.worlds[1]
    hull,walker:=replica_with(&p.sessions[1],11),replica_with(&p.sessions[1],12)
    if !testing.expectf(t,hull!=nil && walker!=nil,"hull %v, walker %v",hull!=nil,walker!=nil) {return}
    testing.expect_value(t,walker.mode,Mode.Predicted)
    if !testing.expect_value(t,hull.mode,Mode.Interpolated) {return}
    testing.expect_value(t,walker.entity,walkers[1])
    slot:=&p.sessions[0].server.objects[object_index(walker.object)]
    testing.expect_value(t,slot.parent,hull.object)
    start:[2]f32
    for &w,index in p.worlds {
        local,_:=core.get(&w.transforms,walkers[index])
        start[index]=local.position.z
    }
    for tick in 1..=120 {
        phys.move_kinematic(&server.requests,hulls[0],{f32(tick)/60,-0.25,0})
        pair_frame(p,reconcile=true)
    }
    for &w,index in p.worlds {
        state,_:=core.get(&w.character_states,walkers[index])
        local,_:=core.get(&w.transforms,walkers[index])
        deck,_:=core.get(&w.transforms,hulls[index])
        testing.expectf(t,state.standing && deck.position.x>1.7 &&
            abs(local.position.x)<0.1 && abs(local.position.z-start[index]-2)<0.2,
            "end %d: standing %v, local %v, deck %v",index,state.standing,local.position,deck.position)
        for &problem in core.problems_list(&p.problems[index]) {
            testing.expect(t,false,core.problem_text(&problem))
        }
    }
    testing.expect(t,core.parent_of(core.ref(&client.hierarchy),walker.entity)==hull.entity)
}

// A ball the server throws at the body a client drives, at 15 m/s over a
// round trip of 100 ms, turns predicted before the client simulates the tick
// it hits the body in, so the client meets it where it really is: the hit
// needs no correction after it.
@(test)
a_ball_thrown_at_a_driven_body_turns_predicted_before_it_hits :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    for index in 0..<2 {p.network.endpoints[index].line.conditions={latency=0.05}}
    server,client:=&p.worlds[0],&p.worlds[1]
    // Both bodies are of the scene of both ends: each replica takes the one of its Id.
    body,ball:core.Entity
    #reverse for &world in p.worlds {
        body,ball=net_test_body(&world,&p.info,1,{0,0,0}),net_test_body(&world,&p.info,2,{12,0,0})
        // Thicker than the 0.25 m the ball goes in a tick, so the hit is not tunneled through.
        for e in ([2]core.Entity{body,ball}) {
            core.edit(&world.values,e).force=0
            core.edit(&world.colliders,e)^=phys.collider_box({0.25,0.25,0.25})
        }
    }
    for _ in 0..<60 {pair_frame(p)}
    if !testing.expect(t,p.sessions[1].client.answered) {return}
    for e in ([2]core.Entity{body,ball}) {core.add(&server.objects,e,net_test_replicate(audience=.Always))}
    net_test_own(server,body,own_connection(core.ref(&p.sessions[1])))
    core.settle(&p.info,server,nil)
    for _ in 0..<120 {pair_frame(p)}
    driven,thrown:=replica_with(&p.sessions[1],1),replica_with(&p.sessions[1],2)
    if !testing.expect(t,driven!=nil && thrown!=nil && driven.mode==.Predicted && thrown.mode==.Interpolated,"the client predicts its body and shows the ball") {return}
    phys.set_velocity(&server.requests,ball,{-15,0,0},{})
    switched,hit:u64
    corrected:u64
    for _ in 0..<120 {
        pair_frame(p)
        // What a frame of the client compares and switches before its next ticks.
        client_reconcile(&p.sessions[1],core.world_ref(client,&p.info),&p.apps[1],1.0/60)
        if switched==0 && thrown.mode==.Predicted {switched=p.tick+LEAD}
        local,_:=core.get(&server.transforms,ball)
        if hit==0 && local.position.x<0.3 {hit,corrected=p.tick,p.sessions[1].stats.corrected}
    }
    testing.expectf(t,switched!=0 && hit!=0 && switched<hit,"the ball turned predicted at tick %d of the client, and hit the body at tick %d",switched,hit)
    testing.expectf(t,p.sessions[1].stats.corrected==corrected,"%d corrections after the hit",p.sessions[1].stats.corrected-corrected)
}

// The reference of a section, loaded or not.
@(private="file")
pair_section :: proc(w:^Net_Test_World,info:^core.World_Info,id:base.Entity_Id,loaded:bool) -> core.Entity {
    e:=core.create(&w.entities)
    core.add(&w.identities,e,core.Id{id})
    core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
    core.add(&w.references,e,scene.Scene_Reference{scene=LEVEL_A,loaded=loaded?LEVEL_A:{}})
    core.settle(info,w,nil)
    return e
}

// An entity of the scene of a section, which hangs from its reference.
@(private="file")
pair_member :: proc(w:^Net_Test_World,info:^core.World_Info,id:base.Entity_Id,section:core.Entity,replicated:bool) -> core.Entity {
    e:=pair_thing(w,info,id,replicated)
    core.add(&w.parents,e,core.Parent{section,0})
    core.settle(info,w,nil)
    return e
}

// A section of a client loads, with what it brings, or drops it.
@(private="file")
pair_load_section :: proc(w:^Net_Test_World,info:^core.World_Info,section:core.Entity,loaded:bool,member:=core.NONE) {
    core.edit(&w.references,section).loaded=loaded?LEVEL_A:{}
    if !loaded {core.destroy(&w.entities,member)}
    core.settle(info,w,nil)
}

// Where the client that holds a lent object puts it without passing through
// what is between is a jump of the server too, in the tick that places it
// there: the poses lag compensation remembers cut at it. A move it makes
// without one is no jump.
@(test)
a_jump_of_what_a_client_holds_cuts_the_poses_the_server_remembers_of_it :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    refs:=[2]core.World_Ref{core.world_ref(server,&p.info),core.world_ref(client,&p.info)}
    thing:=pair_thing(server,&p.info,7,true)
    core.edit(&server.objects,thing).simulation=.Lent
    core.settle(&p.info,server,nil)
    for _ in 0..<120 {pair_frame(p)}
    if !testing.expect(t,p.sessions[1].client.answered) {return}
    object:=wire.object_of_user(&p.sessions[0].host,u64(thing))
    testing.expect_value(t,wire.authority_grant(&p.sessions[0].host,object,own_connection(core.ref(&p.sessions[1]))),wire.Error.None)
    for _ in 0..<30 {pair_frame(p)}
    r:=replica_with(&p.sessions[1],7)
    if !testing.expect(t,r!=nil && r.role==.Held,"the client holds the replica") {return}
    slot:=&p.sessions[0].server.objects[object_index(object)]
    marked:core.Table(Rewind)
    core.table_init(&marked,"Rewind")
    defer core.table_destroy(&marked)
    if !testing.expect(t,core.table_append(&marked,thing,Rewind{})) {return}
    history:Rewind_History
    defer rewind_history_free(&history)
    jumps:[2]core.Jumps
    defer for &queue in jumps {core.value_free(&queue,type_info_of(core.Jumps))}
    // Ten centimetres each: nothing but the jump tells one from a move.
    for teleport in ([]bool{false,true,true,false}) {
        core.edit(&client.transforms,r.entity).position.x+=0.1
        core.settle(&p.info,client,nil)
        if teleport {
            // What core.place leaves of it for the end of the tick of the client.
            core.jump(&jumps[1],r.entity,{})
            net_jumps(refs[1],&p.sessions[1],&jumps[1],client.time)
            core.queue_clear(&jumps[1].queue)
        }
        wanted,_:=core.get(&client.transforms,r.entity)
        before:=slot.jump
        cuts,raised:=0,0
        for _ in 0..<30 {
            pair_frame(p)
            net_held_jumps(refs[0],&p.sessions[0],&jumps[0],server.time)
            for jump in jumps[0].queue.items {raised+=int(jump.entity==thing)}
            rewind_mark(core.ref(&p.sessions[0]),server.time,core.ref(&jumps[0]),core.read(&marked),core.ref(&server.hierarchy),&history,context.allocator,&p.problems[0])
            local,_:=core.get(&server.transforms,thing)
            core.add(&server.worlds,thing,core.World_Transform{transform=core.to_math(local)})
            core.settle(&p.info,server,nil)
            rewind_record(server.time,core.read(&server.worlds),&history)
            core.queue_clear(&jumps[0].queue)
            if saved,recorded:=rewind_find(&history,thing,server.time.tick);recorded && saved.jumped {
                cuts+=1
                testing.expectf(t,abs(saved.position.x-wanted.position.x)<1e-4,"the pose it cut at is %v, not where it was put",saved.position)
                position,_,_:=rewind_pose(&history,thing,f64(server.time.tick)-0.5)
                testing.expectf(t,abs(position.x-(wanted.position.x-0.1))<1e-4,"half a tick before it was at %v: between the two places",position)
            }
        }
        local,_:=core.get(&server.transforms,thing)
        testing.expectf(t,abs(local.position.x-wanted.position.x)<1e-4,"the server has it at %v, not where its holder put it",local.position)
        testing.expect_value(t,slot.jump-before,u32(teleport))
        testing.expect_value(t,raised,int(teleport))
        testing.expect_value(t,cuts,int(teleport))
    }
    testing.expect_value(t,p.problems[0].count,0)
    testing.expect_value(t,p.problems[1].count,0)
}

// The replica of a client whose pose has an Id, waiting or not.
@(private)
replica_with :: proc(s:^Net_Session,id:base.Entity_Id) -> ^Replica {
    for &r in s.client.replicas[:s.client.replica_high] {
        if r.object!=0 && r.pose.id==id {return &r}
    }
    return nil
}

// What hangs from a section reaches a client only while the client has that
// section loaded, as the client tells its server; what is of the root reaches it as always.
@(test)
what_is_in_a_section_reaches_a_client_while_it_has_the_section_loaded :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    pair_thing(server,&p.info,1,true)
    pair_thing(client,&p.info,1,false)
    pair_member(server,&p.info,101,pair_section(server,&p.info,100,true),true)
    mirror:=pair_section(client,&p.info,100,false)
    for _ in 0..<60 {pair_frame(p)}
    testing.expect(t,replica_with(&p.sessions[1],1)!=nil)
    testing.expect(t,replica_with(&p.sessions[1],101)==nil,"what is in a section the client has not loaded does not reach it")

    member:=pair_member(client,&p.info,101,mirror,false)
    pair_load_section(client,&p.info,mirror,true)
    for _ in 0..<60 {pair_frame(p)}
    r:=replica_with(&p.sessions[1],101)
    testing.expect(t,r!=nil && !r.waits && r.entity==member && core.has(&client.links,member),"once loaded, its replica takes the entity of the section with its Id")

    pair_load_section(client,&p.info,mirror,false,member)
    for _ in 0..<60 {pair_frame(p)}
    testing.expect(t,replica_with(&p.sessions[1],101)==nil,"dropped, it leaves the client")
    testing.expect(t,replica_with(&p.sessions[1],1)!=nil)
    testing.expect_value(t,p.problems[0].count,0)
    testing.expect_value(t,p.problems[1].count,0)
}

// A replica of a section the client has not loaded, which reaches it anyway
// (a server that does not know what the client has), waits without an entity
// until the section loads, takes its entity then, and waits again when the
// section drops it.
@(test)
a_replica_of_a_section_that_is_not_loaded_waits_for_it :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,{},{},follows=false) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    pair_member(server,&p.info,101,pair_section(server,&p.info,100,true),true)
    mirror:=pair_section(client,&p.info,100,false)
    for _ in 0..<60 {pair_frame(p)}
    c:=&p.sessions[1].client
    r:=replica_with(&p.sessions[1],101)
    if !testing.expect(t,r!=nil) {return}
    testing.expect(t,r.waits && r.entity==core.NONE && c.waiting==1)
    testing.expect_value(t,core.entity_of(&client.entities,101),core.NONE)

    member:=pair_member(client,&p.info,101,mirror,false)
    pair_load_section(client,&p.info,mirror,true)
    for _ in 0..<10 {pair_frame(p)}
    testing.expect(t,!r.waits && r.entity==member && core.has(&client.links,member) && c.waiting==0)

    pair_load_section(client,&p.info,mirror,false,member)
    for _ in 0..<10 {pair_frame(p)}
    testing.expect(t,r.object!=0 && r.waits && r.entity==core.NONE && c.waiting==1,"dropped by its section, it waits again")

    again:=pair_member(client,&p.info,101,mirror,false)
    pair_load_section(client,&p.info,mirror,true)
    for _ in 0..<10 {pair_frame(p)}
    testing.expect(t,!r.waits && r.entity==again && core.has(&client.links,again))
    testing.expect_value(t,p.problems[1].count,0)
}

// The reference of a section with a box, where it is in the world.
@(private="file")
pair_box :: proc(w:^Net_Test_World,info:^core.World_Info,id:base.Entity_Id,loaded:bool,position,extents:[3]f32) -> core.Entity {
    e:=pair_section(w,info,id,loaded)
    core.edit(&w.references,e).extents=extents
    core.edit(&w.transforms,e).position=position
    core.add(&w.worlds,e,core.World_Transform{transform={position=position,rotation=1,scale={1,1,1}}})
    core.settle(info,w,nil)
    return e
}

// An entity of the scene of a section, where it is in the world: the section
// is at the origin.
@(private="file")
pair_placed :: proc(w:^Net_Test_World,info:^core.World_Info,id:base.Entity_Id,section:core.Entity,position:[3]f32,replicated:bool) -> core.Entity {
    e:=pair_member(w,info,id,section,replicated)
    core.edit(&w.transforms,e).position=position
    core.add(&w.worlds,e,core.World_Transform{transform={position=position,rotation=1,scale={1,1,1}}})
    core.settle(info,w,nil)
    return e
}

// How many replicas of a client have a pose with an Id.
@(private="file")
replicas_with :: proc(s:^Net_Session,id:base.Entity_Id) -> (count:int) {
    for &r in s.client.replicas[:s.client.replica_high] {
        if r.object!=0 && r.pose.id==id {count+=1}
    }
    return
}

// What hangs from a section and is also in the box of another that overlaps
// it reaches a client that has either: once, with an entity of its own while
// the client has only the other, and with the entity of its section with its
// Id once that one loads. What is only in its own does not reach the client
// that lacks it.
@(test)
what_is_in_sections_that_overlap_reaches_a_client_that_has_either :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    west:=pair_box(server,&p.info,100,true,{0,0,0},{10,10,10})
    pair_box(server,&p.info,200,true,{15,0,0},{10,10,10})
    pair_placed(server,&p.info,101,west,{8,0,0},true)
    pair_placed(server,&p.info,102,west,{-5,0,0},true)
    mirror_west:=pair_box(client,&p.info,100,false,{0,0,0},{10,10,10})
    pair_box(client,&p.info,200,true,{15,0,0},{10,10,10})
    for _ in 0..<60 {pair_frame(p)}
    c:=&p.sessions[1]
    r:=replica_with(c,101)
    if !testing.expect(t,r!=nil,"in the box of a section the client has, it reaches the client") {return}
    testing.expect_value(t,replicas_with(c,101),1)
    testing.expect_value(t,r.pose.sections,[wire.OBJECT_GROUPS]base.Entity_Id{100,200,0,0})
    own:=r.entity
    testing.expect(t,!r.waits && !r.adopted && core.alive(&client.entities,own) && core.has(&client.links,own),"without the section it hangs from, it has an entity of its own")
    testing.expect(t,replica_with(c,102)==nil,"what is only in a section the client lacks does not reach it")

    member:=pair_placed(client,&p.info,101,mirror_west,{8,0,0},false)
    pair_load_section(client,&p.info,mirror_west,true)
    for _ in 0..<60 {pair_frame(p)}
    testing.expect_value(t,replicas_with(c,101),1)
    testing.expect(t,r.object!=0 && r.adopted && r.entity==member && core.has(&client.links,member),"its section loaded, it takes the entity of the section with its Id")
    testing.expect(t,!core.alive(&client.entities,own),"and its own goes")
    testing.expect(t,replica_with(c,102)!=nil)
    testing.expect_value(t,p.problems[0].count,0)
    testing.expect_value(t,p.problems[1].count,0)
}

// What the server keeps of a section wins over what a client kept of it: as
// the client loads it, a replica takes the entity of the section with the
// state of the server, and what the server left a tombstone of goes; while
// the client has it, what the server destroys in it goes too, though the
// client never saw it.
@(test)
what_the_server_keeps_of_a_section_wins_over_what_a_client_kept :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    room:=pair_section(server,&p.info,100,true)
    chest:=pair_member(server,&p.info,101,room,true)
    core.add(&server.values,chest,Net_Test_Value{force=5})
    hidden:=pair_member(server,&p.info,103,room,true)
    core.add(&server.visibility,hidden,Visibility{mask=1})
    // A section the server dropped after a crate in it was destroyed.
    yard:=pair_section(server,&p.info,300,false)
    stone:=core.create(&server.entities)
    core.add(&server.identities,stone,core.Id{900})
    core.add(&server.parents,stone,core.Parent{yard,0})
    core.add(&server.tombstones,stone,scene.Tombstone{302})
    core.settle(&p.info,server,nil)
    mirror_room,mirror_yard:=pair_section(client,&p.info,100,false),pair_section(client,&p.info,300,false)
    for _ in 0..<60 {pair_frame(p)}

    // The client loads them as it kept them: the chest closed, the crate whole.
    kept_chest:=pair_member(client,&p.info,101,mirror_room,false)
    core.add(&client.values,kept_chest,Net_Test_Value{force=1})
    kept_hidden:=pair_member(client,&p.info,103,mirror_room,false)
    well:=pair_member(client,&p.info,301,mirror_yard,false)
    crate:=pair_member(client,&p.info,302,mirror_yard,false)
    pair_load_section(client,&p.info,mirror_room,true)
    pair_load_section(client,&p.info,mirror_yard,true)
    for _ in 0..<60 {pair_frame(p)}
    r:=replica_with(&p.sessions[1],101)
    testing.expect(t,r!=nil && r.entity==kept_chest,"the chest takes the entity it kept")
    value,_:=core.get(&client.values,kept_chest)
    testing.expect_value(t,value.force,5)
    testing.expect(t,!core.alive(&client.entities,crate),"what the server left a tombstone of goes")
    testing.expect(t,core.alive(&client.entities,well))
    testing.expect(t,replica_with(&p.sessions[1],103)==nil && core.alive(&client.entities,kept_hidden))

    core.destroy(&server.entities,hidden)
    core.settle(&p.info,server,nil)
    for _ in 0..<30 {pair_frame(p)}
    testing.expect(t,!core.alive(&client.entities,kept_hidden),"what the server destroys in it goes, seen or not")
    testing.expect(t,core.alive(&client.entities,kept_chest))
    testing.expect_value(t,p.problems[0].count,0)
    testing.expect_value(t,p.problems[1].count,0)
}

@(test)
a_dedicated_server_invites_without_a_local_seat_or_a_router_mapping :: proc(t:^testing.T) {
    info,ok:=net_test_info(t)
    if !ok {return}
    defer test_info_destroy(&info)
    world:=new(Net_Test_World)
    defer free(world)
    if !testing.expect(t,net_test_init(world,&info)) {return}
    defer core.world_destroy(&info,.World,world)
    args:=[]string{"--dedicated","--invite","lan"}
    taken:[3]bool
    app:=host.App{info=&info,allocator=context.allocator,tick_dt=1.0/60,launch={arguments=args,taken=taken[:]}}
    session:=new(Net_Session)
    defer free(session)
    if !testing.expect(t,launch_read(session,&app) && session.wanted.server && session.wanted.invite) {return}
    testing.expect_value(t,host.launch_untaken(&app.launch),"")
    session.mode,session.allocator,session.info=.Server,context.allocator,&info
    session.desc=settings_resolve({max_clients=4,max_objects=16},app.tick_dt)
    ref:=core.world_ref(world,&info)
    error,_:=session_open(session,ref,&app,0)
    if !testing.expect_value(t,error,Open_Error.None) {return}
    defer session_destroy(session)
    testing.expect(t,!session.mapping_on && invite_update(session))
    code,refused:=wire.invite_decode(session.invite_code)
    testing.expect(t,refused==.None && int(code.lan.port)==session.port && code.public=={})
    authority_follow(session,ref)
    run:input.Run_Players
    input.input_seats({entities=&world.entities},&app,&world.seats,&world.seat_state,&run,&world.seat_runtime,
                      {},{},core.ref(&world.bindings),core.ref(&world.network),nil,world.time)
    core.settle(&info,world,nil)
    testing.expect(t,world.network.role==.Server && world.seat_state.local_count==0 && core.count(&world.seats)==0)
}

@(test)
local_requests_arrive_once_next_tick_and_require_a_local_owner :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    for listen in ([2]bool{false,true}) {
        info,ok:=net_test_info(t)
        if !ok {return}
        defer test_info_destroy(&info)
        info.messages=[]core.Message_Info{
            {name="Request",type=Net_Test_Value,info=type_info_of(Net_Test_Value),from=.Client},
            {name="Owner",type=Net_Test_Said,info=type_info_of(Net_Test_Said),from=.Owner},
            {name="Broadcast",type=Net_Test_Late,info=type_info_of(Net_Test_Late),from=.Server},
        }
        w:Net_Test_World
        net_test_init(&w,&info)
        defer core.world_destroy(&info,.World,&w)
        app:=host.App{info=&info,allocator=context.allocator,tick_dt=1.0/60}
        defer {host.app_world_scratch_free(&app);delete(app.worlds)}
        s:Net_Session
        defer session_destroy(&s)
        network:transport.Sim_Network
        defer if listen {transport.sim_destroy(&network)}
        if listen {
            if !transport.sim_init(&network,2) {testing.expect(t,false);return}
            if !testing.expect(t,net_test_session(&s,&w,&info,&app,&network,0,.Server)) {return}
        }
        body,prop,other:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
        seat:=core.create(&w.entities)
        core.add(&w.seats,seat,input.Seat{body=body})
        net_test_own(&w,other,3)
        core.settle(&info,&w,nil)
        input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,nil)
        problems:core.Problems
        ref:=core.world_ref(&w,&info)
        net_tick_head(ref,&app,&s,&w.remote,nil,&w.messages,&problems)
        testing.expect(t,send(&w.outbox,Net_Test_Value{force=7}))
        testing.expect(t,!send(&w.outbox,Net_Test_Said{1}))
        for e in ([4]core.Entity{seat,prop,other,body}) {send(&w.outbox,Net_Test_Said{2},about=e)}
        send(&w.outbox,Net_Test_Late{3})
        send(&w.outbox,Net_Test_Late{4},about=body,to=LOCAL_HOST)
        send(&w.outbox,Net_Test_Late{5},to=3)
        net_tick_tail(ref,&s,&w.outbox,&w.made,&problems)
        testing.expect(t,len(w.outbox.bytes)==0 && len(w.outbox.queue.items)==0)
        testing.expect(t,core.problem_find(&problems,prop,"net.event_owner")!=nil)
        testing.expect(t,core.problem_find(&problems,other,"net.event_owner")!=nil)
        w.time.tick+=1
        net_tick_head(ref,&app,&s,&w.remote,nil,&w.messages,&problems)
        req:=core.inbox(&w.messages,0,Net_Test_Value).items
        owns:=core.inbox(&w.messages,1,Net_Test_Said).items
        testing.expect(t,len(req)==1 && req[0].sender==0 && req[0].value.force==7)
        testing.expect(t,len(owns)==2 && owns[0].about==seat && owns[1].about==body)
        notices:=core.inbox(&w.messages,2,Net_Test_Late).items
        testing.expect(t,len(notices)==2 && notices[0].sender==0 && notices[0].value.level==3 &&
                       notices[1].about==body && notices[1].value.level==4)
        w.time.tick+=1
        net_tick_head(ref,&app,&s,&w.remote,nil,&w.messages,&problems)
        testing.expect(t,len(w.messages.blocks)==0)
        net_tick_tail(ref,&s,&w.outbox,&w.made,&problems)
        // What a frame sends reaches the next tick, and a tick that runs again from the copy it
        // started from reads what it read and sends itself what it sent, and nobody else.
        w.time.tick+=1
        testing.expect(t,send(&w.outbox,Net_Test_Value{force=9}))
        net_local(ref,&s,&w.outbox,&w.pending,w.time,&problems)
        entry:Net_Test_World
        if !testing.expect(t,core.world_init(&info,.World,&entry,context.allocator)) {return}
        defer core.world_destroy(&info,.World,&entry)
        testing.expect(t,core.world_copy(&info,&entry,&w))
        left:u64
        for again in ([2]bool{false,true}) {
            if again {testing.expect(t,core.world_copy(&info,&w,&entry))}
            w.time.resimulating=again
            net_tick_head(ref,&app,&s,&w.remote,nil,&w.messages,&problems)
            asked:=core.inbox(&w.messages,0,Net_Test_Value).items
            testing.expectf(t,len(asked)==1 && asked[0].value.force==9,"listen %v, again %v: %v",listen,again,asked)
            testing.expect(t,send(&w.outbox,Net_Test_Late{6}) && send(&w.outbox,Net_Test_Late{7},to=3))
            net_tick_tail(ref,&s,&w.outbox,&w.made,&problems)
            testing.expect(t,len(w.outbox.queue.items)==0 && len(w.outbox.bytes)==0)
            w.time.resimulating=false
            hash,_:=core.world_state_hash_trace(&w,&info,nil)
            if again {testing.expect_value(t,hash,left)} else {left=hash}
        }
        w.time.tick+=1
        net_tick_head(ref,&app,&s,&w.remote,nil,&w.messages,&problems)
        notices=core.inbox(&w.messages,2,Net_Test_Late).items
        testing.expect(t,len(notices)==1 && notices[0].value.level==6)
    }
}

@(test)
a_remote_owner_sends_the_same_request_through_the_server_inbox :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A,game=true) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    p.shares[1].outbox=&client.outbox
    for _ in 0..<60 {pair_frame(p)}
    if !testing.expect_value(t,core.count(&server.nets),1) {return}
    seat:=core.entity_at(&server.nets,0)
    body:=pair_thing(server,&p.info,17,true)
    core.edit(&server.seats,seat).body=body
    for _ in 0..<45 {pair_frame(p)}
    r:=replica_with(&p.sessions[1],17)
    if !testing.expect(t,r!=nil && r.role==.Predicted) {return}
    testing.expect(t,!send(&client.outbox,Net_Test_Late{4}))
    testing.expect(t,send(&client.outbox,Net_Test_Late{7},about=r.entity))
    received:=0
    for _ in 0..<40 {
        pair_frame(p)
        messages_fill(&p.sessions[0],&server.pending,&server.messages)
        for m in core.inbox(&server.messages,len(p.info.messages)-3,Net_Test_Late).items {
            testing.expect(t,m.about==body && m.value.level==7 &&
                Connection(m.sender)==own_connection(core.ref(&p.sessions[1])))
            received+=1
        }
    }
    testing.expect_value(t,received,1)
    for &problems in p.problems {testing.expect_value(t,problems.count,0)}
}

@(test)
an_observer_sees_a_pilot_and_walking_passenger_in_their_sampled_frame :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A,follows=false) {return}
    defer pair_destroy(p)
    for i in 0..<2 {p.network.endpoints[i].line.conditions={latency=.075,loss=.05}}
    server,observer:=&p.worlds[0],&p.worlds[1]
    hull:=pair_thing(server,&p.info,11,true)
    pilot:=pair_thing(server,&p.info,12,true)
    walker:=pair_thing(server,&p.info,13,true)
    core.add(&server.parents,pilot,core.Parent{entity=hull})
    core.add(&server.parents,walker,core.Parent{entity=hull})
    core.edit(&server.transforms,pilot).position={0,1,-2}
    core.add(&server.seats,core.create(&server.entities),input.Seat{body=hull})
    core.add(&server.seats,core.create(&server.entities),input.Seat{body=walker,slot=1})
    s:=&p.sessions[1]
    ref:=core.world_ref(observer,&p.info)
    for tick in 1..=250 {
        if tick==150 {core.remove(&server.parents,walker)}
        if tick==190 {core.add(&server.parents,walker,core.Parent{entity=hull})}
        core.settle(&p.info,server,nil)
        core.hierarchy_settle(&server.hierarchy,core.read(&server.parents),&server.entities)
        x:=20+f32(tick)*0.1
        core.edit(&server.transforms,hull).position={x,0,0}
        aboard:=tick<150 || tick>=190
        core.edit(&server.transforms,walker).position={aboard?0:x,1,f32(tick)*0.02}
        pair_frame(p)
        if tick<90 {continue}
        deck,driver,r:=replica_with(s,11),replica_with(s,12),replica_with(s,13)
        if !testing.expect(t,deck!=nil && driver!=nil && r!=nil && r.mode==.Interpolated) {return}
        // Sample halfway between updates, including both sides of each frame change.
        at:=f64(tick)-8.5
        client_place(s,ref,at,nil,false)
        core.settle(&p.info,observer,nil)
        net_test_targets(observer,&p.shares[1])
        local,_:=core.get(&observer.transforms,r.entity)
        parent,_:=core.get(&observer.parents,r.entity)
        seat,_:=core.get(&observer.parents,driver.entity)
        if !testing.expect(t,seat.entity==deck.entity) {return}
        on:=at<150 || at>=190
        if !testing.expectf(t,(parent.entity==deck.entity)==on && (abs(local.position.x)<0.001)==on,
            "tick %v, parent %v, position %v",at,parent.entity,local.position) {return}
        world,ok:=core.world_of(&observer.transforms,&observer.parents,r.entity)
        if !testing.expectf(t,ok && abs(world.position.x-(20+0.1*f32(at)))<0.15 &&
            abs(world.position.z-0.02*f32(at))<0.031,"tick %v world %v",at,world.position) {return}
        if tick==120 {
            projected,has:=replica_blend(s,r,f64(r.tick)+1.5)
            testing.expect(t,has && abs(projected.pose.position.z-r.pose.position.z-0.03)<0.002)
        }
    }
    testing.expect(t,wire.clock_state(&s.host).rtt>=0.15)
    for &problems in p.problems {testing.expect_value(t,problems.count,0)}
}

@(test)
a_static_replica_receives_an_id_assigned_after_creation :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair);defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A,game=true) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    e:=core.create(&server.entities)
    core.add(&server.transforms,e,core.TRANSFORM_IDENTITY)
    core.add(&server.objects,e,net_test_replicate(audience=.Always))
    core.settle(&p.info,server,nil)
    for _ in 0..<60 {pair_frame(p)}
    object:=wire.object_of_user(&p.sessions[0].host,u64(e))
    r:=replica_of(&p.sessions[1],object)
    if !testing.expect(t,r!=nil && r.pose.id==0) {return}
    replica:=r.entity
    core.add(&server.identities,e,core.Id{771})
    core.settle(&p.info,server,nil)
    for _ in 0..<20 {pair_frame(p)}
    testing.expect(t,r.entity==replica && core.entity_of(&client.entities,771)==replica)
}

@(test)
hidden_follows_creation_changes_and_correction_without_retyping :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    e:=pair_thing(server,&p.info,17,true)
    replica:=pair_thing(client,&p.info,17,false)
    render.set_hidden(&server.hidden,e,true)
    for _ in 0..<50 {pair_frame(p)}
    if !testing.expect(t,core.has(&client.hidden,replica)) {return}
    retyped:=p.sessions[0].stats.retyped
    for hide in ([3]bool{false,true,false}) {
        render.set_hidden(&server.hidden,e,hide)
        for _ in 0..<6 {pair_frame(p)}
        testing.expect_value(t,core.has(&client.hidden,replica),hide)
        c:=&p.sessions[1]
        testing.expect(t,client_rollback(c,core.world_ref(client,&p.info),&p.apps[1],c.client.newest-8))
        testing.expect_value(t,core.has(&client.hidden,replica),hide)
    }
    testing.expect_value(t,p.sessions[0].stats.retyped,retyped)
}

@(test)
root_removals_reach_new_and_current_clients_in_registry_and_temporary_scenes :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    for scene_id in ([2]base.Asset_Id{LEVEL_A,{}}) {
        p:=new(Pair)
        defer free(p)
        if !pair_init(t,p,scene_id,scene_id) {return}
        defer pair_destroy(p)
        server,client:=&p.worlds[0],&p.worlds[1]
        for id in 1..=GONE_IDS+4 {
            pair_thing(server,&p.info,base.Entity_Id(id),id%2==0)
            pair_thing(client,&p.info,base.Entity_Id(id),false)
        }
        ref:=core.world_ref(server,&p.info)
        if scene_id=={} {world_seen(&p.sessions[0],ref)} else {
            server.root.changes+=1
            world_follow(&p.sessions[0],ref)
        }
        for id in 1..=GONE_IDS+2 {
            core.destroy(&server.entities,core.entity_of(&server.entities,base.Entity_Id(id)))
        }
        client.loading.phase=.Reading
        for _ in 0..<25 {pair_frame(p)}
        testing.expect(t,!p.sessions[1].client.answered)
        client.loading={}
        for _ in 0..<50 {pair_frame(p)}
        for id in 1..=GONE_IDS+2 {
            testing.expect_value(t,core.entity_of(&client.entities,base.Entity_Id(id)),core.NONE)
        }
        for id in GONE_IDS+3..=GONE_IDS+4 {
            key:=base.Entity_Id(id)
            testing.expect(t,core.entity_of(&client.entities,key)!=core.NONE)
            core.destroy(&server.entities,core.entity_of(&server.entities,key))
        }
        for _ in 0..<25 {pair_frame(p)}
        for id in GONE_IDS+3..=GONE_IDS+4 {
            testing.expect_value(t,core.entity_of(&client.entities,base.Entity_Id(id)),core.NONE)
        }
        for &problems in p.problems {testing.expect_value(t,problems.count,0)}
    }
}

@(test)
replicated_sources_keep_authored_attenuation_and_bare_spatial_defaults :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    e:=pair_thing(server,&p.info,17,true)
    bare:=pair_thing(server,&p.info,18,true)
    replica:=pair_thing(client,&p.info,17,false)
    local:=audio.AUDIO_SOURCE_DEFAULT
    local.max_distance,local.pan,local.priority=81,-0.25,99
    core.add(&client.sources,replica,local)
    source:=audio.AUDIO_SOURCE_DEFAULT
    source.sound,source.bus,source.spatial,source.loop=LEVEL_A,audio.BUS_MUSIC,true,true
    source.volume,source.pitch,source.plays,source.start_tick=0.75,1.25,7,2
    source.parameters[0]=0.625
    core.add(&server.sources,e,source)
    core.add(&server.sources,bare,source)
    for _ in 0..<60 {pair_frame(p)}
    dynamic_source,found:=core.get(&client.sources,core.entity_of(&client.entities,18))
    testing.expect(t,found && dynamic_source==source)
    r:=replica_with(&p.sessions[1],17)
    if !testing.expect(t,r!=nil) {return}
    testing.expect(t,p.sessions[1].protocol.types[r.type].max_bits<=8*wire.MAX_STATE_BYTES)
    for playing in ([3]bool{true,false,true}) {
        source.playing=playing
        source.plays+=1
        source.volume+=0.125
        source.pitch+=0.125
        source.start_tick=p.tick
        source.sound=LEVEL_B
        core.edit(&server.sources,e)^=source
        for _ in 0..<15 {pair_frame(p)}
        got,has:=core.get(&client.sources,replica)
        want:=source
        want.max_distance,want.pan,want.priority=local.max_distance,local.pan,local.priority
        testing.expect(t,has && got==want)
    }
}

@(test)
explicit_cues_follow_scope_skip_the_predicted_owner_and_ignore_replay :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server:=&p.worlds[0]
    p.shares[0].outbox=&server.outbox
    for _ in 0..<50 {pair_frame(p)}
    if !testing.expect_value(t,core.count(&server.nets),1) {return}
    body:=pair_thing(server,&p.info,17,true)
    core.edit(&server.seats,core.entity_at(&server.nets,0)).body=body
    unseen:=pair_thing(server,&p.info,18,true)
    core.edit(&server.objects,unseen).audience=.Near
    core.edit(&server.transforms,unseen).position.x=1000
    local_body:=pair_thing(server,&p.info,19,true)
    core.add(&server.seats,core.create(&server.entities),input.Seat{body=local_body})
    for _ in 0..<45 {pair_frame(p)}
    if !testing.expect(t,replica_with(&p.sessions[1],18)==nil) {return}
    at:=[3]f32{1.252,-4.5,7}
    testing.expect(t,play_sound(&server.outbox,LEVEL_A,at,audio.BUS_VOICE,0.5,1.5,body))
    testing.expect(t,play_sound(&server.outbox,LEVEL_B,about=body,skip_owner=true))
    testing.expect(t,play_sound(&server.outbox,LEVEL_B,about=unseen))
    testing.expect(t,play_sound(&server.outbox,LEVEL_A,about=local_body,skip_owner=true))
    testing.expect(t,play_sound(&server.outbox,LEVEL_A))
    testing.expect(t,!play_sound(&server.outbox,LEVEL_A,volume=3))
    index:=-1
    for m,i in p.info.messages {if m.type==Cue_Net {index=i}}
    heard:[2]audio.Sound_Requests
    defer for &sounds in heard {core.value_free(&sounds,type_info_of(audio.Sound_Requests))}
    for _ in 0..<40 {
        pair_frame(p)
        for &w,i in p.worlds {
            messages_fill(&p.sessions[i],&w.pending,&w.messages)
            inbox:=core.inbox(&w.messages,index,Cue_Net)
            ref:=core.world_ref(&w,&p.info)
            net_sound_cues(ref,inbox,&heard[i],w.time)
            net_sound_cues(ref,inbox,&heard[i],{resimulating=true})
        }
    }
    testing.expect_value(t,len(heard[0].queue.items),4)
    for r in heard[0].queue.items {testing.expect(t,r.by!=local_body)}
    if !testing.expect_value(t,len(heard[1].queue.items),3) {return}
    placed:=0
    for r in heard[1].queue.items {
        testing.expect_value(t,r.sound,LEVEL_A)
        if !r.placed {continue}
        placed+=1
        testing.expect(t,r.bus==audio.BUS_VOICE && abs(r.at.x-1.25)<0.001)
        testing.expect(t,abs(r.volume-0.5)<0.005 && abs(r.pitch-1.5)<0.005)
    }
    for r in heard[1].queue.items {testing.expect(t,r.placed || r.volume==1 && r.pitch==1,"what a cue leaves as it is arrives so")}
    testing.expect_value(t,placed,1)
}

// The document of the scene says what a client loads: what the world of the server lacks of it as
// the session opens, or as a saved game takes its place, goes from every client, and what was made
// in play is not of the scene.
@(test)
what_a_server_lost_of_its_scene_before_it_opened_or_was_restored_goes_from_its_clients :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    folder:=base.test_folder(t,"net-root-gone")
    if folder=="" {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    level:asset.Scene;asset.scene_init(&level,&types,LEVEL_A)
    for id in 1..=5 {asset.scene_entity_add(&level,base.Entity_Id(id),0,"Thing")}
    testing.expect_value(t,asset.scene_save(&level,fmt.tprintf("%s/level.scene",folder)),asset.Error.None)
    asset.scene_destroy(&level)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder,capacity=4})) {return}
    defer host.assets_destroy(&assets)
    for restored in ([2]bool{false,true}) {
        p:=new(Pair)
        defer free(p)
        if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
        defer pair_destroy(p)
        server,client:=&p.worlds[0],&p.worlds[1]
        for id in 1..=5 {pair_thing(client,&p.info,base.Entity_Id(id),false)}
        // Its own, which no scene has.
        pair_thing(client,&p.info,70,false)
        // 3 and 5 are gone already, and 60 was made in play.
        for id in ([]base.Entity_Id{1,2,4,60}) {pair_thing(server,&p.info,id,id==1)}
        p.sessions[0].assets=&assets
        ref:=core.world_ref(server,&p.info)
        if restored {
            // Clients that are in the world hear of the one a saved game brings.
            for _ in 0..<30 {pair_frame(p)}
            server.root.changes+=1
            for _ in 0..<30 {pair_frame(p)}
            if !testing.expect(t,len(client.scene_requests.queue.items)>0) {return}
            clear(&client.scene_requests.queue.items)
            client.root.changes+=1
        } else {world_seen(&p.sessions[0],ref)}
        for _ in 0..<80 {pair_frame(p)}
        expect :: proc(t:^testing.T,client:^Net_Test_World,ids:[]base.Entity_Id,restored:bool,at:string) {
            for id in ([]base.Entity_Id{1,2,3,4,5,70}) {
                has:=core.entity_of(&client.entities,id)!=core.NONE
                testing.expectf(t,has==slice.contains(ids,id),"%s, restored %v: %v is there %v",at,restored,id,has)
            }
        }
        expect(t,client,{1,2,4,70},restored,"on entering")
        testing.expect_value(t,len(p.sessions[0].server.root.values),3)
        core.destroy(&server.entities,core.entity_of(&server.entities,2))
        for _ in 0..<25 {pair_frame(p)}
        expect(t,client,{1,4,70},restored,"in play")
        for &problems in p.problems {testing.expect_value(t,problems.count,0)}
    }
}

@(private="file")
pair_part :: proc(w:^Net_Test_World,info:^core.World_Info,parent:core.Entity,name:string) -> core.Entity {
    e:=core.create(&w.entities)
    core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
    label:core.Name
    base.text_set(label.text[:],name)
    core.add(&w.names,e,label)
    core.add(&w.parents,e,core.Parent{entity=parent})
    core.settle(info,w,nil)
    return e
}

// A component that names a part of a replicated entity which does not replicate itself (the mesh
// of a body) names on each end the part it has there, found by its path. One nothing can name
// leaves the row the client has, and is a problem of the server; one that arrives later resolves
// as its prefab does.
@(test)
a_reference_to_a_part_of_an_object_names_the_same_part_on_every_end :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    for owned in ([2]bool{false,true}) {
        p:=new(Pair)
        defer free(p)
        if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
        defer pair_destroy(p)
        server,client:=&p.worlds[0],&p.worlds[1]
        prop:=pair_thing(server,&p.info,40,false)
        world_seen(&p.sessions[0],core.world_ref(server,&p.info))
        body,held:=pair_thing(server,&p.info,17,true),pair_thing(server,&p.info,18,true)
        first:=pair_part(server,&p.info,body,"Mesh")
        second:=pair_part(server,&p.info,body,"Mesh")
        hand:=pair_part(server,&p.info,second,"Hand")
        core.add(&server.values,held,Net_Test_Value{force=1,target=second})
        core.settle(&p.info,server,nil)
        // The handles of the client are others, and it lacks the hand until later.
        for _ in 0..<3 {core.create(&client.entities)}
        its_body,its_held:=pair_thing(client,&p.info,17,false),pair_thing(client,&p.info,18,false)
        its_first:=pair_part(client,&p.info,its_body,"Mesh")
        its_second:=pair_part(client,&p.info,its_body,"Mesh")
        its_prop:=pair_thing(client,&p.info,40,false)
        core.add(&client.values,its_held,Net_Test_Value{target=its_prop})
        core.settle(&p.info,client,nil)
        run :: proc(p:^Pair,ticks:int) {for _ in 0..<ticks {pair_frame(p,reconcile=true)}}
        run(p,50)
        if owned {
            if !testing.expect_value(t,core.count(&server.nets),1) {return}
            core.edit(&server.seats,core.entity_at(&server.nets,0)).body=held
            core.settle(&p.info,server,nil)
            run(p,30)
            r:=replica_with(&p.sessions[1],18)
            if !testing.expect(t,r!=nil && r.mode==.Predicted) {return}
        }
        value :: proc(p:^Pair,e:core.Entity) -> Net_Test_Value {
            row,found:=core.get(&p.worlds[1].values,e)
            return row if found else {force=-1}
        }
        testing.expect_value(t,value(p,its_held),Net_Test_Value{1,its_second})
        write :: proc(p:^Pair,e:core.Entity,row:Net_Test_Value) {
            core.edit(&p.worlds[0].values,e)^=row
            core.settle(&p.info,&p.worlds[0],nil)
            run(p,40)
        }
        write(p,held,{2,first})
        testing.expect_value(t,value(p,its_held),Net_Test_Value{2,its_first})
        // Not here yet: what the row names without an object stays, and the rest follows.
        write(p,held,{3,hand})
        testing.expect_value(t,value(p,its_held),Net_Test_Value{3,its_first})
        its_hand:=pair_part(client,&p.info,its_second,"Hand")
        run(p,40)
        testing.expect_value(t,value(p,its_held),Net_Test_Value{3,its_hand})
        for &problems in p.problems {testing.expect_value(t,problems.count,0)}
        // Of the scene: each end has its own, and what the client names stays.
        write(p,held,{4,prop})
        testing.expect_value(t,value(p,its_held),Net_Test_Value{4,its_hand})
        testing.expect_value(t,p.problems[0].count,0)
        // Made in play, and unknown to the clients.
        stray:=pair_part(server,&p.info,core.NONE,"Stray")
        write(p,held,{5,stray})
        testing.expect_value(t,value(p,its_held),Net_Test_Value{5,its_hand})
        testing.expect(t,core.problem_find(&p.problems[0],held,"net.reference")!=nil)
        // What cannot be taken corrects nothing.
        corrected:=p.sessions[1].stats.corrected
        write(p,held,{6,stray})
        testing.expectf(t,p.sessions[1].stats.corrected-corrected<=2,"owned %v: %d corrections",owned,p.sessions[1].stats.corrected-corrected)
        write(p,held,{7,body})
        testing.expect_value(t,value(p,its_held),Net_Test_Value{7,its_body})
        // Its row names an object now: it is no longer what its own prefab placed.
        write(p,held,{8,stray})
        testing.expect_value(t,value(p,its_held).force,f32(-1))
        write(p,held,{9,hand})
        testing.expect_value(t,value(p,its_held),Net_Test_Value{9,its_hand})
        testing.expect_value(t,p.problems[1].count,0)
    }
}

// A name from the wire is of any value: it finds a part or nothing.
@(test)
any_name_of_a_part_is_safe_to_look_for :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server:=&p.worlds[0]
    body:=pair_thing(server,&p.info,17,true)
    at:=body
    parts:[REFERENCE_DEPTH+2]core.Entity
    for &part in parts {
        at=pair_part(server,&p.info,at,"Bone")
        part=at
    }
    for _ in 0..<3 {pair_frame(p)}
    s:=&p.sessions[0]
    for part,i in parts {
        name:=reference_name(s,u64(part))
        testing.expectf(t,(name!=wire.UNREPLICATED)==(i<REFERENCE_DEPTH),"depth %d: %x",i+1,name)
        testing.expect_value(t,reference_user(s,name),u64(part) if i<REFERENCE_DEPTH else 0)
    }
    seed:=u64(1)
    for _ in 0..<4096 {
        seed=base.hash_combine(seed,0x9e3779b97f4a7c15)
        testing.expect_value(t,reference_user(s,seed|wire.REFERENCE_NAME),u64(0))
    }
    testing.expect_value(t,reference_user(s,wire.UNREPLICATED),u64(0))
}

// The visibility of a replica is that of the server when that changes, and what this client hides
// or shows by itself in between stays, through the states that arrive and through corrections.
@(test)
a_local_hide_stays_until_the_server_changes_the_visibility :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    for owned in ([2]bool{false,true}) {
        p:=new(Pair)
        defer free(p)
        if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
        defer pair_destroy(p)
        server,client:=&p.worlds[0],&p.worlds[1]
        e:=pair_thing(server,&p.info,17,true)
        replica:=pair_thing(client,&p.info,17,false)
        // Its pose goes in every tick.
        frames :: proc(p:^Pair,e:core.Entity,count:int) {
            for _ in 0..<count {
                core.edit(&p.worlds[0].transforms,e).position.y+=0.001
                pair_frame(p,reconcile=true)
            }
        }
        frames(p,e,50)
        if owned {
            if !testing.expect_value(t,core.count(&server.nets),1) {return}
            core.edit(&server.seats,core.entity_at(&server.nets,0)).body=e
            frames(p,e,30)
        }
        r:=replica_with(&p.sessions[1],17)
        if !testing.expect(t,r!=nil && r.mode==(owned?Mode.Predicted:Mode.Interpolated)) {return}
        render.set_hidden(&client.hidden,replica,true)
        frames(p,e,30)
        testing.expectf(t,core.has(&client.hidden,replica),"owned %v: hidden here alone",owned)
        c:=&p.sessions[1]
        testing.expect(t,client_rollback(c,core.world_ref(client,&p.info),&p.apps[1],c.client.newest-8))
        testing.expectf(t,core.has(&client.hidden,replica),"owned %v: and through a correction",owned)
        render.set_hidden(&client.hidden,replica,false)
        frames(p,e,20)
        for hide in ([3]bool{true,false,true}) {
            render.set_hidden(&server.hidden,e,hide)
            frames(p,e,20)
            testing.expectf(t,core.has(&client.hidden,replica)==hide,"owned %v: the server says %v",owned,hide)
        }
        render.set_hidden(&client.hidden,replica,false)
        frames(p,e,20)
        testing.expectf(t,!core.has(&client.hidden,replica),"owned %v: shown here alone",owned)
    }
}

// What both ends hide in the same tick, the client some ticks before it hears of it, never
// flickers: each change of the server is compared with what its tick had here.
@(test)
a_predicted_hide_is_confirmed_by_its_tick :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,LEVEL_A,LEVEL_A) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    e:=pair_thing(server,&p.info,17,true)
    replica:=pair_thing(client,&p.info,17,false)
    for _ in 0..<50 {pair_frame(p,reconcile=true)}
    if !testing.expect_value(t,core.count(&server.nets),1) {return}
    core.edit(&server.seats,core.entity_at(&server.nets,0)).body=e
    for _ in 0..<30 {pair_frame(p,reconcile=true)}
    r:=replica_with(&p.sessions[1],17)
    if !testing.expect(t,r!=nil && r.mode==.Predicted) {return}
    // Shorter than the way there and back, so states of the past arrive over each change.
    hidden_at :: proc(tick,start:u64) -> bool {return tick>=start && (tick-start)/4%2==0 && tick-start<32}
    start:=p.tick+LEAD+2
    corrected:=p.sessions[1].stats.corrected
    for _ in 0..<70 {
        render.set_hidden(&server.hidden,e,hidden_at(p.tick+1,start))
        render.set_hidden(&client.hidden,replica,hidden_at(p.tick+1+LEAD,start))
        core.settle(&p.info,server,nil);core.settle(&p.info,client,nil)
        pair_frame(p,reconcile=true)
        testing.expectf(t,core.has(&client.hidden,replica)==hidden_at(p.tick+LEAD,start),"tick %d of %d",p.tick+LEAD,start)
    }
    testing.expect_value(t,p.sessions[1].stats.corrected,corrected)
}

// What the server takes out of the scene that no replica stands for goes without the history of the
// predictions, and stays gone when a correction goes back to a tick that had it.
@(test)
a_scene_entity_that_goes_keeps_the_history_and_stays_gone_through_a_correction :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    p:=new(Pair)
    defer free(p)
    if !pair_init(t,p,{},{}) {return}
    defer pair_destroy(p)
    server,client:=&p.worlds[0],&p.worlds[1]
    body:=pair_thing(server,&p.info,17,true)
    pair_thing(client,&p.info,17,false)
    crate:=pair_thing(server,&p.info,5,false)
    its_crate:=pair_thing(client,&p.info,5,false)
    its_lid:=pair_part(client,&p.info,its_crate,"Lid")
    world_seen(&p.sessions[0],core.world_ref(server,&p.info))
    for _ in 0..<50 {pair_frame(p,reconcile=true)}
    if !testing.expect_value(t,core.count(&server.nets),1) {return}
    core.edit(&server.seats,core.entity_at(&server.nets,0)).body=body
    for _ in 0..<40 {pair_frame(p,reconcile=true)}
    s:=&p.sessions[1]
    c:=&s.client
    r:=replica_with(s,17)
    if !testing.expect(t,r!=nil && r.mode==.Predicted && c.any) {return}
    resets:=s.stats.history_resets
    core.destroy(&server.entities,crate)
    for _ in 0..<20 {
        if !core.alive(&client.entities,its_crate) {break}
        pair_frame(p,reconcile=true)
    }
    if !testing.expect(t,!core.alive(&client.entities,its_crate)) {return}
    testing.expect_value(t,s.stats.history_resets,resets)
    ref:=core.world_ref(client,&p.info)
    // The ticks that ran again have copies without it, and those before them with it.
    for back in ([]u32{4,4,10}) {
        testing.expect(t,client_rollback(s,ref,&p.apps[1],c.newest-back),"the history reaches back past the removal")
        testing.expect(t,!core.alive(&client.entities,its_crate) && !core.alive(&client.entities,its_lid))
        testing.expect_value(t,core.entity_of(&client.entities,5),core.NONE)
    }
    testing.expect(t,core.alive(&client.entities,r.entity) && c.any)
    testing.expect_value(t,c.gone_count,1)
    // What the history no longer reaches is forgotten as another goes; without room, the history goes.
    for _ in 0..<c.history+1 {pair_frame(p,reconcile=true)}
    scene_entity_gone(s,ref,pair_thing(client,&p.info,90,false))
    testing.expect_value(t,c.gone_count,1)
    for &gone in c.gone {gone.tick=c.newest}
    c.gone_count=len(c.gone)
    scene_entity_gone(s,ref,pair_thing(client,&p.info,91,false))
    testing.expect(t,c.gone_count==0 && !c.any)
    testing.expect_value(t,s.stats.history_resets,resets+1)
}
