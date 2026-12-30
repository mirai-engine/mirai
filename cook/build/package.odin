package build

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:online"
import "mirai:project"
import "mirai:std/base"

// A release uses the same stages and declarations as a checkout. Only the
// final link runs outside Odin, including for shared libraries (DLL entry points).
Package_Unit :: struct {
    source,output:string,
    flags:[]string,
    library:bool,
    imports:[]string,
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
            project.path(paths.folder,package_library(lib.file,target)),flags[:],true,nil,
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
        append(&units,Package_Unit{folder,output,slice.clone(collections[:]),false,nil})
    }
    ok=true
    return
}

// Installed engine plugin sources are immutable. Their release revision and
// optimization identify the shipped binary independently of the build host.
@(private)
package_plugin_key :: proc(revision,family:string) -> u64 {
    return base.hash_combine(base.name_hash(revision),base.name_hash(family))
}

package_plugin_units :: proc(root,work,revision:string,target:online.Release_Target,units:^[dynamic]Package_Unit) -> bool {
    context.allocator=context.temp_allocator
    paths:=engine_paths(work,.Release)
    for opt in ([2]project.Optimization{.Minimal,.Speed}) {
        scratch:=project.path(work,fmt.tprintf("plugins-%v",opt))
        if os.make_directory_all(scratch)!=nil {return false}
        m:=project.manifest_default("plugins")
        m.build.optimization=opt
        if project.manifest_write(project.path(scratch,project.PROJECT_FILE),&m).code!=.None {return false}
        p,e:=project.open(scratch,root,engine_plugin_parts={.Runtime,.Editor})
        if e.code!=.None {return false}
        defer project.close(&p)
        libs:=plugin_libraries(&p,false)
        for &lib,index in libs {
            lib.build=package_plugin_key(revision,lib.family)
            plugin_library_name(scratch,&lib,lib.build)
            folder:=project.path(paths.folder,"plugins")
            lib.linked=project.path(folder,package_library(lib.file,target,true))
            if errors,_:=plugin_library_prepare(&lib,nil);len(errors)>0 {fmt.eprintln(errors);return false}
            args:=make([dynamic]string)
            collections:=engine_collection_flags(paths.decl)
            append(&args,..collections[:])
            append(&args,fmt.tprintf("-collection:%s=%s",STAGE_COLLECTION,lib.stage),
                   fmt.tprintf("-collection:plugins=%s",plugins_decl(scratch,plugins_mode(&p,false))),
                   opt==.Minimal?"-o:minimal":"-o:speed")
            imports:=make([dynamic]string)
            for before in libs[:index] {
                if slice.contains(lib.needs,before.path) {
                    append(&imports,project.path(folder,package_library(before.file,target)))
                }
            }
            append(units,Package_Unit{project.path(lib.stage,PLUGIN_ENTRY),
                   project.path(folder,package_library(lib.file,target)),args[:],true,imports[:]})
        }
    }
    return true
}

// Regenerate after relocation so #load paths point into the installed sources.
package_declarations :: proc(out:string,target:online.Release_Target) -> bool {
    context.allocator=context.temp_allocator
    paths:=engine_paths(out,.Release)
    for lib in engine_libraries(.Release) {
        linked:=project.path(paths.folder,package_library(lib.file,target,true))
        errors,_:=declare({root=out,packages=lib.packages,binary="mirai",library=linked,
            stage=paths.stage,decl=paths.decl,staged=STAGE_COLLECTION,names=true})
        if len(errors)>0 {fmt.eprintln(errors);return false}
    }
    return os.remove_all(paths.stage)==nil && declared_write(paths.decl,paths.declared)
}
