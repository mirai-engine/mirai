package kai_assets

import "core:fmt"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// Locks of the files of a project in its org: advice the server keeps, so
// two people do not edit apart what cannot merge. A lock stops no commit and
// no publish; it is shown before the work starts and holds until who holds
// it releases it or publishes, or an admin takes it over. With the server
// away nothing can be asked: Unreachable, and the work goes on.

Lock_View :: struct {
    path:string,
    holder:string, // person@device, as the org names that machine
    mine:bool,     // this device holds it
}

// How the org names the device of key, in the temp allocator: person@device,
// or the start of its key once the org no longer lists it.
member_text :: proc(o:^authority.Org,key:vcs.Key) -> string {
    for m in o.members {
        if m.key==key {return fmt.tprintf("%s@%s",m.name,m.device)}
    }
    key:=key
    return hex(key[:4])
}

// The org as this machine keeps it, read again from its server when it does
// not list every key of holders: a member that joined since.
@(private)
org_naming :: proc(t:^remote.Team,se:^remote.Session,org:vcs.Org_Id,holders:[]vcs.Key) -> authority.Org {
    o,server,_:=remote.team_org(t,org)
    for key in holders {
        if _,listed:=authority.org_role(&o,key);listed {continue}
        if fresh,e:=remote.team_org_refresh(t,se,org,server);e==.None {return fresh}
        break
    }
    return o
}

// The locks of the workspace's repository that hold now, by path.
locks :: proc(p:^Project,t:^remote.Team,out:^[dynamic]Lock_View,allocator:=context.temp_allocator,cancel:^bool=nil) -> vcs.Error {
    l:=project_of(p,t) or_return
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel) or_return
    defer remote.session_close(&se)
    refs,_,e:=remote.refs_read(&se,l.org,l.repo)
    if e!=.None {return remote.team_said(t,&se,e)}
    holders:=make([dynamic]vcs.Key,context.temp_allocator)
    for x in refs.holds {
        if x.kind==.Lock {append(&holders,x.holders[0])}
    }
    o:=org_naming(t,&se,l.org,holders[:])
    for x in refs.holds {
        if x.kind!=.Lock {continue}
        view:=Lock_View{mine=x.holders[0]==t.identity.key}
        view.path=clone(x.path,allocator) or_return
        view.holder=clone(member_text(&o,x.holders[0]),allocator) or_return
        if _,ae:=append(out,view);ae!=nil {return .Out_Of_Memory}
    }
    return .None
}

// Takes the lock of a file of the project, or leaves it this device's.
// Locked, with who holds it in holder and in t.why, when another device has
// it; steal: an admin's, over who holds it.
lock :: proc(p:^Project,t:^remote.Team,path:string,steal:=false,cancel:^bool=nil) -> (holder:string,error:vcs.Error) {
    l:=project_of(p,t) or_return
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel) or_return
    defer remote.session_close(&se)
    e:=remote.lock_set(&se,l.org,l.repo,path,steal)
    if e==.Locked {
        o:=org_naming(t,&se,l.org,{se.holder})
        holder=member_text(&o,se.holder)
        t.why=fmt.tprintf("%s holds %s: ask them to publish or release it (an admin of the org takes it with --steal)",holder,path)
        return holder,.Locked
    }
    if e!=.None {return "",remote.team_said(t,&se,e)}
    return "",.None
}

// Releases the locks this device holds on paths (force: an admin's, whoever
// holds them); no path: every lock this device holds in the repository.
unlock :: proc(p:^Project,t:^remote.Team,paths:[]string,force:=false,cancel:^bool=nil) -> (released:int,error:vcs.Error) {
    l:=project_of(p,t) or_return
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel) or_return
    defer remote.session_close(&se)
    if len(paths)==0 {return locks_release_own(t,&se,l),.None}
    e:vcs.Error
    if released,e=remote.lock_drop(&se,l.org,l.repo,paths,force);e!=.None {return 0,remote.team_said(t,&se,e)}
    return released,.None
}

// Releases every lock this device holds in the repository: what a publish
// does once main has its work.
@(private)
locks_release_own :: proc(t:^remote.Team,se:^remote.Session,l:remote.Link) -> (released:int) {
    refs,_,e:=remote.refs_read(se,l.org,l.repo)
    if e!=.None {return 0}
    paths:=make([dynamic]string,context.temp_allocator)
    for x in refs.holds {
        if x.kind==.Lock && x.holders[0]==t.identity.key {append(&paths,x.path)}
    }
    if len(paths)==0 {return 0}
    released,_=remote.lock_drop(se,l.org,l.repo,paths[:])
    return
}
