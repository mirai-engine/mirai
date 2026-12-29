package cli

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time/timezone"
import vcs "kai:kai"
import "kai:kai/authority"
import "kai:kai/client"
import "kai:kai/remote"
import "kai:std/base"

// What a command does in the open workspace of a project.
@(private)
cmd_project :: proc(verb:string,p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    positionals:=a.positionals[:]
    explicit_remote:=len(positionals)>0 && strings.has_suffix(positionals[0],client.REMOTE_SUFFIX) &&
                     (verb=="diff" || verb=="restore" || verb=="switch" || verb=="merge" || verb=="revert")
    if verb=="status" || verb=="log" || verb=="branch" && len(positionals)==0 || explicit_remote {
        client.refresh(p,t)
        t.why=""
    }
    // Another device may have created the team since this one signed in.
    if verb=="push" && a.team!="" {
        if e:=refresh_account(t);e!=.None {return fail_why(a,verb,t,e)}
    }
    if .Wip in a.flags {return cmd_wip(verb,p,t,a)}
    switch verb {
    case "push","pull","lock","switch","merge","revert","restore","only": return cmd_server(verb,p,t,a)
    case "diff": return cmd_diff(p,t,a)
    case "resolve": return cmd_resolve(p,a)
    case "log": return cmd_log(p,t,a)
    case "access","members": return cmd_sharing(verb,p,t,a)
    case "proposal": return cmd_proposal(p,t,a)
    case "artifacts": return cmd_artifacts(p,t,a)
    }
    w:=&p.workspace
    switch verb {
    case "private":
        if len(positionals)==2 {
            edit:=positionals[0]=="add"?vcs.private_add:vcs.private_remove
            changed,e:=edit(w.root,positionals[1])
            if e!=.None {return fail_error(a,verb,e,w)}
            return print_said(a,changed?"Updated .kaiprivate.":".kaiprivate is unchanged.")
        }
        rules,valid:=vcs.private_load(w.root)
        if !valid {return fail_error(a,verb,rules.error,w)}
        files,e:=vcs.workspace_private_files(w,&rules)
        if e!=.None {return fail_error(a,verb,e,w)}
        report:struct {patterns,files:[]string}
        report.patterns=make([]string,len(rules.rules),context.temp_allocator)
        report.files=make([]string,len(files),context.temp_allocator)
        for r,i in rules.rules {report.patterns[i]=r.text}
        for f,i in files {report.files[i]=f.path}
        if .Json in a.flags {return print_report(report)}
        fmt.println("Patterns in .kaiprivate")
        for pattern in report.patterns {fmt.printfln("  %s",pattern)}
        fmt.printfln("Private files (%d)",len(files))
        for path in report.files {fmt.printfln("  %s",path)}
    case "status":
        if .Json in a.flags && .Ignored not_in a.flags {
            report,e:=client.status_report(p,t)
            if e!=.None {return fail_error(a,verb,e,w)}
            return print_report(report)
        }
        ignored:=make([dynamic]vcs.Ignored,context.temp_allocator)
        st:vcs.Status
        e:vcs.Error
        if .Ignored in a.flags {e=vcs.workspace_ignored(w,&ignored)} else {st,e=vcs.workspace_status(w,context.temp_allocator)}
        if e!=.None {
            say(a,os.stderr,"kai status: %s",vcs.workspace_why(w,e))
            return 1
        }
        if .Ignored in a.flags {
            if .Json in a.flags {
                report,_:=client.left_out_report(ignored[:])
                return print_report(report)
            }
            for x in ignored {
                fmt.printfln("  %s  %s",x.path,x.line>0?fmt.tprintf("%s line %d: %s",vcs.IGNORE_FILE,x.line,x.rule):x.rule)
            }
            return 0
        }
        c:=working_commit(p)
        on:=client.branch_current(w)
        say(a,os.stdout,"%s",on!=""?fmt.tprintf("On branch %s.",on):client.branch_none_text(w))
        fmt.printfln("Working copy %s %s",client.commit_text(c.id),description_line(c.description))
        rows:=make([dynamic]client.Changed,context.temp_allocator)
        if e:=client.changes(w,st.revision,&rows);e!=.None {return fail_error(a,verb,e,w)}
        changed_print(rows[:],"  ")
        if len(rows)==0 {fmt.println("  no changes")}
        if os.exists(client.path_join(w.root,vcs.PRIVATE_FILE)) {
            rules,valid:=vcs.private_load(w.root)
            if !valid {return fail_error(a,verb,rules.error,w)}
            files,fe:=vcs.workspace_private_files(w,&rules)
            if fe!=.None {return fail_error(a,verb,fe,w)}
            fmt.printfln("  %d private %s (.kaiprivate)",len(files),len(files)==1?"file":"files")
        }
        if st.conflicts>0 {say(a,os.stdout,"%s: kai resolve lists and settles what is in conflict",conflicts_text(int(st.conflicts)))}
        state:=client.project_sync_state(w.repo.s,t,w.root)
        devices_print(p,t,a,false)
        if on=="" && state.sync!=.Unlinked {break}
        switch state.sync {
        case .Unlinked: say(a,os.stdout,"Not pushed yet. Run kai push to share it.")
        case .Unpushed: say(a,os.stdout,"Nobody pushed %s yet: kai push does.",on)
        case .Synced: fmt.printfln("It is shared %s.",on)
        case .Ahead: say(a,os.stdout,"Ahead of shared %s: kai push shares it.",on)
        case .Behind: say(a,os.stdout,"Behind shared %s: kai pull takes it.",on)
        case .Diverged: say(a,os.stdout,"Shared %s moved and this has work of its own: kai pull takes it, then push.",on)
        }
    case "commit":
        if .Amend in a.flags {
            revision:vcs.Revision
            e:vcs.Error
            if len(positionals)==1 {
                revision,e=client.describe(p,t,positionals[0],a.message)
            } else {
                revision,e=client.amend(p,t,a.message)
            }
            if e!=.None {return fail_why(a,verb,t,e,w)}
            c,_:=vcs.commit_get(w.repo.s,revision,context.temp_allocator)
            return committed(p,t,a,revision,fmt.tprintf("%s %s",client.commit_text(c.id),description_line(c.description)))
        }
        if a.commit!="" {
            return cmd_split(p,t,a)
        }
        revision,e:=client.commit(p,t,a.message,positionals,nil)
        if e!=.None {return fail_why(a,verb,t,e,w)}
        c,_:=vcs.commit_get(w.repo.s,revision,context.temp_allocator)
        return committed(p,t,a,revision,client.committed_text(p,t,client.commit_text(c.id)))
    case "drop":
        said,e:=client.drop(p,t,positionals[0],nil)
        if e!=.None {return fail_why(a,verb,t,e,w)}
        say(a,os.stdout,"%s",said)
        backup(p,t,a)
    case "undo","redo":
        steps:=1
        if len(positionals)==1 {steps,_=strconv.parse_int(positionals[0])}
        done:client.Undone
        e:vcs.Error
        on:=strings.clone(client.branch_current(w),context.temp_allocator)
        if verb=="redo" {done,e=client.redo(w,steps,nil)} else {done,e=client.undo(w,t,steps,a.to,nil)}
        if e!=.None {
            say(a,os.stderr,"kai %s: %s",verb,client.undo_why(w,e,verb=="redo"))
            return 1
        }
        word:=verb=="redo"?"Redid":"Undid"
        if done.steps==1 {fmt.printfln("%s: %s.",word,done.last)} else {fmt.printfln("%s %d operations, down to: %s.",word,done.steps,done.last)}
        if verb=="undo" && done.changes {say(a,os.stdout,"The working copy has changes, which an undo keeps: kai restore @- drops them.")}
        if done.pushed {say(a,os.stdout,"A commit this took back is pushed: the server still holds it, and kai pull brings it again.")}
        if on!="" && client.branch_current(w)=="" {say(a,os.stdout,"%s",client.branch_none_text(w))}
    case "branch":
        if len(positionals)>0 {
            name:=positionals[0]
            if on:=.Protect in a.flags;on || .Unprotect in a.flags {
                e:vcs.Error
                if .Remote not_in a.flags {
                    if e=client.branch_protect(p,t,name,on);e!=.None {return fail_why(a,verb,t,e,w)}
                    if on {return print_said(a,fmt.tprintf("%s stays on this machine when main takes it in: kai branch %s --unprotect ends that, and kai branch %s --remote --protect keeps the server's copy.",name,name,name))}
                    return print_said(a,fmt.tprintf("%s goes from this machine when main takes it in.",name))
                }
                l:remote.Link
                if l,e=client.project_of(p,t);e==.None {e=client.team_branch_protect(t,l,name,on)}
                if e!=.None {return fail_why(a,verb,t,e,w)}
                if on {return print_said(a,fmt.tprintf("Remote %s stays when main takes it in, and nobody removes it, until an admin says --remote --unprotect.",name))}
                return print_said(a,fmt.tprintf("Remote %s goes when main takes it in.",name))
            }
            if .Remove in a.flags && .Remote in a.flags {
                l,e:=client.project_of(p,t)
                said:string
                if e==.None {said,e=client.team_branch_remove(w.repo.s,t,l,name,.Force in a.flags)}
                if e!=.None {return fail_why(a,verb,t,e,w)}
                return print_said(a,said)
            }
            if .Remove in a.flags {
                backup,e:=client.branch_remove(p,t,name)
                if e!=.None {return fail_why(a,verb,t,e,w)}
                return print_said(a,client.branch_removed_text(name,backup))
            }
            if .Close in a.flags {
                said,e:=client.branch_close(p,t,name)
                if e!=.None {return fail_why(a,verb,t,e,w)}
                return print_said(a,said)
            }
            if .Cow in a.flags {a.within=client.cow_workspace_path(w.repo.s,w.root,w.repo.id,name,a.host)}
            if a.within!="" {
                folder:=client.path_absolute(a.within)
                other:=new(client.Project,context.temp_allocator)
                if e:=client.project_workspace_add(other,folder,w.repo.s,w.root,&t.why,a.host,branch=name,t=t);e!=.None {return fail_why(a,verb,t,e)}
                defer client.project_close(other)
                return print_said(a,fmt.tprintf("%s is open in %s, its files cloned where the file system clones: kai branch %s --close ends that folder.",name,folder,name))
            }
            if e:=client.branch_new(p,t,name);e!=.None {return fail_why(a,verb,t,e,w)}
            return print_said(a,fmt.tprintf("On branch %s: a commit here moves it.",name))
        }
        if _,e:=client.snapshot(w);e!=.None {return fail_error(a,verb,e,w)}
        if .Json in a.flags {
            report,e:=client.branch_report(p,t)
            if e!=.None {return fail_error(a,verb,e,w)}
            return print_report(report)
        }
        own:=make([dynamic]client.Branch_View,context.temp_allocator)
        if e:=client.branches(w,&own);e!=.None {return fail_error(a,verb,e,w)}
        list:=make([dynamic]client.Shared_Branch,context.temp_allocator)
        _,linked:=remote.machine_link_of(t,w.repo.id)
        if linked {
            if e:=client.branches_shared(p,t,&list);e!=.None {return fail_error(a,verb,e,w)}
        }
        shared:=make(map[string]client.Shared_Branch,context.temp_allocator)
        for b in list {if b.by=={} {shared[b.name]=b}}
        for b in own {
            fmt.printf("%s %s",b.current?"*":" ",b.name)
            switch {
            case b.sides>1: fmt.printf(" (two workspaces moved it apart: kai switch %s merges its %d sides)",b.name,b.sides)
            case b.commit=="": fmt.print(" (no commit yet)")
            case: fmt.printf(" %s",b.commit)
            }
            if linked {
                if other,ok:=shared[b.name];ok {
                    fmt.printf(" (%s)",client.branch_relation(&w.repo,b.at,other.target))
                    if other.protected {fmt.print(" (remote protected)")}
                    delete_key(&shared,b.name)
                } else {fmt.print(" (local only)")}
            }
            if b.protected {fmt.print(" (protected)")}
            if b.folder!="" {fmt.printf(" (open in %s)",b.folder)}
            fmt.println()
        }
        if client.branch_current(w)=="" {say(a,os.stdout,"%s",client.branch_none_text(w))}
        for b in list {
            if b.by=={} && b.name not_in shared {continue}
            id:="(not here yet: kai pull brings it)"
            if c,e:=vcs.commit_get(w.repo.s,b.target,context.temp_allocator);e==.None && b.here {id=client.commit_text(c.id)}
            fmt.printfln("  %s %s (%s)",b.name,id,b.by!={}?"backed up":b.protected?"remote only, protected":"remote only")
        }
    }
    return 0
}

// The commit text names: false, with why said, when it names none.
@(private)
commit_find :: proc(p:^client.Project,t:^remote.Machine,a:^Args,verb,text:string) -> (revision:vcs.Revision,ok:bool) {
    e:vcs.Error
    if revision,e=client.revision_resolve(p,t,text);e!=.None {
        say(a,os.stderr,"kai %s: %s",verb,t.why)
        return
    }
    return revision,true
}

@(private)
changed_print :: proc(rows:[]client.Changed,indent:string) {
    for x in rows {
        if x.mark=='R' {fmt.printfln("%sR %s -> %s",indent,x.from,x.path)} else {fmt.printfln("%s%c %s",indent,x.mark,x.path)}
    }
}

// kai log: the visible commits as a graph, newest first, each with who
// wrote it and when in this machine's time; with --ops the operations, which
// undo --to takes; of a path, those that touched it, under the name it had.
@(private)
cmd_log :: proc(p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    w:=&p.workspace
    if _,e:=client.snapshot(w);e!=.None {return fail_error(a,"log",e,w)}
    region,_:=timezone.region_load("local",context.temp_allocator)
    if .Backups in a.flags {return cmd_backups(p,t,a)}
    if .Json not_in a.flags {devices_print(p,t,a,true)}
    if .Pushed in a.flags {
        list:=make([dynamic]client.Move_View,context.temp_allocator)
        if client.moves(p,t,len(a.positionals)==1?a.positionals[0]:"",&list)!=.None {return fail_why(a,"log",t)}
        if .Json in a.flags {return print_report(client.moves_report(list[:min(len(list),a.limit)]))}
        words:=[authority.Move_Why]string{.Publish="pushed",.Create="made",.Obliterate="obliterated",.Merge="merged into main"}
        for m in list[:min(len(list),a.limit)] {
            fmt.printfln("%s %s %s by %s %s%s %s",m.branch,m.commit,words[m.why],m.by,client.when_text(m.at,region),m.from!=""?fmt.tprintf(" (was %s)",m.from):"",m.description)
        }
        if len(list)==0 {fmt.println("nobody pushed yet")}
        return 0
    }
    if .Ops in a.flags {
        rows:=make([dynamic]vcs.Op_Row,context.temp_allocator)
        if e:=vcs.op_log(&w.repo,a.limit,&rows,context.temp_allocator);e!=.None {return fail_error(a,"log",e)}
        if .Json in a.flags {return print_report(client.operations_report(rows[:]))}
        for row,i in rows {
            address:=row.address
            say(a,os.stdout,"%s %s %s %s%s",i==0?"@":"o",client.hex(address[:client.COMMIT_TEXT/2]),client.when_text(row.op.time,region),row.op.description,row.undone?" (undone: kai redo does it again)":"")
        }
        return 0
    }
    path:=len(a.positionals)==1?project_path(p,a.positionals[0]):""
    rows:=make([dynamic]client.Log_Row,context.temp_allocator)
    if e:=client.log(w,t,a.limit,&rows,path=path);e!=.None {return fail_error(a,"log",e,w)}
    if path!="" && len(rows)==0 {
        say(a,os.stderr,"kai log: no commit here touched %q: give the path of a file or a folder from the project's folder",path)
        return 1
    }
    if .Json in a.flags {
        report,e:=client.log_report(p,t,a.limit,path)
        if e!=.None {return fail_error(a,"log",e,w)}
        return print_report(report)
    }
    columns:=make([dynamic]vcs.Revision,context.temp_allocator)
    for row in rows {
        at,waited:=slice.linear_search(columns[:],row.revision)
        if !waited {
            at=len(columns)
            append(&columns,row.revision)
        }
        for _,k in columns {fmt.print(k==at?(row.working?"@ ":"o "):"| ")}
        fmt.printf("%s %s %s",client.commit_text(row.commit.id),row.author,client.when_text(row.commit.written,region))
        for b in row.branches {fmt.printf(" [%s]",b)}
        if row.conflicts>0 {fmt.printf(" (%d in conflict)",row.conflicts)}
        if len(row.commit.coauthors)>0 {fmt.printf(" +%d authors",len(row.commit.coauthors))}
        if row.path!=path {fmt.printf(" (as %s)",row.path)}
        fmt.printfln(" %s",description_line(row.commit.description))
        // The column goes on to the first parent; another parent takes one beside it, and a parent a column waits for already joins it.
        edge:=""
        ordered_remove(&columns,at)
        added:=0
        for parent in row.parents {
            if slice.contains(columns[:],parent) {
                if added==0 {edge="|/"}
                continue
            }
            inject_at(&columns,at+added,parent)
            added+=1
            if added>1 {edge="|\\"}
        }
        if edge!="" {
            for _ in 0..<at {fmt.print("| ")}
            fmt.println(edge)
        }
    }
    return 0
}

// kai resolve: the conflicts of the working copy and, of an asset, its
// fields; a file takes a side whole, theirs field by field, or is settled as
// it was edited.
@(private)
cmd_resolve :: proc(p:^client.Project,a:^Args) -> int {
    ask:=client.Resolve{theirs=a.picks[:],mark=.Mark in a.flags,all=.All in a.flags}
    if .Ours in a.flags {ask.whole=.Ours}
    if .Theirs in a.flags {ask.whole=.Theirs}
    if len(a.positionals)==1 {ask.file=project_path(p,a.positionals[0])}
    list:=make([dynamic]client.Conflict_View,context.temp_allocator)
    why:string
    resolved,e:=client.resolve(&p.workspace,p.host,ask,&list,&why)
    left:=len(list)==0?"no file is in conflict now":conflicts_text(len(list))
    switch {
    case e!=.None: return fail_said(a,"resolve",e,why)
    case ask.all: fmt.printfln("%d files resolved as %s; %s.",resolved,ask.whole==.Ours?"ours":"theirs",left)
    case resolved>0: fmt.printfln("%s is resolved; %s.",ask.file,left)
    case len(list)==0: fmt.println("No conflicts in the working copy.")
    }
    if resolved>0 || ask.all {return 0}
    for c in list {
        fmt.printfln("%s%s",c.path,c.asset?fmt.tprintf(" (asset, %d fields)",len(c.fields)):" (resolves whole: --ours, --theirs, or edit it until no marker line is left; --mark takes it as it is)")
        for f in c.fields {
            switch f.kind {
            case .Value: fmt.printfln("  %s\n    ours:   %s\n    theirs: %s",f.path,f.ours,f.theirs)
            case .Removed: fmt.printfln("  %s %s\n    ours %s it, theirs %s it",f.path,f.name,f.ours_has?"keeps":"removed",f.theirs_has?"keeps":"removed")
            case .Table: fmt.printfln("  %s\n    both changed the table %s, which takes one side whole",f.path,f.table)
            }
        }
    }
    return 0
}

// kai push, pull, lock, switch, merge, restore and only: what may ask the team's
// server of a workspace.
@(private)
cmd_server :: proc(verb:string,p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    w:=&p.workspace
    positionals:=a.positionals[:]
    x:=Transfer{out=said_to(a)}
    switch verb {
    case "push":
        options:=client.Push_Options{closing=a.message,retry=.Retry in a.flags}
        options.public=.Public in a.flags
        if a.team!="" {
            e:vcs.Error
            if options.team,e=client.team_find(t,a.team);e!=.None {return fail_why(a,verb,t)}
        }
        _,linked:=remote.machine_link_of(t,w.repo.id)
        transfer_start(&x,"pushing")
        revision,pushed,e:=client.push(p,t,options,nil,&x.progress)
        transfer_stop(&x)
        // Said also when the rest of the push failed: the repository is there.
        if !linked {if said:=first_push_text(p,t);said!="" {fmt.fprintln(e!=.None?os.stderr:said_to(a),said)}}
        if e!=.None {return fail_why(a,verb,t,e,w)}
        c,_:=vcs.commit_get(w.repo.s,revision,context.temp_allocator)
        if .Json in a.flags {return print_report(client.sent_report(p,revision,pushed))}
        say(a,os.stdout,"%s",client.push_text(client.commit_text(c.id),pushed))
    case "pull":
        transfer_start(&x,"pulling")
        pulled,e:=client.pull(p,t,len(positionals)==1?positionals[0]:"",nil,&x.progress)
        transfer_stop(&x)
        if e!=.None {return fail_why(a,verb,t,e,w)}
        if .Json in a.flags {
            for path in w.left {fmt.eprintfln("%s was permanently removed by admin: it is left off the disk.",path)}
            return print_report(client.pull_report(p,pulled))
        }
        if pulled.offline {fmt.printfln("The server does not answer: this is %s as the last pull brought it.",pulled.name)}
        c,_:=vcs.commit_get(w.repo.s,pulled.revision,context.temp_allocator)
        switch {
        case pulled.conflicts>0 && t.why!="": say(a,os.stdout,"%s",t.why)
        case pulled.up_to_date: fmt.printfln("The working copy holds %s already.",pulled.name)
        case pulled.conflicts>0: say(a,os.stdout,"Working copy %s takes %s; %s: kai resolve lists and settles what is in conflict.",client.commit_text(c.id),pulled.name,conflicts_text(int(pulled.conflicts)))
        case: fmt.printfln("Working copy %s takes %s.",client.commit_text(c.id),pulled.name)
        }
    case "switch":
        name_fresh(p,t,positionals[0])
        plan,pe:=client.switch_plan(p,t,positionals[0])
        if pe!=.None {return fail_why(a,verb,t,pe,w)}
        transfer_start(&x,"bringing files")
        done,e:=client.switch_to(p,t,plan,nil,&x.progress)
        transfer_stop(&x)
        if e!=.None {return fail_why(a,verb,t,e,w)}
        say(a,os.stdout,"%s",client.switched_text(p,plan,done))
        c,_:=vcs.commit_get(w.repo.s,done.revision,context.temp_allocator)
        totals,_:=vcs.tree_totals(w.repo.s,c.tree)
        if totals.conflicts>0 {say(a,os.stdout,"%s: kai resolve lists and settles what is in conflict.",conflicts_text(int(totals.conflicts)))}
    case "merge":
        name_fresh(p,t,positionals[0])
        transfer_start(&x,"bringing files")
        taken,e:=client.merge(p,t,positionals[0],nil,&x.progress)
        transfer_stop(&x)
        if e!=.None {return fail_why(a,verb,t,e,w)}
        say(a,os.stdout,"%s",client.taken_text(p,taken))
    case "revert":
        transfer_start(&x,"bringing files")
        taken,e:=client.revert(p,t,positionals[0],nil,&x.progress)
        transfer_stop(&x)
        if e!=.None {return fail_why(a,verb,t,e,w)}
        say(a,os.stdout,"%s",client.taken_text(p,taken))
    case "restore":
        from,ok:=commit_find(p,t,a,verb,positionals[0])
        if !ok {return 1}
        paths:=make([dynamic]string,context.temp_allocator)
        for text in positionals[1:] {append(&paths,project_path(p,text))}
        transfer_start(&x,"bringing files")
        e:=client.files_ensure(p,t,from,&x.progress)
        transfer_stop(&x)
        if e!=.None {return fail_why(a,verb,t,e,w)}
        changed:=make([dynamic]string,context.temp_allocator)
        refused:string
        if e:=client.restore(w,from,paths[:],&changed,&refused);e!=.None {return fail_said(a,"restore",e,refused,w)}
        fmt.printfln("%d files written as %s has them.",len(changed),positionals[0])
    case "lock":
        paths:=make([dynamic]string,context.temp_allocator)
        for text in positionals {append(&paths,project_path(p,text))}
        if .Release in a.flags {
            released,e:=client.unlock(p,t,paths[:],.Force in a.flags)
            if e!=.None {return fail_why(a,verb,t)}
            fmt.printfln("%d locks released.",released)
            return 0
        }
        for path in paths {
            if _,e:=client.lock(p,t,path,.Force in a.flags);e!=.None {return fail_why(a,verb,t)}
            say(a,os.stdout,"You locked %s: nobody else pushes it until your push of it to main releases it, or kai lock --release.",path)
        }
        if len(paths)>0 {return 0}
        list:=make([dynamic]client.Lock_View,context.temp_allocator)
        if client.locks(p,t,&list)!=.None {return fail_why(a,verb,t)}
        for l in list {fmt.printfln("%s %s%s%s",l.path,l.protected?"protected: ":"",l.holder,l.mine?" (you)":"")}
        if len(list)==0 {fmt.println("no locks")}
    case "only":
        if .Drop_Unused in a.flags {
            dropped,e:=client.only_drop(p,t)
            if e!=.None {return fail_why(a,verb,t,e,w)}
            fmt.printfln("%d files the list leaves out left the disk; their entries stay.",dropped)
            return 0
        }
        paths:=make([dynamic]string,context.temp_allocator)
        for text in positionals {append(&paths,project_path(p,text))}
        transfer_start(&x,"bringing files")
        written,e:=client.only_set(p,t,paths[:],&x.progress)
        transfer_stop(&x)
        if e!=.None {return fail_why(a,verb,t,e,w)}
        if len(paths)==0 {
            fmt.printfln("The workspace holds every file: %d came to disk.",written)
        } else {
            say(a,os.stdout,"The workspace holds %s and the manifest: %d files came to disk; kai only --drop-unused takes off the rest.",strings.join(paths[:],", ",context.temp_allocator),written)
        }
    }
    for path in w.left {fmt.printfln("%s was permanently removed by admin: it is left off the disk.",path)}
    return 0
}

// kai diff: what a commit did to its files, the working copy's when
// none is named: the lines of a text, the rows and fields of an asset, the
// sizes of anything else; --stat counts them only. The first argument is the
// commit when it names one, else a path like the rest: a file or a folder of
// the project, or one the commit touched.
@(private)
cmd_diff :: proc(p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    w:=&p.workspace
    if _,e:=client.snapshot(w);e!=.None {return fail_error(a,"diff",e,w)}
    target:=vcs.repo_working(&w.repo)
    paths:=a.positionals[:]
    if len(paths)>0 {
        if r,e:=client.revision_resolve(p,t,paths[0]);e==.None {target,paths=r,paths[1:]}
    }
    rows:=make([dynamic]client.Changed,context.temp_allocator)
    entries:[]vcs.Diff
    if e:=client.changes(w,target,&rows,entries=&entries);e!=.None {return fail_error(a,"diff",e,w)}
    picks:=make([]string,len(paths),context.temp_allocator)
    for text,i in paths {
        picks[i]=project_path(p,text)
        named:=vcs.path_valid(picks[i]) && os.exists(client.path_join(w.root,picks[i]))
        for x in rows {named||=vcs.path_under(x.path,picks[i])}
        if !named {
            if i>0 || len(paths)<len(a.positionals) {
                say(a,os.stderr,"kai diff: %q names no file or folder the project holds or the commit touched: give a path from the project's folder",text)
            } else {
                say(a,os.stderr,"kai diff: %q names no commit, and no file or folder the project holds or the commit touched: give @, @-, a branch, at least %d digits of a commit id, or a path from the project's folder",text,client.COMMIT_TEXT_MIN)
            }
            return 1
        }
    }
    c,_:=vcs.commit_get(w.repo.s,target,context.temp_allocator)
    if .Stat not_in a.flags {
        // The bytes of a commit this machine never stood on come first, when its team's server answers.
        client.files_ensure(p,t,target)
        for parent in c.parents {client.files_ensure(p,t,parent)}
    }
    marks:=client.DETAIL_MARKS
    outer:=context.temp_allocator
    report:=make([dynamic]client.File_Report,outer)
    scratch:virtual.Arena
    defer virtual.arena_destroy(&scratch)
    for x in rows {
        picked:=len(picks)==0
        for path in picks {picked||=vcs.path_under(x.path,path)}
        if !picked {continue}
        // Only the JSON report outlives this file's bytes and driver scratch.
        context.temp_allocator=virtual.arena_allocator(&scratch)
        defer virtual.arena_free_all(&scratch)
        d:client.File_Detail
        e:=x.mark=='R'?vcs.Error.Invalid_Argument:client.diff_detail(w,entries,x.path,&d,host=p.host,stat=.Stat in a.flags)
        if .Json in a.flags {
            append(&report,e==.None?client.file_detail_report(x,&d,.Stat not_in a.flags,outer):client.file_report(x))
            continue
        }
        counts:=""
        #partial switch e {
        case .None:
            switch d.kind {
            case .Text: counts=fmt.tprintf(" +%d -%d",d.added,d.removed)
            case .Asset: counts=fmt.tprintf(" +%d -%d ~%d",d.added,d.removed,d.changed)
            case .Binary,.Oversized: counts=fmt.tprintf(" %d -> %d bytes",d.before,d.after)
            }
        case .Missing: counts=" (its bytes are on the server, which does not answer)"
        }
        if x.mark=='R' {fmt.printfln("R %s -> %s",x.from,x.path)} else {fmt.printfln("%c %s%s",x.mark,x.path,counts)}
        if .Stat in a.flags || e!=.None {continue}
        for row in d.rows {
            if row.kind==.Fold {fmt.printfln("  ... %d lines",row.skipped)} else {fmt.printfln("  %s %s",marks[row.kind],row.text)}
        }
        if d.cut>0 {fmt.printfln("  ... %d more rows",d.cut)}
    }
    if .Json in a.flags {return print_report(client.Diff_Report{client.commit_text(c.id),client.hex(target[:]),report[:]})}
    return 0
}

// The path of a project's file or folder as Kai names it: relative to the
// project's root, with forward slashes.
@(private)
project_path :: proc(p:^client.Project,text:string) -> string {
    path,_:=strings.replace_all(text,"\\","/",context.temp_allocator)
    root,_:=strings.replace_all(p.workspace.root,"\\","/",context.temp_allocator)
    if strings.has_prefix(path,root) && len(path)>len(root) && path[len(root)]=='/' {path=path[len(root)+1:]}
    for strings.has_prefix(path,"./") {path=path[2:]}
    return strings.trim_right(path,"/")
}

@(private)
conflicts_text :: proc(n:int) -> string {
    return n==1?"1 file is in conflict":fmt.tprintf("%d files are in conflict",n)
}

// Asks the server again when nothing here is named name: a branch may
// be newer than what this machine was told.
@(private)
name_fresh :: proc(p:^client.Project,t:^remote.Machine,name:string) {
    if strings.has_suffix(name,client.REMOTE_SUFFIX) || vcs.view_branch(&p.workspace.repo.view,name)!=nil {return}
    if _,e:=client.revision_resolve(p,t,name);e==.None {return}
    client.refresh(p,t)
}

// Says a commit was made and backs it up.
@(private)
committed :: proc(p:^client.Project,t:^remote.Machine,a:^Args,revision:vcs.Revision,said:string,rest:="") -> int {
    if .Json not_in a.flags {say(a,os.stdout,"%s",said)}
    sent,waits:=backup(p,t,a)
    if .Json not_in a.flags {return 0}
    report,e:=client.commit_report(p,t,revision)
    if e!=.None {return fail_error(a,"commit",e)}
    return print_report(client.Commit_Done_Report{report.commit,report.revision,report.description,client.branch_current(&p.workspace),rest,sent,waits})
}

// Sends the commits the server does not keep yet, those of branches
// left behind too, one line each. What was done stands whatever it answers.
// waits: why one stays here, "" when none does.
@(private)
backup :: proc(p:^client.Project,t:^remote.Machine,a:^Args) -> (reports:[]client.Sent_Report,waits:string) {
    w:=&p.workspace
    out:=said_to(a)
    list:=make([dynamic]client.Sent_Report,context.temp_allocator)
    sent:vcs.Revision
    for {
        l,pending:=client.backup_pending(w.repo.s,t,w.root) or_break
        if pending==sent {break}
        sent=pending
        x:=Transfer{out=out}
        transfer_start(&x,"backing up")
        pushed,be:=client.backup(w.repo.s,t,l,pending,&x.progress,within=client.BACKUP_WAIT)
        transfer_stop(&x)
        #partial switch be {
        case .None:
            append(&list,client.sent_report(p,pending,pushed))
            say(a,out,"%s",client.backup_text(pushed))
            continue
        case .Invalid_Argument: say(a,out,"Not backed up: %s.",t.why)
        case: say(a,out,"Not backed up yet: %s. It goes up with the next commit or push.",t.why)
        }
        waits=t.why
        break
    }
    return list[:],waits
}

// Splits the commit --split names by the paths given: the first keeps them.
@(private)
cmd_split :: proc(p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    w:=&p.workspace
    paths:=a.positionals[:]
    description:Maybe(string)
    if a.message!="" {description=a.message}
    refused:string
    first,second,e:=client.split(p,t,a.commit,paths,description,&refused)
    if e==.Invalid_Argument && refused!="" {say(a,os.stderr,"kai commit: %s",refused);return 1}
    if e!=.None {return fail_error(a,"commit",e,w)}
    kept,_:=vcs.commit_get(w.repo.s,first,context.temp_allocator)
    rest,_:=vcs.commit_get(w.repo.s,second,context.temp_allocator)
    return committed(p,t,a,first,fmt.tprintf("%s %s keeps %d paths; %s holds the rest.",client.commit_text(kept.id),description_line(kept.description),len(paths),client.commit_text(rest.id)),client.commit_text(rest.id))
}

@(private)
cmd_backups :: proc(p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    list:=make([dynamic]client.Head_View,context.temp_allocator)
    if e:=client.heads(p,t,&list);e!=.None {return fail_why(a,"log",t,e,&p.workspace)}
    slice.reverse(list[:])
    if len(list)>a.limit {resize(&list,a.limit)}
    if .Json in a.flags {return print_report(client.heads_report(list[:]))}
    region,_:=timezone.region_load("local",context.temp_allocator)
    left:=0
    for h in list {
        left+=int(h.abandoned)
        fmt.printfln("%s %s%s %s",h.commit,client.when_text(h.at,region),h.abandoned?" (abandoned)":"",description_line(h.description))
    }
    if len(list)==0 {fmt.println("The server keeps no head of this device: its branches hold every commit it has.")}
    if left>0 {say(a,os.stdout,"%d abandoned: kai clean --remote ends them on the server.",left)}
    return 0
}

// Where a first push shared the project; "" while it is in no repository.
@(private)
first_push_text :: proc(p:^client.Project,t:^remote.Machine) -> string {
    l,linked:=remote.machine_link_of(t,p.workspace.repo.id)
    x,e:=remote.machine_repo(t,l.repo)
    if !linked || e!=.None {return ""}
    return fmt.tprintf("Repository: %s/%s (%s) on %s",client.owner_handle(t,&x),x.name,x.visibility==.Public?"public":"private",remote.server_host(l.server))
}

// kai push --wip, kai pull --wip: what is not committed, kept on the server
// and taken from it into the working copy of another machine.
@(private)
cmd_wip :: proc(verb:string,p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    w:=&p.workspace
    x:=Transfer{out=said_to(a)}
    if verb=="push" {
        transfer_start(&x,"backing up")
        revision,pushed,e:=client.wip_push(p,t,&x.progress)
        transfer_stop(&x)
        if e!=.None {return fail_why(a,verb,t,e,w)}
        if .Json in a.flags {return print_report(client.sent_report(p,revision,pushed))}
        switch {
        case revision=={} && pushed.ended>0: fmt.println("The working copy has no changes: what this machine had backed up of it before ended on the server.")
        case revision=={} && pushed.left>0: fmt.println("The working copy has no changes: there is nothing to back up.")
        case revision=={}: fmt.println("The working copy has no changes: there is nothing to back up, and the server keeps none of it.")
        case: say(a,os.stdout,"%s Nothing was committed: kai pull --wip %s takes the changes on another machine.",client.backup_text(pushed),t.device)
        }
        if pushed.left>0 {say(a,os.stdout,"The server still keeps %d older %s of other changes of this machine: kai log --backups lists them.",pushed.left,pushed.left==1?"backup":"backups")}
        return 0
    }
    name:=len(a.positionals)>0?a.positionals[0]:""
    transfer_start(&x,"bringing")
    pulled,e:=client.wip_pull(p,t,name,nil,&x.progress)
    transfer_stop(&x)
    if e!=.None {return fail_why(a,verb,t,e,w)}
    name=pulled.name
    if .Json in a.flags {return print_report(client.pull_report(p,pulled))}
    switch {
    case pulled.up_to_date: fmt.printfln("The working copy holds what %s had not committed already.",name)
    case pulled.conflicts>0: say(a,os.stdout,"Took what %s had not committed: %s. kai resolve lists and settles what is, and kai undo takes it all back.",name,conflicts_text(int(pulled.conflicts)))
    case: say(a,os.stdout,"Took what %s had not committed into the working copy: kai undo takes it back.",name)
    }
    return 0
}

// kai watch: a line for each thing that moves in the repository of the project
// at root on its team's server, until it is stopped or, with --once, the first.
@(private)
cmd_watch :: proc(t:^remote.Machine,root:string,a:^Args) -> int {
    told :: proc(user:rawptr,x:client.Watch_Report) {
        if .Json in (^Args)(user).flags {
            print_report(x)
            return
        }
        switch x.event {
        case "branch": if x.commit=="" {fmt.printfln("%s was removed",x.name)} else {fmt.printfln("%s is at %s%s",x.name,x.commit,x.by!=""?fmt.tprintf(", by %s",x.by):"")}
        case "backed_up": fmt.printfln("backed up %s",x.commit)
        case "backup": fmt.printfln("%s backed up %s",x.name,x.commit)
        case "locks": fmt.println("the locks changed")
        case "team": fmt.println("the team changed")
        case "sessions": fmt.println("the live sessions changed")
        case "presence": fmt.printfln("%s came or went",x.name)
        case "reconnected": fmt.println("the server answers again")
        }
    }
    repo,_:=vcs.workspace_repo_of(root)
    l,e:=client.repo_link_of(repo,t,root,a.host)
    if e==.None {e=client.watch(t,l,.Once in a.flags,told,a,root=root)}
    if e!=.None {return fail_why(a,"watch",t,e)}
    return 0
}

// kai artifacts: the builds of the repository's commits its server lists.
@(private)
cmd_artifacts :: proc(p:^client.Project,t:^remote.Machine,a:^Args) -> int {
    positionals:=a.positionals[:]
    w:=&p.workspace
    name:=a.label!=""?fmt.tprintf("%s (%s)",a.platform,a.label):a.platform
    switch len(positionals)>0?positionals[0]:"list" {
    case "record":
        made,e:=client.artifact_record(p,t,positionals[1],positionals[2],a.platform,a.label,u16(a.keep),u16(a.keep_days))
        if e!=.None {return fail_why(a,"artifacts",t,e,w)}
        return print_said(a,fmt.tprintf("Recorded the %s build of %s: %s, BLAKE3 %s.",name,positionals[1],base.bytes_text(made.size),client.hex(made.digest[:])))
    case "drop":
        dropped,e:=client.artifact_drop(p,t,positionals[1],a.platform,a.label)
        if e!=.None {return fail_why(a,"artifacts",t,e,w)}
        if !dropped {
            say(a,os.stderr,"kai artifacts: no %s build of %s is recorded: kai artifacts lists them",name,positionals[1])
            return 1
        }
        return print_said(a,fmt.tprintf("The %s build of %s is recorded no more.",name,positionals[1]))
    case "list":
        list:=make([dynamic]client.Artifact_View,context.temp_allocator)
        if e:=client.artifacts(p,t,len(positionals)==2?positionals[1]:"",a.platform,a.label,&list);e!=.None {return fail_why(a,"artifacts",t,e,w)}
        if .Json in a.flags {return print_report(client.artifacts_report(list[:]))}
        region,_:=timezone.region_load("local",context.temp_allocator)
        for x in list {fmt.printfln("%s %s%s %s %s by %s %s",x.commit,x.platform,x.label!=""?fmt.tprintf(" (%s)",x.label):"",base.bytes_text(x.size),x.digest,x.by,client.when_text(x.at,region))}
        if len(list)==0 {fmt.println("No build is recorded.")}
    }
    return 0
}

@(private)
working_commit :: proc(p:^client.Project) -> vcs.Commit {
    c,_:=vcs.commit_get(p.workspace.repo.s,vcs.repo_working(&p.workspace.repo),context.temp_allocator)
    return c
}

@(private)
description_line :: proc(text:string) -> string {
    if text=="" {return "(no description)"}
    line:=text
    if cut:=strings.index_byte(line,'\n');cut>=0 {line=line[:cut]}
    return line
}

@(private)
devices_print :: proc(p:^client.Project,t:^remote.Machine,a:^Args,log:bool) {
    work:=client.own_device_work(p,t)
    if len(work)==0 {return}
    if log {fmt.println("Other devices (unpushed):")}
    count:=0
    for x in work {count+=int(x.commits>0)}
    on:=client.branch_current(&p.workspace)
    for x in work {
        if x.commits>0 {
            which:=count>1?fmt.tprintf(" %s",x.device):""
            say(a,os.stdout,"%s has %d unpushed %s on %s: kai pull%s takes %s.",x.device,x.commits,x.commits==1?"commit":"commits",on,which,x.commits==1?"it":"them")
        }
        if x.wip!={} {say(a,os.stdout,"%s has uncommitted work: kai pull --wip %s takes it.",x.device,x.device)}
    }
}
