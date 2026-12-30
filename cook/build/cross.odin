package build

import "core:os"
import "core:slice"
import "core:strings"
import "mirai:project"
import "mirai:online"

// Prepared target libraries. Empty for the native compiler and linker.
Cross_Game :: struct {
    folder,zig:string,
    target:online.Release_Target,
}

cross_flags :: proc(cross:Cross_Game,optimized:bool) -> [dynamic]string {
    a:=context.temp_allocator
    deps:=cross.folder
    args:=make([dynamic]string,a)
    append(&args,cross.zig,"cc","-target")
    switch cross.target {
    case .Linux_X86_64:
        append(&args,"x86_64-linux-gnu.2.31","-Wl,-rpath,$ORIGIN","-lm","-ldl","-lpthread",
               project.path(deps,"libSDL3.so.0",allocator=a))
        if optimized {append(&args,"-s")}
    case .Windows_X86_64:
        append(&args,
            "x86_64-windows-gnu","-municode","-s","-luser32","-lws2_32","-lshell32",
            "-lole32","-ladvapi32","-lbcrypt","-lwinmm","-ldwmapi","-ldbghelp",
            "-liphlpapi","-ldnsapi","-lapi-ms-win-core-synch-l1-2-0","-lpsapi","-lgdi32",
            project.path(deps,"SDL3.lib",allocator=a),project.path(deps,"ms.obj",allocator=a))
    case .Darwin_Arm64:
        append(&args,"aarch64-macos.13.0","-nostdlib","-fuse-ld=lld","-Wl,-rpath,@executable_path",
               project.path(deps,"libSDL3.0.dylib",allocator=a))
    }
    return args
}

@(private)
job_build_flags :: proc(job:^Job) -> []string {
    if job.cross.folder=="" {return job.flags}
    args:=cross_flags(job.cross,job.optimized)
    stamp:=project.path(job.cross.folder,".ready",allocator=context.temp_allocator)
    key,_:=os.read_entire_file(stamp,context.temp_allocator)
    append(&args,string(key))
    append(&args,..job.flags)
    return args[:]
}

@(private)
cross_link :: proc(job:^Job) -> bool {
    a:=context.temp_allocator
    args:=cross_flags(job.cross,job.optimized)
    append(&args,"-o",job.staged)
    start:=len(args)
    for dir in ([]string{job.objects,job.cross.folder}) {
        before:=len(args)
        files,e:=os.read_all_directory_by_path(dir,a)
        if e!=nil {return false}
        for f in files {
            if strings.has_suffix(f.name,".o") || dir==job.objects && strings.has_suffix(f.name,".obj") || strings.has_suffix(f.name,".a") ||
               strings.has_suffix(f.name,".tbd") {append(&args,f.fullpath)}
        }
        if len(args)==before {return false}
    }
    slice.sort(args[start:])
    return job_spawn(job,{library=-1,staged=job.staged,streams=job.stream_files},args[:])
}
