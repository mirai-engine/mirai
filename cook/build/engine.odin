package build

import "core:fmt"
import "core:hash/xxhash"
import "core:os"
import "mirai:std/subprocess"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:cook/shaders"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"
import "mirai:store"

// The binaries of the engine, each built once per version of what it is
// built from, under <engine>/.mirai/engine/<mode>: those of dev and of
// release stand side by side, so going from one mode to the other builds
// nothing, and every checkout of the repository shares the libraries through
// a cache.
//
//   mirai-<library>  the libraries (engine_libraries), each linked against the ones it needs
//   decl/            the declarations projects compile against instead of those sources
//   engine.declared  what each declaration is with what it reaches (declared.odin)
//   mirai-editor, mirai-player  the programs that load the library of a project
//   mirai-import     the program of mirai import and of the sync of builds, on the libraries of the editor
//   mirai-author     the program of mirai ui and mirai scene, on the libraries of the editor
//   stage/           the copy the libraries are built from (declare.odin)
//
// What is rebuilt is a library, so the mode decides how the packages are cut
// into libraries. Release has one per layer: the compiler optimizes across
// the packages of each. Dev has one per unit: a package that is edited often
// is one of its own, so the body of a procedure compiles its package again and
// nothing else, and those that change little share one, since every library
// pays a compile of the runtime and a link. A package that binds a C library
// linked into it is a unit by itself: the library keeps what a second copy of
// it would not have, so nothing else shares the unit that is never swapped
// (engine_swap).
//
// Each part is built again only for what it reads: a library for its sources
// and for the declarations they name in other libraries, so a change in the
// body of a procedure builds its library and no other, and one of a
// declaration builds, besides, the libraries and the programs that name it or
// something that reaches it.
//
// A define is one value for every library of a build. The defines of a
// project that a #config of the engine reads (engine_defines) build its
// binaries in a folder of their own, <mode>-<hash of them>: a library is
// compiled with the defines its own sources read, and its declarations carry
// the value each #config took, so a define compiles the libraries that read
// it and those that name what it changed, and the cache gives the rest.
//
// A project then compiles its generated world, its game and its plugins
// alone, into a library the editor or the player loads.

// The layers of the packages, cut where no import goes up: the libraries of release.
Engine_Layer :: enum u8 {
    Base,   // what needs no renderer: the standard library, the system, the device and the data core
    Engine, // the rest of what a game or a plugin can import
    Cook,   // engine-time: what imports, cooks and builds
    Editor, // engine-time: the editor
}

@(private)
ENGINE_LAYER_NAMES :: [Engine_Layer]string{.Base="base",.Engine="engine",.Cook="cook",.Editor="editor"}

Engine_Package :: struct {
    layer:Engine_Layer,
    path:string, // relative to the root and to the collection: core, engine/scene
    unit:string, // Dev: the library it shares with the packages beside it. "": one of its own
}

// Every package of the engine with a declaration, each after the ones it
// imports, with its layer. A package goes in the lowest layer that has what
// it imports, or in Cook when only engine-time code uses it; a C library, with
// the package that binds it. The packages of a layer, and those of a unit,
// stand together.
ENGINE_PACKAGES :: [?]Engine_Package{
    {.Base,"std/base","std"},{.Base,"std/subprocess","std"},{.Base,"std/math","std"},{.Base,"std/geom","std"},{.Base,"std/serial","std"},
    {.Base,"std/spatial","std"},{.Base,"std/jobs","std"},{.Base,"std/anim","std"},{.Base,"std/ai","std"},{.Base,"std/pcg","std"},{.Base,"std/input","std"},
    {.Base,"std/ui_format","std"},{.Base,"std/blake3","std"},{.Base,"std/compressor/data","std"},{.Base,"std/diff","std"},{.Base,"std/x86","std"},{.Base,"transport","std"},
    {.Base,"third_party/stb_vorbis","system"},{.Base,"audio","system"},{.Base,"platform","system"},{.Base,"rhi","system"},
    {.Base,"project","system"},{.Base,"store","system"},{.Base,"core",""},

    {.Engine,"asset",""},{.Engine,"net",""},{.Engine,"kai",""},{.Engine,"kai/authority",""},{.Engine,"kai/remote",""},{.Engine,"kai/cache",""},{.Engine,"online",""},{.Engine,"render/abi","render"},{.Engine,"render","render"},{.Engine,"third_party/freetype","freetype"},
    {.Engine,"ui","ui"},{.Engine,"host/uitree","host"},{.Engine,"host",""},{.Engine,"engine/input","engine"},{.Engine,"engine/scene","engine"},{.Engine,"engine/volume","engine"},
    {.Engine,"engine/render","engine"},{.Engine,"engine/audio","engine"},{.Engine,"engine/gui","engine"},{.Engine,"engine/camera","engine"},{.Engine,"engine/save","engine"},

    {.Cook,"third_party/ufbx","ufbx"},{.Cook,"cook/workspace","cook"},{.Cook,"cook/migrate","cook"},{.Cook,"cook/cache","cook"},{.Cook,"cook/install","cook"},{.Cook,"kai/client","cook"},{.Cook,"cook/kai","cook"},{.Cook,"cook/far","cook"},{.Cook,"cook/uitree","cook"},
    {.Cook,"cook/movie","cook"},{.Cook,"cook/textures","cook"},{.Cook,"cook/image","cook"},{.Cook,"cook/rig","cook"},
    {.Cook,"cook/import","cook"},{.Cook,"cook/import/obj","cook"},{.Cook,"cook/import/gltf","cook"},{.Cook,"cook/import/usd","cook"},
    {.Cook,"cook/import/fbx","cook"},{.Cook,"cook/shaders","cook"},
    {.Cook,"cook/build","cook-build"},{.Cook,"cook/records","cook-build"},{.Cook,"cook/author","cook-build"},
    {.Cook,"cook/prefab","cook-build"},{.Cook,"cook/import/sources","cook-build"},{.Cook,"cook/content","cook-build"},

    {.Editor,"third_party/sqlite","sqlite"},{.Editor,"editor/api","editor-parts"},{.Editor,"editor/acp","editor-parts"},{.Editor,"editor/ai_store","editor-parts"},
    {.Editor,"editor/history","editor-parts"},{.Editor,"editor/kit","editor-parts"},{.Editor,"editor",""},
}

@(private)
ENGINE_PACKAGE_COUNT :: len(ENGINE_PACKAGES)

@(private)
engine_package :: proc(index:int) -> string {
    packages:=ENGINE_PACKAGES
    return packages[index].path
}

@(private)
engine_package_index :: proc(path:string) -> (index:int,found:bool) {
    packages:=ENGINE_PACKAGES
    for entry,at in packages {
        if entry.path==path {return at,true}
    }
    return
}

// The packages a game binary can contain: those of the layers that are not engine-time.
engine_runtime_packages :: proc(allocator:=context.allocator) -> []string {
    packages:=ENGINE_PACKAGES
    list:=make([dynamic]string,allocator)
    for entry in packages {
        if entry.layer<.Cook {append(&list,entry.path)}
    }
    return list[:]
}

// A library of the engine in a mode.
Engine_Library :: struct {
    name:string,       // stage/__mirai_<name> the package it is built from
    file:string,       // mirai-<name>, without its extension
    packages:[]string, // in the order of ENGINE_PACKAGES, where they stand together
    first:int,         // the index of the first one: a library imports only packages before its own
}

// The libraries of a mode, each after the ones it needs.
engine_libraries :: proc(mode:Engine_Mode,allocator:=context.allocator) -> []Engine_Library {
    packages,layers:=ENGINE_PACKAGES,ENGINE_LAYER_NAMES
    list:=make([dynamic]Engine_Library,allocator)
    paths:=make([dynamic]string,0,len(packages),allocator)
    previous:=""
    for entry,index in packages {
        name:=layers[entry.layer]
        if mode==.Dev {
            name=entry.unit
            if name=="" {name,_=strings.replace_all(entry.path,"/","-",allocator)}
        }
        append(&paths,entry.path)
        if index>0 && name==previous {
            last:=&list[len(list)-1]
            last.packages=paths[last.first:len(paths)]
            continue
        }
        previous=name
        append(&list,Engine_Library{name=name,file=strings.concatenate({"mirai-",name},allocator),packages=paths[index:index+1],first=index})
    }
    return list[:]
}

// Changes when what declare writes changes, so that binaries built by an
// earlier version are built again.
@(private)
DECLARE_VERSION :: 14

// The collection a stage is compiled as (Declare_Desc.staged): of the engine, and of a plugin library.
@(private)
STAGE_COLLECTION :: "staged"

Engine_Paths :: struct {
    root:string,                      // of the engine
    mode:Engine_Mode,                 // of the binaries there: the one asked for, but in an installed engine
    folder:string,
    decl:string,                      // the packages of the engine a project sees (ENGINE_COLLECTIONS)
    declared:string,                  // what each declaration is with what it reaches (declared.odin)
    stage:string,
    work:string,                      // what the compilers say while a build runs
    editor_program,player_program:string,
    import_program:string,            // runs cook/import/sources.command, what mirai import does, and editor.describe_command, mirai rpc describe with no editor
    author_program:string,            // runs cook/author.command: what mirai ui and mirai scene do
    stamp:string,
    defines:[]string,                 // what the binaries are built with (engine_defines)
}

// What a program links against to use a library: the import library on Windows, the library elsewhere.
@(private)
library_import_file :: proc(name:string,allocator:=context.allocator) -> string {
    when ODIN_OS==.Windows {return strings.concatenate({name,".lib"},allocator)}
    else {return project.library_file(name,allocator)}
}

// The file of a library of the engine, and what links against it.
@(private)
engine_library_files :: proc(paths:Engine_Paths,library:Engine_Library,allocator:=context.allocator) -> (file,linked:string) {
    file=project.path(paths.folder,project.library_file(library.file,context.temp_allocator),allocator=allocator)
    linked=project.path(paths.folder,library_import_file(library.file,context.temp_allocator),allocator=allocator)
    return
}

// What a library of the engine leaves. On Windows the import library is a file
// of its own: without it the projects and the programs do not link, and the
// only build that makes it is the one that declares the library. Elsewhere it
// is the library itself, and this is the same check twice.
@(private)
library_present :: proc(library,linked_against:string) -> bool {
    return base.is_file(library) && base.is_file(linked_against)
}

// Dev unless --release is asked for: no command takes its mode from what was built before.
Engine_Mode :: enum u8 {
    Dev,     // -o:minimal: for whoever changes the engine
    Release, // -o:speed: to play, measure and ship
}

@(private)
ENGINE_MODE_FOLDERS :: [Engine_Mode]string{.Dev="dev",.Release="release"}

// The mode of the binaries this code is compiled into. The editor builds the
// libraries of a project against the declarations of its own mode.
ENGINE_MODE_HERE :: Engine_Mode.Dev when ODIN_OPTIMIZATION_MODE==.Minimal || ODIN_OPTIMIZATION_MODE==.None else Engine_Mode.Release

@(private)
ENGINE_STAMP :: "engine.stamp"

// The mode of the binaries an installed engine carries, the only one it
// has: dev builds the libraries of a project at -o:minimal against them.
ENGINE_MODE_INSTALLED :: Engine_Mode.Release

// The mode of the binaries a command gets: the one it asks for, but in an
// installed engine, which has the binaries of one.
engine_mode_resolve :: proc(engine_root:string,mode:Engine_Mode) -> Engine_Mode {
    return ENGINE_MODE_INSTALLED if project.engine_installed(engine_root) else mode
}

// The folder of the binaries of a mode built with defines (engine_defines).
engine_paths :: proc(engine_root:string,mode:Engine_Mode,allocator:=context.allocator,defines:[]string=nil) -> (paths:Engine_Paths) {
    context.allocator=allocator
    folders:=ENGINE_MODE_FOLDERS
    paths.root=project.path(engine_root)
    paths.mode=engine_mode_resolve(engine_root,mode)
    paths.defines=slice.clone(defines)
    folder:=folders[paths.mode]
    if len(defines)>0 {folder=fmt.tprintf("%s-%x",folder,xxhash.XXH3_64_default(transmute([]u8)strings.join(defines,"\n",context.temp_allocator)))}
    paths.folder=project.path(engine_root,".mirai","engine",folder)
    paths.decl=project.path(paths.folder,"decl")
    paths.declared=project.path(paths.folder,"engine.declared")
    paths.stage=project.path(paths.folder,"stage")
    paths.work=project.path(paths.folder,"work")
    paths.editor_program=project.path(paths.folder,strings.concatenate({"mirai-editor",project.EXECUTABLE_SUFFIX},context.temp_allocator))
    paths.player_program=project.path(paths.folder,strings.concatenate({"mirai-player",project.EXECUTABLE_SUFFIX},context.temp_allocator))
    paths.import_program=project.path(paths.folder,strings.concatenate({"mirai-import",project.EXECUTABLE_SUFFIX},context.temp_allocator))
    paths.author_program=project.path(paths.folder,strings.concatenate({"mirai-author",project.EXECUTABLE_SUFFIX},context.temp_allocator))
    paths.stamp=project.path(paths.folder,ENGINE_STAMP)
    return
}

// The defines of a project that a #config of an engine package reads, sorted:
// what the binaries of the engine it links are built with (engine_paths).
engine_defines :: proc(engine_root:string,defines:[]string,allocator:=context.allocator) -> []string {
    if len(defines)==0 {return nil}
    packages:=make([]string,ENGINE_PACKAGE_COUNT,context.temp_allocator)
    for &path,index in packages {path=engine_package(index)}
    return defines_read(engine_root,packages,defines,allocator)
}

// The binaries of the engine a project links in a mode.
project_engine :: proc(p:^project.Project,mode:Engine_Mode,allocator:=context.allocator) -> Engine_Paths {
    return engine_paths(p.engine_root,mode,allocator,engine_defines(p.engine_root,manifest_defines(&p.manifest,context.temp_allocator),context.temp_allocator))
}

// The defines of build.defines of a manifest as NAME=value: a NAME alone is
// true, which the compiler takes only written so.
manifest_defines :: proc(m:^project.Manifest,allocator:=context.allocator) -> []string {
    list:=make([dynamic]string,allocator)
    for &define in m.build.defines {
        text:=base.text_get(define[:])
        if text=="" {continue}
        append(&list,strings.clone(text,allocator) if strings.contains_rune(text,'=') else strings.concatenate({text,"=true"},allocator))
    }
    return list[:]
}

// Those of defines whose name a #config of the sources of the packages reads, sorted.
@(private)
defines_read :: proc(root:string,packages,defines:[]string,allocator:=context.allocator) -> []string {
    if len(defines)==0 {return nil}
    read:=make([dynamic]string,allocator)
    for path in packages {
        folder:=project.path(root,path,allocator=context.temp_allocator)
        entries,_:=base.source_list(folder,context.temp_allocator)
        for entry in entries {
            if entry.kind!=.File || !strings.has_suffix(entry.name,".odin") || strings.has_suffix(entry.name,"_test.odin") {continue}
            text,_:=os.read_entire_file(project.path(folder,entry.name,allocator=context.temp_allocator),context.temp_allocator)
            rest:=string(text)
            for {
                at:=strings.index(rest,"#config(")
                if at<0 {break}
                rest=rest[at+len("#config("):]
                name:=strings.trim_space(rest[:max(strings.index_byte(rest,','),0)])
                for define in defines {
                    if define_name(define)==name && !slice.contains(read[:],define) {append(&read,define)}
                }
            }
        }
    }
    slice.sort(read[:])
    return read[:]
}

@(private)
define_name :: proc(define:string) -> string {
    if at:=strings.index_byte(define,'=');at>=0 {return define[:at]}
    return define
}

Engine_Desc :: struct {
    progress:^os.File,
    engine_root:string,
    compiler:string,  // empty: compiler_find
    backends:shaders.Backends,
    mode:Engine_Mode,
    defines:[]string, // engine_defines of the project the binaries are for
    force:bool,
    store_root:string, // the store that keeps the libraries built (ENGINE_CACHE); "": the machine's (store.default_root)
}

Engine_Result :: struct {
    status:Status,
    shaders:shaders.Result,   // the generation of shaders/build and of the tables that embed it
    mode:Engine_Mode,         // of the binaries
    folder:string,            // of the binaries
    compiled:[]string,        // the libraries it compiled, by their files
    restored:int,             // the libraries it copied from the cache the checkouts of the repository share
    programs:bool,            // it compiled the programs
    failure:Failure,
    step:string,              // what failed: the declarations, a library, a program
    diagnostics:[]Diagnostic,
    text:string,
    seconds:f64,
    compiles:Compile_Summary, // of the libraries and programs it compiled
}

// What the last compile of a library left. Zero: nothing of it stands, and it
// is declared and compiled again.
@(private)
Library_Stamp :: struct {
    sources:u64, // the fingerprint of its sources and of what it was compiled with
    tools:u64,   // the compiler, the flags and what it embeds besides its sources
    against:u64, // the declarations of other libraries its sources name (declared_key)
}

// What a library declares, which a compile of it does not move: a program
// that runs the library takes one built again in place while this stands
// (engine_swap).
@(private)
Library_Declared :: struct {
    hash:u64,      // of what its packages declare (Declare_Changed.declared)
    moved:string,  // the declaration that last changed it; "": none since its first build
    pinned:string, // what it keeps that a newer build of it would not have; "": nothing
}

// What the last build of a mode left: of each library, of the programs (the
// compiler and the flags they were built with, and the declarations they
// name) and of declare. What a build is about to compile is zeroed before
// anything is built, so a build that stops halfway leaves those parts to the
// next one.
@(private)
Engine_Stamp :: struct {
    libraries:[]Library_Stamp, // as engine_libraries has them
    declared:[]Library_Declared,
    programs:u64,
    programs_against:u64,
    declares:int,
}

// What a build of a mode finds: the fingerprints of now, and whether every
// part stands as the last build left it.
@(private)
Engine_Plan :: struct {
    previous:Engine_Stamp,
    stamped:bool, // previous is of a build of this version of declare
    flags:[dynamic]string,     // of the programs
    library_flags:[][]string,  // those and the defines the sources of each library read
    libraries:[]Library_Stamp, // sources and tools: what they name is known once they are declared
    programs:u64,
    current:bool,
}

@(private)
engine_programs :: proc(paths:Engine_Paths) -> [4]string {
    return {paths.editor_program,paths.player_program,paths.import_program,paths.author_program}
}

// The package of a library that embeds the shaders of the engine.
@(private)
ENGINE_EMBEDS_SHADERS :: "render"

@(private)
engine_plan :: proc(root,compiler:string,mode:Engine_Mode,paths:Engine_Paths,libraries:[]Engine_Library) -> (plan:Engine_Plan) {
    plan.flags=engine_flags(root,mode==.Dev)
    // render embeds the code of the shaders of the engine and their catalog of programs. A release
    // build follows both, the code encoded to ship. A dev build follows the catalog, which names the
    // programs a style or a material finds, and of the code only its table
    // (render/shaders_gen.odin), which says what the stages bind: the code it embeds is that of when
    // it was compiled, and a generation with newer code loads into it
    // (render.shader_generation_current).
    names:=shaders.EMBEDDED_NAMES
    catalog:=project.path(root,"shaders/build/catalog.json",allocator=context.temp_allocator)
    embedded:=[3]string{catalog,project.path(root,"shaders/build/manifest.json",allocator=context.temp_allocator),project.path(root,"shaders/build",names[shaders.HOST_BACKEND],allocator=context.temp_allocator)}
    plan.programs,_=fingerprint(root,compiler,plan.flags[:],nil)
    plan.libraries=make([]Library_Stamp,len(libraries),context.temp_allocator)
    plan.library_flags=make([][]string,len(libraries),context.temp_allocator)
    for &library,which in plan.libraries {
        flags:=slice.clone_to_dynamic(plan.flags[:],context.temp_allocator)
        for define in defines_read(root,libraries[which].packages,paths.defines,context.temp_allocator) {append(&flags,fmt.tprintf("-define:%s",define))}
        plan.library_flags[which]=flags[:]
        loads:[]string
        if slice.contains(libraries[which].packages,ENGINE_EMBEDS_SHADERS) {loads=embedded[:] if mode==.Release else embedded[:1]}
        texts:=make(map[string][]byte,context.temp_allocator)
        raw_sources:=engine_sources(root,libraries[which].packages,loads,&texts)
        sources:=make([dynamic]string,0,len(raw_sources),context.temp_allocator)
        // A loaded file leaves the stage as it was: what the library embeds compiles it again.
        // In Dev, render loads shaders from shaders/build on disk instead of the embedded pack,
        // so changes to the pack (e.g. from Release) must not invalidate the Dev engine stamp.
        embeds:=make([dynamic]string,context.temp_allocator)
        for source in raw_sources {
            if mode==.Dev && project.path_same(source,embedded[2]) {continue}
            append(&sources,source)
            if !strings.has_suffix(source,".odin") {append(&embeds,source)}
        }
        library.sources,_=fingerprint(root,compiler,flags[:],sources[:],texts=texts)
        library.tools,_=fingerprint(root,compiler,flags[:],embeds[:])
        if slice.contains(libraries[which].packages,ENGINE_EMBEDS_SHADERS) {
            library.tools=base.hash_mix(library.tools,u64(asset.STREAM_VERSION))
        }
    }
    previous,stamped:=engine_stamp_read(paths.stamp,libraries)
    // Without the declarations nothing compiles against what stands.
    if !stamped || previous.declares!=DECLARE_VERSION || !base.is_folder(paths.decl) || !base.is_file(paths.declared) {
        plan.previous.libraries=make([]Library_Stamp,len(libraries),context.temp_allocator)
        plan.previous.declared=make([]Library_Declared,len(libraries),context.temp_allocator)
        return
    }
    plan.previous,plan.stamped=previous,true
    // Sources that are the ones of the stamp declare what they did: what each library names stands too.
    plan.current=previous.programs==plan.programs
    for library,which in plan.libraries {
        plan.current&&=previous.libraries[which].sources==library.sources && previous.libraries[which].tools==library.tools && library_present(engine_library_files(paths,libraries[which],context.temp_allocator))
    }
    for program in engine_programs(paths) {plan.current&&=base.is_file(program)}
    return
}

// Whether engine_build of a mode and defines would find everything as it is,
// the shaders of the engine and the binaries: what tells whether a build
// takes its turn. Takes no turn and writes nothing.
engine_current :: proc(engine_root:string,mode:Engine_Mode,defines:[]string=nil) -> bool {
    root:=slashes(engine_root,context.temp_allocator)
    if project.engine_installed(root) {return len(defines)==0 && engine_installed_present(root)}
    if root=="" || !shaders.current({root=root,odin=true,ship=mode==.Release}) {return false}
    compiler,found:=compiler_find(root,context.temp_allocator)
    if !found {return false}
    return engine_plan(root,compiler,mode,engine_paths(root,mode,context.temp_allocator,defines),engine_libraries(mode,context.temp_allocator)).current
}

// Whether the binaries of a mode there were built from these sources,
// without building. stamped: that mode has binaries with a stamp.
engine_state :: proc(engine_root:string,mode:Engine_Mode) -> (stamped,current:bool) {
    root:=slashes(engine_root,context.temp_allocator)
    if project.engine_installed(root) {
        present:=engine_installed_present(root)
        return present,present
    }
    paths:=engine_paths(root,mode,context.temp_allocator)
    libraries:=engine_libraries(mode,context.temp_allocator)
    if _,stamped=engine_stamp_read(paths.stamp,libraries);!stamped {return}
    compiler,found:=compiler_find(root,context.temp_allocator)
    if !found {return}
    current=engine_plan(root,compiler,mode,paths,libraries).current
    return
}

// The programs, each a main over the declarations of the libraries.
@(private)
Engine_Program :: struct {name,package_name,source,output:string}

@(private)
engine_program_sources :: proc(paths:Engine_Paths) -> [4]Engine_Program {
    return {
        {"editor program","editor","package main\n\nimport \"core:os\"\nimport \"mirai:editor\"\n\nmain :: proc() {os.exit(editor.launch(os.args[1:],editor.advance))}\n",paths.editor_program},
        {"player program","host","package main\n\nimport \"core:os\"\nimport \"mirai:host\"\n\nmain :: proc() {os.exit(host.launch(os.args[1:]))}\n",paths.player_program},
        {"import program","import",`package main

import "core:os"
import "mirai:cook/import/sources"
import ka "mirai:cook/kai"
import "mirai:editor"

main :: proc() {
    args:=os.args[1:]
    if len(args)>0 && args[0]=="describe" {os.exit(editor.describe_command(args[1:],os.to_writer(os.stdout),os.to_writer(os.stderr)))}
    os.exit(sources.command(args,os.to_writer(os.stdout),os.to_writer(os.stderr),editor.import_library,ka.team_cache_open,ka.cache_upkeep))
}
`,paths.import_program},
        {"author program","author",`package main

import "core:os"
import "mirai:cook/author"
import "mirai:cook/build"

main :: proc() {os.exit(author.command(os.args[1:],os.to_writer(os.stdout),os.to_writer(os.stderr),build.world_schema_generate))}
`,paths.author_program},
    }
}

// Writes what a library compiles from its own packages: their sources staged
// and declared, and its entry. changed: what of the stage and of the
// declarations was written.
@(private)
engine_library_stage :: proc(root:string,paths:Engine_Paths,library:Engine_Library,parsed:^Parsed=nil,import_path:="") -> (errors:[]string,changed:Declare_Changed,ok:bool) {
    _,linked:=engine_library_files(paths,library,context.temp_allocator)
    if import_path!="" {linked=import_path}
    errors,changed=declare({root=root,packages=library.packages,binary="mirai",library=linked,stage=paths.stage,decl=paths.decl,staged=STAGE_COLLECTION,names=true,slots=paths.mode==.Dev,definition=engine_definition(paths,library) when IMPORT_LIBRARIES_AHEAD else "",defines=paths.defines,parsed=parsed})
    if len(errors)>0 {return errors,changed,true}
    entry,written:=entry_write(paths.stage,engine_library_entry(library,context.temp_allocator),entry_imports(STAGE_COLLECTION,library.packages)[:])
    changed.stage||=entry
    return nil,changed,written
}

// The module definition its import library is made from (import_libraries_make).
@(private)
engine_definition :: proc(paths:Engine_Paths,library:Engine_Library) -> string {
    return project.path(paths.stage,strings.concatenate({library.file,".def"},context.temp_allocator),allocator=context.temp_allocator)
}

// The package a library is built from (entry_write): its name, as a package can be named.
@(private)
engine_library_entry :: proc(library:Engine_Library,allocator:=context.allocator) -> string {
    name,_:=strings.replace_all(library.name,"-","_",context.temp_allocator)
    return strings.concatenate({"__mirai_",name},allocator)
}

// What the sources of the engine name of each other. Of each library, the
// declarations of other libraries its sources name (the key of what it
// compiles against, declared_key) and the libraries before it that it reaches
// through its imports, directly or not: the ones it links against.
@(private)
Engine_Reach :: struct {
    names:[]map[string]bool,
    needs:[][]bool, // [library][library before it]
}

// only: the libraries to read, when no declaration moved: the others name
// what they named, and those read link one after another, which asks for no
// more than the few of them there are. nil: every library.
@(private)
engine_reach :: proc(root:string,libraries:[]Engine_Library,only:[]bool=nil,parsed:^Parsed=nil) -> (reach:Engine_Reach) {
    a:=context.temp_allocator
    reach.names=make([]map[string]bool,len(libraries),a)
    reach.needs=make([][]bool,len(libraries),a)
    packages:=make([][ENGINE_PACKAGE_COUNT]bool,ENGINE_PACKAGE_COUNT,a)
    owner:[ENGINE_PACKAGE_COUNT]int
    for library,which in libraries {
        reach.names[which]=make(map[string]bool,a)
        reach.needs[which]=make([]bool,len(libraries),a)
        if only!=nil {
            if !only[which] {continue}
            for before in 0..<which {reach.needs[which][before]=only[before]}
        }
        skip:=make([]string,len(library.packages),a)
        for path,at in library.packages {skip[at]=fmt.tprintf("mirai:%s",path)}
        for path,at in library.packages {
            index:=library.first+at
            owner[index]=which
            row:=&packages[index]
            errors:=make([dynamic]string,a)
            _,files,_:=sources_read(project.path(root,path,allocator=a),&errors,a,parsed=parsed)
            declared_named(files,skip,&reach.names[which])
            // A package of the engine imports only the ones before it.
            for file in files {
                for imp in file.imports {
                    literal:=strings.trim(imp.fullpath,"\"`")
                    path:=engine_import(literal) or_continue
                    if other,found:=engine_package_index(path);found && other<index {row[other]=true}
                }
            }
            if only!=nil {continue}
            for other in 0..<index {
                if !row[other] {continue}
                for &to,beyond in row {to||=packages[other][beyond]}
            }
            for reached,other in row {
                if reached && owner[other]!=which {reach.needs[which][owner[other]]=true}
            }
        }
    }
    return
}

// Generates the shaders of the engine and builds the parts of its binaries
// that were not built from the same sources, compiler and flags. Blocks: it
// runs once per version.
engine_build :: proc(desc:Engine_Desc,allocator:=context.allocator) -> (result:Engine_Result) {
    context.allocator=allocator
    tick:=time.tick_now()
    // What the build did stands also when a part of it fails.
    done:Engine_Result
    done.mode=desc.mode
    compiled:=make([dynamic]string,allocator)
    result=engine_build_parts(desc,&done,&compiled)
    result.compiles=done.compiles
    result.shaders=done.shaders
    result.mode,result.restored,result.programs=done.mode,done.restored,done.programs
    result.folder=engine_paths(desc.engine_root,desc.mode,allocator,desc.defines).folder
    result.compiled=compiled[:]
    result.seconds=time.duration_seconds(time.tick_since(tick))
    return
}

@(private="file")
engine_build_parts :: proc(desc:Engine_Desc,done:^Engine_Result,compiled:^[dynamic]string) -> (result:Engine_Result) {
    root:=slashes(desc.engine_root,context.temp_allocator)
    if root=="" {
        result.status,result.failure=.Failed,.Engine_Missing
        return
    }
    // An installed engine carries its binaries and the shaders they embed.
    if project.engine_installed(root) {
        done.mode=ENGINE_MODE_INSTALLED
        if len(desc.defines)>0 {
            return engine_fail(.Engine_Defines,"binaries of the installed engine",fmt.tprintf("the engine reads %s of build.defines and its installed binaries are built without it: remove it from project.mirai, or build the project with a checkout of the engine",strings.join(desc.defines,", ",context.temp_allocator)))
        }
        if engine_installed_present(root) {
            result.status=.Up_To_Date
            return
        }
        return engine_fail(.Engine_Incomplete,"binaries of the installed engine",fmt.tprintf("%s lacks some of them: unpack the package of the engine again",engine_paths(root,ENGINE_MODE_INSTALLED,context.temp_allocator).folder))
    }
    mode:=desc.mode
    // Generated, not versioned: render embeds them and its table names them.
    retired_caches_remove(root)
    done.shaders=shaders.generate({root=root,odin=true,ship=mode==.Release,backends=desc.backends,store_root=desc.store_root,log=desc.progress})
    if done.shaders.error!="" {
        result.status,result.failure,result.step,result.text=.Failed,.Shaders,"shaders of the engine",done.shaders.error
        return
    }
    paths:=engine_paths(root,mode,context.temp_allocator,desc.defines)
    compiler:=desc.compiler
    if compiler=="" {
        found,ok:=compiler_find(root,context.temp_allocator)
        if !ok {
            result.status,result.failure=.Failed,.Compiler_Missing
            return
        }
        compiler=found
    }
    compiler=slashes(compiler,context.temp_allocator)
    libraries:=engine_libraries(mode,context.temp_allocator)
    plan:=engine_plan(root,compiler,mode,paths,libraries)
    if !desc.force && plan.current {
        result.status=.Up_To_Date
        return
    }
    if desc.progress!=nil {
        modes:=ENGINE_MODE_FOLDERS
        fmt.fprintfln(desc.progress,"mirai: building engine (%s)...",modes[mode])
    }
    when ODIN_OS==.Windows {
        retired:=project.path(paths.folder,ENGINE_RETIRED,allocator=context.temp_allocator)
        engine_retired_sweep(retired)
    }
    // No stamp says what the stage, the declarations and the programs there were written from.
    if desc.force || !plan.stamped {
        for folder in ([3]string{paths.stage,paths.decl,project.path(paths.folder,"programs",allocator=context.temp_allocator)}) {_=os.remove_all(folder)}
        _=os.remove(paths.declared)
    }
    if os.make_directory_all(paths.folder)!=nil {
        result.status,result.failure=.Failed,.Write_Failed
        return
    }

    // The libraries whose sources moved are declared first, all of them: what
    // every library and program compiles against is then known before any compiles.
    stamp:=plan.previous
    stamp.libraries=slice.clone(plan.previous.libraries,context.temp_allocator)
    stamp.declared=slice.clone(plan.previous.declared,context.temp_allocator)
    stamp.declares=DECLARE_VERSION
    compile:=make([]bool,len(libraries),context.temp_allocator)
    staged:=make([]bool,len(libraries),context.temp_allocator)
    declarations_moved:=!base.is_file(paths.declared)
    // What declare parses, the reach of the declarations reads again.
    parsed:=parsed_make(context.temp_allocator)
    stage :: proc(root:string,paths:Engine_Paths,library:Engine_Library,parsed:^Parsed) -> (changed:Declare_Changed,failed:Engine_Result,ok:bool) {
        errors,written,done:=engine_library_stage(root,paths,library,parsed)
        if len(errors)>0 {return {},engine_fail(.Generate,fmt.tprintf("declarations of %s",library.file),strings.join(errors,"\n")),false}
        if !done {return {},engine_fail(.Write_Failed,fmt.tprintf("stage of %s",library.file),""),false}
        return written,{},true
    }
    for library,which in libraries {
        present:=library_present(engine_library_files(paths,library,context.temp_allocator))
        was:=stamp.libraries[which]
        if !desc.force && present && was.sources==plan.libraries[which].sources && was.tools==plan.libraries[which].tools {continue}
        stamp.libraries[which]={}
        changed,failed,ok:=stage(root,paths,library,&parsed)
        if !ok {
            _=engine_stamp_write(paths.stamp,stamp,libraries)
            return failed
        }
        staged[which]=true
        declarations_moved||=changed.decl
        stamp.declared[which]={changed.declared,changed.moved if changed.moved!="" else stamp.declared[which].moved,changed.pinned}
        // The stage may be the same while the compiler, the flags or what the
        // library embeds moved: it is compiled again anyway.
        compile[which]=desc.force || !present || changed.stage || was.tools!=plan.libraries[which].tools
    }
    _=engine_stamp_write(paths.stamp,stamp,libraries)
    if declarations_moved && !declared_write(paths.decl,paths.declared) {return engine_fail(.Write_Failed,paths.declared,"")}
    declared:=declared_read(paths.declared,context.temp_allocator)

    // What names a declaration that moved, or one that reaches it, compiles
    // again, unless another checkout built it from the same: it is copied.
    // With no declaration moved, the libraries whose sources stand name what
    // they named: only the others are read.
    reach:=engine_reach(root,libraries,nil if declarations_moved else staged,&parsed)
    against:=make([]u64,len(libraries),context.temp_allocator)
    for library,which in libraries {
        if !declarations_moved && !staged[which] {
            against[which]=plan.previous.libraries[which].against
            continue
        }
        against[which]=declared_key(declared,reach.names[which])
        if against[which]==plan.previous.libraries[which].against {continue}
        if !staged[which] {
            if _,failed,ok:=stage(root,paths,library,&parsed);!ok {return failed}
        }
        compile[which]=true
    }
    // What links against a library it compiles links against an import library made now.
    made:=make([dynamic][2]string,context.temp_allocator)
    for library,which in libraries {
        if !compile[which] {continue}
        _,linked:=engine_library_files(paths,library,context.temp_allocator)
        append(&made,[2]string{engine_definition(paths,library),linked})
    }
    if failed:=import_libraries_make(compiler,made[:]);failed!="" {return engine_fail(.Write_Failed,failed,"it could not be made from its module definition")}
    kept:store.Store
    if slice.contains(compile,true) {kept=machine_store_open(desc.store_root)}
    defer machine_store_close(&kept,root)
    entries:=make([]string,len(libraries),context.temp_allocator)
    for library,which in libraries {
        if !compile[which] {continue}
        entries[which]=engine_cache_entry(library,mode,plan.libraries[which],against[which])
        if !desc.force && engine_cache_take(&kept,entries[which],paths,library) {
            compile[which]=false
            done.restored+=1
        }
    }
    programs:=engine_program_sources(paths)
    program_names:=make(map[string]bool,context.temp_allocator)
    build_programs:=desc.force || stamp.programs!=plan.programs
    for program in programs {
        folder:=project.path(paths.folder,"programs",program.package_name,allocator=context.temp_allocator)
        if os.make_directory_all(folder)!=nil {return engine_fail(.Write_Failed,program.name,"")}
        written,error:=write_changed(project.path(folder,"main.odin",allocator=context.temp_allocator),program.source)
        if error!=nil {return engine_fail(.Write_Failed,program.name,"")}
        build_programs||=written || !base.is_file(program.output)
        errors:=make([dynamic]string,context.temp_allocator)
        _,files,_:=sources_read(folder,&errors,context.temp_allocator)
        declared_named(files,nil,&program_names)
    }
    programs_against:=declared_key(declared,program_names)
    build_programs||=stamp.programs_against!=programs_against

    // The stamp says what stands as each part ends: a part that fails costs
    // itself and not the ones that ended before it.
    for &library,which in stamp.libraries {
        library={} if compile[which] else {plan.libraries[which].sources,plan.libraries[which].tools,against[which]}
    }
    if build_programs {stamp.programs,stamp.programs_against=0,0}
    _=engine_stamp_write(paths.stamp,stamp,libraries)

    linking,link_error:=os.make_directory_temp(paths.folder,".link-*",context.temp_allocator)
    if link_error!=nil {return engine_fail(.Write_Failed,paths.folder,"")}
    defer os.remove_all(linking)
    tasks:=make([dynamic]Engine_Task,context.temp_allocator)
    for library,which in libraries {
        output,_:=engine_library_files(paths,library,context.temp_allocator)
        task:=Engine_Task{
            name=fmt.tprintf("library %s",library.file),output=output,state=.Done,
            compile={streams=engine_streams(paths,library.file),library=which},
        }
        if compile[which] {
            task.state=.Pending
            _,name:=os.split_path(output)
            task.compile.staged=project.path(linking,name,allocator=context.temp_allocator)
            links:=slice.contains(reach.needs[which],true)
            task.command=engine_library_command(compiler,paths,library,task.compile.staged,
                links,mode,plan.library_flags[which])
        }
        append(&tasks,task)
    }
    // A program links against the libraries its imports reach, most of them: it waits for them all.
    every:=make([]bool,len(libraries),context.temp_allocator)
    slice.fill(every,true)
    for program in programs {
        streams:=engine_streams(paths,fmt.tprintf("program-%s",program.package_name))
        task:=Engine_Task{
            name=program.name,output=program.output,state=.Done,needs=every,
            compile={streams=streams,library=-1},
        }
        if build_programs {
            task.state=.Pending
            _,name:=os.split_path(program.output)
            task.compile.staged=project.path(linking,name,allocator=context.temp_allocator)
            task.command=engine_program_command(compiler,paths,program,task.compile.staged,
                plan.flags[:])
        }
        append(&tasks,task)
    }
    for &task in tasks {
        if task.compile.library>=0 {task.needs=reach.needs[task.compile.library]}
        // What they link against was made ahead: they all compile at once.
        if IMPORT_LIBRARIES_AHEAD {task.needs=nil}
    }
    built:=make([]Library_Stamp,len(libraries),context.temp_allocator)
    for &library,which in built {library={plan.libraries[which].sources,plan.libraries[which].tools,against[which]}}
    failed,ok:=engine_tasks_run(root,paths,libraries,tasks[:],&stamp,built,&kept,entries,compiled,&done.compiles)
    if !ok {return failed}
    done.programs=build_programs
    if copy:=sdl_copy(root,paths.folder,compiler,context.temp_allocator);copy.from!="" {
        if (build_programs || !base.is_file(copy.to)) && !copy_binary(copy.to,copy.from) {
            return engine_fail(.Copy_Failed,copy.to,"")
        }
    }
    stamp.programs,stamp.programs_against=plan.programs,programs_against
    _=engine_stamp_write(paths.stamp,stamp,libraries)
    result.status=.Built
    return
}

// A compiler the build of the engine runs: of a library, or of a program.
@(private)
Engine_Task :: struct {
    name:string,    // the step it is
    command:[]string,
    output:string,
    needs:[]bool,   // the libraries it links against: it starts once none of them is being built
    state:enum u8 {Done,Pending,Running,Failed},
    compile:Compile, // library: of the libraries, -1 for a program
    retried:bool,    // it ran out of memory or crashed once and runs again alone
}

// The files of the streams of a compiler of the engine, named after what it builds.
@(private)
engine_streams :: proc(paths:Engine_Paths,name:string) -> [2]string {
    return {project.path(paths.work,fmt.tprintf("%s.err",name),allocator=context.temp_allocator),project.path(paths.work,fmt.tprintf("%s.out",name),allocator=context.temp_allocator)}
}

// Runs the pending tasks, the longest of their last compiles first, as many
// at once as the room admits (compile_room_admits), each once the libraries it needs stand (none where what it links against was made ahead,
// IMPORT_LIBRARIES_AHEAD). A library that ends well is stamped as built, named in compiled
// and kept in its entry of the cache once what waited for it started, with what its compile took
// (engine_usage_file). The first task that fails ends the build once the ones
// running end. summary: what the compilers took together.
@(private)
engine_tasks_run :: proc(root:string,paths:Engine_Paths,libraries:[]Engine_Library,tasks:[]Engine_Task,stamp:^Engine_Stamp,built:[]Library_Stamp,kept:^store.Store,entries:[]string,compiled:^[dynamic]string,summary:^Compile_Summary) -> (failed:Engine_Result,ok:bool) {
    if os.make_directory_all(paths.work)!=nil {return engine_fail(.Write_Failed,paths.work,""),false}
    room:=compile_room()
    // The longest first; those that never compiled before, in their order.
    Order :: struct {task:int,wall:time.Duration}
    order:=make([]Order,len(tasks),context.temp_allocator)
    for &task,i in tasks {
        usage,recorded:=compile_usage_read(engine_usage_file(paths,task.name))
        task.compile.charge=compile_charge(usage,recorded)
        order[i]={i,usage.wall if recorded else max(time.Duration)}
    }
    slice.stable_sort_by(order,proc(a,b:Order) -> bool {return a.wall>b.wall})
    storing:=make([dynamic]int,context.temp_allocator)
    ok=true
    for {
        running:=0
        held:=make([dynamic]Compile_Held,context.temp_allocator)
        for &task in tasks {
            if task.state!=.Running {continue}
            running+=1
            now,_,_:=subprocess.memory_held(task.compile.process.pid)
            append(&held,Compile_Held{task.compile.charge,now})
        }
        _,available,_:=base.memory_stats()
        head:=true
        start: for o in order {
            task:=&tasks[o.task]
            if !ok {break}
            if task.state!=.Pending {continue}
            for needed,which in task.needs {
                if needed && tasks[which].state!=.Done {continue start}
            }
            if !compile_room_admits(&room,held[:],task.compile.charge,available,head,task.retried) {
                head=false
                continue
            }
            task.compile.alone=task.retried
            if !compile_start(&task.compile,root,task.command,child_environment(root,context.temp_allocator)) {
                failed=engine_fail(.Compiler_Failed,task.name,"")
                ok=false
                break
            }
            append(&held,Compile_Held{task.compile.charge,0})
            task.state=.Running
            running+=1
            compile_summary_change(summary,1)
        }
        summary.budget=room.budget
        for which in storing {engine_cache_store(kept,entries[which],paths,libraries[which])}
        clear(&storing)
        if running==0 {break}
        waited:=false
        for &task in tasks {
            if task.state!=.Running {continue}
            state,error:=subprocess.wait(&task.compile.process,0 if waited else (os.TIMEOUT_INFINITE if running==1 else WAIT_STEP))
            waited=true
            if !state.exited {
                if general,is_general:=error.(os.General_Error);is_general && general==.Timeout {continue}
                task.state=.Failed
                if ok {
                    failed=engine_fail(.Compiler_Failed,task.name,"")
                    ok=false
                }
                continue
            }
            usage:=compile_usage_of(&task.compile)
            compile_summary_end(summary,task.name,usage,compiled.allocator)
            if task.compile.alone {room.alone=false}
            diagnostics,text,failure,_:=compile_end(&task.compile,state.exit_code)
            if ok && compile_out_of_room(failure,state.exit_code) && !task.retried {
                // It may have failed for the memory the others took: it runs again alone.
                task.state,task.retried=.Pending,true
                compile_room_lower(&room)
                summary.retried+=1
                continue
            }
            if failure==.None && !engine_publish(&task) {failure=.Output_Locked}
            if failure==.None {
                task.state=.Done
                compile_usage_write(engine_usage_file(paths,task.name),usage)
                if which:=task.compile.library;ok && which>=0 {
                    stamp.libraries[which]=built[which]
                    _=engine_stamp_write(paths.stamp,stamp^,libraries)
                    append(compiled,strings.clone(libraries[which].file,compiled.allocator))
                    append(&storing,which)
                }
                continue
            }
            task.state=.Failed
            if !ok {continue}
            failed=engine_fail(failure,task.name,text)
            ok=false
            // The diagnostics of a staged source point at the source.
            for &diagnostic in diagnostics {
                if strings.has_prefix(diagnostic.file,paths.stage) {diagnostic.file=project.path(root,diagnostic.file[len(paths.stage):])}
            }
            failed.diagnostics=diagnostics
        }
    }
    return
}

// Where what the last compile of a task of the engine took is kept.
@(private)
engine_usage_file :: proc(paths:Engine_Paths,task:string) -> string {
    name,_:=strings.replace_all(task," ","-",context.temp_allocator)
    return project.path(paths.work,fmt.tprintf("%s.usage",name),allocator=context.temp_allocator)
}

// The compiler's command for a library of the engine: its own packages from
// the stage, every other one as its declarations.
@(private)
engine_library_command :: proc(compiler:string,paths:Engine_Paths,library:Engine_Library,
    output:string,links_libraries:bool,mode:Engine_Mode,flags:[]string) -> []string {
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,compiler,"build",project.path(paths.stage,engine_library_entry(library,context.temp_allocator),allocator=context.temp_allocator),"-build-mode:dll")
    collections:=engine_collection_flags(paths.decl,context.temp_allocator)
    append(&command,..collections[:])
    append(&command,fmt.tprintf("-collection:%s=%s",STAGE_COLLECTION,paths.stage),fmt.tprintf("-out:%s",output))
    append(&command,..flags)
    append(&command,"-json-errors")
    // A library finds the ones it links beside it, whatever loads it. The many
    // of dev keep each its own runtime, as those of plugins do (LIBRARY_OWN_RUNTIME).
    when ODIN_OS==.Windows {linker_flags_append(&command,"/NOIMPLIB",context.temp_allocator)}
    else {
        own:=LIBRARY_OWN_RUNTIME if mode==.Dev else ""
        file:=project.library_file(library.file,context.temp_allocator)
        when ODIN_OS==.Linux {linker_flags_append(&command,fmt.tprintf("-Wl,-soname,%s%s %s",file,links_libraries?" -Wl,-rpath,$ORIGIN":"",own),context.temp_allocator)}
        else {linker_flags_append(&command,fmt.tprintf("-Wl,-install_name,@rpath/%s%s %s",file,links_libraries?" -Wl,-rpath,@loader_path":"",own),context.temp_allocator)}
    }
    return command[:]
}

@(private)
engine_program_command :: proc(compiler:string,paths:Engine_Paths,program:Engine_Program,
    output:string,flags:[]string) -> []string {
    folder:=project.path(paths.folder,"programs",program.package_name,allocator=context.temp_allocator)
    command:=make([dynamic]string,context.temp_allocator)
    collections:=engine_collection_flags(paths.decl,context.temp_allocator)
    append(&command,compiler,"build",folder)
    append(&command,..collections[:])
    append(&command,fmt.tprintf("-out:%s",output))
    append(&command,..flags)
    append(&command,"-json-errors")
    // The program of the editor has the name of its library, and so would their PDBs.
    when ODIN_OS==.Windows {append(&command,fmt.tprintf("-pdb-name:%s",binary_pdb(output,true)))}
    when ODIN_OS==.Linux {linker_flags_append(&command,"-Wl,-rpath,$ORIGIN",context.temp_allocator)}
    else when ODIN_OS==.Darwin {linker_flags_append(&command,"-Wl,-rpath,@executable_path",context.temp_allocator)}
    return command[:]
}

@(private="file")
engine_publish :: proc(task:^Engine_Task) -> bool {
    staged:=task.compile.staged
    when ODIN_OS==.Windows {
        program:=task.compile.library<0
        return publish_with_pdb(staged,task.output,binary_pdb(staged,program),binary_pdb(task.output,program))
    } else when ODIN_OS==.Darwin {
        from,to:=fmt.tprintf("%s.dSYM",staged),fmt.tprintf("%s.dSYM",task.output)
        if base.is_folder(from) && (os.remove_all(to)!=nil || os.rename(from,to)!=nil) {return false}
    }
    return publish(staged,task.output)
}

// Whether an installed engine has every binary its package carries.
@(private)
engine_installed_present :: proc(root:string) -> bool {
    paths:=engine_paths(root,ENGINE_MODE_INSTALLED,context.temp_allocator)
    present:=base.is_folder(paths.decl) && base.is_file(paths.stamp)
    for library in engine_libraries(ENGINE_MODE_INSTALLED,context.temp_allocator) {present&&=library_present(engine_library_files(paths,library,context.temp_allocator))}
    for program in engine_programs(paths) {present&&=base.is_file(program)}
    return present
}

// The cache of the machine store that keeps the libraries of the engine
// (cache.entry_put), for every checkout of the machine.
@(private)
ENGINE_CACHE :: "engine"

// The entry of a library of the engine in the cache, by what it is built
// from: its sources, the compiler, the flags and what it embeds
// (Library_Stamp), the declarations of other libraries it names and what
// declare writes. Built once, by whichever checkout gets there first; its
// stage and its declarations are written by every checkout, from the same
// sources.
@(private)
engine_cache_entry :: proc(library:Engine_Library,mode:Engine_Mode,built_from:Library_Stamp,against:u64) -> string {
    key:=base.hash_combine(base.hash_combine(base.hash_combine(DECLARE_VERSION,built_from.sources),built_from.tools),against)
    when ODIN_OS==.Windows {key=base.hash_combine(key,CACHE_PDB_VERSION)}
    return strings.to_lower(fmt.tprintf("%s-%v-%x",library.file,mode,key),context.temp_allocator)
}

// Publishes the library of an entry in the folder of the engine; false when
// the cache has none or it cannot be published whole, and then it is compiled.
@(private)
engine_cache_take :: proc(s:^store.Store,entry:string,paths:Engine_Paths,library:Engine_Library) -> bool {
    binary,_:=engine_library_files(paths,library,context.temp_allocator)
    return binary_cache_publish(s,ENGINE_CACHE,entry,binary)
}

// Keeps a library just built in the cache.
@(private)
engine_cache_store :: proc(s:^store.Store,entry:string,paths:Engine_Paths,library:Engine_Library) {
    binary,_:=engine_library_files(paths,library,context.temp_allocator)
    binary_cache_put(s,ENGINE_CACHE,entry,binary)
}

// What the stamp of the binaries in folder says they were built from, to tell
// later whether a program that started from them runs the last ones built,
// and what a build changed since (engine_swap). "" without one.
engine_stamp_of :: proc(folder:string,allocator:=context.allocator) -> string {
    data,_:=os.read_entire_file(project.path(folder,ENGINE_STAMP,allocator=context.temp_allocator),allocator)
    return string(data)
}

// What a program that started from the binaries of one stamp does with those
// of another, which a build left since. The libraries of a dev build call
// each other through tables (Declare_Desc.slots), so one built again that
// declares what it did is taken in place (host.library_swap): only the
// bodies of its procedures are other. restart says in a line what keeps the
// program from going on with the ones it runs: a declaration that changed,
// and with it the layouts, the constants and the inline bodies whatever names
// it compiled in; a library that keeps what a newer one would not have; the
// programs themselves.
engine_swap :: proc(mode:Engine_Mode,running,now:string,allocator:=context.allocator) -> (swapped:[]Engine_Library,restart:string) {
    if mode!=.Dev {return nil,"a release build of the engine calls its libraries directly"}
    libraries:=engine_libraries(mode,allocator)
    was,was_read:=engine_stamp_parse(running,libraries)
    is,is_read:=engine_stamp_parse(now,libraries)
    if !was_read || !is_read || was.declares!=is.declares {return nil,"the build of the engine lays its binaries out another way"}
    list:=make([dynamic]Engine_Library,allocator)
    for library,which in libraries {
        if is.libraries[which].sources==0 {return nil,fmt.aprintf("%s did not build",library.file,allocator=allocator)}
        if was.libraries[which]==is.libraries[which] {continue}
        declared:=is.declared[which]
        switch {
        case was.declared[which].hash!=declared.hash:
            return nil,fmt.aprintf("the declaration %s changed",declared.moved!=""?declared.moved:library.file,allocator=allocator)
        case declared.pinned!="":
            return nil,fmt.aprintf("%s keeps what a newer one would not have (%s)",library.file,declared.pinned,allocator=allocator)
        }
        append(&list,library)
    }
    if was.programs!=is.programs || was.programs_against!=is.programs_against {return nil,"the compiler or the flags of the build changed"}
    return list[:],""
}

// The stamp of the last build of a mode, of these libraries; false when
// there is none, it does not read or it is of other libraries.
@(private)
engine_stamp_read :: proc(file:string,libraries:[]Engine_Library) -> (stamp:Engine_Stamp,ok:bool) {
    data,error:=os.read_entire_file(file,context.temp_allocator)
    if error!=nil {return}
    return engine_stamp_parse(string(data),libraries)
}

@(private)
engine_stamp_parse :: proc(text:string,libraries:[]Engine_Library) -> (stamp:Engine_Stamp,ok:bool) {
    lines:=strings.split_lines(strings.trim_space(text),context.temp_allocator)
    if len(lines)!=1+len(libraries) {return}
    fields:=strings.fields(lines[0],context.temp_allocator)
    if len(fields)!=3 {return}
    stamp.declares=strconv.parse_int(fields[0],10) or_return
    stamp.programs=strconv.parse_u64_of_base(fields[1],16) or_return
    stamp.programs_against=strconv.parse_u64_of_base(fields[2],16) or_return
    stamp.libraries=make([]Library_Stamp,len(libraries),context.temp_allocator)
    stamp.declared=make([]Library_Declared,len(libraries),context.temp_allocator)
    // One line per library, in their order, each with its name.
    for line,index in lines[1:] {
        of:=strings.fields(line,context.temp_allocator)
        if len(of)!=7 || of[3]!=libraries[index].name {return}
        stamp.libraries[index].sources=strconv.parse_u64_of_base(of[0],16) or_return
        stamp.libraries[index].tools=strconv.parse_u64_of_base(of[1],16) or_return
        stamp.libraries[index].against=strconv.parse_u64_of_base(of[2],16) or_return
        stamp.declared[index].hash=strconv.parse_u64_of_base(of[4],16) or_return
        stamp.declared[index].moved,stamp.declared[index].pinned=strings.trim_prefix(of[5],"-"),strings.trim_prefix(of[6],"-")
    }
    return stamp,true
}

@(private)
engine_stamp_write :: proc(file:string,stamp:Engine_Stamp,libraries:[]Engine_Library) -> os.Error {
    b:=strings.builder_make(context.temp_allocator)
    for library,index in stamp.libraries {
        declared:=stamp.declared[index]
        fmt.sbprintf(&b,"\n%x %x %x %s %x %s %s",library.sources,library.tools,library.against,libraries[index].name,declared.hash,declared.moved!=""?declared.moved:"-",declared.pinned!=""?declared.pinned:"-")
    }
    return os.write_entire_file(file,fmt.tprintf("%d %x %x%s",stamp.declares,stamp.programs,stamp.programs_against,strings.to_string(b)))
}

// The collections of the packages of the engine, both at its root: the copy of
// Kai (kai.lock) is as its own repository has it, whose packages import each
// other as kai:.
@(private)
ENGINE_COLLECTIONS :: [2]string{"mirai:","kai:"}

// The flags that give the compiler the packages of the engine at root.
engine_collection_flags :: proc(root:string,allocator:=context.allocator) -> (flags:[len(ENGINE_COLLECTIONS)]string) {
    for collection,at in ENGINE_COLLECTIONS {
        flags[at]=strings.concatenate({"-collection:",collection[:len(collection)-1],"=",root},allocator)
    }
    return
}

// The package of the engine an import names; false for one of another collection.
@(private)
engine_import :: proc(literal:string) -> (path:string,ok:bool) {
    for collection in ENGINE_COLLECTIONS {
        if strings.has_prefix(literal,collection) {return literal[len(collection):],true}
    }
    return
}

// An import as the build names it: a package of the engine as mirai:, whoever imports it.
@(private)
import_canonical :: proc(literal:string,allocator:=context.temp_allocator) -> string {
    path,ok:=engine_import(literal)
    if !ok || strings.has_prefix(literal,ENGINE_COLLECTIONS[0]) {return literal}
    return strings.concatenate({ENGINE_COLLECTIONS[0],path},allocator)
}

// -o and the attributes, the same for every binary of the engine and every
// library of a project: the layouts of what they share follow from them.
@(private)
engine_flags :: proc(root:string,dev:bool) -> [dynamic]string {
    flags:=make([dynamic]string,context.temp_allocator)
    // The debug information lets a crash report of what ships name the procedure and the line; it does not
    // change the code. In dev it is written again with every library that compiles: MIRAI_ODIN_FLAGS=-debug asks for it.
    append(&flags,dev?"-o:minimal":"-o:speed",fmt.tprintf("-custom-attribute:%s",CUSTOM_ATTRIBUTES))
    if !dev {append(&flags,"-debug")}
    path_flags(&flags,{root},context.temp_allocator)
    platform_flags(root,&flags,false,context.temp_allocator)
    environment_flags(&flags,context.temp_allocator)
    return flags
}

// The sources of some packages under root, sorted, with the files they load
// (#load and its kin: what is built from them reads those too), and the files
// given besides. texts: where the text of each source read goes, by its path,
// for the fingerprint of them not to read it again. listed_only: the sources
// alone, which are not read for what they load.
@(private)
engine_sources :: proc(root:string,packages:[]string,files:[]string={},texts:^map[string][]byte=nil,listed_only:=false) -> []string {
    list:=make([dynamic]string,context.temp_allocator)
    for path in packages {
        folder:=project.path(root,path,allocator=context.temp_allocator)
        entries,_:=base.source_list(folder,context.temp_allocator)
        for entry in entries {
            if entry.kind!=.File || !strings.has_suffix(entry.name,".odin") || strings.has_suffix(entry.name,"_test.odin") {continue}
            path:=slashes(project.path(folder,entry.name,allocator=context.temp_allocator),context.temp_allocator)
            append(&list,path)
            if listed_only {continue}
            text,error:=os.read_entire_file(path,context.temp_allocator)
            if texts!=nil && error==nil {texts[path]=text}
            for loaded in loaded_files(string(text),folder) {
                if !slice.contains(list[:],loaded) {append(&list,loaded)}
            }
        }
    }
    for file in files {append(&list,slashes(file,context.temp_allocator))}
    slice.sort(list[:])
    return list[:]
}

// The package a library is built from: it imports the others, each with its
// collection (entry_imports), and their exports go into the library.
@(private)
entry_write :: proc(stage,name:string,imports:[]string) -> (changed,written:bool) {
    folder:=project.path(stage,name,allocator=context.temp_allocator)
    if os.make_directory_all(folder)!=nil {return}
    b:=strings.builder_make(context.temp_allocator)
    fmt.sbprintfln(&b,"package %s\n",name)
    for path in imports {fmt.sbprintfln(&b,"import _ \"%s\"",path)}
    wrote,error:=write_changed(project.path(folder,"library.odin",allocator=context.temp_allocator),strings.to_string(b))
    return wrote,error==nil
}

// The packages of a collection as a library imports them.
@(private)
entry_imports :: proc(collection:string,packages:[]string) -> [dynamic]string {
    imports:=make([dynamic]string,0,len(packages),context.temp_allocator)
    for path in packages {append(&imports,fmt.tprintf("%s:%s",collection,path))}
    return imports
}

@(private="file")
engine_fail :: proc(failure:Failure,step,text:string) -> Engine_Result {
    return {status=.Failed,failure=failure,step=strings.clone(step),text=strings.clone(text)}
}

// What the programs load besides the libraries of the engine: SDL3.
@(private)
sdl_copy :: proc(root,folder,compiler:string,allocator:=context.allocator) -> Copy {
    from,name:string
    when ODIN_OS==.Windows {
        odin_root,configured:=os.lookup_env("ODIN_ROOT",context.temp_allocator)
        if !configured || odin_root=="" {
            cut:=strings.last_index_any(compiler,"/\\")
            odin_root=cut>=0?compiler[:cut]:"."
        }
        name="SDL3.dll"
        from=project.path(odin_root,"vendor/sdl3",name,allocator=allocator)
    } else when ODIN_OS==.Linux {
        name="libSDL3.so.0"
        from=project.path(linux_deps(root),"sdl3/lib",name,allocator=allocator)
    } else when ODIN_OS==.Darwin {
        if sdl,relocatable:=macos_sdl(root);relocatable {
            name=MACOS_SDL
            from=project.path(sdl,name,allocator=allocator)
        }
    }
    if from=="" || !base.is_file(from) {return {}}
    return {from=from,to=project.path(folder,name,allocator=allocator),binary=true}
}
