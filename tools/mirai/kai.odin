package main

import "core:bufio"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:project"
import "mirai:store"

KAI_USAGE :: "kai init|status|snapshot|log [-n N]|diff [change]|undo|conflicts | kai prune | kai commit [-m text] [path...] | kai new <change...> [-m text] | kai describe [change] -m text | kai split [-r change] [-m text] <path...> | kai restore <change> | kai bookmarks [move <name> <change>] | kai publish [bookmark] [-m text] | kai update | kai sandbox start|reset|stop | kai workspace add|remove <folder> [--project P] [--store S]"
KAI_TEAM_USAGE :: "kai profile <name> <device> | kai org list | kai org new <name> | kai org show <org> | kai org add public|org [--org O] | kai org role <org> <member> reader|writer|admin|node | kai org remove <org> <member> | kai invite <org> [--role R] [--mine] [--at host:port] | kai join <invite> | kai pull <org> <repository> <folder> | kai agent [--port N] [--public host:port] | kai peers | kai web-login <server host:port> <name> | kai serve [options] [--store S]"

// What the verbs of mirai kai take, besides --store and their positionals.
@(private="file")
Kai_Args :: struct {
    folder,message,change,port,org,role,at,public:string,
    limit:int,
    mine:bool,
    positionals:[dynamic]string,
}

// The options each verb takes.
@(private="file")
KAI_OPTIONS :: [?][2]string{
    {"init","--project"},{"status","--project"},{"snapshot","--project"},{"log","--project -n"},{"diff","--project"},
    {"undo","--project"},{"conflicts","--project"},{"commit","--project -m"},{"new","--project -m"},{"describe","--project -m"},
    {"split","--project -r -m"},{"restore","--project"},{"bookmarks","--project"},{"publish","--project -m"},
    {"prune",""},{"profile",""},{"org","--project --org"},{"invite","--role --mine --at"},{"join",""},
    {"pull",""},{"agent","--port --public"},{"web-login",""},{"peers",""},
    {"update","--project"},{"sandbox","--project"},{"workspace","--project"},
}

@(private="file")
kai_args :: proc(verb:string,args:[]string,a:^Kai_Args) -> int {
    a^={folder=".",limit=20,role="writer"}
    a.positionals=make([dynamic]string,context.temp_allocator)
    allowed:=""
    known:=false
    for o in KAI_OPTIONS {
        if o[0]==verb {allowed,known=o[1],true}
    }
    command:=strings.concatenate({"kai ",verb},context.temp_allocator)
    if !known {
        fmt.eprintfln("Usage: mirai %s\n       mirai %s",KAI_USAGE,KAI_TEAM_USAGE)
        return 2
    }
    for i:=0;i<len(args);i+=1 {
        arg:=args[i]
        if positional(arg) {
            append(&a.positionals,arg)
            continue
        }
        name:=arg
        if cut:=strings.index_byte(arg,'=');cut>0 {name=arg[:cut]}
        takes:=false
        for word in strings.fields(allowed,context.temp_allocator) {takes||=word==name}
        if !takes {return argument_unknown(command,arg)}
        if name=="--mine" {
            a.mine=true
            continue
        }
        value,_,ok:=option_value(args,&i,name)
        if !ok || value=="" {
            fmt.eprintfln("mirai %s: %s needs a value",command,name)
            return 2
        }
        switch name {
        case "--project": a.folder=value
        case "-m": a.message=value
        case "-r": a.change=value
        case "-n":
            parsed:bool
            if a.limit,parsed=strconv.parse_int(value);!parsed || a.limit<1 {
                fmt.eprintfln("mirai %s: -n takes a number from 1",command)
                return 2
            }
        case "--port": a.port=value
        case "--org": a.org=value
        case "--role": a.role=value
        case "--at": a.at=value
        case "--public": a.public=value
        }
    }
    return 0
}

// The counts of positionals each verb and sub-verb takes, checked before
// anything is opened: 2 and the usage when they do not fit.
@(private="file")
kai_refuse :: proc(verb:string,a:^Kai_Args) -> int {
    n:=len(a.positionals)
    sub:=n>0?a.positionals[0]:""
    fits:bool
    switch verb {
    case "status","snapshot","log","undo","conflicts","prune","agent","peers","update": fits=n==0
    case "sandbox": fits=n==1 && (sub=="start" || sub=="reset" || sub=="stop")
    case "workspace": fits=n==2 && (sub=="add" || sub=="remove")
    case "init","diff","describe","publish": fits=n<=1
    case "restore","join","invite": fits=n==1
    case "new": fits=n>=1
    case "profile","web-login": fits=n==2
    case "pull": fits=n==3
    case "bookmarks": fits=n==0 || (sub=="move" && n==3)
    case "org":
        switch sub {
        case "list": fits=n==1
        case "new","show": fits=n==2
        case "add": fits=n==2 && (a.positionals[1]=="public" || a.positionals[1]=="org")
        case "remove": fits=n==3
        case "role":
            _,known:=ka.role_of(n==4?a.positionals[3]:"")
            fits=n==4 && known
        }
    case: fits=true
    }
    if verb=="invite" {
        _,known:=ka.role_of(a.role)
        fits&&=known
    }
    if !fits {
        fmt.eprintfln("Usage: mirai %s\n       mirai %s",KAI_USAGE,KAI_TEAM_USAGE)
        return 2
    }
    return 0
}

@(private="file")
kai_usage :: proc() -> int {
    command_usage("kai",os.stderr)
    return 2
}

// mirai kai: the version control of a project with no editor, through
// cook/kai as the editor does, and the orgs it shares it with. A change is
// named by @ (the working copy), @- (its parent), a bookmark, a shared
// bookmark or a prefix of its id.
cmd_kai :: proc(_:string,args:[]string) -> int {
    if len(args)==0 {return kai_usage()}
    verb:=args[0]
    store_root,rest,store_ok:=store_take(args[1:])
    if !store_ok {fmt.eprintln("mirai kai: --store needs the folder of a store");return 2}
    if verb=="serve" {return kai_node(store_root,rest)}
    a:Kai_Args
    if code:=kai_args(verb,rest,&a);code!=0 {return code}
    if code:=kai_refuse(verb,&a);code!=0 {return code}
    if store_root=="" {store_root=store.default_root(context.temp_allocator)}
    s,store_error:=store.open(store_root)
    if store_error!=.None {fmt.eprintfln("mirai kai: the store at %s does not open (%v): give another with --store",store_root,store_error);return 1}
    defer store.close(&s)
    t:vcs.Team
    if e:=vcs.team_open(&t,&s);e!=.None {return kai_why(verb,&t)}
    defer vcs.team_close(&t)
    switch verb {
    case "prune": return kai_prune(&s)
    case "profile","org","invite","join","pull","agent","web-login","peers": return kai_team(verb,&t,&a)
    case "sandbox","workspace": return kai_sandbox(verb,&s,&a)
    }
    root:=project.path_absolute(a.folder,context.temp_allocator)
    if !project_folder(root) && !ka.project_exists(root) {
        fmt.eprintfln("mirai kai: %s has no %s: give the folder of a project with --project",root,project.PROJECT_FILE)
        return 2
    }
    p:=new(ka.Project,context.temp_allocator)
    if verb=="init" {
        if ka.project_exists(root) {fmt.eprintfln("mirai kai init: %s is a workspace already",root);return 1}
        if e:=ka.project_create(p,root,&s);e!=.None {return kai_failed("init",e)}
        defer ka.project_close(p)
        fmt.printfln("%s is a Kai workspace: its files are change %s.",root,ka.change_text(working_change(p).id))
        return 0
    }
    if e:=ka.project_open(p,root,&s);e!=.None {
        if e==.Missing {fmt.eprintfln("mirai kai %s: %s is no Kai workspace: mirai kai init makes it one",verb,root);return 1}
        return kai_failed(verb,e)
    }
    defer ka.project_close(p)
    w:=&p.workspace
    find :: proc(p:^ka.Project,t:^vcs.Team,verb,text:string) -> (revision:vcs.Revision,ok:bool) {
        e:vcs.Error
        if revision,e=ka.revision_resolve(p,t,text);e!=.None {
            fmt.eprintfln("mirai kai %s: %q names no single change: @, @-, a bookmark or a prefix of at least %d digits of a change id",verb,text,ka.CHANGE_TEXT_MIN)
            return
        }
        return revision,true
    }
    positionals:=a.positionals[:]
    switch verb {
    case "status":
        st,e:=vcs.workspace_status(w,context.temp_allocator)
        if e!=.None {return kai_failed(verb,e)}
        c:=working_change(p)
        fmt.printfln("Working copy %s %s",ka.change_text(c.id),description_line(c.description))
        for d in st.changes {fmt.printfln("  %c %s",vcs.diff_mark(d),d.path)}
        if len(st.changes)==0 {fmt.println("  no changes")}
        if st.conflicts>0 {fmt.printfln("%d files in conflict: mirai kai conflicts lists them",st.conflicts)}
    case "snapshot":
        report,e:=ka.snapshot(w)
        if e!=.None {return kai_failed(verb,e)}
        fmt.printfln("%d files, %d read again.",report.files,report.hashed)
    case "new":
        parents:=make([dynamic]vcs.Revision,context.temp_allocator)
        for text in positionals {
            r,ok:=find(p,&t,verb,text)
            if !ok {return 1}
            append(&parents,r)
        }
        revision,e:=ka.new_change(w,parents[:],a.message,nil)
        if e!=.None {return kai_failed(verb,e)}
        c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
        fmt.printfln("Working copy %s, a new change.",ka.change_text(c.id))
    case "commit":
        revision,shared,e:=ka.commit(p,&t,nil,a.message,positionals,nil)
        if e!=.None {return kai_why(verb,&t)}
        c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
        fmt.println(ka.commit_text(ka.change_text(c.id),shared))
    case "split":
        if len(positionals)==0 {fmt.eprintln("mirai kai split: name the files or folders the first change takes");return 2}
        return kai_split(w,a.change,a.message,positionals)
    case "describe":
        if a.message=="" {fmt.eprintln("mirai kai describe: -m gives the description");return 2}
        if _,e:=ka.snapshot(w);e!=.None {return kai_failed(verb,e)}
        target:=vcs.repo_working(&w.repo)
        if len(positionals)==1 {
            ok:bool
            if target,ok=find(p,&t,verb,positionals[0]);!ok {return 1}
        }
        if _,e:=vcs.change_describe(&w.repo,target,a.message);e!=.None {return kai_failed(verb,e)}
    case "log":
        if _,e:=ka.snapshot(w);e!=.None {return kai_failed(verb,e)}
        rows:=make([dynamic]ka.Log_Row,context.temp_allocator)
        if e:=ka.log(w,a.limit,&rows);e!=.None {return kai_failed(verb,e)}
        for row in rows {
            y,mo,d:=time.date(time.unix(0,row.change.written))
            h,mi,_:=time.clock(time.unix(0,row.change.written))
            fmt.printf("%s %s %04d-%02d-%02d %02d:%02d",row.working?"@":"o",ka.change_text(row.change.id),y,int(mo),d,h,mi)
            for b in row.bookmarks {fmt.printf(" [%s]",b)}
            if row.conflicts>0 {fmt.printf(" (%d in conflict)",row.conflicts)}
            if len(row.change.coauthors)>0 {fmt.printf(" +%d authors",len(row.change.coauthors))}
            fmt.printfln(" %s",description_line(row.change.description))
        }
    case "diff":
        if _,e:=ka.snapshot(w);e!=.None {return kai_failed(verb,e)}
        target:=vcs.repo_working(&w.repo)
        if len(positionals)==1 {
            ok:bool
            if target,ok=find(p,&t,verb,positionals[0]);!ok {return 1}
        }
        diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
        if e:=ka.diff(w,target,&diffs);e!=.None {return kai_failed(verb,e)}
        for d in diffs {fmt.printfln("%c %s",vcs.diff_mark(d),d.path)}
    case "undo":
        undone,e:=ka.undo(w,nil)
        if e!=.None {return kai_failed(verb,e)}
        fmt.printfln("Undid: %s.",undone.description)
    case "restore":
        from,ok:=find(p,&t,verb,positionals[0])
        if !ok {return 1}
        if e:=ka.restore(w,from,nil);e!=.None {return kai_failed(verb,e)}
    case "conflicts":
        if _,e:=ka.snapshot(w);e!=.None {return kai_failed(verb,e)}
        for m in w.state.conflicts {fmt.println(m.path)}
        if len(w.state.conflicts)==0 {fmt.println("no conflicts")}
    case "bookmarks":
        if len(positionals)==3 {
            target,ok:=find(p,&t,verb,positionals[2])
            if !ok {return 1}
            published,e:=ka.publish_move(p,&t,nil,positionals[1],target)
            if e!=.None {return kai_why("bookmarks move",&t)}
            c,_:=vcs.change_get(w.repo.s,target,context.temp_allocator)
            fmt.println(ka.publish_text(ka.change_text(c.id),positionals[1],published))
            return 0
        }
        for &b in w.repo.view.bookmarks {
            if value,resolved:=vcs.terms_resolved(&b.terms);resolved {
                c,_:=vcs.change_get(w.repo.s,value,context.temp_allocator)
                fmt.printfln("%s %s",b.name,ka.change_text(c.id))
            } else {
                fmt.printfln("%s (in conflict: %d sides)",b.name,len(b.terms.adds))
            }
        }
        list:=make([dynamic]ka.Shared_Bookmark,context.temp_allocator)
        if ka.bookmarks_shared(p,&t,&list)!=.None {return 0}
        for b in list {
            id:="(not all here yet)"
            if c,e:=vcs.change_get(w.repo.s,b.target,context.temp_allocator);e==.None && b.here {id=ka.change_text(c.id)}
            fmt.printfln("%s %s (%s)",b.name,id,b.by=={}?"shared":"commit")
        }
    case "publish":
        name:=len(positionals)==1?positionals[0]:ka.BOOKMARK_DEFAULT
        l,le:=ka.project_of(p,&t)
        if le!=.None {return kai_why(verb,&t)}
        agent:vcs.Agent
        if vcs.agent_start(&agent,&t,{port=-1})!=.None {return kai_why(verb,&t)}
        defer vcs.agent_stop(&agent)
        progress:=progress_start(&agent,.Upload)
        revision,ddc,published,e:=ka.publish(p,&t,name,a.message,nil,&agent)
        progress_stop(progress)
        if e!=.None {return kai_why(verb,&t)}
        c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
        fmt.println(ka.publish_text(ka.change_text(c.id),name,published))
        if missing:=ka.ddc_missing_text(ddc);missing!="" {fmt.eprintfln("mirai kai publish: warning: %s",missing)}
        ka.publish_settle(&t,&agent,l.org,published)
    case "update":
        // An agent of this call pulls main while it is not all here.
        agent:vcs.Agent
        if vcs.agent_start(&agent,&t,{port=-1})!=.None {return kai_why(verb,&t)}
        defer vcs.agent_stop(&agent)
        if l,le:=ka.project_of(p,&t);le==.None {vcs.agent_refs_settle(&agent,l.org,l.repo,ka.PEERS_WAIT)}
        started:=time.tick_now()
        result:ka.Update_Result
        for {
            e:vcs.Error
            if result,e=ka.update_from_main(p,&t,nil);e==.None {break}
            list:=make([dynamic]ka.Shared_Bookmark,context.temp_allocator)
            ka.bookmarks_shared(p,&t,&list)
            coming:=false
            for b in list {coming||=b.name==ka.BOOKMARK_DEFAULT && b.by=={} && !b.here}
            if !coming || time.tick_since(started)>10*time.Minute {return kai_why(verb,&t)}
            time.sleep(200*time.Millisecond)
        }
        c,_:=vcs.change_get(w.repo.s,result.revision,context.temp_allocator)
        switch {
        case result.up_to_date: fmt.printfln("The working copy holds %s already.",ka.BOOKMARK_DEFAULT)
        case result.conflicts>0: fmt.printfln("Working copy %s takes %s; %d files are in conflict: mirai kai conflicts lists them, and the next edit of each resolves it.",ka.change_text(c.id),ka.BOOKMARK_DEFAULT,result.conflicts)
        case: fmt.printfln("Working copy %s takes %s.",ka.change_text(c.id),ka.BOOKMARK_DEFAULT)
        }
    }
    return 0
}

// mirai kai sandbox start|reset|stop and workspace add|remove: a project's
// working copy taken back in place, and sibling workspaces of its repository.
@(private="file")
kai_sandbox :: proc(verb:string,s:^store.Store,a:^Kai_Args) -> int {
    root:=project.path_absolute(a.folder,context.temp_allocator)
    sub:=a.positionals[0]
    command:=fmt.tprintf("kai %s %s",verb,sub)
    why:string
    if verb=="workspace" {
        folder:=project.path_absolute(a.positionals[1],context.temp_allocator)
        if sub=="remove" {
            kept,e:=ka.project_workspace_remove(folder,s,&why)
            if e!=.None {return kai_said(command,e,why)}
            if kept=={} {
                fmt.printfln("%s is no workspace any more; it had no edit. Its files stay: delete the folder when done.",folder)
            } else {
                c,_:=vcs.change_get(s,kept,context.temp_allocator)
                fmt.printfln("%s is no workspace any more; its edits stay in change %s. Its files stay: delete the folder when done.",folder,ka.change_text(c.id))
            }
            return 0
        }
        p:=new(ka.Project,context.temp_allocator)
        if e:=ka.project_workspace_add(p,folder,s,root,&why);e!=.None {return kai_said(command,e,why)}
        defer ka.project_close(p)
        c,_:=vcs.change_get(s,vcs.repo_working(&p.workspace.repo),context.temp_allocator)
        fmt.printfln("%s is another workspace of %s's repository, on change %s: its files were cloned where the file system clones. mirai kai workspace remove %s takes it out.",folder,root,ka.change_text(c.id),folder)
        return 0
    }
    switch sub {
    case "start":
        if e:=ka.sandbox_enter(root,s,&why);e!=.None {return kai_said(command,e,why)}
        fmt.printfln("%s is in a sandbox: mirai kai sandbox reset takes it back to now, stop does and ends it.",root)
    case "reset","stop":
        changed,e:=ka.sandbox_leave(root,s,sub=="reset",&why)
        if e!=.None {return kai_said(command,e,why)}
        fmt.printfln("%s is back where its sandbox began: %d files written again%s.",root,len(changed),sub=="reset"?"; the sandbox goes on":"")
    }
    return 0
}

@(private="file")
kai_said :: proc(command:string,e:vcs.Error,why:string) -> int {
    fmt.eprintfln("mirai %s: %s",command,why!=""?why:vcs.error_text(e))
    return 1
}

// Prints what an agent moves in direction to stderr every PROGRESS_EVERY,
// while a call it does not see into runs.
PROGRESS_EVERY :: 2*time.Second

@(private="file")
Progress :: struct {
    agent:^vcs.Agent,
    direction:vcs.Transfer_Direction,
    done:bool, // atomic
    thread:^thread.Thread,
}

@(private="file")
progress_start :: proc(agent:^vcs.Agent,direction:vcs.Transfer_Direction) -> ^Progress {
    x,e:=new(Progress)
    if e!=nil {return nil}
    x.agent,x.direction=agent,direction
    x.thread=thread.create_and_start_with_poly_data(x,proc(x:^Progress) {
        defer vcs.thread_end()
        printed:i64
        for waited:=time.Duration(0);!sync.atomic_load(&x.done);waited+=50*time.Millisecond {
            time.sleep(50*time.Millisecond)
            if waited<PROGRESS_EVERY {continue}
            waited=0
            list:=make([dynamic]vcs.Transfer,context.temp_allocator)
            vcs.agent_transfers(x.agent,&list,context.temp_allocator)
            bytes,chunks,rate:=i64(0),0,0.0
            for t in list {
                if t.direction!=x.direction || t.kind==.Sync {continue}
                bytes,chunks,rate=bytes+t.bytes,chunks+t.chunks,rate+t.bytes_per_second
            }
            if bytes!=printed {
                printed=bytes
                fmt.eprintfln("%s %.1f MB, %d objects, %.1f MB/s",x.direction==.Upload?"uploaded":"pulled",f64(bytes)/f64(1<<20),chunks,rate/f64(1<<20))
            }
            free_all(context.temp_allocator)
        }
    })
    return x
}

@(private="file")
progress_stop :: proc(x:^Progress) {
    if x==nil {return}
    sync.atomic_store(&x.done,true)
    if x.thread!=nil {
        thread.join(x.thread)
        thread.destroy(x.thread)
    }
    free(x)
}

// mirai kai profile, org, invite, join, pull, agent and web-login: the orgs
// of this machine and its agent, through the kai package as the editor does.
@(private="file")
kai_team :: proc(verb:string,t:^vcs.Team,a:^Kai_Args) -> int {
    positionals:=a.positionals[:]
    switch verb {
    case "profile":
        if vcs.team_profile_set(t,positionals[0],positionals[1])!=.None {return kai_why(verb,t)}
        fmt.printfln("This machine is %s's %s.",positionals[0],positionals[1])
    case "org":
        return kai_org(t,a)
    case "invite":
        org,ok:=org_find(t,positionals[0])
        if !ok {return 1}
        role,_:=ka.role_of(a.role)
        addresses:=make([dynamic]string,context.temp_allocator)
        if a.at!="" {
            append(&addresses,a.at)
        } else {
            agent:vcs.Agent
            if vcs.agent_start(&agent,t,{port=0})==.None {
                // The addresses the editor's or mirai kai agent's listener takes, on the usual port.
                for x in vcs.agent_addresses(&agent,context.temp_allocator) {
                    host,_,_:=strings.partition(x,":")
                    append(&addresses,fmt.tprintf("%s:%d",host,vcs.KAI_PORT))
                }
                vcs.agent_stop(&agent)
            }
        }
        name:=a.mine?t.name:""
        text:string
        via_server:=false
        e:vcs.Error
        if a.at=="" {
            agent:vcs.Agent
            if vcs.agent_start(&agent,t,{port=-1})==.None {
                defer vcs.agent_stop(&agent)
                text,via_server,e=vcs.agent_invite(&agent,org,role,name,addresses[:],context.temp_allocator,&t.why)
                if e!=.None {return kai_why(verb,t)}
            } else {
                text,e=vcs.team_invite(t,org,role,name,addresses[:],context.temp_allocator)
                if e!=.None {return kai_why(verb,t)}
            }
        } else {
            text,e=vcs.team_invite(t,org,role,name,addresses[:],context.temp_allocator)
            if e!=.None {return kai_why(verb,t)}
        }
        fmt.println(text)
        if via_server {
            fmt.eprintfln("One device joins with it, within %d hours, through the org's server even while this machine is off.",vcs.INVITE_HOURS)
        } else {
            fmt.eprintfln("One device joins with it, within %d hours, while this machine's agent runs (the editor, or mirai kai agent), at %s. A machine outside this LAN needs a host:port the router forwards: --at.",vcs.INVITE_HOURS,strings.join(addresses[:],", ",context.temp_allocator))
        }
    case "join":
        agent:vcs.Agent
        if vcs.agent_start(&agent,t,{port=-1})!=.None {return kai_why(verb,t)}
        defer vcs.agent_stop(&agent)
        org,e:=vcs.agent_join(&agent,positionals[0],&t.why)
        if e!=.None {return kai_why(verb,t)}
        o,_,_:=vcs.team_org(t,org)
        fmt.printfln("This machine is in org %s: mirai kai pull takes a repository of it.",o.name)
    case "pull":
        return kai_pull(t,positionals[0],positionals[1],positionals[2])
    case "agent":
        port:=0
        if a.port!="" {port,_=strconv.parse_int(a.port)}
        agent:vcs.Agent
        if vcs.agent_start(&agent,t,{port=port,beacon=true,public=a.public,portmap=a.public=="",control=true})!=.None {return kai_why(verb,t)}
        defer vcs.agent_stop(&agent)
        fmt.printfln("Kai agent on TCP %d (%s); it runs until this process ends.",vcs.agent_port(&agent),strings.join(vcs.agent_addresses(&agent,context.temp_allocator),", ",context.temp_allocator))
        for {
            time.sleep(time.Second)
            free_all(context.temp_allocator)
            events:=make([dynamic]string,context.temp_allocator)
            vcs.agent_events(&agent,&events,context.temp_allocator)
            for e in events {fmt.println(e)}
        }
    case "peers":
        return kai_peers(t)
    case "web-login":
        password,found:=os.lookup_env("KAI_PASSWORD",context.temp_allocator)
        if !found {
            fmt.print("Password: ")
            r:bufio.Reader
            bufio.reader_init(&r,os.to_stream(os.stdin),allocator=context.temp_allocator)
            line,_:=bufio.reader_read_string(&r,'\n',context.temp_allocator)
            password=strings.trim_right(line,"\r\n")
        }
        agent:vcs.Agent
        if vcs.agent_start(&agent,t,{port=-1})!=.None {return kai_why(verb,t)}
        defer vcs.agent_stop(&agent)
        if vcs.agent_web_login(&agent,positionals[0],positionals[1],password,&t.why)!=.None {return kai_why(verb,t)}
        fmt.printfln("%s signs in on the server's web view, seeing what this machine's role in each org lets it see.",positionals[1])
    }
    return 0
}

@(private="file")
kai_org :: proc(t:^vcs.Team,a:^Kai_Args) -> int {
    positionals:=a.positionals[:]
    switch positionals[0] {
    case "list":
        for id in vcs.team_org_ids(t) {
            v:ka.Org_View
            if ka.org_view(t,id,&v)!=.None {continue}
            hex:[32]u8
            fmt.printfln("%s %s (%s, %d members, %d repositories)",vcs.org_ref_name(id,&hex)[:8],v.name,v.role,len(v.members),len(v.repos))
        }
    case "new":
        id,e:=vcs.team_org_create(t,positionals[1])
        if e!=.None {return kai_why("org new",t)}
        hex:[32]u8
        fmt.printfln("Org %s (%s): mirai kai org add public|org shares a project with it.",positionals[1],vcs.org_ref_name(id,&hex)[:8])
    case "show":
        id,ok:=org_find(t,positionals[1])
        if !ok {return 1}
        v:ka.Org_View
        if ka.org_view(t,id,&v)!=.None {return kai_why("org show",t)}
        fmt.printfln("%s, version %d; you are %s",v.name,v.version,v.role)
        for m in v.members {
            key:=m.key
            fmt.printfln("  %s %s (%s) %s%s",ka.hex(key[:4]),m.name,m.device,ka.role_text(m.role),m.you?", this machine":"")
        }
        for r in v.repos {
            main:=r.main
            switch r.main_state {
            case .Unpublished: main="not published"
            case .Coming: main=main!=""?fmt.tprintf("%s (not all here)",main):"published (not here yet)"
            case .Here:
            }
            fmt.printfln("  repository %s%s, main %s",r.name,r.public?" (public)":"",main)
        }
    case "add":
        root:=project.path_absolute(a.folder,context.temp_allocator)
        p:=new(ka.Project,context.temp_allocator)
        if e:=ka.project_open(p,root,t.store);e!=.None {return kai_failed("org add",e)}
        defer ka.project_close(p)
        ids:=vcs.team_org_ids(t)
        org:vcs.Org_Id
        switch {
        case a.org!="":
            ok:bool
            if org,ok=org_find(t,a.org);!ok {return 1}
        case len(ids)==1: org=ids[0]
        case:
            fmt.eprintln("mirai kai org add: name the org with --org")
            return 2
        }
        public:=positionals[1]=="public"
        if _,e:=ka.project_join(p,t,org,public);e!=.None {return kai_why("org add",t)}
        fmt.printfln("%s is a repository of the org (%s); mirai kai publish moves main for it.",ka.project_title(root),public?"public":"org only")
    case "role","remove":
        id,ok:=org_find(t,positionals[1])
        if !ok {return 1}
        o,_,_:=vcs.team_org(t,id)
        found:=-1
        for m,i in o.members {
            key:=m.key
            if strings.has_prefix(ka.hex(key[:]),strings.to_lower(positionals[2],context.temp_allocator)) || m.device==positionals[2] {
                if found>=0 {
                    fmt.eprintfln("mirai kai org: %q names several members: give more of a key",positionals[2])
                    return 1
                }
                found=i
            }
        }
        if found<0 {
            fmt.eprintfln("mirai kai org: %q names no member: mirai kai org show lists them",positionals[2])
            return 1
        }
        e:vcs.Error
        if positionals[0]=="remove" {
            e=vcs.team_member_remove(t,id,o.members[found].key)
        } else {
            m:=o.members[found]
            m.role,_=ka.role_of(positionals[3])
            e=vcs.team_member_set(t,id,m)
        }
        if e!=.None {return kai_why("org",t)}
        fmt.println("Done: a running agent tells the org's machines.")
    }
    return 0
}

// Pulls a repository of an org into folder: the agent runs until main is here.
@(private="file")
kai_pull :: proc(t:^vcs.Team,org_text,repo_text,folder:string) -> int {
    org,ok:=org_find(t,org_text)
    if !ok {return 1}
    o,_,_:=vcs.team_org(t,org)
    repo:vcs.Repo_Id
    found:=false
    for r in o.repos {
        id:=r.id
        if r.name==repo_text || strings.has_prefix(ka.hex(id[:]),repo_text) {repo,found=r.id,true}
    }
    if !found {
        fmt.eprintfln("mirai kai pull: %q names no repository of %s: mirai kai org show lists them",repo_text,o.name)
        return 1
    }
    // The loop below frees the temp allocator: what it prints after is kept apart.
    name_buffer:[vcs.NAME_MAX]u8
    org_name:=string(name_buffer[:copy(name_buffer[:],o.name)])
    root:=project.path_absolute(folder,context.temp_allocator)
    root_buffer:[1024]u8
    root=string(root_buffer[:copy(root_buffer[:],root)])
    // On the heap: the loop below frees the temp allocator, and a workspace does not move.
    p,pe:=new(ka.Project)
    if pe!=nil {return kai_failed("pull",.Out_Of_Memory)}
    defer free(p)
    if ka.project_clone(p,t,root,t.store,org,repo)!=.None {return kai_why("pull",t)}
    defer ka.project_close(p)
    agent:vcs.Agent
    if vcs.agent_start(&agent,t,{port=-1})!=.None {return kai_why("pull",t)}
    defer vcs.agent_stop(&agent)
    started:=time.tick_now()
    // A line to stderr every PROGRESS_EVERY: what came, how many objects and how fast.
    shown:=time.tick_now()
    shown_bytes:i64
    for {
        bookmark,e:=ka.clone_checkout(p,t)
        if e==.None {
            fmt.printfln("%s holds %s of %s.",root,bookmark!=""?bookmark:"its files",org_name)
            if text:=ka.pull_ddc_text(ka.pull_ddc(p,t,&agent));text!="" {fmt.println(text)}
            return 0
        }
        if e!=.Missing || time.tick_since(started)>10*time.Minute {return kai_why("pull",t)}
        if time.tick_since(shown)>=PROGRESS_EVERY {
            if x,found:=vcs.agent_pull_of(&agent,org,repo);found {
                seconds:=time.duration_seconds(time.tick_since(shown))
                fmt.eprintfln("pulled %.1f MB, %d objects, %d left, %.1f MB/s%s",f64(x.bytes)/f64(1<<20),x.chunks,x.left,f64(x.bytes-shown_bytes)/f64(1<<20)/seconds,x.whole?", writing the files":"")
                shown_bytes=x.bytes
            } else {
                fmt.eprintln("waiting for a machine of the org that holds it...")
            }
            shown=time.tick_now()
        }
        time.sleep(200*time.Millisecond)
        free_all(context.temp_allocator)
    }
}

// What the machine's running agent says of its peers, else what an agent of
// this call reaches within ka.PEERS_WAIT of each org.
@(private="file")
kai_peers :: proc(t:^vcs.Team) -> int {
    list:=make([dynamic]vcs.Peer_Status,context.temp_allocator)
    if local,running:=vcs.agent_local(t.store.root);running && vcs.agent_local_peers(t.store.root,&list,context.temp_allocator) {
        fmt.printfln("The machine's agent (process %d, TCP %d) speaks %s:",local.pid,local.port,vcs.NOISE_PROLOGUE)
    } else {
        agent:vcs.Agent
        if vcs.agent_start(&agent,t,{port=-1})!=.None {return kai_why("peers",t)}
        defer vcs.agent_stop(&agent)
        for org in vcs.team_org_ids(t) {vcs.agent_org_wait(&agent,org,ka.PEERS_WAIT)}
        vcs.agent_peer_status(&agent,&list,context.temp_allocator)
        fmt.printfln("No agent runs on this machine (the editor, mirai kai agent); one of this call reached, over %s:",vcs.NOISE_PROLOGUE)
    }
    for x in list {
        key:=x.key
        if x.state==.Dialing {
            fmt.printfln("  %s dialing, orgs %s",ka.hex(key[:4]),x.orgs!=""?x.orgs:"(none)")
            continue
        }
        fmt.printfln("  %s %s (%s) at %s, connected (%s), orgs %s",ka.hex(key[:4]),x.name,x.device,x.address,x.dialed?"dialed":"accepted",x.orgs!=""?x.orgs:"(none)")
    }
    if len(list)==0 {fmt.println("  no peer: mirai kai org show lists the members, and an invite brings in a machine")}
    return 0
}

// The org text names: a prefix of its id or its name.
@(private="file")
org_find :: proc(t:^vcs.Team,text:string) -> (org:vcs.Org_Id,ok:bool) {
    found:=0
    for id in vcs.team_org_ids(t) {
        hex:[32]u8
        o,_,e:=vcs.team_org(t,id)
        if e!=.None {continue}
        if o.name==text || strings.has_prefix(vcs.org_ref_name(id,&hex),strings.to_lower(text,context.temp_allocator)) {
            org=id
            found+=1
        }
    }
    if found!=1 {
        fmt.eprintfln("mirai kai: %q names %s org of this machine: mirai kai org list shows them",text,found==0?"no":"more than one")
        return {},false
    }
    return org,true
}

// Splits change (the working copy when empty) by paths: the first keeps them.
@(private="file")
kai_split :: proc(w:^vcs.Workspace,change,message:string,paths:[]string) -> int {
    description:Maybe(string)
    if message!="" {description=message}
    refused:string
    first,second,e:=ka.split(w,change!="" ? change : "@",paths,description,&refused)
    if e==.Invalid_Argument && refused!="" {fmt.eprintfln("mirai kai split: %s",refused);return 1}
    if e!=.None {return kai_failed("split",e)}
    a,_:=vcs.change_get(w.repo.s,first,context.temp_allocator)
    b,_:=vcs.change_get(w.repo.s,second,context.temp_allocator)
    fmt.printfln("%s %s keeps %d paths; %s holds the rest.",ka.change_text(a.id),description_line(a.description),len(paths),ka.change_text(b.id))
    return 0
}

// Prunes the operation log of every repository of the store and sweeps it.
@(private="file")
kai_prune :: proc(s:^store.Store) -> int {
    result,pe:=ka.prune(s,time.now()._nsec)
    if pe!=.None {return kai_failed("prune",pe)}
    if result.busy {
        fmt.println("Another process writes the store: the sweep runs again later.")
        return 0
    }
    fmt.printfln("Operations older than %d days pruned from every repository of %s; the sweep freed %d bytes. Undo does not go past this prune.",vcs.OP_RETENTION/i64(24*time.Hour),s.root,result.bytes)
    return 0
}

@(private="file")
kai_failed :: proc(verb:string,e:vcs.Error) -> int {
    fmt.eprintfln("mirai kai %s: %s",verb,vcs.error_text(e))
    return 1
}

@(private="file")
kai_why :: proc(verb:string,t:^vcs.Team) -> int {
    fmt.eprintfln("mirai kai %s: %s",verb,t.why!=""?t.why:"it failed")
    return 1
}

@(private="file")
project_folder :: proc(root:string) -> bool {
    return os.is_file(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator))
}

@(private="file")
working_change :: proc(p:^ka.Project) -> vcs.Change {
    c,_:=vcs.change_get(p.workspace.repo.s,vcs.repo_working(&p.workspace.repo),context.temp_allocator)
    return c
}

@(private="file")
description_line :: proc(text:string) -> string {
    if text=="" {return "(no description)"}
    line:=text
    if cut:=strings.index_byte(line,'\n');cut>=0 {line=line[:cut]}
    return line
}
