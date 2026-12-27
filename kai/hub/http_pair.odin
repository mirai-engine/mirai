package hub

import "core:crypto"
import "core:crypto/ed25519"
import "core:fmt"
import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"

Web_Pair :: struct {
    code:[9]u8,
    ip:kai.Ip,
    using approver:Web_Approver,
    hash,secret,proof:[32]u8,
    label:Web_Name,
    key:kai.Key, // empty for a browser
    user:kai.Principal_Id,
    proved,attached:bool,
    expires:i64,
}

@(private)
web_pair_start :: proc(q:^HTTP_Request,now:i64) -> HTTP_Response {
    input:struct {kind,label,device_key:string}
    if !web_body(q,&input) || input.kind!="web" && input.kind!="native" {return http_error(400)}
    pairs:=&q.sv.http.pairs
    if len(pairs^)>=500 {return http_error(429)}
    pending:=0
    for held in pairs^ {if held.ip==q.ip {pending+=1}}
    if pending>=5 {return http_error(429)}
    x:=Web_Pair{ip=q.ip,expires=now+PAIR_SECONDS*1e9}
    code:=authority.code_make(2)
    copy(x.code[:],code)
    x.hash,_=authority.code_hash(code,2)
    for held in pairs^ {if held.hash==x.hash {return http_error(503)}}
    if input.label=="" {input.label=input.kind=="native"?"Kai":"Navegador"}
    if !kai.name_valid(input.label) {return http_error(400)}
    copy(x.label[:],input.label)
    proof:string
    if input.kind=="native" {
        pub:ed25519.Public_Key
        if !kai.hex_parse(input.device_key,x.key[:]) || !ed25519.public_key_set_bytes(&pub,x.key[:]) || !pub._is_valid {return http_error(400)}
        if user,revoked:=authority.device_lookup(q.sv.backing,x.key);revoked || user!={} {return http_error(409)}
        crypto.rand_bytes(x.proof[:])
        proof=id_text(x.proof)
    } else if input.device_key!="" {return http_error(400)}
    crypto.rand_bytes(x.secret[:])
    if pairs^==nil {pairs^=make([dynamic]Web_Pair,q.sv.allocator)}
    if _,e:=append(pairs,x);e!=nil {return http_error(503)}
    origin,_:=web_rp(q)
    return http_json(struct {code,poll_secret,approve_url:string,expires_ms:i64,proof_challenge:string `json:",omitempty"`}{
        code,id_text(x.secret),fmt.tprintf("%s/pair/%s",origin,code),x.expires/WEB_MS,proof})
}

// Proof and approval may arrive in either order. The second transition
// attaches the key, and polling consumes the resulting grant exactly once.
@(private)
web_attach :: proc(sv:^Server,x:^Web_Pair,now:i64) -> authority.Error {
    if x.key=={} || !x.proved || x.user=={} || x.attached {return .None}
    authority.user_device_attach_as(sv.backing,x.user,x.key,web_name_text(x.label),now) or_return
    x.attached=true
    sync.mutex_lock(&sv.lock)
    account_event(sv,x.user)
    sync.mutex_unlock(&sv.lock)
    return .None
}

@(private)
web_pair_poll :: proc(q:^HTTP_Request,now:i64) -> HTTP_Response {
    input:struct {poll_secret,signature:string}
    secret:[32]u8
    if !web_body(q,&input) || !kai.hex_parse(input.poll_secret,secret[:]) {return http_error(400)}
    sv:=q.sv
    for &x,i in sv.http.pairs {
        if crypto.compare_constant_time(x.secret[:],secret[:])!=1 {continue}
        if x.key!={} && (!x.proved || input.signature!="") {
            pub:ed25519.Public_Key
            sig:[64]u8
            text:=fmt.tprintf("kai-device-pair:%s:%s",string(x.code[:]),id_text(x.proof))
            if !kai.hex_parse(input.signature,sig[:]) || !ed25519.public_key_set_bytes(&pub,x.key[:]) ||
               !ed25519.verify(&pub,transmute([]u8)text,sig[:]) {return http_error(401)}
            x.proved=true
        }
        if x.user=={} {return http_json(struct {status:string}{"pending"})}
        user,e:=authority.user_read(sv.backing,x.user)
        if e!=.None {return web_result(e)}
        if !web_credential_live(sv,&user,x.approver) {
            unordered_remove(&sv.http.pairs,i)
            return http_error(401)
        }
        if e:=web_attach(sv,&x,now);e!=.None {return web_result(e)}
        res:HTTP_Response
        if x.key=={} {
            q.user=user
            session:=web_session(q,.Approved_Web,nil,now,x.approver)
            if session=="" {return http_error(503)}
            res=http_json(struct {status:string,user:Web_User}{"approved",web_user(&user)})
            res.headers=web_cookie(q,session)
        } else {
            if authority.user_of(sv.backing,x.key)!=user.id {return http_error(403)}
            _,host:=web_rp(q)
            address:=sv.options.udp_public
            if address=="" {address=fmt.tprintf("%s:%d",host,sv.port)}
            res=http_json(struct {status,user_id,handle,name,server:string}{
                "approved",id_text(user.id),user.handle,user.name,server_name(sv,address)})
        }
        unordered_remove(&sv.http.pairs,i)
        return res
    }
    return http_error(404)
}

@(private)
web_pair_route :: proc(q:^HTTP_Request,tail:string,now:i64) -> HTTP_Response {
    h:=q.sv.http
    #reverse for x,i in h.pairs {if x.expires<=now {unordered_remove(&h.pairs,i)}}
    code:=tail
    if q.method=="POST" {
        switch tail {
        case "start": return web_pair_start(q,now)
        case "poll": return web_pair_poll(q,now)
        case "approve":
            if err:=web_recent(q,now);err.status!=0 {return err}
            input:struct {code:string}
            if !web_body(q,&input) {return http_error(400)}
            code=input.code
        case: return http_error(404)
        }
    } else if q.method!="GET" {return http_error(405)}
    if q.user.id=={} {return http_error(401)}
    hash,ok:=authority.code_hash(code,2)
    if !ok {return http_error(400)}
    for &x in h.pairs {
        if x.hash!=hash {continue}
        if x.user!={} {return http_error(409)}
        if q.method=="GET" {
            return http_json(struct {kind,label,code:string,expires_ms:i64}{
                x.key=={}?"web":"native",web_name_text(x.label),string(x.code[:]),x.expires/WEB_MS})
        }
        x.user=q.user.id
        x.approver=web_credential(&q.grant)
        if e:=web_attach(q.sv,&x,now);e!=.None {x.user={};return web_result(e)}
        return web_result(.None)
    }
    return http_error(404)
}
