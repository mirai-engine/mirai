// The command line of Kai: every command over kai/client and, with serve, the
// server of kai/hub. The kai of its own (tools/kai) runs it over any folder; a
// program that embeds Kai runs it over its projects, with what a Setup brings.
package cli

import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import vcs "kai:kai"
import "kai:kai/client"
import "kai:kai/hub"
import "kai:kai/remote"
import "kai:std/base"
import "kai:store"

// What the program these commands run in brings to them.
Setup :: struct {
    host:client.Host,        // what it knows of its projects; none: any folder
    cache:store.Cache_Policy, // how `clean` keeps the caches of the machine's store; none: they stay whole
    serve:proc(store_root:string,args:[]string) -> int, // `serve` with the services it adds; nil: the server alone
}

// The kai of its own: the caches in the store of the machine are for the programs that fill them to expire.
SETUP :: Setup{}

// Runs a command of Kai (args[0]) and gives its exit code: the version control
// of a folder and the teams it is shared with on their servers, through
// kai/client as an editor does. A commit is named by @ (the working copy), @-
// (its parent), a branch, a shared branch, a person@device head or a prefix of
// its id.
run :: proc(args:[]string,setup:=SETUP) -> int {
    a:=&Args{host=setup.host}
    if len(args)==0 {return usage_refuse(a)}
    verb:=args[0]
    if verb=="help" || help_asked(args) {
        usage(a,os.stdout,verb)
        return 0
    }
    store_root,rest,store_ok:=store_take(args[1:])
    if !store_ok {say(a,os.stderr,"kai: --store needs the folder of a store");return 2}
    if verb=="serve" {return setup.serve!=nil?setup.serve(store_root,rest):hub.serve_command(rest,store_root)}
    if code:=args_read(verb,rest,a);code!=0 {return code}
    if code:=args_refuse(verb,a);code!=0 {return code}
    if store_root=="" {store_root=vcs.store_root(context.temp_allocator)}
    s,store_error:=store.open(store_root)
    if store_error!=.None {say(a,os.stderr,"kai: the store at %s does not open (%v): give another with --store",store_root,store_error);return 1}
    defer store.close(&s)
    t:remote.Machine
    if e:=remote.machine_open(&t,&s);e!=.None {return fail_why(a,verb,&t)}
    defer remote.machine_close(&t)
    switch verb {
    case "signup","login","approve","join","whoami","repos": return cmd_account(verb,&t,a)
    case "team": return cmd_team(&t,a)
    case "clean": return cmd_clean(&s,&t,setup.cache,a)
    case "clone": return cmd_clone(&t,a)
    }
    root:=client.path_absolute(a.folder)
    if !os.is_dir(root) {
        say(a,os.stderr,"kai: %s is no folder: give a project's with --project",root)
        return 2
    }
    if above:=client.workspace_over(root);above!="" && !client.project_exists(root) {
        say(a,os.stderr,"kai: %s is inside the workspace at %s: give that one with --project",root,above)
        return 2
    }
    // It lasts, so it takes no lock of the workspace: an editor or another command works there meanwhile.
    if verb=="watch" {return cmd_watch(&t,root,a)}
    p:=new(client.Project,context.temp_allocator)
    if verb=="init" {
        if home,e:=os.user_home_dir(context.temp_allocator);e==nil && home==root {
            say(a,os.stderr,"kai init: %s is your home folder: give the folder of one project with --project",root)
            return 2
        }
        if client.project_exists(root) {
            if e:=client.project_open(p,root,&s,a.host);e!=.Other_Store || .Reset not_in a.flags {
                client.project_close(p)
                say(a,os.stderr,"kai init: %s",e==.None?fmt.tprintf("%s is a workspace already",root):client.open_why(root,e,a.host))
                return 1
            }
            if !client.project_forget(root) {say(a,os.stderr,"kai init: the workspace of the other store at %s could not be removed",root);return 1}
        }
        if e:=client.project_create(p,root,&s,a.host);e!=.None {
            at:=vcs.Workspace{root=root}
            return fail_error(a,"init",e,&at)
        }
        defer client.project_close(p)
        fmt.printfln("%s is a Kai workspace: its files are commit %s.",root,client.commit_text(working_commit(p).id))
        if text:=client.gitignore_text(root);text!="" {fmt.println(text)}
        return 0
    }
    if e:=client.project_open(p,root,&s,a.host);e!=.None {
        say(a,os.stderr,"kai %s: %s",verb,client.open_why(root,e,a.host))
        return 1
    }
    defer client.project_close(p)
    code:=cmd_project(verb,p,&t,a)
    w:=&p.workspace
    if lost:=client.branch_lost_text(w);lost!="" {say(a,os.stderr,"kai: %s",lost)}
    if taken:=client.branches_taken_text(w);taken!="" {say(a,said_to(a),"%s",taken)}
    if code!=0 {return code}
    if w.waiting!="" {say(a,said_to(a),"The files of the working copy are not all written: %s.",w.waiting)}
    switch verb {
    case "status","commit","push":
        if skipped:=client.skipped_text(w);skipped!="" && .Ignored not_in a.flags {say(a,said_to(a),"%s",skipped)}
    }
    return code
}

// Where a command says what a person reads: beside the one JSON document of --json, which stdout holds alone.
@(private)
said_to :: proc(a:^Args) -> ^os.File {return .Json in a.flags?os.stderr:os.stdout}

// Prints a message, the commands it names as whoever runs this program types them (vcs.named).
@(private)
say :: proc(a:^Args,out:^os.File,format:string,args:..any) {
    fmt.fprintln(out,vcs.named(a.host.program,fmt.tprintf(format,..args)))
}

// Prints the report of a command given --json.
@(private)
print_report :: proc(report:any) -> int {
    text,e:=client.report_json(report)
    if e!=.None {
        fmt.eprintln(vcs.error_text(e))
        return 1
    }
    fmt.println(text)
    return 0
}

// Says a sentence, as a report under --json.
@(private)
print_said :: proc(a:^Args,said:string) -> int {
    if .Json in a.flags {return print_report(client.Said_Report{vcs.named(a.host.program,said)})}
    say(a,os.stdout,"%s",said)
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
fail_said :: proc(a:^Args,command:string,e:vcs.Error,why:string,w:^vcs.Workspace=nil) -> int {
    say(a,os.stderr,"kai %s: %s",command,why!=""?why:vcs.workspace_why(w,e))
    return 1
}

@(private)
refresh_account :: proc(t:^remote.Machine) -> vcs.Error {
    if t.user_id=={} {return client.resume(t)}
    se:remote.Session
    remote.machine_connect(t,&se) or_return
    defer remote.session_close(&se)
    return remote.machine_refresh(t,&se)
}

// A bare name searches the whole account. With two words, prefer a known
// repository and destination, otherwise try the owner and repository form.
@(private)
cmd_clone :: proc(t:^remote.Machine,a:^Args) -> int {
    args:=a.positionals[:]
    env,set:=os.lookup_env(client.TOKEN_ENV,context.temp_allocator)
    token:=a.token!=""?a.token:env
    if a.token!="" {
        if os.set_env(client.TOKEN_ENV,token)!=nil {return 1}
    }
    defer if a.token!="" {
        if set {os.set_env(client.TOKEN_ENV,env)} else {os.unset_env(client.TOKEN_ENV)}
    }
    if token!="" {
        if _,e:=client.token_take(t,token);e!=.None {return fail_why(a,"clone",t,e)}
    } else if t.user_id!={} {
        if e:=refresh_account(t);e!=.None {return fail_why(a,"clone",t,e)}
    } else if e:=client.resume(t);e!=.None {
        if e!=.Unauthorized {return fail_why(a,"clone",t,e)}
        t.why=""
        t.server=vcs.default_server(t.allocator)
    }
    owner,name,folder:="",args[0],""
    if len(args)>1 {folder=args[1]}
    if i:=strings.index_byte(name,'/');i>=0 {
        if i==0 || i+1==len(name) {return usage_refuse(a)}
        owner,name=name[:i],name[i+1:]
    } else if len(args)>=2 {
        _,e:=client.repo_find(t,"",name)
        if len(args)==3 || e!=.None {
            owner,name,folder=name,args[1],len(args)==3?args[2]:""
        }
    }
    owner=strings.trim_prefix(owner,"@")
    t.why=""
    repo,re:=client.repo_find(t,owner,name)
    if re!=.None && owner!="" && token=="" {
        se:remote.Session
        if e:=remote.machine_connect(t,&se);e!=.None {return fail_why(a,"clone",t,e)}
        defer remote.session_close(&se)
        if ids,e:=remote.repo_list(&se,owner);e==.None {
            for id in ids {remote.machine_repo_refresh(t,&se,id)}
            repo,re=client.repo_find(t,owner,name)
        }
    }
    if re!=.None {return fail_why(a,"clone",t,re)}
    t.why=""
    root:=client.path_absolute(folder!=""?folder:repo.name)
    x:=Transfer{out=os.stdout}
    transfer_start(&x,"cloning")
    _,e:=client.project_clone_folder(t.store,t,root,repo.id,a.host,&x.progress,only=a.only[:])
    transfer_stop(&x)
    if e!=.None {return fail_why(a,"clone",t,e)}
    fmt.printfln("Cloned %s/%s into %s.",client.owner_handle(t,&repo),repo.name,root)
    return 0
}

// Prunes the operation log of every repository of the store, gives up the
// fetched files past --cache-max and sweeps it.
@(private)
cmd_clean :: proc(s:^store.Store,t:^remote.Machine,cache:store.Cache_Policy,a:^Args) -> int {
    retired:=0
    if .Remote in a.flags {
        p:=new(client.Project,context.temp_allocator)
        root:=client.path_absolute(a.folder)
        if e:=client.project_open(p,root,s,a.host);e!=.None {return fail_error(a,"clean",e)}
        defer client.project_close(p)
        n,e:=client.heads_retire(p,t,len(a.positionals)==0?"all":a.positionals[0])
        if e!=.None {return fail_why(a,"clean",t,e)}
        retired=n
        if .Json not_in a.flags {fmt.printfln("Retired %d remote backups.",n)}
        if !a.cache_given {
            if .Json in a.flags {return print_report(struct {retired:int}{n})}
            return 0
        }
    }
    cleaned,pe:=client.clean(s,t,time.now()._nsec,cache,a.cache_max)
    if pe==.Corrupt {return fail_said(a,"clean",pe,"a record of the store does not read, as one a newer version wrote: what the store still needs is not known, so nothing was dropped. Update this program and clean again")}
    if pe!=.None {return fail_error(a,"clean",pe)}
    if .Json in a.flags {return print_report(client.clean_report(&cleaned,retired))}
    result:=cleaned.swept
    if result.busy {
        fmt.println("Another process writes the store: the sweep runs again later.")
        return 0
    }
    if cleaned.evicted>0 {fmt.printfln("Gave up %d files of pushed versions no workspace holds on disk (%s): their servers hold them, and a switch or a restore brings them again.",cleaned.evicted,base.bytes_text(cleaned.evicted_bytes))}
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
fail_error :: proc(a:^Args,verb:string,e:vcs.Error,w:^vcs.Workspace=nil) -> int {
    say(a,os.stderr,"kai %s: %s",verb,vcs.workspace_why(w,e))
    return 1
}

@(private)
fail_why :: proc(a:^Args,verb:string,t:^remote.Machine,e:=vcs.Error.None,w:^vcs.Workspace=nil) -> int {
    say(a,os.stderr,"kai %s: %s",verb,t.why!=""?t.why:e!=.None?vcs.workspace_why(w,e):"it failed")
    return 1
}
