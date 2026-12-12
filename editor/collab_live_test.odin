package editor

import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:editor/history"
import vcs "mirai:kai"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"

// An editor of a live session over a simulated network: its project at its
// root, its assets under assets/, and a store of its own with its device key.
@(private="file")
Live_End :: struct {
    using f:Prefab_Fixture,
    key:vcs.Key,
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
    team:remote.Team
    if !testing.expect_value(t,remote.team_open(&team,&e.s.store),vcs.Error.None) {return false}
    e.key=team.identity.key
    remote.team_close(&team)
    w:=edited_world(&e.s)
    core.world_settle(w)
    history.edits_reset(&e.edits,w)
    return true
}

@(private="file")
live_end_destroy :: proc(e:^Live_End) {
    collab_close(&e.s)
    store.close(&e.s.store)
    delete(e.s.assets_root)
    prefab_fixture_destroy(&e.f)
}

@(private="file")
Live_Net :: struct {
    sim:wire.Sim_Network,
    now:f64,
    host,guest:^Live_End,
    frame:mem.Arena,
    frame_bytes:[]u8,
}

// A host and a guest the org's server introduced to each other: the host's
// thread found the guest of role, the guest's the host, at the host's place
// on the network. No thread speaks with a server.
@(private="file")
live_net_init :: proc(t:^testing.T,n:^Live_Net,host,guest:^Live_End,name:string,role:vcs.Role) -> bool {
    if !testing.expect(t,wire.sim_network_init(&n.sim,{seed=5,endpoints=4,packets=1<<16})) {return false}
    n.frame_bytes=make([]u8,16<<20)
    mem.arena_init(&n.frame,n.frame_bytes)
    n.host,n.guest=host,guest
    if !live_end_init(t,host,fmt.tprintf("%s-host",name)) || !live_end_init(t,guest,fmt.tprintf("%s-guest",name)) {return false}
    link:=remote.Link{org={0=1},repo={0=2}}
    hs,he:=collab_start(&host.s,.Host,0,"Ana",link,wire.sim_endpoint_transport(&n.sim,0))
    gs,ge:=collab_start(&guest.s,.Guest,0,"Ben",link,wire.sim_endpoint_transport(&n.sim,1))
    if !testing.expect_value(t,he,Collab_Error.None) || !testing.expect_value(t,ge,Collab_Error.None) {return false}
    hs.phase=.Updating
    hs.link^={dh=hs.dh.public,step=.Open,writes=true,guest_count=1}
    hs.link.guests[0]={key=guest.key,role=role,dh=gs.dh.public}
    gs.phase,gs.self,gs.at=.Syncing,0xff,wire.address_memory(0)
    gs.link^={dh=gs.dh.public,step=.Met,peer={dh=hs.dh.public,role=role}}
    return true
}

@(private="file")
live_net_destroy :: proc(n:^Live_Net) {
    live_end_destroy(n.guest)
    live_end_destroy(n.host)
    wire.sim_network_destroy(&n.sim)
    delete(n.frame_bytes)
}

// One millisecond of the network: each editor updates its session as a frame
// does, then its host sends, and the frame's temporary memory goes.
@(private="file")
live_step :: proc(n:^Live_Net) {
    context.temp_allocator=mem.arena_allocator(&n.frame)
    n.now+=0.001
    wire.sim_network_advance(&n.sim,n.now)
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
    for _ in 0..<60_000 {
        if done(n) {return true}
        if st:=collab_state(&n.guest.s);st!=nil && st.phase==.Ended {return testing.expectf(t,false,"%s: the session ended: %s",what,st.reason)}
        live_step(n)
    }
    return testing.expectf(t,false,"%s: not in 60 virtual seconds",what)
}

@(private="file")
live_joined :: proc(n:^Live_Net) -> bool {return collab_state(&n.guest.s).phase==.Joined && collab_state(&n.host.s).peers[1].joined}

// A late guest first sees the current edit. The running game still uses its
// original snapshot, delivered directly to the guest Play provider.
@(test)
a_late_guest_receives_the_running_scene_without_replacing_its_document :: proc(t:^testing.T) {
    n:=new(Live_Net);defer free(n)
    host,guest:=new(Live_End),new(Live_End)
    defer {free(host);free(guest)}
    ok:=live_net_init(t,n,host,guest,"collab-live-play",.Writer)
    defer live_net_destroy(n)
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
    n:=new(Live_Net);defer free(n)
    host,guest:=new(Live_End),new(Live_End)
    defer {free(host);free(guest)}
    ok:=live_net_init(t,n,host,guest,"collab-live-files",.Writer)
    defer live_net_destroy(n)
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
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/assets/big.bin",host.root),big)==nil)
    collab_file_changed(&host.s,"big.bin")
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

// A guest that only reads the repository sees the scene; what it edits is
// dropped by the host. Once its role goes, the host lets it go at once.
@(test)
a_reader_edits_nothing_and_a_revoked_guest_is_let_go :: proc(t:^testing.T) {
    n:=new(Live_Net);defer free(n)
    host,guest:=new(Live_End),new(Live_End)
    defer {free(host);free(guest)}
    ok:=live_net_init(t,n,host,guest,"collab-live-reader",.Reader)
    defer live_net_destroy(n)
    if !ok || !live_until(t,n,"the reader joins",live_joined) {return}
    gs,hs:=collab_state(&guest.s),collab_state(&host.s)
    testing.expect(t,gs.role_in_repo==.Reader && hs.peers[1].role==.Reader,"both ends know it reads")

    made:=entity_create(&guest.s,{name="Crate",named=true})
    core.world_settle(edited_world(&guest.s))
    id:=api_entity_id(edited_world(&guest.s),made)
    for _ in 0..<500 {live_step(n)}
    testing.expect(t,api_entity(edited_world(&host.s),id)==core.NONE,"the host drops what a reader edits")
    testing.expect_value(t,hs.received_edits,0)

    hs.link.guests[0].role=.None
    hs.link.roles_moved+=1
    for _ in 0..<2000 {
        if gs.phase==.Ended {break}
        live_step(n)
    }
    testing.expectf(t,gs.phase==.Ended && strings.contains(gs.reason,"taken away"),"the guest is let go: %s",gs.reason)
}

// An aborted preparation has never mounted the host's files or moved the personal change.
@(test)
guest_cancel_keeps_personal_files_and_revision :: proc(t:^testing.T) {
    f:=new(Prefab_Fixture);defer free(f)
    if !prefab_fixture_init(t,f,"collab-live-local") {return}
    k:Kai
    authorship:Kai_Authorship
    s:=&f.s
    s.project_root,s.has_project=f.root,true
    opened,error:=store.open(base.test_folder(t,"collab-live-local-store"))
    if !testing.expect_value(t,error,store.Error.None) {return}
    s.store=opened
    s.kai,s.kai_authorship=&k,&authorship
    defer {
        kai_close(s)
        delete(authorship.items)
        delete(authorship.waiting)
        store.close(&s.store)
        prefab_fixture_destroy(f)
    }
    file:=fmt.tprintf("%s/notes.txt",f.root)
    testing.expect(t,os.write_entire_file(file,transmute([]u8)string("host\n"))==nil)
    testing.expect_value(t,kai_enable(s),"")
    w:=kai_workspace(s)
    if !testing.expect(t,w!=nil) {return}
    testing.expect_value(t,kai_amend(s,vcs.repo_working(&w.repo),"the host's"),"")
    hosted:=vcs.repo_working(&w.repo)
    stood,_:=kai_switch(s,nil,"")
    testing.expect_value(t,stood,"")
    testing.expect(t,os.write_entire_file(file,transmute([]u8)string("mine\n"))==nil)
    kai_touched(s,file)

    working:=vcs.repo_working(&w.repo)
    c:=collab_of(s)
    c.pending=new(Collab_Link)
    c.pending.prepare=new(Live_Open,runtime.heap_allocator())
    c.pending.prepare.revision=hosted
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
    c,e:=vcs.change_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
    if !testing.expect_value(t,e,vcs.Error.None) {return}
    testing.expectf(t,len(c.coauthors)==1 && c.coauthors[0]==guest.key,"the guest is a coauthor: %v",c.coauthors)
    task:u64
    read:bool
    if len(c.attachments)==1 && c.attachments[0].type==KAI_TURN {task,read=kai_turn_read(w.repo.s,c.attachments[0].object)}
    testing.expectf(t,read && task==TASK,"the agent's turn is recorded: %v",c.attachments)
    testing.expect(t,c.author==host.s.kai.key,"the host signs the change")
    testing.expect_value(t,kai_snapshot(&host.s),"")
    again,_:=vcs.change_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
    testing.expect(t,len(again.coauthors)==1 && len(again.attachments)==1,"nothing is recorded twice")
}

// A guest's claim is its device key over both keys of the session: another
// key, other session keys or no signature is no claim, and the host admits
// only a key the server introduced, of a role in the repository; one it did
// not introduce yet waits.
@(test)
a_guests_claim_binds_its_device_key_to_both_session_keys :: proc(t:^testing.T) {
    e:=new(Live_End);defer free(e)
    if !live_end_init(t,e,"collab-live-claim") {return}
    defer live_end_destroy(e)
    host,_:=wire.dh_key()
    guest,_:=wire.dh_key()
    other,_:=wire.dh_key()
    claim,signed:=collab_claim(&e.s,host.public,guest.public)
    if !testing.expect(t,signed) {return}
    stranger:=vcs.identity_make().key
    blank:[size_of(vcs.Signature)]u8
    cases:=[]struct{key:vcs.Key,host,guest:wire.Key,claim:[]u8,valid:bool}{
        {e.key,host.public,guest.public,claim[:],true},
        {stranger,host.public,guest.public,claim[:],false},
        {e.key,other.public,guest.public,claim[:],false},
        {e.key,host.public,other.public,claim[:],false},
        {e.key,host.public,guest.public,blank[:],false},
        {e.key,host.public,guest.public,claim[:10],false},
        {{},host.public,guest.public,claim[:],false},
    }
    for c,i in cases {testing.expectf(t,collab_claim_valid(c.key,c.host,c.guest,c.claim)==c.valid,"case %d",i)}

    link:=new(Collab_Link);defer free(link)
    link.dh=host.public
    link.guests[0]={key=e.key,role=.Reader,dh=guest.public}
    link.guests[1]={key=e.key,role=.None,dh=other.public}
    link.guest_count=2
    testing.expect_value(t,collab_authorize(link,guest.public,claim[:]).verdict,wire.Verdict.Accept)
    testing.expect_value(t,collab_authorize(link,guest.public,blank[:]).verdict,wire.Verdict.Refuse)
    testing.expect_value(t,collab_authorize(link,other.public,claim[:]).verdict,wire.Verdict.Refuse)
    unknown,_:=wire.dh_key()
    testing.expect_value(t,collab_authorize(link,unknown.public,claim[:]).verdict,wire.Verdict.Pending)
}

// Identical row sizes do not imply that two projects run the same game.
@(test)
live_hello_refuses_different_logic_or_revision :: proc(t:^testing.T) {
    for mismatch in ([]string{"logic","revision"}) {
        n:=new(Live_Net);defer free(n)
        host,guest:=new(Live_End),new(Live_End)
        defer {free(host);free(guest)}
        ok:=live_net_init(t,n,host,guest,fmt.tprintf("live-hello-%s",mismatch),.Writer)
        defer live_net_destroy(n)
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
    p^={client=7,used=true,role=.Writer,snapshot=2}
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
