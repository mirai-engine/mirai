package mirai_net

import "core:crypto/ed25519"
import "core:encoding/base64"
import "core:mem"
import "mirai:transport"

TICKET_VERSION :: 1
TICKET_BYTES :: 227
TICKET_DOMAIN :: "MIRAI_MATCH_TICKET_V1"

// Canonical wire record, also the entire claim of a guest.
Match_Ticket :: struct #packed {
    version:u16le,
    ticket_id,match_id,game_id,release_id:[16]u8,
    host_key,guest_session_key:transport.Key, // Ed25519 match key and X25519 initiator
    epoch:u64le,
    expires_at:i64le, // Unix seconds
    is_guest:u8,
    account_id:[16]u8,
    signature:[64]u8,
}

#assert(size_of(Match_Ticket)==TICKET_BYTES && TICKET_BYTES<=CLAIM_BYTES)
#assert(offset_of(Match_Ticket,signature)==163)

ticket_bytes :: proc(t:Match_Ticket) -> [TICKET_BYTES]u8 {
    return transmute([TICKET_BYTES]u8)t
}

ticket_payload :: proc(t:Match_Ticket) -> (payload:[len(TICKET_DOMAIN)+163]u8) {
    record:=ticket_bytes(t)
    copy(payload[:],TICKET_DOMAIN)
    copy(payload[len(TICKET_DOMAIN):],record[:163])
    return
}

@(private)
ticket_valid :: proc(t:Match_Ticket) -> bool {
    return t.version==TICKET_VERSION && t.ticket_id!={} && t.match_id!={} &&
           t.game_id!={} && t.release_id!={} && t.host_key!={} && t.guest_session_key!={} &&
           t.epoch>0 && t.expires_at>0 && t.is_guest<=1 && (t.is_guest==1)==(t.account_id=={}) &&
           t.signature!={}
}

ticket_encode :: proc(t:Match_Ticket,allocator:=context.allocator) -> string {
    if !ticket_valid(t) {return ""}
    record:=ticket_bytes(t)
    text,err:=base64.encode(record[:],base64.ENC_URL_TABLE,allocator,{.No_Padding})
    return err==nil?text:""
}

ticket_from_bytes :: proc(bytes:[]u8) -> (t:Match_Ticket,ok:bool) {
    if len(bytes)!=TICKET_BYTES {return}
    copy(mem.ptr_to_bytes(&t),bytes)
    if !ticket_valid(t) {return {},false}
    return t,true
}

ticket_decode :: proc(text:string) -> (Match_Ticket,bool) {
    if len(text)!=(TICKET_BYTES*8+5)/6 {return {},false}
    record:[TICKET_BYTES]u8
    bytes,err:=base64.decode_into_buf(record[:],text,base64.DEC_URL_TABLE,{.Strict,.No_Padding})
    if err!=nil {return {},false}
    return ticket_from_bytes(bytes)
}

ticket_verify :: proc(t:Match_Ticket,hub_public_key,expected_host_key:transport.Key,
                      expected_game_id,expected_release_id:[16]u8,min_epoch:u64,now:i64) -> bool {
    if !ticket_valid(t) || now<0 || i64(t.expires_at)<=now || u64(t.epoch)<min_epoch ||
       t.host_key!=expected_host_key || t.game_id!=expected_game_id ||
       t.release_id!=expected_release_id || hub_public_key=={} {return false}
    public:ed25519.Public_Key
    key,sig:=hub_public_key,t.signature
    payload:=ticket_payload(t)
    return ed25519.public_key_set_bytes(&public,key[:]) && ed25519.verify(&public,payload[:],sig[:])
}

Ticket_Ledger :: struct {
    entries:[256]struct {id:[16]u8,expires_at:i64},
    last_now:i64,
}

// Only after ticket_verify and proof of the session key. Never evict a live entry,
// even on overflow or a backwards wall clock adjustment.
ticket_consume :: proc(ledger:^Ticket_Ledger,ticket_id:[16]u8,expires_at,now:i64) -> bool {
    if ledger==nil || ticket_id=={} || now<ledger.last_now || expires_at<=now {return false}
    ledger.last_now=now
    free:=-1
    for entry,i in ledger.entries {
        if entry.id==ticket_id {return false}
        if free<0 && entry.expires_at<=now {free=i}
    }
    if free<0 {return false}
    ledger.entries[free]={ticket_id,expires_at}
    return true
}
