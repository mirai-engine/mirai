package mirai_net

import "core:testing"
import "mirai:transport"

// Hosts that know each other only by key meet through the coordinator both are connected to: directly
// where the path lets them, by way of it while nothing else gets through, and directly again once
// something does.
@(test)
hosts_meet_by_key_through_their_coordinator :: proc(t:^testing.T) {
    PATIENCE :: 600
    COORDINATOR :: 2
    application:="mirai-meet/1"
    Wall :: struct {blocked:bool}
    wall:Wall
    hook :: proc(data:rawptr,datagram:transport.Datagram) -> bool {
        return !(^Wall)(data).blocked || int(datagram.address.port)==COORDINATOR
    }
    w:Test_World;test_world_init(&w,3,seed=51);defer test_world_destroy(&w)
    for i in 0..<3 {test_line(&w.sim,i,{latency=0.02})}
    middle,at_server,at_client:=test_pair(90),test_pair(91),test_pair(92)
    coordinator:transport.Endpoint
    if !testing.expect(t,transport.endpoint_init(&coordinator,{transport=transport.sim_transport(&w.sim,COORDINATOR),
        protocol=application,identity=middle,coordinator=true,relay={enabled=true},
        authorize={check=proc(data:rawptr,peer:transport.Key,claim:[]u8) -> (bool,u32) {return string(claim)=="mine",0}}})) {return}
    defer transport.endpoint_destroy(&coordinator)
    step :: proc(w:^Test_World,coordinator:^transport.Endpoint) {
        test_step(w)
        transport.endpoint_update(coordinator,w.now)
    }
    admit :: proc(data:rawptr,peer:transport.Key,claim:[]u8) -> Authorization {
        return string(claim)=="guest"?{.Accept,.Member}:{}
    }
    taps:[2]Test_Tap
    hosts:[2]^Host
    channels:=[]Channel_Desc{{kind=.Reliable}}
    for &tap,i in taps {
        tap={inner=transport.sim_transport(&w.sim,i),data=&wall,hook=hook}
        hosts[i]=test_host(&w,{mode=i==0?.Server:.Client,identity=i==0?at_server:at_client,authorize={check=i==0?admit:nil},
            application=application,channels=channels})
        if !testing.expect(t,hosts[i]!=nil) {return}
        hosts[i].desc.network=test_tap(&tap)
    }
    server,client:=hosts[0],hosts[1]
    at:=transport.address_memory(COORDINATOR)
    testing.expect_value(t,host_coordinate(server,middle.public,transmute([]u8)string("mine")),Error.Invalid)
    testing.expect_value(t,host_coordinate(server,middle.public,transmute([]u8)string("mine"),at),Error.None)
    for _ in 0..<60 {step(&w,&coordinator);for host in hosts {host_poll(host)}}
    testing.expect(t,host_stats(server).coordinated && !host_stats(client).coordinated)
    // One the coordinator refuses keeps asking, and is not coordinated.
    testing.expect_value(t,host_coordinate(client,middle.public,transmute([]u8)string("theirs"),at),Error.None)
    for _ in 0..<60 {step(&w,&coordinator);for host in hosts {host_poll(host)}}
    testing.expect(t,!host_stats(client).coordinated)
    for blocked in ([2]bool{false,true}) {
        wall.blocked=blocked
        testing.expect_value(t,host_coordinate(client,middle.public,transmute([]u8)string("mine"),at),Error.None)
        // It need not wait for its coordinator.
        testing.expect_value(t,host_connect_identity(client,at_server.public,transmute([]u8)string("guest")),Error.None)
        on_server,on_client:Connection
        for _ in 0..<PATIENCE {
            step(&w,&coordinator)
            for command in host_poll(server) {if command.kind==.Connected {on_server=command.connection}}
            for command in host_poll(client) {
                if command.kind==.Connected {on_client=command.connection}
                testing.expectf(t,command.kind!=.Disconnected,"blocked %v: %v",blocked,command.reason)
            }
            if on_server!=0 && on_client!=0 {break}
        }
        if !testing.expectf(t,on_server!=0 && on_client!=0,"blocked %v: they meet",blocked) {return}
        stats,_:=connection_stats(client,on_client)
        testing.expect_value(t,stats.relayed,blocked)
        testing.expect_value(t,message_send(client,on_client,0,transmute([]u8)string("hello")),Error.None)
        heard:=false
        for _ in 0..<60 {
            step(&w,&coordinator)
            for command in host_poll(server) {heard||=command.kind==.Message && string(command.data)=="hello"}
        }
        testing.expectf(t,heard,"blocked %v: the server hears its client",blocked)
        wall.blocked=false
        direct:=false
        for _ in 0..<1800 {
            step(&w,&coordinator)
            host_poll(server)
            for command in host_poll(client) {testing.expect(t,command.kind!=.Disconnected)}
            stats,_=connection_stats(client,on_client)
            if !stats.relayed {direct=true;break}
        }
        testing.expectf(t,direct,"blocked %v: the path between them is found once there is one",blocked)
        // Who is where it wanted needs no coordinator any more.
        testing.expect_value(t,host_coordinate(client,{},nil),Error.None)
        heard=false
        for i in 0..<120 {
            step(&w,&coordinator)
            if i==60 {testing.expect_value(t,message_send(client,on_client,0,transmute([]u8)string("still")),Error.None)}
            for command in host_poll(server) {heard||=command.kind==.Message && string(command.data)=="still"}
            for command in host_poll(client) {testing.expect(t,command.kind!=.Disconnected)}
        }
        testing.expectf(t,heard && !host_stats(client).coordinated,"blocked %v: it stays without its coordinator",blocked)
        host_disconnect(client)
        for _ in 0..<60 {step(&w,&coordinator);host_poll(server);host_poll(client)}
    }
}
