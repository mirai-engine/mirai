package remote

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:sync"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// How history moves between a machine's store and a server's. A machine
// always holds every change and folder of what it pulled (so log, diff of
// names, merge bases and status never need the server) and the files of what
// it checked out; a file of another change comes when something reads it
// (fetch_files). A push sends what the server lacks, found without walking
// the tree once per level: the machine knows its own history, so it lists
// what is new against what the server's refs name, asks which of those
// objects the server lacks, then which of their chunks, and sends them.

@(private)
progress_start :: proc(l:^Session,total:int) {
    if l.progress==nil {return}
    sync.atomic_add(&l.progress.total,i64(total))
    // Read atomically by whoever shows it, from another thread.
    sync.atomic_compare_exchange_strong(&l.progress.began._nsec,0,time.tick_now()._nsec)
}

// Which of addresses the server lacks in the store of a repository of org, or
// of its cache (kai.CACHE), in their order, in the temp allocator. l.room is
// then what the org's quota leaves to write there.
missing :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,addresses:[]store.Hash) -> (lacking:[]store.Hash,error:kai.Error) {
    out:=make([dynamic]store.Hash,context.temp_allocator)
    for at:=0;at<len(addresses);at+=kai.WANT_MAX {
        asked:=addresses[at:min(len(addresses),at+kai.WANT_MAX)]
        w:=body_make(org)
        kai.write_value(&w,repo)
        kai.addresses_write(&w,asked)
        answer:=send(l,.Missing,&w) or_return
        r:=kai.Reader{data=answer}
        l.room=u64(kai.read_value(&r,u64le))
        part:=kai.addresses_read(&r)
        if r.short || r.at!=len(r.data) || len(part)>len(asked) {return nil,session_fail(l,.Corrupt)}
        append(&out,..part)
    }
    return out[:],.None
}

// Sends the chunks at addresses of s to the store of a repository of org, or
// of its cache (kai.CACHE), in order, and waits until the server kept them
// durably.
put :: proc(l:^Session,s:^store.Store,org:kai.Org_Id,repo:kai.Repo_Id,addresses:[]store.Hash) -> kai.Error {
    if l.c==nil {return .Unreachable}
    progress_start(l,len(addresses))
    l.next+=1
    prefix:struct #packed {id:u32le,org:kai.Org_Id,repo:kai.Repo_Id}
    prefix={u32le(l.next),org,repo}
    out:=kai.chunk_out_make(l.c,.Put,mem.ptr_to_bytes(&prefix),l.allocator) or_return
    defer kai.chunk_out_destroy(&out,l.allocator)
    for a in addresses {
        before:=out.bytes
        if e:=kai.chunk_out_add(&out,s,a);e!=.None {return e==.Unreachable?session_fail(l,e):e}
        if l.progress!=nil {
            sync.atomic_add(&l.progress.chunks,1)
            sync.atomic_add(&l.progress.bytes,out.bytes-before)
        }
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return session_fail(l,.Unreachable)}
    }
    if e:=kai.chunk_out_flush(&out);e!=.None {return session_fail(l,e)}
    w:=body_make(org)
    kai.write_value(&w,repo)
    _,e:=send(l,.Put_End,&w)
    return e
}

// Sends what target reaches of a repository that the server lacks. known:
// what the server's refs name, as last read. deep: trust nothing the server
// seems to hold and ask for every chunk, as after a head it refused for
// missing objects (a push another machine left midway).
push :: proc(l:^Session,s:^store.Store,org:kai.Org_Id,repo:kai.Repo_Id,target:kai.Revision,known:[]kai.Revision,deep:=false) -> kai.Error {
    span:=kai.span_make()
    kai.span_skip(s,&span,known)
    kai.span_history(s,&span,{target})
    if len(span.missing)>0 {return .Missing}
    // A file before the folders that name it, a folder before its parents, a
    // change after its tree and its parents: what is whole there stays whole.
    roots:=make([dynamic]store.Hash,0,len(span.files)+len(span.folders)+len(span.changes),context.temp_allocator)
    append(&roots,..span.files[:])
    #reverse for a in span.folders {append(&roots,a)}
    #reverse for a in span.changes {append(&roots,a)}
    lacking:=roots[:]
    if !deep {lacking=missing(l,org,repo,roots[:]) or_return}
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    listed:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
    for a in lacking {
        // A file this machine never fetched and the server lacks cannot go from here.
        kai.object_chunks(s,a,l.raw,&listed,&chunks) or_return
    }
    send_chunks:=missing(l,org,repo,chunks[:]) or_return
    if len(send_chunks)==0 {return .None}
    // What the org's quota has no room for is refused here, before a byte of
    // it goes; the server refuses it again if it came all the same.
    needs:u64
    for a in send_chunks {
        stored,_:=store.chunk_stored(s,a)
        needs+=u64(stored)
    }
    if needs>l.room {
        l.refusal=.Full
        l.why=fmt.bprintf(l.why_bytes[:],"this takes %d bytes and the org has %d left on the server: ask who runs it for more, or remove repositories",needs,l.room)
        return .No_Space
    }
    return put(l,s,org,repo,send_chunks)
}

// Pushes target and moves this device's head of the repository to it.
push_head :: proc(l:^Session,s:^store.Store,org:kai.Org_Id,repo:kai.Repo_Id,target:kai.Revision,known:[]kai.Revision) -> kai.Error {
    for deep in ([2]bool{false,true}) {
        push(l,s,org,repo,target,known,deep) or_return
        m:=head_set(l,org,repo,target) or_return
        if m.lacking==0 {return .None}
    }
    return .Missing
}

// Brings every change and folder want reaches that no have does into s: the
// history of a repository without its files.
pull_graph :: proc(l:^Session,s:^store.Store,org:kai.Org_Id,repo:kai.Repo_Id,want:kai.Revision,have:[]kai.Revision) -> kai.Error {
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,want)
    kai.addresses_write(&w,have[:min(len(have),kai.WANT_MAX)])
    if w.failed {return .Out_Of_Memory}
    id:=ask(l,.Graph,w.data[:]) or_return
    _,e:=answer_wait(l,id,{s=s})
    if ce:=store.commit(s);ce!=.None && e==.None {return kai.store_error(ce)}
    return e
}

// Brings the chunks at addresses of a repository of org, or of its cache
// (kai.CACHE), into s; lacking: those the server does not hold, in order.
get :: proc(l:^Session,s:^store.Store,org:kai.Org_Id,repo:kai.Repo_Id,addresses:[]store.Hash,lacking:^[dynamic]store.Hash) -> (error:kai.Error) {
    g:=Gets{l=l,s=s,org=org,repo=repo}
    defer if error!=.None {gets_drain(&g)}
    at:=0
    for at<len(addresses) || g.count>0 {
        for at<len(addresses) && g.count<GET_WINDOW {
            n:=min(len(addresses)-at,kai.WANT_MAX)
            gets_send(&g,addresses[at:][:n]) or_return
            at+=n
        }
        _=gets_wait(&g,lacking) or_return
    }
    return .None
}

GET_WINDOW :: 4 // Get requests one connection keeps in flight: a link's round trip is waited once for each GET_WINDOW of them, not for each

// The Gets one session keeps in flight, which the other end answers one at a
// time in the order they went: each answer's Chunks, Lack and Ok carry its
// id, and a batch is the caller's until it is given back.
@(private)
Gets :: struct {
    l:^Session,
    s:^store.Store,
    org:kai.Org_Id,
    repo:kai.Repo_Id,
    ids:[GET_WINDOW]u32,
    batches:[GET_WINDOW][]store.Hash,
    first,count:int,
}

// Asks for the chunks at batch, at most kai.WANT_MAX of them, with fewer than
// GET_WINDOW in flight.
@(private)
gets_send :: proc(g:^Gets,batch:[]store.Hash) -> kai.Error {
    w:=body_make(g.org)
    kai.write_value(&w,g.repo)
    kai.addresses_write(&w,batch)
    if w.failed {return .Out_Of_Memory}
    id:=ask(g.l,.Get,w.data[:]) or_return
    at:=(g.first+g.count)%GET_WINDOW
    g.ids[at],g.batches[at]=id,batch
    g.count+=1
    return .None
}

// The batch asked first of those in flight, no longer waited for.
@(private)
gets_pop :: proc(g:^Gets) -> (batch:[]store.Hash,id:u32) {
    batch,id=g.batches[g.first],g.ids[g.first]
    g.first=(g.first+1)%GET_WINDOW
    g.count-=1
    return
}

// Waits for the answer to the batch asked first: its chunks into g.s, those
// the other end lacks appended to lacking.
@(private)
gets_wait :: proc(g:^Gets,lacking:^[dynamic]store.Hash) -> (batch:[]store.Hash,error:kai.Error) {
    id:u32
    batch,id=gets_pop(g)
    _,error=answer_wait(g.l,id,{g.s,lacking,len(batch)})
    return
}

// Takes the answers to what is still in flight after a call failed, so a
// refusal leaves the connection to the next call, which reads its own
// answers; what the first refusal said stays the session's.
@(private)
gets_drain :: proc(g:^Gets) {
    refusal,said:=g.l.refusal,g.l.why
    why:[len(Session{}.why_bytes)]u8
    n:=copy(why[:],said)
    for g.count>0 {
        dropped:=make([dynamic]store.Hash,context.temp_allocator)
        // A connection that ended answers nothing more.
        if _,e:=gets_wait(g,&dropped);e!=.None && g.l.refusal==.None {
            g.count=0
            break
        }
    }
    g.l.refusal=refusal
    g.l.why=said==""?"":string(g.l.why_bytes[:copy(g.l.why_bytes[:],why[:n])])
}

// Brings the objects at roots of a repository of org, or of its cache
// (kai.CACHE), whole into s, going down each level by level and asking only
// the chunks s lacks: an edited file costs what changed of it. Missing when
// the server lacks a chunk of them. from, when given, is the revision of the
// repository the objects are files of: members that hold it bring part.
fetch_objects :: proc(l:^Session,s:^store.Store,org:kai.Org_Id,repo:kai.Repo_Id,roots:[]store.Hash,from:kai.Revision={}) -> kai.Error {
    lacking:=make([dynamic]store.Hash,context.temp_allocator)
    nodes:=make([dynamic]store.Hash,context.temp_allocator)
    next:=make([dynamic]store.Hash,context.temp_allocator)
    leaves:=make([dynamic]store.Hash,context.temp_allocator)
    want:=make([dynamic]store.Hash,context.temp_allocator)
    seen:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
    for a in roots {
        if a in seen {continue}
        seen[a]={}
        append(&nodes,a)
    }
    defer store.commit(s)
    for depth:=0;len(nodes)>0;depth+=1 {
        if depth>store.NODE_LEVEL_MAX+1 {return .Corrupt}
        clear(&want)
        for a in nodes {
            if !store.chunk_here(s,a) {append(&want,a)}
        }
        progress_start(l,len(want))
        get(l,s,org,repo,want[:],&lacking) or_return
        if len(lacking)>0 {return .Missing}
        clear(&next)
        for a in nodes {
            bytes,e:=store.chunk_read(s,a,l.raw)
            if e!=.None {return kai.store_error(e)}
            before:=len(next)
            kai.node_lacking(s,bytes,&next,&leaves) or_return
            // What two objects share is asked once.
            for k:=before;k<len(next); {
                if next[k] in seen {
                    unordered_remove(&next,k)
                    continue
                }
                seen[next[k]]={}
                k+=1
            }
        }
        nodes,next=next,nodes
    }
    slice.sort_by(leaves[:],proc(a,b:store.Hash) -> bool {
        a,b:=a,b
        return mem.compare(a[:],b[:])<0
    })
    unique:=slice.unique(leaves[:])
    progress_start(l,len(unique))
    get_shared(l,s,org,repo,unique,&lacking,from) or_return
    if len(lacking)>0 {return .Missing}
    return .None
}

// Brings the files of the tree of revision, of a repository of org, that s
// lacks: what a checkout of it, a merge with it or a diff of its contents
// reads; the members of the org that hold its files bring part of them. held:
// revisions whose files are here already, whose trees are not looked at again;
// only: the paths of a partial workspace (kai.only_holds), whose files alone come.
fetch_files :: proc(l:^Session,s:^store.Store,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision,held:[]kai.Revision={},only:[]string={}) -> kai.Error {
    // What an admin removed for good no server has: a checkout leaves it out.
    lacking:=files_lacking(s,revision,held,only,obliterated(s,org,repo)) or_return
    if len(lacking)==0 {return .None}
    return fetch_objects(l,s,org,repo,lacking,revision)
}

// The files removed for good from a repository of org, as its server said
// last (authority.Refs.obliterated), sorted, in the temp allocator.
obliterated :: proc(s:^store.Store,org:kai.Org_Id,repo:kai.Repo_Id) -> []store.Hash {
    _,doc,e:=kai.told_get(s,refs_name(org,repo))
    if e!=.None {return nil}
    refs,re:=authority.refs_of_bytes(doc)
    if re!=.None {return nil}
    gone,_:=authority.refs_obliterated(&refs)
    return gone
}

// Those files as a sweep of the machine's store leaves them out
// (kai.store_live): what the workspaces of the repository and what its server
// said of it reach of them, in the temp allocator.
team_tombstones :: proc(t:^Team,org:kai.Org_Id,repo:kai.Repo_Id) -> kai.Tombstones {
    locals:=make([dynamic]kai.Repo_Id,context.temp_allocator)
    for l in team_links(t) {
        if l.org==org && l.repo==repo {append(&locals,l.local)}
    }
    return {locals[:],refs_name(org,repo),obliterated(t.store,org,repo)}
}

// The files of revision's tree that are not whole in s, but those of gone
// (sorted), removed for good, in the temp allocator: none when a checkout of
// it reads nothing from a server.
files_lacking :: proc(s:^store.Store,revision:kai.Revision,held:[]kai.Revision={},only:[]string={},gone:[]store.Hash={}) -> (lacking:[]store.Hash,error:kai.Error) {
    // One read of the root for the pass, not one per file it misses.
    index:=store.read_index(s)
    s:=&index
    span:=kai.span_make()
    span.obliterated=gone
    if len(only)==0 {
        for h in held {
            skip:=kai.span_make()
            // A held tree with a hole vouches for nothing.
            if kai.span_checkout(s,&skip,h)!=.None || len(skip.missing)>0 {continue}
            for item in skip.seen {span.seen[item]={}}
        }
        kai.span_checkout(s,&span,revision) or_return
    } else {
        kai.span_paths(s,&span,revision,only) or_return
    }
    if len(span.missing)>0 {return nil,.Missing}
    out:=make([dynamic]store.Hash,context.temp_allocator)
    scratch:=kai.scratch_make()
    for a in span.files {
        if !kai.object_whole(s,a,scratch) {append(&out,a)}
    }
    return out[:],.None
}
