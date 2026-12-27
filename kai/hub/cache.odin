package hub

import "core:mem"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// The cache of a team: the output each key builds, which the first machine
// to name one sets. Its refs are all the server keeps of it: the time of a
// key's ref is when it was put or last asked for, since a hit sets the ref
// again unless this process did for a hit within store.CACHE_TOUCH. A sweep
// forgets by that time (sweep_cache), so a restart keeps the order.

@(private)
cache_namespace :: proc(shader:u8) -> string {return shader==1?SHADER_NAMESPACE:CACHE_NAMESPACE}

// Sets again, in one commit, the refs of the keys that named outputs and that
// this process did not set within store.CACHE_TOUCH, so their time says when
// they were last asked for. A key forgotten or set to another output since stays.
@(private)
cache_touch :: proc(sv:^Server,team:kai.Team_Id,k:^Kept,namespace:string,keys,outputs:[]store.Hash,now:i64) {
    o:=server_team(sv,team)
    stale:=make([dynamic]int,context.temp_allocator)
    sync.mutex_lock(&sv.lock)
    if o.cache_used==nil {o.cache_used=make(map[store.Hash]i64,sv.allocator)}
    for key,i in keys {
        if outputs[i]=={} || !store.cache_stale(o.cache_used[key],time.Time{_nsec=now}) {continue}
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
        if held,_:=store.ref_get(&k.s,namespace,name);held==outputs[i] {append(&sets,store.Ref_Set{namespace,name,held})}
    }
    if len(sets)>0 {store.refs_set(&k.s,sets[:])}
}

// Forgets the keys of going in the cache s of o, with its gate held: how
// many went.
@(private)
cache_forget :: proc(sv:^Server,o:^Team_Stores,s:^store.Store,going:[]store.Cache_Ref) -> (removed:int) {
    removed,_=store.cache_forget(s,going)
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    for x in going {
        key:store.Hash
        kai.hex_parse(x.name,key[:])
        delete_key(&o.cache_used,key)
    }
    return
}

// Serves a request of a team's cache.
@(private)
request_cache :: proc(se:^Caller,kind:kai.Msg,id:u32,team:kai.Team_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    now:=time.now()._nsec
    #partial switch kind {
    case .Cache_Holds,.Cache_Sources: return request_ddc(se,kind,id,team,r)
    case .Cache_Get:
        keys:=kai.addresses_read(r)
        shader:=kai.read_value(r,u8)
        if !whole(r) || shader>1 {return false}
        if !session_may(se,team,kai.CACHE,false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that team's cache: ask an admin of the team for a role in it or a token")}
        k,refusal:=store_take(sv,team,kai.CACHE)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        s:=&k.s
        outputs:=make([]store.Hash,len(keys),context.temp_allocator)
        name:[64]u8
        for key,i in keys {outputs[i],_=store.ref_get(s,cache_namespace(shader),store.hex(key,&name))}
        cache_touch(sv,team,k,cache_namespace(shader),keys,outputs,now)
        return answer(se,id,mem.slice_data_cast([]u8,outputs))
    case .Cache_Put:
        key:=kai.read_value(r,store.Hash)
        output:=kai.read_value(r,store.Hash)
        shader:=kai.read_value(r,u8)
        if !whole(r) || output=={} || shader>1 {return false}
        if !session_may(se,team,kai.CACHE,true) {
            return refuse(se,id,.Unauthorized,cache_write_why(se,team))
        }
        // Whoever draws with a shader runs what its maker wrote: a writer's
        // own stay on the writer's machine.
        if shader==1 && !session_scope(se,team,.Cache_Write) {
            if x,_:=session_standing(se,team);x.role<.Admin {
                return refuse(se,id,.Unauthorized,"only an admin or a build token puts shaders in the team's cache: this one stays on this machine")
            }
        }
        if _,why,disk:=upload_room(sv,team,.Cache);why!=.None {
            return refuse(se,id,why,why==.Full?full_why(sv,team,.Cache,disk):"the server could not measure the cache: check its disk")
        }
        k,refusal:=store_take(sv,team,kai.CACHE)
        if k==nil {return refuse_store(se,id,refusal)}
        defer store_done(sv,k)
        gate_enter(k)
        s:=&k.s
        o:=server_team(sv,team)
        // The first output of a key stands: a second writer learns of it.
        sync.mutex_lock(&o.cache_lock)
        defer sync.mutex_unlock(&o.cache_lock)
        name:[64]u8
        if held,e:=store.ref_get(s,cache_namespace(shader),store.hex(key,&name));e==.None {return answer(se,id,held[:])}
        if !kai.object_whole(s,output,se.raw) {return refuse(se,id,.Missing,"the server does not hold that output whole: put its chunks first")}
        pause(sv,.Cache_Write)
        if store.ref_set(s,cache_namespace(shader),store.hex(key,&name),output)!=.None {return refuse(se,id,.Failed,"the server could not keep the output: check its disk")}
        return answer(se,id,output[:])
    case .Cache_Stats:
        if !whole(r) {return false}
        if !session_may(se,team,kai.CACHE,false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that team's cache: ask an admin of the team for a role in it or a token")}
        body:struct #packed {bytes:u64le,entries:u32le}
        if store_exists(sv,team,kai.CACHE) {
            k,refusal:=store_take(sv,team,kai.CACHE)
            if k==nil {return refuse_store(se,id,refusal)}
            defer store_done(sv,k)
            usage,ue:=store.usage(&k.s)
            refs,re:=store.cache_refs(&k.s,{CACHE_NAMESPACE,SHADER_NAMESPACE})
            if ue!=.None || re!=.None {return refuse(se,id,.Failed,"the server could not read the cache: check its disk")}
            body.bytes,body.entries=u64le(usage.bytes),u32le(len(refs))
        }
        return answer(se,id,mem.ptr_to_bytes(&body))
    case .Cache_Purge:
        since:=i64(kai.read_value(r,i64le))
        if !whole(r) {return false}
        if x,_:=session_standing(se,team);x.role<.Admin {return refuse(se,id,.Unauthorized,"only an admin of the team purges its cache")}
        removed:u32le
        if store_exists(sv,team,kai.CACHE) {
            k,refusal:=store_take(sv,team,kai.CACHE)
            if k==nil {return refuse_store(se,id,refusal)}
            defer store_done(sv,k)
            gate_enter(k)
            o:=server_team(sv,team)
            sync.mutex_lock(&o.cache_lock)
            defer sync.mutex_unlock(&o.cache_lock)
            refs,e:=store.cache_refs(&k.s,{CACHE_NAMESPACE,SHADER_NAMESPACE})
            if e!=.None {return refuse(se,id,.Failed,"the server could not read the cache: check its disk")}
            going:=make([dynamic]store.Cache_Ref,context.temp_allocator)
            for x in refs {
                if x.time>=since {append(&going,x)}
            }
            removed=u32le(cache_forget(sv,o,&k.s,going[:]))
        }
        return answer(se,id,mem.ptr_to_bytes(&removed))
    case .Team_Policy:
        policy:=kai.read_value(r,u8)
        if !whole(r) || policy>u8(max(authority.Cache_Policy)) {return false}
        e:=authority.policy_set(sv.backing,team,se.key,authority.Cache_Policy(policy),now)
        if e==.None {server_event(sv,team,.Team,{})}
        return settle(se,id,e)
    }
    return false
}
