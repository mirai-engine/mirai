package hub

import "core:fmt"
import "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

test_owner :: proc(team:kai.Team_Id) -> authority.Owner {return authority.team_owner(team)}
test_scope :: proc(team:kai.Team_Id) -> authority.Invite_Scope {return {.Team,([16]u8)(team)}}

test_handle :: proc(l:^remote.Session) -> string {
    return fmt.tprintf("U%s",id_text(l.identity.key)[:20])
}

test_user :: proc(l:^remote.Session) -> kai.Principal_Id {
    account,_:=remote.user_read(l)
    return account.user.id
}

test_team :: proc(l:^remote.Session,team:kai.Team_Id,name,person,device:string,operator:[32]u8) -> kai.Error {
    if test_user(l)=={} {
        _=remote.user_register(l,test_handle(l),person,device,operator) or_return
    }
    return remote.team_create(l,team,name=="studio"?name:fmt.tprintf("t%s",id_text(team)[:20]),name)
}

test_grant :: proc(l:^remote.Session,team:kai.Team_Id,guest:^remote.Session,role:kai.Role) -> kai.Error {
    user:=test_user(guest)
    if user!={} {return remote.team_member_set(l,team,{user,role})}
    code:=remote.invite_make(l,test_scope(team),role) or_return
    _=remote.invite_redeem(guest,code,test_handle(guest),"Guest","PC") or_return
    return .None
}

test_repo :: proc(l:^remote.Session,team:kai.Team_Id,x:authority.Repo) -> kai.Error {
    doc:=x
    doc.owner=test_owner(team)
    return remote.repo_create(l,doc)
}

// Makes an account and takes it; nobody needs its recovery code.
@(private)
test_account :: proc(m:^remote.Machine,server,handle,name,device:string,operator:=[32]u8{}) -> kai.Error {
    _=remote.machine_register(m,server,handle,name,device,operator) or_return
    return remote.machine_resume(m,server)
}
