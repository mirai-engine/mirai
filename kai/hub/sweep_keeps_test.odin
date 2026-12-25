package hub

import "core:fmt"
import "core:os"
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
// upload to keep it: a head of the machine names it, then ends beside one at before.
@(private="file")
rig_loose :: proc(t:^testing.T,m:^Machine,team:kai.Team_Id,repo:kai.Repo_Id,revision,before:kai.Revision,loc:=#caller_location) {
    testing.expect_value(t,remote.push_head(&m.l,&m.s,team,repo,revision,{before}),kai.Error.None,loc)
    back,e:=remote.head_set(&m.l,team,repo,before)
    testing.expect(t,e==.None && back.held==before,"a head at the one before",loc=loc)
    _,e=remote.head_set(&m.l,team,repo,{},{revision})
    testing.expect_value(t,e,kai.Error.None,loc)
}

// How many of the objects revision reaches the running server lacks; -1
// when it could not say.
@(private="file")
rig_lacking :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id,revision:kai.Revision,obliterated:[]store.Hash=nil) -> int {
    k,_:=store_take(sv,team,repo)
    if k==nil {return -1}
    defer store_done(sv,k)
    lacking,e:=kai.history_lacking(&k.s,nil,revision,obliterated)
    return e==.None?lacking:-1
}

// How many of chunks the running server holds.
@(private="file")
rig_held :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id,chunks:[]store.Hash) -> (held:int) {
    k,_:=store_take(sv,team,repo)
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

@(test)
a_live_session_keeps_its_revision_after_the_device_ends_its_head :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-live")
    sv:Server
    if !rig_start(t,&sv,folder,{sweep_reclaim=true}) {return}
    defer server_stop(&sv)
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    team,repo,_:=rig_team(t,&a)
    first:=rig_commit(t,&a.s,&a.identity,{{"a.txt","one"}})
    live:=rig_commit(t,&a.s,&a.identity,{{"a.txt","two"}},{first})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,team,repo,live,nil),kai.Error.None)
    testing.expect_value(t,remote.watch(&a.l,team),kai.Error.None)
    testing.expect_value(t,remote.live_open(&a.l,team,repo,live,{0=3}),kai.Error.None)
    _,e:=remote.head_set(&a.l,team,repo,first)
    testing.expect_value(t,e,kai.Error.None)
    _,e=remote.head_set(&a.l,team,repo,{},{live})
    testing.expect_value(t,e,kai.Error.None)
    later:=time.time_add(time.now(),store.GRACE+time.Minute)
    testing.expect_value(t,server_sweep(&sv,later).incomplete,0)
    testing.expect_value(t,rig_lacking(&sv,team,repo,live),0)
    testing.expect_value(t,remote.live_close(&a.l,team),kai.Error.None)
    testing.expect_value(t,server_sweep(&sv,later).incomplete,0)
    testing.expect(t,rig_lacking(&sv,team,repo,live)>0)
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
    team,repo,_:=rig_team(t,&a)
    first:=rig_commit(t,&a.s,&a.identity,{{"a.txt","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,team,repo,first,nil),kai.Error.None)
    m,me:=remote.branch_move(&a.l,team,repo,"main",{},first)
    testing.expect(t,me==.None && m.held==first,"main is published")
    // What second and loose reach is on the server, and no ref names it.
    second:=rig_commit(t,&a.s,&a.identity,{{"a.txt","two"},{"big.bin",rig_noise(512<<10)}},{first})
    loose:=rig_commit(t,&a.s,&a.identity,{{"a.txt","three"},{"loose.bin",rig_noise(512<<10)}},{first})
    rig_loose(t,&a,team,repo,second,first)
    rig_loose(t,&a,team,repo,loose,first)
    testing.expect(t,rig_lacking(&sv,team,repo,second)==0 && rig_lacking(&sv,team,repo,loose)==0,"both are whole on the server before the sweep")

    pause_arm(&pauses,.Sweep_Roots)
    sweeping:Sweeping
    sweeping_start(&sweeping,&sv)
    reached:=testing.expect(t,pause_reached(&pauses,.Sweep_Roots),"the sweep waits once it read the refs")
    if reached {
        m,me=remote.branch_move(&a.l,team,repo,"main",first,second)
        testing.expectf(t,me==.None && m.held==second,"main moves while the sweep marks: %v, %d objects lacking",me,m.lacking)
    }
    pause_release(&pauses,.Sweep_Roots)
    swept:=sweeping_end(&sweeping)
    testing.expectf(t,swept.stores==1 && swept.incomplete==0,"the sweep ran to its end: %v",swept)
    testing.expect_value(t,rig_lacking(&sv,team,repo,second),0)
    testing.expect(t,rig_lacking(&sv,team,repo,loose)>0,"what no ref names by the end of the sweep left the server")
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
    team,repo,_:=rig_team(t,&a)
    secret,ie:=remote.invite_make(&a.l,team,.Admin,"bo",3600)
    testing.expect_value(t,ie,kai.Error.None)
    _,re:=remote.invite_redeem(&b.l,team,secret,"bo","desk")
    testing.expect_value(t,re,kai.Error.None)

    // first has a file to obliterate; second removes it; third is loose on the server until main moves to it mid-sweep.
    first:=rig_commit(t,&a.s,&a.identity,{{"a.txt","one"},{"secret.bin",rig_noise(512<<10)}})
    second:=rig_commit(t,&a.s,&a.identity,{{"a.txt","two"}},{first})
    third:=rig_commit(t,&a.s,&a.identity,{{"a.txt","three"},{"kept.bin",rig_noise(512<<10)}},{second})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,team,repo,second,nil),kai.Error.None)
    m,me:=remote.branch_move(&a.l,team,repo,"main",{},second)
    testing.expect(t,me==.None && m.held==second,"main is published")
    rig_loose(t,&a,team,repo,third,second)
    fc,_:=kai.commit_get(&a.s,first,context.temp_allocator)
    entry,_:=kai.tree_entry(&a.s,fc.tree,"secret.bin")
    gone:=[1]store.Hash{entry.address}
    gone_chunks:=make([dynamic]store.Hash,context.temp_allocator)
    kai.object_chunks(&a.s,entry.address,kai.scratch_make(),nil,&gone_chunks)

    Obliterating :: struct {
        l:^remote.Session,
        team:kai.Team_Id,
        repo:kai.Repo_Id,
        objects:[]store.Hash,
        added:int,
        error:kai.Error,
    }
    ob:=Obliterating{l=&b.l,team=team,repo=repo,objects=gone[:]}
    pause_arm(&pauses,.Sweep_Roots)
    sweeping:Sweeping
    sweeping_start(&sweeping,&sv)
    reached:=testing.expect(t,pause_reached(&pauses,.Sweep_Roots),"the sweep waits once it read the refs")
    ob_thread:^thread.Thread
    if reached {
        m,me=remote.branch_move(&a.l,team,repo,"main",second,third)
        testing.expectf(t,me==.None && m.held==third,"main moves while the sweep marks: %v, %d objects lacking",me,m.lacking)
        ob_thread=thread.create_and_start_with_poly_data(&ob,proc(x:^Obliterating) {
            x.added,x.error=remote.obliterate(x.l,x.team,x.repo,x.objects)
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
    testing.expect_value(t,rig_lacking(&sv,team,repo,third,gone[:]),0)
    testing.expect_value(t,rig_held(&sv,team,repo,gone_chunks[:]),0)
    machine_close(&a)
    machine_close(&b)
    server_stop(&sv)
    stopped=true
    verify_clean(t,folder)
}

// What was removed for good is given to nobody, though its bytes are on the disk
// still, and leaves it though an upload that began before it goes on, which loses nothing.
@(test)
what_is_obliterated_is_served_to_nobody_and_leaves_under_an_upload :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-obliterate-upload")
    sv:Server
    if !rig_start(t,&sv,folder) {return}
    defer server_stop(&sv)
    a,b,c:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") || !machine_open(t,&b,rig_name(&sv),folder,"b") || !machine_open(t,&c,rig_name(&sv),folder,"c") {return}
    defer {machine_close(&a);machine_close(&b);machine_close(&c)}
    team,repo,_:=rig_team(t,&a)
    testing.expect_value(t,remote.repo_set(&a.l,team,{id=repo,name="game",access=.Public}),kai.Error.None)
    testing.expect_value(t,remote.member_set(&a.l,team,{key=b.identity.key,role=.Writer,name="bo",device="desk"}),kai.Error.None)
    _,_,te:=remote.team_read(&b.l,team)
    testing.expect_value(t,te,kai.Error.None)
    // An upload nothing names goes on from before the file came.
    going:=rig_chunks(t,&b.s,rig_commit(t,&b.s,&b.identity,{{"big.bin",rig_noise(1<<20)}}))
    testing.expect_value(t,remote.put(&b.l,&b.s,team,repo,going),kai.Error.None)
    shared:=rig_noise(512<<10)
    first:=rig_commit(t,&a.s,&a.identity,{{"a.txt","one"},{"kept.bin",shared},{"secret.bin",strings.concatenate({shared,rig_noise(512<<10)},context.temp_allocator)}})
    second:=rig_commit(t,&a.s,&a.identity,{{"a.txt","one"},{"kept.bin",shared}},{first})
    _,pe:=remote.publish(&a.l,&a.s,team,repo,"main",{},second,nil)
    testing.expect_value(t,pe,kai.Error.None)
    fc,_:=kai.commit_get(&a.s,first,context.temp_allocator)
    entry,_:=kai.tree_entry(&a.s,fc.tree,"secret.bin")
    kept,_:=kai.tree_entry(&a.s,fc.tree,"kept.bin")
    listed:=make(map[store.Hash]struct{},context.temp_allocator)
    kept_chunks,gone_chunks:=make([dynamic]store.Hash,context.temp_allocator),make([dynamic]store.Hash,context.temp_allocator)
    kai.object_chunks(&a.s,kept.address,kai.scratch_make(),&listed,&kept_chunks)
    kai.object_chunks(&a.s,entry.address,kai.scratch_make(),&listed,&gone_chunks)

    // Marked, and on the disk still: as a sweep that was cut leaves it.
    got:=make([dynamic]store.Hash,context.temp_allocator)
    testing.expect(t,remote.get(&c.l,&c.s,team,repo,{entry.address},&got)==.None && len(got)==0,"before that anyone takes it")
    _,oe:=authority.obliterate(sv.backing,team,repo,a.identity.key,{entry.address},time.now()._nsec)
    testing.expect_value(t,oe,authority.Error.None)
    testing.expect_value(t,rig_held(&sv,team,repo,gone_chunks[:]),len(gone_chunks))
    for m,i in ([]^Machine{&a,&b,&c}) {
        into,se:=store.open(fmt.tprintf("%s/after%d",folder,i))
        testing.expect_value(t,se,store.Error.None)
        defer store.close(&into)
        clear(&got)
        ge:=remote.get(&m.l,&into,team,repo,{entry.address,kept.address},&got)
        testing.expectf(t,ge==.None && len(got)==1 && got[0]==entry.address && !store.chunk_here(&into,entry.address),"%d: %v lacks %v",i,ge,got[:])
        _,me:=remote.missing(&m.l,team,repo,{entry.address})
        testing.expectf(t,me==.Missing || me==.Invalid_Argument,"%d: %v",i,me)
        testing.expectf(t,strings.contains(m.l.why,"for good"),"%d: %s",i,m.l.why)
    }
    // Who only reads takes no part of it either, but what a file that stays has too.
    clear(&got)
    testing.expect_value(t,remote.get(&c.l,&c.s,team,repo,gone_chunks[:],&got),kai.Error.None)
    testing.expect_value(t,len(got),len(gone_chunks))

    // Asked again, it leaves the disk, though the upload is open and no grace passed.
    added,re:=remote.obliterate(&a.l,team,repo,{entry.address})
    testing.expectf(t,re==.None && added==0,"%v %d",re,added)
    testing.expect_value(t,rig_held(&sv,team,repo,gone_chunks[:]),0)
    testing.expect_value(t,rig_held(&sv,team,repo,kept_chunks[:]),len(kept_chunks))
    testing.expect_value(t,rig_held(&sv,team,repo,going),len(going))
    testing.expect_value(t,rig_lacking(&sv,team,repo,second,{entry.address}),0)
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
    team,repo,_:=rig_team(t,&a)
    revision:=rig_commit(t,&a.s,&a.identity,{{"big.bin",rig_noise(2<<20)},{"a.txt","one"}})
    chunks:=rig_chunks(t,&a.s,revision)
    half:=len(chunks)/2
    testing.expect_value(t,remote.put(&a.l,&a.s,team,repo,chunks[:half]),kai.Error.None)
    swept:=server_sweep(&sv,time.time_add(time.now(),store.GRACE+time.Minute))
    testing.expectf(t,swept.stores==1,"the sweep in the middle of the upload ran to its end: %v",swept)
    testing.expect_value(t,remote.put(&a.l,&a.s,team,repo,chunks[half:]),kai.Error.None)
    m,me:=remote.head_set(&a.l,team,repo,revision)
    testing.expectf(t,me==.None && m.lacking==0 && m.held==revision,"the head names the upload once its rest arrived: %v, %d objects lacking",me,m.lacking)
    machine_close(&a)
    server_stop(&sv)
    stopped=true
    verify_clean(t,folder)
}

// A sweep that cannot read an object a ref reaches does not know what is
// under it, so it reclaims nothing of that repository: the files of a folder
// whose record the disk lost stay on the server, however old they are. A
// sound repository of the same team is swept as ever.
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
    team,repo,_:=rig_team(t,&a)
    revision:=rig_commit(t,&a.s,&a.identity,{{"art/big.bin",rig_noise(1<<20)},{"art/notes.txt","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,team,repo,revision,nil),kai.Error.None)
    m,me:=remote.branch_move(&a.l,team,repo,"main",{},revision)
    testing.expect(t,me==.None && m.held==revision,"main is published")
    sound:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.repo_set(&a.l,team,{id=sound,name="sound"}),kai.Error.None)
    kept:=rig_commit(t,&a.s,&a.identity,{{"b.txt","one"}})
    testing.expect_value(t,remote.push_head(&a.l,&a.s,team,sound,kept,nil),kai.Error.None)
    m,me=remote.branch_move(&a.l,team,sound,"main",{},kept)
    testing.expect(t,me==.None && m.held==kept,"main of the sound repository is published")
    loose:=rig_commit(t,&a.s,&a.identity,{{"b.txt","two"},{"loose.bin",rig_noise(1<<20)}},{kept})
    rig_loose(t,&a,team,sound,loose,kept)
    span:=kai.span_make()
    kai.span_history(&a.s,&span,{revision})
    commit,_:=kai.commit_get(&a.s,revision,context.temp_allocator)
    repo_root:=strings.clone(team_store_root(&sv,team,repo),context.temp_allocator)
    machine_close(&a)
    server_stop(&sv)
    if !testing.expect_value(t,len(span.folders),2) || !testing.expect_value(t,len(span.files),2) {return}
    art:=span.folders[0]==commit.tree?span.folders[1]:span.folders[0]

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
    testing.expect_value(t,rig_lacking(&sv,team,sound,loose),0)
    swept:=server_sweep(&sv,time.time_add(time.now(),store.GRACE+time.Minute))
    testing.expectf(t,swept.incomplete==1 && swept.reason==.Unreadable,"the sweep says which repository it could not walk whole: %v",swept)
    testing.expect(t,rig_lacking(&sv,team,sound,loose)>0,"what no ref names left the sound repository")
    testing.expect_value(t,rig_lacking(&sv,team,sound,kept),0)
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
    team,quiet,_:=rig_team(t,&a)
    long:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.repo_set(&a.l,team,{id=long,name="long"}),kai.Error.None)
    chunks:=rig_chunks(t,&a.s,rig_commit(t,&a.s,&a.identity,{{"big.bin",rig_noise(1<<20)}}))
    after :: proc(began:time.Time,days:f64) -> time.Time {return time.time_add(began,time.Duration(days*f64(24*time.Hour)))}

    // No ref names what was sent, and its device says nothing more.
    testing.expect_value(t,remote.put(&a.l,&a.s,team,quiet,chunks),kai.Error.None)
    began:=time.now()
    server_sweep(&sv)
    testing.expect_value(t,rig_held(&sv,team,quiet,chunks),len(chunks))
    server_sweep(&sv,after(began,authority.UPLOAD_QUIET_DAYS-1))
    testing.expect_value(t,rig_held(&sv,team,quiet,chunks),len(chunks))
    server_sweep(&sv,after(began,authority.UPLOAD_QUIET_DAYS+1))
    testing.expect_value(t,rig_held(&sv,team,quiet,chunks),0)

    // Its device goes on saying it sends, every few days.
    testing.expect_value(t,remote.put(&a.l,&a.s,team,long,chunks),kai.Error.None)
    began=time.now()
    for days:=6.0;days<f64(authority.UPLOAD_DAYS);days+=6 {
        testing.expect_value(t,authority.upload_renew(sv.backing,team,long,a.identity.key,after(began,days)._nsec),authority.Error.None)
    }
    server_sweep(&sv,after(began,authority.UPLOAD_DAYS-1))
    testing.expect_value(t,rig_held(&sv,team,long,chunks),len(chunks))
    testing.expect_value(t,authority.upload_renew(sv.backing,team,long,a.identity.key,after(began,authority.UPLOAD_DAYS-0.5)._nsec),authority.Error.None)
    server_sweep(&sv,after(began,authority.UPLOAD_DAYS+1))
    testing.expect_value(t,rig_held(&sv,team,long,chunks),0)
}

// A key of a cache is set while no sweep of the cache reclaims: an output
// the server found whole is whole when its key names it, though a sweep that
// would take it began in between.
@(test)
a_cache_key_set_during_a_sweep_names_a_whole_output :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-cache")
    pauses:Pauses
    sv:Server
    if !rig_start(t,&sv,folder,{pauses=&pauses,cache_quota=CACHE_QUOTA}) {return}
    stopped:=false
    defer if !stopped {server_stop(&sv)}
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer if !stopped {machine_close(&a)}
    team,_,_:=rig_team(t,&a)
    key:=store.address_of_bytes({1})
    output,_:=store.put(&a.s,transmute([]u8)rig_noise(512<<10))
    store.commit(&a.s)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    kai.object_chunks(&a.s,output,kai.scratch_make(),nil,&chunks)
    testing.expect_value(t,remote.put(&a.l,&a.s,team,kai.CACHE,chunks[:]),kai.Error.None)

    Setting :: struct {
        l:^remote.Session,
        team:kai.Team_Id,
        key,output,stands:store.Hash,
        error:kai.Error,
    }
    setting:=Setting{l=&a.l,team=team,key=key,output=output}
    pause_arm(&pauses,.Cache_Write)
    setter:=thread.create_and_start_with_poly_data(&setting,proc(x:^Setting) {
        x.stands,x.error=remote.cache_put(x.l,x.team,x.key,x.output)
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

@(test)
ephemeral_refs_keep_only_live_drafts_without_moving_heads :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-drafts")
    sv:Server
    if !rig_start(t,&sv,folder,{sweep_reclaim=true}) {return}
    defer server_stop(&sv)
    a,b,c:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"admin") {return}
    defer machine_close(&a)
    if !machine_open(t,&b,rig_name(&sv),folder,"writer") {return}
    defer machine_close(&b)
    if !machine_open(t,&c,rig_name(&sv),folder,"reader") {return}
    defer machine_close(&c)
    team,repo,ok:=rig_team(t,&a)
    if !ok {return}
    for m,i in ([]^Machine{&b,&c}) {
        name:=i==0?"writer":"reader"
        secret,e:=remote.invite_make(&a.l,team,i==0?.Writer:.Reader,name,3600)
        if !testing.expect_value(t,e,kai.Error.None) {return}
        _,join:=remote.invite_redeem(&m.l,team,secret,name,"pc")
        if !testing.expect_value(t,join,kai.Error.None) {return}
    }
    draft:=rig_commit(t,&b.s,&b.identity,{{"src/a","one"},{"src/b","two"}})
    name:="task/one"
    testing.expect_value(t,remote.ephemeral_set(&b.l,team,repo,name,draft,60),kai.Error.Missing)
    testing.expect_value(t,remote.push(&b.l,&b.s,team,repo,draft,nil),kai.Error.None)
    testing.expect_value(t,remote.ephemeral_set(&c.l,team,repo,name,draft,60),kai.Error.Unauthorized)
    for label in ([]string{"z",name}) {
        testing.expect_value(t,remote.ephemeral_set(&b.l,team,repo,label,draft,86400),kai.Error.None)
    }
    list,e:=remote.ephemeral_list(&c.l,team,repo)
    testing.expect(t,e==.None && len(list)==2 && list[0].name==name && list[1].name=="z")
    ref,re:=remote.ephemeral_get(&a.l,team,repo,name)
    testing.expect(t,re==.None && ref.author==b.identity.key && ref.revision==draft)
    root:=strings.concatenate({folder,"/sparse"},context.temp_allocator)
    if !testing.expect_value(t,os.make_directory(root),nil) {return}
    testing.expect_value(t,remote.export_revision(&c.l,&c.s,team,repo,ref.revision,root,nil,nil,
        only={"src"},exclude={"src/b"}),kai.Error.None)
    lacking,missing:=remote.files_lacking(&c.s,draft)
    testing.expect(t,missing==.None && len(lacking)==1)
    testing.expect(t,os.is_file(strings.concatenate({root,"/src/a"},context.temp_allocator)))
    testing.expect(t,!os.exists(strings.concatenate({root,"/src/b"},context.temp_allocator)))
    testing.expect_value(t,remote.ephemeral_set(&a.l,team,repo,name,draft,60),kai.Error.Unauthorized)
    testing.expect_value(t,remote.ephemeral_drop(&c.l,team,repo,name),kai.Error.Unauthorized)
    testing.expect_value(t,remote.ephemeral_drop(&a.l,team,repo,"z"),kai.Error.None)
    testing.expect_value(t,remote.ephemeral_drop(&b.l,team,repo,"z"),kai.Error.Missing)
    refs,_,err:=remote.refs_read(&a.l,team,repo)
    testing.expect(t,err==.None && len(refs.heads)+len(refs.branches)+len(refs.moves)==0)
    later:=time.time_add(time.now(),store.GRACE+time.Minute)
    testing.expect_value(t,server_sweep(&sv,later).incomplete,0)
    testing.expect_value(t,rig_lacking(&sv,team,repo,draft),0)
    testing.expect_value(t,remote.ephemeral_drop(&b.l,team,repo,name),kai.Error.None)
    _,gone:=remote.ephemeral_get(&c.l,team,repo,name)
    testing.expect_value(t,gone,kai.Error.Missing)
    testing.expect_value(t,server_sweep(&sv,later).incomplete,0)
    testing.expect(t,rig_lacking(&sv,team,repo,draft)>0)
    testing.expect_value(t,remote.push(&b.l,&b.s,team,repo,draft,nil),kai.Error.None)
    testing.expect_value(t,remote.ephemeral_set(&b.l,team,repo,name,draft,86400),kai.Error.None)
    testing.expect_value(t,remote.ephemeral_set(&b.l,team,repo,name,draft,60),kai.Error.None)
    testing.expect_value(t,server_sweep(&sv,later).incomplete,0)
    _,gone=remote.ephemeral_get(&c.l,team,repo,name)
    testing.expect_value(t,gone,kai.Error.Missing)
    testing.expect(t,rig_lacking(&sv,team,repo,draft)>0)
}

// Of the stores of a server only those larger than the reserve keep one: a
// sweep takes no room for the small ones, and gives back what one kept.
@(test)
only_a_large_store_keeps_a_reserve :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"kai-sweep-reserve")
    sv:Server
    if !rig_start(t,&sv,folder,{reserve=64<<10}) {return}
    defer server_stop(&sv)
    a:Machine
    if !machine_open(t,&a,rig_name(&sv),folder,"a") {return}
    defer machine_close(&a)
    team,small,_:=rig_team(t,&a)
    large:=kai.random_id(kai.Repo_Id)
    testing.expect_value(t,remote.repo_set(&a.l,team,{id=large,name="large"}),kai.Error.None)
    file :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id) -> string {
        return strings.concatenate({team_store_root(sv,team,repo),"/reserve"},context.temp_allocator)
    }
    sizes:=[2]struct{repo:kai.Repo_Id,bytes:int}{{small,100},{large,256<<10}}
    for x in sizes {
        revision:=rig_commit(t,&a.s,&a.identity,{{"a.bin",rig_noise(x.bytes)}})
        testing.expect_value(t,remote.push_head(&a.l,&a.s,team,x.repo,revision,nil),kai.Error.None)
    }
    testing.expect(t,os.write_entire_file(file(&sv,team,small),make([]u8,100,context.temp_allocator))==nil)
    testing.expect_value(t,server_sweep(&sv).incomplete,0)
    testing.expect(t,!os.exists(file(&sv,team,small)),"a small store keeps none")
    held,e:=os.stat(file(&sv,team,large),context.temp_allocator)
    testing.expect(t,e==nil && held.size==64<<10,"a large one keeps its own")
}
