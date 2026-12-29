package cache

import "core:fmt"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:std/base"
import "mirai:store"

// What an import or a cook built, kept by what it was made from in the
// machine store, so that building it again reads it instead, here or on
// another machine that shares the store's objects with this one. A result is
// the file of an asset, kept as an object (asset.object_put), whose id is its
// key and the version of what built it; the ref (cache-<name>,
// <key>-<version>) names it (folder_namespace, ref_name), so a builder that gives
// other bytes misses every earlier result. A ref whose object is not here
// whole or does not read is a miss. A hit sets its ref again at most every
// store.CACHE_TOUCH, so the sweep of the machine's store (store.machine_sweep)
// forgets what was not read longest (store.cache_expiring, by the policy the
// machine sets: machine_policy).

// What a source did with a ref it was asked for.
Fetch_Status :: enum u8 {
    Missing, // it answered that it has none: building it here is the way
    Taken,   // the object is whole in the store asked into, and the ref set there
    Failed,  // it could not answer (no peer reached, a transfer cut or timed out): whether one exists is unknown
}

// Asked on a miss before building: for each of names, makes the object of the
// ref (namespace, name) whole in into and sets the ref there; status (as long
// as names, all Missing when asked) says what it did with each. Names known
// together are asked together, so a source that asks a server waits for it once.
Fetch :: #type proc(user:rawptr,into:^store.Store,namespace:string,names:[]string,status:[]Fetch_Status)

// Told after a result was kept under the ref (namespace, name): a source that
// shares results publishes it.
Kept :: #type proc(user:rawptr,namespace,name:string,object:store.Hash)

Source :: struct {
    fetch:Fetch, // nil: none
    kept:Kept,   // nil: none
    user:rawptr,
    verify:^Verify, // checks what fetch gives; nil: it is trusted
}

Cache :: struct {
    store:^store.Store, // nil: nothing is kept
    source:Source,
    batch:^Batch, // gathers what is put (batch_cache); nil: each put commits
}

// The layout of what a result is: raised when results are kept otherwise, so a
// result of another layout is never read. Store objects use Codecs.None
// with streams of asset.STREAM_VERSION 3.
RESULTS_VERSION :: 6

// The id of the file of key, built by version.
id :: proc "contextless" (key,version:u64) -> base.Asset_Id {return {key,version}}

// The file of key built by version in the cache name, open in file for the
// caller to close; it reads nothing more of the store. On a miss the source is
// asked once. False without one, or with one that does not read whole.
load :: proc(c:Cache,name:string,key,version:u64,file:^asset.Asset,allocator:=context.allocator) -> bool {
    namespace_buffer:[store.NAME_MAX]u8
    ref_buffer:[REF_BYTES]u8
    namespace,ref,ok:=names(c,name,key,version,&namespace_buffer,&ref_buffer)
    if !ok {return false}
    if load_here(c,namespace,ref,key,version,file,allocator) {return true}
    return fetched(c,namespace,ref) && load_here(c,namespace,ref,key,version,file,allocator)
}

// Whether the cache name keeps a whole object for key built by version,
// without reading it; the source is asked on a miss.
has :: proc(c:Cache,name:string,key,version:u64) -> bool {
    namespace_buffer:[store.NAME_MAX]u8
    ref_buffer:[REF_BYTES]u8
    namespace,ref,ok:=names(c,name,key,version,&namespace_buffer,&ref_buffer)
    if !ok {return false}
    if has_here(c,namespace,ref) {return true}
    return fetched(c,namespace,ref) && has_here(c,namespace,ref)
}

// Which of keys, each built by version, the cache name keeps whole, into
// here (as long as keys): what is not here is asked of the source in one
// fetch. What a pass needs is looked up so, once, and its builds then load
// with a cache without source.
lookup :: proc(c:Cache,name:string,keys:[]u64,version:u64,here:[]bool) {
    for &h in here {h=false}
    if len(here)!=len(keys) {return}
    namespace_buffer:[store.NAME_MAX]u8
    ref_buffer:[REF_BYTES]u8
    namespace,_,ok:=names(c,name,0,version,&namespace_buffer,&ref_buffer)
    if !ok {return}
    lacking:=make([dynamic]string,context.temp_allocator)
    at:=make([dynamic]int,context.temp_allocator)
    // The hits whose refs are stale are set again in one commit.
    touched:=make([dynamic]store.Ref_Set,context.temp_allocator)
    now:=time.now()
    for key,k in keys {
        name_buffer:[REF_BYTES]u8
        ref:=strings.clone(ref_name(key,version,&name_buffer),context.temp_allocator)
        if verify_waits(c.source.verify,namespace,ref) {continue}
        if object,waits:=batch_held(c.batch,namespace,ref);waits && asset.object_whole(c.store,object) {
            here[k]=true
            continue
        }
        if object,set,error:=store.ref_get_time(c.store,namespace,ref);error==.None && asset.object_whole(c.store,object) {
            here[k]=true
            if store.cache_stale(set,now) {append(&touched,store.Ref_Set{namespace,ref,object})}
            continue
        }
        if _,no_room:=append(&lacking,ref);no_room!=nil {return}
        if _,no_room:=append(&at,k);no_room!=nil {return}
    }
    if len(touched)>0 {store.refs_set(c.store,touched[:],now)}
    if len(lacking)==0 || c.source.fetch==nil {return}
    status:=make([]Fetch_Status,len(lacking),context.temp_allocator)
    sources_ask(c.source,c.store,namespace,lacking[:],status)
    for ref,i in lacking {
        if status[i]==.Taken {here[at[i]]=has_here(c,namespace,ref)}
    }
}

// Keeps bytes, the file of an asset whose id is id(key,version), as the
// result of key in the cache name, committed, or with the batch of c. False
// when it cannot be kept, which costs only the time of building it the next time.
put :: proc(c:Cache,name:string,key,version:u64,bytes:[]u8) -> bool {
    namespace_buffer:[store.NAME_MAX]u8
    ref_buffer:[REF_BYTES]u8
    namespace,ref,ok:=names(c,name,key,version,&namespace_buffer,&ref_buffer)
    if !ok {return false}
    object,error:=asset.object_put(c.store,bytes)
    return error==.None && keep(c,namespace,ref,object)
}

// What gives the imports and cooks of the project at root what the machines
// of its team built, through the team's cache, and takes what they build, kept
// in s, the caller's handle of the machine's store, which it borrows until
// close (cook/kai.team_cache_open, which the programs that import and cook
// pass down). close says how many results went each way; nil when the
// project shares with no team.
Team_Cache_Open :: #type proc(s:^store.Store,root:string) -> (source:Source,close:Team_Cache_Close)
Team_Cache_Close :: #type proc(source:Source) -> (taken,given:int)

@(private)
REF_BYTES :: 33 // <key>-<version>, each 16 hex digits

// The namespace of the refs of the folder name, in buffer; "" for a name that
// does not fit.
folder_namespace :: proc(name:string,buffer:^[store.NAME_MAX]u8) -> string {
    if len(store.CACHE_PREFIX)+len(name)>store.NAME_MAX {return ""}
    n:=copy(buffer[:],store.CACHE_PREFIX)
    n+=copy(buffer[n:],name)
    return string(buffer[:n])
}

// The namespace and the name of the ref of key built by version; not ok
// without a store or for a name the store refuses.
@(private)
names :: proc(c:Cache,name:string,key,version:u64,namespace_buffer:^[store.NAME_MAX]u8,ref_buffer:^[REF_BYTES]u8) -> (namespace,ref:string,ok:bool) {
    if c.store==nil || name=="" {return}
    namespace=folder_namespace(name,namespace_buffer)
    if !store.name_valid(namespace) {return}
    return namespace,ref_name(key,version,ref_buffer),true
}

// <key>-<version>, the version combined with RESULTS_VERSION.
@(private)
ref_name :: proc(key,version:u64,buffer:^[REF_BYTES]u8) -> string {
    return fmt.bprintf(buffer[:],"%016x-%016x",key,base.hash_combine(version,RESULTS_VERSION))
}

@(private)
fetched :: proc(c:Cache,namespace,ref:string) -> bool {
    return !verify_waits(c.source.verify,namespace,ref) && source_fetch(c.source,c.store,namespace,ref)==.Taken
}

// Asks source for the one ref (namespace, name); Missing without a source.
source_fetch :: proc(source:Source,into:^store.Store,namespace,name:string) -> Fetch_Status {
    if source.fetch==nil {return .Missing}
    names:=[1]string{name}
    status:[1]Fetch_Status
    sources_ask(source,into,namespace,names[:],status[:])
    return status[0]
}

// Asks source, which has a fetch, for names, and holds back what of it is checked.
@(private)
sources_ask :: proc(source:Source,into:^store.Store,namespace:string,names:[]string,status:[]Fetch_Status) {
    source.fetch(source.user,into,namespace,names,status)
    for name,i in names {
        if status[i]==.Taken {verify_given(source.verify,into,namespace,name)}
    }
}

// The object of the ref in the batch or the store of c; false while a result
// given for it waits to be checked.
@(private)
object_here :: proc(c:Cache,namespace,ref:string) -> (object:store.Hash,ok:bool) {
    if verify_waits(c.source.verify,namespace,ref) {return}
    if object,ok=batch_held(c.batch,namespace,ref);ok {return}
    error:store.Error
    object,error=store.cache_get(c.store,namespace,ref)
    return object,error==.None
}

@(private)
has_here :: proc(c:Cache,namespace,ref:string) -> bool {
    object,ok:=object_here(c,namespace,ref)
    return ok && asset.object_whole(c.store,object)
}

@(private)
load_here :: proc(c:Cache,namespace,ref:string,key,version:u64,file:^asset.Asset,allocator:=context.allocator) -> bool {
    object,ok:=object_here(c,namespace,ref)
    if !ok {return false}
    if asset.asset_open_object(file,c.store,object,allocator)!=.None {return false}
    if file.blob.header.id==id(key,version) && asset.asset_object_settle(file)==.None {return true}
    asset.asset_close(file)
    return false
}

// A source that copies the object of the ref from the store at from, a second
// root of objects and refs: what a peer gives.
store_source :: proc(from:^store.Store) -> Source {
    fetch :: proc(user:rawptr,into:^store.Store,namespace:string,names:[]string,status:[]Fetch_Status) {
        from:=(^store.Store)(user)
        source:=store.read_index(from)
        target:=store.read_index(into)
        scratch,no_room:=make([]u8,COPY_SCRATCH)
        defer delete(scratch)
        if no_room!=nil {return}
        sets:=make([dynamic]store.Ref_Set,0,len(names),context.temp_allocator)
        for name,k in names {
            object,error:=store.ref_get(&source,namespace,name)
            if error!=.None || object_copy(&source,&target,object,scratch)!=.None {continue}
            if _,full:=append(&sets,store.Ref_Set{namespace,name,object});full!=nil {break}
            status[k]=.Taken
        }
        if len(sets)==0 || store.refs_set(into,sets[:])==.None {return}
        for &x in status {
            if x==.Taken {x=.Failed}
        }
    }
    return {fetch=fetch,user=from}
}

// What object_copy reads chunks into, a slot per level of a walk, since a
// node's entries point into its slot: a walk over many objects allocates it
// once.
COPY_SCRATCH :: (store.NODE_LEVEL_MAX+2)*store.CHUNK_MAX

// Copies into the batch of into every chunk of the object at address that into
// lacks, nodes and data, from from: the ref that names it commits it.
object_copy :: proc(from,into:^store.Store,address:store.Hash,scratch:[]u8) -> store.Error {
    if asset.object_whole(into,address) {return .None}
    copy_chunk :: proc(from,into:^store.Store,address:store.Hash,level:int,scratch:[]u8) -> store.Error {
        if len(scratch)<store.CHUNK_MAX {return .Corrupt}
        bytes:=store.chunk_read(from,address,scratch[:store.CHUNK_MAX]) or_return
        if store.address_of_bytes(bytes)!=address {return .Corrupt}
        if !store.chunk_here(into,address) {store.chunk_put(into,address,bytes) or_return}
        if level<0 {return .None}
        n:=store.node_parse(bytes) or_return
        if level!=DATA_OR_ANY && n.level!=level {return .Corrupt}
        for e in n.entries {copy_chunk(from,into,e.address,n.level-1 if n.level>0 else -1,scratch[store.CHUNK_MAX:]) or_return}
        return .None
    }
    return copy_chunk(from,into,address,DATA_OR_ANY,scratch)
}

@(private="file")
DATA_OR_ANY :: 1<<20 // the root: a node of any level
