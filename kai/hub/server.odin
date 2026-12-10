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
GUEST_SEATS :: 32            // connections of devices that are members of no org, in all
GUESTS_PER_ADDRESS :: 4      // and from one address
GUEST_FRAME :: 256<<10       // bytes of the longest message a guest sends: every request but chunks fits
STOP_SECONDS :: 10           // an upload under way when the server stops has this long to end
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
    host:string,  // the address to bind, IPv4 or IPv6 (:: takes both); "": every IPv4 interface
    port:int,     // 0: kai.KAI_PORT; -1: one the system chooses
    open:bool,    // anyone may make an org, else only who holds the operator's secret (open.odin)
    open_quota:i64, // bytes the repositories of an org made freely on an open server may hold; 0: OPEN_QUOTA
    max_orgs:int, // 0: ORGS_DEFAULT
    quota:i64,    // bytes the repositories of one org may hold, but of one made freely on an open server; 0: no bound
    cache_quota:i64, // bytes the cache of one org may hold, past which a Put is refused until a sweep forgets the outputs asked for longest ago, down to CACHE_LOW percent; 0: no bound
    cache_ttl:time.Duration, // an output of a cache nobody asked for this long goes at the next sweep; 0: CACHE_TTL_DAYS
    first_request:time.Duration, // 0: FIRST_REQUEST_SECONDS
    idle:time.Duration, // 0: IDLE_SECONDS
    stop:time.Duration, // 0: STOP_SECONDS
    sweeps:bool,        // a thread of the server sweeps every SWEEP_SECONDS (server_sweep)
    connections:int,    // 0: SERVER_CONNECTIONS
    guests:int,         // 0: GUEST_SEATS
    guests_per_address:int, // 0: GUESTS_PER_ADDRESS
    http:string,  // IPv4 host:port of the web view, plain HTTP for a TLS proxy before it; "": none
    web:string,   // the address a browser opens the web view at, through that proxy (https://kai.example.com); "": http://<http>
    sweep_reclaim:bool, // its sweeps take what no ref reaches and no upload under way sent off the disk at once, but what an earlier process wrote within store.GRACE, and one is made as it starts (--reclaim; store.Sweep_Options.reclaim)
    pauses:[kai.TEST_ONLY]^Pauses, // where a test stops this server (pause)
    replica_of:string,  // host:port#key of the server this one follows (replica.odin); "": it takes writes
    replica_operator:[32]u8, // the operator's secret of that server, which lets this one read all it keeps
}

Server :: struct {
    options:Server_Options,
    root:string,
    identity:kai.Identity,
    operator:[32]u8,        // the secret that lets its holder make an org
    folder:Folder,
    backing:authority.Backing,
    listener:net.TCP_Socket,
    port:int,
    members_lock:sync.Mutex, // of the two that follow
    members:map[kai.Key]struct{}, // the devices that are members of an org, as last read (server_member)
    members_read:time.Tick,
    lock:sync.Mutex,        // of what follows
    slots:[]Slot,
    orgs:map[kai.Org_Id]^Org_Stores,
    senders:map[Sender]int, // connections of a device that send to a repository now (upload_goes_on)
    ended:sync.Cond,        // a slot was freed
    settled:sync.Cond,      // a store ended opening, or a request gave back one that is being removed
    stopping:bool,          // atomic
    accept:^thread.Thread,
    sweeper:^thread.Thread, // with options.sweeps
    web:Web,
    open:Open_Ledger,       // the free orgs an open server's addresses made
    replica:^thread.Thread, // with options.replica_of: what follows that server
    replica_rounds:int,     // atomic: whole rounds of the replica so far
    allocator:runtime.Allocator,
}

// Opens the server's state under options.root and starts listening.
server_start :: proc(sv:^Server,options:Server_Options,allocator:=context.allocator) -> (why:string,ok:bool) {
    sv^={options=options,allocator=allocator}
    if sv.options.max_orgs<=0 {sv.options.max_orgs=ORGS_DEFAULT}
    if sv.options.stop<=0 {sv.options.stop=STOP_SECONDS*time.Second}
    if sv.options.connections<=0 {sv.options.connections=SERVER_CONNECTIONS}
    if sv.options.guests<=0 {sv.options.guests=GUEST_SEATS}
    if sv.options.guests_per_address<=0 {sv.options.guests_per_address=GUESTS_PER_ADDRESS}
    if os.make_directory_all(options.root)!=nil && !os.is_dir(options.root) {return fmt.tprintf("%s could not be made: choose a folder this user may write",options.root),false}
    me:runtime.Allocator_Error
    if sv.root,me=strings.clone(options.root,allocator);me!=nil {return "memory ran out",false}
    if sv.options.replica_of,me=strings.clone(options.replica_of,allocator);me!=nil {
        delete(sv.root,allocator)
        return "memory ran out",false
    }
    fail :: proc(sv:^Server,why:string) -> (string,bool) {
        server_free(sv)
        return why,false
    }
    if why:=server_secrets(sv);why!="" {return fail(sv,why)}
    if !folder_init(&sv.folder,strings.concatenate({sv.root,"/state"},context.temp_allocator),allocator) {return fail(sv,"memory ran out")}
    sv.backing=folder_backing(&sv.folder)
    sv.orgs=make(map[kai.Org_Id]^Org_Stores,allocator)
    sv.senders=make(map[Sender]int,allocator)
    sv.members=make(map[kai.Key]struct{},allocator)
    if sv.slots,me=make([]Slot,sv.options.connections,allocator);me!=nil {return fail(sv,"memory ran out")}
    address:net.Address=net.IP4_Any
    if options.host!="" {
        address=net.parse_address(options.host)
        if address==nil {return fail(sv,"--host takes an IPv4 or an IPv6 address (:: for both)")}
    }
    port:=options.port==0?kai.KAI_PORT:max(options.port,0)
    listener,listening:=kai.socket_listen({address,port})
    if !listening {return fail(sv,fmt.tprintf("TCP port %d of %s is taken, or this machine has no such address: choose another --port or --host",port,options.host!=""?options.host:"0.0.0.0"))}
    kai.socket_size(listener)
    sv.listener,sv.port=listener,port
    if bound,be:=net.bound_endpoint(listener);be==nil {sv.port=bound.port}
    if options.http!="" {
        if why,started:=web_start(sv,options.http,options.web);!started {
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
    // A replica writes only what it follows: the server it follows sweeps.
    if sv.options.replica_of!="" {
        sv.options.sweeps,sv.options.sweep_reclaim=false,false
        sv.replica=thread.create_and_start_with_poly_data(sv,replica_run,server_context(sv))
    }
    if sv.options.sweeps {
        sv.sweeper=thread.create_and_start_with_poly_data(sv,proc(sv:^Server) {
            defer kai.thread_end()
            if sv.options.sweep_reclaim {
                free_all(context.temp_allocator)
                server_sweep(sv)
            }
            for {
                for waited:=time.Duration(0);waited<SWEEP_SECONDS*time.Second;waited+=RECEIVE_SLICE {
                    if sync.atomic_load(&sv.stopping) {return}
                    time.sleep(RECEIVE_SLICE)
                }
                free_all(context.temp_allocator)
                server_sweep(sv)
            }
        },server_context(sv))
    }
    return "",true
}

// Reads the server's secrets, the one place that does: the seed of its key,
// then the operator's secret, 32 bytes each, in the file options.key names,
// made random and owner-only the first time (kai.secret_file). why: "", or
// what to do about a file that gives none.
@(private)
server_secrets :: proc(sv:^Server) -> (why:string) {
    file:=sv.options.key
    if file=="" {file=strings.concatenate({sv.root,"/",KEY_FILE},context.temp_allocator)}
    if cut:=strings.last_index_any(file,"/\\");cut>0 && !os.is_dir(file[:cut]) {
        return fmt.tprintf("%s is no folder: make it, or name with --key a file in a folder there is",file[:cut])
    }
    secrets:[64]u8
    defer crypto.zero_explicit(&secrets,size_of(secrets))
    if kai.secret_file(file,secrets[:])==.None {
        copy(sv.identity.seed[:],secrets[:32])
        copy(sv.operator[:],secrets[32:])
        if kai.identity_derive(&sv.identity) {return ""}
    }
    return "the server's key does not read: give this user access to its file (--key)"
}

// Stops the server: it admits nobody more, each connection ends once the
// request it serves is answered, one that uploads once its Put_End is, and
// after options.stop what still runs is cut. Then it waits for every thread
// and closes the stores, which seals what they wrote: nothing the server
// answered for is lost.
server_stop :: proc(sv:^Server) {
    web_stop(sv)
    sync.mutex_lock(&sv.lock)
    sync.atomic_store(&sv.stopping,true)
    // A connection that proved no key yet has nothing in flight.
    for x in sv.slots {
        if x.open && x.c==nil {net.shutdown(x.socket,.Both)}
    }
    sync.mutex_unlock(&sv.lock)
    pause_stop(sv)
    // The accept wakes for a connection to where it listens: its own address, or this machine's of that family.
    wake:=net.Endpoint{net.IP4_Loopback,sv.port}
    if bound,be:=net.bound_endpoint(sv.listener);be==nil {
        switch a in bound.address {
        case net.IP4_Address: if a!=net.IP4_Any {wake.address=a}
        case net.IP6_Address: wake.address=a==net.IP6_Any?net.IP6_Loopback:a
        }
    }
    if s,e:=net.dial_tcp_from_endpoint(wake);e==nil {net.close(s)}
    thread.join(sv.accept)
    thread.destroy(sv.accept)
    net.close(sv.listener)
    if sv.replica!=nil {
        thread.join(sv.replica)
        thread.destroy(sv.replica)
    }
    // A sweep under way ends at the next repository.
    if sv.sweeper!=nil {
        thread.join(sv.sweeper)
        thread.destroy(sv.sweeper)
    }
    began:=time.tick_now()
    cut:=false
    sync.mutex_lock(&sv.lock)
    for {
        open:=false
        for slot in sv.slots {open||=slot.open}
        if !open {break}
        left:=sv.options.stop-time.tick_since(began)
        if cut || left>0 {
            if cut {sync.cond_wait(&sv.ended,&sv.lock)} else {sync.cond_wait_with_timeout(&sv.ended,&sv.lock,left)}
            continue
        }
        cut=true
        for x in sv.slots {
            if x.open && x.c!=nil {kai.conn_close(x.c)}
        }
    }
    sync.mutex_unlock(&sv.lock)
    server_free(sv)
}

@(private)
server_free :: proc(sv:^Server) {
    for _,o in sv.orgs {
        for _,k in o.repos {
            if k.open {store.close(&k.s)}
            kai.graph_destroy(&k.graph)
            free(k,sv.allocator)
        }
        delete(o.repos)
        if o.cache.open {store.close(&o.cache.s)}
        delete(o.cache_used)
        free(o,sv.allocator)
    }
    delete(sv.orgs)
    delete(sv.senders)
    delete(sv.members)
    delete(sv.slots,sv.allocator)
    delete(sv.web.links)
    delete(sv.web.sessions)
    delete(sv.web.address_text,sv.allocator)
    delete(sv.open.made)
    folder_destroy(&sv.folder)
    crypto.zero_explicit(&sv.identity,size_of(kai.Identity))
    crypto.zero_explicit(&sv.operator,32)
    delete(sv.root,sv.allocator)
    delete(sv.options.replica_of,sv.allocator)
    crypto.zero_explicit(&sv.options.replica_operator,32)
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
        socket,accepted,e:=net.accept_tcp(sv.listener)
        remote:=kai.endpoint_plain(accepted)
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
    guest:bool,          // its device is a member of no org and used no token: it holds a guest's seat
    replica:bool,        // it proved the operator's secret (Orgs_List): a server that follows this one, which reads all of every org
    raw:[]u8,            // store.CHUNK_MAX bytes, made with out the first time chunks are asked or sent (caller_chunks)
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
    // Once proved, the limits are the key's: one key holds few connections,
    // and the devices that are members of no org hold few seats together and
    // fewer from one address, so the seats of members are never theirs.
    member:=server_member(sv,c.peer)
    sync.mutex_lock(&sv.lock)
    same,guests,near:=0,0,0
    for x in sv.slots {
        if !x.open || x.c==nil {continue}
        if x.c.peer==c.peer {same+=1}
        if x.guest {
            guests+=1
            if x.address==sv.slots[slot].address {near+=1}
        }
    }
    admitted:=same<CONNECTIONS_PER_KEY && (member || guests<sv.options.guests && near<sv.options.guests_per_address)
    if admitted {sv.slots[slot].proved,sv.slots[slot].c,sv.slots[slot].guest=true,c,!member}
    sync.mutex_unlock(&sv.lock)
    if !admitted {return}
    kai.conn_patience(c,RECEIVE_SLICE)
    se:=Caller{sv=sv,slot=slot,c=c,key=c.peer,guest=!member}
    defer crypto.zero_explicit(&se.tokens,size_of(se.tokens))
    defer watch_end(&se)
    defer upload_leave(&se)
    defer {
        delete(se.raw)
        kai.chunk_out_destroy(&se.out)
    }
    buffer:[]u8
    defer delete(buffer)
    first:=true
    for {
        free_all(context.temp_allocator)
        // What a connection receives into is its class's: a guest's holds no chunks.
        if size:=(se.guest?GUEST_FRAME:kai.FRAME_MAX)+kai.NOISE_TAG;len(buffer)!=size {
            delete(buffer)
            be:runtime.Allocator_Error
            if buffer,be=make([]u8,size);be!=nil {return}
        }
        wait:=sv.options.idle>0?sv.options.idle:IDLE_SECONDS*time.Second
        if first {wait=sv.options.first_request>0?sv.options.first_request:FIRST_REQUEST_SECONDS*time.Second}
        if se.outbox!=nil {wait=0}
        // An upload under way when the server stops goes on to its Put_End (server_stop).
        kind,body,ok:=kai.conn_receive(c,buffer,se.put_open?nil:&sv.stopping,wait)
        if !ok || len(body)<4 {return}
        first=false
        id:=u32(body[0])|u32(body[1])<<8|u32(body[2])<<16|u32(body[3])<<24
        r:=kai.Reader{data=body[4:]}
        if !request(&se,kind,id,&r) {return}
    }
}

// Whether key is a member of an org of this server, asked as a connection
// proves it: the members of every org are read again at most every
// ROLE_SECONDS, so a crowd of keys the server never saw costs it one reading
// of its orgs.
@(private)
server_member :: proc(sv:^Server,key:kai.Key) -> bool {
    sync.mutex_lock(&sv.members_lock)
    defer sync.mutex_unlock(&sv.members_lock)
    if sv.members_read=={} || time.tick_since(sv.members_read)>ROLE_SECONDS*time.Second {
        clear(&sv.members)
        orgs,_:=authority.orgs_list(sv.backing)
        for org in orgs {
            if o,e:=authority.org_read(sv.backing,org);e==.None {
                for m in o.members {sv.members[m.key]={}}
            }
        }
        sv.members_read=time.tick_now()
    }
    return key in sv.members
}

// Gives a guest's connection a member's seat: its device is a member of an
// org, whose next connections are a member's at once, or bears a token of one.
@(private)
caller_admit :: proc(se:^Caller,member:bool) {
    if member {
        sync.mutex_lock(&se.sv.members_lock)
        se.sv.members[se.key]={}
        sync.mutex_unlock(&se.sv.members_lock)
    }
    if !se.guest {return}
    se.guest=false
    sync.mutex_lock(&se.sv.lock)
    se.sv.slots[se.slot].guest=false
    sync.mutex_unlock(&se.sv.lock)
}

// Makes what a session sends and takes chunks with, the first time it does.
@(private)
caller_chunks :: proc(se:^Caller) -> bool {
    if se.raw!=nil {return true}
    raw,re:=make([]u8,store.CHUNK_MAX)
    out,oe:=kai.chunk_out_make(se.c,.Chunks,nil)
    if re!=nil || oe!=.None {
        delete(raw)
        kai.chunk_out_destroy(&out)
        return false
    }
    se.raw,se.out=raw,out
    return true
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
    }
    if !whole(r) {return false}
    return pending(se,id,what)
}

// Serves one request; false ends the connection: a body that does not parse,
// a chunk that is not its address, a send that failed.
@(private)
request :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool {
    if kind==.Web_Link {return request_web_link(se,id,r)}
    if kind==.Orgs_List {return request_orgs_list(se,id,r)}
    org:=kai.read_value(r,kai.Org_Id)
    if se.sv.options.replica_of!="" {
        if served,refused:=replica_refuses(se,kind,id,org,r);refused {return served}
    }
    #partial switch kind {
    case .Org_Create,.Org_Read,.Member_Set,.Member_Remove,.Repo_Set,.Repo_Remove,.Invite_Make,.Invite_Redeem,.Invite_Drop,.Token_Make,.Token_Drop,
         .Refs_Read,.Head_Set,.Bookmark_Move,.Hold_Set,.Hold_Drop,.Holds,.Sources,.Audit_Read:
        served:=request_refs(se,kind,id,org,r)
        // A guest that made an org or redeemed an invite is a member from here on.
        if se.guest && served && (kind==.Org_Create || kind==.Invite_Redeem) {
            se.standing={}
            session_standing(se,org)
        }
        return served
    case .Missing,.Put,.Put_End,.Get,.Graph,.Cache_Get,.Cache_Put:
        if !caller_chunks(se) {return false}
        if kind==.Cache_Get || kind==.Cache_Put {return request_cache(se,kind,id,org,r)}
        return request_storage(se,kind,id,org,r)
    case .Token_Use,.Watch,.Note: return request_admit(se,kind,id,org,r)
    case .Org_Policy,.Cache_Purge,.Cache_Stats: return request_cache(se,kind,id,org,r)
    case .Obliterate: return request_pending(se,kind,id,r)
    }
    return false
}
