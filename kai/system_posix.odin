#+build darwin, linux
package kai

import "core:os"
import "core:strings"
import "core:sync"
import "core:sys/posix"
import "core:thread"
import "core:time"

// A request to stop this process: SIGTERM or SIGINT, which stop_listen keeps
// from every thread started after it and a thread of its own waits for.
Stop :: struct {
    asked:sync.Sema, // posted once a signal came
}

@(private="file")
stop_signals :: proc() -> (set:posix.sigset_t) {
    posix.sigemptyset(&set)
    posix.sigaddset(&set,.SIGTERM)
    posix.sigaddset(&set,.SIGINT)
    return
}

// Begins to listen for a stop, before the process starts any other thread:
// each inherits the mask that leaves the signals to the one that waits.
stop_listen :: proc(s:^Stop) -> bool {
    set:=stop_signals()
    if posix.pthread_sigmask(.BLOCK,&set,nil)!=.NONE {return false}
    return thread.create_and_start_with_poly_data(s,proc(s:^Stop) {
        set:=stop_signals()
        signal:posix.Signal
        for posix.sigwait(&set,&signal)!=.NONE {}
        sync.sema_post(&s.asked)
    },self_cleanup=true)!=nil
}

// Whether a stop was asked, waited for up to wait.
stop_asked :: proc(s:^Stop,wait:time.Duration) -> bool {
    if !sync.sema_wait_with_timeout(&s.asked,wait) {return false}
    sync.sema_post(&s.asked)
    return true
}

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

@(private) FILE_CLONE_AVAILABLE :: true

// What tells a file from another that took its place with the same size and
// time: its inode.
@(private)
file_inode :: proc(info:os.File_Info) -> u64 {return u64(info.inode)}

@(private)
file_rename :: proc(from,to:string) -> bool {return os.rename(from,to)==nil}

// This machine's host name, in buffer; empty when the system gives none.
host_name :: proc(buffer:[]u8) -> string {
    if len(buffer)<2 || posix.gethostname(raw_data(buffer),uint(len(buffer)-1))!=.OK {return ""}
    n:=0
    for n<len(buffer) && buffer[n]!=0 {n+=1}
    return string(buffer[:n])
}
