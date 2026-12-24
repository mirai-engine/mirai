package hub

import "core:mem"
import "core:sync"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:transport"

// The live sessions of the editor, as the server knows them: in memory alone,
// each on the slot of the watching connection of its host, so it ends with
// that connection. The server lists them to who has a role of its own in
// their repository, and introduces a guest and the host to each other
// (Session_Meet, kai.link_introduce): the endpoints of the two connect to it
// too, find each other by it, and go by its relay where nothing else gets
// through between them, for as long as both may.
// Presence is the same memory: a member is online in a
// team while a connection of its device watches the team, however many do.

RELAY_TOTAL :: 2<<20 // bytes a second the relay carries, as kai serve starts a server

// What the connection of a slot is to live sessions.
@(private)
Live :: struct {
    repo:kai.Repo_Id,       // of the session it hosts; zero: none
    revision:kai.Revision,  // what the host stands on
    node:transport.Key,     // of the host's endpoint
    host:^Slot,             // a guest's: of the session it joined last; nil: none
    guest:transport.Key,    // and the node it joined from
}

// Ends what the server does for the two ends of a guest's session. Under sv.lock.
@(private)
live_leave :: proc(sv:^Server,g:^Slot) {
    if g.live.host==nil {return}
    kai.link_introduce(&sv.link,g.live.guest,g.live.host.live.node,.None)
    g.live.host,g.live.guest=nil,{}
}

// And of every session x is an end of, before its slot can be another's. Under sv.lock.
live_forget :: proc(sv:^Server,x:^Slot) {
    live_leave(sv,x)
    if x.live.repo=={} {return}
    for &g in sv.slots {
        if g.live.host==x {live_leave(sv,&g)}
    }
}

// Whether the guest g may still be in the session it joined.
@(private)
live_allowed :: proc(o:^authority.Team,g:^Slot) -> bool {
    h:=g.live.host
    return h!=nil && h.watching && g.watching && h.watch_team==g.watch_team && h.live.repo!={} && h.c!=nil && g.c!=nil &&
        authority.team_repo_role(o,h.live.repo,h.c.peer)>=.Writer && authority.team_repo_peer(o,h.live.repo,g.c.peer)
}

// The host whose session ends: those who read its repository are told.
live_ended :: proc(sv:^Server,team:kai.Team_Id,repo:kai.Repo_Id) {
    if repo!={} {server_event(sv,team,.Sessions,repo)}
}

// Serves a request about a live session.
@(private)
request_session :: proc(se:^Caller,kind:kai.Msg,id:u32,team:kai.Team_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    #partial switch kind {
    case .Session_Open:
        repo:=kai.read_value(r,kai.Repo_Id)
        revision:=kai.read_value(r,kai.Revision)
        node:=kai.read_value(r,transport.Key)
        if !whole(r) {return false}
        if repo=={} || revision=={} || node=={} {return refuse(se,id,.Invalid,"a session names its repository, its revision and its node")}
        o,e:=authority.team_read(sv.backing,team)
        if e!=.None {return settle(se,id,e)}
        if !authority.team_repo_peer(&o,repo,se.key) || authority.team_repo_role(&o,repo,se.key)<.Writer {
            return refuse(se,id,.Unauthorized,"a live session is hosted by who writes in the repository: ask an admin for the role of writer")
        }
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        watching:=x.watching && x.watch_team==team
        before:kai.Repo_Id
        if watching {
            before=x.live.repo
            if before!=repo || x.live.node!=node {live_forget(sv,x)}
            x.live.repo,x.live.revision,x.live.node=repo,revision,node
        }
        sync.mutex_unlock(&sv.lock)
        if !watching {return refuse(se,id,.Invalid,"a session lives on a connection that watches its team: watch the team first")}
        if before!=repo {live_ended(sv,team,before)}
        server_event(sv,team,.Sessions,repo)
        return answer(se,id)
    case .Session_Close:
        if !whole(r) {return false}
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        repo:=x.watch_team==team?x.live.repo:{}
        if x.watch_team==team {
            live_forget(sv,x)
            x.live.repo,x.live.node={},{}
        }
        sync.mutex_unlock(&sv.lock)
        live_ended(sv,team,repo)
        return answer(se,id)
    case .Session_List:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        o,e:=authority.team_read(sv.backing,team)
        if e!=.None {return settle(se,id,e)}
        if _,member:=authority.team_role(&o,se.key);!member {return settle(se,id,.Unauthorized)}
        list:=make([dynamic]remote.Live_Session,context.temp_allocator)
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if len(list)==255 {break}
            if !x.open || !x.watching || x.watch_team!=team || x.c==nil || x.live.repo=={} || repo!={} && x.live.repo!=repo {continue}
            if !authority.team_repo_peer(&o,x.live.repo,se.key) || authority.team_repo_role(&o,x.live.repo,x.c.peer)<.Writer {continue}
            append(&list,remote.Live_Session{x.live.repo,x.c.peer,x.live.revision,x.live.node})
        }
        sync.mutex_unlock(&sv.lock)
        return answer(se,id,{u8(len(list))},mem.slice_to_bytes(list[:]))
    case .Session_Join:
        repo:=kai.read_value(r,kai.Repo_Id)
        host:=kai.read_value(r,kai.Key)
        node:=kai.read_value(r,transport.Key)
        if !whole(r) {return false}
        if node=={} {return refuse(se,id,.Invalid,"a guest names its node")}
        o,e:=authority.team_read(sv.backing,team)
        if e!=.None {return settle(se,id,e)}
        // Members with a role of their own alone: who reads a public repository as anyone does joins none of its sessions.
        if !authority.team_repo_peer(&o,repo,se.key) {
            return refuse(se,id,.Unauthorized,"the live sessions of a repository are for the members of its team with a role in it: ask an admin for one")
        }
        role:=authority.team_repo_role(&o,repo,se.key)
        out:=kai.writer_make(context.temp_allocator)
        sync.mutex_lock(&sv.lock)
        guest:=&sv.slots[se.slot]
        watching:=guest.watching && guest.watch_team==team
        found:=false
        if watching {live_leave(sv,guest)}
        for &x in sv.slots {
            if !watching || !x.open || !x.watching || x.watch_team!=team || x.c==nil || x.c.peer!=host || x.live.repo!=repo || x.c.peer==se.key {continue}
            if authority.team_repo_role(&o,repo,host)<.Writer {continue}
            meet:=kai.writer_make(context.temp_allocator)
            kai.write_value(&meet,repo)
            kai.write_value(&meet,se.key)
            kai.write_value(&meet,u8(role))
            kai.write_value(&meet,node)
            if !event_put(&x,team,.Session_Meet,meet.data[:]) {continue}
            guest.live.host,guest.live.guest=&x,node
            kai.link_introduce(&sv.link,node,x.live.node,sv.options.relay_rate>0?.Relayed:.Direct)
            kai.write_value(&out,u8(role))
            kai.write_value(&out,x.live.revision)
            kai.write_value(&out,x.live.node)
            found=true
            break
        }
        sync.mutex_unlock(&sv.lock)
        if !watching {return refuse(se,id,.Invalid,"a session is joined on a connection that watches its team: watch the team first")}
        if !found {return refuse(se,id,.Missing,"that member hosts no session of the repository now: it ended, or it was never open")}
        if out.failed {return refuse(se,id,.Failed,"the server ran out of memory: try again later")}
        return answer(se,id,out.data[:])
    }
    return false
}

// --- Presence ---

// Whether a's device may know of b's in o: a member of role Reader or more
// knows every member, one of role None those it works with in a repository
// (as Team_Read shows them).
@(private)
member_knows :: proc(o:^authority.Team,a,b:kai.Key) -> bool {
    role,member:=authority.team_role(o,a)
    if _,other:=authority.team_role(o,b);!member || !other {return false}
    if role>=.Reader || a==b {return true}
    for x in o.repos {
        if authority.team_repo_peer(o,x.id,a) && authority.team_repo_peer(o,x.id,b) {return true}
    }
    return false
}

// The connections of key that watch team now. Under the server's lock.
@(private)
watchers_of :: proc(sv:^Server,team:kai.Team_Id,key:kai.Key) -> (count:int) {
    for &x in sv.slots {
        if x.open && x.watching && x.watch_team==team && x.c!=nil && x.c.peer==key {count+=1}
    }
    return
}

// Tells the watchers of team that know key that it went online or offline:
// its first connection began to watch, or its last one ended.
@(private)
presence_moved :: proc(sv:^Server,team:kai.Team_Id,key:kai.Key) {
    if team=={} {return}
    o,e:=authority.team_read(sv.backing,team)
    if e!=.None {return}
    k:=key
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    for &x in sv.slots {
        if x.c==nil || x.watch_team!=team || x.c.peer==key || !member_knows(&o,x.c.peer,key) {continue}
        event_put(&x,team,.Presence,k[:])
    }
}

// Serves Presence: the members with a role of their own in a repository, and
// how many connections of each watch its team, for who has one there too.
@(private)
request_presence :: proc(se:^Caller,id:u32,team:kai.Team_Id,r:^kai.Reader) -> bool {
    sv:=se.sv
    repo:=kai.read_value(r,kai.Repo_Id)
    if !whole(r) {return false}
    if repo=={} {return refuse(se,id,.Invalid,"presence names a repository of the team")}
    o,e:=authority.team_read(sv.backing,team)
    if e!=.None {return settle(se,id,e)}
    if !authority.team_repo_peer(&o,repo,se.key) {
        return refuse(se,id,.Unauthorized,"who is online in a repository is shown to the members with a role of their own in it: ask an admin for one")
    }
    Listed :: struct #packed {key:kai.Key,connections:u8}
    list:=make([dynamic]Listed,0,len(o.members),context.temp_allocator)
    for m in o.members {
        if m.key!=se.key && authority.team_repo_peer(&o,repo,m.key) && len(list)<int(max(u16)) {append(&list,Listed{key=m.key})}
    }
    sync.mutex_lock(&sv.lock)
    for &x in list {x.connections=u8(min(watchers_of(sv,team,x.key),255))}
    sync.mutex_unlock(&sv.lock)
    count:=transmute([2]u8)u16le(len(list))
    return answer(se,id,count[:],mem.slice_to_bytes(list[:]))
}
