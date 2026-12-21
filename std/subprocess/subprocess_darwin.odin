#+build darwin
#+private
package subprocess

import "core:c"
import "core:os"
import "core:sys/darwin"
import "core:sys/kqueue"
import "core:sys/posix"
import "core:time"

// Returns once parent ended, also when it already had.
parent_wait :: proc(parent:posix.pid_t) {
    queue,error:=kqueue.kqueue()
    if error!=nil {return}
    change:=[]kqueue.KEvent{{ident=uintptr(parent),filter=.Proc,flags={.Add},fflags={fproc={.Exit}}}}
    // Watched while it is still the parent, it is that process and not a later one with its pid.
    if _,add_error:=kqueue.kevent(queue,change,nil,nil);add_error!=nil || posix.getppid()!=parent {return}
    happened:[1]kqueue.KEvent
    for {
        if _,wait_error:=kqueue.kevent(queue,nil,happened[:],nil);wait_error!=.EINTR {return}
    }
}

// The flavor 4 of proc_pid_rusage, with only the fields read named.
Rusage_Info_V4 :: struct {
    uuid:[16]u8,
    times:[6]u64, // user and system, idle and interrupt wakeups, pageins, wired size
    resident_size,phys_footprint:u64,
    proc_start_abstime,proc_exit_abstime:u64,
    later:[18]u64, // user and system times of the children it waited for, the rest of theirs, disk, QoS times, billed and serviced, logical writes
    lifetime_max_phys_footprint:u64,
    last:[6]u64,
}
#assert(size_of(Rusage_Info_V4)==296)

// A child that exited and was not reaped keeps its usage. Its times are
// ticks of mach_absolute_time, which os.process_wait takes for 20 MHz ones
// (darwin_cpu_ticks, ODIN_WORKAROUNDS): on Apple silicon they are 24 MHz.
_exit_usage :: proc(process:^Process) -> (peak:i64,cpu:time.Duration) {
    usage:Rusage_Info_V4
    if darwin.proc_pid_rusage(posix.pid_t(process.pid),.V4,&usage)!=0 {return}
    timebase:Timebase
    if mach_timebase_info(&timebase)==0 && timebase.denom>0 {
        ticks:=u128(usage.times[0])+u128(usage.times[1])+u128(usage.later[0])+u128(usage.later[1])
        cpu=time.Duration(ticks*u128(timebase.numer)/u128(timebase.denom))
    }
    return i64(usage.lifetime_max_phys_footprint),cpu
}

// What a tick of mach_absolute_time is in nanoseconds: numer/denom.
Timebase :: struct {numer,denom:u32}

foreign import system "system:System"

@(default_calling_convention="c")
foreign system {
    mach_timebase_info :: proc(info:^Timebase) -> c.int ---
}

// An ended process that is not reaped still answers: it holds nothing.
_memory_held :: proc(pid:int) -> (now,peak:i64,ok:bool) {
    usage:Rusage_Info_V4
    if darwin.proc_pid_rusage(posix.pid_t(pid),.V4,&usage)!=0 || usage.proc_exit_abstime!=0 {return}
    return i64(usage.phys_footprint),i64(usage.lifetime_max_phys_footprint),true
}

// _IOR('f',127,int) of sys/filio.h.
FIONREAD :: 0x4004667f

// The bytes a pipe holds to be read; -1 when it cannot tell.
pipe_unread :: proc(file:^os.File) -> int {
    count:c.int
    if ioctl(posix.FD(os.fd(file)),FIONREAD,&count)==-1 {return -1}
    return int(count)
}

// sys/proc_info.h: the entry returned by PROC_PIDLISTFDS.
Descriptor_Info :: struct {fd:posix.FD,kind:u32}
#assert(size_of(Descriptor_Info)==8)

descriptors_close :: proc(ready:posix.FD) {
    // The forked watcher has one thread and opens no descriptors here. Keeping its ready
    // pipe open distinguishes an empty batch from a failed query and lets it signal last.
    entries:[64]Descriptor_Info
    pid:=posix.getpid()
    for {
        bytes:=darwin.proc_pidinfo(pid,.LISTFDS,0,&entries,size_of(entries))
        if bytes<=0 {break}
        for entry in entries[:int(bytes)/size_of(Descriptor_Info)] {
            if entry.fd!=ready {_=posix.close(entry.fd)}
        }
        if bytes<size_of(entries) {return}
    }

    // If the kernel could not list our descriptors, close them by number instead.
    limit:posix.rlimit
    count:=1024
    if posix.getrlimit(.NOFILE,&limit)==.OK {count=int(min(limit.rlim_cur,1<<20))}
    for fd in 0..<count {
        if posix.FD(fd)!=ready {_=posix.close(posix.FD(fd))}
    }
}

// The process of core:os holds no handle on macOS.
process_close :: proc(process:os.Process) {}
