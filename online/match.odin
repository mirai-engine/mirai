package online

import "core:crypto/ed25519"
import "mirai:kai"
import wire "mirai:net"
import "mirai:transport"

Match_Id :: distinct [16]u8
Ticket_Id :: distinct [16]u8
MATCH_TICKET_VERSION :: wire.TICKET_VERSION
MATCH_TICKET_SECONDS :: 30
MATCH_LEASE_SECONDS :: 90
MATCH_PENDING :: wire.PLAY_PENDING
Match_Lease :: wire.Play_Lease
Match_Op :: wire.Play_Msg
match_lease_verify :: wire.play_lease_verify
Match_Ticket :: wire.Match_Ticket
Ticket_Ledger :: wire.Ticket_Ledger

match_ticket_verify :: proc(t:^Match_Ticket,hub:kai.Key,now:i64) -> kai.Error {
    if t==nil || hub=={} || now<0 {return .Invalid_Argument}
    if t.version!=MATCH_TICKET_VERSION {return .Version}
    if t.ticket_id=={} || t.match_id=={} || t.game_id=={} || t.release_id=={} ||
       t.host_key=={} || t.guest_session_key=={} || t.epoch==0 || t.is_guest>1 ||
       (t.is_guest==1)!=(t.account_id=={}) {return .Corrupt}
    if i64(t.expires_at)<=now {return .Expired}
    if !wire.ticket_verify(t^,transport.Key(hub),t.host_key,t.game_id,t.release_id,u64(t.epoch),now) {
        return .Unauthorized
    }
    return .None
}

match_ticket_sign :: proc(t:^Match_Ticket,hub:^kai.Identity) -> kai.Error {
    if t==nil || hub==nil {return .Invalid_Argument}
    t.version=MATCH_TICKET_VERSION
    payload:=wire.ticket_payload(t^)
    t.signature=([64]u8)(kai.sign(hub,payload[:]))
    return match_ticket_verify(t,hub.key,0)
}

match_ticket_consume :: proc(t:^Match_Ticket,hub:kai.Key,now:i64,lease:^Match_Lease,guest:kai.Key,
                             ledger:^Ticket_Ledger) -> kai.Error {
    match_ticket_verify(t,hub,now) or_return
    if lease==nil || ledger==nil || lease.match_id!=t.match_id ||
       lease.host_key!=t.host_key || lease.game_id!=t.game_id ||
       lease.release_id!=t.release_id || lease.epoch!=t.epoch ||
       transport.Key(guest)!=t.guest_session_key || lease.joining_open!=1 ||
       t.is_guest==1 && lease.guests_allowed!=1 {return .Unauthorized}
    if lease.current_players>=lease.max_players {return .No_Space}
    if !wire.ticket_consume(ledger,t.ticket_id,i64(t.expires_at),now) {return .Unauthorized}
    return .None
}

match_lease_sign :: proc(kind:Match_Op,l:^Match_Lease,host:^kai.Identity) -> kai.Error {
    if l==nil || host==nil || u64(l.seq)==max(u64) {return .Invalid_Argument}
    key:ed25519.Private_Key
    defer ed25519.private_key_clear(&key)
    if !ed25519.private_key_set_bytes(&key,host.seed[:]) {return .Invalid_Argument}
    l.seq+=1
    l.host_key=transport.Key(host.key)
    if !wire.play_lease_sign(kind,l,&key) {return .Invalid_Argument}
    return .None
}
