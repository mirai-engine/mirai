package build

import "core:fmt"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/subprocess"

@(test)
game_build_rejects_the_cook_and_acp_packages :: proc(t:^testing.T) {
    root:="/project"
    engine:="/engine"
    sources:=[]string{
        "/engine/cook/build/engine.odin",
        "/engine/editor/acp/client.odin",
        "/engine/platform/process.odin",
        "/project/game/main.odin",
    }
    packages:=engine_time_packages(sources,root,engine,allocator=context.temp_allocator)
    testing.expect_value(t,len(packages),2)
    testing.expect_value(t,packages[0],"/engine/cook/build")
    testing.expect_value(t,packages[1],"/engine/editor/acp")
}

// The compiler reads the _test.odin files of every package a game imports,
// and their imports: a test of a runtime package that reaches engine-time code
// makes every game that imports the package fail with Engine_Time_Code.
@(test)
the_tests_of_runtime_packages_import_no_engine_time_package :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    engine:=slashes(project.path_absolute(#directory+"../.."),context.allocator)
    roots:=make([dynamic]string)
    append(&roots,project.path(engine,"core"),project.path(engine,"host"),project.path(engine,"engine"))
    plugins,_:=os.read_all_directory_by_path(project.path(engine,"plugins"),context.allocator)
    for plugin in plugins {
        if runtime:=project.path(engine,"plugins",plugin.name,"runtime");os.is_dir(runtime) {append(&roots,runtime)}
    }
    tests:=0
    for root in roots {
        w:=os.walker_create(root)
        defer os.walker_destroy(&w)
        for info in os.walker_walk(&w) {
            if info.type!=.Regular || !strings.has_suffix(info.name,"_test.odin") {continue}
            text,read_error:=os.read_entire_file(info.fullpath,context.allocator)
            if !testing.expectf(t,read_error==nil,"%s could not be read",info.fullpath) {continue}
            file:=ast.new(ast.File,tokenizer.Pos{},tokenizer.Pos{})
            file.src,file.fullpath=string(text),info.fullpath
            p:=parser.default_parser()
            p.err=proc(pos:tokenizer.Pos,format:string,args:..any) {}
            if !testing.expectf(t,parser.parse_file(&p,file),"%s does not parse",info.fullpath) {continue}
            tests+=1
            for decl in file.imports {
                imported:=strings.trim(decl.fullpath,"\"`")
                folder:string
                switch {
                case strings.has_prefix(imported,"mirai:"):   folder=project.path(engine,imported[len("mirai:"):])
                case strings.has_prefix(imported,"plugins:"): folder=project.path(engine,"plugins",imported[len("plugins:"):])
                case: continue
                }
                reached:=engine_time_packages([]string{project.path(folder,"package.odin")},"",engine)
                testing.expectf(t,len(reached)==0,"%s imports %s, which is engine-time: the game does not ship it",info.fullpath,imported)
            }
        }
    }
    testing.expect(t,tests>0,"the tests of the runtime packages were found")
}

// The compiler of the game reads the tests of every package it reads, so a
// build of the game writes the test worlds they declare, as a check does.
@(test)
a_game_build_writes_the_test_worlds_of_what_it_reads :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"game_worlds")
    if folder=="" {return}
    engine:=slashes(project.path_absolute(#directory+"../.."),context.allocator)
    root:=project.path(folder,"project")
    game:=project.path(root,project.FOLDER_NAMES[.Game])
    testing.expect(t,os.make_directory_all(game)==nil)
    m:=project.manifest_default("Worlds Game")
    testing.expect(t,os.write_entire_file(project.path(root,project.PROJECT_FILE),project.manifest_text(&m))==nil)
    testing.expect(t,os.write_entire_file(project.path(game,"game.odin"),"package game\n\n@(component)\nScore :: struct {points:int}\n")==nil)
    testing.expect(t,os.write_entire_file(project.path(game,"game_test.odin"),"package game\n\nimport \"mirai:core\"\n\n@(test_world)\nScore_World :: struct {\n    using world:Test_World,\n    scores:core.Table(Score),\n}\n")==nil)
    p,open_error:=project.open(root,engine)
    defer project.close(&p)
    if !testing.expect_value(t,open_error.code,project.Error_Code.None) {return}
    generated,written:=generated_write(&p,.Game)
    if !testing.expectf(t,written,"%v",generated.errors) {return}
    errors:=build_test_worlds_write(&p,.Build,.Game,"")
    testing.expectf(t,len(errors)==0,"%v",errors)
    testing.expect(t,os.is_file(project.path(game,TEST_WORLDS_FILE)),"the test world of the game is written")
}

// A shipped game has no engine: it carries the settings of the machine of
// the file of the engine with those of its project over them, as the editor
// read them.
@(test)
a_game_ships_the_settings_of_the_engine_and_of_its_project_merged :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"ship")
    if folder=="" {return}
    root,engine:=project.path(folder,"project",allocator=context.temp_allocator),project.path(folder,"engine",allocator=context.temp_allocator)
    testing.expect(t,os.make_directory_all(root)==nil && os.make_directory_all(project.path(engine,".mirai",allocator=context.temp_allocator))==nil)
    m:=project.manifest_default("Set Game")
    testing.expect(t,os.write_entire_file(project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator),project.manifest_text(&m,context.temp_allocator))==nil)
    testing.expect(t,os.write_entire_file(project.settings_file(.Project,root,engine,context.temp_allocator),`{"Graphics": {"vsync": false}}`)==nil)
    testing.expect(t,os.write_entire_file(project.settings_file(.Engine,root,engine,context.temp_allocator),`{"version": 3, "Graphics": {"vsync": true, "scale": 2}, "Net": {"port": 9}}`)==nil)
    // The pipelines its runs bound: the game makes them first.
    keys:="mirai pipeline keys 3\n1 Cull any -\n"
    testing.expect(t,os.make_directory_all(project.cache_path(root,"",allocator=context.temp_allocator))==nil)
    testing.expect(t,os.write_entire_file(project.cache_path(root,project.PIPELINE_KEYS_CACHE,allocator=context.temp_allocator),keys)==nil)
    p,open_error:=project.open(root,engine)
    defer project.close(&p)
    if !testing.expect_value(t,open_error.code,project.Error_Code.None) {return}

    ship:=project.path(folder,"ship",allocator=context.temp_allocator)
    job:=Job{
        root=p.root,engine_root=p.engine_root,
        published=project.path(ship,"game.exe",allocator=context.temp_allocator),
        copies=game_copies(&p,ship,"odin",context.temp_allocator),
    }
    if !testing.expect(t,virtual.arena_init_growing(&job.arena)==nil) {return}
    defer virtual.arena_destroy(&job.arena)
    merge_error:project.Error
    job.settings,merge_error,_=project.settings_merge(p.root,p.engine_root,{"Graphics"},context.temp_allocator)
    testing.expect_value(t,merge_error.code,project.Error_Code.None)
    failure:=job_ship(&job)
    if !testing.expectf(t,failure==.None,"%v: %s",failure,job.result.text) {return}
    data,read_error:=os.read_entire_file(project.path(ship,project.SETTINGS_FILE,allocator=context.temp_allocator),context.temp_allocator)
    shipped:=string(data)
    testing.expect(t,read_error==nil && strings.contains(shipped,`"vsync": false`) && strings.contains(shipped,`"scale": 2`),shipped)
    testing.expect(t,!strings.contains(shipped,`"vsync": true`) && !strings.contains(shipped,`"Net"`),shipped)
    // Without materials it draws no optional feature: the player starts without them.
    features,features_error:=os.read_entire_file(project.path(ship,project.RENDER_FEATURES_FILE,allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,features_error==nil && len(features)==0,"a game ships what its assets draw of the optional features of the renderer")
    shipped_keys,keys_error:=os.read_entire_file(project.cache_path(ship,project.PIPELINE_KEYS_CACHE,allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,keys_error==nil && string(shipped_keys)==keys,"a game ships the pipeline keys of its project")
}

// Exercise the real publish, reuse and ship paths with a tiny executable whose
// exit code identifies the protocol it was built with.
@(test)
a_game_build_certifies_only_its_own_executable_and_cook :: proc(t:^testing.T) {
    // Before the arena: the cleanups of the test outlive it.
    folder:=base.test_folder(t,"game-destinations")
    if folder=="" {return}
    // The build hands its allocator to the threads of its job systems: the temporary one is of this thread alone.
    arena:virtual.Arena
    if !testing.expect(t,virtual.arena_init_growing(&arena)==nil) {return}
    defer virtual.arena_destroy(&arena)
    context.allocator=virtual.arena_allocator(&arena)
    compiler,found:=compiler_find(#directory+"/../..")
    if !testing.expect(t,found,"no Odin compiler") {return}
    engine,root:=fixture_write(t,folder,[][2]string{
        {"engine/core/data.odin","package core\n"},
        {"game/project.mirai",`{"name":"Destinations"}`},
        {"game/assets/notes.txt",""},
    })
    p,error:=project.open(root,engine)
    if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    defer project.close(&p)
    assets:=project.path(root,"assets")
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    outputs:=[4]string{"","",project.path(folder,"A"),project.path(folder,"B")}
    for version in 1..=2 {
        source:=fmt.tprintf("package main\nimport \"core:os\"\nmain :: proc() {{os.exit(%d)}}\n",version)
        if !testing.expect(t,os.write_entire_file(project.path(root,"main.odin"),source)==nil) {return}
        id:=base.Asset_Id{1,u64(version)}
        material_write(t,&types,project.path(assets,"tile.mat"),id,{},{})
        for pass in 0..<2 {
            if version==2 && pass==1 {testing.expect(t,os.remove_all(outputs[2])==nil)}
            for output,i in outputs {
                server:=i==1
                job:=plugin_job(&p,compiler)
                defer job_destroy(job)
                job.target,job.server=.Game,server
                job.published=target_output(&p,.Game,output,context.allocator,server)
                job.staged=project.path(job.work,"game-test"+project.EXECUTABLE_SUFFIX)
                job.flags={"build",root,"-o:minimal"}
                job.stamp_file=project.path(job.work,"game.stamp")
                job.sources_file=project.path(job.work,"game.sources.json")
                job.sources_staged=project.path(job.work,"game-test.sources.json")
                job.cook={assets=assets,output=project.path(os.dir(job.published),"assets"),
                          server=server,code_roots={"tile.mat"},quick=true,allocator=virtual.arena_allocator(&job.arena)}
                job_schedule(job)
                result:=job_wait(job)
                if !testing.expectf(t,result.status!=.Failed,"%v %v %s",result.failure,result.diagnostics,result.text) {return}
                unchanged:=pass==1 && !(version==2 && i==2)
                testing.expect_value(t,result.status,Status.Up_To_Date if unchanged else Status.Built)
                testing.expect_value(t,result.cook.reused,int(unchanged))
                testing.expect(t,len(result.cook.files)==1 && result.cook.files[0].id==id)
                testing.expect(t,os.is_file(project.cache_path(os.dir(job.published),"game.cook")))
                if i==0 && pass==0 {
                    replica:=project.path(folder,"replica")
                    if !testing.expect(t,os.make_directory_all(replica)==nil) {return}
                    old:=project.path(replica,"stale.mat")
                    material_write(t,&types,old,{2,u64(version)},{},{})
                    testing.expect(t,game_cooked_copy(replica,job.cook.output))
                    testing.expect(t,!os.exists(old) && os.is_file(project.path(replica,"tile.mat")))
                }
                state,_,_,run_error:=subprocess.exec({command={job.published}},context.temp_allocator)
                testing.expectf(t,run_error==nil && state.exit_code==version,"%s ran %d, wanted %d",job.published,state.exit_code,version)
            }
        }
    }
}

@(test)
link_only_finishes_without_writing_the_shipping_folder :: proc(t:^testing.T) {
    root:=base.test_folder(t,"link-only")
    if root=="" {return}
    folder:=project.path(root,"ship",allocator=context.temp_allocator)
    job:=Job{target=.Game,no_cook=true,published=project.path(folder,"game",allocator=context.temp_allocator)}
    job_target_done(&job,.Built)
    testing.expect(t,job.result.status==.Built && !os.exists(folder) && job.cook.keys=="")
}
