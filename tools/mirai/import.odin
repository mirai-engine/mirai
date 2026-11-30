package main

import "core:fmt"
import "core:os"
import "core:slice"
import "mirai:cook/build"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"

// mirai import: the import runs in the import program of the engine
// (cook/import/sources.command), which the build of the engine makes next to
// the editor and the player: the importers and the prefab they write are
// engine code, and the tool builds without it. The engine is built first
// unless it is current, in the mode of build_mode_take,
// taking its turn only then; what that build says goes to stderr, so stdout holds the report
// of the import alone. The program loads the editor library of the project
// of what it imports (its importers and the types of its game): one built
// from other sources, of the engine or of the project, is built again first,
// without refreshing packages, checking the assets its code names (which the
// import may be making) or opening the editor.
// The program runs in the current folder with the other arguments, and its
// exit code is the command's.

cmd_import :: proc(root:string,args:[]string) -> int {
    mode,rest:=build_mode_take(args)
    mode=build.engine_mode_resolve(root,mode)
    store_root,_,_:=store_take(rest)
    for folder in import_libraries_stale(root,rest,mode) {
        fmt.eprintfln("mirai import: building the stale editor library of %s",folder)
        if code,_,_:=build_project(root,.Editor,{folder},mode,store_root=store_root,library_only=true);code!=0 {return code}
    }
    if !c_libraries_current(root) || !build.engine_current(root,mode) {
        lock:=build_lock(root,"import")
        defer workspace.lock_release(&lock)
        if !ensure_runtime_dependencies(root) {return 1}
        if code:=engine_report(build.engine_build({engine_root=root,mode=mode}),root,os.stderr);code!=0 {return code}
    }
    here,_:=os.get_working_directory(context.temp_allocator)
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,build.engine_paths(root,mode,context.temp_allocator).import_program)
    append(&command,..rest)
    return run(here,command[:])
}

// The projects the import loads editor libraries from, whose libraries a build
// in mode would compile.
import_libraries_stale :: proc(root:string,args:[]string,mode:Build_Mode) -> []string {
    explicit:string
    refresh,files:=make([dynamic]string,context.temp_allocator),make([dynamic]string,context.temp_allocator)
    for i:=0;i<len(args);i+=1 {
        switch args[i] {
        case "--project","--refresh":
            if i+1>=len(args) {return nil}
            if args[i]=="--project" {explicit=args[i+1]} else {append(&refresh,args[i+1])}
            i+=1
        case "--store","--from","--folder","--skeleton","--rdo-lambda","--alpha-coverage",
             "--lods","--parts","--front","--rig","--rig-crotch","--rig-neck","--sound":
            i+=1
        case:
            if positional(args[i]) {append(&files,args[i])}
        }
    }
    candidates:=refresh[:]
    if len(refresh)==0 {candidates=files[:]}
    if explicit!="" {candidates=[]string{explicit}}
    stale:=make([dynamic]string,context.temp_allocator)
    for path in candidates {
        native,path_error:=base.file_path(path)
        if path_error!=nil || !os.exists(native) {continue}
        folder:=project_of(path if os.is_dir(native) else os.dir(path),context.temp_allocator)
        if folder=="" || slice.contains(stale[:],folder) {continue}
        p,error:=project.open(folder,root,context.temp_allocator)
        if error.code!=.None {continue}
        if build.target_state(&p,.Editor,"",mode==.Dev,mode)!=.Current {append(&stale,folder)}
    }
    return stale[:]
}
