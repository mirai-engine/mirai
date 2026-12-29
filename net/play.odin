package mirai_net

import "core:crypto/ed25519"
import "core:encoding/base64"
import "core:mem"
import cnet "core:net"
import "core:strings"
import "core:time"
import "mirai:std/base"
import "mirai:transport"

// What a game says to the Play service, which keeps the matches that take players by a code. A host
// announces its match under a lease it signs and renews; a guest gives the code of one and gets a ticket
// for it. A device of an account also asks which of its friends are online, and invites them to the match
// it hosts; who is a friend and who may invite is for the service to say. The service is an endpoint of
// the transport, known by its Ed25519 key. A request is one message of a stream, its answer the next one
// the other way (Play_Client), and who asks signs with its device's key. The host that carries the match
// connects to it too, as its coordinator (host_coordinate) and with PLAY_MATCH as its claim, and the
// service introduces the host of a match to the guests it admitted.

PLAY_PROTOCOL :: "mirai-play/4"
PLAY_MATCH :: "match"
PLAY_PENDING :: 16 // guests admitted to a match at once
PLAY_TIMEOUT :: 3*time.Second
PLAY_FRIENDS :: 64 // online friends an answer names
PLAY_HANDLE_BYTES :: 25 // with its terminator

Play_Msg :: enum u8 {Announce,Renew,Close,Join,Inspect,Friends,Invite}
Play_Status :: enum u8 {Ok,Invalid,Unauthorized,Full,Busy,Missing,Expired,Gone,Stale,Failed}

play_problem :: proc(status:Play_Status) -> string {
    switch status {
    case .Missing,.Expired,.Gone,.Stale: return "Match ended or code expired. Ask for a new code."
    case .Unauthorized: return "Joining is closed or this match requires an account."
    case .Full: return "Match full. Wait for a player to leave."
    case .Busy: return "Play is busy. Try again in a minute."
    case .Invalid: return "Invalid match. Check the game version and code."
    case .Ok,.Failed: return "Cannot reach Play. Check your connection and retry."
    }
    return ""
}

// Its host signs all that comes before the signature, for the message it goes in.
Play_Lease :: struct #packed {
    match_id,game_id,release_id:[16]u8,
    host_key,host_dh:transport.Key, // Ed25519, and the identity of its Host
    epoch,seq:u64le,
    max_players,current_players:u16le,
    guests_allowed,joining_open,revoke:u8,
    signature:[64]u8,
}
Play_Leased :: struct #packed {invite_token:transport.Key,expires_at:i64le} // the token only when announced
Play_Join :: struct #packed {invite_token,guest_dh:transport.Key}
Play_Admission :: struct #packed {ticket:Match_Ticket,host_dh:transport.Key}
// Read-only resolution for launchers. No ticket before admission.
Play_Preview :: struct #packed {game_id,release_id,match_id:[16]u8}
Play_Friend :: struct #packed {
    user_id:[16]u8,
    handle:[PLAY_HANDLE_BYTES]u8, // ASCII letters, digits, '-' and '_', then zeros
}
// The accepted friends that are online of the account of who asks, by handle: the first PLAY_FRIENDS of
// online.
Play_Friends :: struct #packed {online:u16le,list:[PLAY_FRIENDS]Play_Friend}
Play_Invite :: struct #packed {user_id,match_id:[16]u8} // a friend, to the match the account of who asks hosts

// A request or its answer: the message, the status and one record. The service verifies the signature of
// a lease, and that its seq grows, before it applies it.
Play_Frame :: struct {
    msg:Play_Msg,
    status:Play_Status,
    lease:Play_Lease,
    join:Play_Join, // also of Inspect, without guest_dh
    leased:Play_Leased,
    admission:Play_Admission,
    preview:Play_Preview,
    friends:Play_Friends,
    invite:Play_Invite,
}
PLAY_FRAME_BYTES :: 2+size_of(Play_Friends) // the largest record

@(private)
play_record :: proc(f:^Play_Frame,reply:bool) -> (record:[]u8,valid:bool) {
    if f.msg>max(Play_Msg) || f.status>max(Play_Status) || !reply && f.status!=.Ok {return}
    if f.status!=.Ok {return nil,true}
    switch f.msg {
    case .Announce,.Renew,.Close:
        if !reply {return mem.ptr_to_bytes(&f.lease),play_lease_valid(f.msg,&f.lease)}
        if f.msg==.Close {return nil,true}
        return mem.ptr_to_bytes(&f.leased),f.leased.expires_at>0 && (f.leased.invite_token!={})==(f.msg==.Announce)
    case .Join:
        if !reply {return mem.ptr_to_bytes(&f.join),f.join.invite_token!={} && f.join.guest_dh!={}}
        return mem.ptr_to_bytes(&f.admission),ticket_valid(f.admission.ticket) && f.admission.host_dh!={}
    case .Inspect:
        if !reply {return f.join.invite_token[:],f.join.invite_token!={}}
        return mem.ptr_to_bytes(&f.preview),f.preview.game_id!={} && f.preview.release_id!={} && f.preview.match_id!={}
    case .Friends:
        if !reply {return nil,true}
        return mem.ptr_to_bytes(&f.friends),play_friends_valid(&f.friends)
    case .Invite:
        if reply {return nil,true}
        return mem.ptr_to_bytes(&f.invite),f.invite.user_id!={} && f.invite.match_id!={}
    }
    return
}
// nil: a field is out of range.
play_encode :: proc(f:^Play_Frame,reply:bool,out:^[PLAY_FRAME_BYTES]u8) -> []u8 {
    record,valid:=play_record(f,reply)
    if !valid {return nil}
    out[0],out[1]=u8(f.msg),u8(f.status)
    return out[:2+copy(out[2:],record)]
}
play_decode :: proc(f:^Play_Frame,reply:bool,data:[]u8) -> bool {
    if len(data)<2 || data[0]>u8(max(Play_Msg)) || data[1]>u8(max(Play_Status)) {return false}
    f^={msg=Play_Msg(data[0]),status=Play_Status(data[1])}
    record,_:=play_record(f,reply)
    if len(record)!=len(data)-2 {return false}
    copy(record,data[2:])
    valid:bool
    _,valid=play_record(f,reply)
    return valid
}

// The friends an answer names.
play_friends :: proc(f:^Play_Friends) -> []Play_Friend {return f.list[:min(int(f.online),PLAY_FRIENDS)]}
@(private)
play_friends_valid :: proc(f:^Play_Friends) -> bool {
    named:=play_friends(f)
    for &x in named {
        handle:=base.text_get(x.handle[:])
        if x.user_id=={} || handle=="" || len(handle)==PLAY_HANDLE_BYTES {return false}
        for c in transmute([]u8)handle {
            switch c {
            case 'a'..='z','A'..='Z','0'..='9','-','_':
            case: return false
            }
        }
        for c in x.handle[len(handle):] {if c!=0 {return false}}
    }
    for x in f.list[len(named):] {if x!={} {return false}}
    return true
}

@(private)
play_lease_valid :: proc(msg:Play_Msg,l:^Play_Lease) -> bool {
    return l.match_id!={} && l.game_id!={} && l.release_id!={} && l.host_key!={} && l.host_dh!={} &&
           l.epoch>0 && l.seq>0 && l.max_players>0 && l.current_players<=l.max_players &&
           l.guests_allowed<=1 && l.joining_open<=1 && l.revoke<=(msg==.Close?1:0)
}
@(private) PLAY_LEASE_LABEL :: PLAY_PROTOCOL+" lease "
@(private)
play_lease_payload :: proc(msg:Play_Msg,l:^Play_Lease) -> (payload:[len(PLAY_LEASE_LABEL)+1+offset_of(Play_Lease,signature)]u8) {
    copy(payload[:],PLAY_LEASE_LABEL)
    payload[len(PLAY_LEASE_LABEL)]=u8(msg)
    copy(payload[len(PLAY_LEASE_LABEL)+1:],mem.ptr_to_bytes(l))
    return
}
play_lease_sign :: proc(msg:Play_Msg,l:^Play_Lease,key:^ed25519.Private_Key) -> bool {
    if key==nil || key^=={} || l==nil || msg>.Close || !play_lease_valid(msg,l) {return false}
    public:transport.Key
    ed25519.private_key_public_bytes(key,public[:])
    if public!=l.host_key {return false}
    payload:=play_lease_payload(msg,l)
    ed25519.sign(key,payload[:],l.signature[:])
    return true
}
play_lease_verify :: proc(msg:Play_Msg,l:^Play_Lease) -> bool {
    if l==nil || msg>.Close || !play_lease_valid(msg,l) {return false}
    public:ed25519.Public_Key
    payload:=play_lease_payload(msg,l)
    return ed25519.public_key_set_bytes(&public,l.host_key[:]) && ed25519.verify(&public,payload[:],l.signature[:])
}

// A connection to the Play service, on a socket of its own. Its calls wait for the answer, so they belong
// on a thread that may block, and it stays where play_open found it.
Play_Client :: struct {
    udp:transport.Udp,
    endpoint:transport.Endpoint,
    link:transport.Connection,
    stream:transport.Stream,
}

// service: the Ed25519 key it proves. seed: of the one this end signs with.
play_open :: proc(c:^Play_Client,address:transport.Address,service,seed:transport.Key,timeout:=PLAY_TIMEOUT) -> bool {
    c^={}
    key,usable:=transport.identity_key(service)
    pair:=transport.key_pair()
    claim,signed:=transport.identity_sign(seed,pair.public,PLAY_PROTOCOL)
    if !usable || !signed || !transport.udp_open_any(&c.udp,0) {return false}
    if transport.endpoint_init(&c.endpoint,{
        transport=transport.udp_transport(&c.udp),protocol=PLAY_PROTOCOL,identity=pair,
        max_connections=1,max_streams=1,stream_bytes=4<<10,connect_timeout=time.duration_seconds(timeout),
    }) {
        error:transport.Error
        c.link,error=transport.endpoint_connect(&c.endpoint,{peer=key,claim=claim[:],addresses={address}})
        if error==nil && play_wait(c,.Connected,timeout) {
            c.stream,error=transport.stream_open(&c.endpoint,c.link)
            if error==nil {return true}
        }
    }
    play_close(c)
    return false
}
// Sends the request in f, and takes its answer to f. False when none came: nothing more can be asked.
play_ask :: proc(c:^Play_Client,f:^Play_Frame,timeout:=PLAY_TIMEOUT) -> bool {
    buffer:[PLAY_FRAME_BYTES]u8
    asked:=f.msg
    request:=play_encode(f,false,&buffer)
    if request==nil || transport.stream_send_message(&c.endpoint,c.stream,request)!=nil {return false}
    until:=time.tick_add(time.tick_now(),timeout)
    for {
        reply,whole,end,error:=transport.stream_read_message(&c.endpoint,c.stream,buffer[:])
        if whole {return play_decode(f,true,reply) && f.msg==asked}
        if end || error!=nil && error!=.Gone || !play_wait(c,.Stream,time.tick_diff(time.tick_now(),until)) {return false}
    }
}
play_close :: proc(c:^Play_Client) {
    if len(c.endpoint.slots)>0 {transport.endpoint_destroy(&c.endpoint)}
    transport.udp_close(&c.udp)
    c^={}
}
// Updates the endpoint until an event of the kind comes.
@(private)
play_wait :: proc(c:^Play_Client,kind:transport.Event_Kind,timeout:time.Duration) -> bool {
    started:=time.tick_now()
    for time.tick_since(started)<timeout {
        for event in transport.endpoint_update(&c.endpoint,f64(time.tick_now()._nsec)/f64(time.Second)) {
            if event.kind==kind || kind==.Stream && event.kind==.Opened {return true}
            if event.kind==.Disconnected {return false}
        }
        left:=time.duration_seconds(timeout-time.tick_since(started))
        transport.udp_wait(&c.udp,min(transport.endpoint_due(&c.endpoint),left))
    }
    return false
}

Play_Join_Code :: struct {service:[257]u8,hub_key,token:transport.Key}

play_service_valid :: proc(service:string) -> bool {
    if len(service)<3 || len(service)>256 {return false}
    at:=strings.last_index(service,":")
    if at<=0 || len(service)-at>6 {return false}
    for c in service[at+1:] {if c<'0' || c>'9' {return false}}
    name,port,ok:=cnet.split_port(service)
    if !ok || port<=0 || port>65535 || name=="" {return false}
    if service[0]=='[' {
        ep,valid:=cnet.parse_endpoint(service)
        _,ipv6:=ep.address.(cnet.IP6_Address)
        return valid && ipv6 && ep.port==port
    }
    for label in strings.split_iterator(&name,".") {
        if len(label)==0 || len(label)>63 || label[0]=='-' || label[len(label)-1]=='-' {
            return false
        }
        for c in label {
            if !(c>='a' && c<='z' || c>='A' && c<='Z' || c>='0' && c<='9' || c=='-') {
                return false
            }
        }
    }
    return service[at-1]!='.'
}

// Base64url(service ASCII || hub key || invitation token), no padding.
play_code_encode :: proc(code:Play_Join_Code,allocator:=context.allocator) -> string {
    c:=code
    name:=base.text_get(c.service[:])
    if !play_service_valid(name) || c.hub_key=={} || c.token=={} {return ""}
    raw:[320]u8
    n:=copy(raw[:],name)
    n+=copy(raw[n:],c.hub_key[:])
    n+=copy(raw[n:],c.token[:])
    text,e:=base64.encode(raw[:n],base64.ENC_URL_TABLE,allocator,{.No_Padding})
    return e==nil?text:""
}

play_code_decode :: proc(text:string) -> (c:Play_Join_Code,ok:bool) {
    if len(text)<90 || len(text)>427 || len(text)%4==1 {return}
    for b in text {
        if !(b>='a' && b<='z' || b>='A' && b<='Z' || b>='0' && b<='9' || b=='-' || b=='_') {
            return
        }
    }
    raw:[321]u8
    data,e:=base64.decode_into_buf(raw[:],text,base64.DEC_URL_TABLE,{.Strict,.No_Padding})
    n:=len(data)-64
    if e!=nil || n<3 || n>256 || !play_service_valid(string(data[:n])) {return}
    copy(c.service[:],data[:n])
    copy(c.hub_key[:],data[n:][:32])
    copy(c.token[:],data[n+32:])
    return c,c.hub_key!={} && c.token!={}
}
