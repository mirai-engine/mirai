package editor

import "base:runtime"
import "core:fmt"
import "core:thread"
import "core:slice"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:cook/build"
import "mirai:kai/hub"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:project"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import "mirai:editor/history"
import vcs "mirai:kai"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"
import "mirai:ui"

// An editor whose project is at its root with its assets under assets/, in a
// session state of role: messages go between two of them by hand.
@(private="file")
Proposal_End :: struct {
    using f:Prefab_Fixture,
}

@(private="file")
proposal_end_init :: proc(t:^testing.T,e:^Proposal_End,name:string,role:Collab_Role) -> bool {
    if !prefab_fixture_init(t,&e.f,name) {return false}
    assets:=fmt.aprintf("%s/assets",e.root)
    os.make_directory_all(assets)
    asset.registry_destroy(&e.assets.registry)
    asset.registry_init(&e.assets.registry,assets)
    e.s.assets_root=assets
    e.s.project_root=e.root
    e.s.has_project=true
    proposal_write(e,"project.mirai",`{"name":"TaskTest"}`)
    st:=new(Collab_State)
    st.role,st.phase=role,.Joined
    st.virtual=true
    if role==.Guest {
        st.self,st.role_in_repo=1,.Writer
        st.peers[0].used=true
    } else {
        st.peers[0]={used=true,joined=true}
        st.peers[1]={used=true,joined=true,client=77,key={0=9},role=.Writer,admitted=true}
        st.peers[1].name_length=copy(st.peers[1].name[:],"Ben")
    }
    collab_of(&e.s).state=st
    return true
}

@(private="file")
proposal_end_destroy :: proc(e:^Proposal_End) {
    if st:=collab_state(&e.s);st!=nil {
        live_proposals_free(&st.live)
        for &peer in st.peers {collab_peer_free(&peer)}
        collab_files_free(st)
        free(st)
        collab_of(&e.s).state=nil
    }
    store.close(&e.s.store)
    delete(e.s.assets_root)
    prefab_fixture_destroy(&e.f)
}

// Local fixtures open the same object store. Each writer signs as its own device.
@(private="file")
proposal_base :: proc(t:^testing.T,host,guest:^Proposal_End,path:="",text:="",test:="") {
    db:=&host.s.store
    if db.root=="" {
        e:store.Error
        db^,e=store.open(fmt.tprintf("%s/store",host.root))
        if !testing.expect_value(t,e,store.Error.None) {return}
    }
    files:=make([dynamic]vcs.File,context.temp_allocator)
    if test!="" {proposal_write(host,"game/source_test.odin",test)}
    for item in ([][2]string{{"assets/a.bin","private"},{"project.mirai",`{"name":"TaskTest"}`},{path,text},{test==""?"":"game/source_test.odin",test}}) {
        if item[0]=="" {continue}
        addr,e:=store.put(db,transmute([]u8)item[1])
        if !testing.expect_value(t,e,store.Error.None) {return}
        append(&files,vcs.File{path=item[0],kind=.File,address=addr,size=u64(len(item[1]))})
    }
    slice.sort_by(files[:],proc(a,b:vcs.File)->bool{return a.path<b.path})
    tree,te:=vcs.tree_build(db,files[:])
    if !testing.expect_value(t,te,vcs.Error.None) {return}
    identity,_:=vcs.machine_identity(db)
    commit:=vcs.Commit{id=vcs.random_id(vcs.Commit_Id),tree=tree,author=identity.key}
    rev,e:=vcs.commit_put(db,&commit,&identity)
    if !testing.expect_value(t,e,vcs.Error.None) {return}
    testing.expect_value(t,store.commit(db),store.Error.None)
    hs:=collab_state(&host.s)
    hs.host_key,hs.revision=identity.key,rev
    if guest!=nil {
        guest.s.store,_=store.open(db.root)
        collab_state(&guest.s).revision=rev
        hs.peers[1].key=identity.key
    }
}

@(private="file")
proposal_load :: proc(s:^Session) {
    st:=collab_state(s)
    for &p in st.live.pending {
        if p.kind!=.Code || len(p.files)>0 {continue}
        w:=Live_Work{storage=&s.store,draft=p.draft,author=p.key}
        context.allocator=runtime.heap_allocator()
        defer live_stage_changes_free(&w.changes)
        if live_draft_read(&w)=="" {_=live_take_diff(st,&p,&w)}
    }
}

@(private="file")
proposal_submit :: proc(s:^Session,kind:Live_Kind,changes:[]Live_Change) -> string {
    if kind==.Import {return live_submit(s,kind,changes)}
    st:=collab_state(s)
    w:=Live_Work{storage=&s.store,revision=st.revision}
    w.changes=slice.clone_to_dynamic(changes,context.temp_allocator)
    if why:=live_draft_make(&w);why!="" {return why}
    if why:=live_submit(s,kind,changes,w.draft);why!="" {return why}
    if st.role==.Host {proposal_load(s)}
    return ""
}

// What one end queued for the other is received there, as the session's
// reliable channel would deliver it.
@(private="file")
proposal_deliver :: proc(from,to:^Proposal_End) -> int {
    a,b:=collab_state(&from.s),collab_state(&to.s)
    peer:=&a.peers[a.role==.Guest?0:1]
    count:=0
    for message in peer.out[peer.head:] {
        collab_receive(&to.s,b,b.role==.Host?1:-1,message,0)
        delete(message)
        count+=1
    }
    if b.role==.Host && b.server_key=={} {proposal_load(&to.s)}
    clear(&peer.out)
    peer.head=0
    return count
}

@(private="file")
proposal_disk :: proc(e:^Proposal_End,path:string) -> (text:string,here:bool) {
    data,error:=os.read_entire_file(fmt.tprintf("%s/%s",e.root,path),context.temp_allocator)
    return string(data),error==nil
}

@(private="file")
proposal_write :: proc(e:^Proposal_End,path,text:string) {
    full:=fmt.tprintf("%s/%s",e.root,path)
    os.make_directory_all(full[:strings.last_index_byte(full,'/')])
    _=os.write_entire_file(full,transmute([]u8)text)
}

@(private="file")
proposal_hash :: proc(text:string) -> store.Hash {return store.address_of_bytes(transmute([]u8)text)}

// These fixtures use a synthetic World without an editor library. Proceed
// from a successful check to exercise the acceptance path independently.
@(private="file")
proposal_checked :: proc(t:^testing.T,e:^Proposal_End,p:^Live_Proposal) {
    hash,ok:=live_code_hash(e.root,p.files)
    testing.expect(t,ok)
    p.validation,p.checked=.Passed,hash
}

@(test)
live_paths_refuse_escapes_hidden_parts_and_the_wrong_kind :: proc(t:^testing.T) {
    s:Session
    s.project_root,s.assets_root="/p","/p/assets"
    Case :: struct {kind:Live_Kind,path:string,ok:bool}
    cases:=[]Case{
        {.Code,"game/main.odin",true},
        {.Code,"editor/ui.odin",true},
        {.Code,"plugins/x/editor/tool.odin",false},
        {.Code,"shaders/sky.slang",false},
        {.Code,"game/notes.txt",false},
        {.Code,"assets/x.odin",false},
        {.Code,"assets/world.scene",false},
        {.Code,"assets/sky.mat",false},
        {.Code,"game/shaders/shaders_gen.odin",false},
        {.Code,"game/worlds_gen_test.odin",false},
        {.Code,"game/testdata/sample.odin",false},
        {.Code,"../outside.odin",false},
        {.Code,"game/../../x.odin",false},
        {.Code,"/etc/x.odin",false},
        {.Code,"C:/x.odin",false},
        {.Code,"game\\x.odin",false},
        {.Code,"game//x.odin",false},
        {.Code,"./game/x.odin",false},
        {.Code,".mirai/gen/x.odin",false},
        {.Code,"game/.hidden.odin",false},
        {.Code,"game/con.odin",false},
        {.Code,"game/LPT1.odin",false},
        {.Code,"game/x .odin",true},
        {.Code,"game. /x.odin",false},
        {.Code,"game/x\x01.odin",false},
        {.Code,"",false},
        {.Code,strings.repeat("a/",200,context.temp_allocator),false},
        {.Import,"assets/rock.mesh",true},
        {.Import,"assets/props/rock.tex",true},
        {.Import,"assets",false},
        {.Import,"assets/",false},
        {.Import,"assetsx/rock.mesh",false},
        {.Import,"game/rock.mesh",false},
        {.Import,"assets/script.odin",false},
        {.Import,"assets/.kai/x",false},
    }
    for c in cases {
        why:=live_path_check(&s,c.kind,c.path)
        testing.expectf(t,(why=="")==c.ok,"%v %q: %q",c.kind,c.path,why)
    }
}

// Code travels by revision. Imports carry their files for review.
@(test)
only_verified_code_and_approved_imports_reach_the_host :: proc(t:^testing.T) {
    host,guest:=new(Proposal_End),new(Proposal_End)
    defer {free(host);free(guest)}
    ok:=proposal_end_init(t,host,"proposals-host",.Host) && proposal_end_init(t,guest,"proposals-guest",.Guest)
    defer {proposal_end_destroy(guest);proposal_end_destroy(host)}
    if !ok {return}
    hs,gs:=collab_state(&host.s),collab_state(&guest.s)
    proposal_write(host,"game/main.odin","old\nsame\n")
    proposal_base(t,host,guest,"game/main.odin","old\nsame\n")

    code:=[]Live_Change{
        {path="game/main.odin",before=proposal_hash("old\nsame\n"),data=transmute([]u8)string("new\nsame\n")},
        {path="game/extra.odin",data=transmute([]u8)string("extra\n")},
    }
    testing.expect_value(t,proposal_submit(&guest.s,.Code,code),"")
    testing.expect_value(t,proposal_deliver(guest,host),1)
    if !testing.expect_value(t,len(hs.live.pending),1) {return}
    p:=&hs.live.pending[0]
    testing.expect_value(t,p.kind,Live_Kind.Code)
    testing.expect_value(t,p.key,hs.peers[1].key)
    text,_:=proposal_disk(host,"game/main.odin")
    testing.expect_value(t,text,"old\nsame\n")
    _,here:=proposal_disk(host,"game/extra.odin")
    testing.expect(t,!here,"nothing is written before the combined check")
    testing.expect_value(t,live_diff(transmute([]u8)string("old\nsame\n"),p.files[1].data,context.temp_allocator),"-old\n+new\n same\n")
    testing.expect(t,strings.contains(live_review(&host.s,p.id,.Accept),"automatically"))
    testing.expect(t,strings.contains(live_install(&host.s,p),"verification"))
    proposal_checked(t,host,p)
    testing.expect_value(t,live_install(&host.s,p),"")
    text,_=proposal_disk(host,"game/main.odin")
    testing.expect_value(t,text,"new\nsame\n")
    text,_=proposal_disk(host,"game/extra.odin")
    testing.expect_value(t,text,"extra\n")
    testing.expect(t,hs.build_pending)
    testing.expect_value(t,proposal_deliver(host,guest),0)
    testing.expect_value(t,gs.live.sent[0].state,Live_State.Waiting)
    live_activation_end(&host.s,hs,"")
    testing.expect(t,!hs.build_pending)
    testing.expect_value(t,len(hs.live.pending),0)
    testing.expect_value(t,hs.live.held,0)
    testing.expect_value(t,proposal_deliver(host,guest),1)
    testing.expect_value(t,gs.live.sent[0].state,Live_State.Accepted)

    // An import goes through the files of the assets.
    source:=asset.Import_Info{source_hash=10}
    bytes,e:=asset.material_bytes(&guest.assets.types,{id={1,2},info=asset.MATERIAL_DEFAULTS,source=&source},context.temp_allocator)
    if !testing.expect_value(t,e,asset.Error.None) {return}
    material:=[]Live_Change{{path="assets/rock.mat",data=bytes}}
    testing.expect_value(t,live_submit(&guest.s,.Import,material),"")
    proposal_deliver(guest,host)
    if !testing.expect_value(t,len(hs.live.pending),1) {return}
    testing.expect_value(t,live_review(&host.s,hs.live.pending[0].id,.Accept),"")
    r:=files_registry(&host.s)
    data,present,_:=history.file_contents(r,asset.registry_file_path(r,"rock.mat",context.temp_allocator),context.temp_allocator)
    testing.expect(t,present && string(data)==string(bytes))

    // What the author did not see is never overwritten; a rejection tells them why.
    stale:=[]Live_Change{{path="game/main.odin",before=proposal_hash("old\nsame\n"),data=transmute([]u8)string("mine\n")}}
    testing.expect_value(t,proposal_submit(&guest.s,.Code,stale),"")
    proposal_deliver(guest,host)
    if !testing.expect_value(t,len(hs.live.pending),1) {return}
    testing.expect(t,strings.contains(live_install(&host.s,&hs.live.pending[0]),"changed since"))
    text,_=proposal_disk(host,"game/main.odin")
    testing.expect_value(t,text,"new\nsame\n")
    testing.expect_value(t,len(hs.live.pending),1)
    live_resolve(&host.s,hs,0,"merge first")
    proposal_deliver(host,guest)
    last:=&gs.live.sent[gs.live.sent_count-1]
    testing.expect_value(t,last.state,Live_State.Rejected)
    testing.expect_value(t,string(last.reason[:last.reason_length]),"merge first")

    // A new file must not be there yet.
    taken:=[]Live_Change{{path="game/extra.odin",data=transmute([]u8)string("again\n")}}
    testing.expect_value(t,proposal_submit(&guest.s,.Code,taken),"")
    proposal_deliver(guest,host)
    testing.expect(t,strings.contains(live_install(&host.s,&hs.live.pending[0]),"created since"))
    live_resolve(&host.s,hs,0,"conflict")

    // A folder on the way that is a link is never followed.
    outside:=base.test_folder(t,"proposals-outside")
    if os.symlink(outside,fmt.tprintf("%s/game/link",host.root))==nil {
        linked:=[]Live_Change{{path="game/link/evil.odin",data=transmute([]u8)string("evil\n")}}
        testing.expect_value(t,proposal_submit(&guest.s,.Code,linked),"")
        proposal_deliver(guest,host)
        testing.expect(t,strings.contains(live_install(&host.s,&hs.live.pending[0]),"link"))
        testing.expect(t,!os.exists(fmt.tprintf("%s/evil.odin",outside)))
        live_resolve(&host.s,hs,0,"conflict")
    }

    // An author that left cannot be accepted; one that only reads proposes nothing.
    testing.expect_value(t,proposal_submit(&guest.s,.Code,taken[:0]),fmt.tprintf("a proposal holds 1 to %d files",LIVE_CHANGES))
    later:=[]Live_Change{{path="game/later.odin",data=transmute([]u8)string("later\n")}}
    testing.expect_value(t,proposal_submit(&guest.s,.Code,later),"")
    proposal_deliver(guest,host)
    hs.peers[1].client=78
    testing.expect(t,strings.contains(live_install(&host.s,&hs.live.pending[0]),"no longer in the session"))
    hs.peers[1].client=77
    live_resolve(&host.s,hs,0,"conflict")
    proposal_deliver(host,guest)
    hs.peers[1].role=.Reader
    testing.expect_value(t,proposal_submit(&guest.s,.Code,later),"")
    proposal_deliver(guest,host)
    testing.expect_value(t,len(hs.live.pending),0)
    proposal_deliver(host,guest)
    last=&gs.live.sent[gs.live.sent_count-1]
    testing.expect_value(t,string(last.reason[:last.reason_length]),"you only read this repository")
    gs.role_in_repo=.Reader
    testing.expect(t,proposal_submit(&guest.s,.Code,later)!="")
}

@(test)
proposal_review_names_changed_entities_without_exposing_unreadable_binary_data :: proc(t:^testing.T) {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    scene:asset.Scene
    if !testing.expect_value(t,asset.scene_init(&scene,&types,{1,8}),asset.Error.None) {return}
    defer asset.scene_destroy(&scene)
    a:=context.temp_allocator
    asset.scene_entity_add(&scene,1,0,"Root")
    before,old:=asset.scene_bytes(&scene,a)
    asset.scene_entity_add(&scene,2,1,"New Lamp")
    after,changed:=asset.scene_bytes(&scene,a)
    if !testing.expect(t,old==.None && changed==.None) {return}
    added,removed:=live_diff(before,after,a),live_diff(after,before,a)
    testing.expectf(t,strings.contains(added,"+ New Lamp"),"%s",added)
    testing.expectf(t,strings.contains(removed,"- New Lamp"),"%s",removed)
    testing.expect_value(t,live_diff(nil,[]u8{0,1,2},a),"(binary)")
    testing.expect_value(t,live_diff(nil,[]u8{0xff,'\n'},a),"(binary)")
    testing.expect_value(t,live_diff(nil,make([]u8,ka.DETAIL_BYTES+1,a),a),"(too large to compare)")
}

@(test)
an_import_is_checked_in_full_before_any_write :: proc(t:^testing.T) {
    host,guest:=new(Proposal_End),new(Proposal_End)
    defer {free(host);free(guest)}
    ok:=proposal_end_init(t,host,"import-host",.Host) && proposal_end_init(t,guest,"import-guest",.Guest)
    defer {proposal_end_destroy(guest);proposal_end_destroy(host)}
    if !ok {return}
    hs:=collab_state(&host.s)
    types:=&guest.assets.types
    scene_bytes :: proc(t:^testing.T,types:^asset.Types,id:base.Asset_Id) -> []u8 {
        scene:asset.Scene
        if !testing.expect_value(t,asset.scene_init(&scene,types,id),asset.Error.None) {return nil}
        defer asset.scene_destroy(&scene)
        data,e:=asset.scene_bytes(&scene,context.temp_allocator)
        testing.expect_value(t,e,asset.Error.None)
        return data
    }
    shared:=scene_bytes(t,types,{1,2})
    other:=scene_bytes(t,types,{3,4})
    material,e:=asset.material_bytes(types,{id={5,6},info=asset.MATERIAL_DEFAULTS},context.temp_allocator)
    if !testing.expect_value(t,e,asset.Error.None) {return}
    corrupt:=slice_clone(other)
    defer delete(corrupt)
    corrupt[len(corrupt)-1]~=1
    host.document.id={1,2}
    document_name(&host.document,"world.scene",fmt.tprintf("%s/world.scene",host.s.assets_root))
    proposal_write(host,"assets/world.scene",string(shared))
    cases:=[]Live_Change{
        {path="assets/fake.mat",data=transmute([]u8)string("material")},
        {path="assets/corrupt.scene",data=corrupt},
        {path="assets/wrong.mat",data=other},
        {path="assets/copy.mat",data=material},
        {path="assets/world.scene",before=store.address_of_bytes(shared),data=shared},
        {path="assets/world.scene",before=store.address_of_bytes(shared),data=other},
        {path="assets/alias.scene",data=shared},
    }
    for c in cases {
        changes:=[]Live_Change{{path="assets/rock.mat",data=material},c}
        testing.expect_value(t,live_submit(&guest.s,.Import,changes),"")
        proposal_deliver(guest,host)
        if !testing.expect_value(t,len(hs.live.pending),1) {return}
        id:=hs.live.pending[0].id
        why:=live_review(&host.s,id,.Accept)
        testing.expectf(t,strings.contains(why,c.path),"%s: %s",c.path,why)
        if c.path=="assets/world.scene" || c.path=="assets/alias.scene" {
            testing.expect(t,strings.contains(why,"editing this scene"),why)
        }
        testing.expect_value(t,len(host.assets.registry.memory),0)
        testing.expect_value(t,len(hs.changed_files),0)
        testing.expect_value(t,live_review(&host.s,id,.Reject),"")
    }
}

@(test)
the_session_preview_refreshes_on_demand_and_accept_rechecks_every_file :: proc(t:^testing.T) {
    host,guest:=new(Proposal_End),new(Proposal_End)
    defer {free(host);free(guest)}
    ok:=proposal_end_init(t,host,"preview-host",.Host) && proposal_end_init(t,guest,"preview-guest",.Guest)
    defer {proposal_end_destroy(guest);proposal_end_destroy(host)}
    if !ok {return}
    s,hs:=&host.s,collab_state(&host.s)
    source:=asset.Import_Info{source_hash=10}
    first,a:=asset.material_bytes(&guest.assets.types,{id={1,2},info=asset.MATERIAL_DEFAULTS,source=&source},context.temp_allocator)
    second,b:=asset.material_bytes(&guest.assets.types,{id={3,4},info=asset.MATERIAL_DEFAULTS,source=&source},context.temp_allocator)
    if !testing.expect(t,a==.None && b==.None) {return}
    changes:=[]Live_Change{
        {path="assets/a.mat",before=proposal_hash(string(first)),data=first},
        {path="assets/b.mat",data=second},
    }
    proposal_write(host,changes[0].path,string(first))
    testing.expect_value(t,live_submit(&guest.s,.Import,changes),"")
    proposal_deliver(guest,host)
    if !testing.expect_value(t,len(hs.live.pending),1) {return}
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    host.gui.ctx,host.gui.begun=&ctx,true
    run :: proc(t:^testing.T,s:^Session,st:^Collab_State,input:ui.Input) {
        ctx:=s.gui.ctx
        ui.frame_begin(ctx,input)
        if ui.box(ctx,{width=ui.fixed(SESSION_WIDTH-24),height=ui.fixed(400),direction=.Column,gap=6}) {
            share_proposals_build(s,st)
        }
        frame:=ui.frame_end(ctx)
        testing.expect(t,!frame.overflow && ctx.stats.layout_errors==0)
    }
    click :: proc(t:^testing.T,s:^Session,st:^Collab_State,button:string) {
        ctx:=s.gui.ctx
        ui.id_push(ctx,ui.id(ctx,"share_proposal",st.live.pending[0].id))
        rect,found:=ui.widget_rect(ctx,ui.id(ctx,button))
        ui.id_pop(ctx)
        if !testing.expect(t,found && rect.w>0,button) {return}
        at:=[2]f32{rect.x+rect.w/2,rect.y+rect.h/2}
        run(t,s,st,{size={800,600},pointer=at,pressed={.Left},down={.Left}})
        run(t,s,st,{size={800,600},pointer=at,released={.Left}})
        run(t,s,st,{size={800,600},pointer_absent=true})
    }
    run(t,s,hs,{size={800,600},pointer_absent=true})
    click(t,s,hs,"review")
    v:=&hs.live.preview
    testing.expect_value(t,v.diff,live_diff(first,first,context.temp_allocator))
    click(t,s,hs,"next")
    testing.expect_value(t,v.diff,live_diff(nil,second,context.temp_allocator))
    proposal_write(host,changes[0].path,"edited\n")
    run(t,s,hs,{size={800,600},pointer_absent=true})
    testing.expect_value(t,v.problem[0],u8(0))
    click(t,s,hs,"accept")
    testing.expect(t,strings.contains(base.text_get(v.problem[:]),"assets/a.mat"))
    testing.expect_value(t,len(hs.live.pending),1)
    proposal_write(host,changes[0].path,string(first))
    click(t,s,hs,"review")
    testing.expect_value(t,v.problem[0],u8(0))
    click(t,s,hs,"accept")
    testing.expect_value(t,len(hs.live.pending),0)
    testing.expect_value(t,v.diff,"")
    long:=strings.repeat("x",LIVE_DIFF_BYTES+1,context.temp_allocator)
    cut:=live_diff(nil,transmute([]u8)long,context.temp_allocator)
    testing.expect(t,len(cut)<=LIVE_DIFF_BYTES && strings.contains(cut,"(cut)"))
    many:=strings.repeat("\n",(128<<10)+1,context.temp_allocator)
    testing.expect_value(t,live_diff(nil,transmute([]u8)many,context.temp_allocator),"(too many lines to compare)")
}

// A proposal cut anywhere or with a forged count is refused whole: nothing
// waits, and the guest hears why.
@(test)
a_proposal_cut_or_forged_is_refused_whole :: proc(t:^testing.T) {
    host,guest:=new(Proposal_End),new(Proposal_End)
    defer {free(host);free(guest)}
    ok:=proposal_end_init(t,host,"proposals-cut-host",.Host) && proposal_end_init(t,guest,"proposals-cut-guest",.Guest)
    defer {proposal_end_destroy(guest);proposal_end_destroy(host)}
    if !ok {return}
    hs,gs:=collab_state(&host.s),collab_state(&guest.s)
    proposal_base(t,host,guest)
    changes:=[]Live_Change{
        {path="game/a.odin",data=transmute([]u8)string("a\n")},
        {path="game/b.odin",data=transmute([]u8)string("b\n")},
    }
    testing.expect_value(t,proposal_submit(&guest.s,.Code,changes),"")
    message:=slice_clone(gs.peers[0].out[0])
    defer delete(message)
    for cut in 0..<len(message) {
        collab_receive(&host.s,hs,1,message[:cut],0)
        testing.expectf(t,len(hs.live.pending)==0,"cut at %d",cut)
    }
    forged:=slice_clone(message)
    defer delete(forged)
    testing.expect(t,len(message)<160)
    forged[len(forged)-1]~=1 // mismatched ref
    collab_receive(&host.s,hs,1,forged,0)
    testing.expect_value(t,len(hs.live.pending),0)
    forged[len(forged)-1]~=1
    forged[5]=9 // the kind
    collab_receive(&host.s,hs,1,forged,0)
    testing.expect_value(t,len(hs.live.pending),0)
    collab_receive(&host.s,hs,1,message,0)
    testing.expect_value(t,len(hs.live.pending),1)
    collab_receive(&host.s,hs,1,message,0)
    testing.expect_value(t,len(hs.live.pending),1)
    testing.expect_value(t,proposal_submit(&guest.s,.Code,[]Live_Change{changes[0],changes[0]}),"game/a.odin is twice in the proposal")
}

@(test)
guest_agent_code_stays_private_until_the_host_verifies_the_combined_sources :: proc(t:^testing.T) {
    host,guest:=new(Proposal_End),new(Proposal_End)
    defer {free(host);free(guest)}
    ok:=proposal_end_init(t,host,"agent-code-host",.Host) && proposal_end_init(t,guest,"agent-code-guest",.Guest)
    defer {proposal_end_destroy(guest);proposal_end_destroy(host)}
    if !ok {return}
    m:=new(Ai);defer free(m)
    defer ai_code_free(m)
    m.task_count=1
    task:=&m.tasks[0];task.id=1
    defer ai_review_free(&task.review)
    checkout:Live_Open
    guest.s.live=&checkout
    defer {guest.s.live=nil}
    path:="game/logic.odin"
    before:="package game\nSPEED :: 3\n"
    after:="package game\nSPEED :: 4\n"
    proposal_write(host,path,before)
    proposal_write(guest,path,before)
    proposal_base(t,host,guest,path,before)
    rev:=collab_state(&guest.s).revision
    collab_state(&guest.s).revision,checkout.revision=rev,rev
    if !testing.expect_value(t,ai_code_begin(&guest.s,m,task),"") {return}
    work:=task.work
    testing.expect(t,work.stage.folder=="" && work.thread==nil && !work.ready)
    if !testing.expect(t,live_work_start(work,.Prepare)) {return}
    thread.join(work.thread)
    thread.destroy(work.thread)
    work.thread=nil
    work.ready=true
    testing.expect(t,!os.exists(fmt.tprintf("%s/assets",work.stage.folder)))
    if !testing.expect_value(t,work.problem,"") {return}
    if !testing.expect(t,work.stage.folder!=guest.root && work.revision==rev) {return}
    file:=fmt.tprintf("%s/%s",ai_task_folder(&guest.s,task),path)
    if !testing.expect(t,os.write_entire_file(file,transmute([]u8)after)==nil) {return}
    work.changes,_,_,_=live_stage_changes(&work.stage,live_task_path,runtime.heap_allocator())
    if !testing.expect_value(t,live_draft_make(work),"") {return}
    work.action,task.finish_called,task.state=.Finish,true,.Done
    testing.expect(t,ai_code_end(&guest.s,m,task))
    result:=ai_task_result(&guest.s,task,context.temp_allocator,false,0)
    if testing.expect_value(t,len(result.changed_files),1) {testing.expect_value(t,result.changed_files[0],path)}
    testing.expect(t,!task.review.pending && len(task.review.changed_files)==0)
    if !testing.expect_value(t,proposal_deliver(guest,host),1) {return}
    hs:=collab_state(&host.s)
    if !testing.expect_value(t,len(hs.live.pending),1) {return}
    text,_:=proposal_disk(host,path)
    testing.expect(t,text==before && !hs.build_pending)
    proposal_checked(t,host,&hs.live.pending[0])
    testing.expect_value(t,live_install(&host.s,&hs.live.pending[0]),"")
    text,_=proposal_disk(host,path)
    testing.expect(t,text==after && hs.build_pending)
    text,_=proposal_disk(guest,path)
    testing.expect_value(t,text,before)
}

@(test)
a_hosts_agent_cannot_bypass_the_combined_build_or_overwrite_a_later_change :: proc(t:^testing.T) {
    host:=new(Proposal_End)
    defer free(host)
    if !proposal_end_init(t,host,"task-merge",.Host) {return}
    defer proposal_end_destroy(host)
    s,st:=&host.s,collab_state(&host.s)
    path:="game/main.odin"
    first:="package game\n\na :: 1\nb :: 2\nc :: 3\n"
    theirs:="package game\n\na :: 10\nb :: 2\nc :: 3\n"
    ours:="package game\n\na :: 1\nb :: 2\nc :: 30\n"
    both:="package game\n\na :: 10\nb :: 2\nc :: 30\n"
    proposal_base(t,host,nil,path,first)
    proposal_write(host,path,ours)
    change:=Live_Change{path=path,before=proposal_hash(first),data=transmute([]u8)theirs}
    if !testing.expect_value(t,proposal_submit(s,.Code,{change}),"") {return}
    p:=&st.live.pending[0]
    testing.expect(t,p.local && live_author(st,p)==0 && !st.build_pending)
    testing.expect(t,strings.contains(live_check(s,p),"Stale"))
    if !testing.expect_value(t,live_rebase(s,st,p),"") {return}
    testing.expect_value(t,string(p.files[0].data),both)
    testing.expect_value(t,p.files[0].before,proposal_hash(ours))
    testing.expect(t,st.live.held==live_bytes(p))
    testing.expect_value(t,live_check(s,p),"")
    testing.expect(t,strings.contains(live_install(s,p),"verification"))
    proposal_checked(t,host,p)
    proposal_write(host,"game/other.odin","package game\n")
    testing.expect(t,strings.contains(live_install(s,p),"changed"))
    testing.expect(t,!st.build_pending)
    text,_:=proposal_disk(host,path)
    testing.expect_value(t,text,ours)
    proposal_checked(t,host,p)
    testing.expect_value(t,live_install(s,p),"")
    text,_=proposal_disk(host,path)
    testing.expect_value(t,text,both)
    testing.expect(t,st.live.held>0 && st.build_pending)
    live_activation_end(s,st,"")
    testing.expect(t,st.live.held==0 && !st.build_pending)
    proposal_write(host,path,"package game\n\na :: 99\nb :: 2\nc :: 3\n")
    if !testing.expect_value(t,proposal_submit(s,.Code,{change}),"") {return}
    p=&st.live.pending[0]
    testing.expect(t,strings.contains(live_rebase(s,st,p),"Conflicting"))
    testing.expect_value(t,string(p.files[0].data),theirs)
    text,_=proposal_disk(host,path)
    testing.expect(t,strings.contains(text,"a :: 99"))
    live_resolve(s,st,0,"conflict")
    change.before=proposal_hash(ours)
    testing.expect(t,strings.contains(proposal_submit(s,.Code,{change}),"base"))
    testing.expect_value(t,len(st.live.pending),0)
}

@(test)
a_task_finishes_only_in_its_own_live_session :: proc(t:^testing.T) {
    guest:=new(Proposal_End)
    defer free(guest)
    if !proposal_end_init(t,guest,"task-finishes",.Guest) {return}
    defer proposal_end_destroy(guest)
    s,c:=&guest.s,collab_of(&guest.s)
    c.client=88
    task:=&guest.ai.tasks[0]
    w:=Live_Work{client=88,role=.Guest,ready=true}
    task.work=&w
    defer {task.work=nil}
    method:=api.Method{name="finish"}
    for name in ([]string{"scene.write","scene.inspect","asset.import","play.start","build.check","build.test"}) {
        method.name=name
        call:=api.Call{method=&method,allocator=context.temp_allocator}
        testing.expect(t,!live_work_call(s,task,&call) && !call.failed,name)
    }
    method.name="finish"
    c.state.phase=.Ended
    c.pending=&Collab_Link{}
    defer {c.pending=nil}
    call:=api.Call{can_wait=true,method=&method,allocator=context.temp_allocator}
    testing.expect(t,live_work_call(s,task,&call) && call.waits && !call.failed)
    c.pending=nil
    c.state.phase=.Connecting
    call.waits=false
    testing.expect(t,live_work_call(s,task,&call) && call.waits && !call.failed)
    c.state.phase=.Joined
    c.client=89
    call.waits=false
    testing.expect(t,live_work_call(s,task,&call) && !call.waits && call.failed)
    c.client=88
    for name in ([]string{"collab.review","collab.propose","memory.save","kai.push","ai.task","engine.shutdown","asset.move","asset.delete","scene.open","panel.save","panel.restore","material.program.edit",
                          "material.program.create","names.create","names.rename","player.start"}) {
        method.name=name
        call.failed=false
        testing.expect(t,live_work_call(s,task,&call) && call.failed,name)
    }
}

@(test)
failed_activation_restores_only_the_code_it_installed :: proc(t:^testing.T) {
    host:=new(Proposal_End)
    defer free(host)
    if !proposal_end_init(t,host,"sync-rollback",.Host) {return}
    defer proposal_end_destroy(host)
    s,st:=&host.s,collab_state(&host.s)
    old:="package game\nA :: 1"
    candidate:="package game\nA :: 2"
    proposal_base(t,host,nil,"game/main.odin",old)
    proposal_write(host,"game/main.odin",old)
    changes:=[]Live_Change{
        {path="game/main.odin",before=proposal_hash(old),data=transmute([]u8)candidate},
        {path="game/extra.odin",data=transmute([]u8)string("package game")},
        {path="game/extra_test.odin",data=transmute([]u8)string("package game")},
    }
    if !testing.expect_value(t,proposal_submit(s,.Code,changes),"") {return}
    p:=&st.live.pending[0]
    proposal_checked(t,host,p)
    if !testing.expect_value(t,live_install(s,p),"") {return}
    testing.expect(t,st.build_pending && p.validation==.Loading)
    proposal_write(host,"game/extra.odin","other editor")
    live_activation_end(s,st,"Reload refused")
    main,read:=proposal_disk(host,"game/main.odin")
    extra,kept:=proposal_disk(host,"game/extra.odin")
    _,present:=proposal_disk(host,"game/extra_test.odin")
    testing.expect(t,read && main==old && kept && extra=="other editor" && !present)
    testing.expect(t,len(st.live.pending)==0 && !st.build_pending && st.live.held==0)
}

@(test)
only_personal_settings_vary_during_collaboration :: proc(t:^testing.T) {
    host:=new(Proposal_End)
    defer free(host)
    if !proposal_end_init(t,host,"live-structure",.Host) {return}
    defer proposal_end_destroy(host)
    s,st:=&host.s,collab_state(&host.s)
    for role in ([]Collab_Role{.Host,.Guest}) {
        st.role,st.role_in_repo=role,.Writer
        testing.expect(t,collab_edit_error(s)=="" && collab_can_open(s)==(role==.Host))
        testing.expect(t,!collab_can_configure(s))
        call:=api.Call{allocator=context.temp_allocator}
        api_project_set(s,&call)
        testing.expect(t,call.failed && call.error.message==COLLAB_FIXED_SETTINGS)
    }
    st.role=.None
    testing.expect(t,collab_can_configure(s))
    c:=collab_of(s)
    c.pending=&Collab_Link{}
    testing.expect(t,!collab_can_configure(s))
    c.pending=nil
}

// A Build's restart that a waiting API call holds back keeps the installed
// candidate. Once nothing asks for a restart, the failed load restores it.
@(test)
a_verified_change_survives_a_restart_held_by_the_api :: proc(t:^testing.T) {
    host:=new(Proposal_End)
    defer free(host)
    if !proposal_end_init(t,host,"deferred-restart",.Host) {return}
    defer proposal_end_destroy(host)
    s,st:=&host.s,collab_state(&host.s)
    state:=new(Api_State)
    defer free(state)
    host.api.state=state
    defer host.api.state=nil
    build:=Build_State{phase=.Built}
    s.build=&build
    defer s.build=nil
    old:="package game\nA :: 1"
    candidate:="package game\nA :: 2"
    path:="game/main.odin"
    proposal_base(t,host,nil,path,old)
    proposal_write(host,path,old)
    if !testing.expect_value(t,proposal_submit(s,.Code,{{path=path,before=proposal_hash(old),data=transmute([]u8)candidate}}),"") {return}
    p:=&st.live.pending[0]
    proposal_checked(t,host,p)
    if !testing.expect_value(t,live_install(s,p),"") {return}
    testing.expect(t,st.build_pending && p.validation==.Loading)
    state.waiting,state.restart=1,true
    testing.expect(t,.Restart not_in s.requests)
    live_validation_poll(s,st)
    text,read:=proposal_disk(host,path)
    testing.expectf(t,read && text==candidate && st.build_pending && len(st.live.pending)==1,
        "held restart: file %q, build_pending %v, pending %d",text,st.build_pending,len(st.live.pending))
    state.waiting,state.restart=0,false
    live_validation_poll(s,st)
    text,read=proposal_disk(host,path)
    testing.expectf(t,read && text==old && !st.build_pending && len(st.live.pending)==0,
        "no restart: file %q, build_pending %v, pending %d",text,st.build_pending,len(st.live.pending))
}

@(test)
a_disconnect_leaves_no_proposal_of_a_guest_waiting :: proc(t:^testing.T) {
    guest:=new(Proposal_End)
    defer free(guest)
    if !proposal_end_init(t,guest,"restart-outbox",.Guest) {return}
    defer proposal_end_destroy(guest)
    s,st:=&guest.s,collab_state(&guest.s)
    for reason in ([]wire.Disconnect_Reason{.Restart,.Timeout,.Closed}) {
        st.phase=.Joined
        st.live.sent_count=3
        st.live.sent[0]={id=1,state=.Accepted}
        st.live.sent[1]={id=2,state=.Rejected}
        st.live.sent[1].reason_length=copy(st.live.sent[1].reason[:],"no")
        st.live.sent[2]={id=3}
        collab_command(s,st,{kind=.Disconnected,reason=reason},0)
        x:=st.live.sent[:3]
        testing.expectf(t,st.phase==.Ended && x[0].state==.Accepted && x[1].state==.Rejected &&
            string(x[1].reason[:x[1].reason_length])=="no" && x[2].state==.Unknown,
            "%v: %v %v %v",reason,x[0].state,x[1].state,x[2].state)
        testing.expect_value(t,string(x[2].reason[:x[2].reason_length]),LIVE_UNCONFIRMED)
        delete(st.reason,runtime.heap_allocator())
        st.reason=""
    }
}

@(test)
a_build_restart_confirms_the_writer_and_keeps_queued_work :: proc(t:^testing.T) {
    host,guest:=new(Proposal_End),new(Proposal_End)
    defer {free(host);free(guest)}
    if !proposal_end_init(t,host,"resume-host",.Host) {return}
    defer proposal_end_destroy(host)
    if !proposal_end_init(t,guest,"resume-guest",.Guest) {return}
    defer proposal_end_destroy(guest)
    s:=&host.s
    hs,gs:=collab_state(s),collab_state(&guest.s)
    db,e:=store.open(base.test_folder(t,"resume-store"))
    if !testing.expect_value(t,e,store.Error.None) {return}
    s.store=db
    proposal_base(t,host,guest)
    k:Kai
    authorship:Kai_Authorship
    s.kai,s.kai_authorship=&k,&authorship
    defer {
        kai_close(s)
        delete(authorship.items)
        delete(authorship.waiting)
        store.close(&s.store)
    }
    if !testing.expect_value(t,kai_enable(s),"") {return}
    hs.host_key=k.key
    hs.port=7950
    writer:=vcs.identity_make()
    hs.peers[1].key=writer.key
    link:=Collab_Link{step=.Open,writes=true}
    hs.link=&link
    for path,i in ([]string{"game/main.odin","assets/rock.mesh","editor/tools.odin","game/local.odin"}) {
        sender:=s if i==3 else &guest.s
        change:=Live_Change{path=path,data=transmute([]u8)string("candidate")}
        if sender!=s && i!=1 {
            // Two devices sharing one physical test store need separate signing keys.
            w:=Live_Work{storage=&s.store,revision=hs.revision}
            w.changes=slice.clone_to_dynamic([]Live_Change{change},context.temp_allocator)
            if !testing.expect_value(t,live_draft_make(&w),"") {return}
            c,_:=vcs.commit_get(&s.store,w.draft.revision,context.temp_allocator)
            c.author=writer.key
            w.draft.revision,_=vcs.commit_put(&s.store,&c,&writer)
            if !testing.expect_value(t,live_submit(sender,.Code,{change},w.draft),"") {return}
        } else if !testing.expect_value(t,proposal_submit(sender,i==1?.Import:.Code,{change}),"") {return}
        if sender!=s {testing.expect_value(t,proposal_deliver(guest,host),1)}
    }
    hs.server_key,hs.repo={0=1},{0=2}
    if !testing.expect_value(t,len(hs.live.pending),4) {return}
    proposal_checked(t,host,&hs.live.pending[0])
    if !testing.expect_value(t,live_install(s,&hs.live.pending[0]),"") {return}
    build:=Build_State{phase=.Built,started_sources=code_fingerprint(s.project_root)}
    s.build=&build
    args:=make([dynamic]string,context.temp_allocator)
    if !testing.expect(t,live_reopen_pass(s,{"--built"},&args)) {return}
    r:Live_Reopen
    if !testing.expect(t,live_reopen_read(&r,args[1]) && r.proposals!={}) {return}
    c,read:=vcs.commit_get(&s.store,vcs.repo_working(&kai_workspace(s).repo),context.temp_allocator)
    testing.expect(t,read==.None && len(c.coauthors)==1 && c.coauthors[0]==hs.peers[1].key)
    live_activation_end(s,hs,"")
    // Simulate losing every queued datagram at process exit.
    peer:=&hs.peers[1]
    collab_peer_free(peer)
    live_proposals_free(&hs.live)
    if !testing.expect(t,live_reopen_restore(s,hs,r.proposals)) {return}
    if !testing.expect_value(t,len(hs.live.pending),3) {return}
    proposal_load(s)
    held:=0
    for &p,i in hs.live.pending {
        testing.expect(t,p.id==i+2 && p.local==(i==2) && p.validation==.Unchecked &&
            p.kind==(i==0?.Import:.Code) && string(p.files[0].data)=="candidate")
        held+=live_bytes(&p)
    }
    testing.expect(t,hs.live.held==held && hs.live.ids==4 && hs.live.sent_ids==1)
    peer^={used=true,joined=true,admitted=true,client=77,key={0=8},role=.Writer}
    live_reopen_confirm(hs,1)
    testing.expect_value(t,proposal_deliver(host,guest),0)
    peer.key,peer.joined=hs.live.pending[1].key,false
    ready:serial.Writer
    collab_begin(&ready,.Ready)
    serial.write_u64(&ready,peer.snapshot)
    collab_receive(s,hs,1,serial.writer_bytes(&ready),0)
    testing.expect(t,len(hs.live.accepted)==0 && peer.joined)
    testing.expect_value(t,proposal_deliver(host,guest),2)
    testing.expect(t,gs.live.sent[0].state==.Accepted && gs.live.sent[1].state==.Waiting &&
        gs.live.sent[2].state==.Waiting && live_author(hs,&hs.live.pending[1])==1)
}

@(test)
live_writers_send_private_code_through_the_hub :: proc(t:^testing.T) {
    a:=context.temp_allocator
    engine,_:=os.lookup_env("MIRAI_ROOT",a)
    paths:=build.engine_paths(engine,build.ENGINE_MODE_HERE,a)
    if !os.is_file(paths.stamp) {return}
    sv:hub.Server
    if !kai_server_open(t,&sv,"live-proposals") {return}
    defer hub.server_stop(&sv)
    host,guest:=new(Proposal_End),new(Proposal_End)
    defer {free(host);free(guest)}
    if !proposal_end_init(t,host,"draft-host",.Host) {return}
    defer proposal_end_destroy(host)
    if !proposal_end_init(t,guest,"draft-guest",.Guest) {return}
    defer proposal_end_destroy(guest)
    hs,gs:=collab_state(&host.s),collab_state(&guest.s)
    host.s.program,guest.s.program=paths.editor_program,paths.editor_program
    path:="game/main.odin"
    original:="package game\n\na :: 1\nb :: 2\nc :: 3\n"
    ours:="package game\n\na :: 1\nb :: 2\nc :: 30\n"
    proposal_base(t,host,nil,path,original,`package game
import "core:testing"
@(test)
merged_source :: proc(t:^testing.T) {testing.expect(t,a>1 && b==2)}
`)
    guest.s.store,_=store.open(base.test_folder(t,"live-proposal-writer"))
    admin,writer:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&admin,&host.s.store),vcs.Error.None) {return}
    defer remote.machine_close(&admin)
    if !testing.expect_value(t,remote.machine_open(&writer,&guest.s.store),vcs.Error.None) {return}
    defer remote.machine_close(&writer)
    testing.expect_value(t,remote.machine_profile_set(&admin,"Ana","PC"),vcs.Error.None)
    testing.expect_value(t,remote.machine_profile_set(&writer,"Ben","Desk"),vcs.Error.None)
    server:=kai_server_text(&sv)
    if !testing.expect_value(t,remote.machine_login(&admin,server,"ana","Ana","pc"),vcs.Error.None) {return}
    team,oe:=remote.machine_team_create(&admin,"studio","studio")
    if !testing.expect_value(t,oe,vcs.Error.None) {return}
    repo:=vcs.random_id(vcs.Repo_Id)
    se,ge:remote.Session
    if !testing.expect_value(t,remote.machine_connect(&admin,&se),vcs.Error.None) {return}
    defer remote.session_close(&se)
    if !testing.expect_value(t,remote.repo_create(&se,{owner=authority.team_owner(team),id=repo,name="game"}),vcs.Error.None) {return}
    secret,ie:=remote.invite_make(&se,{.Team,([16]u8)(team)},.Writer,3600)
    if !testing.expect_value(t,ie,vcs.Error.None) {return}
    _,je:=remote.machine_invite_redeem(&writer,server,secret,"ben","Ben","desk")
    if !testing.expect_value(t,je,vcs.Error.None) {return}
    if !testing.expect_value(t,remote.machine_connect(&writer,&ge),vcs.Error.None) {return}
    defer remote.session_close(&ge)
    rev:=hs.revision
    if !testing.expect_value(t,remote.push_head(&se,&host.s.store,repo,rev,nil),vcs.Error.None) {return}
    if !testing.expect_value(t,remote.pull_graph(&ge,&guest.s.store,repo,rev,nil),vcs.Error.None) {return}
    parent,_:=vcs.commit_get(&host.s.store,rev,a)
    files:=make([dynamic]vcs.File,a)
    testing.expect_value(t,vcs.tree_files(&host.s.store,parent.tree,&files,a),vcs.Error.None)
    for f in files {
        if strings.has_prefix(f.path,"assets/") {continue}
        if !testing.expect_value(t,remote.fetch_objects(&ge,&guest.s.store,repo,{f.address},rev),vcs.Error.None) {return}
    }
    hs.server_key,gs.server_key,hs.repo,gs.repo,gs.revision=sv.identity.key,sv.identity.key,repo,repo,rev
    hs.peers[1].key=writer.identity.key
    join :: proc(w:^Live_Work) {
        thread.join(w.thread)
        thread.destroy(w.thread)
        w.thread=nil
    }
    state:=new(Api_State)
    defer free(state)
    if !testing.expect_value(t,api.server_init(&state.server,{port=0,max_methods=32,max_connections=1,
        max_request=64<<10,max_response=256<<10,scratch=512<<10}),api.Init_Error.None) {return}
    defer api.server_destroy(&state.server)
    collab_api_register(&guest.s,state)
    if !testing.expectf(t,state.refused==0,"%s",state.refusal) {return}
    for value,i in ([]int{10,20}) {
        proposal_write(host,path,ours)
        theirs:=fmt.tprintf("package game\n\na :: %d\nb :: 2\nc :: 3\n",value)
        if i==0 {
            task:=&guest.ai.tasks[0]
            guest.ai.task_count=1
            worker:=&guest.ai.workers[0]
            task.id,worker.task=1,1
            if !testing.expect(t,live_stage_open(&worker.scratch,"","live-writer-*")) {return}
            defer live_stage_close(&worker.scratch)
            defer ai_code_free(&guest.ai)
            if !testing.expect_value(t,ai_code_begin(&guest.s,&guest.ai,task),"") {return}
            w:=task.work
            method:=api.method_find(&state.server,"agent.workspace")
            result:Api_Agent_Workspace
            call:=api.Call{server=&state.server,method=method,result=&result,allocator=a,can_wait=true}
            if !testing.expect(t,live_work_call(&guest.s,task,&call) && call.waits) {return}
            join(w)
            if !testing.expect_value(t,w.problem,"") {return}
            if !testing.expect(t,live_work_call(&guest.s,task,&call) && result.folder!="") {return}
            testing.expect(t,strings.has_prefix(result.folder,worker.scratch.folder))
            testing.expect(t,!os.exists(project.path(result.folder,"assets",allocator=a)))
            testing.expect_value(t,os.write_entire_file(project.path(result.folder,path,allocator=a),theirs),nil)
            if !testing.expect(t,live_work_start(w,.Finish)) {return}
            join(w)
            if !testing.expect_value(t,w.problem,"") {return}
            task.state,task.finish_called=.Done,true
            testing.expect(t,ai_code_end(&guest.s,&guest.ai,task))
        } else {
            proposal_write(guest,path,theirs)
            params:Api_Collab_Propose
            base.text_set(params.folder[:],guest.root)
            vcs.hex_text(rev[:],params.revision[:])
            base.text_set(params.paths[0][:],path)
            method:=api.method_find(&state.server,"collab.propose")
            result:Api_Collab_Proposals
            call:=api.Call{server=&state.server,method=method,params=&params,result=&result,allocator=a,can_wait=true}
            api_collab_propose(&guest.s,&call)
            if !testing.expectf(t,call.waits,"%s",call.error.message) {return}
            join(gs.live.proposing)
            api_collab_propose(&guest.s,&call)
            if !testing.expectf(t,!call.failed,"%s",call.error.message) {return}
        }
        if !testing.expect_value(t,proposal_deliver(guest,host),1) {return}
        if !testing.expect_value(t,len(hs.live.pending),1) {return}
        p:=&hs.live.pending[0]
        ref:=live_ref(p.draft.revision)
        draft,err:=remote.ephemeral_get(&se,repo,ref)
        if !testing.expect(t,err==.None && draft.author==writer.identity.key && len(p.message)==LIVE_DRAFT_BYTES) {return}
        invalid:=slice.clone(p.message,a)
        invalid[len(invalid)-1]~=1
        _,why:=live_parse(&host.s,invalid)
        testing.expect(t,why!="")
        testing.expect(t,live_hold(&host.s,hs,1,p.their,invalid[:len(invalid)-1])!="")
        wrong:=Live_Work{storage=&host.s.store,server_key=sv.identity.key,repo=repo,draft=p.draft,author=admin.identity.key}
        testing.expect_value(t,live_draft_read(&wrong),"Invalid Kai draft")
        if !testing.expect_value(t,live_validate(&host.s,hs,p),"") {return}
        join(p.work)
        if !testing.expect_value(t,p.work.problem,"") {return}
        if !testing.expect(t,live_take_diff(hs,p,p.work)) {return}
        live_work_destroy(p.work)
        p.work=nil
        if !testing.expect_value(t,live_validate(&host.s,hs,p),"") {return}
        join(p.work)
        if !testing.expect_value(t,p.work.problem,"") {return}
        testing.expect(t,!os.exists(project.path(p.work.stage.folder,"assets",allocator=a)))
        p.checked,p.validation=p.work.checked,.Passed
        if !testing.expect_value(t,live_install(&host.s,p),"") {return}
        text,_:=proposal_disk(host,path)
        testing.expect_value(t,text,fmt.tprintf("package game\n\na :: %d\nb :: 2\nc :: 30\n",value))
        live_activation_end(&host.s,hs,"")
        testing.expect_value(t,proposal_deliver(host,guest),1)
        for w in gs.live.dropping {if w!=nil {join(w)}}
        live_drafts_poll(&gs.live)
        _,gone:=remote.ephemeral_get(&se,repo,ref)
        testing.expect_value(t,gone,vcs.Error.Missing)
    }
}
