package mirai_net

import "core:fmt"
import "core:testing"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:transport"

@(private="file") FLOW_RTT :: 0.05
@(private="file") FLOW_CAPACITY :: 1<<20 // bytes per second the server's link carries
@(private="file") FLOW_PART :: 4<<20
@(private="file") FLOW_OBJECTS :: 96

// A part of 4 MiB streamed on a reliable channel over a link of 50 ms of round trip arrives whole in a
// time near what the link carries, also with 5% loss, while the state of objects that change every tick
// keeps reaching the client at the rate it had, with a send rate that is all the link carries.
@(test)
a_large_reliable_part_streams_at_what_the_path_carries_and_the_state_keeps_its_rate :: proc(t:^testing.T) {
    Case :: struct {loss:f32,slack:f64}
    cases:=[]Case{{0,1.5},{0.05,2.5}}
    blob:=make([]u8,FLOW_PART);defer delete(blob)
    state:=u64(9)
    for &b in blob {b=u8(base.splitmix_next(&state))}
    for c in cases {
        tp:Test_Protocol;test_protocol_init(&tp);defer test_protocol_destroy(&tp)
        w:Test_World;test_world_init(&w,2,seed=21);defer test_world_destroy(&w)
        channels:=[]Channel_Desc{{kind=.Reliable,queue_bytes=1<<20}}
        replication:=Replication_Desc{max_objects=128,baseline_interval=-1}
        test_line(&w.sim,0,{latency=FLOW_RTT/2,bandwidth=FLOW_CAPACITY,loss=c.loss})
        test_line(&w.sim,1,{latency=FLOW_RTT/2,loss=c.loss})
        server:=test_host(&w,{mode=.Server,protocol=&tp.protocol,channels=channels,replication=replication})
        client:=test_host(&w,{mode=.Client,protocol=&tp.protocol,channels=channels,replication=replication})
        on_server,on_client:=test_connect(&w,server,client)
        if !testing.expect(t,on_server!=0 && on_client!=0) {return}
        transforms:[FLOW_OBJECTS]Test_Transform
        vitals:[FLOW_OBJECTS]Test_Vitals
        secrets:[FLOW_OBJECTS]Test_Secret
        for i in 0..<FLOW_OBJECTS {object_create(server,{type=tp.actor,sources={0=&transforms[i],1=&vitals[i],2=&secrets[i]},poll=true})}
        tick:=u32(0)
        updates:=0
        sent,got,steps:=0,0,0
        whole:=false
        step :: proc(t:^testing.T,w:^Test_World,server,client:^Host,tick:^u32,transforms:[]Test_Transform,vitals:[]Test_Vitals,updates,got:^int,whole:^bool,blob:[]u8) -> bool {
            tick^+=1
            for &transform,i in transforms {transform.position+={0.25,f32(i)*0.01,0};transform.velocity.y+=0.5}
            for &v in vitals {v.health=(v.health+7)%1000;v.energy=f32(v.health%100);v.big+=0x9e3779b97f4a7c15}
            host_publish(server,tick^)
            host_publish(client,tick^)
            test_step(w)
            host_poll(server)
            for command in host_poll(client) {
                #partial switch command.kind {
                case .Disconnected: testing.expect(t,false,"the connection holds");return false
                case .Object_Updated: updates^+=1
                case .Message:
                    if got^+len(command.data)>len(blob) || string(command.data)!=string(blob[got^:][:len(command.data)]) {
                        testing.expect(t,false,"the pieces are the part, in order")
                        return false
                    }
                    got^+=len(command.data)
                    whole^=!command.more && got^==len(blob)
                }
            }
            return true
        }
        SECONDS :: 2
        for _ in 0..<60*SECONDS {if !step(t,&w,server,client,&tick,transforms[:],vitals[:],&updates,&got,&whole,blob) {return}}
        alone:=updates
        updates=0
        for !whole && steps<60*40 {
            if sent<len(blob) {message_send(server,on_server,0,blob,&sent)}
            if !step(t,&w,server,client,&tick,transforms[:],vitals[:],&updates,&got,&whole,blob) {return}
            steps+=1
        }
        seconds:=f64(steps)*TEST_STEP
        ideal:=f64(FLOW_PART)/FLOW_CAPACITY
        fmt.printfln("loss %.0f%%: %d bytes in %.2f s over %.0f ms of round trip, %.2f s at the link's capacity; state %d updates a second alone, %.0f while streaming",
            c.loss*100,got,seconds,FLOW_RTT*1000,ideal,alone/SECONDS,f64(updates)/max(seconds,TEST_STEP))
        testing.expectf(t,whole,"loss %v: the part arrives whole (%d of %d bytes)",c.loss,got,len(blob))
        testing.expectf(t,seconds<c.slack*ideal,"loss %v: %.2f s, more than %.1f times the %.2f s the link needs",c.loss,seconds,c.slack,ideal)
        testing.expectf(t,f64(updates)/seconds>=0.9*f64(alone)/SECONDS,"loss %v: the state reaches the client %.0f times a second while the part streams, %d alone",c.loss,f64(updates)/seconds,alone/SECONDS)
    }
}

@(private="file") BULK_CHANNELS :: []Channel_Desc{{kind=.Reliable,queue_bytes=4<<20},{kind=.Unreliable}}
@(private="file") BULK_LINK :: 12.5e6 // bytes per second: 100 Mbit/s
@(private="file") BULK_PART :: 4<<20
@(private="file") BULK_WARM :: 4.0    // s before measuring: the rate has found the path

@(private="file")
Bulk_Result :: struct {
    delivered:[2]f64, // bytes per second each client received once warm
    game_mean,game_worst:f64, // s a 60 Hz unreliable message took above the latency, once warm
    game_sent,game_got:int,
    drop_share:f64,   // of the datagrams the server sent, those its link dropped for lack of queue
    resent_share:f64, // of the bytes the first client received once warm, those its server sent again
}

// A server streams reliable parts to each client over its 100 Mbit/s link with every setting at its
// default, the worker's cadence of 1 ms, and a 60 Hz unreliable message to each on the same connection.
@(private="file")
bulk_stream :: proc(t:^testing.T,rtt:f64,loss:f32,clients:int,seconds:f64,jitter:=0.0) -> (result:Bulk_Result,ok:bool) {
    blob:=make([]u8,BULK_PART);defer delete(blob)
    w:Test_World;test_world_init(&w,1+clients,seed=31);defer test_world_destroy(&w)
    server:=test_host(&w,{mode=.Server,channels=BULK_CHANNELS})
    hosts:[2]^Host
    on_server:[2]Connection
    // The path is the same from the first datagram: a round trip that grows after the first samples
    // would read as a queue.
    test_line(&w.sim,0,{latency=rtt/2,jitter=jitter,loss=loss,bandwidth=BULK_LINK})
    for i in 1..=clients {test_line(&w.sim,i,{latency=rtt/2,jitter=jitter,loss=loss})}
    for i in 0..<clients {
        hosts[i]=test_host(&w,{mode=.Client,channels=BULK_CHANNELS})
        on_server[i],_=test_connect(&w,server,hosts[i])
        if !testing.expect(t,on_server[i]!=0,"the client connects") {return}
    }
    sent:[2]int
    got:[2]f64
    start:=w.now
    next_game:=start
    game_total:f64
    sim_before:=w.sim.endpoints[0].line.stats
    resent_before:u64
    for w.now-start<seconds {
        w.now+=0.001
        w.sim.now=w.now
        host_update(server,w.now)
        for command in host_poll(server) {
            if command.kind==.Disconnected {testing.expect(t,false,"the connection holds");return}
        }
        warm:=w.now-start>=BULK_WARM
        if !warm {
            stats,_:=connection_stats(server,on_server[0])
            resent_before=stats.bytes_resent
        }
        for i in 0..<clients {
            if sent[i]==len(blob) {sent[i]=0}
            message_send(server,on_server[i],0,blob,&sent[i])
        }
        if w.now>=next_game {
            next_game+=1.0/60
            for i in 0..<clients {
                stamp:=w.now
                message_send(server,on_server[i],1,([^]u8)(&stamp)[:8])
                if warm {result.game_sent+=1}
            }
        }
        for i in 0..<clients {
            host_update(hosts[i],w.now)
            for command in host_poll(hosts[i]) {
                #partial switch command.kind {
                case .Disconnected: testing.expect(t,false,"the connection holds");return
                case .Message:
                    if command.channel==0 {
                        if warm {got[i]+=f64(len(command.data))}
                        continue
                    }
                    stamp:f64
                    copy(([^]u8)(&stamp)[:8],command.data)
                    if stamp-start<BULK_WARM {continue}
                    late:=w.now-stamp-rtt/2
                    result.game_got+=1
                    game_total+=late
                    result.game_worst=max(result.game_worst,late)
                }
            }
        }
    }
    for i in 0..<clients {result.delivered[i]=got[i]/(seconds-BULK_WARM)}
    result.game_mean=game_total/f64(max(result.game_got,1))
    sent_datagrams:=w.sim.endpoints[0].line.stats.sent-sim_before.sent
    result.drop_share=f64(w.sim.endpoints[0].line.stats.dropped-sim_before.dropped)/f64(max(sent_datagrams,1))
    stats,_:=connection_stats(server,on_server[0])
    result.resent_share=f64(stats.bytes_resent-resent_before)/max(got[0],1)
    return result,true
}

// With every setting at its default, a reliable stream takes most of a 100 Mbit/s link at 40 ms of round
// trip and at 120 ms with 2% loss, overruns the link's queue for few of its datagrams, and a 60 Hz
// unreliable message on the same connection arrives with little more than the path's latency.
@(test)
a_bulk_stream_finds_the_rate_of_the_path_and_leaves_the_game_channel_on_time :: proc(t:^testing.T) {
    Case :: struct {rtt:f64,loss:f32}
    for c in ([]Case{{0.04,0},{0.04,0.01},{0.12,0.02}}) {
        r,ok:=bulk_stream(t,c.rtt,c.loss,1,12)
        if !ok {return}
        fmt.printfln("bulk %.0f ms %.0f%%: %.2f MB/s, game %.1f ms mean, %.1f ms worst, %d/%d, %.2f%% dropped",c.rtt*1000,c.loss*100,r.delivered[0]/1e6,r.game_mean*1000,r.game_worst*1000,r.game_got,r.game_sent,r.drop_share*100)
        testing.expectf(t,r.delivered[0]>0.6*BULK_LINK,"%v: %.0f B/s arrive over a link of %.0f",c,r.delivered[0],BULK_LINK)
        testing.expectf(t,r.drop_share<0.03,"%v: the link's queue drops %.1f%% of the datagrams",c,r.drop_share*100)
        testing.expectf(t,r.game_got>=int(0.95*(1-f64(c.loss))*f64(r.game_sent)),"%v: %d of %d game messages arrive",c,r.game_got,r.game_sent)
        testing.expectf(t,r.game_mean<0.03 && r.game_worst<0.08,"%v: game messages take %.0f ms more than the latency on average, %.0f at worst",c,r.game_mean*1000,r.game_worst*1000)
    }
}

// A path that reorders its datagrams by jitter, as internet paths do, neither slows a reliable stream
// nor makes it resend what arrived: with jitter alone it takes most of the link, with jitter and loss
// it keeps near what the same loss without jitter gives, and the 60 Hz unreliable game channel on the
// same connection stays on time and loses only what a later message of its own overtook.
@(test)
a_bulk_stream_keeps_its_rate_on_a_path_that_reorders :: proc(t:^testing.T) {
    Case :: struct {jitter:f64,loss:f32}
    steady:f64
    for c in ([]Case{{0.005,0},{0.02,0},{0,0.01},{0.005,0.01},{0.02,0.01}}) {
        r,ok:=bulk_stream(t,0.04,c.loss,1,12,c.jitter)
        if !ok {return}
        fmt.printfln("bulk 40 ms, %.0f ms jitter, %.0f%%: %.2f MB/s, %.2f%% resent, game %.1f ms mean, %.1f ms worst, %d/%d, %.2f%% dropped",c.jitter*1000,c.loss*100,r.delivered[0]/1e6,r.resent_share*100,r.game_mean*1000,r.game_worst*1000,r.game_got,r.game_sent,r.drop_share*100)
        if c.jitter==0 {steady=r.delivered[0];continue}
        if c.loss==0 {
            testing.expectf(t,r.delivered[0]>0.6*BULK_LINK,"%v: %.0f B/s arrive over a link of %.0f",c,r.delivered[0],BULK_LINK)
            testing.expectf(t,r.resent_share<0.02,"%v: %.1f%% of what arrived was sent again",c,r.resent_share*100)
        } else {
            testing.expectf(t,r.delivered[0]>0.8*steady,"%v: %.0f B/s arrive, %.0f with the same loss and no jitter",c,r.delivered[0],steady)
            testing.expectf(t,r.resent_share<4*f64(c.loss),"%v: %.1f%% of what arrived was sent again",c,r.resent_share*100)
        }
        // The channel keeps its order: a message that a later one overtook by jitter is dropped, which
        // happens to two consecutive ones when their spread of 2 jitter exceeds the 1/60 s between them.
        overtaken:=max(1-1.0/60/(2*c.jitter),0)
        overtaken=overtaken*overtaken/2
        testing.expectf(t,r.game_got>=int(0.9*(1-f64(c.loss))*(1-overtaken)*f64(r.game_sent)),"%v: %d of %d game messages arrive",c,r.game_got,r.game_sent)
        testing.expectf(t,r.game_mean<0.03 && r.game_worst<0.08+c.jitter,"%v: game messages take %.0f ms more than the latency on average, %.0f at worst",c,r.game_mean*1000,r.game_worst*1000)
    }
}

// Two connections that stream over the same link each get a fair share of it.
@(test)
two_bulk_streams_on_one_link_share_it :: proc(t:^testing.T) {
    r,ok:=bulk_stream(t,0.04,0,2,16)
    if !ok {return}
    fmt.printfln("shared: %.2f and %.2f MB/s",r.delivered[0]/1e6,r.delivered[1]/1e6)
    total:=r.delivered[0]+r.delivered[1]
    testing.expectf(t,total>0.6*BULK_LINK,"together %.0f B/s over a link of %.0f",total,BULK_LINK)
    testing.expectf(t,min(r.delivered[0],r.delivered[1])>0.3*total,"shares of %.0f and %.0f B/s",r.delivered[0],r.delivered[1])
}

// Steps a server and its clients at the worker's cadence of 1 ms, streaming parts to each client on
// its first len(sent)/len(clients) channels, and adds the bytes each received; false if a connection
// closed.
@(private="file")
bulk_steps :: proc(t:^testing.T,w:^Test_World,server:^Host,clients:[]^Host,on_server:[]Connection,blob:[]u8,sent:[]int,seconds:f64,got:[]int) -> bool {
    streams:=len(sent)/len(clients)
    start:=w.now
    for w.now-start<seconds {
        w.now+=0.001
        w.sim.now=w.now
        host_update(server,w.now)
        for command in host_poll(server) {
            if command.kind==.Disconnected {testing.expectf(t,false,"the server's connection closed: %v",command.reason);return false}
        }
        for &s,i in sent {
            if s==len(blob) {s=0}
            message_send(server,on_server[i/streams],i%streams,blob,&s)
        }
        for client,i in clients {
            host_update(client,w.now)
            for command in host_poll(client) {
                if command.kind==.Disconnected {testing.expectf(t,false,"the client's connection closed: %v",command.reason);return false}
                if command.kind==.Message && int(command.channel)<streams {got[i]+=len(command.data)}
            }
        }
    }
    return true
}

@(private="file") BULK_TWO :: []Channel_Desc{{kind=.Reliable,queue_bytes=4<<20},{kind=.Reliable,queue_bytes=4<<20}}

// When an outage loses all that two streams on one connection have in flight over 120 ms of round trip,
// they resume by themselves once the path returns.
@(test)
a_bulk_stream_resumes_after_an_outage :: proc(t:^testing.T) {
    blob:=make([]u8,BULK_PART);defer delete(blob)
    w:Test_World;test_world_init(&w,2,seed=41);defer test_world_destroy(&w)
    test_line(&w.sim,0,{latency=0.06,bandwidth=BULK_LINK})
    test_line(&w.sim,1,{latency=0.06})
    server:=test_host(&w,{mode=.Server,channels=BULK_TWO})
    client:=test_host(&w,{mode=.Client,channels=BULK_TWO})
    on_server,_:=test_connect(&w,server,client)
    if !testing.expect(t,on_server!=0) {return}
    sent:[2]int
    got:[1]int
    for loss in ([]f32{0,1,0}) {
        test_line(&w.sim,0,{latency=0.06,bandwidth=BULK_LINK,loss=loss})
        test_line(&w.sim,1,{latency=0.06})
        got[0]=0
        if !bulk_steps(t,&w,server,{client},{on_server},blob,sent[:],4,got[:]) {return}
    }
    testing.expectf(t,f64(got[0])/4>0.3*BULK_LINK,"after the outage %.0f B/s arrive over a link of %.0f",f64(got[0])/4,BULK_LINK)
}

@(private="file")
Large_Input :: struct {bytes:[INPUT_MAX_BYTES-8]u8}

// A client that repeats its largest inputs while half of thousands of datagrams are lost, and none of its
// own arrives, still acknowledges them: what the inputs take of a datagram never leaves out the rest.
@(test)
the_largest_inputs_leave_room_for_long_acknowledgements :: proc(t:^testing.T) {
    schema:serial.Schema;serial.schema_init(&schema);defer serial.schema_destroy(&schema)
    protocol:Protocol;protocol_init(&protocol);defer protocol_destroy(&protocol)
    input,_:=serial.schema_add(&schema,Large_Input)
    testing.expect(t,input_register(&protocol,&schema,input))
    protocol_seal(&protocol)
    blob:=make([]u8,BULK_PART);defer delete(blob)
    w:Test_World;test_world_init(&w,2,seed=43);defer test_world_destroy(&w)
    test_line(&w.sim,0,{latency=0.06,bandwidth=BULK_LINK})
    test_line(&w.sim,1,{latency=0.06})
    replication:=Replication_Desc{input_redundancy=8}
    server:=test_host(&w,{mode=.Server,protocol=&protocol,channels=BULK_TWO,replication=replication})
    client:=test_host(&w,{mode=.Client,protocol=&protocol,channels=BULK_TWO,replication=replication})
    on_server,_:=test_connect(&w,server,client)
    if !testing.expect(t,on_server!=0) {return}
    state:=u64(5)
    tick:=u32(0)
    sent:[2]int
    got:[1]int
    Phase :: struct {seconds:f64,forward,back:f32}
    for phase in ([]Phase{{3,0,0},{3,0.5,1},{3,0,0}}) {
        test_line(&w.sim,0,{latency=0.06,bandwidth=BULK_LINK,loss=phase.forward})
        test_line(&w.sim,1,{latency=0.06,loss=phase.back})
        got[0]=0
        for _ in 0..<int(phase.seconds*60) {
            tick+=1
            sample:Large_Input
            for &b in sample.bytes {b=u8(base.splitmix_next(&state))}
            input_submit(client,tick,&sample)
            host_publish(client,tick)
            host_publish(server,tick)
            if !bulk_steps(t,&w,server,{client},{on_server},blob,sent[:],1.0/60,got[:]) {return}
        }
    }
    testing.expectf(t,f64(got[0])/3>0.3*BULK_LINK,"after the lossy spell %.0f B/s arrive",f64(got[0])/3)
}

// Drops the datagram numbered drop among those its host sends, once.
@(private="file")
Drop_Once :: struct {count,drop:int}

// Thousands of tiny reliable messages held behind one lost chunk all arrive, in order, when the gap
// closes: what the receiver cannot take in one poll waits for the next.
@(test)
tiny_messages_held_behind_a_gap_arrive_without_overflowing_the_receiver :: proc(t:^testing.T) {
    COUNT :: 60000
    w:Test_World;test_world_init(&w,2,seed=47);defer test_world_destroy(&w)
    drop:=Drop_Once{drop=120}
    tap:=Test_Tap{transport.sim_transport(&w.sim,0),&drop,proc(data:rawptr,datagram:transport.Datagram) -> bool {
        d:=(^Drop_Once)(data)
        d.count+=1
        return d.count!=d.drop
    }}
    server:=new(Host)
    if !testing.expect(t,host_init(server,{mode=.Server,network=test_tap(&tap),protocol_id=77,channels=BULK_CHANNELS,frame_ops=1<<16})==.None) {free(server);return}
    w.hosts[0]=server;w.count=1
    client:=test_host(&w,{mode=.Client,channels=BULK_CHANNELS})
    on_server,_:=test_connect(&w,server,client)
    if !testing.expect(t,on_server!=0) {return}
    test_line(&w.sim,0,{latency=0.05})
    test_line(&w.sim,1,{latency=0.05})
    queued,arrived:=0,0
    for step:=0;arrived<COUNT && step<20000;step+=1 {
        w.now+=0.001
        w.sim.now=w.now
        for queued<COUNT {
            value:=u8(queued)
            if message_send(server,on_server,0,([^]u8)(&value)[:1])!=.None {break}
            queued+=1
        }
        host_update(server,w.now)
        for command in host_poll(server) {
            if command.kind==.Disconnected {testing.expectf(t,false,"the server's connection closed: %v",command.reason);return}
        }
        host_update(client,w.now)
        for command in host_poll(client) {
            if command.kind==.Disconnected {testing.expectf(t,false,"the client's connection closed: %v",command.reason);return}
            if command.kind!=.Message {continue}
            if !testing.expect(t,len(command.data)==1 && command.data[0]==u8(arrived),"the messages arrive in order") {return}
            arrived+=1
        }
    }
    testing.expectf(t,arrived==COUNT,"%d of %d messages arrive",arrived,COUNT)
}
