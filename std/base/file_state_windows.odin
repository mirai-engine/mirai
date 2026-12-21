package base

import "base:runtime"
import "core:os"

// The kind, size and time of writing of what path names, following links. On
// Windows os.stat reads them with GetFileAttributesExW and opens only a link.
file_state :: proc(path:string) -> (state:File_State,error:os.Error) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    native:=file_path(path) or_return
    info:=os.stat(native,context.temp_allocator) or_return
    state.kind=.Other
    #partial switch info.type {
    case .Regular:   state.kind=.File
    case .Directory: state.kind=.Folder
    }
    state.size=u64(max(info.size,0))
    state.modified=info.modification_time
    return state,nil
}
