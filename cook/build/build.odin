package build

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:cook/cache"
import "mirai:cook/shaders"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:std/subprocess"
import "mirai:store"

// Builds of a project. A job generates the world and the main package of
// its target and runs the compiler without blocking; whoever started it polls
// it. The compiler writes into files named after the job, so nothing a
// running program has loaded is touched, and a build that succeeds replaces
// the output of the target in one rename. Everything lives under
// <project>/.mirai:
//
//   gen/                 the generated packages: editor_world, shipped_world, editor, game
//   editor               the library of the project the editor and the player load (.dll, .so, .dylib)
//   game/                the shipped game, unless another folder is asked for
//   build/               files of the jobs, and of each target the sources
//                        and the fingerprint of its last build

Status :: enum u8 {
    Running,
    Up_To_Date, // nothing the last build read has changed: its output stands
    Built,
    Failed,
}

Failure :: enum u8 {
    None,
    Engine_Missing,   // the project was opened without the root of the engine
    Engine_Incomplete, // an installed engine lacks some of its binaries: Result.text names their folder
    Engine_Defines,   // the binaries that load the library are built with other defines than the project's: Result.text says which and what to run
    Generate,         // the attributes of the project's packages are wrong: Result.text says how
    Asset_Paths,      // the code of the project names assets that are not there: Result.text says where
    Compiler_Missing, // no Odin compiler in MIRAI_ODIN or in PATH
    Shaders,          // the shaders of the engine were not generated: Result.text says why
    Compiler_Failed,  // it could not be started or waited for
    Write_Failed,     // a generated source or a file of the job
    Compile,          // diagnostics, or text when what failed says nothing structured (the linker)
    Out_Of_Memory,    // the compiler went past compiler_memory: Result.text has what it said
    Output_Locked,    // the new file could not replace the previous one
    Output_Invalid,   // Game: the folder asked for is the project
    Engine_Time_Code, // Game: engine-time packages are in the build: Result.engine_time
    Copy_Failed,      // Game: what goes next to the executable
    Settings_Invalid, // Game: a settings file of the engine or of the project cannot be read: Result.text says where
    Cook_Failed,      // Game: the assets could not be cooked: Result.cook says why
    Tests,            // Test: a test failed or the tests did not finish: Result.tests says which
    Cancelled,
}

// What a job does with its target.
Action :: enum u8 {
    Build,
    Check,   // the types of the target with its plugins as declared, or of Desc.package_folder against them: nothing is compiled, and only generated sources are written
    Test,    // runs the @(test) procedures of a package of the project, compiled against the libraries the target links (tests.odin)
    Program, // builds a main package of the project (its tools/content) into an executable against the libraries the target links; Result.output is the executable, which the caller runs (program_environment)
}

Desc :: struct {
    project:^project.Project,    // only read by job_start
    target:Target,
    cross:Cross_Game,
    game_backends:shaders.Backends,
    cooked_assets:string, // Verified assets of the first platform in this build.
    compiler:string,             // empty: compiler_find
    flags:[]string,              // more flags of the compiler, after the ones of platform_flags
    output:string,               // Game: the folder of the shipped game. Empty: <project>/.mirai/game, or <project>/.mirai/server
    server:bool,                 // Game: a dedicated server, the same executable without what is only shown or heard: no icon or shaders, and its cook leaves those kinds behind
    force:bool,                  // build even when nothing changed
    dev:bool,                   // -o:minimal whatever the manifest says: for checking a change, not for shipping
    engine:Engine_Mode,          // the binaries of the engine a library is built against
    runs:string,                 // the folder of the binaries of the engine that load what is built; "": none runs yet
    action:Action,               // Check, Test and Program: of the Editor target
    package_folder:string,       // Test and Program, and Check of one package: its folder, absolute
    test:Test_Options,           // Test: how its executable runs
    store_root:string,           // Game: the store whose texture cache its cook uses; "": the machine's (store.default_root)
    asset_skip:bool,             // Build: the paths of assets the code names are not checked, for a caller that imports them once the library is built
    org_cache:cache.Org_Cache_Open, // Game: what gives its cook what the machines of the project's org built, through the org's cache on its server, and gives it what it builds (cook/kai.org_cache_open); nil: none
    cache_source:cache.Source,   // Game: the same through a team its caller keeps open (cook/kai.shared_source), which outlives the job; org_cache is then not opened
    allocator:runtime.Allocator, // of the job. Unset: context.allocator
    parsed:^Parsed,              // what the caller parsed of the project for this build (target_state), which outlives the job; nil: the job parses
}

// Everything it points to belongs to the job.
Result :: struct {
    status:Status,
    failure:Failure,
    output:string,            // the library or the executable, also when it was already built
    diagnostics:[]Diagnostic,
    text:string,              // what the compiler printed besides its diagnostics
    engine_time:[]string,     // .Engine_Time_Code: the folders of the engine-time packages the game reached
    cook:Cook_Report,         // Game: the assets it ships (cook.odin)
    plugins_built:int,        // libraries of plugins it compiled or copied from the shared cache: a program that loaded the previous ones starts again to use them
    plugins_restored:int,     // of those, the ones copied from the cache
    plugins_relinked:int,     // of those, the ones whose objects were linked again (relink.odin)
    relinked:bool,            // the output was linked again from the objects of its last compile
    restored:bool,            // the output was copied from the shared cache, where another folder with the same sources left it (target_cache.odin)
    tests:Test_Report,        // Test
    bindings:[]string,        // the Odin bindings of the Slang sources written again before the compile (shader_bindings_write)
    bindings_problem:string,  // why they could not be: the compile reads them as they were, and the shaders say what failed
    seconds:f64,
}

Job :: struct {
    result:Result,
    allocator:runtime.Allocator,
    arena:virtual.Arena,
    target:Target,
    action:Action,
    package_folder:string,
    test:Test_Options,
    test_build:Test_Build,
    test_run:Test_Run,
    testing:bool,               // Test and Program: its executable builds or runs; the plugin libraries stand
    engine_folder:string,       // Test and Program: the binaries of the engine its executable loads
    root,engine_root:string,
    engine:Engine_Mode,
    compiled_status:Status,     // Built once the target compiled, also when the job fails after
    store_root:string,          // Desc.store_root, or the machine's
    org_cache:cache.Org_Cache_Open, // Desc.org_cache
    cache_source:cache.Source,  // Desc.cache_source
    cross:Cross_Game,
    game_backends:shaders.Backends,
    optimized:bool,
    objects,cooked_assets:string,
    compiler:string,
    flags:[]string,             // what identifies the build besides its sources
    staged:string,              // what the compiler writes
    published:string,           // what a build that succeeds replaces
    work:string,                // <project>/.mirai/build
    prefix:string,              // of the files of this job in work
    stream_files:[2]string,     // the error and the output streams of the compiler of the target
    sources_staged,sources_file,stamp_file:string,
    copies:[]Copy,              // Game: what goes next to the executable
    server:bool,
    settings:string,            // Game: its settings file: those of the engine and of the project merged, since it ships without the engine
    cook:Cook_Desc,             // Game: the assets it ships; without assets, a project that has none
    store:store.Store,          // Game: the store of store_root, which cook.store names; unopened: none
    asset_folders:[]project.Asset_Folder, // project.asset_folders: what asset_refs name; Game: those of its plugins are in cook.plugins
    asset_refs:[]Asset_Ref,     // the paths of assets the code names that it checks (asset_check); Game: those of the code it ships, the roots of its cook too
    asset_check:bool,           // a build, once it stands; a check of the project, once its code checks
    development:[dynamic]string, // Game: the folders of the active development plugins, which it must not reach
    plugins:[]Plugin_Library,    // the plugin libraries the target links (plugins.odin)
    plugin_hashes:[]u64,
    plugin_compile_hashes:[]u64, // into plugins: what their objects are compiled from (plugin_library_hashes)
    plugin_relink:[]bool,        // into plugins: it links the objects of its last compile again (relink.odin)
    plugin_published:[]bool,     // into plugins: it stands as built, so what links against it may compile
    plugin_queue:[dynamic]int,   // into plugins: the ones to compile that have not started, in order
    plugin_limit:int,            // how many of them compile at once
    link_limit:int,              // how many of them link again at once: a linker takes little memory
    plugin_flags:[]string,
    plugin_cache:bool,           // the libraries go to and come from the shared cache
    plugin_stored:bool,          // it stored libraries in the shared cache, which it trims once it ends
    project_started:bool,        // the target was looked at (job_project_start)
    project_stands:bool,         // the target stands as it is: the job ends once no plugin library is compiling
    engine_decl:string,
    masked:string,               // the declarations of the plugin libraries, which the target reads with their names masked (relink.odin)
    against:Project_Declarations, // project declarations reached by the generated world
    link_file:string,            // the record of the last compile of the target
    compiled:bool,               // linking the target again failed, and it compiles
    force:bool,
    compiles:[dynamic]Compile,   // the compilers running
    started:time.Time,
    tick:time.Tick,
}

@(private)
Copy :: struct {from,to:string,folder,binary:bool}

// How long job_wait waits on one compiler before it looks at the others.
@(private)
WAIT_STEP :: 50*time.Millisecond

// Files of jobs that did not finish are removed by a later one once they are this old.
@(private)
STALE_AFTER :: 5*time.Minute

@(private)
OPTIMIZATION_FLAGS :: [project.Optimization]string{
    .Minimal="-o:minimal",.None="-o:none",.Size="-o:size",.Speed="-o:speed",.Aggressive="-o:aggressive",
}

// The optimization of a library of a project or of a plugin. Optimized, a
// library is one module, as the game that ships compiles it: a #force_inline
// procedure of another package is not inlined across modules. Unoptimized, one
// module per package compiles it in parallel.
@(private)
library_optimization_append :: proc(flags:^[dynamic]string,p:^project.Project,dev:bool) {
    optimization:=project.Optimization.Minimal if dev else p.manifest.build.optimization
    if optimization==.Minimal || optimization==.None {append(flags,"-use-separate-modules")}
    optimizations:=OPTIMIZATION_FLAGS
    append(flags,optimizations[optimization])
    if p.manifest.build.debug {append(flags,"-debug")}
}

// Generates the root package of the target and starts the compiler, unless
// the output of the last build still stands. Never blocks on the compiler:
// job_poll says when it is done.
job_start :: proc(desc:Desc) -> ^Job {
    allocator:=desc.allocator.procedure!=nil?desc.allocator:context.allocator
    job:=new(Job,allocator)
    job.allocator=allocator
    _=virtual.arena_init_growing(&job.arena)
    a:=virtual.arena_allocator(&job.arena)
    p:=desc.project
    job.target=desc.target
    job.action=desc.action
    job.package_folder=strings.clone(desc.package_folder,a)
    job.test=desc.test
    job.test.names=make([]string,len(desc.test.names),a)
    for name,i in desc.test.names {job.test.names[i]=strings.clone(name,a)}
    job.tick=time.tick_now()
    job.root,job.engine_root=strings.clone(p.root,a),strings.clone(p.engine_root,a)
    names:=TARGET_NAMES
    name:=names[desc.target]
    job.optimized=!desc.dev
    job.game_backends=desc.game_backends
    job.cooked_assets=strings.clone(desc.cooked_assets,a)
    if desc.cross.folder!="" {
        job.cross={strings.clone(desc.cross.folder,a),strings.clone(desc.cross.zig,a),desc.cross.target}
        name=fmt.aprintf("%s_%s",name,os.base(desc.cross.folder),allocator=a)
    }
    job.work=project.path(project.folder_path(p.root,.Generated,context.temp_allocator),"build",allocator=a)
    job.prefix=fmt.aprintf("%s-%x-%d",name,u64(time.to_unix_nanoseconds(time.now())),os.get_pid(),allocator=a)
    job.sources_file=project.path(job.work,fmt.tprintf("%s.sources.json",name),allocator=a)
    job.stamp_file=project.path(job.work,fmt.tprintf("%s.stamp",name),allocator=a)
    job.sources_staged=project.path(job.work,fmt.tprintf("%s.sources.json",job.prefix),allocator=a)
    job.link_file=target_link_file(p.root,desc.target,a)
    job.masked=plugins_folder(p.root,plugins_mode(p,desc.dev),a)
    job.stream_files={
        project.path(job.work,fmt.tprintf("%s.err",job.prefix),allocator=a),
        project.path(job.work,fmt.tprintf("%s.out",job.prefix),allocator=a),
    }

    if p.engine_root=="" || desc.action!=.Build && desc.target==.Game {return job_fail(job,.Engine_Missing)}
    // A library is never loaded by binaries built with other defines.
    if desc.runs!="" && desc.target!=.Game && desc.action!=.Check {
        if engine:=project_engine(p,desc.engine,context.temp_allocator);!project.path_same(desc.runs,engine.folder) {
            job.result.text=fmt.aprintf("the project builds the engine with %s in %s, and this editor runs the binaries of %s: close it and run mirai edit %s",len(engine.defines)>0?strings.join(engine.defines,", ",context.temp_allocator):"no defines it reads",engine.folder,desc.runs,p.root,allocator=a)
            return job_fail(job,.Engine_Defines)
        }
    }
    // What the Odin reads of the Slang sources, before it reads it.
    job.result.bindings,job.result.bindings_problem=shader_bindings_write(p,a)
    job.engine=desc.engine
    job.store_root=strings.clone(desc.store_root!=""?desc.store_root:store.default_root(context.temp_allocator),a)
    job.org_cache,job.cache_source=desc.org_cache,desc.cache_source
    // The packages the generator reads, the plugin libraries hash and declare them again.
    own:Parsed
    parsed:=desc.parsed
    if parsed==nil || len(job.result.bindings)>0 {
        own=parsed_make(context.temp_allocator)
        parsed=&own
    }
    generated,written:=generated_write(p,desc.target,parsed)
    if desc.package_folder=="" {rollback_report(&generated)}
    if !written {
        if len(generated.errors)>0 {
            job.result.text=strings.join(generated.errors,"\n",a)
            return job_fail(job,.Generate)
        }
        return job_fail(job,.Write_Failed)
    }
    if errors:=build_test_worlds_write(p,desc.action,desc.target,desc.package_folder);len(errors)>0 {
        job.result.text=strings.join(errors,"\n",a)
        return job_fail(job,.Generate)
    }
    job.asset_check=desc.action==.Build && !desc.asset_skip || desc.action==.Check && desc.package_folder==""
    if job.asset_check || desc.target==.Game {job_asset_refs_take(job,p,generated.asset_refs)}
    job.published=target_output(p,desc.target,desc.output,a,desc.server)
    if desc.target==.Game && project.path_same(job.published[:strings.last_index_byte(job.published,'/')],p.root) {return job_fail(job,.Output_Invalid)}
    job.staged=project.path(job.work,strings.concatenate({job.prefix,desc.target==.Game?project.EXECUTABLE_SUFFIX:project.LIBRARY_SUFFIX},context.temp_allocator),allocator=a)
    when ODIN_OS==.Windows {
        if desc.target==.Game {job.staged=project.path(job.work,job.prefix,os.base(job.published),allocator=a)}
    }
    if job.cross.folder!="" {
        job.objects=project.path(job.work,job.prefix,allocator=a)
        job.staged=project.path(job.objects,job.cross.target==.Windows_X86_64?"game.exe":"game",allocator=a)
        job.published=strings.trim_suffix(job.published,project.EXECUTABLE_SUFFIX)
        if job.cross.target==.Windows_X86_64 {job.published=strings.concatenate({job.published,".exe"},a)}
    }
    job.result.output=job.published

    if desc.compiler!="" {job.compiler=slashes(desc.compiler,a)}
    else if found,ok:=compiler_find(p.engine_root,a);ok {job.compiler=found}
    else {return job_fail(job,.Compiler_Missing)}
    if desc.target==.Game {
        job.server=desc.server
        folder:=job.published[:strings.last_index_byte(job.published,'/')]
        settings_error:project.Error
        layer:project.Settings_Layer
        if job.settings,settings_error,layer=project.settings_merge(p.root,p.engine_root,generated.machine_settings,a);settings_error.code!=.None {
            file:=project.settings_file(layer,p.root,p.engine_root,context.temp_allocator)
            job.result.text=settings_error.code==.Text?fmt.aprintf("%s(%d:%d): %s",file,settings_error.line,settings_error.column,settings_error.detail,allocator=a):fmt.aprintf("%s could not be read",file,allocator=a)
            return job_fail(job,.Settings_Invalid)
        }
        job.copies=game_copies(p,folder,job.compiler,a,desc.server,job.cross)
        job.development=make([dynamic]string,a)
        for index in p.active {
            if p.plugins[index].manifest.development {append(&job.development,strings.clone(p.plugins[index].folder,a))}
        }
        if assets:=project.folder_path(p.root,.Assets,a);job.cooked_assets=="" && os.is_dir(assets) {
            job.cook={
                assets=assets,output=project.folder_path(folder,.Assets,a),
                manifest=project.path(p.root,COOK_FILE,allocator=a),settings=job.settings,
                collision_cache=project.content_cache_path(p.root,project.COLLISION_CACHE,allocator=a),
                server=desc.server,quick=desc.dev,allocator=a,
            }
            job.cook.codecs=asset.project_codecs(p.root)
            if job.store_root!="" {
                if opened,error:=store.open(job.store_root,a);error==.None {
                    job.store=opened
                    job.cook.store=&job.store
                }
            }
            // The project's own folder comes first.
            job.cook.plugins=cook_plugins(p,job.asset_folders[1:],a)
            roots:=make([dynamic]string,0,len(job.asset_refs),a)
            ids:=make([dynamic]base.Asset_Id,0,len(job.asset_refs),a)
            for ref in job.asset_refs {
                if ref.path!="" {append(&roots,asset_cook_root(ref.path))} else {append(&ids,ref.id)}
            }
            job.cook.code_roots,job.cook.code_ids=roots[:],ids[:]
            for index in p.active {job.cook.far||=base.text_get(p.plugins[index].manifest.name[:])=="streaming"}
        }
    }

    job.flags=target_flags(p,desc.target,desc.flags,a,desc.dev,desc.engine,job.cross)
    if desc.action==.Test || desc.action==.Program {job.engine_folder=project_engine(p,desc.engine,a).folder}
    job.force=desc.force
    job.compiles=make([dynamic]Compile,a)
    if desc.target!=.Game {
        if failure:=job_plugins_plan(job,p,desc,parsed);failure!=.None {return job_fail(job,failure)}
    }
    return job_schedule(job)
}

// Writes the test worlds of what a build reads: the compiler reads the tests
// of every package it reads. A check and a build of tests read the code of the
// project with its tests; the game also the engine and its plugins from their
// sources, which an installed engine ships without tests. The generated world
// of the game is where it reads them from.
@(private)
build_test_worlds_write :: proc(p:^project.Project,action:Action,target:Target,package_folder:string) -> []string {
    temp:=context.temp_allocator
    folders:=make([dynamic]string,temp)
    if action==.Build {
        if target!=.Game {return nil}
        append(&folders,generated_folder(p.root,.Game,temp),project.path(generated_root(p.root,temp),"shipped_world",allocator=temp))
        stamp:=project.path(project.folder_path(p.root,.Generated,temp),"build","game.worlds.stamp",allocator=temp)
        return test_worlds_write(p.engine_root,p.root,folders[:],!project.engine_installed(p.engine_root),stamp,temp)
    }
    names:=project.FOLDER_NAMES
    append(&folders,project.path(p.root,names[.Game],allocator=temp),project.path(p.root,names[.Editor],allocator=temp))
    for plugin in p.plugins {
        if plugin.origin==.Engine {continue}
        for part in project.PART_NAMES {append(&folders,project.path(plugin.folder,part,allocator=temp))}
    }
    if package_folder!="" {append(&folders,package_folder)}
    return test_worlds_write(p.engine_root,p.root,folders[:],false,project.path(project_tests_folder(p.root,temp),"worlds.stamp",allocator=temp),temp)
}

// Keeps the folders of assets of the project and the paths of assets its code
// names, of the code a game ships for a game, which the job holds past p.
@(private)
job_asset_refs_take :: proc(job:^Job,p:^project.Project,refs:[]Asset_Ref) {
    a:=virtual.arena_allocator(&job.arena)
    folders:=project.asset_folders(p,a)
    job.asset_folders=folders
    kept:=make([dynamic]Asset_Ref,0,len(refs),a)
    for ref in refs {
        if job.target==.Game && !ref.shipped {continue}
        append(&kept,Asset_Ref{path=strings.clone(ref.path,a),id=ref.id,spawn=ref.spawn,file=strings.clone(ref.file,a),line=ref.line,column=ref.column,shipped=ref.shipped})
    }
    job.asset_refs=kept[:]
}

// Whether every path of an asset the code names that the job checks names
// one; the job fails with where those that do not are written otherwise.
@(private)
job_asset_refs_check :: proc(job:^Job) -> bool {
    if !job.asset_check {return true}
    errors:=asset_refs_check(job.asset_folders,job.asset_refs,context.temp_allocator)
    if len(errors)==0 {return true}
    job.result.text=strings.join(errors,"\n",virtual.arena_allocator(&job.arena))
    job_fail(job,.Asset_Paths)
    return false
}

// Declares the plugin libraries that do not stand and queues their compiles,
// in order: a library's declarations are written before those that compile
// against them are looked at. Those declarations do not wait for the library.
@(private)
job_plugins_plan :: proc(job:^Job,p:^project.Project,desc:Desc,parsed:^Parsed=nil) -> Failure {
    a:=virtual.arena_allocator(&job.arena)
    job.plugins=plugin_libraries(p,desc.dev,a,parsed)
    job.plugin_queue=make([dynamic]int,a)
    job.plugin_hashes=make([]u64,len(job.plugins),a)
    job.plugin_compile_hashes=make([]u64,len(job.plugins),a)
    job.plugin_relink=make([]bool,len(job.plugins),a)
    job.plugin_published=make([]bool,len(job.plugins),a)
    job.plugin_limit=compilers_at_once()
    job.link_limit=links_at_once()
    mode:=plugins_mode(p,desc.dev)
    folders:=[3]string{
        plugins_decl(p.root,mode,context.temp_allocator),
        project_decl(p.root,mode,context.temp_allocator),
        plugins_libraries_folder(p.root,context.temp_allocator),
    }
    for folder in folders {
        if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {return .Write_Failed}
    }
    if len(job.plugins)==0 {return .None}
    job.plugin_flags=plugin_flags(p,desc.dev,a)
    job.plugin_cache=ODIN_OS==.Windows || !p.manifest.build.debug
    engine:=project_engine(p,desc.engine,context.temp_allocator)
    job.engine_decl=strings.clone(engine.decl,a)
    declared:=declared_read(engine.declared,context.temp_allocator)
    complete:=true
    made:=make([dynamic][2]string,context.temp_allocator)
    for &lib,i in job.plugins {
        job.plugin_hashes[i],job.plugin_compile_hashes[i]=plugin_library_hashes(p,job.plugins,i,job.compiler,job.plugin_flags,engine,declared,parsed)
        plugin_library_name(p.root,&lib,job.plugin_hashes[i],a)
        saved,_,stamped:=stamp_read(lib.stamp)
        if !desc.force && stamped && saved==job.plugin_hashes[i] && os.is_file(lib.library) {
            job.plugin_published[i]=true
            if !plugin_library_declared(&lib,&declared) {complete=false}
            continue
        }
        // Its declarations are about to name the library of these sources: until
        // that one is published, no stamp says the part stands.
        _=os.remove(lib.stamp)
        if errors:=plugin_library_prepare(&lib,manifest_defines(&p.manifest,context.temp_allocator),parsed);len(errors)>0 {
            job.result.text=strings.join(errors,"\n",a)
            return .Generate
        }
        // What compiles against it after it follows the declarations just written.
        if !plugin_library_declared(&lib,&declared) {complete=false}
        // A check reads the declarations just written; it links nothing.
        if desc.action==.Check {
            job.plugin_published[i]=true
            continue
        }
        append(&made,[2]string{plugin_definition(&lib),lib.linked})
        // Another checkout built it from the same sources: its declarations
        // are the ones just written, and the library is copied.
        if !desc.force && job.plugin_cache && job_plugin_restore(job,i) {continue}
        if !desc.force {
            record,recorded:=link_record_read(plugin_link_file(&lib),context.temp_allocator)
            job.plugin_relink[i]=recorded && link_record_stands(record,job.plugin_compile_hashes[i])
        }
        append(&job.plugin_queue,i)
    }
    if complete && desc.action==.Build {
        job.against=declared_world(p.root,folders[1],job.plugins,declared,parsed,a)
    }
    if failed:=import_libraries_make(job.compiler,made[:]);failed!="" {
        job.result.text=fmt.aprintf("%s could not be made from its module definition",failed,allocator=a)
        return .Write_Failed
    }
    return .None
}

// Publishes the library the shared cache has for a part, with its stamp.
// False when it has none or it cannot be published: the part is compiled.
@(private)
job_plugin_restore :: proc(job:^Job,index:int) -> bool {
    lib:=&job.plugins[index]
    if !plugin_cache_take(job.engine_root,lib,job.plugin_hashes[index]) {return false}
    job_plugin_stamp(job,index)
    job.plugin_published[index]=true
    job.result.plugins_built+=1
    job.result.plugins_restored+=1
    return true
}

// What the job compiles of a library of a plugin is named after the job and
// the index of the library, not its file: a relink rewrites every
// "<family>-<hash>" of the command it runs again (link_command_rename), and
// the folder of the objects is in it.
@(private)
job_plugin_name :: proc(job:^Job,index:int) -> string {
    return fmt.tprintf("%s-p%d",job.prefix,index)
}

// Where a library a program has loaded goes when the job publishes another in
// its place, removed once it is free (job_files_remove).
@(private)
job_plugin_retired :: proc(job:^Job,lib:^Plugin_Library) -> string {
    return project.path(job.work,fmt.tprintf("%s-%s.old",job.prefix,lib.file),allocator=context.temp_allocator)
}

@(private)
job_plugin_stamp :: proc(job:^Job,index:int) {
    lib:=&job.plugins[index]
    if os.write_entire_file(lib.stamp,fmt.tprintf("%x %s",job.plugin_hashes[index],lib.library))!=nil {_=os.remove(lib.stamp)}
    plugin_library_retire(job.root,lib)
}

// Starts the compiles of the plugin libraries whose dependencies stand, up to
// plugin_limit at once, and then the target: once they all stand, or with
// them when it links against import libraries made ahead (a build).
@(private)
job_schedule :: proc(job:^Job) -> ^Job {
    if job.result.status!=.Running {return job}
    job_plugins_start(job)
    if job.result.status!=.Running || len(job.plugin_queue)>0 {return job}
    if !job.project_started && (len(job.compiles)==0 || IMPORT_LIBRARIES_AHEAD && job.action==.Build) {
        job.project_started=true
        return job_project_start(job)
    }
    // It found that it stands while plugin libraries were compiling: it ends with them.
    if job.project_stands && len(job.compiles)==0 {return job_project_start(job)}
    return job
}

// The plugins come dependencies first: with nothing running, the first queued
// has every library it links against.
@(private)
job_plugins_start :: proc(job:^Job) {
    for i:=0;i<len(job.plugin_queue); {
        index:=job.plugin_queue[i]
        compiling,linking:=0,0
        for &compile in job.compiles {
            if compile.relink {linking+=1} else {compiling+=1}
        }
        room:=linking<job.link_limit if job.plugin_relink[index] else compiling<job.plugin_limit
        if len(job.compiles)>0 && (!room || !job_plugin_ready(job,index)) {
            i+=1
            continue
        }
        ordered_remove(&job.plugin_queue,i)
        if !job_plugin_spawn(job,index) {return}
    }
}

// Whether every library a plugin library links against is published, or
// what it links against was made ahead.
@(private)
job_plugin_ready :: proc(job:^Job,index:int) -> bool {
    when IMPORT_LIBRARIES_AHEAD {return true}
    lib:=&job.plugins[index]
    for &other,i in job.plugins {
        if i==index || job.plugin_published[i] {continue}
        needs:=lib.project_needs if other.project else lib.needs
        for path in other.packages {
            if slice.contains(needs,path) {return false}
        }
    }
    return true
}

@(private)
job_plugin_spawn :: proc(job:^Job,index:int) -> bool {
    lib:=&job.plugins[index]
    a:=virtual.arena_allocator(&job.arena)
    if os.make_directory_all(job.work)!=nil && !os.is_dir(job.work) {
        job_fail(job,.Write_Failed)
        return false
    }
    name:=job_plugin_name(job,index)
    streams:=[2]string{
        project.path(job.work,fmt.tprintf("%s.err",name),allocator=a),
        project.path(job.work,fmt.tprintf("%s.out",name),allocator=a),
    }
    // What it compiles to is what the last compile left but for the names
    // of what it links against: it links that again.
    if job.plugin_relink[index] {
        if record,ok:=link_record_read(plugin_link_file(lib),a);ok && link_record_stands(record,job.plugin_compile_hashes[index]) {
            compile:=Compile{library=index,staged=link_staged(record.folder,a),folder=record.folder,relink=true,streams=streams}
            _=os.remove(compile.staged)
            when ODIN_OS==.Windows {_=os.remove(plugin_staged_pdb(compile.staged,lib.library))}
            command:=link_command_args(link_command_rename(record.command,job_link_names(job),context.temp_allocator),context.temp_allocator)
            return job_spawn(job,compile,command)
        }
        job.plugin_relink[index]=false
    }
    folder:=project.path(objects_root(job.root,context.temp_allocator),name,allocator=a)
    if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {
        job_fail(job,.Write_Failed)
        return false
    }
    compile:=Compile{library=index,staged=link_staged(folder,a),folder=folder,streams=streams}
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,..plugin_command(lib,job.compiler,job.engine_root,job.engine_decl,compile.staged,job.plugin_flags,context.temp_allocator))
    keep:=LINK_KEEP_FLAGS
    append(&command,..keep[:])
    return job_spawn(job,compile,command[:])
}

// The name of now of every plugin library of the job, by its family: what
// the command of a linker that ran before names otherwise.
@(private)
job_link_names :: proc(job:^Job) -> map[string]string {
    names:=make(map[string]string,context.temp_allocator)
    for &lib in job.plugins {
        if lib.file!="" {names[lib.family]=lib.file}
    }
    return names
}

// Runs a compiler of the job.
@(private)
job_spawn :: proc(job:^Job,compile:Compile,command:[]string) -> bool {
    if job.started=={} {job.started=time.now()}
    running:=compile
    overlay:=""
    if job.cross.folder!="" {
        overlay=os.dir(job.compiler) if project.engine_installed(job.engine_root) else
            project.path(job.cross.folder,"odin",allocator=context.temp_allocator)
    }
    env:=child_environment(job.engine_root,context.temp_allocator,odin_root=overlay)
    if !compile_start(&running,job.engine_root,command,env) {
        job_fail(job,.Compiler_Failed)
        return false
    }
    append(&job.compiles,running)
    return true
}

// The shared compile record identifies a candidate to copy. Each destination
// certifies only its own executable, without recording an absolute path.
@(private)
game_stamp :: proc(binary:string,hash:u64) -> string {
    info,error:=os.stat(binary,context.temp_allocator)
    if error!=nil || info.type!=.Regular {return ""}
    return fmt.tprintf("%x %d %d %s",hash,info.size,time.to_unix_nanoseconds(info.modification_time),os.base(binary))
}

@(private)
game_current :: proc(binary:string,hash:u64) -> bool {
    expected:=game_stamp(binary,hash)
    if expected=="" {return false}
    file:=project.cache_path(os.dir(binary),"game.stamp",allocator=context.temp_allocator)
    data,error:=serial.file_read(file,context.temp_allocator,limit=i64(len(expected)))
    return error==.None && string(data)==expected
}

@(private)
game_stamp_write :: proc(binary:string,hash:u64) {
    file:=project.cache_path(os.dir(binary),"game.stamp",allocator=context.temp_allocator)
    stamp:=game_stamp(binary,hash)
    if stamp=="" || base.make_directory_all(os.dir(file))!=nil ||
       serial.file_write_atomic(file,transmute([]u8)stamp)!=.None {_=os.remove(file)}
}

// The library of the project, unless what its last build read is as it was.
@(private)
job_project_start :: proc(job:^Job) -> ^Job {
    if job.action!=.Build {return job_probe_start(job)}
    if !job.force {
        masked:u64
        listed:bool
        if saved,built,stamped:=stamp_read(job.stamp_file);stamped {
            sources:[]string
            if sources,listed=dependencies_read(job.sources_file,context.temp_allocator);listed {
                current,_:=fingerprint(job.engine_root,job.compiler,job_build_flags(job),sources,masked=job.masked,masked_hash=&masked,project_folder=job.root,against=job.against)
                present:=game_current(job.published,current) if job.target==.Game else current==saved && os.is_file(job.published)
                if job.target==.Game && !present && current==saved && built!="" &&
                   !project.path_same(built,job.published) && game_current(built,current) &&
                   base.make_directory_all(os.dir(job.published))==nil && cached_binary_publish(job.published,built) {
                    game_stamp_write(job.published,current)
                    return job_target_done(job,.Built)
                }
                if present && len(job.compiles)>0 {
                    job.project_stands=true
                    return job
                }
                if present {
                    job.project_stands=false
                    return job_target_done(job,.Up_To_Date)
                }
            }
        }
        // Another folder built it from the same sources: the library is
        // copied, once the plugin libraries it links stand.
        if entry,found:=target_cache_find(job);found {
            if len(job.compiles)>0 {
                job.project_stands=true
                return job
            }
            if target_cache_take(job,entry) {
                job.project_stands=false
                job.result.restored=true
                job.compiled_status=.Built
                job.started=time.now()
                job_files_remove(job)
                return job_target_done(job,.Built)
            }
        }
        job.project_stands=false
        // The objects still match the declarations the generated world uses.
        if listed && job.target!=.Game && !job.compiled {
            if record,ok:=link_record_read(job.link_file,virtual.arena_allocator(&job.arena));ok && link_record_stands(record,masked) {
                a:=virtual.arena_allocator(&job.arena)
                compile:=Compile{library=-1,staged=link_staged(record.folder,a),folder=record.folder,relink=true,streams=job.stream_files}
                _=os.remove(compile.staged)
                command:=link_command_args(link_command_rename(record.command,job_link_names(job),context.temp_allocator),context.temp_allocator)
                job.started=time.now()
                job_spawn(job,compile,command)
                return job
            }
        }
    }
    folder:=os.dir(job.staged)
    if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {return job_fail(job,.Write_Failed)}
    compile:=Compile{library=-1,staged=job.staged,streams=job.stream_files}
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,job.compiler)
    append(&command,..job.flags)
    // A library keeps its objects, to be linked again (relink.odin).
    if job.target!=.Game {
        a:=virtual.arena_allocator(&job.arena)
        compile.folder=project.path(objects_root(job.root,context.temp_allocator),job.prefix,allocator=a)
        if os.make_directory_all(compile.folder)!=nil && !os.is_dir(compile.folder) {return job_fail(job,.Write_Failed)}
        compile.staged=link_staged(compile.folder,a)
        keep:=LINK_KEEP_FLAGS
        append(&command,..keep[:])
    }
    output:=compile.staged
    if job.objects!="" {
        output=project.path(job.objects,"game.o",allocator=context.temp_allocator)
        compile.staged=""
    }
    append(&command,fmt.tprintf("-out:%s",output),"-json-errors","-export-dependencies:json",fmt.tprintf("-export-dependencies-file:%s",job.sources_staged))
    // What is saved from here on is not what this job builds.
    job.started=time.now()
    job_spawn(job,compile,command[:])
    return job
}

// The compiler that checks the target, or the test executable of a package
// built against what the target links.
@(private)
job_probe_start :: proc(job:^Job) -> ^Job {
    if os.make_directory_all(job.work)!=nil && !os.is_dir(job.work) {return job_fail(job,.Write_Failed)}
    if job.action==.Test || job.action==.Program {return job_test_start(job)}
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,job.compiler,"check",job.package_folder if job.package_folder!="" else job.flags[1])
    // What only a build reads, odin check refuses.
    for flag in probe_flags(job) {
        if flag=="-use-separate-modules" || strings.has_prefix(flag,"-o:") || strings.has_prefix(flag,"-extra-linker-flags:") {continue}
        append(&command,flag)
    }
    // The library has no main of its own; a package checked alone has its main.
    if job.package_folder=="" {append(&command,"-no-entry-point")}
    append(&command,"-json-errors")
    job.started=time.now()
    job_spawn(job,{library=-1,streams=job.stream_files},command[:])
    return job
}

// Plans the test executable of the package with the flags of the target, in
// <project>/.mirai/build/tests, or the executable of a Program in
// <project>/.mirai/build/programs, and starts its compiler unless it stands.
@(private)
job_test_start :: proc(job:^Job) -> ^Job {
    a:=virtual.arena_allocator(&job.arena)
    program:=job.action==.Program
    folder:=project_programs_folder(job.root,context.temp_allocator) if program else project_tests_folder(job.root,context.temp_allocator)
    executable:=test_executable(folder,job.root,job.package_folder,a)
    job.test_build=test_build_plan(job.engine_root,job.compiler,job.package_folder,executable,probe_flags(job),a,tests=!program)
    job.started=time.now()
    job.testing=true
    // Linking the tool needs the same transitive engine and plugin dependencies as running it.
    if !test_build_start(&job.test_build,program_environment(job,context.temp_allocator)) {
        job.result.text=job.test_build.said
        return job_fail(job,.Compiler_Failed)
    }
    return job
}

// The flags of the target for a check or a test build, which read the code
// of the project itself, tests included, and not the declarations of its libraries.
@(private)
probe_flags :: proc(job:^Job) -> []string {
    flags:=make([dynamic]string,context.temp_allocator)
    for flag in job.flags[2:] {
        if flag=="-build-mode:dll" {continue}
        append(&flags,fmt.tprintf("-collection:project=%s",job.root) if strings.has_prefix(flag,"-collection:project=") else flag)
    }
    return flags[:]
}

// Follows the compiler of the test executable and then its run.
@(private)
job_test_advance :: proc(job:^Job,wait:bool) {
    a:=virtual.arena_allocator(&job.arena)
    b:=&job.test_build
    if !job.test_run.running && !job.test_run.exited {
        if !test_build_poll(b,WAIT_STEP if wait else 0) {return}
        job.result.diagnostics,job.result.text=b.diagnostics,b.said
        if b.failure!=.None {
            job_fail(job,b.failure)
            return
        }
        job.result.tests.compiled=true
        if job.action==.Program {
            job.result.output=b.executable
            job.result.status=.Up_To_Date if len(b.command)==0 else .Built
            job_files_remove(job)
            job_done(job)
            return
        }
        environment:=program_environment(job,context.temp_allocator)
        if !test_run_start(&job.test_run,b,job.package_folder,job.test,environment,a) {
            job.result.text=strings.join(job.test_run.lines[:],"\n",a)
            job_fail(job,.Tests)
        }
        return
    }
    if !test_run_poll(&job.test_run,WAIT_STEP if wait else 0) {return}
    ok:bool
    job.result.tests,ok=test_run_report(&job.test_run,a)
    job.result.text=strings.join(job.test_run.lines[:],"\n",a)
    if !ok {
        job_fail(job,.Tests)
        return
    }
    job.result.status=.Built
    job_files_remove(job)
    job_done(job)
}

// The environment an executable a Test or a Program job built runs with: it
// finds the binaries of the engine and the plugin libraries it links.
program_environment :: proc(job:^Job,allocator:=context.allocator) -> []string {
    return child_environment(job.engine_root,allocator,{job.engine_folder,plugins_libraries_folder(job.root,context.temp_allocator)})
}

// Takes what the compiler of a check left.
@(private)
job_probe_finish :: proc(job:^Job,compile:^Compile,exit_code:int) {
    failure:Failure
    job.result.diagnostics,job.result.text,failure,_=compile_end(compile,exit_code,virtual.arena_allocator(&job.arena))
    if failure!=.None {
        job_fail(job,failure)
        return
    }
    if !job_asset_refs_check(job) {return}
    job.result.status=.Built
    job_files_remove(job)
    job_done(job)
}

// Takes what the compile of a plugin library left: its diagnostics, pointed
// at the sources, or the library in place with its stamp.
@(private)
job_plugin_finish :: proc(job:^Job,compile:Compile,exit_code:int) {
    compile:=compile
    a:=virtual.arena_allocator(&job.arena)
    lib:=&job.plugins[compile.library]
    diagnostics,text,failure,output:=compile_end(&compile,exit_code,a,links=true)
    job.result.diagnostics=diagnostics
    for &diagnostic in job.result.diagnostics {
        if strings.has_prefix(diagnostic.file,lib.stage) {diagnostic.file=project.path(lib.root,diagnostic.file[len(lib.stage):],allocator=a)}
    }
    if failure!=.None && compile.relink {
        // The objects do not link again: it compiles.
        job.result.diagnostics=nil
        job.plugin_relink[compile.library]=false
        link_record_remove(plugin_link_file(lib))
        inject_at(&job.plugin_queue,0,compile.library)
        return
    }
    if failure!=.None {
        remove_later({compile.folder})
        job.result.text=text
        job_fail(job,failure)
        return
    }
    job.result.diagnostics=nil
    retired:=job_plugin_retired(job,lib)
    published:bool
    when ODIN_OS==.Windows {
        published=publish_with_pdb(compile.staged,lib.library,plugin_staged_pdb(compile.staged,lib.library),
            binary_pdb(lib.library),retired)
    } else {
        published=publish(compile.staged,lib.library,retired)
    }
    if !published {
        job_fail(job,.Output_Locked)
        return
    }
    if compile.relink {
        job.result.plugins_relinked+=1
    } else if command,found:=link_command_find(output);found {
        link_folder_trim(compile.folder)
        link_record_write(plugin_link_file(lib),{hash=job.plugin_compile_hashes[compile.library],folder=compile.folder,command=command})
    } else {
        remove_later({compile.folder})
        link_record_remove(plugin_link_file(lib))
    }
    job_plugin_stamp(job,compile.library)
    job.plugin_published[compile.library]=true
    // What links again goes to the shared cache with the library it was
    // compiled as: linking it again takes less than storing it. Not a
    // library of the project: a folder that took the one before from the
    // cache has no objects to link, and would compile it.
    if job.plugin_cache && (!compile.relink || lib.project) {
        plugin_cache_store(job.engine_root,lib,job.plugin_hashes[compile.library])
        job.plugin_stored=true
    }
    job.result.plugins_built+=1
}

// Takes what every compiler that ended left and starts what may start then.
// wait: blocks until one ends. True once the job is over.
@(private)
job_advance :: proc(job:^Job,wait:bool) -> bool {
    if job.result.status!=.Running {return true}
    if job.testing {
        job_test_advance(job,wait)
        return job.result.status!=.Running
    }
    timeout:time.Duration
    if wait {timeout=len(job.compiles)==1?os.TIMEOUT_INFINITE:WAIT_STEP}
    for i:=0;i<len(job.compiles) && job.result.status==.Running; {
        // The target is taken once the plugin libraries are: it is published after them.
        if job.compiles[i].library<0 && len(job.compiles)>1 {
            i+=1
            continue
        }
        state,error:=subprocess.wait(&job.compiles[i].process,timeout)
        timeout=0
        if !state.exited {
            if general,is_general:=error.(os.General_Error);is_general && general==.Timeout {
                i+=1
                continue
            }
            job_fail(job,.Compiler_Failed)
            break
        }
        compile:=job.compiles[i]
        ordered_remove(&job.compiles,i)
        if compile.library<0 && job.action!=.Build {job_probe_finish(job,&compile,state.exit_code)}
        else if compile.library<0 {job_finish(job,&compile,state.exit_code)}
        else {job_plugin_finish(job,compile,state.exit_code)}
    }
    job_schedule(job)
    return job.result.status!=.Running
}

// Where a build of the target leaves its output: the library, or the
// executable of the game, or of its dedicated server, in the folder asked for.
target_output :: proc(p:^project.Project,target:Target,output:string,a:runtime.Allocator,server:=false) -> string {
    if target!=.Game {
        names:=TARGET_NAMES
        return project.project_library(p.root,names[target],a)
    }
    folder:=output!=""?project.path_absolute(output,context.temp_allocator):project.path(project.folder_path(p.root,.Generated,context.temp_allocator),server?"server":"game",allocator=context.temp_allocator)
    buffer:[len(project.Name)]u8
    file:=strings.concatenate({project.executable_name(&p.manifest,buffer[:]),project.EXECUTABLE_SUFFIX},context.temp_allocator)
    return project.path(folder,file,allocator=a)
}

// What the compiler is given for a target besides where it writes: what
// identifies the build next to its sources.
@(private)
target_flags :: proc(p:^project.Project,target:Target,extra:[]string,a:runtime.Allocator,dev:=false,engine:=Engine_Mode.Dev,cross:=Cross_Game{}) -> []string {
    flags:=make([dynamic]string,a)
    append(&flags,"build",generated_folder(p.root,target,a))
    // A library sees the engine through its declarations; the game, whole.
    mirai:=target==.Game?p.engine_root:project_engine(p,engine,context.temp_allocator).decl
    append(&flags,fmt.aprintf("-collection:mirai=%s",mirai,allocator=a),fmt.aprintf("-collection:project=%s",p.root if target==.Game else project_decl(p.root,plugins_mode(p,dev),context.temp_allocator),allocator=a))
    // A library sees the engine's plugins through the declarations of their libraries; the game, whole.
    plugins:=target==.Game?project.path(p.engine_root,"plugins",allocator=context.temp_allocator):plugins_decl(p.root,plugins_mode(p,dev),context.temp_allocator)
    append(&flags,fmt.aprintf("-collection:plugins=%s",plugins,allocator=a))
    generated:=generated_flags(p.root,a)
    append(&flags,..generated[:])
    if target==.Game {
        append(&flags,dev?"-o:minimal":"-o:speed")
    } else {
        append(&flags,"-build-mode:dll")
        // The libraries of the engine's plugins.
        when ODIN_OS==.Linux {linker_flags_append(&flags,fmt.tprintf("-Wl,-rpath,$ORIGIN/%s %s",project.PLUGIN_LIBRARIES,LIBRARY_OWN_RUNTIME),a)}
        else when ODIN_OS==.Darwin {linker_flags_append(&flags,fmt.tprintf("-Wl,-rpath,@loader_path/%s %s",project.PLUGIN_LIBRARIES,LIBRARY_OWN_RUNTIME),a)}
        library_optimization_append(&flags,p,dev)
    }
    for define in manifest_defines(&p.manifest,context.temp_allocator) {append(&flags,fmt.aprintf("-define:%s",define,allocator=a))}
    if cross.folder=="" {platform_flags(p.engine_root,&flags,target==.Game,a)}
    else {
        // A single object keeps the link command below the Windows command line limit.
        single:=!dev || ODIN_OS==.Windows
        append(&flags,"-build-mode:obj",single?"-use-single-module":"-use-separate-modules")
        switch cross.target {
        case .Linux_X86_64: append(&flags,"-target:linux_amd64")
        case .Windows_X86_64: append(&flags,"-target:windows_amd64")
        case .Darwin_Arm64: append(&flags,"-target:darwin_arm64","-minimum-os-version:13.0")
        }
    }
    environment_flags(&flags,a)
    for flag in extra {append(&flags,strings.clone(flag,a))}
    return flags[:]
}

Target_State :: enum u8 {
    Missing, // it has no output
    Stale,   // a build would compile: the project generates another root, or something the last build read changed
    Current,
}

// What job_start would find of a target, without writing anything: the game
// is the one of the default folder. dev and engine as in Desc. parsed: what
// the caller read already, and keeps what this reads; nil: read here alone.
// What the last build read is hashed before the packages are parsed: an edit
// tells it is stale without parsing.
target_state :: proc(p:^project.Project,target:Target,compiler:="",dev:=false,engine:=Engine_Mode.Dev,parsed:^Parsed=nil) -> Target_State {
    temp:=context.temp_allocator
    published:=target_output(p,target,"",temp)
    if !os.is_file(published) {return .Missing}
    names:=TARGET_NAMES
    found:=compiler
    if found=="" {
        located:bool
        if found,located=compiler_find(p.engine_root,temp);!located {return .Stale}
    }
    work:=project.path(project.folder_path(p.root,.Generated,temp),"build",allocator=temp)
    saved,_,stamped:=stamp_read(project.path(work,fmt.tprintf("%s.stamp",names[target]),allocator=temp))
    sources,listed:=dependencies_read(project.path(work,fmt.tprintf("%s.sources.json",names[target]),allocator=temp),temp)
    if !stamped || !listed {return .Stale}
    hash,_:=fingerprint(p.engine_root,slashes(found,temp),target_flags(p,target,nil,temp,dev,engine),sources,project_folder=p.root)
    if target==.Game {
        if !game_current(published,hash) {return .Stale}
    } else if hash!=saved {return .Stale}
    local:Parsed
    parsed:=parsed
    if parsed==nil {
        local=parsed_make(temp)
        parsed=&local
    }
    world_names:=[Target]string{.Editor="editor_world",.Game="shipped_world"}
    gen:=generated_root(p.root,temp)
    world_text,_:=os.read_entire_file(project.path(gen,world_names[target],"world.odin",allocator=temp),temp)
    main_text,_:=os.read_entire_file(project.path(gen,names[target],"main.odin",allocator=temp),temp)
    if strings.concatenate({string(world_text),string(main_text)},temp)!=generate(p,target,temp,parsed) {return .Stale}
    if target==.Editor && !plugins_current(p,slashes(found,temp),dev,engine,parsed) {return .Stale}
    return .Current
}

// True once the job is over: job.result has how. Does not block.
job_poll :: proc(job:^Job) -> bool {
    return job_advance(job,false)
}

// Blocks until the job is over.
job_wait :: proc(job:^Job) -> ^Result {
    for !job_advance(job,true) {}
    return &job.result
}

// Stops the children of a running job. What the target had built stands.
job_cancel :: proc(job:^Job) {
    if job.result.status!=.Running {return}
    job_fail(job,.Cancelled)
}

job_destroy :: proc(job:^Job) {
    if job==nil {return}
    job_cancel(job)
    virtual.arena_destroy(&job.arena)
    free(job,job.allocator)
}

// The whole build of a target, waiting for the compiler.
job_run :: proc(desc:Desc) -> ^Job {
    job:=job_start(desc)
    job_wait(job)
    return job
}

@(private)
job_target_done :: proc(job:^Job,compiled:Status) -> ^Job {
    if !job_asset_refs_check(job) {return job}
    if job.target==.Game {
        job.cook.keys=project.cache_path(os.dir(job.published),"game.cook",allocator=virtual.arena_allocator(&job.arena))
        if failure:=job_ship(job);failure!=.None {return job_fail(job,failure)}
    }
    job.result.status=compiled
    return job_done(job)
}

@(private)
job_done :: proc(job:^Job) -> ^Job {
    if job.plugin_stored {
        plugin_cache_trim(job.engine_root)
        job.plugin_stored=false
    }
    job.result.seconds=time.duration_seconds(time.tick_since(job.tick))
    return job
}

// A job that fails leaves no compiler running.
@(private)
job_fail :: proc(job:^Job,failure:Failure) -> ^Job {
    job.result.status,job.result.failure=.Failed,failure
    for &compile in job.compiles {
        subprocess.release(&compile.process)
    }
    clear(&job.compiles)
    test_build_cancel(&job.test_build)
    test_run_cancel(&job.test_run)
    job_files_remove(job)
    return job_done(job)
}

// Removes what the job left in the work folder. The debug information of
// what it built stays, under the name the output refers to it by, until a
// later job builds the target again: only a job that built removes what
// other jobs of the target left, once it is old and the process its name
// carries ended. A replaced output goes as soon as nothing has it loaded.
@(private)
job_files_remove :: proc(job:^Job) {
    if !os.is_dir(job.work) {return}
    entries,error:=os.read_all_directory_by_path(job.work,context.temp_allocator)
    if error!=nil {return}
    names:=TARGET_NAMES
    name:=names[job.target]
    if job.cross.folder!="" {name=fmt.tprintf("%s_%s",name,os.base(job.cross.folder))}
    target:=strings.concatenate({name,"-"},context.temp_allocator)
    built:=job.result.status==.Built || job.compiled_status==.Built
    for entry in entries {
        if !strings.has_prefix(entry.name,target) {continue}
        remove:bool
        debug:=strings.has_suffix(entry.name,".pdb") || strings.has_suffix(entry.name,".dSYM")
        if strings.has_prefix(entry.name,job.prefix) {
            remove=!built || !debug
        } else {
            stale:=built && time.diff(entry.modification_time,job.started)>STALE_AFTER
            remove=strings.has_suffix(entry.name,".old") || stale && (debug || !subprocess.process_alive(job_file_pid(entry.name[len(target):])))
        }
        if !remove {continue}
        if entry.type==.Directory {_=os.remove_all(entry.fullpath)}
        else {_=os.remove(entry.fullpath)}
    }
}

// The process of the job that named a file "<hex>-<pid>..." after its target; 0 when none.
@(private)
job_file_pid :: proc(name:string) -> int {
    dash:=strings.index_byte(name,'-')
    if dash<0 {return 0}
    digits:=name[dash+1:]
    end:=0
    for end<len(digits) && digits[end]>='0' && digits[end]<='9' {end+=1}
    pid,_:=strconv.parse_int(digits[:end],10)
    return pid
}

@(private)
job_finish :: proc(job:^Job,compile:^Compile,exit_code:int) {
    a:=virtual.arena_allocator(&job.arena)
    failure:Failure
    output:string
    job.result.diagnostics,job.result.text,failure,output=compile_end(compile,exit_code,a,links=true)
    if failure!=.None && compile.relink {
        // The objects do not link again: it compiles.
        job.result.diagnostics,job.result.text=nil,""
        job.compiled=true
        link_record_remove(job.link_file)
        job_project_start(job)
        return
    }
    if failure!=.None {
        if compile.folder!="" {remove_later({compile.folder})}
        if job.cross.folder!="" && compile.staged!="" {
            job.result.text=fmt.aprintf("%s\nPortable link failed for %v. If the game needs "+
                "additional native libraries or frameworks, build on that OS without --target "+
                "and publish with --shipped.",job.result.text,job.cross.target,allocator=a)
        }
        job_fail(job,failure)
        return
    }
    if job.objects!="" && compile.staged=="" {
        if !cross_link(job) {job_fail(job,.Compiler_Failed)}
        return
    }
    sources,_:=dependencies_read(compile.relink?job.sources_file:job.sources_staged,context.temp_allocator)
    if job.target==.Game {
        if job.result.engine_time=engine_time_packages(sources,job.root,job.engine_root,job.development[:],a);len(job.result.engine_time)>0 {
            job_fail(job,.Engine_Time_Code)
            return
        }
    }
    folder:=job.published[:strings.last_index_byte(job.published,'/')]
    if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {
        job_fail(job,.Output_Locked)
        return
    }
    // The previous one, which a program may have loaded, is removed once it is free (job_files_remove).
    retired:=project.path(job.work,fmt.tprintf("%s.old",job.prefix),allocator=context.temp_allocator)
    masked:u64
    published,stamped:=publish_and_stamp(compile.staged,job.published,retired,sources,{file=job.stamp_file,sources_file=job.sources_file,sources_staged="" if compile.relink else job.sources_staged,root=job.engine_root,compiler=job.compiler,project=job.root,flags=job_build_flags(job),started=job.started,masked=job.masked,masked_hash=&masked,against=job.against})
    if !published {
        job_fail(job,.Output_Locked)
        return
    }
    job.result.relinked=compile.relink
    if compile.folder!="" && !compile.relink {
        command,found:=link_command_find(output)
        if stamped && found {
            link_folder_trim(compile.folder)
            link_record_write(job.link_file,{hash=masked,folder=compile.folder,command=command})
        } else {
            remove_later({compile.folder})
            link_record_remove(job.link_file)
        }
    }
    // What another folder with these sources takes instead of building.
    if hash,_,read:=stamp_read(job.stamp_file);stamped && read {
        if job.target==.Game {game_stamp_write(job.published,hash)}
        else {target_cache_store(job,hash,sources)}
    }
    job.compiled_status=.Built
    job_files_remove(job)
    objects_sweep(job.root,link_records(job.root))
    job_target_done(job,.Built)
}

// The record of the last compile of the library of a target (Link_Record):
// written when its sources or the declarations it uses change, not on relink.
target_link_file :: proc(root:string,target:Target,allocator:=context.allocator) -> string {
    names:=TARGET_NAMES
    return project.path(project.folder_path(root,.Generated,context.temp_allocator),"build",fmt.tprintf("%s.link",names[target]),allocator=allocator)
}

// What the stamp of the last build of a target says: what a program that
// loaded its output compares to tell whether it has the last one. "" without one.
target_stamp_of :: proc(root:string,target:Target,allocator:=context.allocator) -> string {
    names:=TARGET_NAMES
    file:=project.path(project.folder_path(root,.Generated,context.temp_allocator),"build",fmt.tprintf("%s.stamp",names[target]),allocator=context.temp_allocator)
    data,error:=os.read_entire_file(file,context.temp_allocator)
    if error!=nil {return ""}
    return strings.clone(strings.trim_space(string(data)),allocator)
}

// The fingerprint of the last build and where it left its output.
@(private)
stamp_read :: proc(file:string) -> (hash:u64,output:string,ok:bool) {
    data,error:=os.read_entire_file(file,context.temp_allocator)
    if error!=nil {return 0,"",false}
    text:=strings.trim_space(string(data))
    hex:=text
    if cut:=strings.index_byte(text,' ');cut>0 {hex,output=text[:cut],text[cut+1:]}
    hash,ok=strconv.parse_u64_of_base(hex,16)
    return
}

