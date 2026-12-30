package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:cook/build"
import ka "mirai:cook/kai"
import vcs "mirai:kai"
import "mirai:editor/api"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/serial"
import "mirai:std/subprocess"
import "mirai:std/base"
import "mirai:store"

SESSION_USAGE :: "session start|restart|stop|status|sync [project] [paths of sync] [--release] [--no-build] [--copy|--sandbox] [--size WxH [--no-native-resolution]] [--force] [--orphans] [--timeout S] [--store folder] [editor arguments]"
SESSION_SANDBOX_FILE :: "session.sandbox"

SESSION_FILE :: api.SESSION_FILE
Session_Record :: api.Session_Record

// mirai session: an editor of a project, headless and in manual mode, that
// stays open between commands for mirai rpc, capture and mcp to drive.
//   start    builds the project (unless --no-build), opens the editor in the
//            background and returns once its API answers, with its port, its
//            process and its log; one that already answers is reused. Its API
//            takes a free port (session_api_args). --size WxH opens it so that
//            its view renders that many pixels (session_fit). --copy opens instead a
//            fresh copy of the project (session_copy), beside the editor that
//            holds it, after deleting the copies whose editor ended
//   restart  closes it, builds and opens it again, with the mode and the
//            arguments of the last one unless others are given
//   stop     asks it to quit and, with --force, ends it if it does not
//            answer. --orphans ends instead the headless editors of this
//            checkout that no port file names and the sessions whose owner
//            ended (session_owner) and, with a project, deletes its copies
//            whose editor ended. Of a copy, it deletes the copy
//   status   says whether one answers, and which editors of this checkout no
//            port file names
//   sync     brings only the files named from the project into a copy and
//            restarts its session when code or the manifest changed; its
//            editor reads assets again by itself (session_sync.odin)
// The editor names its port in <project>/.mirai/api.json (api.PORT_FILE). An
// editor with a window is never reused, replaced nor closed.
cmd_session :: proc(root:string,args:[]string) -> int {
    if len(args)==0 {fmt.eprintfln("Usage: mirai %s",SESSION_USAGE);return 2}
    verb:=args[0]
    rest:=args[1:]
    folder:="."
    named:=len(rest)>0 && !strings.has_prefix(rest[0],"-")
    if named {folder,rest=rest[0],rest[1:]}
    // What is of the checkout needs no project: status and the orphans.
    checkout:=verb=="status" || (verb=="stop" && slice.contains(rest,"--orphans"))
    if os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        folder=project.path_absolute(folder)
    } else if named || !checkout {
        fmt.eprintfln("mirai session: %s is not a project (%s is missing); pass the project folder",folder,project.PROJECT_FILE)
        return 2
    } else {
        folder=""
    }
    switch verb {
    case "start":   return session_start(root,folder,rest)
    case "restart": return session_restart(root,folder,rest)
    case "stop":    return session_stop(root,folder,rest)
    case "status":  return session_status(root,folder)
    case "sync":    return session_sync(root,folder,rest)
    }
    fmt.eprintfln("Usage: mirai %s",SESSION_USAGE)
    return 2
}

// What start and restart take; what is not theirs goes to the editor.
Session_Options :: struct {
    mode:Build_Mode,
    no_build,force,orphans,copy,sandbox:bool,
    timeout:int, // seconds for the API to answer
    size:[2]int, // pixels its view renders; 0: the window the editor opens with
    store_root:string,
    editor_args:[]string,
}

// problem says what is wrong with args; "" when nothing is.
session_options :: proc(arguments:[]string) -> (options:Session_Options,problem:string) {
    options.timeout=180
    args:[]string
    options.mode,args=build_mode_take(arguments)
    editor_args:=make([dynamic]string,context.temp_allocator)
    no_native:=false
    for i:=0;i<len(args);i+=1 {
        switch args[i] {
        case "--no-build": options.no_build=true
        case "--force":    options.force=true
        case "--orphans":  options.orphans=true
        case "--copy":     options.copy=true
        case "--sandbox":  options.sandbox=true
        case "--no-native-resolution": no_native=true
        case "--size":
            valid:bool
            if i+1<len(args) {options.size,valid=render_size_parse(args[i+1])}
            if !valid || options.size.x<64 || options.size.y<64 || options.size.x>4096 || options.size.y>4096 {return {},"--size is WxH, each between 64 and 4096"}
            i+=1
        case "--timeout":
            value,valid:=0,false
            if i+1<len(args) {value,valid=strconv.parse_int(args[i+1],10)}
            if !valid || value<=0 {return {},"--timeout is a number of seconds"}
            options.timeout=value
            i+=1
        // The build and the editor take it, absolute: the editor runs in the engine.
        case "--store":
            if i+1>=len(args) || args[i+1]=="" || !positional(args[i+1]) {return {},"--store needs the folder of a store"}
            abs:=project.path_absolute(args[i+1],context.temp_allocator)
            options.store_root=abs
            append(&editor_args,"--store",abs)
            i+=1
        case: append(&editor_args,args[i])
        }
    }
    if options.copy && options.sandbox {
        return {},"--copy and --sandbox are alternatives: give one or the other"
    }
    if options.size!={} && (slice.contains(editor_args[:],"--width") || slice.contains(editor_args[:],"--height")) {
        return {},"--size is what the view renders, and --width and --height the window it is in: give one or the other"
    }
    // --render-scale chooses the resolution too: the view spans --size and draws that share of it.
    native:=slice.contains(editor_args[:],"--native-resolution") || slice.contains(editor_args[:],"--render-scale")
    if no_native && (options.size=={} || native) {
        return {},"--no-native-resolution requires --size and conflicts with --native-resolution and --render-scale"
    }
    if options.size!={} && !native && !no_native {append(&editor_args,"--native-resolution")}
    options.editor_args=editor_args[:]
    return options,""
}

// The log of the session of the project at folder.
session_log_path :: proc(folder:string) -> string {
    return project.path(folder,".mirai","session.log",allocator=context.temp_allocator)
}

// Starts an editor that outlives this process, writing stdout and stderr to
// log, which it truncates; it holds the handles of inherit too.
detached_logged :: proc(command:[]string,log,working_dir:string,inherit:=[]uintptr{}) -> (process:subprocess.Process,error:os.Error) {
    file:=os.open(log,{.Write,.Create,.Trunc}) or_return
    defer os.close(file)
    return subprocess.detached({command=command,working_dir=working_dir,stdout=file,stderr=file},inherit)
}

// The port file of the editor of the project at folder, when its process is alive.
session_find :: proc(folder:string) -> (file:api.Port_File,alive:bool) {
    path:=project.path(folder,".mirai",api.PORT_FILE,allocator=context.temp_allocator)
    data,error:=os.read_entire_file(path,context.temp_allocator)
    if error!=nil {return}
    if serial.text_decode(string(data),&file,context.temp_allocator)!="" || file.port<=0 || file.pid<=0 {return {},false}
    return file,subprocess.process_alive(file.pid)
}

// A copied port file or a reused port must not direct edits to another workspace.
session_matches :: proc(folder:string,file:api.Port_File,revision:api.Author_Revision) -> bool {
    return revision.revision!="" && revision.pid==file.pid && project.path_same(file.project,folder) &&
        project.path_same(revision.project,folder)
}

// Waits up to wait for a process to end, and ends it when it does not.
process_end :: proc(pid:int,wait:time.Duration) {
    start:=time.tick_now()
    for subprocess.process_alive(pid) {
        if time.tick_since(start)>=wait {
            subprocess.process_kill(pid)
            return
        }
        time.sleep(250*time.Millisecond)
    }
}

// The session of the project that answers, or one opened for a command, which
// closes it when reused is false; code is not 0 after saying why there is none.
// What the command draws in a session it reuses waits, saying for whom, for a
// measurement it is no part of to end (workspace.measurement_wait), as
// opening one waits for its turn of the GPU, each at most timeout seconds. no_gpu: one it opens takes none.
session_borrow :: proc(root,folder:string,mode:Build_Mode,command:string,store_root:="",timeout:=180,no_gpu:=false) -> (file:api.Port_File,reused:bool,code:int) {
    alive:bool
    file,alive=session_find(folder)
    reused=alive && session_answers(file.port)
    if reused && !session_reusable(root,folder,mode,file,command) {return file,reused,1}
    if reused && file.device!="" && !session_draw_wait(root,command,time.Duration(timeout)*time.Second) {return file,reused,1}
    if !reused {
        if ended:=session_ended(folder);ended!="" {
            fmt.eprintfln("mirai %s: %s",command,ended)
            return file,false,1
        }
        given:=make([dynamic]string,context.temp_allocator)
        if store_root!="" {append(&given,"--store",store_root)}
        if no_gpu {append(&given,"--no-gpu")}
        file,code=session_open(root,folder,mode,false,timeout,given[:])
    }
    return
}

// Waits at most limit for a measurement to end before a command draws in an open session; false after
// saying who measures.
session_draw_wait :: proc(root,command:string,limit:time.Duration) -> bool {
    ready:=workspace.measurement_wait(root,notice=proc(holder:string) {
        fmt.eprintfln("mirai: waiting for a measurement to finish before drawing in the session (%s)",holder)
    },limit=limit)
    if !ready {fmt.eprintfln("mirai %s: waited %s for the measurement, the time it was given. Run it again when it ends, or give it more time.",command,duration_text(limit))}
    return ready
}

// Why no command opens another editor of the project at folder on its own:
// the editor its port file names ended without removing it (it crashed, was
// killed or ended itself, as the GPU watchdog does), with what its log says
// last. "" when the file names none or one that runs.
session_ended :: proc(folder:string) -> string {
    if folder=="" {return ""}
    file,alive:=session_find(folder)
    if alive || file.pid==0 {return ""}
    said:=""
    if file.manual {
        log:=session_log_path(folder)
        data,_:=os.read_entire_file(log,context.temp_allocator)
        if last:=strings.trim_space(string(data));last!="" {
            if at:=strings.last_index_byte(last,'\n');at>=0 {last=strings.trim_space(last[at+1:])}
            said=fmt.tprintf("; its log (%s) ends with: %s",log,last)
        }
    }
    return fmt.tprintf("the editor of %s (pid %d) ended without closing%s; no command opens another by itself: mirai session start %s does, once what ended it is known",folder,file.pid,said,folder)
}

// One call of a command to its session; what fails goes to stderr.
session_call :: proc(command:string,port:int,method:string,params:any,timeout_ms:=600000) -> (result:string,ok:bool) {
    text,_:=serial.text_encode(params,.Line,context.temp_allocator,sparse=true)
    response,err,called:=api.rpc_call(port,method,string(text),1,timeout_ms,context.allocator)
    if !called {fmt.eprintfln("mirai %s: %s: %s",command,method,api.error_text(err,context.temp_allocator))}
    return response,called
}

session_answers :: proc(port:int) -> bool {
    // Probing the registry leaves the step timings for the next actual engine.status call.
    _,_,called:=api.rpc_call(port,"engine.describe",`{"prefix":"engine.status"}`,1,5000,context.temp_allocator)
    return called
}

session_record :: proc(folder:string) -> (record:Session_Record,found:bool) {
    data,error:=os.read_entire_file(project.path(folder,".mirai",SESSION_FILE,allocator=context.temp_allocator),context.temp_allocator)
    if error!=nil || serial.text_decode(string(data),&record,context.temp_allocator)!="" || record.pid<=0 {return {},false}
    return record,true
}

@(private="file")
session_record_write :: proc(folder:string,record:Session_Record) {
    data,encoded:=serial.text_encode(record,.Pretty,context.temp_allocator)
    if !encoded {return}
    _=os.write_entire_file(project.path(folder,".mirai",SESSION_FILE,allocator=context.temp_allocator),data)
}

// Only the port file of pid: another editor of the project may have written its own.
@(private="file")
session_port_remove :: proc(folder:string,pid:int) {
    if file,_:=session_find(folder);file.pid==pid || file.pid==0 {
        _=os.remove(project.path(folder,".mirai",api.PORT_FILE,allocator=context.temp_allocator))
    }
}

@(private="file")
session_print :: proc(folder:string,file:api.Port_File) {
    fmt.printfln(`{{"project":%q,"port":%d,"pid":%d,"device":%q,"log":%q}}`,folder,file.port,file.pid,file.device,session_log_path(folder))
}

@(private="file")
session_start :: proc(root,folder:string,args:[]string) -> int {
    options,problem:=session_options(args)
    if problem=="" && (options.force || options.orphans) {problem="--force belongs to stop and restart, and --orphans to stop"}
    if problem!="" {fmt.eprintfln("mirai session: %s. Usage: mirai %s",problem,SESSION_USAGE);return 2}
    opened:=folder
    copy_lock:workspace.Lock
    defer workspace.lock_release(&copy_lock)
    if options.copy {
        scratch_sweep_say(folder,"session")
        copy,lock,copy_problem:=session_copy(folder)
        if copy_problem!="" {fmt.eprintfln("mirai session: %s",copy_problem);return 1}
        opened,copy_lock=copy,lock
    }
    if options.sandbox {
        if problem:=session_sandbox_enter(folder,options.store_root);problem!="" {
            fmt.eprintfln("mirai session: %s",problem)
            return 1
        }
    }
    file,code:=session_open(root,opened,options.mode,options.no_build,options.timeout,options.editor_args,options.size)
    if code!=0 {
        if options.copy {
            workspace.lock_release(&copy_lock)
            session_copy_remove(opened,"session start")
        }
        if options.sandbox {_=session_sandbox_leave(folder,"session start")}
        return code
    }
    if options.copy {fmt.eprintfln("mirai session: opened a copy of %s; mirai rpc --project %s drives it and mirai session stop %s closes and deletes it",folder,opened,opened)}
    if options.sandbox {fmt.eprintfln("mirai session: opened %s in a Kai sandbox; mirai session stop %s closes it and restores every file",folder,folder)}
    session_print(opened,file)
    return 0
}

@(private="file")
session_restart :: proc(root,folder:string,args:[]string) -> int {
    options,problem:=session_options(args)
    if problem=="" && (options.orphans || options.copy || options.sandbox) {problem="--orphans belongs to stop, and --copy and --sandbox to start"}
    if problem!="" {fmt.eprintfln("mirai session restart: %s. Usage: mirai %s",problem,SESSION_USAGE);return 2}
    mode,editor_args:=options.mode,options.editor_args
    // The session opens again with the arguments it was opened with, unless others are given.
    if record,recorded:=session_record(folder);recorded && len(editor_args)==0 && options.size=={} {editor_args=record.args}
    closed:=false
    if file,alive:=session_find(folder);alive {
        if !file.manual {
            fmt.eprintfln("mirai session restart: the project is open in a windowed editor (pid %d), which is not a session; close it from its window",file.pid)
            return 1
        }
        if closed=session_close(folder,file,options.force,"session restart");!closed {return 1}
    }
    file,code:=session_open(root,folder,mode,options.no_build,options.timeout,editor_args,options.size)
    if code!=0 {
        if closed {fmt.eprintln("mirai session restart: the previous session closed and no other is open")}
        return code
    }
    session_print(folder,file)
    return 0
}

// The editor of the project that answers, or a new one built and opened in
// the background; code is not 0 after saying why it could not. With a size,
// its view renders that many pixels (session_fit).
session_open :: proc(root,folder:string,mode:Build_Mode,no_build:bool,timeout:int,editor_args:[]string,size:=[2]int{}) -> (file:api.Port_File,code:int) {
    // The editor already open, if any; found is false without one.
    open :: proc(root,folder:string,mode:Build_Mode,size:[2]int) -> (file:api.Port_File,code:int,found:bool) {
        file,found=session_find(folder)
        if !found {return}
        // Another editor would take its port file and leave it out of reach.
        if !session_answers(file.port) {
            if file.manual {fmt.eprintfln("mirai session: the headless editor of the project (pid %d) does not answer: it is busy or hung; mirai session stop %s --force closes it",file.pid,folder)}
            else {fmt.eprintfln("mirai session: the project is open in a windowed editor (pid %d) that does not answer; close it",file.pid)}
            return {},1,true
        }
        if !session_reusable(root,folder,mode,file,"session") {return {},1,true}
        if size=={} {return file,0,true}
        if rendered,shown,_:=view_sizes(file.port);rendered!=size && shown!=size {
            fmt.eprintfln("mirai session: the open session (pid %d) renders %dx%d; mirai session restart %s --size %dx%d opens it again at that size",file.pid,rendered.x,rendered.y,folder,size.x,size.y)
            return {},1,true
        }
        return file,0,true
    }
    if found_file,found_code,found:=open(root,folder,mode,size);found {return found_file,found_code}
    // The build can close and open the session of the project itself, so it
    // goes before the lock; what is opened meanwhile is found under it.
    if !no_build {
        if built,_,_:=build_project(root,.Editor,{folder},mode,progress=os.stderr);built!=0 {return {},built}
    }
    // Two at once would open two editors: the second waits and finds the first.
    lock,_:=workspace.lock_acquire(project.path(folder,".mirai","session.lock",allocator=context.temp_allocator),fmt.tprintf("pid %d, mirai session in %s",os.get_pid(),folder),proc(holder:string) {
        fmt.eprintfln("mirai session: waiting for another session of the project to open (%s)",holder!=""?holder:"another process")
    })
    defer workspace.lock_release(&lock)
    if found_file,found_code,found:=open(root,folder,mode,size);found {return found_file,found_code}
    if size=={} {return session_launch(root,folder,mode,timeout,editor_args)}
    return session_fit(root,folder,mode,timeout,editor_args,size)
}

// Opens the editor so that its view renders size: in a window larger by what
// the panels and the bars took the last time (view_border_read) and, when they
// take something else now, once more in the one that fits. One that renders
// another size is closed.
@(private="file")
session_fit :: proc(root,folder:string,mode:Build_Mode,timeout:int,editor_args:[]string,size:[2]int) -> (file:api.Port_File,code:int) {
    density:=view_density(editor_args)
    border:=view_border_read(folder,density)
    window:=size+border
    for _ in 0..<2 {
        args:=make([dynamic]string,context.temp_allocator)
        append(&args,..editor_args)
        append(&args,"--width",fmt.tprintf("%d",window.x),"--height",fmt.tprintf("%d",window.y))
        if file,code=session_launch(root,folder,mode,timeout,args[:]);code!=0 {return}
        rendered,shown,said:=view_sizes(file.port)
        // Scaled, it spans size and renders less: fitted as Native would be.
        if slice.contains(editor_args,"--render-scale") {rendered=shown}
        fitted,problem:=view_window(size,window,rendered,shown,said)
        if problem=="" && fitted==window {
            if window-size!=border {view_border_write(folder,density,window-size)}
            return file,0
        }
        session_close(folder,file,true,"session start")
        if problem!="" {fmt.eprintfln("mirai session: the editor %s; it was closed",problem);return {},1}
        window=fitted
    }
    fmt.eprintfln("mirai session: the editor does not render %dx%d at any window it was opened at",size.x,size.y)
    return {},1
}

// Opens the editor in the background and waits for its API, under the
// session.lock of the project.
@(private="file")
session_launch :: proc(root,folder:string,mode:Build_Mode,timeout:int,editor_args:[]string) -> (file:api.Port_File,code:int) {
    _=os.remove(project.path(folder,".mirai",api.PORT_FILE,allocator=context.temp_allocator))
    layers_isolate(root)
    log:=session_log_path(folder)
    engine:=build.engine_mode_resolve(root,mode)
    editor_args:=session_api_args(editor_args)
    turn:workspace.Lock
    charge:i64
    if !slice.contains(editor_args,"--no-gpu") {
        turned:bool
        if turn,charge,turned=gpu_turn(root,folder,fmt.tprintf("session start %s",folder),limit=time.Duration(timeout)*time.Second);!turned {return {},1}
    }
    defer workspace.lock_release(&turn)
    command:=make([dynamic]string)
    append(&command,project_engine_paths(root,folder,engine).editor_program,"--project",folder,"--headless")
    append(&command,..editor_args)
    append(&command,..gpu_turn_args(&turn))
    process,error:=detached_logged(command[:],log,root,gpu_turn_inherit(&turn))
    if error!=nil {fmt.eprintfln("mirai session: could not open %s: %v",command[0],error);return {},1}
    gpu_turn_hand_over(&turn,process,fmt.tprintf("the session of %s",folder),charge)
    session_record_write(folder,{process.pid,editor_args,session_owner()})
    // The timeout counts from the start, and again from each time the count
    // of pipelines the editor compiled rose: a cold driver takes minutes.
    since:=time.tick_now()
    compiled,compiling:=-1,0
    api_seen:=false
    said:Maybe(time.Tick)
    for time.duration_seconds(time.tick_since(since))<f64(timeout) {
        found,alive:=session_find(folder)
        api_seen||=alive
        if !api_seen {
            if made,total,seen:=session_compiling(session_log_end(log));seen && made!=compiled {
                since,compiled,compiling=time.tick_now(),made,total
                if at,was:=said.?;!was || time.tick_since(at)>=SESSION_PROGRESS_SAY {
                    fmt.eprintfln("mirai session: the editor compiles shaders %d/%d; it is waited for while the count rises",made,total)
                    said=time.tick_now()
                }
            }
        } else if alive && session_answers(found.port) {
            card,known:=workspace.gpu_card(root)
            preferred,_:=os.lookup_env("MIRAI_GPU",context.temp_allocator)
            if problem:=workspace.gpu_off_card(card,known,found.device,preferred);problem!="" {
                session_close(folder,found,true)
                fmt.eprintfln("mirai session: the editor was closed: %s",problem)
                return {},1
            }
            return found,0
        }
        if state,_:=subprocess.wait(&process,0);state.exited {
            fmt.eprintfln("mirai session: the editor exited before opening the API (exit code %d); its log:",state.exit_code)
            session_log_tail(log)
            return {},1
        }
        time.sleep(250*time.Millisecond)
    }
    // Left open, it would run out of reach, holding the binaries of the engine.
    subprocess.process_kill(process.pid)
    if !api_seen && compiled>=0 {
        fmt.eprintfln("mirai session: the editor compiled no shader for %d s at %d/%d and was closed (pid %d); one alone takes minutes on some drivers: pass --timeout S with more seconds. Most of what it compiled is kept for the next start; its log:",timeout,compiled,compiling,process.pid)
    } else {
        fmt.eprintfln("mirai session: the API did not answer in %d s and the editor was closed (pid %d); its log:",timeout,process.pid)
    }
    session_log_tail(log)
    return {},1
}

// How often session_open says the count of shaders the editor compiled.
SESSION_PROGRESS_SAY :: 10*time.Second
// Bytes of the end of the log of a session that starts read for its progress.
SESSION_LOG_END :: 16<<10

// The last count of pipelines the editor wrote to its log text while it
// compiles those it starts with (project.PIPELINES_PROGRESS); found is false
// before it writes one.
session_compiling :: proc(text:string) -> (made,total:int,found:bool) {
    at:=strings.last_index(text,project.PIPELINES_PROGRESS)
    if at<0 {return}
    rest:=text[at+len(project.PIPELINES_PROGRESS):]
    if end:=strings.index_any(rest,"\r\n");end>=0 {rest=rest[:end]}
    slash:=strings.index_byte(rest,'/')
    if slash<0 {return}
    m,made_ok:=strconv.parse_int(rest[:slash],10)
    n,total_ok:=strconv.parse_int(rest[slash+1:],10)
    if !made_ok || !total_ok || m<0 || n<m {return}
    return m,n,true
}

// The last SESSION_LOG_END bytes of the log; "" when it cannot be read.
session_log_end :: proc(log:string) -> string {
    file,error:=os.open(log)
    if error!=nil {return ""}
    defer os.close(file)
    size,_:=os.file_size(file)
    buffer:=make([]u8,SESSION_LOG_END,context.temp_allocator)
    read,_:=os.read_at(file,buffer,max(size-SESSION_LOG_END,0))
    return string(buffer[:max(read,0)])
}

// Whether an editor of the project that answers can serve a headless session
// in mode. One with a window is the user's: it is not driven frame by frame,
// and a second editor would take its port file. One that runs binaries older
// than those of now is reused with a warning on stderr: it keeps what it
// loaded until it is opened again. command names who asks.
session_reusable :: proc(root,folder:string,mode:Build_Mode,file:api.Port_File,command:string) -> bool {
    if file.engine=="" {
        fmt.eprintfln("mirai %s: the open session (pid %d) does not say which binaries it runs; mirai session restart opens it again",command,file.pid)
        return true
    }
    if !file.manual {
        fmt.eprintfln("mirai %s: the project is open in a windowed editor (pid %d); close it, drive it with mirai rpc --project %s, or test a copy of it with mirai session start %s --copy",command,file.pid,folder,folder)
        return false
    }
    engine:=build.engine_mode_resolve(root,mode)
    paths:=project_engine_paths(root,folder,engine)
    stale:string
    switch {
    case !project.path_same(file.engine,paths.folder): stale=fmt.tprintf("runs the binaries of %s, not those of %s",file.engine,paths.folder)
    case file.stamp!=build.engine_stamp_of(paths.folder,context.temp_allocator): stale="runs engine binaries older than the last build"
    case !build.engine_current(root,engine,paths.defines): stale="runs an engine whose sources changed afterwards"
    case file.library!=build.target_stamp_of(folder,.Editor,context.temp_allocator): stale="runs a project library older than the last one built"
    case:
        p,error:=project.open(folder,root,context.temp_allocator)
        if error.code==.None && build.target_state(&p,.Editor,"",mode==.Dev,engine)!=.Current {stale="runs a project library whose sources changed afterwards"}
        if error.code==.None {project.close(&p)}
    }
    if stale!="" {fmt.eprintfln("mirai %s: the open session (pid %d) %s; mirai session restart opens it with the current build",command,file.pid,stale)}
    return true
}

// Asks the editor to quit, which leaves its files as they are, and with
// force ends it when it does not answer; without, it says how to go on and
// closed is false. command names who asks.
session_close :: proc(folder:string,file:api.Port_File,force:bool,command:="session stop") -> (closed:bool) {
    _,err,called:=api.rpc_call(file.port,"engine.shutdown","{}",1,10000,context.temp_allocator)
    // An editor that shuts down may close the connection before it answers.
    if !called {for at:=time.tick_now();subprocess.process_alive(file.pid) && time.tick_since(at)<3*time.Second; {time.sleep(50*time.Millisecond)}}
    if !called && !force && subprocess.process_alive(file.pid) {
        fmt.eprintfln("mirai %s: the editor (pid %d) did not close: %s; `mirai %s %s --force` ends it",command,file.pid,api.error_text(err,context.temp_allocator),command,folder)
        return false
    }
    process_end(file.pid,20*time.Second)
    session_port_remove(folder,file.pid)
    return true
}

// <project>/.mirai/tmp/<SESSION_COPY_PREFIX>*: the copies session start --copy
// makes. Under the generated folder they stay out of the assets folder that the
// editor of the project watches, out of its packages and out of version
// control, on the same disk as the caches they take.
SESSION_COPY_PREFIX :: "session-copy-"

// Whether a path relative to the project, with forward slashes, stays out of
// a copy: what is not the project's (kai.structural) and the generated folder
// except caches and thumbnails. Build products including shader generations
// go separately (build.build_state_copy).
session_copy_skips :: proc(relative:string) -> bool {
    first,_,rest:=strings.partition(relative,"/")
    if first!=project.FOLDER_NAMES[.Generated] {return vcs.structural(relative)}
    if rest=="" {return false}
    kept,_,_:=strings.partition(rest,"/")
    if kept!=project.CACHE_FOLDER && kept!=project.THUMBNAIL_FOLDER {return true}
    return strings.has_suffix(relative,".lock")
}

// <copy>/.mirai/<SESSION_COPY_LOCK>: held by the session start that makes a copy, from before its
// first file until its editor answers or start gives up, so that a sweep (scratch_sweep) leaves
// it alone.
SESSION_COPY_LOCK :: "copy.lock"

// A fresh copy of the project at folder under its .mirai/tmp/, without what
// session_copy_skips leaves out, with what the builds of the project left
// naming the copy, and its SESSION_COPY_LOCK, which the caller
// releases once the editor of the copy answers; problem says why it could not
// and what to do. read_only_assets shares the assets folder (session_mirror)
// for a command that never writes in it.
session_copy :: proc(folder:string,read_only_assets:=false) -> (copy:string,lock:workspace.Lock,problem:string) {
    temporary:=project.path(folder,".mirai","tmp",allocator=context.temp_allocator)
    if error:=os.make_directory_all(temporary);error!=nil {
        return "",{},fmt.tprintf("could not create %s (%v); check that the project folder is writable",temporary,error)
    }
    copies,copies_locked:=workspace.lock_acquire(project.path(temporary,SCRATCH_LOCK,allocator=context.temp_allocator),fmt.tprintf("pid %d, mirai session start --copy",os.get_pid()))
    created,error:=os.make_directory_temp(temporary,SESSION_COPY_PREFIX+"*",context.temp_allocator)
    if error==nil {
        copy=project.path_absolute(created)
        locked:bool
        if lock,locked=workspace.lock_acquire(project.path(copy,".mirai",SESSION_COPY_LOCK,allocator=context.temp_allocator),fmt.tprintf("pid %d, mirai session start --copy",os.get_pid()));!locked {
            problem=fmt.tprintf("could not lock the copy %s; check that it is writable",copy)
        }
    }
    if copies_locked {workspace.lock_release(&copies)}
    if error!=nil {return "",{},fmt.tprintf("could not create a copy in %s (%v); check that it is writable",temporary,error)}
    if problem!="" {
        _=os.remove_all(copy)
        return "",{},problem
    }
    if problem=session_mirror(folder,copy,read_only_assets);problem!="" {
        workspace.lock_release(&lock)
        _=os.remove_all(copy)
        return "",{},fmt.tprintf("%s; free the disk or close what holds the file, and start again",problem)
    }
    return copy,lock,""
}

// Brings the project at folder into copy. Into a new copy, one without its
// project file, it takes what session_copy_skips leaves in, with what the
// builds of the project left naming the copy. Into one that has it, only the
// files of the project outside its generated folder that differ in size or
// time, and it deletes those the project no longer has, so what the copy built
// against its own engine stays. A file is a clone of the project's where the
// volume shares blocks (base.file_clone), else a copy. With
// read_only_assets the assets folder of the copy is a link to the project's
// (base.folder_link), which session_copy_remove deletes alone, and
// otherwise a folder of its own, whichever of both it was before. folder is
// only read; problem says what failed.
session_mirror :: proc(folder,copy:string,read_only_assets:=false) -> (problem:string) {
    // The source may be open. Only the destination is written, even before a migration.
    writer,taken,holder,failed:=workspace.lock_take(workspace.writer_path(copy),"mirai project copy")
    if failed {return fmt.tprintf("cannot create the workspace lock in %s",copy)}
    if !taken {return fmt.tprintf("the project copy %s is in use by %s",copy,holder)}
    defer workspace.lock_release(&writer)
    fresh:=!os.is_file(project.path(copy,project.PROJECT_FILE,allocator=context.temp_allocator))
    if error:=os.make_directory_all(copy);error!=nil {return fmt.tprintf("could not create %s (%v)",copy,error)}
    assets:=project.FOLDER_NAMES[.Assets]
    shared:=project.path(copy,assets,allocator=context.temp_allocator)
    if there,error:=os.lstat(shared,context.temp_allocator);error==nil && (read_only_assets || there.type==.Symlink) {
        // os.remove_all deletes a link without what it points to.
        if error=os.remove_all(shared);error!=nil {return fmt.tprintf("could not delete %s (%v)",shared,error)}
    }
    if source:=project.path_absolute(project.path(folder,assets,allocator=context.temp_allocator));read_only_assets && os.is_dir(source) {
        if error:=base.folder_link(source,shared);error!=nil {return fmt.tprintf("could not link %s to %s (%v)",shared,source,error)}
    }
    // Each relative path of from it takes, with its info; problem says what failed.
    walk :: proc(from:string,fresh,read_only_assets:bool,each:proc(relative:string,info:os.File_Info,data:rawptr) -> string,data:rawptr) -> (problem:string) {
        walker:=os.walker_create(from)
        defer os.walker_destroy(&walker)
        for info in os.walker_walk(&walker) {
            if info.fullpath=="" {continue}
            relative,relative_error:=os.get_relative_path(from,info.fullpath,context.temp_allocator)
            if relative_error!=nil {return fmt.tprintf("%s is not inside %s (%v)",info.fullpath,from,relative_error)}
            relative,_=strings.replace_all(relative,"\\","/",context.temp_allocator)
            first,_,_:=strings.partition(relative,"/")
            if session_copy_skips(relative) || !fresh && first==project.FOLDER_NAMES[.Generated] || read_only_assets && first==project.FOLDER_NAMES[.Assets] {
                if info.type==.Directory {os.walker_skip_dir(&walker)}
                continue
            }
            if problem=each(relative,info,data);problem!="" {return}
        }
        if path,error:=os.walker_error(&walker);error!=nil {return fmt.tprintf("could not read %s (%v)",path,error)}
        return ""
    }
    Mirror :: struct {folder,copy:string,fresh:bool}
    m:=Mirror{folder,copy,fresh}
    problem=walk(folder,fresh,read_only_assets,proc(relative:string,info:os.File_Info,data:rawptr) -> string {
        m:=(^Mirror)(data)
        to:=project.path(m.copy,relative,allocator=context.temp_allocator)
        failed:os.Error
        #partial switch info.type {
        case .Directory: failed=os.make_directory_all(to)
        case .Regular:
            if there,error:=os.stat(to,context.temp_allocator);!m.fresh && error==nil && there.size==info.size && there.modification_time==info.modification_time {return ""}
            // A clone is made only where no file is.
            if !m.fresh {_=os.remove(to)}
            if !base.file_clone(info.fullpath,to,info.mode) {failed=os.copy_file(to,info.fullpath)}
            if failed==nil {failed=os.change_times(to,info.access_time,info.modification_time)}
        }
        if failed!=nil {return fmt.tprintf("could not copy %s to %s (%v)",info.fullpath,to,failed)}
        return ""
    },&m)
    if problem!="" {return}
    if fresh {
        if !build.build_state_copy(folder,copy) {return fmt.tprintf("could not copy build state from %s to %s",folder,copy)}
        return ""
    }
    return walk(copy,false,read_only_assets,proc(relative:string,info:os.File_Info,data:rawptr) -> string {
        m:=(^Mirror)(data)
        if info.type!=.Regular || os.exists(project.path(m.folder,relative,allocator=context.temp_allocator)) {return ""}
        if error:=os.remove(info.fullpath);error!=nil {return fmt.tprintf("could not delete %s, which the project no longer has (%v)",info.fullpath,error)}
        return ""
    },&m)
}

// Whether a copy is being made or opened, or an editor of it runs.
session_copy_live :: proc(copy:string) -> bool {
    for name in ([]string{SESSION_COPY_LOCK,"session.lock"}) {
        lock,taken,_,failed:=workspace.lock_take(project.path(copy,".mirai",name,allocator=context.temp_allocator),"mirai session sweeping copies")
        if taken {workspace.lock_release(&lock)}
        else if !failed {return true}
    }
    file,_:=session_find(copy)
    record,_:=session_record(copy)
    return session_copy_editor(copy,file.pid) || session_copy_editor(copy,record.pid)
}

// Whether pid is a program that runs and opens the copy: a pid reused by another
// process does not keep a copy. One whose arguments cannot be read does.
session_copy_editor :: proc(copy:string,pid:int) -> bool {
    if pid<=0 || !subprocess.process_alive(pid) {return false}
    info,error:=os.process_info_by_pid(pid,{.Command_Args,.Working_Dir},context.temp_allocator)
    if error!=nil || .Command_Args not_in info.fields {return true}
    opened,_:=engine_arguments(info.command_args,info.working_dir)
    return project.path_same(opened,copy)
}

// The editor arguments of a headless session: a free API port, never api.DEFAULT_PORT, which
// stays the one of the user's editor (and of the tools that call it without a project), unless
// they name one. mirai rpc --project, mcp and capture find it by the port file of the project.
session_api_args :: proc(editor_args:[]string) -> []string {
    for arg in editor_args {if arg=="--api-port" || arg=="--no-api" {return editor_args}}
    args:=make([dynamic]string,0,len(editor_args)+2,context.temp_allocator)
    append(&args,..editor_args)
    append(&args,"--api-port","0")
    return args[:]
}

// Whether folder is a copy session_copy made.
session_copied :: proc(folder:string) -> bool {
    if !strings.has_prefix(os.base(folder),SESSION_COPY_PREFIX) {return false}
    temporary:=os.dir(folder)
    generated:=os.dir(temporary)
    if os.base(temporary)!="tmp" || os.base(generated)!=project.FOLDER_NAMES[.Generated] {return false}
    return os.is_file(project.path(os.dir(generated),project.PROJECT_FILE,allocator=context.temp_allocator))
}

// Deletes a copy whose editor ended, and of a shared assets folder only its
// link (os.remove_all); false after saying why it could not.
session_copy_remove :: proc(copy,command:string) -> bool {
    if error:=os.remove_all(copy);error!=nil {
        fmt.eprintfln("mirai %s: could not delete the copy %s (%v); delete the folder once no process holds its files",command,copy,error)
        return false
    }
    return true
}

// Whether path is inside folder, with either slash.
path_inside :: proc(path,folder:string) -> bool {
    p,_:=strings.replace_all(path,"\\","/",context.temp_allocator)
    f,_:=strings.replace_all(strings.trim_right(folder,"/\\"),"\\","/",context.temp_allocator)
    return len(f)>0 && len(p)>len(f) && p[len(f)]=='/' && project.path_same(p[:len(f)],f)
}

@(private="file")
session_log_tail :: proc(log:string) {
    data,_:=os.read_entire_file(log,context.temp_allocator)
    text:=string(data)
    lines:=strings.split_lines(text,context.temp_allocator)
    for line in lines[max(len(lines)-30,0):] {fmt.eprintln(line)}
}

@(private="file")
session_stop :: proc(root,folder:string,args:[]string) -> int {
    force,orphans:=false,false
    for arg in args {
        switch arg {
        case "--force":   force=true
        case "--orphans": orphans=true
        case: return argument_unknown("session stop",arg)
        }
    }
    if orphans {return session_stop_orphans(root,folder)}
    copied:=session_copied(folder)
    sandboxed:=session_sandboxed(folder)
    file,alive:=session_find(folder)
    if !alive {
        _=os.remove(project.path(folder,".mirai",api.PORT_FILE,allocator=context.temp_allocator))
        if copied {
            if !session_copy_remove(folder,"session stop") {return 1}
            fmt.println("There was no open session; its copy was deleted.")
            return 0
        }
        if sandboxed {
            if !session_sandbox_leave(folder,"session stop") {return 1}
            fmt.println("There was no open session; its Kai sandbox was restored.")
            return 0
        }
        fmt.println("There is no open session.")
        return 0
    }
    if !file.manual {
        fmt.eprintfln("mirai session stop: the project is open in a windowed editor (pid %d), which is not a session; close it from its window",file.pid)
        return 1
    }
    if !session_close(folder,file,force || copied) {return 1}
    if copied {
        if !session_copy_remove(folder,"session stop") {return 1}
        fmt.println("Session closed and its copy deleted.")
        return 0
    }
    if sandboxed {
        if !session_sandbox_leave(folder,"session stop") {return 1}
        fmt.println("Session closed and Kai sandbox restored.")
        return 0
    }
    fmt.println("Session closed.")
    return 0
}

// Enters a Kai sandbox owned by a session on folder, recording the store root
// in <folder>/.mirai/session.sandbox so session stop restores it.
session_sandbox_enter :: proc(folder,store_root:string) -> string {
    sr:=store_root
    if sr=="" {sr=store.default_root(context.temp_allocator)}
    s,se:=store.open(sr)
    if se!=.None {return fmt.tprintf("the store at %s does not open (%v): pass another with --store",sr,se)}
    defer store.close(&s)
    why:string
    if e:=ka.sandbox_enter(folder,&s,&why);e!=.None {
        if why!="" {return why}
        return fmt.tprintf("could not start a Kai sandbox on %s (%v); use --copy for a non-Kai project or when an editor holds it",folder,e)
    }
    marker:=project.path(folder,".mirai",SESSION_SANDBOX_FILE,allocator=context.temp_allocator)
    if os.make_directory_all(os.dir(marker))!=nil {
        _,_=ka.sandbox_leave(folder,&s)
        return fmt.tprintf("could not create %s",os.dir(marker))
    }
    if os.write_entire_file(marker,transmute([]u8)strings.concatenate({sr,"\n"},context.temp_allocator))!=nil {
        _,_=ka.sandbox_leave(folder,&s)
        return fmt.tprintf("could not write %s",marker)
    }
    return ""
}

// Whether folder has a Kai sandbox started by mirai session start --sandbox.
session_sandboxed :: proc(folder:string) -> bool {
    return os.is_file(project.path(folder,".mirai",SESSION_SANDBOX_FILE,allocator=context.temp_allocator))
}

// Restores the Kai sandbox recorded by session_sandbox_enter and removes its marker.
session_sandbox_leave :: proc(folder,command:string) -> bool {
    marker:=project.path(folder,".mirai",SESSION_SANDBOX_FILE,allocator=context.temp_allocator)
    bytes,read_err:=os.read_entire_file(marker,context.temp_allocator)
    if read_err!=nil {return true}
    sr:=strings.trim_space(string(bytes))
    if sr=="" {sr=store.default_root(context.temp_allocator)}
    s,se:=store.open(sr)
    if se!=.None {
        fmt.eprintfln("mirai %s: the store at %s does not open (%v): once it does, mirai session stop %s takes the project back",command,sr,se,folder)
        return false
    }
    defer store.close(&s)
    why:string
    if _,e:=ka.sandbox_leave(folder,&s,&why);e!=.None {
        fmt.eprintfln("mirai %s: %s",command,why!=""?why:fmt.tprintf("could not restore the Kai sandbox (%v)",e))
        return false
    }
    _=os.remove(marker)
    return true
}

@(private="file")
session_status :: proc(root,folder:string) -> int {
    code:=0
    if folder!="" {
        code=1
        file,alive:=session_find(folder)
        switch {
        case !alive: fmt.println("There is no open session.")
        case !session_answers(file.port): fmt.printfln("The editor of the project (pid %d) does not answer: it is busy or hung.",file.pid)
        case:
            session_print(folder,file)
            code=0
        }
    }
    listed:=0
    for p in engine_processes(engine_folder(root)) {
        if !program_is_editor(p.program) {continue}
        role:=engine_process_role(p)
        if role!=.Orphan && role!=.Unknown {continue}
        if listed==0 {fmt.eprintln("mirai session: editors of this checkout that no api.json names (rpc and session do not see them):")}
        listed+=1
        fmt.eprintfln("  %s",engine_process_text(p,role))
    }
    if folder=="" && listed==0 {fmt.println("There are no orphan editors in this checkout.")}
    return code
}

// The programs that stand between the process that runs a command and this
// one: shells and launchers, which end with the command.
SESSION_LAUNCHERS :: [?]string{"sh","bash","zsh","dash","fish","ksh","env","nohup","timeout","uv","cmd","powershell","pwsh","eco","mirai"}

// The process this command is run from: the nearest ancestor that is no
// launcher (SESSION_LAUNCHERS), as the agent that runs a shell for each
// command; 0 when it cannot be told.
session_owner :: proc() -> int {
    return session_owner_of(workspace.process_lineage()[1:])
}

@(private)
session_owner_of :: proc(ancestors:[]int) -> int {
    launchers:=SESSION_LAUNCHERS
    for pid in ancestors {
        info,error:=os.process_info_by_pid(pid,{.Executable_Path},context.temp_allocator)
        if error!=nil || info.executable_path=="" {return 0}
        name:=strings.to_lower(filepath.stem(info.executable_path),context.temp_allocator)
        if !slice.contains(launchers[:],name) {return pid}
    }
    return 0
}

// Whether the process a session was opened from ended: then no one drives it.
session_owner_gone :: proc(record:Session_Record) -> bool {
    return record.owner>0 && !subprocess.process_alive(record.owner)
}

// Ends the headless orphans of the checkout, of the project at folder when
// it is not "", and the sessions whose owner ended. One with a window is only
// named.
@(private="file")
session_stop_orphans :: proc(root,folder:string) -> int {
    closed,kept,failed:=0,0,0
    for p in engine_processes(engine_folder(root)) {
        if !program_is_editor(p.program) {continue}
        if folder!="" && !project.path_same(p.project,folder) {continue}
        if engine_process_role(p)==.Session {
            record,_:=session_record(p.project)
            file,alive:=session_find(p.project)
            if !alive || !session_owner_gone(record) {continue}
            if !session_close(p.project,file,true,"session stop --orphans") {
                failed+=1
                continue
            }
            closed+=1
            fmt.printfln("Session closed: pid %d, %s; the process it was opened from (pid %d) ended.",p.pid,p.project,record.owner)
            continue
        }
        if engine_process_role(p)!=.Orphan {continue}
        if !p.headless {
            kept+=1
            fmt.eprintfln("mirai session: not closing %s",engine_process_text(p,.Orphan))
            continue
        }
        if !subprocess.process_kill(p.pid) {
            failed+=1
            fmt.eprintfln("mirai session: could not close the orphan editor pid %d",p.pid)
            continue
        }
        closed+=1
        fmt.printfln("Orphan editor closed: pid %d, %s.",p.pid,p.project)
    }
    if closed+kept+failed==0 {fmt.println("There are no orphan editors.")}
    if folder!="" {
        swept,held:=scratch_sweep(folder)
        if swept>0 {fmt.printfln("Deleted %d entries of %s that no process holds.",swept,scratch_folder(folder))}
        if held>0 {
            failed+=1
            fmt.eprintfln("mirai session: %d entries of %s that no process holds could not be deleted while a process holds their files",held,scratch_folder(folder))
        }
    }
    return failed>0?1:0
}

// A program of the engine of a checkout that runs: an editor, a player or the importer.
Engine_Process :: struct {
    pid,parent:int,
    program:string, // its executable, with forward slashes
    project:string, // the absolute folder its --project names; "" when it names none
    headless:bool,
    read:bool,      // its arguments could be read: without them project and headless are unknown
}

// What a program of the engine is to mirai session.
Engine_Role :: enum u8 {
    Session,   // a headless editor mirai session opened: the port file and the record of its project name it
    Reachable, // an editor the port file of its project names, opened otherwise (mirai edit)
    Orphan,    // an editor no port file names: rpc, mcp and session do not reach it
    Program,   // a player or the importer
    Unknown,   // its arguments could not be read
}

// The folder of the binaries of every mode of the engine of the checkout.
engine_folder :: proc(root:string) -> string {
    return filepath.dir(build.engine_paths(root,.Release,context.temp_allocator).folder)
}

program_is_editor :: proc(program:string) -> bool {
    return strings.equal_fold(filepath.stem(program),"mirai-editor")
}

// The programs that run from folder or a folder inside it, but this one.
engine_processes :: proc(folder:string) -> []Engine_Process {
    pids,error:=os.process_list(context.temp_allocator)
    if error!=nil {return nil}
    found:=make([dynamic]Engine_Process,context.temp_allocator)
    for pid in pids {
        if pid==os.get_pid() {continue}
        info,info_error:=os.process_info_by_pid(pid,{.Executable_Path},context.temp_allocator)
        if info_error!=nil || !path_inside(info.executable_path,folder) {continue}
        p:=Engine_Process{pid=pid}
        p.program,_=strings.replace_all(info.executable_path,"\\","/",context.temp_allocator)
        full,_:=os.process_info_by_pid(pid,{.PPid,.Command_Args,.Working_Dir},context.temp_allocator)
        if .PPid in full.fields {p.parent=full.ppid}
        if .Command_Args in full.fields {
            p.read=true
            p.project,p.headless=engine_arguments(full.command_args,full.working_dir)
        }
        append(&found,p)
    }
    return found[:]
}

// The project a program of the engine opens and whether it runs without a
// window, from its arguments; a relative project is of working.
engine_arguments :: proc(args:[]string,working:string) -> (folder:string,headless:bool) {
    for arg,i in args {
        if arg=="--headless" {headless=true}
        if arg=="--project" && i+1<len(args) {folder=args[i+1]}
    }
    if folder=="" {return}
    if !os.is_absolute_path(folder) && working!="" {folder=project.path(working,folder,allocator=context.temp_allocator)}
    folder,_=os.clean_path(folder,context.temp_allocator)
    folder,_=strings.replace_all(folder,"\\","/",context.temp_allocator)
    return
}

// What a program of the engine is, by the pids the port file (port) and the
// record (recorded) of its project name: 0 when they name none.
engine_role :: proc(p:Engine_Process,port,recorded:int) -> Engine_Role {
    switch {
    case !p.read:                         return .Unknown
    case !program_is_editor(p.program):   return .Program
    case port!=p.pid:                     return .Orphan
    case recorded==p.pid && p.headless:   return .Session
    }
    return .Reachable
}

engine_process_role :: proc(p:Engine_Process) -> Engine_Role {
    port,recorded:=0,0
    if p.project!="" {
        file,_:=session_find(p.project)
        record,_:=session_record(p.project)
        port,recorded=file.pid,record.pid
    }
    return engine_role(p,port,recorded)
}

// A program of the engine, whether it has a window and what to do so that
// it lets go of its binaries.
engine_process_text :: proc(p:Engine_Process,role:Engine_Role) -> string {
    name:=filepath.base(p.program)
    window:=p.headless?"headless":"windowed"
    switch role {
    case .Unknown:   return fmt.tprintf("pid %d, %s, its arguments unread (its project and whether it has a window are unknown): close it",p.pid,p.program)
    case .Program:   return fmt.tprintf("pid %d, %s %s of %s: close it",p.pid,name,window,p.project!=""?p.project:"no project")
    case .Session:   return fmt.tprintf("pid %d, %s headless: the mirai session of %s; mirai session stop %s closes it and mirai build editor %s restarts it by itself",p.pid,name,p.project,p.project,p.project)
    case .Orphan:
        if p.headless {return fmt.tprintf("pid %d, %s headless of %s, orphan (without the api.json of its project): mirai session stop --orphans closes it",p.pid,name,p.project)}
        return fmt.tprintf("pid %d, %s windowed of %s, without the api.json of its project: close it from its window",p.pid,name,p.project)
    case .Reachable:
        if p.headless {return fmt.tprintf("pid %d, %s headless of %s, opened outside mirai session: mirai rpc engine.shutdown --project %s closes it",p.pid,name,p.project,p.project)}
        return fmt.tprintf("pid %d, %s windowed of %s: the editor of a person (mirai edit); close it from its window",p.pid,name,p.project)
    }
    return ""
}

// Before a build replaces the binaries of the engine of a mode. The build
// moves aside the ones a program runs (build.engine_unlock), so nothing stops
// it: the programs that run them go on with the binaries they started with,
// each one said in a line, until they start again. Not the session mirai
// session opened for the project at folder, which takes the build when it
// ends (session_take).
engine_release :: proc(folder,binaries,command:string) {
    running:=engine_processes(binaries)
    session:=0
    for p in running {
        if folder!="" && engine_process_role(p)==.Session && project.path_same(p.project,folder) {session=p.pid}
    }
    others:=0
    for p in running {
        if session!=0 && (p.pid==session || p.parent==session) {continue}
        if others==0 {fmt.eprintfln("mirai %s: these go on with the engine binaries of %s they started with; they take the new ones when they start again:",command,binaries)}
        others+=1
        fmt.eprintfln("  pid %d, %s %s of %s",p.pid,filepath.base(p.program),p.headless?"headless":"windowed",p.project!=""?p.project:"no project")
    }
}

// How long the session has to take a build (session_take): the load, and the
// editor that starts again.
SESSION_TAKE_S :: 180

// The session mirai session opened for the project takes what the builds
// since it loaded its binaries left, and the command ends once it runs them:
// the libraries and the shaders. The libraries of the engine built again
// whose declarations stand go in place, with its documents, its Play and its
// history as they are (build.engine_swap); otherwise it starts again with its
// documents. Says which in a line, with what keeps it from going on.
session_take :: proc(folder:string,paths:build.Engine_Paths,log:^os.File) {
    file,alive:=session_find(folder)
    if !alive || !file.manual {return}
    if !project.path_same(file.engine,paths.folder) {
        fmt.eprintfln("mirai build: the session of %s (pid %d) runs the engine binaries of %s, and the project builds the engine with %s in %s; mirai session restart opens it with them",folder,file.pid,file.engine,len(paths.defines)>0?strings.join(paths.defines,", ",context.temp_allocator):"no defines it reads",paths.folder)
        return
    }
    now:=build.engine_stamp_of(paths.folder,context.temp_allocator)
    libraries,restart:=build.engine_swap(paths.mode,file.stamp,now,context.temp_allocator)
    started:=time.tick_now()
    result,err,called:=api.rpc_call(file.port,"build.start",`{"target":"built"}`,1,SESSION_TAKE_S*1000,context.temp_allocator)
    reply:struct {restarting:bool}
    if !called || err.code!=0 || serial.text_decode(result,&reply,context.temp_allocator,skip_unknown=true)!="" {
        fmt.eprintfln("mirai build: the session of %s (pid %d) did not take this build (%s); mirai session restart opens it with it",folder,file.pid,err.message!=""?err.message:"it did not answer")
        return
    }
    if !reply.restarting {
        names:=make([dynamic]string,context.temp_allocator)
        for library in libraries {append(&names,library.file)}
        fmt.fprintfln(log,"Session of %s (pid %d) runs this build after %.1f s, without starting again%s%s.",folder,file.pid,time.duration_seconds(time.tick_since(started)),len(names)>0?": it took in place ":"",strings.join(names[:],", ",context.temp_allocator))
        return
    }
    for time.duration_seconds(time.tick_since(started))<SESSION_TAKE_S {
        if next,answers:=session_find(folder);answers && next.pid!=file.pid && session_answers(next.port) {
            fmt.fprintfln(log,"Session of %s started again on this build with its documents after %.1f s (pid %d, before %d): %s.",folder,time.duration_seconds(time.tick_since(started)),next.pid,file.pid,restart!=""?restart:"the worlds of the project do not fit the room they have")
            return
        }
        time.sleep(250*time.Millisecond)
    }
    fmt.eprintfln("mirai build: the session of %s did not answer %d s after starting again; mirai session status says what runs",folder,SESSION_TAKE_S)
}
