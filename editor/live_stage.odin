package editor

import "core:os"
import "core:slice"
import "core:strings"
import "mirai:asset"
import vcs "mirai:kai"
import "mirai:platform"
import "mirai:project"
import "mirai:store"

// A guest of a live session changes the project only through the host
// (live_submit). What its agents and imports write goes first to a stage: a
// folder outside the project with a copy of what they may change and what each
// file of it held, so that only the files whose content differs are proposed
// when they end. Nothing in a stage is built, scanned, published or loaded, and
// it is removed once proposed. Deleting and moving are not proposed.

LIVE_STAGE_FILES :: 1<<14  // files a stage holds at most
LIVE_STAGE_BYTES :: 256<<20 // maximum source bytes copied into a stage
LIVE_STAGE_DEPTH :: 16      // folders under the stage

Live_Stage :: struct {
    folder:string, // absolute, with forward slashes; "" when there is none
    // What each file of the copy held, by its path in the stage. Zero: an empty
    // stand-in for a file of the project the stage does not copy, which keeps
    // its name taken.
    before:map[string]store.Hash,
}

// A new empty stage under parent ("": the folder of the system for temporary files).
live_stage_open :: proc(stage:^Live_Stage,parent,pattern:string) -> bool {
    live_stage_close(stage)
    parent:=parent
    if parent=="" {
        ok:bool
        parent,ok=platform.path_temporary_folder(context.temp_allocator)
        if !ok {return false}
    }
    folder,error:=os.make_directory_temp(parent,pattern,context.temp_allocator)
    if error!=nil {return false}
    forward,_:=strings.replace_all(folder,"\\","/",context.temp_allocator)
    stage.folder=strings.clone(forward)
    return true
}

// Removes the stage with what it holds.
live_stage_close :: proc(stage:^Live_Stage) {
    if stage.folder!="" {_=os.remove_all(stage.folder)}
    delete(stage.folder)
    for path in stage.before {delete(path)}
    delete(stage.before)
    stage^={}
}

// Whether a path of a stage can name a file of the project: relative, with
// forward slashes, without empty, dot or dot-dot names, without a drive.
live_stage_path_valid :: proc(path:string) -> bool {
    return vcs.path_valid(path) && path[0]!='.' && !strings.contains(path,"/.")
}

// What a turn of an agent proposes: Odin sources of the game and editor modules.
live_stage_code_path :: proc(path:string) -> bool {
    names:=project.FOLDER_NAMES
    folder:=path[:max(strings.index_byte(path,'/'),0)]
    return (folder==names[.Game] || folder==names[.Editor]) && strings.has_suffix(path,".odin")
}

// Copies the code an agent may change (live_stage_code_path) from the project
// at root into the stage. "" when it was copied.
live_stage_copy_code :: proc(stage:^Live_Stage,root:string) -> string {
    names:=project.FOLDER_NAMES
    paths:=make([dynamic]string,context.temp_allocator)
    for folder in ([]project.Folder{.Game,.Editor}) {
        if !live_stage_files(root,names[folder],0,&paths) {return "The sources of the project are too many to stage"}
    }
    total:=0
    for path in paths {
        if !live_stage_code_path(path) {continue}
        data,error:=os.read_entire_file(project.path(root,path,allocator=context.temp_allocator),context.temp_allocator)
        if error!=nil {return strings.concatenate({path," could not be read to stage it"},context.temp_allocator)}
        total+=len(data)
        if total>LIVE_STAGE_BYTES {return "The sources of the project are too large to stage"}
        if !live_stage_put(stage,path,data) {return strings.concatenate({path," could not be staged"},context.temp_allocator)}
    }
    return ""
}

// Prepares the stage of an import into folder of the assets of a project
// (relative to them): every file under it that an earlier import of source
// (its name) wrote is copied, so the import finds its ids and what was edited
// in it, and every other file is an empty stand-in that keeps its name taken.
live_stage_copy_imported :: proc(stage:^Live_Stage,assets,folder,source:string) -> string {
    paths:=make([dynamic]string,context.temp_allocator)
    if !live_stage_files(assets,folder,0,&paths) {return "The folder holds too many files to import into it"}
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    names:=project.FOLDER_NAMES
    total:=0
    for path in paths {
        full:=project.path(assets,path,allocator=context.temp_allocator)
        staged:=project.path(names[.Assets],path,allocator=context.temp_allocator)
        _,info,imported,_:=asset.import_peek(full,&types)
        if !imported || strings.truncate_to_byte(string(info.source[:]),0)!=source {
            if !live_stage_put(stage,staged,nil,stand_in=true) {return strings.concatenate({path," could not be staged"},context.temp_allocator)}
            continue
        }
        data,error:=os.read_entire_file(full,context.temp_allocator)
        if error!=nil {return strings.concatenate({path," could not be read to stage it"},context.temp_allocator)}
        total+=len(data)
        if total>LIVE_STAGE_BYTES {return "What earlier imports of the source wrote is too large to stage"}
        if !live_stage_put(stage,staged,data) {return strings.concatenate({path," could not be staged"},context.temp_allocator)}
    }
    return ""
}

// The files of the stage whose content differs from what it was given, as
// changes for live_submit, with their data in allocator (live_stage_changes_free).
// keep chooses the paths that may be proposed; skipped counts the others the
// stage has that it was not given or that changed, removed those it was given
// that are gone. A stand-in written over is a problem: the stage was not to
// change it.
live_stage_changes :: proc(stage:^Live_Stage,keep:proc(path:string) -> bool,allocator:=context.allocator) -> (changes:[dynamic]Live_Change,skipped,removed:int,problem:string) {
    changes=make([dynamic]Live_Change,allocator)
    paths:=make([dynamic]string,context.temp_allocator)
    if !live_stage_files(stage.folder,"",0,&paths) {return changes,0,0,"The stage holds too many files to propose"}
    seen:=make(map[string]bool,context.temp_allocator)
    total:=0
    for path in paths {
        seen[path]=true
        full:=project.path(stage.folder,path,allocator=context.temp_allocator)
        data,error:=os.read_entire_file(full,allocator)
        if error!=nil {
            live_stage_changes_free(&changes,allocator)
            return changes,0,0,strings.concatenate({path," could not be read from the stage"},context.temp_allocator)
        }
        before,given:=stage.before[path]
        if given && before=={} {
            delete(data,allocator)
            if len(data)==0 {continue}
            live_stage_changes_free(&changes,allocator)
            return changes,0,0,strings.concatenate({path," holds a file of the project the stage did not copy"},context.temp_allocator)
        }
        if given && store.address_of_bytes(data)==before {delete(data,allocator);continue}
        if !keep(path) || !live_stage_path_valid(path) {delete(data,allocator);skipped+=1;continue}
        total+=len(data)
        if total>LIVE_STAGE_BYTES {
            delete(data,allocator)
            live_stage_changes_free(&changes,allocator)
            return changes,0,0,"The changes are too large to propose"
        }
        append(&changes,Live_Change{path=strings.clone(path,allocator),before=before,data=data})
    }
    for path,before in stage.before {
        if before!={} && path not_in seen {removed+=1}
    }
    return
}

live_stage_changes_free :: proc(changes:^[dynamic]Live_Change,allocator:=context.allocator) {
    for change in changes {delete(change.path,allocator);delete(change.data,allocator)}
    delete(changes^)
    changes^=nil
}

// Writes data at path of the stage and keeps what it holds; a stand-in is empty.
@(private="file")
live_stage_put :: proc(stage:^Live_Stage,path:string,data:[]u8,stand_in:=false) -> bool {
    if !live_stage_path_valid(path) || path in stage.before {return false}
    full:=project.path(stage.folder,path,allocator=context.temp_allocator)
    if folder:=full[:max(strings.last_index_byte(full,'/'),0)];folder!="" && !os.is_dir(folder) {
        if os.make_directory_all(folder)!=nil {return false}
    }
    if os.write_entire_file(full,data)!=nil {return false}
    stage.before[strings.clone(path)]=stand_in?{}:store.address_of_bytes(data)
    return true
}

// The regular files under relative of root, as paths relative to root with
// forward slashes, in order: names that start with a dot and links are
// left out. False past LIVE_STAGE_FILES files or LIVE_STAGE_DEPTH folders.
@(private="file")
live_stage_files :: proc(root,relative:string,depth:int,paths:^[dynamic]string) -> bool {
    if depth>LIVE_STAGE_DEPTH {return false}
    full:=project.path(root,relative,allocator=context.temp_allocator)
    entries,error:=os.read_all_directory_by_path(full,context.temp_allocator)
    if error!=nil {return depth==0 && !os.exists(full)}
    slice.sort_by(entries,proc(a,b:os.File_Info) -> bool {return a.name<b.name})
    for entry in entries {
        if entry.name=="" || entry.name[0]=='.' {continue}
        path:=project.path(relative,entry.name,allocator=context.temp_allocator)
        #partial switch entry.type {
        case .Directory:
            if !live_stage_files(root,path,depth+1,paths) {return false}
        case .Regular:
            if len(paths)>=LIVE_STAGE_FILES {return false}
            append(paths,path)
        }
    }
    return true
}
