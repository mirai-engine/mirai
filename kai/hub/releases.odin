package hub

import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// What an extension does with the stores of what accounts publish (kai.RELEASES).
// The devices of an account send there as to a repository; which releases there are,
// who may read them and what of the store they keep is the extension's to say.

Release_Store :: struct {
    s:^store.Store,
    kept:^Kept,
}

// The store of an account, until releases_done: Missing while nothing was sent there.
releases_take :: proc(sv:^Server,account:kai.Principal_Id) -> (r:Release_Store,error:authority.Error) {
    team:=kai.Team_Id(account)
    if !store_exists(sv,team,kai.RELEASES) {return {},.Missing}
    k,refusal:=store_take(sv,team,kai.RELEASES)
    if refusal!=.None {return {},.Io}
    return {&k.s,k},.None
}

releases_done :: proc(sv:^Server,r:Release_Store) {
    if r.kept!=nil {store_done(sv,r.kept)}
}

// The accounts whose stores are on the disk, in the temp allocator.
releases_accounts :: proc(sv:^Server) -> (accounts:[]kai.Principal_Id,whole:bool) {
    places:[]Store_Place
    places,whole=stores_kept(sv)
    out:=make([dynamic]kai.Principal_Id,context.temp_allocator)
    for p in places {if p.repo==kai.RELEASES {append(&out,kai.Principal_Id(p.team))}}
    return out[:],whole
}

// Frees what the store of an account holds beyond live: what was sent before since,
// and what no release names any more. False when some of it stayed.
releases_sweep :: proc(sv:^Server,account:kai.Principal_Id,live:map[store.Hash]struct{},since:time.Time) -> bool {
    r,e:=releases_take(sv,account)
    if e!=.None {return e==.Missing}
    defer releases_done(sv,r)
    swept:Swept
    sweep_store(r.s,nil,{reclaim=true,since=since,wait=true,chunks=live,reserve=reserve_of(sv,r.s)},&swept)
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    if o:=sv.teams[kai.Team_Id(account)];o!=nil {o.measured[.Releases]={}}
    sv.releases_measured={}
    return swept.reason==.None
}

// What an account may still send, and why it is no more.
releases_room :: proc(sv:^Server,account:kai.Principal_Id) -> (room:u64,why:string) {
    refusal:kai.Refusal
    disk:bool
    room,refusal,disk=upload_room(sv,kai.Team_Id(account),.Releases)
    return room,full_why(sv,kai.Team_Id(account),.Releases,disk)
}

// The bytes the releases of every account hold, each counted whole, measured at
// most once a minute.
@(private)
releases_held :: proc(sv:^Server) -> (bytes:i64,known:bool) {
    sync.mutex_lock(&sv.lock)
    bytes,known=sv.releases_used,sv.releases_measured!={}
    fresh:=known && time.tick_since(sv.releases_measured)<=time.Minute
    sync.mutex_unlock(&sv.lock)
    if fresh {return}
    accounts,whole:=releases_accounts(sv)
    if !whole {return}
    held:i64
    for account in accounts {
        usage,e:=store.usage_at(team_store_root(sv,kai.Team_Id(account),kai.RELEASES))
        if e!=.None && e!=.Missing {return}
        held+=usage.bytes+usage.lent
    }
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    sv.releases_used,sv.releases_measured=held,time.tick_now()
    return held,true
}

// Answers a request of an extension for chunks that its asker may have: as Get does
// those the store of an account holds, or as Packed where a bucket has them.
releases_answer :: proc(se:^Caller,id:u32,account:kai.Principal_Id,addresses:[]store.Hash,packed:=false) -> bool {
    sv,team:=se.sv,kai.Team_Id(account)
    if !packed {
        if readers_take(se,id,team,kai.RELEASES,.Whole,addresses) {return true}
        return refuse(se,id,.Failed,"the server ran out of memory: try again later")
    }
    if sv.pool.bucket==nil {return answer(se,id,{0,0})}
    k,refusal:=store_take(sv,team,kai.RELEASES)
    if k==nil {return refuse_store(se,id,refusal)}
    defer store_done(sv,k)
    return packed_answer(se,id,k,nil,addresses)
}
