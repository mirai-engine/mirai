package core

import "base:runtime"
import "core:mem"
import "core:slice"

// Makes, frees, copies, swaps and clears the structs a World_Info describes:
// a World, the Shared of its application and the Editor, each a struct of
// tables and storages at the offsets its lists give.

@(private="file")
table_of :: #force_inline proc "contextless" (data:rawptr,t:^Table_Info) -> ^Raw_Table {return cast(^Raw_Table)(uintptr(data)+t.offset)}

@(private)
storage_of :: #force_inline proc "contextless" (data:rawptr,s:^Storage_Info) -> rawptr {return rawptr(uintptr(data)+s.offset)}

@(private="file")
entities_of :: #force_inline proc "contextless" (info:^World_Info,world:rawptr) -> ^Entities {return cast(^Entities)(uintptr(world)+info.entities)}

@(private)
ids_of :: #force_inline proc "contextless" (info:^World_Info,world:rawptr,id:int) -> ^Table(Id) {
    return cast(^Table(Id))table_of(world,&info.tables[id])
}

@(private="file")
revisions_of :: #force_inline proc "contextless" (info:^World_Info,world:rawptr) -> []u64 {
    return world_revisions(world_ref(world,info))
}

@(private)
storage_free :: proc(s:^Storage_Info,value:rawptr) {
    if s.procs.free!=nil {s.procs.free(value)} else {value_free(value,s.info)}
}

// kept: into the copy a history keeps.
@(private)
storage_copy :: proc(s:^Storage_Info,dst,src:rawptr,kept:bool) -> bool {
    copy:=kept && s.procs.copy_kept!=nil?s.procs.copy_kept:s.procs.copy
    switch {
    case copy!=nil: return copy(dst,src)
    case s.flat:    mem.copy(dst,src,s.info.size)
    case:           return value_copy(dst,src,s.info)
    }
    return true
}

// Materializes the components that storages keep for a saved world.
world_prepare_save :: proc(world:World_Ref) -> bool {
    if world.place!=.World || world.info==nil || world.data==nil {return false}
    for &storage in world.info.storages {
        if storage.place!=.World || storage.procs.save_prepare==nil {continue}
        if !storage.procs.save_prepare(storage_of(world.data,&storage),world) {return false}
    }
    return true
}

// Starts the struct of a place: its tables empty and its storages at their
// defaults. False without memory, with a struct that world_destroy frees.
world_init :: proc(info:^World_Info,place:Place,data:rawptr,allocator:runtime.Allocator) -> bool {
    context.allocator=allocator
    es:^Entities
    if place==.World {
        es=entities_of(info,data)
        if uint(len(info.tables))>uint(max(u32)) || !entities_init(es,allocator) ||
           !entities_tables(es,len(info.tables)) {return false}
    }
    for &t,at in info.tables {
        if t.place!=place {continue}
        table:=table_of(data,&t)
        raw_init(table,t.name,allocator)
        // Its place in info.tables is where settle finds what it has pending.
        if es!=nil {raw_follow(table,es,at)}
        table.base,table.single=t.base,t.single
        if len(t.locks)>0 {table.lock_plan=&t.locks}
    }
    for &s in info.storages {
        if s.place==place && !s.by_world && s.default!=nil {s.default(storage_of(data,&s))}
    }
    // What a storage starts as is its first value: who reads it by change takes it.
    if place==.World {revisions_moved(revisions_of(info,data))}
    return true
}

world_destroy :: proc(info:^World_Info,place:Place,data:rawptr) {
    for &t in info.tables {
        if t.place==place {raw_destroy(table_of(data,&t),t.info.size)}
    }
    for &s in info.storages {
        if s.place!=place {continue}
        if !s.by_world {
            storage_free(&s,storage_of(data,&s))
            continue
        }
        held:=cast(^By_World(u8))storage_of(data,&s)
        for entry in held.entries {
            if entry.value==nil {continue}
            storage_free(&s,entry.value)
            by_world_release(held,entry.value)
        }
        delete(held.entries)
    }
    if place==.World {entities_destroy(entities_of(info,data))}
}

// Makes the World dst a copy of src; what says transient stays. False
// without memory: dst is left partial, to destroy or to copy over.
world_copy :: proc(info:^World_Info,dst,src:rawptr) -> bool {return copy_marked(info,dst,src,nil)}

// The copy a history keeps: for a dst that is a copy of src, it copies again
// only the tables that changed (raw_copy_changed) and the storages whose
// revision moved since the marks, which it updates: copy_marks_count of them,
// one per table by its index in tables, then one per storage; with fewer it
// copies whole. dst is only copied back with world_copy: the storages that
// provide a copy_kept hook hold there only what that needs.
world_copy_changed :: proc(info:^World_Info,dst,src:rawptr,marks:[]Copy_Mark) -> bool {
    return copy_marked(info,dst,src,len(marks)<copy_marks_count(info)?nil:marks)
}

// The index of the entities by Id comes with them and goes on following the
// table of Id that comes with it.
@(private="file")
copy_marked :: proc(info:^World_Info,dst,src:rawptr,marks:[]Copy_Mark) -> bool {
    if dst==src {return true}
    changed:=marks!=nil
    to,from:=entities_of(info,dst),entities_of(info,src)
    context.allocator=to.generation.allocator
    found:=settles(info)
    synced:=found.id>=0 && ids_synced(from,ids_of(info,src,found.id))
    if !entities_copy(to,from) {return false}
    for &t,at in info.tables {
        if t.place!=.World {continue}
        if changed {
            if !raw_copy_changed(table_of(dst,&t),table_of(src,&t),t.info,t.flat,&marks[at]) {return false}
        } else if !raw_copy(table_of(dst,&t),table_of(src,&t),t.info,t.flat) {return false}
    }
    to_revisions,from_revisions:=revisions_of(info,dst),revisions_of(info,src)
    first:=len(info.tables)
    for &s,k in info.storages {
        if s.place!=.World || s.local {continue}
        a,b:=storage_of(dst,&s),storage_of(src,&s)
        if changed && !storage_changed(&marks[first+k],from_revisions[k]) {
            when CHECK_WRITES {if s.procs.copy==nil && s.procs.copy_kept==nil {storage_check(a,b,s.info,s.name)}}
            continue
        }
        if !storage_copy(&s,a,b,changed) {return false}
        if changed {storage_copied(&marks[first+k],&to_revisions[k],from_revisions[k])}
    }
    if !changed {revisions_copied(to_revisions,from_revisions)}
    if found.id>=0 {ids_moved(to,ids_of(info,dst,found.id),synced)}
    return true
}

// Whether a World still has a table, or a storage, as the copy a mark is of
// took it: nothing of it is to bring back from that copy.
@(private)
table_kept :: #force_inline proc "contextless" (t:^Raw_Table,mark:Copy_Mark) -> bool {
    return mark.valid && mark.version==t.version && mark.layout==t.layout && len(t.pending)==0
}

@(private="file")
storage_kept :: #force_inline proc "contextless" (revisions:[]u64,k:int,mark:Copy_Mark) -> bool {
    return mark.valid && mark.version==revisions[k]
}

// Makes the World dst what src holds, for a src that world_copy_changed
// keeps as a copy of dst with marks: the tables dst still has as that copy
// took them, with nothing pending, and the storages whose revision did not
// move since, stay as they are, and their readers see no change. A table of
// flat values that still holds the rows of the copy, on and off, takes back
// in place the rows that differ (raw_restore): its readers see those rows
// alone; a storage of plain data takes back its bytes. The other tables and
// storages are copied into stage, a third World, and then traded with dst
// without allocating, and their readers read them whole. All or nothing:
// false without memory, with dst as it was. With fewer marks than
// copy_marks_count all of it is copied and traded. mixed: stage is left with
// parts of several Worlds, to stage another copy in or to clear, never to
// run; false after all of it was traded.
world_restore :: proc(info:^World_Info,dst,src,stage:rawptr,marks:[]Copy_Mark) -> (ok,mixed:bool) {
    if dst==src {return true,false}
    if len(marks)<copy_marks_count(info) {
        if !world_copy(info,stage,src) {return false,true}
        world_swap(info,dst,stage)
        return true,false
    }
    return restore_marked(info,dst,src,stage,marks,nil)
}

// A prediction belongs to its original live world. Other histories retain
// their own marks. A successful restore advances equal marks in this ring.
prediction_restore :: proc(h:^Prediction_History,index:int,w:World_Ref,stage:rawptr,parked:[]Copy_Mark=nil) -> bool {
    if h==nil || uint(index)>=uint(len(h.frames)) || w.info!=h.info ||
       w.place!=.World || w.data!=h.source || stage==nil || stage==w.data {return false}
    p:=&h.frames[index]
    if !p.valid {return false}
    // A check restores into its separate timeline. Its stamps have no
    // relationship to those in the live history, even when equal.
    if parked!=nil {
        if len(parked)!=len(p.marks) {return false}
        mem.zero_slice(parked)
        ok,_:=restore_marked(w.info,w.data,nil,stage,parked,p,true)
        return ok
    }
    if ok,_:=restore_marked(w.info,w.data,nil,stage,p.marks,p);!ok {return false}
    for &other in h.frames {
        if &other!=p {copy_marks_follow(w,p.marks,other.marks)}
    }
    copy_marks_follow(w,p.marks,p.marks)
    return true
}

// Mark the end of a fixed step. At entry to the next step only columns
// changed by frame logic or the input driver are new replay inputs.
prediction_boundary :: proc(w:World_Ref,marks:[]Copy_Mark) {
    assert(len(marks)==copy_marks_count(w.info))
    for &t,i in w.info.tables {
        if t.place!=.World {continue}
        live:=world_table_at(w,&t)
        marks[i]={live.version,live.layout,true}
    }
    for revision,i in world_revisions(w) {marks[len(w.info.tables)+i]={revision,0,true}}
}

// After comparing the preceding tick in full, carry its results forward.
// Only the columns the host wrote between ticks come from the next slot.
prediction_inputs :: proc(h:^Prediction_History,index:int,w:World_Ref,stage:rawptr,
                          prior,entry,work:[]Copy_Mark) -> bool {
    if h==nil || uint(index)>=uint(len(h.frames)) || w.info!=h.info ||
       w.data!=h.source || stage==nil || stage==w.data || !h.frames[index].valid ||
       len(prior)!=copy_marks_count(w.info) || len(entry)!=len(prior) || len(work)!=len(prior) {return false}
    prediction_boundary(w,work)
    for &mark,i in work {mark.valid=prior[i]==entry[i]}
    ok,_:=restore_marked(h.info,w.data,nil,stage,work,&h.frames[index],true)
    return ok
}

@(private="file")
restore_table :: #force_inline proc(src:rawptr,t:^Table_Info,at:int,p:^Prediction) -> (
    table:^Raw_Table,patch:^Prediction_Patch,
) {
    if p==nil {return table_of(src,t),nil}
    if len(p.patches)>0 {
        delta:=&p.patches[at]
        if delta.base!=nil {return &delta.base.table,delta}
    }
    return p.tables[at],nil
}

@(private="file")
restore_storage :: #force_inline proc(src:rawptr,s:^Storage_Info,k:int,p:^Prediction) -> rawptr {
    if p!=nil {return p.storages[k]}
    return storage_of(src,s)
}

@(private="file")
restore_marked :: proc(info:^World_Info,dst,src,stage:rawptr,marks:[]Copy_Mark,p:^Prediction,parked:=false) -> (ok,mixed:bool) {
    to,held:=entities_of(info,dst),entities_of(info,stage)
    context.allocator=held.generation.allocator
    found:=settles(info)
    synced,keep_ids,rebuild_ids:=false,false,false
    if p==nil {
        from:=entities_of(info,src)
        synced=found.id>=0 && ids_synced(from,ids_of(info,src,found.id))
        if !entities_copy(held,from) {return false,true}
    } else {
        synced=p.synced
        if !prediction_entities(held,&p.entities,p.indexed) {return false,true}
        if !p.indexed {
            ids:=ids_of(info,dst,found.id)
            keep_ids=table_kept(raw(ids),marks[found.id]) && ids_synced(to,ids)
            rebuild_ids= !keep_ids
        }
    }
    revisions,staged:=revisions_of(info,dst),revisions_of(info,stage)
    first:=len(info.tables)
    for &t,at in info.tables {
        if t.place!=.World {continue}
        live:=table_of(dst,&t)
        from,patch:=restore_table(src,&t,at,p)
        if !rebuild_ids || at!=found.id {
            if table_kept(live,marks[at]) || t.flat && restore_since(live,from,marks[at])>=0 {continue}
        }
        prepared:=table_of(stage,&t)
        if !raw_copy(prepared,from,t.info,t.flat) {return false,true}
        if patch!=nil {prediction_apply(prepared,t.info.size,patch)}
    }
    if rebuild_ids && !ids_rebuild(held,ids_of(info,stage,found.id)) {return false,true}
    for &s,k in info.storages {
        if s.place!=.World || s.local || storage_kept(revisions,k,marks[first+k]) || s.flat && s.procs=={} {continue}
        if !storage_copy(&s,storage_of(stage,&s),restore_storage(src,&s,k,p),false) {return false,true}
    }
    if keep_ids {
        next:=held.ids.next
        to.ids,held.ids=held.ids,to.ids
        held.ids.next=next
    }
    slice.ptr_swap_non_overlapping(to,held,size_of(Entities))
    for &t,at in info.tables {
        if t.place!=.World {continue}
        live:=table_of(dst,&t)
        from,patch:=restore_table(src,&t,at,p)
        if table_kept(live,marks[at]) {
            table_waits(live,false)
        } else if since:=restore_since(live,from,marks[at]);t.flat && since>=0 {
            raw_restore(live,from,t.info.size,since,patch)
        } else {raw_swap(live,table_of(stage,&t))}
    }
    for &s,k in info.storages {
        if s.place!=.World || s.local || storage_kept(revisions,k,marks[first+k]) {continue}
        x,y:=storage_of(dst,&s),storage_of(stage,&s)
        if s.flat && s.procs=={} {mem.copy(x,restore_storage(src,&s,k,p),s.info.size)} else if s.procs.swap!=nil {s.procs.swap(x,y)} else {slice.ptr_swap_non_overlapping(x,y,s.info.size)}
        revisions[k]=max(revisions[k],staged[k])+1
        staged[k]=revisions[k]
    }
    if found.id>=0 {
        ids_moved(to,ids_of(info,dst,found.id),synced)
        ids_moved(held,ids_of(info,stage,found.id),false)
    }
    // Frame consumers keep their cursors when the checker parks the live timeline.
    if !parked && info.events_rewind!=nil {info.events_rewind(dst)}
    return true,true
}

// Trades what two Worlds hold without allocating: what publishes a World
// prepared apart. What says transient stays in each.
world_swap :: proc(info:^World_Info,a,b:rawptr) {world_exchange(info,a,b,false)}

// Keep both simulation timelines intact during a check. No world is being
// replaced, so its jobs, collision log and other private caches travel with it.
prediction_park :: proc(info:^World_Info,a,b:rawptr) {world_exchange(info,a,b,true)}

@(private)
world_exchange :: proc(info:^World_Info,a,b:rawptr,parking:bool) {
    if a==b {return}
    ea,eb:=entities_of(info,a),entities_of(info,b)
    found:=settles(info)
    a_synced:=found.id>=0 && ids_synced(ea,ids_of(info,a,found.id))
    b_synced:=found.id>=0 && ids_synced(eb,ids_of(info,b,found.id))
    slice.ptr_swap_non_overlapping(ea,eb,size_of(Entities))
    for &t in info.tables {
        if t.place!=.World {continue}
        x,y:=table_of(a,&t),table_of(b,&t)
        if parking {slice.ptr_swap_non_overlapping(x,y,size_of(Raw_Table))} else {raw_swap(x,y)}
    }
    for &s,i in info.storages {
        if s.place!=.World || i==found.world_id || s.local && !parking {continue}
        x,y:=storage_of(a,&s),storage_of(b,&s)
        if !parking && s.procs.swap!=nil {s.procs.swap(x,y)} else {slice.ptr_swap_non_overlapping(x,y,s.info.size)}
    }
    x,y:=revisions_of(info,a),revisions_of(info,b)
    if parking {
        for &v,i in x {v,y[i]=y[i],v}
        return
    }
    revisions_swapped(x,y)
    if found.id>=0 {
        ids_moved(ea,ids_of(info,a,found.id),b_synced)
        ids_moved(eb,ids_of(info,b,found.id),a_synced)
    }
    if info.events_rewind!=nil {info.events_rewind(a);info.events_rewind(b)}
}

// Where two Worlds of one info differ, as the first storage with a diff hook
// and finds a difference tells it, written into buf: its name and that text;
// empty when none does. What a divergence already found asks, never a tick.
world_diff :: proc(info:^World_Info,a,b:rawptr,buf:[]byte) -> (storage,text:string) {
    for &s in info.storages {
        if s.place!=.World || s.procs.diff==nil {continue}
        if text=s.procs.diff(storage_of(a,&s),storage_of(b,&s),buf);text!="" {return s.name,text}
    }
    return
}

// Takes every entity and row of a World, and its storages derived from them
// go back to their start, including scratch. The application owns the World_Id
// until detach. False without memory leaves the World as it was.
world_clear :: proc(info:^World_Info,world:rawptr) -> bool {
    if !entities_clear(entities_of(info,world)) {return false}
    for &t in info.tables {
        if t.place==.World {raw_clear(table_of(world,&t))}
    }
    identity:=settles(info).world_id
    for &s,index in info.storages {
        if s.place!=.World || s.keep || s.setting!=.None || index==identity {continue}
        value:=storage_of(world,&s)
        if s.procs.reset!=nil {
            s.procs.reset(value)
            continue
        }
        storage_free(&s,value)
        mem.zero(value,s.info.size)
        if s.default!=nil {s.default(value)}
    }
    revisions_moved(revisions_of(info,world))
    return true
}

// Gives a World with an id its value of every by_world storage of the
// Shared, at its default. False without memory.
world_attach :: proc(info:^World_Info,world,shared:rawptr,allocator:runtime.Allocator) -> bool {
    found:=settles(info)
    if found.world_id<0 {return true}
    id:=(cast(^World_Id)storage_of(world,&info.storages[found.world_id]))^
    if id.generation==0 {return true}
    context.allocator=allocator
    for &s in info.storages {
        if !s.by_world {continue}
        value:=by_world_room(cast(^By_World(u8))storage_of(shared,&s),id,s.info.size,s.info.align,allocator)
        if value==nil {return false}
        mem.zero(value,s.info.size)
        if s.default!=nil {s.default(value)}
    }
    return true
}

// Frees the values of the by_world storages of a World, after its release phase.
world_detach :: proc(info:^World_Info,world,shared:rawptr) {
    found:=settles(info)
    if found.world_id<0 {return}
    id:=(cast(^World_Id)storage_of(world,&info.storages[found.world_id]))^
    for &s in info.storages {
        if !s.by_world {continue}
        held:=cast(^By_World(u8))storage_of(shared,&s)
        if value:=by_world_detach(held,id);value!=nil {
            storage_free(&s,value)
            by_world_release(held,value)
        }
    }
}

// The bytes the tables and storages of a World hold behind their pointers:
// the capacity of the arrays, maps and slices of each table and storage of
// the place World, and of its entities, as the ops world_info_index compiled
// from their types read them. It reads capacities, not the allocator, so
// what game code allocates outside its storages is not in it. 0 for a
// World_Info without schema.
world_memory :: proc(info:^World_Info,data:rawptr) -> (bytes:int) {
    if info==nil || data==nil || info.schema==nil {return}
    ws:=info.schema
    bytes=memory_read(ws.memory,ws.entities,entities_of(info,data))
    for &t,i in info.tables {
        if t.place!=.World {continue}
        table:=table_of(data,&t)
        bytes+=table_bytes(table,t.info.size)
        held:=ws.tables[i].held
        if held[0]==held[1] {continue}
        for row in 0..<table.values.len {bytes+=memory_read(ws.memory,held,rawptr(uintptr(table.values.data)+uintptr(row*t.info.size)))}
    }
    for &s,i in info.storages {
        if s.place==.World && !s.by_world {bytes+=memory_read(ws.memory,ws.storages[i].held,storage_of(data,&s))}
    }
    return
}

@(private="file")
table_bytes :: proc(t:^Raw_Table,size:int) -> (bytes:int) {
    bytes=(t.values.cap+t.added.cap+t.edited.cap)*size
    bytes+=cap(t.entities)*size_of(Entity)+cap(t.stamps)*size_of(u64)+cap(t.page_stamps)*size_of(u64)
    bytes+=cap(t.off)*size_of(bool)+cap(t.turns)*size_of(u64)+cap(t.owners)*size_of(Row_Owner)
    bytes+=cap(t.pending)*size_of(Pending)+cap(t.edits)*size_of(Edit)+cap(t.gone.items)*size_of(Entity)
    bytes+=cap(t.rows)*size_of([]i32)
    for page in t.rows {bytes+=len(page)*size_of(i32)}
    when CHECK_WRITES {bytes+=cap(t.settled.values)}
    return
}
