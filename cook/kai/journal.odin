package kai_assets

import "core:fmt"
import "core:strings"
import "core:time"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// What a revert says it did, in the temp allocator.
revert_text :: proc(name,place:string,published:Published) -> string {
    return fmt.tprintf("%s on %s holds the files it had at %s again, in a new change: a pull takes it here, and another revert takes it back.",name,published.server,place)
}

// What is published only moves forward: a shared bookmark goes to a change
// that comes from where it is, and the server keeps the journal of its last
// moves. Going back is one more move forward, to a new change with the files
// of an earlier place (revert), which another revert takes back in turn.

Move_View :: struct {
    bookmark:string,
    change:string,      // the change it moved to, as shown
    from:string,        // the change it moved from; "" when the move made the bookmark
    by:string,          // person@device, as the org names that machine
    at:i64,             // ns since the Unix epoch
    why:authority.Move_Why,
    description:string, // the first line of the change it moved to
}

// A change of the journal as it is shown: its change id when its history is
// on this machine, else the start of its revision.
@(private)
move_change :: proc(s:^store.Store,revision:vcs.Revision,allocator:=context.temp_allocator) -> (text,description:string) {
    revision:=revision
    c,e:=vcs.change_get(s,revision,context.temp_allocator)
    if e!=.None {return hex(revision[:CHANGE_TEXT/2],allocator),""}
    line,_,_:=strings.partition(c.description,"\n")
    return change_text(c.id,allocator),strings.clone(line,allocator) or_else ""
}

// The moves of the shared bookmarks of the workspace's repository the server
// keeps (name: of that one alone), newest first, as it said last.
moves :: proc(p:^Project,t:^remote.Team,name:string,out:^[dynamic]Move_View,allocator:=context.temp_allocator) -> vcs.Error {
    l:=project_of(p,t) or_return
    refs,e:=remote.team_refs(t,l.org,l.repo)
    if e==.Missing {return .None}
    if e!=.None {return e}
    o,_,_:=remote.team_org(t,l.org)
    s:=p.workspace.repo.s
    #reverse for m in refs.moves {
        if name!="" && m.name!=name {continue}
        view:=Move_View{at=m.at,why=m.why}
        view.bookmark=clone(m.name,allocator) or_return
        view.by=clone(member_text(&o,m.by),allocator) or_return
        view.change,view.description=move_change(s,m.to,allocator)
        if m.from!={} {view.from,_=move_change(s,m.from,allocator)}
        if _,ae:=append(out,view);ae!=nil {return .Out_Of_Memory}
    }
    return .None
}

// Takes the shared bookmark name ("" is main) back to how it was at place, a
// change the bookmark was at before (moves lists them): publishes over where
// the bookmark is a new change with the files of that place, which the server
// records as a revert. The working copy and this device's head stay as they
// were: a pull takes the revert as any publish. revision: the new change.
revert :: proc(p:^Project,t:^remote.Team,name:string,place:vcs.Revision,cancel:^bool=nil) -> (revision:vcs.Revision,published:Published,error:vcs.Error) {
    name:=name!=""?name:vcs.BOOKMARK_DEFAULT
    r:=&p.workspace.repo
    l:=project_of(p,t) or_return
    writer(t,l) or_return
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel) or_return
    defer remote.session_close(&se)
    counted:remote.Progress
    se.progress=&counted
    refs:=refs_sync(t,&se,l) or_return
    at:=authority.refs_bookmark(&refs,name)
    if at=={} {
        t.why=fmt.tprintf("nobody published %s yet: there is nothing to take back",name)
        return {},{},.Missing
    }
    to:=vcs.change_get(r.s,place,context.temp_allocator) or_return
    now:=time.now()._nsec
    c:=vcs.Change{id=vcs.random_id(vcs.Change_Id),tree=to.tree,author=r.identity.key,created=now,written=now,parents={at}}
    c.description=fmt.tprintf("Revert %s to %s",name,change_text(to.id))
    revision=vcs.change_put(r.s,&c,&r.identity) or_return
    vcs.store_error(store.commit(r.s)) or_return
    known:=make([dynamic]vcs.Revision,context.temp_allocator)
    for b in refs.bookmarks {append(&known,b.target)}
    for h in refs.heads {append(&known,h.target)}
    m,e:=remote.Moved{},remote.push(&se,r.s,l.org,l.repo,revision,known[:])
    if e==.None {m,e=remote.bookmark_move(&se,l.org,l.repo,name,at,revision,.Revert)}
    if e==.Locked {held_why(t,&se,l)}
    if e!=.None {return {},{},e==.Locked?e:remote.team_said(t,&se,e)}
    remote.team_refs_sync(t,&se,l.org,l.repo)
    switch {
    case m.lacking>0:
        t.why="the server does not hold the change whole after the upload: revert again"
        return {},{},.Missing
    case m.held!=revision:
        t.why=fmt.tprintf("someone published %s meanwhile: look at mirai kai log --moves, then revert again",name)
        return {},{},.Stale
    }
    return revision,published_of(t,&se,l.org),.None
}

Audit_View :: struct {
    at:i64,            // ns since the Unix epoch
    by:string,         // person@device, as the org names that machine
    repository:string, // its name in the org; "" when the line is of the org itself
    what:string,
}

// The last limit lines of the log of what changed in an org, oldest first: an
// admin's.
audit :: proc(t:^remote.Team,org:vcs.Org_Id,limit:int,out:^[dynamic]Audit_View,allocator:=context.temp_allocator,cancel:^bool=nil) -> vcs.Error {
    se:remote.Session
    remote.team_connect(t,org,&se,cancel) or_return
    defer remote.session_close(&se)
    entries,e:=remote.audit_read(&se,org,limit)
    if e!=.None {return remote.team_said(t,&se,e)}
    o,_,_:=remote.team_org(t,org)
    for x in entries {
        view:=Audit_View{at=x.at}
        view.by=clone(member_text(&o,x.by),allocator) or_return
        view.what=clone(x.what,allocator) or_return
        if x.repo!={} {
            repo:=x.repo
            if listed,found:=authority.org_repo(&o,x.repo);found {
                view.repository=clone(listed.name,allocator) or_return
            } else {
                view.repository=hex(repo[:4],allocator)
            }
        }
        if _,ae:=append(out,view);ae!=nil {return .Out_Of_Memory}
    }
    return .None
}
