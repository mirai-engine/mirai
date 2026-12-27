package editor

import "core:fmt"
import "core:strings"
import "core:sync"
import "core:time"
import "core:time/timezone"
import "mirai:asset"
import ka "mirai:cook/kai"
import "mirai:editor/api"
import "mirai:project"
import vcs "mirai:kai"
import "mirai:kai/remote"

// The kai.* methods: the version control of the project as the Kai tab shows
// it. A commit is named by @ (the working copy), @- (its parent), a branch,
// a shared branch, person@device or a prefix of its id as kai.log gives it.

Api_Kai_File :: struct {
    path:string `mirai:"label=From the folder of the project"`,
    change:string `mirai:"label=A added; D removed; M changed; C in conflict; R moved"`,
    from:string `mirai:"optional,label=Of a moved file: where it was"`,
    locked_by:string `mirai:"optional,label=person@device of another device that holds its lock in the team"`,
}

Api_Kai_Status_Params :: struct {
    ignored:bool `mirai:"optional,label=Lists also what the workspace does not version, with the rule that leaves each out, after the files are recorded as always"`,
}
Api_Kai_Ignored :: struct {
    path:string `mirai:"label=From the folder of the project; a folder ends with a slash and stands for what it holds"`,
    protected:string `mirai:"label=The line of .kaiignore that leaves it out, as written, or why it is left out"`,
    line:int `mirai:"optional,label=The line of .kaiignore; 0: a rule no list changes"`,
}
Api_Kai_Status :: struct {
    commit:string `mirai:"label=The id of the working copy"`,
    branch:string `mirai:"label=The branch the workspace is on, which its commits move; empty: none (kai.branch makes one here)"`,
    description:string,
    files:[]Api_Kai_File `mirai:"label=What the working copy changed from its parents"`,
    conflicts:[]string `mirai:"label=The files in conflict: kai.resolve lists their fields and settles them"`,
    operation:string `mirai:"label=The operation kai.undo takes back next; empty when none"`,
    redo:bool `mirai:"label=An undo stands that kai.redo takes back"`,
    sync:string `mirai:"label=Against the team's branch of that name (main while on none), as its server said last: unlinked (in no team), unpushed, synced, ahead, behind or diverged"`,
    shared:string `mirai:"optional,label=Where the files of that branch of the team are: unpushed, here or on_server (kai.pull brings them)"`,
    server:Api_Kai_Server `mirai:"optional,label=The server of the project's team"`,
    job:Api_Kai_Job `mirai:"label=The job with the team's server that runs or ended last"`,
    backup:string `mirai:"label=Whether the newest commit is on the team's server, where every commit goes by itself: none (it is, or there is none to send), running or waiting (the server did not take it yet)"`,
    backup_why:string `mirai:"optional,label=Why the backup waits"`,
    members_met:i64 `mirai:"optional,label=Members of the team this editor met to give them files of main since the editor started"`,
    members_sent:i64 `mirai:"optional,label=Chunks of files it sent them"`,
    locks:[]Api_Kai_Lock `mirai:"label=The locks of the project's files in its team"`,
    locks_stale:bool `mirai:"optional,label=The server did not answer since the locks were read: they may be out of date"`,
    recorded:bool `mirai:"label=The files were recorded for this answer; false while a job works on the workspace, which shows them as last recorded"`,
    ignored:[]Api_Kai_Ignored `mirai:"optional,label=With ignored: what the workspace does not version"`,
    waiting:string `mirai:"optional,label=Why the files of the working copy are not all written, with the way out"`,
    skipped:string `mirai:"optional,label=What Kai cannot version of the project, with why: links, special files, names one system refuses, empty folders"`,
}

Api_Kai_Switch_Params :: struct {
    to:string `mirai:"label=The branch or the commit it goes onto: a branch of this machine, else of the team (<name>@remote when both have one), another machine's commit (person@device, as kai.branch lists it) or a commit"`,
}
Api_Kai_Switched :: struct {
    commit:string `mirai:"label=The working copy; empty while a job brings files first"`,
    branch:string `mirai:"optional,label=The branch the workspace is on after it; empty: none, and kai.branch makes one"`,
    job:Api_Kai_Job `mirai:"label=A switch job when files of it come from the team's server first: kai.job says how far it is"`,
}

Api_Kai_Merge_Params :: struct {
    from:string `mirai:"label=The branch or the commit to take, as kai.switch names one"`,
}

Api_Kai_Revert_Params :: struct {
    commit:string `mirai:"label=The commit to take back, as kai.log names it"`,
}

Api_Kai_Drop_Params :: struct {
    commit:string `mirai:"label=The commit to take out, as kai.log names it"`,
}
Api_Kai_Dropped :: struct {
    said:string `mirai:"label=What happened, as the Kai tab says it"`,
}

Api_Kai_Commit_Params :: struct {
    description:string `mirai:"optional,label=Describes the commit it closes; with amend or describe, the new description"`,
    files:[]string `mirai:"optional,label=Project paths of the files it takes, as kai.status lists them (a folder takes every file under it); none: every changed file"`,
    amend:bool `mirai:"optional,label=Adds your changes to the last commit, one no shared branch holds, in place of a new one; description describes it again"`,
    describe:string `mirai:"optional,label=Commits nothing: describes this commit again (@: your changes), one no shared branch holds"`,
    split:string `mirai:"optional,label=Commits nothing: splits this commit by files, the first keeping its id with the files given and the second, a new commit on it, the rest"`,
}
Api_Kai_Committed :: struct {
    commit:string `mirai:"label=The commit it closed or described; of a split, the first; main does not move"`,
    second:string `mirai:"optional,label=Of a split: the new commit with the rest, which what pointed at the commit is on now"`,
    said:string `mirai:"optional,label=What happened, as the Kai tab says it; kai.status says in backup when the commit is on the team's server"`,
}

Api_Kai_Init_Params :: struct {
    reset:bool `mirai:"optional,label=When the project's workspace belongs to another store: remove it and start a new history here"`,
}

Api_Kai_Init :: struct {
    commit:string `mirai:"label=The working copy, on the first commit, which holds the project's files"`,
    said:string `mirai:"optional,label=What to know of it: a .gitignore, which Kai does not read"`,
}

Api_Kai_Log_Params :: struct {
    limit:int `mirai:"optional,min=1,max=4096,label=Commits listed, newest first; with ops, operations"`,
    ops:bool `mirai:"optional,label=Lists the operations of the repository instead: what kai.undo takes back, one each or down to one with to"`,
    pushed:bool `mirai:"optional,label=Lists the moves of the project's shared branches instead, as the team's server said last"`,
}
Api_Kai_Move :: struct {
    branch:string,
    commit:string `mirai:"label=The commit it moved to"`,
    from:string `mirai:"optional,label=The commit it moved from; none: the move made the branch"`,
    by:string `mirai:"label=person@device, as the team names that machine"`,
    time:string,
    why:string `mirai:"label=push, create, obliterate, or merge when main took the branch in and it went"`,
    description:string,
}
Api_Kai_Log_Row :: struct {
    commit:string,
    description:string,
    working:bool `mirai:"label=The working copy"`,
    author:string `mirai:"label=person@device as the project's team names who wrote it, else the start of its key"`,
    time:string `mirai:"label=When it was written, in this machine's time: YYYY-MM-DD HH:MM"`,
    parents:[]string `mirai:"label=The commits it is on, among those listed: its shape in the graph"`,
    branches:[]string,
    conflicts:int `mirai:"label=Files in conflict in its tree"`,
    coauthors:int `mirai:"label=Editors of a session besides its author"`,
    turns:int `mirai:"label=Turns of agents recorded in it"`,
    here:bool `mirai:"label=Its files are on this machine; else kai.switch and kai.restore bring them from the team's server first"`,
}
Api_Kai_Operation :: struct {
    id:string `mirai:"label=What kai.undo takes in to"`,
    time:string,
    description:string,
    undone:bool `mirai:"optional,label=An undo took it back: kai.redo does it again"`,
}
Api_Kai_Log :: struct {
    commits:[]Api_Kai_Log_Row,
    operations:[]Api_Kai_Operation `mirai:"optional,label=With ops: newest first"`,
    moves:[]Api_Kai_Move `mirai:"optional,label=With pushed: newest first"`,
}

Api_Kai_Diff_Params :: struct {
    commit:string `mirai:"optional,label=The commit; none: the working copy"`,
    file:string `mirai:"optional,label=A file it lists, from the folder of the project: detail says what the commit did to it"`,
}
Api_Kai_Diff_File :: struct {
    path:string,
    change:string `mirai:"label=A added; D removed; M changed; C in conflict; R moved"`,
    from:string `mirai:"optional,label=Of a moved file: where it was"`,
}
Api_Kai_Diff :: struct {
    commit:string,
    files:[]Api_Kai_Diff_File `mirai:"label=What the commit did to the files of its parents, and the files its tree holds in conflict"`,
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
    commit:string,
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
    pushed:bool `mirai:"optional,label=A commit it took back is what the team's server holds as a shared branch: kai.pull brings it again"`,
}
Api_Kai_Cleaned :: struct {freed:i64 `mirai:"label=Bytes the store's sweep freed"`}

Api_Kai_Restore_Params :: struct {
    from:string `mirai:"label=The commit whose files the working copy takes"`,
    files:[]string `mirai:"optional,label=Only the files at and under these project paths; none: all"`,
}
Api_Kai_Restored :: struct {
    ok:bool `mirai:"label=The files are written; false while a job brings them first"`,
    job:Api_Kai_Job `mirai:"label=A restore job when files of the commit come from the team's server first"`,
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

Api_Kai_Branches_Params :: struct {
    new:string `mirai:"optional,label=A branch to make at the current commit and go onto, your changes with it"`,
    folder:string `mirai:"optional,label=With new: opens that branch, a new one or one there is, in this other folder (new or empty) instead, its files cloned where the file system clones"`,
    close:string `mirai:"optional,label=A branch whose other folder ends: what is not committed there becomes a commit of the branch, which stays, and the files a commit holds leave the folder"`,
    remove:string `mirai:"optional,label=The bare branch name to remove. Main and local branches in use stay. Commits remain in kai.log"`,
    remote:bool `mirai:"optional,label=Apply remove, protect or unprotect on the server. Only admins can change remote protection"`,
    force:bool `mirai:"optional,label=Allow remote removal even if main lacks commits from this branch"`,
    protect:string `mirai:"optional,label=Keep this branch when main takes it in. Protected remote branches cannot be removed"`,
    unprotect:string `mirai:"optional,label=End protection for this branch"`,
}
Api_Kai_Branch :: struct {
    name:string `mirai:"label=What kai.switch takes; <name>@remote of a shared one while a branch of this machine has its name"`,
    commit:string `mirai:"label=Where it stands; empty before its first commit, while two workspaces moved it apart (kai.switch to it merges), or while its commit is not all in the store"`,
    current:bool `mirai:"optional,label=The workspace is on it"`,
    folder:string `mirai:"optional,label=The other workspace that is on it: a branch is open in one at a time"`,
    shared:bool `mirai:"optional,label=Of the project's team"`,
    here:bool `mirai:"optional,label=Of a shared one: every object it reaches is in the store"`,
    protected:bool `mirai:"optional,label=It stays when main takes it in"`,
}
Api_Kai_Branches :: struct {
    branches:[]Api_Kai_Branch,
    said:string `mirai:"optional,label=With folder, close or remove: what it did"`,
}

@(private)
kai_api_register :: proc(s:^Session,st:^Api_State) {
    api_register(s,st,{name="kai.init",summary="Makes the open project, which uses no version control, a Kai workspace whose first commit holds its files, and opens it as the Kai tab's Enable Kai does.",params=type_info_of(Api_Kai_Init_Params),result=type_info_of(Api_Kai_Init),run=api_kai_init})
    api_register(s,st,{name="kai.status",summary="The working copy as the Kai tab shows it, its files recorded first with the editors and agent turns that changed them: its commit (@), your changes, the files in conflict and what an undo takes back; the branch it is on and where it is against the team's, the team's server, the job with it and the locks of the project's files.",params=type_info_of(Api_Kai_Status_Params),result=type_info_of(Api_Kai_Status),run=api_kai_status})
    api_register(s,st,{name="kai.diff",summary="What a commit did to the files of its parents, the working copy's when none is named, and the files it holds in conflict; with file, what it did to that file: its lines, or an asset's rows and fields.",params=type_info_of(Api_Kai_Diff_Params),result=type_info_of(Api_Kai_Diff),flags={.Read_Only},run=api_kai_diff})
    api_register(s,st,{name="kai.log",summary="The visible commits, newest first, with who wrote each and when, the commits it is on, its branches, conflicts, coauthors and agent turns; with ops, the operations of the repository. It records nothing: the working copy is as kai.status last recorded it.",params=type_info_of(Api_Kai_Log_Params),result=type_info_of(Api_Kai_Log),flags={.Read_Only},run=api_kai_log})
    api_register(s,st,{name="kai.commit",summary="Commits your changes, all of them or the files given, on this machine: it asks the server nothing, and the editor then backs the commit up on the team's server by itself (kai.status, backup). The rest of the files stay your changes. With amend they go into the last commit instead of a new one; with describe it describes a commit again, and with split it splits one by files.",params=type_info_of(Api_Kai_Commit_Params),result=type_info_of(Api_Kai_Committed),run=api_kai_commit})
    api_register(s,st,{name="kai.switch",summary="Goes onto a branch, or onto a commit: the branch that stands there, or none, where a commit is kept all the same. It makes no branch (kai.branch does). What was not committed stays as a commit on the branch it was on. Files this machine lacks come from the team's server first, as a job.",params=type_info_of(Api_Kai_Switch_Params),result=type_info_of(Api_Kai_Switched),run=api_kai_switch})
    api_register(s,st,{name="kai.merge",summary="Starts merging a branch or a commit into the branch the workspace is on: that moves forward when it can, else a commit on both holds them. What was not committed is kept as a commit of the branch first. With files in conflict the merge waits in the working copy, and kai.commit ends it. kai.job says how it ended.",params=type_info_of(Api_Kai_Merge_Params),result=type_info_of(Api_Kai_Job),run=api_kai_merge})
    api_register(s,st,{name="kai.revert",summary="Starts taking back what one commit of the branch did, in a commit of its own that says so; the later ones stay, and nothing is pushed. What was not committed is kept as a commit first. With files in conflict it waits in the working copy, and kai.commit ends it. A merge is refused. kai.job says how it ended.",params=type_info_of(Api_Kai_Revert_Params),result=type_info_of(Api_Kai_Job),run=api_kai_revert})
    api_register(s,st,{name="kai.drop",summary="Takes a commit out of the log, one no shared branch holds, and puts the later ones on its parent: what it did leaves the files, and what was not committed stays. It refuses a merge, and one a later commit would conflict without; kai.revert takes those back in a new commit. kai.undo brings it back.",params=type_info_of(Api_Kai_Drop_Params),result=type_info_of(Api_Kai_Dropped),flags={.Destructive},run=api_kai_drop})
    api_register(s,st,{name="kai.restore",summary="Gives the working copy the files of another commit, all or those given, and writes them. Files this machine lacks come from the team's server first, as a job.",params=type_info_of(Api_Kai_Restore_Params),result=type_info_of(Api_Kai_Restored),flags={.Destructive},run=api_kai_restore})
    api_register(s,st,{name="kai.undo",summary="Takes back the newest operations of the repository, one each, or everything since one of them, and writes the files as that leaves them. It says when a commit it took back is pushed.",params=type_info_of(Api_Kai_Undo_Params),result=type_info_of(Api_Kai_Undone),flags={.Destructive},run=api_kai_undo})
    api_register(s,st,{name="kai.redo",summary="Does again the operations undos took back, newest first; nothing is left to redo after any other operation.",params=type_info_of(Api_Kai_Redo_Params),result=type_info_of(Api_Kai_Undone),flags={.Destructive},run=api_kai_redo})
    api_register(s,st,{name="kai.resolve",summary="The files of the working copy in conflict, or the one named, an asset with the fields both sides changed apart, as the working copy is recorded now; a file with one way resolves it first: field by field with the conflicts that take theirs, one side whole, or as it was edited by hand (mark); with all, every file takes one side. What it resolves is written and recorded, and what is asked wrong changes nothing.",params=type_info_of(Api_Kai_Resolve_Params),result=type_info_of(Api_Kai_Conflicts),flags={.Destructive},run=api_kai_resolve})
    api_register(s,st,{name="kai.branch",summary="The branches of this machine with the one the workspace is on, then those the project's team shares and the newest commit each other machine backed up; makes one and goes onto it, opens one in another folder, closes that folder, removes one, or protects one, first when asked (kai.switch goes onto one, kai.push shares the current one).",params=type_info_of(Api_Kai_Branches_Params),result=type_info_of(Api_Kai_Branches),flags={.Destructive},run=api_kai_branches})
    api_register(s,st,{name="kai.clean",summary="Upkeep of the machine's store, for all its projects: cuts the operation log of every repository to its last 30 days and what the workspaces stand on, forgets the cache results the machine's cache policy expires (14 days unread, 20 GiB by default), then reclaims what nothing reaches any more. Undo does not go past it.",result=type_info_of(Api_Kai_Cleaned),flags={.Destructive},run=api_kai_clean})
    kai_team_api_register(s,st)
}

// The workspace, or the call fails with why there is none.
@(private)
api_kai_workspace :: proc(s:^Session,call:^api.Call) -> ^vcs.Workspace {
    w:=kai_workspace(s)
    if w==nil {api.call_fail(call,api.SERVER_ERROR,kai_missing(s))}
    return w
}

// The commit text names in the workspace, or what its team shares of its repository.
@(private)
api_kai_revision :: proc(s:^Session,call:^api.Call,text:string) -> (revision:vcs.Revision,ok:bool) {
    t,_:=kai_team_of(s)
    if r,e:=ka.revision_resolve(&s.kai.state.project,t,text);e==.None {return r,true}
    api.call_failf(call,api.INVALID_PARAMS,"%q names no single visible commit: @, @-, a branch, a shared branch, person@device or a prefix of at least %d digits of a commit kai.log lists",text,ka.COMMIT_TEXT_MIN)
    return
}

@(private)
api_kai_text :: proc(w:^vcs.Workspace,revision:vcs.Revision,call:^api.Call) -> string {
    c,e:=vcs.commit_get(w.repo.s,revision,context.temp_allocator)
    if e!=.None {return ""}
    return ka.commit_text(c.id,call.allocator)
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
    r:=api.call_result(call,Api_Kai_Init)
    r.commit=api_kai_text(w,vcs.repo_working(&w.repo),call)
    r.said=strings.clone(ka.gitignore_text(w.root),call.allocator)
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
    r.commit=strings.clone(v.commit,call.allocator)
    r.branch=strings.clone(v.branch,call.allocator)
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
    r.waiting,r.skipped=strings.clone(v.waiting,call.allocator),strings.clone(v.skipped,call.allocator)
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
    api_kai_status_machine(s,call,r)
}

// What kai.status says of the team: where the working copy is against its branch,
// the team's server, the job and the locks.
@(private)
api_kai_status_machine :: proc(s:^Session,call:^api.Call,r:^Api_Kai_Status) {
    SYNCS :: [ka.Workspace_Sync]string{.Unlinked="unlinked",.Unpushed="unpushed",.Synced="synced",.Ahead="ahead",.Behind="behind",.Diverged="diverged"}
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
    state:=ka.project_sync_state(&s.store,&k.machine,s.project_root)
    r.sync=syncs[state.sync]
    #partial switch state.sync {
    case .Unlinked:
    case .Unpushed: r.shared="unpushed"
    case .Behind,.Diverged: r.shared=state.main_here?"here":"on_server"
    case: r.shared="here"
    }
    if server,o,ok:=kai_team_server(k);ok {r.server=api_kai_server_fill(k,server.team,o.server,call)}
    else if k.view.link.repo!={} {r.server=api_kai_server_fill(k,{},remote.server_host(k.machine.server),call)}
    r.locks_stale=k.view.locks_stale
    r.locks=make([]Api_Kai_Lock,len(k.view.locks),call.allocator)
    for x,i in k.view.locks {r.locks[i]={strings.clone(x.path,call.allocator),strings.clone(x.holder,call.allocator),x.mine,x.protected}}
}

@(private)
api_kai_switch :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Switch_Params)
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    if strings.trim_space(p.to)=="" {
        api.call_fail(call,api.INVALID_PARAMS,"to names the branch or the commit to go onto")
        return
    }
    message,started,invalid:=kai_switch(s,strings.trim_space(p.to))
    if message!="" {
        api.call_fail(call,invalid?api.INVALID_PARAMS:api.SERVER_ERROR,message)
        return
    }
    r:=api.call_result(call,Api_Kai_Switched)
    r.job.kind,r.job.state="none","none"
    if started {api_kai_job_of(&s.kai.team.job,&r.job,call)} else {r.commit,r.branch=api_kai_text(w,vcs.repo_working(&w.repo),call),strings.clone(ka.branch_current(w),call.allocator)}
}

@(private)
api_kai_merge :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Merge_Params)
    if api_kai_workspace(s,call)==nil {return}
    if strings.trim_space(p.from)=="" {
        api.call_fail(call,api.INVALID_PARAMS,"from names the branch or the commit to merge")
        return
    }
    api_kai_job_start(s,call,{kind=.Merge,branch=strings.trim_space(p.from)})
}

@(private)
api_kai_revert :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Revert_Params)
    if api_kai_workspace(s,call)==nil {return}
    if strings.trim_space(p.commit)=="" {
        api.call_fail(call,api.INVALID_PARAMS,"commit names the one to take back")
        return
    }
    api_kai_job_start(s,call,{kind=.Revert,branch=strings.trim_space(p.commit)})
}

@(private)
api_kai_commit :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Commit_Params)
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    r:=api.call_result(call,Api_Kai_Committed)
    switch {
    case int(p.amend)+int(p.describe!="")+int(p.split!="")>1:
        api.call_fail(call,api.INVALID_PARAMS,"amend, describe and split are given together: give one per call")
    case p.amend:
        if len(p.files)>0 {
            api.call_fail(call,api.INVALID_PARAMS,"amend takes all your changes, and no files")
            return
        }
        revision,message:=kai_amend(s,strings.trim_space(p.description))
        if message!="" {
            api.call_fail(call,api.INVALID_PARAMS,message)
            return
        }
        r.commit=api_kai_text(w,revision,call)
    case p.describe!="":
        if strings.trim_space(p.description)=="" || len(p.files)>0 {
            api.call_fail(call,api.INVALID_PARAMS,"describe takes description, the commit's new one, and no files")
            return
        }
        revision,message:=kai_describe(s,p.describe,strings.trim_space(p.description))
        if message!="" {
            api.call_fail(call,api.INVALID_PARAMS,message)
            return
        }
        r.commit=api_kai_text(w,revision,call)
    case p.split!="":
        first,second,message,invalid:=kai_split(s,p.split,p.files,p.description)
        if message!="" {
            api.call_fail(call,invalid?api.INVALID_PARAMS:api.SERVER_ERROR,message)
            return
        }
        r.commit,r.second=api_kai_text(w,first,call),api_kai_text(w,second,call)
    case:
        message,revision,ok:=kai_commit(s,strings.trim_space(p.description),p.files)
        if !ok {
            api.call_fail(call,api.INVALID_PARAMS,message)
            return
        }
        r.commit=api_kai_text(w,revision,call)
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
            r.operations[i]={id=ka.hex(address[:ka.COMMIT_TEXT/2],call.allocator),time=ka.when_text(row.op.time,region,call.allocator),description=row.op.description,undone=row.undone}
        }
        return
    }
    machine,_:=kai_team_of(s)
    if p.pushed {
        list:=make([dynamic]ka.Move_View,context.temp_allocator)
        if machine!=nil {ka.moves(&s.kai.state.project,machine,"",&list,call.allocator)}
        r.moves=make([]Api_Kai_Move,min(len(list),limit),call.allocator)
        for &m,i in r.moves {
            x:=list[i]
            why,_:=strings.to_lower(fmt.tprint(x.why),call.allocator)
            m={branch=x.branch,commit=x.commit,from=x.from,by=x.by,time=ka.when_text(x.at,region,call.allocator),why=why,description=x.description}
        }
        return
    }
    rows:=make([dynamic]ka.Log_Row,context.temp_allocator)
    if e:=ka.log(w,machine,limit,&rows,call.allocator);e!=.None {api.call_fail(call,api.SERVER_ERROR,vcs.error_text(e));return}
    r.commits=make([]Api_Kai_Log_Row,len(rows),call.allocator)
    for row,i in rows {
        parents:=make([]string,len(row.parents),call.allocator)
        for parent,k in row.parents {parents[k]=api_kai_text(w,parent,call)}
        r.commits[i]={
            commit=ka.commit_text(row.commit.id,call.allocator),description=row.commit.description,working=row.working,
            author=row.author,time=ka.when_text(row.commit.written,region,call.allocator),parents=parents,
            branches=row.branches,conflicts=int(row.conflicts),coauthors=len(row.commit.coauthors),turns=kai_turns(row.commit.attachments),
            here=row.working || kai_here(s.kai.state,w,row.revision,vcs.repo_working(&w.repo)),
        }
        if shared:=kai_shared_names(s,row.revision,call.allocator);shared!="" {
            names:=make([dynamic]string,0,len(row.branches)+1,call.allocator)
            append(&names,..row.branches)
            append(&names,shared)
            r.commits[i].branches=names[:]
        }
    }
}

@(private)
api_kai_diff :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Diff_Params)
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    revision,found:=api_kai_revision(s,call,p.commit!=""?p.commit:"@")
    if !found {return}
    rows:=make([dynamic]ka.Changed,context.temp_allocator)
    if e:=ka.changes(w,revision,&rows,call.allocator);e!=.None {api.call_fail(call,api.SERVER_ERROR,vcs.error_text(e));return}
    r:=api.call_result(call,Api_Kai_Diff)
    r.commit=api_kai_text(w,revision,call)
    r.files=make([]Api_Kai_Diff_File,len(rows),call.allocator)
    for x,i in rows {
        mark:=[1]u8{x.mark}
        r.files[i]={path=x.path,change=strings.clone(string(mark[:]),call.allocator),from=x.from}
    }
    if p.file!="" {api_kai_detail(s,call,revision,p.file,&r.detail)}
}

// What the commit at revision did to the file at path, into out: false when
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
    out^={file=d.path,commit=api_kai_text(kai_workspace(s),revision,call),status=strings.clone(string(mark[:]),a),kind=kinds[d.kind],before=int(d.before),after=int(d.after),added=d.added,removed=d.removed,changed=d.changed,cut=d.cut}
    out.rows=make([]Api_Kai_Detail_Row,len(d.rows),a)
    for row,i in d.rows {
        x:=&out.rows[i]
        marks:=ka.DETAIL_MARKS
        x^={mark=marks[row.kind],old=int(row.old),new=int(row.new),skipped=int(row.skipped),text=row.text,entity=row.key,name=row.name}
    }
    return true
}

@(private)
api_kai_drop :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Drop_Params)
    if api_kai_workspace(s,call)==nil {return}
    said,message:=kai_drop(s,strings.trim_space(p.commit))
    if message!="" {
        api.call_fail(call,api.INVALID_PARAMS,message)
        return
    }
    api.call_result(call,Api_Kai_Dropped).said=strings.clone(said,call.allocator)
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
    r.undone,r.steps,r.pushed=strings.clone(done.last,call.allocator),done.steps,done.pushed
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
api_kai_clean :: proc(s:^Session,call:^api.Call) {
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    result,e:=ka.prune(w.repo.s,time.now()._nsec,s.engine_root)
    if e!=.None {
        api.call_fail(call,api.SERVER_ERROR,vcs.error_text(e))
        return
    }
    vcs.repo_refresh(&w.repo)
    kai_read(s)
    api.call_result(call,Api_Kai_Cleaned).freed=result.bytes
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
    kinds:=[ka.Field_Kind]string{.Value="value",.Removed="removed",.Table="table"}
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

// What a call asked of a branch as a job, at an earlier call of it: what it
// did, ok; not ok while it runs (the call waits on) or when it failed (the
// call fails with why). The call says how it ended, so the views do not.
@(private)
api_kai_branch_done :: proc(s:^Session,call:^api.Call) -> (said:string,ok:bool) {
    if s.kai==nil || s.kai.team==nil || s.kai.team.job.ticket!=call.kept {
        api.call_fail(call,api.SERVER_ERROR,"Another job took its place: kai.branch lists the branches as they are now")
        return
    }
    j:=&s.kai.team.job
    if kai_job_busy(j) {
        call.waits=true
        return
    }
    switch {
    case j.state==.Cancelled: api.call_fail(call,api.SERVER_ERROR,"It was cancelled: kai.branch lists the branches as they are now")
    case j.state!=.Done: api.call_fail(call,j.error==.Invalid_Argument?api.INVALID_PARAMS:api.SERVER_ERROR,string(j.why[:j.why_length]))
    case: said,ok=strings.clone(string(j.said[:j.said_length]),call.allocator),true
    }
    kai_job_cancel(s)
    return
}

@(private)
api_kai_branches :: proc(s:^Session,call:^api.Call) {
    p:=api.call_params(call,Api_Kai_Branches_Params)
    protects:=p.protect!="" || p.unprotect!=""
    protected:=p.protect!=""?p.protect:p.unprotect
    named:=protects?protected:p.remove
    if int(p.new!="")+int(p.close!="")+int(p.remove!="")+int(p.protect!="")+int(p.unprotect!="")>1 ||
       (p.folder!="" && p.new=="") || (p.remote && named=="") || (p.force && (!p.remote || p.remove=="")) {
        api.call_fail(call,api.INVALID_PARAMS,"Choose one branch action. Use folder with new, remote with remove, protect or unprotect, and force only with remote removal.")
        return
    }
    if strings.contains_rune(named,'@') || strings.contains_rune(p.new,'@') || strings.contains_rune(p.close,'@') {
        api.call_fail(call,api.INVALID_PARAMS,"Use a bare branch name and set remote to true for a server branch.")
        return
    }
    said,message:string
    invalid:bool
    job:=Kai_Job_Params{kind=.Branch_Open,branch=p.new}
    switch {
    case p.close!="": job={kind=.Branch_Close,branch=p.close}
    case p.remove!="": job={kind=.Branch_Remove,branch=p.remove}
    case p.folder!="": job.folder=project.path_absolute(p.folder,context.temp_allocator)
    case: job={}
    }
    switch {
    case p.remote:
        q,first:=api_kai_asked(s,call)
        if first {
            if _,l,ok:=api_kai_linked(s,call);ok {api_kai_ask(s,call,{kind=protects?.Branch_Protect:.Branch_Remove,repo=l.repo,text=named,flag=protects?p.protect!="":p.force})}
            return
        }
        if q==nil {return}
        said=strings.clone(q.said,call.allocator)
    case job.kind!=.None && call.kept!=0:
        ok:bool
        if said,ok=api_kai_branch_done(s,call);!ok {return}
    case job.kind!=.None:
        st:=api_state(s)
        person:=st!=nil && st.person
        if !person {
            if !api_kai_waits(call) {return}
            call.server.ticket+=1
            job.ticket=call.server.ticket
        }
        if message=kai_job_start(s,job);message=="" {
            call.kept,call.waits=job.ticket,!person
            return
        }
    case p.new!="": message,invalid=kai_branch(s,p.new)
    case protects: message,invalid=kai_branch_protect(s,protected,p.protect!="")
    }
    if message!="" {
        api.call_fail(call,invalid?api.INVALID_PARAMS:api.SERVER_ERROR,message)
        return
    }
    w:=api_kai_workspace(s,call)
    if w==nil {return}
    r:=api.call_result(call,Api_Kai_Branches)
    r.said=said
    own:=make([dynamic]ka.Branch_View,context.temp_allocator)
    if e:=ka.branches(w,&own,call.allocator);e!=.None {
        api.call_fail(call,api.SERVER_ERROR,vcs.workspace_why(w,e))
        return
    }
    list:=make([dynamic]Api_Kai_Branch,0,len(own),call.allocator)
    for b in own {append(&list,Api_Kai_Branch{name=b.name,commit=b.commit,current=b.current,folder=b.folder,protected=b.protected})}
    api_kai_shared(s,call,&list)
    r.branches=list[:]
}
