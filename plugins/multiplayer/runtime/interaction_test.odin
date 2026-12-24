package multiplayer

import "core:slice"
import "core:testing"
import "mirai:core"
import input "mirai:engine/input"
import "mirai:engine/scene"
import "mirai:host"
import wire "mirai:net"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:transport"

@(private)
@(test_world)
Interaction_World :: struct {
    using world:Test_World,
    using net:Net_Test_Tables,
    stations:core.Table(scene.Interactable),
    actors:core.Table(scene.Interactor),
    states:core.Table(scene.Interaction_State),
    uses:scene.Interaction_Events,
    queries:core.World_Queries,
}

@(private="file") USE :: input.Action(3)
@(private="file") LEAD :: 5 // ticks the client runs ahead of the server

// Ticks an actor holds the action in, from the first to before the last.
@(private="file") Held :: [2]u64

@(private="file")
Interaction_Shared :: struct {
    using base:Net_Test_Shared,
    player,other:core.Entity,
    holds:[2]Held, // of the player and of the other
    told:[dynamic]scene.Interaction_Event, // what the ticks told as they ran the first time
}

@(private="file")
interaction_fixed :: proc(world,shared,editor,application:rawptr) {
    w:=cast(^Interaction_World)world
    sh:=cast(^Interaction_Shared)shared
    ref:=core.world_ref(w,sh.info)
    core.revisions_moved(w.storage_revisions[:])
    net_tick_head(ref,cast(^host.App)application,sh.session,&w.remote,nil,nil,sh.session.problems)
    core.settle(sh.info,w,nil)
    core.pose_targets_place(core.read(&w.replicas),&w.transforms,&w.places,nil)
    core.settle(sh.info,w,nil)
    // The player walks: the server says where it is each tick.
    if local:=core.edit(&w.transforms,sh.player);local!=nil && core.owned(&w.remotes,sh.player) {local.position.x=1+f32(w.time.tick)*.01}
    core.settle(sh.info,w,nil)
    for e,row in w.transforms.entities {core.add(&w.worlds,e,core.World_Transform{transform=mm.Transform(w.transforms.values[row])})}
    core.settle(sh.info,w,nil)
    input.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,nil)
    for actor,i in ([2]core.Entity{sh.player,sh.other}) {
        seat:=input.seat_of(core.ref(&w.seat_state),actor)
        if seat==core.NONE {continue}
        state:=input.seat_runtime_edit(&w.seat_runtime,seat)
        state.actions.count=u32(USE)+1
        state.actions.states[USE]={down=w.time.tick>=sh.holds[i][0] && w.time.tick<sh.holds[i][1],pressed=w.time.tick==sh.holds[i][0]}
    }
    from:=len(w.uses.items)
    view:=scene.Interaction_View{
        aims={core.ref(&w.seat_state),core.ref(&w.seat_runtime),core.read(&w.worlds),nil},
        parents=core.read(&w.parents),world=core.world_read(ref),queries=core.ref(&w.queries),remotes=core.read(&w.remotes),
    }
    scene.interaction_step(core.read(&w.stations),core.read(&w.actors),&w.states,&w.uses,view,w.time,sh.session.problems)
    if !w.time.resimulating {append(&sh.told,..w.uses.items[from:])}
    core.settle(sh.info,w,nil)
    net_tick_tail(ref,sh.session,&w.outbox,&w.made,sh.session.problems)
}

// The player of a client uses an exclusive station ahead of its server: what the client predicted
// is told once and goes on through the corrections of its body, also when the station does not
// replicate; what another player holds is busy as soon as it is known, and a hold the server
// refuses goes with the correction.
@(test)
a_predicted_hold_agrees_with_the_server_and_sees_who_holds_the_station :: proc(t:^testing.T) {
    F,S,C,X,B :: scene.Interaction_Kind.Focused,scene.Interaction_Kind.Started,scene.Interaction_Kind.Completed,scene.Interaction_Kind.Cancelled,scene.Interaction_Kind.Busy
    Case :: struct {name:string,holds:[2]Held,replicated,nudged:bool,told:[]scene.Interaction_Kind,holding,busy,corrected:bool}
    for c in ([]Case{
        {"held to its end",{{60,200},{}},true,false,{F,S,C},false,false,false},
        {"held through a correction",{{60,200},{}},true,true,{F,S,C},false,false,true},
        {"held through a correction, on a station of the scene",{{60,200},{}},false,true,{F,S,C},false,false,true},
        {"let go before the server is heard",{{60,62},{}},true,false,{F,S,X},false,false,false},
        {"let go before the server is heard, on a station of the scene",{{60,62},{}},false,false,{F,S,X},false,false,false},
        {"another holds it",{{60,200},{30,200}},true,false,{F,B},false,true,false},
        {"another took it first",{{60,200},{59,200}},true,false,{F,S},false,true,true},
    }) {
        info,ok:=test_info(t,Interaction_World)
        if !ok {return}
        defer test_info_destroy(&info)
        info.loops[.Game][.Fixed]=interaction_fixed
        worlds:=new([2]Interaction_World)
        defer free(worlds)
        shares:[2]Interaction_Shared
        apps:=make([]host.App,2)
        defer delete(apps)
        sessions:=make([]Net_Session,2)
        defer delete(sessions)
        problems:[2]core.Problems
        network:transport.Sim_Network
        if !testing.expect(t,transport.sim_init(&network,2,83)) {return}
        defer transport.sim_destroy(&network)
        for &w,i in worlds {
            if !testing.expect(t,net_test_init(&w,&info)) {return}
            w.network.role=i==0?.Server:.Client
            entities:[3]core.Entity
            for &e,k in entities {
                e=core.create(&w.entities)
                core.add(&w.identities,e,core.Id{base.Entity_Id(80+k)})
                core.add(&w.transforms,e,core.Transform{position={f32(k),0,0},rotation=1,scale={1,1,1}})
                if i==0 && (k>0 || c.replicated) {core.add(&w.objects,e,net_test_replicate(audience=.Always))}
            }
            station:=scene.INTERACTABLE_DEFAULT
            station.mode,station.exclusive,station.sight,station.reach=.Proximity,true,false,5
            station.hold_seconds=c.holds[1]=={}?.5:10
            core.add(&w.stations,entities[0],station)
            for e in entities[1:] {core.add(&w.actors,e,scene.Interactor{action=USE})}
            if i==1 {core.add(&w.seats,core.create(&w.entities),input.Seat{body=entities[1]})}
            core.settle(&info,&w,nil)
            shares[i]={info=&info,session=&sessions[i],player=entities[1],other=entities[2],holds=c.holds}
            apps[i]={info=&info,allocator=context.allocator,tick_dt=1.0/60,shared=&shares[i]}
            if !testing.expect(t,net_test_session(&sessions[i],&w,&info,&apps[i],&network,i,i==0?.Server:.Client)) {return}
            sessions[i].problems=&problems[i]
        }
        defer for &w in worlds {core.world_destroy(&info,.World,&w)}
        defer for &app in apps {host.app_world_scratch_free(&app);delete(app.worlds)}
        defer for &share in shares {delete(share.told)}
        defer for &session in sessions {session_destroy(&session)}
        server,client:=&worlds[0],&worlds[1]
        core.add(&server.seats,core.create(&server.entities),input.Seat{slot=1,body=shares[0].other})
        testing.expect_value(t,wire.host_connect(&sessions[1].host,transport.address_memory(0)),wire.Error.None)
        ref:=core.world_ref(client,&info)
        before:u64
        for tick in 1..=120 {
            now:=f64(tick)/60
            network.now=now
            for &session in sessions {wire.host_update(&session.host,now)}
            for &command in wire.host_poll(&sessions[0].host) {
                if command.kind==.Connected {net_test_own_in(server,shares[0].player,command.connection)}
            }
            client_commands(&sessions[1],ref,nil,apps[1].allocator,wire.host_poll(&sessions[1].host))
            client_reconcile(&sessions[1],ref,&apps[1],1.0/60)
            if tick==50 {
                before=sessions[1].stats.corrected
                clear(&shares[1].told)
                core.remove(&client.states,shares[1].player)
            }
            if tick==70 && c.nudged {core.edit(&server.transforms,shares[0].player).position.y+=1}
            for &w,i in worlds {
                core.settle(&info,&w,nil)
                w.time.tick=u64(tick+i*LEAD)
                interaction_fixed(&w,&shares[i],nil,&apps[i])
            }
            for &session in sessions {wire.host_update(&session.host,now)}
        }
        told:=make([dynamic]scene.Interaction_Kind,context.temp_allocator)
        for event in shares[1].told {
            testing.expectf(t,event.actor==shares[1].player,"%s: a client tells only what it decides",c.name)
            append(&told,event.kind)
        }
        testing.expectf(t,slice.equal(told[:],c.told),"%s: told %v, not %v",c.name,told[:],c.told)
        mine,_:=core.get(&client.states,shares[1].player)
        theirs,_:=core.get(&server.states,shares[0].player)
        testing.expectf(t,mine.hold.active==c.holding && mine.busy==c.busy && mine.hold==theirs.hold && mine.available==theirs.available,"%s: the client has %v and the server %v",c.name,mine,theirs)
        testing.expectf(t,(sessions[1].stats.corrected>before)==c.corrected,"%s: %d corrections",c.name,sessions[1].stats.corrected-before)
        if c.holds[1]!={} {
            seen,_:=core.get(&client.states,shares[1].other)
            testing.expectf(t,seen.hold.active && seen.target==core.entity_at(&client.stations,0),"%s: the client sees who holds it: %v",c.name,seen)
        }
        for &found in problems {
            for &p in core.problems_list(&found) {testing.expectf(t,false,"%s: %s",c.name,core.problem_text(&p))}
        }
    }
}

@(private="file")
net_test_own_in :: proc(w:^Interaction_World,e:core.Entity,connection:Connection) {
    seat:=core.create(&w.entities)
    core.add(&w.seats,seat,input.Seat{remote=true,body=e})
    core.add(&w.nets,seat,Net_Seat{connection=connection})
}
