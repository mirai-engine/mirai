package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:testing"
import "mirai:cook/build"
import "mirai:project"
import "mirai:std/base"

// An import is never run with an editor library its project's sources would
// not build: that of the project of the file is built first while it is missing or built from other sources (the
// fingerprint of its last build no longer matches, or what the engine
// generates for it changed). Unless its code declares importers or prefab
// decorators, that of its engine plugins alone is built in its place, so the
// code of the game need not compile, and the import loads it. An image, a sound or a font needs no library
// unless --only asks who claims it. What is not in a project, a store and
// what is not there build nothing.
@(test)
an_import_builds_the_editor_library_of_its_project_first_unless_it_is_current :: proc(t:^testing.T) {
    root,_:=filepath.abs(#directory+"../..",context.temp_allocator)
    folder:=base.test_folder(t,"import-library")
    if folder=="" {return}
    testing.expect(t,os.write_entire_file(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator),`{"name":"Stale","plugins":[]}`)==nil)
    testing.expect(t,os.make_directory_all(project.path(folder,"assets","props",allocator=context.temp_allocator))==nil)
    model:=project.path(folder,"assets","props","crate.glb",allocator=context.temp_allocator)
    testing.expect(t,os.write_entire_file(model,"glTF")==nil)
    plain:[3]string
    for name,i in ([3]string{"crate.PNG","knock.ogg","sign.ttf"}) {
        plain[i]=project.path(folder,"assets","props",name,allocator=context.temp_allocator)
        testing.expect(t,os.write_entire_file(plain[i],"art")==nil)
    }
    outside:=project.path(root,"assets",allocator=context.temp_allocator)
    // The library a build left, as it leaves it: its output, what the engine
    // generated for it, the sources it read and the fingerprint of other ones.
    Library :: enum {None,Other_Sources,Other_Generation}
    stage :: proc(t:^testing.T,root,folder:string,library:Library) {
        if library==.None {return}
        p,error:=project.open(folder,root,context.temp_allocator)
        if !testing.expect(t,error.code==.None) {return}
        _,generated:=build.generated_write(&p,.Editor)
        testing.expect(t,generated)
        if library==.Other_Generation {
            world:=project.path(build.generated_root(folder,context.temp_allocator),"editor_world","world.odin",allocator=context.temp_allocator)
            text,_:=os.read_entire_file(world,context.temp_allocator)
            testing.expect(t,os.write_entire_file(world,fmt.tprintf("%s// what an engine of other components generated\n",string(text)))==nil)
        }
        work:=project.path(project.folder_path(folder,.Generated,context.temp_allocator),"build",allocator=context.temp_allocator)
        testing.expect(t,os.make_directory_all(work)==nil)
        game:=project.path(folder,"game","game.odin",allocator=context.temp_allocator)
        testing.expect(t,os.make_directory_all(project.path(folder,"game",allocator=context.temp_allocator))==nil && os.write_entire_file(game,"package game\n")==nil)
        testing.expect(t,os.write_entire_file(project.path(work,"editor.sources.json",allocator=context.temp_allocator),fmt.tprintf(`{{"source_files":["%s"],"load_files":[]}}`,base_slashes(game)))==nil)
        testing.expect(t,os.write_entire_file(project.path(work,"editor.stamp",allocator=context.temp_allocator),"0123456789abcdef")==nil)
        testing.expect(t,os.write_entire_file(project.project_library(folder,"editor",context.temp_allocator),"library")==nil)
    }
    Case :: struct {name:string,library:Library,args:[]string,stale:bool,hook:string}
    cases:=[]Case{
        {"a model of a project never built",.None,{model},true,""},
        {"an image, a sound and a font",.None,plain[:],false,""},
        {"an image given its project",.None,{"--project",folder,plain[0]},false,""},
        {"an image beside a model",.None,{plain[0],model},true,""},
        {"one entry of an image",.None,{plain[0],"--only","a/b"},true,""},
        {"a store",.None,{"--store",folder},false,""},
        {"what is not there",.None,{project.path(folder,"assets","gone.glb",allocator=context.temp_allocator)},false,""},
        {"what is in no project",.None,{outside},false,""},
        {"a library built from other sources",.Other_Sources,{model},true,""},
        {"a library of what an engine of other components generated",.Other_Generation,{model},true,""},
        {"code of the editor that takes no part in imports",.None,{model},true,"Panel"},
        {"an importer of the project",.None,{model},true,"editor.Import_Source_Provider"},
        {"a prefab decorator of the project",.None,{model},true,"prefab.Prefab_Decorator"},
    }
    alone:=project.import_project(project.path_absolute(folder,context.temp_allocator),context.temp_allocator)
    testing.expect(t,os.make_directory_all(project.path(folder,"editor",allocator=context.temp_allocator))==nil)
    for c in cases {
        stage(t,root,folder,c.library)
        if c.hook!="" {
            testing.expect(t,os.write_entire_file(project.path(folder,"editor","hooks.odin",allocator=context.temp_allocator),fmt.tprintf("package hooks\n@(storage) Hook :: struct {{provider:%s}}\n",c.hook))==nil)
        }
        own:=c.hook!="" && c.hook!="Panel"
        stale:=import_libraries_stale(root,c.args,.Dev)
        wanted:=project.path_absolute(folder,context.temp_allocator) if own else alone
        testing.expectf(t,(len(stale)==1 && stale[0]==wanted)==c.stale && (c.stale || len(stale)==0),"%s: %v",c.name,stale)
        // What the import program follows to the library.
        if c.stale {testing.expectf(t,os.is_file(project.path(alone,project.PROJECT_FILE,allocator=context.temp_allocator))!=own,"%s",c.name)}
    }
    target:=base.test_folder(t,"import-library-target")
    if target=="" {return}
    manifest:=project.path(target,project.PROJECT_FILE,allocator=context.temp_allocator)
    if !testing.expect(t,os.write_entire_file(manifest,`{"name":"Target","plugins":[]}`)==nil) {return}
    stale:=import_libraries_stale(root,{model,"--project",target},.Dev)
    if testing.expect_value(t,len(stale),1) {
        testing.expect_value(t,stale[0],project.import_project(project.path_absolute(target,context.temp_allocator),context.temp_allocator))
    }
}

@(private="file")
base_slashes :: proc(path:string) -> string {
    out:=transmute([]u8)fmt.tprint(path)
    for &c in out {if c=='\\' {c='/'}}
    return string(out)
}
