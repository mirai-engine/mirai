package workspace

import "core:fmt"
import "core:io"
import "core:os"
import "core:strings"
import "core:strconv"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:std/subprocess"

// The checkouts of one repository share what is costly to download or to
// build: the dependencies of .deps and the caches under .mirai/cache, kept by
// the main checkout (project.shared_root).

// The .deps of root, or the one of the main checkout when root has none. A
// checkout without either gets its own: that is where installs write.
deps_folder :: proc(root:string,allocator:=context.allocator) -> string {
    own:=join(root,".deps")
    if base.is_folder(own) {return slashes(own,allocator)}
    shared:=join(project.shared_root(root,context.temp_allocator),".deps")
    if base.is_folder(shared) {return slashes(shared,allocator)}
    return slashes(own,allocator)
}

// A cache every checkout of the repository shares: <main>/.mirai/cache/<name>.
cache_folder :: proc(root,name:string,allocator:=context.allocator) -> string {
    return slashes(join(project.shared_root(root,context.temp_allocator),".mirai","cache",name),allocator)
}

// The Odin compiler pinned under the deps of root, when it is there.
deps_compiler :: proc(root:string,allocator:=context.allocator) -> (path:string,found:bool) {
    deps:=deps_folder(root,context.temp_allocator)
    executable:=strings.concatenate({"odin",project.EXECUTABLE_SUFFIX},context.temp_allocator)
    for folder in ([3]string{"odin/dist","linux-amd64/odin","odin"}) {
        candidate:=join(deps,folder,executable)
        if base.is_file(candidate) {return slashes(candidate,allocator),true}
    }
    return "",false
}

// A lock between processes: who holds it is the only one that runs what it
// guards, whatever checkout it comes from. The system releases it when its
// process ends.
@(private)
Lock_Mode :: enum {Exclusive,Build,Observer}

Lock :: struct {
    handle:uintptr,
    owner:string, // file that names who holds it
    held:bool,
    next:^Lock,   // what is released with it
    heartbeat:^Build_Heartbeat,
}

// Blocks until the lock of path is free and takes it. notice runs once, with
// what the holder wrote, when the lock is busy. what names this holder.
lock_acquire :: proc(path,what:string,notice:proc(holder:string)=nil,wait_output:io.Writer={}) -> (lock:Lock,ok:bool) {
    folder:=os.dir(path)
    if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {return}
    owner:=strings.concatenate({path,".owner"},context.allocator)
    noticed:=false
    for {
        handle,taken,failed:=lock_try(path)
        if failed {delete(owner);return}
        if taken {
            lock={handle=handle,owner=owner,held=true}
            _=os.write_entire_file(owner,transmute([]u8)what)
            return lock,true
        }
        if !noticed && (notice!=nil || wait_output.procedure!=nil) {
            written,_:=os.read_entire_file(owner,context.temp_allocator)
            holder:=strings.trim_space(string(written))
            if notice!=nil {notice(holder)}
            if wait_output.procedure!=nil {
                age:time.Duration
                if info,error:=os.stat(owner,context.temp_allocator);error==nil {
                    age=max(time.diff(info.modification_time,time.now()),0)
                }
                fmt.wprintfln(wait_output,"mirai: waiting for %s held by %s for %v",
                    os.base(path),holder if holder!="" else "another process",
                    age-age%time.Second)
            }
            noticed=true
        }
        time.sleep(250*time.Millisecond)
    }
}

lock_release :: proc(lock:^Lock) {
    if lock.next!=nil {
        lock_release(lock.next)
        free(lock.next)
        lock.next=nil
    }
    if !lock.held {return}
    if pulse:=lock.heartbeat;pulse!=nil {
        sync.sema_post(&pulse.done)
        thread.destroy(pulse.worker)
        free(pulse)
    }
    if lock.owner!="" {
        _=os.remove(lock.owner)
        delete(lock.owner)
    }
    lock_close(lock.handle)
    lock^={}
}

// Lets go of the lock in this process without freeing it: a child that
// inherited its handle (subprocess.start, detached) holds it until it ends,
// and its owner file stays.
lock_hand_over :: proc(lock:^Lock) {
    if !lock.held {return}
    lock_close(lock.handle,hand_over=true)
    delete(lock.owner)
    lock^={}
}

// Takes the lock of path when it is free. When it is busy, holder is what
// its holder wrote; failed when the lock cannot be made at all.
lock_take :: proc(path,what:string) -> (lock:Lock,taken:bool,holder:string,failed:bool) {
    folder:=os.dir(path)
    if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {return {},false,"",true}
    owner:=strings.concatenate({path,".owner"},context.allocator)
    handle,ok,try_failed:=lock_try(path)
    if !ok {
        delete(owner)
        if try_failed {return {},false,"",true}
        written,_:=os.read_entire_file(strings.concatenate({path,".owner"},context.temp_allocator),context.temp_allocator)
        return {},false,strings.trim_space(string(written)),false
    }
    _=os.write_entire_file(owner,transmute([]u8)what)
    return {handle=handle,owner=owner,held=true},true,"",false
}

// Waits until the lock of path is free, without taking it, for at most limit
// (zero: no limit). notice runs once, with what the holder wrote, when it is
// busy. false when the limit passed first.
lock_wait :: proc(path:string,notice:proc(holder:string)=nil,limit:=time.Duration(0)) -> bool {
    start:=time.tick_now()
    noticed:=false
    for {
        handle,taken,failed:=lock_try(path)
        if failed {return true}
        if taken {lock_close(handle);return true}
        if !noticed && notice!=nil {
            holder,_:=os.read_entire_file(strings.concatenate({path,".owner"},context.temp_allocator),context.temp_allocator)
            notice(strings.trim_space(string(holder)))
            noticed=true
        }
        if limit>0 && time.tick_since(start)>=limit {return false}
        time.sleep(250*time.Millisecond)
    }
}

// The locks every checkout of the repository shares: <main>/.mirai/cache/locks/<name>.
lock_path :: proc(root,name:string,allocator:=context.allocator) -> string {
    return slashes(join(cache_folder(root,"locks",context.temp_allocator),name),allocator)
}

// Compilations exclude each other only in folders they write. Their shared
// activity lock lets measurements detect them. BUILD_NOTE names the last build
// (builds_since). What measures time holds MEASURE_LOCK only while it times,
// and starts once no compilation runs and no GPU work of another runs
// (measure_try, gpu_work). While it runs, what would put work on the GPU and
// is not part of it waits for it to end, and what uses no GPU runs at low
// priority (measured). A process whose MEASURE_ENV is set is part of a
// measurement (its children) while that one holds MEASURE_LOCK: it neither
// takes MEASURE_LOCK nor waits for it. MEASURE_ENV holds the pid of the
// holder, which is also what the holder wrote first in the lock
// (measure_holder): a process that is no child of the measurement, like the
// editor of a session a command of it calls, is told that pid and runs as
// part of it while the lock says the same (measurement_holds). A process
// takes its GPU turn before MEASURE_LOCK, never after, and its turn says it
// is idle while it waits for MEASURE_LOCK (measure_try): what holds the
// measurement never waits for room on the GPU, and no measurement waits for
// what waits for it.
BUILD_ACTIVITY_LOCK :: "build-activity.lock"
BUILD_FOLDER_LOCK :: ".mirai/build-turn.lock"
BUILD_NOTE :: "build.last"
IMPORT_LOCK :: "import.lock"
MEASURE_LOCK :: "measure.lock"
MEASURE_ENV :: "MIRAI_MEASURE"

// Borrow an existing project's generated files only between CLI builds.
// Private guest builds have no CLI turn. Never create metadata for them.
build_borrow :: proc(folder:string) -> (lock:Lock,ok:bool) {
    path:=join(folder,BUILD_FOLDER_LOCK)
    info,error:=os.lstat(path,context.temp_allocator)
    if error==.Not_Exist {return {},true}
    if error!=nil || info.type!=.Regular {return}
    handle,taken,_:=lock_try(path)
    return Lock{held=taken,handle=handle},taken
}

// Only the process doing the import takes the turn. Its launcher can wait
// for it without holding the lock, and the OS releases it if the importer dies.
import_lock :: proc(root,scope:string,output:io.Writer) -> (Lock,bool) {
    path:=lock_path(root,IMPORT_LOCK,context.temp_allocator)
    return lock_acquire(path,fmt.tprintf("pid %d, mirai import in %s",os.get_pid(),scope),
        wait_output=output)
}

// Whether this process is part of a measurement: its MEASURE_ENV is set.
measuring :: proc() -> bool {
    return measurement(context.temp_allocator)!=""
}

// The measurement this process is part of, as MEASURE_ENV names it; "" outside one.
measurement :: proc(allocator:=context.allocator) -> string {
    value,_:=os.lookup_env(MEASURE_ENV,allocator)
    return value
}

// What the holder of MEASURE_LOCK writes in it: its pid, as MEASURE_ENV gives
// it to its children, and what it measures.
measure_holder :: proc(what:string,allocator:=context.temp_allocator) -> string {
    return fmt.aprintf("pid %d, %s",os.get_pid(),what,allocator=allocator)
}

// Whether the measurement a caller says it is part of (its MEASURE_ENV)
// holds MEASURE_LOCK now.
measurement_holds :: proc(root,measurement:string) -> bool {
    if measurement=="" {return false}
    held,holder,_:=lock_holder(lock_path(root,MEASURE_LOCK,context.temp_allocator),context.temp_allocator)
    return held && strings.has_prefix(holder,fmt.tprintf("pid %s,",measurement))
}

@(private)
Build_Heartbeat :: struct {
    path:string,
    done:sync.Sema,
    worker:^thread.Thread,
}

@(private)
BUILD_HEARTBEAT_INTERVAL :: 5*time.Second
@(private)
BUILD_HEARTBEAT_LIMIT :: 2*time.Minute

@(private)
build_heartbeat :: proc(pulse:^Build_Heartbeat) {
    for !sync.sema_wait_with_timeout(&pulse.done,BUILD_HEARTBEAT_INTERVAL) {
        now:=time.now()
        _=os.change_times(pulse.path,now,now)
        free_all(context.temp_allocator)
    }
}

// A dead owner releases the kernel lock. A living owner with an expired pulse
// still owns its open file and could resume writing, so its folder fails closed.
@(private)
build_owner_stalled :: proc(owner,holder:string,now:time.Time) -> bool {
    if !strings.has_prefix(holder,"pid ") {return false}
    comma:=strings.index_byte(holder,',')
    if comma<5 {return false}
    pid,valid:=strconv.parse_int(holder[4:comma],10)
    if !valid || pid<=0 {return false}
    if !subprocess.process_alive(pid) {return true}
    modified,error:=base.file_modified(owner)
    return error==nil && time.diff(modified,now)>=BUILD_HEARTBEAT_LIMIT
}

@(private)
build_folder_acquire :: proc(folder,owner:string,notice:proc(holder:string)) -> (lock:Lock,ok:bool) {
    path:=join(folder,BUILD_FOLDER_LOCK)
    owner_path:=fmt.tprintf("%s.owner",path)
    waited:=time.tick_now()
    noticed:=false
    for {
        // lock_take replaces a dead process's owner record under the same kernel lock.
        lock,taken,written,failed:=lock_take(path,owner)
        if failed {return {},false}
        if taken {
            pulse,no_memory:=new(Build_Heartbeat)
            if no_memory!=nil {
                lock_release(&lock)
                return {},false
            }
            pulse.path=lock.owner
            pulse.worker=thread.create_and_start_with_poly_data(pulse,build_heartbeat)
            if pulse.worker==nil {
                free(pulse)
                lock_release(&lock)
                return {},false
            }
            lock.heartbeat=pulse
            return lock,true
        }
        if !noticed {
            if notice!=nil {notice(written)}
            noticed=true
        }
        if time.tick_since(waited)>=time.Second && build_owner_stalled(owner_path,written,time.now()) {
            fmt.eprintfln("mirai: build in %s has a stale heartbeat (%s)",folder,written)
            return {},false
        }
        time.sleep(250*time.Millisecond)
    }
}

// Locks the folders a compilation writes, in order, and publishes its activity.
// Independent project builds share the activity lock without waiting on each other.
build_acquire :: proc(root,what:string,folders:[]string,notice:proc(holder:string)=nil) -> (lock:Lock,ok:bool) {
    defer if !ok {lock_release(&lock)}
    owner:=fmt.tprintf("pid %d, %s",os.get_pid(),what)
    for folder,i in folders {
        repeated:=false
        for other in folders[:i] {repeated||=project.path_same(folder,other)}
        if repeated {continue}
        taken,held:=build_folder_acquire(folder,owner,notice)
        if !held {return lock,false}
        next,no_memory:=new(Lock)
        if no_memory!=nil {
            lock_release(&taken)
            return lock,false
        }
        next^=taken
        next.next=lock.next
        lock.next=next
    }
    activity:=lock_path(root,BUILD_ACTIVITY_LOCK,context.temp_allocator)
    folder:=os.dir(activity)
    if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {return lock,false}
    for {
        handle,taken,failed:=lock_try(activity,.Build)
        if failed {return lock,false}
        if taken {lock.handle,lock.held=handle,true;break}
        time.sleep(10*time.Millisecond)
    }
    _=serial.file_write_atomic(lock_path(root,BUILD_NOTE,context.temp_allocator),transmute([]u8)owner)
    return lock,true
}

// Whether a build holds the shared activity lock now.
build_active :: proc(root:string) -> bool {
    path:=lock_path(root,BUILD_ACTIVITY_LOCK,context.temp_allocator)
    handle,taken,failed:=lock_try(path,.Observer)
    if taken {lock_close(handle)}
    return !taken && !failed
}

// Whether a compilation is active or started since the given time.
builds_since :: proc(root:string,since:time.Time) -> bool {
    if build_active(root) {return true}
    info,error:=os.stat(lock_path(root,BUILD_NOTE,context.temp_allocator),context.temp_allocator)
    return error==nil && time.diff(since,info.modification_time)>=0
}

// What a process does about the measurement that holds MEASURE_LOCK: Run when
// none does or it is part of it (this process, the measurement its MEASURE_ENV
// names, or part_of, a caller's MEASURE_ENV); else Wait for it to end when it
// would put work on the GPU (gpu), and Low, at low priority, when it uses
// none. holder: what the holder of MEASURE_LOCK wrote.
Measured :: enum u8 {Run,Low,Wait}

measured :: proc(root:string,gpu:bool,part_of:="",allocator:=context.allocator) -> (what:Measured,holder:string) {
    held,written,_:=lock_holder(lock_path(root,MEASURE_LOCK,context.temp_allocator),context.temp_allocator)
    if !held {return .Run,""}
    for pid in ([3]string{fmt.tprintf("%d",os.get_pid()),measurement(context.temp_allocator),part_of}) {
        if pid!="" && strings.has_prefix(written,fmt.tprintf("pid %s,",pid)) {return .Run,""}
    }
    if written=="" {written="a process that does not say which"}
    return gpu?.Wait:.Low,strings.clone(written,allocator)
}

// Waits while a measurement makes what puts work on the GPU wait (measured),
// at most limit (zero: no limit). notice runs once, with its holder; stop,
// asked while it waits, ends the wait. false when the limit or stop came
// first.
measurement_wait :: proc(root:string,part_of:="",notice:proc(holder:string)=nil,limit:=time.Duration(0),stop:proc(user:rawptr)->bool=nil,user:rawptr=nil) -> bool {
    start:=time.tick_now()
    noticed:=false
    for {
        what,holder:=measured(root,true,part_of,context.temp_allocator)
        if what!=.Wait {return true}
        if !noticed && notice!=nil {
            notice(holder)
            noticed=true
        }
        if limit>0 && time.tick_since(start)>=limit || stop!=nil && stop(user) {return false}
        time.sleep(250*time.Millisecond)
    }
}

// Whether the lock of path is held, what its holder wrote and when it took
// it. Not held when it is free or cannot be made, whatever an owner file left
// by a process that ended says.
lock_holder :: proc(path:string,allocator:=context.allocator) -> (held:bool,holder:string,since:time.Time) {
    handle,taken,failed:=lock_try(path)
    if taken {lock_close(handle)}
    if taken || failed {return}
    owner:=strings.concatenate({path,".owner"},context.temp_allocator)
    written,_:=os.read_entire_file(owner,context.temp_allocator)
    text:=strings.trim_space(string(written))
    if info,error:=os.stat(owner,context.temp_allocator);error==nil {since=info.modification_time}
    return true,strings.clone(text,allocator),since
}

// What a measurement that has not started waits for.
Measure_Wait :: enum u8 {None,Measurement,Build,Gpu}

// A wait of measure_try that has no limit.
MEASURE_WAIT_ALL :: time.Duration(1<<62)

// Starts a measurement that waits at most wait (zero: not at all): takes
// MEASURE_LOCK and then waits for the compilations that run and for the GPU
// work of others in flight (gpu_work); compilations that start later run at
// low priority, and GPU work waits for it to end (measured). notice runs once
// for each thing it waits for, with its holder. While it waits, the GPU turn
// this process holds says it is open and idle, as it says again how it was
// when it returns: the measurement that runs, or the one that waits for this
// one's GPU work, never waits for it. When the time runs out, why is what it
// waited for and holder who holds it. A lock that cannot be made
// does not stop it, nor does being part of a measurement that holds it, the
// one of this process (its MEASURE_ENV) or of the caller it measures for
// (part_of): lock is then not held.
measure_try :: proc(root,what:string,wait:=time.Duration(0),part_of:="",notice:proc(why:Measure_Wait,holder:string)=nil) -> (lock:Lock,ok:bool,holder:string,why:Measure_Wait) {
    if measurement_holds(root,measurement(context.temp_allocator)) || measurement_holds(root,part_of) {return {},true,"",.None}
    start:=time.tick_now()
    Waited :: struct {told:bit_set[Measure_Wait],idled,began:bool,root:string}
    waited:=Waited{root=root}
    defer if waited.idled {gpu_turn_mark(root,os.get_pid(),false)}
    tell :: proc(waited:^Waited,notice:proc(why:Measure_Wait,holder:string),why:Measure_Wait,holder:string) {
        if !waited.began {
            waited.began=true
            _,_,turn:=gpu_turn_owner(waited.root,os.get_pid(),-1)
            if turn!="" && !gpu_holder_open(turn) {waited.idled=gpu_turn_mark(waited.root,os.get_pid(),true)>=0}
        }
        if why in waited.told || notice==nil {return}
        notice(why,holder!=""?holder:"a process that does not say which")
        waited.told+={why}
    }
    measure_path:=lock_path(root,MEASURE_LOCK,context.temp_allocator)
    for {
        taken,failed:bool
        lock,taken,holder,failed=lock_take(measure_path,what)
        if failed {return {},true,"",.None}
        if taken {break}
        left:=wait-time.tick_since(start)
        if left<=0 {return {},false,holder,.Measurement}
        tell(&waited,notice,.Measurement,holder)
        lock_wait(measure_path,nil,left)
    }
    for build_active(root) {
        holder="an active build"
        left:=wait-time.tick_since(start)
        if left<=0 {
            lock_release(&lock)
            return {},false,holder,.Build
        }
        tell(&waited,notice,.Build,holder)
        time.sleep(min(left,250*time.Millisecond))
    }
    measurer:=fmt.tprintf("%d",os.get_pid())
    for {
        work:=gpu_work(root,measurer,context.temp_allocator)
        if len(work)==0 {break}
        if wait-time.tick_since(start)<=0 {
            lock_release(&lock)
            return {},false,work[0].holder,.Gpu
        }
        tell(&waited,notice,.Gpu,work[0].holder)
        time.sleep(250*time.Millisecond)
    }
    return lock,true,"",.None
}

@(private)
join :: proc(parts:..string) -> string {
    path,_:=os.join_path(parts,context.temp_allocator)
    return path
}

@(private)
slashes :: proc(path:string,allocator:=context.allocator) -> string {
    result,_:=strings.replace_all(path,"\\","/",allocator)
    return strings.clone(result,allocator) if raw_data(result)==raw_data(path) else result
}
