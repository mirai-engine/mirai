package hub

import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// What a sweep of the server must keep whatever happens around it: each test
// is one order of events, made to happen with the pauses of the server or
// with the clock the sweep is given.

// A ref that moves after the sweep read the refs of its repository, and
// before it sweeps the store, keeps all it reaches: the sweep takes nothing
// of what a ref names by the time it ends.
@(test)
a_ref_moved_during_the_mark_keeps_what_it_reaches :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-mark")
    pauses:Pauses
    sv:Server
    if !rig_start(t,&sv,folder,{sweep_reclaim=true,pauses=&pauses}) {return}
    stopped:=false
    defer if !stopped {server_stop(&sv)}
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer if !stopped {machine_close(&a)}
    org,repo,_:=rig_org(t,&a)
    first:=rig_change(t,&a.s,&a.identity,{{"a.txt","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,first,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,repo,"main",{},first)
    testing.expect(t,me==.None && m.held==first,"main is published")
    // What second reaches is on the server, and no ref names it yet.
    second:=rig_change(t,&a.s,&a.identity,{{"a.txt","two"},{"big.bin",rig_noise(512<<10)}},{first})
    testing.expect_value(t,remote.push(&a.l,&a.s,org,repo,second,{first}),kai.Error.None)

    pause_arm(&pauses,.Sweep_Roots)
    sweeper:=thread.create_and_start_with_poly_data(&sv,proc(sv:^Server) {
        server_sweep(sv)
        kai.thread_end()
    })
    defer thread.destroy(sweeper)
    reached:=testing.expect(t,pause_reached(&pauses,.Sweep_Roots),"the sweep waits once it read the refs")
    if reached {
        m,me=remote.bookmark_move(&a.l,org,repo,"main",first,second)
        testing.expectf(t,me==.None && m.held==second,"main moves while the sweep marks: %v, %d objects lacking",me,m.lacking)
    }
    pause_release(&pauses,.Sweep_Roots)
    thread.join(sweeper)
    machine_close(&a)
    server_stop(&sv)
    stopped=true
    verify_clean(t,folder)
}

// An upload that takes longer than the store's grace loses nothing it sent:
// a sweep in the middle of it, when what it sent first is older than the
// grace and no ref names it yet, leaves it there, and the head that names it
// once the rest arrived finds it whole.
@(test)
an_upload_longer_than_the_grace_completes :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-upload")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    stopped:=false
    defer if !stopped {server_stop(&sv)}
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer if !stopped {machine_close(&a)}
    org,repo,_:=rig_org(t,&a)
    revision:=rig_change(t,&a.s,&a.identity,{{"big.bin",rig_noise(2<<20)},{"a.txt","one"}})
    chunks:=rig_chunks(t,&a.s,revision)
    half:=len(chunks)/2
    testing.expect_value(t,remote.put(&a.l,&a.s,org,repo,chunks[:half]),kai.Error.None)
    swept:=server_sweep(&sv,time.time_add(time.now(),store.GRACE+time.Minute))
    testing.expectf(t,swept.stores==1,"the sweep in the middle of the upload ran to its end: %v",swept)
    testing.expect_value(t,remote.put(&a.l,&a.s,org,repo,chunks[half:]),kai.Error.None)
    m,me:=remote.head_set(&a.l,org,repo,revision)
    testing.expectf(t,me==.None && m.lacking==0 && m.held==revision,"the head names the upload once its rest arrived: %v, %d objects lacking",me,m.lacking)
    machine_close(&a)
    server_stop(&sv)
    stopped=true
    verify_clean(t,folder)
}

// A sweep that cannot read an object a ref reaches does not know what is
// under it, so it reclaims nothing: the files of a folder whose record the
// disk lost stay on the server, however old they are.
@(test)
a_sweep_reclaims_nothing_under_an_unreadable_object :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-unreadable")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {
        server_stop(&sv)
        return
    }
    org,repo,_:=rig_org(t,&a)
    revision:=rig_change(t,&a.s,&a.identity,{{"art/big.bin",rig_noise(1<<20)},{"art/notes.txt","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,revision,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,repo,"main",{},revision)
    testing.expect(t,me==.None && m.held==revision,"main is published")
    span:=kai.span_make()
    kai.span_history(&a.s,&span,{revision})
    change,_:=kai.change_get(&a.s,revision,context.temp_allocator)
    repo_root:=strings.clone(org_store_root(&sv,org,repo),context.temp_allocator)
    machine_close(&a)
    server_stop(&sv)
    if !testing.expect_value(t,len(span.folders),2) || !testing.expect_value(t,len(span.files),2) {return}
    art:=span.folders[0]==change.tree?span.folders[1]:span.folders[0]

    // The record of art/ does not read any more; its files are whole.
    if !chunk_damage(t,repo_root,art) {return}
    files_whole :: proc(t:^testing.T,root:string,revision:kai.Revision,art:store.Hash,files:[]store.Hash,what:string) {
        s,e:=store.open(root)
        if !testing.expect_value(t,e,store.Error.None) {return}
        defer store.close(&s)
        span:=kai.span_make()
        kai.span_history(&s,&span,{revision})
        testing.expectf(t,len(span.missing)==1 && span.missing[0]==art,"%s: the folder is what main reaches and does not read: %v",what,span.missing[:])
        scratch:=kai.scratch_make()
        for file in files {testing.expectf(t,kai.object_whole(&s,file,scratch),"%s: a file under the folder that does not read is on the server",what)}
    }
    files_whole(t,repo_root,revision,art,span.files[:],"before the sweep")
    if !rig_start(t,&sv,folder) {return}
    swept:=server_sweep(&sv,time.time_add(time.now(),store.GRACE+time.Minute))
    server_stop(&sv)
    testing.expectf(t,swept.stores==1,"the sweep ran to its end: %v",swept)
    files_whole(t,repo_root,revision,art,span.files[:],"after the sweep")
}
