package store

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:thread"
import "core:time"
import "mirai:std/base"

// An object put long ago and named by nothing, in a sealed pack of a writer
// that ended.
@(private)
test_dead_object :: proc(t:^testing.T,root:string,data:[]u8,at:time.Time) -> (address:Hash) {
    w,ok:=test_store(t,root);if !ok {return}
    defer close(&w)
    error:Error
    address,error=put(&w,data,at)
    testing.expect_value(t,error,Error.None)
    testing.expect_value(t,commit(&w,at),Error.None)
    return
}

// A sweep never runs while a batch is open, of another value or of its own,
// or while another sweep holds the root: it returns busy and drops nothing.
// Once the holder lets go, a sweep runs, and what the batch's commit names of
// what it found stored stays.
@(test)
a_sweep_refuses_while_a_batch_is_open_and_loses_no_commit :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-busy");if folder=="" {return}
    now:=time.now()
    old:=time.time_add(now,-2*GRACE)
    Hold :: enum {Batch_Of_Another_Value,Operation_Of_This_Value,Another_Sweep}
    for hold in Hold {
        root:=fmt.tprintf("%s/%v",folder,hold)
        data:=test_bytes(400<<10,u64(hold)+7)
        address:=test_dead_object(t,root,data,old)
        sweeper,ok:=test_store(t,root);if !ok {return}
        writer,_:=test_store(t,root)
        other:^os.File
        switch hold {
        case .Batch_Of_Another_Value:
            // The writer finds the chunks stored and names them only when it commits.
            again,error:=put(&writer,data,now)
            testing.expect(t,error==.None && again==address && len(writer.state.writer.deduped)>0)
        case .Operation_Of_This_Value:
            // The operation has written and not committed: the sweep must not commit for it.
            testing.expect_value(t,batch_enter(&sweeper),Error.None)
            _,error:=put(&sweeper,test_bytes(1<<10,u64(hold)+99),now)
            testing.expect(t,error==.None && sweeper.state.writer.frames>0)
        case .Another_Sweep:
            other,_=file_open(join_test(root,"lock",0)[:len(root)+5])
            locked,_:=file_lock(other,.Exclusive,false)
            testing.expect(t,locked)
        }
        busy,error:=sweep(&sweeper,nil,{now=now})
        testing.expectf(t,error==.None && busy.busy && busy.packs==0 && chunk_has(&sweeper,address),"%v: the sweep refuses",hold)
        if hold==.Operation_Of_This_Value {
            testing.expect(t,sweeper.state.writer.frames>0,"the sweep leaves the open batch of an operation uncommitted")
        }
        switch hold {
        case .Batch_Of_Another_Value: testing.expect_value(t,ref_set(&writer,"keep","object",address,now),Error.None)
        case .Operation_Of_This_Value: batch_leave(&sweeper)
        case .Another_Sweep: os.close(other)
        }
        swept,again_error:=sweep(&sweeper,nil,{now=now})
        testing.expectf(t,again_error==.None && !swept.busy,"%v: the sweep runs once the holder lets go",hold)
        kept:=hold==.Batch_Of_Another_Value
        fresh,_:=test_store(t,root)
        testing.expectf(t,chunk_has(&fresh,address)==kept,"%v: the object is kept %v",hold,kept)
        if kept {test_object_bytes(t,&fresh,address,data)}
        close(&fresh)
        close(&writer)
        close(&sweeper)
    }
}

// A sweep asked to wait runs at the edge of the batch that holds the root,
// of another value or of an operation of its own, and is never busy: what
// the batch's commit names stays, and what nothing names goes.
@(test)
a_sweep_that_waits_runs_once_the_batch_ends :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-wait");if folder=="" {return}
    now:=time.now()
    old:=time.time_add(now,-2*GRACE)
    Hold :: enum {Batch_Of_Another_Value,Operation_Of_This_Value}
    Holder :: struct {s:^Store,hold:Hold,address:Hash,now:time.Time,error:Error}
    for hold in Hold {
        root:=fmt.tprintf("%s/%v",folder,hold)
        data:=test_bytes(400<<10,u64(hold)+17)
        address:=test_dead_object(t,root,data,old)
        sweeper,ok:=test_store(t,root);if !ok {return}
        writer,_:=test_store(t,root)
        holder:=Holder{hold=hold,address=address,now=now}
        switch hold {
        case .Batch_Of_Another_Value:
            holder.s=&writer
            again,error:=put(&writer,data,now)
            testing.expect(t,error==.None && again==address && len(writer.state.writer.deduped)>0)
        case .Operation_Of_This_Value:
            holder.s=&sweeper
            testing.expect_value(t,batch_enter(&sweeper),Error.None)
        }
        ends:=thread.create_and_start_with_poly_data(&holder,proc(h:^Holder) {
            time.sleep(100*time.Millisecond)
            switch h.hold {
            case .Batch_Of_Another_Value: h.error=ref_set(h.s,"keep","object",h.address,h.now)
            case .Operation_Of_This_Value: batch_leave(h.s)
            }
        })
        swept,error:=sweep(&sweeper,nil,{now=now,wait=true})
        thread.join(ends)
        thread.destroy(ends)
        testing.expectf(t,error==.None && holder.error==.None && !swept.busy,"%v: the sweep waits and runs",hold)
        kept:=hold==.Batch_Of_Another_Value
        fresh,_:=test_store(t,root)
        testing.expectf(t,chunk_has(&fresh,address)==kept,"%v: the object is kept %v",hold,kept)
        close(&fresh)
        close(&writer)
        close(&sweeper)
    }
}

// A sweep told its roots are held whole reclaims nothing once its walk does
// not end whole, and says so: under a chunk that is gone or a node that does
// not read it cannot know what hangs. A sweep not told so drops the dead.
@(test)
a_sweep_of_whole_roots_reclaims_nothing_it_cannot_walk :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-whole");if folder=="" {return}
    now:=time.now()
    old:=time.time_add(now,-2*GRACE)
    Loss :: enum {Leaf_Gone,Node_Unreadable}
    for loss in Loss {
        root:=fmt.tprintf("%s/%v",folder,loss)
        dead:=test_dead_object(t,root,test_bytes(300<<10,u64(loss)+31),old)
        data:=test_bytes(600<<10,u64(loss)+41)
        named:=test_dead_object(t,root,data,old)
        s,ok:=test_store(t,root);if !ok {return}
        defer close(&s)
        testing.expect_value(t,ref_set(&s,"keep","named",named,old),Error.None)
        testing.expect_value(t,commit(&s,old),Error.None)
        whole,whole_error:=sweep(&s,nil,{now=now,whole=true,reclaim=true})
        testing.expectf(t,whole_error==.None && !whole.incomplete,"%v: a root that is whole walks whole",loss)
        dead=test_dead_object(t,root,test_bytes(300<<10,u64(loss)+51),old)
        switch loss {
        case .Leaf_Gone:
            testing.expect(t,test_damage(&s,data,300<<10),"the damage lands in a pack")
            scrubbed,_:=scrub(&s,1<<30)
            testing.expect_value(t,scrubbed.damaged,1)
        case .Node_Unreadable:
            buffer:=make([]u8,CHUNK_MAX,context.temp_allocator)
            node,read_error:=chunk_read(&s,named,buffer)
            testing.expect(t,read_error==.None && test_damage(&s,node,0),"the damage lands in the root node")
        }
        kept,error:=sweep(&s,nil,{now=now,whole=true,reclaim=true})
        testing.expectf(t,error==.None && kept.incomplete && kept.chunks==0 && chunk_has(&s,dead),"%v: nothing is reclaimed: %v",loss,kept)
        dropped,drop_error:=sweep(&s,nil,{now=now,reclaim=true})
        testing.expectf(t,drop_error==.None && dropped.incomplete && dropped.chunks>0 && !chunk_has(&s,dead),"%v: a sweep whose roots may lack chunks drops the dead: %v",loss,dropped)
    }
}

// A sweep copies the live chunks of packs that are mostly dead into its own
// pack and drops the dead ones; what is young, named or leased stays.
@(test)
compaction_keeps_every_live_chunk_and_drops_the_dead :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-compact");if folder=="" {return}
    now:=time.now()
    old:=time.time_add(now,-2*GRACE)
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    COUNT :: 24
    addresses:[COUNT]Hash
    datas:[COUNT][]u8
    for &a,i in addresses {
        datas[i]=test_bytes(20000+i*3000,u64(500+i))
        a,_=put(&s,datas[i],old)
    }
    testing.expect_value(t,commit(&s,old),Error.None)
    young:=test_bytes(70000,600)
    young_address,_:=put(&s,young,now)
    testing.expect_value(t,commit(&s,now),Error.None)
    // Named: a ref; leased; given; the rest is dead.
    testing.expect_value(t,ref_set(&s,"keep","zero",addresses[0],old),Error.None)
    lease,lease_error:=lease_open(&s,{addresses[1]})
    testing.expect_value(t,lease_error,Error.None)
    defer lease_release(&lease)
    before,_:=usage(&s)
    held,held_error:=sweep(&s,{addresses[2]},{now=now,since=time.time_add(old,-time.Second)})
    testing.expect(t,held_error==.None && held.chunks==0,"what was written since the time its caller gives stays, past the grace")
    swept,error:=sweep(&s,{addresses[2]},{now=now})
    testing.expect_value(t,error,Error.None)
    testing.expect(t,swept.chunks>=COUNT-3,"the dead chunks are dropped")
    testing.expect(t,swept.packs>=1 && swept.bytes>0,"the mostly dead pack is retired and deleted")
    after,_:=usage(&s)
    testing.expect(t,after.bytes<before.bytes,"the store is smaller")
    fresh,_:=test_store(t,folder)
    defer close(&fresh)
    for a,i in addresses {
        live:=i<3
        testing.expectf(t,chunk_has(&fresh,a)==live,"object %d is kept %v",i,live)
        if live {test_object_bytes(t,&fresh,a,datas[i])}
    }
    test_object_bytes(t,&fresh,young_address,young)
    got,_:=ref_get(&fresh,"keep","zero")
    testing.expect(t,got==addresses[0],"refs are folded into the generation")
    // A sweep with nothing to do keeps everything.
    again,again_error:=sweep(&s,{addresses[2]},{now=now})
    testing.expect(t,again_error==.None && again.chunks==0,"nothing more is dropped")
    for a in addresses[:3] {testing.expect(t,chunk_has(&fresh,a))}

    // With reclaim, what this value wrote and no root reaches goes however
    // fresh, also from a pack mostly live; another writer's fresh chunks stay.
    other,_:=test_store(t,folder)
    theirs:=test_bytes(30000,700)
    theirs_address,_:=put(&other,theirs,now)
    testing.expect_value(t,commit(&other,now),Error.None)
    close(&other)
    kept:=test_bytes(90000,701)
    kept_address,_:=put(&s,kept,now)
    dropped:=test_bytes(30000,702)
    dropped_address,_:=put(&s,dropped,now)
    testing.expect_value(t,commit(&s,now),Error.None)
    before_reclaim,_:=usage(&s)
    reclaimed,reclaim_error:=sweep(&s,{addresses[2],kept_address},{now=now,reclaim=true})
    testing.expect_value(t,reclaim_error,Error.None)
    after_reclaim,_:=usage(&s)
    testing.expect(t,reclaimed.chunks>0 && after_reclaim.bytes<before_reclaim.bytes,"the dead chunks of a pack mostly live leave the disk")
    reread,_:=test_store(t,folder)
    defer close(&reread)
    testing.expect(t,!chunk_has(&reread,dropped_address),"what this value wrote and nothing reaches goes")
    test_object_bytes(t,&reread,kept_address,kept)
    test_object_bytes(t,&reread,theirs_address,theirs)
    for a,i in addresses[:3] {test_object_bytes(t,&reread,a,datas[i])}
    // But what was written since the time its caller gives.
    sent:=test_bytes(30000,703)
    sent_address,_:=put(&s,sent,now)
    testing.expect_value(t,commit(&s,now),Error.None)
    _,since_error:=sweep(&s,{addresses[2],kept_address},{now=now,reclaim=true,since=time.time_add(now,-time.Second)})
    testing.expect(t,since_error==.None && chunk_has(&s,sent_address),"with reclaim too, what this value wrote since that time stays")
    _,since_error=sweep(&s,{addresses[2],kept_address},{now=time.time_add(now,2*GRACE),reclaim=true,since=time.time_add(now,-time.Second)})
    testing.expect(t,since_error==.None && chunk_has(&s,sent_address),"and past the grace, once a generation holds it")
}

// A pack that will not delete (one a process maps on Windows) leaves packs/,
// is skipped and counted, and deleted by the next sweep, which also removes
// what writes that stopped left in tmp/.
@(test)
a_pack_that_will_not_delete_is_skipped_and_counted :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-undeletable");if folder=="" {return}
    now:=time.now()
    test_dead_object(t,folder,test_bytes(300<<10,1),time.time_add(now,-2*GRACE))
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    hooks:=Hooks{undeletable=true}
    s.state.hooks=&hooks
    swept,error:=sweep(&s,nil,{now=now})
    s.state.hooks=nil
    testing.expect_value(t,error,Error.None)
    testing.expect(t,swept.packs==1 && swept.skipped==1,"the pack is skipped")
    packs,_:=usage(&s)
    testing.expect_value(t,packs.packs,0)
    stale,fresh:=join_test(folder,"tmp/stale",0),join_test(folder,"tmp/fresh",0)
    testing.expect(t,os.write_entire_file(stale,[]u8{1})==nil && os.write_entire_file(fresh,[]u8{1})==nil)
    test_set_time(t,stale,time.time_add(now,-2*TMP_STALE))
    again,_:=sweep(&s,nil,{now=now})
    testing.expect(t,again.skipped==0 && again.bytes>=300<<10,"and deleted later")
    left,_:=os.read_all_directory_by_path(strings.concatenate({folder,"/tmp"},context.temp_allocator),context.temp_allocator)
    for e in left {testing.expectf(t,!strings.has_prefix(e.name,GONE_PREFIX),"%s is deleted",e.name)}
    testing.expect(t,!os.exists(stale) && os.exists(fresh),"sweep removes only stale temporary files")
}

// A pack a sweep deletes that the sweeping value lent to a caller stays mapped
// and is reported held, not freed; one it never lent is closed and freed, and
// another value that never lent it closes it when it reads the new generation.
@(test)
a_deleted_pack_this_value_lent_is_held_not_freed :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-held");if folder=="" {return}
    now:=time.now()
    SIZE :: 300<<10
    for lent in ([]bool{false,true}) {
        root:=fmt.tprintf("%s/%v",folder,lent)
        data:=test_bytes(SIZE,2)
        address:=test_dead_object(t,root,data,time.time_add(now,-2*GRACE))
        s,ok:=test_store(t,root);if !ok {return}
        defer close(&s)
        watcher,_:=test_store(t,root)
        defer close(&watcher)
        if lent {test_object_bytes(t,&s,address,data)}
        swept,error:=sweep(&s,nil,{now=now})
        testing.expect_value(t,error,Error.None)
        testing.expectf(t,swept.packs==1 && swept.skipped==0,"lent %v: the pack is retired and deleted",lent)
        p:=&s.state.packs[0]
        if lent {
            testing.expect(t,swept.held>=SIZE && swept.bytes<SIZE,"a lent pack is held")
            testing.expect(t,p.view!=nil,"and stays mapped")
        } else {
            testing.expect(t,swept.bytes>=SIZE && swept.held==0,"a pack never lent is freed")
            testing.expect(t,p.view==nil && p.file==nil,"and closed")
        }
        testing.expect(t,!chunk_has(&watcher,address),"the watcher reads the new generation")
        for &q in watcher.state.packs {
            testing.expectf(t,!q.gone || (q.view==nil && q.file==nil),"lent %v: the watcher closes what is gone",lent)
        }
    }
}

// A full volume is No_Space, and a sweep still frees it: a pack of the
// generation that holds nothing live goes before anything is written.
@(test)
a_full_volume_is_no_space_and_a_sweep_frees_it :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-space");if folder=="" {return}
    now:=time.now()
    dead:=test_dead_object(t,folder,test_bytes(2<<20,3),time.time_add(now,-2*GRACE))
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    // Kept once, the pack joins the generation.
    first,_:=sweep(&s,{dead},{now=now})
    testing.expect(t,first.packs==0 && s.state.generation.number==1,"the pack is in the generation")
    hooks:=Hooks{limited=true}
    s.state.hooks=&hooks
    defer s.state.hooks=nil
    _,error:=put(&s,test_bytes(5000,5))
    if error==.None {error=commit(&s)}
    testing.expect_value(t,error,Error.No_Space)
    swept,sweep_error:=sweep(&s,nil,{now=now})
    testing.expect_value(t,sweep_error,Error.None)
    testing.expect(t,swept.bytes>=2<<20,"the sweep frees the dead pack")
    address,put_error:=put(&s,test_bytes(5000,5))
    testing.expect_value(t,put_error,Error.None)
    testing.expect_value(t,commit(&s),Error.None)
    test_object_bytes(t,&s,address,test_bytes(5000,5))
}

// A scrub finds a chunk whose bytes no longer match, tombstones it so no
// value reads it, and a sweep drops it. Asked only to read, it counts the
// damage and writes nothing; asked for the packs not sealed, it checks what
// their writers committed too; and it counts the packs that do not read.
@(test)
a_scrub_tombstones_a_damaged_chunk :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-scrub");if folder=="" {return}
    datas:=[3][]u8{test_bytes(9000,10),test_bytes(9000,11),test_bytes(9000,12)}
    addresses:[3]Hash
    {
        s,ok:=test_store(t,folder);if !ok {return}
        defer close(&s)
        for d,i in datas {
            addresses[i],_=put(&s,d)
            testing.expect_value(t,ref_set(&s,"keep",fmt.tprintf("%d",i),addresses[i]),Error.None)
        }
    }
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    other,_:=test_store(t,folder)
    defer close(&other)
    testing.expect(t,test_damage(&s,datas[1],4000),"the damage lands in a pack")
    // A pack its writer has not sealed, with a chunk damaged in it.
    open_data:=test_bytes(9000,13)
    put(&other,open_data)
    testing.expect_value(t,commit(&other),Error.None)
    testing.expect(t,test_damage(&other,open_data,4000),"the damage lands in the open pack")
    before,_:=usage(&s)
    seen,seen_error:=scrub(&s,1<<30,{read_only=true})
    after,_:=usage(&s)
    testing.expect(t,seen_error==.None && seen.damaged==1 && seen.finished && before==after && !s.state.shared && chunk_has(&other,address_of_bytes(datas[1])),"a scrub that only reads counts the damage and leaves it")
    seen,seen_error=scrub(&s,1<<30,{read_only=true,unsealed=true})
    testing.expect(t,seen_error==.None && seen.damaged==2 && seen.packs_damaged==0,"the pack not sealed is checked when asked")
    result,error:=scrub(&s,1<<30)
    testing.expect_value(t,error,Error.None)
    testing.expect(t,result.damaged==1 && result.finished && result.chunks>=6,"the damaged chunk is found")
    damaged:=address_of_bytes(datas[1])
    testing.expect(t,!chunk_has(&s,damaged) && !chunk_has(&other,damaged),"no value reads it")
    _,open_error:=object_open(&other,addresses[0])
    testing.expect_value(t,open_error,Error.None)
    test_object_bytes(t,&other,addresses[2],datas[2])
    // Budgets go a part at a time and begin again at the end.
    parts:=0
    for {
        part,part_error:=scrub(&s,1)
        if part_error!=.None || part.damaged>0 {break}
        parts+=1
        if part.finished || parts>100 {break}
    }
    testing.expect(t,parts>1 && parts<100,"a small budget scrubs part by part")
    swept,_:=sweep(&s,nil)
    _=swept
    put(&s,datas[1])
    testing.expect_value(t,commit(&s),Error.None)
    test_object_bytes(t,&other,addresses[1],datas[1])
    // A pack whose head does not read is counted, and its chunks are missing.
    lost:=fmt.tprintf("%s/lost",folder)
    test_dead_object(t,lost,datas[0],time.now())
    packs,_:=os.read_all_directory_by_path(strings.concatenate({lost,"/packs"},context.temp_allocator),context.temp_allocator)
    if !testing.expect_value(t,len(packs),1) {return}
    bytes,_:=os.read_entire_file(packs[0].fullpath,context.temp_allocator)
    bytes[0]~=0xff
    testing.expect(t,os.write_entire_file(packs[0].fullpath,bytes)==nil)
    reader,_:=test_store(t,lost)
    defer close(&reader)
    unread,unread_error:=scrub(&reader,1<<30,{read_only=true})
    testing.expect(t,unread_error==.None && unread.packs_damaged==1 && unread.damaged==0,"a pack that does not read is counted")
}

// A chunk found again is refreshed only once it is
// older than a quarter of GRACE, so a sweep keeps it.
@(test)
what_is_put_again_is_refreshed_after_a_quarter_of_grace :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-refresh");if folder=="" {return}
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    start:=time.now()
    at :: proc(start:time.Time,part:f64) -> time.Time {return time.time_add(start,time.Duration(part*f64(GRACE)))}
    object:=test_bytes(30000,101)
    address,_:=put(&s,object,start)
    testing.expect_value(t,commit(&s,start),Error.None)
    hooks:Hooks
    s.state.hooks=&hooks
    put(&s,object,at(start,0.125))
    testing.expect_value(t,commit(&s,at(start,0.125)),Error.None)
    testing.expect_value(t,hooks.writes,0)
    put(&s,object,at(start,0.5))
    testing.expect_value(t,commit(&s,at(start,0.5)),Error.None)
    testing.expect(t,hooks.writes>=1,"a chunk older than a quarter of grace is refreshed")
    s.state.hooks=nil
    swept,error:=sweep(&s,nil,{now=at(start,1.25)})
    testing.expect_value(t,error,Error.None)
    testing.expect(t,chunk_has(&s,address),"what was refreshed is kept")
    _,error=sweep(&s,nil,{now=at(start,2)})
    testing.expect(t,error==.None && !chunk_has(&s,address),"and goes once nothing refreshes it")
}

// A lease keeps what it names now while its holder runs, of any value of
// the process; a lease released, and one whose holder ended (its lock free),
// keeps nothing and goes.
@(test)
a_lease_holds_while_its_holder_runs :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-leases");if folder=="" {return}
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    other,ok_other:=test_store(t,folder);if !ok_other {return}
    defer close(&other)
    now:=time.now()
    old:=time.time_add(now,-2*GRACE)
    hashes:[5]Hash
    for &hash,i in hashes {hash,_=test_put(&s,test_bytes(123,u64(180+i)),old)}
    held,held_error:=lease_open(&s,{hashes[0]})
    if !testing.expect_value(t,held_error,Error.None) {return}
    defer lease_release(&held)
    testing.expect_value(t,lease_update(&held,{hashes[1]}),Error.None)
    theirs,theirs_error:=lease_open(&other,{hashes[2]})
    if !testing.expect_value(t,theirs_error,Error.None) {return}
    defer lease_release(&theirs)
    released,released_error:=lease_open(&other,{hashes[3]})
    if !testing.expect_value(t,released_error,Error.None) {return}
    testing.expect_value(t,lease_release(&released),Error.None)
    // A lease whose holder ended: the system let its lock go.
    ended:=path_in(folder,"leases","ended")
    payload:=make([]u8,len(LEASE_MAGIC)+size_of(Hash),context.temp_allocator)
    copy(payload,LEASE_MAGIC)
    copy(payload[len(LEASE_MAGIC):],hashes[4][:])
    testing.expect(t,os.write_entire_file(ended,payload)==nil)
    swept,error:=sweep(&s,nil,{now=now})
    testing.expect(t,error==.None && !swept.busy)
    kept:=[len(hashes)]bool{false,true,true,false,false}
    for hash,i in hashes {testing.expectf(t,chunk_has(&s,hash)==kept[i],"object %d is kept %v",i,kept[i])}
    testing.expect(t,!os.exists(ended),"the lease of a holder that ended goes")
    buffer:[PATH_BYTES]u8
    held_path,_:=lease_path(&held,&buffer)
    testing.expect(t,os.exists(held_path),"a held lease stays")
}

// Packs whose live and dead parts interleave, sealed and folded, so that only
// copying what lives frees what is dead: the addresses that stay.
@(private="file")
test_mixed_packs :: proc(t:^testing.T,root:string,packs:int,size:int,old,now:time.Time) -> (kept:[dynamic]Hash,dead:[dynamic]Hash) {
    kept,dead=make([dynamic]Hash,context.temp_allocator),make([dynamic]Hash,context.temp_allocator)
    for p in 0..<packs {
        s,ok:=test_store(t,root);if !ok {return}
        defer close(&s)
        for i in 0..<4 {
            a,error:=put(&s,test_bytes(size,u64(1000+p*10+i)),old)
            testing.expect_value(t,error,Error.None)
            if i==0 {
                append(&kept,a)
                testing.expect_value(t,ref_set(&s,"keep",fmt.tprintf("%d",p),a,old),Error.None)
            } else {
                append(&dead,a)
            }
        }
        testing.expect_value(t,commit(&s,old),Error.None)
    }
    s,ok:=test_store(t,root);if !ok {return}
    defer close(&s)
    _,error:=sweep(&s,dead[:],{now=now})
    testing.expect_value(t,error,Error.None)
    return
}

// On a full volume the reserve of the root is what the copies of a sweep are
// written in: without one the packs that mix live and dead wait and the sweep
// says so; with one they go, as many as its room copies, and it is made again.
@(test)
a_reserve_lets_a_sweep_compact_on_a_full_volume :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-reserve");if folder=="" {return}
    now:=time.now()
    old:=time.time_add(now,-2*GRACE)
    Case :: struct {name:string,reserve,room:i64,compacts,complete,again:bool}
    cases:=[?]Case{
        {"none",0,0,false,false,false},
        {"room for all",0,64<<20,true,true,false},
        {"reserve",4<<20,0,true,true,true},
        {"kept with room",4<<20,64<<20,true,true,true},
        {"too small",512<<10,0,false,false,false},
    }
    for c in cases {
        root:=fmt.tprintf("%s/%s",folder,strings.concatenate({"r-",c.name},context.temp_allocator))
        kept,dead:=test_mixed_packs(t,root,1,1<<20,old,now)
        if len(kept)==0 {return}
        s,ok:=test_store(t,root);if !ok {return}
        defer close(&s)
        reserve_keep(&s,c.reserve)
        testing.expect_value(t,reserve_bytes(&s),c.reserve)
        hooks:=Hooks{limited=true,space=c.room}
        s.state.hooks=&hooks
        defer s.state.hooks=nil
        before,_:=usage(&s)
        swept,error:=sweep(&s,nil,{now=now})
        after,_:=usage(&s)
        testing.expectf(t,swept.duration_ns>0,"%s: it says how long it took",c.name)
        testing.expectf(t,(swept.packs_compacted==1)==c.compacts,"%s: %v",c.name,swept)
        testing.expectf(t,chunk_has(&s,dead[0])!=c.compacts,"%s: the dead go when their pack does",c.name)
        if c.compacts {
            testing.expectf(t,error==.None && swept.bytes_freed==before.bytes-after.bytes && swept.bytes_freed>=3<<20,"%s: %v %v, the folder shrank by %d",c.name,error,swept,before.bytes-after.bytes)
            testing.expectf(t,swept.bytes_live>=1<<20 && swept.bytes_live<2<<20,"%s: what lives is counted: %d",c.name,swept.bytes_live)
        }
        if c.complete {testing.expect_value(t,swept.incomplete_reason,Sweep_Incomplete.None)}
        testing.expectf(t,(reserve_bytes(&s)==c.reserve && c.reserve>0)==c.again,"%s: the reserve is there again: %d",c.name,reserve_bytes(&s))
        s.state.hooks=nil
        test_object_bytes(t,&s,kept[0],test_bytes(1<<20,1000))
    }
}

// Where the reserve copies some of the packs and not all, the sweep takes
// those, says the volume had no room, and the next ones take the rest.
@(test)
a_sweep_short_of_room_leaves_packs_to_the_next :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-reserve-part");if folder=="" {return}
    now:=time.now()
    old:=time.time_add(now,-2*GRACE)
    PACKS :: 6
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    kept:=make([dynamic]Hash,context.temp_allocator)
    // Each pack alone is above PACK_SMALL's merge by being mostly dead.
    all_dead:=make([dynamic]Hash,context.temp_allocator)
    for p in 0..<PACKS {
        w,opened:=test_store(t,folder);if !opened {return}
        for i in 0..<4 {
            a,_:=put(&w,test_bytes(1<<20,u64(2000+p*10+i)),old)
            if i==0 {
                append(&kept,a)
                testing.expect_value(t,ref_set(&w,"keep",fmt.tprintf("%d",p),a,old),Error.None)
            } else {
                append(&all_dead,a)
            }
        }
        testing.expect_value(t,commit(&w,old),Error.None)
        close(&w)
    }
    reserve_keep(&s,4<<20)
    hooks:=Hooks{limited=true}
    s.state.hooks=&hooks
    defer s.state.hooks=nil
    first,error:=sweep(&s,nil,{now=now})
    testing.expectf(t,error==.None && first.incomplete_reason==.No_Room && first.packs_compacted>0 && first.packs_compacted<PACKS,"%v %v",error,first)
    rounds:=1
    for ;rounds<PACKS;rounds+=1 {
        next,next_error:=sweep(&s,nil,{now=now})
        testing.expect_value(t,next_error,Error.None)
        if next.incomplete_reason==.None {break}
    }
    testing.expect(t,rounds<PACKS,"what each frees lets the next take more")
    for a in all_dead {testing.expect(t,!chunk_has(&s,a))}
    testing.expect_value(t,reserve_bytes(&s),4<<20)
    s.state.hooks=nil
    for a,p in kept {test_object_bytes(t,&s,a,test_bytes(1<<20,u64(2000+p*10)))}
}

// The options make the reserve, keep it and remove it; a volume it would fill gets none.
@(test)
a_sweep_keeps_the_reserve_it_is_asked_for :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-reserve-size");if folder=="" {return}
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    hooks:=Hooks{limited=true}
    s.state.hooks=&hooks
    defer s.state.hooks=nil
    MIB :: i64(1<<20)
    for step,i in ([?]struct{room,asked,held:i64}{
        {64*MIB,0,0},
        {64*MIB,3*MIB+5,3*MIB+5},
        {64*MIB,0,3*MIB+5},
        {64*MIB,2*MIB,2*MIB},
        {64*MIB,-1,0},
        {5*MIB,4*MIB,0},
    }) {
        hooks.space=step.room
        swept,error:=sweep(&s,nil,{reserve=step.asked})
        testing.expectf(t,error==.None && swept.incomplete_reason==.None && reserve_bytes(&s)==step.held,"step %d: %v, %d held",i,error,reserve_bytes(&s))
    }
}

// A sweep says why it left what it could have reclaimed.
@(test)
a_sweep_says_why_it_is_incomplete :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-incomplete");if folder=="" {return}
    now:=time.now()
    for reason in ([?]Sweep_Incomplete{.None,.Busy,.Unreadable,.Undeletable}) {
        root:=fmt.tprintf("%s/%v",folder,reason)
        test_dead_object(t,root,test_bytes(100<<10,u64(reason)+1),time.time_add(now,-2*GRACE))
        s,ok:=test_store(t,root);if !ok {return}
        defer close(&s)
        other,_:=test_store(t,root)
        defer close(&other)
        hooks:Hooks
        s.state.hooks=&hooks
        live:=make([dynamic]Hash,context.temp_allocator)
        #partial switch reason {
        case .Busy: put(&other,test_bytes(100,9),now)
        case .Unreadable: append(&live,Hash{0=7})
        case .Undeletable: hooks.undeletable=true
        }
        swept,error:=sweep(&s,live[:],{now=now})
        s.state.hooks=nil
        testing.expectf(t,error==.None && swept.incomplete_reason==reason,"%v: %v %v",reason,error,swept)
    }
}

// What its caller calls dead goes however fresh it is, whoever wrote it and
// whatever since says, but for what a root still reaches; and what a lent pack
// held counts among what the folder gave back.
@(test)
a_sweep_takes_the_dead_it_is_told_however_fresh :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-sweep-told");if folder=="" {return}
    now:=time.now()
    other,opened:=test_store(t,folder);if !opened {return}
    theirs,_:=put(&other,test_bytes(1<<20,1))
    close(&other)
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    told,_:=put(&s,test_bytes(1<<20,2))
    uploaded,_:=put(&s,test_bytes(1<<20,3))
    rooted,_:=put(&s,test_bytes(1<<20,4))
    testing.expect_value(t,commit(&s),Error.None)
    dead:=make(map[Hash]struct{},context.temp_allocator)
    buffer:=make([]u8,CHUNK_MAX,context.temp_allocator)
    leaves:=make([dynamic]Hash,context.temp_allocator)
    for a in ([]Hash{theirs,told,rooted}) {
        bytes,re:=chunk_read(&s,a,buffer)
        n,pe:=node_parse(bytes)
        testing.expect(t,re==.None && pe==.None && n.level==0)
        dead[a]={}
        for e in n.entries {
            dead[e.address]={}
            if a!=rooted {append(&leaves,e.address)}
        }
    }
    options:=Sweep_Options{now=now,reclaim=true,wait=true,since=time.time_add(now,-time.Hour)}
    kept,ke:=sweep(&s,{rooted},options)
    testing.expect(t,ke==.None && chunk_here(&s,theirs) && chunk_here(&s,told) && chunk_here(&s,uploaded),"since keeps all of it")
    // One a reader holds mapped is freed as this value closes.
    o,oe:=object_open(&s,told)
    testing.expect_value(t,oe,Error.None)
    object_close(&o)
    before,_:=usage(&s)
    options.dead=dead
    swept,se:=sweep(&s,{rooted},options)
    after,_:=usage(&s)
    testing.expect(t,se==.None && !chunk_here(&s,theirs) && !chunk_here(&s,told),"what is dead goes")
    for a in leaves {testing.expect(t,!chunk_here(&s,a),"with all it held")}
    testing.expect(t,chunk_here(&s,uploaded) && chunk_here(&s,rooted),"and nothing else")
    testing.expectf(t,swept.held>0 && swept.bytes_freed>=2<<20 && swept.bytes_freed==before.bytes-after.bytes,"%d freed, the folder shrank by %d: %v",swept.bytes_freed,before.bytes-after.bytes,kept)
}
