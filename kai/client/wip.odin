package client

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:store"

// What is not committed, carried between machines through the server.
// The working copy is a commit that every snapshot writes again, so a machine
// backs it up as a head of its own like any other (backup), a copy of it that
// says what it is (vcs.ATTACHED_WIP): no branch and no bookmark moves, here or
// there, and no operation is written. The next one takes its place, and so does
// the commit it becomes (heads_replaced).

// Backs up the working copy as it is on disk. revision is zero, and nothing is
// sent, when it has no changes: then what this device had sent of it before
// ends on the server too (pushed.ended), so nobody takes it for work that goes on.
wip_push :: proc(p:^Project,t:^remote.Machine,progress:^remote.Progress=nil,cancel:^bool=nil) -> (revision:vcs.Revision,pushed:Pushed,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    l:=project_of(p,t) or_return
    writer(t,l) or_return
    c:=vcs.commit_get(r.s,vcs.repo_working(r),context.temp_allocator) or_return
    if vcs.commit_empty(r,&c) or_return {
        pushed.ended,pushed.left=wip_end(p,t,l,&c,cancel) or_return
        return
    }
    mark,me:=store.put(r.s,transmute([]u8)string(vcs.WIP_MARK))
    if me!=.None {return {},{},vcs.store_error(me)}
    attachments,ae:=slice.clone_to_dynamic(c.attachments,context.temp_allocator)
    if ae!=nil {return {},{},.Out_Of_Memory}
    vcs.attachment_add(&attachments,{vcs.ATTACHED_WIP,mark}) or_return
    c.attachments=attachments[:]
    c.written-=1 // before the working copy it is of, so whatever that becomes is a later version of it
    vcs.commit_sign_as(&c,&r.identity) or_return
    revision=vcs.commit_put(r.s,&c,&r.identity) or_return
    pushed=backup(r.s,t,l,revision,progress,cancel) or_return
    return
}

// Ends what this device backed up of the working copy c, which has no changes
// any more: they were dropped, or are in a commit it stands on, which goes up first.
// left: what it backed up of others, which stays.
@(private="file")
wip_end :: proc(p:^Project,t:^remote.Machine,l:remote.Link,c:^vcs.Commit,cancel:^bool) -> (ended,left:int,error:vcs.Error) {
    r:=&p.workspace.repo
    se:remote.Session
    repo_connect(t,l,&se,cancel) or_return
    defer remote.session_close(&se)
    refs:=refs_sync(t,&se,l) or_return
    vcs.graph_extend(&r.graph,r.s,c.parents) or_return
    under:=make([]bool,len(r.graph.revisions),context.temp_allocator)
    vcs.graph_mark(&r.graph,c.parents,under) or_return
    dropped:=make([dynamic]vcs.Revision,context.temp_allocator)
    committed:=0
    for h in refs.heads {
        if h.key!=t.identity.key {continue}
        at,uncommitted:=wip_commit(r.s,h.target)
        if !uncommitted {continue}
        if at.id==c.id {append(&dropped,h.target);continue}
        left+=1
        for id,i in r.graph.commit_id {
            if under[i] && id==at.id {committed+=1;left-=1;break}
        }
    }
    if len(dropped)>0 {
        retired,e:=remote.head_retire(&se,l.repo,dropped[:])
        if e!=.None {return 0,left,remote.machine_said(t,&se,e)}
        ended+=retired
    }
    if committed>0 {
        backup(r.s,t,l,c.parents[0],nil,cancel) or_return // which a branch holds, or else goes up in their place
        heads_settle(r.s,t,&se,l,c.parents[0])
        ended+=committed
    }
    if ended>0 {remote.machine_refs_sync(t,&se,l.repo) or_return}
    return
}

KEY_TEXT_MIN :: 4 // digits of a key that name a machine

// How another machine names this one to take what it backed up, in the temp
// allocator (wip_find): as the team lists it, or the start of its key.
wip_name :: proc(p:^Project,t:^remote.Machine) -> string {
    return fmt.tprintf("%s@%s",t.name,t.device)
}

// The commit at revision, and whether it is a working copy nobody committed.
@(private)
wip_commit :: proc(s:^store.Store,revision:vcs.Revision) -> (c:vcs.Commit,uncommitted:bool) {
    e:vcs.Error
    if c,e=vcs.commit_get(s,revision,context.temp_allocator);e!=.None {return}
    for a in c.attachments {uncommitted||=a.type==vcs.ATTACHED_WIP}
    return
}

// What the machine name backed up last of a working copy: name is a
// person@device of the team, this one's too, or the start of the key of a
// machine, in hex, with /<commit id> for an older one, as branches_shared names
// backups. No shared branch is looked at, whatever its
// name, and a commit a machine backed up is no uncommitted work.
@(private="file")
wip_find :: proc(t:^remote.Machine,l:remote.Link,refs:^authority.Refs,name:string) -> (target:vcs.Revision,error:vcs.Error) {
    o:=repo_directory(t,l.repo)
    found:authority.Head
    commits:=false
    for h in refs.heads {
        who:=member_text(&o,h.key)
        short:=device_name(&o,h.key)
        if short!="" && (name==short || strings.has_prefix(name,fmt.tprintf("%s/",short))) {who=short}
        if !strings.has_prefix(name,who) {
            key:=h.key
            who=name
            if slash:=strings.index_byte(name,'/');slash>=0 {who=name[:slash]}
            if len(who)<KEY_TEXT_MIN || !strings.has_prefix(hex(key[:]),strings.to_lower(who,context.temp_allocator)) {continue}
        }
        c,uncommitted:=wip_commit(t.store,h.target)
        if rest:=name[len(who):];rest!="" && rest!=fmt.tprintf("/%s",commit_text(c.id)) {continue}
        if !uncommitted {commits=true;continue}
        if found.target!={} && found.key!=h.key {
            t.why=fmt.tprintf("%q names two machines: "+vcs.PROGRAM+" whoami gives one another name, and a longer start of its key names it now",name)
            return {},.Invalid_Argument
        }
        if found.target=={} || h.at>=found.at {found=h}
    }
    switch {
    case found.target!={}: return found.target,.None
    case commits: t.why=fmt.tprintf("%s backed up commits and no uncommitted work: "+vcs.PROGRAM+" pull %s takes them",name,name)
    case: t.why=fmt.tprintf("%q names no machine that backed up uncommitted work of this project: "+vcs.PROGRAM+" branch lists the machines, and "+vcs.PROGRAM+" push --wip there sends its changes",name)
    }
    return {},.Missing
}

// Takes what the machine name (wip_find) backed up last over its parents into
// the working copy, with the changes this one has: nothing is committed, and one
// undo gives back the files as they were. Stale, with t.why, when the working
// copy does not hold what that work stands on. In a partial workspace the files
// that work wrote come to disk whatever the list says, as those edited here do.
wip_pull :: proc(p:^Project,t:^remote.Machine,name:string,changed:^[dynamic]string,progress:^remote.Progress=nil,cancel:^bool=nil) -> (pulled:Pulled,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    if len(w.state.conflicts)>0 {
        t.why="files are in conflict: "+vcs.PROGRAM+" resolve settles them first"
        return {},.Invalid_Argument
    }
    l:=project_of(p,t) or_return
    se:remote.Session
    repo_connect(t,l,&se,cancel) or_return
    defer remote.session_close(&se)
    counted:remote.Progress
    se.progress=progress!=nil?progress:&counted
    refs:=refs_sync(t,&se,l) or_return
    name:=name
    target:vcs.Revision
    if name=="" {
        target,name=own_target(p,t,true) or_return
        if target=={} {
            t.why="none of your other devices has uncommitted work backed up"
            return {},.Missing
        }
    } else {target=wip_find(t,l,&refs,name) or_return}
    pulled={name=name,revision=vcs.repo_working(r)}
    c:=vcs.commit_get(r.s,target,context.temp_allocator) or_return
    vcs.graph_extend(&r.graph,r.s,{pulled.revision,target}) or_return
    for parent in c.parents {
        if vcs.graph_is_ancestor(&r.graph,parent,pulled.revision) {continue}
        under:=vcs.commit_get(r.s,parent,context.temp_allocator) or_return
        t.why=fmt.tprintf("the work of %s stands on commit %s, which this working copy does not hold: "+vcs.PROGRAM+" pull %s takes the commits first, then retry "+vcs.PROGRAM+" pull --wip %s",name,commit_text(under.id),name,name)
        return pulled,.Stale
    }
    // What it wrote over its first parent, of a merge what the others brought too.
    past:=make([dynamic]string,context.temp_allocator)
    if len(w.state.only)>0 {
        first:=vcs.tree_empty(r.s) or_return
        if len(c.parents)>0 {first=r.graph.trees[r.graph.lookup[c.parents[0]]]}
        diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
        vcs.tree_diff(r.s,first,c.tree,&diffs,context.temp_allocator) or_return
        for d in diffs {
            if !vcs.only_holds(w.state.only[:],d.path) {append(&past,d.path)}
        }
    }
    files_bring(t,&se,w,l,target,{pulled.revision},past[:]) or_return
    // Its parents are merged again to tell what it did to them, which reads where they meet too.
    for list in ([2][]vcs.Revision{c.parents,merge_bases(r,c.parents)}) {
        for revision in list {files_bring(t,&se,w,l,revision,{pulled.revision,target},past[:]) or_return}
    }
    pulled.chunks,pulled.bytes=sync.atomic_load(&se.progress.chunks),sync.atomic_load(&se.progress.bytes)
    before,was:=w.state.tree,pulled.revision
    revision,e:=vcs.commit_take(r,was,target,fmt.tprintf("take the uncommitted work of %s",name))
    if e==.None {e=vcs.workspace_update(w)}
    if e==.None && len(past)>0 {_,e=vcs.workspace_hydrate(w,past[:])}
    if e!=.None {
        t.why=strings.clone(vcs.workspace_why(w,e),context.temp_allocator)
        return pulled,e
    }
    pulled.revision,pulled.up_to_date=revision,revision==was
    totals:=vcs.tree_totals(r.s,w.state.tree) or_return
    pulled.conflicts=totals.conflicts
    return pulled,files_changed(w,before,changed,context.temp_allocator)
}
