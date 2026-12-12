package editor

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:editor/history"
import vcs "mirai:kai"
import "mirai:std/base"
import "mirai:store"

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
    delete(e.s.assets_root)
    prefab_fixture_destroy(&e.f)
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

// A guest's code and import reach the host as proposals and nothing is
// written until the host accepts: accepted code lands on disk and is not
// built, an import goes through the assets, and the guest hears each answer.
// A file that changed since the author saw it, a folder that is a link, an
// author that left or a reader are refused.
@(test)
a_guests_proposals_are_written_only_once_the_host_accepts_them :: proc(t:^testing.T) {
    host,guest:=new(Proposal_End),new(Proposal_End)
    defer {free(host);free(guest)}
    ok:=proposal_end_init(t,host,"proposals-host",.Host) && proposal_end_init(t,guest,"proposals-guest",.Guest)
    defer {proposal_end_destroy(guest);proposal_end_destroy(host)}
    if !ok {return}
    hs,gs:=collab_state(&host.s),collab_state(&guest.s)
    proposal_write(host,"game/main.odin","old\nsame\n")

    code:=[]Live_Change{
        {path="game/main.odin",before=proposal_hash("old\nsame\n"),data=transmute([]u8)string("new\nsame\n")},
        {path="game/extra.odin",data=transmute([]u8)string("extra\n")},
    }
    testing.expect_value(t,live_submit(&guest.s,.Code,code),"")
    testing.expect_value(t,proposal_deliver(guest,host),1)
    if !testing.expect_value(t,len(hs.live.pending),1) {return}
    p:=&hs.live.pending[0]
    testing.expect_value(t,p.kind,Live_Kind.Code)
    testing.expect_value(t,p.key,vcs.Key{0=9})
    text,_:=proposal_disk(host,"game/main.odin")
    testing.expect_value(t,text,"old\nsame\n")
    _,here:=proposal_disk(host,"game/extra.odin")
    testing.expect(t,!here,"nothing is written before the host accepts")
    testing.expect_value(t,live_diff(transmute([]u8)string("old\nsame\n"),p.files[0].data,context.temp_allocator),"-old\n+new\n same\n")
    testing.expect_value(t,live_review(&host.s,p.id,.Accept),"")
    text,_=proposal_disk(host,"game/main.odin")
    testing.expect_value(t,text,"new\nsame\n")
    text,_=proposal_disk(host,"game/extra.odin")
    testing.expect_value(t,text,"extra\n")
    testing.expect(t,hs.build_pending)
    testing.expect(t,strings.contains(string(host.s.toast[:host.s.toast_length]),"Build compiles them"))
    testing.expect_value(t,len(hs.live.pending),0)
    testing.expect_value(t,hs.live.held,0)
    testing.expect_value(t,proposal_deliver(host,guest),1)
    testing.expect_value(t,gs.live.sent[0].state,Live_State.Accepted)

    // An import goes through the files of the assets.
    material:=[]Live_Change{{path="assets/rock.mat",data=transmute([]u8)string("material")}}
    testing.expect_value(t,live_submit(&guest.s,.Import,material),"")
    proposal_deliver(guest,host)
    if !testing.expect_value(t,len(hs.live.pending),1) {return}
    testing.expect_value(t,live_review(&host.s,hs.live.pending[0].id,.Accept),"")
    r:=files_registry(&host.s)
    data,present,_:=history.file_contents(r,asset.registry_file_path(r,"rock.mat",context.temp_allocator),context.temp_allocator)
    testing.expect(t,present && string(data)=="material")

    // What the author did not see is never overwritten; a rejection tells them why.
    stale:=[]Live_Change{{path="game/main.odin",before=proposal_hash("old\nsame\n"),data=transmute([]u8)string("mine\n")}}
    testing.expect_value(t,live_submit(&guest.s,.Code,stale),"")
    proposal_deliver(guest,host)
    if !testing.expect_value(t,len(hs.live.pending),1) {return}
    id:=hs.live.pending[0].id
    testing.expect(t,strings.contains(live_review(&host.s,id,.Accept),"changed since"))
    text,_=proposal_disk(host,"game/main.odin")
    testing.expect_value(t,text,"new\nsame\n")
    testing.expect_value(t,len(hs.live.pending),1)
    testing.expect_value(t,live_review(&host.s,id,.Reject,"merge first"),"")
    proposal_deliver(host,guest)
    last:=&gs.live.sent[gs.live.sent_count-1]
    testing.expect_value(t,last.state,Live_State.Rejected)
    testing.expect_value(t,string(last.reason[:last.reason_length]),"merge first")

    // A new file must not be there yet.
    taken:=[]Live_Change{{path="game/extra.odin",data=transmute([]u8)string("again\n")}}
    testing.expect_value(t,live_submit(&guest.s,.Code,taken),"")
    proposal_deliver(guest,host)
    testing.expect(t,strings.contains(live_review(&host.s,hs.live.pending[0].id,.Accept),"created since"))
    live_review(&host.s,hs.live.pending[0].id,.Reject)

    // A folder on the way that is a link is never followed.
    outside:=base.test_folder(t,"proposals-outside")
    if os.symlink(outside,fmt.tprintf("%s/game/link",host.root))==nil {
        linked:=[]Live_Change{{path="game/link/evil.odin",data=transmute([]u8)string("evil\n")}}
        testing.expect_value(t,live_submit(&guest.s,.Code,linked),"")
        proposal_deliver(guest,host)
        testing.expect(t,strings.contains(live_review(&host.s,hs.live.pending[0].id,.Accept),"link"))
        testing.expect(t,!os.exists(fmt.tprintf("%s/evil.odin",outside)))
        live_review(&host.s,hs.live.pending[0].id,.Reject)
    }

    // An author that left cannot be accepted; one that only reads proposes nothing.
    testing.expect_value(t,live_submit(&guest.s,.Code,taken[:0]),fmt.tprintf("a proposal holds 1 to %d files",LIVE_CHANGES))
    later:=[]Live_Change{{path="game/later.odin",data=transmute([]u8)string("later\n")}}
    testing.expect_value(t,live_submit(&guest.s,.Code,later),"")
    proposal_deliver(guest,host)
    hs.peers[1].client=78
    testing.expect(t,strings.contains(live_review(&host.s,hs.live.pending[0].id,.Accept),"no longer in the session"))
    hs.peers[1].client=77
    live_review(&host.s,hs.live.pending[0].id,.Reject)
    proposal_deliver(host,guest)
    hs.peers[1].role=.Reader
    testing.expect_value(t,live_submit(&guest.s,.Code,later),"")
    proposal_deliver(guest,host)
    testing.expect_value(t,len(hs.live.pending),0)
    proposal_deliver(host,guest)
    last=&gs.live.sent[gs.live.sent_count-1]
    testing.expect_value(t,string(last.reason[:last.reason_length]),"you only read this repository")
    gs.role_in_repo=.Reader
    testing.expect(t,live_submit(&guest.s,.Code,later)!="")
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
    changes:=[]Live_Change{
        {path="game/a.odin",data=transmute([]u8)string("a\n")},
        {path="game/b.odin",data=transmute([]u8)string("b\n")},
    }
    testing.expect_value(t,live_submit(&guest.s,.Code,changes),"")
    message:=slice_clone(gs.peers[0].out[0])
    defer delete(message)
    for cut in 0..<len(message) {
        collab_receive(&host.s,hs,1,message[:cut],0)
        testing.expectf(t,len(hs.live.pending)==0,"cut at %d",cut)
    }
    forged:=slice_clone(message)
    defer delete(forged)
    forged[6]=0xff // the count of files
    collab_receive(&host.s,hs,1,forged,0)
    testing.expect_value(t,len(hs.live.pending),0)
    forged[6]=2
    forged[5]=9 // the kind
    collab_receive(&host.s,hs,1,forged,0)
    testing.expect_value(t,len(hs.live.pending),0)
    collab_receive(&host.s,hs,1,message,0)
    testing.expect_value(t,len(hs.live.pending),1)
    collab_receive(&host.s,hs,1,message,0)
    testing.expect_value(t,len(hs.live.pending),1)
    testing.expect_value(t,live_submit(&guest.s,.Code,[]Live_Change{changes[0],changes[0]}),"game/a.odin is twice in the proposal")
}

@(test)
guest_agent_edits_reach_host_review_before_the_build :: proc(t:^testing.T) {
    host,guest:=new(Proposal_End),new(Proposal_End)
    defer {free(host);free(guest)}
    ok:=proposal_end_init(t,host,"agent-review-host",.Host) && proposal_end_init(t,guest,"agent-review-guest",.Guest)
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
    if !testing.expect_value(t,ai_code_begin(&guest.s,m,task),"") {return}
    file:=fmt.tprintf("%s/%s",ai_task_folder(&guest.s,task),path)
    if !testing.expect(t,os.write_entire_file(file,transmute([]u8)after)==nil) {return}
    testing.expect(t,ai_code_end(&guest.s,m,task))
    if !testing.expect_value(t,proposal_deliver(guest,host),1) {return}
    hs:=collab_state(&host.s)
    if !testing.expect_value(t,len(hs.live.pending),1) {return}
    text,_:=proposal_disk(host,path)
    testing.expect(t,text==before && !hs.build_pending)
    testing.expect_value(t,live_review(&host.s,hs.live.pending[0].id,.Accept),"")
    text,_=proposal_disk(host,path)
    testing.expect(t,text==after && hs.build_pending)
    text,_=proposal_disk(guest,path)
    testing.expect_value(t,text,before)
}
