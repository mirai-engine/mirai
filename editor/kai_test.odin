package editor

import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:asset"
import ka "mirai:cook/kai"
import "mirai:core"
import "mirai:editor/api"
import vcs "mirai:kai"
import "mirai:kai/hub"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"
import "mirai:ui"

@(private="file") Kai_Transform :: struct {position:[3]f32,rotation:quaternion128,scale:[3]f32}
@(private="file") Kai_Light :: struct {color:[3]f32,intensity:f32,range:f32}
@(private="file") KAI_ROOT :: base.Entity_Id(0x10)
@(private="file") KAI_LAMP :: base.Entity_Id(0x20)

// An editor on a project with a store and the storages of Kai.
@(private="file")
Kai_Fixture :: struct {
    using f:Prefab_Fixture,
    kai:Kai,
    authorship:Kai_Authorship,
}

@(private,deferred_out=kai_fixture_destroy)
kai_fixture :: proc(t:^testing.T,name:string) -> ^Kai_Fixture {
    k:=new(Kai_Fixture)
    if !prefab_fixture_init(t,&k.f,name) {free(k);return nil}
    k.s.project_root,k.s.has_project=k.root,true
    opened,error:=store.open(base.test_folder(t,fmt.tprintf("%s-store",name)))
    if !testing.expect_value(t,error,store.Error.None) {prefab_fixture_destroy(&k.f);free(k);return nil}
    k.s.store=opened
    k.s.kai,k.s.kai_authorship=&k.kai,&k.authorship
    return k
}

@(private="file")
kai_fixture_destroy :: proc(k:^Kai_Fixture) {
    if k==nil {return}
    kai_close(&k.s)
    delete(k.authorship.items)
    delete(k.authorship.waiting)
    store.close(&k.s.store)
    prefab_fixture_destroy(&k.f)
    free(k)
}

// The scene with a lamp at x and of intensity.
@(private="file")
kai_scene :: proc(t:^testing.T,types:^asset.Types,x,intensity:f32) -> []u8 {
    scene:asset.Scene
    testing.expect_value(t,asset.scene_init(&scene,types,{0x61,0x62}),asset.Error.None)
    defer asset.scene_destroy(&scene)
    asset.scene_entity_add(&scene,KAI_ROOT,0,"Root")
    asset.scene_entity_add(&scene,KAI_LAMP,KAI_ROOT,"Lamp")
    root:=Kai_Transform{rotation=1,scale={1,1,1}}
    asset.scene_set(&scene,KAI_ROOT,"Transform",&root)
    lamp:=Kai_Transform{position={x,0,0},rotation=1,scale={1,1,1}}
    asset.scene_set(&scene,KAI_LAMP,"Transform",&lamp)
    light:=Kai_Light{{1,1,1},intensity,10}
    asset.scene_set(&scene,KAI_LAMP,"Light",&light)
    bytes,e:=asset.scene_bytes(&scene,context.temp_allocator)
    testing.expect_value(t,e,asset.Error.None)
    return bytes
}

// The lamp of the scene file: where it is and how bright.
@(private="file")
kai_lamp :: proc(t:^testing.T,types:^asset.Types,file:string) -> (x,intensity:f32) {
    bytes,read_error:=os.read_entire_file(file,context.temp_allocator)
    if !testing.expect(t,read_error==nil,"the scene is there") {return}
    scene:asset.Scene
    if !testing.expect_value(t,asset.scene_read(&scene,types,bytes),asset.Error.None) {return}
    defer asset.scene_destroy(&scene)
    transform,_:=asset.scene_get(&scene,KAI_LAMP,"Transform",Kai_Transform)
    light,_:=asset.scene_get(&scene,KAI_LAMP,"Light",Kai_Light)
    return transform.position.x,light.intensity
}

@(private="file")
kai_write :: proc(t:^testing.T,s:^Session,file:string,bytes:[]u8) {
    testing.expect(t,os.write_entire_file(file,bytes)==nil)
    kai_touched(s,file)
    testing.expect_value(t,kai_snapshot(s),"")
}

// The editor snapshots what it wrote, shows what a commit did, starts commits
// on others whose trees merge, leaves what does not merge as a conflict that
// blocks nothing and resolves it field by field; undo takes the resolution
// back and undoing the undo redoes it.
@(test)
editor_kai_snapshot_diff_conflict_and_undo :: proc(t:^testing.T) {
    k:=kai_fixture(t,"kai-editor");if k==nil {return}
    s:=&k.s
    types:=&k.assets.types
    file:=fmt.tprintf("%s/level.scene",k.root)
    testing.expect(t,os.write_entire_file(file,kai_scene(t,types,0,3))==nil)

    // A run that ends after a count of frames records no history.
    s.frames=1
    kai_open(s)
    testing.expect(t,kai_workspace(s)==nil && !ka.project_exists(k.root),"a bounded run makes no workspace")
    s.frames=0

    // The project becomes a workspace: its files are the first commit.
    testing.expect_value(t,kai_enable(s),"")
    w:=kai_workspace(s)
    if !testing.expectf(t,w!=nil,"the workspace opens: %v",s.kai.error) {return}
    testing.expect(t,ka.project_exists(k.root))
    origin:=vcs.repo_working(&w.repo)
    _,said:=kai_describe(s,"@","origin")
    testing.expect_value(t,said,"")
    origin=vcs.repo_working(&w.repo)

    // Ours: the lamp moves. The commit shows the scene changed.
    testing.expect_value(t,kai_stand(s,nil,""),"")
    kai_write(t,s,file,kai_scene(t,types,5,3))
    v:=&s.kai.state.view
    testing.expectf(t,len(v.files)==1 && v.files[0].path=="level.scene" && v.files[0].mark=='M',"%v",v.files)
    // What the working commit changed is read once: another read of the tab, as the watch moving asks, keeps it.
    st:=s.kai.state
    testing.expect(t,st.changed_of==vcs.repo_working(&w.repo))
    read_before:=raw_data(st.changed)
    kai_read(s)
    testing.expect(t,raw_data(st.changed)==read_before && len(v.files)==1,"the same commit is not read again")
    _,said=kai_describe(s,"@","move the lamp")
    testing.expect_value(t,said,"")
    ours:=vcs.repo_working(&w.repo)

    // What the commit did to the scene: the lamp's transform changed, by field.
    moved:=Api_Kai_Diff_Params{file="level.scene"}
    call,logged:=kai_call(s,api_kai_diff,&moved,Api_Kai_Diff)
    if !testing.expectf(t,!call.failed,"%s",call.error.message) {return}
    lamp_row:=false
    for row in logged.detail.rows {lamp_row||=row.mark=="~" && row.entity==u64(KAI_LAMP) && row.name=="Lamp" && strings.contains(row.text,"Transform")}
    testing.expectf(t,logged.detail.kind=="asset" && logged.detail.status=="M" && lamp_row,"%v",logged.detail)
    testing.expectf(t,len(logged.files)==1 && logged.files[0].path=="level.scene" && logged.files[0].change=="M","kai.diff lists what the commit changed: %v",logged.files)

    // Theirs, on the origin: the files go back to it; the lamp moves elsewhere and brightens.
    parents:=[1]vcs.Revision{origin}
    testing.expect_value(t,kai_stand(s,parents[:],"brighten"),"")
    x,intensity:=kai_lamp(t,types,file)
    testing.expect(t,x==0 && intensity==3,"a new commit on the origin writes its files")
    kai_write(t,s,file,kai_scene(t,types,9,7))
    theirs:=vcs.repo_working(&w.repo)

    // Both: the light merges, the move is a conflict the file holds with ours.
    both:=[2]vcs.Revision{ours,theirs}
    testing.expect_value(t,kai_stand(s,both[:],"merge"),"")
    testing.expect_value(t,len(w.state.conflicts),1)
    _,blocked:=collab_revision(s)
    testing.expect_value(t,blocked,Collab_Error.Conflicts)
    testing.expectf(t,len(v.files)>0 && v.files[0].mark=='C',"the commit shows the conflict: %v",v.files)
    x,intensity=kai_lamp(t,types,file)
    testing.expect(t,x==5 && intensity==7,"the conflict is written with ours, and what merged")
    kai_unfold(s,"level.scene")
    if !testing.expectf(t,len(v.fields)==1 && v.fields[0].kind==.Value && strings.contains(v.fields[0].path,"Transform"),"%v",v.fields) {return}

    // Theirs for the move: written, recorded, no conflict left.
    picked:=[1]string{strings.clone(v.fields[0].path,context.temp_allocator)}
    // A field that is none of its conflicts is refused, and the refusal names them.
    call,_=kai_call(s,api_kai_resolve,&Api_Kai_Resolve_Params{file="level.scene",theirs={"entities[0].nope"}},Api_Kai_Conflicts)
    testing.expectf(t,call.failed && call.error.code==api.INVALID_PARAMS && strings.contains(call.error.message,picked[0]) && len(w.state.conflicts)==1,"%s",call.error.message)
    _,resolved,_:=kai_resolve(s,{file="level.scene",fields=true,theirs=picked[:]})
    testing.expect_value(t,resolved,"")
    testing.expect_value(t,len(w.state.conflicts),0)
    shared,ready:=collab_revision(s)
    testing.expect(t,ready==.None && shared==vcs.repo_working(&w.repo))
    x,intensity=kai_lamp(t,types,file)
    testing.expect(t,x==9 && intensity==7,"theirs for the move, the light as merged")
    totals,_:=vcs.tree_totals(w.repo.s,s.kai.state.project.workspace.state.tree)
    testing.expect_value(t,totals.conflicts,0)

    // Undo takes the resolution back, and redo does it again.
    _,message:=kai_undo(s,1,"")
    testing.expect_value(t,message,"")
    testing.expect_value(t,len(w.state.conflicts),1)
    x,_=kai_lamp(t,types,file)
    testing.expect_value(t,x,5)
    testing.expect(t,v.redo,"an undo stands that a redo takes back")
    _,message=kai_undo(s,1,"",true)
    testing.expect_value(t,message,"")
    testing.expect_value(t,len(w.state.conflicts),0)
    x,_=kai_lamp(t,types,file)
    testing.expect_value(t,x,9)

    // A text by its lines with their numbers, a binary or oversized file by
    // its sizes, a huge diff cut with its count.
    notes:=fmt.tprintf("%s/notes.txt",k.root)
    kai_write(t,s,notes,transmute([]u8)string("one\ntwo\nthree\n"))
    testing.expect_value(t,kai_stand(s,nil,""),"")
    kai_write(t,s,notes,transmute([]u8)string("one\n2\nthree\nfour\n"))
    kai_write(t,s,fmt.tprintf("%s/blob.bin",k.root),[]u8{0,1,2,0})
    kai_write(t,s,fmt.tprintf("%s/huge.txt",k.root),transmute([]u8)strings.repeat("line\n",ka.DETAIL_ROWS+500,context.temp_allocator))
    kai_write(t,s,fmt.tprintf("%s/large.txt",k.root),make([]u8,ka.DETAIL_BYTES+1,context.temp_allocator))
    detail :: proc(s:^Session,file:string) -> Api_Kai_Detail {
        p:=Api_Kai_Diff_Params{file=file,commit="@"}
        _,r:=kai_call(s,api_kai_diff,&p,Api_Kai_Diff)
        return r.detail
    }
    lines:=detail(s,"notes.txt")
    marks:=make([dynamic]string,context.temp_allocator)
    for row in lines.rows {append(&marks,fmt.tprintf("%s%d/%d %s",row.mark,row.old,row.new,row.text))}
    testing.expectf(t,lines.kind=="text" && lines.added==2 && lines.removed==1 && strings.join(marks[:],"|",context.temp_allocator)==" 1/1 one|-2/0 two|+0/2 2| 3/3 three|+0/4 four","%v",marks[:])
    binary:=detail(s,"blob.bin")
    testing.expectf(t,binary.kind=="binary" && binary.status=="A" && binary.before==0 && binary.after==4 && len(binary.rows)==0,"%v",binary)
    large:=detail(s,"large.txt")
    testing.expectf(t,large.kind=="oversized" && large.after==ka.DETAIL_BYTES+1 && len(large.rows)==0,"%v",large)
    huge:=detail(s,"huge.txt")
    testing.expectf(t,len(huge.rows)==ka.DETAIL_ROWS && huge.cut==500 && huge.added==ka.DETAIL_ROWS+500,"%d rows, %d cut",len(huge.rows),huge.cut)
    wrong:=[?]Api_Kai_Diff_Params{{commit="zzzzzz"},{file="nowhere.txt"}}
    for &p in wrong {
        call,_=kai_call(s,api_kai_diff,&p,Api_Kai_Diff)
        testing.expectf(t,call.failed && call.error.code==api.INVALID_PARAMS,"%v %s",p,call.error.message)
    }
}

// A call its method refused for its params.
@(private="file")
kai_refused :: proc(t:^testing.T,what:string,call:api.Call,_:rawptr,loc:=#caller_location) {
    testing.expectf(t,call.failed && call.error.code==api.INVALID_PARAMS,"%s: %s",what,call.error.message,loc=loc)
}

// Stands the working copy on a new commit over parents, or over itself.
@(private="file")
kai_stand :: proc(s:^Session,parents:[]vcs.Revision,description:string) -> string {
    w,message:=kai_prepare(s)
    if w==nil {return message}
    changed:=make([dynamic]string,context.temp_allocator)
    _,e:=ka.working_new(w,parents,description,&changed)
    return kai_finish(s,e,changed[:])
}

@(private="file")
kai_call :: proc(s:^Session,run:proc(s:^Session,call:^api.Call),params:^$P,$R:typeid) -> (call:api.Call,result:^R) {
    call,result=kai_call_new(new(api.Server,context.temp_allocator),params,R)
    // A method that asks the team's server waits for its request, and is called again as the server does.
    for {
        run(s,&call)
        if !call.waits {return}
        call.waits,call.retry=false,true
        kai_request_wait(s)
        if t:=s.kai.team;t!=nil && call.kept!=0 && t.job.ticket==call.kept {
            kai_job_end(&t.job)
            kai_poll(s)
        }
    }
}

// A call of a request alone in its body, before its handler runs.
@(private="file")
kai_call_new :: proc(server:^api.Server,params:^$P,$R:typeid) -> (call:api.Call,result:^R) {
    method:=new(api.Method,context.temp_allocator)
    method^={params_id=P,result_id=R}
    result=new(R,context.temp_allocator)
    return {server=server,method=method,params=params,result=result,allocator=context.temp_allocator,can_wait=true},result
}

// Waits for the request that runs and takes it, as the frames do.
@(private)
kai_request_wait :: proc(s:^Session) {
    if s.kai==nil || s.kai.team==nil {return}
    kai_request_end(&s.kai.team.request)
    kai_team_poll(s)
}

// The paths a commit changed, in order, space-separated.
@(private="file")
kai_paths :: proc(w:^vcs.Workspace,revision:vcs.Revision) -> string {
    diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
    ka.diff(w,revision,&diffs)
    names:=make([dynamic]string,context.temp_allocator)
    for d in diffs {append(&names,d.path)}
    return strings.join(names[:]," ",context.temp_allocator)
}

// kai.commit with split closes a commit with the files named and leaves the rest in the
// working copy; Commit does the same with the files checked in CHANGES, kept
// by path while the list changes under them, and with every file checked
// closes the whole working commit; in no team it says the commit stays here.
@(test)
editor_kai_commit_takes_only_the_checked_files :: proc(t:^testing.T) {
    k:=kai_fixture(t,"kai-editor-split");if k==nil {return}
    s:=&k.s
    for name in ([]string{"a.txt","b.txt","c.txt"}) {
        testing.expect(t,os.write_entire_file(fmt.tprintf("%s/%s",k.root,name),transmute([]u8)string("one"))==nil)
    }
    testing.expect_value(t,kai_enable(s),"")
    w:=kai_workspace(s)
    if !testing.expectf(t,w!=nil,"the workspace opens: %v",s.kai.error) {return}
    st:=s.kai.state
    testing.expect_value(t,kai_stand(s,nil,""),"")
    for name in ([]string{"a.txt","b.txt","c.txt"}) {kai_write(t,s,fmt.tprintf("%s/%s",k.root,name),transmute([]u8)string("two"))}

    // kai.commit with split: a.txt closes, b.txt and c.txt stay in the working copy.
    params:=Api_Kai_Commit_Params{split="@",files={"a.txt"},description="a only"}
    call,split:=kai_call(s,api_kai_commit,&params,Api_Kai_Committed)
    if !testing.expectf(t,!call.failed,"%s",call.error.message) {return}
    working:=vcs.repo_working(&w.repo)
    c,_:=vcs.commit_get(w.repo.s,working,context.temp_allocator)
    closed,_:=vcs.commit_get(w.repo.s,c.parents[0],context.temp_allocator)
    testing.expect(t,split.second==ka.commit_text(c.id) && split.commit==ka.commit_text(closed.id) && closed.description=="a only")
    testing.expect_value(t,kai_paths(w,c.parents[0]),"a.txt")
    testing.expect_value(t,kai_paths(w,working),"b.txt c.txt")
    wrong:=Api_Kai_Commit_Params{split="@",files={"zzz.txt"}}
    call,_=kai_call(s,api_kai_commit,&wrong,Api_Kai_Committed)
    testing.expectf(t,call.failed && call.error.code==api.INVALID_PARAMS && strings.contains(call.error.message,"zzz.txt"),"%s",call.error.message)

    // c.txt unchecked; a snapshot then lists 0.txt first, and d.txt is only on disk.
    kai_check(st,"c.txt",false)
    kai_write(t,s,fmt.tprintf("%s/0.txt",k.root),transmute([]u8)string("new"))
    v:=&st.view
    testing.expectf(t,len(v.files)==3 && v.files[0].path=="0.txt" && v.files[2].path=="c.txt","%v",v.files)
    testing.expect(t,kai_checked(st,"0.txt") && kai_checked(st,"b.txt") && !kai_checked(st,"c.txt"),"checks stay with their files")
    d:=fmt.tprintf("%s/d.txt",k.root)
    testing.expect(t,os.write_entire_file(d,transmute([]u8)string("disk"))==nil)
    kai_touched(s,d)
    said,ok:=kai_commit_checked(s,"b and new")
    testing.expectf(t,ok && strings.contains(said,"on this machine: the project has not been pushed yet"),"%s",said)
    working=vcs.repo_working(&w.repo)
    c,_=vcs.commit_get(w.repo.s,working,context.temp_allocator)
    closed,_=vcs.commit_get(w.repo.s,c.parents[0],context.temp_allocator)
    testing.expect_value(t,closed.description,"b and new")
    testing.expect_value(t,kai_paths(w,c.parents[0]),"0.txt b.txt d.txt")
    testing.expect_value(t,kai_paths(w,working),"c.txt")
    testing.expect(t,kai_checked(st,"c.txt"),"after Commit every file is checked again")

    // Every file checked: the text typed names the commit that closes, the new
    // one is empty and has none, and one undo takes both back.
    said,ok=kai_commit_checked(s,"c alone")
    testing.expectf(t,ok,"%s",said)
    after:=vcs.repo_working(&w.repo)
    c,_=vcs.commit_get(w.repo.s,after,context.temp_allocator)
    closed,_=vcs.commit_get(w.repo.s,c.parents[0],context.temp_allocator)
    testing.expect(t,c.description=="" && closed.description=="c alone","the description goes to the commit that closes")
    testing.expect(t,kai_paths(w,after)=="" && kai_paths(w,c.parents[0])=="c.txt")
    // A commit with no file and no description, and none typed: nothing closes.
    said,ok=kai_commit_checked(s,"")
    testing.expectf(t,!ok && strings.contains(said,"no changes"),"%s",said)
    testing.expect(t,vcs.repo_working(&w.repo)==after,"no commit is stacked on an empty one")
    _,refused:=kai_undo(s,1,"")
    testing.expect_value(t,refused,"")
    c,_=vcs.commit_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator)
    testing.expect(t,c.description=="" && kai_paths(w,vcs.repo_working(&w.repo))=="c.txt","one undo opens the commit again, undescribed")
    // None checked: refused.
    kai_write(t,s,fmt.tprintf("%s/e.txt",k.root),transmute([]u8)string("e"))
    kai_checks_reset(st,true)
    said,ok=kai_commit_checked(s,"")
    testing.expect(t,!ok && strings.contains(said,"No file is checked"))
}

// Both editors' polls, a step of their runners' threads apart: false once
// KAI_TEST_SECONDS passed since started.
@(private="file")
kai_tick :: proc(a,b:^Session,started:time.Tick) -> bool {
    kai_poll(a)
    if b!=nil {kai_poll(b)}
    time.sleep(20*time.Millisecond)
    return time.duration_seconds(time.tick_since(started))<KAI_TEST_SECONDS
}

@(private="file") KAI_TEST_SECONDS :: 30.0

@(private="file")
kai_ok :: proc(t:^testing.T,call:api.Call,what:string,loc:=#caller_location) -> bool {
    return testing.expectf(t,!call.failed,"%s: %s",what,call.error.message,loc=loc)
}

@(private="file") KAI_TAB :: LEFT_WIDTH.min-2*PANEL_PADDING
@(private="file") Kai_None :: struct {}

@(private="file")
kai_panel_frame :: proc(s:^Session,input:ui.Input) -> ui.Frame {
    ctx:=s.gui.ctx
    ui.frame_begin(ctx,input)
    if ui.box(ctx,{width=ui.fixed(KAI_TAB),height=ui.fixed(860),direction=.Column,gap=6}) {
        kai_panel_build(s)
    }
    kai_guard_build(s)
    return ui.frame_end(ctx)
}

@(private="file")
kai_panel_still :: proc(t:^testing.T,s:^Session,input:=ui.Input{size={900,900},pointer_absent=true},loc:=#caller_location) {
    frame:=kai_panel_frame(s,input)
    testing.expect(t,!frame.overflow && s.gui.ctx.stats.layout_errors==0,"the tab lays out",loc=loc)
}

@(private="file")
kai_panel_click :: proc(t:^testing.T,s:^Session,id:ui.Id,loc:=#caller_location) -> bool {
    rect,found:=ui.widget_rect(s.gui.ctx,id)
    if !testing.expect(t,found,"the button is there",loc=loc) {return false}
    for phase in 0..<3 {
        input:=ui.Input{size={900,900},pointer=ui.rect_center(rect)}
        if phase==1 {input.down,input.pressed,input.clicks={.Left},{.Left},1}
        if phase==2 {input.released={.Left}}
        kai_panel_still(t,s,input,loc)
    }
    return true
}

// What the last button asked for: its method and params; the queue empties.
@(private="file")
kai_panel_asked :: proc(s:^Session) -> (method,params:string) {
    c:=&api_state(s).commands
    if c.asked_count==0 {return}
    asked:=&c.asked[c.asked_count-1]
    method,params=strings.clone(asked.method,context.temp_allocator),strings.clone(string(asked.params[:asked.length]),context.temp_allocator)
    return
}

// The id of a row of the tab inside the scopes of names.
@(private="file")
kai_row_id :: proc(ctx:^ui.Context,scopes:[]struct{name:string,index:int},name:string) -> ui.Id {
    for x in scopes {ui.id_push(ctx,ui.id(ctx,x.name,x.index))}
    id:=ui.id(ctx,name)
    for _ in scopes {ui.id_pop(ctx)}
    return id
}

// A frame of the tab that changes nothing allocates nothing, in each view.
@(private="file")
kai_panel_stable :: proc(t:^testing.T,s:^Session,what:string,loc:=#caller_location) {
    kai_panel_still(t,s,loc=loc)
    heap,temp:mem.Tracking_Allocator
    mem.tracking_allocator_init(&heap,context.allocator);defer mem.tracking_allocator_destroy(&heap)
    mem.tracking_allocator_init(&temp,context.temp_allocator);defer mem.tracking_allocator_destroy(&temp)
    {
        context.allocator=mem.tracking_allocator(&heap)
        context.temp_allocator=mem.tracking_allocator(&temp)
        kai_panel_still(t,s,loc=loc)
    }
    testing.expectf(t,heap.total_allocation_count==0 && temp.total_allocation_count==0,"%s: a stable frame allocates nothing (%d, %d)",what,heap.total_allocation_count,temp.total_allocation_count,loc=loc)
}

// The team server of a test on 127.0.0.1, at a port of the system's choice,
// in a folder of its own.
@(private)
kai_server_open :: proc(t:^testing.T,sv:^hub.Server,name:string,open:=true,relay:=false,extension:=hub.Extension{}) -> bool {
    folder:=base.test_folder(t,name)
    if folder=="" {return false}
    why,ok:=hub.server_start(sv,{root=strings.concatenate({folder,"/server"},context.temp_allocator),host="127.0.0.1",port=-1,open=open,relay_rate=relay?8<<20:0,extension=extension})
    return testing.expectf(t,ok,"the server starts: %s",why)
}

// The server as kai.team new takes it: host:port#key.
@(private)
kai_server_text :: proc(sv:^hub.Server) -> string {
    return hub.server_name(sv,fmt.tprintf("127.0.0.1:%d",sv.port))
}

// Waits for the job of s to end, takes it back as a frame does, and gives
// what kai.job says of it then.
@(private)
kai_job_wait :: proc(s:^Session) -> ^Api_Kai_Job {
    if s.kai.team!=nil {kai_job_end(&s.kai.team.job)}
    kai_poll(s)
    _,r:=kai_call(s,api_kai_job,&Kai_None{},Api_Kai_Job)
    return r
}

@(private="file")
kai_test_profile :: proc(t:^testing.T,s:^Session,name,device:string,loc:=#caller_location) -> bool {
    p:=Api_Kai_Team_Params{name=name,device=device}
    call,r:=kai_call(s,api_kai_team,&p,Api_Kai_Teams)
    return kai_ok(t,call,name,loc) && testing.expect_value(t,r.device,device,loc=loc)
}

// Creates the account of the machine of s, as its person does in Account.
@(private="file")
kai_test_account :: proc(t:^testing.T,s:^Session,sv:^hub.Server,loc:=#caller_location) -> bool {
    kai_team_open(s)
    m:=&s.kai.team.machine
    e:=test_account(m,kai_server_text(sv),strings.to_lower(m.name,context.temp_allocator),m.name,m.device,sv.operator)
    return testing.expectf(t,e==.None,"%s signs in: %s",m.name,m.why,loc=loc)
}

// Makes the team "studio" on the server, with an account for its admin: its id.
@(private="file")
kai_test_team :: proc(t:^testing.T,s:^Session,sv:^hub.Server,loc:=#caller_location) -> (team:string,ok:bool) {
    if !kai_test_account(t,s,sv,loc) {return}
    o:=Api_Kai_Team_Params{new="studio"}
    call,r:=kai_call(s,api_kai_team,&o,Api_Kai_Teams)
    if !kai_ok(t,call,"new team",loc) || !testing.expectf(t,len(r.teams)==1 && r.teams[0].role=="admin" && r.teams[0].name=="studio","%v",r.teams,loc=loc) {return}
    return strings.clone(r.teams[0].id,context.temp_allocator),true
}

// Two editors, each with its store, and a team server on 127.0.0.1, without
// a terminal. The first names itself, makes a team on the server (signed in with
// the operator's secret a closed server asks for) and pushes the project to
// main into it through kai.push, a job on a thread; a push that fails
// keeps the typed description. It invites the second, a launcher with no
// project, which joins and pulls the repository into a folder through
// kai.pull, which says how much came from which server. The launcher
// pushes an edit of that closed project; the first editor's push is
// then stale, says so, and with retry pulls first and goes. Locks are taken, listed and released
// through the API, and a changed file another device locked says who holds
// it. A collab invite reaches the second editor as a note. With the server
// stopped a commit still works, a push fails as offline, and kai.status says
// the server is offline and keeps the locks, marked stale.
@(test)
editor_kai_pushes_through_the_server_and_a_launcher_clones_it :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"kai-team-server",open=false) {return}
    stopped:=false
    defer if !stopped {hub.server_stop(&sv)}
    ka_:=kai_fixture(t,"kai-team-a");if ka_==nil {return}
    kb:=kai_fixture(t,"kai-team-b");if kb==nil {return}
    a,b:=&ka_.s,&kb.s
    b.has_project=false
    testing.expect_value(t,kai_enable(a),"")
    if !testing.expectf(t,kai_workspace(a)!=nil,"the workspace opens: %v",a.kai.error) {return}
    if !kai_test_profile(t,a,"ana","studio-pc") || !kai_test_profile(t,b,"bob","laptop") {return}
    alone:=Api_Kai_Team_Params{new="studio"}
    call,_:=kai_call(a,api_kai_team,&alone,Api_Kai_Teams)
    testing.expectf(t,call.failed && strings.contains(call.error.message,"sign this device in") && a.kai.team.machine.user_id=={},"a team is of an account, which it makes none of: %s",call.error.message)
    team,made:=kai_test_team(t,a,&sv)
    if !made {return}

    // A push that fails leaves the typed description where it was, and a
    // refused first one adds no repository to the team.
    st:=a.kai.state
    st.description_length=copy(st.description[:],"the first version")
    bad:=Api_Kai_Push_Params{description="the first version",team="nowhere"}
    call,_=kai_call(a,api_kai_push,&bad,Api_Kai_Job)
    testing.expect(t,call.failed && st.description_length>0,"a failed push keeps the description")
    unnamed:=Api_Kai_Push_Params{team=team,access="everyone"}
    call,_=kai_call(a,api_kai_push,&unnamed,Api_Kai_Job)
    _,teams:=kai_call(a,api_kai_team,&Api_Kai_Team_Params{},Api_Kai_Teams)
    testing.expect(t,call.failed && len(teams.teams[0].repositories)==0,"a refused first push adds no repository to the team")
    // A first public push that would send a path named like a secret fails as a job, naming it, and makes no repository.
    list:=fmt.tprintf("%s/%s",ka_.root,vcs.IGNORE_FILE)
    defaults,_:=os.read_entire_file(list,context.temp_allocator)
    kai_write(t,a,list,transmute([]u8)string("# this project leaves nothing out\n"))
    key:=fmt.tprintf("%s/keys/id_rsa",ka_.root)
    testing.expect(t,os.make_directory_all(fmt.tprintf("%s/keys",ka_.root))==nil)
    kai_write(t,a,key,transmute([]u8)string("key\n"))
    public:=Api_Kai_Push_Params{team=team,access="public"}
    call,_=kai_call(a,api_kai_push,&public,Api_Kai_Job)
    if !kai_ok(t,call,"public push") {return}
    refused:=kai_job_wait(a)
    testing.expectf(t,refused.state=="failed" && strings.contains(refused.why,"keys/id_rsa") && strings.contains(refused.why,"Nothing was sent"),"the push names the path whole: %v",refused^)
    _,teams=kai_call(a,api_kai_team,&Api_Kai_Team_Params{},Api_Kai_Teams)
    testing.expect(t,len(teams.teams[0].repositories)==0,"a refused public push adds no repository to the team")
    testing.expect(t,os.remove(key)==nil)
    kai_write(t,a,list,defaults)
    kai_write(t,a,fmt.tprintf("%s/a.txt",ka_.root),transmute([]u8)string("a\n"))
    push:=Api_Kai_Push_Params{description="the first version",team=team,access="private"}
    job:^Api_Kai_Job
    call,job=kai_call(a,api_kai_push,&push,Api_Kai_Job)
    if !kai_ok(t,call,"push") || !testing.expectf(t,job.kind=="push" && job.state=="running","the push starts: %v",job^) {return}
    job=kai_job_wait(a)
    host:=fmt.tprintf("127.0.0.1:%d",sv.port)
    if !testing.expectf(t,job.state=="done" && job.commit!="" && job.chunks>0 && job.source==fmt.tprintf("server %s",host),"the push is done and says where it went: %v",job^) {return}
    testing.expect(t,st.description_length==0,"the description went into the commit")
    _,teams=kai_call(a,api_kai_team,&Api_Kai_Team_Params{},Api_Kai_Teams)
    if !testing.expectf(t,len(teams.teams[0].repositories)==1 && teams.teams[0].repositories[0].access=="private" && teams.teams[0].repositories[0].main_state=="here","the project is a repository of the team, team only, on main: %v",teams.teams[0].repositories) {return}
    testing.expect_value(t,teams.teams[0].server.host,host)
    repository:=strings.clone(teams.teams[0].repositories[0].name,context.temp_allocator)
    again:=Api_Kai_Push_Params{team=team,access="public"}
    call,_=kai_call(a,api_kai_push,&again,Api_Kai_Job)
    testing.expect(t,call.failed && call.error.code==api.INVALID_PARAMS,"access goes only with the first push")
    status:^Api_Kai_Status
    call,status=kai_call(a,api_kai_status,&Api_Kai_Status_Params{},Api_Kai_Status)
    testing.expectf(t,!call.failed && (status.sync=="synced" || status.sync=="ahead") && status.shared=="here" && status.branch=="main" && status.job.kind=="push" && status.job.state=="done" && status.server.host==host,"kai.status says where the copy is against main, the job and the server: %v",status^)

    invite:=Api_Kai_Invite_Params{team="studio",role="writer",person="bob"}
    invited:^Api_Kai_Invite
    call,invited=kai_call(a,api_kai_invite,&invite,Api_Kai_Invite)
    if !kai_ok(t,call,"invite") || !testing.expectf(t,invited.invite!="" && len(invited.invites)==1 && invited.invites[0].name=="bob" && invited.invites[0].role=="writer","%v",invited^) {return}
    join:=Api_Kai_Join_Params{server=kai_server_text(&sv),invite=strings.clone(invited.invite,context.temp_allocator)}
    joined:^Api_Kai_Joined
    // An account is made only where its username is given.
    call,_=kai_call(b,api_kai_join,&join,Api_Kai_Joined)
    testing.expectf(t,call.failed && strings.contains(call.error.message,"sign in") && b.kai.team.machine.user_id=={},"%v",call.error)
    join.handle="@bob"
    call,joined=kai_call(b,api_kai_join,&join,Api_Kai_Joined)
    if !kai_ok(t,call,"join") || !testing.expect_value(t,joined.name,"studio") {return}
    testing.expect(t,joined.account_made && b.kai.team.machine.handle=="bob",b.kai.team.machine.handle)
    call,_=kai_call(b,api_kai_join,&join,Api_Kai_Joined)
    testing.expect(t,call.failed,"an invite admits one machine once")

    // An admin says who a repository is for and what a member is in it,
    // whatever its role in the team; each call gives the team as it is then.
    steps:=[]struct {p:Api_Kai_Repo_Params,access:string,roles:int} {
        {{team="studio",repository=repository,access="private"},"private",0},
        {{team="studio",repository=repository,member="bob",role="reader"},"private",1},
        {{team="studio",repository=repository,member="bob",remove=true},"private",0},
    }
    for &x in steps {
        call,teams=kai_call(a,api_kai_repo,&x.p,Api_Kai_Teams)
        if !kai_ok(t,call,"a repository's access") {return}
        r:=teams.teams[0].repositories[0]
        testing.expectf(t,r.access==x.access && r.role=="admin" && len(r.roles)==x.roles && (x.roles==0 || (r.roles[0].name=="bob" && r.roles[0].role=="reader")),"%v: %v",x.p,r)
    }
    for &x in ([]Api_Kai_Repo_Params{{team="studio",repository=repository,access="everyone"},{team="studio",repository=repository,member="bob"},{team="studio",repository=repository,member="bob",role="reader",remove=true},{team="studio",repository=repository,member="bob",access="private"},{team="studio",repository=repository,least="writer"},{team="studio",repository=repository,access="private",remove=true}}) {
        call,_=kai_call(a,api_kai_repo,&x,Api_Kai_Teams)
        testing.expectf(t,call.failed && call.error.code==api.INVALID_PARAMS,"%v",x)
    }
    theirs:=Api_Kai_Repo_Params{team="studio",repository=repository,access="public"}
    call,_=kai_call(b,api_kai_repo,&theirs,Api_Kai_Teams)
    testing.expectf(t,call.failed,"only an admin says who a repository is for")
    // An admin protects a path, and ends it; nobody else does.
    protects:=[]struct {p:Api_Kai_Repo_Params,by:^Session,ok:bool} {
        {{team="studio",repository=repository,protect="art",least="admin",members={"bob"}},a,true},
        {{team="studio",repository=repository,protect="art",least="writer"},b,false},
        {{team="studio",repository=repository,protect="art",remove=true},a,true},
        {{team="studio",repository=repository,protect="art",remove=true},a,false},
    }
    for &x in protects {
        call,_=kai_call(x.by,api_kai_repo,&x.p,Api_Kai_Teams)
        testing.expectf(t,call.failed!=x.ok,"%v: %s",x.p,call.error.message)
    }
    for &x in ([]Api_Kai_Repo_Params{{team="studio",repository=repository,protect="../x"},{team="studio",repository=repository,protect="art",remove=true,least="admin"},{team="studio",repository=repository,members={"bob"}},{team="studio",repository=repository,protect="art",member="bob"},{team="studio",repository=repository,protect="art",least="boss"}}) {
        call,_=kai_call(a,api_kai_repo,&x,Api_Kai_Teams)
        testing.expectf(t,call.failed && call.error.code==api.INVALID_PARAMS,"%v",x)
    }

    // An unrelated folder of the repository's name in the location stays:
    // the clone goes to <name>-2.
    if location:=base.test_folder(t,"kai-team-pull-collision");location!="" {
        testing.expect(t,os.make_directory_all(fmt.tprintf("%s/%s",location,repository))==nil)
        bp:=new(Projects);defer free(bp)
        bp.location_length=copy(bp.location[:],location)
        b.projects=bp
        defer b.projects=nil
        o:=&b.kai.team.view.teams[0]
        picked:=kai_clone_folder(b,o.repos[0].id,repository)
        testing.expectf(t,strings.has_suffix(picked,fmt.tprintf("%s-2",repository)),"kai_clone_folder avoids an unrelated folder: %s",picked)
    }
    folder:=fmt.tprintf("%s/pulled",base.test_folder(t,"kai-team-pull"))
    clone:=Api_Kai_Clone_Params{team="studio",repository=repository,folder=folder}
    call,job=kai_call(b,api_kai_clone,&clone,Api_Kai_Job)
    if !kai_ok(t,call,"clone into a folder") || !testing.expect_value(t,job.kind,"clone") {return}
    testing.expectf(t,job.source==fmt.tprintf("server %s",host),"a job names its server from its start: %v",job^)
    job=kai_job_wait(b)
    testing.expectf(t,job.state=="done" && job.chunks>0 && job.bytes>0 && job.folder==folder && job.source==fmt.tprintf("server %s",host),"the pull is done and says how much came from where: %v",job^)
    text,_:=os.read_entire_file(fmt.tprintf("%s/a.txt",folder),context.temp_allocator)
    testing.expect_value(t,string(text),"a\n")

    // The launcher pushes an edit of the closed project: main moves past the first editor.
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/b.txt",folder),transmute([]u8)string("b\n"))==nil)
    if !testing.expect_value(t,kai_job_start(b,{kind=.Push_Folder,folder=folder}),"") {return}
    job=kai_job_wait(b)
    if !testing.expectf(t,job.state=="done" && job.kind=="push" && job.commit!="","the launcher pushes: %v",job^) {return}

    // The first editor's push from where main no longer is: stale, as the
    // job says, and its working commit stays open as it was; with retry it
    // pulls first, then goes.
    kai_write(t,a,fmt.tprintf("%s/a.txt",ka_.root),transmute([]u8)string("a, again\n"))
    held:=vcs.repo_working(&kai_workspace(a).repo)
    mine:=Api_Kai_Push_Params{description="mine"}
    call,job=kai_call(a,api_kai_push,&mine,Api_Kai_Job)
    if !kai_ok(t,call,"push behind main") {return}
    job=kai_job_wait(a)
    testing.expectf(t,job.kind=="push" && job.state=="failed" && job.reason=="stale" && job.why!="","a push behind main fails as stale, which the views offer to retry: %v",job^)
    testing.expect(t,vcs.repo_working(&kai_workspace(a).repo)==held && a.kai.state.view.description=="","a push that is refused leaves the working commit as it was")
    _,job=kai_call(a,api_kai_cancel,&Kai_None{},Api_Kai_Job)
    testing.expectf(t,job.state=="none","kai.cancel dismisses a job that ended: %v",job^)
    mine.retry=true
    call,_=kai_call(a,api_kai_push,&mine,Api_Kai_Job)
    if !kai_ok(t,call,"push with retry") {return}
    job=kai_job_wait(a)
    if !testing.expectf(t,job.state=="done","a pull, then the push: %v",job^) {return}
    text,_=os.read_entire_file(fmt.tprintf("%s/b.txt",ka_.root),context.temp_allocator)
    testing.expect_value(t,string(text),"b\n")

    // The journal lists the moves of main.
    _,journal:=kai_call(a,api_kai_log,&Api_Kai_Log_Params{pushed=true},Api_Kai_Log)
    if !testing.expectf(t,len(journal.moves)>=2 && journal.moves[0].why=="publish" && journal.moves[0].branch=="main" && journal.moves[0].by=="ana@studio-pc" && journal.moves[0].from==journal.moves[1].commit,"%v",journal.moves) {return}

    // Locks: taken and listed; one another device holds says who.
    lock:=Api_Kai_Lock_Params{files={"a.txt"}}
    locks:^Api_Kai_Locks
    call,locks=kai_call(a,api_kai_lock,&lock,Api_Kai_Locks)
    if !kai_ok(t,call,"lock") {return}
    testing.expectf(t,len(locks.locks)==1 && locks.locks[0].path=="a.txt" && locks.locks[0].mine && locks.locks[0].holder=="ana@studio-pc" && !locks.stale,"%v",locks^)
    _,locks=kai_call(a,api_kai_lock,&Api_Kai_Lock_Params{},Api_Kai_Locks)
    testing.expect_value(t,len(locks.locks),1)
    q:ka.Project
    if !testing.expect_value(t,ka.project_open(&q,folder,&b.store),vcs.Error.None) {return}
    _,le:=ka.lock(&q,&b.kai.team.machine,"b.txt")
    ka.project_close(&q)
    testing.expectf(t,le==.None,"the launcher's machine locks a file: %s",b.kai.team.machine.why)
    other:=Api_Kai_Lock_Params{files={"b.txt"}}
    call,_=kai_call(a,api_kai_lock,&other,Api_Kai_Locks)
    testing.expectf(t,call.failed && strings.contains(call.error.message,"bob@laptop"),"a lock another device holds says who: %s",call.error.message)
    kai_write(t,a,fmt.tprintf("%s/b.txt",ka_.root),transmute([]u8)string("b, edited here\n"))
    _,status=kai_call(a,api_kai_status,&Api_Kai_Status_Params{},Api_Kai_Status)
    held_by:=""
    for f in status.files {if f.path=="b.txt" {held_by=f.locked_by}}
    testing.expectf(t,held_by=="bob@laptop" && len(status.locks)==2,"a changed file another device locked shows who holds it: %v",status^)
    call,locks=kai_call(a,api_kai_lock,&Api_Kai_Lock_Params{release=true},Api_Kai_Locks)
    testing.expectf(t,!call.failed && locks.released==1 && len(locks.locks)==1 && !locks.locks[0].mine,"kai.lock with release releases this device's locks: %v %s",locks^,call.error.message)
    // A file no driver merges is locked as soon as the editor sees it edited; one a driver merges is not.
    kai_write(t,a,fmt.tprintf("%s/art.bin",ka_.root),{0,1,2,3})
    kai_request_wait(a)
    kai_write(t,a,fmt.tprintf("%s/e.txt",ka_.root),transmute([]u8)string("e\n"))
    kai_request_wait(a)
    call,locks=kai_call(a,api_kai_lock,&Api_Kai_Lock_Params{},Api_Kai_Locks)
    testing.expectf(t,!call.failed && len(locks.locks)==2 && locks.locks[0].path=="art.bin" && locks.locks[0].mine,"what cannot merge is locked once edited: %v",locks^)
    call,locks=kai_call(a,api_kai_lock,&Api_Kai_Lock_Params{files={"art.bin"},release=true},Api_Kai_Locks)
    testing.expectf(t,!call.failed && locks.released==1,"%s",call.error.message)
    testing.expect(t,os.remove(fmt.tprintf("%s/art.bin",ka_.root))==nil && os.remove(fmt.tprintf("%s/e.txt",ka_.root))==nil)
    kai_touched(a,fmt.tprintf("%s/art.bin",ka_.root))
    kai_touched(a,fmt.tprintf("%s/e.txt",ka_.root))
    testing.expect_value(t,kai_snapshot(a),"")

    // A collab invite reaches the second editor as a note through the
    // server, once its watch holds a session to the team.
    link:=a.kai.team.view.link
    started:=time.tick_now()
    for {
        server,known:=kai_watch_server(&b.kai.team.watch,a.kai.team.view.teams[0].id)
        if known && server.watching {break}
        if !testing.expect(t,kai_tick(a,b,started),"the second editor watches the team") {return}
    }
    // The first editor's watch is told the second went online, and lists it among the repository's members to invite.
    for {
        collab_invites_poll(a)
        inv_a:=&collab_of(a).invites
        online:=false
        for m in inv_a.members[:inv_a.member_count] {
            if m.key==b.kai.team.machine.identity.key && m.online {online=true}
        }
        if online {break}
        if !testing.expect(t,kai_tick(a,b,started),"the second editor shows online to the first") {return}
    }
    testing.expect_value(t,kai_request_start(a,collab_note_params(b.kai.team.machine.identity.key,a.kai.team.view.teams[0].id,link.repo,.Offer,7),0),"")
    kai_request_wait(a)
    inv:=&collab_of(b).invites
    for collab_invites_pending(inv)==0 {
        if !testing.expect(t,kai_tick(a,b,started),"the invitation arrives") {return}
        collab_invites_poll(b)
    }
    n:=&inv.incoming[0]
    testing.expectf(t,n.kind==.Offer && n.id==7 && string(n.name[:n.name_len])=="ana" && string(n.repo_name[:n.repo_name_len])==repository,"the invitation names who sent it and the repository: %v",n^)

    // A commit goes up to the server by itself, as a head of this device: no
    // one asks for it, and main does not move.
    kai_write(t,a,fmt.tprintf("%s/d.txt",ka_.root),transmute([]u8)string("d\n"))
    said,committed:=kai_commit_checked(a,"backed up by itself")
    testing.expectf(t,committed,"commit: %s",said)
    main_before,_:=remote.machine_branch(&a.kai.team.machine,link.repo,vcs.BRANCH_DEFAULT)
    started=time.tick_now()
    for {
        _,revision,pending:=ka.backup_pending(&a.store,&a.kai.team.machine,ka_.root)
        backed:=false
        if refs,re:=remote.machine_refs(&a.kai.team.machine,link.repo);re==.None {
            for h in refs.heads {
                backed||=h.key==a.kai.team.machine.identity.key && h.target==revision
            }
        }
        if !pending && backed {break}
        if !testing.expect(t,kai_tick(a,nil,started),"the commit goes up as a head of this device") {return}
    }
    main_after,_:=remote.machine_branch(&a.kai.team.machine,link.repo,vcs.BRANCH_DEFAULT)
    testing.expect(t,main_after==main_before,"a backup moves main nowhere")

    // The server stops: a commit goes on and waits for its backup, kai.status
    // says the server is offline and the locks stay, marked stale.
    hub.server_stop(&sv)
    stopped=true
    kai_write(t,a,fmt.tprintf("%s/c.txt",ka_.root),transmute([]u8)string("c\n"))
    said,committed=kai_commit_checked(a,"offline")
    testing.expectf(t,committed,"a commit needs no server: %s",said)
    started=time.tick_now()
    for {
        kai_poll(a)
        _,status=kai_call(a,api_kai_status,&Api_Kai_Status_Params{},Api_Kai_Status)
        if status.server.state=="offline" && status.locks_stale && status.backup=="waiting" && status.backup_why!="" {break}
        if !testing.expectf(t,kai_tick(a,nil,started),"the server shows offline: %v",status.server) {return}
    }
    testing.expectf(t,len(status.locks)==1 && status.locks[0].holder=="bob@laptop" && status.server.why!="","the locks stay as the server said last: %v",status^)
    presence:[KAI_PRESENCE]remote.Presence
    n_presence:=kai_watch_presence(&a.kai.team.watch,link,presence[:])
    testing.expect(t,n_presence>0,"the members stay listed with the server away")
    for p in presence[:n_presence] {testing.expectf(t,p.connections==0,"with the server away nobody is online: %v",p)}
}

// The Team view draws what was read, and a frame that changes nothing
// allocates nothing. In a project it shows only the project's team (New
// team and Join live in the launcher); the launcher's cards drill
// into a team with its members, a role selector and a remove button for
// another member, and Invite; an invite shows once in a read-only field with
// a compact clipboard button. History offers New branch and per-commit actions.
@(test)
editor_kai_team_view_shows_the_team_and_its_controls :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"kai-team-panel-server") {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"kai-team-panel");if k==nil {return}
    s:=&k.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    k.gui.ctx,k.gui.begun=&ctx,true
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    testing.expect_value(t,kai_enable(s),"")
    if !testing.expect(t,kai_workspace(s)!=nil) {return}
    s.kai.state.tab=.Access
    kai_team_open(s)
    fields:=&s.kai.team.fields
    fields.name_length=copy(fields.name[:],"ana")
    fields.device_length=copy(fields.device[:],"mac")
    kai_panel_still(t,s)
    kai_panel_click(t,s,ui.id(&ctx,"kai_profile",0))
    method,params:=kai_panel_asked(s)
    testing.expectf(t,method=="kai.team" && strings.contains(params,"\"name\"") && strings.contains(params,"\"device\""),"Save asks kai.team to name the machine: %s %s",method,params)
    if !kai_test_profile(t,s,"ana","mac") {return}
    if _,made:=kai_test_team(t,s,&sv);!made {return}
    kai_team:=s.kai.team
    testing.expect(t,kai_team.status==.Open && len(kai_team.view.teams)==1,"the machine is in a team")

    // Before the project is in a team: in-project Team hides New team, Join and unrelated teams.
    kai_panel_still(t,s)
    _,has_new_team:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_team_new_open"))
    _,has_join:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_join_open"))
    ui.id_push(&ctx,ui.id(&ctx,"team",0))
    unlinked_invite_id:=ui.id(&ctx,"kai_invite",0)
    ui.id_pop(&ctx)
    _,has_unlinked_invite:=ui.widget_rect(&ctx,unlinked_invite_id)
    testing.expect(t,!has_new_team && !has_join && !has_unlinked_invite,"in-project Team hides New team, Join and unlinked teams")
    kai_panel_stable(t,s,"Team unlinked")

    // A second machine joins, so an admin's role and remove controls show;
    // the watch of the team reads the team again and the view follows.
    other_store,oe:=store.open(base.test_folder(t,"kai-team-panel-other"))
    if !testing.expect_value(t,oe,store.Error.None) {return}
    defer store.close(&other_store)
    other:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&other,&other_store),vcs.Error.None) {return}
    defer remote.machine_close(&other)
    testing.expect_value(t,remote.machine_profile_set(&other,"bob","pc"),vcs.Error.None)
    // Launcher Team view (launcher=true) shows team cards, New team and Join; clicking a card enters team detail.
    launcher_frame_run :: proc(ctx:^ui.Context,s:^Session,input:ui.Input) -> ui.Frame {
        ui.frame_begin(ctx,input)
        if ui.box(ctx,{width=ui.fixed(500),height=ui.fixed(860),direction=.Column,gap=4}) {
            if ui.box(ctx,{width=ui.GROW,height=ui.fixed(40),gap=8}) {kai_team_launcher_actions(s)}
            kai_team_build(s,true)
        }
        return ui.frame_end(ctx)
    }
    kai_team.width=500
    launcher_frame:=launcher_frame_run(&ctx,s,{size={900,900},pointer_absent=true})
    testing.expect(t,!launcher_frame.overflow && ctx.stats.layout_errors==0,"launcher Team overview lays out")
    _,launcher_new_team:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_team_new_open"))
    _,launcher_join:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_join_open"))
    card_rect,has_card:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_team_card",0))
    testing.expect(t,launcher_new_team && launcher_join && has_card,"launcher Team shows New team, Join and team card")

    // Clicking the team card drills into the team detail view with Back, member role dropdown, remove button and Invite.
    click_at:=[2]f32{card_rect.x+card_rect.w*0.5,card_rect.y+card_rect.h*0.5}
    launcher_frame_run(&ctx,s,{size={900,900},pointer=click_at,pressed={.Left},down={.Left}})
    launcher_frame_run(&ctx,s,{size={900,900},pointer=click_at,released={.Left}})
    launcher_frame=launcher_frame_run(&ctx,s,{size={900,900},pointer_absent=true})
    testing.expect(t,!launcher_frame.overflow && ctx.stats.layout_errors==0,"launcher team detail lays out")
    _,has_back:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_team_back"))
    _,has_machine_edit:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_profile_edit"))
    testing.expect(t,!has_machine_edit,"The launcher keeps machine settings out of team details")
    shown,on_team:=kai_team.screen.(Kai_Team_Entry)
    testing.expect(t,has_back && on_team && shown.team==kai_team.view.teams[0].id,"clicking team card opens team detail with Back")

    ui.id_push(&ctx,ui.id(&ctx,"team",0))
    tab,found_tab:=ui.widget_rect(&ctx,ui.id(&ctx,"team_members"))
    ui.id_pop(&ctx)
    if !testing.expect(t,found_tab && shown.tab==.Projects) {return}
    launcher_frame_run(&ctx,s,{size={900,900},pointer=ui.rect_center(tab),pressed={.Left},down={.Left}})
    launcher_frame_run(&ctx,s,{size={900,900},pointer=ui.rect_center(tab),released={.Left}})
    launcher_frame_run(&ctx,s,{size={900,900},pointer_absent=true})
    ui.id_push(&ctx,ui.id(&ctx,"team",0))
    invite_button,has_invite:=ui.widget_rect(&ctx,ui.id(&ctx,"team_invite"))
    _,has_tokens:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_token_label"))
    ui.id_pop(&ctx)
    testing.expect(t,has_invite && !has_tokens)
    launcher_frame_run(&ctx,s,{size={900,900},pointer=ui.rect_center(invite_button),pressed={.Left},down={.Left}})
    launcher_frame_run(&ctx,s,{size={900,900},pointer=ui.rect_center(invite_button),released={.Left}})
    launcher_frame_run(&ctx,s,{size={900,900},pointer_absent=true})
    ui.id_push(&ctx,ui.id(&ctx,"team",0))
    create,has_create:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_invite",0))
    _,has_person_input:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_invite_person"))
    role,has_role:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_invite_role"))
    cancel,has_cancel:=ui.widget_rect(&ctx,ui.id(&ctx,"invite_cancel"))
    ui.id_pop(&ctx)
    testing.expectf(t,has_create && !has_person_input && has_role && has_cancel && cancel.y>role.y,
                    "An invite code needs only a role: %v %v",role,cancel)
    launcher_frame_run(&ctx,s,{size={900,900},pointer=ui.rect_center(create),pressed={.Left},down={.Left}})
    launcher_frame_run(&ctx,s,{size={900,900},pointer=ui.rect_center(create),released={.Left}})
    kai_request_wait(s)
    text:=strings.clone(string(kai_team.secret[:kai_team.secret_length]),context.temp_allocator)
    if _,je:=remote.machine_invite_redeem(&other,kai_server_text(&sv),text,"bob","bob","pc");!testing.expectf(t,je==.None,"the second machine joins: %s",other.why) {return}
    kai_team_refresh(s)
    started:=time.tick_now()
    for len(kai_team.view.teams[0].members)<2 {
        if !testing.expect(t,kai_tick(s,nil,started),"the view reads the new member") {return}
    }

    launcher_frame_run(&ctx,s,{size={900,900},pointer_absent=true})
    ui.id_push(&ctx,ui.id(&ctx,"team",0))
    cancel,has_cancel=ui.widget_rect(&ctx,ui.id(&ctx,"invite_cancel"))
    _,has_launcher_copy:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_invite_copy"))
    _,has_create=ui.widget_rect(&ctx,ui.id(&ctx,"kai_invite",0))
    ui.id_pop(&ctx)
    testing.expect(t,has_cancel && has_launcher_copy && !has_create,"the code is ready to copy")
    launcher_frame_run(&ctx,s,{size={900,900},pointer=ui.rect_center(cancel),pressed={.Left},down={.Left}})
    launcher_frame_run(&ctx,s,{size={900,900},pointer=ui.rect_center(cancel),released={.Left}})
    launcher_frame_run(&ctx,s,{size={900,900},pointer_absent=true})
    testing.expect(t,!kai_team.screen.(Kai_Team_Entry).inviting)
    other_idx:=-1
    for m,k in kai_team.view.lines[0].members {if !m.you {other_idx=k;break}}
    if !testing.expect(t,other_idx>=0,"second member is listed") {return}
    testing.expect_value(t,kai_team.view.teams[0].members[other_idx].name,"bob")
    ui.id_push(&ctx,ui.id(&ctx,"team",0))
    ui.id_push(&ctx,ui.id(&ctx,"member",other_idx))
    member_role_id,member_remove_id:=ui.id(&ctx,"role"),ui.id(&ctx,"remove")
    ui.id_pop(&ctx)
    ui.id_pop(&ctx)
    _,has_role_dd:=ui.widget_rect(&ctx,member_role_id)
    remove_rect,has_remove:=ui.widget_rect(&ctx,member_remove_id)
    testing.expect(t,has_role_dd && has_remove,"admin sees role selector and remove button for other member")

    // Clicking remove asks kai.member with remove=true for that member; the call removes it on the server.
    api_state(s).commands.asked_count=0
    rm_at:=[2]f32{remove_rect.x+remove_rect.w*0.5,remove_rect.y+remove_rect.h*0.5}
    launcher_frame_run(&ctx,s,{size={900,900},pointer=rm_at,pressed={.Left},down={.Left}})
    launcher_frame_run(&ctx,s,{size={900,900},pointer=rm_at,released={.Left}})
    method,params=kai_panel_asked(s)
    testing.expectf(t,method=="kai.member" && strings.contains(params,"\"remove\":true") && strings.contains(params,"\"member\""),"Remove asks kai.member remove: %s %s",method,params)
    kai_team.screen=Kai_Team_Cards{}
    remove:=Api_Kai_Member_Params{team="studio",member="bob",remove=true}
    call,removed:=kai_call(s,api_kai_member,&remove,Api_Kai_Teams)
    testing.expectf(t,!call.failed && len(removed.teams[0].members)==1,"the member is removed: %s",call.error.message)

    testing.expect_value(t,kai_access_label(.Private),"Private")
    testing.expect_value(t,kai_access_label(.Public),"Public")

    // Push the project into "studio": in-project Team now shows "studio" (still no New team / Join).
    kai_write(t,s,fmt.tprintf("%s/a.txt",k.root),transmute([]u8)string("one\n"))
    pub:=Api_Kai_Push_Params{description="first",team="studio",access="private"}
    call,_=kai_call(s,api_kai_push,&pub,Api_Kai_Job)
    if !kai_ok(t,call,"push") {return}
    if job:=kai_job_wait(s);!testing.expectf(t,job.state=="done","the push is done: %v",job^) {return}
    kai_panel_still(t,s)
    _,has_new_team=ui.widget_rect(&ctx,ui.id(&ctx,"kai_team_new_open"))
    _,has_join=ui.widget_rect(&ctx,ui.id(&ctx,"kai_join_open"))
    testing.expect(t,!has_new_team && !has_join,"linked in-project Team still hides New team and Join")
    kai_panel_stable(t,s,"Team")

    ui.id_push(&ctx,ui.id(&ctx,"team",0))
    make_invite,admin_btn,server,person,invite_text,invite_copy:=ui.id(&ctx,"kai_invite",0),ui.id(&ctx,"kai_invite_role",2),ui.id(&ctx,"kai_invite_role",3),ui.id(&ctx,"kai_invite_person"),ui.id(&ctx,"kai_invite_text"),ui.id(&ctx,"kai_invite_copy")
    ui.id_pop(&ctx)
    _,has_admin:=ui.widget_rect(&ctx,admin_btn)
    _,has_server:=ui.widget_rect(&ctx,server)
    _,has_person:=ui.widget_rect(&ctx,person)
    testing.expect(t,has_admin && !has_server && !has_person,"Team codes select a role without naming a recipient")
    // Make invite makes it here, asking no method: what kai.invite makes for
    // another caller never goes to the clipboard in its place.
    api_state(s).commands.asked_count=0
    if !kai_panel_click(t,s,make_invite) {return}
    kai_request_wait(s)
    testing.expect_value(t,api_state(s).commands.asked_count,0)
    testing.expect(t,kai_team.secret_length>0 && !kai_team.secret_token && strings.contains(string(kai_team.secret_meta[:kai_team.secret_meta_length]),"Writer invite"),"Make invite makes the invite")
    x:=Api_Kai_Invite_Params{team="studio",role="reader"}
    call,_=kai_call(s,api_kai_invite,&x,Api_Kai_Invite)
    if !kai_ok(t,call,"invite") {return}
    testing.expect(t,kai_team.secret_length>0 && !kai_team.secret_copied && strings.contains(string(kai_team.secret_meta[:kai_team.secret_meta_length]),"Reader invite"),"kai.invite's invite shows once, with what it is")
    kai_panel_still(t,s);kai_panel_still(t,s)
    field,has_field:=ui.widget_rect(&ctx,invite_text)
    copied,has_copy:=ui.widget_rect(&ctx,invite_copy)
    testing.expectf(t,has_field && has_copy && abs(field.y-copied.y)<1 && abs(copied.w-copied.h)<1 && field.x+field.w<=copied.x && copied.x+copied.w<=KAI_TAB+0.5,"the invite and compact clipboard icon share a row inside the tab: %v %v",field,copied)
    invite:=strings.clone(string(kai_team.secret[:kai_team.secret_length]),context.temp_allocator)
    if !kai_panel_click(t,s,invite_text) {return}
    typing:=ui.Input{size={900,900},pointer_absent=true,keys_pressed={.Backspace},keys_repeated={.Backspace}}
    typing.text[0],typing.text_count='x',1
    kai_panel_still(t,s,typing)
    kai_panel_still(t,s,{size={900,900},pointer_absent=true,keys_pressed={.Enter}})
    testing.expect_value(t,string(kai_team.secret[:kai_team.secret_length]),invite)
    kai_panel_stable(t,s,"Team with an invite")

    // A clean main disables Push. Branches stay in the picker and commit actions in History.
    s.kai.state.tab=.Changes
    kai_panel_still(t,s)
    kai_panel_stable(t,s,"Changes")
    api_state(s).commands.asked_count=0
    kai_panel_click(t,s,ui.id(&ctx,"kai_push",0))
    testing.expect_value(t,api_state(s).commands.asked_count,0)
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_more")) {return}
    kai_panel_still(t,s)
    for action in ([5]string{"kai_undo","kai_redo","kai_new","kai_refresh","kai_discard_all"}) {
        _,present:=ui.widget_rect(&ctx,ui.id(&ctx,action))
        testing.expect(t,present,action)
    }
    ui.popup_close(&ctx)
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_branch_select")) {return}
    kai_panel_still(t,s)
    _,has_shared_row:=ui.widget_rect(&ctx,kai_row_id(&ctx,{{"shared",0}},"row"))
    _,has_shared_move:=ui.widget_rect(&ctx,kai_row_id(&ctx,{{"shared",0}},"move"))
    testing.expect(t,has_shared_row && !has_shared_move,"shared branch has no move arrow")
    ui.popup_close(&ctx)
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_tab",int(Kai_Tab.History))) {return}
    kai_panel_still(t,s)
    _,branch_list:=ui.widget_rect(&ctx,kai_row_id(&ctx,{{"branch",0}},"row"))
    testing.expect(t,!branch_list && s.kai.state.view.rows[0].working)
    _,has_log_plus:=ui.widget_rect(&ctx,kai_row_id(&ctx,{{"commit",1}},"new"))
    testing.expect(t,!has_log_plus,"log rows have no '+' button")
    if !kai_panel_click(t,s,kai_row_id(&ctx,{{"commit",1}},"row")) {return}
    kai_panel_still(t,s)
    switch_id:=kai_row_id(&ctx,{{"commit",1}},"switch")
    _,has_switch:=ui.widget_rect(&ctx,switch_id)
    _,has_merge:=ui.widget_rect(&ctx,kai_row_id(&ctx,{{"commit",1}},"merge"))
    _,has_revert:=ui.widget_rect(&ctx,kai_row_id(&ctx,{{"commit",1}},"revert"))
    _,has_drop:=ui.widget_rect(&ctx,kai_row_id(&ctx,{{"commit",1}},"drop"))
    _,has_amend:=ui.widget_rect(&ctx,kai_row_id(&ctx,{{"commit",1}},"amend"))
    testing.expect(t,has_switch && has_merge && has_revert && has_drop && has_amend,"the last commit's expanded row shows Switch, Merge, Revert, Amend and Drop")
    kai_panel_stable(t,s,"Changes expanded log")
    // They stay inside the tab at its narrowest, and name the commit by its whole revision.
    picked_revision:=s.kai.state.view.rows[1].revision
    for name in ([?]string{"switch","merge","revert","amend","drop"}) {
        rect,_:=ui.widget_rect(&ctx,kai_row_id(&ctx,{{"commit",1}},name))
        testing.expectf(t,rect.x>=0 && rect.x+rect.w<=KAI_TAB+0.5,"%s fits the tab: %v",name,rect)
    }
    for name in ([?]string{"merge","revert"}) {
        api_state(s).commands.asked_count=0
        if !kai_panel_click(t,s,kai_row_id(&ctx,{{"commit",1}},name)) {return}
        method,params=kai_panel_asked(s)
        testing.expectf(t,strings.has_suffix(method,name) && strings.contains(params,ka.hex(picked_revision[:])),"%s %s",method,params)
    }
    api_state(s).commands.asked_count=0
    target_rev:=s.kai.state.view.rows[1].revision
    w:=kai_workspace(s)
    before_working:=vcs.repo_working(&w.repo)
    if !kai_panel_click(t,s,switch_id) {return}
    after_working:=vcs.repo_working(&w.repo)
    wc,_:=vcs.commit_get(w.repo.s,after_working,context.temp_allocator)
    testing.expect(t,after_working!=before_working && len(wc.parents)==1 && wc.parents[0]==target_rev,"Switch stands a working copy on the older commit")
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_branch_new")) {return}
    testing.expect(t,s.kai.state.branch_adding,"New branch opens inline branch field")
    s.kai.state.branch_name_length=copy(s.kai.state.branch_name[:],"exp")
    kai_panel_still(t,s)
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_branch_create")) {return}
    has_exp:=false
    for b in s.kai.state.view.branches {has_exp||=b.name=="exp" && b.current && b.commit!=""}
    testing.expect(t,!s.kai.state.branch_adding && has_exp,"New branch makes a branch at the current commit and goes onto it")
    kai_panel_stable(t,s,"Changes after branch")
    kai_tab_set(s,.Changes)
    kai_panel_still(t,s)
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_branch_select")) {return}
    kai_panel_still(t,s)
    for b,i in s.kai.state.view.branches {
        if b.name=="main" && !kai_panel_click(t,s,kai_row_id(&ctx,{{"branch",i}},"row")) {return}
    }
    testing.expect(t,s.kai.state.view.branch=="main","a click on a branch goes onto it")
    call,_=kai_call(s,api_kai_merge,&Api_Kai_Merge_Params{from="exp"},Api_Kai_Job)
    if !kai_ok(t,call,"merge") {return}
    merged:=kai_job_wait(s)
    testing.expectf(t,merged.state=="done" && strings.contains(merged.said,"main holds all of exp already"),"%v",merged^)
    call,_=kai_call(s,api_kai_revert,&Api_Kai_Revert_Params{commit="@-"},Api_Kai_Job)
    if !kai_ok(t,call,"revert") {return}
    reverted:=kai_job_wait(s)
    testing.expectf(t,reverted.state=="done" && strings.contains(reverted.said,"Reverted commit "),"%v",reverted^)
    call,_=kai_call(s,api_kai_commit,&Api_Kai_Commit_Params{amend=true,description="said better"},Api_Kai_Committed)
    if !kai_ok(t,call,"kai.commit amend") {return}
    dropped:^Api_Kai_Dropped
    call,dropped=kai_call(s,api_kai_drop,&Api_Kai_Drop_Params{commit="@-"},Api_Kai_Dropped)
    if kai_ok(t,call,"drop") {testing.expect(t,strings.contains(dropped.said,"(said better)"),dropped.said)}
}

// A method that asks the team's server asks it off the frames: its first call
// returns while the request runs, a call that arrives meanwhile waits its
// turn, one in a batch is refused, and each reads its own answer when it is
// called again.
@(test)
editor_kai_team_methods_ask_the_server_off_the_frames :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"kai-team-asks-server") {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"kai-team-asks");if k==nil {return}
    s:=&k.s
    testing.expect_value(t,kai_enable(s),"")
    if !kai_test_profile(t,s,"ana","mac") {return}
    if _,made:=kai_test_team(t,s,&sv);!made {return}
    kai_team:=s.kai.team
    x:=Api_Kai_Invite_Params{team="studio",role="reader"}
    y:=Api_Kai_Token_Params{team="studio",scopes={"read"}}
    server:=new(api.Server,context.temp_allocator)
    first,invited:=kai_call_new(server,&x,Api_Kai_Invite)
    second,token:=kai_call_new(server,&y,Api_Kai_Token)
    api_kai_invite(s,&first)
    testing.expectf(t,first.waits && first.kept!=0 && !first.failed && invited.invite=="" && kai_team.secret_length==0,"kai.invite asks and returns before the server answered: %v %s",first.waits,first.error.message)
    api_kai_token(s,&second)
    testing.expectf(t,second.waits && second.kept==0 && !second.failed,"a call that arrives while a request runs waits its turn: %s",second.error.message)
    batched,_:=kai_call_new(server,&x,Api_Kai_Invite)
    batched.can_wait=false
    api_kai_invite(s,&batched)
    testing.expectf(t,batched.failed && strings.contains(batched.error.message,"request of its own"),"a call in a batch cannot wait for the server: %s",batched.error.message)
    kai_request_wait(s)
    first.waits,first.retry=false,true
    api_kai_invite(s,&first)
    testing.expectf(t,!first.waits && !first.failed && invited.invite!="" && len(invited.invites)==1,"called again, kai.invite gives the invite its request made: %v %s",invited^,first.error.message)
    second.waits,second.retry=false,true
    api_kai_token(s,&second)
    testing.expectf(t,second.waits && second.kept!=0 && second.kept!=first.kept,"its turn come, the other call asks: %s",second.error.message)
    kai_request_wait(s)
    second.waits=false
    api_kai_token(s,&second)
    testing.expectf(t,!second.waits && !second.failed && strings.has_prefix(token.token,remote.TOKEN_MARK) && len(token.tokens)==1,"and reads the token its own request made: %v %s",token^,second.error.message)
    // The request of a call whose Kai state closed meanwhile is gone, and the call says so.
    gone,_:=kai_call_new(server,&x,Api_Kai_Invite)
    gone.kept,gone.retry=first.kept,true
    api_kai_invite(s,&gone)
    testing.expectf(t,gone.failed && !gone.waits,"a call whose request is gone fails: %s",gone.error.message)
}

// A project in the team "studio" of sv, its files the pushed main, with its panel and its commands.
@(private="file")
kai_test_shared :: proc(t:^testing.T,k:^Kai_Fixture,ctx:^ui.Context,sv:^hub.Server,files:[]string,loc:=#caller_location) -> bool {
    s:=&k.s
    k.gui.ctx,k.gui.begun=ctx,true
    testing.expect_value(t,kai_enable(s),"",loc=loc)
    if !kai_test_profile(t,s,"ana","mac",loc) {return false}
    if _,made:=kai_test_team(t,s,sv,loc);!made {return false}
    for name in files {kai_write(t,s,fmt.tprintf("%s/%s",k.root,name),{0,1,2,3})}
    call,_:=kai_call(s,api_kai_push,&Api_Kai_Push_Params{description="first",team="studio",access="private"},Api_Kai_Job)
    if !kai_ok(t,call,"push",loc) {return false}
    job:=kai_job_wait(s)
    return testing.expectf(t,job.state=="done","the push is done: %v",job^,loc=loc)
}

// A branch of the team and one of this machine with the same name are told
// apart: the lists and the click name the team's <name>@remote, which goes onto
// its commit; alone, it goes by its name. Rows protect and remove branches,
// each its own; what asks the server or writes a folder is a job, which a
// call waits for and no batch asks.
@(test)
editor_kai_tells_a_branch_of_the_team_from_one_of_this_machine :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"kai-branch-names-server") {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"kai-branch-names");if k==nil {return}
    s:=&k.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    if !kai_test_shared(t,k,&ctx,&sv,{"a.txt"}) {return}
    // What of Kai says it destroys, kai.branch among them, no agent calls without the user.
    methods:=&api_state(s).server
    names:=AI_DELETING_TOOLS
    destructive:=0
    for &m in methods.methods[:methods.method_count] {
        if !strings.has_prefix(m.name,"kai.") || .Destructive not_in m.flags {continue}
        destructive+=1
        testing.expectf(t,slice.contains(names[:],m.name),"%s asks the user",m.name)
    }
    named:=api.method_find(methods,"kai.branch")
    testing.expect(t,destructive>0 && named!=nil && .Destructive in named.flags)
    branch :: proc(s:^Session,p:Api_Kai_Branches_Params) -> (api.Call,^Api_Kai_Branches) {
        p:=p
        return kai_call(s,api_kai_branches,&p,Api_Kai_Branches)
    }
    find :: proc(list:^Api_Kai_Branches,name:string) -> (b:Api_Kai_Branch,found:bool) {
        for x in list.branches {if x.name==name {return x,true}}
        return
    }
    row_of :: proc(s:^Session,name:string,shared:bool) -> int {
        if shared {
            for b,i in s.kai.team.view.shared {if b.name==name {return i}}
        } else {
            for b,i in s.kai.state.view.branches {if b.name==name {return i}}
        }
        return -1
    }

    // hero is pushed, and then this machine's goes on.
    call,list:=branch(s,{new="hero"})
    if !kai_ok(t,call,"new") {return}
    kai_write(t,s,fmt.tprintf("%s/hero.txt",k.root),transmute([]u8)string("one\n"))
    call,_=kai_call(s,api_kai_push,&Api_Kai_Push_Params{description="the hero"},Api_Kai_Job)
    if !kai_ok(t,call,"push hero") {return}
    if job:=kai_job_wait(s);!testing.expectf(t,job.state=="done","%v",job^) {return}
    kai_write(t,s,fmt.tprintf("%s/hero.txt",k.root),transmute([]u8)string("two\n"))
    if said,ok:=kai_commit_checked(s,"the hero again");!testing.expect(t,ok,said) {return}
    call,list=branch(s,{})
    ours,has_ours:=find(list,"hero")
    theirs,has_theirs:=find(list,"hero@remote")
    testing.expectf(t,has_ours && has_theirs && !ours.shared && theirs.shared && ours.commit!=theirs.commit,"%v",list^)
    testing.expectf(t,strings.contains(kai_shared_names(s,s.kai.team.view.shared[row_of(s,"hero",true)].target),"hero@remote"),"the log names it too")

    // The click names the team's, and that is where it goes.
    s.kai.state.tab=.Changes
    // The commit goes up by itself, and the tab says so while it does.
    started:=time.tick_now()
    for {
        _,_,pending:=ka.backup_pending(&s.store,&s.kai.team.machine,k.root)
        state,_,_:=kai_watch_backup(&s.kai.team.watch)
        if !pending && state==.None {break}
        if !testing.expect(t,kai_tick(s,nil,started),"the commit is backed up") {return}
    }
    kai_panel_still(t,s);kai_panel_still(t,s)
    kai_panel_stable(t,s,"Changes with a shared branch")
    asked :: proc(t:^testing.T,s:^Session,scope:string,index:int,button:string) -> (method,params:string) {
        api_state(s).commands.asked_count=0
        ctx:=s.gui.ctx
        if !ui.popup_is_open(ctx,ui.id(ctx,"kai_branches")) {
            if !kai_panel_click(t,s,ui.id(ctx,"kai_branch_select")) {return}
            kai_panel_still(t,s)
        }
        rect,_:=ui.widget_rect(ctx,kai_row_id(ctx,{{scope,index}},"row"))
        for _ in 0..<2 {kai_panel_still(t,s,{size={900,900},pointer=ui.rect_center(rect)})}
        if button!="row" {kai_panel_stable_at(t,s,ui.rect_center(rect),button)}
        if !kai_panel_click(t,s,kai_row_id(ctx,{{scope,index}},button)) {return}
        testing.expectf(t,api_state(s).commands.asked_count==1,"%s of a %s asks one thing",button,scope)
        method,params=kai_panel_asked(s)
        api_state(s).commands.asked_count=0
        return
    }
    method,params:=asked(t,s,"shared",row_of(s,"hero",true),"row")
    testing.expectf(t,method=="kai.switch" && params==`{"to":"hero@remote"}`,"%s %s",method,params)
    call,_=kai_call(s,api_kai_switch,&Api_Kai_Switch_Params{to="hero@remote"},Api_Kai_Switched)
    if !kai_ok(t,call,"switch") {return}
    testing.expect_value(t,s.kai.state.view.parent_revision,s.kai.team.view.shared[row_of(s,"hero",true)].target)
    call,_=kai_call(s,api_kai_switch,&Api_Kai_Switch_Params{to="main"},Api_Kai_Switched)
    if !kai_ok(t,call,"switch back") {return}

    // Each row protects and removes its own; main offers neither.
    kai_panel_still(t,s)
    Row :: struct {shared:bool,button,want:string}
    for x in ([?]Row{{false,"protect",`{"protect":"hero"}`},{false,"end",`{"remove":"hero"}`},{true,"protect",`{"protect":"hero","remote":true}`},{true,"end",`{"remove":"hero","remote":true}`}}) {
        method,params=asked(t,s,x.shared?"shared":"branch",row_of(s,"hero",x.shared),x.button)
        testing.expectf(t,method=="kai.branch" && params==x.want,"%s: %s %s",x.want,method,params)
    }
    for shared in ([?]bool{false,true}) {
        id:=kai_row_id(&ctx,{{shared?"shared":"branch",row_of(s,"main",shared)}},"row")
        rect,_:=ui.widget_rect(&ctx,id)
        for _ in 0..<2 {kai_panel_still(t,s,{size={900,900},pointer=ui.rect_center(rect)})}
        _,has_protect:=ui.widget_rect(&ctx,kai_row_id(&ctx,{{shared?"shared":"branch",row_of(s,"main",shared)}},"protect"))
        testing.expect(t,!has_protect,"main offers no protection")
    }
    call,list=branch(s,{protect="hero"})
    ours,_=find(list,"hero");theirs,_=find(list,"hero@remote")
    testing.expectf(t,!call.failed && ours.protected && !theirs.protected,"%s %v",call.error.message,list^)
    call,list=branch(s,{protect="hero",remote=true})
    theirs,_=find(list,"hero@remote")
    testing.expectf(t,!call.failed && theirs.protected,"%s %v",call.error.message,list^)
    call,_=branch(s,{remove="hero",remote=true,force=true})
    testing.expect(t,call.failed,"nobody removes a protected branch of the team")
    for x in ([?]Api_Kai_Branches_Params{{protect="main",remote=true},{remote=true},{remove="hero",force=true},{protect="hero@remote"},{unprotect="nope"},{protect="a",unprotect="b"},{protect="hero",remote=true,force=true}}) {
        call,_=branch(s,x)
        testing.expectf(t,call.failed && call.error.code==api.INVALID_PARAMS,"%v: %s",x,call.error.message)
    }
    call,_=branch(s,{unprotect="hero"})
    testing.expect(t,!call.failed,call.error.message)

    // A removal runs off the frames, and no batch asks it.
    server:=new(api.Server,context.temp_allocator)
    p:=Api_Kai_Branches_Params{remove="hero"}
    batched,_:=kai_call_new(server,&p,Api_Kai_Branches)
    batched.can_wait=false
    api_kai_branches(s,&batched)
    testing.expectf(t,batched.failed && strings.contains(batched.error.message,"request of its own"),"%s",batched.error.message)
    removal,removed:=kai_call_new(server,&p,Api_Kai_Branches)
    api_kai_branches(s,&removal)
    if !testing.expectf(t,removal.waits && removal.kept!=0 && kai_job_holds_project(s) && s.kai.team.job.kind==.Branch_Remove,"the removal is a job: %s",removal.error.message) {return}
    kai_job_end(&s.kai.team.job)
    kai_poll(s)
    removal.waits,removal.retry=false,true
    api_kai_branches(s,&removal)
    _,has_ours=find(removed,"hero@remote")
    alone,has_alone:=find(removed,"hero")
    testing.expectf(t,!removal.failed && strings.contains(removed.said,"Removed branch hero") && !has_ours && has_alone && alone.shared,"the team's goes by its name once it is alone: %s %v",removal.error.message,removed^)
    kai_panel_still(t,s);kai_panel_still(t,s)
    method,params=asked(t,s,"shared",row_of(s,"hero",true),"row")
    testing.expectf(t,params==`{"to":"hero"}`,"%s %s",method,params)

    // What a strip heads with names no branch the job may not be on.
    job:Kai_Job
    for kind in Kai_Job_Kind {
        for state in ([?]Kai_Job_State{.Running,.Done,.Failed,.Cancelled}) {
            job.kind=kind
            title:[96]u8
            text:=kai_job_title(&job,state,title[:])
            testing.expectf(t,kind==.None || text!="" && !strings.contains(text,"main"),"%v %v: %q",kind,state,text)
        }
    }
}

// A frame with the pointer at rest allocates nothing either.
@(private="file")
kai_panel_stable_at :: proc(t:^testing.T,s:^Session,at:[2]f32,what:string,loc:=#caller_location) {
    heap:mem.Tracking_Allocator
    mem.tracking_allocator_init(&heap,context.allocator);defer mem.tracking_allocator_destroy(&heap)
    {
        context.allocator=mem.tracking_allocator(&heap)
        kai_panel_still(t,s,{size={900,900},pointer=at},loc)
    }
    testing.expectf(t,heap.total_allocation_count==0,"%s: a frame on a row allocates nothing (%d)",what,heap.total_allocation_count,loc=loc)
}

// A refused lock never restores a file without a choice, including a later external save.
@(test)
editor_kai_preserves_edits_when_locks_are_refused :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"kai-lock-refused-server") {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"kai-lock-refused");if k==nil {return}
    s:=&k.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    if !kai_test_shared(t,k,&ctx,&sv,{"art.bin","mine.bin","old.bin"}) {return}
    content :: proc(k:^Kai_Fixture,name:string) -> string {
        bytes,_:=os.read_entire_file(fmt.tprintf("%s/%s",k.root,name),context.temp_allocator)
        return string(bytes)
    }
    toast :: proc(s:^Session) -> string {return string(s.toast[:s.toast_length])}
    FIRST :: "\x00\x01\x02\x03"
    EDIT :: "\x00edited"

    // old.bin has a change of before the lock: it is locked by this device, released, and then another takes it.
    kai_write(t,s,fmt.tprintf("%s/old.bin",k.root),transmute([]u8)string("\x00before"))
    kai_request_wait(s)
    call,_:=kai_call(s,api_kai_lock,&Api_Kai_Lock_Params{release=true},Api_Kai_Locks)
    if !kai_ok(t,call,"release") {return}

    // bob@pc locks two of the files.
    _,invite:=kai_call(s,api_kai_invite,&Api_Kai_Invite_Params{team="studio",role="writer"},Api_Kai_Invite)
    other_store,oe:=store.open(base.test_folder(t,"kai-lock-refused-other"))
    if !testing.expect_value(t,oe,store.Error.None) {return}
    defer store.close(&other_store)
    other:remote.Machine
    if !testing.expect_value(t,remote.machine_open(&other,&other_store),vcs.Error.None) {return}
    defer remote.machine_close(&other)
    testing.expect_value(t,remote.machine_profile_set(&other,"bob","pc"),vcs.Error.None)
    _,je:=remote.machine_invite_redeem(&other,kai_server_text(&sv),invite.invite,"bob","bob","pc")
    if !testing.expectf(t,je==.None,"bob joins: %s",other.why) {return}
    w:=kai_workspace(s)
    main,_:=vcs.commit_get(w.repo.s,s.kai.state.view.parent_revision,context.temp_allocator)
    {
        se:remote.Session
        if !testing.expect_value(t,remote.machine_connect(&other,&se),vcs.Error.None) {return}
        defer remote.session_close(&se)
        for name in ([?]string{"art.bin","old.bin"}) {
            entry,_:=vcs.tree_entry(w.repo.s,main.tree,name)
            if !testing.expect_value(t,remote.lock_set(&se,s.kai.team.view.link.repo,name,entry.address,false),vcs.Error.None) {return}
        }
    }

    // A second file changing never allows an automatic restore.
    kai_write(t,s,fmt.tprintf("%s/mine.bin",k.root),transmute([]u8)string(EDIT))
    kai_request_wait(s)
    kai_write(t,s,fmt.tprintf("%s/art.bin",k.root),transmute([]u8)string(EDIT))
    kai_request_wait(s)
    kai_touched(s,fmt.tprintf("%s/mine.bin",k.root))
    kai_poll(s)
    testing.expect_value(t,toast(s),"art.bin is locked by bob@pc")
    testing.expect_value(t,content(k,"art.bin"),EDIT)

    s.kai.state.touched_at-=2*KAI_QUIET
    kai_poll(s);kai_poll(s)
    testing.expect_value(t,content(k,"art.bin"),EDIT)
    testing.expect_value(t,content(k,"mine.bin"),EDIT)
    testing.expect_value(t,content(k,"old.bin"),"\x00before")
    guarded:=&s.kai.state.merges["art.bin"]
    testing.expect(t,guarded.state==.Blocked && guarded.edited && !guarded.keep)
    testing.expect(t,kai_asset_lockable(s,"art.bin") && s.kai.team.view.asset_locks["mine.bin"])
    mine_badge,has_badge:=s.kai.team.view.asset_locks["art.bin"]
    testing.expect(t,has_badge && !mine_badge)
    holder,_:=kai_lock_of(s,"art.bin")
    testing.expect(t,holder!="" && kai_asset_holder(s,"art.bin")==holder && kai_asset_holder(s,"mine.bin")=="you")
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    kai_panel_still(t,s)
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_keep",0)) {return}
    kai_write(t,s,fmt.tprintf("%s/art.bin",k.root),transmute([]u8)string("\x00again"))
    testing.expect(t,s.kai.state.merges["art.bin"].keep && !kai_request_busy(s))
    message,_,_:=kai_restore(s,s.kai.state.view.parent_revision,{"art.bin"})
    testing.expect_value(t,message,"")
    testing.expect_value(t,content(k,"art.bin"),FIRST)
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/art.bin",k.root),transmute([]u8)string(EDIT))==nil)
    kai_touched_relative(s,"art.bin")
    testing.expect_value(t,kai_snapshot(s),"")
    kai_request_wait(s)
    kai_poll(s)
    testing.expect_value(t,content(k,"art.bin"),EDIT)
    guarded=&s.kai.state.merges["art.bin"]
    testing.expect(t,guarded.state==.Blocked && !guarded.edited && !guarded.keep)
    kai_panel_still(t,s)
    _,prompted:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_keep",0))
    testing.expect(t,!prompted,"a directory watch event never opens an editor discard prompt")
    message,_,_=kai_restore(s,s.kai.state.view.parent_revision,{"mine.bin"})
    testing.expect_value(t,message,"")
    kai_request_wait(s)
    _,mine:=kai_lock_of(s,"mine.bin")
    testing.expect(t,!mine,"discarding to the merge base releases our lock")
    testing.expect_value(t,content(k,"art.bin"),EDIT)
    testing.expect_value(t,content(k,"old.bin"),"\x00before")
}

@(test)
editor_kai_branch_discard_keeps_unpushed_lock :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"kai-lock-branch-server") {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"kai-lock-branch");if k==nil {return}
    s:=&k.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    if !kai_test_shared(t,k,&ctx,&sv,{"art.bin","next.bin","free.bin"}) {return}
    if message,_:=kai_branch(s,"art");!testing.expect_value(t,message,"") {return}
    path:=fmt.tprintf("%s/art.bin",k.root)
    kai_write(t,s,path,{0,7})
    kai_request_wait(s)
    if message,ok:=kai_commit_checked(s,"Unpushed");!testing.expect(t,ok,message) {return}
    kai_write(t,s,path,{0,8})
    kai_request_wait(s)
    message,_,_:=kai_restore(s,s.kai.state.view.parent_revision,{"art.bin"})
    testing.expect_value(t,message,"")
    kai_request_wait(s)
    _,mine:=kai_lock_of(s,"art.bin")
    testing.expect(t,mine,"the parent still differs from the merge base with main")
    st:=s.kai.state
    paths:=[]string{"art.bin","next.bin","free.bin"}
    for name in paths[1:] {st.merges[strings.clone(name)]={state=.Asked}}
    kai_locks_settle(s,&Kai_Request{asked={kind=.Lock,paths=paths,edited=true},
        results={.None,.Stale,.Unreachable}})
    testing.expect(t,st.merges["art.bin"].state==.Held && st.merges["next.bin"].state==.Stale &&
        st.merges["free.bin"].state==.Retry)
    kai_lock_retry(st)
    testing.expect(t,st.merges["next.bin"].state==.Apart && st.merges["free.bin"].state==.Apart)
}

@(test)
editor_kai_stale_lock_does_not_skip_the_next_file :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"kai-lock-batch-server") {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"kai-lock-batch");if k==nil {return}
    s:=&k.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    if !kai_test_shared(t,k,&ctx,&sv,{"a.bin","b.bin"}) {return}
    if message,_:=kai_branch(s,"art");!testing.expect_value(t,message,"") {return}
    machine:=&s.kai.team.machine
    other:=base.test_folder(t,"kai-lock-batch-main")
    _,ce:=ka.project_clone_folder(&s.store,machine,other,s.kai.team.view.link.repo)
    if !testing.expectf(t,ce==.None,"second workspace: %s",machine.why) {return}
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/a.bin",other),{0,9})==nil)
    _,_,pe:=ka.project_push_folder(&s.store,machine,other)
    if !testing.expectf(t,pe==.None,"new main: %s",machine.why) {return}
    for name in ([2]string{"a.bin","b.bin"}) {
        testing.expect(t,os.write_entire_file(fmt.tprintf("%s/%s",k.root,name),{0,7})==nil)
        kai_touched_relative(s,name)
    }
    testing.expect_value(t,kai_snapshot(s),"")
    kai_request_wait(s)
    st:=s.kai.state
    testing.expect_value(t,st.merges["a.bin"].state,Kai_Merge_State.Stale)
    target,_:=remote.machine_branch(machine,s.kai.team.view.link.repo,vcs.BRANCH_DEFAULT)
    remote_tip:=false
    for row in st.view.rows {
        if row.revision==target {remote_tip=slice.contains(row.tags,"main@remote")}
    }
    testing.expect(t,remote_tip && st.view.rows[0].working)
    resolved,err:=ka.revision_resolve(&st.project,machine,ka.hex(target[:]))
    testing.expect(t,err==.None && resolved==target,"a fetched remote revision is selectable")
    _,mine:=kai_lock_of(s,"b.bin")
    testing.expect(t,mine,"the later path is locked even when the first is stale")
    kai_read(s)
    testing.expect_value(t,st.merges["a.bin"].state,Kai_Merge_State.Stale)
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    kai_panel_still(t,s)
    if !kai_panel_click(t,s,kai_row_id(&ctx,{{"a.bin",0}},"lock_action")) {return}
    method,params:=kai_panel_asked(s)
    testing.expect(t,method=="kai.pull" && params==`{"target":"main"}`)
}

@(test)
editor_kai_history_graph_connects_a_fork_and_merge :: proc(t:^testing.T) {
    rows:=[]Kai_Row{{revision={0=1},parents={{0=2},{0=3}}},{revision={0=2},parents={{0=4}}},
        {revision={0=3},parents={{0=4}}},{revision={0=4}}}
    rails:[4]Kai_Rail
    testing.expect_value(t,kai_graph(rows,rails[:]),2)
    testing.expect(t,rails[0].outgoing==3 && rails[1].through==2 && rails[2].lane==1 &&
        rails[2].outgoing==1 && rails[3].incoming==1 && rails[3].outgoing==0)
}

// The team methods refuse what does not fit and say why; kai.token makes a
// token shown once, lists it and drops it.
@(test)
editor_kai_team_methods_refuse_hostile_params :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"kai-team-hostile-server") {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"kai-team-hostile");if k==nil {return}
    s:=&k.s
    testing.expect_value(t,kai_enable(s),"")
    profiles:=[]Api_Kai_Team_Params{{name="",device="mac"},{name="ana",device=""},{name=strings.repeat("x",200,context.temp_allocator),device="mac"},{name="a\xff",device="mac"}}
    for &p in profiles {
        call,_:=kai_call(s,api_kai_team,&p,Api_Kai_Teams)
        testing.expectf(t,call.failed,"%q %q",p.name,p.device)
    }
    if !kai_test_profile(t,s,"ana","mac") {return}
    if _,made:=kai_test_team(t,s,&sv);!made {return}
    call:api.Call
    teams:=[]Api_Kai_Team_Params{{new="x",team="studio"},{new="x",device="foo"}}
    for &x in teams {
        call,_=kai_call(s,api_kai_team,&x,Api_Kai_Teams)
        testing.expectf(t,call.failed,"%v",x)
    }
    members:=[]Api_Kai_Member_Params{{team="studio",member="nobody",role="admin"},{team="studio",member="mac",role="boss"},{team="nowhere",member="mac",role="admin"},{team="studio",member="mac"},{team="studio",member="mac",role="admin",remove=true}}
    for &x in members {
        call,_=kai_call(s,api_kai_member,&x,Api_Kai_Teams)
        testing.expectf(t,call.failed,"%v",x)
    }
    repos:=[]Api_Kai_Repo_Params{{team="studio",remove=true},{team="studio",repository="nothing",remove=true},{team="studio",repository="nothing"},{team="studio",access="everyone"},{team="studio",repository="x",access="private",remove=true}}
    for &x in repos {
        call,_=kai_call(s,api_kai_repo,&x,Api_Kai_Teams)
        testing.expectf(t,call.failed,"%v",x)
    }
    invites:=[]Api_Kai_Invite_Params{{team="nowhere"},{team="studio",role="boss"},{team="studio",person="bob"},{team="studio",role="writer",hours=10000},{team="studio",remove="zzzz"},{team="studio",role="writer",remove="abcd"}}
    for &x in invites {
        call,_=kai_call(s,api_kai_invite,&x,Api_Kai_Invite)
        testing.expectf(t,call.failed,"%v",x)
    }
    tokens:=[]Api_Kai_Token_Params{{team="studio",scopes={"write"}},{team="studio",label="ci"},{team="studio",scopes={"read"},days=400},{team="studio",remove="0000"},{team="studio",scopes={"read"},remove="0000"}}
    for &x in tokens {
        call,_=kai_call(s,api_kai_token,&x,Api_Kai_Token)
        testing.expectf(t,call.failed,"%v",x)
    }
    make_token:=Api_Kai_Token_Params{team="studio",scopes={"read","cache-read"},label="ci"}
    token:^Api_Kai_Token
    call,token=kai_call(s,api_kai_token,&make_token,Api_Kai_Token)
    if !kai_ok(t,call,"token") {return}
    if !testing.expectf(t,strings.has_prefix(token.token,remote.TOKEN_MARK) && len(token.tokens)==1 && token.tokens[0].name=="ci" && len(token.tokens[0].scopes)==2 && token.tokens[0].expires_seconds>0,"a token is shown once and listed: %v",token^) {return}
    drop:=Api_Kai_Token_Params{team="studio",remove=strings.clone(token.tokens[0].id,context.temp_allocator)}
    call,token=kai_call(s,api_kai_token,&drop,Api_Kai_Token)
    testing.expectf(t,!call.failed && len(token.tokens)==0,"a removed token is gone: %s",call.error.message)
    joins:=[]Api_Kai_Join_Params{{invite="kai8!!!"},{invite="kai8aaaa"},{invite=""}}
    for &x in joins {
        call,_=kai_call(s,api_kai_join,&x,Api_Kai_Joined)
        testing.expectf(t,call.failed,"%q",x.invite)
    }
    pushes:=[]Api_Kai_Push_Params{{access="listed"},{team="studio",access="everyone"}}
    for &x in pushes {
        call,_=kai_call(s,api_kai_push,&x,Api_Kai_Job)
        testing.expectf(t,call.failed,"%v",x)
    }
    // A clone names its team and repository; a project in no team pulls nothing.
    clones:=[]Api_Kai_Clone_Params{{team="studio",repository="nothing"},{team="nowhere",repository="game"},{team="studio"},{folder="elsewhere"}}
    for &x in clones {
        call,_=kai_call(s,api_kai_clone,&x,Api_Kai_Job)
        testing.expectf(t,call.failed,"%v",x)
    }
    pulls:=[]Api_Kai_Pull_Params{{},{target="zzzzzz"}}
    for &x in pulls {
        call,_=kai_call(s,api_kai_pull,&x,Api_Kai_Job)
        testing.expectf(t,call.failed,"%v",x)
    }
    locks:=[]Api_Kai_Lock_Params{{force=true},{files={"a.txt"},force=true},{release=true},{files={"../x"}},{files={"a\\b"}},{files={"a.txt"}}}
    for &x in locks {
        call,_=kai_call(s,api_kai_lock,&x,Api_Kai_Locks)
        testing.expectf(t,call.failed,"%v",x)
    }
    // One verb of kai.branch per call.
    branches:=[]Api_Kai_Branches_Params{{new="a",remove="b"},{new="a b"},{remove="main"},{remove="nope"},{folder="x"},{close="main"},{remove="side",force=true}}
    for &x in branches {
        call,_=kai_call(s,api_kai_branches,&x,Api_Kai_Branches)
        testing.expectf(t,call.failed && call.error.code==api.INVALID_PARAMS,"%v: %s",x,call.error.message)
    }
    // One opens in a folder of its own and closes from here.
    if said,ok:=kai_commit_checked(s,"first");!testing.expect(t,ok,said) {return}
    beside:=strings.concatenate({k.root,"-side"},context.temp_allocator)
    listed:^Api_Kai_Branches
    call,listed=kai_call(s,api_kai_branches,&Api_Kai_Branches_Params{new="side",folder=beside},Api_Kai_Branches)
    if !kai_ok(t,call,"a branch in another folder") {return}
    testing.expectf(t,len(listed.branches)==2 && listed.branches[1].name=="side" && listed.branches[1].folder==beside,"%v",listed^)
    call,listed=kai_call(s,api_kai_branches,&Api_Kai_Branches_Params{close="side"},Api_Kai_Branches)
    testing.expectf(t,!call.failed && listed.branches[1].folder=="" && !os.exists(beside),"%s %v",call.error.message,listed^)
}

// A job holds the open project's workspace only while it runs, and a pull
// into a folder that folder: done, cancelled or ended with the Kai state, another editor opens
// the folder at once. A Kai state that did not open opens when an action
// asks again, never at a frame.
@(test)
editor_kai_jobs_and_team_leave_nothing_held :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"kai-pull-lock-server") {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"kai-pull-lock");if k==nil {return}
    s:=&k.s
    // The device key cannot be read: a folder stands where its file goes.
    identity:=strings.concatenate({s.store.root,"/",vcs.IDENTITY_FILE},context.temp_allocator)
    os.remove(identity)
    testing.expect(t,os.make_directory(identity)==nil,"a folder blocks the key")
    kai_team_open(s)
    if !testing.expect(t,s.kai.team!=nil && s.kai.team.status==.Closed && s.kai.team.why_length>0,"the team does not open and says why") {return}
    testing.expect(t,os.remove(identity)==nil,"the folder goes")
    kai_team_open(s)
    testing.expect_value(t,s.kai.team.status,Kai_Team_Status.Closed)
    machine,message:=kai_team_of(s)
    testing.expectf(t,machine!=nil && s.kai.team.status!=.Closed,"an action opens it again: %s",message)

    testing.expect_value(t,kai_enable(s),"")
    if !kai_test_profile(t,s,"ana","mac") {return}
    if _,made:=kai_test_team(t,s,&sv);!made {return}
    kai_write(t,s,fmt.tprintf("%s/a.txt",k.root),transmute([]u8)string("a\n"))
    push:=Api_Kai_Push_Params{team="studio",access="private"}
    call,_:=kai_call(s,api_kai_push,&push,Api_Kai_Job)
    if !kai_ok(t,call,"push") {return}
    testing.expectf(t,kai_workspace(s)==nil && strings.contains(kai_missing(s),"Pushing"),"while the job runs the workspace is its own: %s",kai_missing(s))
    call,_=kai_call(s,api_kai_push,&Api_Kai_Push_Params{},Api_Kai_Job)
    testing.expect(t,call.failed,"one job at a time")
    job:=kai_job_wait(s)
    if !testing.expectf(t,job.state=="done","the push is done: %v",job^) {return}
    testing.expect(t,kai_workspace(s)!=nil,"the workspace comes back once the job is taken back")
    _,teams:=kai_call(s,api_kai_team,&Api_Kai_Team_Params{},Api_Kai_Teams)
    repository:=strings.clone(teams.teams[0].repositories[0].name,context.temp_allocator)
    parent:=base.test_folder(t,"kai-pull-lock-folder")
    Case :: struct {name:string,end:proc(s:^Session)}
    cases:=[]Case{
        {"done",proc(s:^Session) {kai_job_wait(s)}},
        {"cancelled",proc(s:^Session) {kai_job_cancel(s);kai_job_wait(s)}},
        {"ended with the Kai state",proc(s:^Session) {kai_team_close(s)}},
    }
    for c,i in cases {
        folder:=fmt.tprintf("%s/%d",parent,i)
        clone:=Api_Kai_Clone_Params{team="studio",repository=repository,folder=folder}
        call,_=kai_call(s,api_kai_clone,&clone,Api_Kai_Job)
        if !kai_ok(t,call,c.name) {return}
        c.end(s)
        testing.expectf(t,s.kai.team==nil || !kai_job_busy(&s.kai.team.job),"%s: the job is over",c.name)
        other:ka.Project
        e:=ka.project_open(&other,folder,&s.store)
        testing.expectf(t,e==.None || i>0 && e!=.Locked,"%s: nothing holds the folder once the job is over: %v",c.name,e)
        if e==.None {ka.project_close(&other)}
    }
}

// Kai stays off until kai.init, or Enable Kai in the Kai tab, makes the
// project a workspace; it then opens with the project.
@(test)
editor_kai_is_optional_until_enabled :: proc(t:^testing.T) {
    k:=kai_fixture(t,"kai-optional");if k==nil {return}
    s:=&k.s
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    k.gui.ctx,k.gui.begun=&ctx,true
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    notes:=fmt.tprintf("%s/notes.txt",k.root)
    testing.expect(t,os.write_entire_file(notes,transmute([]u8)string("one"))==nil)

    kai_open(s)
    kai_poll(s)
    testing.expect(t,kai_workspace(s)==nil && !ka.project_exists(k.root),"opening makes no workspace")
    testing.expect(t,!os.exists(fmt.tprintf("%s/%s",s.store.root,vcs.IDENTITY_FILE)),"nor this machine's identity")
    testing.expect_value(t,s.kai.error,vcs.Error.Missing)
    testing.expect(t,strings.contains(kai_missing(s),"does not use version control"),kai_missing(s))

    // The editor edits as ever; what would record history says why it does not.
    made:=entity_create(s,{name="Lamp",named=true})
    prefab_fixture_step(&k.f)
    testing.expect(t,api_entity(edited_world(s),api_entity_id(edited_world(s),made))!=core.NONE,"the edit is made")
    kai_touched(s,notes)
    testing.expect(t,strings.contains(kai_snapshot(s),"does not use version control"))
    call,_:=kai_call(s,api_kai_status,&Api_Kai_Status_Params{},Api_Kai_Status)
    testing.expectf(t,call.failed && strings.contains(call.error.message,"kai.init"),"%s",call.error.message)
    kai_poll(s)
    testing.expect(t,!ka.project_exists(k.root),"nothing made a workspace")

    // The tab offers Enable Kai, which asks kai.init.
    kai_panel_still(t,s)
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_enable")) {return}
    method,params:=kai_panel_asked(s)
    testing.expectf(t,method=="kai.init" && params=="{}","%s %s",method,params)
    api_state(s).commands.asked_count=0
    testing.expect(t,!ka.project_exists(k.root),"the button only asks")

    // A project that holds another workspace is made none, and names it.
    held:=fmt.tprintf("%s/plugins/inner/%s",k.root,vcs.STATE_FOLDER)
    testing.expect(t,os.make_directory_all(held)==nil && os.write_entire_file(fmt.tprintf("%s/workspace",held),[]u8{1})==nil)
    call,_=kai_call(s,api_kai_init,&Api_Kai_Init_Params{},Api_Kai_Init)
    testing.expectf(t,call.failed && strings.contains(call.error.message,"plugins/inner") && !ka.project_exists(k.root),"%s",call.error.message)
    testing.expect(t,os.remove_all(fmt.tprintf("%s/plugins",k.root))==nil)

    // Without a store kai.init says where Kai keeps the commits.
    store_root:=s.store.root
    s.store.root=""
    call,_=kai_call(s,api_kai_init,&Api_Kai_Init_Params{},Api_Kai_Init)
    testing.expectf(t,call.failed && strings.contains(call.error.message,"--store"),"%s",call.error.message)
    s.store.root=store_root

    // kai.init makes the workspace whose first commit holds the files; once.
    init:^Api_Kai_Init
    call,init=kai_call(s,api_kai_init,&Api_Kai_Init_Params{},Api_Kai_Init)
    if !kai_ok(t,call,"kai.init") {return}
    w:=kai_workspace(s)
    if !testing.expect(t,w!=nil && ka.project_exists(k.root) && init.commit!="") {return}
    testing.expect(t,strings.contains(kai_paths(w,vcs.repo_working(&w.repo)),"notes.txt"),"the first commit holds the files")
    testing.expect(t,strings.contains(kai_nested(fmt.tprintf("%s/inner",k.root)),"inside the Kai workspace at"),"nor is a project inside it made one")
    call,_=kai_call(s,api_kai_init,&Api_Kai_Init_Params{},Api_Kai_Init)
    testing.expectf(t,call.failed && strings.contains(call.error.message,"already"),"%s",call.error.message)
    kai_panel_still(t,s)

    // The next editor on the project opens it: a close lets it be tried again.
    kai_close(s)
    testing.expect_value(t,s.kai.status,Kai_Workspace_Status.Untried)
    kai_open(s)
    testing.expect(t,kai_workspace(s)!=nil && s.kai.error==.None,"the workspace opens with the project")
    first:=vcs.repo_working(&kai_workspace(s).repo)

    // With another store the workspace does not open; the tab offers a fresh
    // history, which kai.init with reset starts in place.
    kai_close(s)
    mine:=s.store
    other,oe:=store.open(base.test_folder(t,"kai-optional-other-store"))
    if !testing.expect_value(t,oe,store.Error.None) {return}
    s.store=other
    defer {kai_close(s);store.close(&s.store);s.store=mine}
    kai_open(s)
    testing.expect_value(t,s.kai.error,vcs.Error.Other_Store)
    call,_=kai_call(s,api_kai_init,&Api_Kai_Init_Params{},Api_Kai_Init)
    testing.expect(t,call.failed,"without reset kai.init keeps the workspace")
    kai_panel_still(t,s)
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_reset")) {return}
    method,params=kai_panel_asked(s)
    testing.expectf(t,method=="kai.init" && params==`{"reset":true}`,"%s %s",method,params)
    call,init=kai_call(s,api_kai_init,&Api_Kai_Init_Params{reset=true},Api_Kai_Init)
    if !kai_ok(t,call,"kai.init reset") {return}
    w=kai_workspace(s)
    testing.expect(t,w!=nil && s.kai.error==.None && vcs.repo_working(&w.repo)!=first,"a new history opens in place")
}

// kai.status, kai.log, kai.commit, kai.undo, kai.redo, kai.restore,
// kai.resolve, kai.clean and the backup through the API, with what each
// refuses of its params; kai.log reads and records nothing.
@(test)
editor_kai_methods_record_read_and_settle_the_working_copy :: proc(t:^testing.T) {
    k:=kai_fixture(t,"kai-methods");if k==nil {return}
    s:=&k.s
    a:=fmt.tprintf("%s/a.txt",k.root)
    testing.expect(t,os.write_entire_file(a,transmute([]u8)string("one\n"))==nil)
    testing.expect_value(t,kai_enable(s),"")
    w:=kai_workspace(s)
    if !testing.expect(t,w!=nil) {return}
    origin:=vcs.repo_working(&w.repo)

    // kai.status records a file written behind the editor's back.
    testing.expect_value(t,kai_stand(s,nil,""),"")
    testing.expect(t,os.write_entire_file(a,transmute([]u8)string("two\n"))==nil)
    call,status:=kai_call(s,api_kai_status,&Api_Kai_Status_Params{},Api_Kai_Status)
    if !kai_ok(t,call,"kai.status") {return}
    testing.expectf(t,status.commit!="" && len(status.files)==1 && status.files[0].path=="a.txt" && status.files[0].change=="M" && len(status.conflicts)==0,"%v",status^)

    // kai.log records nothing: a file written since stays out of the history.
    testing.expect(t,os.write_entire_file(a,transmute([]u8)string("three\n"))==nil)
    kai_touched(s,a)
    op:=w.repo.op
    logged:^Api_Kai_Log
    call,logged=kai_call(s,api_kai_log,&Api_Kai_Log_Params{},Api_Kai_Log)
    if !kai_ok(t,call,"kai.log") {return}
    testing.expect(t,w.repo.op==op,"kai.log ran no operation")
    // The first commit, which holds the project's files, then the working copy on it: who wrote each, when and on what.
    if !testing.expectf(t,len(logged.commits)==2 && logged.commits[0].working && logged.commits[0].commit==status.commit,"%v",logged.commits) {return}
    testing.expectf(t,logged.commits[0].author!="" && len(logged.commits[0].time)==len("2026-01-01 10:00") && len(logged.commits[0].parents)==1 && logged.commits[0].parents[0]==logged.commits[1].commit,"a row says who wrote it, when and on what: %v",logged.commits[0])
    testing.expect(t,os.write_entire_file(a,transmute([]u8)string("two\n"))==nil)

    // kai.commit with describe describes a commit, kai.undo takes that back and
    // kai.redo does it again; kai.log with ops lists what each takes.
    describe:=Api_Kai_Commit_Params{describe="@",description="edit a"}
    described:^Api_Kai_Committed
    call,described=kai_call(s,api_kai_commit,&describe,Api_Kai_Committed)
    if !kai_ok(t,call,"kai.commit describe") {return}
    testing.expect_value(t,described.commit,status.commit)
    testing.expect_value(t,s.kai.state.view.description,"edit a")
    undone:^Api_Kai_Undone
    call,undone=kai_call(s,api_kai_undo,&Api_Kai_Undo_Params{},Api_Kai_Undone)
    if !kai_ok(t,call,"kai.undo") {return}
    testing.expect(t,undone.undone!="" && undone.steps==1 && !undone.pushed && s.kai.state.view.description=="","the description is taken back")
    call,status=kai_call(s,api_kai_status,&Api_Kai_Status_Params{},Api_Kai_Status)
    testing.expect(t,!call.failed && status.redo,"kai.status says a redo is there")
    call,logged=kai_call(s,api_kai_log,&Api_Kai_Log_Params{ops=true,limit=3},Api_Kai_Log)
    if !kai_ok(t,call,"kai.log ops") {return}
    testing.expectf(t,len(logged.operations)==3 && logged.operations[1].undone && strings.contains(logged.operations[1].description,"describe") && logged.operations[0].id!="","the operations, newest first, the one undone marked: %v",logged.operations)
    call,undone=kai_call(s,api_kai_redo,&Api_Kai_Redo_Params{},Api_Kai_Undone)
    if !kai_ok(t,call,"kai.redo") {return}
    testing.expect(t,undone.steps==1 && s.kai.state.view.description=="edit a","the description is back")
    call,_=kai_call(s,api_kai_redo,&Api_Kai_Redo_Params{},Api_Kai_Undone)
    testing.expectf(t,call.failed && call.error.code==api.NOT_NOW,"nothing is left to redo: %s",call.error.message)
    // Undo to an operation: every operation since it.
    call,undone=kai_call(s,api_kai_undo,&Api_Kai_Undo_Params{to=strings.clone(logged.operations[2].id,context.temp_allocator)},Api_Kai_Undone)
    if !kai_ok(t,call,"kai.undo to") {return}
    testing.expect(t,s.kai.state.view.description=="","an undo to an operation takes back what came after it")

    // kai.restore gives the working copy the files of its parent.
    restore:=Api_Kai_Restore_Params{from="@-"}
    restored:^Api_Kai_Restored
    call,restored=kai_call(s,api_kai_restore,&restore,Api_Kai_Restored)
    if !kai_ok(t,call,"kai.restore") {return}
    data,_:=os.read_entire_file(a,context.temp_allocator)
    testing.expect(t,restored.ok && string(data)=="one\n")
    wrong:=Api_Kai_Restore_Params{from="zzzzzz"}
    call,_=kai_call(s,api_kai_restore,&wrong,Api_Kai_Restored)
    testing.expect(t,call.failed && call.error.code==api.INVALID_PARAMS)
    op=w.repo.op
    kai_refused(t,"restore of a path neither commit holds",kai_call(s,api_kai_restore,&Api_Kai_Restore_Params{from="@-",files={"nope.txt"}},Api_Kai_Restored))
    kai_refused(t,"restore of a path with an empty part",kai_call(s,api_kai_restore,&Api_Kai_Restore_Params{from="@-",files={"a/"}},Api_Kai_Restored))
    testing.expect(t,w.repo.op==op,"a refused restore ran no operation")

    // What each method refuses of its params.
    kai_refused(t,"switch to nothing",kai_call(s,api_kai_switch,&Api_Kai_Switch_Params{},Api_Kai_Switched))
    kai_refused(t,"switch to no commit",kai_call(s,api_kai_switch,&Api_Kai_Switch_Params{to="zzzzzz"},Api_Kai_Switched))
    kai_refused(t,"undo of steps and to",kai_call(s,api_kai_undo,&Api_Kai_Undo_Params{steps=1,to="abcd"},Api_Kai_Undone))
    kai_refused(t,"amend and split",kai_call(s,api_kai_commit,&Api_Kai_Commit_Params{amend=true,split="@"},Api_Kai_Committed))
    kai_refused(t,"describe with no description",kai_call(s,api_kai_commit,&Api_Kai_Commit_Params{describe="@"},Api_Kai_Committed))
    kai_refused(t,"a side with no file",kai_call(s,api_kai_resolve,&Api_Kai_Resolve_Params{whole="ours"},Api_Kai_Conflicts))
    kai_refused(t,"a side and mark",kai_call(s,api_kai_resolve,&Api_Kai_Resolve_Params{file="a.txt",whole="ours",mark=true},Api_Kai_Conflicts))
    kai_refused(t,"all with no side",kai_call(s,api_kai_resolve,&Api_Kai_Resolve_Params{all=true},Api_Kai_Conflicts))
    call,_=kai_call(s,api_kai_undo,&Api_Kai_Undo_Params{to="zzzz"},Api_Kai_Undone)
    testing.expectf(t,call.failed,"undo to no operation: %s",call.error.message)

    // Ours and theirs change the same line on the origin: their merge is a conflict.
    kai_write(t,s,a,transmute([]u8)string("ours\n"))
    ours:=vcs.repo_working(&w.repo)
    parents:=[1]vcs.Revision{origin}
    testing.expect_value(t,kai_stand(s,parents[:],""),"")
    kai_write(t,s,a,transmute([]u8)string("theirs\n"))
    theirs:=vcs.repo_working(&w.repo)
    both:=[2]vcs.Revision{ours,theirs}
    testing.expect_value(t,kai_stand(s,both[:],"merge"),"")
    conflicts:^Api_Kai_Conflicts
    call,conflicts=kai_call(s,api_kai_resolve,&Api_Kai_Resolve_Params{},Api_Kai_Conflicts)
    if !kai_ok(t,call,"kai.resolve lists") {return}
    if !testing.expectf(t,len(conflicts.files)==1 && conflicts.files[0].path=="a.txt" && !conflicts.files[0].asset,"%v",conflicts.files) {return}
    call,status=kai_call(s,api_kai_status,&Api_Kai_Status_Params{},Api_Kai_Status)
    testing.expectf(t,!call.failed && len(status.conflicts)==1 && status.conflicts[0]=="a.txt" && len(status.files)>0 && status.files[0].change=="C","kai.status shows the conflict: %v",status^)

    // kai.resolve with a file alone lists it and changes nothing.
    op=w.repo.op
    call,conflicts=kai_call(s,api_kai_resolve,&Api_Kai_Resolve_Params{file="a.txt"},Api_Kai_Conflicts)
    testing.expectf(t,!call.failed && conflicts.resolved==0 && len(conflicts.files)==1 && len(w.state.conflicts)==1 && w.repo.op==op,"a file alone is listed, not resolved: %s",call.error.message)
    kai_refused(t,"fields of a file that is no asset",kai_call(s,api_kai_resolve,&Api_Kai_Resolve_Params{file="a.txt",theirs={"x"}},Api_Kai_Conflicts))

    // kai.resolve refuses what is no side, then takes theirs whole.
    bad:=Api_Kai_Resolve_Params{file="a.txt",whole="maybe"}
    call,_=kai_call(s,api_kai_resolve,&bad,Api_Kai_Conflicts)
    testing.expect(t,call.failed && call.error.code==api.INVALID_PARAMS)
    nowhere:=Api_Kai_Resolve_Params{file="b.txt",whole="ours"}
    call,_=kai_call(s,api_kai_resolve,&nowhere,Api_Kai_Conflicts)
    testing.expectf(t,call.failed && strings.contains(call.error.message,"not in conflict"),"%s",call.error.message)
    resolve:=Api_Kai_Resolve_Params{file="a.txt",whole="theirs"}
    call,conflicts=kai_call(s,api_kai_resolve,&resolve,Api_Kai_Conflicts)
    if !kai_ok(t,call,"kai.resolve") {return}
    testing.expect(t,conflicts.resolved==1 && len(conflicts.files)==0 && len(w.state.conflicts)==0,"kai.resolve says what it resolved and what is left")
    data,_=os.read_entire_file(a,context.temp_allocator)
    testing.expect_value(t,string(data),"theirs\n")

    // kai.clean sweeps the store and leaves the working copy as it is.
    working:=vcs.repo_working(&w.repo)
    cleaned:^Api_Kai_Cleaned
    call,cleaned=kai_call(s,api_kai_clean,&Kai_None{},Api_Kai_Cleaned)
    if !kai_ok(t,call,"kai.clean") {return}
    testing.expect(t,cleaned.freed>=0 && vcs.repo_working(&w.repo)==working)

    // In no team: kai.status says so and no job ran; what needs a team says why.
    call,status=kai_call(s,api_kai_status,&Api_Kai_Status_Params{},Api_Kai_Status)
    testing.expectf(t,!call.failed && status.sync=="unlinked" && status.job.state=="none" && len(status.locks)==0,"%v",status^)
    testing.expect_value(t,status.backup,"none")

    // kai.status says a file that left one path for another with its bytes as one move.
    testing.expect_value(t,kai_stand(s,nil,""),"")
    testing.expect(t,os.rename(a,fmt.tprintf("%s/b.txt",k.root))==nil)
    call,status=kai_call(s,api_kai_status,&Api_Kai_Status_Params{},Api_Kai_Status)
    testing.expectf(t,!call.failed && len(status.files)==1 && status.files[0].change=="R" && status.files[0].path=="b.txt" && status.files[0].from=="a.txt","%v",status.files)
}

// kai.status with ignored lists what the workspace leaves out with each
// line as written, by path; a list that does not read fails every call that
// records with its line, and between frames the editor says it once.
@(test)
editor_kai_says_what_the_list_leaves_out_and_why_it_refuses :: proc(t:^testing.T) {
    k:=kai_fixture(t,"kai-ignored");if k==nil {return}
    s:=&k.s
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/a.txt",k.root),transmute([]u8)string("one\n"))==nil)
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/.env",k.root),transmute([]u8)string("TOKEN=1\n"))==nil)
    testing.expect(t,os.make_directory_all(fmt.tprintf("%s/web/node_modules",k.root))==nil)
    testing.expect(t,os.write_entire_file(fmt.tprintf("%s/web/node_modules/x.js",k.root),transmute([]u8)string("x\n"))==nil)
    testing.expect_value(t,kai_enable(s),"")
    if !testing.expect(t,kai_workspace(s)!=nil) {return}

    call,status:=kai_call(s,api_kai_status,&Api_Kai_Status_Params{ignored=true},Api_Kai_Status)
    if !kai_ok(t,call,"kai.status with ignored") {return}
    said:=make([dynamic]string,context.temp_allocator)
    for x in status.ignored {
        if x.line>0 {append(&said,fmt.tprintf("%s=%s",x.path,x.protected))}
    }
    testing.expect_value(t,strings.join(said[:]," ",context.temp_allocator),".env=.env web/node_modules/=node_modules/")
    testing.expect(t,status.recorded,"the files are recorded as always")

    list:=fmt.tprintf("%s/%s",k.root,vcs.IGNORE_FILE)
    testing.expect(t,os.write_entire_file(list,transmute([]u8)string(".env\n!keep.txt\n"))==nil)
    for ignored in ([2]bool{false,true}) {
        params:=Api_Kai_Status_Params{ignored=ignored}
        call,_=kai_call(s,api_kai_status,&params,Api_Kai_Status)
        testing.expectf(t,call.failed && strings.has_prefix(call.error.message,"line 2 of .kaiignore holds a line that begins with !") && strings.has_suffix(call.error.message,"change that line"),"%v: %s",ignored,call.error.message)
    }
    st:=s.kai.state
    for poll in 0..<2 {
        s.toast_length=0
        kai_touched(s,list)
        st.touched_at=-1e9
        kai_poll(s)
        toast:=string(s.toast[:s.toast_length])
        if poll==0 {
            testing.expectf(t,strings.has_prefix(toast,"Kai records nothing: line 2 of .kaiignore"),"the editor says why it records nothing: %q",toast)
        } else {
            testing.expectf(t,toast=="","it says it once: %q",toast)
        }
    }
    testing.expect(t,os.write_entire_file(list,transmute([]u8)string(".env\n"))==nil)
    kai_touched(s,list)
    st.touched_at=-1e9
    kai_poll(s)
    testing.expect(t,!st.refused,"a list that reads records again")
}

@(test)
editor_kai_login_push_and_pull_a_personal_project :: proc(t:^testing.T) {
    sv:hub.Server
    if !kai_server_open(t,&sv,"kai-personal-server") {return}
    defer hub.server_stop(&sv)
    k:=kai_fixture(t,"kai-personal");if k==nil {return}
    s:=&k.s
    testing.expect_value(t,kai_enable(s),"")
    if !kai_test_profile(t,s,"Ana","Mac") {return}
    if !kai_test_account(t,s,&sv) {return}
    kai_write(t,s,fmt.tprintf("%s/a.txt",k.root),transmute([]u8)string("personal"))
    call,_:=kai_call(s,api_kai_push,&Api_Kai_Push_Params{description="first push"},Api_Kai_Job)
    if !kai_ok(t,call,"push") {return}
    job:=kai_job_wait(s)
    if !testing.expectf(t,job.state=="done","personal push: %v",job^) {return}
    team:=s.kai.team
    if !testing.expect(t,len(team.view.repositories)==1 && len(team.view.teams)==0) {return}
    r:=team.view.repositories[0]
    testing.expect(t,r.repo.linked && r.repo.id==team.view.link.repo && r.owner=="@ana" && r.repo.size!=nil)
    ctx:ui.Context
    if !testing.expect(t,test_ui_init(&ctx,{})) {return}
    defer ui.context_destroy(&ctx)
    k.gui.ctx,k.gui.begun=&ctx,true
    if !test_commands_open(t,s,&k.editor.api) {return}
    defer test_commands_close(s)
    for tab in Kai_Tab {
        kai_tab_set(s,tab)
        kai_panel_stable(t,s,"Personal")
        _,has_web:=ui.widget_rect(&ctx,ui.id(&ctx,"account_web"))
        testing.expect(t,has_web)
    }
    _,has_add:=ui.widget_rect(&ctx,ui.id(&ctx,"kai_add"))
    testing.expect(t,has_add && team.view.owner=="@ana" && team.view.team<0)
    testing.expect(t,strings.has_prefix(team.view.repository,"@ana/"))
    testing.expect(t,strings.has_prefix(s.kai.state.view.rows[1].note,"@ana · "))
    testing.expect_value(t,s.kai.state.view.rows[1].title,"first push")
    id:=s.kai.state.view.rows[1].id
    testing.expect_value(t,kai_display_message(s.kai.state,fmt.tprintf("commit %s is shared",id)),
        "commit first push is shared")
    doc,e:=remote.machine_repo(&team.machine,r.repo.id)
    testing.expect(t,e==.None && doc.owner==authority.user_owner(team.machine.user_id) && doc.visibility==.Private)
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_access",1)) {return}
    method,params:=kai_panel_asked(s)
    testing.expect(t,method=="kai.repo" && strings.contains(params,`"access":"public"`))
    if !kai_panel_click(t,s,ui.id(&ctx,"kai_repo_invite")) {return}
    kai_request_wait(s)
    testing.expect(t,team.secret_length>0 && team.secret_team=={})
    doc,e=remote.machine_repo(&team.machine,team.view.link.repo)
    testing.expect(t,e==.None && len(doc.invites)==1 && doc.invites[0].role==.Writer)
    call,_=kai_call(s,api_kai_pull,&Api_Kai_Pull_Params{},Api_Kai_Job)
    if !kai_ok(t,call,"pull") {return}
    testing.expect_value(t,kai_job_wait(s).state,"done")
}
