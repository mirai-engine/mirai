package hub

import "core:mem"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:store"

// The cache of an org: the output each key builds, which the first machine
// to name one sets.

// Notes that the keys with an output were asked for now: what a sweep of a
// cache over its quota keeps longest.
@(private)
cache_touch :: proc(sv:^Server,org:kai.Org_Id,keys,outputs:[]store.Hash,now:i64) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    o:=sv.orgs[org]
    if o==nil {return}
    if o.cache_used==nil {o.cache_used=make(map[store.Hash]i64,sv.allocator)}
    for key,i in keys {
        if outputs[i]!={} {o.cache_used[key]=now}
    }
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
        if !session_may(se,org,.Cache,false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that org's cache: ask an admin of the org for an invite or a token")}
        s:=server_store(sv,org,.Cache)
        if s==nil {return refuse(se,id,.Failed,"the org's cache does not open on the server")}
        outputs:=make([]store.Hash,len(keys),context.temp_allocator)
        name:[64]u8
        for key,i in keys {outputs[i],_=store.ref_get(s,CACHE_NAMESPACE,store.hex(key,&name))}
        cache_touch(sv,org,keys,outputs,now)
        return answer(se,id,mem.slice_data_cast([]u8,outputs))
    case .Cache_Put:
        key:=kai.read_value(r,store.Hash)
        output:=kai.read_value(r,store.Hash)
        if !whole(r) || output=={} {return false}
        if !session_may(se,org,.Cache,true) {return refuse(se,id,.Unauthorized,"this device writes nothing in that org's cache: ask an admin of the org for the writer role or a token")}
        s:=server_store(sv,org,.Cache)
        o:=server_org(sv,org)
        if s==nil || o==nil {return refuse(se,id,.Failed,"the org's cache does not open on the server")}
        // The first output of a key stands: a second writer learns of it.
        sync.mutex_lock(&o.cache_lock)
        defer sync.mutex_unlock(&o.cache_lock)
        name:[64]u8
        if held,e:=store.ref_get(s,CACHE_NAMESPACE,store.hex(key,&name));e==.None {return answer(se,id,held[:])}
        if !kai.object_whole(s,output,se.raw) {return refuse(se,id,.Missing,"the server does not hold that output whole: put its chunks first")}
        if store.ref_set(s,CACHE_NAMESPACE,store.hex(key,&name),output)!=.None || store.commit(s)!=.None {return refuse(se,id,.Failed,"the server could not keep the output: check its disk")}
        cache_touch(sv,org,{key},{output},now)
        return answer(se,id,output[:])
    }
    return false
}
