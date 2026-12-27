package client

import "base:runtime"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:store"
import vcs "mirai:kai"

// What this device keeps of its commits on the server before they are
// pushed: a head for each line of work no branch holds yet, of whatever
// workspace, so a commit in one never takes the backup of another's away.

// A commit of the workspace at root that its team's server, as it said last,
// does not keep for this device, what a backup sends next: the newest line no
// branch or head of this device reaches. ok false when there is none, the
// project is in no team or this device does not write in it. It reads the
// store alone, never the workspace's lock.
//
// The server keeps authority.HEADS_DEVICE_MAX heads of a device and gives up
// the oldest for a new one, so only that many of the newest lines count, and
// at that many heads only a line written after the oldest went up: one given
// up is not sent again to take the place of another.
backup_pending :: proc(s:^store.Store,t:^remote.Machine,root:string) -> (l:remote.Link,revision:vcs.Revision,ok:bool) {
    repo,lines,found:=vcs.workspace_lines(s,root)
    if !found || len(lines)==0 {return}
    revision=lines[0]
    if l,ok=remote.machine_link_of(t,repo);!ok {return}
    if role,_:=remote.machine_role(t,l.repo);role<.Writer {return l,revision,false}
    refs,re:=remote.machine_refs(t,l.repo)
    if re!=.None {return l,revision,true}
    shared,held:=make([dynamic]vcs.Revision,context.temp_allocator),make([dynamic]vcs.Revision,context.temp_allocator)
    for b in refs.branches {append(&shared,b.target)}
    own,oldest:=0,max(i64)
    for h in refs.heads {
        // Another device ends its own when it likes.
        if h.key!=t.identity.key {continue}
        append(&held,h.target)
        own,oldest=own+1,min(oldest,h.at)
    }
    // Every line held by name is the usual answer, and reads no history.
    waits:=false
    for line in lines {waits||=!slice.contains(shared[:],line) && !slice.contains(held[:],line)}
    if !waits {return l,revision,false}
    append(&held,..shared[:])
    g:=graph_of(s,held[:])
    Line :: struct {at:vcs.Revision,written:i64}
    kept:=make([dynamic]Line,context.temp_allocator)
    for line in lines {
        if vcs.graph_reaches(&g,shared[:],line) {continue}
        c,_:=vcs.commit_get(s,line,context.temp_allocator)
        append(&kept,Line{line,c.written})
    }
    slice.stable_sort_by(kept[:],proc(a,b:Line) -> bool {return a.written>b.written})
    for line in kept[:min(len(kept),authority.HEADS_DEVICE_MAX)] {
        if own>=authority.HEADS_DEVICE_MAX && line.written<oldest {break}
        if !vcs.graph_reaches(&g,held[:],line.at) {return l,line.at,true}
    }
    return l,revision,false
}

// Backs up revision, a commit of the repository of l, on the server as
// a head of this device: the team's machines see it, and main does not
// move. Every commit goes up so by itself when the server answers (the
// editor after each, kai commit before it returns); one made with the
// server away goes with the next. A repository anyone reads takes no commit
// that adds a path named like a secret, as a push to it takes none
// (secrets_refuse). It reads the store alone, so it runs beside whatever
// works on the project. within, when not zero, is how long a server that
// does not answer is waited for (BACKUP_WAIT for a command that has its
// commit made and someone waiting for it to return).
backup :: proc(s:^store.Store,t:^remote.Machine,l:remote.Link,revision:vcs.Revision,progress:^remote.Progress=nil,cancel:^bool=nil,within:time.Duration=0) -> (pushed:Pushed,error:vcs.Error) {
    se:remote.Session
    remote.machine_dial(t,l.server,&se,cancel,within) or_return
    defer remote.session_close(&se)
    return backup_session(s,t,l,revision,&se,progress)
}

backup_session :: proc(s:^store.Store,t:^remote.Machine,l:remote.Link,revision:vcs.Revision,se:^remote.Session,progress:^remote.Progress=nil) -> (pushed:Pushed,error:vcs.Error) {
    previous:=se.progress
    defer se.progress=previous
    counted:remote.Progress
    se.progress=progress!=nil?progress:&counted
    refs:=refs_sync(t,se,l) or_return
    if (remote.machine_repo(t,l.repo) or_return).visibility==.Public {
        g:vcs.Graph_Index
        vcs.graph_init(&g,context.temp_allocator)
        held:=make([dynamic]vcs.Revision,context.temp_allocator)
        for b in refs.branches {append(&held,b.target)}
        for h in refs.heads {append(&held,h.target)}
        secrets_refuse(s,&g,t,"the backup of the commit",held[:],revision,{}) or_return
    }
    push_to(s,t,se,l,&refs,revision) or_return
    remote.machine_refs_sync(t,se,l.repo)
    return pushed_of(se),.None
}

// The heads of this device whose commits were amended, split or made again here
// since, the newer versions all in the line of next: next, going up in the
// same write, ends them. The server ends one only if it finds a later version of
// each of its commits there; those that something else it keeps reaches it
// ends by itself. One with a commit the log still shows stays.
@(private)
heads_replaced :: proc(s:^store.Store,t:^remote.Machine,l:remote.Link,refs:^authority.Refs,next:vcs.Revision) -> []vcs.Revision {
    g:vcs.Graph_Index
    vcs.graph_init(&g,context.temp_allocator)
    own:=make([dynamic]vcs.Revision,context.temp_allocator)
    for h in refs.heads {
        // One this store does not hold is nothing it knows more of.
        if h.key==t.identity.key && h.target!=next && vcs.graph_extend(&g,s,{h.target})==.None {append(&own,h.target)}
    }
    if len(own)==0 {return nil}
    ops:=make([dynamic]store.Hash,context.temp_allocator)
    shown:=make([dynamic]vcs.Revision,context.temp_allocator)
    for x in remote.machine_links(t) {
        if x.server!=l.server || x.repo!=l.repo {continue}
        newest,views,e:=vcs.repo_newest(s,x.local)
        if e!=.None {return nil}
        append(&ops,..newest)
        for v in views {append(&shown,..v.heads[:])}
    }
    if vcs.graph_extend(&g,s,{next})!=.None || vcs.graph_extend(&g,s,shown[:])!=.None {return nil}
    line,visible:=make([]bool,len(g.revisions),context.temp_allocator),make([]bool,len(g.revisions),context.temp_allocator)
    if vcs.graph_mark(&g,{next},line)!=.None || vcs.graph_mark(&g,shown[:],visible)!=.None {return nil}
    replaced:=make([dynamic]vcs.Revision,context.temp_allocator)
    for h in own {
        if visible[g.lookup[h]] {continue}
        marked:=slice.clone(line,context.temp_allocator)
        rest:=make([dynamic]vcs.Revision,context.temp_allocator)
        if vcs.graph_mark(&g,{h},marked,&rest)!=.None {return nil}
        after,e:=vcs.ops_rewrites(s,ops[:],rest[:])
        if e!=.None {return nil}
        elsewhere:=false
        for r in after {
            if at,known:=g.lookup[r];known {elsewhere||=visible[at] && !line[at]}
        }
        if !elsewhere {append(&replaced,h)}
    }
    return replaced[:]
}

// Ends, once a branch holds revision, the heads of this device amended here
// since whose every commit it has a later version of (vcs.graph_replaced, as
// the server asks of a backup): the server ends by itself only what the branch
// reaches, and work backed up before its commit (wip_push) is another
// revision. One that stays because the server did not answer ends with the
// next backup.
@(private)
heads_settle :: proc(s:^store.Store,t:^remote.Machine,se:^remote.Session,l:remote.Link,revision:vcs.Revision) {
    refs,e:=remote.machine_refs(t,l.repo)
    if e!=.None {return}
    own:=heads_replaced(s,t,l,&refs,revision)
    if len(own)==0 {return}
    g:vcs.Graph_Index
    vcs.graph_init(&g,context.temp_allocator)
    if vcs.graph_extend(&g,s,{revision})!=.None || vcs.graph_extend(&g,s,own)!=.None {return}
    kept:=make([]bool,len(g.revisions),context.temp_allocator)
    if vcs.graph_mark(&g,{revision},kept)!=.None {return}
    ended:=make([dynamic]vcs.Revision,context.temp_allocator)
    for h in own {
        if vcs.graph_replaced(&g,s,h,kept) {append(&ended,h)}
    }
    if len(ended)==0 || remote.machine_refs_end(t,l.repo,ended[:])!=.None {return}
    if _,he:=remote.head_set(se,l.repo,{},ended[:]);he==.None {remote.machine_refs_sync(t,se,l.repo)}
}

// Where every workspace and branch of this machine of the repository of l
// stands, in the temp allocator; nil when one of them does not read.
@(private="file")
lines_stand :: proc(s:^store.Store,t:^remote.Machine,l:remote.Link) -> []vcs.Revision {
    stands:=make([dynamic]vcs.Revision,context.temp_allocator)
    for x in remote.machine_links(t) {
        if x.server!=l.server || x.repo!=l.repo {continue}
        _,views,e:=vcs.repo_newest(s,x.local)
        if e!=.None {return nil}
        for v in views {
            for w in v.workspaces {append(&stands,w.revision)}
            for b in v.branches {append(&stands,..b.terms.adds[:])}
        }
    }
    return stands[:]
}

// What became of the backup of a branch that was removed.
Backup_End :: enum u8 {
    None,   // it has none of its own
    Ended,
    Unsaid, // the server did not answer, and may keep one
}

// Ends the heads of this device up to those of tips, where a branch removed
// from the repository local stood, but those another workspace or branch of
// this machine reaches: the user's word, whatever else the server keeps. What
// such a one stands on and only they held gets heads of its own in the same
// write.
@(private)
backup_end :: proc(s:^store.Store,t:^remote.Machine,local:vcs.Repo_Id,tips:[]vcs.Revision) -> Backup_End {
    l,linked:=remote.machine_link_of(t,local)
    if !linked {return .None}
    if role,_:=remote.machine_role(t,l.repo);role<.Writer {return .None}
    stands:=lines_stand(s,t,l)
    if stands==nil {return .Unsaid}
    g:vcs.Graph_Index
    vcs.graph_init(&g,context.temp_allocator)
    for list in ([][]vcs.Revision{tips,stands}) {
        if vcs.graph_extend(&g,s,list)!=.None {return .Unsaid}
    }
    se:remote.Session
    if remote.machine_dial(t,l.server,&se,within=BACKUP_WAIT)!=.None {return .Unsaid}
    defer remote.session_close(&se)
    refs,re:=refs_sync(t,&se,l)
    if re!=.None {return .Unsaid}
    ended,rest:=make([dynamic]vcs.Revision,context.temp_allocator),make([dynamic]vcs.Revision,context.temp_allocator)
    for b in refs.branches {append(&rest,b.target)}
    for h in refs.heads {
        if h.key!=t.identity.key {continue} // another device ends its own when it likes
        ends:=vcs.graph_reaches(&g,tips,h.target) && !vcs.graph_reaches(&g,stands,h.target)
        append(ends?&ended:&rest,h.target)
    }
    if len(ended)==0 {return .None}
    for x in rest {_=vcs.graph_extend(&g,s,{x})} // one this store lacks holds nothing it knows of
    held,lost:=make([]bool,len(g.revisions),context.temp_allocator),make([]bool,len(g.revisions),context.temp_allocator)
    left,kept:=make([dynamic]vcs.Revision,context.temp_allocator),make([dynamic]vcs.Revision,context.temp_allocator)
    if vcs.graph_mark(&g,rest[:],held)!=.None || vcs.graph_mark(&g,ended[:],lost)!=.None || vcs.graph_mark(&g,stands,held,&left)!=.None {return .Unsaid}
    for r in left {
        if !lost[g.lookup[r]] {continue}
        newest:=true
        for other in left {newest&&=other==r || !lost[g.lookup[other]] || !vcs.graph_is_ancestor(&g,r,other)}
        if newest {append(&kept,r)}
    }
    if remote.machine_refs_end(t,l.repo,ended[:])!=.None {return .Unsaid}
    if _,he:=remote.head_set(&se,l.repo,{},ended[:],kept[:]);he!=.None {return .Unsaid}
    remote.machine_refs_sync(t,&se,l.repo)
    return .Ended
}

// A head the server keeps of this device.
Head_View :: struct {
    commit:string,       // the id of its commit, as it is shown
    revision:vcs.Revision,
    description:string,  // its first line
    at:i64,              // ns since the Unix epoch: when it was backed up
    abandoned:bool,      // no workspace or branch of this machine goes on with it, or with a later version of its commit, and no backup would send it again
}

// The heads the server keeps of this device in the workspace's
// repository, the oldest backup first, as it says now.
heads :: proc(p:^Project,t:^remote.Machine,out:^[dynamic]Head_View,allocator:=context.temp_allocator,cancel:^bool=nil) -> vcs.Error {
    l:=project_of(p,t) or_return
    se:remote.Session
    remote.machine_dial(t,l.server,&se,cancel) or_return
    defer remote.session_close(&se)
    refs_sync(t,&se,l) or_return
    return heads_view(p,t,&se,l,out,allocator)
}

@(private="file")
heads_view :: proc(p:^Project,t:^remote.Machine,se:^remote.Session,l:remote.Link,out:^[dynamic]Head_View,allocator:runtime.Allocator) -> vcs.Error {
    s:=p.workspace.repo.s
    list,e:=remote.heads_list(se,l.repo)
    if e!=.None {return remote.machine_said(t,se,e)}
    used:=make([dynamic]vcs.Revision,context.temp_allocator)
    stands:=lines_stand(s,t,l)
    append(&used,..stands)
    if _,lines,ok:=vcs.workspace_lines(s,p.workspace.root);ok {append(&used,..lines)}
    g:=graph_of(s,used[:])
    // Changes backed up before their commit (wip_push) go on in the working copy as it is now.
    open:=make(map[vcs.Commit_Id]struct{},context.temp_allocator)
    for at in stands {
        if c,ce:=vcs.commit_get(s,at,context.temp_allocator);ce==.None {open[c.id]={}}
    }
    for h in list {
        goes_on:=vcs.graph_reaches(&g,used[:],h.target)
        if c,ce:=vcs.commit_get(s,h.target,context.temp_allocator);ce==.None {goes_on||=c.id in open}
        v:=Head_View{revision=h.target,at=h.at,abandoned=stands!=nil && !goes_on}
        v.commit,v.description=move_commit(s,h.target,allocator)
        if _,ae:=append(out,v);ae!=nil {return .Out_Of_Memory}
    }
    return .None
}

// Ends the head of this device text names by its commit's id or revision, or
// with "all" every abandoned one: how many ended. Its commits stay in this
// machine's log, when they are in it, and nowhere else. One a branch or a
// workspace goes on with goes up again with the next backup.
heads_retire :: proc(p:^Project,t:^remote.Machine,text:string,cancel:^bool=nil) -> (retired:int,error:vcs.Error) {
    l:=project_of(p,t) or_return
    writer(t,l) or_return
    se:remote.Session
    remote.machine_dial(t,l.server,&se,cancel) or_return
    defer remote.session_close(&se)
    refs_sync(t,&se,l) or_return
    list:=make([dynamic]Head_View,context.temp_allocator)
    heads_view(p,t,&se,l,&list,context.temp_allocator) or_return
    lower:=strings.to_lower(text,context.temp_allocator)
    targets:=make([dynamic]vcs.Revision,context.temp_allocator)
    for &h in list {
        if text=="all"?h.abandoned:len(lower)>=COMMIT_TEXT_MIN && (strings.has_prefix(h.commit,lower) || strings.has_prefix(lower,h.commit) || strings.has_prefix(hex(h.revision[:]),lower)) {append(&targets,h.revision)}
    }
    if text!="all" && len(targets)!=1 {
        t.why=fmt.tprintf("%q names no single head of this device: "+vcs.PROGRAM+" log --backups lists them",text)
        return 0,.Invalid_Argument
    }
    if len(targets)==0 {return 0,.None}
    remote.machine_refs_end(t,l.repo,targets[:]) or_return
    e:vcs.Error
    retired,e=remote.head_retire(&se,l.repo,targets[:])
    if e!=.None {return 0,remote.machine_said(t,&se,e)}
    remote.machine_refs_sync(t,&se,l.repo)
    return
}

// Only the old working line can have been abandoned. Other workspaces
// may have been rebased by the same operation and still need their backups.
@(private)
backup_abandoned :: proc(w:^vcs.Workspace,t:^remote.Machine,previous:vcs.Revision) {
    if previous==vcs.repo_working(&w.repo) {return}
    why:=t.why
    defer t.why=why
    backup_end(w.repo.s,t,w.repo.id,{previous})
}
