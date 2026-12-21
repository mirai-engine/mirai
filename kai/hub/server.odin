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
import wire "mirai:net"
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
    s3:S3_Config,
    http_addr,web_root:string,
    public_play:string,
    play_port:int, // 0: disabled, -1: choose a free TCP port
    trusted_proxy:kai.Ip,
    release_open:bool,
    release_allow:[]kai.Key,
    release_max_bytes:i64, // per artifact
    release_quota:i64, // sealed and staging bytes together
    root:string,
    key:string,   // the file of the server's secrets (server_secrets); "": <root>/key
    host:string,  // the address to bind, IPv4 or IPv6 (:: takes both); "": every IPv4 interface
    port:int,     // 0: kai.KAI_PORT; -1: one the system chooses
    open:bool,    // anyone may make an org, else only who holds the operator's secret (open.odin)
    open_quota:i64, // override for self-service Free orgs
    max_orgs:int, // 0: ORGS_DEFAULT
    quota:i64, // override for operator-created Free orgs
    free_quota,pro_quota,pro_cache_quota,pro_relay_quota:i64,
    relay_enabled:bool,
    billing:Billing_Config,
    cache_ttl:time.Duration, // an output of a cache nobody asked for this long goes at the next sweep; 0: store.CACHE_TTL
    first_request:time.Duration, // 0: FIRST_REQUEST_SECONDS
    idle:time.Duration, // 0: IDLE_SECONDS
    stop:time.Duration, // 0: STOP_SECONDS
    sweeps:bool,        // a thread of the server sweeps every SWEEP_SECONDS (server_sweep)
    connections:int,    // 0: SERVER_CONNECTIONS
    guests:int,         // 0: GUEST_SEATS
    guests_per_address:int, // 0: GUESTS_PER_ADDRESS
    sweep_reclaim:bool, // its sweeps take what no ref reaches and no upload under way sent off the disk at once, but what an earlier process wrote within store.GRACE, and one is made as it starts (--reclaim; store.Sweep_Options.reclaim)
    pauses:[kai.TEST_ONLY]^Pauses, // where a test stops this server (pause)
}

Server :: struct {
    fence:sync.RW_Mutex,
    accounts:Accounts,
    billing_lock:sync.Mutex,
    membership_lock:sync.Mutex, // membership changes and device bindings
    matches:Match_Service,
    http:Play_Http,
    play:Service_Listener,
    options:Server_Options,
    root:string,
    objects:Object_Store,
    s3:S3_Client,
    release_lock:sync.Mutex, // staging files and release_used
    sealing:map[Object_Key]bool,
    staged:map[kai.Key]Stage_Usage,
    release_used:i64, // -1 until measured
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
    ddc_peers:map[int]DDC_Peer, // watching slot, under lock
    threads:[]^thread.Thread, // the connection thread of each slot, joined by the accept thread, then by server_stop
    orgs:map[kai.Org_Id]^Org_Stores,
    senders:map[Sender]int, // connections of a device that send to a repository now (upload_goes_on)
    ended:sync.Cond,        // a slot was freed
    settled:sync.Cond,      // a store ended opening, or a request gave back one that is being removed
    stopping:bool,          // atomic
    accept:^thread.Thread,
    sweeper:^thread.Thread, // with options.sweeps
    open:Open_Ledger,       // the free orgs an open server's addresses made
    echo:Echo,              // the UDP of live sessions (echo.odin)
    allocator:runtime.Allocator,
}

// Opens the server's state under options.root and starts listening.
server_start :: proc(sv:^Server,options:Server_Options,allocator:=context.allocator) -> (why:string,ok:bool) {
    sv^={options=options,allocator=allocator,release_used=-1}
    cfg:=&sv.options
    if cfg.free_quota<0 || cfg.pro_quota<0 || cfg.pro_cache_quota<0 ||
       cfg.pro_relay_quota<0 || cfg.billing.grace_seconds<0 ||
       cfg.billing.grace_seconds>36500*86400 || cfg.quota<0 || cfg.open_quota<0 {
        return "invalid plan limits",false
    }
    if cfg.free_quota==0 {cfg.free_quota=OPEN_QUOTA}
    if cfg.pro_quota==0 {cfg.pro_quota=100<<30}
    if cfg.pro_cache_quota==0 {cfg.pro_cache_quota=20<<30}
    if cfg.pro_relay_quota==0 {cfg.pro_relay_quota=10<<30}
    if cfg.billing.grace_seconds==0 {cfg.billing.grace_seconds=7*86400}
    if options.play_port < -1 || options.play_port>65535 ||
       options.public_play!="" && !wire.play_service_valid(options.public_play) {
        return "invalid --play-port or --public-play address",false
    }
    if options.release_max_bytes<0 || options.release_max_bytes>kai.RELEASE_BYTES_MAX ||
       options.release_quota<0 {return "invalid release byte limit",false}
    if options.release_max_bytes==0 {sv.options.release_max_bytes=2<<30}
    if options.release_quota==0 {sv.options.release_quota=32<<30}
    if sv.options.max_orgs<=0 {sv.options.max_orgs=ORGS_DEFAULT}
    if sv.options.stop<=0 {sv.options.stop=STOP_SECONDS*time.Second}
    if sv.options.connections<=0 {sv.options.connections=SERVER_CONNECTIONS}
    if sv.options.guests<=0 {sv.options.guests=GUEST_SEATS}
    if sv.options.guests_per_address<=0 {sv.options.guests_per_address=GUESTS_PER_ADDRESS}
    if os.make_directory_all(options.root)!=nil && !os.is_dir(options.root) {return fmt.tprintf("%s could not be made: choose a folder this user may write",options.root),false}
    me:runtime.Allocator_Error
    if sv.root,me=strings.clone(options.root,allocator);me!=nil {return "memory ran out",false}
    fail :: proc(sv:^Server,why:string) -> (string,bool) {
        server_free(sv)
        return why,false
    }
    if !objects_open(sv,options.s3) {return fail(sv,"invalid R2 configuration")}
    if why:=server_secrets(sv);why!="" {return fail(sv,why)}
    if !folder_init(&sv.folder,strings.concatenate({sv.root,"/state"},context.temp_allocator),allocator) {return fail(sv,"memory ran out")}
    if !accounts_open(&sv.accounts,sv.root) {
        return fail(sv,"cannot open accounts.db with schema version 2")
    }
    sv.backing=folder_backing(&sv.folder)
    sv.backing.accounts={&sv.accounts,account_resolve}
    sv.orgs=make(map[kai.Org_Id]^Org_Stores,allocator)
    sv.sealing=make(map[Object_Key]bool,allocator)
    sv.staged=make(map[kai.Key]Stage_Usage,allocator)
    sv.senders=make(map[Sender]int,allocator)
    sv.members=make(map[kai.Key]struct{},allocator)
    if sv.matches.live,me=make([]Match_Live,1024,allocator);me!=nil {
        return fail(sv,"memory ran out")
    }
    if sv.slots,me=make([]Slot,sv.options.connections,allocator);me!=nil {return fail(sv,"memory ran out")}
    if sv.threads,me=make([]^thread.Thread,sv.options.connections,allocator);me!=nil {return fail(sv,"memory ran out")}
    address:net.Address=net.IP4_Any
    if options.host!="" {
        address=net.parse_address(options.host)
        if address==nil {return fail(sv,"--host takes an IPv4 or an IPv6 address (:: for both)")}
    }
    if options.port<0 {
        // Pick a port free on both UDP and TCP, jumping randomly on retry so
        // excluded port ranges (e.g. Windows Hyper-V/WinNAT blocks) never stall it.
        bound_ok:=false
        why_bind:=""
        for attempt in 0..<32 {
            want:=0
            if attempt>0 {
                r:[2]u8
                crypto.rand_bytes(r[:])
                want=20000+int(u16(r[0])|u16(r[1])<<8)%40000
            }
            udp,ue:=net.make_bound_udp_socket(address,want)
            if ue!=nil {
                why_bind=fmt.tprintf("UDP port %d is taken: choose another --port, or free it for the echo of live sessions",want)
                continue
            }
            ep,be:=net.bound_endpoint(udp)
            if be!=nil || ep.port<=0 {
                net.close(udp)
                why_bind="could not read bound UDP port"
                continue
            }
            listener,listening:=kai.socket_listen({address,ep.port})
            if !listening {
                net.close(udp)
                why_bind=fmt.tprintf("TCP port %d of %s is taken, or this machine has no such address: choose another --port or --host",ep.port,options.host!=""?options.host:"0.0.0.0")
                continue
            }
            kai.socket_size(listener)
            sv.listener,sv.port=listener,ep.port
            if why_echo,started:=echo_start_socket(sv,udp);!started {
                net.close(listener)
                sv.listener={}
                return fail(sv,why_echo)
            }
            bound_ok=true
            break
        }
        if !bound_ok {return fail(sv,why_bind)}
    } else {
        port:=options.port==0?kai.KAI_PORT:options.port
        listener,listening:=kai.socket_listen({address,port})
        if !listening {return fail(sv,fmt.tprintf("TCP port %d of %s is taken, or this machine has no such address: choose another --port or --host",port,options.host!=""?options.host:"0.0.0.0"))}
        kai.socket_size(listener)
        sv.listener,sv.port=listener,port
        if bound,be:=net.bound_endpoint(listener);be==nil {sv.port=bound.port}
        if why,started:=echo_start(sv,address);!started {
            net.close(listener)
            sv.listener={}
            return fail(sv,why)
        }
    }
    sv.accept=thread.create_and_start_with_poly_data(sv,server_accept_run,server_context(sv))
    if sv.accept==nil {
        sync.atomic_store(&sv.stopping,true)
        echo_stop(sv)
        net.close(sv.listener)
        return fail(sv,"the server's thread does not start: memory ran out")
    }
    if options.play_port!=0 &&
       !service_start(&sv.play,sv,{address,max(0,options.play_port)},play_run) {
        server_stop(sv)
        return "cannot bind --play-port",false
    }
    if options.http_addr!="" && !http_start(sv) {
        server_stop(sv)
        return "cannot bind --http-addr or open --web-root",false
    }
    if sv.options.sweeps {
        sv.sweeper=thread.create_and_start_with_poly_data(sv,proc(sv:^Server) {
            defer kai.thread_end()
            if sv.options.sweep_reclaim {
                free_all(context.temp_allocator)
                sync.rw_mutex_shared_lock(&sv.fence)
                server_sweep(sv)
                sync.rw_mutex_shared_unlock(&sv.fence)
            }
            for {
                for waited:=time.Duration(0);waited<SWEEP_SECONDS*time.Second;waited+=RECEIVE_SLICE {
                    if sync.atomic_load(&sv.stopping) {return}
                    time.sleep(RECEIVE_SLICE)
                }
                free_all(context.temp_allocator)
                sync.rw_mutex_shared_lock(&sv.fence)
                server_sweep(sv)
                sync.rw_mutex_shared_unlock(&sv.fence)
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

@(private)
wake_listener :: proc(listener:net.TCP_Socket,port:int) {
    // Connect to the bound address or the loopback of its family to wake accept.
    wake:=net.Endpoint{net.IP4_Loopback,port}
    if bound,be:=net.bound_endpoint(listener);be==nil {
        switch a in bound.address {
        case net.IP4_Address: if a!=net.IP4_Any {wake.address=a}
        case net.IP6_Address: wake.address=a==net.IP6_Any?net.IP6_Loopback:a
        }
    }
    if s,e:=net.dial_tcp_from_endpoint(wake);e==nil {net.close(s)}
}

// Stops the server: it admits nobody more, each connection ends once the
// request it serves is answered, one that uploads once its Put_End is, and
// after options.stop what still runs is cut. Then it waits for every thread
// and closes the stores, which seals what they wrote: nothing the server
// answered for is lost.
server_stop :: proc(sv:^Server) {
    sync.mutex_lock(&sv.lock)
    sync.atomic_store(&sv.stopping,true)
    // A connection that proved no key yet has nothing in flight.
    for x in sv.slots {
        if x.open && x.c==nil {net.shutdown(x.socket,.Both)}
    }
    sync.mutex_unlock(&sv.lock)
    pause_stop(sv)
    http_stop(sv)
    service_stop(&sv.play)
    wake_listener(sv.listener,sv.port)
    thread.join(sv.accept)
    thread.destroy(sv.accept)
    net.close(sv.listener)
    echo_stop(sv)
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
    // A connection goes on past its slot's end (slot_end) and frees with the server's allocator.
    for &t in sv.threads {connection_join(&t)}
    server_free(sv)
}

@(private)
server_free :: proc(sv:^Server) {
    for _,o in sv.orgs {
        for _,k in o.repos {
            if k.open {store.close(&k.s)}
            delete(k.proposals)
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
    delete(sv.sealing)
    if sv.objects.close!=nil {sv.objects.close(sv.objects.data)}
    delete(sv.staged)
    accounts_close(&sv.accounts)
    delete(sv.members)
    delete(sv.slots,sv.allocator)
    delete(sv.matches.live,sv.allocator)
    delete(sv.threads,sv.allocator)
    delete(sv.open.made)
    folder_destroy(&sv.folder)
    crypto.zero_explicit(&sv.identity,size_of(kai.Identity))
    crypto.zero_explicit(&sv.operator,32)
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
        // The connections that ended are joined, and the one that held this slot before.
        for &t,k in sv.threads {
            if t!=nil && (k==slot || thread.is_done(t)) {connection_join(&t)}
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
            },server_context(sv))
        }
        if started==nil {
            slot_end(sv,slot,nil)
            free(job)
        }
        sv.threads[slot]=started
    }
}

@(private)
connection_join :: proc(t:^^thread.Thread) {
    if t^==nil {return}
    thread.destroy(t^)
    t^=nil
}

// Frees a slot and what its connection held: the socket, or the connection
// that took it.
@(private)
slot_end :: proc(sv:^Server,slot:int,c:^kai.Conn) {
    sync.mutex_lock(&sv.lock)
    socket:=sv.slots[slot].socket
    org,hosted:=sv.slots[slot].watch_org,sv.slots[slot].live.repo
    ddc_peers_drop(sv,slot)
    sv.slots[slot]={}
    sync.cond_broadcast(&sv.ended)
    sync.mutex_unlock(&sv.lock)
    live_ended(sv,org,hosted)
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
    release:Release_Upload,
    supplied:[3]store.Hash,
    release_access:authority.Release_Access,
    upload:Sending,      // what it sends that no ref it wrote names yet
    outbox:^Outbox,      // once it watches
    guest:bool,          // its device is a member of no org and used no token: it holds a guest's seat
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
    sync.rw_mutex_shared_lock(&sv.fence)
    member:=server_member(sv,c.peer)
    sync.mutex_lock(&sv.lock)
    // Check and install under the same lock as revoke's slot scan.
    _,revoked:=authority.resolve(sv.backing.accounts,c.peer)
    same,guests,near:=0,0,0
    for x in sv.slots {
        if !x.open || x.c==nil {continue}
        if x.c.peer==c.peer {same+=1}
        if x.guest {
            guests+=1
            if x.address==sv.slots[slot].address {near+=1}
        }
    }
    admitted:=!revoked && same<CONNECTIONS_PER_KEY && (member || guests<sv.options.guests && near<sv.options.guests_per_address)
    if admitted {sv.slots[slot].proved,sv.slots[slot].c,sv.slots[slot].guest=true,c,!member}
    sync.mutex_unlock(&sv.lock)
    sync.rw_mutex_shared_unlock(&sv.fence)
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
    case .Locked: return .Locked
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

// Serves one request; false ends the connection: a body that does not parse,
// a chunk that is not its address, a send that failed.
@(private)
request :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool {
    sv:=se.sv
    sync.rw_mutex_shared_lock(&sv.fence)
    defer sync.rw_mutex_shared_unlock(&sv.fence)
    membership:=kind==.Org_Create || kind==.Member_Set || kind==.Member_Remove ||
                kind==.Invite_Redeem
    if membership {sync.mutex_lock(&sv.membership_lock)}
    defer {if membership {sync.mutex_unlock(&sv.membership_lock)}}
    if sync.atomic_load(&se.c.closed) {return false}
    if kind>=.Account_Register && kind<=.Friend_Invites_Poll {
        return request_account(se,kind,id,r)
    }
    if kind>=.Release_Upload_Begin && kind<=.Release_List {
        return request_release(se,kind,id,r)
    }
    org:=kai.read_value(r,kai.Org_Id)
    if kind==.Org_Checkout {
        if !whole(r) {return false}
        url,e:=billing_checkout_url(sv,se.key,org)
        if e==.Exists {return refuse(se,id,.Exists,"this organization already has Kai Pro")}
        if e==.Missing {return refuse(se,id,.Missing,"checkout is unavailable for this organization")}
        if e!=.None {return settle(se,id,e)}
        return answer(se,id,transmute([]u8)url)
    }
    if kind==.Org_Plan_Get || kind==.Org_Plan_Set {return request_plan(se,kind,id,org,r)}
    #partial switch kind {
    case .Org_Create,.Org_Read,.Member_Set,.Member_Remove,.Repo_Set,.Repo_Remove,.Invite_Make,.Invite_Redeem,.Invite_Drop,.Token_Make,.Token_Drop,
         .Ephemeral_Set,.Ephemeral_List,.Ephemeral_Drop,
         .Refs_Read,.Head_Set,.Bookmark_Move,.Hold_Set,.Hold_Drop,.Holds,.Sources,.Audit_Read,.Obliterate:
        return request_refs(se,kind,id,org,r)
    case .Missing,.Put,.Put_End,.Get,.Graph,.Cache_Get,.Cache_Put:
        if !caller_chunks(se) {return false}
        if kind==.Cache_Get || kind==.Cache_Put {return request_cache(se,kind,id,org,r)}
        return request_storage(se,kind,id,org,r)
    case .Token_Use,.Watch,.Note: return request_admit(se,kind,id,org,r)
    case .Cache_Holds,.Cache_Sources,.Org_Policy,.Cache_Purge,.Cache_Stats: return request_cache(se,kind,id,org,r)
    case .Session_Echo_Token,.Session_Open,.Session_Close,.Session_List,.Session_Join: return request_session(se,kind,id,org,r)
    case .Session_Relay: return request_relay(se,id,org,r)
    case .Session_Data: return id==0 && relay_packet(se,org,r)
    case .Presence: return request_presence(se,id,org,r)
    }
    return false
}
