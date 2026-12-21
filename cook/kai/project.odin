package kai_assets

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "core:time/datetime"
import "core:time/timezone"
import "mirai:asset"
import "mirai:cook/cache"
import "mirai:project"
import "mirai:store"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"

// When ns was, in region's time (nil: UTC): YYYY-MM-DD HH:MM.
when_text :: proc(ns:i64,region:^datetime.TZ_Region,allocator:=context.temp_allocator) -> string {
    moment,_:=time.time_to_datetime(time.unix(0,ns))
    if region!=nil {
        if local,ok:=timezone.datetime_to_tz(moment,region);ok {moment=local}
    }
    return fmt.aprintf("%04d-%02d-%02d %02d:%02d",moment.year,moment.month,moment.day,moment.hour,moment.minute,allocator=allocator)
}

// A project under Kai: its workspace at the project's root over the store of
// the machine, signed by the identity of this machine, with the asset driver.
// The editor and `mirai kai` go through these procedures alike.

CHANGE_TEXT :: 12               // hex digits a change id is shown with
CHANGE_TEXT_MIN :: 4            // the fewest digits a change is named by

// It must not move once opened: the workspace keeps its drivers, which point
// into it.
Project :: struct {
    types:asset.Types,
    driver:Asset_Driver,
    drivers:[1]vcs.Driver,
    checkouts:Checkouts,
    workspace:vcs.Workspace,
    owns_types:bool,
}

// What a change in a log shows.
Log_Row :: struct {
    revision:vcs.Revision,
    change:vcs.Change,
    working:bool,     // this workspace's working copy
    conflicts:u32,    // files in conflict in its tree
    bookmarks:[]string,
    author:string,    // person@device as the project's org names who wrote it, else the start of its key
    parents:[]vcs.Revision, // among the rows of the log: a change it leaves out stands for its parent
}

// A file a change touched, as a status, a diff and the Kai tab list it.
Changed :: struct {
    path:string,
    mark:u8,     // A added, D removed, M changed, C in conflict, R moved
    from:string, // of a moved file: where it was
}

// Whether root holds a workspace.
project_exists :: proc(root:string) -> bool {
    return os.exists(project.path(root,vcs.STATE_FOLDER+"/workspace",allocator=context.temp_allocator))
}

@(private)
project_prepare :: proc(p:^Project,root:string,types:^asset.Types) -> vcs.Workspace_Options {
    if types==nil {
        asset.types_init(&p.types)
        p.owns_types=true
        p.driver.types=&p.types
    } else {
        p.driver.types=types
    }
    p.drivers[0]=driver(&p.driver)
    checkouts_read(&p.checkouts,root)
    return workspace_options(&p.checkouts,p.drivers[:])
}

// Makes the folder of a project a workspace of a new repository whose first
// change holds its files, with the list of what it does not version
// (ignore_default) when it has none. types: the asset types documents merge
// with; nil: the engine's.
project_create :: proc(p:^Project,root:string,s:^store.Store,types:^asset.Types=nil,allocator:=context.allocator) -> vcs.Error {
    ignore_default(root) or_return
    return project_start(p,root,s,types,allocator)
}

// The same with no list written: of a folder whose files a pull brings.
@(private)
project_start :: proc(p:^Project,root:string,s:^store.Store,types:^asset.Types,allocator:=context.allocator) -> vcs.Error {
    identity:=identity_load(s) or_return
    options:=project_prepare(p,root,types)
    if e:=vcs.workspace_create(&p.workspace,root,s,identity,options,allocator=allocator);e!=.None {
        project_close(p)
        return e
    }
    return .None
}

// Opens the workspace at the root of a project: Missing when there is none.
project_open :: proc(p:^Project,root:string,s:^store.Store,types:^asset.Types=nil,allocator:=context.allocator) -> vcs.Error {
    if !project_exists(root) {return .Missing}
    identity:=identity_load(s) or_return
    options:=project_prepare(p,root,types)
    if e:=vcs.workspace_open(&p.workspace,root,s,identity,options,allocator);e!=.None {
        project_close(p)
        return e
    }
    return .None
}

// Takes from root the workspace state another store left there, so a new
// history starts in this one (project_create): false when it could not go.
project_forget :: proc(root:string) -> bool {
    return os.remove_all(project.path(root,vcs.STATE_FOLDER,allocator=context.temp_allocator))==nil
}

// Why the workspace at root does not open, as the CLI and the editor say it.
open_why :: proc(root:string,e:vcs.Error) -> string {
    #partial switch e {
    case .Missing: return fmt.tprintf("%s does not use Kai yet: mirai kai init (Enable Kai in the Kai tab) makes it a workspace",root)
    case .Locked: return fmt.tprintf("another process holds the workspace at %s: an editor or a command that has it open; do it from there, or close it",root)
    case .Other_Store: return fmt.tprintf("the workspace at %s belongs to another store: give that store with --store, or start a new history here with mirai kai init --reset",root)
    }
    return vcs.error_text(e)
}

project_close :: proc(p:^Project) {
    if p.workspace.repo.s!=nil || p.workspace.root!="" {vcs.workspace_close(&p.workspace)}
    if p.owns_types {asset.types_destroy(&p.types)}
    p^={}
}

// Snapshots the working copy: every snapshot of Kai's operations goes through it.
snapshot :: proc(w:^vcs.Workspace) -> (report:vcs.Snapshot_Report,error:vcs.Error) {
    return vcs.workspace_snapshot(w)
}

// The snapshot of a call that says through t why it failed.
@(private)
snapshot_said :: proc(w:^vcs.Workspace,t:^remote.Team) -> vcs.Error {
    _,e:=snapshot(w)
    if e!=.None {t.why=vcs.workspace_why(w,e)}
    return e
}

// Snapshots the working copy and records coauthors and attachments in it
// (an editor's agent turns): those it does not name yet join it, the author
// excepted, up to the bounds of a change.
snapshot_authored :: proc(w:^vcs.Workspace,coauthors:[]vcs.Key,attachments:[]vcs.Attachment) -> (report:vcs.Snapshot_Report,error:vcs.Error) {
    report=snapshot(w) or_return
    if len(coauthors)==0 && len(attachments)==0 {return}
    r:=&w.repo
    c:=vcs.change_get(r.s,report.revision,context.temp_allocator) or_return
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
    tx:=vcs.tx_begin(r) or_return
    c.coauthors,c.attachments=keys[:],list[:]
    vcs.change_sign_as(&c,&r.identity) or_return
    rewritten:=vcs.change_put(r.s,&c,&r.identity) or_return
    vcs.tx_rewrite(&tx,report.revision,rewritten) or_return
    vcs.tx_commit(&tx,.Snapshot,"record authors") or_return
    report.revision=rewritten
    return
}

// What the project at root is on, as a list of projects shows it: the bookmark
// on its working change, else that change's id; "" when it is no workspace of
// a repository of s.
working_text :: proc(s:^store.Store,root:string,allocator:=context.temp_allocator) -> string {
    if s==nil || s.root=="" {return ""}
    change,bookmark,ok:=vcs.workspace_working_of(s,root)
    if !ok {return ""}
    if bookmark!="" {return strings.clone(bookmark,allocator)}
    return change_text(change,allocator)
}

// A change id as it is shown: its first CHANGE_TEXT hex digits.
change_text :: proc(id:vcs.Change_Id,allocator:=context.temp_allocator) -> string {
    id:=id
    return hex(id[:CHANGE_TEXT/2],allocator)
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

// The visible changes, newest first (children before parents): at most limit,
// every one with limit<=0.
visible :: proc(w:^vcs.Workspace,limit:=0,allocator:=context.temp_allocator) -> (revisions:[dynamic]vcs.Revision,error:vcs.Error) {
    r:=&w.repo
    vcs.graph_extend(&r.graph,r.s,r.view.heads[:]) or_return
    seen:=make(map[u32]struct{},allocator=context.temp_allocator)
    stack:=make([dynamic]u32,context.temp_allocator)
    for h in r.view.heads {
        if index,found:=r.graph.lookup[h];found {append(&stack,index)}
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

// The change text names: @ the working copy, @- its first parent, a
// bookmark, or a prefix of at least CHANGE_TEXT_MIN hex digits of a change id
// or a revision among the visible changes. Invalid_Argument when it names
// none or several.
revision_find :: proc(w:^vcs.Workspace,text:string) -> (revision:vcs.Revision,error:vcs.Error) {
    r:=&w.repo
    working:=vcs.repo_working(r)
    switch text {
    case "@": return working,working=={} ? .Stale : .None
    case "@-":
        c:=vcs.change_get(r.s,working,context.temp_allocator) or_return
        if len(c.parents)==0 {return {},.Invalid_Argument}
        return c.parents[0],.None
    }
    if b:=vcs.view_bookmark(&r.view,text);b!=nil {
        if value,resolved:=vcs.terms_resolved(&b.terms);resolved {return value,.None}
        return {},.Invalid_Argument
    }
    lower:=strings.to_lower(text,context.temp_allocator)
    if len(lower)<CHANGE_TEXT_MIN {return {},.Invalid_Argument}
    list:=visible(w) or_return
    found:=0
    for v in list {
        index:=r.graph.lookup[v]
        id:=r.graph.change_id[index]
        address:=v
        if strings.has_prefix(hex(id[:]),lower) || strings.has_prefix(hex(address[:]),lower) {
            revision=v
            found+=1
        }
    }
    if found!=1 {return {},.Invalid_Argument}
    return revision,.None
}

// The visible changes, newest first, as a log shows them; their strings in
// allocator. A change that holds nothing (no file of its own, no description,
// no bookmark, one parent at most) and is not this workspace's working copy
// is left out: its children are on its parent. t, when given, names authors.
log :: proc(w:^vcs.Workspace,t:^remote.Team,limit:int,out:^[dynamic]Log_Row,allocator:=context.temp_allocator) -> vcs.Error {
    r:=&w.repo
    list:=visible(w) or_return
    working:=vcs.repo_working(r)
    o:authority.Org
    listed:=false
    if t!=nil {
        if l,linked:=remote.team_link_of(t,r.id);linked {
            oe:vcs.Error
            o,_,oe=remote.team_org(t,l.org)
            listed=oe==.None
        }
    }
    through:=make(map[vcs.Revision]vcs.Revision,allocator=context.temp_allocator)
    first:=len(out)
    for v in list {
        if limit>0 && len(out)-first==limit {break}
        row:=Log_Row{revision=v,working=v==working}
        row.change=vcs.change_get(r.s,v,allocator) or_return
        names:=make([dynamic]string,allocator)
        for &b in r.view.bookmarks {
            if slice.contains(b.terms.adds[:],v) {append(&names,strings.clone(b.name,allocator))}
        }
        row.bookmarks=names[:]
        c:=&row.change
        if !row.working && c.description=="" && len(names)==0 && len(c.parents)<=1 {
            base:=vcs.parents_tree(r,c.parents) or_return
            if base==c.tree {
                through[v]=len(c.parents)==1?c.parents[0]:{}
                continue
            }
        }
        totals:=vcs.tree_totals(r.s,c.tree) or_return
        row.conflicts=totals.conflicts
        switch {
        case listed: row.author=strings.clone(member_text(&o,c.author),allocator)
        case t!=nil && c.author==t.identity.key && t.name!="": row.author=fmt.aprintf("%s@%s",t.name,t.device,allocator=allocator)
        case:
            key:=c.author
            row.author=hex(key[:4],allocator)
        }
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

// What a change did to the files of its parents.
diff :: proc(w:^vcs.Workspace,revision:vcs.Revision,out:^[dynamic]vcs.Diff,allocator:=context.temp_allocator) -> vcs.Error {
    r:=&w.repo
    c:=vcs.change_get(r.s,revision,context.temp_allocator) or_return
    before:=vcs.parents_tree(r,c.parents) or_return
    return vcs.tree_diff(r.s,before,c.tree,out,allocator)
}

// The files a change touched, by path: what it did to the files of its
// parents, a file that left one path for another with the same bytes as one
// move, and every file its tree holds in conflict, which a merge leaves there
// though the change itself wrote none of them (held false leaves those out).
changes :: proc(w:^vcs.Workspace,revision:vcs.Revision,out:^[dynamic]Changed,allocator:=context.temp_allocator,held:=true) -> vcs.Error {
    r:=&w.repo
    diffs:=make([dynamic]vcs.Diff,context.temp_allocator)
    diff(w,revision,&diffs,allocator) or_return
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
    c:=vcs.change_get(r.s,revision,context.temp_allocator) or_return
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
    published:bool, // an undo took from the view a change a shared bookmark of the project's org names
}

// Takes back the newest steps operations of the repository after a snapshot,
// one each (vcs.op_undo_target), or, with to, every one since the operation
// that names (op_find) in one undo (vcs.op_undo_to), which one redo does
// again; then writes the working copy as the view has it:
// what files that changed, in allocator. Fewer steps than asked are taken
// when the log ends first; Invalid_Argument when there is none.
// published says a change this took out is what the org's server holds as a
// shared bookmark, as it said last (t nil: not looked at): a pull brings it again.
undo :: proc(w:^vcs.Workspace,t:^remote.Team,steps:int,to:string,changed:^[dynamic]string,allocator:=context.temp_allocator) -> (undone:Undone,error:vcs.Error) {
    r:=&w.repo
    snapshot(w) or_return
    shared:=make([dynamic]vcs.Revision,context.temp_allocator)
    if t!=nil {
        if l,linked:=remote.team_link_of(t,r.id);linked {
            if refs,e:=remote.team_refs(t,l.org,l.repo);e==.None {
                for b in refs.bookmarks {
                    if reaches(r.s,r.view.heads[:],b.target) {append(&shared,b.target)}
                }
            }
        }
    }
    before:=w.state.tree
    target:store.Hash
    if to!="" {target=op_find(r,to) or_return}
    undone=op_walk(w,steps,false,allocator,target) or_return
    for target in shared {undone.published||=!reaches(r.s,r.view.heads[:],target)}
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
    if to!={} {walked.steps=vcs.op_undo_to(r,to) or_return}
    for to=={} && walked.steps<max(steps,1) {
        target:store.Hash
        e:vcs.Error
        if redo {target,e=vcs.op_redo_target(r)} else {target,e=vcs.op_undo_target(r)}
        if e==.None {e=vcs.op_undo(r,target)}
        if e!=.None {
            if walked.steps==0 {return {},e}
            break
        }
        walked.steps+=1
    }
    o:=vcs.op_get(r.s,r.op,context.temp_allocator) or_return
    walked.last=strings.clone(o.description[min(len(o.description),len("undo: ")):],allocator)
    return walked,vcs.workspace_update(w)
}

// Why an undo or a redo did nothing, as the CLI, the Kai tab and kai.undo say it.
undo_why :: proc(w:^vcs.Workspace,e:vcs.Error,redo:bool) -> string {
    #partial switch e {
    case .Missing: if redo {return "nothing to redo: no undo stands since the last operation"}
    case .Invalid_Argument: return "nothing earlier to undo: that names no earlier operation of the log"
    case .Pruned: return "the operation log was pruned there: an undo does not go past a prune"
    }
    return vcs.workspace_why(w,e)
}

// The operation of the log text names by a prefix of at least CHANGE_TEXT_MIN
// hex digits of its address: Invalid_Argument when it names none or several.
op_find :: proc(r:^vcs.Repo,text:string) -> (op:store.Hash,error:vcs.Error) {
    lower:=strings.to_lower(text,context.temp_allocator)
    if len(lower)<CHANGE_TEXT_MIN {return {},.Invalid_Argument}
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
prune :: proc(s:^store.Store,now:i64,engine_root:string) -> (result:store.Sweep_Result,error:vcs.Error) {
    vcs.store_prune(s,now) or_return
    return sweep(s,engine_root)
}

// Sweeps the store with what Kai holds live (asset.store_sweep), forgetting
// the results of its caches as the engine at engine_root sets
// (cache.machine_policy): what only those results reached is reclaimed.
sweep :: proc(s:^store.Store,engine_root:string) -> (result:store.Sweep_Result,error:vcs.Error) {
    live:=make([dynamic]store.Hash,context.temp_allocator)
    vcs.store_live(s,&live) or_return
    swept,e:=asset.store_sweep(s,live[:],cache=cache.machine_policy(engine_root))
    return swept,vcs.store_error(e)
}

// Gives the working copy the files of another change, or with paths only
// those at and under them, and writes them: what files changed. A path that
// names no file of either change is an Invalid_Argument that says why in
// refused, in the temp allocator.
restore :: proc(w:^vcs.Workspace,from:vcs.Revision,paths:[]string,changed:^[dynamic]string,refused:^string=nil,allocator:=context.temp_allocator) -> vcs.Error {
    r:=&w.repo
    snapshot(w) or_return
    before,working:=w.state.tree,vcs.repo_working(r)
    vcs.change_restore(r,working,from,paths,refused) or_return
    vcs.workspace_update(w) or_return
    return files_changed(w,before,changed,allocator)
}

// A new change on parents (the working copy when none) as the working copy,
// written: what files that changed. With several parents their trees merge, and what does not merge is
// a conflict in its files. closing, when given, describes the working change
// it leaves, in the same operation.
new_change :: proc(w:^vcs.Workspace,parents:[]vcs.Revision,description:string,changed:^[dynamic]string,allocator:=context.temp_allocator,closing:Maybe(string)=nil) -> (revision:vcs.Revision,error:vcs.Error) {
    snapshot(w) or_return
    before:=w.state.tree
    on:=parents
    working:=[1]vcs.Revision{vcs.repo_working(&w.repo)}
    if len(on)==0 {on=working[:]}
    revision=vcs.workspace_new(w,on,description,closing) or_return
    return revision,files_changed(w,before,changed,allocator)
}

// Splits the change text names by paths after a snapshot, so they are checked
// against what the files hold now: the first keeps the change with the picked
// files, the second the rest; the working copy's files stay as they are. An
// Invalid_Argument says why in refused, in the temp allocator.
split :: proc(w:^vcs.Workspace,change:string,paths:[]string,description:Maybe(string),refused:^string) -> (first,second:vcs.Revision,error:vcs.Error) {
    snapshot(w) or_return
    revision,e:=revision_find(w,change)
    if e!=.None {
        refused^=fmt.tprintf("%q names no single visible change: @, @-, a bookmark or a prefix of at least %d digits of a change id",change,CHANGE_TEXT_MIN)
        return {},{},.Invalid_Argument
    }
    return vcs.change_split(&w.repo,revision,paths,description,refused)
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
