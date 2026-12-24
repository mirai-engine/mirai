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
// the role and the tokens of its device in a team, and the events a watcher
// is sent.

@(private)
Slot :: struct {
    open,proved:bool,
    guest:bool,        // once proved: its device is a member of no team (Caller.guest)
    address:net.Address,
    udp:bool,
    socket:net.TCP_Socket, // not with udp
    c:^kai.Conn,       // once proved
    watching:bool,
    watch_team:kai.Team_Id,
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

// What the session's device is in a team, and in one repository of it.
@(private)
Standing :: struct {
    team:kai.Team_Id,
    repo:kai.Repo_Id,   // the repository it was asked of; zero: none
    read:time.Tick,
    member:bool,
    role:kai.Role,      // in the team; None for who is no member
    listed:bool,        // the team lists repo
    repo_role:kai.Role, // in repo: authority.team_repo_role
}

// The standing of the session's device in team, and in repo when it names
// one, read again every ROLE_SECONDS with the scopes of the tokens it uses
// there: a member removed, a role changed or a token dropped or past its time
// holds no longer than that. found false when the team does not read.
@(private)
session_standing :: proc(se:^Caller,team:kai.Team_Id,repo:kai.Repo_Id={}) -> (x:Standing,found:bool) {
    x=se.standing
    if x.team==team && x.read!={} && time.tick_since(x.read)<ROLE_SECONDS*time.Second && (repo=={} || repo==x.repo) {return x,true}
    o,e:=authority.team_read(se.sv.backing,team)
    if e!=.None {return {},false}
    x={team=team,repo=repo,read=time.tick_now()}
    x.role,x.member=authority.team_role(&o,se.key)
    if x.member {caller_admit(se,true)}
    if repo!={} {
        _,x.listed=authority.team_repo(&o,repo)
        x.repo_role=authority.team_repo_role(&o,repo,se.key)
    }
    se.standing=x
    now:=time.now()._nsec
    for &t in se.tokens {
        if t.team!=team || t.scopes=={} {continue}
        t.scopes=token_scopes(&o,t.secret,now)
        if t.scopes=={} {crypto.zero_explicit(&t,size_of(t))}
    }
    return x,true
}

// The scopes the token of secret gives in o now.
@(private)
token_scopes :: proc(o:^authority.Team,secret:[32]u8,now:i64) -> (scopes:authority.Scopes) {
    for scope in authority.Scope {
        if authority.team_token_allows(o,secret,scope,now) {scopes+={scope}}
    }
    return
}

@(private)
session_scope :: proc(se:^Caller,team:kai.Team_Id,scope:authority.Scope) -> bool {
    if _,found:=session_standing(se,team);!found {return false}
    for t in se.tokens {
        if t.team==team && scope in t.scopes {return true}
    }
    return false
}

// --- Events ---

// Puts an event for the watcher of slot x in its outbox: the event's kind,
// its team, then parts. Under the server's lock. A watcher whose outbox is
// full reads none of what it was sent and is let go. False when it took
// nothing.
@(private)
event_put :: proc(x:^Slot,team:kai.Team_Id,kind:kai.Event_Kind,parts:..[]u8) -> bool {
    ob:=x.outbox
    if !x.open || !x.watching || x.c==nil || ob==nil || ob.ended {return false}
    n:=4+1+size_of(kai.Team_Id)
    for p in parts {n+=len(p)}
    // Loss is normal for the inner transport. Keep room for control events.
    if kind==.Session_Data && ob.used+2+n>OUTBOX_BYTES/2 {return false}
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
    o:=team
    copy(b[7:],o[:])
    at:=7+size_of(kai.Team_Id)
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
        if n>0 {pause(sv,.Event_Send)}
        for at:=0;at<n; {
            size:=int(ob.sending[at])|int(ob.sending[at+1])<<8
            event:=ob.sending[at+2:][:size]
            // Its id, then its kind: the datagrams of a live session arrive soon or not at all.
            soon:=size>4 && event[4]==u8(kai.Event_Kind.Session_Data)
            sent:=kai.conn_send_datagram(ob.c,.Event,event) if soon else kai.conn_send(ob.c,.Event,event)
            if !sent {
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
    // A watcher let go with a full outbox stopped watching already: it is gone all the same.
    team:=x.watch_team
    ddc_peers_drop(sv,se.slot)
    relay_forget(sv,x)
    x.watching,x.outbox=false,nil
    last:=team!={} && watchers_of(sv,team,se.key)==0
    ob.ended=true
    sync.cond_signal(&ob.ready)
    sync.mutex_unlock(&sv.lock)
    if last {presence_moved(sv,team,se.key)}
    // A send to a watcher that reads nothing waits no longer.
    kai.conn_close(se.c)
    thread.join(ob.thread)
    thread.destroy(ob.thread)
    free(ob)
    se.outbox=nil
}

// Tells the connections that watch team that something of it moved: those of
// its members now that the team did, and of them those that read repo that its
// refs did. Who was removed since it began to watch is told nothing more.
@(private)
server_event :: proc(sv:^Server,team:kai.Team_Id,kind:kai.Event_Kind,repo:kai.Repo_Id) {
    o,e:=authority.team_read(sv.backing,team)
    if e!=.None && kind!=.Team {return}
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    if kind==.Team {ddc_prune(sv,team,&o)}
    r:=repo
    for &x in sv.slots {
        if x.c==nil || x.watch_team!=team {continue}
        if kind==.Team && x.live.route.host!=nil && (e!=.None || !relay_allowed(&o,&x)) {x.live.route={}}
        if e!=.None {continue}
        if _,member:=authority.team_role(&o,x.c.peer);!member {continue}
        if kind==.Refs && authority.team_repo_role(&o,repo,x.c.peer)<.Reader {continue}
        if kind==.Sessions && !authority.team_repo_peer(&o,repo,x.c.peer) {continue}
        event_put(&x,team,kind,kind==.Refs || kind==.Sessions?r[:]:nil)
    }
}

// Serves a request of a session about itself: a token it bears, what it
// watches and what it sends another member.
@(private)
request_admit :: proc(se:^Caller,kind:kai.Msg,id:u32,team:kai.Team_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    b:=sv.backing
    now:=time.now()._nsec
    #partial switch kind {
    case .Token_Use:
        secret:=kai.read_value(r,[32]u8)
        if !whole(r) {return false}
        scopes:authority.Scopes
        if o,e:=authority.team_read(b,team);e==.None {scopes=token_scopes(&o,secret,now)}
        if scopes=={} {return refuse(se,id,.Expired,"the server knows no such token of that team, or it is past its time: ask an admin for a new one")}
        place:=-1
        for t,k in se.tokens {
            if t.team==team && t.secret==secret {place=k}
            if place<0 && t.scopes=={} {place=k}
        }
        if place<0 {return refuse(se,id,.Busy,"this connection uses as many tokens as it may: open another")}
        se.tokens[place]={team,secret,scopes}
        caller_admit(se,false)
        return answer(se,id,{transmute(u8)scopes})
    case .Note:
        to:=kai.read_value(r,kai.Key)
        if r.short || len(r.data)-r.at>kai.NOTE_MAX {return false}
        bytes:=r.data[r.at:]
        o,e:=authority.team_read(b,team)
        if e!=.None {return settle(se,id,e)}
        // Between two that know each other: a member of role None knows
        // only those it works with in a repository (member_knows).
        if !member_knows(&o,se.key,to) || !member_knows(&o,to,se.key) {return settle(se,id,.Unauthorized)}
        from:=se.key
        delivered:u8
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if x.watch_team!=team || x.c==nil || x.c.peer!=to {continue}
            if event_put(&x,team,.Note,from[:],bytes) && delivered<255 {delivered+=1}
        }
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,{delivered})
    case .Watch:
        se.standing={}
        if !whole(r) {return false}
        if x,_:=session_standing(se,team);!x.member {return settle(se,id,.Unauthorized)}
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
        ended_team,ended:=x.watch_team,x.live.repo
        relay_forget(sv,x)
        left:=x.watching && ended_team!=team?ended_team:{}
        first:=x.watching && ended_team==team?false:watchers_of(sv,team,se.key)==0
        ddc_peers_drop(sv,se.slot)
        x.watching,x.watch_team,x.watch_id,x.outbox=true,team,id,se.outbox
        // What it held and hosted of the team it watched before is not said of this one.
        x.holds_repo,x.holds,x.meet_ip,x.meet_port,x.live.repo={},{},{},0,{}
        last:=left!={} && watchers_of(sv,left,se.key)==0
        sync.mutex_unlock(&sv.lock)
        live_ended(sv,ended_team,ended)
        if last {presence_moved(sv,left,se.key)}
        if first {presence_moved(sv,team,se.key)}
        return answer(se,id)
    }
    return false
}
