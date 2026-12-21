package importer

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// The assets of an import that is not that of one model: the scene of a
// level, the source a plugin imports whole with the models it reads
// (output_model). They are files of the folder of the outputs as those of a
// model are (identity.odin): the root by output_root, each other one by kind
// and name (then index). Each is written to the scratch file its part gives
// and moved to its file by output_written: a document follows the file it
// replaces. The programs the import generates are files of the shaders of the
// root (writer_program). Outputs does not move while it is open: its search
// keeps memory of its own. One thread at a time.
Outputs :: struct {
    w:Writer,
    report:Import_Report,
    source:string, // the source as imports name it
    size,hash:u64,
    version:u32,
    scratch:mem.Dynamic_Arena,   // the temp memory of the search
    ahead:^Model_Ahead,
    failure:Error,               // of a take after its output_model_ahead, in the allocator of the writer
}

// Starts the outputs of an import of the file at source, whose bytes have
// size and hash, read by a writer of version (import_version). folder: under
// the folder of the outputs, where the outputs of the import go ("" in it),
// unless output_part names another.
outputs_begin :: proc(o:^Outputs,source,folder:string,size,hash:u64,version:u32,options:Import_Options,allocator:=context.allocator) -> Error {
    o^={size=size,hash=hash,version=version}
    caller:=context.temp_allocator
    mem.dynamic_arena_init(&o.scratch,block_size=1<<20,out_band_size=1<<20)
    context.temp_allocator=mem.dynamic_arena_allocator(&o.scratch)
    report_init(&o.report,allocator)
    o.source=source_path(source)
    if !writer_init(&o.w,source,folder,options,&o.report,allocator) {
        error:=writer_error(&o.w,caller)
        _,_=outputs_end(o,true)
        return error
    }
    o.w.version=version
    o.report.settings=o.w.options.settings
    return {}
}

// The scratch file (in the temp allocator) and id of the root of the import:
// the asset of kind an import of the source wrote as name before, else a new
// one.
output_root :: proc(o:^Outputs,kind:asset.Fourcc,name,extension:string) -> (id:base.Asset_Id,path:string) {
    parts:=[1]Part{{kind=kind,name=name,extension=extension,only=true}}
    parts_plan(&o.w,parts[:])
    o.report.root=parts[0].id
    return parts[0].id,strings.clone(parts[0].path,context.temp_allocator)
}

// The scratch file to write and the id of another output of kind: the asset
// an import of the source wrote with that name before, else a new one, a file
// of folder ("": that of the import) in the folder of the outputs. Asked for
// again with the same name and index, it is the same.
output_part :: proc(o:^Outputs,kind:asset.Fourcc,name:string,index:int,extension:string,folder:="") -> (id:base.Asset_Id,path:string) {
    ids,paths:=output_parts(o,kind,{name},index,extension,folder)
    return ids[0],paths[0]
}

// The files and ids of other outputs of kind, by name, as output_part gives
// each. In the temp allocator.
output_parts :: proc(o:^Outputs,kind:asset.Fourcc,names:[]string,index:int,extension:string,folder:="") -> (ids:[]base.Asset_Id,paths:[]string) {
    parts:=make([]Part,len(names),context.temp_allocator)
    for name,i in names {parts[i]={kind=kind,name=name,index=index,extension=extension}}
    kept:=o.w.folder
    if folder!="" {o.w.folder=folder}
    parts_plan(&o.w,parts)
    o.w.folder=kept
    ids=make([]base.Asset_Id,len(parts),context.temp_allocator)
    paths=make([]string,len(parts),context.temp_allocator)
    for &p,i in parts {ids[i],paths[i]=p.id,strings.clone(p.path,context.temp_allocator)}
    return
}

// The Import_Info of an output: the source, what of it the output is and
// the settings it is made from.
output_info :: proc(o:^Outputs,name:string,index:int,settings:u64=0) -> asset.Import_Info {
    return import_info(o.source,name,index,o.size,o.hash,settings,o.version)
}

// Moves the output id, written to the scratch file its part gave, to its
// file, and the report lists it as name.
output_written :: proc(o:^Outputs,id:base.Asset_Id,name:string,detail:="") -> Error {
    caller:=context.temp_allocator
    outputs_settle(o,true)
    if o.failure.code!=.None {
        return error_make(o.failure.code,"%s",o.failure.message,allocator=caller)
    }
    for output,at in o.w.outputs {
        if output.id!=id {continue}
        if output.kind==asset.KIND_MESH || output.kind==asset.KIND_SKELETON ||
           output.kind==asset.KIND_ANIMATION {
            return error_make(.Malformed,"%s: write meshes, skeletons and clips through output_model to validate their basis",o.source,allocator=caller)
        }
        if !writer_put(&o.w,at,o.w.paths[at]) {
            error:=writer_error(&o.w,caller)
            o.w.error={}
            return error
        }
        record(&o.w,at,name,detail)
        return {}
    }
    return error_make(.Malformed,"%s: no part of the import is the asset %v: write the outputs output_root and output_part give",o.source,id,allocator=caller)
}

output_warn :: proc(o:^Outputs,format:string,args:..any) {
    warning:=fmt.aprintf(format,..args,allocator=o.report.allocator)
    // After what the models given before record.
    if o.ahead!=nil {append(&o.ahead.after,warning)} else {append(&o.report.warnings,warning)}
}

// Writes a program the import generates (Slang, its first lines naming it as
// `//! mirai <domain> <name>`) with the outputs (writer_program). name: what a
// material or an effect names it by, until outputs_end.
output_program :: proc(o:^Outputs,source:string) -> (name:string,error:Error) {
    caller:=context.temp_allocator
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch)
    defer mem.dynamic_arena_destroy(&scratch)
    context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
    ok:bool
    if name,ok=writer_program(&o.w,source);!ok {return "",writer_error(&o.w,caller)}
    return
}

// Writes a program the import generates (Slang, its first lines naming it as
// `//! mirai <domain> <name>`) as shaders/<name>.slang of the root, and the
// files of the shaders of the plugins that only import it includes, which
// leave with them (program_helpers), beside it. A file of the root's shaders
// of that name is written over, and one that already holds the text is left
// as it is; the import names each program once. The report lists the program
// when a file changed. name: until the writer closes.
@(private)
writer_program :: proc(w:^Writer,source:string) -> (name:string,ok:bool) {
    declared:=program_name(source)
    if declared=="" || !program_name_valid(declared) {
        return "",writer_fail(w,.Malformed,"%s: a generated program declares no name (//! mirai <domain> <name>) a file can have",w.source)
    }
    if w.options.root=="" {
        return "",writer_fail(w,.Write,"%s: the program %s is written in the shaders of the project or plugin of the import: give it one (Import_Options.root)",w.source,declared)
    }
    hash:=base.hash64(transmute([]u8)source)
    for known,kept in w.programs {
        if known!=declared {continue}
        if kept!=hash {return "",writer_fail(w,.Malformed,"%s: two generated programs are named %s",w.source,declared)}
        return known,true
    }
    shaders:=project.folder_path(w.options.root,.Shaders,context.temp_allocator)
    changed:=program_file_write(w,project.path(shaders,fmt.tprintf("%s.slang",declared),allocator=context.temp_allocator),transmute([]u8)source) or_return
    // The files it includes, and those they include, from the plugins that only import.
    queue:=make([dynamic]string,context.temp_allocator)
    append(&queue,source)
    for len(queue)>0 {
        text:=pop(&queue)
        for included in program_includes(text) {
            from,helper:=program_helpers(w)[included]
            if !helper {continue}
            data,read_error:=serial.file_read(from,context.temp_allocator)
            if read_error!=.None {return "",writer_fail(w,.Read,"%s: %s, which the program %s includes, could not be read: %v",w.source,from,declared,read_error)}
            wrote:=program_file_write(w,project.path(shaders,included,allocator=context.temp_allocator),data) or_return
            changed||=wrote
            append(&queue,string(data))
        }
    }
    name=strings.clone(declared,w.allocator)
    w.programs[name]=hash
    if changed {append(&w.report.programs,strings.clone(declared,w.report.allocator))}
    return name,true
}

// Writes data to path unless the file already holds it. wrote: it changed.
@(private="file")
program_file_write :: proc(w:^Writer,path:string,data:[]u8) -> (wrote,ok:bool) {
    if held,read_error:=serial.file_read(path,context.temp_allocator);read_error==.None && string(held)==string(data) {return false,true}
    if backup_error:=document_backup(&w.backups,path);backup_error!=.None {return false,writer_fail(w,.Write,"%s could not be kept before writing over it: %v",path,backup_error)}
    if folder:=filepath.dir(path);!os.is_dir(folder) {_=os.make_directory_all(folder)}
    if serial.file_write_atomic(path,data)!=.None {return false,writer_fail(w,.Write,"%s could not be written",path)}
    return true,true
}

// The name a program's text declares (`//! mirai <domain> <name>`); "" for an include.
program_name :: proc(text:string) -> string {
    rest:=text
    for line in strings.split_lines_iterator(&rest) {
        trimmed:=strings.trim_space(line)
        if !strings.has_prefix(trimmed,"//! mirai ") {continue}
        words:=strings.fields(trimmed,context.temp_allocator)
        if len(words)==4 {return words[3]}
    }
    return ""
}

@(private="file")
program_name_valid :: proc(name:string) -> bool {
    for c in transmute([]u8)name {
        if !(c>='a' && c<='z' || c>='A' && c<='Z' || c>='0' && c<='9' || c=='_') {return false}
    }
    return true
}

// The files a text includes by `#include "name"`, as written. In the temp allocator.
@(private="file")
program_includes :: proc(text:string) -> []string {
    found:=make([dynamic]string,context.temp_allocator)
    rest:=text
    for line in strings.split_lines_iterator(&rest) {
        trimmed:=strings.trim_space(line)
        if !strings.has_prefix(trimmed,"#include") {continue}
        open:=strings.index_byte(trimmed,'"')
        if open<0 {continue}
        close:=strings.index_byte(trimmed[open+1:],'"')
        if close<=0 {continue}
        append(&found,trimmed[open+1:][:close])
    }
    return found[:]
}

// The shader files of the plugins of the root that only import, by their
// name under the folder of their shaders: those of a plugin without a part a
// game runs (no Runtime) that reads sources (import_sources) or depends on
// one that does, as the bridges of an importer do. The root does not keep
// them (an import leaves it without them), so a program that includes one
// takes a copy. Read once, in the allocator of the writer.
@(private="file")
program_helpers :: proc(w:^Writer) -> map[string]string {
    if w.helpers_read {return w.helpers}
    w.helpers_read=true
    p,open_error:=project.open(w.options.root,project.engine_root_find("",context.temp_allocator),context.temp_allocator)
    if open_error.code!=.None {return w.helpers}
    defer project.close(&p)
    importers:=make(map[string]bool,context.temp_allocator)
    for &plugin in p.plugins {
        if import_only(&plugin.manifest) {importers[base.text_get(plugin.manifest.name[:])]=true}
    }
    for &plugin in p.plugins {
        m:=&plugin.manifest
        if .Runtime in m.parts || .Shaders not_in m.parts {continue}
        bridge:=false
        for &dependency in m.dependencies {bridge||=importers[base.text_get(dependency[:])]}
        if !importers[base.text_get(m.name[:])] && !bridge {continue}
        folder:=project.folder_path(plugin.folder,.Shaders,context.temp_allocator)
        files:=make([dynamic]string,context.temp_allocator)
        append(&files,folder)
        for next:=0;next<len(files);next+=1 {
            entries,_:=base.source_list(files[next],context.temp_allocator)
            for entry in entries {
                path:=fmt.tprintf("%s/%s",files[next],entry.name)
                if entry.kind==.Folder {append(&files,path);continue}
                if !strings.has_suffix(entry.name,".slang") {continue}
                name:=path[len(folder)+1:]
                if name not_in w.helpers {w.helpers[strings.clone(name,w.allocator)]=strings.clone(path,w.allocator)}
            }
        }
    }
    return w.helpers
}

// Whether a plugin only imports: it reads sources and brings nothing a game
// runs, so a project it imported into does not keep it.
import_only :: proc(m:^project.Plugin_Manifest) -> bool {
    reads:=false
    for &extension in m.import_sources {reads||=base.text_len(extension[:])>0}
    return reads && .Runtime not_in m.parts
}

// Ends the outputs and gives the report; the files the import wrote over are
// let go. failed gives back what the outputs wrote over, removes what they
// made, records nothing and gives no report.
outputs_end :: proc(o:^Outputs,failed:bool,allocator:=context.allocator) -> (report:Import_Report,error:Error) {
    caller:=allocator
    if failed {ahead_drop(o)} else {outputs_settle(o,true)}
    context.temp_allocator=mem.dynamic_arena_allocator(&o.scratch)
    if !failed && o.failure.code!=.None {
        error={o.failure.code,strings.clone(o.failure.message,caller)}
        writer_rollback(&o.w)
        report_destroy(&o.report)
    } else if failed || !writer_finish(&o.w) {
        if !failed {error=writer_error(&o.w,caller)}
        writer_rollback(&o.w)
        report_destroy(&o.report)
    } else {
        report=o.report
    }
    writer_close(&o.w)
    delete(o.w.error.message,o.w.allocator)
    delete(o.failure.message,o.w.allocator)
    mem.dynamic_arena_destroy(&o.scratch)
    o^={}
    return
}
