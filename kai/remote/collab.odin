package remote

import "core:mem"
import cnet "core:net"
import "core:sync"
import "core:time"
import "mirai:kai"
import wire "mirai:net"

// What a machine asks of a server about the live sessions of the editor
// (kai/hub/sessions.odin), and the UDP of one end of them: a transport that
// wraps the socket of the session's net.Host, so that the datagrams of the
// server's echo and those that open a router's way (live_punch) leave from
// the very port the session speaks on, and never reach the host.

LIVE_PUNCH :: "KAI8H"   // what one end sends the other's candidates, so its router lets the other's datagrams in
LIVE_PROBES :: 3        // datagrams to the echo, ECHO_EVERY apart, until it answers
ECHO_EVERY :: 150*time.Millisecond
ECHO_WAIT :: time.Second // past this with no answer, the network keeps UDP from the server

// A session open in a repository, as Session_List says it.
Live_Session :: struct #packed {
    repo:kai.Repo_Id,
    host:kai.Key,
    revision:kai.Revision,
}

// One end of a live session as the server introduces it: the host to a guest
// (live_join), or a guest to its host (Event Session_Meet).
Live_Peer :: struct {
    repo:kai.Repo_Id,
    key:kai.Key,      // a guest's; zero for a host, which the guest named
    role:kai.Role,    // the guest's in the repository
    revision:kai.Revision, // the host's
    dh:[32]u8,        // the key of its session
    candidates:[kai.SESSION_CANDIDATES]kai.Session_Candidate,
    count:int,
}

// A token of the echo: what this connection's UDP carries to the server.
echo_token :: proc(l:^Session,org:kai.Org_Id) -> (token:[kai.ECHO_TOKEN]u8,error:kai.Error) {
    w:=body_make(org)
    answer:=send(l,.Session_Echo_Token,&w) or_return
    if len(answer)!=kai.ECHO_TOKEN {return {},session_fail(l,.Corrupt)}
    copy(token[:],answer)
    return token,.None
}

@(private)
candidates_write :: proc(w:^kai.Writer,own:[]kai.Session_Candidate) {
    n:=min(len(own),kai.SESSION_CANDIDATES-1)
    kai.write_value(w,u8(n))
    kai.write_bytes(w,mem.slice_to_bytes(own[:n]))
}

// Hosts a session of repo at revision on l, which watches org: it lives as
// long as l. own: where this machine says it is reached (its network first).
live_open :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,revision:kai.Revision,dh:[32]u8,own:[]kai.Session_Candidate) -> kai.Error {
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,revision)
    kai.write_value(&w,dh)
    candidates_write(&w,own)
    _,e:=send(l,.Session_Open,&w)
    return e
}

live_close :: proc(l:^Session,org:kai.Org_Id) -> kai.Error {
    w:=body_make(org)
    _,e:=send(l,.Session_Close,&w)
    return e
}

// The sessions open in repo (zero: in every repository of org this device has
// a role of its own in), in allocator.
live_list :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (list:[]Live_Session,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,repo)
    answer:=send(l,.Session_List,&w) or_return
    if len(answer)<1 || len(answer)!=1+int(answer[0])*size_of(Live_Session) {return nil,session_fail(l,.Corrupt)}
    out,me:=make([]Live_Session,int(answer[0]),allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    copy(mem.slice_to_bytes(out),answer[1:])
    return out,.None
}

// A member with a role of its own in a repository, as Presence says it.
Presence :: struct #packed {
    key:kai.Key,
    connections:u8, // of its device that watch the org now; 0: offline
}

// The members with a role of their own in repo but this device, and how many
// connections of each watch org now, in allocator: Unauthorized when this
// device has no role of its own there. A watching session is told when one
// goes online or offline (Event Presence) and reads this again.
presence :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (list:[]Presence,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,repo)
    answer:=send(l,.Presence,&w) or_return
    if len(answer)<2 {return nil,session_fail(l,.Corrupt)}
    count:=int(answer[0])|int(answer[1])<<8
    if len(answer)!=2+count*size_of(Presence) {return nil,session_fail(l,.Corrupt)}
    out,me:=make([]Presence,count,allocator)
    if me!=nil {return nil,.Out_Of_Memory}
    copy(mem.slice_to_bytes(out),answer[2:])
    return out,.None
}

// Joins the session host keeps in repo as dh: the server tells the host of
// this machine (Session_Meet), and this machine of the host.
live_join :: proc(l:^Session,org:kai.Org_Id,repo:kai.Repo_Id,host:kai.Key,dh:[32]u8,own:[]kai.Session_Candidate) -> (p:Live_Peer,error:kai.Error) {
    w:=body_make(org)
    kai.write_value(&w,repo)
    kai.write_value(&w,host)
    kai.write_value(&w,dh)
    candidates_write(&w,own)
    answer:=send(l,.Session_Join,&w) or_return
    r:=kai.Reader{data=answer}
    role:=kai.read_value(&r,u8)
    p.revision=kai.read_value(&r,kai.Revision)
    p.dh=kai.read_value(&r,[32]u8)
    if role>u8(max(kai.Role)) || !live_candidates_read(&r,&p) {return {},session_fail(l,.Corrupt)}
    p.repo,p.role=repo,kai.Role(role)
    return p,.None
}

// The guest of an Event Session_Meet: false when the bytes are not one.
live_meet_parse :: proc(bytes:[]u8,p:^Live_Peer) -> bool {
    r:=kai.Reader{data=bytes}
    p^={}
    p.repo=kai.read_value(&r,kai.Repo_Id)
    p.key=kai.read_value(&r,kai.Key)
    role:=kai.read_value(&r,u8)
    p.dh=kai.read_value(&r,[32]u8)
    if r.short || role>u8(max(kai.Role)) || p.key=={} || p.dh=={} {return false}
    p.role=kai.Role(role)
    return live_candidates_read(&r,p)
}

@(private)
live_candidates_read :: proc(r:^kai.Reader,p:^Live_Peer) -> bool {
    count:=int(kai.read_value(r,u8))
    if r.short || count>kai.SESSION_CANDIDATES {return false}
    for k in 0..<count {p.candidates[k]=kai.read_value(r,kai.Session_Candidate)}
    p.count=count
    return !r.short && r.at==len(r.data)
}

// A candidate as an address of net.
live_address :: proc(c:kai.Session_Candidate) -> wire.Address {
    if c.port==0 {return {}}
    endpoint:=cnet.Endpoint{address=transmute(cnet.IP6_Address)c.ip,port=int(c.port)}
    return wire.address_from_endpoint(endpoint)
}

// An address of net as a candidate; none for what is not IPv4 or IPv6.
live_candidate :: proc(address:wire.Address) -> (c:kai.Session_Candidate) {
    a:=address
    #partial switch a.kind {
    case .IP4:
        c.ip[10],c.ip[11]=0xff,0xff
        copy(c.ip[12:],a.ip[:4])
    case .IP6: c.ip=a.ip
    case: return
    }
    c.port=u16le(a.port)
    return
}

// The UDP of one end of a live session: the transport its net.Host runs on.
// The worker of that host reads it; the editor's thread sends through it.
Live_Udp :: struct {
    inner:wire.Transport,
    token:[kai.ECHO_TOKEN]u8, // of the echo asked now; under lock
    echoed:bool,              // the echo answered it; under lock
    lock:sync.Mutex,
}

live_transport :: proc(lu:^Live_Udp,inner:wire.Transport) -> wire.Transport {
    lu.inner=inner
    return {lu,live_send,live_receive,live_wait,live_wake}
}

@(private)
live_send :: proc(data:rawptr,batch:[]wire.Datagram) -> int {
    lu:=(^Live_Udp)(data)
    return lu.inner.send(lu.inner.data,batch)
}

// Takes the echo's answers and the punches of the other end out of what
// arrived: neither is a datagram of the session.
@(private)
live_receive :: proc(data:rawptr,batch:[]wire.Datagram) -> int {
    lu:=(^Live_Udp)(data)
    n:=lu.inner.receive(lu.inner.data,batch)
    kept:=0
    for k in 0..<n {
        d:=batch[k]
        if len(d.bytes)==len(LIVE_PUNCH) && string(d.bytes)==LIVE_PUNCH {continue}
        if len(d.bytes)==kai.ECHO_BYTES && string(d.bytes[:5])==kai.ECHO_REPLY {
            sync.mutex_lock(&lu.lock)
            if lu.token!={} && mem.compare(d.bytes[5:],lu.token[:])==0 {lu.echoed=true}
            sync.mutex_unlock(&lu.lock)
            continue
        }
        // What is kept keeps its own buffer: the slots of a batch are swapped, not copied.
        batch[k],batch[kept]=batch[kept],batch[k]
        kept+=1
    }
    return kept
}

@(private)
live_wait :: proc(data:rawptr,seconds:f64) {
    lu:=(^Live_Udp)(data)
    if lu.inner.wait!=nil {lu.inner.wait(lu.inner.data,seconds)}
}

@(private)
live_wake :: proc(data:rawptr) {
    lu:=(^Live_Udp)(data)
    if lu.inner.wake!=nil {lu.inner.wake(lu.inner.data)}
}

// The UDP address of the echo of the server l is connected to: the address
// and port of its TCP.
live_echo_address :: proc(l:^Session) -> wire.Address {
    if l.c==nil {return {}}
    return wire.address_from_endpoint(l.c.remote)
}

// Sends the echo of server the token, at most LIVE_PROBES times, until it
// answers or ECHO_WAIT passes, or cancel is set: whether it answered. The
// worker of the session's net.Host reads the answer, so it must run.
live_probe :: proc(lu:^Live_Udp,server:wire.Address,token:[kai.ECHO_TOKEN]u8,cancel:^bool=nil) -> bool {
    if server.kind==.None {return false}
    sync.mutex_lock(&lu.lock)
    lu.token,lu.echoed=token,false
    sync.mutex_unlock(&lu.lock)
    probe:[kai.ECHO_BYTES]u8
    copy(probe[:],kai.ECHO_PROBE)
    t:=token
    copy(probe[5:],t[:])
    started:=time.tick_now()
    sent:=0
    for time.tick_since(started)<ECHO_WAIT && !(cancel!=nil && sync.atomic_load(cancel)) {
        if sent<LIVE_PROBES && time.tick_since(started)>=time.Duration(sent)*ECHO_EVERY {
            batch:=[1]wire.Datagram{{server,probe[:]}}
            live_send(lu,batch[:])
            sent+=1
        }
        sync.mutex_lock(&lu.lock)
        echoed:=lu.echoed
        sync.mutex_unlock(&lu.lock)
        if echoed {return true}
        time.sleep(5*time.Millisecond)
    }
    return false
}

// Sends each address a datagram that the other end's transport drops: what
// opens this end's router and firewall to what the other end sends from there.
live_punch :: proc(lu:^Live_Udp,addresses:[]wire.Address) {
    batch:[kai.SESSION_CANDIDATES]wire.Datagram
    n:=0
    for a in addresses {
        if a.kind==.None || n==len(batch) {continue}
        batch[n]={a,transmute([]u8)string(LIVE_PUNCH)}
        n+=1
    }
    if n>0 {live_send(lu,batch[:n])}
}
