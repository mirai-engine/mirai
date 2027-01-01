package shaders

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:project"
import "mirai:render/abi"
import "mirai:std/base"
import "mirai:std/serial"

// The programs of shaders/materials: a source that declares one in its first
// line (//! mirai <domain> <name>) gives one.
@(private)
builtin_programs :: proc() -> int {
    count:=0
    folder:=path_join(path_clean(ENGINE_ROOT,context.temp_allocator),"shaders/materials",allocator=context.temp_allocator)
    for path in listing_read(folder,true,context.temp_allocator).files {
        data,_:=os.read_entire_file(path,context.temp_allocator)
        if strings.has_prefix(string(data),"//! mirai ") {count+=1}
    }
    return count
}

// The Surface programs of shaders/materials, by name.
@(private)
builtin_surface_programs :: proc() -> []string {
    names:=make([dynamic]string,context.temp_allocator)
    folder:=path_join(path_clean(ENGINE_ROOT,context.temp_allocator),"shaders/materials",allocator=context.temp_allocator)
    for path in listing_read(folder,true,context.temp_allocator).files {
        data,_:=os.read_entire_file(path,context.temp_allocator)
        if said:=program_directives(string(data));said.domain=="surface" && said.name!="" {append(&names,said.name)}
    }
    return names[:]
}

// The modules of the engine's includes, which a cold catalog compiles (modules_compile).
@(private)
engine_modules :: proc() -> int {
    count:=0
    for folder in ENGINE_INCLUDES {
        directory:=path_join(path_clean(ENGINE_ROOT,context.temp_allocator),folder,allocator=context.temp_allocator)
        for path in listing_read(directory,false,context.temp_allocator).files {
            data,_:=os.read_entire_file(path,context.temp_allocator)
            if _,declared:=module_declared(string(data));declared && strings.has_suffix(path,".slang") {count+=1}
        }
    }
    return count
}

// A project folder with shaders/, and what generating its catalog needs.
@(private="file")
Programs_Fixture :: struct {
    project,output,cache,slangc,version:string,
    runner:Runner,
}

@(private="file")
programs_fixture :: proc(t:^testing.T,f:^Programs_Fixture) -> bool {
    root:=path_clean(ENGINE_ROOT,context.temp_allocator)
    slangc,found:=tool_find(root,.Slangc,context.temp_allocator)
    if !found {log.warn("slangc is not installed: run `mirai setup slang`");return false}
    f.slangc=slangc
    runner_compiler(&f.runner,context.temp_allocator)
    version,ran:=tool_run(&f.runner,{slangc,"-version"},context.temp_allocator)
    testing.expect(t,ran,version)
    f.version=strings.trim_space(version)
    f.project=base.test_folder(t,"shaders")
    if f.project=="" {return false}
    f.output=path_join(f.project,"out",allocator=context.temp_allocator)
    f.cache=path_join(f.project,".mirai/shader-cache/reflection",allocator=context.temp_allocator)
    os.make_directory_all(path_join(f.project,"shaders",allocator=context.temp_allocator))
    f.runner.runs=0
    return true
}

@(private="file")
programs_of :: proc(f:^Programs_Fixture) -> (catalog:Catalog,problem:string) {
    defer runner_close(&f.runner)
    catalog,problem=programs_generate(&f.runner,path_clean(ENGINE_ROOT,context.temp_allocator),f.project,f.output,f.slangc,f.version,f.cache,allocator=context.temp_allocator)
    // A program left out is the problem of these tests; the others are published.
    if problem=="" && len(catalog.refused)>0 {problem=strings.join(catalog.refused," | ",context.temp_allocator)}
    return
}

@(private="file")
program_named :: proc(catalog:Catalog,name:string) -> (abi.Program,bool) {
    for program in catalog.programs {if program.name==name {return program,true}}
    return {},false
}

@(test)
programs_reflect_typed_parameters_defaults_and_portable_includes :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    fixture_write(t,f.project,"shaders/helpers.slang","float3 sample_color(float x) {return float3(x,x,x);}\n")
    fixture_write(t,f.project,"shaders/typed.slang",`//! mirai surface Fixture
//! parameter tint {"default":[1,0.5,0.25],"min":0,"max":10,"color":true,"group":"Look"}
//! parameter index {"default":-2,"min":-10,"max":10}
//! parameter map {"kind":"texture","srgb":true}
#include "helpers.slang"
namespace Fixture {
 struct Parameters {float3 tint;int index;bool enabled;uint map;}
 Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {
  Mirai_Surface s=mirai_surface_default(ctx);s.base_color=p.tint*sample_color(float(p.index));return s;
 }
}
`)
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    fixture,found:=program_named(catalog,"Fixture")
    testing.expect(t,found,"the program of the project is in the catalog")
    if !found {return}
    testing.expect_value(t,fixture.domain,abi.Program_Domain.Surface)
    testing.expect_value(t,fixture.source,"project/typed.slang")
    testing.expect_value(t,len(fixture.parameters),4)
    tint,index,enabled,texture:=fixture.parameters[0],fixture.parameters[1],fixture.parameters[2],fixture.parameters[3]
    testing.expect(t,tint.name=="tint" && tint.kind==.Float && tint.components==3 && tint.offset==0 && tint.color)
    testing.expect(t,tint.group=="Look" && index.group=="","a parameter keeps the group it names")
    testing.expect_value(t,tint.defaults,[4]f64{1,0.5,0.25,0})
    testing.expect_value(t,index.offset,12)
    testing.expect_value(t,index.kind,abi.Program_Kind.Int)
    testing.expect_value(t,index.defaults[0],-2)
    testing.expect_value(t,index.min,-10)
    testing.expect_value(t,enabled.defaults[0],0)
    testing.expect_value(t,enabled.min,-1e20)
    testing.expect(t,texture.kind==.Texture && texture.srgb && !texture.normal)
    // The built-in programs come first, in the order of their files.
    testing.expect_value(t,catalog.programs[0].name,"ColorGrade")
    testing.expect_value(t,catalog.programs[0].id,u32(1))
    testing.expect_value(t,int(fixture.id),len(catalog.programs))

    own_bytes,_:=os.read_entire_file(path_join(f.output,"include",SURFACE_FOLDER,"Fixture",SURFACE_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    own:=string(own_bytes)
    testing.expect(t,!strings.contains(own,f.project),"the include of a program does not name the folder of the project")
    testing.expect(t,strings.contains(own,"#include \"programs/project/typed.slang\""))
    testing.expect(t,strings.contains(own,"    p.tint=float3(packed[0].x,packed[0].y,packed[0].z);\n    p.index=asint(packed[0].w);\n    p.enabled=(asuint(packed[1].x)!=0);\n    p.map=asuint(packed[1].y);\n"),own)
    testing.expect(t,strings.contains(own,"value=Fixture::evaluate(ctx,mirai_load_Fixture(packed));return true;"),own)
    testing.expect(t,!strings.contains(own,"screen_blur") && !strings.contains(own,"color_grade"),"the include of a program has that program alone")
    dispatch_bytes,_:=os.read_entire_file(path_join(f.output,"include",SURFACE_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    dispatch:=string(dispatch_bytes)
    testing.expect(t,!strings.contains(dispatch,"Fixture") && strings.contains(dispatch,"{return false;}"),"the include of the generation evaluates no program")
    post_bytes,_:=os.read_entire_file(path_join(f.output,"include",POSTPROCESS_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    post:=string(post_bytes)
    testing.expect(t,strings.contains(post,"programs/builtin/color_grade.slang") && strings.contains(post,"    case 1: return ColorGrade::evaluate(ctx,mirai_load_ColorGrade(packed));"),post)
    testing.expect(t,!strings.contains(post,"Fixture") && !strings.contains(post,"ui_shine.slang") && !strings.contains(post,"mirai_evaluate_program"))
    testing.expect(t,os.is_file(path_join(f.output,"include/programs/project/helpers.slang",allocator=context.temp_allocator)),"the generation carries the sources it includes")
    testing.expect(t,os.is_file(path_join(f.output,"include/programs/builtin/color_grade.slang",allocator=context.temp_allocator)))
    stored,_:=os.read_entire_file(path_join(f.output,abi.SHADER_CATALOG,allocator=context.temp_allocator),context.temp_allocator)
    read:abi.Shader_Catalog
    testing.expect_value(t,serial.text_decode(string(stored),&read,context.temp_allocator),"")
    testing.expect(t,len(read.programs)==len(catalog.programs) && read.programs[len(read.programs)-1].parameters[0].defaults==tint.defaults,"the catalog reads back as it was written")

    first:=catalog.fingerprint
    fixture_write(t,f.project,"shaders/helpers.slang","float3 sample_color(float x) {return float3(2*x,x,x);}\n")
    catalog,problem=programs_of(&f)
    testing.expect_value(t,problem,"")
    testing.expect(t,catalog.fingerprint!=first,"a source a program includes changes the identity of the catalog")
}

// Hair_Fiber of the hair_fiber plugin, as a project that shows it on hair cards gets it: drawn
// as opaque, which is how a masked material is drawn too, and setting no alpha, so the mask map of
// such a material cuts its cards and the material is no Coverage error; with along_u among its
// parameters, a bool that starts off: strands down v, as most cards have them.
@(test)
hair_fiber_is_drawn_opaque_or_masked_and_names_the_axis_of_its_strands :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    source,read_error:=os.read_entire_file(path_join(ENGINE_ROOT,"plugins/hair_fiber/shaders/hair_fiber.slang",allocator=context.temp_allocator),context.temp_allocator)
    if !testing.expect(t,read_error==nil,"plugins/hair_fiber/shaders/hair_fiber.slang") {return}
    fixture_write(t,f.project,"shaders/hair_fiber.slang",string(source))
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    fiber,found:=program_named(catalog,"Hair_Fiber")
    if !testing.expect(t,found,"Hair_Fiber is in the catalog") {return}
    testing.expect_value(t,fiber.uses,abi.Program_Uses{.Opaque})
    testing.expect(t,!fiber.coverage,"it sets no alpha: a masked material may show it")
    testing.expect(t,fiber.standard,"it builds on the standard model of its material")
    Parameter :: struct{name:string,kind:abi.Program_Kind,default,min,max:f64}
    parameters:=[]Parameter{
        {"primary_roughness",.Float,0.25,0.08,1},{"secondary_roughness",.Float,0.42,0.08,1},{"lobe_shift",.Float,0.12,0,0.4},
        {"secondary_weight",.Float,0.45,0,1},{"backscatter",.Float,0.35,0,1},{"root_darkening",.Float,0.25,0,1},
        {"strand_detail",.Float,0.30,0,1},{"along_u",.Bool,0,-1e20,1e20},
    }
    if !testing.expect_value(t,len(fiber.parameters),len(parameters)) {return}
    for want,i in parameters {
        got:=fiber.parameters[i]
        testing.expectf(t,got.name==want.name && got.kind==want.kind && got.components==1 && got.defaults[0]==want.default && got.min==want.min && got.max==want.max,"%s: %v %v, default %v in %v to %v",want.name,got.name,got.kind,got.defaults[0],got.min,got.max)
    }
}

@(test)
programs_reject_a_default_of_another_type_or_out_of_range :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    Case :: struct {declaration,metadata,expected:string}
    cases:=[]Case{
        {"bool flag",`{"default":1}`,"invalid typed default"},
        {"uint flag",`{"default":-1}`,"invalid typed default"},
        {"uint flag",`{"default":1.5}`,"invalid typed default"},
        {"float flag",`{"default":2,"min":0,"max":1}`,"invalid typed default"},
        {"float flag",`{"default":"name"}`,"invalid typed default"},
        {"float3 flag",`{"default":[1,2]}`,"default must have 3 components"},
        {"float3 flag",`{"default":1}`,"default must have 3 components"},
        {"float flag",`{"kind":"texture"}`,"texture parameters must be uint"},
        {"float2 flag",`{"color":true}`,"a color is three floats"},
        {"float flag",`{"group":""}`,"group must be a name"},
        {"float flag",`{"group":3}`,"group must be a name"},
        {"float flag",`{"default":}`,"invalid parameter metadata"},
        {"float4x4 flag",`{}`,"only float/int/uint/bool scalars and vectors1..4 are supported"},
    }
    for c in cases {
        fixture_write(t,f.project,"shaders/bad.slang",fmt.tprintf("//! mirai surface Bad\n//! parameter flag %s\nnamespace Bad {{struct Parameters {{%s;}}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{return mirai_surface_default(ctx);}}}}\n",c.metadata,c.declaration))
        _,problem:=programs_of(&f)
        testing.expectf(t,strings.contains(problem,c.expected),"%s %s: %s",c.declaration,c.metadata,problem)
    }
}

@(test)
programs_reject_a_name_declared_twice_or_reserved :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    text:="//! mirai surface Duplicate\nnamespace Duplicate {struct Parameters {float amount;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return mirai_surface_default(ctx);}}\n"
    fixture_write(t,f.project,"shaders/a.slang",text)
    fixture_write(t,f.project,"shaders/b.slang",text)
    _,problem:=programs_of(&f)
    testing.expect(t,strings.contains(problem,"duplicate/reserved program name Duplicate"),problem)
    os.remove(path_join(f.project,"shaders/b.slang",allocator=context.temp_allocator))
    fixture_write(t,f.project,"shaders/a.slang","//! mirai postprocess pbr\nnamespace pbr {struct Parameters {float amount;};}\n")
    _,problem=programs_of(&f)
    testing.expect(t,strings.contains(problem,"duplicate/reserved program name pbr"),problem)
    fixture_write(t,f.project,"shaders/a.slang","//! mirai postprocess ColorGrade\nnamespace ColorGrade {struct Parameters {float amount;};}\n")
    _,problem=programs_of(&f)
    testing.expect(t,strings.contains(problem,"duplicate/reserved program name ColorGrade"),"a project cannot take the name of a built-in program")
}

@(test)
programs_take_parameter_ranges_within_the_bounds_of_the_loader :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    declare :: proc(t:^testing.T,f:^Programs_Fixture,lower,upper:string) {
        fixture_write(t,f.project,"shaders/range.slang",fmt.tprintf("//! mirai surface Range\n//! parameter amount {{\"min\":%s,\"max\":%s}}\nnamespace Range {{struct Parameters {{float amount;}}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{return mirai_surface_default(ctx);}}}}\n",lower,upper))
    }
    declare(t,&f,"-1e+30","1e+30")
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    program,found:=program_named(catalog,"Range")
    testing.expect(t,found)
    if !found {return}
    testing.expect_value(t,program.parameters[0].min,-1e30)
    for bounds in ([][2]string{{"-1e+31","1e+30"},{"-1e+30","1e+31"},{"false","1"},{"-1","true"},{"2","1"},{"\"0\"","1"}}) {
        declare(t,&f,bounds[0],bounds[1])
        _,problem=programs_of(&f)
        testing.expectf(t,strings.contains(problem,"invalid parameter range"),"%v: %s",bounds,problem)
    }
}

@(test)
programs_reuse_a_warm_reflection_and_reflect_again_only_what_changed :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    fixture_write(t,f.project,"shaders/helper.slang","float helper() {return 1;}\n")
    fixture_write(t,f.project,"shaders/helper.inc","#include \"parameters.h\"\n")
    fixture_write(t,f.project,"shaders/parameters.h","#include \"helper.slang\"\n")
    fixture_write(t,f.project,"shaders/fixture.slang","//! mirai surface Cached\n#include \"helper.inc\"\nnamespace Cached {struct Parameters {float amount;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return mirai_surface_default(ctx);}}\n")
    cold,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,f.runner.runs,reflections(cold)+engine_modules())
    f.runner.runs=0
    warm,_:=programs_of(&f)
    testing.expect_value(t,f.runner.runs,0)
    testing.expect_value(t,warm.fingerprint,cold.fingerprint)
    cached,found:=program_named(warm,"Cached")
    testing.expect(t,found && cached.size==16 && len(cached.parameters)==1 && cached.parameters[0].kind==.Float,"a cached reflection gives the same parameters")
    // The same program in another project, or another checkout, is the same entry.
    elsewhere:=base.test_folder(t,"shaders")
    if elsewhere=="" {return}
    for path in listing_read(path_join(f.project,"shaders",allocator=context.temp_allocator),true,context.temp_allocator).files {
        relative,_:=path_relative(path,f.project)
        data,_:=os.read_entire_file(path,context.temp_allocator)
        fixture_write(t,elsewhere,relative,string(data))
    }
    _,problem=programs_generate(&f.runner,path_clean(ENGINE_ROOT,context.temp_allocator),elsewhere,path_join(elsewhere,"out",allocator=context.temp_allocator),f.slangc,f.version,f.cache,allocator=context.temp_allocator)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,f.runner.runs,0)
    // A source no program includes changes the catalog but reflects nothing.
    fixture_write(t,f.project,"shaders/unrelated.slang","float unrelated() {return 2;}\n")
    _,problem=programs_of(&f)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,f.runner.runs,0)
    fixture_write(t,f.project,"shaders/helper.slang","float helper() {return 2;}\n")
    _,problem=programs_of(&f)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,f.runner.runs,3)
    // A cache file that is not what its hash says is reflected again.
    f.runner.runs=0
    entries,_:=os.read_all_directory_by_path(f.cache,context.temp_allocator)
    for entry in entries {
        data,_:=os.read_entire_file(entry.fullpath,context.temp_allocator)
        tampered,_:=strings.replace_all(string(data),"\"offset\": 0","\"offset\": 4",context.temp_allocator)
        write_file(entry.fullpath,transmute([]u8)tampered)
    }
    recovered,recover_problem:=programs_of(&f)
    testing.expect_value(t,recover_problem,"")
    testing.expect_value(t,f.runner.runs,reflections(recovered,probes=false))
    again,_:=program_named(recovered,"Cached")
    testing.expect_value(t,again.parameters[0].offset,0)
}

@(test)
parameter_metadata_publishes_a_new_catalog_without_reflecting_or_changing_dispatch :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    original:="//! mirai surface Metadata\n//! parameter tint {\"default\":[1,0.5,0.25],\"min\":0,\"max\":1,\"color\":false}\n//! parameter map {\"kind\":\"texture\",\"srgb\":false,\"normal\":false}\nnamespace Metadata {struct Parameters {float3 tint;uint map;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return mirai_surface_default(ctx);}}\n"
    fixture_write(t,f.project,"shaders/metadata.slang",original)
    first,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    if problem!="" {return}
    dispatch:=path_join(f.output,"include",SURFACE_FOLDER,"Metadata",SURFACE_INCLUDE,allocator=context.temp_allocator)
    before,_:=os.read_entire_file(dispatch,context.temp_allocator)
    changed,_:=strings.replace_all(original,"[1,0.5,0.25]","[0.25,0.5,1]",context.temp_allocator)
    for pair in ([][2]string{{"\"max\":1","\"max\":2"},{"\"color\":false","\"color\":true"},{"\"srgb\":false","\"srgb\":true"},{"\"normal\":false","\"normal\":true"}}) {
        changed,_=strings.replace_all(changed,pair[0],pair[1],context.temp_allocator)
    }
    fixture_write(t,f.project,"shaders/metadata.slang",changed)
    f.runner.runs=0
    next,next_problem:=programs_of(&f)
    testing.expect_value(t,next_problem,"")
    testing.expect_value(t,f.runner.runs,0)
    testing.expect(t,first.fingerprint!=next.fingerprint,"metadata is part of catalog identity")
    after,_:=os.read_entire_file(dispatch,context.temp_allocator)
    testing.expect_value(t,string(after),string(before))
    program,found:=program_named(next,"Metadata")
    testing.expect(t,found)
    if found {
        testing.expect(t,program.parameters[0].color && program.parameters[0].max==2)
        testing.expect_value(t,program.parameters[0].defaults[0],0.25)
        testing.expect(t,program.parameters[1].srgb && program.parameters[1].normal,"texture interpretation is refreshed")
    }
    invalid,_:=strings.replace_all(changed,"\"max\":2","\"max\":0",context.temp_allocator)
    fixture_write(t,f.project,"shaders/metadata.slang",invalid)
    f.runner.runs=0
    _,problem=programs_of(&f)
    testing.expect(t,strings.contains(problem,"invalid typed default"),"a reused layout still validates metadata")
    testing.expect_value(t,f.runner.runs,0)
}

@(test)
programs_without_a_project_are_the_built_in_ones :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    root:=path_clean(ENGINE_ROOT,context.temp_allocator)
    catalog,problem:=programs_generate(&f.runner,root,"",f.output,f.slangc,f.version,f.cache,allocator=context.temp_allocator)
    testing.expect_value(t,problem,"")
    testing.expect_value(t,len(catalog.programs),builtin_programs())
    domains:=make(map[string]abi.Program_Domain,context.temp_allocator)
    for program in catalog.programs {domains[program.name]=program.domain}
    testing.expect(t,domains["ColorGrade"]==.Postprocess && domains["Ui_Shine"]==.Ui,"each built-in program keeps the domain its source declares")
    // What the engine has committed is this catalog, byte for byte.
    committed,_:=os.read_entire_file(path_join(root,"shaders/build/catalog.json",allocator=context.temp_allocator),context.temp_allocator)
    generated,_:=os.read_entire_file(path_join(f.output,"catalog.json",allocator=context.temp_allocator),context.temp_allocator)
    if f.version==SLANG_VERSION {testing.expect(t,string(lf_bytes(committed))==string(generated),"catalog.json of the engine is reproduced")}
    testing.expect(t,!os.exists(path_join(f.output,"include/programs/project",allocator=context.temp_allocator)))
}

@(test)
program_declaration_and_metadata_lines_are_recognized :: proc(t:^testing.T) {
    said:=program_directives("// header\n//!   mirai   postprocess   Bloom_2  \nnamespace Bloom_2 {}\n//! mirai ui Other\n")
    testing.expect(t,said.domain=="postprocess" && said.name=="Bloom_2")
    said=program_directives("//! mirai ui Wipe\n")
    testing.expect(t,said.domain=="ui" && said.name=="Wipe")
    for text in ([]string{"//! mirai volume Fog\n"," //! mirai surface Indented\n","//! mirai surface 9lives\n","//! mirai surface Two Words\n","//!mirai surface Tight\n","// mirai surface Plain\n"}) {
        testing.expectf(t,program_directives(text).name=="","%q declares no program",text)
    }
    // One pass reads every directive: metadata, resources and stages in order, and what it says.
    said=program_directives("//! mirai vfx Swarm\n//! parameter speed {\"default\":1}\n//! resource ground grid\n  //! resource indented surface\n//! stage settle over ground\n  //! moves\n//! births\n")
    testing.expect(t,said.name=="Swarm" && len(said.metadata)==1 && said.metadata[0][0]=="speed" && said.metadata[0][1]=="{\"default\":1}")
    testing.expect(t,len(said.resources)==1 && said.resources[0][2]=="ground" && len(said.stages)==1 && said.stages[0][2]=="settle")
    testing.expect(t,said.moves && said.births && !said.prepare && said.vertex==nil)
    said=program_directives("//! mirai surface Sway\n//! vertex reach 0.5\n")
    testing.expect(t,len(said.vertex)==4 && said.vertex[2]=="reach" && said.vertex[3]=="0.5")
    field,value,found:=parameter_metadata("//! parameter tint {\"default\":[1,1,1]}  ")
    testing.expect(t,found && field=="tint" && value=="{\"default\":[1,1,1]}")
    for line in ([]string{"//! parameter tint","//! parameter tint [1]","//!parameter tint {}","// parameter tint {}","//! parameter {}"}) {
        _,_,found=parameter_metadata(line)
        testing.expectf(t,!found,"%q is no metadata",line)
    }
}

// The reflections a cold catalog runs: one for the Parameters of each
// program, and one more for the Attributes of a Vfx one.
@(private="file")
// The compilations of a cold reflection: a Surface program has its alpha
// and its context reads probed too (alpha_probe, surface_probe), unless the
// cache has them.
reflections :: proc(catalog:Catalog,probes:=true) -> (runs:int) {
    for program in catalog.programs {runs+=program.domain==.Vfx?2:probes && program.domain==.Surface?3:1}
    return
}

@(test)
surface_programs_report_the_model_and_subsurface_fields_of_their_code :: proc(t:^testing.T) {
    for c in ([]struct{source:string,standard,subsurface:bool}{
        {"s=mirai_surface_default(ctx);s.roughness=0.5;",false,false},
        {"s=mirai_surface_standard(ctx);",true,false},
        {"s=mirai_surface_default(ctx);s.subsurface_weight=p.weight;",false,true},
        {"/* mirai_surface_standard(ctx) */ s=mirai_surface_default(ctx); // subsurface_weight",false,false},
        {"s=mirai_surface_standard(ctx); // subsurface_weight\ns.subsurface_color=p.color;",true,false},
    }) {
        layers,standard,_,_:=program_surface_features(c.source)
        testing.expect_value(t,standard,c.standard)
        testing.expect_value(t,.Subsurface in layers,c.subsurface)
    }
}

@(test)
surface_hair_requires_the_switch_and_affects_probe_hits :: proc(t:^testing.T) {
    for c in ([]struct{body:string,hair:bool}{
        {"s.hair=true;",true},
        {"s.hair=p.enabled;s.hair_scatter=0.5;",true},
        {"s.hair_tangent=ctx.tangent.xyz;",false},
        {"// s.hair=true;",false},
        {"s.roughness=0.2;",false},
    }) {
        layers,_,_,gi:=program_surface_features(fmt.tprintf("s=mirai_surface_standard(ctx);%s",c.body))
        expected:asset.Material_Layers
        if c.hair {expected={.Hair}}
        testing.expect_value(t,layers,expected)
        testing.expect_value(t,gi,c.hair)
    }
}

@(test)
hair_programs_reflect_the_strand_layer :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    path:=path_join(ENGINE_ROOT,"plugins","hair_fiber","shaders","hair_fiber.slang",allocator=context.temp_allocator)
    data,err:=os.read_entire_file(path,context.temp_allocator)
    if !testing.expect(t,err==nil,path) {return}
    fixture_write(t,f.project,"shaders/hair_fiber.slang",string(data))
    catalog,problem:=programs_of(&f)
    if !testing.expect_value(t,problem,"") {return}
    program,ok:=program_named(catalog,"Hair_Fiber")
    testing.expect(t,ok && .Hair in program.layers && program.gi,"Hair_Fiber")
    testing.expect(t,.Diffuse_Transmission not_in program.layers)
}

// A Surface program gives every material the layers its source names, or with
// `//! optional layers` only those the material or the entity turns on.
@(test)
optional_layers_stay_off_the_materials_that_do_not_ask_for_them :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    BODY :: "namespace %s {{struct Parameters {{float3 tint;}}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{Mirai_Surface s=mirai_surface_default(ctx);s.stylized=true;return s;}}}}\n"
    fixture_write(t,f.project,"shaders/given.slang",fmt.tprintf("//! mirai surface Given\n"+BODY,"Given"))
    fixture_write(t,f.project,"shaders/asked.slang",fmt.tprintf("//! mirai surface Asked\n//! optional layers\n"+BODY,"Asked"))
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    given,has_given:=program_named(catalog,"Given")
    asked,has_asked:=program_named(catalog,"Asked")
    if !testing.expect(t,has_given && has_asked) {return}
    testing.expect_value(t,given.layers,asset.Material_Layers{.Stylized})
    testing.expect_value(t,asked.layers,asset.Material_Layers{})
}

// A Surface program has coverage when it sets alpha, whatever it reads it
// from: not when it keeps the alpha of the default material or of the
// standard model it builds on. It alone is compiled to cut its masked
// materials. After coverage, the opaque resolve only samples
// the maps its program needs.
@(test)
surface_programs_declare_coverage_and_resolve_only_the_maps_they_use :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    Case :: struct {name,body:string,coverage:bool}
    cases:=[]Case{
        {"Untouched","s.base_color=p.tint*mirai_sample_texture(ctx,p.map,ctx.uv0,ctx.lod).rgb;",false},
        {"Folded","float k=p.tint.x>0.5?1.0:1.0;s.base_color*=k;",false},
        {"Mapped","s.alpha=mirai_sample_texture(ctx,p.map,ctx.uv0,ctx.lod).a;",true},
        {"GroundAlpha","s.alpha=mirai_ground_color(ctx,ctx.world_position,float4(p.tint,s.alpha)).a;",true},
        {"Mixed","Mirai_Surface hole=s;hole.alpha=0.0;s=mirai_surface_mix(s,hole,p.tint.y);",true},
        {"Constant","s.alpha=0.25;",true},
        {"Built","s=mirai_surface_standard(ctx);s.emission+=p.tint;",false}, // the alpha of its material
        {"Rebuilt","s=mirai_surface_standard(ctx);s.alpha*=p.tint.z;",true},
        {"Specular","s.specular_factor=p.tint.x;",false},
        {"Unspecular","s.specular_factor = 0.0;",false},
    }
    for c in cases {
        fixture_write(t,f.project,fmt.tprintf("shaders/%s.slang",c.name),fmt.tprintf("//! mirai surface %s\n//! use opaque mask\nnamespace %s {{struct Parameters {{float3 tint;uint map;}}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{Mirai_Surface s=mirai_surface_default(ctx);%sreturn s;}}}}\n",c.name,c.name,c.body))
    }
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    for c in cases {
        program,found:=program_named(catalog,c.name)
        testing.expectf(t,found && program.coverage==c.coverage,"%s: coverage %v",c.name,program.coverage)
        testing.expectf(t,program.uses==(abi.Program_Uses{.Opaque,.Mask} if c.coverage else abi.Program_Uses{.Opaque}),"%s: only a program that sets alpha cuts a masked material: %v",c.name,program.uses)
        testing.expectf(t,program.standard==(c.name=="Built" || c.name=="Rebuilt"),"%s: only a program that names the standard model of its material builds on it",c.name)
        testing.expectf(t,program_reflectance(c.body)==(c.name=="Specular"),"%s: only a program that names a specular field may reflect other than its base color and metallic give",c.name)
        own,_:=os.read_entire_file(path_join(f.output,"include",SURFACE_FOLDER,c.name,SURFACE_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
        testing.expectf(t,strings.contains(string(own),fmt.tprintf("value=%s::evaluate(",c.name)),"%s: its include evaluates it",c.name)
    }
    stored,_:=os.read_entire_file(path_join(f.output,"catalog.json",allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,strings.contains(string(stored),"\"coverage\": true"))
    testing.expect(t,strings.contains(string(stored),"\"standard\": true"))
    // The cache keeps what the probe found.
    f.runner.runs=0
    warm,_:=programs_of(&f)
    testing.expect_value(t,f.runner.runs,0)
    mapped,_:=program_named(warm,"Mapped")
    testing.expect(t,mapped.coverage)

    // Isolate evaluation after the normal map. A classified program only needs
    // the material sampler for its own samples or an explicit standard surface.
    defer runner_close(&f.runner)
    fixture_write(t,f.project,"sample.frag.slang",`#include "native.slang"
#define MATERIAL_GRADIENTS
#include "material_raster.slang"
[shader("fragment")] float4 main(float4 pixel:SV_Position):SV_Target {
    Mirai_Surface_Context ctx=(Mirai_Surface_Context)0;
    float3 n=float3(0,1,0);
    Material_Sample s=material_sample(material_row(uint(pixel.x)),ctx,float3(1),float3(0),n);
    return float4(s.base_color,s.alpha);
}`)
    a:=context.temp_allocator
    include:=path_join(f.output,"include",allocator=a)
    output:=path_join(f.output,"sample.spv",allocator=a)
    for c in ([]struct{name:string,samples:bool}{
        {"",true},          // row alone
        {"Folded",false},   // default surface
        {"Built",true},     // standard surface
        {"Untouched",true}, // parameter texture
    }) {
        command:=make([dynamic]string,a)
        append(&command,f.slangc,path_join(f.project,"sample.frag.slang",allocator=a))
        append(&command,..SLANG_FLAGS)
        append(&command,..SLANG_BEGIN)
        append(&command,..SLANG_OPTIMIZATION)
        if c.name!="" {append(&command,"-I",path_join(include,SURFACE_FOLDER,c.name,allocator=a))}
        append(&command,"-I",include,"-I",path_join(path_clean(ENGINE_ROOT,a),"shaders/include",allocator=a))
        append(&command,..SPIRV_FLAGS)
        append(&command,"-o",output)
        said,ran:=slang_run(&f.runner,command[:],a)
        if !testing.expect(t,ran,said) {return}
        code,err:=os.read_entire_file(output,a)
        samples:=abi.Program_Read(0) in spirv_reads(code,abi.SLOT_MATERIAL_SAMPLER)
        testing.expectf(t,err==nil && samples==c.samples,"%q reads the material sampler: %v",c.name,samples)
    }
}

// Keep only the corner tangent live. Without a tangent consumer even its
// vertex pool read must fold away, for both packed and posed vertices.
@(test)
resolve_decodes_tangents_only_for_materials_that_read_them :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    defer runner_close(&f.runner)
    a:=context.temp_allocator
    root:=path_clean(ENGINE_ROOT,a)
    _,problem:=programs_generate(&f.runner,root,"",f.output,f.slangc,f.version,f.cache,allocator=a)
    if !testing.expect(t,problem=="",problem) {return}
    fixture_write(t,f.project,"corner.frag.slang",`#include "native.slang"
#define MATERIAL_GRADIENTS
#include "gbuffer_build.slang"
[shader("fragment")] float4 main(float4 pixel:SV_Position):SV_Target {
    Material m=(Material)0;
    m.textures[MATERIAL_MAP_NORMAL]=INVALID;
    m.textures[MATERIAL_MAP_COAT_NORMAL]=INVALID;
    bool program_tangent=false;
    FEATURES
    Gbuffer_Cluster k=(Gbuffer_Cluster)0;
    k.posed=POSE;
    return gbuffer_corner_place((Instance)0,(Mesh)0,(Cluster)0,(Cluster_Block)0,k,
                                uint(pixel.x),material_tangents(m) || program_tangent).v.tangent;
}`)
    output:=path_join(f.output,"corner.spv",allocator=a)
    for c in ([]struct{features,pose:string,reads:bool}{
        {"","INVALID",false},
        {"m.layers=MATERIAL_LAYER_COAT;","0u",false},
        {"m.textures[MATERIAL_MAP_NORMAL]=0u;","INVALID",true},
        {"m.layers=MATERIAL_LAYER_COAT;m.textures[MATERIAL_MAP_COAT_NORMAL]=0u;","0u",true},
        {"m.layers=MATERIAL_LAYER_ANISOTROPY;","INVALID",true},
        // The program id alone says nothing about the inputs of its stage.
        {"m.program_id=1u;","0u",false},
        {"m.program_id=1u;program_tangent=true;","0u",true},
    }) {
        command:=make([dynamic]string,a)
        append(&command,f.slangc,path_join(f.project,"corner.frag.slang",allocator=a))
        append(&command,..SLANG_FLAGS)
        append(&command,..PROBE_OPTIMIZATION)
        append(&command,"-I",path_join(f.output,"include",allocator=a),"-I",path_join(root,"shaders/include",allocator=a))
        append(&command,..SPIRV_FLAGS)
        append(&command,fmt.tprintf("-DFEATURES=%s",c.features),fmt.tprintf("-DPOSE=%s",c.pose),"-o",output)
        said,ran:=slang_run(&f.runner,command[:],a)
        if !testing.expect(t,ran,said) {return}
        code,err:=os.read_entire_file(output,a)
        reads:=abi.Program_Read(0) in spirv_reads(code,abi.SLOT_VERTICES)
        testing.expectf(t,err==nil && reads==c.reads,"%q pose %s reads tangents: %v",c.features,c.pose,reads)
    }
}

// The compiler keeps reads behind parameter-dependent branches and the
// cache preserves them, including conservative reads when a probe fails.
@(test)
the_probe_of_a_surface_program_says_what_it_reads :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    Case :: struct {name,body,vertex:string,reads,vertex_reads:abi.Program_Reads}
    cases:=[]Case{
        {"Sampled","s.base_color=mirai_sample_texture(ctx,p.map,ctx.uv0,ctx.lod).rgb;","",{.UV0,.Position_Gradients},{}},
        {"WorldUV","s.base_color=mirai_sample_texture(ctx,p.map,ctx.world_position.xz,0).rgb;","",{.Place,.UV0,.Position_Gradients},{}},
        {"Differenced","s.roughness=length(mirai_world_position(ctx).dx);","",{.Position_Gradients},{}},
        {"Dual","Mirai_Dual2 uv=mirai_uv0(ctx)*4.0+sin(mirai_uv1(ctx));if (p.tint.x>0.5) {s.base_color=mirai_sample_texture(ctx,p.map,uv).rgb;}","",{.UV0,.UV1},{}},
        {"Projected","s.base_color=mirai_sample_triplanar(ctx,p.map,2.0,4.0).rgb;","",{.Place,.Position_Gradients},{}},
        {"Second","s.base_color=float3(mirai_uv1(ctx).dx,ctx.lod1);","",{.UV1},{}},
        {"Along","if (ctx.custom.x>0.0) {s.emission=ctx.tangent.xyz*ctx.tangent.w;}","",{.Tangent},{}},
        {"Footprint","s.emission=ctx.position_dx+ctx.position_dy;","",{.Position_Gradients},{}},
        {"NormalSlope","s.emission=mirai_vertex_normal(ctx).dx;","",{},{}},
        {"Ground","s.base_color=mirai_ground_color(ctx,ctx.world_position,float4(p.tint,1.0)).rgb;","",{.Place,.Position_Gradients},{}},
        {"GroundFallback","s.base_color=mirai_ground_color(ctx,ctx.world_position,float4(mirai_uv0(ctx).dx.x,ctx.time,p.tint.xy)).rgb;","",{.Place,.Time,.UV0,.Position_Gradients},{}},
        {"Standard","s=mirai_surface_standard(ctx);s.emission+=p.tint;","",{.UV0,.UV1,.Tangent,.Position_Gradients},{}},
        {"Wrapped","s=wrapped_standard(ctx);if (s.metallic>0.5) s.roughness=mirai_uv1(ctx).dx.x;","",{.UV0,.UV1,.Tangent,.Position_Gradients},{}},
        {"Anisotropic","s.specular_anisotropy=p.tint.x;","",{.Tangent},{}},
        {"Inherited","s.base_color=s.specular_tangent;","",{.Tangent},{}},
        {"Plain","s.base_color=p.tint;","",{},{}},
        {"Pulse","if (p.tint.x>2.0) {s.emission=p.tint*sin(ctx.time);}","",{.Time},{}},
        {"Faded","s.alpha=saturate((ctx.scene_depth-ctx.depth)*p.tint.x);","",{.View},{}},
        {"Sized","s.base_color=p.tint*mirai_object_scale(ctx).x;","",{.Place},{}},
        {"Sparked","s.emission=ctx.particle_data[0].rgb*ctx.particle_random;","",{.Particle},{}},
        {"Rimmed","s.emission=p.tint*pow(1.0-saturate(dot(ctx.normal,ctx.view_direction)),4.0);","",{.View},{}},
        {"Near","s.alpha=saturate(ctx.eye_distance*p.tint.x);","",{.View},{}},
        {"Sunlit","if (ctx.sun_direction.w>0.5) {s.emission=p.tint*ctx.sun_color;}","",{.View},{}},
        {"Glinted","if (ctx.sun_direction.w>0.5) {s.roughness=length(mirai_world_position(ctx).dx);}","",{.View,.Position_Gradients},{}},
        {"Center","s.emission=ctx.particle_center;","",{.Particle},{}},
        {"Velocity","s.emission=ctx.particle_velocity;","",{.Particle},{}},
        {"Aged","s.emission=ctx.particle_color.rgb*(1.0-ctx.particle_life);","",{.Particle},{}},
        {"Framed","s.emission=float3(ctx.particle_frame);","",{.Particle},{}},
        {"Sway","s.base_color=p.tint;","v.position.x+=sin(ctx.time)*0.1;",{},{.Time,.Tangent}},
        {"Spread","s.base_color=p.tint;","v.position+=v.normal*mirai_noise(ctx,1.0)*0.1;",{},{.Place,.Tangent}},
        {"Shaped","s.base_color=p.tint;","v.position.x+=ctx.uv0.x+ctx.uv1.y;",{},{.Tangent,.UV0,.UV1}},
        // A stage-only helper makes the probe assume all reads.
        {"Staged","s.base_color=p.tint*staged_value(p.map);","",~abi.Program_Reads{},{}},
    }
    for c in cases {
        vertex,line:="",""
        if c.vertex!="" {
            line="//! vertex reach 0.1\n"
            vertex=fmt.tprintf("Mirai_Vertex vertex(Mirai_Vertex_Context ctx,Parameters p) {{Mirai_Vertex v=mirai_vertex_default(ctx);%sreturn v;}} ",c.vertex)
        }
        helper:=""
        if c.name=="Staged" {helper="#include \"staged_value.slang\"\n"}
        if c.name=="Wrapped" {helper="#include \"wrapped_standard.slang\"\n"}
        fixture_write(t,f.project,fmt.tprintf("shaders/%s.slang",c.name),fmt.tprintf("//! mirai surface %s\n%s%snamespace %s {{struct Parameters {{float3 tint;uint map;}}; %sMirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{Mirai_Surface s=mirai_surface_default(ctx);%sreturn s;}}}}\n",c.name,line,helper,c.name,vertex,c.body))
    }
    fixture_write(t,f.project,"shaders/wrapped_standard.slang","Mirai_Surface wrapped_standard(Mirai_Surface_Context ctx) {return mirai_surface_standard(ctx);}\n")
    fixture_write(t,f.project,"shaders/staged_value.slang","float staged_value(uint map) {\n#ifdef MIRAI_MATERIAL_REFLECTION\n    return 0.0;\n#else\n    return material_has(map)?1.0:0.0;\n#endif\n}\n")
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    f.runner.runs=0
    warm,_:=programs_of(&f)
    testing.expect_value(t,f.runner.runs,0)
    check_inputs :: proc(t:^testing.T,name,include:string,want:abi.Program_Reads) {
        names:=PROBE_READ_NAMES
        for field in ([]abi.Program_Read{.Tangent,.UV0,.UV1,.Position_Gradients}) {
            declaration:=fmt.tprintf("mirai_program_%s = %v;",names[field],field in want)
            testing.expectf(t,strings.contains(include,declaration),"%s declares %s",name,declaration)
        }
    }
    rows,_:=os.read_entire_file(path_join(f.output,"include",SURFACE_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    check_inputs(t,"rows",string(rows),~abi.Program_Reads{})
    for c in cases {
        own,_:=os.read_entire_file(path_join(f.output,"include",SURFACE_FOLDER,c.name,SURFACE_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
        check_inputs(t,c.name,string(own),~abi.Program_Reads{} if c.vertex!="" || c.name=="Standard" else c.reads)
        for read in ([]Catalog{catalog,warm}) {
            program,found:=program_named(read,c.name)
            testing.expectf(t,found && program.reads==c.reads && program.vertex.reads==c.vertex_reads,"%s reads %v and its vertex %v, not %v and %v",c.name,c.reads,c.vertex_reads,program.reads,program.vertex.reads)
        }
    }
    // A program that names the frame compiles in its probes as in its stages,
    // with the fields an extension adds: what it reads of them is the class
    // of the field, and only time changes with nothing that says so.
    fixture_write(t,f.project,"shaders/magic_frame.slang","//! mirai frame Magic_Frame magic\nstruct Magic_Frame {uint4 textures;float4 glow;};\n")
    Framed :: struct {name,body,vertex:string,coverage:bool,reads,vertex_reads:abi.Program_Reads}
    framed:=[]Framed{
        {"Glowing","if (frame.magic.glow.w>0.0) {s.emission=frame.magic.glow.rgb*mirai_sample_texture_level(frame.magic.textures.w,ctx.uv0,0.0).r;}","",false,{.View,.UV0},{}},
        {"Ticking","s.emission=p.tint*sin(frame.time.x);","",false,{.Time},{}},
        {"Placed","s.base_color=p.tint*float(frame.origin.x&1);","",false,{.Place},{}},
        {"Veiled","s.alpha=frame.magic.glow.a;","",true,{.View},{}},
        {"Swept","s.base_color=p.tint;","\n#ifndef MIRAI_MATERIAL_REFLECTION\nv.position.x+=frame.magic.glow.x;\n#endif\n",false,{.View},{.View,.Tangent}},
    }
    for c in framed {
        vertex,line:="",""
        if c.vertex!="" {
            line="//! vertex reach 0.1\n"
            vertex=fmt.tprintf("Mirai_Vertex vertex(Mirai_Vertex_Context ctx,Parameters p) {{Mirai_Vertex v=mirai_vertex_default(ctx);%sreturn v;}} ",c.vertex)
        }
        // As a project guards what its reflection does not have.
        fixture_write(t,f.project,fmt.tprintf("shaders/%s.slang",c.name),fmt.tprintf("//! mirai surface %s\n%snamespace %s {{struct Parameters {{float3 tint;uint map;}}; %sMirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{Mirai_Surface s=mirai_surface_default(ctx);\n#ifndef MIRAI_MATERIAL_REFLECTION\n%s\n#endif\nreturn s;}}}}\n",c.name,line,c.name,vertex,c.body))
    }
    framed_catalog,framed_problem:=programs_of(&f)
    testing.expect_value(t,framed_problem,"")
    // Again, the frame and the programs come from the cache: nothing is compiled.
    f.runner.runs=0
    _,framed_problem=programs_of(&f)
    testing.expect(t,framed_problem=="" && f.runner.runs==0,"the reflection of the frame of the extensions is kept")
    for c in framed {
        own,_:=os.read_entire_file(path_join(f.output,"include",SURFACE_FOLDER,c.name,SURFACE_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
        check_inputs(t,c.name,string(own),~abi.Program_Reads{} if c.vertex!="" else c.reads)
        program,found:=program_named(framed_catalog,c.name)
        testing.expectf(t,found && program.reads==c.reads && program.vertex.reads==c.vertex_reads,"%s reads %v and its vertex %v, not %v and %v",c.name,c.reads,c.vertex_reads,program.reads,program.vertex.reads)
        testing.expectf(t,program.coverage==c.coverage,"%s: coverage %v",c.name,program.coverage)
    }
    // The arithmetic of the duals reaches the stages of a program (Dual uses
    // it) and no stage of none, which Slang would check it in for nothing.
    include:=path_join(f.output,"include",allocator=context.temp_allocator)
    engine:=path_join(path_clean(ENGINE_ROOT,context.temp_allocator),"shaders/include",allocator=context.temp_allocator)
    reaches :: proc(source:string,folders:[]string) -> bool {
        for path in dependencies(source,folders,context.temp_allocator) {
            if path_name(path)=="mirai_dual_ops.slang" {return true}
        }
        return false
    }
    testing.expect(t,!reaches(path_join(engine,"scene.slang",allocator=context.temp_allocator),{include,engine}),"a stage of no program does not include the arithmetic of the duals")
    own_include:=path_join(include,SURFACE_FOLDER,"Dual",allocator=context.temp_allocator)
    testing.expect(t,reaches(path_join(engine,"scene.slang",allocator=context.temp_allocator),{own_include,include,engine}),"a stage of a program includes the arithmetic of the duals")
}

@(test)
vfx_programs_load_their_attributes_and_dispatch_three_entries :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    fixture_write(t,f.project,"shaders/drift.slang","//! mirai vfx Drift\n//! parameter speed {\"default\":2,\"min\":0,\"max\":10}\nnamespace Drift {struct Parameters {float speed;}; struct Attributes {float3 home;uint hits;};\nvoid initialize(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {a.home=particle.position;}\nvoid update(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {a.hits+=1u;}\nvoid render(Mirai_Vfx_Context ctx,Parameters p,Mirai_Vfx_Particle particle,Attributes a,inout Mirai_Vfx_Visual visual) {}}\n")
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    drift,found:=program_named(catalog,"Drift")
    testing.expect(t,found && drift.domain==.Vfx && drift.attributes==16 && len(drift.parameters)==1)
    // The catalog names each field of its Attributes, as the editor shows what a particle keeps.
    testing.expect(t,found && len(drift.attribute_fields)==2)
    if found && len(drift.attribute_fields)==2 {
        testing.expect(t,drift.attribute_fields[0]==abi.Program_Attribute{"home",.Float,3,0})
        testing.expect(t,drift.attribute_fields[1]==abi.Program_Attribute{"hits",.Uint,1,12})
    }
    include,_:=os.read_entire_file(path_join(f.output,"include",VFX_FOLDER,"Drift",VFX_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    text:=string(include)
    testing.expect(t,strings.contains(text,"Drift::Attributes mirai_attributes_load_Drift(uint at)"))
    testing.expect(t,strings.contains(text,"particle_data.Store(at+12u,asuint(a.hits));"))
    testing.expect(t,strings.contains(text,"Drift::update(ctx,mirai_load_Drift(packed),value,a)"))
    testing.expect(t,strings.contains(text,"bool mirai_vfx_render(uint id"))
    // Resources it reads: their indices in its namespace, in the order it declares them, and the catalog lists them.
    fixture_write(t,f.project,"shaders/drift.slang","//! mirai vfx Drift\n//! resource body surface\n//! resource hits channel\n//! resource rig bones\n//! resource blade transform\nnamespace Drift {struct Parameters {float speed;}; struct Attributes {uint hits;};\nvoid initialize(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {a.hits=body+hits+rig+blade;}\nvoid update(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid render(Mirai_Vfx_Context ctx,Parameters p,Mirai_Vfx_Particle particle,Attributes a,inout Mirai_Vfx_Visual visual) {}}\n")
    catalog,problem=programs_of(&f)
    testing.expect_value(t,problem,"")
    drift,found=program_named(catalog,"Drift")
    testing.expect(t,found && len(drift.resources)==4 && drift.resources[0]==abi.Program_Resource{"body",.Surface,false} && drift.resources[1]==abi.Program_Resource{"hits",.Channel,false} && drift.resources[2]==abi.Program_Resource{"rig",.Bones,false} && drift.resources[3]==abi.Program_Resource{"blade",.Transform,false})
    include,_=os.read_entire_file(path_join(f.output,"include",VFX_FOLDER,"Drift",VFX_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,strings.contains(string(include),"namespace Drift {static const uint body=0u;static const uint hits=1u;static const uint rig=2u;static const uint blade=3u;}"))
    // A program that moves its particles, reads a channel and writes a cleared grid in a stage over its particles.
    fixture_write(t,f.project,"shaders/drift.slang","//! mirai vfx Drift\n//! moves\n//! resource leader channel\n//! resource counts grid cleared\n//! stage count over particles writes counts\nnamespace Drift {struct Parameters {float speed;}; struct Attributes {uint hits;};\nvoid initialize(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid count(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {mirai_vfx_grid_word_add(ctx,counts,int3(0),0u,1u);a.hits=mirai_vfx_channel_count(ctx,leader);}\nvoid update(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid render(Mirai_Vfx_Context ctx,Parameters p,Mirai_Vfx_Particle particle,Attributes a,inout Mirai_Vfx_Visual visual) {}}\n")
    catalog,problem=programs_of(&f)
    testing.expect_value(t,problem,"")
    drift,found=program_named(catalog,"Drift")
    testing.expect(t,found && drift.moves && len(drift.resources)==2 && drift.resources[0]==abi.Program_Resource{"leader",.Channel,false} && drift.resources[1]==abi.Program_Resource{"counts",.Grid,true})
    testing.expect(t,found && len(drift.stages)==1 && drift.stages[0].writes==1<<1)
    // A stage writes only grids the program declares.
    fixture_write(t,f.project,"shaders/drift.slang","//! mirai vfx Drift\n//! resource leader channel\n//! stage count over particles writes leader\nnamespace Drift {struct Parameters {float speed;}; struct Attributes {uint hits;};\nvoid initialize(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid count(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid update(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid render(Mirai_Vfx_Context ctx,Parameters p,Mirai_Vfx_Particle particle,Attributes a,inout Mirai_Vfx_Visual visual) {}}\n")
    _,problem=programs_of(&f)
    testing.expectf(t,strings.contains(problem,"writes grids the program declares"),"%s",problem)
    // A kind it does not know is refused, naming those there are.
    fixture_write(t,f.project,"shaders/drift.slang","//! mirai vfx Drift\n//! resource body volume\nnamespace Drift {struct Parameters {float speed;}; struct Attributes {uint hits;};\nvoid initialize(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid update(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid render(Mirai_Vfx_Context ctx,Parameters p,Mirai_Vfx_Particle particle,Attributes a,inout Mirai_Vfx_Visual visual) {}}\n")
    _,problem=programs_of(&f)
    testing.expectf(t,strings.contains(problem,"Drift.body: a resource is of kind") && strings.contains(problem,"surface"),"%s",problem)
    // Its stages, over particles or a grid it reads, go to the catalog and to the dispatchers of their kind.
    stages_source:="//! mirai vfx Drift\n//! resource field grid\n//! stage push over particles iterations 2\n//! stage relax over field iterations 3\nnamespace Drift {struct Parameters {float speed;}; struct Attributes {uint hits;};\nvoid initialize(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid push(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid relax(Mirai_Vfx_Cell cell,Parameters p) {}\nvoid update(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid render(Mirai_Vfx_Context ctx,Parameters p,Mirai_Vfx_Particle particle,Attributes a,inout Mirai_Vfx_Visual visual) {}}\n"
    fixture_write(t,f.project,"shaders/drift.slang",stages_source)
    catalog,problem=programs_of(&f)
    testing.expect_value(t,problem,"")
    drift,found=program_named(catalog,"Drift")
    testing.expect(t,found && len(drift.stages)==2)
    if found && len(drift.stages)==2 {
        testing.expect(t,drift.stages[0].name=="push" && drift.stages[0].over==abi.PROGRAM_STAGE_PARTICLES && drift.stages[0].iterations==2)
        testing.expect(t,drift.stages[1].name=="relax" && drift.stages[1].over==0 && drift.stages[1].iterations==3)
    }
    include,_=os.read_entire_file(path_join(f.output,"include",VFX_FOLDER,"Drift",VFX_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,strings.contains(string(include),"Drift::push(ctx,mirai_load_Drift(packed),value,a)"))
    testing.expect(t,strings.contains(string(include),"case 1: Drift::relax(cell,mirai_load_Drift(packed));return true;"))
    // A stage over what is not a grid, no iterations, an unknown word and a name of the contract are refused.
    refused:=[4][2]string{
        {"//! stage relax over hits","a stage goes over particles or over a grid"},
        {"//! stage push over particles iterations 0","iterations is a number"},
        {"//! stage push over particles neighbors 1","a stage takes iterations or writes, not neighbors"},
        {"//! stage update over particles","initialize, update and render are not stages"},
    }
    for case_ in refused {
        fixture_write(t,f.project,"shaders/drift.slang",strings.concatenate({"//! mirai vfx Drift\n//! resource field grid\n",case_[0],"\n",stages_source[len("//! mirai vfx Drift\n//! resource field grid\n//! stage push over particles iterations 2\n//! stage relax over field iterations 3\n"):]},context.temp_allocator))
        _,problem=programs_of(&f)
        testing.expectf(t,strings.contains(problem,case_[1]),"%s gives %q",case_[0],problem)
    }
    // Attributes past what a particle holds are refused, saying how much it holds.
    many:=strings.builder_make(context.temp_allocator)
    for i in 0..<ATTRIBUTE_BYTES/16 {fmt.sbprintf(&many,"float4 a%d;",i)}
    fixture_write(t,f.project,"shaders/drift.slang",strings.concatenate({"//! mirai vfx Drift\nnamespace Drift {struct Parameters {float speed;}; struct Attributes {",strings.to_string(many),"float c;};\nvoid initialize(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid update(Mirai_Vfx_Context ctx,Parameters p,inout Mirai_Vfx_Particle particle,inout Attributes a) {}\nvoid render(Mirai_Vfx_Context ctx,Parameters p,Mirai_Vfx_Particle particle,Attributes a,inout Mirai_Vfx_Visual visual) {}}\n"},context.temp_allocator))
    _,problem=programs_of(&f)
    testing.expectf(t,strings.contains(problem,fmt.tprintf("a particle holds %d",ATTRIBUTE_BYTES)),"%s",problem)
}

@(test)
ui_programs_dispatch_in_an_include_of_their_own :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    fixture_write(t,f.project,"shaders/pulse.slang",`//! mirai ui Pulse
//! parameter rate {"default":2,"min":0,"max":10}
namespace Pulse {
struct Parameters {float rate;float strength;float2 center;};
float4 evaluate(Mirai_Ui_Context ctx,Parameters p) {
 float glow=0.5+0.5*sin(ctx.time*p.rate+length(ctx.uv-p.center)*ctx.size.x);
 return float4(ctx.color.rgb*lerp(1.0,glow,p.strength),ctx.color.a);
}
}
`)
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    pulse,found:=program_named(catalog,"Pulse")
    testing.expect(t,found && pulse.domain==.Ui && pulse.size==16 && len(pulse.parameters)==3)
    if !found {return}
    testing.expect(t,pulse.parameters[2].name=="center" && pulse.parameters[2].offset==8)
    for name in ([]string{"Ui_Radial_Wipe","Ui_Dissolve","Ui_Shine","Ui_Gradient_Sweep","Ui_Slant","Ui_Radial_Gradient","Ui_Rays","Ui_Polygon"}) {
        builtin,listed:=program_named(catalog,name)
        testing.expectf(t,listed && builtin.domain==.Ui && builtin.size<=16,"%s is a built-in ui program of at most four floats",name)
    }
    for c in ([]struct{name:string,keys:[4]string,low,high:[4]f64}{
        {"Ui_Phosphor",{"strength","lines","glow","vignette"},{0,1,0,0},{1,1024,1,1}},
        {"Ui_Signal_Noise",{"intensity","rate","grain","jitter"},{0,0,0.5,0},{1,60,32,1}},
        {"Ui_Frosted_Glass",{"sheen","frost","rim","width"},{0,0,0,0.5},{1,1,1,32}},
        {"Ui_Hologram",{"reveal","scatter","cell","highlight"},{0,0,0.5,0},{1,1,64,1}},
    }) {
        preset,listed:=program_named(catalog,c.name)
        if !testing.expectf(t,listed && preset.domain==.Ui && preset.size==16 &&
                            len(preset.parameters)==4,"%s needs four floats",c.name) {continue}
        for p,i in preset.parameters {
            testing.expectf(t,p.name==c.keys[i] && p.kind==.Float && p.components==1 &&
                            int(p.offset)==i*4 && p.min==c.low[i] && p.max==c.high[i],
                            "%s parameter %d: %s",c.name,i,p.name)
        }
    }
    read :: proc(f:^Programs_Fixture,name:string) -> string {
        bytes,_:=os.read_entire_file(path_join(f.output,"include",name,allocator=context.temp_allocator),context.temp_allocator)
        return string(bytes)
    }
    ui:=read(&f,UI_INCLUDE)
    testing.expect(t,strings.contains(ui,"#include \"programs/project/pulse.slang\"") && strings.contains(ui,"#include \"programs/builtin/ui_radial_wipe.slang\""),ui)
    testing.expect(t,strings.contains(ui,"    p.rate=packed[0].x;\n    p.strength=packed[0].y;\n    p.center=float2(packed[0].z,packed[0].w);\n"),ui)
    testing.expect(t,strings.contains(ui,fmt.tprintf("    case %d: return Pulse::evaluate(ctx,mirai_load_Pulse(packed));",pulse.id)))
    testing.expect(t,strings.contains(ui,"float4 mirai_evaluate_ui(uint id,float4 packed[16],Mirai_Ui_Context ctx) {switch(id) {") && strings.contains(ui,"default:return ctx.color;}}"),ui)
    testing.expect(t,!strings.contains(ui,"screen_blur.slang") && !strings.contains(ui,"color_grade.slang") && !strings.contains(ui,"mirai_evaluate_program"),"the ui include has the ui programs alone")
    for other in ([]string{SURFACE_INCLUDE,POSTPROCESS_INCLUDE,VFX_INCLUDE}) {
        text:=read(&f,other)
        testing.expectf(t,!strings.contains(text,"Pulse") && !strings.contains(text,"ui_shine"),"%s has no ui program",other)
    }
}

// A layout that lacks a parameter the program declares is not that program's.
@(test)
a_layout_without_a_declared_parameter_is_refused :: proc(t:^testing.T) {
    metadata:=make(map[string]json.Object,context.temp_allocator)
    metadata["tint"]=json.Object{}
    metadata["glow"]=json.Object{}
    full:=Layout{size=16,fields={{name="tint",kind="vector",scalar="float32",count=3,offset=0},{name="glow",kind="scalar",scalar="float32",count=1,offset=12}}}
    testing.expect_value(t,layout_missing(full,metadata),"")
    testing.expect(t,layout_missing(Layout{},metadata)!="","an empty layout lacks them")
}

@(test)
programs_take_a_material_without_parameters :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    fixture_write(t,f.project,"shaders/plain.slang","//! mirai surface Plain\nnamespace Plain {struct Parameters {}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return mirai_surface_default(ctx);}}\n")
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    plain,found:=program_named(catalog,"Plain")
    testing.expect(t,found,"a program without parameters is in the catalog")
    testing.expect_value(t,len(plain.parameters),0)
}

@(test)
programs_leave_out_one_that_fails_and_publish_the_others :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    fixture_write(t,f.project,"shaders/good.slang","//! mirai surface Good\nnamespace Good {struct Parameters {float amount;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return mirai_surface_default(ctx);}}\n")
    fixture_write(t,f.project,"shaders/broken.slang","//! mirai surface Broken\nnamespace Broken {struct Parameters {float amount;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return not_a_function(ctx);}}\n")
    catalog,problem:=programs_generate(&f.runner,path_clean(ENGINE_ROOT,context.temp_allocator),f.project,f.output,f.slangc,f.version,f.cache,allocator=context.temp_allocator)
    testing.expect_value(t,problem,"")
    _,good:=program_named(catalog,"Good")
    _,broken:=program_named(catalog,"Broken")
    testing.expect(t,good && !broken,"the program that compiles is published and the broken one is left out")
    testing.expect(t,len(catalog.refused)==1 && strings.contains(catalog.refused[0],"Broken"),"the refusal names the program")
    // Nothing does without a program of the engine: one that fails fails the catalog, which names it and what to do.
    engine:=path_join(f.project,"engine",allocator=context.temp_allocator)
    files:Sources
    sources_init(&files,context.temp_allocator)
    testing.expect_value(t,copy_sources(&files,path_join(path_clean(ENGINE_ROOT,context.temp_allocator),"shaders/include",allocator=context.temp_allocator),path_join(engine,"shaders/include",allocator=context.temp_allocator)),"")
    fixture_write(t,engine,"shaders/materials/broken.slang","//! mirai surface Broken\nnamespace Broken {struct Parameters {float amount;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return not_a_function(ctx);}}\n")
    _,problem=programs_generate(&f.runner,engine,"",path_join(f.project,"engine-out",allocator=context.temp_allocator),f.slangc,f.version,f.cache,allocator=context.temp_allocator)
    testing.expect(t,strings.contains(problem,"Broken") && strings.contains(problem,"shaders/materials") && strings.contains(problem,"mirai shaders"),problem)
}

// A Sky program has an include of its own, which evaluates it, and is listed
// for the stages compiled per sky program; the others are not. Its id stays
// below the capacity of the tables of programs the renderer keeps by id.
@(test)
sky_programs_have_an_include_of_their_own_and_are_listed_for_their_stages :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    fixture_write(t,f.project,"shaders/dusk.slang",program_template(.Sky,"Dusk",context.temp_allocator))
    fixture_write(t,f.project,"shaders/grade.slang",program_template(.Postprocess,"Grade",context.temp_allocator))
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    dusk,has_dusk:=program_named(catalog,"Dusk")
    if !testing.expect(t,has_dusk) {return}
    testing.expect_value(t,dusk.domain,Program_Domain.Sky)
    testing.expect(t,len(dusk.parameters)==4 && dusk.parameters[0].name=="zenith" && dusk.parameters[0].color,"its parameters are reflected with their metadata")
    testing.expect(t,len(catalog.sky)==1 && catalog.sky[0]=="Dusk","only the Sky program is listed for the stages per sky program")
    own,_:=os.read_entire_file(path_join(f.output,"include",SKY_FOLDER,"Dusk",SKY_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,strings.contains(string(own),"float3 mirai_sky_program(float4 packed[16],Mirai_Sky_Context ctx) {return Dusk::evaluate(ctx,mirai_load_Dusk(packed));}"),string(own))
    testing.expect(t,!os.exists(path_join(f.output,"include",SKY_FOLDER,"Grade",allocator=context.temp_allocator)),"a program of another domain has no include of a Sky program")
}

// The probe of a Sky program says whether it reads the sun of its context, a
// read behind a branch a parameter turns off included; one that does not is
// not drawn again as the sun moves. The cache keeps what it says.
@(test)
the_probe_of_a_sky_program_says_whether_it_reads_the_sun :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    Case :: struct {name,body:string,sun:bool}
    cases:=[]Case{
        {"Plain","return ctx.direction.y>0.0?p.tint:float3(0.0);",false},
        {"Textured","return mirai_sample_texture_level(p.map,ctx.direction.xz*0.5+0.5,0.0).rgb*p.tint;",false},
        {"Glowing","return p.tint*pow(saturate(dot(ctx.direction,ctx.sun_direction)),8.0);",true},
        {"Lit","return p.tint.x>2.0?p.tint*ctx.sun:p.tint;",true},
    }
    for c in cases {
        fixture_write(t,f.project,fmt.tprintf("shaders/%s.slang",c.name),fmt.tprintf("//! mirai sky %s\nnamespace %s {{struct Parameters {{float3 tint;uint map;}}; float3 evaluate(Mirai_Sky_Context ctx,Parameters p) {{%s}}}}\n",c.name,c.name,c.body))
    }
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    f.runner.runs=0
    warm,_:=programs_of(&f)
    testing.expect_value(t,f.runner.runs,0)
    for c in cases {
        for read in ([]Catalog{catalog,warm}) {
            program,found:=program_named(read,c.name)
            testing.expectf(t,found && program.sun==c.sun,"%s reads the sun: %v, not %v",c.name,c.sun,program.sun)
        }
    }
}

// A Surface program that says `//! vertex` has its function vertex called in
// its own include, says in the catalog what it reads and how far it
// reaches, a number or a float parameter, and is listed for the stages
// compiled per vertex program; a wrong line leaves it out, saying why.
@(test)
programs_that_move_vertices_declare_their_function_and_reach :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    program :: proc(name,line,fields:string) -> string {
        return fmt.tprintf("//! mirai surface %s\n%s\nnamespace %s {{struct Parameters {{%s}}; Mirai_Vertex vertex(Mirai_Vertex_Context ctx,Parameters p) {{Mirai_Vertex v=mirai_vertex_default(ctx);v.position.y+=sin(ctx.time);return v;}} Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{return mirai_surface_default(ctx);}}}}\n",name,line,name,fields)
    }
    fixture_write(t,f.project,"shaders/sway.slang",program("Sway","//! vertex reach 0.25","float strength;"))
    fixture_write(t,f.project,"shaders/spread.slang",program("Spread","//! vertex reach distance","float3 color;float distance;"))
    fixture_write(t,f.project,"shaders/still.slang","//! mirai surface Still\nnamespace Still {struct Parameters {float amount;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return mirai_surface_default(ctx);}}\n")
    fixture_write(t,f.project,"shaders/face.slang","//! mirai surface Face\n//! vertex reach 1\nnamespace Face {struct Parameters {float size;}; Mirai_Vertex vertex(Mirai_Vertex_Context ctx,Parameters p) {Mirai_Vertex v=mirai_vertex_default(ctx);v.position=mirai_object_point(ctx,mirai_billboard_screen(ctx.object_position,ctx.uv0*2.0-1.0,float2(p.size)));return v;} Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return mirai_surface_default(ctx);}}\n")
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    sway,has_sway:=program_named(catalog,"Sway")
    spread,has_spread:=program_named(catalog,"Spread")
    still,has_still:=program_named(catalog,"Still")
    if !testing.expect(t,has_sway && has_spread && has_still) {return}
    testing.expect(t,sway.vertex.declared && sway.vertex.reads=={.Time,.Tangent} && sway.vertex.reach==0.25 && sway.vertex.reach_offset<0)
    testing.expect(t,spread.vertex.declared && spread.vertex.reach_offset==12)
    testing.expect(t,!still.vertex.declared,"a program without the line moves no vertices")
    face,has_face:=program_named(catalog,"Face")
    testing.expect(t,has_face && face.vertex.declared && .View in face.vertex.reads && .Time not_in face.vertex.reads,"what faces the view reads the view of the frame")
    listed :: proc(names:[]string,name:string) -> bool {
        for n in names {if n==name {return true}}
        return false
    }
    testing.expect(t,listed(catalog.vertex,"Sway") && listed(catalog.vertex,"Spread") && !listed(catalog.vertex,"Still"))
    own,_:=os.read_entire_file(path_join(f.output,"include",SURFACE_FOLDER,"Sway",SURFACE_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,strings.contains(string(own),"inout Mirai_Vertex value) {value=Sway::vertex(ctx,mirai_load_Sway(packed));return true;}"),string(own))
    testing.expect(t,strings.contains(string(own),"#define MIRAI_PROGRAM_VERTEX 1\n"),"the stages of a program that moves vertices place the instances of batches by it")
    unmoved,_:=os.read_entire_file(path_join(f.output,"include",SURFACE_FOLDER,"Still",SURFACE_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,strings.contains(string(unmoved),"#define MIRAI_HAS_SURFACE_PROGRAM 1\n"))
    plain,_:=os.read_entire_file(path_join(f.output,"include",SURFACE_INCLUDE,allocator=context.temp_allocator),context.temp_allocator)
    testing.expect(t,len(plain)>0 && !strings.contains(string(plain),"MIRAI_HAS_SURFACE_PROGRAM"))
    testing.expect(t,strings.contains(string(unmoved),NO_VERTEX_PROGRAM),"a program that moves no vertices has the function that moves none")
    testing.expect(t,!strings.contains(string(unmoved),"MIRAI_PROGRAM_VERTEX"),"and its stages place no vertex by it")

    Refused :: struct {line,fields,says:string}
    refused:=[]Refused{
        {"//! vertex reach color","float3 color;","one float"},
        {"//! vertex reach far","float amount;","neither a number nor a parameter"},
        {"//! vertex reach -1","float amount;","reach is metres"},
        {"//! vertex animated","float amount;","declare a vertex function"},
    }
    os.remove(path_join(f.project,"shaders/sway.slang",allocator=context.temp_allocator))
    os.remove(path_join(f.project,"shaders/spread.slang",allocator=context.temp_allocator))
    for c in refused {
        fixture_write(t,f.project,"shaders/bad.slang",program("Bad",c.line,c.fields))
        _,said:=programs_of(&f)
        testing.expectf(t,strings.contains(said,"Bad") && strings.contains(said,c.says),"%s: %s",c.line,said)
    }
    fixture_write(t,f.project,"shaders/bad.slang","//! mirai postprocess Bad\n//! vertex\nnamespace Bad {struct Parameters {float amount;}; float4 evaluate(Mirai_PostProcess_Context ctx,Parameters p) {return ctx.color;}}\n")
    _,said:=programs_of(&f)
    testing.expect(t,strings.contains(said,"only a Surface program moves vertices"),said)
}


// A Surface program that says `//! detail <metres>` has it in the catalog
// when its row can stand for it from afar; a wrong line, or one on a program
// whose row does not show what it gives, leaves it out saying why.
@(test)
programs_with_a_detail_are_those_their_rows_stand_for :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    program :: proc(name,line,body:string) -> string {
        return fmt.tprintf("//! mirai surface %s\n%s\nnamespace %s {{struct Parameters {{float3 tint;}}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{Mirai_Surface s=mirai_surface_standard(ctx);%sreturn s;}}}}\n",name,line,name,body)
    }
    fixture_write(t,f.project,"shaders/fine.slang",program("Fine","//! detail 0.02","s.base_color*=p.tint;"))
    fixture_write(t,f.project,"shaders/whole.slang",program("Whole","","s.base_color*=p.tint;"))
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    fine,has_fine:=program_named(catalog,"Fine")
    whole,has_whole:=program_named(catalog,"Whole")
    if !testing.expect(t,has_fine && has_whole) {return}
    testing.expect_value(t,fine.detail,f32(0.02))
    testing.expect_value(t,whole.detail,f32(0))
    os.remove(path_join(f.project,"shaders/fine.slang",allocator=context.temp_allocator))
    os.remove(path_join(f.project,"shaders/whole.slang",allocator=context.temp_allocator))
    Refused :: struct {line,body,says:string}
    refused:=[]Refused{
        {"//! detail","","declare its detail"},
        {"//! detail 0","","declare its detail"},
        {"//! detail far","","declare its detail"},
        {"//! detail 0.01 0.02","","declare its detail"},
        {"//! detail 0.01","if (p.tint.x>2.0) {s.emission=p.tint*sin(ctx.time);}","changes with"},
        {"//! detail 0.01","s.emission=p.tint*pow(1.0-saturate(dot(ctx.normal,ctx.view_direction)),4.0);","changes with"},
        {"//! detail 0.01","s.coat_weight=p.tint.x;","layers"},
        {"//! detail 0.01","s.unlit=true;","layers"},
        {"//! detail 0.01","s.specular_color=p.tint;","reflectance"},
    }
    for c in refused {
        fixture_write(t,f.project,"shaders/bad.slang",program("Bad",c.line,c.body))
        _,said:=programs_of(&f)
        testing.expectf(t,strings.contains(said,"Bad") && strings.contains(said,c.says),"%s %s: %s",c.line,c.body,said)
    }
    fixture_write(t,f.project,"shaders/bad.slang","//! mirai surface Bad\n//! detail 0.01\nnamespace Bad {struct Parameters {float3 tint;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {Mirai_Surface s=mirai_surface_default(ctx);s.base_color=p.tint;return s;}}\n")
    _,said:=programs_of(&f)
    testing.expect(t,strings.contains(said,"standard model"),said)
    fixture_write(t,f.project,"shaders/bad.slang","//! mirai postprocess Bad\n//! detail 0.01\nnamespace Bad {struct Parameters {float amount;}; float4 evaluate(Mirai_PostProcess_Context ctx,Parameters p) {return ctx.color;}}\n")
    _,said=programs_of(&f)
    testing.expect(t,strings.contains(said,"only a Surface program has a detail"),said)
}

@(test)
programs_mark_only_gi_affecting_surface_programs_for_probes :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    Case :: struct {name,base,body:string,gi:bool}
    cases:=[]Case{
        {"RoughnessOnly","mirai_surface_standard(ctx)","// keeps base_color and emission from row\n s.roughness=p.v.x;",false},
        {"NormalSpecOnly","mirai_surface_standard(ctx)","s.normal=normalize(ctx.normal+p.v);s.specular_factor=p.v.x;",false},
        {"BaseColor","mirai_surface_standard(ctx)","s.base_color=p.v;",true},
        {"Emission","mirai_surface_standard(ctx)","s.emission=p.v;",true},
        {"CoatNormal","mirai_surface_standard(ctx)","s.coat_normal=normalize(p.v);",true},
        {"CoatIor","mirai_surface_standard(ctx)","s.coat_ior=p.v.x;",true},
        {"Metallic","mirai_surface_standard(ctx)","s.metallic=p.v.x;",true},
        {"Unlit","mirai_surface_standard(ctx)","s.unlit=true;",true},
        {"Transmission","mirai_surface_standard(ctx)","s.diffuse_transmission_weight=p.v.x;",true},
        {"CustomDefault","mirai_surface_default(ctx)","s.roughness=p.v.x;",true},
    }
    for c in cases {
        fixture_write(t,f.project,fmt.tprintf("shaders/%s.slang",c.name),fmt.tprintf("//! mirai surface %s\nnamespace %s {{struct Parameters {{float3 v;}}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{Mirai_Surface s=%s;%sreturn s;}}}}\n",c.name,c.name,c.base,c.body))
    }
    catalog,problem:=programs_of(&f)
    testing.expect_value(t,problem,"")
    for c in cases {
        program,found:=program_named(catalog,c.name)
        if !testing.expectf(t,found,"%s missing",c.name) {continue}
        testing.expectf(t,program.gi==c.gi,"%s: gi=%v, want %v",c.name,program.gi,c.gi)
    }
    grade,has_grade:=program_named(catalog,"ColorGrade")
    if testing.expect(t,has_grade) {testing.expect_value(t,grade.gi,false)}
}

@(test)
vfx_variants_are_selected_for_the_programs_that_use_them :: proc(t:^testing.T) {
    plain:Vfx_Uses={.Emit,.Simulate}
    staged:=plain+{.Stage,.Trace,.Rebase}
    cases:=[?]struct{stage,variant:string,uses:Vfx_Uses,present,rays:bool}{
        {"particle_emit","",plain,true,false},
        {"particle_emit","hw",plain,false,false},
        {"particle_simulate","hw",plain,true,true},
        {"particle_stage","",plain,false,false},
        {"particle_stage","",plain+{.Stage},true,false},
        {"particle_stage","hw",staged,true,true},
        {"particle_shift","",staged,true,false},
        {"particle_shift","",plain,false,false},
        {"particle_mesh","",staged,false,false},
        {"particle_mesh_blend","",staged,false,false},
    }
    for c in cases {
        used,rays:=vfx_stage_uses(c.stage,c.variant,c.uses)
        testing.expectf(t,used==c.present && rays==c.rays,"%s %s",c.stage,c.variant)
    }
}

// The meshes of an effect need the stage of their Surface programs. The micro
// layers of a pcg graph draw as batches of the scene, so a graph that asked for
// that stage would compile it for nothing.
@(test)
mesh_programs_are_compiled_for_opaque_particle_draws :: proc(t:^testing.T) {
    source:=ENGINE_ROOT+"/plugins/vfx/shaders/particle_mesh.frag.slang"
    data,read_error:=os.read_entire_file(source,context.temp_allocator)
    if !testing.expectf(t,read_error==nil,"%s: %v",source,read_error) {return}
    stage:=surface_variant_uses(string(data),"")
    for variant in ([]string{"motion","normal","motion_normal"}) {
        testing.expect_value(t,surface_variant_uses(string(data),variant),stage)
    }
    for kind in ([]struct{plugin,extension:string,draws:bool}{{"pcg",".pcg",false},{"vfx",".particle",true}}) {
        manifest,error:=project.plugin_read(fmt.tprintf("%s/plugins/%s/%s",ENGINE_ROOT,kind.plugin,project.PLUGIN_FILE))
        if !testing.expectf(t,error.code==.None,"%s: %v",kind.plugin,error) {continue}
        declared:abi.Program_Uses
        for &k in manifest.asset_kinds {
            if base.text_get(k.extension[:])!=kind.extension {continue}
            for &name in k.program_uses {
                if use,known:=abi.program_use_named(base.text_get(name[:]));known {declared+={use}}
            }
        }
        testing.expectf(t,(declared&stage!={})==kind.draws,"%s draws mesh programs (%v): %v; it declares %v",kind.extension,stage,kind.draws,declared)
    }
}

@(test)
a_module_is_a_source_that_declares_one_before_anything_else :: proc(t:^testing.T) {
    Case :: struct {text,name:string}
    for c in ([]Case{
        {"module base;\npublic float f() {return 1.0;}\n","base"},
        {"// The scene data.\n/* of every stage */\nmodule  mirai_dual_ops ;\n","mirai_dual_ops"},
        {"#include <shared_constants.slang>\nmodule base;\n",""},
        {"#ifndef A\n#define A\nstruct S {float x;};\n#endif\n",""},
        {"modules base;\n",""},
        {"module ;\n",""},
        {"module base\nimport glsl;\n",""},
        {"",""},
    }) {
        name,declared:=module_declared(c.text)
        testing.expectf(t,name==c.name && declared==(c.name!=""),"%q declares %q, not %q",c.text,c.name,name)
    }
}

// The engine's modules are compiled once into the include of the generation,
// where a stage takes them whole: built from their compiled modules alone,
// without their sources on any search path, a stage is the same code, byte for
// byte, as one that checks their sources.
@(test)
the_engine_modules_compile_once_and_a_stage_takes_them_whole :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    defer runner_close(&f.runner)
    root:=path_clean(ENGINE_ROOT,context.temp_allocator)
    _,problem:=programs_generate(&f.runner,root,"",f.output,f.slangc,f.version,f.cache,allocator=context.temp_allocator)
    testing.expect_value(t,problem,"")
    if problem!="" {return}
    include:=path_join(f.output,"include",allocator=context.temp_allocator)
    for name in ([]string{"base","texture_table","brdf","air","mirai_dual","mirai_dual_ops"}) {
        testing.expectf(t,os.is_file(path_join(include,strings.concatenate({name,MODULE_SUFFIX},context.temp_allocator),allocator=context.temp_allocator)),"%s is compiled into the include of the generation",name)
    }
    stage:=path_join(f.project,"probe.comp.slang",allocator=context.temp_allocator)
    fixture_write(t,f.project,"probe.comp.slang",
        "#include <shared_constants.slang>\nimport base;\nimport texture_table;\nimport brdf;\nimport mirai_dual_ops;\n[[vk::binding(9,0)]] RWStructuredBuffer<float> written;\n"+
        "[shader(\"compute\")][numthreads(1,1,1)] void main() {\n"+
        "    Mirai_Dual a = sin(mirai_dual(written[1], 1.0, 0.0)) * PI;\n"+
        "    written[0] = ggx_distribution(float3(0,0,1), normalize(float3(0,written[2],1)), MIN_ROUGHNESS) + a.dx + luminance(material_textures[DFG_TEXTURE].SampleLevel(linear_sampler, float2(0.5), 0.0).rgb);\n}\n")
    compile :: proc(t:^testing.T,f:^Programs_Fixture,stage,output:string,folders:[]string) -> []u8 {
        command:=make([dynamic]string,context.temp_allocator)
        flags:=SLANG_FLAGS
        append(&command,f.slangc,stage)
        append(&command,..flags[:])
        append(&command,"-stage","compute")
        for folder in folders {append(&command,"-I",folder)}
        append(&command,..SPIRV_FLAGS)
        append(&command,"-o",output)
        said,ran:=slang_run(&f.runner,command[:],context.temp_allocator)
        testing.expectf(t,ran,"the stage compiles: %s",said)
        code,_:=os.read_entire_file(output,context.temp_allocator)
        return code
    }
    // The generated includes the modules read, without the modules.
    sources:=path_join(f.project,"sources",allocator=context.temp_allocator)
    for name in ([]string{SCHEMA_INCLUDE,CONSTANTS_INCLUDE}) {
        data,_:=os.read_entire_file(path_join(include,name,allocator=context.temp_allocator),context.temp_allocator)
        fixture_write(t,sources,name,string(data))
    }
    compiled:=compile(t,&f,stage,path_join(f.project,"compiled.spv",allocator=context.temp_allocator),{include})
    checked:=compile(t,&f,stage,path_join(f.project,"checked.spv",allocator=context.temp_allocator),{sources,path_join(root,"shaders/include",allocator=context.temp_allocator)})
    testing.expect(t,len(compiled)>0 && string(compiled)==string(checked),"a stage is the same code from the compiled modules as from their sources")
}

// A module that does not compile fails the generation with the place of its error in its source.
@(test)
a_module_that_does_not_compile_says_where :: proc(t:^testing.T) {
    f:Programs_Fixture
    if !programs_fixture(t,&f) {return}
    defer runner_close(&f.runner)
    fixture_write(t,f.project,"shaders/include/broken.slang","module broken;\npublic float twice(float x) {\n    return x * undeclared_scale;\n}\n")
    include:=path_join(f.project,"include",allocator=context.temp_allocator)
    os.make_directory_all(include)
    files:Sources
    sources_init(&files,context.temp_allocator)
    failed:=modules_compile(&f.runner,f.slangc,f.version,f.project,include,f.cache,&files,2,{},context.temp_allocator)
    testing.expectf(t,strings.contains(failed,"broken.slang(3:") && strings.contains(failed,"undeclared_scale"),"the error names its line in the module: %s",failed)
    testing.expect(t,!os.exists(path_join(include,strings.concatenate({"broken",MODULE_SUFFIX},context.temp_allocator),allocator=context.temp_allocator)),"a module that fails is not written")
}
