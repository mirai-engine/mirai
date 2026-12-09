package base

import "base:runtime"
import "core:os"
import "core:strings"
import win32 "core:sys/windows"

// The entries of the folder at path, "." and ".." left out, in the order the
// system gives them. It stands for os.read_all_directory_by_path
// (docs/ODIN_WORKAROUNDS.md), which on Windows opens every entry to state it:
// FindFirstFile hands out the kind, the size and the time of writing with each
// name, so a listing costs no call per file.
folder_list :: proc(path:string,allocator:runtime.Allocator) -> (entries:[]Folder_Entry,error:os.Error) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore=allocator==context.temp_allocator)
    native:=file_path(path) or_return
    pattern:=strings.concatenate({native,strings.has_suffix(native,"\\") || strings.has_suffix(native,"/") ? "*" : "\\*"},context.temp_allocator) or_return
    wide:=win32.utf8_to_wstring(pattern,context.temp_allocator)
    if wide==nil {return nil,.Out_Of_Memory}
    data:win32.WIN32_FIND_DATAW
    handle:=win32.FindFirstFileW(wide,&data)
    if handle==win32.INVALID_HANDLE_VALUE {
        return nil,win32.GetLastError()==win32.ERROR_FILE_NOT_FOUND || win32.GetLastError()==win32.ERROR_PATH_NOT_FOUND ? .Not_Exist : .Permission_Denied
    }
    defer win32.FindClose(handle)
    list:=make([dynamic]Folder_Entry,allocator)
    defer if error!=nil {
        for e in list {delete(e.name,allocator)}
        delete(list)
    }
    for {
        d:=&data
        if !(d.cFileName[0]=='.' && (d.cFileName[1]==0 || (d.cFileName[1]=='.' && d.cFileName[2]==0))) {
            name:=win32.wstring_to_utf8(win32.wstring(&d.cFileName[0]),-1,allocator) or_return
            entry:=Folder_Entry{name=name,kind=.File}
            if d.dwFileAttributes&win32.FILE_ATTRIBUTE_REPARSE_POINT!=0 {
                entry.kind=.Other
            } else if d.dwFileAttributes&win32.FILE_ATTRIBUTE_DIRECTORY!=0 {
                entry.kind=.Folder
            }
            entry.size=u64(d.nFileSizeHigh)<<32|u64(d.nFileSizeLow)
            entry.modified=win32.FILETIME_as_unix_nanoseconds(d.ftLastWriteTime)
            if _,e:=append(&list,entry);e!=nil {
                delete(name,allocator)
                return nil,.Out_Of_Memory
            }
        }
        if !win32.FindNextFileW(handle,&data) {break}
    }
    return list[:],nil
}
