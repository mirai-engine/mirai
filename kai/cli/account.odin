package cli

import "core:fmt"
import "core:os"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:kai/remote"

@(private)
cmd_account :: proc(verb:string,t:^remote.Machine,a:^Args) -> int {
    args:=a.positionals[:]
    server:=a.server!=""?a.server:t.server!=""?t.server:vcs.default_server()
    if _,_,valid:=vcs.server_parse(server);!valid {return usage_refuse()}
    switch verb {
    case "join":
        code:=strings.trim_space(args[0])
        for scheme in ([]string{"https://","http://"}) {
            if !strings.has_prefix(code,scheme) {continue}
            i:=strings.index(code,"/invite/")
            if i<=len(scheme) {return usage_refuse()}
            code=code[i+len("/invite/"):]
            if end:=strings.index_any(code,"?#");end>=0 {code=code[:end]}
            code=strings.trim_suffix(code,"/")
            break
        }
        if _,ok:=authority.code_hash(code);!ok {return usage_refuse()}
        h,n,d:=client.account_defaults(t,a.handle,a.name,a.device)
        x,e:=remote.machine_invite_redeem(t,server,code,h,n,d)
        if e!=.None {return fail_why(verb,t,e)}
        if x.scope.kind==.Team {
            team,_,_:=remote.machine_team(t,vcs.Team_Id(x.scope.id))
            fmt.printfln("Joined %s as %s.",team.handle,client.role_text(x.role))
        } else {
            repo,_:=remote.machine_repo(t,vcs.Repo_Id(x.scope.id))
            fmt.printfln("Joined as %s. Run "+vcs.PROGRAM+" clone %s/%s.",client.role_text(x.role),client.owner_handle(t,&repo),repo.name)
        }
        return 0
    case "pair":
        if e:=pair(t,server,a.device,os.stdout);e!=.None {return fail_why(verb,t,e)}
    case "approve":
        if t.user_id=={} {return fail_why(verb,t,refresh_account(t))}
        label,e:=remote.machine_pair_approve(t,args[0])
        if e!=.None {return fail_why(verb,t,e)}
        fmt.printfln("%s joined @%s.",label,t.handle)
        return 0
    case "login":
        operator:[32]u8
        if a.operator!="" && !vcs.hex_parse(a.operator,operator[:]) {return usage_refuse()}
        e:vcs.Error
        if a.handle!="" || a.name!="" || a.operator!="" {e=client.login(t,server,a.handle,a.name,a.device,operator)}
        else {e=pair(t,server,a.device,.Web in a.flags?os.stderr:os.stdout)}
        if e!=.None {return fail_why(verb,t,e)}
        if .Web in a.flags {
            token,origin,we:=remote.machine_web_token(t)
            if we!=.None {return fail_why(verb,t,we)}
            url:=origin!=""?fmt.tprintf("%s/#token=%s",origin,token):""
            if .Json in a.flags {return print_report(struct {token,url:string}{token,url})}
            fmt.println(url!=""?url:token)
            return 0
        }
    case "whoami":
        if len(args)==2 {
            if t.user_id=={} {
                if e:=client.login(t,server,name=args[0],device=args[1]);e!=.None {return fail_why(verb,t,e)}
            } else if e:=remote.machine_profile_update(t,args[0],args[1]);e!=.None {return fail_why(verb,t,e)}
        } else if e:=refresh_account(t);e!=.None && e!=.Unreachable {return fail_why(verb,t,e)}
    }
    fmt.printfln("@%s  %s on %s  %s",t.handle,t.name,t.device,remote.server_host(t.server))
    if u,e:=remote.machine_user(t);e==.None {
        for d in u.devices {if !d.revoked {fmt.printfln("  %s%s",d.name,d.key==t.identity.key?" (this device)":"")}}
    }
    return 0
}

// Joins an account that exists, saying on out what approves this device.
@(private)
pair :: proc(t:^remote.Machine,server,device:string,out:^os.File) -> vcs.Error {
    return client.pair(t,server,device,proc(user:rawptr,x:remote.Pair_Request) {
        out:=(^os.File)(user)
        fmt.fprintfln(out,"Code: %s (%d minutes). Approve this device from your account:",x.code,vcs.PAIR_SECONDS/60)
        if x.approve_url!="" {fmt.fprintfln(out,"  in a browser          %s",x.approve_url)}
        fmt.fprintfln(out,"  on a linked device    %s approve %s",vcs.PROGRAM,x.code)
        fmt.fprintfln(out,"No account yet? Stop this and run %s login --handle <name>.",vcs.PROGRAM)
    },out)
}

// Told of every account a command makes (remote.Machine.registered), beside
// what the command itself answers.
@(private)
recovery_said :: proc(t:^remote.Machine) {
    fmt.eprintfln("\nRecovery code: %s\nKeep it somewhere safe. It gives the account back if you lose every device, and it is shown only this once.\n",t.recovery_code)
    remote.machine_recovery_forget(t)
}

@(private)
invite :: proc(t:^remote.Machine,a:^Args,scope:authority.Invite_Scope) -> int {
    role,_:=client.role_of(a.role==""?"writer":a.role)
    seconds:=a.days>0?u32(a.days*86400):u32(remote.INVITE_SECONDS)
    uses:=a.uses_given?u16(a.uses):u16(1)
    code,e:=remote.machine_invite_make(t,scope,role,seconds,uses,a.label)
    if e!=.None {return fail_why("invite",t,e)}
    link:=t.server==vcs.OFFICIAL_SERVER?fmt.tprintf("https://"+vcs.OFFICIAL_HOST+"/invite/%s",code):""
    if .Json in a.flags {return print_report(struct {code,link:string}{code,link})}
    fmt.println(code)
    if link!="" {fmt.println(link)}
    return 0
}

@(private)
revoke :: proc(t:^remote.Machine,a:^Args,scope:authority.Invite_Scope,list:[]authority.Invite,text:string) -> int {
    id,e:=client.invite_find(t,list,text)
    if e==.None {e=remote.machine_invite_drop(t,scope,id)}
    if e!=.None {return fail_why("revoke",t,e)}
    return print_said(a,"Invitation revoked.")
}

@(private)
cmd_sharing :: proc(verb:string,p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    l,e:=client.project_of(p,t)
    if e!=.None {return fail_why(verb,t,e)}
    if t.server!=l.server {return fail_said(verb,.Unauthorized,"log in to this repository's server first")}
    if e=refresh_account(t);e!=.None {return fail_why(verb,t,e)}
    x,re:=remote.machine_repo(t,l.repo)
    if re!=.None {return fail_why(verb,t,re)}
    args:=a.positionals[:]
    sub:=len(args)>0?args[0]:""
    if verb=="access" {
        switch sub {
        case "public","private": e=client.repo_visibility_set(t,l.repo,sub=="public"?.Public:.Private)
        case "transfer":
            owner:=authority.user_owner(t.user_id)
            if args[1]!="personal" {
                team,te:=client.team_find(t,args[1])
                if te!=.None {return fail_why(verb,t,te)}
                owner=authority.team_owner(team)
            }
            e=client.repo_transfer(t,l.repo,owner)
        }
        if e!=.None {return fail_why(verb,t,e)}
        if x,e=remote.machine_repo(t,l.repo);e!=.None {return fail_why(verb,t,e)}
        owner:=client.owner_handle(t,&x)
        vis:=x.visibility==.Public?"public":"private"
        if .Json in a.flags {return print_report(struct {repo_id,owner,visibility:string,personal:bool}{client.hex(x.id[:]),owner,vis,x.owner.kind==.User})}
        fmt.printfln("%s/%s is %s.",owner,x.name,vis)
        return 0
    }
    scope:=client.repo_scope(l.repo)
    switch sub {
    case "invite": return invite(t,a,scope)
    case "revoke": return revoke(t,a,scope,x.invites[:],args[1])
    case "invites":
        Invitation :: struct {id,role,label:string,uses,max_uses:u16,expires:i64}
        list:=make([dynamic]Invitation,context.temp_allocator)
        for &i in x.invites {
            row:=Invitation{client.hex(i.id[:]),client.role_text(i.role),i.label,i.uses,i.max_uses,i.expires/client.NS_PER_MS}
            append(&list,row)
            if .Json not_in a.flags {fmt.printfln("%s %s %s %d/%d uses, %s",row.id,row.role,row.label,row.uses,row.max_uses,expiry_text(i.expires))}
        }
        if .Json in a.flags {return print_report(list[:])}
        if len(list)==0 {fmt.println("No invitations.")}
        return 0
    case "add":
        role,_:=client.role_of(a.role==""?"writer":a.role)
        e=client.repo_member_set(t,l.repo,args[1],role)
    case "remove": e=client.repo_member_remove(t,l.repo,args[1])
    }
    if e!=.None {return fail_why(verb,t,e)}
    if x,e=remote.machine_repo(t,l.repo);e!=.None {return fail_why(verb,t,e)}
    list:=client.repo_members(t,&x)
    if .Json in a.flags {return print_report(list)}
    for m in list {fmt.printfln("@%s  %s (%s)",m.handle,m.role,m.source)}
    return 0
}
