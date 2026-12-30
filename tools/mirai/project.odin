package main

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:cook/build"
import "mirai:cook/install"
import kai_assets "mirai:cook/kai"
import "mirai:cook/migrate"
import shader_gen "mirai:cook/shaders"
import "mirai:cook/workspace"
import vcs "mirai:kai"
import "mirai:online"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:std/subprocess"
import "mirai:store"

NEW_USAGE :: "new <folder> [--name N] [--template T] [--store S] [--no-kai] | new --list"
BUILD_USAGE :: "build tools|hub [--target linux_arm64] [--debug]"
BUILD_ENGINE_USAGE :: "build engine [--release] [--force]"
BUILD_PROJECT_USAGE :: "build <editor|game|server> [project] [--target all|TARGET[,TARGET]] [--release] [--no-cook] [--out folder] [--store folder] [--verbose]"+"\n    "+GAME_TARGET_USAGE
GENERATE_USAGE :: "generate [project]"
MIGRATE_USAGE :: "migrate <project>"
EDIT_USAGE :: "edit [project] [--release] [--store folder] [editor arguments]"
PLAY_USAGE :: "play [project] [--release] [player arguments]"

// How optimized the engine and a project are built. Dev, what every command
// builds unless --release is asked for: both at -o:minimal, for checking a
// change. Release: the engine at -o:speed and the project at the optimization
// of its manifest, for playing, measuring and shipping.
// Each mode has binaries of its own.
Build_Mode :: build.Engine_Mode

// Takes --release out of args: the mode of every command that builds or picks
// engine binaries, dev unless it is there.
build_mode_take :: proc(args:[]string) -> (mode:Build_Mode,rest:[]string) {
    if !slice.contains(args,"--release") {return .Dev,args}
    list:=make([dynamic]string)
    for arg in args {
        if arg=="--release" {mode=.Release} else {append(&list,arg)}
    }
    return mode,list[:]
}

// store_take of args in place, saying what is wrong as command.
store_root_take :: proc(args:^[]string,command:string) -> (store_root:string,ok:bool) {
    store_root,args^,ok=store_take(args^)
    if !ok {fmt.eprintfln("mirai %s: --store needs the folder of a store",command)}
    return
}

cmd_new :: proc(root:string,args:[]string) -> int {
    folder,name,template:="","",build.TEMPLATE_DEFAULT
    kai:=true
    store_root,list,store_ok:=store_take(args)
    if !store_ok {fmt.eprintln("mirai new: --store needs the folder of a store");return 2}
    args:=list
    for i:=0;i<len(args);i+=1 {
        if args[i]=="--list" {
            for found in build.templates_list(root) {fmt.printfln("  %-12s %s",found.name,found.summary)}
            return 0
        }
        if args[i]=="--no-kai" {
            kai=false
            continue
        }
        if value,matched,ok:=option_value(args,&i,"--name");matched {
            if !ok || value=="" {fmt.eprintln("mirai new: --name needs a name");return 2}
            name=value
        } else if value,matched,ok=option_value(args,&i,"--template");matched {
            if !ok || value=="" {fmt.eprintln("mirai new: --template needs a name; mirai new --list shows them");return 2}
            template=value
        } else if !positional(args[i]) {
            return argument_unknown("new",args[i])
        } else if folder=="" {
            folder=args[i]
        } else {
            return argument_unknown("new",args[i])
        }
    }
    if folder=="" {fmt.eprintfln("Usage: mirai %s",NEW_USAGE);return 2}
    if above:=kai_assets.workspace_over(project.path_absolute(folder));kai && above!="" {
        fmt.eprintfln("mirai new: %s is inside the workspace at %s: choose a folder outside it, or make the project a folder of that workspace with --no-kai",folder,above)
        return 2
    }
    switch build.project_create(build.template_folder(root,template),folder,name) {
    case .None:
    case .Template_Missing: fmt.eprintfln("mirai new: there is no template %q in %s; mirai new --list shows them",template,build.template_folder(root,template));return 1
    case .Folder_Not_Empty: fmt.eprintfln("mirai new: %s already exists and is not an empty folder",folder);return 1
    case .Copy_Failed:      fmt.eprintfln("mirai new: could not write to %s",folder);return 1
    case .Manifest_Failed:  fmt.eprintfln("mirai new: the name does not fit in %s (up to %d bytes)",project.PROJECT_FILE,len(project.Name)-1);return 1
    }
    absolute:=project.path_absolute(folder)
    fmt.printfln("Project created in %s.",absolute)
    if !kai {return 0}
    // Its files are the first commit of a Kai workspace of its own.
    s,store_error:=store.open(store_root!=""?store_root:store.default_root(context.temp_allocator))
    if store_error!=.None {fmt.eprintfln("mirai new: the store does not open (%v): mirai kai init --project %s --store <folder> makes the workspace",store_error,folder);return 1}
    defer store.close(&s)
    p:=new(kai_assets.Project,context.temp_allocator)
    if e:=kai_assets.project_create(p,absolute,&s);e!=.None {
        fmt.eprintfln("mirai new: the Kai workspace of %s was not made: %s",absolute,kai_assets.error_said(e))
        return 1
    }
    kai_assets.project_close(p)
    return 0
}

// mirai build editor [project]: the library of the project the editor loads, in .mirai.
// mirai build game [project] [--out folder]: the game to ship, with its
// assets cooked: what was left out, what the folder weighs, and every asset
// of it checked as mirai asset verify does. mirai build server: its dedicated
// server, the same executable (run with --dedicated) without what is only
// shown or heard, in .mirai/server unless --out says another folder.
cmd_build_project :: proc(root:string,args:[]string) -> int {
    mode,rest:=build_mode_take(args[1:])
    store_root,ok:=store_root_take(&rest,"build")
    if !ok {return 2}
    target:=build.Target.Editor if args[0]=="editor" else .Game
    code,_,shaders_failed:=build_project(root,target,rest,mode,server=args[0]=="server",store_root=store_root)
    if code==0 && target==.Editor {
        for kind in ([2]string{"scene","ui"}) {documents_stale_report(root,len(rest)>0?rest[0]:".",mode,kind)}
    }
    return code!=0?code:shaders_failed?1:0
}

// One line per kind after the editor builds when its interfaces, scenes or recipes
// of the engine and its plugins store what its game no longer reads (a
// component it lost, a field under no name), with the command that names
// them. Each check runs only when what it reads changed since the
// last one (the sizes and times of its assets, recipes and its
// program, and of the record of the last compile of the editor library, and
// how many problems it found), and checks again only the scenes whose key
// moved. The types it reads change only with that compile: a change inside
// procedures links the library again and leaves them. Nothing is changed: a
// scene is fixed by writing it.
@(private="file")
documents_stale_report :: proc(root,folder:string,mode:Build_Mode,kind:string) {
    p,error:=project.open(folder,root,context.temp_allocator)
    if error.code!=.None {return}
    program:=project_engine_paths(root,folder,build.engine_mode_resolve(root,mode)).author_program
    read:=make([dynamic]string,context.temp_allocator)
    append(&read,project.folder_path(p.root,.Assets),build.target_link_file(p.root,.Editor,context.temp_allocator),program)
    if kind=="scene" {append(&read,..project.recipe_folders(&p,context.temp_allocator))}
    key:=u64(0)
    for path in read {
        key=base.hash_combine(key,base.name_hash(path))
        if info,stat_error:=os.stat(path,context.temp_allocator);stat_error==nil {key=files_stat_key(key,info,fmt.tprintf(".%s",kind) if path==read[0] else "")}
    }
    stamp:=project.path(project.folder_path(p.root,.Generated,context.temp_allocator),"build",fmt.tprintf("%ss.stamp",kind),allocator=context.temp_allocator)
    problems:=-1
    if data,stamp_error:=serial.file_read(stamp,context.temp_allocator);stamp_error==.None {
        r:=serial.reader_init(data)
        if serial.read_u64(&r)==key {problems=int(serial.read_varint(&r))}
        if r.failed {problems=-1}
    }
    if problems<0 {
        command:=author_command(program,root,p.root,kind,{"check"})
        state,_,errors,run_error:=subprocess.exec({command=command[:]},context.temp_allocator)
        if run_error!=nil || state.exit_code>1 {return}
        problems=int(state.exit_code!=0)
        if at:=strings.last_index(string(errors),"check: ");at>=0 {
            said:=string(errors[at+len("check: "):])
            if space:=strings.index_byte(said,' ');space>0 {problems,_=strconv.parse_int(said[:space])}
        }
        w:serial.Writer
        serial.writer_init(&w,allocator=context.temp_allocator)
        serial.write_u64(&w,key)
        serial.write_varint(&w,u64(problems))
        _=serial.file_write_atomic(stamp,serial.writer_bytes(&w))
    }
    if problems>0 && kind=="ui" {
        fmt.printfln("%s: invalid interfaces (%d problems): mirai ui check --project \"%s\" names them",p.root,problems,p.root)
        return
    }
    if problems>0 {fmt.printfln("%s: the scenes store data the game no longer reads (%d problems): mirai scene check --project \"%s\" names them",p.root,problems,p.root)}
}

// key with the size and time of a file, or with the paths, sizes and times of
// the files under a folder whose names end in suffix.
@(private="file")
files_stat_key :: proc(key:u64,info:os.File_Info,suffix:string) -> u64 {
    if info.type!=.Directory {return base.hash_combine(base.hash_combine(key,u64(info.size)),u64(time.time_to_unix_nano(info.modification_time)))}
    entries,_:=os.read_all_directory_by_path(info.fullpath,context.temp_allocator)
    slice.sort_by(entries,proc(a,b:os.File_Info) -> bool {return a.name<b.name})
    key:=key
    for entry in entries {
        if base.name_hidden(entry.name) || entry.type!=.Directory && !strings.has_suffix(entry.name,suffix) {continue}
        key=files_stat_key(base.hash_combine(key,base.name_hash(entry.name)),entry,suffix)
    }
    return key
}

// mirai build engine [--release] [--force]: the binaries of the engine,
// unless the ones there were built from the same sources in the same mode.
cmd_build_engine :: proc(root:string,args:[]string) -> int {
    mode,rest:=build_mode_take(args)
    force:=false
    for arg in rest {
        if arg!="--force" {return argument_unknown("build engine",arg)}
        force=true
    }
    mode=build.engine_mode_resolve(root,mode)
    // What has nothing to compile takes no turn.
    if !force && c_libraries_current(root) && build.engine_current(root,mode) {return engine_report({status=.Up_To_Date,mode=mode,folder=build.engine_paths(root,mode,context.temp_allocator).folder},root)}
    engine_release("",build.engine_paths(root,mode,context.temp_allocator).folder,"build engine")
    lock:=build_lock(root,"build engine")
    defer workspace.lock_release(&lock)
    // ui and audio link FreeType and stb_vorbis, the importer ufbx and the editor SQLite.
    if !ensure_runtime_dependencies(root) {return 1}
    return engine_report(build.engine_build({engine_root=root,mode=mode,force=force}),root)
}

// Says how the build of the engine went, in out; 0 when its binaries are there.
engine_report :: proc(result:build.Engine_Result,root:string,out:=os.stdout) -> int {
    if !engine_shaders_report(result.shaders,out) {return 1}
    mode:="dev" if result.mode==.Dev else "release"
    switch result.status {
    case .Up_To_Date: fmt.fprintfln(out,"%s unchanged (%s).",result.folder,mode);return 0
    case .Built:
        fmt.fprintfln(out,"%s ready (%s, %.1f s): %d libraries compiled%s%s%s, %d copied from the shared cache%s.",result.folder,mode,result.seconds,len(result.compiled),len(result.compiled)>0?" (":"",strings.join(result.compiled,", ",context.temp_allocator),len(result.compiled)>0?")":"",result.restored,result.programs?", the programs compiled":"")
        if text:=build.compile_summary_text(result.compiles,context.temp_allocator);text!="" {fmt.fprintfln(out,"Compilers of the engine: %s.",text)}
        return 0
    case .Running,.Failed:
    }
    for diagnostic in result.diagnostics {
        fmt.eprintfln("%s(%d:%d) %v: %s",diagnostic.file,diagnostic.line,diagnostic.column,diagnostic.severity,diagnostic.message)
    }
    if result.text!="" {fmt.eprintln(result.text)}
    if result.failure==.Out_Of_Memory {fmt.eprintln(out_of_memory_text("mirai build engine"))}
    fmt.eprintfln("mirai build engine: %s failed (%v).",result.step,result.failure)
    return 1
}

cmd_migrate :: proc(root:string,args:[]string) -> int {
    if code:=positionals_only("migrate",args);code!=0 {return code}
    if len(args)!=1 {fmt.eprintfln("Usage: mirai %s",MIGRATE_USAGE);return 2}
    p,error:=project.open(args[0],root)
    if error.code!=.None {
        fmt.eprintfln("mirai migrate: %s",project_error_text(args[0],error))
        return 1
    }
    defer project.close(&p)
    rewritten,problem:=migrate.run(&p)
    if problem!="" {fmt.eprintfln("mirai migrate: %s",problem);return 1}
    fmt.printfln("%d assets migrated.",rewritten)
    return 0
}

// mirai generate [project]: writes the generated packages and says what the
// attributes and the asset references of the project have wrong.
cmd_generate :: proc(root:string,args:[]string) -> int {
    if code:=positionals_only("generate",args);code!=0 {return code}
    if len(args)>1 {return argument_unknown("generate",args[1])}
    folder:=len(args)>0?args[0]:"."
    p,error:=project.open(folder,root)
    if error.code!=.None {
        fmt.eprintfln("mirai generate: %s",project_error_text(folder,error))
        return 1
    }
    defer project.close(&p)
    out,written:=build.world_write_files(&p)
    build.rollback_report(&out)
    if written {
        out.errors=build.asset_refs_check(project.asset_folders(&p,context.temp_allocator),out.asset_refs,context.temp_allocator)
        written=len(out.errors)==0
    }
    for e in out.errors {fmt.eprintln(e)}
    if !written {
        if len(out.errors)==0 {fmt.eprintfln("mirai generate: could not write to %s",build.generated_root(p.root))}
        return 1
    }
    fmt.printfln("%s ready.",build.generated_root(p.root))
    return 0
}

// mirai edit [project] [--release] [arguments]: builds the library of
// the project and opens it in the editor. Without a project, in a folder that is none, it opens
// the last project an editor opened when the launcher was told so, and the
// launcher otherwise: the editor of the empty template with --launcher.
cmd_edit :: proc(root:string,args:[]string) -> int {
    mode,args:=build_mode_take(args)
    store_root,ok:=store_root_take(&args,"edit")
    if !ok {return 2}
    named:=len(args)>0 && !strings.has_prefix(args[0],"-")
    folder:=named?args[0]:"."
    rest:=named?args[1:]:args
    launcher:=false
    if !named && !os.is_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        folder,launcher=edit_unnamed(root)
    }
    headless:=slice.contains(rest,"--headless")
    // A window opens once the shaders it runs are published; the others are waited for after it.
    launched:^build.Shaders_Job
    defer shaders_launched_finish(launched)
    // The launcher draws its screen alone with the shaders of the engine: those of its project are not generated.
    code,_,_:=build_project(root,.Editor,{folder},mode,shaders=!launcher,launch=nil if headless else &launched)
    if code!=0 {return code}
    if headless {layers_isolate(root)}
    absolute:=project.path_absolute(folder)
    // A person at a terminal opening a window takes the GPU without waiting.
    turn:workspace.Lock
    charge:i64
    if !slice.contains(rest,"--no-gpu") {
        turned:bool
        if turn,charge,turned=gpu_turn(root,absolute,fmt.tprintf("edit %s",absolute),person=!headless && person_at_terminal());!turned {return 1}
    }
    defer workspace.lock_release(&turn)
    command:=make([dynamic]string)
    append(&command,project_engine_paths(root,folder,mode).editor_program,"--project",absolute)
    if store_root!="" {append(&command,"--store",store_root)}
    if launcher {append(&command,"--launcher")}
    append(&command,..rest)
    append(&command,..gpu_turn_args(&turn))
    process,error:=subprocess.start({working_dir=root,command=command[:],stdin=os.stdin,stdout=os.stdout,stderr=os.stderr},inherit=gpu_turn_inherit(&turn))
    if error!=nil {fmt.eprintfln("mirai: could not run %s: %v",command[0],error);return 127}
    gpu_turn_hand_over(&turn,process,fmt.tprintf("the editor of %s (mirai edit)",absolute),charge)
    state,wait_error:=subprocess.wait(&process)
    if wait_error!=nil {fmt.eprintfln("mirai: %s: %v",command[0],wait_error);return 127}
    return state.exit_code
}

// What mirai edit opens without a project: the last one opened, when the
// launcher keeps it so and it is still there, or the launcher.
@(private="file")
edit_unnamed :: proc(root:string) -> (folder:string,launcher:bool) {
    recent:project.Recent_Projects
    if project.recent_read(root,&recent).code==.None && recent.open_last && project.recent_count(&recent)>0 {
        last:=strings.clone(base.text_get(recent.projects[0].path[:]),context.temp_allocator)
        if os.is_file(project.path(last,project.PROJECT_FILE,allocator=context.temp_allocator)) {return last,false}
    }
    return build.template_folder(root,allocator=context.temp_allocator),true
}

// mirai play [project] [--release] [arguments] (mirai play test: play_test.odin; audit: play.odin): builds the library of
// the project and plays its game from the project, without cooking.
cmd_play :: proc(root:string,args:[]string) -> int {
    if len(args)>0 && args[0]=="test" {return cmd_play_test(root,args[1:])}
    if len(args)>0 && args[0]=="audit" {return cmd_play_audit(root,args[1:])}
    mode,args:=build_mode_take(args)
    folder:=len(args)>0 && !strings.has_prefix(args[0],"-")?args[0]:"."
    rest:=len(args)>0 && folder==args[0]?args[1:]:args
    headless:=play_runs_headless(rest)
    // A window opens once the shaders it runs are published; what runs alone waits for all of them.
    launched:^build.Shaders_Job
    defer shaders_launched_finish(launched)
    code,_,_:=build_project(root,.Editor,{folder},mode,launch=nil if headless else &launched)
    if code!=0 {return code}
    if headless {layers_isolate(root)}
    absolute:=project.path_absolute(folder)
    // The player lives as long as this command, which holds its turn.
    turn:workspace.Lock
    if !slice.contains(rest,"--no-gpu") {
        turned:bool
        if turn,_,turned=gpu_turn(root,absolute,fmt.tprintf("play %s",absolute),person=!headless && person_at_terminal());!turned {return 1}
    }
    defer workspace.lock_release(&turn)
    command:=make([dynamic]string)
    append(&command,project_engine_paths(root,folder,mode).player_program,"--project",absolute)
    append(&command,..play_arguments(rest))
    return run(root,command[:])
}

// Whether the player runs these arguments without a window: asked for, or
// implied by what automates it (the player does the same with its options).
@(private)
play_runs_headless :: proc(args:[]string) -> bool {
    if slice.contains(args,"--show-window") {return false}
    return slice.contains(args,"--headless") || slice.contains(args,"--frames") || slice.contains(args,"--input") || slice.contains(args,"--capture")
}

// The arguments of the player with --capture and --input made absolute: they
// are paths of whoever runs the command, and the player runs in the engine.
play_arguments :: proc(args:[]string) -> []string {
    out:=slice.clone(args)
    for i:=0;i+1<len(out);i+=1 {
        if (out[i]=="--capture" || out[i]=="--input") && out[i+1]!="" {
            out[i+1]=project.path_absolute(out[i+1])
            i+=1
        }
    }
    return out
}

// Builds a target of a project. shaders_failed: the generation of its shaders
// failed and the library was built with the ones it had.
// launch: a run starts with the generation of the shaders of the project
// once the stages it runs are published (build.shaders_start); the job of the
// stages that go on compiling is left there, for shaders_launched_finish.
build_project :: proc(root:string,target:build.Target,args:[]string,mode:Build_Mode,server:=false,store_root:="",library_only:=false,shaders:=true,launch:^^build.Shaders_Job=nil,progress:=os.stdout) -> (code:int,output:string,shaders_failed:bool) {
    log:=os.stderr if library_only else progress
    folder,out:=".",""
    selection:=""
    named,verbose,no_cook:=false,false,false
    for i:=0;i<len(args);i+=1 {
        if value,matched,ok:=option_value(args,&i,"--out");matched {
            if !ok || value=="" || target!=.Game {fmt.eprintfln("Usage: mirai %s",BUILD_PROJECT_USAGE);return 2,"",false}
            out=value
        } else if value,matched,ok:=option_value(args,&i,"--target");matched {
            if !ok || value=="" || selection!="" || target!=.Game || server || game_targets(value)=={} {
                fmt.eprintfln("Usage: mirai %s",BUILD_PROJECT_USAGE)
                return 2,"",false
            }
            selection=value
        } else if args[i]=="--no-cook" && target==.Game && !server && !no_cook {
            no_cook=true
        } else if args[i]=="--verbose" {
            if target!=.Game {fmt.eprintfln("Usage: mirai %s",BUILD_PROJECT_USAGE);return 2,"",false}
            verbose=true
        } else if !positional(args[i]) || named {
            return argument_unknown("build",args[i]),"",false
        } else {
            folder,named=args[i],true
        }
    }
    // The plugins from git at the commits the project names: a fresh clone has none.
    if install.sync_needed(folder) {
        changed,message:=install.sync(folder,context.temp_allocator)
        if message!="" {fmt.eprintfln("mirai build: %s",message)}
        if changed>0 {
            fmt.fprintfln(log,"%d plugins from Git moved to their commit.",changed)
        }
    }
    p,error:=project.open(folder,root)
    if error.code!=.None {
        fmt.eprintfln("mirai build: %s",project_error_text(folder,error))
        return 1,"",false
    }
    defer project.close(&p)
    // The binaries of the engine the libraries are built against.
    engine:=build.engine_mode_resolve(root,mode)
    paths:=build.project_engine(&p,engine,context.temp_allocator)
    // A game is built against the sources of the engine.
    engine_current:=target==.Game || build.engine_current(root,engine,paths.defines)
    shaders:=shaders && !library_only
    // Fresh before the library is looked at: a Slang interface that changed changes its Odin.
    written,problem:=build.shader_bindings_write(&p,context.temp_allocator)
    for file in written {fmt.fprintfln(log,"%s written: the Odin bindings of the shaders.",file)}
    // What the check of the library parses, the build reads on.
    parsed_arena:virtual.Arena
    if virtual.arena_init_growing(&parsed_arena)!=nil {
        fmt.eprintln(out_of_memory_text("mirai build"))
        return 1,"",false
    }
    defer virtual.arena_destroy(&parsed_arena)
    parsed:=build.parsed_make(virtual.arena_allocator(&parsed_arena))
    if target==.Editor && engine_current && library_current(root,&p,target,engine,mode==.Dev,&parsed,shaders,library_only) {
        if problem!="" {fmt.eprintfln("mirai build: %s",problem)}
        _=engine_report({status=.Up_To_Date,mode=engine,folder=paths.folder},root,log)
        if shaders && os.is_file(project.path(project.shader_generation(p.root,context.temp_allocator),project.SHADERS_MANIFEST,allocator=context.temp_allocator)) {
            fmt.fprintfln(log,"%s unchanged.",project.shader_generation(p.root,context.temp_allocator))
        }
        output=build.target_output(&p,target,"",context.allocator)
        fmt.fprintfln(log,"%s unchanged.",output)
        if !library_only {session_take(p.root,paths,log)}
        return 0,output,false
    }
    if !engine_current {engine_release(p.root,paths.folder,"build")}
    if target==.Game && out=="" {out=game_output(&p,selection,server,no_cook)}
    code,output,shaders_failed=build_project_run(root,&p,target,out,mode,paths,engine_current,
        server,store_root,library_only,shaders,verbose,launch,&parsed,game_targets(selection),selection!="",log,no_cook)
    if code==0 && target==.Editor && !library_only {session_take(p.root,paths,log)}
    return
}

// The folder a game, or its dedicated server, is built into without --out.
game_output :: proc(p:^project.Project,selection:string,server,no_cook:bool) -> string {
    switch {
    case selection=="all" || strings.contains(selection,","): return join(p.root,".mirai","ship")
    case selection!="": return join(p.root,".mirai","ship",selection)
    case no_cook:       return join(p.root,".mirai","link")
    }
    return os.dir(build.target_output(p,.Game,"",context.temp_allocator,server))
}

// What build_project does once it has to compile, in its turn.
@(private="file")
build_project_run :: proc(root:string,p:^project.Project,target:build.Target,out:string,mode:Build_Mode,engine:build.Engine_Paths,engine_current,server:bool,store_root:string,library_only,shaders,verbose:bool,launch:^^build.Shaders_Job,parsed:^build.Parsed,targets:Game_Targets,portable:bool,log:^os.File,no_cook:bool) -> (code:int,output:string,shaders_failed:bool) {
    // The libraries of a project are built against the binaries of the engine,
    // made first in a turn that holds the engine; the game, against its sources.
    if target!=.Game {
        // build_project found already whether the engine stands.
        if !(engine_current && c_libraries_current(root)) && !project_engine_ready(root,p,engine.mode,fmt.tprintf("build %v %s",target,p.root)) {return 1,"",false}
        if engine_current {_=engine_report({status=.Up_To_Date,mode=engine.mode,folder=engine.folder},root,log)}
    }
    lock:=project_lock(root,fmt.tprintf("build %v %s",target,p.root),p.root)
    defer workspace.lock_release(&lock)
    engine_writes:workspace.Lock
    defer workspace.lock_release(&engine_writes)
    backends:=shader_gen.Backends{shader_gen.HOST_BACKEND}
    crosses:[online.Release_Target]build.Cross_Game
    if target==.Game {
        // What another platform lacks, or a folder that takes nothing, is known before the first is built.
        probe:=project.path(out,".mirai-write",allocator=context.temp_allocator)
        if !os.is_dir(out) && os.make_directory_all(out)!=nil || os.write_entire_file(probe,"")!=nil {
            fmt.eprintfln("mirai build: cannot write in %s",out)
            return 1,"",false
        }
        os.remove(probe)
        if portable {
            for platform in targets {
                ready:bool
                crosses[platform],ready=cross_prepare(root,platform)
                if !ready {return 1,"",false}
            }
        }
        if !project.path_same(root,p.root) {engine_writes=build_lock(root,"prepare game build")}
        // ui and audio link FreeType and stb_vorbis, the importer ufbx.
        if !ensure_runtime_dependencies(root) {return 1,"",false}
        if .Windows_X86_64 in targets || .Linux_X86_64 in targets {backends+={.Vulkan}}
        if .Darwin_Arm64 in targets {backends+={.Metal}}
        if !engine_current {
            if code:=engine_report(build.engine_build({engine_root=root,mode=engine.mode,defines=engine.defines}),root,log);code!=0 {return code,"",false}
        } else if !engine_shaders(root,turn_held=true,backends=backends,ship=mode==.Release) {
            return 1,"",false
        }
    }
    rebuilt:bool
    // The shaders of the project read neither its library nor those of its
    // plugins: they generate while those compile.
    shaders_wanted:=target==.Editor && shaders
    generation:^build.Shaders_Job
    built:=false
    defer if generation!=nil {
        if !built {build.shaders_cancel(generation)}
        build.shaders_destroy(generation)
    }
    inputs:=""
    snapshot:vcs.Snapshot_Index
    if target==.Game && !server && !no_cook {
        snapshot=game_snapshot(p.root,store_root)
        unversioned:bool
        inputs=build.release_sources(p.root,root,snapshot=snapshot,unversioned=&unversioned)
        if unversioned {
            fmt.eprintln("No engine source revision. Building locally without a publish receipt.")
        } else if inputs=="" {
            fmt.eprintln("Cannot read project inputs or verify the engine revision.")
            return 1,"",false
        }
    }
    cooked:=""
    for platform in targets {
        folder:=game_folder(out,targets,platform)
        job:=build.job_start({project=p,target=target,output=folder,server=server,dev=mode==.Dev,
            cross=crosses[platform],cooked_assets=cooked,game_backends=backends,
            engine=engine.mode,store_root=store_root,asset_skip=library_only || no_cook,no_cook=no_cook,team_cache=kai_assets.team_cache_open,parsed=parsed})
        if targets=={build.release_target()} {workspace.lock_release(&engine_writes)}
        defer build.job_destroy(job)
        if shaders_wanted && job.result.status!=.Failed {generation=build.shaders_start(p,launch=launch!=nil)}
        build.job_wait(job)
        result:=&job.result
        for file in result.bindings {fmt.fprintfln(log,"%s written: the Odin bindings of the shaders.",file)}
        if result.bindings_problem!="" {fmt.eprintfln("mirai build: %s",result.bindings_problem)}
        for diagnostic in result.diagnostics {
            fmt.eprintfln("%s(%d:%d) %s: %s",diagnostic.file,diagnostic.line,diagnostic.column,diagnostic.severity==.Error?"Error":"Warning",diagnostic.message)
        }
        if compiled:=result.plugins_built-result.plugins_restored-result.plugins_relinked;compiled>0 {fmt.fprintfln(log,"%s: %d plugin libraries built.",build.plugins_libraries_folder(p.root),compiled)}
        if result.plugins_relinked>0 {fmt.fprintfln(log,"%s: %d plugin libraries linked again.",build.plugins_libraries_folder(p.root),result.plugins_relinked)}
        if result.plugins_restored>0 {fmt.fprintfln(log,"%s: %d plugin libraries copied from the shared cache.",build.plugins_libraries_folder(p.root),result.plugins_restored)}
        if text:=build.compile_summary_text(result.compiles,context.temp_allocator);text!="" {fmt.fprintfln(log,"Compilers of the project: %s.",text)}
        switch result.status {
        case .Running:
        case .Built:      fmt.fprintfln(log,"%s ready (%.1f s%s).",result.output,result.seconds,", linked again" if result.relinked else ", copied from the shared cache" if result.restored else "")
        case .Up_To_Date: fmt.fprintfln(log,"%s unchanged.",result.output)
        case .Failed:
            if result.failure==.Shaders {shaders_failed=true}
            if result.text!="" {fmt.eprintln(result.text)}
            switch result.failure {
            case .None,.Compile,.Shaders,.Tests:
            case .Out_Of_Memory:    fmt.eprintln(out_of_memory_text("mirai build"))
            case .Engine_Defines:
            case .Engine_Missing:   fmt.eprintln("mirai build: the engine root is unknown")
            case .Engine_Incomplete: fmt.eprintln("mirai build: the installed engine lacks some of its binaries: unpack its package again")
            case .Generate:         fmt.eprintln("mirai build: the attributes of the project packages do not generate a world")
            case .Asset_Paths:      fmt.eprintln("mirai build: the code names assets the project does not have: create or import them, or fix the paths")
            case .Compiler_Missing: fmt.eprintln("mirai build: cannot find the Odin compiler (MIRAI_ODIN, .deps/odin/dist or PATH); mirai doctor says where it looks")
            case .Compiler_Failed:  fmt.eprintln("mirai build: could not run the Odin compiler")
            case .Write_Failed:     fmt.eprintfln("mirai build: could not write to %s",project.folder_path(p.root,.Generated))
            case .Output_Locked:    fmt.eprintfln("mirai build: %s is in use and could not be replaced",result.output)
            case .Output_Invalid:   fmt.eprintln("mirai build: --out cannot be the project folder")
            case .Copy_Failed:      fmt.eprintfln("mirai build: could not copy the files that go with %s",result.output)
            case .Settings_Invalid: fmt.eprintln("mirai build: could not merge the settings of the engine and the project; fix or delete the file named above")
            case .Cook_Failed:      fmt.eprintfln("mirai build: could not cook the assets: %v %s",result.cook.error,result.cook.detail)
            case .Cancelled:        fmt.eprintln("mirai build: cancelled")
            case .Engine_Time_Code:
                fmt.eprintln("mirai build: the game imports engine-time packages, which are not shipped:")
                for folder in result.engine_time {fmt.eprintfln("  %s",folder)}
            }
            if result.failure==.Compile {fmt.eprintfln("mirai build: could not build %s",result.output)}
            return 1,"",shaders_failed
        }
        if target==.Game && !no_cook && !shipped_report(job,verbose) {return 1,"",shaders_failed}
        if target==.Game && !server && !no_cook && !build.game_receipt_write(os.dir(result.output),inputs,platform,mode==.Release) {
            fmt.eprintfln("Cannot record the shipped inputs of %s",result.output)
            return 1,"",false
        }
        if job.cook.assets!="" {cooked=strings.clone(job.cook.output,context.temp_allocator)}
        if output!="" {delete(output)}
        output=strings.clone(result.output)
        rebuilt=result.status==.Built
    }
    if inputs!="" && inputs!=build.release_sources(p.root,root,snapshot=snapshot) {
        fmt.eprintln("Project changed during build. Rebuild before publishing.")
        return 1,"",false
    }
    built=true
    if library_only {return 0,output,false}
    if generation!=nil {
        if launch!=nil && shaders_await(generation,log,published=true) {
            fmt.fprintfln(log,"%s: the stages in use published (%.1f s); the others go on compiling.",generation.result.output,time.duration_seconds(time.tick_since(generation.tick)))
            launch^=generation
            generation=nil
        } else {
            shaders_failed=shaders_report(generation,log)
        }
    }
    if target==.Editor && rebuilt && !editor_methods_register(root,p.root,engine) {return 1,"",shaders_failed}
    return 0,output,shaders_failed
}

// Waits for a generation of the shaders of a project, saying it compiles
// when it takes a while. published: until it is over or has published the
// stages in use (build.shaders_published), which it says.
@(private="file")
shaders_await :: proc(generation:^build.Shaders_Job,log:^os.File,published:=false) -> (early:bool) {
    started:=time.tick_now()
    noticed:=false
    for !build.shaders_poll(generation) {
        if published && build.shaders_published(generation) {return true}
        if !noticed && time.tick_since(started)>=2*time.Second {
            fmt.fprintfln(log,"%s: compiling shaders...",generation.result.output)
            noticed=true
        }
        time.sleep(100*time.Millisecond)
    }
    return false
}

// Says how a generation that is over ended; true when it failed.
@(private="file")
shaders_report :: proc(generation:^build.Shaders_Job,log:=os.stdout) -> (failed:bool) {
    switch generation.result.status {
    case .Running,.None,.Cancelled:
    case .Up_To_Date: fmt.fprintfln(log,"%s unchanged.",generation.result.output)
    case .Built:      fmt.fprintfln(log,"%s ready (%.1f s): %d material programs, %d stages compiled and %d reused.",generation.result.output,generation.result.seconds,generation.result.programs,generation.result.compiled,generation.result.reused)
    case .Failed:
        failed=true
        fmt.eprintfln("mirai build: could not generate the shaders of the project: %s",generation.result.message)
    }
    if generation.result.failed!="" {
        failed=true
        fmt.eprintfln("mirai build: the shaders of the project that failed, published without them:\n%s",generation.result.failed)
    }
    if generation.result.status!=.Failed && generation.result.message!="" {fmt.eprintln(generation.result.message)}
    return
}

// Waits for the stages a launched run did not wait for (build_project with
// launch) and says how the generation ended. Nothing without one.
shaders_launched_finish :: proc(generation:^build.Shaders_Job) {
    if generation==nil {return}
    shaders_await(generation,os.stdout)
    shaders_report(generation)
    build.shaders_destroy(generation)
}

// Whether an editor of the build registers every method of the project and
// its plugins: each library has its own types, which only a run of the
// libraries together shows. It prints the methods that did not register.
@(private="file")
editor_methods_register :: proc(root,folder:string,engine:build.Engine_Paths) -> bool {
    command:=[]string{engine.editor_program,"--project",folder,"--check-api"}
    state,_,stderr,error:=subprocess.exec({command=command,working_dir=root},context.temp_allocator)
    if error!=nil {
        fmt.eprintfln("mirai build: could not run %s to check its API: %v",command[0],error)
        return false
    }
    if state.exit_code==0 {return true}
    fmt.eprintfln("mirai build: the built editor does not open the API of %s (exit code %d):\n%s",folder,state.exit_code,string(stderr))
    return false
}

// Why the compiler stopped at the memory it may use, and how to go on.
out_of_memory_text :: proc(command:string) -> string {
    memory,_:=build.compiler_memory()
    stopped:=memory>0?fmt.tprintf("went past its limit of %.1f GiB of memory and was stopped",f64(memory)/(1<<30)):"ran out of memory"
    return fmt.tprintf("%s: the compiler %s. If the build really needs more, raise %s (GiB; 0: no limit).",
        command,stopped,build.COMPILER_MEMORY_ENV)
}

// The binaries of the engine the project at folder runs in mode: those built
// with the defines of its manifest the engine reads.
project_engine_paths :: proc(root,folder:string,mode:Build_Mode) -> build.Engine_Paths {
    manifest,_:=project.manifest_read(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator))
    return build.engine_paths(root,mode,context.temp_allocator,build.engine_defines(root,build.manifest_defines(&manifest,context.temp_allocator),context.temp_allocator))
}

// Whether building a library of a project against a current engine would
// compile nothing: the C libraries, the shaders of the project and the
// library stand, and the paths of assets its code names name assets, which
// the build would check. What has nothing to compile takes no turn.
@(private="file")
// shaders: those of the project are current too. parsed: what the generator
// parses, which the check of the paths of assets reads again, and keeps.
library_current :: proc(root:string,p:^project.Project,target:build.Target,engine:Build_Mode,dev:bool,parsed:^build.Parsed,shaders:=true,library_only:=false) -> bool {
    return c_libraries_current(root) && build.target_state(p,target,"",dev,engine,parsed,update_cache=true)==.Current &&
        (library_only || len(build.asset_paths_check(p,context.temp_allocator,parsed))==0) &&
        (!shaders || build.shaders_current(p))
}

project_error_text :: proc(folder:string,error:project.Error) -> string {return project.error_text(folder,error)}

// What a game ships: the report of its cook, every cooked asset verified and
// the size of its folder. False when an asset of the output is not valid.
@(private="file")
shipped_report :: proc(job:^build.Job,verbose:=false) -> bool {
    result:=&job.result
    folder:=result.output[:max(strings.last_index_byte(result.output,'/'),0)]
    bad:=0
    if job.cook.assets!="" {
        fmt.print(build.cook_summary(&result.cook,context.temp_allocator,verbose=verbose))
        types:asset.Types
        asset.types_init(&types)
        defer asset.types_destroy(&types)
        reg:asset.Registry
        defer asset.registry_destroy(&reg)
        if !asset.registry_init(&reg,job.cook.output) {
            fmt.eprintln("mirai build: out of memory indexing cooked assets")
            return false
        }
        if err:=asset.registry_scan(&reg);err!=.None {
            fmt.eprintfln("mirai build: cannot scan %s: %s",job.cook.output,asset.error_text(err))
            return false
        }
        scratch:virtual.Arena
        defer virtual.arena_destroy(&scratch)
        verified:=0
        for file in result.cook.files {
            if file.id=={} {continue}
            context.temp_allocator=virtual.arena_allocator(&scratch)
            defer free_all(context.temp_allocator)
            path:=fmt.tprintf("%s/%s",job.cook.output,file.path)
            if reason:=verify(path,&types,registry=&reg);reason!="" {
                bad+=1
                fmt.eprintfln("FAIL %s: %s",path,reason)
            } else {
                verified+=1
            }
        }
        fmt.printfln("%d assets verified%s",verified,bad>0?fmt.tprintf(", %d with errors",bad):"")
    }
    total:i64
    files:=0
    walker:=os.walker_create(folder)
    defer os.walker_destroy(&walker)
    for info in os.walker_walk(&walker) {
        if info.type==.Regular {total+=info.size;files+=1}
    }
    fmt.printfln("%s: %d files, %.2f MB",folder,files,f64(total)/(1<<20))
    return bad==0
}

// The compiler of cook/build: MIRAI_ODIN, the one pinned under .deps (also
// the one of the main checkout from a worktree), or odin in PATH.
odin_executable :: proc(root:string) -> string {
    if found,ok:=build.compiler_find(root,context.allocator);ok {return found}
    return "odin"
}

// Flags every Odin invocation needs on this platform besides the collection.
platform_flags :: proc(root:string,command:^[dynamic]string) {
    build.platform_flags(root,command)
}

// Environment of this process and of its children: the dependencies prepared under .deps.
platform_environment :: proc(root:string) {
    for variable in build.platform_environment(root) {
        cut:=strings.index_byte(variable,'=')
        os.set_env(variable[:cut],variable[cut+1:])
    }
}

// Windows loads SDL3.dll from the folder of the executable: copy the one of the Odin installation there.
ensure_sdl :: proc(root,directory:string) {
    when ODIN_OS==.Windows {
        target:=join(directory,"SDL3.dll")
        if os.exists(target) {return}
        state,output,_,error:=subprocess.exec({command={odin_executable(root),"root"}},context.allocator)
        if error!=nil || state.exit_code!=0 {return}
        source:=join(strings.trim_space(string(output)),"vendor","sdl3","SDL3.dll")
        if os.exists(source) {os.copy_file(target,source)}
    }
}
