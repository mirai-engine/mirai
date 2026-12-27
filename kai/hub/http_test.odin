package hub

import "core:encoding/json"
import "core:fmt"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"

HTTP_GAME :: "/api/v1/repos/studio/game"
HTTP_Test :: struct {t:^testing.T,sv:Server,a:Machine,repo:kai.Repo_Id,cookie,oauth,headers:string,folder:string,real_ip:string}

@(private)
web_test_connect :: proc(h:^HTTP_Test) -> net.TCP_Socket {
    s,e:=net.dial_tcp(net.IP4_Loopback,h.sv.http_port)
    testing.expect(h.t,e==nil)
    net.set_option(s,.Receive_Timeout,3*time.Second)
    return s
}

@(private)
web_test_call :: proc(h:^HTTP_Test,path:string,method:="GET",data:="",status:=200,guest:=false,csrf:=true,loc:=#caller_location) -> string {
    s:=web_test_connect(h)
    defer net.close(s)
    cookies:=h.cookie
    if h.oauth!="" {
        cookies=cookies==""?h.oauth:fmt.tprintf("%s; %s",cookies,h.oauth)
    }
    req:=fmt.tprintf("%s %s HTTP/1.1\r\nHost: localhost\r\n%s%s%sContent-Type: application/json\r\nContent-Length: %d\r\n\r\n%s",
        method,path,h.real_ip==""?"":fmt.tprintf("X-Real-IP: %s\r\n",h.real_ip),csrf?"X-Kai-Requested: 1\r\n":"",guest || cookies==""?"":fmt.tprintf("Cookie: %s\r\n",cookies),len(data),data)
    if !testing.expect(h.t,http_send(s,transmute([]u8)req),loc=loc) {return ""}
    out:=make([dynamic]u8,context.temp_allocator)
    buf:[8192]u8
    for {
        n,e:=net.recv_tcp(s,buf[:])
        if n<=0 || e!=nil {break}
        append(&out,..buf[:n])
    }
    text:=string(out[:])
    testing.expectf(h.t,strings.has_prefix(text,fmt.tprintf("HTTP/1.1 %d ",status)),"%s %s expected %d, received %s",method,path,status,text[:min(600,len(text))],loc=loc)
    i:=strings.index(text,"\r\n\r\n")
    if i<0 {return ""}
    h.headers=text[:i]
    for line in strings.split(h.headers,"\r\n",context.temp_allocator) {
        if !strings.has_prefix(line,"Set-Cookie: ") || status>=400 {continue}
        cookie,_:=http_split(line[len("Set-Cookie: "):],';')
        name,token:=http_split(cookie,'=')
        https:=strings.has_prefix(h.sv.options.http_public,"https://")
        if https {
            testing.expect(h.t,strings.has_prefix(name,"__Host-"),line)
            name=strings.trim_prefix(name,"__Host-")
        }
        testing.expect(h.t,strings.contains(line,https?"; Path=/; HttpOnly; Secure; SameSite=Lax;":"; Path=/; HttpOnly; SameSite=Lax;") &&
                       !strings.contains(line,"Domain="),line)
        if token=="" {testing.expect(h.t,strings.contains(line,"Max-Age=0"));cookie=""}
        switch name {
        case "kai_oauth": h.oauth=cookie
        case "kai_session": h.cookie=cookie
        case: testing.expect(h.t,false,line)
        }
    }
    return text[i+4:]
}

@(private)
web_test_start :: proc(t:^testing.T,h:^HTTP_Test,options:=Server_Options{}) -> bool {
    h.t=t
    h.folder=base.test_folder(t,"kai-http")
    o:=options
    o.http="127.0.0.1:0"
    if o.http_public=="" {o.http_public="https://kai.test"}
    if !rig_start(t,&h.sv,h.folder,o) {return false}
    if !machine_open(t,&h.a,rig_name(&h.sv),h.folder,"owner") {server_stop(&h.sv);return false}
    _,repo,ok:=rig_team(t,&h.a)
    h.repo=repo
    token,url,e:=remote.web_token(&h.a.l)
    testing.expect(t,ok && e==.None && url==o.http_public && len(token)==64)
    login:=fmt.tprintf(`{{"token":"%s"}}`,token)
    web_test_call(h,"/api/v1/auth/redeem","POST",login)
    web_test_call(h,"/api/v1/auth/redeem","POST",login,401)
    return true
}

@(private)
web_test_end :: proc(h:^HTTP_Test) {machine_close(&h.a);server_stop(&h.sv)}

@(test)
http_auth_and_isolation :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    for url in ([]string{"/","/invite/ABCD","/studio/game"}) {
        testing.expect(t,strings.contains(web_test_call(&h,url),"<!doctype html>"))
    }
    testing.expect(t,strings.contains(web_test_call(&h,"/api/v1/health"),kai.PROTOCOL))
    me:=web_test_call(&h,"/api/v1/me")
    testing.expect(t,strings.contains(me,"desk") && strings.contains(me,"game"),me)
    testing.expect(t,!strings.contains(web_test_call(&h,"/api/v1/me",guest=true),"game"))
    web_test_call(&h,HTTP_GAME,status=404,guest=true)
    web_test_call(&h,HTTP_GAME+"/access","PATCH",`{"visibility":"public"}`,403,csrf=false)
    web_test_call(&h,HTTP_GAME+"/access","PATCH",`{"visibility":"public"}`)
    a:=&h.a
    main:=rig_commit(t,&a.s,&a.identity,{{"README.md","# Hello"},{"a b.txt","foo"},{"i.png","\x00\x01"}})
    _,e:=remote.publish(&a.l,&a.s,h.repo,"main",{},main,nil)
    testing.expect_value(t,e,kai.Error.None)
    overlay:=rig_commit(t,&a.s,&a.identity,{{"vault/hidden","secret"},{"private.txt","confidential"}})
    _,e=remote.private_publish(&a.l,&a.s,h.repo,{},overlay)
    testing.expect_value(t,e,kai.Error.None)
    for suffix in ([]string{"","/tree","/commits",fmt.tprintf("/commits/%s",id_text(main))}) {
        text:=web_test_call(&h,fmt.tprintf(HTTP_GAME+"%s",suffix),guest=true)
        testing.expect(t,!strings.contains(text,"vault") && !strings.contains(text,"private.txt") && !strings.contains(text,id_text(overlay)),text)
    }
    testing.expect(t,strings.contains(web_test_call(&h,HTTP_GAME,guest=true),"# Hello"))
    testing.expect_value(t,web_test_call(&h,HTTP_GAME+"/raw?path=a%20b.txt",guest=true),"foo")
    testing.expect_value(t,web_test_call(&h,HTTP_GAME+"/raw?path=i.png",guest=true),"\x00\x01")
    for suffix in ([]string{"/tree?path=vault","/blob?path=private.txt","/raw?path=vault%2Fhidden",fmt.tprintf("/tree?ref=%s",id_text(overlay))}) {
        web_test_call(&h,fmt.tprintf(HTTP_GAME+"%s",suffix),status=404,guest=true)
    }
    web_test_call(&h,HTTP_GAME+"/access",status=403,guest=true)
    text:=web_test_call(&h,HTTP_GAME+"/tree")
    testing.expect(t,strings.contains(text,"vault") && strings.contains(text,"private.txt"),text)
    blob:=web_test_call(&h,HTTP_GAME+"/blob?path=private.txt")
    testing.expect(t,strings.contains(blob,"confidential") && strings.contains(blob,`"private":true`),blob)
    testing.expect_value(t,web_test_call(&h,HTTP_GAME+"/raw?path=vault%2Fhidden"),"secret")
    web_test_call(&h,fmt.tprintf(HTTP_GAME+"/raw?ref=%s&path=private.txt",id_text(main)),status=404)
    user:=test_user(&a.l)
    testing.expect_value(t,authority.user_device_add(h.sv.backing,user,{key={0=1},name="spare"}),authority.Error.None)
    testing.expect_value(t,authority.user_device_revoke(h.sv.backing,user,a.identity.key),authority.Error.None)
    web_test_call(&h,"/api/v1/me",status=401)
    web_test_call(&h,HTTP_GAME+"/raw?path=private.txt",status=401)
}

@(test)
http_merge_history_keeps_children_before_parents_across_pages :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    a:=&h.a
    root:=rig_commit(t,&a.s,&a.identity,{{"file","base"}})
    left:=rig_commit(t,&a.s,&a.identity,{{"file","left"}},{root})
    right:=rig_commit(t,&a.s,&a.identity,{{"file","right"}},{root})
    merge:=rig_commit(t,&a.s,&a.identity,{{"file","both"}},{left,right})
    _,e:=remote.publish(&a.l,&a.s,h.repo,"main",{},merge,nil)
    if !testing.expect_value(t,e,kai.Error.None) {return}
    page :: proc(h:^HTTP_Test,path:string) -> []Web_Commit {
        body:=web_test_call(h,path)
        result:struct {ref:string,commits:[]Web_Commit}
        testing.expect(h.t,json.unmarshal(transmute([]u8)body,&result,allocator=context.temp_allocator)==nil,body)
        return result.commits
    }
    all:=page(&h,HTTP_GAME+"/commits")
    if !testing.expect_value(t,len(all),4) {return}
    testing.expect_value(t,all[0].id,id_text(merge))
    testing.expect_value(t,all[3].id,id_text(root))
    testing.expect(t,all[1].id==id_text(left) && all[2].id==id_text(right) ||
                     all[1].id==id_text(right) && all[2].id==id_text(left))
    first:=page(&h,HTTP_GAME+"/commits?limit=2")
    if !testing.expect_value(t,len(first),2) {return}
    rest:=page(&h,fmt.tprintf(HTTP_GAME+"/commits?limit=2&before=%s",first[1].id))
    if !testing.expect_value(t,len(rest),2) {return}
    for i in 0..<2 {
        testing.expect_value(t,first[i].id,all[i].id)
        testing.expect_value(t,rest[i].id,all[i+2].id)
    }
}

@(test)
http_proposal_lifecycle :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    a:=&h.a
    base_rev:=rig_commit(t,&a.s,&a.identity,{{"readme","base"}})
    _,e:=remote.publish(&a.l,&a.s,h.repo,"main",{},base_rev,nil)
    testing.expect_value(t,e,kai.Error.None)
    P :: HTTP_GAME+"/proposals"
    web_test_call(&h,P,"POST",`{"title":"Choose","body":"Two options","target_branch":"main"}`)
    testing.expect(t,strings.contains(web_test_call(&h,P+"?status=open"),"Choose"))
    chosen:kai.Revision
    for label in ([]string{"first","second"}) {
        chosen=rig_commit(t,&a.s,&a.identity,{{"readme",label}},{base_rev})
        testing.expect_value(t,remote.push(&a.l,&a.s,h.repo,chosen,{base_rev}),kai.Error.None)
        _,se:=remote.proposal_submit(&a.l,h.repo,1,0,chosen,label)
        testing.expect_value(t,se,kai.Error.None)
    }
    single:=web_test_call(&h,P+"/1/diff?solution=2")
    testing.expect(t,strings.contains(single,"base") && strings.contains(single,"second"),single)
    pair:=web_test_call(&h,P+"/1/diff?compare=1%2C2")
    testing.expect(t,strings.contains(pair,"first") && strings.contains(pair,"second"),pair)
    web_test_call(&h,P+"/1/comments","POST",`{"solution":2,"path":"readme","line":1,"body":"Useful"}`)
    web_test_call(&h,P+"/1/reviews","POST",`{"solution":2,"verdict":"approve","body":"Great"}`)
    detail:=web_test_call(&h,P+"/1")
    testing.expect(t,strings.contains(detail,"Useful") && strings.contains(detail,"Great"),detail)
    web_test_call(&h,P+"/1/merge","POST",`{"solution":2}`)
    p,pe:=remote.proposal_read(&a.l,h.repo,1)
    testing.expect(t,pe==.None && p.status==.Merged && p.merged_solution==2 && p.solutions[0].status==.Closed)
    refs,_,_:=remote.refs_read(&a.l,h.repo)
    testing.expect_value(t,authority.refs_branch(&refs,"main"),chosen)
    commits:=web_test_call(&h,HTTP_GAME+"/commits")
    testing.expect(t,strings.count(commits,`"main"`)==2 && strings.contains(commits,`"tips":[]`),commits)
    prev:=web_test_call(&h,fmt.tprintf(HTTP_GAME+"/commits?before=%s",id_text(chosen)))
    testing.expect(t,!strings.contains(prev,id_text(chosen)) && strings.contains(prev,id_text(base_rev)),prev)
    web_test_call(&h,P,"POST",`{"title":"Later"}`)
    web_test_call(&h,P+"/2/close","POST",`{"solution":0}`)
    testing.expect(t,strings.contains(web_test_call(&h,P+"?status=closed"),"Later"))
}

@(test)
http_members_invites_and_locks :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    b:Machine
    if !machine_open(t,&b,rig_name(&h.sv),h.folder,"ben") {return}
    defer machine_close(&b)
    _,_,denied:=remote.web_token(&b.l)
    testing.expect_value(t,denied,kai.Error.Unauthorized)
    _,e:=remote.user_register(&b.l,"ben","Ben","pc")
    testing.expect_value(t,e,kai.Error.None)
    web_test_call(&h,HTTP_GAME+"/members","POST",`{"handle":"@ben","role":"writer"}`)
    testing.expect(t,strings.contains(web_test_call(&h,HTTP_GAME+"/access"),"ben"))
    web_test_call(&h,HTTP_GAME+"/members/ben","DELETE")
    data:=web_test_call(&h,HTTP_GAME+"/invites","POST",`{"role":"reader","days":2,"max_uses":2,"label":"trial"}`)
    invite:struct {id,code,url:string}
    if !testing.expect(t,json.unmarshal(transmute([]u8)data,&invite,allocator=context.temp_allocator)==nil && len(invite.code)==14,data) {return}
    url:=fmt.tprintf("/api/v1/invites/%s",invite.code)
    info:=web_test_call(&h,url,guest=true)
    testing.expect(t,!strings.contains(info,"game") && strings.contains(info,"trial"),info)
    admin:=h.cookie
    token,_,_:=remote.web_token(&b.l)
    web_test_call(&h,"/api/v1/auth/redeem","POST",strings.concatenate({`{"token":"`,token,`"}`},context.temp_allocator),guest=true)
    web_test_call(&h,HTTP_GAME,status=404)
    outsider:=h.cookie
    h.cookie=admin
    web_test_call(&h,HTTP_GAME+"/access","PATCH",`{"visibility":"public"}`)
    overlay:=rig_commit(t,&h.a.s,&h.a.identity,{{"internal","members only"}})
    _,pe:=remote.private_publish(&h.a.l,&h.a.s,h.repo,{},overlay)
    testing.expect_value(t,pe,kai.Error.None)
    h.cookie=outsider
    testing.expect(t,!strings.contains(web_test_call(&h,HTTP_GAME+"/tree"),"internal"))
    web_test_call(&h,HTTP_GAME+"/raw?path=internal",status=404)
    web_test_call(&h,HTTP_GAME+"/access",status=403)
    web_test_call(&h,fmt.tprintf("%s/redeem",url),"POST","{}")
    testing.expect_value(t,web_test_call(&h,HTTP_GAME+"/raw?path=internal"),"members only")
    access:=web_test_call(&h,HTTP_GAME+"/access")
    testing.expect(t,strings.contains(access,"reader") && !strings.contains(access,"trial"),access)
    web_test_call(&h,HTTP_GAME+"/access","PATCH",`{"visibility":"public"}`,403)
    saved:=h.cookie
    web_test_call(&h,"/api/v1/auth/logout","POST","{}")
    h.cookie=saved
    web_test_call(&h,"/api/v1/me",status=401)
    h.cookie=admin
    web_test_call(&h,fmt.tprintf(HTTP_GAME+"/invites/%s",invite.id),"DELETE")
    web_test_call(&h,url,status=404,guest=true)
    testing.expect_value(t,remote.lock_set(&h.a.l,h.repo,"hero.png",{}),kai.Error.None)
    testing.expect(t,strings.contains(web_test_call(&h,HTTP_GAME+"/locks"),"hero.png"))
    web_test_call(&h,HTTP_GAME+"/locks?path=hero.png","DELETE")
    testing.expect(t,!strings.contains(web_test_call(&h,HTTP_GAME+"/locks"),"hero.png"))
}

@(test)
http_sse_shutdown :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    s:=web_test_connect(&h)
    defer net.close(s)
    req:=fmt.tprintf("GET /api/v1/events?repo=studio%%2Fgame HTTP/1.1\r\nHost: localhost\r\nCookie: %s\r\n\r\n",h.cookie)
    http_send(s,transmute([]u8)req)
    buf:[1024]u8
    n,_:=net.recv_tcp(s,buf[:])
    testing.expect(t,n>0 && strings.contains(string(buf[:n]),"text/event-stream"))
    testing.expect_value(t,remote.lock_set(&h.a.l,h.repo,"hero.png",{}),kai.Error.None)
    n,_=net.recv_tcp(s,buf[:])
    testing.expect(t,n>0 && strings.contains(string(buf[:n]),`"kind":"locks"`))
    web_test_call(&h,HTTP_GAME+"/proposals","POST",`{"title":"Task"}`)
    n,_=net.recv_tcp(s,buf[:])
    testing.expect(t,n>0 && strings.contains(string(buf[:n]),`"kind":"proposals"`))
    idle:=web_test_connect(&h)
    defer net.close(idle)
    started:=time.tick_now()
    web_test_end(&h)
    testing.expect(t,time.tick_since(started)<3*time.Second)
}

@(test)
http_expiry_csrf_and_limits :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    token,_,_:=remote.web_token(&h.a.l)
    id:[32]u8
    testing.expect(t,kai.hex_parse(token,id[:]))
    a:=&h.sv.web
    sync.mutex_lock(&a.lock)
    grant:=a.tokens[id]
    testing.expect_value(t,grant.expires/WEB_MS-grant.created_ms,i64(60000))
    grant.expires=1;a.tokens[id]=grant
    sync.mutex_unlock(&a.lock)
    web_test_call(&h,"/auth/login?token=unused",status=404)
    web_test_call(&h,"/auth/device?code=unused",status=404)
    web_test_call(&h,"/api/v1/auth/redeem","POST",fmt.tprintf(`{{"token":"%s"}}`,token),401)
    for method in ([]string{"POST","PUT","PATCH","DELETE"}) {
        web_test_call(&h,"/api/v1/auth/redeem",method,"{}",403,csrf=false)
    }
    web_test_call(&h,HTTP_GAME+"/proposals","POST","{",400)
    web_test_call(&h,HTTP_GAME+"/tree?path=%xz",status=400)
    web_test_call(&h,HTTP_GAME+"/raw?path=../file",status=400)
    s:=web_test_connect(&h)
    defer net.close(s)
    req:="POST /api/v1/auth/redeem HTTP/1.1\r\nHost: localhost\r\nX-Kai-Requested: 1\r\nContent-Length: 1048577\r\n\r\n"
    http_send(s,transmute([]u8)req)
    buf:[512]u8
    n,_:=net.recv_tcp(s,buf[:])
    testing.expect(t,n>0 && strings.has_prefix(string(buf[:n]),"HTTP/1.1 413 "))
    _,sid:=http_split(h.cookie,'=')
    if !testing.expect(t,kai.hex_parse(sid,id[:])) {return}
    sync.mutex_lock(&a.lock)
    grant=a.sessions[id];grant.expires=1;a.sessions[id]=grant
    sync.mutex_unlock(&a.lock)
    web_test_call(&h,"/api/v1/me",status=401)
}

@(test)
http_visibility_scan_cannot_be_skipped :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    a:=&h.a
    main:=rig_commit(t,&a.s,&a.identity,{{"key.pem","fixture only"}})
    _,e:=remote.publish(&a.l,&a.s,h.repo,"main",{},main,nil)
    testing.expect_value(t,e,kai.Error.None)
    scan:=web_test_call(&h,HTTP_GAME+"/access","PATCH",`{"visibility":"public"}`,409)
    testing.expect(t,strings.contains(scan,"key.pem"),scan)
    web_test_call(&h,HTTP_GAME,status=404,guest=true)
    web_test_call(&h,HTTP_GAME+"/access","PATCH",`{"visibility":"public","force":true}`,400)
    web_test_call(&h,HTTP_GAME,status=404,guest=true)
}

@(test)
http_visibility_transfer_and_backups :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    a:=&h.a
    main:=rig_commit(t,&a.s,&a.identity,{{".env.example","fixture only"}})
    _,e:=remote.publish(&a.l,&a.s,h.repo,"main",{},main,nil)
    testing.expect_value(t,e,kai.Error.None)
    web_test_call(&h,HTTP_GAME+"/access","PATCH",`{"visibility":"public"}`)
    web_test_call(&h,HTTP_GAME,guest=true)
    clean:=rig_commit(t,&a.s,&a.identity,{{".env.example","fixture only"},{"notes","edit"}},{main})
    testing.expect_value(t,remote.push(&a.l,&a.s,h.repo,clean,{main}),kai.Error.None)
    _,e=remote.proposal_create(&a.l,h.repo,"Edit notes")
    testing.expect_value(t,e,kai.Error.None)
    _,e=remote.proposal_submit(&a.l,h.repo,1,0,clean)
    testing.expect_value(t,e,kai.Error.None)
    draft:=rig_commit(t,&a.s,&a.identity,{{"draft.txt","unshared"}},{main})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,h.repo,draft,{main}),kai.Error.None)
    web_test_call(&h,fmt.tprintf(HTTP_GAME+"/commits/%s",id_text(draft)),status=404,guest=true)
    web_test_call(&h,fmt.tprintf(HTTP_GAME+"/raw?ref=%s&path=draft.txt",id_text(draft)),status=404,guest=true)
    web_test_call(&h,HTTP_GAME+"/access","PATCH",`{"visibility":"private"}`)
    team:=web_test_call(&h,"/api/v1/repos/@STudIo/game/access")
    testing.expect(t,strings.contains(team,`"owner":"studio"`),team)
    web_test_call(&h,HTTP_GAME+"/access","PATCH",`{"transfer":"personal"}`)
    web_test_call(&h,HTTP_GAME,status=404)
    // Any case finds the owner, said as it was registered.
    owner:=test_handle(&a.l)
    said:=fmt.tprintf(`"owner":"%s"`,owner)
    path:=fmt.tprintf("/api/v1/repos/@%s/game",strings.to_lower(owner,context.temp_allocator))
    personal:=web_test_call(&h,path)
    testing.expect(t,strings.contains(personal,id_text(main)) && strings.contains(personal,said),personal)
    testing.expect(t,strings.contains(web_test_call(&h,"/api/v1/repos"),said))
    web_test_call(&h,fmt.tprintf("%s/access",path),"PATCH",`{"transfer":"studio"}`)
    testing.expect(t,strings.contains(web_test_call(&h,HTTP_GAME),id_text(main)))
}

@(test)
http_create_and_browse_empty_repos :: proc(t:^testing.T) {
    h:HTTP_Test
    if !web_test_start(t,&h) {return}
    defer web_test_end(&h)
    R :: "/api/v1/repos"
    personal :: `{"name":"Demo"}`
    team :: `{"name":"Demo","owner":"STUDIO","visibility":"public"}`
    web_test_call(&h,R,"POST",personal,401,guest=true)
    web_test_call(&h,R,"POST",personal,403,csrf=false)
    for bad in ([]string{`{}`,`{"name":"a/b"}`,`{"name":"aux"}`,`{"name":"demo","visibility":"other"}`}) {
        web_test_call(&h,R,"POST",bad,400)
    }
    web_test_call(&h,R,"POST",`{"name":"Demo","owner":"unknown"}`,404)
    handle:=test_handle(&h.a.l)
    for body,index in ([]string{personal,team}) {
        result:=web_test_call(&h,R,"POST",body,201)
        x:struct {repo_id,owner,name,visibility:string,personal:bool,clone_cmd:string}
        if !testing.expect(t,json.unmarshal(transmute([]u8)result,&x,allocator=context.temp_allocator)==nil,result) {return}
        owner:=index==0?handle:"studio"
        testing.expect(t,len(x.repo_id)==32 && x.owner==owner && x.name=="Demo" && x.personal==(index==0) &&
                       x.visibility==(index==0?"private":"public") && x.clone_cmd==fmt.tprintf("kai clone '%s/Demo'",owner),result)
        path:=fmt.tprintf(R+"/%s/Demo",owner)
        for row in ([][2]string{{"",`"branches":[]`},{"/tree",`"entries":[]`},{"/commits",`"commits":[]`},
                               {"/proposals",`"proposals":[]`},{"/locks",`"locks":[]`},{"/access",`"role":"admin"`}}) {
            text:=web_test_call(&h,fmt.tprintf("%s%s",path,row[0]))
            testing.expect(t,strings.contains(text,row[1]),text)
        }
        web_test_call(&h,path,status=index==0?404:200,guest=true)
        web_test_call(&h,R,"POST",body,409)
    }
    web_test_call(&h,R,"POST",`{"name":"demo","owner":"personal"}`,409)
    writer:Machine
    if !machine_open(t,&writer,rig_name(&h.sv),h.folder,"writer") {return}
    defer machine_close(&writer)
    doc,_:=authority.repo_read(h.sv.backing,h.repo)
    testing.expect_value(t,test_grant(&h.a.l,kai.Team_Id(doc.owner.id),&writer.l,.Writer),kai.Error.None)
    token,_,_:=remote.web_token(&writer.l)
    web_test_call(&h,"/api/v1/auth/redeem","POST",fmt.tprintf(`{{"token":"%s"}}`,token))
    web_test_call(&h,R,"POST",`{"owner":"studio","name":"blocked"}`,403)
}
