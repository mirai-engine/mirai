package remote

import "base:runtime"
import "core:crypto"
import "core:net"
import "core:slice"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:std/base"
import "mirai:store"

// How the files of a large download come from several places at once. The
// server holds every chunk and stays the authority; it also knows which
// members, with an editor open, hold the files of a revision whole (they tell
// it: holds), and introduces whoever downloads that revision to them
// (sources): each end learns the other's device key and where to meet it for
// this one meeting, and both connect at once (kai.conn_meet), each from the
// port its connection to the server leaves from, so nothing listens on a
// member's machine. A member serves only chunks of the revision
// it was introduced for, never a ref, a key of the cache or anything else of
// its store, and what it sends is checked against its address like anything
// the server sends. The download is cut in batches its sources take as they
// finish the last, so each brings what its link carries: the download's own
// connection, more connections to the server (the receiving end checks each
// chunk on the thread of its connection) and the members. What a member does
// not bring (it lacks it, it went silent, it never met) the server brings: a
// download completes with every member gone.

STREAMS :: 4                 // connections one large download holds to its server
SHARE_MIN :: 256             // chunks below which a download asks on its one connection
SHARE_BATCH :: 64            // chunks a source is asked at once
PEER_SERVES :: 4             // members one machine serves at once
PEER_IDLE :: 20*time.Second  // a member that asks nothing for this long is let go
PEER_STALL :: 5*time.Second  // a member silent for this long after a request brings nothing more
PEER_CHUNKS_MAX :: 1<<20     // chunks of a checkout a machine serves to members; it serves none of a larger one

// A member the server said holds a revision, and where it meets this machine.
Source :: struct #packed {
    key:kai.Key,
    ip:kai.Ip,
    port:u16le,
}

// Tells the server, on the connection that watches org, that this machine
// holds the files of revision of repo whole and meets a member from the port
// of that connection; revision zero: it serves none.
holds :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision) -> kai.Error {
    if l.c==nil {return .Unreachable}
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,revision)
    kai.write_value(&w,kai.conn_local(l.c))
    kai.write_value(&w,u16le(revision!={}?kai.conn_port(l.c):0))
    _,e:=send(l,.Holds,&w)
    return e
}

// The members online that hold the files of revision of repo, into out: the
// server told each to meet this machine from the port l leaves from.
sources :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision,out:^[kai.SOURCES_MAX]Source) -> (n:int,error:kai.Error) {
    if l.c==nil {return 0,.Unreachable}
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,revision)
    kai.write_value(&w,kai.conn_local(l.c))
    kai.write_value(&w,u16le(kai.conn_port(l.c)))
    answer:=send(l,.Sources,&w) or_return
    if len(answer)<1 || int(answer[0])>kai.SOURCES_MAX || len(answer)!=1+int(answer[0])*size_of(Source) {return 0,session_fail(l,.Corrupt)}
    n=int(answer[0])
    copy(slice.to_bytes(out[:n]),answer[1:])
    return n,.None
}

// Meets a member the server named to l (sources), from the port l leaves
// from: a session that asks it the chunks of that revision (get) and nothing
// else. Unreachable when they do not meet within kai.MEET_SECONDS,
// Unauthorized when what answers there is not that member.
source_open :: proc(x:^Session,l:^Session,source:Source,cancel:^bool=nil) -> kai.Error {
    if l.c==nil {return .Unreachable}
    c:=kai.conn_meet(kai.conn_port(l.c),{kai.address_of(source.ip),int(source.port)},l.identity,source.key,true,cancel) or_return
    session_of(x,c,cancel,l.allocator) or_return
    x.patience=PEER_STALL
    return .None
}

// --- The download ---

// One large download, cut in batches its sources take.
@(private)
Share :: struct {
    l:^Session,
    s:^store.Store,
    org:kai.Org_Id,
    repo:kai.Repo_Id,
    addresses:[]store.Hash,
    stop:bool,                // atomic: the download ended, every source lets go
    done:sync.Wait_Group,     // the sources beyond the download's own connection
    lock:sync.Mutex,          // of what follows
    moved:sync.Cond,          // a source gave a batch back
    at:int,                   // the next address no source took
    back:[dynamic]store.Hash, // what a source was asked and did not bring: the download's own connection asks it
    busy:int,                 // sources with a batch out
}

@(private)
Share_Job :: struct {
    share:^Share,
    peer:bool, // a member, else one more connection to the server
    source:Source,
}

// Brings the chunks at addresses, as get does, a large count of them from
// several sources at once.
@(private)
get_shared :: proc(l:^Session,s:^store.Store,org:kai.Org_Id,repo:kai.Repo_Id,addresses:[]store.Hash,lacking:^[dynamic]store.Hash,from:kai.Revision) -> kai.Error {
    if len(addresses)<SHARE_MIN || l.server=="" {return get(l,s,org,repo,addresses,lacking)}
    sh:=Share{l=l,s=s,org=org,repo=repo,addresses=addresses}
    sh.back=make([dynamic]store.Hash,l.allocator)
    defer delete(sh.back)
    jobs:[STREAMS-1+kai.SOURCES_MAX]Share_Job
    count:=STREAMS-1
    for &job in jobs[:count] {job={share=&sh}}
    if repo!=kai.CACHE && from!={} {
        found:[kai.SOURCES_MAX]Source
        // A server that names nobody, or refuses to, leaves the download to itself.
        n,_:=sources(l,org,repo,from,&found)
        if l.c==nil {return .Unreachable}
        for k in 0..<n {
            jobs[count]={share=&sh,peer=true,source=found[k]}
            count+=1
        }
    }
    c:=runtime.default_context()
    c.allocator,c.logger=l.allocator,context.logger
    for &job in jobs[:count] {
        sync.wait_group_add(&sh.done,1)
        if thread.create_and_start_with_poly_data(&job,share_run,c,self_cleanup=true)==nil {sync.wait_group_done(&sh.done)}
    }
    error:=kai.Error.None
    // The download's own connection keeps GET_WINDOW batches in flight too,
    // and waits for another source's only with none of its own out.
    g:=Gets{l=l,s=s,org=org,repo=repo}
    own: for {
        for g.count<GET_WINDOW {
            batch,any:=share_take(&sh,true,g.count==0)
            if !any {break}
            if error=gets_send(&g,batch);error!=.None {break own}
        }
        if g.count==0 {break}
        if _,error=gets_wait(&g,lacking);error!=.None {break}
    }
    if error!=.None {gets_drain(&g)}
    // Cancelled, the download ends as a get that its cancel ends does.
    if error==.None && l.cancel!=nil && sync.atomic_load(l.cancel) {error=.Unreachable}
    sync.atomic_store(&sh.stop,true)
    sync.wait_group_wait(&sh.done)
    return error
}

// The next batch of a download for a source, false when there is none left
// for it. own: the caller is the download's own connection, which also takes
// what the others gave back and, with wait, waits while one of them has a
// batch out, until the download's cancel is set.
@(private)
share_take :: proc(sh:^Share,own:bool,wait:=false) -> (batch:[]store.Hash,ok:bool) {
    sync.mutex_lock(&sh.lock)
    defer sync.mutex_unlock(&sh.lock)
    for {
        if own && sh.l.cancel!=nil && sync.atomic_load(sh.l.cancel) {return nil,false}
        if own && len(sh.back)>0 {
            n:=min(len(sh.back),SHARE_BATCH)
            batch=slice.clone(sh.back[len(sh.back)-n:],context.temp_allocator)
            base.truncate(&sh.back,len(sh.back)-n)
            return batch,batch!=nil
        }
        if sh.at<len(sh.addresses) {
            batch=sh.addresses[sh.at:min(len(sh.addresses),sh.at+SHARE_BATCH)]
            sh.at+=len(batch)
            if !own {sh.busy+=1}
            return batch,true
        }
        if !own || !wait || sh.busy==0 {return nil,false}
        sync.cond_wait_with_timeout(&sh.moved,&sh.lock,RECEIVE_SLICE)
    }
}

// Gives back what a source did not bring of its batch.
@(private)
share_return :: proc(sh:^Share,batch,lacking:[]store.Hash,e:kai.Error) {
    sync.mutex_lock(&sh.lock)
    sh.busy-=1
    if e==.None {
        append(&sh.back,..lacking)
    } else {
        for a in batch {
            if !store.chunk_here(sh.s,a) {append(&sh.back,a)}
        }
    }
    sync.cond_broadcast(&sh.moved)
    sync.mutex_unlock(&sh.lock)
}

@(private)
share_run :: proc(job:^Share_Job) {
    defer kai.thread_end()
    sh:=job.share
    defer sync.wait_group_done(&sh.done)
    x:Session
    if job.peer {
        if source_open(&x,sh.l,job.source,&sh.stop)!=.None {return}
    } else if session_open(&x,sh.l.server,sh.l.identity,&sh.stop,sh.l.allocator)!=.None {
        return
    }
    defer session_close(&x)
    // A session that bears a token, or the operator's secret, adds connections that bear it too.
    if !job.peer && sh.l.token_org!={} {
        if _,e:=token_use(&x,sh.l.token_org,sh.l.token);e!=.None {return}
    }
    if !job.peer && sh.l.operator!={} {
        if _,e:=orgs_list(&x,sh.l.operator);e!=.None {return}
    }
    x.progress=sh.l.progress
    // Up to GET_WINDOW batches out at once; what one that failed had out goes
    // back to the download, and its connection with it.
    g:=Gets{l=&x,s=sh.s,org=sh.org,repo=sh.repo}
    defer for g.count>0 {
        batch,_:=gets_pop(&g)
        share_return(sh,batch,nil,.Unreachable)
    }
    for !sync.atomic_load(&sh.stop) {
        free_all(context.temp_allocator)
        for g.count<GET_WINDOW {
            batch,any:=share_take(sh,false)
            if !any {break}
            if e:=gets_send(&g,batch);e!=.None {
                share_return(sh,batch,nil,e)
                return
            }
        }
        if g.count==0 {return}
        lacking:=make([dynamic]store.Hash,context.temp_allocator)
        batch,e:=gets_wait(&g,&lacking)
        share_return(sh,batch,lacking[:],e)
        if e!=.None {return}
    }
}

// --- Serving ---

// What members met and were sent, added to by every meeting: read by any thread.
Peers_Counts :: struct {
    met:i64,  // atomic: members met so far
    sent:i64, // atomic: chunks sent to them
}

// What a machine with a project open serves of it to the members its org's
// server introduces. Its thread (the one that watches the org) alone calls
// peers_hold, peers_meet and peers_stop.
Peers :: struct {
    s:^store.Store,
    identity:kai.Identity,
    held:^Peers_Held, // what the server was told this machine holds; nil: nothing
    stop:bool,        // atomic: every meeting ends
    serving:int,      // atomic: meetings going on
    counts:^Peers_Counts,
    done:sync.Wait_Group,
    allocator:runtime.Allocator,
}

// A revision this machine serves and all a member may have of its store for
// it: the chunks of its checkout, read once when it is held and shared by
// its meetings.
@(private)
Peers_Held :: struct {
    revision:kai.Revision,
    chunks:map[store.Hash]struct{},
    users:int, // atomic: the Peers that holds it and each meeting that serves it; the last frees it
}

peers_init :: proc(p:^Peers,s:^store.Store,identity:kai.Identity,counts:^Peers_Counts,allocator:=context.allocator) {
    p^={s=s,identity=identity,counts=counts,allocator=allocator}
}

// Ends every meeting and waits for its thread.
peers_stop :: proc(p:^Peers) {
    sync.atomic_store(&p.stop,true)
    sync.wait_group_wait(&p.done)
    peers_let_go(p.held,p.allocator)
    crypto.zero_explicit(&p.identity,size_of(kai.Identity))
    p^={}
}

@(private)
peers_let_go :: proc(h:^Peers_Held,allocator:runtime.Allocator) {
    if h==nil || sync.atomic_sub(&h.users,1)>1 {return}
    delete(h.chunks)
    free(h,allocator)
}

// Tells the server, on the session that watches org, that this machine holds
// the files of revision of repo, which a member meets it to take; revision
// zero, or a checkout past PEER_CHUNKS_MAX chunks: it serves none.
peers_hold :: proc(p:^Peers,l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision) -> kai.Error {
    if p.held==nil || p.held.revision!=revision {
        peers_let_go(p.held,p.allocator)
        p.held=nil
        if revision!={} {p.held=peers_read(p,revision)}
    }
    return holds(l,org,repo,p.held!=nil?revision:{})
}

// The chunks of the checkout of revision: nil when there are more than
// PEER_CHUNKS_MAX or memory runs out.
@(private)
peers_read :: proc(p:^Peers,revision:kai.Revision) -> ^Peers_Held {
    h,e:=new(Peers_Held,p.allocator)
    if e!=nil {return nil}
    h^={revision=revision,users=1,chunks=make(map[store.Hash]struct{},p.allocator)}
    raw:=kai.scratch_make()
    listed:=make([dynamic]store.Hash,context.temp_allocator)
    span:=kai.span_make()
    whole:=raw!=nil && kai.span_checkout(p.s,&span,revision)==.None
    // What of the checkout is not here is lacked, chunk by chunk.
    for list in ([2][]store.Hash{span.folders[:],span.files[:]}) {
        for a in list {
            if !whole {break}
            clear(&listed)
            kai.object_chunks(p.s,a,raw,&h.chunks,&listed)
            whole=len(h.chunks)<=PEER_CHUNKS_MAX
        }
    }
    if !whole {
        peers_let_go(h,p.allocator)
        return nil
    }
    return h
}

@(private)
Peer_Job :: struct {
    p:^Peers,
    org:kai.Org_Id,
    meeting:Meeting,
    held:^Peers_Held,
    port:int,
}

// Meets the member an event of the watching session l introduced and serves
// it on a thread of its own, from the port l leaves from. False when this
// machine does not hold that revision, serves as many as it may or no thread
// starts: the member's download goes on without it.
peers_meet :: proc(p:^Peers,l:^Session,org:kai.Org_Id,meeting:Meeting) -> bool {
    h:=p.held
    if h==nil || h.revision!=meeting.revision || l.c==nil || sync.atomic_load(&p.serving)>=PEER_SERVES {return false}
    job,e:=new(Peer_Job,p.allocator)
    if e!=nil {return false}
    job^={p,org,meeting,h,kai.conn_port(l.c)}
    sync.atomic_add(&h.users,1)
    sync.atomic_add(&p.serving,1)
    sync.wait_group_add(&p.done,1)
    c:=runtime.default_context()
    c.allocator,c.logger=p.allocator,context.logger
    if thread.create_and_start_with_poly_data(job,peer_run,c,self_cleanup=true)==nil {
        sync.atomic_sub(&p.serving,1)
        sync.wait_group_done(&p.done)
        sync.atomic_sub(&h.users,1)
        free(job,p.allocator)
        return false
    }
    return true
}

@(private)
peer_run :: proc(job:^Peer_Job) {
    defer kai.thread_end()
    p,org,meeting,held,port:=job.p,job.org,job.meeting,job.held,job.port
    free(job,p.allocator)
    defer sync.wait_group_done(&p.done)
    defer sync.atomic_sub(&p.serving,1)
    defer peers_let_go(held,p.allocator)
    c,e:=kai.conn_meet(port,{kai.address_of(meeting.ip),int(meeting.port)},p.identity,meeting.key,false,&p.stop)
    if e!=.None {return}
    defer kai.conn_free(c)
    sync.atomic_add(&p.counts.met,1)
    kai.conn_patience(c,RECEIVE_SLICE)
    buffer,be:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG)
    defer delete(buffer)
    out,oe:=kai.chunk_out_make(c,.Chunks,nil)
    if be!=nil || oe!=.None {return}
    defer kai.chunk_out_destroy(&out)
    for {
        free_all(context.temp_allocator)
        kind,body,ok:=kai.conn_receive(c,buffer,&p.stop,PEER_IDLE)
        if !ok || kind!=.Get || len(body)<4 {return}
        id:=u32(body[0])|u32(body[1])<<8|u32(body[2])<<16|u32(body[3])<<24
        r:=kai.Reader{data=body[4:]}
        asked:=kai.read_value(&r,kai.Org_Id)
        repo:=kai.read_value(&r,kai.Repo_Id)
        addresses:=kai.addresses_read(&r)
        if r.short || r.at!=len(r.data) || asked!=org || repo!=meeting.repo {return}
        before:=out.chunks
        // All the member may have of this store: the chunks of the checkout it was introduced for.
        served:=kai.chunks_serve(&out,id,p.s,addresses,&held.chunks)
        sync.atomic_add(&p.counts.sent,i64(out.chunks-before))
        if !served {return}
    }
}
