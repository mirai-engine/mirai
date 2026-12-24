package multiplayer

import "core:testing"
import "mirai:core"
import inp "mirai:engine/input"
import scene "mirai:engine/scene"
import "mirai:host"
import wire "mirai:net"
import "mirai:transport"

// What a plugin that does not know the network writes, as foliage writes the
// instances taken out of a cell.
@(component,replicated="object")
Net_Test_Object :: struct {count:u32}

@(private)
@(test_world)
Object_World :: struct {
    using world:Test_World,
    using net:Net_Test_Tables,
    taken:core.Table(Net_Test_Object),
    anchors:core.Table(scene.Mover_State),
}

// An entity with a component declared replicated="object" and no Replicate
// is an object of the server to every connection, and a client gets it with
// its component and what changes in it later.
@(test)
an_entity_with_a_replicated_object_component_reaches_a_client :: proc(t:^testing.T) {
    info,described:=test_info(t,Object_World)
    if !described {return}
    defer test_info_destroy(&info)
    info.loops[.Game][.Fixed]=net_test_fixed
    worlds:[2]Object_World
    shares:[2]Net_Test_Shared
    apps:=make([]host.App,2)
    defer delete(apps)
    sessions:=make([]Net_Session,2)
    defer delete(sessions)
    for &world,index in worlds {
        net_test_init(&world,&info)
        shares[index].info=&info
        apps[index]={allocator=context.allocator,tick_dt=1.0/60,shared=&shares[index]}
    }
    defer for &world in worlds {core.world_destroy(&info,.World,&world)}
    server,client:=&worlds[0],&worlds[1]
    cell:=core.create(&server.entities)
    core.add(&server.identities,cell,core.Id{9})
    core.add(&server.transforms,cell,core.TRANSFORM_IDENTITY)
    core.add(&server.taken,cell,Net_Test_Object{count=2})
    anchor:=scene.Mover_State{
        origin=core.TRANSFORM_IDENTITY,anchor_tick=12,segment=1,progress=17,
        status=.Playing,destination=2,directed=true,triggered=true,
    }
    core.add(&server.anchors,cell,anchor)
    core.settle(&info,server,nil)
    network:transport.Sim_Network
    if !testing.expect(t,transport.sim_init(&network,2,9)) {return}
    defer transport.sim_destroy(&network)
    for &session,index in sessions {
        if !testing.expect(t,net_test_session(&session,&worlds[index],&info,&apps[index],&network,index,index==0?.Server:.Client)) {return}
    }
    defer for &session in sessions {session_destroy(&session)}
    problems:[2]core.Problems
    sessions[0].problems,sessions[1].problems=&problems[0],&problems[1]
    testing.expect_value(t,wire.host_connect(&sessions[1].host,transport.address_memory(0)),wire.Error.None)
    outbox:Net_Outbox;defer core.value_free(&outbox,type_info_of(Net_Outbox))
    taken :: proc(client:^Object_World) -> (count:u32,found:bool) {
        if core.count(&client.taken)==0 {return}
        return core.at(&client.taken,0).count,true
    }
    for tick in 1..<90 {
        now:=f64(tick)/60
        network.now=now
        for &session in sessions {wire.host_update(&session.host,now)}
        server_commands(&sessions[0],core.world_ref(server,&info),nil,wire.host_poll(&sessions[0].host),&server.remote)
        client_commands(&sessions[1],core.world_ref(client,&info),apps[1].assets,apps[1].allocator,wire.host_poll(&sessions[1].host))
        client_place(&sessions[1],core.world_ref(client,&info),wire.clock_interpolation_tick(&sessions[1].host,u32(tick)),nil,false)
        core.settle(&info,client,nil)
        switch tick {
        case 45:
            count,found:=taken(client)
            testing.expect(t,found && count==2,"the client has the entity with its component")
            config,replicated:=core.get(&server.objects,cell)
            testing.expect(t,replicated && config.audience==.Always && config.simulation==.Server)
            testing.expect(t,core.count(&client.anchors)==1 && core.at(&client.anchors,0)==anchor)
            anchor.anchor_tick,anchor.status,anchor.progress=45,.Paused,50
            core.edit(&server.anchors,cell)^=anchor
            core.edit(&server.taken,cell).count=3
        case 89:
            count,_:=taken(client)
            testing.expect_value(t,count,u32(3))
            testing.expect(t,core.count(&client.anchors)==1 && core.at(&client.anchors,0)==anchor)
        }
        core.settle(&info,server,nil)
        server_publish(&sessions[0],core.world_ref(server,&info),&outbox,u32(tick))
    }
    testing.expect_value(t,problems[0].count,0)
    testing.expect_value(t,problems[1].count,0)
}

@(private="file") CROWD :: 24 // more replicated components than sixteen fragments carry
@(private="file") CROWD_LEAD :: 5 // ticks the client runs ahead of the server

@(private)
@(test_world)
Crowd_World :: struct {
    using world:Test_World,
    using net:Net_Test_Tables,
    crowd:[24]core.Table(Net_Test_Late),
}
#assert(len(Crowd_World{}.crowd)==CROWD)

// Each component of what this end decides counts by its own step: only a replay of every tick
// from the state of the server gives what the server has.
@(private="file")
crowd_fixed :: proc(world,shared,editor,application:rawptr) {
    w:=cast(^Crowd_World)world
    sh:=cast(^Net_Test_Shared)shared
    ref:=core.world_ref(w,sh.info)
    core.revisions_moved(w.storage_revisions[:])
    net_tick_head(ref,cast(^host.App)application,sh.session,&w.remote,nil,nil,sh.session.problems)
    core.settle(sh.info,w,nil)
    core.pose_targets_place(core.read(&w.replicas),&w.transforms,&w.places,nil)
    inp.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,nil)
    for &table,k in w.crowd {
        for row in 0..<core.count(&table) {
            if core.owned(&w.remotes,core.entity_at(&table,row)) {core.edit_at(&table,row).level+=i32(k+1)}
        }
    }
    core.settle(sh.info,w,nil)
    net_tick_tail(ref,sh.session,&w.outbox,&w.made,sh.session.problems)
}

// An entity with more than sixteen replicated components arrives whole, each change of one travels,
// and what the server changes, turns off or takes from one past the sixteenth of a body the client
// predicts is corrected once, by going back and replaying all of them.
@(test)
an_entity_of_two_dozen_replicated_components_replicates_and_rolls_back :: proc(t:^testing.T) {
    info,described:=test_info(t,Crowd_World)
    if !described {return}
    defer test_info_destroy(&info)
    info.loops[.Game][.Fixed]=crowd_fixed
    worlds:=new([2]Crowd_World)
    defer free(worlds)
    shares:[2]Net_Test_Shared
    apps:=make([]host.App,2)
    defer delete(apps)
    sessions:=make([]Net_Session,2)
    defer delete(sessions)
    problems:[2]core.Problems
    network:transport.Sim_Network
    if !testing.expect(t,transport.sim_init(&network,2,31)) {return}
    defer transport.sim_destroy(&network)
    for &w,i in worlds {
        if !testing.expect(t,net_test_init(&w,&info)) {return}
        w.network.role=i==0?.Server:.Client
        shares[i]={info=&info,session=&sessions[i]}
        apps[i]={info=&info,allocator=context.allocator,tick_dt=1.0/60,shared=&shares[i]}
        if !testing.expect(t,net_test_session(&sessions[i],&w,&info,&apps[i],&network,i,i==0?.Server:.Client)) {return}
        sessions[i].problems=&problems[i]
    }
    defer for &w in worlds {core.world_destroy(&info,.World,&w)}
    defer for &app in apps {host.app_world_scratch_free(&app);delete(app.worlds)}
    defer for &session in sessions {session_destroy(&session)}
    server,client:=&worlds[0],&worlds[1]
    body,seat:=core.create(&server.entities),core.create(&server.entities)
    core.add(&server.transforms,body,core.TRANSFORM_IDENTITY)
    core.add(&server.objects,body,net_test_replicate(audience=.Always))
    core.add(&server.seats,seat,inp.Seat{remote=true,body=body})
    for &table,k in server.crowd {core.add(&table,body,Net_Test_Late{i32(k)*100})}
    core.settle(&info,server,nil)
    testing.expect_value(t,wire.host_connect(&sessions[1].host,transport.address_memory(0)),wire.Error.None)
    s,c:=&sessions[0],&sessions[1]
    // What the client has of each component, at its tick, is what the server will have then.
    agrees :: proc(t:^testing.T,when_:int,server,client:^Crowd_World,lacks:=-1,off:=-1) {
        for &table,k in server.crowd {
            if !testing.expectf(t,len(client.crowd[k].entities)==(k==lacks?0:1),"tick %d: component %d is there %d times",when_,k,len(client.crowd[k].entities)) || k==lacks {continue}
            theirs:=table.values[0].level+i32(k==off?0:CROWD_LEAD*(k+1))
            testing.expectf(t,client.crowd[k].values[0].level==theirs,"tick %d: component %d has %d and the server will have %d",when_,k,client.crowd[k].values[0].level,theirs)
            testing.expectf(t,(core.count(&client.crowd[k])==0)==(k==off),"tick %d: component %d is on: %v",when_,k,core.count(&client.crowd[k])!=0)
        }
    }
    corrected:u64
    for tick in 1..=160 {
        now:=f64(tick)/60
        network.now=now
        for &session in sessions {wire.host_update(&session.host,now)}
        commands:=wire.host_poll(&s.host)
        for command in commands {
            if command.kind==.Connected {core.add(&server.nets,seat,Net_Seat{connection=command.connection})}
        }
        server_commands(s,core.world_ref(server,&info),nil,commands,&server.remote)
        client_commands(c,core.world_ref(client,&info),nil,apps[1].allocator,wire.host_poll(&c.host))
        client_reconcile(c,core.world_ref(client,&info),&apps[1],1.0/60)
        switch tick {
        case 60:
            agrees(t,tick,server,client)
            corrected=c.stats.corrected
            core.edit(&server.crowd[20],body).level+=1000
        case 90:
            testing.expect(t,c.stats.corrected==corrected+1 && c.stats.resimulated>0,"one change is one correction")
            agrees(t,tick,server,client)
            core.disable(&server.crowd[17],body)
        case 120:
            agrees(t,tick,server,client,off=17)
            core.remove(&server.crowd[22],body)
        case 140:
            agrees(t,tick,server,client,lacks=22,off=17)
            corrected=c.stats.corrected
        case 160:
            agrees(t,tick,server,client,lacks=22,off=17)
            testing.expectf(t,c.stats.corrected==corrected,"%d corrections of what it lost already",c.stats.corrected-corrected)
        }
        for &w,i in worlds {
            core.settle(&info,&w,nil)
            w.time.tick=u64(tick+i*CROWD_LEAD)
            crowd_fixed(&w,&shares[i],nil,&apps[i])
        }
        for &session in sessions {wire.host_update(&session.host,now)}
    }
    for &found in problems {
        for &p in core.problems_list(&found) {testing.expectf(t,false,"%s",core.problem_text(&p))}
    }
}
