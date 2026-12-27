package author

import "core:fmt"
import "core:io"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"
import "mirai:ui"

// What mirai ui check says besides the problems: how the interfaces lay out
// at workspace.UI_AUDIT_SIZES, as mirai ui audit, and what the texts lack, as
// mirai texts missing. They are advice, which leaves the exit code to the
// problems: those two commands are the ones that fail. Each interface is laid
// out again only when what its layout reads changed since the last check
// (UI_KEYS_FILE), and the texts looked at again when an interface, a table or
// a .strings did: otherwise what that check said is said.

// Raise it when the advice says something else of the same files: every key moves.
@(private="file")
UI_KEYS_VERSION :: 1
// In the build folder of the project: what the last check said of each interface and of the texts.
UI_KEYS_FILE :: "ui.keys"
@(private="file")
UI_KEYS_TEXTS :: "texts" // the entry of the texts: no path of a .ui

// The advice of a project for the interfaces of ids, or with none for all of
// them and its texts, to out. How many it laid out or looked at again.
@(private)
ui_advise :: proc(p:^Project,ids:[]base.Asset_Id,out:io.Writer) -> (again:int) {
    arena:virtual.Arena
    if virtual.arena_init_growing(&arena)!=nil {fmt.wprintln(out,"the layouts and the texts were not checked: memory ran out");return}
    defer virtual.arena_destroy(&arena)
    kept:=virtual.arena_allocator(&arena)

    types:=ui_types_key(p)
    keys:=project.path(project.folder_path(p.root,.Generated,context.temp_allocator),"build",UI_KEYS_FILE,allocator=context.temp_allocator)
    previous:=scene_keys_read(keys,types,kept)
    checked:=make([dynamic]Scene_Checked,kept)
    shared,all:=ui_shared_key(p,types)
    closure:=make([dynamic]u32,context.temp_allocator)
    problems:=make([dynamic]Bind_Problem,context.temp_allocator)
    sizes:=workspace.UI_AUDIT_SIZES
    audit:^Ui_Audit
    defer ui_audit_close(audit)
    for &file in p.registry.files {
        if file.kind!=asset.KIND_UI || file.id=={} {continue}
        old,known:=previous[file.path]
        if len(ids)>0 && !slice.contains(ids,file.id) {
            if known {append(&checked,old)}
            continue
        }
        key:=base.hash_combine(shared,file.content_hash)
        asset.registry_closure(&p.registry,file.id,&closure)
        for needed in closure {key=base.hash_combine(key,p.registry.files[needed].content_hash)}
        if !known || old.key!=key || types==0 {
            if audit==nil {
                if audit=ui_audit_open(p);audit==nil {fmt.wprintln(out,"the layouts were not checked: memory ran out");return}
            }
            clear(&problems) // the check already said them
            said:=strings.builder_make(kept)
            ui_layout_advice(&said,file.path,ui_audit_file(audit,file.id,sizes[:],&problems))
            old={strings.clone(file.path,kept),key,0,strings.to_string(said)}
            again+=1
        }
        fmt.wprint(out,old.text)
        append(&checked,old)
    }
    old,known:=previous[UI_KEYS_TEXTS]
    if len(ids)>0 {
        if known {append(&checked,old)}
    } else {
        if !known || old.key!=all || types==0 {
            said:=strings.builder_make(kept)
            texts:=texts_read(p.assets,p.source)
            for line in texts_missing(&texts,texts_uses(p.assets)) {fmt.sbprintfln(&said,"advice: %s",line)}
            old={UI_KEYS_TEXTS,all,0,strings.to_string(said)}
            again+=1
        }
        fmt.wprint(out,old.text)
        append(&checked,old)
    }
    if types!=0 && again>0 {scene_keys_write(keys,types,checked[:])}
    return
}

// The issues of the layouts of an interface, each once, at the first size that has it.
@(private="file")
ui_layout_advice :: proc(said:^strings.Builder,path:string,frames:[]ui.Audit_Frame) {
    for frame,at in frames {
        next: for issue in frame.issues {
            for before in frames[:at] {
                for old in before.issues {if old.code==issue.code && old.node==issue.node {continue next}}
            }
            fmt.sbprintfln(said,"%s: advice: at %dx%d %s %s: %s",path,int(frame.surface.w),int(frame.surface.h),issue.code,issue.node,issue.reason)
        }
    }
}

// The types of the game and the program that lays out; 0: unknown.
@(private="file")
ui_types_key :: proc(p:^Project) -> u64 {
    types:=scene_types_key(p)
    if types==0 {return 0}
    path,path_error:=os.get_executable_path(context.temp_allocator)
    if path_error!=nil {return 0}
    program,error:=os.stat(path,context.temp_allocator)
    if error!=nil {return 0}
    key:=base.hash_combine(base.hash_combine(types,UI_KEYS_VERSION),u64(program.size))
    return base.hash_combine(key,u64(time.time_to_unix_nano(program.modification_time)))|1
}

// What every layout reads besides its own files, the texts and the tables of
// game data, and with the interfaces what the texts are checked against.
@(private="file")
ui_shared_key :: proc(p:^Project,types:u64) -> (shared,all:u64) {
    shared=base.hash_combine(types,base.name_hash(p.source))
    for &file in p.registry.files {
        if file.kind==asset.KIND_STRINGS || file.kind==asset.KIND_RECORDS {shared=base.hash_combine(base.hash_combine(shared,base.name_hash(file.path)),file.content_hash)}
    }
    all=shared
    for &file in p.registry.files {
        if file.kind==asset.KIND_UI {all=base.hash_combine(base.hash_combine(all,base.name_hash(file.path)),file.content_hash)}
    }
    return
}
