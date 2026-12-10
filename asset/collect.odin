package asset

import "core:time"
import "mirai:store"

// Sweeps the machine's store: the one procedure a long-running owner of it
// (a share, an editor) calls now and then. What stays is what live names
// (what the owner holds open), what every lease of a running process names,
// and every ref of every namespace. While another sweep runs or a batch is
// open the result is busy and nothing is swept: the owner sweeps again later.
// reclaim: what nothing names leaves the disk now (store.Sweep_Options).
store_sweep :: proc(s:^store.Store,live:[]store.Hash,now:Maybe(time.Time)=nil,reclaim:=false) -> (result:store.Sweep_Result,error:store.Error) {
    held:=make([dynamic]store.Hash,0,len(live)+256,context.temp_allocator)
    append(&held,..live)
    namespaces:=store.ref_namespaces(s,context.temp_allocator) or_return
    for namespace in namespaces {
        refs:=store.ref_list(s,namespace,context.temp_allocator) or_return
        for ref in refs {append(&held,ref.hash)}
    }
    return store.sweep(s,held[:],{now=now,reclaim=reclaim})
}
