package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "mirai:cook/shaders"
import "mirai:cook/workspace"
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

// Install the tool next to the other pinned engine dependencies without touching PATH.
game_uv :: proc(root:string) -> string {
    sums:=#partial [workspace.Target]string{
        .Windows_X64="12c4aa5774d2924cbc8b9b7a6b351951f9dfc5d7f11995742ed558434114bd1d",
        .Macos_Arm64="d905e1a64548255c3ed1235fc933e5f7d0d5b7351d2b458c715d47577fe1412c",
        .Linux_X64="0161ae6528adaf5e9d4520bdbe8d55f88de35a3ee6e1ec2db6da9b0358e859f1",
    }
    if sums[workspace.TARGET]=="" {fmt.eprintln("Unsupported game build host");return ""}
    top:=fmt.tprintf("uv-%s",workspace.target_names().triple)
    asset:=fmt.tprintf("%s.tar.gz",top)
    when ODIN_OS==.Windows {asset=fmt.tprintf("%s.zip",top);top=""}
    version :: "0.13.12"
    p:=shaders.Prebuilt{
        name="uv",version=version,folder="game-uv",asset=asset,top=top,
        url=fmt.tprintf("https://github.com/astral-sh/uv/releases/download/%s/%s",version,asset),
        required="uv"+project.EXECUTABLE_SUFFIX,sha256=sums[workspace.TARGET],
    }
    if msg,ok:=shaders.prebuilt_install(root,p,allocator=context.temp_allocator);!ok {
        fmt.eprintln(msg)
        return ""
    }
    return join(shaders.prebuilt_folder(root,p),p.required)
}

cross_prepare :: proc(root:string,target:kai.Release_Target) -> (build.Cross_Game,bool) {
    labels:=kai.RELEASE_TARGETS
    name:=labels[target]
    if project.engine_installed(root) {
        folder:=join(root,".deps/game",name)
        zig:=join(root,".deps/game/zig","zig"+project.EXECUTABLE_SUFFIX)
        if !os.is_file(zig) || !os.is_file(join(folder,".ready")) {
            fmt.eprintfln("The installed engine lacks the %s game dependencies. Reinstall the engine.",name)
            return {},false
        }
        return {folder,zig,target},true
    }
    uv:=game_uv(root)
    if uv=="" {return {},false}
    spec,err:=json.marshal([]C_Library{c_library_freetype(),c_library_stb_vorbis()},
                          allocator=context.temp_allocator)
    if err!=nil {return {},false}
    fmt.printfln("Preparing %s game dependencies",name)
    if run(root,{uv,"run","--script",join(root,"scripts/setup_game_deps.py"),
                 name,odin_executable(root),string(spec)})!=0 {return {},false}
    folder:=join(root,"bin/game-deps",name)
    zig,e:=os.read_entire_file(join(folder,".zig"),context.temp_allocator)
    if e!=nil || !os.is_file(string(zig)) {fmt.eprintln("Missing Zig compiler");return {},false}
    return {folder,string(zig),target},true
}
