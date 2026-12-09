#+build !windows
package base

import "base:runtime"
import "core:os"
import "core:strings"
import "core:time"

// The entries of the folder at path, "." and ".." left out, in the order the
// system gives them.
folder_list :: proc(path:string,allocator:runtime.Allocator) -> (entries:[]Folder_Entry,error:os.Error) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore=allocator==context.temp_allocator)
    listed:=os.read_all_directory_by_path(path,context.temp_allocator) or_return
    list:=make([dynamic]Folder_Entry,0,len(listed),allocator) or_return
    defer if error!=nil {
        for e in list {delete(e.name,allocator)}
        delete(list)
    }
    for info in listed {
        entry:=Folder_Entry{kind=.Other,size=u64(max(info.size,0)),modified=time.to_unix_nanoseconds(info.modification_time),inode=u64(info.inode)}
        #partial switch info.type {
        case .Regular:
            entry.kind=.File
            entry.executable=info.mode&os.Permissions_Execute_All!={}
        case .Directory:
            entry.kind=.Folder
        }
        entry.name=strings.clone(info.name,allocator) or_return
        append(&list,entry)
    }
    return list[:],nil
}
