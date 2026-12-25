package kai

import "base:runtime"
import "core:crypto"
import "core:net"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:transport"

// What carries Kai's connections. A Link is one UDP socket with a thread that
// runs an endpoint of the transport on it, and each Conn is a stream of that
// endpoint: a message is a u32 length, little endian, and that many bytes, its
// kind first. The streams between two machines share one handshake and one
// rate, none waits for another's losses, and they go on when either end
// changes its address or is silent for less than LINK_SILENCE.
//
// A server is named by its Ed25519 key, whose X25519 pair its link proves
// (transport.identity_pair). The link of a machine has a key of its own, its
// node, made for it and signed with the device key in the claim it connects
// with: the server knows both, and introduces one link to another by node
// (conn_meet, conn_await), so nothing of a machine listens to who it was not
// told of.
//
// Any thread may use a Conn. The lock of a link is the innermost one: nothing
// that runs under it takes another.

PROTOCOL :: "kai/25" // what both ends must agree on: every change of a message moves it

LINK_STREAMS :: 16              // connections between two machines at once
LINK_STREAM_BYTES :: 64<<10     // bytes one may always hold each way, however little the others leave
LINK_PEER_BYTES :: 20<<20       // the most one machine makes this one hold
LINK_SILENCE :: 8*time.Second   // a machine that answers nothing for this long is gone
LINK_IDLE :: 10*time.Second     // one that has no connection for this long is let go
LINK_UNUSED_MAX :: 64           // that have none, in all
LINK_UNUSED_PER_ADDRESS :: 8    // and from one address, or of a device that has another
LINK_CLOSE :: time.Second       // what is said last has this long to arrive
LINK_MEETINGS :: 16             // machines a member's link meets at once, of either end
DIAL_SECONDS :: 2 // a server that does not answer within this long is away: nothing refuses a datagram
MEET_SECONDS :: 3 // two machines that do not connect within this long do not meet
SEND_SECONDS :: 30 // a send the other end takes nothing of for this long ends the connection
@(private) LINK_TICK :: 250*time.Millisecond

Link :: struct {
    socket:transport.Udp, // any thread wakes it
    thread:^thread.Thread,
    allocator:runtime.Allocator,
    lock:sync.Mutex, // of what follows
    endpoint:transport.Endpoint,
    claim:[transport.IDENTITY_BYTES]u8, // what a member's link connects with
    machines:map[transport.Connection]Link_Machine,
    conns:map[transport.Stream]^Conn,
    moved:sync.Cond,       // a dial has its outcome, or a connection waits in accepted
    accepted:[dynamic]^Conn,
    serves:bool,
    sleeping:bool,         // its thread waits for the socket: what it is given to send wakes it
    accepts,leaving:bool,  // a server takes connections; its machines end, and then its thread
    leave_by:time.Tick,
    server:transport.Connection, // of a member's link
    outcomes:map[transport.Connection]Error, // of the attempts that came to nothing
    expects:[LINK_MEETINGS]transport.Key,    // nodes a member's link lets in (conn_await)
    meets:map[[2]transport.Key]transport.Introduction_Right, // whom a server introduces, by node (link_introduce)
    users:int,             // connections not freed, and those that wait for one (link_hold)
    ticked,looked:time.Tick,
    idle:time.Duration,    // LINK_IDLE
    local:[2]transport.Address, // where this machine reaches the internet from, IPv4 and IPv6
}

@(private)
Link_Machine :: struct {
    key:Key,
    node:transport.Key,
    address:transport.Address,
    conns:int,
    unused:time.Tick, // since it has none
}

Conn :: struct {
    link:^Link,
    id:transport.Stream,
    peer:Key,            // the device at the other end
    node:transport.Key,  // of its link: what a server introduces it by
    remote:net.Endpoint,
    send_lock:sync.Mutex,    // a message goes whole
    send_deadline:time.Tick, // direct transfers with a shared time budget
    patience:time.Duration,  // its reader's (conn_patience)
    closed:bool,         // atomic: shut down, so a thread blocked on it wakes
    // Under the lock of the link:
    ready:sync.Cond,     // something came, there is room to send, or it ended
    ended:bool,          // the other end cut it or is gone
    freed:bool,          // conn_free: what still comes is read past, no longer than until
    until:time.Tick,
}

@(private)
link_now :: proc() -> f64 {return f64(time.tick_now()._nsec)/f64(time.Second)}

// --- The thread ---

@(private)
link_start :: proc(u:^Link,desc:transport.Endpoint_Desc) -> bool {
    d:=desc
    u.allocator=context.allocator
    d.transport,d.protocol=transport.udp_transport(&u.socket),PROTOCOL
    d.max_streams,d.stream_bytes,d.peer_bytes=LINK_STREAMS,LINK_STREAM_BYTES,LINK_PEER_BYTES
    d.timeout=time.duration_seconds(LINK_SILENCE)
    d.authorize={u,link_check}
    d.allocator=u.allocator
    if !transport.endpoint_init(&u.endpoint,d) {return false}
    u.machines=make(map[transport.Connection]Link_Machine,u.allocator)
    u.conns=make(map[transport.Stream]^Conn,u.allocator)
    u.outcomes=make(map[transport.Connection]Error,u.allocator)
    u.meets=make(map[[2]transport.Key]transport.Introduction_Right,u.allocator)
    u.accepted=make([dynamic]^Conn,u.allocator)
    u.ticked,u.idle=time.tick_now(),LINK_IDLE
    return true
}

@(private)
link_thread :: proc(u:^Link) -> bool {
    c:=runtime.default_context()
    c.allocator,c.logger=u.allocator,context.logger
    u.thread=thread.create_and_start_with_poly_data(u,link_run,c)
    return u.thread!=nil
}

@(private)
link_run :: proc(u:^Link) {
    defer thread_end()
    for {
        sync.mutex_lock(&u.lock)
        u.sleeping=false
        for e in transport.endpoint_update(&u.endpoint,link_now()) {link_event(u,e)}
        if time.tick_since(u.ticked)>=LINK_TICK {link_tick(u)}
        done:=u.leaving && (len(u.machines)==0 || time.tick_since(u.leave_by)>=0)
        due:=min(transport.endpoint_due(&u.endpoint),time.duration_seconds(LINK_TICK))
        u.sleeping=due>0
        sync.mutex_unlock(&u.lock)
        if done {return}
        // With more to do at once, those that wait for the lock go first.
        if due>0 {transport.udp_wait(&u.socket,due)} else {thread.yield()}
    }
}

// Under the lock: the thread sends what was given to it.
@(private)
link_wake :: proc(u:^Link) {
    if !u.sleeping {return}
    u.sleeping=false
    transport.udp_wake(&u.socket)
}

// Whom this end lets in. A server takes any device that signed for its node:
// who is behind the key, and what it may do, is judged once it asks. A member
// takes the nodes it was told of; of one the server introduces, only that is
// known yet, and that it signed for its node is asked when it connects.
@(private)
link_check :: proc(data:rawptr,node:transport.Key,claim:[]u8) -> (bool,u32) {
    u:=(^Link)(data)
    if len(claim)==0 {return !u.serves && link_expects(u,node),0}
    _,_,signed:=transport.identity_verify(claim,node,PROTOCOL)
    return signed && (u.serves || link_expects(u,node)),0
}

@(private)
link_expects :: proc(u:^Link,node:transport.Key) -> bool {
    for x in u.expects {
        if x==node && x!={} {return true}
    }
    return false
}

@(private)
link_event :: proc(u:^Link,e:transport.Event) {
    switch e.kind {
    case .Connected:
        machine:=Link_Machine{node=e.peer,unused=time.tick_now()}
        if stats,ok:=transport.connection_stats(&u.endpoint,e.connection);ok {machine.address=stats.address}
        // Of one this end opened, whoever dialed says who it is.
        if len(e.data)>0 {
            key,_,signed:=transport.identity_verify(e.data,e.peer,PROTOCOL)
            machine.key=Key(key)
            if !signed || u.serves && !link_admits(u,&machine) {
                transport.endpoint_abort(&u.endpoint,e.connection)
                return
            }
        }
        u.machines[e.connection]=machine
        // Only what it asks for has it introduced: this lets the server do it.
        if u.server==e.connection {link_advertise(u)}
        sync.cond_broadcast(&u.moved)
    case .Disconnected:
        if machine,known:=u.machines[e.connection];known {
            delete_key(&u.machines,e.connection)
            link_introduce_end(u,machine.node)
        } else if !u.serves {
            outcome:=Error.Unreachable
            #partial switch e.reason {
            case .Unauthorized: outcome=.Unauthorized
            case .Protocol: outcome=.Version
            case .Absent: outcome=.Missing
            }
            u.outcomes[e.connection]=outcome
        }
        for id,c in u.conns {
            if id.connection!=e.connection {continue}
            c.ended=true
            sync.cond_broadcast(&c.ready)
        }
        sync.cond_broadcast(&u.moved)
    case .Opened:
        machine,known:=u.machines[e.connection]
        // The server of a member's link opens nothing on it.
        if known && (u.serves?u.accepts:e.connection!=u.server) {
            if c:=link_conn(u,e.stream,machine);c!=nil {
                if _,ae:=append(&u.accepted,c);ae==nil {
                    sync.cond_broadcast(&u.moved)
                    return
                }
                link_forget(u,c)
            }
        }
        transport.stream_reset(&u.endpoint,e.stream)
    case .Stream:
        if c:=u.conns[e.stream];c!=nil {
            if c.freed {link_drain(u,c)} else {sync.cond_broadcast(&c.ready)}
        }
    case .Reset:
        if c:=u.conns[e.stream];c!=nil {
            c.ended=true
            if c.freed {link_forget(u,c)} else {sync.cond_broadcast(&c.ready)}
        }
    case .Message:
    }
}

// Whether one more machine may stay with no connection yet. One whose device
// has a connection beside it may: a live session's own link asks for nothing.
@(private)
link_admits :: proc(u:^Link,x:^Link_Machine) -> bool {
    host :: proc(a:transport.Address) -> (ip:[16]u8) {
        ip=a.ip
        // One machine may take all of the /64 of an IPv6 address.
        if a.kind==.IP6 {for &b in ip[8:] {b=0}}
        return
    }
    unused,same:=0,0
    beside:=link_device(u,x.key)
    for _,m in u.machines {
        if m.conns>0 {continue}
        if beside {
            same+=int(m.key==x.key)
        } else if !link_device(u,m.key) {
            unused+=1
            same+=int(m.address.kind==x.address.kind && host(m.address)==host(x.address))
        }
    }
    return same<LINK_UNUSED_PER_ADDRESS && unused<LINK_UNUSED_MAX
}

// Whether a device has a connection, on any of its links.
@(private)
link_device :: proc(u:^Link,key:Key) -> bool {
    for _,m in u.machines {
        if m.conns>0 && m.key==key {return true}
    }
    return false
}

@(private)
link_tick :: proc(u:^Link) {
    now:=time.tick_now()
    u.ticked=now
    // One at a time: what goes changes the map.
    for {
        late:^Conn
        for _,c in u.conns {
            if c.freed && time.tick_diff(c.until,now)>=0 {late=c;break}
        }
        if late==nil {break}
        transport.stream_reset(&u.endpoint,late.id)
        link_forget(u,late)
    }
    for id,m in u.machines {
        if m.conns>0 || id==u.server || time.tick_diff(m.unused,now)<u.idle || u.serves && link_device(u,m.key) {continue}
        transport.endpoint_disconnect(&u.endpoint,id)
    }
    // A machine that changed networks says so at once: its server cannot reach it before.
    if u.serves || time.tick_diff(u.looked,now)<2*time.Second {return}
    first:=u.looked=={}
    u.looked=now
    local:=[2]transport.Address{transport.address_local(.IP4,1),transport.address_local(.IP6,1)}
    if !first && local!=u.local && local!={} {
        transport.endpoint_network_changed(&u.endpoint)
        link_advertise(u)
    }
    u.local=local
}

// --- Connections ---

// The connection on a stream; nil when memory ran out. Under the lock.
@(private)
link_conn :: proc(u:^Link,id:transport.Stream,machine:Link_Machine) -> ^Conn {
    c,e:=new(Conn,u.allocator)
    if e!=nil {return nil}
    c^={link=u,id=id,peer=machine.key,node=machine.node}
    c.remote,_=transport.address_to_endpoint(machine.address)
    u.conns[id]=c
    if u.conns[id]!=c {
        free(c,u.allocator)
        return nil
    }
    if m,ok:=&u.machines[id.connection];ok {m.conns+=1}
    u.users+=1
    return c
}

@(private)
link_forget :: proc(u:^Link,c:^Conn) {
    delete_key(&u.conns,c.id)
    if !c.freed {link_unuse(u,c)}
    free(c,u.allocator)
}

// Its holder frees it.
@(private)
link_unuse :: proc(u:^Link,c:^Conn) {
    c.freed=true
    u.users-=1
    if m,ok:=&u.machines[c.id.connection];ok {
        m.conns-=1
        m.unused=time.tick_now()
        // Two members meet for one thing: what was said last still goes.
        if m.conns==0 && !u.serves && c.id.connection!=u.server {transport.endpoint_disconnect(&u.endpoint,c.id.connection)}
    }
}

// Reads past what comes on a stream that nobody reads any more, which is let
// go once the other end finished it too.
@(private)
link_drain :: proc(u:^Link,c:^Conn) {
    past:[4<<10]u8
    for {
        n,end,e:=transport.stream_read(&u.endpoint,c.id,past[:])
        if end || e!=.None {
            link_forget(u,c)
            return
        }
        if n==0 {return}
    }
}

// One more connection to a machine. Under the lock.
@(private)
link_open :: proc(u:^Link,to:transport.Connection) -> (c:^Conn,error:Error) {
    machine,ok:=u.machines[to]
    if !ok {return nil,.Unreachable}
    id,e:=transport.stream_open(&u.endpoint,to)
    if e!=.None {return nil,.Unreachable}
    c=link_conn(u,id,machine)
    if c==nil {
        transport.stream_reset(&u.endpoint,id)
        return nil,.Out_Of_Memory
    }
    return c,.None
}

// Connects to a machine and opens the first connection. Under the lock, which it gives up to wait.
@(private)
link_connect :: proc(u:^Link,desc:transport.Connect_Desc,key:Key,ends:time.Tick,cancel:^bool) -> (c:^Conn,error:Error) {
    to,e:=transport.endpoint_connect(&u.endpoint,desc)
    if e!=.None {return nil,.Unreachable}
    // The thread says it knows this one before what it connected as.
    if desc.coordinator==0 {u.server=to}
    link_wake(u)
    for {
        if m,ok:=&u.machines[to];ok {
            m.key=key
            c,error=link_open(u,to)
            return c,error
        }
        if outcome,ended:=u.outcomes[to];ended {
            delete_key(&u.outcomes,to)
            return nil,outcome
        }
        // The endpoint says at ends why it came to nothing, as that the server speaks another protocol.
        if cancel!=nil && sync.atomic_load(cancel) || time.tick_since(ends)>=LINK_TICK {
            transport.endpoint_abort(&u.endpoint,to)
            link_wake(u)
            return nil,.Unreachable
        }
        sync.cond_wait_with_timeout(&u.moved,&u.lock,20*time.Millisecond)
    }
}

// Dials address (host:port, an IPv6 host in brackets) and proves identity to
// the server there, which is the one that has the key expect: one with another
// answers nothing, as one that is away. within, when not zero, is how long it
// is waited for in place of DIAL_SECONDS, sooner given up once cancel is set.
conn_dial :: proc(address:string,identity:Identity,expect:Key,cancel:^bool=nil,within:time.Duration=0) -> (c:^Conn,error:Error) {
    peer,valid:=transport.identity_key(transport.Key(expect))
    if !valid {return nil,.Invalid_Argument}
    ends:=time.tick_add(time.tick_now(),within>0?within:DIAL_SECONDS*time.Second)
    // Both families at once: the first that answers is it.
    ip4,ip6,resolved:=transport.address_resolve(address)
    if !resolved {return nil,.Unreachable}
    addresses:[2]transport.Address
    count:=0
    for a in ([2]transport.Address{ip4,ip6}) {
        if a.kind==.None {continue}
        addresses[count]=a
        count+=1
    }
    u,me:=new(Link)
    if me!=nil {return nil,.Out_Of_Memory}
    pair:=transport.key_pair()
    defer crypto.zero_explicit(&pair,size_of(pair))
    signed:bool
    u.claim,signed=transport.identity_sign(transport.Key(identity.seed),pair.public,PROTOCOL)
    bound:=dial_socket(&u.socket,addresses[:count])
    if count==0 || !signed || !bound {
        transport.udp_close(&u.socket)
        free(u)
        return nil,.Unreachable
    }
    if !link_start(u,{identity=pair,max_connections=1+LINK_MEETINGS}) {
        transport.udp_close(&u.socket)
        free(u)
        return nil,.Out_Of_Memory
    }
    error=.Out_Of_Memory
    if link_thread(u) {
        sync.mutex_lock(&u.lock)
        u.endpoint.desc.connect_timeout=max(time.duration_seconds(time.tick_diff(time.tick_now(),ends)),0.001)
        c,error=link_connect(u,{peer=peer,claim=u.claim[:],addresses=addresses[:count]},expect,ends,cancel)
        sync.mutex_unlock(&u.lock)
    }
    if c==nil {link_free(u)}
    return
}

// Opens the socket a dial of addresses goes from. One on every address may be
// given a port that a server of this very machine has on its loopback alone,
// which would take the answers: to one address of the loopback the socket is on
// that address, and to a name that is in both families (localhost), which one
// address does not reach, on another port than the server's.
@(private)
dial_socket :: proc(socket:^transport.Udp,addresses:[]transport.Address) -> bool {
    if len(addresses)==0 {return false}
    loopback :: proc(a:transport.Address) -> bool {
        e,_:=transport.address_to_endpoint(a)
        return ip_loopback(ip_of(e.address))
    }
    if len(addresses)==1 && loopback(addresses[0]) {
        on:=addresses[0]
        on.port=0
        return transport.udp_open(socket,on)
    }
    if !transport.udp_open_any(socket,0) {return false}
    for a in addresses {
        if !loopback(a) || socket.address.port!=a.port {continue}
        // The other socket holds the port while the system chooses again.
        taken:=socket^
        opened:=transport.udp_open_any(socket,0)
        transport.udp_close(&taken)
        return opened
    }
    return true
}

// One more connection to where c goes, for the same device: another stream, with no handshake.
conn_beside :: proc(c:^Conn) -> (beside:^Conn,error:Error) {
    sync.mutex_guard(&c.link.lock)
    return link_open(c.link,c.id.connection)
}

@(private)
link_free :: proc(u:^Link) {
    allocator:=u.allocator
    link_stop(u)
    free(u,allocator)
}

// --- Meetings ---

// Where a machine of its own network reaches this one.
@(private)
link_advertise :: proc(u:^Link) {
    places:[2]transport.Address
    count:=0
    port:=int(u.socket.address.port)
    if u.socket.address.ip!={} {
        places[0],count=u.socket.address,1
    } else {
        for kind in ([2]transport.Address_Kind{.IP4,.IP6}) {
            if kind==.IP6 && !u.socket.dual {continue}
            if a:=transport.address_local(kind,port);a.kind!=.None {places[count]=a;count+=1}
        }
    }
    transport.connection_advertise(&u.endpoint,u.server,places[:count])
}

// Connects to the link of node, which the server at the other end of c named
// as one of the device key and introduces to this one: both open their routers
// at once, and what one sends the other never goes by the server. Missing when
// it lets nobody in, Unreachable when nothing gets through between the two.
conn_meet :: proc(c:^Conn,node:transport.Key,key:Key,cancel:^bool=nil,within:=MEET_SECONDS*time.Second) -> (met:^Conn,error:Error) {
    u:=c.link
    ends:=time.tick_add(time.tick_now(),within)
    sync.mutex_guard(&u.lock)
    for {
        left:=time.duration_seconds(time.tick_diff(time.tick_now(),ends))
        if left<=0 {return nil,error==.None?.Unreachable:error}
        u.endpoint.desc.connect_timeout=left
        met,error=link_connect(u,{peer=node,claim=u.claim[:],coordinator=c.id.connection},key,ends,cancel)
        // It may hear of this one from the server a moment after the introduction.
        if error!=.Missing || cancel!=nil && sync.atomic_load(cancel) {return}
        sync.cond_wait_with_timeout(&u.moved,&u.lock,50*time.Millisecond)
    }
}

// The link of a member's connection, for another thread to wait on for who the
// server said comes (conn_await): it stays until link_let_go, with c freed too.
link_hold :: proc(c:^Conn) -> ^Link {
    sync.mutex_guard(&c.link.lock)
    c.link.users+=1
    return c.link
}

link_let_go :: proc(u:^Link) {
    sync.mutex_lock(&u.lock)
    u.users-=1
    last:=!u.serves && u.users==0
    sync.mutex_unlock(&u.lock)
    if last {link_free(u)}
}

// The first connection of the link of node that says something, which the
// server of a held link introduced as one of the device key: let in from now
// until it came, within passed or stop was set.
conn_await :: proc(u:^Link,node:transport.Key,key:Key,stop:^bool=nil,within:=MEET_SECONDS*time.Second) -> (met:^Conn,error:Error) {
    ends:=time.tick_add(time.tick_now(),within)
    sync.mutex_guard(&u.lock)
    place:^transport.Key
    for &x in u.expects {
        if x=={} {place=&x;break}
    }
    if node=={} || place==nil {return nil,.Unreachable}
    place^=node
    defer place^={}
    for {
        for x,i in u.accepted {
            if x.node!=node {continue}
            ordered_remove(&u.accepted,i)
            if x.peer==key {return x,.None}
            link_leave(u,x)
            return nil,.Unauthorized
        }
        left:=time.tick_diff(time.tick_now(),ends)
        if left<=0 || stop!=nil && sync.atomic_load(stop) {return nil,.Unreachable}
        sync.cond_wait_with_timeout(&u.moved,&u.lock,min(left,20*time.Millisecond))
    }
}

// --- What a connection carries ---

// Sends one message: kind and body, whole once it returns true. The other end
// may take nothing for SEND_SECONDS, or until send_deadline when it is not zero.
conn_send :: proc(c:^Conn,kind:Msg,body:..[]u8) -> bool {
    n:=1
    for b in body {n+=len(b)}
    if n>FRAME_MAX {return false}
    head:=[5]u8{u8(n),u8(n>>8),u8(n>>16),u8(n>>24),u8(kind)}
    u:=c.link
    sync.mutex_guard(&c.send_lock)
    sync.mutex_guard(&u.lock)
    defer link_wake(u)
    link_put(u,c,head[:]) or_return
    for b in body {link_put(u,c,b) or_return}
    return true
}

@(private)
link_put :: proc(u:^Link,c:^Conn,bytes:[]u8) -> bool {
    moved:=time.tick_now()
    for at:=0;at<len(bytes); {
        if sync.atomic_load(&c.closed) || c.ended {return false}
        n,e:=transport.stream_write(&u.endpoint,c.id,bytes[at:])
        if e!=.None {return false}
        at+=n
        if at==len(bytes) {break}
        now:=time.tick_now()
        if n>0 {moved=now}
        left:=SEND_SECONDS*time.Second-time.tick_diff(moved,now)
        if c.send_deadline!={} {left=min(left,time.tick_diff(now,c.send_deadline))}
        if left<=0 {return false}
        link_wake(u)
        sync.cond_wait_with_timeout(&c.ready,&u.lock,left)
    }
    return true
}

// Receives one message into buffer (FRAME_MAX bytes): its kind and body. ok is
// false once the connection ended, or while no message began, stop is set,
// wait passed or, with neither, the patience of c did. A message that began has
// SEND_SECONDS to come whole: a length past its bound, one that does not come
// or a kind there is not ends the connection.
conn_receive :: proc(
    c:^Conn,buffer:[]u8,stop:^bool=nil,wait:time.Duration=0,deadline:=time.Tick{},
) -> (kind:Msg,body:[]u8,ok:bool) {
    u:=c.link
    sync.mutex_guard(&u.lock)
    head:[4]u8
    begun:time.Tick
    defer if !ok && begun!={} {link_shut(u,c)}
    if !link_take(u,c,head[:],&begun,stop,wait,deadline) {return}
    length:=int(u32(head[0])|u32(head[1])<<8|u32(head[2])<<16|u32(head[3])<<24)
    if length<1 || length>FRAME_MAX || length>len(buffer) {return}
    plain:=buffer[:length]
    if !link_take(u,c,plain,&begun,stop,wait,deadline) {return}
    if plain[0]==0 || plain[0]>u8(max(Msg)) && plain[0]<MSG_EXTENSION {return}
    return Msg(plain[0]),plain[1:],true
}

@(private)
link_take :: proc(
    u:^Link,c:^Conn,bytes:[]u8,begun:^time.Tick,stop:^bool,wait:time.Duration,deadline:time.Tick,
) -> bool {
    started:=time.tick_now()
    for at:=0;at<len(bytes); {
        if sync.atomic_load(&c.closed) || deadline!={} && time.tick_since(deadline)>=0 {return false}
        n,end,e:=transport.stream_read(&u.endpoint,c.id,bytes[at:])
        if n>0 {
            if begun^=={} {begun^=time.tick_now()}
            at+=n
            // The other end may wait to hear that there is room again.
            link_wake(u)
            continue
        }
        if end || e!=.None || c.ended {
            link_shut(u,c)
            return false
        }
        if stop!=nil && sync.atomic_load(stop) {return false}
        if begun^!={} {
            if time.tick_since(begun^)>SEND_SECONDS*time.Second {return false}
        } else if wait>0?time.tick_since(started)>wait:stop==nil && c.patience>0 && time.tick_since(started)>=c.patience {return false}
        slice:=c.patience>0?c.patience:LINK_TICK
        if wait>0 && begun^=={} {slice=clamp(wait-time.tick_since(started),time.Millisecond,slice)}
        sync.cond_wait_with_timeout(&c.ready,&u.lock,slice)
    }
    return true
}

// How often a receive of c looks at its stop, its wait and its deadline.
conn_patience :: proc(c:^Conn,slice:time.Duration) {c.patience=slice}

// Shuts the connection down after what it was given to send, so a thread
// reading or writing it wakes; conn_free closes it.
conn_close :: proc(c:^Conn) {
    sync.mutex_guard(&c.link.lock)
    link_shut(c.link,c)
}

@(private)
link_shut :: proc(u:^Link,c:^Conn) {
    if sync.atomic_exchange(&c.closed,true) {return}
    transport.stream_finish(&u.endpoint,c.id)
    sync.cond_broadcast(&c.ready)
    link_wake(u)
}

// Frees a connection, once no thread uses it, and with a member's last one its link.
conn_free :: proc(c:^Conn) {
    u:=c.link
    sync.mutex_lock(&u.lock)
    u.users+=1
    link_leave(u,c)
    sync.mutex_unlock(&u.lock)
    link_let_go(u)
}

@(private)
link_leave :: proc(u:^Link,c:^Conn) {
    to:=c.id.connection
    link_shut(u,c)
    link_unuse(u,c)
    c.until=time.tick_add(time.tick_now(),SEND_SECONDS*time.Second)
    if to in u.machines {
        link_drain(u,c)
    } else {
        // The machine is gone: what it brought and nobody read goes with its last connection.
        link_forget(u,c)
        read:=false
        for id,other in u.conns {read||=id.connection==to && !other.freed}
        if !read {transport.endpoint_abort(&u.endpoint,to)}
    }
    link_wake(u)
}

// --- A server ---

// Binds the port of a server, 0 for one the system chooses: link_port says which.
link_bind :: proc(u:^Link,address:net.Address,port:int) -> bool {
    u^={}
    return transport.udp_open(&u.socket,transport.address_from_endpoint({address,port}))
}

link_port :: proc(u:^Link) -> int {return int(u.socket.address.port)}

// Serves, on a bound port, the machines that name the key of identity:
// connections is how many at once. relay: what it carries between those it
// introduces to be relayed (link_introduce), bytes a second in all; 0: nothing.
// False: memory ran out, and the port is closed.
link_serve :: proc(u:^Link,identity:Identity,connections:int,relay:int=0) -> bool {
    pair:=transport.identity_pair(transport.Key(identity.seed))
    defer crypto.zero_explicit(&pair,size_of(pair))
    u.serves,u.accepts=true,true
    desc:=transport.Endpoint_Desc{
        identity=pair,max_connections=2*connections+LINK_UNUSED_MAX,coordinator=true,
        introduce={u,proc(data:rawptr,from,to:transport.Key) -> transport.Introduction_Right {
            u:=(^Link)(data)
            return max(u.meets[{from,to}],u.meets[{to,from}])
        }},
        relay={enabled=relay>0,rate=max(relay/RELAY_SHARES,1),total=relay},
    }
    if !link_start(u,desc) {
        transport.udp_close(&u.socket)
        return false
    }
    if link_thread(u) {return true}
    link_stop(u)
    return false
}

RELAY_SHARES :: 8 // of what the relay carries, two machines get one each way

// The next connection of a machine, whose device its link proved: nil once
// link_accept_end was called.
link_accept :: proc(u:^Link) -> ^Conn {
    sync.mutex_guard(&u.lock)
    for u.accepts && len(u.accepted)==0 {sync.cond_wait(&u.moved,&u.lock)}
    if !u.accepts {return nil}
    c:=u.accepted[0]
    ordered_remove(&u.accepted,0)
    return c
}

// Takes no more connections, and answers a new machine as one that is away
// does; those there are go on.
link_accept_end :: proc(u:^Link) {
    sync.mutex_guard(&u.lock)
    u.accepts=false
    if u.serves {u.endpoint.desc.authorize={}}
    sync.cond_broadcast(&u.moved)
}

// Lets two nodes of a server find each other, and use its relay or not, until
// either is gone; None ends it and what the relay carries between them.
link_introduce :: proc(u:^Link,a,b:transport.Key,right:transport.Introduction_Right) {
    sync.mutex_guard(&u.lock)
    if right==.None {
        delete_key(&u.meets,[2]transport.Key{a,b})
        delete_key(&u.meets,[2]transport.Key{b,a})
        transport.relay_end(&u.endpoint,a,b)
    } else {u.meets[{a,b}]=right}
}

@(private)
link_introduce_end :: proc(u:^Link,node:transport.Key) {
    if len(u.meets)==0 {return}
    for {
        found:=false
        for pair in u.meets {
            if pair[0]==node || pair[1]==node {
                delete_key(&u.meets,pair)
                found=true
                break
            }
        }
        if !found {return}
    }
}

// Ends every connection, each after what it was given to send or LINK_CLOSE,
// and frees what u holds once every one of its Conn was freed.
link_stop :: proc(u:^Link) {
    if u.allocator.procedure==nil {
        // Bound, and never served.
        transport.udp_close(&u.socket)
        return
    }
    link_accept_end(u)
    if u.thread!=nil {
        sync.mutex_lock(&u.lock)
        for c in u.accepted {link_leave(u,c)}
        clear(&u.accepted)
        for id in u.machines {transport.endpoint_disconnect(&u.endpoint,id)}
        u.leaving,u.leave_by=true,time.tick_add(time.tick_now(),LINK_CLOSE)
        link_wake(u)
        sync.mutex_unlock(&u.lock)
        thread.join(u.thread)
        thread.destroy(u.thread)
    }
    for _,c in u.conns {free(c,u.allocator)}
    transport.endpoint_destroy(&u.endpoint)
    transport.udp_close(&u.socket)
    delete(u.conns)
    delete(u.machines)
    delete(u.outcomes)
    delete(u.meets)
    delete(u.accepted)
    u.allocator={}
}
