package store

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:std/base"

@(test)
refs_set_get_replace_remove_and_list :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-refs");if folder=="" {return}
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    one,_:=test_put(&s,transmute([]u8)string("one"))
    two,_:=test_put(&s,transmute([]u8)string("two"))
    _,missing:=ref_get(&s,"library","knight")
    testing.expect_value(t,missing,Error.Missing)
    testing.expect_value(t,ref_set(&s,"library","knight",one),Error.None)
    testing.expect_value(t,ref_set(&s,"library","castle-2.v1",two,time.Time{_nsec=7}),Error.None)
    testing.expect_value(t,ref_set(&s,"derived","knight",two),Error.None)
    got,error:=ref_get(&s,"library","knight")
    testing.expect(t,error==.None && got==one)
    testing.expect_value(t,ref_set(&s,"library","knight",two),Error.None)
    got,_=ref_get(&s,"library","knight")
    testing.expect(t,got==two,"set replaces the ref")
    refs,list_error:=ref_list(&s,"library")
    defer ref_list_delete(refs)
    testing.expect_value(t,list_error,Error.None)
    testing.expect_value(t,len(refs),2)
    for ref in refs {testing.expect(t,ref.name=="knight" || ref.name=="castle-2.v1",ref.name)}
    for ref in refs {testing.expect(t,(ref.time==7)==(ref.name=="castle-2.v1"),"a ref lists when it was set")}
    testing.expect_value(t,ref_remove(&s,"library","knight"),Error.None)
    testing.expect_value(t,ref_remove(&s,"library","knight"),Error.Missing)
    after,_:=ref_list(&s,"library",context.temp_allocator)
    testing.expect(t,len(after)==1 && after[0].name=="castle-2.v1" && after[0].hash==two)
    none,none_error:=ref_list(&s,"nobody",context.temp_allocator)
    testing.expect(t,none_error==.None && len(none)==0,"an unknown namespace has no refs")
    got,_=ref_get(&s,"derived","knight")
    testing.expect(t,got==two,"namespaces are apart")
    root:=default_root(context.temp_allocator)
    machine:=machine_root(&Store{root=root})
    testing.expect_value(t,machine,machine_folder())
    if machine!="" {
        versioned:=fmt.tprintf("%s%s",machine,LAYOUT_FOLDER)
        testing.expect_value(t,machine_root(&Store{root=versioned}),machine)
    }
}

@(test)
a_read_index_refreshes_once_for_many_package_lookups :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-read-index");if folder=="" {return}
    reader,ok:=test_store(t,folder);if !ok {return}
    defer close(&reader)
    writer,opened:=test_store(t,folder);if !opened {return}
    defer close(&writer)
    text:=transmute([]u8)string("a record")
    record,put_error:=test_put(&writer,text)
    if !testing.expect_value(t,put_error,Error.None) {return}
    names:[12]string
    for &name,k in names {
        name=fmt.tprintf("package-%d",k)
        testing.expect_value(t,ref_set(&writer,"manifests",name,record),Error.None)
        testing.expect_value(t,ref_set(&writer,"builds",name,record),Error.None)
    }
    hooks:Hooks
    reader.state.hooks=&hooks
    defer reader.state.hooks=nil
    index:=read_index(&reader)
    listings:=hooks.listings
    testing.expect(t,listings>0,"a new pass sees commits from another Store")
    for name in names {
        for namespace in ([2]string{"manifests","builds"}) {
            address,error:=ref_get(&index,namespace,name)
            testing.expect(t,error==.None && address==record)
            testing.expect(t,chunk_has(&index,address) && test_holds(&index,address,text))
        }
    }
    testing.expect_value(t,hooks.listings,listings)

    buffer:=make([]u8,CHUNK_MAX,context.temp_allocator)
    _,missing:=chunk_read(&index,address_of_bytes(transmute([]u8)string("absent")),buffer)
    testing.expect_value(t,missing,Error.Missing)
    listings=hooks.listings
    for name in names {
        _,ref_error:=ref_get(&index,"missing",name)
        testing.expect_value(t,ref_error,Error.Missing)
        _,chunk_error:=chunk_read(&index,address_of_bytes(transmute([]u8)name),buffer)
        testing.expect_value(t,chunk_error,Error.Missing)
    }
    testing.expect_value(t,hooks.listings,listings)

    testing.expect_value(t,ref_set(&writer,"builds","new",record),Error.None)
    _,missing=ref_get(&index,"builds","new")
    testing.expect_value(t,missing,Error.Missing)
    testing.expect_value(t,hooks.listings,listings)
    _,visible:=ref_get(&reader,"builds","new")
    testing.expect_value(t,visible,Error.None)
}

// A packs folder that kept its time since it was listed, settled then, is
// not listed again: a reader still sees what another Store commits to the
// pack it writes, and once that one makes a new pack, the folder changes and
// is listed again.
@(test)
a_settled_packs_folder_is_not_listed_again_and_its_changes_are_seen :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-settled-packs");if folder=="" {return}
    writer,opened:=test_store(t,folder);if !opened {return}
    defer close(&writer)
    text:=transmute([]u8)string("a record")
    record,put_error:=test_put(&writer,text)
    if !testing.expect_value(t,put_error,Error.None) {return}
    testing.expect_value(t,ref_set(&writer,"builds","first",record),Error.None)
    packs:=fmt.tprintf("%s/packs",folder)
    settle :: proc(packs:string) {
        past:=time.time_add(time.now(),-time.Minute)
        os.change_times(packs,past,past)
    }
    settle(packs)
    reader,ok:=test_store(t,folder);if !ok {return}
    defer close(&reader)
    hooks:Hooks
    reader.state.hooks=&hooks
    defer reader.state.hooks=nil
    _,seen:=ref_get(&reader,"builds","first")
    testing.expect_value(t,seen,Error.None)
    listings:=hooks.listings
    testing.expect_value(t,ref_set(&writer,"builds","second",record),Error.None)
    _,grown:=ref_get(&reader,"builds","second")
    testing.expect_value(t,grown,Error.None)
    testing.expect_value(t,hooks.listings-listings,1) // the folder of the generations alone

    // The writer's next pack is a new file of the folder.
    close(&writer)
    other,reopened:=test_store(t,folder);if !reopened {return}
    defer close(&other)
    testing.expect_value(t,ref_set(&other,"builds","third",record),Error.None)
    _,made:=ref_get(&reader,"builds","third")
    testing.expect_value(t,made,Error.None)
    testing.expect_value(t,hooks.listings-listings,3) // and the packs folder, which changed
}

// A pack another Store makes right after the packs folder is listed, in the
// tick of the time the folder had, is seen by the next read: the listing is
// trusted only when the folder was settled before it was looked at, however
// long the packs it lists take to read.
@(test)
a_pack_made_while_the_packs_folder_is_read_is_seen_by_the_next_read :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-listed-packs");if folder=="" {return}
    writer,opened:=test_store(t,folder);if !opened {return}
    defer close(&writer)
    record,put_error:=test_put(&writer,transmute([]u8)string("a record"))
    if !testing.expect_value(t,put_error,Error.None) {return}
    testing.expect_value(t,ref_set(&writer,"builds","first",record),Error.None)
    close(&writer)
    Late :: struct {t:^testing.T,folder,packs:string,record:Hash,tick:time.Time,done:bool}
    late:=Late{t=t,folder=folder,packs=fmt.tprintf("%s/packs",folder),record=record}
    // Not settled yet when the folder is looked at.
    late.tick=time.time_add(time.now(),-time.Second)
    os.change_times(late.packs,late.tick,late.tick)
    reader,ok:=test_store(t,folder);if !ok {return}
    defer close(&reader)
    hooks:=Hooks{data=&late,listed=proc(data:rawptr,path:string) {
        late:=(^Late)(data)
        if late.done || path!=late.packs {return}
        late.done=true
        other,opened:=test_store(late.t,late.folder);if !opened {return}
        testing.expect_value(late.t,ref_set(&other,"builds","late",late.record),Error.None)
        close(&other)
        // In the same tick of the folder's time, and read for longer than it takes to settle.
        os.change_times(late.packs,late.tick,late.tick)
        time.sleep(PACKS_SETTLED+100*time.Millisecond)
    }}
    reader.state.hooks=&hooks
    defer reader.state.hooks=nil
    _,seen:=ref_get(&reader,"builds","first")
    testing.expect_value(t,seen,Error.None)
    testing.expect(t,late.done,"the packs folder was listed")
    _,made:=ref_get(&reader,"builds","late")
    testing.expect_value(t,made,Error.None)
}

// A pack whose new commits name a pack this value never saw grows the packs
// it knows while their files are read without listing the folder; the read
// goes on over the grown packs, then lists the folder for the one it lacks.
@(test)
a_commit_that_names_an_unseen_pack_is_read_without_listing_the_folder :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-unseen-pack");if folder=="" {return}
    writer,opened:=test_store(t,folder);if !opened {return}
    defer close(&writer)
    record,put_error:=test_put(&writer,transmute([]u8)string("a record"))
    if !testing.expect_value(t,put_error,Error.None) {return}
    testing.expect_value(t,ref_set(&writer,"builds","first",record),Error.None)
    packs:=fmt.tprintf("%s/packs",folder)
    past:=time.time_add(time.now(),-time.Minute)
    os.change_times(packs,past,past)
    reader,ok:=test_store(t,folder);if !ok {return}
    defer close(&reader)
    _,seen:=ref_get(&reader,"builds","first")
    testing.expect_value(t,seen,Error.None)
    known:=len(reader.state.packs)
    // Exactly full: the pack the tombstone names moves the packs elsewhere.
    shrink(&reader.state.packs)
    testing.expect_value(t,cap(reader.state.packs),known)

    st,taken:=stage_take(&writer)
    if !testing.expect_value(t,taken,Error.None) {return}
    payload:=Tomb_Payload{writer={1=0xee},seq=7}
    testing.expect_value(t,stage_frame(st,.Tombstone,record,mem.ptr_to_bytes(&payload)),Error.None)
    testing.expect_value(t,stage_write(&writer,st,time.now()._nsec),Error.None)
    stage_give(&writer,st)
    testing.expect_value(t,commit(&writer),Error.None)
    testing.expect_value(t,ref_set(&writer,"builds","second",record),Error.None)
    os.change_times(packs,past,past)

    _,grown:=ref_get(&reader,"builds","second")
    testing.expect_value(t,grown,Error.None)
    testing.expect_value(t,len(reader.state.packs),known+1)
    testing.expect(t,reader.state.packs[known].gone,"the pack it names is not in the folder")
}

// A ref set while the clock was ahead is replaced and removed by what is
// written after the clock is right again, or behind, from any Store and
// whether a pack or a generation holds it.
@(test)
a_later_write_of_a_ref_holds_whatever_the_clock_says :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-ref-clock");if folder=="" {return}
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    one,_:=test_put(&s,transmute([]u8)string("one"))
    two,_:=test_put(&s,transmute([]u8)string("two"))
    now:=time.now()
    ahead,behind:=time.time_add(now,24*time.Hour),time.time_add(now,-2*time.Hour)
    for swept in ([2]bool{false,true}) {
        testing.expect_value(t,refs_set(&s,{{"ops","a",one},{"ops","b",one},{"ops","c",one}},ahead),Error.None)
        if swept {
            _,error:=sweep(&s,nil)
            testing.expect_value(t,error,Error.None)
        }
        other,opened:=test_store(t,folder);if !opened {return}
        defer close(&other)
        testing.expect_value(t,ref_set(&other,"ops","a",two,now),Error.None)
        testing.expect_value(t,ref_set(&other,"ops","b",two,behind),Error.None)
        testing.expect_value(t,ref_remove(&other,"ops","c",now),Error.None)
        for name in ([2]string{"a","b"}) {
            got,error:=ref_get(&s,"ops",name)
            testing.expectf(t,error==.None && got==two,"swept %v: %s names what was written last",swept,name)
        }
        _,gone:=ref_get(&s,"ops","c")
        testing.expectf(t,gone==.Missing,"swept %v: the removed ref is gone: %v",swept,gone)
        testing.expect_value(t,ref_set(&s,"ops","a",one,behind),Error.None)
        got,_:=ref_get(&other,"ops","a")
        testing.expectf(t,got==one,"swept %v: and is set again",swept)
    }
}

// Two writers that did not see each other give a name the same time: every
// reader takes the same frame, whichever pack it read first and whether a
// generation folded one of them, both or none; a set stands over a removal.
@(test)
refs_of_one_time_are_read_alike_by_every_reader :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-ref-ties");if folder=="" {return}
    now:=time.now()
    // Writes a frame without reading the root, as a writer that raced would.
    race :: proc(t:^testing.T,s:^Store,hash:Hash,at:time.Time) {
        st,taken:=stage_take(s)
        if !testing.expect_value(t,taken,Error.None) {return}
        defer stage_give(s,st)
        testing.expect_value(t,ref_stage(st,"cache-x","a",hash,at._nsec),Error.None)
        testing.expect_value(t,stage_write(s,st,at._nsec),Error.None)
        testing.expect_value(t,commit(s,at),Error.None)
    }
    low,high:=Hash{0=1,31=9},Hash{0=2}
    for hashes,i in ([?][2]Hash{{low,high},{high,low},{{},high},{high,{}}}) {
        root:=fmt.tprintf("%s/%d",folder,i)
        a,ok_a:=test_store(t,root);if !ok_a {return}
        b,ok_b:=test_store(t,root);if !ok_b {return}
        defer close(&b)
        race(t,&a,hashes[0],now)
        race(t,&b,hashes[1],now)
        agree :: proc(t:^testing.T,root,what:string,case_index:int,readers:..^Store) {
            fresh,ok:=test_store(t,root);if !ok {return}
            defer close(&fresh)
            for s in readers {
                got,error:=ref_get(s,"cache-x","a")
                testing.expectf(t,error==.None && got==(Hash{0=2}),"case %d, %s: %v %x",case_index,what,error,got[0])
            }
            got,_:=ref_get(&fresh,"cache-x","a")
            testing.expectf(t,got==(Hash{0=2}),"case %d, %s: a fresh reader takes it too: %x",case_index,what,got[0])
        }
        agree(t,root,"both packs open",i,&a,&b)
        // The sweep folds the pack of a alone, while b still writes its own.
        close(&a)
        sweeper,ok:=test_store(t,root);if !ok {return}
        defer close(&sweeper)
        _,error:=sweep(&sweeper,nil,{now=now})
        testing.expect_value(t,error,Error.None)
        agree(t,root,"one folded",i,&sweeper,&b)
        _,error=sweep(&b,nil,{now=now})
        testing.expect_value(t,error,Error.None)
        agree(t,root,"both folded",i,&sweeper,&b)
        testing.expect_value(t,ref_set(&sweeper,"cache-x","a",low,now),Error.None)
        got,_:=ref_get(&b,"cache-x","a")
        testing.expectf(t,got==low,"case %d: a write that saw them stands over both",i)
    }
}

// Of a name given twice in one commit the last stands, whatever its address.
@(test)
the_last_of_a_name_set_twice_stands :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"store-ref-twice");if folder=="" {return}
    s,ok:=test_store(t,folder);if !ok {return}
    defer close(&s)
    low,high:=Hash{0=1},Hash{0=2}
    for order,i in ([2][2]Hash{{low,high},{high,low}}) {
        testing.expect_value(t,refs_set(&s,{{"ops","a",order[0]},{"ops","b",low},{"ops","a",order[1]}}),Error.None)
        got,_:=ref_get(&s,"ops","a")
        testing.expectf(t,got==order[1],"order %d",i)
    }
}
