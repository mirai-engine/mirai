package kai_assets

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// Removing a path from a repository of an org for good, an admin's: the
// files it held in history become tombstones of the repository's refs
// (authority.obliterate), which leave the server's disk at once and a
// member's store at its next pull, and which a checkout leaves off the disk.
// No change is rewritten and no bookmark goes back.

Obliterate_Options :: struct {
    change:string, // a prefix of a change id the refs reach: only the files path holds there; "": every version
    tip:bool,      // main still holds path: a new change on main takes it out first
}

Obliterated :: struct {
    objects:int,      // files removed now
    tip:vcs.Revision, // the change on main that took path out; zero: none was needed
}

// Removes path (a file or a folder) from a repository of org for good. A
// path main still holds is refused unless options.tip. Its reasons go to
// t.why.
obliterate :: proc(t:^remote.Team,org:vcs.Org_Id,repo:vcs.Repo_Id,path:string,options:Obliterate_Options) -> (done:Obliterated,error:vcs.Error) {
    s:=t.store
    // Nothing goes to main for who may not remove what it took out.
    if role,_:=remote.team_role(t,org,repo);role<.Admin {
        t.why="only an admin of the repository removes a file for good: ask one"
        return {},.Unauthorized
    }
    se:remote.Session
    remote.team_connect(t,org,&se) or_return
    defer remote.session_close(&se)
    before:=len(remote.obliterated(s,org,repo))
    refs:=remote.team_refs_sync(t,&se,org,repo) or_return
    main:=authority.refs_bookmark(&refs,vcs.BOOKMARK_DEFAULT)
    if main=={} {
        t.why="nobody published main yet: there is nothing to remove"
        return {},.Missing
    }
    span:=vcs.span_make()
    for b in refs.bookmarks {vcs.span_history(s,&span,{b.target})}
    for h in refs.heads {vcs.span_history(s,&span,{h.target})}
    lower:=strings.to_lower(options.change,context.temp_allocator)
    objects:=make([dynamic]store.Hash,context.temp_allocator)
    named:=0
    for r in span.changes {
        c:=vcs.change_get(s,r,context.temp_allocator) or_return
        id:=c.id
        if options.change!="" && !strings.has_prefix(hex(id[:]),lower) {continue}
        named+=1
        path_files(s,c.tree,path,&objects) or_return
    }
    if options.change!="" && (named!=1 || len(lower)<CHANGE_TEXT_MIN) {
        t.why=fmt.tprintf("%q names no single change of the repository: give at least %d digits of its id",options.change,CHANGE_TEXT_MIN)
        return {},.Invalid_Argument
    }
    slice.sort_by(objects[:],proc(a,b:store.Hash) -> bool {
        a,b:=a,b
        return mem.compare(a[:],b[:])<0
    })
    gone:=slice.unique(objects[:])
    if len(gone)==0 {
        t.why=fmt.tprintf("%s is in no change of the repository",path)
        return {},.Missing
    }
    tip:=make([dynamic]store.Hash,context.temp_allocator)
    c:=vcs.change_get(s,main,context.temp_allocator) or_return
    path_files(s,c.tree,path,&tip) or_return
    if len(tip)>0 && !options.tip {
        t.why=fmt.tprintf("%s is still in main: --including-tip takes it out of main in a new change first",path)
        return {},.Invalid_Argument
    }
    if len(tip)>0 {
        // A new change on main with every file but those under path.
        files:=make([dynamic]vcs.File,context.temp_allocator)
        vcs.tree_files(s,c.tree,&files,context.temp_allocator) or_return
        kept:=0
        for f in files {
            if f.path==path || strings.has_prefix(f.path,path) && f.path[len(path)]=='/' {continue}
            files[kept]=f
            kept+=1
        }
        now:=time.now()._nsec
        next:=vcs.Change{id=vcs.random_id(vcs.Change_Id),author=t.identity.key,created=now,written=now,parents={main},description=fmt.tprintf("remove %s for good",path)}
        next.tree=vcs.tree_build(s,files[:kept]) or_return
        done.tip=vcs.change_put(s,&next,&t.identity) or_return
        if e:=store.commit(s);e!=.None {return {},vcs.store_error(e)}
        known:=make([dynamic]vcs.Revision,context.temp_allocator)
        for b in refs.bookmarks {append(&known,b.target)}
        for h in refs.heads {append(&known,h.target)}
        remote.push(&se,s,org,repo,done.tip,known[:]) or_return
        m,e:=remote.bookmark_move(&se,org,repo,vcs.BOOKMARK_DEFAULT,main,done.tip)
        if e!=.None {return {},remote.team_said(t,&se,e)}
        if m.held!=done.tip {
            t.why="someone published main meanwhile: run it again"
            return {},.Stale
        }
    }
    added,e:=remote.obliterate(&se,org,repo,gone)
    if e!=.None {return {},remote.team_said(t,&se,e)}
    done.objects=added
    remote.team_refs_sync(t,&se,org,repo)
    gone_reclaim(t,org,repo,before)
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
    case .Conflict,.Mount:
    }
    return .None
}

// Gives the workspace of l the files removed for good from its repository,
// as its server said last: a checkout leaves them off the disk.
@(private)
gone_take :: proc(t:^remote.Team,w:^vcs.Workspace,l:remote.Link) -> vcs.Error {
    return vcs.workspace_obliterated(w,remote.obliterated(t.store,l.org,l.repo))
}

// Takes off the machine's store at once the files its server removed for
// good from a repository of org since it said before of them, when any of
// them is here: those no other repository of the store reaches.
@(private)
gone_reclaim :: proc(t:^remote.Team,org:vcs.Org_Id,repo:vcs.Repo_Id,before:int) {
    g:=remote.team_tombstones(t,org,repo)
    if len(g.objects)<=before {return}
    here:=false
    for o in g.objects {here||=store.chunk_here(t.store,o)}
    if !here {return}
    live:=make([dynamic]store.Hash,context.temp_allocator)
    if vcs.store_live(t.store,&live,{g})!=.None {return}
    asset.store_sweep(t.store,live[:],reclaim=true)
}
