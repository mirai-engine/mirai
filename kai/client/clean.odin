package client

import "core:mem"
import "core:slice"
import "core:time"
import "mirai:kai/remote"
import "mirai:store"
import vcs "mirai:kai"

// What of the machine's store can be brought again is a cache: the files of
// the published versions no workspace stands on, and of the one a partial
// workspace stands on those its list leaves out. A clean keeps it under a
// bound, the versions least lately published first, and nothing else: only a
// file that main or a protected branch of a team's repository reaches, which
// no publish takes away, and that its server says now that it holds. Commits
// and folders stay, so the log, a status and a merge need no server; a
// restore or a switch brings the files again (files_ensure).

CACHE_MAX :: i64(10)<<30 // bytes of those files a clean leaves unless it is told

Cleaned :: struct {
    swept:store.Sweep_Result,
    evicted:int,         // files given up: one that came within store.GRACE stays for a later clean
    evicted_bytes:i64,   // as files hold them
    kept_bytes:i64,      // of the files it could bring again and left
    unasked:int,         // repositories over the bound whose server did not answer: theirs stay
}

// Prunes the operation log of every repository of s, gives up the fetched files
// past cache_max bytes and sweeps the store, as at now (ns).
clean :: proc(s:^store.Store,t:^remote.Machine,now:i64,cache:=store.MACHINE_CACHE,cache_max:=CACHE_MAX) -> (cleaned:Cleaned,error:vcs.Error) {
    vcs.store_prune(s,now) or_return
    // A store under the bound whole holds no more than it of anything.
    gone:[]vcs.Tombstones
    sizes:map[store.Hash]i64
    if usage,e:=store.usage(s);e==.None && usage.bytes>cache_max {gone,sizes=cache_over(s,t,cache_max,&cleaned) or_return}
    live:=make([dynamic]store.Hash,context.temp_allocator)
    vcs.store_live(s,&live,gone) or_return
    e:store.Error
    cleaned.swept,e=store.machine_sweep(s,live[:],now=time.unix(0,now),reclaim=len(gone)>0,cache=cache)
    for address,size in sizes {
        if o,oe:=store.object_open(s,address);oe==.None {
            store.object_close(&o)
            continue
        }
        cleaned.evicted+=1
        cleaned.evicted_bytes+=size
        cleaned.kept_bytes-=size
    }
    return cleaned,vcs.store_error(e)
}

@(private="file")
Fetched :: struct {
    address:store.Hash,
    size:i64,
    at:i64,     // ns: when the newest published commit that holds it was written
    repo:int,   // of the groups
}

// The files to give up so that those the servers hold too are cache_max bytes
// at most, by repository, and the size of each, in the temp allocator.
@(private="file")
cache_over :: proc(s:^store.Store,t:^remote.Machine,cache_max:i64,cleaned:^Cleaned) -> (gone:[]vcs.Tombstones,sizes:map[store.Hash]i64,error:vcs.Error) {
    groups:=make([dynamic]vcs.Tombstones,context.temp_allocator)
    files:=make([dynamic]Fetched,context.temp_allocator)
    done:=make([dynamic]remote.Link,context.temp_allocator)
    next: for l in remote.machine_links(t) {
        for x in done {if x.team==l.team && x.repo==l.repo {continue next}}
        append(&done,l)
        group:=remote.machine_tombstones(t,l.team,l.repo)
        group.objects=nil
        first:=len(files)
        if !fetched_files(s,t,l,group.locals,len(groups),&files) {
            resize(&files,first)
            cleaned.unasked+=1
            continue
        }
        append(&groups,group)
    }
    total:=i64(0)
    for f in files {total+=f.size}
    cleaned.kept_bytes=total
    slice.stable_sort_by(files[:],proc(a,b:Fetched) -> bool {return a.at<b.at})
    lists:=make([][dynamic]store.Hash,len(groups),context.temp_allocator)
    for &list in lists {list=make([dynamic]store.Hash,context.temp_allocator)}
    sizes=make(map[store.Hash]i64,allocator=context.temp_allocator)
    for f in files {
        if total<=cache_max {break}
        if _,e:=append(&lists[f.repo],f.address);e!=nil {return nil,nil,.Out_Of_Memory}
        sizes[f.address]=f.size
        total-=f.size
    }
    #reverse for &list,i in lists {
        if len(list)==0 {
            ordered_remove(&groups,i)
            continue
        }
        slice.sort_by(list[:],proc(a,b:store.Hash) -> bool {
            a,b:=a,b
            return mem.compare(a[:],b[:])<0
        })
        groups[i].objects=list[:]
    }
    return groups[:],sizes,.None
}

// Appends the files of the repository of l this store can bring again: those
// main and its protected branches reach and its server holds, as it says now,
// but for those the working copies here write (span_workspace), of what they
// hold and of what they stand on. False
// when the server does not say.
@(private="file")
fetched_files :: proc(s:^store.Store,t:^remote.Machine,l:remote.Link,locals:[]vcs.Repo_Id,group:int,out:^[dynamic]Fetched) -> bool {
    se:remote.Session
    if team_connect(t,l.team,&se)!=.None {return false}
    defer remote.session_close(&se)
    refs,e:=remote.machine_refs_sync(t,&se,l.team,l.repo)
    if e!=.None {return false}
    lasting:=make([dynamic]vcs.Revision,context.temp_allocator)
    for b in refs.branches {
        if b.name==vcs.BRANCH_DEFAULT || b.protected {append(&lasting,b.target)}
    }
    span:=vcs.span_make()
    for local in locals {
        _,views,ve:=vcs.repo_newest(s,local)
        if ve!=.None {return false}
        for v in views {
            for w in v.workspaces {
                c:=vcs.commit_get(s,w.revision,context.temp_allocator) or_continue
                _=vcs.span_workspace(s,&span,local,w.id,w.revision)
                for parent in c.parents {_=vcs.span_workspace(s,&span,local,w.id,parent)}
            }
        }
    }
    held:=len(span.files)
    g:vcs.Graph_Index
    vcs.graph_init(&g,context.temp_allocator)
    if vcs.graph_extend(&g,s,lasting[:])!=.None {return false}
    // A commit is indexed after its parents: from the last one back, a file is
    // met first in the newest commit that holds it.
    first:=len(out)
    met:=held
    #reverse for revision in g.revisions {
        c:=vcs.commit_get(s,revision,context.temp_allocator) or_continue
        if vcs.span_checkout(s,&span,revision)!=.None {continue}
        for address in span.files[met:] {
            o,oe:=store.object_open(s,address)
            if oe!=.None {continue} // it is not here
            size:=i64(store.object_size(&o))
            store.object_close(&o)
            if _,ae:=append(out,Fetched{address,size,c.written,group});ae!=nil {return false}
        }
        met=len(span.files)
    }
    asked:=make([]store.Hash,len(out)-first,context.temp_allocator)
    for f,i in out[first:] {asked[i]=f.address}
    lacking,me:=remote.missing(&se,l.team,l.repo,asked)
    if me!=.None {return false}
    // They come in the order asked.
    kept:=first
    at:=0
    for f in out[first:] {
        if at<len(lacking) && lacking[at]==f.address {
            at+=1
            continue
        }
        out[kept]=f
        kept+=1
    }
    resize(out,kept)
    return true
}
