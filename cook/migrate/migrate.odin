package migrate

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "mirai:asset"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// Each step returns a complete binary asset in the per-file arena.
Step :: struct {
    kind:asset.Fourcc,
    from,to:u16,
    migrate:proc(old:^asset.Blob) -> ([]u8,asset.Error),
}

STEPS :: [?]Step{
    {CHARACTER_KIND,17,18,character_18},
    {CHARACTER_KIND,18,19,character_19},
    {CHARACTER_KIND,19,20,character_20},
    {PARTICLE_KIND,16,17,particle_17},
    {PARTICLE_KIND,17,18,particle_18},
    {PARTICLE_KIND,18,19,particle_19},
    {PCG_KIND,3,4,pcg_4},
    {TERRAIN_KIND,14,15,terrain_15},
    {asset.KIND_UI,26,27,interface_27},
    {asset.KIND_UI,27,28,interface_28},
}

// Only the project's own files are writable. Plugin manifests supply the
// current versions of plugin kinds without loading their libraries.
run :: proc(p:^project.Project) -> (rewritten:int,problem:string) {
    steps:=STEPS
    return run_steps(p,steps[:])
}

@(private)
run_steps :: proc(p:^project.Project,steps:[]Step) -> (rewritten:int,problem:string) {
    if p==nil || p.root=="" {return 0,"missing project root"}
    lock,taken,holder,_:=workspace.lock_take(workspace.writer_path(p.root),"mirai migrate")
    if !taken {return 0,fmt.tprintf("cannot take the workspace lock in %s (%s)",p.root,holder)}
    defer workspace.lock_release(&lock)
    root:=project.folder_path(p.root,.Assets,context.temp_allocator)
    if !os.exists(root) {return}
    registry:asset.Registry
    if !asset.registry_init(&registry,root) {return 0,"out of memory for the asset index"}
    defer asset.registry_destroy(&registry)
    if err:=asset.registry_scan(&registry);err!=.None {return 0,asset.error_text(err)}
    for &file in registry.files {
        if file.state==.Other || file.ui_source {continue}
        path:=project.path(root,file.path,allocator=context.temp_allocator)
        if file.state==.Broken {
            _,err:=asset.header_load(path)
            if err==.None {err=.Corrupt}
            return rewritten,fmt.tprintf("%s: %s",file.path,asset.file_error_text(err,path))
        }
        info,known:=asset.kind_info(file.kind)
        if !known {
            for index in p.active {
                for &kind in p.plugins[index].manifest.asset_kinds {
                    if kind.version!=0 && asset.fourcc(base.text_get(kind.kind[:]))==file.kind {
                        info.name,info.version=base.text_get(kind.extension[:]),kind.version
                    }
                }
            }
        }
        if info.version==0 {return rewritten,fmt.tprintf("%s: unknown asset kind, version mismatch (v%d)",file.path,file.kind_version)}
        if file.kind_version==info.version {continue}
        err:=rewrite(path,&file,info.version,steps)
        if err==.Version {
            return rewritten,fmt.tprintf("%s: %s",file.path,asset.version_mismatch(info.name,info.version,file.kind_version))
        }
        if err!=.None {return rewritten,fmt.tprintf("%s: %s",file.path,asset.error_text(err))}
        rewritten+=1
    }
    return
}

// Intermediate versions stay in memory. A missing or failed step never
// publishes a partial migration, and a second pass sees the current version.
@(private)
rewrite :: proc(path:string,file:^asset.Registry_File,current:u16,steps:[]Step) -> asset.Error {
    if file.kind_version>current || int(current-file.kind_version)>len(steps) {return .Version}
    arena:virtual.Arena
    if virtual.arena_init_growing(&arena)!=nil {return .Out_Of_Memory}
    defer virtual.arena_destroy(&arena)
    context.allocator=virtual.arena_allocator(&arena)
    context.temp_allocator=context.allocator
    data,read:=serial.file_read(path,limit=asset.DEFAULT_MEMORY_LIMIT)
    if read==.Out_Of_Memory {return .Out_Of_Memory}
    if read==.Too_Large {return .Too_Large}
    if read!=.None {return .IO}
    version:=file.kind_version
    for {
        blob:=asset.blob_open(data) or_return
        if blob.header.kind!=file.kind || blob.header.kind_version!=version {return .Version}
        if blob.header.id!=file.id || blob.header.owner!=file.owner {return .Invalid}
        if !asset.blob_verify_hash(&blob) {return .Hash}
        if version==current {break}
        next:^Step
        for &step in steps {
            if step.kind!=file.kind || step.from!=version {continue}
            if next!=nil || step.to!=version+1 || step.migrate==nil {return .Version}
            next=&step
        }
        if next==nil {return .Version}
        data=next.migrate(&blob) or_return
        version=next.to
    }
    return .None if serial.file_write_atomic(path,data)==.None else .IO
}
