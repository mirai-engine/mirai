package mirai_net

import "core:encoding/endian"
import "core:mem"
import "mirai:std/base"
import "mirai:std/serial"

// Events and the requests of delegated authority travel as messages on two
// channels the library keeps for itself: a reliable one, and an unreliable
// one whose messages go in the payloads, after the clock of the server and before
// the objects. The server keeps reliable events for pending links until creation is acknowledged.

@(private) AUTHORITY_MESSAGE_BYTES :: 9 // the kind and the handle of the object

@(private)
event_deliver :: proc(h:^Host,p:^Peer,channel:int,rd:^serial.Bit_Reader) -> bool {
    r:=&h.back.repl
    id:=int(serial.bit_read(rd,16))
    object:=serial.bit_read(rd,64)
    tick:=r.server?r.remote_tick:u32(serial.bit_read(rd,32))
    if rd.error || id>=len(r.protocol.events) {return false}
    type:=&r.protocol.events[id]
    if (r.server && .From_Client not_in type.flags) || (.Reliable in type.flags)!=(channel==CHANNEL_SYSTEM) {return false}
    words:=r.words[:type.desc.words]
    mem.zero_slice(words)
    if !state_read(rd,&type.desc,type.desc.all,words,nil) {return false}
    handle:=peer_handle(h,p)
    if object!=0 {
        index:=int(base.handle_index(base.Handle(object)))
        if r.server {
            o,alive:=object_from(r,object)
            if !alive || (.Owner_Only in type.flags && r.owner[o]!=handle) {return true}
        } else {
            serial.bit_read_align(rd)
            revision:=u32(serial.bit_read(rd,32))
            if rd.error || index>=r.max {return false}
            if r.live[index]!=1 || u64(object_handle(r,index))!=object || p.repl.revision[index]!=revision {return true}
        }
    }
    command:=command_push(h,{kind=.Event,event=Event_Id(id),object=Object(object),connection=handle,tick=tick},nil,type.desc.words)
    if command!=nil {copy(command.words,words)}
    return true
}

// A message of one of the library's channels. False when it cannot be parsed.
@(private)
repl_message :: proc(h:^Host,p:^Peer,channel:int,data:[]u8) -> bool {
    r:=&h.back.repl
    rd:serial.Bit_Reader
    serial.bit_reader_init(&rd,data)
    kind:=serial.bit_read(&rd,3)
    handle:=peer_handle(h,p)
    switch kind {
    case u64(System_Message.Event):
        return event_deliver(h,p,channel,&rd)
    case u64(System_Message.Authority_Request):
        o,alive:=object_from(r,serial.bit_read(&rd,64))
        if !r.server || channel!=CHANNEL_SYSTEM || rd.error {return false}
        if !alive || r.simulation[o]!=.Lent || r.holder[o]==handle {return true}
        if r.auto[o] && r.holder[o]==0 {
            authority_set(h,o,handle,0)
        } else {
            command_push(h,{kind=.Authority_Requested,object=object_handle(r,o),connection=handle})
        }
    case u64(System_Message.Authority_Release):
        o,alive:=object_from(r,serial.bit_read(&rd,64))
        if !r.server || channel!=CHANNEL_SYSTEM || rd.error {return false}
        if alive && r.holder[o]==handle {authority_set(h,o,0,0)}
    case:
        return false
    }
    return true
}

@(private) EVENT_LENGTH_BITS :: 11
#assert(EVENT_MAX_BYTES+24<1<<EVENT_LENGTH_BITS)
@(private)
events_write :: proc(h:^Host,p:^Peer,w:^serial.Bit_Writer) -> (wrote:bool) {
    c:=&p.channels[CHANNEL_EVENTS]
    q:=&c.queue
    for q.used>0 {
        length:=ring_peek_size(q)
        if serial.bit_writer_remaining(w)<1+EVENT_LENGTH_BITS+length*8+SECTION_RESERVE {break}
        ring_skip(q,4)
        serial.bit_write_bool(w,true)
        serial.bit_write(w,u64(length),EVENT_LENGTH_BITS)
        // Straight from the queue, in two parts where it wraps: connections write at once.
        first:=min(length,len(q.data)-q.head)
        serial.bit_write_bytes(w,q.data[q.head:][:first])
        serial.bit_write_bytes(w,q.data[:length-first])
        ring_skip(q,length)
        p.stats.messages_sent+=1
        wrote=true
    }
    serial.bit_write_bool(w,false)
    return
}
@(private)
events_read :: proc(h:^Host,p:^Peer,r:^serial.Bit_Reader) -> bool {
    buffer:[EVENT_MAX_BYTES+24]u8
    for serial.bit_read_bool(r) {
        length:=int(serial.bit_read(r,EVENT_LENGTH_BITS))
        if length>len(buffer) || !serial.bit_read_bytes(r,buffer[:length]) {return false}
        p.stats.messages_received+=1
        if !repl_message(h,p,CHANNEL_EVENTS,buffer[:length]) {return false}
    }
    return !r.error
}

// The encoded handle and revision identify exactly one lifetime of a replica.
@(private)
events_flush :: proc(h:^Host,p:^Peer) {
    pr:=&p.repl
    pr.events_ready=false
    q:=&pr.events
    buffer:[RELIABLE_EVENT_MAX_BYTES+32]u8
    for left:=q.used;left>0; {
        size:=ring_peek_size(q)
        ring_skip(q,4)
        data:=buffer[:size]
        ring_read(q,data)
        left-=4+size
        rd:serial.Bit_Reader
        serial.bit_reader_init(&rd,data)
        serial.bit_read(&rd,3+16) // kind and event type
        o,alive:=object_from(&h.back.repl,serial.bit_read(&rd,64))
        if !alive || pr.revision[o]!=endian.unchecked_get_u32le(data[len(data)-4:]) {continue}
        #partial switch pr.link[o] {
        case .Pending_Create,.Staging,.Creating:
            ring_write_message(q,data)
        case .Created:
            if 4+size>channel_free(h,&p.channels[CHANNEL_SYSTEM]) {p.stats.messages_dropped+=1;continue}
            channel_queue(h,p,CHANNEL_SYSTEM,data)
        }
    }
}

// Queues an event on the connections it is for: one or all, and on a server
// only those that have the object, and that are not held unless it is Held.
// sent: bit 0, Reliable; bit 1, Held.
@(private)
event_fanout :: proc(h:^Host,to,object:u64,sent:u8,data:[]u8) {
    r:=&h.back.repl
    reliable,held:=sent&1!=0,sent&2!=0
    // What event_send counted leaves its count here, whether it reaches someone or not.
    if reliable {
        size:=u64(4+len(data))
        if to==0 {h.back.applied_all[CHANNEL_SYSTEM]+=size}
        for &p in h.back.peers {
            if to!=0 && p.state==.Connected && u64(peer_handle(h,&p))==to {p.channels[CHANNEL_SYSTEM].applied+=size}
        }
    }
    o,about:=object_from(r,object)
    if r.server && object!=0 && !about {return}
    for &p in h.back.peers {
        if p.state!=.Connected || (to!=0 && u64(peer_handle(h,&p))!=to) || r.server && p.repl.held && !held {continue}
        if r.server && about {
            if p.repl.link[o]==.None || p.repl.link[o]>=.Pending_Destroy {continue}
            endian.unchecked_put_u32le(data[len(data)-4:],p.repl.revision[o])
            p.repl.flags[o]|=LINK_TICK
            if reliable && p.repl.link[o]!=.Created {
                if !ring_write_message(&p.repl.events,data) {p.stats.messages_dropped+=1}
                continue
            }
            if p.repl.link[o]==.Created {bitset_set(p.repl.work,o)}
        }
        channel_queue(h,&p,reliable?CHANNEL_SYSTEM:CHANNEL_EVENTS,data)
    }
}

// Scope was evaluated: send the events that waited for it.
@(private)
events_replay :: proc(h:^Host) {
    r:=&h.back.repl
    buffer:[RELIABLE_EVENT_MAX_BYTES+32]u8
    for r.deferred.used>0 {
        header:[3]u64
        ring_read(&r.deferred,mem.slice_data_cast([]u8,header[:]))
        size:=ring_peek_size(&r.deferred)
        ring_skip(&r.deferred,4)
        ring_read(&r.deferred,buffer[:size])
        event_fanout(h,header[0],header[1],u8(header[2]),buffer[:size])
    }
}
