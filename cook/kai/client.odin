package kai_assets

import "mirai:asset"
import "mirai:cook/cache"
import vcs "mirai:kai"
import "mirai:kai/client"
import "mirai:kai/remote"
import "mirai:store"

// The client of Kai over Mirai projects, as the editor and the tools use it:
// what opens a project or reads an asset goes with the host of Mirai (host),
// the rest is the client's own.

// Makes the folder of a project a workspace (client.project_create). types: the
// asset types documents merge with, here and below; nil: the engine's.
project_create :: proc(p:^Project,root:string,s:^store.Store,types:^asset.Types=nil,allocator:=context.allocator) -> vcs.Error {
    return client.project_create(p,root,s,host(types),allocator)
}

project_open :: proc(p:^Project,root:string,s:^store.Store,types:^asset.Types=nil,allocator:=context.allocator) -> vcs.Error {
    return client.project_open(p,root,s,host(types),allocator)
}

project_title :: proc(root:string) -> string {return client.project_title(root,host())}

project_pull_folder :: proc(s:^store.Store,t:^remote.Machine,root:string,types:^asset.Types=nil,progress:^remote.Progress=nil,cancel:^bool=nil) -> (pulled:Pulled,error:vcs.Error) {
    return client.project_pull_folder(s,t,root,host(types),progress,cancel)
}

project_set_aside :: proc(s:^store.Store,t:^remote.Machine,root:string,types:^asset.Types=nil) -> (aside:Set_Aside,error:vcs.Error) {
    return client.project_set_aside(s,t,root,host(types))
}

project_push_folder :: proc(s:^store.Store,t:^remote.Machine,root:string,types:^asset.Types=nil,allocator:=context.temp_allocator,progress:^remote.Progress=nil,cancel:^bool=nil) -> (commit:string,pushed:client.Pushed,error:vcs.Error) {
    return client.project_push_folder(s,t,root,host(types),allocator,progress,cancel)
}

project_clone_folder :: proc(s:^store.Store,t:^remote.Machine,root:string,repo:vcs.Repo_Id,types:^asset.Types=nil,progress:^remote.Progress=nil,cancel:^bool=nil,only:[]string=nil,fallback:vcs.Revision={}) -> (pulled:Pulled,error:vcs.Error) {
    return client.project_clone_folder(s,t,root,repo,host(types),progress,cancel,only,fallback)
}

project_workspace_add :: proc(p:^Project,root:string,s:^store.Store,from:string,why:^string=nil,types:^asset.Types=nil,allocator:=context.allocator,branch:="",t:^remote.Machine=nil) -> vcs.Error {
    return client.project_workspace_add(p,root,s,from,why,host(types),allocator,branch,t)
}

sandbox_enter :: proc(root:string,s:^store.Store,why:^string=nil,types:^asset.Types=nil) -> vcs.Error {
    return client.sandbox_enter(root,s,why,host(types))
}

sandbox_leave :: proc(root:string,s:^store.Store,why:^string=nil,types:^asset.Types=nil) -> (changed:[]string,error:vcs.Error) {
    return client.sandbox_leave(root,s,why,host(types))
}

conflicts :: proc(w:^vcs.Workspace,types:^asset.Types,out:^[dynamic]Conflict_View,allocator:=context.temp_allocator) -> vcs.Error {
    return client.conflicts(w,host(types),out,allocator)
}

conflict_fields :: proc(w:^vcs.Workspace,types:^asset.Types,path:string,out:^[dynamic]Field_Conflict,allocator:=context.temp_allocator) -> (is_asset:bool,error:vcs.Error) {
    return client.conflict_fields(w,host(types),path,out,allocator)
}

resolve :: proc(w:^vcs.Workspace,types:^asset.Types,ask:Resolve,out:^[dynamic]Conflict_View,why:^string,allocator:=context.temp_allocator) -> (resolved:int,error:vcs.Error) {
    return client.resolve(w,host(types),ask,out,why,allocator)
}

file_detail :: proc(w:^vcs.Workspace,revision:vcs.Revision,path:string,out:^File_Detail,allocator:=context.temp_allocator) -> vcs.Error {
    return client.file_detail(w,revision,path,out,allocator,host())
}

detail_bytes :: proc(sides:[2][]u8,text:Detail_Text,out:^File_Detail,allocator:=context.temp_allocator) -> vcs.Error {
    return client.detail_bytes(sides,text,out,allocator,host())
}

// Prunes the operation log and sweeps the store, its caches kept as the engine
// at engine_root sets (cache.machine_policy), here and below.
prune :: proc(s:^store.Store,now:i64,engine_root:string) -> (result:store.Sweep_Result,error:vcs.Error) {
    return client.prune(s,now,cache.machine_policy(engine_root))
}

sweep :: proc(s:^store.Store,engine_root:string) -> (result:store.Sweep_Result,error:vcs.Error) {
    return client.sweep(s,cache.machine_policy(engine_root))
}

clean :: proc(s:^store.Store,t:^remote.Machine,now:i64,engine_root:string,cache_max:=CACHE_MAX) -> (cleaned:client.Cleaned,error:vcs.Error) {
    return client.clean(s,t,now,cache.machine_policy(engine_root),cache_max)
}

Branch_View :: client.Branch_View
CACHE_MAX :: client.CACHE_MAX
COMMIT_TEXT :: client.COMMIT_TEXT
COMMIT_TEXT_MIN :: client.COMMIT_TEXT_MIN
Changed :: client.Changed
Conflict_View :: client.Conflict_View
DETAIL_BYTES :: client.DETAIL_BYTES
DETAIL_LINE :: client.DETAIL_LINE
DETAIL_MARKS :: client.DETAIL_MARKS
DETAIL_ROWS :: client.DETAIL_ROWS
DETAIL_TEXT :: client.DETAIL_TEXT
Detail_Kind :: client.Detail_Kind
Detail_Row :: client.Detail_Row
Detail_Text :: client.Detail_Text
Field_Conflict :: client.Field_Conflict
Field_Kind :: client.Field_Kind
File_Detail :: client.File_Detail
Lock_View :: client.Lock_View
Log_Row :: client.Log_Row
Move_View :: client.Move_View
Project :: client.Project
Pulled :: client.Pulled
Repo_Main_State :: client.Repo_Main_State
Repo_View :: client.Repo_View
Resolve :: client.Resolve
Resolve_Whole :: client.Resolve_Whole
Set_Aside :: client.Set_Aside
Shared_Branch :: client.Shared_Branch
Switch_Plan :: client.Switch_Plan
REMOTE_SUFFIX :: client.REMOTE_SUFFIX
TOKEN_ENV :: client.TOKEN_ENV
Team_View :: client.Team_View
Token_View :: client.Token_View
Undone :: client.Undone
Workspace_Sync :: client.Workspace_Sync

amend :: client.amend
backup :: client.backup
backup_pending :: client.backup_pending
branch_close :: client.branch_close
branch_current :: client.branch_current
branch_lost_text :: client.branch_lost_text
branch_new :: client.branch_new
branch_protect :: client.branch_protect
branch_remove :: client.branch_remove
branch_removed_text :: client.branch_removed_text
branch_shared :: client.branch_shared
branches :: client.branches
branches_taken_text :: client.branches_taken_text
changes :: client.changes
commit :: client.commit
commit_text :: client.commit_text
committed_text :: client.committed_text
describe :: client.describe
diff :: client.diff
drop :: client.drop
files_ensure :: client.files_ensure
gitignore_text :: client.gitignore_text
hex :: client.hex
identity_load :: client.identity_load
lock :: client.lock
lock_at :: client.lock_at
locks_repo :: client.locks_repo
log :: client.log
member_text :: client.member_text
merge :: client.merge
moves :: client.moves
path_protect :: client.path_protect
project_close :: client.project_close
project_exists :: client.project_exists
project_forget :: client.project_forget
project_join :: client.project_join
project_link :: client.project_link
project_of :: client.project_of
project_sync_state :: client.project_sync_state
protected_text :: client.protected_text
push :: client.push
push_text :: client.push_text
pull :: client.pull
redo :: client.redo
repo_branches :: client.repo_branches
repo_find :: client.repo_find
restore :: client.restore
revert :: client.revert
revision_find :: client.revision_find
revision_resolve :: client.revision_resolve
role_of :: client.role_of
role_text :: client.role_text
sandbox_active :: client.sandbox_active
scopes_of :: client.scopes_of
scopes_words :: client.scopes_words
skipped_text :: client.skipped_text
snapshot :: client.snapshot
snapshot_authored :: client.snapshot_authored
split :: client.split
switch_plan :: client.switch_plan
switch_to :: client.switch_to
switched_text :: client.switched_text
sync_behind :: client.sync_behind
taken_text :: client.taken_text
team_branch_protect :: client.team_branch_protect
team_branch_remove :: client.team_branch_remove
team_find :: client.team_find
team_view :: client.team_view
undo :: client.undo
undo_why :: client.undo_why
unlock_repo :: client.unlock_repo
unmergeable :: client.unmergeable
when_text :: client.when_text
working_new :: client.working_new
workspace_over :: client.workspace_over
