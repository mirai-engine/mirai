#+build darwin, linux
package kai

import "core:os"
import "core:strings"
import "core:sys/posix"

// The lock of a workspace: a file held open with an exclusive flock, which
// the system lets go when the process ends.
Lock :: struct {
    file:^os.File,
}

@(private)
lock_take :: proc(path:string) -> (lock:Lock,error:Error) {
    file,e:=os.open(path,{.Read,.Write,.Create})
    if e!=nil {return {},.Io}
    if !flock_exclusive(os.fd(file)) {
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

// What tells a file from another that took its place with the same size and
// time: its inode.
@(private)
file_inode :: proc(info:os.File_Info) -> u64 {return u64(info.inode)}

// This machine's host name, in buffer; empty when the system gives none.
host_name :: proc(buffer:[]u8) -> string {
    if len(buffer)<2 || posix.gethostname(raw_data(buffer),uint(len(buffer)-1))!=.OK {return ""}
    n:=0
    for n<len(buffer) && buffer[n]!=0 {n+=1}
    return string(buffer[:n])
}
