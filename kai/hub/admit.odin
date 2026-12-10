package hub

import "core:crypto"
import "core:fmt"
import "core:net"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:kai"
import "mirai:kai/authority"

// Who a connection is to the server and what it is told: the slot each holds,
// the role and the tokens of its device in an org, and the events a watcher
// is sent.

@(private)
Slot :: struct {
    open,proved:bool,
    guest:bool,        // once proved: its device is a member of no org (Caller.guest)
    address:net.Address,
    socket:net.TCP_Socket,
    c:^kai.Conn,       // once proved
    watching:bool,
    watch_all:bool,    // a server that follows this one: told when any org or the refs of any repository move
    watch_org:kai.Org_Id,
    watch_id:u32,
    outbox:^Outbox,    // a watcher's events, which its own thread sends
    holds_repo:kai.Repo_Id, // the watcher's machine holds the files of holds, a revision of this repository
    holds:kai.Revision,
    meet_ip:kai.Ip,         // where it says a member of its own network meets it
    meet_port:u16,          // the port its connection to the server leaves from; zero: it serves none
    live:Live,              // the live session it hosts and what its echo saw (sessions.odin)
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

// What the session's device is in an org, and in one repository of it.
@(private)
Standing :: struct {
    org:kai.Org_Id,
    repo:kai.Repo_Id,   // the repository it was asked of; zero: none
    read:time.Tick,
    member:bool,
    role:kai.Role,      // in the org; None for who is no member
    listed:bool,        // the org lists repo
    repo_role:kai.Role, // in repo: authority.org_repo_role
}

// The standing of the session's device in org, and in repo when it names
// one, read again every ROLE_SECONDS with the scopes of the tokens it uses
// there: a member removed, a role changed or a token dropped or past its time
// holds no longer than that. found false when the org does not read.
@(private)
session_standing :: proc(se:^Caller,org:kai.Org_Id,repo:kai.Repo_Id={}) -> (x:Standing,found:bool) {
    x=se.standing
    if x.org==org && x.read!={} && time.tick_since(x.read)<ROLE_SECONDS*time.Second && (repo=={} || repo==x.repo) {return x,true}
    o,e:=authority.org_read(se.sv.backing,org)
    if e!=.None {return {},false}
    x={org=org,repo=repo,read=time.tick_now()}
    x.role,x.member=authority.org_role(&o,se.key)
    if x.member {caller_admit(se,true)}
    if repo!={} {
        _,x.listed=authority.org_repo(&o,repo)
        x.repo_role=authority.org_repo_role(&o,repo,se.key)
    }
    se.standing=x
    now:=time.now()._nsec
    for &t in se.tokens {
        if t.org!=org || t.scopes=={} {continue}
        t.scopes=token_scopes(&o,t.secret,now)
        if t.scopes=={} {crypto.zero_explicit(&t,size_of(t))}
    }
    return x,true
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
    if _,found:=session_standing(se,org);!found {return false}
    // A server that follows this one reads every repository, and no cache: what it builds is its own.
    if se.replica {return scope==.Read}
    for t in se.tokens {
        if t.org==org && scope in t.scopes {return true}
    }
    return false
}

// --- Events ---

// Puts an event for the watcher of slot x in its outbox: the event's kind,
// its org, then parts. Under the server's lock. A watcher whose outbox is
// full reads none of what it was sent and is let go. False when it took
// nothing.
@(private)
event_put :: proc(x:^Slot,org:kai.Org_Id,kind:kai.Event_Kind,parts:..[]u8) -> bool {
    ob:=x.outbox
    if !x.open || !x.watching || x.c==nil || ob==nil || ob.ended {return false}
    n:=4+1+size_of(kai.Org_Id)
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
    o:=org
    copy(b[7:],o[:])
    at:=7+size_of(kai.Org_Id)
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
    x.watching,x.watch_all,x.outbox=false,false,nil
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

// Tells the connections that watch org that something of it moved: those of
// its members now that the org did, and of them those that read repo that its
// refs did, and every server that follows this one. Who was removed since it
// began to watch is told nothing more.
@(private)
server_event :: proc(sv:^Server,org:kai.Org_Id,kind:kai.Event_Kind,repo:kai.Repo_Id) {
    o,e:=authority.org_read(sv.backing,org)
    if e!=.None {return}
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    r:=repo
    for &x in sv.slots {
        if x.c==nil || !x.watch_all && x.watch_org!=org {continue}
        if !x.watch_all {
            if _,member:=authority.org_role(&o,x.c.peer);!member {continue}
            if kind==.Refs && authority.org_repo_role(&o,repo,x.c.peer)<.Reader {continue}
            if kind==.Sessions && !authority.org_repo_peer(&o,repo,x.c.peer) {continue}
        }
        if kind==.Sessions && x.watch_all {continue}
        event_put(&x,org,kind,kind==.Refs || kind==.Sessions?r[:]:nil)
    }
}

// A link that signs a browser in on the web view as the device, once
// (link_make): an address of the web view with the link's secret.
@(private)
request_web_link :: proc(se:^Caller,id:u32,r:^kai.Reader) -> bool {
    sv:=se.sv
    if !whole(r) {return false}
    if sv.web.address_text=="" {return refuse(se,id,.Missing,"this server has no web view: who runs it starts it with --http")}
    // Who the device is, as the first org of the server that lists it says.
    who:string
    orgs,_:=authority.orgs_list(sv.backing)
    for org in orgs {
        o,e:=authority.org_read(sv.backing,org)
        if e!=.None {continue}
        for m in o.members {
            if m.key==se.key {who=fmt.tprintf("%s@%s",m.name,m.device)}
        }
        if who!="" {break}
    }
    if who=="" {return refuse(se,id,.Unauthorized,"this device is in no org of this server: join one first")}
    secret,refusal:=link_make(sv,se.key,who)
    if refusal!=.None {return refuse(se,id,refusal,"the server holds as many links as it may: try again in a few minutes")}
    w:=kai.writer_make(context.temp_allocator)
    kai.write_sized(&w,fmt.tprintf("%s/in/%s",sv.web.address_text,bytes_hex(secret[:])))
    crypto.zero_explicit(&secret,size_of(secret))
    return answer(se,id,w.data[:])
}

// Serves a request of a session about itself: a token it bears, what it
// watches and what it sends another member.
@(private)
request_admit :: proc(se:^Caller,kind:kai.Msg,id:u32,org:kai.Org_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    b:=sv.backing
    now:=time.now()._nsec
    #partial switch kind {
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
        caller_admit(se,false)
        return answer(se,id,{transmute(u8)scopes})
    case .Note:
        to:=kai.read_value(r,kai.Key)
        if r.short || len(r.data)-r.at>kai.NOTE_MAX {return false}
        bytes:=r.data[r.at:]
        o,e:=authority.org_read(b,org)
        if e!=.None {return settle(se,id,e)}
        // Between two that may know each other: a member of role None is
        // shown no other member, so it sends none a note and is sent none.
        from_role,_:=authority.org_role(&o,se.key)
        to_role,_:=authority.org_role(&o,to)
        if from_role<.Reader || to_role<.Reader {return settle(se,id,.Unauthorized)}
        from:=se.key
        delivered:u8
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if x.watch_org!=org || x.c==nil || x.c.peer!=to {continue}
            if event_put(&x,org,.Note,from[:],bytes) && delivered<255 {delivered+=1}
        }
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,{delivered})
    case .Watch:
        if !whole(r) {return false}
        // Of no org: a server that follows this one watches them all.
        all:=org=={} && se.replica
        if x,_:=session_standing(se,org);!all && !x.member {return settle(se,id,.Unauthorized)}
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
        ended_org,ended:=x.watch_org,x.live.repo
        x.watching,x.watch_all,x.watch_org,x.watch_id,x.outbox=true,all,org,id,se.outbox
        // What it held and hosted of the org it watched before is not said of this one.
        x.holds_repo,x.holds,x.meet_ip,x.meet_port,x.live.repo={},{},{},0,{}
        sync.mutex_unlock(&sv.lock)
        live_ended(sv,ended_org,ended)
        return answer(se,id)
    }
    return false
}
