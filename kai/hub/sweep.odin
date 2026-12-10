package hub

import "core:slice"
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
    lock:sync.RW_Mutex,
    marking:bool,               // a sweep read the roots and has not reclaimed; written with lock exclusive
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
    if se.upload.org==org && se.upload.repo==repo && upload_leave(se) {authority.upload_end(sv.backing,org,repo,se.key)}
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
    orgs,_:=authority.orgs_list(sv.backing)
    for id in orgs {
        if sync.atomic_load(&sv.stopping) {return}
        sweep_repos(sv,id,at,&swept)
        if store_exists(sv,id,kai.CACHE) {
            if k,_:=store_take(sv,id,kai.CACHE);k!=nil {
                sweep_cache(sv,server_org(sv,id),k,at,&swept)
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

// Marks every repository of the org before any reclaims: a mount pins a
// revision of another repository of the org, which that repository's sweep
// walks as a root, and what that revision mounts in turn, until no pin is
// new. A client moves the ref of a mounted repository before the ref of the
// one that mounts it, so what a root written meanwhile pins is reached by a
// root of the mounted one by then. only, when not zero, reclaims that
// repository alone (with reclaim) while still keeping what other repositories
// of the org mount of it.
@(private)
sweep_repos :: proc(sv:^Server,id:kai.Org_Id,at:time.Time,swept:^Swept,reclaim:=false,only:=kai.Repo_Id{}) {
    o,e:=authority.org_read(sv.backing,id)
    if e!=.None {return}
    if only=={} {
        for repo in repos_held(sv,id) {
            if _,listed:=authority.org_repo(&o,repo);!listed {repo_drop(sv,id,repo)}
        }
    }
    marks:=make([dynamic]Mark,context.temp_allocator)
    defer for &m in marks {store_done(sv,m.k)}
    for x in o.repos {
        if sync.atomic_load(&sv.stopping) {return}
        if !store_exists(sv,id,x.id) {continue}
        k,_:=store_take(sv,id,x.id)
        if k==nil {continue}
        m:=Mark{k=k,repo=x.id}
        if !sweep_mark(sv,&m,id,only=={} || x.id==only) {
            store_done(sv,k)
            continue
        }
        append(&marks,m)
    }
    for given:=true;given; {
        given=false
        for &n in marks {
            pins:=n.span.mounts[n.given:]
            n.given=len(n.span.mounts)
            for pin in pins {
                for &m in marks {
                    if m.repo!=pin.repo {continue}
                    kai.span_history(&m.k.s,&m.span,{pin.revision})
                    given=true
                }
            }
        }
    }
    for &m in marks {
        if only!={} && m.repo!=only {continue}
        if sync.atomic_load(&sv.stopping) {return}
        sweep_reclaim(sv,&m,id,at,swept,reclaim)
    }
}

// Sweeps one repository of org, keeping what other repositories of org mount
// of it. reclaim: what no root reaches leaves the disk at once, whatever the
// server's sweeps do.
@(private)
sweep_repo :: proc(sv:^Server,k:^Kept,org:kai.Org_Id,repo:kai.Repo_Id,at:time.Time,swept:^Swept,reclaim:=false) {
    _ = k
    sweep_repos(sv,org,at,swept,reclaim,repo)
}

// What a sweep marked of one repository.
@(private)
Mark :: struct {
    k:^Kept,
    repo:kai.Repo_Id,
    span:kai.Span,
    published:[dynamic]authority.Head, // heads its bookmarks reach
    given:int,                         // of span.mounts, those walked as roots of their repositories
}

// Reads the roots of one repository with the gate exclusive and marks what
// they reach with the gate free: false when its refs do not read, and then
// nothing of it is swept. mark_gate: true for a repository this sweep will
// reclaim, false when it is walked for its mount pins alone.
@(private)
sweep_mark :: proc(sv:^Server,m:^Mark,org:kai.Org_Id,mark_gate:=true) -> bool {
    g:=&m.k.gate
    sync.rw_mutex_lock(&g.lock)
    refs,e:=authority.refs_read(sv.backing,org,m.repo,{},true)
    gone:[]store.Hash
    if e==.None {gone,e=authority.refs_obliterated(&refs)}
    if mark_gate {g.marking=e==.None}
    sync.rw_mutex_unlock(&g.lock)
    if e!=.None {return false}
    if mark_gate {pause(sv,.Sweep_Roots)}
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
    sync.mutex_unlock(&sv.lock)
    defer delete(late)
    kai.span_history(&m.k.s,span,late[:])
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

// Whether a bookmark of another repository the org lists mounts repo where
// it stands now.
@(private)
repo_mounted :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id) -> (mounted:bool) {
    o,e:=authority.org_read(sv.backing,org)
    if e!=.None {return false}
    for x in o.repos {
        if x.id==repo || !store_exists(sv,org,x.id) {continue}
        refs,re:=authority.refs_read(sv.backing,org,x.id,{},true)
        if re!=.None {continue}
        k,_:=store_take(sv,org,x.id)
        if k==nil {continue}
        span:=kai.span_make()
        for b in refs.bookmarks {kai.span_checkout(&k.s,&span,b.target)}
        store_done(sv,k)
        for pin in span.mounts {
            if pin.repo==repo {return true}
        }
    }
    return false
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
// forgotten and what none names is reclaimed. A key whose ref is older than
// --cache-ttl goes; at --cache-quota, the oldest go until the outputs of the
// rest are CACHE_LOW percent of it.
@(private)
sweep_cache :: proc(sv:^Server,o:^Org_Stores,k:^Kept,at:time.Time,swept:^Swept) {
    s:=&k.s
    sync.rw_mutex_lock(&k.gate.lock)
    defer sync.rw_mutex_unlock(&k.gate.lock)
    refs,e:=store.ref_list(s,CACHE_NAMESPACE,context.temp_allocator)
    if e!=.None {return}
    slice.sort_by(refs,proc(a,b:store.Ref) -> bool {return a.time<b.time})
    ttl:=sv.options.cache_ttl>0?sv.options.cache_ttl:CACHE_TTL_DAYS*24*time.Hour
    cut:=at._nsec-i64(ttl)
    // At the quota, what the outputs read as says what stays: the packs keep
    // what was forgotten until a sweep rewrites them.
    keep:=max(u64)
    sizes:=make([]u64,len(refs),context.temp_allocator)
    if sv.options.cache_quota>0 {
        if usage,ue:=store.usage(s);ue==.None && usage.bytes>=sv.options.cache_quota {
            total:u64
            for x,i in refs {
                if object,oe:=store.object_open(s,x.hash);oe==.None {
                    sizes[i]=store.object_size(&object)
                    store.object_close(&object)
                }
                total+=sizes[i]
            }
            if total>=u64(sv.options.cache_quota) {keep=u64(sv.options.cache_quota)*CACHE_LOW/100}
        }
    }
    left:u64
    for size in sizes {left+=size}
    n:=0
    for x,i in refs {
        if x.time>=cut && left<=keep {break}
        left-=sizes[i]
        n+=1
    }
    swept.outputs+=cache_forget(sv,o,s,refs[:n])
    // An output on its way to its key has no Uploads to keep it: it stays
    // store.GRACE, also when the sweep reclaims at once.
    sweep_store(s,nil,{now=at,reclaim=sv.options.sweep_reclaim,since=time.time_add(at,-store.GRACE),wait=true,whole=true},swept)
}
