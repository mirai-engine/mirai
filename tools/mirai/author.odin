package main

import "core:fmt"
import "core:os"
import "core:strings"
import "mirai:editor/api"
import "mirai:std/serial"
import "mirai:cook/build"
import "mirai:cook/workspace"
import "mirai:project"

UI_USAGE :: "ui describe [Kind|widget.ui] | paths <asset> <node> <binding> [prefix] | read <asset>... [--node N] [--summary] [--out <file>] | write|patch <asset> <[--file] path | JSON | -> [...] | check [<asset>...] [--project P]"+" | "+UI_AUDIT_USAGE
TEXTS_USAGE :: "texts list | missing | set <key> <language> <text> [...] | export <file.csv> | import <file.csv>... [--project P]"
SCENE_USAGE :: "scene read <scene|prefab>... [--root <path|id>] [--entity <path|id>] [--name <glob>] [--component <Name>] [--summary] [--out <file>] | write|patch <asset> <[--file] path | JSON | -> [...] [--revision R] [--dry-run (patch only)] | check [<asset>...] [--project P]"
RECORDS_USAGE :: "records create <table> [<document>] | read <table>... [--out <file>] | write|patch <table> <[--file] path | JSON | -> [...] | check [<table>...] [--project P]"

// The offline program refreshes scene layouts from source. Only checks and UI binding paths
// need reflection from the project library. An editor takes writes before
// any build checks, including when the game sources would fail to compile.

asset_search :: proc(root:string,args:[]string) -> int {
    rest:=make([dynamic]string,context.temp_allocator)
    append(&rest,"search")
    append(&rest,..args)
    return author_run(root,"asset","asset search <query> [--kind K] [--field F] [--offset N] [--project P]",rest[:])
}

cmd_ui :: proc(root:string,args:[]string) -> int {
    if len(args)>0 && args[0]=="audit" {return cmd_ui_audit(root,args[1:])}
    return author_run(root,"ui",UI_USAGE,args)
}
cmd_scene :: proc(root:string,args:[]string) -> int {return author_run(root,"scene",SCENE_USAGE,args)}
cmd_texts :: proc(root:string,args:[]string) -> int {return author_run(root,"texts",TEXTS_USAGE,args)}
cmd_records :: proc(root:string,args:[]string) -> int {return author_run(root,"records",RECORDS_USAGE,args)}

// What the author program takes besides the arguments of the command: the
// project and the engine it belongs to.
author_command :: proc(program,root,owner,kind:string,rest:[]string) -> [dynamic]string {
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,program,"--project",owner,"--engine",root)
    append(&command,kind)
    append(&command,..rest)
    return command
}

// Takes --project P out of args; ok false when it has no value.
author_project_take :: proc(args:[]string) -> (folder:string,rest:[]string,ok:bool) {
    list:=make([dynamic]string,context.temp_allocator)
    folder="."
    for at:=0;at<len(args);at+=1 {
        if args[at]!="--project" {append(&list,args[at]);continue}
        if at+1>=len(args) {return}
        folder=args[at+1]
        at+=1
    }
    return folder,list[:],true
}

// What keeps a command from reading the types of the game from the library of
// the editor of the project, with the command that builds it; "" when the
// library is the one its code gives now.
author_library_problem :: proc(state:build.Target_State,owner:string,dev:bool) -> string {
    fix:=fmt.tprintf(`mirai build editor "%s"%s`,owner,dev?"":" --release")
    switch state {
    case .Missing: return fmt.tprintf("the project was never built, and its documents are checked against the types of its game: %s builds its library",fix)
    case .Stale:   return fmt.tprintf("the code of the project changed since its library was built, and its documents are checked against the types of its game: %s builds it again",fix)
    case .Current:
    }
    return ""
}

// Builds the engine unless it is current, as mirai import does: what the build
// says goes to stderr. The exit code of a build that failed, 0 otherwise.
author_engine :: proc(root,kind:string,mode:Build_Mode) -> int {
    if c_libraries_current(root) && build.engine_current(root,mode) {return 0}
    lock:=build_lock(root,kind)
    defer workspace.lock_release(&lock)
    if !ensure_runtime_dependencies(root) {return 1}
    return engine_report(build.engine_build({engine_root=root,mode=mode}),root,os.stderr)
}

@(private)
author_run :: proc(root,kind,usage:string,args:[]string) -> int {
    mode,without_mode:=build_mode_take(args)
    folder,rest,named:=author_project_take(without_mode)
    if !named || len(rest)==0 {
        fmt.eprintfln("Usage: mirai %s",usage)
        return 2
    }
    expected,dry_run,clean,valid:=workspace.author_options_take(kind,rest)
    if !valid {fmt.eprintfln("Usage: mirai %s",usage);return 2}
    for at:=0;at<len(clean);at+=1 {
        if kind=="asset" && (clean[at]=="--kind" || clean[at]=="--field" || clean[at]=="--offset") ||
           clean[at]=="--out" && kind!="texts" ||
           clean[at]=="--node" && kind=="ui" ||
           kind=="scene" && clean[0]=="read" && (clean[at]=="--root" || clean[at]=="--entity" || clean[at]=="--name" || clean[at]=="--component") {
            if at+1>=len(clean) {fmt.eprintfln("Usage: mirai %s",usage);return 2}
            at+=1
            continue
        }
        if (kind=="scene" || kind=="ui") && clean[0]=="read" && clean[at]=="--summary" {continue}
        if clean[at]=="-" && workspace.author_stride(clean[0])==2 {continue}
        if !positional(clean[at]) {return argument_unknown(kind,clean[at])}
    }
    owner:=project_of(folder)
    if owner=="" && kind=="ui" && rest[0]=="describe" {owner=folder}
    if owner=="" {
        fmt.eprintfln("mirai %s: %s is not inside a project (no folder above has %s); pass --project <folder>",kind,folder,project.PROJECT_FILE)
        return 1
    }
    if workspace.author_writes(kind,rest[0]) || kind=="scene" && rest[0]=="read" {
        if file,open:=session_find(owner);open {return author_route(root,owner,kind,clean,file,expected,dry_run)}
    }
    mode=build.engine_mode_resolve(root,mode)
    if code:=author_engine(root,kind,mode);code!=0 {return code}
    if workspace.author_runtime(kind,rest[0]) {
        p,error:=project.open(owner,root,context.temp_allocator)
        if error.code!=.None {
            fmt.eprintfln("mirai %s: %s",kind,project.error_text(owner,error,context.temp_allocator))
            return 1
        }
        if problem:=author_library_problem(build.target_state(&p,.Editor,"",mode==.Dev,mode),owner,mode==.Dev);problem!="" {
            fmt.eprintfln("mirai %s %s: %s",kind,rest[0],problem)
            return 1
        }
    }
    here,_:=os.get_working_directory(context.temp_allocator)
    command:=author_command(build.engine_paths(root,mode,context.temp_allocator).author_program,root,owner,kind,rest)
    return run(here,command[:])
}

// The session identified by api.json is the only possible destination. A
// stale revision, busy editor or lost reply must never retry on disk.
@(private="file")
author_route :: proc(root,owner,kind:string,args:[]string,file:api.Port_File,expected:string,dry_run:bool) -> int {
    connection:=Connection{root=root,near=owner,port=file.port,timeout_ms=60000,agent=agent_environment(),client=client_environment()}
    if args[0]=="read" {return author_read(connection,owner,file,args[1:])}
    current,err,called:=rpc_call_waiting(connection,"author.revision","{}",1)
    if !called {return rpc_fail(err)}
    revision:api.Author_Revision
    if serial.text_decode(current,&revision,context.temp_allocator)!="" || !session_matches(owner,file,revision) {
        fmt.eprintfln("mirai %s: the editor no longer owns %s",kind,owner)
        return 1
    }
    verb:=args[0]
    stride:=workspace.author_stride(verb)
    if verb=="create" && (len(args)==2 || len(args)==3) {stride=len(args)-1}
    if stride==0 || len(args)<2 || (len(args)-1)%stride!=0 {
        fmt.eprintfln("mirai %s %s: incomplete arguments",kind,verb)
        return 2
    }
    request:=api.Author_Apply{dry_run=dry_run,expected=expected if expected!="" else revision.revision,kind=kind,verb=verb}
    request.edits=make([]api.Author_Edit,(len(args)-1)/stride,context.temp_allocator)
    assets:=project.folder_path(owner,.Assets,context.temp_allocator)
    stdin_used:=false
    for &edit,i in request.edits {
        item:=args[1+i*stride:][:stride]
        if verb=="set" {edit={item[0],item[1],item[2]};continue}
        if verb!="import" {
            local:bool
            if edit.asset,local=author_asset(assets,item[0]);!local {return 1}
        }
        if verb=="create" && stride==1 {continue}
        source:=item[stride-1]
        if verb=="import" || verb=="create" {
            data,err:=os.read_entire_file(source,context.temp_allocator)
            if err!=nil {fmt.eprintfln("mirai: cannot read %s",source);return 1}
            edit.text=string(data)
            continue
        }
        if source=="-" {
            if stdin_used {fmt.eprintln("mirai: stdin '-' can only be used once");return 2}
            stdin_used=true
        }
        data,read:=workspace.author_document_read(source)
        if !read {fmt.eprintfln("mirai: cannot read %s",source);return 1}
        edit.text=string(data)
    }
    params,encoded:=serial.text_encode(request,.Line,context.temp_allocator)
    if !encoded {fmt.eprintln("mirai: cannot encode the edits");return 1}
    result,failure,ok:=rpc_call_waiting(connection,"author.apply",string(params),2)
    if !ok {return rpc_fail(failure)}
    return rpc_print(result,false)
}

@(private="file")
author_asset :: proc(assets,named:string) -> (string,bool) {
    path:=project.path_absolute(named,context.temp_allocator)
    if len(path)>len(assets) && path[len(assets)]=='/' && project.path_same(path[:len(assets)],assets) {
        return path[len(assets)+1:],true
    }
    if os.is_file(named) && !strings.has_prefix(named,"assets/") {
        fmt.eprintln("mirai: an open editor only handles assets in its project")
        return "",false
    }
    return named,true
}

@(private="file")
author_read :: proc(connection:Connection,owner:string,file:api.Port_File,args:[]string) -> int {
    names:=make([dynamic]string,context.temp_allocator)
    out:string
    filter:api.Author_Read
    for at:=0;at<len(args);at+=1 {
        switch args[at] {
        case "--out":
            if at+1>=len(args) || out!="" {fmt.eprintln(SCENE_USAGE);return 2}
            at+=1;out=args[at]
        case "--root":
            if at+1>=len(args) || filter.root!="" {fmt.eprintln(SCENE_USAGE);return 2}
            at+=1;filter.root=args[at]
        case "--entity":
            if at+1>=len(args) || filter.entity!="" {fmt.eprintln(SCENE_USAGE);return 2}
            at+=1;filter.entity=args[at]
        case "--name":
            if at+1>=len(args) || filter.name!="" {fmt.eprintln(SCENE_USAGE);return 2}
            at+=1;filter.name=args[at]
        case "--component":
            if at+1>=len(args) || filter.component!="" {fmt.eprintln(SCENE_USAGE);return 2}
            at+=1;filter.component=args[at]
        case "--summary":
            filter.summary=true
        case:
            append(&names,args[at])
        }
    }
    if len(names)==0 || out!="" && len(names)!=1 {fmt.eprintln(SCENE_USAGE);return 2}
    assets:=project.folder_path(owner,.Assets,context.temp_allocator)
    for name in names {
        asset,local:=author_asset(assets,name)
        if !local {return 1}
        request:=filter
        request.asset=asset
        params,encoded:=serial.text_encode(request,.Line,context.temp_allocator)
        if !encoded {fmt.eprintln("mirai: cannot encode the scene path");return 1}
        result,err,called:=rpc_call_waiting(connection,"author.read",string(params),1)
        if !called {return rpc_fail(err)}
        reply:api.Author_Read_Result
        if serial.text_decode(result,&reply,context.temp_allocator)!="" || !session_matches(owner,file,reply.owner) {
            fmt.eprintfln("mirai scene: invalid reply from the editor for %s",owner)
            return 1
        }
        text:=string(reply.document)
        if out=="" {rpc_print(text,false);continue}
        if !workspace.author_text_put(out,text) {fmt.eprintfln("mirai scene: cannot write %s",out);return 1}
        fmt.printfln("%s: read to %s",name,out)
    }
    return 0
}
