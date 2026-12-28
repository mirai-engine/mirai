package hub

import "core:crypto"
import "core:encoding/base32"
import "core:strings"
import "kai:kai"
import "kai:kai/authority"

// Fixed-size values keep pending requests independent of worker allocators.
Web_Name :: [kai.NAME_MAX]u8
Web_Intent :: enum {Signup,Add_Passkey,Recover,Login}
Web_Challenge :: struct {
    intent:Web_Intent,
    user:kai.Principal_Id,
    handle,name,label:Web_Name,
    challenge,recovery,invite,origin,session:[32]u8,
    open:bool,
    ip:kai.Ip,
    expires:i64,
}

@(private)
web_name_text :: proc(name:Web_Name) -> string {
    buf:=name
    return strings.clone(strings.trim_right(string(buf[:]),"\x00"),context.temp_allocator)
}

@(private)
recovery_hash :: proc(code:string) -> [32]u8 {
    raw:[26]u8
    n:=0
    for c in transmute([]u8)code {
        if c=='-' || c==' ' || c=='\n' || c=='\r' {continue}
        if n==len(raw) {return {}}
        raw[n]=c>='a' && c<='z'?c-32:c
        n+=1
    }
    if n!=len(raw) {return {}}
    _,e:=base32.decode(string(raw[:]),allocator=context.temp_allocator,options={.Strict,.No_Padding})
    if e!=nil {return {}}
    return web_sha(raw[:])
}

@(private)
recovery_new :: proc() -> (code:string,digest:[32]u8) {
    secret:[16]u8
    crypto.rand_bytes(secret[:])
    raw:=base32.encode(secret[:],allocator=context.temp_allocator,options={.No_Padding})
    buf:=make([dynamic]u8,context.temp_allocator)
    for c,i in transmute([]u8)raw {
        if i>0 && i%4==0 {append(&buf,u8('-'))}
        append(&buf,c)
    }
    return string(buf[:]),web_sha(transmute([]u8)raw)
}

@(private)
web_invite_live :: proc(b:authority.Backing,c:^authority.Catalog,hash:[32]u8,now:i64) -> (scope:authority.Invite_Scope,ok:bool) {
    scope,ok=authority.catalog_invite(c,hash)
    if !ok {return}
    list:[]authority.Invite
    if scope.kind==.Team {
        t,e:=authority.team_read(b,kai.Team_Id(scope.id))
        if e!=.None {return {},false}
        list=t.invites[:]
    } else {
        r,e:=authority.repo_read(b,kai.Repo_Id(scope.id))
        if e!=.None {return {},false}
        list=r.invites[:]
    }
    for x in list {if x.hash==hash && authority.invite_live(x,now) {return scope,true}}
    return {},false
}

Web_Signup :: struct {open:bool,invite:[32]u8,scope:authority.Invite_Scope}

// All browser signups use the same admission rules and rolling UDP/HTTP budget.
@(private)
web_signup :: proc(q:^HTTP_Request,handle,invite,operator:string,now:i64) -> (x:Web_Signup,err:HTTP_Response) {
    sv:=q.sv
    c,e:=authority.catalog_read(sv.backing)
    if e!=.None {return {},web_result(e)}
    secret:[32]u8
    if operator!="" {
        if !kai.hex_parse(operator,secret[:]) || !is_operator(sv,secret) {return {},http_error(403)}
    } else if invite!="" {
        x.invite,_=authority.code_hash(invite)
        ok:bool
        x.scope,ok=web_invite_live(sv.backing,&c,x.invite,now)
        if !ok {return {},http_error(403)}
    } else {
        if !sv.options.open {return {},http_error(403,"Se necesita una invitación o la clave del operador.")}
        if why:=open_check_ip(sv,q.ip,now);why!="" {return {},http_error(429,why)}
        x.open=true
    }
    if _,used:=authority.catalog_owner(&c,handle);used {return {},http_error(409)}
    return
}

@(private)
web_signup_done :: proc(sv:^Server,user:kai.Principal_Id,ip:kai.Ip,x:Web_Signup,now:i64) -> string {
    if x.open {
        if sv.open.made==nil {sv.open.made=make([dynamic]Open_Made,sv.allocator)}
        append(&sv.open.made,Open_Made{ip,now})
    }
    // The account committed. Deliver its session even if membership needs a retry.
    if x.invite!={} {
        if _,e:=web_redeem_invite(sv,user,x.scope,x.invite,now);e!=.None {return authority.error_text(e)}
    }
    return ""
}

@(private)
web_start :: proc(q:^HTTP_Request,login:bool,now:i64) -> HTTP_Response {
    sv,b,h:=q.sv,q.sv.backing,q.sv.http
    if h.challenges==nil {h.challenges=make(map[[32]u8]Web_Challenge,sv.allocator)}
    expired:=make([dynamic][32]u8,context.temp_allocator)
    pending:=0
    for id,x in h.challenges {
        if x.expires<=now {append(&expired,id)}
        else if x.ip==q.ip {pending+=1}
    }
    for id in expired {delete_key(&h.challenges,id)}
    if pending>=16 || len(h.challenges)>=1024 {return http_error(429)}
    origin,rp:=web_rp(q)
    x:=Web_Challenge{intent=.Login,expires=now+300*1e9,ip=q.ip,origin=web_sha(transmute([]u8)origin)}
    id:[32]u8
    crypto.rand_bytes(id[:])
    crypto.rand_bytes(x.challenge[:])
    if login {
        h.challenges[id]=x
        Options :: struct {challenge,rpId,userVerification:string,allowCredentials,hints:[]string,timeout:int}
        opts:=Options{challenge=web_b64(x.challenge[:]),rpId=rp,userVerification="required",hints={"client-device"},timeout=300000}
        return http_json(struct {challenge_id:string,publicKey:Options}{id_text(id),opts})
    }
    input:struct {intent,handle,name,passkey_name,recovery_code,invite_code,operator:string}
    if !web_body(q,&input) {return http_error(400)}
    if input.passkey_name!="" && !kai.name_valid(input.passkey_name) {return http_error(400)}
    copy(x.label[:],input.passkey_name)
    u:authority.User
    switch input.intent {
    case "signup":
        if input.name=="" {input.name=input.handle}
        if !authority.handle_valid(input.handle) {return http_error(400,"invalid_handle")}
        if !kai.name_valid(input.name) {return http_error(400)}
        signup,err:=web_signup(q,input.handle,input.invite_code,input.operator,now)
        if err.status!=0 {return err}
        x.open,x.invite=signup.open,signup.invite
        x.intent=.Signup
        u={id=kai.random_id(kai.Principal_Id),handle=input.handle,name=input.name}
    case "recover":
        if !rate_take(&h.recovery_rate,x.ip,now/1_000_000_000,60,8) {return http_error(429)}
        x.intent,x.recovery=.Recover,recovery_hash(input.recovery_code)
        c,e:=authority.catalog_read(b)
        if e!=.None {return web_result(e)}
        owner,ok:=authority.catalog_owner(&c,input.handle)
        if !ok || owner.kind!=.User || x.recovery=={} {return http_error(401)}
        u,e=authority.user_read(b,kai.Principal_Id(owner.id))
        if e!=.None || crypto.compare_constant_time(x.recovery[:],u.recovery_hash[:])!=1 {return http_error(401)}
    case "add_passkey":
        if err:=web_recent(q,now);err.status!=0 {return err}
        if !kai.hex_parse(q.cookie,x.session[:]) {return http_error(401)}
        x.intent,u=.Add_Passkey,q.user
    case: return http_error(400)
    }
    x.user=u.id
    copy(x.handle[:],u.handle)
    copy(x.name[:],u.name)
    h.challenges[id]=x
    Param :: struct {kind:string `json:"type"`,alg:int}
    Descriptor :: struct {kind:string `json:"type"`,id:string}
    Options :: struct {
        challenge:string,
        rp:struct {id,name:string},
        user:struct {id,name,displayName:string},
        pubKeyCredParams:[]Param,
        authenticatorSelection:struct {residentKey,userVerification:string,requireResidentKey:bool},
        attestation:string,timeout:int,
        excludeCredentials:[]Descriptor,
        hints:[]string,
    }
    opts:=Options{challenge=web_b64(x.challenge[:]),rp={rp,"Kai"},user={web_b64(x.user[:]),u.handle,u.name},
                  pubKeyCredParams={{"public-key",-7},{"public-key",-8},{"public-key",-257}},
                  authenticatorSelection={"required","required",true},attestation="none",hints={"client-device"},timeout=300000}
    if x.intent==.Add_Passkey {
        opts.excludeCredentials=make([]Descriptor,len(u.passkeys),context.temp_allocator)
        for p,i in u.passkeys {opts.excludeCredentials[i]={"public-key",web_b64(p.id)}}
    }
    return http_json(struct {challenge_id:string,publicKey:Options}{id_text(id),opts})
}

@(private)
web_take :: proc(q:^HTTP_Request,text:string,login:bool,now:i64) -> (x:Web_Challenge,ok:bool) {
    id:[32]u8
    if !kai.hex_parse(text,id[:]) {return}
    h:=q.sv.http
    x=h.challenges[id]
    delete_key(&h.challenges,id)
    origin,_:=web_rp(q)
    return x,x.expires>now && (x.intent==.Login)==login && x.origin==web_sha(transmute([]u8)origin)
}

@(private)
web_register_finish :: proc(q:^HTTP_Request,now:i64) -> HTTP_Response {
    input:struct {challenge_id,passkey_name,credential_id:string,response:Web_Attestation}
    if !web_body(q,&input) {return http_error(400)}
    x,ok:=web_take(q,input.challenge_id,false,now)
    if !ok {return http_error(401)}
    if x.intent==.Add_Passkey {
        if err:=web_recent(q,now);err.status!=0 {return err}
        if q.user.id!=x.user || q.cookie!=id_text(x.session) {return http_error(401)}
    }
    p,valid:=web_attest(q,x.challenge,input.response)
    if !valid || input.credential_id!="" && input.credential_id!=web_b64(p.id) {return http_error(401)}
    p.name,p.added_at=web_name_text(x.label),now
    if p.name=="" {p.name=input.passkey_name}
    if p.name=="" {p.name="Passkey"}
    if !kai.name_valid(p.name) {return http_error(400)}
    sv,b:=q.sv,q.sv.backing
    if x.intent==.Add_Passkey {
        if e:=authority.user_passkey_add(b,x.user,p,now);e!=.None {return web_result(e)}
        return http_json(struct {passkey:Web_Passkey}{{web_b64(p.id),p.name,now/WEB_MS}},201)
    }
    if !web_session_room(sv,now,x.intent==.Recover?x.user:{}) {return http_error(503)}
    invite_error:string
    code,digest:=recovery_new()
    status:=201
    handle:=web_name_text(x.handle)
    if x.intent==.Signup {
        if x.open {
            if x.ip!=q.ip {return http_error(403)}
            if why:=open_check_ip(sv,x.ip,now);why!="" {return http_error(429,why)}
        }
        scope:authority.Invite_Scope
        if x.invite!={} {
            c,e:=authority.catalog_read(b)
            if e!=.None {return web_result(e)}
            scope,ok=web_invite_live(b,&c,x.invite,now)
            if !ok {return http_error(403)}
        }
        u:=authority.User{id=x.user,handle=handle,name=web_name_text(x.name)}
        if e:=authority.user_create_passkey(b,u,p,digest,now,&q.user);e!=.None {return web_result(e)}
        invite_error=web_signup_done(sv,x.user,x.ip,{x.open,x.invite,scope},now)
    } else {
        e:=authority.user_recover_passkey(b,handle,x.recovery,p,digest,now,&q.user,x.user)
        if e!=.None {return web_result(e)}
        web_purge(sv,x.user)
        status=200
    }
    res:=http_json(struct {user:Web_User,recovery_code:string,invite_error:string `json:",omitempty"`}{
        web_user(&q.user),code,invite_error},status)
    res.headers=web_cookie(q,web_session(q,web_approver(.Passkey,p.id),now))
    return res
}

@(private)
web_login_finish :: proc(q:^HTTP_Request,now:i64) -> HTTP_Response {
    input:struct {challenge_id,credential_id:string,response:Web_Assertion}
    if !web_body(q,&input) {return http_error(400)}
    x,ok:=web_take(q,input.challenge_id,true,now)
    if !ok {return http_error(401)}
    id:=web_decode(input.credential_id)
    if len(id)==0 || len(id)>256 {return http_error(401)}
    b:=q.sv.backing
    c,e:=authority.catalog_read(b)
    if e!=.None {return web_result(e)}
    user,found:=authority.catalog_passkey(&c,id)
    if !found || input.response.userHandle!="" && web_b64(user[:])!=input.response.userHandle {return http_error(401)}
    u,ue:=authority.user_read(b,user)
    if ue!=.None {return http_error(401)}
    for p in u.passkeys {
        if string(p.id)!=string(id) {continue}
        _,verified:=web_assertion(q,x.challenge,p,input.response)
        if !verified {return http_error(401)}
        q.user=u
        session:=web_session(q,web_approver(.Passkey,id),now)
        if session=="" {return http_error(503)}
        res:=http_json(struct {user:Web_User}{web_user(&u)})
        res.headers=web_cookie(q,session)
        return res
    }
    return http_error(401)
}
