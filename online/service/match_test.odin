package service

import "core:encoding/json"
import "core:fmt"
import "core:hash"
import "core:net"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/hub"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:online"
import "mirai:std/base"
import "mirai:store"
import "mirai:transport"

@(private)
play_request :: proc(t:^testing.T,sv:^Rig,path:string,body:="",want:=200,headers:="",
                     loc:=#caller_location) -> string {
    socket,e:=net.dial_tcp_from_endpoint({net.IP4_Loopback,sv.play_http.port})
    if !testing.expect(t,e==nil,loc=loc) {return ""}
    defer net.close(socket)
    net.set_option(socket,.Receive_Timeout,5*time.Second)
    request:=fmt.tprintf("%s %s HTTP/1.1\r\nHost: 127.0.0.1:%d\r\n%sContent-Length: %d\r\n\r\n%s",
        body==""?"GET":"POST",path,sv.play_http.port,headers,len(body),body)
    if !testing.expect(t,hub.http_send(socket,transmute([]u8)request),loc=loc) {return ""}
    buf:=make([]u8,4<<20,context.temp_allocator)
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
    return data
}

@(private)
release_download :: proc(m:^online.Release_Manifest,target:online.Release_Target) -> string {
    targets:=online.RELEASE_TARGETS
    return fmt.tprintf("/api/v1/games/%s/releases/%s/artifacts/%s",hub.id_text(m.game_id),hub.id_text(m.release_id),targets[target])
}

// Whether a ZIP has files and no other, as who starts at its end reads it and as who starts at its first byte does.
@(private)
zip_check :: proc(t:^testing.T,zip:string,files:[][2]string,loc:=#caller_location) {
    if !testing.expect(t,len(zip)>22,"no ZIP",loc=loc) {return}
    bytes:=transmute([]u8)zip
    end:=kai.Reader{data=bytes[len(zip)-22:]}
    testing.expect_value(t,kai.read_value(&end,u32le),0x06054b50,loc)
    _=kai.read_value(&end,u32le)
    counts:=kai.read_value(&end,[2]u16le)
    size,from:=int(kai.read_value(&end,u32le)),int(kai.read_value(&end,u32le))
    if !testing.expect(t,int(counts[1])==len(files) && from+size+22==len(zip),loc=loc) {return}
    r,c:=kai.Reader{data=bytes[:from]},kai.Reader{data=bytes[from:][:size]}
    for _ in files {
        at:=r.at
        testing.expect_value(t,kai.read_value(&r,u32le),0x04034b50,loc)
        _=kai.read_value(&r,[5]u16le)
        _=kai.read_value(&r,[3]u32le)
        name:=string(kai.read_bytes(&r,int(kai.read_value(&r,[2]u16le)[0])))
        first:=r.at
        out:=make([dynamic]u8,context.temp_allocator)
        for last:=false;!last && !r.short; {
            last=kai.read_value(&r,u8)==1
            sizes:=kai.read_value(&r,[2]u16le)
            testing.expect_value(t,sizes[1],~sizes[0],loc)
            append(&out,..kai.read_bytes(&r,int(sizes[0])))
        }
        deflated:=u32le(r.at-first)
        after:=kai.read_value(&r,[4]u32le)
        testing.expect_value(t,after,[4]u32le{0x08074b50,u32le(hash.crc32(out[:])),deflated,u32le(len(out))},loc)
        found:=false
        for f in files {found||=f[0]==name && f[1]==string(out[:])}
        testing.expectf(t,found,"%s is not what was published",name,loc=loc)
        // The end says the same of it, and where it is.
        testing.expect_value(t,kai.read_value(&c,u32le),0x02014b50,loc)
        _=kai.read_value(&c,[6]u16le)
        testing.expect_value(t,kai.read_value(&c,[3]u32le),[3]u32le{after[1],after[2],after[3]},loc)
        length:=int(kai.read_value(&c,[5]u16le)[0])
        _=kai.read_value(&c,u32le)
        testing.expect_value(t,int(kai.read_value(&c,u32le)),at,loc)
        testing.expect_value(t,string(kai.read_bytes(&c,length)),name,loc)
    }
    testing.expect(t,!r.short && !c.short && r.at==from && c.at==size,loc=loc)
}

@(test)
match_play_over_http_and_restart :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-match")
    opts:=Options{http_addr="127.0.0.1:0",web_root=folder,
                         public_play="play.example.org:9000"}
    sv:Rig
    if !rig_start(t,&sv,folder,opts) {return}
    running:=true
    p:remote.Session
    defer {
        remote.session_close(&p)
        if running {rig_stop(&sv)}
    }
    owner,host:=kai.identity_make(),kai.identity_make()
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    user:=rig_join(t,&sv,&p,"alice")
    about :: "A public game."
    png :: "\x89PNG\r\n\x1a\nauto"
    s,se:=store.open(fmt.tprintf("%s/publisher",folder))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    m:=online.Release_Manifest{game_id={0=1},release_id={0=2},publisher=user,created_at=1,
        engine_version={0='1'},net_version=1,visibility=.Public}
    program:=hub.rig_noise(100_000)
    online.release_sample(t,&s,&m,{{online.RELEASE_ABOUT,about},{online.RELEASE_COVER,png},{"a",program}})
    testing.expect_value(t,online.release_manifest_sign(&m,&owner),kai.Error.None)
    if !testing.expect_value(t,online.release_publish(&p,&s,&m),kai.Error.None) {return}
    game:=fmt.tprintf("/api/v1/games/%s",hub.id_text(m.game_id))
    art:=fmt.tprintf("%s/catalog",sv.root)
    for page in ([]string{"/api/v1/games",game}) {
        body:=play_request(t,&sv,page)
        testing.expect(t,strings.contains(body,`"handle":"alice"`) && strings.contains(body,hub.id_text(user)))
        testing.expect(t,strings.contains(body,"iVBORw0KGgphdXRv") && strings.contains(body,about))
    }
    cover:=fmt.tprintf("%s/%s.png",art,hub.id_text(m.game_id))
    testing.expect(t,os.write_entire_file(cover,transmute([]u8)string("\x89PNG\r\n\x1a\n"))==nil)
    catalog:=play_request(t,&sv,"/api/v1/games")
    testing.expect(t,strings.contains(catalog,"iVBORw0KGgo="))
    for value in ([]string{hub.id_text(m.game_id),hub.id_text(m.release_id),hub.id_text(sv.identity.key)}) {
        testing.expect(t,strings.contains(catalog,value))
    }
    manifest:=play_request(t,&sv,game)
    testing.expect(t,strings.contains(manifest,hub.id_text(m.artifacts[0].tree)))
    testing.expect(t,strings.contains(manifest,"iVBORw0KGgo=") &&
                     strings.contains(manifest,hub.id_text(sv.identity.key)))
    play_request(t,&sv,fmt.tprintf("%s/releases",game),"",404)
    // The release is a ZIP for who has no Mirai.
    download:=release_download(&m,.Linux_X86_64)
    zip_check(t,play_request(t,&sv,download),{{"a",program},{online.RELEASE_COVER,png},{online.RELEASE_ABOUT,about}})
    play_request(t,&sv,fmt.tprintf("%s/releases/%s/artifacts/windows_x86_64",game,hub.id_text(m.release_id)),"",404)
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
    l:=online.Match_Lease{match_id={0=3},game_id=([16]u8)(m.game_id),
        release_id=([16]u8)(m.release_id),host_dh={0=4},
        epoch=1,max_players=2,current_players=1,joining_open=1,guests_allowed=1}
    ip:=kai.ip_of(net.IP4_Loopback)
    online.match_lease_sign(.Announce,&l,&host)
    announced,err:=match_host(&sv,.Announce,&l,p.identity.key,ip)
    if !testing.expect_value(t,err,authority.Error.None) {return}
    q:=wire.Play_Join{invite_token=announced.invite_token,guest_dh={0=7}}
    url:=fmt.tprintf("/api/v1/play/%s",hub.id_text(q.invite_token))
    for op in ([3]string{"announce","renew","close"}) {
        play_request(t,&sv,fmt.tprintf("/api/v1/matches/%s",op),"{}",400)
    }
    play_request(t,&sv,fmt.tprintf("%s/join",url),"{}",400)
    status:=play_request(t,&sv,url)
    pre:struct {
        active:bool,
        join_code,hub_key,token:string,
    }
    testing.expect(t,json.unmarshal_string(status,&pre,.JSON,context.temp_allocator)==nil &&
        pre.active && pre.token==hub.id_text(q.invite_token) &&
        pre.hub_key==hub.id_text(sv.identity.key))
    code,decoded:=wire.play_code_decode(pre.join_code)
    testing.expect(t,decoded && code.hub_key==transport.Key(sv.identity.key) &&
        base.text_get(code.service[:])==opts.public_play && code.token==q.invite_token)
    a:wire.Play_Admission
    _,ae:=match_play(&sv,q,ip,&a)
    testing.expect(t,ae==.None && a.host_dh==l.host_dh)
    ticket:=a.ticket
    l.current_players=2
    online.match_lease_sign(.Renew,&l,&host)
    _,re:=match_host(&sv,.Renew,&l,p.identity.key,ip)
    testing.expect_value(t,re,authority.Error.None)
    testing.expect(t,match_awaits(&sv,l.host_dh) && match_awaits(&sv,q.guest_dh) && !match_awaits(&sv,{0=9}))
    testing.expect_value(t,match_introduces(&sv.v,q.guest_dh,l.host_dh),transport.Introduction_Right.Direct)
    testing.expect_value(t,match_introduces(&sv.v,{0=9},l.host_dh),transport.Introduction_Right.None)
    _,full:=match_play(&sv,q,ip,&a)
    testing.expect_value(t,full,authority.Error.Too_Large)
    l.current_players,l.guests_allowed=1,0
    online.match_lease_sign(.Renew,&l,&host)
    _,re=match_host(&sv,.Renew,&l,p.identity.key,ip)
    testing.expect_value(t,re,authority.Error.None)
    testing.expect_value(t,match_introduces(&sv.v,q.guest_dh,l.host_dh),transport.Introduction_Right.None)
    _,forbidden:=match_play(&sv,q,ip,&a)
    testing.expect_value(t,forbidden,authority.Error.Unauthorized)
    m.release_id={0=8}
    online.release_manifest_sign(&m,&owner)
    testing.expect_value(t,online.release_publish(&p,&s,&m),kai.Error.None)
    testing.expect(t,strings.contains(play_request(t,&sv,game),hub.id_text(m.release_id)))
    testing.expect(t,strings.contains(play_request(t,&sv,url),hub.id_text(l.release_id)))
    x,xe:=release_get(sv.backing,m.game_id,{},online.Release_Id(l.release_id))
    testing.expect(t,xe==.None && i64(x.pinned_until)>=i64(ticket.expires_at)*1_000_000_000)
    restart :: proc(t:^testing.T,sv:^Rig,p:^remote.Session,folder:string,opts:Options,
                    running:^bool) -> bool {
        remote.session_close(p)
        rig_stop(sv)
        running^=false
        rig_verify_clean(t,folder)
        if !rig_start(t,sv,folder,opts) {return false}
        running^=true
        return testing.expect_value(t,remote.session_open_guest(p,rig_name(sv)),kai.Error.None)
    }
    if !restart(t,&sv,&p,folder,opts,&running) {return}
    play_request(t,&sv,url,"",404)
    online.match_lease_sign(.Announce,&l,&owner)
    _,wrong:=match_host(&sv,.Announce,&l,p.identity.key,ip)
    testing.expect_value(t,wrong,authority.Error.Unauthorized)
    l.guests_allowed=1
    online.match_lease_sign(.Announce,&l,&host)
    recovered,ce:=match_host(&sv,.Announce,&l,p.identity.key,ip)
    testing.expect(t,ce==.None && recovered.invite_token==q.invite_token)
    play_request(t,&sv,url)
    l.revoke=1
    online.match_lease_sign(.Close,&l,&host)
    _,closed:=match_host(&sv,.Close,&l,p.identity.key,ip)
    testing.expect_value(t,closed,authority.Error.None)
    play_request(t,&sv,url,"",404)
    if !restart(t,&sv,&p,folder,opts,&running) {return}
    l.revoke=0
    online.match_lease_sign(.Announce,&l,&host)
    _,gone:=match_host(&sv,.Announce,&l,p.identity.key,ip)
    testing.expect_value(t,gone,authority.Error.Gone)
    hub.server_sweep(sv.server,time.time_add(time.now(),2*time.Hour))
    _,_,swept:=match_read(sv.backing,online.Match_Id(l.match_id))
    testing.expect_value(t,swept,authority.Error.Missing)
    testing.expect_value(t,release_set_visibility(sv.backing,m.game_id,owner.key,
                          .Private),authority.Error.None)
    catalog=play_request(t,&sv,"/api/v1/games")
    testing.expect(t,!strings.contains(catalog,"iVBORw0KGgo="))
    testing.expect(t,!strings.contains(catalog,hub.id_text(m.game_id)))
    testing.expect(t,!strings.contains(catalog,hub.id_text(m.release_id)))
    play_request(t,&sv,download,"",404)
    play_request(t,&sv,game,"",404)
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
    testing.expect_value(t,hub.rate_ip(ip),hub.rate_ip(kai.ip_of(net.parse_address("2001:db8::2"))))
    testing.expect(t,hub.rate_ip(proxy)!=hub.rate_ip(other))
}

@(test)
match_announce_capacity_and_expiry :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-announce")
    sv:Rig
    if !rig_start(t,&sv,folder) {return}
    defer rig_stop(&sv)
    host,studio:=kai.identity_make(),kai.identity_make()
    m:=online.Release_Manifest{game_id={0=1},release_id={0=1},created_at=1,
        publisher=docs_user(t,sv.backing,studio.key,"studio"),
        engine_version={0='1'},net_version=1,visibility=.Public,artifact_count=1}
    m.artifacts[0]={entry={0='a'},size=1,revision={0=1},tree={0=3}}
    testing.expect_value(t,online.release_manifest_sign(&m,&studio),kai.Error.None)
    testing.expect_value(t,release_publish(sv.backing,studio.key,&m),
                         authority.Error.None)
    l:=online.Match_Lease{game_id=([16]u8)(m.game_id),
        release_id=([16]u8)(m.release_id),host_dh={0=1},
        epoch=1,max_players=2,joining_open=1}
    testing.expect_value(t,len(sv.matches.live),1024)
    for i in 0..<512 {
        l.match_id={0=u8(i+1),1=u8((i+1)>>8)}
        online.match_lease_sign(.Announce,&l,&host)
        ip:=kai.ip_of(net.IP4_Address{192,0,2,u8(i/2)})
        _,e:=match_host(&sv,.Announce,&l,host.key,ip)
        if !testing.expect_value(t,e,authority.Error.None) {return}
        if i==1 {
            l.match_id={0=99,1=3}
            online.match_lease_sign(.Announce,&l,&host)
            _,busy:=match_host(&sv,.Announce,&l,host.key,ip)
            testing.expect_value(t,busy,authority.Error.Busy)
        }
    }
    l.match_id={0=99,1=3}
    online.match_lease_sign(.Announce,&l,&host)
    _,full:=match_host(&sv,.Announce,&l,host.key,kai.ip_of(net.IP4_Loopback))
    testing.expect_value(t,full,authority.Error.Busy)
    now:=time.to_unix_seconds(time.now())
    service_sweep(&sv,sv.server,now+100)
    _,_,kept:=match_read(sv.backing,{0=1})
    testing.expect_value(t,kept,authority.Error.None)
    service_sweep(&sv,sv.server,now+4000)
    _,_,gone:=match_read(sv.backing,{0=1})
    testing.expect_value(t,gone,authority.Error.Missing)
    a,b,paired:remote.Session
    for session in ([3]^remote.Session{&a,&b,&paired}) {
        if !testing.expect_value(t,remote.session_open_guest(session,rig_name(&sv)),
                                 kai.Error.None) {return}
    }
    defer remote.session_close(&a)
    defer remote.session_close(&b)
    defer remote.session_close(&paired)
    rig_join(t,&sv,&a,"alice")
    rig_join(t,&sv,&b,"bob")
    if !rig_pair(t,&a,&paired,"Other") {return}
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
        online.match_lease_sign(.Announce,&l,&host)
        _,e:=match_host(&sv,.Announce,&l,c.device,c.ip)
        testing.expect_value(t,e,c.want)
    }
    for i in 0..<16 {
        l.match_id={0=100,1=3}
        online.match_lease_sign(.Announce,&l,&host)
        _,e:=match_host(&sv,.Announce,&l,host.key,kai.ip_of(net.IP4_Loopback))
        testing.expect_value(t,e,i==15?authority.Error.Busy:authority.Error.None)
    }
}

@(test)
public_catalog_pages_newest_first_with_ties_and_new_uploads :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"catalog-pages")
    sv:Rig
    if !rig_start(t,&sv,folder,{http_addr="127.0.0.1:0"}) {return}
    defer rig_stop(&sv)
    owner:=kai.identity_make()
    p:remote.Session
    if !testing.expect_value(t,remote.session_open(&p,rig_name(&sv),owner),kai.Error.None) {return}
    user:=rig_join(t,&sv,&p,"alice")
    defer remote.session_close(&p)
    s,se:=store.open(fmt.tprintf("%s/publisher",folder))
    if !testing.expect_value(t,se,store.Error.None) {return}
    defer store.close(&s)
    publish :: proc(t:^testing.T,p:^remote.Session,s:^store.Store,user:kai.Principal_Id,index:int,stamp:i64) {
        m:=online.Release_Manifest{game_id={0=u8(index)},release_id={0=1},publisher=user,created_at=i64le(stamp),
            engine_version={0='1'},net_version=1,visibility=.Public}
        online.release_sample(t,s,&m,{{"a","game"}})
        testing.expect_value(t,online.release_manifest_sign(&m,&p.identity),kai.Error.None)
        testing.expect_value(t,online.release_publish(p,s,&m),kai.Error.None)
    }
    for i in 1..=102 {publish(t,&p,&s,user,i,i==1?2:1)}
    path :: "/api/v1/games"
    page:online.Public_Catalog
    data:=play_request(t,&sv,path)
    if !testing.expect(t,json.unmarshal(transmute([]u8)data,&page,allocator=context.temp_allocator)==nil &&
                         len(page.games)==100 && online.catalog_cursor_valid(page.next)) {return}
    testing.expect_value(t,page.games[0].game_id,hub.id_text(online.Game_Id{0=1}))
    testing.expect_value(t,page.games[99].game_id,hub.id_text(online.Game_Id{0=4}))
    publish(t,&p,&s,user,103,3)
    data=play_request(t,&sv,fmt.tprintf("%s?after=%s",path,page.next))
    page={}
    if !testing.expect(t,json.unmarshal(transmute([]u8)data,&page,allocator=context.temp_allocator)==nil &&
                         len(page.games)==2 && page.next=="") {return}
    testing.expect_value(t,page.games[0].game_id,hub.id_text(online.Game_Id{0=3}))
    testing.expect_value(t,page.games[1].game_id,hub.id_text(online.Game_Id{0=2}))
    play_request(t,&sv,path+"?after=bad","",400)
}

// However a match ends, its invitations go with it and the invited friend hears of it.
@(test)
ended_matches_take_their_invitations :: proc(t:^testing.T) {
    sv:Rig
    if !rig_start(t,&sv,base.test_folder(t,"match-invites")) {return}
    defer rig_stop(&sv)
    a,b:remote.Session
    for l in ([2]^remote.Session{&a,&b}) {
        if !testing.expect_value(t,remote.session_open_guest(l,rig_name(&sv)),kai.Error.None) {return}
    }
    defer remote.session_close(&a)
    defer remote.session_close(&b)
    alice,bob:=rig_join(t,&sv,&a,"alice"),rig_join(t,&sv,&b,"bob")
    testing.expect_value(t,online.friend_request(&a,"bob"),kai.Error.None)
    testing.expect_value(t,online.friend_respond(&b,alice,true),kai.Error.None)
    if !testing.expect_value(t,online.account_watch(&b),kai.Error.None) {return}
    host,studio:=kai.identity_make(),kai.identity_make()
    m:=online.Release_Manifest{game_id={0=1},release_id={0=1},created_at=1,
        publisher=docs_user(t,sv.backing,studio.key,"studio"),
        engine_version={0='1'},net_version=1,visibility=.Public,artifact_count=1}
    m.artifacts[0]={entry={0='a'},size=1,revision={0=1},tree={0=3}}
    testing.expect_value(t,online.release_manifest_sign(&m,&studio),kai.Error.None)
    testing.expect_value(t,release_publish(sv.backing,studio.key,&m),authority.Error.None)
    ip:=kai.ip_of(net.IP4_Loopback)
    announce :: proc(t:^testing.T,sv:^Rig,l:^online.Match_Lease,host:^kai.Identity,device:kai.Key,
                     id:u8,ip:kai.Ip) {
        l.match_id={0=id}
        online.match_lease_sign(.Announce,l,host)
        _,e:=match_host(sv,.Announce,l,device,ip)
        testing.expect_value(t,e,authority.Error.None)
    }
    l:=online.Match_Lease{game_id={0=1},release_id={0=1},host_dh={0=1},epoch=1,max_players=2,joining_open=1}
    End :: enum u8 {Close,Expire,Replace,Restart}
    for how in End {
        id:=u8(how)+1
        announce(t,&sv,&l,&host,a.identity.key,id,ip)
        testing.expect_value(t,online.friend_match_invite(&a,bob,{0=id},86400),kai.Error.None)
        expect_account_event(t,&b)
        rows,e:=online.friend_invites_poll(&b)
        testing.expectf(t,e==.None && len(rows)==1,"%v: %d invitations before",how,len(rows))
        soon:=time.to_unix_seconds(time.now())+online.MATCH_LEASE_SECONDS+10
        switch how {
        case .Close:
            online.match_lease_sign(.Close,&l,&host)
            _,closed:=match_host(&sv,.Close,&l,a.identity.key,ip)
            testing.expect_value(t,closed,authority.Error.None)
        case .Expire: match_expire(&sv,soon)
        case .Replace:
            for &x in sv.matches.live {if x.id=={0=id} {x.expires=1}}
            announce(t,&sv,&l,&host,a.identity.key,id+100,ip)
        case .Restart:
            for &x in sv.matches.live {x={}}
            // One announced as the sweep runs keeps its invitations.
            service_sweep(&sv,sv.server,1)
            rows,e=online.friend_invites_poll(&b)
            testing.expect(t,e==.None && len(rows)==1)
            service_sweep(&sv,sv.server,soon)
        }
        expect_account_event(t,&b)
        rows,e=online.friend_invites_poll(&b)
        testing.expectf(t,e==.None && len(rows)==0,"%v: %d invitations after",how,len(rows))
    }
}
