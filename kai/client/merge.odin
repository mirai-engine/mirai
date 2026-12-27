package client

import "core:fmt"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/remote"

// What a merge or a revert did, for whoever says it.
Taken :: struct {
    from,onto:string,    // what it took or took back, and the branch it did it on ("" for none), in the temp allocator
    revert:bool,
    already:bool,        // there was nothing to do
    forward:bool,        // the branch moved to it, with no commit of its own
    commit:vcs.Revision, // the commit it made or moved to; zero while it waits in the working copy
    conflicts:u32,       // files in conflict, which it waits for
    left:string,         // the commit that keeps what was not committed, "" when nothing
}

// Merges what name names, a branch or a commit, into the branch the workspace
// is on: with nothing of its own the branch moves forward to it, else a commit
// on both holds them merged. What was not committed is kept as a commit of the
// branch first. With files in conflict the merge is the working copy, for a
// commit to end.
merge :: proc(p:^Project,t:^remote.Machine,name:string,changed:^[dynamic]string,progress:^remote.Progress=nil,cancel:^bool=nil) -> (taken:Taken,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    target:vcs.Revision
    taken.from=strings.clone(strings.trim_suffix(name,REMOTE_SUFFIX),context.temp_allocator)
    if b:=vcs.view_branch(&r.view,name);b!=nil {
        target=vcs.branch_stands(r,b) or_return
        if target=={} {
            t.why=len(b.terms.adds)>1?fmt.tprintf("two workspaces moved %s apart: "+vcs.PROGRAM+" switch %s merges its sides first",name,name):fmt.tprintf("%s has no commit yet",name)
            return {},.Invalid_Argument
        }
    } else {
        target=revision_resolve(p,t,name) or_return
        if _,shared:=branch_shared(p,t,name);!shared {
            c:=vcs.commit_get(r.s,target,context.temp_allocator) or_return
            at:=branch_at(w,target)
            taken.from=at!=""?at:fmt.tprintf("commit %s",commit_text(c.id))
        }
    }
    taken.onto=strings.clone(branch_current(w),context.temp_allocator)
    working:=vcs.repo_working(r)
    vcs.graph_extend(&r.graph,r.s,{working,target}) or_return
    if vcs.graph_is_ancestor(&r.graph,target,working) {
        taken.already=true
        return
    }
    on:=take_onto(p,t,&taken) or_return
    parents:=make([dynamic]vcs.Revision,context.temp_allocator)
    if len(on)>0 && !vcs.graph_is_ancestor(&r.graph,on[0],target) {append(&parents,on[0])}
    append(&parents,target)
    taken.forward=len(parents)==1
    files_ensure(p,t,target,progress,cancel) or_return
    for base in merge_bases(r,parents[:]) {files_ensure(p,t,base,progress,cancel) or_return}
    text:=taken.onto!=""?fmt.tprintf("Merge %s into %s",taken.from,taken.onto):fmt.tprintf("Merge %s",taken.from)
    error=take(p,t,&taken,parents[:],taken.forward?"":text,{what=fmt.tprintf("merge %s",taken.from)},changed)
    return
}

// Takes back what the commit name names did, in a commit of its own on the
// branch the workspace is on; the later ones stay. What was not committed is
// kept as a commit first, and with files in conflict it waits in the working
// copy, as a merge does.
revert :: proc(p:^Project,t:^remote.Machine,name:string,changed:^[dynamic]string,progress:^remote.Progress=nil,cancel:^bool=nil) -> (taken:Taken,error:vcs.Error) {
    w:=&p.workspace
    r:=&w.repo
    snapshot_said(w,t) or_return
    target:=revision_resolve(p,t,name) or_return
    c:=vcs.commit_get(r.s,target,context.temp_allocator) or_return
    taken={revert=true,from=fmt.tprintf("commit %s",commit_text(c.id)),onto=strings.clone(branch_current(w),context.temp_allocator)}
    working:=vcs.repo_working(r)
    vcs.graph_extend(&r.graph,r.s,{working,target}) or_return
    why:=""
    switch {
    case target==working: why="these are the changes of the working copy: "+vcs.PROGRAM+" restore @- drops them"
    case !vcs.graph_is_ancestor(&r.graph,target,working): why=fmt.tprintf("%s is not in %s: there is nothing of it to take back here",taken.from,taken.onto!=""?taken.onto:"the working copy")
    case len(c.parents)>1: why=fmt.tprintf("%s is a merge: revert the commits it brought, which "+vcs.PROGRAM+" log lists, or take the files of the commit before it with "+vcs.PROGRAM+" restore",taken.from)
    }
    if why!="" {
        t.why=why
        return taken,.Invalid_Argument
    }
    on:=take_onto(p,t,&taken) or_return
    files_ensure(p,t,target,progress,cancel) or_return
    for parent in c.parents {files_ensure(p,t,parent,progress,cancel) or_return}
    before:=vcs.parents_tree(r,on) or_return
    if (vcs.tree_without(r,before,target) or_return)==before {
        taken.already,taken.left=true,""
        return
    }
    line:=c.description!=""?c.description:commit_text(c.id)
    error=take(p,t,&taken,on,fmt.tprintf("Revert: %s",line),{what=fmt.tprintf("revert %s",taken.from),without=target},changed)
    return
}

// Where the branch stands for a commit that takes something into it: at the
// working commit when that holds what was not committed, else at its parents.
// Refused while files are in conflict.
@(private="file")
take_onto :: proc(p:^Project,t:^remote.Machine,taken:^Taken) -> (on:[]vcs.Revision,error:vcs.Error) {
    w:=&p.workspace
    if len(w.state.conflicts)>0 {
        t.why="files are in conflict: "+vcs.PROGRAM+" resolve settles them, then "+vcs.PROGRAM+" commit"
        return nil,.Invalid_Argument
    }
    working:=vcs.repo_working(&w.repo)
    c:=vcs.commit_get(w.repo.s,working,context.temp_allocator) or_return
    if vcs.commit_empty(&w.repo,&c) or_return {return c.parents,.None}
    taken.left=commit_text(c.id)
    single:=make([]vcs.Revision,1,context.temp_allocator)
    single[0]=working
    return single,.None
}

@(private="file")
take :: proc(p:^Project,t:^remote.Machine,taken:^Taken,parents:[]vcs.Revision,description:string,from:vcs.Take,changed:^[dynamic]string) -> vcs.Error {
    w:=&p.workspace
    revision,e:=working_new(w,parents,description,changed,take=from)
    branch_said(w,t,e) or_return
    c:=vcs.commit_get(w.repo.s,revision,context.temp_allocator) or_return
    if c.description=="" {
        taken.commit=c.parents[0]
        return .None
    }
    totals:=vcs.tree_totals(w.repo.s,c.tree) or_return
    taken.conflicts=totals.conflicts
    return .None
}

// What a merge or a revert says it did, in the temp allocator.
taken_text :: proc(p:^Project,taken:Taken) -> string {
    s:=p.workspace.repo.s
    onto:=taken.onto!=""?taken.onto:"the working copy"
    if taken.already {return fmt.tprintf(taken.revert?"%s holds nothing more of %s.":"%s holds all of %s already.",onto,taken.from)}
    b:=strings.builder_make(context.temp_allocator)
    c,_:=vcs.commit_get(s,taken.commit,context.temp_allocator)
    switch {
    case taken.conflicts>0: fmt.sbprintf(&b,"%s %s %s %s: %d %s in conflict. "+vcs.PROGRAM+" resolve lists and settles what is, and "+vcs.PROGRAM+" commit ends the %s.",taken.revert?"Reverting":"Merging",taken.from,taken.revert?"in":"into",onto,taken.conflicts,taken.conflicts==1?"file is":"files are",taken.revert?"revert":"merge")
    case taken.revert: fmt.sbprintf(&b,"Reverted %s in %s, as commit %s.",taken.from,onto,commit_text(c.id))
    case taken.forward: fmt.sbprintf(&b,"%s moved forward to %s, at %s.",onto,taken.from,commit_text(c.id))
    case: fmt.sbprintf(&b,"Merged %s into %s, as commit %s.",taken.from,onto,commit_text(c.id))
    }
    if taken.left!="" {fmt.sbprintf(&b," What you had not committed is kept as commit %s.",taken.left)}
    return strings.to_string(b)
}
