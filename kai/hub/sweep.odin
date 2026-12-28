package hub

import "core:log"
import "core:mem"
import "core:os"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:std/base"
import "mirai:store"

SWEEP_SECONDS :: 3600       // between the sweeps a running server makes
DEPARTED_DAYS :: 30         // the heads of a device that left its team stay roots this long
UPLOAD_RENEW_SECONDS :: 600 // a connection that goes on sending says so in the Uploads this often

// What a sweep freed and ended, for whoever logs it.
Swept :: struct {
    bytes:i64,      // the disk got back, of what a reader still maps once it lets go
    live:i64,       // bytes that stay, of the stores swept
    compacted:int,  // packs whose live chunks were written again
    heads:int,      // of devices, ended
    outputs:int,    // of the caches, forgotten
    stores:int,     // swept to their end: one found busy is not
    incomplete:int, // of those, the ones where a ref reaches an object that is not whole: nothing was reclaimed there
    artifacts:int,  // records past their time
    reason:store.Sweep_Incomplete, // the first reason something was left that could have gone
    duration:time.Duration,
}

@(private)
swept_add :: proc(to:^Swept,x:Swept) {
    to.bytes+=x.bytes
    to.live+=x.live
    to.compacted+=x.compacted
    to.heads+=x.heads
    to.outputs+=x.outputs
    to.stores+=x.stores
    to.incomplete+=x.incomplete
    to.artifacts+=x.artifacts
    if to.reason==.None {to.reason=x.reason}
}

// What a sweep left behind, as the log says it.
@(private)
SWEPT_WORDS :: [store.Sweep_Incomplete]string{
    .None="",.Busy="a store was busy",.Unreadable="a ref reaches an object that is not whole: run kai serve --verify",
    .No_Room="the disk had no room to write packs again",.Undeletable="files would not delete",
}

@(private)
swept_log :: proc(x:Swept) {
    if x.stores==0 && x.reason==.None {return}
    log.infof("sweep: %s live, %s freed, %d packs compacted in %d stores, %d heads, %d cache outputs and %d artifact records ended, %v",
              base.bytes_text(x.live),base.bytes_text(x.bytes),x.compacted,x.stores,x.heads,x.outputs,x.artifacts,x.duration)
    words:=SWEPT_WORDS
    if x.reason!=.None {log.warnf("sweep: not everything was reclaimed (%d stores of none): %s",x.incomplete,words[x.reason])}
}

// What the last sweep of the stores of team did; zero before the first.
@(private)
sweep_stats :: proc(sv:^Server,team:kai.Team_Id) -> kai.Sweep_Stats {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    o:=sv.teams[team]
    return o==nil?{}:o.swept
}

// The gate of the refs of one store of the server. Whoever writes a ref of
// it (a head, a branch, a key of the cache) holds it shared from the check
// that what the ref names is whole to the write; a sweep holds it exclusive
// to read the roots and to reclaim, and not while it marks, so a ref is
// written while a sweep marks and never while one reclaims. A root written
// while a sweep marks is noted in late, which the sweep walks before it
// reclaims: what a ref names by then, it reached.
@(private)
Refs_Gate :: struct {
    sweep_lock:sync.Mutex,      // serializes sweeps (server_sweep and Obliterate) on this store
    lock:sync.RW_Mutex,
    marking:bool,               // a sweep read the roots and has not reclaimed; written with lock exclusive and sv.lock
    late:[dynamic]kai.Revision, // the roots written since; under the server's lock, as lost
    lost:bool,                  // one of them was not noted: the sweep reclaims nothing
}

// Holds the gate of k shared until the scope it is called in ends.
@(private,deferred_in=gate_leave)
gate_enter :: proc(k:^Kept) {sync.rw_mutex_shared_lock(&k.gate.lock)}

@(private)
gate_leave :: proc(k:^Kept) {sync.rw_mutex_shared_unlock(&k.gate.lock)}

// What a connection sends to a repository that no ref it wrote names yet.
@(private)
Sending :: struct {
    repo:kai.Repo_Id,
    renewed:i64, // ns: when it last said so in the repository's Uploads; 0: it sends nothing
}

// The connections of one device that send to one repository.
@(private)
Sender :: struct {
    repo:kai.Repo_Id,
    key:kai.Key,
}

// Notes in the Uploads of a repository that the caller's device sends it
// objects, before a Put of them is kept and with the gate held: a sweep
// keeps what the device sends from then on. False when the server could not
// write it. The cache has no Uploads: what is sent to it stays store.GRACE.
@(private)
upload_goes_on :: proc(se:^Caller,repo:kai.Repo_Id) -> bool {
    if repo==kai.CACHE {return true}
    u:=&se.upload
    now:=time.now()._nsec
    same:=u.renewed!=0 && u.repo==repo
    if same && now-u.renewed<UPLOAD_RENEW_SECONDS*i64(time.Second) {return true}
    // The document keeps UPLOADS_MAX devices: one more sends beside them,
    // and what it sends stays as long as theirs.
    if e:=authority.upload_renew(se.sv.backing,repo,se.key,now);e!=.None && e!=.Too_Large {return false}
    if !same {
        upload_leave(se)
        senders(se.sv,{repo,se.key},1)
    }
    u^={repo,now}
    return true
}

// The connection sends nothing any more: true when no other connection of
// its device sends to that repository either.
@(private)
upload_leave :: proc(se:^Caller) -> (last:bool) {
    u:=se.upload
    if u.renewed==0 {return false}
    se.upload={}
    return senders(se.sv,{u.repo,se.key},-1)==0
}

// How many connections of a device send to a repository, after delta more.
@(private)
senders :: proc(sv:^Server,who:Sender,delta:int) -> (count:int) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    count=sv.senders[who]+delta
    if count>0 {sv.senders[who]=count} else {delete_key(&sv.senders,who)}
    return
}

// A ref of the caller's was written to target, with the gate of k held: a
// sweep that marks walks it before it reclaims, and the upload of the
// caller's device ends once none of its connections sends there.
@(private)
ref_wrote :: proc(se:^Caller,k:^Kept,repo:kai.Repo_Id,target:kai.Revision) {
    sv:=se.sv
    sync.mutex_lock(&sv.lock)
    if k.gate.marking {
        if _,e:=append(&k.gate.late,target);e!=nil {k.gate.lost=true}
    }
    sync.mutex_unlock(&sv.lock)
    upload_finish(se,repo)
}

@(private)
upload_finish :: proc(se:^Caller,repo:kai.Repo_Id) {
    if se.upload.repo==repo && upload_leave(se) {
        authority.upload_end(se.sv.backing,repo,se.key)
    }
}

// Reclaims what nothing names any more in the stores of every team on the
// server's disk, and never what a ref names or reaches by the time it ends,
// nor what an upload under way sent. In each repository a team lists: what
// no branch and no device's head of it reaches, and no upload its Uploads
// keep wrote; then the heads that ended (authority.heads_retire) are roots
// no more. What is left of a repository the team lists no more goes while the
// authority keeps a document or a store of it. In its cache, the outputs
// nobody asked for within --cache-ttl, and at its quota those asked for
// longest ago (sweep_cache). A chunk written within store.GRACE stays, unless
// the server's sweeps reclaim at once (Server_Options.sweep_reclaim); the
// pack the server still writes is sealed by the sweep, so its dead chunks go
// with the rest.
server_sweep :: proc(sv:^Server,now:=time.Time{}) -> (swept:Swept) {
    at:=now=={}?time.now():now
    if x:=&sv.options.extension;x.sweep!=nil {x.sweep(x.data,sv,time.to_unix_seconds(at))}
    blobs_sweep(sv,at,&swept)
    teams,_:=authority.owners_list(sv.backing)
    // A deleted repo may have left a partial store or documents at shutdown.
    kept,_:=authority.repos_kept(sv.backing)
    for repo in kept {if _,e:=authority.repo_read(sv.backing,repo);e==.Missing {repo_drop(sv,{},repo)}}
    stores,_:=stores_kept(sv)
    for p in stores {if p.repo!={} && p.team=={} {repo_drop(sv,{},p.repo)}}
    // What a walk of one store takes is freed before the next, and what the
    // caller keeps in its temp allocator stays.
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch,sv.allocator,sv.allocator)
    defer mem.dynamic_arena_destroy(&scratch)
    for id in teams {
        if sync.atomic_load(&sv.stopping) {return}
        one:Swept
        started:=time.tick_now()
        if store_exists(sv,id,kai.CACHE) {
            if k,_:=store_take(sv,id,kai.CACHE);k!=nil {
                context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
                sweep_cache(sv,id,server_team(sv,id),k,at,&one)
                store_done(sv,k)
                free_all(context.temp_allocator)
            }
        }
        sweep_repos(sv,id,at,&one,mem.dynamic_arena_allocator(&scratch))
        one.duration=time.tick_since(started)
        swept_add(&swept,one)
        // What it freed is measured again at the next Put.
        sync.mutex_lock(&sv.lock)
        if o:=sv.teams[id];o!=nil {
            o.measured={}
            o.swept={i64le(at._nsec),i64le(one.duration),i64le(one.live),i64le(one.bytes),u32le(one.stores),
                     u32le(one.incomplete),u32le(one.compacted),u32le(one.heads),u32le(one.outputs),
                     u32le(one.artifacts),one.reason}
        }
        sync.mutex_unlock(&sv.lock)
        swept.duration+=one.duration
    }
    pool_sweep(sv,at,&swept)
    return
}

// Sweeps every repository of the team, each in scratch, which is freed after it.
@(private)
sweep_repos :: proc(sv:^Server,id:kai.Team_Id,at:time.Time,swept:^Swept,scratch:mem.Allocator) {
    o,e:=authority.catalog_read(sv.backing)
    if e!=.None {return}
    context.temp_allocator=scratch
    for x in o.repos {
        if kai.Team_Id(x.owner.id)!=id {continue}
        free_all(context.temp_allocator)
        if sync.atomic_load(&sv.stopping) {return}
        if ended,ae:=authority.artifacts_expire(sv.backing,x.repo_id,at._nsec);ae==.None {swept.artifacts+=ended}
        if !store_exists(sv,id,x.repo_id) {continue}
        k,_:=store_take(sv,id,x.repo_id)
        if k==nil {continue}
        sweep_repo(sv,k,id,x.repo_id,at,swept)
        store_done(sv,k)
        if os.is_dir(team_store_root(sv,id,x.repo_id,true)) {
            if child,_:=store_take(sv,id,x.repo_id,private_store=true);child!=nil {
                sweep_repo(sv,child,id,x.repo_id,at,swept)
                store_done(sv,child)
            } else {swept_left(swept,.Unreadable)}
        }
    }
    free_all(context.temp_allocator)
}

// Sweeps one repository of team. reclaim: what no root reaches leaves the disk
// at once, whatever the server's sweeps do.
@(private)
sweep_repo :: proc(sv:^Server,k:^Kept,team:kai.Team_Id,repo:kai.Repo_Id,at:time.Time,swept:^Swept,reclaim:=false) {
    sync.mutex_lock(&k.gate.sweep_lock)
    defer sync.mutex_unlock(&k.gate.sweep_lock)
    sweep_repo_locked(sv,k,team,repo,at,swept,reclaim)
}

// Sweeps one repository of team with k.gate.sweep_lock already held.
@(private)
sweep_repo_locked :: proc(sv:^Server,k:^Kept,team:kai.Team_Id,repo:kai.Repo_Id,at:time.Time,swept:^Swept,reclaim:=false) {
    m:=Mark{k=k,repo=repo}
    if !sweep_mark(sv,&m,team) {
        swept_left(swept,.Unreadable)
        return
    }
    sweep_reclaim(sv,&m,team,at,swept,reclaim)
}

// What a sweep marked of one repository.
@(private)
Mark :: struct {
    k:^Kept,
    repo:kai.Repo_Id,
    span:kai.Span,
    published:[]authority.Published, // heads its branches reach, each with where the one that does was
}

// Reads the roots of one repository with the gate exclusive and marks what
// they reach with the gate free: false when its refs do not read, and then
// nothing of it is swept.
@(private)
sweep_mark :: proc(sv:^Server,m:^Mark,team:kai.Team_Id) -> bool {
    g:=&m.k.gate
    sync.rw_mutex_lock(&g.lock)
    refs,e:=authority.refs_kept(sv.backing,m.repo)
    gone:[]store.Hash
    if e==.None && m.k.parent==nil {gone,e=authority.refs_obliterated(&refs)}
    solutions:[]kai.Revision
    if e==.None && m.k.parent==nil {solutions,e=authority.proposal_tips(sv.backing,m.repo)}
    sync.mutex_lock(&sv.lock)
    g.marking=e==.None
    sync.mutex_unlock(&sv.lock)
    sync.rw_mutex_unlock(&g.lock)
    if e!=.None {return false}
    pause(sv,.Sweep_Roots)
    // The branches first: a head they reach already is published.
    m.span=kai.span_make()
    if m.k.parent!=nil {
        if refs.private_overlay!={} {kai.span_history(&m.k.s,&m.span,{refs.private_overlay})}
        return true
    }
    m.span.obliterated=gone
    // main before them: it is the one that stays.
    by:=make([]kai.Revision,len(refs.heads),context.temp_allocator)
    for first in ([2]bool{true,false}) {
        for x in refs.branches {
            if (x.name==kai.BRANCH_DEFAULT)!=first {continue}
            kai.span_history(&m.k.s,&m.span,{x.target})
            for h,i in refs.heads {
                if by[i]=={} && kai.span_reached(&m.span,h.target) {by[i]=x.target}
            }
        }
    }
    published:=make([dynamic]authority.Published,context.temp_allocator)
    for h,i in refs.heads {
        if by[i]!={} {append(&published,authority.Published{h,by[i]})}
    }
    m.published=published[:]
    kai.span_history(&m.k.s,&m.span,solutions)
    for h in refs.heads {kai.span_history(&m.k.s,&m.span,{h.target})}
    return true
}

// With the gate exclusive, walks the roots written since the mark and
// reclaims what the marks reached of one repository.
@(private)
sweep_reclaim :: proc(sv:^Server,m:^Mark,team:kai.Team_Id,at:time.Time,swept:^Swept,reclaim:=false) {
    b:=sv.backing
    g:=&m.k.gate
    span:=&m.span
    sync.rw_mutex_lock(&g.lock)
    defer sync.rw_mutex_unlock(&g.lock)
    sync.mutex_lock(&sv.lock)
    late,lost:=g.late,g.lost
    g.late,g.lost,g.marking=nil,false,false
    proposals_expire(m.k,at._nsec)
    for &p in m.k.proposals {
        if _,e:=append(&late,p.revision);e!=nil {lost=true}
    }
    // A second workspace can move the same device's head while guests
    // are still joining the revision advertised on its watch connection.
    hosted:=make([dynamic]kai.Revision,context.temp_allocator)
    for &x in sv.slots {
        if m.k.parent==nil && x.open && x.watching && x.watch_team==team && x.live.repo==m.repo && x.live.revision!={} {
            if _,e:=append(&hosted,x.live.revision);e!=nil {lost=true}
        }
    }
    sync.mutex_unlock(&sv.lock)
    defer delete(late)
    kai.span_history(&m.k.s,span,late[:])
    for v in hosted {
        // An announcement alone cannot pin a missing or arbitrary object.
        if _,e:=kai.commit_get(&m.k.s,v,context.temp_allocator);e==.None {kai.span_history(&m.k.s,span,{v})}
    }
    // An object that does not read hides what is under it, and a root that
    // was not noted all it reaches: nothing is reclaimed.
    if lost || len(span.missing)>0 {
        swept.stores+=1
        swept.incomplete+=1
        swept_left(swept,.Unreadable)
        return
    }
    // The heads that end were marked by this sweep: what only they reached
    // goes at the next one, whether or not their end was written.
    if m.k.parent==nil {
        retired,_:=authority.heads_retire(b,m.repo,m.published,at._nsec-DEPARTED_DAYS*24*i64(time.Hour))
        swept.heads+=retired
    }
    options:=store.Sweep_Options{now=at,reclaim=reclaim || sv.options.sweep_reclaim,wait=true,whole=true,reserve=reserve_of(sv,&m.k.s)}
    since,ue:=authority.uploads_since(b,m.repo,at._nsec)
    if ue!=.None {return}
    if since!=0 {options.since=time.Time{_nsec=since}}
    // What was removed for good goes though an upload is under way or another
    // server wrote it a moment ago, but for the chunks a file that stays has too.
    dead:=make([dynamic]store.Hash,context.temp_allocator)
    options.dead=make(map[store.Hash]struct{},context.temp_allocator)
    scratch:=kai.scratch_make()
    for a in span.obliterated {
        if store.chunk_here(&m.k.s,a) {kai.object_chunks(&m.k.s,a,scratch,&options.dead,&dead)}
    }
    live:=make([dynamic]store.Hash,0,len(span.commits)+len(span.folders)+len(span.files),context.temp_allocator)
    append(&live,..span.commits[:])
    append(&live,..span.folders[:])
    append(&live,..span.files[:])
    before,_:=store.usage(&m.k.s)
    sweep_store(&m.k.s,live[:],options,swept)
    // What it held in the pool counts as its own, as its quota does.
    after,_:=store.usage(&m.k.s)
    swept.bytes+=max(0,before.lent-after.lent)
    swept.live+=after.lent
}

@(private)
swept_left :: proc(swept:^Swept,reason:store.Sweep_Incomplete) {
    if swept.reason==.None {swept.reason=reason}
}

// What s keeps of the disk for its sweeps (store.Sweep_Options.reserve): a
// server holds many small stores, and one no larger than the reserve compacts
// in what options.disk_reserve leaves free.
@(private)
reserve_of :: proc(sv:^Server,s:^store.Store) -> i64 {
    reserve:=sv.options.reserve>0?sv.options.reserve:store.RESERVE
    held,e:=store.usage(s)
    return e==.None && held.bytes>reserve?reserve:-1
}

@(private)
sweep_store :: proc(s:^store.Store,live:[]store.Hash,options:store.Sweep_Options,swept:^Swept) {
    result,e:=store.sweep(s,live,options)
    swept_left(swept,e!=.None?.Unreadable:result.incomplete_reason)
    if e!=.None || result.busy {return}
    swept.bytes+=result.bytes_freed
    swept.live+=result.bytes_live
    swept.compacted+=result.packs_compacted
    swept.stores+=1
    swept.incomplete+=int(result.incomplete)
}

// Sweeps the cache of a team with its gate exclusive: no key is set between
// the check that its output is whole and the write (Cache_Put) while keys are
// forgotten and what none names is reclaimed. What goes is what
// store.cache_expiring says, by --cache-ttl and --cache-quota: every
// key once the server hosts no cache.
@(private)
sweep_cache :: proc(sv:^Server,team:kai.Team_Id,o:^Team_Stores,k:^Kept,at:time.Time,swept:^Swept) {
    s:=&k.s
    _,limit:=owner_limits(sv,team)
    drop:=limit==0
    sync.rw_mutex_lock(&k.gate.lock)
    defer sync.rw_mutex_unlock(&k.gate.lock)
    refs,e:=store.cache_refs(s,{CACHE_NAMESPACE,SHADER_NAMESPACE})
    if e!=.None {return}
    n:=len(refs)
    if !drop {
        ttl:=sv.options.cache_ttl>0?sv.options.cache_ttl:store.CACHE_TTL
        n=store.cache_expiring(s,refs,at,{ttl=ttl,budget=u64(limit)})
    }
    swept.outputs+=cache_forget(sv,o,s,refs[:n])
    // Only a writable cache needs to protect uploads awaiting a key.
    since:=drop?at:time.time_add(at,-store.GRACE)
    sweep_store(s,nil,{now=at,reclaim=drop || sv.options.sweep_reclaim,since=since,
                       wait=true,whole=true,reserve=drop?-1:reserve_of(sv,s)},swept)
}

