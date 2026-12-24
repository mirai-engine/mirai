package kai

import "base:runtime"
import "core:crypto"
import "core:crypto/_fiat/field_curve25519"
import "core:crypto/ed25519"
import "core:crypto/sha2"
import "core:net"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai/eco"
import "mirai:std/subprocess"

// Kai connections over UDP. An Udp is one socket with a thread that runs the
// transport of kai/eco on it, and each Conn on it is a stream of that
// transport: the messages of wire.odin go through unchanged, and whoever holds
// a Conn does not know what carries it. The streams of one link share its
// handshake and its rate and none waits for another's losses, and a link goes
// on when either end changes its address or the path is silent for less than
// UDP_SILENCE. Beside its stream a Conn has datagrams, which arrive soon or
// not at all (conn_send_datagram).
//
// The transport proves X25519 keys. An end's is its Ed25519 device key as the
// same point of the curve in the other coordinates (what libsodium calls
// crypto_sign_ed25519_pk_to_curve25519), so host:port#key names a server over
// either transport. Two Ed25519 keys share each X25519 one, so a machine also
// signs its own in the claim it connects with, and the server takes the key
// that signed as the peer.
//
// Any thread may use a Conn. lock is the innermost one: nothing that runs
// under it takes another.

UDP_PROTOCOL :: NOISE_PROLOGUE+" eco 1" // what both ends must agree on: the messages, and how a link carries them
UDP_STREAMS :: 16              // connections one link carries at once
UDP_STREAM_BYTES :: 64<<10     // bytes one may always hold each way, however little the others leave
UDP_PEER_BYTES :: 20<<20       // the most one link makes this machine hold
UDP_SILENCE :: 30*time.Second  // a link that answers nothing for this long is gone
UDP_IDLE :: 10*time.Second     // a link that carries no connection for this long ends
UDP_UNUSED_MAX :: 64           // links that carry none, in all
UDP_UNUSED_PER_ADDRESS :: 8    // and from one address
UDP_FIRST :: 1500*time.Millisecond // Auto tries UDP for this long before TCP
UDP_CLOSE :: time.Second       // what is said last has this long to arrive
UDP_DATAGRAMS :: 64            // that wait for the reader of a connection: past them the oldest goes
UDP_OTHERS :: 64               // bytes of the longest datagram of another protocol on a server's port
@(private) UDP_TICK :: 250*time.Millisecond

// What carries a connection, as the name of a server says it.
Carrier :: enum u8 {
    Tcp,
    Eco,  // UDP, with no other try
    Auto, // UDP, and TCP when it brings no answer
}

// A datagram that came to a server's port and is not the transport's.
Udp_Other :: #type proc(data:rawptr,bytes:[]u8,from:net.Endpoint)

Udp :: struct {
    socket:eco.Udp, // any thread sends on it
    thread:^thread.Thread,
    other:Udp_Other,
    other_data:rawptr,
    allocator:runtime.Allocator,
    lock:sync.Mutex, // of what follows
    endpoint:eco.Endpoint,
    links:map[eco.Connection]Udp_Link,
    streams:map[eco.Stream]^Udp_Stream,
    moved:sync.Cond,       // a dial has its outcome, or a connection waits in accepted
    accepted:[dynamic]^Conn,
    serves:bool,
    sleeping:bool,         // its thread waits for the socket: what it is given to send wakes it
    accepts,leaving:bool,  // a server takes connections; its links end, and then its thread
    leave_by:time.Tick,
    link:eco.Connection,   // a machine's only one
    outcome:Error,         // of its dial, once it ended
    users:int,             // its connections
    ticked,looked:time.Tick,
    local:[2]eco.Address,  // where this machine reaches the internet from, IPv4 and IPv6
    strays:[32]struct {from:net.Endpoint,size:int,bytes:[UDP_OTHERS]u8}, // for other, until the lock is free
    stray_count:int,
}

@(private)
Udp_Link :: struct {
    key:Key,
    address:eco.Address,
    connections:int,
    unused:time.Tick, // since it carries none
}

@(private)
Udp_Stream :: struct {
    u:^Udp,
    id:eco.Stream,
    c:^Conn,           // nil once it was freed: what still comes is read past
    until:time.Tick,   // and no longer than this
    ready:sync.Cond,   // something came, there is room to send, or it ended
    ended:bool,        // the other end cut it or the link is gone
    patience:time.Duration,
    datagrams:^[UDP_DATAGRAMS][eco.MESSAGE_BYTES]u8, // with the first one that comes
    sizes:[UDP_DATAGRAMS]int,
    first,count:int,
}

@(private)
udp_now :: proc() -> f64 {return f64(time.tick_now()._nsec)/f64(time.Second)}

// --- Keys ---

// The X25519 pair of a device.
@(private)
udp_pair :: proc(identity:Identity) -> eco.Key_Pair {
    seed:=identity.seed
    digest:[64]u8
    defer crypto.zero_explicit(&seed,size_of(seed))
    defer crypto.zero_explicit(&digest,size_of(digest))
    ctx:sha2.Context_512
    sha2.init_512(&ctx)
    sha2.update(&ctx,seed[:])
    sha2.final(&ctx,digest[:])
    private:eco.Key
    defer crypto.zero_explicit(&private,size_of(private))
    copy(private[:],digest[:32])
    // Clamped as Ed25519 does, it is the scalar of its public key.
    private[0]&=248
    private[31]=private[31]&127|64
    return eco.key_pair_from(private)
}

// The X25519 key of the device key: (1+y)/(1-y). False when it is no point
// of the curve, or the one that has none.
@(private)
udp_key :: proc(key:Key) -> (out:eco.Key,ok:bool) {
    k:=([32]u8)(key)
    point:ed25519.Public_Key
    if !ed25519.public_key_set_bytes(&point,k[:]) {return}
    k[31]&=127
    y,one,inverse,u:field_curve25519.Tight_Field_Element
    above,below,wide:field_curve25519.Loose_Field_Element
    field_curve25519.fe_from_bytes(&y,&k)
    field_curve25519.fe_one(&one)
    field_curve25519.fe_add(&above,&one,&y)
    field_curve25519.fe_sub(&below,&one,&y)
    field_curve25519.fe_carry_inv(&inverse,&below)
    field_curve25519.fe_relax(&wide,&inverse)
    field_curve25519.fe_carry_mul(&u,&above,&wide)
    bytes:[32]u8
    field_curve25519.fe_to_bytes(&bytes,&u)
    return eco.Key(bytes),bytes!={}
}

// --- The thread ---

@(private)
udp_start :: proc(u:^Udp,desc:eco.Endpoint_Desc) -> bool {
    d:=desc
    u.allocator=context.allocator
    // A program this one starts would hold the port past its end.
    for socket in ([2]net.UDP_Socket{u.socket.socket,u.socket.waker}) {subprocess.handle_keep(uintptr(socket))}
    d.transport={u,proc(data:rawptr,batch:[]eco.Datagram) {
        s:=&(^Udp)(data).socket
        eco.udp_transport(s).send(s,batch)
    },udp_receive}
    d.protocol=UDP_PROTOCOL
    d.max_streams,d.stream_bytes,d.peer_bytes=UDP_STREAMS,UDP_STREAM_BYTES,UDP_PEER_BYTES
    d.timeout=time.duration_seconds(UDP_SILENCE)
    d.allocator=u.allocator
    if !eco.endpoint_init(&u.endpoint,d) {return false}
    u.links=make(map[eco.Connection]Udp_Link,u.allocator)
    u.streams=make(map[eco.Stream]^Udp_Stream,u.allocator)
    u.accepted=make([dynamic]^Conn,u.allocator)
    u.ticked=time.tick_now()
    return true
}

@(private)
udp_thread :: proc(u:^Udp) -> bool {
    c:=runtime.default_context()
    c.allocator,c.logger=u.allocator,context.logger
    u.thread=thread.create_and_start_with_poly_data(u,udp_run,c)
    return u.thread!=nil
}

// What arrived for the transport. The rest waits in strays: whoever takes it
// may hold locks of its own. Under the lock. A server that takes no more
// connections answers nobody who asks for a link.
@(private)
udp_receive :: proc(data:rawptr,batch:[]eco.Datagram) -> int {
    u:=(^Udp)(data)
    n:=eco.udp_transport(&u.socket).receive(&u.socket,batch)
    if u.other==nil {return n}
    kept:=0
    for d in batch[:n] {
        if len(d.bytes)==0 || d.bytes[0]<=u8(max(eco.Packet)) {
            if !u.accepts && len(d.bytes)>0 && (d.bytes[0]==u8(eco.Packet.Initiate) || d.bytes[0]==u8(eco.Packet.Invited)) {continue}
            batch[kept]=d
            kept+=1
            continue
        }
        if len(d.bytes)>UDP_OTHERS || u.stray_count==len(u.strays) {continue}
        x:=&u.strays[u.stray_count]
        x.from,_=eco.address_to_endpoint(d.address)
        x.size=copy(x.bytes[:],d.bytes)
        u.stray_count+=1
    }
    return kept
}

@(private)
udp_run :: proc(u:^Udp) {
    defer thread_end()
    strays:type_of(u.strays)
    for {
        sync.mutex_lock(&u.lock)
        u.sleeping=false
        for e in eco.endpoint_update(&u.endpoint,udp_now()) {udp_event(u,e)}
        if time.tick_since(u.ticked)>=UDP_TICK {udp_tick(u)}
        done:=u.leaving && (len(u.links)==0 || time.tick_since(u.leave_by)>=0)
        due:=min(eco.endpoint_due(&u.endpoint),time.duration_seconds(UDP_TICK))
        u.sleeping=due>0
        count:=u.stray_count
        copy(strays[:],u.strays[:count])
        u.stray_count=0
        sync.mutex_unlock(&u.lock)
        for &x in strays[:count] {u.other(u.other_data,x.bytes[:x.size],x.from)}
        if done {return}
        // With more to do at once, those that wait for the lock go first.
        if due>0 {eco.udp_wait(&u.socket,due)} else {thread.yield()}
    }
}

// Under the lock: the thread sends what was given to it.
@(private)
udp_wake :: proc(u:^Udp) {
    if !u.sleeping {return}
    u.sleeping=false
    eco.udp_wake(&u.socket)
}

@(private)
udp_event :: proc(u:^Udp,e:eco.Event) {
    switch e.kind {
    case .Connected:
        link:=Udp_Link{unused=time.tick_now()}
        if stats,ok:=eco.connection_stats(&u.endpoint,e.connection);ok {link.address=stats.address}
        if u.serves {
            key,_,signed:=eco.identity_verify(e.data,e.peer,UDP_PROTOCOL)
            if !signed || !udp_admits(u,link.address) {
                eco.endpoint_abort(&u.endpoint,e.connection)
                return
            }
            link.key=Key(key)
        }
        u.links[e.connection]=link
        sync.cond_broadcast(&u.moved)
    case .Disconnected:
        delete_key(&u.links,e.connection)
        #partial switch e.reason {
        case .Unauthorized: u.outcome=.Unauthorized
        case .Protocol: u.outcome=.Version
        case: u.outcome=.Unreachable
        }
        for id,s in u.streams {
            if id.connection!=e.connection {continue}
            s.ended=true
            sync.cond_broadcast(&s.ready)
        }
        sync.cond_broadcast(&u.moved)
    case .Opened:
        link,linked:=&u.links[e.connection]
        if !linked || !u.accepts {
            eco.stream_reset(&u.endpoint,e.stream)
            return
        }
        c:=udp_conn(u,e.stream,link.key,link.address)
        if c!=nil {
            if _,ae:=append(&u.accepted,c);ae==nil {
                sync.cond_broadcast(&u.moved)
                return
            }
            udp_forget(u,c.stream)
            conn_release(c)
        }
        eco.stream_reset(&u.endpoint,e.stream)
    case .Stream:
        if s:=u.streams[e.stream];s!=nil {
            if s.c==nil {udp_drain(u,s)} else {sync.cond_broadcast(&s.ready)}
        }
    case .Reset:
        if s:=u.streams[e.stream];s!=nil {
            s.ended=true
            if s.c==nil {udp_forget(u,s)} else {sync.cond_broadcast(&s.ready)}
        }
    case .Message:
        // The stream it is of, then a message as conn_send takes it.
        if len(e.data)<5 {return}
        number:=u32(e.data[0])|u32(e.data[1])<<8|u32(e.data[2])<<16|u32(e.data[3])<<24
        s:=u.streams[{e.connection,number}]
        if s==nil || s.c==nil {return}
        if s.datagrams==nil {
            me:runtime.Allocator_Error
            if s.datagrams,me=new([UDP_DATAGRAMS][eco.MESSAGE_BYTES]u8,u.allocator);me!=nil {return}
        }
        if s.count==UDP_DATAGRAMS {
            s.first=(s.first+1)%UDP_DATAGRAMS
            s.count-=1
        }
        at:=(s.first+s.count)%UDP_DATAGRAMS
        s.sizes[at]=copy(s.datagrams[at][:],e.data[4:])
        s.count+=1
        sync.cond_broadcast(&s.ready)
    }
}

// Whether one more link from address may stand with no connection on it.
@(private)
udp_admits :: proc(u:^Udp,address:eco.Address) -> bool {
    host :: proc(a:eco.Address) -> (ip:[16]u8) {
        ip=a.ip
        // One machine may take all of the /64 of an IPv6 address.
        if a.kind==.IP6 {for &b in ip[8:] {b=0}}
        return
    }
    unused,same:=0,0
    for _,l in u.links {
        if l.connections>0 {continue}
        unused+=1
        if l.address.kind==address.kind && host(l.address)==host(address) {same+=1}
    }
    return unused<UDP_UNUSED_MAX && same<UDP_UNUSED_PER_ADDRESS
}

@(private)
udp_tick :: proc(u:^Udp) {
    now:=time.tick_now()
    u.ticked=now
    // One at a time: what goes changes the map.
    for {
        late:^Udp_Stream
        for _,s in u.streams {
            if s.c==nil && time.tick_diff(s.until,now)>=0 {late=s;break}
        }
        if late==nil {break}
        eco.stream_reset(&u.endpoint,late.id)
        udp_forget(u,late)
    }
    if u.serves {
        for id,l in u.links {
            if l.connections==0 && time.tick_diff(l.unused,now)>=UDP_IDLE {eco.endpoint_disconnect(&u.endpoint,id)}
        }
        return
    }
    // A machine that changed networks says so at once: its server cannot reach it before.
    if time.tick_diff(u.looked,now)<2*time.Second {return}
    first:=u.looked=={}
    u.looked=now
    local:=[2]eco.Address{eco.address_local(.IP4,1),eco.address_local(.IP6,1)}
    if !first && local!=u.local && local!={} {eco.endpoint_network_changed(&u.endpoint)}
    u.local=local
}

// --- Connections ---

// The connection on a stream; nil when memory ran out. Under the lock.
@(private)
udp_conn :: proc(u:^Udp,id:eco.Stream,peer:Key,address:eco.Address) -> ^Conn {
    c,ce:=new(Conn,u.allocator)
    s,se:=new(Udp_Stream,u.allocator)
    if ce==nil && se==nil {
        u.streams[id]=s
        if u.streams[id]==s {
            s^={u=u,id=id,c=c}
            c^={stream=s,peer=peer,allocator=u.allocator}
            c.remote,_=eco.address_to_endpoint(address)
            if l,ok:=&u.links[id.connection];ok {l.connections+=1}
            u.users+=1
            return c
        }
    }
    free(c,u.allocator)
    free(s,u.allocator)
    return nil
}

@(private)
udp_forget :: proc(u:^Udp,s:^Udp_Stream) {
    delete_key(&u.streams,s.id)
    if s.c!=nil {udp_unuse(u,s)}
    if s.datagrams!=nil {crypto.zero_explicit(s.datagrams,size_of(s.datagrams^))}
    free(s.datagrams,u.allocator)
    free(s,u.allocator)
}

// Its connection is freed.
@(private)
udp_unuse :: proc(u:^Udp,s:^Udp_Stream) {
    s.c=nil
    u.users-=1
    if l,ok:=&u.links[s.id.connection];ok {
        l.connections-=1
        l.unused=time.tick_now()
    }
}

// Reads past what comes on a stream that nobody reads any more, which is let
// go once the other end finished it too.
@(private)
udp_drain :: proc(u:^Udp,s:^Udp_Stream) {
    past:[4<<10]u8
    for {
        n,end,e:=eco.stream_read(&u.endpoint,s.id,past[:])
        if end || e!=.None {
            udp_forget(u,s)
            return
        }
        if n==0 {return}
    }
}

// What came next of c, at most len(bytes) of it, within its patience. A
// datagram goes ahead of the stream where a message may begin.
@(private)
udp_take :: proc(c:^Conn,bytes:[]u8,begins:bool) -> (n:int,took:Took) {
    s:=c.stream
    u:=s.u
    started:=time.tick_now()
    sync.mutex_lock(&u.lock)
    defer sync.mutex_unlock(&u.lock)
    for {
        if sync.atomic_load(&c.closed) {return 0,.End}
        if begins && s.count>0 {return 0,.Datagram}
        end:bool
        e:eco.Error
        n,end,e=eco.stream_read(&u.endpoint,s.id,bytes)
        if n>0 {
            // The other end may wait to hear that there is room again.
            udp_wake(u)
            return n,.Some
        }
        if end || e!=.None || s.ended {return 0,.End}
        if s.patience>0 {
            left:=s.patience-time.tick_since(started)
            if left<=0 {return 0,.Later}
            sync.cond_wait_with_timeout(&s.ready,&u.lock,left)
        } else {
            sync.cond_wait(&s.ready,&u.lock)
        }
    }
}

// The datagram udp_take said there is, into buffer.
@(private)
udp_datagram :: proc(c:^Conn,buffer:[]u8) -> []u8 {
    s:=c.stream
    sync.mutex_lock(&s.u.lock)
    defer sync.mutex_unlock(&s.u.lock)
    if s.count==0 {return nil}
    n:=copy(buffer,s.datagrams[s.first][:s.sizes[s.first]])
    s.first=(s.first+1)%UDP_DATAGRAMS
    s.count-=1
    return buffer[:n]
}

// Sends parts on the stream of c, whole once it returns true: the transport
// holds them. deadline, when not zero, bounds it; SEND_SECONDS does the wait
// for an other end that takes nothing.
@(private)
udp_put :: proc(c:^Conn,deadline:time.Tick,parts:..[]u8) -> bool {
    s:=c.stream
    u:=s.u
    sync.mutex_lock(&u.lock)
    defer sync.mutex_unlock(&u.lock)
    defer udp_wake(u)
    moved:=time.tick_now()
    for part in parts {
        for at:=0;at<len(part); {
            if sync.atomic_load(&c.closed) || s.ended {return false}
            n,e:=eco.stream_write(&u.endpoint,s.id,part[at:])
            if e!=.None {return false}
            at+=n
            now:=time.tick_now()
            if n>0 {moved=now}
            if at==len(part) {break}
            left:=SEND_SECONDS*time.Second-time.tick_diff(moved,now)
            if deadline!={} {left=min(left,time.tick_diff(now,deadline))}
            if left<=0 {return false}
            udp_wake(u)
            sync.cond_wait_with_timeout(&s.ready,&u.lock,left)
        }
    }
    return true
}

// conn_send_datagram over UDP, of at most DATAGRAM_MAX bytes.
@(private)
udp_send_datagram :: proc(c:^Conn,kind:Msg,body:..[]u8) -> bool {
    s:=c.stream
    u:=s.u
    message:[eco.MESSAGE_BYTES]u8=---
    number:=transmute([4]u8)u32le(s.id.id)
    copy(message[:],number[:])
    message[4]=u8(kind)
    n:=5
    for b in body {n+=copy(message[n:],b)}
    sync.mutex_lock(&u.lock)
    defer sync.mutex_unlock(&u.lock)
    if sync.atomic_load(&c.closed) || s.ended {return false}
    // With no room for it at the rate of the path, it is lost here.
    e:=eco.message_send(&u.endpoint,s.id.connection,0,message[:n])
    udp_wake(u)
    return e==.None || e==.Full
}

// Ends the stream of c after what it was given to send, and whoever waits on it.
@(private)
udp_shut :: proc(c:^Conn) {
    s:=c.stream
    sync.mutex_lock(&s.u.lock)
    defer sync.mutex_unlock(&s.u.lock)
    eco.stream_finish(&s.u.endpoint,s.id)
    sync.cond_broadcast(&s.ready)
    udp_wake(s.u)
}

// Lets the stream of c go, and with a machine's last connection its link.
@(private)
udp_leave :: proc(c:^Conn) {
    s:=c.stream
    u:=s.u
    sync.mutex_lock(&u.lock)
    eco.stream_finish(&u.endpoint,s.id)
    udp_unuse(u,s)
    s.until=time.tick_add(time.tick_now(),SEND_SECONDS*time.Second)
    link:=s.id.connection
    if link in u.links {
        udp_drain(u,s)
    } else {
        // The link is gone: what it brought and nobody read goes with its last connection.
        udp_forget(u,s)
        read:=false
        for id,other in u.streams {read||=id.connection==link && other.c!=nil}
        if !read {eco.endpoint_abort(&u.endpoint,link)}
    }
    last:=!u.serves && u.users==0
    udp_wake(u)
    sync.mutex_unlock(&u.lock)
    if last {udp_free(u)}
}

@(private)
udp_port :: proc(c:^Conn) -> int {return int(c.stream.u.socket.address.port)}

// --- A machine ---

// Dials address (conn_dial) and opens the first connection of a link.
@(private)
udp_dial :: proc(address:string,identity:Identity,expect:Key,cancel:^bool,within:time.Duration) -> (c:^Conn,error:Error) {
    peer,valid:=udp_key(expect)
    if !valid || expect=={} {return nil,.Invalid_Argument}
    began:=time.tick_now()
    limit:=within>0?within:DIAL_SECONDS*time.Second
    // Both families at once: the first that answers is the link. A socket on
    // every address may be given a port that a server of this very machine has
    // on its loopback alone, which would take the answers: to a server there,
    // the socket is on the loopback too.
    endpoints:[2]net.Endpoint
    re:net.Network_Error
    endpoints[0],endpoints[1],re=net.resolve(address)
    if re!=nil {return nil,.Unreachable}
    addresses:[2]eco.Address
    count:=0
    within_machine:net.Address
    for e in endpoints {
        if e.address==nil {continue}
        addresses[count]=eco.address_from_endpoint(e)
        count+=1
        if ip_loopback(ip_of(e.address)) {within_machine=e.address}
    }
    u,me:=new(Udp)
    if me!=nil {return nil,.Out_Of_Memory}
    pair:=udp_pair(identity)
    defer crypto.zero_explicit(&pair,size_of(pair))
    claim,signed:=eco.identity_sign(eco.Key(identity.seed),pair.public,UDP_PROTOCOL)
    bound:=count==1 && within_machine!=nil?eco.udp_open(&u.socket,eco.address_from_endpoint({within_machine,0})):eco.udp_open_any(&u.socket,0)
    if count==0 || !signed || !bound {
        eco.udp_close(&u.socket)
        free(u)
        return nil,.Unreachable
    }
    left:=max(limit-time.tick_since(began),time.Millisecond)
    if !udp_start(u,{identity=pair,max_connections=1,connect_timeout=time.duration_seconds(left)}) {
        eco.udp_close(&u.socket)
        free(u)
        return nil,.Out_Of_Memory
    }
    le:eco.Error
    u.link,le=eco.endpoint_connect(&u.endpoint,{peer=peer,claim=claim[:],addresses=addresses[:count]})
    error=.Unreachable
    if le==.None && udp_thread(u) {
        sync.mutex_lock(&u.lock)
        for {
            if l,ok:=u.links[u.link];ok {
                l.key=expect
                u.links[u.link]=l
                c,error=udp_open(u)
                break
            }
            if u.outcome!=.None {error=u.outcome;break}
            if cancel!=nil && sync.atomic_load(cancel) {break}
            sync.cond_wait_with_timeout(&u.moved,&u.lock,20*time.Millisecond)
        }
        sync.mutex_unlock(&u.lock)
    }
    if c==nil {udp_free(u)}
    return
}

@(private)
udp_free :: proc(u:^Udp) {
    allocator:=u.allocator
    udp_stop(u)
    free(u,allocator)
}

// One more connection on the link of a machine. Under the lock.
@(private)
udp_open :: proc(u:^Udp) -> (c:^Conn,error:Error) {
    link,ok:=u.links[u.link]
    if !ok {return nil,.Unreachable}
    id,e:=eco.stream_open(&u.endpoint,u.link)
    if e!=.None {return nil,.Unreachable}
    c=udp_conn(u,id,link.key,link.address)
    if c==nil {
        eco.stream_reset(&u.endpoint,id)
        return nil,.Out_Of_Memory
    }
    return c,.None
}

// --- A server ---

// Binds the port of a server, 0 for one the system chooses: udp_bound says which.
udp_bind :: proc(u:^Udp,address:net.Address,port:int) -> bool {
    u^={}
    return eco.udp_open(&u.socket,eco.address_from_endpoint({address,port}))
}

udp_bound :: proc(u:^Udp) -> int {return int(u.socket.address.port)}

// Serves links to who names the key of identity, on a bound port.
// connections: how many at once, and per_key of one device. other is given
// what comes to the port and is not the transport's, on the thread that reads
// it. False: memory ran out, and the port is closed.
udp_serve :: proc(u:^Udp,identity:Identity,connections,per_key:int,other:Udp_Other=nil,data:rawptr=nil) -> bool {
    pair:=udp_pair(identity)
    defer crypto.zero_explicit(&pair,size_of(pair))
    u.serves,u.accepts,u.other,u.other_data=true,true,other,data
    // Who is behind the key, and what it may do, is judged as over TCP: once it asks.
    check:=eco.Authorize{nil,proc(data:rawptr,peer:eco.Key,claim:[]u8) -> bool {
        _,_,ok:=eco.identity_verify(claim,peer,UDP_PROTOCOL)
        return ok
    }}
    if !udp_start(u,{identity=pair,authorize=check,max_connections=connections+UDP_UNUSED_MAX,max_per_key=per_key}) {
        eco.udp_close(&u.socket)
        return false
    }
    if udp_thread(u) {return true}
    udp_stop(u)
    return false
}

// The next connection of a machine, whose key its link proved: nil once
// udp_accept_end was called.
udp_accept :: proc(u:^Udp) -> ^Conn {
    sync.mutex_lock(&u.lock)
    defer sync.mutex_unlock(&u.lock)
    for u.accepts && len(u.accepted)==0 {sync.cond_wait(&u.moved,&u.lock)}
    if !u.accepts {return nil}
    c:=u.accepted[0]
    ordered_remove(&u.accepted,0)
    return c
}

// Takes no more connections; those there are go on.
udp_accept_end :: proc(u:^Udp) {
    sync.mutex_lock(&u.lock)
    u.accepts=false
    sync.cond_broadcast(&u.moved)
    sync.mutex_unlock(&u.lock)
}

// Sends the answer to what other was given.
udp_answer :: proc(u:^Udp,bytes:[]u8,to:net.Endpoint) {
    batch:=[1]eco.Datagram{{eco.address_from_endpoint(to),bytes}}
    eco.udp_transport(&u.socket).send(&u.socket,batch[:])
}

// Ends every link, each after what it was given to send or UDP_CLOSE, and
// frees what u holds once every connection on it was freed.
udp_stop :: proc(u:^Udp) {
    if u.allocator.procedure==nil {
        // Bound, and never served.
        eco.udp_close(&u.socket)
        return
    }
    udp_accept_end(u)
    for c in u.accepted {conn_free(c)}
    clear(&u.accepted)
    if u.thread!=nil {
        sync.mutex_lock(&u.lock)
        for id in u.links {eco.endpoint_disconnect(&u.endpoint,id)}
        u.leaving,u.leave_by=true,time.tick_add(time.tick_now(),UDP_CLOSE)
        udp_wake(u)
        sync.mutex_unlock(&u.lock)
        thread.join(u.thread)
        thread.destroy(u.thread)
    }
    for _,s in u.streams {
        free(s.datagrams,u.allocator)
        free(s,u.allocator)
    }
    eco.endpoint_destroy(&u.endpoint)
    eco.udp_close(&u.socket)
    delete(u.streams)
    delete(u.links)
    delete(u.accepted)
    u.allocator={}
}

// The address this machine reaches the other end of c from.
@(private)
udp_local :: proc(c:^Conn) -> Ip {
    local,_:=eco.address_to_endpoint(eco.address_toward(eco.address_from_endpoint(c.remote),1))
    return ip_of(local.address)
}
