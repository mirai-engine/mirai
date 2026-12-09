package main

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:project"
import "mirai:store"

KAI_USAGE :: "kai init|status|snapshot|log [-n N]|diff [change]|undo|conflicts | kai prune | kai commit [-m text] [path...] | kai new <change...> [-m text] | kai describe [change] -m text | kai split [-r change] [-m text] <path...> | kai restore <change> | kai bookmarks | kai sandbox start|reset|stop | kai workspace add|remove <folder> [--project P] [--store S]"
KAI_TEAM_USAGE :: "kai profile <name> <device> | kai org new <name> [--server host:port#key] [--operator hex] | kai org list | kai org show <org> | kai org add public|org [--org O] | kai org remove <org> <repository> | kai org role <org> <member> reader|writer|admin | kai org kick <org> <member> | kai invite <org> [--role R] [--name person] | kai join <invite> | kai token <org> new [--scope read,cache-read,cache-write] [--label text] [--days N] | kai token <org> list | kai token <org> drop <hash> | kai publish [bookmark] [-m text] | kai pull [<org> <repository> <folder>] | kai update | kai fetch <change> | kai lock <path> [--steal] | kai unlock [path...] [--force] | kai locks | kai web-login <server|org> <name> | kai serve [options] [--store S]"

// What the verbs of mirai kai take, besides --store and their positionals.
@(private="file")
Kai_Args :: struct {
    folder,message,change,org,role,server,operator,name,scope,label:string,
    limit,days:int,
    steal,force:bool,
    positionals:[dynamic]string,
}

// The options each verb takes; --steal and --force take no value.
@(private="file")
KAI_OPTIONS :: [?][2]string{
    {"init","--project"},{"status","--project"},{"snapshot","--project"},{"log","--project -n"},{"diff","--project"},
    {"undo","--project"},{"conflicts","--project"},{"commit","--project -m"},{"new","--project -m"},{"describe","--project -m"},
    {"split","--project -r -m"},{"restore","--project"},{"bookmarks","--project"},
    {"prune",""},{"profile",""},{"org","--project --org --server --operator"},{"invite","--role --name"},{"join",""},
    {"token","--scope --label --days"},{"publish","--project -m"},{"pull","--project"},
    {"update","--project"},{"fetch","--project"},{"lock","--project --steal"},{"unlock","--project --force"},{"locks","--project"},
    {"sandbox","--project"},{"workspace","--project"},
}

// Days a token holds when --days does not say.
TOKEN_DAYS :: 30

@(private="file")
kai_args :: proc(verb:string,args:[]string,a:^Kai_Args) -> int {
    a^={folder=".",limit=20,role="writer",scope="read,cache-read",days=TOKEN_DAYS}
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
        switch arg {
        case "--steal": a.steal=true;continue
        case "--force": a.force=true;continue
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
        case "--days":
            parsed:bool
            if a.days,parsed=strconv.parse_int(value);!parsed || a.days<1 || a.days>authority.TOKEN_SECONDS_MAX/(24*3600) {
                fmt.eprintfln("mirai %s: --days takes a number from 1 to %d",command,authority.TOKEN_SECONDS_MAX/(24*3600))
                return 2
            }
        case "--org": a.org=value
        case "--role": a.role=value
        case "--server": a.server=value
        case "--operator": a.operator=value
        case "--name": a.name=value
        case "--scope": a.scope=value
        case "--label": a.label=value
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
    case "status","snapshot","log","undo","conflicts","prune","update","locks","bookmarks": fits=n==0
    case "sandbox": fits=n==1 && (sub=="start" || sub=="reset" || sub=="stop")
    case "workspace": fits=n==2 && (sub=="add" || sub=="remove")
    case "init","diff","describe","publish": fits=n<=1
    case "restore","join","invite","fetch","lock": fits=n==1
    case "new": fits=n>=1
    case "profile": fits=n==2
    case "pull": fits=n==0 || n==3
    case "token":
        action:=n>1?a.positionals[1]:""
        fits=(n==2 && (action=="new" || action=="list")) || (n==3 && action=="drop")
        if fits && action=="new" {
            _,known:=token_scopes(a.scope)
            fits=known
        }
    case "org":
        switch sub {
        case "list": fits=n==1
        case "new","show": fits=n==2
        case "add": fits=n==2 && (a.positionals[1]=="public" || a.positionals[1]=="org")
        case "remove","kick": fits=n==3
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
// cook/kai as the editor does, and the orgs it shares it with on their
// servers. A change is named by @ (the working copy), @- (its parent), a
// bookmark, a shared bookmark, a person@device head or a prefix of its id.
cmd_kai :: proc(_:string,args:[]string) -> int {
    if len(args)==0 {return kai_usage()}
    verb:=args[0]
    store_root,rest,store_ok:=store_take(args[1:])
    if !store_ok {fmt.eprintln("mirai kai: --store needs the folder of a store");return 2}
    if verb=="serve" {return kai_serve(store_root,rest)}
    if verb=="web-login" {return kai_web_login(store_root,rest)}
    a:Kai_Args
    if code:=kai_args(verb,rest,&a);code!=0 {return code}
    if code:=kai_refuse(verb,&a);code!=0 {return code}
    if store_root=="" {store_root=store.default_root(context.temp_allocator)}
    s,store_error:=store.open(store_root)
    if store_error!=.None {fmt.eprintfln("mirai kai: the store at %s does not open (%v): give another with --store",store_root,store_error);return 1}
    defer store.close(&s)
    t:remote.Team
    if e:=remote.team_open(&t,&s);e!=.None {return kai_why(verb,&t)}
    defer remote.team_close(&t)
    switch verb {
    case "prune": return kai_prune(&s)
    case "profile","org","invite","join","token": return kai_team(verb,&t,&a)
    case "pull": if len(a.positionals)==3 {return kai_team(verb,&t,&a)}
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
    switch verb {
    case "publish","pull","update","fetch","lock","unlock","locks": return kai_server(verb,p,&t,&a)
    }
    w:=&p.workspace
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
            r,ok:=change_find(p,&t,verb,text)
            if !ok {return 1}
            append(&parents,r)
        }
        revision,e:=ka.new_change(w,parents[:],a.message,nil)
        if e!=.None {return kai_failed(verb,e)}
        c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
        fmt.printfln("Working copy %s, a new change.",ka.change_text(c.id))
    case "commit":
        revision,e:=ka.commit(p,&t,a.message,positionals,nil)
        if e!=.None {return kai_why(verb,&t)}
        c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
        fmt.println(ka.commit_text(p,&t,ka.change_text(c.id)))
        // The commit stands whatever the server does: it goes up now when it answers.
        if l,pending,any:=ka.backup_pending(w.repo.s,&t,w.root);any {
            x:Transfer
            transfer_start(&x,"backing up")
            published,be:=ka.backup(w.repo.s,&t,l,pending,&x.progress)
            transfer_stop(&x)
            if be==.None {
                fmt.println(ka.backup_text(published))
            } else {
                fmt.printfln("Not backed up yet: %s. It goes up with the next commit or publish.",t.why)
            }
        }
    case "split":
        if len(positionals)==0 {fmt.eprintln("mirai kai split: name the files or folders the first change takes");return 2}
        return kai_split(w,a.change,a.message,positionals)
    case "describe":
        if a.message=="" {fmt.eprintln("mirai kai describe: -m gives the description");return 2}
        if _,e:=ka.snapshot(w);e!=.None {return kai_failed(verb,e)}
        target:=vcs.repo_working(&w.repo)
        if len(positionals)==1 {
            ok:bool
            if target,ok=change_find(p,&t,verb,positionals[0]);!ok {return 1}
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
            if target,ok=change_find(p,&t,verb,positionals[0]);!ok {return 1}
        }
        diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
        if e:=ka.diff(w,target,&diffs);e!=.None {return kai_failed(verb,e)}
        for d in diffs {fmt.printfln("%c %s",vcs.diff_mark(d),d.path)}
    case "undo":
        undone,e:=ka.undo(w,nil)
        if e!=.None {return kai_failed(verb,e)}
        fmt.printfln("Undid: %s.",undone.description)
    case "restore":
        from,ok:=change_find(p,&t,verb,positionals[0])
        if !ok {return 1}
        if e:=ka.restore(w,from,nil);e!=.None {return kai_failed(verb,e)}
    case "conflicts":
        if _,e:=ka.snapshot(w);e!=.None {return kai_failed(verb,e)}
        for m in w.state.conflicts {fmt.println(m.path)}
        if len(w.state.conflicts)==0 {fmt.println("no conflicts")}
    case "bookmarks":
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
            id:="(not here yet: mirai kai pull brings it)"
            if c,e:=vcs.change_get(w.repo.s,b.target,context.temp_allocator);e==.None && b.here {id=ka.change_text(c.id)}
            fmt.printfln("%s %s (%s)",b.name,id,b.by=={}?"shared":"backed up")
        }
    }
    return 0
}

// The change text names: 1 and why when it names none.
@(private="file")
change_find :: proc(p:^ka.Project,t:^remote.Team,verb,text:string) -> (revision:vcs.Revision,ok:bool) {
    e:vcs.Error
    if revision,e=ka.revision_resolve(p,t,text);e!=.None {
        fmt.eprintfln("mirai kai %s: %q names no single change: @, @-, a bookmark, person@device or a prefix of at least %d digits of a change id",verb,text,ka.CHANGE_TEXT_MIN)
        return
    }
    return revision,true
}

// mirai kai publish, pull, update, fetch, lock, unlock and locks: what
// a workspace asks of its org's server.
@(private="file")
kai_server :: proc(verb:string,p:^ka.Project,t:^remote.Team,a:^Kai_Args) -> int {
    w:=&p.workspace
    positionals:=a.positionals[:]
    x:Transfer
    switch verb {
    case "publish":
        name:=len(positionals)==1?positionals[0]:ka.BOOKMARK_DEFAULT
        transfer_start(&x,"publishing")
        revision,published,e:=ka.publish(p,t,name,a.message,nil,&x.progress)
        transfer_stop(&x)
        if e!=.None {return kai_why(verb,t)}
        c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
        fmt.println(ka.publish_text(ka.change_text(c.id),name,published))
    case "pull":
        transfer_start(&x,"pulling")
        pulled,e:=ka.pull(p,t,&x.progress)
        transfer_stop(&x)
        if e!=.None {return kai_why(verb,t)}
        if pulled.main=={} {
            fmt.printfln("Nobody published %s yet: there is nothing to pull.",ka.BOOKMARK_DEFAULT)
            return 0
        }
        c,_:=vcs.change_get(w.repo.s,pulled.main,context.temp_allocator)
        fmt.printfln("%s is at %s, its history and files here: mirai kai update takes it into the working copy.",ka.BOOKMARK_DEFAULT,ka.change_text(c.id))
    case "update":
        transfer_start(&x,"pulling")
        result,offline,e:=ka.update(p,t,nil,&x.progress)
        transfer_stop(&x)
        if e!=.None {return kai_why(verb,t)}
        if offline {fmt.printfln("The org's server does not answer: the working copy updated onto %s as the last pull brought it.",ka.BOOKMARK_DEFAULT)}
        c,_:=vcs.change_get(w.repo.s,result.revision,context.temp_allocator)
        switch {
        case result.up_to_date: fmt.printfln("The working copy holds %s already.",ka.BOOKMARK_DEFAULT)
        case result.conflicts>0: fmt.printfln("Working copy %s takes %s; %d files are in conflict: mirai kai conflicts lists them, and the next edit of each resolves it.",ka.change_text(c.id),ka.BOOKMARK_DEFAULT,result.conflicts)
        case: fmt.printfln("Working copy %s takes %s.",ka.change_text(c.id),ka.BOOKMARK_DEFAULT)
        }
    case "fetch":
        revision,ok:=change_find(p,t,verb,positionals[0])
        if !ok {return 1}
        transfer_start(&x,"fetching")
        e:=ka.fetch(p,t,revision,&x.progress)
        transfer_stop(&x)
        if e!=.None {return kai_why(verb,t)}
        c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
        fmt.printfln("The files of %s are here: mirai kai restore or new takes them.",ka.change_text(c.id))
    case "lock":
        path:=lock_path(p,positionals[0])
        if _,e:=ka.lock(p,t,path,a.steal);e!=.None {return kai_why(verb,t)}
        fmt.printfln("You hold %s for %d hours: your next publish releases it, or mirai kai unlock.",path,ka.LOCK_SECONDS/3600)
    case "unlock":
        paths:=make([dynamic]string,context.temp_allocator)
        for text in positionals {append(&paths,lock_path(p,text))}
        released,e:=ka.unlock(p,t,paths[:],a.force)
        if e!=.None {return kai_why(verb,t)}
        fmt.printfln("%d locks released.",released)
    case "locks":
        list:=make([dynamic]ka.Lock_View,context.temp_allocator)
        if ka.locks(p,t,&list)!=.None {return kai_why(verb,t)}
        for l in list {
            left:=time.Duration(l.expires-time.now()._nsec)
            fmt.printfln("%s %s%s, %.1f hours left",l.path,l.holder,l.mine?" (you)":"",max(time.duration_hours(left),0))
        }
        if len(list)==0 {fmt.println("no locks")}
    }
    return 0
}

// The path of a project's file as the org's locks name it: relative to the
// project's root, with forward slashes.
@(private="file")
lock_path :: proc(p:^ka.Project,text:string) -> string {
    path,_:=strings.replace_all(text,"\\","/",context.temp_allocator)
    root,_:=strings.replace_all(p.workspace.root,"\\","/",context.temp_allocator)
    if strings.has_prefix(path,root) && len(path)>len(root) && path[len(root)]=='/' {path=path[len(root)+1:]}
    for strings.has_prefix(path,"./") {path=path[2:]}
    return path
}

// What a push or a pull moves: a line that redraws while it runs when stdout
// is a terminal, and a summary when it ends.
@(private="file")
Transfer :: struct {
    progress:remote.Progress,
    what:string,
    started:time.Tick,
    stop:sync.Sema,
    live:^thread.Thread,
}

TRANSFER_EVERY :: 250*time.Millisecond

@(private="file")
transfer_start :: proc(x:^Transfer,what:string) {
    x.what,x.started=what,time.tick_now()
    if !os.is_tty(os.stdout) {return}
    x.live=thread.create_and_start_with_poly_data(x,proc(x:^Transfer) {
        defer vcs.thread_end()
        for !sync.sema_wait_with_timeout(&x.stop,TRANSFER_EVERY) {
            chunks,bytes,total:=sync.atomic_load(&x.progress.chunks),sync.atomic_load(&x.progress.bytes),sync.atomic_load(&x.progress.total)
            seconds:=time.duration_seconds(time.tick_since(x.started))
            fmt.printf("\r%s: %.1f MB, %d/%d chunks, %.1f MB/s   ",x.what,f64(bytes)/MB,chunks,total,f64(bytes)/MB/max(seconds,1e-3))
        }
    })
}

@(private="file")
MB :: f64(1<<20)

@(private="file")
transfer_stop :: proc(x:^Transfer) {
    if x.live!=nil {
        sync.sema_post(&x.stop)
        thread.join(x.live)
        thread.destroy(x.live)
        fmt.print("\r",strings.repeat(" ",72,context.temp_allocator),"\r",sep="")
    }
    seconds:=time.duration_seconds(time.tick_since(x.started))
    bytes:=sync.atomic_load(&x.progress.bytes)
    fmt.printfln("moved %.1f MB in %.2f s (%.1f MB/s), %d chunks",f64(bytes)/MB,seconds,f64(bytes)/MB/max(seconds,1e-3),sync.atomic_load(&x.progress.chunks))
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

// mirai kai profile, org, invite, join, token and pull into a folder: the
// orgs of this machine on their servers, through kai/remote as the editor does.
@(private="file")
kai_team :: proc(verb:string,t:^remote.Team,a:^Kai_Args) -> int {
    positionals:=a.positionals[:]
    switch verb {
    case "profile":
        if remote.team_profile_set(t,positionals[0],positionals[1])!=.None {return kai_why(verb,t)}
        fmt.printfln("This machine is %s's %s.",positionals[0],positionals[1])
    case "org":
        return kai_org(t,a)
    case "token":
        return kai_token(t,a)
    case "invite":
        org,ok:=org_find(t,positionals[0])
        if !ok {return 1}
        role,_:=ka.role_of(a.role)
        text,e:=remote.team_invite(t,org,role,a.name)
        if e!=.None {return kai_why(verb,t)}
        fmt.println(text)
        fmt.eprintfln("One device joins with it, once, within %d hours: mirai kai join <the text above>.",remote.INVITE_SECONDS/3600)
    case "join":
        org,e:=remote.team_join(t,positionals[0])
        if e!=.None {return kai_why(verb,t)}
        o,_,_:=remote.team_org(t,org)
        role,_:=authority.org_role(&o,t.identity.key)
        fmt.printfln("This machine is in org %s as %s: mirai kai pull %s <repository> <folder> takes a repository of it.",o.name,ka.role_text(role),o.name)
    case "pull":
        return kai_pull(t,positionals[0],positionals[1],positionals[2])
    }
    return 0
}

@(private="file")
kai_org :: proc(t:^remote.Team,a:^Kai_Args) -> int {
    positionals:=a.positionals[:]
    switch positionals[0] {
    case "list":
        for id in remote.team_org_ids(t) {
            v:ka.Org_View
            if ka.org_view(t,id,&v)!=.None {continue}
            hex:[32]u8
            fmt.printfln("%s %s on %s (%s, %d members, %d repositories)",vcs.org_ref_name(id,&hex)[:8],v.name,v.server,v.role,len(v.members),len(v.repos))
        }
    case "new":
        server:=a.server!=""?a.server:vcs.default_server()
        if server=="" {
            fmt.eprintln("mirai kai org new: name the org's server with --server host:port#key, as mirai kai serve prints it, or set MIRAI_KAI_SERVER")
            return 2
        }
        if _,_,valid:=vcs.server_parse(server);!valid {
            fmt.eprintfln("mirai kai org new: %q is no server name: host:port#key, as mirai kai serve prints it",server)
            return 2
        }
        operator:[32]u8
        if a.operator!="" && !vcs.hex_parse(a.operator,operator[:]) {
            fmt.eprintln("mirai kai org new: --operator takes the 64 hex digits mirai kai serve prints after operator:")
            return 2
        }
        id,e:=remote.team_org_create(t,server,positionals[1],operator)
        if e!=.None {return kai_why("org new",t)}
        hex:[32]u8
        fmt.printfln("Org %s (%s) on %s: mirai kai org add public|org shares a project with it, mirai kai invite brings in a device.",positionals[1],vcs.org_ref_name(id,&hex)[:8],remote.server_host(server))
    case "show":
        id,ok:=org_find(t,positionals[1])
        if !ok {return 1}
        org_fresh(t,id,true)
        v:ka.Org_View
        if ka.org_view(t,id,&v)!=.None {return kai_why("org show",t)}
        fmt.printfln("%s on %s; you are %s",v.name,v.server,v.role!=""?v.role:"no member")
        for m in v.members {
            key:=m.key
            fmt.printfln("  %s %s@%s %s%s",ka.hex(key[:4]),m.name,m.device,ka.role_text(m.role),m.you?", this machine":"")
        }
        for r in v.repos {
            main:=r.main
            switch r.main_state {
            case .Unpublished: main="not published"
            case .Coming: main="published (its history is not here yet)"
            case .Here:
            }
            id:=r.id
            fmt.printfln("  repository %s %s%s, main %s%s",ka.hex(id[:4]),r.name,r.public?" (public)":"",main,r.linked?", a workspace here":"")
        }
        for i in v.invites {
            fmt.printfln("  invite %s for %s, %s",ka.role_text(i.role),i.name!=""?i.name:"anyone",expiry_text(i.expires))
        }
        for x in v.tokens {
            hash:=x.hash
            fmt.printfln("  token %s %s, %s, %s",ka.hex(hash[:4]),x.label!=""?x.label:"(no label)",scopes_text(x.scopes),expiry_text(x.expires))
        }
    case "add":
        root:=project.path_absolute(a.folder,context.temp_allocator)
        p:=new(ka.Project,context.temp_allocator)
        if e:=ka.project_open(p,root,t.store);e!=.None {return kai_failed("org add",e)}
        defer ka.project_close(p)
        ids:=remote.team_org_ids(t)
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
        fmt.printfln("%s is a repository of the org (%s): mirai kai publish moves main for it.",ka.project_title(root),public?"public":"org only")
    case "remove":
        id,ok:=org_find(t,positionals[1])
        if !ok {return 1}
        org_fresh(t,id,false)
        repo,found:=repo_find(t,id,positionals[2])
        if !found {return 1}
        if remote.team_repo_remove(t,id,repo)!=.None {return kai_why("org remove",t)}
        fmt.printfln("%s is no repository of the org any more; its workspaces keep their files and history.",positionals[2])
    case "role","kick":
        id,ok:=org_find(t,positionals[1])
        if !ok {return 1}
        org_fresh(t,id,false)
        o,_,_:=remote.team_org(t,id)
        found:=-1
        lower:=strings.to_lower(positionals[2],context.temp_allocator)
        for m,i in o.members {
            key:=m.key
            named:=fmt.tprintf("%s@%s",m.name,m.device)
            if strings.has_prefix(ka.hex(key[:]),lower) || named==positionals[2] || m.device==positionals[2] || m.name==positionals[2] {
                if found>=0 {
                    fmt.eprintfln("mirai kai org %s: %q names several members: give person@device or more of a key",positionals[0],positionals[2])
                    return 1
                }
                found=i
            }
        }
        if found<0 {
            fmt.eprintfln("mirai kai org %s: %q names no member: mirai kai org show lists them",positionals[0],positionals[2])
            return 1
        }
        m:=o.members[found]
        e:vcs.Error
        if positionals[0]=="kick" {
            e=remote.team_member_remove(t,id,m.key)
        } else {
            m.role,_=ka.role_of(positionals[3])
            e=remote.team_member_set(t,id,m)
        }
        if e!=.None {return kai_why(fmt.tprintf("org %s",positionals[0]),t)}
        if positionals[0]=="kick" {
            fmt.printfln("%s@%s is no member of the org any more.",m.name,m.device)
        } else {
            fmt.printfln("%s@%s is %s of the org.",m.name,m.device,ka.role_text(m.role))
        }
    }
    return 0
}

// mirai kai token <org> new|list|drop: what lets a build machine or a tool
// read the org or its cache with no device of its own. A token's secret is
// said once, when it is made.
@(private="file")
kai_token :: proc(t:^remote.Team,a:^Kai_Args) -> int {
    positionals:=a.positionals[:]
    id,ok:=org_find(t,positionals[0])
    if !ok {return 1}
    command:=fmt.tprintf("token %s",positionals[1])
    switch positionals[1] {
    case "new":
        scopes,_:=token_scopes(a.scope)
        _,server,_:=remote.team_org(t,id)
        se:remote.Session
        if remote.team_connect(t,id,&se)!=.None {return kai_why(command,t)}
        defer remote.session_close(&se)
        secret,e:=remote.token_make(&se,id,scopes,a.label,u32(a.days*24*3600))
        if e!=.None {
            remote.team_said(t,&se,e)
            return kai_why(command,t)
        }
        remote.team_org_refresh(t,&se,id,server)
        fmt.println(remote.invite_text(server,id,secret,remote.TOKEN_MARK))
        fmt.eprintfln("A token of %s for %d days: it is shown this once, so keep it where its user reads it.",scopes_text(scopes),a.days)
    case "list":
        org_fresh(t,id,false)
        v:ka.Org_View
        if ka.org_view(t,id,&v)!=.None {return kai_why(command,t)}
        for x in v.tokens {
            hash:=x.hash
            fmt.printfln("%s %s, %s, %s",ka.hex(hash[:4]),x.label!=""?x.label:"(no label)",scopes_text(x.scopes),expiry_text(x.expires))
        }
        if len(v.tokens)==0 {fmt.println("no tokens")}
    case "drop":
        org_fresh(t,id,false)
        o,server,_:=remote.team_org(t,id)
        prefix:=strings.to_lower(positionals[2],context.temp_allocator)
        found:=-1
        for x,i in o.tokens {
            hash:=x.hash
            if !strings.has_prefix(ka.hex(hash[:]),prefix) {continue}
            if found>=0 {
                fmt.eprintfln("mirai kai token drop: %q names several tokens: give more of its hash",positionals[2])
                return 1
            }
            found=i
        }
        if found<0 {
            fmt.eprintfln("mirai kai token drop: %q names no token of the org: mirai kai token %s list shows them",positionals[2],positionals[0])
            return 1
        }
        se:remote.Session
        if remote.team_connect(t,id,&se)!=.None {return kai_why(command,t)}
        defer remote.session_close(&se)
        if e:=remote.token_drop(&se,id,o.tokens[found].hash);e!=.None {
            remote.team_said(t,&se,e)
            return kai_why(command,t)
        }
        remote.team_org_refresh(t,&se,id,server)
        fmt.println("The token no longer opens anything.")
    }
    return 0
}

// The scopes a --scope text names, comma separated.
@(private="file")
token_scopes :: proc(text:string) -> (scopes:authority.Scopes,ok:bool) {
    for word in strings.split(text,",",context.temp_allocator) {
        switch strings.trim_space(word) {
        case "read": scopes+={.Read}
        case "cache-read": scopes+={.Cache_Read}
        case "cache-write": scopes+={.Cache_Write}
        case: return {},false
        }
    }
    return scopes,scopes!={}
}

@(private="file")
scopes_text :: proc(scopes:authority.Scopes) -> string {
    words:=make([dynamic]string,context.temp_allocator)
    if .Read in scopes {append(&words,"read")}
    if .Cache_Read in scopes {append(&words,"cache-read")}
    if .Cache_Write in scopes {append(&words,"cache-write")}
    return strings.join(words[:],",",context.temp_allocator)
}

@(private="file")
expiry_text :: proc(expires:i64) -> string {
    if expires==0 {return "never expires"}
    left:=time.duration_hours(time.Duration(expires-time.now()._nsec))
    if left<=0 {return "expired"}
    if left<48 {return fmt.tprintf("%.0f hours left",left)}
    return fmt.tprintf("%.0f days left",left/24)
}

// Reads org from its server, with the refs of its repositories when refs is
// set: what is shown after it is what the server holds now. When the server
// does not answer it says so, and what it said last is shown.
@(private="file")
org_fresh :: proc(t:^remote.Team,id:vcs.Org_Id,refs:bool) {
    _,server,e:=remote.team_org(t,id)
    if e!=.None {return}
    se:remote.Session
    if remote.team_connect(t,id,&se)!=.None {
        fmt.eprintfln("%s; this is what it said last.",t.why)
        return
    }
    defer remote.session_close(&se)
    o,oe:=remote.team_org_refresh(t,&se,id,server)
    if oe!=.None || !refs {return}
    for r in o.repos {remote.team_refs_sync(t,&se,id,r.id)}
}

// The repository of org text names: its name or a prefix of its id.
@(private="file")
repo_find :: proc(t:^remote.Team,org:vcs.Org_Id,text:string) -> (repo:vcs.Repo_Id,ok:bool) {
    o,_,_:=remote.team_org(t,org)
    found:=0
    lower:=strings.to_lower(text,context.temp_allocator)
    for r in o.repos {
        id:=r.id
        if r.name==text || strings.has_prefix(ka.hex(id[:]),lower) {
            repo=r.id
            found+=1
        }
    }
    if found!=1 {
        fmt.eprintfln("mirai kai: %q names %s repository of %s: mirai kai org show lists them",text,found==0?"no":"more than one",o.name)
        return {},false
    }
    return repo,true
}

// Pulls a repository of an org into folder: a new workspace on main.
@(private="file")
kai_pull :: proc(t:^remote.Team,org_text,repo_text,folder:string) -> int {
    org,ok:=org_find(t,org_text)
    if !ok {return 1}
    org_fresh(t,org,false)
    repo,found:=repo_find(t,org,repo_text)
    if !found {return 1}
    root:=project.path_absolute(folder,context.temp_allocator)
    x:Transfer
    transfer_start(&x,"pulling")
    _,e:=ka.project_pull_folder(t.store,t,root,org,repo,nil,&x.progress)
    transfer_stop(&x)
    if e!=.None {return kai_why("pull",t)}
    o,_,_:=remote.team_org(t,org)
    fmt.printfln("%s holds %s of %s's repository %s.",root,ka.BOOKMARK_DEFAULT,o.name,repo_text)
    return 0
}

// The org text names: a prefix of its id or its name.
@(private="file")
org_find :: proc(t:^remote.Team,text:string) -> (org:vcs.Org_Id,ok:bool) {
    found:=0
    for id in remote.team_org_ids(t) {
        hex:[32]u8
        o,_,e:=remote.team_org(t,id)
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
kai_why :: proc(verb:string,t:^remote.Team) -> int {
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
