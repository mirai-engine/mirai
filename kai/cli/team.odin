package cli

import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"
import "core:time/timezone"
import vcs "kai:kai"
import "kai:kai/authority"
import "kai:kai/client"
import "kai:kai/remote"
import "kai:std/base"

@(private)
team_space :: proc(label:string,used,limit:i64) {
    if limit==0 {
        fmt.printfln("  %s off",label)
        return
    }
    warning:=remote.quota_warning(used,limit)
    fmt.printfln("  %s %s / %s%s",label,base.bytes_text(used),base.bytes_text(limit),
                 warning!=""?fmt.tprintf("  %s",warning):"")
}

// kai team: this machine's names and its teams on their servers (members,
// repositories, invites and tokens), through kai/remote as the editor does.
@(private)
cmd_team :: proc(t:^remote.Machine,a:^Args) -> int {
    positionals:=a.positionals[:]
    if len(positionals)==0 {positionals={"list"}}
    if e:=refresh_account(t);e!=.None {return fail_why(a,"team",t,e)}
    switch positionals[0] {
    case "token": return cmd_token(t,a)
    case "cache": return cmd_cache(t,a)
    case "stats": return cmd_server_stats(t,a)
    case "invite":
        team,e:=client.team_find(t,positionals[1])
        if e!=.None {return fail_why(a,"team invite",t,e)}
        scope:=client.team_scope(team)
        if len(positionals)==4 {
            o,_,_:=remote.machine_team(t,team)
            return revoke(t,a,scope,o.invites[:],positionals[3])
        }
        return invite(t,a,scope)
    case "list":
        for id in remote.machine_team_ids(t) {
            v:client.Team_View
            if client.team_view(t,id,&v)!=.None {continue}
            hex:[32]u8
            fmt.printfln("%s %s on %s (%s, %d members, %d repositories)",vcs.team_ref_name(id,&hex)[:8],v.handle,v.server,v.role,len(v.members),len(v.repos))
        }
    case "new":
        handle:=positionals[1]
        name:=len(positionals)==3?positionals[2]:handle
        if _,e:=remote.machine_team_create(t,handle,name);e!=.None {return fail_why(a,"team new",t,e)}
        say(a,os.stdout,"Created %s. Use kai push --team %s to share a project.",name,handle)
    case "show":
        id,oe:=client.team_find(t,positionals[1])
        if oe!=.None {return fail_why(a,"team show",t)}
        client.teams_sync(t)
        v:client.Team_View
        if client.team_view(t,id,&v)!=.None {return fail_why(a,"team show",t)}
        fmt.printfln("%s on %s; you are %s",v.name,v.server,v.role!=""?v.role:"no member")
        if v.usage.repo_limit>0 {
            team_space("Storage",i64(v.usage.repo_bytes),i64(v.usage.repo_limit))
            team_space("Hosted cache",i64(v.usage.cache_bytes),i64(v.usage.cache_limit))
        }
        for m in v.members {
            fmt.printfln("  @%s %s (%s)%s",m.handle,m.name,client.role_text(m.role),m.you?" (you)":"")
        }
        for r in v.repos {
            main:=r.main
            switch r.main_state {
            case .Unpushed: main="not pushed"
            case .Coming: main="pushed (its history is not here yet)"
            case .Here:
            }
            id:=r.id
            fmt.printfln("  repository %s %s (%v, %s), main %s%s",client.hex(id[:4]),r.name,r.visibility,client.role_text(r.role),main,r.linked?", a workspace here":"")
        }
        for i in v.invites {
            id:=i.id
            fmt.printfln("  invite %s %s %s, %d/%d uses, %s",client.hex(id[:4]),client.role_text(i.role),i.label,i.uses,i.max_uses,expiry_text(i.expires))
        }
        for x in v.tokens {
            hash:=x.hash
            fmt.printfln("  token %s %s, %s, %s",client.hex(hash[:4]),x.label!=""?x.label:"(no label)",scopes_text(x.scopes),expiry_text(x.expires))
        }
    case "audit":
        id,oe:=client.team_find(t,positionals[1])
        if oe!=.None {return fail_why(a,"team audit",t)}
        list:=make([dynamic]client.Audit_View,context.temp_allocator)
        if client.audit(t,id,a.limit,&list)!=.None {return fail_why(a,"team audit",t)}
        region,_:=timezone.region_load("local",context.temp_allocator)
        for x in list {fmt.printfln("%s %s%s: %s",client.when_text(x.at,region),x.by,x.repository!=""?fmt.tprintf(" in %s",x.repository):"",x.what)}
    case "repo":
        id,oe:=client.team_find(t,positionals[1])
        if oe!=.None {return fail_why(a,"team repo",t)}
        team,_,_:=remote.machine_team(t,id)
        repo,re:=client.repo_find(t,team.handle,positionals[3])
        if re!=.None || repo.owner!=authority.team_owner(id) {return fail_why(a,"team repo",t,re)}
        if positionals[2]=="protect" {
            path,_:=strings.replace_all(positionals[4],"\\","/",context.temp_allocator)
            path=strings.trim(path,"/")
            members:=make([dynamic]vcs.Key,context.temp_allocator)
            names:=make([dynamic]string,context.temp_allocator)
            for text in positionals[5:] {
                found:=false
                for m in client.repo_directory(t,repo.id).members {
                    if m.user.handle!=strings.trim_prefix(text,"@") {continue}
                    for d in m.user.devices {append(&members,d.key);found=true}
                }
                if !found {return fail_said(a,"team repo",.Missing,fmt.tprintf("unknown member %s",text))}
                append(&names,text)
            }
            least,_:=client.role_of(a.least)
            if client.path_protect(t,repo.id,path,least,members[:],.Remove in a.flags)!=.None {return fail_why(a,"team repo",t)}
            if .Remove in a.flags {
                fmt.printfln("%s of %s is protected no more.",path,repo.name)
                return 0
            }
            if least!=.None {inject_at(&names,0,fmt.tprintf("its %ss and up",a.least))}
            fmt.printfln("In %s, %s changes by %s alone, through every push, until an admin ends it (--remove).",repo.name,path,len(names)>0?strings.join(names[:],", ",context.temp_allocator):"nobody")
            return 0
        }
        if positionals[2]=="obliterate" {
            if a.confirm!=positionals[3] && a.confirm!=repo.name {
                say(a,os.stderr,"kai team repo: --confirm takes the repository's name (%s): what this removes nobody gets back",repo.name)
                return 2
            }
            path,_:=strings.replace_all(positionals[4],"\\","/",context.temp_allocator)
            path=strings.trim(path,"/")
            done,e:=client.obliterate(t,repo.id,path,{a.commit,.Including_Tip in a.flags})
            if e!=.None {return fail_why(a,"team repo",t)}
            if done.tip!={} {fmt.printfln("main went forward to a commit without %s.",path)}
            if done.objects==0 {
                fmt.printfln("%s was removed from %s for good already.",path,repo.name)
                return 0
            }
            fmt.printfln("%d %s of %s left %s for good: the server dropped %s, and each member's machine drops %s at its next pull.",done.objects,done.objects==1?"version":"versions",path,repo.name,done.objects==1?"it":"them",done.objects==1?"it":"them")
            return 0
        }
        if positionals[2]!="remove" {return usage_refuse(a)}
        if remote.machine_repo_delete(t,repo.id)!=.None {return fail_why(a,"team repo",t)}
        fmt.printfln("%s is no repository of the team any more; its workspaces keep their files and history.",positionals[3])
    case "member":
        id,oe:=client.team_find(t,positionals[1])
        if oe!=.None {return fail_why(a,"team member",t)}
        user,e:=client.member_id(t,positionals[2])
        if e!=.None {return fail_why(a,"team member",t,e)}
        if .Remove in a.flags {
            e=remote.machine_team_member_remove(t,id,user)
        } else {
            role,_:=client.role_of(a.role)
            e=remote.machine_team_member_set(t,id,{user,role})
        }
        if e!=.None {return fail_why(a,"team member",t,e)}
        fmt.printfln("Updated membership for %s.",positionals[2])
    }
    return 0
}

// kai team token <team> [new|remove]: what lets a build machine or a tool
// read the team or its cache with no device of its own; alone it lists them.
// A token's secret is said once, when it is made.
@(private)
cmd_token :: proc(t:^remote.Machine,a:^Args) -> int {
    positionals:=a.positionals[1:]
    command:="team token"
    id,oe:=client.team_find(t,positionals[0])
    if oe!=.None {return fail_why(a,command,t)}
    switch len(positionals)>1?positionals[1]:"" {
    case "new":
        scopes,_:=client.scopes_of(strings.split(.Read_Only in a.flags?"read":a.scope!=""?a.scope:TOKEN_SCOPE,",",context.temp_allocator))
        days:=a.days!=0?a.days:TOKEN_DAYS
        server,_:=remote.machine_server(t,id)
        se:remote.Session
        if remote.machine_connect(t,&se)!=.None {return fail_why(a,command,t)}
        defer remote.session_close(&se)
        secret,e:=remote.token_make(&se,id,scopes,a.label,u32(days*24*3600))
        if e!=.None {
            remote.machine_said(t,&se,e)
            return fail_why(a,command,t)
        }
        remote.machine_team_refresh(t,&se,id,server)
        fmt.println(remote.token_text(server,id,secret,remote.TOKEN_MARK))
        fmt.eprintfln("A token of %s for %d days: it is shown this once, so keep it where its user reads it.",scopes_text(scopes),days)
        if .Read in scopes {say(a,os.stderr,"A machine in no team clones with it: kai clone %s <repository> --token <the text above>, and pulls with it in %s.",positionals[0],client.TOKEN_ENV)}
    case "":
        v:client.Team_View
        if client.team_view(t,id,&v)!=.None {return fail_why(a,command,t)}
        for x in v.tokens {
            hash:=x.hash
            fmt.printfln("%s %s, %s, %s",client.hex(hash[:4]),x.label!=""?x.label:"(no label)",scopes_text(x.scopes),expiry_text(x.expires))
        }
        if len(v.tokens)==0 {fmt.println("no tokens")}
    case "remove":
        server,_:=remote.machine_server(t,id)
        hash,he:=client.token_find(t,id,positionals[2])
        if he!=.None {return fail_why(a,command,t)}
        se:remote.Session
        if remote.machine_connect(t,&se)!=.None {return fail_why(a,command,t)}
        defer remote.session_close(&se)
        if e:=remote.token_drop(&se,id,hash);e!=.None {
            remote.machine_said(t,&se,e)
            return fail_why(a,command,t)
        }
        remote.machine_team_refresh(t,&se,id,server)
        fmt.println("The token no longer opens anything.")
    }
    return 0
}

// kai team cache: what the team's cache holds, who writes it and
// forgetting what it was given.
@(private)
cmd_cache :: proc(t:^remote.Machine,a:^Args) -> int {
    command:="team cache"
    id,oe:=client.team_find(t,a.positionals[1])
    if oe!=.None {return fail_why(a,command,t)}
    se:remote.Session
    if remote.machine_connect(t,&se)!=.None {return fail_why(a,command,t)}
    defer remote.session_close(&se)
    e:vcs.Error
    switch a.positionals[2] {
    case "stats":
        stats:remote.Cache_Stats
        if stats,e=remote.cache_stats(&se,id);e==.None {
            fmt.printfln("%d outputs, %s",stats.entries,base.bytes_text(i64(stats.bytes)))
        }
    case "policy":
        policy:=a.positionals[3]=="writers"?authority.Cache_Policy.Writers:.Tokens_Only
        if e=remote.cache_policy(&se,id,policy);e==.None {
            fmt.println(policy==.Writers?"The team's writers and the tokens that say so write its cache.":"Only the tokens that say so write the team's cache.")
        }
    case "purge":
        since:i64
        if a.since>0 {since=time.now()._nsec-i64(a.since)*24*i64(time.Hour)}
        removed:int
        if removed,e=remote.cache_purge(&se,id,since);e==.None {fmt.printfln("%d outputs forgotten.",removed)}
    }
    if e!=.None {
        remote.machine_said(t,&se,e)
        return fail_why(a,command,t)
    }
    return 0
}

@(private)
scopes_text :: proc(scopes:authority.Scopes) -> string {
    return strings.join(client.scopes_words(scopes),",",context.temp_allocator)
}

@(private)
expiry_text :: proc(expires:i64) -> string {
    if expires==0 {return "never expires"}
    left:=time.duration_hours(time.Duration(expires-time.now()._nsec))
    if left<=0 {return "expired"}
    if left<48 {return fmt.tprintf("%.0f hours left",left)}
    return fmt.tprintf("%.0f days left",left/24)
}

// kai team stats: what the last sweep of a team's stores did.
@(private)
cmd_server_stats :: proc(t:^remote.Machine,a:^Args) -> int {
    id,oe:=client.team_find(t,a.positionals[1])
    if oe!=.None {return fail_why(a,"team stats",t)}
    s,e:=client.server_stats(t,id)
    if e!=.None {return fail_why(a,"team stats",t,e)}
    if .Json in a.flags {return print_report(client.server_stats_report(s))}
    if s.at==0 {
        fmt.println("The server swept nothing since it started.")
        return 0
    }
    region,_:=timezone.region_load("local",context.temp_allocator)
    fmt.printfln("Swept %d stores %s, in %.1f s: %s stay, %s freed.",s.stores,client.when_text(i64(s.at),region),f64(s.duration)/f64(time.Second),base.bytes_text(i64(s.live)),base.bytes_text(i64(s.freed)))
    fmt.printfln("%d backups, %d cache outputs and %d build records went; %d packs written again.",s.heads,s.outputs,s.artifacts,s.compacted)
    if why:=client.sweep_reason_text(s);why!="" {fmt.printfln("Something stayed that could have gone: %s%s.",why,s.incomplete>0?fmt.tprintf(" (%d stores)",s.incomplete):"")}
    return 0
}
