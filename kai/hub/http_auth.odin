package hub

import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "kai:kai"
import "kai:kai/authority"
import "kai:std/base"

// The credential of its user a session stands on, and falls with: the digest
// is the SHA-256 of a device's key or of a passkey's id, or the Google digest.
Web_Source :: enum u8 {Device,Passkey,Google}
Web_Approver :: struct {source:Web_Source,digest:[32]u8}
Web_Grant :: struct {
    using approver:Web_Approver,
    user:kai.Principal_Id,
    created_ms,expires:i64,
}
Web_Auth :: struct {
    persist_lock,lock:sync.Mutex,
    tokens,sessions:map[[32]u8]Web_Grant,
}

WEB_SESSION_LIMIT :: 8192
WEB_USER_SESSION_LIMIT :: 32

WEB_MAGIC :: "KAIWEB02"
Web_Record :: struct #packed {
    id,digest:[32]u8,
    user:kai.Principal_Id,
    created_ms,expires:i64le,
    source:u8,
}
#assert(size_of(Web_Record)==97)

// Serialize session changes through the rename, but let readers in as soon
// as the snapshot is complete. Token changes need only the map lock.
@(private)
web_lock :: proc(a:^Web_Auth,persist:bool) {
    if persist {sync.mutex_lock(&a.persist_lock)}
    sync.mutex_lock(&a.lock)
}

@(private)
web_unlock :: proc(sv:^Server,persist:bool,now:i64,changed:bool) {
    a:=&sv.web
    data:[]u8
    if persist && changed && sv.root!="" {data=web_snapshot(sv,now)}
    sync.mutex_unlock(&a.lock)
    if persist {
        if changed {web_save(sv,data)}
        sync.mutex_unlock(&a.persist_lock)
    }
}

@(private)
web_snapshot :: proc(sv:^Server,now:i64) -> []u8 {
    data:=make([]u8,len(WEB_MAGIC)+32+len(sv.web.sessions)*size_of(Web_Record),context.temp_allocator)
    at:=copy(data,transmute([]u8)string(WEB_MAGIC))
    for id,&g in sv.web.sessions {
        if g.expires<=now {continue}
        r:=Web_Record{id,g.digest,g.user,i64le(g.created_ms),i64le(g.expires),u8(g.source)}
        at+=copy(data[at:],mem.ptr_to_bytes(&r))
    }
    return data[:at+32]
}

@(private)
web_save :: proc(sv:^Server,data:[]u8) {
    if sv.root=="" {return}
    end:=len(data)-32
    digest:=web_sha(data[:end])
    copy(data[end:],digest[:])
    path:=fmt.tprintf("%s/web-sessions",sv.root)
    temp:=fmt.tprintf("%s.new",path)
    os.remove(temp)
    f,e:=os.open(temp,{.Write,.Create,.Excl},{.Read_User,.Write_User})
    if e==nil {
        // Keep the staging file owner-only and use the shared Windows rename retries.
        file:=base.Atomic_File{file=f,native=temp,staging=temp,path=path}
        if !base.file_atomic_write(&file,data) {
            base.file_atomic_abort(&file)
        } else if base.file_atomic_commit(&file,sync=true)==.None {
            base.folder_sync(sv.root)
            return
        }
    }
    // A stale snapshot could bring a logged-out session back after restart.
    if err:=os.remove(path);err==nil {
        base.folder_sync(sv.root)
    } else if err!=.Not_Exist {
        fmt.eprintfln("kai: could not remove stale web sessions: %v",err)
    }
    fmt.eprintln("kai: could not persist web sessions")
}

@(private)
web_load :: proc(sv:^Server) {
    if sv.root=="" {return}
    f,e:=os.open(fmt.tprintf("%s/web-sessions",sv.root),{.Read})
    if e!=nil {return}
    defer os.close(f)
    size,se:=os.file_size(f)
    overhead :: len(WEB_MAGIC)+32
    if se!=nil || size<overhead || size>overhead+WEB_SESSION_LIMIT*size_of(Web_Record) ||
       (size-overhead)%size_of(Web_Record)!=0 {return}
    data:=make([]u8,int(size),context.temp_allocator)
    if n,re:=os.read_full(f,data);re!=nil || n!=len(data) || string(data[:len(WEB_MAGIC)])!=WEB_MAGIC {return}
    end:=len(data)-32
    digest:=web_sha(data[:end])
    if string(digest[:])!=string(data[end:]) {return}
    now:=time.now()._nsec
    sessions:=make(map[[32]u8]Web_Grant,sv.allocator)
    defer if sv.web.sessions==nil {delete(sessions)}
    for at:=len(WEB_MAGIC);at<end;at+=size_of(Web_Record) {
        r:Web_Record
        copy(mem.ptr_to_bytes(&r),data[at:])
        if r.source>u8(Web_Source.Google) || r.user=={} || r.id=={} || r.id in sessions {return}
        if i64(r.expires)<=now {continue}
        g:=Web_Grant{{Web_Source(r.source),r.digest},r.user,i64(r.created_ms),i64(r.expires)}
        if _,err:=map_insert(&sessions,r.id,g);err!=nil {return}
    }
    sv.web.sessions=sessions
}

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
    web_lock(a,session)
    changed:=false
    defer web_unlock(sv,session,now,changed)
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
    key:=session?web_sha(secret[:]):secret
    if _,e:=map_insert(table,key,grant);e!=nil {return ""}
    if evict {delete_key(table,oldest)}
    if session && replace!={} {delete_key(table,replace)}
    changed=true
    return id_text(secret)
}

@(private)
web_issue :: proc(sv:^Server,user:kai.Principal_Id,key:kai.Key,now:i64) -> string {
    k:=key
    return web_insert(sv,{approver=web_approver(.Device,k[:]),user=user,created_ms=now/WEB_MS,expires=now+60*1e9},now,false)
}

@(private)
web_session_key :: proc(text:string) -> (key:[32]u8,ok:bool) {
    secret:[32]u8
    if !kai.hex_parse(text,secret[:]) {return {},false}
    return web_sha(secret[:]),true
}

@(private)
web_forget :: proc(q:^HTTP_Request) {
    id,ok:=web_session_key(q.cookie)
    if !ok {return}
    a:=&q.sv.web
    web_lock(a,true)
    found:=id in a.sessions
    if found {delete_key(&a.sessions,id)}
    web_unlock(q.sv,true,time.now()._nsec,found)
}

@(private)
web_approver :: proc(source:Web_Source,id:[]u8) -> Web_Approver {return {source,web_sha(id)}}

// Whether u still holds the credential of a session; key: the device's.
@(private)
web_approver_live :: proc(u:^authority.User,a:Web_Approver) -> (key:kai.Key,live:bool) {
    switch a.source {
    case .Google: return {},u.google!={} && u.google==a.digest
    case .Passkey:
        for p in u.passkeys {if web_sha(p.id)==a.digest {return {},true}}
    case .Device:
        for &d in u.devices {if !d.revoked && web_sha(d.key[:])==a.digest {return d.key,true}}
    }
    return
}

// Never cache the authority decision for a grant, including on long-running
// event streams.
@(private)
web_enter :: proc(q:^HTTP_Request,grant:Web_Grant) -> bool {
    if grant.expires<=time.now()._nsec {return false}
    u,e:=authority.user_read(q.sv.backing,grant.user)
    if e!=.None {return false}
    key,live:=web_approver_live(&u,grant.approver)
    if !live {return false}
    q.user,q.key,q.grant=u,key,grant
    return true
}

@(private)
web_authenticate :: proc(q:^HTTP_Request,text:string) -> bool {
    id,ok:=web_session_key(text)
    if !ok {return false}
    a:=&q.sv.web
    sync.mutex_lock(&a.lock)
    grant,found:=a.sessions[id]
    sync.mutex_unlock(&a.lock)
    if !found {return false}
    if web_enter(q,grant) {return true}
    web_forget(q)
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

// Only the configured origin selects the cookie names. Forwarding headers
// can add Secure on HTTP but never change which cookies we accept.
@(private)
web_cookie_names :: proc(q:^HTTP_Request) -> (session,oauth:string) {
    if strings.has_prefix(q.sv.options.http_public,"https://") {return "__Host-kai_session","__Host-kai_oauth"}
    return "kai_session","kai_oauth"
}

@(private)
web_set_cookie :: proc(q:^HTTP_Request,name,id:string,seconds:int) -> string {
    secure:=q.secure || strings.has_prefix(name,"__Host-")
    return fmt.tprintf("Set-Cookie: %s=%s; Path=/; HttpOnly%s; SameSite=Lax; Max-Age=%d\r\n",
                       name,id,secure?"; Secure":"",id==""?0:seconds)
}

@(private)
web_cookie :: proc(q:^HTTP_Request,id:string) -> string {
    name,_:=web_cookie_names(q)
    return web_set_cookie(q,name,id,604800)
}

// A login token opens a session once, consumed under the same mutex as its
// lookup. A preview says whose it is and leaves it: a link anyone may have sent
// signs nobody in before they saw as whom.
@(private)
web_login :: proc(q:^HTTP_Request,preview:bool) -> HTTP_Response {
    if q.method!="POST" {return http_error(405)}
    input:struct {token:string}
    if !web_body(q,&input) {return http_error(400)}
    id:[32]u8
    a:=&q.sv.web
    grant:Web_Grant
    if kai.hex_parse(input.token,id[:]) {
        sync.mutex_lock(&a.lock)
        grant=a.tokens[id]
        if !preview {delete_key(&a.tokens,id)}
        sync.mutex_unlock(&a.lock)
    }
    if !web_enter(q,grant) {return http_error(401,"Invalid or expired login token")}
    if preview {return http_json(struct {handle,name:string}{q.user.handle,q.user.name})}
    session:=web_session(q,grant.approver,time.now()._nsec)
    if session=="" {return http_error(503)}
    res:=http_json(struct {user:Web_User}{web_user(&q.user)})
    res.headers=web_cookie(q,session)
    return res
}

@(private)
web_session :: proc(q:^HTTP_Request,approver:Web_Approver,now:i64) -> string {
    g:=Web_Grant{approver=approver,user=q.user.id,created_ms=now/WEB_MS,expires=now+604800*1e9}
    replace,_:=web_session_key(q.cookie)
    return web_insert(q.sv,g,now,true,replace)
}

@(private)
web_sessions :: proc(q:^HTTP_Request,now:i64,revoke_others:=false) -> (count:int) {
    current,ok:=web_session_key(q.cookie)
    if !ok {return}
    a:=&q.sv.web
    web_lock(a,revoke_others)
    remove:=make([dynamic][32]u8,context.temp_allocator)
    for id,&g in a.sessions {
        if g.user!=q.user.id || revoke_others && id==current {continue}
        if g.expires>now {count+=1}
        if revoke_others {append(&remove,id)}
    }
    for id in remove {delete_key(&a.sessions,id)}
    web_unlock(q.sv,revoke_others,now,len(remove)>0)
    return
}

@(private)
web_recent :: proc(q:^HTTP_Request,now:i64) -> HTTP_Response {
    if q.user.id=={} {return http_error(401)}
    if now/WEB_MS-q.grant.created_ms>10*60*1000 || q.grant.source==.Google && len(q.user.passkeys)>0 {
        return http_error(403,"reauth_required")
    }
    return {}
}

// Ends the sessions and login tokens of a user that stand on approver; all of
// them with none. Call under membership_lock, including for revocations coming from UDP.
@(private)
web_purge :: proc(sv:^Server,user:kai.Principal_Id,approver:=Web_Approver{}) {
    a:=&sv.web
    web_lock(a,true)
    changed:=false
    for table in ([]^map[[32]u8]Web_Grant{&a.sessions,&a.tokens}) {
        remove:=make([dynamic][32]u8,context.temp_allocator)
        for id,&g in table^ {
            if g.user==user && (approver=={} || g.approver==approver) {append(&remove,id)}
        }
        for id in remove {delete_key(table,id)}
        if table==&a.sessions {changed=len(remove)>0}
    }
    web_unlock(sv,true,time.now()._nsec,changed)
}

@(private)
device_revoked :: proc(sv:^Server,user:kai.Principal_Id,key:kai.Key) {
    k:=key
    web_purge(sv,user,web_approver(.Device,k[:]))
    sync.mutex_lock(&sv.lock)
    for &x in sv.slots {
        if x.c!=nil && x.c.peer==key {live_forget(sv,&x);kai.conn_close(x.c)}
    }
    account_event(sv,user)
    sync.mutex_unlock(&sv.lock)
}

@(private)
web_allowed :: proc(q:^HTTP_Request) -> bool {
    return rate_take(&q.sv.http.auth_rate,q.ip,time.now()._nsec/1_000_000_000,60,60)
}

@(private)
web_auth_route :: proc(q:^HTTP_Request,route:string) -> HTTP_Response {
    now:=time.now()._nsec
    if !web_allowed(q) {return http_error(429)}
    if len(q.body)>65536 {return http_error(413)}
    if route=="redeem" || route=="redeem/preview" {return web_login(q,route!="redeem")}
    if q.cookie!="" {web_authenticate(q,q.cookie)}
    root,tail:=http_split(route,'/')
    if root=="google" {return google_route(q,route,now)}
    if q.method=="DELETE" {
        if err:=web_recent(q,now);err.status!=0 {return err}
        switch root {
        case "passkeys":
            id:=web_decode(tail)
            if len(id)==0 || len(id)>256 {return http_error(400)}
            e:=authority.user_passkey_remove(q.sv.backing,q.user.id,id,now,google_enabled(q.sv))
            if e==.None {web_purge(q.sv,q.user.id,web_approver(.Passkey,id))}
            return web_result(e)
        case "devices":
            key:kai.Key
            if !kai.hex_parse(tail,key[:]) {return http_error(400)}
            e:=authority.user_device_revoke_as(q.sv.backing,q.user.id,key,now,google_enabled(q.sv))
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
