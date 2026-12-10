package kai_assets

import "core:bytes"
import "core:slice"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// Who a repository of an org is for, which an admin of the org sets with a
// command: the org's members by their role in it (org), those and anyone to
// read (public), or the members it lists alone (listed); the least role in
// the org that counts in it; and the role of one member in it, whatever its
// role in the org.

@(private)
ACCESS_WORDS :: [authority.Repo_Access]string{.Org="org",.Public="public",.Listed="listed"}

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
    role:Maybe(vcs.Role), // of member there; nil: what the org makes it
}

// Changes who the repository repo of org is for, on the org as its server
// holds it now.
repo_access_set :: proc(t:^remote.Team,org:vcs.Org_Id,repo:vcs.Repo_Id,change:Access_Change,cancel:^bool=nil) -> vcs.Error {
    _,server:=remote.team_org(t,org) or_return
    se:remote.Session
    remote.team_connect(t,org,&se,cancel) or_return
    defer remote.session_close(&se)
    o:=remote.team_org_refresh(t,&se,org,server) or_return
    x,listed:=authority.org_repo(&o,repo)
    if !listed {
        t.why="the org lists no such repository: mirai kai org show lists them"
        return .Missing
    }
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
    if e:=remote.repo_set(&se,org,x);e!=.None {return remote.team_said(t,&se,e)}
    _,e:=remote.team_org_refresh(t,&se,org,server)
    return e
}
