package hub

import "base:runtime"
import "core:os"
import "core:strings"
import "core:time"
import "mirai:store"

// The bytes of what the repositories and the packages of the server hold, each
// chunk once however many of them hold it (store.Lender). Which chunks a
// repository holds is said by its own store, and what is given to whom is asked
// of that store as if it had them, so nothing here is a grant. A private overlay
// and the cache of a team keep their own.
Pool :: struct {
    s:store.Store,
    open:bool,
}

@(private)
pool_root :: proc(sv:^Server) -> string {return strings.concatenate({sv.root,"/content"},context.temp_allocator)}

@(private)
pool_open :: proc(sv:^Server) -> bool {
    e:store.Error
    sv.pool.s,e=store.open(pool_root(sv),runtime.heap_allocator())
    sv.pool.open=e==.None
    return sv.pool.open
}

@(private)
pool_close :: proc(sv:^Server) {
    if sv.pool.open {store.close(&sv.pool.s)}
    sv.pool={}
}

// Has a store of the server keep its bytes in the pool.
@(private)
pool_lend :: proc(sv:^Server,s:^store.Store) -> store.Error {
    return store.lender_set(s,store.lender_of(&sv.pool.s))
}

// What a chunk put moments ago waits for the store that put it to say it holds it.
@(private) POOL_PUT :: 30*time.Minute

// Frees the chunks no store of the server holds. Nothing goes while one of them
// does not say what it holds. dead: chunks removed for good, which go however fresh.
@(private)
pool_sweep :: proc(sv:^Server,at:time.Time,swept:^Swept,dead:map[store.Hash]struct{}={},reclaim:=false) {
    if !sv.pool.open {return}
    held:=make(map[store.Hash]struct{},runtime.heap_allocator())
    defer delete(held)
    places,whole:=stores_kept(sv)
    if !whole {swept_left(swept,.Unreadable);return}
    for p in places {
        if p.repo=={} {continue} // a cache lends nothing
        k,_:=store_take(sv,p.team,p.repo)
        if k==nil {swept_left(swept,.Unreadable);return}
        _,e:=store.lent(&k.s,&held)
        store_done(sv,k)
        if e!=.None {swept_left(swept,.Unreadable);return}
    }
    if s,e:=blobs_store(&sv.blobs,false);e==.None {
        if _,le:=store.lent(s,&held);le!=.None {swept_left(swept,.Unreadable);return}
    } else if e!=.Missing {swept_left(swept,.Unreadable);return}
    // The teams were told already what left their own stores.
    own:Swept
    sweep_store(&sv.pool.s,nil,{now=at,reclaim=reclaim || sv.options.sweep_reclaim,since=time.time_add(at,-POOL_PUT),
                wait=true,whole=true,chunks=held,dead=dead,reserve=reserve_of(sv,&sv.pool.s)},&own)
    if own.reason!=.None {swept_left(swept,own.reason)}
    swept.incomplete+=own.incomplete
}
