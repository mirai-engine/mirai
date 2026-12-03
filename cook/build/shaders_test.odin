package build

import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:cook/shaders"
import "mirai:project"
import "mirai:render/abi"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"

@(private="file")
shaders_write :: proc(t:^testing.T,parts:..string,text:="") {
    file:=project.path(..parts,allocator=context.temp_allocator)
    directory:=file[:strings.last_index_byte(file,'/')]
    testing.expect(t,os.make_directory_all(directory)==nil || os.is_dir(directory))
    testing.expect(t,os.write_entire_file(file,text)==nil,file)
}

// A project with three plugins that declare shaders: glow (active), fog
// (active, its folder without a Slang source) and dust (not active).
@(private="file")
shaders_fixture :: proc(t:^testing.T,root:string,own:bool) {
    m:=project.manifest_default("Shader Game")
    base.text_set(m.plugins[0][:],"glow")
    base.text_set(m.plugins[1][:],"fog")
    shaders_write(t,root,project.PROJECT_FILE,text=project.manifest_text(&m,context.temp_allocator))
    if own {shaders_write(t,root,"shaders","nested","pulse.slang",text="//! mirai surface Pulse\n")}
    else {shaders_write(t,root,"shaders","notes.txt",text="no programs here")}
    for name in ([]string{"glow","fog","dust"}) {
        plugin:project.Plugin_Manifest
        base.text_set(plugin.name[:],name)
        base.text_set(plugin.version[:],"1.0.0")
        plugin.parts={.Shaders}
        shaders_write(t,root,"plugins",name,project.PLUGIN_FILE,text=project.plugin_text(&plugin,context.temp_allocator))
        shaders_write(t,root,"plugins",name,"shaders",name=="fog"?"readme.txt":"program.slang",text="//! mirai surface X\n")
    }
}

@(test)
shader_sources_are_those_of_the_project_and_of_its_active_plugins :: proc(t:^testing.T) {
    root:=base.test_folder(t,"build-shaders")
    if root=="" {return}
    shaders_fixture(t,root,true)
    p,error:=project.open(root,"")
    defer project.close(&p)
    testing.expect_value(t,error.code,project.Error_Code.None)
    sources,own:=shader_sources(&p,context.temp_allocator)
    testing.expect(t,own,"a Slang source in a subfolder of shaders/ counts")
    testing.expect_value(t,len(sources),1)
    if len(sources)==1 {
        testing.expect_value(t,sources[0].name,"glow")
        testing.expect_value(t,sources[0].folder,project.path(root,"plugins/glow/shaders",allocator=context.temp_allocator))
    }
    testing.expect_value(t,project.shader_generation(root,context.temp_allocator),project.path(root,".mirai/shaders",allocator=context.temp_allocator))
}

@(test)
a_project_without_programs_has_no_generation_and_drops_the_one_it_had :: proc(t:^testing.T) {
    root:=base.test_folder(t,"build-shaders")
    if root=="" {return}
    m:=project.manifest_default("Plain Game")
    shaders_write(t,root,project.PROJECT_FILE,text=project.manifest_text(&m,context.temp_allocator))
    shaders_write(t,root,"shaders","notes.txt",text="no programs here")
    p,error:=project.open(root,"")
    defer project.close(&p)
    testing.expect_value(t,error.code,project.Error_Code.None)
    testing.expect_value(t,project.shader_generation_find(root,context.temp_allocator),"")

    job:=shaders_run(&p)
    testing.expect_value(t,job.result.status,Shaders_Status.None)
    testing.expect(t,shaders_poll(job))
    shaders_destroy(job)
    testing.expect(t,!os.exists(project.shader_generation(root,context.temp_allocator)),"nothing is created for a project without programs")

    shaders_write(t,root,".mirai","shaders","manifest.json",text="{}")
    shaders_write(t,root,".mirai","shaders","blit.frag.spv",text="code")
    testing.expect_value(t,project.shader_generation_find(root,context.temp_allocator),project.shader_generation(root,context.temp_allocator))
    job=shaders_run(&p)
    testing.expect_value(t,job.result.status,Shaders_Status.None)
    shaders_destroy(job)
    testing.expect_value(t,project.shader_generation_find(root,context.temp_allocator),"")
    shaders_destroy(nil)
}

@(test)
shaders_that_cannot_be_generated_say_why_and_leave_what_was_published :: proc(t:^testing.T) {
    root:=base.test_folder(t,"build-shaders")
    if root=="" {return}
    engine:=base.test_folder(t,"build-shaders")
    if engine=="" {return}
    shaders_fixture(t,root,true)
    shaders_write(t,root,".mirai","shaders","manifest.json",text="{}")

    // Without the root of the engine there is nothing to compile with.
    p,error:=project.open(root,"")
    testing.expect_value(t,error.code,project.Error_Code.None)
    job:=shaders_run(&p)
    testing.expect_value(t,job.result.status,Shaders_Status.Failed)
    testing.expect(t,job.result.message!="")
    shaders_destroy(job)
    project.close(&p)

    // An engine folder without shaders or tools: the generation fails on its
    // thread with the message of the generator, and nothing is replaced.
    p,error=project.open(root,engine)
    defer project.close(&p)
    testing.expect_value(t,error.code,project.Error_Code.None)
    job=shaders_start(&p)
    result:=shaders_wait(job)
    testing.expect_value(t,result.status,Shaders_Status.Failed)
    testing.expect(t,result.message!="",result.message)
    // On a machine without Slang the message names the tool and how to get it.
    if _,installed:=shaders.tool_find(engine,.Slangc,context.temp_allocator);!installed {
        testing.expect(t,strings.contains(result.message,"slangc") && strings.contains(result.message,"mirai setup slang"),result.message)
    }
    testing.expect_value(t,result.output,project.shader_generation(root,context.temp_allocator))
    testing.expect(t,shaders_poll(job))
    shaders_destroy(job)
    manifest,_:=os.read_entire_file(project.path(root,".mirai/shaders/manifest.json",allocator=context.temp_allocator),context.temp_allocator)
    testing.expect_value(t,string(manifest),"{}")
}

// A job started to launch a run leaves idle the stages only the tools of an
// editor run, with those the caller names, and publishes the others as the
// output first; one started otherwise waits for the whole generation. A
// project none of whose materials draws layers is generated unlayered.
@(test)
shaders_of_a_launch_go_out_before_those_of_the_tools :: proc(t:^testing.T) {
    root:=base.test_folder(t,"build-shaders")
    if root=="" {return}
    engine:=base.test_folder(t,"build-shaders")
    if engine=="" {return}
    shaders_fixture(t,root,true)
    p,error:=project.open(root,engine)
    defer project.close(&p)
    testing.expect_value(t,error.code,project.Error_Code.None)
    Case :: struct{name:string,idle:[]string,launch:bool,count:int}
    for c in ([]Case{
        {"a build",{},false,0},
        {"a launch",{},true,len(abi.TOOL_STAGES)},
        {"an editor",{"sky.comp"},false,1},
        {"a launched editor",{"sky.comp"},true,1+len(abi.TOOL_STAGES)},
    }) {
        job:=shaders_start(&p,idle=c.idle,launch=c.launch)
        shaders_wait(job)
        testing.expectf(t,job.options.publish_active==c.launch,"%s: published early: %v",c.name,job.options.publish_active)
        testing.expectf(t,len(job.options.idle)==c.count,"%s: %d idle stages, %d expected",c.name,len(job.options.idle),c.count)
        for stage in abi.TOOL_STAGES {
            idle:=false
            for name in job.options.idle {idle||=name==stage}
            testing.expectf(t,idle==c.launch,"%s: %s idle: %v",c.name,stage,idle)
        }
        testing.expectf(t,job.options.unlayered,"%s: no material draws layers",c.name)
        testing.expect(t,!shaders_published(job))
        shaders_destroy(job)
    }
}

// A shipped game carries the catalog, the code of this system and a manifest
// that keeps every stage of the engine, without the code of those only the
// tools of an editor run nor what they were compiled for a program as.
@(test)
a_game_carries_the_manifest_the_catalog_and_the_code_of_its_system_but_no_tools :: proc(t:^testing.T) {
    root:=base.test_folder(t,"build-shaders")
    if root=="" {return}
    copies:=make([dynamic]Copy,context.temp_allocator)
    testing.expect(t,shaders_copies(&copies,root,"ship",context.temp_allocator)==nil)
    testing.expect_value(t,len(copies),0)
    entry :: proc(name:string) -> abi.Shader_Entry {return {id=name,name=name,spv=strings.concatenate({name,".spv"},context.temp_allocator),msl=strings.concatenate({name,".metal"},context.temp_allocator),entry="main0"}}
    manifest:=abi.Shader_Manifest{
        shaders=[]abi.Shader_Entry{entry("blit.frag"),entry("thumbnail.vert"),entry("thumbnail_values.frag"),entry("custom_pass_cost.comp"),entry("thumbnail_impostor.frag")},
        program_stages=[]abi.Shader_Entry{
            entry("thumbnail__Grass_Tall.frag"),entry("thumbnail__Grass_Tall_impostor.frag"),
            entry("translucent__Grass_Tall_cost.frag"),entry("translucent__Unlisted_cost.frag"),
            entry("thumbnail__Unlisted_values.frag"),entry("ui__Grass_Tall.frag"),
        },
        extensions=[]abi.Shader_Entry{entry("lens_final.comp"),entry("foliage_cost.comp"),entry("plugin_thumbnail.frag")},
    }
    catalog:=abi.Shader_Catalog{programs=[]abi.Program{{id=1,name="Grass_Tall",domain=.Surface}}}
    manifest_text,_:=serial.text_encode(manifest,.Pretty,context.temp_allocator)
    catalog_text,_:=serial.text_encode(catalog,.Pretty,context.temp_allocator)
    shaders_write(t,root,".mirai","shaders","manifest.json",text=string(manifest_text))
    shaders_write(t,root,".mirai","shaders","catalog.json",text=string(catalog_text))
    shipped:=shaders_copies(&copies,root,"ship",context.temp_allocator)
    CODE :: ".metal" when ODIN_OS==.Darwin else ".spv"
    want:=[]string{"blit.frag"+CODE,"thumbnail.vert"+CODE,"thumbnail_impostor.frag"+CODE,"thumbnail__Grass_Tall_impostor.frag"+CODE,"lens_final.comp"+CODE,"catalog.json"}
    testing.expect_value(t,len(copies),len(want))
    for name in want {
        found:=false
        for copy in copies {
            found|=copy.from==project.path(root,".mirai/shaders",name,allocator=context.temp_allocator) && copy.to==project.path("ship/shaders",name,allocator=context.temp_allocator) && !copy.folder
        }
        testing.expect(t,found,name)
    }
    read:abi.Shader_Manifest
    testing.expect_value(t,serial.text_decode(string(shipped),&read,context.temp_allocator),"")
    if !testing.expect_value(t,len(read.shaders),5) || !testing.expect_value(t,len(read.program_stages),1) || !testing.expect_value(t,len(read.extensions),1) {return}
    testing.expect_value(t,read.shaders[0].msl,"blit.frag.metal")
    testing.expect_value(t,read.shaders[1].msl,"thumbnail.vert.metal")
    testing.expect_value(t,read.shaders[2].name,"thumbnail_values.frag")
    testing.expect_value(t,read.shaders[2].msl,"")
    testing.expect_value(t,read.shaders[2].spv,"")
    testing.expect_value(t,read.shaders[3].name,"custom_pass_cost.comp")
    testing.expect_value(t,read.shaders[3].spv,"")
    testing.expect_value(t,read.shaders[4].msl,"thumbnail_impostor.frag.metal")
    testing.expect_value(t,read.program_stages[0].name,"thumbnail__Grass_Tall_impostor.frag")
    testing.expect_value(t,read.extensions[0].name,"lens_final.comp")
    // Editor generation on disk stays intact.
    editor_manifest,_:=os.read_entire_file(project.path(root,".mirai/shaders/manifest.json",allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,strings.contains(string(editor_manifest),"translucent__Grass_Tall_cost.frag"))
    testing.expect(t,strings.contains(string(editor_manifest),"thumbnail_values.frag"))
}
