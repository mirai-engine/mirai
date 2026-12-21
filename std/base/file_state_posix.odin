#+build !windows
package base

import "core:os"
import "core:sys/posix"
import "core:time"

// The kind, size and time of writing of what path names, following links. It
// stands for os.stat (docs/ODIN_WORKAROUNDS.md), which on macOS and the BSDs
// opens the path to learn its absolute name: tens of microseconds a call
// instead of one, a failure on a file that cannot be read, and a FIFO opened.
file_state :: proc(path:string) -> (state:File_State,error:os.Error) {
    name:[posix.PATH_MAX]u8
    if len(path)>=len(name) {return {},.Invalid_Path}
    for i in 0..<len(path) {
        if path[i]==0 {return {},.Invalid_Path}
        name[i]=path[i]
    }
    stat:posix.stat_t
    if posix.stat(cstring(&name[0]),&stat)!=.OK {
        #partial switch errno:=posix.errno();errno {
        case .ENOENT,.ENOTDIR: return {},.Not_Exist
        case .EACCES,.EPERM:   return {},.Permission_Denied
        case:                  return {},os.Platform_Error(i32(errno))
        }
    }
    state.kind=.Other
    if posix.S_ISREG(stat.st_mode) {
        state.kind=.File
    } else if posix.S_ISDIR(stat.st_mode) {
        state.kind=.Folder
    }
    state.size=u64(max(stat.st_size,0))
    state.modified=time.unix(i64(stat.st_mtim.tv_sec),i64(stat.st_mtim.tv_nsec))
    return state,nil
}
