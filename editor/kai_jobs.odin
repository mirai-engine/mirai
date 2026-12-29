package editor

import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:asset"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:kai/authority"
import "mirai:kai/remote"
import "mirai:std/base"
import "mirai:store"

// What Kai does with the team's server, on a thread of its own so the frames
// go on: a push, a pull, a switch or a restore that brings files first, a
// pull of a repository into a new folder and the launcher's push
// and pull of a project no editor holds; and what it does to a branch that
// asks that server or writes a whole folder. One runs at a time in an editor
// (Kai_Team.job); each opens a remote.Machine of its own on the editor's store
// and counts what it moves in progress (atomics), which the frames read for
// its speed and what is left. While a job works on the open project the
// frames leave its workspace alone (kai_workspace is nil) and take what it
// wrote once it ended (kai_job_poll). A commit, an undo and every operation
// of the workspace ask the server nothing and never wait for a job.

Kai_Job_Kind :: enum u8 {
    None,
    Push,        // commit, send what the server lacks and move the branch from where this machine saw it
    Pull,           // the refs, history and files of what the team shares, then it into the working copy
    Switch,         // the files of commits this machine lacks, then a new working commit on them
    Merge,          // the files of a branch or a commit this machine lacks, then it into the branch
    Revert,         // a commit's files this machine lacks, then a commit that takes back what it did
    Restore,        // the files of a commit this machine lacks, then them into the working copy
    Clone,          // a repository of a team into a new folder
    Push_Folder, // the launcher's push of a project no editor holds
    Pull_Folder,    // and its pull
    Branch_Open,    // a branch into another folder, new or empty, the files this machine lacks first
    Branch_Close,   // the other folder a branch is open in ends
    Branch_Remove,  // a branch of this machine, and its backup on the server
}

Kai_Job_State :: enum u8 {
    Idle,
    Running,   // its thread runs
    Ended,     // its thread returned, setting it last (atomic): the next poll takes it
    Done,
    Failed,
    Cancelled,
}

// Why a job failed, for whoever acts on it.
Kai_Job_Reason :: enum u8 {
    None,
    Stale,        // someone pushed meanwhile: a pull, then a push lands it (retry)
    Offline,      // the team's server does not answer
    Unauthorized, // the team does not let this device do it
    Signed_Out,   // this device has no account to do it with
    Conflicts,    // files in conflict: resolved first
    Locked,       // another device holds a lock
    Other,
}

KAI_JOB_KINDS :: [Kai_Job_Kind]string{.None="none",.Push="push",.Pull="pull",.Switch="switch",.Merge="merge",.Revert="revert",.Restore="restore",.Clone="clone",.Push_Folder="push",.Pull_Folder="pull",.Branch_Open="branch open",.Branch_Close="branch close",.Branch_Remove="branch remove"}
KAI_JOB_DOING :: [Kai_Job_Kind]string{.None="",.Push="Pushing",.Pull="Pulling",.Switch="Switching",.Merge="Merging",.Revert="Reverting",.Restore="Restoring",.Clone="Cloning",.Push_Folder="Pushing",.Pull_Folder="Pulling",.Branch_Open="Opening the branch",.Branch_Close="Closing the branch",.Branch_Remove="Removing the branch"}
KAI_JOB_STATES :: [Kai_Job_State]string{.Idle="none",.Running="running",.Ended="running",.Done="done",.Failed="failed",.Cancelled="cancelled"}
KAI_JOB_REASONS :: [Kai_Job_Reason]string{.None="",.Stale="stale",.Offline="offline",.Unauthorized="unauthorized",.Signed_Out="signed_out",.Conflicts="conflicts",.Locked="locked",.Other="other"}

// What a job is asked: its texts are copied when it starts.
Kai_Job_Params :: struct {
    kind:Kai_Job_Kind,
    folder:string,      // Clone, Push_Folder, Pull_Folder, Branch_Open
    name:string,        // Clone: the repository's name, as the views say it
    team:vcs.Team_Id,     // Push when the owner is a team
    repo:vcs.Repo_Id,   // Clone
    revision:vcs.Revision, // Restore: the commit whose files the working copy takes
    parents:[]vcs.Revision, // Switch: what the new working commit goes on
    paths:[]string,     // Restore: only the files at and under them; none: all
    branch:string,    // Pull: what it takes, "" the team's branch of the one the workspace is on; Switch: the branch it goes onto; Merge: what it takes; Branch_*: which
    ticket:u64,         // of the call that waits for it (Call.kept); 0: nobody does
    description:string, // Push: describes the working commit it closes
    access:authority.Visibility, // with join: who the repository is for
    retry:bool,         // Push: a pull first, so a push that was stale lands
}

Kai_Job :: struct {
    kind:Kai_Job_Kind,
    state:Kai_Job_State, // atomic while its thread runs, which alone writes Ended
    reason:Kai_Job_Reason,
    error:vcs.Error,     // its failure, written with why
    ticket:u64,          // of the call that waits for it, which says how it ended; 0: the views do
    thread:^thread.Thread,
    progress:remote.Progress,
    cancel:bool,         // atomic: every wait of the job ends
    started,ended:time.Tick,
    s:^store.Store,
    types:^asset.Types,
    project:^ka.Project, // the open project's, for a job on it; nil for one on a folder
    folder:[1024]u8,
    folder_length:int,
    name:[vcs.NAME_MAX]u8,
    name_length:int,
    team:vcs.Team_Id,
    repo:vcs.Repo_Id,
    revision:vcs.Revision,
    parents:[vcs.PARENTS_MAX]vcs.Revision,
    parents_count:int,
    paths:[dynamic]string, // in the heap
    branch:[vcs.BRANCH_NAME_MAX]u8,
    branch_length:int,
    description:[KAI_DESCRIPTION_BYTES]u8,
    description_length:int,
    retry:bool,
    access:authority.Visibility,
    host:[KAI_HOST]u8,   // the server it moves with, as the views knew it when it started; "" unknown
    host_length:int,
    server:[2*KAI_HOST]u8, // full host:port#key when the machine has one without a cached login
    server_length:int,
    size:i64,            // bytes it is expected to move, as the team said; 0 unknown
    why:[2*KAI_TEXT]u8,  // its failure, which its thread writes before Ended
    why_length:int,
    notice:[2*KAI_TEXT]u8,
    notice_length:int,
    said:[2*KAI_TEXT]u8, // what it did
    said_length:int,
    commit:[64]u8,       // the commit it pushed or left the working copy on
    commit_length:int,
    conflicts:u32,       // of a pull
    offline:bool,        // a pull of what an earlier one brought
    changed:[dynamic]string, // files it wrote, in the heap: the frames read them again
}

// How far a job is: what moved, in all, and its speed and time left (0 while unknown).
Kai_Job_Rate :: struct {
    chunks,bytes,total:i64,
    seconds:f64,          // since it began
    bytes_per_second:f64,
    eta_seconds:f64,
}

// Whether a job's thread runs or ended unseen.
kai_job_busy :: proc(j:^Kai_Job) -> bool {
    state:=sync.atomic_load(&j.state)
    return state==.Running || state==.Ended
}

// Whether a job works on the open project now: its workspace is the job's.
kai_job_holds_project :: proc(s:^Session) -> bool {
    if s.kai==nil || s.kai.team==nil {return false}
    j:=&s.kai.team.job
    return j.project!=nil && kai_job_busy(j)
}

// Starts a job: "" or why it does not. A job on the open project records the
// files first (kai_prepare).
kai_job_start :: proc(s:^Session,params:Kai_Job_Params) -> string {
    if s.kai==nil {return kai_missing(s)}
    kai_team_open(s,retry=true)
    t:=s.kai.team
    if t==nil || t.status==.Closed {return "The Kai state of the store is not open: start the editor with a store this user may write"}
    j:=&t.job
    if kai_job_busy(j) {
        kinds:=KAI_JOB_KINDS
        return fmt.tprintf("A %s with the team's server runs: wait for it, or cancel it (kai.cancel)",kinds[j.kind])
    }
    if len(params.folder)>len(j.folder) || len(params.name)>len(j.name) || len(params.branch)>len(j.branch) || len(params.description)>len(j.description) || len(params.parents)>len(j.parents) {return "That is longer than Kai takes"}
    project:^ka.Project
    switch params.kind {
    case .None: return "No job"
    case .Push,.Pull,.Switch,.Merge,.Revert,.Restore,.Branch_Open,.Branch_Close,.Branch_Remove:
        if _,message:=kai_prepare(s);message!="" {return message}
        project=&s.kai.state.project
    case .Clone,.Push_Folder,.Pull_Folder:
        if params.folder=="" {return "Choose the project's folder"}
    }
    kai_job_end(j)
    kai_job_clear(j)
    j^={kind=params.kind,state=.Running,s=&s.store,types=kai_types(s),project=project,team=params.team,repo=params.repo,revision=params.revision,access=params.access,retry=params.retry,ticket=params.ticket,started=time.tick_now()}
    if st:=s.kai.state;st!=nil && project!=nil {
        for &row in st.view.rows {
            #partial switch params.kind {
            case .Merge,.Revert:
                if ka.hex(row.revision[:])==params.branch {
                    verb:=params.kind==.Merge?"Merged":"Reverted"
                    j.notice_length=kai_text_put(j.notice[:],fmt.tprintf("%s %s",verb,row.title))
                }
            case .Restore,.Switch:
                if row.revision==params.revision || len(params.parents)>0 && row.revision==params.parents[0] {
                    verb:=params.kind==.Restore?"Restored files from":"Switched to"
                    j.notice_length=kai_text_put(j.notice[:],fmt.tprintf("%s %s",verb,row.title))
                }
            }
        }
    }
    j.folder_length=copy(j.folder[:],params.folder)
    j.name_length=copy(j.name[:],params.name)
    j.branch_length=copy(j.branch[:],params.branch)
    j.description_length=copy(j.description[:],params.description)
    j.parents_count=copy(j.parents[:],params.parents)
    j.paths=make([dynamic]string,runtime.heap_allocator())
    for path in params.paths {append(&j.paths,strings.clone(path,runtime.heap_allocator()))}
    kai_job_source(s,j,params)
    kai_watch_busy(&t.watch,true)
    c:=runtime.default_context()
    c.allocator,c.logger=runtime.heap_allocator(),context.logger
    j.thread=thread.create_and_start_with_poly_data(j,kai_job_run,c)
    if j.thread==nil {
        kai_watch_busy(&t.watch,false)
        j.state,j.reason=.Failed,.Other
        j.why_length=kai_text_put(j.why[:],"Kai could not start a thread: memory ran out")
        return string(j.why[:j.why_length])
    }
    return ""
}

// The team's server a job moves with and how much it is expected to move, from
// what the views read: what its strip shows while it runs.
@(private="file")
kai_job_source :: proc(s:^Session,j:^Kai_Job,params:Kai_Job_Params) {
    t:=s.kai.team
    j.host_length=copy(j.host[:],remote.server_host(t.machine.server))
    if len(t.machine.server)<=len(j.server) {j.server_length=copy(j.server[:],t.machine.server)}
    if params.kind==.Clone {
        for r in t.view.repositories {
            if r.repo.id==params.repo {j.size=r.repo.size.? or_else 0;break}
        }
    }
}

// Asks the job that runs to stop: what it moved stays, and the next one goes
// on from there. An ended one is dismissed.
kai_job_cancel :: proc(s:^Session) {
    if s.kai==nil || s.kai.team==nil {return}
    j:=&s.kai.team.job
    if kai_job_busy(j) {
        sync.atomic_store(&j.cancel,true)
        return
    }
    kai_job_clear(j)
    j^={}
}

// Records a job refused before it started as one that failed: the views say
// why and offer what fixes it, as after a job that failed.
kai_job_refuse :: proc(s:^Session,kind:Kai_Job_Kind,reason:Kai_Job_Reason,why:string) {
    if s.kai==nil || s.kai.team==nil {return}
    j:=&s.kai.team.job
    if kai_job_busy(j) {return}
    kai_job_end(j)
    kai_job_clear(j)
    j^={kind=kind,state=.Failed,reason=reason}
    j.why_length=kai_text_put(j.why[:],why)
    j.notice_length=kai_text_put(j.notice[:],kai_display_message(s.kai.state,why))
}

// Waits for the job's thread, which its cancel ends within a slice of a wait.
kai_job_end :: proc(j:^Kai_Job) {
    if j.thread==nil {return}
    thread.join(j.thread)
    thread.destroy(j.thread)
    j.thread=nil
}

@(private)
kai_job_clear :: proc(j:^Kai_Job) {
    for path in j.changed {delete(path,runtime.heap_allocator())}
    delete(j.changed)
    j.changed=nil
    for path in j.paths {delete(path,runtime.heap_allocator())}
    delete(j.paths)
    j.paths=nil
}

// How far the job is, read at the call.
kai_job_rate :: proc(j:^Kai_Job) -> (r:Kai_Job_Rate) {
    r.chunks=sync.atomic_load(&j.progress.chunks)
    r.bytes=sync.atomic_load(&j.progress.bytes)
    r.total=sync.atomic_load(&j.progress.total)
    began:=time.Tick{sync.atomic_load(&j.progress.began._nsec)}
    if began=={} {return}
    end:=time.tick_now()
    if !kai_job_busy(j) && j.ended!={} {end=j.ended}
    r.seconds=time.duration_seconds(time.tick_diff(began,end))
    if r.seconds<=0 {return}
    r.bytes_per_second=f64(r.bytes)/r.seconds
    if kai_job_busy(j) && r.total>r.chunks && r.chunks>0 {r.eta_seconds=r.seconds*f64(r.total-r.chunks)/f64(r.chunks)}
    return
}

// The job's thread: a remote.Machine of its own on the store, which it closes.
@(private="file")
kai_job_run :: proc(j:^Kai_Job) {
    defer vcs.thread_end()
    machine:remote.Machine
    e:=remote.machine_open(&machine,j.s)
    if e==.None {
        if machine.server=="" && j.server_length>0 {
            machine.server=strings.clone(string(j.server[:j.server_length]),machine.allocator)
        }
        e=kai_job_work(j,&machine)
        if e==.Unauthorized && machine.user_id=={} {j.reason=.Signed_Out}
        why:=machine.why!=""?ka.said(machine.why):ka.workspace_why(j.project!=nil?&j.project.workspace:nil,e)
        if e!=.None && j.why_length==0 {j.why_length=kai_text_put(j.why[:],why)}
        remote.machine_close(&machine)
    } else {
        j.why_length=kai_text_put(j.why[:],ka.machine_said(&machine,e))
    }
    j.error=e
    if e!=.None && j.reason==.None {
        #partial switch e {
        case .Stale: j.reason=.Stale
        case .Unreachable: j.reason=.Offline
        case .Unauthorized: j.reason=.Unauthorized
        case .Locked: j.reason=.Locked
        case .Invalid_Argument:
            if p:=j.project;p!=nil && len(p.workspace.state.conflicts)>0 {j.reason=.Conflicts} else {j.reason=.Other}
        case: j.reason=.Other
        }
    }
    j.ended=time.tick_now()
    sync.atomic_store(&j.state,.Ended)
}

@(private="file")
kai_job_work :: proc(j:^Kai_Job,machine:^remote.Machine) -> vcs.Error {
    p:=j.project
    cancel:=&j.cancel
    progress:=&j.progress
    changed:=make([dynamic]string,context.temp_allocator)
    defer {
        for path in changed {append(&j.changed,strings.clone(path,runtime.heap_allocator()))}
    }
    switch j.kind {
    case .None:
    case .Push:
        revision,pushed,e:=ka.push(p,machine,{closing=string(j.description[:j.description_length]),team=j.team,public=j.access==.Public,retry=j.retry},&changed,progress,cancel)
        j.conflicts=u32(len(p.workspace.state.conflicts))
        if e!=.None {return e}
        commit:=kai_job_commit(j,revision)
        c,_:=vcs.commit_get(j.s,revision,context.temp_allocator)
        j.notice_length=kai_text_put(j.notice[:],fmt.tprintf("Pushed %s to %s",kai_title(c.description),pushed.branch))
        j.said_length=copy(j.said[:],ka.push_text(commit[:min(len(commit),8)],pushed))
    case .Pull:
        pulled:=ka.pull(p,machine,string(j.branch[:j.branch_length]),&changed,progress,cancel) or_return
        j.offline,j.conflicts=pulled.offline,pulled.conflicts
        kai_job_commit(j,pulled.revision)
        j.said_length=copy(j.said[:],kai_pulled_text(pulled))
    case .Switch:
        plan:=ka.Switch_Plan{parents=j.parents[:j.parents_count],onto=string(j.branch[:j.branch_length])}
        done:=ka.switch_to(p,machine,plan,&changed,progress,cancel) or_return
        kai_job_commit(j,done.revision)
        j.conflicts=u32(len(p.workspace.state.conflicts))
        j.said_length=copy(j.said[:],ka.switched_text(p,plan,done))
    case .Merge,.Revert:
        name:=string(j.branch[:j.branch_length])
        act:=j.kind==.Merge?ka.merge:ka.revert
        taken:=act(p,machine,name,&changed,progress,cancel) or_return
        kai_job_commit(j,vcs.repo_working(&p.workspace.repo))
        j.conflicts=taken.conflicts
        if taken.already {j.notice_length=kai_text_put(j.notice[:],"Already up to date")}
        j.said_length=copy(j.said[:],ka.taken_text(p,taken))
    case .Restore:
        ka.files_ensure(p,machine,j.revision,progress,cancel) or_return
        refused:string
        if e:=ka.restore(&p.workspace,j.revision,j.paths[:],&changed,&refused);e!=.None {
            machine.why=refused!=""?refused:vcs.workspace_why(&p.workspace,e)
            return e
        }
        commit:=kai_job_commit(j,j.revision)
        j.said_length=copy(j.said[:],fmt.tprintf("The working copy has the files of %s.",commit[:min(len(commit),8)]))
    case .Clone:
        folder:=string(j.folder[:j.folder_length])
        pulled:=ka.project_clone_folder(j.s,machine,folder,j.repo,j.types,progress,cancel) or_return
        j.said_length=copy(j.said[:],fmt.tprintf("%s is in %s: %s came from the server.",string(j.name[:j.name_length]),folder,base.bytes_text(pulled.bytes)))
    case .Push_Folder:
        commit,pushed:=ka.project_push_folder(j.s,machine,string(j.folder[:j.folder_length]),j.types,context.temp_allocator,progress,cancel) or_return
        j.commit_length=copy(j.commit[:],commit)
        j.said_length=copy(j.said[:],ka.push_text(commit[:min(len(commit),8)],pushed))
    case .Pull_Folder:
        folder:=string(j.folder[:j.folder_length])
        pulled:=ka.project_pull_folder(j.s,machine,folder,j.types,progress,cancel) or_return
        j.offline,j.conflicts=pulled.offline,pulled.conflicts
        j.said_length=copy(j.said[:],kai_pulled_text(pulled))
    case .Branch_Open:
        w,name,folder:=&p.workspace,string(j.branch[:j.branch_length]),string(j.folder[:j.folder_length])
        if target,shared:=ka.branch_shared(p,machine,name);shared && vcs.view_branch(&w.repo.view,name)==nil {ka.files_ensure(p,machine,target,progress,cancel) or_return}
        other:=new(ka.Project,context.temp_allocator)
        if other==nil {return .Out_Of_Memory}
        ka.project_workspace_add(other,folder,w.repo.s,w.root,&machine.why,j.types,branch=name,t=machine) or_return
        ka.project_close(other)
        vcs.repo_refresh(&w.repo) or_return
        j.said_length=kai_text_put(j.said[:],fmt.tprintf("%s is open in %s.",name,folder))
    case .Branch_Close:
        said:=ka.branch_close(p,machine,string(j.branch[:j.branch_length])) or_return
        j.said_length=kai_text_put(j.said[:],said)
    case .Branch_Remove:
        machine.cancel=cancel
        name:=string(j.branch[:j.branch_length])
        backup:=ka.branch_remove(p,machine,name) or_return
        j.said_length=kai_text_put(j.said[:],ka.branch_removed_text(name,backup))
    }
    return .None
}

// The id of revision's commit, kept in the job, in the temp allocator.
@(private="file")
kai_job_commit :: proc(j:^Kai_Job,revision:vcs.Revision) -> string {
    c,e:=vcs.commit_get(j.s,revision,context.temp_allocator)
    if e!=.None {return ""}
    text:=ka.commit_text(c.id)
    j.commit_length=copy(j.commit[:],text)
    return text
}

// What a pull says it did, in the temp allocator.
kai_pulled_text :: proc(pulled:ka.Pulled) -> string {
    name:=pulled.name
    text:string
    switch {
    case pulled.up_to_date: text=fmt.tprintf("Already up to date with %s.",name)
    case pulled.conflicts==1: text=fmt.tprintf("Pulled %s: 1 file is in conflict, review it in the Kai tab.",name)
    case pulled.conflicts>1: text=fmt.tprintf("Pulled %s: %d files are in conflict, review them in the Kai tab.",name,pulled.conflicts)
    case: text=fmt.tprintf("Pulled %s.",name)
    }
    if pulled.offline {text=fmt.tprintf("The team's server does not answer: this is what the last pull brought. %s",text)}
    return text
}

// Between frames: a job that ended is taken back. The files it wrote are read
// again, the views follow, and what it did or why it failed is said.
kai_job_poll :: proc(s:^Session) {
    t:=s.kai.team
    j:=&t.job
    if sync.atomic_load(&j.state)!=.Ended {return}
    kai_job_end(j)
    switch {
    case j.why_length==0: j.state=.Done
    case sync.atomic_load(&j.cancel): j.state,j.reason=.Cancelled,.None
    case: j.state=.Failed
    }
    if j.state==.Failed {
        why:=kai_display_message(s.kai.state,string(j.why[:j.why_length]))
        j.notice_length=kai_text_put(j.notice[:],why)
    }
    if j.project!=nil {
        // What the job did to the workspace: its files are read again whole.
        if w:=kai_workspace(s);w!=nil {vcs.workspace_touched(w,nil,false)}
        kai_wrote(s,j.changed[:])
        if st:=s.kai.state;st!=nil {
            if j.kind==.Push && j.state==.Done {st.description_length=0}
            if j.state==.Done {
                if j.kind==.Restore || j.kind==.Revert {kai_restored(s,j.changed[:])}
                if j.kind==.Pull || j.kind==.Merge {kai_lock_retry(st)}
            }
            kai_here_forget(st)
        }
    }
    kai_watch_busy(&t.watch,false)
    kai_watch_ask(&t.watch)
    // What a folder that closed had not committed is a commit of its branch now.
    if j.kind==.Branch_Close && j.state==.Done {kai_watch_backup_ask(&t.watch)}
    kai_team_read(s)
    kai_read(s)
    if p:=s.projects;p!=nil && p.shown {projects_rows_read(s)}
    if j.ticket!=0 {return}
    if notice:=projects_transfer_notice(s,j);notice!="" {notify(s,notice);return}
    switch j.state {
    case .Done:
        notify(s,kai_job_notice(j))
    case .Failed: notify(s,fmt.tprintf("Kai: %s",kai_job_notice(j)))
    case .Cancelled,.Idle,.Running,.Ended:
    }
}

// Keep the command response with IDs for RPC. The panel and toast share the short title.
kai_job_notice :: proc(j:^Kai_Job) -> string {
    if j.state==.Failed && j.reason==.Signed_Out {return KAI_SIGN_IN}
    if j.state==.Failed && j.notice_length==0 {return string(j.why[:j.why_length])}
    if j.state==.Done && j.conflicts>0 {return "Review conflicts in Changes"}
    if j.notice_length>0 {return string(j.notice[:j.notice_length])}
    #partial switch j.kind {
    case .Restore: return "Restored files"
    case .Switch: return "Switched working copy"
    case .Revert: return "Revert complete"
    case .Merge: return "Merge complete"
    case .Branch_Remove: return "Removed branch"
    case .Branch_Close: return "Closed workspace"
    case .Push_Folder: return "Changes pushed to Kai"
    }
    return string(j.said[:j.said_length])
}

// What the job line of the views says: what runs and how far it is, or how
// it ended; "" with no job. In the temp allocator.
kai_job_text :: proc(j:^Kai_Job) -> string {
    kinds:=KAI_JOB_KINDS
    state:=sync.atomic_load(&j.state)
    host:=string(j.host[:j.host_length])
    switch state {
    case .Idle: return ""
    case .Running,.Ended:
        r:=kai_job_rate(j)
        doing:=KAI_JOB_DOING
        text:=doing[j.kind]
        if r.bytes>0 {text=fmt.tprintf("%s · %s",text,base.bytes_text(r.bytes))}
        if r.bytes_per_second>0 {text=fmt.tprintf("%s · %s/s",text,base.bytes_text(i64(r.bytes_per_second)))}
        if r.eta_seconds>0 {text=fmt.tprintf("%s · %ds left",text,int(r.eta_seconds+0.5))}
        if host!="" {text=fmt.tprintf("%s · server %s",text,host)}
        return text
    case .Done: return string(j.said[:j.said_length])
    case .Failed: return string(j.why[:j.why_length])
    case .Cancelled: return fmt.tprintf("The %s was cancelled: what moved stays, and the next one goes on from there.",kinds[j.kind])
    }
    return ""
}
