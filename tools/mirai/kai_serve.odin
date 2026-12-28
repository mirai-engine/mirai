package main

import "core:fmt"
import "core:os"
import "core:strings"
import "mirai:cook/build"
import ka "mirai:cook/kai"
import "mirai:cook/shaders"
import "mirai:kai/hub"
import "mirai:online/service"

// mirai kai serve: the server of teams, with the accounts, releases and
// matches of Mirai.
kai_serve :: proc(store_root:string,args:[]string) -> int {
    v:service.Service
    return hub.serve_command(args,store_root,service.extension(&v),ka.PROGRAM)
}

// The C library the static linux_arm64 node links: musl, prebuilt, from the
// final Alpine 3.20 package, whose files no longer change.
MUSL_VERSION :: "1.2.5-r4"
MUSL_PREBUILT :: shaders.Prebuilt{
    name="musl (aarch64)",version=MUSL_VERSION,folder="linux-arm64-musl",asset="musl-dev-1.2.5-r4.apk",
    url="https://dl-cdn.alpinelinux.org/alpine/v3.20/main/aarch64/musl-dev-1.2.5-r4.apk",
    sha256="54c60103a486d0d54263289fd0bf89b490514e04b74d5228c346c78089d587e4",
    required="usr/lib/libc.a",concatenated=true,
}

// The compiler's builtins, linked after musl as any C toolchain links them:
// musl's long-double formatting calls compiler-rt's quad-float routines.
COMPILER_RT_PREBUILT :: shaders.Prebuilt{
    name="compiler-rt (aarch64)",version="17.0.6-r1",folder="linux-arm64-compiler-rt",asset="compiler-rt-17.0.6-r1.apk",
    url="https://dl-cdn.alpinelinux.org/alpine/v3.20/main/aarch64/compiler-rt-17.0.6-r1.apk",
    sha256="f07da8ac6f70405d4faac9eca82efade203724b1d49d64294d6a44e6ec6d34bb",
    top="usr/lib/llvm17/lib/clang/17/lib/linux",required="libclang_rt.builtins-aarch64.a",concatenated=true,
}

// The linker of a static linux_arm64 executable: ld.lld in PATH, or
// Homebrew's lld on macOS.
lld_find :: proc() -> (path:string,found:bool) {
    if path,found=path_find("ld.lld");found {return}
    for prefix in ([?]string{"/opt/homebrew/opt","/usr/local/opt"}) {
        entries,e:=os.read_all_directory_by_path(prefix,context.temp_allocator)
        if e!=nil {continue}
        for entry in entries {
            if !strings.has_prefix(entry.name,"lld") {continue}
            candidate:=fmt.tprintf("%s/bin/ld.lld",entry.fullpath)
            if os.is_file(candidate) {return candidate,true}
        }
    }
    return "",false
}

// Builds target as a static linux_arm64 executable at bin/<output>-linux-arm64:
// Odin's objects for the target linked by ld.lld with the pinned musl and compiler-rt.
build_static_linux_arm64 :: proc(root:string,target:Build_Target,debug:bool) -> int {
    output,what:=target.output,fmt.tprintf("mirai build %s --target linux_arm64",target.name)
    lld,has_lld:=lld_find()
    if !has_lld {
        fmt.eprintfln("%s: ld.lld is not in PATH: install LLVM's lld (macOS: brew install lld; Debian and Ubuntu: apt install lld) and build again",what)
        return 1
    }
    for p in ([?]shaders.Prebuilt{MUSL_PREBUILT,COMPILER_RT_PREBUILT}) {
        message,installed:=shaders.prebuilt_install(root,p)
        if !installed {
            fmt.eprintfln("%s: %s",what,message)
            return 1
        }
    }
    musl:=join(shaders.prebuilt_folder(root,MUSL_PREBUILT),"usr","lib")
    bin:=join(root,"bin")
    if os.make_directory_all(bin)!=nil {return 1}
    objects:=join(bin,fmt.aprintf(".%s-linux-arm64-%d",output,os.get_pid()))
    os.make_directory_all(objects)
    defer os.remove_all(objects)
    command:=make([dynamic]string)
    append(&command,odin_executable(root),"build",join(root,target.package_path),"-ignore-unknown-attributes",
        "-target:linux_arm64","-build-mode:obj",debug?"-debug":"-o:speed",fmt.aprintf("-out:%s",join(objects,fmt.tprintf("%s.o",output))))
    collections:=build.engine_collection_flags(root)
    append(&command,..collections[:])
    if code:=run_compiler(root,command[:],what);code!=0 {return code}
    include:=join(shaders.prebuilt_folder(root,MUSL_PREBUILT),"usr","include")
    cc:=make([dynamic]string)
    append(&cc,"clang","--target=aarch64-linux-musl","-nostdlibinc","-isystem",include,
           "-O2","-c",join(root,"third_party","sqlite","sqlite3.c"),"-o",join(objects,"sqlite.o"))
    for def in c_library_sqlite().definitions {append(&cc,fmt.tprintf("-D%s",def))}
    if code:=run(root,cc[:]);code!=0 {return code}
    link:=make([dynamic]string)
    staging:=join(bin,fmt.aprintf(".%s-linux-arm64-build-%d",output,os.get_pid()))
    append(&link,lld,"-static","-o",staging,join(musl,"crt1.o"),join(musl,"crti.o"))
    entries,e:=os.read_all_directory_by_path(objects,context.allocator)
    if e!=nil {return 1}
    for entry in entries {
        if strings.has_suffix(entry.name,".o") {append(&link,entry.fullpath)}
    }
    builtins:=join(shaders.prebuilt_folder(root,COMPILER_RT_PREBUILT),COMPILER_RT_PREBUILT.required)
    append(&link,join(musl,"libc.a"),builtins,join(musl,"crtn.o"))
    if !debug {append(&link,"--strip-all")}
    if code:=run(root,link[:]);code!=0 {
        os.remove(staging)
        fmt.eprintfln("%s: ld.lld did not link it",what)
        return code
    }
    final:=join(bin,fmt.aprintf("%s-linux-arm64",output))
    if os.rename(staging,final)!=nil {
        os.remove(staging)
        fmt.eprintfln("%s: could not replace %s",what,final)
        return 1
    }
    fmt.printfln("%s ready: a static linux_arm64 executable.",final)
    return 0
}
