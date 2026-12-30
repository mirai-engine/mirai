package build

import "base:runtime"
import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:project"
import "mirai:std/subprocess"

// The tests of a package run from one executable built with -build-mode:test,
// which stays where test_executable says. It is compiled again only when the
// content of what its last build read changed (fingerprint, with the
// _test.odin files of every folder it read: a build of tests reads them), its
// flags or the compiler, so a checkout that restores the text compiles nothing.
// It runs with the names asked (-tests:) and what it says is read a line at a
// time (Test_Output). mirai test builds the packages of the engine through it,
// from their sources; a Test job, a package of a project against the libraries
// its editor links.

// How long a test may run while no other one starts or ends (test_hung).
TEST_TIMEOUT :: 120*time.Second

// The stack each thread of a test executable reserves. Windows gives 1 MB, a tenth of what the
// editor tests that keep a Session, an App and a UI context on the stack can come near; Linux and
// macOS give 8 MB.
TEST_STACK_FLAG :: "-extra-linker-flags:/STACK:8388608" when ODIN_OS==.Windows else ""

// How a test executable runs.
Test_Options :: struct {
    names:[]string,               // the tests, by name; empty: all of them
    timeout:time.Duration,        // test_hung; 0 does not watch
    quiet:bool,                   // only failures, warnings and the summary are shown
    priority:subprocess.Priority,
}

// What the tests of a run did.
Test_Report :: struct {
    compiled:bool,
    total,passed:int,
    failed:[]Test_Failure,
}

Test_Failure :: struct {
    package_name,name:string,
    messages:[]string, // what the test logged at error level and above, with where
}

// The build of the test executable of a package. Everything it points to is of allocator.
Test_Build :: struct {
    allocator:runtime.Allocator,
    root,compiler,executable:string,
    flags:[]string,                // what identifies the build besides its sources and the compiler
    compiled_filter:string,        // the names already passed to core:testing by the compiler
    command:[]string,              // of the compiler; none when the executable there stands
    compile:Compile,               // its compiler, which writes compile.staged
    sources_staged:string,
    states_added,states_seen:bool, // test_states_asked of the flags
    started:time.Time,
    running:bool,
    failure:Failure,               // .None: it stands or was built
    diagnostics:[]Diagnostic,
    said:string,                   // by the compiler besides its diagnostics, or why it did not build
}

// A run of a test executable. Everything it points to is of allocator.
Test_Run :: struct {
    allocator:runtime.Allocator,
    output:Test_Output,
    path:string,           // the package as the notes of the runner name it
    timeout:time.Duration,
    root,executable,remaining:string, // remaining is the comma-separated filter of later batches
    environment:[]string,
    priority:subprocess.Priority,
    completed:int,         // tests in earlier batches
    prior_failure:bool,
    process:subprocess.Process, // its stdout and stderr come through one pipe
    pending:[dynamic]u8,
    lines:[dynamic]string, // what it said to show and the notes of the runner, oldest first: the caller may take them
    running,exited:bool,
    exit_code:int,         // -1 when it did not start, could not be waited for or was killed
}

// Where the test executable of a package stays: in folder, named after the
// path of the package under root, or after its name and a hash of its path
// when it lies outside.
test_executable :: proc(folder,root,package_folder:string,allocator:=context.allocator) -> string {
    at:=project.path_absolute(package_folder,context.temp_allocator)
    under:=strings.trim_right(project.path_absolute(root,context.temp_allocator),"/")
    name:string
    if len(at)>len(under) && at[len(under)]=='/' && project.path_same(at[:len(under)],under) {
        name,_=strings.replace_all(at[len(under)+1:],"/","_",context.temp_allocator)
    } else {
        name=fmt.tprintf("%s-%x",at[strings.last_index_byte(at,'/')+1:],u32(xxhash.XXH3_64_default(transmute([]u8)at)))
    }
    return project.path(folder,strings.concatenate({name,project.EXECUTABLE_SUFFIX},context.temp_allocator),allocator=allocator)
}

// Where the test executables of the packages of a project stay.
project_tests_folder :: proc(project_root:string,allocator:=context.allocator) -> string {
    return project.path(project.folder_path(project_root,.Generated,context.temp_allocator),"build","tests",allocator=allocator)
}

// Where the executables of the programs of a project (its tools/content) stay.
project_programs_folder :: proc(project_root:string,allocator:=context.allocator) -> string {
    return project.path(project.folder_path(project_root,.Generated,context.temp_allocator),"build","programs",allocator=allocator)
}

// The flag that gives the threads of a test executable the stack of the system with the most:
// none when the flags already pass linker flags of their own.
test_link_flag :: proc(flags:[]string) -> string {
    for flag in flags {if strings.has_prefix(flag,"-extra-linker-flags:") {return ""}}
    return TEST_STACK_FLAG
}

// Whether the flags let the runner see when each test starts and ends: added,
// when it asks core:testing for it (ODIN_TEST_LOG_STATE_CHANGES) because no
// flag does; seen, unless a flag turns it off or logs less than info.
test_states_asked :: proc(flags:[]string) -> (added,seen:bool) {
    added,seen=true,true
    for flag in flags {
        if !strings.has_prefix(flag,"-define:") {continue}
        name,_,value:=strings.partition(flag[len("-define:"):],"=")
        switch name {
        case "ODIN_TEST_LOG_STATE_CHANGES":
            added=false
            seen=seen && value!="false" && value!="0"
        case "ODIN_TEST_LOG_LEVEL":
            seen=seen && (value=="debug" || value=="info")
        }
    }
    return
}

// What compiling the tests of the package in folder takes, or with tests
// false its main: no command when the executable there was built from what
// is there now. root: the engine, what paths count relative to; flags: those
// after the package, the collections among them.
test_build_plan :: proc(root,compiler,folder,executable:string,flags:[]string,allocator:=context.allocator,tests:=true,names:[]string=nil) -> (b:Test_Build) {
    context.allocator=allocator
    b.allocator=allocator
    b.root,b.compiler,b.executable=slashes(root,allocator),slashes(compiler,allocator),slashes(executable,allocator)
    identity:=make([dynamic]string)
    append(&identity,"build",slashes(folder,allocator))
    if tests {append(&identity,"-build-mode:test")}
    // test_filter_leak: core:testing loses the builder of -tests: (docs/ODIN_WORKAROUNDS.md).
    if tests && len(names)>0 && slice.contains(flags,"-sanitize:address") {
        b.compiled_filter=strings.join(names,",")
        if b.compiled_filter=="" {b.failure=.Out_Of_Memory;return}
        append(&identity,strings.concatenate({"-define:ODIN_TEST_NAMES=",b.compiled_filter}))
    }
    for flag in flags {
        if b.compiled_filter!="" && strings.has_prefix(flag,"-define:ODIN_TEST_NAMES=") {continue}
        append(&identity,strings.clone(flag))
    }
    if stack:=test_link_flag(flags);tests && stack!="" {append(&identity,stack)}
    if tests {b.states_added,b.states_seen=test_states_asked(flags)}
    if b.states_added {append(&identity,"-define:ODIN_TEST_LOG_STATE_CHANGES=true")}
    // It is compiled under a staging name: the PDB it names is the one it is published with.
    pdb_name_published(&identity,b.executable)
    b.flags=identity[:]
    if test_build_current(&b) {return}
    slash:=strings.last_index_byte(b.executable,'/')
    stem:=strings.trim_suffix(b.executable[slash+1:],project.EXECUTABLE_SUFFIX)
    staging:=fmt.aprintf("%s/.%s-build-%d",b.executable[:max(slash,0)],stem,os.get_pid())
    b.compile={staged=strings.concatenate({staging,project.EXECUTABLE_SUFFIX}),streams={fmt.aprintf("%s.err",staging),fmt.aprintf("%s.out",staging)},library=-1}
    b.sources_staged=test_sources_file(b.compile.staged)
    command:=make([dynamic]string)
    append(&command,b.compiler)
    append(&command,..b.flags)
    append(&command,fmt.aprintf("-out:%s",b.compile.staged),"-json-errors","-export-dependencies:json",fmt.aprintf("-export-dependencies-file:%s",b.sources_staged))
    b.command=command[:]
    return
}

// What the compiler read to build a test executable, and the fingerprint of it.
@(private)
test_sources_file :: proc(executable:string) -> string {return fmt.aprintf("%s.sources.json",executable)}

@(private)
test_stamp_file :: proc(executable:string) -> string {return fmt.tprintf("%s.build",executable)}

// Whether the executable there was built from the content there is now.
@(private)
test_build_current :: proc(b:^Test_Build) -> bool {
    if !os.is_file(b.executable) {return false}
    saved,_,stamped:=stamp_read(test_stamp_file(b.executable))
    sources,listed:=dependencies_read(test_sources_file(b.executable),context.temp_allocator)
    if !stamped || !listed {return false}
    hash,_:=fingerprint(b.root,b.compiler,b.flags,sources,tests=true)
    return hash==saved
}

// Starts the compiler of a test executable that needs one (compile_start).
// environment: of the compiler; nil, the one of this process. false, with why
// in said, when it does not start.
test_build_start :: proc(b:^Test_Build,environment:[]string=nil) -> bool {
    if len(b.command)==0 {return true}
    context.allocator=b.allocator
    folder:=b.executable[:max(strings.last_index_byte(b.executable,'/'),0)]
    if os.make_directory_all(folder)!=nil {
        b.failure,b.said=.Write_Failed,fmt.aprintf("could not make %s",folder)
        return false
    }
    b.started=time.now()
    if !compile_start(&b.compile,b.root,b.command,environment) {
        b.failure,b.said=.Compiler_Failed,fmt.aprintf("could not run %s",b.compiler)
        return false
    }
    b.running=true
    return true
}

// Waits at most wait for the compiler of a test executable. True once it
// ended, or when there was none: the executable stands, published with its
// fingerprint (publish_and_stamp), unless failure says why it was not built.
test_build_poll :: proc(b:^Test_Build,wait:time.Duration=0) -> bool {
    if !b.running {return true}
    state,error:=subprocess.wait(&b.compile.process,wait)
    if error==os.General_Error.Timeout || (error==nil && !state.exited) {return false}
    b.running=false
    context.allocator=b.allocator
    if error!=nil {
        b.failure,b.said=.Compiler_Failed,fmt.aprintf("%s: %v",b.compiler,error)
    } else {
        b.diagnostics,b.said,b.failure,_=compile_end(&b.compile,state.exit_code,b.allocator)
    }
    if b.failure==.None {
        sources,_:=dependencies_read(b.sources_staged,context.temp_allocator)
        // One a run left aside is free once a later build gets here.
        slash:=strings.last_index_byte(b.executable,'/')
        if entries,listed:=os.read_all_directory_by_path(b.executable[:max(slash,0)],context.temp_allocator);listed==nil {
            for entry in entries {
                if strings.has_prefix(entry.name,b.executable[slash+1:]) && strings.has_suffix(entry.name,".old") {_=os.remove(entry.fullpath)}
            }
        }
        retired:=fmt.tprintf("%s.%d.old",b.executable,os.get_pid())
        if published,_:=publish_and_stamp(b.compile.staged,b.executable,retired,sources,{file=test_stamp_file(b.executable),sources_file=test_sources_file(b.executable),sources_staged=b.sources_staged,root=b.root,compiler=b.compiler,flags=b.flags,tests=true,started=b.started});!published {
            b.failure,b.said=.Output_Locked,fmt.aprintf("could not replace %s",b.executable)
        }
    }
    if b.failure!=.None {
        _=os.remove(b.compile.staged)
        _=os.remove(b.sources_staged)
    }
    return true
}

// Stops the compiler of a test executable; the executable of before stands.
test_build_cancel :: proc(b:^Test_Build) {
    if !b.running {return}
    subprocess.release(&b.compile.process)
    b.running=false
    for file in ([4]string{b.compile.streams[0],b.compile.streams[1],b.compile.staged,b.sources_staged}) {_=os.remove(file)}
}

// Starts the executable b left, with the tests of options and environment (nil:
// that of this process). It runs in the root of the engine b was planned with,
// whatever package it tests, so a relative path in a test is relative to the
// engine. path names the package in the notes of the runner. false, with why
// in lines, when it does not start.
test_run_start :: proc(r:^Test_Run,b:^Test_Build,path:string,options:Test_Options,environment:[]string=nil,allocator:=context.allocator) -> bool {
    r^={allocator=allocator,exit_code=-1}
    context.allocator=allocator
    r.path=strings.clone(path)
    r.output={quiet=options.quiet,states_hidden=b.states_added,finished=-1,running=make(map[string]time.Tick)}
    r.timeout=options.timeout if b.states_seen else 0
    r.root,r.executable,r.priority=strings.clone(b.root),strings.clone(b.executable),options.priority
    r.remaining=strings.join(options.names,",")
    if len(options.names)>0 && r.remaining=="" {
        append(&r.lines,fmt.aprintf("%s: could not form the test filter",r.path))
        return false
    }
    if b.compiled_filter!="" {
        if r.remaining!=b.compiled_filter {
            append(&r.lines,fmt.aprintf("%s: the test selection changed since the build",r.path))
            return false
        }
        r.remaining=""
    }
    if len(r.remaining)>test_filter_limit(r.executable) && environment!=nil {
        r.environment=make([]string,len(environment))
        for value,i in environment {r.environment[i]=strings.clone(value)}
    }
    return test_batch_start(r,environment)
}

// CreateProcessW allows 32767 UTF-16 units including the terminator. UTF-8 byte
// counts are conservative for paths and identifiers. Allow quotes around the path.
@(private="file")
test_filter_limit :: proc(executable:string) -> int {
    return 32767-len(executable)-len(`"" -tests:`)-1
}

@(private="file")
test_batch_start :: proc(r:^Test_Run,environment:[]string) -> bool {
    r.exited,r.exit_code=false,-1
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,r.executable)
    if len(r.remaining)>0 {
        names:=r.remaining
        r.remaining=""
        if limit:=test_filter_limit(r.executable);len(names)>limit {
            at:=strings.last_index_byte(names[:max(limit+1,0)],',')
            if at<=0 {
                append(&r.lines,fmt.aprintf("%s: a single test name is too long for the command line",r.path))
                return false
            }
            names,r.remaining=names[:at],names[at+1:]
        }
        append(&command,fmt.tprintf("-tests:%s",names))
    }
    process,error:=subprocess.start({working_dir=r.root,command=command[:],env=environment},{priority=r.priority},.Merged)
    if error!=nil {
        append(&r.lines,fmt.aprintf("%s: could not run %s: %v",r.path,r.executable,error))
        return false
    }
    r.process=process
    r.running=true
    r.output.changed=time.tick_now()
    return true
}

// Reads what the executable said since the last call and waits at most wait
// for it to end. True once it ended, or was killed because it hung
// (test_hung): its tests that ran then count as failed.
test_run_poll :: proc(r:^Test_Run,wait:time.Duration=0) -> bool {
    if !r.running {return true}
    context.allocator=r.allocator
    test_run_read(r)
    if !r.exited {
        state,error:=subprocess.wait(&r.process,0 if r.process.stdout!=nil else wait)
        switch {
        case error==nil && state.exited:
            r.exited,r.exit_code=true,state.exit_code
            // What it wrote before it ended; a child of it may keep the pipe open.
            test_run_read(r)
        case error!=nil && error!=os.General_Error.Timeout:
            append(&r.lines,fmt.aprintf("%s: the test executable could not be waited for: %v",r.path,error))
            r.exited=true
        case test_hung(r.output,r.timeout,time.tick_now()):
            subprocess.release(&r.process)
            r.exited=true
            if len(r.pending)>0 {test_run_feed(r,{'\n'})}
            test_hung_say(r)
        case:
            if r.process.stdout!=nil && wait>0 {time.sleep(min(wait,5*time.Millisecond))}
            return false
        }
    }
    if len(r.pending)>0 {test_run_feed(r,{'\n'})}
    if r.exit_code!=0 && !r.output.summary && !r.output.hung {test_crash_say(r)}
    subprocess.release(&r.process)
    r.running=false
    if r.remaining!="" && r.output.summary && !r.output.hung {
        r.completed+=r.output.finished
        r.prior_failure||=r.exit_code!=0
        r.output.finished,r.output.started=-1,0
        r.output.summary,r.output.shown=false,false
        clear(&r.output.stopped)
        return !test_batch_start(r,r.environment)
    }
    return true
}

// Kills a run that did not end.
test_run_cancel :: proc(r:^Test_Run) {
    if !r.running {return}
    subprocess.release(&r.process)
    r.running=false
}

// What the tests of a run that ended did. ok: they all ran and passed.
test_run_report :: proc(r:^Test_Run,allocator:=context.allocator) -> (report:Test_Report,ok:bool) {
    out:=&r.output
    report.compiled=true
    report.total=r.completed+(out.finished if out.finished>=0 else out.started)
    failed:=make([dynamic]Test_Failure,allocator)
    for name in out.failed {
        dot:=strings.last_index_byte(name,'.')
        append(&failed,Test_Failure{strings.clone(name[:max(dot,0)],allocator),strings.clone(test_bare(name),allocator),test_messages(out,name,allocator)})
    }
    report.failed=failed[:]
    report.passed=max(report.total-len(failed),0)
    return report,r.remaining=="" && !r.prior_failure && r.exit_code==0 && len(failed)==0 && !out.hung
}

// What is ready in the pipe, a bounded amount per call.
@(private="file")
test_run_read :: proc(r:^Test_Run) {
    buffer:[16384]u8
    for _ in 0..<64 {
        count,_:=subprocess.read(&r.process,.Stdout,buffer[:])
        if count==0 {return}
        test_run_feed(r,buffer[:count])
    }
}

@(private="file")
test_run_feed :: proc(r:^Test_Run,data:[]u8) {
    append(&r.pending,..data)
    start:=0
    for i in 0..<len(r.pending) {
        if r.pending[i]!='\n' {continue}
        if text,show:=test_output_line(&r.output,string(r.pending[start:i]),time.tick_now());show {append(&r.lines,strings.clone(text))}
        start=i+1
    }
    remove_range(&r.pending,0,start)
}

// Says that the executable ended before its summary, with the tests that ran.
@(private="file")
test_crash_say :: proc(r:^Test_Run) {
    names:=test_running_failed(&r.output)
    if len(names)>0 {
        append(&r.lines,fmt.aprintf("%s: the executable crashed (code 0x%X) while %s %s",r.path,u32(r.exit_code),len(names)==1?"this one ran:":"these ran:",strings.join(names,", ",context.temp_allocator)))
    } else {
        append(&r.lines,fmt.aprintf("%s: the executable crashed (code 0x%X) before saying which test ran",r.path,u32(r.exit_code)))
    }
}

// Says why the executable was killed, and counts the tests that ran as failed.
@(private="file")
test_hung_say :: proc(r:^Test_Run) {
    out:=&r.output
    out.hung=true
    names:=test_running_failed(out)
    seconds:=time.duration_seconds(r.timeout)
    text:string
    switch {
    case len(names)>0:
        text=fmt.aprintf("%s: %s %s more than %.0f s and no other test started or ended in that time; the executable was killed (--timeout S changes the limit)",
            r.path,strings.join(names,", ",context.temp_allocator),len(names)==1?"has run for":"have run for",seconds)
    case out.summary:
        text=fmt.aprintf("%s: the executable kept running %.0f s after its tests ended; it was killed",r.path,seconds)
    case out.started==0:
        text=fmt.aprintf("%s: the executable started no test in %.0f s; it was killed",r.path,seconds)
    case:
        text=fmt.aprintf("%s: no test started or ended in %.0f s; the executable was killed",r.path,seconds)
    }
    append(&r.lines,text)
}
