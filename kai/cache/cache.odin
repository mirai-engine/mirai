// The shared cache of a team. Only a matching toolchain asks online producers
// first. The hosted cache keeps the first output a key is given. Whoever
// uses it loses nothing when the server is away: a miss is built here, an
// output given waits in a bounded queue that a thread of its own sends, and
// a server that does not answer is asked again only after a wait that doubles
// with each try that fails, up to BACKOFF_MAX. One that answers slower than
// building here takes is asked nothing for a while (Speed).
package kai_cache

import "base:runtime"
import "core:crypto"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:store"

BACKOFF_MIN :: time.Second       // the first wait after the server did not answer
BACKOFF_MAX :: 2*time.Minute     // the longest
GIVE_QUEUE :: 256                // outputs given that wait to be sent; one more is not shared

SLOW_AFTER :: 60*time.Millisecond // an answer of the server is slow when a key of it takes more
SLOW_CALLS :: 3                   // slow answers in a row until it is asked nothing
SLOW_COOLDOWN :: 30*time.Second   // for how long, until one ask tries it again
// Bringing an output takes some trips to the server, so it is slow only when it
// takes SLOW_BODY times what an answer may and brings under SLOW_RATE bytes a second.
SLOW_BODY :: 4
SLOW_RATE :: 1<<20

// One connection to the team's server.
Line :: struct {
    l:remote.Session,
    connected:bool,
    dials:int,             // tries to connect since the client opened
}

// An output given to the team, which the queue's thread sends.
@(private)
Give :: struct {
    s:^store.Store,
    key,output:store.Hash,
    space:Space,
    served:bool,  // its ref for peers is set, or it has none
}

Client :: struct {
    options:Options,
    watcher:^thread.Thread,
    wake:sync.Cond, // ends watch backoff on close
    stop:bool, // atomic, wakes the DDC watch
    advertised:bool, // atomic, registered on a live watch
    counts:remote.Peers_Counts,
    machine:^remote.Machine,
    team:kai.Team_Id,
    lock:sync.Mutex,     // of ask: one request at a time
    ask:Line,            // what fetch asks on
    taken:int,           // outputs taken from the server since it opened; under lock
    speed:Speed,         // of the hosted cache; under lock
    skipped:int,         // atomic: keys not asked for while the server was too slow
    refused:int,         // atomic: keys and outputs a Space keeps from the team: of a GPU, or code where it holds none
    given:int,           // atomic: outputs the server keeps that this client gave it
    dropped:int,         // atomic: outputs given that were not sent: the queue was full or the server away
    bearer:bool,         // it asks with a token of the team, not as a member
    server:string,       // a bearer's: where the team is, of the machine's allocator
    secret:[32]u8,       // a bearer's token
    // The queue of what give took, sent on a line and a thread of its own.
    give_lock:sync.Mutex, // of what follows
    queue:[GIVE_QUEUE]Give,
    head,count:int,
    sending:bool,        // the thread holds one it took from the queue
    closing:bool,
    ready:sync.Cond,     // something was queued, or the client closes
    idle:sync.Cond,      // the queue emptied and nothing is being sent
    worker:^thread.Thread,
    send:Line,           // the thread's own
    // When the server may be dialed again, for both lines: one server, one wait.
    away_lock:sync.Mutex,
    backoff:time.Duration, // the wait after the last dial that failed; 0: the server answered last
    retry:time.Tick,       // no dial before this while backoff is not 0
}

client_open :: proc(c:^Client,machine:^remote.Machine,team:kai.Team_Id,options:Options={}) {
    c^={machine=machine,team=team}
    peers_start(c,options)
}

// A client that bears a token of a team (kai team token) instead of being a
// member of it: a build machine's, which takes and gives what the token's
// scopes allow. false when text is no token.
client_open_token :: proc(c:^Client,machine:^remote.Machine,text:string,options:Options={}) -> bool {
    server,team,secret,ok:=remote.token_parse(text,remote.TOKEN_MARK)
    if !ok {return false}
    kept,e:=strings.clone(server,machine.allocator)
    if e!=nil {return false}
    c^={machine=machine,team=team,bearer=true,server=kept,secret=secret}
    peers_start(c,options)
    return true
}

// Sends what waits in the queue, then ends the client.
client_close :: proc(c:^Client) {
    sync.atomic_store(&c.stop,true)
    sync.mutex_lock(&c.give_lock)
    sync.cond_broadcast(&c.wake)
    sync.mutex_unlock(&c.give_lock)
    if c.watcher!=nil {
        thread.join(c.watcher)
        thread.destroy(c.watcher)
        c.watcher=nil
    }
    drain(c)
    sync.mutex_lock(&c.give_lock)
    c.closing=true
    sync.cond_broadcast(&c.ready)
    worker:=c.worker
    sync.mutex_unlock(&c.give_lock)
    if worker!=nil {
        thread.join(worker)
        thread.destroy(worker)
    }
    sync.mutex_lock(&c.lock)
    if c.ask.connected {remote.session_close(&c.ask.l)}
    if c.send.connected {remote.session_close(&c.send.l)}
    c.ask.connected,c.send.connected=false,false
    if c.bearer {delete(c.server,c.machine.allocator)}
    c.server=""
    crypto.zero_explicit(&c.secret,size_of(c.secret))
    sync.mutex_unlock(&c.lock)
}

// Waits until every output given was sent or let go.
drain :: proc(c:^Client) {
    sync.mutex_lock(&c.give_lock)
    defer sync.mutex_unlock(&c.give_lock)
    for c.count>0 || c.sending {sync.cond_wait(&c.idle,&c.give_lock)}
}

// A session on line to the team's server, opened when it has none: false while
// the wait after a dial that failed lasts, and when this dial fails too,
// which doubles the wait.
@(private)
reach :: proc(c:^Client,line:^Line) -> bool {
    if line.connected {return true}
    sync.mutex_lock(&c.away_lock)
    waits:=c.backoff>0 && time.tick_diff(time.tick_now(),c.retry)>0
    sync.mutex_unlock(&c.away_lock)
    if waits {return false}
    line.dials+=1
    server:=c.server
    e:kai.Error
    if !c.bearer {server,e=remote.machine_server(c.machine,c.team)}
    if e==.None {
        e=remote.session_open(&line.l,server,c.machine.identity,c.machine.cancel,c.machine.allocator)
    }
    if e==.None && c.bearer {
        if _,e=remote.token_use(&line.l,c.team,c.secret);e!=.None {remote.session_close(&line.l)}
    }
    if e!=.None {
        away(c)
        return false
    }
    line.connected=true
    sync.mutex_lock(&c.away_lock)
    c.backoff=0
    sync.mutex_unlock(&c.away_lock)
    return true
}

// The server did not answer: it is dialed again after a wait twice the
// last, BACKOFF_MIN the first time.
@(private)
away :: proc(c:^Client) {
    sync.mutex_lock(&c.away_lock)
    defer sync.mutex_unlock(&c.away_lock)
    c.backoff=c.backoff==0?BACKOFF_MIN:min(2*c.backoff,BACKOFF_MAX)
    c.retry=time.tick_add(time.tick_now(),c.backoff)
}

// Whether a request that ended with e is asked again on a new session: the
// one it was asked on was open before it (held), so a server that let an idle
// session go is dialed once more. A server that does not answer or answers
// what does not parse is asked nothing until its wait passed.
@(private)
lost :: proc(c:^Client,line:^Line,e:kai.Error,held:bool) -> (again:bool) {
    if e!=.Unreachable && e!=.Corrupt {return false}
    remote.session_close(&line.l)
    line.connected=false
    if e==.Unreachable && held {return true}
    away(c)
    return false
}


// How fast the hosted cache is: after some slow answers in a row it is off, and
// nothing is asked of it until its wait passed. The first ask after it tries it
// again: a fast one turns it on, a slow one off for as long again.
Speed :: struct {
    slow:int,        // slow answers in a row
    off:bool,
    until:time.Tick, // while off, nothing is asked before it
}

@(private)
speed_allows :: proc "contextless" (v:Speed,now:time.Tick) -> bool {
    return !v.off || time.tick_diff(now,v.until)<=0
}

@(private)
speed_note :: proc "contextless" (v:^Speed,options:Options,slow:bool,now:time.Tick) {
    if !slow {
        v^={}
        return
    }
    v.slow+=1
    if !v.off && v.slow<(options.slow_calls>0?options.slow_calls:SLOW_CALLS) {return}
    v.off=true
    v.until=time.tick_add(now,options.slow_cooldown>0?options.slow_cooldown:SLOW_COOLDOWN)
}

// Whether the server took too long: answer to say what it has of keys, body to
// bring outputs of bytes. Per key and per output, since many asked together wait once.
@(private)
speed_slow :: proc "contextless" (options:Options,keys:int,answer:time.Duration,outputs:int,bytes:u64,body:time.Duration) -> bool {
    limit:=options.slow_after==0?SLOW_AFTER:options.slow_after
    if limit<0 {return false}
    if answer/time.Duration(max(keys,1))>limit {return true}
    return outputs>0 && body/time.Duration(outputs)>SLOW_BODY*limit && f64(bytes)<SLOW_RATE*time.duration_seconds(body)
}

// answered: the server said which keys it holds, and outputs holds those that came whole
// and that space and accept, asked by the place of a key in indices, take.
@(private)
take :: proc(c:^Client,into:^store.Store,keys:[]store.Hash,outputs:[]store.Hash,space:Space,accept:Accept,user:rawptr,indices:[]int) -> (answered:bool,error:kai.Error) {
    began:=time.tick_now()
    remote.cache_get(&c.ask.l,c.team,keys,outputs,shader=space_trusted(space)) or_return
    answer:=time.tick_since(began)
    scratch:=kai.scratch_make()
    held:=make([dynamic]store.Hash,context.temp_allocator)
    for o in outputs {
        if o!={} && !kai.object_whole(into,o,scratch) {append(&held,o)}
    }
    began=time.tick_now()
    e:=remote.fetch_objects(&c.ask.l,into,kai.CACHE,held[:],cache=c.team)
    body:=time.tick_since(began)
    bytes:u64
    for o in held {
        object,oe:=store.object_open(into,o)
        if oe!=.None {continue}
        bytes+=store.object_size(&object)
        store.object_close(&object)
    }
    speed_note(&c.speed,c.options,speed_slow(c.options,len(keys),answer,len(held),bytes,body),time.tick_now())
    // An output the server names and does not bring whole is one it has none of.
    if e!=.None {
        for &o in outputs {
            if o!={} && !kai.object_whole(into,o,scratch) {o={}}
        }
    }
    for &o,i in outputs {
        if o=={} {continue}
        code,read:=object_code(into,o)
        if !read || !space_takes(space,code) || accept!=nil && !accept(user,indices!=nil?indices[i]:i,into,o) {
            o={}
            sync.atomic_add(&c.refused,1)
            continue
        }
        c.taken+=1
    }
    return true,e==.Missing?.None:e
}

// Gives the team output, an object whole in s, as what key builds, and returns
// at once: a thread of the client sends it, so no build waits on the server.
// s stays open until the client closes. false when it was not taken: the
// queue holds GIVE_QUEUE already, or the client closes. An output of a trusted
// space, code that readers run (Options.allow_shader_write), goes to the hosted
// cache alone, under keys of its own there, and is refused of who may not write
// it. One that does not read, or is code its space does not take, is refused
// here as fetch refuses it there: no peer and no server is ever given it.
give :: proc(c:^Client,s:^store.Store,key,output:store.Hash,space:=Space.Data) -> bool {
    if space!=.Device && space_trusted(space) && !c.options.allow_shader_write {return false}
    if code,read:=object_code(s,output);!read || !space_takes(space,code) {
        sync.atomic_add(&c.refused,1)
        return false
    }
    sync.mutex_lock(&c.give_lock)
    defer sync.mutex_unlock(&c.give_lock)
    if c.closing || c.count==GIVE_QUEUE {
        sync.atomic_add(&c.dropped,1)
        return false
    }
    if c.worker==nil {
        // Its own temporary allocator: the caller's is not to be shared or freed.
        x:=runtime.default_context()
        x.allocator,x.logger=c.machine.allocator,context.logger
        c.worker=thread.create_and_start_with_poly_data(c,give_run,x)
        if c.worker==nil {
            sync.atomic_add(&c.dropped,1)
            return false
        }
    }
    c.queue[(c.head+c.count)%GIVE_QUEUE]={s=s,key=key,output=output,space=space}
    c.count+=1
    sync.cond_signal(&c.ready)
    return true
}

// The thread of the queue: sends each output given, in order, until the
// client closes. While the server is away, what waits is let go.
@(private)
give_run :: proc(c:^Client) {
    defer kai.thread_end()
    for {
        free_all(context.temp_allocator)
        sync.mutex_lock(&c.give_lock)
        for c.count==0 && !c.closing {sync.cond_wait(&c.ready,&c.give_lock)}
        if c.count==0 {
            sync.mutex_unlock(&c.give_lock)
            return
        }
        g:=c.queue[c.head]
        serves:=peers_serve(c,g.s)
        c.head=(c.head+1)%GIVE_QUEUE
        c.count-=1
        c.sending=true
        sync.mutex_unlock(&c.give_lock)
        if len(serves)>0 {store.refs_set(g.s,serves)}
        if send(c,g) {sync.atomic_add(&c.given,1)} else {sync.atomic_add(&c.dropped,1)}
        sync.mutex_lock(&c.give_lock)
        c.sending=false
        if c.count==0 {sync.cond_broadcast(&c.idle)}
        sync.mutex_unlock(&c.give_lock)
    }
}

// The refs by which peers are given what waits in the queue from s, to be set in
// one commit; give_lock is held. Without a trusted output: peers get none.
@(private)
peers_serve :: proc(c:^Client,s:^store.Store) -> []store.Ref_Set {
    if c.options.toolchain=={} || c.options.metered || c.queue[c.head].served {return nil}
    namespace:=remote.ddc_namespace(c.team,c.options.toolchain)
    sets:=make([dynamic]store.Ref_Set,0,c.count,context.temp_allocator)
    for i in 0..<c.count {
        g:=&c.queue[(c.head+i)%GIVE_QUEUE]
        if g.served || space_trusted(g.space) || g.s!=s {continue}
        name:[64]u8
        if _,full:=append(&sets,store.Ref_Set{namespace,strings.clone(store.hex(g.key,&name),context.temp_allocator),g.output});full!=nil {break}
        g.served=true
    }
    return sets[:]
}

// Sends one output given: its chunks the server lacks, then its key.
@(private)
send :: proc(c:^Client,g:Give) -> bool {
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    if kai.object_chunks(g.s,g.output,kai.scratch_make(),nil,&chunks)!=.None {return false}
    line:=&c.send
    for {
        held:=line.connected
        if !reach(c,line) {return false}
        lacking,e:=remote.missing(&line.l,kai.CACHE,chunks[:],cache=c.team)
        if e==.None && len(lacking)>0 {e=remote.put(&line.l,g.s,kai.CACHE,lacking,cache=c.team)}
        if e==.None {_,e=remote.cache_put(&line.l,c.team,g.key,g.output,shader=space_trusted(g.space))}
        if e==.None {return true}
        if !lost(c,line,e,held) {return false}
    }
}

Options :: struct {
    toolchain:store.Hash, // zero means no peer-compatible format
    metered:bool,
    wan_peers:bool,
    // It may give the team shaders and programs, which readers run: an admin of
    // the team or a build token, as whoever opens the client knows.
    allow_shader_write:bool,
    slow_after:time.Duration,    // 0: SLOW_AFTER; negative: no answer is slow
    slow_calls:int,              // 0: SLOW_CALLS
    slow_cooldown:time.Duration, // 0: SLOW_COOLDOWN
}

@(private)
peers_start :: proc(c:^Client,options:Options) {
    enabled :: proc(name:string) -> bool {
        value,_:=os.lookup_env(name,context.temp_allocator)
        return value=="1"
    }
    c.options=options
    if options.toolchain=={} {return}
    c.options.wan_peers||=enabled(kai.ENV+"DDC_WAN")
    c.options.metered||=enabled(kai.ENV+"DDC_METERED") || enabled(kai.ENV+"DDC_NO_SERVE")
    if c.options.metered {return}
    x:=runtime.default_context()
    x.allocator,x.logger=c.machine.allocator,context.logger
    c.watcher=thread.create_and_start_with_poly_data(c,watch_run,x)
}

@(private)
watch_run :: proc(c:^Client) {
    defer kai.thread_end()
    backoff:=BACKOFF_MIN
    for !sync.atomic_load(&c.stop) {
        free_all(context.temp_allocator)
        if watch_once(c) {backoff=BACKOFF_MIN}
        sync.mutex_lock(&c.give_lock)
        if !sync.atomic_load(&c.stop) {
            sync.cond_wait_with_timeout(&c.wake,&c.give_lock,backoff)
        }
        sync.mutex_unlock(&c.give_lock)
        backoff=min(BACKOFF_MAX,backoff*2)
    }
}

@(private)
watch_once :: proc(c:^Client) -> bool {
    l:remote.Session
    server:=c.server
    if !c.bearer {server,_=remote.machine_server(c.machine,c.team)}
    if remote.session_open(&l,server,c.machine.identity,&c.stop,c.machine.allocator)!=.None {
        return false
    }
    defer remote.session_close(&l)
    if c.bearer {
        if _,e:=remote.token_use(&l,c.team,c.secret);e!=.None {return false}
    }
    if remote.watch(&l,c.team)!=.None {return false}
    p:remote.Peers
    remote.peers_init(&p,c.machine.store,c.machine.identity,&c.counts,c.machine.allocator)
    defer remote.peers_stop(&p)
    p.toolchain=c.options.toolchain
    defer sync.atomic_store(&c.advertised,false)
    announce:=true
    for !sync.atomic_load(&c.stop) {
        free_all(context.temp_allocator)
        if announce {
            e:=remote.cache_holds(&l,c.team,p.toolchain)
            if e!=.None && e!=.Unauthorized {return false}
            sync.atomic_store(&c.advertised,e==.None)
        }
        event,e:=remote.event_wait(&l,remote.RECEIVE_SLICE)
        if e!=.None {break}
        announce=event.kind==.Team || event.lost
        if event.kind==.Meet && event.team==c.team && sync.atomic_load(&c.advertised) {
            remote.peers_meet(&p,&l,c.team,event.meet)
        }
    }
    return true
}

// An additional application check before an output, of a peer or of the server, is made visible.
Accept :: #type proc(user:rawptr,index:int,s:^store.Store,output:store.Hash) -> bool

// Missing outputs remain zero. Keep each verified hit even if another source drops.
// False, and nothing is asked, while the server is too slow (Speed) and in the space of
// a device. Those of a trusted space are asked of the hosted cache alone, which gives
// only what it was given as one, never of a peer. An output space does not take, or
// accept refuses, is one there is none of, whoever gave it.
fetch :: proc(c:^Client,into:^store.Store,keys,outputs:[]store.Hash,
              accept:Accept=nil,user:rawptr=nil,space:=Space.Data) -> bool {
    if len(outputs)!=len(keys) || into==nil {return false}
    sync.mutex_lock(&c.lock)
    defer sync.mutex_unlock(&c.lock)
    for &o in outputs {o={}}
    if len(keys)==0 {return true}
    if space==.Device {
        sync.atomic_add(&c.refused,len(keys))
        return false
    }
    if !speed_allows(c.speed,time.tick_now()) {
        sync.atomic_add(&c.skipped,len(keys))
        return false
    }
    if c.options.toolchain=={} || space_trusted(space) {return hosted(c,into,keys,outputs,space,accept,user)}
    if !reach(c,&c.ask) {return false}
    l:=&c.ask.l
    deadline:=time.tick_add(time.tick_now(),remote.DDC_PEER_TIMEOUT)
    sources:[kai.SOURCES_MAX]kai.Cache_Source
    kai.conn_patience(l.c,10*time.Millisecond)
    l.deadline=deadline
    n,e:=remote.cache_sources(l,c.team,c.options.toolchain,c.options.wan_peers,&sources)
    l.deadline={}
    kai.conn_patience(l.c,remote.RECEIVE_SLICE)
    if e==.Unreachable || e==.Corrupt {
        remote.session_close(l)
        c.ask.connected=false
    }
    if n==0 {return hosted(c,into,keys,outputs,space,accept,user)}
    pending,pe:=make([]store.Hash,len(keys),context.temp_allocator)
    found,fe:=make([]store.Hash,len(keys),context.temp_allocator)
    indices,ie:=make([]int,len(keys),context.temp_allocator)
    if pe!=nil || fe!=nil || ie!=nil {return hosted(c,into,keys,outputs,space,accept,user)}
    for i in 0..=n {
        count:=0
        for key,k in keys {
            if outputs[k]!={} {continue}
            pending[count],indices[count],found[count]=key,k,{}
            count+=1
        }
        if count==0 {return true}
        if i==n || time.tick_since(deadline)>=0 {
            ok:=hosted(c,into,pending[:count],found[:count],space,accept,user,indices[:count])
            if ok {for a,j in found[:count] {outputs[indices[j]]=a}}
            return ok || count<len(keys)
        }
        count=min(count,kai.WANT_MAX)
        x:remote.Session
        if remote.cache_peer_open(&x,l,sources[i],deadline,n-i)!=.None {continue}
        defer remote.session_close(&x)
        if remote.cache_get(&x,c.team,pending[:count],found[:count])!=.None {continue}
        hits:=make([dynamic]store.Hash,context.temp_allocator)
        for a in found[:count] {if a!={} {append(&hits,a)}}
        if len(hits)==0 || remote.fetch_objects(&x,into,kai.CACHE,hits[:],cache=c.team)!=.None {continue}
        for a,j in found[:count] {
            if time.tick_since(deadline)>=0 {break}
            k:=indices[j]
            if a=={} || !peer_output(into,a,x.raw) {continue}
            if accept!=nil && !accept(user,k,into,a) {continue}
            outputs[k]=a
            c.taken+=1
        }
    }
    return false
}

@(private)
hosted :: proc(c:^Client,into:^store.Store,keys,outputs:[]store.Hash,space:Space,accept:Accept,user:rawptr,indices:[]int=nil) -> bool {
    for {
        held:=c.ask.connected
        if !reach(c,&c.ask) {return false}
        answered,e:=take(c,into,keys,outputs,space,accept,user,indices)
        if e==.None {return true}
        if !lost(c,&c.ask,e,held) {return answered}
    }
}

// Check the complete object, including node levels and sizes, even when some
// chunks were local. A native object's header lives in the root metadata.
@(private)
peer_output :: proc(s:^store.Store,a:store.Hash,scratch:[]u8) -> bool {
    o,e:=store.object_open(s,a)
    if e!=.None {return false}
    defer store.object_close(&o)
    size:=store.object_size(&o)
    if size>remote.DDC_PEER_MAX_BYTES || len(scratch)==0 {return false}
    if executable(store.object_meta(&o)) {return false}
    for at:=u64(0);at<size; {
        part:=scratch[:min(u64(len(scratch)),size-at)]
        if store.object_read(&o,at,part)!=.None || at==0 && executable(part) {return false}
        at+=u64(len(part))
    }
    return true
}

@(private)
executable :: proc(header:[]u8) -> bool {return code_of(header)!=.None}
