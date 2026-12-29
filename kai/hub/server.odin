package hub

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:log"
import "core:net"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "kai:kai"
import "kai:kai/authority"
import "kai:store"

// The Kai server: the one authority of its teams. It keeps who is in each team
// and where each repository's branches are (kai/authority, over a folder of
// documents), every chunk its members push, in a store per repository, and
// the outputs of each team's cache in another, so evicting the cache never
// touches history and a reader of one repository is served nothing of
// another. A machine connects, proves its device key as it does, asks
// and is answered (kai.Msg): the server never calls a machine, and nothing it
// is told is trusted until checked: a chunk against its address, a commit
// against its author's signature, a head against the objects it reaches, a
// request against the role of the key that asks.

SERVER_CONNECTIONS :: 256
ACCOUNT_SEATS :: 512         // additional connections of authenticated devices
ACCOUNT_SEATS_PER_USER :: 32 // of them, those of one account
ACCOUNT_RESERVE :: 8         // one in this many, of all and of an account, holds no watch
GUEST_SEATS :: 32            // anonymous connections, in all
GUESTS_PER_ADDRESS :: 4      // and from one address
GUEST_FRAME :: 256<<10       // bytes of the longest message a guest sends: every request but chunks fits
STOP_SECONDS :: 10           // an upload under way when the server stops has this long to end
CONNECTIONS_PER_KEY :: 16    // connections one device key holds
IDLE_SECONDS :: 300          // a connection that watches nothing and asks nothing for this long ends
RECEIVE_SLICE :: 200*time.Millisecond // how often a waiting connection looks at stopping
ROLE_SECONDS :: 2            // a session reads its role and its tokens in a team again after this long
OUTBOX_BYTES :: 64<<10       // events that wait for a watcher beyond what its connection holds, past which it is let go
TEAMS_DEFAULT :: 64
QUOTA :: 5<<30         // bytes of the repositories of one owner
CACHE_QUOTA :: 1<<30   // and of its hosted cache, as kai serve starts a server
DISK_RESERVE :: 4<<30  // bytes of the disk uploads never take, as kai serve starts a server
DISK_SAID_MINUTES :: 10 // the log says at most this often that the disk is at its reserve
TOKENS_PER_SESSION :: 4
CACHE_NAMESPACE :: "cache" // the refs of what any writer puts in a team's cache
SHADER_NAMESPACE :: "cache-shaders" // and of the shaders, which only who is trusted puts: a key of one says nothing of the other
KEY_FILE :: "key" // under the root, where the server's secrets are while options.key names no file

Server_Options :: struct {
    s3:S3_Config,
    extension:Extension, // what the program that runs it adds (extension.odin)
    root:string,
    key:string,   // the file of the server's secrets (server_secrets); "": <root>/key
    google_client_id,google_client_secret:string,
    google_token_url,google_auth_url:string, // test overrides, never read from the network
    http,http_public:string, // optional TCP address and external browser origin
    host:string,  // the address to bind, IPv4 or IPv6 (:: takes both); "": every IPv4 interface
    port:int,     // UDP; 0: kai.KAI_PORT; -1: one the system chooses
    open:bool,    // allow registration without the operator secret (open.odin)
    max_teams:int, // 0: TEAMS_DEFAULT
    quota:i64,       // bytes the repositories of one owner hold together; 0: QUOTA
    release_room,release_quota:i64, // bytes of what accounts publish (kai.RELEASES), of one and of all; 0: none is taken, but with an extension that sets them
    cache_quota:i64, // bytes the hosted build cache of one team holds; 0: none is hosted
    disk_reserve:i64, // free bytes of the disk under which no upload or cache output is taken; 0: none
    reserve:i64,      // bytes a store larger than this keeps for its own sweeps (reserve_of); 0: store.RESERVE
    relay_rate:i64, // bytes a second the relay of live sessions carries in all; 0: no relay
    cache_ttl:time.Duration, // an output of a cache nobody asked for this long goes at the next sweep; 0: store.CACHE_TTL
    idle:time.Duration, // 0: IDLE_SECONDS
    stop:time.Duration, // 0: STOP_SECONDS
    sweeps:bool,        // a thread of the server sweeps every SWEEP_SECONDS (server_sweep)
    connections:int,    // 0: SERVER_CONNECTIONS
    accounts:bool,      // devices of an account have seats of their own, besides connections: for an extension whose clients watch theirs (account_watch)
    account_seats:int,  // 0: ACCOUNT_SEATS; none without accounts
    accounts_per_user:int, // 0: ACCOUNT_SEATS_PER_USER
    guests:int,         // 0: GUEST_SEATS
    guests_per_address:int, // 0: GUESTS_PER_ADDRESS
    sweep_reclaim:bool, // its sweeps take what no ref reaches and no upload under way sent off the disk at once, but what an earlier process wrote within store.GRACE, and one is made as it starts (--reclaim; store.Sweep_Options.reclaim)
    pauses:[kai.TEST_ONLY]^Pauses, // where a test stops this server (pause)
}

Server :: struct {
    fence:sync.RW_Mutex,
    membership_lock:sync.Mutex, // membership changes and device bindings
    options:Server_Options,
    root:string,
    pool:Pool,   // the bytes of its stores
    s3:S3_Client, // zero without a bucket
    releases_used:i64,           // releases_held; under lock, as when it was measured
    releases_measured:time.Tick,
    disk_said:time.Tick, // when the log last said the disk is at its reserve; under lock
    identity:kai.Identity,
    operator:[32]u8,        // the secret that lets its holder make a team
    folder:Folder,
    backing:authority.Backing,
    link:kai.Link,
    port,http_port:int,
    http:^HTTP_Server,
    web:Web_Auth,
    lock:sync.Mutex,        // of what follows
    slots:[]Slot,
    ddc_peers:map[int]DDC_Peer, // watching slot, under lock
    threads:[]^thread.Thread, // the connection thread of each slot, joined by the accept thread, then by server_stop
    teams:map[kai.Team_Id]^Team_Stores,
    senders:map[Sender]int, // connections of a device that send to a repository now (upload_goes_on)
    ended:sync.Cond,        // a slot was freed
    settled:sync.Cond,      // a store ended opening, or a request gave back one that is being removed
    stopping:bool,          // atomic
    accept:^thread.Thread,
    sweeper:^thread.Thread, // with options.sweeps
    pairs:Pairs,
    open:Open_Ledger,       // the free teams an open server's addresses made
    allocator:runtime.Allocator,
}

// Opens the server's state under options.root and starts listening.
server_start :: proc(sv:^Server,options:Server_Options,allocator:=context.allocator) -> (why:string,ok:bool) {
    sv^={options=options,allocator=allocator}
    if options.http_public!="" && !http_origin_valid(options.http_public) {
        return "--http-public takes an http:// or https:// origin",false
    }
    if options.quota<0 || options.cache_quota<0 || options.disk_reserve<0 {
        return "invalid --quota, --cache-quota or --disk-reserve",false
    }
    if options.quota==0 {sv.options.quota=QUOTA}
    if options.relay_rate<0 {return "invalid --relay-rate",false}
    if sv.options.max_teams<=0 {sv.options.max_teams=TEAMS_DEFAULT}
    if sv.options.stop<=0 {sv.options.stop=STOP_SECONDS*time.Second}
    if sv.options.connections<=0 {sv.options.connections=SERVER_CONNECTIONS}
    if sv.options.accounts_per_user<=0 {sv.options.accounts_per_user=ACCOUNT_SEATS_PER_USER}
    if sv.options.guests<=0 {sv.options.guests=GUEST_SEATS}
    if sv.options.guests_per_address<=0 {sv.options.guests_per_address=GUESTS_PER_ADDRESS}
    if os.make_directory_all(options.root)!=nil {return fmt.tprintf("%s could not be made: choose a folder this user may write",options.root),false}
    me:runtime.Allocator_Error
    if sv.root,me=strings.clone(options.root,allocator);me!=nil {return "memory ran out",false}
    fail :: proc(sv:^Server,why:string) -> (string,bool) {
        server_free(sv)
        return why,false
    }
    if options.s3!={} && !s3_init(&sv.s3,options.s3) {return fail(sv,"invalid S3 configuration")}
    if !pool_open(sv) {return fail(sv,fmt.tprintf("the store %s does not open: check the disk, the rights of its folder and that its bucket, if it had one, is the same",pool_root(sv)))}
    if options.s3!={} {
        if e:=s3_ready(&sv.s3);e!=.None {
            why:="did not answer as S3 does: check --s3-endpoint, --s3-region and the network"
            #partial switch e {
            case .Unauthorized: why="refused its key: check the access key, its right to read, write and delete, and the clock of this machine"
            case .Missing: why="is not there: check --s3-bucket"
            case .Corrupt: why="gave back other bytes than it was given: give this server a --s3-prefix of its own"
            }
            return fail(sv,fmt.tprintf("the bucket %s %s",options.s3.bucket,why))
        }
    }
    if why:=server_secrets(sv);why!="" {return fail(sv,why)}
    if !folder_init(&sv.folder,strings.concatenate({sv.root,"/state"},context.temp_allocator),allocator) {return fail(sv,"memory ran out")}
    sv.backing=folder_backing(&sv.folder)
    web_load(sv)
    x:=&sv.options.extension
    if x.open!=nil {
        if why:=x.open(x.data,sv);why!="" {return fail(sv,why)}
    }
    if why:=folder_documents_why(&sv.folder);why!="" {return fail(sv,why)}
    sv.teams=make(map[kai.Team_Id]^Team_Stores,allocator)
    sv.senders=make(map[Sender]int,allocator)
    if !sv.options.accounts {sv.options.account_seats=0}
    else if sv.options.account_seats==0 {sv.options.account_seats=ACCOUNT_SEATS}
    if sv.options.account_seats<0 ||
       sv.options.connections>((1<<16)-kai.LINK_UNUSED_MAX)/2-sv.options.account_seats {
        return fail(sv,"invalid connection limits")
    }
    capacity:=sv.options.connections+sv.options.account_seats
    if sv.slots,me=make([]Slot,capacity,allocator);me!=nil {return fail(sv,"memory ran out")}
    if sv.threads,me=make([]^thread.Thread,capacity,allocator);me!=nil {return fail(sv,"memory ran out")}
    address:net.Address=net.IP4_Any
    if options.host!="" {
        address=net.parse_address(options.host)
        if address==nil {return fail(sv,"--host takes an IPv4 or an IPv6 address (:: for both)")}
    }
    if !kai.link_bind(&sv.link,address,options.port<0?0:options.port==0?kai.KAI_PORT:options.port) {
        return fail(sv,fmt.tprintf("UDP port %d of %s is taken, or this machine has no such address: choose another --port or --host",
                                   options.port<=0?kai.KAI_PORT:options.port,options.host!=""?options.host:"0.0.0.0"))
    }
    sv.port=kai.link_port(&sv.link)
    if !kai.link_serve(&sv.link,sv.identity,capacity,int(sv.options.relay_rate)) {return fail(sv,"memory ran out")}
    // Publish the optional subscription table before any UDP worker runs.
    if options.http!="" {sv.http=new(HTTP_Server,sv.allocator)}
    sv.accept=thread.create_and_start_with_poly_data(sv,server_accept_run,server_context(sv))
    if sv.accept==nil {
        sync.atomic_store(&sv.stopping,true)
        kai.link_stop(&sv.link)
        return fail(sv,"the server's thread does not start: memory ran out")
    }
    if x.start!=nil {
        if why:=x.start(x.data,sv,address);why!="" {
            server_stop(sv)
            return why,false
        }
    }
    if options.http!="" {
        if !http_start(sv) {
            server_stop(sv)
            return "cannot listen on --http (expected IP:port)",false
        }
    }
    if sv.options.sweeps {
        sv.sweeper=thread.create_and_start_with_poly_data(sv,proc(sv:^Server) {
            defer kai.thread_end()
            for first:=true;;first=false {
                free_all(context.temp_allocator)
                if !first || sv.options.sweep_reclaim {
                    sync.rw_mutex_shared_lock(&sv.fence)
                    swept_log(server_sweep(sv))
                    sync.rw_mutex_shared_unlock(&sv.fence)
                    free_all(context.temp_allocator)
                }
                for waited,due:=time.Duration(0),true;waited<SWEEP_SECONDS*time.Second;waited+=RECEIVE_SLICE {
                    if sync.atomic_load(&sv.stopping) {return}
                    if due || pool_waits(&sv.pool) {
                        due=false
                        if sealed,replaced,_:=server_packs(sv);sealed>0 {
                            log.infof("bucket: %d packs written, %d replaced",sealed,replaced)
                        }
                        free_all(context.temp_allocator)
                    }
                    time.sleep(RECEIVE_SLICE)
                }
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
    sync.mutex_lock(&sv.lock)
    sync.atomic_store(&sv.stopping,true)
    sync.mutex_unlock(&sv.lock)
    pause_stop(sv)
    if sv.http!=nil {http_stop(sv)}
    if x:=&sv.options.extension;x.stop!=nil {x.stop(x.data,sv)}
    kai.link_accept_end(&sv.link)
    thread.join(sv.accept)
    thread.destroy(sv.accept)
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
    kai.link_stop(&sv.link)
    server_free(sv)
}

@(private)
server_free :: proc(sv:^Server) {
    for _,o in sv.teams {
        for _,k in o.repos {
            if k.open {store.close(&k.s)}
            overlay_free(sv,k)
            delete(k.proposals)
            kai.graph_destroy(&k.graph)
            shown_destroy(&k.shown,sv.allocator)
            shown_destroy(&k.shown_live,sv.allocator)
            free(k,sv.allocator)
        }
        delete(o.repos)
        if o.cache.open {store.close(&o.cache.s)}
        if o.releases.open {store.close(&o.releases.s)}
        delete(o.cache_used)
        free(o,sv.allocator)
    }
    delete(sv.teams)
    delete(sv.senders)
    if x:=&sv.options.extension;x.close!=nil {x.close(x.data,sv)}
    pool_close(sv)
    sv.s3={}
    delete(sv.slots,sv.allocator)
    delete(sv.threads,sv.allocator)
    delete(sv.open.made)
    delete(sv.pairs.entries)
    delete(sv.web.tokens)
    delete(sv.web.sessions)
    if sv.http!=nil {delete(sv.http.challenges);delete(sv.http.google_flows)}
    free(sv.http,sv.allocator)
    folder_destroy(&sv.folder)
    crypto.zero_explicit(&sv.identity,size_of(kai.Identity))
    crypto.zero_explicit(&sv.operator,32)
    delete(sv.root,sv.allocator)
}

// What a machine names this server by: address, then its key.
server_name :: proc(sv:^Server,address:string,allocator:=context.temp_allocator) -> string {
    return kai.server_text(address,sv.identity.key,allocator)
}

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
        c:=kai.link_accept(&sv.link)
        if c==nil {return}
        slot:=-1
        sync.mutex_lock(&sv.lock)
        for x,k in sv.slots {
            if x.open {continue}
            sv.slots[k]={open=true,address=c.remote.address}
            slot=k
            break
        }
        sync.mutex_unlock(&sv.lock)
        // The connections that ended are joined, and the one that held this slot before.
        for &t,k in sv.threads {
            if t!=nil && (k==slot || thread.is_done(t)) {connection_join(&t)}
        }
        if slot<0 {
            kai.conn_free(c)
            continue
        }
        Job :: struct {sv:^Server,slot:int,c:^kai.Conn}
        job,je:=new(Job)
        started:^thread.Thread
        if je==nil {
            job^={sv,slot,c}
            started=thread.create_and_start_with_poly_data(job,proc(job:^Job) {
                defer kai.thread_end()
                server_connection(job.sv,job.slot,job.c)
                free(job)
            },server_context(sv))
        }
        if started==nil {
            slot_end(sv,slot,c)
            free(job)
        }
        sv.threads[slot]=started
    }
}

connection_join :: proc(t:^^thread.Thread) {
    if t^==nil {return}
    thread.destroy(t^)
    t^=nil
}

// Frees a slot and its connection.
@(private)
slot_end :: proc(sv:^Server,slot:int,c:^kai.Conn) {
    sync.mutex_lock(&sv.lock)
    team,hosted:=sv.slots[slot].watch_team,sv.slots[slot].live.repo
    ddc_peers_drop(sv,slot)
    live_forget(sv,&sv.slots[slot])
    sv.slots[slot]={}
    sync.cond_broadcast(&sv.ended)
    sync.mutex_unlock(&sv.lock)
    live_ended(sv,team,hosted)
    kai.conn_free(c)
}

// What one connection is to the server.
Caller :: struct {
    sv:^Server,
    slot:int,
    c:^kai.Conn,
    key:kai.Key,
    tokens:[TOKENS_PER_SESSION]Session_Token,
    standing:Standing,   // what it is in the team and the repository it asked of last
    contribution_bytes:u64, // raw bytes of public contributions across all Puts on this connection
    put_private:bool,
    put_open:bool,       // a Put came since the last Put_End
    put_team:kai.Team_Id,  // the team of those Puts
    put_repo:kai.Repo_Id, // and their repository, or the team's cache
    put_chunks:u32,      // kept since the last Put_End
    put_bytes:u64,
    put_refusal:kai.Refusal, // the first refusal since the last Put_End
    disk_full:bool,      // the last Full it was refused with is the disk's, not a quota's
    extension:rawptr,    // what the server's extension keeps of this connection (Extension.leave)
    upload:Sending,      // what it sends that no ref it wrote names yet
    watch_until:time.Tick, // nonzero for a time-limited subscription
    outbox:^Outbox,      // once it watches
    readers:^Readers,    // once it asked chunks
    guest:bool,          // no team membership or token, so only small requests
    raw:[]u8,            // store.CHUNK_MAX bytes, made with out the first time chunks are asked or sent (caller_chunks)
    out:kai.Chunk_Out,
}

// A token the session uses: its scopes, read again with the session's role.
@(private)
Session_Token :: struct {team:kai.Team_Id,secret:[32]u8,scopes:authority.Scopes}

@(private)
server_connection :: proc(sv:^Server,slot:int,c:^kai.Conn) {
    defer slot_end(sv,slot,c)
    // Account seats add capacity without relaxing per-key or anonymous address limits.
    sync.rw_mutex_shared_lock(&sv.fence)
    sync.mutex_lock(&sv.lock)
    // Check and install under the same lock as revoke's slot scan.
    user,revoked:=authority.device_lookup(sv.backing,c.peer)
    same,guests,near,regular:=0,0,0,0
    from:=rate_ip(kai.ip_of(sv.slots[slot].address))
    for x in sv.slots {
        if !x.open || x.c==nil {continue}
        if x.c.peer==c.peer {same+=1}
        if x.account=={} {regular+=1}
        if x.guest {
            guests+=1
            if rate_ip(kai.ip_of(x.address))==from {near+=1}
        }
    }
    account:=user!={} && account_seat_free(sv,user)
    guest:=user=={}
    general:=!guest || guests<sv.options.guests && near<sv.options.guests_per_address
    admitted:=!revoked && same<CONNECTIONS_PER_KEY &&
              (account || general && regular<sv.options.connections)
    if admitted {
        x:=&sv.slots[slot]
        x.c,x.guest,x.account=c,guest,account?user:{}
    }
    sync.mutex_unlock(&sv.lock)
    sync.rw_mutex_shared_unlock(&sv.fence)
    if !admitted {return}
    kai.conn_patience(c,RECEIVE_SLICE)
    se:=Caller{sv=sv,slot=slot,c=c,key=c.peer,guest=guest}
    defer crypto.zero_explicit(&se.tokens,size_of(se.tokens))
    defer watch_end(&se)
    defer upload_leave(&se)
    defer {
        delete(se.raw)
        kai.chunk_out_destroy(&se.out)
    }
    defer readers_end(&se)
    defer {if x:=&sv.options.extension;x.leave!=nil {x.leave(x.data,&se)}}
    buffer:[]u8
    defer delete(buffer)
    for {
        free_all(context.temp_allocator)
        // What a connection receives into is its class's: a guest's holds no chunks.
        if size:=se.guest?GUEST_FRAME:kai.FRAME_MAX;len(buffer)!=size {
            delete(buffer)
            be:runtime.Allocator_Error
            if buffer,be=make([]u8,size);be!=nil {return}
        }
        wait:=sv.options.idle>0?sv.options.idle:IDLE_SECONDS*time.Second
        if se.outbox!=nil {wait=0}
        if se.watch_until!={} {
            wait=time.tick_diff(time.tick_now(),se.watch_until)
            if wait<=0 {return}
        }
        // An upload under way when the server stops goes on to its Put_End (server_stop).
        readers_wait(se.readers)
        kind,body,ok:=kai.conn_receive(c,buffer,se.put_open?nil:&sv.stopping,wait)
        // Whoever waits for a long answer asks nothing meanwhile and is not idle.
        if !ok && !sync.atomic_load(&c.closed) && !sync.atomic_load(&sv.stopping) && readers_busy(se.readers) {continue}
        if !ok || len(body)<4 {return}
        id:=u32(body[0])|u32(body[1])<<8|u32(body[2])<<16|u32(body[3])<<24
        r:=kai.Reader{data=body[4:]}
        if !request(&se,kind,id,&r) {return}
    }
}

// A registered device or token bearer no longer occupies a guest slot.
@(private)
caller_admit :: proc(se:^Caller) {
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

answer :: proc(se:^Caller,id:u32,a:[]u8=nil,b:[]u8=nil) -> bool {
    head:=transmute([4]u8)u32le(id)
    return kai.conn_send(se.c,.Ok,head[:],a,b)
}

refuse :: proc(se:^Caller,id:u32,refusal:kai.Refusal,why:string) -> bool {
    head:[5]u8
    id_bytes:=transmute([4]u8)u32le(id)
    copy(head[:],id_bytes[:])
    head[4]=u8(refusal)
    return kai.conn_send(se.c,.Fail,head[:],transmute([]u8)why)
}

// Answers what the authority said: ok with body, or its refusal.
settle :: proc(se:^Caller,id:u32,e:authority.Error,body:[]u8=nil) -> bool {
    if e==.None {return answer(se,id,body)}
    return refuse(se,id,refusal_of(e),authority.error_text(e))
}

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
    case .Diverged,.Unmerged: return .Diverged
    case .Protected: return .Unauthorized
    case .Stale: return .Stale
    case .Gone: return .Gone
    }
    return .Failed
}

// --- Requests ---

// Whether a request's body was read whole and nothing follows it.
whole :: proc(r:^kai.Reader) -> bool {return !r.short && r.at==len(r.data)}

// Serves one request; false ends the connection: a body that does not parse,
// a chunk that is not its address, a send that failed.
@(private)
request :: proc(se:^Caller,kind:kai.Msg,id:u32,r:^kai.Reader) -> bool {
    sv:=se.sv
    // A transfer reassigns a live store between quota owners. No request or
    // sweep can open a second copy while it moves.
    exclusive:=kind==.Repo_Transfer
    if exclusive {sync.rw_mutex_lock(&sv.fence)} else {sync.rw_mutex_shared_lock(&sv.fence)}
    defer {
        if exclusive {sync.rw_mutex_unlock(&sv.fence)} else {sync.rw_mutex_shared_unlock(&sv.fence)}
    }
    if sync.atomic_load(&se.c.closed) {return false}
    user,revoked:=authority.device_lookup(sv.backing,se.key)
    if revoked {return false}
    if u8(kind)>=kai.MSG_EXTENSION {
        x:=&sv.options.extension
        return x.request!=nil && x.request(x.data,se,kind,id,r)
    }
    se.standing={}
    #partial switch kind {
    case .User_Profile,.User_Find,.Directory,.Token_Repos,.User_Register,.User_Read,.User_Device_Revoke,.Web_Token,.Pair_Start,.Pair_Poll,.Pair_Approve,
         .Team_Create,.Team_Read,.Team_Member_Set,.Team_Member_Remove,
         .Repo_Create,.Repo_Read,.Repo_Update,.Repo_Transfer,.Repo_Delete,.Repo_List,.Repo_Member_Set,.Repo_Member_Remove,
         .Invite_Make,.Invite_Redeem,.Invite_Drop,.Token_Make,.Token_Drop,.Audit_Read:
        sync.mutex_lock(&sv.membership_lock)
        defer sync.mutex_unlock(&sv.membership_lock)
        return request_authority(se,kind,id,r)
    case .Team_Usage: return request_usage(se,id,kai.read_value(r,kai.Team_Id),r)
    case .Token_Use,.Watch,.Note: return request_admit(se,kind,id,kai.read_value(r,kai.Team_Id),r)
    case .Cache_Get,.Cache_Put,.Cache_Holds,.Cache_Sources,.Team_Policy,.Cache_Purge,.Cache_Stats:
        if (kind==.Cache_Get || kind==.Cache_Put) && !caller_chunks(se) {return false}
        return request_cache(se,kind,id,kai.read_value(r,kai.Team_Id),r)
    case .Sweep_Stats: return request_sweep_stats(se,id,kai.read_value(r,kai.Team_Id),r)
    }
    // Repo requests all start with the repo. The storage owner is derived
    // here, never accepted as a claim from the caller.
    peek:=r^
    repo:=kai.read_value(&peek,kai.Repo_Id)
    if peek.short {return false}
    team:kai.Team_Id
    doc:authority.Repo
    if repo==kai.CACHE {
        if kind!=.Missing && kind!=.Get && kind!=.Put && kind!=.Put_End {return settle(se,id,.Invalid_Argument)}
        team=kai.read_value(&peek,kai.Team_Id)
        if peek.short || team=={} {return false}
    } else if repo==kai.RELEASES {
        if kind!=.Missing && kind!=.Put && kind!=.Put_End {return settle(se,id,.Invalid_Argument)}
        team=kai.Team_Id(user)
    } else {
        e:authority.Error
        doc,e=authority.repo_read(sv.backing,repo)
        if e!=.None {
            #partial switch kind {
            case .Put,.Put_End,.Missing,.Get,.Packed,.Graph:
                if e!=.Missing && kind!=.Put && kind!=.Put_End {return settle(se,id,e)}
            case: return settle(se,id,e)
            }
        } else {team=kai.Team_Id(doc.owner.id)}
    }
    #partial switch kind {
    case .Private_Graph,.Private_Missing,.Private_Put,.Private_Put_End,.Private_Get,.Private_Move:
        write:=kind==.Private_Put || kind==.Private_Put_End || kind==.Private_Move
        if !authority.repo_is_member(sv.backing,&doc,user) || write && authority.repo_role(sv.backing,&doc,user)<.Writer {
            // Put frames have no reply of their own. Report refusal at Put_End.
            if kind!=.Private_Put && kind!=.Private_Put_End {return settle(se,id,.Unauthorized)}
            se.put_refusal=.Unauthorized
        }
        if kind==.Private_Move {return request_private_move(se,id,team,r)}
        if !caller_chunks(se) {return false}
        return request_storage(se,kind,id,team,r,true)
    case .Proposal_List,.Proposal_Read,.Proposal_Create,.Proposal_Submit,.Proposal_Comment,.Proposal_Review,.Proposal_Merge,.Proposal_Close:
        return request_proposal(se,kind,id,team,r)
    case .Watch_Repo: return request_admit(se,kind,id,team,r)
    case .Ephemeral_Set,.Ephemeral_List,.Ephemeral_Drop,
         .Refs_Read,.Head_Set,.Head_Retire,.Branch_Move,.Branch_Protect,.Lock_Set,.Lock_Drop,.Holds,.Sources,.Obliterate:
        return request_refs(se,kind,id,team,r)
    case .Missing,.Put,.Put_End,.Get,.Packed,.Graph:
        if !caller_chunks(se) {return false}
        return request_storage(se,kind,id,team,r,contributor=repo!={} && doc.visibility==.Public && user!={})
    case .Artifact_Set,.Artifact_List,.Artifact_Drop: return request_artifact(se,kind,id,team,r)
    case .Session_Open,.Session_Close,.Session_List,.Session_Join: return request_session(se,kind,id,team,r)
    case .Presence: return request_presence(se,id,team,r)
    }
    return false
}
