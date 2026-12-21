package cache

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:std/serial"
import "mirai:store"

// What a build keeps of the files it made (the stages of its shaders, its
// libraries) in the machine store, by what they were made from: the files of
// an entry, one after the other, as one object under the ref (cache-<name>,
// <ref>), their names and sizes in the meta of the object. The store
// compresses their chunks and shares those that repeat, and the sweep of the
// machine's store (asset.store_sweep) forgets the entries read longest ago, as
// it does the other results of a cache. An entry that does not read whole is
// a miss.

// Raised when an entry is laid out otherwise: an entry of another layout is a miss.
ENTRY_VERSION :: 1

@(private)
ENTRY_FILES_MAX :: 16

// A file of an entry, to keep.
Entry_File :: struct {
    name:string,
    bytes:[]u8,
}

// An entry open for reading, until entry_close.
Entry :: struct {
    s:^store.Store,
    object:store.Object,
    names:[]string,
    offsets:[]u64, // where each file begins in the object, and after the last where it ends
    namespace,ref:string,
    hash:store.Hash,
    set:i64, // ns: when the ref was set or last read
}

// Keeps files as the entry ref of the cache name, committed, set at now. False
// when it cannot be kept, which costs only making them again.
entry_put :: proc(s:^store.Store,name,ref:string,files:[]Entry_File,now:Maybe(time.Time)=nil) -> bool {
    buffer:[store.NAME_MAX]u8
    namespace:=folder_namespace(name,&buffer)
    if s==nil || s.state==nil || !store.name_valid(namespace) || !store.name_valid(ref) || len(files)==0 || len(files)>ENTRY_FILES_MAX {return false}
    meta:serial.Writer
    serial.writer_init(&meta,256,context.temp_allocator)
    serial.write_u32(&meta,ENTRY_VERSION)
    serial.write_varint(&meta,u64(len(files)))
    for file in files {
        serial.write_string(&meta,file.name)
        serial.write_varint(&meta,u64(len(file.bytes)))
    }
    if meta.overflow!=0 {return false}
    p,error:=store.put_begin(s,now)
    if error!=.None {return false}
    for file in files {
        if len(file.bytes)>0 && store.put_write(&p,file.bytes)!=.None {
            store.put_abandon(&p)
            return false
        }
    }
    object,_,finished:=store.put_finish(&p,serial.writer_bytes(&meta))
    return finished==.None && store.ref_set(s,namespace,ref,object,now)==.None
}

// The entry ref of the cache name, open in e for entry_close; its names in
// allocator. False when there is none or it is not laid out as one.
entry_open :: proc(s:^store.Store,name,ref:string,allocator:=context.temp_allocator) -> (e:Entry,ok:bool) {
    buffer:[store.NAME_MAX]u8
    namespace:=folder_namespace(name,&buffer)
    if s==nil || s.state==nil || !store.name_valid(namespace) || !store.name_valid(ref) {return}
    hash,set,error:=store.ref_get_time(s,namespace,ref)
    if error!=.None {return}
    object,open_error:=store.object_open(s,hash)
    if open_error!=.None {return}
    defer if !ok {store.object_close(&object)}
    total:=store.object_size(&object)
    r:=serial.reader_init(store.object_meta(&object))
    version:=serial.read_u32(&r)
    count:=serial.read_varint(&r)
    if r.failed || version!=ENTRY_VERSION || count==0 || count>ENTRY_FILES_MAX {return}
    names:=make([]string,int(count),allocator)
    offsets:=make([]u64,int(count)+1,allocator)
    for i in 0..<int(count) {
        file:=serial.read_string(&r)
        size:=serial.read_varint(&r)
        if r.failed || size>total-offsets[i] {return}
        names[i]=strings.clone(file,allocator)
        offsets[i+1]=offsets[i]+size
    }
    if offsets[count]!=total {return}
    e={s=s,object=object,names=names,offsets=offsets,hash=hash,set=set,
        namespace=strings.clone(namespace,allocator),ref=strings.clone(ref,allocator)}
    return e,true
}

entry_close :: proc(e:^Entry) {
    if e.s!=nil {store.object_close(&e.object)}
    e^={}
}

// Which file of the entry file is; -1 for none.
entry_file :: proc(e:^Entry,file:string) -> int {
    for name,i in e.names {
        if name==file {return i}
    }
    return -1
}

// The bytes of a file of the entry, in allocator; false when it has none or
// it does not read whole.
entry_read :: proc(e:^Entry,file:string,allocator:=context.allocator) -> (bytes:[]u8,ok:bool) {
    i:=entry_file(e,file)
    if i<0 {return}
    allocation:runtime.Allocator_Error
    if bytes,allocation=make([]u8,int(e.offsets[i+1]-e.offsets[i]),allocator);allocation!=nil {return nil,false}
    if store.object_read(&e.object,e.offsets[i],bytes)!=.None {
        delete(bytes,allocator)
        return nil,false
    }
    return bytes,true
}

@(private)
ENTRY_WRITE_PIECE :: 4<<20

// Writes a file of the entry to path, which must not exist, with mode: a
// library loads from a file. False when it does not read or write whole, and
// nothing is left at path.
entry_write :: proc(e:^Entry,file,path:string,mode:=os.Permissions_All) -> (ok:bool) {
    i:=entry_file(e,file)
    if i<0 {return}
    out,error:=os.open(path,{.Write,.Create,.Excl},mode)
    if error!=nil {return}
    defer {
        closed:=os.close(out)
        if ok && closed!=nil {ok=false}
        if !ok {_=os.remove(path)}
    }
    piece,allocation:=make([]u8,ENTRY_WRITE_PIECE)
    if allocation!=nil {return}
    defer delete(piece)
    for at:=e.offsets[i];at<e.offsets[i+1]; {
        size:=min(u64(len(piece)),e.offsets[i+1]-at)
        if store.object_read(&e.object,at,piece[:size])!=.None {return}
        if written,write_error:=os.write(out,piece[:size]);write_error!=nil || written!=int(size) {return}
        at+=size
    }
    return true
}

// The entry was read: its ref is set again when it is stale (store.cache_stale),
// in touched when given, for one commit of them all (store.refs_set), else now.
// A set in touched holds its names in the allocator of touched: they outlive
// the entry.
entry_used :: proc(e:^Entry,touched:^[dynamic]store.Ref_Set=nil,now:Maybe(time.Time)=nil) {
    at:=now.? or_else time.now()
    if e.s==nil || !store.cache_stale(e.set,at) {return}
    if touched!=nil {
        allocator:=touched.allocator if touched.allocator.procedure!=nil else context.allocator
        namespace,_:=strings.clone(e.namespace,allocator)
        ref,_:=strings.clone(e.ref,allocator)
        append(touched,store.Ref_Set{namespace,ref,e.hash})
        return
    }
    _=store.ref_set(e.s,e.namespace,e.ref,e.hash,at)
}

// Forgets the entry ref of the cache name: one that is damaged.
entry_forget :: proc(s:^store.Store,name,ref:string) {
    buffer:[store.NAME_MAX]u8
    namespace:=folder_namespace(name,&buffer)
    if s!=nil && s.state!=nil && store.name_valid(namespace) {_=store.ref_remove(s,namespace,ref)}
}

// The entries of the cache name whose refs start with prefix, the last set
// or read first, in allocator.
entries_of :: proc(s:^store.Store,name,prefix:string,allocator:=context.temp_allocator) -> []store.Ref {
    buffer:[store.NAME_MAX]u8
    namespace:=folder_namespace(name,&buffer)
    if s==nil || s.state==nil || !store.name_valid(namespace) {return nil}
    refs,error:=store.ref_list(s,namespace,allocator)
    if error!=.None {return nil}
    kept:=0
    for x in refs {
        if strings.has_prefix(x.name,prefix) {refs[kept]=x;kept+=1}
    }
    found:=refs[:kept]
    slice.sort_by(found,proc(a,b:store.Ref) -> bool {return a.time>b.time})
    return found
}
