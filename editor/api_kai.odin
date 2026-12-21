package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "core:time/timezone"
import "mirai:asset"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import vcs "mirai:kai"

// The kai.* methods: the version control of the project as the Kai tab shows
// it. A change is named by @ (the working copy), @- (its parent), a bookmark,
// a shared bookmark, person@device or a prefix of its id as kai.log gives it.

Api_Kai_File :: struct {
    path:string `mirai:"label=From the folder of the project"`,
    change:string `mirai:"label=A added; D removed; M changed; C in conflict; R moved"`,
    from:string `mirai:"optional,label=Of a moved file: where it was"`,
    locked_by:string `mirai:"optional,label=person@device of another device that holds its lock in the org"`,
}

Api_Kai_Status_Params :: struct {
    ignored:bool `mirai:"optional,label=Lists also what the workspace does not version, with the rule that leaves each out, after the files are recorded as always"`,
}
Api_Kai_Ignored :: struct {
    path:string `mirai:"label=From the folder of the project; a folder ends with a slash and stands for what it holds"`,
    rule:string `mirai:"label=The line of .kaiignore that leaves it out, as written, or what a rule no list changes says"`,
    line:int `mirai:"optional,label=The line of .kaiignore; 0: a rule no list changes"`,
}
Api_Kai_Status :: struct {
    change:string `mirai:"label=The id of the working copy"`,
    description:string,
    files:[]Api_Kai_File `mirai:"label=What the working copy changed from its parents"`,
    conflicts:[]string `mirai:"label=The files in conflict: kai.resolve lists their fields and settles them"`,
    operation:string `mirai:"label=The operation kai.undo takes back next; empty when none"`,
    redo:bool `mirai:"label=An undo stands that kai.redo takes back"`,
    sync:string `mirai:"label=Against the org's main, as its server said last: unlinked (in no org), unpublished, synced, ahead, behind or diverged"`,
    main:string `mirai:"optional,label=Where the files of main are: unpublished, here or on_server (kai.pull brings them)"`,
    server:Api_Kai_Server `mirai:"optional,label=The server of the project's org"`,
    job:Api_Kai_Job `mirai:"label=The job with the org's server that runs or ended last"`,
    backup:string `mirai:"label=Whether the newest commit is on the org's server, where every commit goes by itself: none (it is, or there is none to send), running or waiting (the server did not take it yet)"`,
    backup_why:string `mirai:"optional,label=Why the backup waits"`,
    members_met:i64 `mirai:"optional,label=Members of the org this editor met to give them files of main since the editor started"`,
    members_sent:i64 `mirai:"optional,label=Chunks of files it sent them"`,
    locks:[]Api_Kai_Lock `mirai:"label=The locks of the project's files in its org"`,
    locks_stale:bool `mirai:"optional,label=The server did not answer since the locks were read: they may be out of date"`,
    recorded:bool `mirai:"label=The files were recorded for this answer; false while a job works on the workspace, which shows them as last recorded"`,
    ignored:[]Api_Kai_Ignored `mirai:"optional,label=With ignored: what the workspace does not version"`,
}

Api_Kai_Switch_Params :: struct {
    parents:[]string `mirai:"label=The changes the new working copy goes on, their trees merged: a change, a shared bookmark or another machine's commit (person@device, as kai.bookmark lists it)"`,
    description:string `mirai:"optional"`,
}
Api_Kai_Switched :: struct {
    change:string `mirai:"label=The working copy; empty while a job brings files first"`,
    job:Api_Kai_Job `mirai:"label=A switch job when files of a parent come from the org's server first: kai.job says how far it is"`,
}

Api_Kai_Commit_Params :: struct {
    description:string `mirai:"optional,label=Describes the change it closes; with amend, the new description"`,
    files:[]string `mirai:"optional,label=Project paths of the files it takes, as kai.status lists them (a folder takes every file under it); none: every changed file"`,
    amend:string `mirai:"optional,label=Commits nothing: describes this change again (@ the working copy), one no shared bookmark holds"`,
    split:string `mirai:"optional,label=Commits nothing: splits this change by files, the first keeping its id with the files given and the second, a new change on it, the rest"`,
}
Api_Kai_Committed :: struct {
    change:string `mirai:"label=The change it closed or described; of a split, the first; main does not move"`,
    second:string `mirai:"optional,label=Of a split: the new change with the rest, which what pointed at the change is on now"`,
    said:string `mirai:"optional,label=What happened, as the Kai tab says it; kai.status says in backup when the commit is on the org's server"`,
}

Api_Kai_Init_Params :: struct {
    reset:bool `mirai:"optional,label=When the project's workspace belongs to another store: remove it and start a new history here"`,
}

Api_Kai_Init :: struct {
    change:string `mirai:"label=The working copy, on the first change, which holds the project's files"`,
}

Api_Kai_Log_Params :: struct {
    limit:int `mirai:"optional,min=1,max=4096,label=Changes listed, newest first; with ops, operations"`,
    ops:bool `mirai:"optional,label=Lists the operations of the repository instead: what kai.undo takes back, one each or down to one with to"`,
    moves:bool `mirai:"optional,label=Lists the moves of the project's shared bookmarks instead, as the org's server said last: the places kai.publish takes in revert"`,
}
Api_Kai_Move :: struct {
    bookmark:string,
    change:string `mirai:"label=The change it moved to"`,
    from:string `mirai:"optional,label=The change it moved from; none: the move made the bookmark"`,
    by:string `mirai:"label=person@device, as the org names that machine"`,
    time:string,
    why:string `mirai:"label=publish, create, revert or obliterate"`,
    description:string,
}
Api_Kai_Log_Row :: struct {
    change:string,
    description:string,
    working:bool `mirai:"label=The working copy"`,
    author:string `mirai:"label=person@device as the project's org names who wrote it, else the start of its key"`,
    time:string `mirai:"label=When it was written, in this machine's time: YYYY-MM-DD HH:MM"`,
    parents:[]string `mirai:"label=The changes it is on, among those listed: its shape in the graph"`,
    bookmarks:[]string,
    conflicts:int `mirai:"label=Files in conflict in its tree"`,
    coauthors:int `mirai:"label=Editors of a session besides its author"`,
    turns:int `mirai:"label=Turns of agents recorded in it"`,
    here:bool `mirai:"label=Its files are on this machine; else kai.switch and kai.restore bring them from the org's server first"`,
}
Api_Kai_Operation :: struct {
    id:string `mirai:"label=What kai.undo takes in to"`,
    time:string,
    description:string,
    undone:bool `mirai:"optional,label=An undo took it back: kai.redo does it again"`,
}
Api_Kai_Log :: struct {
    changes:[]Api_Kai_Log_Row,
    operations:[]Api_Kai_Operation `mirai:"optional,label=With ops: newest first"`,
    moves:[]Api_Kai_Move `mirai:"optional,label=With moves: newest first"`,
}

Api_Kai_Diff_Params :: struct {
    change:string `mirai:"optional,label=The change; none: the working copy"`,
    file:string `mirai:"optional,label=A file it lists, from the folder of the project: detail says what the change did to it"`,
}
Api_Kai_Diff_File :: struct {
    path:string,
    change:string `mirai:"label=A added; D removed; M changed; C in conflict; R moved"`,
    from:string `mirai:"optional,label=Of a moved file: where it was"`,
}
Api_Kai_Diff :: struct {
    change:string,
    files:[]Api_Kai_Diff_File `mirai:"label=What the change did to the files of its parents, and the files its tree holds in conflict"`,
    detail:Api_Kai_Detail `mirai:"optional,label=Of file: its lines, or an asset's rows and fields"`,
}

Api_Kai_Detail_Row :: struct {
    mark:string `mirai:"label=+ added, - removed, ~ a field of an asset changed, a space kept; empty: a fold of kept lines"`,
    old:int `mirai:"optional,label=Of a text: its line before the change, from 1"`,
    new:int `mirai:"optional,label=Of a text: its line after the change, from 1, as the lines of a comment name it"`,
    skipped:int `mirai:"optional,label=Of a fold: the kept lines it stands for"`,
    text:string `mirai:"label=The line, or the path in the asset and its values"`,
    entity:u64 `mirai:"optional,label=Of an asset: the entity or row it is on, as the entity of a comment names it"`,
    name:string `mirai:"optional,label=Of entity: its name"`,
}
Api_Kai_Detail :: struct {
    file:string,
    change:string,
    status:string `mirai:"label=A added; D removed; M changed; C in conflict"`,
    kind:string `mirai:"label=text, asset, binary or oversized: of the last two only the sizes"`,
    before:int `mirai:"label=Bytes before the change"`,
    after:int `mirai:"label=Bytes after it"`,
    added:int `mirai:"label=Lines added; of an asset, rows and fields"`,
    removed:int,
    changed:int `mirai:"label=Of an asset: fields changed"`,
    rows:[]Api_Kai_Detail_Row,
    cut:int `mirai:"label=Rows past the bound of a detail, not given"`,
}

Api_Kai_Undo_Params :: struct {
    steps:int `mirai:"optional,min=1,max=4096,label=Operations taken back, one each; none: 1"`,
    to:string `mirai:"optional,label=An operation kai.log lists with ops: every operation since it is taken back in one undo, which one kai.redo does again"`,
}
Api_Kai_Redo_Params :: struct {
    steps:int `mirai:"optional,min=1,max=4096,label=Operations done again; none: 1"`,
}
Api_Kai_Undone :: struct {
    undone:string `mirai:"label=The last operation taken back, or done again"`,
    steps:int `mirai:"label=How many"`,
    published:bool `mirai:"optional,label=A change it took back is what the org's server holds as a shared bookmark: kai.pull brings it again"`,
}
Api_Kai_Workspace_Params :: struct {
    action:string `mirai:"label=prune: prunes the operation log of every repository of the machine's store to its last 30 days and has the store reclaim what nothing reaches"`,
}
Api_Kai_Pruned :: struct {freed:i64 `mirai:"label=Bytes the store's sweep freed"`}

Api_Kai_Restore_Params :: struct {
    from:string `mirai:"label=The change whose files the working copy takes"`,
    files:[]string `mirai:"optional,label=Only the files at and under these project paths; none: all"`,
}
Api_Kai_Restored :: struct {
    ok:bool `mirai:"label=The files are written; false while a job brings them first"`,
    job:Api_Kai_Job `mirai:"label=A restore job when files of the change come from the org's server first"`,
}
Api_Kai_Field :: struct {
    kind:string `mirai:"label=value: both changed it; removed: one side removed the row the other changed; table: both changed a table matched whole"`,
    path:string `mirai:"label=Where in the asset: what theirs takes"`,
    entity:string `mirai:"optional,label=The name of the entity"`,
    ours:string `mirai:"optional,label=Of a value: the working copy's parent side, which the file holds"`,
    theirs:string `mirai:"optional,label=Of a value: the other side"`,
    ours_has:bool `mirai:"optional,label=Of a row: whether ours has it"`,
    theirs_has:bool `mirai:"optional,label=Of a row: whether theirs has it"`,
}
Api_Kai_Conflict :: struct {
    path:string,
    asset:bool `mirai:"label=Its fields resolve one by one; else it resolves whole"`,
    fields:[]Api_Kai_Field,
}
Api_Kai_Conflicts :: struct {
    resolved:int `mirai:"label=Files it resolved"`,
    files:[]Api_Kai_Conflict `mirai:"label=The files in conflict after it"`,
}

Api_Kai_Resolve_Params :: struct {
    file:string `mirai:"optional,label=A file in conflict; alone it lists that file and changes nothing; none, and no all: lists them all"`,
    whole:string `mirai:"optional,label=ours or theirs: that side whole"`,
    theirs:[]string `mirai:"optional,label=Field by field: the paths of the conflicts that take theirs; the others keep ours"`,
    mark:bool `mirai:"optional,label=The file is resolved as it is now, edited by hand"`,
    all:bool `mirai:"optional,label=With whole: every file in conflict takes that side"`,
}

Api_Kai_Bookmarks_Params :: struct {
    set:string `mirai:"optional,label=A bookmark of this workspace to point at change"`,
    change:string `mirai:"optional,label=With set: the change; none: the working copy"`,
    remove:string `mirai:"optional,label=A bookmark of this workspace to remove"`,
}
Api_Kai_Bookmark :: struct {
    name:string,
    change:string `mirai:"label=Empty while two operations moved it apart, or while its change is not all in the store"`,
    shared:bool `mirai:"optional,label=Of the project's org"`,
    here:bool `mirai:"optional,label=Of a shared one: every object it reaches is in the store"`,
}
Api_Kai_Bookmarks :: struct {bookmarks:[]Api_Kai_Bookmark}

@(private)
kai_api_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{name="kai.init",summary="Makes the open project, which uses no version control, a Kai workspace whose first change holds its files, and opens it as the Kai tab's Enable Kai does.",params=type_info_of(Api_Kai_Init_Params),result=type_info_of(Api_Kai_Init),run=api_kai_init})
    api_register(s,st,{name="kai.status",summary="The working copy as the Kai tab shows it, its files recorded first with the editors and agent turns that changed them: its change, what it changed, the files in conflict and what an undo takes back; where it is against the org's main, the org's server, the job with it and the locks of the project's files.",params=type_info_of(Api_Kai_Status_Params),result=type_info_of(Api_Kai_Status),run=api_kai_status})
    api_register(s,st,{name="kai.diff",summary="What a change did to the files of its parents, the working copy's when none is named, and the files it holds in conflict; with file, what it did to that file: its lines, or an asset's rows and fields.",params=type_info_of(Api_Kai_Diff_Params),result=type_info_of(Api_Kai_Diff),flags={.Read_Only},run=api_kai_diff})
    api_register(s,st,{name="kai.log",summary="The visible changes, newest first, with who wrote each and when, the changes it is on, its bookmarks, conflicts, coauthors and agent turns; with ops, the operations of the repository. It records nothing: the working copy is as kai.status last recorded it.",params=type_info_of(Api_Kai_Log_Params),result=type_info_of(Api_Kai_Log),flags={.Read_Only},run=api_kai_log})
    api_register(s,st,{name="kai.commit",summary="Commits the working change, all of it or the files given, on this machine: it asks the server nothing, and the editor then backs the commit up on the org's server by itself (kai.status, backup). The rest of the files stay in the new working change. With amend it describes a change again instead; with split it splits one by files.",params=type_info_of(Api_Kai_Commit_Params),result=type_info_of(Api_Kai_Committed),run=api_kai_commit})
    api_register(s,st,{name="kai.switch",summary="Stands the working copy on a new change over the given changes, whose trees merge; what does not merge is a conflict in its files that never blocks. Files of a parent this machine lacks come from the org's server first, as a job.",params=type_info_of(Api_Kai_Switch_Params),result=type_info_of(Api_Kai_Switched),run=api_kai_switch})
    api_register(s,st,{name="kai.restore",summary="Gives the working copy the files of another change, all or those given, and writes them. Files this machine lacks come from the org's server first, as a job.",params=type_info_of(Api_Kai_Restore_Params),result=type_info_of(Api_Kai_Restored),flags={.Destructive},run=api_kai_restore})
    api_register(s,st,{name="kai.undo",summary="Takes back the newest operations of the repository, one each, or everything since one of them, and writes the files as that leaves them. It says when a change it took back is published.",params=type_info_of(Api_Kai_Undo_Params),result=type_info_of(Api_Kai_Undone),flags={.Destructive},run=api_kai_undo})
    api_register(s,st,{name="kai.redo",summary="Does again the operations undos took back, newest first; nothing is left to redo after any other operation.",params=type_info_of(Api_Kai_Redo_Params),result=type_info_of(Api_Kai_Undone),flags={.Destructive},run=api_kai_redo})
    api_register(s,st,{name="kai.resolve",summary="The files of the working copy in conflict, or the one named, an asset with the fields both sides changed apart, as the working copy is recorded now; a file with one way resolves it first: field by field with the conflicts that take theirs, one side whole, or as it was edited by hand (mark); with all, every file takes one side. What it resolves is written and recorded, and what is asked wrong changes nothing.",params=type_info_of(Api_Kai_Resolve_Params),result=type_info_of(Api_Kai_Conflicts),flags={.Destructive},run=api_kai_resolve})
    api_register(s,st,{name="kai.bookmark",summary="The bookmarks of the workspace, then those the project's org shares and the newest commit each other machine backed up; sets or removes one of the workspace first when asked (kai.publish moves a shared one).",params=type_info_of(Api_Kai_Bookmarks_Params),result=type_info_of(Api_Kai_Bookmarks),run=api_kai_bookmarks})
    api_register(s,st,{name="kai.workspace",summary="Upkeep of the machine's store: prune cuts the operation log of every repository to its last 30 days and what the workspaces stand on, forgets the cache results the machine's cache policy expires (14 days unread, 20 GiB by default), then reclaims what nothing reaches any more. Undo does not go past a prune.",params=type_info_of(Api_Kai_Workspace_Params),result=type_info_of(Api_Kai_Pruned),flags={.Destructive},run=api_kai_workspace_upkeep})
    kai_team_api_register(s,st)
}

// The workspace, or the call fails with why there is none.
@(private)
api_kai_workspace :: proc(s:^Session,call:^api.Call) -> ^vcs.Workspace {
    w:=kai_workspace(s)
    if w==nil {api.call_fail(call,api.SERVER_ERROR,kai_missing(s))}
    return w
}

// The change text names in the workspace, or what its org shares of its repository.
@(private)
api_kai_revision :: proc(s:^Session,call:^api.Call,text:string) -> (revision:vcs.Revision,ok:bool) {
    t,_:=kai_team_of(s)
    if r,e:=ka.revision_resolve(&s.kai.state.project,t,text);e==.None {return r,true}
    api.call_failf(call,api.INVALID_PARAMS,"%q names no single visible change: @, @-, a bookmark, a shared bookmark, person@device or a prefix of at least %d digits of a change kai.log lists",text,ka.CHANGE_TEXT_MIN)
    return
}

@(private)
api_kai_text :: proc(w:^vcs.Workspace,revision:vcs.Revision,call:^api.Call) -> string {
    c,e:=vcs.change_get(w.repo.s,revision,context.temp_allocator)
    if e!=.None {return ""}
    return ka.change_text(c.id,call.allocator)
}

@(private)
api_kai_ended :: proc(call:^api.Call,message:string) -> bool {
    if message!="" {api.call_fail(call,api.SERVER_ERROR,message);return false}
    return true
}

@(private)
api_kai_init :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Init_Params)
    if !api_kai_ended(call,kai_enable(s,p.reset)) {return}
    w:=kai_workspace(s)
    api.call_result(call,Api_Kai_Init).change=api_kai_text(w,vcs.repo_working(&w.repo),call)
}

@(private)
api_kai_status :: proc(s:^Session,call:^api.Call) {
    // While a job works on the workspace the files show as last recorded, and what it leaves out is not walked.
    recorded:=!kai_job_holds_project(s)
    listed:=api.call_params(call,Api_Kai_Status_Params).ignored
    if listed && !recorded {
        api.call_fail(call,api.SERVER_ERROR,kai_missing(s))
        return
    }
    if recorded {
        w:=api_kai_workspace(s,call)
        if w==nil {return}
        files_flush(s,true)
        vcs.workspace_touched(w,nil,false)
        if !api_kai_ended(call,kai_snapshot(s)) {return}
    } else if s.kai.state==nil {
        api.call_fail(call,api.SERVER_ERROR,kai_missing(s))
        return
    }
    v:=&s.kai.state.view
    r:=api.call_result(call,Api_Kai_Status)
    r.change=strings.clone(v.change,call.allocator)
    r.description=strings.clone(v.description,call.allocator)
    r.files=make([]Api_Kai_File,len(v.files),call.allocator)
    conflicts:=make([dynamic]string,call.allocator)
    for f,i in v.files {
        mark:=[1]u8{f.mark}
        r.files[i]={path=strings.clone(f.path,call.allocator),change=strings.clone(string(mark[:]),call.allocator),from=strings.clone(f.from,call.allocator),locked_by=strings.clone(f.locked_by,call.allocator)}
        if f.mark=='C' {append(&conflicts,r.files[i].path)}
    }
    r.conflicts=conflicts[:]
    r.operation,r.redo=strings.clone(v.operation,call.allocator),v.redo
    r.recorded=recorded
    if listed {
        w:=&s.kai.state.project.workspace
        ignored:=make([dynamic]vcs.Ignored,context.temp_allocator)
        if e:=vcs.workspace_ignored(w,&ignored);e!=.None {
            api.call_fail(call,api.SERVER_ERROR,vcs.workspace_why(w,e))
            return
        }
        r.ignored=make([]Api_Kai_Ignored,len(ignored),call.allocator)
        for x,i in ignored {r.ignored[i]={strings.clone(x.path,call.allocator),strings.clone(x.rule,call.allocator),x.line}}
    }
    api_kai_status_team(s,call,r)
}

// What kai.status says of the org: where the working copy is against main,
// the org's server, the job and the locks.
@(private)
api_kai_status_team :: proc(s:^Session,call:^api.Call,r:^Api_Kai_Status) {
    SYNCS :: [ka.Workspace_Sync]string{.Unlinked="unlinked",.Unpublished="unpublished",.Synced="synced",.Ahead="ahead",.Behind="behind",.Diverged="diverged"}
    syncs:=SYNCS
    r.sync=syncs[.Unlinked]
    r.job.kind,r.job.state="none","none"
    r.backup="none"
    k:=s.kai.team
    if k==nil || k.status==.Closed {return}
    api_kai_job_of(&k.job,&r.job,call)
    BACKUPS :: [Kai_Backup_State]string{.None="none",.Running="running",.Waiting="waiting"}
    backups:=BACKUPS
    backup,_,why:=kai_watch_backup(&k.watch)
    r.backup,r.backup_why=backups[backup],strings.clone(why,call.allocator)
    r.members_met,r.members_sent=sync.atomic_load(&k.watch.members.met),sync.atomic_load(&k.watch.members.sent)
    state:=ka.project_sync_state(&s.store,&k.team,s.project_root)
    r.sync=syncs[state.sync]
    #partial switch state.sync {
    case .Unlinked:
    case .Unpublished: r.main="unpublished"
    case .Behind,.Diverged: r.main=state.main_here?"here":"on_server"
    case: r.main="here"
    }
    if server,o,ok:=kai_team_server(k);ok {r.server=api_kai_server_fill(k,server.org,o.server,call)}
    r.locks_stale=k.view.locks_stale
    r.locks=make([]Api_Kai_Lock,len(k.view.locks),call.allocator)
    for x,i in k.view.locks {r.locks[i]={strings.clone(x.path,call.allocator),strings.clone(x.holder,call.allocator),x.mine,x.rule}}
}

@(private)
api_kai_switch :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Switch_Params)
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    if len(p.parents)==0 {
        api.call_fail(call,api.INVALID_PARAMS,"parents names the changes the new working copy goes on")
        return
    }
    parents:=make([dynamic]vcs.Revision,context.temp_allocator)
    for text in p.parents {
        revision,ok:=api_kai_revision(s,call,text)
        if !ok {return}
        append(&parents,revision)
    }
    message,started:=kai_switch(s,parents[:],p.description)
    if !api_kai_ended(call,message) {return}
    r:=api.call_result(call,Api_Kai_Switched)
    r.job.kind,r.job.state="none","none"
    if started {api_kai_job_of(&s.kai.team.job,&r.job,call)} else {r.change=api_kai_text(w,vcs.repo_working(&w.repo),call)}
}

@(private)
api_kai_commit :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Commit_Params)
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    r:=api.call_result(call,Api_Kai_Committed)
    switch {
    case p.amend!="" && p.split!="":
        api.call_fail(call,api.INVALID_PARAMS,"amend and split are given together: give one per call")
    case p.amend!="":
        if strings.trim_space(p.description)=="" || len(p.files)>0 {
            api.call_fail(call,api.INVALID_PARAMS,"amend takes description, the change's new one, and no files")
            return
        }
        revision,ok:=api_kai_revision(s,call,p.amend)
        if !ok {return}
        id:vcs.Change_Id
        if c,e:=vcs.change_get(w.repo.s,revision,context.temp_allocator);e==.None {id=c.id}
        if message:=kai_amend(s,revision,strings.trim_space(p.description));message!="" {
            api.call_fail(call,api.INVALID_PARAMS,message)
            return
        }
        r.change=ka.change_text(id,call.allocator)
    case p.split!="":
        first,second,message,invalid:=kai_split(s,p.split,p.files,p.description)
        if message!="" {
            api.call_fail(call,invalid?api.INVALID_PARAMS:api.SERVER_ERROR,message)
            return
        }
        r.change,r.second=api_kai_text(w,first,call),api_kai_text(w,second,call)
    case:
        message,revision,ok:=kai_commit(s,strings.trim_space(p.description),p.files)
        if !ok {
            api.call_fail(call,api.INVALID_PARAMS,message)
            return
        }
        r.change=api_kai_text(w,revision,call)
        r.said=strings.clone(message,call.allocator)
    }
}

@(private)
api_kai_log :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Log_Params)
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    r:=api.call_result(call,Api_Kai_Log)
    limit:=p.limit>0?p.limit:KAI_LOG_ROWS
    region,_:=timezone.region_load("local",context.temp_allocator)
    if p.ops {
        ops:=make([dynamic]vcs.Op_Row,context.temp_allocator)
        if e:=vcs.op_log(&w.repo,limit,&ops,call.allocator);e!=.None {api.call_fail(call,api.SERVER_ERROR,vcs.error_text(e));return}
        r.operations=make([]Api_Kai_Operation,len(ops),call.allocator)
        for row,i in ops {
            address:=row.address
            r.operations[i]={id=ka.hex(address[:ka.CHANGE_TEXT/2],call.allocator),time=ka.when_text(row.op.time,region,call.allocator),description=row.op.description,undone=row.undone}
        }
        return
    }
    team,_:=kai_team_of(s)
    if p.moves {
        list:=make([dynamic]ka.Move_View,context.temp_allocator)
        if team!=nil {ka.moves(&s.kai.state.project,team,"",&list,call.allocator)}
        r.moves=make([]Api_Kai_Move,min(len(list),limit),call.allocator)
        for &m,i in r.moves {
            x:=list[i]
            why,_:=strings.to_lower(fmt.tprint(x.why),call.allocator)
            m={bookmark=x.bookmark,change=x.change,from=x.from,by=x.by,time=ka.when_text(x.at,region,call.allocator),why=why,description=x.description}
        }
        return
    }
    rows:=make([dynamic]ka.Log_Row,context.temp_allocator)
    if e:=ka.log(w,team,limit,&rows,call.allocator);e!=.None {api.call_fail(call,api.SERVER_ERROR,vcs.error_text(e));return}
    r.changes=make([]Api_Kai_Log_Row,len(rows),call.allocator)
    for row,i in rows {
        parents:=make([]string,len(row.parents),call.allocator)
        for parent,k in row.parents {parents[k]=api_kai_text(w,parent,call)}
        r.changes[i]={
            change=ka.change_text(row.change.id,call.allocator),description=row.change.description,working=row.working,
            author=row.author,time=ka.when_text(row.change.written,region,call.allocator),parents=parents,
            bookmarks=row.bookmarks,conflicts=int(row.conflicts),coauthors=len(row.change.coauthors),turns=kai_turns(row.change.attachments),
            here=row.working || kai_here(s.kai.state,w,row.revision,vcs.repo_working(&w.repo)),
        }
        if shared:=kai_shared_names(s,row.revision,call.allocator);shared!="" {
            names:=make([dynamic]string,0,len(row.bookmarks)+1,call.allocator)
            append(&names,..row.bookmarks)
            append(&names,shared)
            r.changes[i].bookmarks=names[:]
        }
    }
}

@(private)
api_kai_diff :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Diff_Params)
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    revision,found:=api_kai_revision(s,call,p.change!=""?p.change:"@")
    if !found {return}
    rows:=make([dynamic]ka.Changed,context.temp_allocator)
    if e:=ka.changes(w,revision,&rows,call.allocator);e!=.None {api.call_fail(call,api.SERVER_ERROR,vcs.error_text(e));return}
    r:=api.call_result(call,Api_Kai_Diff)
    r.change=api_kai_text(w,revision,call)
    r.files=make([]Api_Kai_Diff_File,len(rows),call.allocator)
    for x,i in rows {
        mark:=[1]u8{x.mark}
        r.files[i]={path=x.path,change=strings.clone(string(mark[:]),call.allocator),from=x.from}
    }
    if p.file!="" {api_kai_detail(s,call,revision,p.file,&r.detail)}
}

// What the change at revision did to the file at path, into out: false when
// the call failed.
@(private)
api_kai_detail :: proc(s:^Session,call:^api.Call,revision:vcs.Revision,path:string,out:^Api_Kai_Detail) -> bool {
    a:=call.allocator
    d:ka.File_Detail
    if message:=kai_detail_read(s,revision,path,&d,a);message!="" {
        api.call_fail(call,api.INVALID_PARAMS,message)
        return false
    }
    kinds:=[ka.Detail_Kind]string{.Text="text",.Asset="asset",.Binary="binary",.Oversized="oversized"}
    mark:=[1]u8{d.mark}
    out^={file=d.path,change=api_kai_text(kai_workspace(s),revision,call),status=strings.clone(string(mark[:]),a),kind=kinds[d.kind],before=int(d.before),after=int(d.after),added=d.added,removed=d.removed,changed=d.changed,cut=d.cut}
    out.rows=make([]Api_Kai_Detail_Row,len(d.rows),a)
    for row,i in d.rows {
        x:=&out.rows[i]
        marks:=ka.DETAIL_MARKS
        x^={mark=marks[row.kind],old=int(row.old),new=int(row.new),skipped=int(row.skipped),text=row.text,entity=row.key,name=row.name}
    }
    return true
}

@(private)
api_kai_undone :: proc(s:^Session,call:^api.Call,steps:int,to:string,redo:bool) {
    if api_kai_workspace(s,call)==nil {return}
    done,message:=kai_undo(s,steps,to,redo)
    if message!="" {
        api.call_fail(call,api.NOT_NOW,message)
        return
    }
    r:=api.call_result(call,Api_Kai_Undone)
    r.undone,r.steps,r.published=strings.clone(done.last,call.allocator),done.steps,done.published
}

@(private)
api_kai_undo :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Undo_Params)
    if p.to!="" && p.steps>0 {
        api.call_fail(call,api.INVALID_PARAMS,"steps and to are given together: give one")
        return
    }
    api_kai_undone(s,call,p.steps,p.to,false)
}

@(private)
api_kai_redo :: proc(s:^Session,call:^api.Call) {
    api_kai_undone(s,call,api.call_params(call,Api_Kai_Redo_Params).steps,"",true)
}

@(private)
api_kai_workspace_upkeep :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Workspace_Params)
    if p.action!="prune" {
        api.call_failf(call,api.INVALID_PARAMS,"action is prune, not %q",p.action)
        return
    }
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    result,e:=ka.prune(w.repo.s,time.now()._nsec,s.engine_root)
    if e!=.None {
        api.call_fail(call,api.SERVER_ERROR,vcs.error_text(e))
        return
    }
    vcs.repo_refresh(&w.repo)
    kai_read(s)
    api.call_result(call,Api_Kai_Pruned).freed=result.bytes
}

@(private)
api_kai_restore :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Restore_Params)
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    from,ok:=api_kai_revision(s,call,p.from)
    if !ok {return}
    paths,valid:=api_kai_paths(call,p.files)
    if !valid {return}
    message,started,invalid:=kai_restore(s,from,paths)
    if message!="" {
        api.call_fail(call,invalid?api.INVALID_PARAMS:api.SERVER_ERROR,message)
        return
    }
    r:=api.call_result(call,Api_Kai_Restored)
    r.job.kind,r.job.state="none","none"
    r.ok=!started
    if started {api_kai_job_of(&s.kai.team.job,&r.job,call)}
}

@(private)
api_kai_resolve :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Resolve_Params)
    if api_kai_workspace(s,call)==nil {return}
    ask:=ka.Resolve{file=p.file,theirs=p.theirs,mark=p.mark,all=p.all}
    switch p.whole {
    case "":
    case "ours": ask.whole=.Ours
    case "theirs": ask.whole=.Theirs
    case:
        api.call_failf(call,api.INVALID_PARAMS,"whole is ours or theirs, not %q; leave it out to resolve field by field",p.whole)
        return
    }
    list:=make([dynamic]ka.Conflict_View,context.temp_allocator)
    resolved,message,invalid:=kai_resolve(s,ask,&list,call.allocator)
    if message!="" {
        api.call_fail(call,invalid?api.INVALID_PARAMS:api.SERVER_ERROR,message)
        return
    }
    r:=api.call_result(call,Api_Kai_Conflicts)
    r.resolved=resolved
    kinds:=[asset.Merge_Kind]string{.Value="value",.Removed="removed",.Table="table"}
    r.files=make([]Api_Kai_Conflict,len(list),call.allocator)
    for c,i in list {
        file:=&r.files[i]
        file.path,file.asset=c.path,c.asset
        file.fields=make([]Api_Kai_Field,len(c.fields),call.allocator)
        for x,k in c.fields {
            file.fields[k]={kind=kinds[x.kind],path=x.path,entity=x.name,ours=x.ours,theirs=x.theirs,ours_has=x.ours_has,theirs_has=x.theirs_has}
        }
    }
}

@(private)
api_kai_bookmarks :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Bookmarks_Params)
    // One verb per call: set or remove, or none to list.
    if p.set!="" && p.remove!="" {
        api.call_fail(call,api.INVALID_PARAMS,"set and remove are given together: give one per call")
        return
    }
    if p.change!="" && p.set=="" {
        api.call_fail(call,api.INVALID_PARAMS,"change goes with set")
        return
    }
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    if p.set!="" {
        revision,ok:=api_kai_revision(s,call,p.change!=""?p.change:"@")
        if !ok || !api_kai_ended(call,kai_bookmark(s,p.set,revision)) {return}
    }
    if p.remove!="" {
        if vcs.view_bookmark(&w.repo.view,p.remove)==nil {
            api.call_failf(call,api.INVALID_PARAMS,"the repository has no bookmark %q: kai.bookmark lists them",p.remove)
            return
        }
        if !api_kai_ended(call,kai_bookmark(s,p.remove,{})) {return}
    }
    r:=api.call_result(call,Api_Kai_Bookmarks)
    list:=make([dynamic]Api_Kai_Bookmark,0,len(w.repo.view.bookmarks),call.allocator)
    for &b in w.repo.view.bookmarks {
        x:=Api_Kai_Bookmark{name=strings.clone(b.name,call.allocator)}
        if value,resolved:=vcs.terms_resolved(&b.terms);resolved {x.change=api_kai_text(w,value,call)}
        append(&list,x)
    }
    api_kai_shared(s,call,&list)
    r.bookmarks=list[:]
}
