package remote

import "core:mem"
import "mirai:kai"
import "mirai:transport"

// What a machine asks of a server about the live sessions of its editor
// (kai/hub/sessions.odin): who hosts one, on which node, and who meets whom.
// What the two ends then say to each other is the program's own, on endpoints
// of the transport that connect to the server too, which introduces them.

// A session open in a repository, as Session_List says it.
Live_Session :: struct #packed {
    repo:kai.Repo_Id,
    host:kai.Key,
    revision:kai.Revision,
    node:transport.Key,
}

// One end of a live session as the server introduces it: the host to a guest
// (live_join), or a guest to its host (Event Session_Meet).
Live_Peer :: struct {
    repo:kai.Repo_Id,
    key:kai.Key,      // a guest's; zero for a host, which the guest named
    role:kai.Role,    // the guest's in the repository
    revision:kai.Revision, // the host's
    node:transport.Key, // of its endpoint
}

// The last successful introduction or host announcement on a watch.
@(private)
Announcement :: struct {
    repo:kai.Repo_Id,
    revision:kai.Revision,
    host:kai.Key, // zero for a host announcement
    node,peer:transport.Key,
}

// Hosts a session of repo at revision, on the endpoint node, as l says, which
// watches team: it lives as long as l.
live_open :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,revision:kai.Revision,node:transport.Key) -> kai.Error {
    w:=body_make(team)
    kai.write_value(&w,repo)
    kai.write_value(&w,revision)
    kai.write_value(&w,node)
    answer:=send(l,.Session_Open,&w) or_return
    if len(answer)!=0 {return session_fail(l,.Corrupt)}
    if h:=l.held;h!=nil && h.team==team {h.live={repo=repo,revision=revision,node=node}}
    return .None
}

live_close :: proc(l:^Session,team:kai.Team_Id) -> kai.Error {
    w:=body_make(team)
    answer:=send(l,.Session_Close,&w) or_return
    if len(answer)!=0 {return session_fail(l,.Corrupt)}
    if h:=l.held;h!=nil && h.team==team {h.live={}}
    return .None
}

// The sessions open in repo (zero: in every repository of team this device has
// a role of its own in), in allocator.
live_list :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (list:[]Live_Session,error:kai.Error) {
    w:=body_make(team)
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
    connections:u8, // of its device that watch the team now; 0: offline
}

// The members with a role of their own in repo but this device, and how many
// connections of each watch team now, in allocator: Unauthorized when this
// device has no role of its own there. A watching session is told when one
// goes online or offline (Event Presence) and reads this again.
presence :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,allocator:=context.temp_allocator) -> (list:[]Presence,error:kai.Error) {
    w:=body_make(team)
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

// Joins the session host keeps in repo from the endpoint node: the server
// tells the host of this machine (Session_Meet), this machine of the host, and
// introduces the two endpoints.
live_join :: proc(l:^Session,team:kai.Team_Id,repo:kai.Repo_Id,host:kai.Key,node:transport.Key) -> (p:Live_Peer,error:kai.Error) {
    w:=body_make(team)
    kai.write_value(&w,repo)
    kai.write_value(&w,host)
    kai.write_value(&w,node)
    answer:=send(l,.Session_Join,&w) or_return
    r:=kai.Reader{data=answer}
    role:=kai.read_value(&r,u8)
    p.revision=kai.read_value(&r,kai.Revision)
    p.node=kai.read_value(&r,transport.Key)
    if r.short || r.at!=len(answer) || role>u8(max(kai.Role)) || p.node=={} {return {},session_fail(l,.Corrupt)}
    p.repo,p.role=repo,kai.Role(role)
    if h:=l.held;h!=nil && h.team==team && (h.live.repo=={} || h.live.host!={}) {
        h.live={repo=repo,host=host,node=node,peer=p.node}
    }
    return p,.None
}

// The guest of an Event Session_Meet: false when the bytes are not one.
live_meet_parse :: proc(bytes:[]u8,p:^Live_Peer) -> bool {
    r:=kai.Reader{data=bytes}
    p^={}
    p.repo=kai.read_value(&r,kai.Repo_Id)
    p.key=kai.read_value(&r,kai.Key)
    role:=kai.read_value(&r,u8)
    p.node=kai.read_value(&r,transport.Key)
    if r.short || r.at!=len(bytes) || role>u8(max(kai.Role)) || p.key=={} || p.node=={} {return false}
    p.role=kai.Role(role)
    return true
}
