package client

import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

repo_scope :: proc(id:vcs.Repo_Id) -> authority.Invite_Scope {return {.Repo,([16]u8)(id)}}
team_scope :: proc(id:vcs.Team_Id) -> authority.Invite_Scope {return {.Team,([16]u8)(id)}}

repo_directory :: proc(t:^remote.Machine,id:vcs.Repo_Id) -> remote.Directory {
    return remote.machine_directory(t,repo_scope(id))
}

owner_handle :: proc(t:^remote.Machine,x:^authority.Repo) -> string {
    if x.owner==authority.user_owner(t.user_id) {return t.handle}
    if x.owner.kind==.Team {
        if o,_,e:=remote.machine_team(t,vcs.Team_Id(x.owner.id));e==.None {return o.handle}
    }
    return repo_directory(t,x.id).handle
}

member_id :: proc(t:^remote.Machine,handle:string) -> (id:vcs.Principal_Id,error:vcs.Error) {
    if !strings.has_prefix(handle,"@") || !authority.handle_valid(handle[1:]) {return {},.Invalid_Argument}
    se:remote.Session
    remote.machine_connect(t,&se) or_return
    defer remote.session_close(&se)
    id,error=remote.user_find(&se,handle[1:])
    if error!=.None {t.why="no user with that handle"}
    return
}

repo_member_set :: proc(t:^remote.Machine,id:vcs.Repo_Id,handle:string,role:vcs.Role) -> vcs.Error {
    if role<.Reader || role>.Admin {return .Invalid_Argument}
    user:=member_id(t,handle) or_return
    return remote.machine_repo_member_set(t,id,{user,role})
}

repo_member_remove :: proc(t:^remote.Machine,id:vcs.Repo_Id,handle:string) -> vcs.Error {
    user:=member_id(t,handle) or_return
    return remote.machine_repo_member_remove(t,id,user)
}

Member_Report :: struct {handle,role,source:string}

repo_members :: proc(t:^remote.Machine,x:^authority.Repo) -> []Member_Report {
    list:=make([dynamic]Member_Report,context.temp_allocator)
    append(&list,Member_Report{owner_handle(t,x),"admin","owner"})
    for m in repo_directory(t,x.id).members {
        if x.owner==authority.user_owner(m.user.id) {continue}
        explicit:=false
        for grant in x.members {explicit||=grant.user==m.user.id}
        if !explicit && (x.owner.kind!=.Team || x.team_access!=.Inherit) {continue}
        append(&list,Member_Report{m.user.handle,role_text(m.role),explicit?"member":"team"})
    }
    return list[:]
}

invite_find :: proc(t:^remote.Machine,invites:[]authority.Invite,text:string) -> (id:[16]u8,error:vcs.Error) {
    list:=make([dynamic]Named,context.temp_allocator)
    for &x in invites {append(&list,Named{"",x.id[:]})}
    return invites[named_find(t,"invitation",text,list[:]) or_return].id,.None
}
