// The shared cache of an org, as a machine uses it: what a key builds, kept
// on the org's server apart from its repositories, so a build one machine
// made no other makes again. It knows nothing of what a key or an output is:
// a key is 32 bytes its user derives from what the build was asked, an output
// is an object of the store. The first output a key is given stands
// (kai/hub), so every machine that asks a key takes the same bytes. Whoever
// uses it loses nothing when the server is away: a miss is built here.
package kai_cache

import "core:crypto"
import "core:strings"
import "core:sync"
import "mirai:kai"
import "mirai:kai/remote"
import "mirai:store"

Client :: struct {
    team:^remote.Team,
    org:kai.Org_Id,
    lock:sync.Mutex,     // of what follows: one request at a time
    l:remote.Session,
    connected:bool,
    away:bool,           // the server did not answer: nothing more is asked of it
    taken,given:int,     // outputs taken from the server and given to it since it opened
    bearer:bool,         // it asks with a token of the org, not as a member
    server:string,       // a bearer's: where the org is, of the team's allocator
    secret:[32]u8,       // a bearer's token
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

client_close :: proc(c:^Client) {
    sync.mutex_lock(&c.lock)
    if c.connected {remote.session_close(&c.l)}
    c.connected=false
    if c.bearer {delete(c.server,c.team.allocator)}
    c.server=""
    crypto.zero_explicit(&c.secret,size_of(c.secret))
    sync.mutex_unlock(&c.lock)
}

// A session to the org's server, opened the first time: false once it did
// not answer, which costs one wait per client. Under the lock.
@(private)
reach :: proc(c:^Client) -> bool {
    if c.away {return false}
    if c.connected {return true}
    e:kai.Error
    if c.bearer {
        if e=remote.team_dial(c.team,c.server,&c.l);e==.None {
            if _,e=remote.token_use(&c.l,c.org,c.secret);e!=.None {remote.session_close(&c.l)}
        }
    } else {
        e=remote.team_connect(c.team,c.org,&c.l)
    }
    if e!=.None {
        c.away=true
        return false
    }
    c.connected=true
    return true
}

// Whether a request that ended with e is asked again on a new session: the
// one it was asked on was open before it (held), so a server that let an idle
// session go is dialed once more. What else ends a session ends the client's
// use of the server. Under the lock.
@(private)
lost :: proc(c:^Client,e:kai.Error,held:bool) -> (again:bool) {
    if e!=.Unreachable && e!=.Corrupt {return false}
    remote.session_close(&c.l)
    c.connected=false
    if e==.Unreachable && held {return true}
    c.away=true
    return false
}

// The output each key builds, into outputs, brought whole into the store
// into: zero for a key the server has none of. ok false when the server was
// not asked or failed, so nothing is known of the keys.
fetch :: proc(c:^Client,into:^store.Store,keys:[]store.Hash,outputs:[]store.Hash) -> (ok:bool) {
    sync.mutex_lock(&c.lock)
    defer sync.mutex_unlock(&c.lock)
    for {
        held:=c.connected
        if !reach(c) {return false}
        e:=take(c,into,keys,outputs)
        if e==.None {return true}
        if !lost(c,e,held) {return false}
    }
}

@(private)
take :: proc(c:^Client,into:^store.Store,keys:[]store.Hash,outputs:[]store.Hash) -> kai.Error {
    remote.cache_get(&c.l,c.org,keys,outputs) or_return
    held:=make([dynamic]store.Hash,context.temp_allocator)
    for o in outputs {
        if o!={} {append(&held,o)}
    }
    if len(held)==0 {return .None}
    e:=remote.fetch_objects(&c.l,into,c.org,kai.CACHE,held[:])
    if e!=.None {
        for &o in outputs {o={}}
        // An output the server names and does not hold whole is one it has none of.
        return e==.Missing?.None:e
    }
    c.taken+=len(held)
    return .None
}

// Gives the org output, an object whole in s, as what key builds: true when
// the server keeps it, whether or not another output of the key stands.
give :: proc(c:^Client,s:^store.Store,key,output:store.Hash) -> bool {
    sync.mutex_lock(&c.lock)
    defer sync.mutex_unlock(&c.lock)
    chunks:=make([dynamic]store.Hash,context.temp_allocator)
    if kai.object_chunks(s,output,kai.scratch_make(),nil,&chunks)!=.None {return false}
    for {
        held:=c.connected
        if !reach(c) {return false}
        lacking,e:=remote.missing(&c.l,c.org,kai.CACHE,chunks[:])
        if e==.None && len(lacking)>0 {e=remote.put(&c.l,s,c.org,kai.CACHE,lacking)}
        if e==.None {_,e=remote.cache_put(&c.l,c.org,key,output)}
        if e==.None {break}
        if !lost(c,e,held) {return false}
    }
    c.given+=1
    return true
}
