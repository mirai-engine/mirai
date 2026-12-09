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
// this one meeting, and both connect at once (kai.conn_meet), so nothing
// listens on a member's machine. A member serves only chunks of the revision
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

// The revision the files of a download are of, for the server to name who holds it.
Origin :: struct {
    repo:kai.Repo_Id,
    revision:kai.Revision,
}

// A member the server said holds a revision, and where it meets this machine.
Source :: struct #packed {
    key:kai.Key,
    ip:[4]u8,
    port:u16le,
}

// Tells the server, on the connection that watches org, that this machine
// holds the files of revision of repo whole and meets one member at port;
// revision zero: it serves none.
holds :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision,port:int) -> kai.Error {
    if l.c==nil {return .Unreachable}
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,revision)
    kai.write_value(&w,kai.conn_local(l.c))
    kai.write_value(&w,u16le(port))
    _,e:=send(l,.Holds,&w)
    return e
}

// The members online that hold the files of revision of repo, into out: the
// server told each to meet this machine at the port of ports of its place.
sources :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision,ports:[]int,out:^[kai.SOURCES_MAX]Source) -> (n:int,error:kai.Error) {
    if l.c==nil {return 0,.Unreachable}
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,revision)
    kai.write_value(&w,kai.conn_local(l.c))
    kai.write_value(&w,u8(len(ports)))
    for port in ports {kai.write_value(&w,u16le(port))}
    answer:=send(l,.Sources,&w) or_return
    if len(answer)<1 || int(answer[0])>len(ports) || len(answer)!=1+int(answer[0])*size_of(Source) {return 0,session_fail(l,.Corrupt)}
    n=int(answer[0])
    copy(slice.to_bytes(out[:n]),answer[1:])
    return n,.None
}

// Meets a member the server named to l (sources) at the port it was told for
// it: a session that asks it the chunks of that revision (get) and nothing
// else. Unreachable when they do not meet within kai.MEET_SECONDS,
// Unauthorized when what answers there is not that member.
source_open :: proc(x:^Session,l:^Session,source:Source,port:int,cancel:^bool=nil) -> kai.Error {
    c:=kai.conn_meet(port,{net.IP4_Address(source.ip),int(source.port)},l.identity,source.key,true,cancel) or_return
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
    space:kai.Space,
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
    port:int,
}

// Brings the chunks at addresses, as get does, a large count of them from
// several sources at once.
@(private)
get_shared :: proc(l:^Session,s:^store.Store,org:kai.Org_Id,space:kai.Space,addresses:[]store.Hash,lacking:^[dynamic]store.Hash,from:Origin) -> kai.Error {
    if len(addresses)<SHARE_MIN || l.server=="" {return get(l,s,org,space,addresses,lacking)}
    sh:=Share{l=l,s=s,org=org,space=space,addresses=addresses}
    sh.back=make([dynamic]store.Hash,l.allocator)
    defer delete(sh.back)
    jobs:[STREAMS-1+kai.SOURCES_MAX]Share_Job
    count:=STREAMS-1
    for &job in jobs[:count] {job={share=&sh}}
    if space==.Repos && from.revision!={} {
        ports:[kai.SOURCES_MAX]int
        found:[kai.SOURCES_MAX]Source
        // A server that names nobody, or refuses to, leaves the download to itself.
        n,_:=sources(l,org,from.repo,from.revision,ports[:kai.ports_pick(ports[:])],&found)
        if l.c==nil {return .Unreachable}
        for k in 0..<n {
            jobs[count]={share=&sh,peer=true,source=found[k],port=ports[k]}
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
    for {
        batch,any:=share_take(&sh,true)
        if !any {break}
        if error=get(l,s,org,space,batch,lacking);error!=.None {break}
    }
    sync.atomic_store(&sh.stop,true)
    sync.wait_group_wait(&sh.done)
    return error
}

// The next batch of a download for a source, false when there is none left
// for it. own: the caller is the download's own connection, which also takes
// what the others gave back and waits while one of them has a batch out.
@(private)
share_take :: proc(sh:^Share,own:bool) -> (batch:[]store.Hash,ok:bool) {
    sync.mutex_lock(&sh.lock)
    defer sync.mutex_unlock(&sh.lock)
    for {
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
        if !own || sh.busy==0 {return nil,false}
        sync.cond_wait(&sh.moved,&sh.lock)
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
        if source_open(&x,sh.l,job.source,job.port,&sh.stop)!=.None {return}
    } else if session_open(&x,sh.l.server,sh.l.identity,&sh.stop,sh.l.allocator)!=.None {
        return
    }
    defer session_close(&x)
    x.progress=sh.l.progress
    for !sync.atomic_load(&sh.stop) {
        free_all(context.temp_allocator)
        batch,any:=share_take(sh,false)
        if !any {return}
        lacking:=make([dynamic]store.Hash,context.temp_allocator)
        e:=get(&x,sh.s,sh.org,sh.space,batch,&lacking)
        share_return(sh,batch,lacking[:],e)
        if e!=.None {return}
    }
}

// --- Serving ---

// What a machine with a project open serves of it to the members its org's
// server introduces.
Peers :: struct {
    s:^store.Store,
    identity:kai.Identity,
    port:int,         // where the server was told a member meets this machine next; 0: nowhere
    stop:bool,        // atomic: every meeting ends
    serving:int,      // atomic: meetings going on
    met:i64,          // atomic: members met so far
    sent:i64,         // atomic: chunks sent to them
    done:sync.Wait_Group,
    allocator:runtime.Allocator,
}

peers_init :: proc(p:^Peers,s:^store.Store,identity:kai.Identity,allocator:=context.allocator) {
    p^={s=s,identity=identity,allocator=allocator}
}

// Ends every meeting and waits for its thread.
peers_stop :: proc(p:^Peers) {
    sync.atomic_store(&p.stop,true)
    sync.wait_group_wait(&p.done)
    crypto.zero_explicit(&p.identity,size_of(kai.Identity))
    p^={}
}

// Tells the server, on the session that watches org, that this machine holds
// the files of revision of repo and where a member meets it next; revision
// zero: it serves none.
peers_hold :: proc(p:^Peers,l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision) -> kai.Error {
    ports:[1]int
    p.port=0
    if revision!={} && kai.ports_pick(ports[:])==1 {p.port=ports[0]}
    return holds(l,org,repo,p.port!=0?revision:{},p.port)
}

@(private)
Peer_Job :: struct {
    p:^Peers,
    org:kai.Org_Id,
    meeting:Meeting,
    port:int,
}

// Meets the member an event of the watching session introduced and serves it
// on a thread of its own, at the port the server was told last (peers_hold
// names the next). False when this machine serves as many as it may or no
// thread starts: the member's download goes on without it.
peers_meet :: proc(p:^Peers,org:kai.Org_Id,meeting:Meeting) -> bool {
    if p.port==0 || sync.atomic_load(&p.serving)>=PEER_SERVES {return false}
    job,e:=new(Peer_Job,p.allocator)
    if e!=nil {return false}
    job^={p,org,meeting,p.port}
    p.port=0
    sync.atomic_add(&p.serving,1)
    sync.wait_group_add(&p.done,1)
    c:=runtime.default_context()
    c.allocator,c.logger=p.allocator,context.logger
    if thread.create_and_start_with_poly_data(job,peer_run,c,self_cleanup=true)==nil {
        sync.atomic_sub(&p.serving,1)
        sync.wait_group_done(&p.done)
        free(job,p.allocator)
        return false
    }
    return true
}

@(private)
peer_run :: proc(job:^Peer_Job) {
    defer kai.thread_end()
    p,org,meeting,port:=job.p,job.org,job.meeting,job.port
    free(job,p.allocator)
    defer sync.wait_group_done(&p.done)
    defer sync.atomic_sub(&p.serving,1)
    c,e:=kai.conn_meet(port,{net.IP4_Address(meeting.ip),int(meeting.port)},p.identity,meeting.key,false,&p.stop)
    if e!=.None {return}
    defer kai.conn_free(c)
    sync.atomic_add(&p.met,1)
    kai.conn_patience(c,RECEIVE_SLICE)
    buffer,be:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG)
    raw,re:=make([]u8,store.CHUNK_MAX)
    defer delete(buffer)
    defer delete(raw)
    out,oe:=kai.chunk_out_make(c,.Chunks,nil)
    if be!=nil || re!=nil || oe!=.None {return}
    defer kai.chunk_out_destroy(&out)
    // All the member may have of this store: the chunks of the checkout it
    // was introduced for. What of it is not here is lacked, chunk by chunk.
    only:=make(map[store.Hash]struct{})
    defer delete(only)
    {
        listed:=make([dynamic]store.Hash)
        defer delete(listed)
        span:=kai.span_make()
        if kai.span_checkout(p.s,&span,meeting.revision)!=.None {return}
        for list in ([2][]store.Hash{span.folders[:],span.files[:]}) {
            for a in list {kai.object_chunks(p.s,a,raw,&only,&listed)}
        }
    }
    for {
        free_all(context.temp_allocator)
        kind,body,ok:=kai.conn_receive(c,buffer,&p.stop,PEER_IDLE)
        if !ok || kind!=.Get || len(body)<4 {return}
        id:=u32(body[0])|u32(body[1])<<8|u32(body[2])<<16|u32(body[3])<<24
        r:=kai.Reader{data=body[4:]}
        asked:=kai.read_value(&r,kai.Org_Id)
        space:=kai.read_value(&r,u8)
        addresses:=kai.addresses_read(&r)
        if r.short || r.at!=len(r.data) || asked!=org || space!=u8(kai.Space.Repos) {return}
        before:=out.chunks
        served:=kai.chunks_serve(&out,id,p.s,addresses,&only)
        sync.atomic_add(&p.sent,i64(out.chunks-before))
        if !served {return}
    }
}
