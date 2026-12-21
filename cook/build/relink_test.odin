package build

import "base:intrinsics"
import "core:dynlib"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "mirai:std/subprocess"
import "core:strings"
import "core:testing"
import "mirai:project"
import "mirai:std/base"

// A change inside a procedure of a plugin library keeps its name: it alone
// compiles, nothing links again, and a program that runs it takes the new one
// in place as host.plugin_libraries_take does, by the build the list beside
// the library of the project gives it, and calls it through what links
// against it. A change of what it
// declares that another library does not name renames both, and that one
// links its objects again against the new name; one that it names compiles both.
@(test)
a_change_inside_a_procedure_keeps_the_names_and_is_taken_in_place :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    repository:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    compiler,found:=compiler_find(repository,context.temp_allocator)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"relink")
    if folder=="" {return}
    base_source:="engine/plugins/base_thing/runtime/base.odin"
    files:=[][2]string{
        {"engine/core/data.odin","package core\n"},
        {"engine/plugins/base_thing/plugin.mirai",`{"name": "base_thing", "version": "1.0.0", "parts": ["Runtime"]}`},
        {base_source,"package base_thing\n\nanswer :: proc() -> i32 {return 21}\n"},
        {"engine/plugins/middle/plugin.mirai",`{"name": "middle", "version": "1.0.0", "dependencies": ["base_thing"], "parts": ["Runtime"]}`},
        {"engine/plugins/middle/runtime/middle.odin","package middle\n\nimport base_thing \"plugins:base_thing/runtime\"\n\ntwice :: proc() -> i32 {return 2*base_thing.answer()}\n"},
        {"game/project.mirai",`{"name": "Relink", "plugins": ["middle"]}`},
    }
    engine,game:=fixture_write(t,folder,files)
    p,error:=project.open(game,engine)
    if !testing.expectf(t,error.code==.None,"the project opens: %v",error) {return}
    testing.expect(t,base.make_directory_all(engine_paths(engine,.Dev).decl)==nil)
    // What the editor loads: the plugin libraries it links are listed beside it.
    editor:=project.project_library(p.root,"editor")

    Built :: struct {compiled,relinked:int,middle,base,list:string}
    build :: proc(t:^testing.T,p:^project.Project,compiler,prefix,editor:string) -> (built:Built,ok:bool) {
        job:=plugin_job(p,compiler)
        defer plugin_job_end(job)
        job.prefix=prefix
        job.published=editor
        if !testing.expect_value(t,job_plugins_plan(job,p,{project=p,target=.Editor,dev=true,engine=.Dev}),Failure.None) {return}
        job.plugin_cache=false
        job_plugins_start(job)
        for len(job.compiles)>0 {
            compile:=job.compiles[0]
            ordered_remove(&job.compiles,0)
            state,_:=subprocess.wait(&compile.process)
            if !compile.relink {built.compiled+=1}
            job_plugin_finish(job,compile,state.exit_code)
            if !testing.expectf(t,job.result.status==.Running,"%s builds: %v %s",job.plugins[compile.library].path,job.result.diagnostics,job.result.text) {return}
            job_plugins_start(job)
        }
        if !testing.expect(t,job_plugins_list(job),"the list of the plugin libraries is written") {return}
        list,_:=os.read_entire_file(project.library_plugins_file(editor),context.temp_allocator)
        built.list=string(list)
        built.relinked=job.result.plugins_relinked
        for &lib in job.plugins {
            if lib.path=="middle/runtime" {built.middle=strings.clone(lib.library)}
            if lib.path=="base_thing/runtime" {built.base=strings.clone(lib.file)}
        }
        return built,true
    }
    first,first_ok:=build(t,&p,compiler,"play-a",editor)
    if !first_ok {return}
    testing.expect_value(t,first.compiled,2)

    // A program runs both, and each says the build the list gives it.
    when ODIN_OS==.Windows {_,_=dynlib.load_library(project.path(plugins_libraries_folder(p.root),project.library_file(first.base)))}
    middle,loaded:=dynlib.load_library(first.middle)
    if !testing.expectf(t,loaded,"the library loads: %s",dynlib.last_error()) {return}
    address,exported:=dynlib.symbol_address(middle,"plugins.middle.runtime.twice")
    if !testing.expect(t,exported,"it exports twice") {return}
    twice:=cast(proc() -> i32)address
    testing.expect_value(t,twice(),42)
    build_of :: proc(library:dynlib.Library) -> string {
        address,found:=dynlib.symbol_address(library,project.LIBRARY_BUILD)
        return fmt.tprintf("%x",(cast(project.Library_Build)address)()) if found else ""
    }
    running,_:=dynlib.load_library(project.path(plugins_libraries_folder(p.root),project.library_file(first.base)))
    testing.expectf(t,build_of(running)!="" && strings.contains(first.list,fmt.tprintf("%s %s plugins base_thing/runtime\n",first.base,build_of(running))),"the list gives the build it runs: %s",first.list)

    testing.expect(t,os.write_entire_file(project.path(folder,base_source),"package base_thing\n\nanswer :: proc() -> i32 {return 22}\n")==nil)
    inside,inside_ok:=build(t,&p,compiler,"play-b",editor)
    if !inside_ok {return}
    testing.expect_value(t,inside.compiled,1)
    testing.expect_value(t,inside.relinked,0)
    testing.expect(t,inside.base==first.base && inside.middle==first.middle,"both keep their names")
    testing.expect(t,inside.list!=first.list && !strings.contains(inside.list,build_of(running)),"the list gives another build")
    // A copy of the one built again loads beside it, and its table goes over the one every caller reaches.
    copy:=project.path(folder,project.library_file("base-copy"))
    testing.expect_value(t,os.copy_file(copy,project.path(plugins_libraries_folder(p.root),project.library_file(inside.base))),nil)
    again,again_loaded:=dynlib.load_library(copy)
    if !testing.expectf(t,again_loaded,"the copy loads: %s",dynlib.last_error()) {return}
    testing.expect(t,strings.contains(inside.list,fmt.tprintf("%s %s ",inside.base,build_of(again))),"the list gives the build of the new one")
    old,has_old:=dynlib.symbol_address(running,"plugins.base_thing.runtime"+project.LIBRARY_SLOTS)
    new,has_new:=dynlib.symbol_address(again,"plugins.base_thing.runtime"+project.LIBRARY_SLOTS)
    if !testing.expect(t,has_old && has_new,"both have a table") {return}
    tables:=[2][]rawptr{}
    keys:[2]u64
    tables[0],keys[0]=(cast(project.Library_Slots)old)()
    tables[1],keys[1]=(cast(project.Library_Slots)new)()
    if !testing.expect(t,keys[0]==keys[1] && len(tables[0])==len(tables[1]) && len(tables[0])>0,"the tables are of the same declarations") {return}
    for value,slot in tables[1] {intrinsics.atomic_store(&tables[0][slot],value)}
    testing.expect_value(t,twice(),44)

    testing.expect(t,os.write_entire_file(project.path(folder,base_source),"package base_thing\n\nanswer :: proc() -> i32 {return 22}\n\nmore :: proc() -> i32 {return 1}\n")==nil)
    unnamed,unnamed_ok:=build(t,&p,compiler,"play-c",editor)
    if !unnamed_ok {return}
    testing.expect_value(t,unnamed.compiled,1)
    testing.expect_value(t,unnamed.relinked,1)
    testing.expect(t,unnamed.base!=first.base && unnamed.middle!=first.middle,"both are renamed, so a program that loaded them loads both again")
    data,read_error:=os.read_entire_file(unnamed.middle,context.temp_allocator)
    if testing.expect(t,read_error==nil,unnamed.middle) {
        testing.expect(t,strings.contains(string(data),unnamed.base),"the library linked again imports the new name of the one it links against")
        testing.expect(t,!strings.contains(string(data),first.base),"and not the old one")
    }

    testing.expect(t,os.write_entire_file(project.path(folder,base_source),"package base_thing\n\nanswer :: proc() -> i64 {return 22}\n")==nil)
    testing.expect(t,os.write_entire_file(project.path(folder,"engine/plugins/middle/runtime/middle.odin"),"package middle\n\nimport base_thing \"plugins:base_thing/runtime\"\n\ntwice :: proc() -> i64 {return 2*base_thing.answer()}\n")==nil)
    declared,declared_ok:=build(t,&p,compiler,"play-d",editor)
    if !declared_ok {return}
    testing.expect_value(t,declared.compiled,2)
    testing.expect_value(t,declared.relinked,0)
}

@(test)
the_editor_world_relinks_until_a_declaration_it_uses_changes :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=slashes(project.path_absolute(#directory+"../.."),context.temp_allocator)
    compiler,found:=compiler_find(root)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"game-relink")
    if folder=="" {return}
    source:="game/game/step.odin"
    step :: proc(value_type:string,increment,capacity,bonus:int,extra:string) -> string {
        return fmt.tprintf(`package game

import "project:game/support"

CAPACITY :: %d
BONUS :: %d
@(component)
Counter :: struct {{value:%s,entries:[CAPACITY]u8}}

@(step="fixed")
tick :: proc(counter:^Counter) {{
    counter.value+=%s(support.Value(%d))
}}
%s`,capacity,bonus,value_type,value_type,increment,extra)
    }
    engine,game:=fixture_write(t,folder,[][2]string{
        {"engine/core/data.odin","package core\n"},
        {"game/project.mirai",`{"name":"Game Relink"}`},
        {source,step("i32",1,2,3,"")},
        {"game/game/support/value.odin","package support\n\nValue :: i32\n"},
        {"game/.mirai/gen/editor/main.odin",`package editor

import "generated:editor_world"

@(export)
frame :: proc() {editor_world.frame()}
`},
        {"game/.mirai/gen/editor_world/world.odin",`package editor_world

import "mirai:core"
import "project:game"
import "project:game/support"

frame :: proc() -> support.Value {
    counter:game.Counter
    game.tick(&counter)
    return support.Value(counter.value)+game.BONUS+support.Value(core.Value(0))
}
`},
    })
    p,error:=project.open(game,engine)
    if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    defer project.close(&p)
    paths:=engine_paths(engine,.Dev)
    if !testing.expect(t,base.make_directory_all(project.path(paths.decl,"core"))==nil) {return}
    desc:=Desc{project=&p,target=.Editor,dev=true,engine=.Dev,asset_skip=true}
    Case :: struct {
        value_type:string,
        increment,capacity,bonus:int,
        extra:string,
        relink,unchanged:bool,
        engine:string, // what the engine declares, with an index from the first case that does
        used:u64,      // the hash the index of the engine gives the one the world uses
    }
    previous:string
    for c,at in ([]Case{
        {"i32",1,2,3,"",false,false,"",0},
        {"i32",2,2,3,"",false,true,"",0},
        {"i32",2,2,3,"UNUSED :: 1\n",true,false,"",0},
        {"i32",2,2,3,"UNUSED :: 2\n",true,false,"",0},
        {"i32",2,2,4,"UNUSED :: 2\n",false,false,"",0},
        {"i32",2,3,4,"UNUSED :: 2\n",false,false,"",0},
        {"i64",2,3,4,"UNUSED :: 2\n",false,false,"",0},
        {"i64",2,3,4,"UNUSED :: 2\n",false,true,"",0},
        {"i64",2,3,4,"when true {UNUSED :: 3}\n",false,false,"",0},
        {"i64",2,3,4,"when true {UNUSED :: 4}\n",false,false,"",0},
        {"i64",2,3,4,"UNUSED :: 5\n",false,false,"Value :: i32\nOther :: 1\n",7},
        {"i64",2,3,4,"UNUSED :: 5\n",true,false,"Value :: i32\nOther :: 2\n",7},
        {"i64",2,3,4,"UNUSED :: 5\n",false,false,"Value :: i64\nOther :: 2\n",8},
        {"i64",2,3,4,"UNUSED :: 5\n",true,false,"Value :: i64\nOther :: 3\n",8},
    }) {
        decl:=strings.concatenate({"package core\n\n",c.engine if c.engine!="" else "Value :: i32\n"})
        if !testing.expect(t,os.write_entire_file(project.path(paths.decl,"core/value.odin"),decl)==nil) {return}
        if c.engine!="" {
            index:=fmt.tprintf("mirai:core.Value %x\n",c.used)
            if !testing.expect(t,os.write_entire_file(paths.declared,index)==nil) {return}
        }
        text:=step(c.value_type,c.increment,c.capacity,c.bonus,c.extra)
        written:=at==0 || text!=previous
        previous=text
        if at>0 && written {
            if !testing.expect(t,os.write_entire_file(project.path(folder,source),text)==nil) {return}
        }
        job:=target_job(&p,compiler,fmt.tprintf("editor-test-%d",at))
        defer job_destroy(job)
        failure:=job_plugins_plan(job,&p,desc)
        if !testing.expectf(t,failure==.None,"%v: %s",failure,job.result.text) {return}
        job_schedule(job)
        result:=job_wait(job)
        if !testing.expectf(t,result.status!=.Failed,"%v: %v %s",
            result.failure,result.diagnostics,result.text) {return}
        testing.expect_value(t,result.status,.Up_To_Date if c.unchanged else .Built)
        testing.expect_value(t,result.plugins_built,1 if written else 0)
        testing.expect_value(t,result.plugins_relinked,0)
        testing.expectf(t,result.relinked==c.relink,"step %d: relink = %v",at,result.relinked)
        if c.relink {
            data,read_error:=os.read_entire_file(job.published,context.temp_allocator)
            testing.expect(t,read_error==nil && strings.contains(string(data),job.plugins[0].file),
                "the editor library imports the new game library")
        }
    }
}

// The hash of the name of a plugin library is masked in the foreign imports
// of a declaration and nowhere else, and the names of the command of a
// linker become those of now whatever their case.
@(test)
the_names_of_plugin_libraries_are_masked_in_declarations_and_renamed_in_commands :: proc(t:^testing.T) {
    Mask_Case :: struct {text,masked:string}
    masks:=[]Mask_Case{
        {"foreign import __mirai \"../../lib/plugin-a-runtime-minimal-8ed57662.lib\"\n","foreign import __mirai \"../../lib/plugin-a-runtime-minimal-00000000.lib\"\n"},
        {"\tforeign import __mirai \"lib/libplugin-a-runtime-minimal-0a1b2c3d.so\"","\tforeign import __mirai \"lib/libplugin-a-runtime-minimal-00000000.so\""},
        {"name :: \"plugin-a-runtime-minimal-8ed57662.lib\"\n","name :: \"plugin-a-runtime-minimal-8ed57662.lib\"\n"},
        {"foreign import lib \"third-party-ABCDEF12.lib\"\n","foreign import lib \"third-party-ABCDEF12.lib\"\n"},
        {"foreign import lib \"short-8ed5766.lib\"\n","foreign import lib \"short-8ed5766.lib\"\n"},
    }
    for c in masks {
        data:=transmute([]u8)strings.clone(c.text,context.temp_allocator)
        link_names_mask(data)
        testing.expect_value(t,string(data),c.masked)
    }
    names:=make(map[string]string,context.temp_allocator)
    names["plugin-base-runtime-minimal"]="plugin-base-runtime-minimal-11111111"
    names["plugin-mid-runtime-minimal"]="plugin-mid-runtime-minimal-22222222"
    command:=`radlink "c:/p/lib/plugin-base-runtime-minimal-8ed57662.lib" /DEF:plugin-mid-runtime-minimal-0a1b2c3d.def "C:/P/LIB/PLUGIN-BASE-RUNTIME-MINIMAL-abcdef01.LIB" "plugin-other-runtime-minimal-8ed57662.lib" -OUT:"o/l.dll"`
    testing.expect_value(t,link_command_rename(command,names,context.temp_allocator),`radlink "c:/p/lib/plugin-base-runtime-minimal-11111111.lib" /DEF:plugin-mid-runtime-minimal-22222222.def "C:/P/LIB/plugin-base-runtime-minimal-11111111.LIB" "plugin-other-runtime-minimal-8ed57662.lib" -OUT:"o/l.dll"`)
    when ODIN_OS!=.Windows {
        args:=link_command_args(`clang "some dir/runtime$2.o" -Wl,-rpath,$ORIGIN -L"some dir"`,context.temp_allocator)
        want:=[]string{"clang","some dir/runtime$2.o","-Wl,-rpath,$ORIGIN","-Lsome dir"}
        if testing.expect_value(t,len(args),len(want)) {
            for arg,i in args {testing.expect_value(t,arg,want[i])}
        }
    }
    OUTPUT :: "[SYSTEM CALL] msvc-rad-link\n\"radlink\" \"a.obj\"\n\n[SYSTEM CALL] dsymutil\ndsymutil l\n"
    found,ok:=link_command_find(OUTPUT)
    testing.expect(t,ok)
    testing.expect_value(t,found,`"radlink" "a.obj"`)
    testing.expect_value(t,link_calls_strip("Error: x\n"+OUTPUT,context.temp_allocator),"Error: x")
}
