package hub

import "core:fmt"
import "core:mem"
import "core:net"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import wire "mirai:net"

@(private="file")
Live_Device :: struct {
    identity:kai.Identity,
    l:remote.Session,
}

@(private="file")
live_device :: proc(t:^testing.T,d:^Live_Device,sv:^Server,loc:=#caller_location) -> bool {
    d.identity=kai.identity_make()
    return testing.expect_value(t,remote.session_open(&d.l,server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port)),d.identity),kai.Error.None,loc)
}

// An org of ana (its admin) with a public repository, ben a writer, cai a
// reader, dan a member of no role, and eve, who is in no org.
@(private="file")
Live_Org :: struct {
    sv:Server,
    org:kai.Org_Id,
    repo:kai.Repo_Id,
    ana,ben,cai,dan,eve:Live_Device,
}

@(private="file")
live_org :: proc(t:^testing.T,x:^Live_Org,name:string) -> bool {
    folder:=base.test_folder(t,name)
    why,ok:=server_start(&x.sv,{root=strings.concatenate({folder,"/server"},context.temp_allocator),host="127.0.0.1",port=-1,open=true})
    if !testing.expectf(t,ok,"the server starts: %s",why) {return false}
    // Each device is opened once the one before is a member: the server seats few guests of one address.
    if !live_device(t,&x.ana,&x.sv) {return false}
    x.org,x.repo=kai.random_id(kai.Org_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.org_create(&x.ana.l,x.org,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&x.ana.l,x.org,{id=x.repo,name="demo",access=.Public}),kai.Error.None)
    joins:=[]struct{d:^Live_Device,role:kai.Role,name:string}{{&x.ben,.Writer,"ben"},{&x.cai,.Reader,"cai"},{&x.dan,.None,"dan"}}
    for j in joins {
        if !live_device(t,j.d,&x.sv) {return false}
        secret,e:=remote.invite_make(&x.ana.l,x.org,j.role,j.name,3600)
        testing.expect_value(t,e,kai.Error.None)
        _,re:=remote.invite_redeem(&j.d.l,x.org,secret,j.name,"pc")
        if !testing.expect_value(t,re,kai.Error.None) {return false}
    }
    return live_device(t,&x.eve,&x.sv)
}

@(private="file")
live_org_close :: proc(x:^Live_Org) {
    for d in ([]^Live_Device{&x.ana,&x.ben,&x.cai,&x.dan,&x.eve}) {remote.session_close(&d.l)}
    server_stop(&x.sv)
}

// The next event of kind on a watching session, within a few seconds.
@(private="file")
live_event :: proc(l:^remote.Session,kind:kai.Event_Kind) -> (event:remote.Event,ok:bool) {
    started:=time.tick_now()
    for time.tick_since(started)<5*time.Second {
        e,error:=remote.event_wait(l,100*time.Millisecond)
        if error!=.None {return}
        if e.kind==kind {return e,true}
    }
    return
}

@(test)
session_visibility_and_join_enforce_per_repo_roles :: proc(t:^testing.T) {
    x:=new(Live_Org)
    defer free(x)
    ok:=live_org(t,x,"kai-live-roles")
    defer live_org_close(x)
    if !ok {return}
    revision:=kai.Revision{1=7}
    dh:=[32]u8{0=9}
    lan:=remote.live_candidate(wire.address_ip4(192,168,1,20,40000))

    // A session lives on a watching connection of who writes in the repository.
    testing.expect_value(t,remote.live_open(&x.ana.l,x.org,x.repo,revision,dh,{lan}),kai.Error.Invalid_Argument)
    testing.expect_value(t,remote.watch(&x.cai.l,x.org),kai.Error.None)
    testing.expect_value(t,remote.live_open(&x.cai.l,x.org,x.repo,revision,dh,{lan}),kai.Error.Unauthorized)
    testing.expect_value(t,remote.watch(&x.ana.l,x.org),kai.Error.None)
    testing.expect_value(t,remote.live_open(&x.ana.l,x.org,x.repo,revision,dh,{lan}),kai.Error.None)
    if e,seen:=live_event(&x.cai.l,.Sessions);testing.expect(t,seen,"a reader is told a session opened") {
        testing.expect(t,e.repo==x.repo)
    }

    // A reader sees it; a member of no role and who is in no org see nothing, even of a public repository.
    list,le:=remote.live_list(&x.cai.l,x.org,{})
    testing.expect(t,le==.None && len(list)==1 && list[0].host==x.ana.identity.key && list[0].revision==revision && list[0].repo==x.repo,"a reader lists the session")
    list,le=remote.live_list(&x.dan.l,x.org,x.repo)
    testing.expect(t,le==.None && len(list)==0,"a member of no role lists nothing")
    _,le=remote.live_list(&x.eve.l,x.org,{})
    testing.expect_value(t,le,kai.Error.Unauthorized)
    _,de:=remote.live_join(&x.dan.l,x.org,x.repo,x.ana.identity.key,dh,nil)
    testing.expect_value(t,de,kai.Error.Unauthorized)
    _,ee:=remote.live_join(&x.eve.l,x.org,x.repo,x.ana.identity.key,dh,nil)
    testing.expect_value(t,ee,kai.Error.Unauthorized)
    _,me:=remote.live_join(&x.cai.l,x.org,x.repo,x.ben.identity.key,dh,nil)
    testing.expect_value(t,me,kai.Error.Missing)

    // The reader joins as a reader, and each end is told the other's key and where it is reached.
    guest_dh:=[32]u8{0=5}
    guest_lan:=remote.live_candidate(wire.address_ip4(192,168,1,30,41000))
    host,je:=remote.live_join(&x.cai.l,x.org,x.repo,x.ana.identity.key,guest_dh,{guest_lan})
    if testing.expect_value(t,je,kai.Error.None) {
        testing.expect(t,host.role==.Reader && host.dh==dh && host.revision==revision,"the guest learns its role and the host's key")
        testing.expect(t,host.count>=1 && host.candidates[0]==lan,"both on one address: the host's own network comes first")
    }
    if e,seen:=live_event(&x.ana.l,.Session_Meet);testing.expect(t,seen,"the host meets the guest") {
        g:=e.guest
        testing.expect(t,g.key==x.cai.identity.key && g.role==.Reader && g.dh==guest_dh && g.count>=1 && g.candidates[0]==guest_lan,"the host learns the guest's key, role and network")
    }

    // A reader removed from the org lists nothing more.
    testing.expect_value(t,remote.member_remove(&x.ana.l,x.org,x.cai.identity.key),kai.Error.None)
    _,le=remote.live_list(&x.cai.l,x.org,{})
    testing.expect_value(t,le,kai.Error.Unauthorized)

    // The session ends with the host's connection, and who reads the repository is told.
    testing.expect_value(t,remote.watch(&x.ben.l,x.org),kai.Error.None)
    remote.session_close(&x.ana.l)
    _,seen:=live_event(&x.ben.l,.Sessions)
    testing.expect(t,seen,"a writer is told the session ended")
    list,le=remote.live_list(&x.ben.l,x.org,x.repo)
    testing.expect(t,le==.None && len(list)==0,"no session is left")
}

// The connections of key that watch the org, as presence lists them to l; -1 when it lists no key.
@(private="file")
online :: proc(t:^testing.T,l:^remote.Session,x:^Live_Org,key:kai.Key,loc:=#caller_location) -> int {
    list,e:=remote.presence(l,x.org,x.repo)
    if !testing.expect_value(t,e,kai.Error.None,loc) {return -1}
    for p in list {
        if p.key==key {return int(p.connections)}
    }
    return -1
}

// The next Presence event about key, within a few seconds.
@(private="file")
presence_event :: proc(l:^remote.Session,key:kai.Key) -> bool {
    started:=time.tick_now()
    for time.tick_since(started)<5*time.Second {
        e,error:=remote.event_wait(l,100*time.Millisecond)
        if error!=.None {return false}
        if e.kind==.Presence && e.from==key {return true}
    }
    return false
}

@(test)
presence_follows_every_connection_of_a_device_and_roles_in_the_repository :: proc(t:^testing.T) {
    x:=new(Live_Org)
    defer free(x)
    ok:=live_org(t,x,"kai-live-presence")
    defer live_org_close(x)
    if !ok {return}
    testing.expect_value(t,remote.watch(&x.cai.l,x.org),kai.Error.None)

    // Who has a role of its own in the repository is listed, offline until it watches; nobody else asks.
    testing.expect_value(t,online(t,&x.cai.l,x,x.ana.identity.key),0)
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),0)
    testing.expect_value(t,online(t,&x.cai.l,x,x.dan.identity.key),-1)
    testing.expect_value(t,online(t,&x.cai.l,x,x.cai.identity.key),-1)
    _,de:=remote.presence(&x.dan.l,x.org,x.repo)
    testing.expect_value(t,de,kai.Error.Unauthorized)
    _,ee:=remote.presence(&x.eve.l,x.org,x.repo)
    testing.expect_value(t,ee,kai.Error.Unauthorized)
    _,ze:=remote.presence(&x.cai.l,x.org,{})
    testing.expect_value(t,ze,kai.Error.Invalid_Argument)

    // A device is online from its first watching connection to its last.
    second:remote.Session
    defer remote.session_close(&second)
    testing.expect_value(t,remote.session_open(&second,server_name(&x.sv,fmt.tprintf("127.0.0.1:%d",x.sv.port)),x.ben.identity),kai.Error.None)
    testing.expect_value(t,remote.watch(&x.ben.l,x.org),kai.Error.None)
    testing.expect(t,presence_event(&x.cai.l,x.ben.identity.key),"a watcher is told the device went online")
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),1)
    testing.expect_value(t,remote.watch(&second,x.org),kai.Error.None)
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),2)
    remote.session_close(&x.ben.l)
    for k:=0;k<100 && online(t,&x.cai.l,x,x.ben.identity.key)!=1;k+=1 {time.sleep(10*time.Millisecond)}
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),1)
    remote.session_close(&second)
    testing.expect(t,presence_event(&x.cai.l,x.ben.identity.key),"a watcher is told the device went offline with its last connection")
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),0)

    // It comes back online as it connects again.
    if !live_device_again(t,&x.ben,&x.sv) {return}
    testing.expect_value(t,remote.watch(&x.ben.l,x.org),kai.Error.None)
    testing.expect(t,presence_event(&x.cai.l,x.ben.identity.key),"a device that connects again is online")
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),1)

    // A role of its own in the repository lists a member of no role in the org, who may then be sent a note; a role
    // the repository takes away leaves it out.
    testing.expect_value(t,remote.watch(&x.dan.l,x.org),kai.Error.None)
    _,ne:=remote.note(&x.cai.l,x.org,x.dan.identity.key,{1})
    testing.expect_value(t,ne,kai.Error.Unauthorized)
    roles:=make([dynamic]authority.Repo_Role,context.temp_allocator)
    append(&roles,authority.Repo_Role{x.dan.identity.key,.Writer})
    testing.expect_value(t,remote.repo_set(&x.ana.l,x.org,{id=x.repo,name="demo",access=.Public,roles=roles}),kai.Error.None)
    testing.expect_value(t,online(t,&x.cai.l,x,x.dan.identity.key),1)
    delivered,ne2:=remote.note(&x.cai.l,x.org,x.dan.identity.key,{1})
    testing.expect(t,ne2==.None && delivered==1,"a member who works in a repository of the sender takes its note")
    testing.expect_value(t,online(t,&x.dan.l,x,x.cai.identity.key),1)
    testing.expect_value(t,remote.member_set(&x.ana.l,x.org,{key=x.ben.identity.key,role=.None,name="ben",device="pc"}),kai.Error.None)
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),-1)
}

// Opens d's session again with the identity it has.
@(private="file")
live_device_again :: proc(t:^testing.T,d:^Live_Device,sv:^Server,loc:=#caller_location) -> bool {
    return testing.expect_value(t,remote.session_open(&d.l,server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port)),d.identity),kai.Error.None,loc)
}

// A datagram to the echo and its answer, if one came within wait.
@(private="file")
echo_ask :: proc(socket:net.UDP_Socket,to:net.Endpoint,bytes:[]u8,wait:=300*time.Millisecond) -> (answer:[64]u8,n:int) {
    if bytes!=nil {net.send_udp(socket,bytes,to)}
    net.set_option(socket,.Receive_Timeout,wait)
    got,_,e:=net.recv_udp(socket,answer[:])
    if e!=nil {return {},0}
    return answer,got
}

@(test)
udp_probe_binds_observed_endpoint_and_ignores_unknown_tokens :: proc(t:^testing.T) {
    x:=new(Live_Org)
    defer free(x)
    ok:=live_org(t,x,"kai-live-echo")
    defer live_org_close(x)
    if !ok {return}
    token,te:=remote.echo_token(&x.ben.l,x.org)
    if !testing.expect_value(t,te,kai.Error.None) {return}
    _,oe:=remote.echo_token(&x.eve.l,x.org)
    testing.expect_value(t,oe,kai.Error.Unauthorized)
    socket,se:=net.make_bound_udp_socket(net.IP4_Loopback,0)
    if !testing.expect(t,se==nil) {return}
    defer net.close(socket)
    bound,_:=net.bound_endpoint(socket)
    server:=net.Endpoint{net.IP4_Loopback,x.sv.port}
    probe:[kai.ECHO_BYTES]u8
    copy(probe[:],kai.ECHO_PROBE)
    copy(probe[5:],token[:])

    // What is not a probe of a token the server gave is answered with nothing.
    wrong:=probe
    wrong[0]='X'
    unknown:=probe
    unknown[20]~=1
    zero:[kai.ECHO_BYTES]u8
    copy(zero[:],kai.ECHO_PROBE)
    hostile:=[][]u8{probe[:20],wrong[:],unknown[:],zero[:],transmute([]u8)strings.repeat("A",1200,context.temp_allocator)}
    for h in hostile {
        _,n:=echo_ask(socket,server,h)
        testing.expectf(t,n==0,"%d bytes answer what is no probe",n)
    }

    // A probe is answered with as many bytes, and the server keeps where it came from.
    answer,n:=echo_ask(socket,server,probe[:],time.Second)
    testing.expect(t,n==kai.ECHO_BYTES && string(answer[:5])==kai.ECHO_REPLY && mem.compare(answer[5:n],token[:])==0,"the echo answers its token")
    sync.mutex_lock(&x.sv.lock)
    seen:kai.Session_Candidate
    for &slot in x.sv.slots {
        if slot.live.token==token {seen=slot.live.echoed}
    }
    sync.mutex_unlock(&x.sv.lock)
    testing.expect(t,int(seen.port)==bound.port && seen.ip[15]==1 && seen.ip[10]==0xff,"the slot keeps the address its UDP came from")

    // One address is answered ECHO_RATE times a second at most.
    time.sleep(1100*time.Millisecond)
    for _ in 0..<3*ECHO_RATE {net.send_udp(socket,probe[:],server)}
    answers:=0
    for {
        _,got:=echo_ask(socket,server,nil,200*time.Millisecond)
        if got==0 {break}
        answers+=1
    }
    testing.expectf(t,answers>0 && answers<=ECHO_RATE,"%d answers to a burst",answers)

    // A token past its time is answered with nothing.
    sync.mutex_lock(&x.sv.lock)
    for &slot in x.sv.slots {
        if slot.live.token==token {slot.live.token_until=time.tick_now()}
    }
    sync.mutex_unlock(&x.sv.lock)
    time.sleep(1100*time.Millisecond)
    _,n=echo_ask(socket,server,probe[:])
    testing.expect_value(t,n,0)

    // The probe of a session's transport hears the echo through the UDP of that session.
    token,te=remote.echo_token(&x.ben.l,x.org)
    udp:wire.Udp
    if !testing.expect(t,wire.udp_open(&udp,wire.address_ip4(127,0,0,1,0))) {return}
    defer wire.udp_close(&udp)
    lu:remote.Live_Udp
    tr:=remote.live_transport(&lu,wire.udp_transport(&udp))
    Reader :: struct {tr:wire.Transport,stop:bool,other:int}
    reader:=Reader{tr=tr}
    th:=thread.create_and_start_with_poly_data(&reader,proc(r:^Reader) {
        incoming:[4][wire.PACKET_BYTES]u8
        for !sync.atomic_load(&r.stop) {
            batch:[4]wire.Datagram
            for &d,k in batch {d.bytes=incoming[k][:]}
            sync.atomic_add(&r.other,r.tr.receive(r.tr.data,batch[:]))
            time.sleep(time.Millisecond)
        }
    })
    echoed:=remote.live_probe(&lu,remote.live_echo_address(&x.ben.l),token)
    sync.atomic_store(&reader.stop,true)
    thread.join(th)
    thread.destroy(th)
    testing.expect(t,echoed,"the session's transport hears the echo")
    testing.expect_value(t,sync.atomic_load(&reader.other),0)
}

@(test)
session_requests_and_meetings_refuse_hostile_bytes :: proc(t:^testing.T) {
    // Meetings the server never sends are not read.
    good:=kai.writer_make(context.temp_allocator)
    kai.write_value(&good,kai.Repo_Id{1=1})
    kai.write_value(&good,kai.Key{1=2})
    kai.write_value(&good,u8(kai.Role.Writer))
    kai.write_value(&good,[32]u8{3=3})
    kai.write_value(&good,u8(1))
    kai.write_value(&good,kai.Session_Candidate{port=9})
    p:remote.Live_Peer
    testing.expect(t,remote.live_meet_parse(good.data[:],&p) && p.role==.Writer && p.count==1,"a meeting reads")
    bytes:=good.data[:]
    testing.expect(t,!remote.live_meet_parse(bytes[:len(bytes)-1],&p),"a short meeting")
    longer:=make([]u8,len(bytes)+1,context.temp_allocator)
    copy(longer,bytes)
    testing.expect(t,!remote.live_meet_parse(longer,&p),"a longer meeting")
    role:=make([]u8,len(bytes),context.temp_allocator)
    copy(role,bytes)
    role[16+32]=9
    testing.expect(t,!remote.live_meet_parse(role,&p),"a role past Admin")
    count:=make([]u8,len(bytes),context.temp_allocator)
    copy(count,bytes)
    count[16+32+1+32]=200
    testing.expect(t,!remote.live_meet_parse(count,&p),"more candidates than any end has")

    // Requests that do not parse end the connection.
    x:=new(Live_Org)
    defer free(x)
    ok:=live_org(t,x,"kai-live-hostile")
    defer live_org_close(x)
    if !ok {return}
    bodies:=[]struct{kind:kai.Msg,body:[]u8}{
        {.Session_Open,make([]u8,16+16+32+32,context.temp_allocator)},  // no count
        {.Session_Join,make([]u8,16+16+32+32+32+1+1,context.temp_allocator)}, // a count it does not carry
        {.Session_List,make([]u8,16+15,context.temp_allocator)},
        {.Session_Close,make([]u8,16+1,context.temp_allocator)},
        {.Session_Echo_Token,make([]u8,16+3,context.temp_allocator)},
    }
    bodies[1].body[16+16+32+32]=1
    for b in bodies {
        d:Live_Device
        if !live_device(t,&d,&x.sv) {return}
        head:=[4]u8{1,0,0,0}
        kai.conn_send(d.l.c,b.kind,head[:],b.body)
        _,_,e:=remote.org_read(&d.l,x.org)
        testing.expectf(t,e==.Unreachable,"%v that does not parse ends the connection: %v",b.kind,e)
        remote.session_close(&d.l)
    }
}
