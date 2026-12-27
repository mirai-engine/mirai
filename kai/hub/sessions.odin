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
live_allowed :: proc(sv:^Server,g:^Slot) -> bool {
    h:=g.live.host
    if h==nil || !h.watching || !g.watching || h.watch_team!=g.watch_team || h.live.repo=={} || h.c==nil || g.c==nil {return false}
    b:=sv.backing
    doc,e:=authority.repo_read(b,h.live.repo)
    return e==.None && authority.repo_role(b,&doc,authority.user_of(b,h.c.peer))>=.Writer &&
           authority.repo_is_member(b,&doc,authority.user_of(b,g.c.peer))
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
        o,e:=authority.repo_read(sv.backing,repo)
        if e!=.None {return settle(se,id,e)}
        if authority.repo_role(sv.backing,&o,authority.user_of(sv.backing,se.key))<.Writer {
            return refuse(se,id,.Unauthorized,"a live session is hosted by who writes in the repository: ask an admin for the role of writer")
        }
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        watching:=watches(x,team,repo)
        before:kai.Repo_Id
        if watching {
            before=x.live.repo
            if before!=repo || x.live.node!=node {live_forget(sv,x)}
            x.live.repo,x.live.revision,x.live.node=repo,revision,node
        }
        sync.mutex_unlock(&sv.lock)
        if !watching {return refuse(se,id,.Invalid,"watch the repository or its team before hosting a session")}
        if before!=repo {live_ended(sv,team,before)}
        server_event(sv,team,.Sessions,repo)
        return answer(se,id)
    case .Session_Close:
        asked:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        sync.mutex_lock(&sv.lock)
        x:=&sv.slots[se.slot]
        repo:=watches(x,team,asked) && x.live.repo==asked?asked:{}
        if repo!={} {
            live_forget(sv,x)
            x.live.repo,x.live.node={},{}
        }
        sync.mutex_unlock(&sv.lock)
        live_ended(sv,team,repo)
        return answer(se,id)
    case .Session_List:
        repo:=kai.read_value(r,kai.Repo_Id)
        if !whole(r) {return false}
        o,e:=authority.repo_read(sv.backing,repo)
        if e!=.None {return settle(se,id,e)}
        if !authority.repo_is_member(sv.backing,&o,authority.user_of(sv.backing,se.key)) {return settle(se,id,.Unauthorized)}
        list:=make([dynamic]remote.Live_Session,context.temp_allocator)
        sync.mutex_lock(&sv.lock)
        for &x in sv.slots {
            if len(list)==255 {break}
            if !x.open || !watches(&x,team,repo) || x.c==nil || x.live.repo=={} || repo!={} && x.live.repo!=repo {continue}
            if authority.repo_role(sv.backing,&o,authority.user_of(sv.backing,x.c.peer))<.Writer {continue}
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
        o,e:=authority.repo_read(sv.backing,repo)
        if e!=.None {return settle(se,id,e)}
        // Members with a role of their own alone: who reads a public repository as anyone does joins none of its sessions.
        if !authority.repo_is_member(sv.backing,&o,authority.user_of(sv.backing,se.key)) {
            return refuse(se,id,.Unauthorized,"live sessions are for members of this repository")
        }
        role:=authority.repo_role(sv.backing,&o,authority.user_of(sv.backing,se.key))
        out:=kai.writer_make(context.temp_allocator)
        sync.mutex_lock(&sv.lock)
        guest:=&sv.slots[se.slot]
        watching:=watches(guest,team,repo)
        found:=false
        if watching {live_leave(sv,guest)}
        for &x in sv.slots {
            if !watching || !x.open || !watches(&x,team,repo) || x.c==nil || x.c.peer!=host || x.live.repo!=repo || x.c.peer==se.key {continue}
            if authority.repo_role(sv.backing,&o,authority.user_of(sv.backing,host))<.Writer {continue}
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
        if !watching {return refuse(se,id,.Invalid,"watch the repository or its team before joining a session")}
        if !found {return refuse(se,id,.Missing,"that member hosts no session of the repository now: it ended, or it was never open")}
        if out.failed {return refuse(se,id,.Failed,"the server ran out of memory: try again later")}
        return answer(se,id,out.data[:])
    }
    return false
}

// --- Presence ---

@(private)
member_knows :: proc(b:authority.Backing,o:^authority.Team,a,other:kai.Key) -> bool {
    return authority.team_role(o,authority.user_of(b,a))!=.None && authority.team_role(o,authority.user_of(b,other))!=.None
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
    b:=sv.backing
    o,_:=authority.team_read(b,team)
    k:=key
    sync.mutex_lock(&sv.lock)
    defer sync.mutex_unlock(&sv.lock)
    for &x in sv.slots {
        if x.c==nil || x.watch_team!=team || x.c.peer==key || !x.watching {continue}
        if x.watch_repo!={} {
            doc,e:=authority.repo_read(b,x.watch_repo)
            if e!=.None || !authority.repo_is_member(b,&doc,authority.user_of(b,x.c.peer)) ||
               !authority.repo_is_member(b,&doc,authority.user_of(b,key)) {continue}
        } else if !member_knows(b,&o,x.c.peer,key) {continue}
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
    o,e:=authority.repo_read(sv.backing,repo)
    if e!=.None {return settle(se,id,e)}
    if !authority.repo_is_member(sv.backing,&o,authority.user_of(sv.backing,se.key)) {
        return refuse(se,id,.Unauthorized,"who is online in a repository is shown to the members with a role of their own in it: ask an admin for one")
    }
    Listed :: struct #packed {key:kai.Key,connections:u8}
    list:=make([dynamic]Listed,0,len(o.members),context.temp_allocator)
    devices,ce:=authority.repo_devices(sv.backing,&o)
    if ce!=.None {return settle(se,id,ce)}
    for key in devices {
        if key==se.key {continue}
        if len(list)>=int(max(u16)) {return settle(se,id,.Too_Large)}
        append(&list,Listed{key=key})
    }
    sync.mutex_lock(&sv.lock)
    for &x in list {x.connections=u8(min(watchers_of(sv,team,x.key),255))}
    sync.mutex_unlock(&sv.lock)
    count:=transmute([2]u8)u16le(len(list))
    return answer(se,id,count[:],mem.slice_to_bytes(list[:]))
}
