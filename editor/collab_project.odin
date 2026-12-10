package editor

import "base:runtime"
import "core:crypto"
import "core:crypto/ed25519"
import "core:fmt"
import "core:log"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import wire "mirai:net"
import "mirai:store"

// A session goes through the org's Kai server of the project: a session is
// a repository's, the host hosts it at the revision its working copy stands
// on, and a guest stands its working copy on that revision before it enters.
// The server keeps the session as long as the host's watching connection,
// lists it to the members with a role of their own in the repository,
// introduces each guest and its host (remote.live_join, Session_Meet) with
// their keys of the session and where each is reached, and checks nothing
// else: the session goes from one editor to the other over UDP, never
// through the server.
//
// One thread of the session's own (Collab_Link) speaks with the server: it
// backs up the host's working change as its device head and opens the
// session there, finds and joins the host for a guest, and hears what the
// server says of the org while the session lasts. The editor's thread reads
// what it found under its lock.
//
// Each end has a key of the session (wire.dh_key); the host's net.Host
// admits only the keys the server introduced, of a role of their own in the
// repository, whose claim is the Ed25519 signature of the guest's device
// key over both keys of the session (collab_claim), so the host records the
// edits of a guest under a key it proved.

COLLAB_PROTOCOL :: 0x4d49434c // of the hosts of sessions: datagrams of any other application are ignored
COLLAB_CLAIM :: "kai8-collab"
CONTROL_CHANNEL :: 0
PRESENCE_CHANNEL :: 1
CHUNK_CHANNEL :: 2            // the chunks of the files of the session (collab_chunks.odin)
COLLAB_GUESTS :: 32           // guests the server introduced to a host in one session
COLLAB_MAPPING_WAIT :: 3.0    // seconds a host waits for its router to map its port before it opens
COLLAB_PUNCH_EVERY :: 100*time.Millisecond
COLLAB_PUNCHES :: 5
COLLAB_REVISION_EVERY :: 2.0  // seconds between two revisions a host offers during a session
COLLAB_LINK_SLICE :: 100*time.Millisecond

@(private)
COLLAB_CHANNELS :: []wire.Channel_Desc{
    {kind=.Reliable,queue_bytes=256<<10},
    {kind=.Unreliable},
    {kind=.Reliable,queue_bytes=256<<10},
}

// What the server introduced to a host: a guest's device key, its role in
// the repository and the key of its session.
@(private)
Collab_Guest :: struct {key:vcs.Key,role:vcs.Role,dh:wire.Key}

// How far the thread of a session is.
@(private)
Collab_Step :: enum u8 {
    Working, // it asks the server
    Found,   // a guest: the host's session, whose revision the editor stands on next (link.peer.revision)
    Met,     // a guest: the server introduced the host (link.peer)
    Open,    // a host: the session is open on the server at link.revision
    Failed,  // why says why
}

// The thread of a session that speaks with the org's server.
@(private)
Collab_Link :: struct {
    s:^store.Store,
    org:vcs.Org_Id,
    repo:vcs.Repo_Id,
    host:bool,
    virtual:bool,        // the network of a test: no echo
    dh:wire.Key,         // the public key of this end's session
    own:[vcs.SESSION_CANDIDATES-1]vcs.Session_Candidate,
    who:[128]u8,         // a guest: the host as asked (a name, or hex digits of its key)
    who_length:int,
    lu:^remote.Live_Udp,
    stop:bool,           // atomic
    thread:^thread.Thread,
    lock:sync.Mutex,     // of what follows
    step:Collab_Step,
    why:[256]u8,
    why_length:int,
    probed:bool,         // the server's echo answered this end's UDP
    peer:remote.Live_Peer, // a guest: its host
    host_key:vcs.Key,
    join_asked:bool,     // a guest: the editor stands on the host's revision, the thread joins
    revision:vcs.Revision, // a host: what the session is open at
    offer:vcs.Revision,  // a host: a revision the editor asks the session to be open at; zero: none
    offered:vcs.Revision, // and the last it backed up and opened at, for the editor to tell the guests
    guests:[COLLAB_GUESTS]Collab_Guest, // a host: those the server introduced
    guest_count:int,
    roles_moved:u64,     // a host: a guest was introduced, or the roles of its guests were read again
    writes:bool,         // a host: it still writes in the repository
    punches:[dynamic]wire.Address, // a host: where the guests just introduced are, for a few punches
    punch_left:int,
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
collab_link_free :: proc(link:^Collab_Link) {
    sync.atomic_store(&link.stop,true)
    if link.thread!=nil {
        thread.join(link.thread)
        thread.destroy(link.thread)
    }
    delete(link.punches)
    free(link)
}

@(private)
collab_link_run :: proc(link:^Collab_Link) {
    defer vcs.thread_end()
    defer free_all(context.temp_allocator)
    team:remote.Team
    if remote.team_open(&team,link.s)!=.None {
        collab_link_say(link,.Failed,"the Kai state of this machine does not open")
        return
    }
    defer remote.team_close(&team)
    se:remote.Session
    defer remote.session_close(&se)
    if e:=remote.team_connect(&team,link.org,&se,&link.stop);e!=.None {
        collab_link_say(link,.Failed,fmt.tprintf("the org's server: %s",team.why!=""?team.why:remote.session_why(&se,e)))
        return
    }
    if link.host {collab_link_host(link,&team,&se)} else {collab_link_guest(link,&team,&se)}
}

// The echo of the server is asked where this end's UDP comes from.
@(private)
collab_link_probe :: proc(link:^Collab_Link,se:^remote.Session) {
    if link.virtual {return}
    token,e:=remote.echo_token(se,link.org)
    if e!=.None {return}
    probed:=remote.live_probe(link.lu,remote.live_echo_address(se),token,&link.stop)
    sync.mutex_lock(&link.lock)
    link.probed=probed
    sync.mutex_unlock(&link.lock)
}

// A host: backs up the revision as this device's head, opens the session
// there, then hears the server until the session ends.
@(private)
collab_link_host :: proc(link:^Collab_Link,team:^remote.Team,se:^remote.Session) {
    if e:=remote.watch(se,link.org);e!=.None {
        collab_link_say(link,.Failed,fmt.tprintf("the org's server: %s",remote.session_why(se,e)))
        return
    }
    collab_link_probe(link,se)
    revision:=link.revision
    if why:=collab_link_open(link,team,se,revision);why!="" {
        collab_link_say(link,.Failed,why)
        return
    }
    sync.mutex_lock(&link.lock)
    link.offered=revision
    sync.mutex_unlock(&link.lock)
    collab_link_say(link,.Open)
    punched:=time.tick_now()
    for !sync.atomic_load(&link.stop) {
        free_all(context.temp_allocator)
        sync.mutex_lock(&link.lock)
        offer:=link.offer
        link.offer={}
        punch:=link.punch_left>0 && time.tick_since(punched)>=COLLAB_PUNCH_EVERY
        if punch {
            link.punch_left-=1
            remote.live_punch(link.lu,link.punches[:])
            punched=time.tick_now()
            if link.punch_left==0 {clear(&link.punches)}
        }
        sync.mutex_unlock(&link.lock)
        if offer!={} {
            // What the guests switch to comes from the server: the host backs it up first.
            if why:=collab_link_open(link,team,se,offer);why!="" {
                collab_link_say(link,.Failed,why)
                return
            }
            sync.mutex_lock(&link.lock)
            link.offered=offer
            sync.mutex_unlock(&link.lock)
        }
        event,e:=remote.event_wait(se,COLLAB_LINK_SLICE)
        if e!=.None {
            collab_link_say(link,.Failed,"the connection to the org's server ended: nobody new joins, and who is in stays")
            return
        }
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
            if at>=0 {link.guests[at]={key=g.key,role=g.role,dh=g.dh}}
            link.roles_moved+=1
            // Datagrams toward the guest open this end's router to what it sends.
            clear(&link.punches)
            for c in g.candidates[:g.count] {append(&link.punches,remote.live_address(c))}
            link.punch_left=COLLAB_PUNCHES
            sync.mutex_unlock(&link.lock)
            remote.live_punch(link.lu,link.punches[:])
            punched=time.tick_now()
        case .Org:
            o,_,oe:=remote.org_read(se,link.org)
            if oe!=.None {continue}
            sync.mutex_lock(&link.lock)
            for &x in link.guests[:link.guest_count] {
                x.role=authority.org_repo_peer(&o,link.repo,x.key)?authority.org_repo_role(&o,link.repo,x.key):.None
            }
            link.writes=authority.org_repo_role(&o,link.repo,team.identity.key)>=.Writer
            link.roles_moved+=1
            sync.mutex_unlock(&link.lock)
        }
    }
    remote.live_close(se,link.org)
}

// Backs up revision as this device's head and opens the session there: ""
// or why not.
@(private)
collab_link_open :: proc(link:^Collab_Link,team:^remote.Team,se:^remote.Session,revision:vcs.Revision) -> string {
    if _,e:=ka.backup(link.s,team,{org=link.org,repo=link.repo},revision,cancel=&link.stop);e!=.None {
        return fmt.tprintf("the working copy did not go up to the org's server: %s",team.why!=""?team.why:vcs.error_text(e))
    }
    sync.mutex_lock(&link.lock)
    own,dh:=link.own,link.dh
    sync.mutex_unlock(&link.lock)
    count:=0
    for c in own {if c.port!=0 {count+=1}}
    if e:=remote.live_open(se,link.org,link.repo,revision,dh,own[:count]);e!=.None {
        return fmt.tprintf("the org's server did not open the session: %s",remote.session_why(se,e))
    }
    sync.mutex_lock(&link.lock)
    link.revision=revision
    sync.mutex_unlock(&link.lock)
    return ""
}

// A guest: finds the host's session, waits for the editor to stand on its
// revision, then joins it.
@(private)
collab_link_guest :: proc(link:^Collab_Link,team:^remote.Team,se:^remote.Session) {
    list,e:=remote.live_list(se,link.org,link.repo)
    if e!=.None {
        collab_link_say(link,.Failed,e==.Unauthorized?"the live sessions of a repository are for the members of its org with a role in it: ask an admin for one":fmt.tprintf("the org's server: %s",remote.session_why(se,e)))
        return
    }
    o,_,_:=remote.org_read(se,link.org)
    who:=string(link.who[:link.who_length])
    found:=-1
    matches:=0
    for x,k in list {
        if x.host==team.identity.key {continue}
        if !collab_member_named(&o,x.host,who) {continue}
        found=k
        matches+=1
    }
    switch {
    case matches==0 && who=="": collab_link_say(link,.Failed,"nobody hosts a session of this project now")
    case matches==0: collab_link_say(link,.Failed,fmt.tprintf("%s hosts no session of this project now",who))
    case matches>1: collab_link_say(link,.Failed,"several members host a session of this project: name the host, by its name or the first hex digits of its key")
    }
    if matches!=1 {return}
    sync.mutex_lock(&link.lock)
    link.host_key=list[found].host
    link.peer.revision=list[found].revision
    link.step=.Found
    sync.mutex_unlock(&link.lock)
    // The editor stands on the host's revision first: the punches of both ends meet afterwards.
    for {
        if sync.atomic_load(&link.stop) {return}
        sync.mutex_lock(&link.lock)
        asked:=link.join_asked
        sync.mutex_unlock(&link.lock)
        if asked {break}
        time.sleep(10*time.Millisecond)
    }
    collab_link_probe(link,se)
    count:=0
    for c in link.own {if c.port!=0 {count+=1}}
    peer,je:=remote.live_join(se,link.org,link.repo,link.host_key,link.dh,link.own[:count])
    if je!=.None {
        collab_link_say(link,.Failed,fmt.tprintf("the session could not be joined: %s",remote.session_why(se,je)))
        return
    }
    sync.mutex_lock(&link.lock)
    link.peer=peer
    link.step=.Met
    sync.mutex_unlock(&link.lock)
    // The host punches toward this end as it connects: this one sends first too.
    addresses:=make([dynamic]wire.Address,context.temp_allocator)
    for c in peer.candidates[:peer.count] {append(&addresses,remote.live_address(c))}
    remote.live_punch(link.lu,addresses[:])
}

// Whether the member key is who names: "" anyone, a name, person@device or
// at least 4 hex digits that begin its key.
@(private)
collab_member_named :: proc(o:^authority.Org,key:vcs.Key,who:string) -> bool {
    if who=="" {return true}
    digits:[64]u8
    k:=key
    hex:=vcs.hex_text(k[:],digits[:])
    if len(who)>=4 && strings.has_prefix(hex,strings.to_lower(who,context.temp_allocator)) {return true}
    for m in o.members {
        if m.key!=key {continue}
        if who==m.name || who==fmt.tprintf("%s@%s",m.name,m.device) {return true}
    }
    return false
}

// ---------------------------------------------------------------- the keys of a session

// What a guest signs with its device key: the domain and both keys of the session.
@(private)
collab_claim_message :: proc(host,guest:wire.Key) -> (message:[len(COLLAB_CLAIM)+64]u8) {
    h,g:=host,guest
    copy(message[:],COLLAB_CLAIM)
    copy(message[len(COLLAB_CLAIM):],h[:])
    copy(message[len(COLLAB_CLAIM)+32:],g[:])
    return
}

// A guest: the claim it presents to its host, signed with the device key of its store.
@(private)
collab_claim :: proc(s:^Session,host,guest:wire.Key) -> (claim:[size_of(vcs.Signature)]u8,ok:bool) {
    identity,e:=ka.identity_load(&s.store)
    defer crypto.zero_explicit(&identity,size_of(identity))
    if e!=.None {return}
    private:ed25519.Private_Key
    if !ed25519.private_key_set_bytes(&private,identity.seed[:]) {return}
    defer ed25519.private_key_clear(&private)
    message:=collab_claim_message(host,guest)
    ed25519.sign(&private,message[:],claim[:])
    return claim,true
}

// Whether claim is key's signature over both keys of the session.
@(private)
collab_claim_valid :: proc(key:vcs.Key,host,guest:wire.Key,claim:[]u8) -> bool {
    public:ed25519.Public_Key
    k:=key
    if len(claim)!=size_of(vcs.Signature) || !ed25519.public_key_set_bytes(&public,k[:]) {return false}
    message:=collab_claim_message(host,guest)
    return ed25519.verify(&public,message[:],claim)
}

// The host's net.Host admits the keys the server introduced, of a guest of a
// role of its own in the repository that proved its device key; a key it
// did not introduce yet waits for its introduction, which may come after the
// guest's handshake. On the worker of the host.
@(private)
collab_authorize :: proc(data:rawptr,peer:wire.Key,claim:[]u8) -> wire.Authorization {
    link:=(^Collab_Link)(data)
    sync.mutex_lock(&link.lock)
    defer sync.mutex_unlock(&link.lock)
    for x in link.guests[:link.guest_count] {
        if x.dh!=peer {continue}
        if x.role<.Reader || !collab_claim_valid(x.key,link.dh,peer,claim) {return {}}
        return {verdict=.Accept,class=.Member}
    }
    return {verdict=.Pending}
}

// The guest the host admitted as dh: its device key and role.
@(private)
collab_guest_of :: proc(link:^Collab_Link,dh:[]u8) -> (key:vcs.Key,role:vcs.Role,found:bool) {
    if len(dh)!=size_of(wire.Key) {return}
    sync.mutex_lock(&link.lock)
    defer sync.mutex_unlock(&link.lock)
    for &x in link.guests[:link.guest_count] {
        if string(x.dh[:])==string(dh) {return x.key,x.role,true}
    }
    return
}

// ---------------------------------------------------------------- the session and the project

// Where this end is reached besides what the server's echo sees: its
// network and what its router mapped, or its global IPv6.
@(private)
collab_own :: proc(st:^Collab_State) -> (own:[vcs.SESSION_CANDIDATES-1]vcs.Session_Candidate) {
    if st.virtual {return}
    own[0]=remote.live_candidate(wire.address_lan(st.port))
    if st.mapping_on {
        if status:=wire.mapping_poll(&st.mapping);status.phase==.Mapped {own[1]=remote.live_candidate(status.external)}
    }
    if own[1].port==0 {own[1]=remote.live_candidate(wire.address_global6(st.port))}
    return
}

// Starts the thread of the session.
@(private)
collab_link_begin :: proc(s:^Session,st:^Collab_State,host:bool,who:string) -> bool {
    link:=st.link
    link^={s=&s.store,org=st.org,repo=st.repo,host=host,virtual=st.virtual,dh=st.dh.public,lu=&st.lu}
    link.own=collab_own(st)
    link.who_length=copy(link.who[:],who)
    if host {link.revision=st.revision}
    return collab_link_start(link)
}

// Each frame of a host: the session opens once its router answered, and
// what the server says of its guests and of its revision is taken.
@(private)
collab_host_poll :: proc(s:^Session,st:^Collab_State,now:f64) {
    link:=st.link
    if link.thread==nil && link.step==.Working {
        if st.mapping_on && wire.mapping_poll(&st.mapping).phase==.Pending && now-st.started<COLLAB_MAPPING_WAIT {return}
        if !collab_link_begin(s,st,true,"") {collab_end(st,"no thread could be started to speak with the org's server")}
        return
    }
    step,why:=collab_link_step(link)
    #partial switch step {
    case .Failed:
        collab_end(st,why)
        return
    case .Open:
        if st.phase==.Updating {collab_host_ready(s,st)}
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
    // A guest whose role went is let go at once, one that reads alone writes no more.
    if moved!=st.roles_seen {
        st.roles_seen=moved
        wire.host_authorize(&st.host)
        for &peer,i in st.peers {
            if i==0 || !peer.used || !peer.admitted {continue}
            if key,role,found:=collab_guest_of(link,peer.dh[:]);found {peer.key,peer.role=key,role}
        }
    }
    // What the host changed on disk reaches the guests through the revision it stands on.
    if offered!=st.revision {
        st.revision=offered
        st.offers+=1
        collab_project_send(st,offered)
    }
    collab_host_offer_poll(s,st,now)
}

// The host's working copy moved, once its files are quiet: the session is
// opened at its new revision, which the guests switch to.
@(private)
collab_host_offer_poll :: proc(s:^Session,st:^Collab_State,now:f64) {
    if now-st.offered_at<COLLAB_REVISION_EVERY {return}
    w:=kai_workspace(s)
    if w==nil {return}
    working:=vcs.repo_working(&w.repo)
    if working=={} || working==st.asked {return}
    st.asked,st.offered_at=working,now
    sync.mutex_lock(&st.link.lock)
    st.link.offer=working
    sync.mutex_unlock(&st.link.lock)
}

// Tells every guest in the scene the revision the host stands on.
@(private)
collab_project_send :: proc(st:^Collab_State,revision:vcs.Revision) {
    m:[1+size_of(vcs.Revision)]u8
    m[0]=u8(Collab_Message.Project)
    r:=revision
    copy(m[1:],r[:])
    for &peer,i in st.peers {
        if i!=0 && peer.used && peer.joined {collab_queue(&peer,m[:])}
    }
}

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
        if st.phase==.Connecting {
            sync.mutex_lock(&link.lock)
            st.revision,st.host_key=link.peer.revision,link.host_key
            sync.mutex_unlock(&link.lock)
            if why:=collab_switch(s,st,st.revision);why!="" {
                collab_end(st,why)
                return
            }
            st.phase=.Updating
        }
        if st.phase!=.Updating || !collab_switch_done(s,st) {return}
        st.phase=.Syncing
        st.peers[0].connected_at=now
        sync.mutex_lock(&link.lock)
        link.join_asked=true
        sync.mutex_unlock(&link.lock)
    case .Met:
        if st.connect_asked {return}
        st.connect_asked=true
        sync.mutex_lock(&link.lock)
        peer:=link.peer
        probed:=link.probed
        sync.mutex_unlock(&link.lock)
        st.probed,st.role_in_repo=probed,peer.role
        addresses:[2]wire.Address
        n:=0
        if st.at.kind!=.None {
            addresses[0]=st.at
            n=1
        }
        for c in peer.candidates[:peer.count] {
            if n==len(addresses) {break}
            addresses[n]=remote.live_address(c)
            n+=1
        }
        st.invitation.lan,st.invitation.public=addresses[0],n>1?addresses[1]:{}
        claim,signed:=collab_claim(s,peer.dh,st.dh.public)
        if !signed {
            collab_end(st,"the device key of this machine could not be read: join again")
            return
        }
        if n==0 || wire.host_connect_identity(&st.host,peer.dh,claim[:],..addresses[:n])!=.None {
            collab_end(st,collab_unreachable(st))
            return
        }
        st.peers[0].connected_at=now
    }
}

// A guest: what it edited and did not commit stays in the change it had,
// which Kai keeps (its undo goes back to it), and its working copy stands on
// a new change on revision: "" or why not.
@(private)
collab_switch :: proc(s:^Session,st:^Collab_State,revision:vcs.Revision) -> string {
    st.switching=true
    w,message:=kai_prepare(s)
    if w==nil {
        st.switching=false
        return message
    }
    working:=vcs.repo_working(&w.repo)
    if working==revision {
        st.switching=false
        return ""
    }
    if files,ok:=kai_changed(w,working,context.temp_allocator);ok && len(files)>0 {
        st.kept=working
        digits:[64]u8
        k:=working
        notify(s,fmt.tprintf("Your local edits stay in change %s: undo in the Kai tab, once out of the session, takes them back",vcs.hex_text(k[:6],digits[:])))
    }
    message,_=kai_switch(s,{revision},"")
    if message!="" {st.switching=false}
    return message
}

// Whether the switch of a guest ended: false while its job brings files.
@(private)
collab_switch_done :: proc(s:^Session,st:^Collab_State) -> bool {
    if !st.switching {return true}
    t:=s.kai.team
    if t!=nil && kai_job_busy(&t.job) {return false}
    st.switching=false
    if t!=nil && t.job.kind==.Switch && t.job.state==.Failed {
        collab_end(st,fmt.tprintf("the host's revision could not be brought here: %s",string(t.job.why[:t.job.why_length])))
        return false
    }
    return true
}

// A guest told of a new revision of the host stands on it.
@(private)
collab_update_request :: proc(s:^Session,st:^Collab_State,revision:vcs.Revision) {
    if st.role!=.Guest || st.phase!=.Joined || revision=={} || revision==st.revision {return}
    st.revision=revision
    st.update_due=true
}

// A guest stands its working copy on the host's newest revision, its files
// from the org's server: what it holds of the session in memory stays.
@(private)
collab_guest_update :: proc(s:^Session,st:^Collab_State) {
    if st.role!=.Guest || st.phase!=.Joined {return}
    if st.switching && collab_switch_done(s,st) {st.updates+=1}
    if !st.update_due || st.switching || s.kai==nil || s.kai.team!=nil && kai_job_busy(&s.kai.team.job) {return}
    st.update_due=false
    if message:=collab_switch(s,st,st.revision);message!="" {
        log.warnf("the host's revision was not taken: %s",message)
        return
    }
    if !st.switching {st.updates+=1}
}

// ---------------------------------------------------------------- asked at the start

COLLAB_ASKED_WAIT :: 30.0 // seconds the editor waits for its project's org before what it was asked fails

// What --share or --join asked, which waits for the project's workspace to
// know its org: the watch of the team reads it after the first frames.
@(private)
Collab_Asked :: struct {
    role:Collab_Role,
    port:int,
    host:[64]u8,
    host_length:int,
    name:[COLLAB_NAME_BYTES]u8,
    name_length:int,
    since:time.Tick,
}

@(private)
collab_start_asked :: proc(s:^Session,role:Collab_Role,port:int,host,name:string) {
    c:=collab_of(s)
    if c==nil {return}
    a:=&c.asked
    a^={role=role,port=port,since=time.tick_now()}
    a.host_length=copy(a.host[:],host)
    a.name_length=copy(a.name[:],name)
}

// Each frame: what was asked starts once the project's org is known.
@(private)
collab_asked_poll :: proc(s:^Session,c:^Collab) {
    a:=&c.asked
    if a.role==.None {return}
    if _,linked:=collab_link(s);!linked {
        if time.duration_seconds(time.tick_since(a.since))<COLLAB_ASKED_WAIT {return}
        log.errorf("the session could not start: %s",collab_error_text(.No_Org))
        a.role=.None
        return
    }
    name:=string(a.name[:a.name_length])
    error:Collab_Error
    if a.role==.Host {error=collab_host(s,a.port,name)} else {error=collab_join(s,string(a.host[:a.host_length]),name)}
    if error!=.None {log.errorf("the session could not start: %s",collab_error_text(error))}
    a.role=.None
}
