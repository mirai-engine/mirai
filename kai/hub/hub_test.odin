package hub

import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// A machine of these tests: a store, a device key and a connection to the server.
@(private="file")
Device :: struct {
    s:store.Store,
    identity:kai.Identity,
    l:remote.Session,
}

@(private="file")
device_open :: proc(t:^testing.T,d:^Device,sv:^Server,folder,name:string,loc:=#caller_location) -> bool {
    e:store.Error
    d.s,e=store.open(strings.concatenate({folder,"/",name},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None,loc) {return false}
    d.identity=kai.identity_make()
    return testing.expect_value(t,remote.session_open(&d.l,server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port)),d.identity),kai.Error.None,loc)
}

@(private="file")
device_close :: proc(d:^Device) {
    remote.session_close(&d.l)
    store.close(&d.s)
}

// A server open to anyone on loopback, with its web view at http when not "".
@(private="file")
web_test_start :: proc(t:^testing.T,sv:^Server,folder:string,http:="",max_orgs:=0) -> bool {
    why,ok:=server_start(sv,{root=strings.concatenate({folder,"/server"},context.temp_allocator),host="127.0.0.1",port=-1,open=true,http=http,max_orgs=max_orgs})
    return testing.expectf(t,ok,"the server starts: %s",why)
}

// A change of files; size, when not negative, is what every entry says it holds.
@(private="file")
change_of :: proc(t:^testing.T,s:^store.Store,identity:^kai.Identity,files:[][2]string,size:=-1,loc:=#caller_location) -> kai.Revision {
    list:=make([dynamic]kai.File,context.temp_allocator)
    for f in files {
        address,_:=store.put(s,transmute([]u8)f[1])
        append(&list,kai.File{path=f[0],kind=.File,address=address,size=u64(size>=0?size:len(f[1]))})
    }
    slice.sort_by(list[:],proc(a,b:kai.File) -> bool {return a.path<b.path})
    tree,_:=kai.tree_build(s,list[:])
    c:=kai.Change{id=kai.random_id(kai.Change_Id),tree=tree,author=identity.key,created=1,written=1,description="the lighthouse <b>keeper</b>"}
    revision,e:=kai.change_put(s,&c,identity)
    testing.expect_value(t,e,kai.Error.None,loc)
    store.commit(s)
    return revision
}

// Pushes revision and moves main of repo to it.
@(private="file")
publish :: proc(t:^testing.T,d:^Device,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision,loc:=#caller_location) {
    testing.expect_value(t,remote.push_head(&d.l,&d.s,org,repo,revision,nil),kai.Error.None,loc)
    m,e:=remote.bookmark_move(&d.l,org,repo,"main",{},revision)
    testing.expect(t,e==.None && m.held==revision,"main is published",loc=loc)
}

// One HTTP request to the web view; the status, the headers and the body.
@(private="file")
http :: proc(port:int,method,path:string,body:="",cookie:="") -> (status:int,head,text:string) {
    socket,e:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,port)
    if e!=nil {return}
    defer net.close(socket)
    request:=fmt.tprintf("%s %s HTTP/1.1\r\nHost: kai\r\nConnection: close\r\n%s%s\r\n%s",method,path,
        cookie!=""?fmt.tprintf("Cookie: %s\r\n",cookie):"",
        method=="POST"?fmt.tprintf("Content-Type: application/x-www-form-urlencoded\r\nContent-Length: %d\r\n",len(body)):"",body)
    net.send_tcp(socket,transmute([]u8)request)
    reply:=make([dynamic]u8,context.temp_allocator)
    buffer:[16<<10]u8
    for {
        n,re:=net.recv_tcp(socket,buffer[:])
        if re!=nil || n<=0 {break}
        append(&reply,..buffer[:n])
    }
    all:=string(reply[:])
    end:=strings.index(all,"\r\n\r\n")
    if end<0 || len(all)<12 {return}
    status=int(all[9]-'0')*100+int(all[10]-'0')*10+int(all[11]-'0')
    return status,all[:end],all[end+4:]
}

@(private="file")
cookie_of :: proc(head:string) -> string {
    at:=strings.index(head,"Set-Cookie: ")
    if at<0 {return ""}
    rest:=head[at+len("Set-Cookie: "):]
    return rest[:strings.index_byte(rest,';')]
}

// What the web view answers to one request, with no socket.
@(private="file")
ask :: proc(sv:^Server,text:string) -> Out {
    p:=request_parse(transmute([]u8)text)
    out:=Out{body=make([dynamic]u8,context.temp_allocator),headers=make([dynamic]u8,context.temp_allocator)}
    if p.state!=.Ready {
        out.status=p.status
        return out
    }
    page(sv,&p.request,&out)
    if out.status==0 {out.status=200}
    return out
}

// A member sets its sign-in from its device and nobody else may: not a device
// of no org, not another device for the same name. The web view shows a
// public repository to anyone and a private one, the org's members and an org
// with nothing public only to a member signed in; a change of another
// repository, a path outside the tree, a wrong password or a forged cookie
// get nothing.
@(test)
a_web_view_shows_each_one_what_it_may_see :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-web")
    sv:Server
    if !web_test_start(t,&sv,folder,"127.0.0.1:0") {return}
    defer server_stop(&sv)
    ana,ben,eve:Device
    if !device_open(t,&ana,&sv,folder,"ana") || !device_open(t,&ben,&sv,folder,"ben") || !device_open(t,&eve,&sv,folder,"eve") {return}
    defer device_close(&ana)
    defer device_close(&ben)
    defer device_close(&eve)
    org,other:=kai.random_id(kai.Org_Id),kai.random_id(kai.Org_Id)
    public,private:=kai.random_id(kai.Repo_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&ana.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.org_create(&ana.l,other,"hidden studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&ana.l,org,{id=public,name="lighthouse",access=.Public}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&ana.l,org,{id=private,name="vault"}),kai.Error.None)
    revision:=change_of(t,&ana.s,&ana.identity,{{"readme.txt","<script>alert(1)</script>\n"},{"assets/a.bin","\x00\x01\x02"}})
    hidden:=change_of(t,&ana.s,&ana.identity,{{"plan.txt","the hidden plan\n"}})
    publish(t,&ana,org,public,revision)
    publish(t,&ana,org,private,hidden)
    secret,_:=remote.invite_make(&ana.l,org,.Writer,"ben",3600)
    _,re:=remote.invite_redeem(&ben.l,org,secret,"ben","laptop")
    testing.expect_value(t,re,kai.Error.None)

    Login :: struct {d:^Device,name,password:string,refusal:kai.Refusal}
    logins:=[]Login{
        {&eve,"eve","correct horse",.Unauthorized},
        {&ben,"Ben","correct horse",.Invalid},
        {&ben,"ben","short",.Invalid},
        {&ben,"ben","correct horse",.None},
        {&ana,"ben","another horse",.Exists},
        {&ana,"ana","staple battery",.None},
    }
    for x in logins {
        remote.web_login(&x.d.l,x.name,x.password)
        testing.expectf(t,x.d.l.refusal==x.refusal,"%s: %v, not %v (%s)",x.name,x.d.l.refusal,x.refusal,x.d.l.why)
    }

    lab:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&eve.l,lab,"open lab","eve","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&eve.l,lab,{id=kai.random_id(kai.Repo_Id),name="beacon",access=.Public}),kai.Error.None)

    port:=sv.web.port
    status,_,text:=http(port,"GET","/")
    testing.expect(t,status==200 && strings.contains(text,"lighthouse") && !strings.contains(text,"vault") && !strings.contains(text,"hidden studio"),"the home page shows the public repository to anyone")
    status,_,_=http(port,"GET",fmt.tprintf("/%s/%s",id_text(org),id_text(private)))
    testing.expect_value(t,status,404)
    status,_,_=http(port,"GET",fmt.tprintf("/%s",id_text(other)))
    testing.expect_value(t,status,404)
    status,_,text=http(port,"GET",fmt.tprintf("/%s",id_text(org)))
    testing.expect(t,status==200 && !strings.contains(text,"Members") && !strings.contains(text,"vault"),"an anonymous visitor sees no members")
    base_path:=fmt.tprintf("/%s/%s",id_text(org),id_text(public))
    status,_,text=http(port,"GET",fmt.tprintf("%s/t/%s/readme.txt",base_path,id_text(revision)))
    testing.expect(t,status==200 && strings.contains(text,"&lt;script&gt;") && !strings.contains(text,"<script>"),"a file shows escaped")
    status,_,_=http(port,"GET",fmt.tprintf("%s/c/%s",base_path,id_text(hidden)))
    testing.expect_value(t,status,404)
    status,_,_=http(port,"GET",fmt.tprintf("%s/t/%s/plan.txt",base_path,id_text(hidden)))
    testing.expect_value(t,status,404)
    status,_,_=http(port,"GET",fmt.tprintf("%s/t/%s/../plan.txt",base_path,id_text(revision)))
    testing.expect_value(t,status,404)
    status,_,_=http(port,"GET",fmt.tprintf("%s/t/%s/assets/..%%2Fplan.txt",base_path,id_text(revision)))
    testing.expect_value(t,status,404)
    status,_,text=http(port,"GET","/",cookie="kai=0000000000000000000000000000000000000000000000000000000000000000")
    testing.expect(t,status==200 && strings.contains(text,"Sign in"),"a forged cookie signs in as nobody")

    status,_,_=http(port,"POST","/login","name=ben&password=wrong+horse")
    testing.expect_value(t,status,401)
    status,_,_=http(port,"POST","/login","name=nobody&password=correct+horse")
    testing.expect_value(t,status,401)
    head:string
    status,head,_=http(port,"POST","/login","name=ben&password=correct+horse")
    cookie:=cookie_of(head)
    testing.expect(t,status==303 && strings.has_prefix(cookie,"kai=") && strings.contains(head,"HttpOnly"),"a right password gives a session cookie")
    status,_,text=http(port,"GET","/",cookie=cookie)
    testing.expect(t,status==200 && strings.contains(text,"Your orgs") && !strings.contains(text,"hidden studio"),"a member sees its orgs, not another's")
    testing.expect(t,strings.contains(text,"beacon") && strings.count(text,"<ul")==2 && strings.count(text,"</ul>")==2,"and what it reads of the others, each list whole")
    status,_,text=http(port,"GET",fmt.tprintf("/%s",id_text(org)),cookie=cookie)
    testing.expect(t,status==200 && strings.contains(text,"Members") && strings.contains(text,"vault"),"a member sees the members and the private repository")
    status,_,text=http(port,"GET",fmt.tprintf("/%s/%s/t/%s/plan.txt",id_text(org),id_text(private),id_text(hidden)),cookie=cookie)
    testing.expect(t,status==200 && strings.contains(text,"the hidden plan"),"a member reads a private file")
    status,_,text=http(port,"GET",base_path,cookie=cookie)
    testing.expect(t,status==200 && strings.contains(text,"&lt;b&gt;keeper") && strings.contains(text,"ana (desk)"),"the history names the author and escapes the description")
    // A member removed sees what anyone sees, with the session it had.
    testing.expect_value(t,remote.member_remove(&ana.l,org,ben.identity.key),kai.Error.None)
    status,_,text=http(port,"GET",fmt.tprintf("/%s",id_text(org)),cookie=cookie)
    testing.expect(t,status==200 && !strings.contains(text,"Members"),"a member removed sees no members")
    status,_,_=http(port,"POST","/logout","",cookie=cookie)
    testing.expect_value(t,status,303)
    status,_,text=http(port,"GET","/",cookie=cookie)
    testing.expect(t,status==200 && !strings.contains(text,"Your orgs"),"a closed session sees what anyone sees")
}

// The web view says what it cannot show: a repository on its way out is to
// be asked for again, and a change that moves a mount lists no files rather
// than none changed.
@(test)
the_web_view_says_what_it_cannot_show :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-web-cannot")
    sv:Server
    if !web_test_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    ana:Device
    if !device_open(t,&ana,&sv,folder,"ana") {return}
    defer device_close(&ana)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&ana.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&ana.l,org,{id=repo,name="lighthouse",access=.Public}),kai.Error.None)
    first:=change_of(t,&ana.s,&ana.identity,{{"readme.txt","one\n"}})
    publish(t,&ana,org,repo,first)
    file,_:=store.put(&ana.s,transmute([]u8)string("one\n"))
    mount,me:=kai.mount_put(&ana.s,{repo=kai.random_id(kai.Repo_Id),revision=first})
    testing.expect_value(t,me,kai.Error.None)
    tree,te:=kai.tree_build(&ana.s,[]kai.File{{path="lib/kit",kind=.Mount,address=mount.address},{path="readme.txt",kind=.File,address=file,size=4}})
    testing.expect_value(t,te,kai.Error.None)
    c:=kai.Change{id=kai.random_id(kai.Change_Id),tree=tree,author=ana.identity.key,created=2,written=2,description="mounts the kit",parents={first}}
    mounted,ce:=kai.change_put(&ana.s,&c,&ana.identity)
    testing.expect_value(t,ce,kai.Error.None)
    store.commit(&ana.s)
    testing.expect_value(t,remote.push_head(&ana.l,&ana.s,org,repo,mounted,{first}),kai.Error.None)
    m,be:=remote.bookmark_move(&ana.l,org,repo,"main",first,mounted)
    testing.expect(t,be==.None && m.held==mounted)
    here:=fmt.tprintf("/%s/%s",id_text(org),id_text(repo))
    out:=ask(&sv,fmt.tprintf("GET %s/c/%s HTTP/1.1\r\nHost: kai\r\n\r\n",here,id_text(mounted)))
    testing.expect(t,out.status==200 && strings.contains(string(out.body[:]),"moves a mount") && !strings.contains(string(out.body[:]),"files changed"),"a change that moves a mount says so")
    out=ask(&sv,fmt.tprintf("GET %s/c/%s HTTP/1.1\r\nHost: kai\r\n\r\n",here,id_text(first)))
    testing.expect(t,out.status==200 && strings.contains(string(out.body[:]),"1 files changed"))
    // On its way out, it is neither there nor broken.
    sync.mutex_lock(&sv.lock)
    sv.orgs[org].repos[repo].closing=true
    sync.mutex_unlock(&sv.lock)
    out=ask(&sv,fmt.tprintf("GET %s HTTP/1.1\r\nHost: kai\r\n\r\n",here))
    testing.expect(t,out.status==503 && strings.contains(string(out.headers[:]),"Retry-After"),"a repository being removed is asked for again")
    sync.mutex_lock(&sv.lock)
    sv.orgs[org].repos[repo].closing=false
    sync.mutex_unlock(&sv.lock)
    out=ask(&sv,fmt.tprintf("GET %s HTTP/1.1\r\nHost: kai\r\n\r\n",here))
    testing.expect_value(t,out.status,200)
}

// The parser refuses what two readers of one stream could read apart, and
// what is past its bounds.
@(test)
hub_http_refuses_hostile_requests :: proc(t:^testing.T) {
    Case :: struct {text:string,status:int}
    cases:=[]Case{
        {"GET / HTTP/1.1\r\nHost: a\r\n\r\n",200},
        {"GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n",400},
        {"GET / HTTP/1.1\r\n\r\n",400},
        {"POST /login HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n",501},
        {"POST /login HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",400},
        {"POST /login HTTP/1.1\r\nHost: a\r\nContent-Length: 999999\r\n\r\n",413},
        {"POST /login HTTP/1.1\r\nHost: a\r\n\r\n",411},
        {"GET / HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\n\r\nx",400},
        {"GET / HTTP/1.1\r\nHost: a\r\n folded\r\n\r\n",400},
        {"GET / HTTP/1.1\nHost: a\n\n",400},
        {"GET /\x01 HTTP/1.1\r\nHost: a\r\n\r\n",400},
        {"BREW / HTTP/1.1\r\nHost: a\r\n\r\n",501},
        {"GET / HTTP/2.0\r\nHost: a\r\n\r\n",505},
        {"GET relative HTTP/1.1\r\nHost: a\r\n\r\n",400},
    }
    for c in cases {
        p:=request_parse(transmute([]u8)c.text)
        testing.expectf(t,parse_status(&p)==c.status,"%q: %d, not %d",c.text,parse_status(&p),c.status)
    }
    // Input that fills before the request is whole is refused by what is not
    // whole: the head past its bound, else the body.
    Overflow :: struct {text:string,state:Parse_State,status:int}
    overflows:=[]Overflow{
        {"GET / HTTP/1.1\r\nHost: a",.Head,431},
        {"POST /login HTTP/1.1\r\nHost: a\r\nContent-Length: 10\r\n\r\nabc",.Body,413},
    }
    for c in overflows {
        p:=request_parse(transmute([]u8)c.text)
        testing.expectf(t,p.state==c.state,"%q: %v, not %v",c.text,p.state,c.state)
        parse_overflow(&p)
        testing.expectf(t,p.state==.Refused && p.status==c.status,"%q overflows as %v %d, not %d",c.text,p.state,p.status,c.status)
    }
    // The head's bound holds its blank line: the largest head and body fit
    // HEAD_MAX+BODY_MAX, the connection's input.
    start:=fmt.tprintf("POST /login HTTP/1.1\r\nHost: a\r\nContent-Length: %d\r\nX: ",BODY_MAX)
    pad:=HEAD_MAX-len(start)-4
    largest:=strings.concatenate({start,strings.repeat("p",pad,context.temp_allocator),"\r\n\r\n",strings.repeat("b",BODY_MAX,context.temp_allocator)},context.temp_allocator)
    testing.expect_value(t,len(largest),HEAD_MAX+BODY_MAX)
    whole:=request_parse(transmute([]u8)largest)
    testing.expect_value(t,whole.state,Parse_State.Ready)
    longer:=strings.concatenate({start,strings.repeat("p",pad+1,context.temp_allocator),"\r\n\r\n"},context.temp_allocator)
    refused:=request_parse(transmute([]u8)longer)
    testing.expect_value(t,parse_status(&refused),431)
    testing.expect_value(t,form_value(transmute([]u8)string("a=1&name=b%2Fc+d"),"name"),"b/c d")
    testing.expect_value(t,form_value(transmute([]u8)string("name=%zz"),"name"),"")
    testing.expect(t,!account_name_valid("Ben") && !account_name_valid("") && account_name_valid("ben.k-1"),"account names are lowercase")
}

// A link names a file percent-encoded and opens it; an escape that is
// malformed or names a '/' or a NUL opens nothing. A file shows by its
// object's size, not the size its tree entry claims. A browser's POST from
// another site is refused before it signs in or out.
@(test)
the_web_view_opens_what_its_links_name_and_refuses_cross_site_posts :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-web-pages")
    sv:Server
    if !web_test_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    ana:Device
    if !device_open(t,&ana,&sv,folder,"ana") {return}
    defer device_close(&ana)
    org,repo:=kai.random_id(kai.Org_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&ana.l,org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&ana.l,org,{id=repo,name="lighthouse",access=.Public}),kai.Error.None)
    big:=strings.repeat("x",FILE_SHOWN_MAX+1,context.temp_allocator)
    revision:=change_of(t,&ana.s,&ana.identity,{{"a b/é.txt","spaced and accented\n"},{"big.txt",big}},size=1)
    publish(t,&ana,org,repo,revision)
    files:=fmt.tprintf("/%s/%s/t/%s",id_text(org),id_text(repo),id_text(revision))
    Case :: struct {request:string,status:int,shows,hides:string}
    get:=proc(path:string,extra:="") -> string {return fmt.tprintf("GET %s HTTP/1.1\r\nHost: kai\r\n%s\r\n",path,extra)}
    post:=proc(path,extra:string) -> string {
        body:="name=ben&password=wrong+horse"
        return fmt.tprintf("POST %s HTTP/1.1\r\nHost: kai\r\n%sContent-Type: application/x-www-form-urlencoded\r\nContent-Length: %d\r\n\r\n%s",path,extra,len(body),body)
    }
    cases:=[]Case{
        {get(fmt.tprintf("%s/a%%20b/%%C3%%A9.txt",files)),200,"spaced and accented",""},
        {get(fmt.tprintf("%s/a%%20b",files)),200,"a%20b/%C3%A9.txt",""},
        {get(fmt.tprintf("%s/a%%2Fb",files)),404,"",""},
        {get(fmt.tprintf("%s/a%%00",files)),404,"",""},
        {get(fmt.tprintf("%s/a%%2",files)),404,"",""},
        {get(fmt.tprintf("%s/a%%zzb",files)),404,"",""},
        {get(fmt.tprintf("%s/big.txt",files)),200,"too large","xxxxxxxx"},
        {get("/style.css"),200,"--accent",""},
        {get("/healthz"),200,"ok",""},
        {post("/login","Origin: https://evil.example\r\n"),403,"",""},
        {post("/login","Origin: null\r\n"),403,"",""},
        {post("/login","Sec-Fetch-Site: cross-site\r\n"),403,"",""},
        {post("/logout","Sec-Fetch-Site: same-site\r\n"),403,"",""},
        {post("/login","Origin: http://kai\r\nSec-Fetch-Site: same-origin\r\n"),401,"",""},
        {post("/login","Origin: https://kai.example\r\nX-Forwarded-Host: kai.example\r\n"),401,"",""},
        {post("/login",""),401,"",""},
        {post("/",""),405,"",""},
    }
    for c in cases {
        out:=ask(&sv,c.request)
        text:=string(out.body[:])
        testing.expectf(t,out.status==c.status,"%q: %d, not %d",c.request,out.status,c.status)
        if c.shows!="" {testing.expectf(t,strings.contains(text,c.shows),"%q shows %q",c.request,c.shows)}
        if c.hides!="" {testing.expectf(t,!strings.contains(text,c.hides),"%q hides %q",c.request,c.hides)}
    }
}

// Setting a password ends the device's sessions; a sign-in while as many
// passwords derive as the server allows is told to come back; the sessions
// held stay at SESSIONS_MAX.
@(test)
web_accounts_bound_what_a_crowd_of_sign_ins_takes :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-web-accounts")
    sv:Server
    if !web_test_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    key:=kai.identity_make().key
    refusal,_:=account_set(&sv,key,"ben","correct horse")
    if !testing.expect_value(t,refusal,kai.Refusal.None) {return}
    token,result:=sign_in(&sv,"ben","correct horse")
    if !testing.expect_value(t,result,Sign_In.Signed) {return}
    cookie:=fmt.tprintf("GET / HTTP/1.1\r\nHost: kai\r\nCookie: kai=%s\r\n\r\n",bytes_hex(token[:]))
    p:=request_parse(transmute([]u8)cookie)
    _,_,signed:=signed_in(&sv,&p.request)
    testing.expect(t,signed,"the session signs in")

    sv.web.derivations=DERIVATIONS_MAX
    body:="name=ben&password=correct+horse"
    out:=ask(&sv,fmt.tprintf("POST /login HTTP/1.1\r\nHost: kai\r\nContent-Length: %d\r\n\r\n%s",len(body),body))
    testing.expect_value(t,out.status,503)
    testing.expect(t,strings.contains(string(out.headers[:]),"Retry-After: "),"a busy sign-in says when to come back")
    refusal,_=account_set(&sv,key,"ben","another horse")
    testing.expect_value(t,refusal,kai.Refusal.Busy)
    sv.web.derivations=0

    refusal,_=account_set(&sv,key,"ben","another horse")
    testing.expect_value(t,refusal,kai.Refusal.None)
    _,_,signed=signed_in(&sv,&p.request)
    testing.expect(t,!signed,"a password changed ends the device's sessions")

    now:=time.now()._nsec
    for k in 0..<SESSIONS_MAX {
        filler:[32]u8
        filler[0],filler[1],filler[31]=u8(k),u8(k>>8),0xff
        sv.web.sessions[filler]=Web_Session{key=key,expires=now+i64(k+1)*i64(time.Second)}
    }
    _,result=sign_in(&sv,"ben","another horse")
    testing.expect_value(t,result,Sign_In.Signed)
    testing.expect_value(t,len(sv.web.sessions),SESSIONS_MAX)
    oldest:[32]u8
    oldest[31]=0xff
    _,kept:=sv.web.sessions[oldest]
    testing.expect(t,!kept,"the oldest session ends first")
}

// An org id a stranger names makes no folder and opens no store; the server
// lists the orgs it keeps, and keeps no more than max_orgs.
@(test)
an_unknown_org_makes_nothing_on_a_server :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-web-orgs")
    sv:Server
    if !web_test_start(t,&sv,folder,max_orgs=2) {return}
    defer server_stop(&sv)
    for _ in 0..<3 {
        org:=kai.random_id(kai.Org_Id)
        testing.expect_value(t,ask(&sv,fmt.tprintf("GET /%s HTTP/1.1\r\nHost: kai\r\n\r\n",id_text(org))).status,404)
        testing.expect_value(t,ask(&sv,fmt.tprintf("GET /%s/%s HTTP/1.1\r\nHost: kai\r\n\r\n",id_text(org),id_text(kai.random_id(kai.Repo_Id)))).status,404)
        testing.expect(t,!os.exists(fmt.tprintf("%s/server/orgs/%s",folder,id_text(org))),"no folder for an org id a request names")
    }
    testing.expect_value(t,ask(&sv,"GET / HTTP/1.1\r\nHost: kai\r\n\r\n").status,200)
    testing.expect_value(t,len(sv.orgs),0)
    ana:Device
    if !device_open(t,&ana,&sv,folder,"ana") {return}
    defer device_close(&ana)
    made:[3]kai.Org_Id
    for &org,k in made {
        org=kai.random_id(kai.Org_Id)
        e:=remote.org_create(&ana.l,org,fmt.tprintf("studio %d",k),"ana","desk",{})
        testing.expect_value(t,e,k<2?kai.Error.None:kai.Error.No_Space)
    }
    listed,le:=authority.orgs_list(sv.backing)
    testing.expect(t,le==.None && len(listed)==2 && slice.contains(listed,made[0]) && slice.contains(listed,made[1]),"the server lists the orgs it keeps")
}

// A client that expects 100 Continue gets it before it sends its body; a
// client that sends its request slowly holds only its own thread; and clients
// idle or slow do not hold the server's stop.
@(test)
the_web_view_answers_100_continue_and_stops_with_idle_clients :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-web-live")
    sv:Server
    if !web_test_start(t,&sv,folder,"127.0.0.1:0") {return}
    stopped:=false
    defer if !stopped {server_stop(&sv)}
    port:=sv.web.port

    socket,e:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,port)
    if !testing.expect(t,e==nil,"a client connects") {return}
    defer net.close(socket)
    net.set_option(socket,.Receive_Timeout,5*time.Second)
    body:="name=ben&password=wrong+horse"
    head:=fmt.tprintf("POST /login HTTP/1.1\r\nHost: kai\r\nExpect: 100-continue\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: %d\r\n\r\n",len(body))
    net.send_tcp(socket,transmute([]u8)head)
    buffer:[4096]u8
    n,re:=net.recv_tcp(socket,buffer[:])
    testing.expect(t,re==nil && strings.has_prefix(string(buffer[:max(n,0)]),"HTTP/1.1 100 Continue\r\n\r\n"),"the server asks for the body")
    net.send_tcp(socket,transmute([]u8)body)
    reply:=make([dynamic]u8,context.temp_allocator)
    for !strings.contains(string(reply[:]),"Unauthorized") {
        n,re=net.recv_tcp(socket,buffer[:])
        if re!=nil || n<=0 {break}
        append(&reply,..buffer[:n])
    }
    testing.expect(t,strings.contains(string(reply[:]),"HTTP/1.1 401"),"the body is answered")

    slow,se:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,port)
    if !testing.expect(t,se==nil,"a slow client connects") {return}
    defer net.close(slow)
    net.send_tcp(slow,transmute([]u8)string("GET / HTTP/1.1\r\nHo"))
    status,_,text:=http(port,"GET","/healthz")
    testing.expect(t,status==200 && text=="ok","a slow client does not hold another")

    idle,de:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,port)
    if !testing.expect(t,de==nil,"a second client connects") {return}
    defer net.close(idle)
    net.set_option(idle,.Receive_Timeout,5*time.Second)
    net.send_tcp(idle,transmute([]u8)string("GET /healthz HTTP/1.1\r\nHost: kai\r\n\r\n"))
    n,re=net.recv_tcp(idle,buffer[:])
    testing.expect(t,re==nil && strings.contains(string(buffer[:max(n,0)]),"ok"),"the idle client was served once")
    started:=time.tick_now()
    server_stop(&sv)
    stopped=true
    took:=time.tick_since(started)
    testing.expectf(t,took<time.Second,"the server stops in %v with clients idle and slow",took)
}
