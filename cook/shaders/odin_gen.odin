package shaders

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:cook/workspace"
import "mirai:render/abi"
import "mirai:std/base"
import "mirai:std/jobs"

// The Odin side of the Slang sources of a project and of each of its plugins:
// one file, in a package of its own, that a generation writes from what Slang
// reflects of them, so the code that feeds the shaders names what they declare
// instead of repeating it. For a folder of sources it holds:
//
//   - of each Surface or PostProcess program it declares, <Program>_Parameters
//     with <PROGRAM>_DEFAULTS, the base.name_hash of each parameter as
//     <PROGRAM>_<PARAM>, and for a Surface program the setters
//     <program>_set_<param> over render.Material_Values and render.Material_Live
//     (textures only over Material_Values), and <program>_set when all the
//     non-texture parameters fit on one entity.
//   - of each `//! mirai frame <Struct> <name>` the struct and
//     frame_write_<name>, which writes it into the constants of a view.
//   - of each `//! mirai shared <Struct>` line the struct, as a buffer lays it out.
//   - of each stage (name.comp.slang, .vert, .frag): its ConstantBuffer at
//     SLOT_PARAMS as <Stem>_Params with <stem>_params, each binding at
//     SLOT_PASS0..9 as SLOT_<STEM>_<BINDING> (the slot pass_upload and
//     pass_resource take), a read-only StructuredBuffer of them with
//     <stem>_upload_<binding> and a ConstantBuffer with <stem>_constants_<binding>.
//
// Every struct has the offsets and the size Slang gives it in the layout the
// stages are compiled with (scalar: a float3 takes 12 bytes and aligns to 4),
// a pad_<offset> field where Slang leaves bytes, and an #assert of each.
// A stage marked to be compiled only for programs (`//! per vertex program only`,
// `//! per sky program`, `//! per surface program only`) has no bindings.
BINDINGS_FILE :: "shaders_gen.odin"
// The folder below the package of an owner that holds BINDINGS_FILE.
BINDINGS_FOLDER :: "shaders"
// Of the text written: a change of it writes every file again.
@(private)
BINDINGS_VERSION :: "2"

// Where the bindings of the sources of an owner go: those of the project
// (plugin "") or those of a plugin of Options.sources.
Bindings_Target :: struct {
    plugin:string,
    folder:string, // of the Odin package it writes: BINDINGS_FILE goes there
}

// The package name of the bindings of an owner: game_shaders for the
// project, <plugin>_shaders for a plugin.
bindings_package :: proc(plugin:string,allocator:=context.allocator) -> string {
    return strings.concatenate({plugin if plugin!="" else "game","_shaders"},allocator)
}

@(private)
Bound_Field :: struct {name,type:string,offset,size:int}
@(private)
Bound_Struct :: struct {name:string,size,align:int,fields:[]Bound_Field}
@(private)
Bound_Slot :: struct {
    name,shape:string, // as the source declares it and the kind of resource
    slot:int,          // of the pass: 0 is SLOT_PASS0
    rows:string,       // a read-only StructuredBuffer: the Odin type of an element
    constants:string,  // a ConstantBuffer: the Odin struct of it
}
@(private)
Bound_Stage :: struct {stem,name,source,params:string,slots:[]Bound_Slot}
@(private)
Bound_Frame :: struct {name,type:string}

// What the bindings of an owner hold before they are written.
@(private)
Bindings :: struct {
    package_name,label:string,
    structs:[dynamic]Bound_Struct, // in the order they are first met
    programs:[dynamic]abi.Program,
    frames:[dynamic]Bound_Frame,
    stages:[dynamic]Bound_Stage,
}

@(private)
ODIN_KEYWORDS :: []string{
    "asm","auto_cast","bit_field","bit_set","break","case","cast","context","continue","defer","distinct","do","dynamic",
    "else","enum","fallthrough","for","foreign","if","import","in","map","matrix","not_in","or_break","or_continue",
    "or_else","or_return","package","proc","return","struct","switch","transmute","typeid","union","using","when","where",
}

// A name of the source as Odin can take it: a keyword gets an underscore after it.
@(private)
odin_name :: proc(name:string,allocator:=context.allocator) -> string {
    for keyword in ODIN_KEYWORDS {if name==keyword {return strings.concatenate({name,"_"},allocator)}}
    return strings.clone(name,allocator)
}

// water_sheet -> Water_Sheet.
@(private)
ada_case :: proc(name:string,allocator:=context.allocator) -> string {
    b:=strings.builder_make(allocator)
    upper:=true
    for c in transmute([]u8)name {
        strings.write_byte(&b,c-32 if upper && c>='a' && c<='z' else c)
        upper=c=='_'
    }
    return strings.to_string(b)
}

@(private)
ODIN_SCALARS :: [?][3]string{
    {"float32","f32","4"},{"int32","i32","4"},{"uint32","u32","4"},{"bool","b32","4"},
    {"float16","f16","2"},{"int16","i16","2"},{"uint16","u16","2"},
    {"float64","f64","8"},{"int64","i64","8"},{"uint64","u64","8"},
}

@(private)
reflected_size :: proc(type:json.Object) -> (size:int,found:bool) {
    sizes,_:=type["sizes"].(json.Array)
    for entry in sizes {
        each,_:=entry.(json.Object)
        if json_text(each["kind"])=="uniform" {return json_int(each["value"])}
    }
    return
}

// The Odin type of a type Slang reflected, with its size and alignment, adding
// the structs it names to b. problem says what Odin cannot hold; its text and
// the type are in the temporary allocator.
@(private)
reflected_type :: proc(b:^Bindings,type:json.Object,name:="",allocator:=context.allocator) -> (odin:string,size,align:int,problem:string) {
    scalar :: proc(type:json.Object) -> (odin:string,size:int,ok:bool) {
        for each in ODIN_SCALARS {
            if json_text(type["scalarType"])==each[0] {return each[1],int(each[2][0]-'0'),true}
        }
        return
    }
    switch json_text(type["kind"]) {
    case "scalar":
        s,bytes,ok:=scalar(type)
        if !ok {return "",0,0,fmt.tprintf("a %s, which Odin does not hold",json_text(type["scalarType"]))}
        return s,bytes,bytes,""
    case "vector":
        element,_:=type["elementType"].(json.Object)
        count,_:=json_int(type["elementCount"])
        s,bytes,ok:=scalar(element)
        if !ok || count<1 || count>4 {return "",0,0,"a vector Odin does not hold"}
        return fmt.tprintf("[%d]%s",count,s),bytes*count,bytes,""
    case "matrix":
        // Columns, each of its rows: the shaders are compiled column major.
        element,_:=type["elementType"].(json.Object)
        rows,_:=json_int(type["rowCount"])
        columns,_:=json_int(type["columnCount"])
        s,bytes,ok:=scalar(element)
        if !ok || rows<1 || columns<1 {return "",0,0,"a matrix Odin does not hold"}
        return fmt.tprintf("[%d][%d]%s",columns,rows,s),bytes*rows*columns,bytes,""
    case "array":
        element,_:=type["elementType"].(json.Object)
        count,_:=json_int(type["elementCount"])
        if count<1 {return "",0,0,"an array without a size"}
        inner,inner_size,inner_align,inner_problem:=reflected_type(b,element,allocator=allocator)
        if inner_problem!="" {return "",0,0,inner_problem}
        if stride,has:=json_int(type["uniformStride"]);has && stride!=inner_size {
            return "",0,0,fmt.tprintf("an array of %s with a stride of %d bytes, not its %d",inner,stride,inner_size)
        }
        return fmt.tprintf("[%d]%s",count,inner),inner_size*count,inner_align,""
    case "struct":
        return reflected_struct(b,type,name,allocator)
    }
    return "",0,0,fmt.tprintf("a %s, which Odin does not hold",json_text(type["kind"]))
}

// The struct of a struct type Slang reflected, by its own name or by `name`,
// and those its fields name, added to b once. Another struct of that name
// laid out otherwise is a problem, unless there is a fallback name to take.
@(private)
reflected_struct :: proc(b:^Bindings,type:json.Object,name:="",allocator:=context.allocator,fallback:="") -> (odin:string,size,align:int,problem:string) {
    named:=name if name!="" else ada_case(json_text(type["name"]),context.temp_allocator)
    if named=="" {return "",0,0,"a struct without a name"}
    members,_:=type["fields"].(json.Array)
    fields:=make([dynamic]Bound_Field,allocator)
    align=1
    at:=0
    for entry in members {
        member,_:=entry.(json.Object)
        member_type,_:=member["type"].(json.Object)
        binding,_:=member["binding"].(json.Object)
        field_name:=json_text(member["name"])
        offset,has_offset:=json_int(binding["offset"])
        if !has_offset {return "",0,0,fmt.tprintf("%s.%s has no offset",named,field_name)}
        text,field_size,field_align,field_problem:=reflected_type(b,member_type,allocator=allocator)
        if field_problem!="" {return "",0,0,fmt.tprintf("%s.%s is %s",named,field_name,field_problem)}
        if offset<at {return "",0,0,fmt.tprintf("%s.%s overlaps the field before it",named,field_name)}
        if offset%field_align!=0 {return "",0,0,fmt.tprintf("%s.%s is at byte %d, which a %s does not align to",named,field_name,offset,text)}
        if offset>at {append(&fields,Bound_Field{fmt.aprintf("pad_%d",at,allocator=allocator),fmt.aprintf("[%d]u8",offset-at,allocator=allocator),at,offset-at})}
        append(&fields,Bound_Field{odin_name(field_name,allocator),strings.clone(text,allocator),offset,field_size})
        at=offset+field_size
        align=max(align,field_align)
    }
    size,_=reflected_size(type)
    size=max(size,at)
    if size>at {append(&fields,Bound_Field{fmt.aprintf("pad_%d",at,allocator=allocator),fmt.aprintf("[%d]u8",size-at,allocator=allocator),at,size-at})}
    if size%align!=0 {return "",0,0,fmt.tprintf("%s is %d bytes, not a whole number of its alignment (%d): Odin would pad it",named,size,align)}
    made:=Bound_Struct{strings.clone(named,allocator),size,align,fields[:]}
    for &known in b.structs {
        if known.name!=named {continue}
        if !structs_equal(known,made) {
            if fallback!="" && fallback!=named {return reflected_struct(b,type,fallback,allocator)}
            return "",0,0,fmt.tprintf("two structs named %s are laid out differently",named)
        }
        return known.name,size,align,""
    }
    append(&b.structs,made)
    return made.name,size,align,""
}

@(private)
structs_equal :: proc(a,b:Bound_Struct) -> bool {
    if a.size!=b.size || len(a.fields)!=len(b.fields) {return false}
    for field,i in a.fields {if field!=b.fields[i] {return false}}
    return true
}

// What the reflection of a stage binds that its pass gives: the params at
// SLOT_PARAMS and the bindings at SLOT_PASS0..9.
@(private)
stage_bindings :: proc(b:^Bindings,stage:^Bound_Stage,data:json.Object,allocator:=context.allocator) -> (problem:string) {
    parameters,_:=data["parameters"].(json.Array)
    slots:=make([dynamic]Bound_Slot,allocator)
    for entry in parameters {
        parameter,_:=entry.(json.Object)
        binding,_:=parameter["binding"].(json.Object)
        if json_text(binding["kind"])!="descriptorTableSlot" {continue}
        index,_:=json_int(binding["index"])
        type,_:=parameter["type"].(json.Object)
        name:=json_text(parameter["name"])
        kind:=json_text(type["kind"])
        switch {
        case index==abi.SLOT_PARAMS && kind=="constantBuffer":
            element,_:=type["elementType"].(json.Object)
            // By its name in Slang, which stages that share it share; by the stage's when another differs.
            params,_,_,invalid:=reflected_struct(b,element,allocator=allocator,fallback=fmt.tprintf("%s_Params",ada_case(stage.name,context.temp_allocator)))
            if invalid!="" {return fmt.tprintf("%s: its params: %s",stage.source,invalid)}
            stage.params=params
        case index>=abi.SLOT_PASS0 && index<=abi.SLOT_PASS9:
            slot:=Bound_Slot{name=odin_name(name,allocator),slot=index-abi.SLOT_PASS0}
            switch kind {
            case "constantBuffer":
                element,_:=type["elementType"].(json.Object)
                // A cbuffer has no struct name: it is named as its block is.
                named:=json_text(element["name"]) if json_text(element["name"])!="" else name
                constants,_,_,invalid:=reflected_struct(b,element,ada_case(named,context.temp_allocator),allocator,fmt.tprintf("%s_%s",ada_case(stage.name,context.temp_allocator),ada_case(name,context.temp_allocator)))
                if invalid!="" {return fmt.tprintf("%s: %s: %s",stage.source,name,invalid)}
                slot.shape,slot.constants="ConstantBuffer",constants
            case "resource":
                shape:=json_text(type["baseShape"])
                read_write:=json_text(type["access"])=="readWrite"
                slot.shape=strings.concatenate({"RW" if read_write else "",ada_case(shape,context.temp_allocator)},allocator)
                if shape=="structuredBuffer" {
                    element,_:=type["resultType"].(json.Object)
                    rows:string
                    invalid:string
                    if json_text(element["kind"])=="struct" {
                        rows,_,_,invalid=reflected_struct(b,element,allocator=allocator,fallback=fmt.tprintf("%s_%s",ada_case(stage.name,context.temp_allocator),ada_case(json_text(element["name"]),context.temp_allocator)))
                    } else {
                        rows,_,_,invalid=reflected_type(b,element,allocator=allocator)
                    }
                    if invalid!="" {return fmt.tprintf("%s: %s: an element %s",stage.source,name,invalid)}
                    if !read_write {slot.rows=strings.clone(rows,allocator)}
                }
            case:
                slot.shape=strings.clone(kind,allocator)
            }
            for other in slots {
                if other.slot==slot.slot {return fmt.tprintf("%s: %s and %s are both at SLOT_PASS%d",stage.source,other.name,slot.name,slot.slot)}
            }
            append(&slots,slot)
        }
    }
    slice.sort_by(slots[:],proc(a,b:Bound_Slot) -> bool {return a.slot<b.slot})
    stage.slots=slots[:]
    return ""
}

// The text of BINDINGS_FILE.
@(private)
bindings_text :: proc(b:^Bindings,allocator:=context.allocator) -> string {
    t:=strings.builder_make(allocator)
    render_used:=len(b.frames)>0 || len(b.stages)>0
    base_used:=false
    for program in b.programs {
        if program.domain!=.Surface {continue}
        render_used=true
        for parameter in program.parameters {base_used||=parameter.kind==.Texture}
    }
    fmt.sbprintf(&t,"package %s\n\n// Generated by mirai shaders from the Slang sources of %s: edit those, not this.\n",b.package_name,b.label)
    if render_used || base_used {strings.write_string(&t,"\n")}
    if render_used {strings.write_string(&t,"import mirai_render \"mirai:engine/render\"\n")}
    if base_used {strings.write_string(&t,"import mirai_base \"mirai:std/base\"\n")}

    for s in b.structs {
        fmt.sbprintf(&t,"\n%s :: struct {{\n",s.name)
        for field in s.fields {fmt.sbprintf(&t,"    %s:%s,\n",field.name,field.type)}
        fmt.sbprintf(&t,"}}\n#assert(size_of(%s)==%d)\n",s.name,s.size)
        for field in s.fields {fmt.sbprintf(&t,"#assert(offset_of(%s,%s)==%d)\n",s.name,field.name,field.offset)}
    }

    kinds :: proc(parameter:abi.Program_Parameter) -> (odin,scalar:string) {
        #partial switch parameter.kind {
        case .Float: scalar="f32"
        case .Int:   scalar="i32"
        case .Uint:  scalar="u32"
        case .Bool:  scalar="bool"
        }
        if parameter.components==1 {return scalar,scalar}
        return fmt.tprintf("[%d]%s",parameter.components,scalar),scalar
    }
    for program in b.programs {
        snake:=strings.to_lower(program.name,context.temp_allocator)
        upper:=strings.to_upper(program.name,context.temp_allocator)
        type:=fmt.tprintf("%s_Parameters",ada_case(program.name,context.temp_allocator))
        domain:="Surface" if program.domain==.Surface else "PostProcess"
        fmt.sbprintf(&t,"\n// %s, the %s program of %s.",program.name,domain,program.source)
        if program.domain!=.Surface {strings.write_string(&t," Its values are those of the material that names it.")}
        fmt.sbprintf(&t,"\n%s :: struct {{\n",type)
        for parameter in program.parameters {
            if parameter.kind==.Texture {continue}
            odin,_:=kinds(parameter)
            fmt.sbprintf(&t,"    %s:%s,\n",odin_name(parameter.name,context.temp_allocator),odin)
        }
        fmt.sbprintf(&t,"}}\n%s_DEFAULTS :: %s{{",upper,type)
        values:=0
        for parameter in program.parameters {
            if parameter.kind==.Texture {continue}
            fmt.sbprintf(&t,"%s%s=",", " if values>0 else "",odin_name(parameter.name,context.temp_allocator))
            values+=1
            if parameter.components>1 {strings.write_byte(&t,'{')}
            for i in 0..<int(parameter.components) {
                if i>0 {strings.write_byte(&t,',')}
                value:=parameter.defaults[i]
                #partial switch parameter.kind {
                case .Float: strings.write_string(&t,number(f32(value)))
                case .Bool:  strings.write_string(&t,"true" if value!=0 else "false")
                case:        fmt.sbprintf(&t,"%d",i64(value))
                }
            }
            if parameter.components>1 {strings.write_byte(&t,'}')}
        }
        strings.write_string(&t,"}\n")
        for parameter in program.parameters {
            fmt.sbprintf(&t,"%s_%s :: u64(0x%016x) // name_hash(%q)\n",upper,strings.to_upper(parameter.name,context.temp_allocator),base.name_hash(parameter.name),parameter.name)
        }
        if program.domain!=.Surface {continue}
        for parameter in program.parameters {
            constant:=fmt.tprintf("%s_%s",upper,strings.to_upper(parameter.name,context.temp_allocator))
            if parameter.kind==.Texture {
                fmt.sbprintf(&t,"%s_set_%s :: proc \"contextless\" (values:^mirai_render.Material_Values,texture:mirai_base.Asset_Id,slot:=0) -> bool {{return mirai_render.material_texture(values,%s,slot,texture)}}\n",snake,parameter.name,constant)
                continue
            }
            odin,scalar:=kinds(parameter)
            fmt.sbprintf(&t,"%s_set_%s :: proc \"contextless\" (values:^$T,value:%s,slot:=0) -> bool {{return mirai_render.material_value_hashed(values,%s,{{",snake,parameter.name,odin,constant)
            for i in 0..<4 {
                if i>0 {strings.write_byte(&t,',')}
                switch {
                case i>=int(parameter.components): strings.write_string(&t,"0")
                case parameter.components==1 && scalar=="bool": strings.write_string(&t,"f32(u8(value))")
                case parameter.components==1 && scalar=="f32": strings.write_string(&t,"value")
                case parameter.components==1: strings.write_string(&t,"f32(value)")
                case scalar=="bool": fmt.sbprintf(&t,"f32(u8(value[%d]))",i)
                case scalar=="f32": fmt.sbprintf(&t,"value[%d]",i)
                case: fmt.sbprintf(&t,"f32(value[%d])",i)
                }
            }
            strings.write_string(&t,"},slot)}\n")
        }
        if values>abi.INSTANCE_VALUES_MAX {
            fmt.sbprintf(&t,"// Use %s_set_<param> for individual overrides. An entity holds up to %d of these %d values.\n",snake,abi.INSTANCE_VALUES_MAX,values)
            continue
        }
        fmt.sbprintf(&t,"%s_set :: proc \"contextless\" (values:^$T,parameters:%s,slot:=0) -> (ok:bool) {{\n    ok=true\n",snake,type)
        for parameter in program.parameters {
            if parameter.kind==.Texture {continue}
            fmt.sbprintf(&t,"    ok&&=%s_set_%s(values,parameters.%s,slot)\n",snake,parameter.name,odin_name(parameter.name,context.temp_allocator))
        }
        strings.write_string(&t,"    return\n}\n")
    }

    for frame in b.frames {
        fmt.sbprintf(&t,"\n// Writes %s into the constants of the view of a pass. False without them.\n",frame.name)
        fmt.sbprintf(&t,"frame_write_%s :: proc(pass:^mirai_render.Pass,value:%s) -> bool {{\n",frame.name,frame.type)
        fmt.sbprintf(&t,"    data:=mirai_render.pass_extension_data(pass,%q)\n    if len(data)<size_of(%s) {{return false}}\n",frame.name,frame.type)
        strings.write_string(&t,"    value:=value\n    copy(data,([^]u8)(&value)[:size_of(value)])\n    return true\n}\n")
    }

    for stage in b.stages {
        upper:=strings.to_upper(stage.name,context.temp_allocator)
        if stage.params=="" && len(stage.slots)==0 {continue}
        fmt.sbprintf(&t,"\n// %s\n",stage.source)
        if stage.params!="" {
            fmt.sbprintf(&t,"%s_params :: proc(pass:^mirai_render.Pass,params:%s) -> bool {{\n    params:=params\n    return mirai_render.pass_params(pass,&params,size_of(params))\n}}\n",stage.name,stage.params)
        }
        for slot in stage.slots {
            constant:=fmt.tprintf("SLOT_%s_%s",upper,strings.to_upper(slot.name,context.temp_allocator))
            fmt.sbprintf(&t,"%s :: %d // %s\n",constant,slot.slot,slot.shape)
            if slot.rows!="" {
                fmt.sbprintf(&t,"%s_upload_%s :: proc(pass:^mirai_render.Pass,rows:[]%s) -> bool {{return mirai_render.pass_upload(pass,%s,raw_data(rows),len(rows)*size_of(%s))}}\n",stage.name,slot.name,slot.rows,constant,slot.rows)
            }
            if slot.constants!="" {
                fmt.sbprintf(&t,"%s_constants_%s :: proc(pass:^mirai_render.Pass,value:%s) -> bool {{\n    value:=value\n    return mirai_render.pass_constants(pass,%s,&value,size_of(value))\n}}\n",stage.name,slot.name,slot.constants,constant)
            }
        }
    }
    return strings.to_string(t)
}

// The `//! mirai frame` and `//! mirai shared` lines of a source.
@(private)
Declared_Struct :: struct {type,frame:string} // frame: its name in the constants; "" for a shared one

@(private)
declared_structs :: proc(text,path:string,allocator:=context.allocator) -> (found:[]Declared_Struct,problem:string) {
    list:=make([dynamic]Declared_Struct,allocator)
    rest:=text
    for line in strings.split_lines_iterator(&rest) {
        if !strings.has_prefix(line,"//!") {continue}
        words:=strings.fields(line,context.temp_allocator)
        if len(words)<3 || words[0]!="//!" || words[1]!="mirai" {continue}
        switch words[2] {
        case "frame":
            if len(words)==5 && identifier_valid(words[3]) && identifier_valid(words[4]) {append(&list,Declared_Struct{strings.clone(words[3],allocator),strings.clone(words[4],allocator)})}
        case "shared":
            if len(words)!=4 || !identifier_valid(words[3]) {return nil,fmt.tprintf("%s: `//! mirai shared <Struct>`",path)}
            append(&list,Declared_Struct{type=strings.clone(words[3],allocator)})
        }
    }
    return list[:],""
}

// A compilation whose reflection a target reads: a stage, or the program
// that declares the structs of its frame and shared lines.
@(private)
Reflection_Job :: struct {
    target:int,
    stage:int, // in the stages of its bindings; -1: the structs
    command:[]string,
    reflection:string,
    data:json.Object,
    problem:string,
    arena:virtual.Arena,
}

@(private)
Reflection_Jobs :: struct {runner:^Runner,list:[]Reflection_Job}

@(private)
reflections_run :: proc(r:^Reflection_Jobs,workers:int) {
    work :: proc(r:^Reflection_Jobs,first,last,worker:int) {
        for at in first..<last {
            job:=&r.list[at]
            runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
            if virtual.arena_init_growing(&job.arena)!=nil {job.problem="out of memory for its reflection";continue}
            allocator:=virtual.arena_allocator(&job.arena)
            output,ran:=slang_run(r.runner,job.command,context.temp_allocator)
            if !ran {
                said:=slang_diagnostics(output,context.temp_allocator)
                job.problem=diagnostics_text(said,allocator) if len(said)>0 else strings.clone(strings.trim_space(output),allocator)
                continue
            }
            readable:bool
            if job.data,readable=read_json(job.reflection,allocator);!readable {job.problem="Slang did not write its reflection"}
        }
    }
    if len(r.list)==0 {return}
    js:jobs.Job_System
    if !jobs.system_init(&js,{threads=clamp(workers,1,len(r.list))-1}) {
        work(r,0,len(r.list),jobs.OWNER)
        return
    }
    jobs.parallel_for(&js,jobs.OWNER,len(r.list),1,work,r)
    jobs.system_destroy(&js)
}

// The stamp of a target: "<files> <reach> <output>". files: of every file the bindings may
// read (the sources of its folder, its includes and those of the engine), which a build checks
// before it reflects anything; reach: of what its sources reach of them once the includes of a
// generation are written (bindings_reach); output: of the file, "-" without one.
@(private)
Bindings_Stamp :: struct {files,reach,output:string}

@(private)
bindings_stamp_read :: proc(stamp:string) -> (kept:Bindings_Stamp,ok:bool) {
    data,unread:=os.read_entire_file(stamp,context.temp_allocator)
    if unread!=nil {return}
    words:=strings.fields(string(data),context.temp_allocator)
    if len(words)!=3 {return}
    return {words[0],words[1],words[2]},true
}

// The hash of the file as the stamp names it. A target with sources can legitimately emit no
// package: only an absent file matches that case. Emitted bytes are checked even when the
// inputs match.
@(private)
bindings_output :: proc(file:string) -> (output:string,ok:bool) {
    data,error:=os.read_entire_file(file,context.temp_allocator)
    if error!=nil && error!=.Not_Exist {return}
    return sha_of(data,context.temp_allocator) if error==nil else "-",true
}

// The sources of a target the bindings reflect: its stages and those that declare frame and
// shared structs. Another source (a program, a helper) counts by what they reach of it and, for
// a program, by what the catalog reflects of it: an edit of the body of a program reflects
// nothing.
@(private)
bindings_roots :: proc(sources:[]string,files:^Sources) -> []string {
    roots:=make([dynamic]string,context.temp_allocator)
    for path in sources {
        _,_,is_stage:=stage_of(path_name(path))
        declared,_:=declared_structs(string(sources_file(files,path).data),path,context.temp_allocator)
        if is_stage || len(declared)>0 {append(&roots,path)}
    }
    return roots[:]
}

// What the bindings of a target are made from once the includes of a generation are written:
// the configuration, what its sources reach of every file they include (declarations.odin),
// generated or not, and the programs of the catalog they declare. An edit no source of the
// target reaches leaves it as it was.
@(private)
bindings_reach :: proc(
    configuration,label:string,sources:[]string,programs:[]abi.Program,includes:[]string,
    owners:[]Extension_Folder,bases:[]Base,files:^Sources,
) -> string {
    paths:=make([dynamic]string,context.temp_allocator)
    seen:=make(map[string]bool,context.temp_allocator)
    for source in sources {
        for dep in dependencies(source,includes,context.temp_allocator,files,owners=owners) {
            if seen[dep] {continue}
            seen[dep]=true
            append(&paths,dep)
        }
    }
    names:=make([]string,len(paths),context.temp_allocator)
    for path,i in paths {names[i]=stable_name(path,bases,context.temp_allocator)}
    hash:Sha256
    sha_begin(&hash)
    sha_text(&hash,configuration)
    sha_text(&hash,label)
    reach_hash(&hash,paths[:],names,sources,files)
    for program in programs {sha_text(&hash,fmt.tprintf("%s %v %s %v\n",program.name,program.domain,program.source,program.parameters))}
    return sha_hex(&hash,context.temp_allocator)
}

// Writes the bindings of each target when what they are made from changed: the sources of its
// folder, the includes of the engine and the compiler. It reflects them on its own (the programs
// as a generation does, through the shared reflection cache, and each stage once) without
// compiling the code of any stage, so a build writes them before the Odin that imports them
// compiles. A file whose text would be the same is left as it is: an edit of the body of a stage
// changes no binding and so no Odin. A folder without anything to bind leaves no file. written:
// the files written; problem says why one could not be.
bindings_generate :: proc(options:Options,targets:[]Bindings_Target,allocator:=context.allocator) -> (written:[]string,problem:string) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD(ignore=allocator==context.temp_allocator)
    root:=path_clean(options.root,context.temp_allocator)
    project:=path_clean(options.project,context.temp_allocator) if options.project!="" else ""
    cache:string
    switch {
    case options.cache!="": cache=path_clean(options.cache,context.temp_allocator)
    case project!="": cache=path_join(project,".mirai/shader-cache",allocator=context.temp_allocator)
    case: cache=path_join(root,".mirai/shader-cache",allocator=context.temp_allocator)
    }
    // Its own lock, not the one of the generation: a build does not wait for one that compiles.
    os.make_directory_all(cache)
    lock,locked:=workspace.lock_acquire(path_join(cache,"bindings.lock",allocator=context.temp_allocator),fmt.tprintf("pid %d",os.get_pid()))
    if !locked {return nil,fmt.aprintf("could not create %s",cache,allocator=allocator)}
    defer workspace.lock_release(&lock)

    slangc:=options.tools[.Slangc]
    if slangc!="" {slangc=path_clean(slangc,context.temp_allocator)}
    else {slangc,_=tool_find(root,.Slangc,context.temp_allocator)}
    compiler,available:=tool_state(slangc)
    files:Sources
    sources_init(&files,context.temp_allocator)
    configuration:=strings.concatenate({
        BINDINGS_VERSION,"\x00",SLANG_VERSION,"\x00",fmt.tprint(compiler),"\x00",
        strings.join(SLANG_FLAGS,"\x00",context.temp_allocator),"\x00",
        strings.join(SLANG_REFLECTION,"\x00",context.temp_allocator),"\x00",
        strings.join(SPIRV_FLAGS,"\x00",context.temp_allocator),"\x00",
        shared_constants(),"\x00",material_schema(),
    },context.temp_allocator)
    engine:Sha256
    sha_begin(&engine)
    sha_text(&engine,configuration)
    for folder in ENGINE_INCLUDES {
        for path in sources_below(&files,path_join(root,folder,allocator=context.temp_allocator)) {
            sha_text(&engine,path[len(root):])
            sha_text(&engine,sources_file(&files,path).hash)
        }
    }
    // Any owner can include constants/<owner>.slang generated from Odin.
    owners:=extension_folders(&files,project,options.sources,context.temp_allocator)
    for owner in owners {
        text,invalid:=owned_constants(&files,owner)
        if invalid!="" {return nil,strings.clone(invalid,allocator)}
        sha_text(&engine,text)
    }
    engine_digest:=sha_hex(&engine,context.temp_allocator)

    search_dirs:=make([dynamic]string,context.temp_allocator)
    for folder in ENGINE_INCLUDES {append(&search_dirs,path_join(root,folder,allocator=context.temp_allocator))}
    for owner in owners {append(&search_dirs,owner.folder)}

    Pending :: struct {
        target:Bindings_Target,
        folder,file,stamp,digest,reach,label:string,
        kept:Bindings_Stamp,
        bindings:Bindings,declared:[]Declared_Struct,sources:[]string,
        same:bool, // what its sources reach is as the stamp has it: only the stamp is written
    }
    pending:=make([dynamic]Pending,context.temp_allocator)
    out:=make([dynamic]string,allocator)
    for target in targets {
        folder:string
        label:=strings.concatenate({"plugins/",target.plugin},context.temp_allocator) if target.plugin!="" else "project"
        if target.plugin=="" {
            folder=path_join(project,"shaders",allocator=context.temp_allocator)
        } else {
            for source in options.sources {
                if source.name==target.plugin {folder=path_clean(source.folder,context.temp_allocator)}
            }
        }
        if folder=="" || !identifier_valid(target.plugin if target.plugin!="" else "game") {return out[:],fmt.aprintf("the bindings of %s have no sources",label,allocator=allocator)}
        file:=path_join(path_clean(target.folder,context.temp_allocator),BINDINGS_FILE,allocator=context.temp_allocator)
        stamp:=path_join(cache,"bindings",strings.concatenate({target.plugin if target.plugin!="" else "project",".digest"},context.temp_allocator),allocator=context.temp_allocator)
        digest:Sha256
        sha_begin(&digest)
        sha_text(&digest,engine_digest)
        for part in ([]string{label,stamp_path(project,folder),stamp_path(project,file)}) {
            sha_text(&digest,part)
            sha_text(&digest,"\x00")
        }
        slang_sources:=make([dynamic]string,context.temp_allocator)
        for path in sources_below(&files,folder) {
            if !strings.has_suffix(path,".slang") {continue}
            append(&slang_sources,path)
            sha_text(&digest,path[len(folder):])
            sha_text(&digest,sources_file(&files,path).hash)
        }
        // Without sources there is nothing to bind, and nothing to reflect.
        if len(slang_sources)==0 {
            if base.is_file(file) {
                if os.remove(file)!=nil {return out[:],fmt.aprintf("could not remove %s",file,allocator=allocator)}
                os.remove(path_parent(file))
                append(&out,strings.clone(file,allocator))
            }
            continue
        }
        // Dependencies arrive in source and include order. Sorting absolute paths
        // would mix project and external includes differently in another checkout.
        seen_deps:=make(map[string]bool,context.temp_allocator)
        for path in slang_sources {
            for dep in dependencies(path,search_dirs[:],context.temp_allocator,&files,owners=owners) {
                if seen_deps[dep] || (path_inside(dep,folder) && strings.has_suffix(dep,".slang")) {continue}
                seen_deps[dep]=true
                sha_text(&digest,stamp_path(project,dep))
                sha_text(&digest,sources_file(&files,dep).hash)
            }
        }
        own:=sha_hex(&digest,context.temp_allocator)
        kept,stamped:=bindings_stamp_read(stamp)
        if output,read:=bindings_output(file);available && stamped && read && kept.files==own && kept.output==output {continue}
        append(&pending,Pending{target=target,folder=folder,file=file,stamp=stamp,digest=own,label=label,kept=kept,sources=slang_sources[:]})
    }
    if len(pending)==0 {return out[:],""}

    runner:Runner
    defer runner_close(&runner)
    if slangc=="" {return out[:],strings.clone("slangc is not installed (`mirai setup slang`)",allocator)}
    version,ensured:string
    if slangc,version,ensured=slang_ensure(root,slangc,options.tools,&runner,context.temp_allocator);ensured!="" {return out[:],strings.clone(ensured,allocator)}
    runner_compiler(&runner,context.temp_allocator)
    workers:=min(options.workers if options.workers>0 else max(os.get_processor_core_count(),1),RUNNER_CAPACITY)

    temporary,temporary_error:=os.make_directory_temp("","mirai-bindings-*",context.temp_allocator)
    if temporary_error!=nil {return out[:],strings.clone("could not create the temporary folder of the bindings",allocator)}
    temporary=path_clean(temporary,context.temp_allocator)
    defer os.remove_all(temporary)
    // The includes a generation writes before it compiles a stage, which the stages include.
    reflection_cache:=path_join(workspace.cache_folder(root,CACHE_NAME,context.temp_allocator),CACHE_REFLECTION,allocator=context.temp_allocator)
    catalog,catalog_error:=programs_generate(&runner,root,project,temporary,slangc,version,reflection_cache,options.sources,context.temp_allocator,&files,workers)
    if catalog_error!="" {return out[:],strings.clone(catalog_error,allocator)}
    generated:=path_join(temporary,"include",allocator=context.temp_allocator)
    includes:=active_include_dirs(&files,root,project,generated,options.sources,context.temp_allocator)
    // An edit of an include that the sources of a target do not reach (an engine include, a
    // plugin it does not use) reflects nothing.
    bases:=make([dynamic]Base,context.temp_allocator)
    append(&bases,Base{"generated/include",generated})
    if project!="" {append(&bases,Base{"project",project})}
    for source in options.sources {append(&bases,Base{strings.concatenate({"plugins/",source.name},context.temp_allocator),path_clean(source.folder,context.temp_allocator)})}
    append(&bases,Base{"engine",root})
    for &p in pending {
        prefix:=strings.concatenate({p.label,"/"},context.temp_allocator)
        programs:=make([dynamic]abi.Program,context.temp_allocator)
        for program in catalog.programs {
            if (program.domain==.Surface || program.domain==.Postprocess) && strings.has_prefix(program.source,prefix) {append(&programs,program)}
        }
        p.reach=bindings_reach(configuration,p.label,bindings_roots(p.sources,&files),programs[:],includes,owners,bases[:],&files)
        output,read:=bindings_output(p.file)
        if !read || p.kept.reach!=p.reach || p.kept.output!=output {continue}
        p.same=true
        if !write_file_atomic(p.stamp,transmute([]u8)fmt.tprintf("%s %s %s",p.digest,p.reach,output)) {return out[:],fmt.aprintf("could not write %s",p.stamp,allocator=allocator)}
    }

    reflections:=make([dynamic]Reflection_Job,context.temp_allocator)
    for &p,index in pending {
        if p.same {continue}
        label:=p.label
        p.bindings.package_name=bindings_package(p.target.plugin,context.temp_allocator)
        p.bindings.label=label
        p.bindings.structs=make([dynamic]Bound_Struct,context.temp_allocator)
        p.bindings.programs=make([dynamic]abi.Program,context.temp_allocator)
        p.bindings.frames=make([dynamic]Bound_Frame,context.temp_allocator)
        p.bindings.stages=make([dynamic]Bound_Stage,context.temp_allocator)
        prefix:=strings.concatenate({label,"/"},context.temp_allocator)
        for program in catalog.programs {
            if (program.domain==.Surface || program.domain==.Postprocess) && strings.has_prefix(program.source,prefix) {
                append(&p.bindings.programs,program)
            }
        }
        folder:=p.folder
        declared:=make([dynamic]Declared_Struct,context.temp_allocator)
        wrapper:=strings.builder_make(context.temp_allocator)
        strings.write_string(&wrapper,"#include \"native.slang\"\n")
        stems:=make(map[string]int,context.temp_allocator)
        for path in p.sources {
            if stem,_,is_stage:=stage_of(path_name(path));is_stage {stems[stem]+=1}
        }
        for path in p.sources {
            source_text:=string(sources_file(&files,path).data)
            relative,_:=path_relative(path,folder)
            found,invalid:=declared_structs(source_text,relative,context.temp_allocator)
            if invalid!="" {return out[:],fmt.aprintf("%s: %s",label,invalid,allocator=allocator)}
            if len(found)>0 {
                if _,_,is_stage:=stage_of(path_name(path));is_stage {return out[:],fmt.aprintf("%s/%s: frame and shared structs go in a source that is not a stage",label,relative,allocator=allocator)}
                fmt.sbprintf(&wrapper,"#include \"programs/%s/%s\"\n",label,relative)
                append(&declared,..found)
            }
            stem,stage,is_stage:=stage_of(path_name(path))
            if !is_stage {continue}
            per_surface_only:=false
            if _,only,_:=surface_stage_marked(source_text);only {per_surface_only=true}
            if per_surface_only || strings.contains(source_text,VERTEX_ONLY) || strings.contains(source_text,"//! per sky program") {continue}
            suffixes:=STAGE_SUFFIXES
            name:=stem if stems[stem]==1 else strings.concatenate({stem,"_",suffixes[stage][1:]},context.temp_allocator)
            append(&p.bindings.stages,Bound_Stage{stem=stem,name=name,source=path_name(path)})
            reflection:=path_join(temporary,fmt.tprintf("%d-%d.json",index,len(p.bindings.stages)-1),allocator=context.temp_allocator)
            command:=make([dynamic]string,context.temp_allocator)
            stage_names:=SLANG_STAGES
            append(&command,slangc,path)
            append(&command,..SLANG_FLAGS)
            append(&command,..SLANG_REFLECTION)
            append(&command,SLANG_DIAGNOSTICS_FLAG,"-stage",stage_names[stage])
            for directory in includes {append(&command,"-I",directory)}
            for constant,id in constants(source_text,context.temp_allocator) {append(&command,fmt.tprintf("-D%s="+CONSTANT_SYMBOL,constant.define,id))}
            append(&command,..SPIRV_FLAGS)
            append(&command,"-o",path_join(temporary,fmt.tprintf("%d-%d.spv",index,len(p.bindings.stages)-1),allocator=context.temp_allocator),"-reflection-json",reflection)
            append(&reflections,Reflection_Job{target=index,stage=len(p.bindings.stages)-1,command=command[:],reflection=reflection})
        }
        p.declared=declared[:]
        if len(declared)>0 {
            for each,i in declared {
                if each.frame!="" {fmt.sbprintf(&wrapper,"[[vk::binding(%d,0)]] ConstantBuffer<%s> mirai_struct_%d;\n",i,each.type,i)}
                else {fmt.sbprintf(&wrapper,"[[vk::binding(%d,0)]] StructuredBuffer<%s> mirai_struct_%d;\n",i,each.type,i)}
            }
            fmt.sbprintf(&wrapper,"[[vk::binding(%d,0)]] RWStructuredBuffer<uint> mirai_result;\n[shader(\"compute\")][numthreads(1,1,1)] void main(uint3 id:SV_DispatchThreadID) {{mirai_result[id.x]=id.x;}}\n",len(declared))
            source:=path_join(temporary,fmt.tprintf("%d-structs.comp.slang",index),allocator=context.temp_allocator)
            if !write_file(source,wrapper.buf[:]) {return out[:],fmt.aprintf("could not write %s",source,allocator=allocator)}
            reflection:=path_join(temporary,fmt.tprintf("%d-structs.json",index),allocator=context.temp_allocator)
            command:=make([dynamic]string,context.temp_allocator)
            append(&command,slangc,source)
            append(&command,..SLANG_FLAGS)
            append(&command,..SLANG_REFLECTION)
            append(&command,SLANG_DIAGNOSTICS_FLAG,"-stage","compute")
            for directory in includes {append(&command,"-I",directory)}
            append(&command,..SPIRV_FLAGS)
            append(&command,"-o",path_join(temporary,fmt.tprintf("%d-structs.spv",index),allocator=context.temp_allocator),"-reflection-json",reflection)
            append(&reflections,Reflection_Job{target=index,stage=-1,command=command[:],reflection=reflection})
        }
    }

    run:=Reflection_Jobs{&runner,reflections[:]}
    reflections_run(&run,workers)
    defer {for &job in reflections {virtual.arena_destroy(&job.arena)}}

    // A target whose sources do not compile keeps the bindings it had; the others are written.
    problems:=make([dynamic]string,context.temp_allocator)
    targets_loop: for &p,index in pending {
        if p.same {continue}
        b:=&p.bindings
        // The structs of the frame and shared lines first: the stages name them by those names.
        for &job in reflections {
            if job.target!=index || job.stage>=0 {continue}
            if job.problem!="" {append(&problems,fmt.tprintf("the frame and shared structs of %s do not compile:\n%s",b.label,job.problem));continue targets_loop}
            parameters,_:=job.data["parameters"].(json.Array)
            for each,i in p.declared {
                for entry in parameters {
                    parameter,_:=entry.(json.Object)
                    if json_text(parameter["name"])!=fmt.tprintf("mirai_struct_%d",i) {continue}
                    type,_:=parameter["type"].(json.Object)
                    element,_:=type["elementType" if each.frame!="" else "resultType"].(json.Object)
                    name,_,_,invalid:=reflected_struct(b,element,ada_case(each.type,context.temp_allocator),context.temp_allocator)
                    if invalid!="" {append(&problems,fmt.tprintf("%s: %s",b.label,invalid));continue targets_loop}
                    if each.frame!="" {append(&b.frames,Bound_Frame{each.frame,name})}
                }
            }
        }
        for &job in reflections {
            if job.target!=index || job.stage<0 {continue}
            stage:=&b.stages[job.stage]
            if job.problem!="" {append(&problems,fmt.tprintf("%s/%s does not compile:\n%s",b.label,stage.source,job.problem));continue targets_loop}
            if invalid:=stage_bindings(b,stage,job.data,context.temp_allocator);invalid!="" {append(&problems,fmt.tprintf("%s/%s",b.label,invalid));continue targets_loop}
        }
        bound:=len(b.structs)>0 || len(b.programs)>0 || len(b.frames)>0
        for stage in b.stages {bound||=stage.params!="" || len(stage.slots)>0}
        output:="-"
        if !bound {
            if base.is_file(p.file) {
                if os.remove(p.file)!=nil {return out[:],fmt.aprintf("could not remove %s",p.file,allocator=allocator)}
                os.remove(path_parent(p.file))
                append(&out,strings.clone(p.file,allocator))
            }
        } else {
            text:=bindings_text(b,context.temp_allocator)
            output=sha_of(transmute([]u8)text,context.temp_allocator)
            if kept,error:=os.read_entire_file(p.file,context.temp_allocator);error!=nil || string(kept)!=text {
                os.make_directory_all(path_parent(p.file))
                if !write_file_atomic(p.file,transmute([]u8)text) {return out[:],fmt.aprintf("could not write %s",p.file,allocator=allocator)}
                append(&out,strings.clone(p.file,allocator))
            }
        }
        if !write_file_atomic(p.stamp,transmute([]u8)fmt.tprintf("%s %s %s",p.digest,p.reach,output)) {return out[:],fmt.aprintf("could not write %s",p.stamp,allocator=allocator)}
    }
    return out[:],strings.join(problems[:],"\n",allocator)
}
