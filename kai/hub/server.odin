package hub

import "base:runtime"
import "core:crypto"
import "core:crypto/hash"
import "core:fmt"
import "core:mem"
import "core:net"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// The Kai server: the one authority of its orgs. It keeps who is in each org
// and where each repository's bookmarks are (kai/authority, over a folder of
// documents), every chunk its members push, in a store per org, and the
// outputs of the org's cache in another, so evicting the cache never touches
// history. A machine connects, proves its device key in the handshake, asks
// and is answered (kai.Msg): the server never calls a machine, and nothing it
// is told is trusted until checked: a chunk against its address, a change
// against its author's signature, a head against the objects it reaches, a
// request against the role of the key that asks.

SERVER_CONNECTIONS :: 256
UNPROVED_MAX :: 64           // connections that proved no key yet, in all
UNPROVED_PER_ADDRESS :: 8    // and from one address
FIRST_REQUEST_SECONDS :: 10  // a connection that asks nothing for this long after its handshake ends
CONNECTIONS_PER_KEY :: 16    // connections one device key holds once proved
IDLE_SECONDS :: 300          // a proved connection that watches nothing and asks nothing for this long ends
RECEIVE_SLICE :: 200*time.Millisecond // how often a waiting connection looks at stopping
ROLE_SECONDS :: 2            // a session reads its role and its tokens in an org again after this long
OUTBOX_BYTES :: 64<<10       // events that wait for a watcher beyond what its socket holds, past which it is let go
ORGS_DEFAULT :: 64
TOKENS_PER_SESSION :: 4
CACHE_NAMESPACE :: "cache"
OPERATOR_FILE :: "operator"

Server_Options :: struct {
    root:string,
    host:string,  // IPv4 to bind; "" for every interface
    port:int,     // 0: kai.KAI_PORT; -1: one the system chooses
    open:bool,    // anyone may make an org, else only who holds the operator's secret
    max_orgs:int, // 0: ORGS_DEFAULT
    quota:i64,    // bytes the repositories of one org may hold; 0: no bound
    cache_quota:i64, // bytes the cache of one org may hold, past which a Put is refused until a sweep forgets the outputs asked for longest ago; 0: no bound
    first_request:time.Duration, // 0: FIRST_REQUEST_SECONDS
    idle:time.Duration, // 0: IDLE_SECONDS
    http:string,  // IPv4 host:port of the web view, plain HTTP for a TLS proxy before it; "": none
}

Server :: struct {
    options:Server_Options,
    root:string,
    s:store.Store,          // <root>/server: where the server's key is kept
    identity:kai.Identity,
    operator:[32]u8,        // the secret that lets its holder make an org
    folder:Folder,
    backing:authority.Backing,
    listener:net.TCP_Socket,
    port:int,
    lock:sync.Mutex,        // of what follows
    slots:[SERVER_CONNECTIONS]Slot,
    orgs:map[kai.Org_Id]^Org_Stores,
    ended:sync.Cond,        // a slot was freed
    stopping:bool,          // atomic
    accept:^thread.Thread,
    web:Web,
    allocator:runtime.Allocator,
}

@(private)
Slot :: struct {
    open,proved:bool,
    address:net.Address,
    socket:net.TCP_Socket,
    c:^kai.Conn,       // once proved
    watching:bool,
    watch_org:kai.Org_Id,
    watch_id:u32,
    outbox:^Outbox,    // a watcher's events, which its own thread sends
    holds_repo:kai.Repo_Id, // the watcher's machine holds the files of holds, a revision of this repository
    holds:kai.Revision,
    meet_ip:[4]u8,          // where it says a member of its own network meets it
    meet_port:u16,          // the port its connection to the server leaves from; zero: it serves none
}

// The events that wait for one watcher, sent by a thread of its own, so a
// watcher that reads nothing holds up nobody: past OUTBOX_BYTES it is let go.
@(private)
Outbox :: struct {
    sv:^Server,
    c:^kai.Conn,
    pending:[OUTBOX_BYTES]u8, // each event as its size u16 and its body; under the server's lock
    used:int,                 // under the server's lock
    ended:bool,               // under the server's lock
    ready:sync.Cond,
    sending:[OUTBOX_BYTES]u8, // what the thread took, its own
    thread:^thread.Thread,
}

@(private)
Org_Stores :: struct {
    stores:[kai.Space]store.Store,
    open:[kai.Space]bool,
    used:[kai.Space]i64,   // bytes of each space, as last measured and written since; under the server's lock
    measured:[kai.Space]time.Tick,
    cache_used:map[store.Hash]i64, // key: when it was last asked for or put, ns; under the server's lock
    cache_lock:sync.Mutex, // a key of the cache is read and set under it
}

// Opens the server's state under options.root and starts listening.
server_start :: proc(sv:^Server,options:Server_Options,allocator:=context.allocator) -> (why:string,ok:bool) {
    sv^={options=options,allocator=allocator}
    if sv.options.max_orgs<=0 {sv.options.max_orgs=ORGS_DEFAULT}
    if os.make_directory_all(options.root)!=nil && !os.is_dir(options.root) {return fmt.tprintf("%s could not be made: choose a folder this user may write",options.root),false}
    me:runtime.Allocator_Error
    if sv.root,me=strings.clone(options.root,allocator);me!=nil {return "memory ran out",false}
    e:store.Error
    if sv.s,e=store.open(strings.concatenate({sv.root,"/server"},context.temp_allocator),allocator);e!=.None {
        delete(sv.root,allocator)
        return fmt.tprintf("the server's store does not open: %s",store.error_text(e)),false
    }
    fail :: proc(sv:^Server,why:string) -> (string,bool) {
        server_free(sv)
        return why,false
    }
    ie:kai.Error
    if sv.identity,ie=kai.machine_identity(&sv.s);ie!=.None {return fail(sv,"the server's key does not read: give this user access to its folder")}
    if kai.machine_secret(&sv.s,OPERATOR_FILE,sv.operator[:])!=.None {return fail(sv,"the operator's secret does not read: give this user access to the server's folder")}
    if !folder_init(&sv.folder,strings.concatenate({sv.root,"/state"},context.temp_allocator),allocator) {return fail(sv,"memory ran out")}
    sv.backing=folder_backing(&sv.folder)
    sv.orgs=make(map[kai.Org_Id]^Org_Stores,allocator)
    address:=net.IP4_Any
    if options.host!="" {
        parsed,valid:=net.parse_ip4_address(options.host)
        if !valid {return fail(sv,"--host takes an IPv4 address")}
        address=parsed
    }
    port:=options.port==0?kai.KAI_PORT:max(options.port,0)
    listener,le:=net.listen_tcp({address,port})
    if le!=nil {return fail(sv,fmt.tprintf("TCP port %d is taken: choose another --port",port))}
    kai.socket_size(listener)
    sv.listener,sv.port=listener,port
    if bound,be:=net.bound_endpoint(listener);be==nil {sv.port=bound.port}
    if options.http!="" {
        if why,started:=web_start(sv,options.http);!started {
            net.close(listener)
            return fail(sv,why)
        }
    }
    sv.accept=thread.create_and_start_with_poly_data(sv,server_accept_run,server_context(sv))
    if sv.accept==nil {
        web_stop(sv)
        net.close(listener)
        return fail(sv,"the server's thread does not start: memory ran out")
    }
    return "",true
}

// Ends every connection, waits for its thread and closes the stores.
server_stop :: proc(sv:^Server) {
    web_stop(sv)
    sync.mutex_lock(&sv.lock)
    sync.atomic_store(&sv.stopping,true)
    sync.mutex_unlock(&sv.lock)
    if s,e:=net.dial_tcp_from_address_and_port(net.IP4_Loopback,sv.port);e==nil {net.close(s)}
    thread.join(sv.accept)
    thread.destroy(sv.accept)
    sync.mutex_lock(&sv.lock)
    for {
        open:=false
        for slot in sv.slots {open||=slot.open}
        if !open {break}
        sync.cond_wait(&sv.ended,&sv.lock)
    }
    sync.mutex_unlock(&sv.lock)
    net.close(sv.listener)
    server_free(sv)
}

@(private)
server_free :: proc(sv:^Server) {
    for _,o in sv.orgs {
        for space in kai.Space {
            if o.open[space] {store.close(&o.stores[space])}
        }
        delete(o.cache_used)
        free(o,sv.allocator)
    }
    delete(sv.orgs)
    delete(sv.web.sessions)
    folder_destroy(&sv.folder)
    crypto.zero_explicit(&sv.identity,size_of(kai.Identity))
    crypto.zero_explicit(&sv.operator,32)
    store.close(&sv.s)
    delete(sv.root,sv.allocator)
}

// What a machine names this server by: address, then its key.
server_name :: proc(sv:^Server,address:string,allocator:=context.temp_allocator) -> string {
    return kai.server_text(address,sv.identity.key,allocator)
}

@(private)
server_context :: proc(sv:^Server) -> runtime.Context {
    c:=runtime.default_context()
    c.allocator=sv.allocator
    c.logger=context.logger
    return c
}

@(private)
server_accept_run :: proc(sv:^Server) {
    defer kai.thread_end()
    for {
        socket,remote,e:=net.accept_tcp(sv.listener)
        slot:=-1
        sync.mutex_lock(&sv.lock)
        stopping:=sync.atomic_load(&sv.stopping)
        if !stopping && e==nil {
            // Before a key is proved a connection costs a thread and a
            // handshake: one address holds few of them, and all of them a part.
            unproved,same:=0,0
            for x in sv.slots {
                if !x.open || x.proved {continue}
                unproved+=1
                if x.address==remote.address {same+=1}
            }
            if unproved<UNPROVED_MAX && same<UNPROVED_PER_ADDRESS {
                for x,k in sv.slots {
                    if x.open {continue}
                    sv.slots[k]={open=true,address=remote.address,socket=socket}
                    slot=k
                    break
                }
            }
        }
        sync.mutex_unlock(&sv.lock)
        if stopping {
            if e==nil {net.close(socket)}
            return
        }
        if e!=nil {continue}
        if slot<0 {
            net.close(socket)
            continue
        }
        Job :: struct {sv:^Server,slot:int,socket:net.TCP_Socket,remote:net.Endpoint}
        job,je:=new(Job)
        started:^thread.Thread
        if je==nil {
            job^={sv,slot,socket,remote}
            started=thread.create_and_start_with_poly_data(job,proc(job:^Job) {
                defer kai.thread_end()
                server_connection(job.sv,job.slot,job.socket,job.remote)
                free(job)
            },server_context(sv),self_cleanup=true)
        }
        if started==nil {
            slot_end(sv,slot,nil)
            free(job)
        }
    }
}

// Frees a slot and what its connection held: the socket, or the connection
// that took it.
@(private)
slot_end :: proc(sv:^Server,slot:int,c:^kai.Conn) {
    sync.mutex_lock(&sv.lock)
    socket:=sv.slots[slot].socket
    sv.slots[slot]={}
    sync.cond_broadcast(&sv.ended)
    sync.mutex_unlock(&sv.lock)
    if c!=nil {
        kai.conn_free(c)
    } else {
        net.close(socket)
    }
}

// What one connection is to the server once its key is proved.
@(private)
Caller :: struct {
    sv:^Server,
    slot:int,
    c:^kai.Conn,
    key:kai.Key,
    tokens:[TOKENS_PER_SESSION]Session_Token,
    role_org:kai.Org_Id, // the org whose role was read last
    role:kai.Role,
    member:bool,
    public:bool,         // that org has a public repository
    role_read:time.Tick,
    put_org:kai.Org_Id,  // the org of the Puts since the last Put_End
    put_spaces:bit_set[kai.Space], // and their spaces
    put_chunks:u32,      // kept since the last Put_End
    put_bytes:u64,
    put_refusal:kai.Refusal, // the first refusal since the last Put_End
    reach:Reach,
    outbox:^Outbox,      // once it watches
    raw:[]u8,            // store.CHUNK_MAX bytes
    out:kai.Chunk_Out,
}

// A token the session uses: its scopes, read again with the session's role.
@(private)
Session_Token :: struct {org:kai.Org_Id,secret:[32]u8,scopes:authority.Scopes}

// What a reader who is no member of an org may be served of its
// repositories: every chunk the refs of those it may read reach.
@(private)
Reach :: struct {
    org:kai.Org_Id,
    read:time.Tick,
    roots:[dynamic]kai.Revision,    // the refs it was walked from, sorted
    chunks:map[store.Hash]struct{},
}

@(private)
server_connection :: proc(sv:^Server,slot:int,socket:net.TCP_Socket,remote:net.Endpoint) {
    c,e:=kai.conn_accept(socket,remote,sv.identity)
    if e!=.None {
        slot_end(sv,slot,nil)
        return
    }
    defer slot_end(sv,slot,c)
    // Once proved, the limits are the key's: one key holds few connections.
    sync.mutex_lock(&sv.lock)
    same:=0
    for x in sv.slots {
        if x.open && x.c!=nil && x.c.peer==c.peer {same+=1}
    }
    if same<CONNECTIONS_PER_KEY {sv.slots[slot].proved,sv.slots[slot].c=true,c}
    sync.mutex_unlock(&sv.lock)
    if same>=CONNECTIONS_PER_KEY {return}
    kai.conn_patience(c,RECEIVE_SLICE)
    buffer,be:=make([]u8,kai.FRAME_MAX+kai.NOISE_TAG)
    raw,re:=make([]u8,store.CHUNK_MAX)
    defer delete(buffer)
    defer delete(raw)
    if be!=nil || re!=nil {return}
    se:=Caller{sv=sv,slot=slot,c=c,key=c.peer,raw=raw}
    defer crypto.zero_explicit(&se.tokens,size_of(se.tokens))
    defer {
        delete(se.reach.roots)
        delete(se.reach.chunks)
    }
    defer watch_end(&se)
    oe:kai.Error
    if se.out,oe=kai.chunk_out_make(c,.Chunks,nil);oe!=.None {return}
    defer kai.chunk_out_destroy(&se.out)
    first:=true
    for {
        free_all(context.temp_allocator)
        wait:=sv.options.idle>0?sv.options.idle:IDLE_SECONDS*time.Second
        if first {wait=sv.options.first_request>0?sv.options.first_request:FIRST_REQUEST_SECONDS*time.Second}
        if se.outbox!=nil {wait=0}
        kind,body,ok:=kai.conn_receive(c,buffer,&sv.stopping,wait)
        if !ok || len(body)<4 {return}
        first=false
        id:=u32(body[0])|u32(body[1])<<8|u32(body[2])<<16|u32(body[3])<<24
        r:=kai.Reader{data=body[4:]}
        if !request(&se,kind,id,&r) {return}
    }
}

// --- Answers ---

@(private)
answer :: proc(se:^Caller,id:u32,a:[]u8=nil,b:[]u8=nil) -> bool {
    head:=transmute([4]u8)u32le(id)
    return kai.conn_send(se.c,.Ok,head[:],a,b)
}

@(private)
refuse :: proc(se:^Caller,id:u32,refusal:kai.Refusal,why:string) -> bool {
    head:[5]u8
    id_bytes:=transmute([4]u8)u32le(id)
    copy(head[:],id_bytes[:])
    head[4]=u8(refusal)
    return kai.conn_send(se.c,.Fail,head[:],transmute([]u8)why)
}

// Answers what the authority said: ok with body, or its refusal.
@(private)
settle :: proc(se:^Caller,id:u32,e:authority.Error,body:[]u8=nil) -> bool {
    if e==.None {return answer(se,id,body)}
    return refuse(se,id,refusal_of(e),authority.error_text(e))
}

@(private)
refusal_of :: proc(e:authority.Error) -> kai.Refusal {
    switch e {
    case .None: return .None
    case .Invalid_Argument,.Too_Large: return .Invalid
    case .Unauthorized,.Last_Admin: return .Unauthorized
    case .Missing: return .Missing
    case .Exists: return .Exists
    case .Expired: return .Expired
    case .Moved: return .Moved
    case .Locked: return .Locked
    case .Busy,.Conflict: return .Busy
    case .Corrupt,.Out_Of_Memory,.Io: return .Failed
    }
    return .Failed
}

// --- Roles and stores ---

// What session_reach bounds of a space of org: only the repositories are.
@(private)
reads :: proc(se:^Caller,org:kai.Org_Id,space:kai.Space) -> (only:^map[store.Hash]struct{},ok:bool) {
    if space!=.Repos {return nil,true}
    return session_reach(se,org)
}

// The role of the session's device in org, read again every ROLE_SECONDS
// with the scopes of the tokens it uses there: a member removed, a role
// changed or a token dropped or past its time holds no longer than that.
@(private)
session_role :: proc(se:^Caller,org:kai.Org_Id) -> (role:kai.Role,member:bool,public:bool,found:bool) {
    if se.role_org==org && se.role_read!={} && time.tick_since(se.role_read)<ROLE_SECONDS*time.Second {return se.role,se.member,se.public,true}
    o,e:=authority.org_read(se.sv.backing,org)
    if e!=.None {return}
    se.role_org,se.role_read=org,time.tick_now()
    se.role,se.member=authority.org_role(&o,se.key)
    se.public=false
    for x in o.repos {se.public||=x.public}
    now:=time.now()._nsec
    for &t in se.tokens {
        if t.org!=org || t.scopes=={} {continue}
        t.scopes=token_scopes(&o,t.secret,now)
        if t.scopes=={} {crypto.zero_explicit(&t,size_of(t))}
    }
    return se.role,se.member,se.public,true
}

// The scopes the token of secret gives in o now.
@(private)
token_scopes :: proc(o:^authority.Org,secret:[32]u8,now:i64) -> (scopes:authority.Scopes) {
    for scope in authority.Scope {
        if authority.org_token_allows(o,secret,scope,now) {scopes+={scope}}
    }
    return
}

@(private)
session_scope :: proc(se:^Caller,org:kai.Org_Id,scope:authority.Scope) -> bool {
    if _,_,_,found:=session_role(se,org);!found {return false}
    for t in se.tokens {
        if t.org==org && scope in t.scopes {return true}
    }
    return false
}

// Whether the session may read, or write, the chunks of a space of org. Who
// reads a public repository and is no member is served of the org's
// repositories only what session_reach bounds.
@(private)
session_may :: proc(se:^Caller,org:kai.Org_Id,space:kai.Space,write:bool) -> bool {
    role,member,public,found:=session_role(se,org)
    if !found {return false}
    switch space {
    case .Repos:
        if write {return member && role>=.Writer}
        return member || public || session_scope(se,org,.Read)
    case .Cache:
        if write {return member && role>=.Writer || session_scope(se,org,.Cache_Write)}
        return member || session_scope(se,org,.Cache_Read) || session_scope(se,org,.Cache_Write)
    }
    return false
}

// All a session may be served of the repositories of org: nil for a member
// or a bearer of a token that reads the org, who read every repository, else
// the chunks the refs of the repositories it may read reach. The repositories
// of an org share one store, so a reader of a public one is served nothing of
// a private one. Walked again when those refs moved, at most every
// ROLE_SECONDS. ok false when the org does not read.
@(private)
session_reach :: proc(se:^Caller,org:kai.Org_Id) -> (only:^map[store.Hash]struct{},ok:bool) {
    _,member,_,found:=session_role(se,org)
    if !found {return nil,false}
    if member || session_scope(se,org,.Read) {return nil,true}
    x:=&se.reach
    if x.org==org && x.read!={} && time.tick_since(x.read)<ROLE_SECONDS*time.Second {return &x.chunks,true}
    o,e:=authority.org_read(se.sv.backing,org)
    if e!=.None {return nil,false}
    roots:=make([dynamic]kai.Revision,context.temp_allocator)
    for repo in o.repos {
        refs,re:=authority.refs_read(se.sv.backing,org,repo.id,se.key)
        if re!=.None {continue}
        for b in refs.bookmarks {append(&roots,b.target)}
        for h in refs.heads {append(&roots,h.target)}
    }
    slice.sort_by(roots[:],proc(a,b:kai.Revision) -> bool {
        a,b:=a,b
        return mem.compare(a[:],b[:])<0
    })
    walked:=slice.unique(roots[:])
    if x.org==org && x.chunks!=nil && slice.equal(x.roots[:],walked) {
        x.read=time.tick_now()
        return &x.chunks,true
    }
    s:=server_store(se.sv,org,.Repos)
    if s==nil {return nil,false}
    if x.chunks==nil {x.chunks=make(map[store.Hash]struct{})}
    clear(&x.chunks)
    clear(&x.roots)
    if _,ae:=append(&x.roots,..walked);ae!=nil {return nil,false}
    x.org,x.read=org,time.tick_now()
    span:=kai.span_make()
    kai.span_history(s,&span,walked)
    listed:=make([dynamic]store.Hash,context.temp_allocator)
    for list in ([3][]store.Hash{span.changes[:],span.folders[:],span.files[:]}) {
        for a in list {kai.object_chunks(s,a,se.raw,&x.chunks,&listed)}
    }
    return &x.chunks,true
}

@(private)
org_store_root :: proc(sv:^Server,org:kai.Org_Id,space:kai.Space) -> string {
    id:=org
    name:[32]u8
    return strings.concatenate({sv.root,"/orgs/",kai.hex_text(id[:],name[:]),space==.Repos?"/repos":"/cache"},context.temp_allocator)
}

// The store of a space of an org the server keeps, opened the first time.
@(private)
server_store :: proc(sv:^Server,org:kai.Org_Id,space:kai.Space) -> ^store.Store {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    o,held:=sv.orgs[org]
    if !held {
        made,e:=new(Org_Stores,sv.allocator)
        if e!=nil {return nil}
        o=made
        sv.orgs[org]=o
    }
    if !o.open[space] {
        opened,e:=store.open(org_store_root(sv,org,space),sv.allocator)
        if e!=.None {return nil}
        o.stores[space],o.open[space]=opened,true
    }
    return &o.stores[space]
}

// The stores of an org once server_store opened one of them.
@(private)
server_org :: proc(sv:^Server,org:kai.Org_Id) -> ^Org_Stores {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    return sv.orgs[org]
}

// Notes that the keys with an output were asked for now: what a sweep of a
// cache over its quota keeps longest.
@(private)
cache_touch :: proc(sv:^Server,org:kai.Org_Id,keys,outputs:[]store.Hash,now:i64) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    o:=sv.orgs[org]
    if o==nil {return}
    if o.cache_used==nil {o.cache_used=make(map[store.Hash]i64,sv.allocator)}
    for key,i in keys {
        if outputs[i]!={} {o.cache_used[key]=now}
    }
}

// Whether a space of org holds less than its quota (--quota for the
// repositories, --cache-quota for the cache): its packs measured at most once
// a minute, with what was written since counted as it came.
@(private)
server_room :: proc(sv:^Server,org:kai.Org_Id,space:kai.Space,s:^store.Store) -> bool {
    quota:=space==.Repos?sv.options.quota:sv.options.cache_quota
    if quota<=0 {return true}
    sync.mutex_lock(&sv.lock)
    o:=sv.orgs[org]
    stale:=o.measured[space]=={} || time.tick_since(o.measured[space])>time.Minute
    used:=o.used[space]
    sync.mutex_unlock(&sv.lock)
    if stale {
        usage,e:=store.usage(s)
        if e!=.None {return true}
        used=i64(usage.bytes)
        sync.mutex_lock(&sv.lock)
        o.used[space],o.measured[space]=used,time.tick_now()
        sync.mutex_unlock(&sv.lock)
    }
    return used<quota
}

// Counts bytes written to a space of org until its next measure.
@(private)
server_wrote :: proc(sv:^Server,org:kai.Org_Id,space:kai.Space,bytes:i64) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    if o:=sv.orgs[org];o!=nil {o.used[space]+=bytes}
}

// --- Events ---

// Puts an event for the watcher of slot x in its outbox: the event's kind,
// then parts. Under the server's lock. A watcher whose outbox is full reads
// none of what it was sent and is let go. False when it took nothing.
@(private)
event_put :: proc(x:^Slot,kind:kai.Event_Kind,parts:..[]u8) -> bool {
    ob:=x.outbox
    if !x.open || !x.watching || x.c==nil || ob==nil || ob.ended {return false}
    n:=4+1
    for p in parts {n+=len(p)}
    if ob.used+2+n>OUTBOX_BYTES {
        x.watching=false
        kai.conn_close(x.c)
        return false
    }
    b:=ob.pending[ob.used:]
    b[0],b[1]=u8(n),u8(n>>8)
    id:=transmute([4]u8)u32le(x.watch_id)
    copy(b[2:],id[:])
    b[6]=u8(kind)
    at:=7
    for p in parts {
        copy(b[at:],p)
        at+=len(p)
    }
    ob.used+=2+n
    sync.cond_signal(&ob.ready)
    return true
}

// Sends what waits in a watcher's outbox, on a thread of its own, until it ends.
@(private)
outbox_run :: proc(ob:^Outbox) {
    defer kai.thread_end()
    sv:=ob.sv
    for {
        sync.mutex_lock(&sv.lock)
        for ob.used==0 && !ob.ended {sync.cond_wait(&ob.ready,&sv.lock)}
        n,ended:=ob.used,ob.ended
        copy(ob.sending[:n],ob.pending[:n])
        ob.used=0
        sync.mutex_unlock(&sv.lock)
        for at:=0;at<n; {
            size:=int(ob.sending[at])|int(ob.sending[at+1])<<8
            if !kai.conn_send(ob.c,.Event,ob.sending[at+2:][:size]) {
                kai.conn_close(ob.c)
                return
            }
            at+=2+size
        }
        if ended {return}
    }
}

// Ends a session's watch: its outbox takes nothing more and its thread ends.
@(private)
watch_end :: proc(se:^Caller) {
    ob:=se.outbox
    if ob==nil {return}
    sv:=se.sv
    sync.mutex_lock(&sv.lock)
    x:=&sv.slots[se.slot]
    x.watching,x.outbox=false,nil
    ob.ended=true
    sync.cond_signal(&ob.ready)
    sync.mutex_unlock(&sv.lock)
    // A send to a watcher that reads nothing waits no longer.
    kai.conn_close(se.c)
    thread.join(ob.thread)
    thread.destroy(ob.thread)
    free(ob)
    se.outbox=nil
}

// Tells every connection that watches org that something of it moved.
@(private)
server_event :: proc(sv:^Server,org:kai.Org_Id,kind:kai.Event_Kind,repo:kai.Repo_Id) {
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    r:=repo
    for &x in sv.slots {
        if x.watch_org==org {event_put(&x,kind,r[:])}
    }
}

// Where one member meets another, of: the address and port the server sees
// its connection come from, which is the one its router gave the port it
// meets from; or, when the server sees both at one address (two machines
// behind one router, two processes of one machine), the address and port of
// its own network it named; a member on the server's machine is met where the
// other reaches the server, at the port it named.
@(private)
meet_place :: proc(of:^kai.Conn,named:[4]u8,port:u16,to:^kai.Conn) -> (ip:[4]u8,at:u16le) {
    seen,_:=of.remote.address.(net.IP4_Address)
    other,_:=to.remote.address.(net.IP4_Address)
    own:=named[0]==10 || named[0]==127 || named[0]==192 && named[1]==168 || named[0]==172 && named[1]&0xf0==16 || named[0]==169 && named[1]==254
    switch {
    case seen==other: return own?named:([4]u8)(seen),u16le(port)
    case seen[0]==127: return kai.conn_local(to),u16le(port)
    }
    return ([4]u8)(seen),u16le(of.remote.port)
}

// --- Requests ---

// Serves one request; false ends the connection: a body that does not parse,
// a chunk that is not its address, a send that failed.
@(private)
request :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool {
    sv:=se.sv
    b:=sv.backing
    now:=time.now()._nsec
    whole :: proc(r:^kai.Reader) -> bool {return !r.short && r.at==len(r.data)}
    if kind==.Web_Login {
        name:=kai.read_sized(r)
        password:=kai.read_sized(r)
        if !whole(r) {return false}
        member:=false
        for org in folder_orgs(&sv.folder) {
            o,e:=authority.org_read(b,org)
            if e==.None {_,member=authority.org_role(&o,se.key)}
            if member {break}
        }
        if !member {return refuse(se,id,.Unauthorized,"this device is in no org of this server: join one first")}
        if refusal,why:=account_set(sv,se.key,name,password);refusal!=.None {return refuse(se,id,refusal,why)}
        return answer(se,id)
    }
    org:=kai.read_value(r,kai.Org_Id)
    #partial switch kind {
    case .Org_Create:
        name:=kai.read_sized(r)
        person:=kai.read_sized(r)
        device:=kai.read_sized(r)
        secret:=kai.read_value(r,[32]u8)
        if !whole(r) {return false}
        if !sv.options.open && crypto.compare_constant_time(secret[:],sv.operator[:])!=1 {
            return refuse(se,id,.Unauthorized,"this server makes an org only for who holds its operator's secret: ask who runs it")
        }
        if len(folder_orgs(&sv.folder))>=sv.options.max_orgs {return refuse(se,id,.Full,"this server keeps as many orgs as it may: ask who runs it")}
        return settle(se,id,authority.org_create(b,org,name,{key=se.key,role=.Admin,name=person,device=device}))
    case .Org_Read:
        if !whole(r) {return false}
        o,e:=authority.org_read(b,org)
        if e!=.None {return settle(se,id,e)}
        role,member:=authority.org_role(&o,se.key)
        if !member {
            // Who is in no org of this server learns of one only what it made public.
            public:=make([dynamic]authority.Repo,context.temp_allocator)
            for x in o.repos {
                if x.public {append(&public,x)}
            }
            if len(public)==0 {return settle(se,id,.Missing)}
            o.members,o.repos=nil,public
        }
        if !member || role<.Admin {o.invites,o.tokens=nil,nil}
        bytes,be:=authority.org_bytes(&o)
        return settle(se,id,be,bytes)
    case .Member_Set:
        m:authority.Member
        m.key=kai.read_value(r,kai.Key)
        m.role=kai.Role(kai.read_value(r,u8))
        m.name=kai.read_sized(r)
        m.device=kai.read_sized(r)
        if !whole(r) {return false}
        e:=authority.member_set(b,org,se.key,m)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    case .Member_Remove:
        key:=kai.read_value(r,kai.Key)
        if !whole(r) {return false}
        e:=authority.member_remove(b,org,se.key,key)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    case .Repo_Set:
        x:authority.Repo
        x.id=kai.read_value(r,kai.Repo_Id)
        x.public=kai.read_value(r,u8)!=0
        x.name=kai.read_sized(r)
        if !whole(r) {return false}
        e:=authority.repo_set(b,org,se.key,x)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    case .Repo_Remove:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        e:=authority.repo_remove(b,org,se.key,repo)
        if e==.None {server_event(sv,org,.Org,{})}
        return settle(se,id,e)
    case .Invite_Make:
        role:=kai.Role(kai.read_value(r,u8))
        seconds:=i64(kai.read_value(r,u32le))
        person:=kai.read_sized(r)
        if !whole(r) {return false}
        secret:[32]u8
        crypto.rand_bytes(secret[:])
        return settle(se,id,authority.invite_make(b,org,se.key,secret,role,person,now,seconds),secret[:])
    case .Invite_Redeem:
        secret:=kai.read_value(r,[32]u8)
        person:=kai.read_sized(r)
        device:=kai.read_sized(r)
        if !whole(r) {return false}
        role,e:=authority.invite_redeem(b,org,secret,{key=se.key,name=person,device=device},now)
        if e==.None {
            se.role_read={}
            server_event(sv,org,.Org,{})
        }
        return settle(se,id,e,{u8(role)})
    case .Invite_Drop,.Token_Drop:
        hashed:=kai.read_value(r,[32]u8)
        if !whole(r) {return false}
        if kind==.Invite_Drop {return settle(se,id,authority.invite_drop(b,org,se.key,hashed))}
        return settle(se,id,authority.token_drop(b,org,se.key,hashed))
    case .Token_Make:
        scopes:=transmute(authority.Scopes)kai.read_value(r,u8)
        seconds:=i64(kai.read_value(r,u32le))
        label:=kai.read_sized(r)
        if !whole(r) {return false}
        secret:[32]u8
        crypto.rand_bytes(secret[:])
        return settle(se,id,authority.token_make(b,org,se.key,secret,scopes,label,now,seconds),secret[:])
    case .Token_Use:
        secret:=kai.read_value(r,[32]u8)
        if !whole(r) {return false}
        scopes:authority.Scopes
        if o,e:=authority.org_read(b,org);e==.None {scopes=token_scopes(&o,secret,now)}
        if scopes=={} {return refuse(se,id,.Expired,"the server knows no such token of that org, or it is past its time: ask an admin for a new one")}
        place:=-1
        for t,k in se.tokens {
            if t.org==org && t.secret==secret {place=k}
            if place<0 && t.scopes=={} {place=k}
        }
        if place<0 {return refuse(se,id,.Busy,"this connection uses as many tokens as it may: open another")}
        se.tokens[place]={org,secret,scopes}
        return answer(se,id,{transmute(u8)scopes})
    case .Refs_Read:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        refs,e:=authority.refs_read(b,org,repo,se.key,session_scope(se,org,.Read))
        if e!=.None {return settle(se,id,e)}
        bytes,be:=authority.refs_bytes(&refs)
        return settle(se,id,be,bytes)
    case .Locks_Read:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        locks,e:=authority.locks_read(b,org,repo,se.key,now)
        if e!=.None {return settle(se,id,e)}
        bytes,be:=authority.locks_bytes(&locks)
        return settle(se,id,be,bytes)
    case .Lock_Take:
        repo:=kai.read_value(r,kai.Repo_Id)
        seconds:=i64(kai.read_value(r,u32le))
        steal:=kai.read_value(r,u8)!=0
        path:=kai.read_sized(r)
        if !whole(r) {return false}
        held,e:=authority.lock_take(b,org,repo,se.key,path,now,seconds,steal)
        if e==.None {server_event(sv,org,.Locks,repo)}
        if e==.Locked {
            // Who holds it goes with the refusal: its key, after the code.
            head:[5+size_of(kai.Key)]u8
            id_bytes:=transmute([4]u8)u32le(id)
            copy(head[:],id_bytes[:])
            head[4]=u8(kai.Refusal.Locked)
            copy(head[5:],held[:])
            return kai.conn_send(se.c,.Fail,head[:])
        }
        return settle(se,id,e,held[:])
    case .Lock_Release:
        repo:=kai.read_value(r,kai.Repo_Id)
        force:=kai.read_value(r,u8)!=0
        count:=int(kai.read_value(r,u16le))
        if r.short || count>authority.LOCKS_MAX {return false}
        paths:=make([]string,count,context.temp_allocator)
        for &p in paths {p=kai.read_sized(r)}
        if !whole(r) {return false}
        released,e:=authority.lock_release(b,org,repo,se.key,paths,now,force)
        if e==.None && released>0 {server_event(sv,org,.Locks,repo)}
        n:=u16le(released)
        return settle(se,id,e,mem.ptr_to_bytes(&n))
    case .Missing:
        space:=kai.read_value(r,u8)
        addresses:=kai.addresses_read(r)
        if !whole(r) || space>u8(max(kai.Space)) {return false}
        if !session_may(se,org,kai.Space(space),false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that org: ask an admin of the org for an invite")}
        only,read:=reads(se,org,kai.Space(space))
        s:=server_store(sv,org,kai.Space(space))
        if s==nil || !read {return refuse(se,id,.Failed,"the org's store does not open on the server")}
        lacking:=make([dynamic]store.Hash,0,len(addresses),context.temp_allocator)
        for a in addresses {
            if !store.chunk_here(s,a) || only!=nil && a not_in only^ {append(&lacking,a)}
        }
        w:=kai.writer_make(context.temp_allocator)
        kai.addresses_write(&w,lacking[:])
        return answer(se,id,w.data[:])
    case .Put:
        // Answered by the Put_End that follows: a push sends without waiting.
        space:=kai.read_value(r,u8)
        if r.short || space>u8(max(kai.Space)) {return false}
        // The Puts that one Put_End answers are of the org it names.
        if se.put_spaces!={} && org!=se.put_org {return false}
        se.put_org=org
        se.put_spaces+={kai.Space(space)}
        if se.put_refusal!=.None {return true}
        if !session_may(se,org,kai.Space(space),true) {
            se.put_refusal=.Unauthorized
            return true
        }
        s:=server_store(sv,org,kai.Space(space))
        if s==nil {
            se.put_refusal=.Failed
            return true
        }
        if !server_room(sv,org,kai.Space(space),s) {
            se.put_refusal=.Full
            return true
        }
        chunks,bytes,e:=kai.chunks_take(s,r,se.raw)
        se.put_chunks+=u32(chunks)
        se.put_bytes+=u64(bytes)
        server_wrote(sv,org,kai.Space(space),bytes)
        if e==.Corrupt {return false}
        if e!=.None {se.put_refusal=e==.No_Space?.Full:.Failed}
        return true
    case .Put_End:
        // org: the one the Puts before it wrote, whose stores they wrote are
        // made durable; with no Put before it, nothing is.
        if !whole(r) || se.put_spaces!={} && org!=se.put_org {return false}
        refusal,spaces:=se.put_refusal,se.put_spaces
        body:struct #packed {chunks:u32le,bytes:u64le}
        body.chunks,body.bytes=u32le(se.put_chunks),u64le(se.put_bytes)
        se.put_chunks,se.put_bytes,se.put_refusal,se.put_spaces=0,0,.None,{}
        if refusal==.None {
            for space in spaces {
                if s:=server_store(sv,org,space);s==nil || store.commit(s)!=.None {refusal=.Failed}
            }
        }
        switch refusal {
        case .None: return answer(se,id,mem.ptr_to_bytes(&body))
        case .Unauthorized: return refuse(se,id,refusal,"this device writes nothing in that org: ask an admin of the org for the writer role")
        case .Full: return refuse(se,id,refusal,"the org's space on the server is full: ask who runs it for more, or remove repositories")
        case .Invalid,.Missing,.Exists,.Expired,.Moved,.Locked,.Busy,.Failed:
        }
        return refuse(se,id,.Failed,"the server could not keep the chunks: check its disk")
    case .Get:
        space:=kai.read_value(r,u8)
        addresses:=kai.addresses_read(r)
        if !whole(r) || space>u8(max(kai.Space)) {return false}
        if !session_may(se,org,kai.Space(space),false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that org: ask an admin of the org for an invite")}
        only,read:=reads(se,org,kai.Space(space))
        s:=server_store(sv,org,kai.Space(space))
        if s==nil || !read {return refuse(se,id,.Failed,"the org's store does not open on the server")}
        return kai.chunks_serve(&se.out,id,s,addresses,only)
    case .Graph:
        repo:=kai.read_value(r,kai.Repo_Id)
        want:=kai.read_value(r,kai.Revision)
        have:=kai.addresses_read(r)
        if !whole(r) {return false}
        if _,e:=authority.refs_read(b,org,repo,se.key,session_scope(se,org,.Read));e!=.None {return settle(se,id,e)}
        only,read:=reads(se,org,.Repos)
        s:=server_store(sv,org,.Repos)
        if s==nil || !read {return refuse(se,id,.Failed,"the org's store does not open on the server")}
        if only!=nil && want not_in only^ {return refuse(se,id,.Missing,"no ref of a repository this device reads reaches that change: read the refs again")}
        span:=kai.span_make()
        kai.span_skip(s,&span,have)
        kai.span_history(s,&span,{want})
        if len(span.missing)>0 {return refuse(se,id,.Missing,"the server does not hold that change whole: push it again from the machine that made it")}
        chunks:=make([dynamic]store.Hash,context.temp_allocator)
        sent:=make(map[store.Hash]struct{},allocator=context.temp_allocator)
        for list in ([2][]store.Hash{span.changes[:],span.folders[:]}) {
            for a in list {
                if kai.object_chunks(s,a,se.raw,&sent,&chunks)!=.None {return refuse(se,id,.Failed,"an object of the repository does not read on the server")}
            }
        }
        return kai.chunks_serve(&se.out,id,s,chunks[:])
    case .Head_Set,.Bookmark_Move:
        repo:=kai.read_value(r,kai.Repo_Id)
        expect,target:kai.Revision
        name:string
        if kind==.Bookmark_Move {expect=kai.read_value(r,kai.Revision)}
        target=kai.read_value(r,kai.Revision)
        if kind==.Bookmark_Move {name=kai.read_sized(r)}
        if !whole(r) || target=={} {return false}
        refs,e:=authority.refs_read(b,org,repo,se.key)
        if e!=.None {return settle(se,id,e)}
        if role,member,_,_:=session_role(se,org);!member || role<.Writer {return settle(se,id,.Unauthorized)}
        s:=server_store(sv,org,.Repos)
        if s==nil {return refuse(se,id,.Failed,"the org's store does not open on the server")}
        // No ref names a history with a hole: what target reaches beyond the
        // refs that stand is checked whole first, and made durable.
        known:=make([dynamic]kai.Revision,context.temp_allocator)
        for x in refs.bookmarks {append(&known,x.target)}
        for x in refs.heads {append(&known,x.target)}
        lacking,le:=kai.history_lacking(s,known[:],target)
        if le==.Unauthorized {return refuse(se,id,.Unauthorized,"a change of that history is not signed by its author: the server keeps none")}
        if store.commit(s)!=.None {return refuse(se,id,.Failed,"the server could not keep the chunks: check its disk")}
        out:struct #packed {lacking:u32le,held:kai.Revision}
        out.lacking=u32le(lacking)
        if lacking==0 {
            if kind==.Head_Set {
                e=authority.head_set(b,org,repo,se.key,target,now)
                out.held=target
            } else {
                out.held,e=authority.bookmark_move(b,org,repo,se.key,name,expect,target)
                // Where it is goes back: its mover updates onto it.
                if e==.Moved {e=.None}
            }
            if e!=.None {return settle(se,id,e)}
            if out.held==target {server_event(sv,org,.Refs,repo)}
        }
        return answer(se,id,mem.ptr_to_bytes(&out))
    case .Cache_Get:
        keys:=kai.addresses_read(r)
        if !whole(r) {return false}
        if !session_may(se,org,.Cache,false) {return refuse(se,id,.Unauthorized,"this device reads nothing of that org's cache: ask an admin of the org for an invite or a token")}
        s:=server_store(sv,org,.Cache)
        if s==nil {return refuse(se,id,.Failed,"the org's cache does not open on the server")}
        outputs:=make([]store.Hash,len(keys),context.temp_allocator)
        name:[64]u8
        for key,i in keys {outputs[i],_=store.ref_get(s,CACHE_NAMESPACE,store.hex(key,&name))}
        cache_touch(sv,org,keys,outputs,now)
        return answer(se,id,mem.slice_data_cast([]u8,outputs))
    case .Cache_Put:
        key:=kai.read_value(r,store.Hash)
        output:=kai.read_value(r,store.Hash)
        if !whole(r) || output=={} {return false}
        if !session_may(se,org,.Cache,true) {return refuse(se,id,.Unauthorized,"this device writes nothing in that org's cache: ask an admin of the org for the writer role or a token")}
        s:=server_store(sv,org,.Cache)
        o:=server_org(sv,org)
        if s==nil || o==nil {return refuse(se,id,.Failed,"the org's cache does not open on the server")}
        // The first output of a key stands: a second writer learns of it.
        sync.mutex_lock(&o.cache_lock)
        defer sync.mutex_unlock(&o.cache_lock)
        name:[64]u8
        if held,e:=store.ref_get(s,CACHE_NAMESPACE,store.hex(key,&name));e==.None {return answer(se,id,held[:])}
        if !kai.object_whole(s,output,se.raw) {return refuse(se,id,.Missing,"the server does not hold that output whole: put its chunks first")}
        if store.ref_set(s,CACHE_NAMESPACE,store.hex(key,&name),output)!=.None || store.commit(s)!=.None {return refuse(se,id,.Failed,"the server could not keep the output: check its disk")}
        cache_touch(sv,org,{key},{output},now)
        return answer(se,id,output[:])
    case .Note:
        to:=kai.read_value(r,kai.Key)
        if r.short || len(r.data)-r.at>kai.NOTE_MAX {return false}
        bytes:=r.data[r.at:]
        o,e:=authority.org_read(b,org)
        if e!=.None {return settle(se,id,e)}
        _,from_member:=authority.org_role(&o,se.key)
        _,to_member:=authority.org_role(&o,to)
        if !from_member || !to_member {return settle(se,id,.Unauthorized)}
        from:=se.key
        delivered:u8
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if x.watch_org!=org || x.c==nil || x.c.peer!=to {continue}
            if event_put(&x,.Note,from[:],bytes) && delivered<255 {delivered+=1}
        }
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,{delivered})
    case .Holds:
        repo:=kai.read_value(r,kai.Repo_Id)
        revision:=kai.read_value(r,kai.Revision)
        ip:=kai.read_value(r,[4]u8)
        port:=u16(kai.read_value(r,u16le))
        if !whole(r) {return false}
        if _,member,_,_:=session_role(se,org);!member {return settle(se,id,.Unauthorized)}
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        watching:=x.watching && x.watch_org==org
        if watching {x.holds_repo,x.holds,x.meet_ip,x.meet_port=repo,revision,ip,port}
        sync.mutex_unlock(&sv.lock)
        if !watching {return refuse(se,id,.Invalid,"a connection says what it holds of an org it watches: watch the org first")}
        return answer(se,id)
    case .Sources:
        repo:=kai.read_value(r,kai.Repo_Id)
        revision:=kai.read_value(r,kai.Revision)
        ip:=kai.read_value(r,[4]u8)
        port:=u16(kai.read_value(r,u16le))
        if !whole(r) {return false}
        // The server introduces members alone, and to members alone: who left
        // the org meets nobody of it.
        o,e:=authority.org_read(b,org)
        if e!=.None {return settle(se,id,e)}
        if _,member:=authority.org_role(&o,se.key);!member {return settle(se,id,.Unauthorized)}
        if _,listed:=authority.org_repo(&o,repo);!listed {return settle(se,id,.Missing)}
        Source :: struct #packed {key:kai.Key,ip:[4]u8,port:u16le}
        Meet :: struct #packed {source:Source,repo:kai.Repo_Id,revision:kai.Revision}
        sources:[kai.SOURCES_MAX]Source
        found:=0
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if found==kai.SOURCES_MAX {break}
            if !x.open || !x.watching || x.watch_org!=org || x.c==nil || x.meet_port==0 || x.holds!=revision || x.holds_repo!=repo || x.c.peer==se.key {continue}
            if _,member:=authority.org_role(&o,x.c.peer);!member {continue}
            meet:=Meet{repo=repo,revision=revision}
            meet.source.key=se.key
            meet.source.ip,meet.source.port=meet_place(se.c,ip,port,x.c)
            if !event_put(&x,.Meet,mem.ptr_to_bytes(&meet)) {continue}
            sources[found].key=x.c.peer
            sources[found].ip,sources[found].port=meet_place(x.c,x.meet_ip,x.meet_port,se.c)
            found+=1
        }
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,{u8(found)},mem.slice_to_bytes(sources[:found]))
    case .Watch:
        if !whole(r) {return false}
        if _,member,_,_:=session_role(se,org);!member {return settle(se,id,.Unauthorized)}
        if se.outbox==nil {
            ob,oe:=new(Outbox)
            if oe!=nil {return refuse(se,id,.Failed,"the server ran out of memory: try again later")}
            ob.sv,ob.c=sv,se.c
            ob.thread=thread.create_and_start_with_poly_data(ob,outbox_run,server_context(sv))
            if ob.thread==nil {
                free(ob)
                return refuse(se,id,.Failed,"the server ran out of threads: try again later")
            }
            se.outbox=ob
        }
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        x.watching,x.watch_org,x.watch_id,x.outbox=true,org,id,se.outbox
        // What it held of the org it watched before is not said of this one.
        x.holds_repo,x.holds,x.meet_ip,x.meet_port={},{},{},0
        sync.mutex_unlock(&sv.lock)
        return answer(se,id)
    }
    return false
}

// --- The folder of documents ---

// A folder that keeps the authority's documents, one file each: its version
// is the SHA-256 of its bytes, and a write lands by a rename, under one lock.
// One process writes a folder; servers that share their state share a bucket.
Folder :: struct {
    root:string,
    lock:sync.Mutex,
    allocator:runtime.Allocator,
}

@(private)
folder_init :: proc(f:^Folder,root:string,allocator:runtime.Allocator) -> bool {
    f^={allocator=allocator}
    e:runtime.Allocator_Error
    f.root,e=strings.clone(root,allocator)
    return e==nil
}

@(private)
folder_destroy :: proc(f:^Folder) {
    delete(f.root,f.allocator)
    f^={}
}

folder_backing :: proc(f:^Folder) -> authority.Backing {
    return {data=f,get=folder_get,put=folder_put}
}

// The orgs whose documents the folder keeps, in the temp allocator.
@(private)
folder_orgs :: proc(f:^Folder) -> []kai.Org_Id {
    entries,_:=os.read_all_directory_by_path(strings.concatenate({f.root,"/org"},context.temp_allocator),context.temp_allocator)
    ids:=make([dynamic]kai.Org_Id,0,len(entries),context.temp_allocator)
    for x in entries {
        id:kai.Org_Id
        if kai.hex_parse(x.name,id[:]) {append(&ids,id)}
    }
    return ids[:]
}

@(private)
folder_read :: proc(f:^Folder,name:string,allocator:runtime.Allocator) -> (bytes:[]u8,version:authority.Version,error:authority.Error) {
    read,e:=os.read_entire_file(strings.concatenate({f.root,"/",name},context.temp_allocator),allocator)
    if e!=nil {
        if general,is_general:=e.(os.General_Error);is_general && general==.Not_Exist {return nil,{},.Missing}
        return nil,{},.Io
    }
    hash.hash_bytes_to_buffer(.SHA256,read,version[:])
    return read,version,.None
}

@(private)
folder_get :: proc(data:rawptr,name:string,allocator:runtime.Allocator) -> (bytes:[]u8,version:authority.Version,error:authority.Error) {
    f:=(^Folder)(data)
    sync.mutex_lock(&f.lock)
    defer sync.mutex_unlock(&f.lock)
    return folder_read(f,name,allocator)
}

@(private)
folder_put :: proc(data:rawptr,name:string,bytes:[]u8,expect:authority.Version) -> (version:authority.Version,error:authority.Error) {
    f:=(^Folder)(data)
    sync.mutex_lock(&f.lock)
    defer sync.mutex_unlock(&f.lock)
    _,held,e:=folder_read(f,name,context.temp_allocator)
    if e!=.None && e!=.Missing {return {},e}
    if held!=expect {return {},.Conflict}
    path:=strings.concatenate({f.root,"/",name},context.temp_allocator)
    if cut:=strings.last_index_byte(path,'/');cut>0 {os.make_directory_all(path[:cut])}
    temp:=strings.concatenate({path,".new"},context.temp_allocator)
    file,oe:=os.open(temp,{.Write,.Create,.Trunc},{.Read_User,.Write_User})
    if oe!=nil {return {},.Io}
    n,we:=os.write(file,bytes)
    se:=os.sync(file)
    os.close(file)
    if we!=nil || se!=nil || n!=len(bytes) || os.rename(temp,path)!=nil {
        os.remove(temp)
        return {},.Io
    }
    hash.hash_bytes_to_buffer(.SHA256,bytes,version[:])
    return version,.None
}
