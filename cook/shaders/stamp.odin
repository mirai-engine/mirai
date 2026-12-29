package shaders

import "base:runtime"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:render/abi"
import "mirai:std/base"
import "mirai:std/compressor/data"
import "mirai:std/serial"

// What the last generation of a cache was made from and what it published:
// the request, the tools, every source it read or looked for, the folders it
// listed and the files it left. While all of it is as the stamp says, the
// next generation of the same request has nothing to do: it starts no
// compiler and leaves the output alone.
STAMP_FILE :: "generation.json"
@(private)
STAMP_VERSION :: 6

@(private)
Stamp_Tool :: struct {path:string,size,time:i64,hash:[2]u64}
@(private)
Stamp_Output :: struct {path:string,hash:[2]u64}

// The file of a stamp: what it says and what it checks.
@(private)
Stamp_Record :: struct {
    version:int,
    request:string,
    stamp:Stamp,
    tools:[]Stamp_Tool,
    outputs:[]Stamp_Output,
    listings:[]Stamp_Listing,
    files:[]Stamp_Source,
}
@(private)
Stamp_Listing :: struct {path:string,recursive:bool,hash:string}
@(private)
Stamp_Source :: struct {path,hash:string} // hash empty: no such file

@(private)
Stamp :: struct {
    slang,metal_tools:string,
    shaders,tests,programs:int,
    engine:string,
    shipped:bool, // the embedded code is encoded as Options.ship asks
}

// A clone can lose precision in its timestamps. Compare the published bytes,
// including CRLF in binary artifacts, and release each buffer before the next.
@(private)
output_hash :: proc(path:string) -> (hash:[2]u64,ok:bool) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    data,err:=os.read_entire_file(path,context.temp_allocator)
    if err!=nil {return}
    return base.hash128(data),true
}

// Keep tool locations and modification times exact even across project copies.
@(private)
tool_state :: proc(path:string) -> (state:Stamp_Tool,ok:bool) {
    state.path=path
    info,error:=base.file_state(path)
    if error!=nil || info.kind!=.File {return}
    state.size,state.time=i64(info.size),time.to_unix_nanoseconds(info.modified)
    state.hash,ok=output_hash(path)
    return
}

// The stamp moves with a project. Engine and external inputs keep their
// absolute paths. Only project files are resolved under the new checkout.
@(private)
stamp_path :: proc(project,path:string) -> string {
    if project!="" {
        if relative,inside:=path_relative(path,project);inside {return path_join(".",relative,allocator=context.temp_allocator)}
    }
    return path
}

@(private)
stamp_resolve :: proc(g:^Generation,path:string) -> string {
    if strings.has_prefix(path,"./") {return path_join(g.project,path[2:],allocator=context.temp_allocator)}
    return path
}

// The fields of what catalog.json holds: one added is written though no Slang source changed.
@(private)
catalog_schema :: proc(allocator:=context.temp_allocator) -> string {
    b:=strings.builder_make(allocator)
    for type in ([]typeid{abi.Shader_Catalog,abi.Program,abi.Program_Parameter,abi.Program_Attribute,abi.Program_Resource,abi.Program_Stage}) {
        fmt.sbprintln(&b,runtime.type_info_base(type_info_of(type)))
    }
    return strings.to_string(b)
}

// Identity of what a generation was asked for.
@(private)
request_digest :: proc(
    g:^Generation,sources:[]Source,odin:bool,uses:[]Program_Uses_Of,every:abi.Program_Uses,unlayered:bool,
    deferred:abi.Deferred_Stages,allocator:=context.allocator,
) -> string {
    hash:Sha256
    sha_begin(&hash)
    if odin {
        sha_bytes(&hash,[]u8{asset.STREAM_VERSION})
        for f in ([2]u32{u32(data.MDC4),u32(asset.SPIRV_FORMAT)}) {
            sha_bytes(&hash,[]u8{u8(f),u8(f>>8),u8(f>>16),u8(f>>24)})
        }
    }
    zero:=[1]u8{0}
    for text in ([]string{GENERATOR_CONTRACT,fmt.tprint(abi.SHADER_CATALOG_VERSION),abi_text(),catalog_schema(),material_schema(),shared_constants(),g.root,"project" if g.project!="" else "",stamp_path(g.project,g.output),"odin" if odin else "","vulkan" if .Vulkan in g.backends else "","metal" if .Metal in g.backends else ""}) {
        sha_text(&hash,text)
        sha_bytes(&hash,zero[:])
    }
    for flags in ([][]string{SLANG_FLAGS,SLANG_BEGIN,SLANG_SPECIALIZE,SLANG_OPTIMIZATION,PROBE_OPTIMIZATION,SPIRV_FLAGS,VALIDATE_FLAGS,METAL_FLAGS}) {
        sha_text(&hash,strings.join(flags," ",context.temp_allocator))
        sha_bytes(&hash,zero[:])
    }
    for source in sources {
        sha_text(&hash,source.name)
        sha_bytes(&hash,zero[:])
        sha_text(&hash,stamp_path(g.project,path_clean(source.folder,context.temp_allocator)))
        sha_bytes(&hash,zero[:])
    }
    sha_text(&hash,fmt.tprint(transmute(u16)every))
    sha_bytes(&hash,zero[:])
    sha_text(&hash,"unlayered" if unlayered else "")
    sha_bytes(&hash,zero[:])
    sha_text(&hash,fmt.tprint(transmute(u8)deferred))
    sha_bytes(&hash,zero[:])
    for each in uses {
        sha_text(&hash,fmt.tprintf("%s %d",each.program,transmute(u16)each.uses))
        sha_bytes(&hash,zero[:])
    }
    return sha_hex(&hash,allocator)
}

// The stamp of the cache when it is of this request, it was made with a Slang
// the engine accepts and everything it names is as it says.
@(private)
stamp_current :: proc(g:^Generation,request:string,allocator:=context.allocator) -> (stamp:Stamp,ok:bool) {
    data,unread:=os.read_entire_file(path_join(g.cache,STAMP_FILE,allocator=context.temp_allocator),context.temp_allocator)
    record:Stamp_Record
    if unread!=nil || serial.text_decode(string(data),&record,context.temp_allocator)!="" || record.version!=STAMP_VERSION || record.request!=request {return}
    if len(record.tools)!=len(Tool) || len(record.outputs)==0 {return}
    for path,tool in g.tools {
        if state,found:=tool_state(path);!found || state!=record.tools[int(tool)] {return}
    }
    for file in record.outputs {
        if hash,found:=output_hash(stamp_resolve(g,file.path));!found || hash!=file.hash {return}
    }
    for listing in record.listings {
        if listing_read(stamp_resolve(g,listing.path),listing.recursive,context.temp_allocator).hash!=listing.hash {return}
    }
    for file in record.files {
        bytes,found:=source_bytes(stamp_resolve(g,file.path),context.temp_allocator)
        if found!=(file.hash!="") || (found && sha_of(bytes,context.temp_allocator)!=file.hash) {return}
    }
    stamp=record.stamp
    stamp.slang=strings.clone(stamp.slang,allocator)
    stamp.metal_tools=strings.clone(stamp.metal_tools,allocator)
    stamp.engine=strings.clone(stamp.engine,allocator)
    return stamp,stamp.engine!="" && stamp.shaders>0 && slang_version_at_least(stamp.slang,SLANG_VERSION)
}

// Writes the stamp of a generation that was published. excluded: the staging
// folder, whose files are made from the others. outputs: what was published.
@(private)
stamp_write :: proc(g:^Generation,request,excluded:string,outputs:[]string,stamp:Stamp) -> bool {
    record:=Stamp_Record{version=STAMP_VERSION,request=request,stamp=stamp}
    tools:=make([dynamic]Stamp_Tool,context.temp_allocator)
    for path in g.tools {
        state,found:=tool_state(path)
        if !found {return false}
        append(&tools,state)
    }
    published:=make([dynamic]Stamp_Output,context.temp_allocator)
    for path in outputs {
        hash,found:=output_hash(path)
        if !found {return false}
        append(&published,Stamp_Output{stamp_path(g.project,path),hash})
    }
    listings:=make([dynamic]Stamp_Listing,context.temp_allocator)
    for _,listing in g.sources.listings {
        if path_inside(listing.directory,excluded) || listing.directory==excluded {continue}
        append(&listings,Stamp_Listing{stamp_path(g.project,listing.directory),listing.recursive,listing.hash})
    }
    files:=make([dynamic]Stamp_Source,context.temp_allocator)
    for path,file in g.sources.files {
        if !path_inside(path,excluded) {append(&files,Stamp_Source{stamp_path(g.project,path),file.hash})}
    }
    slice.sort_by(listings[:],proc(a,b:Stamp_Listing) -> bool {return a.path<b.path if a.path!=b.path else !a.recursive && b.recursive})
    slice.sort_by(files[:],proc(a,b:Stamp_Source) -> bool {return a.path<b.path})
    record.tools,record.outputs,record.listings,record.files=tools[:],published[:],listings[:],files[:]
    text,encoded:=serial.text_encode(record,.Pretty,context.temp_allocator)
    return encoded && write_file_atomic(path_join(g.cache,STAMP_FILE,allocator=context.temp_allocator),text)
}
