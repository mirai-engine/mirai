package editor

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:editor/api"
import "mirai:host"
import vcs "mirai:kai"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"

@(test)
a_live_reload_refreshes_only_the_shared_scene_that_the_host_saved :: proc(t:^testing.T) {
    for imported in ([2]bool{true,false}) {check_shared_scene_reload(t,imported)}
}

@(private)
check_shared_scene_reload :: proc(t:^testing.T,imported:bool) {
    f:=prefab_open(t,"hot-scene");if f==nil {return}
    s:=&f.s
    a:=context.temp_allocator
    s.project_root,s.assets_root=f.root,project.path(f.root,ASSETS_FOLDER,allocator=a)
    testing.expect_value(t,os.make_directory(s.assets_root),nil)
    r:=files_registry(s)
    asset.registry_destroy(r)
    asset.registry_init(r,s.assets_root)
    scene:asset.Scene
    id:=base.Asset_Id{32,47}
    if !testing.expect_value(t,asset.scene_init(&scene,&f.assets.types,id),asset.Error.None) {return}
    defer asset.scene_destroy(&scene)
    if imported {
        source:=asset.Import_Info{source_hash=42}
        base.text_set(source.source[:],"map.glb")
        if !testing.expect_value(t,asset.import_put(&scene.doc,&f.assets.types,&source),asset.Error.None) {return}
    }
    asset.scene_entity_add(&scene,1,0,"Before")
    before,e:=asset.scene_bytes(&scene,a)
    if !testing.expect_value(t,e,asset.Error.None) {return}
    relative:="main.scene"
    file:=project.path(s.assets_root,relative,allocator=a)
    testing.expect_value(t,os.write_entire_file(file,before),nil)
    testing.expect_value(t,asset.registry_refresh(r,{relative}),asset.Error.None)
    state:=new(Collab_State);defer free(state)
    if !testing.expect(t,collab_snapshot_load(s,state,before)) {return}
    testing.expect(t,s.document.id=={} && document_path(s.document)=="")
    changed:=live_shared_scene(s)
    defer delete(changed.path,runtime.heap_allocator())
    if !testing.expect(t,changed.path=="assets/main.scene" && changed.id==id) {return}
    asset.scene_entity_add(&scene,2,0,"After")
    after,err:=asset.scene_bytes(&scene,a)
    if !testing.expect_value(t,err,asset.Error.None) {return}
    bad:=changed
    bad.id={1,2}
    testing.expect(t,!live_scene_update(&bad,before,after))
    testing.expect(t,!live_scene_update(&changed,before,after[:5]))
    db,opened:=store.open(base.test_folder(t,"live-scene-store"))
    if !testing.expect_value(t,opened,store.Error.None) {return}
    defer store.close(&db)
    source,_:=store.put(&db,before)
    target,_:=store.put(&db,after)
    edit:=vcs.Diff{path=changed.path,before={address=source,size=u64(len(before))},
                   after={address=target,size=u64(len(after))}}
    files,valid:=live_source_files(&db,s.project_root,{edit},&changed)
    if !testing.expect(t,valid && len(files)==1 && changed.content!=0) {return}
    testing.expect(t,!live_scene_refresh(s,changed),"An old registry cannot stand for the new scene")
    testing.expect_value(t,asset.registry_memory_set(r,relative,before),asset.Error.None)
    testing.expect_value(t,os.write_entire_file(file,files[0].other),nil)
    testing.expect(t,live_scene_refresh(s,changed))
    fresh,found:=asset.registry_find(r,id)
    testing.expect(t,found && fresh.content_hash==changed.content && len(r.memory)==0)
    testing.expect(t,asset.scene_entity_count(s.document.previous)==1,"Only the snapshot replaces the shared World")
}

// A guest that advances to the host's next revision keeps in memory only
// what that revision has not taken: what the session gave it and the
// revision holds leaves memory, which then neither grows over a long session
// nor stops a reload that keeps no session; an edit it has not stays.
@(test)
a_live_revision_drops_from_memory_what_it_holds :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"live-settle");if folder=="" {return}
    a:=context.temp_allocator
    db,opened:=store.open(project.path(folder,"store",allocator=a))
    if !testing.expect_value(t,opened,store.Error.None) {return}
    defer store.close(&db)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    material :: proc(t:^testing.T,types:^asset.Types,id:base.Asset_Id,roughness:f32) -> []u8 {
        info:=asset.MATERIAL_DEFAULTS
        info.roughness=roughness
        bytes,e:=asset.material_bytes(types,{id=id,info=info},context.temp_allocator)
        testing.expect_value(t,e,asset.Error.None)
        return bytes
    }
    rock,wood:=base.Asset_Id{91,1},base.Asset_Id{91,2}
    rock1,rock2,rock3:=material(t,&types,rock,0.1),material(t,&types,rock,0.2),material(t,&types,rock,0.3)
    wood1:=material(t,&types,wood,0.5)
    author:=vcs.identity_make()
    Item :: struct {path:string,data:[]u8}
    revision :: proc(t:^testing.T,s:^store.Store,author:^vcs.Identity,items:[]Item) -> vcs.Revision {
        files:=make([dynamic]vcs.File,0,len(items),context.temp_allocator)
        for item in items {
            address,e:=store.put(s,item.data)
            testing.expect_value(t,e,store.Error.None)
            append(&files,vcs.File{path=item.path,kind=.File,address=address,size=u64(len(item.data))})
        }
        tree,te:=vcs.tree_build(s,files[:])
        testing.expect_value(t,te,vcs.Error.None)
        commit:=vcs.Commit{id=vcs.random_id(vcs.Commit_Id),tree=tree,author=author.key}
        rev,ce:=vcs.commit_put(s,&commit,author)
        testing.expect_value(t,ce,vcs.Error.None)
        testing.expect_value(t,store.commit(s),store.Error.None)
        return rev
    }
    first:=revision(t,&db,&author,{{"assets/rock.mat",rock1},{"assets/wood.mat",wood1}})
    next_revision:=revision(t,&db,&author,{{"assets/rock.mat",rock2},{"assets/wood.mat",wood1}})
    Held :: struct {path:string,data:[]u8}
    Case :: struct {
        name:string,
        kept:bool,
        memory:[]Held,
        refreshed:bool,
        held:[]string, // what memory holds after
    }
    for c in ([]Case{
        {name="kept: the revision took the session's file",kept=true,memory={{"rock.mat",rock2}},refreshed=true},
        {name="kept: an edit the revision has not",kept=true,memory={{"rock.mat",rock3}},refreshed=true,held={"rock.mat"}},
        {name="kept: an unchanged file as the session gave it",kept=true,memory={{"wood.mat",wood1},{"rock.mat",rock3}},refreshed=true,held={"rock.mat"}},
        {name="not kept: what the revision took",memory={{"rock.mat",rock2},{"wood.mat",wood1}},refreshed=true},
        {name="not kept: an edit the revision has not",memory={{"rock.mat",rock3}},held={"rock.mat"}},
    }) {
        entries,ee:=live_tree_asset_entries(&db,first,ASSETS_FOLDER,a)
        if !testing.expectf(t,ee==.None,"%s: %v",c.name,ee) {return}
        assets:host.Assets
        virtual:=project.path(folder,ASSETS_FOLDER,allocator=a)
        if !testing.expect(t,host.assets_init(&assets,{root=virtual,storage=&db,store_entries=entries})) {return}
        defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        s:=Session{app=&app,project_root=folder,assets_root=virtual}
        r:=&assets.registry
        for held in c.memory {testing.expect_value(t,asset.registry_memory_set(r,held.path,held.data),asset.Error.None)}
        next:=new(Live_Open,runtime.heap_allocator())
        defer live_dispose(next)
        next.revision=next_revision
        next.asset_changes=make([dynamic]string,0,1,runtime.heap_allocator())
        append(&next.asset_changes,strings.clone("rock.mat",runtime.heap_allocator()))
        testing.expectf(t,live_assets_refresh(&s,next,c.kept)==c.refreshed,"%s: refreshed",c.name)
        held:=make([dynamic]string,a)
        for entry in r.memory {append(&held,entry.path)}
        testing.expectf(t,slice.equal(held[:],c.held),"%s: memory holds %v",c.name,held[:])
        if c.refreshed && len(c.held)==0 {
            file,found:=asset.registry_find(r,rock)
            stored,_:=asset.registry_store_find(r,"rock.mat")
            testing.expectf(t,found && file.path=="rock.mat" && stored==entries_address(&db,next_revision,"rock.mat"),
                "%s: the revision answers",c.name)
        }
        testing.expect(t,!os.exists(virtual),"no assets on disk")
    }
}

@(private="file")
entries_address :: proc(s:^store.Store,revision:vcs.Revision,path:string) -> store.Hash {
    entries,_:=live_tree_asset_entries(s,revision,ASSETS_FOLDER,context.temp_allocator)
    for entry in entries {if entry.path==path {return entry.address}}
    return {}
}

// The guest reconnects with the build it made: after the host ended its
// session, or (kept) in a session the host kept whose operations are of
// another layout than this build's.
@(test)
a_live_reload_renews_session_keys_and_retains_the_editor_socket_and_proposals :: proc(t:^testing.T) {
    for kept in ([2]bool{false,true}) {check_live_reload(t,kept)}
}

@(private)
check_live_reload :: proc(t:^testing.T,kept:bool) {
    f:=prefab_open(t,"hot-rejoin");if f==nil {return}
    s:=&f.s
    s.has_project,s.project_root=true,f.root
    s.build=new(Build_State);defer free(s.build)
    s.libraries.allocator=context.allocator
    // The test image borrows the fixture's metadata, freed with its World.
    defer {delete(s.libraries);delete(s.library_stamp);delete(f.app.step_ns)}
    db,e:=store.open(base.test_folder(t,"live-rejoin-store"))
    if !testing.expect_value(t,e,store.Error.None) {return}
    s.store=db
    defer store.close(&s.store)
    s.live=new(Live_Open,runtime.heap_allocator())
    defer {collab_close(s);live_dispose(s.live)}
    owner:=Editor_Window{live=s.live}
    old,error:=collab_start(s,.Guest,0,"Ben",{})
    if !testing.expect_value(t,error,Collab_Error.None) {return}
    socket,port,key:=s.live.udp.socket,old.port,old.pair.public
    old.live.sent_count,old.live.sent_ids=2,20
    old.live.sent[1]={id=20,state=.Waiting}
    old.live.sent[0]={id=19,state=.Accepted}
    s.live.revision,old.revision={0=1},{0=1}
    old.phase=.Joined
    testing.expect(t,!live_waiting(s))
    testing.expect_value(t,player_launch_start(s,false,"",1,""),LIVE_PLAYER_REFUSED)
    if kept {
        old.revision,old.kept,old.layout={0=2},true,collab_layout_hash(test_world_info(&f.world))+1
    } else {collab_end(old,"Updating")}
    testing.expect(t,live_waiting(s) && !play_start(s,true))
    testing.expect_value(t,play_begin(s,2,1,0,0),LIVE_WAIT_PLAY)
    testing.expect_value(t,player_launch_start(s,false,"",1,""),LIVE_WAIT_PLAY)
    next:=new(Live_Open,runtime.heap_allocator())
    next.in_place,next.client,next.revision,next.sources=true,47,{0=2},55
    next.library.info=test_world_info(&f.world)^
    next.library.info.sizes[.Shared]+=1
    next.world=core.world_layout_hash(&next.library.info)
    s.live_next=next
    testing.expect(t,live_replace(s,&owner),"A different Shared layout needs a fresh App")
    testing.expect(t,next.outbox.sent_count==2 && next.outbox.sent_ids==20 &&
        next.outbox.sent[1].state==.Waiting && next.outbox.sent[0].state==.Accepted)
    testing.expect(t,s.library_generation==0 && s.live==owner.live && s.live_next==next)
    next.library.info=test_world_info(&f.world)^
    next.world=core.world_layout_hash(&next.library.info)
    previous:=test_world_info(&f.world).schema^
    f.assets.types.defaults=&previous.schema
    if !testing.expect(t,!live_replace(s,&owner)) {return}
    current:=collab_state(s)
    if !testing.expect(t,current!=nil && current.phase==.Connecting && !current.kept) {return}
    testing.expect(t,s.live==next && owner.live==next && s.live_next==nil && next.timing.reloaded)
    testing.expect(t,s.library_generation==1 && s.build.sources==55 && s.app==&f.app && s.ai==&f.ai)
    testing.expect(t,f.assets.types.defaults==&test_world_info(&f.world).schema.schema)
    testing.expect(t,s.live.udp.socket==socket && current.port==port && current.pair.public!=key)
    testing.expect(t,current.revision==next.revision && collab_of(s).client==47 && live_waiting(s))
    testing.expect(t,current.live.sent_count==2 && current.live.sent_ids==20 &&
        current.live.sent[1].state==.Waiting && current.live.sent[0].state==.Accepted)
}

@(test)
joining_flushes_parked_documents_and_keeps_the_active_tab_on_failure :: proc(t:^testing.T) {
    f:=prefab_open(t,"live-flush");if f==nil {return}
    s:=&f.s
    documents_ensure(s)
    defer documents_free(s)
    testing.expect_value(t,live_flush(s),"")
    entity_create(s,{name="Original",named=true})
    core.world_settle(edited_world(s))
    testing.expect(t,live_flush(s)!="","A changed, untitled scene has no file to return to")
    if !testing.expect_value(t,document_file_give(s,"original.scene"),Document_Error.None) {return}
    testing.expect_value(t,live_flush(s),"")
    testing.expect(t,os.is_file(document_file(s.document)))
    local:=s.edit_world
    if !testing.expect(t,document_tab_new(s)) {return}
    scene_new(s,true)
    defer document_activate(s,0)
    root:=test_only_root(edited_world(s))
    testing.expect(t,entity_rename(s,root,"Workshop"))
    if !testing.expect(t,document_activate(s,0)) {return}
    testing.expect(t,live_flush(s)!="","A parked untitled prefab cannot be discarded")
    testing.expect(t,s.active_document==0 && s.edit_world==local)
    document_tab_exchange(s,&s.documents[1])
    testing.expect_value(t,document_file_give(s,"workshop.prefab"),Document_Error.None)
    document_tab_exchange(s,&s.documents[1])
    testing.expect_value(t,live_flush(s),"")
    testing.expect(t,s.active_document==0 && s.edit_world==local)
    testing.expect(t,os.is_file(document_file(&s.documents[1].document)))
    data,ok:=documents_snapshot(s,context.allocator)
    if !testing.expect(t,ok) {return}
    defer delete(data)
    document_activate(s,1)
    document_close_active(s)
    testing.expect_value(t,documents_restore_data(s,data),"")
    testing.expect(t,len(s.documents)==2 && s.active_document==0 && s.edit_world==local)
    testing.expect(t,len(s.edits.steps)==0 && len(s.documents[1].edits.steps)==0)
    testing.expect(t,document_activate(s,1))
    restored:=edited_world(s)
    testing.expect_value(t,entity_name(restored,test_only_root(restored)),"Workshop")
}

@(test)
the_window_keeps_its_rpc_listener_and_port_file_across_projects :: proc(t:^testing.T) {
    owner:Editor_Window
    defer api_destroy(owner.api)
    local:=prefab_open(t,"window-local");if local==nil {return}
    checkout:=prefab_open(t,"window-guest");if checkout==nil {return}
    visit:Live_Open
    checkout.s.live=&visit
    options:=Options{headless=true,no_gpu=true,api_port_any=true}
    file:=project.path(local.root,".mirai",api.PORT_FILE,allocator=context.temp_allocator)
    guest_file:=project.path(checkout.root,".mirai",api.PORT_FILE,allocator=context.temp_allocator)
    port:=0
    for f in ([3]^Prefab_Fixture{local,checkout,local}) {
        s:=&f.s
        s.api,s.project_root,s.headless,s.has_project=&f.editor.api,f.root,true,true
        if !testing.expect(t,services_open(s,options,&owner)) {return}
        st:=api_state(s)
        if port==0 {port=api_port(s)}
        testing.expect(t,port>0 && api_port(s)==port && st.manual && st.server.user==s)
        testing.expect(t,st.entries[0].session==s && st.count>0)
        api_port_file_refresh(s)
        services_close(s,&owner)
        testing.expect(t,owner.api==st && s.api.state==nil)
        testing.expect(t,os.exists(file) && !os.exists(guest_file))
    }
    api_destroy(owner.api)
    owner.api=nil
    testing.expect(t,!os.exists(file))
}

@(test)
a_failed_checkout_returns_to_the_local_project_with_the_reason :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"live-failed")
    if folder=="" {return}
    options:=Options{project=folder,headless=true,no_gpu=true}
    checkout:=Live_Open{root=folder}
    owner:=Editor_Window{live=&checkout}
    code,next,change:=run(&owner,nil,&options,nil)
    testing.expect(t,code!=EDITOR_OK && next==nil && change && owner.failure[0]!=0)
    owner.live=nil
    _,_,change=run(&owner,nil,&options,nil)
    testing.expect(t,!change,"A missing local library must not loop")

    f:=prefab_open(t,"live-ended");if f==nil {return}
    st:=new(Collab_State);defer free(st)
    st.phase,st.reason=.Ended,"Disconnected"
    f.editor.collab.state=st
    live_return_reason(&f.s,&owner)
    testing.expect_value(t,base.text_get(owner.failure[:]),st.reason)
    base.text_set(f.editor.collab.failure[:],"The rebuild failed")
    live_return_reason(&f.s,&owner)
    testing.expect_value(t,base.text_get(owner.failure[:]),"The rebuild failed")
    f.editor.collab.state=nil
}
