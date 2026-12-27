package client

import "core:fmt"
import "core:os"
import "core:slice"
import "core:sync"
import "core:time"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:store"

// The base belongs to this workspace. Reading refs (even on another
// workspace of this machine) must never advance it. A machine ref keeps
// the commit and its files live without adding a head to any public view.
@(private)
private_record :: proc(s:^store.Store,name:string,revision:vcs.Revision,rules:string,pending:[]vcs.Materialized=nil) -> vcs.Error {
    doc:=vcs.writer_make(context.temp_allocator)
    vcs.write_value(&doc,u32le(len(rules)))
    vcs.write_string(&doc,rules)
    for f in pending {
        vcs.write_sized(&doc,f.path)
        vcs.write_value(&doc,f.written)
    }
    if doc.failed {return .Out_Of_Memory}
    return vcs.told_set(s,name,{revision},doc.data[:],namespace=vcs.MACHINE_NAMESPACE)
}

@(private)
private_base :: proc(s:^store.Store,name:string) -> (revision:vcs.Revision,rules:string,pending:map[string]store.Hash,error:vcs.Error) {
    held,doc,e:=vcs.told_get(s,name,namespace=vcs.MACHINE_NAMESPACE)
    if e==.Missing {return}
    if e!=.None {return {},"",nil,e}
    if len(held)!=1 {return {},"",nil,.Corrupt}
    revision=held[0]
    r:=vcs.Reader{data=doc}
    size:=vcs.read_value(&r,u32le)
    rules=string(vcs.read_bytes(&r,int(size)))
    pending=make(map[string]store.Hash,context.temp_allocator)
    for !r.short && r.at<len(doc) {
        path:=vcs.read_sized(&r)
        pending[path]=vcs.read_value(&r,store.Hash)
    }
    if r.short {return {},"",nil,.Corrupt}
    return
}

// The base includes only files the previous sync actually materialized.
// A new rule can thus bring a file that was already in the remote overlay.
@(private)
private_selected :: proc(s:^store.Store,tree:store.Hash,rules:^vcs.Private_Rules,previous:^vcs.Private_Rules=nil) -> (selected_tree:store.Hash,error:vcs.Error) {
    files:=make([dynamic]vcs.File,context.temp_allocator)
    vcs.tree_files(s,tree,&files,context.temp_allocator) or_return
    _,selected:=vcs.private_split_files(rules,files[:]) or_return
    if previous!=nil {_,selected=vcs.private_split_files(previous,selected) or_return}
    if len(selected)==len(files) {return tree,.None}
    slice.sort_by(selected,proc(a,b:vcs.File) -> bool {return a.path<b.path})
    return vcs.tree_build(s,selected)
}

// Preserve files a different branch added under rules this workspace
// never selected. Removing a rule that we did sync still retires its paths.
@(private)
private_preserve :: proc(s:^store.Store,theirs,merged:store.Hash,rules,previous:^vcs.Private_Rules) -> (result:store.Hash,error:vcs.Error) {
    a:=context.temp_allocator
    remote_files:=make([dynamic]vcs.File,a)
    vcs.tree_files(s,theirs,&remote_files,a) or_return
    kept:=make([dynamic]vcs.File,a)
    for f in remote_files {
        if !vcs.private_match(rules,f.path) && !vcs.private_match(previous,f.path) {
            if _,e:=append(&kept,f);e!=nil {return {},.Out_Of_Memory}
        }
    }
    if len(kept)==0 {return merged,.None}
    vcs.tree_files(s,merged,&kept,a) or_return
    slice.sort_by(kept[:],proc(a,b:vcs.File) -> bool {return a.path<b.path})
    return vcs.tree_build(s,kept[:])
}

@(private)
private_sync :: proc(w:^vcs.Workspace,t:^remote.Machine,se:^remote.Session,repo:vcs.Repo_Id,
                     tip:vcs.Revision,publish:bool,changed:^[dynamic]string) -> (updated:bool,conflicts:u32,error:vcs.Error) {
    rules,ok:=vcs.private_load(w.root)
    if !ok {return false,0,rules.error}
    if len(rules.rules)==0 && (tip=={} || !os.exists(path_join(w.root,vcs.PRIVATE_FILE))) {return}
    s:=w.repo.s
    id,rid:=w.state.id,repo
    name:=fmt.tprintf("private-%s-%s",hex(id[:]),hex(rid[:]))
    base,prior,pending:=private_base(s,name) or_return
    if !publish && base==tip && prior==rules.source && len(pending)==0 {return}
    head:=tip
    for _ in 0..<4 {
        if head!={} && head!=base {
            if fe:=remote.private_fetch(se,s,repo,head,base);fe!=.None {return updated,0,remote.machine_said(t,se,fe)}
        }
        empty:=vcs.tree_empty(s) or_return
        ancestor,theirs:=empty,empty
        if base!={} {ancestor=(vcs.commit_get(s,base,context.temp_allocator) or_return).tree}
        if head!={} {theirs=(vcs.commit_get(s,head,context.temp_allocator) or_return).tree}
        files:=vcs.workspace_private_files(w,&rules,true) or_return
        if path:=vcs.private_unresolved(s,files,pending) or_return;path!="" {
            t.why=fmt.tprintf("edit %s to resolve its private conflict before syncing again",path)
            if !publish {return updated,1,.None}
            return updated,1,.Invalid_Argument
        }
        ours:=vcs.tree_build(s,files) or_return
        merged:=ours
        unresolved:[dynamic]vcs.Materialized
        previous:=vcs.private_parse(prior)
        if previous.error!=.None {return updated,0,previous.error}
        if head!={} && (head!=base || prior!=rules.source || len(pending)>0) {
            ancestor=private_selected(s,ancestor,&rules,&previous) or_return
            incoming:=private_selected(s,theirs,&rules) or_return
            merged=vcs.tree_merge3(&w.repo.merger,ancestor,ours,incoming) or_return
            unresolved=vcs.workspace_private_apply(w,&rules,ours,merged,changed) or_return
            conflicts=u32(len(unresolved))
            updated||=merged!=ours
            // The next merge starts from what came, even if our edits remain
            // unpublished or the user still has to resolve text markers.
            private_record(s,name,head,rules.source,unresolved[:]) or_return
            base,prior,pending=head,rules.source,nil
        }
        if conflicts>0 {
            t.why=fmt.tprintf("private files conflict (%s): edit the files and push again",unresolved[0].path)
            if publish {return updated,conflicts,.Invalid_Argument}
            return
        }
        if !publish || merged==theirs {return}
        merged=private_preserve(s,theirs,merged,&rules,&previous) or_return
        if merged==theirs {return}
        now:=time.now()._nsec
        c:=vcs.Commit{id=vcs.random_id(vcs.Commit_Id),tree=merged,author=w.repo.identity.key,created=now,written=now}
        if head!={} {c.parents={head}}
        next:=vcs.commit_put(s,&c,&w.repo.identity) or_return
        moved,me:=remote.private_publish(se,s,repo,head,next)
        if me!=.None {return updated,0,remote.machine_said(t,se,me)}
        if moved.held==next {
            private_record(s,name,next,rules.source) or_return
            remote.machine_refs_sync(t,se,repo)
            return true,0,.None
        }
        head=moved.held
    }
    t.why="private files changed during the push: pull and retry"
    return updated,0,.Busy
}

@(private)
private_pull :: proc(p:^Project,t:^remote.Machine,se:^remote.Session,repo:vcs.Repo_Id,tip:vcs.Revision,changed:^[dynamic]string,pulled:^Pulled) -> vcs.Error {
    if tip!={} {
        updated,conflicts:=private_sync(&p.workspace,t,se,repo,tip,false,changed) or_return
        pulled.conflicts+=conflicts
        pulled.up_to_date&&=!updated && conflicts==0
    }
    pulled.chunks,pulled.bytes=sync.atomic_load(&se.progress.chunks),sync.atomic_load(&se.progress.bytes)
    return .None
}
