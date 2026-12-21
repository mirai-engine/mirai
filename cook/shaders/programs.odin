package shaders

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:sync"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:std/jobs"
import "mirai:std/serial"

// Programs: Slang sources that declare `//! mirai surface Name`,
// `//! mirai postprocess Name`, `//! mirai vfx Name`, `//! mirai ui Name` or
// `//! mirai sky Name`,
// a namespace Name with Parameters and the functions of its domain (evaluate;
// initialize, update and render for Vfx, which also has Attributes), and optional
// `//! parameter field {json}` metadata. Their parameters travel to the GPU
// as 256 bytes of words, and the Attributes of a Vfx program as at most
// ATTRIBUTE_BYTES of each particle; the loaders read them at the offsets
// Slang reflects, never through a hand-written struct layout. A Vfx program
// names the resources it reads with `//! resource name kind` (RESOURCE_KINDS),
// up to MAX_RESOURCES: in its namespace, name is the index the functions of
// the contract take, in the order they are declared. It names its stages with
// `//! stage name over particles|grid [iterations N] [writes grid,grid]`,
// up to MAX_STAGES: each a function of its namespace that
// runs every step before update, in the order they are declared. `//! moves`:
// the program moves and ages its particles itself. `//! births`: its function
// births gives how many particles its emitter starts each frame. `//! prepare`:
// its function prepare runs once a frame for each emitter, before the rest.
// A Surface program that moves the vertices of what shows it says
// `//! vertex [reach <metres>|reach <parameter>]` and declares its function
// vertex (Mirai_Vertex_Context, mirai_material.slang): reach is how far it
// moves a vertex from its rest, in the space of the mesh, a number or a float
// parameter. What it reads of its context, the probe of the program says.
// A Surface program whose row stands for it where its own detail is finer
// than a pixel says `//! detail <metres>` (abi.Program.detail).

MAX_PARAMETERS :: 32
PARAMETER_BYTES :: abi.PROGRAM_PARAMETER_BYTES
ATTRIBUTE_BYTES :: abi.PARTICLE_ATTRIBUTE_BYTES
MAX_PARAMETER_RANGE :: 1e30
MAX_RESOURCES :: abi.PROGRAM_RESOURCES
RESOURCE_KINDS :: [?]string{"surface","channel","grid","bones","transform"}
MAX_STAGES :: abi.PROGRAM_STAGES
MAX_ITERATIONS :: 64
PARAMETER_GROUP_BYTES :: 32

// The layers a Surface program gives, by the fields of Mirai_Surface its
// source names: a material shows them only where its program may give them.
@(private)
PROGRAM_LAYERS :: [asset.Material_Layer]string{.Coat="coat_weight",.Fuzz="fuzz_weight",.Anisotropy="specular_anisotropy",.Unlit="unlit",.Diffuse_Transmission="diffuse_transmission_weight",.Subsurface="subsurface_weight",.Stylized="stylized"}

// Whether a Surface program may give a reflectance that its base color and
// metallic do not, by the fields of Mirai_Surface its source names: the G-buffer
// keeps what its pixels reflect only then (abi.Program.reflectance). A
// specular_factor it only sets to a literal 0 reflects nothing, which the
// normal target holds by itself (GBUFFER_SPECULAR_NONE).
@(private)
program_reflectance :: proc(text:string) -> bool {
    if word_in(text,"specular_color") || word_in(text,"specular_ior") {return true}
    rest,offset:=text,0
    for {
        at:=strings.index(rest,"specular_factor")
        if at<0 {return false}
        start,end:=offset+at,offset+at+len("specular_factor")
        rest,offset=text[end:],end
        if start>0 && is_word(text[start-1]) || end<len(text) && is_word(text[end]) {continue}
        after:=strings.trim_left_space(text[end:])
        if !strings.has_prefix(after,"=") || strings.has_prefix(after,"==") {return true}
        value,semicolon,_:=strings.partition(after[1:],";")
        whole,_,fraction:=strings.partition(strings.trim_suffix(strings.trim_space(value),"f"),".")
        if semicolon=="" || whole=="" || strings.trim_left(whole,"0")!="" || strings.trim_left(fraction,"0")!="" {return true}
    }
}

// Strips // and /* */ comments so identifier checks ignore words in comments.
@(private = "file")
strip_slang_comments :: proc(text: string, allocator := context.temp_allocator) -> string {
    out := make([dynamic]u8, 0, len(text), allocator)
    i := 0
    for i < len(text) {
        if i + 1 < len(text) && text[i] == '/' && text[i + 1] == '/' {
            i += 2
            for i < len(text) && text[i] != '\n' {i += 1}
            continue
        }
        if i + 1 < len(text) && text[i] == '/' && text[i + 1] == '*' {
            i += 2
            for i + 1 < len(text) && !(text[i] == '*' && text[i + 1] == '/') {i += 1}
            i = min(i + 2, len(text))
            append(&out, ' ')
            continue
        }
        append(&out, text[i])
        i += 1
    }
    return string(out[:])
}

// Whether a Surface program may override diffuse albedo, emission or diffuse
// transmission relative to its base material row for GI probe hits
// (abi.Program.gi). A program starting from mirai_surface_standard that only
// changes non-GI fields (normal, roughness, occlusion, specular, alpha, vertex
// motion) evaluates identically to its material row in DDGI diffuse probes.
@(private)
program_gi :: proc(text:string,standard:bool) -> bool {
    if !standard {return true}
    code := strip_slang_comments(text, context.temp_allocator)
    for field in ([]string{
        "base_color","emission","metallic","unlit",
        "stylized","stylized_shade",
        "diffuse_transmission_weight","diffuse_transmission_color",
        "coat_weight","coat_color","coat_normal","coat_ior","fuzz_weight","fuzz_color",
        "mirai_surface_mix",
    }) {
        if word_in(code,field) {return true}
    }
    return false
}

Catalog :: struct {
    fingerprint:string, // of the compiler, the shared includes and every program source
    compiler:   string,
    programs:   []abi.Program,
    extensions: Extensions, // what the sources ask of the stages besides programs
    refused:    []string,   // the programs left out and why, one each: the others are published
    refused_names:[]string, // of the program each of refused is of
    vfx:        []Vfx_Program_Uses, // programs with an include of their own
    surface:    []string,   // the Surface programs, each with an include of its own (SURFACE_FOLDER/<name>/SURFACE_INCLUDE)
    vertex:     []string,   // of them, those with a function vertex: a stage marked `//! per vertex program` is compiled for each
    sky:        []string,   // the Sky programs, each with an include of its own (SKY_FOLDER/<name>/SKY_INCLUDE): a stage marked `//! per sky program` is compiled for each
    surface_uses:[]abi.Program_Uses, // by surface: what each is drawn as
    surface_stages:[]abi.Surface_Stage, // the stages compiled for each Surface program built for one of their uses (surface_stages)
}

@(private)
Layout_Field :: struct {name,kind,scalar:string,count,offset:int}
@(private)
Layout :: struct {size:int,fields:[]Layout_Field}
// A layout in the cache, of the program whose sources have fingerprint.
@(private)
Layout_Cache :: struct {
    fingerprint,layout_hash:string,
    using layout:Layout `mirai:"inline"`,
}

// The stages a program reaches and the functions it declares.
Program_Domain :: abi.Program_Domain
PROGRAM_DOMAINS :: [Program_Domain]string{.Surface="surface",.Postprocess="postprocess",.Vfx="vfx",.Ui="ui",.Sky="sky"}

program_domain :: proc(name:string) -> (domain:Program_Domain,ok:bool) {
    for text,d in PROGRAM_DOMAINS {if text==name {return d,true}}
    return
}

// What the `//!` lines of a source say, read in one pass over it: the name
// and domain of the program it declares (empty for a shared module) and the
// line that declares them, its `//! parameter field {json}` metadata, its
// `//! resource` and `//! stage` lines, as words, whether it says
// `//! moves`, `//! births` and `//! prepare`, and the words of its
// `//! vertex` and `//! detail` lines (nil without one).
Program_Directives :: struct {
    domain,name:string,
    line:int, // from 1
    metadata:[dynamic][2]string, // field, json
    resources,stages:[dynamic][]string,
    moves,births,prepare,rebase:bool,
    vertex,detail:[]string,
    uses:[dynamic]string, // the words of its `//! use` lines
}

program_directives :: proc(text:string,allocator:=context.temp_allocator) -> (d:Program_Directives) {
    d.metadata=make([dynamic][2]string,allocator)
    d.resources=make([dynamic][]string,allocator)
    d.stages=make([dynamic][]string,allocator)
    d.uses=make([dynamic]string,allocator)
    rest:=text
    number:=0
    for line in strings.split_lines_iterator(&rest) {
        number+=1
        trimmed:=strings.trim_space(line)
        if !strings.has_prefix(trimmed,"//!") {continue}
        switch trimmed {
        case "//! moves": d.moves=true;continue
        case "//! births": d.births=true;continue
        case "//! prepare": d.prepare=true;continue
        case "//! rebase": d.rebase=true;continue
        }
        if !strings.has_prefix(line,"//!") {continue}
        if field,value,found:=parameter_metadata(line);found {
            append(&d.metadata,[2]string{field,value})
            continue
        }
        words:=strings.fields(line,allocator)
        if len(words)<2 || words[0]!="//!" {continue}
        switch words[1] {
        case "resource": append(&d.resources,words)
        case "stage": append(&d.stages,words)
        case "vertex": if d.vertex==nil {d.vertex=words}
        case "detail": if d.detail==nil {d.detail=words}
        case "use": append(&d.uses,..words[2:])
        case "mirai":
            if d.name!="" || len(words)!=4 || !identifier_valid(words[3]) {continue}
            if _,known:=program_domain(words[2]);known {d.domain,d.name,d.line=words[2],words[3],number}
        }
    }
    return
}

// The resources of a Vfx program, from the words of its `//! resource name
// kind` lines, or what is wrong with one.
@(private)
program_resources :: proc(program:string,lines:[][]string,allocator:=context.allocator) -> (resources:[]abi.Program_Resource,problem:string) {
    list:=make([dynamic]abi.Program_Resource,allocator)
    for words in lines {
        cleared:=len(words)==5 && words[3]=="grid" && words[4]=="cleared"
        if len(words)!=4 && !cleared || !identifier_valid(words[2]) {return nil,fmt.aprintf("%s: declare a resource as `//! resource name kind`, kind %v; a grid may add `cleared`",program,RESOURCE_KINDS,allocator=allocator)}
        kind,known:=abi.Program_Resource_Kind(0),false
        for name,i in RESOURCE_KINDS {if name==words[3] {kind,known=abi.Program_Resource_Kind(i),true}}
        if !known {return nil,fmt.aprintf("%s.%s: a resource is of kind %v, not %s",program,words[2],RESOURCE_KINDS,words[3],allocator=allocator)}
        for resource in list {
            if resource.name==words[2] {return nil,fmt.aprintf("%s.%s: the program declares this resource twice",program,words[2],allocator=allocator)}
        }
        if len(list)==MAX_RESOURCES {return nil,fmt.aprintf("%s: a program reads at most %d resources",program,MAX_RESOURCES,allocator=allocator)}
        append(&list,abi.Program_Resource{strings.clone(words[2],allocator),kind,cleared})
    }
    return list[:],""
}

// The stages of a Vfx program, from the words of its `//! stage name over
// target [iterations N] [writes grid,grid]` lines, or what is wrong with one.
@(private)
program_stages :: proc(program:string,lines:[][]string,resources:[]abi.Program_Resource,allocator:=context.allocator) -> (stages:[]abi.Program_Stage,problem:string) {
    grid :: proc(resources:[]abi.Program_Resource,name:string) -> (index:int,found:bool) {
        for resource,i in resources {if resource.name==name && resource.kind==.Grid {return i,true}}
        return
    }
    list:=make([dynamic]abi.Program_Stage,allocator)
    for words in lines {
        if len(words)<5 || words[3]!="over" || !identifier_valid(words[2]) || len(words)%2!=1 {
            return nil,fmt.aprintf("%s: declare a stage as `//! stage name over particles|grid [iterations N] [writes grid,grid]`",program,allocator=allocator)
        }
        name,over:=words[2],words[4]
        if name=="initialize" || name=="update" || name=="render" {return nil,fmt.aprintf("%s.%s: initialize, update and render are not stages; name it otherwise",program,name,allocator=allocator)}
        index,is_grid:=grid(resources,over)
        if over!="particles" && !is_grid {
            return nil,fmt.aprintf("%s.%s: a stage goes over particles or over a grid the program declares as a resource, not %s",program,name,over,allocator=allocator)
        }
        stage:=abi.Program_Stage{name=strings.clone(name,allocator),over=is_grid?u8(index):abi.PROGRAM_STAGE_PARTICLES,iterations=1}
        for at:=5;at<len(words);at+=2 {
            switch words[at] {
            case "iterations":
                count,valid:=strconv.parse_int(words[at+1],10)
                if !valid || count<1 || count>MAX_ITERATIONS {
                    return nil,fmt.aprintf("%s.%s: iterations is a number from 1 to %d",program,name,MAX_ITERATIONS,allocator=allocator)
                }
                stage.iterations=u8(count)
            case "writes":
                for target in strings.split(words[at+1],",",context.temp_allocator) {
                    written,known:=grid(resources,target)
                    if !known {return nil,fmt.aprintf("%s.%s: a stage writes grids the program declares as resources, not %s",program,name,target,allocator=allocator)}
                    stage.writes|=1<<u32(written)
                }
            case:
                return nil,fmt.aprintf("%s.%s: a stage takes iterations or writes, not %s",program,name,words[at],allocator=allocator)
            }
        }
        for other in list {
            if other.name==name {return nil,fmt.aprintf("%s.%s: the program declares this stage twice",program,name,allocator=allocator)}
        }
        if len(list)==MAX_STAGES {return nil,fmt.aprintf("%s: a program has at most %d stages",program,MAX_STAGES,allocator=allocator)}
        append(&list,stage)
    }
    return list[:],""
}

// What a Surface program says it is drawn as besides what the assets draw it
// as, from the words of its `//! use` lines, or what is wrong with one.
@(private)
program_uses_declared :: proc(program:string,words:[]string,allocator:=context.allocator) -> (uses:abi.Program_Uses,problem:string) {
    for word in words {
        use,known:=abi.program_use_named(word)
        if !known {
            names:=abi.PROGRAM_USE_NAMES
            return {},fmt.aprintf("%s: `//! use %s` names no use: a Surface program is drawn as %s",program,word,strings.join(slice.enumerated_array(&names),", ",context.temp_allocator),allocator=allocator)
        }
        uses+={use}
    }
    return
}

// The function vertex of a Surface program, from the words of its `//! vertex
// [reach <metres>|reach <parameter>]` line and the reflection of its
// Parameters, or what is wrong with them. Without the line, none.
@(private)
program_vertex :: proc(program:string,words:[]string,parameters:Layout,allocator:=context.allocator) -> (vertex:abi.Program_Vertex,problem:string) {
    if words==nil {return}
    vertex.declared,vertex.reach_offset=true,-1
    usage:=fmt.tprintf("%s: declare a vertex function as `//! vertex [reach <metres>|reach <float parameter>]`",program)
    for at:=2;at<len(words);at+=1 {
        switch words[at] {
        case "reach":
            if at+1>=len(words) || vertex.reach!=0 || vertex.reach_offset>=0 {return {},strings.clone(usage,allocator)}
            at+=1
            if value,number:=strconv.parse_f64(words[at]);number {
                if !(value>=0) || value>MAX_PARAMETER_RANGE {return {},fmt.aprintf("%s: reach is metres from 0 to %v, not %s",program,f64(MAX_PARAMETER_RANGE),words[at],allocator=allocator)}
                vertex.reach=f32(value)
                continue
            }
            for field in parameters.fields {
                if field.name!=words[at] {continue}
                if field.scalar!="float32" || field.count!=1 {return {},fmt.aprintf("%s: the reach %s is a parameter of one float",program,field.name,allocator=allocator)}
                vertex.reach_offset=i32(field.offset)
            }
            if vertex.reach_offset<0 {return {},fmt.aprintf("%s: reach %s is neither a number nor a parameter of the program",program,words[at],allocator=allocator)}
        case:
            return {},strings.clone(usage,allocator)
        }
    }
    return vertex,""
}

// The detail of a Surface program, from the words of its `//! detail
// <metres>` line, or what is wrong with it. Its row stands for it only where
// the row gives what it shows from afar: a program that builds on the
// standard model of its material (mirai_surface_standard), whose look does
// not change with time, the view or a particle, and that gives no layers nor
// a reflectance of its own. Without the line, 0.
@(private)
program_detail :: proc(program:string,words:[]string,standard,reflectance:bool,layers:asset.Material_Layers,reads:abi.Program_Reads,allocator:=context.allocator) -> (detail:f32,problem:string) {
    if words==nil {return}
    value:f64
    number:=false
    if len(words)==3 {value,number=strconv.parse_f64(words[2])}
    if len(words)!=3 || !number || !(value>0) || value>MAX_PARAMETER_RANGE {
        return 0,fmt.aprintf("%s: declare its detail as `//! detail <metres>`, metres above 0 and up to %v",program,f64(MAX_PARAMETER_RANGE),allocator=allocator)
    }
    why:=""
    switch {
    case !standard:                         why="it does not build on the standard model of its material (mirai_surface_standard)"
    case reads&{.Time,.View,.Particle}!={}: why=fmt.tprintf("its look changes with %v",reads&{.Time,.View,.Particle})
    case layers!={}:                        why=fmt.tprintf("it gives the layers %v",layers)
    case reflectance:                       why="it gives a reflectance of its own"
    }
    if why!="" {return 0,fmt.aprintf("%s: `//! detail` lets its row stand for it from afar, and %s, which its row does not show; remove the line",program,why,allocator=allocator)}
    return f32(value),""
}

// What a new program of a domain starts as: the least that compiles and
// shows its parameters, with $Name where its name goes. A Surface one builds
// on the standard model of its material, so the material keeps its look.
@(private)
PROGRAM_TEMPLATES :: [Program_Domain]string{
    .Surface=`//! mirai surface $Name
//! parameter tint {"default":[1,1,1],"min":0,"max":1,"color":true}
//! parameter glow {"default":0,"min":0}
namespace $Name {
struct Parameters {float3 tint;float glow;};
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s=mirai_surface_standard(ctx);
    s.base_color*=p.tint;
    s.emission+=p.tint*p.glow;
    return s;
}
}
`,
    .Postprocess=`//! mirai postprocess $Name
//! parameter tint {"default":[1,1,1],"min":0,"max":1,"color":true}
namespace $Name {
struct Parameters {float3 tint;};
float4 evaluate(Mirai_PostProcess_Context ctx, Parameters p) {
    return float4(ctx.color.rgb*p.tint,ctx.color.a);
}
}
`,
    .Vfx=`//! mirai vfx $Name
//! parameter speed {"default":2,"min":-20,"max":20}
namespace $Name {
struct Parameters {float speed;};
struct Attributes {float phase;};
void initialize(Mirai_Vfx_Context ctx, Parameters p, inout Mirai_Vfx_Particle particle, inout Attributes a) {
    a.phase=mirai_vfx_random(particle.seed)*6.2831853;
}
void update(Mirai_Vfx_Context ctx, Parameters p, inout Mirai_Vfx_Particle particle, inout Attributes a) {
    a.phase+=p.speed*ctx.delta_time;
}
void render(Mirai_Vfx_Context ctx, Parameters p, Mirai_Vfx_Particle particle, Attributes a, inout Mirai_Vfx_Visual visual) {
    visual.color.rgb*=0.75+0.25*sin(a.phase);
}
}
`,
    .Ui=`//! mirai ui $Name
//! parameter fade {"default":0.5,"min":0,"max":1}
namespace $Name {
struct Parameters {float fade;};
float4 evaluate(Mirai_Ui_Context ctx, Parameters p) {
    return float4(ctx.color.rgb,ctx.color.a*(1.0-saturate(p.fade)*ctx.uv.y));
}
}
`,
    .Sky=`//! mirai sky $Name
//! parameter zenith {"default":[0.25,0.45,0.9],"min":0,"max":1,"color":true}
//! parameter horizon {"default":[0.85,0.9,1],"min":0,"max":1,"color":true}
//! parameter ground {"default":[0.3,0.28,0.25],"min":0,"max":1,"color":true}
//! parameter glow {"default":1,"min":0,"max":8}
namespace $Name {
struct Parameters {float3 zenith;float3 horizon;float3 ground;float glow;};
float3 evaluate(Mirai_Sky_Context ctx, Parameters p) {
    float up=ctx.direction.y;
    float3 color=up>=0.0?lerp(p.horizon,p.zenith,sqrt(up)):lerp(p.horizon,p.ground,saturate(-4.0*up));
    float facing=saturate(dot(ctx.direction,ctx.sun_direction));
    return color+p.horizon*(p.glow*ctx.sun*pow(facing,8.0));
}
}
`,
}

program_template :: proc(domain:Program_Domain,name:string,allocator:=context.allocator) -> string {
    templates:=PROGRAM_TEMPLATES
    text,_:=strings.replace_all(templates[domain],"$Name",name,allocator)
    return text
}

identifier_valid :: proc(text:string) -> bool {
    if text=="" || (text[0]>='0' && text[0]<='9') {return false}
    for c in transmute([]u8)text {if !is_word(c) {return false}}
    return true
}

// The JSON of a `//! parameter field {...}` line, or false.
@(private)
parameter_metadata :: proc(line:string) -> (field,value:string,ok:bool) {
    if !strings.has_prefix(line,"//!") {return}
    text:=line[3:]
    if len(text)==0 || !is_space(text[0]) {return}
    text=skip_spaces(text)
    if !strings.has_prefix(text,"parameter") {return}
    text=text[len("parameter"):]
    if len(text)==0 || !is_space(text[0]) {return}
    text=skip_spaces(text)
    end:=0
    for end<len(text) && is_word(text[end]) {end+=1}
    if end==0 || end>=len(text) || !is_space(text[end]) {return}
    field=text[:end]
    value=strings.trim_right(skip_spaces(text[end:])," \t\r\v\f")
    return field,value,len(value)>=2 && value[0]=='{' && value[len(value)-1]=='}'
}

@(private)
json_truthy :: proc(value:json.Value) -> bool {
    switch v in value {
    case json.Null: return false
    case json.Boolean: return v
    case json.Integer: return v!=0
    case json.Float: return v!=0
    case json.String: return v!=""
    case json.Array: return len(v)>0
    case json.Object: return len(v)>0
    }
    return false
}

// A bound of a parameter: a finite number within the range the loader takes.
@(private)
json_bound :: proc(value:json.Value) -> (bound:f64,ok:bool) {
    #partial switch v in value {
    case json.Integer: bound,ok=f64(v),true
    case json.Float:   bound,ok=v,true
    }
    return bound,ok && !math.is_nan(bound) && !math.is_inf(bound) && abs(bound)<=MAX_PARAMETER_RANGE
}

@(private)
layout_hash :: proc(layout:Layout) -> string {
    hash:Sha256
    sha_begin(&hash)
    sha_text(&hash,fmt.tprintf("%d;",layout.size))
    for field in layout.fields {sha_text(&hash,fmt.tprintf("%s,%s,%s,%d,%d;",field.name,field.kind,field.scalar,field.count,field.offset))}
    return sha_hex(&hash,context.temp_allocator)
}

@(private)
layout_read :: proc(path,wanted_fingerprint:string,allocator:=context.allocator) -> (layout:Layout,ok:bool) {
    data,error:=os.read_entire_file(path,context.temp_allocator)
    cached:Layout_Cache
    if error!=nil || serial.text_decode(string(data),&cached,allocator)!="" || cached.fingerprint!=wanted_fingerprint || layout_hash(cached.layout)!=cached.layout_hash {return}
    cache_touch(path)
    return cached.layout,true
}

@(private)
layout_write :: proc(path,layout_fingerprint:string,layout:Layout) {
    text,_:=serial.text_encode(Layout_Cache{layout_fingerprint,layout_hash(layout),layout},.Pretty,context.temp_allocator)
    write_file_atomic(path,text)
}

@(private)
reflection_include_dirs :: proc(
    command:^[dynamic]string,root,copied,source_folder:string,plugins:[]string,
) {
    append(command,"-I",path_parent(copied),
        "-I",path_join(copied,"builtin",allocator=context.temp_allocator),
        "-I",path_join(copied,"project",allocator=context.temp_allocator),"-I",source_folder)
    for folder in ENGINE_INCLUDES {
        append(command,"-I",path_join(root,folder,allocator=context.temp_allocator))
    }
    for folder in plugins {append(command,"-I",folder)}
}

// The layouts of the structs of a program, Name::Parameters and, with
// attributes, Name::Attributes, as Slang reflects them in uniform buffers of
// one compilation. vfx: the program is of the Vfx domain, which has its own
// contract. An empty struct (Parameters of a material with none, Attributes)
// has no fields. said: what Slang said of the program when it does not
// compile; compile_error: that is why it failed (another compilation of the
// same sources fails the same). plugins: the folders of the shaders of the
// plugins, where it finds what it includes of theirs as the stages do.
// copied: the programs as the generation copies them, below the include
// folder that holds the constants they share with the CPU.
@(private)
layout_reflect :: proc(
    runner:^Runner,slangc,root,copied,source_folder,name,temporary:string,included:string,
    allocator:=context.allocator,attributes:=false,vfx:=false,prelude:="",said:^[]Diagnostic=nil,
    plugins:[]string=nil,memory:=Memory{},
) -> (layouts:[2]Layout,error:string,compile_error:bool) {
    TYPES :: [2]string{"Parameters","Attributes"}
    types:=TYPES
    count:=2 if attributes else 1
    wrapper:=path_join(temporary,fmt.tprintf("%s.slang",name),allocator=context.temp_allocator)
    reflected:=path_join(temporary,fmt.tprintf("%s.json",name),allocator=context.temp_allocator)
    text:=strings.builder_make(context.temp_allocator)
    strings.write_string(&text,"#define MIRAI_VFX_REFLECTION 1\n#include \"mirai_vfx.slang\"\n" if vfx else "#define MIRAI_MATERIAL_REFLECTION 1\n"+PROGRAM_LIBRARY)
    strings.write_string(&text,prelude)
    fmt.sbprintf(&text,"#include \"%s\"\n",included)
    for i in 0..<count {fmt.sbprintf(&text,"[[vk::binding(%d,0)]] ConstantBuffer<%s::%s> mirai_reflect_%d;\n",i,name,types[i],i)}
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] RWStructuredBuffer<uint> mirai_result;\n",count)
    strings.write_string(&text,"[shader(\"compute\")][numthreads(1,1,1)] void reflect_main(uint3 id:SV_DispatchThreadID) {mirai_result[id.x]=id.x;}\n")
    if !write_file(wrapper,text.buf[:]) {return {},strings.clone("could not write the reflection program",allocator),false}
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,slangc,wrapper)
    reflection_include_dirs(&command,root,copied,source_folder,plugins)
    append(&command,
        "-entry","reflect_main","-target","spirv","-profile","spirv_1_5",
        "-reflection-json",reflected,"-o",path_join(temporary,fmt.tprintf("%s.spv",name),allocator=context.temp_allocator),SLANG_DIAGNOSTICS_FLAG,
    )
    output,ran:=slang_run(runner,command[:],context.temp_allocator,memory)
    if !ran {
        diagnostics:=slang_diagnostics(output,allocator)
        if said!=nil {said^=diagnostics}
        // A compiler that was stopped or did not start says nothing of the program: that is no layout.
        if len(diagnostics)==0 {return {},fmt.aprintf("%s: %s",name,strings.trim_space(output) if output!="" else "slangc failed",allocator=allocator),false}
        return {},diagnostics_text(diagnostics,allocator),!runner_cancelled(runner)
    }
    data,readable:=read_json(reflected,context.temp_allocator)
    parameters,_:=data["parameters"].(json.Array)
    if !readable {return {},fmt.aprintf("%s: Slang did not write its reflection",name,allocator=allocator),false}
    types_loop: for i in 0..<count {
        for value in parameters {
            parameter,_:=value.(json.Object)
            if json_text(parameter["name"])!=fmt.tprintf("mirai_reflect_%d",i) {continue}
            type,_:=parameter["type"].(json.Object)
            element,_:=type["elementType"].(json.Object)
            sizes,_:=element["sizes"].(json.Array)
            found_size:=false
            layout:=&layouts[i]
            for entry in sizes {
                size,_:=entry.(json.Object)
                if json_text(size["kind"])=="uniform" {layout.size,found_size=json_int(size["value"])}
            }
            fields,_:=element["fields"].(json.Array)
            layout.fields=make([]Layout_Field,len(fields),allocator)
            for entry,j in fields {
                field,_:=entry.(json.Object)
                field_type,_:=field["type"].(json.Object)
                binding,_:=field["binding"].(json.Object)
                element_count:=1
                if _,has_count:=field_type["elementCount"];has_count {element_count,_=json_int(field_type["elementCount"])}
                scalar_type:=field_type
                if element_type,is_vector:=field_type["elementType"].(json.Object);is_vector {scalar_type=element_type}
                offset,_:=json_int(binding["offset"])
                layout.fields[j]={strings.clone(json_text(field["name"]),allocator),strings.clone(json_text(field_type["kind"]),allocator),strings.clone(json_text(scalar_type["scalarType"]),allocator),element_count,offset}
            }
            if !found_size && len(fields)>0 {break}
            continue types_loop
        }
        return {},fmt.aprintf("%s: the reflection has no %s; check that %s is the Slang %s or later the engine pins (`mirai setup slang`)",name,types[i],slangc,SLANG_VERSION,allocator=allocator),false
    }
    return layouts,"",false
}

// A parameter of a program from the field Slang reflected and its metadata;
// problem says what is wrong with them.
@(private)
program_parameter :: proc(field:Layout_Field,meta:json.Object,allocator:=context.allocator) -> (parameter:abi.Program_Parameter,problem:string) {
    count:=field.count
    switch field.scalar {
    case "float32": parameter.kind=.Float
    case "int32":   parameter.kind=.Int
    case "uint32":  parameter.kind=.Uint
    case "bool":    parameter.kind=.Bool
    case: count=0
    }
    if (field.kind!="scalar" && field.kind!="vector") || count<1 || count>4 {return {},"only float/int/uint/bool scalars and vectors1..4 are supported"}
    if field.offset%4!=0 || field.offset+count*4>PARAMETER_BYTES {return {},"unaligned parameter"}
    parameter.name,parameter.components,parameter.offset=strings.clone(field.name,allocator),u8(count),u16(field.offset)
    if json_text(meta["kind"])=="texture" {
        if parameter.kind!=.Uint || count!=1 {return {},"texture parameters must be uint"}
        parameter.kind=.Texture
    }
    parameter.min,parameter.max=-1e20,1e20
    valid_range:=true
    if value,has:=meta["min"];has {parameter.min,valid_range=json_bound(value)}
    if value,has:=meta["max"];has && valid_range {parameter.max,valid_range=json_bound(value)}
    if !valid_range || parameter.min>parameter.max {return {},"invalid parameter range"}
    given,has_default:=meta["default"]
    defaults:=[]json.Value{given}
    if list,is_list:=given.(json.Array);is_list {defaults=list[:]}
    if has_default && len(defaults)!=count {return {},fmt.aprintf("default must have %d components",count,allocator=allocator)}
    // Without a default, a texture is none, a bool false and a number 0.
    for i in 0..<count {
        n:f64
        number:=!has_default && parameter.kind!=.Texture && parameter.kind!=.Bool
        valid:=!has_default
        if has_default {
            #partial switch v in defaults[i] {
            case json.String:  valid=parameter.kind==.Texture
            case json.Boolean: valid,n=parameter.kind==.Bool,f64(u8(v))
            case json.Integer: number,n=true,f64(v)
            case json.Float:   number,n=true,v
            }
        }
        if number {
            valid=parameter.kind!=.Texture && parameter.kind!=.Bool && !math.is_nan(n) && !math.is_inf(n) && parameter.min<=n && n<=parameter.max
            if parameter.kind==.Uint {valid&&=math.trunc(n)==n && n>=0 && n<=4294967295}
            if parameter.kind==.Int {valid&&=math.trunc(n)==n && n>=-2147483648 && n<=2147483647}
        }
        if !valid {return {},"invalid typed default"}
        parameter.defaults[i]=n
    }
    parameter.srgb,parameter.normal,parameter.color=json_truthy(meta["srgb"]),json_truthy(meta["normal"]),json_truthy(meta["color"])
    if parameter.color && (parameter.kind!=.Float || count!=3) {return {},"a color is three floats"}
    if group,has:=meta["group"];has {
        text,is_text:=group.(json.String)
        if !is_text || text=="" || len(text)>PARAMETER_GROUP_BYTES {return {},fmt.aprintf("group must be a name of 1 to %d bytes",PARAMETER_GROUP_BYTES,allocator=allocator)}
        parameter.group=strings.clone(text,allocator)
    }
    return parameter,""
}

// The first parameter the metadata declares that the layout lacks; "" when it has them all.
@(private)
layout_missing :: proc(layout:Layout,metadata:map[string]json.Object) -> string {
    for name in metadata {
        found:=false
        for field in layout.fields {found||=field.name==name}
        if !found {return name}
    }
    return ""
}

// The loader of a program: its Parameters read from the 256 bytes at the
// offsets Slang reflected. The fields are those program_parameter accepted.
@(private)
program_loader :: proc(b:^strings.Builder,name:string,layout:Layout) {
    fmt.sbprintf(b,"%s::Parameters mirai_load_%s(float4 packed[16]) {{\n    %s::Parameters p;\n",name,name,name)
    for field in layout.fields {
        scalar,count:=field.scalar,field.count
        base:string
        switch scalar {
        case "float32": base="float"
        case "int32": base="int"
        case "uint32": base="uint"
        case "bool": base="bool"
        }
        fmt.sbprintf(b,"    p.%s=",field.name)
        if count>1 {fmt.sbprintf(b,"%s%d(",base,count)}
        for i in 0..<count {
            word:=field.offset/4+i
            names:="xyzw"
            component:=names[word%4:][:1]
            if i>0 {strings.write_byte(b,',')}
            switch scalar {
            case "uint32": fmt.sbprintf(b,"asuint(packed[%d].%s)",word/4,component)
            case "int32": fmt.sbprintf(b,"asint(packed[%d].%s)",word/4,component)
            case "bool": fmt.sbprintf(b,"(asuint(packed[%d].%s)!=0)",word/4,component)
            case: fmt.sbprintf(b,"packed[%d].%s",word/4,component)
            }
        }
        strings.write_string(b,");\n" if count>1 else ";\n")
    }
    strings.write_string(b,"    return p;\n}\n")
}

// Copies program sources with the bytes the repository has: a generation is
// the same on every platform.
@(private)
copy_sources :: proc(files:^Sources,source,target:string) -> (failed:string) {
    for path in sources_below(files,source) {
        relative,_:=path_relative(path,source)
        destination:=path_join(target,relative,allocator=context.temp_allocator)
        os.make_directory_all(path_parent(destination))
        data:=sources_file(files,path).data
        if !strings.has_suffix(path,".slang") {
            err:os.Error
            if data,err=os.read_entire_file(path,context.temp_allocator);err!=nil {return fmt.tprintf("%s could not be read (%v)",path,err)}
        }
        if err:=os.write_entire_file(destination,data);err!=nil {return fmt.tprintf("%s could not be written (%v)",destination,err)}
    }
    return ""
}

// The includes a generation writes for the stages that evaluate programs:
// the sources of the programs of a domain, their typed loaders and the
// dispatcher of the domain. A stage includes the one it calls, so a program
// only reaches the stages of its domain.
// The Surface include of the include folder evaluates no program: only the
// stages of a program (`//! per surface program`) have one, the include of
// SURFACE_FOLDER/<name>. No stage evaluates a program for coverage: a masked
// material is cut by its mask map.
SURFACE_INCLUDE :: "surface_programs.slang"
SURFACE_FOLDER :: "surface" // of the include, the folder of the include of each Surface program
POSTPROCESS_INCLUDE :: "postprocess_programs.slang"
VFX_INCLUDE :: "vfx_programs.slang"
VFX_FOLDER :: "vfx" // of the include, the folder of the include of each Vfx program
@(private)
VFX_HEADER :: "// Generated by mirai shaders. DO NOT EDIT. Included by particle_programs.slang of the vfx plugin,\n// which declares particle_data. The stages a source marks `//! per vfx program` are compiled once\n// for each Vfx program, with the include of that program alone.\n#ifndef MIRAI_VFX_PROGRAMS\n#define MIRAI_VFX_PROGRAMS\n#include \"mirai_vfx.slang\"\n"
UI_INCLUDE :: "ui_programs.slang"
SKY_INCLUDE :: "sky_programs.slang"
SKY_FOLDER :: "sky" // of the include, the folder of the include of each Sky program
// What the programs of every domain but Vfx are written against: the contract
// and the module of the arithmetic of its duals, which the stages of no
// program go without (they import the types alone, mirai_dual).
@(private)
PROGRAM_LIBRARY :: "#include \"mirai_material.slang\"\nimport mirai_dual_ops;\n"

// The indices of the resources of a Vfx program in its namespace, before
// its source: its functions name them.
@(private)
vfx_prelude :: proc(name:string,resources:[]abi.Program_Resource) -> string {
    if len(resources)==0 {return ""}
    names:=strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&names,"namespace %s {{",name)
    for resource,slot in resources {fmt.sbprintf(&names,"static const uint %s=%du;",resource.name,slot)}
    strings.write_string(&names,"}\n")
    return strings.to_string(names)
}

// The include of a Vfx program alone (VFX_FOLDER/<name>/VFX_INCLUDE), with
// which the stages marked `//! per vfx program` are compiled for it; its
// program source is inline or an include. A message for Attributes a particle does not hold.
@(private)
vfx_program_include :: proc(
    name,prelude:string,included:string,parameters,attributes:Layout,
    stages:[]abi.Program_Stage,said:Program_Directives,
) -> (text,problem:string) {
    own:=strings.builder_make(context.temp_allocator)
    strings.write_string(&own,VFX_HEADER)
    strings.write_string(&own,prelude)
    fmt.sbprintf(&own,"#include \"%s\"\n",included)
    program_loader(&own,name,parameters)
    if failure:=vfx_attributes(&own,name,attributes);failure!="" {return "",failure}
    fmt.sbprintf(&own,"#ifdef PARTICLES_WRITABLE\nbool mirai_vfx_initialize(uint id,float4 packed[16],uint attributes,Mirai_Vfx_Context ctx,inout Mirai_Vfx_Particle value) {{%s::Attributes a=(%s::Attributes)0;%s::initialize(ctx,mirai_load_%s(packed),value,a);mirai_attributes_store_%s(attributes,a);return true;}}\n",name,name,name,name,name)
    fmt.sbprintf(&own,"bool mirai_vfx_update(uint id,float4 packed[16],uint attributes,Mirai_Vfx_Context ctx,inout Mirai_Vfx_Particle value) {{%s::Attributes a=mirai_attributes_load_%s(attributes);%s::update(ctx,mirai_load_%s(packed),value,a);mirai_attributes_store_%s(attributes,a);return true;}}\n",name,name,name,name,name)
    if said.rebase {
        fmt.sbprintf(&own,"void mirai_vfx_rebase(uint at,float3 origin_shift) {{%s::Attributes a=mirai_attributes_load_%s(at);%s::rebase(origin_shift,a);mirai_attributes_store_%s(at,a);}}\n",
            name,name,name,name)
    } else {
        strings.write_string(&own,"void mirai_vfx_rebase(uint at,float3 origin_shift) {}\n")
    }
    particles,cells:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
    for stage,index in stages {
        if stage.over==abi.PROGRAM_STAGE_PARTICLES {
            fmt.sbprintf(&particles,"case %d: {{%s::Attributes a=mirai_attributes_load_%s(attributes);%s::%s(ctx,mirai_load_%s(packed),value,a);mirai_attributes_store_%s(attributes,a);return true;}}",index,name,name,name,stage.name,name,name)
        } else {
            fmt.sbprintf(&cells,"case %d: %s::%s(cell,mirai_load_%s(packed));return true;",index,name,stage.name,name)
        }
    }
    if said.prepare {
        fmt.sbprintf(&own,"void mirai_vfx_prepare(uint id,float4 packed[16],Mirai_Vfx_Context ctx) {{%s::prepare(ctx,mirai_load_%s(packed));}}\n",name,name)
    } else {
        strings.write_string(&own,"void mirai_vfx_prepare(uint id,float4 packed[16],Mirai_Vfx_Context ctx) {}\n")
    }
    if said.births {
        fmt.sbprintf(&own,"uint mirai_vfx_births(uint id,float4 packed[16],Mirai_Vfx_Context ctx) {{return %s::births(ctx,mirai_load_%s(packed));}}\n",name,name)
    } else {
        strings.write_string(&own,"uint mirai_vfx_births(uint id,float4 packed[16],Mirai_Vfx_Context ctx) {return 0u;}\n")
    }
    fmt.sbprintf(&own,"bool mirai_vfx_particle_stage(uint id,uint stage,float4 packed[16],uint attributes,Mirai_Vfx_Context ctx,inout Mirai_Vfx_Particle value) {{switch(stage) {{%sdefault:return false;}}}}\n",strings.to_string(particles))
    fmt.sbprintf(&own,"bool mirai_vfx_cell_stage(uint id,uint stage,float4 packed[16],Mirai_Vfx_Cell cell) {{switch(stage) {{%sdefault:return false;}}}}\n#endif\n",strings.to_string(cells))
    fmt.sbprintf(&own,"bool mirai_vfx_render(uint id,float4 packed[16],uint attributes,Mirai_Vfx_Context ctx,Mirai_Vfx_Particle value,inout Mirai_Vfx_Visual visual) {{%s::render(ctx,mirai_load_%s(packed),value,mirai_attributes_load_%s(attributes),visual);return true;}}\n#endif\n",name,name,name)
    return strings.to_string(own),""
}

// The source and the loader of a Surface program.
@(private)
surface_program_source :: proc(
    b:^strings.Builder,name,namespace:string,included:string,parameters:Layout,
) {
    fmt.sbprintf(b,"#ifndef MIRAI_PROGRAM_%s\n#define MIRAI_PROGRAM_%s\n",name,name)
    fmt.sbprintf(b,"#include \"%s\"\n",included)
    program_loader(b,namespace,parameters)
    strings.write_string(b,"#endif\n")
}

// The mark of a stage compiled for each Surface program with a function vertex
// and not for itself (shaders.odin jobs_collect).
VERTEX_ONLY :: "//! per vertex program only"

// The include of a Surface program alone (SURFACE_FOLDER/<name>/SURFACE_INCLUDE),
// with which the stages marked `//! per surface program` are compiled for it:
// they evaluate it for every material they are given, which are its own.
// vertex: it has a function vertex, which mirai_vertex_program calls in the
// stages marked `//! per vertex program` and in its stages marked `//! per
// surface program`, which MIRAI_PROGRAM_VERTEX tells. derivatives: its
// evaluation takes derivatives across the pixels of a quad (surface_probe).
@(private)
surface_program_include :: proc(
    name,namespace:string,included:string,parameters:Layout,vertex:=false,derivatives:=true,
) -> string {
    own:=strings.builder_make(context.temp_allocator)
    strings.write_string(&own,"// Generated by mirai shaders. DO NOT EDIT. The stages a source marks `//! per surface program`\n// are compiled once for each Surface program, with the include of that program alone.\n")
    strings.write_string(&own,"#ifndef MIRAI_SURFACE_PROGRAMS\n#define MIRAI_SURFACE_PROGRAMS\n"+PROGRAM_LIBRARY)
    strings.write_string(&own,"#define MIRAI_HAS_SURFACE_PROGRAM 1\n")
    fmt.sbprintf(&own,"static const bool mirai_program_derivatives = %v;\n",derivatives)
    surface_program_source(&own,name,namespace,included,parameters)
    fmt.sbprintf(&own,"bool mirai_evaluate_program(uint id,float4 packed[16],"+
        "Mirai_Surface_Context ctx,inout Mirai_Surface value) "+
        "{{value=%s::evaluate(ctx,mirai_load_%s(packed));return true;}}\n",namespace,namespace)
    if vertex {
        strings.write_string(&own,"#define MIRAI_PROGRAM_VERTEX 1\n")
        fmt.sbprintf(&own,"bool mirai_vertex_program(uint id,float4 packed[16],"+
            "Mirai_Vertex_Context ctx,inout Mirai_Vertex value) "+
            "{{value=%s::vertex(ctx,mirai_load_%s(packed));return true;}}\n",namespace,namespace)
    } else {
        strings.write_string(&own,NO_VERTEX_PROGRAM)
    }
    strings.write_string(&own,"#endif\n")
    return strings.to_string(own)
}

// The include of a Sky program alone (SKY_FOLDER/<name>/SKY_INCLUDE), with
// which the stages marked `//! per sky program` are compiled for it: they
// draw the image of the sky it gives (render/sky_program.odin).
@(private)
sky_program_include :: proc(name,namespace:string,included:string,parameters:Layout) -> string {
    own:=strings.builder_make(context.temp_allocator)
    strings.write_string(&own,"// Generated by mirai shaders. DO NOT EDIT. The stages a source marks `//! per sky program`\n// are compiled once for each Sky program, with the include of that program alone.\n")
    strings.write_string(&own,"#ifndef MIRAI_SKY_PROGRAMS\n#define MIRAI_SKY_PROGRAMS\n"+PROGRAM_LIBRARY)
    surface_program_source(&own,name,namespace,included,parameters)
    fmt.sbprintf(&own,"float3 mirai_sky_program(float4 packed[16],Mirai_Sky_Context ctx) {{return %s::evaluate(ctx,mirai_load_%s(packed));}}\n#endif\n",namespace,namespace)
    return strings.to_string(own)
}

// The function vertex of the stages without a program, or of one that moves no vertices.
@(private)
NO_VERTEX_PROGRAM :: "bool mirai_vertex_program(uint id,float4 packed[16],Mirai_Vertex_Context ctx,inout Mirai_Vertex value) {return false;}\n"

// The value the default material of an alpha probe gives alpha, and its
// standard model too: a program whose probe stores it leaves alpha as the
// material has it.
@(private)
PROBE_ALPHA :: f32(0.7568359375)
@(private)
PROBE_BINDING :: 100 // past those of what a program includes

// The constants of the frame of a probe, `frame` as scene.slang names them,
// with what the extensions of the generation add (extensions.slang): a
// program reads them as in its stages, each value one the probe does not know.
// The function vertex of a program places what faces the view as the stages
// do (mirai_billboard_screen and mirai_billboard_axial of scene.slang), by
// what they read of the frame.
@(private)
probe_frame :: proc(b:^strings.Builder,binding:int) {
    fmt.sbprintf(b,"#include \"native.slang\"\n#include \"common.slang\"\n[[vk::binding(%d,0)]] ConstantBuffer<Frame_Data> frame;\n",binding)
    strings.write_string(b,"float3 mirai_billboard_screen(float3 center,float2 corner,float2 size) {return center+(frame.view[0].xyz*corner.x*size.x+frame.view[1].xyz*corner.y*size.y)*0.5;}\n")
    strings.write_string(b,"float3 mirai_billboard_axial(float3 center,float3 axis,float2 corner,float2 size) {return center+(cross(axis,frame.eye.xyz-center)*corner.x*size.x+axis*corner.y*size.y)*0.5;}\n")
    // The ground uses the supplied footprint even when a program takes no quad derivatives.
    strings.write_string(b,`float4 mirai_ground_color(Mirai_Surface_Context ctx, float3 world_position, float4 fallback) {
    float4 color = mirai_sample_texture_grad(0u, world_position.xz, ctx.position_dx.xz, ctx.position_dy.xz);
    return color + fallback * (1.0 - color.a);
}
`)
}

// Whether a Surface program sets alpha, by its alpha alone compiled and
// optimized: what keeps the alpha of the default material or of the standard
// model folds into the constant they give. A masked material whose program
// sets it is an error of the material (a mask map cuts it); a blended one
// shows it. ok: the compiler ran; the reflection says why when it did not.
// refused: it ran and refused the evaluation alone (surface_probe).
@(private)
alpha_probe :: proc(
    runner:^Runner,slangc,root,copied,source_folder,name,temporary:string,included:string,
    plugins:[]string=nil,memory:=Memory{},
) -> (coverage,ok,refused:bool) {
    wrapper:=path_join(temporary,fmt.tprintf("%s.alpha.slang",name),allocator=context.temp_allocator)
    compiled:=path_join(temporary,fmt.tprintf("%s.alpha.spv",name),allocator=context.temp_allocator)
    text:=strings.builder_make(context.temp_allocator)
    strings.write_string(&text,PROGRAM_LIBRARY)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] RWStructuredBuffer<float4> mirai_probe_values;\n",PROBE_BINDING)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] RWStructuredBuffer<Mirai_Surface_Context> mirai_probe_contexts;\n",PROBE_BINDING+1)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] RWStructuredBuffer<float> mirai_probe_alpha;\n",PROBE_BINDING+2)
    probe_frame(&text,PROBE_FRAME)
    // A read of a texture depends on all it is given and on how it reads.
    strings.write_string(&text,"float4 mirai_probe_value(uint kind,uint index,float2 uv,float4 more=float4(0.0)) {return mirai_probe_values[(kind*977u+index+asuint(uv.x)*3u+asuint(uv.y)*5u+asuint(more.x)*7u+asuint(more.y)*11u+asuint(more.z)*13u+asuint(more.w)*17u)&63u];}\n")
    fmt.sbprintf(&text,"Mirai_Surface mirai_surface_default(Mirai_Surface_Context ctx) {{Mirai_Surface s=(Mirai_Surface)0;s.normal=ctx.normal;s.alpha=%.10f;return s;}}\n",PROBE_ALPHA)
    strings.write_string(&text,"Mirai_Surface mirai_surface_standard(Mirai_Surface_Context ctx) {return mirai_surface_default(ctx);}\n")
    strings.write_string(&text,"float4 mirai_sample_texture(Mirai_Surface_Context ctx,uint index,float2 uv,float lod) {return mirai_probe_value(1u,index,uv,float4(lod,0.0,0.0,0.0));}\n")
    strings.write_string(&text,"float4 mirai_sample_texture(Mirai_PostProcess_Context ctx,uint index,float2 uv,float lod) {return mirai_probe_value(2u,index,uv,float4(lod,0.0,0.0,0.0));}\n")
    strings.write_string(&text,"float4 mirai_sample_texture_level(uint index,float2 uv,float level) {return mirai_probe_value(3u,index,uv,float4(level,0.0,0.0,0.0));}\n")
    strings.write_string(&text,"float4 mirai_sample_texture_grad(uint index,float2 uv,float2 dx,float2 dy) {return mirai_probe_value(4u,index,uv,float4(dx,dy));}\n")
    strings.write_string(&text,"float4 mirai_sample_texture(Mirai_Surface_Context ctx,uint index,Mirai_Dual2 uv) {return mirai_probe_value(9u,index,uv.value,float4(uv.dx,uv.dy));}\n")
    strings.write_string(&text,"Mirai_Dual2 mirai_uv0(Mirai_Surface_Context ctx) {return mirai_dual(ctx.uv0,mirai_probe_value(10u,0u,ctx.uv0).xy,mirai_probe_value(10u,1u,ctx.uv0).xy);}\n")
    strings.write_string(&text,"Mirai_Dual2 mirai_uv1(Mirai_Surface_Context ctx) {return mirai_dual(ctx.uv1,mirai_probe_value(10u,2u,ctx.uv1).xy,mirai_probe_value(10u,3u,ctx.uv1).xy);}\n")
    strings.write_string(&text,"Mirai_Dual3 mirai_vertex_normal(Mirai_Surface_Context ctx) {return mirai_dual(ctx.vertex_normal,mirai_probe_value(10u,4u,ctx.uv0).xyz,mirai_probe_value(10u,5u,ctx.uv0).xyz);}\n")
    strings.write_string(&text,"float4 mirai_sample_texture_projected(Mirai_Surface_Context ctx,uint index,float3 u,float3 v,float metres) {return mirai_probe_value(5u,index,float2(dot(ctx.world_position,u),dot(ctx.world_position,v)),float4(metres,0.0,0.0,0.0));}\n")
    strings.write_string(&text,"float2 mirai_texture_size(uint index) {return mirai_probe_value(6u,index,float2(0.0)).xy;}\n")
    strings.write_string(&text,"float4 mirai_scene_color(Mirai_PostProcess_Context ctx,float2 uv) {return mirai_probe_value(7u,1u,uv);}\n")
    strings.write_string(&text,"float mirai_scene_depth(Mirai_PostProcess_Context ctx,float2 uv) {return mirai_probe_value(7u,2u,uv).x;}\n")
    strings.write_string(&text,"float3 mirai_scene_normal(Mirai_PostProcess_Context ctx,float2 uv) {return mirai_probe_value(7u,3u,uv).xyz;}\n")
    strings.write_string(&text,"Mirai_Outline mirai_outline(Mirai_PostProcess_Context ctx,float2 uv) {return (Mirai_Outline)0;}\n")
    fmt.sbprintf(&text,"#include \"%s\"\n",included)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] ConstantBuffer<%s::Parameters> mirai_probe_parameters;\n",PROBE_BINDING+3,name)
    // A fragment stage, where a program may take derivatives of its own.
    fmt.sbprintf(&text,"[shader(\"fragment\")] float4 probe_main() : SV_Target {{mirai_probe_alpha[0]=%s::evaluate(mirai_probe_contexts[0],mirai_probe_parameters).alpha;return float4(0.0);}}\n",name)
    if !write_file(wrapper,text.buf[:]) {return}
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,slangc,wrapper)
    reflection_include_dirs(&command,root,copied,source_folder,plugins)
    append(&command,"-entry","probe_main","-o",compiled,"-warnings-disable","40100,41035")
    append(&command,..SPIRV_FLAGS)
    append(&command,..PROBE_OPTIMIZATION)
    append(&command,SLANG_DIAGNOSTICS_FLAG)
    if said,ran:=slang_run(runner,command[:],context.temp_allocator,memory);!ran {
        refused=len(slang_diagnostics(said,context.temp_allocator))>0
        return
    }
    spirv,read_error:=os.read_entire_file(compiled,context.temp_allocator)
    if read_error!=nil {return}
    return !probe_stores_constant(spirv,transmute(u32)PROBE_ALPHA),true,false
}

// What the probe of a Surface program reads each class of its context from:
// the buffer at PROBE_READS plus the class, and plus PROBE_READ_CLASSES for
// the context of its function vertex.
@(private)
PROBE_READS :: PROBE_BINDING+6
@(private)
PROBE_READ_CLASSES :: len(abi.Program_Read)
@(private)
PROBE_READ_NAMES :: [abi.Program_Read]string{.Time="time",.View="view",.Place="place",.Particle="particle"}
// Where a probe has the constants of the frame (probe_frame).
@(private)
PROBE_FRAME :: PROBE_READS+2*PROBE_READ_CLASSES

// Whether a Surface program takes derivatives across the pixels of a quad,
// and what it and its function vertex read of their contexts: its evaluation
// (and its function vertex) compiled alone in a fragment stage and optimized,
// where the library samples by a plain uv (mirai_sample_texture with a
// float2) by the derivatives of the quad and by nothing else (by a dual uv, a
// level, gradients or the footprint of the point): what is left of a
// derivative, or of a sample or a level query that takes one, the program
// asks for. The resolve of one without any evaluates no quad again
// (vis_resolve.frag). Each class of the contexts (abi.Program_Read) comes from
// a buffer of its own, which the optimized code still reads where the
// program does. ok: the compiler ran. refused: it ran and refused the
// evaluation alone (it names what only the stages declare), which the same
// sources do again.
@(private)
surface_probe :: proc(
    runner:^Runner,slangc,root,copied,source_folder,name,temporary:string,included:string,
    vertex:bool,plugins:[]string=nil,memory:=Memory{},
) -> (derivatives:bool,reads,vertex_reads:abi.Program_Reads,ok,refused:bool) {
    wrapper:=path_join(temporary,fmt.tprintf("%s.probe.slang",name),allocator=context.temp_allocator)
    compiled:=path_join(temporary,fmt.tprintf("%s.probe.spv",name),allocator=context.temp_allocator)
    text:=strings.builder_make(context.temp_allocator)
    strings.write_string(&text,PROGRAM_LIBRARY)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] RWStructuredBuffer<Mirai_Surface> mirai_probe_surfaces;\n",PROBE_BINDING)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] StructuredBuffer<float4> mirai_probe_inputs;\n",PROBE_BINDING+1)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] Texture2D mirai_probe_texture;\n[[vk::binding(%d,0)]] SamplerState mirai_probe_sampler;\n",PROBE_BINDING+2,PROBE_BINDING+3)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] RWStructuredBuffer<Mirai_Vertex> mirai_probe_vertices;\n",PROBE_BINDING+5)
    probe_frame(&text,PROBE_FRAME)
    for class_name,class in PROBE_READ_NAMES {
        fmt.sbprintf(&text,"[[vk::binding(%d,0)]] StructuredBuffer<float4> mirai_probe_%s;\n",PROBE_READS+int(class),class_name)
        fmt.sbprintf(&text,"[[vk::binding(%d,0)]] StructuredBuffer<float4> mirai_probe_vertex_%s;\n",PROBE_READS+PROBE_READ_CLASSES+int(class),class_name)
    }
    strings.write_string(&text,"Mirai_Surface_Context mirai_probe_surface_context() {Mirai_Surface_Context c=(Mirai_Surface_Context)0;\n")
    strings.write_string(&text,"c.normal=mirai_probe_inputs[0].xyz;c.vertex_normal=mirai_probe_inputs[1].xyz;c.tangent=mirai_probe_inputs[2];c.uv0=mirai_probe_inputs[3].xy;c.uv1=mirai_probe_inputs[3].zw;\n")
    strings.write_string(&text,"c.lod=mirai_probe_inputs[4].x;c.lod1=mirai_probe_inputs[4].y;c.ray=mirai_probe_inputs[4].z>0.0;c.wet=mirai_probe_inputs[4].w;c.position_dx=mirai_probe_inputs[5].xyz;c.position_dy=mirai_probe_inputs[6].xyz;\n")
    strings.write_string(&text,"c.vertex_color=mirai_probe_inputs[7];c.material_values=asuint(mirai_probe_inputs[8].x);c.material=asuint(mirai_probe_inputs[8].y);\n")
    strings.write_string(&text,"c.time=mirai_probe_time[0].x;c.previous_time=mirai_probe_time[0].y;\n")
    strings.write_string(&text,"c.screen=mirai_probe_view[0].xy;c.screen_size=mirai_probe_view[0].zw;c.depth=mirai_probe_view[1].x;c.scene_depth=mirai_probe_view[1].y;c.eye_distance=mirai_probe_view[1].z;c.view_direction=mirai_probe_view[2].xyz;\n")
    // The sun of the view, as material_context gives it (scene.slang): a read or a derivative under a branch on it
    // is the program's, not folded away as one under a sun that is never there.
    strings.write_string(&text,"c.sun_direction=mirai_probe_view[3];c.sun_color=mirai_probe_view[4].xyz;\n")
    strings.write_string(&text,"c.world_position=mirai_probe_place[0].xyz;c.origin=asint(mirai_probe_place[1].xyz);c.object_position=mirai_probe_place[2].xyz;c.object_x=mirai_probe_place[3].xyz;c.object_y=mirai_probe_place[4].xyz;c.object_z=mirai_probe_place[5].xyz;\n")
    strings.write_string(&text,"c.object_center=mirai_probe_place[6].xyz;c.object_radius=mirai_probe_place[6].w;c.object_low=mirai_probe_place[7].xyz;c.object_high=mirai_probe_place[8].xyz;\n")
    strings.write_string(&text,"for (uint i=0u;i<4u;i++) {c.particle_data[i]=mirai_probe_particle[i];}c.particle_given=asuint(mirai_probe_particle[4].x);c.particle_random=mirai_probe_particle[4].y;c.particle_radius=mirai_probe_particle[4].z;c.particle_life=mirai_probe_particle[4].w;c.particle_color=mirai_probe_particle[5];c.particle_frame=mirai_probe_particle[6].x;\nreturn c;}\n")
    strings.write_string(&text,"Mirai_Vertex_Context mirai_probe_vertex_context() {Mirai_Vertex_Context c=(Mirai_Vertex_Context)0;\n")
    strings.write_string(&text,"c.position=mirai_probe_inputs[9].xyz;c.normal=mirai_probe_inputs[10].xyz;c.tangent=mirai_probe_inputs[11];c.uv0=mirai_probe_inputs[12].xy;c.uv1=mirai_probe_inputs[12].zw;c.vertex_color=mirai_probe_inputs[13];\n")
    strings.write_string(&text,"c.world_position=mirai_probe_vertex_place[0].xyz;c.origin=asint(mirai_probe_vertex_place[1].xyz);c.object_position=mirai_probe_vertex_place[2].xyz;c.object_x=mirai_probe_vertex_place[3].xyz;c.object_y=mirai_probe_vertex_place[4].xyz;c.object_z=mirai_probe_vertex_place[5].xyz;\n")
    strings.write_string(&text,"c.object_low=mirai_probe_vertex_place[6].xyz;c.object_high=mirai_probe_vertex_place[7].xyz;c.time=mirai_probe_vertex_time[0].x;c.previous_time=mirai_probe_vertex_time[0].y;\nreturn c;}\n")
    strings.write_string(&text,"float4 mirai_probe_level(float2 uv,float level) {return mirai_probe_texture.SampleLevel(mirai_probe_sampler,uv,level);}\n")
    strings.write_string(&text,"float4 mirai_probe_grad(float2 uv,float2 dx,float2 dy) {return mirai_probe_texture.SampleGrad(mirai_probe_sampler,uv,dx,dy);}\n")
    strings.write_string(&text,"Mirai_Surface mirai_surface_default(Mirai_Surface_Context ctx) {Mirai_Surface s=(Mirai_Surface)0;s.normal=ctx.normal;return s;}\n")
    strings.write_string(&text,"Mirai_Surface mirai_surface_standard(Mirai_Surface_Context ctx) {Mirai_Surface s=mirai_surface_default(ctx);s.base_color=mirai_probe_level(ctx.uv0,ctx.lod).rgb;return s;}\n")
    strings.write_string(&text,"float4 mirai_sample_texture(Mirai_Surface_Context ctx,uint index,float2 uv,float lod) {return mirai_probe_texture.SampleBias(mirai_probe_sampler,uv,lod);}\n")
    strings.write_string(&text,"float4 mirai_sample_texture(Mirai_Surface_Context ctx,uint index,Mirai_Dual2 uv) {return mirai_probe_grad(uv.value,uv.dx,uv.dy);}\n")
    strings.write_string(&text,"float4 mirai_sample_texture(Mirai_PostProcess_Context ctx,uint index,float2 uv,float lod) {return mirai_probe_level(uv,lod);}\n")
    strings.write_string(&text,"float4 mirai_sample_texture_level(uint index,float2 uv,float level) {return mirai_probe_level(uv,level);}\n")
    strings.write_string(&text,"float4 mirai_sample_texture_grad(uint index,float2 uv,float2 dx,float2 dy) {return mirai_probe_grad(uv,dx,dy);}\n")
    strings.write_string(&text,"float4 mirai_sample_texture_projected(Mirai_Surface_Context ctx,uint index,float3 u,float3 v,float metres) {return mirai_probe_grad(float2(dot(ctx.world_position,u),dot(ctx.world_position,v))/metres,float2(dot(ctx.position_dx,u),dot(ctx.position_dx,v)),float2(dot(ctx.position_dy,u),dot(ctx.position_dy,v)));}\n")
    strings.write_string(&text,"Mirai_Dual2 mirai_uv0(Mirai_Surface_Context ctx) {return mirai_dual(ctx.uv0,ctx.position_dx.xy,ctx.position_dy.xy);}\n")
    strings.write_string(&text,"Mirai_Dual2 mirai_uv1(Mirai_Surface_Context ctx) {return mirai_dual(ctx.uv1,ctx.position_dx.yz,ctx.position_dy.yz);}\n")
    strings.write_string(&text,"Mirai_Dual3 mirai_vertex_normal(Mirai_Surface_Context ctx) {return mirai_dual(ctx.vertex_normal,ctx.position_dx,ctx.position_dy);}\n")
    strings.write_string(&text,"float2 mirai_texture_size(uint index) {return float2(1.0);}\n")
    strings.write_string(&text,"float4 mirai_load_texture(uint index,int2 texel) {return mirai_probe_texture.Load(int3(texel,0));}\n")
    strings.write_string(&text,"float4 mirai_scene_color(Mirai_PostProcess_Context ctx,float2 uv) {return ctx.color;}\n")
    strings.write_string(&text,"float mirai_scene_depth(Mirai_PostProcess_Context ctx,float2 uv) {return ctx.depth;}\n")
    strings.write_string(&text,"float3 mirai_scene_normal(Mirai_PostProcess_Context ctx,float2 uv) {return ctx.normal;}\n")
    strings.write_string(&text,"Mirai_Outline mirai_outline(Mirai_PostProcess_Context ctx,float2 uv) {return (Mirai_Outline)0;}\n")
    fmt.sbprintf(&text,"#include \"%s\"\n",included)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] ConstantBuffer<%s::Parameters> mirai_probe_parameters;\n",PROBE_BINDING+4,name)
    fmt.sbprintf(&text,"[shader(\"fragment\")] float4 probe_main() : SV_Target {{mirai_probe_surfaces[0]=%s::evaluate(mirai_probe_surface_context(),mirai_probe_parameters);",name)
    if vertex {fmt.sbprintf(&text,"mirai_probe_vertices[0]=%s::vertex(mirai_probe_vertex_context(),mirai_probe_parameters);",name)}
    strings.write_string(&text,"return float4(0.0);}\n")
    if !write_file(wrapper,text.buf[:]) {return}
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,slangc,wrapper)
    reflection_include_dirs(&command,root,copied,source_folder,plugins)
    append(&command,"-entry","probe_main","-o",compiled,"-warnings-disable","40100,41035")
    append(&command,..SPIRV_FLAGS)
    append(&command,..PROBE_OPTIMIZATION)
    append(&command,SLANG_DIAGNOSTICS_FLAG)
    if said,ran:=slang_run(runner,command[:],context.temp_allocator,memory);!ran {
        refused=len(slang_diagnostics(said,context.temp_allocator))>0
        return
    }
    spirv,read_error:=os.read_entire_file(compiled,context.temp_allocator)
    if read_error!=nil {return}
    // The frame of its function vertex is the same: a read of it counts for both.
    return spirv_takes_derivatives(spirv),spirv_reads(spirv,PROBE_READS,PROBE_FRAME),
        spirv_reads(spirv,PROBE_READS+PROBE_READ_CLASSES,PROBE_FRAME if vertex else -1),true,false
}

// Whether a Sky program reads the sun of its context (sun_direction and sun):
// its evaluation compiled alone and optimized, with the sun from a buffer of
// its own, at PROBE_READS, which what is left still reads where the program
// does. A program that does not is drawn once and not again as the sun moves.
// ok: the compiler ran.
@(private)
sky_probe :: proc(
    runner:^Runner,slangc,root,copied,source_folder,name,temporary:string,included:string,
    plugins:[]string=nil,memory:=Memory{},
) -> (sun,ok:bool) {
    wrapper:=path_join(temporary,fmt.tprintf("%s.sky.slang",name),allocator=context.temp_allocator)
    compiled:=path_join(temporary,fmt.tprintf("%s.sky.spv",name),allocator=context.temp_allocator)
    text:=strings.builder_make(context.temp_allocator)
    strings.write_string(&text,"#define MIRAI_MATERIAL_REFLECTION 1\n"+PROGRAM_LIBRARY)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] RWStructuredBuffer<float4> mirai_probe_colors;\n",PROBE_BINDING)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] StructuredBuffer<float4> mirai_probe_inputs;\n",PROBE_BINDING+1)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] StructuredBuffer<float4> mirai_probe_sun;\n",PROBE_READS)
    fmt.sbprintf(&text,"#include \"%s\"\n",included)
    fmt.sbprintf(&text,"[[vk::binding(%d,0)]] ConstantBuffer<%s::Parameters> mirai_probe_parameters;\n",PROBE_BINDING+2,name)
    strings.write_string(&text,"[shader(\"fragment\")] float4 probe_main() : SV_Target {Mirai_Sky_Context c;c.direction=mirai_probe_inputs[0].xyz;c.texel=mirai_probe_inputs[0].w;c.sun_direction=mirai_probe_sun[0].xyz;c.sun=mirai_probe_sun[0].w;\n")
    fmt.sbprintf(&text,"mirai_probe_colors[0]=float4(%s::evaluate(c,mirai_probe_parameters),0.0);return float4(0.0);}}\n",name)
    if !write_file(wrapper,text.buf[:]) {return}
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,slangc,wrapper)
    reflection_include_dirs(&command,root,copied,source_folder,plugins)
    append(&command,"-entry","probe_main","-o",compiled,"-warnings-disable","40100,41035")
    append(&command,..SPIRV_FLAGS)
    append(&command,..PROBE_OPTIMIZATION)
    if _,ran:=slang_run(runner,command[:],context.temp_allocator,memory);!ran {return}
    spirv,read_error:=os.read_entire_file(compiled,context.temp_allocator)
    if read_error!=nil {return}
    // The buffer of the sun is that of the first class of spirv_reads.
    return abi.Program_Read(0) in spirv_reads(spirv,PROBE_READS),true
}

// The classes whose buffer, at `first` plus the class, the code of a module
// reads, and of the constants of the frame at `frame` (-1: none): time is
// Time, origin is Place and any other field View, those of the extensions
// too. Anything it does not follow counts as a read of every class.
@(private)
spirv_reads :: proc(spirv:[]u8,first:int,frame:=-1) -> (reads:abi.Program_Reads) {
    every:=~abi.Program_Reads{}
    if len(spirv)<20 || len(spirv)%4!=0 {return every}
    word :: proc(spirv:[]u8,at:int) -> u32 {value,_:=endian.get_u32(spirv[at*4:],.Little);return value}
    count:=len(spirv)/4
    // The names and the decorations come before the types and the variables,
    // and those before the code that reads them.
    variables:=make(map[u32]abi.Program_Read,context.temp_allocator)
    named:=make(map[[2]u32]abi.Program_Read,context.temp_allocator) // of the members time and origin of a struct
    described:=make(map[u32]bool,context.temp_allocator) // the structs whose members have names
    pointees:=make(map[u32]u32,context.temp_allocator)
    constants:=make(map[u32]u32,context.temp_allocator)
    framed:=make(map[u32]bool,context.temp_allocator) // the variable of the frame, decorated
    fields:=u32(0) // the struct of the frame
    every_field:=abi.Program_Reads{.Time,.View,.Place}
    at:=5
    for at<count {
        instruction:=word(spirv,at)
        op,length:=instruction&0xffff,int(instruction>>16)
        if length==0 || at+length>count {return every}
        switch {
        case op==6 && length>=4: // OpMemberName
            name:=string(spirv[(at+3)*4:(at+length)*4])
            if end:=strings.index_byte(name,0);end>=0 {name=name[:end]}
            described[word(spirv,at+1)]=true
            switch name {
            case "time":   named[{word(spirv,at+1),word(spirv,at+2)}]=.Time
            case "origin": named[{word(spirv,at+1),word(spirv,at+2)}]=.Place
            }
        case op==71 && length>=4 && word(spirv,at+2)==33: // OpDecorate Binding
            binding:=int(word(spirv,at+3))
            if binding-first>=0 && binding-first<PROBE_READ_CLASSES {variables[word(spirv,at+1)]=abi.Program_Read(binding-first)}
            if frame>=0 && binding==frame {framed[word(spirv,at+1)]=true}
        case op==32 && length==4: pointees[word(spirv,at+1)]=word(spirv,at+3) // OpTypePointer
        case op==43 && length==4: constants[word(spirv,at+2)]=word(spirv,at+3) // OpConstant of 32 bits
        case op==59 && length>=4 && framed[word(spirv,at+2)]: fields=pointees[word(spirv,at+1)] // OpVariable
        case (op==65 || op==66) && length>=4: // OpAccessChain, OpInBoundsAccessChain
            base:=word(spirv,at+3)
            if class,read:=variables[base];read {reads+={class}}
            if !framed[base] {break}
            member,constant:=u32(0),false
            if length>=5 {member,constant=constants[word(spirv,at+4)]}
            class,known:=named[{fields,member}]
            switch {
            case !constant || !described[fields]: reads+=every_field
            case known:     reads+={class}
            case:           reads+={.View}
            }
        case op==61 && length>=4: // OpLoad
            if class,read:=variables[word(spirv,at+3)];read {reads+={class}}
            if framed[word(spirv,at+3)] {reads+=every_field}
        }
        at+=length
    }
    return
}

// Whether a module has an instruction that reads derivatives across a quad:
// a sample or a level query by implicit level, or a derivative. Anything it
// does not follow counts as one.
@(private)
spirv_takes_derivatives :: proc(spirv:[]u8) -> bool {
    if len(spirv)<20 || len(spirv)%4!=0 {return true}
    count:=len(spirv)/4
    at:=5
    for at<count {
        instruction,_:=endian.get_u32(spirv[at*4:],.Little)
        op,length:=instruction&0xffff,int(instruction>>16)
        if length==0 || at+length>count {return true}
        switch op {
        case 87,89,91,93, // OpImageSample(Dref|Proj|ProjDref)ImplicitLod
             105,          // OpImageQueryLod
             207..=215,    // OpDPdx to OpFwidthCoarse
             305,307,309,311: // OpImageSparseSample(Dref|Proj|ProjDref)ImplicitLod
            return true
        }
        at+=length
    }
    return false
}

// Whether every store of an optimized probe into the buffer at
// PROBE_BINDING+2 stores the constant of those bits. Anything it does not
// follow counts as another value.
@(private)
probe_stores_constant :: proc(spirv:[]u8,bits:u32) -> bool {
    if len(spirv)<20 || len(spirv)%4!=0 {return false}
    word :: proc(spirv:[]u8,at:int) -> u32 {value,_:=endian.get_u32(spirv[at*4:],.Little);return value}
    count:=len(spirv)/4
    output:u32
    constants:=make(map[u32]u32,context.temp_allocator)
    chains:=make(map[u32]bool,context.temp_allocator)
    stored:=make([dynamic]u32,context.temp_allocator)
    // The variable is decorated before the code that names it: two walks.
    for walk in 0..<2 {
        at:=5
        for at<count {
            instruction:=word(spirv,at)
            op,length:=instruction&0xffff,int(instruction>>16)
            if length==0 || at+length>count {return false}
            switch {
            case walk==0 && op==71 && length>=4 && word(spirv,at+2)==33 && word(spirv,at+3)==PROBE_BINDING+2: output=word(spirv,at+1) // OpDecorate Binding
            case walk==0 && op==43 && length==4: constants[word(spirv,at+2)]=word(spirv,at+3) // OpConstant
            case walk==1 && (op==65 || op==66) && length>=4 && word(spirv,at+3)==output: chains[word(spirv,at+2)]=true // OpAccessChain, OpInBoundsAccessChain
            case walk==1 && op==62 && length>=3 && chains[word(spirv,at+1)]: append(&stored,word(spirv,at+2)) // OpStore
            }
            at+=length
        }
    }
    if output==0 || len(stored)==0 {return false}
    for value in stored {
        constant,known:=constants[value]
        if !known || constant!=bits {return false}
    }
    return true
}

// The dispatchers of the PostProcess and UI programs, as programs are added
// to them: per domain the includes of the sources, their typed loaders and
// the cases.
@(private)
Dispatchers :: struct {declarations,loaders,cases:[Program_Domain]strings.Builder}

@(private)
dispatchers_make :: proc() -> (d:Dispatchers) {
    for domain in Program_Domain {
        d.declarations[domain]=strings.builder_make(context.temp_allocator)
        d.loaders[domain]=strings.builder_make(context.temp_allocator)
        d.cases[domain]=strings.builder_make(context.temp_allocator)
    }
    return
}

// A program of that id, copied at include/programs/<relative>; one of Vfx
// or of Surface has an include of its own (vfx_program_include,
// surface_program_include).
@(private)
dispatchers_add :: proc(d:^Dispatchers,domain:Program_Domain,id:int,name,relative:string,parameters:Layout) {
    #partial switch domain {
    case .Postprocess,.Ui:
        program_loader(&d.loaders[domain],name,parameters)
        fmt.sbprintf(&d.declarations[domain],"#include \"programs/%s\"\n",relative)
        fmt.sbprintf(&d.cases[domain],"    case %d: return %s::evaluate(ctx,mirai_load_%s(packed));\n",id,name,name)
    }
}

// Writes into the folder include the dispatcher of each domain and the
// include of no Vfx program (the stages that run none, and the emitters
// without one); the name of the one that could not be written.
@(private)
dispatchers_write :: proc(d:^Dispatchers,include:string) -> (failed:string) {
    vfx:=strings.builder_make(context.temp_allocator)
    strings.write_string(&vfx,VFX_HEADER)
    strings.write_string(&vfx,"#ifdef PARTICLES_WRITABLE\nbool mirai_vfx_initialize(uint id,float4 packed[16],uint attributes,Mirai_Vfx_Context ctx,inout Mirai_Vfx_Particle value) {return false;}\n")
    strings.write_string(&vfx,"void mirai_vfx_rebase(uint at,float3 origin_shift) {}\n")
    strings.write_string(&vfx,"bool mirai_vfx_update(uint id,float4 packed[16],uint attributes,Mirai_Vfx_Context ctx,inout Mirai_Vfx_Particle value) {return false;}\n")
    strings.write_string(&vfx,"uint mirai_vfx_births(uint id,float4 packed[16],Mirai_Vfx_Context ctx) {return 0u;}\n")
    strings.write_string(&vfx,"void mirai_vfx_prepare(uint id,float4 packed[16],Mirai_Vfx_Context ctx) {}\n")
    strings.write_string(&vfx,"bool mirai_vfx_particle_stage(uint id,uint stage,float4 packed[16],uint attributes,Mirai_Vfx_Context ctx,inout Mirai_Vfx_Particle value) {return false;}\n")
    strings.write_string(&vfx,"bool mirai_vfx_cell_stage(uint id,uint stage,float4 packed[16],Mirai_Vfx_Cell cell) {return false;}\n#endif\n")
    strings.write_string(&vfx,"bool mirai_vfx_render(uint id,float4 packed[16],uint attributes,Mirai_Vfx_Context ctx,Mirai_Vfx_Particle value,inout Mirai_Vfx_Visual visual) {return false;}\n#endif\n")
    if !write_file(path_join(include,VFX_INCLUDE,allocator=context.temp_allocator),vfx.buf[:]) {return VFX_INCLUDE}
    // The stages of the materials without a program, and those of no program.
    if !write_file(path_join(include,SURFACE_INCLUDE,allocator=context.temp_allocator),transmute([]u8)string("// Generated by mirai shaders. DO NOT EDIT. The stages of the materials without a program.\n#ifndef MIRAI_SURFACE_PROGRAMS\n#define MIRAI_SURFACE_PROGRAMS\n#include \"mirai_material.slang\"\nstatic const bool mirai_program_derivatives = false;\nbool mirai_evaluate_program(uint id,float4 packed[16],Mirai_Surface_Context ctx,inout Mirai_Surface value) {return false;}\n"+NO_VERTEX_PROGRAM+"#endif\n")) {return SURFACE_INCLUDE}
    Dispatcher :: struct {file,guard,signature,otherwise:string}
    dispatchers:=#partial [Program_Domain]Dispatcher{
        .Postprocess={POSTPROCESS_INCLUDE,"MIRAI_POSTPROCESS_PROGRAMS","float4 mirai_evaluate_postprocess(uint id,float4 packed[16],Mirai_PostProcess_Context ctx)","return ctx.color;"},
        .Ui={UI_INCLUDE,"MIRAI_UI_PROGRAMS","float4 mirai_evaluate_ui(uint id,float4 packed[16],Mirai_Ui_Context ctx)","return ctx.color;"},
    }
    for dispatcher,domain in dispatchers {
        if domain==.Vfx || domain==.Surface {continue}
        text:=strings.builder_make(context.temp_allocator)
        fmt.sbprintf(&text,"// Generated by mirai shaders. DO NOT EDIT.\n#ifndef %s\n#define %s\n",dispatcher.guard,dispatcher.guard)
        strings.write_string(&text,PROGRAM_LIBRARY)
        strings.write_string(&text,strings.to_string(d.declarations[domain]))
        strings.write_string(&text,strings.to_string(d.loaders[domain]))
        fmt.sbprintf(&text,"%s {{switch(id) {{\n%sdefault:%s}}}}\n#endif\n",dispatcher.signature,strings.to_string(d.cases[domain]),dispatcher.otherwise)
        if !write_file(path_join(include,dispatcher.file,allocator=context.temp_allocator),text.buf[:]) {return dispatcher.file}
    }
    return ""
}

// A source that declares a program, as the catalog reads it.
@(private)
Program_Entry :: struct {
    path,text,domain,name:string,
    vfx:             bool,
    said:            Program_Directives,
    metadata:        map[string]json.Object,
    metadata_problem:string, // why its metadata leaves it out
    problem:         string, // why its resources or stages leave it out
    resources:       []abi.Program_Resource,
    stages:          []abi.Program_Stage,
    prelude:         string, // the indices of its resources, before it
    relative:        string, // below include/programs
    folder:          string,
    fingerprint:     string, // of its layouts in the cache
    caches:          [4]string, // its files in the cache: the layouts of Parameters and Attributes, why it does not compile, and what its probes found
    coverage:        bool, // of a Surface program, it sets alpha (alpha_probe)
    derivatives:     bool, // of a Surface program, it takes derivatives across a quad (surface_probe)
    reads,vertex_reads:abi.Program_Reads, // of a Surface program and its function vertex (surface_probe)
    sun:             bool, // of a Sky program, it reads the sun (sky_probe)
    probed:          bool, // what its probes find is known
    layouts:         [2]Layout,
    cached:          bool, // the cache has its layouts: it is not reflected
    error:           string, // what its reflection said
    arena:           virtual.Arena, // of what its reflection made
}

@(private)
Program_Reflection :: struct {
    entries:[]Program_Entry,
    runner:^Runner,
    slangc,root,copied,temporary:string,
    plugins:[]string,
    memory:Memory, // of each of its compilations
}

// Reflects the layouts of the entries the cache lacks, each in a compilation
// of its own, on up to `workers` threads, and keeps them in the cache.
@(private)
programs_reflect :: proc(r:^Program_Reflection,workers:int) {
    pending:=0
    for e in r.entries {if e.metadata_problem=="" && e.problem=="" && !(e.cached && e.probed) {pending+=1}}
    if pending==0 {return}
    work :: proc(r:^Program_Reflection,first,last,worker:int) {
        for at in first..<last {
            e:=&r.entries[at]
            if e.metadata_problem!="" || e.problem!="" || (e.cached && e.probed) {continue}
            runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
            if virtual.arena_init_growing(&e.arena)!=nil {e.error="out of memory for its reflection";continue}
            allocator:=virtual.arena_allocator(&e.arena)
            // A folder of its own: two sources may declare one name.
            temporary:=path_join(r.temporary,fmt.tprintf("%d",at),allocator=context.temp_allocator)
            os.make_directory_all(temporary)
            copied_source:=path_join(r.copied,e.relative,allocator=context.temp_allocator)
            if !e.probed && e.error=="" && e.domain=="sky" {
                // Without its probe a Sky program counts as reading the sun.
                sun,ran:=sky_probe(r.runner,r.slangc,r.root,r.copied,e.folder,e.said.name,temporary,
                    copied_source,r.plugins,r.memory)
                e.sun=!ran || sun
                if ran {
                    e.probed=true
                    write_file_atomic(e.caches[3],transmute([]u8)fmt.tprintf("%d",int(sun)))
                }
            } else if !e.probed && e.error=="" {
                coverage,ran,alpha_refused:=alpha_probe(r.runner,r.slangc,r.root,r.copied,e.folder,
                    e.said.name,temporary,copied_source,r.plugins,r.memory)
                derivatives,reads,vertex_reads,derived,refused:=surface_probe(r.runner,r.slangc,r.root,
                    r.copied,e.folder,e.said.name,temporary,copied_source,e.said.vertex!=nil,
                    r.plugins,r.memory)
                if ran {e.coverage=coverage}
                // Without its probe a program counts as taking derivatives and reading everything.
                e.derivatives,e.reads,e.vertex_reads=true,~abi.Program_Reads{},~abi.Program_Reads{}
                if derived {e.derivatives,e.reads,e.vertex_reads=derivatives,reads,vertex_reads}
                // A refused probe is kept too: the same sources refuse it again.
                if (ran || alpha_refused) && (derived || refused) {
                    e.probed=true
                    said:=fmt.tprintf("%d %d %x %x",int(coverage),int(e.derivatives),transmute(u8)e.reads,transmute(u8)e.vertex_reads)
                    write_file_atomic(e.caches[3],transmute([]u8)said)
                }
            }
            if e.cached {continue}
            layouts,problem,compile_error:=layout_reflect(r.runner,r.slangc,r.root,r.copied,
                e.folder,e.said.name,temporary,copied_source,allocator,attributes=e.vfx,vfx=e.vfx,
                prelude=e.prelude,plugins=r.plugins,memory=r.memory)
            if problem!="" {
                e.error=problem
                // The same sources do not compile the next time either.
                if compile_error {write_file_atomic(e.caches[2],transmute([]u8)problem)}
                continue
            }
            e.layouts=layouts
            layout_write(e.caches[0],e.fingerprint,layouts[0])
            if e.vfx {layout_write(e.caches[1],e.fingerprint,layouts[1])}
        }
    }
    // Each reflection waits on its compilation: up to `workers` at once.
    js:jobs.Job_System
    if !jobs.system_init(&js,{threads=clamp(workers,1,pending)-1}) {
        work(r,0,len(r.entries),jobs.OWNER)
        return
    }
    jobs.parallel_for(&js,jobs.OWNER,len(r.entries),1,work,r)
    jobs.system_destroy(&js)
}

// What Slang names a compiled module after its source.
@(private)
MODULE_SUFFIX :: ".slang-module"

// The name a source declares with `module <name>;` before anything else but
// comments, or false: a source that is included.
@(private)
module_declared :: proc(text:string) -> (name:string,ok:bool) {
    rest:=text
    for len(rest)>0 {
        rest=strings.trim_left_space(rest)
        switch {
        case strings.has_prefix(rest,"//"):
            end:=strings.index_byte(rest,'\n')
            rest=rest[end+1:] if end>=0 else ""
            continue
        case strings.has_prefix(rest,"/*"):
            end:=strings.index(rest,"*/")
            rest=rest[end+2:] if end>=0 else ""
            continue
        case !strings.has_prefix(rest,"module") || len(rest)<7 || !is_space(rest[6]):
            return
        }
        rest=skip_spaces(rest[6:])
        end:=0
        for end<len(rest) && is_word(rest[end]) {end+=1}
        if end==0 || !strings.has_prefix(skip_spaces(rest[end:]),";") {return}
        return rest[:end],true
    }
    return
}

// Compiles each module of the engine's include folders (a source that
// declares `module`) into `include`, which every compilation of the
// generation searches: one that imports it loads what was checked once here
// instead of checking its source again. The modules read the includes the
// generation writes there (the schema and the shared constants). A module
// compiled before from the same sources, tools and checkout comes from
// `cache` (the reflection cache), named by that digest; the others compile
// at once: one imports another whole or, until it is written, from its
// source. Its checkout is of the digest: a compiled module names the sources
// of the checkout that compiled it in what Slang says of it. An error is in
// `allocator`.
@(private)
modules_compile :: proc(
    runner:^Runner,slangc,version,root,include,cache:string,files:^Sources,workers:int,memory:Memory,allocator:=context.allocator,
) -> (error:string) {
    Module :: struct {source,output,cached:string,said:string,failed:bool}
    Modules :: struct {list:[]Module,runner:^Runner,command:[]string,memory:Memory}
    found:=make([dynamic]Module,context.temp_allocator)
    command:=make([dynamic]string,context.temp_allocator)
    flags:=SLANG_FLAGS
    append(&command,slangc,"")
    append(&command,..flags[2:])
    append(&command,SLANG_DIAGNOSTICS_FLAG,"-I",include)
    folders:=make([dynamic]string,context.temp_allocator)
    append(&folders,include)
    for folder in ENGINE_INCLUDES {
        directory:=path_join(root,folder,allocator=context.temp_allocator)
        append(&command,"-I",directory)
        append(&folders,directory)
    }
    configuration:=transmute([]u8)strings.concatenate({GENERATOR_CONTRACT,version,strings.join(flags[2:]," ",context.temp_allocator),root},context.temp_allocator)
    bases:=[]Base{{"generated/include",include},{"engine",root}}
    for directory in folders[1:] {
        for path in sources_in(files,directory,".slang",context.temp_allocator) {
            if _,declared:=module_declared(string(sources_file(files,path).data));!declared {continue}
            name,_:=strings.replace(path_name(path),".slang",MODULE_SUFFIX,1,context.temp_allocator)
            output:=path_join(include,name,allocator=context.temp_allocator)
            digest:=fingerprint(path,folders[:],bases,configuration,context.temp_allocator,files)
            cached:=path_join(cache,strings.concatenate({digest,MODULE_SUFFIX},context.temp_allocator),allocator=context.temp_allocator)
            if data,read_error:=os.read_entire_file(cached,context.temp_allocator);read_error==nil && write_file_atomic(output,data) {
                cache_touch(cached)
                continue
            }
            append(&found,Module{source=path,output=output,cached=cached})
        }
    }
    if len(found)==0 {return}
    work :: proc(m:^Modules,first,last,worker:int) {
        for &module in m.list[first:last] {
            runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
            command:=make([dynamic]string,context.temp_allocator)
            append(&command,..m.command)
            command[1]=module.source
            append(&command,"-o",module.output)
            said,ran:=slang_run(m.runner,command[:],context.temp_allocator,m.memory)
            data,read_error:=os.read_entire_file(module.output,context.temp_allocator)
            module.failed=!ran || read_error!=nil
            if module.failed {module.said=diagnostics_text(slang_diagnostics(said,context.temp_allocator),runtime.heap_allocator());continue}
            write_file_atomic(module.cached,data)
        }
    }
    memory:=memory
    memory.peaks=nil
    m:=Modules{found[:],runner,command[:],memory}
    js:jobs.Job_System
    if jobs.system_init(&js,{threads=clamp(workers,1,len(found))-1}) {
        jobs.parallel_for(&js,jobs.OWNER,len(found),1,work,&m)
        jobs.system_destroy(&js)
    } else {
        work(&m,0,len(found),jobs.OWNER)
    }
    broken:=make([dynamic]string,context.temp_allocator)
    for module in found {
        if !module.failed {continue}
        append(&broken,fmt.tprintf("%s:\n%s",module.source,module.said))
        delete(module.said,runtime.heap_allocator())
    }
    if len(broken)>0 {return fmt.aprintf("the modules of the engine must compile, and these do not:\n%s",strings.join(broken[:],"\n",context.temp_allocator),allocator=allocator)}
    return
}

// Builds the catalog of the built-in programs and those of a project into
@(private)
active_include_dirs :: proc(
    files:^Sources,root,project,include:string,sources:[]Source,allocator:runtime.Allocator,
) -> []string {
    dirs:=make([dynamic]string,allocator)
    append(&dirs,include)
    for folder in ENGINE_INCLUDES {append(&dirs,path_join(root,folder,allocator=allocator))}
    if project!="" {append(&dirs,path_join(project,"shaders",allocator=allocator))}
    for source in sources {
        folder:=path_clean(source.folder,allocator)
        if sources_listing(files,folder,true).hash!="" {append(&dirs,folder)}
    }
    return dirs[:]
}

// `output`: catalog.json, the includes of the dispatchers, of the schema and
// of the shared constants, and a copy of every program source under
// include/programs, so the generation compiles without the project. The reflection of a program is kept in the folder
// `cache`, named by the digest of what the program is compiled from, and
// reused wherever that digest comes up again; what the cache lacks is
// reflected by up to `workers` compilations at once, each with memory. files: what the
// generation has read already; nil reads everything here. A program of a
// project or of a plugin that fails is left out and named in the catalog; one
// of the engine that fails is an error. All results are in `allocator`.
programs_generate :: proc(
    runner:^Runner,root,project,output,slangc,version,cache:string,sources:[]Source={},
    allocator:=context.allocator,files:^Sources=nil,workers:=1,memory:=Memory{},
    uses:[]Program_Uses_Of=nil,every:=abi.Program_Uses{},
) -> (catalog:Catalog,error:string) {
    local:Sources
    files:=files
    if files==nil {
        sources_init(&local,context.temp_allocator)
        files=&local
    }
    include:=path_join(output,"include",allocator=context.temp_allocator)
    copied:=path_join(include,"programs",allocator=context.temp_allocator)
    materials:=path_join(root,"shaders/materials",allocator=context.temp_allocator)
    shared:=path_join(root,"shaders/include",allocator=context.temp_allocator)
    project_shaders:=path_join(project,"shaders",allocator=context.temp_allocator) if project!="" else ""
    // Where programs come from besides the engine: the project first, then each plugin.
    Folder :: struct {label,folder,base_label,base:string}
    folders:=make([dynamic]Folder,context.temp_allocator)
    // A folder that does not exist is listed too: the generation is another one once it does.
    exists :: proc(files:^Sources,folder:string) -> bool {return sources_listing(files,folder,true).hash!=""}
    if project_shaders!="" && exists(files,project_shaders) {append(&folders,Folder{"project",project_shaders,"project",project})}
    for source in sources {
        if !identifier_valid(source.name) {return {},fmt.aprintf("%s is not a plugin name for its shaders",source.name,allocator=allocator)}
        folder:=path_clean(source.folder,context.temp_allocator)
        if !exists(files,folder) {continue}
        label:=strings.concatenate({"plugins/",source.name},context.temp_allocator)
        append(&folders,Folder{label,folder,label,folder})
    }
    os.make_directory_all(include)
    if !schema_write(include) {return {},fmt.aprintf("could not write %s and %s",SCHEMA_INCLUDE,CONSTANTS_INCLUDE,allocator=allocator)}
    if failed:=modules_compile(runner,slangc,version,root,include,cache,files,workers,memory,allocator);failed!="" {return {},failed}
    owned,owned_problem:=owned_constants_write(files,include,project,sources,allocator)
    if owned_problem!="" {return {},owned_problem}
    if os.exists(copied) {os.remove_all(copied)}
    if failed:=copy_sources(files,materials,path_join(copied,"builtin",allocator=context.temp_allocator));failed!="" {return {},fmt.aprintf("could not copy the programs of the engine: %s",failed,allocator=allocator)}
    inputs:=make([dynamic]string,context.temp_allocator)
    append(&inputs,..sources_in(files,materials,".slang",context.temp_allocator))
    hash:Sha256
    sha_begin(&hash)
    sha_text(&hash,version)
    // Every shared source contributes to the identity of the catalog.
    for path in sources_in(files,shared,".slang",context.temp_allocator) {sha_bytes(&hash,sources_file(files,path).data)}
    for entry in folders {
        if failed:=copy_sources(files,entry.folder,path_join(copied,entry.label,allocator=context.temp_allocator));failed!="" {return {},fmt.aprintf("could not copy the programs of %s: %s",entry.folder,failed,allocator=allocator)}
        for path in sources_below(files,entry.folder) {
            if strings.has_suffix(path,".slang") {append(&inputs,path)}
            relative,_:=path_relative(path,entry.folder)
            sha_text(&hash,entry.label)
            sha_text(&hash,relative)
            sha_bytes(&hash,sources_file(files,path).data)
        }
    }
    // What the extensions add to the frame, which a program reads in its probes as in its stages.
    extensions,extensions_error:=extensions_generate(runner,root,project,output,slangc,sources,files,allocator,cache,version)
    if extensions_error!="" {return {},extensions_error}
    temporary,temporary_error:=os.make_directory_temp("","mirai-material-reflection-*",context.temp_allocator)
    if temporary_error!=nil {return {},strings.clone("could not create the temporary reflection folder",allocator)}
    temporary=path_clean(temporary,context.temp_allocator)
    defer os.remove_all(temporary)

    configuration:=transmute([]u8)strings.concatenate({GENERATOR_CONTRACT,version,strings.join(PROBE_OPTIMIZATION," ",context.temp_allocator),shared_constants(),owned},context.temp_allocator)
    bases:=make([dynamic]Base,context.temp_allocator)
    for entry in folders {append(&bases,Base{entry.base_label,entry.base})}
    append(&bases,Base{"engine",root})
    plugin_folders:=make([dynamic]string,context.temp_allocator)
    for entry in folders {
        if entry.label!="project" {append(&plugin_folders,entry.folder)}
    }
    programs:=make([dynamic]abi.Program,allocator)
    dispatchers:=dispatchers_make()
    vfx_names:=make([dynamic]Vfx_Program_Uses,allocator)
    surface_names:=make([dynamic]string,allocator)
    vertex_names:=make([dynamic]string,allocator)
    sky_names:=make([dynamic]string,allocator)
    surface_uses:=make([dynamic]abi.Program_Uses,allocator)
    refused:=make([dynamic]string,allocator)
    refused_names:=make([dynamic]string,allocator)
    // What each program declares, then the layouts the cache lacks, reflected at once, then the
    // catalog in the order of the sources.
    entries:=make([dynamic]Program_Entry,context.temp_allocator)
    for path in inputs {
        source:=sources_file(files,path)
        if !source.found {return {},fmt.aprintf("could not read %s",path,allocator=allocator)}
        text:=string(source.data)
        said:=program_directives(text)
        name:=said.name
        // Shared modules and includes have no entry contract of their own.
        if name=="" {continue}
        e:=Program_Entry{path=path,text=text,domain=said.domain,name=name,
            vfx=said.domain=="vfx",said=said}
        e.metadata=make(map[string]json.Object,context.temp_allocator)
        for each in said.metadata {
            field,value:=each[0],each[1]
            parsed,parse_error:=json.parse_string(value,parse_integers=true,allocator=context.temp_allocator)
            object,is_object:=parsed.(json.Object)
            if parse_error!=.None || !is_object {e.metadata_problem=fmt.aprintf("%s.%s: invalid parameter metadata",name,field,allocator=allocator);break}
            e.metadata[field]=object
        }
        append(&entries,e)
        if e.metadata_problem!="" {continue}
        entry:=&entries[len(entries)-1]
        // The indices of the resources of a Vfx program in its namespace, also for its reflection.
        if entry.vfx {
            if entry.resources,entry.problem=program_resources(name,said.resources[:],allocator);entry.problem!="" {continue}
            if entry.stages,entry.problem=program_stages(name,said.stages[:],entry.resources,allocator);entry.problem!="" {continue}
            entry.prelude=vfx_prelude(said.name,entry.resources)
        }
        // Authored sources are compiled from the staged copy.
        if inside,is_builtin:=path_relative(path,materials);is_builtin {
            entry.relative=strings.concatenate({"builtin/",inside},allocator)
        } else {
            for folder in folders {
                if !path_inside(path,folder.folder) {continue}
                inside,_=path_relative(path,folder.folder)
                entry.relative=strings.concatenate({folder.label,"/",inside},allocator)
                break
            }
        }
        entry.folder=path_parent(path)
        include_dirs:=make([dynamic]string,context.temp_allocator)
        for folder in ENGINE_INCLUDES {
            append(&include_dirs,path_join(root,folder,allocator=context.temp_allocator))
        }
        append(&include_dirs,materials)
        for folder in folders {append(&include_dirs,folder.folder)}
        append(&include_dirs,entry.folder)
        dependency:=fingerprint(path,include_dirs[:],bases[:],configuration,context.temp_allocator,
            files)
        // Its sources and what it is written against (PROGRAM_LIBRARY, or the Vfx contract).
        identity:=strings.builder_make(context.temp_allocator)
        strings.write_string(&identity,dependency)
        for library in ([]string{"mirai_vfx.slang"} if entry.vfx else []string{"mirai_material.slang","mirai_dual_ops.slang"}) {
            strings.write_string(&identity,fingerprint(path_join(shared,library,allocator=context.temp_allocator),
                include_dirs[:],bases[:],configuration,context.temp_allocator,files))
        }
        entry.fingerprint=sha_of(identity.buf[:],context.temp_allocator)
        entry.caches[0]=path_join(cache,strings.concatenate({entry.fingerprint,".json"},context.temp_allocator),allocator=context.temp_allocator)
        entry.caches[1]=path_join(cache,strings.concatenate({entry.fingerprint,".attributes.json"},context.temp_allocator),allocator=context.temp_allocator)
        // A layout without a parameter the source declares is not this source's: one cached
        // from a copy being written is reflected again, and a reflection that lacks it fails.
        cached:bool
        entry.layouts[0],cached=layout_read(entry.caches[0],entry.fingerprint,context.temp_allocator)
        entry.cached=cached && layout_missing(entry.layouts[0],entry.metadata)==""
        if entry.cached && entry.vfx {entry.layouts[1],entry.cached=layout_read(entry.caches[1],entry.fingerprint,context.temp_allocator)}
        entry.caches[2]=path_join(cache,strings.concatenate({entry.fingerprint,".refused.txt"},context.temp_allocator),allocator=context.temp_allocator)
        if !entry.cached {
            if said,read_error:=os.read_entire_file(entry.caches[2],allocator);read_error==nil {
                entry.error,entry.cached=string(said),true
                cache_touch(entry.caches[2])
            }
        }
        // Only a Surface or a Sky program is probed, and one that does not compile is not.
        entry.caches[3]=path_join(cache,strings.concatenate({entry.fingerprint,".probes.txt"},context.temp_allocator),allocator=context.temp_allocator)
        entry.derivatives,entry.sun=true,true
        entry.probed=entry.domain!="surface" && entry.domain!="sky" || entry.error!=""
        if !entry.probed && entry.domain=="sky" {
            // "<sun>": 0 or 1.
            if said,read_error:=os.read_entire_file(entry.caches[3],context.temp_allocator);read_error==nil && len(said)==1 && (said[0]=='0' || said[0]=='1') {
                entry.sun,entry.probed=said[0]=='1',true
                cache_touch(entry.caches[3])
            }
        } else if !entry.probed {
            // "<coverage> <derivatives> <reads> <vertex reads>": 0 or 1, then a hex digit of
            // the bits of abi.Program_Reads each.
            bits :: proc(said:[]u8) -> (reads:abi.Program_Reads,ok:bool) {
                value,parsed:=strconv.parse_uint(string(said),16)
                return transmute(abi.Program_Reads)u8(value),parsed && value<1<<uint(PROBE_READ_CLASSES)
            }
            if said,read_error:=os.read_entire_file(entry.caches[3],context.temp_allocator);read_error==nil && len(said)==7 {
                reads,read:=bits(said[4:5])
                vertex_reads,vertex_read:=bits(said[6:7])
                flags:=(said[0]=='0' || said[0]=='1') && said[1]==' ' && (said[2]=='0' || said[2]=='1') && said[3]==' ' && said[5]==' ' && read && vertex_read
                if flags {
                    entry.coverage,entry.derivatives,entry.reads,entry.vertex_reads,entry.probed=said[0]=='1',said[2]=='1',reads,vertex_reads,true
                    cache_touch(entry.caches[3])
                }
            }
        }
    }
    reflection:=Program_Reflection{entries=entries[:],runner=runner,slangc=slangc,root=root,
        copied=copied,temporary=temporary,plugins=plugin_folders[:],memory=memory}
    programs_reflect(&reflection,workers)
    defer for &e in entries {virtual.arena_destroy(&e.arena)}
    broken:=make([dynamic]string,context.temp_allocator)
    programs_loop: for &e in entries {
        left_out:=len(refused)
        defer if path_inside(e.path,materials) {append(&broken,..refused[left_out:])}
        defer for _ in refused[left_out:] {append(&refused_names,strings.clone(e.name,allocator))}
        name,text_bytes:=e.name,transmute([]u8)e.text
        of,_:=program_domain(e.domain)
        taken:=name=="pbr"
        for program in programs {taken||=program.name==name}
        if taken {append(&refused,fmt.aprintf("duplicate/reserved program name %s",name,allocator=allocator));continue}
        if e.metadata_problem!="" {append(&refused,e.metadata_problem);continue}
        metadata:=e.metadata
        sha_bytes(&hash,text_bytes)
        if e.problem!="" {append(&refused,e.problem);continue}
        resources,stages,prelude,relative:=e.resources,e.stages,e.prelude,e.relative
        if e.error!="" {append(&refused,fmt.aprintf("%s: %s",name,e.error,allocator=allocator));continue}
        layout:=e.layouts[0]
        if missing:=layout_missing(layout,metadata);missing!="" {
            append(&refused,fmt.aprintf("%s: the reflection of Parameters has no %s, which the program declares; build the shaders again",name,missing,allocator=allocator))
            continue
        }
        if layout.size>PARAMETER_BYTES || len(layout.fields)>MAX_PARAMETERS {
            append(&refused,fmt.aprintf("%s: Parameters exceeds %d fields/%d bytes",name,MAX_PARAMETERS,PARAMETER_BYTES,allocator=allocator))
            continue
        }
        parameters:=make([]abi.Program_Parameter,len(layout.fields),allocator)
        for field,index in layout.fields {
            parameter,problem:=program_parameter(field,metadata[field.name],allocator)
            if problem!="" {append(&refused,fmt.aprintf("%s.%s: %s",name,field.name,problem,allocator=allocator));continue programs_loop}
            parameters[index]=parameter
        }
        id:=len(programs)+1
        if (of==.Surface || of==.Sky) && id>=abi.POINTS_PROGRAM_CAPACITY {
            domains:=PROGRAM_DOMAINS
            append(&refused,fmt.aprintf("%s: it would be program %d and a %s program has an id below %d; share one program among materials and vary its Parameters in each .mat, or remove programs",name,id,domains[of],abi.POINTS_PROGRAM_CAPACITY,allocator=allocator))
            continue
        }
        layers:asset.Material_Layers
        if of==.Surface {
            for field,layer in PROGRAM_LAYERS {
                if word_in(e.text,field) {layers+={layer}}
            }
        }
        attributes:int
        attribute_fields:[]abi.Program_Attribute
        vertex:abi.Program_Vertex
        drawn:abi.Program_Uses
        standard:=of==.Surface && word_in(e.text,"mirai_surface_standard")
        reflectance:=of==.Surface && program_reflectance(e.text)
        gi:=of==.Surface && program_gi(e.text,standard)
        detail:f32
        if of==.Surface {
            problem:string
            if vertex,problem=program_vertex(name,e.said.vertex,layout,allocator);problem!="" {append(&refused,problem);continue}
            if vertex.declared {vertex.reads=e.vertex_reads}
            if detail,problem=program_detail(name,e.said.detail,standard,reflectance,layers,e.reads,allocator);problem!="" {append(&refused,problem);continue}
            if drawn,problem=program_uses_declared(name,e.said.uses[:],allocator);problem!="" {append(&refused,problem);continue}
            drawn+=every
            for each in uses {if each.program==name {drawn+=each.uses}}
        } else if e.said.vertex!=nil {
            append(&refused,fmt.aprintf("%s: only a Surface program moves vertices (`//! vertex`)",name,allocator=allocator))
            continue
        } else if e.said.detail!=nil {
            append(&refused,fmt.aprintf("%s: only a Surface program has a detail its row stands for (`//! detail`)",name,allocator=allocator))
            continue
        } else if len(e.said.uses)>0 && of!=.Vfx {
            append(&refused,fmt.aprintf("%s: only a Surface program says what it is drawn as (`//! use`)",name,allocator=allocator))
            continue
        }
        authored_path:=strings.concatenate({"programs/",relative},context.temp_allocator)
        if of==.Vfx {
            attributes=e.layouts[1].size
            attribute_fields=make([]abi.Program_Attribute,len(e.layouts[1].fields),allocator)
            for field,i in e.layouts[1].fields {
                kind:=abi.Program_Kind.Float
                switch field.scalar {
                case "int32": kind=.Int
                case "uint32": kind=.Uint
                case "bool": kind=.Bool
                }
                attribute_fields[i]={strings.clone(field.name,allocator),kind,u8(clamp(field.count,1,4)),u16(field.offset)}
            }
            // The include of the program alone: the stages of each program are compiled with it.
            own,failure:=vfx_program_include(e.said.name,prelude,authored_path,layout,e.layouts[1],
                stages,e.said)
            if failure!="" {append(&refused,strings.clone(failure,allocator));continue}
            folder:=path_join(include,VFX_FOLDER,name,allocator=context.temp_allocator)
            os.make_directory_all(folder)
            if !write_file(path_join(folder,VFX_INCLUDE,allocator=context.temp_allocator),transmute([]u8)own) {
                append(&refused,fmt.aprintf("%s: could not write its %s",name,VFX_INCLUDE,allocator=allocator))
                continue
            }
            vfx_uses:Vfx_Uses={.Emit,.Simulate}
            if len(stages)>0 {vfx_uses+={.Stage}}
            if e.said.rebase {vfx_uses+={.Rebase}}
            if word_in(e.text,"mirai_vfx_trace") {vfx_uses+={.Trace}}
            valid:=true
            for use in e.said.uses {
                if use=="trace" {vfx_uses+={.Trace};continue}
                append(&refused,fmt.aprintf("%s: `//! use %s` names no Vfx use; use trace for ray queries",name,use,allocator=allocator))
                valid=false
                break
            }
            if !valid {continue}
            append(&vfx_names,Vfx_Program_Uses{strings.clone(name,allocator),vfx_uses})
        } else {
            // The include of a Surface program alone: the stages of each program are compiled with it.
            if of==.Surface {
                folder:=path_join(include,SURFACE_FOLDER,name,allocator=context.temp_allocator)
                os.make_directory_all(folder)
                wrapper:=surface_program_include(name,e.said.name,authored_path,layout,
                    vertex.declared,e.derivatives)
                filename:=path_join(folder,SURFACE_INCLUDE,allocator=context.temp_allocator)
                if !write_file(filename,transmute([]u8)wrapper) {
                    append(&refused,fmt.aprintf("%s: could not write its %s",name,SURFACE_INCLUDE,allocator=allocator))
                    continue
                }
                append(&surface_names,strings.clone(name,allocator))
                append(&surface_uses,drawn)
                if vertex.declared {append(&vertex_names,strings.clone(name,allocator))}
            }
            // The include of a Sky program alone: the stages of each program are compiled with it.
            if of==.Sky {
                folder:=path_join(include,SKY_FOLDER,name,allocator=context.temp_allocator)
                os.make_directory_all(folder)
                if !write_file(path_join(folder,SKY_INCLUDE,allocator=context.temp_allocator),transmute([]u8)sky_program_include(name,e.said.name,authored_path,layout)) {
                    append(&refused,fmt.aprintf("%s: could not write its %s",name,SKY_INCLUDE,allocator=allocator))
                    continue
                }
                append(&sky_names,strings.clone(name,allocator))
            }
            dispatchers_add(&dispatchers,of,id,name,relative,layout)
        }
        moves,births,prepare:=of==.Vfx && e.said.moves,of==.Vfx && e.said.births,of==.Vfx && e.said.prepare
        append(&programs,abi.Program{id=u32(id),name=strings.clone(name,allocator),domain=of,source=relative,size=layout.size,parameters=parameters,layers=layers,attributes=attributes,attribute_fields=attribute_fields,resources=resources,stages=stages,moves=moves,births=births,prepare=prepare,coverage=e.coverage,standard=standard,reflectance=reflectance,gi=gi,reads=e.reads,sun=of==.Sky && e.sun,vertex=vertex,uses=drawn,detail=detail})
    }
    // A project does without a program of its own that fails; nothing does without one of the engine.
    if len(broken)>0 {
        return {},fmt.aprintf("the programs of the engine in shaders/materials must all compile, and these do not:\n%s\nFix the source each one names, or the include of the engine it takes, and generate the shaders again (`mirai shaders`)",strings.join(broken[:],"\n",context.temp_allocator),allocator=allocator)
    }
    if failed:=dispatchers_write(&dispatchers,include);failed!="" {return {},fmt.aprintf("could not write %s",failed,allocator=allocator)}
    stage_folders:=make([dynamic]string,context.temp_allocator)
    append(&stage_folders,path_join(root,"shaders",allocator=context.temp_allocator))
    for entry in extension_folders(files,project,sources,context.temp_allocator) {append(&stage_folders,entry.folder)}
    catalog={fingerprint=sha_hex(&hash,allocator),compiler=strings.clone(version,allocator),programs=programs[:],extensions=extensions,refused=refused[:],refused_names=refused_names[:],vfx=vfx_names[:],surface=surface_names[:],vertex=vertex_names[:],sky=sky_names[:],surface_uses=surface_uses[:],surface_stages=surface_stages(files,stage_folders[:],allocator)}
    if !write_file(path_join(output,abi.SHADER_CATALOG,allocator=context.temp_allocator),catalog_text(catalog)) {return {},fmt.aprintf("could not write %s",abi.SHADER_CATALOG,allocator=allocator)}
    return catalog,""
}

// The text of SHADER_CATALOG, in temporary memory.
@(private)
catalog_text :: proc(catalog:Catalog) -> []u8 {
    e:=catalog.extensions
    frame:=abi.Frame_Catalog{size=e.frame_size,nested=e.nested,instance_ids=e.instance_ids,extensions=make([]abi.Frame_Extension,len(e.fields),context.temp_allocator)}
    for field,i in e.fields {frame.extensions[i]={field.name,field.offset,field.size}}
    text,_:=serial.text_encode(abi.Shader_Catalog{abi.SHADER_CATALOG_VERSION,catalog.fingerprint,catalog.compiler,catalog.programs,frame,catalog.surface_stages},.Pretty,context.temp_allocator)
    return text
}

// Whether text names word as a whole identifier.
@(private)
word_in :: proc(text,word:string) -> bool {
    rest,offset:=text,0
    for {
        at:=strings.index(rest,word)
        if at<0 {return false}
        start,end:=offset+at,offset+at+len(word)
        if (start==0 || !is_word(text[start-1])) && (end==len(text) || !is_word(text[end])) {return true}
        rest=rest[at+len(word):]
        offset=end
    }
}

