package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "mirai:cook/shaders"
import "mirai:cook/workspace"
import "mirai:cook/build"
import "mirai:kai"
import "mirai:online"
import "mirai:project"

Game_Targets :: bit_set[online.Release_Target]
GAME_TARGET_USAGE :: "TARGET is linux_x86_64, windows_x86_64 or darwin_arm64."

game_targets :: proc(name:string) -> Game_Targets {
    if name=="" {return {build.release_target()}}
    if name=="all" {return ~Game_Targets{}}
    result:Game_Targets
    rest:=name
    if strings.has_suffix(name,",") {return {}}
    for item in strings.split_iterator(&rest,",") {
        before:=result
        for label,target in online.RELEASE_TARGETS {
            if label==item {result+={target}}
        }
        if result==before {return {}}
    }
    return result
}

game_folder :: proc(out:string,targets:Game_Targets,target:online.Release_Target) -> string {
    if targets=={target} {return out}
    labels:=online.RELEASE_TARGETS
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

cross_prepare :: proc(root:string,target:online.Release_Target,archive:="") -> (build.Cross_Game,bool) {
    labels:=online.RELEASE_TARGETS
    name:=labels[target]
    cache:=game_cache()
    zig,_:=game_linker()
    linker:=game_tool_install(root,cache,zig)
    if linker=="" {return {},false}
    executable:=join(linker,zig.required)
    if project.engine_installed(root) {
        runtime,_:=game_runtime(root,target)
        folder:=game_tool_install(root,cache,runtime)
        return {folder,executable,target},folder!=""
    }
    kits:=workspace.cache_folder(root,"game-deps",context.temp_allocator)
    lock,locked:=workspace.lock_acquire(join(kits,"prepare.lock"),name)
    if !locked {fmt.eprintln("Cannot lock the game dependencies cache");return {},false}
    defer workspace.lock_release(&lock)
    uv:=game_uv(root)
    if uv=="" {return {},false}
    spec,err:=json.marshal([]C_Library{c_library_freetype(),c_library_stb_vorbis()},
                          allocator=context.temp_allocator)
    if err!=nil {return {},false}
    fmt.printfln("Preparing %s game dependencies",name)
    if run(root,{uv,"run","--script",join(root,"scripts/setup_game_deps.py"),
                 name,odin_executable(root),string(spec),archive,kits,executable})!=0 {return {},false}
    folder:=game_kit(kits,name)
    if folder=="" {fmt.eprintln("Missing game runtime");return {},false}
    return {folder,executable,target},true
}

game_kit :: proc(kits,name:string) -> string {
    key,e:=os.read_entire_file(join(kits,fmt.tprintf("%s.key",name)),context.temp_allocator)
    hash:[32]u8
    if e!=nil || !kai.hex_parse(string(key),hash[:]) {return ""}
    folder:=join(kits,string(key),name)
    stamp,err:=os.read_entire_file(join(folder,".ready"),context.temp_allocator)
    return folder if err==nil && string(stamp)==string(key) else ""
}

Game_Archive :: struct {
    sha256:string,
    bytes:i64,
}
Game_Archives :: [online.Release_Target]Game_Archive
GAME_ARCHIVES :: ".deps/game-tools.json"

game_asset :: proc(target:online.Release_Target,platform:=project.ENGINE_PLATFORM) -> string {
    names:=online.RELEASE_TARGETS
    return fmt.tprintf("mirai-tools-%s-%s-%s.tar.gz",project.ENGINE_VERSION,
                       platform,names[target])
}

game_cache :: proc() -> string {
    data,e:=os.user_data_dir(context.temp_allocator)
    if e!=nil || data=="" {return ""}
    return join(data,project.USER_ORGANIZATION,"Game tools")
}

game_linker :: proc() -> (p:shaders.Prebuilt,bytes:i64) {
    version :: "0.14.1"
    suffix:=".tar.xz"
    platform,checksum:="",""
    #partial switch workspace.TARGET {
    case .Linux_X64:
        platform,bytes="x86_64-linux",49086504
        checksum="24aeeec8af16c381934a6cd7d95c807a8cb2cf7df9fa40d359aa884195c4716c"
    case .Macos_Arm64:
        platform,bytes="aarch64-macos",45903552
        checksum="39f3dc5e79c22088ce878edc821dedb4ca5a1cd9f5ef915e9b3cc3053e8faefa"
    case .Windows_X64:
        platform,bytes,suffix="x86_64-windows",82229343,".zip"
        checksum="554f5378228923ffd558eac35e21af020c73789d87afeabf4bfd16f2e6feed2c"
    case: return
    }
    top:=fmt.tprintf("zig-%s-%s",platform,version)
    asset:=fmt.tprintf("%s%s",top,suffix)
    p={name="Zig",version=version,folder=top,asset=asset,sha256=checksum,top=top,
       url=fmt.tprintf("https://ziglang.org/download/%s/%s",version,asset),
       required="zig"+project.EXECUTABLE_SUFFIX}
    return
}

game_runtime :: proc(root:string,target:online.Release_Target) -> (p:shaders.Prebuilt,bytes:i64) {
    data,e:=os.read_entire_file(join(root,GAME_ARCHIVES),context.temp_allocator)
    archives:Game_Archives
    if e!=nil || json.unmarshal(data,&archives,allocator=context.temp_allocator)!=nil {return}
    pin:=archives[target]
    digest:[32]u8
    if pin.bytes<=0 || !kai.hex_parse(pin.sha256,digest[:]) || digest=={} {return}
    asset:=game_asset(target)
    version:=project.ENGINE_VERSION
    p={name="Game runtime",version=version,asset=asset,sha256=pin.sha256,
       folder=fmt.tprintf("runtime-%s",pin.sha256),required=".ready",
       url=fmt.tprintf("https://github.com/mirai-engine/mirai/releases/download/v%s/%s",version,asset)}
    return p,pin.bytes
}

game_tool_ready :: proc(cache:string,p:shaders.Prebuilt) -> bool {
    if cache=="" || p.sha256=="" {return false}
    folder:=shaders.prebuilt_folder(cache,p,context.temp_allocator)
    return shaders.prebuilt_installed(folder,p.sha256) && os.is_file(join(folder,p.required))
}

// A release builder may keep the verified archives beside the unpacked engine.
game_local_archive :: proc(root:string,p:shaders.Prebuilt) -> string {
    file:=join(fmt.tprintf("%s.tools",root),p.asset)
    return file if os.is_file(file) else ""
}

// Common download first, then Linux, Windows and macOS. A checkout prepares sources
// locally, so the size of its first download depends on the developer's tool cache.
game_downloads :: proc(root:string) -> (sizes:[4]i64) {
    context.allocator=context.temp_allocator
    cache:=game_cache()
    zig,n:=game_linker()
    if !game_tool_ready(cache,zig) && game_local_archive(root,zig)=="" {sizes[0]=n}
    if !project.engine_installed(root) {
        kits:=workspace.cache_folder(root,"game-deps",context.temp_allocator)
        for name,target in online.RELEASE_TARGETS {
            if game_kit(kits,name)=="" {sizes[1+int(target)]=-1}
        }
        return
    }
    for _,target in online.RELEASE_TARGETS {
        p,size:=game_runtime(root,target)
        if p.asset=="" {sizes[1+int(target)]=-1;continue}
        if !game_tool_ready(cache,p) && game_local_archive(root,p)=="" {sizes[1+int(target)]=size}
    }
    return
}

game_tool_install :: proc(root,cache:string,p:shaders.Prebuilt) -> string {
    if cache=="" || p.asset=="" {
        fmt.eprintln("Cannot locate the game cache or read game-tools.json. Check the engine installation.")
        return ""
    }
    folder:=shaders.prebuilt_folder(cache,p,context.temp_allocator)
    if game_tool_ready(cache,p) {return folder}
    lock,locked:=workspace.lock_acquire(join(cache,"install.lock"),p.asset)
    if !locked {fmt.eprintln("Cannot lock the game tools cache");return ""}
    defer workspace.lock_release(&lock)
    if game_tool_ready(cache,p) {return folder}
    file:=game_local_archive(root,p)
    fmt.printfln("%s %s",file==""?"Downloading":"Installing",p.asset)
    if msg,ok:=shaders.prebuilt_install(cache,p,file,context.temp_allocator);!ok {
        fmt.eprintln(msg)
        return ""
    }
    return folder
}
