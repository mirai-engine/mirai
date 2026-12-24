package mirai_net

import "core:crypto/ed25519"
import "core:strings"
import "core:testing"
import "mirai:transport"

@(test)
match_admission :: proc(t:^testing.T) {
    seed,hub:=transport.Key{0=1},transport.Key{}
    key:ed25519.Private_Key
    if !testing.expect(t,ed25519.private_key_set_bytes(&key,seed[:])) {return}
    defer ed25519.private_key_clear(&key)
    ed25519.private_key_public_bytes(&key,hub[:])
    a:=Match_Ticket{version=1,ticket_id={0=2},match_id={0=3},game_id={0=4},release_id={0=5},
                    host_key={0=6},guest_session_key={0=7},epoch=0x102,expires_at=0x304,is_guest=1}
    payload:=ticket_payload(a)
    ed25519.sign(&key,payload[:],a.signature[:])
    bytes:=ticket_bytes(a)
    testing.expect(t,bytes[130]==2 && bytes[131]==1 && bytes[138]==4 && bytes[146]==1)
    text:=ticket_encode(a,context.temp_allocator)
    b,ok:=ticket_decode(text)
    if !testing.expect(t,ok && b==a && len(text)==303) {return}
    testing.expect(t,ticket_verify(b,hub,{0=6},{0=4},{0=5},258,771))
    testing.expect(t,!ticket_verify(b,hub,{0=6},{0=4},{0=5},259,771))
    testing.expect(t,!ticket_verify(b,hub,{0=6},{0=4},{0=5},258,772))
    testing.expect(t,!ticket_verify(b,hub,{0=1},{0=4},{0=5},258,771))
    testing.expect(t,!ticket_verify(b,hub,{0=6},{0=1},{0=5},258,771))
    testing.expect(t,!ticket_verify(b,hub,{0=6},{0=4},{0=1},258,771))
    testing.expect(t,!ticket_verify(b,{0=1},{0=6},{0=4},{0=5},258,771))
    b.guest_session_key[1]=1
    testing.expect(t,!ticket_verify(b,hub,{0=6},{0=4},{0=5},258,771))
    for bad in ([]string{"",text[:302],strings.concatenate({text,"="},context.temp_allocator),
                         strings.concatenate({text[:302],"!"},context.temp_allocator)}) {
        _,decoded:=ticket_decode(bad)
        testing.expect(t,!decoded)
    }
    for at in ([]int{0,146,147}) {
        bad:=bytes
        bad[at]=2
        _,valid:=ticket_from_bytes(bad[:])
        testing.expect(t,!valid)
    }
    ledger:Ticket_Ledger
    testing.expect(t,ticket_consume(&ledger,a.ticket_id,772,771))
    testing.expect(t,!ticket_consume(&ledger,a.ticket_id,772,771))
    testing.expect(t,!ticket_consume(&ledger,{0=3},771,771))
    for i in 1..<256 {testing.expect(t,ticket_consume(&ledger,{0=2,1=u8(i)},780,771))}
    testing.expect(t,!ticket_consume(&ledger,{0=5},800,771))
    testing.expect(t,ticket_consume(&ledger,{0=5},800,772))
    testing.expect(t,!ticket_consume(&ledger,a.ticket_id,772,771))
}

// The join filter refuses before anything is made, and a client that insists is told so again.
@(test)
a_join_filter_refuses_who_comes :: proc(t:^testing.T) {
    w:Test_World
    test_world_init(&w,2)
    defer test_world_destroy(&w)
    deny:=Join_Filter{check=proc(data:rawptr,identity:bool) -> bool {return false}}
    key:=test_key(1)
    server:=test_host(&w,{mode=.Server,join_filter=deny,invite=key})
    client:=test_host(&w,{mode=.Client,invite=test_invited(key)})
    if !testing.expect(t,server!=nil && client!=nil) {return}
    for attempt in 1..=2 {
        host_connect(client,transport.address_memory(0))
        reason:Disconnect_Reason
        for _ in 0..<120 {
            test_step(&w)
            testing.expect_value(t,len(host_poll(server)),0)
            for command in host_poll(client) {reason=command.reason}
            if reason!=.None {break}
        }
        testing.expect_value(t,reason,Disconnect_Reason.Unauthorized)
        testing.expect(t,host_stats(server).handshakes_refused>=u64(attempt))
    }
}
