package multiplayer

import "core:math"
import "core:mem"
import "core:testing"
import "mirai:core"
import inp "mirai:engine/input"
import "mirai:host"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:transport"

// With an input delay of three ticks, a button pressed in tick 5 is what the
// client sends for tick 8, and its seat acts on it in tick 8, with the edge
// of that tick; a tick that runs again acts on the same.
@(test)
an_input_delay_acts_on_what_the_devices_gave_that_many_ticks_ago :: proc(t:^testing.T) {
    info,described:=net_test_info(t)
    if !described {return}
    defer test_info_destroy(&info)
    w:Net_Test_World
    net_test_init(&w,&info)
    defer core.world_destroy(&info,.World,&w)
    seat:=net_test_player(&w,&info)
    s:Net_Session
    s.host_ready,s.mode,s.host.front.clock.input_delay=true,.Client,3
    s.client.taken=make([]Taken,16);defer delete(s.client.taken)
    fire :: proc(w:^Net_Test_World,seat:core.Entity) -> inp.Action_State {return inp.seat_action(core.ref(&w.seat_runtime),seat,NET_TEST_FIRE)}
    tick :: proc(s:^Net_Session,w:^Net_Test_World,at:u64,down:bool,again:=false) {
        w.time.tick,w.time.resimulating=at,again
        w.input.gamepads[0]={connected=true,down=down?{.South}:{}}
        net_input_take(s,core.read(&w.seats),&w.seat_runtime,w.time)
        net_test_feed(w)
        net_input_delay(s,core.read(&w.seats),&w.seat_runtime,&w.cursors,&w.move_inputs,core.ref(&w.bindings),w.time,nil)
    }
    for at in u64(1)..=12 {
        tick(&s,&w,at,at==5 || at==6)
        state:=fire(&w,seat)
        testing.expectf(t,state.down==(at==8 || at==9) && state.pressed==(at==8) && state.released==(at==10),"tick %d: down %v, pressed %v, released %v",at,state.down,state.pressed,state.released)
        sent:=s.client.taken[at%16].actions
        testing.expectf(t,(sent.down&inp.action_bit(NET_TEST_FIRE)!=0)==(at==5 || at==6),"tick %d sends %v for tick %d",at,sent.down,at+3)
    }
    // Tick 12 again, as a correction runs it, with other devices: it acts on what it acted on, and takes nothing.
    before,taken:=fire(&w,seat),s.client.taken[12]
    tick(&s,&w,12,true,again=true)
    testing.expect(t,fire(&w,seat)==before && s.client.taken[12]==taken)
}

// The look a client sends is the one it had look_behind ticks before the tick
// of its input: the server compares it with the look it had then, so a turn
// the server lost is put right once, and the turns since stay.
@(test)
a_look_of_some_ticks_ago_corrects_the_look_of_the_server_once :: proc(t:^testing.T) {
    for behind in ([2]u8{0,3}) {
        info,described:=net_test_info(t)
        if !described {return}
        defer test_info_destroy(&info)
        w:Net_Test_World
        net_test_init(&w,&info)
        defer core.world_destroy(&info,.World,&w)
        connection:=Connection(base.handle_make(1,1))
        body:=core.create(&w.entities)
        core.add(&w.move_inputs,body,inp.Move_Input{})
        net_test_own(&w,body,connection)
        core.settle(&info,&w,nil)
        resize(&w.remote.entries,2)
        entry:=&w.remote.entries[1]
        entry^={connection=connection}
        s:=Net_Session{mode=.Server}
        // Both ends turn 0.01 rad a tick; from tick 8 on the client is 0.2 rad further, a turn the server lost.
        client :: proc(at:int) -> f32 {return 0.01*f32(at)+(at>=8?0.2:0)}
        for at in 1..=20 {
            w.time.tick=u64(at)
            move:=core.edit(&w.move_inputs,body)
            move.look_yaw+=0.01
            entry.look,entry.look_behind,entry.has_look={client(at-int(behind)),0.1},behind,at>int(behind)
            remote_look(&s,&w.remote,core.read(&w.seats),core.read(&w.nets),&w.move_inputs,&w.cursors,w.time)
            wanted:=0.01*f32(at)+(at-int(behind)>=8?0.2:0)
            testing.expectf(t,math.abs(move.look_yaw-wanted)<1e-5 && (at<=int(behind) || math.abs(move.look_pitch-0.1)<1e-6),"%d ticks behind, tick %d: the server looks at %.3f, and should at %.3f",behind,at,move.look_yaw,wanted)
        }
    }
}

// The actions a client sends fit an input of the protocol, every axis slot
// and mask included.
@(test)
input_packet_fits_the_input_of_the_protocol :: proc(t:^testing.T) {
    schema:serial.Schema
    serial.schema_init(&schema)
    defer serial.schema_destroy(&schema)
    protocol:wire.Protocol
    wire.protocol_init(&protocol)
    defer wire.protocol_destroy(&protocol)
    type,added:=serial.schema_add(&schema,Input_Packet)
    testing.expect(t,added)
    if !added {return}
    testing.expect(t,wire.input_register(&protocol,&schema,type))
}

// The server takes the view a client says it saw unless it is farther than
// the tolerance from the one its latency gives.
@(test)
a_claimed_view_far_from_the_latency_takes_the_expected_one :: proc(t:^testing.T) {
    h:wire.Host
    h.desc.tick_rate=128
    h.desc.replication.input_lead=5
    h.desc.replication.interpolation_delay=2.5
    expected:=expected_behind(&h,{rtt=0.15,jitter=0.003})
    tolerance:=0.2*128.0
    behind,corrected:=view_checked(expected+3,expected,tolerance)
    testing.expect(t,behind==expected+3 && !corrected)
    behind,corrected=view_checked(expected+tolerance+1,expected,tolerance)
    testing.expect(t,behind==expected && corrected)
    behind,corrected=view_checked(0,expected,tolerance)
    testing.expect(t,behind==expected && corrected)
}

// A correction can restore a tick at which part of the player's turn had not
// reached the server. Replay must recover that part, even across counter wrap.
@(test)
replaying_look_consumes_only_the_motion_missing_from_the_body :: proc(t:^testing.T) {
    info,described:=net_test_info(t)
    if !described {return}
    defer test_info_destroy(&info)
    w:Net_Test_World
    net_test_init(&w,&info)
    defer core.world_destroy(&info,.World,&w)
    seat:=net_test_player(&w,&info)
    body:=core.create(&w.entities)
    core.edit(&w.seats,seat).body=body
    core.add(&w.cursors,body,Look_Cursor{})
    core.settle(&info,&w,nil)
    look:=inp.Action(1)
    inp.input_map_action(&w.bindings,look,.Axis2)
    inp.input_map_bind(&w.bindings,look,inp.binding_mouse_delta())
    inp.input_map_compile(&w.bindings)
    s:=Net_Session{mode=.Client,host_ready=true,look_action=look}
    s.client.taken=make([]Taken,16)
    defer delete(s.client.taken)
    s.client.taken[8]={tick=9,turn={3*1024,0}}
    s.client.taken[10]={tick=11,delay=2,turn={5*1024,max(u32)-1023}}
    w.time.tick,w.time.resimulating=10,true
    cases:=[]struct{had:[2]u32,want:[2]f32}{
        {{1024,2048},{2,-2}},{{max(u32)-1023,0},{4,0}},{{3072,0},{}},
    }
    for c in cases {
        core.edit(&w.cursors,body)^={turn=c.had,next=10}
        net_input_take(&s,core.read(&w.seats),&w.seat_runtime,w.time)
        net_input_delay(&s,core.read(&w.seats),&w.seat_runtime,&w.cursors,&w.move_inputs,core.ref(&w.bindings),w.time,nil)
        testing.expect_value(t,inp.seat_action(core.ref(&w.seat_runtime),seat,look).vector,c.want)
        testing.expect_value(t,inp.seat_runtime(core.ref(&w.seat_runtime),seat).pending_look,[2]f32{2,-1})
        testing.expect_value(t,core.edit(&w.cursors,body).turn,s.client.taken[8].turn)
    }
    // On dismount the body still carries its cursor from before mounting.
    // Replay moved the dismount tick without changing the recorded device samples.
    core.edit(&w.cursors,body)^={turn={102400,102400},next=7}
    net_input_take(&s,core.read(&w.seats),&w.seat_runtime,w.time)
    net_input_delay(&s,core.read(&w.seats),&w.seat_runtime,&w.cursors,&w.move_inputs,core.ref(&w.bindings),w.time,nil)
    testing.expect_value(t,inp.seat_action(core.ref(&w.seat_runtime),seat,look).vector,[2]f32{})
    testing.expect_value(t,core.edit(&w.cursors,body)^,Look_Cursor{turn=s.client.taken[8].turn,next=11})
}

@(test)
a_repeated_stick_does_not_spend_the_next_look_twice :: proc(t:^testing.T) {
    look:=inp.Action(1)
    bit:=inp.action_bit(look)
    entry:Remote_Input
    packet:=Input_Packet{turn={1024,0}}
    packet.actions.down=bit|inp.action_bit(NET_TEST_FIRE)
    packet.actions.axes[0]={look,{1,0}}
    packet.actions.axis_count=1
    server_actions(&entry,&packet,.Fresh,look)
    testing.expect_value(t,entry.actions.axes[0].value.x,f32(1))
    server_actions(&entry,&packet,.Repeated,look)
    testing.expect_value(t,entry.actions.down,inp.action_bit(NET_TEST_FIRE))
    // The later packet covers both the lost tick and its own motion.
    packet.turn.x=3072
    server_actions(&entry,&packet,.Fresh,look)
    testing.expect_value(t,entry.actions.axes[0].value.x,f32(2))
    entry.late,entry.late_turn=true,{4096,0}
    server_actions(&entry,&packet,.None,look)
    testing.expect_value(t,entry.actions.down,bit)
    testing.expect_value(t,entry.actions.axes[0].value.x,f32(1))
    server_actions(&entry,&packet,.None,look)
    testing.expect_value(t,entry.actions.down,inp.Action_Mask(0))
}

// Inputs that come too far ahead of the server are dropped, and it says so once they are as many as it keeps.
@(test)
a_server_tells_of_a_player_whose_inputs_all_come_too_early :: proc(t:^testing.T) {
    for ahead in ([]u32{5,100}) {
        info,described:=net_test_info(t)
        if !described {return}
        defer test_info_destroy(&info)
        worlds:=new([2]Net_Test_World);defer free(worlds)
        sessions:=new([2]Net_Session);defer free(sessions)
        apps:=new([2]host.App);defer free(apps)
        network:transport.Sim_Network
        if !testing.expect(t,transport.sim_init(&network,2,3)) {return}
        defer transport.sim_destroy(&network)
        problems:core.Problems
        defer core.value_free(&problems,type_info_of(core.Problems))
        for &s,i in sessions {
            net_test_init(&worlds[i],&info)
            apps[i]={info=&info,allocator=context.allocator,tick_dt=1.0/60}
            if !testing.expect(t,net_test_session(&s,&worlds[i],&info,&apps[i],&network,i,i==0?.Server:.Client)) {return}
        }
        defer for i in 0..<2 {session_destroy(&sessions[i]);core.world_destroy(&info,.World,&worlds[i])}
        server,client:=&sessions[0],&sessions[1]
        server.problems=&problems
        testing.expect_value(t,wire.host_connect(&client.host,transport.address_memory(0)),wire.Error.None)
        for tick in u32(1)..<120 {
            network.now=f64(tick)/60
            for &s in sessions {wire.host_update(&s.host,network.now)}
            server_commands(server,core.world_ref(&worlds[0],&info),nil,wire.host_poll(&server.host),&worlds[0].remote)
            client_commands(client,core.world_ref(&worlds[1],&info),nil,context.allocator,wire.host_poll(&client.host))
            server_inputs(server,tick,&worlds[0].remote)
            wire.host_publish(&server.host,tick)
            if client.status!=.Connected {continue}
            packet:Input_Packet
            testing.expect_value(t,wire.input_submit(&client.host,tick+ahead,&packet),wire.Error.None)
            wire.host_publish(&client.host,tick)
        }
        told:=core.problem_find(&problems,core.NONE,"net.inputs_early")!=nil
        testing.expectf(t,told==(ahead==100),"%d ticks ahead: told %v",ahead,told)
    }
}

@(test)
a_late_release_stops_repeated_movement_without_starting_new_actions :: proc(t:^testing.T) {
    info,ok:=net_test_info(t)
    if !ok {return}
    defer test_info_destroy(&info)
    world:=new(Net_Test_World)
    defer free(world)
    net_test_init(world,&info)
    defer core.world_destroy(&info,.World,world)
    session:=new(Net_Session)
    defer free(session)
    append(&world.remote.entries,Remote_Input{connection=1<<32,tick=60})
    entry:=&world.remote.entries[0]
    move:=inp.Action(2)
    held:=Input_Packet{}
    held.actions.down=inp.action_bit(move)
    held.actions.axes[0]={move,{0,1}}
    held.actions.axis_count=1
    server_actions(entry,&held,.Fresh,1)
    server_actions(entry,&held,.Repeated,1)
    testing.expect_value(t,entry.actions.down,held.actions.down)
    late:=Input_Packet{}
    late.actions.down=inp.action_bit(NET_TEST_FIRE)
    commands:=[]wire.Command{{kind=.Input,connection=entry.connection,tick=59,data=mem.byte_slice(&late,size_of(late))}}
    server_commands(session,core.world_ref(world,&info),nil,commands,&world.remote)
    server_actions(entry,&held,.Repeated,1)
    testing.expect_value(t,entry.actions.down,inp.Action_Mask(0))
    late.actions=held.actions
    commands[0].tick=60
    server_commands(session,core.world_ref(world,&info),nil,commands,&world.remote)
    for _ in 0..<120 {server_actions(entry,&held,.Repeated,1)}
    testing.expect_value(t,entry.actions.down,inp.Action_Mask(0))
    testing.expect_value(t,entry.actions.axis_count,u8(0))
    server_actions(entry,&held,.Fresh,1)
    testing.expect_value(t,entry.actions.down,held.actions.down)
}
