package multiplayer

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:reflect"
import "core:strings"
import "core:testing"
import "mirai:core"
import "mirai:host"
import wire "mirai:net"
import "mirai:transport"

// What a player reads when it cannot join says what to do: a code with a
// character changed is no code, and a server that does not answer a code or an
// address names how to get in.
@(test)
a_client_that_cannot_join_is_told_what_to_do :: proc(t:^testing.T) {
    key:=wire.invite_key_from({1=7},7)
    code:=wire.invite_encode({lan=transport.address_ip4(127,0,0,1,9),key={public=key.public,secret=key.secret}},context.temp_allocator)
    typo:=transmute([]u8)strings.clone(code,context.temp_allocator)
    typo[0]=typo[0]=='Z'?'Y':'Z'
    info,described:=net_test_info(t)
    if !described {return}
    defer test_info_destroy(&info)
    world:Net_Test_World
    net_test_init(&world,&info);defer core.world_destroy(&info,.World,&world)
    app:=host.App{info=&info,allocator=context.allocator,tick_dt=1.0/60}
    defer {host.app_world_scratch_free(&app);delete(app.worlds)}
    s:Net_Session
    copy(world.request.open.connect[:],typo)
    logger:=context.logger
    context.logger=log.nil_logger()
    session_start(&s,core.world_ref(&world,&info),&app,&Net_Settings{})
    context.logger=logger
    testing.expectf(t,s.ended && strings.contains(s.reason_text,"copy it again"),"%s",s.reason_text)
    net_session_free(&s)
    testing.expect_value(t,s.reason_text,"")
    Case :: struct {connect,says:string}
    for c in ([]Case{{code,"ask its host for the current code"},{"127.0.0.1:9","the code its host shows"}}) {
        s.wanted.connect={}
        copy(s.wanted.connect[:],c.connect)
        invitation,_:=wire.invite_decode(c.connect)
        s.invite=invitation.key
        text:=reason_text(&s,.Connect_Timeout)
        testing.expect(t,!strings.contains(text,"127.0.0.1:9"))
        testing.expect(t,!strings.contains(text,code) && !strings.contains(reason_text(&s,.Timeout),code))
        testing.expectf(t,strings.contains(text,c.says),"%s",text)
    }
}

@(test)
the_first_game_datagram_reaches_both_families_of_an_invited_client :: proc(t:^testing.T) {
    info,described:=net_test_info(t)
    if !described {return}
    defer test_info_destroy(&info)
    world:Net_Test_World
    net_test_init(&world,&info);defer core.world_destroy(&info,.World,&world)
    app:=host.App{info=&info,allocator=context.allocator,tick_dt=1.0/60}
    defer {host.app_world_scratch_free(&app);delete(app.worlds)}
    key,made:=wire.invite_key()
    if !testing.expect(t,made) {return}
    server:transport.Udp
    if !testing.expect(t,transport.udp_open(&server,transport.address_any6(0))) {return}
    defer transport.udp_close(&server)
    port:=int(server.address.port)
    carried:=wire.Invite_Key{public=key.public,secret=key.secret}
    v4,v6:=transport.address_ip4(127,0,0,1,port),transport.Address{kind=.IP6,ip={15=1},port=u16(port)}
    Mode :: enum {Supplied,Code,Manual}
    for mode in Mode {
        s:Net_Session
        defer net_session_free(&s)
        world.request.open={}
        switch mode {
        case .Supplied:
            invite_give(&s,{lan=v4,ipv6=v6,key=carried})
        case .Code:
            code:=wire.invite_encode({lan=v4,ipv6=v6,key=carried},context.temp_allocator)
            copy(world.request.open.connect[:],code)
        case .Manual:
            copy(world.request.open.connect[:],fmt.tprintf("127.0.0.1:%d",port))
            invite_give(&s,{ipv6=v6,key=carried})
        }
        session_start(&s,core.world_ref(&world,&info),&app,&Net_Settings{max_objects=8})
        ready:=s.host_ready && !s.launched && s.udp.dual && s.status==.Connecting
        if !testing.expect(t,ready) {return}
        wire.host_update(&s.host,0)
        seen:bit_set[transport.Address_Kind]
        heard:=transport.udp_transport(&server)
        for _ in 0..<2 {
            buffer:[transport.DATAGRAM_BYTES]u8
            batch:=[1]transport.Datagram{{bytes=buffer[:]}}
            transport.udp_wait(&server,1)
            if heard.receive(heard.data,batch[:])==1 {seen+={batch[0].address.kind}}
        }
        testing.expect(t,seen=={.IP4,.IP6})
    }
}

// The private key of a server's invitation never sits in a storage of the
// World: what a World is asked to open carries no key, invite_give hands it to
// the session, and the session zeroes it when it ends.
@(test)
the_key_of_an_invitation_skips_the_world_and_ends_with_its_session :: proc(t:^testing.T) {
    holds_key :: proc(info:^runtime.Type_Info) -> bool {
        named:=reflect.type_info_base(info)
        if named.id==typeid_of(wire.Invite_Key) || named.id==typeid_of(transport.Key) {return true}
        if s,is_struct:=named.variant.(^runtime.Type_Info_Struct);is_struct {
            for i in 0..<s.field_count {
                if holds_key(s.types[i]) {return true}
            }
        }
        return false
    }
    testing.expect(t,!holds_key(type_info_of(Session_Request)),"Session_Request carries a key")
    key:=wire.invite_key_from({3=9},11)
    s:Net_Session
    s.allocator=context.allocator
    invite_give(&s,{key=key})
    testing.expect(t,s.invite==key)
    net_session_free(&s)
    testing.expect(t,s.invite==wire.Invite_Key{})
    invite_give(&s,{key=key})
    s.opened=true
    net_session_free(&s)
    testing.expect(t,s.invite==wire.Invite_Key{})
}
