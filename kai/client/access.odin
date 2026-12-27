package client

import "core:os"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// The system's name for whoever uses this machine, or one of its key where a
// server takes no such handle (authority.handle_valid): root, ana.torres.
handle_default :: proc(account:string,key:vcs.Key) -> string {
    if authority.handle_valid(account) {return account}
    k:=key
    return strings.concatenate({"user-",hex(k[:4])},context.temp_allocator)
}

account_defaults :: proc(t:^remote.Machine,handle,name,device:string) -> (h,n,d:string) {
    h,n,d=strings.trim_prefix(handle,"@"),name,device
    account,_:=os.lookup_env("USER",context.temp_allocator)
    if account=="" {account,_=os.lookup_env("USERNAME",context.temp_allocator)}
    if h=="" {h=handle_default(account,t.identity.key)}
    if n=="" {n=t.name!=""?t.name:vcs.name_valid(account)?account:h}
    if d=="" {
        buf:[256]u8
        host:=vcs.host_name(buf[:])
        d=t.device!=""?t.device:vcs.name_valid(host)?strings.clone(host,context.temp_allocator):"computer"
    }
    return
}

@(private)
login_server :: proc(t:^remote.Machine,server:string) -> string {
    return server!=""?server:t.server!=""?t.server:vcs.default_server()
}

// Resumes this machine's account on server, or makes one (remote.machine_login).
login :: proc(t:^remote.Machine,server:="",handle:="",name:="",device:="",operator:=[32]u8{}) -> vcs.Error {
    h,n,d:=account_defaults(t,handle,name,device)
    return remote.machine_login(t,login_server(t,server),h,n,d,operator)
}

// Resumes this machine's account on server, or joins one that exists once a
// device or a browser of it approves (remote.machine_pair).
pair :: proc(t:^remote.Machine,server,device:string,show:proc(user:rawptr,x:remote.Pair_Request),user:rawptr=nil,cancel:^bool=nil) -> vcs.Error {
    _,_,d:=account_defaults(t,"","",device)
    return remote.machine_pair(t,login_server(t,server),d,show,user,cancel)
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
