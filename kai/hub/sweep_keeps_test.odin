package hub

import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// What a sweep of the server must keep whatever happens around it: each test
// is one order of events, made to happen with the pauses of the server or
// with the clock the sweep is given.

// Leaves on the server what revision reaches with no ref to name it and no
// upload to keep it: the machine's head names it, then goes back to before.
@(private="file")
rig_loose :: proc(t:^testing.T,m:^Machine,org:kai.Org_Id,repo:kai.Repo_Id,revision,before:kai.Revision,loc:=#caller_location) {
    testing.expect_value(t,remote.push_head(&m.l,&m.s,org,repo,revision,{before}),kai.Error.None,loc)
    back,e:=remote.head_set(&m.l,org,repo,before)
    testing.expect(t,e==.None && back.held==before,"the head goes back",loc=loc)
}

// How many of the objects revision reaches the running server lacks; -1
// when it could not say.
@(private="file")
rig_lacking :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision,obliterated:[]store.Hash=nil) -> int {
    k,_:=store_take(sv,org,repo)
    if k==nil {return -1}
    defer store_done(sv,k)
    lacking,e:=kai.history_lacking(&k.s,nil,revision,obliterated)
    return e==.None?lacking:-1
}

// How many of chunks the running server holds.
@(private="file")
rig_held :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id,chunks:[]store.Hash) -> (held:int) {
    k,_:=store_take(sv,org,repo)
    if k==nil {return -1}
    defer store_done(sv,k)
    for c in chunks {held+=int(store.chunk_has(&k.s,c))}
    return
}

// A sweep on a thread of its own, and what it said.
@(private="file")
Sweeping :: struct {
    sv:^Server,
    at:time.Time,
    swept:Swept,
    thread:^thread.Thread,
}

@(private="file")
sweeping_start :: proc(x:^Sweeping,sv:^Server,at:=time.Time{}) {
    x.sv,x.at=sv,at
    x.thread=thread.create_and_start_with_poly_data(x,proc(x:^Sweeping) {
        x.swept=server_sweep(x.sv,x.at)
        kai.thread_end()
    })
}

@(private="file")
sweeping_end :: proc(x:^Sweeping) -> Swept {
    thread.join(x.thread)
    thread.destroy(x.thread)
    return x.swept
}

// A ref that moves after the sweep read the refs of its repository, and
// before it sweeps the store, keeps all it reaches: the sweep takes nothing
// of what a ref names by the time it ends, and still all that none does.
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
    // What second and loose reach is on the server, and no ref names it.
    second:=rig_change(t,&a.s,&a.identity,{{"a.txt","two"},{"big.bin",rig_noise(512<<10)}},{first})
    loose:=rig_change(t,&a.s,&a.identity,{{"a.txt","three"},{"loose.bin",rig_noise(512<<10)}},{first})
    rig_loose(t,&a,org,repo,second,first)
    rig_loose(t,&a,org,repo,loose,first)
    testing.expect(t,rig_lacking(&sv,org,repo,second)==0 && rig_lacking(&sv,org,repo,loose)==0,"both are whole on the server before the sweep")

    pause_arm(&pauses,.Sweep_Roots)
    sweeping:Sweeping
    sweeping_start(&sweeping,&sv)
    reached:=testing.expect(t,pause_reached(&pauses,.Sweep_Roots),"the sweep waits once it read the refs")
    if reached {
        m,me=remote.bookmark_move(&a.l,org,repo,"main",first,second)
        testing.expectf(t,me==.None && m.held==second,"main moves while the sweep marks: %v, %d objects lacking",me,m.lacking)
    }
    pause_release(&pauses,.Sweep_Roots)
    swept:=sweeping_end(&sweeping)
    testing.expectf(t,swept.stores==1 && swept.incomplete==0,"the sweep ran to its end: %v",swept)
    testing.expect_value(t,rig_lacking(&sv,org,repo,second),0)
    testing.expect(t,rig_lacking(&sv,org,repo,loose)>0,"what no ref names by the end of the sweep left the server")
    machine_close(&a)
    server_stop(&sv)
    stopped=true
    verify_clean(t,folder)
}

// A sweep and an obliterate on the same repository never step on each
// other's mark: a commit published while the sweep pauses stays whole on the
// server though an obliterate reclaims beside it, and what was obliterated
// leaves the disk.
@(test)
a_sweep_and_an_obliterate_keep_a_ref_moved_in_between :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-obliterate")
    pauses:Pauses
    sv:Server
    if !rig_start(t,&sv,folder,{sweep_reclaim=true,pauses=&pauses}) {return}
    stopped:=false
    defer if !stopped {server_stop(&sv)}
    a,b:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") || !machine_open(t,&b,rig_name(&sv),folder,"b") {return}
    defer if !stopped {machine_close(&a);machine_close(&b)}
    org,repo,_:=rig_org(t,&a)
    secret,ie:=remote.invite_make(&a.l,org,.Admin,"bo",3600)
    testing.expect_value(t,ie,kai.Error.None)
    _,re:=remote.invite_redeem(&b.l,org,secret,"bo","desk")
    testing.expect_value(t,re,kai.Error.None)

    // first has a file to obliterate; second removes it; third is loose on the server until main moves to it mid-sweep.
    first:=rig_change(t,&a.s,&a.identity,{{"a.txt","one"},{"secret.bin",rig_noise(512<<10)}})
    second:=rig_change(t,&a.s,&a.identity,{{"a.txt","two"}},{first})
    third:=rig_change(t,&a.s,&a.identity,{{"a.txt","three"},{"kept.bin",rig_noise(512<<10)}},{second})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,repo,second,nil),kai.Error.None)
    m,me:=remote.bookmark_move(&a.l,org,repo,"main",{},second)
    testing.expect(t,me==.None && m.held==second,"main is published")
    rig_loose(t,&a,org,repo,third,second)
    fc,_:=kai.change_get(&a.s,first,context.temp_allocator)
    entry,_:=kai.tree_entry(&a.s,fc.tree,"secret.bin")
    gone:=[1]store.Hash{entry.address}
    gone_chunks:=make([dynamic]store.Hash,context.temp_allocator)
    kai.object_chunks(&a.s,entry.address,kai.scratch_make(),nil,&gone_chunks)

    Obliterating :: struct {
        l:^remote.Session,
        org:kai.Org_Id,
        repo:kai.Repo_Id,
        objects:[]store.Hash,
        added:int,
        error:kai.Error,
    }
    ob:=Obliterating{l=&b.l,org=org,repo=repo,objects=gone[:]}
    pause_arm(&pauses,.Sweep_Roots)
    sweeping:Sweeping
    sweeping_start(&sweeping,&sv)
    reached:=testing.expect(t,pause_reached(&pauses,.Sweep_Roots),"the sweep waits once it read the refs")
    ob_thread:^thread.Thread
    if reached {
        m,me=remote.bookmark_move(&a.l,org,repo,"main",second,third)
        testing.expectf(t,me==.None && m.held==third,"main moves while the sweep marks: %v, %d objects lacking",me,m.lacking)
        ob_thread=thread.create_and_start_with_poly_data(&ob,proc(x:^Obliterating) {
            x.added,x.error=remote.obliterate(x.l,x.org,x.repo,x.objects)
            kai.thread_end()
        })
        time.sleep(100*time.Millisecond)
    }
    pause_release(&pauses,.Sweep_Roots)
    if ob_thread!=nil {
        thread.join(ob_thread)
        thread.destroy(ob_thread)
    }
    swept:=sweeping_end(&sweeping)
    testing.expectf(t,ob.error==.None && ob.added==1,"the obliterate ran cleanly: %v %d",ob.error,ob.added)
    testing.expectf(t,swept.stores==1 && swept.incomplete==0,"the sweep ran to its end: %v",swept)
    testing.expect_value(t,rig_lacking(&sv,org,repo,third,gone[:]),0)
    testing.expect_value(t,rig_held(&sv,org,repo,gone_chunks[:]),0)
    machine_close(&a)
    machine_close(&b)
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
// under it, so it reclaims nothing of that repository: the files of a folder
// whose record the disk lost stay on the server, however old they are. A
// sound repository of the same org is swept as ever.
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
    sound:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=sound,name="sound"}),kai.Error.None)
    kept:=rig_change(t,&a.s,&a.identity,{{"b.txt","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,org,sound,kept,nil),kai.Error.None)
    m,me=remote.bookmark_move(&a.l,org,sound,"main",{},kept)
    testing.expect(t,me==.None && m.held==kept,"main of the sound repository is published")
    loose:=rig_change(t,&a.s,&a.identity,{{"b.txt","two"},{"loose.bin",rig_noise(1<<20)}},{kept})
    rig_loose(t,&a,org,sound,loose,kept)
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
    if !rig_start(t,&sv,folder,{sweep_reclaim=true}) {return}
    testing.expect_value(t,rig_lacking(&sv,org,sound,loose),0)
    swept:=server_sweep(&sv,time.time_add(time.now(),store.GRACE+time.Minute))
    testing.expectf(t,swept.incomplete==1,"the sweep says which repository it could not walk whole: %v",swept)
    testing.expect(t,rig_lacking(&sv,org,sound,loose)>0,"what no ref names left the sound repository")
    testing.expect_value(t,rig_lacking(&sv,org,sound,kept),0)
    server_stop(&sv)
    files_whole(t,repo_root,revision,art,span.files[:],"after the sweep")
}

// An upload holds what it sent while its device goes on with it, and no
// longer: one that said nothing for UPLOAD_QUIET_DAYS is reclaimed, and so is
// one that began UPLOAD_DAYS ago however lately it was renewed.
@(test)
an_upload_that_ended_is_reclaimed :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-upload-ends")
    sv:Server
    if !rig_start(t,&sv,folder,{sweep_reclaim=true}) {return}
    defer server_stop(&sv)
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    org,quiet,_:=rig_org(t,&a)
    long:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.repo_set(&a.l,org,{id=long,name="long"}),kai.Error.None)
    chunks:=rig_chunks(t,&a.s,rig_change(t,&a.s,&a.identity,{{"big.bin",rig_noise(1<<20)}}))
    after :: proc(began:time.Time,days:f64) -> time.Time {return time.time_add(began,time.Duration(days*f64(24*time.Hour)))}

    // No ref names what was sent, and its device says nothing more.
    testing.expect_value(t,remote.put(&a.l,&a.s,org,quiet,chunks),kai.Error.None)
    began:=time.now()
    server_sweep(&sv)
    testing.expect_value(t,rig_held(&sv,org,quiet,chunks),len(chunks))
    server_sweep(&sv,after(began,authority.UPLOAD_QUIET_DAYS-1))
    testing.expect_value(t,rig_held(&sv,org,quiet,chunks),len(chunks))
    server_sweep(&sv,after(began,authority.UPLOAD_QUIET_DAYS+1))
    testing.expect_value(t,rig_held(&sv,org,quiet,chunks),0)

    // Its device goes on saying it sends, every few days.
    testing.expect_value(t,remote.put(&a.l,&a.s,org,long,chunks),kai.Error.None)
    began=time.now()
    for days:=6.0;days<f64(authority.UPLOAD_DAYS);days+=6 {
        testing.expect_value(t,authority.upload_renew(sv.backing,org,long,a.identity.key,after(began,days)._nsec),authority.Error.None)
    }
    server_sweep(&sv,after(began,authority.UPLOAD_DAYS-1))
    testing.expect_value(t,rig_held(&sv,org,long,chunks),len(chunks))
    testing.expect_value(t,authority.upload_renew(sv.backing,org,long,a.identity.key,after(began,authority.UPLOAD_DAYS-0.5)._nsec),authority.Error.None)
    server_sweep(&sv,after(began,authority.UPLOAD_DAYS+1))
    testing.expect_value(t,rig_held(&sv,org,long,chunks),0)
}

// A key of a cache is set while no sweep of the cache reclaims: an output
// the server found whole is whole when its key names it, though a sweep that
// would take it began in between.
@(test)
a_cache_key_set_during_a_sweep_names_a_whole_output :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-cache")
    pauses:Pauses
    sv:Server
    if !rig_start(t,&sv,folder,{pauses=&pauses}) {return}
    stopped:=false
    defer if !stopped {server_stop(&sv)}
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer if !stopped {machine_close(&a)}
    org,_,_:=rig_org(t,&a)
    key:=store.address_of_bytes({1})
    output,_:=store.put(&a.s,transmute([]u8)rig_noise(512<<10))
    store.commit(&a.s)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks)
    testing.expect_value(t,remote.put(&a.l,&a.s,org,kai.CACHE,chunks[:]),kai.Error.None)

    Setting :: struct {
        l:^remote.Session,
        org:kai.Org_Id,
        key,output,stands:store.Hash,
        error:kai.Error,
    }
    setting:=Setting{l=&a.l,org=org,key=key,output=output}
    pause_arm(&pauses,.Cache_Write)
    setter:=thread.create_and_start_with_poly_data(&setting,proc(x:^Setting) {
        x.stands,x.error=remote.cache_put(x.l,x.org,x.key,x.output)
        kai.thread_end()
    })
    reached:=testing.expect(t,pause_reached(&pauses,.Cache_Write),"the server waits once it found the output whole")
    // By its clock the output is older than the grace, and no key names it.
    sweeping:Sweeping
    sweeping_start(&sweeping,&sv,time.time_add(time.now(),store.GRACE+time.Minute))
    if reached {time.sleep(300*time.Millisecond)}
    pause_release(&pauses,.Cache_Write)
    thread.join(setter)
    thread.destroy(setter)
    swept:=sweeping_end(&sweeping)
    testing.expectf(t,setting.error==.None && setting.stands==output,"the key is set: %v",setting.error)
    testing.expectf(t,swept.stores>=1,"the sweep of the cache ran to its end: %v",swept)
    machine_close(&a)
    server_stop(&sv)
    stopped=true
    verify_clean(t,folder)
}
