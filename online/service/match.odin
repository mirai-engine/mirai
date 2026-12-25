package service

import "core:crypto"
import "core:crypto/hmac"
import "core:crypto/hash"
import "core:mem"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import wire "mirai:net"
import "mirai:online"
import "mirai:third_party/sqlite"
import "mirai:transport"

@(private)
Match_Live :: struct {
    id:online.Match_Id,
    token_hash:[32]u8,
    host_device,host_dh:kai.Key,
    account:kai.Principal_Id,
    ip:kai.Ip,
    game:online.Game_Id,
    release:online.Release_Id,
    epoch,seq:u64le,
    created,expires:i64,
    joinable:bool,
    pending:[online.MATCH_PENDING]struct {guest:kai.Key,expires:i64,anonymous:bool}, // admitted, by guest_dh
}

@(private)
Match_Service :: struct {
    lock:sync.Mutex,
    live:[]Match_Live,
    joins,announces:hub.Rate_Table,
}

@(private)
match_token :: proc(sv:^Service,id:online.Match_Id,created:i64) -> (token:[32]u8) {
    domain :: "MIRAI_MATCH_INVITE_KEY_V1"
    input:[len(domain)+32]u8
    copy(input[:],domain)
    copy(input[len(domain):],sv.identity.seed[:])
    key:[32]u8
    hash.hash_bytes_to_buffer(.SHA256,input[:],key[:])
    crypto.zero_explicit(&input,size_of(input))
    // A new lease after terminal retention must not revive the earlier link.
    msg:=struct #packed {id:online.Match_Id,created:i64le}{id,i64le(created)}
    hmac.sum(.SHA256,token[:],mem.ptr_to_bytes(&msg),key[:])
    crypto.zero_explicit(&key,size_of(key))
    return
}

// Under matches.lock. Prefer the newest joinable lease when several devices host.
@(private)
account_match :: proc(sv:^Service,user:kai.Principal_Id,now:i64) -> (m:online.Account_Match) {
    newest:i64
    for &x in sv.matches.live {
        if x.account!=user || x.expires<=now {continue}
        if m.joinable && !x.joinable || x.joinable==m.joinable && x.created<=newest {continue}
        m={x.id,x.game,x.release,x.joinable}
        newest=x.created
    }
    return
}

// The caller supplies only the intended match. No host capability crosses
// the account connection until the recipient reads the addressed invitation.
@(private)
match_invitation :: proc(sv:^Service,user:kai.Principal_Id,id:online.Match_Id,now:i64) -> (
    live:^Match_Live,token:string,error:authority.Error,
) {
    for &x in sv.matches.live {
        if x.id!=id {continue}
        if x.account!=user || !x.joinable || x.expires<=now {break}
        secret:=match_token(sv,id,x.created)
        if authority.secret_hash(secret)!=x.token_hash {return nil,"",.Corrupt}
        return &x,hub.id_text(secret),.None
    }
    return nil,"",.Unauthorized
}

// Under matches.lock when it has a live entry. An ended match takes its invitations with it.
@(private)
match_end :: proc(sv:^Service,id:online.Match_Id,live:^Match_Live=nil) {
    id:=id // the caller may pass that of live, cleared here
    if live!=nil {
        host:=live.account
        live^={}
        account_changed(sv,{user=host})
    }
    // The hub lock precedes the account lock, so the friends hear of it once this one is free.
    friends:=make([dynamic]kai.Principal_Id,context.temp_allocator)
    {
        a:=&sv.accounts
        sync.mutex_guard(&a.lock)
        rows,e:=sql_prepare(a.db,"DELETE FROM friend_invites WHERE match_id=? RETURNING to_user",id)
        if e!=.None {return}
        defer sqlite.finalize(rows)
        for {
            found,err:=sql_row(rows)
            if !found || err!=.None {break}
            // Out of memory, the row still goes: that friend misses only the event.
            if user,read:=sql_blob(rows,0,kai.Principal_Id);read==.None {append(&friends,user)}
        }
    }
    for user in friends {account_changed(sv,{user=user})}
}

@(private)
match_expire :: proc(sv:^Service,now:i64) {
    sync.mutex_guard(&sv.matches.lock)
    for &x in sv.matches.live {
        if x.id=={} || x.expires>now {continue}
        match_end(sv,x.id,&x)
    }
}

// Whether this is the host of a match, or a guest admitted to one that it may still come to.
@(private)
match_awaits :: proc(sv:^Service,node:transport.Key) -> bool {
    s:=&sv.matches
    sync.mutex_guard(&s.lock)
    now:=time.to_unix_seconds(time.now())
    for &x in s.live {
        if x.expires<=now {continue}
        if x.host_dh==kai.Key(node) {return true}
        for p in x.pending {if p.guest==kai.Key(node) && p.expires>now {return true}}
    }
    return false
}

// A guest finds the host of the match it was admitted to.
@(private)
match_introduces :: proc(data:rawptr,from,to:transport.Key) -> transport.Introduction_Right {
    s:=&(^Service)(data).matches
    sync.mutex_guard(&s.lock)
    now:=time.to_unix_seconds(time.now())
    for &x in s.live {
        if x.expires<=now || x.host_dh!=kai.Key(to) {continue}
        for p in x.pending {if p.guest==kai.Key(from) && p.expires>now {return .Direct}}
    }
    return .None
}

// A guest that needs the service no more leaves its place to another.
@(private)
match_leaves :: proc(sv:^Service,link:Play_Link) {
    if link.node=={} || link.device!={} {return}
    s:=&sv.matches
    sync.mutex_guard(&s.lock)
    for &x in s.live {
        for &p in x.pending {if p.guest==kai.Key(link.node) {p={}}}
    }
}

@(private)
match_host :: proc(sv:^Service,kind:wire.Play_Msg,l:^wire.Play_Lease,device:kai.Key,peer:kai.Ip) -> (
    reply:wire.Play_Leased,error:authority.Error,
) {
    id:=online.Match_Id(l.match_id)
    if id=={} {return {},.Invalid_Argument}
    account,revoked:=authority.resolve(sv.backing.accounts,device)
    if revoked {return {},.Unauthorized}
    if host:=kai.Key(l.host_key);device!=host {
        if _,inactive:=authority.resolve(sv.backing.accounts,host);inactive {
            return {},.Unauthorized
        }
    }
    s:=&sv.matches
    sync.mutex_lock(&s.lock)
    defer sync.mutex_unlock(&s.lock)
    now:=time.to_unix_seconds(time.now())
    live,spare:^Match_Live
    ip:=hub.rate_ip(peer)
    by_ip,by_account,by_release:=0,0,0
    for &x in s.live {
        if x.id==id {live=&x;continue}
        if x.expires<=now {
            if x.id!={} {match_end(sv,x.id,&x)}
            spare=&x
            continue
        }
        if kind!=.Announce {continue}
        if x.account==account {by_account+=1}
        if x.ip==ip {by_ip+=1}
        if x.game==online.Game_Id(l.game_id) && x.release==online.Release_Id(l.release_id) {by_release+=1}
    }
    if live!=nil && l.seq<=live.seq {return {},.Stale}
    if kind==.Announce {
        if !hub.rate_take(&s.announces,ip,now,60,16) || by_release>=512 ||
           by_ip>=(account=={}?2:4) || account!={} && by_account>=4 {
            return {},.Busy
        }
        if live==nil {live=spare}
        if live==nil {return {},.Busy}
        prior,_,e:=match_read(sv.backing,id)
        if e!=.None && e!=.Missing {return {},e}
        reply.invite_token=match_token(sv,id,e==.Missing?now:i64(prior.created_at))
    } else if kind!=.Close && live==nil {return {},.Missing}
    hash:=authority.secret_hash(reply.invite_token)
    m:=match_update(sv.backing,kind,l,now,hash) or_return
    reply.expires_at=m.expires_at
    if kind==.Close {
        match_end(sv,id,live)
        return
    }
    previous:=live.account
    joinable:=match_admit_check(&m,now,false)==.None
    changed:=live.id!=id || live.epoch!=m.epoch || live.joinable!=joinable ||
             live.expires<=now || kind==.Announce && previous!=account
    live.created,live.joinable=i64(m.created_at),joinable
    live.seq=l.seq
    if live.id!=m.match_id || live.epoch!=m.epoch || m.joining_open==0 {
        live.pending={}
    }
    if m.guests_allowed==0 {
        for &p in live.pending {if p.anonymous {p={}}}
    }
    live.id,live.epoch,live.expires,live.host_dh=m.match_id,m.epoch,i64(m.expires_at),m.host_dh
    if kind==.Announce {
        live.host_device,live.account,live.ip=device,account,ip
        live.game,live.release=m.game_id,m.release_id
    }
    live.token_hash=m.invite_token_hash
    if changed {
        account_changed(sv,{user=live.account})
        if previous!=live.account {account_changed(sv,{user=previous})}
    }
    return
}

@(private)
Match_Status :: struct {m:Match,entry:Release_Entry}

// Resolve the durable lease again at admission. Nobody is introduced to a host until it reannounces.
@(private)
match_play :: proc(sv:^Service,q:wire.Play_Join,ip:kai.Ip,admit:^wire.Play_Admission=nil,
                   device:=kai.Key{}) -> (
    status:Match_Status,error:authority.Error,
) {
    s:=&sv.matches
    sync.mutex_lock(&s.lock)
    defer sync.mutex_unlock(&s.lock)
    now:=time.to_unix_seconds(time.now())
    if admit!=nil && !hub.rate_take(&s.joins,hub.rate_ip(ip),now,60,12) {return {},.Busy}
    hash:=authority.secret_hash(q.invite_token)
    for &x in s.live {
        if x.expires<=now || x.token_hash!=hash {continue}
        m,_:=match_read(sv.backing,x.id) or_return
        if m.invite_token_hash!=hash || m.epoch!=x.epoch {return {},.Missing}
        match_active(&m,now) or_return
        entry:=public_release(sv.backing,m.game_id,m.release_id) or_return
        status={m,entry}
        if admit==nil {return}
        if q.guest_dh=={} {return {},.Invalid_Argument}
        user:kai.Principal_Id
        {
            a:=&sv.accounts
            sync.mutex_lock(&a.lock)
            defer sync.mutex_unlock(&a.lock)
            bound,revoked:=device_binding(a.db,device) or_return
            if !revoked {user=bound}
            match_admit_check(&m,now,user=={}) or_return
            for host in ([2]kai.Key{m.host_key,x.host_device}) {
                if host=={} {continue}
                owner,inactive:=device_binding(a.db,host) or_return
                if inactive || owner!={} && user!={} && (blocked(a.db,owner,user) or_return) {
                    return {},.Unauthorized
                }
            }
        }
        slot:=-1
        for p,i in x.pending {
            if p.guest==kai.Key(q.guest_dh) {slot=i;break}
            if p.expires<=now {slot=i}
        }
        if slot<0 {return {},.Busy}
        expires:=min(i64(m.expires_at),now+online.MATCH_TICKET_SECONDS)
        ticket:=online.Match_Ticket{match_id=([16]u8)(m.match_id),game_id=([16]u8)(m.game_id),
            release_id=([16]u8)(m.release_id),host_key=([32]u8)(m.host_key),
            guest_session_key=([32]u8)(q.guest_dh),epoch=m.epoch,
            expires_at=i64le(expires),is_guest=u8(user=={}),account_id=([16]u8)(user)}
        crypto.rand_bytes(ticket.ticket_id[:])
        if online.match_ticket_sign(&ticket,&sv.identity)!=.None {return {},.Io}
        x.pending[slot]={kai.Key(q.guest_dh),expires,user=={}}
        admit^={ticket,transport.Key(m.host_dh)}
        return
    }
    return {},.Missing
}
