package client

import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai/authority"
import "mirai:kai/remote"
import vcs "mirai:kai"
import "mirai:store"

// A second machine, Bo@desk, in the team of y with a clone of its project.
@(private)
teamed_second :: proc(t:^testing.T,y:^Teamed_Solo,b:^Solo) -> bool {
    folder:=strings.concatenate({y.x.root,"-bo"},context.temp_allocator)
    e:store.Error
    b.s,e=store.open(strings.concatenate({folder,"/store"},context.temp_allocator))
    if !testing.expect_value(t,e,store.Error.None) {return false}
    if !testing.expect_value(t,remote.machine_open(&b.m,&b.s),vcs.Error.None) {return false}
    remote.machine_profile_set(&b.m,"Bo","desk")
    invite,ie:=remote.machine_invite(&y.x.m,y.link.team,.Writer,"Bo")
    testing.expect_value(t,ie,vcs.Error.None)
    if _,je:=remote.machine_join(&b.m,invite);!testing.expectf(t,je==.None,"join: %s",b.m.why) {return false}
    b.root=strings.concatenate({folder,"/game"},context.temp_allocator)
    _,ce:=project_clone_folder(&b.s,&b.m,b.root,y.link.team,y.link.repo)
    if !testing.expectf(t,ce==.None,"clone: %s",b.m.why) {return false}
    return testing.expect_value(t,project_open(&b.p,b.root,&b.s),vcs.Error.None)
}

@(private="file")
kept_refs :: proc(y:^Teamed_Solo) -> authority.Refs {
    refs,_:=authority.refs_kept(y.sv.backing,y.link.team,y.link.repo)
    return refs
}

// What is not committed goes to the server as a head of the device and from
// there into another machine's working copy: no branch moves, nothing is
// committed on either, and one undo gives back what the other machine had.
@(test)
uncommitted_work_goes_to_another_machine_and_an_undo_takes_it_back :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-wip") {return}
    a:=&y.x
    b:Solo
    defer solo_close(&b)
    if !teamed_second(t,&y,&b) {return}

    revision,_,e:=wip_push(&a.p,&a.m)
    refs:=kept_refs(&y)
    testing.expectf(t,e==.None && revision=={} && len(refs.heads)==0,"no change, nothing sent: %v %s",e,a.m.why)
    _,e=wip_pull(&b.p,&b.m,"Ana@laptop",nil)
    testing.expectf(t,e==.Missing && b.m.why!="","nobody backed up: %v",e)

    write(t,a.root,"a.txt","ANA\ntwo\nthree\nfour\nfive\n")
    first:vcs.Revision
    first,_,e=wip_push(&a.p,&a.m)
    testing.expectf(t,e==.None && first!={},"push: %v %s",e,a.m.why)
    write(t,a.root,"new.txt","new\n")
    revision,_,e=wip_push(&a.p,&a.m)
    testing.expectf(t,e==.None && revision!=first,"push again: %v %s",e,a.m.why)
    refs=kept_refs(&y)
    testing.expectf(t,len(refs.heads)==1 && refs.heads[0].target==revision,"the newer takes the place of the older: %d",len(refs.heads))
    testing.expect(t,authority.refs_branch(&refs,"main")==y.first,"the team's main stays")
    working,_:=vcs.commit_get(&a.s,vcs.repo_working(&a.p.workspace.repo),context.temp_allocator)
    testing.expect(t,working.parents[0]==y.first && working.description=="" && len(working.attachments)==0,"nothing was committed")
    sent,_:=vcs.commit_get(&a.s,revision,context.temp_allocator)
    testing.expect(t,sent.id==working.id && sent.tree==working.tree && sent.written<working.written && len(sent.attachments)==1 && sent.attachments[0].type==vcs.ATTACHED_WIP,"what went up says what it is")
    testing.expect(t,solo_stands(a,"main")==y.first,"nor did the branch here move")

    // Edited since, it is still what the working copy goes on with.
    write(t,a.root,"new.txt","newer\n")
    snapshot(&a.p.workspace)
    list:=make([dynamic]Head_View,context.temp_allocator)
    testing.expect_value(t,heads(&a.p,&a.m,&list),vcs.Error.None)
    testing.expectf(t,len(list)==1 && !list[0].abandoned,"%v",list)

    MINE :: "one\ntwo\nthree\nfour\nBO\n"
    write(t,b.root,"a.txt",MINE)
    write(t,b.root,"mine.txt","mine\n")
    changed:=make([dynamic]string,context.temp_allocator)
    pulled:Pulled
    pulled,e=wip_pull(&b.p,&b.m,"Ana@laptop",&changed)
    if !testing.expectf(t,e==.None && pulled.conflicts==0 && !pulled.up_to_date,"pull: %v %s",e,b.m.why) {return}
    testing.expect_value(t,read_text(b.root,"a.txt"),"ANA\ntwo\nthree\nfour\nBO\n")
    testing.expect_value(t,read_text(b.root,"new.txt"),"new\n")
    testing.expect_value(t,read_text(b.root,"mine.txt"),"mine\n")
    testing.expect_value(t,len(changed),2)
    c,_:=vcs.commit_get(&b.s,vcs.repo_working(&b.p.workspace.repo),context.temp_allocator)
    testing.expect(t,len(c.parents)==1 && c.parents[0]==y.first && c.description=="" && len(c.attachments)==0,"it is not committed here either")
    testing.expect(t,len(c.coauthors)==1 && c.coauthors[0]==a.m.identity.key,"who made it is named")
    pulled,e=wip_pull(&b.p,&b.m,"Ana@laptop",nil)
    testing.expectf(t,e==.None && pulled.up_to_date,"it holds it already: %v",pulled)

    _,e=undo(&b.p.workspace,&b.m,1,"",nil)
    testing.expect_value(t,e,vcs.Error.None)
    there:=os.exists(strings.concatenate({b.root,"/new.txt"},context.temp_allocator))
    testing.expect(t,read_text(b.root,"a.txt")==MINE && read_text(b.root,"mine.txt")=="mine\n" && !there,"an undo gives back what was here")

    // Both on one line: a conflict, which an undo takes back too.
    OTHER :: "bo\ntwo\nthree\nfour\nfive\n"
    write(t,b.root,"a.txt",OTHER)
    pulled,e=wip_pull(&b.p,&b.m,"Ana@laptop",nil)
    testing.expectf(t,e==.None && pulled.conflicts==1,"%v %v",e,pulled)
    _,e=wip_pull(&b.p,&b.m,"Ana@laptop",nil)
    testing.expect_value(t,e,vcs.Error.Invalid_Argument)
    _,e=undo(&b.p.workspace,&b.m,1,"",nil)
    testing.expect(t,e==.None && read_text(b.root,"a.txt")==OTHER && len(b.p.workspace.state.conflicts)==0)

    // Its commit takes the place of the backup, and work over a commit nobody
    // published is not torn from it.
    committed:=solo_commit(t,a,"committed")
    l,line,pending:=backup_pending(&a.s,&a.m,a.root)
    testing.expect(t,pending && line==committed)
    _,e=backup(&a.s,&a.m,l,line)
    refs=kept_refs(&y)
    testing.expectf(t,e==.None && len(refs.heads)==1 && refs.heads[0].target==committed,"%v %d",e,len(refs.heads))
    write(t,a.root,"new.txt","over it\n")
    _,_,e=wip_push(&a.p,&a.m)
    testing.expect_value(t,e,vcs.Error.None)
    before:=vcs.repo_working(&b.p.workspace.repo)
    _,e=wip_pull(&b.p,&b.m,"Ana@laptop",nil)
    testing.expectf(t,e==.Stale && strings.contains(b.m.why,"pull") && vcs.repo_working(&b.p.workspace.repo)==before,"%v %s",e,b.m.why)
    _,_,e=publish(&a.p,&a.m,{closing="published"},nil)
    refs=kept_refs(&y)
    testing.expectf(t,e==.None && len(refs.heads)==0,"what is published is backed up by its branch: %v %d",e,len(refs.heads))
}

// A name of a branch finds no uncommitted work and none of a branch hides a
// machine's, and neither is a commit a machine backed up taken for it.
@(test)
uncommitted_work_is_no_branch_and_no_commit :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-wip-names") {return}
    a:=&y.x
    b:Solo
    defer solo_close(&b)
    if !teamed_second(t,&y,&b) {return}
    committed:=solo_commit_of(t,a,"b.txt","committed\n")
    l,line,_:=backup_pending(&a.s,&a.m,a.root)
    _,e:=backup(&a.s,&a.m,l,line)
    testing.expectf(t,e==.None && line==committed,"backup: %s",a.m.why)
    for name in ([]string{"main","Ana@laptop","Ana","@"}) {
        before:=vcs.repo_working(&b.p.workspace.repo)
        _,e=wip_pull(&b.p,&b.m,name,nil)
        testing.expectf(t,e==.Missing && vcs.repo_working(&b.p.workspace.repo)==before,"%s: %v",name,e)
        testing.expectf(t,strings.contains(b.m.why,"backed up commits")==(name=="Ana@laptop"),"%s: %s",name,b.m.why)
    }
    _,e=pull(&b.p,&b.m,"Ana@laptop",nil)
    testing.expectf(t,e==.None,"its commits: %s",b.m.why)
    // A branch another program named as the machine is.
    se:remote.Session
    if !testing.expect_value(t,remote.machine_connect(&a.m,l.team,&se),vcs.Error.None) {return}
    defer remote.session_close(&se)
    _,e=remote.branch_move(&se,l.team,l.repo,"Ana@laptop",{},y.first)
    testing.expect_value(t,e,vcs.Error.None)
    write(t,a.root,"a.txt","ANA\n")
    _,_,e=wip_push(&a.p,&a.m)
    testing.expectf(t,e==.None,"push: %s",a.m.why)
    _,e=wip_pull(&b.p,&b.m,"Ana@laptop",nil)
    testing.expectf(t,e==.None && read_text(b.root,"a.txt")=="ANA\n","%v %s",e,b.m.why)
}

@(private="file")
solo_commit_of :: proc(t:^testing.T,x:^Solo,path,text:string) -> vcs.Revision {
    write(t,x.root,path,text)
    return solo_commit(t,x,path)
}

// With nothing to send, what went up before of changes that were dropped, or
// that a commit holds now, is on the server no more.
@(test)
a_push_of_no_changes_ends_the_older_ones :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-wip-end") {return}
    x:=&y.x
    for committed in ([]bool{false,true}) {
        write(t,x.root,"a.txt",committed?"kept\n":"dropped\n")
        _,_,e:=wip_push(&x.p,&x.m)
        testing.expectf(t,e==.None,"push: %s",x.m.why)
        made:vcs.Revision
        if committed {made=solo_commit(t,x,"kept")} else {testing.expect_value(t,restore(&x.p.workspace,y.first,nil,nil),vcs.Error.None)}
        refs:=kept_refs(&y)
        testing.expect_value(t,len(refs.heads),1)
        for ended in ([]int{1,0}) {
            revision,published,pe:=wip_push(&x.p,&x.m)
            testing.expectf(t,pe==.None && revision=={} && published.ended==ended,"committed %v: %d ended, %v %s",committed,published.ended,pe,x.m.why)
        }
        refs=kept_refs(&y)
        testing.expectf(t,committed?len(refs.heads)==1 && refs.heads[0].target==made:len(refs.heads)==0,"committed %v: %d heads",committed,len(refs.heads))
    }
}

// Uncommitted work over a merge is what it did to the merge, and a partial
// workspace takes the files it wrote outside its list to the disk, merged with
// what was edited of them there.
@(test)
uncommitted_work_of_a_merge_comes_to_a_partial_workspace :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-wip-merge") {return}
    a:=&y.x
    LINES :: "1\n2\n3\n4\n5\n6\n7\n8\n9\n"
    for path in ([]string{"in/a.txt","out/b.txt"}) {write(t,a.root,path,LINES)}
    write(t,a.root,"out/a.txt","1\n2\n3\n4\n5\n6\nseven\n8\n9\n") // the bytes of no other file, which a store would share
    base,_,e:=publish(&a.p,&a.m,{closing="files"},nil)
    testing.expectf(t,e==.None,"publish: %s",a.m.why)
    edited :: proc(line,by:string) -> string {
        text,_:=strings.replace(LINES,line,by,1,context.temp_allocator)
        return text
    }
    // Two commits apart, both published, and the working copy merges them.
    other:=solo_commit_of(t,a,"out/a.txt","one\n2\n3\n4\n5\n6\nseven\n8\n9\n")
    _,_,e=publish(&a.p,&a.m,{},nil)
    testing.expectf(t,e==.None,"publish: %s",a.m.why)
    testing.expect_value(t,branch_new(&a.p,&a.m,"side"),vcs.Error.None)
    _,e=working_new(&a.p.workspace,{base},"",nil)
    testing.expect_value(t,e,vcs.Error.None)
    mine:=solo_commit_of(t,a,"out/a.txt","1\n2\n3\n4\n5\n6\nseven\n8\nnine\n")
    // The other machine takes their merge as it was published, so it has the
    // files of neither side of it nor of where they part.
    _,e=working_new(&a.p.workspace,{other,mine},"",nil)
    testing.expect_value(t,e,vcs.Error.None)
    _,_,e=publish(&a.p,&a.m,{closing="merged"},nil)
    testing.expectf(t,e==.None,"publish: %s",a.m.why)
    b:Solo
    defer solo_close(&b)
    if !teamed_second(t,&y,&b) {return}
    _,e=only_set(&b.p,&b.m,{"in"})
    testing.expect_value(t,e,vcs.Error.None)
    _,e=only_drop(&b.p,&b.m)
    testing.expect_value(t,e,vcs.Error.None)
    _,e=pull(&b.p,&b.m,"side",nil)
    testing.expectf(t,e==.None,"pull: %s",b.m.why)
    _,e=working_new(&a.p.workspace,{other,mine},"",nil)
    testing.expect_value(t,e,vcs.Error.None)
    testing.expect_value(t,read_text(a.root,"out/a.txt"),"one\n2\n3\n4\n5\n6\nseven\n8\nnine\n")
    MERGED :: "one\n2\n3\n4\nFIVE\n6\nseven\n8\nnine\n"
    write(t,a.root,"out/a.txt",MERGED)
    write(t,a.root,"out/b.txt",edited("1","ANA"))
    write(t,a.root,"in/a.txt",edited("5","five"))
    _,_,e=wip_push(&a.p,&a.m)
    testing.expectf(t,e==.None,"push: %s",a.m.why)
    write(t,b.root,"out/b.txt",edited("9","BO"))
    testing.expect(t,!os.exists(path_join(b.root,"out/a.txt")))
    pulled:Pulled
    pulled,e=wip_pull(&b.p,&b.m,"Ana@laptop",nil)
    if !testing.expectf(t,e==.None && pulled.conflicts==0,"%v %v: %s",e,pulled,b.m.why) {return}
    testing.expect_value(t,read_text(b.root,"out/b.txt"),strings.concatenate({"ANA\n",edited("9","BO")[2:]},context.temp_allocator))
    testing.expect_value(t,read_text(b.root,"in/a.txt"),edited("5","five"))
    testing.expect_value(t,read_text(b.root,"out/a.txt"),MERGED)
    status,se:=vcs.workspace_status(&b.p.workspace,context.temp_allocator)
    testing.expectf(t,se==.None && len(status.changes)==3,"what it wrote alone is changed: %v %v",se,status.changes)
}

// Changes a machine dropped come back to it from its own backup.
@(test)
a_machine_takes_back_its_own_uncommitted_work :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-wip-own") {return}
    x:=&y.x
    write(t,x.root,"a.txt","worked on\n")
    _,_,e:=wip_push(&x.p,&x.m)
    testing.expectf(t,e==.None,"push: %s",x.m.why)
    testing.expect_value(t,restore(&x.p.workspace,y.first,nil,nil),vcs.Error.None)
    testing.expect(t,read_text(x.root,"a.txt")!="worked on\n")
    _,e=wip_pull(&x.p,&x.m,"Ana@laptop",nil)
    testing.expectf(t,e==.None && read_text(x.root,"a.txt")=="worked on\n","%v %s",e,x.m.why)
}

@(private="file")
Watcher :: struct {
    m:^remote.Machine,
    l:remote.Link,
    once:bool,
    cancel:bool,
    branch,backup:int, // atomic
    error:vcs.Error,
}

@(private="file")
watcher_run :: proc(w:^Watcher) {
    defer vcs.thread_end()
    w.error=watch(w.m,w.l,w.once,proc(user:rawptr,x:Watch_Report) {
        w:=(^Watcher)(user)
        if x.event=="branch" && x.name=="main" && x.commit!="" && x.by=="Ana@laptop" {sync.atomic_add(&w.branch,1)}
        if x.event=="backup" && x.name=="Ana@laptop" && x.commit!="" {sync.atomic_add(&w.backup,1)}
    },w,&w.cancel)
}

// A watch tells what another machine publishes and backs up as it does, ends at
// the first with once, and without it when it is told to.
@(test)
a_watch_tells_what_moves :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-watch") {return}
    a:=&y.x
    b:Solo
    defer solo_close(&b)
    if !teamed_second(t,&y,&b) {return}
    l,_:=remote.machine_link_of(&b.m,b.p.workspace.repo.id)
    for once in ([]bool{false,true}) {
        w:=Watcher{m=&b.m,l=l,once=once}
        worker:=thread.create_and_start_with_poly_data(&w,watcher_run,context)
        if !testing.expect(t,worker!=nil) {return}
        // One that goes up before the watch read where all stands is not news to it.
        for i:=0;i<50 && !(sync.atomic_load(&w.branch)>0 && (once || sync.atomic_load(&w.backup)>0));i+=1 {
            write(t,a.root,"a.txt",strings.repeat("x",i+1+int(once)*100,context.temp_allocator))
            e:vcs.Error
            if i%2==0 {_,_,e=publish(&a.p,&a.m,{closing="moved"},nil)} else if !once {_,_,e=wip_push(&a.p,&a.m)}
            testing.expectf(t,e==.None,"%d: %s",i,a.m.why)
            for _ in 0..<20 {
                if once?thread.is_done(worker):sync.atomic_load(i%2==0?&w.branch:&w.backup)>0 {break}
                time.sleep(20*time.Millisecond)
            }
        }
        testing.expectf(t,sync.atomic_load(&w.branch)>0,"once %v: a publish is told",once)
        if !once {
            testing.expect(t,sync.atomic_load(&w.backup)>0,"a backup is told")
            sync.atomic_store(&w.cancel,true)
        }
        began:=time.tick_now()
        for !thread.is_done(worker) && time.tick_since(began)<10*time.Second {time.sleep(10*time.Millisecond)}
        if !testing.expect(t,thread.is_done(worker),"it ends") {sync.atomic_store(&w.cancel,true)}
        thread.join(worker)
        thread.destroy(worker)
        testing.expectf(t,w.error==.None,"%v %s",w.error,b.m.why)
    }
}

// Work whose only change is the code of a Nexus change goes up and comes down
// as any other, and is not taken for none.
@(test)
uncommitted_code_of_a_nexus_change_goes_as_work :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-wip-code") {return}
    a:=&y.x
    b:Solo
    defer solo_close(&b)
    if !teamed_second(t,&y,&b) {return}
    code_put :: proc(t:^testing.T,x:^Solo,text:string) -> vcs.Attachment {
        record,_:=store.put(&x.s,transmute([]u8)text)
        module,_:=vcs.folder_put(&x.s,{{name="m",kind=.File,address=record,size=u64(len(text)),files=1,id={0=1}}})
        code,e:=vcs.folder_put(&x.s,{{name="m-main",kind=.Folder,address=module.address,size=module.size,files=1}})
        testing.expect_value(t,e,vcs.Error.None)
        return {vcs.ATTACHED_NEXUS_CODE,code.address}
    }
    code:=code_put(t,a,"a declaration")
    _,e:=snapshot_authored(&a.p.workspace,nil,{code})
    testing.expect_value(t,e,vcs.Error.None)
    for _ in 0..<2 {
        revision,published,pe:=wip_push(&a.p,&a.m)
        refs:=kept_refs(&y)
        testing.expectf(t,pe==.None && revision!={} && published.ended==0 && len(refs.heads)==1,"push: %v %v %d %s",pe,published,len(refs.heads),a.m.why)
    }
    for up_to_date in ([]bool{false,true}) {
        pulled,pe:=wip_pull(&b.p,&b.m,wip_name(&a.p,&a.m),nil)
        testing.expectf(t,pe==.None && pulled.up_to_date==up_to_date,"pull: %v %v %s",pe,pulled,b.m.why)
        c,_:=vcs.commit_get(&b.s,vcs.repo_working(&b.p.workspace.repo),context.temp_allocator)
        testing.expectf(t,len(c.attachments)==1 && c.attachments[0]==code,"%v",c.attachments)
    }
    // Both changed it since: nothing is taken, and it is said.
    later:=code_put(t,a,"another declaration")
    w:=&a.p.workspace
    c,_:=vcs.commit_get(&a.s,vcs.repo_working(&w.repo),context.temp_allocator)
    c.attachments={later}
    rewritten,_:=vcs.commit_put(&a.s,&c,&w.repo.identity)
    testing.expect_value(t,vcs.repo_enter(&w.repo),vcs.Error.None)
    tx,te:=vcs.tx_begin(&w.repo)
    testing.expect_value(t,te,vcs.Error.None)
    testing.expect(t,vcs.tx_rewrite(&tx,vcs.repo_working(&w.repo),rewritten)==.None && vcs.tx_commit(&tx,.Snapshot,"code")==.None)
    vcs.repo_leave(&w.repo)
    _,_,e=wip_push(&a.p,&a.m)
    testing.expectf(t,e==.None,"push: %s",a.m.why)
    before:=vcs.repo_working(&b.p.workspace.repo)
    _,e=wip_pull(&b.p,&b.m,"Ana@laptop",nil)
    testing.expectf(t,e==.Code_Apart && strings.contains(b.m.why,"Nexus") && vcs.repo_working(&b.p.workspace.repo)==before,"%v %s",e,b.m.why)
}

// A machine is named by the start of its key though the team lists it, and
// what it backed up of other changes is told apart from none.
@(test)
uncommitted_work_is_found_by_the_key_of_its_machine :: proc(t:^testing.T) {
    y:Teamed_Solo
    defer teamed_close(&y)
    if !teamed_open(t,&y,"kai-wip-key") {return}
    a:=&y.x
    b:Solo
    defer solo_close(&b)
    if !teamed_second(t,&y,&b) {return}
    write(t,a.root,"a.txt","ANA\n")
    revision,_,e:=wip_push(&a.p,&a.m)
    testing.expectf(t,e==.None,"push: %s",a.m.why)
    testing.expect_value(t,wip_name(&a.p,&a.m),"Ana@laptop")
    key:=a.m.identity.key
    text:=hex(key[:])
    sent,_:=vcs.commit_get(&a.s,revision,context.temp_allocator)
    for c in ([]struct {name:string,found:bool}{
        {text[:8],true},{text,true},{strings.to_upper(text[:KEY_TEXT_MIN],context.temp_allocator),true},
        {strings.concatenate({text[:12],"/",commit_text(sent.id)},context.temp_allocator),true},
        {strings.concatenate({text[:12],"/zzzz"},context.temp_allocator),false},
        {text[:KEY_TEXT_MIN-1],false},{strings.concatenate({text[:8],"zz"},context.temp_allocator),false},{"",false},
    }) {
        pulled,pe:=wip_pull(&b.p,&b.m,c.name,nil)
        testing.expectf(t,(pe==.None)==c.found && (pe==.None || pe==.Missing),"%q: %v %v %s",c.name,pe,pulled,b.m.why)
        testing.expectf(t,read_text(b.root,"a.txt")==(c.found?"ANA\n":"one\ntwo\nthree\nfour\nfive\n"),"%q: %s",c.name,read_text(b.root,"a.txt"))
        if c.found {
            _,ue:=undo(&b.p.workspace,&b.m,1,"",nil)
            testing.expect_value(t,ue,vcs.Error.None)
        }
    }
    // The working copy goes on elsewhere with nothing in it: the older backup is of other changes.
    _,e=working_new(&a.p.workspace,{y.first},"",nil)
    testing.expect_value(t,e,vcs.Error.None)
    published:Published
    revision,published,e=wip_push(&a.p,&a.m)
    testing.expectf(t,e==.None && revision=={} && published.ended==0 && published.left==1,"%v %v",e,published)
}
