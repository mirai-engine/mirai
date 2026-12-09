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

// What Kai does with the org's server, on a thread of its own so the frames
// go on: a push, a publish, a pull, an update, a fetch of a change's files, a
// pull of a repository into a new folder (clone) and the launcher's publish
// and update of a project no editor holds. One runs at a time in an editor
// (Kai_Team.job); each opens a remote.Team of its own on the editor's store
// and counts what it moves in progress (atomics), which the frames read for
// its speed and what is left. While a job works on the open project the
// frames leave its workspace alone (kai_workspace is nil) and take what it
// wrote once it ended (kai_job_poll). A commit, an undo and every operation
// of the workspace ask the server nothing and never wait for a job.

Kai_Job_Kind :: enum u8 {
    None,
    Push,           // the newest commit, as this device's head of the repository
    Publish,        // commit, push and move main (or bookmark) from where this machine saw it
    Pull,           // the refs, history and files of main
    Update,         // pull, then main into the working copy
    Fetch,          // the files of one change, so a checkout or a diff reads them
    Clone,          // a repository of an org into a new folder
    Publish_Folder, // the launcher's publish of a project no editor holds
    Update_Folder,  // and its update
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
    Stale,        // someone published meanwhile: an update, then a publish lands it (retry)
    Offline,      // the org's server does not answer
    Unauthorized, // the org does not let this device do it
    Conflicts,    // files in conflict: resolved first
    Locked,       // another device holds a lock
    Other,
}

KAI_JOB_KINDS :: [Kai_Job_Kind]string{.None="none",.Push="push",.Publish="publish",.Pull="pull",.Update="update",.Fetch="fetch",.Clone="clone",.Publish_Folder="publish",.Update_Folder="update"}
KAI_JOB_DOING :: [Kai_Job_Kind]string{.None="",.Push="Pushing",.Publish="Publishing",.Pull="Pulling",.Update="Updating",.Fetch="Fetching",.Clone="Pulling",.Publish_Folder="Publishing",.Update_Folder="Updating"}
KAI_JOB_STATES :: [Kai_Job_State]string{.Idle="none",.Running="running",.Ended="running",.Done="done",.Failed="failed",.Cancelled="cancelled"}
KAI_JOB_REASONS :: [Kai_Job_Reason]string{.None="",.Stale="stale",.Offline="offline",.Unauthorized="unauthorized",.Conflicts="conflicts",.Locked="locked",.Other="other"}

// What a job is asked: its texts are copied when it starts.
Kai_Job_Params :: struct {
    kind:Kai_Job_Kind,
    folder:string,      // Clone, Publish_Folder, Update_Folder
    name:string,        // Clone: the repository's name, as the views say it
    org:vcs.Org_Id,     // Clone; Publish when join
    repo:vcs.Repo_Id,   // Clone
    revision:vcs.Revision, // Fetch
    bookmark:string,    // Publish: the shared bookmark; "" main
    description:string, // Publish: describes the working change it closes
    join:bool,          // Publish: the project goes into org first
    public:bool,        // with join: as a public repository
    retry:bool,         // Publish: an update first, so a publish that was stale lands
}

Kai_Job :: struct {
    kind:Kai_Job_Kind,
    state:Kai_Job_State, // atomic while its thread runs, which alone writes Ended
    reason:Kai_Job_Reason,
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
    org:vcs.Org_Id,
    repo:vcs.Repo_Id,
    revision:vcs.Revision,
    bookmark:[vcs.BOOKMARK_NAME_MAX]u8,
    bookmark_length:int,
    description:[KAI_DESCRIPTION_BYTES]u8,
    description_length:int,
    join,public,retry:bool,
    host:[KAI_HOST]u8,   // the server it moves with: the frames read it while it runs only when host_known
    host_length:int,
    host_known:bool,     // host was found when it started, and its thread does not write it
    size:i64,            // bytes it is expected to move, as the org said; 0 unknown
    why:[2*KAI_TEXT]u8,  // its failure, which its thread writes before Ended
    why_length:int,
    said:[2*KAI_TEXT]u8, // what it did
    said_length:int,
    change:[64]u8,       // the change it published, pushed or updated to
    change_length:int,
    secrets:bool,        // a public publish shows files named like secrets (ka.secret_paths)
    conflicts:u32,       // of an update
    offline:bool,        // an update onto what the last pull brought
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
        return fmt.tprintf("A %s with the org's server runs: wait for it, or cancel it (kai.cancel)",kinds[j.kind])
    }
    if len(params.folder)>len(j.folder) || len(params.name)>len(j.name) || len(params.bookmark)>len(j.bookmark) || len(params.description)>len(j.description) {return "That is longer than Kai takes"}
    project:^ka.Project
    switch params.kind {
    case .None: return "No job"
    case .Push,.Publish,.Pull,.Update,.Fetch:
        if _,message:=kai_prepare(s);message!="" {return message}
        project=&s.kai.state.project
    case .Clone,.Publish_Folder,.Update_Folder:
        if params.folder=="" {return "Choose the project's folder"}
    }
    kai_job_end(j)
    kai_job_clear(j)
    j^={kind=params.kind,state=.Running,s=&s.store,types=kai_types(s),project=project,org=params.org,repo=params.repo,revision=params.revision,join=params.join,public=params.public,retry=params.retry,started=time.tick_now()}
    j.folder_length=copy(j.folder[:],params.folder)
    j.name_length=copy(j.name[:],params.name)
    j.bookmark_length=copy(j.bookmark[:],params.bookmark!=""?params.bookmark:ka.BOOKMARK_DEFAULT)
    j.description_length=copy(j.description[:],params.description)
    kai_job_source(s,j,params)
    c:=runtime.default_context()
    c.allocator,c.logger=runtime.heap_allocator(),context.logger
    j.thread=thread.create_and_start_with_poly_data(j,kai_job_run,c)
    if j.thread==nil {
        j.state,j.reason=.Failed,.Other
        j.why_length=copy(j.why[:],"Kai could not start a thread: memory ran out")
        return string(j.why[:j.why_length])
    }
    return ""
}

// The org's server a job moves with and how much it is expected to move, from
// what the views read: what its strip shows while it runs.
@(private="file")
kai_job_source :: proc(s:^Session,j:^Kai_Job,params:Kai_Job_Params) {
    t:=s.kai.team
    v:=&t.view
    org:=params.org
    switch {
    case j.project!=nil: if v.org>=0 {org=v.orgs[v.org].id}
    case params.kind!=.Clone:
        repo,_,_,_,ok:=vcs.workspace_working_info(&s.store,params.folder)
        if !ok {return}
        l,linked:=remote.team_link_of(&t.team,repo)
        if !linked {return}
        org=l.org
    }
    for &o in v.orgs {
        if o.id!=org {continue}
        j.host_length=copy(j.host[:],o.server)
        j.host_known=j.host_length>0
        for r in o.repos {
            if r.id==params.repo {j.size=r.size.? or_else 0}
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
    j.why_length=copy(j.why[:],why)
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

// The job's thread: a team of its own on the store, which it closes.
@(private="file")
kai_job_run :: proc(j:^Kai_Job) {
    defer vcs.thread_end()
    team:remote.Team
    e:=remote.team_open(&team,j.s)
    if e==.None {
        e=kai_job_work(j,&team)
        why:=team.why!=""?team.why:vcs.error_text(e)
        if e!=.None && j.why_length==0 {j.why_length=copy(j.why[:],why)}
        remote.team_close(&team)
    } else {
        j.why_length=copy(j.why[:],team.why!=""?team.why:vcs.error_text(e))
    }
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
kai_job_work :: proc(j:^Kai_Job,team:^remote.Team) -> vcs.Error {
    p:=j.project
    cancel:=&j.cancel
    progress:=&j.progress
    changed:=make([dynamic]string,context.temp_allocator)
    defer {
        for path in changed {append(&j.changed,strings.clone(path,runtime.heap_allocator()))}
    }
    if p!=nil {
        if l,linked:=remote.team_link_of(team,p.workspace.repo.id);linked {j.org=l.org}
    }
    defer if _,server,e:=remote.team_org(team,j.org);e==.None && !j.host_known {j.host_length=copy(j.host[:],remote.server_host(server))}
    switch j.kind {
    case .None:
    case .Push:
        revision,published:=ka.push(p,team,progress,cancel) or_return
        change:=kai_job_change(j,revision)
        j.said_length=copy(j.said[:],ka.push_text(change[:min(len(change),8)],published))
    case .Publish:
        bookmark:=string(j.bookmark[:j.bookmark_length])
        if j.join {ka.project_join(p,team,j.org,j.public) or_return}
        if j.retry {
            result,offline:=ka.update(p,team,&changed,progress,cancel) or_return
            if offline {
                j.reason=.Offline
                team.why="the org's server does not answer: the publish waits for it"
                return .Unreachable
            }
            if result.conflicts>0 {
                j.reason,j.conflicts=.Conflicts,result.conflicts
                team.why=fmt.tprintf("the update took %s, and %d files are in conflict: resolve them in the Kai tab, then publish",ka.BOOKMARK_DEFAULT,result.conflicts)
                return .Invalid_Argument
            }
        }
        revision,published:=ka.publish(p,team,bookmark,string(j.description[:j.description_length]),&changed,progress,cancel) or_return
        change:=kai_job_change(j,revision)
        j.said_length=copy(j.said[:],ka.publish_text(change[:min(len(change),8)],bookmark,published))
        if l,linked:=remote.team_link_of(team,p.workspace.repo.id);linked {
            if o,_,oe:=remote.team_org(team,l.org);oe==.None {
                if x,listed:=authority.org_repo(&o,l.repo);listed && x.public {j.secrets=len(ka.secret_paths(p,revision))>0}
            }
        }
    case .Pull:
        pulled:=ka.pull(p,team,progress,cancel) or_return
        j.said_length=copy(j.said[:],kai_pulled_text(pulled))
    case .Update:
        result,offline:=ka.update(p,team,&changed,progress,cancel) or_return
        j.offline,j.conflicts=offline,result.conflicts
        j.said_length=copy(j.said[:],kai_updated_text(result,offline))
    case .Fetch:
        ka.fetch(p,team,j.revision,progress,cancel) or_return
        change:=kai_job_change(j,j.revision)
        j.said_length=copy(j.said[:],fmt.tprintf("The files of %s are on this machine.",change[:min(len(change),8)]))
    case .Clone:
        folder:=string(j.folder[:j.folder_length])
        pulled:=ka.project_pull_folder(j.s,team,folder,j.org,j.repo,j.types,progress,cancel) or_return
        j.said_length=copy(j.said[:],fmt.tprintf("%s is in %s: %s came from the org's server.",string(j.name[:j.name_length]),folder,base.bytes_text(pulled.bytes)))
    case .Publish_Folder:
        change,published:=ka.project_publish_folder(j.s,team,string(j.folder[:j.folder_length]),j.types,context.temp_allocator,progress,cancel) or_return
        j.change_length=copy(j.change[:],change)
        if repo,_,_,_,ok:=vcs.workspace_working_info(j.s,string(j.folder[:j.folder_length]));ok {
            if l,linked:=remote.team_link_of(team,repo);linked {j.org=l.org}
        }
        j.said_length=copy(j.said[:],ka.publish_text(change[:min(len(change),8)],ka.BOOKMARK_DEFAULT,published))
    case .Update_Folder:
        folder:=string(j.folder[:j.folder_length])
        if repo,_,_,_,ok:=vcs.workspace_working_info(j.s,folder);ok {
            if l,linked:=remote.team_link_of(team,repo);linked {j.org=l.org}
        }
        result:=ka.project_update_folder(j.s,team,folder,j.types,progress,cancel) or_return
        j.conflicts=result.conflicts
        j.said_length=copy(j.said[:],kai_updated_text(result,false))
    }
    return .None
}

// The id of revision's change, kept in the job, in the temp allocator.
@(private="file")
kai_job_change :: proc(j:^Kai_Job,revision:vcs.Revision) -> string {
    c,e:=vcs.change_get(j.s,revision,context.temp_allocator)
    if e!=.None {return ""}
    text:=ka.change_text(c.id)
    j.change_length=copy(j.change[:],text)
    return text
}

// What a pull says it brought, in the temp allocator.
kai_pulled_text :: proc(pulled:ka.Pulled) -> string {
    if pulled.main=={} {return fmt.tprintf("Nobody published %s yet.",ka.BOOKMARK_DEFAULT)}
    if pulled.chunks==0 {return fmt.tprintf("This machine has %s already.",ka.BOOKMARK_DEFAULT)}
    return fmt.tprintf("Pulled %s: %s came from the org's server.",ka.BOOKMARK_DEFAULT,base.bytes_text(pulled.bytes))
}

// What an update says it did, in the temp allocator.
kai_updated_text :: proc(result:ka.Update_Result,offline:bool) -> string {
    text:string
    switch {
    case result.up_to_date: text=fmt.tprintf("Already up to date with %s.",ka.BOOKMARK_DEFAULT)
    case result.conflicts==1: text=fmt.tprintf("Updated from %s: 1 file is in conflict, review it in the Kai tab.",ka.BOOKMARK_DEFAULT)
    case result.conflicts>1: text=fmt.tprintf("Updated from %s: %d files are in conflict, review them in the Kai tab.",ka.BOOKMARK_DEFAULT,result.conflicts)
    case: text=fmt.tprintf("Updated from %s.",ka.BOOKMARK_DEFAULT)
    }
    if offline {text=fmt.tprintf("The org's server does not answer: updated onto what the last pull brought. %s",text)}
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
    if j.project!=nil {
        // What the job did to the workspace: its files are read again whole.
        if w:=kai_workspace(s);w!=nil {vcs.workspace_touched(w,nil,false)}
        kai_wrote(s,j.changed[:])
        if st:=s.kai.state;st!=nil {
            if j.kind==.Publish && j.state==.Done {st.description_length=0}
            kai_here_forget(st)
        }
    }
    kai_watch_ask(&t.watch)
    kai_team_read(s)
    kai_read(s)
    if p:=s.projects;p!=nil && p.shown {projects_rows_read(s)}
    switch j.state {
    case .Done:
        notify(s,string(j.said[:j.said_length]))
        if j.secrets {notify(s,"Kai: this public repository shows files named like secrets: kai.publish lists them")}
        if j.kind==.Clone {
            folder:=string(j.folder[:j.folder_length])
            if p:=s.projects;p!=nil && p.launcher {
                if message:=projects_open(s,folder);message!="" {notify(s,message)}
            }
        }
    case .Failed: notify(s,fmt.tprintf("Kai: %s",string(j.why[:j.why_length])))
    case .Cancelled,.Idle,.Running,.Ended:
    }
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
