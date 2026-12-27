package hub

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

Google_Test :: struct {
    using h:HTTP_Test,
    listener:net.TCP_Socket,
    worker:^thread.Thread,
    port:int,
    stop,stalled:bool,
}

@(private)
google_test_start :: proc(t:^testing.T,g:^Google_Test) -> bool {
    listener,e:=net.listen_tcp({net.IP4_Loopback,0})
    if !testing.expect(t,e==nil) {return false}
    bound,_:=net.bound_endpoint(listener)
    g.listener,g.port=listener,bound.port
    o:=Server_Options{google_client_id="client",google_client_secret="test&+secret",
                      google_auth_url=fmt.tprintf("http://127.0.0.1:%d/auth",bound.port),
                      google_token_url=fmt.tprintf("http://127.0.0.1:%d/token",bound.port)}
    if !web_test_start(t,&g.h,o) {net.close(listener);return false}
    g.worker=thread.create_and_start_with_poly_data(g,proc(g:^Google_Test) {
        defer kai.thread_end()
        for !sync.atomic_load(&g.stop) {
            s,_,err:=net.accept_tcp(g.listener)
            if err!=nil {return}
            defer net.close(s)
            if sync.atomic_load(&g.stop) {return}
            net.set_option(s,.Receive_Timeout,2*time.Second)
            w:=HTTP_Worker{socket=s,sv=&g.sv}
            q:=HTTP_Request{worker=&w,sv=&g.sv}
            if http_read(&q)!=0 || q.method!="POST" || q.path!="/token" {continue}
            google_mock_token(g,s,string(q.body))
        }
    })
    return testing.expect(t,g.worker!=nil)
}

@(private)
google_test_stop :: proc(g:^Google_Test) {
    sync.atomic_store(&g.stop,true)
    if s,e:=net.dial_tcp(net.IP4_Loopback,g.port);e==nil {net.close(s)}
    thread.join(g.worker)
    thread.destroy(g.worker)
    net.close(g.listener)
    web_test_end(&g.h)
}

// The mock code encodes the subject, nonce and expected PKCE challenge.
// A wrong form, verifier or redirect URI never produces a token.
@(private)
google_mock_token :: proc(g:^Google_Test,s:net.TCP_Socket,body:string) {
    if !strings.contains(body,"grant_type=authorization_code&client_id=client&client_secret=test%26%2Bsecret&redirect_uri=https%3A%2F%2Fkai.test%2Fapi%2Fv1%2Fauth%2Fgoogle%2Fcallback&") {return}
    code,_:=http_decode(mock_param(body,"&code="),true)
    sub,rest:=http_split(code,':')
    nonce,challenge:=http_split(rest,':')
    verifier:=mock_param(body,"&code_verifier=")
    hash:=web_sha(transmute([]u8)verifier)
    if len(verifier)<43 || web_b64(hash[:])!=challenge {return}
    if sub=="shutdown" {
        sync.atomic_store(&g.stalled,true)
        for !sync.atomic_load(&g.stop) {time.sleep(5*time.Millisecond)}
        return
    }
    if sub=="stall" {
        sync.atomic_store(&g.stalled,true)
        time.sleep(600*time.Millisecond)
        sync.atomic_store(&g.stalled,false)
    }
    iss,aud:="https://accounts.google.com","client"
    exp:=time.now()._nsec/1_000_000_000+60
    status:=200
    switch sub {
    case "wrong-iss": iss="elsewhere"
    case "wrong-aud": aud="other"
    case "wrong-nonce": nonce="other"
    case "expired": exp-=60
    case "bare": iss="accounts.google.com"
    case "redirect": status=302
    }
    payload:=fmt.tprintf(`{{"iss":"%s","aud":"%s","sub":"%s","exp":%d,"nonce":"%s"}}`,iss,aud,sub,exp,nonce)
    text:=fmt.tprintf(`{{"id_token":"e30.%s.c2ln","access_token":"unused"}}`,web_b64(transmute([]u8)payload))
    if sub=="oversized" {text=fmt.tprintf("%s%17000s",text," ")}
    reply:=fmt.tprintf("HTTP/1.1 %d Mock\r\nContent-Type: application/json\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s",status,len(text),text)
    http_send(s,transmute([]u8)reply)
}

@(private)
google_begin :: proc(g:^Google_Test,sub:string,link:=false) -> string {
    text:=web_test_call(&g.h,GOOGLE_PATH+"/start","POST",link?`{"intent":"link"}`:"{}")
    out:struct {url:string}
    testing.expect(g.t,json.unmarshal(transmute([]u8)text,&out,allocator=context.temp_allocator)==nil)
    testing.expect(g.t,strings.has_prefix(out.url,fmt.tprintf("%s?",g.sv.options.google_auth_url)) &&
        strings.contains(out.url,"client_id=client&redirect_uri=https%3A%2F%2Fkai.test%2Fapi%2Fv1%2Fauth%2Fgoogle%2Fcallback&response_type=code&scope=openid&") &&
        strings.contains(out.url,"code_challenge_method=S256") && strings.contains(out.url,"prompt=select_account") &&
        !strings.contains(out.url,"secret") && len(g.oauth)==len("__Host-kai_oauth=")+64,text)
    state,nonce:=mock_param(out.url,"&state="),mock_param(out.url,"&nonce=")
    challenge:=mock_param(out.url,"&code_challenge=")
    testing.expect(g.t,len(state)==64 && len(nonce)==64 && state!=nonce && len(challenge)==43)
    return fmt.tprintf(GOOGLE_PATH+"/callback?state=%s&code=%s%%3A%s%%3A%s",state,sub,nonce,challenge)
}

@(private)
google_visit :: proc(g:^Google_Test,sub:string,location:string,link:=false) {
    path:=google_begin(g,sub,link)
    before:=g.oauth
    web_test_call(&g.h,path,status=302,csrf=false)
    testing.expect(g.t,strings.has_prefix(g.headers,"HTTP/1.1 302 Found") && strings.contains(g.headers,fmt.tprintf("Location: %s\r\n",location)),g.headers)
    testing.expect(g.t,before!=g.oauth && (g.oauth!="")==(location=="/signup/google"))
}

@(test)
http_google_signup_login_and_unlink :: proc(t:^testing.T) {
    g:Google_Test
    if !google_test_start(t,&g) {return}
    defer google_test_stop(&g)
    h:=&g.h
    g.cookie=""
    testing.expect(t,strings.contains(web_test_call(h,"/api/v1/me"),`"google_enabled":true`))
    google_visit(&g,"first","/signup/google")
    ticket:=g.oauth
    signup:=`{"mode":"create","handle":"NewUser","name":"New User"}`
    web_test_call(h,GOOGLE_PATH+"/finish","POST",signup,401,guest=true)
    web_test_call(h,GOOGLE_PATH+"/finish","POST",`{"mode":"create","handle":"admin"}`,400)
    web_test_call(h,GOOGLE_PATH+"/finish","POST",`{"mode":"create","handle":"studio"}`,409)
    reply:=web_test_call(h,GOOGLE_PATH+"/finish","POST",signup,201)
    testing.expect(t,!strings.contains(reply,"recovery_code") && g.oauth=="" && g.cookie!="")
    g.oauth=ticket
    web_test_call(h,GOOGLE_PATH+"/finish","POST",signup,401)
    me:=web_test_call(h,"/api/v1/me")
    testing.expect(t,strings.contains(me,`"google_linked":true`) && strings.contains(me,`"has_recovery_code":false`) && strings.contains(me,"NewUser"),me)
    c,e:=authority.catalog_read(g.sv.backing)
    digest:=web_sha(transmute([]u8)string("google\x00first"))
    id:=c.google_owner[digest]
    testing.expect(t,e==.None && id!={} && !strings.contains(me,id_text(digest)))
    first:=g.cookie
    web_test_call(h,GOOGLE_PATH,"DELETE",status=409)
    g.cookie=""
    google_visit(&g,"first","/")
    second:=g.cookie
    testing.expect(t,second!="" && second!=first)
    key:=test_passkey(t,false)
    body:=test_auth_body(h,&key,`{"intent":"add_passkey"}`)
    web_test_call(h,"/api/v1/auth/register/finish","POST",body,201)
    testing.expect(t,strings.contains(web_test_call(h,GOOGLE_PATH,"DELETE",status=403),"reauth_required"))
    web_test_call(h,"/api/v1/auth/recovery/rotate","POST","{}",403)
    g.cookie=""
    web_test_call(h,"/api/v1/auth/login/finish","POST",test_auth_body(h,&key,""))
    web_test_call(h,GOOGLE_PATH,"DELETE")
    testing.expect(t,strings.contains(web_test_call(h,"/api/v1/me"),`"google_linked":false`))
    for old in ([]string{first,second}) {
        g.cookie=old
        web_test_call(h,"/api/v1/me",status=401)
    }
    c,_=authority.catalog_read(g.sv.backing)
    testing.expect(t,digest not_in c.google_owner)
}

@(test)
http_google_link_conflict_closed_and_recovery :: proc(t:^testing.T) {
    g:Google_Test
    if !google_test_start(t,&g) {return}
    defer google_test_stop(&g)
    h:=&g.h
    owner:=g.cookie
    web_test_call(h,GOOGLE_PATH+"/start","POST",`{"intent":"link"}`,401,guest=true)
    google_visit(&g,"bare","/#settings",true)
    testing.expect(t,strings.contains(web_test_call(h,"/api/v1/me"),`"google_linked":true`))
    a,b:=test_passkey(t,false),test_passkey(t,false)
    recovery:=test_signup(h,&a)
    ivy:=g.cookie
    google_test_error(&g,google_begin(&g,"bare",true),"already_linked")
    path:=google_begin(&g,"other",true)
    g.cookie=owner
    google_test_error(&g,path,"reauth_required")
    g.cookie=""
    sync.mutex_lock(&g.sv.membership_lock)
    g.sv.options.open=false
    sync.mutex_unlock(&g.sv.membership_lock)
    google_visit(&g,"bare","/")
    testing.expect(t,strings.contains(web_test_call(h,"/api/v1/me"),test_handle(&g.a.l)))
    g.cookie=""
    google_visit(&g,"other","/signup/google")
    web_test_call(h,GOOGLE_PATH+"/finish","POST",`{"mode":"create","handle":"blocked"}`,403)
    web_test_call(h,GOOGLE_PATH+"/finish","POST",`{"mode":"link"}`,401)
    web_test_call(h,"/api/v1/auth/login/finish","POST",test_auth_body(h,&a,""))
    web_test_call(h,GOOGLE_PATH+"/finish","POST",`{"mode":"link"}`)
    testing.expect(t,g.oauth=="" && strings.contains(web_test_call(h,"/api/v1/me"),`"google_linked":true`))
    g.cookie=""
    google_visit(&g,"other","/")
    google:=g.cookie
    g.cookie=""
    body:=test_auth_body(h,&b,fmt.tprintf(`{{"intent":"recover","handle":"ivy","recovery_code":"%s"}}`,recovery))
    web_test_call(h,"/api/v1/auth/register/finish","POST",body)
    c,_:=authority.catalog_read(g.sv.backing)
    u,e:=authority.user_read(g.sv.backing,c.passkey_owner[string(b.id[:])])
    testing.expect(t,e==.None && u.google=={} && len(c.google_owner)==1 && web_sha(transmute([]u8)string("google\x00other")) not_in c.google_owner)
    for old in ([]string{ivy,google}) {
        g.cookie=old
        web_test_call(h,"/api/v1/me",status=401)
    }
    g.cookie=""
    google_visit(&g,"other","/signup/google")
    web_test_call(h,GOOGLE_PATH+"/finish","POST",fmt.tprintf(`{{"mode":"create","handle":"allowed","operator":"%s"}}`,id_text(g.sv.operator)),201)
}

@(private)
google_test_error :: proc(g:^Google_Test,path,code:string,loc:=#caller_location) {
    body:=web_test_call(&g.h,path,status=302,csrf=false,loc=loc)
    testing.expect(g.t,body=="" && strings.contains(g.headers,fmt.tprintf("Location: /#google-error=%s\r\n",code)) &&
                   strings.contains(g.headers,"Set-Cookie: __Host-kai_oauth=;") && g.oauth=="",g.headers,loc=loc)
}

@(test)
http_google_host_cookies :: proc(t:^testing.T) {
    g:Google_Test
    if !google_test_start(t,&g) {return}
    defer google_test_stop(&g)
    session:=g.cookie
    testing.expect(t,strings.has_prefix(session,"__Host-kai_session="))
    g.cookie=strings.trim_prefix(session,"__Host-")
    testing.expect(t,strings.contains(web_test_call(&g.h,"/api/v1/me"),`"authenticated":false`))
    g.cookie=fmt.tprintf("%s; kai_session=ignored",session)
    testing.expect(t,strings.contains(web_test_call(&g.h,"/api/v1/me"),`"authenticated":true`))
    path:=google_begin(&g,"host")
    oauth:=g.oauth
    g.oauth=strings.trim_prefix(oauth,"__Host-")
    google_test_error(&g,path,"invalid_state")
    g.oauth=fmt.tprintf("%s; kai_oauth=ignored",oauth)
    web_test_call(&g.h,path,status=302)
    testing.expect(t,strings.contains(g.headers,"Location: /signup/google\r\n"))
    web_test_call(&g.h,"/api/v1/auth/logout","POST","{}")
    testing.expect(t,g.cookie=="" && strings.contains(g.headers,"Set-Cookie: __Host-kai_session=;"))

    local:HTTP_Test
    if !web_test_start(t,&local,{http_public="http://localhost:8080",google_client_id="client",google_client_secret="secret"}) {return}
    defer web_test_end(&local)
    testing.expect(t,strings.has_prefix(local.cookie,"kai_session="))
    testing.expect(t,strings.contains(web_test_call(&local,"/api/v1/me"),`"authenticated":true`))
    start:=web_test_call(&local,GOOGLE_PATH+"/start","POST","{}")
    testing.expect(t,strings.has_prefix(local.oauth,"kai_oauth="))
    state:=mock_param(start,"&state=")
    web_test_call(&local,fmt.tprintf(GOOGLE_PATH+"/callback?state=%s&error=access_denied",state),status=302)
    testing.expect(t,local.oauth=="" && strings.contains(local.headers,"Location: /#google-error=cancelled\r\n"),local.headers)
}

@(test)
http_google_callback_checks_and_bounds :: proc(t:^testing.T) {
    g:Google_Test
    if !google_test_start(t,&g) {return}
    defer google_test_stop(&g)
    g.cookie=""
    for suffix in ([]string{"&error=access_denied","","&error=server_error"}) {
        path,_:=http_split(google_begin(&g,"cancel"),'&')
        google_test_error(&g,fmt.tprintf("%s%s",path,suffix),suffix=="&error=server_error"?"failed":"cancelled")
    }
    path:=google_begin(&g,"subject")
    first:=g.oauth
    g.oauth=""
    google_test_error(&g,path,"invalid_state")
    _=google_begin(&g,"different")
    google_test_error(&g,path,"invalid_state")
    g.oauth=first
    google_test_error(&g,GOOGLE_PATH+"/callback?state=wrong&code=anything","invalid_state")
    g.oauth=first
    web_test_call(&g.h,path,status=302)
    testing.expect(t,strings.contains(g.headers,"Location: /signup/google\r\n"))
    g.oauth=first
    google_test_error(&g,path,"invalid_state")
    for bad in ([]string{"wrong-iss","wrong-aud","wrong-nonce","expired","","redirect","oversized"}) {
        google_test_error(&g,google_begin(&g,bad),"failed")
    }
}

@(test)
http_google_restart_replaces_flow_before_limit :: proc(t:^testing.T) {
    g:Google_Test
    if !google_test_start(t,&g) {return}
    defer google_test_stop(&g)
    g.real_ip="192.0.2.1"
    for _ in 0..<15 {
        _=google_begin(&g,"pending")
        g.oauth="" // another browser
    }
    path:=google_begin(&g,"abandoned")
    first:=g.oauth
    _=google_begin(&g,"replacement")
    testing.expect(t,first!=g.oauth)
    g.oauth=first
    google_test_error(&g,path,"invalid_state")
    web_test_call(&g.h,GOOGLE_PATH+"/start","POST","{}",429)
    g.real_ip="192.0.2.2"
    _=google_begin(&g,"other")
}

@(test)
http_google_busy_preserves_flow :: proc(t:^testing.T) {
    g:Google_Test
    if !google_test_start(t,&g) {return}
    defer google_test_stop(&g)
    g.real_ip="192.0.2.1"
    ip:=kai.ip_of(net.IP4_Address{192,0,2,1})
    other:=kai.ip_of(net.IP4_Address{192,0,2,2})
    h:=g.sv.http
    path:=google_begin(&g,"overload")
    cookie:=g.oauth
    sync.mutex_lock(&g.sv.membership_lock)
    h.google_exchanges={{true,ip},{true,ip},{},{}}
    sync.mutex_unlock(&g.sv.membership_lock)
    google_test_error(&g,path,"busy")
    g.real_ip="192.0.2.2"
    google_visit(&g,"other","/signup/google")
    g.real_ip="192.0.2.1"
    sync.mutex_lock(&g.sv.membership_lock)
    h.google_exchanges={{true,ip},{true,other},{true,other},{true,{0=1}}}
    sync.mutex_unlock(&g.sv.membership_lock)
    g.oauth=cookie
    google_test_error(&g,path,"busy")
    sync.mutex_lock(&g.sv.membership_lock)
    h.google_exchanges[3]={}
    sync.mutex_unlock(&g.sv.membership_lock)
    g.oauth=cookie
    web_test_call(&g.h,path,status=302)
    testing.expect(t,strings.contains(g.headers,"Location: /signup/google\r\n"))
    sync.mutex_lock(&g.sv.membership_lock)
    testing.expect(t,!h.google_exchanges[3].busy)
    h.google_exchanges={}
    sync.mutex_unlock(&g.sv.membership_lock)
}

@(test)
http_google_disabled_protects_last_credential :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    // Stored links survive a restart without Google credentials.
    owner:=authority.user_of(h.sv.backing,h.a.identity.key)
    testing.expect_value(t,authority.user_google_link(h.sv.backing,owner,{0=1}),authority.Error.None)
    web_test_call(&h,fmt.tprintf("/api/v1/auth/devices/%s",id_text(h.a.identity.key)),"DELETE",status=409)
    testing.expect_value(t,remote.user_device_revoke(&h.a.l,h.a.identity.key),kai.Error.Unauthorized)
    k:=test_passkey(t,false)
    test_signup(&h,&k)
    c,_:=authority.catalog_read(h.sv.backing)
    user:=c.passkey_owner[string(k.id[:])]
    testing.expect_value(t,authority.user_google_link(h.sv.backing,user,{0=2}),authority.Error.None)
    web_test_call(&h,fmt.tprintf("/api/v1/auth/passkeys/%s",web_b64(k.id[:])),"DELETE",status=409)
    me:=web_test_call(&h,"/api/v1/me")
    testing.expect(t,strings.contains(me,`"google_enabled":false`) && strings.contains(me,`"google_linked":true`))
}

@(test)
http_google_disabled :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    testing.expect(t,strings.contains(web_test_call(&h,"/api/v1/me",guest=true),`"google_enabled":false`))
    web_test_call(&h,GOOGLE_PATH+"/start","POST","{}",404)
    web_test_call(&h,GOOGLE_PATH+"/callback",status=404)
    web_test_call(&h,GOOGLE_PATH+"/finish","POST","{}",404)
    web_test_call(&h,GOOGLE_PATH,"DELETE",status=404)
    sv:Server
    sv.options={google_client_id="a",google_client_secret="b"}
    testing.expect(t,!google_enabled(&sv))
    sv.options.http_public,sv.options.google_client_id="https://kai.test",""
    testing.expect(t,!google_enabled(&sv))
    sv.options.google_client_id,sv.options.google_client_secret="a",""
    testing.expect(t,!google_enabled(&sv))
}

@(test)
http_google_stalled_exchange_allows_udp_and_rechecks_logout :: proc(t:^testing.T) {
    g:Google_Test
    if !google_test_start(t,&g) {return}
    defer google_test_stop(&g)
    path:=google_begin(&g,"stall",true)
    s:=web_test_connect(&g.h)
    defer net.close(s)
    req:=fmt.tprintf("GET %s HTTP/1.1\r\nHost: localhost\r\nCookie: %s; %s\r\n\r\n",path,g.cookie,g.oauth)
    if !testing.expect(t,http_send(s,transmute([]u8)req)) {return}
    start:=time.tick_now()
    for !sync.atomic_load(&g.stalled) && time.tick_since(start)<2*time.Second {time.sleep(time.Millisecond)}
    if !testing.expect(t,sync.atomic_load(&g.stalled)) {return}
    start=time.tick_now()
    account,e:=remote.user_read(&g.a.l)
    elapsed:=time.tick_since(start)
    testing.expectf(t,e==.None && account.user.id!={} && elapsed<300*time.Millisecond && sync.atomic_load(&g.stalled),
                    "UDP User_Read took %v during a 600 ms token exchange",elapsed)
    web_test_call(&g.h,"/api/v1/auth/logout","POST","{}")
    buf:[1024]u8
    n,_:=net.recv_tcp(s,buf[:])
    testing.expect(t,n>0 && strings.contains(string(buf[:n]),"Location: /#google-error=reauth_required\r\n"))
    u,ue:=authority.user_read(g.sv.backing,account.user.id)
    testing.expect(t,ue==.None && u.google=={})
}

@(test)
http_google_shutdown_aborts_stalled_exchange :: proc(t:^testing.T) {
    g:Google_Test
    if !google_test_start(t,&g) {return}
    defer google_test_stop(&g)
    path:=google_begin(&g,"shutdown")
    s:=web_test_connect(&g.h)
    defer net.close(s)
    req:=fmt.tprintf("GET %s HTTP/1.1\r\nHost: localhost\r\nCookie: %s\r\n\r\n",path,g.oauth)
    if !testing.expect(t,http_send(s,transmute([]u8)req)) {return}
    start:=time.tick_now()
    for !sync.atomic_load(&g.stalled) && time.tick_since(start)<2*time.Second {time.sleep(time.Millisecond)}
    if !testing.expect(t,sync.atomic_load(&g.stalled)) {return}
    sync.atomic_store(&g.sv.stopping,true)
    // The mock holds the response until teardown. The callback must release
    // its exchange slot without waiting for curl's eight-second timeout.
    start=time.tick_now()
    for time.tick_since(start)<2*time.Second {
        sync.mutex_lock(&g.sv.membership_lock)
        done:=g.sv.http.google_exchanges=={}
        sync.mutex_unlock(&g.sv.membership_lock)
        if done {return}
        time.sleep(5*time.Millisecond)
    }
    testing.expect(t,false,"Google exchange blocked shutdown")
}

@(test)
http_google_shares_signup_budget_and_invites :: proc(t:^testing.T) {
    g:Google_Test
    if !google_test_start(t,&g) {return}
    defer google_test_stop(&g)
    g.real_ip="192.0.2.100"
    g.cookie=""
    for name in ([]string{"alice","beto","carla"}) {
        google_visit(&g,name,"/signup/google")
        web_test_call(&g.h,GOOGLE_PATH+"/finish","POST",fmt.tprintf(`{{"mode":"create","handle":"%s"}}`,name),201)
        g.cookie=""
    }
    web_test_call(&g.h,"/api/v1/auth/register/start","POST",`{"intent":"signup","handle":"dora"}`,429)
    google_visit(&g,"dora","/signup/google")
    web_test_call(&g.h,GOOGLE_PATH+"/finish","POST",`{"mode":"create","handle":"dora"}`,429)
    code,e:=remote.invite_make(&g.a.l,{.Repo,([16]u8)(g.repo)},.Reader)
    if !testing.expect(t,e==.None) {return}
    web_test_call(&g.h,GOOGLE_PATH+"/finish","POST",fmt.tprintf(`{{"mode":"create","handle":"dora","invite":"%s"}}`,code),201)
    testing.expect(t,strings.contains(web_test_call(&g.h,"/api/v1/me"),"game"))
}

@(test)
http_google_expiry_and_ticket_ownership_race :: proc(t:^testing.T) {
    g:Google_Test
    if !google_test_start(t,&g) {return}
    defer google_test_stop(&g)
    h:=&g.h
    session:=g.cookie
    g.cookie=""
    path:=google_begin(&g,"expired-flow")
    sync.mutex_lock(&g.sv.membership_lock)
    for _,&x in g.sv.http.google_flows {x.expires=1}
    sync.mutex_unlock(&g.sv.membership_lock)
    google_test_error(&g,path,"invalid_state")
    google_visit(&g,"expired-ticket","/signup/google")
    sync.mutex_lock(&g.sv.membership_lock)
    for _,&x in g.sv.http.google_flows {x.expires=1}
    sync.mutex_unlock(&g.sv.membership_lock)
    web_test_call(h,GOOGLE_PATH+"/finish","POST",`{"mode":"create","handle":"late"}`,401)
    google_visit(&g,"race","/signup/google")
    ticket:=g.oauth
    g.cookie=session
    g.oauth="" // the other browser does not replace the first browser's ticket
    google_visit(&g,"race","/#settings",true)
    key:=test_passkey(t,false)
    test_signup(h,&key)
    g.oauth=ticket
    web_test_call(h,GOOGLE_PATH+"/finish","POST",`{"mode":"link"}`,409)
    web_test_call(h,GOOGLE_PATH+"/finish","POST",`{"mode":"create","handle":"again"}`,409)
    testing.expect(t,strings.contains(web_test_call(h,"/api/v1/me"),`"google_linked":false`))
}
