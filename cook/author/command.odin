package author

import "core:fmt"
import "core:io"
import "core:mem/virtual"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strconv"
import "core:strings"
import "mirai:asset"
import "mirai:cook/far"
import "mirai:cook/workspace"
import "mirai:core"
import "mirai:engine/gui"
import escene "mirai:engine/scene"
import "mirai:host"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// The commands mirai ui, mirai scene, mirai texts and mirai records, which
// the author program of the engine runs: a project reads, checks and writes
// the documents of its interfaces and scenes, the texts of its .strings and
// its tables of game data (records_command.odin), with no editor.
//
//   read <asset> [--out <file>]   the document of the asset, as ui.inspect or
//                                 scene.inspect with root give it
//   write <asset> <document>      makes the asset say what the file of the
//                                 document declares, as ui.write and
//                                 scene.write do; an asset that does not
//                                 exist yet is made
//   check [<asset>...]            what the assets, all without one, would fail
//                                 with in the game; of an interface also, as
//                                 advice, what mirai ui audit and, without
//                                 assets, mirai texts missing say (ui_check.odin)
//   texts list                    every key and what it says in each language,
//                                 as the CSV translators take
//   texts set <key> <language> <text>   makes a key say a text in a language,
//                                 by its code; a key no .strings has is added
//   texts missing                 who shows a key no .strings has, and the
//                                 keys that say nothing in a language of the game
//   texts export <file.csv>       the CSV of list, to a file
//   texts import <file.csv>       makes the keys of a CSV say its texts
//
// UI documents are the project files. Only explicit checks and path queries need game types.
// Scene documents refresh their generated layouts on demand. Checks use the compiled game.

// The asset may also be a file outside the assets of the project: that file
// read in place of the asset with its id (another version of it, as git
// gives one to diff), or as one more asset when the project has no asset with
// its id. Given several --project, the command runs on the first whose assets
// have the asset of the first file it names.

COMMAND_USAGE :: `Usage: mirai ui describe [Kind] | paths <asset> <node> <binding> [prefix]
       mirai ui read <asset> [--node N] [--summary] [--out <file>]
       mirai scene read <scene|prefab> [--root <path|id>] [--entity <path|id>] [--name <glob>] [--component <Name>] [--summary] [--out <file>]
       mirai ui write|patch <asset> <[--file] path | JSON | -> [...]
       mirai scene write|patch <asset> <[--file] path | JSON | -> [...] [--revision R] [--dry-run (patch only)]
       mirai ui|scene check [<asset>...]
       mirai texts list | missing | set <key> <language> <text> | export <file.csv> | import <file.csv>
       mirai records create <table> [<document>] | read <table> [--out <file>] | write|patch <table> <[--file] path | JSON | -> [...] | check [<table>...]`

// What a command reads and writes: the interfaces, or the scenes.
Document_Kind :: enum u8 {Ui,Scene}

// The extension of the assets of each kind.
KIND_EXTENSIONS :: [Document_Kind]string{.Ui=".ui",.Scene=".scene"}

@(private="file")
kind_extension :: proc(kind:Document_Kind) -> string {
    extensions:=KIND_EXTENSIONS
    return extensions[kind]
}

@(private="file")
kind_name :: proc(kind:Document_Kind) -> string {return "ui" if kind==.Ui else "scene"}

// The project a command works on: its assets and, when it was built, the
// types of its game.
Project :: struct {
    root:string,
    name:string,
    assets_root:string,
    registry:asset.Registry,
    types:asset.Types,
    assets:Assets,
    library:host.Project_Library,
    portable:core.World_Info,
    dry_run:bool,
    expected:string, // offline scene revision, checked under the writer lock
    info:^core.World_Info, // generated layouts or compiled game types
    source:string,         // the code of the language its texts are written in (UI_Settings.source)
    untyped:string,        // why it has none, with what gives them
    recipe_folders:[]string,
    recipes:[]Recipe,       // of the engine and of its active plugins
    user:rawptr,
    put:proc(user:rawptr,path:string,bytes:[]u8) -> string, // open editor transaction
    scratch:Scratch_World,  // where a recipe is run; made the first time
    levels:Scene_Levels,
}

// What builds the library the types of a game come from.
BUILD_FIX :: "mirai build editor <project> builds it"

// Opens the project at root with the assets of its plugins. library false
// leaves the types of its game out. problem: why it does not open.
project_open :: proc(p:^Project,root,engine:string,library:=true,lazy_recipes:=false,generate:Schema_Generate=nil) -> (problem:string) {
    opened,error:=project.open(root,engine,context.temp_allocator)
    if error.code!=.None {return project.error_text(root,error,context.temp_allocator)}
    if generate!=nil {if why:=scene_types(p,&opened,generate);why!="" {return why}}
    p.root=strings.clone(opened.root)
    p.name=strings.clone(base.text_get(opened.manifest.name[:]))
    p.assets_root=project.folder_path(p.root,.Assets)
    mounts,listed:=host.project_assets(&opened,context.temp_allocator)
    if !listed {return "out of memory to list its assets"}
    cache:=project.path(p.root,".mirai","registry.idx",allocator=context.temp_allocator)
    if !asset.registry_init(&p.registry,p.assets_root,cache) {return "out of memory for the asset index"}
    for mount in mounts {asset.registry_mount(&p.registry,mount.folder,mount.prefix)}
    asset.types_init(&p.types)
    p.assets={&p.registry,&p.types}
    if os.is_dir(p.assets_root) && asset.registry_scan(&p.registry)!=.None {return fmt.tprintf("the assets of %s could not be read",p.assets_root)}
    ui_settings:gui.UI_Settings
    project.settings_load({{name="UI_Settings",info=type_info_of(gui.UI_Settings),value=&ui_settings,default=proc(dst:rawptr) {(^gui.UI_Settings)(dst)^=gui.UI_SETTINGS_DEFAULT}}},p.root,engine,{.Project})
    p.source=strings.clone(base.text_get(ui_settings.source[:]))
    if library {project_library_open(p)}
    p.recipe_folders=project.recipe_folders(&opened,context.temp_allocator)
    if !lazy_recipes {p.recipes=recipes_read(p.recipe_folders)}
    return ""
}

project_close :: proc(p:^Project) {
    scene_levels_destroy(&p.levels)
    scratch_world_free(&p.scratch)
    recipes_free(p.recipes)
    if p.library.handle!=nil {host.project_library_unload(&p.library)}
    asset.registry_destroy(&p.registry)
    asset.types_destroy(&p.types)
    delete(p.root)
    delete(p.name)
    delete(p.assets_root)
    delete(p.source)
    delete(p.untyped)
    p^={}
}

// The types of the game of the project: those of the library of its editor.
@(private="file")
project_library_open :: proc(p:^Project) {
    path:=project.project_library(p.root,"editor",context.temp_allocator)
    if !os.is_file(path) {
        p.untyped=strings.clone("the project has no built library, where the types of its game are: "+BUILD_FIX)
        return
    }
    library,error:=host.project_library_load(path)
    if error!=.None {
        p.untyped=fmt.aprintf("%s; %s again",host.library_error_text(error,path),BUILD_FIX)
        return
    }
    p.library=library
    p.info=&p.library.info
}

// The path of an asset as the registry names it, from how a person names it:
// under the folder of the assets, with forward slashes.
asset_path :: proc(path:string) -> string {
    forward,_:=strings.replace_all(path,"\\","/",context.temp_allocator)
    return strings.trim_prefix(strings.trim_prefix(forward,"./"),"assets/")
}

// ---------------------------------------------------------------- interfaces

// The document of the .ui a path or an id names, as ui.inspect gives it.
ui_read :: proc(p:^Project,named:string,out:^serial.Writer,node:="",summary:=false) -> (problem:string) {
    id,unknown:=asset.registry_resolve(&p.registry,asset_path(named),".ui")
    if unknown!="" {return fmt.tprintf("asset: %s",unknown)}
    return document_read(p.assets,id,node,out,p.source,summary)
}

// What a write did.
Written :: struct {
    path:string, // of the asset, in the temporary allocator
    fresh:bool,  // the file did not exist
    same:bool,   // the file already said it: nothing was written
    changed:bool, // a scene: something of an entity it kept is another
    first:string, // a scene: the first thing that is, in the temporary allocator
    followed:int, // an interface: the files that use it as a widget and were written to follow its parameters
    made,removed:int,
    derived:[]string, // a scene: what the document left to derive and what it became, in the temporary allocator
    stored:[]escene.Stored, // a scene: the components of the game the file stored with another layout, now written with the game's
}

// Makes the .ui a path names say what a document declares, as ui.write does:
// a path that names nothing yet makes the file, whose id is the
// same for that path every time. A document ui.write refuses is refused, and
// the file stays as it was, and the files that use it as a widget follow
// where its parameters go now. A loaded game supplies path checks.
// outside: the file of a .ui outside the
// assets of the project, read in memory by its id, which the bytes go back to. problem: why.
ui_write :: proc(p:^Project,named,text:string,outside:="",patch:=false) -> (written:Written,problem:string) {
    path:=asset_path(named)
    record,found:=asset.registry_find_path(p.assets.registry,path)
    fresh:=!found && strings.has_suffix(path,".ui") && !strings.contains_rune(path,':')
    id:base.Asset_Id
    if fresh {
        if patch {return {},"patch needs an existing interface"}
        id=asset.content_id(p.name,"ui",path)
    } else {
        unknown:string
        if id,unknown=asset.registry_resolve(p.assets.registry,path,".ui");unknown!="" {return {},fmt.tprintf("asset: %s",unknown)}
        if record,found=asset.registry_find(p.assets.registry,id);!found {
            return {},fmt.tprintf("asset %s is not a .ui of the project; pass the path of a .ui of the project or its id",named)
        }
        if why:=asset.registry_version_problem(record);why!="" {return {},why}
        path=strings.clone(record.path,context.temp_allocator)
    }
    texts:=texts_read(p.assets,p.source)
    bytes,changes,why:=ui_apply(p.assets,p.info,id,"",text,&texts,&written,fresh,patch)
    if why!="" {return {},why}
    written.path,written.fresh=path,fresh
    file:=project.path(p.assets_root,path,allocator=context.temp_allocator) if fresh else asset.registry_file_path(p.assets.registry,path,context.temp_allocator)
    if outside!="" {file,written.path=outside,outside}
    if problem=file_put(p,file,path,bytes,&written);problem!="" {return}
    if problem=texts_put(p,&texts);problem!="" {return}
    for change in changes {
        path:=strings.clone(doc_path(p.assets,change.id),context.temp_allocator)
        put:Written
        if problem=file_put(p,asset.registry_file_path(p.assets.registry,path,context.temp_allocator),path,change.bytes,&put);problem!="" {return}
        written.followed+=1
    }
    return
}

// Writes a changed asset and refreshes the registry.
@(private)
file_put :: proc(p:^Project,file,path:string,bytes:[]u8,written:^Written) -> (problem:string) {
    if p.put!=nil {return p.put(p.user,path,bytes)}
    if current,error:=os.read_entire_file(file,context.temp_allocator);error==nil && slice.equal(current,bytes) {
        written.same=true
        return ""
    }
    if slash:=strings.last_index_byte(file,'/');slash>0 {os.make_directory_all(file[:slash])}
    if serial.file_write_atomic(file,bytes)!=.None {return fmt.tprintf("%s could not be written. Nothing changed",file)}
    if asset.registry_refresh(p.assets.registry,{path})!=.None {return fmt.tprintf("%s was written and the assets could not be read again",file)}
    return ""
}

// Writes the .strings the changes of the texts touched. problem: why it could not.
texts_put :: proc(p:^Project,t:^Texts) -> (problem:string) {
    written:[]Texts_Written
    if written,problem=texts_written(t,p.assets.types,asset.content_id(p.name,"strings",TEXTS_HOME));problem!="" {return}
    for file in written {
        put:Written
        if problem=file_put(p,asset.registry_file_path(p.assets.registry,file.path,context.temp_allocator),file.path,file.bytes,&put);problem!="" {return}
    }
    return ""
}

// mirai texts: the keys of the .strings of the project, read and written
// through texts.odin as the editor does it. Exit code 1 for missing when
// something is.
@(private="file")
texts_command :: proc(p:^Project,args:[]string,output,errors:io.Writer) -> int {
    t:=texts_read(p.assets,p.source)
    problem:=""
    switch {
    case len(args)==1 && args[0]=="list":
        fmt.wprint(output,texts_csv(&t))
    case len(args)==1 && args[0]=="missing":
        lines:=texts_missing(&t,texts_uses(p.assets))
        for line in lines {fmt.wprintln(output,line)}
        return 1 if len(lines)>0 else 0
    case len(args)==2 && args[0]=="export":
        if serial.file_write_atomic(args[1],transmute([]u8)texts_csv(&t))!=.None {problem=fmt.tprintf("%s could not be written",args[1])}
    case len(args)==4 && args[0]=="set":
        problem=texts_set(&t,args[1],args[2],args[3])
    case len(args)==2 && args[0]=="import":
        bytes,error:=os.read_entire_file(args[1],context.temp_allocator)
        if error!=nil {problem=fmt.tprintf("%s could not be read",args[1])} else {
            set:int
            if set,problem=texts_csv_take(&t,string(bytes));problem=="" {fmt.wprintfln(output,"%d texts",set)} else {problem=fmt.tprintf("%s: %s. Nothing changed",args[1],problem)}
        }
    case:
        fmt.wprintln(errors,COMMAND_USAGE)
        return 2
    }
    if problem=="" {problem=texts_put(p,&t)}
    if problem!="" {
        fmt.wprintfln(errors,"mirai texts %s: %s",args[0],problem)
        return 1
    }
    return 0
}

// Checks the .ui of the project, or those of ids, against the types of the
// game: what does not load, the names that resolve to nothing, the paths
// they bind that it lacks and the procedures their Draw nodes name.
ui_check :: proc(p:^Project,ids:[]base.Asset_Id,problems:^[dynamic]Bind_Problem,warnings:io.Writer) {
    types:Bind_Types
    defer bind_types_free(&types)
    if len(ids)==0 {
        bind_check_all(problems,&types,context.allocator,p.assets,p.info,warnings)
    } else {
        for id in ids {bind_check_file(problems,&types,context.allocator,p.assets,p.info,id,warnings)}
    }
}

// ---------------------------------------------------------------- the command

@(private="file")
Run :: struct {
    p:^Project,
    kind:Document_Kind,
    verb:string,
    input:io.Reader,
    output,errors:io.Writer,
    failed:bool,
}

@(private="file")
run_fail :: proc(run:^Run,what,why:string) {
    run.failed=true
    if what=="" {fmt.wprintfln(run.errors,"mirai %s %s: %s",kind_name(run.kind),run.verb,why)}
    else {fmt.wprintfln(run.errors,"mirai %s %s: %s: %s",kind_name(run.kind),run.verb,what,why)}
}

query_print :: proc(result:$T,problem:string,output,errors:io.Writer) -> int {
    if problem!="" {fmt.wprintln(errors,problem);return 1}
    encoded,ok:=serial.text_encode(result,.Line,context.temp_allocator)
    if !ok {fmt.wprintln(errors,"could not encode result");return 1}
    fmt.wprintln(output,serial.json_compact_in_place(encoded))
    return 0
}

command :: proc(args:[]string,output,errors:io.Writer,generate:Schema_Generate,input:io.Reader={}) -> int {
    engine:string
    roots:=make([dynamic]string,context.temp_allocator)
    rest:=make([dynamic]string,context.temp_allocator)
    for at:=0;at<len(args);at+=1 {
        switch args[at] {
        case "--project","--engine":
            if at+1>=len(args) {fmt.wprintln(errors,COMMAND_USAGE);return 2}
            switch args[at] {
            case "--project": append(&roots,args[at+1])
            case "--engine": engine=args[at+1]
            }
            at+=1
        case: append(&rest,args[at])
        }
    }
    if len(rest)<2 || rest[0]!="asset" && rest[0]!="ui" && rest[0]!="scene" && rest[0]!="texts" && rest[0]!="records" {fmt.wprintln(errors,COMMAND_USAGE);return 2}
    kind:=Document_Kind.Ui if rest[0]=="ui" else Document_Kind.Scene
    expected,dry_run,trimmed,valid:=workspace.author_options_take(rest[0],rest[1:])
    if !valid {fmt.wprintln(errors,COMMAND_USAGE);return 2}
    if (expected!="" || dry_run) && len(trimmed)!=3 {
        fmt.wprintln(errors,"--revision and --dry-run require exactly one scene and document pair")
        return 2
    }
    if len(trimmed)!=len(rest)-1 {
        copy(rest[1:],trimmed)
        resize(&rest,1+len(trimmed))
    }
    verb:=rest[1]
    if kind==.Ui && verb=="describe" {
        if len(rest)>3 {fmt.wprintln(errors,COMMAND_USAGE);return 2}
        name:=rest[2] if len(rest)>2 else ""
        result,why:=ui_describe(name)
        if (name=="" || why!="") && len(roots)>0 && os.is_file(project.path(roots[0],project.PROJECT_FILE,allocator=context.temp_allocator)) {
            catalog:Project
            if problem:=project_open(&catalog,roots[0],engine,false);problem!="" {fmt.wprintln(errors,problem);return 1}
            defer project_close(&catalog)
            result,why=ui_describe(name,catalog.assets)
            return query_print(result,why,output,errors)
        }
        return query_print(result,why,output,errors)
    }
    if rest[0]!="asset" && rest[0]!="texts" && rest[0]!="records" && verb!="read" && verb!="write" && verb!="check" && verb!="patch" && !(rest[0]=="ui" && (verb=="paths" || verb=="audit")) {
        fmt.wprintfln(errors,"mirai %s: there is no '%s'; it has read, write, patch and check\n%s",rest[0],verb,COMMAND_USAGE)
        return 2
    }
    if len(roots)==0 {append(&roots,".")}
    root:=project_choose(roots[:],engine,rest[2] if len(rest)>2 else "")
    p:=Project{expected=expected,dry_run=dry_run}
    writer:workspace.Lock
    defer workspace.lock_release(&writer)
    if workspace.author_writes(rest[0],verb) {
        lock,taken,holder,_:=workspace.lock_take(workspace.writer_path(root),fmt.tprintf("mirai %s pid %d",rest[0],os.get_pid()))
        if !taken {fmt.wprintfln(errors,"mirai %s: cannot take the workspace lock in %s (%s)",rest[0],root,holder);return 1}
        writer=lock
    }
    return command_project(&p,root,engine,kind,rest[:],input,output,errors,generate)
}

@(private="file")
command_project :: proc(p:^Project,root,engine:string,kind:Document_Kind,rest:[]string,input:io.Reader,output,errors:io.Writer,generate:Schema_Generate) -> int {
    verb:=rest[1]
    library:=workspace.author_runtime(rest[0],verb)
    portable:=rest[0]=="scene" && !library
    if problem:=project_open(p,root,engine,library,lazy_recipes=rest[0]!="scene" || !library,generate=generate if portable else nil);problem!="" {
        fmt.wprintfln(errors,"mirai %s %s: %s",rest[0],verb,problem)
        return 1
    }
    defer project_close(p)
    if library && p.info==nil {
        fmt.wprintfln(errors,"mirai %s %s: %s",rest[0],verb,p.untyped)
        return 1
    }
    if rest[0]=="asset" {
        usage :: "mirai asset search <query> [--kind K] [--field F] [--offset N]"
        if verb!="search" || len(rest)<3 {fmt.wprintln(errors,usage);return 2}
        filter,field:string
        offset:=0
        for at:=3;at<len(rest);at+=2 {
            if at+1>=len(rest) {fmt.wprintln(errors,usage);return 2}
            switch rest[at] {
            case "--kind": filter=rest[at+1]
            case "--field": field=rest[at+1]
            case "--offset":
                parsed:bool
                offset,parsed=strconv.parse_int(rest[at+1],10)
                if !parsed {fmt.wprintln(errors,usage);return 2}
            case: fmt.wprintln(errors,usage);return 2
            }
        }
        result,why:=asset_search(p.assets,rest[2],filter,field,offset)
        return query_print(result,why,output,errors)
    }
    if rest[0]=="ui" && verb=="audit" {return ui_audit_command(p,rest[2:],output,errors)}
    if kind==.Ui && verb=="paths" {
        if len(rest)<5 || len(rest)>6 {fmt.wprintln(errors,COMMAND_USAGE);return 2}
        id,problem:=asset.registry_resolve(&p.registry,asset_path(rest[2]),".ui")
        if problem!="" {fmt.wprintln(errors,problem);return 1}
        result,why:=ui_paths(p.assets,p.info,id,rest[3],rest[4],rest[5] if len(rest)>5 else "")
        return query_print(result,why,output,errors)
    }
    stride:=workspace.author_stride(verb)
    if verb=="read" && (slice.contains(rest,"--out") || slice.contains(rest,"--node") ||
        slice.contains(rest,"--root") || slice.contains(rest,"--entity") ||
        slice.contains(rest,"--name") || slice.contains(rest,"--component") ||
        slice.contains(rest,"--summary")) {stride=0}
    if stride==2 {
        stdin_count:=0
        for i:=3;i<len(rest);i+=2 {
            if rest[i]=="-" {stdin_count+=1}
        }
        if stdin_count>1 {
            fmt.wprintfln(errors,"mirai %s %s: stdin '-' can only be used once",rest[0],verb)
            return 2
        }
    }
    if stride>0 && len(rest)>2+stride {
        if (len(rest)-2)%stride!=0 {fmt.wprintln(errors,COMMAND_USAGE);return 2}
        part:=make([]string,stride+1,context.temp_allocator)
        part[0]=verb
        for i:=2;i<len(rest);i+=stride {
            copy(part[1:],rest[i:][:stride])
            if code:=command_one(p,rest[0],kind,part,input,output,errors);code!=0 {return code}
        }
        return 0
    }
    return command_one(p,rest[0],kind,rest[1:],input,output,errors)
}

@(private="file")
command_one :: proc(p:^Project,domain:string,kind:Document_Kind,args:[]string,input:io.Reader,output,errors:io.Writer) -> int {
    if domain=="texts" {return texts_command(p,args,output,errors)}
    if domain=="records" {return records_command(p,args,input,output,errors)}
    return project_run(p,kind,args[0],args[1:],output,errors,input)
}

// Of several projects, the one whose assets have the asset of a file: the
// first when none has it, or named is no file.
@(private="file")
project_choose :: proc(roots:[]string,engine,named:string) -> string {
    if len(roots)==1 || !os.is_file(named) {return roots[0]}
    file:asset.Asset
    if asset.asset_load(&file,named,context.temp_allocator)!=.None {return roots[0]}
    id:=file.blob.header.id
    asset.asset_close(&file)
    for root in roots {
        p:Project
        problem:=project_open(&p,root,engine,false)
        _,has:=asset.registry_find(&p.registry,id)
        project_close(&p)
        if problem=="" && has {return root}
    }
    return roots[0]
}

// The path of the registry an asset named by a command has, the one resolver
// of read, write and check: a path of the registry, with or without assets/,
// an id or a name the registry resolves, or a file, there or not yet, under
// the assets of the project or of a plugin. An existing file outside them, or
// one the registry leaves out (a recipe), is read in memory; a write puts it
// back in that file. problem: why the name gives no asset of the kind.
@(private)
asset_named :: proc(p:^Project,named:string,kind:Document_Kind,writing:bool) -> (path,problem:string) {
    path=asset_path(named)
    if _,found:=asset.registry_find_path(&p.registry,path);found {return path,""}
    absolute,_:=strings.replace_all(project.path_absolute(named,context.temp_allocator),"\\","/",context.temp_allocator)
    if relative,under:=asset.registry_relative(&p.registry,absolute);under {
        // A file the registry leaves out, as those under .mirai, is read as one outside.
        if _,known:=asset.registry_find_path(&p.registry,relative);known || writing || !os.is_file(named) {return relative,""}
    }
    if !os.is_file(named) {return path,""}
    bytes,read:=os.read_entire_file(named,context.temp_allocator)
    if read!=nil {return "",fmt.tprintf("%s could not be read",named)}
    file:asset.Registry_File
    if kind!=.Ui || asset.ui_source_probe(&file,bytes)!=.None {
        binary:asset.Asset
        if asset.asset_take(&binary,bytes,context.temp_allocator)!=.None {return "",fmt.tprintf("%s is not a Mirai asset",named)}
        file.id,file.kind=binary.blob.header.id,binary.blob.header.kind
        asset.asset_close(&binary)
    }
    id,file_kind:=file.id,file.kind
    if kind==.Ui && file_kind!=asset.KIND_UI || kind==.Scene && !asset.scene_kind(file_kind) {return "",fmt.tprintf("%s is not a %s",named,kind_extension(kind))}
    // A scene is written by its file, which the registry saves to; a .ui, and anything read, in place of
    // the asset with its id, or as one more asset named by its id, which no file of the project is: a
    // .ui written goes back to its file (command_write).
    buffer:[base.ASSET_ID_TEXT]u8
    extension:=asset.PREFAB_EXTENSION if file_kind==asset.KIND_PREFAB else kind_extension(kind)
    path=strings.concatenate({base.asset_id_format(id,buffer[:]),extension},context.temp_allocator)
    if record,known:=asset.registry_find(&p.registry,id);known {path=strings.clone(record.path,context.temp_allocator)}
    if writing && kind==.Scene {path=absolute}

    if asset.registry_memory_set(&p.registry,path,bytes)!=.None {return "",fmt.tprintf("%s could not be read: memory ran out",named)}
    return path,""
}

// Only explicit path queries and checks need a game library for an interface.
project_run :: proc(p:^Project,kind:Document_Kind,verb:string,args:[]string,output,errors:io.Writer,input:io.Reader={}) -> int {
    run:=Run{p=p,kind=kind,verb=verb,input=input,output=output,errors=errors}
    if (kind!=.Ui || verb=="check" || verb=="paths") && p.info==nil {
        what:="a scene is read and written against the components of the game, with the values they start with" if kind==.Scene else "the paths an interface binds are checked against the types of the game, and nothing checks them now"
        run_fail(&run,"",fmt.tprintf("%s; %s",what,p.untyped!=""?p.untyped:BUILD_FIX))
        return 1
    }
    code:=0
    switch verb {
    case "read":  code=command_read(&run,args)
    case "write","patch": code=command_write(&run,args)
    case "check": code=command_check(&run,args)
    }
    if code==0 && run.failed {code=1}
    return code
}

// The document of an asset of the kind of the run.
@(private="file")
document_text :: proc(run:^Run,named:string,node:="",filter:Scene_Read_Filter={}) -> (text:string,problem:string) {
    out:serial.Writer
    serial.writer_init(&out,0,context.temp_allocator)
    switch run.kind {
    case .Ui:    problem=ui_read(run.p,named,&out,node,filter.summary)
    case .Scene: problem=scene_read(run.p,named,&out,filter=filter)
    }
    if problem!="" {return "",problem}
    return serial.json_compact_in_place(serial.writer_bytes(&out)),""
}

@(private="file")
command_read :: proc(run:^Run,args:[]string) -> int {
    names:=make([dynamic]string,context.temp_allocator)
    out,node:string
    filter:Scene_Read_Filter
    for at:=0;at<len(args);at+=1 {
        switch {
        case args[at]=="--out" && at+1<len(args) && out=="":
            out=args[at+1]
            at+=1
        case run.kind==.Ui && args[at]=="--node" && at+1<len(args) && node=="":
            node=args[at+1]
            at+=1
        case run.kind==.Scene && args[at]=="--root" && at+1<len(args) && filter.root=="":
            filter.root=args[at+1]
            at+=1
        case run.kind==.Scene && args[at]=="--entity" && at+1<len(args) && filter.entity=="":
            filter.entity=args[at+1]
            at+=1
        case run.kind==.Scene && args[at]=="--name" && at+1<len(args) && filter.name=="":
            filter.name=args[at+1]
            at+=1
        case run.kind==.Scene && args[at]=="--component" && at+1<len(args) && filter.component=="":
            filter.component=args[at+1]
            at+=1
        case args[at]=="--summary":
            filter.summary=true
        case !strings.has_prefix(args[at],"-"):
            append(&names,args[at])
        case:
            fmt.wprintln(run.errors,COMMAND_USAGE)
            return 2
        }
    }
    if len(names)==0 || (out!="" || node!="") && len(names)!=1 {fmt.wprintln(run.errors,COMMAND_USAGE);return 2}
    for named in names {
        path,taken:=asset_named(run.p,named,run.kind,false)
        if taken!="" {run_fail(run,named,taken);return 1}
        text,problem:=document_text(run,path,node,filter)
        if problem!="" {run_fail(run,named,problem);return 1}
        if out=="" {
            fmt.wprintln(run.output,text)
            continue
        }
        if !workspace.author_text_put(out,text) {run_fail(run,named,fmt.tprintf("%s could not be written",out));return 1}
        fmt.wprintfln(run.output,"%s: read to %s",named,out)
    }
    return 0
}

@(private="file")
path_of_kind :: proc(path:string,kind:Document_Kind) -> bool {
    if kind==.Scene {return asset.scene_path_kind(path)!=0}
    return strings.has_suffix(path,kind_extension(kind))
}

// Whether a path of the registry is of a folder mounted beside the assets of
// the project: those of a plugin.
@(private="file")
path_mounted :: proc(r:^asset.Registry,path:string) -> bool {
    for mount in r.mounts {
        if len(path)>len(mount.prefix) && strings.has_prefix(path,mount.prefix) && path[len(mount.prefix)]=='/' {return true}
    }
    return false
}

@(private="file")
command_write :: proc(run:^Run,args:[]string) -> int {
    if len(args)!=2 {fmt.wprintln(run.errors,COMMAND_USAGE);return 2}
    text,ok:=workspace.author_document_read(args[1],run.input)
    if !ok {run_fail(run,args[0],fmt.tprintf("%s could not be read",args[1]));return 1}
    path,problem:=asset_named(run.p,args[0],run.kind,true)
    if problem!="" {run_fail(run,args[0],problem);return 1}
    written:Written
    switch run.kind {
    case .Ui:
        // A .ui outside the assets of the project is written back to its own file.
        outside:=""
        if absolute:=project.path_absolute(args[0],context.temp_allocator);os.is_file(args[0]) {
            if _,under:=asset.registry_relative(&run.p.registry,absolute);!under {outside=absolute}
        }
        written,problem=ui_write(run.p,path,string(text),outside,run.verb=="patch")
    case .Scene:
        if run.p.dry_run {
            preview:Apply_Result
            _,problem=scene_write(run.p,path,string(text),true,&preview)
            return query_print(preview,problem,run.output,run.errors)
        }
        written,problem=scene_write(run.p,path,string(text),run.verb=="patch")
    }
    if problem!="" {run_fail(run,args[0],problem);return 1}
    state:="unchanged" if written.same else "made" if written.fresh else "written"
    fmt.wprintf(run.output,"%s: %s, %d made and %d removed",written.path,state,written.made,written.removed)
    if written.followed>0 {fmt.wprintf(run.output,"; %d files that use it follow its parameters",written.followed)}
    fmt.wprintln(run.output)
    for line in written.derived {fmt.wprintfln(run.output,"%s: %s",written.path,line)}
    for entry in written.stored {
        fmt.wprintf(run.output,"%s: %s is now stored with the layout of the game",written.path,entry.component)
        if len(entry.removed)>0 {fmt.wprintf(run.output,"; the stored fields %v, which it has under no name now, were lost",entry.removed)}
        if len(entry.incompatible)>0 {fmt.wprintf(run.output,"; the stored fields %v did not convert and start at their default",entry.incompatible)}
        fmt.wprintln(run.output)
    }
    return 0
}

@(private="file")
command_check :: proc(run:^Run,args:[]string) -> int {
    for arg in args {
        if strings.has_prefix(arg,"-") {fmt.wprintln(run.errors,COMMAND_USAGE);return 2}
    }
    count:=0
    switch run.kind {
    case .Ui:
        ids:=make([dynamic]base.Asset_Id,context.temp_allocator)
        for arg in args {
            path,taken:=asset_named(run.p,arg,.Ui,false)
            if taken!="" {run_fail(run,arg,taken);continue}
            id,unknown:=asset.registry_resolve(&run.p.registry,asset_path(path),".ui")
            if unknown!="" {run_fail(run,arg,unknown);continue}
            append(&ids,id)
        }
        if run.failed {return 1}
        problems:=make([dynamic]Bind_Problem,context.temp_allocator)
        ui_check(run.p,ids[:],&problems,run.errors)
        for &problem in problems {fmt.wprintln(run.output,bind_problem_text(run.p.assets,&problem))}
        count=len(problems)
        ui_advise(run.p,ids[:],run.output)
    case .Scene:
        count=scene_check(run,args)
    }
    if count>0 {
        fmt.wprintfln(run.errors,"mirai %s check: %d problems",kind_name(run.kind),count)
        return 1
    }
    if !run.failed {fmt.wprintln(run.output,"no errors" if run.kind==.Ui else "no problems")}
    return 0
}

// Checks the scenes args name; without one, those of the project and the
// recipes of the engine and of its plugins: each reads as its document and
// that document writes it back, and what it stores otherwise than the game
// reads it is said, a problem when a save loses values or nothing reads them.
// Without names, a scene whose key did not move since the last check (in
// SCENE_KEYS_FILE) is not checked again: what that check said is said. How
// many problems.
@(private="file")
scene_check :: proc(run:^Run,args:[]string) -> (count:int) {
    // What is said of the scenes outlives the temporary memory the checks of the next ones use.
    arena:virtual.Arena
    if virtual.arena_init_growing(&arena)!=nil {run_fail(run,"","memory ran out");return}
    defer virtual.arena_destroy(&arena)
    kept:=virtual.arena_allocator(&arena)
    Named :: struct {path,shown,file:string} // file: a recipe, outside the assets
    scenes:=make([dynamic]Named,kept)
    for arg in args {
        path,taken:=asset_named(run.p,arg,.Scene,false)
        if taken!="" {run_fail(run,arg,taken);continue}
        path=strings.clone(asset_path(path),kept)
        append(&scenes,Named{path,path,""})
    }
    whole:=len(args)==0
    if whole {
        for &file in run.p.registry.files {
            if file.state==.Asset && asset.registry_listed(&file) && path_of_kind(file.path,.Scene) && !path_mounted(&run.p.registry,file.path) {
                path:=strings.clone(file.path,kept)
                append(&scenes,Named{path,path,""})
            }
        }
        for recipe in run.p.recipes {
            path,taken:=asset_named(run.p,recipe.path,.Scene,false)
            if taken!="" {run_fail(run,recipe.path,taken);continue}
            append(&scenes,Named{strings.clone(path,kept),strings.clone(recipe.path,kept),strings.clone(recipe.path,kept)})
        }
    }
    settings:=make([dynamic]project.Setting,kept)
    for storage in run.p.info.storages {
        if storage.setting==.None {continue}
        bytes,error:=mem.alloc_bytes(storage.info.size,storage.info.align,kept)
        if error!=nil {run_fail(run,"","no memory for settings");return}
        append(&settings,project.Setting{name=storage.name,info=storage.info,value=raw_data(bytes),
            default=storage.default,named=run.p.info.schema.schema.named})
    }
    project.settings_default(settings[:])
    file:=project.settings_file(.Project,run.p.root,"",kept)
    data,read:=serial.file_read(file,kept)
    if read!=.Not_Found && read!=.None {run_fail(run,file,"cannot read settings");return}
    if read==.None {
        if error:=project.settings_parse(string(data),settings[:],true);error.code!=.None {
            run_fail(run,file,fmt.tprintf("line %d column %d: %s",error.line,error.column,error.detail))
            return
        }
    }
    keys:=project.path(project.folder_path(run.p.root,.Generated,context.temp_allocator),"build",SCENE_KEYS_FILE,allocator=context.temp_allocator)
    types:=scene_types_key(run.p,data) if whole else 0
    previous:=scene_keys_read(keys,types,kept)
    checked:=make([dynamic]Scene_Checked,kept)
    closure:=make([dynamic]u32,context.temp_allocator)
    for scene in scenes {
        key:=scene_key(run.p,scene.path,scene.file,types,&closure)
        if old,kept:=previous[scene.shown];kept && old.key==key && key!=0 && types!=0 {
            fmt.wprint(run.output,old.text)
            append(&checked,old)
            count+=old.problems
            continue
        }
        said:=strings.builder_make(kept)
        problems:=0
        outside:bool
        if problem:=scene_verify(run.p,scene.path,&outside);problem!="" {
            fmt.sbprintfln(&said,"%s: %s",scene.shown,problem)
            problems+=1
        }
        for entry in scene_stored(run.p,scene.path) {
            text,warning:=escene.stored_text(entry,scene.shown)
            fmt.sbprintln(&said,text)
            if warning {problems+=1}
        }
        if found,listed:=asset.registry_find_path(&run.p.registry,scene.path);listed && scene.file=="" {
            if flat:=far.far_flat_blends(&run.p.registry,found.id);flat>0 {
                fmt.sbprintfln(&said,"%s: advice: %d blended surfaces lie flat on opaque ones: give their materials alpha_mode Decal, which changes the surface under them before it is lit, in one pass, shadowed as it is",scene.shown,flat)
            }
            problems+=scene_advise(run.p,scene.path,&said,scene.shown,settings[:],found.id)
            left:=make([dynamic]far.Far_Left_Out,context.temp_allocator)
            far.far_decals_left_out(&run.p.registry,found.id,&left,context.temp_allocator)
            for each in left {
                section:="?"
                if record,known:=asset.registry_find(&run.p.registry,each.section);known {section=record.path}
                fmt.sbprintfln(&said,"%s: advice: %s, in the section %s, shows a decal, which the far mesh of the section leaves out: past the distance the section is drawn by its far mesh the surface under it shows without the decal. To see it from far, paint it into the material of that surface",scene.shown,each.entity,section)
            }
        }
        fmt.wprint(run.output,strings.to_string(said))
        // The key follows the scene and its prefabs: one that names entities of other scenes is checked each time.
        append(&checked,Scene_Checked{scene.shown,0 if outside else key,problems,strings.to_string(said)})
        count+=problems
    }
    if whole && types!=0 {scene_keys_write(keys,types,checked[:])}
    return
}

// Raise it when the check says something else of the same scenes and types: every key moves.
@(private="file")
SCENE_KEYS_VERSION :: 7
// In the build folder of the project: what the last check of all its scenes said of each.
SCENE_KEYS_FILE :: "scenes.keys"

@(private)
Scene_Checked :: struct {shown:string,key:u64,problems:int,text:string}

// What the check of a scene reads: the types of the game, the scene and the prefabs it places,
// by content.
@(private="file")
scene_key :: proc(p:^Project,path,file:string,types:u64,closure:^[dynamic]u32) -> u64 {
    if types==0 {return 0}
    if file!="" {
        bytes,error:=os.read_entire_file(file,context.temp_allocator)
        return base.hash_combine(types,base.hash64(bytes)) if error==nil else 0
    }
    found,listed:=asset.registry_find_path(&p.registry,path)
    if !listed {return 0}
    key:=base.hash_combine(types,found.content_hash)
    asset.registry_closure(&p.registry,found.id,closure)
    for needed in closure^ {key=base.hash_combine(key,p.registry.files[needed].content_hash)}
    return key
}

// The types of the game a scene is checked against; 0: unknown.
@(private)
scene_types_key :: proc(p:^Project,settings:[]u8=nil) -> u64 {
    if p.info==nil || p.info.schema==nil {return 0}
    w:serial.Writer
    serial.writer_init(&w,allocator=context.temp_allocator)
    serial.schema_write(&w,&p.info.schema.schema)
    key:=base.hash_combine(SCENE_KEYS_VERSION,base.hash64(serial.writer_bytes(&w)))
    if settings!=nil {key=base.hash_combine(key,base.hash64(settings))}
    for t in p.info.tables {key=base.hash_combine(base.hash_combine(key,base.name_hash(t.name)),base.name_hash(t.was))}
    return key|1
}

@(private)
scene_keys_read :: proc(file:string,types:u64,allocator:=context.allocator) -> map[string]Scene_Checked {
    previous:=make(map[string]Scene_Checked,allocator)
    data,error:=serial.file_read(file,allocator)
    if types==0 || error!=.None {return previous}
    r:=serial.reader_init(data)
    if serial.read_varint(&r)!=SCENE_KEYS_VERSION || serial.read_u64(&r)!=types {return previous}
    count:=serial.read_count(&r,11)
    for _ in 0..<count {
        entry:Scene_Checked
        entry.shown=serial.read_string(&r)
        entry.key=serial.read_u64(&r)
        entry.problems=int(serial.read_varint(&r))
        entry.text=serial.read_string(&r)
        if r.failed {break}
        previous[entry.shown]=entry
    }
    return previous
}

@(private)
scene_keys_write :: proc(file:string,types:u64,checked:[]Scene_Checked) {
    w:serial.Writer
    serial.writer_init(&w,allocator=context.temp_allocator)
    serial.write_varint(&w,SCENE_KEYS_VERSION)
    serial.write_u64(&w,types)
    serial.write_varint(&w,u64(len(checked)))
    for entry in checked {
        serial.write_string(&w,entry.shown)
        serial.write_u64(&w,entry.key)
        serial.write_varint(&w,u64(entry.problems))
        serial.write_string(&w,entry.text)
    }
    _=serial.file_write_atomic(file,serial.writer_bytes(&w))
}
