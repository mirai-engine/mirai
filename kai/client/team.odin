package client

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:std/base"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// Linking, cloning and synchronizing a workspace with a personal or team
// repository. Local commits and undo survive an outage. A pull can still
// integrate history and files a previous connection brought.

// What a project pushes to and is pulled from by default.
BRANCH_DEFAULT :: "main"
BACKUP_WAIT :: 2*time.Second // how long a commit that is made waits for a server that does not answer before it returns

// The team repository the workspace is.
project_of :: proc(p:^Project,t:^remote.Machine) -> (l:remote.Link,error:vcs.Error) {
    ok:bool
    if l,ok=remote.machine_link_of(t,p.workspace.repo.id);!ok {
        t.why=link_missing_why(t,p.workspace.repo.id,p.workspace.root,p.host)
        return {},.Missing
    }
    return l,.None
}

link_missing_why :: proc(t:^remote.Machine,id:vcs.Repo_Id,root:string,host:Host) -> string {
    return "this project has not been pushed yet: "+vcs.PROGRAM+" push shares it"
}

// The title a project's repository takes: what its host names it, else its
// folder's name.
project_title :: proc(root:string,host:=Host{}) -> string {
    if host.title!=nil {
        if title:=host.title(host.data,root);title!="" {return title[:min(len(title),vcs.NAME_MAX)]}
    }
    title:=strings.trim_right(root,"/\\")
    if cut:=strings.last_index_any(title,"/\\");cut>=0 {title=title[cut+1:]}
    return title[:min(len(title),vcs.NAME_MAX)]
}

// The team and repository a local repository is linked to, or Missing with t.why.
repo_link_of :: proc(repo:vcs.Repo_Id,t:^remote.Machine,root:="",host:=Host{}) -> (l:remote.Link,error:vcs.Error) {
    linked:bool
    if l,linked=remote.machine_link_of(t,repo);linked {return l,.None}
    t.why=link_missing_why(t,repo,root,host)
    return {},.Missing
}

// First push reuses the local id, so a retry can recover a lost reply.
project_join :: proc(p:^Project,t:^remote.Machine,owner:authority.Owner,visibility:authority.Visibility) -> (l:remote.Link,error:vcs.Error) {
    r:=&p.workspace.repo
    if _,ok:=remote.machine_link_of(t,r.id);ok {return {},.Invalid_Argument}
    se:remote.Session
    remote.machine_connect(t,&se) or_return
    defer remote.session_close(&se)
    x:=authority.Repo{id=r.id,owner=owner,name=project_title(p.workspace.root,p.host),visibility=visibility}
    if e:=remote.repo_create(&se,x);e!=.None {
        if se.refusal!=.Exists {return {},remote.machine_said(t,&se,e)}
        x.id=first_push_repo(t,&se,x) or_return
    } else {
        held:=remote.machine_repo_refresh(t,&se,x.id) or_return
        if held.owner!=owner || held.visibility!=visibility {return {},.Invalid_Argument}
    }
    l={local=r.id,repo=x.id,server=strings.clone(t.server,context.temp_allocator)}
    remote.machine_link(t,l) or_return
    return
}

// A retry can find its own id. For a different id, only attach to an
// empty repository created in advance with exactly the requested settings.
@(private)
first_push_repo :: proc(t:^remote.Machine,se:^remote.Session,x:authority.Repo) -> (id:vcs.Repo_Id,error:vcs.Error) {
    remote.machine_refresh(t,se) or_return
    for id in remote.machine_repo_ids(t) {
        held:=remote.machine_repo(t,id) or_return
        if held.owner!=x.owner || held.visibility!=x.visibility {continue}
        if id==x.id {return id,.None}
        if held.name!=x.name {continue}
        if role,_:=remote.machine_role(t,id);role<.Writer {break}
        refs,_:=remote.refs_read(se,id) or_return
        if len(refs.branches)+len(refs.heads)+len(refs.moves)>0 || refs.private_overlay!={} {break}
        return id,.None
    }
    t.why="a repository with that name already exists. Check its visibility or use "+vcs.PROGRAM+" clone"
    return {},.Invalid_Argument
}

project_link :: proc(p:^Project,t:^remote.Machine,repo:vcs.Repo_Id) -> vcs.Error {
    return remote.machine_link(t,{local=p.workspace.repo.id,server=t.server,repo=repo})
}

// A shared branch of a repository, or a commit another machine of the team
// backed up of it.
Shared_Branch :: struct {
    name:string,     // a commit's: person@device, as the team names that machine, for its newest; with /<commit id> for the others
    target:vcs.Revision,
    here:bool,       // its history is in the store: a log and a diff of names read it
    by:vcs.Key,      // the machine that backed it up; zero for a shared branch
    protected:bool,  // a shared branch that stays when main takes it in, until an admin says otherwise
}

// The shared branches of a repository of team, then what each other machine of
// the team backed up of it, its newest commit first, as the server said last,
// in allocator.
repo_branches :: proc(t:^remote.Machine,repo:vcs.Repo_Id,out:^[dynamic]Shared_Branch,allocator:=context.temp_allocator) -> vcs.Error {
    refs,e:=remote.machine_refs(t,repo)
    if e==.Missing {return .None}
    if e!=.None {return e}
    add :: proc(s:^store.Store,out:^[dynamic]Shared_Branch,name:string,target:vcs.Revision,by:vcs.Key,protected:bool,allocator:runtime.Allocator) -> vcs.Error {
        text:=clone(name,allocator) or_return
        if _,ae:=append(out,Shared_Branch{text,target,store.chunk_has(s,target),by,protected});ae!=nil {return .Out_Of_Memory}
        return .None
    }
    for b in refs.branches {add(t.store,out,b.name,b.target,{},b.protected,allocator) or_return}
    o:=repo_directory(t,repo)
    for i:=0;i<len(refs.heads); {
        h:=refs.heads[i]
        end:=i+1
        for end<len(refs.heads) && refs.heads[end].key==h.key {end+=1}
        lines:=refs.heads[i:end]
        i=end
        if h.key==t.identity.key {continue}
        slice.sort_by(lines,proc(a,b:authority.Head) -> bool {return a.at>b.at})
        name:=member_text(&o,h.key)
        for line,k in lines {
            shown:=name
            if k>0 {
                target:=line.target
                id:=hex(target[:COMMIT_TEXT/2])
                if c,ce:=vcs.commit_get(t.store,line.target,context.temp_allocator);ce==.None {id=commit_text(c.id)}
                shown=fmt.tprintf("%s/%s",name,id)
            }
            add(t.store,out,shown,line.target,h.key,false,allocator) or_return
        }
    }
    return .None
}

// The shared branches of the workspace's repository.
branches_shared :: proc(p:^Project,t:^remote.Machine,out:^[dynamic]Shared_Branch,allocator:=context.temp_allocator) -> vcs.Error {
    l:=project_of(p,t) or_return
    return repo_branches(t,l.repo,out,allocator)
}

// The branch a repository is pulled from: main, else the first shared one;
// -1 when none.
branch_default :: proc(list:[]Shared_Branch) -> int {
    first:=-1
    for b,i in list {
        if b.by!={} {continue}
        if b.name==vcs.BRANCH_DEFAULT {return i}
        if first<0 {first=i}
    }
    return first
}

// Makes root a workspace of a repository of a team: a folder that is not
// there yet or is empty, or the workspace a pull of the same repository left
// there. Any other workspace is refused: nothing is linked or merged into a
// history the repository did not start. The files come with pull.
project_clone :: proc(p:^Project,t:^remote.Machine,root:string,s:^store.Store,repo:vcs.Repo_Id,host:=Host{},allocator:=context.allocator) -> vcs.Error {
    if project_exists(root) {
        project_open(p,root,s,host,allocator) or_return
        if l,ok:=remote.machine_link_of(t,p.workspace.repo.id);!ok || l.server!=t.server || l.repo!=repo {
            project_close(p)
            t.why="that folder is a workspace already, and not one of this repository: choose another location"
            return .Invalid_Argument
        }
        return .None
    }
    if above:=workspace_over(root);above!="" {
        t.why=fmt.tprintf("%s is inside the workspace at %s: choose a folder outside it",root,above)
        return .Invalid_Argument
    }
    if os.exists(root) {
        entries,error:=os.read_all_directory_by_path(root,context.temp_allocator)
        if !os.is_dir(root) || error!=nil || len(entries)>0 {
            t.why="that folder is not empty: choose another location, or an empty folder"
            return .Invalid_Argument
        }
    } else if os.make_directory_all(root)!=nil {
        t.why="that folder could not be made: choose a location this user may write"
        return .Io
    }
    project_start(p,root,s,host,allocator) or_return
    // The workspace stays, open and its lock this caller's, only when it is the repository's.
    if e:=project_link(p,t,repo);e!=.None {
        project_close(p)
        project_forget(root)
        return e
    }
    return .None
}

// What a pull did, for whoever says it.
Pulled :: struct {
    name:string,           // what it took, in the temp allocator
    revision:vcs.Revision, // the working commit, made or kept
    conflicts:u32,         // files in conflict in its tree
    up_to_date:bool,       // the working copy held it already: nothing changed
    offline:bool,          // the server did not answer: it took what an earlier pull brought
    chunks:i64,            // that came
    bytes:i64,
}

// Brings what another machine shared and takes it into the working copy. From
// the server come the refs of the repository, the history of what they name,
// the files of target (a shared branch or the person@device of a machine's
// newest commit; "" is the shared one of the branch the workspace is on, main
// when the team shares none) and, where it and the working copy both moved,
// the files of what they started from; a file of any other commit stays there
// until something reads it (files_ensure). Then integrate merges target in.
// With the server away it takes target as an earlier pull brought it, and
// says so in offline. Missing, with t.why, when the team shares no such thing
// or its files never came.
pull :: proc(p:^Project,t:^remote.Machine,target:string,changed:^[dynamic]string,progress:^remote.Progress=nil,cancel:^bool=nil,allow_empty:=false) -> (pulled:Pulled,error:vcs.Error) {
    l:=project_of(p,t) or_return
    // What the server removed for good since leaves this machine once main
    // took it off the disk too.
    gone:=len(remote.obliterated(t.store,l.repo))
    defer gone_reclaim(t,l.repo,gone)
    se:remote.Session
    counted:remote.Progress
    if e:=repo_connect(t,l,&se,cancel);e==.None {
        se.progress=progress!=nil?progress:&counted
    } else if e==.Unreachable {
        pulled.offline=true
    } else {return {},e}
    defer if !pulled.offline {remote.session_close(&se)}
    refs:authority.Refs
    if !pulled.offline {refs=refs_sync(t,&se,l) or_return}
    name:=target
    at:vcs.Revision
    shared:bool
    if name=="" {
        // An implicit pull must never choose a stranger's device named "main".
        name=strings.clone(branch_current(&p.workspace),context.temp_allocator)
        at,shared=branch_shared(p,t,name)
        if !shared {
            name=vcs.BRANCH_DEFAULT
            at,shared=branch_shared(p,t,name)
        }
        if !shared || reaches(t.store,{vcs.repo_working(&p.workspace.repo)},at) {
            other,device:=own_target(p,t,false) or_return
            if other!={} {at,name,shared=other,device,true}
        }
    } else {at,shared=shared_find(t,l,name)}
    pulled.name=name
    if allow_empty && !shared && !pulled.offline && len(refs.branches)==0 && len(refs.heads)==0 {
        pulled.revision,pulled.up_to_date=vcs.repo_working(&p.workspace.repo),true
        private_pull(p,t,&se,l.repo,refs.private_overlay,changed,&pulled) or_return
        return
    }
    if !shared {
        t.why=name==vcs.BRANCH_DEFAULT?fmt.tprintf("nobody pushed %s yet%s: push from a machine that has the project",name,pulled.offline?", as the server said last":""):fmt.tprintf("%q names no branch or backup on the server. "+vcs.PROGRAM+" branch lists its shared branches and the machines that backed up",target)
        return pulled,.Missing
    }
    if !pulled.offline {files_merging(p,t,&se,l,at) or_return}
    integrated,e:=integrate(p,t,at,name,changed)
    if e!=.None && pulled.offline {t.why=fmt.tprintf("the server does not answer, and %s",t.why)}
    pulled.revision,pulled.conflicts,pulled.up_to_date=integrated.revision,integrated.conflicts,integrated.up_to_date
    if e==.None && !pulled.offline {private_pull(p,t,&se,l.repo,refs.private_overlay,changed,&pulled) or_return}
    return pulled,e
}

// Refresh refs, membership and device names together, including changes
// made by a second machine since this one last signed in.
@(private)
refs_sync :: proc(t:^remote.Machine,se:^remote.Session,l:remote.Link) -> (refs:authority.Refs,error:vcs.Error) {
    refs=remote.machine_refs_sync(t,se,l.repo) or_return
    x:=remote.machine_repo_refresh(t,se,l.repo) or_return
    if t.user_id!={} && t.server==l.server {remote.machine_devices_refresh(t,se,x.owner) or_return}
    return
}

// What name is among what the team shares of the repository of l, as its
// server said last: a shared branch, or the newest commit of a machine.
@(private)
shared_find :: proc(t:^remote.Machine,l:remote.Link,name:string) -> (target:vcs.Revision,found:bool) {
    list:=make([dynamic]Shared_Branch,context.temp_allocator)
    if repo_branches(t,l.repo,&list)!=.None {return}
    o:=repo_directory(t,l.repo)
    for b in list {
        if b.by=={} {
            if b.name==name {return b.target,true}
            continue
        }
        if b.name!=name && (name=="" || name!=device_name(&o,b.by) || b.name!=member_text(&o,b.by)) {continue}
        if found {return {},false}
        target,found=b.target,true
        if c,wip:=wip_commit(t.store,target);wip && len(c.parents)>0 {target=c.parents[0]}
    }
    return
}

// Brings the files a merge of target into the working copy reads: target's
// and, where both moved, those of what they started from.
@(private)
files_merging :: proc(p:^Project,t:^remote.Machine,se:^remote.Session,l:remote.Link,target:vcs.Revision) -> vcs.Error {
    w:=&p.workspace
    working:=vcs.repo_working(&w.repo)
    files_bring(t,se,w,l,target,{working}) or_return
    for base in merge_bases(&w.repo,{working,target}) {files_bring(t,se,w,l,base,{working,target}) or_return}
    return .None
}

// What a merge of parents reads besides them: the merge bases of each and the
// one before it (vcs.parents_tree), in the temp allocator; none while the
// history of a parent is not here.
@(private)
merge_bases :: proc(r:^vcs.Repo,parents:[]vcs.Revision) -> []vcs.Revision {
    out:=make([dynamic]vcs.Revision,context.temp_allocator)
    if len(parents)<2 || vcs.graph_extend(&r.graph,r.s,parents)!=.None {return nil}
    bases:=make([dynamic]vcs.Revision,context.temp_allocator)
    for parent,k in parents[1:] {
        if vcs.graph_merge_bases(&r.graph,parents[k],parent,&bases)!=.None {continue}
        for base in bases {
            if !slice.contains(parents,base) && !slice.contains(out[:],base) {append(&out,base)}
        }
    }
    return out[:]
}

// Brings the files of revision a checkout of w writes, those of a partial one
// at past too.
@(private)
files_bring :: proc(t:^remote.Machine,se:^remote.Session,w:^vcs.Workspace,l:remote.Link,revision:vcs.Revision,held:[]vcs.Revision,past:[]string=nil) -> vcs.Error {
    own:=l.local==w.repo.id
    if own {gone_take(t,w,l) or_return}
    only:=own?w.state.only[:]:nil
    if len(only)>0 && len(past)>0 {only=slice.concatenate([][]string{only,past},context.temp_allocator)}
    e:=remote.fetch_files(se,w.repo.s,l.repo,revision,held,only)
    if e!=.None {t.why=strings.clone(remote.session_why(se,e),context.temp_allocator)}
    return e
}

// Brings the files of revision from the server when this machine lacks any,
// so a switch, a restore or a diff of its contents reads them: what a commit
// this machine never stood on needs first, with its history when that is
// what the server said last and did not send yet. It asks the server nothing
// when they are here.
files_ensure :: proc(p:^Project,t:^remote.Machine,revision:vcs.Revision,progress:^remote.Progress=nil,cancel:^bool=nil) -> vcs.Error {
    s:=p.workspace.repo.s
    l,linked:=remote.machine_link_of(t,p.workspace.repo.id)
    if linked {gone_take(t,&p.workspace,l) or_return}
    lacking,e:=remote.files_lacking(s,revision,nil,p.workspace.state.only[:],p.workspace.obliterated)
    if e!=.Missing && e!=.None {return e}
    if e==.None && len(lacking)==0 {return .None}
    if !linked {
        t.why="files of that commit are not on this machine, and the project is not linked to a server"
        return .Missing
    }
    se:remote.Session
    repo_connect(t,l,&se,cancel) or_return
    defer remote.session_close(&se)
    se.progress=progress
    if e==.Missing {refs_sync(t,&se,l) or_return}
    return files_bring(t,&se,&p.workspace,l,revision,nil)
}

// What a push or a backup sent.
Pushed :: struct {
    chunks:i64,
    bytes:i64,     // as files hold them
    server:string, // host:port, in the temp allocator
    branch:string, // that a push moved, in the temp allocator
    taken:[]string, // the team's branches that went with it, main holding them whole
    ended:int,      // older backups of the working copy a wip_push with nothing to send ended
    left:int,       // those of this device it did not: of changes other than the working copy's
}

// What a push takes besides the working copy.
Push_Options :: struct {
    closing:string, // describes the working commit it closes
    team:vcs.Team_Id,
    public:bool,
    retry:bool,     // the branch is pulled into the working copy first, so a push another machine's stopped lands
}

// The branch a push of w shares, the one w is on, in the temp allocator:
// refused, with t.why, on none.
@(private)
push_branch :: proc(w:^vcs.Workspace,t:^remote.Machine) -> (name:string,error:vcs.Error) {
    name=strings.clone(branch_current(w),context.temp_allocator)
    if name=="" {
        t.why="a push shares the branch the workspace is on, and it is on none: "+vcs.PROGRAM+" branch <name> makes one here"
        return "",.Invalid_Argument
    }
    return name,branch_name_check(t,name)
}

// Pushes the branch the workspace is on to the shared one of its name for
// the whole team: writes the working commit as closed (push_closed), sends what
// the server lacks, moves the branch there from where this machine saw it,
// and only then closes the working commit in the operation log, in one
// operation. Until the server moved the branch the log and the working
// copy are as they were: whatever refuses it (a file in conflict, a plugin
// pin nobody can fetch, a team it is not in or does not write in, a file
// another holds: Locked, a server that does not answer, a branch that moved
// past it, another machine that pushed meanwhile: Stale) or cuts it
// leaves no operation, and a redo has nothing to do again. One cut between the server's move and the operation
// leaves the branch on the closed commit and the working commit open: the
// next pull stands the working copy on it (integrate). Nothing of another
// machine is ever dropped.
push :: proc(p:^Project,t:^remote.Machine,options:Push_Options,changed:^[dynamic]string,progress:^remote.Progress=nil,cancel:^bool=nil) -> (revision:vcs.Revision,pushed:Pushed,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    name:=push_branch(w,t) or_return
    push_conflicts(p,t,"") or_return
    if why:=push_refused(p);why!="" {
        t.why=why
        return {},{},.Invalid_Argument
    }
    l:=push_link(p,t,options) or_return
    writer(t,l) or_return
    gone:=options.retry?len(remote.obliterated(t.store,l.repo)):0
    defer if options.retry {gone_reclaim(t,l.repo,gone)}
    se:remote.Session
    remote.machine_dial(t,l.server,&se,cancel) or_return
    defer remote.session_close(&se)
    counted:remote.Progress
    se.progress=progress!=nil?progress:&counted
    refs:=refs_sync(t,&se,l) or_return
    // A retry integrates only the shared branch. A new branch has no
    // predecessor, even when a device happens to have the same name.
    if at:=authority.refs_branch(&refs,name);options.retry && at!={} {
        files_merging(p,t,&se,l,at) or_return
        integrate(p,t,at,name,changed) or_return
        push_conflicts(p,t,fmt.tprintf("the pull took %s, and ",name)) or_return
    }
    push_descends(p,t,&refs,name,vcs.repo_working(r)) or_return
    if (remote.machine_repo(t,l.repo) or_return).visibility==.Public {
        secrets_refuse(r.s,&r.graph,t,"the push",{authority.refs_branch(&refs,name)},vcs.repo_working(r),vcs.repo_working(r)) or_return
    }
    closes:bool
    revision,closes=push_closed(p,t,options.closing) or_return
    if error=push_send(p,t,&se,l,&refs,name,revision);error!=.None {return {},{},error}
    if closes {
        if _,e:=close_as(w,revision);e!=.None {
            t.why=fmt.tprintf("%s is pushed, and this machine did not record it as committed (%s): "+HOW_PULL+" does",name,vcs.error_text(e))
            return {},{},e
        }
    }
    if _,_,e:=private_sync(w,t,&se,l.repo,refs.private_overlay,true,changed);e!=.None {
        if authority.refs_branch(&refs,name)!=revision {
            t.why=fmt.tprintf("%s was pushed. Private sync stopped: %s",name,t.why!=""?t.why:vcs.error_text(e))
        }
        return revision,{},e
    }
    heads_settle(r.s,t,&se,l,revision)
    pushed=pushed_of(&se)
    pushed.branch=name
    if now,re:=remote.machine_refs(t,l.repo);re==.None && name==vcs.BRANCH_DEFAULT && authority.refs_branch(&refs,name)!=revision {
        gone:=make([dynamic]string,context.temp_allocator)
        #reverse for m in now.moves {
            if m.name==name {break}
            if m.why==.Merge {append(&gone,m.name)}
        }
        pushed.taken=gone[:]
    }
    return
}

// Refuses a push while the working copy holds files in conflict, naming
// the first of them: the team's machines take what a shared branch names as it is.
@(private)
push_conflicts :: proc(p:^Project,t:^remote.Machine,after:string) -> vcs.Error {
    w:=&p.workspace
    c:=vcs.commit_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator) or_return
    totals:=vcs.tree_totals(w.repo.s,c.tree) or_return
    if totals.conflicts==0 {return .None}
    NAMED :: 3
    names:=make([dynamic]string,context.temp_allocator)
    for m in w.state.conflicts {
        if len(names)==NAMED {append(&names,"...");break}
        append(&names,m.path)
    }
    t.why=fmt.tprintf("%s%d %s in conflict (%s): resolve %s with "+HOW_RESOLVE+", then push again. Your changes stay as they were",after,totals.conflicts,totals.conflicts==1?"file is":"files are",strings.join(names[:],", ",context.temp_allocator),totals.conflicts==1?"it":"them")
    return .Invalid_Argument
}

// Sends revision to the server and moves the shared branch name to it from
// where refs say it is. It leaves no head of this device: the branch keeps it.
@(private)
push_send :: proc(p:^Project,t:^remote.Machine,se:^remote.Session,l:remote.Link,refs:^authority.Refs,name:string,revision:vcs.Revision) -> vcs.Error {
    writer(t,l) or_return // a role the refs' reading found taken back is said before anything goes up
    m,e:=remote.publish(se,p.workspace.repo.s,l.repo,name,authority.refs_branch(refs,name),revision,refs_targets(refs))
    switch {
    case e==.None:
    case e==.Locked:
        locked_why(t,se,l)
        return e
    case m.lacking>0:
        t.why="the server does not hold the commit whole after the upload: push again"
        return e
    case: return push_said(t,se,e)
    }
    remote.machine_refs_sync(t,se,l.repo)
    if m.held!=revision {
        t.why=fmt.tprintf("someone pushed %s meanwhile: "+HOW_PULL+" takes it, then push again",name)
        return .Stale
    }
    return .None
}

@(private)
pushed_of :: proc(se:^remote.Session) -> Pushed {
    server:=se.server
    return {chunks=sync.atomic_load(&se.progress.chunks),bytes=sync.atomic_load(&se.progress.bytes),server=strings.clone(remote.server_host(server),context.temp_allocator)}
}

// Sends revision and what it reaches to the server as a head of this device,
// in place of those it amends (heads_replaced).
@(private)
push_to :: proc(s:^store.Store,t:^remote.Machine,se:^remote.Session,l:remote.Link,refs:^authority.Refs,revision:vcs.Revision) -> vcs.Error {
    writer(t,l) or_return
    ended:=heads_replaced(s,t,l,refs,revision)
    if len(ended)>0 {remote.machine_refs_end(t,l.repo,ended) or_return}
    if e:=remote.push_head(se,s,l.repo,revision,refs_targets(refs),ended);e!=.None {return push_said(t,se,e)}
    return .None
}

// Every commit the refs name, whose history the server holds whole, in the temp allocator.
@(private)
refs_targets :: proc(refs:^authority.Refs) -> []vcs.Revision {
    targets:=make([dynamic]vcs.Revision,0,len(refs.branches)+len(refs.heads),context.temp_allocator)
    for b in refs.branches {append(&targets,b.target)}
    for h in refs.heads {append(&targets,h.target)}
    return targets[:]
}

// Says in t.why what stopped the upload of a commit.
@(private)
push_said :: proc(t:^remote.Machine,se:^remote.Session,e:vcs.Error) -> vcs.Error {
    t.why=e==.Missing?"a file of the commit is neither on this machine nor on the server: "+vcs.PROGRAM+" restore of a commit that holds it brings it, then commit or push again":strings.clone(remote.session_why(se,e),context.temp_allocator)
    return e
}

// Whether this device writes in the repository of l: Unauthorized, with t.why, otherwise.
@(private)
writer :: proc(t:^remote.Machine,l:remote.Link) -> vcs.Error {
    if role,_:=remote.machine_role(t,l.repo);role>=.Writer {return .None}
    // A role an admin gave since the team was read counts: it is read again before a refusal.
    se:remote.Session
    if remote.machine_dial(t,l.server,&se)==.None {
        if x,e:=remote.machine_repo_refresh(t,&se,l.repo);e==.None && t.user_id!={} && t.server==l.server {
            remote.machine_devices_refresh(t,&se,x.owner)
        }
        remote.session_close(&se)
    }
    if role,_:=remote.machine_role(t,l.repo);role>=.Writer {return .None}
    t.why="only a writer of the repository backs up and pushes: ask the owner for write access"
    return .Unauthorized
}

// What a push moves its branch to: the working commit when it changed a
// file, has a description or merges, as closing describes it and written to
// the store alone (vcs.commit_close), which the push closes once the
// server took it (closes); or the working copy's parent when there is
// nothing to close.
@(private)
push_closed :: proc(p:^Project,t:^remote.Machine,closing:string) -> (revision:vcs.Revision,closes:bool,error:vcs.Error) {
    w:=&p.workspace
    working:=vcs.repo_working(&w.repo)
    c:=vcs.commit_get(w.repo.s,working,context.temp_allocator) or_return
    diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
    diff(w,working,&diffs) or_return
    switch {
    // A message about a private rotation must not create an empty public
    // commit or disclose its description.
    case len(diffs)==0 && c.description=="" && len(c.parents)==1 && os.exists(path_join(w.root,vcs.PRIVATE_FILE)):
        return c.parents[0],false,.None
    case closing!="":
        revision=vcs.commit_close(&w.repo,closing) or_return
        return revision,true,.None
    case len(diffs)>0 || c.description!="" || len(c.parents)>1: return working,true,.None
    case len(c.parents)==0:
        t.why="the project has nothing to push yet: change a file first"
        return {},false,.Invalid_Argument
    }
    return c.parents[0],false,.None
}

// Closes the working commit as closed, the revision of it the server
// holds (vcs.commit_close wrote it, or it is the working commit as it is), in
// one operation, and leaves the files alone: what they hold beyond it is the
// new working commit's once the snapshot records it.
@(private)
close_as :: proc(w:^vcs.Workspace,closed:vcs.Revision) -> (revision:vcs.Revision,error:vcs.Error) {
    r:=&w.repo
    c:=vcs.commit_get(r.s,closed,context.temp_allocator) or_return
    // Said first: cut between the two, the files still hold what the working commit does.
    vcs.workspace_from(w,c.tree) or_return
    vcs.commit_new(r,{vcs.repo_working(r)},closing=c.description,closed=closed) or_return
    report:=snapshot(w) or_return
    return report.revision,.None
}

// Whether working holds where the shared branch name is now, so a push
// from it moves the branch forward: a push that would drop what another
// machine pushed is refused until a pull takes it.
@(private)
push_descends :: proc(p:^Project,t:^remote.Machine,refs:^authority.Refs,name:string,working:vcs.Revision) -> vcs.Error {
    target:=authority.refs_branch(refs,name)
    if target=={} {return .None}
    g:=&p.workspace.repo.graph
    vcs.graph_extend(g,p.workspace.repo.s,{working,target}) or_return
    if !vcs.graph_is_ancestor(g,target,working) {
        c,_:=vcs.commit_get(p.workspace.repo.s,target,context.temp_allocator)
        t.why=fmt.tprintf("%s is at %s, which this working copy does not hold, so a push would drop it: "+HOW_PULL+" takes it, then push again (--retry does both)",name,commit_text(c.id))
        return .Stale
    }
    return .None
}

// What a push says it did, in the temp allocator.
push_text :: proc(commit:string,pushed:Pushed) -> string {
    text:=pushed.chunks==0?fmt.tprintf("Pushed %s to %s on %s: the server had it all.",commit,pushed.branch,pushed.server):fmt.tprintf("Pushed %s to %s and uploaded %s to %s.",commit,pushed.branch,base.bytes_text(pushed.bytes),pushed.server)
    if len(pushed.taken)>0 {text=fmt.tprintf("%s The server removed %s because main holds all of it.",text,strings.join(pushed.taken,", ",context.temp_allocator))}
    return text
}

// What a backup says it did, in the temp allocator.
backup_text :: proc(pushed:Pushed) -> string {
    if pushed.chunks==0 {return fmt.tprintf("It is on %s already.",pushed.server)}
    return fmt.tprintf("Backed up on %s: uploaded %s.",pushed.server,base.bytes_text(pushed.bytes))
}

// Closes the working commit, described by closing when given, on this
// machine: it asks the server nothing (backup sends it after). With
// paths, only the files under them close and the rest stay in the new working
// commit (split). A working commit with one parent, no file and no
// description, with none given, has nothing to close.
commit :: proc(p:^Project,t:^remote.Machine,closing:string,paths:[]string,changed:^[dynamic]string) -> (revision:vcs.Revision,error:vcs.Error) {
    w:=&p.workspace
    snapshot_said(w,t) or_return
    text:Maybe(string)
    if closing!="" {text=closing}
    if len(paths)>0 {
        refused:string
        if revision,_,error=split(p,t,"@",paths,text,&refused);error!=.None {
            if refused!="" {t.why=refused}
        }
        return
    }
    working:=vcs.repo_working(&w.repo)
    c:=vcs.commit_get(w.repo.s,working,context.temp_allocator) or_return
    diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
    diff(w,working,&diffs) or_return
    if len(diffs)==0 && c.description=="" && closing=="" && len(c.parents)<=1 {
        t.why="you have no changes: change a file or give a description, then commit"
        return {},.Invalid_Argument
    }
    working_new(w,nil,"",changed,closing=text) or_return
    return revision_find(w,"@-")
}

// What a commit says of where it is, in the temp allocator.
committed_text :: proc(p:^Project,t:^remote.Machine,commit:string) -> string {
    on:=branch_current(&p.workspace)
    commit:=on!=""?fmt.tprintf("%s to %s",commit,on):fmt.tprintf("%s to no branch",commit)
    l,linked:=remote.machine_link_of(t,p.workspace.repo.id)
    if !linked {return fmt.tprintf("Committed %s on this machine: the project has not been pushed yet.",commit)}
    if role,_:=remote.machine_role(t,l.repo);role<.Writer {return fmt.tprintf("Committed %s on this machine: a reader of the repository keeps its commits here.",commit)}
    return fmt.tprintf("Committed %s.",commit)
}

// What w could not version (vcs.skipped_add), its first names with why, as
// one line in the temp allocator; "" when nothing.
skipped_text :: proc(w:^vcs.Workspace) -> string {
    NAMED :: 3
    n:=len(w.skipped)
    if n==0 {return ""}
    b:=strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b,"Not versioned, as Kai cannot hold %s:",n==1?"it":fmt.tprintf("these %d",n))
    for x,i in w.skipped[:min(n,NAMED)] {fmt.sbprintf(&b,"%s %s (%s)",i>0?",":"",x.path,x.rule)}
    if n>NAMED {fmt.sbprintf(&b," and %d more, which "+vcs.PROGRAM+" status --ignored lists",n-NAMED)}
    strings.write_byte(&b,'.')
    return strings.to_string(b)
}

// Describes again the commit name names, one no shared branch of the project's
// team holds: what the team's machines took is theirs as it is.
describe :: proc(p:^Project,t:^remote.Machine,name,description:string) -> (rewritten:vcs.Revision,error:vcs.Error) {
    w:=&p.workspace
    snapshot_said(w,t) or_return
    revision:=revision_resolve(p,t,name) or_return
    unshared(p,t,revision,"describe a new commit instead") or_return
    if rewritten,error=vcs.commit_describe(&w.repo,revision,description);error!=.None {t.why=vcs.error_text(error)}
    return
}

// Adds the changes of the working copy to the last commit, the one it is on,
// which no shared branch holds; description, when given, describes it again.
amend :: proc(p:^Project,t:^remote.Machine,description:string) -> (amended:vcs.Revision,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    working:=vcs.commit_get(r.s,vcs.repo_working(r),context.temp_allocator) or_return
    empty:=vcs.commit_empty(r,&working) or_return
    why:=""
    switch {
    case len(working.parents)>1 || working.description!="": why="your changes have a description or a merge of their own: "+vcs.PROGRAM+" commit makes them a commit"
    case len(w.state.conflicts)>0: why="files are in conflict: "+vcs.PROGRAM+" resolve settles them first"
    case len(working.parents)==0: why="there is no commit yet: "+vcs.PROGRAM+" commit makes the first"
    case empty && description=="": why="you have no changes to add to the last commit, and gave no description with -m"
    }
    if why!="" {
        t.why=why
        return {},.Invalid_Argument
    }
    unshared(p,t,working.parents[0],vcs.PROGRAM+" commit makes a new one of your changes") or_return
    text:Maybe(string)
    if description!="" {text=description}
    against:vcs.Revision
    amended,against,error=vcs.commit_amend(r,working.parents[0],text)
    if against!={} {
        c:=vcs.commit_get(r.s,against,context.temp_allocator) or_return
        t.why=fmt.tprintf("commit %s of another branch is on the last commit, and would be left in conflict: "+vcs.PROGRAM+" commit makes a new one of your changes",commit_text(c.id))
    }
    return
}

// Refuses what would change revision when a shared branch of the project's team
// holds it, as the server said last, naming what does instead.
@(private)
unshared :: proc(p:^Project,t:^remote.Machine,revision:vcs.Revision,instead:string) -> vcs.Error {
    l,linked:=remote.machine_link_of(t,p.workspace.repo.id)
    if !linked {return .None}
    refs,e:=remote.machine_refs(t,l.repo)
    if e==.Missing {return .None}
    if e!=.None {return e}
    r:=&p.workspace.repo
    vcs.graph_extend(&r.graph,r.s,{revision}) or_return
    for b in refs.branches {
        vcs.graph_extend(&r.graph,r.s,{b.target}) or_return
        if vcs.graph_is_ancestor(&r.graph,revision,b.target) {
            t.why=fmt.tprintf("the server's %s holds that commit. %s",b.name,instead)
            return .Invalid_Argument
        }
    }
    return .None
}

// Takes the commit name names out of the log, one no shared branch holds, and
// puts the later ones on its parent. What it did leaves the files; what was not
// committed stays, and so does a backup of it on the server, which another
// workspace may still need. said: what it did, in the temp allocator.
drop :: proc(p:^Project,t:^remote.Machine,name:string,changed:^[dynamic]string,allocator:=context.temp_allocator) -> (said:string,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    target:=revision_resolve(p,t,name) or_return
    c:=vcs.commit_get(r.s,target,context.temp_allocator) or_return
    text:=commit_text(c.id)
    vcs.graph_extend(&r.graph,r.s,{target}) or_return
    elsewhere:=false
    for x in r.view.workspaces {elsewhere||=x.revision==target}
    why:=""
    switch {
    case target==vcs.repo_working(r): why="these are the changes of the working copy: "+vcs.PROGRAM+" restore @- drops them"
    case elsewhere: why=fmt.tprintf("commit %s is the changes of the working copy of another folder: "+vcs.PROGRAM+" restore @- there drops them",text)
    case !vcs.graph_reaches(&r.graph,r.view.heads[:],target): why=fmt.tprintf("commit %s is in no branch of this machine",text)
    case len(c.parents)==0: why=fmt.tprintf("commit %s is the first, and has none under it for the later ones to stand on: "+vcs.PROGRAM+" revert %s takes back what it did",text,text)
    case len(c.parents)>1: why=fmt.tprintf("commit %s is a merge: "+vcs.PROGRAM+" undo takes one back right after it, and "+vcs.PROGRAM+" revert the commits it brought",text)
    }
    if why!="" {
        t.why=why
        return "",.Invalid_Argument
    }
    unshared(p,t,target,fmt.tprintf(vcs.PROGRAM+" revert %s takes back what it did, in a new commit",text)) or_return
    before:=w.state.tree
    previous:=vcs.repo_working(r)
    against,e:=vcs.commit_drop(r,target,fmt.tprintf("drop %s",text))
    if against!={} {
        later:=vcs.commit_get(r.s,against,context.temp_allocator) or_return
        line,_,_:=strings.partition(later.description,"\n")
        t.why=fmt.tprintf("commit %s (%s) changes what %s did, and would be left in conflict: "+vcs.PROGRAM+" revert %s takes it back in a new commit, where you settle it",commit_text(later.id),line!=""?line:"no description",text,text)
    }
    if e!=.None {return "",e}
    vcs.workspace_update(w) or_return
    line,_,_:=strings.partition(c.description,"\n")
    said=fmt.tprintf("Dropped commit %s%s: "+vcs.PROGRAM+" undo brings it back.",text,line!=""?fmt.tprintf(" (%s)",line):"")
    backup_abandoned(w,t,previous)
    if n:=len(w.state.conflicts);n>0 {said=fmt.tprintf("%s Your changes conflict without it in %d %s: "+vcs.PROGRAM+" resolve lists and settles what does.",said,n,n==1?"file":"files")}
    return said,files_changed(w,before,changed,allocator)
}

// The commit text names: where a branch of the workspace stands, else a
// shared one (<name>@remote when the workspace has one of that name too) or the
// person@device of a machine that backed up, else what revision_find names in
// the workspace; t nil: the workspace alone. t.why says what a commit is
// named by otherwise.
revision_resolve :: proc(p:^Project,t:^remote.Machine,text:string) -> (revision:vcs.Revision,error:vcs.Error) {
    if t!=nil && vcs.view_branch(&p.workspace.repo.view,text)==nil {
        if l,linked:=remote.machine_link_of(t,p.workspace.repo.id);linked {
            if target,shared:=branch_shared(p,t,text);shared {return target,.None}
            if target,shared:=shared_find(t,l,text);shared {return target,.None}
        }
    }
    // An exact revision in History may be reachable only from a fetched remote tip.
    if revision,error=revision_find(&p.workspace,text);error!=.None && t!=nil {
        if len(text)==2*size_of(vcs.Revision) {
            if l,linked:=remote.machine_link_of(t,p.workspace.repo.id);linked {
                extra:=make([dynamic]vcs.Revision,context.temp_allocator)
                shared:=make([dynamic]Shared_Branch,context.temp_allocator)
                repo_branches(t,l.repo,&shared) or_return
                for b in shared {if b.here {append(&extra,b.target)}}
                if v,e:=revision_find(&p.workspace,text,extra[:]);e==.None {return v,.None}
            }
        }
        t.why=fmt.tprintf("%q names no single commit: @, @-, a branch, <branch>@remote, person@device or a prefix of at least %d digits of a commit id",text,COMMIT_TEXT_MIN)
    }
    return
}

// Bytes of the text of a refusal that names paths: what the editor keeps of
// the failure of a job or a backup.
REFUSAL_BYTES_MAX :: 512

// Refuses what would send revision to a repository anyone reads while the
// commits none of held reaches add a path named like a secret
// (secret_paths), before anything goes up: t.why names the first of them
// (secrets_text) and what to do.
@(private)
secrets_refuse :: proc(s:^store.Store,g:^vcs.Graph_Index,t:^remote.Machine,what:string,held:[]vcs.Revision,revision,working:vcs.Revision) -> vcs.Error {
    secrets:=vcs.secret_paths(s,g,held,revision) or_return
    if len(secrets)==0 {return .None}
    t.why=fmt.tprintf("this repository is public, and %s would send %s, named like keys or credentials. Add the path to %s for repository members or %s to keep it only on this machine. "+vcs.PROGRAM+" undo takes back a commit that added one. Nothing was sent",what,secrets_text(s,secrets[:],working),vcs.PRIVATE_FILE,vcs.IGNORE_FILE)
    t.why=t.why[:base.text_fit(t.why,REFUSAL_BYTES_MAX)]
    return .Invalid_Argument
}

// The first of secrets, the end of a long path, each with the commit that
// added it when that is not working, in the temp allocator.
@(private="file")
secrets_text :: proc(s:^store.Store,secrets:[]vcs.Secret,working:vcs.Revision) -> string {
    NAMED :: 3
    SHOWN :: 48 // bytes of a path it names: three and the rest of the text fit REFUSAL_BYTES_MAX
    names:=make([dynamic]string,context.temp_allocator)
    for x in secrets {
        if len(names)==NAMED {append(&names,"...");break}
        path:=x.path
        if len(path)>SHOWN {
            cut:=len(path)-SHOWN+len("...")
            for cut<len(path) && path[cut]&0xc0==0x80 {cut+=1}
            path=strings.concatenate({"...",path[cut:]},context.temp_allocator)
        }
        c,_:=vcs.commit_get(s,x.commit,context.temp_allocator)
        append(&names,x.commit==working?path:fmt.tprintf("%s (commit %s)",path,commit_text(c.id)))
    }
    return strings.join(names[:],", ",context.temp_allocator)
}

// --- What a text names ---

// Something of a team a text may name: by name, or by its id in hex.
@(private)
Named :: struct {name:string,id:[]u8}

// The one of list text names: by its name, or by a prefix of at least
// COMMIT_TEXT_MIN digits of its id in hex. Invalid_Argument, with t.why
// saying what to give, when it names none or two of different ids.
@(private)
named_find :: proc(t:^remote.Machine,what,text:string,list:[]Named) -> (found:int,error:vcs.Error) {
    lower:=strings.to_lower(strings.trim_space(text),context.temp_allocator)
    found=-1
    several:=false
    for x,i in list {
        if (x.name=="" || x.name!=text) && (len(lower)<COMMIT_TEXT_MIN || !strings.has_prefix(hex(x.id),lower)) {continue}
        several||=found>=0 && !slice.equal(list[found].id,x.id)
        found=i
    }
    if found<0 || several {
        t.why=fmt.tprintf("%q names %s %s: give its name, or at least %d hex digits of its id that no other shares",text,several?"more than one":"no",what,COMMIT_TEXT_MIN)
        return -1,.Invalid_Argument
    }
    return found,.None
}

// The team of this machine text names: its name or a prefix of its id.
team_find :: proc(t:^remote.Machine,text:string) -> (team:vcs.Team_Id,error:vcs.Error) {
    ids:=remote.machine_team_ids(t)
    list:=make([]Named,len(ids),context.temp_allocator)
    for &id,i in ids {
        o,_,_:=remote.machine_team(t,id)
        list[i]={o.handle,id[:]}
    }
    return ids[named_find(t,"team of this machine",text,list) or_return],.None
}

repo_find :: proc(t:^remote.Machine,owner,text:string) -> (repo:authority.Repo,error:vcs.Error) {
    list:=make([dynamic]Named,context.temp_allocator)
    for &id in remote.machine_repo_ids(t) {
        x,e:=remote.machine_repo(t,id)
        if e!=.None || owner!="" && !strings.equal_fold(owner,owner_handle(t,&x)) {continue}
        append(&list,Named{x.name,id[:]})
    }
    at:=named_find(t,"repository",text,list[:]) or_return
    id:vcs.Repo_Id
    copy(id[:],list[at].id)
    return remote.machine_repo(t,id)
}

token_find :: proc(t:^remote.Machine,team:vcs.Team_Id,text:string) -> (hash:[32]u8,error:vcs.Error) {
    o,_:=remote.machine_team(t,team) or_return
    list:=make([dynamic]Named,context.temp_allocator)
    for &x in o.tokens {append(&list,Named{"",x.hash[:]})}
    found:=named_find(t,"token",text,list[:]) or_return
    return o.tokens[found].hash,.None
}

SCOPE_WORDS :: [authority.Scope]string{.Read="read",.Cache_Read="cache-read",.Cache_Write="cache-write"}

// The scopes of a token words name, read, cache-read and cache-write: ok
// false for none, or for a word that is none of them.
scopes_of :: proc(words:[]string) -> (scopes:authority.Scopes,ok:bool) {
    names:=SCOPE_WORDS
    next: for word in words {
        for name,scope in names {
            if strings.trim_space(word)==name {
                scopes+={scope}
                continue next
            }
        }
        return {},false
    }
    return scopes,scopes!={}
}

// The words of a token's scopes, as scopes_of takes them.
scopes_words :: proc(scopes:authority.Scopes,allocator:=context.temp_allocator) -> []string {
    names:=SCOPE_WORDS
    words:=make([dynamic]string,0,len(names),allocator)
    for name,scope in names {
        if scope in scopes {append(&words,name)}
    }
    return words[:]
}

// --- Views ---

role_of :: proc(text:string) -> (role:vcs.Role,ok:bool) {
    switch text {
    case "none": return .None,true
    case "reader": return .Reader,true
    case "writer": return .Writer,true
    case "admin": return .Admin,true
    }
    return
}

role_text :: proc(role:vcs.Role) -> string {
    switch role {
    case .None: return "none"
    case .Reader: return "reader"
    case .Writer: return "writer"
    case .Admin: return "admin"
    }
    return ""
}

Member_View :: struct {
    user:vcs.Principal_Id,
    handle,name:string,
    role:vcs.Role,
    you:bool,
}

// Where a repository's shared main is, as this machine holds it.
Repo_Main_State :: enum u8 {
    Unpushed, // nobody pushed main, as the server said last
    Coming,      // pushed: its history is not here yet (a pull brings it)
    Here,        // its history is here; its files come when a workspace pulls it
}

Repo_View :: struct {
    id:vcs.Repo_Id,
    name:string,
    visibility:authority.Visibility,
    role:vcs.Role,
    main_state:Repo_Main_State,
    main:string,      // the commit id main names, "" while its commit is not here
    linked:bool,      // a workspace of this machine is one of it
    size:Maybe(i64),  // total file bytes of main's tree, once its history is here
}

Token_View :: struct {
    hash:[32]u8,
    label:string,
    scopes:authority.Scopes,
    expires:i64,  // ns
}

Team_View :: struct {
    usage:vcs.Team_Usage, // zero until its server says it, and for no member
    id:vcs.Team_Id,
    handle,name:string,
    role:string,   // this machine's
    server:string, // host:port of the server
    members:[]Member_View,
    repos:[]Repo_View,
    invites:[]authority.Invite, // an admin's view
    tokens:[]Token_View,
}

// What a team shows, as its server said last; its strings in allocator.
team_view :: proc(t:^remote.Machine,id:vcs.Team_Id,v:^Team_View,allocator:=context.temp_allocator) -> vcs.Error {
    v^={id=id}
    o,server:=remote.machine_team(t,id,usage=&v.usage) or_return
    v.name=clone(o.name,allocator) or_return
    v.handle=clone(o.handle,allocator) or_return
    v.role=role_text(authority.team_role(&o,t.user_id))
    v.server=clone(remote.server_host(server),allocator) or_return
    d:=remote.machine_directory(t,team_scope(id))
    v.members=make([]Member_View,len(d.members),allocator)
    for m,i in d.members {
        v.members[i]={m.user.id,clone(m.user.handle,allocator) or_return,clone(m.user.name,allocator) or_return,m.role,m.user.id==t.user_id}
    }
    v.invites=slice.clone(o.invites[:],allocator)
    for &x in v.invites {x.label=clone(x.label,allocator) or_return}
    v.tokens=make([]Token_View,len(o.tokens),allocator)
    for x,k in o.tokens {v.tokens[k]={x.hash,clone(x.label,allocator) or_return,x.scopes,x.expires}}
    links:=remote.machine_links(t)
    repos:=make([dynamic]Repo_View,allocator)
    for rid in remote.machine_repo_ids(t) {
        r:=remote.machine_repo(t,rid) or_return
        if r.owner!=authority.team_owner(id) {continue}
        x:=repo_view(t,&r,links,allocator) or_return
        append(&repos,x)
    }
    v.repos=repos[:]
    return .None
}

repo_view :: proc(t:^remote.Machine,r:^authority.Repo,links:[]remote.Link,
                  allocator:runtime.Allocator) -> (x:Repo_View,error:vcs.Error) {
    s:=t.store
    x=Repo_View{id=r.id,visibility=r.visibility}
    x.role,_=remote.machine_role(t,r.id)
    x.name=clone(r.name,allocator) or_return
    if target,pushed:=remote.machine_branch(t,r.id,vcs.BRANCH_DEFAULT);pushed {
        x.main_state=.Coming
        if c,ce:=vcs.commit_get(s,target,context.temp_allocator);ce==.None {
            x.main_state=.Here
            x.main=commit_text(c.id,allocator)
            if totals,te:=vcs.tree_totals(s,c.tree);te==.None {x.size=i64(totals.size)}
        }
    }
    for l in links {x.linked||=l.server==t.server && l.repo==r.id}
    return
}

// Reads from their servers every team of this machine and the refs of each of
// its repositories: what the views show after it is what the servers hold
// now. reached: how many teams answered.
teams_sync :: proc(t:^remote.Machine,cancel:^bool=nil) -> (reached:int) {
    se:remote.Session
    if remote.machine_connect(t,&se,cancel)!=.None {return}
    defer remote.session_close(&se)
    if remote.machine_refresh(t,&se)!=.None {return}
    for id in remote.machine_repo_ids(t) {remote.machine_refs_sync(t,&se,id)}
    return len(remote.machine_team_ids(t))
}

// Where a workspace's working copy is against the shared one of its branch,
// of main while it is on none.
Workspace_Sync :: enum u8 {
    Unlinked,    // in no team of this machine
    Unpushed, // nobody pushed the branch
    Synced,      // the working copy is the shared branch
    Ahead,       // it has what that one lacks: a push shares it
    Behind,      // that one has what it lacks: a pull takes it
    Diverged,    // both: a pull merges the shared branch, then a push shares the rest
}

// Whether the working copy has what the shared branch lacks.
sync_ahead :: proc(sync:Workspace_Sync) -> bool {return sync==.Unpushed || sync==.Ahead || sync==.Diverged}

// Whether the shared branch has what the working copy lacks.
sync_behind :: proc(sync:Workspace_Sync) -> bool {return sync==.Behind || sync==.Diverged}

// What a project list row shows of a local Kai workspace's team link and
// push state, read without taking the workspace lock or hashing files.
Project_Sync_State :: struct {
    link:remote.Link,   // the shared repository for this working copy, zero when unlinked
    kai:string,         // what the workspace is on: a branch or the working commit
    sync:Workspace_Sync,
    branch:string,      // the shared branch sync is against
    can_push:bool,   // this machine writes in the linked team and the workspace is on a branch
    main_here:bool,     // when behind: the files of that branch are here, so a pull needs no server
    size:Maybe(i64),    // total file bytes of the working copy
    conflicts:u32,      // files in conflict in the working copy: a push is refused until they are resolved
}

project_sync_state :: proc(s:^store.Store,t:^remote.Machine,root:string,allocator:=context.temp_allocator) -> (state:Project_Sync_State) {
    if s==nil || s.root=="" {return}
    repo,working,commit_id,branch,ok:=vcs.workspace_working_info(s,root)
    if !ok {return}
    state.kai=branch!=""?strings.clone(branch,allocator):commit_text(commit_id,allocator)
    c,ce:=vcs.commit_get(s,working,context.temp_allocator)
    if ce==.None {
        if totals,te:=vcs.tree_totals(s,c.tree);te==.None {state.size,state.conflicts=i64(totals.size),totals.conflicts}
    }
    if t==nil {return}
    l,linked:=remote.machine_link_of(t,repo)
    if !linked {return}
    state.link=l
    state.branch=branch!=""?strings.clone(branch,allocator):vcs.BRANCH_DEFAULT
    if role,_:=remote.machine_role(t,l.repo);role>=.Writer {state.can_push=branch!=""}
    // A working commit that does not read is pushed by nobody this machine can tell.
    state.sync=.Unpushed
    if ce!=.None {return}
    target,pushed:=remote.machine_branch(t,l.repo,state.branch)
    if !pushed {return}
    ours:=working_ours(s,working,&c)
    ahead:=false
    g:=graph_of(s,ours)
    if vcs.graph_reaches(&g,ours,target) {
        // What holds the shared branch and is not it is ahead of it, unless it
        // holds its files alone and says nothing more: a push shares nothing.
        for o in ours {ahead||=o!=target}
        if ahead && state.conflicts==0 {
            if m,me:=vcs.commit_get(s,target,context.temp_allocator);me==.None && m.tree==c.tree {
                said,se:=described_over(&g,s,ours,target)
                ahead=said || se!=.None
            }
        }
        state.sync=ahead?.Ahead:.Synced
        return
    }
    _=vcs.graph_extend(&g,s,{target}) // one whose history is not here holds nothing this machine can tell
    for o in ours {ahead||=!vcs.graph_is_ancestor(&g,o,target)}
    state.sync=ahead?.Diverged:.Behind
    lacking,le:=remote.files_lacking(s,target,{working},vcs.workspace_only_of(root),remote.obliterated(s,l.repo))
    state.main_here=le==.None && len(lacking)==0
    return
}

// What of a working copy is this machine's: the working commit when it
// changed a file of its one parent, has a description or merges, else its
// parent. Read without a repository, so a merge counts as changed.
@(private)
working_ours :: proc(s:^store.Store,working:vcs.Revision,c:^vcs.Commit) -> []vcs.Revision {
    if c.description=="" && len(c.parents)==1 {
        if parent,e:=vcs.commit_get(s,c.parents[0],context.temp_allocator);e==.None && parent.tree==c.tree {return c.parents}
    }
    ours:=make([]vcs.Revision,1,context.temp_allocator)
    ours[0]=working
    return ours
}

// Whether a commit tips reach and target does not is described.
@(private)
described_over :: proc(g:^vcs.Graph_Index,s:^store.Store,tips:[]vcs.Revision,target:vcs.Revision) -> (described:bool,error:vcs.Error) {
    vcs.graph_extend(g,s,tips) or_return
    vcs.graph_extend(g,s,{target}) or_return
    marked:=make([]bool,len(g.revisions),context.temp_allocator)
    over:=make([dynamic]vcs.Revision,context.temp_allocator)
    vcs.graph_mark(g,{target},marked) or_return
    vcs.graph_mark(g,tips,marked,&over) or_return
    for r in over {
        c:=vcs.commit_get(s,r,context.temp_allocator) or_return
        if c.description!="" {return true,.None}
    }
    return
}

// The graph of what tips reach, in the temp allocator. A tip whose history is
// not whole in the store is left out: it holds nothing this machine can tell.
@(private)
graph_of :: proc(s:^store.Store,tips:[]vcs.Revision) -> (g:vcs.Graph_Index) {
    vcs.graph_init(&g,context.temp_allocator)
    for tip in tips {_=vcs.graph_extend(&g,s,{tip})}
    return
}

// Whether target is one of from or their ancestors, however far. For many
// targets of one from, graph_of reads the history once.
@(private)
reaches :: proc(s:^store.Store,from:[]vcs.Revision,target:vcs.Revision) -> bool {
    if slice.contains(from,target) {return true}
    g:=graph_of(s,from)
    return vcs.graph_reaches(&g,from,target)
}

// What taking a shared commit into a working copy did.
@(private)
Integrated :: struct {
    revision:vcs.Revision,
    conflicts:u32,
    up_to_date:bool,
}

// Takes target, what the team shares as name and a pull brought, into the
// working copy: a new working commit on target and on what of the working
// copy target lacks (working_ours, with the merge of its parents' trees
// standing for one parent), whose trees merge. Every local commit and edit
// stays: the edits of the working copy close as they are, and a file both
// sides changed apart is a conflict value. A merge whose tree is target's, of
// commits none of which is described, is on target alone: the working copy is
// then target, with nothing to push. A target that is the working commit
// itself as a push closed it, cut before its operation, closes it here
// (close_as). It asks the server nothing: Missing,
// with t.why, while a pull did not bring its history or its files yet.
@(private)
integrate :: proc(p:^Project,t:^remote.Machine,target:vcs.Revision,name:string,changed:^[dynamic]string) -> (result:Integrated,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    working:=vcs.repo_working(r)
    c:=vcs.commit_get(r.s,working,context.temp_allocator) or_return
    if vcs.graph_extend(&r.graph,r.s,{working,target})!=.None {
        t.why=fmt.tprintf("the history of %s is not here yet: a pull brings it once the server answers",name)
        return {},.Missing
    }
    if shared,e:=vcs.commit_get(r.s,target,context.temp_allocator);e==.None && shared.id==c.id {
        // A push cut before its operation left the team with the working commit as it closed it.
        if revision,e:=close_as(w,target);e!=.Stale {return {revision=revision},e}
    }
    if vcs.graph_is_ancestor(&r.graph,target,working) {return {revision=working,up_to_date=true},.None}
    if lacking,le:=remote.files_lacking(r.s,target,{working},w.state.only[:],w.obliterated);le!=.None || len(lacking)>0 {
        t.why=fmt.tprintf("the files of %s are not here yet: a pull brings them once the server answers",name)
        return {},.Missing
    }
    ours:=[]vcs.Revision{working}
    if c.description=="" {
        if tree,e:=vcs.parents_tree(r,c.parents);e==.None && tree==c.tree {ours=c.parents}
    }
    parents:=make([dynamic]vcs.Revision,context.temp_allocator)
    // The branch stands at the first parent: at target once that holds what it stood at.
    first:=len(ours)==0 || vcs.graph_is_ancestor(&r.graph,ours[0],target)
    if first {append(&parents,target)}
    for o in ours {
        if vcs.graph_is_ancestor(&r.graph,o,target) {continue}
        if len(parents)==vcs.PARENTS_MAX-int(!first) {
            t.why="the working copy merges as many commits as a commit may: push or commit it first"
            return {},.Too_Large
        }
        append(&parents,o)
    }
    if !first {append(&parents,target)}
    if len(parents)>1 {
        shared:=vcs.commit_get(r.s,target,context.temp_allocator) or_return
        merged:=vcs.parents_tree(r,parents[:]) or_return
        if merged==shared.tree && !(described_over(&r.graph,r.s,parents[:],target) or_return) {
            parents[0]=target
            resize(&parents,1)
        }
    }
    result.revision=working_new(w,parents[:],"",changed) or_return
    made:=vcs.commit_get(r.s,result.revision,context.temp_allocator) or_return
    totals:=vcs.tree_totals(r.s,made.tree) or_return
    result.conflicts=totals.conflicts
    return
}

// Opens the workspace at root, pulls its branch into it and closes it: a pull from
// the Launcher, without opening the 3D editor.
project_pull_folder :: proc(s:^store.Store,t:^remote.Machine,root:string,host:=Host{},progress:^remote.Progress=nil,cancel:^bool=nil) -> (pulled:Pulled,error:vcs.Error) {
    p:=new(Project,context.temp_allocator)
    if p==nil {return {},.Out_Of_Memory}
    if e:=project_open(p,root,s,host);e!=.None {
        if e==.Locked {t.why="another editor holds this project: pull from that editor"}
        return {},e
    }
    defer project_close(p)
    return pull(p,t,"",nil,progress,cancel)
}

// What a workspace leaving its folder keeps: its working copy snapshotted
// into the store, where its commits stay as a head of its repository.
Set_Aside :: struct {
    revision:vcs.Revision, // the working commit, snapshotted
    repo:vcs.Repo_Id,
    linked:bool,           // it is a workspace of a team's repository
    unpushed:bool,      // no team has all it holds: linked with commits its shared branches lack, or in no team
    alone:bool,            // no other workspace of its repository is in its view
}

// Snapshots the workspace at root and says what of it no team has, before its
// folder goes. Locked, with t.why, while an editor holds it.
project_set_aside :: proc(s:^store.Store,t:^remote.Machine,root:string,host:=Host{}) -> (aside:Set_Aside,error:vcs.Error) {
    p:=new(Project,context.temp_allocator)
    if p==nil {return {},.Out_Of_Memory}
    if e:=project_open(p,root,s,host);e!=.None {
        if e==.Locked && t!=nil {t.why="another editor holds this project: close it first"}
        return {},e
    }
    report,se:=snapshot(&p.workspace)
    aside.revision,aside.repo=report.revision,p.workspace.repo.id
    aside.alone=true
    for x in p.workspace.repo.view.workspaces {aside.alone&&=x.id==p.workspace.state.id}
    project_close(p)
    if se!=.None {return aside,se}
    state:=project_sync_state(s,t,root)
    aside.linked=state.sync!=.Unlinked
    aside.unpushed=state.sync==.Unlinked || sync_ahead(state.sync)
    if !aside.alone || aside.unpushed {return aside,.None}
    // The branches it is on none of go with the last workspace too.
    shared:=make([dynamic]vcs.Revision,context.temp_allocator)
    if refs,re:=remote.machine_refs(t,state.link.repo);re==.None {
        for b in refs.branches {append(&shared,b.target)}
    }
    if _,lines,ok:=vcs.workspace_lines(s,root);ok {
        g:=graph_of(s,shared[:])
        for line in lines {aside.unpushed||=!vcs.graph_reaches(&g,shared[:],line)}
    }
    return aside,.None
}

// Opens the workspace at root, pushes its branch and closes it: a push
// from the Launcher, without opening the 3D editor. commit: the id of what
// that one names now, in allocator.
project_push_folder :: proc(s:^store.Store,t:^remote.Machine,root:string,host:=Host{},allocator:=context.temp_allocator,progress:^remote.Progress=nil,cancel:^bool=nil) -> (commit:string,pushed:Pushed,error:vcs.Error) {
    p:=new(Project,context.temp_allocator)
    if p==nil {return "",{},.Out_Of_Memory}
    if e:=project_open(p,root,s,host);e!=.None {
        if e==.Locked {t.why="another editor holds this project: push from that editor"}
        return "",{},e
    }
    defer project_close(p)
    revision:vcs.Revision
    revision,pushed,error=push(p,t,{},nil,progress,cancel)
    if c,ce:=vcs.commit_get(s,revision,context.temp_allocator);ce==.None {commit=commit_text(c.id,allocator)}
    return
}

// Pulls a repository of a team into root, a new or empty folder: makes the
// workspace, brings main and writes its files. When main is unpushed and
// fallback is non-zero, pulls and stands the workspace on fallback instead.
// Reuses every object already in s. The workspace is closed again.
project_clone_folder :: proc(s:^store.Store,t:^remote.Machine,root:string,repo:vcs.Repo_Id,host:=Host{},progress:^remote.Progress=nil,cancel:^bool=nil,only:[]string=nil,fallback:vcs.Revision={}) -> (pulled:Pulled,error:vcs.Error) {
    p:=new(Project,context.temp_allocator)
    if p==nil {return {},.Out_Of_Memory}
    project_clone(p,t,root,s,repo,host) or_return
    defer project_close(p)
    if len(only)>0 {only_list(p,t,only) or_return}
    pulled,error=pull(p,t,"",nil,progress,cancel,allow_empty=fallback=={})
    if error==.Missing && !pulled.offline && fallback!={} {
        pulled,error=pull_revision(p,t,fallback,progress,cancel)
    }
    if error!=.None {return pulled,error}
    if pulled.offline {
        t.why="the server does not answer: the repository comes once it does"
        return pulled,.Unreachable
    }
    // The manifest came with the files: what the workspace tracks follows it.
    host_refresh(p)
    return
}

// Brings a specific revision (e.g. a live session's device head before main is
// pushed) into a linked workspace, reusing all objects already in t.store.
@(private)
pull_revision :: proc(p:^Project,t:^remote.Machine,target:vcs.Revision,progress:^remote.Progress=nil,cancel:^bool=nil) -> (pulled:Pulled,error:vcs.Error) {
    l:=project_of(p,t) or_return
    gone:=len(remote.obliterated(t.store,l.repo))
    defer gone_reclaim(t,l.repo,gone)
    se:remote.Session
    repo_connect(t,l,&se,cancel) or_return
    defer remote.session_close(&se)
    counted:remote.Progress
    se.progress=progress!=nil?progress:&counted
    remote.pull_graph(&se,t.store,l.repo,target,nil) or_return
    files_merging(p,t,&se,l,target) or_return
    refs,_,re:=remote.refs_read(&se,l.repo)
    if re!=.None {return pulled,remote.machine_said(t,&se,re)}
    integrated:=integrate(p,t,target,"live",nil) or_return
    pulled.revision,pulled.conflicts,pulled.up_to_date=integrated.revision,integrated.conflicts,integrated.up_to_date
    private_pull(p,t,&se,l.repo,refs.private_overlay,nil,&pulled) or_return
    return pulled,.None
}

@(private)
clone :: proc(text:string,allocator:runtime.Allocator) -> (string,vcs.Error) {
    made,e:=strings.clone(text,allocator)
    if e!=nil {return "",.Out_Of_Memory}
    return made,.None
}
