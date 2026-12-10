package hub

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:store"

// The Kai server: the one authority of its orgs. It keeps who is in each org
// and where each repository's bookmarks are (kai/authority, over a folder of
// documents), every chunk its members push, in a store per repository, and
// the outputs of each org's cache in another, so evicting the cache never
// touches history and a reader of one repository is served nothing of
// another. A machine connects, proves its device key in the handshake, asks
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
KEY_FILE :: "key" // under the root, where the server's secrets are while options.key names no file

Server_Options :: struct {
    root:string,
    key:string,   // the file of the server's secrets (server_secrets); "": <root>/key
    host:string,  // IPv4 to bind; "" for every interface
    port:int,     // 0: kai.KAI_PORT; -1: one the system chooses
    open:bool,    // anyone may make an org, else only who holds the operator's secret
    max_orgs:int, // 0: ORGS_DEFAULT
    quota:i64,    // bytes the repositories of one org may hold; 0: no bound
    cache_quota:i64, // bytes the cache of one org may hold, past which a Put is refused until a sweep forgets the outputs asked for longest ago; 0: no bound
    first_request:time.Duration, // 0: FIRST_REQUEST_SECONDS
    idle:time.Duration, // 0: IDLE_SECONDS
    http:string,  // IPv4 host:port of the web view, plain HTTP for a TLS proxy before it; "": none
    sweep_reclaim:bool, // its sweeps take what no ref reaches and no upload under way sent off the disk at once, but what an earlier process wrote within store.GRACE, and one is made as it starts (--reclaim; store.Sweep_Options.reclaim)
    pauses:[kai.TEST_ONLY]^Pauses, // where a test stops this server (pause)
}

Server :: struct {
    options:Server_Options,
    root:string,
    s:store.Store,          // <root>/server: where the web view's accounts are kept
    identity:kai.Identity,
    operator:[32]u8,        // the secret that lets its holder make an org
    folder:Folder,
    backing:authority.Backing,
    listener:net.TCP_Socket,
    port:int,
    lock:sync.Mutex,        // of what follows
    slots:[SERVER_CONNECTIONS]Slot,
    orgs:map[kai.Org_Id]^Org_Stores,
    senders:map[Sender]int, // connections of a device that send to a repository now (upload_goes_on)
    ended:sync.Cond,        // a slot was freed
    drained:sync.Cond,      // a request gave back a store that is being removed
    stopping:bool,          // atomic
    accept:^thread.Thread,
    web:Web,
    allocator:runtime.Allocator,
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
    if !server_secrets(sv) {return fail(sv,"the server's key does not read: give this user access to its file (--key)")}
    if !folder_init(&sv.folder,strings.concatenate({sv.root,"/state"},context.temp_allocator),allocator) {return fail(sv,"memory ran out")}
    sv.backing=folder_backing(&sv.folder)
    sv.orgs=make(map[kai.Org_Id]^Org_Stores,allocator)
    sv.senders=make(map[Sender]int,allocator)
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

// Reads the server's secrets, the one place that does: the seed of its key,
// then the operator's secret, 32 bytes each, in the file options.key names,
// made random and owner-only the first time (kai.secret_file).
@(private)
server_secrets :: proc(sv:^Server) -> bool {
    file:=sv.options.key
    if file=="" {file=strings.concatenate({sv.root,"/",KEY_FILE},context.temp_allocator)}
    secrets:[64]u8
    defer crypto.zero_explicit(&secrets,size_of(secrets))
    if kai.secret_file(file,secrets[:])!=.None {return false}
    copy(sv.identity.seed[:],secrets[:32])
    copy(sv.operator[:],secrets[32:])
    return kai.identity_derive(&sv.identity)
}

// Ends every connection, waits for its thread and closes the stores.
server_stop :: proc(sv:^Server) {
    web_stop(sv)
    sync.mutex_lock(&sv.lock)
    sync.atomic_store(&sv.stopping,true)
    sync.mutex_unlock(&sv.lock)
    pause_stop(sv)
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
        for _,k in o.repos {
            if k.open {store.close(&k.s)}
            free(k,sv.allocator)
        }
        delete(o.repos)
        if o.cache.open {store.close(&o.cache.s)}
        delete(o.cache_used)
        free(o,sv.allocator)
    }
    delete(sv.orgs)
    delete(sv.senders)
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
    standing:Standing,   // what it is in the org and the repository it asked of last
    put_open:bool,       // a Put came since the last Put_End
    put_org:kai.Org_Id,  // the org of those Puts
    put_repo:kai.Repo_Id, // and their repository, or the org's cache
    put_chunks:u32,      // kept since the last Put_End
    put_bytes:u64,
    put_refusal:kai.Refusal, // the first refusal since the last Put_End
    upload:Sending,      // what it sends that no ref it wrote names yet
    outbox:^Outbox,      // once it watches
    raw:[]u8,            // store.CHUNK_MAX bytes
    out:kai.Chunk_Out,
}

// A token the session uses: its scopes, read again with the session's role.
@(private)
Session_Token :: struct {org:kai.Org_Id,secret:[32]u8,scopes:authority.Scopes}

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
    defer watch_end(&se)
    defer upload_leave(&se)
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
    case .Locked,.Mounted: return .Locked
    case .Busy,.Conflict: return .Busy
    case .Corrupt,.Out_Of_Memory,.Io: return .Failed
    case .Diverged: return .Diverged
    case .Stale: return .Stale
    case .Gone: return .Gone
    }
    return .Failed
}

// --- Requests ---

// Whether a request's body was read whole and nothing follows it.
@(private)
whole :: proc(r:^kai.Reader) -> bool {return !r.short && r.at==len(r.data)}

// Refuses what no server does yet, once its request was read whole.
@(private)
pending :: proc(se:^Caller,id:u32,what:string) -> bool {
    return refuse(se,id,.Invalid,fmt.tprintf("this server does not %s yet",what))
}

// Reads whole a request no server serves yet and refuses it.
@(private)
request_pending :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool {
    what:string
    #partial switch kind {
    case .Obliterate:
        kai.read_value(r,kai.Repo_Id)
        count:=int(kai.read_value(r,u16le))
        if r.short || count>authority.OBLITERATED_MAX {return false}
        for _ in 0..<count {kai.read_value(r,store.Hash)}
        what="remove content from a repository for good"
    case .Org_Policy:
        if kai.read_value(r,u8)>u8(max(authority.Cache_Policy)) {return false}
        what="set who writes an org's cache"
    case .Cache_Purge:
        kai.read_value(r,kai.Key)
        kai.read_value(r,i64le)
        what="purge an org's cache"
    case .Cache_Stats: what="count an org's cache"
    case .Audit_Read:
        kai.read_value(r,u16le)
        what="keep a log of what changes an org"
    case .Orgs_List: what="list its orgs"
    }
    if !whole(r) {return false}
    return pending(se,id,what)
}

// Serves one request; false ends the connection: a body that does not parse,
// a chunk that is not its address, a send that failed.
@(private)
request :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool {
    if kind==.Web_Login {return request_web_login(se,id,r)}
    if kind==.Orgs_List {return request_pending(se,kind,id,r)}
    org:=kai.read_value(r,kai.Org_Id)
    #partial switch kind {
    case .Org_Create,.Org_Read,.Member_Set,.Member_Remove,.Repo_Set,.Repo_Remove,.Invite_Make,.Invite_Redeem,.Invite_Drop,.Token_Make,.Token_Drop,
         .Refs_Read,.Head_Set,.Bookmark_Move,.Hold_Set,.Hold_Drop,.Holds,.Sources:
        return request_refs(se,kind,id,org,r)
    case .Missing,.Put,.Put_End,.Get,.Graph: return request_storage(se,kind,id,org,r)
    case .Cache_Get,.Cache_Put: return request_cache(se,kind,id,org,r)
    case .Token_Use,.Watch,.Note: return request_admit(se,kind,id,org,r)
    case .Obliterate,.Org_Policy,.Cache_Purge,.Cache_Stats,.Audit_Read: return request_pending(se,kind,id,r)
    }
    return false
}
