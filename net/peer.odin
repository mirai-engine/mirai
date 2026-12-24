package mirai_net

import "core:crypto"
import "core:encoding/endian"
import "core:mem"
import "mirai:std/base"
import "mirai:std/blake3"
import "mirai:std/jobs"
import "mirai:std/serial"
import "mirai:transport"

// Connections. A host is one endpoint of mirai:transport, which has the handshake, the ciphers, the
// congestion control, the streams and the messages. What this file adds is who may connect and the
// payloads of the endpoint's Extension, which hold what a game writes again instead of sending again:
//
//   the clock of the server, or the inputs of the client (clock.odin)
//   the unreliable events of the library (event.odin)
//   objects: creations, updates and destructions (back.odin)
//
// A payload is one part of one datagram, and what became of that datagram tells whoever put something in
// it, which goes in a later payload in its newest state when it was lost. The payloads of a tick are
// written before the endpoint sends, those of many connections at once on the workers of Host_Desc.jobs,
// and leave at the pace of the connection. The next ones are written once those left, so a slow path gets
// fewer and newer states and never a queue of old ones.
//
// The claim of a connection starts with the version, the protocol and the secret of the invitation, so a
// client learns at once why a server refuses it; what follows is for the server's authorize, which is
// asked once the client proved its key. A server knows a connection from then on, and starts its payloads
// with what the client has to know, the accept, until one arrives. With the first the client knows the
// connection, and reads nothing before it.

MAX_CONNECTIONS :: 1024
CLAIM_BYTES :: transport.CLAIM_BYTES-CLAIM_HEADER // the most a claim takes
@(private) CLAIM_HEADER :: 4+8+8 // version, protocol, secret of the invitation
@(private) PAYLOAD_BYTES :: transport.EXTENSION_BYTES
@(private) PAYLOADS :: 128          // of one tick, at most: with what the transport has in flight, below SENT_WINDOW
@(private) SENT_WINDOW :: transport.SENT_WINDOW
@(private) SECTION_RESERVE :: 4     // bits kept free for the terminators of the sections still to come
LAYOUT_VERSION :: 17                // of the claim and the payloads: raised when they change

// What a server's authorize says of the identity of a connection that proved it holds its key.
// Pending: the connection reaches the game, which serves it only what lets the two catch up
// (host_authorize asks again); Refuse ends it with Unauthorized, or with Revoked once admitted.
Verdict :: enum u8 {Refuse,Pending,Accept}
Peer_Class :: enum u8 {Anonymous,Member,Node,Grant}
Authorization :: struct {verdict:Verdict,class:Peer_Class}
// Decides who a server with an identity admits: peer is the client's key and claim what it presented
// with it. check runs on the network half (the worker thread when one runs), once when the connection
// is made and on host_authorize; it reads only what it is given and what that thread may read.
Authorize :: struct {
    data:rawptr,
    check:proc(data:rawptr,peer:transport.Key,claim:[]u8) -> Authorization,
}

Connection_Stats :: struct {
    using path:transport.Connection_Stats,
    loss:f32,                    // share of the datagrams sent that were lost, smoothed
    messages_sent,messages_received,messages_dropped:u64,
    objects_in_scope:u32,
    object_bytes_sent,object_bytes_received:u64,
    objects_sent,objects_received:u64,
    inputs_received,inputs_missed:u64,
    inputs_early:u64,            // server: further ahead of its tick than the history, dropped
    budget_starved:u64,          // updates that left objects waiting for lack of budget
    queue_free:[USER_CHANNELS]u32, // bytes free in the queue of each reliable game channel; a message takes 4 more than its data
}

// Connecting: a client whose server has not accepted it yet.
@(private) Peer_State :: enum u8 {Free,Connecting,Connected}
@(private) Record_Kind :: enum u8 {Bundle,Create,Update,Destroy,Input}
@(private) Record :: struct {kind:Record_Kind,flags:u8,aux:u16,object:u32,mask:u64}
@(private) Sent :: struct {first:u32,count:u16,done:bool} // the records of a payload; done: its fate is known
@(private) Payload :: struct {size:int,bytes:[PAYLOAD_BYTES]u8}

@(private)
Peer :: struct {
    state:Peer_State,
    index,generation:u32,
    link:transport.Connection,
    open:bool,       // the transport's connection is made, and its streams are open
    accepted:bool,   // server: the client has the accept
    key:transport.Key, // of the other end
    identified:bool, // a server that authorize admitted it to, or a client of a server's identity
    claim:[CLAIM_BYTES]u8,
    claim_size:int,
    authorization:Authorization,
    started,written:f64, // when it began, and its last payload
    tick_due,clock_due:bool, // a payload has to go: with objects, or only with the clock
    readable:bool,   // its streams may hold something to read
    staged:[]Payload, // written: those from staged_next on have not left
    staged_count,staged_next:int,
    // Payloads are numbered as they are written, and get the number of a datagram when they leave.
    numbers:[SENT_WINDOW]u16,
    sent:[SENT_WINDOW]Sent,
    send_seq,sent_tail:u16,
    records:[]Record,
    record_head,record_tail:u32,
    channels:[MAX_CHANNELS]Channel,
    stats:Connection_Stats,
    repl:Peer_Repl,
}

@(private)
peer_allocate :: proc(h:^Host,p:^Peer) {
    p.index=u32(mem.ptr_sub(p,&h.back.peers[0]))
    p.records=host_make(h,Record,h.desc.replication.records)
    p.staged=host_make(h,Payload,h.desc.protocol==nil?1:clamp(h.desc.replication.budget_bytes/(PAYLOAD_BYTES*3/4)+4,1,PAYLOADS))
    for desc,i in h.channels {
        if i<h.channel_count || (i>=USER_CHANNELS && h.desc.protocol!=nil) {channel_allocate(h,&p.channels[i],desc,i)}
    }
    if h.desc.protocol!=nil {repl_peer_allocate(h,p)}
}
@(private)
peer_release :: proc(h:^Host,p:^Peer) {
    delete(p.records,h.allocator)
    delete(p.staged,h.allocator)
    for &c in p.channels {channel_release(h,&c)}
    repl_peer_release(h,p)
}
@(private)
peer_handle :: #force_inline proc(h:^Host,p:^Peer) -> Connection {return Connection(base.handle_make(p.index,p.generation))}
@(private)
peer_from :: proc(h:^Host,connection:Connection) -> ^Peer {
    index:=int(base.handle_index(base.Handle(connection)))
    if connection==0 || index>=len(h.back.peers) {return nil}
    p:=&h.back.peers[index]
    return p.state==.Connected && p.generation==base.handle_generation(base.Handle(connection))?p:nil
}
@(private)
peer_linked :: proc(b:^Back,link:transport.Connection) -> ^Peer {
    slot:=b.slots[u32(link)]
    if slot==0 {return nil}
    p:=&b.peers[slot-1]
    return p.link==link?p:nil
}

@(private)
peer_begin :: proc(h:^Host,p:^Peer,link:transport.Connection,state:Peer_State) {
    p.link,p.state=link,state
    h.back.slots[u32(link)]=p.index+1
    p.open,p.accepted,p.key,p.identified,p.claim_size,p.authorization=false,false,{},false,0,{verdict=.Accept}
    p.started,p.written=h.back.now,h.back.now
    p.tick_due,p.clock_due,p.readable=false,false,false
    p.staged_count,p.staged_next,p.send_seq,p.sent_tail,p.record_head,p.record_tail=0,0,0,0,0,0
    p.stats={}
    for &c in p.channels {
        if c.active {channel_reset(&c)}
    }
    repl_peer_connected(h,p)
}

// Both ends open one stream per reliable channel, in the order of the channels: the numbers they get say
// whose they are.
@(private)
peer_open :: proc(h:^Host,p:^Peer) {
    if p.open {return}
    p.open=true
    ordinal:=u32(0)
    for &c in p.channels {
        if !c.active || c.kind!=.Reliable {continue}
        error:transport.Error
        c.send,error=transport.stream_open(&h.back.endpoint,p.link)
        if error!=nil {peer_drop(h,p,.Denied_Protocol);return}
        c.receive={p.link,ordinal<<1|(h.desc.mode==.Client?1:0)}
        ordinal+=1
    }
}

@(private)
claim_write :: proc(h:^Host,out:^[transport.CLAIM_BYTES]u8,claim:[]u8) -> []u8 {
    endian.unchecked_put_u32le(out[0:],h.desc.version)
    endian.unchecked_put_u64le(out[4:],h.protocol_hash)
    endian.unchecked_put_u64le(out[12:],h.desc.invite.secret)
    return out[:CLAIM_HEADER+copy(out[CLAIM_HEADER:],claim)]
}

// The transport asks whether who has this key and claim may connect, more than once for each.
@(private)
claim_check :: proc(data:rawptr,peer:transport.Key,claim:[]u8) -> (allowed:bool,code:u32) {
    h:=(^Host)(data)
    // No claim: a coordinator has somebody to introduce, who brings its own.
    if len(claim)==0 {return true,0}
    refused:=claim_refused(h,claim)
    if refused!=.None {h.back.stats.handshakes_refused+=1}
    return refused==.None,u32(refused)
}
@(private)
claim_refused :: proc(h:^Host,claim:[]u8) -> Disconnect_Reason {
    claim:=claim
    if len(claim)<CLAIM_HEADER || endian.unchecked_get_u32le(claim[0:])!=h.desc.version {return .Denied_Version}
    secret:[8]u8
    endian.unchecked_put_u64le(secret[:],h.desc.invite.secret)
    if crypto.compare_constant_time(secret[:],claim[12:CLAIM_HEADER])!=1 {return .Unauthorized}
    filter:=h.desc.join_filter
    if filter.check!=nil && !filter.check(filter.data,h.desc.authorize.check!=nil) {return .Unauthorized}
    if endian.unchecked_get_u64le(claim[4:])!=h.protocol_hash {return .Denied_Protocol}
    return .None
}

// The key of a server without an identity or an invitation: everybody who has its protocol knows it, so
// it proves nothing, as nothing else could to who has only its address.
@(private)
open_pair :: proc(protocol:string) -> transport.Key_Pair {
    return transport.key_pair_from(blake3.hash(transmute([]u8)protocol))
}

// What both ends must agree on besides the version: the application, the layout of the payloads, the
// channels and the replication protocol.
@(private)
host_protocol_hash :: proc(h:^Host) -> u64 {
    hash:=base.hash_combine(h.desc.protocol!=nil?h.desc.protocol.hash:0,LAYOUT_VERSION<<32|u64(h.desc.protocol_id))
    for c in h.channels[:USER_CHANNELS] {
        hash=base.hash_combine(base.hash_combine(hash,u64(c.kind)<<32|u64(c.max_message_bytes)),u64(c.kind==.Reliable?c.queue_bytes:0))
    }
    return hash
}

@(private)
peer_connect :: proc(h:^Host,request:^Connect_Request) {
    b:=&h.back
    p:=&b.peers[0]
    peer_drop(h,p,.Closed)
    coordinator_service(h)
    claim:[transport.CLAIM_BYTES]u8
    defer crypto.zero_explicit(&claim,size_of(claim))
    peer:=request.identity?request.peer:h.desc.invite.secret!=0?h.desc.invite.public:b.open.public
    link,error:=transport.endpoint_connect(&b.endpoint,{
        peer=peer,claim=claim_write(h,&claim,request.claim[:request.claim_size]),
        addresses=request.addresses[:request.count],coordinator=b.coordinator.link,
    })
    if error!=nil {
        command_push(h,{kind=.Disconnected,connection=peer_handle(h,p),reason=.Connect_Timeout})
        return
    }
    peer_begin(h,p,link,.Connecting)
    p.key,p.identified=peer,request.identity
}

// The connection is made: the game hears of it.
@(private)
peer_established :: proc(h:^Host,p:^Peer,history:int) {
    p.state=.Connected
    data:=p.identified?p.key[:]:nil
    if h.desc.mode==.Server && h.desc.connected_claim {data=p.claim[:p.claim_size]}
    command_push(h,{kind=.Connected,connection=peer_handle(h,p),tick=u32(history),authorization=p.authorization},data)
}

// Server: a client proved that it holds its key. authorize decides whether it reaches the game, and
// another connection of its key gives way to it.
@(private)
peer_admit :: proc(h:^Host,event:transport.Event) {
    b:=&h.back
    identified:=h.desc.authorize.check!=nil
    authorization:=Authorization{verdict=.Accept}
    refused:=Disconnect_Reason.None
    if len(event.data)<CLAIM_HEADER {
        refused=.Denied_Version
    } else if identified {
        authorization=authorize_check(h,event.peer,event.data[CLAIM_HEADER:])
        if authorization.verdict==.Refuse {refused=.Unauthorized}
    }
    if refused==.None {
        free:^Peer
        for &p in b.peers {
            if p.state==.Connected && p.key==event.peer {peer_drop(h,&p,.Replaced)}
            if p.state==.Free && free==nil {free=&p}
        }
        if free!=nil {
            peer_begin(h,free,event.connection,.Connecting)
            free.key,free.identified,free.authorization=event.peer,identified,authorization
            free.claim_size=copy(free.claim[:],event.data[CLAIM_HEADER:])
            peer_established(h,free,h.history)
            peer_open(h,free)
            return
        }
        refused=.Denied_Full
    }
    b.stats.handshakes_refused+=1
    link_abort(h,event.connection,refused)
}
// Server: authorize again about an identity connection (host_authorize).
@(private)
peer_reauthorize :: proc(h:^Host,p:^Peer) {
    was:=p.authorization
    now:=authorize_check(h,p.key,p.claim[:p.claim_size])
    if now.verdict==.Refuse {
        peer_drop(h,p,.Revoked)
        return
    }
    p.authorization=now
    if now!=was {command_push(h,{kind=.Authorized,connection=peer_handle(h,p),authorization=now})}
}
// What authorize says of the key and claim of a connection: Refuse for what is not a verdict.
@(private)
authorize_check :: proc(h:^Host,key:transport.Key,claim:[]u8) -> Authorization {
    a:=h.desc.authorize
    result:=a.check(a.data,key,claim)
    if result.verdict>max(Verdict) || result.class>max(Peer_Class) {return {}}
    return result
}

// Frees the slot, reports the end of the connection or of the attempt, and tells the other end why.
@(private)
peer_drop :: proc(h:^Host,p:^Peer,reason:Disconnect_Reason) {
    if p.state==.Free {return}
    if p.state==.Connected {repl_peer_disconnected(h,p)}
    command_push(h,{kind=.Disconnected,connection=peer_handle(h,p),reason=reason})
    h.back.slots[u32(p.link)]=0
    link_abort(h,p.link,reason)
    p.state=.Free
    p.generation+=1
    crypto.zero_explicit(&p.claim,size_of(p.claim))
}
@(private)
link_abort :: proc(h:^Host,link:transport.Connection,reason:Disconnect_Reason) {
    b:=&h.back
    if b.reading {
        b.aborts[b.abort_count]={link,reason}
        b.abort_count+=1
        return
    }
    transport.endpoint_abort(&b.endpoint,link,u32(reason))
}

@(private)
reason_from :: proc(event:transport.Event) -> Disconnect_Reason {
    named:=event.code>u32(Disconnect_Reason.None) && event.code<=u32(max(Disconnect_Reason))
    #partial switch event.reason {
    case .Unauthorized:                 return named?Disconnect_Reason(event.code):.Unauthorized
    case .Aborted:                      return named?Disconnect_Reason(event.code):.Closed
    case .Protocol:                     return .Denied_Version
    case .Full:                         return .Denied_Full
    case .Connect_Timeout,.Absent,.No_Path: return .Connect_Timeout
    case .Timeout,.Forgotten:           return .Timeout
    case .Protocol_Error:               return .Protocol_Error
    }
    return .Closed
}

// What the endpoint reported and what its streams brought, between two batches of datagrams or after
// them (last). It names a stream once in an update, so those it named are read again after each batch.
@(private)
events_take :: proc(h:^Host,last:=false) {
    b:=&h.back
    b.batch=0
    for a in b.aborts[:b.abort_count] {transport.endpoint_abort(&b.endpoint,a.link,u32(a.reason))}
    b.abort_count=0
    for b.events_taken<len(b.endpoint.events) {
        event:=b.endpoint.events[b.events_taken]
        b.events_taken+=1
        if event.connection==b.coordinator.link {
            coordinator_event(h,event)
            continue
        }
        p:=peer_linked(b,event.connection)
        switch event.kind {
        case .Connected:
            if h.desc.mode==.Server {peer_admit(h,event)} else if p!=nil {peer_open(h,p)}
        case .Disconnected:
            if p==nil {link_abort(h,event.connection,.Closed);continue}
            if p.readable && p.state==.Connected {peer_read(h,p)}
            peer_drop(h,p,reason_from(event))
        case .Opened,.Stream:
            if p!=nil {p.readable=true}
        case .Reset:
            if p!=nil {peer_drop(h,p,.Protocol_Error)}
        case .Message:
            if p==nil || p.state!=.Connected {continue}
            index:=int(event.channel)
            c:=&p.channels[index<USER_CHANNELS?index:0]
            if index>=h.channel_count || c.kind==.Reliable || len(event.data)>c.max_message {
                peer_drop(h,p,.Protocol_Error)
                continue
            }
            p.stats.messages_received+=1
            command_push(h,{kind=.Message,connection=peer_handle(h,p),channel=u8(index)},event.data)
        }
    }
    streams_read(h,last)
}

@(private)
record_push :: proc(p:^Peer,record:Record) -> bool {
    if p.record_tail-p.record_head>=u32(len(p.records)) {return false}
    p.records[p.record_tail%u32(len(p.records))]=record
    p.record_tail+=1
    return true
}

// ---------------------------------------------------------------- the extension of the endpoint

@(private)
extension_write :: proc(data:rawptr,link:transport.Connection,number:u64,out:[]u8) -> int {
    p:=peer_linked(&(^Host)(data).back,link)
    if p==nil || p.staged_next==p.staged_count {return 0}
    payload:=&p.staged[p.staged_next]
    if payload.size>len(out) {return -1}
    p.numbers[number%SENT_WINDOW]=p.send_seq-u16(p.staged_count-p.staged_next)
    p.staged_next+=1
    return copy(out,payload.bytes[:payload.size])
}

// The fate of a payload is known. The records stay until the oldest payload that has some is settled.
@(private)
extension_resolved :: proc(data:rawptr,link:transport.Connection,number:u64,received:bool) {
    h:=(^Host)(data)
    p:=peer_linked(&h.back,link)
    if p==nil {return}
    h.back.reading=true
    defer h.back.reading=false
    p.accepted||=received

    seq:=p.numbers[number%SENT_WINDOW]
    sent:=&p.sent[seq%SENT_WINDOW]
    for i in sent.first..<sent.first+u32(sent.count) {
        repl_resolve(h,p,p.records[i%u32(len(p.records))],seq,received)
    }
    sent.done=true
    for p.sent_tail!=p.send_seq && p.sent[p.sent_tail%SENT_WINDOW].done {p.sent_tail+=1}
    p.record_head=p.sent_tail==p.send_seq?p.record_tail:p.sent[p.sent_tail%SENT_WINDOW].first
}

@(private)
extension_read :: proc(data:rawptr,link:transport.Connection,number:u64,bytes:[]u8) -> bool {
    h:=(^Host)(data)
    p:=peer_linked(&h.back,link)
    if p==nil {return true}
    h.back.reading=true
    defer h.back.reading=false
    // The first payload may come before the event of the connection was taken.
    peer_open(h,p)
    r:serial.Bit_Reader
    serial.bit_reader_init(&r,bytes)
    if !payload_read(h,p,&r) && p.state!=.Free {
        h.back.invalid+=1
        return false
    }
    return true
}

// False when the payload cannot be parsed, or the connection ended.
@(private)
payload_read :: proc(h:^Host,p:^Peer,r:^serial.Bit_Reader) -> bool {
    accept_read(h,p,r) or_return
    time_read(h,p,r) or_return
    if h.desc.protocol!=nil {
        // What the objects and events of this payload build on was sent before them.
        channel_read(h,p,CHANNEL_SYSTEM)
        if h.desc.mode==.Client {channel_read(h,p,CHANNEL_CREATES)}
        if p.state!=.Connected {return false}
        events_read(h,p,r) or_return
        objects_read(h,p,r) or_return
    }
    return !r.error && p.state==.Connected
}

// The start of a payload of a server: whether it accepts the client, with the objects it may have and
// its ticks of history.
@(private)
accept_write :: proc(h:^Host,p:^Peer,w:^serial.Bit_Writer) {
    if h.desc.mode==.Client {return}
    serial.bit_write_bool(w,!p.accepted)
    if p.accepted {return}
    serial.bit_write(w,u64(h.desc.replication.max_objects),32)
    serial.bit_write(w,u64(h.history),16)
}
@(private)
accept_read :: proc(h:^Host,p:^Peer,r:^serial.Bit_Reader) -> bool {
    if h.desc.mode==.Server {return true}
    if !serial.bit_read_bool(r) {return p.state==.Connected}
    objects:=int(serial.bit_read(r,32))
    history:=int(serial.bit_read(r,16))
    if r.error {return false}
    if p.state==.Connected {return true}
    // The history of the server is the client's: at most what this end would keep itself.
    if objects>h.desc.replication.max_objects || history==0 || history>history_ticks(HISTORY_MAX_SECONDS,h.desc.tick_rate) {
        peer_drop(h,p,.Capacity)
        return false
    }
    peer_established(h,p,history)
    p.readable=true
    return true
}

// ---------------------------------------------------------------- what goes in a payload

// What a worker writes the payloads of connections with: the objects a connection picks (repl_budget).
@(private)
Send_Scratch :: struct {
    keys:[]u64, // best last
    key_count,key_cursor:int,
    key_overflow,key_wrote:bool,
}
// Connections that write in an update from which they write at once on the workers of Host_Desc.jobs.
@(private) SEND_PARALLEL :: 4

@(private)
peer_writes :: proc(h:^Host,p:^Peer) -> bool {
    if p.state!=.Connected || p.staged_next<p.staged_count {return false}
    if h.desc.mode==.Server && !p.accepted && p.sent_tail==p.send_seq {return true}
    return p.tick_due || p.clock_due || peer_events_due(h,p)<=0
}
// Seconds until unreliable events that wait go without waiting for a tick more.
@(private)
peer_events_due :: proc(h:^Host,p:^Peer) -> f64 {
    if p.channels[CHANNEL_EVENTS].queue.used==0 {return max(f64)}
    return p.written+1/f64(h.desc.tick_rate)-h.back.now
}

// Writes the payloads of the connections that have any due. Beyond SEND_PARALLEL of them, on the workers
// of Host_Desc.jobs. What the connections share is read only meanwhile except for atomic counters,
// including baseline references, so the payloads are the same either way.
@(private)
sends_run :: proc(h:^Host) {
    b:=&h.back
    count:=0
    for &p,i in b.peers {
        // Without a protocol the only payload is the one that accepts.
        p.tick_due=h.desc.protocol!=nil && (p.tick_due || b.send_pending)
        p.clock_due=h.desc.protocol!=nil && (p.clock_due || b.clock_due)
        if peer_writes(h,&p) {b.sending[count]=u32(i);count+=1}
    }
    if count==0 {return}
    repl_send_begin(h,b.sending[:count])
    defer repl_send_end(&b.repl)
    if b.repl.parallel_bases {
        jobs.parallel_for(h.desc.jobs.system,h.desc.jobs.worker,count,1,sends_range,h)
        b.send_updates+=1
    } else {
        sends_range(h,0,count,0)
    }
    for index in b.sending[:count] {transport.extension_send(&b.endpoint,b.peers[index].link)}
}
// The connections first..<last of Back.sending.
@(private)
sends_range :: proc(h:^Host,first,last:int,worker:int) {
    for index in h.back.sending[first:last] {peer_write(h,&h.back.peers[index],&h.back.sends[worker])}
}

@(private)
peer_measure :: proc(h:^Host,p:^Peer) {
    before:=p.stats.path
    p.stats.path,_=transport.connection_stats(&h.back.endpoint,p.link)
    sent:=f32(p.stats.packets_sent-before.packets_sent)
    // Below zero when some were only late.
    lost:=f32(i64(p.stats.packets_lost)-i64(before.packets_lost))
    p.stats.loss=clamp(p.stats.loss+(lost-sent*p.stats.loss)/max(sent,50),0,1)
}
@(private)
peer_write :: proc(h:^Host,p:^Peer,s:^Send_Scratch) {
    peer_measure(h,p)
    budget:=repl_budget(h,p,s)
    p.staged_count,p.staged_next=0,0
    for p.staged_count<len(p.staged) {
        payload:=&p.staged[p.staged_count]
        first:=p.record_tail
        more:=false
        w:serial.Bit_Writer
        serial.bit_writer_init(&w,payload.bytes[:])
        accept_write(h,p,&w)
        wrote:=time_write(h,p,&w)
        if h.desc.protocol!=nil {
            if events_write(h,p,&w) {wrote=true}
            if objects_write(h,p,s,&w,p.send_seq,&budget,&more,p.staged_count==len(p.staged)-1) {wrote=true}
        }
        if !wrote && (p.staged_count>0 || h.desc.mode==.Client) {
            p.record_tail=first
            break
        }
        payload.size=len(serial.bit_writer_flush(&w))
        p.sent[p.send_seq%SENT_WINDOW]={first=first,count=u16(p.record_tail-first)}
        p.send_seq+=1
        p.staged_count+=1
        if !more && p.channels[CHANNEL_EVENTS].queue.used==0 {break}
    }
    p.tick_due,p.clock_due,p.written=false,false,h.back.now
}
