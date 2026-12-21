package asset

import "core:strings"
import "core:time"
import "mirai:store"

// Sweeps the machine's store: the one procedure a long-running owner of it
// (a share, an editor) calls now and then. First the refs of every cache
// namespace (store.CACHE_PREFIX) that cache expires go (store.cache_expiring).
// What stays is what live names (what the owner holds open), what every lease
// of a running process names, and every ref left of every namespace. While
// another sweep runs or a batch is open the result is busy and nothing is
// swept: the owner sweeps again later.
// reclaim: what nothing names leaves the disk now (store.Sweep_Options).
store_sweep :: proc(s:^store.Store,live:[]store.Hash,now:Maybe(time.Time)=nil,reclaim:=false,cache:=MACHINE_CACHE) -> (result:store.Sweep_Result,error:store.Error) {
    at:=now.? or_else time.now()
    namespaces:=store.ref_namespaces(s,context.temp_allocator) or_return
    caches:=make([dynamic]string,0,len(namespaces),context.temp_allocator)
    for namespace in namespaces {
        if strings.has_prefix(namespace,store.CACHE_PREFIX) {append(&caches,namespace)}
    }
    if len(caches)>0 {
        refs:=store.cache_refs(s,caches[:]) or_return
        store.cache_forget(s,refs[:store.cache_expiring(s,refs,at,cache)],at) or_return
    }
    held:=make([dynamic]store.Hash,0,len(live)+256,context.temp_allocator)
    append(&held,..live)
    for namespace in namespaces {
        refs:=store.ref_list(s,namespace,context.temp_allocator) or_return
        for ref in refs {append(&held,ref.hash)}
    }
    return store.sweep(s,held[:],{now=now,reclaim=reclaim})
}

// What the sweep of the machine's store keeps of its caches unless the
// machine says otherwise (cook/cache.machine_policy).
MACHINE_CACHE :: store.Cache_Policy{ttl=store.CACHE_TTL,budget=MACHINE_CACHE_BUDGET}
MACHINE_CACHE_BUDGET :: 20<<30
