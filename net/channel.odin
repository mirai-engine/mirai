package mirai_net

import "mirai:transport"

// Messages travel on the channels of a connection, each of which delivers in order. What a kind adds:
//
//   Unreliable  sent once; lost with its datagram, and dropped when a later one of its channel overtook it.
//   Sequenced   as Unreliable, and a message still waiting to be sent is replaced by a newer one: only
//               the latest matters.
//   Reliable    a stream of the transport with the channel's messages, each its size in four bytes and
//               its bytes. A message up to PIECE_BYTES arrives whole, a larger one in pieces as its
//               bytes come (Command.more), so it can exceed the queue too (message_send streams it).
//               What this end wrote takes room in the queue until the other acknowledged it, and what
//               waits for room in the command buffer stays in the stream, which then stops the other end.
//
// The library keeps three for itself: reliable events and requests of authority, the unreliable events,
// which go in the payloads (peer.odin), and the creations that go together (create.odin).

Channel_Kind :: enum u8 {Unreliable,Sequenced,Reliable}

Channel_Desc :: struct {
    kind:Channel_Kind,
    queue_bytes:int,       // Reliable: the most that waits to be sent or acknowledged, default 32 KiB, up to 64 MiB
    max_message_bytes:int, // Unreliable and Sequenced: at most MAX_UNRELIABLE_BYTES, the default. Reliable has no limit
}

MAX_UNRELIABLE_BYTES :: transport.MESSAGE_BYTES
PIECE_BYTES :: 16<<10
@(private) QUEUE_BYTES_MAX :: 64<<20
@(private) CHANNEL_SYSTEM :: 6
@(private) CHANNEL_EVENTS :: 7
@(private) CHANNEL_CREATES :: 8
@(private) CREATE_BYTES :: 64<<10

@(private)
Byte_Ring :: struct {data:[]u8,head,used:int}
@(private)
ring_write :: proc "contextless" (r:^Byte_Ring,bytes:[]u8) -> bool {
    if r.used+len(bytes)>len(r.data) {return false}
    at:=(r.head+r.used)%len(r.data)
    first:=min(len(bytes),len(r.data)-at)
    copy(r.data[at:],bytes[:first])
    copy(r.data,bytes[first:])
    r.used+=len(bytes)
    return true
}
@(private)
ring_peek :: proc "contextless" (r:^Byte_Ring,out:[]u8) {
    first:=min(len(out),len(r.data)-r.head)
    copy(out,r.data[r.head:][:first])
    copy(out[first:],r.data)
}
@(private)
ring_skip :: proc "contextless" (r:^Byte_Ring,count:int) {
    r.head=(r.head+count)%len(r.data)
    r.used-=count
}
@(private)
ring_read :: proc "contextless" (r:^Byte_Ring,out:[]u8) {ring_peek(r,out);ring_skip(r,len(out))}
@(private)
ring_write_message :: proc "contextless" (r:^Byte_Ring,bytes:[]u8) -> bool {
    if r.used+4+len(bytes)>len(r.data) {return false}
    size:=u32le(len(bytes))
    ring_write(r,([^]u8)(&size)[:4])
    return ring_write(r,bytes)
}
@(private)
ring_peek_size :: proc "contextless" (r:^Byte_Ring) -> int {
    size:u32le
    ring_peek(r,([^]u8)(&size)[:4])
    return int(size)
}

@(private)
Channel :: struct {
    active:bool,
    kind:Channel_Kind,
    max_message,queue_bytes:int,
    applied:u64,     // bytes of the messages for this connection alone taken from the frames
    queue:Byte_Ring, // CHANNEL_EVENTS: those waiting for a payload
    send,receive:transport.Stream,
    // Reliable, receiving: the size of the message under way, of which size_read bytes came, and what
    // follows: left bytes of it still to come, and those in the assembly.
    size:[4]u8,
    size_read,left,assembled:int,
    assembly:[]u8,
}

@(private)
channel_allocate :: proc(h:^Host,c:^Channel,desc:Channel_Desc,index:int) {
    c^={active=true,kind=desc.kind,max_message=desc.max_message_bytes,queue_bytes=desc.queue_bytes}
    if index==CHANNEL_EVENTS {c.queue.data=host_make(h,u8,desc.queue_bytes)}
    if desc.kind==.Reliable && channel_receives(h,index) {c.assembly=host_make(h,u8,index==CHANNEL_CREATES?CREATE_BYTES:PIECE_BYTES)}
}
@(private)
channel_release :: proc(h:^Host,c:^Channel) {
    delete(c.queue.data,h.allocator);delete(c.assembly,h.allocator)
    c^={}
}
@(private)
channel_reset :: proc(c:^Channel) {
    c.queue.head,c.queue.used,c.applied=0,0,0
    c.send,c.receive={},{}
    c.size_read,c.left,c.assembled=0,0,0
}
@(private)
channel_receives :: #force_inline proc(h:^Host,index:int) -> bool {return index!=CHANNEL_CREATES || h.desc.mode==.Client}

// Bytes a reliable channel still takes.
@(private)
channel_free :: proc(h:^Host,c:^Channel) -> int {
    return max(c.queue_bytes-transport.stream_unacknowledged(&h.back.endpoint,c.send),0)
}

// A reliable message that finds its queue full closes the connection: the alternative is to lose it
// without anyone knowing. message_send, event_send and the requests of authority refuse what would not
// fit, counted from the room of the last host_poll, so a sender of this library never gets here.
// total: of a message streamed in, its size with its first bytes, 0 with the bytes that follow; -1 for
// a whole one.
@(private)
channel_queue :: proc(h:^Host,p:^Peer,index:int,data:[]u8,total:=-1) {
    c:=&p.channels[index]
    if !c.active || len(data)>c.max_message {return}
    e:=&h.back.endpoint
    sent:bool
    switch {
    case index==CHANNEL_EVENTS: sent=ring_write_message(&c.queue,data)
    case c.kind!=.Reliable: sent=transport.message_send(e,p.link,index,data,c.kind==.Sequenced?.Sequenced:.Ordered)==nil
    case:
        size:=u32le(total<0?len(data):total)
        header:=total==0?nil:([^]u8)(&size)[:4]
        if channel_free(h,c)>=len(header)+len(data) {
            wrote_header,_:=transport.stream_write(e,c.send,header)
            wrote,_:=transport.stream_write(e,c.send,data)
            sent=wrote_header+wrote==len(header)+len(data)
        }
        if !sent {peer_drop(h,p,.Reliable_Overflow)}
    }
    if !sent {p.stats.messages_dropped+=1} else if index!=CHANNEL_EVENTS && total!=0 {p.stats.messages_sent+=1}
}

// Delivers what the streams of the connections brought, as far as the command buffer has room.
@(private)
streams_read :: proc(h:^Host,last:bool) {
    h.back.held=false
    for &p in h.back.peers {
        if !p.readable || p.state!=.Connected {continue}
        peer_read(h,&p)
        p.readable||=!last
    }
}
@(private)
peer_read :: proc(h:^Host,p:^Peer) {
    p.readable=false
    for i in 0..<MAX_CHANNELS {
        if p.state!=.Connected {return}
        if p.channels[i].active && p.channels[i].kind==.Reliable && channel_receives(h,i) {channel_read(h,p,i)}
    }
}

// Reads a reliable channel up to the end of what arrived: a message that fits in the assembly is
// delivered whole, a larger one of the game each time it fills it.
@(private)
channel_read :: proc(h:^Host,p:^Peer,index:int) {
    c:=&p.channels[index]
    library:=index>=USER_CHANNELS
    for p.state==.Connected {
        // The creations wait in the assembly for their commit.
        if index!=CHANNEL_CREATES && !command_room(h,1) {
            h.back.held,p.readable=true,true
            return
        }
        into:=c.size_read<4?c.size[c.size_read:]:c.assembly[c.assembled:][:min(c.left,len(c.assembly)-c.assembled)]
        count,end,_:=transport.stream_read(&h.back.endpoint,c.receive,into)
        if end {peer_drop(h,p,.Protocol_Error);return}
        if count==0 {return}
        if c.size_read<4 {
            c.size_read+=count
            if c.size_read<4 {continue}
            c.left=int(transmute(u32le)c.size)
            if library && c.left>min(c.max_message,len(c.assembly)) {peer_drop(h,p,.Protocol_Error);return}
        } else {
            c.assembled+=count
            c.left-=count
        }
        if c.left>0 && c.assembled<len(c.assembly) {continue}
        data:=c.assembly[:c.assembled]
        c.assembled=0
        if c.left==0 {
            c.size_read=0
            p.stats.messages_received+=1
        }
        if !channel_deliver(h,p,index,data,c.left>0) {peer_drop(h,p,.Protocol_Error);return}
    }
}

@(private)
channel_deliver :: proc(h:^Host,p:^Peer,index:int,data:[]u8,more:bool) -> bool {
    if index==CHANNEL_CREATES {
        p.repl.bundle.bytes=len(data)
        p.repl.bundle.id+=1
        return len(data)>0
    }
    if index>=USER_CHANNELS {return repl_message(h,p,index,data)}
    if command_push(h,{kind=.Message,connection=peer_handle(h,p),channel=u8(index),more=more},data)==nil {peer_drop(h,p,.Capacity)}
    return true
}
