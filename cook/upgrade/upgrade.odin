package upgrade

import "core:fmt"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// The files of a project written by an engine before this one, brought to
// the versions this build reads.
//
// A change of what an asset kind stores, or of the layout of a component a
// scene stores that its reader cannot follow by field names, raises the
// version of the kind and adds here the step that reads the version before:
// one function from the document of that version to the next. Opening a
// project runs, for each file older than the build, the steps from its
// version on, in order, and writes it again. A file a step does not reach
// (older than the first of its kind, or newer than the build) is an error
// that names it, and a kind without steps is made again as it always was
// (asset.version_message).

Step :: struct {
    kind:asset.Fourcc,
    from:u16, // the kind_version it reads; it leaves the next one
    run:proc(doc:^asset.Document,c:^Context) -> asset.Error,
}

// What a step reads besides its document.
Context :: struct {
    types:^asset.Types,
    registry:^asset.Registry, // the assets of the project the file is of; nil for a file on its own
    slots:map[base.Asset_Id]int, // the slots of the meshes asked for (mesh_slots)
    left:bit_set[Left], // what the steps of a file left out of it; whoever runs them clears it before
}

// What a step leaves out of a file: what the version it writes has no place for.
Left :: enum u8 {Spring_Collisions,Pcg_Points,IK_Poles}

@(private,rodata)
LEFT_TEXT:=[Left]string{
    .Spring_Collisions="the spheres its springs met were placed in the world, where no bone carries them, and are gone",
    .Pcg_Points="the points placed by hand in a layer it does not have, or that takes none, are gone",
    .IK_Poles="its IK poles were points of the world and are points of the rig now: they are kept, where they were for a rig at the origin facing -Z, and move with any other",
}

// Every step, those of a kind in the order of their versions.
steps :: proc() -> []Step {
    @(static,rodata) table:=[?]Step{
        {asset.KIND_SCENE,5,scene_5},
        {asset.KIND_SCENE,6,scene_6},
        {asset.KIND_SCENE,7,scene_7},
        {asset.KIND_MESH,14,mesh_14},
        {asset.Fourcc(0x52414843),12,character_12}, // CHAR
        {asset.Fourcc(0x52414843),13,character_13},
        {asset.Fourcc(0x52414843),14,character_14},
        {asset.KIND_UI,12,ui_12},
        {asset.KIND_UI,13,ui_13},
        {PCG_KIND,2,pcg_2},
        {PARTICLE_KIND,14,particle_14},
        {FRACTURE_KIND,4,fracture_4},
    }
    return table[:]
}

// The versions the steps of a kind go from and reach; false for a kind without steps.
versions :: proc(table:[]Step,kind:asset.Fourcc) -> (first,last:u16,known:bool) {
    for step in table {
        if step.kind!=kind {continue}
        if !known {first=step.from}
        first,last,known=min(first,step.from),max(last,step.from+1),true
    }
    return
}

// Whether a file of this kind and version is one no step reaches and the build
// does not read: of a kind of the engine without steps, which reads one
// version alone. It is made again, whatever its streams are.
@(private)
made_again :: proc(table:[]Step,kind:asset.Fourcc,version:u16) -> bool {
    if _,_,known:=versions(table,kind);known {return false}
    info,engine:=asset.kind_info(kind)
    return engine && info.version!=version
}

// The file an asset is, as the build reads it: data with its streams of the
// version the build reads (stream.odin) and through the steps of its kind
// from its version on. changed false: it is all that already, or of a kind
// without steps and of another version than the build reads, and there are
// no bytes. Version: no step reads its version.
bytes :: proc(data:[]u8,c:^Context,table:[]Step,allocator:=context.allocator) -> (out:[]u8,changed:bool,error:asset.Error) {
    header:=asset.header_read(data) or_return
    first,last,known:=versions(table,header.kind)
    streams,has_streams:=streams_version(data)
    old_streams:=has_streams && streams==0 && !made_again(table,header.kind,header.kind_version)
    if !old_streams && (!known || header.kind_version==last) {return}
    if known && (header.kind_version<first || header.kind_version>last) {return nil,false,.Version}
    // The streams first: every step of a kind reads a file the build opens.
    current:=data
    opened:[]u8
    defer mem.free_bytes(opened,allocator)
    if old_streams {
        opened=streams_0(data,allocator) or_return
        current=opened
    }
    a:asset.Asset
    asset.asset_open(&a,current,allocator) or_return
    defer asset.asset_close(&a)
    // Written again it would hash as whole: a file that is not what was written stays as it is.
    if !asset.blob_verify_hash(&a.blob) {return nil,false,.Corrupt}
    doc:asset.Document
    asset.document_from_asset(&doc,&a,allocator) or_return
    defer asset.document_destroy(&doc)
    if old_streams {mesh_14_blocks(&doc) or_return}
    for known && doc.kind_version<last {
        error=.Version
        for step in table {
            if step.kind!=doc.kind || step.from!=doc.kind_version {continue}
            error=step.run(&doc,c)
            break
        }
        if error!=.None {return nil,false,error}
        doc.kind_version+=1
    }
    out,error=asset.document_bytes(&doc,allocator)
    return out,error==.None,error
}

Report :: struct {
    upgraded:[dynamic]Upgraded,
    failures:[dynamic]string, // what a file was not upgraded for, each with its path
    notes:[dynamic]string,    // what an upgraded file no longer holds (Left), each with its path
}
// version: what the steps of its kind left them at; 0 for those only their streams were old in.
Upgraded :: struct {kind:asset.Fourcc,version:u16,count:int}

report_destroy :: proc(report:^Report) {
    for failure in report.failures {delete(failure,report.failures.allocator)}
    for note in report.notes {delete(note,report.notes.allocator)}
    delete(report.upgraded);delete(report.failures);delete(report.notes)
    report^={}
}

// "scene: 12 upgraded to version 6" and "material: 3 written again with
// streams of version 1", one line each; "" when none was.
report_text :: proc(report:^Report,allocator:=context.allocator) -> string {
    b:=strings.builder_make(allocator)
    for u,i in report.upgraded {
        fmt.sbprintf(&b,"%s%s: %d ",i>0?"\n":"",fourcc_name(u.kind),u.count)
        if u.version!=0 {fmt.sbprintf(&b,"upgraded to version %d",u.version)}
        else {fmt.sbprintf(&b,"written again with streams of version %d",STREAMS_LAST)}
    }
    return strings.to_string(b)
}

@(private)
fourcc_name :: proc(kind:asset.Fourcc) -> string {
    if info,found:=asset.kind_info(kind);found {return info.name}
    text:=kind
    return strings.clone(strings.trim_right(string((cast(^[4]u8)&text)[:]),"\x00 "),context.temp_allocator)
}

// Brings the files of a scanned registry to the versions the build reads,
// each written whole over itself, and the registry up to date with them.
// What is held in memory is left to whoever holds it.
registry :: proc(r:^asset.Registry,table:[]Step,allocator:=context.allocator,plugin_extensions:map[string]bool=nil) -> (report:Report) {
    report.upgraded,report.failures,report.notes=make([dynamic]Upgraded,allocator),make([dynamic]string,allocator),make([dynamic]string,allocator)
    Stale :: struct {path:string,id:base.Asset_Id}
    stale:=make([dynamic]Stale,context.temp_allocator)
    for &found in r.files {
        if found.state!=.Asset {
            _,native:=asset.kind_of_extension(found.path)
            if found.state==.Broken || native || filepath.ext(found.path) in plugin_extensions {
                path:=asset.registry_file_path(r,found.path,context.temp_allocator)
                append(&report.failures,fmt.aprintf("%s could not be upgraded: unreadable or corrupt asset",path,allocator=allocator))
            }
            continue
        }
        if _,held:=asset.registry_memory_find(r,found.path);held {continue}
        _,last,known:=versions(table,found.kind)
        if !known || found.kind_version==last {
            if made_again(table,found.kind,found.kind_version) {continue}
            if !file_streams_0(asset.registry_file_path(r,found.path,context.temp_allocator)) {continue}
        }
        append(&stale,Stale{found.path,found.id})
    }
    if len(stale)==0 {return}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    c:=Context{types=&types,registry=r}
    defer delete(c.slots)
    written:=make([dynamic]string,context.temp_allocator)
    for found in stale {
        full:=asset.registry_file_path(r,found.path,context.temp_allocator)
        c.left={}
        kind,version,changed,error:=file(full,&c,table)
        if error!=.None {
            append(&report.failures,failure_text(full,&types,error,allocator))
            continue
        }
        if !changed {continue}
        for left in c.left {append(&report.notes,fmt.aprintf("%s: %s",full,LEFT_TEXT[left],allocator=allocator))}
        append(&written,found.path)
        counted:=false
        for &u in report.upgraded {
            if u.kind==kind && u.version==version {u.count+=1;counted=true}
        }
        if !counted {append(&report.upgraded,Upgraded{kind,version,1})}
    }
    if len(written)>0 && asset.registry_refresh(r,written[:])!=.None {
        append(&report.failures,strings.clone("the assets could not be read again after their upgrade",allocator))
    }
    return
}

// What opening a project does before anything reads its assets: its files,
// those of its plugins and the recipes of both, brought to the versions the
// build reads. Said on stderr: what was upgraded, and each file that was not
// as an error. False when some file was not.
project_open :: proc(p:^project.Project) -> bool {
    own:=project.folder_path(p.root,.Assets,context.temp_allocator)
    if !os.is_dir(own) {return true}
    r:asset.Registry
    asset.registry_init(&r,own)
    defer asset.registry_destroy(&r)
    for folder in project.asset_folders(p,context.temp_allocator) {
        if folder.prefix!="" {asset.registry_mount(&r,folder.path,folder.prefix)}
    }
    for folder,i in project.recipe_folders(p,context.temp_allocator) {
        if os.is_dir(folder) {asset.registry_mount(&r,folder,fmt.tprintf(".recipes/%d",i))}
    }
    if error:=asset.registry_scan(&r);error!=.None {
        fmt.eprintfln("mirai: the assets of %s could not be read to upgrade them: %s",p.root,asset.error_text(error))
        return false
    }
    extensions:=make(map[string]bool,context.temp_allocator)
    for &plugin in p.plugins {
        for &kind in plugin.manifest.asset_kinds {
            if extension:=base.text_get(kind.extension[:]);extension!="" {extensions[extension]=true}
        }
    }
    report:=registry(&r,steps(),plugin_extensions=extensions)
    defer report_destroy(&report)
    if text:=report_text(&report,context.temp_allocator);text!="" {fmt.eprintfln("mirai: %s: %s",p.root,text)}
    for note in report.notes {fmt.eprintfln("mirai: %s",note)}
    for failure in report.failures {fmt.eprintfln("mirai: error: %s",failure)}
    return len(report.failures)==0
}

// Upgrades the file at path in place: a temporary beside it, renamed over it.
// changed false: it was what the build reads already. version: what the steps
// of its kind left it at; 0 when none ran.
file :: proc(path:string,c:^Context,table:[]Step) -> (kind:asset.Fourcc,version:u16,changed:bool,error:asset.Error) {
    data:=asset.asset_file_read(path) or_return
    defer mem.free_bytes(data)
    header:=asset.header_read(data) or_return
    kind=header.kind
    out:[]u8
    out,changed=bytes(data,c,table) or_return
    defer mem.free_bytes(out)
    if !changed {return}
    if serial.file_write_atomic(path,out)!=.None {return kind,0,false,.IO}
    if _,last,_:=versions(table,kind);header.kind_version!=last {version=last}
    return
}

// Why a file was not upgraded, with its path; a version no step reads is told as
// asset.version_message tells it, with how to make the file again.
@(private)
failure_text :: proc(path:string,types:^asset.Types,error:asset.Error,allocator:mem.Allocator) -> string {
    if error==.Version {
        a:asset.Asset
        if asset.asset_load_front(&a,path,context.temp_allocator)==.None {
            defer asset.asset_close(&a)
            if told:=asset.version_message(&a,types,path,allocator=allocator);told!="" {return told}
        }
    }
    return fmt.aprintf("%s could not be upgraded: %s",path,asset.error_text(error),allocator=allocator)
}

// How many slots a mesh of the project has; unknown for one that is no
// asset of it or that does not read.
@(private)
mesh_slots :: proc(c:^Context,mesh:base.Asset_Id) -> (count:int,known:bool) {
    if c.registry==nil {return}
    if count,known=c.slots[mesh];known {return}
    at:=c.registry.by_id[mesh] or_return
    found:=c.registry.files[at]
    if found.kind!=asset.KIND_MESH {return}
    a:asset.Asset
    if asset.asset_load_front(&a,asset.registry_file_path(c.registry,found.path,context.temp_allocator))!=.None {return}
    defer asset.asset_close(&a)
    if slots,has:=asset.asset_table(&a,"slots");has {count=slots.rows}
    c.slots[mesh]=count
    return count,true
}
