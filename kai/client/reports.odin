package client

import "base:runtime"
import "core:encoding/json"
import "core:os"
import "core:strings"
import vcs "kai:kai"
import "kai:kai/authority"
import "kai:kai/remote"

// What the commands of Kai answer a program, as --json prints it: plain values
// under names that say what they are. A commit is named by its id as a log
// shows it and by its revision in full, which another write of it changes; a
// time is in ms since the Unix epoch, and bytes are as files hold them. Every
// text is in the allocator of the procedure that made the report.

// The JSON of a report, in one line.
report_json :: proc(report:any,allocator:=context.temp_allocator) -> (text:string,error:vcs.Error) {
    bytes,e:=json.marshal(report,{use_enum_names=true},allocator)
    return string(bytes),e==nil?.None:.Out_Of_Memory
}

Commit_Report :: struct {
    commit,revision:string,
    description:string,
    author:string,        // person@device, or the start of its key
    created,written:i64,
    parents:[]string,     // revisions; of a log, among its commits
    branches:[]string,    // that stand on it
    working:bool,         // the working copy
    conflicts:u32,        // files
    path:string,          // of a log of one file: where it was then; "" otherwise
}

File_Report :: struct {
    path:string,
    change:string,        // added, removed, modified, conflict or moved
    from:string,          // of a moved one: where it was
    kind:string,          // of a diff: text, asset, binary or oversized; "" while its bytes are not here
    before,after:u64,     // of a diff: bytes
    added,removed,changed:int, // of a diff: lines, or the rows and fields of an asset
    rows:[]Row_Report,    // of a diff without --stat
    rows_cut:int,         // rows past those
}

Row_Report :: struct {
    change:string,        // kept, added, removed, changed, or fold
    old,new:i32,          // of a text: the line on each side, from 1; 0 where it is not
    skipped:i32,          // of a fold: the lines it stands for
    text:string,
}

Status_Report :: struct {
    private_files:Maybe(int) `json:"private_files,omitempty"`,
    repo_id,server,owner,team,team_id:string,
    personal,can_push:bool,
    other_devices:[]Device_Work_Report,
    branch:string,        // "" on none
    working:Commit_Report,
    files:[]File_Report,
    conflicts:u32,        // files
    sync:string,          // unlinked, unpushed, synced, ahead, behind or diverged, against shared
    shared:string,        // the team's branch that says it, "" in no team
    left_out:[]Left_Out_Report, // what Kai cannot version
}

Left_Out_Report :: struct {
    path,rule:string,
    line:int,             // of the ignore file that says so; 0 for a rule of Kai
}

Diff_Report :: struct {
    commit,revision:string,
    files:[]File_Report,
}

Operation_Report :: struct {
    operation:string,     // what undo --to takes
    description:string,
    at:i64,
    undone:bool,
}

Move_Report :: struct {
    branch,commit,from,by,why,description:string,
    at:i64,
}

Branch_Report :: struct {
    repo_id,server,owner,team,team_id:string,
    personal,can_push:bool,
    other_devices:[]Device_Work_Report,
    branches:[]Own_Branch_Report,
    shared:[]Shared_Branch_Report, // as the server said last
}

Own_Branch_Report :: struct {
    name,commit,revision:string,
    current,protected:bool,
    folder:string,        // of the other workspace that is on it
    sides:int,            // more than one when two workspaces moved it apart
}

Shared_Branch_Report :: struct {
    name,commit,revision:string,
    backup:bool,          // a machine's backup, named person@device, and no branch
    here,protected:bool,
}

Commit_Done_Report :: struct {
    commit,revision,description,branch:string,
    rest:string,          // of a split: the commit that holds the rest
    backups:[]Sent_Report,
    not_backed_up:string, // why a commit waits, "" when none does
}

Sent_Report :: struct {
    commit,revision,branch,server:string, // branch: "" of a backup
    chunks,bytes:i64,
    taken:[]string,       // the team's branches main took in with it
    ended,left:int,       // of a push --wip with nothing to send: older ones it ended, and those of other changes that stay
}

Pull_Report :: struct {
    branch,commit,revision:string,
    conflicts:u32,
    up_to_date,offline:bool,
    chunks,bytes:i64,
}

// What a watch tells, a report for each event.
Watch_Report :: struct {
    event:string,         // branch, backup, backed_up, locks, team, sessions, presence, or reconnected
    name:string,          // the branch, or the person@device that backed up; of presence, who came or went
    commit,revision:string, // where the branch or the backup stands: "" of a branch that went
    by:string,            // who moved the branch
    at:i64,               // when it was read
}

Clean_Report :: struct {
    busy:bool,            // another process writes the store: nothing was done
    chunks:int,           // unused, dropped
    freed:i64,
    evicted:int,          // files its servers hold too, given up
    evicted_bytes,kept_bytes:i64,
    unasked:int,          // repositories whose server did not answer
    retired:int,          // remote backups ended with --remote
}

Head_Report :: struct {
    commit,revision,description:string,
    at:i64,
    abandoned:bool,
}

Artifact_Report :: struct {
    commit,revision,platform,label,digest,by:string,
    size,at:i64,
    keep_count,keep_days:u16,
}

Server_Stats_Report :: struct {
    at,duration:i64,      // at: 0 when the server swept nothing yet; duration: ms
    live,freed:i64,
    stores,incomplete,compacted,heads,outputs,artifacts:u32,
    reason:string,        // the first reason something that could have gone stayed, "" for none
}

// What a command that answers with a sentence said.
Said_Report :: struct {
    said:string,
}

NS_PER_MS :: i64(1_000_000)

@(private)
revision_text :: proc(revision:vcs.Revision,allocator:=context.temp_allocator) -> string {
    revision:=revision
    return revision=={}?"":hex(revision[:],allocator)
}

// The report of the commit at revision.
commit_report :: proc(p:^Project,t:^remote.Machine,revision:vcs.Revision,allocator:=context.temp_allocator) -> (report:Commit_Report,error:vcs.Error) {
    c:=vcs.commit_get(p.workspace.repo.s,revision,allocator) or_return
    o,listed:=project_directory(t,p.workspace.repo.id)
    author:=clone(author_text(t,listed?&o:nil,c.author),allocator) or_return
    report={commit=commit_text(c.id,allocator),revision=revision_text(revision,allocator),description=c.description,author=author,created=c.created/NS_PER_MS,written=c.written/NS_PER_MS}
    report.working=revision==vcs.repo_working(&p.workspace.repo)
    parents:=make([dynamic]string,0,len(c.parents),allocator)
    for parent in c.parents {append(&parents,revision_text(parent,allocator))}
    report.parents=parents[:]
    return
}

file_report :: proc(x:Changed) -> (report:File_Report) {
    report={path=x.path,from=x.from}
    switch x.mark {
    case 'A': report.change="added"
    case 'D': report.change="removed"
    case 'C': report.change="conflict"
    case 'R': report.change="moved"
    case: report.change="modified"
    }
    return
}

// With what the commit did inside the file; rows: its lines too.
file_detail_report :: proc(x:Changed,d:^File_Detail,rows:bool,allocator:=context.temp_allocator) -> (report:File_Report) {
    KINDS :: [Detail_Kind]string{.Text="text",.Asset="asset",.Binary="binary",.Oversized="oversized"}
    ROWS :: [Detail_Row_Kind]string{.Fold="fold",.Kept="kept",.Added="added",.Removed="removed",.Changed="changed"}
    kinds,words:=KINDS,ROWS
    report=file_report(x)
    report.kind,report.before,report.after=kinds[d.kind],d.before,d.after
    report.added,report.removed,report.changed=d.added,d.removed,d.changed
    if !rows {return}
    list:=make([dynamic]Row_Report,0,len(d.rows),allocator)
    for r in d.rows {append(&list,Row_Report{change=words[r.kind],old=r.old,new=r.new,skipped=r.skipped,text=strings.clone(r.text,allocator)})}
    report.rows,report.rows_cut=list[:],d.cut
    return
}

// What the working copy holds and where it is against its team, as the server said last.
status_report :: proc(p:^Project,t:^remote.Machine,allocator:=context.temp_allocator) -> (report:Status_Report,error:vcs.Error) {
    WORDS :: [Workspace_Sync]string{.Unlinked="unlinked",.Unpushed="unpushed",.Synced="synced",.Ahead="ahead",.Behind="behind",.Diverged="diverged"}
    words:=WORDS
    w:=&p.workspace
    st:=vcs.workspace_status(w,context.temp_allocator) or_return
    if os.exists(path_join(w.root,vcs.PRIVATE_FILE)) {
        rules,valid:=vcs.private_load(w.root)
        if !valid {return {},rules.error}
        report.private_files=len(vcs.workspace_private_files(w,&rules) or_return)
    }
    report.branch=clone(branch_current(w),allocator) or_return
    report.working=commit_report(p,t,st.revision,allocator) or_return
    report.working.conflicts,report.conflicts=st.conflicts,st.conflicts
    rows:=make([dynamic]Changed,context.temp_allocator)
    changes(w,st.revision,&rows,allocator) or_return
    files:=make([dynamic]File_Report,0,len(rows),allocator)
    for x in rows {append(&files,file_report(x))}
    report.files=files[:]
    state:=project_sync_state(w.repo.s,t,w.root,allocator)
    report.sync,report.shared=words[state.sync],state.branch
    identity_report(p,t,&report,state.can_push,allocator) or_return
    report.left_out=left_out_report(w.skipped[:],allocator) or_return
    return
}

left_out_report :: proc(list:[]vcs.Ignored,allocator:=context.temp_allocator) -> (report:[]Left_Out_Report,error:vcs.Error) {
    left:=make([dynamic]Left_Out_Report,0,len(list),allocator)
    for x in list {append(&left,Left_Out_Report{clone(x.path,allocator) or_return,clone(x.rule,allocator) or_return,x.line})}
    return left[:],.None
}

// The commits of a log, as log lists them.
log_report :: proc(p:^Project,t:^remote.Machine,limit:int,path:="",allocator:=context.temp_allocator) -> (report:[]Commit_Report,error:vcs.Error) {
    rows:=make([dynamic]Log_Row,context.temp_allocator)
    log(&p.workspace,t,limit,&rows,allocator,path) or_return
    list:=make([dynamic]Commit_Report,0,len(rows),allocator)
    for row in rows {
        x:=commit_report(p,nil,row.revision,allocator) or_return
        x.author,x.branches,x.conflicts,x.path=row.author,row.branches,row.conflicts,row.path
        parents:=make([dynamic]string,0,len(row.parents),allocator)
        for parent in row.parents {append(&parents,revision_text(parent,allocator))}
        x.parents=parents[:]
        append(&list,x)
    }
    return list[:],.None
}

// This machine's branches and what the team shares of the repository.
branch_report :: proc(p:^Project,t:^remote.Machine,allocator:=context.temp_allocator) -> (report:Branch_Report,error:vcs.Error) {
    w:=&p.workspace
    own:=make([dynamic]Branch_View,context.temp_allocator)
    branches(w,&own,allocator) or_return
    list:=make([dynamic]Own_Branch_Report,0,len(own),allocator)
    for b in own {append(&list,Own_Branch_Report{b.name,b.commit,revision_text(b.at,allocator),b.current,b.protected,b.folder,b.sides})}
    report.branches=list[:]
    shared:=make([dynamic]Shared_Branch,context.temp_allocator)
    if _,linked:=remote.machine_link_of(t,w.repo.id);linked {branches_shared(p,t,&shared,allocator) or_return}
    given:=make([dynamic]Shared_Branch_Report,0,len(shared),allocator)
    for b in shared {
        text,_:=move_commit(w.repo.s,b.target,allocator)
        append(&given,Shared_Branch_Report{b.name,text,revision_text(b.target,allocator),b.by!={},b.here,b.protected})
    }
    report.shared=given[:]
    identity_report(p,t,&report,project_sync_state(w.repo.s,t,w.root).can_push,allocator) or_return
    return
}

sent_report :: proc(p:^Project,revision:vcs.Revision,pushed:Pushed,allocator:=context.temp_allocator) -> Sent_Report {
    text,_:=move_commit(p.workspace.repo.s,revision,allocator)
    return {text,revision_text(revision,allocator),pushed.branch,pushed.server,pushed.chunks,pushed.bytes,pushed.taken,pushed.ended,pushed.left}
}

pull_report :: proc(p:^Project,pulled:Pulled,allocator:=context.temp_allocator) -> Pull_Report {
    text,_:=move_commit(p.workspace.repo.s,pulled.revision,allocator)
    return {pulled.name,text,revision_text(pulled.revision,allocator),pulled.conflicts,pulled.up_to_date,pulled.offline,pulled.chunks,pulled.bytes}
}

clean_report :: proc(c:^Cleaned,retired:=0) -> Clean_Report {
    return {c.swept.busy,c.swept.chunks,c.swept.bytes+c.swept.held,c.evicted,c.evicted_bytes,c.kept_bytes,c.unasked,retired}
}

moves_report :: proc(list:[]Move_View,allocator:=context.temp_allocator) -> []Move_Report {
    WORDS :: [authority.Move_Why]string{.Publish="push",.Create="create",.Obliterate="obliterate",.Merge="merge"}
    words:=WORDS
    out:=make([dynamic]Move_Report,0,len(list),allocator)
    for m in list {append(&out,Move_Report{m.branch,m.commit,m.from,m.by,words[m.why],m.description,m.at/NS_PER_MS})}
    return out[:]
}

operations_report :: proc(rows:[]vcs.Op_Row,allocator:=context.temp_allocator) -> []Operation_Report {
    out:=make([dynamic]Operation_Report,0,len(rows),allocator)
    for row in rows {
        address:=row.address
        append(&out,Operation_Report{hex(address[:COMMIT_TEXT/2],allocator),row.op.description,row.op.time/NS_PER_MS,row.undone})
    }
    return out[:]
}

heads_report :: proc(list:[]Head_View,allocator:=context.temp_allocator) -> []Head_Report {
    out:=make([dynamic]Head_Report,0,len(list),allocator)
    for h in list {append(&out,Head_Report{h.commit,revision_text(h.revision,allocator),h.description,h.at/NS_PER_MS,h.abandoned})}
    return out[:]
}

artifacts_report :: proc(list:[]Artifact_View,allocator:=context.temp_allocator) -> []Artifact_Report {
    out:=make([dynamic]Artifact_Report,0,len(list),allocator)
    for x in list {append(&out,Artifact_Report{x.commit,revision_text(x.revision,allocator),x.platform,x.label,x.digest,x.by,x.size,x.at/NS_PER_MS,x.keep_count,x.keep_days})}
    return out[:]
}

server_stats_report :: proc(s:vcs.Sweep_Stats) -> Server_Stats_Report {
    return {i64(s.at)/NS_PER_MS,i64(s.duration)/NS_PER_MS,i64(s.live),i64(s.freed),u32(s.stores),u32(s.incomplete),u32(s.compacted),u32(s.heads),u32(s.outputs),u32(s.artifacts),sweep_reason_text(s)}
}

// Why the server's last sweep left something that could have gone, "" when nothing.
sweep_reason_text :: proc(s:vcs.Sweep_Stats) -> string {
    switch s.reason {
    case .None:
    case .Busy: return "another process wrote the store"
    case .Unreadable: return "a ref reaches an object that is not whole"
    case .No_Room: return "the disk had no room to write the packs again"
    case .Undeletable: return "files did not delete"
    }
    return ""
}

Device_Work_Report :: struct {
    device:string,
    commits:int,
    wip:bool,
    commit,revision,wip_revision:string,
}

@(private)
identity_report :: proc(p:^Project,t:^remote.Machine,out:^$T,can_push:bool,a:runtime.Allocator) -> vcs.Error {
    id:=p.workspace.repo.id
    out.can_push=can_push
    if t!=nil {
        if l,ok:=remote.machine_link_of(t,id);ok {
            id=l.repo
            out.server=clone(remote.server_host(l.server),a) or_return
            if x,e:=remote.machine_repo(t,id);e==.None {
                out.owner=clone(owner_handle(t,&x),a) or_return
                out.personal=x.owner.kind==.User
                if !out.personal {
                    out.team=clone(out.owner,a) or_return
                    out.team_id=hex(x.owner.id[:],a)
                }
            }
        }
    }
    out.repo_id=hex(id[:],a)
    work:=own_device_work(p,t)
    out.other_devices=make([]Device_Work_Report,len(work),a)
    for x,i in work {
        d:=&out.other_devices[i]
        d.device=clone(x.device,a) or_return
        d.commits,d.wip=x.commits,x.wip!={}
        d.revision=revision_text(x.target,a)
        d.wip_revision=revision_text(x.wip,a)
        if x.target!={} {d.commit,_=move_commit(t.store,x.target,a)}
    }
    return .None
}
