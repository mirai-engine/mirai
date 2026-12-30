package build

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:online"
import "mirai:project"

// A release uses the same stages and declarations as a checkout. Only the
// final link runs outside Odin, including for shared libraries (DLL entry points).
Package_Unit :: struct {
    source,output:string,
    flags:[]string,
    library:bool,
}

package_library :: proc(name:string,target:online.Release_Target,linked:=false) -> string {
    if target==.Windows_X86_64 {return fmt.tprintf("%s%s",name,linked?".lib":".dll")}
    return fmt.tprintf("lib%s%s",name,target==.Darwin_Arm64?".dylib":".so")
}

package_engine_units :: proc(root,work:string,target:online.Release_Target,play:bool) -> (units:[dynamic]Package_Unit,ok:bool) {
    context.allocator=context.temp_allocator
    paths:=engine_paths(work,.Release)
    parsed:=parsed_make(context.allocator)
    collections:=engine_collection_flags(paths.decl)
    for lib in engine_libraries(.Release) {
        linked:=project.path(paths.folder,package_library(lib.file,target,true))
        errors,_,written:=engine_library_stage(root,paths,lib,&parsed,linked)
        if len(errors)>0 || !written {fmt.eprintln(lib.file,errors);return}
        flags:=make([dynamic]string)
        append(&flags,..collections[:])
        append(&flags,fmt.tprintf("-collection:%s=%s",STAGE_COLLECTION,paths.stage))
        append(&units,Package_Unit{
            project.path(paths.stage,engine_library_entry(lib)),
            project.path(paths.folder,package_library(lib.file,target)),flags[:],true,
        })
    }
    if !declared_write(paths.decl,paths.declared) {return}
    for prog in engine_program_sources(paths) {
        if play && prog.output!=paths.editor_program {continue}
        folder:=project.path(paths.folder,"programs",prog.package_name)
        if os.make_directory_all(folder)!=nil {return}
        if _,err:=write_changed(project.path(folder,"main.odin"),prog.source);err!=nil {return}
        output:=strings.trim_suffix(prog.output,project.EXECUTABLE_SUFFIX)
        if target==.Windows_X86_64 {output=fmt.tprintf("%s.exe",output)}
        append(&units,Package_Unit{folder,output,slice.clone(collections[:]),false})
    }
    ok=true
    return
}
