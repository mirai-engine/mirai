package multiplayer

import "core:crypto/ed25519"
import "core:encoding/hex"
import "core:os"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:core"
import "mirai:host"
import wire "mirai:net"
import "mirai:platform"
import "mirai:std/base"
import "mirai:transport"

@(private)
hex_text :: proc(value:[$N]u8) -> string {
    bytes:=value
    encoded,err:=hex.encode(bytes[:],context.temp_allocator)
    return err==nil?string(encoded):""
}

@(test)
guest_name_is_cosmetic :: proc(t:^testing.T) {
    for c in ([]struct {name,want:string}{
        {"  Alex\n\t  ","Alex"},{"\xff \x00","Guest"},{"   ","Guest"},
        {"  海\u202e島  ","海島"},
        {"abcdefghijklmnopqrstuvwxyz12345678","abcdefghijklmnopqrstuvwxyz123456"},
    }) {
        p:=guest_profile(c.name,0x4f2a)
        testing.expect_value(t,base.text_get(p.display_name[:]),c.want)
        testing.expect_value(t,string(p.discriminator[:]),"4F2A")
        testing.expect(t,p.is_guest && p.account_id=={})
    }
    w:=Open_Request{}
    input:=wire.Play_Join_Code{hub_key={0=1},token={0=2}}
    base.text_set(input.service[:],"localhost:9000")
    text_code:=wire.play_code_encode(input,context.temp_allocator)
    args:=[]string{"--match-join",text_code,"--play-service",
                   fmt.tprintf("localhost:9000#%s",hex_text(input.hub_key)),
                   "--guest-name"," Alex ","--account-identity","device.key"}
    taken:[8]bool
    launch:=host.Launch{arguments=args,taken=taken[:]}
    testing.expect(t,online_flags(&w,&launch) && host.launch_untaken(&launch)=="")
    code,ok:=join_read(&w)
    testing.expect(t,ok && code==input && base.text_get(w.account_identity[:])=="device.key")
    base.text_set(w.play_service[:],fmt.tprintf("127.0.0.1:7351#%s",hex_text(input.hub_key)))
    alias,accepted:=join_read(&w)
    testing.expect(t,accepted && base.text_get(alias.service[:])=="127.0.0.1:7351" &&
                     alias.token==input.token && alias.hub_key==input.hub_key)
    input.hub_key[0]+=1
    base.text_set(w.match_join[:],wire.play_code_encode(input,context.temp_allocator))
    _,mismatch:=join_read(&w)
    testing.expect(t,!mismatch)
    s:=Net_Session{wanted=w}
    text:=reason_text(&s,.Connect_Timeout)
    testing.expect(t,len(text)<200 && strings.contains(text,"NAT") &&
                   strings.contains(text,"dedicated server") && !strings.contains(text,text_code))
}

@(private="file")
test_sign :: proc(key:^ed25519.Private_Key,t:wire.Match_Ticket) -> wire.Match_Ticket {
    out:=t
    payload:=wire.ticket_payload(t)
    ed25519.sign(key,payload[:],out.signature[:])
    return out
}

@(test)
ticket_requires_live_epoch_proof_and_policy :: proc(t:^testing.T) {
    m:=Online_Match{match_id={0=1},game_id={0=2},release_id={0=3},epoch=1,
                    host_key={0=4},expires_at=time.time_to_unix(time.now())+60}
    seed:=transport.Key{0=5}
    key:ed25519.Private_Key
    if !testing.expect(t,ed25519.private_key_set_bytes(&key,seed[:])) {return}
    defer ed25519.private_key_clear(&key)
    ed25519.private_key_public_bytes(&key,m.hub_key[:])
    s:=Net_Session{mode=.Server,online=&m}
    guest:=wire.Match_Ticket{version=1,ticket_id={0=6},match_id=m.match_id,game_id=m.game_id,
        release_id=m.release_id,host_key=m.host_key,guest_session_key={0=7},epoch=1,
        expires_at=i64le(m.expires_at),is_guest=1}
    claim:=wire.ticket_bytes(test_sign(&key,guest))
    peer:=guest.guest_session_key
    testing.expect(t,!join_allowed(&s,false))
    testing.expect(t,match_authorize(&s,{0=8},claim[:]).verdict==.Refuse)
    host_joining_set(&s,false)
    testing.expect(t,match_authorize(&s,peer,claim[:]).verdict==.Refuse)
    host_joining_set(&s,true)
    host_guests_allowed_set(&s,false)
    testing.expect(t,match_authorize(&s,peer,claim[:]).verdict==.Refuse)
    account:=guest
    account.ticket_id,account.is_guest,account.account_id={0=8},0,{0=9}
    signed:=wire.ticket_bytes(test_sign(&key,account))
    testing.expect(t,match_authorize(&s,peer,signed[:]).class==.Member)
    testing.expect(t,match_authorize(&s,peer,signed[:]).verdict==.Refuse)
    host_guests_allowed_set(&s,true)
    testing.expect(t,host_revoke_invite(&s) && m.epoch==2)
    m.revoked=false
    testing.expect(t,match_authorize(&s,peer,claim[:]).verdict==.Refuse)
}

// The Play service of one match, as an endpoint of its own thread.
@(private="file")
Play_Stub :: struct {
    udp:transport.Udp,
    endpoint:transport.Endpoint,
    asks:map[transport.Connection]transport.Key, // Ed25519 key of who is connected; of an end of the match, none
    private:ed25519.Private_Key,
    hub,account:transport.Key,
    lease:wire.Play_Lease,
    admitted:[4]transport.Key,
    announced,renewed,claims,missing:int,
    revoked,closed,stop,expire,refused:bool,
    outage,down:bool,
    invited:wire.Play_Invite, // the last one taken
    asked:int,                // for friends, and answered
    unfriendly:bool,          // it fails what is asked of friends
}

@(private="file")
stub_admits :: proc(data:rawptr,peer:transport.Key,claim:[]u8) -> (allowed:bool,code:u32) {
    f:=(^Play_Stub)(data)
    if sync.atomic_load(&f.down) {return}
    if string(claim)==wire.PLAY_MATCH {return peer==f.lease.host_dh || slice.contains(f.admitted[:],peer),0}
    _,rest,signed:=transport.identity_verify(claim,peer,wire.PLAY_PROTOCOL)
    return signed && len(rest)==0,0
}

@(private="file")
stub_run :: proc(f:^Play_Stub) {
    start:=time.tick_now()
    for !sync.atomic_load(&f.stop) {
        for event in transport.endpoint_update(&f.endpoint,time.duration_seconds(time.tick_since(start))) {
            c:=event.connection
            #partial switch event.kind {
            case .Connected: f.asks[c],_,_=transport.identity_verify(event.data,event.peer,wire.PLAY_PROTOCOL)
            case .Disconnected:
                delete_key(&f.asks,c)
                transport.endpoint_abort(&f.endpoint,c)
            case .Opened,.Stream:
                buffer:[wire.PLAY_FRAME_BYTES]u8
                data,whole,_,_:=transport.stream_read_message(&f.endpoint,event.stream,buffer[:])
                frame:wire.Play_Frame
                if !whole || !wire.play_decode(&frame,false,data) || !stub_play(f,&frame,f.asks[c]) {continue}
                transport.stream_send_message(&f.endpoint,event.stream,wire.play_encode(&frame,true,&buffer))
            }
        }
        if sync.atomic_load(&f.down) {
            for c in f.asks {transport.endpoint_abort(&f.endpoint,c)}
            clear(&f.asks)
        }
        transport.udp_wait(&f.udp,min(transport.endpoint_due(&f.endpoint),1))
    }
}

// The answer to a request of the holder of a key, in place of it. False: it gets none.
@(private="file")
stub_play :: proc(f:^Play_Stub,q:^wire.Play_Frame,asker:transport.Key) -> bool {
    expires:=i64le(time.to_unix_seconds(time.now())+90)
    l:=&f.lease
    switch q.msg {
    case .Inspect: return false
    case .Announce,.Renew,.Close:
        if !wire.play_lease_verify(q.msg,&q.lease) || asker!=q.lease.host_key && asker!=f.account ||
           q.lease.match_id==l.match_id && q.lease.seq<=l.seq {return false}
        q.leased.expires_at=expires
        #partial switch q.msg {
        case .Announce:
            q.leased.invite_token={0=5}
            l^=q.lease
            f.announced+=1
        case .Renew:
            if sync.atomic_load(&f.expire) {q.status=.Expired}
            else {l^=q.lease}
            sync.atomic_add(&f.renewed,1)
        case .Close:
            if f.outage && q.lease.revoke!=0 {
                q.status=.Missing
                sync.atomic_add(&f.missing,1)
            } else if q.lease.revoke!=0 {f.revoked=true;q.status=.Gone}
            else {f.closed=true}
        }
    case .Join:
        if q.join.invite_token!=(transport.Key{0=5}) {return false}
        guest:=asker!=f.account
        if guest && l.guests_allowed==0 {
            q.status=.Unauthorized
            f.refused=true
            return true
        }
        ticket:=wire.Match_Ticket{version=1,ticket_id={0=u8(f.claims+1)},match_id=l.match_id,
            game_id=l.game_id,release_id=l.release_id,host_key=l.host_key,
            guest_session_key=q.join.guest_dh,epoch=l.epoch,expires_at=expires,is_guest=u8(guest)}
        if !guest {ticket.account_id={0=9}}
        q.admission={test_sign(&f.private,ticket),l.host_dh}
        f.admitted[f.claims]=q.join.guest_dh
        f.claims+=1
    case .Friends,.Invite:
        if sync.atomic_load(&f.unfriendly) {q.status=.Failed;return true}
        if asker!=f.account {q.status=.Unauthorized;return true}
        if q.msg==.Invite {
            if q.invite.match_id!=l.match_id || q.invite.user_id!={0=7} {q.status=.Unauthorized;return true}
            f.invited=q.invite
            return true
        }
        f.asked+=1
        q.friends.online=1
        q.friends.list[0].user_id={0=7}
        base.text_set(q.friends.list[0].handle[:],"bob")
    }
    return true
}

// Starts it on loopback, with the key of an account in a file at path.
@(private="file")
stub_open :: proc(t:^testing.T,f:^Play_Stub) -> (path:string,worker:^thread.Thread) {
    if !testing.expect(t,transport.udp_open(&f.udp,transport.address_ip4(127,0,0,1,0))) {return}
    if !testing.expect(t,ed25519.private_key_generate(&f.private)) {return}
    ed25519.private_key_public_bytes(&f.private,f.hub[:])
    hub_seed:transport.Key
    ed25519.private_key_bytes(&f.private,hub_seed[:])
    seed:=transport.Key{0=42}
    account:ed25519.Private_Key
    if !testing.expect(t,ed25519.private_key_set_bytes(&account,seed[:])) {return}
    defer ed25519.private_key_clear(&account)
    ed25519.private_key_public_bytes(&account,f.account[:])
    path=fmt.tprintf("bin/play-test-%d.key",f.udp.address.port)
    if !testing.expect(t,os.write_entire_file(path,seed[:])==nil) {return}
    if !testing.expect(t,transport.endpoint_init(&f.endpoint,{
        transport=transport.udp_transport(&f.udp),protocol=wire.PLAY_PROTOCOL,identity=transport.identity_pair(hub_seed),
        authorize={f,stub_admits},coordinator=true,max_connections=16,max_streams=1,stream_bytes=4<<10,
    })) {return}
    return path,thread.create_and_start_with_poly_data(f,stub_run)
}

@(private="file")
stub_close :: proc(f:^Play_Stub,path:string,worker:^thread.Thread) {
    if worker!=nil {
        sync.atomic_store(&f.stop,true)
        transport.udp_wake(&f.udp)
        thread.join(worker)
        thread.destroy(worker)
    }
    if path!="" {os.remove(path)}
    if len(f.endpoint.slots)>0 {transport.endpoint_destroy(&f.endpoint)}
    delete(f.asks)
    ed25519.private_key_clear(&f.private)
    transport.udp_close(&f.udp)
}

// Until the service answered what a session asked it.
@(private="file")
play_drain :: proc(s:^Net_Session) -> bool {
    start:=time.tick_now()
    for time.tick_since(start)<4*time.Second {
        online_poll(s)
        if s.online==nil {return false}
        if !s.online.pending {return true}
        thread.yield()
    }
    return false
}

@(test)
paste_join_meet_admit_revoke_and_kick :: proc(t:^testing.T) {
    play_loopback(t,false)
}

@(test)
hub_outage_keeps_guest_connected :: proc(t:^testing.T) {
    play_loopback(t,true)
}

@(private="file")
play_loopback :: proc(t:^testing.T,outage:bool) {
    f:=new(Play_Stub)
    defer free(f)
    f.outage=outage
    path,worker:=stub_open(t,f)
    address:=f.udp.address
    if worker==nil {stub_close(f,path,worker);return}
    defer {
        stub_close(f,path,worker)
        testing.expect_value(t,f.announced,3)
        testing.expect(t,f.closed)
        if outage {testing.expect(t,f.claims==1 && f.missing==1)}
        else {testing.expect(t,f.claims==2 && f.refused && f.revoked)}
    }
    info,ok:=net_test_info(t)
    if !ok {return}
    defer test_info_destroy(&info)
    sessions:=new([3]Net_Session)
    defer free(sessions)
    server:=&sessions[0]
    worlds:=new([3]Net_Test_World)
    defer free(worlds)
    initialized:=0
    defer for &s,i in sessions[:initialized] {
        net_session_free(&s)
        core.world_destroy(&info,.World,&worlds[i])
    }
    app:=host.App{info=&info,allocator=context.allocator,tick_dt=1.0/60}
    for &s,i in sessions {
        world:=&worlds[i]
        if !testing.expect(t,net_test_init(world,&info)) {return}
        initialized+=1
        s.mode,s.info,s.allocator,s.opened=i==0?.Server:.Client,&info,context.allocator,true
        s.desc=settings_resolve({max_clients=4,max_objects=16},app.tick_dt)
        if i==0 {
            s.invite_lan=true
            s.wanted={server=true,host_online=true,game_id={0=2},release_id={0=3}}
            base.text_set(s.wanted.play_service[:],
                          fmt.tprintf("127.0.0.1:%d#%s",address.port,hex_text(f.hub)))
        } else {
            base.text_set(s.wanted.match_join[:],join_code(core.ref(server)))
            if i==2 {base.text_set(s.wanted.account_identity[:],path)}
        }
        err,_:=session_open(&s,core.world_ref(world,&info),&app,0)
        if !testing.expect_value(t,err,Open_Error.None) {return}
        testing.expect(t,s.online.pending && join_code(core.ref(&s))=="")
        if !testing.expect(t,play_drain(&s)) {return}
        if i==0 {
            testing.expect(t,join_code(core.ref(server))!="")
            testing.expect(t,s.online.next_renew>29 && s.online.next_renew<=30)
            s.now=29
            testing.expect(t,play_drain(&s) && sync.atomic_load(&f.renewed)==0)
            s.now=30
            testing.expect(t,play_drain(&s) && sync.atomic_load(&f.renewed)==1)
            continue
        }
        testing.expect(t,s.online.joined)
        Stage :: enum {Meet,Down,Up,Kicked}
        stage:Stage
        connection:Connection
        connected,ended:=false,false
        started:=time.tick_now()
        last,since:=started,0.0
        for !ended || server.connections>0 {
            if !testing.expectf(t,time.tick_since(started)<10*time.Second,"guest %d stands at %v",i,stage) {return}
            time.sleep(time.Millisecond)
            passed:=time.duration_seconds(time.tick_lap_time(&last))
            since+=passed
            for end in ([2]^Net_Session{server,&s}) {
                end.now+=passed
                wire.host_update(&end.host,end.now)
            }
            commands:=wire.host_poll(&server.host)
            for c in commands {
                if c.kind==.Connected {
                    connection=c.connection
                    ticket,decoded:=wire.ticket_from_bytes(c.data)
                    testing.expect(t,decoded && ticket.is_guest==u8(i==1))
                }
            }
            server_commands(server,core.world_ref(&worlds[0],&info),nil,commands,&worlds[0].remote)
            for c in wire.host_poll(&s.host) {
                if c.kind==.Connected {connected=true}
                if c.kind==.Disconnected {
                    testing.expect(t,stage==.Kicked && c.reason==.Kicked)
                    ended=true
                }
            }
            switch stage {
            case .Meet:
                if !connected || connection==0 {continue}
                testing.expect_value(t,server.connections,1)
                if !outage {stage=.Up;continue}
                port:=server.udp.address.port
                if !testing.expect(t,host_revoke_invite(server) && play_drain(server) &&
                                   server.online.closed) {return}
                testing.expect(t,sync.atomic_load(&f.missing)==1)
                sync.atomic_store(&f.down,true)
                transport.udp_wake(&f.udp)
                if !testing.expect(t,host_invite_create(server) && play_drain(server)) {return}
                testing.expect(t,server.online.closed && server.online.invite_status==.Failed &&
                               join_code(core.ref(server))=="")
                testing.expect(t,server.status==.Connected && server.host_ready &&
                               server.udp.open && server.udp.address.port==port)
                stage,since=.Down,0
            case .Down:
                if since<0.2 {continue}
                testing.expect(t,server.connections==1 && !wire.host_stats(&server.host).coordinated)
                sync.atomic_store(&f.down,false)
                if !testing.expect(t,host_invite_create(server) && play_drain(server) &&
                                   server.online.invite_status==.Ok &&
                                   join_code(core.ref(server))!="") {return}
                stage=.Up
            case .Up:
                menu:Match_Menu
                launch:Match_Launch
                app:host.App
                inputs:=core.ref(&worlds[0].remote)
                match_menu_step(&app,&menu,&launch,server,inputs,{})
                if !testing.expect(t,menu.peer_count==1 && menu.players==2 &&
                                   menu.peers[0].connection==connection) {return}
                menu.peers[0].kick=true
                match_menu_step(&app,&menu,&launch,server,inputs,{})
                testing.expect(t,!menu.peers[0].kick)
                stage=.Kicked
            case .Kicked:
            }
        }
        if outage {
            close(server)
            reopened,_:=session_open(server,core.world_ref(&worlds[0],&info),&app,0)
            testing.expect(t,reopened==.None && server.retiring==nil && play_drain(server) &&
                           join_code(core.ref(server))!="")
            return
        }
        if i==1 {
            host_guests_allowed_set(server,false)
            testing.expect(t,play_drain(server))
            guest:=new(wire.Play_Client)
            defer free(guest)
            if !testing.expect(t,wire.play_open(guest,address,f.hub,{0=7})) {return}
            defer wire.play_close(guest)
            ask:=wire.Play_Frame{msg=.Join,join={{0=5},{0=7}}}
            testing.expect(t,wire.play_ask(guest,&ask) && ask.status==.Unauthorized)
        }
    }
    old:=server.online.match_id
    testing.expect(t,host_revoke_invite(server) && join_code(core.ref(server))=="")
    if !testing.expect(t,play_drain(server) && server.online.closed &&
                         host_invite_create(server) && play_drain(server)) {return}
    testing.expect(t,server.online.match_id!=old && server.online.epoch==2)
    sync.atomic_store(&f.expire,true)
    server.now+=31
    if !testing.expect(t,play_drain(server) && server.online.closed &&
                         host_invite_create(server) && play_drain(server)) {return}
    testing.expect(t,server.online.epoch==3 && join_code(core.ref(server))!="")
    close(server)
    testing.expect(t,server.online==nil && server.status==.Offline)
}

// The account that hosts a match reads who of its friends is online and invites one to it; one without an
// account, a guest and who is in no match learn at once that they may not, and the lease goes on.
@(test)
a_host_reads_its_online_friends_and_invites_one :: proc(t:^testing.T) {
    f:=new(Play_Stub)
    defer free(f)
    path,worker:=stub_open(t,f)
    defer stub_close(f,path,worker)
    if worker==nil {return}
    info,ok:=net_test_info(t)
    if !ok {return}
    defer test_info_destroy(&info)
    s:=new(Net_Session)
    defer free(s)
    world:=new(Net_Test_World)
    defer free(world)
    if !testing.expect(t,net_test_init(world,&info)) {return}
    defer core.world_destroy(&info,.World,world)
    defer net_session_free(s)
    app:=host.App{info=&info,allocator=context.allocator,tick_dt=1.0/60}
    s.mode,s.info,s.allocator,s.opened,s.invite_lan=.Server,&info,context.allocator,true,true
    s.desc=settings_resolve({max_clients=4,max_objects=16},app.tick_dt)
    state_of :: proc(s:^Net_Session) -> Friends_State {
        friends,state,online:=friends_online(core.ref(s))
        return len(friends)==0 && online==0?state:.Ready
    }
    bob:=[16]u8{0=7}
    testing.expect(t,state_of(s)==.Offline && !friends_refresh(s) && !friend_invite(s,bob) && !friends_refresh(nil))
    // Without an account, and with one.
    for account in ([2]bool{false,true}) {
        s.wanted={server=true,host_online=true,game_id={0=2},release_id={0=3}}
        base.text_set(s.wanted.play_service[:],fmt.tprintf("127.0.0.1:%d#%s",f.udp.address.port,hex_text(f.hub)))
        if account {base.text_set(s.wanted.account_identity[:],path)}
        err,_:=session_open(s,core.world_ref(world,&info),&app,0)
        if !testing.expect_value(t,err,Open_Error.None) {return}
        if !account {
            testing.expect(t,state_of(s)==.Guest && !friends_refresh(s) && !friend_invite(s,bob))
            if !testing.expect(t,play_drain(s)) {return}
            testing.expect(t,state_of(s)==.Guest && !friend_invite(s,bob))
            close(s)
            continue
        }
        testing.expect(t,state_of(s)==.Idle && !friend_invite(s,bob),"no code is ready yet")
        testing.expect(t,friends_refresh(s) && state_of(s)==.Asking)
        if !testing.expect(t,play_drain(s) && join_code(core.ref(s))!="") {return}
        friends,state,online:=friends_online(core.ref(s))
        if !testing.expect(t,state==.Ready && online==1 && len(friends)==1) {return}
        testing.expect(t,friends[0].user_id==bob && base.text_get(friends[0].handle[:])=="bob")
        invite :: proc(t:^testing.T,s:^Net_Session,friend:[16]u8) -> Friends_State {
            if !testing.expect(t,friend_invite(s,friend)) {return .Offline}
            testing.expect(t,!friend_invite(s,friend),"one at a time")
            testing.expect(t,play_drain(s))
            who,state:=friend_invited(core.ref(s))
            testing.expect_value(t,who,friend)
            return state
        }
        testing.expect_value(t,invite(t,s,bob),Friends_State.Ready)
        testing.expect_value(t,f.invited,wire.Play_Invite{bob,s.online.match_id})
        testing.expect_value(t,invite(t,s,{0=8}),Friends_State.Failed)
        host_joining_set(s,false)
        testing.expect(t,!friend_invite(s,bob),"nobody may come")
        host_joining_set(s,true)
        // A failure empties the list and leaves the match as it was.
        sync.atomic_store(&f.unfriendly,true)
        testing.expect(t,friends_refresh(s) && play_drain(s) && state_of(s)==.Failed)
        testing.expect(t,match_invite(s)==.Ready && s.online.lease_until>s.now)
        testing.expect(t,friends_refresh(s) && host_revoke_invite(s) && state_of(s)==.Offline)
        if !testing.expect(t,play_drain(s) && s.online.closed && host_invite_create(s) && play_drain(s)) {return}
        testing.expect_value(t,state_of(s),Friends_State.Idle)
        testing.expect_value(t,f.asked,1)
        s.mode=.Client
        testing.expect(t,state_of(s)==.Not_Host && !friends_refresh(s) && !friend_invite(s,bob))
        s.mode=.Server
        close(s)
        testing.expect_value(t,state_of(s),Friends_State.Offline)
    }
}

@(test)
lease_renewal_ignores_hub_clock_skew :: proc(t:^testing.T) {
    m:Online_Match
    s:=Net_Session{mode=.Server,online=&m,now=10}
    for msg,i in ([2]wire.Play_Msg{.Announce,.Renew}) {
        job:=Play_Job{msg=msg,ok=true,lease={guests_allowed=1,joining_open=1}}
        job.result.leased.expires_at=i==0?1:max(i64le)
        testing.expect(t,play_apply(&s,&job) && !m.closed && m.next_renew==s.now+30 &&
                       m.lease_until==s.now+90)
        s.now+=30
    }
}

@(test)
installed_match_keeps_release_and_pin_across_worlds :: proc(t:^testing.T) {
    game:=[16]u8{0=1}
    release:=[16]u8{0=2}
    join:=wire.Play_Join_Code{hub_key={0=3},token={0=4}}
    base.text_set(join.service[:],"localhost:7351")
    pin:=fmt.tprintf("localhost:7351#%s",hex_text(join.hub_key))
    text:=fmt.tprintf("%s\r\n%s\r\n%s\r\n",hex_text(game),hex_text(release),pin)
    w,ok:=match_build(text)
    if !testing.expect(t,ok && w.game_id==game && w.release_id==release && !w.host_online) {
        return
    }
    for bad in ([]string{"",pin,fmt.tprintf("%s\n%s\n%s",hex_text(game),hex_text([16]u8{}),pin),
                         fmt.tprintf("%sbad",text),text[:len(text)-4]}) {
        _,accepted:=match_build(bad)
        testing.expect(t,!accepted)
    }
    launch:=Match_Launch{checked=true,available=true,build=w}
    menu:Match_Menu
    clipboard:[2048]u8
    window:=platform.Platform{headless=true,clipboard=clipboard[:]}
    app:=host.App{platform=&window}
    s:Net_Session
    match_configure(&launch,&app,&s)
    testing.expect(t,s.wanted==w && !s.interactive)
    menu.action=.Join_Clipboard
    platform.clipboard_set(&window,"invalid")
    match_menu_step(&app,&menu,&launch,&s,{},{})
    testing.expect(t,menu.state==.Offline && menu.action==.None && menu.notice[0]!=0 &&
                     !app.restart_player && !launch.pending)
    // Hosting opens the server on the world that plays: only the session starts again.
    s.opened,menu.action=true,.Create
    match_menu_step(&app,&menu,&launch,&s,{},{})
    testing.expect(t,launch.pending && !s.opened && !app.restart_player && menu.action==.None)
    menu.action=.Join_Clipboard
    match_menu_step(&app,&menu,&launch,&s,{},{})
    match_configure(&launch,&app,&s)
    testing.expect(t,s.wanted.host_online && !launch.pending && s.interactive && !app.restart_player)
    encoded:=wire.play_code_encode(join,context.temp_allocator)
    platform.clipboard_set(&window,fmt.tprintf(" %s ",encoded))
    menu.action=.Join_Clipboard
    match_menu_step(&app,&menu,&launch,&s,{},{})
    match_configure(&launch,&app,&s)
    code,valid:=join_read(&s.wanted)
    testing.expect(t,app.restart_player && s.interactive && valid && code==join &&
                     s.wanted.release_id==release && !launch.pending && launch.next=={})
    join.hub_key[0]+=1
    platform.clipboard_set(&window,wire.play_code_encode(join,context.temp_allocator))
    menu.action=.Join_Clipboard
    match_menu_step(&app,&menu,&launch,&s,{},{})
    testing.expect(t,!launch.pending && menu.notice[0]!=0)
    s.status=.Connected
    menu.action=.Leave
    match_menu_step(&app,&menu,&launch,&s,{},{})
    match_configure(&launch,&app,&s)
    testing.expect(t,s.wanted==w && !launch.pending)
}

@(test)
match_actions_follow_session_and_invite_state :: proc(t:^testing.T) {
    clipboard:[2048]u8
    window:=platform.Platform{headless=true,clipboard=clipboard[:]}
    app:=host.App{platform=&window}
    s:Net_Session
    m:Online_Match
    launch:Match_Launch
    menu:=Match_Menu{action=.Create}
    inputs:Remote_Inputs
    defer delete(inputs.entries)
    act :: proc(menu:^Match_Menu,launch:^Match_Launch,s:^Net_Session,app:^host.App,
                inputs:^Remote_Inputs,action:Match_Action) {
        menu.action=action
        match_menu_step(app,menu,launch,s,core.ref(inputs),{})
    }
    match_menu_step(&app,&menu,&launch,&s,{},{})
    testing.expect(t,menu.state==.Unavailable && menu.status[0]!=0 && !launch.pending &&
                     menu.action==.None)
    launch.available=true
    s.mode,s.status,s.online,s.connections=.Server,.Connected,&m,1
    append(&inputs.entries,Remote_Input{},Remote_Input{connection=Connection(base.handle_make(1,2)),
           profile=guest_profile("Taylor",0x1234)})
    act(&menu,&launch,&s,&app,&inputs,.Copy_Code)
    testing.expect(t,menu.auto_open && menu.state==.Hosting && menu.invite==.Creating &&
                     menu.notice[0]==0 && menu.peer_count==1 && menu.players==2)
    testing.expect(t,base.text_get(menu.peers[0].name[:])=="Taylor" &&
                     base.text_get(menu.peers[0].tag[:])=="1234")
    menu.auto_open=false
    inputs.entries[1].profile=guest_profile("New Name",0x1234)
    base.text_set(m.code[:],"test invite")
    act(&menu,&launch,&s,&app,&inputs,.Copy_Code)
    testing.expect_value(t,base.text_get(menu.peers[0].name[:]),"New Name")
    copied,ok:=platform.clipboard_get(&window)
    testing.expect(t,ok && copied=="test invite" && menu.invite==.Ready && !menu.auto_open)
    // The button itself says it was copied, for a while, and no other line shows.
    testing.expect(t,menu.copied==MATCH_COPIED_SECONDS && menu.notice[0]==0)
    for row in ([]struct {dt,left:f32}{{0.5,1.5},{1.25,0.25},{1,0},{1,0}}) {
        match_menu_step(&app,&menu,&launch,&s,core.ref(&inputs),{dt=row.dt})
        testing.expect_value(t,menu.copied,row.left)
    }
    app.platform=nil
    act(&menu,&launch,&s,&app,&inputs,.Copy_Code)
    testing.expect(t,menu.copied==0 && menu.notice[0]!=0,"a clipboard that takes nothing is said")
    app.platform=&window
    act(&menu,&launch,&s,&app,&inputs,.Copy_Code)
    testing.expect(t,menu.copied>0 && menu.notice[0]==0)
    act(&menu,&launch,&s,&app,&inputs,.Toggle_Joining)
    testing.expect(t,menu.joining_closed && s.joining_closed && menu.notice[0]==0)
    act(&menu,&launch,&s,&app,&inputs,.Copy_Code)
    testing.expect(t,menu.notice[0]==0)
    act(&menu,&launch,&s,&app,&inputs,.Toggle_Joining)
    testing.expect(t,!menu.joining_closed && !s.joining_closed)
    act(&menu,&launch,&s,&app,&inputs,.Revoke_Code)
    testing.expect(t,m.revoked && menu.invite==.Revoking && menu.copied==0)
    m.closed=true
    act(&menu,&launch,&s,&app,&inputs,.None)
    testing.expect(t,menu.invite==.Closed)
    act(&menu,&launch,&s,&app,&inputs,.New_Code)
    testing.expect(t,!m.revoked && !m.closed && menu.invite==.Creating)
    m.closed,m.invite_status=true,.Failed
    act(&menu,&launch,&s,&app,&inputs,.None)
    testing.expect(t,menu.invite==.Error &&
                     base.text_get(menu.status[:])==wire.play_problem(.Failed))
    s.mode,s.status=.Client,.Connecting
    act(&menu,&launch,&s,&app,&inputs,.New_Code)
    testing.expect(t,menu.state==.Connecting && menu.invite==.None && m.closed &&
                     menu.peer_count==0 && menu.peers[0]=={})
    s.status=.Connected
    act(&menu,&launch,&s,&app,&inputs,.Create)
    testing.expect(t,menu.state==.Connected && !launch.pending)
    s.status,s.reason_text=.Disconnected,"Connection lost"
    act(&menu,&launch,&s,&app,&inputs,.None)
    testing.expect(t,menu.state==.Disconnected && menu.auto_open &&
                     base.text_get(menu.status[:])==s.reason_text)
    menu.auto_open=false
    act(&menu,&launch,&s,&app,&inputs,.None)
    testing.expect(t,!menu.auto_open)
}

// The friends of the match menu: the rows of the last answer, each with how its invitation went. Two asked for at
// once go one after the other, and a list asked for again keeps what waits and lets who was invited be invited again.
@(test)
match_menu_invites_friends_one_after_the_other :: proc(t:^testing.T) {
    app:host.App
    s:=Net_Session{mode=.Server,status=.Connected}
    m:Online_Match
    s.online=&m
    launch:=Match_Launch{available=true}
    menu:Match_Menu
    step :: proc(menu:^Match_Menu,launch:^Match_Launch,app:^host.App,s:^Net_Session,action:=Match_Action.None) {
        menu.action=action
        match_menu_step(app,menu,launch,s,{},{})
    }
    answer :: proc(m:^Online_Match,ids:..u8) {
        list:=wire.Play_Friends{online=u16le(len(ids))}
        for id,i in ids {
            list.list[i].user_id[0]=id
            base.text_set(list.list[i].handle[:],fmt.tprintf("friend%d",id))
        }
        friends_apply(&m.friends,.Friends,.Ok,&list)
    }
    base.text_set(m.code[:],"code")
    step(&menu,&launch,&app,&s,.Refresh_Friends)
    testing.expect(t,menu.friends_state==.Guest && menu.friends_status[0]!=0 && menu.friend_count==0,"a guest reads why it has none")
    base.text_set(m.account_identity[:],"account")
    step(&menu,&launch,&app,&s)
    testing.expect(t,menu.friends_state==.Idle && m.friends.state==.Offline,"nothing is asked until the page is")
    step(&menu,&launch,&app,&s,.Refresh_Friends)
    testing.expect_value(t,menu.friends_state,Friends_State.Asking)
    answer(&m,1,2,3)
    step(&menu,&launch,&app,&s)
    if !testing.expect_value(t,menu.friend_count,3) {return}
    testing.expect_value(t,base.text_get(menu.friends[1].handle[:]),"friend2")
    menu.friends[0].invite,menu.friends[2].invite=true,true
    step(&menu,&launch,&app,&s)
    testing.expect(t,m.friends.invited[0]==1 && menu.friends[0].sent==.Asking && !menu.friends[0].invite && menu.friends[2].invite && menu.friends[1].sent==.Offline)
    friends_apply(&m.friends,.Invite,.Ok,nil)
    step(&menu,&launch,&app,&s)
    testing.expect(t,menu.friends[0].sent==.Ready,"the first was sent")
    step(&menu,&launch,&app,&s)
    testing.expect(t,m.friends.invited[0]==3 && menu.friends[2].sent==.Asking && !menu.friends[2].invite,"then the one that waited")
    friends_apply(&m.friends,.Invite,.Failed,nil)
    step(&menu,&launch,&app,&s)
    testing.expect(t,menu.friends[2].sent==.Failed && menu.friends[0].sent==.Ready)
    // Who left goes from the rows, and the rest keep how theirs went.
    menu.friends[0].sent=.Ready
    step(&menu,&launch,&app,&s,.Refresh_Friends)
    answer(&m,3,4)
    step(&menu,&launch,&app,&s)
    testing.expect(t,menu.friend_count==2 && menu.friends[0].sent==.Failed && menu.friends[1].sent==.Offline && menu.friends[2]=={})
    friends_apply(&m.friends,.Friends,.Failed,nil)
    step(&menu,&launch,&app,&s)
    testing.expect(t,menu.friends_state==.Failed && menu.friend_count==0 && menu.friends_status[0]!=0)
    answer(&m,3)
    host_joining_set(&s,false)
    step(&menu,&launch,&app,&s)
    testing.expect(t,menu.friends_state==.Offline && menu.friend_count==0,"nobody may come")
}

@(test)
creating_a_match_from_menu_ensures_a_listen_host_seat :: proc(t:^testing.T) {
    Case :: struct {initial,expected:int}
    for row in ([?]Case{{0,1},{2,2}}) {
        app:=host.App{launch={players=row.initial}}
        s:=Net_Session{opened=true}
        launch:=Match_Launch{available=true}
        menu:=Match_Menu{action=.Create}
        match_menu_step(&app,&menu,&launch,&s,{},{})
        testing.expect_value(t,app.launch.players,row.expected)
        testing.expect(t,launch.pending && launch.next.host_online && !s.opened && !app.restart_player)
    }
}
