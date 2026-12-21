package editor

import "core:fmt"
import "core:os"
import "core:time"
import "mirai:cook/workspace"
import "mirai:host"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/subprocess"

// mirai-editor --project <folder> [options]: edits the library editor of a
// project built against the binaries of the engine (mirai edit). frame is
// advance as the program names it, through the table of this library: an
// editor a build left since (engine_take) runs from the next frame.
launch :: proc(args:[]string,frame:proc(s:^Session) -> bool) -> int {
    platform.crash_handler_install()
    options,understood:=options_read(args)
    if !understood {fmt.eprintln(USAGE_TEXT);return EDITOR_USAGE}
    root:=host.project_argument(args)
    defer delete(root)
    options.project=root
    if report,_:=os.lookup_env(platform.CRASH_REPORT_VARIABLE,context.temp_allocator);report=="" {
        folder:=project.folder_path(root,.Generated,context.temp_allocator)
        if error:=base.make_directory_all(folder);error==nil {
            file:=project.path(folder,"editor-crash.txt",allocator=context.temp_allocator)
            if error:=os.set_env(platform.CRASH_REPORT_VARIABLE,file);error!=nil {fmt.eprintfln("mirai: could not set up the crash report: %v",error)}
            // The events before a fault, which the report copies after the stack.
            events:=project.path(folder,EVENTS_FILE,allocator=context.temp_allocator)
            if error:=os.set_env(platform.CRASH_EVENTS_VARIABLE,events);error!=nil {fmt.eprintfln("mirai: could not set up the events of the crash report: %v",error)}
        } else {fmt.eprintfln("mirai: could not create the crash report folder: %v",error)}
    }
    writer:workspace.Lock
    if !options.check_api && !options.launcher {
        if !options.headless && options.frames==0 && options.share==0 && options.join=="" && options.documents=="" {
            switch session_show(root) {
            case .None:
            case .Shown: return EDITOR_OK
            case .Busy: return EDITOR_FAILED
            }
        }
        path:=workspace.writer_path(root)
        // A restart starts the successor just before the old window exits.
        if options.documents!="" {workspace.lock_wait(path,limit=30*time.Second)}
        taken:bool
        holder:string
        writer,taken,holder,_=workspace.lock_take(path,fmt.tprintf("editor pid %d",os.get_pid()))
        if !taken {
            fmt.eprintfln("mirai: cannot take the workspace lock in %s (%s)",root,holder)
            return EDITOR_FAILED
        }
    }
    defer workspace.lock_release(&writer)
    window:Editor_Window
    code:=EDITOR_OK
    for {
        next:^Live_Open
        change:bool
        code,next,change=run(&window,args,&options,frame)
        // run has released the worlds and unloaded all project libraries.
        if !live_checkout_chats(window.live,next) {
            base.text_set(window.failure[:],"Could not reopen the session's agent conversations")
        }
        live_dispose(window.live,next)
        if !change {break}
        window.live=next
        options.project=root if next==nil else next.root
        options.share,options.join,options.scene,options.documents=0,"","",""
        options.reopen={}
        options.view,options.select,options.gpu_lost,options.built="","","",false
    }
    api_destroy(window.api)
    platform.destroy(window.platform)
    delete(window.tabs)
    // The editor the launcher started writes to the same terminal.
    if window.starts {
        if state,error:=subprocess.wait(&window.started);error==nil {code=state.exit_code}
    }
    return code
}

@(private)
run :: proc(
    owner:^Editor_Window,args:[]string,options:^Options,frame:proc(s:^Session) -> bool,
) -> (code:int,next:^Live_Open,change:bool) {
    // An open failure of a checkout takes the window back to the local project.
    change=owner.live!=nil
    if change {base.text_set(owner.failure[:],"The live project could not be opened")}
    library:host.Project_Library
    if owner.live!=nil && owner.live.library.handle!=nil {
        // The guest built a different layout. Start fresh on that exact library.
        library,owner.live.library=owner.live.library,{}
    } else {
        path:=project.project_library(options.project,"editor",context.temp_allocator)
        error:host.Library_Error
        library,error=host.project_library_load(path)
        if error!=.None {
            fmt.eprintfln("mirai: %s",host.library_error_text(error,path))
            return EDITOR_USAGE,nil,change
        }
    }
    defer host.project_library_unload(&library)
    // Same-layout reloads replace this view in place. The load keeps its own lists.
    info:=library.info
    s,opened:=open(&info,args,options^,owner)
    if s==nil {return opened,nil,change}
    previous:=context.logger
    context.logger=console_logger(s.console,previous)
    gpu_failure_notify(s)
    if s.live!=nil {live_opened(s)}
    if owner.failure[0]!=0 {
        if s.live==nil {collab_of(s).failure=owner.failure}
        notify(s,base.text_get(owner.failure[:]))
    }
    owner.failure={}
    for !s.quit && !s.live_return {
        if s.live_next!=nil && live_replace(s,owner) {break}
        if !frame(s) {break}
    }
    context.logger=previous
    if s.projects.starts {owner.starts,owner.started=true,s.projects.started}
    change=!s.quit && (s.live_return || s.live_next!=nil)
    if change {
        if s.live_return {live_return_reason(s,owner)}
        else {next,s.live_next=s.live_next,nil}
        if options.frames>0 {options.frames-=int(s.frame)}
        options.headless,options.hidden=s.headless,s.hidden
        options.render_scale=s.render_scale
    }
    live_dispose(s.live_next)
    s.live_next=nil
    code=close(s,owner if change else nil)
    return
}
