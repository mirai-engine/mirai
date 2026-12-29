package service

import "base:runtime"
import "core:net"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import wire "mirai:net"
import "mirai:online"
import "mirai:std/base"
import "mirai:transport"

PLAY_JOBS :: 64
PLAY_WORKERS :: 4
PLAY_CONNECTIONS :: 1024+256 // the host of each match, and who asks or joins
PLAY_CONNS_PER_IP :: 2
PLAY_CONN_LIFE :: 10.0 // seconds
PLAY_CONN_FRAMES :: 8

// The Play service on its UDP port; net/play.odin says what is asked of it. One thread owns the endpoint,
// and as this also introduces the hosts of the matches to their guests, it waits for nothing else: the
// others answer the requests, which read the store.
@(private)
Play_Network :: struct {
    udp:transport.Udp,
    endpoint:transport.Endpoint,
    port:int,
    threads:[1+PLAY_WORKERS]^thread.Thread,
    links:map[transport.Connection]Play_Link, // of the first of them
    lock:sync.Mutex,
    asked:sync.Cond,
    jobs:[]Play_Job, // PLAY_JOBS
}

@(private)
Play_Link :: struct {
    device:kai.Key,     // that signed it; zero: of a host or a guest of a match, to be introduced
    node:transport.Key,
    ip:kai.Ip,
    since:f64,
    frames:int,
    waits:bool,         // for an answer
}

@(private)
Play_Job :: struct {
    state:enum u8 {Free,Asked,Taken,Answered},
    link:transport.Connection,
    stream:transport.Stream,
    device:kai.Key,
    ip:kai.Ip,
    frame:wire.Play_Frame,
}

@(private)
play_start :: proc(sv:^Service,address:net.Address,port:int) -> bool {
    p:=&sv.play
    if !transport.udp_open(&p.udp,transport.address_from_endpoint({address,port})) {return false}
    p.port=int(p.udp.address.port)
    p.links=make(map[transport.Connection]Play_Link,sv.allocator)
    memory:runtime.Allocator_Error
    p.jobs,memory=make([]Play_Job,PLAY_JOBS,sv.allocator)
    ok:=memory==nil && transport.endpoint_init(&p.endpoint,{
        transport=transport.udp_transport(&p.udp),protocol=wire.PLAY_PROTOCOL,
        identity=transport.identity_pair(transport.Key(sv.identity.seed)),
        authorize={sv,play_admits},coordinator=true,introduce={sv,match_introduces},
        max_connections=PLAY_CONNECTIONS,max_streams=1,stream_bytes=4<<10,allocator=sv.allocator,
    })
    if !ok {
        delete(p.jobs,sv.allocator)
        transport.udp_close(&p.udp)
        p.jobs,p.port=nil,0
        return false
    }
    for &t,i in p.threads {
        t=thread.create_and_start_with_poly_data(sv,i==0?play_run:play_work,hub.server_context(sv))
        if t==nil {
            sync.atomic_store(&sv.stopping,true)
            play_stop(sv)
            return false
        }
    }
    return true
}

// After sv.stopping is set.
@(private)
play_stop :: proc(sv:^Service) {
    p:=&sv.play
    if p.port==0 {return}
    sync.mutex_lock(&p.lock)
    sync.cond_broadcast(&p.asked)
    sync.mutex_unlock(&p.lock)
    transport.udp_wake(&p.udp)
    for &t in p.threads {hub.connection_join(&t)}
    transport.endpoint_destroy(&p.endpoint)
    transport.udp_close(&p.udp)
    delete(p.links)
    delete(p.jobs,sv.allocator)
    p.links,p.jobs,p.port=nil,nil,0
}

// Whoever signs with the key of a device may ask, and the ends of a match may be introduced.
@(private)
play_admits :: proc(data:rawptr,peer:transport.Key,claim:[]u8) -> (allowed:bool,code:u32) {
    if string(claim)==wire.PLAY_MATCH {return match_awaits((^Service)(data),peer),0}
    _,rest,signed:=transport.identity_verify(claim,peer,wire.PLAY_PROTOCOL)
    return signed && len(rest)==0,0
}

@(private)
play_run :: proc(sv:^Service) {
    defer kai.thread_end()
    p:=&sv.play
    start:=time.tick_now()
    swept:=0.0
    for !sync.atomic_load(&sv.stopping) {
        now:=time.duration_seconds(time.tick_since(start))
        for event in transport.endpoint_update(&p.endpoint,now) {
            c:=event.connection
            #partial switch event.kind {
            case .Connected: play_connected(p,event,now)
            case .Disconnected:
                match_leaves(sv,p.links[c])
                play_drop(p,c)
            case .Opened,.Stream: play_take(p,event.stream,c)
            }
        }
        for &j in p.jobs {play_answer(p,&j)}
        if now-swept>=1 {
            swept=now
            match_expire(sv,time.to_unix_seconds(time.now()))
            over:=make([dynamic]transport.Connection,context.temp_allocator)
            for c,link in p.links {
                if link.device!={}?now-link.since>PLAY_CONN_LIFE:!match_awaits(sv,link.node) {append(&over,c)}
            }
            for c in over {play_drop(p,c)}
        }
        free_all(context.temp_allocator)
        transport.udp_wait(&p.udp,min(transport.endpoint_due(&p.endpoint),1))
    }
}

@(private)
play_drop :: proc(p:^Play_Network,c:transport.Connection) {
    delete_key(&p.links,c)
    transport.endpoint_abort(&p.endpoint,c)
}

@(private)
play_connected :: proc(p:^Play_Network,event:transport.Event,now:f64) {
    stats,_:=transport.connection_stats(&p.endpoint,event.connection)
    from,_:=transport.address_to_endpoint(stats.address)
    link:=Play_Link{node=event.peer,ip=kai.ip_of(from.address),since=now}
    if string(event.data)!=wire.PLAY_MATCH {
        device,_,_:=transport.identity_verify(event.data,event.peer,wire.PLAY_PROTOCOL)
        link.device=kai.Key(device)
        same:=0
        for _,x in p.links {
            if x.device!={} && x.frames<PLAY_CONN_FRAMES && hub.rate_ip(x.ip)==hub.rate_ip(link.ip) {same+=1}
        }
        if same>=PLAY_CONNS_PER_IP {play_drop(p,event.connection);return}
    }
    p.links[event.connection]=link
}

// The next request of a connection, once the last one is answered.
@(private)
play_take :: proc(p:^Play_Network,stream:transport.Stream,c:transport.Connection) {
    link:=&p.links[c]
    if link==nil || link.waits || link.frames==PLAY_CONN_FRAMES {return}
    buffer:[wire.PLAY_FRAME_BYTES]u8
    data,whole,_,error:=transport.stream_read_message(&p.endpoint,stream,buffer[:])
    if !whole && error==nil {return}
    frame:wire.Play_Frame
    if link.device=={} || !whole || !wire.play_decode(&frame,false,data) {play_drop(p,c);return}
    link.waits=true
    job:=Play_Job{state=.Asked,link=c,stream=stream,device=link.device,ip=link.ip,frame=frame}
    sync.mutex_lock(&p.lock)
    for &j in p.jobs {
        if j.state!=.Free {continue}
        j=job
        sync.cond_signal(&p.asked)
        sync.mutex_unlock(&p.lock)
        return
    }
    sync.mutex_unlock(&p.lock)
    job.state,job.frame.status=.Answered,.Busy
    play_answer(p,&job)
}

@(private)
play_answer :: proc(p:^Play_Network,j:^Play_Job) {
    sync.mutex_lock(&p.lock)
    if j.state!=.Answered {sync.mutex_unlock(&p.lock);return}
    job:=j^
    j.state=.Free
    sync.mutex_unlock(&p.lock)
    link:=&p.links[job.link]
    if link==nil {return}
    link.waits=false
    link.frames+=1
    buffer:[wire.PLAY_FRAME_BYTES]u8
    data:=wire.play_encode(&job.frame,true,&buffer)
    if data==nil || transport.stream_send_message(&p.endpoint,job.stream,data)!=nil {play_drop(p,job.link);return}
    if link.frames==PLAY_CONN_FRAMES {transport.endpoint_disconnect(&p.endpoint,job.link);return}
    play_take(p,job.stream,job.link)
}

@(private)
play_work :: proc(sv:^Service) {
    defer kai.thread_end()
    p:=&sv.play
    sync.mutex_guard(&p.lock)
    for !sync.atomic_load(&sv.stopping) {
        job:^Play_Job
        for &j in p.jobs {if j.state==.Asked {job=&j;break}}
        if job==nil {sync.cond_wait(&p.asked,&p.lock);continue}
        job.state=.Taken
        sync.mutex_unlock(&p.lock)
        job.frame.status=play_status(play_dispatch(sv,&job.frame,job.device,job.ip))
        free_all(context.temp_allocator)
        sync.mutex_lock(&p.lock)
        job.state=.Answered
        transport.udp_wake(&p.udp)
    }
}

@(private)
play_dispatch :: proc(sv:^Service,f:^wire.Play_Frame,device:kai.Key,ip:kai.Ip) -> authority.Error {
    sync.rw_mutex_shared_lock(&sv.fence)
    defer sync.rw_mutex_shared_unlock(&sv.fence)
    switch f.msg {
    case .Inspect:
        status:=match_play(sv,f.join,ip) or_return
        m:=&status.m
        match_admit_check(m,time.to_unix_seconds(time.now()),true) or_return
        f.preview={([16]u8)(m.game_id),([16]u8)(m.release_id),([16]u8)(m.match_id)}
    case .Join:
        _,e:=match_play(sv,f.join,ip,&f.admission,device)
        return e
    case .Announce,.Renew,.Close:
        f.leased=match_host(sv,f.msg,&f.lease,device,ip) or_return
    case .Friends:
        user:=authority.user_of(sv.backing,device)
        if user=={} {return .Unauthorized}
        for x in friend_list(sv,user) or_return {
            if !x.online {continue}
            if n:=int(f.friends.online);n<len(f.friends.list) {
                friend:=&f.friends.list[n]
                friend.user_id=([16]u8)(x.user)
                base.text_set(friend.handle[:],x.handle)
            }
            if f.friends.online<max(u16le) {f.friends.online+=1}
        }
    case .Invite:
        // As the account asks it on a connection of its own to the server.
        ask,answer:=kai.writer_make(context.temp_allocator),kai.writer_make(context.temp_allocator)
        kai.write_value(&ask,f.invite)
        kai.write_value(&ask,u32le(online.FRIEND_INVITE_SECONDS))
        if ask.failed {return .Out_Of_Memory}
        return account_request(sv,device,.Friend_Match_Invite,&kai.Reader{data=ask.data[:]},&answer)
    }
    return .None
}

@(private)
play_status :: proc(e:authority.Error) -> wire.Play_Status {
    #partial switch e {
    case .None: return .Ok
    case .Invalid_Argument: return .Invalid
    case .Unauthorized: return .Unauthorized
    case .Too_Large: return .Full
    case .Busy,.Conflict: return .Busy
    case .Missing: return .Missing
    case .Expired: return .Expired
    case .Gone: return .Gone
    case .Stale: return .Stale
    }
    return .Failed
}
