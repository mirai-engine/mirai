package hub

import "core:crypto"
import "core:fmt"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"

Web_Source :: enum {Device,Passkey,Approved_Web}
Web_Approver :: struct {
    approver_source:Web_Source,
    approver_device_key:kai.Key,
    approver_passkey_id:[256]u8,
    approver_size:int,
}
Web_Grant :: struct {
    using approver:Web_Approver,
    user:kai.Principal_Id,
    source:Web_Source,
    key:kai.Key,
    passkey_id:[256]u8,
    size:int,
    created_ms,expires:i64,
}
Web_Auth :: struct {
    lock:sync.Mutex,
    tokens,sessions:map[[32]u8]Web_Grant,
}

WEB_SESSION_LIMIT :: 8192
WEB_USER_SESSION_LIMIT :: 32

// The membership mutex serializes all grants. Check capacity before writing
// a new account or rotating its recovery code.
@(private)
web_session_room :: proc(sv:^Server,now:i64,replacing:kai.Principal_Id) -> bool {
    a:=&sv.web
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    if len(a.sessions)<WEB_SESSION_LIMIT {return true}
    for _,g in a.sessions {if g.expires<=now || g.user==replacing {return true}}
    return false
}

@(private)
web_insert :: proc(sv:^Server,grant:Web_Grant,now:i64,session:bool,replace:=[32]u8{}) -> string {
    a:=&sv.web
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    table:=session?&a.sessions:&a.tokens
    if table^==nil {table^=make(map[[32]u8]Web_Grant,sv.allocator)}
    // Map removal can move an unvisited entry into the removed slot.
    expired:=make([dynamic][32]u8,context.temp_allocator)
    count:=0
    oldest:[32]u8
    first:=max(i64)
    for id,&x in table^ {
        if x.expires<=now {append(&expired,id);continue}
        if session && x.user==grant.user && id!=replace {
            count+=1
            if x.created_ms<first {first,oldest=x.created_ms,id}
        }
    }
    for id in expired {delete_key(table,id)}
    evict:=count>=WEB_USER_SESSION_LIMIT
    if len(table^)>=(session?WEB_SESSION_LIMIT:4096) && !evict && replace not_in table^ {return ""}
    secret:[32]u8
    crypto.rand_bytes(secret[:])
    if _,e:=map_insert(table,secret,grant);e!=nil {return ""}
    if evict {delete_key(table,oldest)}
    if session && replace!={} {delete_key(table,replace)}
    return id_text(secret)
}

@(private)
web_issue :: proc(sv:^Server,user:kai.Principal_Id,key:kai.Key,now:i64) -> string {
    return web_insert(sv,{user=user,key=key,created_ms=now/WEB_MS,expires=now+60*1e9},now,false)
}

@(private)
web_forget :: proc(q:^HTTP_Request) {
    id:[32]u8
    if !kai.hex_parse(q.cookie,id[:]) {return}
    a:=&q.sv.web
    sync.mutex_lock(&a.lock)
    delete_key(&a.sessions,id)
    sync.mutex_unlock(&a.lock)
}

// Approved browsers inherit revocation, never the right to approve another login.
@(private)
web_credential :: proc(g:^Web_Grant) -> Web_Approver {
    if g.source==.Approved_Web {return g.approver}
    return {g.source,g.key,g.passkey_id,g.size}
}

@(private)
web_credential_live :: proc(sv:^Server,u:^authority.User,c:Web_Approver) -> bool {
    switch c.approver_source {
    case .Approved_Web: return false
    case .Passkey:
        id:=c.approver_passkey_id
        for p in u.passkeys {
            if string(p.id)==string(id[:c.approver_size]) {return true}
        }
    case .Device:
        for d in u.devices {
            if d.key==c.approver_device_key && !d.revoked {return authority.user_of(sv.backing,d.key)==u.id}
        }
    }
    return false
}

// Consume login tokens under the same mutex as lookup. Never cache the
// authority decision for a cookie, including on long-running event streams.
@(private)
web_authenticate :: proc(q:^HTTP_Request,text:string,redeem:=false) -> bool {
    id:[32]u8
    if !kai.hex_parse(text,id[:]) {return false}
    a:=&q.sv.web
    sync.mutex_lock(&a.lock)
    grant:=redeem?a.tokens[id]:a.sessions[id]
    if redeem {delete_key(&a.tokens,id)}
    sync.mutex_unlock(&a.lock)
    if grant.expires>time.now()._nsec {
        u,e:=authority.user_read(q.sv.backing,grant.user)
        if e==.None && web_credential_live(q.sv,&u,web_credential(&grant)) {
            q.user,q.key,q.grant=u,grant.key,grant
            return true
        }
    }
    if !redeem {web_forget(q)}
    return false
}

Web_Device :: struct {key,name:string,revoked:bool}
Web_Passkey :: struct {id,name:string,added_at:i64}
Web_User :: struct {id,handle,name:string,devices:[]Web_Device,passkeys:[]Web_Passkey}
@(private)
web_user :: proc(u:^authority.User) -> (out:Web_User) {
    out={id_text(u.id),u.handle,u.name,make([]Web_Device,len(u.devices),context.temp_allocator),
         make([]Web_Passkey,len(u.passkeys),context.temp_allocator)}
    for d,i in u.devices {out.devices[i]={id_text(d.key),d.name,d.revoked}}
    for p,i in u.passkeys {out.passkeys[i]={web_b64(p.id),p.name,p.added_at/WEB_MS}}
    return
}

@(private)
web_cookie :: proc(q:^HTTP_Request,id:string) -> string {
    return fmt.tprintf("Set-Cookie: kai_session=%s; HttpOnly; SameSite=Lax; Path=/; Max-Age=%d%s\r\n",id,id==""?0:604800,q.secure?"; Secure":"")
}

@(private)
web_login :: proc(q:^HTTP_Request) -> HTTP_Response {
    if q.method!="POST" {return http_error(405)}
    input:struct {token:string}
    if !web_body(q,&input) {return http_error(400)}
    if !web_authenticate(q,input.token,true) {return http_error(401,"Invalid or expired login token")}
    id:=web_session(q,.Device,nil,time.now()._nsec)
    if id=="" {return http_error(503)}
    res:=http_json(struct {user:Web_User}{web_user(&q.user)})
    res.headers=web_cookie(q,id)
    return res
}

@(private)
web_session :: proc(q:^HTTP_Request,source:Web_Source,passkey:[]u8,now:i64,approver:=Web_Approver{}) -> string {
    g:=Web_Grant{source=source,user=q.user.id,created_ms=now/WEB_MS,expires=now+604800*1e9,approver=approver}
    if source==.Device {g.key=q.key}
    g.size=copy(g.passkey_id[:],passkey)
    replace:[32]u8
    if !kai.hex_parse(q.cookie,replace[:]) {replace={}}
    return web_insert(q.sv,g,now,true,replace)
}

@(private)
web_sessions :: proc(q:^HTTP_Request,now:i64,revoke_others:=false) -> (count:int) {
    current:[32]u8
    if !kai.hex_parse(q.cookie,current[:]) {return}
    a:=&q.sv.web
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    remove:=make([dynamic][32]u8,context.temp_allocator)
    for id,&g in a.sessions {
        if g.user!=q.user.id || revoke_others && id==current {continue}
        if g.expires>now {count+=1}
        if revoke_others {append(&remove,id)}
    }
    for id in remove {delete_key(&a.sessions,id)}
    return
}

@(private)
web_recent :: proc(q:^HTTP_Request,now:i64) -> HTTP_Response {
    if q.user.id=={} {return http_error(401)}
    if q.grant.source==.Approved_Web || now/WEB_MS-q.grant.created_ms>10*60*1000 {
        return http_error(403,"reauth_required")
    }
    return {}
}

// Call under membership_lock, including for revocations coming from UDP.
@(private)
web_purge :: proc(sv:^Server,user:kai.Principal_Id,key:=kai.Key{},passkey:[]u8=nil) {
    all:=key=={} && len(passkey)==0
    a:=&sv.web
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    for table in ([]^map[[32]u8]Web_Grant{&a.sessions,&a.tokens}) {
        remove:=make([dynamic][32]u8,context.temp_allocator)
        for id,&g in table^ {
            if g.user!=user {continue}
            c:=web_credential(&g)
            if all || c.approver_source==.Device && c.approver_device_key==key ||
               c.approver_source==.Passkey && string(c.approver_passkey_id[:c.approver_size])==string(passkey) {append(&remove,id)}
        }
        for id in remove {delete_key(table,id)}
    }
    if all {
        if sv.http!=nil {
            #reverse for x,i in sv.http.pairs {if x.user==user {unordered_remove(&sv.http.pairs,i)}}
        }
        #reverse for x,i in sv.pairs.entries {if x.user==user {unordered_remove(&sv.pairs.entries,i)}}
    }
}

@(private)
device_revoked :: proc(sv:^Server,user:kai.Principal_Id,key:kai.Key) {
    web_purge(sv,user,key)
    sync.mutex_lock(&sv.lock)
    for &x in sv.slots {
        if x.c!=nil && x.c.peer==key {live_forget(sv,&x);kai.conn_close(x.c)}
    }
    account_event(sv,user)
    sync.mutex_unlock(&sv.lock)
}

@(private)
web_allowed :: proc(q:^HTTP_Request,poll:bool) -> bool {
    h:=q.sv.http
    return rate_take(poll?&h.poll_rate:&h.auth_rate,q.ip,time.now()._nsec/1_000_000_000,60,poll?180:60)
}

@(private)
web_auth_route :: proc(q:^HTTP_Request,route:string) -> HTTP_Response {
    now:=time.now()._nsec
    if !web_allowed(q,route=="device/poll") {return http_error(429)}
    if len(q.body)>65536 {return http_error(413)}
    if route=="redeem" {return web_login(q)}
    if q.cookie!="" {web_authenticate(q,q.cookie)}
    root,tail:=http_split(route,'/')
    if q.method=="DELETE" {
        if err:=web_recent(q,now);err.status!=0 {return err}
        switch root {
        case "passkeys":
            id:=web_decode(tail)
            if len(id)==0 || len(id)>256 {return http_error(400)}
            e:=authority.user_passkey_remove(q.sv.backing,q.user.id,id,now)
            if e==.None {web_purge(q.sv,q.user.id,passkey=id)}
            return web_result(e)
        case "devices":
            key:kai.Key
            if !kai.hex_parse(tail,key[:]) {return http_error(400)}
            e:=authority.user_device_revoke_as(q.sv.backing,q.user.id,key,now)
            if e==.None {device_revoked(q.sv,q.user.id,key)}
            return web_result(e)
        }
    }
    if root=="device" {return web_pair_route(q,tail,now)}
    if q.method!="POST" {return http_error(405)}
    switch route {
    case "sessions/revoke-others":
        if q.user.id=={} {return http_error(401)}
        return http_json(struct {revoked:int}{web_sessions(q,now,true)})
    case "recovery/rotate":
        if err:=web_recent(q,now);err.status!=0 {return err}
        code,digest:=recovery_new()
        if e:=authority.user_recovery_set(q.sv.backing,q.user.id,digest,now);e!=.None {return web_result(e)}
        return http_json(struct {recovery_code:string}{code})
    case "login/start","register/start": return web_start(q,root=="login",now)
    case "login/finish": return web_login_finish(q,now)
    case "register/finish": return web_register_finish(q,now)
    }
    return http_error(404)
}
