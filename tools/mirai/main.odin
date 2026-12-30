package main

import "core:fmt"
import "core:odin/ast"
import "core:os"
import "core:strings"
import "core:time"
import "mirai:cook/build"
import "mirai:cook/shaders"
import "mirai:cook/workspace"
import "mirai:kai/cli"
import "mirai:project"
import "mirai:core"
import "mirai:std/serial"
import "mirai:std/base"
import "mirai:std/subprocess"

Command :: struct {name,usage,summary:string,run:proc(root:string,args:[]string)->int}

COMMANDS :: [?]Command{
    {"build",BUILD_USAGE,"Builds the mirai tool into bin/",cmd_build},
    {"build",BUILD_ENGINE_USAGE,"Builds the engine libraries, their declarations and the programs that load a project",cmd_build},
    {"build",BUILD_PROJECT_USAGE,"Builds the editor, the game or the dedicated server of a project; the game to ship with --release",cmd_build},
    {"migrate",MIGRATE_USAGE,"Updates older project assets through registered version steps with the editor closed",cmd_migrate},
    {"generate",GENERATE_USAGE,"Generates the world of a project from the attributes of its packages",cmd_generate},
    {"edit",EDIT_USAGE,"Generates, builds and opens the editor of a project",cmd_edit},
    {"play",PLAY_USAGE,"Generates, builds and plays a project without cooking its assets",cmd_play},
    {"play",PLAY_TEST_USAGE,"Plays the scenarios of a project (gameplay tests in tests/scenarios) in a headless editor and says which pass",cmd_play},
    {"play",PLAY_AUDIT_USAGE,"Plays a project in a headless editor and audits it (problems, materials, animations, a cursor hidden over a menu, frame time): one line per red flag with its fix, PASS or FAIL",cmd_play},
    {"new",NEW_USAGE,"Creates a project from a template of templates/, a Kai workspace of its own unless --no-kai",cmd_new},
    {"account",ACCOUNT_USAGE,"Shows your account and its devices, and sets its profile",cmd_account},
    {"friends",FRIENDS_USAGE,"Manages friendships and match invitations",cmd_friends},
    {"release",RELEASE_USAGE,"Publishes, installs and rolls back signed games independently of Kai source history",cmd_release},
    {"kai",cli.USAGE,"The version control of a project, day to day: your changes, commits and the log, branches, going back, conflicts, and shared projects",cmd_kai},
    {"kai",cli.USAGE_SETUP,"Signs in, creates or clones personal and team projects, and manages teams",cmd_kai},
    {"kai",cli.USAGE_ADMIN,"Administers a team (members, invites, repositories, tokens, cache), this machine's store, and a server (mirai kai serve)",cmd_kai},
    {"plugin",PLUGIN_USAGE,"Adds, updates or removes the plugins from Git of a project, by address or from the catalog",cmd_plugin},
    {"package",PACKAGE_USAGE,"Packages this checkout as an installed engine, built --release with its tool, compiler, shader tools and plugin libraries, for building projects without building the engine",cmd_package},
    {"worktree",WORKTREE_USAGE,"Creates a git worktree ready to build, with the dependencies and binaries of the main checkout",cmd_worktree},
    {"doctor",DOCTOR_USAGE,"Checks the machine and a project: what fails and how to fix it",cmd_doctor},
    {"test",TEST_USAGE,"Builds if needed and runs the tests of one or more packages",cmd_test},
    {"test",TEST_LIST_USAGE,"Lists the tests of a package or of a file without building",cmd_test},
    {"check","check <package...|--all> [-flag...] | check [project]","Checks the types of packages, or of a project with its plugins and content tool",cmd_check},
    {"locks",LOCKS_USAGE,"Says who holds the build, measurement and GPU turns of all checkouts and since when, or that they are free",cmd_locks},
    {"measure",MEASURE_USAGE,"Runs a command that measures times alone: waits for other measurements and for builds; what builds or tests meanwhile runs at low priority",cmd_measure},
    {"deps","deps","Builds the C dependencies pinned in third_party/",cmd_deps},
    {"asset","asset <subcommand> [arguments]","Inspects and edits binary assets of any type",cmd_asset},
    {"image",IMAGE_USAGE,"Compares PNG captures (SSIM, PSNR, MAE, RMSE), measures light mottling, describes them, puts them side by side, crops them, zooms them or reads their pixels",cmd_image},
    {"agent",AGENT_USAGE,"Installs and manages the ACP adapters of the editor in the folder of the user; requires an explicit action",cmd_agent},
    {"shaders",SHADERS_USAGE,"Generates SPIR-V, MSL and Odin tables from Slang",cmd_shaders},
    {"setup",SETUP_USAGE,"Installs Slang or ripgrep pinned in .deps, or adds mirai and ripgrep to the PATH",cmd_setup},
    {"session",SESSION_USAGE,"Opens a headless editor of the project in the background for rpc, capture and mcp, or closes it",cmd_session},
    {"capture",CAPTURE_USAGE,"Captures the world of the project without the editor UI, with its validation errors and image statistics",cmd_capture},
    {"record",RECORD_USAGE,"Records the game of the project frame after frame at a fixed rate as 16-bit PNG or EXR images and a WAV, with a contact sheet and a manifest of its frames and its validation errors",cmd_record},
    {"render",RENDER_USAGE,"Measures the fixed views of a project as the user sees them (cost per pass, stability, luminance, captures) against the base build",cmd_render},
    {"bench",BENCH_USAGE,"Measures the frame cost of a project against the base build in alternating pairs, alone among the checkouts, and writes the table for a report",cmd_bench},
    {"bench",BENCH_FLIGHT_USAGE,"Flies the camera through a scene of a copy of a project as a flight of its tests/flights says, alone among the checkouts, and writes where its frames hitch",cmd_bench},
    {"bench",BENCH_PIPELINES_USAGE,"Measures a cold start of a project against a warm one with a window: the GPU pipelines the driver compiles and what the frames lose to them, with both caches emptied and the cold start checked",cmd_bench},
    {"rpc",RPC_USAGE,"Calls a method of the editor of the project or of the given port, shows fields of the response or waits for a state; describe shows the params of the methods",cmd_rpc},
    {"docs",DOCS_USAGE,"Prints the game documentation of this engine: the index, a topic or one section of it",cmd_docs},
    {"mcp",MCP_USAGE,"MCP server over stdio that forwards to the editor of the project or of the given port; gives the editor tools and those of the plugins in --plugins",cmd_mcp},
    {"texts",TEXTS_USAGE,"Lists, sets and checks the texts of a project by key (its .strings, which its interfaces, its game data and its code show), and takes them to a CSV for translators and back, with or without an editor",cmd_texts},
    {"ui",UI_USAGE,"Reads, writes and checks the interfaces of a project as the documents ui.inspect gives and ui.write takes, with or without an editor",cmd_ui},
    {"scene",SCENE_USAGE,"Reads, writes and checks the scenes of a project as the documents scene.inspect gives with root and scene.write takes, with or without an editor",cmd_scene},
    {"records",RECORDS_USAGE,"Makes, reads, writes and checks the tables of game data of a project (its .records) as the records.* methods do, with or without an editor",cmd_records},
    {"content",CONTENT_USAGE,"Runs the content tool of a project, which writes the assets it makes from code",cmd_content},
    {"import","import (<file>... | --manifest file.json) [--project P] [--folder F] [--rebuild] [--store S] [settings]","Imports models, images, sounds, fonts or prompts manifests from anywhere into the assets of a project as native files, all the files of a command in one process",cmd_import},
}

main :: proc() {
    // A compiler of a shader generation speaks only to it, on its streams: it
    // neither refreshes this tool nor says anything else.
    if len(os.args)==4 && os.args[1]=="shaders" && os.args[2]=="compiler" {os.exit(shaders.compiler_serve(os.args[3]))}
    root:=project.engine_root_find("")
    if root=="" {fmt.eprintfln("mirai: cannot find the root of the engine: a checkout (AGENTS.md and tools/mirai) or an installed engine (%s)",project.ENGINE_FILE);os.exit(2)}
    // The editor and the player it starts look for the engine there first.
    os.set_env("MIRAI_ROOT",root)
    platform_environment(root)
    if _,valid:=build.compiler_memory();!valid {
        value,_:=os.lookup_env(build.COMPILER_MEMORY_ENV,context.temp_allocator)
        fmt.eprintfln("mirai: %s is the memory in GiB each compiler process may use (0: no limit), not '%s'",build.COMPILER_MEMORY_ENV,value)
        os.exit(2)
    }
    if code,refreshed:=self_refresh(root);refreshed {os.exit(code)}
    args:=os.args[1:]
    if len(args)==0 || args[0]=="help" || args[0]=="--help" || args[0]=="-h" {usage();os.exit(len(args)==0?2:0)}
    if project.engine_installed(root) && !installed_runs(args) {
        fmt.eprintfln("mirai %s: needs a checkout of the engine, with its sources and its history; %s is an installed engine",args[0],root)
        os.exit(2)
    }
    os.exit(command_run(root,args))
}

// Whether an installed engine runs a command: not those that build the engine
// or its tool, package it, or measure against another build of it.
installed_runs :: proc(args:[]string) -> bool {
    switch args[0] {
    case "worktree","render","package": return false
    case "bench": return len(args)>1 && args[1]=="flight"
    case "build": return len(args)<2 || args[1]!="tools"
    }
    return true
}

usage :: proc() {
    fmt.eprintln("Usage: mirai <command> [arguments]")
    fmt.eprintln("A command that builds or picks engine binaries is dev unless --release is given; package is always --release, and the game to ship is build game --release.")
    for command in COMMANDS {fmt.eprintfln("  %-52s %s",command.usage,command.summary)}
}

// Runs the compiler like run, within what it may use (build.compiler_limits).
// What it says on stderr goes on to this process' stderr as it comes; when it
// stopped at the memory it may use, how to go on follows.
run_compiler :: proc(root:string,command:[]string,what:string) -> int {
    limits:=build.compiler_limits(root)
    memory:=limits.memory
    reader,writer,pipe_error:=os.pipe()
    if pipe_error!=nil {return run_with(root,command,os.stdout,limits)}
    process,error:=subprocess.start({working_dir=root,command=command,stdin=os.stdin,stdout=os.stdout,stderr=writer},limits)
    os.close(writer)
    defer os.close(reader)
    if error!=nil {fmt.eprintfln("mirai: could not run %s: %v",command[0],error);return 127}
    // The end of what came before, so that a message split between two reads is found.
    PATTERN :: build.COMPILER_OUT_OF_MEMORY
    window:[4096+len(PATTERN)]u8
    kept:=0
    out_of_memory,said:=false,false
    for {
        count,read_error:=os.read(reader,window[kept:])
        if count<=0 || read_error!=nil {break}
        said=true
        _,_=os.write(os.stderr,window[kept:kept+count])
        seen:=kept+count
        out_of_memory||=strings.contains(string(window[:seen]),PATTERN)
        kept=min(seen,len(PATTERN)-1)
        copy(window[:kept],window[seen-kept:seen])
    }
    state,wait_error:=subprocess.wait(&process)
    if wait_error!=nil {fmt.eprintfln("mirai: %s: %v",command[0],wait_error);return 127}
    if state.exit_code!=0 && out_of_memory {fmt.eprintln(out_of_memory_text(what))}
    if state.exit_code!=0 && !said && build.compiler_crashed(state.exit_code) && memory>0 {
        fmt.eprintfln("%s: the compiler crashed without a message (0x%X). With its limit of %.1f GiB it ends like this when it runs out of memory outside LLVM: if the build needs more, raise %s.",what,u32(state.exit_code),f64(memory)/(1<<30),build.COMPILER_MEMORY_ENV)
    }
    return state.exit_code
}

odin_command :: proc(root:string,verb,target:string,attributes:=true,others:[]string=nil) -> [dynamic]string {
    command:=make([dynamic]string)
    append(&command,odin_executable(root),verb,target)
    append(&command,..others)
    collections:=build.engine_collection_flags(root)
    append(&command,..collections[:])
    if attributes {append(&command,fmt.aprintf("-custom-attribute:%s",build.CUSTOM_ATTRIBUTES))}
    if verb!="check" {platform_flags(root,&command)}
    if extra,found:=os.lookup_env("MIRAI_ODIN_FLAGS",context.allocator);found {
        for flag in strings.fields(extra) {append(&command,flag)}
    }
    return command
}

Build_Target :: struct {name,package_path,output:string}
BUILD_TARGETS :: [?]Build_Target{
    {"tools","tools/mirai","mirai"},
    {"hub","tools/hub","mirai-hub"}, // what mirai kai serve runs, with what a server needs only
}

cmd_build :: proc(root:string,args:[]string) -> int {
    if len(args)==0 {fmt.eprintfln("Usage: mirai %s\n       mirai %s",BUILD_USAGE,BUILD_PROJECT_USAGE);return 2}
    if args[0]=="editor" || args[0]=="game" || args[0]=="server" {return cmd_build_project(root,args)}
    if args[0]=="engine" {return cmd_build_engine(root,args[1:])}
    if !positional(args[0]) {return argument_unknown("build",args[0])}
    debug:=false
    cross:=""
    for i:=1;i<len(args);i+=1 {
        if value,matched,ok:=option_value(args,&i,"--target");matched {
            if !ok || value!="linux_arm64" {fmt.eprintln("mirai build: --target is linux_arm64, a static executable of the hub");return 2}
            cross=value
            continue
        }
        if args[i]!="--debug" {return argument_unknown("build",args[i])}
        debug=true
    }
    if cross!="" {
        for target in BUILD_TARGETS {
            if target.name==args[0] && target.name!="tools" {return build_static_linux_arm64(root,target,debug)}
        }
        fmt.eprintln("mirai build: --target builds the hub alone")
        return 2
    }
    for target in BUILD_TARGETS {
        if target.name!=args[0] {continue}
        if !project.engine_installed(root) && !ensure_c_library(root,c_library_sqlite(),nil) {return 1}
        if os.make_directory_all(join(root,"bin"))!=nil {return 1}
        // A failed build never replaces the previous executable.
        staging:=join(root,"bin",fmt.aprintf(".%s-build-%d%s",target.output,os.get_pid(),project.EXECUTABLE_SUFFIX))
        staged_sources:=fmt.aprintf("%s.sources.json",staging)
        final:=join(root,"bin",fmt.aprintf("%s%s",target.output,project.EXECUTABLE_SUFFIX))
        command:=tool_command(root,target.package_path,debug?"-debug":"-o:speed",staging,staged_sources)
        build.pdb_name_published(&command,final)
        fmt.eprintfln("mirai: building %s...",target.name)
        if code:=run_compiler(root,command[:],fmt.tprintf("mirai build %s",target.name));code!=0 {os.remove(staging);os.remove(staged_sources);return code}
        if !executable_publish(root,staging,final,staged_sources,build_sources_file(root,target.output)) {return 1}
        fmt.printfln("%s ready.",final)
        return 0
    }
    fmt.eprintfln("mirai: unknown target '%s'",args[0]);return 2
}

// What the compiler read to build an executable of bin/: what tells that it
// is older than its sources, and that it was built when it is no longer there.
// Named after the executable, so that Windows and WSL on one checkout keep theirs.
build_sources_file :: proc(root,output:string) -> string {
    return join(root,"bin",fmt.aprintf("%s%s.sources.json",output,project.EXECUTABLE_SUFFIX))
}

// Puts a built executable and the list of its sources in their place. One
// that is running cannot be replaced on Windows but can be renamed: it
// leaves under another name, removed by a later build. A build that read a
// package of the engine (tool_engine_read) is put in place with a warning,
// not refused: the rule is the running tool's, which the new sources may change.
executable_publish :: proc(root,staging,final,staged_sources,sources:string) -> bool {
    if file:=tool_engine_read(root,staged_sources);file!="" {
        fmt.eprintfln("mirai: the tool now reads %s, a package that reaches the shader tables it generates: a new checkout or a merge will not build it. What render and the cook share goes in render/abi, and the cook reads a component from an asset by the names of its fields.",file)
    }
    if !base.is_file(staging) {
        fmt.eprintfln("mirai: the compiler succeeded and %s is missing.",staging)
        when ODIN_OS==.Windows {fmt.eprintfln("mirai: an antivirus may have quarantined it; exclude %s from real-time scanning.",join(root,"bin"))}
        os.remove(staged_sources)
        return false
    }
    bin:=join(root,"bin")
    if entries,error:=os.read_all_directory_by_path(bin,context.allocator);error==nil {
        for entry in entries {
            if strings.has_prefix(entry.name,".retired-") {os.remove(entry.fullpath)}
        }
    }
    if os.rename(staging,final)!=nil {
        retired:=join(bin,fmt.aprintf(".retired-%d-%x%s",os.get_pid(),u64(time.to_unix_nanoseconds(time.now())),project.EXECUTABLE_SUFFIX))
        if os.rename(final,retired)!=nil || os.rename(staging,final)!=nil {
            fmt.eprintfln("mirai: could not replace %s",final)
            os.remove(staging);os.remove(staged_sources)
            return false
        }
    }
    // The PDB of a debug build, under the name the executable has of it (build.pdb_name_published).
    when ODIN_OS==.Windows {
        staged_pdb:=fmt.aprintf("%s.pdb",strings.trim_suffix(staging,project.EXECUTABLE_SUFFIX))
        if base.is_file(staged_pdb) && os.rename(staged_pdb,fmt.aprintf("%s.pdb",strings.trim_suffix(final,project.EXECUTABLE_SUFFIX)))!=nil {
            fmt.eprintfln("mirai: could not put %s in place; %s runs without its symbols.",staged_pdb,final)
            os.remove(staged_pdb)
        }
    }
    os.remove(sources)
    os.rename(staged_sources,sources)
    return true
}

// The sources of a package folder, its tests included, parsed; what does not parse is left out,
// for the compiler to say.
package_parse :: proc(folder:string) -> []^ast.File {
    errors:=make([dynamic]string,context.temp_allocator)
    _,files,ok:=build.sources_read(folder,&errors,tests=true)
    return files if ok else nil
}

// The lints of mirai check on the parsed sources of a package: the allocations whose error is
// dropped in what is no test (alloc) and the imports of the solver of physics (solver). False
// after printing what one finds.
lints_run :: proc(files:[]^ast.File,alloc,solver:bool) -> bool {
    clean:=true
    for file in files {
        if alloc && !strings.has_suffix(file.fullpath,"_test.odin") && !alloc_lint_print(file) {clean=false}
        if solver && !solver_lint_print(file) {clean=false}
    }
    return clean
}

// The code of a project, as build.check checks it: the world generated from
// it, with its game, editor and plugins.
@(private)
check_project :: proc(root,folder:string) -> int {
    opened,error:=project.open(folder,root,context.temp_allocator)
    if error.code!=.None {fmt.eprintfln("mirai check: could not open the project %s",folder);return 1}
    clean:=plugin_api_lint_project(&opened)
    // Against the declarations an agent builds with: a check comes before a dev build.
    job:=build.job_run({project=&opened,target=.Editor,action=.Check,engine=.Dev})
    defer build.job_destroy(job)
    for d in job.result.diagnostics {fmt.eprintfln("%s(%d:%d) %v: %s",d.file,d.line,d.column,d.severity,d.message)}
    if job.result.status!=.Built {
        if len(job.result.diagnostics)==0 {fmt.eprintln(job.result.text)}
        return 1
    }
    if !check_settings(folder) {clean=false}
    game:=join(folder,project.FOLDER_NAMES[.Game])
    clean=lints_run(package_parse(game),alloc_lint_applies(root,game),true) && clean
    // Its content tool, as mirai content builds it; what fails there does not stop the editor building.
    if tool:=join(opened.root,CONTENT_TOOL);base.is_folder(tool) {
        checked:=build.job_run({project=&opened,target=.Editor,action=.Check,package_folder=tool,engine=.Dev})
        defer build.job_destroy(checked)
        for d in checked.result.diagnostics {fmt.eprintfln("%s(%d:%d) %v: %s",d.file,d.line,d.column,d.severity,d.message)}
        if checked.result.status!=.Built {
            if len(checked.result.diagnostics)==0 {fmt.eprintln(checked.result.text)}
            clean=false
        }
    }
    return 0 if clean else 1
}

cmd_deps :: proc(root:string,args:[]string) -> int {
    if len(args)>0 {return argument_unknown("deps",args[0])}
    return ensure_runtime_dependencies(root)?0:1
}

// The check just wrote these layouts from the active project sources.
check_settings :: proc(folder:string) -> bool {
    path:=join(folder,project.SETTINGS_FILE)
    text,error:=serial.file_read(path,context.temp_allocator)
    if error==.Not_Found {return true}
    file:=join(build.generated_root(folder,context.temp_allocator),build.WORLD_SCHEMA_FILE)
    bytes,read:=serial.file_read(file,context.temp_allocator)
    schema:serial.Schema
    entries,_,problem:=core.world_schema_read(bytes,&schema,context.temp_allocator)
    if error!=.None || read!=.None || problem!=.None {
        fmt.eprintfln("mirai check: cannot read %s or its layouts in %s",path,file)
        return false
    }
    layouts:=project.Setting_Layouts{&schema,make(map[string]serial.Type_Index,context.temp_allocator)}
    for e in entries {
        if e.storage && e.place==.World && e.type!=serial.TYPE_NONE {layouts.types[e.name]=e.type}
    }
    if why:=project.settings_parse(string(text),nil,true,layouts);why.code!=.None {
        fmt.eprintfln("%s(%d:%d): %s",path,why.line,why.column,why.detail)
        return false
    }
    return true
}
