package kai

import "core:os"
import win "core:sys/windows"

// The lock of a workspace: a file held open with an exclusive LockFileEx,
// which the system lets go when the process ends.
Lock :: struct {
    file:^os.File,
}

@(private)
lock_take :: proc(path:string) -> (lock:Lock,error:Error) {
    file,e:=os.open(path,{.Read,.Write,.Create})
    if e!=nil {return {},.Io}
    overlapped:win.OVERLAPPED
    if !win.LockFileEx(win.HANDLE(os.fd(file)),win.LOCKFILE_EXCLUSIVE_LOCK|win.LOCKFILE_FAIL_IMMEDIATELY,0,1,0,&overlapped) {
        os.close(file)
        return {},.Locked
    }
    return {file},.None
}

@(private)
lock_release :: proc(lock:^Lock) {
    if lock.file==nil {return}
    os.close(lock.file)
    lock^={}
}

// ReFS block cloning (FSCTL_DUPLICATE_EXTENTS_TO_FILE) is not used yet: a
// switch writes the file from the store instead.
file_clone :: proc(from,to:string) -> Error {
    return .Unsupported
}

// What tells a file from another that took its place with the same size and
// time: nothing here. A folder's listing gives no file index, and one read
// from the file alone would differ from it in every row.
@(private)
file_inode :: proc(info:os.File_Info) -> u64 {return 0}

// This machine's host name, in buffer; empty when the system gives none.
host_name :: proc(buffer:[]u8) -> string {
    name,found:=os.lookup_env("COMPUTERNAME",context.temp_allocator)
    if !found {return ""}
    return string(buffer[:copy(buffer,name)])
}
