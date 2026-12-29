package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "mirai:cook/build"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"

// mirai import: the import runs in the import program of the engine
// (cook/import/sources.command), which the build of the engine makes next to
// the editor and the player: the importers and the prefab they write are
// engine code, and the tool builds without it. The engine is built first
// unless it is current, in the mode of build_mode_take,
// taking its turn only then; what that build says goes to stderr. The import
// program owns the machine's import turn once these builds finish. It loads
// the project's editor library for its importers, its prefab decorators and
// its types. One built from other sources is built again first, without
// checking the assets its code names or opening the editor, only when the
// project declares importers or decorators of its own. Otherwise that of its
// engine plugins alone stands in (import_project_write): the code of the game
// is not compiled, so one that waits for its assets imports them.
// The program runs in the current folder with the other arguments, and its
// exit code is the command's.

cmd_import :: proc(root:string,args:[]string) -> int {
    mode,rest:=build_mode_take(args)
    mode=build.engine_mode_resolve(root,mode)
    for folder in import_libraries_stale(root,rest,mode) {
        fmt.eprintfln("mirai import: building the stale editor library of %s",folder)
        if code,_,_:=build_project(root,.Editor,{folder},mode,library_only=true);code!=0 {return code}
    }
    if !c_libraries_current(root) || !build.engine_current(root,mode) {
        lock:=build_lock(root,"import")
        defer workspace.lock_release(&lock)
        if !ensure_runtime_dependencies(root) {return 1}
        if code:=engine_report(build.engine_build({engine_root=root,mode=mode}),root,os.stderr);code!=0 {return code}
    }
    here,_:=os.get_working_directory(context.temp_allocator)
    command:=make([dynamic]string,context.temp_allocator)
    append(&command,build.engine_paths(root,mode,context.temp_allocator).import_program)
    append(&command,..rest)
    return run(here,command[:])
}

// Whether a file is an image, a sound or a font by its extension.
@(private="file")
plain_source :: proc(path:string) -> bool {
    images,sounds,fonts:=project.IMAGE_EXTENSIONS,project.SOUND_EXTENSIONS,project.FONT_EXTENSIONS
    for known in ([3][]string{images[:],sounds[:],fonts[:]}) {
        for extension in known {if strings.equal_fold(filepath.ext(path),extension) {return true}}
    }
    return false
}

// What code declares to take part in imports (editor.Import_Format_Provider,
// editor.Import_Source_Provider, prefab.Prefab_Decorator).
@(private="file")
IMPORT_HOOKS :: [?]string{"Import_Format_Provider","Import_Source_Provider","Prefab_Decorator"}

// Whether the editor packages of a project, or of a plugin of its own, name one of IMPORT_HOOKS.
@(private="file")
import_hooked :: proc(p:^project.Project) -> bool {
    folders:=make([dynamic]string,context.temp_allocator)
    append(&folders,project.folder_path(p.root,.Editor,context.temp_allocator))
    parts:=project.PART_NAMES
    for index in p.active {
        if p.plugins[index].origin==.Project {append(&folders,project.path(p.plugins[index].folder,parts[.Editor],allocator=context.temp_allocator))}
    }
    for folder in folders {
        w:=os.walker_create(folder)
        defer os.walker_destroy(&w)
        for file in base.source_walk(&w) {
            if file.type!=.Regular || !strings.has_suffix(file.name,".odin") || strings.has_suffix(file.name,"_test.odin") {continue}
            text,error:=os.read_entire_file(file.fullpath,context.temp_allocator)
            if error!=nil {return true}
            for hook in IMPORT_HOOKS {if strings.contains(string(text),hook) {return true}}
        }
    }
    return false
}

// Writes the project of the engine plugins of p alone (project.import_project). "" when it cannot.
@(private="file")
import_project_write :: proc(p:^project.Project) -> string {
    m:=p.manifest
    m.plugins,m.sources={},{}
    count:=0
    for index in p.active {
        plugin:=&p.plugins[index]
        if plugin.origin!=.Engine || plugin.manifest.automatic {continue}
        if count==len(m.plugins) {return ""}
        m.plugins[count]=plugin.manifest.name
        count+=1
    }
    folder:=project.import_project(p.root,context.temp_allocator)
    if error:=os.make_directory_all(folder);error!=nil && !os.is_dir(folder) {return ""}
    return folder if project.manifest_write(project.path(folder,project.PROJECT_FILE,allocator=context.temp_allocator),&m).code==.None else ""
}

// The projects the import loads editor libraries from, whose libraries a build
// in mode would compile. One whose own library is not current, and that
// declares nothing for imports, gives way to that of its engine plugins.
import_libraries_stale :: proc(root:string,args:[]string,mode:Build_Mode) -> []string {
    explicit:string
    only:=false
    files:=make([dynamic]string,context.temp_allocator)
    for i:=0;i<len(args);i+=1 {
        switch args[i] {
        case "--project":
            if i+1>=len(args) {return nil}
            explicit=args[i+1]
            i+=1
        case "--store","--folder","--skeleton","--rdo-lambda","--alpha-coverage",
             "--lods","--parts","--front","--scale","--rig","--rig-crotch",
             "--rig-neck","--sound":
            i+=1
        case "--only":
            only=true
            i+=1
        case:
            if positional(args[i]) {append(&files,args[i])}
        }
    }
    // The import loads no library for these, but to look for who claims --only.
    if !only {
        for i:=len(files)-1;i>=0;i-=1 {if plain_source(files[i]) {ordered_remove(&files,i)}}
    }
    if len(files)==0 {return nil}
    candidates:=files[:]
    if explicit!="" {candidates=[]string{explicit}}
    stale:=make([dynamic]string,context.temp_allocator)
    for path in candidates {
        native,path_error:=base.file_path(path)
        if path_error!=nil || !os.exists(native) {continue}
        folder:=project_of(path if os.is_dir(native) else os.dir(path),context.temp_allocator)
        if folder=="" || slice.contains(stale[:],folder) {continue}
        p,error:=project.open(folder,root,context.temp_allocator)
        if error.code!=.None {continue}
        alone:=project.import_project(folder,context.temp_allocator)
        if build.target_state(&p,.Editor,"",mode==.Dev,mode)!=.Current {
            if !import_hooked(&p) {
                if made:=import_project_write(&p);made!="" {
                    if p,error=project.open(made,root,context.temp_allocator);error.code==.None {
                        if build.target_state(&p,.Editor,"",mode==.Dev,mode)!=.Current {append(&stale,made)}
                        continue
                    }
                }
            }
            append(&stale,folder)
        }
        _=os.remove(project.path(alone,project.PROJECT_FILE,allocator=context.temp_allocator))
    }
    return stale[:]
}
