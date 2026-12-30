package remote

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:sync"
import "core:time"
import "kai:kai"
import "kai:kai/authority"
import "kai:store"

// How history moves between a machine's store and a server's. A machine
// always holds every commit and folder of what it pulled (so log, diff of
// names, merge bases and status never need the server) and the files of what
// it checked out; a file of another commit comes when something reads it
// (fetch_files). A push sends what the server lacks, found without walking
// the tree once per level: the machine knows its own history, so it lists
// what is new against what the server's refs name, asks which of those
// objects the server lacks, then which of their chunks, and sends them.

progress_start :: proc(l:^Session,total:int) {
    if l.progress==nil {return}
    sync.atomic_add(&l.progress.total,i64(total))
    // Read atomically by whoever shows it, from another thread.
    sync.atomic_compare_exchange_strong(&l.progress.began._nsec,0,time.tick_now()._nsec)
}

MISSING_WINDOW :: 4 // Missing requests in flight: with their answers, half of what a socket holds

// Which of addresses the server lacks in the store of a repository, or
// of its cache (kai.CACHE), in their order, in the temp allocator. l.room is
// then what the owner's quota and the server's disk leave to write there.
missing :: proc(l:^Session,repo:kai.Repo_Id,addresses:[]store.Hash,cache:=kai.Team_Id{},private_store:=false) -> (lacking:[]store.Hash,error:kai.Error) {
    // Each answer is of its own part of the addresses; put together, in order, at the end.
    parts,me:=make([][]store.Hash,(len(addresses)+kai.WANT_MAX-1)/kai.WANT_MAX,context.temp_allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    flights:[MISSING_WINDOW]Flight
    of:[MISSING_WINDOW]int
    next,flying,total:=0,0,0
    l.room=max(u64)
    for next<len(parts) || flying>0 {
        for &f,k in flights {
            if f.id!=0 || next>=len(parts) || error!=.None {continue}
            w:=store_body(repo,cache)
            kai.addresses_write(&w,addresses[next*kai.WANT_MAX:][:min(kai.WANT_MAX,len(addresses)-next*kai.WANT_MAX)])
            if w.failed {return nil,session_fail(l,.Out_Of_Memory)}
            f={id=ask(l,private_store?.Private_Missing:.Missing,w.data[:]) or_return}
            of[k]=next
            next+=1
            flying+=1
        }
        // After a refusal the answers in flight are still read, so the next call reads its own.
        if flying==0 {break}
        at,answer,e:=answer_any(l,flights[:])
        if at<0 {return nil,e}
        flying-=1
        if e!=.None {
            if error==.None {error=e}
            continue
        }
        r:=kai.Reader{data=answer}
        l.room=min(l.room,u64(kai.read_value(&r,u64le)))
        part:=kai.addresses_read(&r)
        if r.short || r.at!=len(r.data) || len(part)>min(kai.WANT_MAX,len(addresses)-of[at]*kai.WANT_MAX) {
            return nil,session_fail(l,.Corrupt)
        }
        if parts[of[at]],me=slice.clone(part,context.temp_allocator);me!=nil {return nil,session_fail(l,.Out_Of_Memory)}
        total+=len(part)
    }
    if error!=.None {return nil,error}
    out,oe:=make([dynamic]store.Hash,0,total,context.temp_allocator)
    if oe!=nil {return nil,.Out_Of_Memory}
    for part in parts {append(&out,..part)}
    return out[:],.None
}

// Sends the chunks at addresses of s to the store of a repository, or
// of its cache (kai.CACHE), in order, and waits until the server kept them
// durably.
put :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,addresses:[]store.Hash,cache:=kai.Team_Id{},private_store:=false) -> kai.Error {
    p:=put_begin(l,repo,cache,private_store) or_return
    defer kai.chunk_out_destroy(&p.out,l.allocator)
    progress_start(l,len(addresses))
    put_add(&p,s,addresses) or_return
    return put_end(&p)
}

// An upload one connection sends: its Puts go without waiting, and one Put_End
// has the server's word that all of them are kept.
@(private)
Putting :: struct {
    l:^Session,
    out:kai.Chunk_Out,
    private_store:bool,
    prefix:struct #packed {id:u32le,repo:kai.Repo_Id,cache:kai.Team_Id},
}

@(private)
put_begin :: proc(l:^Session,repo:kai.Repo_Id,cache:=kai.Team_Id{},private_store:=false) -> (p:Putting,error:kai.Error) {
    if l.c==nil {return {},.Unreachable}
    l.next+=1
    p={l=l,private_store=private_store,prefix={u32le(l.next),repo,cache}}
    p.out=kai.chunk_out_make(l.c,private_store?.Private_Put:.Put,nil,l.allocator) or_return
    return p,.None
}

@(private)
put_add :: proc(p:^Putting,s:^store.Store,addresses:[]store.Hash) -> kai.Error {
    l:=p.l
    p.out.prefix=mem.ptr_to_bytes(&p.prefix)
    if p.prefix.repo!={} {p.out.prefix=p.out.prefix[:size_of(u32le)+size_of(kai.Repo_Id)]}
    for a in addresses {
        before:=p.out.bytes
        if e:=kai.chunk_out_add(&p.out,s,a);e!=.None {return e==.Unreachable?session_fail(l,e):e}
        if l.progress!=nil {
            sync.atomic_add(&l.progress.chunks,1)
            sync.atomic_add(&l.progress.bytes,p.out.bytes-before)
        }
        if l.cancel!=nil && sync.atomic_load(l.cancel) {return session_fail(l,.Unreachable)}
    }
    return .None
}

@(private)
put_end :: proc(p:^Putting) -> kai.Error {
    p.out.prefix=mem.ptr_to_bytes(&p.prefix)
    if p.prefix.repo!={} {p.out.prefix=p.out.prefix[:size_of(u32le)+size_of(kai.Repo_Id)]}
    if e:=kai.chunk_out_flush(&p.out);e!=.None {return session_fail(p.l,e)}
    w:=store_body(p.prefix.repo,p.prefix.cache)
    _,e:=send(p.l,p.private_store?.Private_Put_End:.Put_End,&w)
    return e
}

// Those of addresses, which s has, that the server lacks. What the owner's quota or
// the disk has no room for is refused here, before a byte of it goes; the server
// refuses it again if it came all the same.
@(private)
missing_fits :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,addresses:[]store.Hash,private_store:=false) -> (lacking:[]store.Hash,error:kai.Error) {
    lacking=missing(l,repo,addresses,private_store=private_store) or_return
    needs:u64
    for a in lacking {
        stored,_:=store.chunk_stored(s,a)
        needs+=u64(stored)
    }
    if needs>l.room {
        l.refusal=.Full
        l.why=fmt.bprintf(l.why_bytes[:],"this takes %d bytes and only %d bytes are available on the server (owner quota or server disk space): ask who runs it for more room, or remove repositories",needs,l.room)
        return nil,.No_Space
    }
    return lacking,.None
}

// Sends those of addresses the server lacks of what the account of this device
// publishes (kai.RELEASES), in any order: a release is taken once all of it is there.
push_release :: proc(l:^Session,s:^store.Store,addresses:[]store.Hash) -> kai.Error {
    return put_shared(l,s,kai.RELEASES,missing_fits(l,s,kai.RELEASES,addresses) or_return)
}

// Sends what target reaches of a repository that the server lacks. known:
// what the server's refs name, as last read. deep: trust nothing the server
// seems to hold and ask for every chunk, as after a head it refused for
// missing objects (a push another machine left midway).
push :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,target:kai.Revision,known:[]kai.Revision,deep:=false,private_store:=false) -> kai.Error {
    span:=kai.span_make()
    kai.span_skip(s,&span,known)
    kai.span_history(s,&span,{target})
    if len(span.missing)>0 {return .Missing}
    // A file before the folders that name it, a folder before its parents, a
    // commit after its tree and its parents: what is whole there stays whole.
    roots:=make([dynamic]store.Hash,0,len(span.files)+len(span.folders)+len(span.commits),context.temp_allocator)
    append(&roots,..span.files[:])
    #reverse for a in span.folders {append(&roots,a)}
    #reverse for a in span.commits {append(&roots,a)}
    lacking:=roots[:]
    if !deep {lacking=missing(l,repo,roots[:],private_store=private_store) or_return}
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    listed:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
    for a in lacking {
        // A file this machine never fetched and the server lacks cannot go from here.
        kai.object_chunks(s,a,l.raw,&listed,&chunks) or_return
    }
    send_chunks:=missing_fits(l,s,repo,chunks[:],private_store) or_return
    if len(send_chunks)==0 {return .None}
    // Private traffic stays on this authenticated connection, never a peer.
    if private_store {return put(l,s,repo,send_chunks,private_store=true)}
    // What names other objects goes last and in order, on this connection. All
    // the rest may arrive in any order: the server takes no object for held by
    // what is under it, and a push that ends midway is told what it still lacks.
    named:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
    for a in lacking {named[a]={}}
    loose:=make([dynamic]store.Hash,0,len(send_chunks),context.temp_allocator)
    last:=make([dynamic]store.Hash,0,len(lacking),context.temp_allocator)
    for a in send_chunks {append(a in named?&last:&loose,a)}
    put_shared(l,s,repo,loose[:]) or_return
    if len(last)==0 {return .None}
    return put(l,s,repo,last[:])
}

// Publishes next: pushes it, then moves the branch name to it from expect. It
// takes no head of this device, so no bound of heads ever stops one: the branch
// is what keeps it.
publish :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,name:string,expect,next:kai.Revision,known:[]kai.Revision) -> (m:Moved,error:kai.Error) {
    for deep in ([2]bool{false,true}) {
        push(l,s,repo,next,known,deep) or_return
        m=branch_move(l,repo,name,expect,next) or_return
        if m.lacking==0 {return m,.None}
    }
    return m,.Missing
}

// Pushes target and adds a head of this device at it, which ends its heads ended.
push_head :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,target:kai.Revision,known:[]kai.Revision,ended:[]kai.Revision=nil) -> kai.Error {
    for deep in ([2]bool{false,true}) {
        push(l,s,repo,target,known,deep) or_return
        m:=head_set(l,repo,target,ended) or_return
        if m.lacking==0 {return .None}
    }
    return .Missing
}

// Brings every commit and folder want reaches that no have does into s: the
// history of a repository without its files.
pull_graph :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,want:kai.Revision,have:[]kai.Revision,private_store:=false) -> kai.Error {
    w:=body_make(repo)
    kai.write_value(&w,want)
    kai.addresses_write(&w,have[:min(len(have),kai.WANT_MAX)])
    if w.failed {return .Out_Of_Memory}
    id:=ask(l,private_store?.Private_Graph:.Graph,w.data[:]) or_return
    _,e:=answer_wait(l,id,{s=s})
    if ce:=store.commit(s);ce!=.None && e==.None {return kai.store_error(ce)}
    return e
}

// Brings the chunks at addresses of a repository, or of its cache
// (kai.CACHE), into s; lacking: those the server does not hold, in order.
get :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,addresses:[]store.Hash,lacking:^[dynamic]store.Hash,cache:=kai.Team_Id{},private_store:=false,door:^Door=nil) -> (error:kai.Error) {
    g:=Gets{l=l,s=s,team=cache,repo=repo,private_store=private_store,door=door}
    defer gets_end(&g)
    defer if error!=.None {gets_drain(&g)}
    // The answers come in any order; what they lack is said in the order asked.
    absent:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
    at:=0
    for at<len(addresses) || g.count>0 {
        for at<len(addresses) && g.count<GET_WINDOW {
            n:=min(len(addresses)-at,GET_BATCH)
            gets_send(&g,addresses[at:][:n]) or_return
            at+=n
        }
        _,part:=gets_wait(&g) or_return
        for a in part {absent[a]={}}
    }
    if len(absent)==0 {return .None}
    for a in addresses {
        if a in absent {append(lacking,a)}
    }
    return .None
}

GET_WINDOW :: 32 // Get requests one connection keeps in flight: a link's round trip is waited once for each GET_WINDOW of them, not for each
GET_BATCH :: 256 // chunks one of them asks

// The Gets one session keeps in flight, each answered when the other end can:
// its Chunks, Lack and Ok carry its id. A batch is the caller's until it is
// given back.
@(private)
Gets :: struct {
    private_store:bool,
    l:^Session,
    s:^store.Store,
    team:kai.Team_Id,
    repo:kai.Repo_Id,
    door:^Door, // instead of the three
    flights:[GET_WINDOW]Flight,
    batches:[GET_WINDOW][]store.Hash,
    lacking:[GET_WINDOW][dynamic]store.Hash, // of each, in the session's allocator
    count:int,
}

@(private)
gets_end :: proc(g:^Gets) {
    for x in g.lacking {delete(x)}
    g^={}
}

// Asks for the chunks at batch, at most kai.WANT_MAX of them, with fewer than
// GET_WINDOW in flight.
@(private)
gets_send :: proc(g:^Gets,batch:[]store.Hash) -> kai.Error {
    w:=g.door!=nil?door_body(g.door):store_body(g.repo,g.team)
    kai.addresses_write(&w,batch)
    if w.failed {return .Out_Of_Memory}
    at:=0
    for at<GET_WINDOW && g.flights[at].id!=0 {at+=1}
    if at==GET_WINDOW {return .Invalid_Argument}
    id:=ask(g.l,g.door!=nil?g.door.get:g.private_store?.Private_Get:.Get,w.data[:]) or_return
    if g.lacking[at]==nil {g.lacking[at]=make([dynamic]store.Hash,g.l.allocator)}
    clear(&g.lacking[at])
    g.flights[at]={id=id,sink={g.s,&g.lacking[at],len(batch)}}
    g.batches[at]=batch
    g.count+=1
    return .None
}

// One of the batches in flight, no longer waited for.
@(private)
gets_pop :: proc(g:^Gets) -> (batch:[]store.Hash) {
    for &f,k in g.flights {
        if f.id==0 {continue}
        f.id=0
        g.count-=1
        return g.batches[k]
    }
    return nil
}

// Waits for the answer to any batch in flight: its chunks into g.s; lacking,
// those the other end lacks, until the next gets_send. batch is nil when the
// session ended, and then every batch is still in flight.
@(private)
gets_wait :: proc(g:^Gets) -> (batch,lacking:[]store.Hash,error:kai.Error) {
    at:int
    at,_,error=answer_any(g.l,g.flights[:])
    if at<0 {return nil,nil,error}
    g.count-=1
    return g.batches[at],g.lacking[at][:],error
}

// Takes the answers to what is still in flight after a call failed, so a
// refusal leaves the connection to the next call, which reads its own
// answers; what the first refusal said stays the session's.
@(private)
gets_drain :: proc(g:^Gets) {
    refusal,said:=g.l.refusal,g.l.why
    why:[len(Session{}.why_bytes)]u8
    n:=copy(why[:],said)
    // A connection that ended answers nothing more.
    for g.count>0 {
        if at,_,_:=answer_any(g.l,g.flights[:]);at<0 {break}
        g.count-=1
    }
    g.l.refusal=refusal
    g.l.why=said==""?"":string(g.l.why_bytes[:copy(g.l.why_bytes[:],why[:n])])
}

// Brings the objects at roots of a repository, or of its cache
// (kai.CACHE), whole into s, going down each level by level and asking only
// the chunks s lacks: an edited file costs what changed of it. Missing when
// the server lacks a chunk of them. from, when given, is the revision of the
// repository the objects are files of: members that lock it bring part.
fetch_objects :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,roots:[]store.Hash,from:kai.Revision={},cache:=kai.Team_Id{},private_store:=false) -> kai.Error {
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
        get(l,s,repo,want[:],&lacking,cache,private_store) or_return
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
    if private_store {
        get(l,s,repo,unique,&lacking,private_store=true) or_return
    } else {get_shared(l,s,repo,unique,&lacking,from,cache) or_return}
    if len(lacking)>0 {return .Missing}
    return .None
}

// Brings the files of the tree of revision, of a repository, that s
// lacks: what a checkout of it, a merge with it or a diff of its contents
// reads; the members of the team that lock its files bring part of them. held:
// revisions whose files are here already, whose trees are not looked at again;
// only: the paths of a partial workspace (kai.only_holds), whose files alone come.
fetch_files :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,revision:kai.Revision,held:[]kai.Revision={},only:[]string={}) -> kai.Error {
    // What an admin removed for good no server has: a checkout leaves it out.
    lacking:=files_lacking(s,revision,held,only,obliterated(s,repo)) or_return
    if len(lacking)==0 {return .None}
    return fetch_objects(l,s,repo,lacking,revision)
}

// A disposable export has no workspace keeping the last tree live in the
// store. Treat have as a graph hint only and fetch what writing actually missed.
export_revision :: proc(
    l:^Session,s:^store.Store,repo:kai.Repo_Id,revision:kai.Revision,
    root:string,stop:^bool,record:^kai.Tree_Export,previous:^kai.Tree_Export=nil,
    have:[]kai.Revision=nil,only:[]string=nil,exclude:[]string=nil,
) -> kai.Error {
    Source :: struct {
        l:^Session,s:^store.Store,repo:kai.Repo_Id,revision:kai.Revision,
        requested:bool,
    }
    source:=Source{l=l,s=s,repo=repo,revision=revision}
    fetch:=kai.Export_Fetch{data=&source,procedure=proc(data:rawptr,roots:[]store.Hash) -> kai.Error {
        from:=(^Source)(data)
        from.requested=true
        return fetch_objects(from.l,from.s,from.repo,roots,from.revision)
    }}
    known:=have
    gone:=obliterated(s,repo)
    for {
        if stop!=nil && sync.atomic_load(stop) {return .Unreachable}
        pull_graph(l,s,repo,revision,known) or_return
        e:=kai.workspace_detach(s,revision,root,nil,gone,stop,previous,record,fetch,only,exclude)
        // Missing metadata is detected before the first file is written.
        if e!=.Missing || len(known)==0 || source.requested {return e}
        known=nil
    }
}

// The files removed for good from a repository, as its server said
// last (authority.Refs.obliterated), sorted, in the temp allocator.
obliterated :: proc(s:^store.Store,repo:kai.Repo_Id) -> []store.Hash {
    _,doc,e:=kai.told_get(s,refs_name(repo))
    if e!=.None {return nil}
    refs,re:=authority.refs_of_bytes(doc)
    if re!=.None {return nil}
    gone,_:=authority.refs_obliterated(&refs)
    return gone
}

// Those files as a sweep of the machine's store leaves them out
// (kai.store_live): what the workspaces of the repository and what its server
// said of it reach of them, in the temp allocator.
machine_tombstones :: proc(t:^Machine,repo:kai.Repo_Id) -> kai.Tombstones {
    locals:=make([dynamic]kai.Repo_Id,context.temp_allocator)
    for l in machine_links(t) {
        if l.repo==repo {append(&locals,l.local)}
    }
    return {locals[:],refs_name(repo),obliterated(t.store,repo)}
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

@(private)
store_body :: proc(repo:kai.Repo_Id,cache:kai.Team_Id) -> kai.Writer {
    w:=body_make(repo)
    if repo==kai.CACHE {kai.write_value(&w,cache)}
    return w
}

private_move :: proc(l:^Session,repo:kai.Repo_Id,expect,next:kai.Revision) -> (m:Moved,error:kai.Error) {
    w:=body_make(repo)
    kai.write_value(&w,expect)
    kai.write_value(&w,next)
    return moved_of(l,send(l,.Private_Move,&w))
}

private_publish :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,expect,next:kai.Revision) -> (m:Moved,error:kai.Error) {
    known:[]kai.Revision
    if expect!={} {known={expect}}
    for deep in ([2]bool{false,true}) {
        push(l,s,repo,next,known,deep,private_store=true) or_return
        m=private_move(l,repo,expect,next) or_return
        if m.lacking==0 {return}
    }
    return m,.Missing
}

private_fetch :: proc(l:^Session,s:^store.Store,repo:kai.Repo_Id,want:kai.Revision,have:kai.Revision={}) -> kai.Error {
    known:[]kai.Revision
    if have!={} {known={have}}
    pull_graph(l,s,repo,want,known,private_store=true) or_return
    lacking:=files_lacking(s,want) or_return
    return fetch_objects(l,s,repo,lacking,private_store=true)
}
