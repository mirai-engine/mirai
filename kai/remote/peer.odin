package remote

import "base:runtime"
import "core:crypto"
import "core:mem"
import "core:net"
import "core:slice"
import "core:strings"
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
// member's machine. A repository meeting serves only chunks of the revision
// it was introduced for. A separate cache meeting serves only the outputs of
// requested keys. Each chunk is checked against its address like anything
// the server sends. The download is cut in batches its sources take as they
// finish the last, so each brings what its link carries: the download's own
// connection, more connections to the server (the receiving end checks each
// chunk on the thread of its connection) and the members. What a member does
// not bring (it lacks it, it went silent, it never met) the server brings: a
// download completes with every member gone.

STREAMS :: 4                 // connections one large download or upload holds to its server
SHARE_MIN :: 256             // chunks below which it goes on the one connection
SHARE_BATCH :: 16            // chunks a source is asked in one request, GET_WINDOW of them in flight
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

// Tells the server, on the connection that watches team, that this machine
// holds the files of revision of repo whole and meets a member from the port
// of that connection; revision zero: it serves none.
holds :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,revision:kai.Revision) -> kai.Error {
    if l.c==nil {return .Unreachable}
    w:=body_make(team)
    kai.write_value(&w,repo)
    kai.write_value(&w,revision)
    kai.write_value(&w,kai.conn_local(l.c))
    kai.write_value(&w,u16le(revision!={}?kai.conn_port(l.c):0))
    _,e:=send(l,.Holds,&w)
    return e
}

// The members online that lock the files of revision of repo, into out: the
// server told each to meet this machine from the port l leaves from.
sources :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,revision:kai.Revision,out:^[kai.SOURCES_MAX]Source) -> (n:int,error:kai.Error) {
    if l.c==nil {return 0,.Unreachable}
    w:=body_make(team)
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
    team:kai.Team_Id,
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
get_shared :: proc(l:^Session,s:^store.Store,team:kai.Team_Id,repo:kai.Repo_Id,addresses:[]store.Hash,lacking:^[dynamic]store.Hash,from:kai.Revision) -> kai.Error {
    addresses:=addresses
    if len(addresses)<SHARE_MIN || l.server=="" {return get(l,s,team,repo,addresses,lacking)}
    if repo!=kai.CACHE && !l.unpacked {
        packed_get(l,s,team,repo,addresses) or_return
        left:=make([dynamic]store.Hash,context.temp_allocator)
        for a in addresses {
            if !store.chunk_here(s,a) {append(&left,a)}
        }
        if len(left)==0 {return .None}
        addresses=left[:]
    }
    sh:=Share{l=l,s=s,team=team,repo=repo,addresses=addresses}
    sh.back=make([dynamic]store.Hash,l.allocator)
    defer delete(sh.back)
    jobs:[STREAMS-1+kai.SOURCES_MAX]Share_Job
    count:=STREAMS-1
    for &job in jobs[:count] {job={share=&sh}}
    if repo!=kai.CACHE && from!={} {
        found:[kai.SOURCES_MAX]Source
        // A server that names nobody, or refuses to, leaves the download to itself.
        n,_:=sources(l,team,repo,from,&found)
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
    g:=Gets{l=l,s=s,team=team,repo=repo}
    defer gets_end(&g)
    own: for {
        for g.count<GET_WINDOW {
            batch,any:=share_take(&sh,true,g.count==0)
            if !any {break}
            if error=gets_send(&g,batch);error!=.None {break own}
        }
        if g.count==0 {break}
        part:[]store.Hash
        if _,part,error=gets_wait(&g);error!=.None {break}
        append(lacking,..part)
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
        x.progress=sh.l.progress
    } else if !share_open(&x,sh) {
        return
    }
    defer session_close(&x)
    // Up to GET_WINDOW batches out at once; what one that failed had out goes
    // back to the download, and its connection with it.
    g:=Gets{l=&x,s=sh.s,team=sh.team,repo=sh.repo}
    defer gets_end(&g)
    defer for g.count>0 {share_return(sh,gets_pop(&g),nil,.Unreachable)}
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
        batch,lacking,e:=gets_wait(&g)
        if batch==nil {return}
        share_return(sh,batch,lacking,e)
        if e!=.None {return}
    }
}

// Opens one more connection to the server of a share.
@(private)
share_open :: proc(x:^Session,sh:^Share) -> bool {
    if session_beside(x,sh.l,&sh.stop,sh.l.allocator)!=.None {return false}
    x.progress=sh.l.progress
    return true
}

// Sends the chunks at addresses, as put does but in no order, a large count of
// them over STREAMS connections, each of which takes what it sends next as it
// goes. What one that failed had taken goes again on l, whose refusal is the
// caller's.
@(private)
put_shared :: proc(l:^Session,s:^store.Store,team:kai.Team_Id,repo:kai.Repo_Id,addresses:[]store.Hash) -> kai.Error {
    if len(addresses)==0 {return .None}
    if len(addresses)<SHARE_MIN || l.server=="" {return put(l,s,team,repo,addresses)}
    sh:=Share{l=l,s=s,team=team,repo=repo,addresses=addresses}
    sh.back=make([dynamic]store.Hash,l.allocator)
    defer delete(sh.back)
    progress_start(l,len(addresses))
    c:=runtime.default_context()
    c.allocator,c.logger=l.allocator,context.logger
    for _ in 0..<STREAMS-1 {
        sync.wait_group_add(&sh.done,1)
        started:=thread.create_and_start_with_poly_data(&sh,proc(sh:^Share) {
            defer kai.thread_end()
            defer sync.wait_group_done(&sh.done)
            x:Session
            if !share_open(&x,sh) {return}
            defer session_close(&x)
            took:=make([dynamic]store.Hash,sh.l.allocator)
            defer delete(took)
            if put_share(&x,sh,&took)==.None {return}
            sync.mutex_lock(&sh.lock)
            append(&sh.back,..took[:])
            sync.mutex_unlock(&sh.lock)
        },c,self_cleanup=true)
        if started==nil {sync.wait_group_done(&sh.done)}
    }
    error:=put_share(l,&sh)
    if error!=.None {sync.atomic_store(&sh.stop,true)}
    sync.wait_group_wait(&sh.done)
    if error!=.None || len(sh.back)==0 {return error}
    return put(l,s,team,repo,sh.back[:])
}

// Sends batches of a share on one connection until none is left, each noted
// in took before it goes, and waits until the server kept them.
@(private)
put_share :: proc(l:^Session,sh:^Share,took:^[dynamic]store.Hash=nil) -> kai.Error {
    p:=put_begin(l,sh.team,sh.repo) or_return
    defer kai.chunk_out_destroy(&p.out,l.allocator)
    for {
        batch,any:=share_take(sh,true)
        if !any {break}
        if took!=nil {
            if n,e:=append(took,..batch);e!=nil || n!=len(batch) {
                // Unnoted, it would be lost: it goes back whole.
                sync.mutex_lock(&sh.lock)
                append(&sh.back,..batch)
                sync.mutex_unlock(&sh.lock)
                return .Out_Of_Memory
            }
        }
        put_add(&p,sh.s,batch) or_return
    }
    // Cancelled, a share gives no more batches and is not whole.
    if l.cancel!=nil && sync.atomic_load(l.cancel) {return session_fail(l,.Unreachable)}
    return put_end(&p)
}

// --- Serving ---

// What members met and were sent, added to by every meeting: read by any thread.
Peers_Counts :: struct {
    met:i64,  // atomic: members met so far
    sent:i64, // atomic: chunks sent to them
}

// What a machine with a project open serves of it to the members its team's
// server introduces. Its thread (the one that watches the team) alone calls
// peers_hold, peers_meet and peers_stop.
Peers :: struct {
    s:^store.Store,
    identity:kai.Identity,
    toolchain:store.Hash, // nonzero only on a cache watch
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

// Tells the server, on the session that watches team, that this machine holds
// the files of revision of repo, which a member meets it to take; revision
// zero, or a checkout past PEER_CHUNKS_MAX chunks: it serves none.
peers_hold :: proc(p:^Peers,l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,revision:kai.Revision) -> kai.Error {
    if p.held==nil || p.held.revision!=revision {
        peers_let_go(p.held,p.allocator)
        p.held=nil
        if revision!={} {p.held=peers_read(p,revision)}
    }
    return holds(l,team,repo,p.held!=nil?revision:{})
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
    team:kai.Team_Id,
    meeting:Meeting,
    held:^Peers_Held,
    port:int,
}

// Meets the member an event of the watching session l introduced and serves
// it on a thread of its own, from the port l leaves from. False when this
// machine does not hold that revision, serves as many as it may or no thread
// starts: the member's download goes on without it.
peers_meet :: proc(p:^Peers,l:^Session,team:kai.Team_Id,meeting:Meeting) -> bool {
    h:=p.held
    if l.c==nil || meeting.key=={} || sync.atomic_load(&p.serving)>=PEER_SERVES {return false}
    if meeting.repo==kai.CACHE {
        if p.toolchain=={} || p.toolchain!=meeting.revision {return false}
        h=nil
    } else if h==nil || h.revision!=meeting.revision {return false}
    job,e:=new(Peer_Job,p.allocator)
    if e!=nil {return false}
    job^={p,team,meeting,h,kai.conn_port(l.c)}
    if h!=nil {sync.atomic_add(&h.users,1)}
    sync.atomic_add(&p.serving,1)
    sync.wait_group_add(&p.done,1)
    c:=runtime.default_context()
    c.allocator,c.logger=p.allocator,context.logger
    if thread.create_and_start_with_poly_data(job,peer_run,c,self_cleanup=true)==nil {
        sync.atomic_sub(&p.serving,1)
        sync.wait_group_done(&p.done)
        if h!=nil {sync.atomic_sub(&h.users,1)}
        free(job,p.allocator)
        return false
    }
    return true
}

@(private)
peer_run :: proc(job:^Peer_Job) {
    defer kai.thread_end()
    p,team,meeting,held,port:=job.p,job.team,job.meeting,job.held,job.port
    free(job,p.allocator)
    defer sync.wait_group_done(&p.done)
    defer sync.atomic_sub(&p.serving,1)
    defer peers_let_go(held,p.allocator)
    within:=held==nil?DDC_PEER_TIMEOUT:kai.MEET_SECONDS*time.Second
    deadline:=time.tick_add(time.tick_now(),within)
    c,e:=kai.conn_meet(port,{kai.address_of(meeting.ip),int(meeting.port)},p.identity,meeting.key,false,&p.stop,within)
    if e!=.None {return}
    defer kai.conn_free(c)
    sync.atomic_add(&p.counts.met,1)
    kai.conn_patience(c,RECEIVE_SLICE)
    buffer,be:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG)
    defer delete(buffer)
    out,oe:=kai.chunk_out_make(c,.Chunks,nil)
    if oe!=.None {return}
    defer kai.chunk_out_destroy(&out)
    if be!=nil {return}
    if held==nil {
        c.send_deadline=deadline
        kai.conn_patience(c,10*time.Millisecond)
        ddc_serve(p,c,team,meeting.revision,buffer,&out,deadline)
        return
    }
    for {
        free_all(context.temp_allocator)
        kind,body,ok:=kai.conn_receive(c,buffer,&p.stop,PEER_IDLE)
        if !ok || kind!=.Get || len(body)<4 {return}
        id:=u32(body[0])|u32(body[1])<<8|u32(body[2])<<16|u32(body[3])<<24
        r:=kai.Reader{data=body[4:]}
        asked:=kai.read_value(&r,kai.Team_Id)
        repo:=kai.read_value(&r,kai.Repo_Id)
        addresses:=kai.addresses_read(&r)
        if r.short || r.at!=len(r.data) || asked!=team || repo!=meeting.repo {return}
        before:=out.chunks
        // All the member may have of this store: the chunks of the checkout it was introduced for.
        served:=kai.chunks_serve(&out,id,p.s,addresses,&held.chunks)
        sync.atomic_add(&p.counts.sent,i64(out.chunks-before))
        if !served {return}
    }
}

DDC_PEER_TIMEOUT :: 1500*time.Millisecond
DDC_PEER_MAX_BYTES :: 64<<20

cache_holds :: proc(l:^Session,team:kai.Team_Id,toolchain:store.Hash) -> kai.Error {
    if l.c==nil {return .Unreachable}
    w:=body_make(team)
    kai.write_value(&w,toolchain)
    kai.write_value(&w,kai.conn_local(l.c))
    kai.write_value(&w,u16le(kai.conn_port(l.c)))
    _,e:=send(l,.Cache_Holds,&w)
    return e
}

cache_sources :: proc(l:^Session,team:kai.Team_Id,toolchain:store.Hash,wan:bool,
                      out:^[kai.SOURCES_MAX]kai.Cache_Source) -> (n:int,error:kai.Error) {
    if l.c==nil {return 0,.Unreachable}
    w:=body_make(team)
    kai.write_value(&w,toolchain)
    kai.write_value(&w,kai.conn_local(l.c))
    kai.write_value(&w,u16le(kai.conn_port(l.c)))
    kai.write_value(&w,u8(wan))
    answer:=send(l,.Cache_Sources,&w) or_return
    if len(answer)<1 || int(answer[0])>len(out) ||
       len(answer)!=1+int(answer[0])*size_of(kai.Cache_Source) {
        return 0,session_fail(l,.Corrupt)
    }
    n=int(answer[0])
    copy(slice.to_bytes(out[:n]),answer[1:])
    for x in out[:n] {
        if x.key=={} || x.port==0 || x.lan>1 || !wan && x.lan==0 {
            return 0,session_fail(l,.Corrupt)
        }
    }
    return n,.None
}

// A store can belong to several teams. Only outputs explicitly given to this team
// by this toolchain have a ref here, even if a reader guesses another key.
ddc_namespace :: proc(team:kai.Team_Id,toolchain:store.Hash) -> string {
    scope:=struct #packed {team:kai.Team_Id,toolchain:store.Hash}{team,toolchain}
    digest:=store.address_of_bytes(mem.ptr_to_bytes(&scope))
    buf:[64]u8
    return strings.concatenate({store.CACHE_PREFIX+"ddc-",store.hex(digest,&buf)},context.temp_allocator)
}

@(private)
DDC_Receive :: struct {
    remaining:int,
    requested:map[store.Hash]u32,
}

// Bound decoded bytes before chunks_take verifies BLAKE3 and writes any chunk.
@(private)
ddc_frame :: proc(d:^DDC_Receive,id:u32,bytes:[]u8) -> bool {
    r:=kai.Reader{data=bytes}
    count:=kai.read_value(&r,u16le)
    for _ in 0..<count {
        address,_,size,stored,ok:=kai.chunk_sent(&r)
        if !ok || d.requested[address]!=id {return false}
        delete_key(&d.requested,address)
        d.remaining-=max(size,len(stored))
        if d.remaining<0 {return false}
    }
    return !r.short && r.at==len(bytes)
}

cache_peer_open :: proc(x,l:^Session,source:kai.Cache_Source,deadline:time.Tick,peers_left:int) -> kai.Error {
    left:=time.tick_diff(time.tick_now(),deadline)
    if left<=0 || l.c==nil || source.key=={} || peers_left<=0 {return .Unreachable}
    // A silent candidate must leave time to meet the remaining producers.
    left/=time.Duration(peers_left)
    c:=kai.conn_meet(kai.conn_port(l.c),{kai.address_of(source.ip),int(source.port)},
                     l.identity,source.key,true,l.cancel,left) or_return
    session_of(x,c,l.cancel,l.allocator) or_return
    x.deadline=deadline
    c.send_deadline=deadline
    kai.conn_patience(c,10*time.Millisecond)
    x.ddc=new(DDC_Receive,context.temp_allocator)
    if x.ddc==nil {session_close(x);return .Out_Of_Memory}
    x.ddc.remaining=DDC_PEER_MAX_BYTES
    x.ddc.requested=make(map[store.Hash]u32,context.temp_allocator)
    return .None
}

// One bounded Cache_Get grants access only to the chunks reachable from its hits.
@(private)
ddc_serve :: proc(p:^Peers,c:^kai.Conn,team:kai.Team_Id,toolchain:store.Hash,
                  buffer:[]u8,out:^kai.Chunk_Out,deadline:time.Tick) {
    allowed:=make(map[store.Hash]struct{},context.temp_allocator)
    namespace:=ddc_namespace(team,toolchain)
    remaining:=DDC_PEER_MAX_BYTES
    for first:=true;;first=false {
        if sync.atomic_load(&p.stop) {return}
        kind,body,ok:=kai.conn_receive(c,buffer,&p.stop,DDC_PEER_TIMEOUT,deadline)
        if !ok || len(body)<4 {return}
        r:=kai.Reader{data=body}
        id:=u32(kai.read_value(&r,u32le))
        if kai.read_value(&r,kai.Team_Id)!=team {return}
        if first {
            if kind!=.Cache_Get {return}
            keys:=kai.addresses_read(&r)
            // A shader goes only from the server, which knows who made it.
            if kai.read_value(&r,u8)!=0 || r.short || r.at!=len(body) {return}
            outputs,e:=make([]store.Hash,len(keys),context.temp_allocator)
            if e!=nil {return}
            chunks:=make([dynamic]store.Hash,context.temp_allocator)
            name:[64]u8
            for key,i in keys {
                if time.tick_since(deadline)>=0 || sync.atomic_load(&p.stop) {return}
                a,err:=store.ref_get(p.s,namespace,store.hex(key,&name))
                if err!=.None {continue}
                if kai.object_chunks(p.s,a,out.scratch,&allowed,&chunks)!=.None {return}
                if len(allowed)>PEER_CHUNKS_MAX {return}
                outputs[i]=a
            }
            if !kai.conn_send(c,.Ok,body[:4],slice.to_bytes(outputs)) {return}
            continue
        }
        if kind!=.Get || kai.read_value(&r,kai.Repo_Id)!=kai.CACHE {return}
        addresses:=kai.addresses_read(&r)
        if r.short || r.at!=len(body) {return}
        for a in addresses {
            if a not_in allowed || time.tick_since(deadline)>=0 {return}
            frame,_,size,e:=store.chunk_read_frame(p.s,a,out.scratch)
            if e!=.None {return}
            remaining-=max(size,len(frame))
            if remaining<0 {return}
        }
        before:=out.chunks
        if !kai.chunks_serve(out,id,p.s,addresses,&allowed) {return}
        sync.atomic_add(&p.counts.sent,i64(out.chunks-before))
    }
}
