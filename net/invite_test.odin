package mirai_net

import "core:encoding/base64"
import "core:encoding/endian"
import "core:hash"
import "core:log"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:std/base"
import "mirai:transport"

@(private="file")
INVITE_CHANNELS :: []Channel_Desc{{kind=.Reliable,queue_bytes=64<<10},{kind=.Unreliable}}

// The X25519 keys of small order (and their encodings past the prime), which leave nothing secret.
@(private)
TEST_SMALL_ORDER :: [?]transport.Key{
    {},
    {0=1},
    {0xe0,0xeb,0x7a,0x7c,0x3b,0x41,0xb8,0xae,0x16,0x56,0xe3,0xfa,0xf1,0x9f,0xc4,0x6a,0xda,0x09,0x8d,0xeb,0x9c,0x32,0xb1,0xfd,0x86,0x62,0x05,0x16,0x5f,0x49,0xb8,0x00},
    {0x5f,0x9c,0x95,0xbc,0xa3,0x50,0x8c,0x24,0xb1,0xd0,0xb1,0x55,0x9c,0x83,0xef,0x5b,0x04,0x44,0x5c,0xc4,0x58,0x1c,0x8e,0x86,0xd8,0x22,0x4e,0xdd,0xd0,0x9f,0x11,0x57},
    {0=0xec,1..<31=0xff,31=0x7f},
    {0=0xed,1..<31=0xff,31=0x7f},
    {0=0xee,1..<31=0xff,31=0x7f},
}

@(private="file")
invite_with_checksum :: proc(record:^[INVITE_RECORD_BYTES]u8) -> string {
    check:=hash.crc16_ccitt_0x1021(record[:INVITE_CHECK_AT])
    endian.unchecked_put_u16be(record[INVITE_CHECK_AT:],check)
    code,_:=base64.encode(record[:],base64.ENC_URL_TABLE,context.temp_allocator,{.No_Padding})
    return code
}

@(test)
invitation_codes_round_trip_and_refuse_noncanonical_or_invalid_records :: proc(t:^testing.T) {
    lan,public:=transport.address_ip4(192,168,1,20,27500),transport.address_ip4(203,0,113,7,41000)
    key:=test_invited(test_key(0xa1b2c3d4e5f60718))
    v6:=transport.Address{kind=.IP6,port=lan.port,ip={0=0x20,1=1,2=0x0d,3=0xb8,15=1}}
    known:=Invitation{lan,public,v6,{
        public={
            0x85,0x20,0xf0,0x09,0x89,0x30,0xa7,0x54,0x74,0x8b,0x7d,0xdc,0xb4,0x3e,0xf7,0x5a,
            0x0d,0xbf,0x3a,0x0d,0x26,0x38,0x1a,0xf4,0xeb,0xa4,0xa9,0x8e,0xaa,0x9b,0x4e,0x6a,
        },
        secret=0xa1b2c3d4e5f60718,
    }}
    _,old:=invite_decode(
        "AsCoARRrbMsAcQegKIUg8AmJMKdUdIt93LQ-91oNvzoNJjga9OukqY6qm05qobLD1OX2BxjoLQ")
    testing.expect_value(t,old,Invite_Error.Version)
    KNOWN_CODE :: "A8CoARRrbMsAcQegKCABDbgAAAAAAAAAAAAAAAFrbIUg8AmJMKdUdIt93L" +
                  "Q-91oNvzoNJjga9OukqY6qm05qobLD1OX2BxhqEQ"
    testing.expect_value(t,invite_encode(known,context.temp_allocator),KNOWN_CODE)
    known_decoded,known_error:=invite_decode(KNOWN_CODE)
    testing.expect_value(t,known_error,Invite_Error.None)
    testing.expect_value(t,known_decoded,known)

    alphabet:=base64.ENC_URL_TABLE
    for invitation in ([]Invitation{
        {lan,public,v6,key},{lan,public,{},key},{{},{},v6,key},
        {lan,{},{},{public=key.public,secret=1}},{{},public,{},{public=key.public,secret=max(u64)}},
    }) {
        code:=invite_encode(invitation,context.temp_allocator)
        if !testing.expect_value(t,len(code),INVITE_TEXT_BYTES) {return}
        got,error:=invite_decode(code)
        testing.expectf(t,error==.None && got==invitation,"%v gave %s, read as %v (%v)",invitation,code,got,error)
        absent:=invitation
        if absent.public.kind==.None {
            absent.public.port=1
            absent.public.ip[0]=2
            testing.expect_value(t,invite_encode(absent,context.temp_allocator),code)
        }

        changed:=transmute([]u8)strings.clone(code,context.temp_allocator)
        for i in 0..<len(code) {
            for c,symbol in alphabet {
                if c==code[i] {continue}
                changed[i]=c
                _,wrong:=invite_decode(string(changed))
                expected:=i==len(code)-1 && symbol&15!=0?Invite_Error.Character:Invite_Error.Check
                testing.expectf(t,wrong==expected,"%s read as %v",string(changed),wrong)
            }
            changed[i]=code[i]
        }
        for i in 0..<len(code)-1 {
            if code[i]==code[i+1] {continue}
            changed[i],changed[i+1]=code[i+1],code[i]
            _,swapped:=invite_decode(string(changed))
            testing.expectf(t,swapped==.Check || swapped==.Character,"%s read as %v",string(changed),swapped)
            changed[i],changed[i+1]=code[i],code[i+1]
        }
        for c in ([7]u8{'=','+','/',' ','\t','\n',0}) {
            changed[1]=c
            _,wrong:=invite_decode(string(changed))
            testing.expect_value(t,wrong,Invite_Error.Character)
        }
        for text in ([]string{code[:len(code)-1],strings.concatenate({code,"=="},context.temp_allocator),""}) {
            _,wrong:=invite_decode(text)
            testing.expectf(t,wrong==.Length,"%q read as %v",text,wrong)
        }
    }

    invitation:=Invitation{lan,public,{},key}
    code:=invite_encode(invitation,context.temp_allocator)
    record:[INVITE_RECORD_BYTES]u8
    _,err:=base64.decode_into_buf(record[:],code,base64.DEC_URL_TABLE,{.Strict,.No_Padding})
    if !testing.expect(t,err==nil) {return}
    for invalid in ([]struct{at,count:int,value:u8,error:Invite_Error}{
        {0,1,INVITE_VERSION+1,.Version},
        {1,INVITE_KEY_AT-1,0,.Invalid},
        {1,4,0,.Invalid},
        {INVITE_IP6_AT,1,1,.Invalid},
        {INVITE_KEY_AT-2,2,1,.Invalid},
        {5,2,0,.Invalid},
        {INVITE_SECRET_AT,8,0,.Invalid},
        {INVITE_SECRET_AT-1,1,key.public[transport.KEY_BYTES-1]|0x80,.Invalid},
    }) {
        wrong:=record
        for &b in wrong[invalid.at:invalid.at+invalid.count] {b=invalid.value}
        _,refused:=invite_decode(invite_with_checksum(&wrong))
        testing.expect_value(t,refused,invalid.error)
    }
    for small in TEST_SMALL_ORDER {
        bad:=Invitation{lan,public,{},{public=small,secret=7}}
        testing.expectf(t,!key_usable(bad.key.public),"%v is usable",small)
        testing.expect(t,invite_encode(bad,context.temp_allocator)=="")
        wrong:=record
        copy(wrong[INVITE_KEY_AT:INVITE_SECRET_AT],bad.key.public[:])
        _,refused:=invite_decode(invite_with_checksum(&wrong))
        testing.expectf(t,refused==.Invalid,"a code with the key %v read as %v",small,refused)
    }
    wide:=transport.Address{kind=.IP6,port=7950,ip={0=0x20,1=0x01,15=1}}
    high_bit:=key
    high_bit.public[transport.KEY_BYTES-1]|=0x80
    for bad in ([]Invitation{
        {lan,public,{},{public=key.public}},{{},{},{},key},{wide,{},{},key},
        {lan,{kind=.IP4,ip={0=1,1=2,2=3,3=4}},{},key},
        {transport.address_memory(1),{},{},key},{lan,public,{},high_bit},
        {lan,public,lan,key},{lan,public,transport.address_any6(123),key},
    }) {
        testing.expectf(t,invite_encode(bad,context.temp_allocator)=="","%v makes a code",bad)
    }
    state:=u64(17)
    for _ in 0..<2000 {
        text:[INVITE_TEXT_BYTES]u8
        for &c in text {c=alphabet[base.splitmix_next(&state)%len(alphabet)]}
        if got,error:=invite_decode(string(text[:]));error==.None {
            testing.expect(t,invite_encode(got,context.temp_allocator)==string(text[:]))
        }
    }
    for error in Invite_Error {testing.expect(t,(error==.None)==(invite_error_text(error)==""))}
    // Every key is new, and a host refuses the key of a share made otherwise.
    previous:Invite_Key
    for _ in 0..<64 {
        made,ok:=invite_key()
        testing.expect(t,ok && made.secret!=0 && key_usable(made.public) && made!=previous && made==invite_key_from(made.private,made.secret))
        previous=made
    }
    w:Test_World;test_world_init(&w,1);defer test_world_destroy(&w)
    h:=new(Host);defer free(h)
    for refused in ([]struct{desc:Host_Desc,field:string}{
        {{mode=.Client,invite={public=TEST_SMALL_ORDER[2],secret=1}},"invite.public"},
        {{mode=.Client,invite={public=key.public}},"invite.secret"},
        {{mode=.Server,invite=key},"invite"},
        {{mode=.Client,invite=key,identity=test_pair(3)},"invite"},
    }) {
        desc:=refused.desc
        desc.network=transport.sim_transport(&w.sim,0)
        testing.expect_value(t,host_init(h,desc),Error.Invalid)
        testing.expect_value(t,h.refused.field,refused.field)
    }
}

// Round trips until a client may send, which a player waits for: with an invitation, and to an open server.
@(test)
a_client_joins_within_three_round_trips :: proc(t:^testing.T) {
    LATENCY :: 0.05
    for invited in ([2]bool{true,false}) {
        w:Test_World;test_world_init(&w,2);defer test_world_destroy(&w)
        for endpoint in 0..<2 {test_line(&w.sim,endpoint,{latency=LATENCY})}
        key:=test_key(9)
        server:=test_host(&w,{mode=.Server,channels=INVITE_CHANNELS,invite=invited?key:{}})
        client:=test_host(&w,{mode=.Client,channels=INVITE_CHANNELS,invite=invited?test_invited(key):{}})
        testing.expect_value(t,host_connect(client,transport.address_memory(0)),Error.None)
        started:=w.now
        joined,arrived:=-1.0,-1.0
        for _ in 0..<120 {
            test_step(&w)
            for command in host_poll(server) {if command.kind==.Message {arrived=w.now-started}}
            for command in host_poll(client) {
                if command.kind!=.Connected {continue}
                joined=w.now-started
                message_send(client,command.connection,0,{'h','i'})
            }
        }
        log.infof("invited %v: joined after %.3f s, its first message arrived after %.3f s, at %.0f ms each way",invited,joined,arrived,LATENCY*1000)
        testing.expectf(t,joined>0 && joined<3*2*(LATENCY+TEST_STEP),"invited %v: joined after %.3f s",invited,joined)
        testing.expectf(t,arrived>joined && arrived<joined+LATENCY+3*TEST_STEP,"invited %v: the message arrived %.3f s later",invited,arrived-joined)
    }
}

// The invitation is what lets in: who does not know its key hears nothing at all, and who knows the key
// but not the secret is refused. The game hears of none of them.
@(test)
a_server_with_an_invitation_takes_only_who_brings_it :: proc(t:^testing.T) {
    w:Test_World;test_world_init(&w,5);defer test_world_destroy(&w)
    key:=test_key(0x123456)
    server:=test_host(&w,{mode=.Server,invite=key})
    other_secret:=test_invited(key)
    other_secret.secret+=1
    Case :: struct {invite:Invite_Key,want:Disconnect_Reason}
    for c in ([]Case{{{},.Connect_Timeout},{other_secret,.Unauthorized},{test_invited(test_key(0x654321)),.Connect_Timeout}}) {
        client:=test_host(&w,{mode=.Client,invite=c.invite,connect_timeout=1})
        host_connect(client,transport.address_memory(0))
        reason:Disconnect_Reason
        for _ in 0..<120 {
            test_step(&w)
            for command in host_poll(client) {
                if command.kind==.Disconnected {reason=command.reason}
                testing.expect(t,command.kind!=.Connected)
            }
            testing.expect_value(t,len(host_poll(server)),0)
            if reason!=.None {break}
        }
        testing.expect_value(t,reason,c.want)
    }
    stats:=host_stats(server)
    testing.expect(t,stats.handshakes_refused>0 && stats.packets_invalid>0 && stats.connections==0)
    for peer in server.back.peers {testing.expect_value(t,peer.state,Peer_State.Free)}
}

// Every invited peer that connects at once is a connection of its own, and
// hears only what is sent to it.
@(test)
a_host_tells_its_invited_peers_apart :: proc(t:^testing.T) {
    PEERS :: 8
    w:Test_World;test_world_init(&w,PEERS+1);defer test_world_destroy(&w)
    key:=test_key(31)
    server:=test_host(&w,{mode=.Server,channels=INVITE_CHANNELS,invite=key,max_connections=PEERS})
    clients:[PEERS]^Host
    for &client,i in clients {
        client=test_host(&w,{mode=.Client,channels=INVITE_CHANNELS,invite=test_invited(key)})
        host_connect(client,transport.address_memory(0))
    }
    first:[PEERS]Connection
    heard:[PEERS]int
    for _ in 0..<60 {
        test_step(&w)
        for command in host_poll(server) {
            if command.kind!=.Message {continue}
            stats,alive:=connection_stats(server,command.connection)
            if !testing.expect(t,alive && len(command.data)==1) {continue}
            i:=int(command.data[0])
            testing.expectf(t,i<PEERS && stats.address==transport.address_memory(1+i) && first[i]==0,"the message of %d came on the connection of %v",i,stats.address)
            first[i]=command.connection
            message_send(server,command.connection,0,{u8(i)})
        }
        for client,i in clients {
            for command in host_poll(client) {
                if command.kind==.Connected {message_send(client,command.connection,0,{u8(i)})}
                if command.kind!=.Message {continue}
                testing.expect(t,len(command.data)==1 && int(command.data[0])==i)
                heard[i]+=1
            }
        }
    }
    for i in 0..<PEERS {testing.expectf(t,first[i]!=0 && heard[i]==1,"peer %d: connection %v, heard %d",i,first[i],heard[i])}
    testing.expect_value(t,host_stats(server).connections,PEERS)
}

// The same over real UDP sockets on loopback, joining by the code: it connects
// at the address of the host on its network, and when that one does not answer,
// at the one its router mapped; a wrong invitation does not connect.
@(test)
a_code_over_udp_reaches_the_host_at_either_of_its_addresses :: proc(t:^testing.T) {
    server_socket:transport.Udp
    if !transport.udp_open(&server_socket,transport.address_ip4(127,0,0,1,0)) {testing.expect(t,false,"cannot bind a UDP socket on 127.0.0.1");return}
    defer transport.udp_close(&server_socket)
    server:=new(Host)
    defer free(server)
    key:=test_key(0x2b3c4d5e)
    if !testing.expect_value(t,host_init(server,{mode=.Server,network=transport.udp_transport(&server_socket),channels={{kind=.Reliable}},invite=key,protocol_id=91}),Error.None) {return}
    defer host_destroy(server)
    attempt :: proc(t:^testing.T,server:^Host,invitation:Invitation) -> (reason:Disconnect_Reason,at:transport.Address,delivered:bool) {
        joined,error:=invite_decode(invite_encode(invitation,context.temp_allocator))
        if !testing.expect_value(t,error,Invite_Error.None) {return}
        client_socket:transport.Udp
        if !transport.udp_open(&client_socket,transport.address_ip4(0,0,0,0,0)) {testing.expect(t,false,"cannot bind a UDP socket");return}
        defer transport.udp_close(&client_socket)
        client:=new(Host)
        defer free(client)
        if !testing.expect_value(t,host_init(client,{mode=.Client,network=transport.udp_transport(&client_socket),channels={{kind=.Reliable}},invite=joined.key,protocol_id=91,connect_timeout=1}),Error.None) {return}
        defer host_destroy(client)
        addresses,count:=invite_addresses(joined)
        host_connect(client,..addresses[:count])
        reason=.Timeout
        start:=host_time(server)
        for host_time(server)-start<3 && !delivered {
            now:=host_time(server)
            host_update(client,now);host_update(server,now)
            for command in host_poll(client) {
                if command.kind==.Connected {
                    stats,_:=connection_stats(client,command.connection)
                    reason,at=.None,stats.address
                    message_send(client,command.connection,0,{1,2,3})
                }
                if command.kind==.Disconnected {return command.reason,{},false}
            }
            for command in host_poll(server) {delivered||=command.kind==.Message}
            time.sleep(time.Millisecond)
        }
        return
    }
    port:=int(server_socket.address.port)
    here,unreachable:=transport.address_ip4(127,0,0,1,port),transport.address_ip4(192,0,2,1,port) // a documentation address
    invited:=test_invited(key)
    for invitation in ([2]Invitation{{here,unreachable,{},invited},{unreachable,here,{},invited}}) {
        reason,at,delivered:=attempt(t,server,invitation)
        testing.expectf(t,at==here && delivered,"%v: %v at %v, a message delivered: %v",invitation,reason,at,delivered)
    }
    other_secret,other_key:=invited,test_invited(test_key(0x2b3c4d5f))
    other_secret.secret+=1
    for wrong,i in ([2]Invite_Key{other_secret,other_key}) {
        reason,_,delivered:=attempt(t,server,{here,{},{},wrong})
        testing.expect(t,reason==(i==0?.Unauthorized:.Connect_Timeout) && !delivered)
    }
}

// An invitation carries the address of this machine on its network, never a link-local one, and the one
// its router mapped.
@(test)
an_invitation_carries_the_addresses_of_this_machine :: proc(t:^testing.T) {
    lan:=transport.address_local(.IP4,27500)
    testing.expect(t,lan.kind==.IP4 && lan.port==27500 && !(lan.ip[0]==169 && lan.ip[1]==254))
    key:=test_key(7)
    invitation:=invite_make(key,27500)
    testing.expect(t,invitation.lan==lan && invitation.public.kind==.None && invitation.key==test_invited(key))
    mapping:=transport.Port_Mapping{status={phase=.Mapped,method=.PCP,external=transport.address_ip4(8,8,8,8,37500)}}
    before:=invitation.ipv6
    invitation=invite_make(key,27500,&mapping)
    testing.expect_value(t,invitation.ipv6,before)
    testing.expect(t,invitation.lan==lan && invitation.public==mapping.status.external)
}
