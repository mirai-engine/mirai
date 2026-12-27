package client

import "core:hash"
import "core:mem/virtual"
import "core:strings"
import "core:sync"
import "core:time"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// How long a watch waits for a server that went away, asking again meanwhile, before it ends.
WATCH_GRACE :: 24*time.Hour

// Tells what moves in the repository of l on its team's server as it moves,
// until cancel is set, which is no failure, or with once until the first change:
// the branches and the backups of other machines, read again on the same
// connection and kept as what the server said last, the locks, the team, its
// live sessions and who comes and goes. After an outage it tells reconnected
// and what moved meanwhile. The texts of a report last until told returns. It
// takes no lock of any workspace.
watch :: proc(t:^remote.Machine,l:remote.Link,once:bool,told:proc(user:rawptr,x:Watch_Report),user:rawptr=nil,cancel:^bool=nil,root:="") -> vcs.Error {
    outer:=context.temp_allocator
    scratch:virtual.Arena // it lasts, and the temp allocator holds what the caller gave it
    defer virtual.arena_destroy(&scratch)
    e:vcs.Error
    {
        context.temp_allocator=virtual.arena_allocator(&scratch)
        e=watch_run(t,l,once,told,user,cancel,root)
        if e!=.None {t.why=strings.clone(t.why,outer)}
    }
    if cancel!=nil && sync.atomic_load(cancel) {return .None}
    return e
}

@(private="file")
watch_run :: proc(t:^remote.Machine,l:remote.Link,once:bool,told:proc(user:rawptr,x:Watch_Report),user:rawptr,cancel:^bool,root:string) -> vcs.Error {
    se:remote.Session
    repo_connect(t,l,&se,cancel) or_return
    defer remote.session_close(&se)
    if e:=remote.watch_repo(&se,l.repo);e!=.None {return remote.machine_said(t,&se,e)}
    // What came first is what the first reading holds.
    stands:=Watched{list=make([dynamic]Watched_Ref)}
    defer watched_free(&stands)
    if refs,e:=refs_sync(t,&se,l);e==.None {watched_read(&stands,&refs) or_return} else {return e}
    last:=time.tick_now()
    if watch_backup(t,&se,l,root,told,user) && once {return .None}
    for {
        free_all(context.temp_allocator)
        event,e:=remote.event_wait(&se,remote.RECEIVE_SLICE,WATCH_GRACE)
        if e!=.None {return remote.machine_said(t,&se,e)}
        now:=time.now()._nsec/NS_PER_MS
        moved:=0
        // What moved while the server was away came as no event, whatever this one is of.
        if event.lost {
            told(user,{event="reconnected",at=now})
            moved=watch_refs(t,&se,l,&stands,told,user,now) or_return
        }
        #partial switch event.kind {
        case .Refs:
            if event.repo==l.repo && !event.lost {moved=watch_refs(t,&se,l,&stands,told,user,now) or_return}
        case .Team:
            remote.machine_repo_refresh(t,&se,l.repo)
            told(user,{event="team",at=now})
            moved+=1
        case .Sessions:
            if event.repo==l.repo {
                told(user,{event="sessions",at=now})
                moved+=1
            }
        case .Presence:
            o:=repo_naming(t,&se,l.repo,{event.from})
            told(user,{event="presence",name=member_text(&o,event.from),at=now})
            moved+=1
        }
        if event.lost || time.tick_since(last)>=time.Second {
            last=time.tick_now()
            if watch_backup(t,&se,l,root,told,user) {moved+=1}
        }
        if once && moved>0 {return .None}
    }
}

// A branch, or a commit a machine backed up, as a watch told it last.
@(private="file")
Watched_Ref :: struct {
    name:string, // of a branch; "" of a backup
    by:vcs.Key,  // of a backup
    target:vcs.Revision,
}

@(private="file")
Watched :: struct {
    list:[dynamic]Watched_Ref, // in the context's allocator, with its names
    locks:u64,
}

@(private="file")
watched_free :: proc(w:^Watched) {
    for x in w.list {delete(x.name)}
    delete(w.list)
}

@(private="file")
watched_read :: proc(w:^Watched,refs:^authority.Refs) -> vcs.Error {
    for x in w.list {delete(x.name)}
    clear(&w.list)
    for b in refs.branches {
        name:=clone(b.name,context.allocator) or_return
        if _,e:=append(&w.list,Watched_Ref{name=name,target=b.target});e!=nil {
            delete(name)
            return .Out_Of_Memory
        }
    }
    for h in refs.heads {
        if _,e:=append(&w.list,Watched_Ref{by=h.key,target=h.target});e!=nil {return .Out_Of_Memory}
    }
    w.locks=locks_digest(refs)
    return .None
}

// Reads the refs again and tells what is not as w has it: how much. One that
// finds the server gone tells nothing, and the next wait finds it again.
@(private="file")
watch_refs :: proc(t:^remote.Machine,se:^remote.Session,l:remote.Link,w:^Watched,told:proc(user:rawptr,x:Watch_Report),user:rawptr,now:i64) -> (moved:int,error:vcs.Error) {
    refs,e:=refs_sync(t,se,l)
    if e==.Unreachable {return 0,.None}
    if e!=.None {return 0,e}
    o:=repo_directory(t,l.repo)
    held :: proc(w:^Watched,x:Watched_Ref) -> bool {
        for y in w.list {if y==x {return true}}
        return false
    }
    for b in refs.branches {
        if held(w,{name=b.name,target=b.target}) {continue}
        x:=Watch_Report{event="branch",name=b.name,revision=revision_text(b.target),at=now}
        x.commit,_=move_commit(t.store,b.target)
        #reverse for m in refs.moves {
            if m.name==b.name && m.to==b.target {
                x.by=member_text(&o,m.by)
                break
            }
        }
        told(user,x)
        moved+=1
    }
    for y in w.list {
        if y.name=="" || authority.refs_branch(&refs,y.name)!={} {continue}
        told(user,{event="branch",name=y.name,at=now})
        moved+=1
    }
    for h in refs.heads {
        if h.key==t.identity.key || held(w,{by=h.key,target=h.target}) {continue}
        x:=Watch_Report{event="backup",name=member_text(&o,h.key),revision=revision_text(h.target),at=now}
        x.commit,_=move_commit(t.store,h.target)
        told(user,x)
        moved+=1
    }
    if locks_digest(&refs)!=w.locks {
        told(user,{event="locks",at=now})
        moved+=1
    }
    return moved,watched_read(w,&refs)
}

// Of the locks that stand: who set each, on what, for whom and when.
@(private="file")
locks_digest :: proc(refs:^authority.Refs) -> (digest:u64) {
    digest=u64(len(refs.locks))
    for &x in refs.locks {
        digest=hash.fnv64a(transmute([]u8)x.path,digest)
        kind:=[2]u8{u8(x.kind),u8(x.min_role)}
        digest=hash.fnv64a(kind[:],digest)
        at:=transmute([8]u8)x.at
        digest=hash.fnv64a(at[:],digest)
        for &k in x.holders {digest=hash.fnv64a(k[:],digest)}
    }
    return
}

@(private)
watch_backup :: proc(t:^remote.Machine,se:^remote.Session,l:remote.Link,root:string,told:proc(user:rawptr,x:Watch_Report),user:rawptr) -> (sent:bool) {
    if root=="" {return}
    why:=t.why
    defer t.why=why
    previous:vcs.Revision
    for _ in 0..<authority.HEADS_DEVICE_MAX {
        link,at,pending:=backup_pending(t.store,t,root)
        if !pending || link!=l || at==previous {break}
        previous=at
        if _,e:=backup_session(t.store,t,l,at,se);e!=.None {break}
        commit,_:=move_commit(t.store,at)
        told(user,{event="backed_up",commit=commit,revision=revision_text(at),at=time.now()._nsec/NS_PER_MS})
        sent=true
    }
    return
}
