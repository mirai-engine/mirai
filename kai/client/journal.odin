package client

import "core:fmt"
import "core:strings"
import "core:time"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// What is pushed only moves forward: a shared branch goes to a commit
// that comes from where it is, and the server keeps the journal of its last
// moves. Going back is one more commit forward (restore, revert) and its push.

Move_View :: struct {
    branch:string,
    commit:string,      // the commit it moved to, as shown, or was at when the move removed it
    from:string,        // the commit it moved from; "" when the move made the branch
    by:string,          // person@device, as the team names that machine
    at:i64,             // ns since the Unix epoch
    why:authority.Move_Why,
    description:string, // the first line of the commit it moved to
}

// A commit of the journal as it is shown: its commit id when its history is
// on this machine, else the start of its revision.
@(private)
move_commit :: proc(s:^store.Store,revision:vcs.Revision,allocator:=context.temp_allocator) -> (text,description:string) {
    revision:=revision
    c,e:=vcs.commit_get(s,revision,context.temp_allocator)
    if e!=.None {return hex(revision[:COMMIT_TEXT/2],allocator),""}
    line,_,_:=strings.partition(c.description,"\n")
    return commit_text(c.id,allocator),strings.clone(line,allocator) or_else ""
}

// The moves of the shared branches of the workspace's repository the server
// keeps (name: of that one alone, and for main of those it took in), newest
// first, as it said last.
moves :: proc(p:^Project,t:^remote.Machine,name:string,out:^[dynamic]Move_View,allocator:=context.temp_allocator) -> vcs.Error {
    l:=project_of(p,t) or_return
    refs,e:=remote.machine_refs(t,l.repo)
    if e==.Missing {return .None}
    if e!=.None {return e}
    o:=repo_directory(t,l.repo)
    s:=p.workspace.repo.s
    #reverse for m in refs.moves {
        if name!="" && m.name!=name && !(name==vcs.BRANCH_DEFAULT && m.why==.Merge) {continue}
        view:=Move_View{at=m.at,why=m.why}
        view.branch=clone(m.name,allocator) or_return
        view.by=clone(member_text(&o,m.by),allocator) or_return
        view.commit,view.description=move_commit(s,m.to!={}?m.to:m.from,allocator)
        if m.from!={} && m.to!={} {view.from,_=move_commit(s,m.from,allocator)}
        if _,ae:=append(out,view);ae!=nil {return .Out_Of_Memory}
    }
    return .None
}

Audit_View :: struct {
    at:i64,            // ns since the Unix epoch
    by:string,         // person@device, as the team names that machine
    repository:string, // its name in the team; "" when the line is of the team itself
    what:string,
}

// The last limit lines of the log of what changed in a team, oldest first: an
// admin's.
audit :: proc(t:^remote.Machine,team:vcs.Team_Id,limit:int,out:^[dynamic]Audit_View,allocator:=context.temp_allocator,cancel:^bool=nil) -> vcs.Error {
    se:remote.Session
    remote.machine_connect(t,&se,cancel) or_return
    defer remote.session_close(&se)
    entries,e:=remote.audit_read(&se,authority.team_owner(team),limit)
    if e!=.None {return remote.machine_said(t,&se,e)}
    o:=remote.machine_directory(t,team_scope(team))
    for x in entries {
        view:=Audit_View{at=x.at}
        view.by=clone(member_text(&o,x.by),allocator) or_return
        view.what=clone(x.what,allocator) or_return
        if x.repo!={} {
            repo:=x.repo
            if listed,re:=remote.machine_repo(t,x.repo);re==.None {
                view.repository=clone(listed.name,allocator) or_return
            } else {
                view.repository=hex(repo[:4],allocator)
            }
        }
        if _,ae:=append(out,view);ae!=nil {return .Out_Of_Memory}
    }
    return .None
}
