package build

import "core:os"
import "core:slice"
import "core:strings"
import "mirai:project"

// Prepared target libraries. Empty for the native compiler and linker.
Cross_Game :: struct {
    folder:string,
    windows:bool,
}

@(private)
cross_flags :: proc(job:^Job) -> [dynamic]string {
    a:=context.temp_allocator
    deps:=job.cross.folder
    args:=make([dynamic]string,a)
    if job.cross.windows {
        append(&args,project.path(deps,"ziglang/zig",allocator=a),"cc","-target",
            "x86_64-windows-gnu","-municode","-s","-luser32","-lws2_32","-lshell32",
            "-lole32","-ladvapi32","-lbcrypt","-lwinmm","-ldwmapi","-ldbghelp",
            "-liphlpapi","-ldnsapi","-lapi-ms-win-core-synch-l1-2-0","-lpsapi","-lgdi32",
            project.path(deps,"SDL3.lib",allocator=a),project.path(deps,"ms.obj",allocator=a))
    } else {
        append(&args,"ld64.lld","-Z","-arch","arm64","-platform_version","macos","13.0","13.0",
            "-rpath","@executable_path","-adhoc_codesign",project.path(deps,"SDL3",allocator=a),
            project.path(deps,"ziglang/lib/libc/darwin/libSystem.tbd",allocator=a))
    }
    return args
}

@(private)
job_build_flags :: proc(job:^Job) -> []string {
    if job.cross.folder=="" {return job.flags}
    args:=cross_flags(job)
    stamp:=project.path(job.cross.folder,".ready",allocator=context.temp_allocator)
    key,_:=os.read_entire_file(stamp,context.temp_allocator)
    append(&args,string(key))
    append(&args,..job.flags)
    return args[:]
}

@(private)
cross_link :: proc(job:^Job) -> bool {
    a:=context.temp_allocator
    args:=cross_flags(job)
    append(&args,"-o",job.staged)
    start:=len(args)
    for dir in ([]string{job.objects,job.cross.folder}) {
        before:=len(args)
        files,e:=os.read_all_directory_by_path(dir,a)
        if e!=nil {return false}
        for f in files {
            if strings.has_suffix(f.name,".o") || strings.has_suffix(f.name,".a") ||
               strings.has_suffix(f.name,".tbd") {append(&args,f.fullpath)}
        }
        if len(args)==before {return false}
    }
    slice.sort(args[start:])
    return job_spawn(job,{library=-1,staged=job.staged,streams=job.stream_files},args[:])
}
