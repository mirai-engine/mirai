#+build !windows
package base

import "core:os"
import "core:strings"
import "core:sys/posix"

// Only the caller that creates the folder may remove it on a later failure.
folder_create_new :: proc(path:string,perm:=os.Permissions_Default_Directory) -> os.Error {
    if path=="" || strings.index_byte(path,0)>=0 {return .Invalid_Path}
    name:=strings.clone_to_cstring(path,context.temp_allocator) or_return
    mode:=transmute(posix.mode_t)posix._mode_t(transmute(u32)perm)
    if posix.mkdir(name,mode)==.OK {return nil}
    errno:=posix.errno()
    if errno==.EEXIST {return .Exist}
    return os.Platform_Error(i32(errno))
}
