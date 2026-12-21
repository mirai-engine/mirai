package hub

import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:store"

@(private)
play_request :: proc(t:^testing.T,sv:^Server,path:string,body:="",want:=200,headers:="",
                     loc:=#caller_location) -> string {
    socket,e:=net.dial_tcp_from_endpoint({net.IP4_Loopback,sv.http.port})
    if !testing.expect(t,e==nil,loc=loc) {return ""}
    defer net.close(socket)
    net.set_option(socket,.Receive_Timeout,5*time.Second)
    request:=fmt.tprintf("%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%sContent-Length: %d\r\n\r\n%s",
        body==""?"GET":"POST",path,sv.http.port,headers,len(body),body)
    if !testing.expect(t,kai.raw_send(socket,transmute([]u8)request),loc=loc) {return ""}
    buf:=make([]u8,2*kai.RELEASE_CHUNK,context.temp_allocator)
    n:=0
    for n<len(buf) {
        count,re:=net.recv_tcp(socket,buf[n:])
        if re!=nil || count<=0 {break}
        n+=count
    }
    data:=string(buf[:n])
    head,_:=strings.split_iterator(&data,"\r\n\r\n")
    testing.expectf(t,strings.has_prefix(head,fmt.tprintf("HTTP/1.1 %d ",want)),
                    "expected %d, received %s",want,head,loc=loc)
    length:=fmt.tprintf("Content-Length: %d\r",len(data))
    testing.expect(t,strings.contains(fmt.tprintf("%s\r",head),length),loc=loc)
    for name in ([3]string{"Content-Security-Policy:","X-Content-Type-Options: nosniff",
                            "Referrer-Policy: no-referrer"}) {
        testing.expect(t,strings.contains(head,name),loc=loc)
    }
    if want==206 {
        testing.expect(t,strings.contains(head,"Accept-Ranges: bytes") &&
                       strings.contains(head,"Content-Range: bytes 1-4/"),loc=loc)
    }
    if want==200 && strings.contains(path,"/artifacts/") {
        digest:=store.address_of_bytes(transmute([]u8)data)
        testing.expect(t,strings.contains(head,"Content-Type: application/octet-stream") &&
            strings.contains(head,fmt.tprintf("X-Content-Digest: %s",id_text(digest))),loc=loc)
    }
    return data
}

@(test)
match_play_over_http_and_restart :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-match")
    opts:=Server_Options{http_addr="127.0.0.1:0",web_root=folder,release_open=true,
                         public_play="play.example.org:9000"}
    sv:Server
    if !rig_start(t,&sv,folder,opts) {return}
    running:=true
    p:remote.Session
    defer {
        remote.session_close(&p)
        if running {server_stop(&sv)}
    }
    owner,host:=kai.identity_make(),kai.identity_make()
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    about :: "A public game."
    png :: "\x89PNG\r\n\x1a\nauto"
    content:=transmute([]u8)rig_noise(kai.RELEASE_CHUNK+13)
    tree:=size_of(kai.Release_Header)+3*(size_of(kai.Release_Record)+size_of(kai.Release_Chunk))+
          len(kai.RELEASE_ABOUT)+len(kai.RELEASE_COVER)+1
    bytes:=make([]u8,tree+len(about)+len(png)+len(content)+3*size_of(kai.Release_Frame),context.temp_allocator)
    header:=kai.Release_Header{kai.RELEASE_MAGIC,kai.RELEASE_FORMAT,3,2,3,u64le(tree)}
    description:=kai.Release_Record{len(kai.RELEASE_ABOUT),0,1,len(about)}
    text_chunk:=kai.Release_Chunk{store.address_of_bytes(transmute([]u8)string(about)),len(about)}
    art_file:=kai.Release_Record{len(kai.RELEASE_COVER),0,1,len(png)}
    art_chunk:=kai.Release_Chunk{store.address_of_bytes(transmute([]u8)string(png)),len(png)}
    entry:=kai.Release_Record{1,1,1,u64le(len(content))}
    entry_chunk:=kai.Release_Chunk{store.address_of_bytes(content),u32le(len(content))}
    frames:=[3]kai.Release_Frame{{0,len(about)},{0,len(png)},{0,u32le(len(content))}}
    at:=copy(bytes,mem.ptr_to_bytes(&header))
    at+=copy(bytes[at:],mem.ptr_to_bytes(&description))
    at+=copy(bytes[at:],kai.RELEASE_ABOUT)
    at+=copy(bytes[at:],mem.ptr_to_bytes(&text_chunk))
    at+=copy(bytes[at:],mem.ptr_to_bytes(&art_file))
    at+=copy(bytes[at:],kai.RELEASE_COVER)
    at+=copy(bytes[at:],mem.ptr_to_bytes(&art_chunk))
    at+=copy(bytes[at:],mem.ptr_to_bytes(&entry))
    at+=copy(bytes[at:],"a")
    at+=copy(bytes[at:],mem.ptr_to_bytes(&entry_chunk))
    at+=copy(bytes[at:],about)
    at+=copy(bytes[at:],png)
    at+=copy(bytes[at:],content)
    copy(bytes[at:],mem.slice_to_bytes(frames[:]))
    // The tree can put the cover across the first read boundary or all data beyond it.
    for split in ([2]int{(1<<20)-len(about)-4,(1<<20)+17}) {
        large:=make([]u8,split+len(bytes)-tree,context.temp_allocator)
        padded:=header
        padded.tree=u64le(split)
        copy(large[:tree],bytes[:tree])
        copy(large,mem.ptr_to_bytes(&padded))
        copy(large[split:],bytes[tree:])
        stage:=fmt.tprintf("%s/catalog-boundary",sv.root)
        if !testing.expect(t,os.write_entire_file(stage,large)==nil) {return}
        assets:Catalog_Assets
        key:=Object_Key{digest=store.address_of_bytes(large)}
        testing.expect_value(t,object_verify(nil,key,i64(len(large)),staged=stage,catalog=&assets),kai.Error.None)
        testing.expect(t,string(assets.cover)==png && string(assets.about)==about)
        os.remove(stage)
    }
    digest:=store.address_of_bytes(bytes)
    m:=kai.Release_Manifest{game_id={0=1},release_id={0=2},created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Public,artifact_count=1}
    m.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=digest,revision=digest,tree=digest}
    testing.expect_value(t,kai.release_manifest_sign(&m,&owner),kai.Error.None)
    if !testing.expect_value(t,remote.release_publish(&p,&m,{bytes}),kai.Error.None) {return}
    game:=fmt.tprintf("/api/v1/games/%s",id_text(m.game_id))
    art:=fmt.tprintf("%s/catalog",sv.root)
    for page in ([]string{"/api/v1/games",game}) {
        body:=play_request(t,&sv,page)
        testing.expect(t,strings.contains(body,"iVBORw0KGgphdXRv") && strings.contains(body,about))
    }
    cover:=fmt.tprintf("%s/%s.png",art,id_text(m.game_id))
    testing.expect(t,os.write_entire_file(cover,transmute([]u8)string("\x89PNG\r\n\x1a\n"))==nil)
    catalog:=play_request(t,&sv,"/api/v1/games")
    testing.expect(t,strings.contains(catalog,"iVBORw0KGgo="))
    for value in ([]string{id_text(m.game_id),id_text(m.release_id),id_text(sv.identity.key)}) {
        testing.expect(t,strings.contains(catalog,value))
    }
    manifest:=play_request(t,&sv,game)
    testing.expect(t,strings.contains(manifest,id_text(digest)))
    testing.expect(t,strings.contains(manifest,"iVBORw0KGgo=") &&
                     strings.contains(manifest,id_text(sv.identity.key)))
    download:=fmt.tprintf("%s/releases/%s/artifacts/linux_x86_64",game,id_text(m.release_id))
    testing.expect(t,play_request(t,&sv,download)==string(bytes))
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/index.html",folder),"landing")==nil)
    testing.expect_value(t,play_request(t,&sv,"/play/sample"),"landing")
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/mark.svg",folder),"<svg/>")==nil)
    testing.expect_value(t,play_request(t,&sv,"/mark.svg"),"<svg/>")
    play_request(t,&sv,"/other.svg","",404)
    play_request(t,&sv,"/games/../server/key","",400)
    play_request(t,&sv,"/play/%2e%2e","",400)
    play_request(t,&sv,"/server/key","",404)
    play_request(t,&sv,"/","",400,"Transfer-Encoding: chunked\r\n")
    play_request(t,&sv,"/","",400,"Content-Length: 0\r\n")
    l:=kai.Match_Lease{match_id={0=3},game_id=([16]u8)(m.game_id),
        release_id=([16]u8)(m.release_id),host_dh={0=4},
        epoch=1,max_players=2,current_players=1,joining_open=1,guests_allowed=1}
    l.route_count=2
    l.routes[0]=wire.address_from_endpoint({net.IP4_Address{8,8,8,8},9})
    l.routes[1]=wire.address_from_endpoint({net.parse_address("2001:db8::1"),9})
    ip:=kai.ip_of(net.IP4_Loopback)
    kai.match_lease_sign(.Announce,&l,&host)
    announced,err:=match_host(&sv,.Announce,&l,p.identity.key,ip)
    if !testing.expect_value(t,err,authority.Error.None) {return}
    q:=wire.Play_Join{invite_token=announced.invite_token,guest_dh={0=7}}
    url:=fmt.tprintf("/api/v1/play/%s",id_text(q.invite_token))
    for op in ([3]string{"announce","renew","close"}) {
        play_request(t,&sv,fmt.tprintf("/api/v1/matches/%s",op),"{}",400)
    }
    play_request(t,&sv,fmt.tprintf("%s/join",url),"{}",400)
    status:=play_request(t,&sv,url)
    pre:struct {
        active:bool,
        route_hints:struct {has_ipv4,has_ipv6,has_mapped:bool},
        join_code,hub_key,token:string,
    }
    testing.expect(t,json.unmarshal_string(status,&pre,.JSON,context.temp_allocator)==nil &&
        pre.active && pre.route_hints.has_ipv4 && pre.route_hints.has_ipv6 &&
        pre.route_hints.has_mapped && pre.token==id_text(q.invite_token) &&
        pre.hub_key==id_text(sv.identity.key))
    code,decoded:=wire.play_code_decode(pre.join_code)
    testing.expect(t,decoded && code.hub_key==wire.Key(sv.identity.key) &&
        base.text_get(code.service[:])==opts.public_play && code.token==q.invite_token)
    a:wire.Play_Admission
    _,ae:=match_play(&sv,q,ip,&a)
    testing.expect(t,ae==.None && a.host_dh==l.host_dh && a.host_routes.routes==l.routes)
    ticket:=a.ticket
    l.current_players=2
    kai.match_lease_sign(.Renew,&l,&host)
    _,re:=match_host(&sv,.Renew,&l,p.identity.key,ip)
    testing.expect_value(t,re,authority.Error.None)
    kai.match_lease_sign(.Poll,&l,&host)
    pending,pe:=match_host(&sv,.Poll,&l,p.identity.key,ip)
    testing.expect(t,pe==.None && pending.poll.count==1 &&
                   pending.poll.pending_guests[0].guest_key==q.guest_dh)
    _,full:=match_play(&sv,q,ip,&a)
    testing.expect_value(t,full,authority.Error.Too_Large)
    l.current_players,l.guests_allowed=1,0
    kai.match_lease_sign(.Renew,&l,&host)
    _,re=match_host(&sv,.Renew,&l,p.identity.key,ip)
    testing.expect_value(t,re,authority.Error.None)
    _,forbidden:=match_play(&sv,q,ip,&a)
    testing.expect_value(t,forbidden,authority.Error.Unauthorized)
    m.release_id={0=8}
    kai.release_manifest_sign(&m,&owner)
    testing.expect_value(t,remote.release_publish(&p,&m,{nil}),kai.Error.None)
    testing.expect(t,strings.contains(play_request(t,&sv,game),id_text(m.release_id)))
    testing.expect(t,strings.contains(play_request(t,&sv,url),id_text(l.release_id)))
    x,xe:=authority.release_get(sv.backing,m.game_id,{},kai.Release_Id(l.release_id))
    testing.expect(t,xe==.None && i64(x.pinned_until)>=i64(ticket.expires_at)*1_000_000_000)
    restart :: proc(t:^testing.T,sv:^Server,p:^remote.Session,folder:string,opts:Server_Options,
                    running:^bool) -> bool {
        remote.session_close(p)
        server_stop(sv)
        running^=false
        verify_clean(t,folder)
        if !rig_start(t,sv,folder,opts) {return false}
        running^=true
        return testing.expect_value(t,remote.session_open_guest(p,rig_name(sv)),kai.Error.None)
    }
    if !restart(t,&sv,&p,folder,opts,&running) {return}
    play_request(t,&sv,url,"",404)
    kai.match_lease_sign(.Announce,&l,&owner)
    _,wrong:=match_host(&sv,.Announce,&l,p.identity.key,ip)
    testing.expect_value(t,wrong,authority.Error.Unauthorized)
    l.guests_allowed=1
    kai.match_lease_sign(.Announce,&l,&host)
    recovered,ce:=match_host(&sv,.Announce,&l,p.identity.key,ip)
    testing.expect(t,ce==.None && recovered.invite_token==q.invite_token)
    play_request(t,&sv,url)
    l.revoke=1
    kai.match_lease_sign(.Close,&l,&host)
    _,closed:=match_host(&sv,.Close,&l,p.identity.key,ip)
    testing.expect_value(t,closed,authority.Error.None)
    play_request(t,&sv,url,"",404)
    if !restart(t,&sv,&p,folder,opts,&running) {return}
    l.revoke=0
    kai.match_lease_sign(.Announce,&l,&host)
    _,gone:=match_host(&sv,.Announce,&l,p.identity.key,ip)
    testing.expect_value(t,gone,authority.Error.Gone)
    server_sweep(&sv,time.time_add(time.now(),2*time.Hour))
    _,_,swept:=authority.match_read(sv.backing,kai.Match_Id(l.match_id))
    testing.expect_value(t,swept,authority.Error.Missing)
    testing.expect_value(t,authority.release_set_visibility(sv.backing,m.game_id,owner.key,
                          .Private),authority.Error.None)
    catalog=play_request(t,&sv,"/api/v1/games")
    testing.expect(t,!strings.contains(catalog,"iVBORw0KGgo="))
    testing.expect(t,!strings.contains(catalog,id_text(m.game_id)))
    testing.expect(t,!strings.contains(catalog,id_text(m.release_id)))
    play_request(t,&sv,game,"",404)
    play_request(t,&sv,download,"",404)
    testing.expect_value(t,authority.release_set_visibility(sv.backing,m.game_id,owner.key,
                          .Public),authority.Error.None)
    file:=object_path(&sv,{owner.key,digest})
    bytes[0]~=1
    testing.expect(t,os.write_entire_file(file,bytes)==nil)
    testing.expect(t,play_request(t,&sv,download,"",206,"Range: bytes=1-4\r\n")==string(bytes[1:5]))
    play_request(t,&sv,download,"",416,"Range: bytes=8-2\r\n")
    testing.expect(t,os.write_entire_file(file,bytes[:4])==nil)
    play_request(t,&sv,download,"",404)
}

@(test)
play_address_budgets :: proc(t:^testing.T) {
    proxy:=kai.ip_of(net.IP4_Loopback)
    other:=kai.ip_of(net.parse_address("192.0.2.3"))
    forwarded:="192.0.2.1, 2001:db8::1"
    ip:=http_client(proxy,proxy,forwarded)
    testing.expect_value(t,ip,kai.ip_of(net.parse_address("2001:db8::1")))
    testing.expect_value(t,http_client(other,proxy,forwarded),other)
    testing.expect_value(t,http_client(proxy,{},"192.0.2.3"),proxy)
    testing.expect_value(t,rate_ip(ip),rate_ip(kai.ip_of(net.parse_address("2001:db8::2"))))
    testing.expect(t,rate_ip(proxy)!=rate_ip(other))
    for invalid in ([4]string{"bytes=9-0","bytes=0-1,3-4","bytes=0-9999999999999999999999",
                              "bytes=-0"}) {
        _,_,ok:=http_range(invalid,8)
        testing.expect(t,!ok)
    }
    rates:Rate_Table
    for i in 0..<len(rates.entries) {
        testing.expect(t,rate_take(&rates,{0=u8(i),1=u8(i>>8)},i64(i),3600,1))
    }
    testing.expect(t,!rate_take(&rates,{},600,3600,1))
    testing.expect(t,rate_take(&rates,{0=3,1=9},601,3600,1))
    testing.expect(t,!rate_take(&rates,{},602,3600,1))
    testing.expect(t,rate_take(&rates,{0=1},603,3600,1))
}

@(test)
match_announce_capacity_and_expiry :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-announce")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    host:=kai.identity_make()
    m:=kai.Release_Manifest{game_id={0=1},release_id={0=1},created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Public,artifact_count=1}
    m.artifacts[0]={entry={0='a'},size=1,digest={0=1},revision={0=1},tree={0=3}}
    testing.expect_value(t,kai.release_manifest_sign(&m,&host),kai.Error.None)
    testing.expect_value(t,authority.release_publish(sv.backing,host.key,&m,{{0=1}}),
                         authority.Error.None)
    l:=kai.Match_Lease{game_id=([16]u8)(m.game_id),
        release_id=([16]u8)(m.release_id),host_dh={0=1},
        epoch=1,max_players=2,joining_open=1}
    testing.expect_value(t,len(sv.matches.live),1024)
    for i in 0..<512 {
        l.match_id={0=u8(i+1),1=u8((i+1)>>8)}
        kai.match_lease_sign(.Announce,&l,&host)
        ip:=kai.ip_of(net.IP4_Address{192,0,2,u8(i/2)})
        _,e:=match_host(&sv,.Announce,&l,host.key,ip)
        if !testing.expect_value(t,e,authority.Error.None) {return}
        if i==1 {
            l.match_id={0=99,1=3}
            kai.match_lease_sign(.Announce,&l,&host)
            _,busy:=match_host(&sv,.Announce,&l,host.key,ip)
            testing.expect_value(t,busy,authority.Error.Busy)
        }
    }
    l.match_id={0=99,1=3}
    kai.match_lease_sign(.Announce,&l,&host)
    _,full:=match_host(&sv,.Announce,&l,host.key,kai.ip_of(net.IP4_Loopback))
    testing.expect_value(t,full,authority.Error.Busy)
    now:=time.to_unix_seconds(time.now())
    sweep_online(&sv,now+100)
    _,_,kept:=authority.match_read(sv.backing,{0=1})
    testing.expect_value(t,kept,authority.Error.None)
    sweep_online(&sv,now+4000)
    _,_,gone:=authority.match_read(sv.backing,{0=1})
    testing.expect_value(t,gone,authority.Error.Missing)
    a,b,paired:remote.Session
    for session in ([3]^remote.Session{&a,&b,&paired}) {
        if !testing.expect_value(t,remote.session_open_guest(session,rig_name(&sv)),
                                 kai.Error.None) {return}
    }
    defer remote.session_close(&a)
    defer remote.session_close(&b)
    defer remote.session_close(&paired)
    alice,ae:=remote.account_register(&a,"alice","Alice","Desktop")
    _,be:=remote.account_register(&b,"bob","Bob","Desktop")
    if !testing.expect(t,ae==.None && be==.None) {return}
    if !testing.expect_value(t,remote.account_recover(&paired,"alice",alice.recovery_codes[0],
                                                      "Other"),kai.Error.None) {return}
    home:=kai.ip_of(net.parse_address("2001:db8::1"))
    away:=kai.ip_of(net.parse_address("2001:db8:1::1"))
    Case :: struct {device:kai.Key,ip:kai.Ip,want:authority.Error}
    for c,i in ([]Case{
        {a.identity.key,home,.None},{a.identity.key,home,.None},
        {a.identity.key,home,.None},{a.identity.key,home,.None},
        {paired.identity.key,away,.Busy},{b.identity.key,home,.Busy},
        {b.identity.key,away,.None},
    }) {
        l.match_id={0=u8(i+1),1=4}
        kai.match_lease_sign(.Announce,&l,&host)
        _,e:=match_host(&sv,.Announce,&l,c.device,c.ip)
        testing.expect_value(t,e,c.want)
    }
    for i in 0..<16 {
        l.match_id={0=100,1=3}
        kai.match_lease_sign(.Announce,&l,&host)
        reply,e:=match_host(&sv,.Announce,&l,host.key,kai.ip_of(net.IP4_Loopback))
        if i==0 && e==.None {
            stalled_downloads(t,&sv,m.game_id,m.release_id,reply.invite_token)
        }
        testing.expect_value(t,e,i==15?authority.Error.Busy:authority.Error.None)
    }
}

// Hold all object reads after the response headers have reached their clients.
@(private)
stalled_downloads :: proc(t:^testing.T,sv:^Server,game:kai.Game_Id,release:kai.Release_Id,
                          token:[32]u8) {
    sv.objects.head=proc(data:rawptr,key:Object_Key) -> (i64,kai.Error) {return 1,.None}
    sv.objects.get=proc(data:rawptr,key:Object_Key,offset:i64,out:[]u8) -> kai.Error {
        sv:=(^Server)(data)
        sync.mutex_lock(&sv.release_lock)
        sync.mutex_unlock(&sv.release_lock)
        out[0]=1
        return .None
    }
    sv.options.http_addr="127.0.0.1:0"
    sv.options.public_play="example.org:9000"
    sv.options.trusted_proxy=kai.ip_of(net.IP4_Loopback)
    if !testing.expect(t,http_start(sv)) {return}
    sync.mutex_lock(&sv.release_lock)
    defer sync.mutex_unlock(&sv.release_lock)
    path:=fmt.tprintf("/api/v1/games/%s/releases/%s/artifacts/linux_x86_64",
                      id_text(game),id_text(release))
    sockets:[len(sv.http.downloads)]net.TCP_Socket
    n:=0
    defer {for s in sockets[:n] {net.close(s)}}
    testing.expect_value(t,len(sockets),16)
    for &socket,i in sockets {
        if i==2 {play_request(t,sv,path,"",503,"X-Forwarded-For: 2001:db8::99\r\n")}
        req:=fmt.tprintf("GET %s HTTP/1.1\r\nHost: example.org\r\n"+
            "X-Forwarded-For: 2001:db8:%d::%d\r\n\r\n",path,i/2,i+1)
        s,e:=net.dial_tcp_from_endpoint({net.IP4_Loopback,sv.http.port})
        if !testing.expect(t,e==nil) {return}
        socket=s
        n+=1
        net.set_option(s,.Receive_Timeout,3*time.Second)
        if !testing.expect(t,kai.raw_send(s,transmute([]u8)req)) {return}
        header:[12]u8
        for at:=0;at<len(header); {
            count,re:=net.recv_tcp(s,header[at:])
            if !testing.expect(t,re==nil && count>0) {return}
            at+=count
        }
        if !testing.expect_value(t,string(header[:]),"HTTP/1.1 200") {return}
    }
    play_request(t,sv,path,"",503)
    play_request(t,sv,fmt.tprintf("/api/v1/play/%s",id_text(token)))
}

@(test)
public_catalog_pages_newest_first_with_ties_and_new_uploads :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"catalog-pages")
    sv:Server
    if !rig_start(t,&sv,folder,{http_addr="127.0.0.1:0",release_open=true}) {return}
    defer server_stop(&sv)
    owner:=kai.identity_make()
    p:remote.Session
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    defer remote.session_close(&p)
    bytes:=[]u8{1,2,3}
    digest:=store.address_of_bytes(bytes)
    publish :: proc(t:^testing.T,p:^remote.Session,owner:^kai.Identity,bytes:[]u8,
                    digest:store.Hash,index:int,stamp:i64) {
        m:=kai.Release_Manifest{game_id={0=u8(index)},release_id={0=1},created_at=i64le(stamp),
            engine_version={0='1'},net_version=1,visibility=.Public,artifact_count=1}
        m.artifacts[0]={entry={0='a'},size=i64le(len(bytes)),digest=digest,revision=digest,tree=digest}
        testing.expect_value(t,kai.release_manifest_sign(&m,owner),kai.Error.None)
        testing.expect_value(t,remote.release_publish(p,&m,{bytes}),kai.Error.None)
    }
    for i in 1..=102 {publish(t,&p,&owner,bytes,digest,i,i==1?2:1)}
    path :: "/api/v1/games"
    page:kai.Public_Catalog
    data:=play_request(t,&sv,path)
    if !testing.expect(t,json.unmarshal(transmute([]u8)data,&page,allocator=context.temp_allocator)==nil &&
                         len(page.games)==100 && kai.catalog_cursor_valid(page.next)) {return}
    testing.expect_value(t,page.games[0].game_id,id_text(kai.Game_Id{0=1}))
    testing.expect_value(t,page.games[99].game_id,id_text(kai.Game_Id{0=4}))
    publish(t,&p,&owner,bytes,digest,103,3)
    data=play_request(t,&sv,fmt.tprintf("%s?after=%s",path,page.next))
    page={}
    if !testing.expect(t,json.unmarshal(transmute([]u8)data,&page,allocator=context.temp_allocator)==nil &&
                         len(page.games)==2 && page.next=="") {return}
    testing.expect_value(t,page.games[0].game_id,id_text(kai.Game_Id{0=3}))
    testing.expect_value(t,page.games[1].game_id,id_text(kai.Game_Id{0=2}))
    play_request(t,&sv,path+"?after=bad","",400)
}
