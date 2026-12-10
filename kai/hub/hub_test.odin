package hub

import "core:fmt"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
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

// Signs a browser in by the link d asks for: the cookie it then sends.
@(private="file")
sign_in :: proc(t:^testing.T,sv:^Server,d:^Device,loc:=#caller_location) -> string {
    link,e:=remote.web_link(&d.l)
    if !testing.expectf(t,e==.None,"a link: %v %s",e,d.l.why,loc=loc) {return ""}
    status,head,_:=http(sv.web.port,"GET",link_path(sv,link))
    cookie:=cookie_of(head)
    testing.expectf(t,status==303 && strings.has_prefix(cookie,"kai=") && strings.contains(head,"HttpOnly") && strings.contains(head,"SameSite=Lax"),"the link signs in: %d %s",status,head,loc=loc)
    return cookie
}

// The path of a link of the web view of sv.
@(private="file")
link_path :: proc(sv:^Server,link:string) -> string {
    return strings.trim_prefix(link,sv.web.address_text)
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

// A device of an org of the server asks for a link that signs a browser in
// as it, and a device of none may not. The web view shows a public repository
// to anyone and a private one, the org's members and an org with nothing
// public only to a browser signed in by a member's link, and to each what its
// device reads now; a change of another repository, a path outside the tree
// or a forged cookie get nothing.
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

    _,le:=remote.web_link(&eve.l)
    testing.expectf(t,le==.Unauthorized && strings.contains(eve.l.why,"join one"),"a device of no org gets no link: %v %s",le,eve.l.why)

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
    testing.expect(t,status==200 && !strings.contains(text,"Sign out"),"a forged cookie signs in as nobody")

    // Eve, of another org alone, sees of this one what anyone sees.
    eves:=sign_in(t,&sv,&eve)
    status,_,text=http(port,"GET",fmt.tprintf("/%s",id_text(org)),cookie=eves)
    testing.expect(t,status==200 && strings.contains(text,"eve@desk") && !strings.contains(text,"Members") && !strings.contains(text,"vault"),"a member of another org sees no more than anyone")
    status,_,_=http(port,"GET",fmt.tprintf("/%s/%s",id_text(org),id_text(private)),cookie=eves)
    testing.expect_value(t,status,404)
    cookie:=sign_in(t,&sv,&ben)
    status,_,text=http(port,"GET","/",cookie=cookie)
    testing.expect(t,status==200 && strings.contains(text,"ben@laptop") && strings.contains(text,"Your orgs") && !strings.contains(text,"hidden studio"),"a member sees its orgs, not another's")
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
        {"POST /logout HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n",501},
        {"POST /logout HTTP/1.1\r\nHost: a\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\nx",400},
        {"POST /logout HTTP/1.1\r\nHost: a\r\nContent-Length: 999999\r\n\r\n",413},
        {"POST /logout HTTP/1.1\r\nHost: a\r\n\r\n",411},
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
        {"POST /logout HTTP/1.1\r\nHost: a\r\nContent-Length: 10\r\n\r\nabc",.Body,413},
    }
    for c in overflows {
        p:=request_parse(transmute([]u8)c.text)
        testing.expectf(t,p.state==c.state,"%q: %v, not %v",c.text,p.state,c.state)
        parse_overflow(&p)
        testing.expectf(t,p.state==.Refused && p.status==c.status,"%q overflows as %v %d, not %d",c.text,p.state,p.status,c.status)
    }
    // The head's bound holds its blank line: the largest head and body fit
    // HEAD_MAX+BODY_MAX, the connection's input.
    start:=fmt.tprintf("POST /logout HTTP/1.1\r\nHost: a\r\nContent-Length: %d\r\nX: ",BODY_MAX)
    pad:=HEAD_MAX-len(start)-4
    largest:=strings.concatenate({start,strings.repeat("p",pad,context.temp_allocator),"\r\n\r\n",strings.repeat("b",BODY_MAX,context.temp_allocator)},context.temp_allocator)
    testing.expect_value(t,len(largest),HEAD_MAX+BODY_MAX)
    whole:=request_parse(transmute([]u8)largest)
    testing.expect_value(t,whole.state,Parse_State.Ready)
    longer:=strings.concatenate({start,strings.repeat("p",pad+1,context.temp_allocator),"\r\n\r\n"},context.temp_allocator)
    refused:=request_parse(transmute([]u8)longer)
    testing.expect_value(t,parse_status(&refused),431)
}

// A link names a file percent-encoded and opens it; an escape that is
// malformed or names a '/' or a NUL opens nothing. A file shows by its
// object's size, not the size its tree entry claims. A browser's POST from
// another site is refused before it signs out.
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
        return fmt.tprintf("POST %s HTTP/1.1\r\nHost: kai\r\n%sContent-Length: 0\r\n\r\n",path,extra)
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
        {post("/logout","Origin: https://evil.example\r\n"),403,"",""},
        {post("/logout","Origin: null\r\n"),403,"",""},
        {post("/logout","Sec-Fetch-Site: cross-site\r\n"),403,"",""},
        {post("/logout","Sec-Fetch-Site: same-site\r\n"),403,"",""},
        {post("/logout","Origin: http://kai\r\nSec-Fetch-Site: same-origin\r\n"),303,"",""},
        {post("/logout","Origin: https://kai.example\r\nX-Forwarded-Host: kai.example\r\n"),303,"",""},
        {post("/logout",""),303,"",""},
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

// A link signs a browser in once and only once, and not after LINK_SECONDS;
// a session signs in until its own time or until it signs out. A device holds
// LINKS_PER_KEY links and SESSIONS_PER_KEY sessions, its next ending its
// oldest; the server holds LINKS_MAX links, past which a device is told to
// come back, and SESSIONS_MAX sessions, past which the oldest ends.
@(test)
a_web_link_signs_in_once_within_its_time :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-web-links")
    sv:Server
    if !web_test_start(t,&sv,folder,"127.0.0.1:0") {return}
    defer server_stop(&sv)
    ana:Device
    if !device_open(t,&ana,&sv,folder,"ana") {return}
    defer device_close(&ana)
    org:=kai.random_id(kai.Org_Id)
    testing.expect_value(t,remote.org_create(&ana.l,org,"studio","ana","desk",{}),kai.Error.None)
    port:=sv.web.port
    signed :: proc(port:int,cookie:string) -> bool {
        status,_,text:=http(port,"GET","/",cookie=cookie)
        return status==200 && strings.contains(text,"Sign out")
    }
    secret_of :: proc(link:string) -> (secret:[32]u8) {
        kai.hex_parse(link[max(len(link)-64,0):],secret[:])
        return
    }
    link,le:=remote.web_link(&ana.l)
    testing.expectf(t,le==.None && link==fmt.tprintf("http://127.0.0.1:%d/in/%s",port,link[len(link)-64:]),"a link names the web view and its secret: %v %s",le,link)
    status,head,_:=http(port,"GET",link_path(&sv,link))
    cookie:=cookie_of(head)
    testing.expect(t,status==303 && strings.contains(head,"Cache-Control: no-store") && signed(port,cookie),"a link signs a browser in")
    text:string
    status,head,text=http(port,"GET",link_path(&sv,link))
    testing.expect(t,status==404 && cookie_of(head)=="" && strings.contains(text,"signs in no more"),"and only once")
    testing.expect(t,signed(port,cookie),"the session it opened stands")

    // Past their time a link and a session sign nobody in.
    link,_=remote.web_link(&ana.l)
    secret:=secret_of(link)
    sync.mutex_lock(&sv.web.lock)
    waiting:=sv.web.links[secret]
    waiting.expires=time.now()._nsec-1
    sv.web.links[secret]=waiting
    sync.mutex_unlock(&sv.web.lock)
    status,head,_=http(port,"GET",link_path(&sv,link))
    testing.expect(t,status==404 && cookie_of(head)=="","a link past its time signs nobody in")
    testing.expect_value(t,len(sv.web.links),0)
    token:[32]u8
    kai.hex_parse(cookie[len("kai="):],token[:])
    sync.mutex_lock(&sv.web.lock)
    session:=sv.web.sessions[token]
    session.expires=time.now()._nsec-1
    sv.web.sessions[token]=session
    sync.mutex_unlock(&sv.web.lock)
    testing.expect(t,!signed(port,cookie),"a session past its time signs nobody in")
    cookie=sign_in(t,&sv,&ana)
    status,_,_=http(port,"POST","/logout","",cookie=cookie)
    testing.expect(t,status==303 && !signed(port,cookie),"one signed out signs nobody in")

    // A device's links and sessions: its next ends its oldest.
    links:[LINKS_PER_KEY+1]string
    for &l in links {l,_=remote.web_link(&ana.l)}
    status,_,_=http(port,"GET",link_path(&sv,links[0]))
    testing.expect_value(t,status,404)
    testing.expect_value(t,len(sv.web.links),LINKS_PER_KEY)
    cookies:[SESSIONS_PER_KEY+1]string
    for &c in cookies {c=sign_in(t,&sv,&ana)}
    testing.expect(t,!signed(port,cookies[0]) && signed(port,cookies[1]) && signed(port,cookies[SESSIONS_PER_KEY]),"a device's next session ends its oldest")
    testing.expect_value(t,len(sv.web.sessions),SESSIONS_PER_KEY)

    // The server's: past them a link is refused, and the oldest session ends.
    now:=time.now()._nsec
    filler :: proc(k:int) -> (f:[32]u8) {
        f[0],f[1],f[31]=u8(k),u8(k>>8),0xff
        return
    }
    sync.mutex_lock(&sv.web.lock)
    clear(&sv.web.links)
    clear(&sv.web.sessions)
    for k in 0..<LINKS_MAX {sv.web.links[filler(k)]=Web_Session{key=kai.Key{0=u8(k),1=u8(k>>8),2=1},expires=now+i64(time.Hour)}}
    sync.mutex_unlock(&sv.web.lock)
    _,le=remote.web_link(&ana.l)
    testing.expectf(t,le!=.None && ana.l.refusal==.Busy,"a link past LINKS_MAX is refused: %v %v",le,ana.l.refusal)
    sync.mutex_lock(&sv.web.lock)
    clear(&sv.web.links)
    for k in 0..<SESSIONS_MAX {sv.web.sessions[filler(k)]=Web_Session{key=kai.Key{0=u8(k),1=u8(k>>8),2=1},expires=now+i64(k+1)*i64(time.Second)}}
    sync.mutex_unlock(&sv.web.lock)
    cookie=sign_in(t,&sv,&ana)
    testing.expect_value(t,len(sv.web.sessions),SESSIONS_MAX)
    _,kept:=sv.web.sessions[filler(0)]
    testing.expect(t,!kept && signed(port,cookie),"the oldest session ends first")
}

// What a browser sends of a link or a session is taken only whole and as
// what it is: a secret cut, lengthened, encoded, followed by more or asked
// for by another method or path leaves the link as it was; a link's secret
// is no session and a session's token is no link.
@(test)
a_web_link_refuses_hostile_bytes :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-web-hostile")
    sv:Server
    if !web_test_start(t,&sv,folder,"127.0.0.1:0") {return}
    defer server_stop(&sv)
    ana:Device
    if !device_open(t,&ana,&sv,folder,"ana") {return}
    defer device_close(&ana)
    testing.expect_value(t,remote.org_create(&ana.l,kai.random_id(kai.Org_Id),"studio","ana","desk",{}),kai.Error.None)
    link,_:=remote.web_link(&ana.l)
    h:=link[len(link)-64:]
    get :: proc(path:string,cookie:="") -> string {
        return fmt.tprintf("GET %s HTTP/1.1\r\nHost: kai\r\n%s\r\n",path,cookie!=""?fmt.tprintf("Cookie: %s\r\n",cookie):"")
    }
    Case :: struct {request:string,status:int}
    cases:=[]Case{
        {get(fmt.tprintf("/in/%s",h[:63])),404},
        {get(fmt.tprintf("/in/%s0",h)),404},
        {get(fmt.tprintf("/in/%szz",h[:62])),404},
        {get(fmt.tprintf("/in/%s/x",h)),404},
        {get(fmt.tprintf("/in/%%%02x%s",h[0],h[1:])),404},
        {get(fmt.tprintf("/in/%s%%00",h)),404},
        {get(fmt.tprintf("/in?%s",h)),404},
        {get(fmt.tprintf("/in/?s=%s",h)),404},
        {get(fmt.tprintf("/IN/%s",h)),404},
        {get(fmt.tprintf("/in/%s",strings.to_upper(h,context.temp_allocator))),404},
        {get(fmt.tprintf("//in/%s",h)),404},
        {get(fmt.tprintf("/x/in/%s",h)),404},
        {fmt.tprintf("HEAD /in/%s HTTP/1.1\r\nHost: kai\r\n\r\n",h),404},
        {fmt.tprintf("POST /in/%s HTTP/1.1\r\nHost: kai\r\nContent-Length: 0\r\n\r\n",h),405},
    }
    for c in cases {
        out:=ask(&sv,c.request)
        testing.expectf(t,out.status==c.status && !strings.contains(string(out.headers[:]),"Set-Cookie"),"%q: %d, not %d",c.request,out.status,c.status)
    }
    out:=ask(&sv,get("/",fmt.tprintf("kai=%s",h)))
    testing.expect(t,out.status==200 && !strings.contains(string(out.body[:]),"Sign out"),"a link's secret is no session")
    out=ask(&sv,get(link_path(&sv,link)))
    cookie:=cookie_of(string(out.headers[:]))
    testing.expect(t,out.status==303 && cookie!="","the link stands after all of them, whole")
    token:=cookie[len("kai="):]
    out=ask(&sv,get(fmt.tprintf("/in/%s",token)))
    testing.expect_value(t,out.status,404)
    for c in ([]string{
        fmt.tprintf("kai=%s",token[:63]),
        fmt.tprintf("kai=%s0",token),
        fmt.tprintf("kai =%s",token),
        fmt.tprintf("kai=%s%%00",token[:61]),
        fmt.tprintf("kai=\"%s\"",token),
        fmt.tprintf("kai=%s,",token),
        "kai=",
    }) {
        out=ask(&sv,get("/",c))
        testing.expectf(t,out.status==200 && !strings.contains(string(out.body[:]),"Sign out"),"%q signs nobody in",c)
    }
    out=ask(&sv,get("/",cookie))
    testing.expect(t,out.status==200 && strings.contains(string(out.body[:]),"Sign out"),"the session's own cookie signs in")
}

// What a machine is told of a link is one address of the web view, of
// printable ASCII: anything else is the end of its session.
@(test)
a_hostile_link_ends_the_session :: proc(t:^testing.T) {
    sized :: proc(text:string,extra:=0) -> []u8 {
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u16le(len(text)+extra))
        kai.write_bytes(&w,transmute([]u8)text)
        return w.data[:]
    }
    Case :: struct {answer:[]u8,error:kai.Error}
    cases:=[]Case{
        {{},.Corrupt},
        {{5},.Corrupt},
        {sized("http://kai/in/ab",4),.Corrupt},
        {slice.concatenate([][]u8{sized("http://kai/in/ab"),{0}},context.temp_allocator),.Corrupt},
        {sized("javascript:alert(1)"),.Corrupt},
        {sized("http://kai/in/a b"),.Corrupt},
        {sized("http://kai/in/\x1b[2J"),.Corrupt},
        {sized("http://kai/in/\xc3\xa9"),.Corrupt},
        {sized("https://kai.example/in/ab"),.None},
    }
    Fake :: struct {listener:net.TCP_Socket,identity:kai.Identity,cases:[]Case}
    listener,le:=net.listen_tcp({net.IP4_Loopback,0})
    if !testing.expect(t,le==nil,"listens") {return}
    defer net.close(listener)
    bound,_:=net.bound_endpoint(listener)
    fake:=Fake{listener,kai.identity_make(),cases}
    run:=thread.create_and_start_with_poly_data(&fake,proc(f:^Fake) {
        defer kai.thread_end()
        buffer:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG)
        defer delete(buffer)
        for c in f.cases {
            socket,remote,e:=net.accept_tcp(f.listener)
            if e!=nil {return}
            conn,ce:=kai.conn_accept(socket,remote,f.identity)
            if ce!=.None {
                net.close(socket)
                continue
            }
            if _,body,ok:=kai.conn_receive(conn,buffer);ok && len(body)>=4 {kai.conn_send(conn,.Ok,body[:4],c.answer)}
            // Until the machine hung up, so what was sent is read.
            kai.conn_receive(conn,buffer)
            kai.conn_free(conn)
        }
    })
    for c,i in cases {
        l:remote.Session
        if !testing.expect_value(t,remote.session_open(&l,kai.server_text(fmt.tprintf("127.0.0.1:%d",bound.port),fake.identity.key),kai.identity_make()),kai.Error.None) {break}
        link,e:=remote.web_link(&l)
        testing.expectf(t,e==c.error && (e!=.None || link=="https://kai.example/in/ab"),"answer %d: %v %q",i,e,link)
        remote.session_close(&l)
    }
    thread.join(run)
    thread.destroy(run)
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
    body:="bye"
    head:=fmt.tprintf("POST /logout HTTP/1.1\r\nHost: kai\r\nExpect: 100-continue\r\nContent-Length: %d\r\n\r\n",len(body))
    net.send_tcp(socket,transmute([]u8)head)
    buffer:[4096]u8
    n,re:=net.recv_tcp(socket,buffer[:])
    testing.expect(t,re==nil && strings.has_prefix(string(buffer[:max(n,0)]),"HTTP/1.1 100 Continue\r\n\r\n"),"the server asks for the body")
    net.send_tcp(socket,transmute([]u8)body)
    reply:=make([dynamic]u8,context.temp_allocator)
    for !strings.contains(string(reply[:]),"See Other") {
        n,re=net.recv_tcp(socket,buffer[:])
        if re!=nil || n<=0 {break}
        append(&reply,..buffer[:n])
    }
    testing.expect(t,strings.contains(string(reply[:]),"HTTP/1.1 303"),"the body is answered")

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

// /metrics says what the server counts, as plain text a scraper reads, and
// names no org, repository, member, key or object: only how many.
@(test)
metrics_endpoint_reports_server_counters_without_secrets :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-web-metrics")
    sv:Server
    if !web_test_start(t,&sv,folder,"127.0.0.1:0") {return}
    defer server_stop(&sv)
    a:Device
    if !device_open(t,&a,&sv,folder,"a") {return}
    defer device_close(&a)
    org:=kai.random_id(kai.Org_Id)
    repo:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&a.l,org,"lighthouse","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=repo,name="keeper-game"}),kai.Error.None)
    revision:=change_of(t,&a.s,&a.identity,{{"notes.txt","the keeper"}})
    publish(t,&a,org,repo,revision)
    testing.expect_value(t,remote.member_remove(&a.l,org,kai.identity_make().key),kai.Error.Missing)
    key:=store.address_of_bytes(transmute([]u8)string("a key"))
    output,_:=store.put(&a.s,transmute([]u8)string("what the key builds"))
    store.commit(&a.s)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks)
    testing.expect_value(t,remote.put(&a.l,&a.s,org,kai.CACHE,chunks[:]),kai.Error.None)
    _,_,pe:=remote.cache_put(&a.l,org,key,output)
    testing.expect_value(t,pe,kai.Error.None)
    outputs:[2]store.Hash
    testing.expect_value(t,remote.cache_get(&a.l,org,{key,store.address_of_bytes({9})},outputs[:]),kai.Error.None)
    server_sweep(&sv)
    status,head,text:=http(sv.web.port,"GET","/metrics")
    testing.expect_value(t,status,200)
    testing.expect(t,strings.contains(head,"text/plain"),"the counters are plain text")
    for line in ([]string{"kai_orgs 1\n","kai_repositories 1\n","kai_cache_entries 1\n","kai_cache_disputes 0\n","kai_cache_hits_total 1\n",
        "kai_cache_misses_total 1\n","kai_sweeps_total 1\n","kai_connections{class=\"member\"} 1\n","kai_requests_total{kind=\"Cache_Put\"} 1\n",
        "kai_refusals_total{code=\"Missing\"} 1\n","kai_scrub_damaged_total 0\n"}) {
        testing.expectf(t,strings.contains(text,line),"/metrics says %q:\n%s",line,text)
    }
    testing.expect(t,!strings.contains(text,"kai_storage_bytes 0\n") && strings.contains(text,"kai_storage_bytes "),"the bytes the stores hold are counted")
    k,o,r,x:=a.identity.key,org,repo,output
    buffer:[4][64]u8
    for secret in ([]string{"lighthouse","keeper","ana","desk",kai.hex_text(k[:8],buffer[0][:]),kai.hex_text(o[:8],buffer[1][:]),
        kai.hex_text(r[:8],buffer[2][:]),kai.hex_text(x[:8],buffer[3][:])}) {
        testing.expectf(t,!strings.contains(text,secret),"/metrics names nothing of who or what: %q",secret)
    }
}
