package editor

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:project"
import "mirai:store"

// A ref is unique to its signed change. A delayed answer cannot remove a newer draft.
Live_Draft :: struct {
    parent,revision:vcs.Revision,
}

@(private)
live_ref :: proc(revision:vcs.Revision) -> string {
    revision:=revision
    hex:[64]u8
    return fmt.tprintf("live/%s",vcs.hex_text(revision[:],hex[:]))
}

// Change only the selected leaves. Unchanged files (including absent assets)
// keep their addresses. This never snapshots or moves the writer's workspace.
@(private)
live_draft_make :: proc(w:^Live_Work) -> string {
    s,a:=w.storage,context.temp_allocator
    if len(w.changes)==0 || len(w.changes)>LIVE_CHANGES {
        return fmt.tprintf("a proposal holds 1 to %d files",LIVE_CHANGES)
    }
    parent,e:=vcs.commit_get(s,w.revision,a)
    if e!=.None {return "The base revision is unavailable"}
    // Rebase a sparse pair of trees. The assets subtree never has to be read.
    old,edited:[LIVE_CHANGES]vcs.File
    n:=0
    total:=0
    for c,i in w.changes {
        if !live_code_path(c.path,w.assets) {return "Invalid proposal source path"}
        for other in w.changes[:i] {
            if strings.equal_fold(c.path,other.path) {return fmt.tprintf("%s is twice in the proposal",c.path)}
        }
        if len(c.data)>LIVE_PROPOSAL_BYTES-total {return "The proposal is too large"}
        total+=len(c.data)
        entry,read:=vcs.tree_entry(s,parent.tree,c.path)
        if read!=.None || entry.kind!=.File {return "Cannot read the base source"}
        if entry.address!={} {
            old[n]={path=c.path,kind=.File,address=entry.address,size=entry.size}
            n+=1
        }
        if w.folder=="" {
            before,why:=live_original(s,entry.address)
            if why!="" || c.before!=before {return "The file does not match the base revision"}
        }
        address,put:=store.put(s,c.data)
        if put!=.None {return "Cannot store the proposed source"}
        if address==entry.address {return fmt.tprintf("%s is unchanged",c.path)}
        edited[i]={path=c.path,kind=.File,address=address,size=u64(len(c.data))}
    }
    less :: proc(a,b:vcs.File) -> bool {return a.path<b.path}
    slice.sort_by(old[:n],less)
    slice.sort_by(edited[:len(w.changes)],less)
    base,be:=vcs.tree_build(s,old[:n])
    next,ne:=vcs.tree_build(s,edited[:len(w.changes)])
    if be!=.None || ne!=.None {return "Cannot build the proposed tree"}
    merger:=vcs.Merger{s=s}
    tree,built:=vcs.tree_rebase(&merger,next,base,parent.tree)
    if built!=.None {return "Cannot combine the proposed sources"}
    if totals,e:=vcs.tree_totals(s,tree);e!=.None || totals.conflicts!=0 {
        return "The proposed tree has conflicts"
    }
    machine:remote.Machine
    if remote.machine_open(&machine,s)!=.None {return "Cannot read the writer's Kai identity"}
    defer remote.machine_close(&machine)
    commit:=vcs.Commit{id=vcs.random_id(vcs.Commit_Id),parents={w.revision},
                       tree=tree,author=machine.identity.key}
    rev,signed:=vcs.commit_put(s,&commit,&machine.identity)
    if signed!=.None || store.commit(s)!=.None {return "Cannot record the signed proposal"}
    if w.server_key!={} {
        se:remote.Session
        if !live_work_server(w,&machine) {return "The Kai server changed. Rejoin the session."}
        if remote.machine_connect(&machine,&se,&w.stop)!=.None {return "Cannot reach the Kai server"}
        defer remote.session_close(&se)
        err:=remote.push(&se,s,w.repo,rev,{w.revision})
        if err==.None {err=remote.ephemeral_set(&se,w.repo,live_ref(rev),rev,3600)}
        if err!=.None {return fmt.tprintf("Cannot share the proposal (%v)",err)}
    }
    w.draft={w.revision,rev}
    return ""
}

@(private)
live_code_path :: proc(path,assets:string) -> bool {
    if len(path)>LIVE_PATH_BYTES || !live_stage_path_valid(path) || !live_task_path(path) {return false}
    return assets=="" || len(path)<=len(assets) || path[len(assets)]!='/' ||
        !strings.equal_fold(path[:len(assets)],assets)
}

// Only the graph travels until every changed path and claimed size has passed.
@(private)
live_draft_read :: proc(w:^Live_Work) -> string {
    d,s,a:=w.draft,w.storage,context.temp_allocator
    parent,e:=vcs.commit_get(s,d.parent,a)
    if e!=.None {return "Unknown base revision"}
    se:remote.Session
    defer remote.session_close(&se)
    if w.server_key!={} {
        machine:remote.Machine
        if remote.machine_open(&machine,s)!=.None {return "Cannot open Kai"}
        defer remote.machine_close(&machine)
        if !live_work_server(w,&machine) {return "The Kai server changed. Rejoin the session."}
        if remote.machine_connect(&machine,&se,&w.stop)!=.None {return "Cannot reach Kai"}
        ref,err:=remote.ephemeral_get(&se,w.repo,live_ref(d.revision))
        if err!=.None || ref.revision!=d.revision || ref.author!=w.author {return "Invalid Kai draft"}
        if remote.pull_graph(&se,s,w.repo,d.revision,{d.parent})!=.None {
            return "Cannot fetch the proposed change"
        }
    }
    raw,get:=vcs.object_get(s,d.revision,.Commit,a)
    if get!=.None || !vcs.commit_verify(raw) {return "Invalid proposal signature"}
    commit,read:=vcs.commit_decode(raw,a)
    if read!=.None || commit.author!=w.author || len(commit.parents)!=1 ||
       commit.parents[0]!=d.parent || len(commit.attachments)!=0 || len(commit.coauthors)!=0 {
        return "The change does not match its writer or base"
    }
    diffs:=make([dynamic]vcs.Diff,a)
    if vcs.tree_diff(s,parent.tree,commit.tree,&diffs,a)!=.None ||
       len(diffs)==0 || len(diffs)>LIVE_CHANGES {return "Invalid proposal diff"}
    objects:=[LIVE_CHANGES]store.Hash{}
    total,original:=u64(0),u64(0)
    for diff,i in diffs {
        if !live_code_path(diff.path,w.assets) || diff.after.kind!=.File || diff.after.address=={} ||
           diff.before.address!={} && diff.before.kind!=.File || diff.after.address==diff.before.address {
            return "Only regular Odin source additions and edits are allowed"
        }
        for other in diffs[:i] {
            if strings.equal_fold(diff.path,other.path) {return "Duplicate proposal source"}
        }
        if diff.after.size>LIVE_PROPOSAL_BYTES-total || diff.before.size>LIVE_PROPOSAL_BYTES-original {
            return "The proposal is too large"
        }
        original+=diff.before.size
        total+=diff.after.size
        objects[i]=diff.after.address
    }
    if w.server_key!={} && remote.fetch_objects(&se,s,w.repo,objects[:len(diffs)],d.revision)!=.None {
        return "Cannot fetch the proposed files"
    }
    if reserve(&w.changes,len(diffs))!=nil {return "Out of memory"}
    for diff in diffs {
        before,why:=live_original(s,diff.before.address)
        if why!="" {return why}
        data,err:=vcs.file_bytes(s,diff.after.address,context.allocator,i64(diff.after.size))
        if err!=.None || u64(len(data))!=diff.after.size {
            delete(data)
            return "Invalid proposed source"
        }
        path,alloc:=strings.clone(diff.path)
        if alloc!=nil {delete(data);return "Out of memory"}
        append(&w.changes,Live_Change{path=path,before=before,ancestor=diff.before.address,data=data})
    }
    return ""
}

// IDE writers explicitly name the files to send, so unrelated edits stay private.
@(private)
live_workspace_read :: proc(w:^Live_Work) -> string {
    a:=context.temp_allocator
    if info,e:=os.lstat(w.folder,a);e!=nil || info.type!=.Directory {return "Invalid workspace"}
    total:=0
    for &f in w.changes {
        if !live_code_path(f.path,w.assets) {return "Invalid proposal source path"}
        if here,why:=live_target(w.folder,f.path);!here || why!="" {return "Expected a regular source file"}
        full:=project.path(w.folder,f.path,allocator=a)
        info,e:=os.lstat(full,a)
        if e!=nil || info.size<0 || info.size>i64(LIVE_PROPOSAL_BYTES-total) {return "Source too large"}
        data,re:=os.read_entire_file(full,context.allocator)
        f.data=data
        if re!=nil || len(data)!=int(info.size) {return "Cannot read the proposed source"}
        total+=len(data)
    }
    return live_draft_make(w)
}

// The server allows the writer (and admins) to delete a ref. A disconnected
// writer or an unavailable server leaves it to the one-hour expiry.
@(private)
live_draft_drop :: proc(s:^Session,st:^Collab_State,revision:vcs.Revision) {
    if revision=={} || st.server_key=={} {return}
    live_drafts_poll(&st.live)
    for &slot in st.live.dropping {
        if slot!=nil {continue}
        w:=new(Live_Work,runtime.heap_allocator())
        if w==nil {return}
        w.storage,w.server_key,w.repo,w.draft.revision=&s.store,st.server_key,st.repo,revision
        if live_work_start(w,.Drop) {slot=w} else {live_work_destroy(w)}
        return
    }
}

@(private)
live_drafts_poll :: proc(l:^Live_Proposals) {
    for &w in l.dropping {
        if w!=nil && live_work_poll(w) {live_work_destroy(w);w=nil}
    }
}

@(private)
live_original :: proc(s:^store.Store,address:store.Hash) -> (store.Hash,string) {
    if address=={} {return {},""}
    bytes,e:=vcs.file_bytes(s,address,context.allocator,LIVE_PROPOSAL_BYTES)
    defer delete(bytes)
    if e!=.None {return {},"Cannot read the base source"}
    return store.address_of_bytes(bytes),""
}
