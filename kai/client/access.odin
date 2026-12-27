package client

import "core:os"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

account_defaults :: proc(t:^remote.Machine,handle,name,device:string) -> (h,n,d:string) {
    h,n,d=strings.trim_prefix(handle,"@"),name,device
    account,_:=os.lookup_env("USER",context.temp_allocator)
    if account=="" {account,_=os.lookup_env("USERNAME",context.temp_allocator)}
    if h=="" {
        h=account
        if !authority.handle_valid(h) {
            key:=t.identity.key
            h=strings.concatenate({"user-",hex(key[:4])},context.temp_allocator)
        }
    }
    if n=="" {n=t.name!=""?t.name:vcs.name_valid(account)?account:h}
    if d=="" {
        buf:[256]u8
        host:=vcs.host_name(buf[:])
        d=t.device!=""?t.device:vcs.name_valid(host)?strings.clone(host,context.temp_allocator):"computer"
    }
    return
}

login :: proc(t:^remote.Machine,server:="",handle:="",name:="",device:="",operator:=[32]u8{},code:="") -> vcs.Error {
    h,n,d:=account_defaults(t,handle,name,device)
    at:=server!=""?server:t.server!=""?t.server:vcs.default_server()
    if code!="" {return remote.machine_pair_redeem(t,at,code,d)}
    return remote.machine_login(t,at,h,n,d,operator)
}

push_link :: proc(p:^Project,t:^remote.Machine,options:Push_Options) -> (l:remote.Link,error:vcs.Error) {
    r:=&p.workspace.repo
    if held,ok:=remote.machine_link_of(t,r.id);ok {
        if options.team!={} || options.public {
            t.why="already linked: use "+vcs.PROGRAM+" access to change ownership or visibility"
            return {},.Invalid_Argument
        }
        return held,.None
    }
    if options.public {secrets_refuse(r.s,&r.graph,t,"the push",nil,vcs.repo_working(r),vcs.repo_working(r)) or_return}
    if t.user_id=={} {login(t) or_return}
    owner:=options.team=={}?authority.user_owner(t.user_id):authority.team_owner(options.team)
    return project_join(p,t,owner,options.public?.Public:.Private)
}

repo_visibility_set :: proc(t:^remote.Machine,repo:vcs.Repo_Id,vis:authority.Visibility) -> vcs.Error {
    se:remote.Session
    remote.machine_connect(t,&se) or_return
    defer remote.session_close(&se)
    x:=remote.machine_repo_refresh(t,&se,repo) or_return
    if x.visibility==vis {return .None}
    x.visibility=vis
    if e:=remote.repo_update(&se,x);e!=.None {return remote.machine_said(t,&se,e)}
    _,e:=remote.machine_repo_refresh(t,&se,repo)
    return e
}

repo_transfer :: proc(t:^remote.Machine,repo:vcs.Repo_Id,owner:authority.Owner) -> vcs.Error {
    return remote.machine_repo_transfer(t,repo,owner)
}
