package core

import "base:runtime"
import "core:mem"

// The number of ticks whose external inputs replay drivers need to retain.
@(storage,life="transient")
Prediction_Window :: struct {slots:int}

// A replay driver owns the payload and releases it before a slot is reused.
// Set valid only after publishing all the inputs for the tick.
Publication :: struct {tick:u64,valid:bool}

publication_slot :: proc(window:Prediction_Window,time:Time,ticks:^[dynamic]$T,
                         owner:^$Owner,clear_slot:proc(owner:^Owner,p:^T),
                         release:proc(owner:^Owner)) -> ^T {
    if window.slots<=0 {return nil}
    if len(ticks)!=window.slots {
        if time.resimulating {return nil}
        release(owner)
        if resize(ticks,window.slots)!=nil {return nil}
    }
    p:=&ticks[time.tick%u64(window.slots)]
    if time.resimulating {
        if !p.valid || p.tick!=time.tick {return nil}
    } else {
        clear_slot(owner,p)
        p.tick,p.valid=time.tick,false
    }
    return p
}

// A history belongs to one live world. The frames hold fixed state and cannot
// run steps. A single frame (the rollback check) already reuses its own rows.
// A ring also shares the rows common to many ticks of a stable layout.
Prediction_History :: struct {
    info:^World_Info,
    allocator:runtime.Allocator,
    frames:[]Prediction,
    bases:[]Prediction_Base,
    shared:[]Prediction_Value,
    source:rawptr,
}

Prediction :: struct {
    marks:[]Copy_Mark,
    entities:Entities,
    tables:[]^Raw_Table,
    storages:[]rawptr,
    patches:[]Prediction_Patch,
    synced:bool,
    indexed:bool, // an ambiguous or unfinished Id index must travel with its table
    valid:bool,
}

@(private)
Prediction_Value :: struct {
    data:rawptr,
    mark:Copy_Mark,
    users:int,
}

@(private)
Prediction_Base :: struct {
    table:Raw_Table,
    mark:Copy_Mark,
    users:int,
}

@(private)
Prediction_Patch :: struct {
    base:^Prediction_Base,
    rows:[dynamic]Prediction_Row,
    values:[dynamic]byte,
}

@(private)
Prediction_Row :: struct {row:int,stamp:u64}

prediction_init :: proc(h:^Prediction_History,info:^World_Info,count:int,
                        allocator:=context.allocator) -> (ok:bool) {
    if h==nil || info==nil || count<1 || h.info!=nil || count>max(int)/size_of(Prediction) {
        return false
    }
    context.allocator=allocator
    h.info,h.allocator=info,allocator
    defer if !ok {prediction_destroy(h)}
    err:runtime.Allocator_Error
    if h.frames,err=make([]Prediction,count);err!=nil {return false}
    if count>1 {
        if h.bases,err=make([]Prediction_Base,len(info.tables));err!=nil {return false}
        for &b,i in h.bases {raw_init(&b.table,info.tables[i].name)}
        if h.shared,err=make([]Prediction_Value,len(info.storages));err!=nil {return false}
    }
    for &p in h.frames {
        if !entities_init(&p.entities) {return false}
        if p.marks,err=make([]Copy_Mark,copy_marks_count(info));err!=nil {return false}
        if p.tables,err=make([]^Raw_Table,len(info.tables));err!=nil {return false}
        if p.patches,err=make([]Prediction_Patch,len(h.bases));err!=nil {return false}
        if p.storages,err=make([]rawptr,len(info.storages));err!=nil {return false}
    }
    return true
}

prediction_destroy :: proc(h:^Prediction_History) {
    if h==nil || h.info==nil {return}
    context.allocator=h.allocator
    for &b,i in h.bases {raw_destroy(&b.table,h.info.tables[i].info.size)}
    delete(h.bases)
    for &p in h.frames {
        for table,i in p.tables {
            if table!=nil {raw_destroy(table,h.info.tables[i].info.size);mem.free(table)}
        }
        for &patch in p.patches {delete(patch.rows);delete(patch.values)}
        for data,k in p.storages {
            if data==nil || len(h.shared)>0 && data==h.shared[k].data {continue}
            storage_free(&h.info.storages[k],data)
            mem.free(data)
        }
        entities_destroy(&p.entities)
        delete(p.marks);delete(p.tables);delete(p.patches);delete(p.storages)
    }
    for v,k in h.shared {
        if v.data==nil {continue}
        storage_free(&h.info.storages[k],v.data)
        mem.free(v.data)
    }
    delete(h.shared)
    delete(h.frames)
    h^={}
}

prediction_reset :: proc(h:^Prediction_History) {
    if h==nil {return}
    h.source=nil
    for &p in h.frames {
        p.valid=false
        mem.zero_slice(p.marks)
        for &patch in p.patches {patch.base=nil}
        for v,k in h.shared {if p.storages[k]==v.data {p.storages[k]=nil}}
    }
    for &b in h.bases {b.mark,b.users={},0}
    for &v in h.shared {v.mark,v.users={},0}
}

// An index of unique Ids is implied by the table. The generator's next Id
// is independent of it. The settle's walk is scratch even on a structural tick.
@(private)
prediction_entities :: proc(dst,src:^Entities,indexed:bool) -> bool {
    copy:=src^
    copy.walk=nil
    if !indexed {copy.ids={next=src.ids.next}}
    return entities_copy(dst,&copy)
}

prediction_save :: proc(h:^Prediction_History,index:int,w:World_Ref) -> bool {
    if h==nil || uint(index)>=uint(len(h.frames)) || w.info!=h.info ||
       w.data==nil || w.place!=.World || h.source!=nil && h.source!=w.data {return false}
    h.source=w.data
    p:=&h.frames[index]
    p.valid=false
    context.allocator=h.allocator
    es:=world_entities(w)
    id:=settles(w.info).id
    p.synced=id>=0 && ids_synced(es,ids_of(w.info,w.data,id))
    p.indexed=es.ids.shared!=0 || !p.synced
    if !prediction_entities(&p.entities,es,p.indexed) {return false}
    for &t,i in w.info.tables {
        if t.place!=.World {continue}
        live:=world_table_at(w,&t)
        mark:=&p.marks[i]
        if table_kept(live,mark^) {continue}
        if len(h.bases)>0 {
            patch:=&p.patches[i]
            if patch.base!=nil {
                patch.base.users-=1
                patch.base=nil
                mark.valid=false
            }
            b:=&h.bases[i]
            if t.flat && (b.users==0 || !mark.valid || b.mark.version==live.version) {
                if b.users==0 {
                    if !raw_copy_changed(&b.table,live,t.info,true,&b.mark) {return false}
                }
                if b.mark.layout==live.layout && (b.mark.version==live.version ||
                   len(live.stamps)>=STAMP_PAGE && flags_equal(&b.table,live)) {
                    mark.valid=false
                    if !prediction_patch(patch,b,live,t.info.size) {return false}
                    if patch.base!=nil {
                        mark^={live.version,live.layout,true}
                        continue
                    }
                }
            }
        }
        if p.tables[i]==nil {
            table,err:=new(Raw_Table)
            if err!=nil || table==nil {return false}
            raw_init(table,t.name)
            p.tables[i]=table
        }
        if !raw_copy_changed(p.tables[i],live,t.info,t.flat,mark) {return false}
    }
    rev:=world_revisions(w)
    for &s,k in w.info.storages {
        if s.place!=.World || s.local {continue}
        mark:=&p.marks[len(w.info.tables)+k]
        a,b:=p.storages[k],storage_of(w.data,&s)
        if !storage_changed(mark,rev[k]) {
            when CHECK_WRITES {
                if s.procs.copy==nil && s.procs.copy_kept==nil {storage_check(a,b,s.info,s.name)}
            }
            continue
        }
        // An untouched setting, catalog or pool occupies one slot across
        // the ring. Once written it gets private space on demand.
        if len(h.shared)>0 {
            shared:=&h.shared[k]
            if a!=nil && a==shared.data {
                shared.users-=1
                p.storages[k]=nil
                a=nil
            }
            if a==nil {
                if shared.users==0 {
                    if !prediction_value(&shared.data,b,&s) {return false}
                    shared.mark={rev[k],0,true}
                }
                if shared.mark.version==rev[k] {
                    shared.users+=1
                    p.storages[k]=shared.data
                    mark^=shared.mark
                    continue
                }
            }
        }
        if !prediction_value(&p.storages[k],b,&s) {return false}
        mark^={rev[k],0,true}
    }
    if window:=world_storage_of(w,Prediction_Window);window!=nil {window.slots=len(h.frames)}
    p.valid=true
    return true
}

@(private)
prediction_value :: proc(dst:^rawptr,src:rawptr,s:^Storage_Info) -> bool {
    if dst^==nil {
        data,err:=mem.alloc(max(s.info.size,1),max(s.info.align,1))
        if err!=nil || data==nil {return false}
        dst^=data
        if s.default!=nil {s.default(data)}
    }
    return storage_copy(s,dst^,src,true)
}

// Stamps include local rows, interpolated neighbours and writes made through
// Commands. A change in row order or ownership takes the ordinary table path.
@(private)
prediction_patch :: proc(p:^Prediction_Patch,b:^Prediction_Base,live:^Raw_Table,size:int) -> bool {
    clear(&p.rows)
    clear(&p.values)
    if b.mark.version!=live.version {
        for latest,page in live.page_stamps {
            if latest<=b.mark.version {continue}
            start:=page*STAMP_PAGE
            for row in start..<min(start+STAMP_PAGE,len(live.stamps)) {
                stamp:=live.stamps[row]
                if stamp<=b.mark.version {continue}
                // Bound the patch for a simulation that eventually writes every row.
                if len(p.rows)>=len(live.stamps)/4 {return true}
                if _,err:=append(&p.rows,Prediction_Row{row,stamp});err!=nil {return false}
                if size>0 {
                    bytes:=mem.byte_slice(raw_at(live,size,row),size)
                    if _,err:=append(&p.values,..bytes);err!=nil {return false}
                }
            }
        }
    }
    p.base=b
    b.users+=1
    return true
}

// A structural restore materializes into the staging table before publication.
@(private)
prediction_apply :: proc(t:^Raw_Table,size:int,p:^Prediction_Patch) {
    for change,i in p.rows {
        stamp_set(t,change.row,change.stamp)
        t.version=max(t.version,change.stamp)
        if size>0 {mem.copy_non_overlapping(raw_at(t,size,change.row),&p.values[i*size],size)}
    }
}
