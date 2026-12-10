package editor

import "core:fmt"
import "core:log"
import "core:mem"
import vmem "core:mem/virtual"
import "core:os"
import "core:strings"
import "mirai:asset"
import ka "mirai:cook/kai"
import "mirai:core"
import "mirai:editor/history"
import "mirai:host"
import vcs "mirai:kai"
import "mirai:kai/remote"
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
KAI_LOG_ROWS :: 64        // changes the tab and kai.log show by default
KAI_DESCRIPTION_BYTES :: 1024

// Who changed the working copy since the last snapshot: an editor of a
// session the host applied, by its key, or an agent's turn, by its task.
Kai_Coauthor :: distinct vcs.Key
Kai_Turn_Task :: distinct u64
Kai_Author :: union {Kai_Coauthor,Kai_Turn_Task}

// What a change attaches for an agent's turn: a Kai_Turn object. Kai carries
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

// How many agents' turns a change's attachments are.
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
    changed:bool, // by the working change: a conflict of its parents is listed but not
    locked_by:string, // person@device of another device that holds its lock in the org; "" none
    locked:bool,  // this device holds its lock
}

Kai_Row :: struct {
    change:string,
    description:string,
    bookmarks:string,
    working:bool,
    conflicts:u32,
    authors,turns:int,
    revision:vcs.Revision,
    here:bool,    // its files are on this machine; else a switch or a restore brings them first
}

// What the tab shows, in the arena.
Kai_View :: struct {
    change:string,        // of the working copy
    title:string,         // what the tab heads with: "@ " and the change
    description:string,
    parent_revision:vcs.Revision, // @- when the working change has a single parent
    files:[]Kai_File,     // what the working copy changed from its parents
    rows:[]Kai_Row,       // the log, newest first
    picked:[]Kai_File,    // what the change picked in the log did
    bookmarks:[]string,   // name and change, as the tab lists them
    operation:string,     // what Undo takes back next; "" nothing
    redo:bool,            // an undo stands that Redo takes back
    fields:[]ka.Field_Conflict, // of the conflict unfolded
    whole:bool,           // the conflict unfolded resolves whole: not an asset
    sync:ka.Workspace_Sync, // against the org's main, as its server said last
    main_here:bool,       // behind main: its files are on this machine, so a pull needs no server
}

Kai_State :: struct {
    project:ka.Project,
    watch:platform.Watch,
    watching:bool,
    touched:bool,          // files changed since the last snapshot
    touched_at:f64,
    refused:bool,          // the last snapshot between frames failed, and the user was told
    seen_state,seen_epoch:u64, // of the history of the scene, whose steps after are authors
    arena:vmem.Arena,
    view:Kai_View,
    changed:[]Kai_File,      // what the working change changed from its parents, read once per change
    changed_of:vcs.Revision, // the working change of changed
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
    width:f32,             // of the tab this frame: what its rows of buttons lay out in
    picked:vcs.Revision,   // the change of the log whose files show
    detail:Kai_Detail,     // a file of a change, open in the tab
    tab:Kai_Tab,
    here:map[vcs.Revision]bool, // whether the files of a change of the log are on this machine, by change
    merges:map[string]Kai_Merge, // by path the working copy changed, its key in the heap: asked of the drivers once
}

// Whether the drivers merge a file the working copy changed.
Kai_Merge :: enum u8 {
    Merges,
    Apart, // none does: it is locked once edited
    Asked, // none does, and its lock was asked while it stays changed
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
    team:^Kai_Team,   // the machine of the store, its orgs and their servers: with the workspace, or alone in a launcher
    status:Kai_Workspace_Status,
    error:vcs.Error,  // Closed: why
    key:vcs.Key,      // this editor's identity in every session and change
    asked:u64,        // the requests calls of the API asked so far: the ticket of the last
}

// The workspace of the project; nil when it has none open, or while a job
// with the org's server works on it (kai_jobs.odin).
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
        log.warnf("the Kai workspace of %s does not open: %s",s.project_root,vcs.error_text(e))
    }
}

// Makes the project a Kai workspace whose first change holds its files, and
// opens it. reset: a workspace of another store gives way to a new history
// here. "" or why it could not.
kai_enable :: proc(s:^Session,reset:=false) -> string {
    k:=s.kai
    if k==nil || !s.has_project {return "The editor has no project"}
    if k.state!=nil {return "The project already uses Kai"}
    if s.store.root=="" {return kai_missing(s)}
    if st:=collab_state(s);st!=nil && st.role==.Guest && st.phase!=.Ended {return kai_missing(s)}
    if reset && k.error==.Other_Store {
        if !ka.project_forget(s.project_root) {return "The Kai workspace of the other store could not be removed"}
        log.infof("%s leaves the Kai workspace of another store for a new history",s.project_root)
    }
    if ka.project_exists(s.project_root) {return "The project already has a Kai workspace: it opens with the project"}
    if identity,e:=ka.identity_load(&s.store);e==.None {k.key=identity.key}
    if e:=kai_attach(s,true);e!=.None {
        at:=vcs.Workspace{root=s.project_root}
        return fmt.tprintf("The Kai workspace of the project could not be made: %s",vcs.workspace_why(&at,e))
    }
    log.infof("%s is a Kai workspace now: its files are its first change",s.project_root)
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
        if watch,error:=platform.watch_create(s.app.platform,{path=s.project_root,recursive=true,file_capacity=1<<16});error==.None {
            st.watch,st.watching=watch,true
        } else {
            log.warnf("the files of %s are not watched (%v): a snapshot reads the whole folder",s.project_root,error)
        }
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
    if st.watching && s.app!=nil && s.app.platform!=nil {platform.watch_destroy(s.app.platform,st.watch)}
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
}

@(private)
kai_touched_relative :: proc(s:^Session,relative:string) {
    st:=s.kai.state
    paths:=[1]string{relative}
    // The watch sees every change: what it misses (untracked) makes the next snapshot a scan, which stays.
    vcs.workspace_touched(&st.project.workspace,paths[:],st.watching)
    st.touched,st.touched_at=true,platform.clock_seconds()
}

// What runs between frames: the watch of the folder, the authors of the steps
// since, and a snapshot once the files are quiet.
kai_poll :: proc(s:^Session) {
    kai_open(s)
    kai_team_poll(s)
    w:=kai_workspace(s)
    if w==nil {return}
    st:=s.kai.state
    if st.watching {
        events:[64]platform.Watch_Event
        count,_:=platform.watch_poll(s.app.platform,st.watch,KAI_WATCH_BUDGET,events[:])
        for e in events[:count] {
            if !vcs.structural(e.path) {kai_touched_relative(s,e.path)}
        }
        if platform.watch_stats(s.app.platform,st.watch).untracked>0 {
            vcs.workspace_touched(w,nil,false)
            st.touched,st.touched_at=true,platform.clock_seconds()
        }
    }
    kai_authors_follow(s)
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
// is recorded in the change; a step of the user or of the API is this editor's.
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
    if e!=.None {return vcs.workspace_why(w,e)}
    return ""
}

// Why there is no workspace to work with.
kai_missing :: proc(s:^Session) -> string {
    if !s.has_project {return "The editor has no project"}
    if s.store.root=="" {return "The editor has no store, where Kai keeps the changes: start it with --store <folder>"}
    if st:=collab_state(s);st!=nil && st.role==.Guest && st.phase!=.Ended && !st.switching {return "A guest of a session keeps no changes: its host records them"}
    if kai_job_holds_project(s) {
        doing:=KAI_JOB_DOING
        return fmt.tprintf("%s with the org's server: the workspace is the job's until it ends (kai.job says how far it is, kai.cancel stops it)",doing[s.kai.team.job.kind])
    }
    if k:=s.kai;k!=nil && k.status==.Closed {
        if k.error==.Missing {return "The project does not use version control: kai.init, or Enable Kai in the Kai tab, makes it a Kai workspace"}
        return fmt.tprintf("The Kai workspace of the project does not open: %s",vcs.error_text(k.error))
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
    // A guest that switches to its host's revision keeps what the session gave it in memory.
    if st:=collab_state(s);st==nil || st.role!=.Guest || !st.switching {
        files_flush(s,true)
        if !kai_files_settled(s) {return nil,"Finish the edit that is open first"}
    }
    if message=kai_snapshot(s);message!="" {return nil,message}
    return w,""
}

@(private)
kai_finish :: proc(s:^Session,e:vcs.Error,changed:[]string) -> string {
    kai_wrote(s,changed)
    kai_read(s)
    // A commit it made goes up to the org's server by itself.
    if t:=s.kai.team;t!=nil && e==.None {kai_watch_backup_ask(&t.watch)}
    if e!=.None {return vcs.workspace_why(kai_workspace(s),e)}
    return ""
}

// Stands the working copy on a new change over parents, whose trees merge
// (ka.switch_to). When this machine lacks files of a parent a job brings them
// from the org's server first and then switches: started says so.
kai_switch :: proc(s:^Session,parents:[]vcs.Revision,description:string) -> (message:string,started:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    t:^remote.Team
    if t,message=kai_team_of(s);t==nil {return}
    if len(parents)>vcs.PARENTS_MAX {return "A change merges fewer changes than that",false}
    working:=vcs.repo_working(&w.repo)
    for parent in parents {
        if kai_here(s.kai.state,w,parent,working) {continue}
        message=kai_job_start(s,{kind=.Switch,parents=parents,description=description})
        return message,message==""
    }
    changed:=make([dynamic]string,context.temp_allocator)
    _,e:=ka.switch_to(&s.kai.state.project,t,parents,description,&changed)
    why:=t.why
    if message=kai_finish(s,e,changed[:]);e!=.None && why!="" {message=why}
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

// Commits the working change with the files checked in CHANGES (kai_commit):
// with some unchecked, only the checked ones close and the others stay in the
// new working change. The files are read again after the snapshot, so one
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

// Commits the working change (ka.commit) on this machine, described with
// description when given and with only the files under paths when given: it
// asks the server nothing, and the watch backs it up there after. What it
// says, the change it closed and whether it committed.
kai_commit :: proc(s:^Session,description:string,paths:[]string) -> (message:string,revision:vcs.Revision,ok:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    t:^remote.Team
    if t,message=kai_team_of(s);t==nil {return}
    changed:=make([dynamic]string,context.temp_allocator)
    e:vcs.Error
    revision,e=ka.commit(&s.kai.state.project,t,description,paths,&changed)
    why:=t.why
    if message=kai_finish(s,e,changed[:]);e!=.None {return why!=""?why:message,{},false}
    c,_:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
    id:=ka.change_text(c.id)
    return ka.commit_text(&s.kai.state.project,t,id[:min(len(id),8)]),revision,true
}

// Forgets which changes of the log have their files here: a job with the
// org's server brought some.
kai_here_forget :: proc(st:^Kai_State) {clear(&st.here)}

// Whether the files of revision are on this machine, asked once per change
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

// Splits the change text names by paths: the first keeps the change with the
// picked files and description when given, the second the rest. invalid: the
// message says which argument was wrong.
kai_split :: proc(s:^Session,change:string,paths:[]string,description:string) -> (first,second:vcs.Revision,message:string,invalid:bool) {
    w:^vcs.Workspace
    if w,message=kai_prepare(s);w==nil {return}
    text:Maybe(string)
    if description!="" {text=description}
    refused:string
    e:vcs.Error
    first,second,e=ka.split(w,change,paths,text,&refused)
    message=kai_finish(s,e,nil)
    if e==.Invalid_Argument && refused!="" {message,invalid=refused,true}
    return
}

// Describes revision again (ka.amend): a change no shared bookmark holds.
kai_amend :: proc(s:^Session,revision:vcs.Revision,description:string) -> string {
    w,message:=kai_prepare(s)
    if w==nil {return message}
    t:^remote.Team
    if t,message=kai_team_of(s);t==nil {return message}
    _,e:=ka.amend(&s.kai.state.project,t,revision,description)
    why:=t.why
    if message=kai_finish(s,e,nil);e!=.None && why!="" {return why}
    return message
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
    message=kai_finish(s,e,changed[:])
    if refused!="" {message,invalid=refused,true}
    return
}

kai_bookmark :: proc(s:^Session,name:string,revision:vcs.Revision) -> string {
    w,message:=kai_prepare(s)
    if w==nil {return message}
    if !vcs.bookmark_name_valid(name) {return fmt.tprintf("%q is no bookmark name: letters, digits, - _ . and / of at most %d bytes",name,vcs.BOOKMARK_NAME_MAX)}
    return kai_finish(s,vcs.bookmark_set(&w.repo,name,revision),nil)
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

// The files the change at revision wrote (ka.changes), in a.
@(private)
kai_changed :: proc(w:^vcs.Workspace,revision:vcs.Revision,a:=context.allocator) -> (files:[]Kai_File,ok:bool) {
    rows:=make([dynamic]ka.Changed,context.temp_allocator)
    if ka.changes(w,revision,&rows,a,false)!=.None {return}
    e:mem.Allocator_Error
    if files,e=make([]Kai_File,len(rows),a);e!=nil {return}
    for x,i in rows {files[i]={path=x.path,mark=x.mark,from=x.from,changed=true}}
    return files,true
}

// What the working change changed from its parents, kept until it is another.
@(private)
kai_changed_read :: proc(st:^Kai_State,w:^vcs.Workspace,working:vcs.Revision) {
    vmem.arena_destroy(&st.changed_arena)
    st.changed,st.changed_of=nil,{}
    if vmem.arena_init_growing(&st.changed_arena)!=nil {return}
    a:=vmem.arena_allocator(&st.changed_arena)
    if changed,ok:=kai_changed(w,working,a);ok {st.changed,st.changed_of=changed,working}
}

// Asks the locks of the files the working copy changed that no driver merges
// and nobody holds, once each while it stays changed: the org sees who edits
// them before another starts, and the server refuses another's publish of
// them. Only of a project an org's repository is, while no request runs.
@(private)
kai_lock_apart :: proc(s:^Session,st:^Kai_State,files:[]Kai_File) {
    for path,&m in st.merges {
        if m!=.Asked {continue}
        listed:=false
        for f in files {if f.path==path {listed=true;break}}
        if !listed {m=.Apart}
    }
    t:=s.kai.team
    if t==nil || t.status==.Closed || kai_request_busy(s) {return}
    if _,linked:=remote.team_link_of(&t.team,st.project.workspace.repo.id);!linked {return}
    paths:=make([dynamic]string,context.temp_allocator)
    for f in files {
        if f.mark=='D' || f.mark=='C' || f.locked || f.locked_by!="" {continue}
        m,asked:=st.merges[f.path]
        if !asked {
            m=ka.unmergeable(&st.project,f.path)?.Apart:.Merges
            if key,e:=strings.clone(f.path);e==nil {st.merges[key]=m}
        }
        if m==.Apart {append(&paths,f.path)}
    }
    if len(paths)==0 || kai_request_start(s,{kind=.Lock,paths=paths[:]},0)!="" {return}
    for path in paths {
        if m,kept:=&st.merges[path];kept {m^=.Asked}
    }
}

kai_read :: proc(s:^Session) {
    w:=kai_workspace(s)
    if w==nil {return}
    st:=s.kai.state
    vmem.arena_destroy(&st.arena)
    st.view={}
    if vmem.arena_init_growing(&st.arena)!=nil {return}
    a:=vmem.arena_allocator(&st.arena)
    v:=&st.view
    r:=&w.repo
    working:=vcs.repo_working(r)
    if c,e:=vcs.change_get(r.s,working,a);e==.None {
        v.change=ka.change_text(c.id,a)
        v.title=strings.concatenate({"@ ",v.change},a)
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
        state:=ka.project_sync_state(&s.store,&t.team,s.project_root)
        v.sync,v.main_here=state.sync,state.main_here
    }
    v.files=files[:]
    // A check of a file no longer listed goes.
    for k:=0;k<len(st.toggled); {
        listed:=false
        for f in v.files {if f.path==st.toggled[k] {listed=true;break}}
        if listed {k+=1;continue}
        delete(st.toggled[k])
        unordered_remove(&st.toggled,k)
    }
    rows:=make([dynamic]ka.Log_Row,context.temp_allocator)
    team,_:=kai_team_of(s)
    ka.log(w,team,KAI_LOG_ROWS,&rows,a)
    v.rows=make([]Kai_Row,len(rows),a)
    for row,i in rows {
        names:=make([dynamic]string,0,len(row.bookmarks)+1,context.temp_allocator)
        append(&names,..row.bookmarks)
        if shared:=kai_shared_names(s,row.revision);shared!="" {append(&names,shared)}
        v.rows[i]={
            change=ka.change_text(row.change.id,a),description=row.change.description,
            bookmarks=strings.join(names[:],", ",a),working=row.working,conflicts=row.conflicts,
            authors=len(row.change.coauthors),turns=kai_turns(row.change.attachments),revision=row.revision,
            here=kai_here(st,w,row.revision,working),
        }
    }
    if st.picked!={} {
        if picked,ok:=kai_changed(w,st.picked,a);ok {v.picked=picked} else {st.picked={}}
    }
    marks:=make([dynamic]string,a)
    for &b in r.view.bookmarks {
        if value,resolved:=vcs.terms_resolved(&b.terms);resolved {
            text:="?"
            if c,e:=vcs.change_get(r.s,value,context.temp_allocator);e==.None {text=ka.change_text(c.id,a)}
            append(&marks,fmt.aprintf("%s %s",b.name,text,allocator=a))
        } else {
            append(&marks,fmt.aprintf("%s in conflict",b.name,allocator=a))
        }
    }
    v.bookmarks=marks[:]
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
