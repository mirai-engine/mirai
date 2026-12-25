package hub

import "core:fmt"
import "core:sync"
import "core:testing"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:transport"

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

// A team of ana (its admin) with a public repository, ben a writer, cai a
// reader, dan a member of no role, and eve, who is in no team.
Live_Team :: struct {
    sv:Server,
    team:kai.Team_Id,
    repo:kai.Repo_Id,
    ana,ben,cai,dan,eve:Live_Device,
}

live_team :: proc(t:^testing.T,x:^Live_Team,name:string,relay:=false) -> bool {
    folder:=base.test_folder(t,name)
    why,ok:=server_start(&x.sv,{root=rig_root(folder),host="127.0.0.1",port=-1,open=true,
                                relay_rate=relay?RELAY_TOTAL:0})
    if !testing.expectf(t,ok,"the server starts: %s",why) {return false}
    // Each device is opened once the one before is a member: the server seats few guests of one address.
    if !live_device(t,&x.ana,&x.sv) {return false}
    x.team,x.repo=kai.random_id(kai.Team_Id),kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.team_create(&x.ana.l,x.team,"studio","ana","desk",{}),kai.Error.None)
    testing.expect_value(t,remote.repo_set(&x.ana.l,x.team,{id=x.repo,name="demo",access=.Public}),kai.Error.None)
    joins:=[]struct{d:^Live_Device,role:kai.Role,name:string}{{&x.ben,.Writer,"ben"},{&x.cai,.Reader,"cai"},{&x.dan,.None,"dan"}}
    for j in joins {
        if !live_device(t,j.d,&x.sv) {return false}
        secret,e:=remote.invite_make(&x.ana.l,x.team,j.role,j.name,3600)
        testing.expect_value(t,e,kai.Error.None)
        _,re:=remote.invite_redeem(&j.d.l,x.team,secret,j.name,"pc")
        if !testing.expect_value(t,re,kai.Error.None) {return false}
    }
    return live_device(t,&x.eve,&x.sv)
}

live_team_close :: proc(x:^Live_Team) {
    for d in ([]^Live_Device{&x.ana,&x.ben,&x.cai,&x.dan,&x.eve}) {remote.session_close(&d.l)}
    server_stop(&x.sv)
}

// The next event of kind on a watching session, within a few seconds.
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
    x:=new(Live_Team)
    defer free(x)
    ok:=live_team(t,x,"kai-live-roles")
    defer live_team_close(x)
    if !ok {return}
    revision:=kai.Revision{1=7}
    node:=transport.Key{0=9}

    // A session lives on a watching connection of who writes in the repository.
    testing.expect_value(t,remote.live_open(&x.ana.l,x.team,x.repo,revision,node),kai.Error.Invalid_Argument)
    testing.expect_value(t,remote.watch(&x.cai.l,x.team),kai.Error.None)
    testing.expect_value(t,remote.live_open(&x.cai.l,x.team,x.repo,revision,node),kai.Error.Unauthorized)
    testing.expect_value(t,remote.watch(&x.ana.l,x.team),kai.Error.None)
    testing.expect_value(t,remote.live_open(&x.ana.l,x.team,x.repo,revision,node),kai.Error.None)
    if e,seen:=live_event(&x.cai.l,.Sessions);testing.expect(t,seen,"a reader is told a session opened") {
        testing.expect(t,e.repo==x.repo)
    }

    // A reader sees it; a member of no role and who is in no team see nothing, even of a public repository.
    list,le:=remote.live_list(&x.cai.l,x.team,{})
    testing.expect(t,le==.None && len(list)==1 && list[0].host==x.ana.identity.key && list[0].revision==revision && list[0].repo==x.repo && list[0].node==node,"a reader lists the session")
    list,le=remote.live_list(&x.dan.l,x.team,x.repo)
    testing.expect(t,le==.None && len(list)==0,"a member of no role lists nothing")
    _,le=remote.live_list(&x.eve.l,x.team,{})
    testing.expect_value(t,le,kai.Error.Unauthorized)
    _,de:=remote.live_join(&x.dan.l,x.team,x.repo,x.ana.identity.key,node)
    testing.expect_value(t,de,kai.Error.Unauthorized)
    _,ee:=remote.live_join(&x.eve.l,x.team,x.repo,x.ana.identity.key,node)
    testing.expect_value(t,ee,kai.Error.Unauthorized)
    _,me:=remote.live_join(&x.cai.l,x.team,x.repo,x.ben.identity.key,node)
    testing.expect_value(t,me,kai.Error.Missing)

    // The reader joins as a reader, and each end is told the other's key and its node.
    guest_node:=transport.Key{0=5}
    host,je:=remote.live_join(&x.cai.l,x.team,x.repo,x.ana.identity.key,guest_node)
    if testing.expect_value(t,je,kai.Error.None) {
        testing.expect(t,host.role==.Reader && host.node==node && host.revision==revision,"the guest learns its role and the host's node")
    }
    if e,seen:=live_event(&x.ana.l,.Session_Meet);testing.expect(t,seen,"the host meets the guest") {
        g:=e.guest
        testing.expect(t,g.key==x.cai.identity.key && g.role==.Reader && g.node==guest_node,"the host learns the guest's key, role and node")
    }

    // A reader removed from the team lists nothing more.
    testing.expect_value(t,remote.member_remove(&x.ana.l,x.team,x.cai.identity.key),kai.Error.None)
    _,le=remote.live_list(&x.cai.l,x.team,{})
    testing.expect_value(t,le,kai.Error.Unauthorized)

    // The session ends with the host's connection, and who reads the repository is told.
    testing.expect_value(t,remote.watch(&x.ben.l,x.team),kai.Error.None)
    remote.session_close(&x.ana.l)
    _,seen:=live_event(&x.ben.l,.Sessions)
    testing.expect(t,seen,"a writer is told the session ended")
    list,le=remote.live_list(&x.ben.l,x.team,x.repo)
    testing.expect(t,le==.None && len(list)==0,"no session is left")
}

// The server introduces a guest to the host it joined, and to nobody else,
// until either leaves: the session closes or is another, the guest joins
// another, a watch or a connection ends, or a role is taken away.
@(test)
an_introduction_lasts_as_long_as_guest_and_host_may_meet :: proc(t:^testing.T) {
    x:=new(Live_Team)
    defer free(x)
    ok:=live_team(t,x,"kai-live-introduced",true)
    defer live_team_close(x)
    if !ok {return}
    h,g,other:=&x.ana.l,&x.cai.l,&x.ben.l
    team:=x.team
    host,guest,second:=transport.Key{1=3},transport.Key{1=5},transport.Key{1=6}
    // Whom the server introduces now, of the guests.
    met :: proc(x:^Live_Team,host:transport.Key,guests:..transport.Key) -> bool {
        sync.mutex_guard(&x.sv.link.lock)
        for g in guests {
            if x.sv.link.meets[{g,host}]!=.Relayed {return false}
        }
        return len(x.sv.link.meets)==len(guests)
    }
    join :: proc(t:^testing.T,x:^Live_Team,l:^remote.Session,node:transport.Key,want:=kai.Error.None,loc:=#caller_location) {
        _,e:=remote.live_join(l,x.team,x.repo,x.ana.identity.key,node)
        testing.expect_value(t,e,want,loc)
    }
    for s in ([]^remote.Session{h,g}) {
        if !testing.expect_value(t,remote.watch(s,team),kai.Error.None) {return}
    }
    if !testing.expect_value(t,remote.live_open(h,team,x.repo,{2=9},host),kai.Error.None) {return}
    testing.expect(t,met(x,host),"a session open introduces nobody")
    join(t,x,other,second,.Invalid_Argument)
    testing.expect(t,met(x,host),"who does not watch the team is not introduced")
    join(t,x,g,guest)
    testing.expect(t,met(x,host,guest))
    testing.expect_value(t,remote.watch(other,team),kai.Error.None)
    // Read now, so the next one of this member is of its connection's end.
    testing.expect(t,presence_event(h,x.ben.identity.key))
    join(t,x,other,second)
    testing.expect(t,met(x,host,guest,second))
    // It joins again from another node, which takes the place of the first.
    join(t,x,g,{1=7})
    testing.expect(t,met(x,host,second,{1=7}))
    join(t,x,g,guest)
    // Another revision of the same session changes nothing.
    testing.expect_value(t,remote.live_open(h,team,x.repo,{2=10},host),kai.Error.None)
    testing.expect(t,met(x,host,guest,second))
    testing.expect_value(t,remote.live_close(h,team),kai.Error.None)
    testing.expect(t,met(x,host),"a session that closed introduces nobody")
    join(t,x,g,guest,.Missing)
    testing.expect_value(t,remote.live_open(h,team,x.repo,{2=10},host),kai.Error.None)
    testing.expect(t,met(x,host),"nor does the next one before it is joined")
    join(t,x,g,guest)
    join(t,x,other,second)
    testing.expect_value(t,remote.member_remove(h,team,x.cai.identity.key),kai.Error.None)
    testing.expect(t,met(x,host,second),"who left the team is let go")
    remote.session_close(other)
    // The first event may still be of its arrival.
    left:=false
    for !left && presence_event(h,x.ben.identity.key) {left=met(x,host)}
    testing.expect(t,left,"and whose connection ended")
    // A host that opens on another node is another session.
    if !live_device_again(t,&x.ben,&x.sv) {return}
    testing.expect_value(t,remote.watch(other,team),kai.Error.None)
    join(t,x,other,second)
    testing.expect_value(t,remote.live_open(h,team,x.repo,{2=10},{1=4}),kai.Error.None)
    testing.expect(t,met(x,{1=4}))
}

// The connections of key that watch the team, as presence lists them to l; -1 when it lists no key.
@(private="file")
online :: proc(t:^testing.T,l:^remote.Session,x:^Live_Team,key:kai.Key,loc:=#caller_location) -> int {
    list,e:=remote.presence(l,x.team,x.repo)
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
    x:=new(Live_Team)
    defer free(x)
    ok:=live_team(t,x,"kai-live-presence")
    defer live_team_close(x)
    if !ok {return}
    testing.expect_value(t,remote.watch(&x.cai.l,x.team),kai.Error.None)

    // Who has a role of its own in the repository is listed, offline until it watches; nobody else asks.
    testing.expect_value(t,online(t,&x.cai.l,x,x.ana.identity.key),0)
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),0)
    testing.expect_value(t,online(t,&x.cai.l,x,x.dan.identity.key),-1)
    testing.expect_value(t,online(t,&x.cai.l,x,x.cai.identity.key),-1)
    _,de:=remote.presence(&x.dan.l,x.team,x.repo)
    testing.expect_value(t,de,kai.Error.Unauthorized)
    _,ee:=remote.presence(&x.eve.l,x.team,x.repo)
    testing.expect_value(t,ee,kai.Error.Unauthorized)
    _,ze:=remote.presence(&x.cai.l,x.team,{})
    testing.expect_value(t,ze,kai.Error.Invalid_Argument)

    // A device is online from its first watching connection to its last.
    second:remote.Session
    defer remote.session_close(&second)
    testing.expect_value(t,remote.session_open(&second,server_name(&x.sv,fmt.tprintf("127.0.0.1:%d",x.sv.port)),x.ben.identity),kai.Error.None)
    testing.expect_value(t,remote.watch(&x.ben.l,x.team),kai.Error.None)
    testing.expect(t,presence_event(&x.cai.l,x.ben.identity.key),"a watcher is told the device went online")
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),1)
    testing.expect_value(t,remote.watch(&second,x.team),kai.Error.None)
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),2)
    remote.session_close(&x.ben.l)
    for k:=0;k<100 && online(t,&x.cai.l,x,x.ben.identity.key)!=1;k+=1 {time.sleep(10*time.Millisecond)}
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),1)
    remote.session_close(&second)
    testing.expect(t,presence_event(&x.cai.l,x.ben.identity.key),"a watcher is told the device went offline with its last connection")
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),0)

    // It comes back online as it connects again.
    if !live_device_again(t,&x.ben,&x.sv) {return}
    testing.expect_value(t,remote.watch(&x.ben.l,x.team),kai.Error.None)
    testing.expect(t,presence_event(&x.cai.l,x.ben.identity.key),"a device that connects again is online")
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),1)

    // A role of its own in the repository lists a member of no role in the team, who may then be sent a note; a role
    // the repository takes away leaves it out.
    testing.expect_value(t,remote.watch(&x.dan.l,x.team),kai.Error.None)
    _,ne:=remote.note(&x.cai.l,x.team,x.dan.identity.key,{1})
    testing.expect_value(t,ne,kai.Error.Unauthorized)
    roles:=make([dynamic]authority.Repo_Role,context.temp_allocator)
    append(&roles,authority.Repo_Role{x.dan.identity.key,.Writer})
    testing.expect_value(t,remote.repo_set(&x.ana.l,x.team,{id=x.repo,name="demo",access=.Public,roles=roles}),kai.Error.None)
    testing.expect_value(t,online(t,&x.cai.l,x,x.dan.identity.key),1)
    delivered,ne2:=remote.note(&x.cai.l,x.team,x.dan.identity.key,{1})
    testing.expect(t,ne2==.None && delivered==1,"a member who works in a repository of the sender takes its note")
    testing.expect_value(t,online(t,&x.dan.l,x,x.cai.identity.key),1)
    testing.expect_value(t,remote.member_set(&x.ana.l,x.team,{key=x.ben.identity.key,role=.None,name="ben",device="pc"}),kai.Error.None)
    testing.expect_value(t,online(t,&x.cai.l,x,x.ben.identity.key),-1)
}

// Opens d's session again with the identity it has.
@(private="file")
live_device_again :: proc(t:^testing.T,d:^Live_Device,sv:^Server,loc:=#caller_location) -> bool {
    return testing.expect_value(t,remote.session_open(&d.l,server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port)),d.identity),kai.Error.None,loc)
}

@(test)
session_requests_and_meetings_refuse_hostile_bytes :: proc(t:^testing.T) {
    // Meetings the server never sends are not read.
    good:=kai.writer_make(context.temp_allocator)
    kai.write_value(&good,kai.Repo_Id{1=1})
    kai.write_value(&good,kai.Key{1=2})
    kai.write_value(&good,u8(kai.Role.Writer))
    kai.write_value(&good,transport.Key{3=3})
    p:remote.Live_Peer
    testing.expect(t,remote.live_meet_parse(good.data[:],&p) && p.role==.Writer && p.node=={3=3},"a meeting reads")
    bytes:=good.data[:]
    testing.expect(t,!remote.live_meet_parse(bytes[:len(bytes)-1],&p),"a short meeting")
    longer:=make([]u8,len(bytes)+1,context.temp_allocator)
    copy(longer,bytes)
    testing.expect(t,!remote.live_meet_parse(longer,&p),"a longer meeting")
    role:=make([]u8,len(bytes),context.temp_allocator)
    copy(role,bytes)
    role[16+32]=9
    testing.expect(t,!remote.live_meet_parse(role,&p),"a role past Admin")
    for &b in role[16+32+1:] {b=0}
    role[16+32]=1
    testing.expect(t,!remote.live_meet_parse(role,&p),"a guest on no node")

    // Requests that do not parse end the connection.
    x:=new(Live_Team)
    defer free(x)
    ok:=live_team(t,x,"kai-live-hostile")
    defer live_team_close(x)
    if !ok {return}
    bodies:=[]struct{kind:kai.Msg,body:[]u8}{
        {.Session_Open,make([]u8,16+16+32+31,context.temp_allocator)},
        {.Session_Open,make([]u8,16+16+32+32+1,context.temp_allocator)},
        {.Session_Join,make([]u8,16+16+32+32+1,context.temp_allocator)},
        {.Session_List,make([]u8,16+15,context.temp_allocator)},
        {.Session_Close,make([]u8,16+1,context.temp_allocator)},
    }
    for b in bodies {
        d:Live_Device
        if !live_device(t,&d,&x.sv) {return}
        head:=[4]u8{1,0,0,0}
        kai.conn_send(d.l.c,b.kind,head[:],b.body)
        _,_,e:=remote.team_read(&d.l,x.team)
        testing.expectf(t,e==.Unreachable,"%v that does not parse ends the connection: %v",b.kind,e)
        remote.session_close(&d.l)
    }
}
