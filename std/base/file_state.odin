package base

import "core:os"
import "core:time"

// What a path names, following links, as file_state states it.
File_State :: struct {
    kind:Folder_Entry_Kind,
    size:u64, // bytes, of a file
    modified:time.Time,
}

// Whether path names a file, following links. It stands for os.is_file, as
// file_state stands for os.stat.
is_file :: proc(path:string) -> bool {
    state,error:=file_state(path)
    return error==nil && state.kind==.File
}

// Whether path names a folder, following links. It stands for os.is_dir.
is_folder :: proc(path:string) -> bool {
    state,error:=file_state(path)
    return error==nil && state.kind==.Folder
}

// When the file or folder at path was last written. It stands for
// os.modification_time_by_path.
file_modified :: proc(path:string) -> (time.Time,os.Error) {
    state,error:=file_state(path)
    return state.modified,error
}
