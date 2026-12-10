package hub

import "core:mem"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// The cache of an org: the output each key builds, which the first machine
// to name one sets. Its refs are all the server keeps of it: the time of a
// key's ref is when it was put or last asked for, since a hit sets the ref
// again unless this process did for a hit within CACHE_TOUCH. A sweep
// forgets by that time (sweep_cache), so a restart keeps the order.

CACHE_TTL_DAYS :: 14     // a key nobody asked for this long goes at the next sweep
CACHE_LOW :: 85          // percent of --cache-quota a sweep over it brings the cache down to
CACHE_TOUCH :: time.Hour // how often a hit sets its key's ref again, at most

// Sets again, in one commit, the refs of the keys that named outputs and that
// this process did not set within CACHE_TOUCH, so their time says when they
// were last asked for. A key forgotten or set to another output since stays.
@(private)
cache_touch :: proc(sv:^Server,org:kai.Org_Id,k:^Kept,keys,outputs:[]store.Hash,now:i64) {
    o:=server_org(sv,org)
    stale:=make([dynamic]int,context.temp_allocator)
    sync.mutex_lock(&sv.lock)
    if o.cache_used==nil {o.cache_used=make(map[store.Hash]i64,sv.allocator)}
    for key,i in keys {
        if outputs[i]=={} || now-o.cache_used[key]<i64(CACHE_TOUCH) {continue}
        o.cache_used[key]=now
        append(&stale,i)
    }
    sync.mutex_unlock(&sv.lock)
    if len(stale)==0 {return}
    gate_enter(k)
    sync.mutex_lock(&o.cache_lock)
    defer sync.mutex_unlock(&o.cache_lock)
    sets:=make([dynamic]store.Ref_Set,context.temp_allocator)
    for i in stale {
        name:=string(store.hex(keys[i],new([64]u8,context.temp_allocator)))
        if held,_:=store.ref_get(&k.s,CACHE_NAMESPACE,name);held==outputs[i] {append(&sets,store.Ref_Set{CACHE_NAMESPACE,name,held})}
    }
    if len(sets)>0 {store.refs_set(&k.s,sets[:])}
}

// Forgets the keys of going in the cache s of o, with its gate held: how
// many went.
@(private)
cache_forget :: proc(sv:^Server,o:^Org_Stores,s:^store.Store,going:[]store.Ref) -> (removed:int) {
    for x in going {
        if store.ref_remove(s,CACHE_NAMESPACE,x.name)!=.None {continue}
        removed+=1
        key:store.Hash
        kai.hex_parse(x.name,key[:])
        sync.mutex_lock(&sv.lock)
        delete_key(&o.cache_used,key)
        sync.mutex_unlock(&sv.lock)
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
        outputs:=make([]store.Hash,len(keys),context.temp_allocator)
        name:[64]u8
        for key,i in keys {outputs[i],_=store.ref_get(s,CACHE_NAMESPACE,store.hex(key,&name))}
        cache_touch(sv,org,k,keys,outputs,now)
        return answer(se,id,mem.slice_data_cast([]u8,outputs))
    case .Cache_Put:
        key:=kai.read_value(r,store.Hash)
        output:=kai.read_value(r,store.Hash)
        if !whole(r) || output=={} {return false}
        if !session_may(se,org,kai.CACHE,true) {return refuse(se,id,.Unauthorized,"this device writes nothing in that org's cache: ask an admin of the org for the writer role or a token")}
        if !session_scope(se,org,.Cache_Write) {
            if doc,e:=authority.org_read(sv.backing,org);e!=.None || doc.cache_policy==.Tokens_Only {return refuse(se,id,.Unauthorized,"tokens alone write this org's cache: build where a token of it writes")}
        }
        k,refusal:=store_take(sv,org,kai.CACHE)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        gate_enter(k)
        s:=&k.s
        o:=server_org(sv,org)
        // The first output of a key stands: a second writer learns of it.
        sync.mutex_lock(&o.cache_lock)
        defer sync.mutex_unlock(&o.cache_lock)
        name:[64]u8
        if held,e:=store.ref_get(s,CACHE_NAMESPACE,store.hex(key,&name));e==.None {return answer(se,id,held[:])}
        if !kai.object_whole(s,output,se.raw) {return refuse(se,id,.Missing,"the server does not hold that output whole: put its chunks first")}
        pause(sv,.Cache_Write)
        if store.ref_set(s,CACHE_NAMESPACE,store.hex(key,&name),output)!=.None {return refuse(se,id,.Failed,"the server could not keep the output: check its disk")}
        return answer(se,id,output[:])
    case .Cache_Stats:
        if !whole(r) {return false}
        if !session_may(se,org,kai.CACHE,false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that org's cache: ask an admin of the org for a role in it or a token")}
        body:struct #packed {bytes:u64le,entries:u32le}
        if store_exists(sv,org,kai.CACHE) {
            k,refusal:=store_take(sv,org,kai.CACHE)
            if k==nil {return refuse_store(se,id,refusal)}
            defer store_done(sv,k)
            usage,ue:=store.usage(&k.s)
            refs,re:=store.ref_list(&k.s,CACHE_NAMESPACE,context.temp_allocator)
            if ue!=.None || re!=.None {return refuse(se,id,.Failed,"the server could not read the cache: check its disk")}
            body.bytes,body.entries=u64le(usage.bytes),u32le(len(refs))
        }
        return answer(se,id,mem.ptr_to_bytes(&body))
    case .Cache_Purge:
        since:=i64(kai.read_value(r,i64le))
        if !whole(r) {return false}
        if x,_:=session_standing(se,org);x.role<.Admin {return refuse(se,id,.Unauthorized,"only an admin of the org purges its cache")}
        removed:u32le
        if store_exists(sv,org,kai.CACHE) {
            k,refusal:=store_take(sv,org,kai.CACHE)
            if k==nil {return refuse_store(se,id,refusal)}
            defer store_done(sv,k)
            gate_enter(k)
            o:=server_org(sv,org)
            sync.mutex_lock(&o.cache_lock)
            defer sync.mutex_unlock(&o.cache_lock)
            refs,e:=store.ref_list(&k.s,CACHE_NAMESPACE,context.temp_allocator)
            if e!=.None {return refuse(se,id,.Failed,"the server could not read the cache: check its disk")}
            going:=make([dynamic]store.Ref,context.temp_allocator)
            for x in refs {
                if x.time>=since {append(&going,x)}
            }
            removed=u32le(cache_forget(sv,o,&k.s,going[:]))
        }
        return answer(se,id,mem.ptr_to_bytes(&removed))
    case .Org_Policy:
        policy:=kai.read_value(r,u8)
        if !whole(r) || policy>u8(max(authority.Cache_Policy)) {return false}
        e:=authority.policy_set(sv.backing,org,se.key,authority.Cache_Policy(policy),now)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    }
    return false
}
