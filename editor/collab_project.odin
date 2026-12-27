package editor

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/client"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:std/base"
import "mirai:store"
import "mirai:transport"

// A session goes through the team's Kai server of the project: a session is
// a repository's, the host hosts it at the revision its working copy stands
// on, and guests build that revision in a disposable project before entering.
// The server keeps the session as long as the host's watching connection,
// lists it to the members with a role of their own in the repository,
// introduces each guest and its host (remote.live_join, Session_Meet): both
// endpoints of the session connect to the server too, their coordinator
// (net.host_coordinate), which tells each where the other is and carries their
// sealed datagrams while nothing gets through between them.
//
// One thread of the session's own (Collab_Link) speaks with the server: it
// backs up the host's working commit as its device head and opens the
// session there, finds and joins the host for a guest, and hears what the
// server says of the team while the session lasts. The editor's thread reads
// what it found under its lock.
//
// Each end has a key of the session, which its device key signs (Collab_Hub
// .claim); the host's net.Host admits only the keys the server introduced, of a
// role of their own in the repository, and records the edits of a guest under
// the device key it proved.

COLLAB_PROTOCOL :: 0x4d49434c // of the hosts of sessions: datagrams of any other application are ignored
CONTROL_CHANNEL :: 0
PRESENCE_CHANNEL :: 1
CHUNK_CHANNEL :: 2            // the chunks of the files of the session (collab_chunks.odin)
COLLAB_GUESTS :: 32           // guests the server introduced to a host in one session
COLLAB_LINK_SLICE :: 100*time.Millisecond
COLLAB_LINK_GRACE :: 5*time.Second

@(private)
COLLAB_CHANNELS :: []wire.Channel_Desc{
    {kind=.Reliable,queue_bytes=256<<10},
    {kind=.Unreliable},
    {kind=.Reliable,queue_bytes=256<<10},
}

// What the server introduced to a host: a guest's device key, its role in
// the repository and the key of its session.
@(private)
Collab_Guest :: struct {key:vcs.Key,role:vcs.Role,node:transport.Key}

// The team's server as the coordinator of an end, and the claim that end
// presents to it and to its host.
@(private)
Collab_Hub :: struct {
    key:transport.Key,
    address:transport.Address,
    claim:[transport.IDENTITY_BYTES]u8,
}

// How far the thread of a session is.
@(private)
Collab_Step :: enum u8 {
    Working, // it asks the server
    Found,   // a guest: its disposable build is ready
    Met,     // a guest: the server introduced the host (link.peer)
    Open,    // a host: the session is open on the server at link.revision
    Failed,  // why says why
}

// The thread of a session that speaks with the team's server.
@(private)
Collab_Link :: struct {
    s:^store.Store,
    prepare:^Live_Open,
    seed:vcs.Tree_Export, // frozen personal index for a first join
    local_rev:vcs.Revision, // optional local workspace revision hint for pull_graph
    previous:^Live_Open, // borrowed until this job joins, before the window releases the old project
    engine,runs,build_root:string, // borrowed from the editor that is joining
    clone_folder:string, // owned (heap): when non-empty, pull the repository locally here before joining
    server_key:vcs.Key,
    repo:vcs.Repo_Id,
    host:bool,
    node:transport.Key,  // the public key of this end's session
    who:[128]u8,         // a guest: the host as asked (a name, or hex digits of its key)
    who_length:int,
    stop:bool,           // atomic
    thread:^thread.Thread,
    lock:sync.Mutex,     // of what follows
    step:Collab_Step,
    why:[256]u8,
    why_length:int,
    hub:Collab_Hub,      // no address: not connected to it yet
    peer:remote.Live_Peer, // a guest: its host
    host_key:vcs.Key,
    revision:vcs.Revision, // a host: what the session is open at
    offer:vcs.Revision,  // a host: a revision the editor asks the session to be open at; zero: none
    offered:vcs.Revision, // and the last it backed up and opened at, for the editor to tell the guests
    guests:[COLLAB_GUESTS]Collab_Guest, // a host: those the server introduced
    guest_count:int,
    roles_moved:u64,     // a host: a guest was introduced, or the roles of its guests were read again
    writes:bool,         // a host: it still writes in the repository
}

@(private)
collab_link_say :: proc(link:^Collab_Link,step:Collab_Step,why:="") {
    sync.mutex_lock(&link.lock)
    link.step=step
    if why!="" {link.why_length=copy(link.why[:],why)}
    sync.mutex_unlock(&link.lock)
}

@(private)
collab_link_step :: proc(link:^Collab_Link) -> (step:Collab_Step,why:string) {
    sync.mutex_lock(&link.lock)
    defer sync.mutex_unlock(&link.lock)
    return link.step,strings.clone(string(link.why[:link.why_length]),context.temp_allocator)
}

@(private)
collab_link_start :: proc(link:^Collab_Link) -> bool {
    c:=runtime.default_context()
    c.allocator,c.logger=runtime.heap_allocator(),context.logger
    link.writes=true
    link.thread=thread.create_and_start_with_poly_data(link,collab_link_run,c)
    return link.thread!=nil
}

@(private)
collab_link_stop :: proc(link:^Collab_Link) {
    sync.atomic_store(&link.stop,true)
    if link.thread!=nil {
        thread.join(link.thread)
        thread.destroy(link.thread)
        link.thread=nil
    }
}

@(private)
collab_link_free :: proc(link:^Collab_Link) {
    collab_link_stop(link)
    vcs.export_free(&link.seed)
    delete(link.clone_folder,runtime.heap_allocator())
    free(link)
}

@(private)
collab_link_run :: proc(link:^Collab_Link) {
    defer vcs.thread_end()
    defer free_all(context.temp_allocator)
    machine:remote.Machine
    if remote.machine_open(&machine,link.s)!=.None {
        collab_link_say(link,.Failed,"the Kai state of this machine does not open")
        return
    }
    defer remote.machine_close(&machine)
    if link.host && link.host_key!={} && machine.identity.key!=link.host_key {
        collab_link_say(link,.Failed,"The Kai device changed. Host the session again.")
        return
    }
    _,key,valid:=vcs.server_parse(machine.server)
    if !valid || key!=link.server_key {
        collab_link_say(link,.Failed,"Log in to this repository's server before sharing")
        return
    }
    se:remote.Session
    defer remote.session_close(&se)
    if e:=remote.machine_connect(&machine,&se,&link.stop);e!=.None {
        collab_link_say(link,.Failed,fmt.tprintf("the team's server: %s",machine.why!=""?machine.why:remote.session_why(&se,e)))
        return
    }
    if link.prepare==nil {
        claim,signed:=transport.identity_sign(transport.Key(machine.identity.seed),link.node,vcs.PROTOCOL)
        if !signed {
            collab_link_say(link,.Failed,"The device key of this machine could not sign the session")
            return
        }
        sync.mutex_lock(&link.lock)
        link.hub={key=se.c.node,address=transport.address_from_endpoint(se.c.remote),claim=claim}
        sync.mutex_unlock(&link.lock)
    }
    switch {
    case link.host: collab_link_host(link,&machine,&se)
    case link.prepare!=nil: collab_link_find(link,&machine,&se)
    case: collab_link_guest(link,&se)
    }
}

// A host: backs up the revision as this device's head, opens the session
// there, then hears the server until the session ends.
@(private)
collab_link_host :: proc(link:^Collab_Link,machine:^remote.Machine,se:^remote.Session) {
    team:=kai_repo_team(machine,link.repo)
    if team=={} || remote.watch(se,team)!=.None {
        if e:=remote.watch_repo(se,link.repo);e!=.None {
            collab_link_say(link,.Failed,remote.session_why(se,e))
            return
        }
    }
    revision:=link.revision
    if why:=collab_link_open(link,machine,se,revision);why!="" {
        collab_link_say(link,.Failed,why)
        return
    }
    sync.mutex_lock(&link.lock)
    link.offered=revision
    sync.mutex_unlock(&link.lock)
    collab_link_say(link,.Open)
    for !sync.atomic_load(&link.stop) {
        free_all(context.temp_allocator)
        sync.mutex_lock(&link.lock)
        offer:=link.offer
        link.offer={}
        sync.mutex_unlock(&link.lock)
        if offer!={} {
            // What the guests switch to comes from the server: the host backs it up first.
            if why:=collab_link_open(link,machine,se,offer);why!="" {
                collab_link_say(link,.Failed,why)
                return
            }
            sync.mutex_lock(&link.lock)
            link.offered=offer
            sync.mutex_unlock(&link.lock)
        }
        event,e:=remote.event_wait(se,COLLAB_LINK_SLICE,grace=COLLAB_LINK_GRACE)
        if e!=.None {
            collab_link_say(link,.Failed,"The connection to the team's server was lost. The session ended.")
            return
        }
        // The restored watch replays the announcement, but may have missed role changes.
        if event.lost {event.kind=.Team}
        #partial switch event.kind {
        case .Session_Meet:
            g:=event.guest
            if g.repo!=link.repo {continue}
            sync.mutex_lock(&link.lock)
            at:=-1
            for x,k in link.guests[:link.guest_count] {
                if x.key==g.key {at=k}
            }
            if at<0 && link.guest_count<COLLAB_GUESTS {
                at=link.guest_count
                link.guest_count+=1
            }
            if at>=0 {link.guests[at]={key=g.key,role=g.role,node=g.node}}
            link.roles_moved+=1
            sync.mutex_unlock(&link.lock)
        case .Team,.Refs:
            if event.kind==.Refs && event.repo!=link.repo {continue}
            o,oe:=remote.machine_directory_refresh(machine,se,client.repo_scope(link.repo))
            if oe!=.None {
                collab_link_say(link,.Failed,remote.session_why(se,oe))
                return
            }
            sync.mutex_lock(&link.lock)
            for &x in link.guests[:link.guest_count] {
                _,_,x.role=collab_device(&o,x.key)
            }
            _,_,role:=collab_device(&o,machine.identity.key)
            link.writes=role>=.Writer
            link.roles_moved+=1
            sync.mutex_unlock(&link.lock)
        }
    }
    // Closing this watch ends its session after queued notices reach Kai.
}

// Backs up revision as this device's head and opens the session there: ""
// or why not.
@(private)
collab_link_open :: proc(link:^Collab_Link,machine:^remote.Machine,se:^remote.Session,revision:vcs.Revision) -> string {
    if _,e:=ka.backup(link.s,machine,{server=machine.server,repo=link.repo},revision,cancel=&link.stop);e!=.None {
        return fmt.tprintf("the working copy did not go up to the team's server: %s",machine.why!=""?machine.why:vcs.error_text(e))
    }
    if e:=remote.live_open(se,link.repo,revision,link.node);e!=.None {
        return fmt.tprintf("the team's server did not open the session: %s",remote.session_why(se,e))
    }
    sync.mutex_lock(&link.lock)
    link.revision=revision
    sync.mutex_unlock(&link.lock)
    return ""
}

// Pin the device key and revision before starting the potentially long local build.
@(private)
collab_link_find :: proc(link:^Collab_Link,machine:^remote.Machine,se:^remote.Session) {
    list:[]remote.Live_Session
    if link.prepare.host!={} && link.prepare.revision=={} {
        why:string
        list,why=live_reopen_wait(link,se)
        if why!="" {collab_link_say(link,.Failed,why);return}
    } else {
        e:vcs.Error
        list,e=remote.live_list(se,link.repo)
        if e!=.None {
            collab_link_say(link,.Failed,e==.Unauthorized?"the live sessions of a repository are for the members of its team with a role in it: ask an admin for one":fmt.tprintf("the team's server: %s",remote.session_why(se,e)))
            return
        }
    }
    o:remote.Directory
    if link.prepare.host=={} {o,_=remote.machine_directory_refresh(machine,se,client.repo_scope(link.repo))}
    who:=string(link.who[:link.who_length])
    found:=-1
    matches:=0
    for x,k in list {
        if x.host==machine.identity.key || x.repo!=link.repo {continue}
        if link.prepare.host!={} {
            if x.host!=link.prepare.host {continue}
        } else if !collab_member_named(&o,x.host,who) {continue}
        found=k
        matches+=1
    }
    switch {
    case matches==0 && who=="": collab_link_say(link,.Failed,"nobody hosts a session of this project now")
    case matches==0: collab_link_say(link,.Failed,fmt.tprintf("%s hosts no session of this project now",who))
    case matches>1: collab_link_say(link,.Failed,"several members host a session of this project: name the host, by its name or the first hex digits of its key")
    }
    if matches!=1 {return}
    if list[found].revision=={} || list[found].node=={} {
        collab_link_say(link,.Failed,"Kai returned an incomplete live session")
        return
    }
    link.prepare.host=list[found].host
    // A kept guest builds what its host named. A newer one arrives the same way.
    if !link.prepare.kept {link.prepare.revision=list[found].revision}
    link.prepare.session=list[found].node
    live_download(link,machine,se)
}

// A guest: the server introduces it to its host, and goes on doing it while
// both stay connected.
@(private)
collab_link_guest :: proc(link:^Collab_Link,se:^remote.Session) {
    if e:=remote.watch_repo(se,link.repo);e!=.None {
        collab_link_say(link,.Failed,fmt.tprintf("the team's server: %s",remote.session_why(se,e)))
        return
    }
    peer,je:=remote.live_join(se,link.repo,link.host_key,link.node)
    if je!=.None {
        collab_link_say(link,.Failed,fmt.tprintf("the session could not be joined: %s",remote.session_why(se,je)))
        return
    }
    sync.mutex_lock(&link.lock)
    link.peer,link.step=peer,.Met
    sync.mutex_unlock(&link.lock)
    if peer.revision!=link.revision {return}
    for !sync.atomic_load(&link.stop) {
        free_all(context.temp_allocator)
        event,e:=remote.event_wait(se,COLLAB_LINK_SLICE,grace=COLLAB_LINK_GRACE)
        // Two that reach each other directly do not need the server.
        if e!=.None {return}
        // The server forgets whom it introduced to a host whose watch was restored.
        if event.lost || event.kind==.Sessions && event.repo==link.repo {
            _,_=remote.live_join(se,link.repo,link.host_key,link.node)
        }
    }
}

// Whether the member key is who names: "" anyone, a name, person@device or
// at least 4 hex digits that begin its key.
@(private)
collab_member_named :: proc(o:^remote.Directory,key:vcs.Key,who:string) -> bool {
    if who=="" {return true}
    digits:[64]u8
    k:=key
    hex:=vcs.hex_text(k[:],digits[:])
    if len(who)>=4 && strings.has_prefix(hex,strings.to_lower(who,context.temp_allocator)) {return true}
    name,device,role:=collab_device(o,key)
    return role!=.None && (who==name || who==fmt.tprintf("%s@%s",name,device))
}

collab_device :: proc(o:^remote.Directory,key:vcs.Key) -> (name,device:string,role:vcs.Role) {
    for m in o.members {
        for d in m.user.devices {
            if d.key==key && !d.revoked {return m.user.name,d.name,m.role}
        }
    }
    return
}

// The host's net.Host admits the keys the server introduced, of a guest of a
// role of its own in the repository that proved its device key; a key it
// did not introduce yet waits for its introduction, which may come after the
// guest's handshake. On the worker of the host.
@(private)
collab_authorize :: proc(data:rawptr,peer:transport.Key,claim:[]u8) -> wire.Authorization {
    link:=(^Collab_Link)(data)
    sync.mutex_lock(&link.lock)
    defer sync.mutex_unlock(&link.lock)
    for x in link.guests[:link.guest_count] {
        if x.node!=peer {continue}
        key,_,proved:=transport.identity_verify(claim,peer,vcs.PROTOCOL)
        if x.role<.Reader || !proved || vcs.Key(key)!=x.key {return {}}
        return {verdict=.Accept,class=.Member}
    }
    return {verdict=.Pending}
}

// The guest with this key of the session: its device key and role.
@(private)
collab_guest_of :: proc(link:^Collab_Link,node:transport.Key) -> (key:vcs.Key,role:vcs.Role,found:bool) {
    sync.mutex_lock(&link.lock)
    defer sync.mutex_unlock(&link.lock)
    for x in link.guests[:link.guest_count] {
        if x.node==node {return x.key,x.role,true}
    }
    return
}

// ---------------------------------------------------------------- the session and the project

// Starts the thread of the session.
@(private)
collab_link_begin :: proc(s:^Session,st:^Collab_State,host:bool) -> bool {
    link:=st.link
    link^={s=&s.store,server_key=st.server_key,repo=st.repo,host=host,node=st.pair.public}
    link.revision,link.host_key=st.revision,st.host_key
    return collab_link_start(link)
}

// Each frame: the endpoint of the session connects to the team's server, once
// known, and tells it where else it can be reached: on its network, by IPv6
// and by the port its router maps, which answers later.
@(private)
collab_coordinate :: proc(st:^Collab_State) {
    if !st.coordinated {
        sync.mutex_lock(&st.link.lock)
        hub:=st.link.hub
        sync.mutex_unlock(&st.link.lock)
        if hub.address.kind==.None || wire.host_coordinate(&st.host,hub.key,hub.claim[:],hub.address)!=.None {return}
        st.coordinated=true
    }
    wire.host_advertise_port(&st.host,st.port,st.mapping_on?&st.mapping:nil)
}

// Each frame of a host: what the server says of its guests and of its
// revision is taken.
@(private)
collab_host_poll :: proc(s:^Session,st:^Collab_State) {
    link:=st.link
    if link.thread==nil && link.step==.Working {
        if !collab_link_begin(s,st,true) {collab_end(st,"no thread could be started to speak with the team's server")}
        return
    }
    step,why:=collab_link_step(link)
    #partial switch step {
    case .Failed:
        collab_end(st,why)
        return
    case .Open:
    case:
        return
    }
    sync.mutex_lock(&link.lock)
    moved,writes,offered:=link.roles_moved,link.writes,link.offered
    sync.mutex_unlock(&link.lock)
    if !writes {
        collab_end(st,"this device writes in the repository no more: the session ended")
        return
    }
    // Losing write access requires a fresh snapshot. A local edit may still be in flight.
    if moved!=st.roles_seen {
        st.roles_seen=moved
        wire.host_authorize(&st.host)
        for &peer,i in st.peers {
            if i==0 || !peer.used || !peer.admitted {continue}
            key,role,found:=collab_guest_of(link,peer.node)
            if !found {
                collab_disconnect(st,peer.connection,.Replaced)
                collab_peer_free(&peer)
                collab_roster_send(st)
                continue
            }
            if key!=peer.key || role<.Reader || peer.role>=.Writer && role==.Reader {
                peer.obsolete=true
                collab_disconnect(st,peer.connection,key==peer.key && role==.Reader?.Kicked:.Revoked)
                continue
            }
            if peer.role==role {continue}
            peer.role=role
            if peer.client!=0 {collab_welcome(&peer,i)}
        }
    }
    if st.phase==.Updating && offered==st.asked {
        kept:=false
        if offered!=st.revision {
            copy(st.live.bases[1:],st.live.bases[:])
            st.live.bases[0]=st.revision
            st.revision=offered
            st.publish_ms=time.duration_milliseconds(time.tick_since(st.publish_at))
            for &peer,i in st.peers {
                if i==0 || !peer.used || !peer.admitted {continue}
                collab_project_send(&peer,offered,peer.behind)
                kept|=peer.behind
            }
        }
        // Kept guests hold this World: what changed while the revision went up still travels.
        if kept {st.phase=.Joined} else {collab_host_ready(s,st)}
    }
    if st.phase==.Joined && st.built_late {live_built(s)}
}

@(private)
collab_publish :: proc(st:^Collab_State,working:vcs.Revision) {
    st.asked=working
    sync.mutex_lock(&st.link.lock)
    st.link.offer=working
    sync.mutex_unlock(&st.link.lock)
}

// Tells a guest which backed-up revision to build. keep: the World layout is
// the one it has, so it builds behind this connection and no scene follows.
@(private)
collab_project_send :: proc(peer:^Collab_Peer,revision:vcs.Revision,keep:=false) {
    m:[2+size_of(vcs.Revision)]u8
    m[0]=u8(Collab_Message.Project)
    r:=revision
    copy(m[1:],r[:])
    m[len(m)-1]=u8(keep)
    collab_queue(peer,m[:])
}

// A router or a firewall can drop what comes from one port alone. When nothing
// answered at all, never after a denial, the guest tries once from another.
@(private)
collab_guest_rebind :: proc(s:^Session,st:^Collab_State) -> bool {
    if st.phase!=.Connecting || !st.connect_asked || st.rebound || st.virtual || s.live==nil {return false}
    next:transport.Udp
    if !transport.udp_open(&next,transport.address_any6(0)) {return false}
    wire.worker_stop(&st.host)
    transport.udp_close(&s.live.udp)
    s.live.udp=next
    log.warnf("The host did not answer on UDP port %d. Retrying from %d.",st.port,next.address.port)
    st.port=int(next.address.port)
    st.rebound,st.connect_asked=true,false
    if !wire.worker_start(&st.host,&s.live.udp) {collab_end(st,"The guest connection could not restart")}
    return true
}

COLLAB_UNREACHABLE :: "The host did not answer, at its addresses or through the team's server. Check that it is still online and join again. Where no router lets UDP in, the server has to relay (--relay-rate of mirai kai serve)"

// Each frame of a guest: it finds the host, stands on its revision, then
// connects to it where the server said it is.
@(private)
collab_guest_poll :: proc(s:^Session,st:^Collab_State,now:f64) {
    link:=st.link
    step,why:=collab_link_step(link)
    switch step {
    case .Working,.Open:
    case .Failed:
        collab_end(st,why)
    case .Found:
    case .Met:
        if st.connect_asked {return}
        sync.mutex_lock(&link.lock)
        peer:=link.peer
        sync.mutex_unlock(&link.lock)
        if l:=s.live;l!=nil {
            if peer.revision=={} || peer.node=={} || l.session!={} && l.session!=peer.node {
                collab_end(st,"The host session changed while joining. Join again.")
                return
            }
            l.session=peer.node
        }
        if live_guest(s) && peer.revision!=st.revision {
            // The same host published again during our build. Never connect
            // this World to a different revision.
            live_rejoin(s,st,peer.revision)
            return
        }
        st.role_in_repo=peer.role
        // Without an address of its host, the server is what finds it.
        if st.at.kind==.None && !st.coordinated {return}
        st.connect_asked=true
        at:=[1]transport.Address{st.at}
        if wire.host_connect_identity(&st.host,peer.node,link.hub.claim[:],..at[:int(st.at.kind!=.None)])!=.None {
            collab_end(st,COLLAB_UNREACHABLE)
            return
        }
        st.peers[0].connected_at=now
    }
}

// ---------------------------------------------------------------- asked at the start

COLLAB_ASKED_WAIT :: 30.0 // seconds the editor waits for its project's team before what it was asked fails

// What --share or --join asked, which waits for the project's workspace to
// know its team: the watch of the team reads it after the first frames.
@(private)
Collab_Asked :: struct {
    role:Collab_Role,
    port:int,
    host:[64]u8,
    host_length:int,
    since:time.Tick,
    reopen:Live_Reopen,
    tried:time.Tick,
}

@(private)
collab_start_asked :: proc(s:^Session,options:Options) {
    c:=collab_of(s)
    if c==nil {return}
    reopen:=options.reopen
    if reopen.device!={} {
        if c.failure[0]!=0 {return}
        collab_name_set(s,base.text_get(reopen.name[:]))
    } else if options.name!="" {collab_name_set(s,options.name)}
    if options.share!=0 {
        c.asked={role=.Host,port=max(options.share,0),since=time.tick_now(),reopen=reopen}
    } else if options.join!="" {
        c.asked={role=.Guest,since=time.tick_now()}
        if options.join!="-" {c.asked.host_length=copy(c.asked.host[:],options.join)}
    }
}

// Each frame: what was asked starts once the project's team is known.
@(private)
collab_asked_poll :: proc(s:^Session,c:^Collab) {
    a:=&c.asked
    if a.role==.None {return}
    // The previous editor releases the workspace only after spawning this one.
    if k:=s.kai;a.reopen.device!={} && k!=nil && k.error==.Locked &&
       time.tick_since(a.tried)>=250*time.Millisecond {
        a.tried=time.tick_now()
        _=kai_attach(s,false)
    }
    if _,linked:=collab_link(s);!linked {
        if time.duration_seconds(time.tick_since(a.since))<COLLAB_ASKED_WAIT {return}
        why:=collab_error_text(.No_Team)
        if s.kai==nil || s.kai.state==nil {why=kai_missing(s)}
        if a.reopen.device!={} {live_reopen_failed(s,why)}
        else {log.errorf("the session could not start: %s",why)}
        a^={}
        return
    }
    error:Collab_Error
    if a.role==.Host {error=collab_host(s,a.port,"",reopen=a.reopen)} else {error=collab_join(s,string(a.host[:a.host_length]),"")}
    if error!=.None {
        if a.reopen.device!={} {live_reopen_failed(s,collab_error_text(error))}
        else {log.errorf("the session could not start: %s",collab_error_text(error))}
    }
    a^={}
}
