package client

import "core:bytes"
import "core:slice"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// Who a repository of a team is for, which an admin of the team sets with a
// command: the team's members by their role in it (team), those and anyone to
// read (public), or the members it lists alone (listed); the least role in
// the team that counts in it; and the role of one member in it, whatever its
// role in the team.

@(private)
ACCESS_WORDS :: [authority.Repo_Access]string{.Team="team",.Public="public",.Listed="listed"}

access_of :: proc(text:string) -> (access:authority.Repo_Access,ok:bool) {
    words:=ACCESS_WORDS
    for word,a in words {
        if word==text {return a,true}
    }
    return
}

access_text :: proc(access:authority.Repo_Access) -> string {
    words:=ACCESS_WORDS
    return words[access]
}

// What an admin changes of a repository's access; what is nil stays.
Access_Change :: struct {
    access:Maybe(authority.Repo_Access),
    least:Maybe(vcs.Role),
    member:vcs.Key,       // whose role in it changes; zero: nobody's
    role:Maybe(vcs.Role), // of member there; nil: what the team makes it
    force:bool,           // Public without this machine's look for paths named like secrets: its server still looks
}

// Changes who the repository repo of team is for, on the team as its server
// holds it now. One whose history holds a path named like a secret is not made
// public without force (public_refuse).
repo_access_set :: proc(t:^remote.Machine,team:vcs.Team_Id,repo:vcs.Repo_Id,change:Access_Change,cancel:^bool=nil) -> vcs.Error {
    server:=remote.machine_server(t,team) or_return
    se:remote.Session
    remote.machine_connect(t,team,&se,cancel) or_return
    defer remote.session_close(&se)
    o:=remote.machine_team_refresh(t,&se,team,server) or_return
    x,listed:=authority.team_repo(&o,repo)
    if !listed {
        t.why="the team lists no such repository: "+vcs.PROGRAM+" team show lists them"
        return .Missing
    }
    if access,given:=change.access.?;given && access==.Public && x.access!=.Public {public_refuse(t,&se,{team=team,repo=repo},change.force) or_return}
    x.access=change.access.? or_else x.access
    x.min_role=change.least.? or_else x.min_role
    if change.member!={} {
        roles:=make([dynamic]authority.Repo_Role,0,len(x.roles)+1,context.temp_allocator)
        for r in x.roles {
            if r.key!=change.member {append(&roles,r)}
        }
        if role,own:=change.role.?;own {append(&roles,authority.Repo_Role{change.member,role})}
        slice.sort_by(roles[:],proc(a,b:authority.Repo_Role) -> bool {
            a,b:=a,b
            return bytes.compare(a.key[:],b.key[:])<0
        })
        x.roles=roles
    }
    if e:=remote.repo_set(&se,team,x);e!=.None {return remote.machine_said(t,&se,e)}
    _,e:=remote.machine_team_refresh(t,&se,team,server)
    return e
}
