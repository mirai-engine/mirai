package hub

import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:std/base"
import "mirai:store"

// The cache of an org: the output each key builds. Its refs say which output
// a key names; its index (cache.meta, beside the org's stores) says who set
// each, when, when it was last asked for, how large it is and whether a
// second output was offered for it. The index is the server's alone: what it
// lacks or what does not read is made again from the refs, and a key the
// refs no longer name leaves it. The first output of a key stands, unless the
// one that stands was set by a member and a token that writes the cache offers
// another: what a build machine makes wins over a desk. Either way the key is
// disputed from then on, which the org's log says and Cache_Stats counts.

CACHE_TTL_DAYS :: 14        // an output nobody asked for this long goes at the next sweep
CACHE_LOW :: 85             // percent of --cache-quota a sweep brings an org's cache down to
CACHE_FLUSH_SECONDS :: 60   // the index of a cache is written at most this often between sweeps
CACHE_ENTRIES_MAX :: 1<<20  // keys one index holds
CACHE_META :: "cache.meta"
@(private) CACHE_META_MAGIC :: "KAICMETA"
@(private) CACHE_META_VERSION :: u16le(1)

Cache_Flag :: enum u8 {
    Disputed, // another output was offered for the key after one was set
    Token,    // the output was set by a bearer of a token that writes the cache
}
Cache_Flags :: bit_set[Cache_Flag;u8]

// One key of the cache as its index keeps it, and as the file holds it.
Cache_Entry :: struct #packed {
    key,output:store.Hash,
    by:kai.Key,      // the device that set output
    at:i64le,        // ns: when output was set
    read_at:i64le,   // ns: when the key was last asked for, at until then
    bytes:u64le,     // of output
    flags:Cache_Flags,
}

@(private)
Cache_Index :: struct {
    entries:map[store.Hash]Cache_Entry, // of the server's allocator
    loaded:bool,
    dirty:bool,      // changed since it was last written
    written:time.Tick,
}

// What the index of a cache counts.
Cache_Count :: struct {
    bytes:u64,
    entries:int,
    disputes:int,
}

// The file of the index of the cache of org.
@(private)
cache_meta_path :: proc(sv:^Server,org:kai.Org_Id) -> string {
    o:=org
    name:[32]u8
    return strings.concatenate({sv.root,"/orgs/",kai.hex_text(o[:],name[:]),"/",CACHE_META},context.temp_allocator)
}

// The bytes of a file of an index: a magic, its version, its count, its
// entries sorted by key, then the hash of all before it.
cache_meta_encode :: proc(entries:[]Cache_Entry,allocator:=context.temp_allocator) -> []u8 {
    w:=kai.writer_make(allocator)
    kai.write_bytes(&w,transmute([]u8)string(CACHE_META_MAGIC))
    kai.write_value(&w,CACHE_META_VERSION)
    kai.write_value(&w,u32le(len(entries)))
    kai.write_bytes(&w,mem.slice_to_bytes(entries))
    sum:=store.address_of_bytes(w.data[:])
    kai.write_value(&w,sum)
    return w.data[:]
}

// The entries a file of an index holds, in allocator: ok false for bytes that
// are not one, whole and of this version, with each key once and in order.
cache_meta_decode :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> (entries:[]Cache_Entry,ok:bool) {
    HEAD :: len(CACHE_META_MAGIC)+2+4
    if len(bytes)<HEAD+size_of(store.Hash) || string(bytes[:len(CACHE_META_MAGIC)])!=CACHE_META_MAGIC {return}
    r:=kai.Reader{data=bytes[len(CACHE_META_MAGIC):]}
    if kai.read_value(&r,u16le)!=CACHE_META_VERSION {return}
    count:=int(kai.read_value(&r,u32le))
    if count>CACHE_ENTRIES_MAX || len(bytes)!=HEAD+count*size_of(Cache_Entry)+size_of(store.Hash) {return}
    body:=bytes[:len(bytes)-size_of(store.Hash)]
    sum:=(^store.Hash)(raw_data(bytes[len(body):]))^
    if store.address_of_bytes(body)!=sum {return}
    out,e:=make([]Cache_Entry,count,allocator)
    if e!=nil {return}
    copy(mem.slice_to_bytes(out),body[HEAD:])
    for x,i in out {
        if x.key=={} || x.output=={} || transmute(u8)x.flags&~u8(transmute(u8)Cache_Flags{.Disputed,.Token})!=0 || x.read_at<x.at {return}
        if i>0 && !key_before(out[i-1].key,x.key) {return}
    }
    return out,true
}

@(private)
key_before :: proc(a,b:store.Hash) -> bool {
    x,y:=a,b
    return mem.compare(x[:],y[:])<0
}

// Writes the index of org to its file: the whole file, through another that
// takes its place by a rename once synced, so a reader finds the old or the
// new one. Under o.cache_lock.
@(private)
cache_save :: proc(sv:^Server,org:kai.Org_Id,x:^Cache_Index) -> bool {
    entries:=make([]Cache_Entry,len(x.entries),context.temp_allocator)
    n:=0
    for _,e in x.entries {
        entries[n]=e
        n+=1
    }
    slice.sort_by(entries,proc(a,b:Cache_Entry) -> bool {return key_before(a.key,b.key)})
    if !file_replace(cache_meta_path(sv,org),cache_meta_encode(entries)) {
        log.errorf("kai serve: the index of a cache could not be written under %s/orgs: check the disk",sv.root)
        return false
    }
    x.dirty,x.written=false,time.tick_now()
    return true
}

// Writes the index when it changed and was last written CACHE_FLUSH_SECONDS
// ago, or now when at once. Under o.cache_lock.
@(private)
cache_flush :: proc(sv:^Server,org:kai.Org_Id,x:^Cache_Index,at_once:=false) {
    if !x.dirty {return}
    if at_once || x.written=={} || time.tick_since(x.written)>=CACHE_FLUSH_SECONDS*time.Second {cache_save(sv,org,x)}
}

// Writes bytes as the file at path, making its folder: through path.new, synced,
// then renamed over it, and the folder synced.
@(private)
file_replace :: proc(path:string,bytes:[]u8) -> bool {
    folder:=path[:strings.last_index_byte(path,'/')]
    if !os.is_dir(folder) && os.make_directory_all(folder)!=nil {return false}
    temp:=strings.concatenate({path,".new"},context.temp_allocator)
    file,oe:=os.open(temp,{.Write,.Create,.Trunc},{.Read_User,.Write_User})
    if oe!=nil {return false}
    n,we:=os.write(file,bytes)
    se:=os.sync(file)
    os.close(file)
    if we!=nil || se!=nil || n!=len(bytes) || os.rename(temp,path)!=nil {
        os.remove(temp)
        return false
    }
    return base.folder_sync(folder)
}

// The index of the cache of org, whose store is s, read the first time: from
// its file, kept for each key the refs name the same output for, and made
// for the others from the refs, as set now. ok false when the refs do not
// list. Under o.cache_lock.
@(private)
cache_index :: proc(sv:^Server,org:kai.Org_Id,o:^Org_Stores,s:^store.Store,now:i64) -> (x:^Cache_Index,ok:bool) {
    x=&o.cache_index
    if x.loaded {return x,true}
    refs,re:=store.ref_list(s,CACHE_NAMESPACE,context.temp_allocator)
    if re!=.None {return x,false}
    kept:[]Cache_Entry
    read:=false
    if bytes,e:=os.read_entire_file(cache_meta_path(sv,org),context.temp_allocator);e==nil {
        kept,read=cache_meta_decode(bytes)
        if !read {log.warnf("kai serve: the index of a cache under %s/orgs does not read: it is made again from the cache's keys",sv.root)}
    }
    if x.entries.allocator.procedure==nil {x.entries=make(map[store.Hash]Cache_Entry,sv.allocator)}
    clear(&x.entries)
    for ref in refs {
        key:store.Hash
        if !kai.hex_parse(ref.name,key[:]) || len(x.entries)>=CACHE_ENTRIES_MAX {continue}
        entry:=Cache_Entry{key=key,output=ref.hash,at=i64le(now),read_at=i64le(now),bytes=u64le(output_size(s,ref.hash))}
        if at,found:=slice.binary_search_by(kept,key,proc(e:Cache_Entry,k:store.Hash) -> slice.Ordering {
            if e.key==k {return .Equal}
            return key_before(e.key,k)?.Less:.Greater
        });found && kept[at].output==ref.hash {
            entry=kept[at]
        } else {
            x.dirty=true
        }
        x.entries[key]=entry
    }
    x.dirty||=len(kept)!=len(x.entries)
    x.loaded=true
    return x,true
}

// The bytes of an object of s; 0 when it does not open.
@(private)
output_size :: proc(s:^store.Store,output:store.Hash) -> u64 {
    o,e:=store.object_open(s,output)
    if e!=.None {return 0}
    defer store.object_close(&o)
    return store.object_size(&o)
}

// What the index of x counts. Under o.cache_lock.
@(private)
cache_count :: proc(x:^Cache_Index) -> (c:Cache_Count) {
    for _,e in x.entries {
        c.bytes+=u64(e.bytes)
        c.entries+=1
        if .Disputed in e.flags {c.disputes+=1}
    }
    return
}

// Forgets the keys of an index that go: from the refs, then from the index.
// Under o.cache_lock, with the gate of the cache's store exclusive or the
// keys' writers kept out by that lock. removed: how many went.
@(private)
cache_forget :: proc(s:^store.Store,x:^Cache_Index,going:[]store.Hash) -> (removed:int) {
    name:[64]u8
    for key in going {
        k:=key
        if store.ref_remove(s,CACHE_NAMESPACE,store.hex(k,&name))!=.None {continue}
        delete_key(&x.entries,key)
        removed+=1
    }
    if removed>0 {
        store.commit(s)
        x.dirty=true
    }
    return
}

// Serves a request of an org's cache.
@(private)
request_cache :: proc(se:^Caller,kind:kai.Msg,id:u32,org:kai.Org_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    now:=time.now()._nsec
    #partial switch kind {
    case .Cache_Get:
        keys:=kai.addresses_read(r)
        if !whole(r) {return false}
        if !session_may(se,org,kai.CACHE,false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that org's cache: ask an admin of the org for a role in it or a token")}
        k,refusal:=store_take(sv,org,kai.CACHE)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        s:=&k.s
        o:=server_org(sv,org)
        outputs:=make([]store.Hash,len(keys),context.temp_allocator)
        name:[64]u8
        hits:=0
        sync.mutex_lock(&o.cache_lock)
        x,indexed:=cache_index(sv,org,o,s,now)
        for key,i in keys {
            outputs[i],_=store.ref_get(s,CACHE_NAMESPACE,store.hex(key,&name))
            if outputs[i]=={} {continue}
            hits+=1
            if e:=&x.entries[key];indexed && e!=nil {
                e.read_at=i64le(now)
                x.dirty=true
            }
        }
        if indexed {cache_flush(sv,org,x)}
        sync.mutex_unlock(&o.cache_lock)
        sync.atomic_add(&sv.counts.cache_hits,u64(hits))
        sync.atomic_add(&sv.counts.cache_misses,u64(len(keys)-hits))
        return answer(se,id,mem.slice_data_cast([]u8,outputs))
    case .Cache_Put:
        key:=kai.read_value(r,store.Hash)
        output:=kai.read_value(r,store.Hash)
        if !whole(r) || output=={} || key=={} {return false}
        x,found:=session_standing(se,org)
        doc,de:=authority.org_read(sv.backing,org)
        if !found || de!=.None {return settle(se,id,.Missing)}
        token:=session_scope(se,org,.Cache_Write)
        if !token && (doc.cache_policy==.Tokens_Only || x.role<.Writer) {
            if doc.cache_policy==.Tokens_Only && x.role>=.Writer {return refuse(se,id,.Unauthorized,"this org's cache is written by tokens alone: build where a token of the org's cache writes")}
            return refuse(se,id,.Unauthorized,"this device writes nothing in that org's cache: ask an admin of the org for the writer role or a token")
        }
        k,refusal:=store_take(sv,org,kai.CACHE)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        gate_enter(k)
        s:=&k.s
        o:=server_org(sv,org)
        sync.mutex_lock(&o.cache_lock)
        defer sync.mutex_unlock(&o.cache_lock)
        index,indexed:=cache_index(sv,org,o,s,now)
        if !indexed {return refuse(se,id,.Failed,"the server could not read its cache: check its disk")}
        name:[64]u8
        held,_:=store.ref_get(s,CACHE_NAMESPACE,store.hex(key,&name))
        entry,listed:=index.entries[key]
        if !listed {entry=Cache_Entry{key=key,output=held}}
        disputed:=false
        // What stands for a key whose output a scrub found damaged is set again, with no dispute.
        if held!={} && kai.object_whole(s,held,se.raw) {
            if held==output {return cache_answer(se,id,held,.Disputed in entry.flags)}
            disputed=true
            entry.flags+={.Disputed}
            wins:=token && .Token not_in entry.flags
            by:=se.key
            short:[12]u8
            what:=fmt.tprintf("cache key %s: another output was offered by %s; %s",kai.hex_text(key[:6],name[:]),
                kai.hex_text(by[:6],short[:]),wins?"a token's output replaces a member's":"the first output stands")
            authority.cache_log(sv.backing,org,se.key,now,what)
            log.infof("kai serve: %s",what)
            if !wins {
                index.entries[key]=entry
                cache_flush(sv,org,index,true)
                return cache_answer(se,id,held,true)
            }
        }
        if !kai.object_whole(s,output,se.raw) {return refuse(se,id,.Missing,"the server does not hold that output whole: put its chunks first")}
        pause(sv,.Cache_Write)
        if store.ref_set(s,CACHE_NAMESPACE,store.hex(key,&name),output)!=.None || store.commit(s)!=.None {return refuse(se,id,.Failed,"the server could not keep the output: check its disk")}
        flags:=entry.flags&{.Disputed}
        if token {flags+={.Token}}
        index.entries[key]=Cache_Entry{key=key,output=output,by=se.key,at=i64le(now),read_at=i64le(now),bytes=u64le(output_size(s,output)),flags=flags}
        index.dirty=true
        cache_flush(sv,org,index,disputed)
        return cache_answer(se,id,output,disputed)
    case .Cache_Purge:
        by:=kai.read_value(r,kai.Key)
        since:=i64(kai.read_value(r,i64le))
        if !whole(r) {return false}
        if x,_:=session_standing(se,org);x.role<.Admin {return refuse(se,id,.Unauthorized,"only an admin of the org purges its cache")}
        removed:=0
        if store_exists(sv,org,kai.CACHE) {
            k,refusal:=store_take(sv,org,kai.CACHE)
            if k==nil {return refuse_store(se,id,refusal)}
            defer store_done(sv,k)
            gate_enter(k)
            o:=server_org(sv,org)
            sync.mutex_lock(&o.cache_lock)
            defer sync.mutex_unlock(&o.cache_lock)
            index,indexed:=cache_index(sv,org,o,&k.s,now)
            if !indexed {return refuse(se,id,.Failed,"the server could not read its cache: check its disk")}
            going:=make([dynamic]store.Hash,context.temp_allocator)
            for key,e in index.entries {
                if (by=={} || e.by==by) && i64(e.at)>=since {append(&going,key)}
            }
            removed=cache_forget(&k.s,index,going[:])
            cache_flush(sv,org,index,true)
        }
        who:=by
        buffer:[12]u8
        authority.cache_log(sv.backing,org,se.key,now,fmt.tprintf("cache purged: %d keys set by %s since %d",removed,by=={}?"anyone":kai.hex_text(who[:6],buffer[:]),since))
        count:=u32le(removed)
        return answer(se,id,mem.ptr_to_bytes(&count))
    case .Cache_Stats:
        if !whole(r) {return false}
        if !session_may(se,org,kai.CACHE,false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that org's cache: ask an admin of the org for a role in it or a token")}
        c:Cache_Count
        if store_exists(sv,org,kai.CACHE) {
            k,refusal:=store_take(sv,org,kai.CACHE)
            if k==nil {return refuse_store(se,id,refusal)}
            defer store_done(sv,k)
            o:=server_org(sv,org)
            sync.mutex_lock(&o.cache_lock)
            index,indexed:=cache_index(sv,org,o,&k.s,now)
            if indexed {c=cache_count(index)}
            sync.mutex_unlock(&o.cache_lock)
            if !indexed {return refuse(se,id,.Failed,"the server could not read its cache: check its disk")}
        }
        body:struct #packed {bytes:u64le,entries,disputes:u32le}
        body.bytes,body.entries,body.disputes=u64le(c.bytes),u32le(c.entries),u32le(c.disputes)
        return answer(se,id,mem.ptr_to_bytes(&body))
    case .Org_Policy:
        policy:=kai.read_value(r,u8)
        if !whole(r) || policy>u8(max(authority.Cache_Policy)) {return false}
        e:=authority.policy_set(sv.backing,org,se.key,authority.Cache_Policy(policy),now)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    }
    return false
}

// Answers a Cache_Put: the output that stands for its key, and whether the key is disputed.
@(private)
cache_answer :: proc(se:^Caller,id:u32,stands:store.Hash,disputed:bool) -> bool {
    out:=stands
    flag:=[1]u8{u8(disputed)}
    return answer(se,id,out[:],flag[:])
}

// Writes the indexes that changed since they were last written: what a server
// that stops keeps of when each key was last asked for.
@(private)
caches_flush :: proc(sv:^Server) {
    for org,o in sv.orgs {
        sync.mutex_lock(&o.cache_lock)
        if o.cache_index.loaded {cache_flush(sv,org,&o.cache_index,true)}
        sync.mutex_unlock(&o.cache_lock)
    }
}
