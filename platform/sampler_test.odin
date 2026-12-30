package platform

import "base:intrinsics"
import "core:dynlib"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

@(private="file")
Spin :: struct {id:int,ready,stop:bool,sum:f64,turn:proc "contextless" (x:f64) -> f64}

@(private="file")
sampler_test_turn :: proc "contextless" (x:f64) -> f64 {return x>1e9?1:x}

// Burns the CPU in a procedure the samples must find, until told to stop. It calls through a pointer
// so that on Windows a release build gives it unwind data, which its name comes from without symbols:
// Odin (dev-2026-12a) writes none for a procedure LLVM finds unable to unwind. Nor is it inlined there.
@(private="file")
sampler_test_spin :: #force_no_inline proc "contextless" (spin:^Spin) {
    x:=1.0
    turn:=intrinsics.volatile_load(&spin.turn)
    for !intrinsics.atomic_load(&spin.stop) {
        for _ in 0..<1000 {x=x*1.0000001+0.5}
        x=turn(x)
    }
    spin.sum=x
}

@(private="file")
sampler_test_clock :: proc "contextless" (data:rawptr) -> i64 {return time.tick_now()._nsec}

// Until the sampler has taken wanted samples, or for 3 s: a machine busy with
// other work, or with the other tests, takes longer than the period says.
@(private="file")
sampler_test_wait :: proc(s:^Sampler,wanted:int) {
    began:=time.tick_now()
    for intrinsics.atomic_load(&s.count)<wanted && time.tick_since(began)<3*time.Second {time.sleep(10*time.Millisecond)}
}

// A sampled thread keeps running, and the procedure it spins in is in its
// samples; stop waits for the sampler and leaves the samples it wrote.
@(test)
a_sampled_thread_runs_on_and_its_samples_name_where_it_spins :: proc(t:^testing.T) {
    when !SAMPLER_SUPPORTED {return}
    spin:=Spin{turn=sampler_test_turn}
    worker:=thread.create_and_start_with_data(&spin,proc(data:rawptr) {
        spin:=(^Spin)(data)
        intrinsics.atomic_store(&spin.id,sync.current_thread_id())
        intrinsics.atomic_store(&spin.ready,true)
        sampler_test_spin(spin)
    })
    defer {intrinsics.atomic_store(&spin.stop,true);thread.join(worker);thread.destroy(worker)}
    for !intrinsics.atomic_load(&spin.ready) {thread.yield()}
    samples:=make([]Stack_Sample,400)
    defer delete(samples)
    s:Sampler
    threads:=[]Sampler_Thread{{os_id=intrinsics.atomic_load(&spin.id),slot=3}}
    if !testing.expect(t,sampler_start(&s,{threads=threads,period_us=1000,samples=samples,clock=sampler_test_clock})) {return}
    sampler_test_wait(&s,100)
    sampler_stop(&s)
    testing.expectf(t,s.count>=100 && s.failed==0,"%d samples, %d failed",s.count,s.failed)
    // Each frame is in a function its unwind data names: the spin's own is in nearly every sample.
    spin_begin:=uintptr(rawptr(sampler_test_spin))
    found,deep:=0,0
    last:=i64(0)
    for &sample in samples[:s.count] {
        testing.expect(t,sample.slot==3 && sample.depth>0 && sample.clock>=last)
        last=sample.clock
        deep=max(deep,int(sample.depth))
        for address,i in sample.frames[:sample.depth] {
            begin,_,known:=sampler_function(address-(1 if i>0 else 0))
            if known && begin==spin_begin {found+=1;break}
        }
    }
    testing.expectf(t,found*10>=s.count*9,"sampler_test_spin in %d of %d samples, %d frames at most",found,s.count,deep)
    // The system's frames are named whether or not the test has its debug information.
    symbols:Sampler_Symbols
    if s.count>0 && testing.expect(t,sampler_symbols_open(&symbols)) {
        defer sampler_symbols_close(&symbols)
        sample:=&samples[s.count/2]
        outer,ok:=sampler_symbol(&symbols,sample.frames[sample.depth-1],sample.depth>1)
        when ODIN_OS==.Windows {
            testing.expectf(t,ok && (outer.name=="RtlUserThreadStart" || strings.has_prefix(outer.name,"ntdll.dll+")),"the outermost frame is %q",outer.name)
        } else {
            // The thread's start in the C library, by its symbols or as libc.so.6+0x...
            testing.expectf(t,ok && outer.name!="","the outermost frame is %q",outer.name)
            top,named:=sampler_symbol(&symbols,sample.frames[0],false)
            testing.expectf(t,named && strings.contains(top.name,"sampler_test_spin"),"the top frame is %q",top.name)
            // Built with its debug information, the line of the spin from .debug_line.
            when ODIN_DEBUG {
                testing.expectf(t,strings.has_suffix(top.file,"sampler_test.odin") && top.line>0,"the top frame is at %s:%d",top.file,top.line)
            }
        }
    }
    testing.expect(t,!intrinsics.atomic_load(&spin.stop),"the sampled thread still runs")
}

// Threads that allocate, call the system and recurse while they are sampled
// keep running, and the process with them.
@(test)
sampling_busy_threads_of_every_kind_leaves_them_running :: proc(t:^testing.T) {
    when !SAMPLER_SUPPORTED {return}
    Busy :: struct {id:int,ready,stop:bool,kind:int,work:int}
    // One of each kind: two take a core, two wait in the system, as a job system that keeps a core free.
    busy:[4]Busy
    workers:[4]^thread.Thread
    deep :: proc(n:int) -> int {
        buffer:[64]u8
        buffer[n%64]=u8(n)
        return n==0?int(buffer[0]):deep(n-1)+int(buffer[n%64])
    }
    for &b,i in busy {
        b.kind=i
        workers[i]=thread.create_and_start_with_data(&b,proc(data:rawptr) {
            b:=(^Busy)(data)
            intrinsics.atomic_store(&b.id,sync.current_thread_id())
            intrinsics.atomic_store(&b.ready,true)
            for !intrinsics.atomic_load(&b.stop) {
                switch b.kind {
                case 0: p:=new([4096]u8);p[0]=1;free(p)
                case 1: thread.yield()
                case 2: b.work+=deep(200)
                case 3: time.sleep(50*time.Microsecond)
                }
                b.work+=1
            }
        })
    }
    defer for &b,i in busy {intrinsics.atomic_store(&b.stop,true);thread.join(workers[i]);thread.destroy(workers[i])}
    threads:[4]Sampler_Thread
    for &b,i in busy {
        for !intrinsics.atomic_load(&b.ready) {thread.yield()}
        threads[i]={os_id=intrinsics.atomic_load(&b.id),slot=i}
    }
    samples:=make([]Stack_Sample,20000)
    defer delete(samples)
    s:Sampler
    if !testing.expect(t,sampler_start(&s,{threads=threads[:],period_us=1000,samples=samples,clock=sampler_test_clock})) {return}
    before:=[4]int{}
    for b,i in busy {before[i]=intrinsics.atomic_load(&busy[i].work)}
    time.sleep(2*time.Second)
    sampler_stop(&s)
    for b,i in busy {testing.expectf(t,intrinsics.atomic_load(&busy[i].work)>before[i],"thread %d of kind %d stopped working",i,b.kind)}
    // More busy threads than cores: a thread that waits for a core stops only once it gets one,
    // so the rounds slow down; what holds is that none fails.
    testing.expectf(t,s.count>=100 && s.failed==0,"%d samples, %d failed in 2 s; per sample %d us stopped, %d bytes copied, %d us unwinding",s.count,s.failed,
        s.stopped_ns/1000/i64(max(s.count,1)),s.copied_bytes/i64(max(s.count,1)),s.unwind_ns/1000/i64(max(s.count,1)))
}

// DbgHelp finds the PDB beside a module only when its folder is on the path:
// the folder of the program is.
@(test)
the_symbol_path_has_the_folder_of_the_program :: proc(t:^testing.T) {
    when ODIN_OS==.Windows {
        path:=string(sampler_symbol_path())
        folder,error:=os.get_executable_directory(context.temp_allocator)
        testing.expect(t,error==nil)
        testing.expectf(t,strings.contains(strings.to_lower(path,context.temp_allocator),strings.to_lower(folder,context.temp_allocator)),"%q has %q",path,folder)
    }
}

// The crash handler writes the path into a fixed buffer: it stops at the
// buffer's end with whole folders, and a buffer with room is the same path.
@(test)
the_symbol_path_fits_its_buffer :: proc(t:^testing.T) {
    when ODIN_OS==.Windows {
        small:[16]u8
        if path:=symbol_path_write(small[:]);path!=nil {
            testing.expectf(t,len(string(path))<len(small),"%q fits",path)
        }
        large:[SYMBOL_PATH_MAX]u8
        testing.expect(t,string(symbol_path_write(large[:]))==string(sampler_symbol_path()))
    }
}

// The procedure of an address of its code: a procedure of this test holds the
// address of one of its instructions.
@(test)
a_procedure_holds_the_addresses_of_its_code :: proc(t:^testing.T) {
    when !SAMPLER_SUPPORTED {return}
    address:=uintptr(rawptr(sampler_test_spin))+4
    begin,end,ok:=sampler_function(address)
    testing.expect(t,ok,"a procedure of this test has unwind data")
    testing.expectf(t,begin<=address && address<end && end-begin<4096,"%x in [%x, %x)",address,begin,end)
}

// Windows: a thread that runs nothing between two samples (it waits on a
// semaphore) is not stopped
// again: its last sample repeats, with the time it is taken at.
@(test)
a_thread_that_does_not_run_repeats_its_sample :: proc(t:^testing.T) {
    when ODIN_OS!=.Windows {return}
    Waiting :: struct {id:int,ready:bool,wake:sync.Sema}
    waiting:Waiting
    worker:=thread.create_and_start_with_data(&waiting,proc(data:rawptr) {
        w:=(^Waiting)(data)
        intrinsics.atomic_store(&w.id,sync.current_thread_id())
        intrinsics.atomic_store(&w.ready,true)
        sync.sema_wait(&w.wake)
    })
    defer {sync.sema_post(&waiting.wake);thread.join(worker);thread.destroy(worker)}
    for !intrinsics.atomic_load(&waiting.ready) {thread.yield()}
    time.sleep(10*time.Millisecond)
    samples:=make([]Stack_Sample,1000)
    defer delete(samples)
    s:Sampler
    threads:=[]Sampler_Thread{{os_id=intrinsics.atomic_load(&waiting.id),slot=1}}
    if !testing.expect(t,sampler_start(&s,{threads=threads,period_us=1000,samples=samples,clock=sampler_test_clock})) {return}
    sampler_test_wait(&s,50)
    sampler_stop(&s)
    testing.expectf(t,s.count>=50 && s.failed==0,"%d samples, %d failed",s.count,s.failed)
    testing.expectf(t,s.repeated>=s.count-3,"%d of %d samples repeated: the thread slept through them",s.repeated,s.count)
    for sample in samples[1:s.count] {
        testing.expect(t,sample.depth==samples[0].depth && sample.frames==samples[0].frames && sample.slot==1)
    }
}

// Without symbols two addresses of one procedure share a name: the module and
// the start of the procedure, from its unwind data.
@(test)
two_addresses_of_one_procedure_share_its_name :: proc(t:^testing.T) {
    when ODIN_OS!=.Windows {return}
    // Symbols are not opened: a test built without them names as a game shipped without PDBs.
    begin,end,ok:=sampler_function(uintptr(rawptr(sampler_test_spin))+4)
    if !testing.expect(t,ok && end-begin>8) {return}
    closed:Sampler_Symbols // never opened: whatever other tests open is theirs
    first,named:=sampler_symbol(&closed,begin+2,false)
    second,_:=sampler_symbol(&closed,end-1,false)
    testing.expectf(t,named && first.name==second.name && strings.contains(first.name,"+0x"),"%q and %q",first.name,second.name)
}

// Built with its debug information, a procedure of the test executable is
// named with its file and line: its symbols are found where the build put
// them, under the name the executable has (on Windows, the PDB it names).
@(test)
a_procedure_of_a_debug_build_is_named_with_its_file_and_line :: proc(t:^testing.T) {
    when !SAMPLER_SUPPORTED || !ODIN_DEBUG {return} else {
        symbols:Sampler_Symbols
        if !testing.expect(t,sampler_symbols_open(&symbols)) {return}
        defer sampler_symbols_close(&symbols)
        symbol,named:=sampler_symbol(&symbols,uintptr(rawptr(sampler_test_spin))+4,false)
        testing.expectf(t,named && strings.contains(symbol.name,"sampler_test_spin"),"it is named %q",symbol.name)
        testing.expectf(t,strings.has_suffix(symbol.file,"sampler_test.odin") && symbol.line>0,"it is at %s:%d",symbol.file,symbol.line)
    }
}

// A module loaded after the list of modules was read: the loader's counts
// say so, and once read again the list is current.
@(test)
the_modules_are_read_again_after_a_load :: proc(t:^testing.T) {
    when ODIN_OS!=.Linux || ODIN_ARCH!=.amd64 {return} else {
        modules:=new(Sampler_Modules)
        defer free(modules)
        sampler_modules_read(modules)
        testing.expect(t,!sampler_modules_changed(modules),"nothing loaded since")
        library,loaded:=dynlib.load_library("libanl.so.1")
        if !loaded {return} // not on this system: nothing to load
        defer dynlib.unload_library(library)
        testing.expect(t,sampler_modules_changed(modules),"a module loaded since")
        sampler_modules_read(modules)
        testing.expect(t,!sampler_modules_changed(modules))
    }
}
