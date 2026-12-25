// The command line of Kai: every command over kai/client and, with serve, the
// server of kai/hub. The kai of its own (tools/kai) runs it over any folder;
// `mirai kai` runs it over the projects of Mirai, with what a Setup brings.
package cli

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/client"
import "mirai:kai/hub"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// What the program these commands run in brings to them.
Setup :: struct {
    host:client.Host,        // what it knows of its projects; none: any folder
    cache:store.Cache_Policy, // how `clean` keeps the caches of the machine's store
    serve:proc(store_root:string,args:[]string) -> int, // `serve` with the services it adds; nil: the server alone
}

SETUP :: Setup{cache=store.MACHINE_CACHE}

// Runs a command of Kai (args[0]) and gives its exit code: the version control
// of a folder and the teams it is shared with on their servers, through
// kai/client as an editor does. A commit is named by @ (the working copy), @-
// (its parent), a branch, a shared branch, a person@device head or a prefix of
// its id.
run :: proc(args:[]string,setup:=SETUP) -> int {
    if len(args)==0 {return usage_refuse()}
    verb:=args[0]
    if verb=="help" || help_asked(args) {
        usage(os.stdout,verb)
        return 0
    }
    store_root,rest,store_ok:=store_take(args[1:])
    if !store_ok {fmt.eprintln(vcs.PROGRAM+": --store needs the folder of a store");return 2}
    if verb=="serve" {return setup.serve!=nil?setup.serve(store_root,rest):hub.serve_command(rest,store_root)}
    a:Args
    if code:=args_read(verb,rest,&a);code!=0 {return code}
    if code:=args_refuse(verb,&a);code!=0 {return code}
    a.host=setup.host
    if store_root=="" {store_root=vcs.store_root(context.temp_allocator)}
    s,store_error:=store.open(store_root)
    if store_error!=.None {fmt.eprintfln(vcs.PROGRAM+": the store at %s does not open (%v): give another with --store",store_root,store_error);return 1}
    defer store.close(&s)
    t:remote.Machine
    if e:=remote.machine_open(&t,&s);e!=.None {return fail_why(verb,&t)}
    defer remote.machine_close(&t)
    switch verb {
    case "team","clone","publish","pull","lock","branch","status","log","switch","merge","commit","drop","heads","wip-push","wip-pull","watch","artifacts","server-stats": remote.machine_renew(&t)
    }
    positionals:=a.positionals[:]
    switch verb {
    case "team": return cmd_team(&t,&a)
    case "join":
        team,e:=remote.machine_join(&t,positionals[0])
        if e!=.None {return fail_why(verb,&t)}
        o,_,_:=remote.machine_team(&t,team)
        role,_:=authority.team_role(&o,t.identity.key)
        fmt.printfln("This machine is in team %s as %s: "+vcs.PROGRAM+" clone %s <repository> takes a repository of it.",o.name,client.role_text(role),o.name)
        return 0
    case "clean": return cmd_clean(&s,&t,setup.cache,&a)
    case "clone": return cmd_clone(&t,&a)
    case "server-stats": return cmd_server_stats(&t,&a)
    }
    root:=client.path_absolute(a.folder)
    if !os.is_dir(root) {
        fmt.eprintfln(vcs.PROGRAM+": %s is no folder: give a project's with --project",root)
        return 2
    }
    if above:=client.workspace_over(root);above!="" && !client.project_exists(root) {
        fmt.eprintfln(vcs.PROGRAM+": %s is inside the workspace at %s: give that one with --project",root,above)
        return 2
    }
    // It lasts, so it takes no lock of the workspace: an editor or another command works there meanwhile.
    if verb=="watch" {return cmd_watch(&t,root,&a)}
    p:=new(client.Project,context.temp_allocator)
    if verb=="init" {
        if home,e:=os.user_home_dir(context.temp_allocator);e==nil && home==root {
            fmt.eprintfln(vcs.PROGRAM+" init: %s is your home folder: give the folder of one project with --project",root)
            return 2
        }
        if client.project_exists(root) {
            if e:=client.project_open(p,root,&s,a.host);e!=.Other_Store || .Reset not_in a.flags {
                client.project_close(p)
                fmt.eprintfln(vcs.PROGRAM+" init: %s",e==.None?fmt.tprintf("%s is a workspace already",root):client.open_why(root,e))
                return 1
            }
            if !client.project_forget(root) {fmt.eprintfln(vcs.PROGRAM+" init: the workspace of the other store at %s could not be removed",root);return 1}
        }
        if e:=client.project_create(p,root,&s,a.host);e!=.None {
            at:=vcs.Workspace{root=root}
            return fail_error("init",e,&at)
        }
        defer client.project_close(p)
        fmt.printfln("%s is a Kai workspace: its files are commit %s.",root,client.commit_text(working_commit(p).id))
        if text:=client.gitignore_text(root);text!="" {fmt.println(text)}
        return 0
    }
    if e:=client.project_open(p,root,&s,a.host);e!=.None {
        fmt.eprintfln(vcs.PROGRAM+" %s: %s",verb,client.open_why(root,e))
        return 1
    }
    defer client.project_close(p)
    code:=cmd_project(verb,p,&t,&a)
    w:=&p.workspace
    if lost:=client.branch_lost_text(w);lost!="" {fmt.eprintfln(vcs.PROGRAM+": %s",lost)}
    if taken:=client.branches_taken_text(w);taken!="" {fmt.fprintln(said_to(&a),taken)}
    if code!=0 {return code}
    if w.waiting!="" {fmt.fprintfln(said_to(&a),"The files of the working copy are not all written: %s.",w.waiting)}
    switch verb {
    case "status","commit","publish","wip-push":
        if skipped:=client.skipped_text(w);skipped!="" && .Ignored not_in a.flags {fmt.fprintln(said_to(&a),skipped)}
    }
    return code
}

// Where a command says what a person reads: beside the one JSON document of --json, which stdout holds alone.
@(private)
said_to :: proc(a:^Args) -> ^os.File {return .Json in a.flags?os.stderr:os.stdout}

// Prints the report of a command given --json.
@(private)
print_report :: proc(report:any) -> int {
    text,e:=client.report_json(report)
    if e!=.None {
        fmt.eprintfln(vcs.PROGRAM+": %s",vcs.error_text(e))
        return 1
    }
    fmt.println(text)
    return 0
}

// Says a sentence, as a report under --json.
@(private)
print_said :: proc(a:^Args,said:string) -> int {
    if .Json in a.flags {return print_report(client.Said_Report{said})}
    fmt.println(said)
    return 0
}

// What a push or a pull moves: a line that redraws while it runs when out is
// a terminal, and a summary when it ends having moved something.
@(private)
Transfer :: struct {
    progress:remote.Progress,
    out:^os.File,
    what:string,
    started:time.Tick,
    stop:sync.Sema,
    live:^thread.Thread,
}

TRANSFER_EVERY :: 250*time.Millisecond

@(private)
transfer_start :: proc(x:^Transfer,what:string) {
    x.what,x.started=what,time.tick_now()
    if !os.is_tty(x.out) {return}
    x.live=thread.create_and_start_with_poly_data(x,proc(x:^Transfer) {
        defer vcs.thread_end()
        for !sync.sema_wait_with_timeout(&x.stop,TRANSFER_EVERY) {
            chunks,bytes,total:=sync.atomic_load(&x.progress.chunks),sync.atomic_load(&x.progress.bytes),sync.atomic_load(&x.progress.total)
            seconds:=time.duration_seconds(time.tick_since(x.started))
            fmt.fprintf(x.out,"\r%s: %.1f MB, %d/%d chunks, %.1f MB/s   ",x.what,f64(bytes)/MB,chunks,total,f64(bytes)/MB/max(seconds,1e-3))
        }
    })
}

@(private)
MB :: f64(1<<20)

@(private)
transfer_stop :: proc(x:^Transfer) {
    if x.live!=nil {
        sync.sema_post(&x.stop)
        thread.join(x.live)
        thread.destroy(x.live)
        fmt.fprint(x.out,"\r",strings.repeat(" ",72,context.temp_allocator),"\r",sep="")
    }
    seconds:=time.duration_seconds(time.tick_since(x.started))
    bytes:=sync.atomic_load(&x.progress.bytes)
    if bytes==0 {return}
    fmt.fprintfln(x.out,"moved %.1f MB in %.2f s (%.1f MB/s), %d chunks",f64(bytes)/MB,seconds,f64(bytes)/MB/max(seconds,1e-3),sync.atomic_load(&x.progress.chunks))
}

@(private)
fail_said :: proc(command:string,e:vcs.Error,why:string,w:^vcs.Workspace=nil) -> int {
    fmt.eprintfln(vcs.PROGRAM+" %s: %s",command,why!=""?why:vcs.workspace_why(w,e))
    return 1
}

// Reads team from its server, with the refs of its repositories when refs is
// set: what is shown after it is what the server holds now. When the server
// does not answer it says so, and what it said last is shown.
@(private)
team_fresh :: proc(t:^remote.Machine,id:vcs.Team_Id,refs:bool) {
    server,e:=remote.machine_server(t,id)
    if e!=.None {return}
    se:remote.Session
    if client.team_connect(t,id,&se)!=.None {
        fmt.eprintfln("%s; this is what it said last.",t.why)
        return
    }
    defer remote.session_close(&se)
    o,oe:=remote.machine_team_refresh(t,&se,id,server)
    if oe!=.None || !refs {return}
    for r in o.repos {remote.machine_refs_sync(t,&se,id,r.id)}
}

// kai clone <team> <repository> [folder]: a repository of a team into a
// new workspace on main, in folder or in one of the repository's name here.
// With a token (--token, or the environment's) this machine needs to be in no
// team: the token says which it opens.
@(private)
cmd_clone :: proc(t:^remote.Machine,a:^Args) -> int {
    positionals,only:=a.positionals[:],a.only[:]
    // What asks the server after this reads the token where a build machine keeps it.
    if a.token!="" && os.set_env(client.TOKEN_ENV,a.token)!=nil {
        fmt.eprintfln(vcs.PROGRAM+" clone: the token could not be used: set %s to it",client.TOKEN_ENV)
        return 1
    }
    team,oe:=client.team_find(t,positionals[0])
    if token,_:=os.lookup_env(client.TOKEN_ENV,context.temp_allocator);a.token!="" || (oe!=.None && token!="") {
        if _,te:=client.token_take(t,token);te!=.None {return fail_why("clone",t)}
        team,oe=client.team_find(t,positionals[0])
    }
    if oe!=.None {return fail_why("clone",t)}
    team_fresh(t,team,false)
    repo,re:=client.repo_find(t,team,positionals[1])
    if re!=.None {return fail_why("clone",t)}
    o,_,_:=remote.machine_team(t,team)
    root:=client.path_absolute(len(positionals)==3?positionals[2]:repo.name)
    x:=Transfer{out=os.stdout}
    transfer_start(&x,"cloning")
    _,e:=client.project_clone_folder(t.store,t,root,team,repo.id,a.host,&x.progress,only=only)
    transfer_stop(&x)
    if e!=.None {return fail_why("clone",t)}
    fmt.printfln("%s holds %s of %s's repository %s%s.",root,vcs.BRANCH_DEFAULT,o.name,positionals[1],len(only)>0?", the files of the paths it was given alone: "+vcs.PROGRAM+" only takes more":"")
    return 0
}

// Prunes the operation log of every repository of the store, gives up the
// fetched files past --cache-max and sweeps it.
@(private)
cmd_clean :: proc(s:^store.Store,t:^remote.Machine,cache:store.Cache_Policy,a:^Args) -> int {
    cleaned,pe:=client.clean(s,t,time.now()._nsec,cache,a.cache_max)
    if pe!=.None {return fail_error("clean",pe)}
    if .Json in a.flags {return print_report(client.clean_report(&cleaned))}
    result:=cleaned.swept
    if result.busy {
        fmt.println("Another process writes the store: the sweep runs again later.")
        return 0
    }
    if cleaned.evicted>0 {fmt.printfln("Gave up %d files of published versions no workspace holds on disk (%s): their servers hold them, and a switch or a restore brings them again.",cleaned.evicted,base.bytes_text(cleaned.evicted_bytes))}
    if cleaned.unasked>0 {fmt.printfln("The files of %d %s stay, whose server does not answer.",cleaned.unasked,cleaned.unasked==1?"repository":"repositories")}
    days:=vcs.OP_RETENTION/i64(24*time.Hour)
    if result.chunks==0 && result.packs==0 {
        fmt.printfln("Nothing to drop in %s: no operation older than %d days, no expired cache result and nothing unused.",s.root,days)
        return 0
    }
    fmt.printfln("Dropped %d unused chunks from %s: operations older than %d days, expired cache results and what only they held. %s freed. Undo does not go past them.",result.chunks,s.root,days,base.bytes_text(result.bytes+result.held))
    return 0
}

@(private)
fail_error :: proc(verb:string,e:vcs.Error,w:^vcs.Workspace=nil) -> int {
    fmt.eprintfln(vcs.PROGRAM+" %s: %s",verb,vcs.workspace_why(w,e))
    return 1
}

@(private)
fail_why :: proc(verb:string,t:^remote.Machine,e:=vcs.Error.None,w:^vcs.Workspace=nil) -> int {
    fmt.eprintfln(vcs.PROGRAM+" %s: %s",verb,t.why!=""?t.why:e!=.None?vcs.workspace_why(w,e):"it failed")
    return 1
}
