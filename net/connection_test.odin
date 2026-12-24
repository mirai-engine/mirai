package mirai_net

import "core:mem"
import "core:time"
import "core:testing"
import "mirai:std/base"
import "mirai:transport"

@(private="file")
CHANNELS :: []Channel_Desc{{kind=.Reliable,queue_bytes=64<<10},{kind=.Unreliable},{kind=.Sequenced}}

@(test)
client_connects_and_both_ends_report_it :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,channels=CHANNELS})
    client:=test_host(&w,{mode=.Client,channels=CHANNELS})
    testing.expect(t,server!=nil && client!=nil)
    testing.expect_value(t,host_connect(server,transport.address_memory(1)),Error.Invalid)
    on_server,on_client:=test_connect(&w,server,client)
    testing.expect(t,on_server!=0 && on_client!=0)
    test_step(&w,120)
    host_poll(server);host_poll(client)
    stats,ok:=connection_stats(server,on_server)
    testing.expect(t,ok && stats.packets_received>0 && stats.packets_sent>0 && stats.rtt>0)
    testing.expect_value(t,host_stats(server).connections,1)
    _,stale:=connection_stats(server,Connection(u64(on_server)+1<<32))
    testing.expect(t,!stale)
}

// An invitation carries the host's address on its network and the one its router mapped: the client asks
// at both and goes on with the one that answers. The other may be nobody, or another machine of the
// client's own network at that address, which does not hold the key and so cannot even refuse.
@(test)
a_client_goes_on_with_the_address_where_the_host_is :: proc(t:^testing.T) {
    Case :: struct {lan,public:transport.Address,decoy:Host_Desc,want:Disconnect_Reason}
    key:=test_key(0x5a5a)
    host,decoy,nobody:=transport.address_memory(0),transport.address_memory(1),transport.address_memory(3)
    other_version:=Host_Desc{mode=.Server,channels=CHANNELS,invite=key,version=3}
    other_invite:=Host_Desc{mode=.Server,channels=CHANNELS,invite=test_key(0x6b6b),version=2}
    for c in ([]Case{
        {host,nobody,other_invite,.None},
        {nobody,host,other_invite,.None},
        {decoy,host,other_invite,.None},
        {decoy,nobody,other_invite,.Connect_Timeout},
        {decoy,nobody,other_version,.Denied_Version},
    }) {
        w:Test_World;test_world_init(&w,4)
        defer test_world_destroy(&w)
        server:=test_host(&w,{mode=.Server,channels=CHANNELS,invite=key,version=2})
        test_host(&w,c.decoy)
        client:=test_host(&w,{mode=.Client,channels=CHANNELS,invite=test_invited(key),version=2,connect_timeout=1})
        testing.expect_value(t,host_connect(client,c.lan,c.public),Error.None)
        on_server,on_client:Connection
        reason:Disconnect_Reason
        for _ in 0..<120 {
            test_step(&w)
            for command in host_poll(server) {if command.kind==.Connected {on_server=command.connection}}
            for command in host_poll(client) {
                if command.kind==.Connected {on_client=command.connection}
                if command.kind==.Disconnected {reason=command.reason}
            }
            if on_server!=0 && on_client!=0 || reason!=.None {break}
        }
        if c.want!=.None {
            testing.expectf(t,on_client==0 && reason==c.want,"%v: %v",c,reason)
            continue
        }
        stats,_:=connection_stats(client,on_client)
        testing.expectf(t,on_server!=0 && on_client!=0 && stats.address==host,"%v: %v",c,reason)
        message:=[3]u8{1,2,3}
        testing.expect_value(t,message_send(client,on_client,0,message[:]),Error.None)
        arrived:=false
        for _ in 0..<60 {
            test_step(&w)
            for command in host_poll(server) {arrived||=command.kind==.Message && len(command.data)==3}
            host_poll(client)
            if arrived {break}
        }
        testing.expectf(t,arrived,"%v: the connection carries messages",c)
    }
    w:Test_World;test_world_init(&w,1);defer test_world_destroy(&w)
    client:=test_host(&w,{mode=.Client})
    testing.expect_value(t,host_connect(client),Error.Invalid)
    testing.expect_value(t,host_connect(client,{}),Error.Invalid)
    testing.expect_value(t,host_connect(client,transport.address_any6(7),transport.address_ip4(127,0,0,1,0)),Error.Invalid)
    targets:[ADDRESSES+3]transport.Address
    for &a in targets {a=transport.address_memory(0)}
    testing.expect_value(t,host_connect(client,..targets[:]),Error.None)
}

// Every datagram of both ends comes twice, those of the handshake too: each end hears of one connection.
@(test)
a_connection_whose_datagrams_all_come_twice_is_one :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
    key:=test_key(7)
    server:=test_host(&w,{mode=.Server,invite=key})
    client:=test_host(&w,{mode=.Client,invite=test_invited(key)})
    for endpoint in 0..<2 {test_line(&w.sim,endpoint,{latency=0.01,duplicate=1})}
    host_connect(client,transport.address_memory(0))
    connected:[2]int
    for _ in 0..<120 {
        test_step(&w)
        for host,i in w.hosts[:2] {
            for command in host_poll(host) {
                testing.expect_value(t,command.kind,Command_Kind.Connected)
                connected[i]+=1
            }
        }
    }
    testing.expect_value(t,connected,[2]int{1,1})
}

@(test)
connections_are_denied_for_version_protocol_and_capacity :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,6);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,max_connections=1,version=3,channels=CHANNELS})
    old:=test_host(&w,{mode=.Client,version=2,channels=CHANNELS})
    fewer:=CHANNELS
    other:=test_host(&w,{mode=.Client,version=3,channels=fewer[:2]})
    first:=test_host(&w,{mode=.Client,version=3,channels=CHANNELS})
    second:=test_host(&w,{mode=.Client,version=3,channels=CHANNELS})
    expect_denied :: proc(t:^testing.T,w:^Test_World,client:^Host,reason:Disconnect_Reason) {
        host_connect(client,transport.address_memory(0))
        for _ in 0..<120 {
            test_step(w)
            for command in host_poll(client) {
                testing.expect_value(t,command.kind,Command_Kind.Disconnected)
                testing.expect_value(t,command.reason,reason)
                return
            }
        }
        testing.expect(t,false,"no answer");return
    }
    expect_denied(t,&w,old,.Denied_Version)
    old.desc.version=server.desc.version
    old.protocol_hash+=1
    expect_denied(t,&w,old,.Denied_Protocol)
    expect_denied(t,&w,other,.Denied_Protocol)
    _,connected:=test_connect(&w,server,first)
    testing.expect(t,connected!=0)
    expect_denied(t,&w,second,.Denied_Full)
    stranger:=test_host(&w,{mode=.Client,version=3,protocol_id=5,channels=CHANNELS,connect_timeout=0.5})
    expect_denied(t,&w,stranger,.Connect_Timeout)
}

// A client with room for fewer objects than its server never connects: both
// ends end the attempt with Capacity, and the slot of the server is free again.
@(test)
a_client_with_too_few_objects_never_connects_and_the_server_hears_why :: proc(t:^testing.T) {
    tp:Test_Protocol;test_protocol_init(&tp);defer test_protocol_destroy(&tp)
    w:Test_World;test_world_init(&w,3);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,protocol=&tp.protocol,max_connections=1,replication={max_objects=64}})
    small:=test_host(&w,{mode=.Client,protocol=&tp.protocol,replication={max_objects=8}})
    host_connect(small,transport.address_memory(0))
    told,heard:Disconnect_Reason
    connected:=false
    for _ in 0..<120 {
        test_step(&w)
        for command in host_poll(small) {
            connected||=command.kind==.Connected
            if command.kind==.Disconnected {told=command.reason}
        }
        for command in host_poll(server) {if command.kind==.Disconnected {heard=command.reason}}
    }
    testing.expect(t,!connected && told==.Capacity && heard==.Capacity)
    enough:=test_host(&w,{mode=.Client,protocol=&tp.protocol,replication={max_objects=64}})
    _,on_client:=test_connect(&w,server,enough)
    testing.expect(t,on_client!=0)
}

// A server announces its history when it accepts, and its client takes it in place of its
// own; the server keeps input that far ahead of the tick it published last and drops what
// comes further, at every tick rate.
@(test)
a_client_takes_the_history_of_its_server_and_the_input_fits_it :: proc(t:^testing.T) {
    for rate in ([]int{60,240,480}) {
        c:=struct{rate:int}{rate}
        tp:Test_Protocol;test_protocol_init(&tp);defer test_protocol_destroy(&tp)
        w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
        server:=test_host(&w,{mode=.Server,protocol=&tp.protocol,tick_rate=c.rate})
        client:=test_host(&w,{mode=.Client,protocol=&tp.protocol,tick_rate=c.rate,replication={history_seconds=0.1}})
        depth:=int(HISTORY_SECONDS*f32(c.rate))
        testing.expectf(t,host_history(server)==depth && host_history(client)==history_ticks(0.1,c.rate),"%d Hz: histories %d and %d",c.rate,host_history(server),host_history(client))
        on_server,on_client:=test_connect(&w,server,client)
        if !testing.expectf(t,on_server!=0 && on_client!=0,"%d Hz: the client connects",c.rate) {continue}
        testing.expectf(t,host_history(client)==depth,"%d Hz: the client keeps %d ticks, not the server's %d",c.rate,host_history(client),depth)
        host_publish(server,1)
        input:=Test_Input{buttons=1}
        for tick in u32(1+depth)..=u32(2+depth) {testing.expect_value(t,input_submit(client,tick,&input),Error.None)}
        host_publish(client,1)
        test_step(&w,8)
        host_poll(server)
        stats,_:=connection_stats(server,on_server)
        got:Test_Input
        kept:=input_take(server,on_server,u32(1+depth),&got)
        testing.expectf(t,kept==.Fresh && got.buttons==1,"%d Hz: the input %d ticks ahead is kept (%v)",c.rate,depth,kept)
        early:=input_take(server,on_server,u32(2+depth),&got)
        testing.expectf(t,early!=.Fresh && stats.inputs_early==1,"%d Hz: the input %d ticks ahead is dropped (%v, %d early)",c.rate,depth+1,early,stats.inputs_early)
    }
}

@(test)
disconnects_and_timeouts_reach_both_ends_with_their_reason :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,3);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,channels=CHANNELS,timeout=1})
    a:=test_host(&w,{mode=.Client,channels=CHANNELS,timeout=1})
    b:=test_host(&w,{mode=.Client,channels=CHANNELS,timeout=1})
    a_on_server,_:=test_connect(&w,server,a)
    b_on_server,_:=test_connect(&w,server,b)
    testing.expect(t,a_on_server!=0 && b_on_server!=0)
    // Every connection is found by that of the endpoint, and only while it lasts.
    listed :: proc(h:^Host,expected:int) -> bool {
        count,slots:=0,0
        for &p in h.back.peers {
            if p.state==.Free {continue}
            count+=1
            if peer_linked(&h.back,p.link)!=&p {return false}
        }
        for slot in h.back.slots {slots+=int(slot!=0)}
        return count==expected && slots==expected
    }
    testing.expect(t,listed(server,2) && listed(a,1))
    host_disconnect(server,a_on_server,.Kicked)
    test_step(&w,4)
    kicked:=host_poll(a)
    testing.expect(t,len(kicked)==1 && kicked[0].kind==.Disconnected && kicked[0].reason==.Kicked)
    testing.expect_value(t,host_stats(a).packets_invalid,u64(0))
    told:=host_poll(server)
    testing.expect(t,len(told)==1 && told[0].connection==a_on_server && told[0].reason==.Kicked)
    testing.expect(t,listed(server,1) && listed(a,0))

    // b goes silent: only the server keeps running, and asks for it after a while without a word.
    silent:=w.hosts[2]
    w.count=2
    seen:=false
    for _ in 0..<300 {
        test_step(&w)
        for command in host_poll(server) {
            seen=command.kind==.Disconnected && command.connection==b_on_server && command.reason==.Timeout
        }
    }
    testing.expect(t,seen && listed(server,0))
    w.count=3
    testing.expect(t,silent==b)
    _,again:=test_connect(&w,server,a)
    testing.expect(t,again!=0 && listed(server,1) && listed(a,1))
}

// A host that is destroyed says why, and the slot it leaves serves the next connection, which nothing of
// the one before can end.
@(test)
a_destroyed_host_says_why_and_leaves_its_slot_to_the_next :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,max_connections=1})
    client:=test_host(&w,{mode=.Client})
    first,_:=test_connect(&w,server,client)
    test_line(&w.sim,1,{latency=0.05,duplicate=1})
    desc:=client.desc
    host_destroy(client,.Replaced)
    if !testing.expect_value(t,host_init(client,desc),Error.None) {return}
    test_line(&w.sim,1,{})
    host_connect(client,transport.address_memory(0))
    ended,next:Connection
    for _ in 0..<60 {
        test_step(&w)
        host_poll(client)
        for command in host_poll(server) {
            #partial switch command.kind {
            case .Disconnected:
                testing.expect(t,command.connection==first && command.reason==.Replaced)
                ended=command.connection
            case .Connected: next=command.connection
            }
        }
    }
    testing.expect(t,ended==first && next==0,"the first attempt finds no room, and is told so")
    next,_=test_connect(&w,server,client)
    test_step(&w,30)
    _,alive:=connection_stats(server,next)
    testing.expect(t,alive && next!=first)
}

@(test)
reliable_messages_arrive_once_in_order_under_loss_reordering_and_duplication :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,2,seed=42);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,channels=CHANNELS})
    client:=test_host(&w,{mode=.Client,channels=CHANNELS})
    on_server,on_client:=test_connect(&w,server,client)
    testing.expect(t,on_server!=0 && on_client!=0)
    harsh:=transport.Link_Conditions{latency=0.04,jitter=0.03,loss=0.3,duplicate=0.1,reorder=0.2,reorder_delay=0.05}
    test_line(&w.sim,0,harsh)
    test_line(&w.sim,1,harsh)

    MESSAGES :: 300
    payload:=make([]u8,20000);defer delete(payload)
    size_of_message :: proc(i:int) -> int {return i%37==0?12000+i*13:(i*7919)%700}
    fill :: proc(payload:[]u8,i:int) {
        for &b,k in payload {b=u8(i*31+k*7)}
    }
    sent,to_server,to_client:=0,0,0
    state:=u64(5)
    for step in 0..<6000 {
        if sent<MESSAGES && base.splitmix_next(&state)%3==0 {
            size:=size_of_message(sent)
            fill(payload[:size],sent)
            testing.expect_value(t,message_send(client,on_client,0,payload[:size]),Error.None)
            fill(payload[:size],sent+1000)
            testing.expect_value(t,message_send(server,on_server,0,payload[:size]),Error.None)
            sent+=1
        }
        test_step(&w)
        check :: proc(t:^testing.T,commands:[]Command,next:^int,salt:int) {
            for command in commands {
                if command.kind!=.Message {testing.expect(t,false,"connection lost");return}
                size:=size_of_message(next^)
                if len(command.data)!=size {testing.expect(t,false,"wrong size or order");return}
                for b,k in command.data {
                    if b!=u8((next^+salt)*31+k*7) {testing.expect(t,false,"wrong contents");return}
                }
                next^+=1
            }
        }
        check(t,host_poll(server),&to_server,0)
        check(t,host_poll(client),&to_client,1000)
        if to_server==MESSAGES && to_client==MESSAGES {break}
    }
    testing.expect_value(t,to_server,MESSAGES)
    testing.expect_value(t,to_client,MESSAGES)
    stats,_:=connection_stats(client,on_client)
    testing.expectf(t,stats.loss>0.08 && stats.loss<0.6,"a loss of %.2f",stats.loss)
    testing.expect(t,stats.bytes_resent>0)
    testing.expect(t,stats.rtt>0.05 && stats.rtt<0.4)
}

@(test)
unreliable_messages_arrive_at_most_once_and_sequenced_ones_keep_only_the_latest :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,2,seed=7);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,channels=CHANNELS})
    client:=test_host(&w,{mode=.Client,channels=CHANNELS})
    _,on_client:=test_connect(&w,server,client)
    test_line(&w.sim,1,{latency=0.02,jitter=0.015,loss=0.2,duplicate=0.5})
    seen:[400]bool
    received,last:=0,-1
    for i in 0..<400 {
        value:=u32(i)
        testing.expect_value(t,message_send(client,on_client,1,mem.ptr_to_bytes(&value)),Error.None)
        test_step(&w)
        for command in host_poll(server) {
            testing.expect_value(t,command.channel,u8(1))
            got:=int((^u32)(raw_data(command.data))^)
            testing.expect(t,!seen[got] && got>last)
            seen[got]=true
            last=got
            received+=1
        }
        host_poll(client)
    }
    testing.expect(t,received>250 && received<380)

    test_line(&w.sim,1,{})
    for _ in 0..<10 {
        test_step(&w)
        host_poll(server)
    }
    for i in 0..<5 {
        value:=u32(100+i)
        message_send(client,on_client,2,mem.ptr_to_bytes(&value))
        message_send(client,on_client,1,mem.ptr_to_bytes(&value))
    }
    test_step(&w,3)
    sequenced,plain:=0,0
    for command in host_poll(server) {
        if command.channel==2 {
            sequenced+=1
            testing.expect_value(t,(^u32)(raw_data(command.data))^,u32(104))
        } else {
            plain+=1
        }
    }
    testing.expect_value(t,sequenced,1)
    testing.expect_value(t,plain,5)
    big:[MAX_UNRELIABLE_BYTES+1]u8
    testing.expect_value(t,message_send(client,on_client,1,big[:]),Error.Too_Large)
    testing.expect_value(t,message_send(client,on_client,1,big[:MAX_UNRELIABLE_BYTES]),Error.None)
    testing.expect_value(t,message_send(client,on_client,3,big[:4]),Error.Invalid)
    test_step(&w,3)
    testing.expect_value(t,len(host_poll(server)),1)
}

// More than the queue holds, sent while nothing is acknowledged: message_send
// answers Full, the connection stays and everything arrives in order.
@(test)
a_full_reliable_queue_refuses_messages_instead_of_closing_the_connection :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
    channels:=[]Channel_Desc{{kind=.Reliable,queue_bytes=256<<10}}
    server:=test_host(&w,{mode=.Server,channels=channels})
    client:=test_host(&w,{mode=.Client,channels=channels})
    on_server,_:=test_connect(&w,server,client)
    test_line(&w.sim,1,{loss=1})
    MESSAGES :: 64
    block:=make([]u8,16<<10);defer delete(block)
    sent,received,refused:=0,0,0
    for step in 0..<3000 {
        if step==120 {test_line(&w.sim,1,{})}
        for sent<MESSAGES {
            for &b,k in block {b=u8(sent*31+k*7)}
            error:=message_send(server,sent%2==0?0:on_server,0,block)
            if error==.Full {refused+=1;break}
            testing.expect_value(t,error,Error.None)
            sent+=1
        }
        test_step(&w)
        for command in host_poll(server) {
            testing.expect(t,command.kind!=.Disconnected,"the server keeps the connection")
        }
        for command in host_poll(client) {
            if command.kind!=.Message {testing.expect(t,false,"the client keeps the connection");return}
            ok:=len(command.data)==len(block)
            for b,k in command.data {
                if !ok {break}
                ok=b==u8(received*31+k*7)
            }
            testing.expect(t,ok,"every message arrives whole and in order")
            received+=1
        }
        if received==MESSAGES {break}
    }
    testing.expect(t,refused>0,"the queue filled while nothing was acknowledged")
    testing.expect_value(t,received,MESSAGES)
    stats,_:=connection_stats(server,on_server)
    testing.expect_value(t,stats.messages_dropped,0)
}

// A reliable message larger than its queue streams in as the window drains
// it, under loss, and arrives whole and in order in pieces; the channel takes
// no other message until it is in.
@(test)
a_reliable_message_larger_than_its_queue_streams_and_arrives_in_pieces :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
    channels:=[]Channel_Desc{{kind=.Reliable,queue_bytes=8<<10}}
    server:=test_host(&w,{mode=.Server,channels=channels})
    client:=test_host(&w,{mode=.Client,channels=channels})
    on_server,_:=test_connect(&w,server,client)
    test_line(&w.sim,1,{loss=0.2})
    blob:=make([]u8,300000);defer delete(blob)
    for &b,i in blob {b=u8(i*7+i/251)}
    tail:=[3]u8{9,8,7}
    sent,got,pieces:=0,0,0
    whole,after:=false,false
    for step in 0..<6000 {
        if sent<len(blob) {
            message_send(server,on_server,0,blob,&sent)
            if sent<len(blob) {testing.expect_value(t,message_send(server,on_server,0,tail[:]),Error.Full)}
        } else if !after {
            after=message_send(server,on_server,0,tail[:])==.None
        }
        test_step(&w)
        host_poll(server)
        for command in host_poll(client) {
            if command.kind!=.Message {testing.expect(t,false,"the client keeps the connection");return}
            if whole {
                testing.expect(t,string(command.data)==string(tail[:]),"the next message follows the streamed one")
                return
            }
            pieces+=1
            testing.expect(t,len(command.data)<=PIECE_BYTES)
            for b,k in command.data {
                if b!=blob[got+k] {testing.expect(t,false,"the pieces are the message, in order");return}
            }
            got+=len(command.data)
            whole=!command.more
        }
        _=step
    }
    testing.expect(t,false,"the message and the one after it arrive")
}

// A message each way, stepped until both arrive. False when an end lost the connection or they did not.
@(private="file")
both_ways :: proc(server,client:^Host,on_server,on_client:Connection,step:proc(data:rawptr),data:rawptr) -> bool {
    message_send(server,on_server,0,{1})
    message_send(client,on_client,0,{2})
    server_got,client_got:=false,false
    for _ in 0..<300 {
        step(data)
        for command in host_poll(server) {
            if command.kind==.Disconnected {return false}
            if command.kind==.Message && command.connection==on_server {server_got=true}
        }
        for command in host_poll(client) {
            if command.kind==.Disconnected {return false}
            if command.kind==.Message {client_got=true}
        }
        if server_got && client_got {return true}
    }
    return false
}

// A router that changes the port of a client mid-session: the connection follows it and keeps its handle,
// over the in-memory network and real UDP.
@(test)
a_connection_follows_its_client_to_a_new_port :: proc(t:^testing.T) {
    {
        w:Test_World;test_world_init(&w,3,seed=5);defer test_world_destroy(&w)
        server:=test_host(&w,{mode=.Server,channels=CHANNELS})
        client:=test_host(&w,{mode=.Client,channels=CHANNELS})
        on_server,on_client:=test_connect(&w,server,client)
        sim_step :: proc(data:rawptr) {test_step((^Test_World)(data))}
        testing.expect(t,on_server!=0 && both_ways(server,client,on_server,on_client,sim_step,&w))
        client.desc.network=transport.sim_transport(&w.sim,2)
        testing.expect(t,both_ways(server,client,on_server,on_client,sim_step,&w),"the connection goes on from the new port")
        stats,_:=connection_stats(server,on_server)
        testing.expect_value(t,stats.address,transport.address_memory(2))
        testing.expect_value(t,host_stats(server).connections,1)
    }
    Pair :: struct {server,client:^Host}
    sockets:[3]transport.Udp
    for &socket in sockets {
        if !transport.udp_open(&socket,transport.address_ip4(127,0,0,1,0)) {testing.expect(t,false,"cannot bind a UDP socket on 127.0.0.1");return}
    }
    defer for &socket in sockets {transport.udp_close(&socket)}
    pair:Pair={new(Host),new(Host)}
    defer {free(pair.server);free(pair.client)}
    if !testing.expect_value(t,host_init(pair.server,{mode=.Server,network=transport.udp_transport(&sockets[0]),channels=CHANNELS,protocol_id=93}),Error.None) {return}
    defer host_destroy(pair.server)
    if !testing.expect_value(t,host_init(pair.client,{mode=.Client,network=transport.udp_transport(&sockets[1]),channels=CHANNELS,protocol_id=93}),Error.None) {return}
    defer host_destroy(pair.client)
    udp_step :: proc(data:rawptr) {
        pair:=(^Pair)(data)
        now:=host_time(pair.server)
        host_update(pair.client,now);host_update(pair.server,now)
        time.sleep(time.Millisecond)
    }
    host_connect(pair.client,sockets[0].address)
    on_server,on_client:Connection
    for _ in 0..<3000 {
        udp_step(&pair)
        for command in host_poll(pair.server) {
            if command.kind==.Connected {on_server=command.connection}
        }
        for command in host_poll(pair.client) {
            if command.kind==.Connected {on_client=command.connection}
        }
        if on_server!=0 && on_client!=0 {break}
    }
    testing.expect(t,on_server!=0 && both_ways(pair.server,pair.client,on_server,on_client,udp_step,&pair))
    pair.client.desc.network=transport.udp_transport(&sockets[2])
    testing.expect(t,both_ways(pair.server,pair.client,on_server,on_client,udp_step,&pair),"the connection goes on from the new port")
    stats,_:=connection_stats(pair.server,on_server)
    testing.expect_value(t,stats.address,sockets[2].address)
}

// A stranger that sends anything, and a client that holds its keys and writes anything on its streams,
// as messages and as payloads: no host crashes, the stranger makes nothing, and what the client does
// ends its own connection at worst.
@(test)
hostile_datagrams_never_crash_a_host_nor_reach_the_game_as_data :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,3,seed=99);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,channels=CHANNELS,max_connections=4})
    client:=test_host(&w,{mode=.Client,channels=CHANNELS})
    on_server,on_client:=test_connect(&w,server,client)
    testing.expect(t,on_server!=0 && on_client!=0)

    forger:=transport.sim_transport(&w.sim,2)
    state:=u64(3)
    junk:[transport.PACKET_BYTES]u8
    for round in 0..<3000 {
        size:=int(base.splitmix_next(&state)%len(junk))+1
        for &b in junk[:size] {b=u8(base.splitmix_next(&state))}
        if round%2==0 {junk[0]&=7}
        batch:=[1]transport.Datagram{{transport.address_memory(round%4==0?1:0),junk[:size]}}
        forger.send(forger.data,batch[:])
        if round%16==0 {test_step(&w)}
    }
    test_step(&w,4)
    for command in host_poll(server) {testing.expect(t,command.kind!=.Connected && command.kind!=.Disconnected)}
    testing.expect(t,host_stats(server).packets_invalid>1000)
    testing.expect_value(t,host_stats(server).connections,1)

    payload:[600]u8
    ends:[Disconnect_Reason]int
    for step in 0..<8000 {
        if on_client!=0 {
            message_send(client,on_client,int(base.splitmix_next(&state)%3),payload[:base.splitmix_next(&state)%600])
            message_send(server,0,int(base.splitmix_next(&state)%3),payload[:base.splitmix_next(&state)%600])
            p,e:=&client.back.peers[0],&client.back.endpoint
            if step%40==0 && p.state==.Connected {
                for &b in junk {b=u8(base.splitmix_next(&state))}
                size:=int(base.splitmix_next(&state)%transport.MESSAGE_BYTES)
                switch base.splitmix_next(&state)%4 {
                case 0: transport.message_send(e,p.link,int(base.splitmix_next(&state)%256),junk[:size])
                case 1: transport.message_send(e,p.link,1+int(base.splitmix_next(&state)%2),junk[:size])
                case 2: transport.stream_write(e,p.channels[0].send,junk[:size])
                case 3:
                    if step%80==0 {transport.stream_reset(e,p.channels[0].send)} else {transport.stream_finish(e,p.channels[0].send)}
                }
            }
        }
        test_step(&w)
        for command in host_poll(server) {
            if command.kind==.Disconnected {ends[command.reason]+=1}
        }
        for command in host_poll(client) {
            if command.kind==.Disconnected {on_client=0;host_connect(client,transport.address_memory(0))}
            if command.kind==.Connected {on_client=command.connection}
        }
    }
    testing.expectf(t,ends[.Protocol_Error]>20,"%v",ends)
    // After all of that a client that behaves is served.
    host_disconnect(client)
    test_step(&w,4)
    host_poll(server);host_poll(client)
    on_server,on_client=test_connect(&w,server,client)
    testing.expect(t,on_server!=0 && on_client!=0)
    message_send(client,on_client,0,payload[:10])
    delivered:=false
    for _ in 0..<60 {
        test_step(&w)
        host_poll(client)
        for command in host_poll(server) {
            if command.kind==.Message && len(command.data)==10 {delivered=true}
        }
    }
    testing.expect(t,delivered)
}

@(test)
udp_sockets_carry_a_connection_on_localhost :: proc(t:^testing.T) {
    server_socket,client_socket:transport.Udp
    loopback:=transport.address_ip4(127,0,0,1,0)
    if !transport.udp_open(&server_socket,loopback) || !transport.udp_open(&client_socket,loopback) {
        testing.expect(t,false,"cannot bind a UDP socket on 127.0.0.1");return
    }
    defer transport.udp_close(&server_socket)
    defer transport.udp_close(&client_socket)
    testing.expect(t,server_socket.address.port!=0)
    channels:=[]Channel_Desc{{kind=.Reliable}}
    server,client:=new(Host),new(Host)
    defer {host_destroy(server);host_destroy(client);free(server);free(client)}
    testing.expect_value(t,host_init(server,{mode=.Server,network=transport.udp_transport(&server_socket),channels=channels}),Error.None)
    testing.expect_value(t,host_init(client,{mode=.Client,network=transport.udp_transport(&client_socket),channels=channels}),Error.None)
    host_connect(client,server_socket.address)
    on_client,on_server:Connection
    echoed:=false
    text:="hola por UDP"
    for _ in 0..<2000 {
        now:=host_time(server)
        host_update(client,now);host_update(server,now)
        for command in host_poll(server) {
            #partial switch command.kind {
            case .Connected: on_server=command.connection
            case .Message:   message_send(server,on_server,0,command.data)
            }
        }
        for command in host_poll(client) {
            #partial switch command.kind {
            case .Connected:
                on_client=command.connection
                message_send(client,on_client,0,transmute([]u8)text)
            case .Message:
                echoed=string(command.data)==text
            }
        }
        if echoed {break}
        time.sleep(time.Millisecond)
    }
    testing.expect(t,echoed)
    stats,_:=connection_stats(client,on_client)
    testing.expect(t,stats.packets_received>0)
}

// An idle connection sends its keepalives and their answers, and one that carries game traffic both ways
// (a message every tick, a small reliable one every few ticks and a larger one now and then) about a
// datagram a tick: acknowledgements go with what the game sends.
@(test)
idle_and_game_connections_send_no_datagrams_of_their_own_for_acknowledgements :: proc(t:^testing.T) {
    channels:=[]Channel_Desc{{kind=.Reliable},{kind=.Unreliable}}
    w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,channels=channels})
    client:=test_host(&w,{mode=.Client,channels=channels})
    on_server,on_client:=test_connect(&w,server,client)
    if !testing.expect(t,on_server!=0 && on_client!=0) {return}
    test_line(&w.sim,0,{latency=0.02})
    test_line(&w.sim,1,{latency=0.02})
    SECONDS :: 10
    for game in ([]bool{false,true}) {
        host_poll(server);host_poll(client)
        before_server,_:=connection_stats(server,on_server)
        before_client,_:=connection_stats(client,on_client)
        next:=w.now
        tick:=0
        small:[200]u8
        large:[2000]u8
        start:=w.now
        for w.now-start<SECONDS {
            w.now+=0.001
            w.sim.now=w.now
            if game && w.now>=next {
                next+=1.0/60
                tick+=1
                for pair in ([][2]^Host{{server,client},{client,server}}) {
                    connection:=pair[0]==server?on_server:on_client
                    message_send(pair[0],connection,1,small[:8])
                    if tick%6==0 {message_send(pair[0],connection,0,small[:])}
                    if tick%60==0 {message_send(pair[0],connection,0,large[:])}
                }
            }
            host_update(server,w.now);host_update(client,w.now)
            for command in host_poll(server) {testing.expect(t,command.kind!=.Disconnected)}
            for command in host_poll(client) {testing.expect(t,command.kind!=.Disconnected)}
        }
        after_server,_:=connection_stats(server,on_server)
        after_client,_:=connection_stats(client,on_client)
        per_second:=[2]f64{f64(after_server.packets_sent-before_server.packets_sent)/SECONDS,f64(after_client.packets_sent-before_client.packets_sent)/SECONDS}
        for rate in per_second {
            if game {
                testing.expectf(t,rate<=1.05*60+1,"with game traffic %.1f datagrams a second, more than one a tick",rate)
            } else {
                testing.expectf(t,rate<2,"idle %.1f datagrams a second",rate)
            }
        }
    }
}
