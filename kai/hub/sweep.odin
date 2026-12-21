package hub

import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

SWEEP_SECONDS :: 3600       // between the sweeps a running server makes
DEPARTED_DAYS :: 30         // the heads of a device that left its org stay roots this long
UPLOAD_RENEW_SECONDS :: 600 // a connection that goes on sending says so in the Uploads this often

// What a sweep freed and ended, for whoever logs it.
Swept :: struct {
    bytes:i64,      // of the packs removed
    heads:int,      // of devices, ended
    outputs:int,    // of the caches, forgotten
    stores:int,     // swept to their end: one found busy is not
    incomplete:int, // of those, the ones where a ref reaches an object that is not whole: nothing was reclaimed there
}

// The gate of the refs of one store of the server. Whoever writes a ref of
// it (a head, a bookmark, a key of the cache) holds it shared from the check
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
    org:kai.Org_Id,
    repo:kai.Repo_Id,
    renewed:i64, // ns: when it last said so in the repository's Uploads; 0: it sends nothing
}

// The connections of one device that send to one repository.
@(private)
Sender :: struct {
    org:kai.Org_Id,
    repo:kai.Repo_Id,
    key:kai.Key,
}

// Notes in the Uploads of a repository that the caller's device sends it
// objects, before a Put of them is kept and with the gate held: a sweep
// keeps what the device sends from then on. False when the server could not
// write it. The cache has no Uploads: what is sent to it stays store.GRACE.
@(private)
upload_goes_on :: proc(se:^Caller,org:kai.Org_Id,repo:kai.Repo_Id) -> bool {
    if repo==kai.CACHE {return true}
    u:=&se.upload
    now:=time.now()._nsec
    same:=u.renewed!=0 && u.org==org && u.repo==repo
    if same && now-u.renewed<UPLOAD_RENEW_SECONDS*i64(time.Second) {return true}
    // The document keeps UPLOADS_MAX devices: one more sends beside them,
    // and what it sends stays as long as theirs.
    if e:=authority.upload_renew(se.sv.backing,org,repo,se.key,now);e!=.None && e!=.Too_Large {return false}
    if !same {
        upload_leave(se)
        senders(se.sv,{org,repo,se.key},1)
    }
    u^={org,repo,now}
    return true
}

// The connection sends nothing any more: true when no other connection of
// its device sends to that repository either.
@(private)
upload_leave :: proc(se:^Caller) -> (last:bool) {
    u:=se.upload
    if u.renewed==0 {return false}
    se.upload={}
    return senders(se.sv,{u.org,u.repo,se.key},-1)==0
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
ref_wrote :: proc(se:^Caller,k:^Kept,org:kai.Org_Id,repo:kai.Repo_Id,target:kai.Revision) {
    sv:=se.sv
    sync.mutex_lock(&sv.lock)
    if k.gate.marking {
        if _,e:=append(&k.gate.late,target);e!=nil {k.gate.lost=true}
    }
    sync.mutex_unlock(&sv.lock)
    upload_finish(se,org,repo)
}

@(private)
upload_finish :: proc(se:^Caller,org:kai.Org_Id,repo:kai.Repo_Id) {
    if se.upload.org==org && se.upload.repo==repo && upload_leave(se) {
        authority.upload_end(se.sv.backing,org,repo,se.key)
    }
}

// Reclaims what nothing names any more in the stores of every org on the
// server's disk, and never what a ref names or reaches by the time it ends,
// nor what an upload under way sent. In each repository an org lists: what
// no bookmark and no device's head of it reaches, and no upload its Uploads
// keep wrote; then the heads that ended (authority.heads_retire) are roots
// no more. What is left of a repository the org lists no more goes while the
// authority keeps a document or a store of it. In its cache, the outputs
// nobody asked for within --cache-ttl, and at its quota those asked for
// longest ago (sweep_cache). A chunk written within store.GRACE stays, unless
// the server's sweeps reclaim at once (Server_Options.sweep_reclaim); the
// pack the server still writes is sealed by the sweep, so its dead chunks go
// with the rest.
server_sweep :: proc(sv:^Server,now:=time.Time{}) -> (swept:Swept) {
    at:=now=={}?time.now():now
    sweep_online(sv,time.to_unix_seconds(at))
    orgs,_:=authority.orgs_list(sv.backing)
    for id in orgs {
        if sync.atomic_load(&sv.stopping) {return}
        o,e:=authority.org_read(sv.backing,id)
        if e!=.None {continue}
        plan,be:=billing_effective_plan(sv,&o,time.to_unix_seconds(at))
        if be!=.None {continue}
        if store_exists(sv,id,kai.CACHE) {
            if k,_:=store_take(sv,id,kai.CACHE);k!=nil {
                sweep_cache(sv,server_org(sv,id),k,at,&swept,plan==.Free)
                store_done(sv,k)
            }
        }
        sweep_repos(sv,id,at,&swept)
        // What it freed is measured again at the next Put.
        sync.mutex_lock(&sv.lock)
        if o:=sv.orgs[id];o!=nil {o.measured={}}
        sync.mutex_unlock(&sv.lock)
    }
    return
}

// Sweeps every repository of the org.
@(private)
sweep_repos :: proc(sv:^Server,id:kai.Org_Id,at:time.Time,swept:^Swept) {
    o,e:=authority.org_read(sv.backing,id)
    if e!=.None {return}
    for repo in repos_held(sv,id) {
        if _,listed:=authority.org_repo(&o,repo);!listed {repo_drop(sv,id,repo)}
    }
    for x in o.repos {
        if sync.atomic_load(&sv.stopping) {return}
        if !store_exists(sv,id,x.id) {continue}
        k,_:=store_take(sv,id,x.id)
        if k==nil {continue}
        sweep_repo(sv,k,id,x.id,at,swept)
        store_done(sv,k)
    }
}

// Sweeps one repository of org. reclaim: what no root reaches leaves the disk
// at once, whatever the server's sweeps do.
@(private)
sweep_repo :: proc(sv:^Server,k:^Kept,org:kai.Org_Id,repo:kai.Repo_Id,at:time.Time,swept:^Swept,reclaim:=false) {
    sync.mutex_lock(&k.gate.sweep_lock)
    defer sync.mutex_unlock(&k.gate.sweep_lock)
    sweep_repo_locked(sv,k,org,repo,at,swept,reclaim)
}

// Sweeps one repository of org with k.gate.sweep_lock already held.
@(private)
sweep_repo_locked :: proc(sv:^Server,k:^Kept,org:kai.Org_Id,repo:kai.Repo_Id,at:time.Time,swept:^Swept,reclaim:=false) {
    m:=Mark{k=k,repo=repo}
    if !sweep_mark(sv,&m,org) {return}
    sweep_reclaim(sv,&m,org,at,swept,reclaim)
}

// What a sweep marked of one repository.
@(private)
Mark :: struct {
    k:^Kept,
    repo:kai.Repo_Id,
    span:kai.Span,
    published:[dynamic]authority.Head, // heads its bookmarks reach
}

// Reads the roots of one repository with the gate exclusive and marks what
// they reach with the gate free: false when its refs do not read, and then
// nothing of it is swept.
@(private)
sweep_mark :: proc(sv:^Server,m:^Mark,org:kai.Org_Id) -> bool {
    g:=&m.k.gate
    sync.rw_mutex_lock(&g.lock)
    refs,e:=authority.refs_read(sv.backing,org,m.repo,{},true)
    gone:[]store.Hash
    if e==.None {gone,e=authority.refs_obliterated(&refs)}
    sync.mutex_lock(&sv.lock)
    g.marking=e==.None
    sync.mutex_unlock(&sv.lock)
    sync.rw_mutex_unlock(&g.lock)
    if e!=.None {return false}
    pause(sv,.Sweep_Roots)
    // The bookmarks first: a head they reach already is published.
    m.span=kai.span_make()
    m.span.obliterated=gone
    for x in refs.bookmarks {kai.span_history(&m.k.s,&m.span,{x.target})}
    m.published=make([dynamic]authority.Head,context.temp_allocator)
    for h in refs.heads {
        if kai.span_reached(&m.span,h.target) {append(&m.published,h)}
    }
    for h in refs.heads {kai.span_history(&m.k.s,&m.span,{h.target})}
    return true
}

// With the gate exclusive, walks the roots written since the mark and
// reclaims what the marks reached of one repository.
@(private)
sweep_reclaim :: proc(sv:^Server,m:^Mark,org:kai.Org_Id,at:time.Time,swept:^Swept,reclaim:=false) {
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
        if x.open && x.watching && x.watch_org==org && x.live.repo==m.repo && x.live.revision!={} {
            if _,e:=append(&hosted,x.live.revision);e!=nil {lost=true}
        }
    }
    sync.mutex_unlock(&sv.lock)
    defer delete(late)
    kai.span_history(&m.k.s,span,late[:])
    for v in hosted {
        // An announcement alone cannot pin a missing or arbitrary object.
        if _,e:=kai.change_get(&m.k.s,v,context.temp_allocator);e==.None {kai.span_history(&m.k.s,span,{v})}
    }
    // An object that does not read hides what is under it, and a root that
    // was not noted all it reaches: nothing is reclaimed.
    if lost || len(span.missing)>0 {
        swept.stores+=1
        swept.incomplete+=1
        return
    }
    // The heads that end were marked by this sweep: what only they reached
    // goes at the next one, whether or not their end was written.
    retired,_:=authority.heads_retire(b,org,m.repo,m.published[:],at._nsec-DEPARTED_DAYS*24*i64(time.Hour))
    swept.heads+=retired
    options:=store.Sweep_Options{now=at,reclaim=reclaim || sv.options.sweep_reclaim,wait=true,whole=true}
    since,ue:=authority.uploads_since(b,org,m.repo,at._nsec)
    if ue!=.None {return}
    if since!=0 {options.since=time.Time{_nsec=since}}
    live:=make([dynamic]store.Hash,0,len(span.changes)+len(span.folders)+len(span.files),context.temp_allocator)
    append(&live,..span.changes[:])
    append(&live,..span.folders[:])
    append(&live,..span.files[:])
    sweep_store(&m.k.s,live[:],options,swept)
}

@(private)
sweep_store :: proc(s:^store.Store,live:[]store.Hash,options:store.Sweep_Options,swept:^Swept) {
    result,e:=store.sweep(s,live,options)
    if e!=.None || result.busy {return}
    swept.bytes+=result.bytes
    swept.stores+=1
    swept.incomplete+=int(result.incomplete)
}

// Sweeps the cache of an org with its gate exclusive: no key is set between
// the check that its output is whole and the write (Cache_Put) while keys are
// forgotten and what none names is reclaimed. What goes is what
// store.cache_expiring says, by --cache-ttl and --pro-cache-quota; drop: every key.
@(private)
sweep_cache :: proc(sv:^Server,o:^Org_Stores,k:^Kept,at:time.Time,swept:^Swept,drop:bool) {
    s:=&k.s
    sync.rw_mutex_lock(&k.gate.lock)
    defer sync.rw_mutex_unlock(&k.gate.lock)
    refs,e:=store.cache_refs(s,{CACHE_NAMESPACE})
    if e!=.None {return}
    n:=len(refs)
    if !drop {
        ttl:=sv.options.cache_ttl>0?sv.options.cache_ttl:store.CACHE_TTL
        n=store.cache_expiring(s,refs,at,{ttl=ttl,budget=u64(sv.options.pro_cache_quota)})
    }
    swept.outputs+=cache_forget(sv,o,s,refs[:n])
    // Only a writable cache needs to protect uploads awaiting a key.
    since:=drop?at:time.time_add(at,-store.GRACE)
    sweep_store(s,nil,{now=at,reclaim=drop || sv.options.sweep_reclaim,since=since,
                       wait=true,whole=true},swept)
}

@(private)
sweep_online :: proc(sv:^Server,now:i64) {
    {
        sync.mutex_lock(&sv.release_lock)
        defer sync.mutex_unlock(&sv.release_lock)
        clear(&sv.staged)
        sv.release_used=-1
        staging_scan(sv,now-3600)
    }
    {
        a:=&sv.accounts
        sync.mutex_lock(&a.lock)
        defer sync.mutex_unlock(&a.lock)
        if a.db!=nil {
            sql_run(a.db,"DELETE FROM friend_invites WHERE expires_at<=?",now)
            sql_run(a.db,"DELETE FROM device_requests WHERE expires_at<=?",now)
        }
    }
    sync.mutex_lock(&sv.matches.lock)
    for &x in sv.matches.live {if x.expires<=now {x={}}}
    sync.mutex_unlock(&sv.matches.lock)
    b:=sv.backing
    names,e:=b.list(b.data,authority.MATCH_PREFIX,context.temp_allocator)
    if e!=.None {return}
    for name in names {
        id:kai.Match_Id
        if len(name)!=len(authority.MATCH_PREFIX)+32 ||
           !kai.hex_parse(name[len(authority.MATCH_PREFIX):],id[:]) {continue}
        m,v,err:=authority.match_read(b,id)
        if err==.None && i64(m.expires_at)<=now-3600 {
            b.put(b.data,name,nil,v)
        }
    }
}
