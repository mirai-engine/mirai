package hub

import "core:log"
import "core:mem"
import "core:net"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:store"

// The scrub of a running server: a pass every SCRUB_SECONDS checks a share of
// --scrub-gb-hour of the chunks of every store it keeps against their
// addresses, each store from where its last pass stopped. A damaged copy gets
// a tombstone, so it is never served (store.scrub). A chunk of a repository is
// then asked of the members online that hold a revision of it whole (Holds),
// whose checkouts are what they serve: the server meets each as a download
// meets a source and takes what it brings, checked against its address. What
// no member brings stays missing, said in the server's log, and a verify
// names what it broke. A chunk of a cache is not asked for: a key whose
// output is not whole is set again by the next machine that builds it.

SCRUB_SECONDS :: 60      // between the passes of a running server's scrub
SCRUB_GB_HOUR :: 50      // what --scrub-gb-hour is when not given
HEAL_WAIT :: 5*time.Second // a member silent this long after a request brings nothing more

// What a pass of the scrub did.
Scrubbed :: struct {
    chunks:int,
    bytes:i64,
    damaged:int,  // copies tombstoned
    healed:int,   // of them, brought again whole from a member
    unhealed:int, // of those of repositories, brought by none
}

// Checks about budget bytes of chunks across the stores the server keeps,
// split evenly, then heals what was damaged. One pass at a time: the scrub's
// thread, or a test.
server_scrub :: proc(sv:^Server,budget:i64) -> (x:Scrubbed) {
    places,_:=stores_kept(sv)
    if len(places)==0 || budget<=0 {return}
    share:=max(budget/i64(len(places)),1)
    for p in places {
        if sync.atomic_load(&sv.stopping) {return}
        k,_:=store_take(sv,p.org,p.repo)
        if k==nil {continue}
        damaged:=make([dynamic]store.Hash,context.temp_allocator)
        result,e:=store.scrub(&k.s,share,{damaged=&damaged})
        if e==.None {
            x.chunks+=result.chunks
            x.bytes+=result.bytes
            x.damaged+=len(damaged)
            if len(damaged)>0 && p.repo!=kai.CACHE {
                healed:=heal(sv,p.org,p.repo,k,damaged[:])
                x.healed+=healed
                x.unhealed+=len(damaged)-healed
                if healed<len(damaged) {
                    org,repo:=p.org,p.repo
                    names:[2][32]u8
                    log.warnf("kai serve: %d damaged chunks of repository %s of org %s were brought by no member: they are missing until a member that holds them pushes again; mirai kai serve --verify names what they break",
                        len(damaged)-healed,kai.hex_text(repo[:],names[0][:]),kai.hex_text(org[:],names[1][:]))
                }
            }
        }
        store_done(sv,k)
    }
    sync.atomic_add(&sv.counts.scrubbed,u64(x.chunks))
    sync.atomic_add(&sv.counts.damaged,u64(x.damaged))
    sync.atomic_add(&sv.counts.healed,u64(x.healed))
    return
}

// A member online that holds a revision of a repository whole.
@(private="file")
Holder :: struct {
    slot:int,
    c:^kai.Conn,
    key:kai.Key,
    seen:net.Endpoint,   // where the server sees its connection come from
    here:[4]u8,          // the server's address that connection reaches
    revision:kai.Revision,
}

// What a Meet event says, as kai/remote reads it (Meeting).
@(private="file")
Meet_Body :: struct #packed {
    key:kai.Key,
    ip:[4]u8,
    port:u16le,
    repo:kai.Repo_Id,
    revision:kai.Revision,
}

// Brings the chunks at damaged again into the store of k, a repository of
// org, from the members that hold a revision of it, until none lacks: how
// many came.
@(private)
heal :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id,k:^Kept,damaged:[]store.Hash) -> (healed:int) {
    holders:=make([dynamic]Holder,context.temp_allocator)
    sync.mutex_lock(&sv.lock)
    for x,i in sv.slots {
        if len(holders)==kai.SOURCES_MAX {break}
        if !x.open || !x.watching || x.watch_org!=org || x.c==nil || x.meet_port==0 || x.holds=={} || x.holds_repo!=repo {continue}
        append(&holders,Holder{slot=i,c=x.c,key=x.c.peer,seen=x.c.remote,here=kai.conn_local(x.c),revision=x.holds})
    }
    sync.mutex_unlock(&sv.lock)
    lacking:=make([dynamic]store.Hash,context.temp_allocator)
    for h in holders {
        clear(&lacking)
        for a in damaged {
            if !store.chunk_has(&k.s,a) {append(&lacking,a)}
        }
        if len(lacking)==0 {break}
        heal_from(sv,org,repo,k,h,lacking[:])
    }
    store.commit(&k.s)
    for a in damaged {
        if store.chunk_has(&k.s,a) {healed+=1}
    }
    return
}

// Meets one holder and takes from it what it brings of lacking.
@(private="file")
heal_from :: proc(sv:^Server,org:kai.Org_Id,repo:kai.Repo_Id,k:^Kept,h:Holder,lacking:[]store.Hash) {
    // The port this end meets from: one the system gives, let go at once and bound again by the meeting.
    any,ce:=net.create_socket(.IP4,.TCP)
    if ce!=nil {return}
    probe:=any.(net.TCP_Socket)
    bound:net.Endpoint
    if net.bind(probe,{net.IP4_Any,0})==nil {bound,_=net.bound_endpoint(probe)}
    net.close(probe)
    if bound.port==0 {return}
    body:=Meet_Body{key=sv.identity.key,ip=h.here,port=u16le(bound.port),repo=repo,revision=h.revision}
    sync.mutex_lock(&sv.lock)
    x:=&sv.slots[h.slot]
    told:=x.c==h.c && event_put(x,.Meet,mem.ptr_to_bytes(&body))
    sync.mutex_unlock(&sv.lock)
    if !told {return}
    c,e:=kai.conn_meet(bound.port,h.seen,sv.identity,h.key,true,&sv.stopping)
    if e!=.None {return}
    defer kai.conn_free(c)
    kai.conn_patience(c,RECEIVE_SLICE)
    raw,re:=make([]u8,store.CHUNK_MAX)
    buffer,be:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG)
    defer delete(raw)
    defer delete(buffer)
    if re!=nil || be!=nil {return}
    for at:=0;at<len(lacking);at+=kai.WANT_MAX {
        part:=lacking[at:min(len(lacking),at+kai.WANT_MAX)]
        w:=kai.writer_make(context.temp_allocator)
        kai.write_value(&w,u32le(1))
        kai.write_value(&w,org)
        kai.write_value(&w,repo)
        kai.addresses_write(&w,part)
        if !kai.conn_send(c,.Get,w.data[:]) {return}
        for {
            kind,reply,ok:=kai.conn_receive(c,buffer,&sv.stopping,HEAL_WAIT)
            if !ok || len(reply)<4 {return}
            r:=kai.Reader{data=reply[4:]}
            #partial switch kind {
            case .Chunks:
                // What is not what its address says ends the meeting, and nothing of it is kept.
                if _,_,te:=kai.chunks_take(&k.s,&r,raw);te!=.None {return}
                continue
            case .Lack: continue
            case .Ok:
            case: return
            }
            break
        }
    }
}

// Starts the thread of the scrub: every SCRUB_SECONDS, a pass of its share
// of --scrub-gb-hour, until the server stops.
@(private)
scrub_start :: proc(sv:^Server) {
    if sv.options.scrub<=0 {return}
    sv.scrubber=thread.create_and_start_with_poly_data(sv,proc(sv:^Server) {
        defer kai.thread_end()
        for {
            for waited:=time.Duration(0);waited<SCRUB_SECONDS*time.Second;waited+=RECEIVE_SLICE {
                if sync.atomic_load(&sv.stopping) {return}
                time.sleep(RECEIVE_SLICE)
            }
            free_all(context.temp_allocator)
            server_scrub(sv,sv.options.scrub*SCRUB_SECONDS/3600)
        }
    },server_context(sv))
}

@(private)
scrub_stop :: proc(sv:^Server) {
    if sv.scrubber==nil {return}
    thread.join(sv.scrubber)
    thread.destroy(sv.scrubber)
    sv.scrubber=nil
}
