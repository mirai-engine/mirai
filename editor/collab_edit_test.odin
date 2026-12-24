package editor

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:editor/api"
import "mirai:editor/history"
import erender "mirai:engine/render"
import "mirai:host"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:transport"

@(test)
an_edit_of_another_end_makes_entities_that_its_other_rows_name_by_id :: proc(t:^testing.T) {
    f:=play_test_open(t);if f==nil {return}
    s:=&f.s
    st:=new(Collab_State);defer free(st)
    collab_tables_build(s,st)
    defer collab_tables_free(st)
    // The other end adds a parent and a child that names it.
    other:Play_Test_World
    if !testing.expect(t,core.world_init(s.info,.World,&other,context.allocator)) {return}
    defer core.world_destroy(s.info,.World,&other)
    edits:history.Edits;defer history.edits_free(&edits)
    selection:history.Selection;defer delete(selection.entities)
    end:=Session{info=s.info,edit_world=&other,edits=&edits,selection=&selection}
    history.edits_rebase(&edits,core.world_ref(&other,s.info))
    sent:=new(Collab_State);defer free(sent)
    sent.role,sent.phase,sent.role_in_repo=.Guest,.Joined,.Writer
    collab_tables_build(&end,sent)
    defer collab_tables_free(sent)
    collab_journal_reset(&end,sent)
    parent,child:=core.create(&other.entities),core.create(&other.entities)
    core.add(&other.ids,parent,core.Id{50});core.add(&other.ids,child,core.Id{51})
    core.add(&other.transforms,parent,core.Transform{{1,0,0},1,{1,1,1}})
    core.add(&other.transforms,child,core.Transform{{0,2,0},1,{1,1,1}})
    core.add(&other.parents,child,core.Parent{entity=parent})
    core.settle(s.info,&other,nil)
    collab_edits_send(&end,sent)
    for message in sent.peers[0].out {
        collab_edit_apply(s,st,message)
        delete(message)
    }
    delete(sent.peers[0].out)

    world:=cast(^Play_Test_World)f.data
    made,named:=core.entity_of(&world.entities,50),core.entity_of(&world.entities,51)
    if !testing.expect(t,made!=core.NONE && named!=core.NONE && made!=f.original) {return}
    testing.expect_value(t,world.entities.alive,3)
    link,linked:=core.get(&world.parents,named)
    testing.expect(t,linked && link.entity==made)
    local,_:=core.get(&world.transforms,named)
    testing.expect_value(t,local.position,[3]f32{0,2,0})
    testing.expect_value(t,core.entity_of(&world.entities,base.Entity_Id(1)),f.original)
}

// The scene of the host replaces the World only when all of it got there: one
// that fails halfway, after its entities were made, leaves the World as it
// was, and one that loads replaces it, as does the one a host sends.
@(test)
a_scene_of_the_host_that_fails_halfway_leaves_the_world_as_it_was :: proc(t:^testing.T) {
    f:=play_test_open(t);if f==nil {return}
    folder:=base.test_folder(t,"collab-snapshot")
    if folder=="" {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder,capacity=8})) {return}
    defer host.assets_destroy(&assets)
    f.app.assets=&assets
    outliner:Outliner
    defer delete(outliner.expanded)
    f.s.outliner=&outliner
    st:=new(Collab_State);defer free(st)

    host_scene:asset.Scene
    asset.scene_init(&host_scene,&assets.types,{0x1c,1})
    defer asset.scene_destroy(&host_scene)
    placed:=core.Transform{{0,3,0},1,{1,1,1}}
    for i in 1..=64 {
        asset.scene_entity_add(&host_scene,base.Entity_Id(100+i),0,"Box")
        asset.scene_set(&host_scene,base.Entity_Id(100+i),"Transform",&placed)
    }
    good,error:=asset.scene_bytes(&host_scene,context.temp_allocator)
    if !testing.expect_value(t,error,asset.Error.None) {return}
    // The transforms of the broken copy are a stream that does not decode: the bytes of their
    // chunk are garbage its directory calls a stream. The load meets it when it reads the
    // components.
    broken:=make([]u8,len(good),context.temp_allocator)
    copy(broken,good)
    file:asset.Asset
    if !testing.expect_value(t,asset.asset_open(&file,broken),asset.Error.None) {return}
    view,_:=asset.scene_view(&file,&assets.types)
    chunk:=-1
    for &component in view.components {
        if component.name=="Transform" {chunk=component.table.columns[1].chunk}
    }
    entry:asset.Chunk_Entry
    if chunk>=0 {entry=asset.blob_chunk(&file.blob,chunk)}
    asset.asset_close(&file)
    if !testing.expect(t,chunk>=0) {return}
    if !testing.expect(t,entry.size>0) {return}
    mem.set(&broken[entry.offset],0xff,int(entry.size))
    entry.compression=.Stream
    intrinsics.unaligned_store((^asset.Chunk_Entry)(&broken[asset.HEADER_SIZE+chunk*asset.CHUNK_ENTRY_SIZE]),entry)

    world:=cast(^Play_Test_World)f.data
    testing.expect(t,!collab_snapshot_load(&f.s,st,broken))
    testing.expect_value(t,world.entities.alive,1)
    testing.expect_value(t,core.entity_of(&world.entities,base.Entity_Id(1)),f.original)
    testing.expect_value(t,host.app_world_count(&f.app),1)

    testing.expect(t,collab_snapshot_load(&f.s,st,good))
    testing.expect_value(t,world.entities.alive,64)
    testing.expect(t,!core.alive(&world.entities,f.original))
    box:=core.entity_of(&world.entities,base.Entity_Id(101))
    local,found:=core.get(&world.transforms,box)
    testing.expect(t,found && local.position==[3]f32{0,3,0})

    // What a host sends of its scene is that scene: the guest loads the same entities.
    peer:Collab_Peer
    defer collab_peer_free(&peer)
    if !testing.expect(t,collab_snapshot_send(&f.s,st,&peer)) || !testing.expect_value(t,len(peer.out),1) {return}
    sent:=peer.out[0]
    testing.expect_value(t,Collab_Message(sent[0]),Collab_Message.Snapshot)
    testing.expect(t,collab_snapshot_load(&f.s,st,sent[9:]))
    testing.expect_value(t,world.entities.alive,64)
}

// A late join reads the game the host started, even when both documents
// have since changed. Only the guest's Play World sees the snapshot.
@(test)
a_guest_plays_the_host_snapshot_without_replacing_the_document :: proc(t:^testing.T) {
    f:=play_test_open(t);if f==nil {return}
    s:=&f.s
    s.project_root=base.test_folder(t,"collab-play")
    if s.project_root=="" {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=s.project_root,capacity=8})) {return}
    defer host.assets_destroy(&assets)
    f.app.assets=&assets
    file:=play_copy_file(s,PLAY_SCENE)
    s.document.id={4,5}
    if !testing.expect_value(t,document_write(s,file,false),Document_Error.None) {return}
    s.document.id={7,8}
    world:=cast(^Play_Test_World)f.data
    core.edit(&world.transforms,f.original).position.x=22
    history.selection_set(s.selection,{f.original})
    cursor:=s.edits.cursor
    st:=new(Collab_State);defer free(st)
    st.role,st.phase=.Guest,.Joined
    p:=providers(s)
    p.plays=true
    p.play={
        game=proc(s:^Session) -> u32 {return 42},
        joined=proc(s:^Session) -> bool {return true},
        scene_arrived=proc(s:^Session,game:u32,snapshot:^asset.Asset) {
            if snapshot==nil {notify(s,"Missing snapshot");return}
            if game==42 && snapshot.blob.header.id==(base.Asset_Id{4,5}) {play_start(s,players=1,snapshot=snapshot)}
        },
    }
    peer:Collab_Peer
    defer collab_peer_free(&peer)
    for game,i in ([4]u32{41,42,42,42}) {
        if i==2 {testing.expect(t,os.write_entire_file(file,[]u8{1,2,3})==nil)}
        if i==3 {testing.expect(t,os.remove(file)==nil)}
        s.toast_length=0
        collab_play_scene_send(s,&peer,game)
        if !testing.expect_value(t,len(peer.out),i+1) {return}
        collab_receive(s,st,0,peer.out[i],0)
        if i==1 {
            r:=run_find(s,0)
            if !testing.expect(t,r!=nil && s.mode==.Play && host.app_world_count(s.app)==2) {return}
            w:=cast(^Play_Test_World)r.world
            original:=core.entity_of(&w.entities,1)
            local,found:=core.get(&w.transforms,original)
            testing.expect(t,found && local.position.x==1 && w!=world)
            play_stop(s)
        } else {testing.expect_value(t,string(s.toast[:s.toast_length]),"Missing snapshot")}
        testing.expect(t,s.mode==.Edit && !running(s) && host.app_world_count(s.app)==1)
        testing.expect(t,s.edit_world==f.data && s.document.id==base.Asset_Id{7,8} && s.edits.cursor==cursor)
        testing.expect(t,history.selection_active(s.selection)==f.original && entity_local(edited_world(s),f.original).position.x==22)
    }
}

// Selecting holds nothing: what another editor of the session has selected
// is edited like the rest, by the user and by an agent through the API, and
// it stays outlined in the color of whoever selected it.
@(test)
what_another_editor_selected_is_edited_and_stays_outlined :: proc(t:^testing.T) {
    f:=prefab_open(t,"collab-selected");if f==nil {return}
    state:Api_State
    f.api.state=&state
    api_schema_build(&f.s,&state)
    defer api_schema_free(&state)
    s:=&f.s
    w:=edited_world(s)
    e:=entity_create(s,{name="Box",named=true})
    core.world_settle(w)
    history.edits_rebase(&f.edits,w)
    id:=api_entity_id(w,e)
    st:=new(Collab_State)
    st.role,st.phase=.Host,.Joined
    st.peers[0]={used=true,joined=true}
    st.peers[1]={used=true,joined=true,has_pose=true,seen=wire.host_time(&st.host),selection_count=1}
    st.peers[1].selection[0]=id
    collab_tables_build(s,st)
    collab_journal_reset(s,st)
    f.collab.state=st
    defer {
        for message in st.peers[1].out {delete(message)}
        delete(st.peers[1].out)
        collab_tables_free(st)
        history.journal_reading(&f.edits,false)
        free(st)
        f.collab.state=nil
    }
    history.selection_set(&f.selection,{e})
    Edit :: enum u8 {Move,Scale,Rename,Write,Turn_Off}
    agent:=history.Edit_Author(7)
    cases:=[?]struct{edit:Edit,author:history.Edit_Author}{{.Move,history.EDIT_AUTHOR_USER},{.Scale,history.EDIT_AUTHOR_USER},{.Rename,history.EDIT_AUTHOR_USER},{.Write,agent},{.Move,agent},{.Turn_Off,history.EDIT_AUTHOR_USER}}
    for c,at in cases {
        steps,told:=len(f.edits.steps),st.sent_ops
        f.edits.author=c.author
        done:=true
        switch c.edit {
        case .Move: done=transform_set(s,e,{position={f32(at+1),0,0},rotation=1,scale=1})
        case .Scale:
            scale:=[3]f32{2,2,2}
            done=field_write(s,component_table(s,"Transform"),{e},int(offset_of(core.Transform,scale)),mem.ptr_to_bytes(&scale))
        case .Rename: done=entity_rename(s,e,"Crate")
        case .Write:
            method:=api.Method{params_id=Api_Scene_Write_Params,result_id=Api_Write_Result}
            params:Api_Scene_Write_Params
            result:Api_Write_Result
            call:=api.Call{method=&method,params=&params,result=&result,raw=fmt.tprintf(`{{"root":"0x%016x","replace":true,"entities":[{{"name":"Crate","position":[0,9,0]}}]}}`,u64(id)),allocator=context.temp_allocator}
            api_scene_write(s,&call)
            done=!call.failed
            testing.expect(t,done,call.error.message)
        case .Turn_Off: entity_enabled_set(s,e,false)
        }
        history.edits_commit(&f.edits,w,&f.selection)
        f.edits.author=history.EDIT_AUTHOR_USER
        if !testing.expectf(t,done && len(f.edits.steps)==steps+1,"%v by %d was not done",c.edit,c.author) {continue}
        testing.expect_value(t,f.edits.steps[steps].author,c.author)
        collab_edits_send(s,st)
        testing.expectf(t,st.sent_ops>told,"%v by %d was not told",c.edit,c.author)
    }
    testing.expect_value(t,entity_name(w,e),"Crate")
    testing.expect(t,core.has(&f.world.disabled,e))
    levels:=make([]u8,len(core.world_entities(w).generation),context.temp_allocator)
    levels[core.entity_index(e)]=HIGHLIGHT_SELECTED
    collab_highlights(s,w,levels)
    testing.expect_value(t,levels[core.entity_index(e)],agent_level(1))
}

@(test)
session_messages_are_bounded_by_sender_and_type_before_assembly :: proc(t:^testing.T) {
    st:=new(Collab_State)
    defer free(st)
    st.role=.Host
    peer:=&st.peers[1]
    peer^={used=true,joined=true,admitted=true,role=.Reader}
    for k in ([]Collab_Message{.Proposal,.Edit,.File_Inline,.Snapshot,.Play_Scene}) {
        testing.expect_value(t,collab_message_limit(st,peer,k),int(COLLAB_CONTROL_BYTES))
    }
    peer.role=.Writer
    testing.expect_value(t,collab_message_limit(st,peer,.Edit),int(COLLAB_EDIT_BYTES))
    testing.expect_value(t,collab_message_limit(st,peer,.Proposal),int(LIVE_MESSAGE_BYTES))
    testing.expect_value(t,collab_message_limit(st,peer,.Snapshot),int(COLLAB_CONTROL_BYTES))
    peer.joined=false
    testing.expect_value(t,collab_message_limit(st,peer,.Proposal),int(COLLAB_CONTROL_BYTES))
    // A fragment does not get to upgrade the first byte to a larger kind.
    st.role=.Guest
    st.phase=.Joined
    defer collab_peer_free(peer)
    _,whole:=collab_incoming(st,peer,{data=[]u8{u8(Collab_Message.Ready)},more=true})
    testing.expect(t,!whole && len(peer.incoming)==1)
    large:=make([]u8,COLLAB_CONTROL_BYTES,context.temp_allocator)
    large[0]=u8(Collab_Message.Snapshot)
    _,whole=collab_incoming(st,peer,{data=large})
    defer delete(st.reason,runtime.heap_allocator())
    testing.expect(t,!whole && st.phase==.Ended && len(peer.incoming)==1)
}

// A large message crosses a session as one, under loss: the reliable channel
// streams it from the queue of its peer and the other end takes it whole from
// its pieces.
@(test)
a_large_message_crosses_a_session_whole_under_loss :: proc(t:^testing.T) {
    SIZE :: 32<<20
    network:transport.Sim_Network
    if !testing.expect(t,transport.sim_init(&network,2,3)) {return}
    defer transport.sim_destroy(&network)
    host,guest:=new(Collab_State),new(Collab_State)
    defer free(host);defer free(guest)
    host.role,guest.role=.Host,.Guest
    for st,i in ([2]^Collab_State{host,guest}) {
        mode:=wire.Mode.Server if i==0 else .Client
        testing.expect_value(t,wire.host_init(&st.host,{mode=mode,network=transport.sim_transport(&network,i),max_connections=COLLAB_PEERS-1,protocol_id=COLLAB_PROTOCOL,version=COLLAB_VERSION,channels=COLLAB_CHANNELS}),.None)
    }
    defer {wire.host_destroy(&host.host);wire.host_destroy(&guest.host)}
    defer {collab_peer_free(&host.peers[1]);collab_peer_free(&guest.peers[0])}
    network.endpoints[0].line.conditions={loss=0.05}
    wire.host_connect(&guest.host,transport.address_memory(0))
    w:serial.Writer
    collab_begin(&w,.Snapshot,SIZE+8)
    for i in 0..<SIZE {serial.write_scalar(&w,u8(i*13+i>>16))}
    file:=serial.writer_bytes(&w)
    now:=0.0
    queued,arrived:=false,false
    for _ in 0..<40000 {
        now+=1.0/60
        network.now=now
        wire.host_update(&host.host,now);wire.host_update(&guest.host,now)
        for command in wire.host_poll(&host.host) {
            if command.kind==.Connected {host.peers[1]={used=true,connection=command.connection}}
        }
        if host.peers[1].used {
            if !queued {collab_queue(&host.peers[1],file);queued=true}
            collab_flush(host,&host.peers[1])
        }
        for command in wire.host_poll(&guest.host) {
            if command.kind==.Disconnected {testing.expect(t,false,"the guest keeps the connection");return}
            if command.kind!=.Message {continue}
            message,whole:=collab_incoming(guest,&guest.peers[0],command)
            if !whole {continue}
            testing.expect(t,len(message)==len(file) && mem.compare(message,file)==0,"the message arrives whole and as it was sent")
            arrived=true
        }
        if arrived {break}
    }
    testing.expect(t,arrived,"the message arrives")
}

@(test)
a_guest_replays_every_row_when_its_undo_crosses_a_host_delete :: proc(t:^testing.T) {
    for payload in ([2]base.Entity_Id{1,2}) {
        world:Pick_Test_World
        if !test_world_init(t,&world) {return}
        defer test_world_destroy(&world)
        w:=test_world_ref(&world)
        edits:history.Edits
        defer history.edits_free(&edits)
        selection:history.Selection
        defer delete(selection.entities)
        s:=Session{info=w.info,edit_world=&world,edits=&edits,selection=&selection}
        // The guest has already undone its delete when the host's delete arrives.
        old:=core.create(&world.entities)
        id:=core.Id{payload}
        local:=core.Transform{{3,4,5},1,{1,1,1}}
        mesh:=erender.Mesh_Renderer{shape=.Cube}
        core.add(&world.ids,old,{1})
        core.add(&world.transforms,old,local)
        core.add(&world.meshes,old,mesh)
        core.world_settle(w)
        history.edits_rebase(&edits,w)
        st:=new(Collab_State)
        defer free(st)
        st.role,st.sent_edits=.Guest,2
        collab_tables_build(&s,st)
        defer collab_tables_free(st)
        remove,undo:Collab_Ops
        collab_ops_begin(&remove)
        collab_ops_begin(&undo)
        collab_op_write(&remove,&remove.tail,.Remove,base.name_hash("Id"),1,nil)
        collab_op_write(&undo,&undo.head,.Set,base.name_hash("Id"),1,mem.ptr_to_bytes(&id))
        collab_op_write(&undo,&undo.body,.Set,base.name_hash("Transform"),1,mem.ptr_to_bytes(&local))
        collab_op_write(&undo,&undo.body,.Set,base.name_hash("Mesh_Renderer"),1,mem.ptr_to_bytes(&mesh))
        collab_edit_apply(&s,st,collab_ops_pack(&remove,.Edit,0))
        st.echoed_edits+=1
        collab_edit_apply(&s,st,collab_ops_pack(&remove,.Edit,1),true)
        testing.expect_value(t,world.entities.alive,0)
        st.echoed_edits+=1
        collab_edit_apply(&s,st,collab_ops_pack(&undo,.Edit,1),true)
        testing.expect_value(t,len(st.crossed),0)
        if payload!=1 {
            testing.expect_value(t,world.entities.alive,0)
            continue
        }
        made:=core.entity_of(&world.entities,1)
        if !testing.expect(t,made!=old && made!=core.NONE) {continue}
        transform,placed:=core.get(&world.transforms,made)
        renderer,shown:=core.get(&world.meshes,made)
        testing.expect(t,placed && transform==local && shown && renderer.shape==mesh.shape)
    }
}
