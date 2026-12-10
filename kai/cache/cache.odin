// The shared cache of an org, as a machine uses it: what a key builds, kept
// on the org's server apart from its repositories, so a build one machine
// made no other makes again. It knows nothing of what a key or an output is:
// a key is 32 bytes its user derives from what the build was asked, an output
// is an object of the store. The first output a key is given stands
// (kai/hub), so every machine that asks a key takes the same bytes. Whoever
// uses it loses nothing when the server is away: a miss is built here, an
// output given waits in a bounded queue that a thread of its own sends, and
// a server that does not answer is asked again only after a wait that doubles
// with each try that fails, up to BACKOFF_MAX.
package kai_cache

import "base:runtime"
import "core:crypto"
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

// One connection to the org's server.
Line :: struct {
    l:remote.Session,
    connected:bool,
    dials:int,             // tries to connect since the client opened
}

// An output given to the org, which the queue's thread sends.
@(private)
Give :: struct {
    s:^store.Store,
    key,output:store.Hash,
}

Client :: struct {
    team:^remote.Team,
    org:kai.Org_Id,
    lock:sync.Mutex,     // of ask: one request at a time
    ask:Line,            // what fetch asks on
    taken:int,           // outputs taken from the server since it opened; under lock
    given:int,           // atomic: outputs the server keeps that this client gave it
    dropped:int,         // atomic: outputs given that were not sent: the queue was full or the server away
    bearer:bool,         // it asks with a token of the org, not as a member
    server:string,       // a bearer's: where the org is, of the team's allocator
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

client_open :: proc(c:^Client,team:^remote.Team,org:kai.Org_Id) {
    c^={team=team,org=org}
}

// A client that bears a token of an org (mirai kai org token) instead of being a
// member of it: a build machine's, which takes and gives what the token's
// scopes allow. false when text is no token.
client_open_token :: proc(c:^Client,team:^remote.Team,text:string) -> bool {
    server,org,secret,ok:=remote.invite_parse(text,remote.TOKEN_MARK)
    if !ok {return false}
    kept,e:=strings.clone(server,team.allocator)
    if e!=nil {return false}
    c^={team=team,org=org,bearer=true,server=kept,secret=secret}
    return true
}

// Sends what waits in the queue, then ends the client.
client_close :: proc(c:^Client) {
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
    if c.bearer {delete(c.server,c.team.allocator)}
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

// A session on line to the org's server, opened when it has none: false while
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
    if !c.bearer {_,server,e=remote.team_org(c.team,c.org)}
    if e==.None {e=remote.session_open(&line.l,server,c.team.identity,c.team.cancel,c.team.allocator)}
    if e==.None && c.bearer {
        if _,e=remote.token_use(&line.l,c.org,c.secret);e!=.None {remote.session_close(&line.l)}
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

// The output each key builds, into outputs, brought whole into the store
// into: zero for a key the server has none of, or whose output did not come
// whole, while the others that did stand. ok false when the server was not
// asked or failed before it answered which keys it holds, so nothing is
// known of them.
fetch :: proc(c:^Client,into:^store.Store,keys:[]store.Hash,outputs:[]store.Hash) -> (ok:bool) {
    sync.mutex_lock(&c.lock)
    defer sync.mutex_unlock(&c.lock)
    for {
        held:=c.ask.connected
        if !reach(c,&c.ask) {return false}
        answered,e:=take(c,into,keys,outputs)
        if e==.None {return true}
        if !lost(c,&c.ask,e,held) {return answered}
    }
}

// answered: the server said which keys it holds, and outputs holds those that came whole.
@(private)
take :: proc(c:^Client,into:^store.Store,keys:[]store.Hash,outputs:[]store.Hash) -> (answered:bool,error:kai.Error) {
    remote.cache_get(&c.ask.l,c.org,keys,outputs) or_return
    scratch:=kai.scratch_make()
    held:=make([dynamic]store.Hash,context.temp_allocator)
    for o in outputs {
        if o!={} && !kai.object_whole(into,o,scratch) {append(&held,o)}
    }
    e:=remote.fetch_objects(&c.ask.l,into,c.org,kai.CACHE,held[:])
    // An output the server names and does not bring whole is one it has none of.
    if e!=.None {
        for &o in outputs {
            if o!={} && !kai.object_whole(into,o,scratch) {o={}}
        }
    }
    for o in outputs {
        if o!={} {c.taken+=1}
    }
    return true,e==.Missing?.None:e
}

// Gives the org output, an object whole in s, as what key builds, and returns
// at once: a thread of the client sends it, so no build waits on the server.
// s stays open until the client closes. false when it was not taken: the
// queue holds GIVE_QUEUE already, or the client closes.
give :: proc(c:^Client,s:^store.Store,key,output:store.Hash) -> bool {
    sync.mutex_lock(&c.give_lock)
    defer sync.mutex_unlock(&c.give_lock)
    if c.closing || c.count==GIVE_QUEUE {
        sync.atomic_add(&c.dropped,1)
        return false
    }
    if c.worker==nil {
        // Its own temporary allocator: the caller's is not to be shared or freed.
        x:=runtime.default_context()
        x.allocator,x.logger=c.team.allocator,context.logger
        c.worker=thread.create_and_start_with_poly_data(c,give_run,x)
        if c.worker==nil {
            sync.atomic_add(&c.dropped,1)
            return false
        }
    }
    c.queue[(c.head+c.count)%GIVE_QUEUE]={s,key,output}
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
        sync.mutex_lock(&c.give_lock)
        for c.count==0 && !c.closing {sync.cond_wait(&c.ready,&c.give_lock)}
        if c.count==0 {
            sync.mutex_unlock(&c.give_lock)
            return
        }
        g:=c.queue[c.head]
        c.head=(c.head+1)%GIVE_QUEUE
        c.count-=1
        c.sending=true
        sync.mutex_unlock(&c.give_lock)
        free_all(context.temp_allocator)
        if send(c,g) {sync.atomic_add(&c.given,1)} else {sync.atomic_add(&c.dropped,1)}
        sync.mutex_lock(&c.give_lock)
        c.sending=false
        if c.count==0 {sync.cond_broadcast(&c.idle)}
        sync.mutex_unlock(&c.give_lock)
    }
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
        lacking,e:=remote.missing(&line.l,c.org,kai.CACHE,chunks[:])
        if e==.None && len(lacking)>0 {e=remote.put(&line.l,g.s,c.org,kai.CACHE,lacking)}
        if e==.None {_,e=remote.cache_put(&line.l,c.org,g.key,g.output)}
        if e==.None {return true}
        if !lost(c,line,e,held) {return false}
    }
}
