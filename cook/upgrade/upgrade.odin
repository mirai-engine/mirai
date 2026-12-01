package upgrade

import "core:fmt"
import "core:mem"
import "core:os"
import "core:strings"
import "mirai:asset"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"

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
}

// Every step, those of a kind in the order of their versions.
steps :: proc() -> []Step {
    @(static,rodata) table:=[?]Step{
        {asset.KIND_SCENE,5,scene_5},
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
}
// version: what the steps of its kind left them at; 0 for those only their streams were old in.
Upgraded :: struct {kind:asset.Fourcc,version:u16,count:int}

report_destroy :: proc(report:^Report) {
    for failure in report.failures {delete(failure,report.failures.allocator)}
    delete(report.upgraded);delete(report.failures)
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

// The list of the packages of a root, whose imports wrote documents among its files.
Pins :: struct {
    list:^asset.Packages,
    changed:bool, // a pin follows a file the upgrade wrote: the list is to be saved
}

// Brings the files of a scanned registry to the versions the build reads,
// each written whole over itself, and the registry up to date with them.
// What packages list is left to its import, which makes it again, and what
// is held in memory to whoever holds it. pins: the lists of the roots of the
// registry; a document an import wrote and nobody changed since stays so,
// its pin now what the upgrade wrote, and its import writes over it again.
registry :: proc(r:^asset.Registry,table:[]Step,pins:[]Pins=nil,allocator:=context.allocator) -> (report:Report) {
    report.upgraded,report.failures=make([dynamic]Upgraded,allocator),make([dynamic]string,allocator)
    Stale :: struct {path:string,id:base.Asset_Id}
    stale:=make([dynamic]Stale,context.temp_allocator)
    for &found in r.files {
        if found.state!=.Asset || found.listed {continue}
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
        pin:^u64
        list:^Pins
        for &candidate in pins {
            for &entry in candidate.list.packages {
                for &document in entry.written {
                    if document.id==found.id {pin,list=&document.hash,&candidate}
                }
            }
        }
        was:=pin!=nil?pin^:0
        kind,version,changed,error:=file(full,&c,table,pin)
        if error!=.None {
            append(&report.failures,failure_text(full,&types,error,allocator))
            continue
        }
        if !changed {continue}
        if pin!=nil && pin^!=was {list.changed=true}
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
// build reads. The meshes its packages list are read from the store at
// store_root ("": the machine's). Said on stderr: what was upgraded, and each
// file that was not as an error. False when some file was not.
project_open :: proc(p:^project.Project,store_root:string) -> bool {
    own:=project.folder_path(p.root,.Assets,context.temp_allocator)
    if !os.is_dir(own) {return true}
    r:asset.Registry
    packages,_:=asset.root_packages(p.root,store_root,context.temp_allocator)
    asset.registry_init(&r,own,listed=packages.listed)
    defer asset.registry_destroy(&r)
    roots:=make([dynamic]string,context.temp_allocator)
    append(&roots,p.root)
    for folder in project.asset_folders(p,context.temp_allocator) {
        if folder.prefix=="" {continue}
        listed,_:=asset.root_packages(folder.root,store_root,context.temp_allocator)
        asset.registry_mount(&r,folder.path,folder.prefix,listed.listed)
        append(&roots,folder.root)
    }
    // The documents the imports of each root wrote, by the list that pins them.
    lists:=make([]asset.Packages,len(roots),context.temp_allocator)
    pins:=make([dynamic]Pins,context.temp_allocator)
    pinned:=make([dynamic]string,context.temp_allocator)
    for root,i in roots {
        found:bool
        if lists[i],found,_=asset.packages_load(root,context.temp_allocator);found {
            append(&pins,Pins{list=&lists[i]})
            append(&pinned,root)
        }
    }
    for folder,i in project.recipe_folders(p,context.temp_allocator) {
        if os.is_dir(folder) {asset.registry_mount(&r,folder,fmt.tprintf(".recipes/%d",i))}
    }
    objects,no_store:=store.open(store_root!=""?store_root:store.default_root(context.temp_allocator))
    if no_store==.None {r.store=&objects}
    defer if no_store==.None {store.close(&objects)}
    if error:=asset.registry_scan(&r);error!=.None {
        fmt.eprintfln("mirai: the assets of %s could not be read to upgrade them: %s",p.root,asset.error_text(error))
        return false
    }
    report:=registry(&r,steps(),pins[:])
    defer report_destroy(&report)
    if text:=report_text(&report,context.temp_allocator);text!="" {fmt.eprintfln("mirai: %s: %s",p.root,text)}
    for failure in report.failures {fmt.eprintfln("mirai: error: %s",failure)}
    saved:=true
    for &pin,i in pins {
        if pin.changed && asset.packages_save(pinned[i],pin.list)!=.None {
            fmt.eprintfln("mirai: error: the list of packages of %s could not be written: its imports take the documents upgraded for changed",pinned[i])
            saved=false
        }
    }
    return len(report.failures)==0 && saved
}

// Upgrades the file at path in place: a temporary beside it, renamed over it.
// changed false: it was what the build reads already. version: what the steps
// of its kind left it at; 0 when none ran.
// pin: what its import recorded of it as it last wrote it
// (asset.Package_Written), which follows a file that still held that.
file :: proc(path:string,c:^Context,table:[]Step,pin:^u64=nil) -> (kind:asset.Fourcc,version:u16,changed:bool,error:asset.Error) {
    data:=asset.asset_file_read(path) or_return
    defer mem.free_bytes(data)
    header:=asset.header_read(data) or_return
    kind=header.kind
    out:[]u8
    out,changed=bytes(data,c,table) or_return
    defer mem.free_bytes(out)
    if !changed {return}
    as_written:=pin!=nil && pin^!=0 && written_hash(data)==pin^
    if serial.file_write_atomic(path,out)!=.None {return kind,0,false,.IO}
    if as_written {pin^=asset.written_hash(out)}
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
// asset of it, that is not built or that does not read.
@(private)
mesh_slots :: proc(c:^Context,mesh:base.Asset_Id) -> (count:int,known:bool) {
    if c.registry==nil {return}
    if count,known=c.slots[mesh];known {return}
    at:=c.registry.by_id[mesh] or_return
    found:=c.registry.files[at]
    if found.kind!=asset.KIND_MESH {return}
    a:asset.Asset
    data:[]u8
    defer mem.free_bytes(data)
    if full:=asset.registry_file_path(c.registry,found.path,context.temp_allocator);full!="" {
        if asset.asset_load_front(&a,full)!=.None {return}
    } else {
        error:asset.Error
        if data,error=asset.registry_read(c.registry,found.path);error!=.None {return}
        if asset.asset_open(&a,data)!=.None {return}
    }
    defer asset.asset_close(&a)
    if slots,has:=asset.asset_table(&a,"slots");has {count=slots.rows}
    c.slots[mesh]=count
    return count,true
}
