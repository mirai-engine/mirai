package multiplayer

import "core:crypto/ed25519"
import "core:encoding/hex"
import "core:os"
import "core:fmt"
import "core:net"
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
    seed:=wire.Key{0=5}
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

@(private="file")
Play_Stub :: struct {
    listener:net.TCP_Socket,
    hub:wire.Key,
    private:ed25519.Private_Key,
    udp:wire.Udp,
    account:wire.Key,
    lease:wire.Play_Lease,
    pending:wire.Play_Guest,
    observed:wire.Address,
    announced,renewed,polled,claims:int,
    revoked,closed,stop,expire,refused:bool,
    busy,down:bool,
    busy_replies,missing,dropped:int,
}

@(private="file")
stub_play :: proc(f:^Play_Stub,socket:net.TCP_Socket) {
    c:wire.Play_Conn
    if !wire.play_accept(&c,socket,&f.private) {return}
    defer wire.play_close(&c)
    q:wire.Play_Frame
    if !wire.play_recv(&c,&q) {return}
    if sync.atomic_load(&f.down) {
        sync.atomic_add(&f.dropped,1)
        return
    }
    reply:=wire.Play_Frame{msg=q.msg,expires_at=i64le(time.to_unix_seconds(time.now())+90)}
    l:=&f.lease
    switch q.msg {
    case .Inspect: return
    case .Echo_Token:
        if f.busy {
            reply.status=.Busy
            f.busy_replies+=1
            wire.play_send(&c,&reply)
            return
        }
        reply.echo={token={0=7},port=u16le(f.udp.address.port)}
        if !wire.play_send(&c,&reply) {return}
        udp:=wire.udp_transport(&f.udp)
        buf:[wire.PACKET_BYTES]u8
        batch:=[1]wire.Datagram{{bytes=buf[:]}}
        udp.wait(udp.data,2)
        if udp.receive(udp.data,batch[:])!=1 {return}
        token,valid:=wire.play_echo_probe_read(batch[0].bytes)
        if !valid || token!=reply.echo.token {return}
        f.observed=batch[0].address
        data,ok:=wire.play_echo_reply(token,f.observed)
        if ok {
            batch[0].bytes=data[:]
            udp.send(udp.data,batch[:])
        }
        return
    case .Announce,.Renew,.Poll,.Close:
        if !wire.play_lease_verify(q.msg,&q.lease) || c.peer!=q.lease.host_key ||
           q.lease.match_id==l.match_id && q.lease.seq<=l.seq {return}
        switch q.msg {
        case .Announce:
            if q.lease.route_count==0 || !f.busy && q.lease.routes[0]!=f.observed {return}
            reply.invite_token={0=5}
            l^=q.lease
            sync.atomic_add(&f.announced,1)
        case .Renew:
            if sync.atomic_load(&f.expire) {reply.status=.Expired}
            else {l^=q.lease}
            sync.atomic_add(&f.renewed,1)
        case .Poll:
            if f.pending.guest_key!={} {
                reply.poll.count=1
                reply.poll.pending_guests[0]=f.pending
                f.pending={}
            }
            sync.atomic_add(&f.polled,1)
        case .Close:
            if f.busy && q.lease.revoke!=0 {
                reply.status=.Missing
                sync.atomic_add(&f.missing,1)
            } else if q.lease.revoke!=0 {f.revoked=true;reply.status=.Gone}
            else {f.closed=true}
        case .Join,.Echo_Token,.Inspect: return
        }
    case .Join:
        j:=&q.join
        if j.invite_token!=(wire.Key{0=5}) || j.guest_routes.route_count==0 ||
           !f.busy && j.guest_routes.routes[0]!=f.observed {return}
        guest:=c.peer!=f.account
        if guest && l.guests_allowed==0 {
            reply.status=.Unauthorized
            f.refused=true
        } else {
            f.claims+=1
            ticket:=wire.Match_Ticket{version=1,ticket_id={0=u8(f.claims)},match_id=l.match_id,
                game_id=l.game_id,release_id=l.release_id,host_key=l.host_key,
                guest_session_key=j.guest_dh,epoch=l.epoch,expires_at=reply.expires_at,
                is_guest=u8(guest)}
            if !guest {ticket.account_id={0=9}}
            reply.admission={test_sign(&f.private,ticket),l.host_dh,{l.route_count,l.routes}}
            f.pending={j.guest_dh,j.guest_routes}
        }
    }
    wire.play_send(&c,&reply)
}

@(private="file")
saw_punch :: proc(u:^wire.Udp,port:u16) -> bool {
    transport:=wire.udp_transport(u)
    buf:[wire.PACKET_BYTES]u8
    batch:=[1]wire.Datagram{{bytes=buf[:]}}
    // Several advertised routes can deliver the same marker locally. A
    // previous guest's packet may still precede this guest's on the socket.
    start:=time.tick_now()
    for {
        left:=time.Second-time.tick_since(start)
        if left<=0 {return false}
        transport.wait(transport.data,time.duration_seconds(left))
        batch[0].bytes=buf[:]
        if transport.receive(transport.data,batch[:])==1 && batch[0].address.port==port &&
           len(batch[0].bytes)==1 && batch[0].bytes[0]==0 {return true}
    }
}

@(private="file")
play_drain :: proc(s:^Net_Session) -> bool {
    start:=time.tick_now()
    for time.tick_since(start)<4*time.Second {
        online_poll(s)
        if s.online==nil {return false}
        if !s.online.pending && !s.online.probing {return true}
        if s.online.probing {wire.host_update(&s.host,s.now)}
        thread.yield()
    }
    return false
}

@(test)
paste_join_punch_admit_revoke_and_kick :: proc(t:^testing.T) {
    play_loopback(t,false)
}

@(test)
busy_echo_and_hub_outage_keep_guest_connected :: proc(t:^testing.T) {
    play_loopback(t,true)
}

@(private="file")
play_loopback :: proc(t:^testing.T,busy:bool) {
    listener,e:=net.listen_tcp({net.IP4_Loopback,0})
    if !testing.expect(t,e==nil) {return}
    defer net.close(listener)
    ep,_:=net.bound_endpoint(listener)
    f:=Play_Stub{listener=listener,busy=busy}
    if !testing.expect(t,wire.udp_open(&f.udp,wire.address_loopback(0))) {return}
    defer wire.udp_close(&f.udp)
    if !testing.expect(t,ed25519.private_key_generate(&f.private)) {return}
    defer ed25519.private_key_clear(&f.private)
    ed25519.private_key_public_bytes(&f.private,f.hub[:])
    seed:=wire.Key{0=42}
    account:ed25519.Private_Key
    if !testing.expect(t,ed25519.private_key_set_bytes(&account,seed[:])) {return}
    defer ed25519.private_key_clear(&account)
    ed25519.private_key_public_bytes(&account,f.account[:])
    path:=fmt.tprintf("bin/play-test-%d.key",ep.port)
    if !testing.expect(t,os.write_entire_file(path,seed[:])==nil) {return}
    defer os.remove(path)
    worker:=thread.create_and_start_with_poly_data(&f,proc(f:^Play_Stub) {
        for {
            socket,_,err:=net.accept_tcp(f.listener)
            if err!=nil {return}
            if sync.atomic_load(&f.stop) {net.close(socket);return}
            stub_play(f,socket)
        }
    })
    defer {
        sync.atomic_store(&f.stop,true)
        if wake,err:=net.dial_tcp(ep);err==nil {net.close(wake)}
        thread.join(worker)
        thread.destroy(worker)
        if busy {
            testing.expect(t,f.busy_replies==4 && f.announced==3 && f.claims==1 &&
                           f.missing==1 && f.closed)
        } else {
            testing.expect(t,f.announced==3 && f.claims==2 && f.refused && f.revoked && f.closed)
        }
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
                          fmt.tprintf("127.0.0.1:%d#%s",ep.port,hex_text(f.hub)))
        } else {
            base.text_set(s.wanted.match_join[:],join_code(core.ref(server)))
            if i==2 {base.text_set(s.wanted.account_identity[:],path)}
        }
        err,_:=session_open(&s,core.world_ref(world,&info),&app,0)
        if !testing.expect_value(t,err,Open_Error.None) {return}
        testing.expect(t,s.online.pending && join_code(core.ref(&s))=="")
        if !testing.expect(t,play_drain(&s)) {return}
        if busy {testing.expect(t,s.online.probed && s.online.observed=={})}
        else {testing.expect(t,s.online.observed==wire.address_loopback(int(s.udp.address.port)))}
        if i==0 {
            testing.expect(t,join_code(core.ref(server))!="")
            testing.expect(t,s.online.next_renew>29 && s.online.next_renew<=30)
            s.now=1.49
            testing.expect(t,play_drain(&s) && sync.atomic_load(&f.polled)==0)
            s.now=1.5
            testing.expect(t,play_drain(&s) && sync.atomic_load(&f.polled)==1 &&
                           sync.atomic_load(&f.renewed)==0)
            s.now=30
            testing.expect(t,play_drain(&s) && sync.atomic_load(&f.renewed)==1)
            continue
        }
        testing.expect(t,saw_punch(&server.udp,s.udp.address.port))
        server.now+=1.5
        testing.expect(t,play_drain(server) && saw_punch(&s.udp,server.udp.address.port))
        connection:Connection
        connected,kicked:=false,false
        for tick in 0..<40 {
            if busy && tick==15 {
                if !testing.expect(t,connected && connection!=0 && server.connections==1) {return}
                port:=server.udp.address.port
                if !testing.expect(t,host_revoke_invite(server) && play_drain(server) &&
                                   server.online.closed) {return}
                server.now+=2
                testing.expect(t,play_drain(server) && sync.atomic_load(&f.missing)==1)
                sync.atomic_store(&f.down,true)
                if !testing.expect(t,host_invite_create(server) && play_drain(server)) {return}
                testing.expect(t,sync.atomic_load(&f.dropped)==2 && server.online.closed &&
                               server.online.invite_status==.Failed &&
                               join_code(core.ref(server))=="")
                testing.expect(t,server.status==.Connected && server.host_ready &&
                               server.udp.open && server.udp.address.port==port &&
                               server.connections==1)
                sync.atomic_store(&f.down,false)
                if !testing.expect(t,host_invite_create(server) && play_drain(server) &&
                                   server.online.invite_status==.Ok &&
                                   join_code(core.ref(server))!="") {return}
            }
            if tick==20 {
                menu:Match_Menu
                launch:Match_Launch
                app:host.App
                inputs:=core.ref(&worlds[0].remote)
                match_menu_step(&app,&menu,&launch,server,inputs)
                if !testing.expect(t,menu.peer_count==1 && menu.players==2 &&
                                   menu.peers[0].connection==connection) {return}
                menu.peers[0].kick=true
                match_menu_step(&app,&menu,&launch,server,inputs)
                testing.expect(t,!menu.peers[0].kick)
            }
            wire.host_update(&s.host,f64(tick)/60)
            server.now+=1.0/60
            wire.host_update(&server.host,server.now)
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
                    testing.expect(t,tick>=20 && c.reason==.Kicked)
                    kicked=true
                }
            }
        }
        testing.expect(t,kicked && server.connections==0)
        if busy {
            close(server)
            reopened,_:=session_open(server,core.world_ref(&worlds[0],&info),&app,0)
            testing.expect(t,reopened==.None && server.retiring==nil && play_drain(server) &&
                           join_code(core.ref(server))!="")
            return
        }
        if i==1 {
            host_guests_allowed_set(server,false)
            testing.expect(t,play_drain(server))
            guest:wire.Play_Conn
            addr:=wire.address_from_endpoint(ep)
            if !testing.expect(t,wire.play_dial(&guest,addr,f.hub)) {return}
            defer wire.play_close(&guest)
            req:=wire.Play_Frame{msg=.Join,join={invite_token={0=5},guest_dh={0=7},
                guest_routes={route_count=1,routes={0=s.online.observed}}}}
            testing.expect(t,wire.play_send(&guest,&req) && wire.play_recv(&guest,&req) &&
                           req.status==.Unauthorized)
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

@(test)
lease_renewal_ignores_hub_clock_skew :: proc(t:^testing.T) {
    m:Online_Match
    s:=Net_Session{mode=.Server,online=&m,now=10}
    for msg,i in ([2]wire.Play_Msg{.Announce,.Renew}) {
        job:=Play_Job{msg=msg,ok=true,lease={guests_allowed=1,joining_open=1}}
        job.result.expires_at=i==0?1:max(i64le)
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
    match_menu_step(&app,&menu,&launch,&s,{})
    testing.expect(t,menu.state==.Offline && menu.action==.None && menu.notice[0]!=0 &&
                     !app.restart_player && !launch.pending)
    menu.action=.Create
    match_menu_step(&app,&menu,&launch,&s,{})
    testing.expect(t,launch.pending && app.restart_player && menu.action==.None)
    menu.action=.Join_Clipboard
    match_menu_step(&app,&menu,&launch,&s,{})
    match_configure(&launch,&app,&s)
    testing.expect(t,s.wanted.host_online && !launch.pending && s.interactive)
    encoded:=wire.play_code_encode(join,context.temp_allocator)
    platform.clipboard_set(&window,fmt.tprintf(" %s ",encoded))
    menu.action=.Join_Clipboard
    match_menu_step(&app,&menu,&launch,&s,{})
    match_configure(&launch,&app,&s)
    code,valid:=join_read(&s.wanted)
    testing.expect(t,app.restart_player && s.interactive && valid && code==join &&
                     s.wanted.release_id==release && !launch.pending && launch.next=={})
    join.hub_key[0]+=1
    platform.clipboard_set(&window,wire.play_code_encode(join,context.temp_allocator))
    menu.action=.Join_Clipboard
    match_menu_step(&app,&menu,&launch,&s,{})
    testing.expect(t,!launch.pending && menu.notice[0]!=0)
    s.status=.Connected
    menu.action=.Leave
    match_menu_step(&app,&menu,&launch,&s,{})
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
        match_menu_step(app,menu,launch,s,core.ref(inputs))
    }
    match_menu_step(&app,&menu,&launch,&s,{})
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
    act(&menu,&launch,&s,&app,&inputs,.Toggle_Joining)
    testing.expect(t,menu.joining_closed && s.joining_closed && menu.notice[0]==0)
    act(&menu,&launch,&s,&app,&inputs,.Copy_Code)
    testing.expect(t,menu.notice[0]==0)
    act(&menu,&launch,&s,&app,&inputs,.Toggle_Joining)
    testing.expect(t,!menu.joining_closed && !s.joining_closed)
    act(&menu,&launch,&s,&app,&inputs,.Revoke_Code)
    testing.expect(t,m.revoked && menu.invite==.Revoking)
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

@(test)
creating_a_match_from_menu_ensures_a_listen_host_seat :: proc(t:^testing.T) {
    Case :: struct {initial,expected:int}
    for row in ([?]Case{{0,1},{2,2}}) {
        app:=host.App{launch={players=row.initial}}
        s:Net_Session
        launch:=Match_Launch{available=true}
        menu:=Match_Menu{action=.Create}
        match_menu_step(&app,&menu,&launch,&s,{})
        testing.expect_value(t,app.launch.players,row.expected)
        testing.expect(t,launch.pending && launch.next.host_online && app.restart_player)
    }
}
