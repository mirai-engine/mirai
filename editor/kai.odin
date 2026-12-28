package editor

import "core:fmt"
import "core:log"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:time"
import "mirai:asset"
import ka "mirai:cook/kai"
import "mirai:core"
import "mirai:editor/history"
import "mirai:host"
import vcs "mirai:kai"
import "mirai:kai/remote"
import "mirai:kai/client"
import "mirai:platform"
import "mirai:project"
import "mirai:store"

// Kai from the editor: the project is a workspace of its own repository in the
// machine's store, opened when the editor starts on it; a project without one
// uses no version control until Enable Kai (kai_enable) makes it. What the
// editor writes and what the watch of the folder sees are pushed as touched
// paths (kai.workspace_touched), so a snapshot stats only those; the working
// copy snapshots once the files are quiet, with the authors of the steps since
// (Kai_Authorship). What the tab shows is read again after each operation into
// an arena, so a frame that changes nothing allocates nothing. A guest of a
// collaboration session keeps no workspace: its host records the changes.

KAI_QUIET :: 1.0          // seconds files are left alone before the working copy snapshots
KAI_WATCH_BUDGET :: 512   // of a frame's watch of the folder
KAI_LOG_ROWS :: 64        // commits the tab and kai.log show by default
KAI_DESCRIPTION_BYTES :: 1024

// Who changed the working copy since the last snapshot: an editor of a
// session the host applied, by its key, or an agent's turn, by its task.
Kai_Coauthor :: distinct vcs.Key
Kai_Turn_Task :: distinct u64
Kai_Author :: union {Kai_Coauthor,Kai_Turn_Task}

// What a commit attaches for an agent's turn: a Kai_Turn object. Kai carries
// it without reading it; what a turn is stays the editor's.
KAI_TURN :: u32('t')|u32('u')<<8|u32('r')<<16|u32('n')<<24
KAI_TURN_VERSION :: 1

Kai_Turn :: struct #packed {
    version:u32,
    reserved:u32,
    task:u64, // the task of the AI chat whose turn edited
}

// The task of the turn object at address; ok false when it is no turn.
kai_turn_read :: proc(s:^store.Store,address:store.Hash) -> (task:u64,ok:bool) {
    o,e:=store.object_open(s,address)
    if e!=.None {return}
    defer store.object_close(&o)
    turn:Kai_Turn
    if store.object_size(&o)!=size_of(Kai_Turn) || store.object_read(&o,0,([^]u8)(&turn)[:size_of(turn)])!=.None {return}
    if turn.version!=KAI_TURN_VERSION || turn.reserved!=0 || turn.task==0 {return}
    return turn.task,true
}

// How many agents' turns a commit's attachments are.
kai_turns :: proc(attachments:[]vcs.Attachment) -> (n:int) {
    for a in attachments {
        if a.type==KAI_TURN {n+=1}
    }
    return
}

// Requests: the history and a host of a session push; kai_snapshot takes.
@(storage,queue)
Kai_Authorship :: struct {using queue:core.Queue(Kai_Author)}

Kai_File :: struct {
    path:string,
    mark:u8,      // A added, D removed, M changed, C in conflict, R moved
    from:string,  // of a moved file: where it was
    changed:bool, // by the working commit: a conflict of its parents is listed but not
    locked_by:string, // person@device of another device that holds its lock in the team; "" none
    locked:bool,  // this device holds its lock
}

Kai_Row :: struct {
    title,note,id:string,
    tags:[]string,
    parents:[]vcs.Revision,
    working:bool,
    conflicts:u32,
    revision:vcs.Revision,
    here:bool,    // its files are on this machine; else a switch or a restore brings them first
}

// What the tab shows, in the arena.
Kai_View :: struct {
    commit:string,        // of the working copy
    description:string,
    parent_revision:vcs.Revision, // @- when the working commit has a single parent
    files:[]Kai_File,     // what the working copy changed from its parents
    rows:[]Kai_Row,       // the log, newest first
    picked:[]Kai_File,    // what the commit picked in the log did
    branch:string,        // the workspace is on; "" none
    branches:[]ka.Branch_View, // as the tab lists them
    operation:string,     // what Undo takes back next; "" nothing
    redo:bool,            // an undo stands that Redo takes back
    fields:[]ka.Field_Conflict, // of the conflict unfolded
    whole:bool,           // the conflict unfolded resolves whole: not an asset
    sync:ka.Workspace_Sync, // against the team's branch shared, as its server said last
    shared:string,        // the branch of the team it is against: its own, main on none
    sync_text,sync_tone,sync_tip:string, // what the chip says of it
    main_here:bool,       // behind that one: its files are on this machine, so a pull needs no server
    waiting:string,       // why the files of the working copy are not all written; "": they are
    skipped:string,       // what Kai could not version of the project (ka.skipped_text)
}

Kai_State :: struct {
    project:ka.Project,
    rescan:bool, // an event arrived while a job owned the workspace
    watching:bool,
    touched:bool,          // files changed since the last snapshot
    touched_at:f64,
    refused:bool,          // the last snapshot between frames failed, and the user was told
    seen_state,seen_epoch:u64, // of the history of the scene, whose steps after are authors
    arena:vmem.Arena,
    view:Kai_View,
    changed:[]Kai_File,      // what the working commit changed from its parents, read once per commit
    changed_of:vcs.Revision, // the working commit of changed
    changed_arena:vmem.Arena,
    unfolded:string,       // the conflict whose fields show; in the heap
    picks:[dynamic]bool,   // by field of view.fields: theirs
    unchecked_all:bool,      // CHANGES: every file unchecked but the toggled ones; false: checked
    toggled:[dynamic]string, // paths whose check is the other one, in the heap
    description:[KAI_DESCRIPTION_BYTES]u8,
    description_length:int,
    branch_adding:bool,
    branch_name:[64]u8,
    branch_name_length:int,
    scroll:[2]f32,
    rails:[KAI_LOG_ROWS]Kai_Rail,
    lanes:int,
    history_scroll,branch_scroll:[2]f32,
    picked:vcs.Revision,   // the commit of the log whose files show
    detail:Kai_Detail,     // a file of a commit, open in the tab
    tab:Kai_Tab,
    here:map[vcs.Revision]bool, // whether the files of a commit of the log are on this machine, by commit
    merges:map[string]Kai_Merge, // by path the working copy changed, its key in the heap: asked of the drivers once
    touched_paths:[dynamic]string, // editor writes only, never directory watch events
    retry_at:f64,
    discard_all,show_release:bool,
}

Kai_Merge :: struct {
    state:Kai_Merge_State,
    edited:bool, // an editor write, as opposed to an external save
    keep:bool,
    release:bool, // restore raced a lock request or a disconnected server
}

Kai_Merge_State :: enum u8 {
    Merges,
    Apart,
    Asked, // in flight only
    Held,
    Released, // explicit unlock while still modified
    Blocked,
    Stale,
    Retry,
}

// Whether the project's workspace is open.
Kai_Workspace_Status :: enum u8 {
    Untried, // opening was not tried for this project yet
    Open,    // state is its workspace
    Closed,  // it did not open, or the project has none: error says why (Missing: none)
}

@(storage)
Kai :: struct {
    state:^Kai_State,
    team:^Kai_Team,   // the machine of the store, its teams and their servers: with the workspace, or alone in a launcher
    status:Kai_Workspace_Status,
    error:vcs.Error,  // Closed: why
    key:vcs.Key,      // this editor's identity in every session and commit
}

// The workspace of the project; nil when it has none open, or while a job
// with the team's server works on it (kai_jobs.odin).
kai_workspace :: proc(s:^Session) -> ^vcs.Workspace {
    if s.kai==nil || s.kai.state==nil || kai_job_holds_project(s) {return nil}
    return &s.kai.state.project.workspace
}

@(private)
kai_types :: proc(s:^Session) -> ^asset.Types {
    if s.app==nil || s.app.assets==nil {return nil}
    return &s.app.assets.types
}

// Opens the workspace of the project: once per project, with the machine's
// store. A project without one keeps no history until kai_enable makes it
// (Missing). A guest of a session opens none, nor does a run that ends by
// itself after a count of frames (a check of a build, a capture): only an
// editor that someone drives records history.
kai_open :: proc(s:^Session) {
    k:=s.kai
    if k==nil || k.status!=.Untried || !s.has_project || s.store.root=="" || s.frames>0 {return}
    // A project without a workspace makes nothing of Kai, not even this machine's identity.
    if !ka.project_exists(s.project_root) {
        k.status,k.error=.Closed,.Missing
        return
    }
    if identity,e:=ka.identity_load(&s.store);e==.None {k.key=identity.key}
    if e:=kai_attach(s,false);e!=.None {
        log.warnf("the Kai workspace of %s does not open: %s",s.project_root,ka.error_said(e))
    }
}

// Makes the project a Kai workspace whose first commit holds its files, and
// opens it. reset: a workspace of another store gives way to a new history
// here. "" or why it could not.
kai_enable :: proc(s:^Session,reset:=false) -> string {
    k:=s.kai
    if live_guest(s) {return "Only the host manages the shared project"}
    if k==nil || !s.has_project {return "The editor has no project"}
    if k.state!=nil {return "The project already uses Kai"}
    if s.store.root=="" {return kai_missing(s)}
    if st:=collab_state(s);st!=nil && st.role==.Guest && st.phase!=.Ended {return kai_missing(s)}
    if why:=kai_nested(s.project_root);why!="" {return why}
    if reset && k.error==.Other_Store {
        if !ka.project_forget(s.project_root) {return "The Kai workspace of the other store could not be removed"}
        log.infof("%s leaves the Kai workspace of another store for a new history",s.project_root)
    }
    if ka.project_exists(s.project_root) {return "The project already has a Kai workspace: it opens with the project"}
    if identity,e:=ka.identity_load(&s.store);e==.None {k.key=identity.key}
    if e:=kai_attach(s,true);e!=.None {
        at:=vcs.Workspace{root=s.project_root}
        return fmt.tprintf("The Kai workspace of the project could not be made: %s",ka.workspace_why(&at,e))
    }
    log.infof("%s is a Kai workspace now: its files are its first commit",s.project_root)
    if text:=ka.gitignore_text(s.project_root);text!="" {notify(s,text)}
    return ""
}

// Why the folder at root is made no workspace: one is above it or inside it,
// and the files of one would be another's too. "" when none is.
@(private)
kai_nested :: proc(root:string) -> string {
    if above:=ka.workspace_over(root);above!="" {return fmt.tprintf("%s is inside the Kai workspace at %s: move the project out of it",root,above)}
    at:=vcs.Workspace{root=root}
    folders:=make([dynamic]string,context.temp_allocator)
    if e:=vcs.others_within(&at,&folders);e!=.None {return fmt.tprintf("The folders of %s could not be read: %s",root,ka.workspace_why(&at,e))}
    for folder in folders {
        if folder!="" && ka.project_exists(project.path(root,folder,allocator=context.temp_allocator)) {return fmt.tprintf("%s holds the Kai workspace %s: move that one out of it",root,folder)}
    }
    return ""
}

// Opens the workspace at the project's root, or makes it first with create,
// and starts watching its files.
@(private)
kai_attach :: proc(s:^Session,create:bool) -> vcs.Error {
    k:=s.kai
    st:=new(Kai_State)
    if st==nil {
        k.status,k.error=.Closed,.Out_Of_Memory
        return .Out_Of_Memory
    }
    e:vcs.Error
    if create {
        e=ka.project_create(&st.project,s.project_root,&s.store,kai_types(s))
    } else {
        e=ka.project_open(&st.project,s.project_root,&s.store,kai_types(s))
    }
    if e!=.None {
        free(st)
        k.status,k.error=.Closed,e
        return e
    }
    k.status,k.error=.Open,.None
    k.state=st
    if s.edits!=nil {st.seen_state,st.seen_epoch=s.edits.serial,s.edits.epoch}
    if s.app!=nil && s.app.platform!=nil {
        st.watching=host.app_watch_project(s.app,s.project_root,s,kai_project_events)
        if !st.watching {log.warnf("the files of %s are not watched: a snapshot reads the whole folder",s.project_root)}
    }
    kai_team_open(s)
    kai_read(s)
    return .None
}

kai_close :: proc(s:^Session) {
    k:=s.kai
    if k==nil {return}
    kai_team_close(s)
    // The next project is tried again.
    k.status,k.error=.Untried,.None
    if k.state==nil {return}
    st:=k.state
    kai_detail_close(st)
    ka.project_close(&st.project)
    vmem.arena_destroy(&st.arena)
    vmem.arena_destroy(&st.changed_arena)
    delete(st.unfolded)
    delete(st.picks)
    kai_checks_reset(st,false)
    delete(st.toggled)
    delete(st.here)
    for path in st.merges {delete(path)}
    delete(st.merges)
    for path in st.touched_paths {delete(path)}
    delete(st.touched_paths)
    free(st)
    k.state=nil
}

// A file of the project changed, by its absolute path: the next snapshot
// stats it. Outside the project, or not tracked, it is nothing to Kai.
kai_touched :: proc(s:^Session,file:string) {
    w:=kai_workspace(s)
    if w==nil || file=="" {return}
    relative:=history.file_relative(s.project_root,file)
    if relative==file || vcs.structural(relative) {return}
    kai_touched_relative(s,relative)
    st:=s.kai.state
    if s.kai.team==nil || s.kai.team.view.link.repo=={} {return}
    for path in st.touched_paths {if path==relative {return}}
    if path,e:=strings.clone(relative);e==nil {append(&st.touched_paths,path)}
}

@(private)
kai_touched_relative :: proc(s:^Session,relative:string) {
    st:=s.kai.state
    paths:=[1]string{relative}
    // The watch sees every change: what it misses (untracked) makes the next snapshot a scan, which stays.
    vcs.workspace_touched(&st.project.workspace,paths[:],st.watching)
    st.touched,st.touched_at=true,platform.clock_seconds()
}

@(private)
kai_project_events :: proc(user:rawptr,events:[]platform.Watch_Event,overflow:bool) {
    s:=(^Session)(user)
    st:=s.kai.state
    if st==nil {return}
    if kai_job_holds_project(s) {st.rescan||=overflow || len(events)>0;return}
    if overflow || st.rescan {
        vcs.workspace_touched(&st.project.workspace,nil,false)
        st.touched,st.touched_at,st.rescan=true,platform.clock_seconds(),false
        return
    }
    for e in events {if !vcs.structural(e.path) {kai_touched_relative(s,e.path)}}
}

// What runs between frames: the watch of the folder, the authors of the steps
// since, and a snapshot once the files are quiet.
kai_poll :: proc(s:^Session) {
    kai_open(s)
    kai_team_poll(s)
    if s.kai==nil {return}
    st:=s.kai.state
    if st==nil {return}
    if st.watching {host.app_watch_project_poll(s.app,KAI_WATCH_BUDGET)}
    if kai_workspace(s)==nil {return}
    kai_authors_follow(s)
    if st.retry_at>0 && platform.clock_seconds()>=st.retry_at && !kai_request_busy(s) {
        st.retry_at=0
        kai_lock_apart(s,st,st.view.files)
    }
    if !st.touched || platform.clock_seconds()-st.touched_at<KAI_QUIET || !kai_files_settled(s) {return}
    // A snapshot the files refuse is said once, until one goes through: the tab shows what was recorded last.
    message:=kai_snapshot(s)
    if message!="" && !st.refused {notify(s,fmt.tprintf("Kai records nothing: %s",message))}
    st.refused=message!=""
}

// Whether what the editor holds is on disk: no gesture open, no file held, no game playing.
@(private)
kai_files_settled :: proc(s:^Session) -> bool {
    if playing(s) {return false}
    if s.edits!=nil && (s.edits.open || s.edits.commit || s.edits.preview) {return false}
    if r:=files_registry(s);r!=nil && len(r.memory)>0 {return false}
    return true
}

// The steps recorded since it last looked, each its author: an agent's turn
// is recorded in the commit; a step of the user or of the API is this editor's.
@(private)
kai_authors_follow :: proc(s:^Session) {
    st:=s.kai.state
    q:=s.kai_authorship
    if q==nil {return}
    if edits:=s.edits;edits!=nil {
        if edits.epoch!=st.seen_epoch {st.seen_epoch,st.seen_state=edits.epoch,0}
        if edits.serial!=st.seen_state {
            for &step in edits.steps[:edits.cursor] {
                if step.state>st.seen_state {kai_author_push(q,step.author)}
            }
            st.seen_state=edits.serial
        }
    }
}

@(private)
kai_author_push :: proc(q:^Kai_Authorship,author:history.Edit_Author) {
    if author==history.EDIT_AUTHOR_USER || author==history.EDIT_AUTHOR_API {return}
    core.push(&q.queue,Kai_Author(Kai_Turn_Task(author)))
}

// An editor of a session changed the project: the host records it as a coauthor.
kai_coauthor :: proc(s:^Session,key:vcs.Key) {
    if s.kai_authorship==nil || key==({}) || s.kai==nil || key==s.kai.key {return}
    core.push(&s.kai_authorship.queue,Kai_Author(Kai_Coauthor(key)))
}

// Records the files as they are as the working copy, with the authors since
// the last time. "" or why it could not.
kai_snapshot :: proc(s:^Session) -> string {
    w:=kai_workspace(s)
    if w==nil {return kai_missing(s)}
    st:=s.kai.state
    st.touched=false
    kai_authors_follow(s)
    authors:=core.take(&s.kai_authorship.queue)
    keys:=make([dynamic]vcs.Key,0,len(authors),context.temp_allocator)
    turns:=make([dynamic]vcs.Attachment,0,len(authors),context.temp_allocator)
    for a in authors {
        switch author in a {
        case Kai_Coauthor: append(&keys,vcs.Key(author))
        case Kai_Turn_Task:
            turn:=Kai_Turn{version=KAI_TURN_VERSION,task=u64(author)}
            if address,pe:=store.put(w.repo.s,([^]u8)(&turn)[:size_of(turn)]);pe==.None {append(&turns,vcs.Attachment{KAI_TURN,address})}
        }
    }
    _,e:=ka.snapshot_authored(w,keys[:],turns[:])
    kai_read(s)
    if e!=.None {return ka.workspace_why(w,e)}
    for path in st.touched_paths {
        if m,known:=&st.merges[path];known {
            if holder:=kai_locked_by(s,path);!m.edited && holder!="" {
                notify(s,fmt.tprintf("%s is locked by %s",path,holder))
            }
            m.edited=true
        }
        delete(path)
    }
    clear(&st.touched_paths)
    return ""
}

// Why there is no workspace to work with.
kai_missing :: proc(s:^Session) -> string {
    if !s.has_project {return "The editor has no project"}
    if s.store.root=="" {return "The editor has no store, where Kai keeps the commits: start it with --store <folder>"}
    if st:=collab_state(s);st!=nil && st.role==.Guest && st.phase!=.Ended {return "A guest of a session keeps no changes: its host records them"}
    if kai_job_holds_project(s) {
        doing:=KAI_JOB_DOING
        return fmt.tprintf("%s with the team's server: the workspace is the job's until it ends (kai.job says how far it is, kai.cancel stops it)",doing[s.kai.team.job.kind])
    }
    if k:=s.kai;k!=nil && k.status==.Closed {
        if k.error==.Missing {return "The project does not use version control: kai.init, or Enable Kai in the Kai tab, makes it a Kai workspace"}
        return fmt.tprintf("The Kai workspace of the project does not open: %s",ka.error_said(k.error))
    }
    return "The Kai workspace of the project is not open"
}

// Files Kai wrote are read again where they are loaded; the document in
// front whose file went closes.
@(private)
kai_wrote :: proc(s:^Session,relative:[]string) {
    if len(relative)==0 || s.app==nil {return}
    files:=make([dynamic]string,0,len(relative),context.temp_allocator)
    for path in relative {append(&files,project.path(s.project_root,path,allocator=context.temp_allocator))}
    if s.app.assets!=nil {
        assets_wrote(s,..files[:])
        for file in files {
            if inside,found:=asset.registry_relative(&s.app.assets.registry,file);found {host.app_asset_changed(s.app,inside)}
        }
    }
    for file in files {
        if strings.has_suffix(file,".slang") && s.build!=nil {programs_publish_request(s)}
    }
    if s.document!=nil {
        if open:=document_file(s.document);open!="" && !os.exists(open) {
            for file in files {
                if project.path_same(file,open) {document_close_active(s);break}
            }
        }
    }
}

// Before an operation: what the editor holds is written and recorded.
@(private)
kai_prepare :: proc(s:^Session) -> (w:^vcs.Workspace,message:string) {
    w=kai_workspace(s)
    if w==nil {return nil,kai_missing(s)}
    if playing(s) {return nil,"Stop the game first"}
    files_flush(s,true)
    if !kai_files_settled(s) {return nil,"Finish the edit that is open first"}
    if message=kai_snapshot(s);message!="" {return nil,message}
    return w,""
}

@(private)
kai_finish :: proc(s:^Session,e:vcs.Error,changed:[]string) -> string {
    kai_wrote(s,changed)
    kai_read(s)
    // A commit it made goes up to the team's server by itself.
    if t:=s.kai.team;t!=nil && e==.None {kai_watch_backup_ask(&t.watch)}
    if e!=.None {return ka.workspace_why(kai_workspace(s),e)}
    return ""
}

// Switches to the branch or commit name says (ka.switch_plan). When this
// machine lacks files of it a job brings them from the team's server first and
// then switches: started says so. invalid: the message says what is wrong with
// the name.
kai_switch :: proc(s:^Session,name:string) -> (message:string,started,invalid:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    t:^remote.Machine
    if t,message=kai_team_of(s);t==nil {return}
    p:=&s.kai.state.project
    plan,refused:=ka.switch_plan(p,t,name)
    if refused!=.None {return strings.clone(t.why!=""?ka.said(t.why):ka.workspace_why(w,refused),context.temp_allocator),false,refused==.Invalid_Argument}
    working:=vcs.repo_working(&w.repo)
    for parent in plan.parents {
        if kai_here(s.kai.state,w,parent,working) {continue}
        message=kai_job_start(s,{kind=.Switch,parents=plan.parents,branch=plan.onto})
        return message,message=="",false
    }
    changed:=make([dynamic]string,context.temp_allocator)
    done,e:=ka.switch_to(p,t,plan,&changed)
    why:=ka.said(t.why)
    if message=kai_finish(s,e,changed[:]);e!=.None && why!="" {message=why}
    if message=="" && done.left!="" {notify(s,"Switched and saved your previous changes as a commit")}
    return
}

// Whether the file at path is checked in CHANGES: what Commit takes.
kai_checked :: proc(st:^Kai_State,path:string) -> bool {
    toggled:=false
    for p in st.toggled {if p==path {toggled=true;break}}
    return st.unchecked_all==toggled
}

// Checks or unchecks the file at path.
kai_check :: proc(st:^Kai_State,path:string,checked:bool) {
    if kai_checked(st,path)==checked {return}
    for p,k in st.toggled {
        if p!=path {continue}
        delete(p)
        unordered_remove(&st.toggled,k)
        return
    }
    append(&st.toggled,strings.clone(path))
}

// Every file checked, or none.
kai_checks_reset :: proc(st:^Kai_State,unchecked:bool) {
    for p in st.toggled {delete(p)}
    clear(&st.toggled)
    st.unchecked_all=unchecked
}

// Commits the working commit with the files checked in CHANGES (kai_commit):
// with some unchecked, only the checked ones close and the others stay in the
// new working commit. The files are read again after the snapshot, so one
// that changed since the click goes by its own check. What it says, and
// whether it committed.
kai_commit_checked :: proc(s:^Session,description:string) -> (message:string,ok:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    st:=s.kai.state
    rows:=make([dynamic]ka.Changed,context.temp_allocator)
    if e:=ka.changes(w,vcs.repo_working(&w.repo),&rows,held=false);e!=.None {return kai_finish(s,e,nil),false}
    // A moved file goes with the path it left.
    picked:=make([dynamic]string,0,2*len(rows),context.temp_allocator)
    checked:=0
    for x in rows {
        if !kai_checked(st,x.path) {continue}
        checked+=1
        append(&picked,x.path)
        if x.from!="" {append(&picked,x.from)}
    }
    paths:[]string
    if checked<len(rows) {
        if checked==0 {return "No file is checked: check the files the commit takes",false}
        paths=picked[:]
    }
    message,_,ok=kai_commit(s,description,paths)
    if ok {kai_checks_reset(st,false)}
    return
}

// Commits the working commit (ka.commit) on this machine, described with
// description when given and with only the files under paths when given: it
// asks the server nothing, and the watch backs it up there after. What it
// says, the commit it closed and whether it committed.
kai_commit :: proc(s:^Session,description:string,paths:[]string) -> (message:string,revision:vcs.Revision,ok:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    t:^remote.Machine
    if t,message=kai_team_of(s);t==nil {return}
    changed:=make([dynamic]string,context.temp_allocator)
    e:vcs.Error
    revision,e=ka.commit(&s.kai.state.project,t,description,paths,&changed)
    why:=ka.said(t.why)
    if message=kai_finish(s,e,changed[:]);e!=.None {return why!=""?why:message,{},false}
    c,_:=vcs.commit_get(w.repo.s,revision,context.temp_allocator)
    return ka.committed_text(&s.kai.state.project,t,kai_title(c.description)),revision,true
}

// Forgets which commits of the log have their files here: a job with the
// team's server brought some.
kai_here_forget :: proc(st:^Kai_State) {clear(&st.here)}

// Whether the files of revision are on this machine, asked once per commit
// against those of the working copy, which are.
@(private)
kai_here :: proc(st:^Kai_State,w:^vcs.Workspace,revision,working:vcs.Revision) -> bool {
    if revision==working {return true}
    if here,known:=st.here[revision];known {return here}
    held:=[1]vcs.Revision{working}
    lacking,e:=remote.files_lacking(w.repo.s,revision,held[:],w.state.only[:],w.obliterated)
    here:=e==.None && len(lacking)==0
    st.here[revision]=here
    return here
}

// Splits the commit text names by paths: the first keeps the commit with the
// picked files and description when given, the second the rest. invalid: the
// message says which argument was wrong.
kai_split :: proc(s:^Session,commit:string,paths:[]string,description:string) -> (first,second:vcs.Revision,message:string,invalid:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    text:Maybe(string)
    if description!="" {text=description}
    t:^remote.Machine
    if t,message=kai_team_of(s);t==nil {return}
    refused:string
    e:vcs.Error
    first,second,e=ka.split(&s.kai.state.project,t,commit,paths,text,&refused)
    message=kai_finish(s,e,nil)
    if e==.Invalid_Argument && refused!="" {message,invalid=refused,true}
    return
}

// Describes the commit text names again (ka.describe): one no shared branch holds.
kai_describe :: proc(s:^Session,commit,description:string) -> (described:vcs.Revision,message:string) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    t:^remote.Machine
    if t,message=kai_team_of(s);t==nil {return}
    e:vcs.Error
    described,e=ka.describe(&s.kai.state.project,t,commit,description)
    why:=ka.said(t.why)
    if message=kai_finish(s,e,nil);e!=.None && why!="" {message=why}
    return
}

// Adds the changes of the working copy to the last commit (ka.amend).
kai_amend :: proc(s:^Session,description:string) -> (amended:vcs.Revision,message:string) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    t:^remote.Machine
    if t,message=kai_team_of(s);t==nil {return}
    e:vcs.Error
    amended,e=ka.amend(&s.kai.state.project,t,description)
    why:=ka.said(t.why)
    if message=kai_finish(s,e,nil);e!=.None && why!="" {message=why}
    return
}

// Takes the commit text names out of the log (ka.drop); said: what it did.
kai_drop :: proc(s:^Session,commit:string) -> (said,message:string) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    t:^remote.Machine
    if t,message=kai_team_of(s);t==nil {return}
    changed:=make([dynamic]string,context.temp_allocator)
    e:vcs.Error
    said,e=ka.drop(&s.kai.state.project,t,commit,&changed)
    why:=ka.said(t.why)
    if message=kai_finish(s,e,changed[:]);e!=.None && why!="" {message=why}
    return
}

// Takes back the newest steps operations, or with to every one since the
// operation it names (ka.undo); redo does again what undos took back
// (ka.redo). What it did, and "" or why it did not.
kai_undo :: proc(s:^Session,steps:int,to:string,redo:=false) -> (done:ka.Undone,message:string) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    changed:=make([dynamic]string,context.temp_allocator)
    e:vcs.Error
    if redo {
        done,e=ka.redo(w,steps,&changed)
    } else {
        t,_:=kai_team_of(s)
        done,e=ka.undo(w,t,steps,to,&changed)
    }
    if message=kai_finish(s,e,changed[:]);e!=.None {message=ka.undo_why(w,e,redo)}
    return
}

// Gives the working copy the files of from, or only those at and under
// paths. When this machine lacks files of from a job brings them first and
// then restores: started says so. invalid: the message says which path was wrong.
kai_restore :: proc(s:^Session,from:vcs.Revision,paths:[]string) -> (message:string,started,invalid:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    if !kai_here(s.kai.state,w,from,vcs.repo_working(&w.repo)) {
        message=kai_job_start(s,{kind=.Restore,revision=from,paths=paths})
        return message,message=="",false
    }
    changed:=make([dynamic]string,context.temp_allocator)
    refused:string
    e:=ka.restore(w,from,paths,&changed,&refused)
    if e==.None {kai_restored(s,changed[:])}
    message=kai_finish(s,e,changed[:])
    if refused!="" {message,invalid=refused,true}
    return
}

// Makes the branch name at the current commit and goes onto it
// (ka.branch_new). invalid: the name was refused. What else is done to a
// branch asks the team's server or writes a folder, so it is a job
// (Kai_Job_Kind.Branch_Open and after).
kai_branch :: proc(s:^Session,name:string) -> (message:string,invalid:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    t:^remote.Machine
    if t,message=kai_team_of(s);t==nil {return}
    e:=ka.branch_new(&s.kai.state.project,t,name)
    why:=ka.said(t.why)
    if message=kai_finish(s,e,nil);e!=.None && why!="" {message=why}
    return message,e==.Invalid_Argument
}

// Keeps the branch name of this machine when main takes it in, or no longer
// (ka.branch_protect). invalid: the name was refused.
kai_branch_protect :: proc(s:^Session,name:string,on:bool) -> (message:string,invalid:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    t:^remote.Machine
    if t,message=kai_team_of(s);t==nil {return}
    e:=ka.branch_protect(&s.kai.state.project,t,name,on)
    why:=ka.said(t.why)
    if message=kai_finish(s,e,nil);e!=.None && why!="" {message=why}
    return message,e==.Invalid_Argument
}

// Settles what ask says and lists into out what is in conflict after it
// (ka.resolve, as mirai kai resolve does): what it settles is written and
// recorded. invalid: the message says what was asked wrong.
kai_resolve :: proc(s:^Session,ask:ka.Resolve,out:^[dynamic]ka.Conflict_View=nil,allocator:=context.temp_allocator) -> (resolved:int,message:string,invalid:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    changed:=make([dynamic]string,0,len(w.state.conflicts),context.temp_allocator)
    for m in w.state.conflicts {
        if ask.all || m.path==ask.file {append(&changed,strings.clone(m.path,context.temp_allocator))}
    }
    list:=make([dynamic]ka.Conflict_View,context.temp_allocator)
    why:string
    e:vcs.Error
    resolved,e=ka.resolve(w,kai_types(s),ask,out!=nil?out:&list,&why,allocator)
    message=kai_finish(s,e,changed[:])
    if why!="" {message=why}
    return resolved,message,e==.Invalid_Argument
}

// Shows the fields in conflict of a file; "" folds it.
kai_unfold :: proc(s:^Session,path:string) {
    st:=s.kai.state
    if st==nil {return}
    delete(st.unfolded)
    st.unfolded=strings.clone(path)
    clear(&st.picks)
    kai_read(s)
}

// The files the commit at revision wrote (ka.changes), in a.
@(private)
kai_changed :: proc(w:^vcs.Workspace,revision:vcs.Revision,a:=context.allocator) -> (files:[]Kai_File,ok:bool) {
    rows:=make([dynamic]ka.Changed,context.temp_allocator)
    if ka.changes(w,revision,&rows,a,false)!=.None {return}
    e:mem.Allocator_Error
    if files,e=make([]Kai_File,len(rows),a);e!=nil {return}
    for x,i in rows {files[i]={path=x.path,mark=x.mark,from=x.from,changed=true}}
    return files,true
}

// What the working commit changed from its parents, kept until it is another.
@(private)
kai_changed_read :: proc(st:^Kai_State,w:^vcs.Workspace,working:vcs.Revision) {
    vmem.arena_destroy(&st.changed_arena)
    st.changed,st.changed_of=nil,{}
    if vmem.arena_init_growing(&st.changed_arena)!=nil {return}
    a:=vmem.arena_allocator(&st.changed_arena)
    if changed,ok:=kai_changed(w,working,a);ok {st.changed,st.changed_of=changed,working}
}

// A restore can finish before the acquisition or another server request.
kai_restored :: proc(s:^Session,changed:[]string) {
    st:=s.kai.state
    for path in changed {
        _,mine:=kai_lock_of(s,path)
        m,known:=st.merges[path]
        if !mine && m.state!=.Asked && m.state!=.Held {continue}
        if !known {
            key,e:=strings.clone(path)
            if e!=nil {continue}
            st.merges[key]={state=.Held}
        }
        if pending,ok:=&st.merges[path];ok {pending.release=true}
    }
}

kai_lock_retry :: proc(st:^Kai_State) {
    st.retry_at=0
    for _,&m in st.merges {
        if m.state==.Stale || m.state==.Retry {m.state=.Apart}
    }
}

@(private)
kai_lock_apart :: proc(s:^Session,st:^Kai_State,files:[]Kai_File) {
    t:=s.kai.team
    if t==nil || t.status==.Closed || t.view.link.repo=={} {return}
    w:=&st.project.workspace
    waiting:=kai_request_busy(s)
    release:=make([dynamic]string,context.temp_allocator)
    for path,&m in st.merges {
        listed:=false
        for f in files {if f.path==path {listed=true;break}}
        if !listed {
            m.edited,m.keep=false,false
            if m.state!=.Merges && m.state!=.Asked {m.state=.Apart}
        }
        if !m.release || st.retry_at>0 {continue}
        if waiting {
            if t.request.ticket!=0 {st.retry_at=platform.clock_seconds()+1}
            continue
        }
        if _,mine:=kai_lock_of(s,path);!mine {
            if !t.view.locks_stale {m.release=false}
            continue
        }
        main,ok:=remote.machine_branch(&t.machine,t.view.link.repo,vcs.BRANCH_DEFAULT)
        if !ok {continue}
        base,known:=client.lock_base(w.repo.s,&w.repo.graph,vcs.repo_working(&w.repo),main,path)
        entry,e:=vcs.tree_entry(w.repo.s,w.state.tree,path)
        if !known || e!=.None {continue}
        if entry.address==base {append(&release,path)} else {m.release=false}
    }
    if len(release)>0 {
        if why:=kai_request_start(s,{kind=.Unlock,paths=release[:],edited=true},0);why!="" {
            notify(s,why)
            st.retry_at=platform.clock_seconds()+5
        }
        return
    }
    paths:=make([dynamic]string,context.temp_allocator)
    for f in files {
        if f.mark=='D' || f.mark=='C' {continue}
        if _,known:=st.merges[f.path];!known {
            key,e:=strings.clone(f.path)
            if e!=nil {continue}
            st.merges[key]={state=ka.unmergeable(&st.project,f.path)?.Apart:.Merges}
        }
        m:=&st.merges[f.path]
        if m.state==.Merges || m.state==.Asked {continue}
        if f.locked {m.state=.Held;continue}
        if f.locked_by!="" {
            if !t.view.locks_stale && kai_locked_by(s,f.path)!="" {m.state=.Blocked}
            continue
        } else if m.state==.Blocked || m.state==.Held {
            m.state=.Apart
        }
        if m.state==.Retry && st.retry_at==0 {m.state=.Apart}
        if m.state==.Apart {append(&paths,f.path)}
    }
    if len(paths)==0 {return}
    if waiting || t.view.server.state==.Offline {
        if st.retry_at==0 && (!waiting || t.request.ticket!=0) {
            st.retry_at=platform.clock_seconds()+5
        }
        return
    }
    if why:=kai_request_start(s,{kind=.Lock,paths=paths[:],edited=true},0);why!="" {
        notify(s,why)
        st.retry_at=platform.clock_seconds()+5
        return
    }
    for path in paths {if m,ok:=&st.merges[path];ok {m.state=.Asked}}
}

kai_locked_by :: proc(s:^Session,path:string) -> string {
    if s.kai==nil || s.kai.team==nil {return ""}
    for l in s.kai.team.view.locks {
        if !l.mine && !l.protected && vcs.path_under(path,l.path) {return l.holder}
    }
    return ""
}

kai_hex_id :: proc(text:string) -> bool {
    if len(text)!=ka.COMMIT_TEXT && len(text)!=8 && len(text)!=64 {return false}
    for c in text {if !(c>='0' && c<='9' || c>='a' && c<='f') {return false}}
    return true
}

// Kai command errors may name more than one commit. Keep their full IDs for
// RPC and substitute the titles of the commits in the editor's history.
kai_display_message :: proc(st:^Kai_State,message:string) -> string {
    if st==nil || message=="" {return message}
    result:=strings.builder_make(context.temp_allocator)
    start:=0
    for i:=0;i<len(message); {
        end:=i
        for end<len(message) {
            c:=message[end]
            if !(c>='a' && c<='f' || c>='0' && c<='9') {break}
            end+=1
        }
        if end-i==ka.COMMIT_TEXT || end-i==2*size_of(vcs.Revision) {
            token:=message[i:end]
            title:="the selected revision"
            for &row in st.view.rows {
                if token==row.id || len(token)>ka.COMMIT_TEXT && token==ka.hex(row.revision[:]) {
                    title=row.title
                    break
                }
            }
            strings.write_string(&result,message[start:i])
            strings.write_string(&result,title)
            start=end
        }
        i=end+1
    }
    if start==0 {return message}
    strings.write_string(&result,message[start:])
    return strings.to_string(result)
}

kai_title :: proc(description:string) -> string {
    text:=strings.trim_space(description)
    if cut:=strings.index_byte(text,'\n');cut>=0 {text=text[:cut]}
    if text=="" {return "Untitled commit"}
    for prefix in ([3]string{"Merge commit ","Revert: ","Revert: Merge commit "}) {
        if !strings.has_prefix(text,prefix) {continue}
        rest:=text[len(prefix):]
        if len(rest)<ka.COMMIT_TEXT {continue}
        if kai_hex_id(rest[:ka.COMMIT_TEXT]) {return prefix=="Merge commit "?"Merge":"Revert"}
    }
    return text
}

kai_person :: proc(author:string,a:=context.temp_allocator) -> string {
    if cut:=strings.index_byte(author,'@');cut>0 {return fmt.aprintf("@%s",author[:cut],allocator=a)}
    if strings.has_prefix(author,"@") {return author}
    if author!="" && !kai_hex_id(author) {return fmt.aprintf("@%s",author,allocator=a)}
    return "Unknown author"
}

kai_read :: proc(s:^Session) {
    w:=kai_workspace(s)
    if w==nil {return}
    st:=s.kai.state
    editor_ui_wake(s)
    if lost:=ka.branch_lost_text(w);lost!="" {notify(s,kai_display_message(st,lost))}
    if taken:=ka.branches_taken_text(w);taken!="" {notify(s,taken)}
    vmem.arena_destroy(&st.arena)
    st.view={}
    if vmem.arena_init_growing(&st.arena)!=nil {return}
    a:=vmem.arena_allocator(&st.arena)
    v:=&st.view
    r:=&w.repo
    working:=vcs.repo_working(r)
    if c,e:=vcs.commit_get(r.s,working,a);e==.None {
        v.commit=ka.commit_text(c.id,a)
        v.branch=strings.clone(ka.branch_current(w),a)
        v.description=c.description
        if len(c.parents)==1 {v.parent_revision=c.parents[0]}
    }
    if working!=st.changed_of {kai_changed_read(st,w,working)}
    // A conflict of a merge is in its parents' tree too: listed whether it changed or not.
    files:=make([dynamic]Kai_File,0,len(st.changed)+len(w.state.conflicts),a)
    unfolded:=false // the conflict unfolded is one still
    for m in w.state.conflicts {
        append(&files,Kai_File{path=strings.clone(m.path,a),mark='C'})
        unfolded||=m.path==st.unfolded
    }
    // A conflict an edit or another operation resolved folds.
    if !unfolded && st.unfolded!="" {
        delete(st.unfolded)
        st.unfolded=""
        clear(&st.picks)
    }
    conflicts:=len(files)
    for d in st.changed {
        listed:=false
        for &f in files[:conflicts] {
            if f.path==d.path {f.changed,listed=true,true;break}
        }
        if !listed {append(&files,d)}
    }
    for &f in files {
        holder,mine:=kai_lock_of(s,f.path)
        f.locked=mine
        if !mine {f.locked_by=strings.clone(holder,a)}
    }
    kai_lock_apart(s,st,files[:])
    if t:=s.kai.team;t!=nil && t.status!=.Closed {
        state:=ka.project_sync_state(&s.store,&t.machine,s.project_root)
        v.sync,v.shared,v.main_here=state.sync,strings.clone(state.branch,a),state.main_here
        text,tone,tip:=kai_sync_text(v.sync,v.shared,v.main_here)
        v.sync_text,v.sync_tone,v.sync_tip=text,tone,strings.clone(tip,a)
    }
    v.files=files[:]
    v.waiting,v.skipped=strings.clone(ka.said(w.waiting),a),strings.clone(ka.skipped_text(w),a)
    // A check of a file no longer listed goes.
    for k:=0;k<len(st.toggled); {
        listed:=false
        for f in v.files {if f.path==st.toggled[k] {listed=true;break}}
        if listed {k+=1;continue}
        delete(st.toggled[k])
        unordered_remove(&st.toggled,k)
    }
    branches:=make([dynamic]ka.Branch_View,a)
    ka.branches(w,&branches,a)
    v.branches=branches[:]
    rows:=make([dynamic]ka.Log_Row,context.temp_allocator)
    machine,_:=kai_team_of(s)
    extra:=make([dynamic]vcs.Revision,context.temp_allocator)
    append(&extra,working)
    if t:=s.kai.team;t!=nil {
        for b in t.view.shared {if b.here {append(&extra,b.target)}}
    }
    if ka.log(w,machine,KAI_LOG_ROWS,&rows,a,extra=extra[:])!=.None {
        clear(&rows)
        ka.log(w,machine,KAI_LOG_ROWS,&rows,a)
    }
    v.rows=make([]Kai_Row,len(rows),a)
    now:=time.now()
    for row,i in rows {
        x:=&v.rows[i]
        x.working,x.conflicts,x.revision=row.working,row.conflicts,row.revision
        x.here,x.parents=kai_here(st,w,row.revision,working),row.parents
        x.title=row.working?"Working copy":kai_title(row.commit.description)
        x.id=ka.commit_text(row.commit.id,a)
        who:=""
        if t:=s.kai.team;t!=nil {who=t.view.handles[row.commit.author]}
        if who=="" {who=kai_person(row.author,a)}
        if machine!=nil && row.commit.author==machine.identity.key {
            who=machine.handle!=""?fmt.aprintf("@%s",machine.handle,allocator=a):"You"
        }
        when_text:=row.working?"Now":projects_when(row.commit.written,now,nil)
        x.note=fmt.aprintf("%s · %s%s",who,when_text,x.here?"":" · on demand",allocator=a)
        names:=make([dynamic]string,a)
        for name in row.branches {append(&names,name)}
        if t:=s.kai.team;t!=nil {
            for b in t.view.shared {
                if b.target==row.revision && b.by=={} {
                    append(&names,fmt.aprintf("%s@remote",b.name,allocator=a))
                }
            }
        }
        x.tags=names[:]
    }
    st.lanes=kai_graph(v.rows,st.rails[:])
    if st.picked!={} {
        if picked,ok:=kai_changed(w,st.picked,a);ok {v.picked=picked} else {st.picked={}}
    }
    if target,e:=vcs.op_undo_target(r);e==.None {
        if op,oe:=vcs.op_get(r.s,target,a);oe==.None {v.operation=op.description}
    }
    _,redo:=vcs.op_redo_target(r)
    v.redo=redo==.None
    if st.unfolded!="" {
        fields:=make([dynamic]ka.Field_Conflict,a)
        is_asset:=false
        if types:=kai_types(s);types!=nil {is_asset,_=ka.conflict_fields(w,types,st.unfolded,&fields,a)}
        v.fields,v.whole=fields[:],!is_asset
        resize(&st.picks,len(fields))
    }
}

// Resolve mounts only when the context menu opens. Badges use the cached
// registry-relative path recorded with the watch update.
kai_asset_path :: proc(s:^Session,path:string) -> string {
    full:=asset.registry_file_path(&s.app.assets.registry,path,context.temp_allocator)
    relative:=history.file_relative(s.project_root,full)
    return relative!=full?relative:""
}

kai_asset_lockable :: proc(s:^Session,path:string) -> bool {
    if kai_workspace(s)==nil || s.kai.team==nil || s.kai.team.view.link.repo=={} {return false}
    relative:=kai_asset_path(s,path)
    return relative!="" && ka.unmergeable(&s.kai.state.project,relative)
}
