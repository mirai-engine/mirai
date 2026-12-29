package main

import "base:runtime"
import "core:c"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import stbi "vendor:stb/image"
import "mirai:asset"
import audio "mirai:audio"
import "mirai:cook/build"
import "mirai:cook/workspace"
import "mirai:editor/api"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:std/subprocess"

// mirai asset: reads and edits binary assets of any kind through the schema
// each file carries. Results go to stdout in forms meant to be parsed; what
// went wrong goes to stderr as "mirai asset <subcommand>: <file>: <reason>".
// Exit codes: 0 done, 1 failed or found differences or problems, 2 misuse.
//
// A scene and a .ui are documents a person or an agent writes as the text of
// mirai scene and mirai ui: dump prints that document, which the author
// program of the engine reads against the project the file is of, and verify
// adds what mirai scene check says of a scene. Neither is unpacked to tables.

Asset_Command :: struct {name,usage,summary:string,run:proc(root:string,args:[]string)->int}

ASSET_COMMANDS :: [?]Asset_Command{
    {"search","search <query> [--kind K] [--field F] [--offset N] [--project P]","Find matching fields, values and paths in project assets",asset_search},
    {"info","info <file>","Header, chunks and tables",asset_info},
    {"ls","ls <folder> [--cache <file>] [--json]","Assets of a folder: id, kind, bytes, dependencies and path",asset_ls},
    {"audit","audit <folder> [--roots | --why <path|id>] [--top N] [--json]","Summary by kind, largest, unreferenced, texture budget and duplicate payloads",asset_audit},
    {"export","export <file.tex> <out.png> [--mip N] [--layer L]","Decodes a mip and layer of a texture to a PNG image",asset_export},
    {"deps","deps <file> [--root <folder>] [--all|--users]","Dependencies of an asset, or the assets that depend on it",asset_deps},
    {"verify","verify <file>...","Checks the container, hash, tables and the rules of the kind; of a scene, what mirai scene check says",asset_verify},
    {"dump","dump <file> [--schema]","The whole asset as JSON, a scene or a .ui as its document",asset_dump},
    {"get","get <file> <path>","A table, a row or a value as JSON",asset_get},
    {"set","set <file> <path>=<value>...","Changes values and rewrites the file",asset_set},
    {"rm","rm <file> [<table>[row]]","Deletes an asset or one row by index or key",asset_rm},
    {"diff","diff <a> <b>","Differences by row key and field path",asset_diff},
    {"unpack","unpack <file> <folder>","asset.json and one file per bulk column",asset_unpack},
    {"pack","pack <folder> <file>","The binary file of an unpack folder",asset_pack},
}

cmd_asset :: proc(root:string,args:[]string) -> int {
    if len(args)>0 {
        for command in ASSET_COMMANDS {
            if command.name==args[0] {return command.run(root,args[1:])}
        }
        fmt.eprintfln("mirai asset: unknown subcommand '%s'",args[0])
    }
    fmt.eprintln("Usage: mirai asset <subcommand> [arguments]")
    for command in ASSET_COMMANDS {fmt.eprintfln("  %-52s %s",command.usage,command.summary)}
    return 2
}

@(private="file")
misuse :: proc(command:string) -> int {
    for candidate in ASSET_COMMANDS {
        if candidate.name==command {fmt.eprintfln("Usage: mirai asset %s",candidate.usage)}
    }
    return 2
}

// argument_unknown with the usage of the subcommand.
@(private="file")
unknown :: proc(command,arg:string) -> int {
    argument_refuse(fmt.tprintf("asset %s",command),arg)
    return misuse(command)
}

@(private="file")
positionals :: proc(command:string,args:[]string) -> int {
    for arg in args {
        if !positional(arg) {return unknown(command,arg)}
    }
    return 0
}

@(private="file")
failed :: proc(command,file,reason:string,args:..any) -> int {
    fmt.eprintf("mirai asset %s: %s: ",command,file)
    fmt.eprintfln(reason,..args)
    return 1
}

@(private="file")
print :: proc(w:^serial.Writer) {
    bytes:=serial.writer_bytes(w)
    for len(bytes)>0 {
        count,error:=os.write(os.stdout,bytes)
        if error!=nil || count<=0 {break}
        bytes=bytes[count:]
    }
}

@(private="file")
locate_text :: proc(location:asset.Location,error:asset.Locate_Error) -> string {
    switch error {
    case .None: return ""
    case .Syntax: return "malformed path"
    case .Unknown_Table: return "no table has that name"
    case .Unknown_Column: return "the table has no such column"
    case .Missing_Row: return "the table has several rows: add [row] or [@key]"
    case .Row_Out_Of_Range: return "the table has no such row"
    case .Invalid_Key: return "that is not a key of the table"
    case .Unknown_Key: return "no row has that key"
    case .Value:
        switch location.value_error {
        case .None: return ""
        case .Syntax: return "malformed path"
        case .Unknown_Field: return "the type has no such field"
        case .Not_A_Struct: return "that has no fields"
        case .Not_An_Array: return "that is not an array"
        case .Out_Of_Range: return "index outside the array, or a number that does not fit the field"
        case .Not_A_Value: return "the path ends at a struct, an array or a row, not at a value"
        case .Wrong_Type: return "the value is not of the type of the field"
        case .Unknown_Member: return "the enum or bit set has no such member"
        case .Too_Long: return "the text does not fit the field"
        case .Not_A_Type: return "the type is not in the schema"
        }
    }
    return "invalid path"
}

@(private="file")
rule_text :: proc(rule:asset.Text_Rule) -> string {
    switch rule {
    case .None: return ""
    case .Not_An_Asset: return "\"mirai_asset\" is missing: this is not the text of an asset"
    case .Version: return "a text version this build does not read"
    case .Kind: return "\"kind\" is four characters, or a number"
    case .Id: return "\"id\" is 32 hexadecimal digits"
    case .Unknown_Flag: return "unknown flag"
    case .Number_Out_Of_Range: return "number out of range"
    case .Schema_First: return "\"schema\" goes before \"tables\", only once"
    case .Kind_First: return "in a type, \"kind\" goes before \"fields\", \"named\" and \"choices\", and \"named\" before \"by_name\""
    case .Unknown_Type_Kind: return "unknown type kind"
    case .Too_Many_Types: return "too many types"
    case .Schema_Invalid: return "the types of the schema contradict each other"
    case .Table_Name: return "table name missing, invalid or repeated"
    case .Columns_Order: return "in a table, \"name\" goes before \"columns\", only once"
    case .Data_Order: return "in a table, \"columns\" goes before \"data\", only once"
    case .Column: return "a column with an invalid name, type or alignment"
    case .Unknown_Column: return "the table has no such column"
    case .Unknown_Ref: return "\"ref\" names a table that does not exist"
    case .Key: return "\"key\" is not a column of the table"
    case .Rows: return "\"rows\" does not match the rows of \"data\""
    case .Bulk_File: return "a bulk column needs its file, of rows*size bytes"
    case .Tables_Invalid: return "the tables contradict each other"
    case .Out_Of_Memory: return "out of memory"
    }
    return "invalid text"
}

@(private="file")
load :: proc(command,path:string,doc:^asset.Document) -> bool {
    if error:=asset.document_load(doc,path);error!=.None {
        failed(command,path,asset.file_error_text(error,path))
        return false
    }
    return true
}

@(private="file")
write_id :: proc(w:^serial.Writer,id:base.Asset_Id) {serial.text_write_asset_id(w,id)}

@(private="file")
write_kind :: proc(w:^serial.Writer,kind:asset.Fourcc) {
    buffer:[4]u8
    serial.text_write_raw(w,asset.fourcc_text(kind,&buffer))
}

asset_info :: proc(_:string,args:[]string) -> int {
    if code:=positionals("info",args);code!=0 {return code}
    if len(args)!=1 {return misuse("info")}
    a:asset.Asset
    if error:=asset.asset_load(&a,args[0]);error!=.None {return failed("info",args[0],asset.file_error_text(error,args[0]))}
    defer asset.asset_close(&a)
    w:serial.Writer;serial.writer_init(&w)
    header:=a.blob.header
    serial.text_write_raw(&w,"kind: ");write_kind(&w,header.kind)
    if known,found:=asset.kind_info(header.kind);found {
        serial.text_write_raw(&w," (");serial.text_write_raw(&w,known.name);serial.text_write_raw(&w,")")
    }
    serial.text_write_raw(&w,"\nkind_version: ");serial.text_write_uint(&w,u64(header.kind_version))
    serial.text_write_raw(&w,"\nid: ");write_id(&w,header.id)
    if header.owner!={} {serial.text_write_raw(&w,"\nowner: ");write_id(&w,header.owner)}
    serial.text_write_raw(&w,"\nflags:")
    for flag in asset.Header_Flag {
        if flag in header.flags {serial.text_write_raw(&w,fmt.tprintf(" %v",flag))}
    }
    serial.text_write_raw(&w,fmt.tprintf("\nsize: %d\nalignment: %d\nhash: %016x %s\n",header.total_size,header.alignment,header.content_hash,asset.blob_verify_hash(&a.blob)?"ok":"MISMATCH"))
    serial.text_write_raw(&w,fmt.tprintf("dependencies: %d\n",len(a.dependencies)))
    for id in a.dependencies {serial.text_write_raw(&w,"  ");write_id(&w,id);serial.write_u8(&w,'\n')}
    serial.text_write_raw(&w,fmt.tprintf("chunks: %d\n",header.chunk_count))
    for at in 0..<int(header.chunk_count) {
        entry:=asset.blob_chunk(&a.blob,at)
        serial.text_write_raw(&w,"  ");write_kind(&w,entry.tag)
        serial.text_write_raw(&w,fmt.tprintf(" index %d offset %d stored %d size %d alignment %d %v\n",entry.index,entry.offset,entry.size,entry.uncompressed_size,1<<entry.alignment_log2,entry.compression))
    }
    serial.text_write_raw(&w,fmt.tprintf("tables: %d\n",len(a.tables)))
    for table in a.tables {
        serial.text_write_raw(&w,fmt.tprintf("  %s rows %d",table.name,table.rows))
        for flag in asset.Table_Flag {
            if flag in table.flags {serial.text_write_raw(&w,fmt.tprintf(" %v",flag))}
        }
        if table.key>=0 {serial.text_write_raw(&w,fmt.tprintf(" key %s",table.columns[table.key].name))}
        serial.write_u8(&w,'\n')
        for column in table.columns {
            type:=a.schema.types[column.type]
            serial.text_write_raw(&w,fmt.tprintf("    %s: %s %v, %d bytes",column.name==""?"(row)":column.name,type.name==""?"-":type.name,type.kind,column.size))
            if column.ref>=0 {serial.text_write_raw(&w,fmt.tprintf(", row of %s",a.tables[column.ref].name))}
            serial.write_u8(&w,'\n')
        }
    }
    print(&w)
    return 0
}

Asset_Listing :: struct {
    assets:[]Asset_List_File,
    broken:[]string,
    duplicates:[]Asset_List_Duplicate,
    missing:[]Asset_List_Missing,
}
Asset_List_File :: struct {id,kind:string,size:i64,dependency_count:u32,path:string}
Asset_List_Duplicate :: struct {id,first,second:string}
Asset_List_Missing :: struct {id,path:string}

@(private="file")
asset_id_string :: proc(id:base.Asset_Id) -> string {
    buffer:[32]u8
    return strings.clone(base.asset_id_format(id,buffer[:]),context.temp_allocator)
}

asset_listing :: proc(r:^asset.Registry,under:string) -> Asset_Listing {
    files:=make([dynamic]Asset_List_File,context.temp_allocator)
    broken:=make([dynamic]string,context.temp_allocator)
    duplicates:=make([dynamic]Asset_List_Duplicate,context.temp_allocator)
    missing:=make([dynamic]Asset_List_Missing,context.temp_allocator)
    for &file in r.files {
        if !path_under(file.path,under) {continue}
        switch file.state {
        case .Asset:
            buffer:[4]u8
            kind:=strings.clone(asset.fourcc_text(file.kind,&buffer),context.temp_allocator)
            append(&files,{asset_id_string(file.id),kind,file.size,file.dependency_count,file.path})
        case .Broken: append(&broken,file.path)
        case .Other:
        }
    }
    for entry in r.duplicates {
        first,second:=r.files[entry.first].path,r.files[entry.second].path
        if path_under(first,under) || path_under(second,under) {
            append(&duplicates,{asset_id_string(entry.id),first,second})
        }
    }
    entries:=make([dynamic]asset.Registry_Missing,context.temp_allocator)
    asset.registry_missing(r,&entries)
    for entry in entries {
        path:=r.files[entry.file].path
        if path_under(path,under) {append(&missing,{asset_id_string(entry.id),path})}
    }
    return {files[:],broken[:],duplicates[:],missing[:]}
}

asset_ls :: proc(_:string,args:[]string) -> int {
    folder,cache:="",""
    as_json:=false
    for i:=0;i<len(args);i+=1 {
        switch {
        case args[i]=="--cache" && i+1<len(args): i+=1;cache=args[i]
        case args[i]=="--json": as_json=true
        case !positional(args[i]): return unknown("ls",args[i])
        case folder=="": folder=args[i]
        case: return misuse("ls")
        }
    }
    if folder=="" {return misuse("ls")}
    root,under:=assets_root_of(folder)
    r:asset.Registry
    asset.registry_init(&r,root,cache)
    defer asset.registry_destroy(&r)
    if error:=asset.registry_scan(&r);error!=.None {return failed("ls",folder,asset.error_text(error))}
    listed:=asset_listing(&r,under)
    if as_json {
        data,error:=json.marshal(listed,allocator=context.temp_allocator)
        if error!=nil {return failed("ls",folder,"could not encode the listing: %v",error)}
        fmt.println(string(data))
    } else {
        w:serial.Writer
        serial.writer_init(&w,0,context.temp_allocator)
        for file in listed.assets {
            serial.text_write_raw(&w,fmt.tprintf("%s %s %d %d %s\n",
                file.id,file.kind,file.size,file.dependency_count,file.path))
        }
        for path in listed.broken {serial.text_write_raw(&w,fmt.tprintf("! broken %s\n",path))}
        for entry in listed.duplicates {
            serial.text_write_raw(&w,fmt.tprintf("! duplicate %s %s %s\n",entry.id,entry.first,entry.second))
        }
        for entry in listed.missing {
            serial.text_write_raw(&w,fmt.tprintf("! missing %s %s\n",entry.id,entry.path))
        }
        print(&w)
    }
    return int(len(listed.broken)+len(listed.duplicates)+len(listed.missing)>0)
}

asset_deps :: proc(_:string,args:[]string) -> int {
    file,folder:="",""
    all,users:=false,false
    for i:=0;i<len(args);i+=1 {
        switch {
        case args[i]=="--root" && i+1<len(args): i+=1;folder=args[i]
        case args[i]=="--all": all=true
        case args[i]=="--users": users=true
        case !positional(args[i]): return unknown("deps",args[i])
        case file=="": file=args[i]
        case: return misuse("deps")
        }
    }
    if file=="" || (all || users) && folder=="" || all && users {return misuse("deps")}
    a:asset.Asset
    if error:=asset.asset_load(&a,file);error!=.None {return failed("deps",file,asset.file_error_text(error,file))}
    w:serial.Writer;serial.writer_init(&w)
    if folder=="" {
        for id in a.dependencies {write_id(&w,id);serial.write_u8(&w,'\n')}
        print(&w)
        return 0
    }
    r:asset.Registry
    asset.registry_init(&r,folder)
    if error:=asset.registry_scan(&r);error!=.None {return failed("deps",folder,asset.error_text(error))}
    id:=a.blob.header.id
    missing:=0
    switch {
    case users:
        for at in asset.registry_dependents(&r,id) {write_id(&w,r.files[at].id);serial.text_write_raw(&w,fmt.tprintf(" %s\n",r.files[at].path))}
    case all:
        if _,known:=asset.registry_find(&r,id);!known {return failed("deps",file,"is not in %s",folder)}
        found:[dynamic]u32
        asset.registry_closure(&r,id,&found)
        for at in found {write_id(&w,r.files[at].id);serial.text_write_raw(&w,fmt.tprintf(" %s\n",r.files[at].path))}
    case:
        for dependency in a.dependencies {
            write_id(&w,dependency)
            if target,known:=asset.registry_find(&r,dependency);known {serial.text_write_raw(&w,fmt.tprintf(" %s\n",target.path))}
            else {missing+=1;serial.text_write_raw(&w," MISSING\n")}
        }
    }
    print(&w)
    return missing==0?0:1
}

// Everything that can be checked of a file without knowing who will use it:
// the rules of its kind (asset.verify), then what the editor checks of a
// value against its schema and the sample rate the mixer plays.
@(private)
verify :: proc(path:string,types:^asset.Types,registry:^asset.Registry=nil) -> string {
    a:asset.Asset
    if error:=asset.asset_load(&a,path);error!=.None {return asset.file_error_text(error,path,types)}
    defer asset.asset_close(&a)
    if reason:=asset.verify(&a,types,path,registry=registry);reason!="" {return reason}
    for table in a.tables {
        for column in table.columns {
            if !schema_limits(&a.schema,column.type) {continue}
            for row in 0..<table.rows {
                path:=fmt.tprintf("%s[%d]",table.name,row)
                if message,ok:=api.value_check(&a.schema,column.type,column.data[row*column.size:][:column.size],path,context.temp_allocator);!ok {return fmt.tprintf("a value outside its schema: %s",message)}
            }
        }
    }
    if a.blob.header.kind==asset.KIND_SOUND {
        view,_:=asset.sound_view(&a,types)
        if view.info.encoding==.Lossless && view.info.sample_rate!=audio.MIXER_RATE {return fmt.tprintf("sound: coded at %d Hz, not the %d Hz the mixer plays: import its source again with mirai import",view.info.sample_rate,audio.MIXER_RATE)}
    }
    return ""
}

// Whether a value of the type can be outside its schema: integers alone, as
// the bytes of an image are, take any value.
@(private="file")
schema_limits :: proc(s:^serial.Schema,type:serial.Type_Index) -> bool {
    info:=serial.schema_type(s,type)
    #partial switch info.kind {
    case .Bool,.Int,.Uint,.Entity,.Entity_Id,.Asset: return false
    case .Array: return schema_limits(s,info.elem)
    }
    return true
}

// The scenes that pass are then checked by mirai scene check against the game
// of their project: whether their documents write them back, and the
// components they store otherwise than the game reads them.
asset_verify :: proc(root:string,args:[]string) -> int {
    if code:=positionals("verify",args);code!=0 {return code}
    if len(args)==0 {return misuse("verify")}
    types:asset.Types
    asset.types_init(&types)
    bad:=0
    scenes:=make([dynamic]string,context.temp_allocator)
    for path in args {
        if reason:=verify(path,&types);reason!="" {
            bad+=1
            fmt.printfln("FAIL %s: %s",path,reason)
        } else {
            fmt.printfln("ok %s",path)
            if asset.scene_path_kind(path)!=0 {append(&scenes,path)}
        }
    }
    if len(scenes)>0 {
        code,out,errors,problem:=author_files(root,"scene","check",scenes[:],true)
        if problem!="" {
            fmt.printfln("note: the components of the scenes were not checked against a game: %s",problem)
        } else {
            fmt.print(out)
            fmt.eprint(errors)
            if code!=0 {bad+=1}
        }
    }
    return bad==0?0:1
}

// The projects a file may be of, the likeliest first: the one it is in, the
// one the current folder is in and, when neither is, those of the folders
// under the current one (a checkout of the engine holds several).
@(private="file")
file_projects :: proc(file:string) -> []string {
    found:=make([dynamic]string,context.temp_allocator)
    add :: proc(found:^[dynamic]string,folder:string) {
        if folder!="" && !slice.contains(found[:],folder) {append(found,folder)}
    }
    add(&found,project_of(os.dir(project.path_absolute(file,context.temp_allocator))))
    here,_:=os.get_working_directory(context.temp_allocator)
    add(&found,project_of(here))
    if len(found)>0 {return found[:]}
    for pattern in ([]string{"*/"+project.PROJECT_FILE,"*/*/"+project.PROJECT_FILE}) {
        matches,_:=filepath.glob(join(here,pattern),context.temp_allocator)
        for match in matches {add(&found,project.path_absolute(os.dir(match),context.temp_allocator))}
    }
    return found[:]
}

// Runs the author program of the engine on files of a kind of document
// ("scene" or "ui") against the projects they may be of, and gives what it
// printed. Without build the engine is never built: git does not wait on a
// build to show a diff. problem: why the program did not run.
@(private="file")
author_files :: proc(root,kind,verb:string,files:[]string,build_engine:bool) -> (code:int,out,errors,problem:string) {
    projects:=file_projects(files[0])
    if len(projects)==0 {return 1,"","",fmt.tprintf("%s is in no project, and the current folder has none in it or above it: run it from the folder of the project",files[0])}
    mode:=build.engine_mode_resolve(root,.Dev)
    if build_engine && author_engine(root,"asset",mode)!=0 {return 1,"","","the engine did not build"}
    program:=build.engine_paths(root,mode,context.temp_allocator).author_program
    if !os.is_file(program) {return 1,"","",fmt.tprintf("the engine is not built, and its author program reads %s documents: mirai build engine builds it",kind)}
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,program)
    for folder in projects {append(&command,"--project",folder)}
    append(&command,"--engine",root,kind,verb)
    append(&command,..files)
    state,stdout,stderr,error:=subprocess.exec({command=command[:]},context.temp_allocator)
    if error!=nil {return 1,"","",fmt.tprintf("%s could not run",program)}
    return state.exit_code,string(stdout),string(stderr),""
}

asset_dump :: proc(root:string,args:[]string) -> int {
    file:=""
    options:asset.Text_Options
    for arg in args {
        switch {
        case arg=="--schema": options.schema=true
        case !positional(arg): return unknown("dump",arg)
        case file=="": file=arg
        case: return misuse("dump")
        }
    }
    if file=="" {return misuse("dump")}
    doc:asset.Document
    if !load("dump",file,&doc) {return 1}
    if kind,authored:=authored_kind(doc.kind);authored {
        if options.schema {return failed("dump",file,"a %s is dumped as its document, which has no schema: mirai asset info lists its tables",kind)}
        code,out,errors,problem:=author_files(root,kind,"read",{file},true)
        switch {
        case problem=="" && code==0:
            fmt.print(out)
            return 0
        case problem!="":
            return failed("dump",file,problem)
        }
        fmt.eprint(errors)
        return 1
    }
    w:serial.Writer;serial.writer_init(&w)
    if error:=asset.document_text_write(&doc,&w,options);error!=.None {return failed("dump",file,asset.error_text(error))}
    fmt.println(serial.json_compact_in_place(serial.writer_bytes(&w)))
    return 0
}

asset_get :: proc(_:string,args:[]string) -> int {
    if code:=positionals("get",args);code!=0 {return code}
    if len(args)!=2 {return misuse("get")}
    doc:asset.Document
    if !load("get",args[0],&doc) {return 1}
    location,error:=asset.document_locate(&doc,args[1])
    if error!=.None {return failed("get",args[0],"%s: %s (column %d)",args[1],locate_text(location,error),location.at+1)}
    w:serial.Writer;serial.writer_init(&w)
    switch {
    case location.row<0: asset.document_rows_write(&doc,&w,location.table,0)
    case location.column<0: asset.document_row_write(&doc,&w,location.table,location.row)
    case location.bit>=0: serial.text_write_raw(&w,location.bytes[location.bit>>3]&(1<<uint(location.bit&7))!=0?"true":"false")
    case: serial.text_write(&w,&doc.schema,location.type,location.bytes,.Line,0,location.is_text)
    }
    fmt.println(serial.json_compact_in_place(serial.writer_bytes(&w)))
    return 0
}

// A value typed in a shell: text, enum members and ids need no quotes.
@(private="file")
value_json :: proc(doc:^asset.Document,location:asset.Location,value:string) -> string {
    if len(value)>0 && (value[0]=='"' || value[0]=='[' || value[0]=='{') {return value}
    quote:=location.is_text
    #partial switch doc.schema.types[location.type].kind {
    case .Enum: quote=len(value)==0 || !(value[0]=='-' || value[0]>='0' && value[0]<='9')
    case .Asset: quote=true
    case .Entity,.Entity_Id: quote=strings.has_prefix(value,"0x") || strings.has_prefix(value,"0X")
    }
    if !quote {return value}
    w:serial.Writer;serial.writer_init(&w)
    serial.text_write_string(&w,value)
    return string(serial.writer_bytes(&w))
}

@(private)
Asset_Writer :: struct {root:string,lock:workspace.Lock}

@(private)
asset_writer :: proc(command,file:string,writers:^[dynamic]Asset_Writer=nil) -> (workspace.Lock,bool) {
    owner:=project_of(os.dir(file),context.temp_allocator)
    if owner=="" {return {},true}
    if writers!=nil {
        for writer in writers^ {if project.path_same(owner,writer.root) {return {},true}}
    }
    if _,open:=session_find(owner);open {
        failed(command,file,"an editor owns %s. Use RPC asset.delete, scene.write or author.apply, or close the session",owner)
        return {},false
    }
    lock,taken,holder,_:=workspace.lock_take(workspace.writer_path(owner),fmt.tprintf("mirai asset %s pid %d",command,os.get_pid()))
    if !taken {
        failed(command,file,"cannot take the workspace lock in %s (%s)",owner,holder)
        return {},false
    }
    if writers!=nil {
        if _,err:=append(writers,Asset_Writer{owner,lock});err!=nil {
            workspace.lock_release(&lock)
            failed(command,file,"cannot allocate the workspace lock list")
            return {},false
        }
        return {},true
    }
    return lock,true
}

asset_set :: proc(_:string,args:[]string) -> int {
    if code:=positionals("set",args);code!=0 {return code}
    if len(args)<2 {return misuse("set")}
    writer,taken:=asset_writer("set",args[0])
    if !taken {return 1}
    defer workspace.lock_release(&writer)
    doc:asset.Document
    if !load("set",args[0],&doc) {return 1}
    defer asset.document_destroy(&doc)
    for assignment in args[1:] {
        equals:=strings.index_byte(assignment,'=')
        if equals<=0 {return failed("set",args[0],"%s: expected <path>=<value>",assignment)}
        path,value:=assignment[:equals],assignment[equals+1:]
        location,error:=asset.document_locate(&doc,path)
        if error!=.None {return failed("set",args[0],"%s: %s (column %d)",path,locate_text(location,error),location.at+1)}
        if location.row<0 || location.column<0 {return failed("set",args[0],"%s: the path names a table or a row; set changes values inside a column",path)}
        if location.bit>=0 {
            switch value {
            case "true": location.bytes[location.bit>>3]|=1<<uint(location.bit&7)
            case "false": location.bytes[location.bit>>3]&~=1<<uint(location.bit&7)
            case: return failed("set",args[0],"%s: expected true or false",path)
            }
            continue
        }
        text:=value_json(&doc,location,value)
        reader:serial.Text_Reader
        serial.text_reader_init(&reader,text)
        if serial.text_read(&reader,&doc.schema,location.type,location.bytes,location.is_text) {serial.text_end(&reader)}
        if reader.error.code!=.None {return failed("set",args[0],"%s: %s in '%s' (column %d)",path,serial.text_error_words(reader.error.code),text,reader.error.offset+1)}
    }
    if error:=asset.document_save(&doc,args[0]);error!=.None {return failed("set",args[0],asset.error_text(error))}
    return 0
}

asset_rm :: proc(_:string,args:[]string) -> int {
    if code:=positionals("rm",args);code!=0 {return code}
    if len(args)<1 || len(args)>2 {return misuse("rm")}
    writer,taken:=asset_writer("rm",args[0])
    if !taken {return 1}
    defer workspace.lock_release(&writer)
    file:=args[0]
    if len(args)==1 {return asset_rm_file(file)}
    path:=args[1]
    doc:asset.Document
    if !load("rm",file,&doc) {return 1}
    defer asset.document_destroy(&doc)
    location,error:=asset.document_locate(&doc,path)
    if error!=.None {return failed("rm",file,"%s: %s",path,locate_text(location,error))}
    if location.row<0 || !strings.contains_rune(path,'[') || strings.index_byte(path,']')!=len(path)-1 {
        return failed("rm",file,"%s: name one row as table[row] or table[@key]",path)
    }
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    bytes:[]u8
    changed:asset.Error
    if asset.scene_kind(doc.kind) {
        bytes,changed=asset_rm_scene_row(&doc,&types,location)
    } else {
        changed=asset.document_row_remove(&doc,location.table,location.row)
        if changed==.None {bytes,changed=asset.document_bytes(&doc,context.temp_allocator)}
    }
    if changed!=.None {return failed("rm",file,"%s: %s",path,asset.error_text(changed))}
    a:asset.Asset
    if open:=asset.asset_open(&a,bytes,context.temp_allocator);open!=.None {return failed("rm",file,asset.error_text(open))}
    defer asset.asset_close(&a)
    if problem:=asset.verify(&a,&types,"");problem!="" {return failed("rm",file,"%s: %s",path,problem)}
    if serial.file_write_atomic(file,bytes)!=.None {return failed("rm",file,"could not be written")}
    return 0
}

@(private="file")
asset_rm_scene_row :: proc(doc:^asset.Document,types:^asset.Types,location:asset.Location) -> (bytes:[]u8,error:asset.Error) {
    name:=strings.clone(doc.tables[location.table].name,context.temp_allocator)
    scene:asset.Scene
    asset.scene_from_document(&scene,types,doc) or_return
    defer asset.scene_destroy(&scene)
    if name==asset.TABLE_ENTITIES {
        ids:=[1]base.Entity_Id{asset.scene_entity(&scene,location.row).id}
        asset.scene_entities_remove(&scene,ids[:]) or_return
    } else {
        table,component:=asset.scene_component(&scene,name)
        if !component {return nil,.Invalid}
        row:=mem.slice_data_cast([]u32,scene.doc.tables[table].columns[0].data)[location.row]
        entity:=asset.scene_entity(&scene,int(row)).id
        if !asset.scene_component_remove(&scene,table,entity) {return nil,.Invalid}
        if asset.scene_entity_instance(&scene,entity)!=0 {
            asset.scene_override_add(&scene,entity,base.name_hash(name),"",.Removed) or_return
        }
    }
    return asset.scene_bytes(&scene,context.temp_allocator)
}

@(private="file")
asset_rm_file :: proc(file:string) -> int {
    a:asset.Asset
    if error:=asset.asset_load_front(&a,file);error!=.None {return failed("rm",file,asset.file_error_text(error,file))}
    id:=a.blob.header.id
    asset.asset_close(&a)
    root,_:=assets_root_of(os.dir(project.path_absolute(file,context.temp_allocator)))
    r:asset.Registry
    asset.registry_init(&r,root)
    defer asset.registry_destroy(&r)
    if error:=asset.registry_scan(&r);error!=.None {return failed("rm",file,asset.file_error_text(error,file))}
    for at in asset.registry_dependents(&r,id) {
        dependent:=r.files[at].path
        full:=asset.registry_file_path(&r,dependent,context.temp_allocator)
        if !project.path_same(project.path_absolute(file),project.path_absolute(full)) {
            return failed("rm",file,"referenced by %s",dependent)
        }
    }
    if error:=os.remove(file);error!=nil {return failed("rm",file,"could not be removed: %v",error)}
    return 0
}

asset_diff :: proc(_:string,args:[]string) -> int {
    if code:=positionals("diff",args);code!=0 {return code}
    if len(args)!=2 {return misuse("diff")}
    a,b:asset.Document
    if !load("diff",args[0],&a) || !load("diff",args[1],&b) {return 2}
    w:serial.Writer;serial.writer_init(&w)
    count,error:=asset.document_diff(&a,&b,&w)
    if error!=.None {fmt.eprintfln("mirai asset diff: %v",error);return 2}
    print(&w)
    return count==0?0:1
}

// The kinds whose text is the document of mirai scene and mirai ui, by the
// name of that command.
@(private="file")
authored_kind :: proc(kind:asset.Fourcc) -> (name:string,authored:bool) {
    switch kind {
    case asset.KIND_SCENE,asset.KIND_PREFAB: return "scene",true
    case asset.KIND_UI:    return "ui",true
    }
    return "",false
}

@(private="file")
authored_refusal :: proc(kind:string) -> string {
    return fmt.tprintf("a %s is not edited as tables: mirai %s read <asset> --out <file> gives its document, and mirai %s write <asset> <file> writes it back",kind,kind,kind)
}

MANIFEST :: "asset.json"

asset_unpack :: proc(_:string,args:[]string) -> int {
    if code:=positionals("unpack",args);code!=0 {return code}
    if len(args)!=2 {return misuse("unpack")}
    doc:asset.Document
    if !load("unpack",args[0],&doc) {return 1}
    if kind,authored:=authored_kind(doc.kind);authored {return failed("unpack",args[0],authored_refusal(kind))}
    if os.make_directory_all(args[1])!=nil {return failed("unpack",args[1],"the folder could not be created")}
    w:serial.Writer;serial.writer_init(&w)
    if error:=asset.document_text_write(&doc,&w,{schema=true,bulk=.Files});error!=.None {return failed("unpack",args[0],asset.error_text(error))}
    if serial.file_write_atomic(join(args[1],MANIFEST),serial.writer_bytes(&w))!=.None {return failed("unpack",join(args[1],MANIFEST),"could not be written")}
    for table in doc.tables {
        if .Bulk not_in table.flags {continue}
        for column in table.columns {
            target:=join(args[1],asset.bulk_file_name(table.name,column.name))
            if serial.file_write_atomic(target,column.data)!=.None {return failed("unpack",target,"could not be written")}
        }
    }
    return 0
}

asset_pack :: proc(_:string,args:[]string) -> int {
    if code:=positionals("pack",args);code!=0 {return code}
    if len(args)!=2 {return misuse("pack")}
    writer,taken:=asset_writer("pack",args[1])
    if !taken {return 1}
    defer workspace.lock_release(&writer)
    manifest:=join(args[0],MANIFEST)
    text,read_error:=serial.file_read(manifest)
    if read_error!=.None {return failed("pack",manifest,read_error==.Not_Found?"does not exist":"could not be read")}
    folder:=args[0]
    loader:=asset.Bulk_Loader{proc(user:rawptr,name:string,allocator:mem.Allocator) -> ([]u8,bool) {
        // A name, never a path: a manifest reads nothing outside its folder.
        if name=="" || name[0]=='.' || strings.contains_any(name,"/\\:") {return nil,false}
        data,error:=serial.file_read(join((^string)(user)^,name),allocator)
        return data,error==.None
    },&folder}
    doc:asset.Document
    problem,ok:=asset.document_text_read(&doc,string(text),loader)
    if !ok {
        line,column:=serial.text_position(string(text),problem.offset)
        reason:=problem.code!=.None?serial.text_error_words(problem.code):rule_text(problem.rule)
        fmt.eprintfln("mirai asset pack: %s:%d:%d: %s",manifest,line,column,reason)
        return 1
    }
    if kind,authored:=authored_kind(doc.kind);authored {return failed("pack",manifest,authored_refusal(kind))}
    if error:=asset.document_save(&doc,args[1]);error!=.None {return failed("pack",args[1],asset.error_text(error))}
    return 0
}

@(private="file")
// The assets folder of a project that folder is in, or folder itself outside one, and the
// path of folder under it with '/' ("" for the whole root).
assets_root_of :: proc(folder:string) -> (root,under:string) {
    absolute:=project.path_absolute(folder,context.temp_allocator)
    names:=project.FOLDER_NAMES
    for at:=absolute;;at=os.dir(at) {
        if os.base(at)==names[.Assets] {
            rest,_:=strings.replace_all(strings.trim_left(absolute[len(at):],"/\\"),"\\","/",context.temp_allocator)
            return at,rest
        }
        if os.dir(at)==at || os.dir(at)=="" {return folder,""}
    }
}

// Whether a path of a registry is under the folder under ("" is the whole root).
path_under :: proc(path,under:string) -> bool {
    return under=="" || path==under || strings.has_prefix(path,under) && len(path)>len(under) && path[len(under)]=='/'
}

Asset_Audit :: struct {
    root:string,
    total_files:int,
    total_bytes:i64,
    by_kind:[]Asset_Audit_Kind,
    largest:[]Asset_Audit_Entry,
    unreferenced:Asset_Audit_Group,
    unreferenced_roots_count:int,
    unreferenced_roots_bytes:i64,
    uncompressed_textures:Asset_Audit_Group,
    non_streamable_textures:Asset_Audit_Group,
    duplicate_textures:Asset_Audit_Duplicates,
}

Asset_Audit_Kind :: struct {
    kind:string,
    count:int,
    bytes:i64,
}

Asset_Audit_Texture :: struct {
    width:u32,
    height:u32,
    format:string,
    mips:u32,
    layers:u32,
    streamable:bool,
}

Asset_Audit_Entry :: struct {
    path:string,
    kind:string,
    bytes:i64,
    texture:Maybe(Asset_Audit_Texture) `json:"texture,omitempty"`,
}

Asset_Audit_Group :: struct {
    count:int,
    bytes:i64,
    items:[]Asset_Audit_Entry,
}

Asset_Audit_Duplicate_Group :: struct {
    width:u32,
    height:u32,
    format:string,
    count:int,
    wasted_bytes:i64,
    paths:[]string,
}

Asset_Audit_Duplicates :: struct {
    groups:int,
    redundant_files:int,
    wasted_bytes:i64,
    items:[]Asset_Audit_Duplicate_Group,
}

@(private="file")
Texture_Payload_Key :: struct {
    width,height,layers:u32,
    format:asset.Texture_Format,
    flags:asset.Texture_Flags,
    hash:[2]u64,
}

@(private="file")
AUDIT_LARGE_TEXTURE_MIN :: u32(512)

@(private="file")
asset_kind_name :: proc(kind:asset.Fourcc,allocator:=context.temp_allocator) -> string {
    if known,found:=asset.kind_info(kind);found {return known.name}
    buffer:[4]u8
    return strings.clone(strings.trim_right(asset.fourcc_text(kind,&buffer)," "),allocator)
}

@(private="file")
texture_format_name :: proc(format:asset.Texture_Format,flags:asset.Texture_Flags) -> string {
    srgb:=.Srgb in flags
    switch format {
    case .RGBA8:   return srgb?"RGBA8_sRGB":"RGBA8"
    case .BC1:     return srgb?"BC1_sRGB":"BC1"
    case .BC5:     return "BC5"
    case .BC7:     return srgb?"BC7_sRGB":"BC7"
    case .RGBA16:  return "RGBA16"
    case .RGBA16F: return "RGBA16F"
    case .BC6H:    return "BC6H"
    case .R8:      return "R8"
    }
    return "unknown"
}

@(private="file")
texture_streamable :: proc(info:^asset.Texture_Info,mips:[]asset.Texture_Mip) -> bool {
    if info.layers>1 || .Cube in info.flags || len(mips)<=1 {return false}
    tail:=mips[len(mips)-1]
    return max(tail.width,tail.height)<=asset.TEXTURE_TAIL
}

@(private="file")
texture_uncompressed_budget :: proc(format:asset.Texture_Format) -> bool {
    #partial switch format {
    case .RGBA8,.RGBA16,.RGBA16F: return true
    }
    return false
}

@(private="file")
audit_root_kind :: proc(kind:asset.Fourcc) -> bool {
    switch kind {
    case asset.KIND_SCENE,asset.KIND_PREFAB,asset.KIND_UI,asset.KIND_RECORDS,asset.KIND_STRINGS:
        return true
    }
    return false
}

@(private="file")
audit_root_of :: proc(folder:string) -> (root,under:string) {
    absolute:=project.path_absolute(folder,context.temp_allocator)
    if os.is_file(project.path(absolute,project.PROJECT_FILE,allocator=context.temp_allocator)) {
        assets:=project.folder_path(absolute,.Assets,context.temp_allocator)
        if os.is_dir(assets) {return assets,""}
    }
    return assets_root_of(folder)
}

@(private="file")
parse_non_negative_int :: proc(command,flag,value:string) -> (number:int,ok:bool) {
    parsed:bool
    number,parsed=strconv.parse_int(value,10)
    if !parsed || number<0 {
        fmt.eprintfln("mirai asset %s: %s needs a non-negative integer, not '%s'",command,flag,value)
        return 0,false
    }
    return number,true
}

@(private="file")
audit_inspect_texture :: proc(full:string,types:^asset.Types,decoder:^asset.Decoder) -> (info:Asset_Audit_Texture,format:asset.Texture_Format,key:Texture_Payload_Key,has_info,has_key:bool) {
    a:asset.Asset
    if asset.asset_load(&a,full,context.allocator,decoder=decoder)!=.None {return}
    defer asset.asset_close(&a)
    view,open_err:=asset.texture_open(&a,types)
    if open_err!=.None {return}
    t:=view.info
    format=t.format
    info={
        width=t.width,
        height=t.height,
        format=texture_format_name(t.format,t.flags),
        mips=t.mip_count,
        layers=t.layers,
        streamable=texture_streamable(t,view.mips),
    }
    has_info=true
    if asset.texture_decode(&a,types,&view,0,1)==.None {
        mip0:=asset.texture_mip(view,0)
        if len(mip0)>0 {
            key={
                width=t.width,
                height=t.height,
                layers=t.layers,
                format=t.format,
                flags=t.flags-{.Fields},
                hash=base.hash128(mip0),
            }
            has_key=true
        }
    }
    return
}

@(private="file")
audit_entry_less :: proc(a,b:Asset_Audit_Entry) -> bool {
    if a.bytes!=b.bytes {return a.bytes>b.bytes}
    return a.path<b.path
}

@(private="file")
audit_top_group :: proc(items:[]Asset_Audit_Entry,top:int,allocator:mem.Allocator) -> Asset_Audit_Group {
    total:i64
    for item in items {total+=item.bytes}
    slice.sort_by(items,audit_entry_less)
    kept:=min(top,len(items))
    out:=make([]Asset_Audit_Entry,kept,allocator)
    copy(out,items[:kept])
    return {count=len(items),bytes=total,items=out}
}

asset_audit_build :: proc(r:^asset.Registry,under:string,top:int,allocator:=context.temp_allocator) -> Asset_Audit {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    decoder:asset.Decoder
    has_decoder:=asset.decoder_init(&decoder)==.None
    defer if has_decoder {asset.decoder_destroy(&decoder)}

    all:=make([dynamic]Asset_Audit_Entry,context.allocator)
    defer delete(all)
    unreferenced:=make([dynamic]Asset_Audit_Entry,context.allocator)
    defer delete(unreferenced)
    uncompressed:=make([dynamic]Asset_Audit_Entry,context.allocator)
    defer delete(uncompressed)
    non_streamable:=make([dynamic]Asset_Audit_Entry,context.allocator)
    defer delete(non_streamable)
    by_kind_map:=make(map[asset.Fourcc]Asset_Audit_Kind,context.allocator)
    defer delete(by_kind_map)
    dup_map:=make(map[Texture_Payload_Key][dynamic]int,context.allocator)
    defer {
        for _,group in dup_map {delete(group)}
        delete(dup_map)
    }

    total_bytes:i64
    unreferenced_roots_count:int
    unreferenced_roots_bytes:i64
    for &file in r.files {
        if file.state!=.Asset || !path_under(file.path,under) {continue}
        kind_name:=asset_kind_name(file.kind,allocator)
        entry:=Asset_Audit_Entry{
            path=strings.clone(file.path,allocator),
            kind=kind_name,
            bytes=file.size,
        }
        total_bytes+=file.size

        summary:=by_kind_map[file.kind]
        summary.kind=kind_name
        summary.count+=1
        summary.bytes+=file.size
        by_kind_map[file.kind]=summary

        if file.kind==asset.KIND_TEXTURE {
            full:=asset.registry_file_path(r,file.path,context.temp_allocator)
            tex_info,raw_format,key,has_info,has_key:=audit_inspect_texture(full,&types,&decoder if has_decoder else nil)
            if has_info {
                entry.texture=tex_info
                side:=max(tex_info.width,tex_info.height)
                if texture_uncompressed_budget(raw_format) && side>asset.TEXTURE_TAIL {
                    append(&uncompressed,entry)
                }
                if side>=AUDIT_LARGE_TEXTURE_MIN && !tex_info.streamable {
                    append(&non_streamable,entry)
                }
            }
            if has_key {
                group:=&dup_map[key]
                if group==nil {
                    dup_map[key]=make([dynamic]int,context.allocator)
                    group=&dup_map[key]
                }
                append(group,len(all))
            }
        }

        append(&all,entry)

        has_dependent:=false
        for dep in asset.registry_dependents(r,file.id) {
            if r.files[dep].path!=file.path {has_dependent=true;break}
        }
        if !has_dependent {
            if audit_root_kind(file.kind) {
                unreferenced_roots_count+=1
                unreferenced_roots_bytes+=file.size
            } else {
                append(&unreferenced,entry)
            }
        }
    }

    kinds:=make([]Asset_Audit_Kind,len(by_kind_map),allocator)
    kind_at:=0
    for _,summary in by_kind_map {kinds[kind_at]=summary;kind_at+=1}
    slice.sort_by(kinds,proc(a,b:Asset_Audit_Kind) -> bool {
        if a.bytes!=b.bytes {return a.bytes>b.bytes}
        return a.kind<b.kind
    })

    dup_groups:=make([dynamic]Asset_Audit_Duplicate_Group,context.allocator)
    defer delete(dup_groups)
    dup_redundant:=0
    dup_wasted:i64
    for _,indices in dup_map {
        if len(indices)<2 {continue}
        paths:=make([]string,len(indices),allocator)
        sum_bytes:i64
        min_bytes:=all[indices[0]].bytes
        for idx,i in indices {
            paths[i]=all[idx].path
            sum_bytes+=all[idx].bytes
            if all[idx].bytes<min_bytes {min_bytes=all[idx].bytes}
        }
        slice.sort(paths)
        wasted:=sum_bytes-min_bytes
        first_tex,has_tex:=all[indices[0]].texture.?
        append(&dup_groups,Asset_Audit_Duplicate_Group{
            width=has_tex?first_tex.width:0,
            height=has_tex?first_tex.height:0,
            format=has_tex?first_tex.format:"",
            count=len(indices),
            wasted_bytes=wasted,
            paths=paths,
        })
        dup_redundant+=len(indices)-1
        dup_wasted+=wasted
    }
    slice.sort_by(dup_groups[:],proc(a,b:Asset_Audit_Duplicate_Group) -> bool {
        if a.wasted_bytes!=b.wasted_bytes {return a.wasted_bytes>b.wasted_bytes}
        return a.paths[0]<b.paths[0]
    })
    kept_dups:=min(top,len(dup_groups))
    dup_items:=make([]Asset_Audit_Duplicate_Group,kept_dups,allocator)
    copy(dup_items,dup_groups[:kept_dups])

    largest_group:=audit_top_group(all[:],top,allocator)

    root_label:=r.root
    if under!="" {root_label=fmt.tprintf("%s/%s",r.root,under)}
    return {
        root=strings.clone(root_label,allocator),
        total_files=len(all),
        total_bytes=total_bytes,
        by_kind=kinds,
        largest=largest_group.items,
        unreferenced=audit_top_group(unreferenced[:],top,allocator),
        unreferenced_roots_count=unreferenced_roots_count,
        unreferenced_roots_bytes=unreferenced_roots_bytes,
        uncompressed_textures=audit_top_group(uncompressed[:],top,allocator),
        non_streamable_textures=audit_top_group(non_streamable[:],top,allocator),
        duplicate_textures={
            groups=len(dup_groups),
            redundant_files=dup_redundant,
            wasted_bytes=dup_wasted,
            items=dup_items,
        },
    }
}

@(private="file")
format_bytes :: proc(bytes:i64) -> string {
    switch {
    case bytes>=1<<30: return fmt.tprintf("%.1f GiB",f64(bytes)/f64(1<<30))
    case bytes>=1<<20: return fmt.tprintf("%.1f MiB",f64(bytes)/f64(1<<20))
    case bytes>=1<<10: return fmt.tprintf("%.1f KiB",f64(bytes)/f64(1<<10))
    }
    return fmt.tprintf("%d B",bytes)
}

@(private="file")
write_audit_entry :: proc(w:^serial.Writer,indent:string,entry:Asset_Audit_Entry,show_kind:bool) {
    serial.text_write_raw(w,fmt.tprintf("%s%10s  ",indent,format_bytes(entry.bytes)))
    if show_kind {serial.text_write_raw(w,fmt.tprintf("%-10s  ",entry.kind))}
    serial.text_write_raw(w,entry.path)
    if t,ok:=entry.texture.?;ok {
        serial.text_write_raw(w,fmt.tprintf(" (%dx%d %s, %d mips, %s)",t.width,t.height,t.format,t.mips,t.streamable?"streamable":"non-streamable"))
    }
    serial.write_u8(w,'\n')
}

asset_audit_format :: proc(audit:Asset_Audit,top:int,w:^serial.Writer) {
    serial.text_write_raw(w,fmt.tprintf("Audit: %s (%d assets, %s)\n",audit.root,audit.total_files,format_bytes(audit.total_bytes)))

    serial.text_write_raw(w,"\nBy kind:\n")
    for summary in audit.by_kind {
        serial.text_write_raw(w,fmt.tprintf("  %-12s %6d files  %10s\n",summary.kind,summary.count,format_bytes(summary.bytes)))
    }

    serial.text_write_raw(w,fmt.tprintf("\nLargest assets (top %d):\n",top))
    for entry in audit.largest {write_audit_entry(w,"  ",entry,true)}

    serial.text_write_raw(w,fmt.tprintf("\nUnreferenced non-root assets: %d files, %s",audit.unreferenced.count,format_bytes(audit.unreferenced.bytes)))
    if audit.unreferenced_roots_count>0 {
        serial.text_write_raw(w,fmt.tprintf(" (%d root assets excluded, %s)",audit.unreferenced_roots_count,format_bytes(audit.unreferenced_roots_bytes)))
    }
    serial.write_u8(w,'\n')
    for entry in audit.unreferenced.items {write_audit_entry(w,"  ",entry,true)}

    serial.text_write_raw(w,"\nTexture budget:\n")
    serial.text_write_raw(w,fmt.tprintf("  Uncompressed >%dpx (RGBA8/RGBA16/RGBA16F): %d files, %s\n",asset.TEXTURE_TAIL,audit.uncompressed_textures.count,format_bytes(audit.uncompressed_textures.bytes)))
    for entry in audit.uncompressed_textures.items {write_audit_entry(w,"    ",entry,false)}
    serial.text_write_raw(w,fmt.tprintf("  Non-streamable >=%dpx: %d files, %s\n",AUDIT_LARGE_TEXTURE_MIN,audit.non_streamable_textures.count,format_bytes(audit.non_streamable_textures.bytes)))
    for entry in audit.non_streamable_textures.items {write_audit_entry(w,"    ",entry,false)}

    dups:=audit.duplicate_textures
    serial.text_write_raw(w,fmt.tprintf("\nDuplicate texture payloads: %d groups, %d redundant files, %s wasted\n",dups.groups,dups.redundant_files,format_bytes(dups.wasted_bytes)))
    for group in dups.items {
        serial.text_write_raw(w,fmt.tprintf("  %10s wasted  %dx  %dx%d %s\n",format_bytes(group.wasted_bytes),group.count,group.width,group.height,group.format))
        for path in group.paths {serial.text_write_raw(w,fmt.tprintf("    %s\n",path))}
    }
}

Audit_Root :: struct {
    path:string,
    total_bytes,exclusive_bytes,shared_bytes:i64,
    asset_count:int,
}

@(private)
audit_roots :: proc(r:^asset.Registry,under:string,top:int) -> []Audit_Root {
    roots:=make([dynamic]Audit_Root,context.temp_allocator)
    closure:=make([dynamic]u32,context.temp_allocator)
    // 0 unseen, -1 shared, positive entries name the sole root (one-based).
    owner:=make([]int,len(r.files),context.temp_allocator)
    for &file,i in r.files {
        if file.state!=.Asset || !audit_root_kind(file.kind) {continue}
        asset.registry_closure(r,file.id,&closure)
        append(&closure,u32(i))
        row:=Audit_Root{path=file.path,asset_count=len(closure)}
        for index in closure {
            size:=r.files[index].size
            row.total_bytes+=size
            if owner[index]==0 {
                owner[index]=len(roots)+1
                row.exclusive_bytes+=size
            } else if owner[index]>0 {
                roots[owner[index]-1].exclusive_bytes-=size
                owner[index]=-1
            }
        }
        append(&roots,row)
    }
    kept:=0
    for row in roots {
        if !path_under(row.path,under) {continue}
        roots[kept]=row
        roots[kept].shared_bytes=row.total_bytes-row.exclusive_bytes
        kept+=1
    }
    slice.sort_by(roots[:kept],proc(a,b:Audit_Root) -> bool {
        return a.total_bytes>b.total_bytes if a.total_bytes!=b.total_bytes else a.path<b.path
    })
    return roots[:min(top,kept)]
}

// One reverse breadth-first walk finds a shortest path for each root, even in cycles.
@(private)
audit_why :: proc(r:^asset.Registry,under:string,target:u32,top:int) -> [][]string {
    next:=make([]u32,len(r.files),context.temp_allocator)
    queue:=make([dynamic]u32,context.temp_allocator)
    chains:=make([dynamic][]string,context.temp_allocator)
    append(&queue,target)
    next[target]=target+1
    for head:=0;head<len(queue) && len(chains)<top;head+=1 {
        index:=queue[head]
        file:=&r.files[index]
        if audit_root_kind(file.kind) && path_under(file.path,under) {
            chain:=make([dynamic]string,context.temp_allocator)
            for at:=index;;at=next[at]-1 {
                append(&chain,r.files[at].path)
                if at==target {break}
            }
            append(&chains,chain[:])
        }
        for parent in asset.registry_dependents(r,file.id) {
            if next[parent]!=0 {continue}
            next[parent]=index+1
            append(&queue,parent)
        }
    }
    return chains[:]
}

@(private="file")
audit_json :: proc(folder:string,report:$T) -> int {
    data,error:=json.marshal(report,allocator=context.temp_allocator)
    if error!=nil {return failed("audit",folder,"could not encode the audit: %v",error)}
    fmt.println(string(data))
    return 0
}

asset_audit :: proc(_:string,args:[]string) -> int {
    folder:=""
    top:=10
    as_json,roots:=false,false
    why:=""
    for i:=0;i<len(args);i+=1 {
        switch {
        case args[i]=="--roots":
            if roots || why!="" {return misuse("audit")}
            roots=true
        case args[i]=="--why":
            if roots || why!="" || i+1>=len(args) || !positional(args[i+1]) || args[i+1]=="" {return misuse("audit")}
            i+=1
            why=args[i]
        case args[i]=="--top":
            if i+1>=len(args) {
                fmt.eprintln("mirai asset audit: --top needs a value")
                return misuse("audit")
            }
            i+=1
            ok:bool
            if top,ok=parse_non_negative_int("audit","--top",args[i]);!ok {return misuse("audit")}
        case args[i]=="--json": as_json=true
        case !positional(args[i]): return unknown("audit",args[i])
        case folder=="": folder=args[i]
        case: return misuse("audit")
        }
    }
    if folder=="" {return misuse("audit")}
    root,under:=audit_root_of(folder)
    r:asset.Registry
    asset.registry_init(&r,root)
    defer asset.registry_destroy(&r)
    if error:=asset.registry_scan(&r);error!=.None {return failed("audit",folder,asset.error_text(error))}
    if roots {
        rows:=audit_roots(&r,under,top)
        if as_json {return audit_json(folder,struct{roots:[]Audit_Root}{rows})}
        fmt.println("       Total    Exclusive       Shared   Assets  Root")
        for row in rows {
            fmt.printfln("%12s %12s %12s %8d  %s",format_bytes(row.total_bytes),
                format_bytes(row.exclusive_bytes),format_bytes(row.shared_bytes),row.asset_count,row.path)
        }
        return 0
    }
    if why!="" {
        id,problem:=asset.registry_resolve(&r,why,"")
        if problem!="" {return failed("audit",folder,"%s",problem)}
        at,found:=r.by_id[id]
        if !found {return failed("audit",folder,"unknown asset id %s",why)}
        chains:=audit_why(&r,under,at,top)
        if as_json {return audit_json(folder,struct{target:string,chains:[][]string}{r.files[at].path,chains})}
        for chain in chains {fmt.println(strings.join(chain," -> ",context.temp_allocator))}
        if len(chains)==0 && top>0 {fmt.printfln("No root references %s",r.files[at].path)}
        return 0
    }
    report:=asset_audit_build(&r,under,top,context.temp_allocator)
    if as_json {return audit_json(folder,report)}
    w:serial.Writer
    serial.writer_init(&w,0,context.temp_allocator)
    asset_audit_format(report,top,&w)
    print(&w)
    return 0
}

@(private)
texture_alpha_summary :: proc(pixels:[]u8,width,height:int) -> string {
    all_opaque:=true
    any_nonzero:=false
    min_x,min_y:=width,height
    max_x,max_y:=0,0
    for y in 0..<height {
        row:=pixels[y*width*4:]
        for x in 0..<width {
            a:=row[x*4+3]
            if a<255 {all_opaque=false}
            if a>0 {
                any_nonzero=true
                if x<min_x {min_x=x}
                if x>max_x {max_x=x}
                if y<min_y {min_y=y}
                if y>max_y {max_y=y}
            }
        }
    }
    if all_opaque {return "opaque"}
    if !any_nonzero {return "transparent"}
    return fmt.tprintf("alpha bbox %d..%d %d..%d",min_x,max_x,min_y,max_y)
}

asset_export :: proc(_:string,args:[]string) -> int {
    src,out:="",""
    mip,layer:=0,0
    for i:=0;i<len(args);i+=1 {
        switch {
        case args[i]=="--mip":
            if i+1>=len(args) {
                fmt.eprintln("mirai asset export: --mip needs a value")
                return misuse("export")
            }
            i+=1
            ok:bool
            if mip,ok=parse_non_negative_int("export","--mip",args[i]);!ok {return misuse("export")}
        case args[i]=="--layer":
            if i+1>=len(args) {
                fmt.eprintln("mirai asset export: --layer needs a value")
                return misuse("export")
            }
            i+=1
            ok:bool
            if layer,ok=parse_non_negative_int("export","--layer",args[i]);!ok {return misuse("export")}
        case !positional(args[i]): return unknown("export",args[i])
        case src=="": src=args[i]
        case out=="": out=args[i]
        case: return misuse("export")
        }
    }
    if src=="" || out=="" {return misuse("export")}

    a:asset.Asset
    if error:=asset.asset_load(&a,src);error!=.None {return failed("export",src,asset.file_error_text(error,src))}
    defer asset.asset_close(&a)
    if a.blob.header.kind!=asset.KIND_TEXTURE {
        return failed("export",src,"not a texture asset (kind %s)",asset_kind_name(a.blob.header.kind))
    }

    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    view,open_err:=asset.texture_open(&a,&types)
    if open_err!=.None {return failed("export",src,asset.file_error_text(open_err,src,&types))}

    if mip>=int(view.info.mip_count) {
        return failed("export",src,"mip %d out of range (0..<%d)",mip,view.info.mip_count)
    }
    if layer>=int(view.info.layers) {
        return failed("export",src,"layer %d out of range (0..<%d)",layer,view.info.layers)
    }

    format_name:=texture_format_name(view.info.format,view.info.flags)
    #partial switch view.info.format {
    case .RGBA16,.RGBA16F,.BC6H:
        return failed("export",src,"unsupported format %s for 8-bit PNG export (supported: RGBA8, R8, BC1, BC5, BC7)",format_name)
    }

    if decode_err:=asset.texture_decode(&a,&types,&view,mip,mip+1);decode_err!=.None {
        return failed("export",src,asset.error_text(decode_err))
    }
    layer_bytes:=asset.texture_layer(view,mip,layer)
    w,h:=int(view.mips[mip].width),int(view.mips[mip].height)
    decoded,alloc_err:=make([]u8,w*h*4)
    if alloc_err!=nil {return failed("export",src,"out of memory")}
    defer delete(decoded)
    if !asset.texture_level_rgba8(view.info.format,layer_bytes,w,h,decoded) {
        return failed("export",src,"could not decode mip %d layer %d (%s)",mip,layer,format_name)
    }

    parent:=os.dir(out)
    if parent!="" && parent!="." && !os.is_dir(parent) {
        if os.make_directory_all(parent)!=nil {
            return failed("export",out,"the parent folder could not be created")
        }
    }
    cpath:=strings.clone_to_cstring(out,context.temp_allocator)
    if stbi.write_png(cpath,c.int(w),c.int(h),4,raw_data(decoded),c.ptrdiff_t(w*4))==0 {
        return failed("export",out,"could not write PNG")
    }
    alpha:=texture_alpha_summary(decoded,w,h)
    fmt.printfln("%s (%dx%d, mip %d, layer %d, format %s, %s)",out,w,h,mip,layer,format_name,alpha)
    return 0
}
