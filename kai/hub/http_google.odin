package hub

import "core:crypto"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:std/subprocess"

GOOGLE_PATH :: "/api/v1/auth/google"
GOOGLE_TTL :: 600*i64(1e9)

// Keyed by the random HttpOnly cookie. A nonzero google digest marks a
// finish ticket, minted with a different cookie after the exchange.
Google_Flow :: struct {
    state,nonce,verifier,session,google:[32]u8,
    user:kai.Principal_Id, // set only for a link started in Settings
    ip:kai.Ip,
    expires:i64,
}

@(private)
google_enabled :: proc(sv:^Server) -> bool {
    o:=&sv.options
    return o.http_public!="" && o.google_client_id!="" && o.google_client_secret!=""
}

@(private)
google_redirect_uri :: proc(sv:^Server) -> string {
    return fmt.tprintf("%s" + GOOGLE_PATH + "/callback",strings.trim_suffix(sv.options.http_public,"/"))
}

@(private)
google_cookie :: proc(q:^HTTP_Request,token:string) -> string {
    _,name:=web_cookie_names(q)
    return web_set_cookie(q,name,token,600)
}

@(private)
google_redirect :: proc(path,cookies:string) -> HTTP_Response {
    return {status=302,mime="text/plain",headers=fmt.tprintf("Location: %s\r\n%s",path,cookies)}
}

@(private)
google_error :: proc(q:^HTTP_Request,code:enum {cancelled,invalid_state,reauth_required,already_linked,busy,failed}) -> HTTP_Response {
    return google_redirect(fmt.tprintf("/#google-error=%v",code),google_cookie(q,""))
}

@(private)
google_store :: proc(sv:^Server,x:Google_Flow,now:i64) -> (string,bool) {
    h:=sv.http
    if h.google_flows==nil {h.google_flows=make(map[[32]u8]Google_Flow,sv.allocator)}
    expired:=make([dynamic][32]u8,context.temp_allocator)
    count:=0
    for id,f in h.google_flows {
        if f.expires<=now {append(&expired,id)}
        else if f.ip==x.ip {count+=1}
    }
    for id in expired {delete_key(&h.google_flows,id)}
    if count>=16 || len(h.google_flows)>=1024 {return "",false}
    cookie:[32]u8
    crypto.rand_bytes(cookie[:])
    if _,e:=map_insert(&h.google_flows,cookie,x);e!=nil {return "",false}
    return id_text(cookie),true
}

@(private)
google_route :: proc(q:^HTTP_Request,route:string,now:i64) -> HTTP_Response {
    switch route {
    case "google/start":
        if q.method!="POST" {return http_error(405)}
        return google_start(q,now)
    case "google/finish":
        if q.method!="POST" {return http_error(405)}
        return google_finish(q,now)
    case "google":
        if q.method!="DELETE" {return http_error(405)}
        if err:=web_recent(q,now);err.status!=0 {return err}
        e:=authority.user_google_unlink(q.sv.backing,q.user.id)
        if e==.None {web_purge(q.sv,q.user.id,{.Google,q.user.google})}
        return web_result(e)
    }
    return http_error(404)
}

@(private)
google_start :: proc(q:^HTTP_Request,now:i64) -> HTTP_Response {
    input:=struct {intent:string}{intent="login"}
    if len(q.body)>0 && !web_body(q,&input) {return http_error(400)}
    x:=Google_Flow{ip=q.ip,expires=now+GOOGLE_TTL}
    if input.intent=="link" {
        if err:=web_recent(q,now);err.status!=0 {return err}
        x.user,x.session=q.user.id,web_sha(transmute([]u8)q.cookie)
    } else if input.intent!="login" {return http_error(400)}
    crypto.rand_bytes(x.state[:])
    crypto.rand_bytes(x.nonce[:])
    crypto.rand_bytes(x.verifier[:])
    // A new cookie replaces this browser's previous flow or finish ticket.
    previous:[32]u8
    if kai.hex_parse(q.oauth,previous[:]) {delete_key(&q.sv.http.google_flows,previous)}
    token,ok:=google_store(q.sv,x,now)
    if !ok {return http_error(429)}
    challenge:=web_sha(transmute([]u8)id_text(x.verifier))
    o:=&q.sv.options
    endpoint:="https://accounts.google.com/o/oauth2/v2/auth"
    when ODIN_TEST {if o.google_auth_url!="" {endpoint=o.google_auth_url}}
    url:=fmt.tprintf("%s?client_id=%s&redirect_uri=%s&response_type=code&scope=openid&code_challenge=%s"+
                     "&code_challenge_method=S256&state=%s&nonce=%s&prompt=select_account",
                     endpoint,http_encode(o.google_client_id),http_encode(google_redirect_uri(q.sv)),
                     web_b64(challenge[:]),id_text(x.state),id_text(x.nonce))
    res:=http_json(struct {url:string}{url})
    res.headers=google_cookie(q,token)
    return res
}

// Only the form on stdin carries the client secret. Check the HTTP status
// explicitly too: --fail alone would accept a 3xx body. Never follow it.
@(private)
google_post :: proc(sv:^Server,form:string) -> []u8 {
    o:=&sv.options
    endpoint,proto:="https://oauth2.googleapis.com/token","=https"
    when ODIN_TEST {
        if o.google_token_url!="" {
            endpoint=o.google_token_url
            host,_:=http_split(strings.trim_prefix(endpoint,"http://"),'/')
            if strings.has_prefix(endpoint,"http://127.0.0.1:") || strings.has_prefix(endpoint,"http://localhost:") {
                _,port:=http_split(host,':')
                if web_number(port)<=0 || web_number(port)>65535 {return nil}
                proto="=http,https"
            } else if !strings.has_prefix(endpoint,"https://") {return nil}
        }
    }
    args:=[]string{"curl","-q","--fail","--proto",proto,"--max-time","8","--silent","--globoff",
                   "--max-filesize","16384","--write-out","%{http_code}","--data-binary","@-","--url",endpoint}
    env,ee:=subprocess.inherited_environment()
    if ee!=nil {return nil}
    child:=hub_curl_env(env[:])
    if len(child)==0 {return nil}
    p,e:=subprocess.start({command=args,env=child},pipes=.Separate)
    if e!=nil {return nil}
    defer subprocess.release(&p)
    if subprocess.write(&p,transmute([]u8)form)!=len(form) {return nil}
    subprocess.stdin_close(&p)
    buf:=make([]u8,(16<<10)+3+1,context.temp_allocator)
    used:=0
    start:=time.tick_now()
    for {
        if sync.atomic_load(&sv.stopping) {return nil}
        n,open:=subprocess.read(&p,.Stdout,buf[used:])
        used+=n
        if used==len(buf) || time.tick_since(start)>9*time.Second {return nil}
        if !open {break}
        if n==0 {time.sleep(2*time.Millisecond)}
    }
    for !sync.atomic_load(&sv.stopping) && time.tick_since(start)<9*time.Second {
        state,we:=subprocess.wait(&p,20*time.Millisecond)
        if we==.Timeout {continue}
        if we!=nil || state.exit_code!=0 || used<=3 || string(buf[used-3:used])!="200" {return nil}
        return buf[:used-3]
    }
    return nil
}

// OIDC Core 3.1.3.7: only the direct TLS token response is trusted. The
// browser supplies an authorization code and never supplies an ID token.
@(private)
google_exchange :: proc(sv:^Server,x:Google_Flow,code:string) -> [32]u8 {
    o:=&sv.options
    form:=fmt.tprintf("grant_type=authorization_code&client_id=%s&client_secret=%s&redirect_uri=%s&code=%s&code_verifier=%s",
                      http_encode(o.google_client_id),http_encode(o.google_client_secret),http_encode(google_redirect_uri(sv)),
                      http_encode(code),id_text(x.verifier))
    data:=google_post(sv,form)
    token:struct {id_token:string}
    if len(data)==0 || json.unmarshal(data,&token,.JSON,allocator=context.temp_allocator)!=nil {return {}}
    head,rest:=http_split(token.id_token,'.')
    payload,sig:=http_split(rest,'.')
    if head=="" || sig=="" || strings.contains(sig,".") {return {}}
    raw:=web_decode(payload)
    claims:struct {iss,aud,nonce,sub,azp:string,exp:i64}
    if len(raw)==0 || json.unmarshal(raw,&claims,.JSON,allocator=context.temp_allocator)!=nil {return {}}
    if claims.iss!="https://accounts.google.com" && claims.iss!="accounts.google.com" ||
       claims.aud!=o.google_client_id || claims.azp!="" && claims.azp!=o.google_client_id ||
       claims.exp<=time.now()._nsec/1_000_000_000 || claims.nonce!=id_text(x.nonce) || claims.sub=="" {return {}}
    return web_sha(transmute([]u8)strings.concatenate({"google\x00",claims.sub},context.temp_allocator))
}

@(private)
google_callback :: proc(q:^HTTP_Request) -> HTTP_Response {
    if q.method!="GET" {return http_error(405)}
    sv,h:=q.sv,q.sv.http
    cookie:[32]u8
    if !kai.hex_parse(q.oauth,cookie[:]) {return google_error(q,.invalid_state)}
    x:Google_Flow
    code:=q.query["code"]
    slot:=-1
    {
        sync.mutex_lock(&sv.membership_lock)
        defer sync.mutex_unlock(&sv.membership_lock)
        x=h.google_flows[cookie]
        if x.expires<=time.now()._nsec || x.google!={} || q.query["state"]!=id_text(x.state) {
            return google_error(q,.invalid_state)
        }
        if code=="" || len(code)>2048 || "error" in q.query {
            delete_key(&h.google_flows,cookie)
            if q.query["error"]=="access_denied" || code=="" && "error" not_in q.query {return google_error(q,.cancelled)}
            return google_error(q,.failed)
        }
        // Reserve before consuming the flow. Count the callback's rate bucket.
        count:=0
        for exchange,i in h.google_exchanges {
            if !exchange.busy {slot=i}
            else if exchange.ip==q.ip {count+=1}
        }
        if slot<0 || count>=2 {return google_error(q,.busy)}
        h.google_exchanges[slot]={true,q.ip}
        delete_key(&h.google_flows,cookie)
    }
    defer {
        sync.mutex_lock(&sv.membership_lock)
        h.google_exchanges[slot]={}
        sync.mutex_unlock(&sv.membership_lock)
    }
    digest:=google_exchange(sv,x,code)
    if digest=={} {return google_error(q,.failed)}
    sync.rw_mutex_shared_lock(&sv.fence)
    defer sync.rw_mutex_shared_unlock(&sv.fence)
    sync.mutex_lock(&sv.membership_lock)
    defer sync.mutex_unlock(&sv.membership_lock)
    now:=time.now()._nsec
    if x.expires<=now {return google_error(q,.invalid_state)}
    clear_cookie:=google_cookie(q,"")
    if x.user!={} {
        if x.session!=web_sha(transmute([]u8)q.cookie) || !web_authenticate(q,q.cookie) || q.user.id!=x.user {
            return google_error(q,.reauth_required)
        }
        if err:=web_recent(q,now);err.status!=0 {return google_error(q,.reauth_required)}
        if e:=authority.user_google_link(sv.backing,x.user,digest);e!=.None {
            if e==.Exists {return google_error(q,.already_linked)}
            if e==.Busy {return google_error(q,.busy)}
            return google_error(q,.failed)
        }
        return google_redirect("/#settings",clear_cookie)
    }
    c,e:=authority.catalog_read(sv.backing)
    if e!=.None {return google_error(q,.failed)}
    if id,found:=c.google_owner[digest];found {
        u,ue:=authority.user_read(sv.backing,id)
        if ue!=.None || u.google!=digest {return google_error(q,.failed)}
        q.user=u
        session:=web_session(q,{.Google,digest},now)
        if session=="" {return google_error(q,.busy)}
        return google_redirect("/",fmt.tprintf("%s%s",web_cookie(q,session),clear_cookie))
    }
    ticket,ok:=google_store(sv,{google=digest,ip=x.ip,expires=now+GOOGLE_TTL},now)
    if !ok {return google_error(q,.busy)}
    return google_redirect("/signup/google",google_cookie(q,ticket))
}

@(private)
google_finish :: proc(q:^HTTP_Request,now:i64) -> HTTP_Response {
    sv:=q.sv
    cookie:[32]u8
    if !kai.hex_parse(q.oauth,cookie[:]) {return http_error(401)}
    x:=sv.http.google_flows[cookie]
    if x.expires<=now || x.google=={} {return http_error(401)}
    input:struct {mode,handle,name,invite,operator:string}
    if !web_body(q,&input) {return http_error(400)}
    res:HTTP_Response
    switch input.mode {
    case "link":
        if err:=web_recent(q,now);err.status!=0 {return err}
        if q.user.google!={} {return http_error(409)}
        if e:=authority.user_google_link(sv.backing,q.user.id,x.google);e!=.None {return web_result(e)}
        delete_key(&sv.http.google_flows,cookie)
        res=web_result(.None)
    case "create":
        if !authority.handle_valid(input.handle) {return http_error(400,"invalid_handle")}
        if input.name=="" {input.name=input.handle}
        if !kai.name_valid(input.name) {return http_error(400)}
        signup,err:=web_signup(q,input.handle,input.invite,input.operator,now)
        if err.status!=0 {return err}
        if !web_session_room(sv,now,{}) {return http_error(503)}
        user,e:=authority.user_create_google(sv.backing,input.handle,input.name,x.google)
        if e!=.None {return web_result(e)}
        q.user=user
        invite_error:=web_signup_done(sv,user.id,q.ip,signup,now)
        delete_key(&sv.http.google_flows,cookie)
        session:=web_session(q,{.Google,x.google},now)
        if session=="" {return http_error(503)}
        res=http_json(struct {user:Web_User,invite_error:string `json:",omitempty"`}{web_user(&q.user),invite_error},201)
        res.headers=web_cookie(q,session)
    case: return http_error(400)
    }
    res.headers=fmt.tprintf("%s%s",res.headers,google_cookie(q,""))
    return res
}
