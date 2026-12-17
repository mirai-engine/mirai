package main

import "core:encoding/json"
import "core:fmt"
import "mirai:cook/build"
import "mirai:kai"
import "mirai:project"

Game_Targets :: bit_set[kai.Release_Target]

game_targets :: proc(name:string) -> Game_Targets {
    if name=="" {return {build.release_target()}}
    if name=="all" {return ~Game_Targets{}}
    for label,target in kai.RELEASE_TARGETS {
        if label==name {return {target}}
    }
    return {}
}

game_folder :: proc(out:string,targets:Game_Targets,target:kai.Release_Target) -> string {
    if targets=={target} {return out}
    labels:=kai.RELEASE_TARGETS
    return project.path(out,labels[target],allocator=context.temp_allocator)
}

cross_prepare :: proc(root:string,target:kai.Release_Target) -> (build.Cross_Game,bool) {
    if target==build.release_target() {return {},true}
    when ODIN_OS!=.Linux || ODIN_ARCH!=.amd64 {
        fmt.eprintln("Cross-building games requires a Linux x64 host.")
        return {},false
    } else {
        if target==.Darwin_Arm64 {
            if _,ok:=path_find("ld64.lld");!ok {
                fmt.eprintln("Install LLVM lld (ld64.lld) to link macOS games.")
                return {},false
            }
        }
        labels:=kai.RELEASE_TARGETS
        name:=labels[target]
        spec,err:=json.marshal([]C_Library{c_library_freetype(),c_library_stb_vorbis()},
                              allocator=context.temp_allocator)
        if err!=nil {return {},false}
        fmt.printfln("Preparing %s game dependencies",name)
        if run(root,{"uv","run","--script",join(root,"scripts/setup_game_deps.py"),
                     name,odin_executable(root),string(spec)})!=0 {return {},false}
        return {join(root,"bin/game-deps",name),target==.Windows_X86_64},true
    }
}
