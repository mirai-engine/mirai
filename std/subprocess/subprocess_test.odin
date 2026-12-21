package subprocess

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"

// The test program is also the child of the tests: started with PROBE as its
// first argument, it does what the second one says and ends before the tests run.
PROBE :: "mirai-subprocess-probe"
PROBE_CPU :: 400*time.Millisecond

@(init)
probe_run :: proc "contextless" () {
    if len(os.args)<3 || os.args[1]!=PROBE {return}
    context=runtime.default_context()
    code:=0
    switch os.args[2] {
    case "args":
        for argument in os.args[3:] {
            os.write_string(os.stdout,argument)
            os.write_byte(os.stdout,0)
        }
    case "streams":
        os.write_string(os.stdout,"out")
        os.write_string(os.stderr,"err")
        code=3
    case "env":
        value,found:=os.lookup_env(os.args[3],context.temp_allocator)
        os.write_string(os.stdout,value if found else "<unset>")
    case "cwd":
        folder,_:=os.get_working_directory(context.temp_allocator)
        os.write_string(os.stdout,folder)
    case "sleep":
        time.sleep(60*time.Second)
    case "spawn":
        // Starts a grandchild, says its pid and waits to be ended.
        grandchild,error:=start({command=probe_command("sleep")})
        if error!=nil {os.exit(1)}
        os.write_string(os.stdout,fmt.tprintf("%d\n",grandchild.pid))
        time.sleep(60*time.Second)
    case "flood":
        chunk:[4096]byte
        for _ in 0..<FLOOD_BYTES/len(chunk) {
            os.write(os.stdout,chunk[:])
            os.write(os.stderr,chunk[:])
        }
    case "echo":
        buffer:[4096]byte
        for {
            count,error:=os.read(os.stdin,buffer[:])
            if error!=nil || count<=0 {break}
            os.write(os.stdout,buffer[:count])
        }
    case "allocate":
        megabytes,_:=strconv.parse_int(os.args[3])
        _,refused:=make([]byte,megabytes<<20)
        os.write_string(os.stdout,"refused" if refused!=nil else "allocated")
    case "hold":
        // Writes every page of what it allocates and holds it until its stdin ends.
        megabytes,_:=strconv.parse_int(os.args[3])
        held,refused:=make([]byte,megabytes<<20)
        if refused!=nil {os.exit(1)}
        for i:=0;i<len(held);i+=4096 {held[i]=1}
        os.write_string(os.stdout,"held")
        buffer:[64]byte
        for {
            count,error:=os.read(os.stdin,buffer[:])
            if error!=nil || count==0 {break}
        }
        code=int(held[len(held)-4096])
    case "spin":
        // A busy runner can deschedule the child. Only the watchdog uses wall time.
        start:=time.tick_now()
        for cpu_used()<PROBE_CPU {
            if time.tick_since(start)>30*time.Second {os.exit(1)}
        }
    case "priority":
        os.write_string(os.stdout,fmt.tprintf("%d",priority_rank()))
    case "stdin":
        buffer:[64]byte
        for {
            count,error:=os.read(os.stdin,buffer[:])
            if error!=nil || count==0 {break}
        }
    case "pipe-isolation":
        code=probe_pipe_isolation(os.args[3])
    case:
        when ODIN_OS==.Windows {code=probe_windows(os.args[2:])} else {code=2}
    }
    os.exit(code)
}

// Several times what a pipe holds.
FLOOD_BYTES :: 1<<20

probe_program :: proc() -> string {
    exe,_:=os.get_executable_path(context.temp_allocator)
    return exe
}

probe_command :: proc(action:string,rest:..string) -> []string {
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,probe_program(),PROBE,action)
    append(&command,..rest)
    return command[:]
}

@(test)
exec_returns_stdout_stderr_and_the_exit_code :: proc(t:^testing.T) {
    state,stdout,stderr,error:=exec({command=probe_command("streams")},context.temp_allocator)
    testing.expectf(t,error==nil,"exec: %v",error)
    testing.expect(t,state.exited)
    testing.expect_value(t,state.exit_code,3)
    testing.expect_value(t,string(stdout),"out")
    testing.expect_value(t,string(stderr),"err")

    // With echo, stdout goes there as the child writes it.
    echoed:strings.Builder
    strings.builder_init(&echoed,context.temp_allocator)
    _,stdout,stderr,error=exec({command=probe_command("streams")},context.temp_allocator,echo=strings.to_writer(&echoed))
    testing.expect(t,error==nil && len(stdout)==0 && string(stderr)=="err")
    testing.expect_value(t,strings.to_string(echoed),"out")
}

// A child bounded in memory cannot allocate past the bound; without it, it can.
@(test)
a_memory_limit_bounds_what_the_child_allocates :: proc(t:^testing.T) {
    when ODIN_OS==.Darwin {return}
    _,stdout,_,error:=exec({command=probe_command("allocate","512")},context.temp_allocator,{memory=128<<20})
    testing.expectf(t,error==nil,"exec: %v",error)
    testing.expect_value(t,string(stdout),"refused")
    _,stdout,_,error=exec({command=probe_command("allocate","512")},context.temp_allocator)
    testing.expectf(t,error==nil,"exec: %v",error)
    testing.expect_value(t,string(stdout),"allocated")
}

// What a child holds reads while it runs, and its peak stays once it exited.
@(test)
the_memory_a_child_holds_reads_while_it_runs_and_its_peak_after_it_exits :: proc(t:^testing.T) {
    HELD :: 256<<20
    process,error:=start({command=probe_command("hold","256")},pipes=.Separate)
    if !testing.expectf(t,error==nil,"start: %v",error) {return}
    defer release(&process)
    said:[4]byte
    count:=0
    for count<len(said) {
        read,read_error:=os.read(process.stdout,said[count:])
        if read_error!=nil || read<=0 {break}
        count+=read
    }
    testing.expect_value(t,string(said[:count]),"held")
    now,running,known:=memory_held(process.pid)
    testing.expectf(t,known && now>=HELD && running>=now,"while it runs: %d now and %d at its peak, of %d",now,running,HELD)
    stdin_close(&process)
    state,wait_error:=wait(&process)
    testing.expectf(t,wait_error==nil && state.exited && state.exit_code==1,"wait: %v %v",wait_error,state)
    testing.expectf(t,process.peak>=HELD,"peak once it exited: %d of %d",process.peak,HELD)
}

// Compare the child's own CPU clock with the parent's accounting after exit.
@(test)
the_processor_time_of_a_child_stays_once_it_exits :: proc(t:^testing.T) {
    process,error:=start({command=probe_command("spin")})
    if !testing.expectf(t,error==nil,"start: %v",error) {return}
    defer release(&process)
    state,wait_error:=wait(&process)
    testing.expectf(t,wait_error==nil && state.exited && state.exit_code==0,"wait: %v %v",wait_error,state)
    testing.expectf(t,process.cpu>=PROBE_CPU*8/10 && process.cpu<=PROBE_CPU*2,"processor time %v of a spin of %v",process.cpu,PROBE_CPU)
}

// A low child runs below a child started without a priority, which runs as
// this process; unless that one is already as low as a low child gets.
@(test)
a_low_priority_child_runs_below_one_without_priority :: proc(t:^testing.T) {
    _,stdout,_,error:=exec({command=probe_command("priority")},context.temp_allocator)
    testing.expectf(t,error==nil,"exec: %v",error)
    normal,_:=strconv.parse_int(string(stdout))
    _,stdout,_,error=exec({command=probe_command("priority")},context.temp_allocator,{priority=.Low})
    testing.expectf(t,error==nil,"exec: %v",error)
    low,_:=strconv.parse_int(string(stdout))
    when ODIN_OS==.Windows {lowest:=2} else {lowest:=-NICENESS_MOST}
    testing.expectf(t,low<normal || normal<=lowest,"low child %d, child without priority %d",low,normal)
}

@(test)
arguments_reach_the_child_as_they_were_given :: proc(t:^testing.T) {
    arguments:=[]string{"plain","with space","","quote\"inside",`trailing\`,`two\\`,`back\"quote`,`\\server\share\`,"tab\there","ñandú 字"}
    _,stdout,_,error:=exec({command=probe_command("args",..arguments)},context.temp_allocator)
    testing.expectf(t,error==nil,"exec: %v",error)
    received:=strings.split(string(stdout),"\x00",context.temp_allocator)
    testing.expect_value(t,len(received),len(arguments)+1)
    for argument,i in arguments {
        if i<len(received) {testing.expect_value(t,received[i],argument)}
    }
}

@(test)
the_environment_given_replaces_the_one_of_this_process :: proc(t:^testing.T) {
    env:=[]string{"MIRAI_SUBPROCESS_VALUE=first","PATH=","MIRAI_SUBPROCESS_VALUE=second"}
    _,stdout,_,error:=exec({command=probe_command("env","MIRAI_SUBPROCESS_VALUE"),env=env},context.temp_allocator)
    testing.expectf(t,error==nil,"exec: %v",error)
    testing.expect_value(t,string(stdout),"second")
    inherited,read_error:=inherited_environment()
    if !testing.expect_value(t,read_error,nil) {return}
    append(&inherited,"MIRAI_SUBPROCESS_VALUE=last")
    _,stdout,_,error=exec({command=probe_command("env","MIRAI_SUBPROCESS_VALUE"),env=inherited[:]},context.temp_allocator)
    testing.expect_value(t,error,nil)
    testing.expect_value(t,string(stdout),"last")
}

@(test)
the_child_starts_in_the_working_directory_given :: proc(t:^testing.T) {
    folder:=filepath.dir(probe_program())
    _,stdout,_,error:=exec({command=probe_command("cwd"),working_dir=folder},context.temp_allocator)
    testing.expectf(t,error==nil,"exec: %v",error)
    received:=strings.trim_right(string(stdout),`\/`)
    testing.expectf(t,strings.equal_fold(received,strings.trim_right(folder,`\/`)),"%q is not %q",received,folder)
}

@(test)
an_invalid_description_starts_nothing :: proc(t:^testing.T) {
    commands:=[][]string{nil,{""},{probe_program(),"a\x00b"}}
    for command in commands {
        _,error:=start({command=command})
        testing.expect_value(t,error,os.Error(.Invalid_Command))
        _,_,_,exec_error:=exec({command=command},context.temp_allocator)
        testing.expect_value(t,exec_error,os.Error(.Invalid_Command))
        _,detached_error:=detached({command=command})
        testing.expect_value(t,detached_error,os.Error(.Invalid_Command))
    }
    for entry in ([]string{"NO_VALUE","=","","A=\x00"}) {
        _,error:=start({command=probe_command("streams"),env={entry}})
        testing.expect_value(t,error,os.Error(.Invalid_Command))
    }
}

@(test)
a_missing_program_is_an_error :: proc(t:^testing.T) {
    for pipes in Pipes {
        _,error:=start({command={"mirai-no-such-program-anywhere"}},pipes=pipes)
        testing.expect_value(t,error,os.Error(.Not_Exist))
    }
    _,_,_,error:=exec({command={"mirai-no-such-program-anywhere"}},context.temp_allocator)
    testing.expect_value(t,error,os.Error(.Not_Exist))
}

// More than a pipe holds on both streams at once: neither stops the child.
@(test)
exec_drains_both_streams_of_a_child_that_floods_them :: proc(t:^testing.T) {
    state,stdout,stderr,error:=exec({command=probe_command("flood")},context.temp_allocator)
    testing.expectf(t,error==nil,"exec: %v",error)
    testing.expect_value(t,state.exit_code,0)
    testing.expect_value(t,len(stdout),FLOOD_BYTES)
    testing.expect_value(t,len(stderr),FLOOD_BYTES)
}

// What a pipe holds several times over goes in and comes back through the
// pipes without a call that waits; merged, stderr arrives on stdout.
@(test)
a_piped_child_is_written_and_read_without_waiting :: proc(t:^testing.T) {
    process,error:=start({command=probe_command("echo")},pipes=.Separate)
    testing.expectf(t,error==nil,"start: %v",error)
    if error!=nil {return}
    defer release(&process)
    text:=strings.repeat("0123456789abcdef",4096,context.temp_allocator)
    back:=make([dynamic]byte,context.temp_allocator)
    buffer:[1000]byte
    sent:=0
    for open,began:=true,time.tick_now();open && time.tick_since(began)<30*time.Second; {
        if sent<len(text) {
            sent+=write(&process,transmute([]byte)text[sent:])
            if sent==len(text) {
                state,_:=wait(&process,0)
                testing.expect(t,!state.exited)
                stdin_close(&process)
            }
        }
        count:int
        count,open=read(&process,.Stdout,buffer[:])
        append(&back,..buffer[:count])
        if count==0 {time.sleep(time.Millisecond)}
    }
    testing.expect_value(t,sent,len(text))
    testing.expect(t,string(back[:])==text)
    state,_:=wait(&process)
    testing.expect(t,state.exited && state.exit_code==0)
    testing.expect_value(t,write(&process,transmute([]byte)text),0)

    merged,merged_error:=start({command=probe_command("streams")},pipes=.Merged)
    testing.expectf(t,merged_error==nil,"start: %v",merged_error)
    if merged_error!=nil {return}
    defer release(&merged)
    said:=make([dynamic]byte,context.temp_allocator)
    for open:=true;open; {
        count:int
        count,open=read(&merged,.Stdout,buffer[:])
        append(&said,..buffer[:count])
    }
    _,open:=read(&merged,.Stderr,buffer[:])
    testing.expect(t,!open)
    testing.expect_value(t,string(said[:]),"outerr")
    merged_state,_:=wait(&merged)
    testing.expect_value(t,merged_state.exit_code,3)
}

// The pid of the grandchild a "spawn" child says it started.
@(private="file")
grandchild_read :: proc(t:^testing.T,child:^Process) -> int {
    said:=make([dynamic]byte,context.temp_allocator)
    buffer:[64]byte
    for began:=time.tick_now();time.tick_since(began)<30*time.Second; {
        count,open:=read(child,.Stdout,buffer[:])
        append(&said,..buffer[:count])
        if strings.contains_rune(string(said[:]),'\n') || !open {break}
        if count==0 {time.sleep(time.Millisecond)}
    }
    pid,_:=strconv.parse_int(strings.trim_space(string(said[:])))
    testing.expectf(t,pid>0 && process_alive(pid),"no grandchild runs: %q",string(said[:]))
    return pid
}

@(private="file")
gone :: proc(pid:int) -> bool {
    for began:=time.tick_now();time.tick_since(began)<10*time.Second; {
        if !process_alive(pid) {return true}
        time.sleep(10*time.Millisecond)
    }
    return false
}

// Terminating a child ends what it started; so does the end of the child
// when it is killed alone, as a crash ends it, without a chance to end anything.
@(test)
a_child_ends_with_its_tree :: proc(t:^testing.T) {
    for kill_parent in ([]bool{false,true}) {
        child,error:=start({command=probe_command("spawn")},pipes=.Separate)
        testing.expectf(t,error==nil,"start: %v",error)
        if error!=nil {return}
        grandchild:=grandchild_read(t,&child)
        if kill_parent {
            testing.expect_value(t,os.process_kill({pid=child.pid,handle=child.handle}),nil)
        } else {
            testing.expect_value(t,terminate(&child,force=true),nil)
        }
        testing.expectf(t,gone(grandchild),"the grandchild %d outlived its parent (parent killed alone: %v)",grandchild,kill_parent)
        release(&child)
    }
}

@(test)
a_detached_child_writes_its_output_to_the_log :: proc(t:^testing.T) {
    log:=strings.concatenate({probe_program(),".detached.log"},context.temp_allocator)
    defer os.remove(log)
    file,open_error:=os.open(log,{.Write,.Create,.Trunc})
    testing.expectf(t,open_error==nil,"open: %v",open_error)
    if open_error!=nil {return}
    process,error:=detached({command=probe_command("streams"),stdout=file,stderr=file})
    os.close(file)
    testing.expectf(t,error==nil,"detached: %v",error)
    if error!=nil {return}
    state,_:=wait(&process)
    testing.expect_value(t,state.exit_code,3)
    written,_:=os.read_entire_file(log,context.temp_allocator)
    testing.expect_value(t,string(written),"outerr")
}

// Run the check in its own process so unrelated tests cannot fork while it has the pipe open.
@(test)
children_hold_no_pipe_of_this_process :: proc(t:^testing.T) {
    for kind in ([]string{"start","detached"}) {
        command:=probe_command("pipe-isolation",kind)
        state,_,stderr,error:=exec({command=command},context.temp_allocator)
        testing.expectf(t,error==nil && state.exit_code==0,"%s: %v %s",kind,error,stderr)
    }
}

// A child that held the writer would keep the reader open. The child waits on
// its own stdin or sleeps, so it is alive while the reader is polled.
@(private="file")
probe_pipe_isolation :: proc(kind:string) -> int {
    reader,writer,pipe_error:=os.pipe()
    if pipe_error!=nil {fmt.eprintfln("pipe: %v",pipe_error);return 1}
    defer os.close(reader)
    child_in,child_in_writer,in_error:=os.pipe()
    if in_error!=nil {os.close(writer);fmt.eprintfln("stdin pipe: %v",in_error);return 1}
    defer os.close(child_in_writer)
    process:Process
    error:os.Error
    if kind=="start" {
        process,error=start({command=probe_command("stdin"),stdin=child_in})
    } else {
        process,error=detached({command=probe_command("sleep")})
    }
    os.close(child_in)
    os.close(writer)
    if error!=nil {fmt.eprintfln("launch: %v",error);return 1}
    defer release(&process)
    ready,poll_error:=pipe_has_data(reader)
    if ready || poll_error!=.Broken_Pipe {
        fmt.eprintfln("a child holds the write end (%v)",poll_error)
        return 1
    }
    return 0
}

// A handle named in inherit stays open in the child after this process
// closes its own, as long as the child runs, and only there.
@(test)
a_child_holds_the_handles_it_inherits_while_it_runs :: proc(t:^testing.T) {
    for kind in ([]string{"start","detached"}) {
        reader,writer,pipe_error:=os.pipe()
        testing.expect(t,pipe_error==nil)
        if pipe_error!=nil {return}
        child_in,child_in_writer,in_error:=os.pipe()
        testing.expect(t,in_error==nil)
        if in_error!=nil {os.close(reader);os.close(writer);return}
        inherit:=[]uintptr{os.fd(writer)}
        process:Process
        error:os.Error
        if kind=="start" {process,error=start({command=probe_command("stdin"),stdin=child_in},inherit=inherit)} else {process,error=detached({command=probe_command("stdin"),stdin=child_in},inherit)}
        os.close(child_in)
        os.close(writer)
        testing.expectf(t,error==nil,"%s: %v",kind,error)
        if error==nil {
            _,poll_error:=pipe_has_data(reader)
            testing.expectf(t,poll_error==nil,"%s: the child does not hold the write end (%v)",kind,poll_error)
            os.close(child_in_writer)
            child_in_writer=nil
            _,_=wait(&process)
            _,poll_error=pipe_has_data(reader)
            testing.expectf(t,poll_error==.Broken_Pipe,"%s: the write end outlived the child (%v)",kind,poll_error)
        }
        os.close(reader)
        if child_in_writer!=nil {os.close(child_in_writer)}
        release(&process)
    }
}
