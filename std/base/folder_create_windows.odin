package base

import "core:os"
import "core:strings"
import win "core:sys/windows"

// CreateDirectoryW inherits the parent ACL.
folder_create_new :: proc(path:string,perm:=os.Permissions_Default_Directory) -> os.Error {
    if path=="" || strings.index_byte(path,0)>=0 {return .Invalid_Path}
    native:=file_path(path) or_return
    name:=win.utf8_to_wstring(native,context.temp_allocator)
    if name==nil {return .Out_Of_Memory}
    if win.CreateDirectoryW(name,nil) {return nil}
    error:=win.GetLastError()
    if error==win.ERROR_ALREADY_EXISTS || error==win.ERROR_FILE_EXISTS {return .Exist}
    return os.Platform_Error(error)
}
