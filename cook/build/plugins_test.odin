package build

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:cook/cache"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/subprocess"
import "mirai:store"

@(test)
parallel_plugin_compiles_share_the_cores :: proc(t:^testing.T) {
    flags:=[]string{"-use-separate-modules","-thread-count:4"}
    cases:=[]struct{cores,compiling,threads:int}{
        {8,68,1},{8,2,4},{8,1,0},{8,0,0},{1,8,0},
    }
    for c in cases {
        room:=Compile_Room{cores=c.cores,physical=c.cores}
        testing.expect_value(t,plugin_compiler_threads(flags[:1],room,c.compiling),c.threads)
        testing.expect_value(t,plugin_compiler_threads(flags,room,c.compiling),0)
        testing.expect_value(t,plugin_compiler_threads(nil,room,c.compiling),0)
        room.alone=true
        testing.expect_value(t,plugin_compiler_threads(flags[:1],room,c.compiling),0)
    }
    for limit in ([2]string{"","2"}) {
        job:=Job{room=compile_room_of(limit,limit!="",16,8<<30),plugin_flags=flags[:1]}
        job.plugin_queue=make([dynamic]int,context.temp_allocator)
        job.plugin_relink=make([]bool,32,context.temp_allocator)
        job.plugin_retried=make([]bool,32,context.temp_allocator)
        job.plugin_charge=make([]i64,32,context.temp_allocator)
        for &charge,i in job.plugin_charge {charge=2<<30;append(&job.plugin_queue,i)}
        held:=make([dynamic]Compile_Held,context.temp_allocator)
        batch,threads:=job_plugin_batch(&job,&held,0,8<<30)
        count:=3 if limit=="" else 2
        testing.expect_value(t,len(batch),count)
        testing.expect_value(t,len(job.plugin_queue),32-count)
        testing.expect_value(t,threads,16/count)
    }
}

@(test)
an_empty_project_prepares_its_declaration_collections :: proc(t:^testing.T) {
    root:=base.test_folder(t,"empty-declarations")
    if root=="" {return}
    p:=project.Project{root=root,engine_root=root}
    job:Job
    _=virtual.arena_init_growing(&job.arena)
    defer virtual.arena_destroy(&job.arena)
    if !testing.expect_value(t,job_plugins_plan(&job,&p,{target=.Editor,dev=true}),Failure.None) {
        return
    }
    testing.expect(t,os.is_dir(project_decl(root,"minimal",context.temp_allocator)))
    testing.expect(t,os.is_dir(plugins_decl(root,"minimal",context.temp_allocator)))
}

// The demo's engine plugins build one library per part: the runtime parts in
// the order of the plugins, dependencies first, then the editor parts for the
// editor; each compiles against the parts of its plugin and of those it
// depends on.
@(test)
plugin_libraries_follow_the_parts_and_their_dependencies :: proc(t:^testing.T) {
    root:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    p,error:=project.open(project.path(root,"demo",allocator=context.temp_allocator),root,context.temp_allocator)
    if !testing.expectf(t,error.code==.None,"the demo opens: %v",error) {return}
    editor:=plugin_libraries(&p,true,context.temp_allocator)
    index_of :: proc(list:[]Plugin_Library,path:string) -> int {
        for lib,i in list {if lib.path==path {return i}}
        return -1
    }
    animation,ragdoll:=index_of(editor,"animation/runtime"),index_of(editor,"ragdoll/runtime")
    previews:=index_of(editor,"previews/editor")
    if !testing.expect(t,animation>=0 && ragdoll>=0 && previews>=0) {return}
    testing.expect(t,animation<ragdoll,"a dependency builds first")
    testing.expect(t,slice.contains(editor[ragdoll].needs,"animation/runtime"))
    testing.expect(t,slice.contains(editor[previews].needs,"animation/runtime") && slice.contains(editor[previews].needs,"animation/editor"))
    testing.expect(t,slice.contains(editor[index_of(editor,"terrain/editor")].needs,"terrain/runtime"),"an editor part compiles against its runtime")
    runtime_parts:=0
    for lib in editor {
        if lib.part==.Runtime && !lib.project {runtime_parts+=1}
    }
    for lib,i in editor {
        if lib.part==.Editor {testing.expectf(t,i>=runtime_parts,"%s builds after every runtime part",lib.path)}
    }
    testing.expect(t,index_of(editor,"ui_inspector/editor")>=0)
    // The game of the demo is a library of its own, after the engine plugins it may use.
    game:=editor[len(editor)-1]
    testing.expect(t,game.project && game.path=="game" && slice.contains(game.needs,"animation/runtime") && !slice.contains(game.needs,"previews/editor"),"the game compiles against the runtime parts")
    testing.expect(t,plugins_mode(&p,true)=="minimal" && plugins_mode(&p,false)=="speed")
    // Optimized, a library of a plugin or of the project is one module, as the
    // game that ships compiles it; unoptimized, one module per package. In dev
    // the generated world is not optimized at all.
    cases:=[]struct{optimization:project.Optimization,dev:bool,level,world:string,split:bool}{
        {.Speed,true,"-o:minimal","-o:none",true},
        {.Minimal,false,"-o:minimal","-o:minimal",true},
        {.None,false,"-o:none","-o:none",true},
        {.Size,false,"-o:size","-o:size",false},
        {.Speed,false,"-o:speed","-o:speed",false},
        {.Aggressive,false,"-o:aggressive","-o:aggressive",false},
    }
    for c in cases {
        p.manifest.build.optimization=c.optimization
        libraries:=[?]struct{flags:[]string,level:string}{
            {plugin_flags(&p,c.dev,context.temp_allocator),c.level},
            {target_flags(&p,.Editor,nil,context.temp_allocator,c.dev),c.world},
        }
        for library,i in libraries {
            flags:=library.flags
            testing.expectf(t,slice.contains(flags,library.level) && slice.contains(flags,"-use-separate-modules")==c.split,"library %d at %v (dev %v): %v",i,c.optimization,c.dev,flags)
        }
    }
}

// A plugin library is built from the same things in every project of an
// engine: with the same flags they share it through the cache, and those a
// package of the engine brings serve any of them.
@(test)
a_plugin_library_is_the_same_in_every_project :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=slashes(project.path_absolute(#directory+"../.."),context.temp_allocator)
    engine:=Engine_Paths{stamp=project.path(root,".mirai","engine","none",ENGINE_STAMP)}
    // Whatever order each project names its plugins in: spawn_physics links against two.
    Case :: struct {manifests:[2]string,library:string}
    cases:=[]Case{
        {{`{"name": "Shared", "plugins": ["ragdoll"]}`,`{"name": "Shared", "plugins": ["ragdoll"]}`},"ragdoll/runtime"},
        {{`{"name": "Shared", "plugins": ["spawn", "physics"]}`,`{"name": "Shared", "plugins": ["physics", "spawn"]}`},"spawn_physics/runtime"},
    }
    for c in cases {
        hashes:[2]u64
        for &hash,at in hashes {
            folder:=base.test_folder(t,"plugin-project")
            if folder=="" {return}
            testing.expect(t,os.write_entire_file(project.path(folder,project.PROJECT_FILE),c.manifests[at])==nil)
            p,open_error:=project.open(folder,root)
            if !testing.expectf(t,open_error.code==.None,"the project opens: %v",open_error) {return}
            libraries:=plugin_libraries(&p,true)
            found:=-1
            for &lib,i in libraries {
                if lib.path==c.library {found=i}
                // Named as a build names them, each by its own family here.
                plugin_library_name(p.root,&lib,base.name_hash(lib.family),context.temp_allocator)
            }
            if !testing.expectf(t,found>=0 && len(libraries[found].needs)>0,"%s is a library of the project",c.library) {return}
            inputs:=fingerprints_open(p.engine_root,p.root,"odin",false)
            hash,_,_=plugin_library_hashes(&inputs,libraries,found,plugin_flags(&p,true),engine,nil)
        }
        testing.expectf(t,hashes[1]==hashes[0],"%s: %x and %x",c.library,hashes[0],hashes[1])
    }
}

// A library keeps the name its stamp gives while that is of its family, and
// is named by what is compiled against it: not by its sources, unless it
// keeps what a newer build would not have.
@(test)
a_plugin_library_is_named_by_what_it_declares :: proc(t:^testing.T) {
    lib:=Plugin_Library{family="plugin-thing-runtime-minimal"}
    file :: proc(name:string,allocator:=context.allocator) -> string {return project.library_file(name,allocator)}
    cases:=[]struct{path,file:string,named:bool}{
        {fmt.tprintf("/p/.mirai/plugins/lib/%s",file("plugin-thing-runtime-minimal-0a1b2c3d",context.temp_allocator)),"plugin-thing-runtime-minimal-0a1b2c3d",true},
        {fmt.tprintf("/p/%s",file("plugin-thing-runtime-minimal-0a1b2c3",context.temp_allocator)),"",false},
        {fmt.tprintf("/p/%s",file("plugin-other-runtime-minimal-0a1b2c3d",context.temp_allocator)),"",false},
        {fmt.tprintf("/p/%s",file("plugin-thing-runtime-minimal-0a1b2c3g",context.temp_allocator)),"",false},
        {"/p/plugin-thing-runtime-minimal-0a1b2c3d.stub","",false},
    }
    for c in cases {
        named:=lib
        testing.expectf(t,plugin_library_named("/p",&named,c.path,context.temp_allocator)==c.named && (!c.named || named.file==c.file),"%s: %v %s",c.path,c.named,named.file)
    }
    body:=plugin_name_hash(1,2,{declared=3})
    testing.expect_value(t,plugin_name_hash(1,9,{declared=3}),body)
    testing.expect(t,plugin_name_hash(1,2,{declared=4})!=body,"what it declares names it")
    testing.expect(t,plugin_name_hash(5,2,{declared=3})!=body,"and what is compiled against it")
    testing.expect_value(t,plugin_name_hash(1,2,{declared=3,pinned="variable:thing.count"}),u64(2))
}

// What links against a plugin library links against a stub made from the
// module definition declare writes, before the library compiles: it names the
// file the library is published as and what it exports. A program linked
// against the stub calls into the library once it is there; the library, here
// under a folder with spaces, leaves no import library of its own.
@(test)
a_plugin_library_is_linked_against_a_stub_made_ahead :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    compiler,found:=compiler_find(root,context.temp_allocator)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"plugin-spaces")
    if folder=="" {return}
    sources:=project.path(folder,"a folder","plugins")
    libraries:=project.path(folder,"a folder","lib")
    testing.expect(t,base.make_directory_all(project.path(sources,"thing/runtime"))==nil && base.make_directory_all(libraries)==nil)
    testing.expect(t,os.write_entire_file(project.path(sources,"thing/runtime/answer.odin"),"package thing\n\nanswer :: proc() -> i32 {return 42}\n")==nil)
    file:="plugin-thing-runtime-minimal-00000001"
    lib:=Plugin_Library{name="thing",path="thing/runtime",packages={"thing/runtime"},root=sources,file=file,
        stage=project.path(folder,"a folder","minimal","stage-thing-runtime"),linked=project.path(libraries,plugin_stub_file(file)),
        library=project.path(libraries,project.library_file(file))}
    if failed,_:=plugin_library_prepare(&lib,nil);!testing.expectf(t,len(failed)==0,"%v",failed) {return}
    testing.expect_value(t,plugin_stubs_make(compiler,{{plugin_definition(&lib),lib.linked,lib.library}}),"")
    stub,read:=os.read_entire_file(lib.linked,context.temp_allocator)
    name:=strings.concatenate({file,".dll"}) when ODIN_OS==.Windows else project.library_file(file)
    testing.expect(t,read==nil && strings.contains(string(stub),name) && strings.contains(string(stub),"plugins.thing.runtime.answer"),"the stub names the published file and what it exports")

    // A program links against the stub before the library is built.
    program:=project.path(folder,"program")
    testing.expect(t,base.make_directory_all(program)==nil)
    testing.expect(t,os.write_entire_file(project.path(program,"main.odin"),"package main\n\nimport \"core:os\"\nimport thing \"plugins:thing/runtime\"\n\nmain :: proc() {os.exit(int(thing.answer()))}\n")==nil)
    executable:=project.path(libraries,strings.concatenate({"program",project.EXECUTABLE_SUFFIX}))
    command:=make([dynamic]string)
    append(&command,compiler,"build",program,fmt.tprintf("-collection:plugins=%s",project.path(folder,"a folder","minimal","decl")),fmt.tprintf("-out:%s",executable),"-o:minimal")
    when ODIN_OS==.Linux {linker_flags_append(&command,"-Wl,-rpath,$ORIGIN")}
    else when ODIN_OS==.Darwin {linker_flags_append(&command,"-Wl,-rpath,@executable_path")}
    memory,_:=compiler_memory()
    built,_,built_errors,built_error:=subprocess.exec({command=command[:],env=child_environment(root,context.temp_allocator)},context.temp_allocator,{memory=memory})
    if !testing.expectf(t,built_error==nil && built.exit_code==0,"the program does not link against the stub:\n%s",string(built_errors)) {return}

    staged:=project.path(folder,"a folder",strings.concatenate({"staged",project.LIBRARY_SUFFIX}))
    library_command:=plugin_command(&lib,compiler,root,lib.stage,staged,{"-build-mode:dll","-o:minimal"})
    state,_,errors,error:=subprocess.exec({command=library_command,env=child_environment(root,context.temp_allocator)},context.temp_allocator,{memory=memory})
    if !testing.expectf(t,error==nil && state.exit_code==0,"the library does not link:\n%s",string(errors)) {return}
    testing.expect(t,!os.is_file(project.path(folder,"a folder","staged.lib")),"the library leaves no import library of its own")
    testing.expect(t,os.rename(staged,lib.library)==nil)
    ran,_,_,ran_error:=subprocess.exec({command={executable}},context.temp_allocator)
    testing.expectf(t,ran_error==nil && ran.exit_code==42,"the program calls into the library: %v %v",ran_error,ran.exit_code)
}

// An engine of a test with a core and a plugin whose runtime part has a
// package in a folder of its own, beside a test and a testdata folder that
// are not packages of it, and a project that activates the plugin.
@(private="file")
split_plugin_write :: proc(t:^testing.T,folder:string) -> (engine,game:string) {
    files:=[][2]string{
        {"engine/core/data.odin","package core\n"},
        {"engine/plugins/thing/plugin.mirai",`{"name": "thing", "version": "1.0.0", "parts": ["Runtime"]}`},
        {"engine/plugins/thing/runtime/thing.odin","package thing\n\nimport \"plugins:thing/runtime/sim\"\n\ndoubled :: proc(value:i32) -> i32 {return sim.answer()*value}\n"},
        {"engine/plugins/thing/runtime/sim/sim.odin","package sim\n\n@(component)\nSim_Probe :: struct {value:f32}\n\nanswer :: proc() -> i32 {return 21}\n"},
        {"engine/plugins/thing/runtime/sim/sim_test.odin","package sim\n"},
        {"engine/plugins/thing/runtime/testdata/ignored.odin","package ignored\n"},
        {"game/project.mirai",`{"name": "Split", "plugins": ["thing"]}`},
    }
    return fixture_write(t,folder,files)
}

// Writes the files of the engine and the project of a test under folder.
@(private)
fixture_write :: proc(t:^testing.T,folder:string,files:[][2]string) -> (engine,game:string) {
    write :: proc(t:^testing.T,folder:string,file:[2]string) {
        path:=project.path(folder,file[0],allocator=context.temp_allocator)
        directory:=path[:strings.last_index_byte(path,'/')]
        testing.expect(t,os.make_directory_all(directory)==nil || os.is_dir(directory))
        testing.expect(t,os.write_entire_file(path,file[1])==nil,path)
    }
    for file in files {write(t,folder,file)}
    return project.path(folder,"engine",allocator=context.temp_allocator),project.path(folder,"game",allocator=context.temp_allocator)
}

// A job that builds only the plugin libraries of a project.
@(private)
plugin_job :: proc(p:^project.Project,compiler:string) -> ^Job {
    job:=new(Job,context.temp_allocator)
    job.allocator=context.temp_allocator
    _=virtual.arena_init_growing(&job.arena)
    a:=virtual.arena_allocator(&job.arena)
    job.target=.Editor
    job.published=target_output(p,.Editor,"",context.temp_allocator)
    job.masked=plugins_folder(p.root,plugins_mode(p,true),a)
    job.root,job.engine_root=strings.clone(p.root,a),strings.clone(p.engine_root,a)
    job.compiler=compiler
    job.work=project.path(project.folder_path(p.root,.Generated,context.temp_allocator),"build",allocator=a)
    job.prefix="play-test"
    job.stream_files={project.path(job.work,"play-test.err",allocator=a),project.path(job.work,"play-test.out",allocator=a)}
    job.compiles=make([dynamic]Compile,a)
    job.store_root=project.path(p.engine_root,".mirai","store",allocator=a)
    return job
}

// Ends a job of plugin_job that was not scheduled.
plugin_job_end :: proc(job:^Job) {
    store.close(&job.store)
    virtual.arena_destroy(&job.arena)
}

// Every folder with sources under a part is a package of its library: it is
// declared, staged and compiled into it, the world reads its attributes, and
// what imports it through the declarations links against the library. The
// library goes to the cache the checkouts share, and a checkout that has not
// built it copies it from there instead of compiling it.
@(test)
a_part_with_folders_is_one_library_that_the_shared_cache_keeps :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    repository:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    compiler,found:=compiler_find(repository,context.temp_allocator)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"plugin-split")
    if folder=="" {return}
    engine,game:=split_plugin_write(t,folder)
    p,error:=project.open(game,engine)
    if !testing.expectf(t,error.code==.None,"the project opens: %v",error) {return}
    world:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(world.errors)==0,"%v",world.errors) {return}
    testing.expect(t,strings.contains(world.game_world,`"plugins:thing/runtime/sim"`),"the world reads the attributes of the package of the folder")
    testing.expect(t,!strings.contains(world.game_world,"testdata"))
    libraries:=plugin_libraries(&p,true)
    if !testing.expect_value(t,len(libraries),1) {return}
    testing.expect_value(t,len(libraries[0].packages),2)
    testing.expect(t,slice.contains(libraries[0].packages,"thing/runtime") && slice.contains(libraries[0].packages,"thing/runtime/sim"))
    testing.expect(t,base.make_directory_all(engine_paths(engine,.Dev).decl)==nil)

    job:=plugin_job(&p,compiler)
    defer plugin_job_end(job)
    if !testing.expect_value(t,job_plugins_plan(job,&p,{project=&p,target=.Editor,dev=true,engine=.Dev}),Failure.None) {return}
    if !testing.expect_value(t,len(job.plugin_queue),1) {return}
    job_plugins_start(job)
    if !testing.expect_value(t,len(job.compiles),1) {return}
    compile:=pop(&job.compiles)
    state,_:=subprocess.wait(&compile.process)
    job_plugin_finish(job,compile,state.exit_code)
    if !testing.expectf(t,job.result.status==.Running,"the library builds: %v %s",job.result.diagnostics,job.result.text) {return}
    lib:=&job.plugins[0]
    linked,_:=os.read_entire_file(lib.linked,context.temp_allocator)
    testing.expect(t,strings.contains(string(linked),"plugins.thing.runtime.sim.answer"),"the package of the folder is in the library")
    kept,stored:=cache.entry_open(job_store(job),PLUGIN_CACHE,plugin_cache_entry(lib,job.plugin_hashes[0]))
    cache.entry_close(&kept)
    testing.expect(t,stored,"the library is kept in the machine store")

    // A program that imports the packages through the declarations links against the library.
    program:=project.path(folder,"program")
    testing.expect(t,base.make_directory_all(program)==nil)
    testing.expect(t,os.write_entire_file(project.path(program,"main.odin"),"package main\n\nimport \"core:os\"\nimport thing \"plugins:thing/runtime\"\nimport \"plugins:thing/runtime/sim\"\n\nmain :: proc() {os.exit(int(thing.doubled(2))-int(sim.answer())+21)}\n")==nil)
    executable:=project.path(plugins_libraries_folder(p.root),strings.concatenate({"split",project.EXECUTABLE_SUFFIX}))
    command:=make([dynamic]string)
    append(&command,compiler,"build",program,fmt.tprintf("-collection:plugins=%s",plugins_decl(p.root,"minimal")),fmt.tprintf("-collection:mirai=%s",engine_paths(engine,.Dev).decl),fmt.tprintf("-out:%s",executable),"-o:minimal",fmt.tprintf("-custom-attribute:%s",CUSTOM_ATTRIBUTES))
    when ODIN_OS==.Linux {linker_flags_append(&command,"-Wl,-rpath,$ORIGIN")}
    else when ODIN_OS==.Darwin {linker_flags_append(&command,"-Wl,-rpath,@executable_path")}
    memory,_:=compiler_memory()
    built,_,errors,built_error:=subprocess.exec({command=command[:],env=child_environment(repository,context.temp_allocator)},context.temp_allocator,{memory=memory})
    if testing.expectf(t,built_error==nil && built.exit_code==0,"the program does not build:\n%s",string(errors)) {
        ran,_,_,ran_error:=subprocess.exec({command={executable}},context.temp_allocator)
        testing.expectf(t,ran_error==nil && ran.exit_code==42,"the program calls into the library: %v %v",ran_error,ran.exit_code)
    }

    // A checkout that has not built it copies it.
    testing.expect(t,os.remove_all(project.folder_path(p.root,.Generated))==nil)
    again:=plugin_job(&p,compiler)
    defer plugin_job_end(again)
    if !testing.expect_value(t,job_plugins_plan(again,&p,{project=&p,target=.Editor,dev=true,engine=.Dev}),Failure.None) {return}
    testing.expect_value(t,len(again.plugin_queue),0)
    testing.expect_value(t,again.result.plugins_restored,1)
    testing.expect_value(t,again.result.plugins_built,1)
    testing.expect(t,os.is_file(lib.library) && os.is_file(lib.linked))
    testing.expect(t,job_plugins_list(again))
    testing.expect(t,plugins_current(&p,compiler,true,.Dev),"the library copied stands as built")
    declaration:=project.path(plugins_decl(p.root,"minimal"),"thing","runtime","sim","sim.odin")
    testing.expect(t,os.is_file(declaration),"its declarations are written")

    // A part whose sources changed and whose library did not build has no
    // stamp: its declarations name a library that is not there. With the
    // sources back they are written again, for the library that stands.
    source:=project.path(engine,"plugins","thing","runtime","sim","sim.odin")
    before,_:=os.read_entire_file(source,context.temp_allocator)
    declared_before,_:=os.read_entire_file(declaration,context.temp_allocator)
    testing.expect(t,os.write_entire_file(source,strings.concatenate({string(before),"\nmore :: proc() -> i32 {return 1}\n"}))==nil)
    changed:=plugin_job(&p,compiler)
    defer plugin_job_end(changed)
    testing.expect_value(t,job_plugins_plan(changed,&p,{project=&p,target=.Editor,dev=true,engine=.Dev}),Failure.None)
    testing.expect_value(t,len(changed.plugin_queue),1)
    testing.expect(t,os.write_entire_file(source,before)==nil)
    testing.expect(t,!plugins_current(&p,compiler,true,.Dev),"what was declared and not built does not stand")
    back:=plugin_job(&p,compiler)
    defer plugin_job_end(back)
    testing.expect_value(t,job_plugins_plan(back,&p,{project=&p,target=.Editor,dev=true,engine=.Dev}),Failure.None)
    declared_after,_:=os.read_entire_file(declaration,context.temp_allocator)
    testing.expect(t,string(declared_after)==string(declared_before),"the declarations are those of the library that stands")
    testing.expect(t,plugins_current(&p,compiler,true,.Dev))
}

// A plugin imports only itself and the plugins it depends on, also through
// their dependencies; another one is an error that names what to declare.
@(test)
a_plugin_that_imports_a_plugin_it_does_not_depend_on_is_an_error :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"plugin-imports")
    if folder=="" {return}
    engine,game:=fixture_write(t,folder,{
        {"engine/core/data.odin","package core\n"},
        {"engine/plugins/base_thing/plugin.mirai",`{"name": "base_thing", "version": "1.0.0", "parts": ["Runtime"]}`},
        {"engine/plugins/base_thing/runtime/base.odin","package base_thing\n\nanswer :: proc() -> i32 {return 21}\n"},
        {"engine/plugins/middle/plugin.mirai",`{"name": "middle", "version": "1.0.0", "dependencies": ["base_thing"], "parts": ["Runtime"]}`},
        {"engine/plugins/middle/runtime/middle.odin","package middle\n\nimport base_thing \"plugins:base_thing/runtime\"\n\ntwice :: proc() -> i32 {return 2*base_thing.answer()}\n"},
        {"engine/plugins/user/plugin.mirai",`{"name": "user", "version": "1.0.0", "parts": ["Runtime"]}`},
        {"engine/plugins/user/runtime/user.odin","package user\n\nimport base_thing \"plugins:base_thing/runtime\"\n\nthrice :: proc() -> i32 {return 3*base_thing.answer()}\n"},
        {"game/project.mirai",`{"name": "Imports", "plugins": ["middle", "user"]}`},
    })
    p,error:=project.open(game,engine)
    if !testing.expectf(t,error.code==.None,"the project opens: %v",error) {return}
    world:=world_generate(&p,context.temp_allocator)
    if !testing.expect_value(t,len(world.errors),1) {return}
    testing.expectf(t,strings.contains(world.errors[0],"user.odin") && strings.contains(world.errors[0],`add "base_thing" to the dependencies`),"%s",world.errors[0])
    // Through a dependency of a dependency is a dependency too.
    fixture_write(t,folder,{{"engine/plugins/user/plugin.mirai",`{"name": "user", "version": "1.0.0", "dependencies": ["middle"], "parts": ["Runtime"]}`}})
    project.close(&p)
    p,error=project.open(game,engine)
    if !testing.expect(t,error.code==.None) {return}
    world=world_generate(&p,context.temp_allocator)
    testing.expectf(t,len(world.errors)==0,"%v",world.errors)
    user,_:=project.plugin_find(p.plugins,"user")
    testing.expect(t,project.plugin_reaches(p.plugins,user,"base_thing",false))
    testing.expect(t,!project.plugin_reaches(p.plugins,user,"absent",true))
}

// The row of a step in info.steps says who declares it: a plugin by its
// name, and not the game.
@(test)
a_plugin_step_says_its_plugin :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"plugin-step-owner")
    if folder=="" {return}
    engine,game:=fixture_write(t,folder,{
        {"engine/core/data.odin","package core\n\nRef :: struct($T:typeid) {ptr:^T}\n\n@(storage)\nClock :: struct {tick:u64}\n"},
        {"engine/plugins/thing/plugin.mirai",`{"name": "thing", "version": "1.0.0", "parts": ["Runtime"]}`},
        {"engine/plugins/thing/runtime/thing.odin","package thing\n\nimport \"mirai:core\"\n\n@(step=\"fixed\")\nthing_tick :: proc(clock:core.Ref(core.Clock)) {}\n"},
        {"game/project.mirai",`{"name": "Owner", "plugins": ["thing"]}`},
    })
    p,error:=project.open(game,engine)
    if !testing.expectf(t,error.code==.None,"the project opens: %v",error) {return}
    world:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(world.errors)==0,"%v",world.errors) {return}
    row:=step_written(world.game_world,"thing_tick")
    testing.expect(t,strings.contains(row,`plugin="thing"`) && strings.contains(row,"game=false"),row)
}

// A step of a plugin library receives a @(params) of core: the world builds
// it in the call, and through the declarations, which keep the attribute,
// what calls the library passes it by value to the step that writes through it.
@(test)
a_plugin_step_receives_a_params_struct_through_its_library :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    repository:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    compiler,found:=compiler_find(repository,context.temp_allocator)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"plugin-params")
    if folder=="" {return}
    files:=[][2]string{
        {"engine/core/data.odin","package core\n\nTable :: struct($T:typeid) {values:[2]T}\nRead :: struct($T:typeid) {table:^Table(T)}\n\n@(component)\nProbe :: struct {value:i32}\n\n@(storage,queue)\nAsks :: struct {count:i32}\n\n@(params)\nProber :: struct {probes:^Table(Probe),asks:^Asks}\n"},
        {"engine/plugins/thing/plugin.mirai",`{"name": "thing", "version": "1.0.0", "parts": ["Runtime"]}`},
        {"engine/plugins/thing/runtime/thing.odin","package thing\n\nimport \"mirai:core\"\n\n@(step=\"fixed\")\nthing_probe :: proc(prober:core.Prober) {\n    prober.probes.values[1].value=40\n    prober.asks.count+=2\n}\n"},
        {"game/project.mirai",`{"name": "Params", "plugins": ["thing"]}`},
    }
    engine,game:=fixture_write(t,folder,files)
    p,error:=project.open(game,engine)
    if !testing.expectf(t,error.code==.None,"the project opens: %v",error) {return}
    world:=world_generate(&p,context.temp_allocator)
    if !testing.expectf(t,len(world.errors)==0,"%v",world.errors) {return}
    testing.expect(t,strings.contains(world.game_world,"p_thing.thing_probe(p_core.Prober{probes=&w.probe,asks=&w.asks})"),world.game_world)
    decl:=engine_paths(engine,.Dev).decl
    declared,_:=declare({root=engine,packages={"core"},binary="mirai",library=project.path(folder,"runtime.lib"),stage=project.path(folder,"stage"),decl=decl})
    if !testing.expectf(t,len(declared)==0,"%v",declared) {return}
    core_decl,_:=os.read_entire_file(project.path(decl,"core","data.odin"),context.temp_allocator)
    testing.expect(t,strings.contains(string(core_decl),"@(params)\nProber :: struct"),"the declarations keep the attribute")

    job:=plugin_job(&p,compiler)
    defer plugin_job_end(job)
    if !testing.expect_value(t,job_plugins_plan(job,&p,{project=&p,target=.Editor,dev=true,engine=.Dev}),Failure.None) {return}
    if !testing.expect_value(t,len(job.plugin_queue),1) {return}
    job_plugins_start(job)
    if !testing.expect_value(t,len(job.compiles),1) {return}
    compile:=job.compiles[0]
    ordered_remove(&job.compiles,0)
    state,_:=subprocess.wait(&compile.process)
    job_plugin_finish(job,compile,state.exit_code)
    if !testing.expectf(t,job.result.status==.Running,"the library builds: %v %s",job.result.diagnostics,job.result.text) {return}

    program:=project.path(folder,"program")
    testing.expect(t,base.make_directory_all(program)==nil)
    testing.expect(t,os.write_entire_file(project.path(program,"main.odin"),"package main\n\nimport \"core:os\"\nimport \"mirai:core\"\nimport thing \"plugins:thing/runtime\"\n\nmain :: proc() {\n    probes:core.Table(core.Probe)\n    asks:core.Asks\n    thing.thing_probe(core.Prober{probes=&probes,asks=&asks})\n    os.exit(int(probes.values[1].value)+int(asks.count))\n}\n")==nil)
    executable:=project.path(plugins_libraries_folder(p.root),strings.concatenate({"params",project.EXECUTABLE_SUFFIX}))
    command:=make([dynamic]string)
    append(&command,compiler,"build",program,fmt.tprintf("-collection:plugins=%s",plugins_decl(p.root,"minimal")),fmt.tprintf("-collection:mirai=%s",decl),fmt.tprintf("-out:%s",executable),"-o:minimal",fmt.tprintf("-custom-attribute:%s",CUSTOM_ATTRIBUTES))
    when ODIN_OS==.Linux {linker_flags_append(&command,"-Wl,-rpath,$ORIGIN")}
    else when ODIN_OS==.Darwin {linker_flags_append(&command,"-Wl,-rpath,@executable_path")}
    memory,_:=compiler_memory()
    built,_,errors,built_error:=subprocess.exec({command=command[:],env=child_environment(repository,context.temp_allocator)},context.temp_allocator,{memory=memory})
    if testing.expectf(t,built_error==nil && built.exit_code==0,"the program does not build:\n%s",string(errors)) {
        ran,_,_,ran_error:=subprocess.exec({command={executable}},context.temp_allocator)
        testing.expectf(t,ran_error==nil && ran.exit_code==42,"the step writes through the struct it receives: %v %v",ran_error,ran.exit_code)
    }
}

// What links against a library of the engine passes an `any` of its own types
// to it, as a plugin passes an enum to core.report: compiled where it is
// called, the procedure finds the type in the caller's type table and prints
// the enum, the struct and the formatting the library passes it on to; through
// the library, whose table does not have them, fmt would print nothing.
@(test)
an_any_of_a_type_of_what_links_against_a_library_formats_where_it_is_called :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    repository:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    compiler,found:=compiler_find(repository,context.temp_allocator)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"declare-any")
    if folder=="" {return}
    files:=[][2]string{
        {"engine/thing/say.odin","package thing\n\nimport \"core:fmt\"\n\nsay :: proc(buffer:[]u8,format:string,args:..any) -> string {return fmt.bprintf(buffer,format,..args)}\n\ncount :: proc(n:int) -> int {return n+1}\n"},
        // Passes its arguments on, as core.report does to base.text_format.
        {"engine/thing/report.odin","package thing\n\nreport :: proc(buffer:[]u8,format:string,args:..any) -> string {return say(buffer,format,..args)}\n"},
    }
    for file in files {
        path:=project.path(folder,file[0])
        testing.expect(t,os.make_directory_all(path[:strings.last_index_byte(path,'/')])==nil || os.is_dir(path[:strings.last_index_byte(path,'/')]))
        testing.expect(t,os.write_entire_file(path,file[1])==nil,path)
    }
    out:=project.path(folder,"out")
    library:=project.path(out,project.library_file("thing"))
    linked:=project.path(out,"thing.lib") when ODIN_OS==.Windows else library
    stage,decl:=project.path(folder,"stage"),project.path(folder,"decl")
    errors,_:=declare({root=project.path(folder,"engine"),packages={"thing"},binary="mirai",library=linked,stage=stage,decl=decl})
    if !testing.expectf(t,len(errors)==0,"%v",errors) {return}
    declared_say,_:=os.read_entire_file(project.path(decl,"thing","say.odin"),context.temp_allocator)
    testing.expectf(t,strings.contains(string(declared_say),"fmt.bprintf") && strings.contains(string(declared_say),"link_name=\"mirai.thing.count\""),"say is compiled where it is called and count through the library:\n%s",string(declared_say))
    entry_write(stage,"__engine",{"mirai:thing"})
    testing.expect(t,os.make_directory_all(out)==nil || os.is_dir(out))
    memory,_:=compiler_memory()
    environment:=child_environment(repository,context.temp_allocator)
    built_library,_,library_errors,library_error:=subprocess.exec({command={compiler,"build",project.path(stage,"__engine"),"-build-mode:dll",fmt.tprintf("-collection:mirai=%s",stage),fmt.tprintf("-out:%s",library),"-o:minimal"},env=environment},context.temp_allocator,{memory=memory})
    if !testing.expectf(t,library_error==nil && built_library.exit_code==0,"the library does not build:\n%s",string(library_errors)) {return}

    program:=project.path(folder,"program")
    testing.expect(t,base.make_directory_all(program)==nil)
    main_text:="package main\n\nimport \"core:os\"\nimport \"mirai:thing\"\n\nKind :: enum u8 {Fire,Cancel,Section}\nRequest :: struct {kind:Kind,at:i32}\n\nmain :: proc() {\n    buffer:[128]u8\n    text:=thing.report(buffer[:],\"a %v of %v, %d\",Kind.Cancel,Request{.Section,7},thing.count(41))\n    os.write(os.stdout,transmute([]u8)text)\n}\n"
    testing.expect(t,os.write_entire_file(project.path(program,"main.odin"),main_text)==nil)
    executable:=project.path(out,strings.concatenate({"program",project.EXECUTABLE_SUFFIX}))
    command:=make([dynamic]string)
    append(&command,compiler,"build",program,fmt.tprintf("-collection:mirai=%s",decl),fmt.tprintf("-out:%s",executable),"-o:minimal")
    when ODIN_OS==.Linux {linker_flags_append(&command,"-Wl,-rpath,$ORIGIN")}
    else when ODIN_OS==.Darwin {linker_flags_append(&command,"-Wl,-rpath,@executable_path")}
    built,_,program_errors,built_error:=subprocess.exec({command=command[:],env=environment},context.temp_allocator,{memory=memory})
    if !testing.expectf(t,built_error==nil && built.exit_code==0,"the program does not build:\n%s",string(program_errors)) {return}
    ran,printed,_,ran_error:=subprocess.exec({command={executable}},context.temp_allocator)
    testing.expect(t,ran_error==nil && ran.exit_code==0)
    testing.expect_value(t,string(printed),"a Cancel of Request{kind = \"Section\", at = 7}, 42")
}

// The libraries of plugins compile at once: what links against one links
// against its stub, made ahead.
@(test)
plugin_libraries_compile_at_once_against_their_stubs :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    repository:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    compiler,found:=compiler_find(repository,context.temp_allocator)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"plugin-order")
    if folder=="" {return}
    files:=[][2]string{
        {"engine/core/data.odin","package core\n"},
        {"engine/plugins/base_thing/plugin.mirai",`{"name": "base_thing", "version": "1.0.0", "parts": ["Runtime"]}`},
        {"engine/plugins/base_thing/runtime/base.odin","package base_thing\n\nanswer :: proc() -> i32 {return 21}\n"},
        {"engine/plugins/middle/plugin.mirai",`{"name": "middle", "version": "1.0.0", "dependencies": ["base_thing"], "parts": ["Runtime"]}`},
        {"engine/plugins/middle/runtime/middle.odin","package middle\n\nimport base_thing \"plugins:base_thing/runtime\"\n\ntwice :: proc() -> i32 {return 2*base_thing.answer()}\n"},
        {"engine/plugins/lone/plugin.mirai",`{"name": "lone", "version": "1.0.0", "parts": ["Runtime"]}`},
        {"engine/plugins/lone/runtime/lone.odin","package lone\n\nalone :: proc() -> i32 {return 1}\n"},
        {"game/project.mirai",`{"name": "Order", "plugins": ["middle", "lone"]}`},
    }
    engine,game:=fixture_write(t,folder,files)
    p,error:=project.open(game,engine)
    if !testing.expectf(t,error.code==.None,"the project opens: %v",error) {return}
    testing.expect(t,base.make_directory_all(engine_paths(engine,.Dev).decl)==nil)

    job:=plugin_job(&p,compiler)
    defer plugin_job_end(job)
    if !testing.expect_value(t,job_plugins_plan(job,&p,{project=&p,target=.Editor,dev=true,engine=.Dev}),Failure.None) {return}
    if !testing.expect_value(t,len(job.plugin_queue),3) {return}
    index_of :: proc(job:^Job,path:string) -> int {
        for lib,i in job.plugins {if lib.path==path {return i}}
        return -1
    }
    base_index,middle_index,lone_index:=index_of(job,"base_thing/runtime"),index_of(job,"middle/runtime"),index_of(job,"lone/runtime")
    if !testing.expect(t,base_index>=0 && middle_index>=0 && lone_index>=0) {return}
    running :: proc(job:^Job,index:int) -> bool {
        for compile in job.compiles {if compile.library==index {return true}}
        return false
    }
    // Small charges: what the machine has available does not hold any back.
    job.room=Compile_Room{cores=3}
    for &charge in job.plugin_charge {charge=1<<20}
    job_plugins_start(job)
    testing.expect(t,running(job,base_index) && running(job,lone_index),"what depends on nothing that is not published starts at once")
    testing.expect(t,running(job,middle_index),"a library compiles beside the one it links against")
    for len(job.compiles)>0 {
        compile:=job.compiles[0]
        ordered_remove(&job.compiles,0)
        state,_:=subprocess.wait(&compile.process)
        job_plugin_finish(job,compile,state.exit_code)
        if !testing.expectf(t,job.result.status==.Running,"%s builds: %v %s",job.plugins[compile.library].path,job.result.diagnostics,job.result.text) {return}
        job_plugins_start(job)
    }
    testing.expect_value(t,len(job.plugin_queue),0)
    testing.expect_value(t,job.result.plugins_built,3)
    for published in job.plugin_published {testing.expect(t,published)}
}

@(test)
the_project_editor_links_the_game_only_when_it_imports_it :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    repository:=slashes(project.path_absolute(#directory+"../.."),context.temp_allocator)
    compiler,found:=compiler_find(repository)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"project-editor-links")
    if folder=="" {return}
    engine,game:=fixture_write(t,folder,{
        {"engine/core/data.odin","package core\n"},
        {"game/project.mirai",`{"name":"Editor Links"}`},
        {"game/editor/main.odin",`package editor
import "project:editor/tool"
show :: proc() -> i32 {return tool.read()}
`},
        {"game/editor/main_test.odin","package editor\nimport _ \"project:game/support\"\n"},
    })
    p,error:=project.open(game,engine)
    if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    testing.expect(t,base.make_directory_all(engine_paths(engine,.Dev).decl)==nil)
    independent:=`package tool
// import "project:game/support"
read :: proc() -> i32 {return 0}
`
    dependent:=`package tool
import data "project:game/support"
read :: proc() -> i32 {return data.answer()}
`
    cases:=[]struct{tool:string,answer,built,relinked:int}{
        {independent,1,2,0},
        {independent,2,1,0},
        {dependent,2,1,0},
        {dependent,3,1,0},
        {independent,3,1,0},
        {independent,4,1,0},
    }
    for c,i in cases {
        fixture_write(t,folder,{
            {"game/game/support/data.odin",fmt.tprintf("package support\nanswer :: proc() -> i32 {{return %d}}\n",c.answer)},
            {"game/editor/tool/tool.odin",c.tool},
        })
        job:=plugin_job(&p,compiler)
        defer plugin_job_end(job)
        job.prefix=fmt.tprintf("editor-links-%d",i)
        desc:=Desc{project=&p,target=.Editor,dev=true,engine=.Dev}
        if !testing.expect_value(t,job_plugins_plan(job,&p,desc),Failure.None) {return}
        if !testing.expect_value(t,len(job.plugins),2) {return}
        job.project_started=true
        job_plugins_start(job)
        for len(job.compiles)>0 {job_advance(job,true)}
        if !testing.expectf(t,job.result.status==.Running,"%v %s",job.result.diagnostics,job.result.text) {return}
        testing.expect_value(t,job.result.plugins_built,c.built)
        testing.expect_value(t,job.result.plugins_relinked,c.relinked)
        testing.expect(t,job_plugins_list(job))
        testing.expect(t,plugins_current(&p,compiler,true,.Dev))
        if i==0 {
            // An independent checkout of the same sources can publish both
            // libraries without compiling or borrowing this checkout's links.
            copy:=project.path(folder,"other")
            for name in ([]string{"project.mirai","game/support/data.odin","editor/main.odin","editor/tool/tool.odin"}) {
                dest:=project.path(copy,name)
                testing.expect_value(t,base.make_directory_all(os.dir(dest)),nil)
                testing.expect_value(t,os.copy_file(dest,project.path(game,name)),nil)
            }
            other,opened:=project.open(copy,engine)
            if !testing.expect_value(t,opened.code,project.Error_Code.None) {return}
            restored:=plugin_job(&other,compiler)
            defer plugin_job_end(restored)
            desc.project=&other
            if !testing.expect_value(t,job_plugins_plan(restored,&other,desc),Failure.None) {return}
            testing.expect_value(t,restored.result.plugins_restored,2)
            testing.expect_value(t,len(restored.plugin_queue),0)
            testing.expect(t,job_plugins_list(restored))
            testing.expect(t,plugins_current(&other,compiler,true,.Dev))
        }
    }
}

// A plugin library follows the declarations of the packages of the engine it
// reaches and no other: those its sources import, those they import in turn,
// and those the declarations of the parts it compiles against import. A body
// only the library of the engine carries declares the same and builds none.
@(test)
a_plugin_library_follows_the_declarations_of_the_packages_it_reaches :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"plugin-decl")
    if folder=="" {return}
    write :: proc(t:^testing.T,root,file,text:string) {
        path:=project.path(root,file)
        parent:=path[:strings.last_index_byte(path,'/')]
        testing.expect(t,os.make_directory_all(parent)==nil || os.is_dir(parent))
        testing.expect(t,os.write_entire_file(path,text)==nil,path)
    }
    p:project.Project
    p.engine_root=project.path(folder,"engine")
    write(t,p.engine_root,"core/core.odin","package core\n\nvalue :: proc() -> i32 {return 1}\n\nhalf :: #force_inline proc(v:i32) -> i32 {return v/2}\n")
    write(t,p.engine_root,"render/render.odin","package render\n\nimport \"mirai:core\"\n\nFRAMES :: 4\n\nframes :: proc() -> i32 {return core.value()}\n")
    write(t,p.engine_root,"engine/render/view.odin","package engine_render\n\nimport \"mirai:render\"\n\nView :: struct {frames:[render.FRAMES]i32}\n")
    write(t,p.engine_root,"ui/ui.odin","package ui\n\nimport \"mirai:core\"\n\nBox :: struct {width:i32}\n")
    write(t,p.engine_root,"editor/editor.odin","package editor\n\nimport \"mirai:ui\"\n\nPanel :: struct {box:ui.Box}\n")
    write(t,p.engine_root,"plugins/plain/runtime/plain.odin","package plain\n\nimport \"mirai:core\"\n\nvalue :: proc() -> i32 {return core.half(core.value())}\n")
    write(t,p.engine_root,"plugins/drawn/runtime/drawn.odin","package drawn\n\nimport draw \"mirai:engine/render\"\n\nView :: struct {view:draw.View}\n")
    write(t,p.engine_root,"plugins/over/runtime/over.odin","package over\n\nimport drawn \"plugins:drawn/runtime\"\n\nOver :: struct {view:drawn.View}\n")
    write(t,p.engine_root,"plugins/tool/editor/tool.odin","package tool\n\nimport \"mirai:editor\"\n\nTool :: struct {panel:editor.Panel}\n")
    plugins:=project.path(folder,"plugins")
    Part :: enum {Plain,Drawn,Over,Tool}
    sources:=project.path(p.engine_root,"plugins")
    libraries:=[Part]Plugin_Library{
        .Plain={part=.Runtime,root=sources,packages={"plain/runtime"},stage=project.path(plugins,"stage-plain-runtime")},
        .Drawn={part=.Runtime,root=sources,packages={"drawn/runtime"},stage=project.path(plugins,"stage-drawn-runtime")},
        .Over={part=.Runtime,root=sources,packages={"over/runtime"},needs={"drawn/runtime"},stage=project.path(plugins,"stage-over-runtime")},
        .Tool={part=.Editor,root=sources,packages={"tool/editor"},stage=project.path(plugins,"stage-tool-editor")},
    }
    // drawn declares what over compiles against, as its build does.
    if errors,_:=plugin_library_prepare(&libraries[.Drawn],nil);!testing.expectf(t,len(errors)==0,"drawn declares: %v",errors) {return}
    built:=project.path(folder,"built")
    engine:=Engine_Paths{decl=project.path(built,"decl"),declared=project.path(built,"engine.declared"),stamp=project.path(built,ENGINE_STAMP)}
    keys :: proc(p:^project.Project,libraries:^[Part]Plugin_Library,engine:Engine_Paths) -> (keys:[Part]u64) {
        declared:=declared_read(engine.declared,context.temp_allocator)
        inputs:=fingerprints_open(p.engine_root,p.root,"",false)
        for &lib,part in libraries {
            keys[part],_,_=plugin_library_hashes(&inputs,slice.enumerated_array(libraries),int(part),nil,engine,declared)
            plugin_library_declared(&lib,&declared)
        }
        return
    }
    // The engine declares its sources and what each declaration reaches, as its build does.
    declare_engine :: proc(t:^testing.T,root,built:string,engine:Engine_Paths) {
        errors,_:=declare({root=root,packages={"core","render","engine/render","ui","editor"},binary="mirai",library=project.path(built,"mirai-engine.lib"),stage=project.path(built,"stage"),decl=engine.decl,names=true})
        testing.expectf(t,len(errors)==0,"the engine declares: %v",errors)
        testing.expect(t,declared_write(engine.decl,engine.declared))
    }
    declare_engine(t,p.engine_root,built,engine)
    before:=keys(&p,&libraries,engine)
    cases:=[]struct{what,file,text:string,built_again:bit_set[Part]}{
        {"a body the library of the engine carries","core/core.odin","package core\n\nvalue :: proc() -> i32 {return 2}\n\nhalf :: #force_inline proc(v:i32) -> i32 {return v/2}\n",{}},
        {"a constant of a package reached through another","render/render.odin","package render\n\nimport \"mirai:core\"\n\nFRAMES :: 8\n\nframes :: proc() -> i32 {return core.value()}\n",{.Drawn,.Over}},
        {"a declaration of a package imported under another name","engine/render/view.odin","package engine_render\n\nimport \"mirai:render\"\n\nView :: struct {frames:[render.FRAMES]i32,layer:i32}\n",{.Drawn,.Over}},
        {"a field of a package the editor imports","ui/ui.odin","package ui\n\nimport \"mirai:core\"\n\nBox :: struct {width,height:i32}\n",{.Tool}},
        {"a declaration of the editor","editor/editor.odin","package editor\n\nimport \"mirai:ui\"\n\nPanel :: struct {box:ui.Box,open:bool}\n",{.Tool}},
        {"the body of an inline procedure, which only one of them calls","core/core.odin","package core\n\nvalue :: proc() -> i32 {return 2}\n\nhalf :: #force_inline proc(v:i32) -> i32 {return v>>1}\n",{.Plain}},
        {"a declaration of a package all import that none names","core/core.odin","package core\n\nvalue :: proc() -> i32 {return 2}\n\nhalf :: #force_inline proc(v:i32) -> i32 {return v>>1}\n\nSpare :: struct {x:i32}\n",{}},
    }
    for c in cases {
        write(t,p.engine_root,c.file,c.text)
        declare_engine(t,p.engine_root,built,engine)
        after:=keys(&p,&libraries,engine)
        for part in Part {
            testing.expectf(t,(after[part]!=before[part])==(part in c.built_again),"%s: %v built again %v",c.what,part,after[part]!=before[part])
        }
        before=after
    }
    // The libraries of the engine a part links against are others in each mode.
    other:=engine
    other.mode=.Dev if engine.mode==.Release else .Release
    linked:=keys(&p,&libraries,other)
    for part in Part {testing.expectf(t,linked[part]!=before[part],"%v against the libraries of another mode is another library",part)}
    // Without the index of the declarations, a library follows every build of the engine.
    testing.expect(t,os.remove(engine.declared)==nil)
    for build in ([2]string{"1","2"}) {
        testing.expect(t,os.write_entire_file(engine.stamp,build)==nil)
        after:=keys(&p,&libraries,engine)
        for part in Part {
            testing.expectf(t,after[part]!=before[part],"without the index: %v follows the build %s",part,build)
        }
        before=after
    }
}

// A plugin library whose compiler ran out of memory compiles again, once,
// first and alone, and what starts after it is charged against half the
// budget; a second time ends the job.
@(test)
a_plugin_library_that_ran_out_of_memory_compiles_again_alone_once :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"plugin-out-of-memory")
    if folder=="" {return}
    job:=new(Job,context.temp_allocator)
    _=virtual.arena_init_growing(&job.arena)
    defer virtual.arena_destroy(&job.arena)
    job.work=project.path(folder,"work")
    job.prefix="oom-test"
    job.result.status=.Running
    job.plugins=make([]Plugin_Library,2)
    job.plugin_retried=make([]bool,2)
    job.plugin_charge=[]i64{1<<30,1<<30}
    job.plugin_relink=make([]bool,2)
    job.plugin_queue=make([dynamic]int)
    append(&job.plugin_queue,1)
    job.room=Compile_Room{cores=4,budget=8<<30}
    for pass in 0..<2 {
        compile:=Compile{library=0,folder=project.path(folder,"objects"),streams={project.path(folder,"oom.err"),project.path(folder,"oom.out")}}
        if !testing.expect(t,os.write_entire_file(compile.streams[0],COMPILER_OUT_OF_MEMORY)==nil && os.write_entire_file(compile.streams[1],"")==nil) {return}
        job_plugin_finish(job,compile,1)
        if pass==0 {
            testing.expect_value(t,job.result.status,Status.Running)
            testing.expect(t,len(job.plugin_queue)==2 && job.plugin_queue[0]==0,"it is queued first")
            testing.expect(t,job.plugin_retried[0] && job.room.alone)
            testing.expect_value(t,job.room.budget,i64(4<<30))
            testing.expect_value(t,job.result.compiles.retried,1)
        } else {
            testing.expect_value(t,job.result.status,Status.Failed)
            testing.expect_value(t,job.result.failure,Failure.Out_Of_Memory)
        }
    }
}

// The queue of plugin libraries starts with those that never compiled, in
// their order, then the longest of their last compiles; each is charged the
// peak of its last compile.
@(test)
plugin_libraries_queue_the_longest_first_and_are_charged_their_last_peak :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"plugin-queue-order")
    if folder=="" {return}
    job:=new(Job,context.temp_allocator)
    job.plugins=make([]Plugin_Library,4)
    job.plugin_charge=make([]i64,4)
    walls:=[4]time.Duration{time.Second,0,5*time.Second,0}
    for &lib,i in job.plugins {
        lib.stamp=project.path(folder,fmt.tprintf("lib%d.stamp",i))
        if walls[i]>0 {compile_usage_write(compile_usage_file(lib.stamp),{wall=walls[i],peak=i64(i+1)<<28})}
    }
    job.plugin_queue=make([dynamic]int)
    append(&job.plugin_queue,0,1,2,3)
    job_plugins_order(job)
    testing.expect_value(t,fmt.tprint(job.plugin_queue[:]),"[1, 3, 2, 0]")
    testing.expect_value(t,fmt.tprint(job.plugin_charge),fmt.tprint([]i64{1<<28,COMPILER_MEMORY_EACH,3<<28,COMPILER_MEMORY_EACH}))
}

@(private)
plugin_graph_write :: proc(t:^testing.T,folder:string) -> (engine,game:string) {
    return fixture_write(t,folder,{
        {"engine/core/data.odin","package core\n"},
        {"engine/plugins/base_thing/plugin.mirai",`{"name": "base_thing", "version": "1.0.0", "parts": ["Runtime", "Editor"]}`},
        {"engine/plugins/base_thing/runtime/base.odin","package base_thing\n\n@(component)\nBase_Probe :: struct {value:f32}\n\nanswer :: proc() -> i32 {return 21}\n"},
        {"engine/plugins/base_thing/editor/tool.odin","package base_thing_editor\n\nimport base_thing \"plugins:base_thing/runtime\"\n\nshown :: proc() -> i32 {return base_thing.answer()}\n"},
        {"engine/plugins/middle/plugin.mirai",`{"name": "middle", "version": "1.0.0", "dependencies": ["base_thing"], "parts": ["Runtime"]}`},
        {"engine/plugins/middle/runtime/middle.odin","package middle\n\nimport base_thing \"plugins:base_thing/runtime\"\n\n@(component)\nMiddle_Probe :: struct {value:f32}\n\ntwice :: proc() -> i32 {return 2*base_thing.answer()}\n"},
        {"engine/plugins/middle/runtime/middle_test.odin","package middle\n"},
        {"engine/plugins/lone/plugin.mirai",`{"name": "lone", "version": "1.0.0", "parts": ["Runtime", "Editor"]}`},
        {"engine/plugins/lone/runtime/lone.odin","package lone\n\nalone :: proc() -> i32 {return 1}\n"},
        {"engine/plugins/lone/editor/tool.odin","package lone_editor\n\nimport lone \"plugins:lone/runtime\"\n\nshown :: proc() -> i32 {return lone.alone()}\n"},
        {"game/project.mirai",`{"name": "Graph", "plugins": ["middle", "lone"]}`},
    })
}

@(test)
reactivating_a_plugin_restores_its_parts_from_the_cache :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    repository:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    compiler,found:=compiler_find(repository,context.temp_allocator)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"plugin-reactivate")
    if folder=="" {return}
    engine,game:=plugin_graph_write(t,folder)
    p,error:=project.open(game,engine)
    if !testing.expectf(t,error.code==.None,"the project opens: %v",error) {return}
    testing.expect(t,base.make_directory_all(engine_paths(engine,.Dev).decl)==nil)
    old:=time.time_add(time.now(),-time.Minute)
    base_source:=project.path(engine,"plugins","base_thing/runtime/base.odin")
    testing.expect_value(t,os.change_times(base_source,old,old),nil)
    Built :: struct {compiled,restored:int,lone,stub:string}
    build :: proc(t:^testing.T,p:^project.Project,compiler,prefix:string,fail_editor:=false) -> (built:Built,ok:bool) {
        job:=plugin_job(p,compiler)
        defer plugin_job_end(job)
        job.prefix=prefix
        if !testing.expect_value(t,job_plugins_plan(job,p,{project=p,target=.Editor,dev=true,engine=.Dev}),Failure.None) {return}
        built.restored=job.result.plugins_restored
        if fail_editor {
            // Publish runtime before its editor part fails, regardless of the measured compile times.
            slice.sort(job.plugin_queue[:])
            job.room.alone=true
        }
        for lib in job.plugins {
            if lib.path=="lone/runtime" {built.lone,built.stub=strings.clone(lib.library),strings.clone(lib.linked)}
        }
        job_plugins_start(job)
        for len(job.compiles)>0 {
            compile:=job.compiles[0]
            ordered_remove(&job.compiles,0)
            state,_:=subprocess.wait(&compile.process)
            if !compile.relink {built.compiled+=1}
            job_plugin_finish(job,compile,state.exit_code)
            if fail_editor && job.plugins[compile.library].path=="lone/editor" {
                return built,testing.expect_value(t,job.result.failure,Failure.Compile)
            }
            if !testing.expectf(t,job.result.status==.Running,"%s builds: %v %s",job.plugins[compile.library].family,job.result.diagnostics,job.result.text) {return}
            job_plugins_start(job)
        }
        if !testing.expect(t,!fail_editor,"the editor must fail to compile") {return}
        if !testing.expect_value(t,job_target_done(job,.Built).result.status,Status.Built) {return}
        kept:=make([dynamic]string)
        for &lib in job.plugins {
            append(&kept,strings.clone(os.base(lib.library)))
        }
        entries,_:=os.read_all_directory_by_path(plugins_libraries_folder(p.root),context.temp_allocator)
        libraries:=make([dynamic]string,context.temp_allocator)
        for entry in entries {
            if strings.has_suffix(entry.name,project.LIBRARY_SUFFIX) && !strings.contains(entry.name,".stub.") {append(&libraries,entry.name)}
        }
        slice.sort(libraries[:])
        slice.sort(kept[:])
        testing.expectf(t,slice.equal(libraries[:],kept[:]),"%s keeps one library per family: %v",prefix,libraries[:])
        return built,true
    }
    for active,i in ([4]int{3,2,3,0}) {
        current:=p
        current.active=p.active[:active]
        if i==1 {
            // Neither a check nor a failed build publishes the smaller list.
            for action in ([2]Action{.Check,.Build}) {
                job:=plugin_job(&current,compiler)
                defer plugin_job_end(job)
                parsed:=parsed_make()
                desc:=Desc{project=&current,target=.Editor,dev=true,engine=.Dev,action=action}
                if !testing.expect_value(t,job_plugins_plan(job,&current,desc,&parsed),Failure.None) {return}
                testing.expect(t,Parsed_Key{os.dir(base_source),false} not_in parsed.packages,
                    "a retained part needs no new declarations")
                if action==.Build {job_fail(job,.Cancelled)}
                testing.expect(t,plugins_current(&p,compiler,true,.Dev))
                testing.expect(t,!plugins_current(&current,compiler,true,.Dev))
            }
        }
        built,ok:=build(t,&current,compiler,fmt.tprintf("step-%d",i))
        if !ok {return}
        testing.expect_value(t,built.compiled,5 if i==0 else 0)
        testing.expect_value(t,built.restored,2 if i==2 else 0)
        testing.expect(t,plugins_current(&current,compiler,true,.Dev))
        if i==2 {
            list:=project.library_plugins_file(target_output(&current,.Editor,"",context.temp_allocator))
            before,_:=os.read_entire_file(list,context.temp_allocator)
            fixture_write(t,folder,{{"engine/plugins/lone/runtime/lone.odin",
                "package lone\nalone :: proc() -> i64 {return 1}\n"}})
            changed,failed:=build(t,&current,compiler,"incompatible",fail_editor=true)
            if !failed {return}
            after,read:=os.read_entire_file(list,context.temp_allocator)
            testing.expect(t,read==nil && slice.equal(before,after))
            testing.expect(t,changed.lone!=built.lone && os.is_file(changed.lone))
            testing.expect(t,os.is_file(built.lone) && os.is_file(built.stub),"the published build still loads and links")

            folder_lib:=plugins_libraries_folder(p.root)
            stale:=project.path(folder_lib,plugin_stub_file("project-game-minimal-12345678"))
            other:=project.path(folder_lib,plugin_stub_file("project-game-speed-12345678"))
            for file in ([2]string{stale,other}) {testing.expect_value(t,os.write_entire_file(file,"stub"),nil)}
            fixture_write(t,folder,{{"engine/plugins/lone/editor/tool.odin",
                "package lone_editor\nimport lone \"plugins:lone/runtime\"\nshown :: proc() -> i64 {return lone.alone()}\n"}})
            repaired,success:=build(t,&current,compiler,"repaired")
            if !success {return}
            testing.expect(t,repaired.lone==changed.lone && os.is_file(repaired.stub))
            testing.expect(t,!os.exists(built.lone) && !os.exists(built.stub))
            testing.expect(t,!os.exists(stale) && os.is_file(other))
        }
        if i==0 {
            libraries:=plugin_libraries(&current,true)
            names:=library_names_file(&libraries[0])
            testing.expect_value(t,os.remove(names),nil)
            for update in ([2]bool{false,true}) {
                testing.expect(t,plugins_current(&current,compiler,true,.Dev,update_cache=update))
                testing.expect_value(t,base.is_file(names),update)
            }
        }
    }
}
