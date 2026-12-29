package multiplayer

import "core:crypto"
import "core:crypto/ed25519"
import "core:encoding/hex"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:host"
import "mirai:core"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:transport"

@(private) ONLINE_LEASE_SECONDS :: 90.0
@(private) ONLINE_RENEW_SECONDS :: ONLINE_LEASE_SECONDS/3

@(private)
Online_Match :: struct {
    service:[257]u8,
    account_identity:[512]u8,
    game_id,release_id,match_id:[16]u8,
    hub_key,host_key,host_dh:transport.Key,
    token:transport.Key,
    signing:ed25519.Private_Key,
    epoch,seq:u64,
    expires_at:i64, // Hub timestamp for ticket admission only
    lease_until:f64, // session clock
    invite_status:wire.Play_Status,
    ledger:wire.Ticket_Ledger,
    code:[1024]u8,
    revoked,closed,announcing,joined:bool,
    next_renew,retry:f64,
    friends:Online_Friends,

    worker:^thread.Thread,
    wake:sync.Sema,
    lock:sync.Mutex,
    pending:bool, // frame only
    done,stop:bool,
    job,final:Play_Job,
}

@(private)
Play_Job :: struct {
    msg:wire.Play_Msg,
    lease:wire.Play_Lease,
    invite:wire.Play_Invite,
    dual:bool,
    service:transport.Address, // that answered
    result:wire.Play_Frame,
    ok,wrong_build:bool,
    code:[1024]u8,
}

@(private)
read_hex :: proc(text:string,dst:[]u8) -> bool {
    if len(text)!=len(dst)*2 {return false}
    _,ok:=hex.decode_into_buffer(transmute([]u8)text,dst)
    return ok
}

@(private)
online_flags :: proc(w:^Open_Request,launch:^host.Launch) -> bool {
    flags:=[6]string{"--account-identity","--play-service","--match-join",
                     "--guest-name","--game-id","--release-id"}
    for flag in flags {
        at,on:=host.launch_flag(launch,flag)
        if !on {continue}
        value,ok:=host.launch_value(launch,at)
        if !ok || value=="" {return false}
        switch flag {
        case "--account-identity": if !base.text_set(w.account_identity[:],value) {return false}
        case "--play-service": if !base.text_set(w.play_service[:],value) {return false}
        case "--match-join": if !base.text_set(w.match_join[:],value) {return false}
        case "--guest-name": w.guest_name=guest_profile(value,0).display_name
        case "--game-id": if !read_hex(value,w.game_id[:]) {return false}
        case "--release-id": if !read_hex(value,w.release_id[:]) {return false}
        }
    }
    return online_options_valid(w)
}

@(private)
online_options_valid :: proc(w:^Open_Request) -> bool {
    if w.account_identity[0]!=0 && !w.host_online && w.match_join[0]==0 {return false}
    if w.match_join[0]!=0 && (w.server || w.connect[0]!=0 || w.host_online) {return false}
    return !w.host_online || !w.invite && w.connect[0]==0 && w.game_id!={} && w.release_id!={}
}

// A configured pin always wins, including when a join code supplies its own service.
@(private)
join_read :: proc(w:^Open_Request) -> (code:wire.Play_Join_Code,ok:bool) {
    service:=base.text_get(w.play_service[:])
    if service!="" {
        at:=strings.index(service,"#")
        if at<=0 || !wire.play_service_valid(service[:at]) ||
           !base.text_set(code.service[:],service[:at]) ||
           !read_hex(service[at+1:],code.hub_key[:]) || code.hub_key=={} {return {},false}
    }
    if w.host_online {return code,service!=""}
    join,decoded:=wire.play_code_decode(strings.trim_space(base.text_get(w.match_join[:])))
    if !decoded || service!="" && join.hub_key!=code.hub_key {return {},false}
    if service!="" {join.service=code.service}
    return join,true
}

@(private)
account_read :: proc(seed:^transport.Key,path:string) -> bool {
    file,e:=os.open(path,{.Read})
    if e!=nil {return false}
    defer os.close(file)
    size,se:=os.file_size(file)
    if se!=nil || size!=len(seed) {return false}
    n,re:=os.read_full(file,seed[:])
    return re==nil && n==len(seed)
}

@(private)
play_request :: proc(m:^Online_Match,j:^Play_Job,seed:transport.Key) -> bool {
    out:=&j.result
    out^={msg=j.msg}
    switch j.msg {
    case .Inspect: return false
    case .Join: out.join={m.token,m.host_dh}
    case .Friends:
    case .Invite: out.invite=j.invite
    case .Announce,.Renew,.Close:
        out.lease=j.lease
        if !wire.play_lease_sign(j.msg,&out.lease,&m.signing) {return false}
    }
    c:wire.Play_Client
    if !wire.play_open(&c,j.service,m.hub_key,seed) {return false}
    defer wire.play_close(&c)
    if !wire.play_ask(&c,out) {return false}
    if out.status!=.Ok {return true}
    switch j.msg {
    case .Join:
        t:=out.admission.ticket
        if t.guest_session_key!=m.host_dh || m.account_identity[0]!=0 && t.is_guest!=0 ||
           !wire.ticket_verify(t,m.hub_key,t.host_key,t.game_id,t.release_id,1,
                              time.to_unix_seconds(time.now())) {return false}
        j.wrong_build=m.game_id!={} && m.game_id!=t.game_id ||
                      m.release_id!={} && m.release_id!=t.release_id
        if j.wrong_build {return false}
    case .Announce:
        text:=wire.play_code_encode({m.service,m.hub_key,out.leased.invite_token},context.temp_allocator)
        if text=="" || !base.text_set(j.code[:],text) {return false}
    case .Inspect,.Close,.Renew,.Friends,.Invite:
    }
    return true
}

// Only the worker resolves names, loads credentials and waits for the service.
// The mailbox lock never spans I/O. A final close follows any in-flight operation.
@(private)
play_worker :: proc(t:^thread.Thread) {
    m:=(^Online_Match)(t.data)
    seed:transport.Key
    defer crypto.zero_explicit(&seed,size_of(seed))
    valid:=true
    if m.account_identity[0]!=0 {valid=account_read(&seed,base.text_get(m.account_identity[:]))}
    else {ed25519.private_key_bytes(&m.signing,seed[:])}
    peer:transport.Address
    for {
        sync.sema_wait(&m.wake)
        sync.mutex_lock(&m.lock)
        stop:=m.stop
        j:=stop?m.final:m.job
        sync.mutex_unlock(&m.lock)
        if stop && j.msg!=.Close {return}
        if valid && peer.kind==.None {
            ip4,ip6,_:=transport.address_resolve(base.text_get(m.service[:]))
            if ip4.kind!=.None {peer=ip4} else if j.dual {peer=ip6}
        }
        j.service=peer
        j.ok=valid && peer.kind!=.None && play_request(m,&j,seed)
        free_all(context.temp_allocator)
        if stop {return}
        if !j.ok {peer={}}
        sync.mutex_lock(&m.lock)
        m.job,m.done=j,true
        sync.mutex_unlock(&m.lock)
        if j.msg==.Join {return}
    }
}

@(private)
online_start :: proc(s:^Net_Session,code:wire.Play_Join_Code,desc:^wire.Host_Desc) -> bool {
    if s.desc.max_clients>int(max(u16)) {return false}
    online_reap(s,true)
    m,err:=new(Online_Match,s.allocator)
    if err!=nil {return false}
    context.allocator=s.allocator
    s.online=m
    m.service,m.hub_key,m.token=code.service,code.hub_key,code.token
    m.account_identity=s.wanted.account_identity
    m.game_id,m.release_id,m.epoch=s.wanted.game_id,s.wanted.release_id,1
    desc.identity,desc.application=transport.key_pair(),wire.PLAY_PROTOCOL
    if !ed25519.private_key_generate(&m.signing) {return false}
    m.host_dh=desc.identity.public
    ed25519.private_key_public_bytes(&m.signing,m.host_key[:])
    if s.mode==.Server {
        desc.authorize={data=s,check=match_authorize}
        desc.connected_claim=true
        crypto.rand_bytes(m.match_id[:])
        if !s.invite_lan {s.mapping_on=transport.mapping_start(&s.mapping,u16(s.port))}
    }
    m.worker=thread.create(play_worker)
    if m.worker==nil {return false}
    m.worker.data=m
    thread.start(m.worker)
    return true
}

@(private)
play_snapshot :: proc(s:^Net_Session,msg:wire.Play_Msg) -> (j:Play_Job) {
    m:=s.online
    j.msg,j.dual=msg,s.udp.dual
    #partial switch msg {
    case .Invite: j.invite={m.friends.invited,m.match_id};return
    case .Join,.Friends: return
    }
    m.seq+=1
    j.lease={
        match_id=m.match_id,game_id=m.game_id,release_id=m.release_id,
        host_key=m.host_key,host_dh=m.host_dh,epoch=u64le(m.epoch-u64(m.revoked)),
        seq=u64le(m.seq),max_players=u16le(s.desc.max_clients),current_players=u16le(s.connections),
        guests_allowed=u8(!s.account_only),joining_open=u8(!s.joining_closed),revoke=u8(m.revoked),
    }
    return
}

@(private)
play_submit :: proc(s:^Net_Session,msg:wire.Play_Msg) {
    m:=s.online
    m.job=play_snapshot(s,msg)
    m.done,m.pending=false,true
    if msg==.Announce {m.announcing=true}
    sync.sema_post(&m.wake)
}

@(private)
play_closed :: proc(m:^Online_Match,status:=wire.Play_Status.Ok) {
    m.closed,m.code,m.invite_status=true,{},status
    m.expires_at,m.lease_until,m.announcing,m.friends=0,0,false,{}
}

// The service introduces the ends of a match, which stay connected to it for that: the host while the
// match is announced, the guest until it joined.
@(private)
play_meet :: proc(s:^Net_Session,service:transport.Address) -> bool {
    key,usable:=transport.identity_key(s.online.hub_key)
    return usable && wire.host_coordinate(&s.host,key,transmute([]u8)string(wire.PLAY_MATCH),service)==.None
}

@(private)
play_advertise :: proc(s:^Net_Session) {
    wire.host_advertise_port(&s.host,int(s.udp.address.port),s.mapping_on?&s.mapping:nil,s.udp.dual)
}

@(private)
play_apply :: proc(s:^Net_Session,j:^Play_Job) -> bool {
    m:=s.online
    reply:=&j.result
    status:=j.ok?reply.status:wire.Play_Status.Failed
    if j.msg==.Join {
        if status!=.Ok {return false}
        a:=&reply.admission
        claim:=wire.ticket_bytes(a.ticket)
        play_advertise(s)
        m.joined=play_meet(s,j.service) && wire.host_connect_identity(&s.host,a.host_dh,claim[:])==.None
        return m.joined
    }
    if j.msg==.Friends || j.msg==.Invite {
        friends_apply(&m.friends,j.msg,status,&reply.friends)
        return true
    }
    if status==.Expired || status==.Gone || j.msg==.Close && (status==.Ok || status==.Missing) {
        play_closed(m,status)
    } else if status!=.Ok {
        if j.msg==.Announce && !m.revoked {
            play_closed(m,status)
            core.report(s.problems,core.NONE,"net.invite",
                        "Could not create an invite (%v). Check the play service and retry.",status)
            return true
        }
        if status==.Missing {m.announcing=true}
        m.retry=s.now+1.5
    } else if !m.revoked {
        m.expires_at=i64(reply.leased.expires_at)
        m.lease_until=s.now+ONLINE_LEASE_SECONDS
        if j.msg==.Announce {
            m.code,m.announcing=j.code,false
            play_meet(s,j.service)
        }
        m.next_renew=s.now+ONLINE_RENEW_SECONDS
        if j.lease.guests_allowed!=u8(!s.account_only) ||
           j.lease.joining_open!=u8(!s.joining_closed) {m.next_renew=0}
    }
    return true
}

@(private)
online_poll :: proc(s:^Net_Session) {
    if s.retiring!=nil {online_reap(s,false)}
    m:=s.online
    if m==nil || m.worker==nil || m.closed || m.joined {return}
    if m.pending {
        if !sync.mutex_try_lock(&m.lock) {return}
        ready:=m.done
        sync.mutex_unlock(&m.lock)
        if !ready {return}
        m.pending=false
        if !play_apply(s,&m.job) {
            why:=wire.play_problem(m.job.result.status)
            if m.job.wrong_build {
                why="Different game or version. Paste this code in Mirai Multiplayer "+
                    "to install the matching build."
            } else if !m.job.ok {
                why="Cannot verify the match. Check your connection to Play and retry."
            }
            session_fail(s,s.allocator,why)
            return
        }
        if m.closed || m.joined {return}
    }
    if s.mode==.Server {play_advertise(s)}
    if m.lease_until!=0 && s.now>=m.lease_until {
        play_closed(m,.Expired)
        return
    }
    if s.now<m.retry {return}
    if m.revoked {
        if !m.announcing && m.lease_until==0 {play_closed(m)}
        else {play_submit(s,.Close)}
        return
    }
    if s.mode==.Client {play_submit(s,.Join)}
    else if m.lease_until==0 || m.announcing {play_submit(s,.Announce)}
    else if s.now>=m.next_renew {play_submit(s,.Renew)}
    else if m.friends.invite==.Asking {play_submit(s,.Invite)}
    else if m.friends.state==.Asking {play_submit(s,.Friends)}
}

host_revoke_invite :: proc(s:^Net_Session) -> bool {
    if s==nil || s.mode!=.Server || s.online==nil || s.online.revoked || s.online.closed {
        return false
    }
    m:=s.online
    m.epoch+=1
    m.revoked,m.retry,m.code=true,0,{}
    return true
}

host_invite_create :: proc(s:^Net_Session) -> bool {
    if s==nil || s.mode!=.Server || s.online==nil || !s.online.closed {return false}
    m:=s.online
    crypto.rand_bytes(m.match_id[:])
    if !m.revoked {m.epoch+=1}
    m.closed,m.revoked,m.retry,m.invite_status=false,false,0,.Ok
    return true
}

join_code :: proc(s:core.Ref(Net_Session)) -> string {
    if s.ptr==nil || s.online==nil {return ""}
    return base.text_get(s.online.code[:])
}

// Frame-side close leaves a self-contained final job for teardown or the next online start.
@(private)
online_end :: proc(s:^Net_Session) {
    m:=s.online
    if m==nil {return}
    if m.worker!=nil {
        if s.mode==.Server && !m.closed && (m.announcing || m.lease_until!=0) {
            m.final=play_snapshot(s,.Close)
        }
        sync.mutex_lock(&m.lock)
        m.stop=true
        sync.mutex_unlock(&m.lock)
        sync.sema_post(&m.wake)
    }
    s.retiring,s.online=m,nil
    online_reap(s,false)
}

@(private)
online_reap :: proc(s:^Net_Session,wait:bool) {
    m:=s.retiring
    if m==nil {return}
    if m.worker!=nil {
        if !wait && !thread.is_done(m.worker) {return}
        thread.join(m.worker)
        thread.destroy(m.worker)
    }
    crypto.zero_explicit(m,size_of(Online_Match))
    free(m,s.allocator)
    s.retiring=nil
}
