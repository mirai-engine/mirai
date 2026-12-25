package cli

import "core:fmt"
import "core:strings"
import "core:time"
import "core:time/timezone"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:kai/remote"
import "mirai:std/base"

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
    switch positionals[0] {
    case "me":
        if len(positionals)==3 {
            if remote.machine_profile_set(t,positionals[1],positionals[2])!=.None {return fail_why("team me",t)}
        }
        if t.name=="" {fmt.println("This machine has no names yet: "+vcs.PROGRAM+" team me <your name> <this machine> gives them.")} else {fmt.printfln("This machine is %s's %s.",t.name,t.device)}
    case "token": return cmd_token(t,a)
    case "cache": return cmd_cache(t,a)
    case "invite":
        team,oe:=client.team_find(t,positionals[1])
        if oe!=.None {return fail_why("team invite",t)}
        if len(positionals)==4 && positionals[2]=="remove" {
            team_fresh(t,team,false)
            server,_:=remote.machine_server(t,team)
            hash,he:=client.pending_find(t,team,positionals[3],false)
            if he!=.None {return fail_why("team invite",t)}
            se:remote.Session
            if remote.machine_connect(t,team,&se)!=.None {return fail_why("team invite",t)}
            defer remote.session_close(&se)
            if e:=remote.invite_drop(&se,team,hash);e!=.None {
                remote.machine_said(t,&se,e)
                return fail_why("team invite",t)
            }
            remote.machine_team_refresh(t,&se,team,server)
            fmt.println("The invite no longer admits anyone.")
            return 0
        }
        role,_:=client.role_of(a.role!=""?a.role:"writer")
        text,e:=remote.machine_invite(t,team,role,a.name)
        if e!=.None {return fail_why("team invite",t)}
        fmt.println(text)
        fmt.eprintfln("One device joins with it, once, within %d hours: "+vcs.PROGRAM+" join <the text above>.",remote.INVITE_SECONDS/3600)
    case "list":
        for id in remote.machine_team_ids(t) {
            v:client.Team_View
            if client.team_view(t,id,&v)!=.None {continue}
            hex:[32]u8
            fmt.printfln("%s %s on %s (%s, %d members, %d repositories)",vcs.team_ref_name(id,&hex)[:8],v.name,v.server,v.role,len(v.members),len(v.repos))
        }
    case "new":
        server:=a.server!=""?a.server:vcs.default_server()
        if server=="" {
            fmt.eprintln(vcs.PROGRAM+" team new: name the team's server with --server host:port#key, as "+vcs.PROGRAM+" serve prints it, or set "+vcs.SERVER_ENV)
            return 2
        }
        if _,_,valid:=vcs.server_parse(server);!valid {
            fmt.eprintfln(vcs.PROGRAM+" team new: %q is no server name: host:port#key, as "+vcs.PROGRAM+" serve prints it",server)
            return 2
        }
        operator:[32]u8
        if a.operator!="" && !vcs.hex_parse(a.operator,operator[:]) {
            fmt.eprintln(vcs.PROGRAM+" team new: --operator takes the 64 hex digits "+vcs.PROGRAM+" serve prints after operator:")
            return 2
        }
        id,e:=remote.machine_team_create(t,server,positionals[1],operator)
        if e!=.None {return fail_why("team new",t)}
        hex:[32]u8
        fmt.printfln("Team %s (%s) on %s: "+vcs.PROGRAM+" publish --team %s shares a project with it, "+vcs.PROGRAM+" team invite %s brings in a device.",positionals[1],vcs.team_ref_name(id,&hex)[:8],remote.server_host(server),positionals[1],positionals[1])
    case "show":
        id,oe:=client.team_find(t,positionals[1])
        if oe!=.None {return fail_why("team show",t)}
        team_fresh(t,id,true)
        v:client.Team_View
        if client.team_view(t,id,&v)!=.None {return fail_why("team show",t)}
        fmt.printfln("%s on %s; you are %s",v.name,v.server,v.role!=""?v.role:"no member")
        if v.usage.repo_limit>0 {
            team_space("Storage",i64(v.usage.repo_bytes),i64(v.usage.repo_limit))
            team_space("Hosted cache",i64(v.usage.cache_bytes),i64(v.usage.cache_limit))
        }
        for m in v.members {
            key:=m.key
            fmt.printfln("  %s %s@%s %s%s",client.hex(key[:4]),m.name,m.device,client.role_text(m.role),m.you?", this machine":"")
        }
        for r in v.repos {
            main:=r.main
            switch r.main_state {
            case .Unpublished: main="not published"
            case .Coming: main="published (its history is not here yet)"
            case .Here:
            }
            id:=r.id
            least:=r.least!=.None?fmt.tprintf(" from %s",client.role_text(r.least)):""
            fmt.printfln("  repository %s %s (%s%s; you are %s), main %s%s",client.hex(id[:4]),r.name,client.access_text(r.access),least,client.role_text(r.role),main,r.linked?", a workspace here":"")
            for m in r.roles {fmt.printfln("    %s@%s %s",m.name,m.device,client.role_text(m.role))}
        }
        for i in v.invites {
            hash:=i.hash
            fmt.printfln("  invite %s %s for %s, %s",client.hex(hash[:4]),client.role_text(i.role),i.name!=""?i.name:"anyone",expiry_text(i.expires))
        }
        for x in v.tokens {
            hash:=x.hash
            fmt.printfln("  token %s %s, %s, %s",client.hex(hash[:4]),x.label!=""?x.label:"(no label)",scopes_text(x.scopes),expiry_text(x.expires))
        }
    case "audit":
        id,oe:=client.team_find(t,positionals[1])
        if oe!=.None {return fail_why("team audit",t)}
        team_fresh(t,id,false)
        list:=make([dynamic]client.Audit_View,context.temp_allocator)
        if client.audit(t,id,a.limit,&list)!=.None {return fail_why("team audit",t)}
        region,_:=timezone.region_load("local",context.temp_allocator)
        for x in list {fmt.printfln("%s %s%s: %s",client.when_text(x.at,region),x.by,x.repository!=""?fmt.tprintf(" in %s",x.repository):"",x.what)}
    case "repo":
        id,oe:=client.team_find(t,positionals[1])
        if oe!=.None {return fail_why("team repo",t)}
        if positionals[2]=="add" {
            root:=client.path_absolute(a.folder)
            p:=new(client.Project,context.temp_allocator)
            if e:=client.project_open(p,root,t.store,a.host);e!=.None {
                fmt.eprintfln(vcs.PROGRAM+" team repo: %s",client.open_why(root,e))
                return 1
            }
            defer client.project_close(p)
            access,_:=client.access_of(positionals[3])
            if _,e:=client.project_join(p,t,id,access);e!=.None {return fail_why("team repo",t)}
            fmt.printfln("%s is a repository of the team (%s): "+vcs.PROGRAM+" publish moves main for it.",client.project_title(root,a.host),positionals[3])
            return 0
        }
        team_fresh(t,id,false)
        repo,re:=client.repo_find(t,id,positionals[3])
        if re==.None && positionals[2]=="access" {
            change:=client.Access_Change{force=.Force in a.flags}
            if access,word:=client.access_of(positionals[4]);word {
                change.access=access
                if least,given:=client.role_of(a.least);given {change.least=least}
                if client.repo_access_set(t,id,repo.id,change)!=.None {return fail_why("team repo",t)}
                from:=a.least!="" && a.least!="none"?fmt.tprintf(", from its %ss up",a.least):""
                fmt.printfln("%s is for %s%s.",repo.name,access==.Listed?"the members it lists":access==.Public?"the team, and anyone reads it":"the team",from)
                return 0
            }
            m,me:=client.member_find(t,id,positionals[4])
            if me!=.None {return fail_why("team repo",t)}
            change.member=m.key
            if role,given:=client.role_of(a.role);given {change.role=role}
            if client.repo_access_set(t,id,repo.id,change)!=.None {return fail_why("team repo",t)}
            if .Remove in a.flags {
                fmt.printfln("%s@%s is in %s what the team makes it.",m.name,m.device,repo.name)
            } else {
                fmt.printfln("%s@%s is %s in %s.",m.name,m.device,a.role,repo.name)
            }
            return 0
        }
        if re==.None && positionals[2]=="protect" {
            path,_:=strings.replace_all(positionals[4],"\\","/",context.temp_allocator)
            path=strings.trim(path,"/")
            members:=make([dynamic]vcs.Key,context.temp_allocator)
            names:=make([dynamic]string,context.temp_allocator)
            for text in positionals[5:] {
                m,me:=client.member_find(t,id,text)
                if me!=.None {return fail_why("team repo",t)}
                append(&members,m.key)
                append(&names,fmt.tprintf("%s@%s",m.name,m.device))
            }
            least,_:=client.role_of(a.least)
            if client.path_protect(t,id,repo.id,path,least,members[:],.Remove in a.flags)!=.None {return fail_why("team repo",t)}
            if .Remove in a.flags {
                fmt.printfln("%s of %s is protected no more.",path,repo.name)
                return 0
            }
            if least!=.None {inject_at(&names,0,fmt.tprintf("its %ss and up",a.least))}
            fmt.printfln("In %s, %s changes by %s alone, through every publish, until an admin ends it (--remove).",repo.name,path,len(names)>0?strings.join(names[:],", ",context.temp_allocator):"nobody")
            return 0
        }
        if re==.None && positionals[2]=="obliterate" {
            if a.confirm!=positionals[3] && a.confirm!=repo.name {
                fmt.eprintfln(vcs.PROGRAM+" team repo: --confirm takes the repository's name (%s): what this removes nobody gets back",repo.name)
                return 2
            }
            path,_:=strings.replace_all(positionals[4],"\\","/",context.temp_allocator)
            path=strings.trim(path,"/")
            done,e:=client.obliterate(t,id,repo.id,path,{a.commit,.Including_Tip in a.flags})
            if e!=.None {return fail_why("team repo",t)}
            if done.tip!={} {fmt.printfln("main went forward to a commit without %s.",path)}
            if done.objects==0 {
                fmt.printfln("%s was removed from %s for good already.",path,repo.name)
                return 0
            }
            fmt.printfln("%d %s of %s left %s for good: the server dropped %s, and each member's machine drops %s at its next pull.",done.objects,done.objects==1?"version":"versions",path,repo.name,done.objects==1?"it":"them",done.objects==1?"it":"them")
            return 0
        }
        if re!=.None || remote.machine_repo_remove(t,id,repo.id)!=.None {return fail_why("team repo",t)}
        fmt.printfln("%s is no repository of the team any more; its workspaces keep their files and history.",positionals[3])
    case "member":
        id,oe:=client.team_find(t,positionals[1])
        if oe!=.None {return fail_why("team member",t)}
        team_fresh(t,id,false)
        m,me:=client.member_find(t,id,positionals[2])
        if me!=.None {return fail_why("team member",t)}
        if .Remove in a.flags {
            if remote.machine_member_remove(t,id,m.key)!=.None {return fail_why("team member",t)}
            fmt.printfln("%s@%s is no member of the team any more.",m.name,m.device)
            return 0
        }
        m.role,_=client.role_of(a.role)
        if remote.machine_member_set(t,id,m)!=.None {return fail_why("team member",t)}
        fmt.printfln("%s@%s is %s of the team.",m.name,m.device,client.role_text(m.role))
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
    if oe!=.None {return fail_why(command,t)}
    switch len(positionals)>1?positionals[1]:"" {
    case "new":
        scopes,_:=client.scopes_of(strings.split(.Read_Only in a.flags?"read":a.scope!=""?a.scope:TOKEN_SCOPE,",",context.temp_allocator))
        days:=a.days!=0?a.days:TOKEN_DAYS
        server,_:=remote.machine_server(t,id)
        se:remote.Session
        if remote.machine_connect(t,id,&se)!=.None {return fail_why(command,t)}
        defer remote.session_close(&se)
        secret,e:=remote.token_make(&se,id,scopes,a.label,u32(days*24*3600))
        if e!=.None {
            remote.machine_said(t,&se,e)
            return fail_why(command,t)
        }
        remote.machine_team_refresh(t,&se,id,server)
        fmt.println(remote.invite_text(server,id,secret,remote.TOKEN_MARK))
        fmt.eprintfln("A token of %s for %d days: it is shown this once, so keep it where its user reads it.",scopes_text(scopes),days)
        if .Read in scopes {fmt.eprintfln("A machine in no team clones with it: "+vcs.PROGRAM+" clone %s <repository> --token <the text above>, and pulls with it in %s.",positionals[0],client.TOKEN_ENV)}
    case "":
        team_fresh(t,id,false)
        v:client.Team_View
        if client.team_view(t,id,&v)!=.None {return fail_why(command,t)}
        for x in v.tokens {
            hash:=x.hash
            fmt.printfln("%s %s, %s, %s",client.hex(hash[:4]),x.label!=""?x.label:"(no label)",scopes_text(x.scopes),expiry_text(x.expires))
        }
        if len(v.tokens)==0 {fmt.println("no tokens")}
    case "remove":
        team_fresh(t,id,false)
        server,_:=remote.machine_server(t,id)
        hash,he:=client.pending_find(t,id,positionals[2],true)
        if he!=.None {return fail_why(command,t)}
        se:remote.Session
        if remote.machine_connect(t,id,&se)!=.None {return fail_why(command,t)}
        defer remote.session_close(&se)
        if e:=remote.token_drop(&se,id,hash);e!=.None {
            remote.machine_said(t,&se,e)
            return fail_why(command,t)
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
    if oe!=.None {return fail_why(command,t)}
    se:remote.Session
    if remote.machine_connect(t,id,&se)!=.None {return fail_why(command,t)}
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
        return fail_why(command,t)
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

// kai server-stats: what the last sweep of a team's stores did.
@(private)
cmd_server_stats :: proc(t:^remote.Machine,a:^Args) -> int {
    id,oe:=client.team_find(t,a.positionals[0])
    if oe!=.None {return fail_why("server-stats",t)}
    s,e:=client.server_stats(t,id)
    if e!=.None {return fail_why("server-stats",t,e)}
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
