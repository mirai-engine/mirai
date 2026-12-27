package hub

import "core:crypto"
import "core:fmt"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"

Web_Grant :: struct {user:kai.Principal_Id,key:kai.Key,expires:i64}
Web_Auth :: struct {
    lock:sync.Mutex,
    tokens,sessions:map[[32]u8]Web_Grant,
}

@(private)
web_insert :: proc(sv:^Server,grant:Web_Grant,now:i64,session:bool) -> string {
    a:=&sv.web
    sync.mutex_lock(&a.lock)
    defer sync.mutex_unlock(&a.lock)
    table:=session?&a.sessions:&a.tokens
    if table^==nil {table^=make(map[[32]u8]Web_Grant,sv.allocator)}
    // Map removal can move an unvisited entry into the removed slot.
    expired:=make([dynamic][32]u8,context.temp_allocator)
    for id,x in table^ {if x.expires<=now {append(&expired,id)}}
    for id in expired {delete_key(table,id)}
    if len(table^)>=(session?8192:4096) {return ""}
    secret:[32]u8
    crypto.rand_bytes(secret[:])
    table^[secret]=grant
    return id_text(secret)
}

@(private)
web_issue :: proc(sv:^Server,user:kai.Principal_Id,key:kai.Key,now:i64) -> string {
    return web_insert(sv,{user,key,now+5*60*1e9},now,false)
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
        if e==.None && authority.user_of(q.sv.backing,grant.key)==u.id {
            for d in u.devices {
                if d.key==grant.key && !d.revoked {q.user,q.key=u,d.key;return true}
            }
        }
    }
    if !redeem {web_forget(q)}
    return false
}

Web_User :: struct {id,handle,name:string,devices:[dynamic]string}
@(private)
web_user :: proc(u:^authority.User) -> (out:Web_User) {
    out={id_text(u.id),u.handle,u.name,make([dynamic]string,context.temp_allocator)}
    for d in u.devices {if !d.revoked {append(&out.devices,d.name)}}
    return
}

@(private)
web_cookie :: proc(q:^HTTP_Request,id:string) -> string {
    return fmt.tprintf("Set-Cookie: kai_session=%s; HttpOnly; SameSite=Lax; Path=/; Max-Age=%d%s\r\n",id,id==""?0:604800,q.secure?"; Secure":"")
}

@(private)
web_login :: proc(q:^HTTP_Request,redirect:bool) -> HTTP_Response {
    token:=q.query["token"]
    if redirect {
        if q.method!="GET" {return http_error(405)}
    } else {
        if q.method!="POST" {return http_error(405)}
        input:struct {token:string}
        if !web_body(q,&input) {return http_error(400)}
        token=input.token
    }
    if !web_authenticate(q,token,true) {return http_error(401,"Invalid or expired login token")}
    now:=time.now()._nsec
    id:=web_insert(q.sv,{q.user.id,q.key,now+604800*1e9},now,true)
    if id=="" {return http_error(503)}
    web_forget(q)
    headers:=web_cookie(q,id)
    if redirect {return {status=302,mime="text/plain",headers=fmt.tprintf("%sLocation: /\r\n",headers)}}
    res:=http_json(struct {user:Web_User}{web_user(&q.user)})
    res.headers=headers
    return res
}
