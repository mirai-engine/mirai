#+build linux
#+build amd64
#+private
package platform

import "base:intrinsics"
import "base:runtime"
import "core:c"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sys/linux"
import "core:thread"
import "core:time"

// Linux: the kernel samples each thread with perf_event_open on the time it
// runs (TASK_CLOCK), copying its registers and the top of its stack into a ring
// the sampler thread drains; nothing stops the threads. The copies are
// unwound with the call frame information of their modules (cfi.odin), and
// named from the symbols of their ELF files.

foreign import libc "system:c"

Dl_Phdr_Info :: struct {
    addr:uintptr,
    name:cstring,
    phdr:[^]Elf64_Phdr,
    phnum:u16,
    adds,subs:u64, // modules loaded and unloaded since the process began (glibc, musl)
}
Elf64_Phdr :: struct {
    type,flags:u32,
    offset,vaddr,paddr,filesz,memsz,align:u64,
}
PT_LOAD :: 1
PT_GNU_EH_FRAME :: 0x6474E550
PF_X :: 1

@(default_calling_convention="c")
foreign libc {
    dl_iterate_phdr :: proc(callback:proc "c" (info:^Dl_Phdr_Info,size:c.size_t,data:rawptr) -> c.int,data:rawptr) -> c.int ---
}

SAMPLE_STACK_USER :: 32*1024 // bytes of stack the kernel copies per sample: 32 frames of the engine fit
SAMPLER_RING_PAGES :: 64     // data pages of the ring of a thread, a power of two: 256 KiB, 7 samples
SAMPLER_MODULES :: 256
PERF_RECORD_LOST :: 2
PERF_RECORD_SAMPLE :: 9
PERF_REGISTERS :: u64(1<<6|1<<7|1<<8) // bp, sp, ip, in that order in a sample

// A module mapped in this process: its code and its call frame information.
Sampler_Module :: struct {
    base:uintptr,
    code_lo,code_hi:uintptr, // its executable segments, from the first to the last
    hdr:Cfi_Bytes,           // .eh_frame_hdr
    image:Cfi_Bytes,         // the segment that holds it, where .eh_frame is too
    name:cstring,
}

Sampler_Modules :: struct {
    list:[SAMPLER_MODULES]Sampler_Module,
    count:int,
    adds,subs:u64, // of the loader when the list was read: another count, another list
}

Sampler_Native :: struct {
    fds:[SAMPLER_THREADS]linux.Fd,
    rings:[SAMPLER_THREADS]rawptr,
    ring_bytes:int,
    page:int,
    record:[]u8, // a record copied out of its ring, whole
    modules:Sampler_Modules,
    clock0,mono0:i64, // Sampler.clock and CLOCK_MONOTONIC together at the start
    worker:^thread.Thread,
}

monotonic_ns :: proc "contextless" () -> i64 {
    ts,_:=linux.clock_gettime(.MONOTONIC)
    return i64(ts.time_sec)*1_000_000_000+i64(ts.time_nsec)
}

_sampler_start :: proc(s:^Sampler) -> bool {
    context.allocator=runtime.heap_allocator()
    n:=&s.native
    n.page=4096 // of x86-64 and of the rings perf maps
    n.ring_bytes=(1+SAMPLER_RING_PAGES)*n.page
    for &fd in n.fds {fd=-1}
    for t,i in s.threads {
        attr:linux.Perf_Event_Attr
        attr.type=.SOFTWARE
        attr.size=size_of(attr)
        attr.config.sw=.TASK_CLOCK
        attr.sample.period=u64(s.period_us)*1000
        attr.sample_type={.IP,.TID,.TIME,.REGS_USER,.STACK_USER}
        attr.flags={.Exclude_Kernel,.Exclude_HV,.Use_Clockid}
        attr.clock_id=i32(linux.Clock_Id.MONOTONIC)
        attr.sample_regs_user=PERF_REGISTERS
        attr.sample_stack_user=SAMPLE_STACK_USER
        fd,errno:=linux.perf_event_open(&attr,linux.Pid(t.os_id),-1,-1,{.FD_CLOEXEC})
        if errno!=.NONE {
            sampler_close(s)
            return false
        }
        n.fds[i]=fd
        ring,mapped:=linux.mmap(0,uint(n.ring_bytes),{.READ,.WRITE},{.SHARED},fd,0)
        if mapped!=.NONE {
            sampler_close(s)
            return false
        }
        n.rings[i]=ring
    }
    record,error:=make([]u8,SAMPLE_STACK_USER+4096)
    if error!=nil {sampler_close(s);return false}
    n.record=record
    sampler_modules_read(&n.modules)
    n.clock0,n.mono0=s.clock(s.clock_data),monotonic_ns()
    n.worker=thread.create_and_start_with_data(s,sampler_run)
    if n.worker==nil {sampler_close(s);return false}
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
    for i in 0..<len(s.threads) {
        if n.rings[i]!=nil {linux.munmap(n.rings[i],uint(n.ring_bytes));n.rings[i]=nil}
        if n.fds[i]>=0 {linux.close(n.fds[i]);n.fds[i]=-1}
    }
    delete(n.record)
    n.record=nil
}

sampler_run :: proc(data:rawptr) {
    s:=(^Sampler)(data)
    for {
        stopping:=intrinsics.atomic_load(&s.stopping)
        // A module unloaded since the list was read leaves its pointers dangling:
        // the list is read again before unwinding with it.
        if sampler_modules_changed(&s.native.modules) {sampler_modules_read(&s.native.modules)}
        for i in 0..<len(s.threads) {sampler_drain(s,i)}
        if stopping {break}
        // The rings hold several samples a thread: half a period between drains is plenty.
        time.sleep(time.Duration(s.period_us)*time.Microsecond/2)
    }
}

// The records of the ring of thread i, each sample unwound into s.samples.
sampler_drain :: proc(s:^Sampler,i:int) {
    n:=&s.native
    // The head and the tail, on 8 bytes in the page though its struct is #packed.
    head_at:=(^u64)(uintptr(n.rings[i])+offset_of(linux.Perf_Event_Mmap_Page,data_head))
    tail_at:=(^u64)(uintptr(n.rings[i])+offset_of(linux.Perf_Event_Mmap_Page,data_tail))
    data:=([^]u8)(n.rings[i])[n.page:]
    size:=u64(SAMPLER_RING_PAGES*n.page)
    head:=intrinsics.atomic_load_explicit(head_at,.Acquire)
    tail:=tail_at^
    // The profile clock of a time of CLOCK_MONOTONIC, from where both are now and where they began.
    clock1,mono1:=s.clock(s.clock_data),monotonic_ns()
    ratio:=f64(clock1-n.clock0)/f64(max(mono1-n.mono0,1))
    for tail<head {
        header_at:=tail%size
        kind:=u32(data[header_at])|u32(data[(header_at+1)%size])<<8|u32(data[(header_at+2)%size])<<16|u32(data[(header_at+3)%size])<<24
        length:=u64(data[(header_at+6)%size])|u64(data[(header_at+7)%size])<<8
        if length<8 {
            // No record is that short: what is left of the ring is not read.
            s.failed+=1
            tail=head
            break
        }
        if int(length)>len(n.record) {
            // Longer than any sample it asked for: passed over, not read.
            s.failed+=1
            tail+=length
            continue
        }
        for b in 0..<length {n.record[b]=data[(tail+b)%size]}
        tail+=length
        record:=n.record[:length]
        switch kind {
        case PERF_RECORD_LOST:
            if len(record)>=24 {s.lost+=int(sampler_u64(record,16))}
        case PERF_RECORD_SAMPLE:
            if s.count>=len(s.samples) {s.lost+=1;continue}
            out:=&s.samples[s.count]
            if sampler_record(s,record,clock1,mono1,ratio,out) {
                out.slot=u16(s.threads[i].slot)
                s.count+=1
            } else {
                s.failed+=1
            }
        }
    }
    intrinsics.atomic_store_explicit(tail_at,tail,.Release)
}

sampler_u64 :: proc(record:[]u8,at:int) -> u64 {
    if at+8>len(record) {return 0}
    return intrinsics.unaligned_load((^u64)(&record[at]))
}

// A sample: ip, pid and tid, time, the registers (abi, bp, sp, ip), the stack
// (size, bytes, dynamic size), after the header of 8 bytes.
sampler_record :: proc(s:^Sampler,record:[]u8,clock1,mono1:i64,ratio:f64,out:^Stack_Sample) -> bool {
    at:=8+8+8
    when_ns:=i64(sampler_u64(record,at))
    at+=8
    abi:=sampler_u64(record,at)
    at+=8
    if abi==0 {return false} // a sample of the kernel's own: no user registers
    rbp,rsp,rip:=sampler_u64(record,at),sampler_u64(record,at+8),sampler_u64(record,at+16)
    at+=24
    size:=int(sampler_u64(record,at))
    at+=8
    if at+size+8>len(record) {return false}
    copied:=int(sampler_u64(record,at+size))
    copied=clamp(copied,0,size)
    stack:=record[at:][:copied]
    out.clock=clock1-i64(f64(mono1-when_ns)*ratio)
    s.copied_bytes+=i64(copied)
    unwinding:=time.tick_now()
    out.depth=u16(sampler_unwind_copy(&s.native.modules,rip,rsp,rbp,stack,out.frames[:]))
    s.unwind_ns+=time.duration_nanoseconds(time.tick_since(unwinding))
    return true
}

// Unwinds over the copy of a stack that began at rsp: each frame by the call
// frame information of its module, or by the chain of rbp where none covers
// it. Ends at a zero return address or where a read leaves the copy.
sampler_unwind_copy :: proc(modules:^Sampler_Modules,rip,rsp,rbp:u64,stack:[]u8,frames:[]uintptr) -> (depth:int) {
    lo:=rsp
    hi:=rsp+u64(len(stack))
    read :: proc(stack:[]u8,lo,address:u64) -> (u64,bool) {
        if address<lo || address+8>lo+u64(len(stack)) {return 0,false}
        return intrinsics.unaligned_load((^u64)(&stack[address-lo])),true
    }
    pc,sp,bp:=rip,rsp,rbp
    refreshed:=false
    for depth<len(frames) && pc!=0 {
        frames[depth]=uintptr(pc)
        depth+=1
        lookup:=uintptr(pc if depth==1 else pc-1)
        frame,found:=sampler_modules_frame(modules,lookup)
        if !found && !refreshed {
            // A library loaded since: read the modules again, once an unwind.
            sampler_modules_read(modules)
            refreshed=true
            frame,found=sampler_modules_frame(modules,lookup)
        }
        // A signal trampoline keeps its caller in a signal frame, which this
        // does not read: the stack ends here rather than guess.
        if found && frame.signal {break}
        if found && frame.cfa_known && (frame.cfa_register==CFI_RSP || frame.cfa_register==CFI_RBP) && frame.returned.kind==.Offset {
            cfa:=u64(i64(sp if frame.cfa_register==CFI_RSP else bp)+frame.cfa_offset)
            returned,ok:=read(stack,lo,u64(i64(cfa)+frame.returned.offset))
            if !ok {break}
            if frame.rbp.kind==.Offset {
                if saved,got:=read(stack,lo,u64(i64(cfa)+frame.rbp.offset));got {bp=saved}
            }
            if cfa<=sp {break} // a caller's frame is above its callee's
            sp,pc=cfa,returned
        } else {
            if bp<lo || bp+16>hi || bp<sp {break}
            returned,_:=read(stack,lo,bp+8)
            caller,_:=read(stack,lo,bp)
            sp,pc,bp=bp+16,returned,caller
        }
        if sp>hi {break}
    }
    return
}

sampler_modules_frame :: proc(modules:^Sampler_Modules,pc:uintptr) -> (Cfi_Frame,bool) {
    for &m in modules.list[:modules.count] {
        if pc<m.code_lo || pc>=m.code_hi || m.hdr.data==nil {continue}
        return cfi_find(m.hdr,m.image,pc)
    }
    return {},false
}

// Whether the loader loaded or unloaded a module since modules were read, from
// its counts (the first module gives them; the walk stops there). A loader
// that has no counts says yes: the list is read every time.
sampler_modules_changed :: proc(modules:^Sampler_Modules) -> bool {
    Counts :: struct {adds,subs:u64,known:bool}
    now:Counts
    dl_iterate_phdr(proc "c" (info:^Dl_Phdr_Info,size:c.size_t,data:rawptr) -> c.int {
        now:=(^Counts)(data)
        if int(size)>=size_of(Dl_Phdr_Info) {now^={info.adds,info.subs,true}}
        return 1
    },&now)
    return !now.known || now.adds!=modules.adds || now.subs!=modules.subs
}

// The modules mapped now, from the dynamic loader.
sampler_modules_read :: proc(modules:^Sampler_Modules) {
    modules.count=0
    modules.adds,modules.subs=0,0
    dl_iterate_phdr(proc "c" (info:^Dl_Phdr_Info,size:c.size_t,data:rawptr) -> c.int {
        modules:=(^Sampler_Modules)(data)
        if modules.count==0 && int(size)>=size_of(Dl_Phdr_Info) {modules.adds,modules.subs=info.adds,info.subs}
        if modules.count==SAMPLER_MODULES {return 1}
        m:Sampler_Module
        m.base,m.name=info.addr,info.name
        m.code_lo=max(uintptr)
        hdr:^Elf64_Phdr
        for i in 0..<int(info.phnum) {
            p:=&info.phdr[i]
            if p.type==PT_LOAD && p.flags&PF_X!=0 {
                m.code_lo=min(m.code_lo,info.addr+uintptr(p.vaddr))
                m.code_hi=max(m.code_hi,info.addr+uintptr(p.vaddr+p.memsz))
            }
            if p.type==PT_GNU_EH_FRAME {hdr=p}
        }
        if hdr!=nil {
            at:=info.addr+uintptr(hdr.vaddr)
            m.hdr={([^]u8)(at)[:hdr.memsz],at}
            // The loaded segment around it holds .eh_frame too.
            for i in 0..<int(info.phnum) {
                p:=&info.phdr[i]
                if p.type!=PT_LOAD || hdr.vaddr<p.vaddr || hdr.vaddr>=p.vaddr+p.memsz {continue}
                start:=info.addr+uintptr(p.vaddr)
                m.image={([^]u8)(start)[:p.memsz],start}
            }
        }
        if m.code_hi>m.code_lo {
            modules.list[modules.count]=m
            modules.count+=1
        }
        return 0
    },modules)
}

_sampler_module :: proc(address:uintptr,allocator:=context.temp_allocator) -> string {
    modules:=new(Sampler_Modules,context.temp_allocator)
    sampler_modules_read(modules)
    for m in modules.list[:modules.count] {
        if address<m.code_lo || address>=m.code_hi {continue}
        path:=string(m.name)
        if path=="" {
            // The program itself, which the loader names "".
            target,error:=os.read_link("/proc/self/exe",context.temp_allocator)
            if error!=nil {return ""}
            path=target
        }
        name,clone_error:=strings.clone(path[strings.last_index_byte(path,'/')+1:],allocator)
        return name if clone_error==nil else ""
    }
    return ""
}

_sampler_function :: proc(address:uintptr) -> (begin,end:uintptr,ok:bool) {
    modules:=new(Sampler_Modules,context.temp_allocator)
    sampler_modules_read(modules)
    frame,found:=sampler_modules_frame(modules,address)
    if !found {return}
    return frame.begin,frame.end,true
}

// The procedures of the ELF file of each module, by address: what
// sampler_symbol names, from .symtab, or .dynsym when the file was stripped;
// and the lines of its code, from .debug_line, when it has them.
Elf_Symbols :: struct {
    base,lo,hi:uintptr,
    module:string,
    symbols:[]Elf_Symbol, // by address
    lines:Dwarf_Lines,
    file:[]u8,            // the names point into it
    path:string,          // read the first time an address falls in the module
    read:bool,
}
Sampler_Symbols_Native :: struct {
    tables:[dynamic]Elf_Symbols, // a module each, on the heap
}

_sampler_symbols_open :: proc(s:^Sampler_Symbols) -> bool {
    context.allocator=runtime.heap_allocator()
    modules:=new(Sampler_Modules,context.temp_allocator)
    sampler_modules_read(modules)
    for m in modules.list[:modules.count] {
        path:=string(m.name)
        if path=="" {path="/proc/self/exe"}
        module,module_error:=strings.clone(path[strings.last_index_byte(path,'/')+1:])
        full,path_error:=strings.clone(path)
        table:=Elf_Symbols{base=m.base,lo=m.code_lo,hi=m.code_hi,module=module,path=full}
        appended:=false
        if module_error==nil && path_error==nil {
            _,append_error:=append(&s.native.tables,table)
            appended=append_error==nil
        }
        if !appended {
            delete(module);delete(full)
            _sampler_symbols_close(s)
            return false
        }
        if path=="/proc/self/exe" {
            if target,error:=os.read_link(path,context.temp_allocator);error==nil {
                if renamed,clone_error:=strings.clone(target[strings.last_index_byte(target,'/')+1:]);clone_error==nil {
                    last:=&s.native.tables[len(s.native.tables)-1]
                    delete(last.module)
                    last.module=renamed
                }
            }
        }
    }
    return true
}

_sampler_symbols_close :: proc(s:^Sampler_Symbols) {
    context.allocator=runtime.heap_allocator()
    for &table in s.native.tables {
        delete(table.symbols)
        dwarf_lines_destroy(&table.lines)
        delete(table.file)
        delete(table.module)
        delete(table.path)
    }
    delete(s.native.tables)
}

_sampler_symbol :: proc(s:^Sampler_Symbols,address:uintptr,returned:bool,allocator:=context.temp_allocator) -> (symbol:Sampled_Symbol,ok:bool) {
    at:=address-1 if returned else address
    for &table in s.native.tables {
        if at<table.lo || at>=table.hi {continue}
        if !table.read {
            // Only the modules the samples fall in are read: a capture names a
            // few, and the large ones (drivers) are rarely among them.
            table.read=true
            if file,error:=os.read_entire_file_from_path(table.path,runtime.heap_allocator());error==nil {
                table.file=file
                table.symbols=elf_symbols(file,table.base,runtime.heap_allocator())
                if section:=elf_section(file,".debug_line");section!=nil {
                    table.lines,_=dwarf_lines_read({line=section,line_str=elf_section(file,".debug_line_str"),str=elf_section(file,".debug_str"),
                        info=elf_section(file,".debug_info"),abbrev=elf_section(file,".debug_abbrev")})
                }
            }
        }
        // The last procedure that starts at or before at, if at is inside it.
        i,_:=slice.binary_search_by(table.symbols,at,proc(s:Elf_Symbol,at:uintptr) -> slice.Ordering {
            return .Less if s.address<=at else .Greater
        })
        if i>0 {
            s:=table.symbols[i-1]
            if at<s.address+max(s.size,1) {
                name,error:=strings.clone(s.name,allocator)
                if error!=nil {return}
                symbol.name=name
                if file,line,found:=dwarf_line_of(&table.lines,u64(at-table.base));found {
                    copied,file_error:=strings.clone(file,allocator)
                    if file_error!=nil {delete(name,allocator);return {},false}
                    symbol.file,symbol.line=copied,line
                }
                return symbol,true
            }
        }
        // The start of its procedure, from its FDE, when it has one: the samples
        // of one procedure share a name without its symbols.
        start:=at
        if begin,_,found:=_sampler_function(at);found {start=begin}
        name,error:=strings.clone(fmt.tprintf("%s+0x%x",table.module,start-table.base),allocator)
        if error!=nil {return}
        symbol.name=name
        return symbol,true
    }
    return
}
