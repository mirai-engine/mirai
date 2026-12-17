package authority

import "core:strings"
import "mirai:kai"

MATCH_PREFIX :: "matches/"

Match :: struct #packed {
    match_id:kai.Match_Id,
    invite_token_hash:[32]u8,
    game_id:kai.Game_Id,
    release_id:kai.Release_Id,
    host_key,host_dh:kai.Key,
    epoch,seq:u64le,
    max_players,current_players:u16le,
    guests_allowed,joining_open,closed,revoked:u8,
    created_at,expires_at:i64le, // Unix seconds
}

@(private)
match_name :: proc(id:kai.Match_Id) -> string {
    mid:=id
    buf:[32]u8
    return strings.concatenate({MATCH_PREFIX,kai.hex_text(mid[:],buf[:])},context.temp_allocator)
}

match_of_bytes :: proc(bytes:[]u8) -> (m:Match,error:Error) {
    body:=body_of(bytes,.Match) or_return
    if len(body)!=size_of(Match)+32 {return {},.Corrupt}
    r:=kai.Reader{data=body}
    m=kai.read_value(&r,Match)
    if kai.read_value(&r,[32]u8)!=release_checksum(bytes[:len(bytes)-32]) ||
       m.match_id=={} || m.invite_token_hash=={} || m.game_id=={} || m.release_id=={} ||
       m.host_key=={} || m.host_dh=={} || m.epoch==0 || m.seq==0 || m.max_players==0 ||
       m.current_players>m.max_players || m.guests_allowed>1 || m.joining_open>1 ||
       m.closed>1 || m.revoked>m.closed || m.closed+m.joining_open>1 ||
       m.created_at<=0 || m.expires_at<=m.created_at ||
       i64(m.expires_at)>max(i64)/1_000_000_000 {return {},.Corrupt}
    return
}

match_read :: proc(b:Backing,id:kai.Match_Id) -> (m:Match,v:Version,error:Error) {
    if id=={} {return {},{},.Invalid_Argument}
    bytes,version:=b.get(b.data,match_name(id),context.temp_allocator) or_return
    m=match_of_bytes(bytes) or_return
    if m.match_id!=id {return {},{},.Corrupt}
    return m,version,.None
}

match_active :: proc(m:^Match,now:i64) -> Error {
    if m==nil || now<i64(m.created_at) {return .Invalid_Argument}
    if m.closed!=0 || m.revoked!=0 {return .Gone}
    if now>=i64(m.expires_at) {return .Expired}
    return .None
}

match_admit_check :: proc(m:^Match,now:i64,is_guest:bool) -> Error {
    match_active(m,now) or_return
    if m.joining_open!=1 || is_guest && m.guests_allowed!=1 {return .Unauthorized}
    if m.current_players>=m.max_players {return .Too_Large}
    return .None
}

// A channel becoming public must not expose an older private artifact.
public_release :: proc(b:Backing,game:kai.Game_Id,id:kai.Release_Id={}) -> (
    entry:Release_Entry,error:Error,
) {
    entry=release_get(b,game,{},id) or_return
    if entry.visibility!=.Public {return {},.Unauthorized}
    if entry.version!=kai.RELEASE_VERSION {return {},.Missing}
    return
}

// Only announce creates a lease. Sequence numbers survive a service restart.
match_update :: proc(b:Backing,kind:kai.Match_Op,l:^kai.Match_Lease,now:i64,
                     token_hash:[32]u8={}) -> (result:Match,error:Error) {
    if now<=0 || now>max(i64)/1_000_000_000-kai.MATCH_LEASE_SECONDS {return {},.Invalid_Argument}
    if !kai.match_lease_verify(kind,l) {return {},.Unauthorized}
    id,game,release:=kai.Match_Id(l.match_id),kai.Game_Id(l.game_id),kai.Release_Id(l.release_id)
    host,dh:=kai.Key(l.host_key),kai.Key(l.host_dh)
    for _ in 0..<UPDATE_TRIES {
        m,v,e:=match_read(b,id)
        if e==.Missing && kind==.Announce {
            if token_hash=={} {return {},.Invalid_Argument}
            m={match_id=id,invite_token_hash=token_hash,game_id=game,
               release_id=release,host_key=host,host_dh=dh,
               max_players=l.max_players,created_at=i64le(now)}
        } else {
            if e!=.None {return {},e}
            if m.host_key!=host {return {},.Unauthorized}
            match_active(&m,now) or_return
            if l.epoch<m.epoch || l.seq<=m.seq {return {},.Stale}
            if kind==.Announce && (game!=m.game_id || release!=m.release_id ||
               l.max_players!=m.max_players || token_hash!=m.invite_token_hash ||
               l.epoch==m.epoch && dh!=m.host_dh) {return {},.Conflict}
        }
        if kind==.Poll {
            if l.epoch!=m.epoch {return {},.Stale}
            return m,.None
        }
        m.epoch,m.seq=l.epoch,l.seq
        if kind==.Close {
            m.closed,m.revoked,m.joining_open=1,l.revoke,0
            m.expires_at=i64le(max(now,i64(m.created_at)+1))
        } else {
            if l.current_players>m.max_players {return {},.Invalid_Argument}
            if kind==.Announce {m.host_dh=dh}
            m.current_players=l.current_players
            m.guests_allowed,m.joining_open=l.guests_allowed,l.joining_open
            m.expires_at=max(m.expires_at,i64le(now+kai.MATCH_LEASE_SECONDS))
            // Pin after validating ownership and policy but before committing the lease.
            // A losing CAS may extend retention, never leave an active lease unpinned.
            x:=public_release(b,m.game_id,m.release_id) or_return
            period :: 900_000_000_000
            until:=i64(m.expires_at)*1_000_000_000
            until+=min(max(i64)-until,(period-until%period)%period)
            if i64(x.pinned_until)<until {
                release_pin(b,m.game_id,x.signing_key,m.release_id,until) or_return
            }
        }
        w:=doc_writer(.Match,context.temp_allocator)
        kai.write_value(&w,m)
        kai.write_value(&w,release_checksum(w.data[:]))
        e=save(b,match_name(m.match_id),&w,v)
        if e!=.Conflict {return m,e}
    }
    return {},.Busy
}
