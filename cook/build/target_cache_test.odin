package build

import "core:dynlib"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:cook/cache"
import "mirai:project"
import "mirai:std/base"

// A job that builds the library of the editor of a fixture project.
@(private)
target_job :: proc(p:^project.Project,compiler,prefix:string) -> ^Job {
    job:=plugin_job(p,compiler)
    job.prefix=prefix
    job.staged=project.path(job.work,strings.concatenate({prefix,project.LIBRARY_SUFFIX},context.temp_allocator))
    job.flags=target_flags(p,.Editor,nil,context.temp_allocator,true)
    job.stamp_file=project.path(job.work,"editor.stamp")
    job.sources_file=project.path(job.work,"editor.sources.json")
    job.sources_staged=project.path(job.work,fmt.tprintf("%s.sources.json",job.prefix))
    job.link_file=project.path(job.work,"editor.link")
    return job
}

@(test)
only_a_build_refills_the_caches_of_a_current_target :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    folder:=base.test_folder(t,"target-state")
    if folder=="" {return}
    engine,game:=fixture_write(t,folder,{
        {"engine/core/data.odin","package core\n"},
        {"game/project.mirai",`{"name":"Current"}`},
        {"compiler/odin","compiler"},
    })
    p,error:=project.open(game,engine)
    if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    compiler:=project.path(folder,"compiler/odin")
    source:=project.path(engine,"core/data.odin")
    old:=time.time_add(time.now(),-time.Minute)
    for file in ([2]string{compiler,source}) {testing.expect_value(t,os.change_times(file,old,old),nil)}
    job:=target_job(&p,compiler,"current")
    defer plugin_job_end(job)
    out,written:=world_write_files(&p)
    if !testing.expectf(t,written,"%v",out.errors) {return}
    hash,_:=fingerprint(engine,compiler,job.flags,{source},project_folder=game,update_cache=false)
    testing.expect_value(t,os.write_entire_file(job.sources_file,fmt.tprintf(`{{"source_files":[%q]}}`,source)),nil)
    testing.expect_value(t,os.write_entire_file(job.stamp_file,fmt.tprintf("%x",hash)),nil)
    testing.expect_value(t,os.write_entire_file(job.published,"target"),nil)
    testing.expect(t,job_plugins_list(job))
    testing.expect_value(t,os.remove(world_cache_file(game)),nil)
    for update in ([2]bool{false,true}) {
        testing.expect_value(t,target_state(&p,.Editor,compiler,dev=true,update_cache=update),Target_State.Current)
        for file in ([]string{world_cache_file(game),source_hashes_file(engine),project.path(engine,".mirai/build/compiler.identity")}) {
            testing.expectf(t,base.is_file(file)==update,"update %v: %s",update,file)
        }
    }
    cached:=world_generate(&p,schema=true)
    testing.expect(t,cached.reparsed=="" && len(cached.schema)>0)
}

// The generated world takes a private callback from a constant in a plugin.
// Editing bodies across plugins must leave the game and world linked, and a
// restored target must still reach the new bodies through those declarations.
@(test)
editing_different_plugin_bodies_keeps_the_game_and_world_linked :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=slashes(project.path_absolute(#directory+"../.."),context.temp_allocator)
    compiler,found:=compiler_find(root)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"target-plugins")
    if folder=="" {return}
    engine,game:=plugin_graph_write(t,folder)
    fixture_write(t,folder,{
        {"engine/plugins/middle/plugin.mirai",`{"name":"middle","version":"1.0.0","dependencies":["base_thing"],"parts":["Runtime","Editor"]}`},
        {"engine/plugins/middle/editor/tool.odin","package middle_editor\n\nshown :: proc() -> i32 {return 10}\n"},
        {"engine/plugins/lone/editor/tool.odin",`package lone_editor

import lone "plugins:lone/runtime"
Clicks :: struct {clicked:proc() -> i32}
CLICKS_DEFAULT :: Clicks{clicked=effect_clicked}
@(private)
effect_clicked :: proc() -> i32 {return lone.alone()}
`},
        {"game/game/game.odin",`package game

import base_thing "plugins:base_thing/runtime"
import lone "plugins:lone/runtime"
total :: proc() -> i32 {return base_thing.answer()+lone.alone()}
`},
        {"game/.mirai/gen/editor_world/world.odin",`package editor_world

import "project:game"
import middle "plugins:middle/editor"
import lone "plugins:lone/editor"
frame :: proc() -> i32 {return game.total()+middle.shown()+lone.CLICKS_DEFAULT.clicked()}
`},
        {"game/.mirai/gen/editor/main.odin",`package editor

import "generated:editor_world"
@(export)
frame :: proc() -> i32 {return editor_world.frame()}
`},
    })
    p,error:=project.open(game,engine)
    if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    defer project.close(&p)
    if !testing.expect(t,base.make_directory_all(engine_paths(engine,.Dev).decl)==nil) {return}
    edits:=[][3]string{
        {},
        {"lone/runtime/lone.odin","return 1","return 2"},
        {"middle/editor/tool.odin","return 10","return 11"},
        {"base_thing/runtime/base.odin","return 21","return 22"},
        {"lone/runtime/lone.odin","return 2","return 3"},
        {},
    }
    world,dependent:u64
    for edit,i in edits {
        restore:=i==len(edits)-1
        if edit[0]!="" {
            source:=project.path(engine,"plugins",edit[0])
            data,read:=os.read_entire_file(source,context.temp_allocator)
            if !testing.expect(t,read==nil) {return}
            text,_:=strings.replace(string(data),edit[1],edit[2],1)
            if !testing.expect(t,os.write_entire_file(source,text)==nil) {return}
        }
        job:=target_job(&p,compiler,fmt.tprintf("editor-plugins-%d",i))
        defer job_destroy(job)
        if restore && !testing.expect(t,os.remove(job.stamp_file)==nil) {return}
        planned:=job_plugins_plan(job,&p,{project=&p,target=.Editor,dev=true,engine=.Dev,asset_skip=true})
        if !testing.expect_value(t,planned,Failure.None) {return}
        if !testing.expect(t,len(job.against.folders)>0 && len(job.plugins)>0) {return}
        last:=len(job.plugins)-1
        if !testing.expect_value(t,job.plugins[last].path,"game") {return}
        if i!=0 {
            testing.expect_value(t,job.against.hash,world)
            testing.expect_value(t,job.plugin_compile_hashes[last],dependent)
        }
        world,dependent=job.against.hash,job.plugin_compile_hashes[last]
        job_schedule(job)
        result:=job_wait(job)
        if !testing.expectf(t,result.status!=.Failed,"step %d: %v %s",i,result.diagnostics,result.text) {return}
        testing.expect_value(t,result.status,.Built if i==0 || restore else .Up_To_Date)
        testing.expect_value(t,result.restored,restore)
        if edit[0]!="" {testing.expect_value(t,result.plugins_built,1)}
        testing.expect(t,!result.relinked && !job.plugin_relink[last])
        if !restore {continue}
        dependencies:=make([dynamic]dynlib.Library,context.temp_allocator)
        defer {#reverse for handle in dependencies {_=dynlib.unload_library(handle)}}
        when ODIN_OS==.Windows {
            for lib in job.plugins {
                handle,ok:=dynlib.load_library(lib.library)
                if !testing.expectf(t,ok,"%s: %s",lib.library,dynlib.last_error()) {return}
                append(&dependencies,handle)
            }
        }
        editor,loaded:=dynlib.load_library(job.published)
        if !testing.expectf(t,loaded,"the restored editor loads: %s",dynlib.last_error()) {return}
        defer dynlib.unload_library(editor)
        address,exported:=dynlib.symbol_address(editor,"frame")
        if !testing.expect(t,exported) {return}
        testing.expect_value(t,(cast(proc() -> i32)address)(),i32(39))
    }
}

// The same project in two folders builds its library once: the second
// folder, and a folder that goes back to sources already built, copy it from
// the shared cache with the stamp and the sources of their own paths, and
// with it the libraries of the project, also the one the first folder only
// linked again. Sources nobody built compile, a folder links its own objects
// again when the cache has nothing, and an entry that is not as it was
// written is not taken, goes and is written again by the build that follows.
@(test)
the_library_of_a_project_is_built_once_for_the_folders_with_its_sources :: proc(t:^testing.T) {
    context.allocator=context.temp_allocator
    root:=slashes(project.path_absolute(#directory+"../.."),context.temp_allocator)
    compiler,found:=compiler_find(root)
    if !testing.expect(t,found,"no Odin compiler") {return}
    folder:=base.test_folder(t,"target-cache")
    if folder=="" {return}
    source :: proc(increment,bonus:int) -> string {
        return fmt.tprintf("package game\n\nBONUS :: %d\n@(component)\nCounter :: struct {{value:i32}}\n\n@(step=\"fixed\")\ntick :: proc(counter:^Counter) {{\n    counter.value+=%d\n}}\n",bonus,increment)
    }
    MAIN :: "package editor\n\nimport \"generated:editor_world\"\n\n@(export)\nframe :: proc() {editor_world.frame()}\n"
    EDITOR :: "package game_editor\n\nimport \"project:game\"\n\nreach :: proc(counter:^game.Counter) {game.tick(counter)}\n"
    WORLD :: "package editor_world\n\nimport \"project:game\"\n\nframe :: proc() -> i32 {\n    counter:game.Counter\n    game.tick(&counter)\n    return counter.value+game.BONUS\n}\n"
    engine,first:=fixture_write(t,folder,[][2]string{
        {"engine/core/data.odin","package core\n"},
        {"game/project.mirai",`{"name":"Shared"}`},
        {"game/editor/editor.odin",EDITOR},
        {"game/.mirai/gen/editor/main.odin",MAIN},
        {"game/.mirai/gen/editor_world/world.odin",WORLD},
        {"copy/project.mirai",`{"name":"Shared"}`},
        {"copy/editor/editor.odin",EDITOR},
        {"copy/.mirai/gen/editor/main.odin",MAIN},
        {"copy/.mirai/gen/editor_world/world.odin",WORLD},
    })
    roots:=[2]string{first,project.path(folder,"copy")}
    projects:[2]project.Project
    for &p,i in projects {
        if !testing.expect(t,base.make_directory_all(project.path(roots[i],"game"))==nil) {return}
        if !testing.expect(t,os.write_entire_file(project.path(roots[i],"game","step.odin"),source(1,3))==nil) {return}
        error:project.Error
        p,error=project.open(roots[i],engine)
        if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    }
    defer for &p in projects {project.close(&p)}
    if !testing.expect(t,base.make_directory_all(engine_paths(engine,.Dev).decl)==nil) {return}

    Damage :: enum {None,Library,List,Objects}
    Case :: struct {
        folder:int,          // into projects
        increment,bonus:int, // what its source becomes: inside a procedure, and a constant the world reads
        forget:bool,         // its stamp goes first, as in a folder that never built
        damage:Damage,       // what is damaged first in the entries of the cache
        status:Status,
        restored,relinked:bool,
    }
    cases:=[]Case{
        {0,1,3,false,.None,.Built,false,false},
        {1,1,3,false,.None,.Built,true,false},
        {1,1,3,false,.None,.Up_To_Date,false,false},
        // A change inside a procedure of the game keeps the name of its library: the library of the project stands.
        {1,2,3,false,.None,.Up_To_Date,false,false},
        {0,2,3,false,.None,.Up_To_Date,false,false},
        {1,2,4,false,.None,.Built,false,false},
        {0,2,4,false,.None,.Built,true,false},
        {1,2,3,false,.None,.Built,true,false},
        {0,1,4,false,.None,.Up_To_Date,false,false},
        {0,2,4,false,.Library,.Up_To_Date,false,false},
        {0,2,3,false,.None,.Built,false,false},
        {1,2,3,true,.List,.Built,false,false},
        {0,2,3,true,.Objects,.Built,false,false},
        {1,2,3,true,.None,.Built,true,false},
    }
    published:[2]string
    built_from:[2][2]int
    for c,at in cases {
        p:=&projects[c.folder]
        built_from[c.folder]={c.increment,c.bonus}
        if !testing.expect(t,os.write_entire_file(project.path(p.root,"game","step.odin"),source(c.increment,c.bonus))==nil) {return}
        job:=target_job(p,compiler,fmt.tprintf("editor-test-%d",at))
        defer job_destroy(job)
        if c.forget {testing.expect(t,os.remove(job.stamp_file)==nil)}
        if c.damage!=.None {
            s:=job_store(job)
            refs:=cache.entries_of(s,TARGET_CACHE,"")
            testing.expect(t,len(refs)>0)
            damaged:=[Damage]string{.None="",.Library=TARGET_CACHE_LIBRARY,.List=TARGET_CACHE_SOURCES,.Objects=TARGET_CACHE_OBJECTS}
            // The oldest first, so they keep their order.
            #reverse for x in refs {
                e,found:=cache.entry_open(s,TARGET_CACHE,x.name)
                if !testing.expect(t,found,x.name) {return}
                files:=make([dynamic]cache.Entry_File,context.temp_allocator)
                for name in e.names {
                    data,read:=cache.entry_read(&e,name,context.temp_allocator)
                    if !testing.expect(t,read && len(data)>64,name) {return}
                    if name==damaged[c.damage] {
                        if c.damage==.List {data=data[:len(data)-8]} else {data[len(data)/2]~=0xff}
                    }
                    append(&files,cache.Entry_File{name,data})
                }
                cache.entry_close(&e)
                testing.expect(t,cache.entry_put(s,TARGET_CACHE,x.name,files[:]))
            }
        }
        failure:=job_plugins_plan(job,p,{project=p,target=.Editor,dev=true,engine=.Dev,asset_skip=true})
        if !testing.expectf(t,failure==.None,"step %d: %v: %s",at,failure,job.result.text) {return}
        job_schedule(job)
        result:=job_wait(job)
        if !testing.expectf(t,result.status!=.Failed,"step %d: %v: %v %s",at,result.failure,result.diagnostics,result.text) {return}
        testing.expectf(t,result.status==c.status && result.restored==c.restored && result.relinked==c.relinked,
            "step %d: %v, restored %v, relinked %v",at,result.status,result.restored,result.relinked)
        published[c.folder]=job.published
        if !c.restored {continue}
        testing.expect_value(t,result.plugins_built-result.plugins_restored,0)
        hash,output,stamped:=stamp_read(job.stamp_file)
        testing.expectf(t,stamped && output==job.published,"step %d: the stamp names %s",at,output)
        sources,listed:=dependencies_read(job.sources_file,context.temp_allocator)
        if !testing.expectf(t,listed && len(sources)>0,"step %d: no sources",at) {continue}
        current,_:=fingerprint(job.engine_root,job.compiler,job.flags,sources,project_folder=job.root)
        testing.expectf(t,current==hash,"step %d: the stamp is the fingerprint of the sources of the folder",at)
        other:=projects[1-c.folder].root
        record,linked:=link_record_read(job.link_file,context.temp_allocator)
        testing.expect(t,linked && path_under(record.folder,objects_root(job.root)) &&
            os.is_dir(record.folder) && !strings.contains(record.command,other))
        for listed_source in sources {
            testing.expectf(t,!path_under(listed_source,other),"step %d: %s is of the other folder",at,listed_source)
        }
        if built_from[0]!=built_from[1] {continue}
        mine,mine_error:=os.read_entire_file(job.published,context.temp_allocator)
        theirs,theirs_error:=os.read_entire_file(published[1-c.folder],context.temp_allocator)
        testing.expectf(t,mine_error==nil && theirs_error==nil && slice.equal(mine,theirs),"step %d: the library is the one the other folder built",at)
    }

    // A folder that starts from the build state of another (build_state_copy) stands as built.
    fixture_write(t,folder,[][2]string{
        {"seeded/project.mirai",`{"name":"Shared"}`},
        {"seeded/editor/editor.odin",EDITOR},
        {"seeded/game/step.odin",source(2,3)},
    })
    if !testing.expect(t,build_state_copy(projects[0].root,project.path(folder,"seeded"))) {return}
    seeded,seeded_error:=project.open(project.path(folder,"seeded"),engine)
    if !testing.expect_value(t,seeded_error.code,project.Error_Code.None) {return}
    defer project.close(&seeded)
    {
        job:=target_job(&seeded,compiler,"editor-test-seeded")
        defer job_destroy(job)
        testing.expect_value(t,job_plugins_plan(job,&seeded,{project=&seeded,target=.Editor,dev=true,engine=.Dev,asset_skip=true}),Failure.None)
        job_schedule(job)
        result:=job_wait(job)
        testing.expectf(t,result.status==.Up_To_Date && result.plugins_built==0,"the seeded folder: %v, %d plugin libraries built: %s",result.status,result.plugins_built,result.text)
    }

    // What a build is identified by besides its sources keeps the entry of another build away.
    p:=&projects[0]
    planned :: proc(t:^testing.T,p:^project.Project,compiler:string) -> ^Job {
        job:=target_job(p,compiler,"editor-test-find")
        testing.expect_value(t,job_plugins_plan(job,p,{project=p,target=.Editor,dev=true,engine=.Dev,asset_skip=true}),Failure.None)
        return job
    }
    other_compiler:=project.path(folder,"odin")
    testing.expect(t,os.write_entire_file(other_compiler,"another compiler")==nil)
    Miss :: enum {None,Debug,Flag,Compiler,Plugin,File}
    for miss in Miss {
        job:=planned(t,p,compiler)
        defer job_destroy(job)
        added:=project.path(generated_root(p.root),"editor_world","more.odin")
        flags:=slice.clone_to_dynamic(job.flags)
        switch miss {
        case .None:
        case .Debug:    append(&flags,"-debug")
        case .Flag:     append(&flags,"-define:OTHER=1")
        case .Compiler: job.compiler=other_compiler
        case .Plugin:   if testing.expect(t,len(job.plugins)==2) {job.plugins[0].file=strings.concatenate({job.plugins[0].file,"0"})}
        case .File:     testing.expect(t,os.write_entire_file(added,"package editor_world\n")==nil)
        }
        job.flags=flags[:]
        entry,found:=target_cache_find(job)
        testing.expectf(t,found==(miss==.None),"%v: found %v",miss,found)
        _=os.remove(added)
        if miss!=.None {continue}
        // A build that read a source of no folder an entry names is not kept.
        outside:=slice.clone_to_dynamic(entry.sources)
        append(&outside,project.path(folder,"elsewhere","more.odin"))
        target_cache_store(job,1,outside[:])
        target_cache_store(job,2,entry.sources)
        kept :: proc(job:^Job,hash:u64) -> bool {
            e,found:=cache.entry_open(job_store(job),TARGET_CACHE,fmt.tprintf("%s%016x",target_cache_prefix(job),hash))
            cache.entry_close(&e)
            return found
        }
        testing.expect(t,!kept(job,1),"a source elsewhere keeps the build out of the cache")
        testing.expect(t,kept(job,2))
    }
}

// An entry names its sources by the folder they are under, the longer first,
// so another folder reads its own. Shared paths resolve under local roots.
// Sources elsewhere or reaching above a folder have no name.
@(test)
the_sources_of_an_entry_are_named_by_the_folder_they_are_under :: proc(t:^testing.T) {
    Case :: struct {
        source,name:string, // "": it has none
    }
    nested:=Target_Roots{folders={"/work/engine/demo","/work/engine"},names={"<project>","<root>"},shared={"/deps","/tools/odin",""}}
    beside:=Target_Roots{folders={"/work/engine","/work/demo"},names={"<root>","<project>"},shared={"/deps","/tools/odin",""}}
    for roots in ([2]Target_Roots{nested,beside}) {
        demo:="/work/engine/demo" if roots.names[0]=="<project>" else "/work/demo"
        for c in ([]Case{
            {strings.concatenate({demo,"/game/game.odin"},context.temp_allocator),"<project>/game/game.odin"},
            {"/work/engine/core/data.odin","<root>/core/data.odin"},
            {"/deps/odin/core/os/os.odin","<shared0>/odin/core/os/os.odin"},
            {"/tools/odin/base/runtime/core.odin","<shared1>/base/runtime/core.odin"},
            {"/work/shared/library.odin",""},
            {"/work/engineer/core/data.odin",""},
            {strings.concatenate({demo,"/../other/game.odin"},context.temp_allocator),""},
            {strings.concatenate({demo,"/game/a\nb.odin"},context.temp_allocator),""},
            {"/work/engine",""},
        }) {
            name,named:=target_source_name(c.source,roots)
            testing.expectf(t,named==(c.name!="") && name==c.name,"%q is named %q, not %q",c.source,name,c.name)
            if !named {continue}
            path,ok:=target_source_path(name,roots)
            testing.expectf(t,ok && path==c.source,"%q names %q, not %q",name,path,c.source)
        }
        for name in ([]string{"<project>/../other/game.odin","<root>","<other>/game.odin","/work/shared/library.odin","game/game.odin",""}) {
            path,ok:=target_source_path(name,roots)
            testing.expectf(t,!ok,"%q names %q",name,path)
        }
    }
}
