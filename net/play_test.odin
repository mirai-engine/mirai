package mirai_net

import "core:crypto/ed25519"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:std/base"
import "mirai:transport"

@(test)
play_codes_round_trip :: proc(t:^testing.T) {
    for service in ([]string{"host.example:3456","[::1]:7","127.0.0.1:65535"}) {
        c:=Play_Join_Code{hub_key={0=1},token={31=255}}
        base.text_set(c.service[:],service)
        text:=play_code_encode(c,context.temp_allocator)
        round,ok:=play_code_decode(text)
        testing.expect(t,ok && round==c && !strings.contains(text,"="))
        prefix:=text[:len(text)-1]
        for bad in ([]string{"","!",text[:10],
            strings.concatenate({prefix,"="},context.temp_allocator),
            strings.concatenate({prefix,"\n"},context.temp_allocator),
            strings.repeat("A",428,context.temp_allocator)}) {
            _,decoded:=play_code_decode(bad)
            testing.expect(t,!decoded)
        }
    }
    for bad in ([]string{"abc","a:0","a:65536","a/b:1","[xyz]:3","x\x00:1","x:1234567"}) {
        testing.expect(t,!play_service_valid(bad))
    }
}

@(test)
play_signed_lease :: proc(t:^testing.T) {
    key:ed25519.Private_Key
    if !testing.expect(t,ed25519.private_key_generate(&key)) {return}
    defer ed25519.private_key_clear(&key)
    l:=Play_Lease{match_id={0=1},game_id={0=2},release_id={0=3},host_dh={0=4},epoch=1,
        seq=10,max_players=4,current_players=2}
    ed25519.private_key_public_bytes(&key,l.host_key[:])
    testing.expect(t,play_lease_sign(.Renew,&l,&key) && play_lease_verify(.Renew,&l))
    testing.expect(t,!play_lease_verify(.Announce,&l) && !play_lease_verify(.Join,&l))
    for i in 0..<5 {
        edited:=l
        switch i {
        case 0: edited.seq+=1
        case 1: edited.current_players+=1
        case 2: edited.host_dh[31]~=1
        case 3: edited.max_players=1
        case 4: edited.signature[0]~=1
        }
        testing.expect(t,!play_lease_verify(.Renew,&edited))
    }
}

@(private="file")
friends_of :: proc(online:int) -> (f:Play_Friends) {
    f.online=u16le(online)
    for &x,i in play_friends(&f) {
        x.user_id={0=u8(i+1)}
        base.text_set(x.handle[:],"Bob_the-2nd")
    }
    return
}

// Every message reads back as written, and no other length nor a field out of its range is taken.
@(test)
play_frames_round_trip_and_refuse_what_is_not_theirs :: proc(t:^testing.T) {
    lease:=Play_Lease{match_id={0=1},game_id={0=2},release_id={0=3},host_key={0=4},host_dh={0=5},epoch=1,seq=1,max_players=4}
    ticket:=Match_Ticket{version=1,ticket_id={0=2},match_id={0=3},game_id={0=4},release_id={0=5},
        host_key={0=6},guest_session_key={0=7},is_guest=1,epoch=1,expires_at=9,signature={0=1}}
    Case :: struct {frame:Play_Frame,reply:bool}
    for c in ([]Case{
        {{msg=.Announce,lease=lease},false},{{msg=.Renew,lease=lease},false},{{msg=.Close,lease=lease},false},
        {{msg=.Announce,leased={{0=1},7}},true},{{msg=.Renew,leased={{},7}},true},{{msg=.Close},true},
        {{msg=.Join,join={{0=1},{0=2}}},false},{{msg=.Join,admission={ticket,{0=6}}},true},
        {{msg=.Inspect,join={invite_token={0=1}}},false},{{msg=.Inspect,preview={{0=1},{0=2},{0=3}}},true},
        {{msg=.Join,status=.Expired},true},
        {{msg=.Friends},false},{{msg=.Friends},true},{{msg=.Friends,friends=friends_of(3)},true},
        {{msg=.Friends,friends=friends_of(PLAY_FRIENDS+9)},true},{{msg=.Friends,status=.Unauthorized},true},
        {{msg=.Invite,invite={{0=1},{0=2}}},false},{{msg=.Invite},true},
    }) {
        frame,read:=c.frame,Play_Frame{}
        buffer:[PLAY_FRAME_BYTES]u8
        data:=play_encode(&frame,c.reply,&buffer)
        if !testing.expectf(t,data!=nil,"%v is written",frame.msg) {continue}
        testing.expectf(t,play_decode(&read,c.reply,data) && read==frame,"%v reads back",frame.msg)
        for n in 0..<len(data) {testing.expect(t,!play_decode(&read,c.reply,data[:n]))}
        longer:[PLAY_FRAME_BYTES+1]u8
        copy(longer[:],data)
        testing.expect(t,!play_decode(&read,c.reply,longer[:len(data)+1]))
        testing.expect(t,frame.status==.Ok || !play_decode(&read,false,data),"a request has no status")
    }
    for bad in ([][]u8{{255,0},{u8(Play_Msg.Close),255},{0},{}}) {
        read:Play_Frame
        testing.expect(t,!play_decode(&read,true,bad))
    }
    // What a service that lies may say of friends, and who names nobody or no match.
    for i in 0..<8 {
        f:=Play_Frame{msg=.Friends,friends=friends_of(2)}
        list:=&f.friends.list
        switch i {
        case 0: f.friends.online=3
        case 1: f.friends.online=1
        case 2: list[1].user_id={}
        case 3: list[1].handle={}
        case 4: list[1].handle[1]=0x1b
        case 5: list[1].handle[1]=0xc3
        case 6: for &c in list[1].handle {c='a'}
        case 7: list[1].handle[PLAY_HANDLE_BYTES-1]='a'
        }
        data,read:=[PLAY_FRAME_BYTES]u8{0=u8(Play_Msg.Friends)},Play_Frame{}
        copy(data[2:],mem.ptr_to_bytes(&f.friends))
        testing.expectf(t,!play_decode(&read,true,data[:]),"friends %d are refused",i)
    }
    for invite in ([]Play_Invite{{},{user_id={0=1}},{match_id={0=1}}}) {
        data:[PLAY_FRAME_BYTES]u8
        testing.expect(t,play_encode(&{msg=.Invite,invite=invite},false,&data)==nil)
    }
    closed:=lease
    closed.revoke=1
    buffer:[PLAY_FRAME_BYTES]u8
    testing.expect(t,play_encode(&{msg=.Close,lease=closed},false,&buffer)!=nil && play_encode(&{msg=.Renew,lease=closed},false,&buffer)==nil)
    closed.current_players=5
    testing.expect(t,play_encode(&{msg=.Close,lease=closed},false,&buffer)==nil)
}

// A client reaches only the service whose key it asks for, which learns the key of its device, and a
// service that is not there costs it no more than its patience.
@(test)
a_play_client_knows_its_service_and_is_known_by_it :: proc(t:^testing.T) {
    Stub :: struct {
        udp:transport.Udp,
        endpoint:transport.Endpoint,
        device:transport.Key,
        stop:bool,
    }
    seed,device,service,device_key:=transport.Key{0=1},transport.Key{0=2},transport.Key{},transport.Key{}
    for pair in ([2][2]^transport.Key{{&seed,&service},{&device,&device_key}}) {
        private:ed25519.Private_Key
        if !testing.expect(t,ed25519.private_key_set_bytes(&private,pair[0][:])) {return}
        ed25519.private_key_public_bytes(&private,pair[1][:])
    }
    s:=new(Stub);defer free(s)
    if !testing.expect(t,transport.udp_open(&s.udp,transport.address_ip4(127,0,0,1,0))) {return}
    defer transport.udp_close(&s.udp)
    if !testing.expect(t,transport.endpoint_init(&s.endpoint,{
        transport=transport.udp_transport(&s.udp),protocol=PLAY_PROTOCOL,identity=transport.identity_pair(seed),
        authorize={s,proc(data:rawptr,peer:transport.Key,claim:[]u8) -> (bool,u32) {
            key,_,ok:=transport.identity_verify(claim,peer,PLAY_PROTOCOL)
            (^Stub)(data).device=key
            return ok,0
        }},
    })) {return}
    defer transport.endpoint_destroy(&s.endpoint)
    worker:=thread.create_and_start_with_poly_data(s,proc(s:^Stub) {
        start:=time.tick_now()
        for !sync.atomic_load(&s.stop) {
            for event in transport.endpoint_update(&s.endpoint,time.duration_seconds(time.tick_since(start))) {
                if event.kind!=.Opened && event.kind!=.Stream {continue}
                buffer:[PLAY_FRAME_BYTES]u8
                data,whole,_,_:=transport.stream_read_message(&s.endpoint,event.stream,buffer[:])
                f:Play_Frame
                if !whole || !play_decode(&f,false,data) {continue}
                f={msg=f.msg,preview={{0=f.join.invite_token[0]*2},{0=2},{0=3}}}
                transport.stream_send_message(&s.endpoint,event.stream,play_encode(&f,true,&buffer))
            }
            transport.udp_wait(&s.udp,min(transport.endpoint_due(&s.endpoint),0.01))
        }
    })
    c:=new(Play_Client);defer free(c)
    if testing.expect(t,play_open(c,s.udp.address,service,device)) {
        testing.expect_value(t,s.device,device_key)
        for i in u8(1)..=3 {
            f:=Play_Frame{msg=.Inspect,join={invite_token={0=i}}}
            testing.expect(t,play_ask(c,&f) && f.status==.Ok && f.preview.game_id=={0=i*2})
        }
        play_close(c)
    }
    start:=time.tick_now()
    testing.expect(t,!play_open(c,s.udp.address,device_key,device,200*time.Millisecond),"another key does not answer")
    testing.expect(t,time.tick_since(start)<2*time.Second)
    sync.atomic_store(&s.stop,true)
    thread.join(worker)
    thread.destroy(worker)
}
