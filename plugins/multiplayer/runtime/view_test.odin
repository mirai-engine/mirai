package multiplayer

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:core"
import cam "mirai:engine/camera"
import inp "mirai:engine/input"
import "mirai:engine/render"
import "mirai:host"
import wire "mirai:net"
import "mirai:transport"
import phys "plugins:physics/runtime"
import mm "mirai:std/math"

// The test world of this package with the cameras a seat sees its body through.
@(private)
@(test_world)
View_Net_World :: struct {
    using world:Test_World,
    using net:Net_Test_Tables,
    follows:core.Table(cam.Camera_Follow),
    cameras:core.Table(render.Camera),
    shown:cam.Cameras,
    slot_views:inp.Slot_Views,
    run:inp.Run_Players,
    placed:struct {tick:u64,yaw:f32}, // in that tick, what owns the body puts it facing that way, as locomotion takes a core.place
}

@(private="file") VIEW_MOVE :: inp.Action(0)
@(private="file") VIEW_LOOK :: inp.Action(1)
@(private="file") VIEW_SPEED :: f32(3) // m/s a body goes at a whole move

// A tick of an end as the loop runs it: the network, the seats, what they ask
// of their bodies through the cameras they see, and a body that goes where
// its Move_Input asks, where this end decides it.
@(private="file")
view_net_fixed :: proc(world,shared,editor,application:rawptr) {
    w:=cast(^View_Net_World)world
    sh:=cast(^Net_Test_Shared)shared
    app:=cast(^host.App)application
    ref:=core.world_ref(w,sh.info)
    core.revisions_moved(w.storage_revisions[:])
    net_tick_head(ref,app,sh.session,&w.remote,nil,nil,sh.session.problems)
    core.settle(sh.info,w,nil)
    core.pose_targets_place(core.read(&w.replicas),&w.transforms,&w.places,nil)
    net_seats({entities=&w.entities},&w.seats,&w.nets,&w.players,&w.seat_runtime,&w.absents,&w.disabled,&w.objects,&w.transforms,nil,core.read(&w.links),core.read(&w.remotes),
        core.ref(&w.bindings),core.ref(&w.seat_state),core.ref(&w.remote),core.ref(&w.network),{},{},w.time)
    core.settle(sh.info,w,nil)
    inp.input_seat_index(core.ref(&w.entities),core.read(&w.seats),&w.seat_state,nil)
    net_input_take(sh.session,core.read(&w.seats),&w.seat_runtime,w.time)
    inp.input_seats({entities=&w.entities},app,&w.seats,&w.seat_state,&w.run,&w.seat_runtime,w.input,core.ref(&w.slot_views),core.ref(&w.bindings),core.ref(&w.network),nil,w.time)
    net_input_delay(sh.session,core.read(&w.seats),&w.seat_runtime,&w.cursors,&w.move_inputs,core.ref(&w.bindings),w.time,sh.session.problems)
    core.settle(sh.info,w,nil)
    core.hierarchy_settle(&w.hierarchy,core.read(&w.parents),&w.entities)
    seats:=core.read(&w.seats)
    cam.camera_drive(&w.move_inputs,
        {state=core.ref(&w.seat_state),runtime=core.ref(&w.seat_runtime),seats=seats,base=VIEW_MOVE},
        {state=core.ref(&w.seat_state),runtime=core.ref(&w.seat_runtime),seats=seats,base=VIEW_LOOK},
        core.ref(&w.bindings),
        {sight={shown=core.ref(&w.shown),seats=seats,seat_state=core.ref(&w.seat_state),cameras=core.read(&w.cameras),hierarchy=core.ref(&w.hierarchy),worlds=core.read(&w.worlds)},
         follows=core.read(&w.follows),parents=core.read(&w.parents),locals=core.read(&w.transforms),verticals=core.read(&w.verticals)},
        core.read(&w.remotes),sh.session.problems,app)
    core.settle(sh.info,w,nil)
    remote_look(sh.session,&w.remote,seats,core.read(&w.nets),&w.move_inputs,&w.cursors,w.time)
    for row in 0..<core.count(&w.move_inputs) {
        e:=core.entity_at(&w.move_inputs,row)
        if !core.owned(core.read(&w.remotes),e) {continue}
        if placed:=core.edit(&w.transforms,e);placed!=nil {placed.position+=core.at(&w.move_inputs,row).move*VIEW_SPEED*w.time.dt}
    }
    if w.placed.tick!=0 && w.placed.tick==w.time.tick {
        for row in 0..<core.count(&w.move_inputs) {
            e:=core.entity_at(&w.move_inputs,row)
            if !core.owned(core.read(&w.remotes),e) {continue}
            core.edit_at(&w.move_inputs,row).look_yaw=w.placed.yaw
            if placed:=core.edit(&w.transforms,e);placed!=nil {placed.position.y=3;placed.rotation=mm.quat_axis_angle({0,1,0},w.placed.yaw)}
        }
    }
    looks_given(sh.session,&w.remote,seats,core.read(&w.nets),core.read(&w.move_inputs),&w.cursors,w.time)
    core.settle(sh.info,w,nil)
    outbox:Net_Outbox
    net_tick_tail(ref,sh.session,&outbox,&w.made,sh.session.problems)
    core.value_free(&outbox,type_info_of(Net_Outbox))
}

// A server and a client over a simulated link, whose player drives a body of
// the scene, seen through a camera that follows it as given.
@(private="file")
View_Net_Test :: struct {
    info:core.World_Info,
    worlds:[2]View_Net_World, // the server's and the client's
    shares:[2]Net_Test_Shared,
    apps:[2]host.App,
    sessions:[2]Net_Session,
    problems:[2]core.Problems,
    bodies,eyes:[2]core.Entity,
    network:transport.Sim_Network,
    linked:bool,
    connected:Connection,
}

// impaired: the link of the client loses and reorders; else it takes 30 ms each way.
@(private="file")
view_net_init :: proc(t:^testing.T,f:^View_Net_Test,follow:cam.Camera_Follow,impaired:bool) -> bool {
    f.info=test_info(t,View_Net_World) or_return
    f.info.loops[.Game][.Fixed]=view_net_fixed
    for &world,index in f.worlds {
        net_test_init(&world,&f.info)
        world.network.role=index==0?.Server:.Client
        inp.input_map_action(&world.bindings,VIEW_MOVE,.Axis2)
        inp.input_map_bind(&world.bindings,VIEW_MOVE,inp.binding_keys(.A,.D,.S,.W))
        inp.input_map_action(&world.bindings,VIEW_LOOK,.Axis2)
        inp.input_map_bind(&world.bindings,VIEW_LOOK,inp.binding_mouse_delta())
        inp.input_map_compile(&world.bindings)
        // The body of the scene, which the client takes as the replica of the server's, and a camera of each end.
        body,eye:=core.create(&world.entities),core.create(&world.entities)
        core.add(&world.identities,body,core.Id{1})
        core.add(&world.transforms,body,core.TRANSFORM_IDENTITY)
        core.add(&world.move_inputs,body,inp.Move_Input{})
        core.add(&world.parents,eye,core.Parent{entity=body})
        core.add(&world.transforms,eye,core.TRANSFORM_IDENTITY)
        core.add(&world.cameras,eye,render.CAMERA_DEFAULT)
        core.add(&world.follows,eye,follow)
        f.bodies[index],f.eyes[index]=body,eye
        core.settle(&f.info,&world,nil)
        f.shares[index].info=&f.info
        f.apps[index]={info=&f.info,allocator=context.allocator,tick_dt=1.0/60,shared=&f.shares[index]}
    }
    f.linked=transport.sim_init(&f.network,2,77)
    if !testing.expect(t,f.linked) {return false}
    for &session,index in f.sessions {
        exchange:=transport.sim_transport(&f.network,index)
        session.wanted.stepped=true
        if impaired && index==1 {
            conditions:=transport.Link_Conditions{latency=0.035,jitter=0.008,loss=0.015}
            if !testing.expect(t,transport.conditioner_init(&session.conditioner,exchange,conditions)) {return false}
            session.conditioner.clock=&session.now
            exchange=transport.conditioner_transport(&session.conditioner)
        }
        if !testing.expect(t,net_test_session(&session,&f.worlds[index],&f.info,&f.apps[index],&f.network,index,index==0?.Server:.Client,exchange)) {return false}
        session.look_action,session.problems=VIEW_LOOK,&f.problems[index]
        f.shares[index].session=&session
    }
    testing.expect_value(t,wire.host_connect(&f.sessions[1].host,transport.address_memory(0)),wire.Error.None)
    if !impaired {for &endpoint in f.network.endpoints {endpoint.line.conditions={latency=0.03}}}
    return true
}

@(private="file")
view_net_destroy :: proc(f:^View_Net_Test) {
    for &session in f.sessions {session_destroy(&session)}
    if f.linked {transport.sim_destroy(&f.network)}
    for &share in f.shares {phys.collider_meshes_free(&share.colliders)}
    for &app in f.apps {host.app_world_scratch_free(&app);delete(app.worlds)}
    for &world in f.worlds {core.world_destroy(&f.info,.World,&world)}
    test_info_destroy(&f.info)
}

// What a frame takes from the network before its tick; driving: the seat of the client drives the body.
@(private="file")
view_net_receive :: proc(f:^View_Net_Test,tick:int) -> (driving:bool) {
    server,client:=&f.worlds[0],&f.worlds[1]
    f.network.now=f64(tick)/60
    for &session,i in f.sessions {session_clock(&session,&f.apps[i],f64(f.apps[i].tick_dt));wire.host_update(&session.host,session.now)}
    server_commands(&f.sessions[0],core.world_ref(server,&f.info),nil,wire.host_poll(&f.sessions[0].host),&server.remote)
    for event in net_test_arrived(&f.sessions[0]) {
        if event.kind!=.Connected {continue}
        // The server seats the player of the connection in the body, which every client sees.
        f.connected=event.connection
        seat:=core.create(&server.entities)
        core.add(&server.seats,seat,inp.Seat{remote=true,body=f.bodies[0]})
        core.add(&server.nets,seat,Net_Seat{connection=f.connected})
        core.add(&server.transforms,seat,core.TRANSFORM_IDENTITY)
        for e in ([2]core.Entity{seat,f.bodies[0]}) {core.add(&server.objects,e,net_test_replicate(audience=.Always))}
        core.settle(&f.info,server,nil)
    }
    client_commands(&f.sessions[1],core.world_ref(client,&f.info),f.apps[1].assets,f.apps[1].allocator,wire.host_poll(&f.sessions[1].host))
    client_reconcile(&f.sessions[1],core.world_ref(client,&f.info),&f.apps[1],1.0/60)
    own:=inp.local_seat(core.read(&client.seats),0)
    return own!=core.NONE && inp.body_of(core.read(&client.seats),own)==f.bodies[1]
}

VIEW_LEAD :: 8 // ticks the client of these tests runs ahead of the server

@(private="file")
view_net_tick :: proc(f:^View_Net_Test,tick:int) {
    for &world,index in f.worlds {
        core.settle(&f.info,&world,nil)
        world.time.tick=u64(tick+index*VIEW_LEAD)
        view_net_fixed(&world,&f.shares[index],nil,&f.apps[index])
    }
    for &session,i in f.sessions {session_clock(&session,&f.apps[i],0);wire.host_update(&session.host,session.now)}
}

// A player at a client turns its Third_Person camera, a free Orbit, a quarter
// turn to the right and holds forward: where the server and a tick the client
// runs again move its body is where the camera of that player looked, the view
// its client sent with its actions, whatever the cameras of each end did. Its
// body goes along +X on both ends and they agree, without a correction: the
// client notes none and ran nothing again, and both ends measure their link.
@(test)
a_free_orbit_turned_by_its_player_moves_the_body_alike_on_both_ends :: proc(t:^testing.T) {
    for impaired in ([]bool{false,true}) {view_net_orbit(t,impaired)}
}

@(private)
view_net_orbit :: proc(t:^testing.T,impaired:bool) {
    third:=cam.camera_preset(.Third_Person).follow
    if !testing.expect(t,third.mode==.Orbit && third.turn && !third.aim,"Third_Person is a free Orbit") {return}
    f:=new(View_Net_Test)
    defer free(f)
    defer view_net_destroy(f)
    if !view_net_init(t,f,third,impaired) {return}
    // As its late step left it: the camera of the client turned a quarter to the right, the server's never.
    for &world,index in f.worlds {
        turned:=index==1?mm.quat_axis_angle({0,1,0},-math.PI/2):mm.QUAT_IDENTITY
        core.add(&world.worlds,f.eyes[index],core.World_Transform{transform={rotation=turned,scale=1}})
        core.settle(&f.info,&world,nil)
    }
    server,client:=&f.worlds[0],&f.worlds[1]
    drove,held:=0,0
    // A quarter turn to the right, a little up, from a camera behind and above the body.
    sent:=inp.Seat_View{yaw=-math.PI/2,pitch=0.25,eye={0,1.5,2},kind=.Apart}
    for tick in 1..<360 {
        driving:=view_net_receive(f,tick)
        // Once its seat drives its body and its input delay settled, the player holds forward for a
        // second, through the turned camera.
        client.input.keys_down={}
        client.slot_views.views[0]={}
        if driving {
            client.slot_views.views[0]=sent
            drove+=1
            if drove>60 && held<60 {
                client.input.keys_down={.W}
                held+=1
            }
        }
        view_net_tick(f,tick)
    }
    testing.expect(t,f.connected!=0 && f.sessions[1].status==.Connected)
    testing.expect_value(t,held,60)
    server_pose,_:=core.get(&server.transforms,f.bodies[0])
    client_pose,_:=core.get(&client.transforms,f.bodies[1])
    // A second at VIEW_SPEED along +X, the input delay and the lead aside.
    testing.expectf(t,server_pose.position.x>0.8*VIEW_SPEED && abs(server_pose.position.z)<0.01,"the server moved the body along where its player looked: %v",server_pose.position)
    testing.expectf(t,linalg.length(server_pose.position-client_pose.position)<0.01,"server %v client %v",server_pose.position,client_pose.position)
    // The server aims for the remote seat along the view its client sent, from where its camera was,
    // as the client aims for its own: its cameras never turned.
    aim_of :: proc(w:^View_Net_World,body:core.Entity) -> (origin,direction:[3]f32,ok:bool) {
        origin,direction,_,ok=inp.aim({core.ref(&w.seat_state),core.ref(&w.seat_runtime),core.read(&w.worlds),core.read(&w.verticals)},body)
        return
    }
    // Where each body is, as propagation leaves it.
    for &world,index in f.worlds {
        pose,_:=core.get(&world.transforms,f.bodies[index])
        core.add(&world.worlds,f.bodies[index],core.World_Transform{transform={position=pose.position,rotation=pose.rotation,scale=1}})
        core.settle(&f.info,&world,nil)
    }
    server_origin,server_direction,server_aimed:=aim_of(server,f.bodies[0])
    client_origin,client_direction,client_aimed:=aim_of(client,f.bodies[1])
    server_body,_:=core.get(&server.worlds,f.bodies[0])
    wanted:=[3]f32{math.cos(sent.pitch),math.sin(sent.pitch),0}
    testing.expectf(t,server_aimed && linalg.length(server_direction-wanted)<1e-3,"the server aims along the sent view: %v, not %v",server_direction,wanted)
    testing.expectf(t,linalg.length(server_origin-(server_body.position+sent.eye))<0.01,"the server aims from the sent eye: %v from the body at %v",server_origin,server_body.position)
    testing.expectf(t,client_aimed && linalg.length(client_direction-server_direction)<1e-3 && linalg.length(client_origin-server_origin)<0.02,"both ends aim alike: client %v %v, server %v %v",client_origin,client_direction,server_origin,server_direction)
    testing.expect_value(t,f.sessions[1].stats.corrected,u64(0))
    testing.expect(t,f.sessions[1].stats.confirmed>0,"the client compared its prediction")
    testing.expect_value(t,f.sessions[1].diagnostics.correction_count,u64(0))
    testing.expect_value(t,f.sessions[1].diagnostics.resimulation_count,u64(0))
    for &session,index in f.sessions {
        out:[4]Link_Stats
        seen:=links(&session,out[:])
        if !testing.expectf(t,len(seen)==1,"end %d has %d links",index,len(seen)) {continue}
        link:=seen[0]
        testing.expect_value(t,session.now,359*f64(f.apps[index].tick_dt))
        if impaired {
            testing.expectf(t,link.rtt>0.05 && link.loss<0.1,"end %d: rtt %v loss %v",index,link.rtt,link.loss)
            continue
        }
        // 30 ms each way, measured on frames of 1/60 s.
        testing.expectf(t,link.rtt>0.05 && link.rtt<0.1 && link.jitter>=0 && link.jitter<0.05,"end %d: rtt %v jitter %v",index,link.rtt,link.jitter)
        testing.expectf(t,link.loss>=0 && link.loss<=0.01,"end %d: loss %v on a link that loses nothing",index,link.loss)
    }
    testing.expect_value(t,f.problems[0].count,0)
    testing.expect_value(t,f.problems[1].count,0)
}

// The server places the body of a player at a client (core.place) facing another way: the client looks that way
// from then on, with what its player turned since, and both ends agree. A place both ends do in the same tick, as a
// portal, is no correction and turns the look once.
@(test)
a_place_of_the_server_turns_the_look_of_its_player :: proc(t:^testing.T) {
    TURN :: f32(4)   // points of mouse a tick
    PLACED :: f32(2) // yaw
    Case :: struct {impaired,turning,both:bool}
    for c in ([]Case{{},{turning=true},{impaired=true},{impaired=true,turning=true},{both=true},{turning=true,both=true}}) {
        f:=new(View_Net_Test)
        defer free(f)
        defer view_net_destroy(f)
        if !view_net_init(t,f,cam.camera_preset(.First_Person).follow,c.impaired) {return}
        server,client:=&f.worlds[0],&f.worlds[1]
        PLACE :: 160
        turned:f32
        corrected:u64
        look :: proc(w:^View_Net_World,body:core.Entity) -> f32 {
            move,_:=core.get(&w.move_inputs,body)
            return move.look_yaw
        }
        for tick in 1..<300 {
            driving:=view_net_receive(f,tick)
            client.input.mouse_delta={}
            if driving && c.turning && tick>100 && tick<220 {
                client.input.mouse_delta.x=TURN
                // The input of a tick of the client acts in a later one of both ends.
                if tick>=PLACE {turned-=TURN*inp.LOOK_SPEED}
            }
            if tick==PLACE-10 {corrected=f.sessions[1].stats.corrected}
            for &world,index in f.worlds {world.placed=index==0 || c.both?{PLACE,PLACED}:{}}
            view_net_tick(f,tick)
            // The looks its client sent before it knew do not turn it back.
            if tick>=PLACE && !c.turning && abs(mm.angle_wrap(look(server,f.bodies[0])-PLACED))>2e-3 {
                testing.expectf(t,false,"%v: %d ticks after, the server looks at %v",c,tick-PLACE,look(server,f.bodies[0]))
                break
            }
            if tick==PLACE+60 && !c.turning {
                testing.expectf(t,abs(mm.angle_wrap(look(client,f.bodies[1])-PLACED))<2e-3,"%v: a second after, the client looks at %v",c,look(client,f.bodies[1]))
            }
        }
        testing.expect(t,f.connected!=0 && f.sessions[1].status==.Connected)
        ends:=[2]f32{look(server,f.bodies[0]),look(client,f.bodies[1])}
        testing.expectf(t,abs(mm.angle_wrap(ends[0]-ends[1]))<2e-3,"%v: the server looks at %v and the client at %v",c,ends[0],ends[1])
        // The mouse of the ticks on their way at the place belongs to either side of it.
        testing.expectf(t,abs(mm.angle_wrap(ends[0]-PLACED-turned))<TURN*inp.LOOK_SPEED*16+2e-3,"%v: it ends looking at %v, placed at %v and turned %v since",c,ends[0],PLACED,turned)
        if c.both {testing.expectf(t,f.sessions[1].stats.corrected==corrected,"%v: %d corrections",c,f.sessions[1].stats.corrected-corrected)}
        for &found,i in f.problems {testing.expectf(t,found.count==0,"%v: end %d has %d problems",c,i,found.count)}
    }
}

@(test)
continuous_first_person_look_over_wan :: proc(t:^testing.T) {
    f:=new(View_Net_Test)
    defer free(f)
    defer view_net_destroy(f)
    if !view_net_init(t,f,cam.camera_preset(.First_Person).follow,false) {return}
    for &endpoint in f.network.endpoints {
        endpoint.line.conditions={latency=0.06,jitter=0.03,loss=0.02}
    }
    client,s:=&f.worlds[1],&f.sessions[1]
    client.time.tick=1
    client.frame.dt=1.0/60
    previous:f32
    ticks,uneven,waits,missed:=0,0,0,0
    for frame in 1..=720 {
        driving:=view_net_receive(f,frame)
        client_clock(s,core.world_ref(client,&f.info),&f.apps[1])
        server:=&f.worlds[0]
        server.time.tick=u64(frame)
        if frame==500 {
            testing.expect_value(t,s.stats.corrected,u64(0))
            // Force a real position correction while the mouse keeps turning.
            core.edit(&server.transforms,f.bodies[0]).position.y+=1
        }
        core.settle(&f.info,server,nil)
        view_net_fixed(server,&f.shares[0],nil,&f.apps[0])
        if frame>120 {
            if !testing.expect(t,driving) {return}
            client.input.mouse_delta.x=4
            client.input.keys_down={.W}
            if client.frame.dilation<=-1 {waits+=1}
            if entry:=remote_entry(&server.remote,f.connected);entry!=nil && entry.status!=.Fresh {
                missed+=1
            }
        }
        client.frame.accumulator+=f64(client.frame.dt)*(1+f64(client.frame.dilation))
        for client.frame.accumulator>=f64(client.frame.dt) {
            client.frame.accumulator-=f64(client.frame.dt)
            core.settle(&f.info,client,nil)
            view_net_fixed(client,&f.shares[1],nil,&f.apps[1])
            client.time.tick+=1
            move,_:=core.get(&client.move_inputs,f.bodies[1])
            if frame>120 {
                ticks+=1
                delta:=mm.angle_wrap(previous-move.look_yaw)
                if ticks>int(s.host.front.clock.input_delay) && abs(delta-4*inp.LOOK_SPEED)>0.0001 {
                    uneven+=1
                }
            }
            previous=move.look_yaw
        }
        for &session in f.sessions {wire.host_update(&session.host,session.now)}
    }
    testing.expect(t,ticks>580 && missed>0 && s.stats.confirmed>0)
    testing.expect_value(t,waits,0)
    testing.expect_value(t,uneven,0)
    testing.expect(t,s.stats.resimulated>0)
    position,_:=core.get(&client.transforms,f.bodies[1])
    testing.expect_value(t,position.position.y,f32(1))
}
