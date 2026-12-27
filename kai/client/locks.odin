package client

import "core:bytes"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:store"

// The locks of the paths of a project in its team, which its server keeps and
// enforces: a lock is one member's, so two people do not edit apart what
// cannot merge, and a protected path is changed by whom an admin says. A
// push that changes a path another locked is refused, whatever this
// machine shows; a lock stands until its holder pushes that path to
// main or releases it, or an admin drops it, and a path is protected until an
// admin ends it. A lock is taken on the version of the file main has (Stale otherwise), and a
// file no driver merges is locked as soon as the editor sees it edited. With
// the server away nothing can be asked: Unreachable, and the work goes on.

// Bytes of a file past which it is taken as one no driver merges, unread.
MERGEABLE_BYTES_MAX :: 64<<20

Lock_View :: struct {
    path:string,
    holder:string, // person@device, as the team names that machine; of a protected path, who may change it
    mine:bool,     // this device holds it
    protected:bool,
}

// How the team names the device of key, in the temp allocator: person@device,
// or the start of its key once the team no longer lists it.
member_text :: proc(o:^remote.Directory,key:vcs.Key) -> string {
    for m in o.members {
        for d in m.user.devices {if d.key==key {return fmt.tprintf("%s@%s",m.user.name,d.name)}}
    }
    key:=key
    return hex(key[:4])
}

@(private)
repo_naming :: proc(t:^remote.Machine,se:^remote.Session,repo:vcs.Repo_Id,holders:[]vcs.Key) -> remote.Directory {
    o,e:=remote.machine_directory_refresh(t,se,repo_scope(repo))
    if e!=.None {return repo_directory(t,repo)}
    return o
}

// Who may change a protected path, in the temp allocator.
protected_text :: proc(o:^remote.Directory,h:^authority.Lock) -> string {
    who:=make([dynamic]string,context.temp_allocator)
    if h.min_role!=.None {append(&who,fmt.tprintf("%ss and up",role_text(h.min_role)))}
    for k in h.holders {append(&who,member_text(o,k))}
    if len(who)==0 {return "nobody"}
    return strings.join(who[:],", ",context.temp_allocator)
}

// The locks of the repository repo that stand now, by path.
locks_repo :: proc(repo:vcs.Repo_Id,t:^remote.Machine,out:^[dynamic]Lock_View,allocator:=context.temp_allocator,cancel:^bool=nil,root:="",host:=Host{}) -> vcs.Error {
    l:=repo_link_of(repo,t,root,host) or_return
    se:remote.Session
    repo_connect(t,l,&se,cancel) or_return
    defer remote.session_close(&se)
    refs,_,e:=remote.refs_read(&se,l.repo)
    if e!=.None {return remote.machine_said(t,&se,e)}
    holders:=make([dynamic]vcs.Key,context.temp_allocator)
    for x in refs.locks {append(&holders,..x.holders)}
    o:=repo_naming(t,&se,l.repo,holders[:])
    for &x in refs.locks {
        view:=Lock_View{mine=x.kind==.Taken && x.holders[0]==t.identity.key,protected=x.kind==.Protected}
        view.path=clone(x.path,allocator) or_return
        view.holder=clone(x.kind==.Protected?protected_text(&o,&x):member_text(&o,x.holders[0]),allocator) or_return
        if _,ae:=append(out,view);ae!=nil {return .Out_Of_Memory}
    }
    return .None
}

// The locks of the workspace's repository that stand now, by path.
locks :: proc(p:^Project,t:^remote.Machine,out:^[dynamic]Lock_View,allocator:=context.temp_allocator,cancel:^bool=nil) -> vcs.Error {
    return locks_repo(p.workspace.repo.id,t,out,allocator,cancel,p.workspace.root,p.host)
}

// Says in t.why which lock refused se's last request (Locked), as the team
// names who stands behind it.
@(private)
locked_why :: proc(t:^remote.Machine,se:^remote.Session,l:remote.Link) {
    o:=repo_naming(t,se,l.repo,{se.holder})
    who:=member_text(&o,se.holder)
    path:=strings.clone(se.holder_path,context.temp_allocator)
    protected:=false
    if refs,_,e:=remote.refs_read(se,l.repo);e==.None {
        at,found:=slice.binary_search_by(refs.locks[:],path,proc(h:authority.Lock,p:string) -> slice.Ordering {return slice.cmp(h.path,p)})
        if found && refs.locks[at].kind==.Protected {
            protected=true
            who=protected_text(&o,&refs.locks[at])
        }
    }
    if protected {
        t.why=fmt.tprintf("%s is a protected path, for %s to change: an admin of the team says who ("+vcs.PROGRAM+" team repo <team> protect)",path,who)
    } else {
        t.why=fmt.tprintf("%s holds %s: ask them to push or release it, or an admin of the team drops it with "+vcs.PROGRAM+" lock --release --force",who,path)
    }
}

// The address the file path has where the working copy stands on main
// (zero: none): in main when the working copy comes from it, else in where
// the two meet; zero when this machine does not hold main, which a lock of a
// file main has refuses as Stale. The caller brought main's history.
@(private)
lock_base :: proc(s:^store.Store,g:^vcs.Graph_Index,working,main:vcs.Revision,path:string) -> store.Hash {
    if main=={} {return {}}
    if vcs.graph_extend(g,s,{working,main})!=.None {return {}}
    stand:=main
    if !vcs.graph_is_ancestor(g,main,working) {
        bases:=make([dynamic]vcs.Revision,context.temp_allocator)
        if vcs.graph_merge_bases(g,working,main,&bases)!=.None || len(bases)==0 {return {}}
        stand=bases[0]
    }
    c,e:=vcs.commit_get(s,stand,context.temp_allocator)
    if e!=.None {return {}}
    entry,_:=vcs.tree_entry(s,c.tree,path)
    return entry.address
}

// Takes the lock of a file of repo at working, or leaves it this device's, on
// the version main has of it. Uses its own temporary graph index so background
// threads never mutate a workspace's graph.
lock_at :: proc(s:^store.Store,repo:vcs.Repo_Id,working:vcs.Revision,t:^remote.Machine,path:string,force:=false,cancel:^bool=nil,root:="",host:=Host{}) -> (holder:string,error:vcs.Error) {
    l:=repo_link_of(repo,t,root,host) or_return
    se:remote.Session
    remote.machine_dial(t,l.server,&se,cancel) or_return
    defer remote.session_close(&se)
    // The history main reaches comes first: where the working copy meets it is read here.
    refs:=refs_sync(t,&se,l) or_return
    main:=authority.refs_branch(&refs,vcs.BRANCH_DEFAULT)
    g:vcs.Graph_Index
    vcs.graph_init(&g,context.temp_allocator)
    base:=lock_base(s,&g,working,main,path)
    e:=remote.lock_set(&se,l.repo,path,base,force)
    if e==.Locked {
        locked_why(t,&se,l)
        o:=repo_naming(t,&se,l.repo,{se.holder})
        return member_text(&o,se.holder),.Locked
    }
    if e!=.None {return "",remote.machine_said(t,&se,e)}
    return "",.None
}

// Takes the lock of a file of the project, or leaves it this device's, on
// the version main has of it. Locked, with who holds it in holder and in
// t.why, when another lock stands; Stale when main changed the file since
// the working copy took it; force: an admin's, over another's lock.
lock :: proc(p:^Project,t:^remote.Machine,path:string,force:=false,cancel:^bool=nil) -> (holder:string,error:vcs.Error) {
    r:=&p.workspace.repo
    return lock_at(r.s,r.id,vcs.repo_working(r),t,path,force,cancel,p.workspace.root,p.host)
}

// Releases the locks this device holds on paths in repo (force: an admin's,
// whoever holds them); no path: every lock this device holds in the repository.
unlock_repo :: proc(repo:vcs.Repo_Id,t:^remote.Machine,paths:[]string,force:=false,cancel:^bool=nil,root:="",host:=Host{}) -> (released:int,error:vcs.Error) {
    l:=repo_link_of(repo,t,root,host) or_return
    se:remote.Session
    remote.machine_dial(t,l.server,&se,cancel) or_return
    defer remote.session_close(&se)
    paths:=paths
    if len(paths)==0 {
        refs,_,e:=remote.refs_read(&se,l.repo)
        if e!=.None {return 0,remote.machine_said(t,&se,e)}
        own:=make([dynamic]string,context.temp_allocator)
        for x in refs.locks {
            if x.kind==.Taken && x.holders[0]==t.identity.key {append(&own,x.path)}
        }
        if len(own)==0 {return 0,.None}
        paths=own[:]
    }
    n,e:=remote.lock_drop(&se,l.repo,paths,force)
    if e!=.None {return 0,remote.machine_said(t,&se,e)}
    return n,.None
}

// Releases the locks this device holds on paths (force: an admin's, whoever
// holds them); no path: every lock this device holds in the repository.
unlock :: proc(p:^Project,t:^remote.Machine,paths:[]string,force:=false,cancel:^bool=nil) -> (released:int,error:vcs.Error) {
    return unlock_repo(p.workspace.repo.id,t,paths,force,cancel,p.workspace.root,p.host)
}

// Protects path in the repository repo of team: members change it, and who has
// the role least (None: nobody by role); drop ends it. An admin's; no push
// ends it.
path_protect :: proc(t:^remote.Machine,repo:vcs.Repo_Id,path:string,least:vcs.Role,members:[]vcs.Key,drop:=false,cancel:^bool=nil) -> vcs.Error {
    se:remote.Session
    remote.machine_connect(t,&se,cancel) or_return
    defer remote.session_close(&se)
    e:vcs.Error
    if drop {
        dropped:int
        if dropped,e=remote.lock_drop(&se,repo,{path});e==.None && dropped==0 {
            t.why=fmt.tprintf("%s is no protected path of the repository",path)
            return .Missing
        }
    } else {
        sorted:=slice.clone(members,context.temp_allocator)
        slice.sort_by(sorted,proc(a,b:vcs.Key) -> bool {
            a,b:=a,b
            return bytes.compare(a[:],b[:])<0
        })
        e=remote.path_protect(&se,repo,path,least,slice.unique(sorted))
    }
    if e==.Locked {
        locked_why(t,&se,{repo=repo})
        return e
    }
    if e!=.None {return remote.machine_said(t,&se,e)}
    return .None
}

// Whether no driver of the project merges the file at path as it is on disk:
// one that conflicts whole whenever two sides change it, so is locked as soon
// as it is edited. A file past MERGEABLE_BYTES_MAX is taken as one unread.
unmergeable :: proc(p:^Project,path:string) -> bool {
    full:=path_join(p.workspace.root,path)
    info,se:=os.stat(full,context.temp_allocator)
    if se!=nil || info.type!=.Regular {return false}
    if info.size>MERGEABLE_BYTES_MAX {return true}
    data,re:=os.read_entire_file(full,context.allocator)
    if re!=nil {return false}
    defer delete(data)
    return !vcs.drivers_merge_file(p.workspace.options.drivers,path,data)
}
