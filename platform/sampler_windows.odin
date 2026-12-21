#+build windows
#+private
package platform

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:thread"
import "core:time"
import win32 "core:sys/windows"

foreign import kernel32 "system:Kernel32.lib"

RUNTIME_FUNCTION :: struct {BeginAddress,EndAddress,UnwindData:u32}

@(default_calling_convention="system")
foreign kernel32 {
    RtlLookupFunctionEntry :: proc(ControlPc:u64,ImageBase:^u64,HistoryTable:rawptr) -> ^RUNTIME_FUNCTION ---
    QueryThreadCycleTime :: proc(ThreadHandle:win32.HANDLE,CycleTime:^u64) -> win32.BOOL ---
    GetModuleFileNameA :: proc(hModule:win32.HMODULE,lpFilename:[^]u8,nSize:win32.DWORD) -> win32.DWORD ---
    RtlVirtualUnwind :: proc(HandlerType:u32,ImageBase:u64,ControlPc:u64,FunctionEntry:^RUNTIME_FUNCTION,ContextRecord:^win32.CONTEXT,HandlerData:^rawptr,EstablisherFrame:^u64,ContextPointers:rawptr) -> rawptr ---
}

CONTEXT_AMD64 :: 0x00100000
CONTEXT_CONTROL :: CONTEXT_AMD64|0x1 // Rip, Rsp, Rbp and flags
CONTEXT_INTEGER :: CONTEXT_AMD64|0x2 // the integer registers RtlVirtualUnwind restores
UNW_FLAG_NHANDLER :: 0
TIMER_ALL_ACCESS :: 0x1F0003

// Zeroes after the copied stack: an unwind that steps past the copy, by the
// size of a frame of a megabyte at most, reads a zero return address and ends,
// never memory past the buffer.
SAMPLE_STACK_SLACK :: 1024*1024

// Cycles a thread may take between two samples and still count as not run:
// what returning to its wait from a stop takes, a few microseconds.
SAMPLE_IDLE_CYCLES :: 50_000

// GetThreadContext wants its CONTEXT on 16 bytes.
Aligned_Context :: struct #align(16) {using ctx:win32.CONTEXT}

Sampler_Native :: struct {
    handles:[SAMPLER_THREADS]win32.HANDLE,
    timer:win32.HANDLE,
    stack:[]u8, // SAMPLE_STACK_MAX+SAMPLE_STACK_SLACK, the copy of the stack sampled last
    copied:int, // bytes of it that copy took
    cycles:[SAMPLER_THREADS]u64, // each thread's cycles when it was last sampled
    last:[SAMPLER_THREADS]int,   // its last sample in Sampler.samples, -1 before the first
    worker:^thread.Thread,
}

_sampler_start :: proc(s:^Sampler) -> bool {
    // The sampler outlives the call that starts it, which may run on a
    // temporary allocator: its buffer and its thread are of the heap.
    context.allocator=runtime.heap_allocator()
    n:=&s.native
    for &last in n.last {last=-1}
    for t,i in s.threads {
        n.handles[i]=win32.OpenThread(win32.THREAD_SUSPEND_RESUME|win32.THREAD_GET_CONTEXT|win32.THREAD_QUERY_INFORMATION,false,win32.DWORD(t.os_id))
        if n.handles[i]==nil {
            sampler_close(s)
            return false
        }
    }
    stack,error:=make([]u8,SAMPLE_STACK_MAX+SAMPLE_STACK_SLACK)
    if error!=nil {
        sampler_close(s)
        return false
    }
    n.stack=stack
    n.timer=win32.CreateWaitableTimerExW(nil,nil,win32.CREATE_WAITABLE_TIMER_HIGH_RESOLUTION,TIMER_ALL_ACCESS)
    n.worker=thread.create_and_start_with_data(s,sampler_run)
    if n.worker==nil {
        sampler_close(s)
        return false
    }
    return true
}

_sampler_stop :: proc(s:^Sampler) {
    if s.native.worker==nil {return}
    context.allocator=runtime.heap_allocator()
    intrinsics.atomic_store(&s.stopping,true)
    thread.join(s.native.worker)
    thread.destroy(s.native.worker)
    s.native.worker=nil
    sampler_close(s)
}

sampler_close :: proc(s:^Sampler) {
    context.allocator=runtime.heap_allocator()
    n:=&s.native
    for &h in n.handles[:len(s.threads)] {
        if h!=nil {win32.CloseHandle(h)}
        h=nil
    }
    if n.timer!=nil {win32.CloseHandle(n.timer);n.timer=nil}
    delete(n.stack)
    n.stack=nil
}

sampler_run :: proc(data:rawptr) {
    s:=(^Sampler)(data)
    n:=&s.native
    // The threads it samples may take every core: it runs before them, as briefly as it can.
    win32.SetThreadPriority(win32.GetCurrentThread(),win32.THREAD_PRIORITY_TIME_CRITICAL)
    for !intrinsics.atomic_load(&s.stopping) {
        for t,i in s.threads {
            if s.count>=len(s.samples) {
                s.lost+=1
                continue
            }
            // A thread that ran nothing since its last sample has the stack it had: that
            // sample again, without stopping it. Above all a thread waiting for a core, whose
            // stop would wait until it got one. Stopping a thread runs it a little (the
            // system delivers the stop on the thread itself): those cycles do not count.
            cycles:u64
            counted:=bool(QueryThreadCycleTime(n.handles[i],&cycles))
            if counted && n.last[i]>=0 && cycles-n.cycles[i]<SAMPLE_IDLE_CYCLES {
                s.samples[s.count]=s.samples[n.last[i]]
                s.samples[s.count].clock=s.clock(s.clock_data)
                n.last[i]=s.count
                s.count+=1
                s.repeated+=1
                continue
            }
            if sampler_take(s,n.handles[i],&s.samples[s.count]) {
                s.samples[s.count].slot=u16(t.slot)
                n.last[i]=-1
                if QueryThreadCycleTime(n.handles[i],&n.cycles[i]) {n.last[i]=s.count}
                s.count+=1
            } else {
                s.failed+=1
            }
        }
        if n.timer!=nil {
            due:=win32.LARGE_INTEGER(-i64(s.period_us)*10) // 100 ns units, relative
            if win32.SetWaitableTimerEx(n.timer,&due,0,nil,nil,nil,0) {win32.WaitForSingleObject(n.timer,win32.INFINITE)}
        } else {
            win32.Sleep(win32.DWORD(max(s.period_us/1000,1)))
        }
    }
}

// Stops the thread for its registers and the stack it uses, from Rsp to the
// top of the stack's region, and unwinds the copy once it runs again: while
// it is stopped nothing runs that could wait on a lock it holds.
sampler_take :: proc(s:^Sampler,h:win32.HANDLE,out:^Stack_Sample) -> bool {
    c:Aligned_Context
    c.ContextFlags=CONTEXT_CONTROL|CONTEXT_INTEGER
    began:=time.tick_now()
    if win32.SuspendThread(h)==~win32.DWORD(0) {return false}
    got:=bool(win32.GetThreadContext(h,&c.ctx))
    out.clock=s.clock(s.clock_data)
    copied:=0
    if got {
        region:win32.MEMORY_BASIC_INFORMATION
        if win32.VirtualQuery(rawptr(uintptr(c.Rsp)),&region,size_of(region))!=0 {
            top:=uintptr(region.BaseAddress)+uintptr(region.RegionSize)
            copied=int(min(top-uintptr(c.Rsp),SAMPLE_STACK_MAX))
            runtime.mem_copy_non_overlapping(&s.native.stack[0],rawptr(uintptr(c.Rsp)),copied)
        }
    }
    win32.ResumeThread(h)
    s.stopped_ns+=time.duration_nanoseconds(time.tick_since(began))
    s.copied_bytes+=i64(copied)
    if !got {return false}
    // What a deeper copy before left past this one; past SAMPLE_STACK_MAX nothing is ever written.
    if s.native.copied>copied {runtime.mem_zero(&s.native.stack[copied],s.native.copied-copied)}
    s.native.copied=copied
    unwinding:=time.tick_now()
    out.depth=u16(sampler_unwind(&c.ctx,s.native.stack,copied,out.frames[:]))
    s.unwind_ns+=time.duration_nanoseconds(time.tick_since(unwinding))
    return true
}

// Unwinds ctx over the copy of its stack: Rsp, and Rbp while it points into
// the copied range, are moved into the copy, so every read of the unwinder is
// of the copy. Ends at a zero return address or out of the copy.
sampler_unwind :: proc(ctx:^win32.CONTEXT,stack:[]u8,copied:int,frames:[]uintptr) -> (depth:int) {
    lo:=u64(ctx.Rsp)
    hi:=lo+u64(copied)
    delta:=u64(uintptr(raw_data(stack)))-lo
    inside :: proc "contextless" (v,lo,hi:u64) -> bool {return v>=lo && v<hi}
    ctx.Rsp+=delta
    if inside(ctx.Rbp,lo,hi) {ctx.Rbp+=delta}
    first,last:=lo+delta,hi+delta
    for depth<len(frames) && ctx.Rip!=0 {
        frames[depth]=uintptr(ctx.Rip)
        depth+=1
        if !inside(ctx.Rsp,first,last) {break}
        image:u64
        entry:=RtlLookupFunctionEntry(ctx.Rip,&image,nil)
        if entry==nil {
            // A leaf without unwind data: its return address is at Rsp. Only
            // the first frame can be a leaf; above it, no unwind data ends the
            // stack rather than read a return address that is not there.
            if depth>1 || u64(ctx.Rsp)+8>last {break}
            ctx.Rip=(^u64)(uintptr(ctx.Rsp))^
            ctx.Rsp+=8
        } else {
            handler:rawptr
            establisher:u64
            RtlVirtualUnwind(UNW_FLAG_NHANDLER,image,ctx.Rip,entry,ctx,&handler,&establisher,nil)
        }
        // A frame pointer restored from the copy is an address of the live stack.
        if inside(ctx.Rbp,lo,hi) {ctx.Rbp+=delta}
    }
    return
}

_sampler_function :: proc(address:uintptr) -> (begin,end:uintptr,ok:bool) {
    image:u64
    entry:=RtlLookupFunctionEntry(u64(address),&image,nil)
    if entry==nil {return}
    return uintptr(image)+uintptr(entry.BeginAddress),uintptr(image)+uintptr(entry.EndAddress),true
}

Sampler_Symbols_Native :: struct {
    process:win32.HANDLE, // of this process, duplicated: the DbgHelp session of this opening
}

_sampler_module :: proc(address:uintptr,allocator:=context.temp_allocator) -> string {
    module:win32.HMODULE
    if !GetModuleHandleExW(MODULE_FROM_ADDRESS|MODULE_UNCHANGED_REFCOUNT,rawptr(address),&module) {return ""}
    path:[260]u16
    n:=win32.GetModuleFileNameW(module,&path[0],len(path))
    name,error:=win32.utf16_to_utf8(crash_wide_base(path[:n]),allocator)
    return name if error==nil else ""
}

_sampler_symbols_open :: proc(s:^Sampler_Symbols) -> bool {
    this:=win32.GetCurrentProcess()
    if !win32.DuplicateHandle(this,this,this,&s.native.process,0,false,win32.DUPLICATE_SAME_ACCESS) {return false}
    win32.SymSetOptions(win32.SYMOPT_LOAD_LINES|win32.SYMOPT_DEFERRED_LOADS)
    path:=sampler_symbol_path(context.temp_allocator)
    if !win32.SymInitialize(s.native.process,path,true) {
        win32.CloseHandle(s.native.process)
        s.native.process=nil
        return false
    }
    return true
}

// The folders of the modules of this process, for DbgHelp to look for their
// PDBs in: the path a module has of its PDB is where it was linked, a folder
// the build moves the PDB out of, and DbgHelp looks beside a module only when
// that folder is on its path.
sampler_symbol_path :: proc(allocator:=context.temp_allocator) -> cstring {
    buffer:=make([]u8,SYMBOL_PATH_MAX,context.temp_allocator)
    path:=symbol_path_write(buffer)
    if path==nil {return nil}
    text,error:=strings.clone_to_cstring(string(path),allocator)
    return text if error==nil else nil
}

SYMBOL_PATH_MAX :: 32*1024

// sampler_symbol_path written into buffer, without allocating: the crash
// handler builds it while the heap may be broken. In the ANSI code page, as
// SymInitialize takes it. nil: no module, or none fit.
symbol_path_write :: proc(buffer:[]u8) -> cstring {
    modules:[1024]win32.HMODULE
    needed:win32.DWORD
    if len(buffer)<2 || !win32.EnumProcessModules(win32.GetCurrentProcess(),&modules[0],size_of(modules),&needed) {return nil}
    count:=min(int(needed)/size_of(win32.HMODULE),len(modules))
    n:=0
    for module in modules[:count] {
        name:[win32.MAX_PATH]u8
        length:=int(GetModuleFileNameA(module,&name[0],len(name)))
        cut:=min(length,len(name))
        for cut>0 && name[cut-1]!='\\' && name[cut-1]!='/' {cut-=1}
        if cut<=1 {continue}
        folder:=string(name[:cut-1])
        // Once each: the folders already written, separated by ';'.
        seen:=false
        written:=string(buffer[:n])
        rest:=written
        for len(rest)>0 {
            end:=0
            for end<len(rest) && rest[end]!=';' {end+=1}
            if rest[:end]==folder {seen=true;break}
            rest=rest[min(end+1,len(rest)):]
        }
        if seen {continue}
        separator:=1 if n>0 else 0
        if n+separator+len(folder)+1>len(buffer) {break}
        if separator==1 {buffer[n]=';';n+=1}
        copy(buffer[n:],folder)
        n+=len(folder)
    }
    if n==0 {return nil}
    buffer[n]=0
    return cstring(&buffer[0])
}

_sampler_symbols_close :: proc(s:^Sampler_Symbols) {
    if !s.opened {return}
    win32.SymCleanup(s.native.process)
    win32.CloseHandle(s.native.process)
}

_sampler_symbol :: proc(s:^Sampler_Symbols,address:uintptr,returned:bool,allocator:=context.temp_allocator) -> (symbol:Sampled_Symbol,ok:bool) {
    process:=s.native.process
    at:=win32.DWORD64(address-1 if returned else address)
    data:[size_of(win32.SYMBOL_INFOW)+256*size_of(win32.WCHAR)]u8
    info:=cast(^win32.SYMBOL_INFOW)&data[0]
    info.SizeOfStruct=size_of(win32.SYMBOL_INFOW)
    info.MaxNameLen=255
    // Without debug information DbgHelp names the nearest export, another
    // procedure: as the crash handler, a name goes only with a line, else
    // the module and the offset in it.
    line:win32.IMAGEHLP_LINEW64
    line.SizeOfStruct=size_of(line)
    displacement:win32.DWORD
    if s.opened && win32.SymGetLineFromAddrW64(process,at,&displacement,&line) && win32.SymFromAddrW(process,at,nil,info) {
        // NameLen is the whole name's, which may be longer than the room asked for.
        symbol.name,_=win32.utf16_to_utf8(([^]u16)(&info.Name[0])[:min(info.NameLen,info.MaxNameLen-1)],allocator)
        file:=([^]u16)(line.FileName)
        length:=0
        for file[length]!=0 {length+=1}
        symbol.file,_=win32.utf16_to_utf8(file[:length],allocator)
        symbol.line=int(line.LineNumber)
        return symbol,true
    }
    module:win32.HMODULE
    if !GetModuleHandleExW(MODULE_FROM_ADDRESS|MODULE_UNCHANGED_REFCOUNT,rawptr(uintptr(at)),&module) {return}
    path:[260]u16
    n:=win32.GetModuleFileNameW(module,&path[0],len(path))
    name,_:=win32.utf16_to_utf8(crash_wide_base(path[:n]),context.temp_allocator)
    // The start of its procedure, from the unwind data, when it has some: the
    // samples of one procedure share a name without its symbols.
    start:=uintptr(at)
    if begin,_,found:=_sampler_function(uintptr(at));found {start=begin}
    named,error:=strings.clone(fmt.tprintf("%s+0x%x",name,start-uintptr(module)),allocator)
    if error!=nil {return}
    symbol.name=named
    return symbol,true
}
