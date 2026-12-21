package shaders

import "core:encoding/json"
import "core:fmt"
import "core:log"
import "core:os"
import "core:strings"
import "core:testing"
import "mirai:render/abi"
import "mirai:std/base"

@(private="file")
scalar :: proc(name:string) -> string {return fmt.tprintf(`{{"kind":"scalar","scalarType":"%s"}}`,name)}
@(private="file")
vector :: proc(count:int,name:string) -> string {return fmt.tprintf(`{{"kind":"vector","elementCount":%d,"elementType":%s}}`,count,scalar(name))}
@(private="file")
matrix_of :: proc(rows,columns:int) -> string {return fmt.tprintf(`{{"kind":"matrix","rowCount":%d,"columnCount":%d,"elementType":%s}}`,rows,columns,scalar("float32"))}
@(private="file")
array_of :: proc(count,stride:int,element:string) -> string {return fmt.tprintf(`{{"kind":"array","elementCount":%d,"uniformStride":%d,"elementType":%s}}`,count,stride,element)}
@(private="file")
field :: proc(name,type:string,offset:int) -> string {return fmt.tprintf(`{{"name":"%s","type":%s,"binding":{{"kind":"uniform","offset":%d}}}}`,name,type,offset)}
@(private="file")
struct_of :: proc(name:string,size:int,fields:..string) -> string {
    return fmt.tprintf(`{{"kind":"struct","name":"%s","fields":[%s],"sizes":[{{"kind":"uniform","value":%d}}]}}`,name,strings.join(fields,",",context.temp_allocator),size)
}
@(private="file")
parsed :: proc(text:string) -> json.Object {
    value,error:=json.parse_string(text,parse_integers=true,allocator=context.temp_allocator)
    if error!=.None {log.errorf("%v: %s",error,text);return nil}
    object,_:=value.(json.Object)
    return object
}
@(private="file")
bindings_make :: proc() -> Bindings {
    return {
        package_name="game_shaders",label="project",
        structs=make([dynamic]Bound_Struct,context.temp_allocator),programs=make([dynamic]abi.Program,context.temp_allocator),
        frames=make([dynamic]Bound_Frame,context.temp_allocator),stages=make([dynamic]Bound_Stage,context.temp_allocator),
    }
}

// Each struct Slang lays out becomes an Odin struct with its offsets, the
// padding Slang leaves and an assert of each; what Odin cannot hold as Slang
// lays it out is a problem, not a file that does not compile.
@(test)
reflected_structs_keep_the_offsets_and_padding_slang_gives_them :: proc(t:^testing.T) {
    inner:=struct_of("Inner",16,field("a",vector(3,"float32"),0),field("b",scalar("uint32"),12))
    cases:=[]struct{name,type:string,expected:[]string,problem:string}{
        {"a float3 and a float share 16 bytes",struct_of("Sphere",16,field("center",vector(3,"float32"),0),field("radius",scalar("float32"),12)),
            {"Sphere :: struct {\n    center:[3]f32,\n    radius:f32,\n}\n#assert(size_of(Sphere)==16)\n#assert(offset_of(Sphere,center)==0)\n#assert(offset_of(Sphere,radius)==12)\n"},""},
        {"a float2 Slang puts at 16 after a float3 leaves 4 bytes",struct_of("Gap",24,field("a",vector(3,"float32"),0),field("b",vector(2,"float32"),16)),
            {"    a:[3]f32,\n    pad_12:[4]u8,\n    b:[2]f32,\n","#assert(offset_of(Gap,b)==16)","#assert(size_of(Gap)==24)"},""},
        {"a uint4 and the bytes after the last field",struct_of("Ids",32,field("ids",vector(4,"uint32"),0),field("uv",vector(2,"float32"),16)),
            {"    ids:[4]u32,\n    uv:[2]f32,\n    pad_24:[8]u8,\n","#assert(size_of(Ids)==32)"},""},
        {"nested structs, arrays of them, bools and matrices",struct_of("Outer",164,field("inner",array_of(2,16,inner),0),field("flag",scalar("bool"),32),field("m",matrix_of(4,4),36),field("t",matrix_of(3,4),100),field("w",array_of(3,4,scalar("float32")),148),field("h",scalar("int32"),160)),
            {"Inner :: struct {\n    a:[3]f32,\n    b:u32,\n}","    inner:[2]Inner,\n    flag:b32,\n    m:[4][4]f32,\n    t:[4][3]f32,\n    w:[3]f32,\n    h:i32,\n","#assert(offset_of(Outer,t)==100)","#assert(size_of(Outer)==164)"},""},
        {"a field named as an Odin keyword",struct_of("Keyed",4,field("context",scalar("float32"),0)),{"    context_:f32,\n","#assert(offset_of(Keyed,context_)==0)"},""},
        {"fields that overlap",struct_of("Overlap",8,field("a",vector(2,"float32"),0),field("b",scalar("float32"),4)),nil,"overlaps"},
        {"an array without a size",struct_of("Open",4,field("a",array_of(0,4,scalar("float32")),0)),nil,"without a size"},
        {"an array whose stride is not its element",struct_of("Strided",32,field("a",array_of(2,16,vector(3,"float32")),0)),nil,"stride"},
        {"a double where Odin does not align it",struct_of("Odd",16,field("a",scalar("float32"),0),field("b",scalar("float64"),4)),nil,"does not align"},
        {"a size Odin would pad",struct_of("Short",12,field("a",scalar("float64"),0),field("b",scalar("float32"),8)),nil,"Odin would pad"},
        {"a type Odin does not hold",struct_of("Handle",8,field("a",`{"kind":"resource"}`,0)),nil,"does not hold"},
    }
    for c in cases {
        b:=bindings_make()
        _,_,_,problem:=reflected_struct(&b,parsed(c.type),allocator=context.temp_allocator)
        if c.problem!="" {
            testing.expectf(t,strings.contains(problem,c.problem),"%s: %q",c.name,problem)
            continue
        }
        if !testing.expectf(t,problem=="","%s: %s",c.name,problem) {continue}
        text:=bindings_text(&b,context.temp_allocator)
        for part in c.expected {testing.expectf(t,strings.contains(text,part),"%s: no\n%s\nin\n%s",c.name,part,text)}
    }
    // Two structs of one name are one when Slang lays them out the same; otherwise the second takes the fallback.
    b:=bindings_make()
    small:=struct_of("Params",4,field("a",scalar("float32"),0))
    large:=struct_of("Params",8,field("a",scalar("float32"),0),field("b",scalar("float32"),4))
    first,_,_,_:=reflected_struct(&b,parsed(small),allocator=context.temp_allocator)
    again,_,_,_:=reflected_struct(&b,parsed(small),allocator=context.temp_allocator,fallback="Other_Params")
    other,_,_,_:=reflected_struct(&b,parsed(large),allocator=context.temp_allocator,fallback="Other_Params")
    _,_,_,refused:=reflected_struct(&b,parsed(large),allocator=context.temp_allocator)
    testing.expect(t,first=="Params" && again=="Params" && other=="Other_Params" && len(b.structs)==2)
    testing.expect(t,strings.contains(refused,"laid out differently"),refused)
}

// A program's parameters become a struct with its defaults, the name hash
// of each and, for a Surface program, setters over the values of an entity.
@(test)
program_parameters_become_typed_setters_with_hashed_names :: proc(t:^testing.T) {
    b:=bindings_make()
    append(&b.programs,abi.Program{name="Ocean",domain=.Surface,source="project/ocean.slang",parameters={
        {name="color",kind=.Float,components=3,defaults={0.25,0.5,1,0}},
        {name="roughness",kind=.Float,components=1,defaults={0.5,0,0,0}},
        {name="count",kind=.Uint,components=1,defaults={3,0,0,0}},
        {name="lit",kind=.Bool,components=1,defaults={1,0,0,0}},
        {name="cells",kind=.Int,components=2,defaults={-1,2,0,0}},
        {name="base",kind=.Texture,components=1},
    }})
    append(&b.programs,abi.Program{name="Glow",domain=.Postprocess,source="project/glow.slang",parameters={{name="amount",kind=.Float,components=1,defaults={2,0,0,0}}}})
    text:=bindings_text(&b,context.temp_allocator)
    for part in ([]string{
        "import mirai_render \"mirai:engine/render\"\nimport mirai_base \"mirai:std/base\"\n",
        "Ocean_Parameters :: struct {\n    color:[3]f32,\n    roughness:f32,\n    count:u32,\n    lit:bool,\n    cells:[2]i32,\n}\n",
        "OCEAN_DEFAULTS :: Ocean_Parameters{color={0.25,0.5,1.0}, roughness=0.5, count=3, lit=true, cells={-1,2}}\n",
        fmt.tprintf("OCEAN_ROUGHNESS :: u64(0x%016x) // name_hash(\"roughness\")\n",base.name_hash("roughness")),
        fmt.tprintf("OCEAN_BASE :: u64(0x%016x)",base.name_hash("base")),
        "ocean_set_color :: proc \"contextless\" (values:^$T,value:[3]f32,slot:=0) -> bool {return mirai_render.material_value_hashed(values,OCEAN_COLOR,{value[0],value[1],value[2],0},slot)}\n",
        "ocean_set_roughness :: proc \"contextless\" (values:^$T,value:f32,slot:=0) -> bool {return mirai_render.material_value_hashed(values,OCEAN_ROUGHNESS,{value,0,0,0},slot)}\n",
        "ocean_set_count :: proc \"contextless\" (values:^$T,value:u32,slot:=0) -> bool {return mirai_render.material_value_hashed(values,OCEAN_COUNT,{f32(value),0,0,0},slot)}\n",
        "ocean_set_lit :: proc \"contextless\" (values:^$T,value:bool,slot:=0) -> bool {return mirai_render.material_value_hashed(values,OCEAN_LIT,{f32(u8(value)),0,0,0},slot)}\n",
        "ocean_set_base :: proc \"contextless\" (values:^mirai_render.Material_Values,texture:mirai_base.Asset_Id,slot:=0) -> bool {return mirai_render.material_texture(values,OCEAN_BASE,slot,texture)}\n",
        "ocean_set :: proc \"contextless\" (values:^$T,parameters:Ocean_Parameters,slot:=0) -> (ok:bool) {\n    ok=true\n    ok&&=ocean_set_color(values,parameters.color,slot)\n",
        "Glow_Parameters :: struct {\n    amount:f32,\n}\nGLOW_DEFAULTS :: Glow_Parameters{amount=2.0}\n",
        fmt.tprintf("GLOW_AMOUNT :: u64(0x%016x)",base.name_hash("amount")),
    }) {testing.expectf(t,strings.contains(text,part),"no\n%s\nin\n%s",part,text)}
    testing.expect(t,!strings.contains(text,"glow_set"),"a PostProcess program takes its values from its material")
    testing.expect(t,!strings.contains(text,"ocean_set_base(values,parameters"),"a texture is not one of the values of the struct")
}

// What a stage binds at the slots of its pass becomes named slots, and its
// params, read-only rows and constants typed helpers; the slots of the
// engine are not the stage's to bind.
@(test)
stage_bindings_name_the_slots_of_the_pass :: proc(t:^testing.T) {
    slot :: proc(name:string,index:int,type:string) -> string {return fmt.tprintf(`{{"name":"%s","binding":{{"kind":"descriptorTableSlot","index":%d}},"type":%s}}`,name,index,type)}
    body:=struct_of("Body",16,field("center",vector(3,"float32"),0),field("radius",scalar("float32"),12))
    params:=struct_of("Sheet_Params",12,field("count",scalar("uint32"),0),field("eye",vector(2,"float32"),4))
    block:=struct_of("",4,field("scale",scalar("float32"),0))
    reflection:=fmt.tprintf(`{{"parameters":[%s,%s,%s,%s,%s,%s,%s]}}`,
        slot("params",abi.SLOT_PARAMS,fmt.tprintf(`{{"kind":"constantBuffer","elementType":%s}}`,params)),
        slot("bodies",abi.SLOT_PASS4,fmt.tprintf(`{{"kind":"resource","baseShape":"structuredBuffer","resultType":%s}}`,body)),
        slot("loop_points",abi.SLOT_PASS5,fmt.tprintf(`{{"kind":"resource","baseShape":"structuredBuffer","resultType":%s}}`,vector(2,"float32"))),
        slot("moved",abi.SLOT_PASS0,fmt.tprintf(`{{"kind":"resource","baseShape":"structuredBuffer","access":"readWrite","resultType":%s}}`,scalar("uint32"))),
        slot("image",abi.SLOT_PASS1,`{"kind":"resource","baseShape":"texture2D"}`),
        slot("block",abi.SLOT_PASS2,fmt.tprintf(`{{"kind":"constantBuffer","elementType":%s}}`,block)),
        slot("vertex_words",abi.SLOT_VERTICES,`{"kind":"resource","baseShape":"structuredBuffer","access":"readWrite","resultType":{"kind":"scalar","scalarType":"uint32"}}`),
    )
    b:=bindings_make()
    append(&b.stages,Bound_Stage{stem="water_sheet",name="water_sheet",source="water_sheet.comp.slang"})
    testing.expect_value(t,stage_bindings(&b,&b.stages[0],parsed(reflection),context.temp_allocator),"")
    text:=bindings_text(&b,context.temp_allocator)
    for part in ([]string{
        "Sheet_Params :: struct {\n    count:u32,\n    eye:[2]f32,\n}\n#assert(size_of(Sheet_Params)==12)",
        "Block :: struct {\n    scale:f32,\n}",
        "// water_sheet.comp.slang\nwater_sheet_params :: proc(pass:^mirai_render.Pass,params:Sheet_Params) -> bool {\n    params:=params\n    return mirai_render.pass_params(pass,&params,size_of(params))\n}\n",
        "SLOT_WATER_SHEET_MOVED :: 0 // RWStructuredBuffer\nSLOT_WATER_SHEET_IMAGE :: 1 // Texture2D\nSLOT_WATER_SHEET_BLOCK :: 2 // ConstantBuffer\n",
        "water_sheet_constants_block :: proc(pass:^mirai_render.Pass,value:Block) -> bool {\n    value:=value\n    return mirai_render.pass_constants(pass,SLOT_WATER_SHEET_BLOCK,&value,size_of(value))\n}\n",
        "SLOT_WATER_SHEET_BODIES :: 4 // StructuredBuffer\nwater_sheet_upload_bodies :: proc(pass:^mirai_render.Pass,rows:[]Body) -> bool {return mirai_render.pass_upload(pass,SLOT_WATER_SHEET_BODIES,raw_data(rows),len(rows)*size_of(Body))}\n",
        "SLOT_WATER_SHEET_LOOP_POINTS :: 5 // StructuredBuffer\nwater_sheet_upload_loop_points :: proc(pass:^mirai_render.Pass,rows:[][2]f32) -> bool",
    }) {testing.expectf(t,strings.contains(text,part),"no\n%s\nin\n%s",part,text)}
    testing.expect(t,!strings.contains(text,"upload_moved"),"rows the stage writes are not uploaded")
    testing.expect(t,!strings.contains(text,"VERTEX_WORDS"),"a slot of the engine is not the stage's")

    twice:=fmt.tprintf(`{{"parameters":[%s,%s]}}`,slot("a",abi.SLOT_PASS3,`{"kind":"resource","baseShape":"texture2D"}`),slot("b",abi.SLOT_PASS3,`{"kind":"resource","baseShape":"texture2D"}`))
    b=bindings_make()
    append(&b.stages,Bound_Stage{stem="twice",name="twice",source="twice.comp.slang"})
    problem:=stage_bindings(&b,&b.stages[0],parsed(twice),context.temp_allocator)
    testing.expect(t,strings.contains(problem,"both at SLOT_PASS3"),problem)
}

@(private="file")
BINDINGS_STAGE :: `#include "native.slang"
#include "common.slang"
struct Pulse_Params { float3 center; float radius; float2 uv; uint4 ids; };
struct Pulse_Row { float3 position; float2 size; };
[[vk::binding(SLOT_PARAMS, 0)]] ConstantBuffer<Pulse_Params> params : register(MIRAI_REGISTER(b, SLOT_PARAMS), space0);
[[vk::binding(SLOT_PASS2, 0)]] StructuredBuffer<Pulse_Row> rows : register(MIRAI_REGISTER(t, SLOT_PASS2), space0);
[[vk::binding(SLOT_PASS0, 0)]] RWStructuredBuffer<float4> moved : register(MIRAI_REGISTER(u, SLOT_PASS0), space0);
[shader("compute")]
[numthreads(64, 1, 1)]
void main(uint3 id : SV_DispatchThreadID) {
    Pulse_Row row = rows[id.x];
    moved[id.x] = float4(row.position * params.radius + params.center, row.size.x + params.uv.y + float(params.ids.x));
}
`

// A project's sources, reflected by Slang as a generation compiles them, with
// no generation of the project: the file holds their layouts, is written only
// when they change, and goes when nothing is left to bind.
@(test)
bindings_of_a_project_follow_what_slang_reflects :: proc(t:^testing.T) {
    engine:=path_clean(ENGINE_ROOT,context.temp_allocator)
    for tool in Tool {
        if _,found:=tool_find(engine,tool,context.temp_allocator);!found {log.warnf("%v is not installed: the bindings are not tested",tool);return}
    }
    project:=base.test_folder(t,"bindings")
    if project=="" {return}
    fixture_write(t,project,"shaders/pulse.comp.slang",BINDINGS_STAGE)
    fixture_write(t,project,"shaders/wind.slang","//! mirai frame Wind_Frame wind\nstruct Wind_Frame {float3 direction; float speed; float2 gust;};\n")
    fixture_write(t,project,"shaders/spark.slang","//! mirai shared Spark\n#ifndef SPARK_SLANG\n#define SPARK_SLANG\nstruct Spark {float3 position; float life; uint4 color; float2 size;};\n#endif\n")
    fixture_write(t,project,"shaders/glow.slang","//! mirai surface Glow\n//! parameter amount {\"default\":0.5,\"min\":0,\"max\":1}\n//! parameter tint {\"default\":[1,0.5,0.25],\"min\":0,\"max\":1,\"color\":true}\nnamespace Glow {struct Parameters {float amount; float3 tint;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {Mirai_Surface s=mirai_surface_default(ctx);s.base_color=p.tint*p.amount;return s;}}\n")
    options:=Options{root=engine,project=project,workers=4}
    folder:=path_join(project,"game",BINDINGS_FOLDER,allocator=context.temp_allocator)
    file:=path_join(folder,BINDINGS_FILE,allocator=context.temp_allocator)
    targets:=[]Bindings_Target{{folder=folder}}
    written,problem:=bindings_generate(options,targets,context.temp_allocator)
    testing.expect_value(t,problem,"")
    testing.expect(t,len(written)==1 && written[0]==file,"the file of the project is written")
    data,_:=os.read_entire_file(file,context.temp_allocator)
    text:=string(data)
    for part in ([]string{
        "package game_shaders\n",
        "Pulse_Params :: struct {\n    center:[3]f32,\n    radius:f32,\n    uv:[2]f32,\n    ids:[4]u32,\n}\n#assert(size_of(Pulse_Params)==40)\n",
        "#assert(offset_of(Pulse_Params,ids)==24)",
        "Pulse_Row :: struct {\n    position:[3]f32,\n    size:[2]f32,\n}\n#assert(size_of(Pulse_Row)==20)",
        "pulse_params :: proc(pass:^mirai_render.Pass,params:Pulse_Params) -> bool",
        "SLOT_PULSE_MOVED :: 0 // RWStructuredBuffer\nSLOT_PULSE_ROWS :: 2 // StructuredBuffer\npulse_upload_rows :: proc(pass:^mirai_render.Pass,rows:[]Pulse_Row) -> bool",
        "Wind_Frame :: struct {\n    direction:[3]f32,\n    speed:f32,\n    gust:[2]f32,\n}\n#assert(size_of(Wind_Frame)==24)",
        "frame_write_wind :: proc(pass:^mirai_render.Pass,value:Wind_Frame) -> bool {\n    data:=mirai_render.pass_extension_data(pass,\"wind\")",
        "Spark :: struct {\n    position:[3]f32,\n    life:f32,\n    color:[4]u32,\n    size:[2]f32,\n}\n#assert(size_of(Spark)==40)",
        "GLOW_DEFAULTS :: Glow_Parameters{amount=0.5, tint={1.0,0.5,0.25}}",
        "glow_set_tint :: proc \"contextless\" (values:^$T,value:[3]f32,slot:=0) -> bool",
    }) {testing.expectf(t,strings.contains(text,part),"no\n%s\nin\n%s",part,text)}

    written,problem=bindings_generate(options,targets,context.temp_allocator)
    testing.expect(t,problem=="" && len(written)==0,"sources that did not change write nothing")
    testing.expect(t,!os.exists(path_join(project,PROJECT_OUTPUT,allocator=context.temp_allocator)),"they need no generation")

    fixture_write(t,project,"shaders/spark.slang","//! mirai shared Spark\nstruct Spark {float3 position; float life;};\n")
    written,problem=bindings_generate(options,targets,context.temp_allocator)
    testing.expect(t,problem=="" && len(written)==1,"a changed source writes the file again")
    data,_=os.read_entire_file(file,context.temp_allocator)
    testing.expect(t,strings.contains(string(data),"#assert(size_of(Spark)==16)"),string(data))

    for name in ([]string{"pulse.comp.slang","wind.slang","spark.slang","glow.slang"}) {os.remove(path_join(project,"shaders",name,allocator=context.temp_allocator))}
    fixture_write(t,project,"shaders/notes.slang","// a module that declares nothing to bind\n")
    written,problem=bindings_generate(options,targets,context.temp_allocator)
    testing.expect(t,problem=="" && len(written)==1 && !os.exists(file),"a folder with nothing to bind leaves no file")

    // The material holds the whole program. Only the setter that writes all values to one
    // entity needs them to fit there. A texture has its own capacity.
    fields,said:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
    counts:=[?]int{abi.INSTANCE_VALUES_MAX,abi.INSTANCE_VALUES_MAX+1,20,24,28}
    for count in counts {
        strings.builder_reset(&fields)
        strings.builder_reset(&said)
        for i in 0..<count {
            fmt.sbprintf(&said,"//! parameter v%d {{\"default\":%d}}\n",i,i)
            fmt.sbprintf(&fields,"float v%d; ",i)
        }
        fixture_write(t,project,fmt.tprintf("shaders/many%d.slang",count),fmt.tprintf(
            "//! mirai surface Many%d\n//! parameter image {{\"kind\":\"texture\"}}\n%s"+
            "namespace Many%d {{struct Parameters {{%s uint image;}}; "+
            "Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{return mirai_surface_default(ctx);}}}}\n",
            count,strings.to_string(said),count,strings.to_string(fields)))
    }
    _,problem=bindings_generate(options,targets,context.temp_allocator)
    if !testing.expect_value(t,problem,"") {return}
    data,_=os.read_entire_file(file,context.temp_allocator)
    for count in counts {
        for i in 0..<count {
            setter:=fmt.tprintf("many%d_set_v%d :: proc",count,i)
            testing.expect(t,strings.contains(string(data),setter),setter)
        }
        defaults:=fmt.tprintf("v%d=%d.0}",count-1,count-1)
        testing.expect(t,strings.contains(string(data),defaults),defaults)
        all:=fmt.tprintf("many%d_set :: proc",count)
        testing.expect(t,strings.contains(string(data),all)==(count<=abi.INSTANCE_VALUES_MAX),all)
        os.remove(path_join(project,"shaders",fmt.tprintf("many%d.slang",count),allocator=context.temp_allocator))
    }

    // A Surface program declares more textures than an entity overrides at once: they are of its
    // material, and each has its setter.
    MAPS :: 17
    strings.builder_reset(&fields)
    strings.builder_reset(&said)
    for i in 0..<MAPS {
        fmt.sbprintf(&said,"//! parameter map%d {{\"kind\":\"texture\"}}\n",i)
        fmt.sbprintf(&fields,"uint map%d; ",i)
    }
    fixture_write(t,project,"shaders/maps.slang",fmt.tprintf("//! mirai surface Maps\n%snamespace Maps {{struct Parameters {{%s}}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {{return mirai_surface_default(ctx);}}}}\n",strings.to_string(said),strings.to_string(fields)))
    _,problem=bindings_generate(options,targets,context.temp_allocator)
    testing.expectf(t,problem=="","%d textures: %s",MAPS,problem)
    data,_=os.read_entire_file(file,context.temp_allocator)
    for i in 0..<MAPS {
        setter:=fmt.tprintf("maps_set_map%d :: proc \"contextless\" (values:^mirai_render.Material_Values,texture:mirai_base.Asset_Id,slot:=0) -> bool",i)
        testing.expectf(t,strings.contains(string(data),setter),"%s",setter)
    }
    os.remove(path_join(project,"shaders/maps.slang",allocator=context.temp_allocator))

    fixture_write(t,project,"shaders/bad.slang","//! mirai shared\n")
    _,problem=bindings_generate(options,targets,context.temp_allocator)
    testing.expect(t,strings.contains(problem,"`//! mirai shared <Struct>`"),problem)
}

// A plugin whose stage does not compile keeps the bindings it had and says so;
// those of the project and of the other plugins are written.
@(test)
bindings_of_a_target_that_fails_leave_the_others :: proc(t:^testing.T) {
    engine:=path_clean(ENGINE_ROOT,context.temp_allocator)
    for tool in Tool {
        if _,found:=tool_find(engine,tool,context.temp_allocator);!found {log.warnf("%v is not installed: the bindings are not tested",tool);return}
    }
    root:=base.test_folder(t,"bindings-isolated")
    if root=="" {return}
    project:=path_join(root,"game",allocator=context.temp_allocator)
    broken:=path_join(root,"plugins/broken/shaders",allocator=context.temp_allocator)
    fixture_write(t,broken,"pulse.comp.slang",BINDINGS_STAGE)
    options:=Options{root=engine,project=project,workers=4,sources={{name="broken",folder=broken}}}
    targets:=[]Bindings_Target{{plugin="broken",folder=path_join(root,"plugins/broken/runtime/shaders",allocator=context.temp_allocator)},{folder=path_join(project,"game",BINDINGS_FOLDER,allocator=context.temp_allocator)}}
    files:=[2]string{path_join(targets[0].folder,BINDINGS_FILE,allocator=context.temp_allocator),path_join(targets[1].folder,BINDINGS_FILE,allocator=context.temp_allocator)}
    _,problem:=bindings_generate(options,targets,context.temp_allocator)
    if !testing.expect_value(t,problem,"") {return}
    before,_:=os.read_entire_file(files[0],context.temp_allocator)
    fixture_write(t,broken,"pulse.comp.slang","this is not Slang\n")
    fixture_write(t,project,"shaders/pulse.comp.slang",BINDINGS_STAGE)
    written,failed:=bindings_generate(options,targets,context.temp_allocator)
    testing.expect(t,strings.contains(failed,"plugins/broken/pulse.comp.slang does not compile"),failed)
    testing.expect(t,len(written)==1 && written[0]==files[1],"the bindings of the project are written")
    after,_:=os.read_entire_file(files[0],context.temp_allocator)
    testing.expect(t,len(before)>0 && string(after)==string(before),"the plugin keeps the bindings it had")
}

// The bindings of a target are reflected again only when what its stages and struct sources
// reach changes: an edit of an include they do not reach, of a function they never call or of
// the body of a program of the target leaves them.
@(test)
bindings_follow_only_what_their_sources_reach :: proc(t:^testing.T) {
    root:=base.test_folder(t,"bindings-reach")
    if root=="" {return}
    HELPER :: "struct Row {float x;};\nfloat helper_unused(float x) {return x;}\n"
    STAGE :: "#include \"helper.slang\"\n[[vk::binding(2,0)]] StructuredBuffer<Row> rows;\n[numthreads(1,1,1)] void main() {}\n"
    Case :: struct {name,file,text:string,same:bool}
    cases:=[]Case{
        {"the body of a function no source calls","include/helper.slang","struct Row {float x;};\nfloat helper_unused(float x) {return x*2.0;}\n",true},
        {"a new function no source calls","include/helper.slang",HELPER+"float helper_new() {return 1.0;}\n",true},
        {"an include no source names","include/other.slang","struct Other {float y;};\n",true},
        {"a struct a source binds","include/helper.slang","struct Row {float x; float y;};\nfloat helper_unused(float x) {return x;}\n",false},
        {"the body of a program","shaders/glow.slang","//! mirai surface Glow\nnamespace Glow {struct Parameters {float amount;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {return mirai_surface_default(ctx);}}\n",true},
        {"a source of shared structs","shaders/spark.slang","//! mirai shared Spark\nstruct Spark {float3 position;};\n",false},
        {"the source itself","shaders/a.comp.slang",STAGE+"// a comment\n",false},
    }
    reach :: proc(root:string) -> string {
        files:Sources
        sources_init(&files,context.temp_allocator)
        sources:=listing_read(path_join(root,"shaders",allocator=context.temp_allocator),true,context.temp_allocator).files
        includes:=[]string{path_join(root,"include",allocator=context.temp_allocator)}
        return bindings_reach("configuration","project",bindings_roots(sources,&files),nil,includes,nil,{{"fixture",root}},&files)
    }
    for c in cases {
        fixture_write(t,root,"include/helper.slang",HELPER)
        fixture_write(t,root,"include/other.slang","struct Other {float x;};\n")
        fixture_write(t,root,"shaders/a.comp.slang",STAGE)
        fixture_write(t,root,"shaders/glow.slang","//! mirai surface Glow\nnamespace Glow {struct Parameters {float amount;}; Mirai_Surface evaluate(Mirai_Surface_Context ctx,Parameters p) {Mirai_Surface s=mirai_surface_default(ctx);s.roughness=p.amount;return s;}}\n")
        fixture_write(t,root,"shaders/spark.slang","//! mirai shared Spark\nstruct Spark {float3 position; float life;};\n")
        before:=reach(root)
        fixture_write(t,root,c.file,c.text)
        testing.expectf(t,(reach(root)==before)==c.same,"%s: the same reach is %v",c.name,c.same)
    }
}
