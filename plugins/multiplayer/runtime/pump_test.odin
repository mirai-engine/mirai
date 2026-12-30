package multiplayer

import "core:fmt"
import "core:testing"
import "core:time"
import "mirai:core"
import inp "mirai:engine/input"
import "mirai:host"
import wire "mirai:net"
import "mirai:platform"
import "mirai:std/base"
import "mirai:transport"
import phys "plugins:physics/runtime"

// A client whose server closes while its game is paused ends its session as
// net_begin does: its ticks go at the pace of the frames again.
@(test)
a_paused_client_whose_server_closes_runs_its_ticks_at_the_pace_of_the_frames :: proc(t:^testing.T) {
    info,described:=net_test_info(t)
    if !described {return}
    defer test_info_destroy(&info)
    worlds:[2]Net_Test_World
    shares:[2]Net_Test_Shared
    apps:=make([]host.App,2)
    defer delete(apps)
    sessions:=make([]Net_Session,2)
    defer delete(sessions)
    for &world,index in worlds {
        net_test_init(&world,&info)
        shares[index].info=&info
        apps[index]={info=&info,allocator=context.allocator,tick_dt=1.0/60,shared=&shares[index]}
    }
    defer for &world in worlds {core.world_destroy(&info,.World,&world)}
    defer for &app in apps {host.app_world_scratch_free(&app);delete(app.worlds)}
    network:transport.Sim_Network
    if !testing.expect(t,transport.sim_init(&network,2,5)) {return}
    defer transport.sim_destroy(&network)
    for &session,index in sessions {
        if !testing.expect(t,net_test_session(&session,&worlds[index],&info,&apps[index],&network,index,index==0?.Server:.Client)) {return}
    }
    defer for &session in sessions {session_destroy(&session)}
    defer delete(sessions[1].reason_text)
    testing.expect_value(t,wire.host_connect(&sessions[1].host,transport.address_memory(0)),wire.Error.None)
    server,client:=&worlds[0],&worlds[1]
    now:f64
    for tick in 1..<60 {
        now=f64(tick)/60
        network.now=now
        for &session in sessions {wire.host_update(&session.host,now)}
        server_commands(&sessions[0],core.world_ref(server,&info),nil,wire.host_poll(&sessions[0].host),&server.remote)
        client_commands(&sessions[1],core.world_ref(client,&info),apps[1].assets,apps[1].allocator,wire.host_poll(&sessions[1].host))
        if sessions[1].status==.Connected {break}
    }
    if !testing.expect(t,sessions[1].status==.Connected,"the client connects") {return}
    testing.expect_value(t,wire.host_disconnect(&sessions[0].host),wire.Error.None)
    wire.host_update(&sessions[0].host,now)
    client.frame.dilation=0.5
    apps[1].start_ns=platform.clock_ns()-u64(now*1e9)
    for _ in 0..<8 {
        network.now=host.app_seconds(&apps[1])
        pump(&sessions[1],core.world_ref(client,&info),&apps[1])
        if !sessions[1].host_ready {break}
    }
    testing.expect(t,sessions[1].ended && !sessions[1].host_ready,"the session of the client ends")
    testing.expect_value(t,sessions[1].reason,wire.Disconnect_Reason.Closed)
    testing.expect_value(t,client.frame.dilation,f32(0))
}

// Datagrams that arrive while the previous frame renders are drained and applied
// in the very next net_begin rather than sitting unread until net_end + next frame.
@(test)
net_begin_drains_packets_that_arrived_during_previous_render :: proc(t:^testing.T) {
    info,described:=net_test_info(t)
    if !described {return}
    defer test_info_destroy(&info)
    worlds:[2]Net_Test_World
    shares:[2]Net_Test_Shared
    apps:=make([]host.App,2)
    defer delete(apps)
    sessions:=make([]Net_Session,2)
    defer delete(sessions)
    for &world,index in worlds {
        net_test_init(&world,&info)
        shares[index].info=&info
        apps[index]={info=&info,allocator=context.allocator,tick_dt=1.0/60,shared=&shares[index]}
    }
    defer for &world in worlds {core.world_destroy(&info,.World,&world)}
    defer for &app in apps {host.app_world_scratch_free(&app);delete(app.worlds)}
    network:transport.Sim_Network
    if !testing.expect(t,transport.sim_init(&network,2,7)) {return}
    defer transport.sim_destroy(&network)
    for &session,index in sessions {
        if !testing.expect(t,net_test_session(&session,&worlds[index],&info,&apps[index],&network,index,index==0?.Server:.Client)) {return}
    }
    defer for &session in sessions {session_destroy(&session)}
    defer delete(sessions[1].reason_text)
    testing.expect_value(t,wire.host_connect(&sessions[1].host,transport.address_memory(0)),wire.Error.None)
    server,client:=&worlds[0],&worlds[1]
    now:f64
    for tick in 1..<60 {
        now=f64(tick)/60
        network.now=now
        for &session in sessions {wire.host_update(&session.host,now)}
        server_commands(&sessions[0],core.world_ref(server,&info),nil,wire.host_poll(&sessions[0].host),&server.remote)
        client_commands(&sessions[1],core.world_ref(client,&info),apps[1].assets,apps[1].allocator,wire.host_poll(&sessions[1].host))
        if sessions[1].status==.Connected {break}
    }
    if !testing.expect(t,sessions[1].status==.Connected,"the client connects") {return}
    // Server sends disconnect while the client is busy rendering (no client host_update yet).
    testing.expect_value(t,wire.host_disconnect(&sessions[0].host),wire.Error.None)
    wire.host_update(&sessions[0].host,now+0.05)
    network.now=now+0.05
    apps[1].start_ns=platform.clock_ns()-u64((now+0.05)*1e9)
    launch:Match_Launch
    settings:Net_Settings
    problems:core.Problems
    net_begin(&launch,core.world_ref(client,&info),&apps[1],&sessions[1],&settings,&client.remote,&problems)
    testing.expect(t,sessions[1].ended && !sessions[1].host_ready,"a single net_begin drains and applies packets delivered during render")
}

@(private="file")
Stepped_Shared :: struct {
    using base:Net_Test_Shared,
    launch:Match_Launch,
    settings:Net_Settings,
    problems:core.Problems,
}

@(private="file")
stepped_input :: proc(world,shared,editor,application:rawptr) {
    w,sh:=cast(^Net_Test_World)world,cast(^Stepped_Shared)shared
    net_begin(&sh.launch,core.world_ref(w,sh.info),cast(^host.App)application,sh.session,&sh.settings,&w.remote,&sh.problems)
    core.settle(sh.info,w,nil)
}

@(private="file")
stepped_late :: proc(world,shared,editor,application:rawptr) {
    sh:=cast(^Stepped_Shared)shared
    net_end(core.world_ref(world,sh.info),cast(^host.App)application,sh.session,core.ref(&sh.problems))
}

// The ends of a game that play.step advances wait for the delay of their link in ticks, whether the machine runs
// them faster than real time or stalls inside a tick: each tick of a short press reaches the tick it was for.
@(test)
a_short_press_crosses_a_slow_link_between_stepped_worlds_whatever_the_machine_takes :: proc(t:^testing.T) {
    TICKS :: 4
    for latency in ([]f64{0,0.03,0.12}) {
        for stalled in ([]bool{false,true}) {
            info,described:=net_test_info(t)
            if !described {return}
            defer test_info_destroy(&info)
            info.loops[.Game][.Input],info.loops[.Game][.Late]=stepped_input,stepped_late
            p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
            if !testing.expect_value(t,error,platform.Error.None) {return}
            defer platform.destroy(p)
            free_port:transport.Udp
            if !testing.expect(t,transport.udp_open_any(&free_port,0)) {return}
            port:=int(free_port.address.port)
            transport.udp_close(&free_port)
            worlds:=new([2]Net_Test_World);defer free(worlds) // server, client
            sessions:=new([2]Net_Session);defer free(sessions)
            apps:=new([2]host.App);defer free(apps)
            shares:[2]Stepped_Shared
            defer for i in 0..<2 {
                session_destroy(&sessions[i])
                core.world_destroy(&info,.World,&worlds[i])
                host.app_world_scratch_free(&apps[i])
                delete(apps[i].worlds)
                phys.collider_meshes_free(&shares[i].colliders)
                core.value_free(&shares[i].problems,type_info_of(core.Problems))
            }
            for &w,i in worlds {
                net_test_init(&w,&info)
                shares[i]={base={info=&info,session=&sessions[i]},settings={port=port,max_objects=8,predicted_capacity=8}}
                apps[i]={info=&info,platform=p,allocator=context.allocator,tick_dt=1.0/60,max_ticks=8,shared=&shares[i],start_ns=platform.clock_ns()}
                w.request.open={stepped=true,timeout=600,server=i==0,latency=i==0?0:latency}
            }
            base.text_set(worlds[1].request.open.connect[:],fmt.tprintf("127.0.0.1:%d",port))
            net_test_player(&worlds[1],&info)

            fresh,held,gaps:=0,0,0
            PRESS,END :: 240,320
            for tick in 0..<END {
                for i in 0..<2 {
                    if i==1 && tick>=PRESS && tick<PRESS+TICKS {
                        given:core.Input
                        given.gamepads[0]={connected=true,down={.South}}
                        host.app_input_add(&apps[1],given,devices=true)
                    }
                    if stalled && tick%40==i*20 {time.sleep(50*time.Millisecond)}
                    platform.frame_begin(p)
                    host.app_game_frame(&apps[i],&worlds[i],host.ALL_PHASES-{.Render},step=true)
                }
                if tick<PRESS {continue}
                for entry in worlds[0].remote.entries {
                    if entry.connection==0 {continue}
                    if entry.status==.Fresh {fresh+=1} else {gaps+=1}
                    if entry.actions.down&inp.action_bit(NET_TEST_FIRE)!=0 {held+=1}
                }
            }
            testing.expectf(t,sessions[1].status==.Connected && fresh==END-PRESS && gaps==0 && held==TICKS,
                "latency %v stalled %v: %v, %d ticks with their input and %d without it, held %d of %d",
                latency,stalled,sessions[1].status,fresh,gaps,held,TICKS)
        }
    }
}
