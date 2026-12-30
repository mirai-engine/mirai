package main

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "mirai:cook/build"
import "mirai:cook/shaders"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:online"
import "mirai:std/base"
import "mirai:std/subprocess"

PACKAGE_USAGE :: "package (engine | play) --out <folder>"

// What a package of the engine takes of what git keeps: the sources the
// generator of a world reads and a shipped game compiles, the shaders the
// projects compile with, the templates, the recipes of Create, the skills of
// the agents, the game documentation mirai docs serves, the license of the
// engine and the notices of what it carries of others. The declarations bring
// the files they load. Tools and tests stay behind. Schema generation reads
// source declarations across all engine layers, including editor imports.
@(private="file")
PACKAGE_TRACKED :: [?]string{
    "plugins",
    "shaders","templates","recipes","assets/fonts",".agents/skills","docs/game",
    "LICENSE","NOTICE","THIRD_PARTY_NOTICES.md",
}
// Generated from those sources, and kept by git in no checkout.
@(private="file")
PACKAGE_GENERATED :: [?]string{"render/shaders_gen.odin","shaders/build"}
// What a C library of third_party keeps besides its sources: its binding and its notices.
@(private="file")
PACKAGE_C_LIBRARIES :: [?]string{"third_party/freetype","third_party/stb_vorbis","third_party/ufbx","third_party/sqlite"}
// Of the folder of the Odin compiler, what projects do not use.
@(private="file")
PACKAGE_ODIN_SKIPPED :: [?]string{"examples","tests","misc","docs","src","ci",".git",".github"}
// Where a package puts the compiler under its deps, where workspace.deps_compiler
// looks: on Linux with the C libraries of vendor compiled, as ODIN_ROOT.
@(private="file")
PACKAGE_ODIN :: "linux-amd64/odin" when ODIN_OS==.Linux else "odin/dist"
// Where it puts the tools of SPIR-V, one level under its deps.
@(private="file")
PACKAGE_SPIRV :: "spirv-tools"

// mirai package engine --out <folder>: this checkout as an installed engine
// (project.ENGINE_FILE), for whoever builds projects and not the engine: the
// binaries of the engine built --release, the tool, the compiler, Slang and the
// tools of SPIR-V, SDL3, the sources the generator and a shipped game read,
// the shaders, the templates and the skills, and the libraries of the plugins
// of the engine for every project without defines nor debug information, at
// minimal and at speed. The workflow of the releases archives the folder.
cmd_package :: proc(root:string,args:[]string) -> int {
    if len(args)!=3 || (args[0]!="engine" && args[0]!="play") || args[1]!="--out" || args[2]=="" {
        fmt.eprintfln("Usage: mirai %s",PACKAGE_USAGE)
        return 2
    }
    out:=project.path_absolute(args[2])
    if os.exists(out) {
        entries,error:=os.read_all_directory_by_path(out,context.temp_allocator)
        if !os.is_dir(out) || error!=nil || len(entries)>0 {fmt.eprintfln("mirai package: %s already exists and is not an empty folder",out);return 1}
    }
    if args[0]=="play" {return package_play(root,out)}

    // What it takes from the deps of this checkout, found before anything is built.
    deps:=workspace.deps_folder(root)
    compiler,compiler_found:=build.compiler_find(root)
    if !compiler_found {fmt.eprintfln("mirai package: cannot find the Odin compiler; install Odin %s in .deps/odin/dist",build.ODIN_RELEASE);return 1}
    slangc,slang_found:=shaders.tool_find(root,.Slangc)
    slang:=filepath.dir(filepath.dir(slangc))
    if !slang_found || !project.path_same(slang,join(deps,"slang")) {fmt.eprintfln("mirai package: the package carries the Slang of %s/slang: mirai setup slang",deps);return 1}
    spirv:[2]string
    for tool,i in ([2]shaders.Tool{.Spirv_Val,.Spirv_Cross}) {
        found:bool
        if spirv[i],found=shaders.tool_find(root,tool);!found {fmt.eprintfln("mirai package: cannot find %v; the Vulkan SDK brings spirv-val and spirv-cross",tool);return 1}
    }
    sdl:=build.sdl_deps_folder(root)
    when ODIN_OS==.Linux {
        if sdl=="" {fmt.eprintln("mirai package: SDL3 is not under .deps/linux-amd64: uv run scripts/setup_linux_deps.py");return 1}
    } else when ODIN_OS==.Darwin {
        if sdl=="" {fmt.eprintln("mirai package: the package needs an SDL3 it can carry, which Homebrew's is not: uv run scripts/setup_macos_deps.py");return 1}
    }
    if tools_out:=fmt.tprintf("%s.tools",out);os.exists(tools_out) {
        fmt.eprintfln("Cannot create %s. Choose a fresh package output.",tools_out)
        return 1
    }
    revision:=build.engine_revision(root,require_clean=true)
    if revision=="" {fmt.eprintln("mirai package: a clean Git revision is required for engine sources");return 1}

    lock:=build_lock(root,"package engine")
    defer workspace.lock_release(&lock)
    engine_release("",build.engine_paths(root,.Release,context.temp_allocator).folder,"package engine")
    if !ensure_runtime_dependencies(root) {fmt.eprintln("mirai package: the C libraries could not be built; mirai deps shows why");return 1}
    if code:=engine_report(build.engine_build({engine_root=root,mode=.Release,backends={.Vulkan,.Metal}}),root);code!=0 {return code}

    fmt.printfln("mirai package: writing %s",out)
    from:=build.engine_paths(root,.Release,context.temp_allocator)
    to:=build.engine_paths(out,.Release,context.temp_allocator)
    if !package_sources(root,out,from.decl) {return 1}
    if !package_binaries(from.folder,to.folder) {fmt.eprintfln("mirai package: could not copy %s",from.folder);return 1}
    odin_version:=package_odin(compiler,join(out,".deps",PACKAGE_ODIN))
    if odin_version=="" {fmt.eprintfln("mirai package: could not copy the compiler of %s",compiler);return 1}
    if !package_game_tools(root,out) {
        fmt.eprintln("mirai package: could not prepare the desktop game tools")
        return 1
    }
    if !package_slang(slang,join(out,".deps","slang")) {fmt.eprintfln("mirai package: could not copy %s",slang);return 1}
    if !package_spirv(spirv[:],join(out,".deps",PACKAGE_SPIRV)) {fmt.eprintln("mirai package: could not copy the tools of SPIR-V");return 1}
    if sdl!="" && base.copy_directory_all(join(out,".deps",sdl),join(deps,sdl))!=nil {fmt.eprintfln("mirai package: could not copy %s/%s",deps,sdl);return 1}

    // The tool, built for speed: it is what people run.
    if os.make_directory_all(join(out,"bin"))!=nil {fmt.eprintfln("mirai package: could not write to %s",out);return 1}
    sources:=join(root,"bin",fmt.aprintf(".package-%d.sources.json",os.get_pid()))
    defer os.remove(sources)
    command:=tool_command(root,"tools/mirai","-o:speed",join(out,"bin",fmt.aprintf("mirai%s",project.EXECUTABLE_SUFFIX)),sources)
    if code:=run_compiler(root,command[:],"mirai package engine");code!=0 {return code}

    when ODIN_OS==.Darwin {
        if !package_macos_app(root,out) {return 1}
    }

    m:project.Engine_Manifest
    base.text_set(m.version[:],project.ENGINE_VERSION)
    base.text_set(m.commit[:],revision)
    base.text_set(m.platform[:],project.ENGINE_PLATFORM)
    base.text_set(m.odin[:],odin_version)
    if version,answered:=shaders.slang_version(slangc,context.temp_allocator);answered {base.text_set(m.slang[:],version)}
    if error:=project.engine_manifest_write(out,&m);error.code!=.None {fmt.eprintfln("mirai package: could not write %s",project.ENGINE_FILE);return 1}

    // The plugin libraries, built by the engine just packaged: their fingerprints are those of its projects.
    if !package_plugins(out) {return 1}
    _=os.remove_all(join(out,".mirai","tmp"))
    // Only the plugin libraries are reusable. The two synthetic projects never ship.
    for folder in ([]string{"targets",shaders.CACHE_NAME,"locks"}) {
        path:=join(out,".mirai/cache",folder)
        if os.is_dir(path) && os.remove_all(path)!=nil {
            fmt.eprintfln("mirai package: cannot remove temporary cache %s",path)
            return 1
        }
    }

    total:i64
    files:=0
    walker:=os.walker_create(out)
    defer os.walker_destroy(&walker)
    for info in os.walker_walk(&walker) {
        if info.type==.Regular {total+=info.size;files+=1}
    }
    fmt.printfln("%s ready: engine %s for %s, %d files, %.0f MB",out,project.ENGINE_VERSION,project.ENGINE_PLATFORM,files,f64(total)/(1<<20))
    return 0
}

// mirai package play --out <folder>: Mirai Play, the standalone player launcher
// (Explore, Friends, Account, Settings) without the editor, compiler, Slang,
// templates, plugins or game tools. Runs immediately without a C/system linker.
@(private="file")
package_play :: proc(root,out:string) -> int {
    compiler,compiler_found:=build.compiler_find(root)
    if !compiler_found {fmt.eprintfln("mirai package: cannot find the Odin compiler; install Odin %s in .deps/odin/dist",build.ODIN_RELEASE);return 1}
    sdl:=build.sdl_deps_folder(root)
    when ODIN_OS==.Linux {
        if sdl=="" {fmt.eprintln("mirai package: SDL3 is not under .deps/linux-amd64: uv run scripts/setup_linux_deps.py");return 1}
    } else when ODIN_OS==.Darwin {
        if sdl=="" {fmt.eprintln("mirai package: the package needs an SDL3 it can carry, which Homebrew's is not: uv run scripts/setup_macos_deps.py");return 1}
    }
    revision:=build.engine_revision(root,require_clean=true)
    if revision=="" {fmt.eprintln("mirai package: a clean Git revision is required for engine sources");return 1}

    lock:=build_lock(root,"package play")
    defer workspace.lock_release(&lock)
    engine_release("",build.engine_paths(root,.Release,context.temp_allocator).folder,"package play")
    if !ensure_runtime_dependencies(root) {fmt.eprintln("mirai package: the C libraries could not be built; mirai deps shows why");return 1}
    if code:=engine_report(build.engine_build({engine_root=root,mode=.Release,backends={shaders.HOST_BACKEND}}),root);code!=0 {return code}

    fmt.printfln("mirai package: writing Mirai Play to %s",out)
    from:=build.engine_paths(root,.Release,context.temp_allocator)
    to:=build.engine_paths(out,.Release,context.temp_allocator)
    if !package_play_binaries(from.folder,to.folder) {fmt.eprintfln("mirai package: could not copy %s",from.folder);return 1}
    // The compiled stages and catalogs are flat. include/ and cook/ are build inputs.
    stages,read_error:=os.read_all_directory_by_path(join(root,"shaders","build"),context.temp_allocator)
    if read_error!=nil {
        fmt.eprintln("mirai package: could not copy shaders/build")
        return 1
    }
    for stage in stages {
        if stage.type!=.Regular {continue}
        if !package_copy(stage.fullpath,join(out,"shaders","build",stage.name)) {return 1}
    }
    if base.copy_directory_all(join(out,"assets","fonts"),join(root,"assets","fonts"))!=nil {
        fmt.eprintln("mirai package: could not copy assets/fonts")
        return 1
    }
    for notice in ([3]string{"LICENSE","NOTICE","THIRD_PARTY_NOTICES.md"}) {
        if !package_copy(join(root,notice),join(out,notice)) {return 1}
    }
    // Build the minimal empty launcher project library once against the release engine.
    scratch:=join(root,"bin",fmt.tprintf(".package-play-%d",os.get_pid()))
    _=os.remove_all(scratch)
    defer os.remove_all(scratch)
    if os.make_directory_all(scratch)!=nil {fmt.eprintfln("mirai package: could not create %s",scratch);return 1}
    app_manifest:=project.manifest_default("Mirai Play")
    app_manifest.build.optimization=.Speed
    if error:=project.manifest_write(join(scratch,project.PROJECT_FILE),&app_manifest);error.code!=.None {
        fmt.eprintfln("mirai package: %s",project_error_text(scratch,error))
        return 1
    }
    p,open_err:=project.open(scratch,root)
    if open_err.code!=.None {fmt.eprintfln("mirai package: %s",project_error_text(scratch,open_err));return 1}
    defer project.close(&p)
    job:=build.job_run({project=&p,target=.Editor,compiler=compiler,engine=.Release})
    defer build.job_destroy(job)
    for diagnostic in job.result.diagnostics {
        fmt.eprintfln("%s(%d:%d) %s: %s",diagnostic.file,diagnostic.line,diagnostic.column,diagnostic.severity==.Error?"Error":"Warning",diagnostic.message)
    }
    if job.result.status==.Failed {
        if job.result.text!="" {fmt.eprintln(job.result.text)}
        fmt.eprintfln("mirai package: launcher library build failed (%v)",job.result.failure)
        return 1
    }
    app_dir:=join(out,"app")
    if !package_copy(join(scratch,project.PROJECT_FILE),join(app_dir,project.PROJECT_FILE)) {return 1}
    lib_from:=project.project_library(scratch,"editor",context.temp_allocator)
    lib_to:=project.project_library(app_dir,"editor",context.temp_allocator)
    if !package_copy(lib_from,lib_to) {return 1}

    when ODIN_OS==.Darwin {
        if !package_macos_app(root,out,MACOS_PLAY_APP) {return 1}
    } else {
        sources:=join(root,"bin",fmt.aprintf(".package-play-exe-%d.sources.json",os.get_pid()))
        defer os.remove(sources)
        exe:=join(out,fmt.aprintf("MiraiPlay%s",project.EXECUTABLE_SUFFIX))
        command:=tool_command(root,"tools/mirai/play_launcher","-o:speed",exe,sources)
        if code:=run_compiler(root,command[:],"mirai package play (MiraiPlay)");code!=0 {return code}
    }

    m:project.Engine_Manifest
    base.text_set(m.version[:],project.ENGINE_VERSION)
    base.text_set(m.commit[:],revision)
    base.text_set(m.platform[:],project.ENGINE_PLATFORM)
    if error:=project.engine_manifest_write(out,&m);error.code!=.None {fmt.eprintfln("mirai package: could not write %s",project.ENGINE_FILE);return 1}

    total:i64
    files:=0
    walker:=os.walker_create(out)
    defer os.walker_destroy(&walker)
    for info in os.walker_walk(&walker) {
        if info.type==.Regular {total+=info.size;files+=1}
    }
    fmt.printfln("%s ready: Mirai Play %s for %s, %d files, %.0f MB",out,project.ENGINE_VERSION,project.ENGINE_PLATFORM,files,f64(total)/(1<<20))
    return 0
}

// Runtime-only binaries needed by Mirai Play: mirai-editor, engine.stamp and
// shared libraries. Drops mirai-player, mirai-import, mirai-author, decl/,
// import libraries and debug symbols.
@(private)
package_play_binaries :: proc(from,to:string) -> bool {
    if os.make_directory_all(to)!=nil {return false}
    entries,error:=os.read_all_directory_by_path(from,context.temp_allocator)
    if error!=nil {return false}
    editor_name:="mirai-editor.exe" when ODIN_OS==.Windows else "mirai-editor"
    for entry in entries {
        if entry.type==.Directory {continue}
        name:=entry.name
        lower:=strings.to_lower(name,context.temp_allocator)
        shared:=strings.has_suffix(lower,".dll") || strings.has_suffix(lower,".dylib") ||
                strings.has_suffix(lower,".so") || strings.contains(lower,".so.")
        if name!=editor_name && name!="engine.stamp" && !shared {continue}
        dest:=join(to,name)
        if entry.type==.Symlink {
            target,e:=os.read_link(entry.fullpath,context.temp_allocator)
            if e!=nil || os.symlink(target,dest)!=nil {return false}
        } else if os.copy_file(dest,entry.fullpath)!=nil {
            return false
        }
    }
    return true
}

@(private)
package_tracked_paths :: proc() -> []string {
    tracked:=PACKAGE_TRACKED
    paths:=make([dynamic]string,0,len(tracked)+len(build.ENGINE_PACKAGES),context.temp_allocator)
    append(&paths,..tracked[:])
    for pkg in build.ENGINE_PACKAGES {append(&paths,pkg.path)}
    return paths[:]
}

// Tracked and generated sources, resources the declarations load, and the C libraries.
@(private="file")
package_sources :: proc(root,out,decl:string) -> bool {
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,"git","-C",root,"ls-files","-z","--")
    append(&command,..package_tracked_paths())
    state,listed,said,error:=subprocess.exec({command=command[:]},context.allocator)
    if error!=nil || state.exit_code!=0 {fmt.eprintfln("mirai package: git ls-files failed: %s",strings.trim_space(string(said)));return false}
    copied:=0
    rest:=string(listed)
    for file in strings.split_iterator(&rest,"\x00") {
        if file=="" || strings.has_suffix(file,"_test.odin") || strings.contains(file,"testdata/") {continue}
        // Of a C library, what sits at its top but its sources: they are in the library already built.
        if package_c_source(file) {continue}
        // A file git keeps but this checkout deleted is not packaged.
        if !os.is_file(join(root,file)) {continue}
        if !package_copy(join(root,file),join(out,file)) {return false}
        copied+=1
    }
    for generated in PACKAGE_GENERATED {
        from:=join(root,generated)
        if os.is_dir(from) {
            if base.copy_directory_all(join(out,generated),from)!=nil {fmt.eprintfln("mirai package: could not copy %s",from);return false}
        } else if !package_copy(from,join(out,generated)) {
            return false
        }
    }
    resources,failed,resource_error:=build.declared_resources(decl)
    if resource_error!=nil {
        fmt.eprintfln("mirai package: could not read declarations in %s: %v",failed,resource_error)
        return false
    }
    for from in resources {
        relative,relative_error:=filepath.rel(root,from,context.temp_allocator)
        relative,_=strings.replace_all(relative,"\\","/",context.temp_allocator)
        if relative_error!=nil || relative==".." || strings.has_prefix(relative,"../") {
            fmt.eprintfln("mirai package: a declaration loads %s outside the engine",from)
            return false
        }
        to:=join(out,relative)
        if !os.is_file(to) && !package_copy(from,to) {return false}
    }
    for library in c_libraries() {
        files:=c_library_files(root,library)
        built:=fmt.tprintf("third_party/%s/%s",library.name,filepath.base(files.directory))
        for file in ([2]string{files.library,files.key}) {
            if !package_copy(file,join(out,built,filepath.base(file))) {return false}
        }
    }
    fmt.printfln("mirai package: %d sources",copied)
    return true
}

// A file of a C library that its built library replaces: one in a folder of
// it, or a source of C at its top.
@(private)
package_c_source :: proc(file:string) -> bool {
    for library in PACKAGE_C_LIBRARIES {
        if len(file)<=len(library) || !strings.has_prefix(file,library) || file[len(library)]!='/' {continue}
        rest:=file[len(library)+1:]
        return strings.contains(rest,"/") || strings.has_suffix(rest,".c") || strings.has_suffix(rest,".h")
    }
    return false
}

@(private="file")
package_copy :: proc(from,to:string) -> bool {
    folder:=filepath.dir(to)
    if os.make_directory_all(folder)!=nil || os.copy_file(to,from)!=nil {
        fmt.eprintfln("mirai package: could not copy %s to %s%s",from,to,len(to)>=260 && ODIN_OS==.Windows?": the path is longer than Windows allows; package into a shorter folder":"")
        return false
    }
    return true
}

// What projects and programs use of the binaries of the engine: the
// libraries and what links against them, the programs, their debug
// information, SDL3, the stamp and the declarations. Not the stages, the
// sources of the programs nor what the linker leaves.
@(private="file")
package_binaries :: proc(from,to:string) -> bool {
    if os.make_directory_all(to)!=nil {return false}
    entries,error:=os.read_all_directory_by_path(from,context.temp_allocator)
    if error!=nil {return false}
    for entry in entries {
        if entry.type==.Directory {continue}
        if strings.has_suffix(entry.name,".obj") || strings.has_suffix(entry.name,".o") || strings.has_suffix(entry.name,".exp") || strings.has_suffix(entry.name,".ilk") {continue}
        if os.copy_file(join(to,entry.name),entry.fullpath)!=nil {return false}
    }
    return base.copy_directory_all(join(to,"decl"),join(from,"decl"))==nil
}

// Copies the folder of the compiler without what projects do not use and,
// when ODIN_ROOT is elsewhere with the C libraries of vendor compiled
// (platform_environment on Linux), that vendor over its own. The release of
// the compiler; "" when it fails.
@(private="file")
package_odin :: proc(compiler,to:string) -> string {
    folder:=filepath.dir(compiler)
    entries,error:=os.read_all_directory_by_path(folder,context.temp_allocator)
    if error!=nil || os.make_directory_all(to)!=nil {return ""}
    skipped:=PACKAGE_ODIN_SKIPPED
    copy: for entry in entries {
        for name in skipped {if entry.name==name {continue copy}}
        target:=join(to,entry.name)
        if entry.type==.Directory {
            if base.copy_directory_all(target,entry.fullpath)!=nil {return ""}
        } else if os.copy_file(target,entry.fullpath)!=nil {
            return ""
        }
    }
    odin_root,_:=os.lookup_env("ODIN_ROOT",context.temp_allocator)
    if odin_root!="" && !project.path_same(odin_root,folder) && os.is_dir(join(odin_root,"vendor")) {
        if base.copy_directory_all(join(to,"vendor"),join(odin_root,"vendor"))!=nil {return ""}
    }
    _,said,_,run_error:=subprocess.exec({command={compiler,"version"}},context.temp_allocator)
    fields:=strings.fields(string(said),context.temp_allocator)
    if run_error!=nil || len(fields)==0 {return ""}
    return strings.clone(fields[len(fields)-1])
}

// Mirai emits SPIR-V for both backends. slangc and the compiler workers need the
// compiler, its GLSL module and the dynamically loaded SPIR-V optimizer.
@(private)
package_slang :: proc(from,to:string) -> bool {
    exe:=join("bin","slangc"+project.EXECUTABLE_SUFFIX)
    if !package_copy(join(from,exe),join(to,exe)) {return false}
    for file in ([]string{"LICENSE","README.md"}) {
        if !package_copy(join(from,file),join(to,file)) {return false}
    }
    for dir in ([]string{"LICENSES","third-party-notices"}) {
        if base.copy_directory_all(join(to,dir),join(from,dir))!=nil {return false}
    }
    when ODIN_OS==.Windows {
        for file in ([]string{"slang.dll","slang-compiler.dll","slang-glslang.dll","slang-glsl-module.dll"}) {
            if !package_copy(join(from,"bin",file),join(to,"bin",file)) {return false}
        }
        return true
    } else {
        entry:="libslang.dylib" when ODIN_OS==.Darwin else "libslang.so"
        libs,err:=os.read_all_directory_by_path(join(from,"lib"),context.temp_allocator)
        if err!=nil || os.make_directory_all(join(to,"lib"))!=nil {return false}
        optimizer,module:=false,false
        for lib in libs {
            if strings.has_prefix(lib.name,"libslang-glslang-") {optimizer=true}
            else if strings.has_prefix(lib.name,"libslang-glsl-module-") {module=true}
            else if lib.name!=entry && !strings.has_prefix(lib.name,"libslang-compiler.") {continue}
            dest:=join(to,"lib",lib.name)
            if lib.type==.Symlink {
                name,e:=os.read_link(lib.fullpath,context.temp_allocator)
                if e!=nil || os.base(name)!=name || os.symlink(name,dest)!=nil {return false}
            } else if !package_copy(lib.fullpath,dest) {return false}
        }
        return optimizer && module && os.is_file(join(to,"lib",entry))
    }
}

// The tools of SPIR-V side by side, each with the libraries of SPIR-V of its
// folder that it may load, and the licenses of its folder and of the one above.
@(private="file")
package_spirv :: proc(tools:[]string,to:string) -> bool {
    if os.make_directory_all(to)!=nil {return false}
    for tool in tools {
        if os.copy_file(join(to,filepath.base(tool)),tool)!=nil {return false}
        folder:=filepath.dir(tool)
        for searched,above in ([2]string{folder,filepath.dir(folder)}) {
            entries,_:=os.read_all_directory_by_path(searched,context.temp_allocator)
            for entry in entries {
                if entry.type==.Directory {continue}
                name:=strings.to_lower(entry.name,context.temp_allocator)
                library:=strings.has_suffix(name,".dll") || strings.has_suffix(name,".dylib") || strings.contains(name,".so")
                license:=strings.has_prefix(name,"license")
                if !license && (above==1 || !library || !strings.contains(name,"spirv")) {continue}
                if os.copy_file(join(to,entry.name),entry.fullpath)!=nil {return false}
            }
        }
    }
    return true
}

// Builds the libraries of every plugin of the engine at out into its shared
// cache, at minimal and at speed, through a project that activates them all:
// a project of that engine with the same flags takes them from there.
@(private="file")
package_plugins :: proc(out:string) -> bool {
    compiler,found:=workspace.deps_compiler(out,context.temp_allocator)
    if !found {fmt.eprintfln("mirai package: %s has no compiler",out);return false}
    m:=project.manifest_default("plugins")
    for optimization in ([2]project.Optimization{.Minimal,.Speed}) {
        scratch:=join(out,".mirai","tmp",fmt.tprintf("plugins-%v",optimization))
        _=os.remove_all(scratch)
        if os.make_directory_all(scratch)!=nil {fmt.eprintfln("mirai package: could not write to %s",scratch);return false}
        m.build.optimization=optimization
        if error:=project.manifest_write(join(scratch,project.PROJECT_FILE),&m);error.code!=.None {fmt.eprintfln("mirai package: %s",project_error_text(scratch,error));return false}
        p,error:=project.open(scratch,out,engine_plugin_parts={.Runtime,.Editor})
        if error.code!=.None {fmt.eprintfln("mirai package: %s",project_error_text(scratch,error));return false}
        defer project.close(&p)
        job:=build.job_run({project=&p,target=.Editor,compiler=compiler,engine=build.ENGINE_MODE_INSTALLED})
        defer build.job_destroy(job)
        result:=&job.result
        for diagnostic in result.diagnostics {
            fmt.eprintfln("%s(%d:%d) %s: %s",diagnostic.file,diagnostic.line,diagnostic.column,diagnostic.severity==.Error?"Error":"Warning",diagnostic.message)
        }
        if result.status==.Failed {
            if result.text!="" {fmt.eprintln(result.text)}
            fmt.eprintfln("mirai package: the plugin libraries at %v failed (%v)",optimization,result.failure)
            return false
        }
        fmt.printfln("mirai package: %d plugin libraries at %v in %.1f s",result.plugins_built,optimization,result.seconds)
    }
    return true
}

// Separate release assets let the editor fetch only the selected runtimes.
package_game_tools :: proc(root,out:string) -> (ok:bool) {
    archives:Game_Archives
    dest:=fmt.tprintf("%s.tools",out)
    if base.folder_create_new(dest)!=nil {
        fmt.eprintfln("Cannot create %s. Choose a fresh package output.",dest)
        return false
    }
    defer if !ok {os.remove_all(dest)}
    vendor:=join(out,".deps",PACKAGE_ODIN,"vendor")
    for _,target in online.RELEASE_TARGETS {
        archive:=join(dest,game_asset(target))
        kit,ready:=cross_prepare(root,target,archive)
        if !ready {return false}
        data,e:=os.read_entire_file(archive,context.temp_allocator)
        if e!=nil || len(data)==0 {return false}
        archives[target]={shaders.sha_of(data,context.temp_allocator),i64(len(data))}
        // The bindings check the presence of these imports before emitting target objects.
        for stem in ([]string{"stb_image","stb_image_resize2","stb_image_write"}) {
            sub:="stb/lib" if target!=.Darwin_Arm64 else "stb/lib/darwin"
            file:=fmt.tprintf("%s%s",stem,target==.Windows_X86_64?".lib":".a")
            to:=join(vendor,sub,file)
            if !os.is_file(to) && !package_copy(join(kit.folder,"odin/vendor",sub,file),to) {return false}
        }
        if target==.Windows_X86_64 && !os.is_file(join(vendor,"sdl3/SDL3.lib")) &&
           !package_copy(join(kit.folder,"SDL3.lib"),join(vendor,"sdl3/SDL3.lib")) {return false}
    }
    data,e:=json.marshal(archives,allocator=context.temp_allocator)
    return e==nil && os.write_entire_file(join(out,GAME_ARCHIVES),data)==nil
}
