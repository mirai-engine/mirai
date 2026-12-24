package kai

import "core:fmt"
import "core:net"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai/eco"

// A server of these tests that sends back what each connection brings.
@(private="file")
Back :: struct {
    udp:Udp,
    identity:Identity,
    accept:^thread.Thread,
    peer:Key, // of the last connection
    others:int, // atomic: datagrams that were not the transport's
}

@(private="file")
back_start :: proc(t:^testing.T,b:^Back) -> bool {
    b.identity=identity_make()
    if !testing.expect(t,udp_bind(&b.udp,net.IP4_Loopback,0),"a port of UDP binds") {return false}
    served:=udp_serve(&b.udp,b.identity,8,8,proc(data:rawptr,bytes:[]u8,from:net.Endpoint) {
        b:=(^Back)(data)
        sync.atomic_add(&b.others,1)
        udp_answer(&b.udp,bytes,from)
    },b)
    if !testing.expect(t,served,"it is served") {return false}
    b.accept=thread.create_and_start_with_poly_data(b,proc(b:^Back) {
        defer thread_end()
        buffer:=make([]u8,FRAME_MAX+NOISE_TAG)
        defer delete(buffer)
        for {
            c:=udp_accept(&b.udp)
            if c==nil {return}
            b.peer=c.peer
            for {
                kind,body,ok:=conn_receive(c,buffer)
                if !ok || !conn_send(c,kind,body) {break}
            }
            conn_free(c)
        }
    })
    return b.accept!=nil
}

@(private="file")
back_stop :: proc(b:^Back) {
    udp_accept_end(&b.udp)
    if b.accept!=nil {thread.destroy(b.accept)}
    udp_stop(&b.udp)
}

// The X25519 key a machine derives of another's device key is the one that
// other proves, so a server has one name whatever carries the connection.
@(test)
a_device_key_names_the_same_machine_over_udp :: proc(t:^testing.T) {
    for _ in 0..<32 {
        identity:=identity_make()
        key,ok:=udp_key(identity.key)
        pair:=udp_pair(identity)
        testing.expect(t,ok && key==pair.public && key!={},"the key of a device is the public one of its pair")
    }
    // The neutral point has no such key, and most bytes are no point.
    _,neutral:=udp_key({0=1})
    testing.expect(t,!neutral,"the neutral point names nobody")
    refused:=0
    for k in 0..<64 {
        if _,ok:=udp_key({0=u8(k),5=0x77,30=3});!ok {refused+=1}
    }
    testing.expectf(t,refused>16 && refused<48,"half of the bytes are no point: %d of 64",refused)
}

@(test)
the_name_of_a_server_says_what_carries_it :: proc(t:^testing.T) {
    saved,had:=os.lookup_env(CARRIER_ENV,context.temp_allocator)
    defer if had {_=os.set_env(CARRIER_ENV,saved)} else {_=os.unset_env(CARRIER_ENV)}
    KEY :: "#0000000000000000000000000000000000000000000000000000000000000001"
    cases:=[]struct {name,env:string,carrier:Carrier,address:string} {
        {"a.b:7350"+KEY,"",.Tcp,"a.b:7350"},
        {"tcp://a.b:7350"+KEY,"eco",.Tcp,"a.b:7350"},
        {"eco://a.b:7350"+KEY,"",.Eco,"a.b:7350"},
        {"auto://[::1]:7350"+KEY,"tcp",.Auto,"[::1]:7350"},
        {"a.b:7350"+KEY,"eco",.Eco,"a.b:7350"},
        {"a.b:7350"+KEY,"auto",.Auto,"a.b:7350"},
        {"a.b:7350"+KEY,"nonsense",.Tcp,"a.b:7350"},
        {"tcp.host:1"+KEY,"",.Tcp,"tcp.host:1"},
    }
    for c in cases {
        if c.env=="" {_=os.unset_env(CARRIER_ENV)} else {_=os.set_env(CARRIER_ENV,c.env)}
        carrier,_:=server_carrier(c.name)
        address,key,ok:=server_parse(c.name)
        testing.expectf(t,ok && carrier==c.carrier && address==c.address && key==Key{31=1},"%s with %q: %v to %s",c.name,c.env,carrier,address)
    }
    _,_,ok:=server_parse("udp://a.b:7350"+KEY)
    testing.expect(t,!ok,"a carrier there is none of names no server")
}

// A message of any length crosses whole, a connection beside another takes no
// handshake, and what is not of the transport reaches who is given the rest.
@(test)
messages_cross_a_link_over_udp :: proc(t:^testing.T) {
    b:=new(Back)
    defer free(b)
    if !back_start(t,b) {return}
    defer back_stop(b)
    me:=identity_make()
    address:=fmt.tprintf("127.0.0.1:%d",udp_bound(&b.udp))
    c,e:=conn_dial(address,me,b.identity.key,carrier=.Eco)
    if !testing.expect_value(t,e,Error.None) {return}
    sent,buffer:=make([]u8,FRAME_MAX-1),make([]u8,FRAME_MAX+NOISE_TAG)
    defer {delete(sent);delete(buffer)}
    for &x,i in sent {x=u8(i*7+i/251)}
    for size in ([]int{0,1,1199,64<<10,FRAME_MAX-1}) {
        testing.expect(t,conn_send(c,.Ok,sent[:size]))
        kind,body,ok:=conn_receive(c,buffer)
        testing.expectf(t,ok && kind==.Ok && len(body)==size && string(body)==string(sent[:size]),"%d bytes come back: %v of %d",size,kind,len(body))
    }
    testing.expect(t,!conn_send(c,.Ok,sent,sent[:2]),"no message is longer than FRAME_MAX")
    testing.expect_value(t,b.peer,me.key)
    // One datagram of any length one may have: a longer body goes on the stream.
    for size in ([]int{0,DATAGRAM_MAX,DATAGRAM_MAX+1}) {
        testing.expect(t,conn_send_datagram(c,.Event,sent[:size]))
        kind,body,ok:=conn_receive(c,buffer)
        testing.expectf(t,ok && kind==.Event && string(body)==string(sent[:size]),"a datagram of %d bytes comes back: %v of %d",size,kind,len(body))
    }
    beside,be:=conn_again(c,address,me)
    if testing.expect_value(t,be,Error.None) {
        testing.expect(t,beside.stream.u==c.stream.u && beside.peer==b.identity.key,"it is on the link of the first")
        conn_free(beside)
    }
    // A wait that runs out ends nothing.
    conn_patience(c,5*time.Millisecond)
    _,_,ok:=conn_receive(c,buffer,nil,20*time.Millisecond)
    testing.expect(t,!ok && !c.closed,"nothing came within the wait")
    conn_close(c)
    testing.expect(t,!conn_send(c,.Ok) && !conn_send_datagram(c,.Ok),"a closed connection sends nothing")
    conn_free(c)

    socket,se:=net.make_bound_udp_socket(net.IP4_Loopback,0)
    if !testing.expect(t,se==nil) {return}
    defer net.close(socket)
    net.set_option(socket,.Receive_Timeout,time.Second)
    to:=net.Endpoint{net.IP4_Loopback,udp_bound(&b.udp)}
    net.send_udp(socket,transmute([]u8)string("a probe"),to)
    n,_,re:=net.recv_udp(socket,buffer)
    testing.expect(t,re==nil && string(buffer[:n])=="a probe","what another protocol sent is answered")
    // Bytes that begin as the transport's and are not are dropped.
    for k in 0..=int(max(eco.Packet)) {
        hostile:=[40]u8{0=u8(k)}
        net.send_udp(socket,hostile[:],to)
    }
    net.set_option(socket,.Receive_Timeout,50*time.Millisecond)
    _,_,re=net.recv_udp(socket,buffer)
    testing.expect(t,re!=nil && sync.atomic_load(&b.others)==1,"what only looks like the transport's is answered with nothing")
}

// A connection whose other end reads nothing fills and holds up its sender
// alone: messages and datagrams of another on the same link go and come at
// once, and it goes on once it is read.
@(test)
a_connection_that_waits_holds_up_no_other :: proc(t:^testing.T) {
    server:Udp
    identity:=identity_make()
    if !testing.expect(t,udp_bind(&server,net.IP4_Loopback,0) && udp_serve(&server,identity,8,8)) {return}
    defer udp_stop(&server)
    c,e:=conn_dial(fmt.tprintf("127.0.0.1:%d",udp_bound(&server)),identity_make(),identity.key,carrier=.Eco)
    if !testing.expect_value(t,e,Error.None) {return}
    defer conn_free(c)
    long,le:=conn_again(c,"",{})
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
    buffer:=make([]u8,FRAME_MAX+NOISE_TAG)
    defer delete(buffer)
    // They are taken in the order they were opened, whichever says something first.
    other:=udp_accept(&server)
    defer conn_free(other)
    unread:=udp_accept(&server)
    defer conn_free(unread)
    // Until it holds all it may.
    for last:=-1;last!=sync.atomic_load(&s.sent); {
        last=sync.atomic_load(&s.sent)
        time.sleep(100*time.Millisecond)
    }
    held:=sync.atomic_load(&s.sent)
    testing.expectf(t,held<MESSAGES,"its sender waits: %d of %d",held,MESSAGES)
    conn_patience(other,time.Second)
    slowest:time.Duration
    for k in 0..<100 {
        began:=time.tick_now()
        body:=[1]u8{u8(k)}
        testing.expect(t,k%2==0?conn_send_datagram(c,.Event,body[:]):conn_send(c,.Event,body[:]))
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

// Auto goes by TCP where nothing answers over UDP, and Eco by nothing else.
// Who names another key is told by TCP, and by silence over UDP.
@(test)
a_dial_falls_back_to_tcp_only_when_it_may :: proc(t:^testing.T) {
    Tcp :: struct {listener:net.TCP_Socket,identity:Identity}
    s:Tcp
    s.identity=identity_make()
    le:net.Network_Error
    s.listener,le=net.listen_tcp({net.IP4_Loopback,0})
    if !testing.expect(t,le==nil) {return}
    bound,_:=net.bound_endpoint(s.listener)
    run:=thread.create_and_start_with_poly_data(&s,proc(s:^Tcp) {
        defer thread_end()
        for _ in 0..<2 {
            socket,from,e:=net.accept_tcp(s.listener)
            if e!=nil {return}
            if c,ce:=conn_accept(socket,from,s.identity);ce==.None {conn_free(c)} else {net.close(socket)}
        }
    })
    defer {thread.destroy(run);net.close(s.listener)}
    address:=fmt.tprintf("127.0.0.1:%d",bound.port)
    me:=identity_make()
    began:=time.tick_now()
    _,e:=conn_dial(address,me,s.identity.key,within=300*time.Millisecond,carrier=.Eco)
    testing.expect_value(t,e,Error.Unreachable)
    testing.expect(t,time.tick_since(began)<2*time.Second,"it ends at its time")
    began=time.tick_now()
    c:^Conn
    c,e=conn_dial(address,me,s.identity.key,carrier=.Auto)
    if testing.expect_value(t,e,Error.None) {
        testing.expect(t,c.stream==nil && time.tick_since(began)>=UDP_FIRST,"it goes by TCP once UDP had its time")
        conn_free(c)
    }
    _,e=conn_dial(address,me,identity_make().key,within=600*time.Millisecond,carrier=.Auto)
    testing.expect_value(t,e,Error.Unauthorized)
    _,e=conn_dial(address,me,{},within=300*time.Millisecond,carrier=.Eco)
    testing.expect_value(t,e,Error.Invalid_Argument)
    stop:=true
    began=time.tick_now()
    _,e=conn_dial(address,me,s.identity.key,&stop,carrier=.Eco)
    testing.expect(t,e==.Unreachable && time.tick_since(began)<2*time.Second,"another thread ends it")
}
