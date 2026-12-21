package hub

import "core:crypto/ed25519"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:store"

@(private)
play_call :: proc(t:^testing.T,c:^wire.Play_Conn,request:wire.Play_Frame,
                  want:=wire.Play_Status.Ok,loc:=#caller_location) -> (reply:wire.Play_Frame) {
    f:=request
    if !testing.expect(t,wire.play_send(c,&f) && wire.play_recv(c,&reply),loc=loc) {return}
    testing.expect_value(t,reply.msg,f.msg,loc)
    testing.expect_value(t,reply.status,want,loc)
    return
}

@(test)
play_noise_landing_and_admission :: proc(t:^testing.T) {
    sv:Server
    if !rig_start(t,&sv,base.test_folder(t,"play-noise"),
                  {play_port=-1,http_addr="127.0.0.1:0",release_open=true}) {return}
    defer server_stop(&sv)
    owner,member:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&owner,rig_name(&sv)),kai.Error.None) {
        return
    }
    defer remote.session_close(&owner)
    if !testing.expect_value(t,remote.session_open_guest(&member,rig_name(&sv)),kai.Error.None) {
        return
    }
    defer remote.session_close(&member)
    _,ae:=remote.account_register(&owner,"alice","Alice","Desktop")
    bob,be:=remote.account_register(&member,"bob","Bob","Laptop")
    if !testing.expect(t,ae==.None && be==.None) {return}
    bytes:=transmute([]u8)string("game")
    digest:=store.address_of_bytes(bytes)
    m:=kai.Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Public,artifact_count=1}
    m.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=digest,revision=digest,tree=digest}
    testing.expect_value(t,kai.release_manifest_sign(&m,&owner.identity),kai.Error.None)
    if !testing.expect_value(t,remote.release_publish(&owner,&m,{bytes}),kai.Error.None) {return}

    linux:=m.release_id
    if !release_add_windows(t,&sv,&owner,&m) {return}
    account,signing:ed25519.Private_Key
    defer ed25519.private_key_clear(&account)
    defer ed25519.private_key_clear(&signing)
    if !testing.expect(t,ed25519.private_key_set_bytes(&account,owner.identity.seed[:]) &&
                         ed25519.private_key_generate(&signing)) {return}
    hub:=wire.Key(sv.identity.key)
    host:wire.Play_Conn
    if !testing.expect(t,wire.play_dial(&host,wire.address_loopback(sv.play.port),hub,&account)) {
        return
    }
    defer wire.play_close(&host)
    socket,se:=net.make_bound_udp_socket(net.IP4_Loopback,0)
    if !testing.expect(t,se==nil) {return}
    defer net.close(socket)
    net.set_option(socket,.Receive_Timeout,time.Second)
    local,le:=net.bound_endpoint(socket)
    echo:=play_call(t,&host,{msg=.Echo_Token}).echo
    if !testing.expect(t,le==nil && int(echo.port)==sv.port && echo.token!={}) {return}
    probe:=wire.play_echo_probe(echo.token)
    net.send_udp(socket,probe[:],{net.IP4_Loopback,int(echo.port)})
    buf:[64]u8
    n,from,re:=net.recv_udp(socket,buf[:])
    if !testing.expect(t,re==nil && n==len(probe) && from.port==sv.port) {return}
    seen,valid:=wire.play_echo_reply_read(buf[:n],echo.token)
    if !testing.expect(t,valid && seen==wire.address_from_endpoint(local)) {return}

    l:=wire.Play_Lease{match_id={0=3},game_id=([16]u8)(m.game_id),
        release_id=([16]u8)(m.release_id),host_dh={0=4},epoch=1,max_players=4,
        current_players=1,guests_allowed=1,joining_open=1,route_count=wire.ROUTE_CAPACITY}
    ed25519.private_key_public_bytes(&signing,l.host_key[:])
    l.routes[0]=seen
    for i in 1..<len(l.routes) {l.routes[i]=wire.address_loopback6(9000+i)}
    signed :: proc(t:^testing.T,l:^wire.Play_Lease,k:^ed25519.Private_Key,
                   msg:wire.Play_Msg) -> wire.Play_Frame {
        l.seq+=1
        testing.expect(t,wire.play_lease_sign(msg,l,k))
        return {msg=msg,lease=l^}
    }
    announce:=signed(t,&l,&signing,.Announce)
    announced:=play_call(t,&host,announce)
    play_call(t,&host,announce,.Stale)
    url:=fmt.tprintf("/api/v1/play/%s",id_text(announced.invite_token))
    page:struct {join_code:string}
    if !testing.expect(t,json.unmarshal_string(play_request(t,&sv,url),&page,.JSON,
                                               context.temp_allocator)==nil) {return}
    code,decoded:=wire.play_code_decode(page.join_code)
    ep,ok:=net.parse_endpoint(base.text_get(code.service[:]))
    if !testing.expect(t,decoded && ok && ep.port==sv.play.port && code.hub_key==hub &&
                         code.token==announced.invite_token) {return}
    guest:wire.Play_Conn
    if !testing.expect(t,wire.play_dial(&guest,wire.address_from_endpoint(ep),code.hub_key)) {
        return
    }
    defer wire.play_close(&guest)
    // Resolve before downloading without consuming an admission or a guest slot.
    preview:=play_call(t,&guest,{msg=.Inspect,invite_token=code.token}).preview
    testing.expect(t,preview==wire.Play_Preview{l.game_id,l.release_id,l.match_id})
    play_call(t,&guest,{msg=.Inspect,invite_token={0=1}},.Missing)
    join:=wire.Play_Frame{msg=.Join,join={invite_token=code.token,guest_dh={0=7},
        guest_routes={route_count=1,routes={0=wire.address_loopback(8000)}}}}
    a:=play_call(t,&guest,join).admission
    ticket:=a.ticket
    now:=time.to_unix_seconds(time.now())
    testing.expect(t,!wire.ticket_verify(ticket,hub,l.host_key,l.game_id,([16]u8)(linux),1,now))
    testing.expect(t,len(wire.ticket_bytes(ticket))==227 && ticket.match_id==l.match_id &&
        ticket.guest_session_key==join.join.guest_dh && ticket.is_guest==1 &&
        ticket.account_id=={} &&
        wire.ticket_verify(ticket,hub,l.host_key,l.game_id,l.release_id,1,now))
    testing.expect(t,a.host_dh==l.host_dh && a.host_routes.route_count==l.route_count &&
                   a.host_routes.routes==l.routes)

    renew:=signed(t,&l,&signing,.Renew)
    tampered:=renew
    tampered.lease.current_players+=1
    play_call(t,&host,tampered,.Unauthorized)
    tampered=renew
    tampered.lease.routes[0].port+=1
    play_call(t,&host,tampered,.Unauthorized)
    play_call(t,&host,renew)
    play_call(t,&host,renew,.Stale)
    id:=kai.Match_Id(l.match_id)
    before,v,read:=authority.match_read(sv.backing,id)
    poll:=signed(t,&l,&signing,.Poll)
    pending:=play_call(t,&host,poll).poll
    testing.expect(t,pending.count==1 && pending.pending_guests[0].guest_key==join.join.guest_dh &&
                   pending.pending_guests[0].paths==join.join.guest_routes)
    done:wire.Play_Frame
    testing.expect(t,!wire.play_recv(&host,&done))
    if !testing.expect(t,wire.play_dial(&host,wire.address_loopback(sv.play.port),hub,&account)) {
        return
    }
    play_call(t,&host,poll,.Stale)
    after,v2,read2:=authority.match_read(sv.backing,id)
    testing.expect(t,read==.None && read2==.None && before==after && v==v2)

    l.guests_allowed=0
    play_call(t,&host,signed(t,&l,&signing,.Renew))
    play_call(t,&guest,join,.Unauthorized)
    missing:=join
    missing.join.invite_token={0=1}
    for _ in 0..<4 {play_call(t,&guest,missing,.Missing)}
    testing.expect(t,!wire.play_recv(&guest,&done))
    registered:wire.Play_Conn
    if !testing.expect(t,ed25519.private_key_set_bytes(&account,member.identity.seed[:]) &&
        wire.play_dial(&registered,wire.address_from_endpoint(ep),hub,&account)) {return}
    defer wire.play_close(&registered)
    join.join.guest_dh={0=8}
    admitted:=play_call(t,&registered,join).admission.ticket
    testing.expect(t,admitted.is_guest==0 && admitted.account_id==([16]u8)(bob.user) &&
        wire.ticket_verify(admitted,hub,l.host_key,l.game_id,l.release_id,1,now))
    testing.expect_value(t,remote.friend_block(&owner,"@bob",true),kai.Error.None)
    play_call(t,&registered,join,.Unauthorized)
    accounts:=play_call(t,&host,signed(t,&l,&signing,.Poll)).poll
    testing.expect(t,accounts.count==1 && accounts.pending_guests[0].guest_key==join.join.guest_dh)
    play_call(t,&host,signed(t,&l,&signing,.Close))
    play_call(t,&registered,join,.Missing)
    play_call(t,&host,signed(t,&l,&signing,.Announce),.Gone)
    play_request(t,&sv,url,"",404)

    l.match_id={0=9}
    expired:=signed(t,&l,&signing,.Announce)
    _,err:=authority.match_update(sv.backing,.Announce,&expired.lease,
                                  now-kai.MATCH_LEASE_SECONDS-1,{0=1})
    testing.expect_value(t,err,authority.Error.None)
    play_call(t,&host,signed(t,&l,&signing,.Announce),.Expired)
    play_call(t,&registered,join,.Missing)
    for _ in 0..<2 {play_call(t,&registered,missing,.Missing)}
    play_call(t,&registered,join,.Busy)
}

@(test)
play_echo_scope_and_capacity :: proc(t:^testing.T) {
    sv:=Server{port=7350}
    ip:=kai.ip_of(net.IP4_Loopback)
    echo:wire.Play_Echo_Token
    if !testing.expect(t,echo_issue(&sv,ip,&echo)) {return}
    testing.expect(t,echo_valid(&sv.echo,ip,echo.token))
    testing.expect(t,!echo_valid(&sv.echo,kai.ip_of(net.IP6_Loopback),echo.token))
    other:wire.Play_Echo_Token
    for _ in 1..<4 {testing.expect(t,echo_issue(&sv,ip,&other))}
    testing.expect(t,!echo_issue(&sv,ip,&other))
    for i in 0..<4 {
        peer:=kai.ip_of(net.IP6_Address{0=32,7=u16be(i+1)})
        testing.expect(t,echo_issue(&sv,peer,&other))
    }
    testing.expect(t,!echo_issue(&sv,kai.ip_of(net.IP6_Address{0=32,7=5}),&other))
    for i in 8..<len(sv.echo.play) {
        peer:=kai.ip_of(net.IP4_Address{192,0,2,u8(i)})
        testing.expect(t,echo_issue(&sv,peer,&other))
    }
    for &x in sv.echo.play {
        if x.token==echo.token {x.issued=time.tick_add(time.tick_now(),-time.Second)}
    }
    testing.expect(t,!echo_issue(&sv,ip,&other) && echo_valid(&sv.echo,ip,echo.token))
    peer:=kai.ip_of(net.IP4_Address{192,0,2,1})
    testing.expect(t,echo_issue(&sv,peer,&other) && echo_valid(&sv.echo,peer,other.token))
    testing.expect(t,!echo_valid(&sv.echo,ip,echo.token))
    testing.expect(t,echo_issue(&sv,ip,&echo))
    for &x in sv.echo.play {
        if x.token==echo.token {x.issued=time.tick_add(time.tick_now(),-PLAY_ECHO_LIFE)}
    }
    testing.expect(t,!echo_valid(&sv.echo,ip,echo.token))
    testing.expect(t,echo_issue(&sv,ip,&other) && other.token!=echo.token)
}

@(test)
play_noise_connection_limits :: proc(t:^testing.T) {
    sv:Server
    folder:=base.test_folder(t,"play-connections")
    why,ok:=server_start(&sv,{root=rig_root(folder),host="::",port=-1,play_port=-1})
    if !testing.expectf(t,ok,"dual-stack Play listener: %s",why) {return}
    defer server_stop(&sv)
    hub:=wire.Key(sv.identity.key)
    addr:=wire.address_loopback(sv.play.port)
    first,second,third,other:wire.Play_Conn
    defer wire.play_close(&first)
    defer wire.play_close(&second)
    defer wire.play_close(&third)
    defer wire.play_close(&other)
    if !testing.expect(t,wire.play_dial(&first,addr,hub) && wire.play_dial(&second,addr,hub)) {
        return
    }
    testing.expect(t,!wire.play_dial(&third,addr,hub))
    if !testing.expect(t,wire.play_dial(&other,wire.address_loopback6(sv.play.port),hub)) {return}
    play_call(t,&other,{msg=.Echo_Token})
    request:=wire.Play_Frame{msg=.Join,join={invite_token={0=1},guest_dh={0=2}}}
    for _ in 0..<8 {play_call(t,&first,request,.Missing)}
    reply:wire.Play_Frame
    testing.expect(t,!(wire.play_send(&first,&request) && wire.play_recv(&first,&reply)))
    testing.expect(t,!first.open)
    play_call(t,&second,{msg=.Echo_Token})
}

@(test)
play_noise_lifetime_includes_waiting_for_frames :: proc(t:^testing.T) {
    sv:Server
    if !rig_start(t,&sv,base.test_folder(t,"play-lifetime")) {return}
    defer server_stop(&sv)
    // Leave half a second of the connection lifetime for the handshake and requests.
    late :: proc(j:^Service_Job) {
        j.accepted=time.tick_add(j.accepted,-9500*time.Millisecond)
        play_run(j)
    }
    if !testing.expect(t,service_start(&sv.play,&sv,{net.IP4_Loopback,0},late)) {return}
    c:wire.Play_Conn
    hub:=wire.Key(sv.identity.key)
    if !testing.expect(t,wire.play_dial(&c,wire.address_loopback(sv.play.port),hub)) {return}
    defer wire.play_close(&c)
    play_call(t,&c,{msg=.Echo_Token})
    started:=time.tick_now()
    reply:wire.Play_Frame
    testing.expect(t,!wire.play_recv(&c,&reply) && time.tick_since(started)<2*time.Second)
}
