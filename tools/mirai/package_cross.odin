package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "mirai:cook/build"
import "mirai:online"
import "mirai:project"

Package_Plan :: struct {
    work,compiler,kit,target,attributes:string,
    link:[]string,
    libs:[4]C_Library,
    units:[]build.Package_Unit,
}

package_cross :: proc(root,work,revision:string,kit:build.Cross_Game,play:bool) -> bool {
    context.allocator=context.temp_allocator
    units,ok:=build.package_engine_units(root,work,kit.target,play)
    if !ok {return false}
    paths:=build.engine_paths(work,.Release)
    ext:=kit.target==.Windows_X86_64?".exe":""
    flags:=build.engine_collection_flags(root)
    if play {
        scratch:=join(work,"app")
        if os.make_directory_all(scratch)!=nil {return false}
        m:=project.manifest_default("Mirai Play")
        m.build.optimization=.Speed
        if project.manifest_write(join(scratch,project.PROJECT_FILE),&m).code!=.None {return false}
        p,e:=project.open(scratch,root)
        if e.code!=.None {return false}
        defer project.close(&p)
        if gen,written:=build.world_write_files(&p);!written {fmt.eprintln(gen.errors);return false}
        decl:=build.engine_collection_flags(paths.decl)
        args:=make([dynamic]string)
        append(&args,..decl[:])
        append(&args,fmt.tprintf("-collection:generated=%s",build.generated_root(scratch)))
        append(&units,build.Package_Unit{build.generated_folder(scratch,.Editor),
            join(scratch,".mirai",build.package_library("editor",kit.target)),args[:],true,nil})
        append(&units,build.Package_Unit{MACOS_PLAY_APP.source,join(work,fmt.tprintf("MiraiPlay%s",ext)),flags[:],false,nil})
    } else {
        if !build.package_plugin_units(root,work,revision,kit.target,&units) {return false}
        append(&units,build.Package_Unit{"tools/mirai",join(work,"bin",fmt.tprintf("mirai%s",ext)),flags[:],false,nil})
        if kit.target==.Darwin_Arm64 {
            append(&units,build.Package_Unit{MACOS_EDITOR_APP.source,join(work,"Mirai"),flags[:],false,nil})
        }
    }
    labels:=online.RELEASE_TARGETS
    plan:=Package_Plan{work,odin_executable(root),kit.folder,labels[kit.target],build.CUSTOM_ATTRIBUTES,
        build.cross_flags(kit,true)[:],c_libraries(),units[:]}
    data,err:=json.marshal(plan,allocator=context.temp_allocator)
    file:=join(work,"package.json")
    if err!=nil || os.write_entire_file(file,data)!=nil {return false}
    return run(root,{game_uv(root),"run","--script",join(root,"scripts/package_build.py"),file})==0
}
