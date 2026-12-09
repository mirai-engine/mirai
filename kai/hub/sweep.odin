package hub

import "core:slice"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

SWEEP_SECONDS :: 3600 // between the sweeps a running server makes
HEAD_DAYS :: 90       // a device's head that did not move for as long ends

// What a sweep freed and ended, for whoever logs it.
Swept :: struct {
    bytes:i64,   // of the packs removed
    heads:int,   // of devices, ended
    outputs:int, // of the caches, forgotten
}

// Reclaims what nothing names any more in the stores the server has open:
// in an org's repositories, what no bookmark and no device's head of a
// repository the org lists reaches, after ending the heads of devices that
// left or went quiet for HEAD_DAYS; in its cache, over the cache's quota, the
// half of the outputs asked for longest ago. A chunk written within
// store.GRACE stays, so a push under way loses nothing, and the pack the
// server still writes is left as it is: its dead chunks go once it is sealed
// (store.PACK_MAX) or the server starts again.
server_sweep :: proc(sv:^Server,now:=time.Time{}) -> (swept:Swept) {
    at:=now=={}?time.now():now
    ids:=make([dynamic]kai.Org_Id,context.temp_allocator)
    sync.mutex_lock(&sv.lock)
    for id in sv.orgs {append(&ids,id)}
    sync.mutex_unlock(&sv.lock)
    for id in ids {
        if sync.atomic_load(&sv.stopping) {return}
        sync.mutex_lock(&sv.lock)
        o:=sv.orgs[id]
        repos,cache:=o.open[.Repos],o.open[.Cache]
        sync.mutex_unlock(&sv.lock)
        if repos {sweep_repos(sv,id,&o.stores[.Repos],at,&swept)}
        if cache {sweep_cache(sv,o,&o.stores[.Cache],at,&swept)}
    }
    return
}

@(private)
sweep_repos :: proc(sv:^Server,id:kai.Org_Id,s:^store.Store,at:time.Time,swept:^Swept) {
    o,e:=authority.org_read(sv.backing,id)
    if e!=.None {return}
    span:=kai.span_make()
    before:=time.to_unix_nanoseconds(at)-HEAD_DAYS*24*i64(time.Hour)
    for r in o.repos {
        retired,_:=authority.heads_retire(sv.backing,id,r.id,before)
        swept.heads+=retired
        // A document that does not read keeps everything: nothing is swept.
        refs,re:=authority.refs_read(sv.backing,id,r.id,{},true)
        if re!=.None {return}
        roots:=make([dynamic]kai.Revision,context.temp_allocator)
        for b in refs.bookmarks {append(&roots,b.target)}
        for h in refs.heads {append(&roots,h.target)}
        kai.span_history(s,&span,roots[:])
    }
    live:=make([dynamic]store.Hash,0,len(span.changes)+len(span.folders)+len(span.files),context.temp_allocator)
    append(&live,..span.changes[:])
    append(&live,..span.folders[:])
    append(&live,..span.files[:])
    if result,se:=store.sweep(s,live[:],at);se==.None {swept.bytes+=result.bytes}
}

@(private)
sweep_cache :: proc(sv:^Server,o:^Org_Stores,s:^store.Store,at:time.Time,swept:^Swept) {
    over:=false
    if sv.options.cache_quota>0 {
        usage,e:=store.usage(s)
        over=e==.None && usage.bytes>sv.options.cache_quota
    }
    if over {
        refs,e:=store.ref_list(s,CACHE_NAMESPACE,context.temp_allocator)
        if e!=.None {return}
        Used :: struct {name:string,at:i64}
        used:=make([]Used,len(refs),context.temp_allocator)
        sync.mutex_lock(&sv.lock)
        for r,i in refs {
            key:store.Hash
            kai.hex_parse(r.name,key[:])
            // What nobody asked for since the server started is the oldest.
            used[i]={r.name,o.cache_used[key]}
        }
        sync.mutex_unlock(&sv.lock)
        slice.sort_by(used,proc(a,b:Used) -> bool {return a.at<b.at})
        for u in used[:(len(used)+1)/2] {
            if store.ref_remove(s,CACHE_NAMESPACE,u.name)==.None {swept.outputs+=1}
        }
        store.commit(s)
    }
    if result,se:=store.sweep(s,nil,at);se==.None {swept.bytes+=result.bytes}
}
