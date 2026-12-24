package online

import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import wire "mirai:net"

// One writer for the editor's watching connection, created only when a
// guest needs the relay. Neither the network worker nor the editor waits
// for TCP. Full queues lose a datagram, as a full UDP socket would.
@(private)
Relay :: struct {
    c:^kai.Conn,
    team:kai.Team_Id,
    node:wire.Address,
    writer:^thread.Thread,
    lu:^Live_Udp,
    ready:sync.Cond,
    ended:bool,
    incoming,out:Packet_Queue,
}

@(private)
Packet_Queue :: struct {
    packets:[128]struct {peer:wire.Key,size:int,bytes:[wire.PACKET_BYTES]u8},
    first,count:int,
}

Relay_Stats :: struct {sent,received,dropped:u64} // bytes of sealed datagrams

live_relay_stats :: proc(lu:^Live_Udp) -> Relay_Stats {
    sync.mutex_guard(&lu.lock)
    return lu.relayed
}

// Called only by the thread of this watch. It also calls live_relay_close
// before freeing the connection.
@(private)
relay_start :: proc(lu:^Live_Udp,l:^remote.Session,team:kai.Team_Id) -> kai.Error {
    if l.c==nil || l.held==nil || l.relay.data!=nil && l.relay.data!=lu {return .Invalid_Argument}
    if r:=lu.relay;r!=nil {
        if r.c!=l.c || r.team!=team {return .Invalid_Argument}
        return .None
    }
    r,e:=new(Relay,l.allocator)
    if e!=nil {return .Out_Of_Memory}
    r.c,r.team,r.lu,r.node=l.c,team,lu,live_echo_address(l)
    r.writer=thread.create_and_start_with_poly_data(r,relay_write)
    if r.writer==nil {free(r,l.allocator);return .Out_Of_Memory}
    sync.mutex_guard(&lu.lock)
    lu.relay=r
    l.relay={
        data=lu,
        close=proc(data:rawptr,l:^remote.Session) {live_relay_close((^Live_Udp)(data),l)},
        open=proc(data:rawptr,l:^remote.Session,team:kai.Team_Id) -> kai.Error {return live_relay_open((^Live_Udp)(data),l,team)},
    }
    return .None
}

// A guest asks only after trying the direct addresses of its introduction.
live_relay_open :: proc(lu:^Live_Udp,l:^remote.Session,team:kai.Team_Id) -> kai.Error {
    w:=remote.body_make(team)
    answer:=remote.send(l,.Session_Relay,&w) or_return
    if len(answer)!=0 {return remote.session_fail(l,.Corrupt)}
    return relay_start(lu,l,team)
}

live_relay_close :: proc(lu:^Live_Udp,l:^remote.Session) {
    sync.mutex_lock(&lu.lock)
    r:=lu.relay
    if r==nil || r.c!=l.c {sync.mutex_unlock(&lu.lock);return}
    lu.relay,l.relay=nil,{}
    sync.cond_signal(&lu.drained)
    r.ended=true
    sync.cond_signal(&r.ready)
    sync.mutex_unlock(&lu.lock)
    thread.join(r.writer)
    thread.destroy(r.writer)
    free(r,l.allocator)
}

// After net.Host sent its final notices, before cancellation can interrupt
// this watch. A stalled socket cannot hold the closing editor open.
live_relay_drain :: proc(lu:^Live_Udp) {
    sync.mutex_guard(&lu.lock)
    for lu.relay!=nil && !lu.relay.ended && lu.relay.out.count>0 {
        if !sync.cond_wait_with_timeout(&lu.drained,&lu.lock,500*time.Millisecond) {
            if lu.relay!=nil {kai.conn_close(lu.relay.c)}
            return
        }
    }
}

@(private)
packet_put :: proc(q:^Packet_Queue,peer:wire.Key,bytes:[]u8) -> bool {
    if q.count==len(q.packets) || peer=={} || len(bytes)==0 || len(bytes)>wire.PACKET_BYTES {return false}
    p:=&q.packets[(q.first+q.count)%len(q.packets)]
    p.peer,p.size=peer,copy(p.bytes[:],bytes)
    q.count+=1
    return true
}

@(private)
packet_take :: proc(q:^Packet_Queue) {
    q.first=(q.first+1)%len(q.packets)
    q.count-=1
}

// The Session_Data event came from this watch. Wake the same worker that
// receives UDP, so both routes go through the same authentication checks.
live_relay_deliver :: proc(lu:^Live_Udp,l:^remote.Session,event:^remote.Event) -> kai.Error {
    if event.kind!=.Session_Data {return .Invalid_Argument}
    relay_start(lu,l,event.team) or_return
    sync.mutex_lock(&lu.lock)
    q:=&lu.relay.incoming
    wake:=q.count==0
    if packet_put(q,event.dh,event.packet) {
        lu.relayed.received+=u64(len(event.packet))
    } else {lu.relayed.dropped+=u64(len(event.packet))}
    sync.mutex_unlock(&lu.lock)
    if wake {live_wake(lu)}
    return .None
}

@(private)
relay_receive :: proc(lu:^Live_Udp,batch:[]wire.Datagram) -> int {
    sync.mutex_guard(&lu.lock)
    r:=lu.relay
    if r==nil {return 0}
    q:=&r.incoming
    n:=min(q.count,len(batch))
    for &d in batch[:n] {
        p:=&q.packets[q.first]
        d.address,_=wire.address_relay(r.node,p.peer)
        d.bytes=d.bytes[:copy(d.bytes,p.bytes[:p.size])]
        packet_take(q)
    }
    return n
}

@(private)
relay_send :: proc(lu:^Live_Udp,d:wire.Datagram) -> bool {
    sync.mutex_guard(&lu.lock)
    r:=lu.relay
    if r==nil || r.ended {lu.relayed.dropped+=u64(len(d.bytes));return false}
    address,ok:=wire.address_relay(r.node,d.address.peer)
    if !ok || d.address!=address {return false}
    if !packet_put(&r.out,d.address.peer,d.bytes) {
        lu.relayed.dropped+=u64(len(d.bytes))
        return false
    }
    lu.relayed.sent+=u64(len(d.bytes))
    if r.out.count==1 {sync.cond_signal(&r.ready)}
    return true
}

// The head stays occupied across the send, with the mutex released.
@(private)
relay_write :: proc(r:^Relay) {
    defer kai.thread_end()
    id:[4]u8
    lock:=&r.lu.lock
    sync.mutex_lock(lock)
    defer sync.mutex_unlock(lock)
    for {
        for r.out.count==0 && !r.ended {sync.cond_wait(&r.ready,lock)}
        if r.out.count==0 {return}
        p:=&r.out.packets[r.out.first]
        sync.mutex_unlock(lock)
        sent:=kai.conn_send_datagram(r.c,.Session_Data,id[:],r.team[:],p.peer[:],p.bytes[:p.size])
        sync.mutex_lock(lock)
        if !sent {
            r.ended=true
            sync.cond_signal(&r.lu.drained)
            kai.conn_close(r.c)
            return
        }
        packet_take(&r.out)
        if r.out.count==0 {sync.cond_signal(&r.lu.drained)}
    }
}
