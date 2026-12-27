package hub

import "core:crypto/ecdsa"
import "core:crypto/rsa"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:net"
import "core:time"
import "mirai:std/base"
import "core:testing"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

@(private="file")
AUTH :: "/api/v1/auth/"
@(private)
Test_Key :: struct {ec:ecdsa.Private_Key,ed:kai.Identity,id:[16]u8,cose:[]u8}
@(private)
test_passkey :: proc(t:^testing.T,ec:bool) -> (k:Test_Key) {
    k.id=kai.random_id([16]u8)
    w:=kai.writer_make(context.temp_allocator)
    if ec {
        testing.expect(t,ecdsa.private_key_generate(&k.ec,.SECP256R1))
        point:[65]u8
        ecdsa.private_key_public_bytes(&k.ec,point[:])
        kai.write_bytes(&w,{0xa5,1,2,3,0x26,0x20,1,0x21,0x58,32})
        kai.write_bytes(&w,point[1:33])
        kai.write_bytes(&w,{0x22,0x58,32})
        kai.write_bytes(&w,point[33:])
    } else {
        k.ed=kai.identity_make()
        kai.write_bytes(&w,{0xa4,1,1,3,0x27,0x20,6,0x21,0x58,32})
        kai.write_bytes(&w,k.ed.key[:])
    }
    k.cose=w.data[:]
    return
}

@(private)
test_auth_body :: proc(h:^HTTP_Test,k:^Test_Key,start:string,wrong:="",count:u32=2) -> string {
    create:=start!=""
    path:=create?AUTH+"register/start":AUTH+"login/start"
    text:=web_test_call(h,path,"POST",create?start:"{}")
    x:struct {challenge_id:string,publicKey:struct {challenge:string,hints:[]string}}
    testing.expect(h.t,json.unmarshal(transmute([]u8)text,&x,allocator=context.temp_allocator)==nil && len(x.publicKey.challenge)==43,text)
    testing.expect(h.t,len(x.publicKey.hints)==1 && x.publicKey.hints[0]=="client-device",text)
    testing.expect(h.t,!strings.contains(text,"authenticatorAttachment"),text)
    origin:=wrong=="origin"?"https://example.org":"https://kai.test"
    challenge:=wrong=="challenge"?"AAAA":x.publicKey.challenge
    client:=fmt.tprintf(`{{"type":"webauthn.%s","challenge":"%s","origin":"%s","crossOrigin":false}}`,create?"create":"get",challenge,origin)
    w:=kai.writer_make(context.temp_allocator)
    rp:=wrong=="rp"?"example.org":"kai.test"
    kai.write_value(&w,web_sha(transmute([]u8)rp))
    flags:u8=wrong=="UV"?1:5
    if create {flags|=0x40}
    kai.write_value(&w,flags)
    kai.write_value(&w,u32be(create?0:count))
    client_data:=web_b64(transmute([]u8)client)
    if create {
        kai.write_value(&w,[16]u8{})
        kai.write_value(&w,u16be(len(k.id)))
        kai.write_value(&w,k.id)
        kai.write_bytes(&w,k.cose)
        att:=kai.writer_make(context.temp_allocator)
        if wrong=="packed" {
            kai.write_string(&att,"\xa3\x63fmt\x66packed\x67attStmt\xa2\x63alg\x27\x63sig\x41\x01\x68authData\x58")
        } else {
            kai.write_string(&att,"\xa3\x63fmt\x64none\x67attStmt\xa0\x68authData\x58")
        }
        kai.write_value(&att,u8(len(w.data)))
        kai.write_bytes(&att,w.data[:])
        return fmt.tprintf(`{{"challenge_id":"%s","response":{{"clientDataJSON":"%s","attestationObject":"%s"}}}}`,
                           x.challenge_id,client_data,web_b64(att.data[:]))
    }
    auth:=web_b64(w.data[:])
    kai.write_value(&w,web_sha(transmute([]u8)client))
    sig:[]u8
    ed:kai.Signature
    if k.ed.key!={} {
        ed=kai.sign(&k.ed,w.data[:])
        sig=ed[:]
    } else {
        ok:bool
        sig,ok=ecdsa.sign_asn1(&k.ec,.SHA256,w.data[:],context.temp_allocator)
        testing.expect(h.t,ok)
    }
    if wrong=="signature" {sig[len(sig)-1]~=1}
    return fmt.tprintf(`{{"challenge_id":"%s","credential_id":"%s","response":{{"clientDataJSON":"%s","authenticatorData":"%s","signature":"%s"}}}}`,
                       x.challenge_id,web_b64(k.id[:]),client_data,auth,web_b64(sig))
}

@(private)
test_signup :: proc(h:^HTTP_Test,k:^Test_Key) -> string {
    h.cookie=""
    body:=test_auth_body(h,k,`{"intent":"signup","handle":"ivy","name":"Ivy","passkey_name":"Phone"}`)
    text:=web_test_call(h,AUTH+"register/finish","POST",body,201)
    x:struct {recovery_code:string}
    testing.expect(h.t,json.unmarshal(transmute([]u8)text,&x,allocator=context.temp_allocator)==nil && len(x.recovery_code)==32,text)
    testing.expect(h.t,h.cookie!="" && recovery_hash(x.recovery_code)!={})
    web_test_call(h,AUTH+"register/finish","POST",body,401)
    return x.recovery_code
}

@(test)
http_passkey_lifecycle :: proc(t:^testing.T) {
    for ec in ([]bool{true,false}) {
        h:HTTP_Test
        if !web_test_start(t,&h) {return}
        defer web_test_end(&h)
        a,b:=test_passkey(t,ec),test_passkey(t,!ec)
        test_signup(&h,&a)
        if h.cookie=="" {return}
        original:=h.cookie
        h.cookie=""
        before,_:=authority.catalog_read(h.sv.backing)
        login:=test_auth_body(&h,&a,"")
        web_test_call(&h,AUTH+"login/finish","POST",login)
        web_test_call(&h,AUTH+"login/finish","POST",login,401)
        second:=h.cookie
        me:=web_test_call(&h,"/api/v1/me")
        testing.expect(t,strings.contains(me,"Phone") && strings.contains(me,`"has_recovery_code":true`) && !strings.contains(me,"recovery_hash"),me)
        c,_:=authority.catalog_read(h.sv.backing)
        id,_:=authority.catalog_passkey(&c,a.id[:])
        u,e:=authority.user_read(h.sv.backing,id)
        testing.expect(t,e==.None && len(u.devices)==0 && len(u.passkeys)==1 && u.passkeys[0].sign_count==0 && c.generation==before.generation)
        R :: "/api/v1/repos/ivy/web"
        web_test_call(&h,"/api/v1/repos","POST",`{"name":"web"}`,201)
        web_test_call(&h,R+"/proposals","POST",`{"title":"From browser"}`)
        web_test_call(&h,R+"/proposals/1/comments","POST",`{"body":"Hello"}`)
        web_test_call(&h,R+"/proposals/1/close","POST","{}")
        web_test_call(&h,R+"/members","POST",fmt.tprintf(`{{"handle":"%s","role":"writer"}}`,test_handle(&h.a.l)))
        web_test_call(&h,R+"/invites","POST",`{"role":"reader"}`)
        web_test_call(&h,R+"/locks")
        web_test_call(&h,R+"/access","PATCH",`{"visibility":"public"}`)
        body:=test_auth_body(&h,&b,`{"intent":"add_passkey","passkey_name":"Desk"}`)
        web_test_call(&h,AUTH+"register/finish","POST",body,201)
        h.cookie=""
        web_test_call(&h,AUTH+"login/finish","POST",test_auth_body(&h,&b,"",count=0))
        current:=h.cookie
        web_test_call(&h,fmt.tprintf(AUTH+"passkeys/%s",web_b64(a.id[:])),"DELETE")
        for cookie in ([]string{original,second}) {
            h.cookie=cookie
            web_test_call(&h,"/api/v1/me",status=401)
        }
        h.cookie=current
        web_test_call(&h,fmt.tprintf(AUTH+"passkeys/%s",web_b64(b.id[:])),"DELETE",status=409)
    }
}

@(test)
http_passkey_recovery_and_failures :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    a,b:=test_passkey(t,true),test_passkey(t,false)
    code:=test_signup(&h,&a)
    if h.cookie=="" {return}
    old:=h.cookie
    h.cookie=""
    for wrong in ([]string{"origin","rp","UV","challenge","signature"}) {
        web_test_call(&h,AUTH+"login/finish","POST",test_auth_body(&h,&a,"",wrong),401)
        if wrong!="signature" {
            web_test_call(&h,AUTH+"register/finish","POST",test_auth_body(&h,&b,`{"intent":"signup","handle":"other"}`,wrong),401)
        }
    }
    web_test_call(&h,AUTH+"register/start","POST",`{"intent":"recover","handle":"ivy","recovery_code":"bad"}`,401)
    recover:=fmt.tprintf(`{{"intent":"recover","handle":"ivy","recovery_code":"%s"}}`,strings.to_lower(code,context.temp_allocator))
    body:=test_auth_body(&h,&b,recover)
    duplicate:=test_auth_body(&h,&a,recover)
    text:=web_test_call(&h,AUTH+"register/finish","POST",body)
    x:struct {recovery_code:string}
    testing.expect(t,json.unmarshal(transmute([]u8)text,&x,allocator=context.temp_allocator)==nil && len(x.recovery_code)==32 && x.recovery_code!=code)
    web_test_call(&h,AUTH+"register/start","POST",recover,401)
    web_test_call(&h,AUTH+"register/finish","POST",duplicate,403)
    web_test_call(&h,"/api/v1/me")
    h.cookie=old
    web_test_call(&h,"/api/v1/me",status=401)
}

@(test)
http_passkey_rsa :: proc(t:^testing.T) {
    key:rsa.Private_Key
    if !testing.expect(t,rsa.private_key_set_insecure_test(&key)) {return}
    n,sig:[256]u8
    testing.expect_value(t,rsa.private_key_n(&key,n[:]),256)
    w:=kai.writer_make(context.temp_allocator)
    kai.write_bytes(&w,{0xa4,1,3,3,0x39,1,0,0x20,0x59,1,0})
    kai.write_bytes(&w,n[:])
    kai.write_bytes(&w,{0x21,0x43,1,0,1})
    msg:=[]u8{1,2,3}
    testing.expect(t,rsa.sign_pkcs1(&key,.SHA256,msg,sig[:]))
    testing.expect(t,web_cose(w.data[:],msg,sig[:]))
    sig[0]~=1
    testing.expect(t,!web_cose(w.data[:],msg,sig[:]))
}

// The request a device made over UDP, approved from a browser.
@(test)
http_approves_what_udp_started :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    k:=test_passkey(t,false)
    recovery:=test_signup(&h,&k)
    if h.cookie=="" {return}
    owner:=h.cookie
    device:remote.Session
    pending :: AUTH+"device/pending?code="
    approve :: AUTH+"device/approve"
    // From the device's own address one click is enough. From another the code is typed.
    for ip in ([]string{"","192.0.2.9"}) {
        if !testing.expect_value(t,remote.session_open(&device,rig_name(&h.sv),kai.identity_make()),kai.Error.None) {return}
        defer remote.session_close(&device)
        h.real_ip=ip
        x,e:=remote.pair_start(&device,"Desk")
        if !testing.expect_value(t,e,kai.Error.None) {return}
        testing.expect_value(t,x.approve_url,fmt.tprintf("https://kai.test/pair/%s",x.code))
        web_test_call(&h,fmt.tprintf("/pair/%s",x.code),guest=true)
        preview:=fmt.tprintf(pending+"%s",x.code)
        web_test_call(&h,preview,status=401,guest=true)
        web_test_call(&h,preview,"POST","{}",405)
        web_test_call(&h,pending+"AAAA-BBBB",status=404)
        web_test_call(&h,pending+"x",status=400)
        text:=web_test_call(&h,preview)
        seen:struct {label:string,expires_ms:i64,same_ip,require_code_confirm:bool}
        testing.expect(t,json.unmarshal(transmute([]u8)text,&seen,allocator=context.temp_allocator)==nil,text)
        testing.expect(t,seen.label=="Desk" && seen.expires_ms==x.expires_ms && seen.same_ip==(ip=="") && seen.require_code_confirm==(ip!=""),text)
        testing.expect(t,!strings.contains(text,x.code),text)
        body:=fmt.tprintf(`{{"code":"%s"}}`,x.code)
        web_test_call(&h,approve,"POST",body,401,guest=true)
        web_test_call(&h,approve,"POST",body,403,csrf=false)
        if ip!="" {
            for typed in ([]string{"","AAAA-BBBB"}) {
                refused:=web_test_call(&h,approve,"POST",fmt.tprintf(`{{"code":"%s","confirm_code":"%s"}}`,x.code,typed),403)
                testing.expect_value(t,refused,`{"error":"code_confirmation_required"}`)
            }
            testing.expect_value(t,authority.user_of(h.sv.backing,device.identity.key),kai.Principal_Id{})
            bare,_:=strings.replace_all(strings.to_lower(x.code,context.temp_allocator),"-","",context.temp_allocator)
            body=fmt.tprintf(`{{"code":"%s","confirm_code":"%s"}}`,x.code,bare)
        }
        web_test_call(&h,approve,"POST",body)
        web_test_call(&h,approve,"POST",body)
        web_test_call(&h,preview,status=409)
        event,ee:=remote.event_wait(&device,3*time.Second)
        testing.expect(t,ee==.None && event.kind==.Account)
        a,ae:=remote.pair_poll(&device,x.code)
        testing.expect(t,ae==.None && a.state==.Approved && a.handle=="ivy")
    }
    h.real_ip=""
    for old in ([]string{"start","poll"}) {web_test_call(&h,fmt.tprintf(AUTH+"device/%s",old),"POST","{}",404)}
    l:remote.Session
    identity:=kai.identity_make()
    if !testing.expect_value(t,remote.session_open(&l,rig_name(&h.sv),identity),kai.Error.None) {return}
    defer remote.session_close(&l)
    x,xe:=remote.pair_start(&l,"Laptop")
    testing.expect_value(t,xe,kai.Error.None)
    web_test_call(&h,approve,"POST",fmt.tprintf(`{{"code":"%s"}}`,x.code))
    account,e:=remote.user_read(&l)
    testing.expect(t,e==.None && account.user.handle=="ivy" && len(account.user.devices)==3 && len(account.user.passkeys)==1 && account.user.passkeys[0].name=="Phone")
    h.cookie=""
    from_device:=test_session(&h,&l)
    h.cookie=owner
    web_test_call(&h,fmt.tprintf(AUTH+"devices/%s",id_text(identity.key)),"DELETE")
    h.cookie=from_device
    web_test_call(&h,"/api/v1/me",status=401)
    h.cookie=""
    next:=test_passkey(t,true)
    web_test_call(&h,AUTH+"register/finish","POST",test_auth_body(&h,&next,fmt.tprintf(`{{"intent":"recover","handle":"ivy","recovery_code":"%s"}}`,recovery)))
    h.cookie=owner
    web_test_call(&h,"/api/v1/me",status=401)
}

// A browser of the account another device of l is of, by its login token.
@(private="file")
test_session :: proc(h:^HTTP_Test,l:^remote.Session) -> string {
    original:=h.cookie
    token,_,e:=remote.web_token(l)
    testing.expect_value(h.t,e,kai.Error.None)
    web_test_call(h,AUTH+"redeem","POST",fmt.tprintf(`{{"token":"%s"}}`,token),guest=true)
    browser:=h.cookie
    testing.expect(h.t,browser!=original)
    h.cookie=original
    return browser
}

// Whose token it is can be asked without spending it, and signs nobody in.
@(test)
http_token_is_previewed_before_it_signs_in :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    h.cookie=""
    token,_,_:=remote.web_token(&h.a.l)
    body:=fmt.tprintf(`{{"token":"%s"}}`,token)
    preview :: AUTH+"redeem/preview"
    web_test_call(&h,preview,status=405)
    web_test_call(&h,preview,"POST",body,403,csrf=false)
    web_test_call(&h,preview,"POST",`{"token":"x"}`,401)
    for _ in 0..<2 {
        testing.expect_value(t,web_test_call(&h,preview,"POST",body),fmt.tprintf(`{{"handle":"%s","name":"ana"}}`,test_handle(&h.a.l)))
        testing.expect(t,h.cookie=="")
    }
    web_test_call(&h,AUTH+"redeem","POST",body)
    testing.expect(t,h.cookie!="")
    web_test_call(&h,preview,"POST",body,401)
    web_test_call(&h,AUTH+"redeem","POST",body,401)
}

// An account made from a command line is recovered in a browser with the code it was told.
@(test)
http_recovers_an_account_registered_over_udp :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    l:remote.Session
    if !testing.expect_value(t,remote.session_open_guest(&l,rig_name(&h.sv)),kai.Error.None) {return}
    defer remote.session_close(&l)
    made,e:=remote.user_register(&l,"ben","Ben","pc")
    testing.expect_value(t,e,kai.Error.None)
    h.cookie=""
    k:=test_passkey(t,true)
    recover:=fmt.tprintf(`{{"intent":"recover","handle":"ben","recovery_code":"%s"}}`,made.recovery_code)
    web_test_call(&h,AUTH+"register/finish","POST",test_auth_body(&h,&k,recover))
    testing.expect(t,strings.contains(web_test_call(&h,"/api/v1/me"),`"handle":"ben"`))
}

@(test)
http_passkey_closed_signup :: proc(t:^testing.T) {
    h:=HTTP_Test{t=t,folder=base.test_folder(t,"kai-closed")}
    why,ok:=server_start(&h.sv,{root=rig_root(h.folder),host="127.0.0.1",port= -1,http="127.0.0.1:0",http_public="https://kai.test"})
    if !testing.expect(t,ok,why) {return}
    defer server_stop(&h.sv)
    start :: AUTH+"register/start"
    web_test_call(&h,start,"POST",`{"intent":"signup","handle":"ivy"}`,403)
    web_test_call(&h,start,"POST",`{"intent":"signup","handle":"ivy","invite_code":"NO"}`,403)
    k:=test_passkey(t,true)
    operator:=fmt.tprintf(`{{"intent":"signup","handle":"ivy","operator":"%s"}}`,id_text(h.sv.operator))
    web_test_call(&h,AUTH+"register/finish","POST",test_auth_body(&h,&k,operator),201)
    web_test_call(&h,"/api/v1/repos","POST",`{"name":"web"}`,201)
    info:=web_test_call(&h,"/api/v1/repos/ivy/web/invites","POST",`{"role":"writer"}`)
    invite:struct {code:string}
    if !testing.expect(t,json.unmarshal(transmute([]u8)info,&invite,allocator=context.temp_allocator)==nil && invite.code!="") {return}
    h.cookie=""
    signup:=fmt.tprintf(`{{"intent":"signup","handle":"gus","invite_code":"%s"}}`,invite.code)
    alt:=test_passkey(t,false)
    web_test_call(&h,AUTH+"register/finish","POST",test_auth_body(&h,&alt,signup),201)
    web_test_call(&h,"/api/v1/repos/ivy/web")
    web_test_call(&h,start,"POST",signup,403)
}

@(test)
http_passkey_expiry_and_quota :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    k:=test_passkey(t,true)
    test_signup(&h,&k)
    login:=test_auth_body(&h,&k,"")
    sync.mutex_lock(&h.sv.membership_lock)
    for _,&v in h.sv.http.challenges {v.expires=1}
    sync.mutex_unlock(&h.sv.membership_lock)
    web_test_call(&h,AUTH+"login/finish","POST",login,401)
    // The existing UDP fixture consumed the first of three daily slots.
    other:=test_passkey(t,false)
    signup:=test_auth_body(&h,&other,`{"intent":"signup","handle":"last"}`)
    web_test_call(&h,AUTH+"register/finish","POST",signup,201)
    web_test_call(&h,AUTH+"register/start","POST",`{"intent":"signup","handle":"fourth"}`,429)
    h.real_ip="192.0.2.1"
    proxy_key:=test_passkey(t,false)
    proxied:=test_auth_body(&h,&proxy_key,`{"intent":"signup","handle":"fourth"}`)
    h.real_ip="192.0.2.2"
    web_test_call(&h,AUTH+"register/finish","POST",proxied,403)
    web_test_call(&h,AUTH+"register/finish","POST",test_auth_body(&h,&proxy_key,`{"intent":"signup","handle":"fourth"}`),201)
    h.real_ip=""
    for i in 0..<9 {
        web_test_call(&h,AUTH+"register/start","POST",`{"intent":"recover","handle":"ivy","recovery_code":"wrong"}`,i<8?401:429)
    }
}

@(test)
http_passkey_admin_merge_and_unlock :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    owner:=h.cookie
    k:=test_passkey(t,false)
    test_signup(&h,&k)
    browser:=h.cookie
    h.cookie=owner
    web_test_call(&h,HTTP_GAME+"/members","POST",`{"handle":"ivy","role":"admin"}`)
    h.cookie=browser
    a:=&h.a
    base_rev:=rig_commit(t,&a.s,&a.identity,{{"license","base"}})
    _,e:=remote.publish(&a.l,&a.s,h.repo,"main",{},base_rev,nil)
    testing.expect_value(t,e,kai.Error.None)
    P :: HTTP_GAME+"/proposals"
    web_test_call(&h,P,"POST",`{"title":"Web merge"}`)
    head:=rig_commit(t,&a.s,&a.identity,{{"readme","change"}},{base_rev})
    testing.expect_value(t,remote.push(&a.l,&a.s,h.repo,head,{base_rev}),kai.Error.None)
    _,se:=remote.proposal_submit(&a.l,h.repo,1,0,head,"Change")
    testing.expect_value(t,se,kai.Error.None)
    testing.expect_value(t,remote.lock_set(&a.l,h.repo,"readme",{}),kai.Error.None)
    web_test_call(&h,P+"/1/merge","POST",`{"solution":1}`,409)
    web_test_call(&h,HTTP_GAME+"/locks?path=readme","DELETE",status=403)
    web_test_call(&h,HTTP_GAME+"/locks?path=readme&force=1","DELETE")
    web_test_call(&h,P+"/1/merge","POST",`{"solution":1}`)
    refs,re:=authority.refs_kept(h.sv.backing,h.repo)
    testing.expect(t,re==.None && authority.refs_branch(&refs,"main")==head)
}

@(test)
http_passkey_origins_and_cose_constraints :: proc(t:^testing.T) {
    sv:=Server{http_port=8123}
    q:=HTTP_Request{sv=&sv,host="localhost:8123"}
    origin,rp:=web_rp(&q)
    testing.expect(t,origin=="http://localhost:8123" && rp=="localhost")
    q.host="unrelated.example"
    origin,rp=web_rp(&q)
    testing.expect(t,origin=="http://127.0.0.1:8123" && rp=="127.0.0.1")
    sv.options.http_public="https://kai.test:8443/"
    origin,rp=web_rp(&q)
    testing.expect(t,origin=="https://kai.test:8443" && rp=="kai.test")
    for ec in ([]bool{false,true}) {
        k:=test_passkey(t,ec)
        testing.expect(t,web_cose(k.cose))
        for n in 0..<len(k.cose) {testing.expect(t,!web_cose(k.cose[:n]))}
        k.cose[6]=2
        testing.expect(t,!web_cose(k.cose))
    }
}

@(test)
http_proxy_address_and_origins :: proc(t:^testing.T) {
    public :: "https://kai.test"
    local:=kai.ip_of(net.IP4_Loopback)
    client:=kai.ip_of(net.IP4_Address{192,0,2,1})
    for bad in ([]string{"","x","1.2.3.4:80","[::1]:80","192.0.2.1, 192.0.2.2","192.0.2.999","192.0.2.1."}) {
        testing.expect_value(t,http_client_ip(local,public,bad),local)
    }
    testing.expect_value(t,http_client_ip(client,public,"192.0.2.2"),client)
    testing.expect_value(t,http_client_ip({15=2},public,"192.0.2.1"),kai.Ip{})
    testing.expect_value(t,http_client_ip({15=1},public,"192.0.2.1"),client)
    testing.expect_value(t,http_client_ip(local,public,"2001:db8::1234"),kai.Ip{0=0x20,1=1,2=0xd,3=0xb8})
    for origin in ([]string{public,"http://localhost:8080/","https://[::1]:8443","https://kai.test:80"}) {
        testing.expect(t,http_origin_valid(origin),origin)
    }
    for bad in ([]string{"https://Kai.test","https://kai.test:443","http://localhost:80","https://[::1]:443/","https://kai.test:0443","https://kai.test:65536","https://kai.test:","https://kai.test:abc"}) {
        testing.expect(t,!http_origin_valid(bad),bad)
    }
}

@(test)
http_proxy_rate_and_pending_limits :: proc(t:^testing.T) {
    for public in ([]string{"https://kai.test",""}) {
        h:=HTTP_Test{t=t,folder=base.test_folder(t,"kai-proxy")}
        why,ok:=server_start(&h.sv,{root=rig_root(h.folder),host="127.0.0.1",port= -1,http="127.0.0.1:0",http_public=public})
        if !testing.expect(t,ok,why) {return}
        defer server_stop(&h.sv)
        h.real_ip="192.0.2.1"
        for i in 0..<17 {web_test_call(&h,AUTH+"login/start","POST","{}",i<16?200:429)}
        h.real_ip="192.0.2.2"
        status:=public==""?429:200
        web_test_call(&h,AUTH+"login/start","POST","{}",status)
        sync.mutex_lock(&h.sv.membership_lock)
        for _,&x in h.sv.http.challenges {x.expires=1}
        sync.mutex_unlock(&h.sv.membership_lock)
        h.real_ip="192.0.2.1"
        web_test_call(&h,AUTH+"login/start","POST","{}")
        body :: `{"intent":"recover","handle":"a","recovery_code":"bad"}`
        for i in 0..<9 {web_test_call(&h,AUTH+"register/start","POST",body,i<8?401:429)}
        h.real_ip="192.0.2.2"
        web_test_call(&h,AUTH+"register/start","POST",body,public==""?429:401)
        // Fill the request budget without delaying the test for as many round trips.
        sync.mutex_lock(&h.sv.membership_lock)
        bucket:=http_client_ip(kai.ip_of(net.IP4_Loopback),public,"192.0.2.1")
        now:=time.now()._nsec/1_000_000_000
        for _ in 0..<60 {rate_take(&h.sv.http.auth_rate,bucket,now,60,60)}
        sync.mutex_unlock(&h.sv.membership_lock)
        for client,i in ([]string{"192.0.2.1","192.0.2.2"}) {
            h.real_ip=client
            limited:=i==0 || public==""
            web_test_call(&h,AUTH+"login/start","POST","{}",limited?429:200)
            web_test_call(&h,AUTH+"device/pending",status=limited?429:401)
        }
    }
}

@(test)
http_direct_auth_and_device_revocation :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    device:=h.cookie
    k:=test_passkey(t,false)
    add :: `{"intent":"add_passkey"}`
    web_test_call(&h,AUTH+"register/finish","POST",test_auth_body(&h,&k,add,"packed"),201)
    browser:=test_session(&h,&h.a.l)
    another:=test_passkey(t,true)
    finish:=test_auth_body(&h,&another,add)
    sync.mutex_lock(&h.sv.web.lock)
    for _,&grant in h.sv.web.sessions {grant.created_ms-=601000}
    sync.mutex_unlock(&h.sv.web.lock)
    remove:=fmt.tprintf(AUTH+"devices/%s",id_text(h.a.identity.key))
    passkey:=fmt.tprintf(AUTH+"passkeys/%s",web_b64(k.id[:]))
    for cookie in ([]string{browser,device}) {
        h.cookie=cookie
        for row in ([][3]string{{AUTH+"register/start","POST",add},{AUTH+"device/approve","POST","{}"},
             {remove,"DELETE",""},{passkey,"DELETE",""},{AUTH+"recovery/rotate","POST","{}"}}) {
            err:=web_test_call(&h,row[0],row[1],row[2],403)
            testing.expect_value(t,err,`{"error":"reauth_required"}`)
        }
    }
    testing.expect_value(t,web_test_call(&h,AUTH+"register/finish","POST",finish,403),`{"error":"reauth_required"}`)
    h.cookie=""
    web_test_call(&h,AUTH+"login/finish","POST",test_auth_body(&h,&k,""))
    testing.expect_value(t,remote.lock_set(&h.a.l,h.repo,"owned",{}),kai.Error.None)
    testing.expect(t,strings.contains(web_test_call(&h,HTTP_GAME+"/locks"),`"own":true`))
    web_test_call(&h,HTTP_GAME+"/locks?path=owned","DELETE")
    web_test_call(&h,remove,"DELETE")
    for cookie in ([]string{browser,device}) {
        h.cookie=cookie
        web_test_call(&h,"/api/v1/me",status=401)
    }
}

@(test)
http_session_credential_rechecked_on_stream :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    k:=test_passkey(t,false)
    web_test_call(&h,AUTH+"register/finish","POST",test_auth_body(&h,&k,`{"intent":"add_passkey"}`),201)
    web_test_call(&h,AUTH+"login/finish","POST",test_auth_body(&h,&k,""))
    s:=web_test_connect(&h)
    defer net.close(s)
    req:=fmt.tprintf("GET /api/v1/events?repo=studio%%2Fgame HTTP/1.1\r\nHost: localhost\r\nCookie: %s\r\n\r\n",h.cookie)
    http_send(s,transmute([]u8)req)
    buf:[1024]u8
    n,_:=net.recv_tcp(s,buf[:])
    testing.expect(t,n>0 && strings.contains(string(buf[:n]),"text/event-stream"))
    // Bypass web_purge to model a credential change by another authority writer.
    user:=authority.user_of(h.sv.backing,h.a.identity.key)
    testing.expect_value(t,authority.user_passkey_remove(h.sv.backing,user,k.id[:],time.now()._nsec),authority.Error.None)
    http_notify(&h.sv,h.repo,.locks)
    left,e:=net.recv_tcp(s,buf[:])
    testing.expect(t,left==0 && e!=.Would_Block)
    web_test_call(&h,"/api/v1/me",status=401)
}


@(test)
http_cli_recovery_rotation :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    original:=h.cookie
    user:=authority.user_of(h.sv.backing,h.a.identity.key)
    u,e:=authority.user_read(h.sv.backing,user)
    registered:=u.recovery_hash
    testing.expect(t,e==.None && registered!={} && len(u.passkeys)==0)
    rotate :: AUTH+"recovery/rotate"
    web_test_call(&h,rotate,"POST","{}",401,guest=true)
    web_test_call(&h,rotate,"POST","{}",403,csrf=false)
    recover:string
    for _ in 0..<2 {
        text:=web_test_call(&h,rotate,"POST","{}")
        x:struct {recovery_code:string}
        testing.expect(t,json.unmarshal(transmute([]u8)text,&x,allocator=context.temp_allocator)==nil && len(x.recovery_code)==32)
        u,e=authority.user_read(h.sv.backing,user)
        testing.expect(t,e==.None && u.recovery_hash!=registered && u.recovery_hash==recovery_hash(x.recovery_code))
        me:=web_test_call(&h,"/api/v1/me")
        testing.expect(t,strings.contains(me,`"has_recovery_code":true`) && !strings.contains(me,x.recovery_code))
        if recover!="" {web_test_call(&h,AUTH+"register/start","POST",recover,401)}
        recover=fmt.tprintf(`{{"intent":"recover","handle":"%s","recovery_code":"%s"}}`,u.handle,x.recovery_code)
    }
    h.cookie=""
    k:=test_passkey(t,true)
    web_test_call(&h,AUTH+"register/finish","POST",test_auth_body(&h,&k,recover))
    web_test_call(&h,AUTH+"register/start","POST",recover,401)
    me:=web_test_call(&h,"/api/v1/me")
    testing.expect(t,strings.contains(me,id_text(h.a.identity.key)) && strings.contains(me,web_b64(k.id[:])))
    h.cookie=original
    web_test_call(&h,"/api/v1/me",status=401)
}

@(test)
http_session_cap_and_revoke_others :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    oldest:=h.cookie
    browser:=test_session(&h,&h.a.l)
    key:=test_passkey(t,false)
    test_signup(&h,&key)
    unrelated:=h.cookie
    id:=authority.user_of(h.sv.backing,h.a.identity.key)
    q:=HTTP_Request{sv=&h.sv,user={id=id},key=h.a.identity.key}
    now:=time.now()._nsec
    latest:string
    for i in 0..<31 {
        latest=web_session(&q,web_approver(.Device,q.key[:]),now+i64(i)*WEB_MS)
        testing.expect(t,latest!="")
    }
    h.cookie=oldest
    web_test_call(&h,"/api/v1/me",status=401)
    h.cookie=browser
    testing.expect(t,strings.contains(web_test_call(&h,"/api/v1/me"),`"sessions_count":32`))
    revoke :: AUTH+"sessions/revoke-others"
    web_test_call(&h,revoke,"POST","{}",401,guest=true)
    web_test_call(&h,revoke,"POST","{}",403,csrf=false)
    testing.expect_value(t,web_test_call(&h,revoke,"POST","{}"),`{"revoked":31}`)
    testing.expect_value(t,web_test_call(&h,revoke,"POST","{}"),`{"revoked":0}`)
    testing.expect(t,strings.contains(web_test_call(&h,"/api/v1/me"),`"sessions_count":1`))
    h.cookie=fmt.tprintf("__Host-kai_session=%s",latest)
    web_test_call(&h,"/api/v1/me",status=401)
    h.cookie=unrelated
    web_test_call(&h,"/api/v1/me")
}
