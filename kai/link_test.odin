package kai

import "core:fmt"
import "core:net"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:transport"

// A server of these tests that sends back what each connection brings, those
// of all of them together on one thread each.
@(private="file")
Back :: struct {
    link:Link,
    identity:Identity,
    accept:^thread.Thread,
    lock:sync.Mutex,
    readers:[dynamic]^thread.Thread,
    peer:Key, // of the last connection
}

@(private="file")
back_start :: proc(t:^testing.T,b:^Back) -> bool {
    b.identity=identity_make()
    if !testing.expect(t,link_bind(&b.link,net.IP4_Loopback,0),"a port binds") {return false}
    if !testing.expect(t,link_serve(&b.link,b.identity,8),"it is served") {return false}
    b.accept=thread.create_and_start_with_poly_data(b,proc(b:^Back) {
        defer thread_end()
        for {
            c:=link_accept(&b.link)
            if c==nil {return}
            b.peer=c.peer
            append(&b.readers,thread.create_and_start_with_poly_data(c,proc(c:^Conn) {
                defer thread_end()
                defer conn_free(c)
                buffer:=make([]u8,FRAME_MAX)
                defer delete(buffer)
                for {
                    kind,body,ok:=conn_receive(c,buffer)
                    if !ok || !conn_send(c,kind,body) {return}
                }
            },context))
        }
    },context)
    return b.accept!=nil
}

@(private="file")
back_stop :: proc(b:^Back) {
    link_accept_end(&b.link)
    if b.accept!=nil {thread.destroy(b.accept)}
    sync.mutex_lock(&b.link.lock)
    for _,c in b.link.conns {link_shut(&b.link,c)}
    sync.mutex_unlock(&b.link.lock)
    for x in b.readers {thread.destroy(x)}
    delete(b.readers)
    link_stop(&b.link)
}

@(private="file")
back_address :: proc(b:^Back) -> string {return fmt.tprintf("127.0.0.1:%d",link_port(&b.link))}

// Sends body on from and receives a message on to while it goes: the two ends
// hold less than the longest.
@(private="file")
send_and_receive :: proc(from,to:^Conn,body,buffer:[]u8) -> (kind:Msg,got:[]u8,ok:bool) {
    Send :: struct {c:^Conn,body:[]u8,ok:bool}
    s:=Send{c=from,body=body}
    run:=thread.create_and_start_with_poly_data(&s,proc(s:^Send) {
        defer thread_end()
        s.ok=conn_send(s.c,.Ok,s.body)
    })
    // The Get that the other end heard of a meeting by comes first.
    for kind=.Get;kind==.Get; {
        kind,got,ok=conn_receive(to,buffer,nil,10*time.Second)
        if !ok {break}
    }
    thread.destroy(run)
    return kind,got,ok && s.ok
}

// A message of any length crosses whole, each end knows the device of the
// other, and a connection beside another is one more stream of its link.
@(test)
messages_cross_a_link_whole :: proc(t:^testing.T) {
    b:=new(Back)
    defer free(b)
    if !back_start(t,b) {return}
    defer back_stop(b)
    me:=identity_make()
    c,e:=conn_dial(back_address(b),me,b.identity.key)
    if !testing.expect_value(t,e,Error.None) {return}
    sent,buffer:=make([]u8,FRAME_MAX-1),make([]u8,FRAME_MAX)
    defer {delete(sent);delete(buffer)}
    for &x,i in sent {x=u8(i*7+i/251)}
    for size in ([]int{0,1,1199,64<<10,FRAME_MAX-1}) {
        kind,body,ok:=send_and_receive(c,c,sent[:size],buffer)
        testing.expectf(t,ok && kind==.Ok && slice.equal(body,sent[:size]),"%d bytes come back: %v of %d",size,kind,len(body))
    }
    testing.expect(t,!conn_send(c,.Ok,sent,sent[:2]),"no message is longer than FRAME_MAX")
    testing.expect(t,b.peer==me.key && c.peer==b.identity.key,"each end knows the other's device")
    beside,be:=conn_beside(c)
    if testing.expect_value(t,be,Error.None) {
        testing.expect(t,conn_send(beside,.Event,sent[:3]))
        kind,body,ok:=conn_receive(beside,buffer)
        testing.expect(t,ok && kind==.Event && len(body)==3 && beside.peer==b.identity.key,"it goes to the same server")
        sync.mutex_lock(&b.link.lock)
        machines:=len(b.link.machines)
        sync.mutex_unlock(&b.link.lock)
        testing.expect_value(t,machines,1)
        conn_free(beside)
    }
    // A wait that runs out ends nothing.
    conn_patience(c,5*time.Millisecond)
    _,_,ok:=conn_receive(c,buffer,nil,20*time.Millisecond)
    testing.expect(t,!ok && !c.closed,"nothing came within the wait")
    // A message that began is waited for past it.
    late:=thread.create_and_start_with_poly_data(c,proc(c:^Conn) {
        defer thread_end()
        head:=[6]u8{0=2,4=u8(Msg.Ok),5=9}
        for part in ([][]u8{head[:1],head[1:5],head[5:]}) {
            sync.mutex_lock(&c.link.lock)
            link_put(c.link,c,part)
            link_wake(c.link)
            sync.mutex_unlock(&c.link.lock)
            time.sleep(75*time.Millisecond)
        }
    })
    kind,body,whole:=conn_receive(c,buffer,nil,2*time.Second)
    testing.expect(t,whole && kind==.Ok && len(body)==1 && body[0]==9,"a message that came in parts is one")
    thread.destroy(late)
    conn_close(c)
    testing.expect(t,!conn_send(c,.Ok),"a closed connection sends nothing")
    conn_free(c)
}

// What a server is not reached with, and what each end is told of it: only
// who names its key gets an answer, an end of another protocol is told so at
// once, and nothing waits longer than was said.
@(test)
a_dial_ends_at_its_time_and_says_why :: proc(t:^testing.T) {
    b:=new(Back)
    defer free(b)
    if !back_start(t,b) {return}
    defer back_stop(b)
    nobody,ne:=net.make_bound_udp_socket(net.IP4_Loopback,0)
    if !testing.expect(t,ne==nil) {return}
    defer net.close(nobody)
    silent,_:=net.bound_endpoint(nobody)
    me:=identity_make()
    stop:=true
    WITHIN :: 300*time.Millisecond
    cases:=[]struct {name,address:string,key:Key,cancel:^bool,want:Error,sooner:bool} {
        {"another key",back_address(b),identity_make().key,nil,.Unreachable,false},
        {"a port that says nothing",fmt.tprintf("127.0.0.1:%d",silent.port),b.identity.key,nil,.Unreachable,false},
        {"no key",back_address(b),{},nil,.Invalid_Argument,true},
        {"no address","[::",b.identity.key,nil,.Unreachable,true},
        {"another thread ends it",back_address(b),b.identity.key,&stop,.Unreachable,true},
    }
    for c in cases {
        began:=time.tick_now()
        made,e:=conn_dial(c.address,me,c.key,c.cancel,WITHIN)
        took:=time.tick_since(began)
        testing.expectf(t,made==nil && e==c.want,"%s: %v",c.name,e)
        testing.expectf(t,took<(c.sooner?WITHIN:4*WITHIN) && (c.sooner || took>=WITHIN*9/10),"%s: after %v",c.name,took)
        if made!=nil {conn_free(made)}
    }
    // An end of another protocol, and one that signs for a node that is not its own.
    other:transport.Udp
    if !testing.expect(t,transport.udp_open(&other,transport.address_ip4(127,0,0,1,0))) {return}
    defer transport.udp_close(&other)
    peer,_:=transport.identity_key(transport.Key(b.identity.key))
    server:=transport.address_ip4(127,0,0,1,link_port(&b.link))
    ends:=[]struct {protocol:string,signs:bool,reason:transport.Disconnect_Reason} {
        {"kai/1",true,.Protocol},
        {PROTOCOL,false,.Unauthorized},
        {PROTOCOL,true,.None},
    }
    for c in ends {
        pair:=transport.key_pair()
        endpoint:transport.Endpoint
        if !testing.expect(t,transport.endpoint_init(&endpoint,{transport=transport.udp_transport(&other),identity=pair,protocol=c.protocol,connect_timeout=0.5,allocator=context.allocator})) {return}
        defer transport.endpoint_destroy(&endpoint)
        claim,_:=transport.identity_sign(transport.Key(me.seed),c.signs?pair.public:peer,PROTOCOL)
        to,_:=transport.endpoint_connect(&endpoint,{peer=peer,claim=claim[:],addresses={server}})
        reason:=transport.Disconnect_Reason.Timeout
        for began:=time.tick_now();time.tick_since(began)<3*time.Second && reason==.Timeout; {
            for e in transport.endpoint_update(&endpoint,link_now()) {
                #partial switch e.kind {
                case .Connected:
                    reason=.None
                    transport.endpoint_abort(&endpoint,to)
                case .Disconnected: reason=e.reason
                }
            }
            transport.udp_wait(&other,0.01)
        }
        testing.expectf(t,reason==c.reason,"%s, signed %v: %v",c.protocol,c.signs,reason)
    }
}

// Bytes a connection may not carry end it, and none of those beside it.
@(test)
a_hostile_message_ends_its_connection_alone :: proc(t:^testing.T) {
    b:=new(Back)
    defer free(b)
    if !back_start(t,b) {return}
    defer back_stop(b)
    c,e:=conn_dial(back_address(b),identity_make(),b.identity.key)
    if !testing.expect_value(t,e,Error.None) {return}
    defer conn_free(c)
    buffer:=make([]u8,FRAME_MAX)
    defer delete(buffer)
    longer:=u32(FRAME_MAX+1)
    cases:=[]struct {name:string,bytes:[]u8} {
        {"no length",{0,0,0,0}},
        {"longer than any",{u8(longer),u8(longer>>8),u8(longer>>16),u8(longer>>24),1}},
        {"the longest number",{0xff,0xff,0xff,0xff,1}},
        {"no kind",{1,0,0,0,0}},
        {"a kind there is not",{1,0,0,0,u8(max(Msg))+1}},
    }
    for x in cases {
        beside,be:=conn_beside(c)
        if !testing.expect_value(t,be,Error.None) {return}
        sync.mutex_lock(&beside.link.lock)
        link_put(beside.link,beside,x.bytes)
        link_wake(beside.link)
        sync.mutex_unlock(&beside.link.lock)
        _,_,ok:=conn_receive(beside,buffer,nil,2*time.Second)
        testing.expectf(t,!ok && beside.closed,"%s: it ends",x.name)
        conn_free(beside)
        testing.expectf(t,conn_send(c,.Ok,{7}),"%s: the first goes on",x.name)
        _,body,back:=conn_receive(c,buffer,nil,2*time.Second)
        testing.expectf(t,back && len(body)==1 && body[0]==7,"%s: and is answered",x.name)
    }
}

// localhost is in both families: a server on either one alone answers, and the
// socket of the dial never takes the port of the server.
@(test)
a_dial_of_localhost_finds_a_server_of_either_family :: proc(t:^testing.T) {
    for on in ([]net.Address{net.IP4_Loopback,net.IP6_Loopback}) {
        server:Link
        identity:=identity_make()
        if !link_bind(&server,on,0) {continue} // a system without IPv6
        defer link_stop(&server)
        if !testing.expect(t,link_serve(&server,identity,8)) {return}
        ip4,ip6,_:=transport.address_resolve("localhost:1")
        if (on==net.IP4_Loopback?ip4:ip6).kind==.None {continue}
        c,e:=conn_dial(fmt.tprintf("localhost:%d",link_port(&server)),identity_make(),identity.key)
        if !testing.expectf(t,e==.None,"%v: %v",on,e) {continue}
        testing.expect(t,int(c.link.socket.address.port)!=link_port(&server))
        conn_free(c)
    }
    PORT :: 1
    for c in ([]struct {addresses:[]transport.Address,loopback:bool}{
        {{transport.address_ip4(127,0,0,1,PORT)},true},{{transport.address_ip4(192,0,2,1,PORT)},false},
        {{transport.address_ip4(127,0,0,1,PORT),{kind=.IP6,ip={15=1},port=PORT}},false},
    }) {
        socket:transport.Udp
        if !testing.expect(t,dial_socket(&socket,c.addresses)) {continue}
        testing.expectf(t,(socket.address.ip==c.addresses[0].ip && socket.address.kind==.IP4)==c.loopback && socket.address.port!=PORT,"%v: %v",c.addresses,socket.address)
        transport.udp_close(&socket)
    }
}

// A connection whose other end reads nothing fills and holds up its sender
// alone: messages of another on the same link go and come at once, and it goes
// on once it is read.
@(test)
a_connection_that_waits_holds_up_no_other :: proc(t:^testing.T) {
    server:Link
    identity:=identity_make()
    if !testing.expect(t,link_bind(&server,net.IP4_Loopback,0) && link_serve(&server,identity,8)) {return}
    defer link_stop(&server)
    c,e:=conn_dial(fmt.tprintf("127.0.0.1:%d",link_port(&server)),identity_make(),identity.key)
    if !testing.expect_value(t,e,Error.None) {return}
    defer conn_free(c)
    long,le:=conn_beside(c)
    if !testing.expect_value(t,le,Error.None) {return}
    defer conn_free(long)
    MESSAGES :: 40
    Send :: struct {c:^Conn,sent:int}
    s:=Send{c=long}
    run:=thread.create_and_start_with_poly_data(&s,proc(s:^Send) {
        defer thread_end()
        body:=make([]u8,1<<20)
        defer delete(body)
        for _ in 0..<MESSAGES {
            if !conn_send(s.c,.Chunks,body) {return}
            sync.atomic_add(&s.sent,1)
        }
    })
    defer thread.destroy(run)
    buffer:=make([]u8,FRAME_MAX)
    defer delete(buffer)
    testing.expect(t,conn_send(c,.Event))
    // The two in the order they came to the server.
    ends:[2]^Conn
    for &x in ends {x=link_accept(&server)}
    defer for x in ends {conn_free(x)}
    if ends[0].id.id!=c.id.id {ends[0],ends[1]=ends[1],ends[0]}
    other,unread:=ends[0],ends[1]
    conn_receive(other,buffer)
    // Until it holds all it may.
    for last:=-1;last!=sync.atomic_load(&s.sent); {
        last=sync.atomic_load(&s.sent)
        time.sleep(100*time.Millisecond)
    }
    held:=sync.atomic_load(&s.sent)
    testing.expectf(t,held<MESSAGES,"its sender waits: %d of %d",held,MESSAGES)
    slowest:time.Duration
    for k in 0..<100 {
        began:=time.tick_now()
        testing.expect(t,conn_send(c,.Event,{u8(k)}))
        kind,got,came:=conn_receive(other,buffer,nil,time.Second)
        if !testing.expectf(t,came && kind==.Event && len(got)==1 && got[0]==u8(k),"%d arrives",k) {break}
        slowest=max(slowest,time.tick_since(began))
    }
    testing.expectf(t,slowest<200*time.Millisecond,"each at once: %v at most",slowest)
    testing.expect_value(t,sync.atomic_load(&s.sent),held)
    for _ in 0..<MESSAGES {
        _,got,came:=conn_receive(unread,buffer)
        if !testing.expect(t,came && len(got)==1<<20,"what waited arrives once it is read") {break}
    }
}

// Two machines of a server meet once it introduces them: a message larger than
// one datagram crosses between them, and goes on without the server. Who was
// not told of a node, or is not introduced to it, does not reach it.
@(test)
two_machines_meet_by_their_server :: proc(t:^testing.T) {
    b:=new(Back)
    defer free(b)
    if !back_start(t,b) {return}
    stopped:=false
    defer if !stopped {back_stop(b)}
    ids:=[2]Identity{identity_make(),identity_make()}
    ends:[2]^Conn
    nodes:[2]transport.Key
    buffer:=make([]u8,FRAME_MAX)
    defer delete(buffer)
    for &c,i in ends {
        e:Error
        c,e=conn_dial(back_address(b),ids[i],b.identity.key)
        if !testing.expect_value(t,e,Error.None) {return}
        nodes[i]=c.link.endpoint.desc.identity.public
        // The server knows it by the node it signed for.
        conn_send(c,.Ok)
        conn_receive(c,buffer)
    }
    defer for c in ends {conn_free(c)}
    Host :: struct {u:^Link,node:transport.Key,key:Key,met:^Conn,error:Error}
    let_in :: proc(h:^Host) {
        defer thread_end()
        defer link_let_go(h.u)
        h.met,h.error=conn_await(h.u,h.node,h.key,within=1500*time.Millisecond)
    }
    // Nobody introduced them, then one that is not who the server said, and then it is.
    cases:=[]struct {name:string,introduced,awaited:bool,key:Key,meets,awaits:Error} {
        {"not introduced",false,true,ids[0].key,.Missing,.Unreachable},
        {"not awaited",true,false,ids[0].key,.Missing,.None},
        {"another device",true,true,identity_make().key,.None,.Unauthorized},
        {"introduced",true,true,ids[0].key,.None,.None},
    }
    for x in cases {
        if x.introduced {link_introduce(&b.link,nodes[0],nodes[1],.Direct)}
        host:=Host{node=nodes[0],key=x.key}
        run:^thread.Thread
        if x.awaited {
            host.u=link_hold(ends[1])
            run=thread.create_and_start_with_poly_data(&host,let_in)
        }
        began:=time.tick_now()
        c,e:=conn_meet(ends[0],nodes[1],ids[1].key,within=800*time.Millisecond)
        testing.expectf(t,e==x.meets && time.tick_since(began)<1500*time.Millisecond,"%s: %v after %v",x.name,e,time.tick_since(began))
        // The other end hears of a connection once it says something.
        if e==.None {testing.expect(t,conn_send(c,.Get))}
        if x.meets==.None && x.awaits==.None && e==.None {
            thread.destroy(run)
            run=nil
            if testing.expectf(t,host.error==.None && host.met.peer==ids[0].key && c.peer==ids[1].key,"%s: each knows the other: %v",x.name,host.error) {
                // The server goes away, and the two go on.
                back_stop(b)
                stopped=true
                sent:=make([]u8,900<<10)
                defer delete(sent)
                for &v,i in sent {v=u8(i*31)}
                _,body,ok:=send_and_receive(host.met,c,sent,buffer)
                testing.expect(t,ok && slice.equal(body,sent),"a message arrives whole")
                conn_free(host.met)
            }
        }
        if c!=nil {conn_free(c)}
        if run!=nil {thread.destroy(run)}
        testing.expectf(t,!x.awaited || host.error==x.awaits,"%s: the other end %v",x.name,host.error)
    }
}
