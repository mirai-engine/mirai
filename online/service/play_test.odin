package service

import "core:crypto/ed25519"
import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:online"
import "mirai:std/base"
import "mirai:store"
import "mirai:transport"

@(private)
play_call :: proc(t:^testing.T,c:^wire.Play_Client,request:wire.Play_Frame,
                  want:=wire.Play_Status.Ok,loc:=#caller_location) -> (reply:wire.Play_Frame) {
    reply=request
    if !testing.expect(t,wire.play_ask(c,&reply),"an answer comes",loc=loc) {return}
    testing.expect_value(t,reply.status,want,loc)
    return
}

@(private)
play_dial :: proc(t:^testing.T,sv:^Rig,c:^wire.Play_Client,address:transport.Address,seed:transport.Key,
                  want:=true,loc:=#caller_location) -> bool {
    opened:=wire.play_open(c,address,transport.Key(sv.identity.key),seed,want?wire.PLAY_TIMEOUT:300*time.Millisecond)
    return testing.expect_value(t,opened,want,loc)==want && want
}

@(private)
play_local :: proc(sv:^Rig) -> transport.Address {return transport.address_ip4(127,0,0,1,sv.play.port)}

// One end of a match on the network of this machine: its connection to the service, as whose
// coordinator it finds the other.
@(private)
Match_End :: struct {
    udp:transport.Udp,
    endpoint:transport.Endpoint,
    pair:transport.Key_Pair,
    link,met:transport.Connection,
    linked,refused:bool,
}
@(private)
match_end_open :: proc(t:^testing.T,x:^Match_End,sv:^Rig,pair:transport.Key_Pair) -> bool {
    x.pair=pair
    if !testing.expect(t,transport.udp_open(&x.udp,transport.address_ip4(127,0,0,1,0))) {return false}
    if !testing.expect(t,transport.endpoint_init(&x.endpoint,{
        transport=transport.udp_transport(&x.udp),protocol=wire.PLAY_PROTOCOL,identity=pair,connect_timeout=1,
        authorize={check=proc(data:rawptr,peer:transport.Key,claim:[]u8) -> (bool,u32) {return true,0}},
    })) {return false}
    key,_:=transport.identity_key(transport.Key(sv.identity.key))
    e:transport.Error
    x.link,e=transport.endpoint_connect(&x.endpoint,{peer=key,claim=transmute([]u8)string(wire.PLAY_MATCH),addresses={play_local(sv)}})
    return testing.expect_value(t,e,nil)
}
@(private)
match_end_close :: proc(x:^Match_End) {
    if len(x.endpoint.slots)>0 {transport.endpoint_destroy(&x.endpoint)}
    transport.udp_close(&x.udp)
}
// Updates the ends until done says so.
@(private)
match_ends_run :: proc(ends:[]^Match_End,within:time.Duration,done:proc(ends:[]^Match_End) -> bool) -> bool {
    for start:=time.tick_now();time.tick_since(start)<within; {
        for x in ends {
            for event in transport.endpoint_update(&x.endpoint,f64(time.tick_now()._nsec)/f64(time.Second)) {
                own:=event.connection==x.link
                #partial switch event.kind {
                case .Connected:
                    if !own {x.met=event.connection;continue}
                    x.linked=true
                    transport.connection_advertise(&x.endpoint,x.link,{})
                case .Disconnected:
                    transport.endpoint_abort(&x.endpoint,event.connection)
                    if own {x.linked,x.refused=false,true} else {x.met=0}
                }
            }
        }
        if done(ends) {return true}
        time.sleep(time.Millisecond)
    }
    return false
}

@(test)
a_match_is_announced_found_and_joined_by_its_code :: proc(t:^testing.T) {
    sv:Rig
    if !rig_start(t,&sv,base.test_folder(t,"play-admission"),
                  {play_port=-1,http_addr="127.0.0.1:0",release_open=true}) {return}
    defer rig_stop(&sv)
    owner,member:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&owner,rig_name(&sv)),kai.Error.None) {
        return
    }
    defer remote.session_close(&owner)
    if !testing.expect_value(t,remote.session_open_guest(&member,rig_name(&sv)),kai.Error.None) {
        return
    }
    defer remote.session_close(&member)
    _,ae:=online.account_register(&owner,"alice","Alice","Desktop")
    bob,be:=online.account_register(&member,"bob","Bob","Laptop")
    if !testing.expect(t,ae==.None && be==.None) {return}
    bytes:=transmute([]u8)string("game")
    digest:=store.address_of_bytes(bytes)
    m:=online.Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Public,artifact_count=1}
    m.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=digest,revision=digest,tree=digest}
    testing.expect_value(t,online.release_manifest_sign(&m,&owner.identity),kai.Error.None)
    if !testing.expect_value(t,online.release_publish(&owner,&m,{bytes}),kai.Error.None) {return}

    linux:=m.release_id
    if !release_add_windows(t,&sv,&owner,&m) {return}
    signing:ed25519.Private_Key
    defer ed25519.private_key_clear(&signing)
    if !testing.expect(t,ed25519.private_key_generate(&signing)) {return}
    server_key:=transport.Key(sv.identity.key)
    owned,joined,guest:=new(wire.Play_Client),new(wire.Play_Client),new(wire.Play_Client)
    defer {free(owned);free(joined);free(guest)}
    if !play_dial(t,&sv,owned,play_local(&sv),transport.Key(owner.identity.seed)) {return}
    defer wire.play_close(owned)

    signed :: proc(t:^testing.T,l:^wire.Play_Lease,k:^ed25519.Private_Key,msg:wire.Play_Msg) -> wire.Play_Frame {
        l.seq+=1
        testing.expect(t,wire.play_lease_sign(msg,l,k))
        return {msg=msg,lease=l^}
    }
    at_host,at_guest,stranger:=new(Match_End),new(Match_End),new(Match_End)
    defer {free(at_host);free(at_guest);free(stranger)}
    l:=wire.Play_Lease{match_id={0=3},game_id=([16]u8)(m.game_id),
        release_id=([16]u8)(m.release_id),epoch=1,max_players=4,
        current_players=1,guests_allowed=1,joining_open=1}
    l.host_dh=transport.key_pair_from({1=4}).public
    ed25519.private_key_public_bytes(&signing,l.host_key[:])
    announce:=signed(t,&l,&signing,.Announce)
    announced:=play_call(t,owned,announce).leased
    play_call(t,owned,announce,.Stale)
    url:=fmt.tprintf("/api/v1/play/%s",hub.id_text(announced.invite_token))
    page:struct {join_code:string}
    if !testing.expect(t,json.unmarshal_string(play_request(t,&sv,url),&page,.JSON,
                                               context.temp_allocator)==nil) {return}
    code,decoded:=wire.play_code_decode(page.join_code)
    at,named:=transport.address_parse(base.text_get(code.service[:]))
    if !testing.expect(t,decoded && named && at==play_local(&sv) && code.hub_key==server_key &&
                         code.token==announced.invite_token) {return}
    if !play_dial(t,&sv,guest,at,{0=70}) {return}
    defer wire.play_close(guest)
    // Resolve before downloading without consuming an admission or a guest slot.
    preview:=play_call(t,guest,{msg=.Inspect,join={invite_token=code.token}}).preview
    testing.expect(t,preview==wire.Play_Preview{l.game_id,l.release_id,l.match_id})
    play_call(t,guest,{msg=.Inspect,join={invite_token={0=1}}},.Missing)

    // The host waits at the service, which takes no guest before it admitted it.
    guest_pair:=transport.key_pair_from({1=7})
    defer {match_end_close(at_host);match_end_close(at_guest);match_end_close(stranger)}
    if !match_end_open(t,at_host,&sv,transport.key_pair_from({1=4})) ||
       !match_end_open(t,stranger,&sv,guest_pair) {return}
    testing.expect(t,match_ends_run({at_host,stranger},2*time.Second,proc(ends:[]^Match_End) -> bool {
        return ends[0].linked && ends[1].refused
    }))
    join:=wire.Play_Frame{msg=.Join,join={invite_token=code.token,guest_dh=guest_pair.public}}
    a:=play_call(t,guest,join).admission
    ticket:=a.ticket
    now:=time.to_unix_seconds(time.now())
    testing.expect(t,!wire.ticket_verify(ticket,server_key,l.host_key,l.game_id,([16]u8)(linux),1,now))
    testing.expect(t,ticket.match_id==l.match_id && ticket.guest_session_key==join.join.guest_dh &&
        ticket.is_guest==1 && ticket.account_id=={} && a.host_dh==l.host_dh &&
        wire.ticket_verify(ticket,server_key,l.host_key,l.game_id,l.release_id,1,now))
    // Then the guest finds the host by its key, and once it needs the service no more its place is free.
    if !match_end_open(t,at_guest,&sv,guest_pair) {return}
    e:transport.Error
    at_guest.met,e=transport.endpoint_connect(&at_guest.endpoint,{peer=a.host_dh,coordinator=at_guest.link})
    testing.expect_value(t,e,nil)
    testing.expect(t,match_ends_run({at_host,at_guest},2*time.Second,proc(ends:[]^Match_End) -> bool {
        return ends[0].met!=0 && ends[1].linked
    }),"they meet")
    pending :: proc(sv:^Rig) -> (count:int) {
        sync.mutex_guard(&sv.matches.lock)
        for &x in sv.matches.live {for p in x.pending {count+=int(p.guest!={})}}
        return
    }
    testing.expect_value(t,pending(&sv),1)
    transport.endpoint_abort(&at_guest.endpoint,at_guest.link)
    for start:=time.tick_now();pending(&sv)>0 && time.tick_since(start)<2*time.Second; {
        match_ends_run({at_host,at_guest},10*time.Millisecond,proc(ends:[]^Match_End) -> bool {return false})
    }
    testing.expect_value(t,pending(&sv),0)

    renew:=signed(t,&l,&signing,.Renew)
    tampered:=renew
    tampered.lease.current_players+=1
    play_call(t,owned,tampered,.Unauthorized)
    play_call(t,owned,renew)
    play_call(t,owned,renew,.Stale)
    // The eighth request is the last of a connection.
    play_call(t,guest,join)
    l.guests_allowed=0
    play_call(t,owned,signed(t,&l,&signing,.Renew))
    testing.expect_value(t,pending(&sv),0)
    play_call(t,guest,join,.Unauthorized)
    missing:=join
    missing.join.invite_token={0=1}
    for _ in 0..<3 {play_call(t,guest,missing,.Missing)}
    testing.expect(t,!wire.play_ask(guest,&missing))
    wire.play_close(guest)
    if !play_dial(t,&sv,joined,at,transport.Key(member.identity.seed)) {return}
    defer wire.play_close(joined)
    missing.status=.Ok
    join.join.guest_dh=transport.key_pair_from({1=8}).public
    admitted:=play_call(t,joined,join).admission.ticket
    testing.expect(t,admitted.is_guest==0 && admitted.account_id==([16]u8)(bob.user) &&
        wire.ticket_verify(admitted,server_key,l.host_key,l.game_id,l.release_id,1,now))
    testing.expect_value(t,pending(&sv),1)
    testing.expect_value(t,online.friend_block(&owner,"@bob",true),kai.Error.None)
    play_call(t,joined,join,.Unauthorized)
    play_call(t,owned,signed(t,&l,&signing,.Close))
    play_call(t,joined,join,.Missing)
    play_call(t,owned,signed(t,&l,&signing,.Announce),.Gone)
    wire.play_close(owned)
    play_request(t,&sv,url,"",404)
    testing.expect(t,match_ends_run({at_host},3*time.Second,proc(ends:[]^Match_End) -> bool {return !ends[0].linked}),
                   "the service waits for its host no more")

    if !play_dial(t,&sv,owned,play_local(&sv),transport.Key(owner.identity.seed)) {return}
    l.match_id={0=9}
    expired:=signed(t,&l,&signing,.Announce)
    _,err:=match_update(sv.backing,.Announce,&expired.lease,
                                  now-online.MATCH_LEASE_SECONDS-1,{0=1})
    testing.expect_value(t,err,authority.Error.None)
    play_call(t,owned,signed(t,&l,&signing,.Announce),.Expired)
    play_call(t,joined,join,.Missing)
    for _ in 0..<2 {play_call(t,joined,missing,.Missing)}
    play_call(t,joined,join,.Busy)
}

@(test)
an_address_has_two_connections_of_eight_requests_and_ten_seconds :: proc(t:^testing.T) {
    sv:Rig
    folder:=base.test_folder(t,"play-connections")
    sv.config.play_port=-1
    why,ok:=hub.server_start(&sv.own,{root=hub.rig_root(folder),host="::",port=-1,extension=extension(&sv.v)})
    if !testing.expectf(t,ok,"dual-stack Play port: %s",why) {return}
    defer rig_stop(&sv)
    clients:[4]^wire.Play_Client
    for &c in clients {c=new(wire.Play_Client)}
    defer {for c in clients {wire.play_close(c);free(c)}}
    first,second,third,other:=clients[0],clients[1],clients[2],clients[3]
    address:=play_local(&sv)
    if !play_dial(t,&sv,first,address,{0=1}) || !play_dial(t,&sv,second,address,{0=2}) {return}
    request:=wire.Play_Frame{msg=.Join,join={invite_token={0=1},guest_dh={0=2}}}
    ask:=request
    testing.expect(t,!wire.play_open(third,address,transport.Key(sv.identity.key),{0=3}) || !wire.play_ask(third,&ask))
    loopback6:=transport.address_from_endpoint({net.IP6_Loopback,sv.play.port})
    if !play_dial(t,&sv,other,loopback6,{0=4}) {return}
    play_call(t,other,request,.Missing)
    for _ in 0..<PLAY_CONN_FRAMES {play_call(t,first,request,.Missing)}
    ask=request
    testing.expect(t,!wire.play_ask(first,&ask))
    play_call(t,second,request,.Missing)
    // The one that is done leaves its place at once, and one that goes on too long loses it.
    wire.play_close(third)
    if !play_dial(t,&sv,third,address,{0=3}) {return}
    started:=time.tick_now()
    for time.tick_since(started)<12*time.Second {
        transport.endpoint_update(&second.endpoint,f64(time.tick_now()._nsec)/f64(time.Second))
        if _,open:=transport.connection_stats(&second.endpoint,second.link);!open {break}
        time.sleep(10*time.Millisecond)
    }
    ask=request
    testing.expect(t,!wire.play_ask(second,&ask))
}
