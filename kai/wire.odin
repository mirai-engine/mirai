package kai

import "base:runtime"
import "core:crypto"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai/eco"
import "mirai:std/base"
import "mirai:store"

// One Kai connection: a stream of messages between a machine and a server,
// over TCP or over UDP (udp.odin). Over UDP a frame is a u32 length and the
// message, on a stream that is sealed already. The rest says how it is over
// TCP, that the kernel's own congestion control runs at the link's speed:
// each end sends
// WIRE_BANNER first and ends the connection when it reads another, so two
// builds that speak different wires say so and neither waits on a handshake
// that cannot end. The three handshake messages
// (noise.odin) have fixed sizes, so neither end reads a length it did not
// authenticate; every frame after them is a u32 length, little endian, and
// that many bytes: ChaChaPoly of one message of at most FRAME_MAX bytes, its
// kind first. Nothing here is trusted: a length past its
// bound, a frame that does not open or a message that does not parse ends the
// connection.

KAI_PORT :: 7350 // of a server: its TCP, and its UDP with the echo
WIRE_BANNER :: "KAI0023\n" // the wire an end speaks, in the clear before its handshake
FRAME_MAX :: 1<<20+64<<10 // a message: a reply of chunks fills up to FRAME_FILL
FRAME_FILL :: 1<<20
WANT_MAX :: 4096 // addresses one request names
MSG_EXTENSION :: 0xc0 // the first of the kinds of what a program adds to its server (hub.Extension); its own are under it

// The kinds of messages, each a byte and its body.
Msg :: enum u8 {
    None,
    Chunks,        // id, count u16 x (address, codec u8, raw u32, stored u32, bytes): chunks.odin
    Lack,          // id, count u16 x address: chunks asked that the server does not hold
    // A server's requests (kai/hub answers them, kai/remote asks them): after
    // the kind, a u32 id its asker chose and the body; Ok or Fail answers that
    // id, after the Chunks and Lack of a Graph or a Get, which carry it too.
    Ok,            // id, then what the request answers
    Fail,          // id, code u8 (Refusal), then why as text
    Team_Usage,     // team -> Team_Usage, for a member
    Team_Create,    // team, name, person, device, operator secret [32]u8
    Team_Read,      // team -> the team's document as its reader may see it
    Member_Set,    // team, key, role u8, person, device
    Member_Remove, // team, key
    Repo_Set,      // team, repo, access u8, min_role u8, name, count u16 x (key, role u8): the repository as authority.Repo says it
    Repo_Remove,   // team, repo -> Ok
    Invite_Make,   // team, role u8, seconds u32, person -> secret [32]u8
    Invite_Redeem, // team, secret, person, device -> role u8
    Invite_Drop,   // team, hash
    Token_Make,    // team, scopes u8, seconds u32, label -> secret [32]u8
    Token_Use,     // team, secret -> scopes u8
    Token_Drop,    // team, hash
    Refs_Read,     // team, repo -> the repository's refs document: its branches, heads and locks
    Graph,         // team, repo, want, count u16 x have -> Chunks of every commit and folder want reaches that no have does
    Missing,       // team, repo, count u16 x address -> room u64, count u16 x address: the bytes the team's quota and the server's disk leave to write there, and those the repository's store lacks; a zero repo (CACHE) names the team's cache, here and in Put, Put_End and Get
    Put,           // team, repo, then a Chunks body: no answer until Put_End
    Put_End,       // team, repo -> chunks u32, bytes u64 kept since the last Put_End, or the first refusal of a Put
    Get,           // team, repo, count u16 x address -> Chunks in order, Lack for those not there
    Packed,        // team, repo, count u16 x address -> packs u16, chunks u16, packs x URL, chunks x Packed_Chunk: where the server's bucket has some of them
    Head_Set,      // team, repo, target, count u16 x target, and after a zero target count u16 x target -> missing u32, held: when missing is 0 this device has a head at the first target. Of the others end those the first target reaches a later version of whole, and of all its heads those that a branch or another of them reaches; the rest stay. A zero first target ends the others as they are and adds one at each of the last list, which they or another of its heads reached
    Branch_Move, // team, repo, expect, next, force u8, name -> missing u32, held: moved when missing is 0 and held is next; Fail(Diverged) when next does not come from expect, or when a zero next would remove a branch main does not reach and force is not set; Fail(Locked) when a lock keeps a path it changes from its mover
    Branch_Protect, // team, repo, protected u8, name -> Ok: an admin's; a protected branch is not removed, as main takes it in either
    Head_Retire,   // team, repo, key, count u16 x target -> retired u16: the heads of the device key at them end; another device's, for an admin
    Lock_Set,      // team, repo, kind u8 (authority.Lock_Kind), min_role u8, force u8, base (the address of the file where the locker stands; zero: none, and of a protected path), path, count u16 x key -> Ok; one that is Taken names its taker alone, Fail(Stale) when main has another version of the file
    Lock_Drop,     // team, repo, force u8, count u16 x path -> dropped u16
    // Fail(Locked) of a Branch_Move or a Lock_Set names the lock in the way after the code: the key of who stands behind it, and its path.
    Cache_Holds,   // team, toolchain [32]u8 (zero withdraws), ip [16]u8, port u16
    Cache_Sources, // team, toolchain, ip, port, wan u8 -> count u8 x Cache_Source
    Cache_Get,     // team, count u16 x key, shader u8 -> count x output address (zero: a miss)
    Cache_Put,     // team, key, output, shader u8 (an admin's or a token's alone) -> the output that stands for key
    Watch,         // team -> Ok, then an Event of this id whenever the team or the refs of a repository of it this device reads move
    Note,          // team, to key, bytes (at most NOTE_MAX) -> how many connections of that member, watching the team, it went to
    Event,         // id, kind u8 (Event_Kind), team, then a repository's id (Refs), nothing (Team), who sent it and its bytes (Note) or who to meet, its ip [16]u8 (Ip) and port u16, the repository and the revision (Meet)
    Holds,         // team, repo, revision, ip [16]u8 (Ip), port u16, on a connection that watches team: this machine holds the files of revision (zero: of none) and meets a member there
    Sources,       // team, repo, revision, ip [16]u8, port u16 -> count u8 x (key, ip [16]u8, port u16): members online that lock revision's files, each told to meet the asker at that port
    Audit_Read,    // team, limit u16 -> the last lines of the team's log, oldest first (authority.audit_parse reads one): an admin's
    Team_Policy,    // team, cache policy u8 (authority.Cache_Policy) -> Ok: an admin's
    Cache_Purge,   // team, since i64 (ns; 0: ever) -> removed u32: the keys set or asked for since, forgotten; an admin's
    Cache_Stats,   // team -> bytes u64, entries u32: what the team's cache holds
    Obliterate,    // team, repo, count u16 x object -> added u16: an admin's; the objects leave the server's disk at once, and a Put or a ref that names one again is Fail(Gone)
    Artifact_Set,  // team, repo, commit, digest, size i64, keep count u16, keep days u16, platform, label -> Ok (authority.Artifact_Record)
    Artifact_List, // team, repo, commit, platform, label (zero and empty: any) -> an Artifacts document of those there are, oldest first
    Artifact_Drop, // team, repo, commit, platform, label (empty: any) -> dropped u16
    Sweep_Stats,   // team -> Sweep_Stats: an admin's
    // A live session of the editor (kai/hub/sessions.odin): what the server keeps of it lives as
    // long as the watching connection of its host.
    Session_Echo_Token, // team -> token [16]u8: what this connection sends the server's UDP port (ECHO_PROBE) so it sees where its datagrams come from
    Session_Open,  // team, repo, revision, dh [32]u8, count u8 x (ip [16]u8, port u16): on a connection that watches team, this device hosts a session of repo at revision, as dh; its own candidates
    Session_Close, // team: the session this connection hosts ends
    Session_List,  // team, repo (zero: every one it reads) -> count u8 x (repo, host key, revision, dh [32]u8): the sessions open where this device has a role of its own
    Session_Join,  // team, repo, host key, dh [32]u8, count u8 x (ip [16]u8, port u16) -> role u8, revision, dh [32]u8 of the host, count u8 x (ip [16]u8, port u16): the host is told the same of the guest (Session_Meet)
    Presence,      // team, repo -> count u16 x (key, connections u8): every member with a role of its own in repo but the asker, and how many of its connections watch team now (0: offline); for who has a role of its own there
    Session_Relay, // team: activate the last introduction of this watching guest
    Ephemeral_Set,  // team, repo, revision, seconds u32, name
    Ephemeral_List, // team, repo, name (empty: all) -> u16 x (name, revision, author, expires ns)
    Ephemeral_Drop, // team, repo, name
    Session_Data,  // id zero, team, destination dh [32]u8, sealed datagram: no reply
}

EPHEMERAL_MAX :: 256 // per repository, held until expiry or server shutdown
EPHEMERAL_SECONDS_MAX :: 7*24*60*60

NOTE_MAX :: 1024 // bytes one member sends another through the server

// What a team holds on its server and may hold there, in bytes. A cache limit
// of zero means the server hosts no build cache.
Team_Usage :: struct #packed {
    repo_bytes,repo_limit,cache_bytes,cache_limit:i64le,
}

// What the last sweep of a team's stores did; at is zero when this run of the
// server swept none yet.
Sweep_Stats :: struct #packed {
    at:i64le,         // ns: when it began
    duration:i64le,   // ns
    live:i64le,       // bytes that stay, of the stores swept
    freed:i64le,      // bytes the disk got back
    stores:u32le,     // swept
    incomplete:u32le, // of those, where a ref reaches an object that is not whole: nothing was reclaimed
    compacted:u32le,  // packs whose live chunks were written again
    heads:u32le,      // of devices, ended
    outputs:u32le,    // of the cache, forgotten
    artifacts:u32le,  // records past their time
    reason:store.Sweep_Incomplete, // the first reason something was left that could have gone
}

// Why a server refuses a request: what its asker may act on.
Refusal :: enum u8 {
    None,
    Invalid,      // a body that does not parse or an argument out of its range
    Unauthorized, // the role of the device does not allow it
    Missing,      // no such team, repository, member, invite, token or lock
    Exists,
    Expired,
    Moved,        // a branch is not where its mover saw it
    Locked,       // another member holds the path
    Busy,         // the server is at a bound or its state kept changing: try again
    Full,         // the team's quota or the server's disk does not hold it
    Failed,       // the server could not read or write its state
    Diverged,     // a branch's new place does not come from where it is
    Stale,        // what the request stands on is behind what the server holds
    Gone,         // the content was removed from the repository for good
}

// Sessions: a repository's id, whose live sessions opened or ended. Session_Meet, to a host:
// repo, guest key, role u8, dh [32]u8, count u8 x (ip [16]u8, port u16). Presence: the key of a
// member whose first connection began to watch the team or whose last one ended, to the watchers
// that know it (Presence says who is online now). Session_Data: the sending
// session's public key and one end-to-end datagram.
Event_Kind :: enum u8 {None,Refs,Team,Note,Meet,Sessions,Session_Meet,Presence,Session_Data}

SESSION_CANDIDATES :: 6 // five advertised addresses and one observed UDP endpoint
SESSION_PACKET :: 1200
ECHO_TOKEN :: 16
ECHO_BYTES :: 5+ECHO_TOKEN // a datagram of the echo: its kind, then the token
ECHO_PROBE :: "KAI8P"      // what a machine sends the server's UDP port
ECHO_REPLY :: "KAI8E"      // and what the server answers to the address it came from

// Where one end of a live session may be reached: an IPv6 address, an IPv4 one as ::ffff:a.b.c.d,
// and a UDP port; port zero is none.
Session_Candidate :: struct #packed {ip:[16]u8,port:u16le}

SOURCES_MAX :: 4 // members one download is introduced to

// One chunk of a pack a Packed answer names: raw, at offset of the pack.
Packed_Chunk :: struct #packed {
    index:u16le, // of the addresses asked
    pack:u16le,  // of the packs of the answer
    offset,size:u32le,
}

// Meet for a cache uses CACHE and the toolchain hash in place of a revision.
Cache_Source :: struct #packed {key:Key,ip:Ip,port:u16le,lan:u8}

// A server keeps a store for each repository of a team and one for the team's
// cache: where a Missing, a Put or a Get names a repository, zero is the cache.
CACHE :: Repo_Id{}

// What the name of a server says carries a connection to it, and the name
// without that: tcp:// is TCP, eco:// is UDP and auto:// is UDP or else TCP.
// A name with none of them is TCP's, unless CARRIER_ENV says eco or auto.
server_carrier :: proc(text:string) -> (carrier:Carrier,rest:string) {
    for name,c in CARRIERS {
        if strings.has_prefix(text,name) && strings.has_prefix(text[len(name):],"://") {return c,text[len(name)+3:]}
    }
    said,_:=os.lookup_env(CARRIER_ENV,context.temp_allocator)
    for name,c in CARRIERS {
        if said==name {return c,text}
    }
    return .Tcp,text
}

@(private,rodata) CARRIERS:=[Carrier]string{.Tcp="tcp",.Eco="eco",.Auto="auto"}

// A server as a machine names it: host:port, then '#' and its key in hex,
// after what carries it if it says so (server_carrier), which address leaves
// out. ok false when the key is not there or not one.
server_parse :: proc(text:string) -> (address:string,key:Key,ok:bool) {
    _,text:=server_carrier(text)
    cut:=-1
    for c,i in transmute([]u8)text {
        if c=='#' {cut=i}
    }
    if cut<=0 || len(text)-cut-1!=2*size_of(Key) || strings.contains(text,"://") {return}
    for k in 0..<size_of(Key) {
        value:u8
        for c in transmute([]u8)text[cut+1+2*k:][:2] {
            switch c {
            case '0'..='9': value=value<<4|(c-'0')
            case 'a'..='f': value=value<<4|(c-'a'+10)
            case: return
            }
        }
        key[k]=value
    }
    return text[:cut],key,true
}

// The text server_parse reads, in allocator; "" when memory ran out.
server_text :: proc(address:string,key:Key,allocator:=context.temp_allocator) -> string {
    k:=key
    buffer:[64]u8
    out,e:=make([]u8,len(address)+1+64,allocator)
    if e!=nil {return ""}
    copy(out,address)
    out[len(address)]='#'
    copy(out[len(address)+1:],hex_text(k[:],buffer[:]))
    return string(out)
}

Conn :: struct {
    stream:^Udp_Stream,    // over UDP, which has none of the next three; nil over TCP
    socket:net.TCP_Socket,
    send:Cipher,
    receive:Cipher,
    send_lock:sync.Mutex,
    plain:[]u8, // the message being sent, as long as the longest so far (conn_room); under send_lock
    out:[]u8,   // its frame, NOISE_TAG+4 bytes longer; under send_lock
    allocator:runtime.Allocator, // of the connection and of what it sends from
    peer:Key,
    remote:net.Endpoint,
    send_deadline:time.Tick, // direct transfers with a shared time budget
    closed:bool,   // atomic: shut down, so a thread blocked on it wakes
}

DIAL_SECONDS :: 5    // a connect that takes longer is given up
SEND_SECONDS :: 30   // a send the other end takes nothing of for this long ends the connection
HANDSHAKE_SECONDS :: 10 // banners and handshake together, however an end spaces what it sends

SEND_MIN :: 4<<10 // bytes a connection sends from at first

// Makes the bytes a connection sends from hold a message of n: they grow with
// the longest message it sent, so a connection that says little keeps little.
// Under send_lock.
@(private)
conn_room :: proc(c:^Conn,n:int) -> bool {
    if n<=len(c.plain) {return true}
    size:=min(max(2*len(c.plain),n,SEND_MIN),FRAME_MAX)
    plain,pe:=make([]u8,size,c.allocator)
    out,oe:=make([]u8,size+NOISE_TAG+4,c.allocator)
    if pe!=nil || oe!=nil {
        delete(plain,c.allocator)
        delete(out,c.allocator)
        return false
    }
    delete(c.plain,c.allocator)
    delete(c.out,c.allocator)
    c.plain,c.out=plain,out
    return true
}

// Frees a connection and closes its socket, once no thread uses it.
conn_free :: proc(c:^Conn) {
    if c.stream!=nil {udp_leave(c)} else {net.close(c.socket)}
    conn_release(c)
}

// Frees a connection, leaving its socket to whoever gave it.
@(private)
conn_release :: proc(c:^Conn) {
    crypto.zero_explicit(&c.send,size_of(Cipher))
    crypto.zero_explicit(&c.receive,size_of(Cipher))
    delete(c.plain,c.allocator)
    delete(c.out,c.allocator)
    free(c,c.allocator)
}

// Shuts the connection down, so a thread reading or writing it wakes;
// conn_free closes it. It does not take send_lock: a send blocked on a full
// window holds it.
conn_close :: proc(c:^Conn) {
    if sync.atomic_exchange(&c.closed,true) {return}
    if c.stream!=nil {udp_shut(c)} else {net.shutdown(c.socket,.Both)}
}

// The buffers of a socket, set before it connects or listens: the window a
// connection offers is agreed as it opens, and a buffer grown afterwards is
// one the other end was never told of.
socket_size :: proc(socket:net.Any_Socket) {
    base.socket_option(socket,.Send_Buffer_Size,4<<20)
    base.socket_option(socket,.Receive_Buffer_Size,4<<20)
}

socket_tune :: proc(socket:net.TCP_Socket) {
    base.socket_option(socket,.TCP_Nodelay,1)
    base.socket_option(socket,.Keep_Alive,1)
    net.set_option(socket,.Send_Timeout,SEND_SECONDS*time.Second)
    when ODIN_OS==.Darwin {base.socket_option(socket,.No_SIGPIPE_From_EPIPE,1)}
}

// Connects to address (host:port, an IPv6 host in brackets) within
// DIAL_SECONDS, or within when it is not zero, sooner given up once cancel is
// set. A host of both families is reached over IPv4.
@(private)
socket_dial :: proc(address:string,cancel:^bool,within:time.Duration) -> (socket:net.TCP_Socket,ok:bool) {
    ep4,ep6,re:=net.resolve(address)
    if re!=nil {return}
    endpoint:=ep4.address!=nil?ep4:ep6
    if endpoint.address==nil {return}
    family:=net.family_from_endpoint(endpoint)
    any,ce:=net.create_socket(family,.TCP)
    if ce!=nil {return}
    socket=any.(net.TCP_Socket)
    socket_size(socket)
    // Bound before it connects, sharing its port: a meeting arranged on it binds the same (conn_meet).
    if !socket_share(socket) || net.bind(socket,{socket_any(family),0})!=nil || net.set_blocking(socket,false)!=nil ||
       !base.socket_connect(socket,endpoint) {
        net.close(socket)
        return {},false
    }
    started:=time.tick_now()
    for {
        ready,connected:=base.socket_connected(socket)
        if ready && connected {break}
        if ready || time.tick_since(started)>(within>0?within:DIAL_SECONDS*time.Second) || cancel!=nil && sync.atomic_load(cancel) {
            net.close(socket)
            return {},false
        }
        time.sleep(5*time.Millisecond)
    }
    if net.set_blocking(socket,true)!=nil {
        net.close(socket)
        return {},false
    }
    return socket,true
}

// Dials address (host:port) and runs the handshake as initiator: expect, when
// not zero, is the key the other end must prove. within, when not zero, is
// how long an end that does not answer is waited for, from the dial to the
// end of the handshake, in place of DIAL_SECONDS and HANDSHAKE_SECONDS.
// Over UDP expect is never zero, and a server says nothing to who names
// another key: Unreachable, where TCP tells Unauthorized.
conn_dial :: proc(address:string,identity:Identity,expect:Key,cancel:^bool=nil,within:time.Duration=0,carrier:=Carrier.Tcp) -> (c:^Conn,error:Error) {
    began:=time.tick_now()
    switch carrier {
    case .Tcp:
    case .Eco: return udp_dial(address,identity,expect,cancel,within)
    case .Auto:
        c,error=udp_dial(address,identity,expect,cancel,within>0?min(within/2,UDP_FIRST):UDP_FIRST)
        if error==.None || cancel!=nil && sync.atomic_load(cancel) {return}
    }
    within:=within>0?max(within-time.tick_since(began),time.Millisecond):0
    began=time.tick_now()
    socket,dialed:=socket_dial(address,cancel,within)
    if !dialed {return nil,.Unreachable}
    remote,_:=net.peer_endpoint(socket)
    left:=within>0?max(within-time.tick_since(began),time.Millisecond):0
    c,error=conn_open(socket,remote,identity,expect,true,within=left,cancel=cancel)
    if error!=.None {net.close(socket)}
    return
}

// Runs the handshake as responder on an accepted socket, which stays its
// caller's when it fails.
conn_accept :: proc(socket:net.TCP_Socket,remote:net.Endpoint,identity:Identity) -> (c:^Conn,error:Error) {
    return conn_open(socket,remote,identity,{},false)
}

// One more connection to where c goes, for the same device: another stream of
// its link over UDP, which takes no handshake, else another dial (conn_dial).
conn_again :: proc(c:^Conn,address:string,identity:Identity,cancel:^bool=nil,within:time.Duration=0) -> (again:^Conn,error:Error) {
    if c.stream==nil {return conn_dial(address,identity,c.peer,cancel,within)}
    u:=c.stream.u
    sync.mutex_lock(&u.lock)
    defer sync.mutex_unlock(&u.lock)
    return udp_open(u)
}

MEET_SECONDS :: 3 // two machines that do not connect within this long do not meet
@(private) MEET_ATTEMPT :: 400*time.Millisecond

// Connects to a machine that connects to this one at the same time, of
// either family (remote ::ffff:a.b.c.d is met over IPv4): each
// binds the port its connection to the server leaves from (conn_port), which
// the server told the other, and dials the other's, so neither listens and
// a firewall or a NAT that keeps a port's number sees only a connection its
// own machine began, from a port it already maps (a TCP simultaneous open).
// An attempt that is refused, as when it arrives before the other end began,
// is made again until MEET_SECONDS pass. initiator: which end begins the
// handshake, as both agreed; expect: the key the other end must prove.
// Unreachable when they do not meet, Unauthorized when what answers proves
// another key.
conn_meet :: proc(port:int,remote:net.Endpoint,identity:Identity,expect:Key,initiator:bool,cancel:^bool=nil,within:=MEET_SECONDS*time.Second) -> (c:^Conn,error:Error) {
    remote:=endpoint_plain(remote)
    started:=time.tick_now()
    for {
        socket,met:=socket_meet(port,remote,started,cancel,within)
        if !met {return nil,.Unreachable}
        left:=within-time.tick_since(started)
        if left<=0 {net.close(socket);return nil,.Unreachable}
        if c,error=conn_open(socket,remote,identity,expect,initiator,within=left,cancel=cancel);error==.None {return}
        net.close(socket)
        // The other end may have given this attempt up as it connected: only the handshake says both hold one connection.
        if error!=.Unreachable {return}
    }
}

// Every interface of a family, to bind.
@(private)
socket_any :: proc(family:net.Address_Family) -> net.Address {
    return family==.IP6?net.IP6_Any:net.IP4_Any
}

@(private)
socket_meet :: proc(port:int,remote:net.Endpoint,started:time.Tick,cancel:^bool,within:time.Duration) -> (socket:net.TCP_Socket,ok:bool) {
    family:=net.family_from_endpoint(remote)
    for time.tick_since(started)<within && !(cancel!=nil && sync.atomic_load(cancel)) {
        any,ce:=net.create_socket(family,.TCP)
        if ce!=nil {return}
        socket=any.(net.TCP_Socket)
        // Closed with a reset, it leaves no wait behind on its four addresses: the next meeting of the same two ports goes at once.
        net.set_option(socket,.Linger,time.Duration(0))
        socket_size(socket)
        fast:=false
        if socket_share(socket) && net.bind(socket,{socket_any(family),port})==nil && net.set_blocking(socket,false)==nil &&
           base.socket_connect(socket,remote) {
            tried:=time.tick_now()
            for time.tick_since(tried)<MEET_ATTEMPT && time.tick_since(started)<within {
                ready,connected:=base.socket_connected(socket)
                if ready && connected && net.set_blocking(socket,true)==nil {return socket,true}
                if ready {
                    fast=time.tick_since(tried)<5*time.Millisecond
                    break
                }
                time.sleep(2*time.Millisecond)
            }
        }
        net.close(socket)
        if time.tick_since(started)>=within {break}
        // Jitter the retry delay so two peers never phase-lock on instant RSTs
        // (loopback or LAN), while keeping slow WAN/NAT drops spaced out.
        jitter:[1]u8
        crypto.rand_bytes(jitter[:])
        if fast {
            time.sleep(time.Duration(200+int(jitter[0])*8)*time.Microsecond)
        } else {
            time.sleep(time.Duration(10+int(jitter[0])%20)*time.Millisecond)
        }
    }
    return {},false
}

// The port of this machine that c leaves from: what a meeting arranged on c
// binds. A meeting is TCP's: over UDP it binds the TCP port of the same number.
conn_port :: proc(c:^Conn) -> int {
    if c.stream!=nil {return udp_port(c)}
    bound,_:=net.bound_endpoint(c.socket)
    return bound.port
}

// The address this machine reaches the other end of c from; zero when it has none.
conn_local :: proc(c:^Conn) -> Ip {
    if c.stream!=nil {return udp_local(c)}
    bound,_:=net.bound_endpoint(c.socket)
    return ip_of(endpoint_plain(bound).address)
}

// Runs the handshake on a connected socket, which stays its caller's when it
// fails. expect, when not zero, is the key the other end must prove. The
// handshake's keys live on this stack and are zeroed before it returns.
// Version when the other end's first bytes are not this wire's banner.
// Banners and handshake have HANDSHAKE_SECONDS together, or within when it
// is not zero. banner: what this end says its wire is, another only where a
// test stands for another wire.
@(private)
conn_open :: proc(
    socket:net.TCP_Socket,remote:net.Endpoint,identity:Identity,expect:Key,initiator:bool,
    banner:=WIRE_BANNER,within:time.Duration=0,cancel:^bool=nil,
) -> (c:^Conn,error:Error) {
    socket_tune(socket)
    me:runtime.Allocator_Error
    if c,me=new(Conn);me!=nil {return nil,.Out_Of_Memory}
    c.socket,c.remote,c.allocator=socket,endpoint_plain(remote),context.allocator
    ends:=time.tick_add(time.tick_now(),within>0?within:HANDSHAKE_SECONDS*time.Second)
    // What is left of the handshake's time is how long its next bytes are waited for.
    receive :: proc(socket:net.TCP_Socket,bytes:[]u8,ends:time.Tick,cancel:^bool) -> bool {
        for at:=0;at<len(bytes); {
            left:=time.tick_diff(time.tick_now(),ends)
            if cancel!=nil {
                if sync.atomic_load(cancel) {return false}
                left=min(left,100*time.Millisecond)
            }
            if left<time.Millisecond || net.set_option(socket,.Receive_Timeout,left)!=nil {return false}
            n,e:=net.recv_tcp(socket,bytes[at:])
            if e==net.TCP_Recv_Error.Timeout || e==net.TCP_Recv_Error.Would_Block {continue}
            if e!=nil || n<=0 {return false}
            at+=n
        }
        return true
    }
    hs:Handshake
    handshake_init(&hs,initiator,identity)
    defer handshake_destroy(&hs)
    m1:[NOISE_MSG1]u8
    m2:[NOISE_MSG2]u8
    m3:[NOISE_MSG3]u8
    // carried: every message so far went and came; a handshake that stops for the line, not for a key, is Unreachable.
    // The initiator sends its first message behind its banner, in one send,
    // so an end of another wire answers, or ends, at once; what that end
    // said first is read even when it took none of it, so it is told apart
    // from a line that carries nothing.
    ok:=false
    first:[len(WIRE_BANNER)+NOISE_MSG1]u8
    n:=copy(first[:],banner)
    wrote:=true
    if initiator {
        wrote=handshake_write_1(&hs,first[n:])
        n=len(first)
    }
    carried:=wrote && raw_send(socket,first[:n])
    theirs:[len(WIRE_BANNER)]u8
    said:=receive(socket,theirs[:],ends,cancel)
    if said && string(theirs[:])!=banner {
        // What an initiator sent behind its banner is taken first: a socket
        // closed over bytes it never read may cut what the other end has yet
        // to read, this end's banner.
        if !initiator {receive(socket,m1[:],ends,cancel)}
        conn_release(c)
        return nil,.Version
    }
    carried&&=said
    if initiator {
        carried&&=receive(socket,m2[:],ends,cancel)
        ok=carried && handshake_read_2(&hs,m2[:],m3[:],expect)
        if ok {
            carried=raw_send(socket,m3[:])
            ok=carried
        }
    } else {
        carried&&=receive(socket,m1[:],ends,cancel)
        ok=carried && handshake_read_1(&hs,m1[:],m2[:])
        if ok {
            carried=raw_send(socket,m2[:]) && receive(socket,m3[:],ends,cancel)
            ok=carried && handshake_read_3(&hs,m3[:]) && (expect=={} || hs.peer==expect)
        }
    }
    split:bool
    if ok {c.send,c.receive,split=handshake_split(&hs)}
    if !split {
        conn_release(c)
        return nil,carried?.Unauthorized:.Unreachable
    }
    c.peer=hs.peer
    net.set_option(socket,.Receive_Timeout,time.Duration(0))
    return c,.None
}

// Sends one message: kind and body, sealed as one frame.
conn_send :: proc(c:^Conn,kind:Msg,body:..[]u8) -> bool {
    sync.mutex_lock(&c.send_lock)
    defer sync.mutex_unlock(&c.send_lock)
    n:=1
    for b in body {n+=len(b)}
    if sync.atomic_load(&c.closed) || n>FRAME_MAX {return false}
    if c.stream!=nil {
        head:=[5]u8{u8(n),u8(n>>8),u8(n>>16),u8(n>>24),u8(kind)}
        if !udp_put(c,c.send_deadline,head[:]) {return false}
        for b in body {udp_put(c,c.send_deadline,b) or_return}
        return true
    }
    if !conn_room(c,n) {return false}
    c.plain[0]=u8(kind)
    at:=1
    for b in body {
        copy(c.plain[at:],b)
        at+=len(b)
    }
    length:=u32(n+NOISE_TAG)
    for k in 0..<4 {c.out[k]=u8(length>>(8*uint(k)))}
    if !cipher_seal(&c.send,c.plain[:n],c.out[4:][:n+NOISE_TAG]) {return false}
    return raw_send(c.socket,c.out[:4+n+NOISE_TAG],c.send_deadline)
}

// Sends one message that is worth nothing late, as the place of something
// that moves: over UDP it goes in a datagram, which waits for no message
// before it nor for a stream that carries much, and may be lost, come after a
// later one or find its reader with UDP_DATAGRAMS newer ones. The other end
// receives it as any other. One longer than DATAGRAM_MAX, and all over TCP, go
// as conn_send sends them. False once the connection ended.
conn_send_datagram :: proc(c:^Conn,kind:Msg,body:..[]u8) -> bool {
    n:=0
    for b in body {n+=len(b)}
    if c.stream==nil || n>DATAGRAM_MAX {return conn_send(c,kind,..body)}
    return udp_send_datagram(c,kind,..body)
}

DATAGRAM_MAX :: eco.MESSAGE_BYTES-5 // bytes of the body of a message that goes in a datagram

// Receives one message into buffer (FRAME_MAX+NOISE_TAG bytes): its kind and
// body. On a socket with a receive timeout (conn_patience) the wait ends, with
// ok false, once stop is set or wait passed with no message begun; a message
// that began has SEND_SECONDS to come whole.
conn_receive :: proc(
    c:^Conn,buffer:[]u8,stop:^bool=nil,wait:time.Duration=0,deadline:=time.Tick{},
) -> (kind:Msg,body:[]u8,ok:bool) {
    head:[4]u8
    begun:time.Tick
    defer if !ok && begun!={} {conn_close(c)}
    plain:[]u8
    #partial switch raw_receive(c,head[:],&begun,stop,wait,deadline) {
    case .Datagram: plain=udp_datagram(c,buffer)
    case .Some:
        length:=int(u32(head[0])|u32(head[1])<<8|u32(head[2])<<16|u32(head[3])<<24)
        tag:=c.stream==nil?NOISE_TAG:0
        if length<1+tag || length>FRAME_MAX+tag || length>len(buffer) {return}
        sealed:=buffer[:length]
        if raw_receive(c,sealed,&begun,stop,wait,deadline)!=.Some {return}
        plain=buffer[:length-tag]
        if tag>0 && !cipher_open(&c.receive,sealed,plain) {return}
    case: return
    }
    if len(plain)==0 || plain[0]==0 || plain[0]>u8(max(Msg)) && plain[0]<MSG_EXTENSION {return}
    return Msg(plain[0]),plain[1:],true
}

// Makes a receive of c return every slice, so conn_receive sees its stop and
// its wait: what a server gives every connection and a client one it waits on.
conn_patience :: proc(c:^Conn,slice:time.Duration) {
    if c.stream!=nil {
        c.stream.patience=slice // its reader's own
        return
    }
    net.set_option(c.socket,.Receive_Timeout,slice)
}

raw_send :: proc(socket:net.TCP_Socket,bytes:[]u8,deadline:=time.Tick{}) -> bool {
    at:=0
    for at<len(bytes) {
        if deadline!={} {
            left:=time.tick_diff(time.tick_now(),deadline)
            if left<time.Millisecond || net.set_option(socket,.Send_Timeout,left)!=nil {return false}
        }
        n,e:=net.send_tcp(socket,bytes[at:])
        if e!=nil || n<=0 {return false}
        at+=n
    }
    return true
}

// What a read of a connection brought.
@(private)
Took :: enum u8 {
    Some,
    Datagram, // no byte: a datagram waits (udp_datagram)
    Later,    // nothing within its patience
    End,
}

@(private)
raw_take :: proc(c:^Conn,bytes:[]u8,begins:bool) -> (n:int,took:Took) {
    if c.stream!=nil {return udp_take(c,bytes,begins)}
    e:net.TCP_Recv_Error
    n,e=net.recv_tcp(c.socket,bytes)
    if e==.Timeout || e==.Would_Block {return 0,.Later}
    if e!=nil || n<=0 {return 0,.End}
    return n,.Some
}

// Fills bytes: Some, or why it did not.
@(private)
raw_receive :: proc(
    c:^Conn,bytes:[]u8,begun:^time.Tick,stop:^bool,wait:time.Duration,
    deadline:=time.Tick{},
) -> Took {
    at:=0
    started:=time.tick_now()
    for at<len(bytes) {
        if deadline!={} && time.tick_since(deadline)>=0 {return .Later}
        n,took:=raw_take(c,bytes[at:],begun^=={})
        switch took {
        case .Datagram: return took
        case .Later:
            if stop!=nil && sync.atomic_load(stop) {return took}
            if begun^!={} {
                if time.tick_since(begun^)>SEND_SECONDS*time.Second {return took}
            } else if wait>0 ? time.tick_since(started)>wait : stop==nil {return took}
            continue
        case .End:
            // EOF is terminal even when it coincides with the watch poll deadline.
            conn_close(c)
            return took
        case .Some:
        }
        // Even a single byte of the length starts a frame. A watch's short
        // polling interval applies only while no frame has begun.
        if begun^=={} {begun^=time.tick_now()}
        else if time.tick_since(begun^)>SEND_SECONDS*time.Second {return .Later}
        at+=n
    }
    return .Some
}
