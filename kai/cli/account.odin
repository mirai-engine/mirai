package cli

import "core:crypto"
import "core:fmt"
import "core:os"
import "core:strings"
import vcs "kai:kai"
import "kai:kai/authority"
import "kai:kai/client"
import "kai:kai/remote"
import "kai:std/subprocess"

@(private)
cmd_account :: proc(verb:string,t:^remote.Machine,a:^Args) -> int {
    args:=a.positionals[:]
    server:=a.server!=""?a.server:t.server!=""?t.server:vcs.default_server()
    if _,_,valid:=vcs.server_parse(server);!valid {return usage_refuse(a)}
    usage:vcs.Team_Usage
    measured:=false
    switch verb {
    case "join": return join(t,a,server)
    case "approve":
        if t.user_id=={} {
            if e:=refresh_account(t);e!=.None {return fail_why(a,verb,t,e)}
        }
        label,e:=remote.machine_pair_approve(t,args[0])
        if e!=.None {return fail_why(a,verb,t,e)}
        fmt.printfln("%s joined @%s.",label,t.handle)
        return 0
    case "signup": if code:=signup(t,a,server);code!=0 {return code}
    case "login":
        if e:=pair(t,a,server);e!=.None {return fail_why(a,verb,t,e)}
        if .Web in a.flags {
            token,origin,we:=remote.machine_web_token(t)
            if we!=.None {return fail_why(a,verb,t,we)}
            url:=origin!=""?fmt.tprintf("%s/#token=%s",origin,token):""
            if .Json in a.flags {return print_report(struct {token,url:string}{token,url})}
            fmt.println(url!=""?url:token)
            return 0
        }
    case "whoami","repos":
        if len(args)==2 {
            if t.user_id=={} {
                if e:=client.resume(t);e!=.None && e!=.Unauthorized && e!=.Unreachable {
                    return fail_why(a,verb,t,e)
                }
                t.why=""
            }
            if t.user_id=={} {
                if e:=remote.machine_profile_set(t,args[0],args[1]);e!=.None {return fail_why(a,verb,t,e)}
                say(a,os.stdout,"This machine is %s on %s. It has no account yet: kai login joins yours.",t.name,t.device)
                return 0
            }
            if e:=remote.machine_profile_update(t,args[0],args[1]);e!=.None {return fail_why(a,verb,t,e)}
        } else if t.user_id=={} {
            if e:=client.resume(t);e!=.None {return fail_why(a,verb,t,e)}
        }
        l:remote.Session
        if e:=remote.machine_connect(t,&l);e==.None {
            defer remote.session_close(&l)
            if len(args)==0 {
                if e=remote.machine_refresh(t,&l);e!=.None {return fail_why(a,verb,t,e)}
            }
            if verb=="repos" {return personal_repos(t,a,&l)}
            usage,e=remote.team_usage(&l,vcs.Team_Id(t.user_id))
            measured=e==.None
        } else if verb=="repos" || e!=.Unreachable {return fail_why(a,verb,t,e)}
    }
    fmt.printfln("@%s  %s on %s  %s",t.handle,t.name,t.device,remote.server_host(t.server))
    if measured {team_space("Storage",i64(usage.repo_bytes),i64(usage.repo_limit))}
    if u,e:=remote.machine_user(t);e==.None {
        for d in u.devices {if !d.revoked {fmt.printfln("  %s%s",d.name,d.key==t.identity.key?" (this device)":"")}}
    }
    return 0
}

@(private)
personal_repos :: proc(t:^remote.Machine,a:^Args,l:^remote.Session) -> int {
    // A handle asks only for public repositories. List memberships and filter by owner.
    ids,e:=remote.repo_list(l)
    if e!=.None {return fail_why(a,"repos",t,remote.machine_said(t,l,e))}
    Repo :: struct {repo_id,name,owner,visibility:string}
    list:=make([dynamic]Repo,context.temp_allocator)
    for id in ids {
        x,re:=remote.machine_repo(t,id)
        if re!=.None {return fail_why(a,"repos",t,re)}
        if x.owner!=authority.user_owner(t.user_id) {continue}
        row:=Repo{client.hex(x.id[:]),x.name,t.handle,x.visibility==.Public?"public":"private"}
        append(&list,row)
        if .Json not_in a.flags {fmt.printfln("%s/%s (%s)",row.owner,row.name,row.visibility)}
    }
    if .Json in a.flags {return print_report(list[:])}
    if len(list)==0 {fmt.println("No personal repositories.")}
    return 0
}

// Makes an account with this device in it. Its recovery code is shown once, so
// only where a person reads it, and before anything else that may fail.
@(private)
signup :: proc(t:^remote.Machine,a:^Args,server:string) -> int {
    operator:[32]u8
    if a.operator!="" && !vcs.hex_parse(a.operator,operator[:]) {return usage_refuse(a)}
    if !os.is_tty(os.stdin) || !os.is_tty(os.stderr) {
        return fail_said(a,"signup",.Invalid_Argument,"run kai signup in an interactive terminal so the recovery code is not written to logs")
    }
    handle:=strings.trim_prefix(a.handle,"@")
    if handle=="" {return fail_said(a,"signup",.Invalid_Argument,authority.HANDLE_RULE)}
    fmt.fprintf(os.stderr,"Create new account @%s on %s? [y/N]: ",handle,remote.server_host(server))
    buf:[32]u8
    n,re:=os.read(os.stdin,buf[:])
    answer:=strings.to_lower(strings.trim_space(string(buf[:max(n,0)])),context.temp_allocator)
    if re!=nil || (answer!="y" && answer!="yes") {return fail_said(a,"signup",.Invalid_Argument,"cancelled")}
    code,e:=client.register(t,server,a.handle,a.name,a.device,operator)
    if e!=.None {return fail_why(a,"signup",t,e)}
    fmt.eprintfln("\nRecovery code: %s\nKeep it somewhere safe. It gives the account back if you lose every device, and it is shown only this once.\n",code)
    crypto.zero_explicit(raw_data(code),len(code))
    if e=client.resume(t,server);e!=.None {
        say(a,os.stderr,"The account was made, but reading it failed: kai login resumes it.")
        return fail_why(a,"signup",t,e)
    }
    return 0
}

@(private)
browser_url :: proc(url:string) -> bool {
    if !strings.has_prefix(url,"https://") && !strings.has_prefix(url,"http://") {return false}
    if strings.contains_any(url,"\"<>`\\") {return false}
    for r in url {if r<0x21 || r>0x7e {return false}}
    return true
}

// Joins an account that exists, saying what approves this device: on stderr
// for web, whose token stdout holds alone. A person at a screen of this machine
// also gets the page that approves it.
@(private)
pair :: proc(t:^remote.Machine,a:^Args,server:string) -> vcs.Error {
    Show :: struct {a:^Args,out:^os.File,open:bool}
    web:=.Web in a.flags
    _,ssh:=os.lookup_env("SSH_CONNECTION",context.temp_allocator)
    _,tty:=os.lookup_env("SSH_TTY",context.temp_allocator)
    show:=Show{a=a,out=web?os.stderr:os.stdout}
    show.open=!web && .No_Browser not_in a.flags && !ssh && !tty &&
              os.is_tty(os.stdout) && os.is_tty(os.stdin) && os.is_tty(os.stderr)
    when ODIN_OS==.Linux {
        show.open&&=os.get_env("DISPLAY",context.temp_allocator)!="" ||
                    os.get_env("WAYLAND_DISPLAY",context.temp_allocator)!=""
    }
    return client.pair(t,server,a.device,proc(user:rawptr,x:remote.Pair_Request) {
        show:=(^Show)(user)
        fmt.fprintfln(show.out,"Code: %s (%d minutes). Approve this device from your account:",x.code,vcs.PAIR_SECONDS/60)
        if x.approve_url!="" {fmt.fprintfln(show.out,"  in a browser          %s",x.approve_url)}
        say(show.a,show.out,"  on a linked device    kai approve %s",x.code)
        say(show.a,show.out,"No account yet? Stop this and run kai signup --handle <name>.")
        if !show.open || !browser_url(x.approve_url) {return}
        when ODIN_OS==.Windows {
            open_browser(x.approve_url)
        } else {
            _,_=subprocess.detached({command={ODIN_OS==.Darwin?"/usr/bin/open":"xdg-open",x.approve_url}})
        }
    },&show)
}

// Redeems an invitation, a code or a link of a server's web. A device with no
// account there gets one, which only --handle asks for.
@(private)
join :: proc(t:^remote.Machine,a:^Args,server:string) -> int {
    server:=server
    code,host,ok:=invite_parse(a.positionals[0])
    if !ok {return usage_refuse(a)}
    if host!="" && a.server=="" {
        // The web of a server says neither its port nor its key, and a code goes to its own server alone.
        if !strings.equal_fold(host,vcs.OFFICIAL_HOST) {
            return fail_said(a,"join",.Invalid_Argument,fmt.tprintf("the invitation is of %s: name its server with --server host:port#key",host))
        }
        server=vcs.OFFICIAL_SERVER
    }
    x,made,e:=client.join(t,server,code,a.handle,a.name,a.device)
    if made {
        say(a,os.stderr,"The account @%s has no recovery code: make one now in the web app, under Cuenta y seguridad (kai login --web). Without it the account is lost with its devices.",strings.trim_prefix(a.handle,"@"))
    }
    if e!=.None {return fail_why(a,"join",t,e)}
    if x.scope.kind==.Team {
        team,_,_:=remote.machine_team(t,vcs.Team_Id(x.scope.id))
        fmt.printfln("Joined %s as %s.",team.handle,client.role_text(x.role))
    } else {
        repo,_:=remote.machine_repo(t,vcs.Repo_Id(x.scope.id))
        say(a,os.stdout,"Joined as %s. Run kai clone %s/%s.",client.role_text(x.role),client.owner_handle(t,&repo),repo.name)
    }
    return 0
}

// The code of an invitation, alone or in a link, and the host of the link; ""
// for a code alone.
@(private)
invite_parse :: proc(text:string) -> (code,host:string,ok:bool) {
    code=strings.trim_space(text)
    for scheme in ([]string{"https://","http://"}) {
        if !strings.has_prefix(code,scheme) {continue}
        rest:=code[len(scheme):]
        end:=strings.index_any(rest,"/?#")
        if end<=0 || !strings.has_prefix(rest[end:],"/invite/") {return}
        host=strings.trim_suffix(rest[:end],":443" if scheme=="https://" else ":80")
        // user@host reads as a host it is not.
        if host=="" || strings.contains_any(host,"@\\ ") {return "","",false}
        code=rest[end+len("/invite/"):]
        if cut:=strings.index_any(code,"?#");cut>=0 {code=code[:cut]}
        code=strings.trim_suffix(code,"/")
        break
    }
    _,ok=authority.code_hash(code)
    return
}

@(private)
invite :: proc(t:^remote.Machine,a:^Args,scope:authority.Invite_Scope) -> int {
    role,_:=client.role_of(a.role==""?"writer":a.role)
    seconds:=a.days>0?u32(a.days*86400):u32(remote.INVITE_SECONDS)
    uses:=a.uses_given?u16(a.uses):u16(1)
    code,e:=remote.machine_invite_make(t,scope,role,seconds,uses,a.label)
    if e!=.None {return fail_why(a,"invite",t,e)}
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
    if e!=.None {return fail_why(a,"revoke",t,e)}
    return print_said(a,"Invitation revoked.")
}

@(private)
cmd_sharing :: proc(verb:string,p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    l,e:=client.project_of(p,t)
    if e!=.None {return fail_why(a,verb,t,e)}
    if t.user_id=={} {
        e=client.resume(t,l.server)
    } else {
        if t.server!=l.server {return fail_said(a,verb,.Unauthorized,"log in to this repository's server first")}
        e=refresh_account(t)
    }
    if e!=.None {return fail_why(a,verb,t,e)}
    x,re:=remote.machine_repo(t,l.repo)
    if re!=.None {return fail_why(a,verb,t,re)}
    args:=a.positionals[:]
    sub:=len(args)>0?args[0]:""
    if verb=="access" {
        switch sub {
        case "public","private": e=client.repo_visibility_set(t,l.repo,sub=="public"?.Public:.Private)
        case "transfer":
            owner:=authority.user_owner(t.user_id)
            if args[1]!="personal" {
                team,te:=client.team_find(t,args[1])
                if te!=.None {return fail_why(a,verb,t,te)}
                owner=authority.team_owner(team)
            }
            e=client.repo_transfer(t,l.repo,owner)
        }
        if e!=.None {return fail_why(a,verb,t,e)}
        if x,e=remote.machine_repo(t,l.repo);e!=.None {return fail_why(a,verb,t,e)}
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
    if e!=.None {return fail_why(a,verb,t,e)}
    if x,e=remote.machine_repo(t,l.repo);e!=.None {return fail_why(a,verb,t,e)}
    list:=client.repo_members(t,&x)
    if .Json in a.flags {return print_report(list)}
    for m in list {fmt.printfln("@%s  %s (%s)",m.handle,m.role,m.source)}
    return 0
}
