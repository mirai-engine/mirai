package editor

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:sync"
import "core:time"
import "mirai:asset"
import ka "mirai:cook/kai"
import "mirai:cook/workspace"
import "mirai:core"
import "mirai:editor/api"
import "mirai:editor/history"
import "mirai:host"
import vcs "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/authority"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"
import "mirai:transport"
import "mirai:ui"

// An editor of a live session over a simulated network: its project at its
// root, its assets under assets/, and a store of its own with its device key.
@(private="file")
Live_End :: struct {
    using f:Prefab_Fixture,
    key:vcs.Key,
    seed:transport.Key, // of the device
    wall:Live_Wall,
}

// Real UDP that a test closes to everybody but the team's server.
@(private="file")
Live_Wall :: struct {
    udp:transport.Udp,
    inner:transport.Transport,
    server:u16,
    closed:bool,  // what it sends to others is lost
    refused:u16,  // what comes from this port is lost
    dropped:int,
}

@(private="file")
live_wall :: proc(t:^testing.T,x:^Live_Wall,sv:^hub.Server) -> transport.Transport {
    if !testing.expect(t,transport.udp_open(&x.udp,transport.address_ip4(127,0,0,1,0))) {return {}}
    x.inner,x.server=transport.udp_transport(&x.udp),u16(sv.port)
    return {x,proc(data:rawptr,batch:[]transport.Datagram) {
        x:=(^Live_Wall)(data)
        for d,i in batch {
            if !x.closed || d.address.port==x.server {x.inner.send(x.inner.data,batch[i:][:1])}
        }
    },proc(data:rawptr,batch:[]transport.Datagram) -> (count:int) {
        x:=(^Live_Wall)(data)
        count=x.inner.receive(x.inner.data,batch)
        for i:=0;i<count; {
            if x.refused==0 || batch[i].address.port!=x.refused {i+=1;continue}
            x.dropped+=1
            count-=1
            batch[i],batch[count]=batch[count],batch[i]
        }
        return
    }}
}

@(private="file")
live_end_init :: proc(t:^testing.T,e:^Live_End,name:string) -> bool {
    if !prefab_fixture_init(t,&e.f,name) {return false}
    assets:=fmt.aprintf("%s/assets",e.root)
    os.make_directory_all(assets)
    asset.registry_destroy(&e.assets.registry)
    asset.registry_init(&e.assets.registry,assets)
    e.s.assets_root=assets
    e.s.project_root=e.root
    e.s.has_project=true
    opened,error:=store.open(base.test_folder(t,fmt.tprintf("%s-store",name)))
    if !testing.expect_value(t,error,store.Error.None) {return false}
    e.s.store=opened
    machine:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&machine,&e.s.store),vcs.Error.None) {return false}
    e.key,e.seed=machine.identity.key,transport.Key(machine.identity.seed)
    remote.machine_close(&machine)
    w:=edited_world(&e.s)
    core.world_settle(w)
    history.edits_rebase(&e.edits,w)
    return true
}

@(private="file")
live_end_destroy :: proc(e:^Live_End) {
    collab_close(&e.s)
    store.close(&e.s.store)
    delete(e.s.assets_root)
    transport.udp_close(&e.wall.udp)
    prefab_fixture_destroy(&e.f)
}

@(private="file")
Live_Net :: struct {
    sim:transport.Sim_Network,
    now:f64,
    clock:time.Tick, // set: on real UDP and wall time, as the server and its threads are
    host,guest:^Live_End,
    frame:mem.Arena,
    frame_bytes:[]u8,
}

// A host and a guest the team's server introduced to each other: the host's
// thread found the guest of role, the guest's the host, at the host's place
// on the network. No thread speaks with a server. With one the two are on real
// UDP, each behind its wall.
@(private="file")
live_net_init :: proc(t:^testing.T,n:^Live_Net,host,guest:^Live_End,name:string,role:vcs.Role,sv:^hub.Server=nil) -> bool {
    if !testing.expect(t,transport.sim_init(&n.sim,2,5)) {return false}
    n.frame_bytes=make([]u8,16<<20)
    mem.arena_init(&n.frame,n.frame_bytes)
    n.host,n.guest=host,guest
    if !live_end_init(t,host,fmt.tprintf("%s-host",name)) || !live_end_init(t,guest,fmt.tprintf("%s-guest",name)) {return false}
    link:=remote.Link{server="127.0.0.1:9000#0101010101010101010101010101010101010101010101010101010101010101",repo={0=2}}
    networks:=[2]transport.Transport{transport.sim_transport(&n.sim,0),transport.sim_transport(&n.sim,1)}
    if sv!=nil {
        for e,i in ([2]^Live_End{host,guest}) {networks[i]=live_wall(t,&e.wall,sv)}
        n.clock=time.tick_now()
    }
    hs,he:=collab_start(&host.s,.Host,0,"Ana",link,networks[0])
    gs,ge:=collab_start(&guest.s,.Guest,0,"Ben",link,networks[1])
    if !testing.expect_value(t,he,Collab_Error.None) || !testing.expect_value(t,ge,Collab_Error.None) {return false}
    hs.phase=.Updating
    hs.link^={node=hs.pair.public,step=.Open,writes=true,guest_count=1}
    hs.link.guests[0]={key=guest.key,role=role,node=gs.pair.public}
    gs.phase,gs.self,gs.at=.Syncing,0xff,transport.address_memory(0)
    gs.link^={node=gs.pair.public,step=.Met,peer={node=hs.pair.public,role=role}}
    gs.link.hub.claim,_=transport.identity_sign(guest.seed,gs.pair.public,vcs.PROTOCOL)
    return true
}

@(private="file")
live_net_destroy :: proc(n:^Live_Net) {
    live_end_destroy(n.guest)
    live_end_destroy(n.host)
    transport.sim_destroy(&n.sim)
    delete(n.frame_bytes)
}

@(private="file",deferred_out=live_pair_free)
live_pair :: proc(t:^testing.T,name:string,role:vcs.Role,sv:^hub.Server=nil) -> (n:^Live_Net,host,guest:^Live_End,ok:bool) {
    n,host,guest=new(Live_Net),new(Live_End),new(Live_End)
    ok=live_net_init(t,n,host,guest,name,role,sv)
    return
}

@(private="file")
live_pair_free :: proc(n:^Live_Net,host,guest:^Live_End,ok:bool) {
    live_net_destroy(n)
    free(host)
    free(guest)
    free(n)
}

// Simulates a millisecond per step, but with a server.
@(private="file")
live_step :: proc(n:^Live_Net) {
    context.temp_allocator=mem.arena_allocator(&n.frame)
    if n.clock=={} {n.now+=0.001} else {
        now:=time.tick_now()
        n.now+=time.duration_seconds(time.tick_diff(n.clock,now))
        n.clock=now
        time.sleep(100*time.Microsecond)
    }
    n.sim.now=n.now
    for e in ([2]^Live_End{n.host,n.guest}) {
        if st:=collab_state(&e.s);st!=nil {
            st.now=n.now
            collab_update(&e.s)
        }
        if st:=collab_state(&e.s);st!=nil {wire.host_update(&st.host,n.now)}
        prefab_fixture_step(&e.f)
    }
    free_all(context.temp_allocator)
}

@(private="file")
live_until :: proc(t:^testing.T,n:^Live_Net,what:string,done:proc(n:^Live_Net) -> bool) -> bool {
    for end:=n.now+60;n.now<end; {
        if done(n) {return true}
        if st:=collab_state(&n.guest.s);st!=nil && st.phase==.Ended {return testing.expectf(t,false,"%s: the session ended: %s",what,st.reason)}
        live_step(n)
    }
    return testing.expectf(t,false,"%s: not in 60 seconds",what)
}

@(private="file")
live_joined :: proc(n:^Live_Net) -> bool {return collab_state(&n.guest.s).phase==.Joined && collab_state(&n.host.s).peers[1].joined}

@(test)
only_an_active_host_passes_a_single_build_restart :: proc(t:^testing.T) {
    e:=new(Live_End);defer free(e)
    if !live_end_init(t,e,"live-reopen") {return}
    defer live_end_destroy(e)
    s:=&e.s
    if !testing.expect(t,os.write_entire_file(fmt.tprintf("%s/project.mirai",e.root),[]u8{'x'})==nil) {return}
    build:=Build_State{started_sources=code_fingerprint(e.root)}
    s.build=&build
    link:=remote.Link{server="127.0.0.1:9000#0101010101010101010101010101010101010101010101010101010101010101",repo={0=2}}
    st,err:=collab_start(s,.Host,0,"Ana",link)
    if !testing.expect_value(t,err,Collab_Error.None) {return}
    st.phase,st.link.step,st.link.writes,st.host_key=.Joined,.Open,true,e.key
    args:=make([dynamic]string,context.temp_allocator)
    append(&args,"--built","--documents","tabs")
    testing.expect(t,!live_reopen_pass(s,{"--gpu-lost","failure"},&args))
    st.link.writes=false
    testing.expect(t,!live_reopen_pass(s,{"--built"},&args))
    st.link.writes=true
    build.started_sources+=1
    testing.expect(t,!live_reopen_pass(s,{"--built"},&args))
    build.started_sources-=1
    if !testing.expect(t,live_reopen_pass(s,{"--built"},&args)) {return}
    o,ok:=options_read(args[:])
    code,read:=live_code_hash(e.root)
    testing.expect(t,ok && read && o.share==st.port && base.text_get(o.reopen.name[:])=="Ana")
    testing.expect(t,!start_deferred(o) && len(options_passed(args[:]))==0)
    testing.expect(t,live_reopen_matches(o.reopen,link,e.key,code))
    for i in 0..<4 {
        r:=o.reopen
        switch i {
        case 0: r.device[0]~=1
        case 1: r.server_key[0]~=1
        case 2: r.repo[0]~=1
        case 3: r.code[0]~=1
        }
        testing.expect(t,!live_reopen_matches(r,link,e.key,code))
    }
    token:=args[len(args)-1]
    for invalid in ([][]string{
        {"--resume-live",token},{"--built","--resume-live",token},
        {"--built","--documents","tabs","--resume-live",token[:len(token)-1]},
        {"--built","--documents","tabs","--resume-live",token,"--join","-"},
        {"--built","--documents","tabs","--resume-live",token,"--gpu-lost","failure"},
    }) {
        _,accepted:=options_read(invalid)
        testing.expect(t,!accepted)
    }
    collab_leave(s)
    testing.expect(t,!live_reopen_pass(s,{"--built"},&args))
    collab_start_asked(s,o)
    c:=collab_of(s)
    testing.expect(t,c.asked.role==.Host && string(c.name[:c.name_length])=="Ana")
    status:=new(Api_Collab_Status,context.temp_allocator)
    method:=api.Method{result_id=Api_Collab_Status}
    api_collab_result(s,&api.Call{method=&method,result=status,allocator=context.temp_allocator})
    testing.expect(t,status.role==.Host && status.phase==.Updating)
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx)) {return}
    defer ui.context_destroy(&ctx)
    e.gui.ctx,e.gui.begun=&ctx,true
    ui.popup_open(&ctx,share_popup(&e.gui),{700,10,40,32})
    for _ in 0..<2 {
        ui.frame_begin(&ctx,{size={800,600},pointer_absent=true})
        share_build(s)
        frame:=ui.frame_end(&ctx)
        testing.expect(t,!frame.overflow && ctx.stats.layout_errors==0)
    }
    cancel,visible:=ui.widget_rect(&ctx,shell_id(&e.gui,"share_cancel"))
    if !testing.expect(t,visible && cancel.w>0) {return}
    at:=[2]f32{cancel.x+cancel.w/2,cancel.y+cancel.h/2}
    for input in ([]ui.Input{
        {size={800,600},pointer=at,pressed={.Left},down={.Left}},
        {size={800,600},pointer=at,released={.Left}},
    }) {
        ui.frame_begin(&ctx,input)
        share_build(s)
        ui.frame_end(&ctx)
    }
    collab_update(s)
    testing.expect(t,c.asked.role==.None && c.state==nil)
}

@(test)
live_reopen_waits_for_the_previous_editor_to_release_its_sandbox :: proc(t:^testing.T) {
    e:=new(Live_End);defer free(e)
    if !live_end_init(t,e,"live-reopen-lock") {return}
    defer live_end_destroy(e)
    s:=&e.s
    file:=fmt.tprintf("%s/assets/draft.txt",e.root)
    if !testing.expect(t,os.write_entire_file(file,"original")==nil) {return}
    old:=new(ka.Project,context.temp_allocator)
    if !testing.expect_value(t,ka.project_create(old,e.root,&s.store),vcs.Error.None) {return}
    ka.project_close(old)
    if !testing.expect_value(t,ka.sandbox_enter(e.root,&s.store),vcs.Error.None) {return}
    if !testing.expect(t,os.write_entire_file(file,"temporary")==nil) {return}
    k:Kai
    authorship:Kai_Authorship
    s.kai,s.kai_authorship=&k,&authorship
    defer {kai_close(s);delete(authorship.items);delete(authorship.waiting)}
    c:=collab_of(s)
    {
        if !testing.expect_value(t,ka.project_open(old,e.root,&s.store),vcs.Error.None) {return}
        defer ka.project_close(old)
        kai_open(s)
        collab_start_asked(s,{share=7950,reopen={device=e.key}})
        collab_asked_poll(s,c)
        testing.expect(t,k.error==.Locked && k.state==nil && live_reopening(c))
    }
    c.asked.tried=time.tick_add(time.tick_now(),-time.Second)
    collab_asked_poll(s,c)
    testing.expect(t,k.error==.None && k.state!=nil && ka.sandbox_active(e.root))
    collab_leave(s)
    kai_close(s)
    _,err:=ka.sandbox_leave(e.root,&s.store)
    restored,_:=os.read_entire_file(file,context.temp_allocator)
    testing.expect(t,err==.None && !ka.sandbox_active(e.root) && string(restored)=="original")
}

@(test)
host_link_failure_closes_the_guest_connection :: proc(t:^testing.T) {
    n,host,guest,ok:=live_pair(t,"collab-hub-loss",.Writer)
    if !ok || !live_until(t,n,"join",live_joined) {return}
    collab_link_say(collab_state(&host.s).link,.Failed,"Lost the server")
    live_step(n)
    testing.expect(t,collab_state(&host.s)==nil)
    testing.expect_value(t,base.text_get(collab_of(&host.s).failure[:]),"Lost the server")
    gs:=collab_state(&guest.s)
    for _ in 0..<100 {
        if gs.phase==.Ended {break}
        live_step(n)
    }
    testing.expect(t,gs.phase==.Ended && gs.reason=="the host left")
}

@(test)
a_guest_plays_where_it_reaches_its_host :: proc(t:^testing.T) {
    n,host,guest,ok:=live_pair(t,"collab-routes",.Writer)
    if !ok {return}
    p:=providers(&host.s)
    p.plays=true
    p.play.offer=proc(s:^Session,out:[]u8) -> int {return copy(out,"game")}
    if !live_until(t,n,"the guest hears of the game",proc(n:^Live_Net) -> bool {
        _,_,ok:=collab_host_offer(&n.guest.s)
        return ok
    }) {return}
    offer,at,_:=collab_host_offer(&guest.s)
    testing.expect(t,string(offer)=="game" && at==transport.address_memory(0))
}

@(test)
the_guest_keeps_the_socket_but_renews_its_identity_across_builds :: proc(t:^testing.T) {
    guest:=new(Live_End);defer free(guest)
    if !live_end_init(t,guest,"collab-udp") {return}
    s:=&guest.s
    defer {
        live_end_destroy(guest)
        live_dispose(s.live)
    }
    s.live=new(Live_Open,runtime.heap_allocator())
    collab_start_asked(s,{name="Ben"})
    first,e:=collab_start(s,.Guest,0,"",{})
    if !testing.expect_value(t,e,Collab_Error.None) {return}
    c:=collab_of(s)
    testing.expect_value(t,string(c.name[:c.name_length]),"Ben")
    port,key,socket:=first.port,first.pair.public,s.live.udp.socket
    testing.expect(t,port>0 && s.live.udp.open)
    collab_destroy(s)
    next:=new(Live_Open,runtime.heap_allocator())
    live_dispose(s.live,next)
    s.live=next
    second,err:=collab_start(s,.Guest,0,"Anna",{})
    if !testing.expect_value(t,err,Collab_Error.None) {return}
    testing.expect_value(t,string(c.name[:c.name_length]),"Anna")
    testing.expect(t,second.port==port && next.udp.socket==socket && second.pair.public!=key)
    collab_destroy(s)
    live_dispose(s.live)
    s.live=nil
    released:transport.Udp
    if testing.expect(t,transport.udp_open(&released,transport.address_any6(port))) {transport.udp_close(&released)}
}

// A one-way UDP path: what the host sends reaches the guest, but the host never
// hears its first port. Only another can deliver a handshake to the same host.
@(test)
a_guest_tries_a_new_port_without_rebuilding_the_project :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"collab-rebind") {return}
    defer hub.server_stop(&sv)
    host,guest:=new(Live_End),new(Live_End)
    defer {free(host);free(guest)}
    if !live_end_init(t,host,"rebind-host") {return}
    defer live_end_destroy(host)
    if !live_end_init(t,guest,"rebind-guest") {return}
    s:=&guest.s
    defer {live_end_destroy(guest);live_dispose(s.live)}
    server:=kai_server_text(&sv)
    admin:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&admin,&host.s.store),vcs.Error.None) {return}
    defer remote.machine_close(&admin)
    se:remote.Session
    if !testing.expect_value(t,remote.session_open(&se,server,admin.identity),vcs.Error.None) {return}
    defer remote.session_close(&se)
    team,repo:=vcs.random_id(vcs.Team_Id),vcs.random_id(vcs.Repo_Id)
    if _,e:=remote.user_register(&se,"ana","Ana","pc");!testing.expect_value(t,e,vcs.Error.None) {return}
    if !testing.expect_value(t,remote.team_create(&se,team,"studio","studio"),vcs.Error.None) {return}
    if !testing.expect_value(t,remote.repo_create(&se,{owner=authority.team_owner(team),id=repo,name="game"}),vcs.Error.None) {return}
    secret,ie:=remote.invite_make(&se,{.Team,([16]u8)(team)},.Writer,3600)
    if !testing.expect_value(t,ie,vcs.Error.None) {return}
    machine:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&machine,&s.store),vcs.Error.None) {return}
    defer remote.machine_close(&machine)
    testing.expect_value(t,remote.machine_profile_set(&machine,"ben","desk"),vcs.Error.None)
    _,je:=remote.machine_invite_redeem(&machine,server,secret,"ben","Ben","desk")
    if !testing.expect_value(t,je,vcs.Error.None) {return}
    link:=remote.Link{server=server,repo=repo}
    hs,he:=collab_start(&host.s,.Host,0,"Ana",link,live_wall(t,&host.wall,&sv))
    if !testing.expect_value(t,he,Collab_Error.None) {return}
    hs.revision={0=7}
    hs.link^={node=hs.pair.public,step=.Open,writes=true,hub={key=se.c.node,address=transport.address_from_endpoint(se.c.remote)}}
    hs.link.hub.claim,_=transport.identity_sign(host.seed,hs.pair.public,vcs.PROTOCOL)
    collab_host_ready(&host.s,hs)
    if !testing.expect_value(t,remote.watch(&se,team),vcs.Error.None) {return}
    if !testing.expect_value(t,remote.live_open(&se,repo,hs.revision,hs.pair.public),vcs.Error.None) {return}
    l:=new(Live_Open,runtime.heap_allocator())
    now:=time.tick_now()
    l^={link=link,host=host.key,revision=hs.revision,started=now,stage=now,client=1}
    s.live=l
    live_opened(s)
    gs:=collab_state(s)
    if !testing.expect(t,gs!=nil) {return}
    first:=gs.port
    host.wall.refused=u16(first)
    meets:=0
    for time.tick_since(now)<15*time.Second && !hs.peers[1].joined && gs.phase!=.Ended {
        event,e:=remote.event_wait(&se,time.Millisecond)
        if !testing.expect_value(t,e,vcs.Error.None) {return}
        if event.kind==.Session_Meet {
            meets+=1
            testing.expect(t,event.guest.key==guest.key && event.guest.node==gs.pair.public)
            hs.link.guests[0]={key=event.guest.key,role=event.guest.role,node=event.guest.node}
            hs.link.guest_count=1
        }
        collab_update(s)
        hs.now=time.duration_seconds(time.tick_since(now))
        collab_update(&host.s)
        wire.host_update(&hs.host,hs.now)
    }
    testing.expectf(t,gs.phase==.Joined && hs.peers[1].joined,"guest %v: %s",gs.phase,gs.reason)
    status:=new(Api_Collab_Status,context.temp_allocator)
    method:=api.Method{result_id=Api_Collab_Status}
    api_collab_result(s,&api.Call{method=&method,result=status,allocator=context.temp_allocator})
    testing.expectf(t,meets==1 && host.wall.dropped>0 && status.port_retried && status.port!=first && status.port==int(l.udp.address.port),
        "%d meets, %d dropped, retried %v, from %d to %d of %d",meets,host.wall.dropped,status.port_retried,first,status.port,l.udp.address.port)
    testing.expect(t,status.coordinated && !status.relayed && hs.peers[1].key==guest.key)
    testing.expect(t,s.live==l && s.live_next==nil && !s.live_return && collab_of(s).pending==nil && l.timing.build_ms==0)

    // The old watch can still list the session while the replacement editor starts.
    if !testing.expect(t,l.session==hs.pair.public) {return}
    gs.live.sent_count=1
    gs.live.sent[0]={id=1}
    collab_destroy(&host.s,.Restart)
    c:=collab_of(s)
    watching:=false
    for started:=time.tick_now();time.tick_since(started)<3*time.Second && !watching; {
        collab_update(s)
        if s.live_return {break}
        _,e:=remote.event_wait(&se,10*time.Millisecond)
        if !testing.expect_value(t,e,vcs.Error.None) {return}
        if c.pending==nil {continue}
        peers,pe:=remote.presence(&se,repo)
        if !testing.expect_value(t,pe,vcs.Error.None) {return}
        for p in peers {if p.key==guest.key && p.connections!=0 {watching=true}}
    }
    if !testing.expect(t,watching && c.pending!=nil && gs.phase==.Ended) {return}
    step,_:=collab_link_step(c.pending)
    testing.expect(t,step==.Working && gs.live.sent[0].state==.Waiting)
    call:=api.Call{allocator=context.temp_allocator}
    testing.expect(t,!api_guard(s,&call) && call.failed)
    testing.expect_value(t,call.error.message,COLLAB_NOT_READY)
    collab_leave(s)
    collab_update(s)
    testing.expect(t,s.live_return && c.pending==nil && c.state==nil)

    // A fresh session key, even at the same revision, permits a new introduction.
    other:=transport.key_pair()
    fresh:=remote.Live_Session{host=l.host,repo=repo,revision=l.revision,node=other.public}
    stale:=fresh
    stale.node=l.session
    testing.expect(t,!live_reopened({stale},l) && !live_reopened({stale,fresh},l))
    testing.expect(t,!live_reopened({{host=guest.key,repo=repo,node=other.public}},l))
    if !testing.expect_value(t,remote.live_open(&se,repo,l.revision,other.public),vcs.Error.None) {return}
    check:remote.Session
    if !testing.expect_value(t,remote.session_open(&check,server,machine.identity),vcs.Error.None) {return}
    defer remote.session_close(&check)
    // Like a link thread, the wait owns its scratch space.
    arena:mem.Arena
    mem.arena_init(&arena,make([]u8,4<<20,context.temp_allocator))
    context.temp_allocator=mem.arena_allocator(&arena)
    next:=Live_Open{host=l.host,started=time.tick_now()}
    job:=Collab_Link{previous=l,prepare=&next,server_key=sv.identity.key,repo=repo}
    list,why:=live_reopen_wait(&job,&check)
    testing.expectf(t,len(list)==1 && list[0]==fresh && why=="","%s",why)
    next.started=time.tick_add(time.tick_now(),-LIVE_REOPEN_WAIT)
    _,why=live_reopen_wait(&job,&check)
    testing.expect(t,strings.contains(why,"in time"))
    remote.session_close(&check)
    if !testing.expect_value(t,remote.team_member_remove(&se,team,machine.user_id),vcs.Error.None) {return}
    if !testing.expect_value(t,remote.session_open(&check,server,machine.identity),vcs.Error.None) {return}
    next.started=time.tick_now()
    _,why=live_reopen_wait(&job,&check)
    testing.expectf(t,strings.contains(why,"lost access"),"%s",why)
}

@(test)
a_guest_retries_only_the_first_unanswered_handshake :: proc(t:^testing.T) {
    guest:=new(Live_End);defer free(guest)
    if !live_end_init(t,guest,"rebind-errors") {return}
    s:=&guest.s
    s.live=new(Live_Open,runtime.heap_allocator())
    defer {live_end_destroy(guest);live_dispose(s.live)}
    for c in ([]struct{reason:wire.Disconnect_Reason,phase:Collab_Phase,rebound:bool}{
        {.Denied_Version,.Connecting,false},{.Denied_Full,.Connecting,false},
        {.Denied_Protocol,.Connecting,false},
        {.Protocol_Error,.Connecting,false},{.Revoked,.Connecting,false},
        {.Unauthorized,.Connecting,false},{.Closed,.Connecting,false},
        {.Restart,.Connecting,false},{.Restart,.Joined,false},
        {.Connect_Timeout,.Syncing,false},{.Connect_Timeout,.Connecting,true},
    }) {
        gs,e:=collab_start(s,.Guest,0,"Ben",{})
        if !testing.expect_value(t,e,Collab_Error.None) {return}
        gs.phase,gs.connect_asked,gs.rebound=c.phase,true,c.rebound
        port:=gs.port
        collab_command(s,gs,{kind=.Disconnected,reason=c.reason},0)
        testing.expectf(t,gs.phase==.Ended && gs.port==port && gs.rebound==c.rebound,"unexpected retry on %v in %v",c.reason,c.phase)
        collab_destroy(s)
    }
    // Kai must introduce exactly the session that supplied the revision.
    for peer in ([]remote.Live_Peer{{node={0=2},revision={0=1}},{node={0=1}},{revision={0=1}}}) {
        gs,e:=collab_start(s,.Guest,0,"Ben",{})
        if !testing.expect_value(t,e,Collab_Error.None) {return}
        s.live.session={0=1}
        gs.phase,gs.revision,gs.link.step,gs.link.peer=.Connecting,{0=1},.Met,peer
        collab_guest_poll(s,gs,0)
        testing.expect(t,gs.phase==.Ended && strings.contains(gs.reason,"session changed") && collab_of(s).pending==nil)
        collab_destroy(s)
    }
    gs,e:=collab_start(s,.Guest,0,"Ben",{})
    if !testing.expect_value(t,e,Collab_Error.None) {return}
    gs.phase,gs.connect_asked=.Connecting,true
    port:=gs.port
    collab_command(s,gs,{kind=.Disconnected,reason=.Connect_Timeout},0)
    testing.expect(t,gs.rebound && !gs.connect_asked && gs.phase==.Connecting && gs.port!=port && gs.port==int(s.live.udp.address.port))
    collab_leave(s)
    collab_update(s)
    testing.expect(t,s.live_return && collab_state(s)==nil && collab_of(s).pending==nil)
}

// A late guest first sees the current edit. The running game still uses its
// original snapshot, delivered directly to the guest Play provider.
@(test)
a_late_guest_receives_the_running_scene_without_replacing_its_document :: proc(t:^testing.T) {
    n,host,guest,ok:=live_pair(t,"collab-live-play",.Writer)
    if !ok {return}
    p:=providers(&host.s)
    p.plays=true
    p.play.game=proc(s:^Session) -> u32 {return 17}
    host.s.document.id={4,5}
    entity_create(&host.s,{name="At launch",named=true})
    core.world_settle(edited_world(&host.s))
    prefab_fixture_step(&host.f)
    if !testing.expect_value(t,document_write(&host.s,play_copy_file(&host.s,PLAY_SCENE),false),Document_Error.None) {return}
    host.s.document.id={6,7}
    later:=entity_create(&host.s,{name="Later",named=true})
    core.world_settle(edited_world(&host.s))
    prefab_fixture_step(&host.f)
    id:=api_entity_id(edited_world(&host.s),later)
    if !live_until(t,n,"the late guest joins",live_joined) {return}
    testing.expect(t,api_entity(edited_world(&guest.s),id)!=core.NONE)
    g:=providers(&guest.s)
    g.plays=true
    g.play={
        joined=proc(s:^Session) -> bool {return true},
        stop=proc(s:^Session) {
            if collab_state(s)!=nil {notify(s,"Left the game")}
        },
        scene_arrived=proc(s:^Session,game:u32,snapshot:^asset.Asset) {
            if game==17 && snapshot!=nil && snapshot.blob.header.id==(base.Asset_Id{4,5}) {
                notify(s,"Launch scene received")
            }
        },
    }
    if !testing.expect(t,collab_play_scene(&guest.s,17)) {return}
    if !live_until(t,n,"the host sends its play scene",proc(n:^Live_Net) -> bool {
        s:=&n.guest.s
        return string(s.toast[:s.toast_length])=="Launch scene received"
    }) {return}
    testing.expect(t,api_entity(edited_world(&guest.s),id)!=core.NONE,"the edit survives")
    collab_leave(&guest.s)
    testing.expect_value(t,string(guest.s.toast[:guest.s.toast_length]),"Left the game")
    testing.expect(t,collab_state(&guest.s)==nil)
    // The closing editor has no next frame to submit a queued disconnect.
    for _ in 0..<5 {live_step(n)}
    testing.expect(t,!collab_state(&host.s).peers[1].used)
}

// The file at the path of the assets as the guest's registry holds it.
@(private="file")
live_guest_file :: proc(n:^Live_Net,path:string) -> []u8 {
    r:=files_registry(&n.guest.s)
    data,present,read:=history.file_contents(r,asset.registry_file_path(r,path,context.temp_allocator),context.temp_allocator)
    return present && read?data:nil
}

@(private="file")
live_bytes :: proc(size:int,seed:u32) -> []u8 {
    bytes:=make([]u8,size)
    x:=seed|1
    for &b in bytes {
        x~=x<<13;x~=x>>17;x~=x<<5
        b=u8(x)
    }
    return bytes
}

// A guest the server introduced connects to its host directly with the
// claim of its device key, also when its handshake came first, enters the scene, and is recorded as the coauthor
// under that key. A stroke still open goes with its bytes, which nothing
// stores; a file past it goes by address, its chunks fetched on
// CHUNK_CHANNEL, only those of files the host told of.
@(test)
a_guest_the_server_introduced_joins_directly_and_files_travel_as_chunks :: proc(t:^testing.T) {
    n,host,guest,ok:=live_pair(t,"collab-live-files",.Writer)
    if !ok {return}
    // The guest's handshake comes before the server introduced it to the host: it waits.
    hs:=collab_state(&host.s)
    hs.link.guest_count=0
    for _ in 0..<500 {live_step(n)}
    testing.expect(t,hs.peers[1].used && !hs.peers[1].admitted && collab_state(&guest.s).phase==.Syncing,"a guest not introduced yet waits")
    hs.link.guest_count=1
    hs.link.roles_moved+=1
    if !live_until(t,n,"the guest joins",live_joined) {return}
    testing.expect(t,hs.peers[1].admitted && hs.peers[1].key==guest.key && hs.peers[1].role==.Writer,"the host knows the guest by the device key it proved")
    testing.expect(t,!collab_peer_relayed(hs,&hs.peers[1]) && !collab_peer_relayed(collab_state(&guest.s),&collab_state(&guest.s).peers[0]),"the two speak directly")

    stroke:=live_bytes(8<<10,7);defer delete(stroke)
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/assets/stroke.bin",host.root),stroke)==nil)
    collab_file_changed(&host.s,"stroke.bin")
    // The stroke is still open as the session sends what changed.
    host.s.edits.open=true
    collab_files_send(&host.s,hs)
    host.s.edits.open=false
    if !live_until(t,n,"the stroke arrives",proc(n:^Live_Net) -> bool {return len(live_guest_file(n,"stroke.bin"))>0}) {return}
    testing.expect(t,mem.compare(live_guest_file(n,"stroke.bin"),stroke)==0,"the stroke arrives whole")
    testing.expect_value(t,len(hs.served),0)

    big:=live_bytes(700<<10,11);defer delete(big)
    host.s.edits.open=true
    for _ in 0..<3 {
        testing.expect_value(t,asset.registry_memory_set(files_registry(&host.s),"big.bin",big),asset.Error.None)
        collab_file_changed(&host.s,"big.bin")
        collab_files_send(&host.s,hs)
        testing.expect(t,len(hs.served)==0 && len(hs.files_out)==1)
    }
    host.s.edits.open=false
    asset.registry_memory_drop(files_registry(&host.s),"big.bin")
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/assets/big.bin",host.root),big)==nil)
    if !live_until(t,n,"the large file arrives",proc(n:^Live_Net) -> bool {return len(live_guest_file(n,"big.bin"))>0}) {return}
    testing.expect(t,mem.compare(live_guest_file(n,"big.bin"),big)==0,"the large file arrives whole")
    testing.expect(t,len(hs.served)>2,"it went as chunks the host serves")

    // A Get of a chunk the host told of nothing about is answered as lacked; bytes that are no Get or Data end nothing well.
    w:serial.Writer
    serial.writer_init(&w,64,context.temp_allocator)
    serial.write_scalar(&w,u8(Collab_Chunk_Kind.Get))
    serial.write_scalar(&w,u32(99))
    serial.write_scalar(&w,u16(1))
    stranger:=store.Hash{0=0xee,31=0x11}
    serial.write_bytes(&w,stranger[:])
    peer:=&hs.peers[1]
    before:=len(peer.chunks.out)
    testing.expect(t,collab_chunk_take(&host.s,hs,1,serial.writer_bytes(&w)),"a Get reads")
    if testing.expect_value(t,len(peer.chunks.out),before+1) {
        answer:=peer.chunks.out[len(peer.chunks.out)-1]
        testing.expect(t,answer[5]&COLLAB_CHUNK_LACKED!=0 && answer[6]==0 && answer[7]==0,"a foreign chunk is lacked, never served")
    }
    get:=serial.writer_bytes(&w)
    hostile:=[][]u8{{},{1,0,0,0},get[:len(get)-1],{3,0,0,0,0},{2,1,0,0,0,1,1,0,0xff}}
    for bytes,i in hostile {testing.expectf(t,!collab_chunk_take(&host.s,hs,1,bytes),"hostile %d is refused",i)}
}

// Both ends reach the server and not each other, which it makes up for until
// they do. Their threads speak with it as in the editor.
@(test)
an_unreachable_guest_uses_kai_until_a_direct_round_trip_works :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"collab-relay",relay=true) {return}
    defer hub.server_stop(&sv)
    n,host,guest,ok:=live_pair(t,"collab-relay",.Writer,&sv)
    if !ok {return}
    server:=kai_server_text(&sv)
    admin,member:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&admin,&host.s.store),vcs.Error.None) {return}
    defer remote.machine_close(&admin)
    if !testing.expect_value(t,remote.machine_open(&member,&guest.s.store),vcs.Error.None) {return}
    defer remote.machine_close(&member)
    testing.expect_value(t,remote.machine_profile_set(&admin,"Ana","PC"),vcs.Error.None)
    testing.expect_value(t,remote.machine_profile_set(&member,"Ben","Desk"),vcs.Error.None)
    if !testing.expect_value(t,remote.machine_login(&admin,server,"ana","Ana","pc"),vcs.Error.None) {return}
    team,oe:=remote.machine_team_create(&admin,"studio","studio")
    if !testing.expect_value(t,oe,vcs.Error.None) {return}
    repo:vcs.Repo
    if !testing.expect_value(t,vcs.repo_create(&repo,&host.s.store,admin.identity,vcs.random_id(vcs.Workspace_Id)),vcs.Error.None) {return}
    defer vcs.repo_close(&repo)
    se:remote.Session
    if !testing.expect_value(t,remote.machine_connect(&admin,&se),vcs.Error.None) {return}
    defer remote.session_close(&se)
    if !testing.expect_value(t,remote.repo_create(&se,{owner=authority.team_owner(team),id=repo.id,name="game"}),vcs.Error.None) {return}
    secret,ie:=remote.invite_make(&se,{.Team,([16]u8)(team)},.Writer,3600)
    if !testing.expect_value(t,ie,vcs.Error.None) {return}
    _,je:=remote.machine_invite_redeem(&member,server,secret,"ben","Ben","desk")
    if !testing.expect_value(t,je,vcs.Error.None) {return}

    // Distinct names keep the snapshot above a reliable channel window
    // even after the scene's document is compressed.
    OBJECTS :: 6144
    seed:=u64(87)
    for i in 1..=OBJECTS {
        e:=core.create(&host.world.entities)
        core.add(&host.world.ids,e,{value=base.Entity_Id(i)})
        name:core.Name
        for &b in name.text[:len(name.text)-1] {b=u8(33+base.splitmix_next(&seed)%90)}
        core.add(&host.world.names,e,name)
        core.add(&host.world.transforms,e,core.Transform{{f32(i),0,0},1,{1,1,1}})
    }
    core.world_settle(edited_world(&host.s))
    history.edits_rebase(&host.edits,edited_world(&host.s))
    hs,gs:=collab_state(&host.s),collab_state(&guest.s)
    for st in ([2]^Collab_State{hs,gs}) {
        st.link^={}
        st.server_key,st.repo,st.revision=sv.identity.key,repo.id,vcs.repo_working(&repo)
    }
    hs.asked=hs.revision
    gs.host_key,gs.phase=host.key,.Connecting
    gs.at={}
    host.wall.closed,guest.wall.closed=true,true
    if !live_until(t,n,"the host opens",proc(n:^Live_Net) -> bool {
        hs:=collab_state(&n.host.s)
        return hs==nil || hs.phase==.Joined
    }) || !testing.expectf(t,collab_state(&host.s)!=nil,"%s",base.text_get(collab_of(&host.s).failure[:])) {return}
    if !testing.expect(t,collab_link_begin(&guest.s,gs,false)) {return}
    if !live_until(t,n,"the sealed session connects through Kai",live_joined) {return}
    testing.expect_value(t,len(guest.world.ids.values),OBJECTS)
    method:=api.Method{result_id=Api_Collab_Status}
    for s in ([2]^Session{&guest.s,&host.s}) {
        status:=new(Api_Collab_Status,context.temp_allocator)
        api_collab_result(s,&api.Call{method=&method,result=status,allocator=context.temp_allocator})
        testing.expect(t,status.relayed && status.coordinated)
        testing.expect(t,status.peers[s==&host.s?1:0].relayed)
    }
    _,_,plays:=collab_host_offer(&guest.s)
    testing.expect(t,!plays)
    testing.expect(t,hs.peers[1].key==guest.key && hs.peers[1].role==.Writer)
    id:=gs.self
    // A watch that ends also ends the routes of its device on the server, until
    // it is restored: the guest's, and then the host's.
    for key in ([2]vcs.Key{guest.key,host.key}) {
        before:=hs.roles_seen
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {if x.c!=nil && x.watching && x.c.peer==key {vcs.conn_close(x.c)}}
        sync.mutex_unlock(&sv.lock)
        for end:=n.now+6;n.now<end && hs.roles_seen==before; {
            live_step(n)
            if !testing.expect(t,collab_state(&host.s)==hs && gs.phase==.Joined) {return}
        }
        if !testing.expect(t,hs.roles_seen>before && hs.peers[id].joined,"the watch is restored") {return}
    }
    // What the guest sends reaches the host. Its answers do not come back.
    guest.wall.closed=false
    for end:=n.now+2;n.now<end; {live_step(n)}
    testing.expect(t,collab_peer_relayed(gs,&gs.peers[0]) && gs.phase==.Joined)
    e:=api_entity(edited_world(&guest.s),1)
    if !testing.expect(t,e!=core.NONE && entity_rename(&guest.s,e,"Edited through Kai")) {return}
    prefab_fixture_step(&guest.f)
    if !live_until(t,n,"a guest edit goes to the host",proc(n:^Live_Net) -> bool {
        return collab_state(&n.host.s).received_edits>0
    }) {return}
    host.wall.closed=false
    if !live_until(t,n,"the same connection goes on directly",proc(n:^Live_Net) -> bool {
        hs,gs:=collab_state(&n.host.s),collab_state(&n.guest.s)
        return !collab_peer_relayed(gs,&gs.peers[0]) && !collab_peer_relayed(hs,&hs.peers[1])
    }) {return}
    for end:=n.now+1;n.now<end; {live_step(n)}
    testing.expect(t,gs.phase==.Joined && gs.self==id && hs.peers[id].joined)
}

// A reader follows the scene and can select and play, without a local fork.
@(test)
a_reader_edits_nothing_and_a_revoked_guest_is_let_go :: proc(t:^testing.T) {
    n,host,guest,ok:=live_pair(t,"collab-live-reader",.Reader)
    if !ok || !live_until(t,n,"the reader joins",live_joined) {return}
    gs,hs:=collab_state(&guest.s),collab_state(&host.s)
    testing.expect(t,gs.role_in_repo==.Reader && hs.peers[1].role==.Reader,"both ends know it reads")

    made:=entity_create(&host.s,{name="Crate",named=true})
    prefab_fixture_step(&host.f)
    id:=api_entity_id(edited_world(&host.s),made)
    if !live_until(t,n,"the host edit arrives",proc(n:^Live_Net) -> bool {
        return collab_state(&n.guest.s).received_edits>0
    }) {return}
    s:=&guest.s
    e:=api_entity(edited_world(s),id)
    if !testing.expect(t,e!=core.NONE) {return}
    testing.expect(t,entity_create(s,{name="Local",named=true})==core.NONE)
    testing.expect(t,!entity_rename(s,e,"Local") && !s.edits.open)
    call:=api.Call{allocator=context.temp_allocator}
    testing.expect(t,!api_edit_begin(s,&call,"Local") && call.failed)
    testing.expect_value(t,call.error.message,COLLAB_READ_ONLY)
    testing.expect_value(t,history_undo(s).error,COLLAB_READ_ONLY)
    testing.expect_value(t,history_redo(s).error,COLLAB_READ_ONLY)
    method:=api.Method{params_id=Api_History_Params}
    params:Api_History_Params
    base.text_set(params.asset[:],"box.material")
    for move in ([]Api_Handler{api_undo,api_redo}) {
        request:=api.Call{allocator=context.temp_allocator,method=&method,params=&params}
        move(s,&request)
        testing.expect_value(t,request.error.message,COLLAB_READ_ONLY)
    }
    s.app.platform=new(platform.Platform)
    defer free(s.app.platform)
    if testing.expect(t,play_start(s)) {
        testing.expect(t,entity_rename(s,e,"Playing"))
        testing.expect_value(t,entity_name(shown_world(s),e),"Playing")
        play_stop(s)
    }
    testing.expect_value(t,entity_name(edited_world(s),e),"Crate")
    history.selection_set(s.selection,{e})
    collab_queue(&gs.peers[0],{u8(Collab_Message.Edit),gs.self,0,0,0,0})
    for _ in 0..<500 {live_step(n)}
    testing.expect(t,hs.peers[1].selection_count==1 && hs.peers[1].selection[0]==id)
    testing.expect_value(t,gs.sent_edits,0)
    testing.expect_value(t,hs.received_edits,0)

    hs.link.guests[0].role=.None
    hs.link.roles_moved+=1
    for _ in 0..<2000 {
        if gs.phase==.Ended {break}
        live_step(n)
    }
    testing.expectf(t,gs.phase==.Ended && strings.contains(gs.reason,"taken away"),"the guest is let go: %s",gs.reason)
}

@(test)
the_host_binds_edits_to_the_writer_and_rechecks_write_access :: proc(t:^testing.T) {
    n,host,guest,ok:=live_pair(t,"collab-live-writer",.Reader)
    if !ok || !live_until(t,n,"the reader joins",live_joined) {return}
    gs,hs:=collab_state(&guest.s),collab_state(&host.s)
    hs.link.guests[0].role=.Writer
    hs.link.roles_moved+=1
    if !live_until(t,n,"the guest may edit",proc(n:^Live_Net) -> bool {
        return collab_edit_error(&n.guest.s)==""
    }) {return}
    made:=entity_create(&guest.s,{name="Crate",named=true})
    prefab_fixture_step(&guest.f)
    id:=api_entity_id(edited_world(&guest.s),made)
    collab_edits_send(&guest.s,gs)
    if !testing.expect_value(t,len(gs.peers[0].out),1) {return}
    edit:=gs.peers[0].out[0]
    for author in ([]u8{0,2,0xff}) {
        edit[1]=author
        collab_receive(&host.s,hs,1,edit,n.now)
        testing.expect(t,api_entity(edited_world(&host.s),id)==core.NONE)
    }
    testing.expect_value(t,hs.received_edits,0)
    edit[1]=gs.self
    if !live_until(t,n,"the writer sees the echo",proc(n:^Live_Net) -> bool {
        return collab_state(&n.guest.s).echoed_edits==1
    }) {return}
    testing.expect(t,api_entity(edited_world(&host.s),id)!=core.NONE)
    hs.link.guests[0].role=.Reader
    hs.link.roles_moved+=1
    for _ in 0..<2000 {
        if gs.phase==.Ended {break}
        live_step(n)
    }
    testing.expect(t,gs.phase==.Ended && strings.contains(gs.reason,"Join again"))
    testing.expect(t,collab_edit_error(&guest.s)!="" && !collab_writes(&hs.peers[1]))
}

@(test)
only_the_same_device_may_reclaim_an_editor_slot :: proc(t:^testing.T) {
    for same in ([]bool{false,true}) {
        n,host,guest,ok:=live_pair(t,fmt.tprintf("collab-live-slot-%v",same),.Writer)
        if !ok {return}
        gs,hs:=collab_state(&guest.s),collab_state(&host.s)
        original:=&hs.peers[2]
        original^={used=true,admitted=true,joined=true,role=.Writer,connection=2,
                   client=collab_client(collab_of(&guest.s)),key=same?guest.key:host.key}
        for _ in 0..<2000 {
            if gs.phase==.Ended || gs.phase==.Joined {break}
            live_step(n)
        }
        if same {
            testing.expect(t,gs.phase==.Joined && gs.self==2 && original.key==guest.key)
        } else {
            testing.expect(t,gs.phase==.Ended && original.key==host.key && original.joined)
        }
    }
}

// An aborted preparation has never mounted the host's files or moved the personal change.
@(test)
guest_cancel_keeps_personal_files_and_revision :: proc(t:^testing.T) {
    f:=kai_fixture(t,"collab-live-local");if f==nil {return}
    s:=&f.s
    file:=fmt.tprintf("%s/notes.txt",f.root)
    testing.expect(t,os.write_entire_file(file,transmute([]u8)string("host\n"))==nil)
    testing.expect_value(t,kai_enable(s),"")
    w:=kai_workspace(s)
    if !testing.expect(t,w!=nil) {return}
    _,described:=kai_describe(s,"@","the host's")
    testing.expect_value(t,described,"")
    hosted:=vcs.repo_working(&w.repo)
    _,stood:=ka.working_new(w,nil,"",nil)
    testing.expect_value(t,stood,vcs.Error.None)
    testing.expect(t,os.write_entire_file(file,transmute([]u8)string("mine\n"))==nil)
    kai_touched(s,file)

    working:=vcs.repo_working(&w.repo)
    c:=collab_of(s)
    c.pending=new(Collab_Link)
    c.pending.prepare=new(Live_Open,runtime.heap_allocator())
    c.pending.prepare.revision=hosted
    state:=Build_State{}
    s.build=&state
    testing.expect_value(t,build_run_start(s,.Build,.Editor,"","",nil,0),"Wait for the live project to finish opening")
    collab_leave(s)
    testing.expect(t,c.pending==nil && collab_state(s)==nil)
    testing.expect(t,vcs.repo_working(&w.repo)==working && working!=hosted)
    text,_:=os.read_entire_file(file,context.temp_allocator)
    testing.expect_value(t,string(text),"mine\n")
}

// A guest's edit is recorded in the host's change under the device key it
// proved, and an agent's turn of the host as its attachment, once each.
@(test)
collab_coauthorship_and_agent_turns_record_in_change :: proc(t:^testing.T) {
    n:=new(Live_Net);defer free(n)
    host,guest:=new(Live_End),new(Live_End)
    defer {free(host);free(guest)}
    kais:=new([2]Kai);defer free(kais)
    authorship:=new([2]Kai_Authorship)
    defer {
        for &q in authorship {delete(q.items);delete(q.waiting)}
        free(authorship)
    }
    ok:=live_net_init(t,n,host,guest,"collab-live-authors",.Writer)
    host.s.kai,host.s.kai_authorship=&kais[0],&authorship[0]
    guest.s.kai,guest.s.kai_authorship=&kais[1],&authorship[1]
    defer {kai_close(&host.s);live_net_destroy(n)}
    if !ok {return}
    testing.expect_value(t,kai_enable(&host.s),"")
    w:=kai_workspace(&host.s)
    if !testing.expectf(t,w!=nil,"the host's workspace opens: %v",host.s.kai.error) {return}
    if !live_until(t,n,"the guest joins",live_joined) {return}

    made:=entity_create(&guest.s,{name="Lamp",named=true})
    prefab_fixture_step(&guest.f)
    lamp:=api_entity_id(edited_world(&guest.s),made)
    for _ in 0..<2000 {
        live_step(n)
        if api_entity(edited_world(&host.s),lamp)!=core.NONE {break}
    }
    if !testing.expect(t,api_entity(edited_world(&host.s),lamp)!=core.NONE,"the host applied the guest's edit") {return}

    TASK :: 7
    host.edits.author=history.Edit_Author(TASK)
    entity_create(&host.s,{name="Crate 2",named=true})
    prefab_fixture_step(&host.f)
    host.edits.author=history.EDIT_AUTHOR_USER

    testing.expect_value(t,kai_snapshot(&host.s),"")
    c,e:=vcs.commit_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
    if !testing.expect_value(t,e,vcs.Error.None) {return}
    testing.expectf(t,len(c.coauthors)==1 && c.coauthors[0]==guest.key,"the guest is a coauthor: %v",c.coauthors)
    task:u64
    read:bool
    if len(c.attachments)==1 && c.attachments[0].type==KAI_TURN {task,read=kai_turn_read(w.repo.s,c.attachments[0].object)}
    testing.expectf(t,read && task==TASK,"the agent's turn is recorded: %v",c.attachments)
    testing.expect(t,c.author==host.s.kai.key,"the host signs the change")
    testing.expect_value(t,kai_snapshot(&host.s),"")
    again,_:=vcs.commit_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
    testing.expect(t,len(again.coauthors)==1 && len(again.attachments)==1,"nothing is recorded twice")
}
// The host admits a key only when the server introduced it, of a role in the
// repository, and the device key it was introduced with signed it; one it did
// not introduce yet waits.
@(test)
a_guest_is_admitted_by_the_device_key_that_signed_its_key :: proc(t:^testing.T) {
    device,stranger:=vcs.identity_make(),vcs.identity_make()
    guest,former,unknown:=transport.key_pair().public,transport.key_pair().public,transport.key_pair().public
    sign :: proc(identity:vcs.Identity,node:transport.Key,protocol:=vcs.PROTOCOL) -> [transport.IDENTITY_BYTES]u8 {
        claim,_:=transport.identity_sign(transport.Key(identity.seed),node,protocol)
        return claim
    }
    link:=new(Collab_Link);defer free(link)
    link.guests[0]={key=device.key,role=.Reader,node=guest}
    link.guests[1]={key=device.key,role=.None,node=former}
    link.guest_count=2
    own,others,other_key,gone,early,elsewhere:=sign(device,guest),sign(stranger,guest),sign(device,unknown),sign(device,former),
        sign(device,unknown),sign(device,guest,"another")
    blank:[transport.IDENTITY_BYTES]u8
    for c,i in ([]struct {node:transport.Key,claim:[]u8,verdict:wire.Verdict}{
        {guest,own[:],.Accept},{guest,others[:],.Refuse},{guest,other_key[:],.Refuse},{guest,elsewhere[:],.Refuse},
        {guest,blank[:],.Refuse},{guest,own[:10],.Refuse},{guest,nil,.Refuse},{former,gone[:],.Refuse},{unknown,early[:],.Pending},
    }) {testing.expectf(t,collab_authorize(link,c.node,c.claim).verdict==c.verdict,"case %d",i)}
}

// Identical row sizes do not imply that two projects run the same game.
@(test)
hello_during_publication_gets_the_current_revision_before_any_scene :: proc(t:^testing.T) {
    n,host,guest,ok:=live_pair(t,"live-advanced",.Writer)
    if !ok {return}
    hs,gs:=collab_state(&host.s),collab_state(&guest.s)
    gs.revision[0]=1
    hs.revision[0]=2
    hs.asked=hs.revision
    for _ in 0..<100 {live_step(n)}
    testing.expect(t,gs.phase==.Syncing && hs.phase==.Updating)
    hs.link.offered=hs.asked
    for _ in 0..<100 {live_step(n)}
    testing.expect(t,hs.peers[1].obsolete && !hs.peers[1].joined && gs.phase==.Syncing)
    // The simulated guest has no live checkout. It receives a Project
    // message but cannot start a new build.
    testing.expect(t,hs.peers[1].snapshot==0)
}

@(test)
live_hello_refuses_different_logic_or_revision :: proc(t:^testing.T) {
    for mismatch in ([]string{"logic","revision"}) {
        n,host,guest,ok:=live_pair(t,fmt.tprintf("live-hello-%s",mismatch),.Writer)
        if !ok {return}
        gs:=collab_state(&guest.s)
        if mismatch=="logic" {gs.code[0]=1} else {gs.revision[0]=1}
        for _ in 0..<2000 {
            if gs.phase==.Ended {break}
            live_step(n)
        }
        testing.expectf(t,gs.phase==.Ended && strings.contains(gs.reason,"differs"),"%s: %v %s",mismatch,gs.phase,gs.reason)
    }
}

@(test)
only_ready_for_the_last_scene_reopens_guest_writes :: proc(t:^testing.T) {
    st:=new(Collab_State);defer free(st)
    st.role,st.phase=.Host,.Joined
    p:=&st.peers[1]
    p^={client=7,used=true,admitted=true,role=.Writer,snapshot=2}
    defer collab_peer_free(p)
    for sequence in ([]u64{1,2}) {
        w:serial.Writer
        collab_begin(&w,.Ready)
        serial.write_scalar(&w,sequence)
        collab_receive(nil,st,1,serial.writer_bytes(&w),0)
        testing.expect_value(t,collab_writes(p),sequence==2)
    }
}

@(test)
presence_between_reliable_fragments_keeps_the_proposal_whole :: proc(t:^testing.T) {
    st:=new(Collab_State);defer free(st)
    st.role,st.phase=.Host,.Joined
    peer:=&st.peers[1]
    peer^={used=true,joined=true,admitted=true,role=.Writer,connection=1}
    defer collab_peer_free(peer)
    // A small datagram of presence must not finish or clear the first fragment.
    begin:=[]u8{u8(Collab_Message.Proposal),1,0,0,0}
    collab_command(nil,st,{kind=.Message,connection=1,channel=CONTROL_CHANNEL,data=begin,more=true},0)
    collab_command(nil,st,{kind=.Message,connection=1,channel=PRESENCE_CHANNEL,data={u8(Collab_Message.Presence)}},0)
    testing.expect_value(t,string(peer.incoming[:]),string(begin))
}

// A build the guest already made of revision, waiting for a quiet frame.
@(private="file")
live_built_next :: proc(e:^Live_End,revision:vcs.Revision,code:store.Hash) -> ^Live_Open {
    next:=new(Live_Open,runtime.heap_allocator())
    next.in_place,next.kept,next.revision,next.code=true,true,revision,code
    next.started=time.tick_now()
    next.stage=next.started
    next.library.info=test_world_info(&e.world)^
    next.world=core.world_layout_hash(&next.library.info)
    e.s.live_next=next
    return next
}

// The host's sources change and its build of them loads: what live_built
// offers goes up, as its thread would say.
@(private="file")
live_host_builds :: proc(t:^testing.T,host:^Live_End,text:string) -> (revision:vcs.Revision,ok:bool) {
    source:=fmt.tprintf("%s/game/main.odin",host.root)
    if !testing.expect(t,os.write_entire_file(source,transmute([]u8)text)==nil) {return}
    kai_touched(&host.s,source)
    host.s.build.sources=code_fingerprint(host.root)
    st:=collab_state(&host.s)
    live_built(&host.s)
    if !testing.expectf(t,st.phase==.Updating,"the build is offered: %v %s",st.phase,st.reason) {return}
    st.link.offered=st.asked
    return st.asked,true
}

// A host on a Kai workspace of its own and the guest of its session, which
// runs the host's build of first in a checkout.
@(private="file")
Live_Kept :: struct {
    n:Live_Net,
    host,guest:Live_End,
    kai:Kai,
    authorship:Kai_Authorship,
    host_build,guest_build:Build_State,
    owner:Editor_Window,
    first:vcs.Revision,
}

@(private="file")
live_kept_init :: proc(t:^testing.T,k:^Live_Kept,name:string) -> bool {
    host,guest:=&k.host,&k.guest
    ok:=live_net_init(t,&k.n,host,guest,name,.Writer)
    host.s.kai,host.s.kai_authorship,host.s.build=&k.kai,&k.authorship,&k.host_build
    if !ok {return false}
    os.make_directory(fmt.tprintf("%s/game",host.root))
    if !testing.expect(t,os.write_entire_file(fmt.tprintf("%s/project.mirai",host.root),[]u8{'x'})==nil) ||
       !testing.expect(t,os.write_entire_file(fmt.tprintf("%s/game/main.odin",host.root),transmute([]u8)string("package game\n"))==nil) {return false}
    if !testing.expect_value(t,document_file_give(&host.s,"world.scene"),Document_Error.None) ||
       !testing.expect_value(t,kai_enable(&host.s),"") {return false}
    hs,gs:=collab_state(&host.s),collab_state(&guest.s)
    code,read:=live_code_hash(host.root)
    first,problem:=collab_revision(&host.s)
    if !testing.expect(t,read && problem==.None && first!={}) {return false}
    hs.revision,hs.asked,hs.code,hs.link.offered=first,first,code,first
    gs.revision,gs.code=first,code
    if !live_until(t,&k.n,"join",live_joined) {return false}
    g:=&guest.s
    g.live=new(Live_Open,runtime.heap_allocator())
    g.live.revision,g.live.code=first,code
    g.build=&k.guest_build
    g.libraries.allocator=context.allocator
    k.owner,k.first={live=g.live},first
    return true
}

@(private="file")
live_kept_destroy :: proc(k:^Live_Kept) {
    g:=&k.guest.s
    collab_close(g)
    live_dispose(g.live)
    g.live=nil
    // The test image borrows the fixture's metadata, freed with its World.
    delete(g.libraries)
    delete(g.library_stamp)
    delete(k.guest.app.step_ns)
    kai_close(&k.host.s)
    live_net_destroy(&k.n)
    delete(k.authorship.items)
    delete(k.authorship.waiting)
}

// The host loads other logic over the same World. Its guest stays on the
// connection it has: edits cross both ways while it builds, the switch takes
// no snapshot, Play waits for the build, and of two builds in a row the
// guest goes for the last one. Leaving cancels what it was building.
@(test)
a_build_of_the_same_world_keeps_the_guest_and_its_edits :: proc(t:^testing.T) {
    k:=new(Live_Kept);defer free(k)
    ok:=live_kept_init(t,k,"live-kept")
    defer live_kept_destroy(k)
    if !ok {return}
    n,host,guest,g,owner,first:=&k.n,&k.host,&k.guest,&k.guest.s,&k.owner,k.first
    hs,gs:=collab_state(&host.s),collab_state(g)
    here,connection,snapshot,key,epoch:=g.live,hs.peers[1].connection,hs.peers[1].snapshot,gs.pair.public,guest.edits.epoch
    testing.expect(t,!live_waiting(g))

    second,built:=live_host_builds(t,host,"package game\n// 2\n")
    if !built {return}
    testing.expect(t,second!=first && hs.peers[1].behind && hs.peers[1].joined && !hs.peers[1].obsolete)
    // Both edit while the revision goes up and the guest still runs the old build.
    made,placed:=entity_create(g,{name="Lamp",named=true}),entity_create(&host.s,{name="Crate 2",named=true})
    prefab_fixture_step(&guest.f)
    prefab_fixture_step(&host.f)
    lamp,crate:=api_entity_id(edited_world(g),made),api_entity_id(edited_world(&host.s),placed)
    next:=live_built_next(guest,second,hs.code)
    for _ in 0..<2000 {
        live_step(n)
        if gs.revision==second && api_entity(edited_world(&host.s),lamp)!=core.NONE && api_entity(edited_world(g),crate)!=core.NONE {break}
    }
    testing.expect(t,hs.phase==.Joined && hs.publish_ms>0 && gs.phase==.Joined && gs.kept && gs.revision==second)
    testing.expect(t,api_entity(edited_world(&host.s),lamp)!=core.NONE,"the guest's edit travelled while the host published")
    testing.expect(t,api_entity(edited_world(g),crate)!=core.NONE,"the host's edit travelled to the guest it kept")
    testing.expect(t,g.live_next==next && collab_of(g).pending==nil && live_waiting(g))
    testing.expect_value(t,play_begin(g,2,1,0,0),LIVE_WAIT_PLAY)
    _,_,offered:=collab_host_offer(g)
    testing.expect(t,!offered && !collab_play_scene(g,1),"the host's game runs a build this guest has not loaded")

    if !testing.expect(t,!live_replace(g,owner)) {return}
    timing:=g.live.timing
    testing.expect(t,collab_state(g)==gs && gs.phase==.Joined && gs.pair.public==key && gs.code==hs.code)
    testing.expect(t,g.live==here && owner.live==here && g.live_next==nil && g.live.revision==second && !live_waiting(g))
    testing.expect(t,timing.continued && timing.reloaded && timing.total_ms>=timing.interrupted_ms && guest.edits.epoch==epoch)
    made=entity_create(g,{name="Chair",named=true})
    prefab_fixture_step(&guest.f)
    chair:=api_entity_id(edited_world(g),made)
    for _ in 0..<2000 {
        live_step(n)
        if !hs.peers[1].behind && api_entity(edited_world(&host.s),chair)!=core.NONE {break}
    }
    testing.expect(t,!hs.peers[1].behind && hs.peers[1].joined && api_entity(edited_world(&host.s),chair)!=core.NONE)
    testing.expect(t,hs.peers[1].connection==connection && hs.peers[1].snapshot==snapshot,"no new connection or snapshot")
    status:=new(Api_Collab_Status,context.temp_allocator)
    method:=api.Method{result_id=Api_Collab_Status}
    api_collab_result(g,&api.Call{method=&method,result=status,allocator=context.temp_allocator})
    testing.expect(t,status.phase==.Joined && status.join_timing.continued && !status.updating && status.temporary)

    // The guest has built one revision when the host names the next: it
    // loads the first on the same connection and builds the last.
    third,again:=live_host_builds(t,host,"package game\n// 3\n")
    if !again {return}
    next=live_built_next(guest,third,hs.code)
    for _ in 0..<2000 {
        live_step(n)
        if gs.revision==third {break}
    }
    fourth,last:=live_host_builds(t,host,"package game\n// 4\n")
    if !last {return}
    for _ in 0..<2000 {
        live_step(n)
        if gs.revision==fourth {break}
    }
    testing.expect(t,gs.revision==fourth && gs.phase==.Joined && g.live_next==next && hs.peers[1].behind)
    if !testing.expect(t,!live_replace(g,owner)) {return}
    c:=collab_of(g)
    testing.expect(t,collab_state(g)==gs && gs.phase==.Joined && g.live.revision==third && live_waiting(g))
    if testing.expect(t,c.pending!=nil,"the last revision is being built") {
        testing.expect(t,c.pending.prepare.revision==fourth && c.pending.prepare.kept)
    }
    collab_leave(g)
    testing.expect(t,c.pending==nil && g.live_next==nil && collab_state(g)==nil && g.live_return)
}

// A host whose build lays the World out otherwise keeps no guest: each ends
// its session and comes back for the scene whole, on the build it makes then.
@(test)
a_build_of_another_world_reconnects_the_guest :: proc(t:^testing.T) {
    k:=new(Live_Kept);defer free(k)
    ok:=live_kept_init(t,k,"live-other")
    defer live_kept_destroy(k)
    if !ok {return}
    host,g:=&k.host,&k.guest.s
    hs,gs:=collab_state(&host.s),collab_state(g)
    // The build the host shared so far laid its storages out otherwise.
    hs.world+=1
    second,built:=live_host_builds(t,host,"package game\n// 2\n")
    if !built {return}
    testing.expect(t,hs.peers[1].obsolete && !hs.peers[1].joined && !hs.peers[1].behind)
    for _ in 0..<2000 {
        live_step(&k.n)
        if gs.phase==.Ended {break}
    }
    c:=collab_of(g)
    testing.expect(t,gs.phase==.Ended && !gs.kept && live_waiting(g) && !collab_active(g))
    if testing.expect(t,c.pending!=nil,"the guest prepares the build it joins again with") {
        testing.expect(t,c.pending.prepare.revision==second && !c.pending.prepare.kept)
    }
    collab_leave(g)
    testing.expect(t,c.pending==nil && collab_state(g)==nil && g.live_return)
}

// A guest the host kept is current only once its Hello names the host's
// revision: one of an earlier build stays behind, in the session.
@(test)
a_kept_guest_is_current_at_the_hosts_revision_only :: proc(t:^testing.T) {
    st:=new(Collab_State);defer free(st)
    st.role,st.phase,st.layout,st.revision,st.code=.Host,.Joined,5,{0=2},{0=7}
    p:=&st.peers[1]
    p^={client=7,used=true,admitted=true,joined=true,behind=true,role=.Writer,key={0=1},connection=1}
    defer collab_peer_free(p)
    hello :: proc(st:^Collab_State,revision:vcs.Revision,client:u64) {
        revision:=revision
        w:serial.Writer
        collab_begin(&w,.Hello)
        serial.write_scalar(&w,st.layout)
        serial.write_bytes(&w,revision[:])
        serial.write_bytes(&w,st.code[:])
        serial.write_string(&w,"Ben")
        serial.write_scalar(&w,client)
        collab_receive(nil,st,1,serial.writer_bytes(&w),0)
    }
    hello(st,{0=1},7)
    testing.expect(t,p.behind && collab_writes(p),"an earlier build keeps editing and stays behind")
    hello(st,st.revision,8)
    testing.expect(t,p.behind,"another editor cannot speak for this one")
    hello(st,st.revision,7)
    testing.expect(t,!p.behind && collab_writes(p) && p.snapshot==0 && len(p.out)==0,"no scene follows")
    hello(st,st.revision,7)
    testing.expect(t,!p.behind && p.client==7,"a current guest says Hello once")
}

@(test)
a_replacement_introduction_releases_the_old_connection_even_without_hello :: proc(t:^testing.T) {
    n:=new(Live_Net)
    host,guest:=new(Live_End),new(Live_End)
    defer {free(n);free(host);free(guest)}
    ok:=live_net_init(t,n,host,guest,"live-orphan",.Writer)
    defer live_net_destroy(n)
    if !ok || !live_until(t,n,"join",live_joined) {return}
    hs,gs:=collab_state(&host.s),collab_state(&guest.s)
    hs.link.guests[0].node[0]~=1
    hs.link.roles_moved+=1
    live_step(n)
    testing.expect(t,!hs.peers[1].used && hs.phase==.Joined)
    for _ in 0..<100 {
        if gs.phase==.Ended {break}
        live_step(n)
    }
    testing.expect(t,gs.phase==.Ended)
}

@(test)
a_host_waits_for_the_edit_and_play_before_sharing_a_loaded_proposal :: proc(t:^testing.T) {
    k:=new(Live_Kept)
    defer free(k)
    ok:=live_kept_init(t,k,"live-postpone")
    defer live_kept_destroy(k)
    if !ok {return}
    s:=&k.host.s
    st:=collab_state(s)
    source:=fmt.tprintf("%s/game/main.odin",s.project_root)
    testing.expect_value(t,os.write_entire_file(source,"package game\n// loaded\n"),nil)
    kai_touched(s,source)
    s.build.sources=code_fingerprint(s.project_root)
    st.build_pending=true
    append(&st.live.pending,Live_Proposal{validation=.Loading,key=k.guest.key,client=st.peers[1].client})
    for hold in 0..<4 {
        s.edits.open,s.edits.commit,s.edits.preview=hold==0,hold==1,hold==2
        s.mode=hold==3?.Play:.Edit
        testing.expect(t,library_busy(s))
        if hold==0 {live_built(s)}
        collab_host_poll(s,st)
        live_validation_poll(s,st)
        testing.expect(t,st.built_late && st.build_pending && len(st.live.pending)==1 &&
            st.phase==.Joined && st.asked==k.first && st.peers[1].joined)
    }
    s.mode=.Edit
    collab_host_poll(s,st)
    testing.expect(t,!st.built_late && !st.build_pending && len(st.live.pending)==0 &&
        st.phase==.Updating && st.asked!=k.first && st.peers[1].joined)
    c,e:=vcs.commit_get(&s.store,st.asked,context.temp_allocator)
    testing.expect(t,e==.None && len(c.coauthors)==1 && c.coauthors[0]==k.guest.key)
}

@(test)
live_sources_match_the_checkout_without_ignored_files_or_git_plugins :: proc(t:^testing.T) {
    a:=context.temp_allocator
    root:=base.test_folder(t,"live-ignored")
    m:=project.manifest_default("Game")
    base.text_set(m.sources[0].name[:],"external")
    base.text_set(m.sources[0].url[:],"https://example.com/external.git")
    base.text_set(m.sources[0].commit[:],"e0509415e4a0e0509415e4a0e0509415e4a0e050")
    testing.expect_value(t,os.write_entire_file(project.path(root,project.PROJECT_FILE,allocator=a),
        project.manifest_text(&m,a)),nil)
    testing.expect_value(t,os.write_entire_file(project.path(root,".kaiignore",allocator=a),
        "game/private/\n*_local.odin\n/shaders/\n"),nil)
    expected,read:=live_code_hash(root)
    if !testing.expect(t,read) {return}
    for path in ([]string{"game/private/x_test.odin","editor/tools_local.odin",
                         "plugins/external/plugin.mirai","shaders/x.slang"}) {
        full:=project.path(root,path,allocator=a)
        testing.expect_value(t,os.make_directory_all(os.dir(full)),nil)
        testing.expect_value(t,os.write_entire_file(full,"local"),nil)
        packages:=make([dynamic]string,a)
        hash,ok:=live_code_hash(root,packages=&packages)
        testing.expectf(t,ok && hash==expected && len(packages)==0,"%s is local",path)
    }
    _,accepted:=live_code_hash(root,{{path="game/private/new.odin",data={1}}})
    testing.expect(t,!accepted)
}

// Guest collab_file_put applies live asset updates and removals into r.memory
// over a virtual store-backed registry without creating any files under assets/.
@(test)
guest_collab_file_put_updates_virtual_store_asset_in_memory_without_disk_writes :: proc(t:^testing.T) {
    n:=new(Live_Net);defer free(n)
    host_end,guest_end:=new(Live_End),new(Live_End)
    defer {free(host_end);free(guest_end)}
    ok:=live_net_init(t,n,host_end,guest_end,"collab-virtual-put",.Writer)
    defer live_net_destroy(n)
    if !ok {return}
    a:=context.temp_allocator

    mat_id:=base.Asset_Id{95,1}
    info:=asset.MATERIAL_DEFAULTS
    info.roughness=0.2
    initial,e1:=asset.material_bytes(&host_end.assets.types,{id=mat_id,info=info},a)
    if !testing.expect_value(t,e1,asset.Error.None) {return}

    // Host holds the asset on disk; guest holds it virtually in store.Store with zero assets/ on disk.
    host_mat:=project.path(host_end.s.assets_root,"materials/crate.mat",allocator=a)
    testing.expect_value(t,os.make_directory_all(os.dir(host_mat)),nil)
    testing.expect_value(t,os.write_entire_file(host_mat,initial),nil)
    testing.expect_value(t,asset.registry_refresh(&host_end.assets.registry,{"materials/crate.mat"}),asset.Error.None)

    testing.expect_value(t,os.remove_all(guest_end.s.assets_root),nil)
    testing.expect(t,!os.exists(guest_end.s.assets_root))
    mat_addr,pe:=store.put(&guest_end.s.store,initial)
    if !testing.expect_value(t,pe,store.Error.None) {return}
    testing.expect_value(t,store.commit(&guest_end.s.store),store.Error.None)
    virtual_assets:host.Assets
    if !testing.expect(t,host.assets_init(&virtual_assets,{root=guest_end.s.assets_root,storage=&guest_end.s.store,store_entries={{path="materials/crate.mat",address=mat_addr,size=u64(len(initial))}}})) {return}
    defer {
        guest_end.app.assets=&guest_end.assets
        host.assets_destroy(&virtual_assets)
    }
    guest_end.app.assets=&virtual_assets
    gr:=&virtual_assets.registry

    loaded_before:=host.assets_material(&virtual_assets,mat_id)
    testing.expect(t,loaded_before!=nil && !loaded_before.failed && loaded_before.info.roughness==0.2)

    if !live_until(t,n,"virtual guest joins",live_joined) {return}

    // Host updates crate.mat and broadcasts via collab_files_send; guest receives in r.memory only.
    info.roughness=0.9
    updated,e2:=asset.material_bytes(&host_end.assets.types,{id=mat_id,info=info},a)
    if !testing.expect_value(t,e2,asset.Error.None) {return}
    testing.expect_value(t,os.write_entire_file(host_mat,updated),nil)
    testing.expect_value(t,asset.registry_refresh(&host_end.assets.registry,{"materials/crate.mat"}),asset.Error.None)
    collab_file_changed(&host_end.s,"materials/crate.mat")

    if !live_until(t,n,"guest receives updated material in memory",proc(n:^Live_Net) -> bool {
        held,found:=asset.registry_memory_find(files_registry(&n.guest.s),"materials/crate.mat")
        return found && !held.removed
    }) {return}

    testing.expect(t,!os.exists(guest_end.s.assets_root),"collab_file_put never writes to guest assets/ on disk")
    loaded_after:=host.assets_material(&virtual_assets,mat_id)
    testing.expect(t,loaded_after!=nil && !loaded_after.failed && loaded_after.info.roughness==0.9)

    // Host removes crate.mat; guest records tombstone in r.memory without touching disk.
    testing.expect_value(t,os.remove(host_mat),nil)
    testing.expect_value(t,asset.registry_refresh(&host_end.assets.registry,{"materials/crate.mat"}),asset.Error.None)
    collab_file_changed(&host_end.s,"materials/crate.mat",removed=true)
    if !live_until(t,n,"guest receives asset removal in memory",proc(n:^Live_Net) -> bool {
        held,found:=asset.registry_memory_find(files_registry(&n.guest.s),"materials/crate.mat")
        return found && held.removed
    }) {return}

    _,still_found:=asset.registry_find(gr,mat_id)
    testing.expect(t,!still_found,"removed virtual asset is hidden from registry")
    testing.expect(t,!os.exists(guest_end.s.assets_root),"removal never touches guest assets/ on disk")
}

// Guest joining when local project is on a diverged branch or ahead pulls only
// missing objects into store, leaves its personal workspace byte-for-byte
// untouched, and runs the host's revision virtually. When the guest lacks the
// repo locally, cloning pulls it locally (even before main is published) while
// reusing objects already present in the machine store.
@(test)
guest_joins_across_branches_and_pulls_missing_project_reusing_store :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"collab-branch-pull") {return}
    defer hub.server_stop(&sv)
    folder:=base.test_folder(t,"collab-branch-pull-work")
    if folder=="" {return}
    a:=context.temp_allocator

    host_store,hse:=store.open(project.path(folder,"host-store",allocator=a))
    if !testing.expect_value(t,hse,store.Error.None) {return}
    defer store.close(&host_store)
    server:=kai_server_text(&sv)
    admin:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&admin,&host_store),vcs.Error.None) {return}
    defer remote.machine_close(&admin)
    testing.expect_value(t,remote.machine_profile_set(&admin,"Ana","PC"),vcs.Error.None)
    if !testing.expect_value(t,remote.machine_login(&admin,server,"ana","Ana","pc"),vcs.Error.None) {return}
    team,oe:=remote.machine_team_create(&admin,"studio","studio")
    if !testing.expect_value(t,oe,vcs.Error.None) {return}

    // Host creates a real Kai project with a large shared asset (64 KiB) and a host-only asset.
    host_dir:=project.path(folder,"host-proj",allocator=a)
    testing.expect_value(t,os.make_directory_all(project.path(host_dir,"game",allocator=a)),nil)
    testing.expect_value(t,os.make_directory_all(project.path(host_dir,"assets/materials",allocator=a)),nil)
    testing.expect_value(t,os.write_entire_file(project.path(host_dir,project.PROJECT_FILE,allocator=a),`{"name":"Game"}`),nil)
    testing.expect_value(t,os.write_entire_file(project.path(host_dir,"game/main.odin",allocator=a),"package game\nbase_val :: 1\n"),nil)
    shared_payload:=live_bytes(64<<10,41);defer delete(shared_payload)
    testing.expect_value(t,os.write_entire_file(project.path(host_dir,"assets/shared.bin",allocator=a),shared_payload),nil)

    hp:=new(ka.Project,a)
    if !testing.expect_value(t,ka.project_create(hp,host_dir,&host_store),vcs.Error.None) {return}
    defer ka.project_close(hp)
    link,le:=ka.project_join(hp,&admin,authority.team_owner(team),.Private)
    if !testing.expect_value(t,le,vcs.Error.None) {return}
    base_rev,_,pe:=ka.push(hp,&admin,{closing="base"},nil)
    if !testing.expect_value(t,pe,vcs.Error.None) {return}

    // Host advances onto a feature branch (backed up as device head, NOT main).
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    host_mat_id:=base.Asset_Id{99,7}
    host_mat_info:=asset.MATERIAL_DEFAULTS
    host_mat_info.roughness=0.77
    host_mat_bytes,me:=asset.material_bytes(&types,{id=host_mat_id,info=host_mat_info},a)
    if !testing.expect_value(t,me,asset.Error.None) {return}
    testing.expect_value(t,os.write_entire_file(project.path(host_dir,"game/host.odin",allocator=a),"package game\nhost_only :: 2\n"),nil)
    testing.expect_value(t,os.write_entire_file(project.path(host_dir,"assets/materials/host.mat",allocator=a),host_mat_bytes),nil)
    snap,se_err:=ka.snapshot(&hp.workspace)
    if !testing.expect_value(t,se_err,vcs.Error.None) {return}
    host_rev:=snap.revision
    if _,be:=ka.backup(&host_store,&admin,link,host_rev);!testing.expect_value(t,be,vcs.Error.None) {return}
    _ = base_rev

    Case :: struct {name:string,diverged:bool,ahead:bool}
    cases:=[]Case{
        {name="diverged-branch",diverged=true},
        {name="ahead-of-host",ahead=true},
    }
    for c in cases {
        gstore,ge:=store.open(project.path(folder,fmt.tprintf("%s-store",c.name),allocator=a))
        if !testing.expect_value(t,ge,store.Error.None) {return}
        defer store.close(&gstore)
        gteam:remote.Machine
        if !testing.expect_value(t,remote.machine_open(&gteam,&gstore),vcs.Error.None) {return}
        defer remote.machine_close(&gteam)
        testing.expect_value(t,remote.machine_profile_set(&gteam,"Ben",c.name),vcs.Error.None)

        ase:remote.Session
        if !testing.expect_value(t,remote.machine_connect(&admin,&ase),vcs.Error.None) {return}
        secret,ie:=remote.invite_make(&ase,{.Team,([16]u8)(team)},.Writer,3600)
        remote.session_close(&ase)
        if !testing.expect_value(t,ie,vcs.Error.None) {return}
        _,je:=remote.machine_invite_redeem(&gteam,server,secret,gteam.device,"Ben",gteam.device)
        if !testing.expect_value(t,je,vcs.Error.None) {return}

        local_dir:=project.path(folder,fmt.tprintf("%s-local",c.name),allocator=a)
        if _,ce:=ka.project_clone_folder(&gstore,&gteam,local_dir,link.repo);!testing.expect_value(t,ce,vcs.Error.None) {return}
        gp:=new(ka.Project,a)
        if !testing.expect_value(t,ka.project_open(gp,local_dir,&gstore),vcs.Error.None) {return}
        defer ka.project_close(gp)
        if c.ahead {
            // Pull host's branch first, then add an unpushed local commit on top so guest is strictly ahead.
            gse_pre:remote.Session
            if !testing.expect_value(t,remote.machine_connect(&gteam,&gse_pre),vcs.Error.None) {return}
            testing.expect_value(t,remote.pull_graph(&gse_pre,&gstore,link.repo,host_rev,nil),vcs.Error.None)
            testing.expect_value(t,remote.fetch_files(&gse_pre,&gstore,link.repo,host_rev),vcs.Error.None)
            remote.session_close(&gse_pre)
            _,sw_err:=ka.switch_to(gp,&gteam,{parents={host_rev},onto="main"},nil)
            if !testing.expect_value(t,sw_err,vcs.Error.None) {return}
        }
        personal_code:=fmt.tprintf("package game\npersonal_%s :: 99\n",c.name)
        personal_file:=project.path(local_dir,"game/personal.odin",allocator=a)
        testing.expect_value(t,os.write_entire_file(personal_file,personal_code),nil)
        _,comm_err:=ka.commit(gp,&gteam,"local work",nil,nil)
        if !testing.expect_value(t,comm_err,vcs.Error.None) {return}
        local_working:=vcs.repo_working(&gp.workspace.repo)

        // Join host_rev into a disposable live checkout with exclude={"assets"}.
        gse:remote.Session
        if !testing.expect_value(t,remote.machine_connect(&gteam,&gse),vcs.Error.None) {return}
        defer remote.session_close(&gse)
        prog:remote.Progress
        gse.progress=&prog
        lock:workspace.Lock
        live_dir:=live_checkout_new(project.path(folder,fmt.tprintf("%s-live",c.name),allocator=a),&lock)
        if !testing.expect(t,live_dir!="") {return}
        defer live_checkout_release(live_dir,&lock)
        record:vcs.Tree_Export
        defer vcs.export_free(&record)
        exclude:=[1]string{ASSETS_FOLDER}
        if !testing.expect_value(t,remote.export_revision(&gse,&gstore,link.repo,host_rev,live_dir,nil,&record,have={local_working},exclude=exclude[:]),vcs.Error.None) {return}
        if !testing.expect_value(t,live_assets_fetch(&gse,&gstore,link.repo,host_rev,ASSETS_FOLDER),vcs.Error.None) {return}

        // Verify shared 64 KiB asset was reused from store (not re-downloaded).
        downloaded:=sync.atomic_load(&prog.bytes)
        testing.expectf(t,downloaded<i64(len(shared_payload)),"%s reused shared asset (downloaded=%d)",c.name,downloaded)
        // Verify guest live checkout has host's code, zero assets/ on disk, and virtual assets read cleanly.
        testing.expect(t,os.is_file(project.path(live_dir,"game/host.odin",allocator=a)))
        testing.expect(t,!os.exists(project.path(live_dir,"game/personal.odin",allocator=a)))
        testing.expect(t,!os.exists(project.path(live_dir,ASSETS_FOLDER,allocator=a)))
        entries,ee:=live_tree_asset_entries(&gstore,host_rev,ASSETS_FOLDER,a)
        if !testing.expect_value(t,ee,vcs.Error.None) {return}
        mgr:host.Assets
        if !testing.expect(t,host.assets_init(&mgr,{root=project.path(live_dir,ASSETS_FOLDER,allocator=a),storage=&gstore,store_entries=entries})) {return}
        loaded:=host.assets_material(&mgr,host_mat_id)
        testing.expect(t,loaded!=nil && !loaded.failed && loaded.info.roughness==0.77)
        host.assets_destroy(&mgr)
        // Verify personal workspace stayed byte-for-byte untouched on its own revision.
        kept_bytes,read_err:=os.read_entire_file(personal_file,a)
        testing.expect(t,read_err==nil && string(kept_bytes)==personal_code)
        testing.expect_value(t,vcs.repo_working(&gp.workspace.repo),local_working)
    }

    // Missing local project case: guest has shared_payload already in its store (e.g. from another project),
    // does NOT have this repo locally, and clones it on join (including an unpushed-main fallback repo!).
    for unpushed in ([2]bool{false,true}) {
        tag:="unpushed" if unpushed else "published"
        target_repo:=link.repo
        target_rev:=host_rev
        if unpushed {
            unpub_dir:=project.path(folder,"unpub-host",allocator=a)
            testing.expect_value(t,os.make_directory_all(project.path(unpub_dir,"game",allocator=a)),nil)
            testing.expect_value(t,os.make_directory_all(project.path(unpub_dir,"assets",allocator=a)),nil)
            testing.expect_value(t,os.write_entire_file(project.path(unpub_dir,project.PROJECT_FILE,allocator=a),`{"name":"Fresh"}`),nil)
            testing.expect_value(t,os.write_entire_file(project.path(unpub_dir,"game/main.odin",allocator=a),"package game\nfresh :: 1\n"),nil)
            testing.expect_value(t,os.write_entire_file(project.path(unpub_dir,"assets/shared.bin",allocator=a),shared_payload),nil)
            up:=new(ka.Project,a)
            if !testing.expect_value(t,ka.project_create(up,unpub_dir,&host_store),vcs.Error.None) {return}
            defer ka.project_close(up)
            ulink,ule:=ka.project_join(up,&admin,authority.team_owner(team),.Private)
            if !testing.expect_value(t,ule,vcs.Error.None) {return}
            target_repo=ulink.repo
            target_rev=vcs.repo_working(&up.workspace.repo)
            if _,be:=ka.backup(&host_store,&admin,ulink,target_rev);!testing.expect_value(t,be,vcs.Error.None) {return}
        }
        gstore,ge:=store.open(project.path(folder,fmt.tprintf("missing-%s-store",tag),allocator=a))
        if !testing.expect_value(t,ge,store.Error.None) {return}
        defer store.close(&gstore)
        // Pre-seed guest's machine-wide store with shared_payload (simulating another project on the machine).
        _,seed_err:=store.put(&gstore,shared_payload)
        if !testing.expect_value(t,seed_err,store.Error.None) {return}
        testing.expect_value(t,store.commit(&gstore),store.Error.None)

        gteam:remote.Machine
        if !testing.expect_value(t,remote.machine_open(&gteam,&gstore),vcs.Error.None) {return}
        defer remote.machine_close(&gteam)
        testing.expect_value(t,remote.machine_profile_set(&gteam,"Ben",tag),vcs.Error.None)
        ase:remote.Session
        if !testing.expect_value(t,remote.machine_connect(&admin,&ase),vcs.Error.None) {return}
        secret,ie:=remote.invite_make(&ase,{.Team,([16]u8)(team)},.Writer,3600)
        remote.session_close(&ase)
        if !testing.expect_value(t,ie,vcs.Error.None) {return}
        _,je:=remote.machine_invite_redeem(&gteam,server,secret,gteam.device,"Ben",gteam.device)
        if !testing.expect_value(t,je,vcs.Error.None) {return}

        clone_dir:=project.path(folder,fmt.tprintf("missing-%s-cloned",tag),allocator=a)
        pulled,ce:=ka.project_clone_folder(&gstore,&gteam,clone_dir,target_repo,fallback=target_rev)
        if !testing.expect_value(t,ce,vcs.Error.None) {return}
        testing.expectf(t,pulled.bytes<i64(len(shared_payload)),"%s clone reused pre-seeded store object (pulled=%d)",tag,pulled.bytes)
        testing.expect(t,os.is_file(project.path(clone_dir,project.PROJECT_FILE,allocator=a)))
        testing.expect(t,os.is_file(project.path(clone_dir,"assets/shared.bin",allocator=a)))
        // Verify collab_local_project_find locates the newly pulled local project.
        dummy:=Session{store=gstore}
        found_dir,found_ok:=collab_local_project_find(&dummy,&gteam,team,target_repo,fmt.tprintf("missing-%s-cloned",tag),folder)
        testing.expect(t,found_ok && project.path_same(found_dir,clone_dir))
    }
}
