package multiplayer

import "core:strings"
import "core:time"
import "core:unicode"
import "core:unicode/utf8"
import wire "mirai:net"
import "mirai:transport"

PLAYER_NAME_BYTES :: 129 // up to 32 UTF-8 code points and a terminator

Guest_Profile :: struct {
    display_name:[PLAYER_NAME_BYTES]u8,
    discriminator:[4]u8,
    is_guest:bool,
    account_id:[16]u8,
}

guest_profile :: proc(name:string,session:u16,account_id:[16]u8={}) -> (p:Guest_Profile) {
    p.account_id,p.is_guest=account_id,account_id=={}
    digits:="0123456789ABCDEF"
    for &digit,i in p.discriminator {digit=digits[(session>>uint(12-4*i))&15]}
    n,count:=0,0
    for r in strings.trim_space(name) {
        if r==0xfffd || !unicode.is_print(r) || n==0 && unicode.is_space(r) {continue}
        bytes,w:=utf8.encode_rune(r)
        n+=copy(p.display_name[n:],bytes[:w])
        count+=1
        if count==32 {break}
    }
    for n>0 && p.display_name[n-1]==' ' {n-=1;p.display_name[n]=0}
    if n==0 {copy(p.display_name[:],"Guest")}
    return
}

@(private)
join_allowed :: proc(data:rawptr,identity:bool) -> bool {
    s:=(^Net_Session)(data)
    if s.joining_closed {return false}
    if s.online!=nil {return identity && !s.online.revoked && !s.online.closed}
    return !s.account_only
}

@(private)
match_authorize :: proc(data:rawptr,peer:transport.Key,claim:[]u8) -> wire.Authorization {
    s:=(^Net_Session)(data)
    // Multiplayer calls host_update inline and never worker_start. Admission, the ticket
    // ledger and frame-side policy changes therefore have the same single writer.
    assert(s.host.worker==nil)
    m:=s.online
    now:=time.time_to_unix(time.now())
    if m==nil || !join_allowed(s,true) || now>=m.expires_at {return {}}
    t,ok:=wire.ticket_from_bytes(claim)
    if !ok || t.match_id!=m.match_id || t.guest_session_key!=peer ||
       u64(t.epoch)!=m.epoch || s.account_only && t.is_guest==1 ||
       !wire.ticket_verify(t,m.hub_key,m.host_key,m.game_id,m.release_id,m.epoch,now) ||
       !wire.ticket_consume(&m.ledger,t.ticket_id,i64(t.expires_at),now) {return {}}
    return {verdict=.Accept,class=t.is_guest==1?.Anonymous:.Member}
}

host_joining_set :: proc(s:^Net_Session,open:bool) {
    if s==nil || s.mode!=.Server {return}
    if s.joining_closed==!open {return}
    s.joining_closed=!open
    if s.online!=nil {s.online.next_renew=0}
}

host_guests_allowed_set :: proc(s:^Net_Session,allowed:bool) {
    if s==nil || s.mode!=.Server {return}
    if s.account_only==!allowed {return}
    s.account_only=!allowed
    if s.online!=nil {s.online.next_renew=0}
}

host_kick :: proc(s:^Net_Session,connection:Connection,reason:Disconnect_Reason=.Kicked) -> bool {
    if s==nil || !s.host_ready || s.mode!=.Server || connection==0 {return false}
    i:=object_index(Object(connection))
    return i<len(s.server.peers) && s.server.peers[i].connection==connection &&
           wire.host_disconnect(&s.host,connection,reason)==.None
}
