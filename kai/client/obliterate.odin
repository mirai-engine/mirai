package client

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// Removing a path from a repository of a team for good, an admin's: the
// files it held in history become tombstones of the repository's refs
// (authority.obliterate), which leave the server's disk at once and a
// member's store at its next pull, and which a checkout leaves off the disk.
// No commit is rewritten and no branch goes back.

Obliterate_Options :: struct {
    commit:string, // a prefix of a commit id the refs reach: only the files path holds there; "": every version
    tip:bool,      // main still holds path: a new commit on main takes it out first
}

Obliterated :: struct {
    objects:int,      // files removed now
    tip:vcs.Revision, // the commit on main that took path out; zero: none was needed
}

// Removes path (a file or a folder) from a repository of team for good. A
// path main still holds is refused unless options.tip. Its reasons go to
// t.why.
obliterate :: proc(t:^remote.Machine,repo:vcs.Repo_Id,path:string,options:Obliterate_Options) -> (done:Obliterated,error:vcs.Error) {
    s:=t.store
    // Nothing goes to main for who may not remove what it took out.
    if role,_:=remote.machine_role(t,repo);role<.Admin {
        t.why="only an admin of the repository removes a file for good: ask one"
        return {},.Unauthorized
    }
    se:remote.Session
    remote.machine_connect(t,&se) or_return
    defer remote.session_close(&se)
    before:=len(remote.obliterated(s,repo))
    refs:=remote.machine_refs_sync(t,&se,repo) or_return
    main:=authority.refs_branch(&refs,vcs.BRANCH_DEFAULT)
    if main=={} {
        t.why="nobody pushed main yet: there is nothing to remove"
        return {},.Missing
    }
    span:=vcs.span_make()
    for b in refs.branches {vcs.span_history(s,&span,{b.target})}
    for h in refs.heads {vcs.span_history(s,&span,{h.target})}
    lower:=strings.to_lower(options.commit,context.temp_allocator)
    objects:=make([dynamic]store.Hash,context.temp_allocator)
    named:=0
    for r in span.commits {
        c:=vcs.commit_get(s,r,context.temp_allocator) or_return
        id:=c.id
        if options.commit!="" && !strings.has_prefix(hex(id[:]),lower) {continue}
        named+=1
        path_files(s,c.tree,path,&objects) or_return
    }
    if options.commit!="" && (named!=1 || len(lower)<COMMIT_TEXT_MIN) {
        t.why=fmt.tprintf("%q names no single commit of the repository: give at least %d digits of its id",options.commit,COMMIT_TEXT_MIN)
        return {},.Invalid_Argument
    }
    slice.sort_by(objects[:],proc(a,b:store.Hash) -> bool {
        a,b:=a,b
        return mem.compare(a[:],b[:])<0
    })
    gone:=slice.unique(objects[:])
    if len(gone)==0 {
        t.why=fmt.tprintf("%s is in no commit of the repository",path)
        return {},.Missing
    }
    tip:=make([dynamic]store.Hash,context.temp_allocator)
    c:=vcs.commit_get(s,main,context.temp_allocator) or_return
    path_files(s,c.tree,path,&tip) or_return
    if len(tip)>0 && !options.tip {
        t.why=fmt.tprintf("%s is still in main: --including-tip takes it out of main in a new commit first",path)
        return {},.Invalid_Argument
    }
    if len(tip)>0 {
        // A new commit on main with every file but those under path.
        files:=make([dynamic]vcs.File,context.temp_allocator)
        vcs.tree_files(s,c.tree,&files,context.temp_allocator) or_return
        kept:=0
        for f in files {
            if f.path==path || strings.has_prefix(f.path,path) && f.path[len(path)]=='/' {continue}
            files[kept]=f
            kept+=1
        }
        now:=time.now()._nsec
        next:=vcs.Commit{id=vcs.random_id(vcs.Commit_Id),author=t.identity.key,created=now,written=now,parents={main},description=fmt.tprintf("remove %s for good",path)}
        next.tree=vcs.tree_build(s,files[:kept]) or_return
        done.tip=vcs.commit_put(s,&next,&t.identity) or_return
        if e:=store.commit(s);e!=.None {return {},vcs.store_error(e)}
        m,e:=remote.publish(&se,s,repo,vcs.BRANCH_DEFAULT,main,done.tip,refs_targets(&refs))
        if e!=.None {return {},remote.machine_said(t,&se,e)}
        if m.held!=done.tip {
            t.why="someone pushed main meanwhile: run it again"
            return {},.Stale
        }
    }
    added,e:=remote.obliterate(&se,repo,gone)
    if e!=.None {return {},remote.machine_said(t,&se,e)}
    done.objects=added
    remote.machine_refs_sync(t,&se,repo)
    gone_reclaim(t,repo,before)
    return
}

// Appends the files path is in the tree root: the file, or every file under
// the folder; nothing when the tree holds no path.
@(private)
path_files :: proc(s:^store.Store,root:store.Hash,path:string,out:^[dynamic]store.Hash) -> vcs.Error {
    entry:=vcs.tree_entry(s,root,path) or_return
    if entry.address=={} {return .None}
    switch entry.kind {
    case .File,.Executable:
        if entry.address!=vcs.empty_address() {append(out,entry.address)}
    case .Folder:
        files:=make([dynamic]vcs.File,context.temp_allocator)
        vcs.tree_files(s,entry.address,&files,context.temp_allocator) or_return
        for f in files {
            if f.kind!=.Conflict && f.address!=vcs.empty_address() {append(out,f.address)}
        }
    case .Conflict:
    }
    return .None
}

// Gives the workspace of l the files removed for good from its repository,
// as its server said last: a checkout leaves them off the disk.
@(private)
gone_take :: proc(t:^remote.Machine,w:^vcs.Workspace,l:remote.Link) -> vcs.Error {
    return vcs.workspace_obliterated(w,remote.obliterated(t.store,l.repo))
}

// Takes off the machine's store at once the files its server removed for
// good from a repository of team since it said before of them, when any of
// them is here: those no other repository of the store reaches.
@(private)
gone_reclaim :: proc(t:^remote.Machine,repo:vcs.Repo_Id,before:int) {
    g:=remote.machine_tombstones(t,repo)
    if len(g.objects)<=before {return}
    here:=false
    for o in g.objects {here||=store.chunk_here(t.store,o)}
    if !here {return}
    live:=make([dynamic]store.Hash,context.temp_allocator)
    if vcs.store_live(t.store,&live,{g})!=.None {return}
    store.machine_sweep(t.store,live[:],reclaim=true,cache={}) // the caches are not a pull's to expire
}
