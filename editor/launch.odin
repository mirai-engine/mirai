package editor

import "core:fmt"
import "core:os"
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
    window:Editor_Window
    code:=EDITOR_OK
    for {
        next:^Live_Open
        change:bool
        code,next,change=run(&window,args,&options,frame)
        // run has released the worlds and unloaded all project libraries.
        live_dispose(window.live)
        if !change {break}
        window.live=next
        options.project=root if next==nil else next.root
        options.share,options.join,options.scene,options.documents=0,"","",""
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
    path:=project.project_library(options.project,"editor",context.temp_allocator)
    library,error:=host.project_library_load(path)
    if error!=.None {
        fmt.eprintfln("mirai: %s",host.library_error_text(error,path))
        return EDITOR_USAGE,nil,change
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
    else if owner.failure[0]!=0 {
        collab_of(s).failure=owner.failure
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
        options.native_resolution=s.native_resolution
    }
    live_dispose(s.live_next)
    s.live_next=nil
    code=close(s,owner if change else nil)
    return
}
