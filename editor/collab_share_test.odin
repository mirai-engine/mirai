package editor

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "mirai:asset"
import "mirai:cook/import/sources"
import ka "mirai:cook/kai"
import "mirai:cook/share"
import "mirai:core"
import "mirai:editor/history"
import vcs "mirai:kai"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"

// An editor of a session over a simulated network: its project at its root,
// its assets under assets/ and a store of its own.
@(private="file")
Share_End :: struct {
    using f:Prefab_Fixture,
    store_root:string,
    away:bool, // its editor draws no frames: only the pump of its session runs
}

@(private="file")
share_end_init :: proc(t:^testing.T,e:^Share_End,name:string) -> bool {
    if !prefab_fixture_init(t,&e.f,name) {return false}
    assets:=fmt.aprintf("%s/assets",e.root)
    os.make_directory_all(assets)
    asset.registry_destroy(&e.assets.registry)
    asset.registry_init(&e.assets.registry,assets)
    e.s.assets_root=assets
    e.s.project_root=e.root
    e.s.has_project=true
    e.store_root=base.test_folder(t,fmt.tprintf("%s-store",name))
    opened,error:=store.open(e.store_root)
    if !testing.expect_value(t,error,store.Error.None) {return false}
    e.s.store=opened
    w:=edited_world(&e.s)
    core.world_settle(w)
    history.edits_reset(&e.edits,w)
    return true
}

@(private="file")
share_end_destroy :: proc(e:^Share_End) {
    collab_close(&e.s)
    store.close(&e.s.store)
    delete(e.s.assets_root)
    prefab_fixture_destroy(&e.f)
}

// frame: the temporary memory of the editors' frames, freed and written over at the end of each.
@(private="file")
Share_Net :: struct {
    sim:wire.Sim_Network,
    now:f64,
    host,guest:^Share_End,
    frame:mem.Arena,
    frame_bytes:[]u8,
    cli:^Share_Cli,
}

@(private="file")
Share_Cli :: struct {
    host:wire.Host,
    node:share.Node,
}

@(private="file")
share_cli_init :: proc(t:^testing.T,n:^Share_Net,cli:^Share_Cli,s:^store.Store,mode:wire.Mode,key:wire.Invite_Key,endpoint:int) -> bool {
    transport:=wire.sim_endpoint_transport(&n.sim,endpoint)
    error:=share.host_init(&cli.host,mode,transport,key)
    if !testing.expect_value(t,error,wire.Error.None) {wire.host_destroy(&cli.host);return false}
    if !testing.expect_value(t,share.node_init(&cli.node,s),.None) {
        share.node_destroy(&cli.node)
        wire.host_destroy(&cli.host)
        return false
    }
    share.node_host(&cli.node,&cli.host)
    n.cli=cli
    return true
}

@(private="file")
share_cli_destroy :: proc(n:^Share_Net) {
    if n.cli==nil {return}
    share.node_destroy(&n.cli.node)
    wire.host_destroy(&n.cli.host)
}

// One millisecond of the network: each editor updates its session as a frame
// does between frames (one away pumps its node alone, as its thread does),
// then its host sends, and the frame's temporary memory goes.
@(private="file")
share_step :: proc(n:^Share_Net) {
    context.temp_allocator=mem.arena_allocator(&n.frame)
    n.now+=0.001
    wire.sim_network_advance(&n.sim,n.now)
    for e in ([2]^Share_End{n.host,n.guest}) {
        if st:=collab_state(&e.s);st!=nil {
            st.now=n.now
            if e.away {share.node_pump(st.node,n.now)} else {collab_update(&e.s)}
        }
        if st:=collab_state(&e.s);st!=nil {wire.host_update(&st.host,n.now)}
        if !e.away {prefab_fixture_step(&e.f)}
    }
    if cli:=n.cli;cli!=nil {
        share.node_pump(&cli.node,n.now)
        wire.host_update(&cli.host,n.now)
    }
    // As the end of a frame, and the next one writing over that memory: what the thread of a
    // join holds is its own.
    free_all(context.temp_allocator)
    mem.set(raw_data(n.frame_bytes),0xaa,64<<10)
}

// Steps until the guest is in the scene, opening the project or its session ended.
// The clock moves only while its join waits for it, as a join of cook/share runs in its tests.
@(private="file")
share_until_ready :: proc(t:^testing.T,n:^Share_Net,updates:=0,ended:=false) -> bool {
    for steps:=0;steps<600_000; {
        if host:=collab_state(&n.host.s);host!=nil && host.offer!=nil {
            thread.join(host.offer.thread)
        }
        st:=collab_state(&n.guest.s)
        if !testing.expect(t,st!=nil) {return false}
        if st.phase==.Ended {return ended || testing.expectf(t,false,"the session ended: %s",st.reason)}
        if st.phase==.Joined && st.updates>=updates && (updates==0 || st.join.finished) {
            return !ended || testing.expect(t,false,"the guest entered the scene")
        }
        if st.join!=nil && st.join.opening {return true}
        if j:=st.join;j!=nil && !j.finished && !sync.atomic_load(&j.done) && !share.node_waiting(st.node) {
            thread.yield()
            continue
        }
        share_step(n)
        steps+=1
    }
    return testing.expect(t,false,"the guest did not join in 600 virtual seconds")
}

@(private="file")
share_start_host :: proc(t:^testing.T,n:^Share_Net,endpoint:int) -> bool {
    context.temp_allocator=mem.arena_allocator(&n.frame)
    transport:=wire.sim_endpoint_transport(&n.sim,endpoint)
    error:=collab_host(&n.host.s,0,"Ana",transport)
    if !testing.expectf(t,error==.None,"%s",collab_error_text(error)) {return false}
    st:=collab_state(&n.host.s)
    if !testing.expect_value(t,st.phase,Collab_Phase.Updating) {return false}
    testing.expect_value(t,st.code_length,0)
    digits:[64]u8
    _,pending:=store.ref_get(&n.host.s.store,share.NAMESPACE,
        share.offer_name(st.invite.secret,&digits))
    testing.expect_value(t,pending,store.Error.Missing)
    share_step(n)
    if !testing.expect(t,st.offer!=nil) {return false}
    thread.join(st.offer.thread)
    share_step(n)
    return testing.expectf(t,st.phase==.Joined,"the host did not offer its project: %s",st.reason)
}

// The host shares, the guest joins with the code of its invitation at the host's place on the
// network; each session on endpoints of its own, which nothing of an earlier one reaches.
@(private="file")
share_join :: proc(t:^testing.T,n:^Share_Net,first:=0,folder:="") -> bool {
    context.temp_allocator=mem.arena_allocator(&n.frame)
    if !share_start_host(t,n,first) {return false}
    code:=wire.invite_encode(wire.invite_make(collab_state(&n.host.s).invite,COLLAB_PORT),context.temp_allocator)
    error:=collab_join(&n.guest.s,code,"Ben",folder,at=wire.address_memory(first),
        transport=wire.sim_endpoint_transport(&n.sim,first+1))
    if !testing.expect_value(t,error,Collab_Error.None) {return false}
    return share_until_ready(t,n)
}

@(private="file")
share_file :: proc(root,path:string,text:string) {
    full:=fmt.tprintf("%s/%s",root,path)
    os.make_directory_all(os.dir(full))
    _=os.write_entire_file(full,transmute([]u8)text)
}

@(private="file")
share_text :: proc(root,path:string) -> string {
    data,error:=os.read_entire_file(fmt.tprintf("%s/%s",root,path),context.temp_allocator)
    return error==nil?string(data):"(none)"
}

// A short sound in a WAV file.
@(private="file")
share_wav :: proc(samples:int) -> []u8 {
    file:=make([]u8,44+samples*2,context.temp_allocator)
    put :: proc(file:[]u8,at:int,value:u32,size:int) {for i in 0..<size {file[at+i]=u8(value>>uint(8*i))}}
    copy(file,"RIFF");put(file,4,u32(len(file)-8),4);copy(file[8:],"WAVEfmt ")
    put(file,16,16,4);put(file,20,1,2);put(file,22,1,2);put(file,24,48000,4);put(file,28,96000,4)
    put(file,32,2,2);put(file,34,16,2)
    copy(file[36:],"data");put(file,40,u32(samples*2),4)
    for i in 0..<samples*2 {file[44+i]=u8(i*31+i>>7)}
    return file
}

// The host's project: files of its own and a package whose source then leaves
// the machine, so a guest gets its build from the host alone; and a crate in its scene.
@(private="file")
share_host_project :: proc(t:^testing.T,n:^Share_Net) -> (crate:base.Entity_Id,ok:bool) {
    root:=n.host.root
    share_file(root,"project.mirai","{\n  \"name\": \"Game\"\n}\n")
    share_file(root,"game/game.odin","package game\n")
    share_file(root,"assets/notes.txt","host 1\n")
    source_folder:=base.test_folder(t,"collab-share-sources")
    _=os.write_entire_file(fmt.tprintf("%s/beep.wav",source_folder),share_wav(4800))
    options:=sources.Library_Options{store=&n.host.s.store,root=root}
    report,error:=sources.ingest(fmt.tprintf("%s/beep.wav",source_folder),options,allocator=context.temp_allocator)
    if !testing.expectf(t,error.code==.None,"%s",error.message) {return}
    added:=sources.project_add(root,report.manifest,"assets/sounds",nil,options,context.temp_allocator)
    if !testing.expectf(t,len(added.failures)==0 && len(added.missing)==0,"%v",added) {return}
    testing.expect(t,os.remove(fmt.tprintf("%s/beep.wav",source_folder))==nil)
    s:=&n.host.s
    w:=edited_world(s)
    made:=entity_create(s,{name="Crate",named=true})
    core.world_settle(w)
    history.edits_reset(&n.host.edits,w)
    return api_entity_id(w,made),true
}

@(private="file")
share_net_init :: proc(t:^testing.T,n:^Share_Net,host,guest:^Share_End,name:string) -> bool {
    if !testing.expect(t,wire.sim_network_init(&n.sim,{seed=5,endpoints=4,packets=1<<16})) {return false}
    n.frame_bytes=make([]u8,16<<20)
    mem.arena_init(&n.frame,n.frame_bytes)
    n.host,n.guest=host,guest
    return share_end_init(t,host,fmt.tprintf("%s-host",name)) && share_end_init(t,guest,fmt.tprintf("%s-guest",name))
}

// A guest with an empty folder enters the session with the host's files, its
// packages listed and built from the host's store, and then its scene.
@(test)
a_guest_with_an_empty_folder_joins_with_the_hosts_files_and_packages_then_its_scene :: proc(t:^testing.T) {
    n:=new(Share_Net);defer free(n)
    host,guest:=new(Share_End),new(Share_End)
    defer {free(host);free(guest)}
    ok:=share_net_init(t,n,host,guest,"collab-share-empty")
    defer {share_end_destroy(guest);share_end_destroy(host);wire.sim_network_destroy(&n.sim);delete(n.frame_bytes)}
    if !ok {return}
    crate,made:=share_host_project(t,n)
    if !made || !share_join(t,n) {return}

    testing.expect_value(t,share_text(guest.root,"assets/notes.txt"),"host 1\n")
    testing.expect_value(t,share_text(guest.root,"game/game.odin"),"package game\n")
    testing.expect_value(t,share_text(guest.root,asset.PACKAGES_FILE),share_text(host.root,asset.PACKAGES_FILE))
    st:=collab_state(&guest.s)
    testing.expectf(t,len(st.join.report.kept)==0 && len(st.join.report.failed)==0 && len(st.join.report.packages.missing)==0,"%v",st.join.report)
    testing.expect_value(t,st.join.report.packages.fetched,1)
    listed,listed_error:=asset.root_packages(guest.root,guest.store_root,context.temp_allocator)
    testing.expect_value(t,listed_error,asset.Error.None)
    testing.expectf(t,len(listed.problems)==0 && len(listed.listed)>0,"%v",listed)
    for l in listed.listed {
        a:asset.Asset
        if testing.expectf(t,asset.asset_open_object(&a,&guest.s.store,l.object,context.temp_allocator)==.None,"%s is built on the guest",l.path) {asset.asset_close(&a)}
    }
    testing.expect(t,api_entity(edited_world(&guest.s),crate)!=core.NONE,"the guest has the host's scene")
    state:=share.join_progress_read(&st.join.progress)
    testing.expect_value(t,state.phase,share.Join_Phase.Done)
}

// A join moves while neither editor draws a frame, as the pumps of their
// sessions run on threads of their own: the guest gets the host's files with
// its editor still Connecting, the session's own commands waiting in its node,
// and enters the scene once it draws again.
@(test)
a_join_finishes_while_neither_editor_draws :: proc(t:^testing.T) {
    n:=new(Share_Net);defer free(n)
    host,guest:=new(Share_End),new(Share_End)
    defer {free(host);free(guest)}
    ok:=share_net_init(t,n,host,guest,"collab-share-away")
    defer {share_end_destroy(guest);share_end_destroy(host);wire.sim_network_destroy(&n.sim);delete(n.frame_bytes)}
    if !ok {return}
    crate,made:=share_host_project(t,n)
    if !made || !share_start_host(t,n,0) {return}
    context.temp_allocator=mem.arena_allocator(&n.frame)
    code:=wire.invite_encode(wire.invite_make(collab_state(&host.s).invite,COLLAB_PORT),context.temp_allocator)
    error:=collab_join(&guest.s,code,"Ben",at=wire.address_memory(0),transport=wire.sim_endpoint_transport(&n.sim,1))
    if !testing.expect_value(t,error,Collab_Error.None) {return}

    host.away,guest.away=true,true
    st:=collab_state(&guest.s)
    j:=st.join
    for steps:=0;!sync.atomic_load(&j.done); {
        if !share.node_waiting(st.node) {
            thread.yield()
            continue
        }
        share_step(n)
        steps+=1
        if steps==600_000 {
            testing.expect(t,false,"the join did not end in 600 virtual seconds")
            share.node_stop(st.node)
        }
    }
    testing.expectf(t,j.error=="","%s",j.error)
    testing.expect_value(t,share_text(guest.root,"assets/notes.txt"),"host 1\n")
    testing.expect_value(t,st.phase,Collab_Phase.Connecting)
    testing.expect(t,!j.finished,"the guest's editor has not taken the join")

    host.away,guest.away=false,false
    if !share_until_ready(t,n) {return}
    testing.expect(t,api_entity(edited_world(&guest.s),crate)!=core.NONE,"the guest has the host's scene")
}

@(test)
a_guest_opening_a_joined_project_keeps_the_invitation :: proc(t:^testing.T) {
    n:=new(Share_Net);defer free(n)
    host,guest:=new(Share_End),new(Share_End)
    defer {free(host);free(guest)}
    ok:=share_net_init(t,n,host,guest,"collab-share-open")
    defer {share_end_destroy(guest);share_end_destroy(host);wire.sim_network_destroy(&n.sim);delete(n.frame_bytes)}
    if !ok {return}
    if _,made:=share_host_project(t,n);!made {return}

    projects:=new(Projects)
    defer {projects_cancel(&guest.s);guest.s.projects=nil;free(projects)}
    guest.s.projects=projects
    folder:=base.test_folder(t,"collab-share-opening")
    if !share_join(t,n,folder=folder) {return}

    st:=collab_state(&guest.s)
    testing.expect(t,st.join.opening)
    invitation,error:=wire.invite_decode(base.text_get(projects.join[:]))
    testing.expect_value(t,error,wire.Invite_Error.None)
    testing.expect_value(t,invitation,st.invitation)
}

@(test)
the_command_joins_an_editors_project_without_entering_its_scene :: proc(t:^testing.T) {
    n:=new(Share_Net);defer free(n)
    host,guest:=new(Share_End),new(Share_End)
    defer {free(host);free(guest)}
    ok:=share_net_init(t,n,host,guest,"collab-share-cli")
    defer {share_end_destroy(guest);share_end_destroy(host);wire.sim_network_destroy(&n.sim);delete(n.frame_bytes)}
    if !ok {return}
    if _,made:=share_host_project(t,n);!made {return}
    if !share_start_host(t,n,0) {return}
    st:=collab_state(&host.s)
    cli:=new(Share_Cli);defer free(cli)
    key:=wire.Invite_Key{public=st.invite.public,secret=st.invite.secret}
    if !share_cli_init(t,n,cli,&guest.s.store,.Client,key,1) {return}
    defer share_cli_destroy(n)
    if !testing.expect_value(t,wire.host_connect(&cli.host,wire.address_memory(0)),.None) {return}

    Run :: struct {desc:share.Join_Desc,done:bool,fetched:int,error:[512]u8}
    digits:[64]u8
    run:=Run{desc={node=&cli.node,offer=share.offer_name(key.secret,&digits),folder=guest.root}}
    th:=thread.create_and_start_with_poly_data(&run,proc(r:^Run) {
        defer runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)
        arena:mem.Dynamic_Arena
        mem.dynamic_arena_init(&arena,context.allocator,context.allocator)
        defer mem.dynamic_arena_destroy(&arena)
        report,problem:=share.join(r.desc,mem.dynamic_arena_allocator(&arena))
        r.fetched=report.packages.fetched
        base.text_set(r.error[:],problem)
        sync.atomic_store(&r.done,true)
    })
    if !testing.expect(t,th!=nil) {return}
    for steps:=0;!sync.atomic_load(&run.done); {
        if !share.node_waiting(&cli.node) {thread.yield();continue}
        share_step(n)
        steps+=1
        if steps==600_000 {share.node_stop(&cli.node)}
    }
    thread.join(th)
    thread.destroy(th)
    testing.expect_value(t,base.text_get(run.error[:]),"")
    testing.expect_value(t,run.fetched,1)
    testing.expect_value(t,share_text(guest.root,"assets/notes.txt"),"host 1\n")
    peer:=&st.peers[1]
    collab_receive(&host.s,st,1,[]u8{u8(Collab_Message.Ready)},n.now)
    testing.expect(t,peer.used && !peer.joined)
    edit:=[]u8{u8(Collab_Message.Edit)}
    collab_broadcast(st,edit)
    testing.expect(t,len(peer.out)==0,"a download receives no live edits")

    hello:serial.Writer
    collab_begin(&hello,.Hello)
    serial.write_scalar(&hello,st.layout)
    serial.write_string(&hello,"Ben")
    serial.write_scalar(&hello,u64(1))
    identity:vcs.Key
    serial.write_bytes(&hello,identity[:])
    collab_receive(&host.s,st,1,serial.writer_bytes(&hello),n.now)
    pending:=len(peer.out)
    if !testing.expect(t,pending>0 && !peer.joined) {return}
    collab_broadcast(st,edit)
    testing.expect_value(t,len(peer.out),pending+1)
}

@(test)
an_editor_refuses_a_files_only_invitation_before_writing :: proc(t:^testing.T) {
    n:=new(Share_Net);defer free(n)
    host,guest:=new(Share_End),new(Share_End)
    defer {free(host);free(guest)}
    ok:=share_net_init(t,n,host,guest,"collab-share-files-only")
    defer {share_end_destroy(guest);share_end_destroy(host);wire.sim_network_destroy(&n.sim);delete(n.frame_bytes)}
    if !ok {return}
    if _,made:=share_host_project(t,n);!made {return}
    if !share_start_host(t,n,2) {return}
    live:=collab_state(&host.s).invite
    cli:=new(Share_Cli);defer free(cli)
    key,made:=wire.invite_key()
    if !testing.expect(t,made) || !share_cli_init(t,n,cli,&host.s.store,.Server,key,0) {return}
    defer share_cli_destroy(n)
    testing.expect(t,key!=live,"each host has its own invitation key")
    _,problem:=share.offer(&cli.node,&host.s.store,host.root,key.secret,
        allocator=context.temp_allocator)
    if !testing.expect_value(t,problem,"") {return}
    digits:[64]u8
    _,offer_error:=store.ref_get(&host.s.store,share.NAMESPACE,share.offer_name(live.secret,&digits))
    testing.expect_value(t,offer_error,store.Error.None)
    code:=wire.invite_encode(wire.invite_make(key,COLLAB_PORT),context.temp_allocator)
    error:=collab_join(&guest.s,code,"Ben",at=wire.address_memory(0),
        transport=wire.sim_endpoint_transport(&n.sim,1))
    if !testing.expect_value(t,error,Collab_Error.None) {return}
    if !share_until_ready(t,n,ended=true) {return}
    st:=collab_state(&guest.s)
    testing.expect(t,strings.contains(st.reason,"Use mirai join"),st.reason)
    testing.expect(t,!os.exists(fmt.tprintf("%s/project.mirai",guest.root)))
    testing.expect(t,!os.exists(fmt.tprintf("%s/%s",guest.root,asset.PACKAGES_FILE)))
}

// A file the guest changed and the host changed too stays the guest's, and
// the guest is told; the rest comes from the host.
@(test)
a_guest_that_joins_again_keeps_its_own_edit_and_is_told :: proc(t:^testing.T) {
    n:=new(Share_Net);defer free(n)
    host,guest:=new(Share_End),new(Share_End)
    defer {free(host);free(guest)}
    ok:=share_net_init(t,n,host,guest,"collab-share-kept")
    defer {share_end_destroy(guest);share_end_destroy(host);wire.sim_network_destroy(&n.sim);delete(n.frame_bytes)}
    if !ok {return}
    if _,made:=share_host_project(t,n);!made || !share_join(t,n) {return}
    collab_leave(&guest.s)
    collab_leave(&host.s)

    share_file(host.root,"assets/notes.txt","host 2, longer\n")
    share_file(host.root,"game/game.odin","package game // 2\n")
    share_file(guest.root,"assets/notes.txt","mine\n")
    if !share_join(t,n,2) {return}
    testing.expect_value(t,share_text(guest.root,"assets/notes.txt"),"mine\n")
    testing.expect_value(t,share_text(guest.root,"game/game.odin"),"package game // 2\n")
    st:=collab_state(&guest.s)
    status:Api_Collab_Join
    api_collab_join_result(st.join,&status)
    testing.expect_value(t,status.kept_count,1)
    testing.expect(t,strings.contains(base.text_get(status.kept[0].text[:]),"assets/notes.txt"),base.text_get(status.kept[0].text[:]))
}

// What the host changes in its folder during the session reaches the guest
// without leaving it: a change, a new file, a removal and a move are the
// host's; a file both changed and one only the guest changed stay the
// guest's, the first listed. Only what differs travels, and a scene edit the
// session carries live arrives once.
@(test)
what_the_host_changes_in_the_session_reaches_the_guest_by_three_ways :: proc(t:^testing.T) {
    n:=new(Share_Net);defer free(n)
    host,guest:=new(Share_End),new(Share_End)
    defer {free(host);free(guest)}
    ok:=share_net_init(t,n,host,guest,"collab-share-update")
    defer {share_end_destroy(guest);share_end_destroy(host);wire.sim_network_destroy(&n.sim);delete(n.frame_bytes)}
    if !ok {return}
    if _,made:=share_host_project(t,n);!made {return}
    Case :: struct {path,host,guest,then:string,kept:bool}
    cases:=[?]Case{
        {path="assets/change.txt",host="host 2, changed\n",then="host 2, changed\n"},
        {path="assets/added/new.txt",host="new\n",then="new\n"},
        {path="assets/delete.txt",host="(none)",then="(none)"},
        {path="assets/move.txt",host="(none)",then="(none)"},
        {path="assets/moved/move.txt",host="moved\n",then="moved\n"},
        {path="assets/both.txt",host="host 2, both\n",guest="guest 2\n",then="guest 2\n",kept=true},
        {path="assets/mine.txt",guest="guest only\n",then="guest only\n"},
    }
    for c in cases {
        if c.path!="assets/added/new.txt" && c.path!="assets/moved/move.txt" {share_file(host.root,c.path,c.path=="assets/move.txt"?"moved\n":"1\n")}
    }
    if !share_join(t,n) {return}
    gst:=collab_state(&guest.s)
    first:=share.node_totals(gst.node).received
    for c in cases {
        switch c.host {
        case "":
        case "(none)": os.remove(fmt.tprintf("%s/%s",host.root,c.path))
        case: share_file(host.root,c.path,c.host)
        }
        if c.guest!="" {share_file(guest.root,c.path,c.guest)}
    }
    // A scene edit of the host travels live as ever, while the update runs.
    hw:=edited_world(&host.s)
    made:=entity_create(&host.s,{name="Lamp",named=true})
    core.world_settle(hw)
    lamp:=api_entity_id(hw,made)
    collab_project_touched(&host.s)
    if !share_until_ready(t,n,updates=1) {return}

    for c in cases {testing.expectf(t,share_text(guest.root,c.path)==c.then,"%s: %q",c.path,share_text(guest.root,c.path))}
    kept:=strings.join(gst.join.report.kept[:],"\n",context.temp_allocator)
    testing.expectf(t,len(gst.join.report.kept)==1 && strings.contains(kept,"assets/both.txt"),"what both changed is listed: %s",kept)
    testing.expect_value(t,collab_state(&host.s).offers,1)
    update:=share.node_totals(gst.node).received-first
    testing.expectf(t,update>0 && update<first/2,"only what differs travels: %d bytes after %d",update,first)
    testing.expect(t,api_entity(edited_world(&guest.s),lamp)!=core.NONE,"the live edit arrived")
    testing.expect_value(t,guest.world.entities.alive,host.world.entities.alive)
}

// A file an editor of the session changes travels by its address, whatever
// its size: the message carries the address, and the other end fetches the
// chunks over the exchange of the session.
@(test)
a_large_file_travels_in_a_session_by_address :: proc(t:^testing.T) {
    n:=new(Share_Net);defer free(n)
    host,guest:=new(Share_End),new(Share_End)
    defer {free(host);free(guest)}
    ok:=share_net_init(t,n,host,guest,"collab-share-large")
    defer {share_end_destroy(guest);share_end_destroy(host);wire.sim_network_destroy(&n.sim);delete(n.frame_bytes)}
    if !ok {return}
    if _,made:=share_host_project(t,n);!made || !share_join(t,n) {return}

    SIZE :: 33<<20 // past what a session once carried in one message
    data:=make([]u8,SIZE);defer delete(data)
    for &b,i in data {b=u8(i*131+i>>11)}
    if !testing.expect(t,file_set(&guest.s,fmt.tprintf("%s/assets/large.bin",guest.root),data)) {return}
    gst:=collab_state(&guest.s)
    collab_files_send(&guest.s,gst)
    out:=gst.peers[0].out[:]
    if !testing.expect(t,len(out)>0) {return}
    testing.expectf(t,len(out[len(out)-1])<256,"the message carries the address, not the bytes: %d bytes",len(out[len(out)-1]))
    arrived:=false
    for _ in 0..<200_000 {
        share_step(n)
        if held,found:=asset.registry_memory_find(&host.assets.registry,"large.bin");found {
            arrived=len(held.data)==SIZE && mem.compare(held.data,data)==0
            break
        }
    }
    testing.expect(t,arrived,"the host has the whole file")
    testing.expect_value(t,len(collab_state(&host.s).fetches),0)
}

// The host records in the working change of its Kai workspace the editors
// of the session whose edits it applied, by the key each said hello with,
// and the turns of agents that edited.
@(test)
collab_coauthorship_and_agent_turns_record_in_change :: proc(t:^testing.T) {
    n:=new(Share_Net);defer free(n)
    host,guest:=new(Share_End),new(Share_End)
    defer {free(host);free(guest)}
    ok:=share_net_init(t,n,host,guest,"collab-share-authors")
    kais:=new([2]Kai);defer free(kais)
    authorship:=new([2]Kai_Authorship)
    defer {
        for &q in authorship {delete(q.items);delete(q.waiting)}
        free(authorship)
    }
    host.s.kai,host.s.kai_authorship=&kais[0],&authorship[0]
    guest.s.kai,guest.s.kai_authorship=&kais[1],&authorship[1]
    defer {share_end_destroy(guest);kai_close(&host.s);share_end_destroy(host);wire.sim_network_destroy(&n.sim);delete(n.frame_bytes)}
    if !ok {return}
    if _,made:=share_host_project(t,n);!made {return}
    guest_identity,identity_error:=ka.identity_load(&guest.s.store)
    if !testing.expect_value(t,identity_error,vcs.Error.None) {return}
    guest_key:=guest_identity.key
    testing.expect_value(t,kai_enable(&host.s),"")
    w:=kai_workspace(&host.s)
    if !testing.expectf(t,w!=nil,"the host's workspace opens: %v",host.s.kai.error) {return}
    if !share_join(t,n) {return}
    testing.expect(t,kai_workspace(&guest.s)==nil,"a guest keeps no workspace")
    // The guest proves its key with its Ready, after it has the scene.
    for _ in 0..<2000 {
        if collab_state(&host.s).peers[1].joined {break}
        share_step(n)
    }
    testing.expect(t,collab_state(&host.s).peers[1].key==guest_key,"the guest proved its key by signing the host's challenge")

    // The guest edits: the host applies it.
    made:=entity_create(&guest.s,{name="Lamp",named=true})
    prefab_fixture_step(&guest.f)
    lamp:=api_entity_id(edited_world(&guest.s),made)
    for _ in 0..<2000 {
        share_step(n)
        if api_entity(edited_world(&host.s),lamp)!=core.NONE {break}
    }
    if !testing.expect(t,api_entity(edited_world(&host.s),lamp)!=core.NONE,"the host applied the guest's edit") {return}

    // An agent of the host edits in a turn of its own.
    TASK :: 7
    host.edits.author=history.Edit_Author(TASK)
    entity_create(&host.s,{name="Crate 2",named=true})
    prefab_fixture_step(&host.f)
    host.edits.author=history.EDIT_AUTHOR_USER

    testing.expect_value(t,kai_snapshot(&host.s),"")
    c,e:=vcs.change_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
    if !testing.expect_value(t,e,vcs.Error.None) {return}
    testing.expectf(t,len(c.coauthors)==1 && c.coauthors[0]==guest_key,"the guest is a coauthor: %v",c.coauthors)
    task:u64
    read:bool
    if len(c.attachments)==1 && c.attachments[0].type==KAI_TURN {task,read=kai_turn_read(w.repo.s,c.attachments[0].object)}
    testing.expectf(t,read && task==TASK,"the agent's turn is recorded: %v",c.attachments)
    testing.expect(t,c.author==host.s.kai.key,"the host signs the change")
    // Once recorded, nothing is recorded twice.
    testing.expect_value(t,kai_snapshot(&host.s),"")
    again,_:=vcs.change_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
    testing.expect(t,len(again.coauthors)==1 && len(again.attachments)==1)
}

// A key a guest claims is a coauthor only when it signed the host's
// challenge with it: someone else's key, another challenge or no signature
// records nothing.
@(test)
a_guest_proves_its_key_before_it_is_a_coauthor :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"collab-key-proof");if folder=="" {return}
    opened,error:=store.open(folder)
    if !testing.expect_value(t,error,store.Error.None) {return}
    s:=new(Session);defer free(s)
    s.store=opened
    defer store.close(&s.store)
    k:=new(Kai);defer free(k)
    s.kai=k
    identity,_:=ka.identity_load(&s.store)
    k.key=identity.key
    challenge,other:[COLLAB_CHALLENGE]u8
    challenge[0],other[0]=1,2
    signature:[size_of(vcs.Signature)]u8
    if !testing.expect(t,collab_key_sign(s,challenge,signature[:])) {return}
    stranger:=vcs.identity_make().key
    cases:=[]struct{key:vcs.Key,challenge:[COLLAB_CHALLENGE]u8,signature:[]u8,valid:bool}{
        {identity.key,challenge,signature[:],true},
        {stranger,challenge,signature[:],false},
        {identity.key,other,signature[:],false},
        {identity.key,challenge,make([]u8,len(signature),context.temp_allocator),false},
        {{},challenge,signature[:],false},
    }
    for c,i in cases {
        testing.expectf(t,collab_key_valid(c.key,c.challenge,c.signature)==c.valid,"case %d",i)
    }
    // A guest whose store is not the key it said signs nothing.
    k.key=stranger
    testing.expect(t,!collab_key_sign(s,challenge,signature[:]))
}

// An invitation a member's agent passed lights the Session button, and Accept
// joins the host's session with the code it carries, as collab.join does; the
// invitation and the dot go.
@(test)
accepting_an_invitation_joins_the_hosts_session :: proc(t:^testing.T) {
    n:=new(Share_Net);defer free(n)
    host,guest:=new(Share_End),new(Share_End)
    defer {free(host);free(guest)}
    ok:=share_net_init(t,n,host,guest,"collab-share-invite")
    defer {share_end_destroy(guest);share_end_destroy(host);wire.sim_network_destroy(&n.sim);delete(n.frame_bytes)}
    if !ok {return}
    if _,made:=share_host_project(t,n);!made || !share_start_host(t,n,0) {return}
    context.temp_allocator=mem.arena_allocator(&n.frame)
    code:=wire.invite_encode(wire.invite_make(collab_state(&n.host.s).invite,COLLAB_PORT),context.temp_allocator)
    note:=vcs.Share_Note{kind=.Offer,id=7}
    note.from[0]=1
    note.code_len=copy(note.code[:],code)
    note.name_len=copy(note.name[:],"Ana")
    inv:=&collab_of(&guest.s).invites
    collab_invites_receive(inv,{note})
    testing.expect_value(t,collab_invites_pending(inv),1)
    why:=collab_invite_answer(&guest.s,note.from,.Accept,at=wire.address_memory(0),transport=wire.sim_endpoint_transport(&n.sim,1))
    if !testing.expect_value(t,why,"") {return}
    testing.expect_value(t,collab_invites_pending(inv),0)
    if !share_until_ready(t,n) {return}
    st:=collab_state(&guest.s)
    testing.expect(t,st.role==.Guest && st.phase==.Joined,"the guest is in the host's session")
}
