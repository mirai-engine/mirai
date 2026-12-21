package platform

// A sampler of the stacks of threads of this process: a thread of its own
// stops each sampled thread every period, reads its registers and copies the
// stack it uses, lets it run again and unwinds the copy. What it records is
// addresses; naming them is the reader's (sampler_symbol).

// Where a sampler runs: Windows and Linux on x86-64, whose registers and unwind
// data it reads. Elsewhere (macOS, ARM64) sampler_start returns false.
SAMPLER_SUPPORTED :: ODIN_OS==.Windows || (ODIN_OS==.Linux && ODIN_ARCH==.amd64)

SAMPLE_FRAMES :: 32          // of a sample, the innermost first
SAMPLER_THREADS :: 64        // threads one sampler takes
SAMPLE_STACK_MAX :: 1024*1024 // bytes of used stack copied per sample: a whole default stack, so every frame is in the copy

Stack_Sample :: struct {
    clock:i64,  // of Sampler.clock, read while the thread was stopped
    slot:u16,   // of the Sampler_Thread sampled
    depth:u16,  // frames filled
    frames:[SAMPLE_FRAMES]uintptr, // the instruction that ran, then the return addresses
}

Sampler_Thread :: struct {
    os_id:int, // as sync.current_thread_id gives it
    slot:int,  // what its samples carry: a ring of a base.Profile, say
}

Sampler_Clock :: #type proc "contextless" (data:rawptr) -> i64

// threads and samples are read until sampler_stop returns: they outlive it.
Sampler_Desc :: struct {
    threads:[]Sampler_Thread,
    period_us:int,           // between two rounds over the threads; 1000 when 0
    samples:[]Stack_Sample,  // where they go; past its end they are counted in lost
    clock:Sampler_Clock,
    clock_data:rawptr,
}

Sampler :: struct {
    using desc:Sampler_Desc,
    count:int,  // samples written
    lost:int,   // samples that found samples full
    failed:int, // stops that failed: the thread ended, or the system refused
    repeated:int, // Windows: samples of a thread that ran nothing since its last one, copied from it without stopping it
    stopped_ns:i64, // summed over the samples: the threads stood still this long
    copied_bytes:i64,
    unwind_ns:i64,  // summed: unwinding, after the threads ran again
    stopping:bool,
    native:Sampler_Native,
}

// Starts sampling the threads of desc, the samples written as they come.
// false: this system has no sampler, or a thread could not be opened.
sampler_start :: proc(s:^Sampler,desc:Sampler_Desc) -> bool {
    if len(desc.threads)==0 || len(desc.threads)>SAMPLER_THREADS || len(desc.samples)==0 || desc.clock==nil {return false}
    s^={desc=desc}
    if s.period_us<=0 {s.period_us=1000}
    return _sampler_start(s)
}

// Stops sampling and waits for the sampler thread: samples[:count] are written.
sampler_stop :: proc(s:^Sampler) {_sampler_stop(s)}

// What an address of a sample is: its procedure, and file and line when its
// module has them.
Sampled_Symbol :: struct {
    name:string,
    file:string,
    line:int,
}

// The procedure address is in, from the unwind data of its module, which
// every procedure that calls has: [begin, end) of its code, which is code of
// this process and is read as long as its module stays loaded. ok false: no
// unwind data covers address (a leaf without any, or not code), or this
// system has none to read.
sampler_function :: proc(address:uintptr) -> (begin,end:uintptr,ok:bool) {return _sampler_function(address)}

// The symbols of the modules of this process, opened for a while by whoever
// names addresses: each opening is its own, so two of them (two threads, two
// tests) never share or close the other's. Windows: a DbgHelp session of its
// own on a handle of its own; DbgHelp itself is single-threaded, so one
// opening is used by one thread. The crash handler opens its own.
Sampler_Symbols :: struct {
    native:Sampler_Symbols_Native,
    opened:bool,
}

sampler_symbols_open :: proc(s:^Sampler_Symbols) -> bool {
    sampler_symbols_close(s)
    s.opened=_sampler_symbols_open(s)
    return s.opened
}
sampler_symbols_close :: proc(s:^Sampler_Symbols) {
    _sampler_symbols_close(s)
    s^={}
}

// The symbol of address: without the symbols of its module, the module and the
// offset of the start of its procedure (sampler_function), or of address when
// no unwind data covers it. returned: a return address, whose call is the
// instruction before it, as every frame of a sample past the first.
// The file name of the module address is in (a .dll, a .so, the program), in
// allocator; "" when no module holds it. Needs no symbols.
sampler_module :: proc(address:uintptr,allocator:=context.temp_allocator) -> string {return _sampler_module(address,allocator)}

// s may be closed (or zero): then every address is named the second way.
sampler_symbol :: proc(s:^Sampler_Symbols,address:uintptr,returned:bool,allocator:=context.temp_allocator) -> (symbol:Sampled_Symbol,ok:bool) {
    return _sampler_symbol(s,address,returned,allocator)
}
