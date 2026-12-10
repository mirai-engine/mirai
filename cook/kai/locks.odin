package kai_assets

import "core:bytes"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:project"
import "mirai:store"

// The holds of the paths of a project in its org, which its server keeps and
// enforces: a lock is one member's, so two people do not edit apart what
// cannot merge, and a rule is an admin's word on who changes a path. A
// publish that changes a path another holds is refused, whatever this
// machine shows; a lock holds until its holder publishes that path or
// releases it, or an admin drops it, and a rule until an admin drops it. A
// lock is taken on the version of the file main has (Stale otherwise), and a
// file no driver merges is locked as soon as the editor sees it edited. With
// the server away nothing can be asked: Unreachable, and the work goes on.

// Bytes of a file past which it is taken as one no driver merges, unread.
MERGEABLE_BYTES_MAX :: 64<<20

Lock_View :: struct {
    path:string,
    holder:string, // person@device, as the org names that machine; of a rule, who it lets change the path
    mine:bool,     // this device holds it
    rule:bool,
}

// How the org names the device of key, in the temp allocator: person@device,
// or the start of its key once the org no longer lists it.
member_text :: proc(o:^authority.Org,key:vcs.Key) -> string {
    for m in o.members {
        if m.key==key {return fmt.tprintf("%s@%s",m.name,m.device)}
    }
    key:=key
    return hex(key[:4])
}

// The org as this machine keeps it, read again from its server when it does
// not list every key of holders: a member that joined since.
@(private)
org_naming :: proc(t:^remote.Team,se:^remote.Session,org:vcs.Org_Id,holders:[]vcs.Key) -> authority.Org {
    o,server,_:=remote.team_org(t,org)
    for key in holders {
        if _,listed:=authority.org_role(&o,key);listed {continue}
        if fresh,e:=remote.team_org_refresh(t,se,org,server);e==.None {return fresh}
        break
    }
    return o
}

// Who a rule lets change its path, in the temp allocator.
@(private)
rule_text :: proc(o:^authority.Org,h:^authority.Hold) -> string {
    who:=make([dynamic]string,context.temp_allocator)
    if h.min_role!=.None {append(&who,fmt.tprintf("%ss and up",role_text(h.min_role)))}
    for k in h.holders {append(&who,member_text(o,k))}
    if len(who)==0 {return "nobody"}
    return strings.join(who[:],", ",context.temp_allocator)
}

// The holds of the repository repo that stand now, by path.
locks_repo :: proc(repo:vcs.Repo_Id,t:^remote.Team,out:^[dynamic]Lock_View,allocator:=context.temp_allocator,cancel:^bool=nil,root:="") -> vcs.Error {
    l:=repo_link_of(repo,t,root) or_return
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel) or_return
    defer remote.session_close(&se)
    refs,_,e:=remote.refs_read(&se,l.org,l.repo)
    if e!=.None {return remote.team_said(t,&se,e)}
    holders:=make([dynamic]vcs.Key,context.temp_allocator)
    for x in refs.holds {append(&holders,..x.holders)}
    o:=org_naming(t,&se,l.org,holders[:])
    for &x in refs.holds {
        view:=Lock_View{mine=x.kind==.Lock && x.holders[0]==t.identity.key,rule=x.kind==.Rule}
        view.path=clone(x.path,allocator) or_return
        view.holder=clone(x.kind==.Rule?rule_text(&o,&x):member_text(&o,x.holders[0]),allocator) or_return
        if _,ae:=append(out,view);ae!=nil {return .Out_Of_Memory}
    }
    return .None
}

// The holds of the workspace's repository that stand now, by path.
locks :: proc(p:^Project,t:^remote.Team,out:^[dynamic]Lock_View,allocator:=context.temp_allocator,cancel:^bool=nil) -> vcs.Error {
    return locks_repo(p.workspace.repo.id,t,out,allocator,cancel,p.workspace.root)
}

// Says in t.why which hold refused se's last request (Locked), as the org
// names who stands behind it.
@(private)
held_why :: proc(t:^remote.Team,se:^remote.Session,l:remote.Link) {
    o:=org_naming(t,se,l.org,{se.holder})
    who:=member_text(&o,se.holder)
    path:=strings.clone(se.holder_path,context.temp_allocator)
    rule:=false
    if refs,_,e:=remote.refs_read(se,l.org,l.repo);e==.None {
        at,found:=slice.binary_search_by(refs.holds[:],path,proc(h:authority.Hold,p:string) -> slice.Ordering {return slice.cmp(h.path,p)})
        if found && refs.holds[at].kind==.Rule {
            rule=true
            who=rule_text(&o,&refs.holds[at])
        }
    }
    if rule {
        t.why=fmt.tprintf("a rule of an admin keeps %s for %s: an admin of the org changes it",path,who)
    } else {
        t.why=fmt.tprintf("%s holds %s: ask them to publish or release it, or an admin of the org drops it with mirai kai lock --release --force",who,path)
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
    c,e:=vcs.change_get(s,stand,context.temp_allocator)
    if e!=.None {return {}}
    entry,_:=vcs.tree_entry(s,c.tree,path)
    return entry.address
}

// Takes the lock of a file of repo at working, or leaves it this device's, on
// the version main has of it. Uses its own temporary graph index so background
// threads never mutate a workspace's graph.
lock_at :: proc(s:^store.Store,repo:vcs.Repo_Id,working:vcs.Revision,t:^remote.Team,path:string,force:=false,cancel:^bool=nil,root:="") -> (holder:string,error:vcs.Error) {
    l:=repo_link_of(repo,t,root) or_return
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel) or_return
    defer remote.session_close(&se)
    // The history main reaches comes first: where the working copy meets it is read here.
    refs:=refs_sync(t,&se,l) or_return
    main:=authority.refs_bookmark(&refs,vcs.BOOKMARK_DEFAULT)
    g:vcs.Graph_Index
    vcs.graph_init(&g,context.temp_allocator)
    base:=lock_base(s,&g,working,main,path)
    e:=remote.lock_set(&se,l.org,l.repo,path,base,force)
    if e==.Locked {
        held_why(t,&se,l)
        o:=org_naming(t,&se,l.org,{se.holder})
        return member_text(&o,se.holder),.Locked
    }
    if e!=.None {return "",remote.team_said(t,&se,e)}
    return "",.None
}

// Takes the lock of a file of the project, or leaves it this device's, on
// the version main has of it. Locked, with who holds it in holder and in
// t.why, when another hold stands; Stale when main changed the file since
// the working copy took it; force: an admin's, over another's hold.
lock :: proc(p:^Project,t:^remote.Team,path:string,force:=false,cancel:^bool=nil) -> (holder:string,error:vcs.Error) {
    r:=&p.workspace.repo
    return lock_at(r.s,r.id,vcs.repo_working(r),t,path,force,cancel,p.workspace.root)
}

// Releases the locks this device holds on paths in repo (force: an admin's,
// whoever holds them); no path: every lock this device holds in the repository.
unlock_repo :: proc(repo:vcs.Repo_Id,t:^remote.Team,paths:[]string,force:=false,cancel:^bool=nil,root:="") -> (released:int,error:vcs.Error) {
    l:=repo_link_of(repo,t,root) or_return
    se:remote.Session
    remote.team_connect(t,l.org,&se,cancel) or_return
    defer remote.session_close(&se)
    paths:=paths
    if len(paths)==0 {
        refs,_,e:=remote.refs_read(&se,l.org,l.repo)
        if e!=.None {return 0,remote.team_said(t,&se,e)}
        own:=make([dynamic]string,context.temp_allocator)
        for x in refs.holds {
            if x.kind==.Lock && x.holders[0]==t.identity.key {append(&own,x.path)}
        }
        if len(own)==0 {return 0,.None}
        paths=own[:]
    }
    n,e:=remote.hold_drop(&se,l.org,l.repo,paths,force)
    if e!=.None {return 0,remote.team_said(t,&se,e)}
    return n,.None
}

// Releases the locks this device holds on paths (force: an admin's, whoever
// holds them); no path: every lock this device holds in the repository.
unlock :: proc(p:^Project,t:^remote.Team,paths:[]string,force:=false,cancel:^bool=nil) -> (released:int,error:vcs.Error) {
    return unlock_repo(p.workspace.repo.id,t,paths,force,cancel,p.workspace.root)
}

// Sets the rule of path in the repository repo of org: who changes it
// besides members, by role (None: nobody by role); drop removes it. An
// admin's; no publish drops it.
rule_set :: proc(t:^remote.Team,org:vcs.Org_Id,repo:vcs.Repo_Id,path:string,least:vcs.Role,members:[]vcs.Key,drop:=false,cancel:^bool=nil) -> vcs.Error {
    se:remote.Session
    remote.team_connect(t,org,&se,cancel) or_return
    defer remote.session_close(&se)
    e:vcs.Error
    if drop {
        dropped:int
        if dropped,e=remote.hold_drop(&se,org,repo,{path});e==.None && dropped==0 {
            t.why=fmt.tprintf("the repository has no rule of %s",path)
            return .Missing
        }
    } else {
        sorted:=slice.clone(members,context.temp_allocator)
        slice.sort_by(sorted,proc(a,b:vcs.Key) -> bool {
            a,b:=a,b
            return bytes.compare(a[:],b[:])<0
        })
        e=remote.rule_set(&se,org,repo,path,least,slice.unique(sorted))
    }
    if e==.Locked {
        held_why(t,&se,{org=org,repo=repo})
        return e
    }
    if e!=.None {return remote.team_said(t,&se,e)}
    return .None
}

// Whether no driver of the project merges the file at path as it is on disk:
// one that conflicts whole whenever two sides change it, so is locked as soon
// as it is edited. A file past MERGEABLE_BYTES_MAX is taken as one unread.
unmergeable :: proc(p:^Project,path:string) -> bool {
    full:=project.path(p.workspace.root,path,allocator=context.temp_allocator)
    info,se:=os.stat(full,context.temp_allocator)
    if se!=nil || info.type!=.Regular {return false}
    if info.size>MERGEABLE_BYTES_MAX {return true}
    data,re:=os.read_entire_file(full,context.temp_allocator)
    return re==nil && !vcs.drivers_merge_file(p.drivers[:],path,data)
}
