package build

import "core:os"
import "core:strings"
import "core:sync"
import "mirai:cook/shaders"
import "mirai:project"
import "mirai:std/base"

// Whether a copy of a project takes a path of its generated folder (relative
// to it, with forward slashes) as what a build of the project left: the
// generated world, the work of the builds (what each compile read, its stamp
// and its objects), the plugin libraries with their stages and stamps, and the
// library of every target but the game. The build of the copy checks them as
// a build checks its own, the paths of a project counting relative to it
// (fingerprint), so it keeps what its sources still give and builds the rest.
// Locks are never taken.
@(private)
build_state_kept :: proc(relative:string) -> bool {
    if strings.has_suffix(relative,".lock") || strings.has_suffix(relative,".owner") {return false}
    first,_,_:=strings.partition(relative,"/")
    switch first {
    case "build","gen","plugins",project.SHADERS_BUILT: return true
    case "shader-cache":
        bindings :: "shader-cache/bindings"
        if relative==first || relative=="shader-cache/"+shaders.STAMP_FILE || relative==bindings {return true}
        if !strings.has_prefix(relative,bindings+"/") {return false}
        name:=relative[len(bindings)+1:]
        return !strings.contains(name,"/") && strings.has_suffix(name,".digest")
    }
    names:=TARGET_NAMES
    for name,target in names {
        if target!=.Game && relative==project.library_file(name,context.temp_allocator) {return true}
    }
    return false
}

// Copies only the reusable products of a previous local build into a fresh
// project. Its link records own their object folders, so rebase every record
// before the new build can read it or remove any superseded objects.
build_state_copy :: proc(source,copy:string,stop:^bool=nil) -> bool {
    from,to:=slashes(source,context.temp_allocator),slashes(copy,context.temp_allocator)
    if from==to {return false}
    root:=project.folder_path(source,.Generated,context.temp_allocator)
    info,err:=os.lstat(root,context.temp_allocator)
    if err==.Not_Exist {return true}
    if err!=nil || info.type!=.Directory {return false}
    generated:=project.folder_path(copy,.Generated,context.temp_allocator)
    if os.make_directory_all(generated)!=nil {return false}
    walker:=os.walker_create(root)
    defer os.walker_destroy(&walker)
    for entry in os.walker_walk(&walker) {
        if stop!=nil && sync.atomic_load(stop) {return false}
        if entry.fullpath=="" {continue}
        relative,e:=os.get_relative_path(root,entry.fullpath,context.temp_allocator)
        if e!=nil {return false}
        relative=slashes(relative,context.temp_allocator)
        if !build_state_kept(relative) {
            if entry.type==.Directory {os.walker_skip_dir(&walker)}
            continue
        }
        dest:=project.path(generated,relative,allocator=context.temp_allocator)
        #partial switch entry.type {
        case .Directory:
            if os.make_directory_all(dest)!=nil {return false}
        case .Regular:
            first,_,_:=strings.partition(relative,"/")
            if (first=="build" || first=="plugins") && (strings.has_suffix(entry.name,".json") || strings.has_suffix(entry.name,".stamp") || strings.has_suffix(entry.name,".link")) {
                data,error:=os.read_entire_file(entry.fullpath,context.temp_allocator)
                if error!=nil {return false}
                text,_:=strings.replace_all(string(data),from,to,context.temp_allocator)
                when ODIN_OS==.Windows {
                    // A record of the compiler names them with escaped backslashes.
                    a,_:=strings.replace_all(from,"/",`\\`,context.temp_allocator)
                    b,_:=strings.replace_all(to,"/",`\\`,context.temp_allocator)
                    text,_=strings.replace_all(text,a,b,context.temp_allocator)
                }
                // A moved project can still point at another checkout's objects.
                // Replacing a link record also removes its previous object folder.
                if strings.has_suffix(entry.name,".link") {
                    _,_,rest:=strings.partition(text,"\n")
                    folder,_,_:=strings.partition(rest,"\n")
                    if !project.path_same(os.dir(strings.trim_space(folder)),objects_root(to,context.temp_allocator)) {continue}
                }
                if os.write_entire_file(dest,text)!=nil {return false}
            } else if !base.file_clone(entry.fullpath,dest,entry.mode) && os.copy_file(dest,entry.fullpath)!=nil {return false}
            if os.change_times(dest,entry.access_time,entry.modification_time)!=nil {return false}
        }
    }
    _,error:=os.walker_error(&walker)
    return error==nil
}

// What of a project's generated folder a build and
// its shaders make again: the folders cache_clean removes, beside the
// libraries of every target but the game. Its Kai workspace (kai), its locks
// and what an editor keeps for a person (chats, thumbnails, the session) are
// not among them.
CACHE_FOLDERS :: [?]string{"build","gen","plugins","shaders","shader-cache","cache"}

// Removes what a build of the project at root left (CACHE_FOLDERS and the
// libraries), so its next opening makes them all again: how many it removed,
// or the error of the first that could not be removed.
cache_clean :: proc(root:string) -> (removed:int,error:os.Error) {
    generated:=project.folder_path(root,.Generated,context.temp_allocator)
    entries:=make([dynamic]string,context.temp_allocator)
    for folder in CACHE_FOLDERS {append(&entries,folder)}
    names:=TARGET_NAMES
    for name,target in names {
        if target!=.Game {append(&entries,project.library_file(name,context.temp_allocator))}
    }
    for entry in entries {
        path:=project.path(generated,entry,allocator=context.temp_allocator)
        if !os.exists(path) {continue}
        os.remove_all(path) or_return
        removed+=1
    }
    return
}
