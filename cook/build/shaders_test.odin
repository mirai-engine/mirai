package build

import "core:encoding/endian"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:cook/shaders"
import "mirai:project"
import "mirai:render/abi"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:std/subprocess"
import "mirai:store"

@(private="file")
shaders_write :: proc(t:^testing.T,parts:..string,text:="") {
    file:=project.path(..parts,allocator=context.temp_allocator)
    directory:=file[:strings.last_index_byte(file,'/')]
    testing.expect(t,os.make_directory_all(directory)==nil)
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

    testing.expect(t,shaders_current(&p))
    job:=shaders_start(&p)
    testing.expect(t,job.worker==nil && shaders_poll(job))
    testing.expect_value(t,shaders_wait(job).status,Shaders_Status.Up_To_Date)
    testing.expect_value(t,job.result.output,project.shader_generation(root,context.temp_allocator))
    shaders_destroy(job)
    testing.expect(t,!os.exists(project.shader_generation(root,context.temp_allocator)),"nothing is created for a project without programs")

    shaders_write(t,root,".mirai","shaders","manifest.json",text="{}")
    shaders_write(t,root,".mirai","shaders","blit.frag.spv",text="code")
    testing.expect_value(t,project.shader_generation_find(root,context.temp_allocator),project.shader_generation(root,context.temp_allocator))
    testing.expect(t,!shaders_current(&p))
    job=shaders_run(&p)
    testing.expect_value(t,job.result.status,Shaders_Status.None)
    shaders_destroy(job)
    testing.expect_value(t,project.shader_generation_find(root,context.temp_allocator),"")
    shaders_destroy(nil)
}

@(test)
a_current_project_generation_needs_no_worker_except_for_staged_outputs :: proc(t:^testing.T) {
    engine:=project.path_absolute(#directory+"../..",context.temp_allocator)
    if _,found:=shaders.tool_find(engine,.Slangc,context.temp_allocator);!found {return}
    root:=base.test_folder(t,"current-shaders")
    if root=="" {return}
    m:=project.manifest_default("Shader Game")
    shaders_write(t,root,project.PROJECT_FILE,text=project.manifest_text(&m,context.temp_allocator))
    shaders_write(t,root,"shaders","pulse.comp.slang",text=BINDINGS_STAGE)
    p,error:=project.open(root,engine)
    defer project.close(&p)
    if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    made:=shaders_run(&p)
    defer shaders_destroy(made)
    if !testing.expect(t,made.result.status==.Built,made.result.message) {return}
    testing.expect(t,shaders_current(&p))
    for launch in ([]bool{false,true}) {
        job:=shaders_start(&p,launch=launch)
        testing.expect(t,job.worker==nil && shaders_poll(job))
        testing.expect(t,shaders_wait(job).status==.Up_To_Date && job.result.features==made.result.features)
        shaders_destroy(job)
    }
    for first in ([]bool{false,true}) {
        stage:=[]string{"pulse.comp"}
        job:=shaders_start(&p,first=stage if first else nil,idle=nil if first else stage)
        testing.expect(t,job.worker!=nil)
        shaders_destroy(job)
    }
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

// A shipped game carries the catalog, a compact manifest that keeps every stage
// of the engine and the code of this system in one pack, in its order, without
// the code of those only the tools of an editor run nor what they were
// compiled for a program as.
@(test)
a_game_carries_the_manifest_the_catalog_and_the_code_of_its_system_but_no_tools :: proc(t:^testing.T) {
    root:=base.test_folder(t,"build-shaders")
    if root=="" {return}
    copies:=make([dynamic]Copy,context.temp_allocator)
    none,none_pack,none_read:=shaders_copies(&copies,root,"ship",context.temp_allocator)
    testing.expect(t,none==nil && none_pack==nil && none_read)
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
    // Only the code of a stage the game keeps is read: it is the only one there.
    kept:=[]string{"blit.frag","thumbnail.vert","thumbnail_impostor.frag","thumbnail__Grass_Tall_impostor.frag","lens_final.comp"}
    for name in kept {
        // variadic_named_any: the texts are made before the calls.
        metal,spirv:=fmt.tprintf("msl %s",name),fmt.tprintf("spirv %s",name)
        shaders_write(t,root,".mirai","shaders",fmt.tprintf("%s.metal",name),text=metal)
        shaders_write(t,root,".mirai","shaders",fmt.tprintf("%s.spv",name),text=spirv)
    }
    shipped,_,shipped_read:=shaders_copies(&copies,root,"ship",context.temp_allocator)
    testing.expect(t,shipped_read)
    testing.expect(t,!strings.contains(string(shipped),"\n"),"the manifest is compact")
    if testing.expect_value(t,len(copies),1) {
        testing.expect_value(t,copies[0].from,project.path(root,".mirai/shaders/catalog.json",allocator=context.temp_allocator))
        testing.expect_value(t,copies[0].to,project.path("ship/shaders/catalog.json",allocator=context.temp_allocator))
    }
    read:abi.Shader_Manifest
    testing.expect_value(t,serial.text_decode(string(shipped),&read,context.temp_allocator),"")
    if !testing.expect_value(t,len(read.shaders),5) || !testing.expect_value(t,len(read.program_stages),1) || !testing.expect_value(t,len(read.extensions),1) {return}
    for backend in shaders.Backend {
        selected:=make([dynamic]Copy,context.temp_allocator)
        encoded,pack,_:=shaders_copies(&selected,root,"ship",context.temp_allocator,backend)
        // The 7 entries of the manifest in its order, those without code empty.
        prefix:="msl " if backend==.Metal else "spirv "
        want:=[]string{"blit.frag","thumbnail.vert","","","thumbnail_impostor.frag","thumbnail__Grass_Tall_impostor.frag","lens_final.comp"}
        if testing.expect(t,len(pack)>=4*(len(want)+1)) && testing.expect_value(t,int(endian.unchecked_get_u32le(pack)),len(want)) {
            total,want_code:=0,strings.builder_make(context.temp_allocator)
            for name,at in want {
                size:=int(endian.unchecked_get_u32le(pack[4*(at+1):]))
                testing.expect_value(t,size,0 if name=="" else len(prefix)+len(name))
                if name!="" {strings.write_string(&want_code,prefix);strings.write_string(&want_code,name)}
                total+=size
            }
            code:=make([]u8,total,context.temp_allocator)
            decoder:asset.Stream_Decoder
            testing.expect(t,asset.stream_decoder_init(&decoder,context.temp_allocator)==.None)
            testing.expect_value(t,asset.unpack_stages(&decoder,pack[4*(len(want)+1):],code),asset.Error.None)
            asset.stream_decoder_destroy(&decoder)
            testing.expect_value(t,string(code),strings.to_string(want_code))
        }
        target:abi.Shader_Manifest
        testing.expect_value(t,serial.text_decode(string(encoded),&target,context.temp_allocator),"")
        for i in ([]int{0,1,4}) {
            stage:=target.shaders[i]
            metal:=fmt.tprintf("%s.metal",stage.name)
            spirv:=fmt.tprintf("%s.spv",stage.name)
            testing.expect_value(t,stage.msl,backend==.Metal?metal:"")
            testing.expect_value(t,stage.spv,backend==.Vulkan?spirv:"")
        }
        testing.expect_value(t,len(selected),1)
    }
    testing.expect_value(t,read.shaders[1].name,"thumbnail.vert")
    testing.expect_value(t,read.shaders[2].name,"thumbnail_values.frag")
    testing.expect_value(t,read.shaders[2].msl,"")
    testing.expect_value(t,read.shaders[2].spv,"")
    testing.expect_value(t,read.shaders[3].name,"custom_pass_cost.comp")
    testing.expect_value(t,read.shaders[3].spv,"")
    testing.expect_value(t,read.shaders[4].name,"thumbnail_impostor.frag")
    testing.expect_value(t,read.program_stages[0].name,"thumbnail__Grass_Tall_impostor.frag")
    testing.expect_value(t,read.extensions[0].name,"lens_final.comp")
    // Editor generation on disk stays intact.
    editor_manifest,_:=os.read_entire_file(project.path(root,".mirai/shaders/manifest.json",allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,strings.contains(string(editor_manifest),"translucent__Grass_Tall_cost.frag"))
    testing.expect(t,strings.contains(string(editor_manifest),"thumbnail_values.frag"))
}

// The Odin bindings of the shaders go into a package of their own beside
// the Odin code of each owner: game/shaders for the project, runtime/shaders
// for each plugin whose Slang sources the generation reads. An owner without
// that Odin part has none.
@(test)
shader_bindings_go_beside_the_odin_code_of_each_owner :: proc(t:^testing.T) {
    root:=base.test_folder(t,"build-shaders")
    if root=="" {return}
    shaders_fixture(t,root,true)
    shaders_write(t,root,"game","game.odin",text="package game\n")
    glow:project.Plugin_Manifest
    base.text_set(glow.name[:],"glow")
    base.text_set(glow.version[:],"1.0.0")
    glow.parts={.Shaders,.Runtime}
    shaders_write(t,root,"plugins","glow",project.PLUGIN_FILE,text=project.plugin_text(&glow,context.temp_allocator))
    shaders_write(t,root,"plugins","glow","runtime","glow.odin",text="package glow\n")
    p,error:=project.open(root,"")
    defer project.close(&p)
    testing.expect_value(t,error.code,project.Error_Code.None)
    sources,_:=shader_sources(&p,context.temp_allocator)
    targets:=shader_bindings(&p,sources,context.temp_allocator)
    if !testing.expect_value(t,len(targets),2) {return}
    testing.expect_value(t,targets[0],shaders.Bindings_Target{folder=project.path(root,"game/shaders",allocator=context.temp_allocator)})
    testing.expect_value(t,targets[1],shaders.Bindings_Target{plugin="glow",folder=project.path(root,"plugins/glow/runtime/shaders",allocator=context.temp_allocator)})
    testing.expect_value(t,shaders.bindings_package("glow",context.temp_allocator),"glow_shaders")
    testing.expect_value(t,shaders.bindings_package("",context.temp_allocator),"game_shaders")
    os.remove_all(project.path(root,"plugins/glow/runtime",allocator=context.temp_allocator))
    testing.expect_value(t,len(shader_bindings(&p,sources,context.temp_allocator)),1)
}

@(private="file")
BINDINGS_STAGE :: `#include "native.slang"
#include "common.slang"
struct Pulse_Params { float3 center; float radius; uint count; };
struct Pulse_Row { float3 position; float2 size; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Pulse_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<Pulse_Row> rows : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<float4> moved : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[shader("compute")]
[numthreads(64, 1, 1)]
void main(uint3 id : SV_DispatchThreadID) {
    if (id.x >= params.count) return;
    moved[id.x] = float4(rows[id.x].position * params.radius + params.center, rows[id.x].size.x);
}
`

@(private="file")
BINDINGS_WIND :: "//! mirai frame Wind_Frame wind\nstruct Wind_Frame {float3 direction; float speed;};\n"

@(private="file")
BINDINGS_GLOW :: `//! mirai surface Glow
//! parameter amount {"default":0.5,"min":0,"max":1}
//! parameter tint {"default":[1,0.5,0.25],"min":0,"max":1,"color":true}
namespace Glow {struct Parameters {float amount; float3 tint;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {Mirai_Surface s=mirai_surface_default(ctx);s.base_color=p.tint*p.amount;return s;}}
`

// The code of a game, built against the engine, uses what its build writes from
// its Slang sources before the Odin compiles: typed values of a program on an
// entity, typed params and rows of a pass and its frame constants.
@(private="file")
BINDINGS_GAME :: `package game

import "shaders"
import render "mirai:engine/render"

#assert(shaders.SLOT_PULSE_ROWS==2 && shaders.SLOT_PULSE_MOVED==0)

glow_entity :: proc(values:^render.Material_Values,live:^render.Material_Live) -> bool {
    glow:=shaders.GLOW_DEFAULTS
    glow.amount=0.8
    return shaders.glow_set(values,glow) && shaders.glow_set_tint(values,{1,0,0},1) && shaders.glow_set_amount(live,0.2)
}

river_entity :: proc(values:^render.Material_Values,live:^render.Material_Live) -> bool {
    river:=shaders.RIVER_DEFAULTS
    render.material_value_drop(live,shaders.RIVER_TINT,1)
    return shaders.river_set_tint(values,river.tint) && shaders.river_set_tint(live,{1,0,0},1)
}

pulse :: proc(pass:^render.Pass,rows:[]shaders.Pulse_Row) -> bool {
    return shaders.pulse_params(pass,{center={1,2,3},radius=4,count=u32(len(rows))}) && shaders.pulse_upload_rows(pass,rows) && shaders.frame_write_wind(pass,{direction={1,0,0},speed=2})
}
`

// A parameter the program does not declare.
@(private="file")
BINDINGS_TYPO :: `package game

import "shaders"
import render "mirai:engine/render"

typo :: proc(values:^render.Material_Values) -> bool {return shaders.glow_set_amout(values,1)}
`

@(test)
a_game_compiles_against_the_bindings_its_build_generates :: proc(t:^testing.T) {
    engine:=slashes(project.path_absolute(#directory+"../..",context.temp_allocator),context.temp_allocator)
    if _,found:=shaders.tool_find(engine,.Slangc,context.temp_allocator);!found {log.warn("slangc is not installed: the bindings are not compiled");return}
    compiler,found:=compiler_find(engine,context.temp_allocator)
    if !testing.expect(t,found,"no Odin compiler") {return}
    root:=base.test_folder(t,"build-bindings")
    if root=="" {return}
    m:=project.manifest_default("Bound Game")
    shaders_write(t,root,project.PROJECT_FILE,text=project.manifest_text(&m,context.temp_allocator))
    shaders_write(t,root,"shaders","pulse.comp.slang",text=BINDINGS_STAGE)
    shaders_write(t,root,"shaders","wind.slang",text=BINDINGS_WIND)
    shaders_write(t,root,"shaders","glow.slang",text=BINDINGS_GLOW)
    // A vector past the entity's override capacity still has a typed setter and a default.
    river:=strings.builder_make(context.temp_allocator)
    strings.write_string(&river,"//! mirai surface River\n")
    for i in 0..<abi.INSTANCE_VALUES_MAX {fmt.sbprintf(&river,"//! parameter v%d {{\"default\":0}}\n",i)}
    strings.write_string(&river,"//! parameter tint {\"default\":[1,0.5,0.25]}\nnamespace River {struct Parameters {")
    for i in 0..<abi.INSTANCE_VALUES_MAX {fmt.sbprintf(&river,"float v%d; ",i)}
    strings.write_string(&river,"float3 tint;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return mirai_surface_default(ctx);}}\n")
    shaders_write(t,root,"shaders","river.slang",text=strings.to_string(river))
    shaders_write(t,root,"game","game.odin",text=BINDINGS_GAME)
    p,error:=project.open(root,engine)
    defer project.close(&p)
    if !testing.expect_value(t,error.code,project.Error_Code.None) {return}
    // What a build writes before the Odin compiles: no generation of the shaders yet.
    file:=project.path(root,"game/shaders",shaders.BINDINGS_FILE,allocator=context.temp_allocator)
    written,problem:=shader_bindings_write(&p,context.temp_allocator)
    testing.expect(t,problem=="" && len(written)==1 && written[0]==file,"the build names the bindings it wrote")
    testing.expect(t,!os.exists(project.shader_generation(root,context.temp_allocator)),"without compiling the code of a stage")
    // The compiler also checks the test declarations in engine/render's imports.
    game:=project.path(root,"game",allocator=context.temp_allocator)
    stamp:=project.path(root,"worlds.stamp",allocator=context.temp_allocator)
    errors:=test_worlds_write(engine,root,{game},true,stamp,context.temp_allocator)
    if !testing.expectf(t,len(errors)==0,"%v",errors) {return}

    check :: proc(compiler,engine,root:string) -> (ok:bool,said:string) {
        command:=[]string{compiler,"check",project.path(root,"game",allocator=context.temp_allocator),fmt.tprintf("-collection:mirai=%s",engine),fmt.tprintf("-collection:kai=%s",engine),fmt.tprintf("-custom-attribute:%s",CUSTOM_ATTRIBUTES),"-no-entry-point"}
        state,_,errors,run_error:=subprocess.exec({command=command,env=child_environment(engine,context.temp_allocator)},context.temp_allocator)
        return run_error==nil && state.exit_code==0,string(errors)
    }
    compiled,said:=check(compiler,engine,root)
    testing.expectf(t,compiled,"the game compiles against its bindings:\n%s",said)

    // A field added to the params of a stage is in the Odin the same build compiles.
    widened,_:=strings.replace(BINDINGS_STAGE,"uint count;","uint count; float fade;",1,context.temp_allocator)
    shaders_write(t,root,"shaders","pulse.comp.slang",text=widened)
    shaders_write(t,root,"game","fade.odin",text="package game\n\nimport \"shaders\"\n\nfaded :: proc() -> shaders.Pulse_Params {return {fade=0.5}}\n")
    written,problem=shader_bindings_write(&p,context.temp_allocator)
    testing.expect(t,problem=="" && len(written)==1,"a changed interface writes them again")
    compiled,said=check(compiler,engine,root)
    testing.expectf(t,compiled,"the game compiles against the new field at once:\n%s",said)

    // An edit of the body of a stage leaves the file as it was, its time too: no Odin compiles again.
    text,_:=os.read_entire_file(file,context.temp_allocator)
    stamped,_:=os.modification_time_by_path(file)
    body,_:=strings.replace(widened,"rows[id.x].size.x","rows[id.x].size.y",1,context.temp_allocator)
    shaders_write(t,root,"shaders","pulse.comp.slang",text=body)
    written,problem=shader_bindings_write(&p,context.temp_allocator)
    testing.expect(t,problem=="" && len(written)==0,"a body edit writes nothing")
    again,_:=os.read_entire_file(file,context.temp_allocator)
    later,_:=os.modification_time_by_path(file)
    testing.expect(t,string(again)==string(text) && later==stamped,"the bindings stay as they were")

    // A typo is an error of the compiler, not a value that does nothing.
    shaders_write(t,root,"game","typo.odin",text=BINDINGS_TYPO)
    compiled,said=check(compiler,engine,root)
    testing.expectf(t,!compiled && strings.contains(said,"glow_set_amout"),"a typo does not compile:\n%s",said)
}

// A generation for development leaves the stages of the rays traced by
// software for when they are asked for where the last runs of the project
// traced by hardware alone: always on Metal, and on Vulkan by the pipelines
// those runs bound.
@(test)
generation_for_development_defers_what_the_runs_of_the_project_do_not_run :: proc(t:^testing.T) {
    root:=base.test_folder(t,"deferred")
    if root=="" {return}
    p:project.Project
    p.root=root
    keys:=project.cache_path(root,project.PIPELINE_KEYS_CACHE,allocator=context.temp_allocator)
    Case :: struct {name,keys:string,software:bool}
    for c in ([]Case{
        {"no run kept its pipelines","",false},
        {"runs traced by hardware","mirai pipeline keys 2\n20000 direct_filter hardware - unlisted\n20000 translucent hardware Water\n",true},
        {"a run traced by software","mirai pipeline keys 2\n20000 direct_filter hardware -\n20001 direct_filter software -\n",false},
        {"only stages of extensions","mirai pipeline keys 2\n20000 extension Light fog_light_hw.comp - - Opaque 0 0 None\n",false},
    }) {
        os.remove(keys)
        if c.keys!="" {shaders_write(t,keys,text=c.keys)}
        deferred:=shaders_deferred(&p)
        software:=c.software || shaders.HOST_BACKEND==.Metal
        testing.expectf(t,deferred==({.Software_Rays} if software else {}),"%s: %v",c.name,deferred)
    }
}
