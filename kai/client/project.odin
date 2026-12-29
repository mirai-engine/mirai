package client

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"
import "kai:store"
import vcs "kai:kai"
import "kai:kai/authority"
import "kai:kai/remote"

// When ns was, in region's time (nil: UTC): YYYY-MM-DD HH:MM.
when_text :: proc(ns:i64,region:^datetime.TZ_Region,allocator:=context.temp_allocator) -> string {
    moment,_:=time.time_to_datetime(time.unix(0,ns))
    if region!=nil {
        if local,ok:=timezone.datetime_to_tz(moment,region);ok {moment=local}
    }
    return fmt.aprintf("%04d-%02d-%02d %02d:%02d",moment.year,moment.month,moment.day,moment.hour,moment.minute,allocator=allocator)
}

// A project under Kai: its workspace at the project's root over the store of
// the machine, signed by the identity of this machine, with what its host adds.
// The editor and `kai` go through these procedures alike.

COMMIT_TEXT :: 12               // hex digits a commit id is shown with
COMMIT_TEXT_MIN :: 4            // the fewest digits a commit is named by

// It must not move once opened.
Project :: struct {
    workspace:vcs.Workspace,
    host:Host,
    state:rawptr, // what host.open made, which host.close frees
}

// What a commit in a log shows.
Log_Row :: struct {
    revision:vcs.Revision,
    commit:vcs.Commit,
    working:bool,     // this workspace's working copy
    conflicts:u32,    // files in conflict in its tree
    branches:[]string,
    author:string,    // person@device as the project's team names who wrote it, else the start of its key
    parents:[]vcs.Revision, // among the rows of the log: a commit it leaves out stands for its parent
    path:string,      // of a log of one file: where it was in this commit
}

// A file a commit touched, as a status, a diff and the Kai tab list it.
Changed :: struct {
    path:string,
    mark:u8,     // A added, D removed, M changed, C in conflict, R moved
    from:string, // of a moved file: where it was
}

// Whether root holds a workspace.
project_exists :: proc(root:string) -> bool {
    return os.exists(path_join(root,vcs.STATE_FOLDER+"/workspace"))
}

// Makes the folder of a project a workspace of a new repository whose first
// commit holds its files, with the list of what it does not version
// (ignore_default) when it has none.
project_create :: proc(p:^Project,root:string,s:^store.Store,host:=Host{},allocator:=context.allocator) -> vcs.Error {
    ignore_default(root,host) or_return
    return project_start(p,root,s,host,allocator)
}

// The same with no list written: of a folder whose files a pull brings.
@(private)
project_start :: proc(p:^Project,root:string,s:^store.Store,host:Host,allocator:=context.allocator) -> vcs.Error {
    identity:=identity_load(s) or_return
    options:=host_open(p,root,host,allocator) or_return
    if e:=vcs.workspace_create(&p.workspace,root,s,identity,options,allocator=allocator);e!=.None {
        project_close(p)
        return e
    }
    return .None
}

// Opens the workspace at the root of a project: Missing when there is none.
project_open :: proc(p:^Project,root:string,s:^store.Store,host:=Host{},allocator:=context.allocator) -> vcs.Error {
    if !project_exists(root) {return .Missing}
    identity:=identity_load(s) or_return
    options:=host_open(p,root,host,allocator) or_return
    if e:=vcs.workspace_open(&p.workspace,root,s,identity,options,allocator);e!=.None {
        project_close(p)
        return e
    }
    return .None
}

// Takes from root the workspace state another store left there, so a new
// history starts in this one (project_create): false when it could not go.
project_forget :: proc(root:string) -> bool {return vcs.state_remove(root)}

// location as the file system has it, in the temp allocator: absolute, with
// the links and .. on its way resolved, also when its last folders are not
// there yet.
folder_real :: proc(location:string) -> string {
    whole:=path_absolute(location)
    at:=whole
    for {
        if real,ok:=path_real(at);ok {
            real,_=strings.replace_all(real,"\\","/",context.temp_allocator)
            rest:=strings.trim_left(whole[len(at):],"/")
            return rest==""?real:strings.concatenate({strings.trim_right(real,"/"),"/",rest},context.temp_allocator)
        }
        up:=os.dir(at)
        if up==at || up=="" || up=="." {return whole}
        at=up
    }
}

// The nearest folder over root that is a workspace, "" when none is.
workspace_over :: proc(root:string) -> string {
    at:=folder_real(root)
    for {
        up:=os.dir(at)
        if up==at || up=="" || up=="." {return ""}
        if project_exists(up) {return up}
        at=up
    }
}

// Why the workspace at root does not open, as the CLI and the editor say it.
open_why :: proc(root:string,e:vcs.Error,host:=Host{}) -> string {
    #partial switch e {
    case .Missing: return fmt.tprintf("%s does not use Kai yet: kai init%s makes it a workspace",root,host.hints.init)
    case .Locked: return fmt.tprintf("another process holds the workspace at %s: an editor or a command that has it open; do it from there, or close it",root)
    case .Other_Store: return fmt.tprintf("the workspace at %s belongs to another store: give that store with --store, or start a new history here with kai init --reset",root)
    }
    return vcs.error_text(e)
}

project_close :: proc(p:^Project) {
    if p.workspace.repo.s!=nil || p.workspace.root!="" {vcs.workspace_close(&p.workspace)}
    if p.host.close!=nil && p.state!=nil {p.host.close(p.state)}
    p^={}
}

// Snapshots the working copy: every snapshot of Kai's operations goes through it.
snapshot :: proc(w:^vcs.Workspace) -> (report:vcs.Snapshot_Report,error:vcs.Error) {
    return vcs.workspace_snapshot(w)
}

// The snapshot of a call that says through t why it failed.
@(private)
snapshot_said :: proc(w:^vcs.Workspace,t:^remote.Machine) -> vcs.Error {
    _,e:=snapshot(w)
    if e!=.None {t.why=vcs.workspace_why(w,e)}
    return e
}

// Snapshots the working copy and records coauthors and attachments in it
// (an editor's agent turns): those it does not name yet join it, the author
// excepted, up to the bounds of a commit.
snapshot_authored :: proc(w:^vcs.Workspace,coauthors:[]vcs.Key,attachments:[]vcs.Attachment) -> (report:vcs.Snapshot_Report,error:vcs.Error) {
    report=snapshot(w) or_return
    if len(coauthors)==0 && len(attachments)==0 {return}
    r:=&w.repo
    c:=vcs.commit_get(r.s,report.revision,context.temp_allocator) or_return
    keys:=make([dynamic]vcs.Key,context.temp_allocator)
    list:=make([dynamic]vcs.Attachment,context.temp_allocator)
    if _,e:=append(&keys,..c.coauthors);e!=nil {return report,.Out_Of_Memory}
    if _,e:=append(&list,..c.attachments);e!=nil {return report,.Out_Of_Memory}
    for k in coauthors {
        if k==r.identity.key || k==c.author || k==({}) || slice.contains(keys[:],k) || len(keys)==vcs.COAUTHORS_MAX {continue}
        if _,e:=append(&keys,k);e!=nil {return report,.Out_Of_Memory}
    }
    for a in attachments {
        if _,e:=vcs.attachment_add(&list,a);e==.Out_Of_Memory {return report,e}
    }
    if len(keys)==len(c.coauthors) && len(list)==len(c.attachments) {return}
    vcs.repo_enter_on(r,&report.revision) or_return
    defer vcs.repo_leave(r)
    c=vcs.commit_get(r.s,report.revision,context.temp_allocator) or_return
    tx:=vcs.tx_begin(r) or_return
    c.coauthors,c.attachments=keys[:],list[:]
    vcs.commit_sign_as(&c,&r.identity) or_return
    rewritten:=vcs.commit_put(r.s,&c,&r.identity) or_return
    vcs.tx_rewrite(&tx,report.revision,rewritten) or_return
    vcs.tx_commit(&tx,.Snapshot,"record authors") or_return
    report.revision=rewritten
    return
}

// What the project at root is on, as a list of projects shows it: its
// branch, else the id of its working commit; "" when it is no workspace of
// a repository of s.
working_text :: proc(s:^store.Store,root:string,allocator:=context.temp_allocator) -> string {
    if s==nil || s.root=="" {return ""}
    commit,branch,ok:=vcs.workspace_working_of(s,root)
    if !ok {return ""}
    if branch!="" {return strings.clone(branch,allocator)}
    return commit_text(commit,allocator)
}

// A commit id as it is shown: its first COMMIT_TEXT hex digits.
commit_text :: proc(id:vcs.Commit_Id,allocator:=context.temp_allocator) -> string {
    id:=id
    return hex(id[:COMMIT_TEXT/2],allocator)
}

hex :: proc(bytes:[]u8,allocator:=context.temp_allocator) -> string {
    digits:="0123456789abcdef"
    out:=make([]u8,2*len(bytes),allocator)
    for b,k in bytes {
        out[2*k]=digits[b>>4]
        out[2*k+1]=digits[b&15]
    }
    return string(out)
}

// The visible commits, newest first (children before parents): at most limit,
// every one with limit<=0.
visible :: proc(w:^vcs.Workspace,limit:=0,allocator:=context.temp_allocator,extra:[]vcs.Revision=nil) -> (revisions:[dynamic]vcs.Revision,error:vcs.Error) {
    r:=&w.repo
    vcs.graph_extend(&r.graph,r.s,r.view.heads[:]) or_return
    if len(extra)>0 {vcs.graph_extend(&r.graph,r.s,extra) or_return}
    seen:=make(map[u32]struct{},allocator=context.temp_allocator)
    stack:=make([dynamic]u32,context.temp_allocator)
    for heads in ([2][]vcs.Revision{r.view.heads[:],extra}) {
        for h in heads {
            if index,found:=r.graph.lookup[h];found {append(&stack,index)}
        }
    }
    for len(stack)>0 {
        index:=pop(&stack)
        if index in seen {continue}
        seen[index]={}
        for p in vcs.graph_parents(&r.graph,index) {append(&stack,p)}
    }
    order:=make([dynamic]u32,0,len(seen),context.temp_allocator)
    for index in seen {append(&order,index)}
    slice.sort_by(order[:],proc(a,b:u32) -> bool {return a>b})
    revisions=make([dynamic]vcs.Revision,allocator)
    for index in order {
        if limit>0 && len(revisions)==limit {break}
        if _,e:=append(&revisions,r.graph.revisions[index]);e!=nil {return revisions,.Out_Of_Memory}
    }
    return
}

// The commit text names: @ the working copy, @- its first parent, where a
// branch stands, or a prefix of at least COMMIT_TEXT_MIN hex digits of a commit id
// or a revision among the visible commits. Invalid_Argument when it names
// none or several.
revision_find :: proc(w:^vcs.Workspace,text:string,extra:[]vcs.Revision=nil) -> (revision:vcs.Revision,error:vcs.Error) {
    r:=&w.repo
    working:=vcs.repo_working(r)
    switch text {
    case "@": return working,working=={} ? .Stale : .None
    case "@-":
        c:=vcs.commit_get(r.s,working,context.temp_allocator) or_return
        if len(c.parents)==0 {return {},.Invalid_Argument}
        return c.parents[0],.None
    }
    if b:=vcs.view_branch(&r.view,text);b!=nil {
        revision=vcs.branch_stands(r,b) or_return
        return revision,revision=={}?.Invalid_Argument:.None
    }
    lower:=strings.to_lower(text,context.temp_allocator)
    if len(lower)<COMMIT_TEXT_MIN {return {},.Invalid_Argument}
    list:=visible(w,extra=extra) or_return
    found:=0
    for v in list {
        index:=r.graph.lookup[v]
        id:=r.graph.commit_id[index]
        address:=v
        if strings.has_prefix(hex(id[:]),lower) || strings.has_prefix(hex(address[:]),lower) {
            revision=v
            found+=1
        }
    }
    if found!=1 {return {},.Invalid_Argument}
    return revision,.None
}

// Cached authors and devices for the linked repository.
@(private)
project_directory :: proc(t:^remote.Machine,repo:vcs.Repo_Id) -> (o:remote.Directory,listed:bool) {
    if t==nil {return}
    l:=remote.machine_link_of(t,repo) or_return
    return repo_directory(t,l.repo),true
}

// Who wrote a commit, in the temp allocator: person@device as the team o (nil:
// none) or this machine names the device, else the start of its key.
@(private)
author_text :: proc(t:^remote.Machine,o:^remote.Directory,author:vcs.Key) -> string {
    if o!=nil {return member_text(o,author)}
    if t!=nil && author==t.identity.key && t.name!="" {return fmt.tprintf("%s@%s",t.name,t.device)}
    key:=author
    return hex(key[:4])
}

// The visible commits, newest first, as a log shows them; their strings in
// allocator. A commit that holds nothing (no file of its own, no description,
// no branch, one parent at most) and is not this workspace's working copy
// is left out: its children are on its parent. t, when given, names authors.
// path: only the commits that touched that file, under whatever name it had, or
// what is under that folder; a merge that took it from one side touched nothing.
log :: proc(w:^vcs.Workspace,t:^remote.Machine,limit:int,out:^[dynamic]Log_Row,allocator:=context.temp_allocator,path:="",extra:[]vcs.Revision=nil) -> vcs.Error {
    r:=&w.repo
    list:=visible(w,extra=extra) or_return
    working:=vcs.repo_working(r)
    if len(extra)>0 {
        for v,i in list {
            if v!=working {continue}
            copy(list[1:i+1],list[:i])
            list[0]=working
            break
        }
    }
    o,listed:=project_directory(t,r.id)
    marks:=make([dynamic]Branch_View,context.temp_allocator)
    branches(w,&marks,allocator) or_return
    through:=make(map[vcs.Revision]vcs.Revision,allocator=context.temp_allocator)
    first:=len(out)
    trail:=Trail{path=path}
    if path!="" && working!={} {
        c:=vcs.commit_get(r.s,working,context.temp_allocator) or_return
        if entry,e:=vcs.tree_entry(r.s,c.tree,path);e==.None && entry.kind!=.Folder {trail.id=entry.id}
    }
    for v in list {
        if limit>0 && len(out)-first==limit {break}
        row:=Log_Row{revision=v,working=v==working}
        row.commit=vcs.commit_get(r.s,v,allocator) or_return
        if path!="" {
            at:=trail_touched(r.s,&trail,&row.commit) or_return
            if at=="" {
                through[v]=len(row.commit.parents)>0?row.commit.parents[0]:{}
                continue
            }
            row.path=clone(at,allocator) or_return
        }
        names:=make([dynamic]string,allocator)
        for b in marks {
            if b.at==v || (b.sides>1 && slice.contains(vcs.view_branch(&r.view,b.name).terms.adds[:],v)) {append(&names,b.name)}
        }
        row.branches=names[:]
        c:=&row.commit
        if path=="" && !row.working && c.description=="" && len(names)==0 && len(c.parents)<=1 && !slice.contains(extra,v) {
            base:=vcs.parents_tree(r,c.parents) or_return
            if base==c.tree {
                through[v]=len(c.parents)==1?c.parents[0]:{}
                continue
            }
        }
        totals:=vcs.tree_totals(r.s,c.tree) or_return
        row.conflicts=totals.conflicts
        row.author=clone(author_text(t,listed?&o:nil,c.author),allocator) or_return
        parents:=make([dynamic]vcs.Revision,0,len(c.parents),allocator)
        for parent in c.parents {append(&parents,parent)}
        row.parents=parents[:]
        if _,e:=append(out,row);e!=nil {return .Out_Of_Memory}
    }
    for &row in out[first:] {
        kept:=0
        for parent in row.parents {
            at:=parent
            for {
                under,left:=through[at]
                if !left {break}
                at=under
            }
            if at=={} {continue}
            row.parents[kept]=at
            kept+=1
        }
        row.parents=row.parents[:kept]
    }
    return .None
}

// A file or a folder a log follows down the history, newest commit first.
@(private="file")
Trail :: struct {
    path:string,
    id:vcs.File_Id, // zero until a commit that touched the file is met, and of a folder
}

// Where the commit c touched what the trail follows, in the temp allocator, ""
// when it did not: a file whose id or path differs from every parent.
@(private="file")
trail_touched :: proc(s:^store.Store,trail:^Trail,c:^vcs.Commit) -> (at:string,error:vcs.Error) {
    for k in 0..<max(len(c.parents),1) {
        before:store.Hash
        if len(c.parents)>0 {
            parent:=vcs.commit_get(s,c.parents[k],context.temp_allocator) or_return
            before=parent.tree
        }
        diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
        vcs.tree_diff(s,before,c.tree,&diffs,context.temp_allocator) or_return
        found:=""
        for d in diffs {
            if d.path==trail.path && trail.id=={} {trail.id=d.after.address!={}?d.after.id:d.before.id}
            followed:=trail.id!={} && (d.after.id==trail.id || d.before.id==trail.id)
            if !followed && !vcs.path_under(d.path,trail.path) {continue}
            // Of a move the new path is where it was; of a folder, the folder.
            switch {
            case !followed: if found=="" {found=trail.path}
            case found=="" || d.after.id==trail.id: found=d.path
            }
        }
        if found=="" {return "",.None}
        at=found
    }
    return
}

// What a commit did to the files of its parents.
diff :: proc(w:^vcs.Workspace,revision:vcs.Revision,out:^[dynamic]vcs.Diff,allocator:=context.temp_allocator) -> vcs.Error {
    r:=&w.repo
    c:=vcs.commit_get(r.s,revision,context.temp_allocator) or_return
    before:=vcs.parents_tree(r,c.parents) or_return
    return vcs.tree_diff(r.s,before,c.tree,out,allocator)
}

// The files a commit touched, by path: what it did to the files of its
// parents, a file that left one path for another with the same bytes as one
// move, and every file its tree holds in conflict, which a merge leaves there
// though the commit itself wrote none of them (held false leaves those out).
// With entries, also give the sorted tree diff in temporary memory for diff_detail.
changes :: proc(w:^vcs.Workspace,revision:vcs.Revision,out:^[dynamic]Changed,allocator:=context.temp_allocator,held:=true,entries:^[]vcs.Diff=nil) -> vcs.Error {
    r:=&w.repo
    diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
    diff(w,revision,&diffs,allocator) or_return
    if entries!=nil {entries^=diffs[:]}
    first:=len(out)
    for d in diffs {
        if _,e:=append(out,Changed{path=d.path,mark=vcs.diff_mark(d)});e!=nil {return .Out_Of_Memory}
    }
    for d,k in diffs {
        if d.before.address!={} || d.after.kind==.Conflict || d.after.size==0 {continue}
        for x,j in diffs {
            if x.after.address!={} || x.before.address!=d.after.address || out[first+j].mark!='D' {continue}
            out[first+k].mark,out[first+k].from='R',x.path
            out[first+j].mark=0
            break
        }
    }
    #reverse for x,k in out[first:] {
        if x.mark==0 {ordered_remove(out,first+k)}
    }
    if !held {return .None}
    c:=vcs.commit_get(r.s,revision,context.temp_allocator) or_return
    totals:=vcs.tree_totals(r.s,c.tree) or_return
    if totals.conflicts==0 {return .None}
    files:=make([dynamic]vcs.File,context.temp_allocator)
    vcs.tree_files(r.s,c.tree,&files,allocator) or_return
    held:=len(out)
    for f in files {
        if f.kind!=.Conflict {continue}
        known:=false
        for x in out[first:held] {known||=x.path==f.path}
        if known {continue}
        if _,e:=append(out,Changed{path=f.path,mark='C'});e!=nil {return .Out_Of_Memory}
    }
    slice.sort_by(out[first:],proc(a,b:Changed) -> bool {return a.path<b.path})
    return .None
}

// What an undo or a redo did, for whoever says it.
Undone :: struct {
    steps:int,      // operations taken back, or done again
    last:string,    // what the last of them had done, in allocator
    changes:bool,   // the working copy holds changes, which an undo leaves
    pushed:bool, // an undo took from the view a commit a shared branch of the project's team names
}

// Takes back the newest steps operations of the repository after a snapshot,
// one each (vcs.op_undo_target), or, with to, every one since the operation
// that names (op_find) in one undo (vcs.op_undo_to), which one redo does
// again; then writes the working copy as the view has it. Edits of files are
// no operation of the person's: they stay, but with to. changed gets the
// files that changed, in allocator. Fewer steps than asked are taken
// when the log ends first; Invalid_Argument when there is none.
// pushed says a commit this took out is what the server holds as a
// shared branch, as it said last (t nil: not looked at): a pull brings it again.
undo :: proc(w:^vcs.Workspace,t:^remote.Machine,steps:int,to:string,changed:^[dynamic]string,allocator:=context.temp_allocator) -> (undone:Undone,error:vcs.Error) {
    r:=&w.repo
    snapshot(w) or_return
    shared:=make([dynamic]vcs.Revision,context.temp_allocator)
    if t!=nil {
        if l,linked:=remote.machine_link_of(t,r.id);linked {
            if refs,e:=remote.machine_refs(t,l.repo);e==.None {
                g:=graph_of(r.s,r.view.heads[:])
                for b in refs.branches {
                    if vcs.graph_reaches(&g,r.view.heads[:],b.target) {append(&shared,b.target)}
                }
            }
        }
    }
    before:=w.state.tree
    target:store.Hash
    if to!="" {target=op_find(r,to) or_return}
    previous:=vcs.repo_working(r)
    undone=op_walk(w,steps,false,allocator,target) or_return
    if t!=nil {backup_abandoned(w,t,previous)}
    if len(shared)>0 {
        g:=graph_of(r.s,r.view.heads[:])
        for target in shared {undone.pushed||=!vcs.graph_reaches(&g,r.view.heads[:],target)}
    }
    return undone,files_changed(w,before,changed,allocator)
}

// Does again the newest steps operations undos took back, one each
// (vcs.op_redo_target): Missing when no undo stands to take back, as after
// any other operation since.
redo :: proc(w:^vcs.Workspace,steps:int,changed:^[dynamic]string,allocator:=context.temp_allocator) -> (redone:Undone,error:vcs.Error) {
    snapshot(w) or_return
    before:=w.state.tree
    redone=op_walk(w,steps,true,allocator) or_return
    return redone,files_changed(w,before,changed,allocator)
}

// Undoes or redoes steps operations, one each, or undoes down to the operation to.
@(private)
op_walk :: proc(w:^vcs.Workspace,steps:int,redo:bool,allocator:runtime.Allocator,to:=store.Hash{}) -> (walked:Undone,error:vcs.Error) {
    r:=&w.repo
    stopped:vcs.Error
    if to!={} {walked.steps=vcs.op_undo_to(r,to) or_return}
    for to=={} && walked.steps<max(steps,1) {
        target:store.Hash
        e:vcs.Error
        if redo {target,e=vcs.op_redo_target(r)} else {target,e=vcs.op_undo_target(r)}
        if e==.None {e=vcs.op_undo(r,target)}
        if e!=.None {
            if walked.steps==0 {return {},e}
            #partial switch e {
            case .Missing,.Invalid_Argument,.Pruned: // the log ends there
            case: stopped=e
            }
            break
        }
        walked.steps+=1
    }
    o:=vcs.op_get(r.s,r.op,context.temp_allocator) or_return
    walked.last=strings.clone(o.description[min(len(o.description),len("undo: ")):],allocator)
    vcs.workspace_update(w) or_return
    c:=vcs.commit_get(r.s,vcs.repo_working(r),context.temp_allocator) or_return
    base:=vcs.parents_tree(r,c.parents) or_return
    walked.changes=len(c.parents)==1 && c.tree!=base
    return walked,stopped
}

// Why an undo or a redo did nothing, as the CLI, the Kai tab and kai.undo say it.
undo_why :: proc(w:^vcs.Workspace,e:vcs.Error,redo:bool) -> string {
    #partial switch e {
    case .Missing: if redo {return "nothing to redo: no undo stands since the last operation"}
    case .Invalid_Argument: return "nothing to undo there: this workspace did nothing since it began, or since the operation given (kai log --ops lists them). Edits of files are not undone: kai restore @- drops them"
    case .Pruned: return "the operation log was pruned there: an undo does not go past a prune"
    }
    return vcs.workspace_why(w,e)
}

// The operation of the log text names by a prefix of at least COMMIT_TEXT_MIN
// hex digits of its address: Invalid_Argument when it names none or several.
op_find :: proc(r:^vcs.Repo,text:string) -> (op:store.Hash,error:vcs.Error) {
    lower:=strings.to_lower(text,context.temp_allocator)
    if len(lower)<COMMIT_TEXT_MIN {return {},.Invalid_Argument}
    rows:=make([dynamic]vcs.Op_Row,context.temp_allocator)
    vcs.op_log(r,0,&rows,context.temp_allocator) or_return
    found:=0
    for row in rows {
        address:=row.address
        if strings.has_prefix(hex(address[:]),lower) {
            op=row.address
            found+=1
        }
    }
    if found!=1 {return {},.Invalid_Argument}
    return op,.None
}

// Prunes the operation log of every repository of s at now (ns), then sweeps
// the store (sweep): what only the operations past the retention reached is
// reclaimed too.
prune :: proc(s:^store.Store,now:i64,cache:=store.MACHINE_CACHE) -> (result:store.Sweep_Result,error:vcs.Error) {
    vcs.store_prune(s,now) or_return
    return sweep(s,cache)
}

// Sweeps the store with what Kai holds live (store.machine_sweep), forgetting
// the results of its caches as cache says: what only those results reached is
// reclaimed.
sweep :: proc(s:^store.Store,cache:=store.MACHINE_CACHE) -> (result:store.Sweep_Result,error:vcs.Error) {
    live:=make([dynamic]store.Hash,context.temp_allocator)
    vcs.store_live(s,&live) or_return
    swept,e:=store.machine_sweep(s,live[:],cache=cache)
    return swept,vcs.store_error(e)
}

// Gives the working copy the files of another commit, or with paths only
// those at and under them, and writes them: what files changed. A path that
// names no file of either commit is an Invalid_Argument that says why in
// refused, in the temp allocator.
restore :: proc(w:^vcs.Workspace,from:vcs.Revision,paths:[]string,changed:^[dynamic]string,refused:^string=nil,allocator:=context.temp_allocator) -> vcs.Error {
    r:=&w.repo
    snapshot(w) or_return
    before,working:=w.state.tree,vcs.repo_working(r)
    vcs.commit_restore(r,working,from,paths,refused) or_return
    vcs.workspace_update(w) or_return
    return files_changed(w,before,changed,allocator)
}

// A new commit on parents (the working copy when none) as the working copy,
// written: what files that changed. With several parents their trees merge, and what does not merge is
// a conflict in its files. closing, when given, describes the working commit
// it leaves, in the same operation, and onto is the branch it goes onto
// (vcs.commit_new).
working_new :: proc(w:^vcs.Workspace,parents:[]vcs.Revision,description:string,changed:^[dynamic]string,allocator:=context.temp_allocator,closing:Maybe(string)=nil,onto:Maybe(string)=nil,take:=vcs.Take{}) -> (revision:vcs.Revision,error:vcs.Error) {
    snapshot(w) or_return
    before:=w.state.tree
    on:=parents
    working:=[1]vcs.Revision{vcs.repo_working(&w.repo)}
    if len(on)==0 {on=working[:]}
    revision=vcs.workspace_new(w,on,description,closing,onto,take) or_return
    return revision,files_changed(w,before,changed,allocator)
}

// Splits the commit text names by paths after a snapshot, so they are checked
// against what the files hold now: the first keeps the commit with the picked
// files, the second the rest; the working copy's files stay as they are. One a
// shared branch holds is refused. An Invalid_Argument says why in refused, in
// the temp allocator.
split :: proc(p:^Project,t:^remote.Machine,commit:string,paths:[]string,description:Maybe(string),refused:^string) -> (first,second:vcs.Revision,error:vcs.Error) {
    w:=&p.workspace
    snapshot(w) or_return
    revision,e:=revision_find(w,commit)
    if e!=.None {
        refused^=fmt.tprintf("%q names no single visible commit: @, @-, a branch or a prefix of at least %d digits of a commit id",commit,COMMIT_TEXT_MIN)
        return {},{},.Invalid_Argument
    }
    if error=unshared(p,t,revision,"split a new commit instead");error!=.None {
        refused^=t.why
        return
    }
    return vcs.commit_split(&w.repo,revision,paths,description,refused)
}

@(private)
files_changed :: proc(w:^vcs.Workspace,before:store.Hash,changed:^[dynamic]string,allocator:runtime.Allocator) -> vcs.Error {
    if changed==nil {return .None}
    diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
    vcs.tree_diff(w.repo.s,before,w.state.tree,&diffs,allocator) or_return
    for d in diffs {
        if _,e:=append(changed,d.path);e!=nil {return .Out_Of_Memory}
    }
    return .None
}

// What the files of a conflict hold: the side of the working copy's first
// parent (ours), the one of the other parent (theirs) and their base, of a
// conflict of two sides; ok false for another one.
conflict_sides :: proc(w:^vcs.Workspace,path:string,allocator:=context.temp_allocator) -> (ours,origin,theirs:[]u8,has_base,ok:bool) {
    for m in w.state.conflicts {
        if m.path!=path {continue}
        t:=vcs.terms_make(vcs.Term,context.temp_allocator)
        if e:=vcs.conflict_get(w.repo.s,m.conflict,&t);e!=.None || len(t.adds)!=2 {return}
        read :: proc(s:^store.Store,term:vcs.Term,allocator:runtime.Allocator) -> (bytes:[]u8,ok:bool) {
            if term.address=={} || term.kind==.Folder {return nil,term.address=={}}
            b,e:=vcs.file_bytes(s,term.address,allocator)
            return b,e==.None
        }
        a,b,c:bool
        ours,a=read(w.repo.s,t.adds[0],allocator)
        theirs,b=read(w.repo.s,t.adds[1],allocator)
        origin,c=read(w.repo.s,t.removes[0],allocator)
        return ours,origin,theirs,t.removes[0].address!={},a && b && c
    }
    return
}

// The identity of this machine: the seed kept in the root of the store, made
// the first time (vcs.machine_identity).
identity_load :: proc(s:^store.Store) -> (identity:vcs.Identity,error:vcs.Error) {
    return vcs.machine_identity(s)
}
