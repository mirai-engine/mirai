package kai_assets

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"
import "mirai:asset"
import "mirai:cook/install"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// What a team does with a project of an org, for the operations that need
// its workspace: adding it to an org, linking a workspace to an org's
// repository, pulling one into a new folder, publishing and pulling, and the
// views the editor and the CLI show. The org lives on its server (kai/hub);
// what needs no workspace is in kai/remote. A commit, an undo and a merge ask
// the server nothing, and a pull takes what an earlier one brought when it
// does not answer; a backup and a publish say in t.why what to do then.

// What a project publishes to and is pulled from by default.
BOOKMARK_DEFAULT :: "main"
BACKUP_WAIT :: 2*time.Second // how long a commit that is made waits for a server that does not answer before it returns

// The org repository the workspace is.
project_of :: proc(p:^Project,t:^remote.Team) -> (l:remote.Link,error:vcs.Error) {
    ok:bool
    if l,ok=remote.team_link_of(t,p.workspace.repo.id);!ok {
        t.why=link_missing_why(t,p.workspace.repo.id,p.workspace.root)
        return {},.Missing
    }
    return l,.None
}

// Why a workspace of the repository id at root is in no org, and the command
// that links it: an org of this machine that lists the repository already, one
// that lists another repository of the project's name (another machine's), or
// one of the machine's orgs. In the temp allocator.
link_missing_why :: proc(t:^remote.Team,id:vcs.Repo_Id,root:string) -> string {
    id:=id
    repo:=hex(id[:])
    title:=project_title(root)
    names:=make([dynamic]string,context.temp_allocator)
    named:=""
    for org in remote.team_org_ids(t) {
        o,_,e:=remote.team_org(t,org)
        if e!=.None {continue}
        append(&names,o.name)
        for r in o.repos {
            if r.id==id {
                return fmt.tprintf("this project (repository %s) is in no org of this machine yet, though org %s lists it: mirai kai publish --org %s%s --project %s links it",repo,o.name,o.name,r.access==.Org?"":fmt.tprintf(" --access %s",access_text(r.access)),root)
            }
            if r.name==title && named=="" {
                other:=r.id
                named=fmt.tprintf("org %s has a repository %s (%s) that is another one than this project's: mirai kai pull %s %s <empty folder> takes it, or mirai kai publish --org %s --project %s adds this one beside it",o.name,r.name,hex(other[:]),o.name,hex(other[:4]),o.name,root)
            }
        }
    }
    switch {
    case named!="": return fmt.tprintf("this project (repository %s) is in no org yet; %s",repo,named)
    case len(names)==0: return fmt.tprintf("this project (repository %s) is in no org yet and this machine is in none: mirai kai org new <name> --server <host:port#key>, then mirai kai publish --org <name> --project %s (or Publish to main in the editor)",repo,root)
    }
    org:=len(names)==1?names[0]:fmt.tprintf("<%s>",strings.join(names[:],"|",context.temp_allocator))
    return fmt.tprintf("this project (repository %s) is in no org yet: mirai kai publish --org %s --project %s shares it (or Publish to main in the editor)",repo,org,root)
}

// The title a project's repository takes: its manifest's name, else its folder's.
project_title :: proc(root:string) -> string {
    m,e:=project.manifest_read(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator))
    if name:=base.text_get(m.name[:]);e.code==.None && name!="" {return strings.clone(name[:min(len(name),vcs.NAME_MAX)],context.temp_allocator)}
    title:=strings.trim_right(root,"/\\")
    if cut:=strings.last_index_any(title,"/\\");cut>=0 {title=title[cut+1:]}
    return title[:min(len(title),vcs.NAME_MAX)]
}

// Makes the workspace's repository a repository of org, for whom access
// says, named as the project: the org's server lists it, then this machine
// links the workspace to it.
project_join :: proc(p:^Project,t:^remote.Team,org:vcs.Org_Id,access:authority.Repo_Access) -> (l:remote.Link,error:vcs.Error) {
    held,linked:=remote.team_link_of(t,p.workspace.repo.id)
    if linked && held.org!=org {
        t.why="this project is already in another org"
        return held,.Invalid_Argument
    }
    l=linked?held:remote.Link{local=p.workspace.repo.id,org=org,repo=p.workspace.repo.id}
    o,_:=remote.team_org(t,org) or_return
    x:=authority.Repo{id=l.repo,name=project_title(p.workspace.root)}
    if listed,ok:=authority.org_repo(&o,l.repo);ok {
        if linked && listed.access==access {return l,.None}
        x=listed
    }
    x.access=access
    // Who lists a repository for those it lists alone is the first of them.
    if own,_:=authority.org_role(&o,t.identity.key);access==.Listed && own<.Admin && len(x.roles)==0 {
        x.roles=make([dynamic]authority.Repo_Role,context.temp_allocator)
        append(&x.roles,authority.Repo_Role{t.identity.key,own})
    }
    remote.team_repo_set(t,org,x) or_return
    if !linked {remote.team_link(t,l) or_return}
    return l,.None
}

// Makes the workspace's repository the repository of an org another machine
// published, so this workspace works on it.
project_link :: proc(p:^Project,t:^remote.Team,org:vcs.Org_Id,repo:vcs.Repo_Id) -> vcs.Error {
    return remote.team_link(t,{local=p.workspace.repo.id,org=org,repo=repo})
}

// A shared bookmark of a repository, or the newest commit another machine of
// the org backed up of it.
Shared_Bookmark :: struct {
    name:string,     // a commit's: person@device, as the org names that machine
    target:vcs.Revision,
    here:bool,       // its history is in the store: a log and a diff of names read it
    by:vcs.Key,      // the machine that backed it up; zero for a shared bookmark
}

// The shared bookmarks of a repository of org, then the newest commit each
// other machine of the org backed up of it, as the server said last, in allocator.
repo_bookmarks :: proc(t:^remote.Team,org:vcs.Org_Id,repo:vcs.Repo_Id,out:^[dynamic]Shared_Bookmark,allocator:=context.temp_allocator) -> vcs.Error {
    refs,e:=remote.team_refs(t,org,repo)
    if e==.Missing {return .None}
    if e!=.None {return e}
    add :: proc(s:^store.Store,out:^[dynamic]Shared_Bookmark,name:string,target:vcs.Revision,by:vcs.Key,allocator:runtime.Allocator) -> vcs.Error {
        text:=clone(name,allocator) or_return
        if _,ae:=append(out,Shared_Bookmark{text,target,store.chunk_has(s,target),by});ae!=nil {return .Out_Of_Memory}
        return .None
    }
    for b in refs.bookmarks {add(t.store,out,b.name,b.target,{},allocator) or_return}
    o,_,oe:=remote.team_org(t,org)
    for h in refs.heads {
        if h.key==t.identity.key {continue}
        // A machine the org no longer lists goes by its key.
        key:=h.key
        name:=hex(key[:4])
        if oe==.None {
            for m in o.members {
                if m.key==h.key {name=fmt.tprintf("%s@%s",m.name,m.device)}
            }
        }
        add(t.store,out,name,h.target,h.key,allocator) or_return
    }
    return .None
}

// The shared bookmarks of the workspace's repository.
bookmarks_shared :: proc(p:^Project,t:^remote.Team,out:^[dynamic]Shared_Bookmark,allocator:=context.temp_allocator) -> vcs.Error {
    l:=project_of(p,t) or_return
    return repo_bookmarks(t,l.org,l.repo,out,allocator)
}

// The bookmark a repository is pulled from: main, else the first shared one;
// -1 when none.
bookmark_default :: proc(list:[]Shared_Bookmark) -> int {
    first:=-1
    for b,i in list {
        if b.by!={} {continue}
        if b.name==vcs.BOOKMARK_DEFAULT {return i}
        if first<0 {first=i}
    }
    return first
}

// Makes root a workspace of a repository of an org: a folder that is not
// there yet or is empty, or the workspace a pull of the same repository left
// there. Any other workspace is refused: nothing is linked or merged into a
// history the repository did not start. The files come with pull.
project_clone :: proc(p:^Project,t:^remote.Team,root:string,s:^store.Store,org:vcs.Org_Id,repo:vcs.Repo_Id,types:^asset.Types=nil,allocator:=context.allocator) -> vcs.Error {
    if project_exists(root) {
        project_open(p,root,s,types,allocator) or_return
        if l,ok:=remote.team_link_of(t,p.workspace.repo.id);!ok || l.org!=org || l.repo!=repo {
            project_close(p)
            t.why="that folder is a workspace already, and not one of this repository: choose another location"
            return .Invalid_Argument
        }
        return .None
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
    project_start(p,root,s,types,allocator) or_return
    // The workspace stays, open and its lock this caller's, only when it is the repository's.
    if e:=project_link(p,t,org,repo);e!=.None {
        project_close(p)
        project_forget(root)
        return e
    }
    return .None
}

// What a pull did, for whoever says it.
Pulled :: struct {
    revision:vcs.Revision, // the working change, made or kept
    conflicts:u32,         // files in conflict in its tree
    up_to_date:bool,       // the working copy held it already: nothing changed
    offline:bool,          // the server did not answer: it took what an earlier pull brought
    chunks:i64,            // that came
    bytes:i64,
}

// Brings what another machine shared and takes it into the working copy. From
// the server come the refs of the repository, the history of what they name,
// the files of target (a shared bookmark or the person@device of a machine's
// newest commit; "" is main) and, where it and the working copy both moved,
// the files of what they started from; a file of any other change stays there
// until something reads it (files_ensure). Then integrate merges target in.
// With the server away it takes target as an earlier pull brought it, and
// says so in offline. Missing, with t.why, when the org shares no such thing
// or its files never came.
pull :: proc(p:^Project,t:^remote.Team,target:string,changed:^[dynamic]string,progress:^remote.Progress=nil,cancel:^bool=nil) -> (pulled:Pulled,error:vcs.Error) {
    l:=project_of(p,t) or_return
    // What the server removed for good since leaves this machine once main
    // took it off the disk too.
    gone:=len(remote.obliterated(t.store,l.org,l.repo))
    defer gone_reclaim(t,l.org,l.repo,gone)
    name:=target!=""?target:vcs.BOOKMARK_DEFAULT
    se:remote.Session
    if e:=remote.team_connect(t,l.org,&se,cancel);e==.None {
        defer remote.session_close(&se)
        counted:remote.Progress
        se.progress=progress!=nil?progress:&counted
        refs_sync(t,&se,l) or_return
        if at,shared:=shared_find(t,l,name);shared {
            files_merging(p,t,&se,l,at) or_return
            w:=&p.workspace
            taken:=make([dynamic]vcs.Revision,context.temp_allocator)
            append(&taken,at,vcs.repo_working(&w.repo))
            append(&taken,..merge_bases(&w.repo,{vcs.repo_working(&w.repo),at}))
            if e:=mounts_bring(t,&se,w,l,taken[:]);e!=.None {
                if t.why=="" {t.why=strings.clone(remote.session_why(&se,e),context.temp_allocator)}
                return {},e
            }
        }
        pulled.chunks,pulled.bytes=sync.atomic_load(&se.progress.chunks),sync.atomic_load(&se.progress.bytes)
    } else if e==.Unreachable {
        pulled.offline=true
    } else {
        return {},e
    }
    at,shared:=shared_find(t,l,name)
    if !shared {
        t.why=name==vcs.BOOKMARK_DEFAULT?fmt.tprintf("nobody published %s yet%s: publish from a machine that has the project",name,pulled.offline?", as the org's server said last":""):fmt.tprintf("%q names nothing the org shares of this project: mirai kai bookmark lists its shared bookmarks and the machines that backed up",target)
        return pulled,.Missing
    }
    integrated,e:=integrate(p,t,at,name,changed)
    if e!=.None && pulled.offline {t.why=fmt.tprintf("the org's server does not answer, and %s",t.why)}
    // The mounts this device reads now and whose files came: written.
    if e==.None {
        if _,he:=vcs.workspace_hydrate(&p.workspace,nil);he!=.None {
            t.why=vcs.workspace_why(&p.workspace,he)
            return pulled,he
        }
    }
    pulled.revision,pulled.conflicts,pulled.up_to_date=integrated.revision,integrated.conflicts,integrated.up_to_date
    return pulled,e
}

// Reads the refs of the repository of l from its server, and the org again
// when a machine that backed up is one it did not list: one that joined since
// is named as its org names it.
@(private)
refs_sync :: proc(t:^remote.Team,se:^remote.Session,l:remote.Link) -> (refs:authority.Refs,error:vcs.Error) {
    refs=remote.team_refs_sync(t,se,l.org,l.repo) or_return
    keys:=make([dynamic]vcs.Key,context.temp_allocator)
    for h in refs.heads {append(&keys,h.key)}
    org_naming(t,se,l.org,keys[:])
    return
}

// What name is among what the org shares of the repository of l, as its
// server said last: a shared bookmark, or the newest commit of a machine.
@(private)
shared_find :: proc(t:^remote.Team,l:remote.Link,name:string) -> (target:vcs.Revision,found:bool) {
    list:=make([dynamic]Shared_Bookmark,context.temp_allocator)
    if repo_bookmarks(t,l.org,l.repo,&list)!=.None {return}
    for b in list {
        if b.name==name {return b.target,true}
    }
    return
}

// Brings the files a merge of target into the working copy reads: target's
// and, where both moved, those of what they started from.
@(private)
files_merging :: proc(p:^Project,t:^remote.Team,se:^remote.Session,l:remote.Link,target:vcs.Revision) -> vcs.Error {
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

@(private)
files_bring :: proc(t:^remote.Team,se:^remote.Session,w:^vcs.Workspace,l:remote.Link,revision:vcs.Revision,held:[]vcs.Revision) -> vcs.Error {
    own:=l.local==w.repo.id
    if own {gone_take(t,w,l) or_return}
    e:=remote.fetch_files(se,w.repo.s,l.org,l.repo,revision,held,own?w.state.only[:]:nil)
    if e!=.None {t.why=strings.clone(remote.session_why(se,e),context.temp_allocator)}
    return e
}

// Brings the files of revision from the server when this machine lacks any,
// so a switch, a restore or a diff of its contents reads them: what a change
// this machine never stood on needs first, with its history when that is
// what the server said last and did not send yet. It asks the server nothing
// when they are here.
files_ensure :: proc(p:^Project,t:^remote.Team,revision:vcs.Revision,progress:^remote.Progress=nil,cancel:^bool=nil) -> vcs.Error {
    s:=p.workspace.repo.s
    l,linked:=remote.team_link_of(t,p.workspace.repo.id)
    if linked {gone_take(t,&p.workspace,l) or_return}
    lacking,e:=remote.files_lacking(s,revision,nil,p.workspace.state.only[:],p.workspace.obliterated)
    if e!=.Missing && e!=.None {return e}
    mounted:=linked && e==.None && mounts_lacking(t,s,l.org,revision,p.workspace.state.only[:])
    if e==.None && len(lacking)==0 && !mounted {return .None}
    if !linked {
        t.why="files of that change are not on this machine, and the project is in no org to bring them from"
        return .Missing
    }
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel) or_return
    defer remote.session_close(&se)
    se.progress=progress
    if e==.Missing {refs_sync(t,&se,l) or_return}
    files_bring(t,&se,&p.workspace,l,revision,nil) or_return
    return mounts_bring(t,&se,&p.workspace,l,{revision})
}

// Stands the working copy on a new change over parents, written: what files
// that changed. Several parents merge, and what does not merge is a conflict
// in its files. The files this machine lacks of a parent, and of what the
// parents merge against, come first (files_ensure).
switch_to :: proc(p:^Project,t:^remote.Team,parents:[]vcs.Revision,description:string,changed:^[dynamic]string,progress:^remote.Progress=nil,cancel:^bool=nil) -> (revision:vcs.Revision,error:vcs.Error) {
    for parent in parents {files_ensure(p,t,parent,progress,cancel) or_return}
    for base in merge_bases(&p.workspace.repo,parents) {files_ensure(p,t,base,progress,cancel) or_return}
    if revision,error=new_change(&p.workspace,parents,description,changed);error!=.None {t.why=vcs.workspace_why(&p.workspace,error)}
    return
}

// What a publish or a backup sent.
Published :: struct {
    chunks:i64,
    bytes:i64,     // as files hold them
    server:string, // host:port, in the temp allocator
}

// What a publish takes besides the working copy.
Publish_Options :: struct {
    name:string,    // the shared bookmark it moves; "" is main
    closing:string, // describes the working change it closes
    join:bool,      // a project in no org goes into org first
    org:vcs.Org_Id,
    access:authority.Repo_Access, // with join: who the repository is for
    retry:bool,     // the bookmark is pulled into the working copy first, so a publish another machine's stopped lands
}

// Publishes the working copy to a shared bookmark of its repository for the
// whole org: writes the working change as closed (publish_closed), sends what
// the server lacks, moves the bookmark there from where this machine saw it,
// and only then closes the working change in the operation log, in one
// operation. Until the server moved the bookmark the log and the working
// copy are as they were: whatever refuses it (a file in conflict, a plugin
// pin nobody can fetch, an org it is not in or does not write in, a file
// another holds: Locked, a server that does not answer, a bookmark that moved
// past it, another machine that published meanwhile: Stale) or cuts it
// leaves no operation, and a redo has nothing to do again. One cut between the server's move and the operation
// leaves the bookmark on the closed change and the working change open: the
// next pull stands the working copy on it (integrate). Nothing of another
// machine is ever dropped.
publish :: proc(p:^Project,t:^remote.Team,options:Publish_Options,changed:^[dynamic]string,progress:^remote.Progress=nil,cancel:^bool=nil) -> (revision:vcs.Revision,published:Published,error:vcs.Error) {
    name:=options.name!=""?options.name:vcs.BOOKMARK_DEFAULT
    if !vcs.bookmark_name_valid(name) {
        t.why=fmt.tprintf("%q is no bookmark name: letters, digits, - _ . and / of at most %d bytes",name,vcs.BOOKMARK_NAME_MAX)
        return {},{},.Invalid_Argument
    }
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    mounts_closed(w,t) or_return
    publish_conflicts(p,t,"") or_return
    if why:=install.pin_unpushed(w.root);why!="" {
        t.why=why
        return {},{},.Invalid_Argument
    }
    if _,linked:=remote.team_link_of(t,r.id);options.join {
        if linked {
            t.why="the project is in an org already: the org and the visibility go with its first publish"
            return {},{},.Invalid_Argument
        }
        if role,member:=remote.team_role(t,options.org);!member || role<.Writer {
            t.why="a reader of that org publishes nothing: an admin of the org makes this device a writer"
            return {},{},.Unauthorized
        }
        // A repository anyone reads is not made of a history it would refuse.
        if options.access==.Public {secrets_refuse(r.s,&r.graph,t,"the publish",nil,vcs.repo_working(r),vcs.repo_working(r)) or_return}
        project_join(p,t,options.org,options.access) or_return
    }
    l:=project_of(p,t) or_return
    writer(t,l) or_return
    if options.retry {
        pulled:=pull(p,t,name,changed,progress,cancel) or_return
        if pulled.offline {
            t.why="the org's server does not answer: the publish waits for it"
            return {},{},.Unreachable
        }
        publish_conflicts(p,t,fmt.tprintf("the pull took %s, and ",name)) or_return
    }
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel) or_return
    defer remote.session_close(&se)
    counted:remote.Progress
    se.progress=progress!=nil?progress:&counted
    refs:=refs_sync(t,&se,l) or_return
    publish_descends(p,t,&refs,name,vcs.repo_working(r)) or_return
    if public_now(t,&se,l) or_return {
        secrets_refuse(r.s,&r.graph,t,"the publish",{authority.refs_bookmark(&refs,name)},vcs.repo_working(r),vcs.repo_working(r)) or_return
    }
    closes:bool
    revision,closes=publish_closed(p,t,options.closing) or_return
    mounts_send(r.s,t,&se,l,revision,name) or_return
    if error=publish_send(p,t,&se,l,&refs,name,revision);error!=.None {return {},{},error}
    if closes {
        if _,e:=close_as(w,revision);e!=.None {
            t.why=fmt.tprintf("%s is published, and the working change did not close on this machine (%s): mirai kai pull (Pull in the Kai tab) closes it",name,vcs.error_text(e))
            return {},{},e
        }
    }
    published=published_of(t,&se,l.org)
    return
}

// Refuses a publish while the working copy holds files in conflict, naming
// the first of them: the org's machines take what a shared bookmark names as it is.
@(private)
publish_conflicts :: proc(p:^Project,t:^remote.Team,after:string) -> vcs.Error {
    w:=&p.workspace
    c:=vcs.change_get(w.repo.s,vcs.repo_working(&w.repo),context.temp_allocator) or_return
    totals:=vcs.tree_totals(w.repo.s,c.tree) or_return
    if totals.conflicts==0 {return .None}
    NAMED :: 3
    names:=make([dynamic]string,context.temp_allocator)
    for m in w.state.conflicts {
        if len(names)==NAMED {append(&names,"...");break}
        append(&names,m.path)
    }
    t.why=fmt.tprintf("%s%d %s in conflict (%s): resolve %s with mirai kai resolve or in the Kai tab, then publish again. The working change stays open as it was",after,totals.conflicts,totals.conflicts==1?"file is":"files are",strings.join(names[:],", ",context.temp_allocator),totals.conflicts==1?"it":"them")
    return .Invalid_Argument
}

// Sends revision to the server and moves the shared bookmark name to it from
// where refs say it is.
@(private)
publish_send :: proc(p:^Project,t:^remote.Team,se:^remote.Session,l:remote.Link,refs:^authority.Refs,name:string,revision:vcs.Revision) -> vcs.Error {
    push_to(p.workspace.repo.s,t,se,l,refs,revision) or_return
    m,e:=remote.bookmark_move(se,l.org,l.repo,name,authority.refs_bookmark(refs,name),revision)
    if e==.Locked {held_why(t,se,l)}
    if e!=.None {
        if e!=.Locked {t.why=strings.clone(remote.session_why(se,e),context.temp_allocator)}
        return e
    }
    remote.team_refs_sync(t,se,l.org,l.repo)
    if m.lacking>0 {
        t.why="the server does not hold the change whole after the upload: publish again"
        return .Missing
    }
    if m.held!=revision {
        t.why=fmt.tprintf("someone published %s meanwhile: mirai kai pull (Pull in the Kai tab) takes it, then publish again",name)
        return .Stale
    }
    return .None
}

@(private)
published_of :: proc(t:^remote.Team,se:^remote.Session,org:vcs.Org_Id) -> Published {
    _,server,_:=remote.team_org(t,org)
    return {sync.atomic_load(&se.progress.chunks),sync.atomic_load(&se.progress.bytes),strings.clone(remote.server_host(server),context.temp_allocator)}
}

// Sends revision and what it reaches to the server and moves this device's
// head of the repository to it.
@(private)
push_to :: proc(s:^store.Store,t:^remote.Team,se:^remote.Session,l:remote.Link,refs:^authority.Refs,revision:vcs.Revision) -> vcs.Error {
    writer(t,l) or_return
    known:=make([dynamic]vcs.Revision,context.temp_allocator)
    for b in refs.bookmarks {append(&known,b.target)}
    for h in refs.heads {append(&known,h.target)}
    if e:=remote.push_head(se,s,l.org,l.repo,revision,known[:]);e!=.None {
        t.why=e==.Missing?"a file of the change is neither on this machine nor on the server: mirai kai restore of a change that holds it brings it, then commit or publish again":strings.clone(remote.session_why(se,e),context.temp_allocator)
        return e
    }
    return .None
}

// Whether this device writes in the repository of l: Unauthorized, with t.why, otherwise.
@(private)
writer :: proc(t:^remote.Team,l:remote.Link) -> vcs.Error {
    if role,_:=remote.team_role(t,l.org,l.repo);role>=.Writer {return .None}
    // A role an admin gave since the org was read counts: it is read again before a refusal.
    se:remote.Session
    if _,server,e:=remote.team_org(t,l.org);e==.None && remote.team_connect(t,l.org,&se)==.None {
        remote.team_org_refresh(t,&se,l.org,server)
        remote.session_close(&se)
    }
    if role,_:=remote.team_role(t,l.org,l.repo);role>=.Writer {return .None}
    t.why="only a writer of the repository backs up and publishes: ask an admin of the org for the role"
    return .Unauthorized
}

// The newest commit of the workspace at root that its org's server, as it
// said last, does not hold: what a backup sends. ok false when there is
// none, the project is in no org or this device does not write in it. It
// reads the store alone, never the workspace's lock.
backup_pending :: proc(s:^store.Store,t:^remote.Team,root:string) -> (l:remote.Link,revision:vcs.Revision,ok:bool) {
    repo,working,_,_,found:=vcs.workspace_working_info(s,root)
    if !found {return}
    c,e:=vcs.change_get(s,working,context.temp_allocator)
    if e!=.None || len(c.parents)==0 {return}
    revision=c.parents[0]
    if l,ok=remote.team_link_of(t,repo);!ok {return}
    if role,_:=remote.team_role(t,l.org,l.repo);role<.Writer {return l,revision,false}
    refs,re:=remote.team_refs(t,l.org,l.repo)
    if re!=.None {return l,revision,true}
    held:=make([dynamic]vcs.Revision,context.temp_allocator)
    for b in refs.bookmarks {append(&held,b.target)}
    for h in refs.heads {append(&held,h.target)}
    return l,revision,!reaches(s,held[:],revision)
}

// Backs up revision, a commit of the repository of l, on the org's server as
// this device's head of it: the org's machines see it, and main does not
// move. Every commit goes up so by itself when the server answers (the
// editor after each, mirai kai commit before it returns); one made with the
// server away goes with the next. A repository anyone reads takes no commit
// that adds a path named like a secret, as a publish to it takes none
// (secrets_refuse). It reads the store alone, so it runs beside whatever
// works on the project. within, when not zero, is how long a server that
// does not answer is waited for (BACKUP_WAIT for a command that has its
// commit made and someone waiting for it to return).
backup :: proc(s:^store.Store,t:^remote.Team,l:remote.Link,revision:vcs.Revision,progress:^remote.Progress=nil,cancel:^bool=nil,within:time.Duration=0) -> (published:Published,error:vcs.Error) {
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel,within) or_return
    defer remote.session_close(&se)
    counted:remote.Progress
    se.progress=progress!=nil?progress:&counted
    refs:=refs_sync(t,&se,l) or_return
    if public_now(t,&se,l) or_return {
        g:vcs.Graph_Index
        vcs.graph_init(&g,context.temp_allocator)
        held:=make([dynamic]vcs.Revision,context.temp_allocator)
        for b in refs.bookmarks {append(&held,b.target)}
        for h in refs.heads {append(&held,h.target)}
        secrets_refuse(s,&g,t,"the backup of the commit",held[:],revision,{}) or_return
    }
    mounts_send(s,t,&se,l,revision,"") or_return
    push_to(s,t,&se,l,&refs,revision) or_return
    remote.team_refs_sync(t,&se,l.org,l.repo)
    return published_of(t,&se,l.org),.None
}

// What a publish moves its bookmark to: the working change when it changed a
// file, has a description or merges, as closing describes it and written to
// the store alone (vcs.change_close), which the publish closes once the
// server took it (closes); or the working copy's parent when there is
// nothing to close.
@(private)
publish_closed :: proc(p:^Project,t:^remote.Team,closing:string) -> (revision:vcs.Revision,closes:bool,error:vcs.Error) {
    w:=&p.workspace
    working:=vcs.repo_working(&w.repo)
    c:=vcs.change_get(w.repo.s,working,context.temp_allocator) or_return
    diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
    diff(w,working,&diffs) or_return
    switch {
    case closing!="":
        revision=vcs.change_close(&w.repo,closing) or_return
        return revision,true,.None
    case len(diffs)>0 || c.description!="" || len(c.parents)>1: return working,true,.None
    case len(c.parents)==0:
        t.why="the project has no change to publish yet: change a file first"
        return {},false,.Invalid_Argument
    }
    return c.parents[0],false,.None
}

// Closes the working change as closed, the revision of it the org's server
// holds (vcs.change_close wrote it, or it is the working change as it is), in
// one operation, and leaves the files alone: what they hold beyond it is the
// new working change's once the snapshot records it.
@(private)
close_as :: proc(w:^vcs.Workspace,closed:vcs.Revision) -> (revision:vcs.Revision,error:vcs.Error) {
    r:=&w.repo
    c:=vcs.change_get(r.s,closed,context.temp_allocator) or_return
    vcs.change_new(r,{vcs.repo_working(r)},closing=c.description,closed=closed) or_return
    report:=snapshot(w) or_return
    return report.revision,.None
}

// Whether working holds where the shared bookmark name is now, so a publish
// from it moves the bookmark forward: a publish that would drop what another
// machine published is refused until a pull takes it.
@(private)
publish_descends :: proc(p:^Project,t:^remote.Team,refs:^authority.Refs,name:string,working:vcs.Revision) -> vcs.Error {
    target:=authority.refs_bookmark(refs,name)
    if target=={} {return .None}
    g:=&p.workspace.repo.graph
    vcs.graph_extend(g,p.workspace.repo.s,{working,target}) or_return
    if !vcs.graph_is_ancestor(g,target,working) {
        c,_:=vcs.change_get(p.workspace.repo.s,target,context.temp_allocator)
        t.why=fmt.tprintf("%s is at %s, which this working copy does not hold, so a publish would drop it: mirai kai pull (Pull in the Kai tab) takes it, then publish again (--retry does both)",name,change_text(c.id))
        return .Stale
    }
    return .None
}

// What a publish says it did, in the temp allocator.
publish_text :: proc(change,name:string,published:Published) -> string {
    if published.chunks==0 {return fmt.tprintf("Published %s to %s on %s: the server had it all.",change,name,published.server)}
    return fmt.tprintf("Published %s to %s and uploaded %s to %s.",change,name,base.bytes_text(published.bytes),published.server)
}

// What a backup says it did, in the temp allocator.
backup_text :: proc(published:Published) -> string {
    if published.chunks==0 {return fmt.tprintf("It is on %s already.",published.server)}
    return fmt.tprintf("Backed up on %s: uploaded %s.",published.server,base.bytes_text(published.bytes))
}

// Closes the working change, described by closing when given, on this
// machine: it asks the server nothing (backup sends it after). With
// paths, only the files under them close and the rest stay in the new working
// change (split). A working change with one parent, no file and no
// description, with none given, has nothing to close.
commit :: proc(p:^Project,t:^remote.Team,closing:string,paths:[]string,changed:^[dynamic]string) -> (revision:vcs.Revision,error:vcs.Error) {
    w:=&p.workspace
    snapshot_said(w,t) or_return
    mounts_closed(w,t) or_return
    text:Maybe(string)
    if closing!="" {text=closing}
    if len(paths)>0 {
        refused:string
        if revision,_,error=split(w,"@",paths,text,&refused);error!=.None {
            if refused!="" {t.why=refused}
        }
        return
    }
    working:=vcs.repo_working(&w.repo)
    c:=vcs.change_get(w.repo.s,working,context.temp_allocator) or_return
    diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
    diff(w,working,&diffs) or_return
    if len(diffs)==0 && c.description=="" && closing=="" && len(c.parents)<=1 {
        t.why="the working change is empty: change a file or describe it, then commit"
        return {},.Invalid_Argument
    }
    new_change(w,nil,"",changed,closing=text) or_return
    return revision_find(w,"@-")
}

// What a commit says of where it is, in the temp allocator.
commit_text :: proc(p:^Project,t:^remote.Team,change:string) -> string {
    l,linked:=remote.team_link_of(t,p.workspace.repo.id)
    if !linked {return fmt.tprintf("Committed %s on this machine: the project is in no org yet.",change)}
    if role,_:=remote.team_role(t,l.org,l.repo);role<.Writer {return fmt.tprintf("Committed %s on this machine: a reader of the repository keeps its commits here.",change)}
    return fmt.tprintf("Committed %s.",change)
}

// Describes revision again, a change no shared bookmark of the project's org
// holds: one the org's machines took is theirs as it is.
amend :: proc(p:^Project,t:^remote.Team,revision:vcs.Revision,description:string) -> (rewritten:vcs.Revision,error:vcs.Error) {
    w:=&p.workspace
    snapshot_said(w,t) or_return
    list:=make([dynamic]Shared_Bookmark,context.temp_allocator)
    if l,linked:=remote.team_link_of(t,w.repo.id);linked {repo_bookmarks(t,l.org,l.repo,&list)}
    for b in list {
        if b.by=={} && reaches(w.repo.s,{b.target},revision) {
            t.why=fmt.tprintf("%s holds that change, and the org's machines took it as it is: describe a new change instead",b.name)
            return {},.Invalid_Argument
        }
    }
    if rewritten,error=vcs.change_describe(&w.repo,revision,description);error!=.None {t.why=vcs.error_text(error)}
    return
}

// The change text names: a shared bookmark of the workspace's repository or
// the person@device of a machine that backed up, else what revision_find
// names in the workspace; t nil: the workspace alone. t.why says what a
// change is named by otherwise.
revision_resolve :: proc(p:^Project,t:^remote.Team,text:string) -> (revision:vcs.Revision,error:vcs.Error) {
    if t!=nil {
        if l,linked:=remote.team_link_of(t,p.workspace.repo.id);linked {
            if target,shared:=shared_find(t,l,text);shared {return target,.None}
        }
    }
    if revision,error=revision_find(&p.workspace,text);error!=.None && t!=nil {
        t.why=fmt.tprintf("%q names no single change: @, @-, a bookmark, person@device or a prefix of at least %d digits of a change id",text,CHANGE_TEXT_MIN)
    }
    return
}

// Whether anyone reads the repository of l, as its org's server says now:
// what this machine kept of the org may be from before it was made public.
@(private)
public_now :: proc(t:^remote.Team,se:^remote.Session,l:remote.Link) -> (public:bool,error:vcs.Error) {
    _,server:=remote.team_org(t,l.org) or_return
    o:=remote.team_org_refresh(t,se,l.org,server) or_return
    x,listed:=authority.org_repo(&o,l.repo)
    return listed && x.access==.Public,.None
}

// Bytes of the text of a refusal that names paths: what the editor keeps of
// the failure of a job or a backup.
REFUSAL_BYTES_MAX :: 512

// Refuses what would send revision to a repository anyone reads while the
// changes none of held reaches add a path named like a secret
// (secret_paths), before anything goes up: t.why names the first of them,
// the end of a long one, with the commit that added each when it is not
// working, and what to do, in at most REFUSAL_BYTES_MAX bytes.
@(private)
secrets_refuse :: proc(s:^store.Store,g:^vcs.Graph_Index,t:^remote.Team,what:string,held:[]vcs.Revision,revision,working:vcs.Revision) -> vcs.Error {
    secrets:=secret_paths(s,g,held,revision) or_return
    if len(secrets)==0 {return .None}
    NAMED :: 3
    SHOWN :: 48 // bytes of a path it names: three and the rest of the text fit
    names:=make([dynamic]string,context.temp_allocator)
    for x in secrets {
        if len(names)==NAMED {append(&names,"...");break}
        path:=x.path
        if len(path)>SHOWN {
            cut:=len(path)-SHOWN+len("...")
            for cut<len(path) && path[cut]&0xc0==0x80 {cut+=1}
            path=strings.concatenate({"...",path[cut:]},context.temp_allocator)
        }
        c,_:=vcs.change_get(s,x.change,context.temp_allocator)
        append(&names,x.change==working?path:fmt.tprintf("%s (commit %s)",path,change_text(c.id)))
    }
    t.why=fmt.tprintf("this repository is public, and %s would send %s, named like keys or credentials. A line of %s that names a path leaves it on disk and out of the next commit; mirai kai undo takes back a commit that added one. Nothing was sent",what,strings.join(names[:],", ",context.temp_allocator),vcs.IGNORE_FILE)
    t.why=t.why[:base.text_fit(t.why,REFUSAL_BYTES_MAX)]
    return .Invalid_Argument
}

// --- What a text names ---

// Something of an org a text may name: by name, or by its id in hex.
@(private)
Named :: struct {name:string,id:[]u8}

// The one of list text names: by its name, or by a prefix of at least
// CHANGE_TEXT_MIN digits of its id in hex. Invalid_Argument, with t.why
// saying what to give, when it names none or two of different ids.
@(private)
named_find :: proc(t:^remote.Team,what,text:string,list:[]Named) -> (found:int,error:vcs.Error) {
    lower:=strings.to_lower(strings.trim_space(text),context.temp_allocator)
    found=-1
    several:=false
    for x,i in list {
        if (x.name=="" || x.name!=text) && (len(lower)<CHANGE_TEXT_MIN || !strings.has_prefix(hex(x.id),lower)) {continue}
        several||=found>=0 && !slice.equal(list[found].id,x.id)
        found=i
    }
    if found<0 || several {
        t.why=fmt.tprintf("%q names %s %s: give its name, or at least %d hex digits of its id that no other shares",text,several?"more than one":"no",what,CHANGE_TEXT_MIN)
        return -1,.Invalid_Argument
    }
    return found,.None
}

// The org of this machine text names: its name or a prefix of its id.
org_find :: proc(t:^remote.Team,text:string) -> (org:vcs.Org_Id,error:vcs.Error) {
    ids:=remote.team_org_ids(t)
    list:=make([]Named,len(ids),context.temp_allocator)
    for &id,i in ids {
        o,_,_:=remote.team_org(t,id)
        list[i]={o.name,id[:]}
    }
    return ids[named_find(t,"org of this machine",text,list) or_return],.None
}

// The repository of org text names: its name or a prefix of its id.
repo_find :: proc(t:^remote.Team,org:vcs.Org_Id,text:string) -> (repo:authority.Repo,error:vcs.Error) {
    o,_:=remote.team_org(t,org) or_return
    list:=make([]Named,len(o.repos),context.temp_allocator)
    for &x,i in o.repos {list[i]={x.name,x.id[:]}}
    return o.repos[named_find(t,"repository of the org",text,list) or_return],.None
}

// The member of org text names: person@device, the device or the person
// alone, or a prefix of its device key.
member_find :: proc(t:^remote.Team,org:vcs.Org_Id,text:string) -> (member:authority.Member,error:vcs.Error) {
    o,_:=remote.team_org(t,org) or_return
    list:=make([]Named,3*len(o.members),context.temp_allocator)
    for &m,i in o.members {
        for name,k in ([3]string{fmt.tprintf("%s@%s",m.name,m.device),m.device,m.name}) {list[3*i+k]={name,m.key[:]}}
    }
    return o.members[(named_find(t,"member of the org",text,list) or_return)/3],.None
}

// The invite (token false) or the token of org text names, by a prefix of its
// id as the org's view lists it: its hash.
pending_find :: proc(t:^remote.Team,org:vcs.Org_Id,text:string,token:bool) -> (hash:[32]u8,error:vcs.Error) {
    o,_:=remote.team_org(t,org) or_return
    list:=make([dynamic]Named,context.temp_allocator)
    for &x in o.invites {
        if !token {append(&list,Named{"",x.hash[:]})}
    }
    for &x in o.tokens {
        if token {append(&list,Named{"",x.hash[:]})}
    }
    found:=named_find(t,token?"token of the org":"invite of the org",text,list[:]) or_return
    copy(hash[:],list[found].id)
    return hash,.None
}

@(private)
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
    key:vcs.Key,
    name,device:string,
    role:vcs.Role,
    you:bool,
}

// Where a repository's shared main is, as this machine holds it.
Repo_Main_State :: enum u8 {
    Unpublished, // nobody published main, as the server said last
    Coming,      // published: its history is not here yet (a pull brings it)
    Here,        // its history is here; its files come when a workspace pulls it
}

Repo_View :: struct {
    id:vcs.Repo_Id,
    name:string,
    access:authority.Repo_Access,
    least:vcs.Role,       // the least role in the org that counts in it
    role:vcs.Role,        // this machine's in it
    roles:[]Member_View,  // the members it lists with a role of their own: an admin's view, else this machine's alone
    main_state:Repo_Main_State,
    main:string,      // the change id main names, "" while its change is not here
    linked:bool,      // a workspace of this machine is one of it
    size:Maybe(i64),  // total file bytes of main's tree, once its history is here
}

// An invite an org's admin made that nobody used yet.
Invite_View :: struct {
    hash:[32]u8,
    name:string,  // who it is for, "" when its maker did not say
    role:vcs.Role,
    expires:i64,  // ns
}

Token_View :: struct {
    hash:[32]u8,
    label:string,
    scopes:authority.Scopes,
    expires:i64,  // ns
}

Org_View :: struct {
    id:vcs.Org_Id,
    name:string,
    role:string,   // this machine's
    server:string, // host:port of the org's server
    members:[]Member_View,
    repos:[]Repo_View,
    invites:[]Invite_View, // an admin's view
    tokens:[]Token_View,
}

// What an org shows, as its server said last; its strings in allocator.
org_view :: proc(t:^remote.Team,id:vcs.Org_Id,v:^Org_View,allocator:=context.temp_allocator) -> vcs.Error {
    o,server:=remote.team_org(t,id) or_return
    s:=t.store
    v^={id=id}
    v.name=clone(o.name,allocator) or_return
    if role,ok:=authority.org_role(&o,t.identity.key);ok {v.role=role_text(role)}
    v.server=clone(remote.server_host(server),allocator) or_return
    members,me:=make([]Member_View,len(o.members),allocator)
    repos,re:=make([]Repo_View,len(o.repos),allocator)
    invites,ie:=make([]Invite_View,len(o.invites),allocator)
    tokens,te:=make([]Token_View,len(o.tokens),allocator)
    if me!=nil || re!=nil || ie!=nil || te!=nil {return .Out_Of_Memory}
    v.members,v.repos,v.invites,v.tokens=members,repos,invites,tokens
    for m,i in o.members {
        x:=&v.members[i]
        x.key,x.role,x.you=m.key,m.role,m.key==t.identity.key
        x.name=clone(m.name,allocator) or_return
        x.device=clone(m.device,allocator) or_return
    }
    for i,k in o.invites {
        v.invites[k]={hash=i.hash,role=i.role,expires=i.expires}
        v.invites[k].name=clone(i.name,allocator) or_return
    }
    for x,k in o.tokens {
        v.tokens[k]={hash=x.hash,scopes=x.scopes,expires=x.expires}
        v.tokens[k].label=clone(x.label,allocator) or_return
    }
    links:=remote.team_links(t)
    for r,i in o.repos {
        x:=&v.repos[i]
        x.id,x.access,x.least,x.role=r.id,r.access,r.min_role,authority.org_repo_role(&o,r.id,t.identity.key)
        x.name=clone(r.name,allocator) or_return
        own,oe:=make([]Member_View,len(r.roles),allocator)
        if oe!=nil {return .Out_Of_Memory}
        x.roles=own
        for listed,k in r.roles {
            // Each is a member, which the document's reader checked.
            for m in v.members {
                if m.key==listed.key {x.roles[k]=m}
            }
            x.roles[k].role=listed.role
        }
        if target,published:=remote.team_bookmark(t,id,r.id,vcs.BOOKMARK_DEFAULT);published {
            x.main_state=.Coming
            if c,ce:=vcs.change_get(s,target,context.temp_allocator);ce==.None {
                x.main_state=.Here
                x.main=change_text(c.id,allocator)
                if totals,te:=vcs.tree_totals(s,c.tree);te==.None {x.size=i64(totals.size)}
            }
        }
        for l in links {x.linked||=l.org==id && l.repo==r.id}
    }
    return .None
}

// Reads from their servers every org of this machine and the refs of each of
// its repositories: what the views show after it is what the servers hold
// now. reached: how many orgs answered.
orgs_sync :: proc(t:^remote.Team,cancel:^bool=nil) -> (reached:int) {
    for id in remote.team_org_ids(t) {
        _,server,e:=remote.team_org(t,id)
        if e!=.None {continue}
        se:remote.Session
        if remote.team_connect(t,id,&se,cancel)!=.None {continue}
        o,oe:=remote.team_org_refresh(t,&se,id,server)
        if oe==.None {
            reached+=1
            for r in o.repos {remote.team_refs_sync(t,&se,id,r.id)}
        }
        remote.session_close(&se)
    }
    return
}

// Where a workspace's working copy is against its repository's shared main.
Workspace_Sync :: enum u8 {
    Unlinked,    // in no org of this machine
    Unpublished, // nobody published main
    Synced,      // the working copy is main
    Ahead,       // it has what main lacks: a publish shares it
    Behind,      // main has what it lacks: a pull takes it
    Diverged,    // both: a pull merges main, then a publish shares the rest
}

// Whether the working copy has what main lacks.
sync_ahead :: proc(sync:Workspace_Sync) -> bool {return sync==.Unpublished || sync==.Ahead || sync==.Diverged}

// Whether main has what the working copy lacks.
sync_behind :: proc(sync:Workspace_Sync) -> bool {return sync==.Behind || sync==.Diverged}

// What a project list row shows of a local Kai workspace's org link and
// publish state, read without taking the workspace lock or hashing files.
Project_Sync_State :: struct {
    kai:string,         // what the workspace is on: a bookmark or the working change
    sync:Workspace_Sync,
    can_publish:bool,   // this machine writes in the linked org
    main_here:bool,     // when behind: the files of main are here, so a pull needs no server
    size:Maybe(i64),    // total file bytes of the working copy
    conflicts:u32,      // files in conflict in the working copy: a publish is refused until they are resolved
}

// Changes a list of projects walks from a working copy or main to tell which
// holds the other; past it a working copy counts as behind and unpublished,
// which a pull or a publish then finds is not so.
SYNC_WALK_MAX :: 1024

project_sync_state :: proc(s:^store.Store,t:^remote.Team,root:string,allocator:=context.temp_allocator) -> (state:Project_Sync_State) {
    if s==nil || s.root=="" {return}
    repo,working,change_id,bookmark,ok:=vcs.workspace_working_info(s,root)
    if !ok {return}
    state.kai=bookmark!=""?strings.clone(bookmark,allocator):change_text(change_id,allocator)
    c,ce:=vcs.change_get(s,working,context.temp_allocator)
    if ce==.None {
        if totals,te:=vcs.tree_totals(s,c.tree);te==.None {state.size,state.conflicts=i64(totals.size),totals.conflicts}
    }
    if t==nil {return}
    l,linked:=remote.team_link_of(t,repo)
    if !linked {return}
    if role,_:=remote.team_role(t,l.org,l.repo);role>=.Writer {state.can_publish=true}
    // A working change that does not read is published by nobody this machine can tell.
    state.sync=.Unpublished
    if ce!=.None {return}
    main_target,has_main:=remote.team_bookmark(t,l.org,l.repo,vcs.BOOKMARK_DEFAULT)
    if !has_main {return}
    ours:=working_ours(s,working,&c)
    ahead:=false
    if reaches(s,ours,main_target) {
        // What holds main and is not main is ahead of it, unless it holds
        // main's files alone and says nothing more: a publish shares nothing.
        for o in ours {ahead||=o!=main_target}
        if ahead && c.description=="" && state.conflicts==0 {
            if m,me:=vcs.change_get(s,main_target,context.temp_allocator);me==.None && m.tree==c.tree {ahead=false}
        }
        state.sync=ahead?.Ahead:.Synced
        return
    }
    for o in ours {ahead||=!reaches(s,{main_target},o)}
    state.sync=ahead?.Diverged:.Behind
    lacking,le:=remote.files_lacking(s,main_target,{working},nil,remote.obliterated(s,l.org,l.repo))
    state.main_here=le==.None && len(lacking)==0
    return
}

// What of a working copy is this machine's: the working change when it
// changed a file of its one parent, has a description or merges, else its
// parent. Read without a repository, so a merge counts as changed.
@(private)
working_ours :: proc(s:^store.Store,working:vcs.Revision,c:^vcs.Change) -> []vcs.Revision {
    if c.description=="" && len(c.parents)==1 {
        if parent,e:=vcs.change_get(s,c.parents[0],context.temp_allocator);e==.None && parent.tree==c.tree {return c.parents}
    }
    ours:=make([]vcs.Revision,1,context.temp_allocator)
    ours[0]=working
    return ours
}

// Whether target is one of from or their ancestors, within SYNC_WALK_MAX changes.
@(private)
reaches :: proc(s:^store.Store,from:[]vcs.Revision,target:vcs.Revision) -> bool {
    stack:=make([dynamic]vcs.Revision,context.temp_allocator)
    seen:=make(map[vcs.Revision]struct{},allocator=context.temp_allocator)
    append(&stack,..from)
    for len(stack)>0 && len(seen)<SYNC_WALK_MAX {
        r:=pop(&stack)
        if r==target {return true}
        if r in seen {continue}
        seen[r]={}
        c,e:=vcs.change_get(s,r,context.temp_allocator)
        if e!=.None {continue}
        append(&stack,..c.parents)
    }
    return false
}

// What taking a shared change into a working copy did.
@(private)
Integrated :: struct {
    revision:vcs.Revision,
    conflicts:u32,
    up_to_date:bool,
}

// Takes target, what the org shares as name and a pull brought, into the
// working copy: a new working change on target and on what of the working
// copy target lacks (working_ours, with the merge of its parents' trees
// standing for one parent), whose trees merge. Every local change and edit
// stays: the edits of the working copy close as they are, and a file both
// sides changed apart is a conflict value. A merge whose tree is target's, of
// changes none of which is described, is on target alone: the working copy is
// then target, with nothing to publish. A target that is the working change
// itself as a publish closed it, cut before its operation, closes it here
// (close_as). It asks the server nothing: Missing,
// with t.why, while a pull did not bring its history or its files yet.
@(private)
integrate :: proc(p:^Project,t:^remote.Team,target:vcs.Revision,name:string,changed:^[dynamic]string) -> (result:Integrated,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    working:=vcs.repo_working(r)
    c:=vcs.change_get(r.s,working,context.temp_allocator) or_return
    if vcs.graph_extend(&r.graph,r.s,{working,target})!=.None {
        t.why=fmt.tprintf("the history of %s is not here yet: a pull brings it once the org's server answers",name)
        return {},.Missing
    }
    if shared,e:=vcs.change_get(r.s,target,context.temp_allocator);e==.None && shared.id==c.id {
        // A publish cut before its operation left the org with the working change as it closed it.
        if revision,e:=close_as(w,target);e!=.Stale {return {revision=revision},e}
    }
    if vcs.graph_is_ancestor(&r.graph,target,working) {return {revision=working,up_to_date=true},.None}
    if lacking,le:=remote.files_lacking(r.s,target,{working},w.state.only[:],w.obliterated);le!=.None || len(lacking)>0 {
        t.why=fmt.tprintf("the files of %s are not here yet: a pull brings them once the org's server answers",name)
        return {},.Missing
    }
    ours:=[]vcs.Revision{working}
    if c.description=="" {
        if tree,e:=vcs.parents_tree(r,c.parents);e==.None && tree==c.tree {ours=c.parents}
    }
    parents:=make([dynamic]vcs.Revision,context.temp_allocator)
    for o in ours {
        if vcs.graph_is_ancestor(&r.graph,o,target) {continue}
        if len(parents)==vcs.PARENTS_MAX-1 {
            t.why="the working copy merges as many changes as a change may: publish or commit it first"
            return {},.Too_Large
        }
        append(&parents,o)
    }
    append(&parents,target)
    if len(parents)>1 {
        shared:=vcs.change_get(r.s,target,context.temp_allocator) or_return
        merged:=vcs.parents_tree(r,parents[:]) or_return
        described:=false
        for o in parents[:len(parents)-1] {
            x:=vcs.change_get(r.s,o,context.temp_allocator) or_return
            described||=x.description!=""
        }
        if merged==shared.tree && !described {
            parents[0]=target
            resize(&parents,1)
        }
    }
    result.revision=new_change(w,parents[:],"",changed) or_return
    made:=vcs.change_get(r.s,result.revision,context.temp_allocator) or_return
    totals:=vcs.tree_totals(r.s,made.tree) or_return
    result.conflicts=totals.conflicts
    return
}

// Opens the workspace at root, pulls main into it and closes it: a pull from
// the Launcher, without opening the 3D editor.
project_pull_folder :: proc(s:^store.Store,t:^remote.Team,root:string,types:^asset.Types=nil,progress:^remote.Progress=nil,cancel:^bool=nil) -> (pulled:Pulled,error:vcs.Error) {
    p:=new(Project,context.temp_allocator)
    if p==nil {return {},.Out_Of_Memory}
    if e:=project_open(p,root,s,types);e!=.None {
        if e==.Locked {t.why="another editor holds this project: pull from that editor's Kai tab"}
        return {},e
    }
    defer project_close(p)
    return pull(p,t,"",nil,progress,cancel)
}

// What a workspace leaving its folder keeps: its working copy snapshotted
// into the store, where its changes stay as a head of its repository.
Set_Aside :: struct {
    revision:vcs.Revision, // the working change, snapshotted
    repo:vcs.Repo_Id,
    linked:bool,           // it is a workspace of an org's repository
    unpublished:bool,      // no org has all it holds: linked with changes main lacks, or in no org
    alone:bool,            // no other workspace of its repository is in its view
}

// Snapshots the workspace at root and says what of it no org has, before its
// folder goes. Locked, with t.why, while an editor holds it.
project_set_aside :: proc(s:^store.Store,t:^remote.Team,root:string,types:^asset.Types=nil) -> (aside:Set_Aside,error:vcs.Error) {
    p:=new(Project,context.temp_allocator)
    if p==nil {return {},.Out_Of_Memory}
    if e:=project_open(p,root,s,types);e!=.None {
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
    aside.unpublished=state.sync==.Unlinked || sync_ahead(state.sync)
    return aside,.None
}

// Opens the workspace at root, publishes it to main and closes it: a publish
// from the Launcher, without opening the 3D editor. change: the id of what
// main names now, in allocator.
project_publish_folder :: proc(s:^store.Store,t:^remote.Team,root:string,types:^asset.Types=nil,allocator:=context.temp_allocator,progress:^remote.Progress=nil,cancel:^bool=nil) -> (change:string,published:Published,error:vcs.Error) {
    p:=new(Project,context.temp_allocator)
    if p==nil {return "",{},.Out_Of_Memory}
    if e:=project_open(p,root,s,types);e!=.None {
        if e==.Locked {t.why="another editor holds this project: publish from that editor"}
        return "",{},e
    }
    defer project_close(p)
    revision:vcs.Revision
    revision,published,error=publish(p,t,{},nil,progress,cancel)
    if c,ce:=vcs.change_get(s,revision,context.temp_allocator);ce==.None {change=change_text(c.id,allocator)}
    return
}

// Pulls a repository of an org into root, a new or empty folder: makes the
// workspace, brings main and writes its files. The workspace is closed again.
project_clone_folder :: proc(s:^store.Store,t:^remote.Team,root:string,org:vcs.Org_Id,repo:vcs.Repo_Id,types:^asset.Types=nil,progress:^remote.Progress=nil,cancel:^bool=nil,only:[]string=nil) -> (pulled:Pulled,error:vcs.Error) {
    p:=new(Project,context.temp_allocator)
    if p==nil {return {},.Out_Of_Memory}
    project_clone(p,t,root,s,org,repo,types) or_return
    defer project_close(p)
    if len(only)>0 {only_list(p,t,only) or_return}
    pulled=pull(p,t,"",nil,progress,cancel) or_return
    if pulled.offline {
        t.why="the org's server does not answer: the repository comes once it does"
        return pulled,.Unreachable
    }
    // The manifest came with the files: what the workspace tracks follows it.
    checkouts_read(&p.checkouts,p.workspace.root)
    return
}

@(private)
clone :: proc(text:string,allocator:runtime.Allocator) -> (string,vcs.Error) {
    made,e:=strings.clone(text,allocator)
    if e!=nil {return "",.Out_Of_Memory}
    return made,.None
}
