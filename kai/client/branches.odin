package client

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:store"
import vcs "mirai:kai"

// The branches of a project. A workspace is on one, main at first, and its
// commits move it along (vcs.commit_new); one is open in one workspace of the
// repository at a time. A name is this machine's branch when it has one, else
// the one on the server, and <name>@remote is always the shared one. Nothing
// moves one to the other but a merge (pull) and a push, which only moves
// forward, so neither drops a commit.

REMOTE_SUFFIX :: "@remote" // after a name: the branch on the server

// A branch of the repository, as a list shows it.
Branch_View :: struct {
    name:string,
    at:vcs.Revision, // where it stands; zero before its first commit and in conflict
    commit:string,   // the id of that commit, as it is shown
    current:bool,    // this workspace is on it
    folder:string,   // of the other workspace that is on it, "" when none
    sides:int,       // of a branch two workspaces moved apart: more than one
    protected:bool,  // it stays when main takes it in
}

// The branches of the workspace's repository, by name, their strings in allocator.
branches :: proc(w:^vcs.Workspace,out:^[dynamic]Branch_View,allocator:=context.temp_allocator) -> vcs.Error {
    r:=&w.repo
    on:=branch_current(w)
    for &b in r.view.branches {
        x:=Branch_View{current=b.name==on,sides=len(b.terms.adds),protected=b.protected}
        x.name=clone(b.name,allocator) or_return
        x.at=vcs.branch_stands(r,&b) or_return
        if x.at!={} {
            c:=vcs.commit_get(r.s,x.at,context.temp_allocator) or_return
            x.commit=commit_text(c.id,allocator)
        }
        if !x.current {
            folder,_:=vcs.branch_folder(r,b.name)
            x.folder=clone(folder,allocator) or_return
        }
        if _,e:=append(out,x);e!=nil {return .Out_Of_Memory}
    }
    return .None
}

// Compare the two tips using the history already brought by refresh.
branch_relation :: proc(r:^vcs.Repo,at,target:vcs.Revision) -> string {
    if at==target {return "synced"}
    id,_:=move_commit(r.s,target)
    if at=={} || vcs.graph_extend(&r.graph,r.s,{at,target})!=.None {return fmt.tprintf("remote %s",id)}
    if vcs.graph_is_ancestor(&r.graph,target,at) {return fmt.tprintf("ahead of remote %s",id)}
    if vcs.graph_is_ancestor(&r.graph,at,target) {return fmt.tprintf("behind remote %s",id)}
    return fmt.tprintf("diverged from remote %s",id)
}

// The branch w is on, "" when on none.
branch_current :: proc(w:^vcs.Workspace) -> string {return vcs.view_branch_of(&w.repo.view,w.repo.workspace)}

// What names the way onto a branch from where w stands, for a workspace on none.
branch_none_text :: proc(w:^vcs.Workspace) -> string {
    if c,e:=vcs.commit_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator);e==.None && len(c.parents)==1 {
        if name:=branch_at(w,c.parents[0]);name!="" {return fmt.tprintf("On no branch: "+vcs.PROGRAM+" switch %s goes onto the one that stands here, and "+vcs.PROGRAM+" branch <name> makes another.",name)}
    }
    return "On no branch: a commit here is kept and in the log, and "+vcs.PROGRAM+" branch <name> makes a branch of it."
}

// Says once that another workspace was given the branch w was on, which takes
// operations written apart by a program that takes no turn (vcs.repo_enter):
// "" when none was. In the temp allocator.
branch_lost_text :: proc(w:^vcs.Workspace) -> string {
    r:=&w.repo
    name:=strings.clone(r.lost,context.temp_allocator)
    r.lost=""
    if name=="" || branch_current(w)!="" {return ""}
    commit:="@"
    if c,e:=vcs.commit_get(r.s,vcs.repo_working(r),context.temp_allocator);e==.None && len(c.parents)>0 {
        if parent,pe:=vcs.commit_get(r.s,c.parents[0],context.temp_allocator);pe==.None {commit=commit_text(parent.id)}
    }
    folder,_:=vcs.branch_folder(r,name)
    return fmt.tprintf("%s went to another workspace%s that took it at the same moment: this one is on no branch, and its commits are at %s. "+vcs.PROGRAM+" branch <name> makes a branch of them.",name,folder!=""?fmt.tprintf(", %s,",folder):"",commit)
}

// Says once which branches main took in, and went, as it moved forward: "" when
// none did. In the temp allocator.
branches_taken_text :: proc(w:^vcs.Workspace) -> string {
    b:=strings.builder_make(context.temp_allocator)
    for x in w.repo.taken {
        if strings.builder_len(b)>0 {strings.write_byte(&b,' ')}
        if x.folder=="" {fmt.sbprintf(&b,"Removed branch %s: main holds all of it.",x.name)} else {fmt.sbprintf(&b,"main holds all of %s, which stays while %s has it open.",x.name,x.folder)}
    }
    vcs.branches_taken_clear(&w.repo)
    return strings.to_string(b)
}

// The branch a workspace that goes to revision goes onto, in the temp
// allocator, "" when none stands there that it may: the one it is on, else
// main, else the first.
@(private)
branch_at :: proc(w:^vcs.Workspace,revision:vcs.Revision) -> (name:string) {
    r:=&w.repo
    on:=branch_current(w)
    for &b in r.view.branches {
        if at,e:=vcs.branch_stands(r,&b);e!=.None || at!=revision {continue}
        if b.name==on {
            name=on
            break
        }
        if _,open:=vcs.branch_folder(r,b.name);open {continue}
        if name=="" || b.name==vcs.BRANCH_DEFAULT {name=b.name}
    }
    return strings.clone(name,context.temp_allocator)
}

// The shared branch name of the project's team, as its server said last.
branch_shared :: proc(p:^Project,t:^remote.Machine,name:string) -> (target:vcs.Revision,found:bool) {
    l:=remote.machine_link_of(t,p.workspace.repo.id) or_return
    return remote.machine_branch(t,l.repo,strings.trim_suffix(name,REMOTE_SUFFIX))
}

@(private)
branch_name_check :: proc(t:^remote.Machine,name:string) -> vcs.Error {
    if vcs.branch_name_valid(name) && !strings.contains_rune(name,'@') && name[0]!='-' {return .None}
    t.why=fmt.tprintf("%q is no branch name: letters, digits, - _ . and / of at most %d bytes",name,vcs.BRANCH_NAME_MAX)
    return .Invalid_Argument
}

// Refuses the branch name while another workspace is on it, naming its folder.
@(private)
branch_closed :: proc(w:^vcs.Workspace,t:^remote.Machine,name:string) -> vcs.Error {
    folder,open:=vcs.branch_folder(&w.repo,name)
    if !open || name==branch_current(w) {return .None}
    t.why=fmt.tprintf("%s is open in the workspace at %s: work on it there, or switch that one to another branch first",name,folder)
    return .Invalid_Argument
}

// Makes the branch name where the workspace stands and goes onto it with
// what is not committed yet. One the team shares under that name is made only
// where the workspace holds all of it.
branch_new :: proc(p:^Project,t:^remote.Machine,name:string) -> vcs.Error {
    w:=&p.workspace
    r:=&w.repo
    branch_name_check(t,name) or_return
    snapshot_said(w,t) or_return
    branch_said(w,t,vcs.repo_enter(r)) or_return
    defer vcs.repo_leave(r)
    branch_closed(w,t,name) or_return
    if vcs.view_branch(&r.view,name)!=nil {
        t.why=name==branch_current(w)?fmt.tprintf("the workspace is on %s already",name):fmt.tprintf("there is a branch %s: "+vcs.PROGRAM+" switch %s goes onto it",name,name)
        return .Invalid_Argument
    }
    c:=vcs.commit_get(r.s,vcs.repo_working(r),context.temp_allocator) or_return
    if len(c.parents)==0 {
        t.why="a branch is made at a commit, and there is none yet: "+vcs.PROGRAM+" commit -m <text> makes the first"
        return .Invalid_Argument
    }
    if target,shared:=branch_shared(p,t,name);shared && !reaches(r.s,c.parents,target) {
        t.why=fmt.tprintf("the server has a branch %s with commits this one does not hold: "+vcs.PROGRAM+" switch %s goes onto it",name,name)
        return .Invalid_Argument
    }
    return branch_said(w,t,vcs.branch_new(r,name))
}

// Removes the branch name of this machine. Its commits stay in the log; its
// backup on the server ends (branch_removed_text says so), but for what
// another line holds.
branch_remove :: proc(p:^Project,t:^remote.Machine,name:string) -> (backup:Backup_End,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    if vcs.view_branch(&r.view,name)==nil {
        refresh(p,t)
        if _,shared:=branch_shared(p,t,name);shared {
            t.why=fmt.tprintf("%s is only on the server; use --remote to remove it",name)
            return {},.Invalid_Argument
        }
    }
    at:=branch_take(w,t,name) or_return
    return backup_end(r.s,t,r.id,at),.None
}

// Removes the branch name of the repository of l from its team, for one nobody
// goes on with: what it says, in the temp allocator. Refused when main lacks
// commits of it, unless force says so, and when someone pushed to it since
// it was looked at.
team_branch_remove :: proc(s:^store.Store,t:^remote.Machine,l:remote.Link,name:string,force:bool,cancel:^bool=nil) -> (said:string,error:vcs.Error) {
    if name==vcs.BRANCH_DEFAULT {
        t.why="main stays: it is the default branch on the server"
        return "",.Invalid_Argument
    }
    writer(t,l) or_return
    se:remote.Session
    remote.machine_dial(t,l.server,&se,cancel) or_return
    defer remote.session_close(&se)
    refs:=refs_sync(t,&se,l) or_return
    at,main:=authority.refs_branch(&refs,name),authority.refs_branch(&refs,vcs.BRANCH_DEFAULT)
    if at=={} {
        t.why=fmt.tprintf("the server has no branch %q: "+vcs.PROGRAM+" branch lists them",name)
        return "",.Invalid_Argument
    }
    g:vcs.Graph_Index
    vcs.graph_init(&g,context.temp_allocator)
    held:=main!={} && vcs.graph_extend(&g,s,{main,at})==.None && vcs.graph_is_ancestor(&g,at,main)
    commit,_:=move_commit(s,at)
    if !held && !force {
        t.why=fmt.tprintf("main does not hold all of %s on the server at %s. Merge it first or remove it with --remote --remove --force",name,commit)
        return "",.Invalid_Argument
    }
    remote.machine_refs_end(t,l.repo,nil,name) or_return
    m,e:=remote.branch_move(&se,l.repo,name,at,{},force)
    if e!=.None {return "",remote.machine_said(t,&se,e)}
    remote.machine_refs_sync(t,&se,l.repo)
    if m.held!={} {
        t.why=fmt.tprintf("someone pushed to %s meanwhile: look at it and remove it again",name)
        return "",.Stale
    }
    return fmt.tprintf("Removed %s from the server, where it was at %s%s.",name,commit,held?": main holds all of it":", with commits main lacks"),.None
}

// Keeps the branch name of this machine when main takes it in, or no longer.
branch_protect :: proc(p:^Project,t:^remote.Machine,name:string,on:bool) -> vcs.Error {
    w:=&p.workspace
    snapshot_said(w,t) or_return
    if vcs.view_branch(&w.repo.view,name)==nil {
        t.why=fmt.tprintf("the repository has no branch %q: "+vcs.PROGRAM+" branch lists them",name)
        return .Invalid_Argument
    }
    return branch_said(w,t,vcs.branch_protect(&w.repo,name,on))
}

// Keeps the branch name of the repository of l on its team's server when main
// takes it in, and from whoever would remove it, or no longer: an admin's.
team_branch_protect :: proc(t:^remote.Machine,l:remote.Link,name:string,on:bool,cancel:^bool=nil) -> vcs.Error {
    if name==vcs.BRANCH_DEFAULT {
        t.why="main stays as it is: nobody removes it"
        return .Invalid_Argument
    }
    se:remote.Session
    remote.machine_dial(t,l.server,&se,cancel) or_return
    defer remote.session_close(&se)
    e:=remote.branch_protect(&se,l.repo,name,on)
    if e==.Missing {
        t.why=fmt.tprintf("the server has no branch %q: "+vcs.PROGRAM+" branch lists them",name)
        return e
    }
    if e!=.None {return remote.machine_said(t,&se,e)}
    _,e=remote.machine_refs_sync(t,&se,l.repo)
    return e
}

// What a removal of the branch name says it did, in the temp allocator.
branch_removed_text :: proc(name:string,backup:Backup_End) -> string {
    switch backup {
    case .None:
    case .Ended: return fmt.tprintf("Removed branch %s: its commits stay in "+vcs.PROGRAM+" log. Its backup on the server ends too; "+vcs.PROGRAM+" undo brings the branch back, and the next backup sends it again.",name)
    case .Unsaid: return fmt.tprintf("Removed branch %s: its commits stay in "+vcs.PROGRAM+" log. The server did not answer, so its backup may stay there: once it answers, "+vcs.PROGRAM+" undo and removing the branch again ends it.",name)
    }
    return fmt.tprintf("Removed branch %s: its commits stay in "+vcs.PROGRAM+" log, and "+vcs.PROGRAM+" undo brings it back.",name)
}

// Removes the branch name in one turn of the repository: the commits it named.
@(private)
branch_take :: proc(w:^vcs.Workspace,t:^remote.Machine,name:string) -> (at:[]vcs.Revision,error:vcs.Error) {
    r:=&w.repo
    branch_said(w,t,vcs.repo_enter(r)) or_return
    defer vcs.repo_leave(r)
    b:=vcs.view_branch(&r.view,name)
    switch {
    case b==nil: t.why=fmt.tprintf("the repository has no branch %q: "+vcs.PROGRAM+" branch lists them",name)
    case name==vcs.BRANCH_DEFAULT: t.why="main stays: it is what the project starts from"
    case name==branch_current(w): t.why=fmt.tprintf("the workspace is on %s: "+vcs.PROGRAM+" switch main first",name)
    case:
        branch_closed(w,t,name) or_return
        sides:=make([dynamic]vcs.Revision,context.temp_allocator)
        for a in b.terms.adds {
            if a!={} {append(&sides,a)}
        }
        at=sides[:]
        return at,branch_said(w,t,vcs.branch_remove(r,name))
    }
    return nil,.Invalid_Argument
}

@(private)
branch_said :: proc(w:^vcs.Workspace,t:^remote.Machine,e:vcs.Error) -> vcs.Error {
    if e!=.None {t.why=vcs.workspace_why(w,e)}
    return e
}

// Where a switch goes.
Switch_Plan :: struct {
    parents:[]vcs.Revision, // in the temp allocator: one, or the sides of a branch moved apart
    onto:string,            // the branch it goes onto, in the temp allocator, "" for none
    stays:bool,             // it is where the workspace is: there is nothing to do
}

// What a switch to name does: it goes onto that branch, this machine's or the
// team's, or onto a commit and the branch that stands there. Refused, with
// t.why, when name is of nothing or its branch is open in another workspace:
// a switch makes no branch of a name it does not know.
switch_plan :: proc(p:^Project,t:^remote.Machine,name:string) -> (plan:Switch_Plan,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    if b:=vcs.view_branch(&r.view,name);b!=nil {
        plan.onto=strings.clone(name,context.temp_allocator)
        if name==branch_current(w) {
            plan.stays=true
            return
        }
        branch_closed(w,t,name) or_return
        // One two workspaces moved apart merges its sides.
        sides:=make([dynamic]vcs.Revision,context.temp_allocator)
        if len(b.terms.adds)==1 {append(&sides,vcs.branch_stands(r,b) or_return)} else {append(&sides,..b.terms.adds[:])}
        #reverse for side,i in sides {
            if side=={} {ordered_remove(&sides,i)}
        }
        if len(sides)==0 || len(sides)>vcs.PARENTS_MAX {
            t.why=len(sides)==0?fmt.tprintf("%s has no commit yet",name):fmt.tprintf("a commit merges %d commits at most",vcs.PARENTS_MAX)
            return {},.Invalid_Argument
        }
        plan.parents=sides[:]
        return plan,.None
    }
    revision,e:=revision_resolve(p,t,name)
    if e!=.None {
        if vcs.branch_name_valid(name) {t.why=fmt.tprintf("there is no branch or commit %q: "+vcs.PROGRAM+" branch %s starts a branch of that name here",name,name)}
        return {},e
    }
    if _,shared:=branch_shared(p,t,name);shared && !strings.has_suffix(name,REMOTE_SUFFIX) {
        branch_name_check(t,name) or_return
        plan.onto=name
    } else {
        plan.onto=branch_at(w,revision)
    }
    single:=make([]vcs.Revision,1,context.temp_allocator)
    single[0]=revision
    plan.parents=single
    return
}

// What a switch did.
Switched :: struct {
    revision:vcs.Revision, // the working commit
    left:string,           // the commit that keeps what the workspace had not committed, "" when nothing
    from:string,           // the branch that commit is on, "" when on none
}

// Stands the working copy on a new commit over the parents of plan, on its
// branch, written: what files that changed. The sides of a branch moved apart
// merge, and what does not merge is a conflict in its files. The files this machine lacks of
// a parent, and of what the parents merge against, come first (files_ensure).
switch_to :: proc(p:^Project,t:^remote.Machine,plan:Switch_Plan,changed:^[dynamic]string,progress:^remote.Progress=nil,cancel:^bool=nil) -> (done:Switched,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    if plan.stays {return {revision=vcs.repo_working(r)},.None}
    for parent in plan.parents {files_ensure(p,t,parent,progress,cancel) or_return}
    for base in merge_bases(r,plan.parents) {files_ensure(p,t,base,progress,cancel) or_return}
    snapshot_said(w,t) or_return
    working:=vcs.repo_working(r)
    from:=strings.clone(branch_current(w),context.temp_allocator)
    c:=vcs.commit_get(r.s,working,context.temp_allocator) or_return
    empty:=vcs.commit_empty(r,&c) or_return
    done.revision,error=working_new(w,plan.parents,"",changed,onto=plan.onto)
    // Another workspace may have gone onto it since the plan.
    if error==.Invalid_Argument && plan.onto!="" {branch_closed(w,t,plan.onto) or_return}
    branch_said(w,t,error) or_return
    if !empty && !slice.contains(plan.parents,working) {
        done.left=commit_text(c.id)
        if from!=plan.onto {done.from=from}
    }
    return
}

// What a switch says it did, in the temp allocator.
switched_text :: proc(p:^Project,plan:Switch_Plan,done:Switched) -> string {
    w:=&p.workspace
    if plan.stays {return fmt.tprintf("The workspace is on %s already.",plan.onto)}
    b:=strings.builder_make(context.temp_allocator)
    c,_:=vcs.commit_get(w.repo.s,done.revision,context.temp_allocator)
    if plan.onto!="" {fmt.sbprintf(&b,"On branch %s",plan.onto)} else {fmt.sbprintf(&b,"On no branch")}
    if len(plan.parents)>1 {
        fmt.sbprintf(&b,", merging %d commits",len(plan.parents))
    } else if len(c.parents)>0 {
        parent,_:=vcs.commit_get(w.repo.s,c.parents[0],context.temp_allocator)
        fmt.sbprintf(&b,", at %s",commit_text(parent.id))
    }
    if plan.onto=="" {fmt.sbprintf(&b,": "+vcs.PROGRAM+" branch <name> makes one here")}
    fmt.sbprintf(&b,".")
    if done.left!="" {fmt.sbprintf(&b," What you had not committed is kept as commit %s%s.",done.left,done.from!=""?fmt.tprintf(" of %s",done.from):", on no branch: "+vcs.PROGRAM+" log lists it")}
    return strings.to_string(b)
}

// Ends the other folder the branch name is open in (project_workspace_remove):
// what it says, in the temp allocator. The branch stays.
branch_close :: proc(p:^Project,t:^remote.Machine,name:string) -> (said:string,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    branch_said(w,t,vcs.repo_refresh(r)) or_return
    folder,open:=vcs.branch_folder(r,name)
    id,cut_folder,cut:=vcs.workspace_closing(r,name)
    switch {
    case vcs.view_branch(&r.view,name)==nil: t.why=fmt.tprintf("the repository has no branch %q: "+vcs.PROGRAM+" branch lists them",name)
    case name==branch_current(w): t.why=fmt.tprintf("%s is open in this folder: close it from another folder of the project",name)
    case !open && !cut: t.why=fmt.tprintf("%s is open in no other folder",name)
    case:
        kept:vcs.Revision
        left:[]string
        if open {
            kept,left=project_workspace_remove(folder,r.s,&t.why,p.host) or_return
        } else {
            folder=cut_folder
            kept=vcs.workspace_closed(r,id,folder) or_return
            left=folder_left(folder)
        }
        if !os.exists(folder) && folder==folder_real(cow_workspace_path(r.s,w.root,r.id,name,p.host)) {
            os.remove(os.dir(folder)) // only succeeds when empty
        }
        vcs.repo_refresh(r) or_return
        b:=strings.builder_make(context.temp_allocator)
        fmt.sbprintf(&b,"Closed %s: the branch stays",name)
        if kept!={} {
            c:=vcs.commit_get(r.s,kept,context.temp_allocator) or_return
            fmt.sbprintf(&b,", and what was not committed there is its commit %s",commit_text(c.id))
        }
        if !os.exists(folder) {fmt.sbprintf(&b,". %s is gone.",folder)} else {fmt.sbprintf(&b,". %s stays with what no commit holds: %s.",folder,strings.join(left,", ",context.temp_allocator))}
        return strings.to_string(b),.None
    }
    return "",.Invalid_Argument
}

// Refuses, with why, a workspace that would open the branch name of the
// repository of the workspace at from while another one is on it, read
// without the lock of any: before its folder is made.
@(private)
branch_openable :: proc(s:^store.Store,from,name:string,t:^remote.Machine) -> vcs.Error {
    branch_name_check(t,name) or_return
    repo:=vcs.workspace_repo_of(from) or_else {}
    _,views,e:=vcs.repo_newest(s,repo)
    if e!=.None {return .None} // the add says what from is
    for &v in views {
        if folder,open:=vcs.workspace_folder(s,repo,vcs.view_branch_workspace(&v,name));open {
            t.why=fmt.tprintf("%s is open in the workspace at %s: a branch is open in one workspace at a time",name,folder)
            return .Invalid_Argument
        }
    }
    return .None
}

// Goes onto the branch name, this machine's or the team's, or makes it where
// the workspace stands when there is none.
@(private)
branch_open :: proc(p:^Project,t:^remote.Machine,name:string) -> vcs.Error {
    if _,shared:=branch_shared(p,t,name);!shared && vcs.view_branch(&p.workspace.repo.view,name)==nil {return branch_new(p,t,name)}
    plan:=switch_plan(p,t,name) or_return
    _,e:=switch_to(p,t,plan,nil)
    return e
}
