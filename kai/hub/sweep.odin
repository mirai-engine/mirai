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
    stores:int,  // swept to their end: one found busy is not
}

// Reclaims what nothing names any more in the stores of every org on the
// server's disk: in each repository an org lists, what no bookmark and no
// device's head of it reaches, after ending the heads of devices that left or
// went quiet for HEAD_DAYS; what is left of a repository it lists no more
// while the authority keeps a document of it; in
// its cache, at the cache's quota, the half of the outputs asked for longest
// ago. A chunk written within store.GRACE stays, so a push under way loses
// nothing, and the pack the server still writes is left as it is: its dead
// chunks go once it is sealed (store.PACK_MAX) or the server starts again.
server_sweep :: proc(sv:^Server,now:=time.Time{}) -> (swept:Swept) {
    at:=now=={}?time.now():now
    orgs,_:=authority.orgs_list(sv.backing)
    for id in orgs {
        if sync.atomic_load(&sv.stopping) {return}
        sweep_repos(sv,id,at,&swept)
        if store_exists(sv,id,kai.CACHE) {
            if k,_:=store_take(sv,id,kai.CACHE);k!=nil {
                sweep_cache(sv,server_org(sv,id),&k.s,at,&swept)
                store_done(sv,k)
            }
        }
        // What it freed is measured again at the next Put.
        sync.mutex_lock(&sv.lock)
        if o:=sv.orgs[id];o!=nil {o.measured={}}
        sync.mutex_unlock(&sv.lock)
    }
    return
}

@(private)
sweep_repos :: proc(sv:^Server,id:kai.Org_Id,at:time.Time,swept:^Swept) {
    o,e:=authority.org_read(sv.backing,id)
    if e!=.None {return}
    before:=time.to_unix_nanoseconds(at)-HEAD_DAYS*24*i64(time.Hour)
    kept,_:=authority.repos_kept(sv.backing,id)
    for repo in kept {
        if _,listed:=authority.org_repo(&o,repo);!listed {repo_drop(sv,id,repo)}
    }
    for x in o.repos {
        if sync.atomic_load(&sv.stopping) {return}
        repo:=x.id
        if !store_exists(sv,id,repo) {continue}
        k,_:=store_take(sv,id,repo)
        if k==nil {continue}
        defer store_done(sv,k)
        retired,_:=authority.heads_retire(sv.backing,id,repo,before)
        swept.heads+=retired
        // A document that does not read keeps everything: nothing is swept.
        refs,re:=authority.refs_read(sv.backing,id,repo,{},true)
        if re!=.None {continue}
        pause(sv,.Sweep_Roots)
        roots:=make([dynamic]kai.Revision,context.temp_allocator)
        for b in refs.bookmarks {append(&roots,b.target)}
        for h in refs.heads {append(&roots,h.target)}
        span:=kai.span_make()
        kai.span_history(&k.s,&span,roots[:])
        live:=make([dynamic]store.Hash,0,len(span.changes)+len(span.folders)+len(span.files),context.temp_allocator)
        append(&live,..span.changes[:])
        append(&live,..span.folders[:])
        append(&live,..span.files[:])
        if result,se:=store.sweep(&k.s,live[:],{now=at,reclaim=sv.options.sweep_reclaim});se==.None {
            swept.bytes+=result.bytes
            swept.stores+=int(!result.busy)
        }
    }
}

@(private)
sweep_cache :: proc(sv:^Server,o:^Org_Stores,s:^store.Store,at:time.Time,swept:^Swept) {
    over:=false
    if sv.options.cache_quota>0 {
        usage,e:=store.usage(s)
        over=e==.None && usage.bytes>=sv.options.cache_quota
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
            if store.ref_remove(s,CACHE_NAMESPACE,u.name)!=.None {continue}
            swept.outputs+=1
            key:store.Hash
            kai.hex_parse(u.name,key[:])
            sync.mutex_lock(&sv.lock)
            delete_key(&o.cache_used,key)
            sync.mutex_unlock(&sv.lock)
        }
        store.commit(s)
    }
    if result,se:=store.sweep(s,nil,{now=at,reclaim=sv.options.sweep_reclaim});se==.None {
        swept.bytes+=result.bytes
        swept.stores+=int(!result.busy)
    }
}
