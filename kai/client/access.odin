package client

import "core:os"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// What an account is made with where a command does not say: the names of the
// person and of this device. handle: as given, with no @.
account_defaults :: proc(t:^remote.Machine,handle,name,device:string) -> (h,n,d:string) {
    h,n,d=strings.trim_prefix(handle,"@"),name,device
    account,_:=os.lookup_env("USER",context.temp_allocator)
    if account=="" {account,_=os.lookup_env("USERNAME",context.temp_allocator)}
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

// Resumes the account this device has on server: Unauthorized when it has none
// (remote.machine_resume).
resume :: proc(t:^remote.Machine,server:="") -> vcs.Error {
    return remote.machine_resume(t,login_server(t,server))
}

// Makes the account handle on server for this device: keep or show code, then
// resume (remote.machine_register).
register :: proc(t:^remote.Machine,server,handle,name,device:string,operator:=[32]u8{}) -> (code:string,error:vcs.Error) {
    h,n,d:=account_defaults(t,handle,name,device)
    return remote.machine_register(t,login_server(t,server),h,n,d,operator)
}

// Redeems the invitation code on server. A device with no account there gets
// one, but only with a handle to make it with. made: it did, also when an error
// came after, and the server gives such an account no recovery code, which
// whoever calls says.
join :: proc(t:^remote.Machine,server,code,handle,name,device:string) -> (x:remote.Redemption,made:bool,error:vcs.Error) {
    h,n,d:=account_defaults(t,handle,name,device)
    // The server may know this device by an account the machine was not told of.
    resumed:=remote.machine_resume(t,server)
    if resumed!=.None && resumed!=.Unauthorized {return {},false,resumed}
    if resumed==.Unauthorized && h=="" {
        t.why=strings.concatenate({"this device has no account on ",remote.server_host(server),": "+vcs.PROGRAM+" login joins yours, or make one with the invitation by giving its name (--handle <name>)"},context.temp_allocator)
        return {},false,.Unauthorized
    }
    t.why=""
    x,error=remote.machine_invite_redeem(t,server,code,h,n,d)
    if resumed==.None {return x,false,error}
    // The server makes the account before it redeems: a failure may leave it there.
    made=error==.None || x.scope.id!={}
    if error!=.None {
        why:=t.why
        made||=remote.machine_resume(t,server)==.None
        t.why=why
    }
    return x,made,error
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
    if t.user_id=={} {
        t.why="this device has no account yet: "+vcs.PROGRAM+" login joins yours, or "+vcs.PROGRAM+" signup --handle <name> makes one. Then push again"
        return {},.Unauthorized
    }
    if options.public {secrets_refuse(r.s,&r.graph,t,"the push",nil,vcs.repo_working(r),vcs.repo_working(r)) or_return}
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
