package main

import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:cook/build"
import kai_assets "mirai:cook/kai"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/subprocess"

// A build of a game writes somewhere without --out: what it shares a project with keeps its own folder.
@(test)
a_game_build_without_out_has_a_folder_of_its_own :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    p:=project.Project{root="/games/crate"}
    base.text_set(p.manifest.name[:],"Crate")
    for c in ([]struct {selection:string,server,no_cook:bool,folder:string}{
        {"",false,false,"game"},{"",true,false,"server"},{"",false,true,"link"},
        {"linux_x86_64",false,false,"ship/linux_x86_64"},{"all",false,false,"ship"},
        {"linux_x86_64,darwin_arm64",false,false,"ship"},
    }) {
        folder:=game_output(&p,c.selection,c.server,c.no_cook)
        testing.expectf(t,project.path_same(folder,project.path(p.root,".mirai",c.folder)),
            "target %q server %v no_cook %v: %q",c.selection,c.server,c.no_cook,folder)
    }
}

// mirai new makes the project a Kai workspace of its own in the store it is
// given; with --no-kai the project has no version control and the store is
// not touched.
@(test)
mirai_new_makes_a_kai_workspace_unless_told_no_kai :: proc(t:^testing.T) {
    root,_:=filepath.abs(#directory+"../..",context.temp_allocator)
    folder:=base.test_folder(t,"new-kai")
    if folder=="" {return}
    store_root:=project.path(folder,"store",allocator=context.temp_allocator)
    Case :: struct {name:string,args:[]string,kai:bool}
    cases:=[]Case{
        {"with",{"--store",store_root},true},
        {"without",{"--store",store_root,"--no-kai"},false},
    }
    // A command lives as long as the process: what it keeps goes with the test's temp memory.
    context.allocator=context.temp_allocator
    previous:project.Game_Id
    for c in cases {
        made:=project.path(folder,c.name,allocator=context.temp_allocator)
        args:=make([dynamic]string,context.temp_allocator)
        append(&args,made)
        append(&args,..c.args)
        if !testing.expectf(t,cmd_new(root,args[:])==0,"mirai new %s",c.name) {continue}
        file:=project.path(made,project.PROJECT_FILE,allocator=context.temp_allocator)
        manifest,e:=project.manifest_read(file)
        testing.expect(t,e.code==.None && manifest.game_id!={} && manifest.game_id!=previous)
        previous=manifest.game_id
        testing.expectf(t,kai_assets.project_exists(made)==c.kai,"%s: a Kai workspace is %v",c.name,c.kai)
    }
}

@(test)
library_rebuild_collects_completed_shader_jobs_even_on_launch :: proc(t:^testing.T) {
    root:=base.test_folder(t,"project-shaders")
    if root=="" {return}
    m:=project.manifest_default("Shader Game")
    file:=project.path(root,project.PROJECT_FILE,allocator=context.temp_allocator)
    if !testing.expect(t,os.write_entire_file(file,project.manifest_text(&m,context.temp_allocator))==nil) {return}
    p,error:=project.open(root,"")
    defer project.close(&p)
    if !testing.expect(t,error.code==.None) {return}

    // With no programs the current output is an absent generation, even for a launch.
    for launch in ([2]bool{false,true}) {
        job:=build.shaders_start(&p,launch=launch)
        testing.expect(t,job.worker==nil && build.shaders_poll(job) && job.result.status==.Up_To_Date)
        build.shaders_destroy(job)
    }
    generation:=project.shader_generation(root,context.temp_allocator)
    manifest:=project.path(generation,project.SHADERS_MANIFEST,allocator=context.temp_allocator)
    if !testing.expect(t,os.make_directory_all(generation)==nil && os.write_entire_file(manifest,"{}")==nil) {return}
    stale:=build.shaders_start(&p)
    if !testing.expect(t,stale!=nil) {return}
    defer build.shaders_destroy(stale)
    testing.expect(t,build.shaders_wait(stale).status==.None && !os.exists(manifest))

    // A new source needs a generation. With no engine root its job must report failure.
    sources:=project.folder_path(root,.Shaders,context.temp_allocator)
    file=project.path(sources,"pulse.slang",allocator=context.temp_allocator)
    if !testing.expect(t,os.make_directory_all(sources)==nil && os.write_entire_file(file,"//! mirai surface Pulse\n")==nil) {return}
    missing:=build.shaders_start(&p,launch=true)
    if !testing.expect(t,missing!=nil) {return}
    defer build.shaders_destroy(missing)
    testing.expect(t,build.shaders_wait(missing).status==.Failed && missing.result.message!="")
}

@(test)
installed_engine_supplies_schema_sources :: proc(t:^testing.T) {
    paths:=package_tracked_paths()
    for path in ([]string{"cook/build","cook/kai","cook/records","cook/prefab",
                         "kai","kai/remote","editor","plugins","third_party/sqlite"}) {
        testing.expectf(t,slice.contains(paths,path),"missing source package %s",path)
    }
    testing.expect(t,!slice.contains(paths,"tools"))
    testing.expect(t,!slice.contains(paths,"scripts/setup_game_deps.py"))
    testing.expect(t,package_c_source("third_party/freetype/src/base/ftbase.c"))
    testing.expect(t,package_c_source("third_party/stb_vorbis/shared.c"))
}

// A type error reaches the compiler but keeps both commands from opening a window.
@(test)
launch_build_progress_goes_to_stderr :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=base.test_folder(t,"launch-progress")
    if root=="" {return}
    game:=project.path(root,"game")
    if !testing.expect(t,os.make_directory_all(game)==nil) {return}
    if !testing.expect(t,os.write_entire_file(project.path(root,"project.mirai"),`{"name":"Progress"}`)==nil) {return}
    source:="package game\nbroken :: proc() {missing_for_progress_test()}\n"
    if !testing.expect(t,os.write_entire_file(project.path(game,"broken.odin"),source)==nil) {return}
    engine:=project.path_absolute(#directory+"../..")
    cli:=project.path(engine,"bin","mirai"+project.EXECUTABLE_SUFFIX)
    for command in ([2]string{"play","edit"}) {
        state,out,err,problem:=subprocess.exec({working_dir=engine,
            command={cli,command,root,"--headless","--no-gpu"}},context.allocator)
        testing.expectf(t,problem==nil && state.exit_code==1 && len(out)==0 &&
            strings.contains(string(err),"mirai: building project libraries (dev)...") &&
            strings.contains(string(err),"missing_for_progress_test") &&
            !strings.contains(string(err),"mirai: launching"),
            "%s: %v %d stdout %s stderr %s",command,problem,state.exit_code,out,err)
    }
}
