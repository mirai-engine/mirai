package build

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:cook/workspace"
import "mirai:core"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// The world of a project, generated from the attributes of its packages:
//
//   @(component) @(component,shared) @(component,locks="core.Transform")
//   @(component,replicated) @(component,replicated="owner") @(component,replicated="others")
//   @(component,replicated="object")
//   @(storage) @(storage,life="host") @(storage,life="setting") @(storage,life="machine")
//   @(storage,queue) @(storage,shared) @(storage,life="keep")
//   @(storage,life="persist") @(storage,life="transient")
//   @(step="fixed late",loops="game editor",stage="end",after="a b",before="c",server)
//   @(net_message) @(net_message,from="client",reliable) @(net_message,from="owner")
//   @(params) @(names) @(name_bits="T") @(name="...") @(actions)
//   @(draw="minimap") @(ui="picker")
//
// The engine's libraries (core, engine/*), the runtime/ of the active plugins
// and the game/ of the project go into World and Shared; the editor and the
// editor/ of plugins and of the project into Editor_World.

CUSTOM_ATTRIBUTES :: "component,storage,step,loops,stage,after,before,requires,server,prepare,shared,locks,life,replay_driver,replicated,description,queue,single,far,net_message,from,reliable,params,names,name_bits,name,name_requires,stale,steps,record,actions,draw,ui,was,test_world,editor"

PHASES :: [7]string{"input","fixed","frame","late","ui","render","release"}
UI_PHASE :: 4 // where the interfaces are built: the engine and the editor draw in it, a game shows .ui documents
PHASE_TITLES :: [len(PHASES)]string{"Input","Fixed","Frame","Late","Ui","Render","Release"}
FIXED_PHASE :: 1
LATE_PHASE :: 3
RELEASE_PHASE :: 6 // runs when a World is freed: from the game loop, never in a frame
LOOPS :: [2]string{"game","editor"}
// Every phase runs its steps by stage, in this order; a step that names none is in intent.
STAGES :: [7]string{"begin","input","intent","apply","simulate","react","end"}
STAGE_DEFAULT :: 2

@(private)
Package :: struct {
    path:string,   // import path: mirai:engine/render
    folder:string,
    name:string,   // declared
    alias:string,  // in the generated file
    editor:bool,
    plugin:int,    // into the plugins of the project; -1: not of a plugin
    used:bool,     // declares a type or a step
    files:[]^ast.File,
    names:map[string]Declaration, // package declarations, including defaults and storage hooks
}

@(private="file")
Declaration :: struct {file:^ast.File,decl:^ast.Value_Decl}

@(private="file")
Kind :: enum u8 {Component,Storage}

@(private="file")
Storage_Hook :: enum {copy,copy_kept,swap,free,reset,diff,save_prepare}

@(private)
Type :: struct {
    key:string, // path.Name
    name:string,
    pkg:^Package,
    kind:Kind,
    using declared:core.Declared,
    hooks:[Storage_Hook]string,
    replay_driver:bool, // manages replay itself or caches by immutable input
    fields:[dynamic]core.Field_Description, // a component: the comments on the lines of its fields
    locks:[dynamic]string, // keys, resolved later
    logs:[dynamic]string,  // a storage: its fields that are a core.Events
    queues:[dynamic]string,
    queue_only:bool,
    field:string,
    lock_id:int,
    default,for_device,procs:string, // the procedures the world being written calls for it: type_procs_write
    file:^ast.File,   // where it is declared
    value:^ast.Expr,  // its struct
    where_:string,    // its file and line, for an error
}

// A struct of game data: the row of the tables of .records assets, which
// records_gen.odin declares @(record="<the .records that declares it>").
@(private="file")
Record_Type :: struct {
    key,name:string,
    pkg:^Package,
    file:^ast.File,
    value:^ast.Expr,
    where_:string,
}

// A structure the network sends, @(net_message).
@(private="file")
Message :: struct {
    name:string,
    pkg:^Package,
    from:core.Message_From,
    reliable:bool,
}

@(private="file")
Param_Kind :: enum u8 {Table_Write,Table_Read,Storage_Write,Storage_Ref,Storage_Value,Storage_Stamp,Entities_Read,Commands,World_Ref,World_Read,App,App_Part,Records,Inbox}

// What host.App holds that a step receives by itself, bound by the type that
// names it: the call hands out what the application owns.
@(private="file")
App_Part :: struct {
    key:string,   // the type as a file names it: import path and name
    form:string,  // how a step receives it
    value:string, // in the generated call, from app
}

@(private="file")
APP_PARTS :: [?]App_Part{
    {"mirai:host.Assets","^host.Assets","app.assets"},
    {"mirai:host.Frame_Extras","^host.Frame_Extras","&app.extras"},
    {"mirai:render.Renderer","^render.Renderer","app.renderer"},
    {"mirai:engine/render.Renderer","^render.Renderer","app.renderer"},
    {"mirai:audio.Mixer","^audio.Mixer","app.mixer"},
    {"mirai:engine/audio.Mixer","^audio.Mixer","app.mixer"},
    {"mirai:std/jobs.Job_System","^jobs.Job_System","&app.jobs"},
    {"base:runtime.Allocator","runtime.Allocator","app.allocator"},
    {"core:mem.Allocator","mem.Allocator","app.allocator"},
    {"mirai:core.Texts","^core.Texts","host.app_texts(app)"},
}

@(private="file")
PARAM_FORMS :: "^core.Table(T), ^core.Table(T,.Read), core.Owned(T), core.Owned(T,.Read), ^S, core.Ref(S), S, core.Stamp(S), core.Inbox(M) of a @(net_message), core.Ref(core.Entities), core.Commands, core.World_Ref, core.World_Read, a part of the application (^host.Assets, ^host.Frame_Extras, ^render.Renderer, ^audio.Mixer, ^jobs.Job_System, runtime.Allocator, ^core.Texts) or ^host.App"

@(private="file")
Param :: struct {
    kind:Param_Kind,
    type:^Type,
    record:^Record_Type, // Records
    message:int,         // Inbox: its index in messages
    part:int,            // App_Part: its index in APP_PARTS
    optional_jobs:bool,   // may run serially in a test world without an application
    actions:^Action_Enum, // the enum of the generic @(params) it is a field of
    bundle:^Bundle, // the @(params) the step receives it in; nil when it receives it by itself
    path:[]Bundle_Field,
    root:string, // the parameter in the source procedure
    name:string,    // of the field in the bundle, or of the parameter
    arg:int,        // the parameter of the step it binds, by position
}

@(private="file")
Bundle_Field :: struct {name:string,bundle:^Bundle,actions:^Action_Enum}

// A struct whose fields are parameters of a step, @(params): a step receives
// it by value and each field is bound as that parameter alone would be.
@(private="file")
Bundle :: struct {
    key,name:string,
    pkg:^Package,
    file:^ast.File,
    record:^ast.Struct_Type,
    where_:string,
    fields:[dynamic]Param,
    valid:bool,
    visiting,settled:bool,
    generic:bool,      // struct($E:typeid): received for an @(actions) enum, B(E)
    owned:^Type, // the component of a built-in Owned view
    base_field:string, // of a generic one: the field of the @(names,actions) type, which takes the base of E
}

// A distinct integer whose constants are its values with names, @(names), or
// a mask whose bits are the values of one, @(name_bits).
@(private="file")
Named_Type :: struct {
    key,name:string,
    pkg:^Package,
    prefix:string,  // taken off the identifiers of its constants
    bits_of:string, // @(name_bits): the key of the type of its bits
    bits:int,       // of its integer; 0: not known here
    actions:bool,   // @(names,actions): its values are the members of the @(actions) enums
    where_:string,
}

// An enum @(actions): the actions of a library. Its members are values of
// the @(names,actions) type from base on, the libraries one after the other.
@(private="file")
Action_Enum :: struct {
    key,name:string,
    pkg:^Package,
    members:[dynamic]Action_Member,
    base:int,
    file:string, // full path
    where_:string,
}

@(private="file")
Action_Member :: struct {ident:string,line:int}

// A constant whose type may have names: kept until every type is read.
@(private)
Named_Value :: struct {
    type_key,ident,name:string,
    type:^Named_Type,
    pkg:^Package,
    file:string, // relative to the project, or to the engine for its packages and plugins
    line:int,
    explicit:bool, // @(name="...")
    requires:string, // @(name_requires="C"): the key of the component an entity needs to take this value
    requires_type:^Type,
    action:^Action_Enum, // a member of an @(actions) enum, whose value is number
    number:int,
    where_:string,
}

@(private="file")
Step :: struct {
    name:string,
    pkg:^Package,
    phases:[len(PHASES)]bool,
    loops:[2]bool,
    stage:int,
    after,before:[dynamic]string,
    required:[dynamic]^Type,
    stale:[dynamic]^Type,
    prepare:bool, // also readies a World before its first tick (core.Step_Info.prepare)
    server:bool, // runs only where the rules are decided: core.Network.role is not .Client
    params:[dynamic]Param,
    rank:int, // libraries, then declarations
    where_:string,
    file:string,
    source:^ast.File,
    literal:^ast.Proc_Lit,
    line:int,
}

// A named game callback for layout (@(ui)) or painting (@(draw)).
@(private="file")
Draw_Proc :: struct {
    build:bool,
    name,ident:string,
    pkg:^Package,
    where_:string,
}

@(private)
Generator :: struct {
    packages:[dynamic]^Package,
    walked:[dynamic]string, // every folder packages_find listed

    plugins:[]project.Plugin,
    types:[dynamic]^Type,
    messages:[dynamic]Message,
    by_key:map[string]^Type,
    bundles:map[string]^Bundle,
    bundle_list:[dynamic]^Bundle, // in the order they are declared
    named_types:map[string]^Named_Type,
    named_type_list:[dynamic]^Named_Type,
    named_values:[dynamic]Named_Value, // the constants of named types, once names_settle kept them
    action_enums:[dynamic]^Action_Enum, // in the order of the libraries
    action_by_key:map[string]^Action_Enum,
    actions_type:^Named_Type, // the @(names,actions) type
    records:[dynamic]^Record_Type,
    record_by_key:map[string]^Record_Type,
    steps:[dynamic]^Step,
    draws:[dynamic]Draw_Proc,
    queries:[dynamic]string, // typed query providers in World_Info
    rollback:[dynamic]string,
    errors:[dynamic]string,
    engine_root,root:string,
    defines:[]string,
    parsed:^Parsed, // what the build read already; nil: every package is read here
}

// The editor is built from editor_world; the game that ships from
// shipped_world, game_world (the world without an editor package) without the
// development plugins. The editor is the library the editor and the player
// load; game is the program that ships, with the engine in it.
Generated :: struct {
    game_world,editor_world,shipped_world,editor_main,game_main:string,
    errors:[]string,
    schema:[]u8,
    rollback:[]string, // unguarded fixed writes and mutable calls on host storage
    machine_settings:[]string, // the names of the @(storage,life="machine"): the sections the file of the engine gives a shipped game
    asset_refs:[]Asset_Ref,    // the assets the code of the project names, by path (which a build checks: asset_refs_check) or id
    reparsed:string,           // why the sources were parsed instead of taking the last generation (world_cache_take); "" when it was taken
}

// A string literal of the code of the project that ends in the extension of
// an asset ("pets/Dog.prefab"): the path of an asset of the project, of its
// plugins or of their packages, from the assets folder, and where it is
// written. Or a literal base.Asset_Id{a,b}: the id of an asset, with no path.
Asset_Ref :: struct {
    path:string,
    id:base.Asset_Id, // when path is "": an id may name no asset (one the code makes for itself)
    file:string,
    line,column:int,
    spawn:bool, // the path or id argument of scene.spawn
    shipped:bool, // in the code of the game that ships: not of an editor part or of a development plugin
}

// The packages of a project, read: what each declares, before anything is settled.
@(private)
generator_read :: proc(p:^project.Project,parsed:^Parsed=nil) -> (g:Generator) {
    g.parsed=parsed
    g.defines=manifest_defines(&p.manifest)
    g.plugins=p.plugins
    g.by_key=make(map[string]^Type)
    g.bundles=make(map[string]^Bundle)
    g.named_types=make(map[string]^Named_Type)
    g.action_by_key=make(map[string]^Action_Enum)
    g.record_by_key=make(map[string]^Record_Type)
    g.engine_root,g.root=p.engine_root,p.root
    packages_find(&g,p)
    for pkg in g.packages {package_read(&g,pkg)}
    return
}

// The source of the world packages and of the main packages. The world of
// the game that ships is generated only when shipped is asked for. It reads
// the code alone: the assets the code names may not exist yet, as an import
// or the content tool of the project makes them with what is generated.
world_generate :: proc(p:^project.Project,allocator:=context.allocator,shipped:=false,parsed:^Parsed=nil,schema:=false) -> (out:Generated) {
    context.allocator=allocator
    inputs:=world_cache_inputs(p,shipped)
    if taken,ok:=world_cache_take(p,&inputs,allocator);ok {return taken}
    defer if schema && len(out.errors)==0 {world_cache_keep(p,&inputs,&out)}
    out.reparsed=strings.clone(inputs.reason)
    g:=generator_read(p,parsed)
    for pkg in g.packages {
        if pkg.plugin>=0 {plugin_imports_check(p.plugins,pkg.plugin,pkg.files,&g.errors)}
    }
    generator_settle(&g)
    defaults_check(&g)
    out.asset_refs=asset_refs_collect(&g,p)
    out.errors=g.errors[:]
    out.rollback=g.rollback[:]
    if len(g.errors)>0 {return}
    if schema {
        out.schema=world_schema_bytes(&g)
        if len(out.schema)==0 {append(&g.errors,"could not build world_schema.bin")}
        out.errors=g.errors[:]
        if len(g.errors)>0 {return}
    }
    out.game_world=world_write(&g,false)
    out.editor_world=world_write(&g,true)
    out.shipped_world=out.game_world
    // Without the development plugins the world of the game that ships is generated again.
    kept:=make([dynamic]int,context.temp_allocator)
    for index in p.active {
        if !p.plugins[index].manifest.development {append(&kept,index)}
    }
    if shipped && len(kept)<len(p.active) {
        q:=p^
        q.active=kept[:]
        out.shipped_world,out.errors=world_generate_world(&q,parsed)
        if len(out.errors)>0 {return}
    }
    out.editor_main=library_entry("editor_world")
    machine:=make([dynamic]string)
    for t in g.types {
        if t.setting==.Machine {append(&machine,t.name)}
    }
    out.machine_settings=machine[:]
    out.game_main="// Generated by mirai. Do not edit.\npackage main\n\nimport \"core:os\"\nimport \"mirai:host\"\nimport world \"generated:shipped_world\"\n\nmain :: proc() {\n    info:=world.info()\n    root,_:=os.get_executable_directory(context.allocator)\n    os.exit(host.player_run(&info,root,\"\",os.args[1:]))\n}\n"
    return
}

// The game world of a project, for the world of the game that ships.
@(private="file")
world_generate_world :: proc(p:^project.Project,parsed:^Parsed) -> (string,[]string) {
    g:=generator_read(p,parsed)
    generator_settle(&g)
    if len(g.errors)>0 {return "",g.errors[:]}
    return world_write(&g,false),nil
}

@(private="file")
generator_settle :: proc(g:^Generator) {
    types_settle(g)
    names_settle(g)
    bundles_settle(g)
    for pkg in g.packages {steps_read(g,pkg)}
    for pkg in g.packages {draws_read(g,pkg)}
    for name in ([?]string{"world_query_open","ground_query_open"}) {
        owner:^Package
        for pkg in g.packages {
            if pkg.editor || name not_in pkg.names {continue}
            if owner!=nil {
                append(&g.errors,fmt.aprintf("%s and %s both declare %s: choose one query provider",owner.path,pkg.path,name))
                continue
            }
            owner=pkg
            pkg.used=true
            append(&g.queries,fmt.aprintf("    info.%s=%s.%s\n",name,pkg.alias,name))
        }
    }
    rules_check(g)
}

// The package a library of the project is built from: what the editor or the
// player asks it for when they load it.
@(private="file")
library_entry :: proc(world_package:string) -> string {
    return fmt.aprintf("// Generated by mirai. Do not edit.\npackage mirai_project\n\nimport \"mirai:core\"\nimport world \"generated:%s\"\n\n@(export,link_name=%q)\nproject_info :: proc() -> core.World_Info {{return world.info()}}\n",world_package,PROJECT_INFO_SYMBOL)
}

// The actions the game world of a project declares, each name with its
// number: for a tool that writes actions in data without a world of the
// project, to look a member up by its name and to give the schema it writes
// with the names that data keeps (serial.Named, by_name).
world_actions :: proc(p:^project.Project,allocator:=context.allocator) -> (actions:[]serial.Choice,errors:[]string) {
    context.allocator=allocator
    g:=generator_read(p)
    names_settle(&g)
    found:=make([dynamic]serial.Choice)
    for value in g.named_values {
        if value.action!=nil {append(&found,serial.Choice{value.name,i64(value.number)})}
    }
    return found[:],g.errors[:]
}

// The procedure a library of a project exports: it returns the core.World_Info of its world.
PROJECT_INFO_SYMBOL :: "mirai_project_info"

rollback_report :: proc(out:^Generated) {
    for warning in out.rollback {fmt.eprintfln("warning: %s",warning)}
}

// Writes the generated packages under <project>/.mirai/gen when they changed.
// out has what was generated, in the temp allocator.
world_write_files :: proc(p:^project.Project,shipped:=false,parsed:^Parsed=nil) -> (out:Generated,ok:bool) {
    if out.errors=kinds_write(p);len(out.errors)>0 {return}
    if out.errors=records_write(p);len(out.errors)>0 {return}
    out=world_generate(p,context.temp_allocator,shipped,parsed,schema=true)
    if len(out.errors)>0 {return}
    gen:=generated_root(p.root,context.temp_allocator)
    files:=[?][2]string{
        {"editor_world/world.odin",out.editor_world},
        {"shipped_world/world.odin",out.shipped_world},
        {"editor/main.odin",out.editor_main},
        {"game/main.odin",out.game_main},
        {WORLD_SCHEMA_FILE,string(out.schema)},
    }
    for f in files {
        if f[0]=="shipped_world/world.odin" && !shipped {continue}
        file:=project.path(gen,f[0],allocator=context.temp_allocator)
        folder:=file[:strings.last_index_byte(file,'/')]
        if os.make_directory_all(folder)!=nil {return}
        if _,error:=write_changed(file,f[1]);error!=nil {return}
    }
    return out,true
}

@(private)
packages_find :: proc(g:^Generator,p:^project.Project) {
    add_tree :: proc(g:^Generator,folder,path:string,editor:bool,plugin:=-1) {
        entries,error:=base.folder_list(folder,context.temp_allocator)
        if error!=nil {return}
        append(&g.walked,folder)
        for entry in entries {
            if entry.kind==.File && !base.name_hidden(entry.name) && strings.has_suffix(entry.name,".odin") && !strings.has_suffix(entry.name,"_test.odin") {
                pkg:=new(Package)
                pkg.folder,pkg.path,pkg.editor,pkg.plugin=folder,path,editor,plugin
                append(&g.packages,pkg)
                break
            }
        }
        slice.sort_by(entries,proc(a,b:base.Folder_Entry) -> bool {return a.name<b.name})
        for entry in entries {
            if base.name_hidden(entry.name) || entry.name=="testdata" {continue}
            // A link is followed to what it names.
            inner:=project.path(folder,entry.name)
            if entry.kind==.File || entry.kind==.Other && !base.is_folder(inner) {continue}
            add_tree(g,inner,fmt.aprintf("%s/%s",path,entry.name),editor,plugin)
        }
    }
    e:=p.engine_root
    add_tree(g,project.path(e,"core"),"mirai:core",false)
    // The components of prefab instances are declared where a document holds them.
    add_tree(g,project.path(e,"asset"),"mirai:asset",false)
    add_tree(g,project.path(e,"engine"),"mirai:engine",false)
    names:=project.FOLDER_NAMES
    parts:=project.PART_NAMES
    for index in p.active {
        plugin:=&p.plugins[index]
        name:=base.text_get(plugin.manifest.name[:])
        add_tree(g,project.path(plugin.folder,parts[.Runtime]),plugin_import(p.root,plugin,name,parts[.Runtime]),false,index)
    }
    add_tree(g,project.path(p.root,names[.Game]),fmt.aprintf("project:%s",names[.Game]),false)
    add_tree(g,project.path(e,"editor"),"mirai:editor",true)
    for index in p.active {
        plugin:=&p.plugins[index]
        name:=base.text_get(plugin.manifest.name[:])
        add_tree(g,project.path(plugin.folder,parts[.Editor]),plugin_import(p.root,plugin,name,parts[.Editor]),true,index)
    }
    add_tree(g,project.path(p.root,names[.Editor]),fmt.aprintf("project:%s",names[.Editor]),true)
}

// How a part of a plugin is imported: plugins:<name>/<part> for one of the
// engine; project:<its folder in the project>/<part> for one of the project:
// plugins/<name>, or plugins/<plugin>/plugins/<name> for a companion.
plugin_import :: proc(root:string,plugin:^project.Plugin,name,part:string,allocator:=context.allocator) -> string {
    if plugin.origin==.Engine {return fmt.aprintf("plugins:%s/%s",name,part,allocator=allocator)}
    folder:=strings.trim_prefix(strings.trim_prefix(plugin.folder,root),"/")
    return fmt.aprintf("project:%s/%s",folder,part,allocator=allocator)
}

// A plugin imports only itself and what it depends on, and its tests also what
// they depend on: what it does not name in its plugin.mirai is not active with
// it. Each import of the files of a package of the plugin at index that
// reaches another goes to errors, with what to declare.
plugin_imports_check :: proc(plugins:[]project.Plugin,index:int,files:[]^ast.File,errors:^[dynamic]string) {
    for file in files {
        tests:=strings.has_suffix(file.fullpath,"_test.odin")
        for decl in file.imports {
            imported:=strings.trim(decl.fullpath,"\"`")
            other:=project.import_plugin(imported)
            if other=="" || project.plugin_reaches(plugins,index,other,tests) {continue}
            append(errors,fmt.aprintf("%s(%d:%d): imports %s, a plugin %s does not depend on; add %q to the %s of its plugin.mirai, or take the import out",file.fullpath,decl.pos.line,decl.pos.column,imported,base.text_get(plugins[index].manifest.name[:]),other,tests?"test_dependencies":"dependencies"))
        }
    }
}

// The packages one build has read and parsed, by folder, which its steps
// share instead of reading them again: the generator, the hashes and the
// declarations of the libraries and what those reach. Nothing changes a parsed
// file. Everything it holds is in its allocator, which outlives what it lends.
Parsed :: struct {
    allocator:runtime.Allocator,
    packages:map[Parsed_Key]Parsed_Package,
}

@(private)
Parsed_Key :: struct {folder:string,tests:bool}

@(private)
Parsed_Package :: struct {
    name:string,
    files:[]^ast.File,
    errors:[]string,
    ok:bool,
}

parsed_make :: proc(allocator:=context.allocator) -> Parsed {
    return {allocator=allocator,packages=make(map[Parsed_Key]Parsed_Package,allocator)}
}

// Reads and parses the sources of a package folder, its tests only when asked, and returns its
// name and its files in path order. Each problem goes to errors naming the file and the position, as the
// compiler does. Not parser.parse_package: it reads the package clause of a file that failed to
// parse, which a file without one leaves nil. With parsed, a folder it holds is not read again,
// and one it does not is kept there: the files are then in its allocator.
sources_read :: proc(folder:string,errors:^[dynamic]string,allocator:=context.allocator,tests:=false,parsed:^Parsed=nil) -> (name:string,files:[]^ast.File,ok:bool) {
    if parsed==nil {return sources_parse(folder,errors,allocator,tests)}
    key:=Parsed_Key{slashes(folder,context.temp_allocator),tests}
    held,found:=parsed.packages[key]
    if !found {
        own:=make([dynamic]string,parsed.allocator)
        held.name,held.files,held.ok=sources_parse(folder,&own,parsed.allocator,tests)
        held.errors=own[:]
        key.folder=strings.clone(key.folder,parsed.allocator)
        parsed.packages[key]=held
    }
    append(errors,..held.errors)
    return held.name,held.files,held.ok
}

@(private="file")
sources_parse :: proc(folder:string,errors:^[dynamic]string,allocator:=context.allocator,tests:=false) -> (name:string,files:[]^ast.File,ok:bool) {
    // The parser allocates the files and what they hold in the context.
    context.allocator=allocator
    collected,collected_ok:=parser.collect_package(folder)
    if !collected_ok {
        append(errors,fmt.aprintf("%s: the package could not be read",folder))
        return
    }
    sorted:=make([dynamic]^ast.File,0,len(collected.files))
    for path,file in collected.files {
        if (tests || !strings.has_suffix(path,"_test.odin")) && !strings.has_suffix(path,TEST_WORLDS_FILE) {append(&sorted,file)}
    }
    slice.sort_by(sorted[:],proc(a,b:^ast.File) -> bool {return a.fullpath<b.fullpath})
    p:=parser.default_parser()
    // The handler takes no data of its own: it finds the problem through the context it is called in.
    problem:string
    context.user_ptr=&problem
    p.err=proc(pos:tokenizer.Pos,format:string,args:..any) {
        problem:=(^string)(context.user_ptr)
        if problem^=="" {problem^=fmt.aprintf("%s(%d:%d): %s",pos.file,pos.line,pos.column,fmt.tprintf(format,..args))}
    }
    ok=true
    for file in sorted {
        problem=""
        if !parser.parse_file(&p,file) {
            append(errors,problem!="" ? problem : fmt.aprintf("%s: the file does not parse",file.fullpath))
            ok=false
            continue
        }
        if name=="" {name=file.pkg_name}
        else if file.pkg_name!=name {
            append(errors,fmt.aprintf("%s(%d:%d): package %s, while its folder is package %s",file.fullpath,file.pkg_decl.pos.line,file.pkg_decl.pos.column,file.pkg_name,name))
            ok=false
        }
    }
    return name,sorted[:],ok
}

@(private)
package_sources :: proc(g:^Generator,pkg:^Package,tests:bool) -> (ok:bool) {
    pkg.name,pkg.files=sources_read(pkg.folder,&g.errors,tests=tests,parsed=g.parsed) or_return
    pkg.names=make(map[string]Declaration)
    for file in pkg.files {
        for stmt in file.decls {
            if decl,is_value:=stmt.derived.(^ast.Value_Decl);is_value && len(decl.names)==1 && len(decl.values)==1 {
                pkg.names[ident_name(decl.names[0])]={file,decl}
            }
        }
    }
    return true
}

@(private="file")
package_read :: proc(g:^Generator,pkg:^Package) {
    if !package_sources(g,pkg,false) {return}
    for file in pkg.files {
        for stmt in file.decls {
            decl,is_value:=stmt.derived.(^ast.Value_Decl)
            if !is_value || len(decl.names)!=1 || len(decl.values)!=1 {continue}
            name:=ident_name(decl.names[0])
            field_tags_check(g,file,name,decl.values[0])
            options:=attributes_read(decl.attributes[:])
            _,is_names:=options["names"]
            _,is_bits:=options["name_bits"]
            if is_names || is_bits {
                named_type_read(g,file,pkg,decl,name,options)
                continue
            }
            if _,is_actions:=options["actions"];is_actions {
                action_enum_read(g,file,pkg,decl,name)
                continue
            }
            if !decl.is_mutable {named_value_read(g,file,pkg,decl,name,options)}
            _,is_component:=options["component"]
            _,is_storage:=options["storage"]
            _,is_message:=options["net_message"]
            _,is_bundle:=options["params"]
            if _,is_record:=options["record"];is_record {
                record_read(g,file,pkg,decl,name,options,is_component || is_storage || is_message || is_bundle)
                continue
            }
            if is_bundle {
                bundle_read(g,file,pkg,decl,name,is_component || is_storage || is_message)
                continue
            }
            if is_message {
                message_read(g,pkg,name,options,is_component || is_storage)
                continue
            }
            if !is_component && !is_storage {continue}
            t:=type_read(g,file,pkg,decl,name,options,pkg.editor)
            if t==nil {continue}
            if t.key in g.by_key {
                append(&g.errors,fmt.aprintf("%s: %s is declared twice",t.where_,name))
                continue
            }
            g.by_key[t.key]=t
            append(&g.types,t)
            pkg.used=true
        }
    }
}

World_Search_Cache :: struct {
    arena:virtual.Arena,
    ready:bool,
    fingerprint:u64,
    declarations:[dynamic]string,
    helpers:[dynamic]Search_Helper,
    inactive:[][]Declared_Component, // by project plugin index
}

@(private)
Search_Helper :: struct {line,docs:string}

world_search_destroy :: proc(cache:^World_Search_Cache) {
    if cache.helpers.allocator.procedure!=nil {virtual.arena_destroy(&cache.arena)}
    cache^={}
}

// The index includes the runtime components offered by inactive plugins too.
@(private)
search_refresh :: proc(cache:^World_Search_Cache,p:^project.Project) -> bool {
    context.allocator=context.temp_allocator
    all:=p^
    indices,err:=make([]int,len(p.plugins))
    if err!=nil {world_search_destroy(cache);return false}
    all.active=indices
    key:=base.name_hash(p.root,base.name_hash(p.engine_root))
    for &plugin,i in p.plugins {
        all.active[i]=i
        key=base.name_hash(plugin.folder,key)
    }
    for i in p.active {key=base.hash_mix(key,u64(i))}
    sources,ok:=workspace.schema_fingerprint(&all)
    key=base.hash_mix(key,sources)
    if ok && cache.ready && cache.fingerprint==key {return true}
    kept:=project.cache_path(p.root,"search.index")
    if ok && search_read(cache,kept,key,len(p.plugins)) {return true}
    if !search_open(cache,len(p.plugins)) {return false}
    allocator:=virtual.arena_allocator(&cache.arena)
    g:Generator
    packages_find(&g,p)
    arena:virtual.Arena
    if virtual.arena_init_growing(&arena)!=nil {world_search_destroy(cache);return false}
    defer virtual.arena_destroy(&arena)
    parts:=project.PART_NAMES
    for &plugin,i in p.plugins {
        if slice.contains(p.active,i) || .Runtime not_in plugin.manifest.parts {continue}
        virtual.arena_free_all(&arena)
        context.allocator=virtual.arena_allocator(&arena)
        context.temp_allocator=context.allocator
        cache.inactive[i]=components_declared(project.path(plugin.folder,parts[.Runtime]),allocator)
    }
    for pkg in g.packages {
        // A plugin exposes its runtime package. Subpackages include private
        // implementations such as the physics solver.
        if pkg.editor || pkg.plugin>=0 && os.base(pkg.folder)!=parts[.Runtime] {continue}
        virtual.arena_free_all(&arena)
        context.allocator=virtual.arena_allocator(&arena)
        context.temp_allocator=context.allocator
        errors:=make([dynamic]string)
        _,files,_:=sources_read(pkg.folder,&errors)
        for file in files {
            if file.syntax_error_count!=0 || file.pkg_name=="" {continue}
            private:=false
            for tag in file.tags {
                private||=strings.has_prefix(strings.trim_space(tag.text),"#+private")
            }
            if private {continue}
            for stmt in file.decls {
                d,ok:=stmt.derived.(^ast.Value_Decl)
                if !ok || d.is_mutable || len(d.names)!=1 || len(d.values)!=1 {continue}
                attrs:=attributes_read(d.attributes[:])
                if "private" in attrs || "step" in attrs {continue}
                name:=ident_name(d.names[0])
                if "component" in attrs || "storage" in attrs || "record" in attrs {
                    line:=fmt.tprintf("%s (%s)",name,file.pkg_name)
                    if desc:=attrs["description"];desc!="" {line=fmt.tprintf("%s: %s",line,desc)}
                    append(&cache.declarations,strings.clone(line,allocator))
                }
                lit,is_proc:=d.values[0].derived.(^ast.Proc_Lit)
                if !is_proc || lit.type==nil {continue}
                signature:=expr_text(file,&lit.type.node)
                line:=fmt.tprintf("%s.%s :: %s",file.pkg_name,name,signature)
                docs:=strings.builder_make(allocator)
                if d.docs!=nil {
                    for comment in d.docs.list {strings.write_string(&docs,comment.text)}
                }
                append(&cache.helpers,Search_Helper{
                    strings.join(strings.fields(line)," ",allocator),strings.to_string(docs),
                })
            }
        }
    }
    cache.fingerprint,cache.ready=key,ok
    if ok {search_write(cache,kept)}
    return true
}

// Of what search_refresh takes from the sources and how search_write lays it out: another number
// leaves the indexes kept by other builds of the engine unread.
@(private="file")
SEARCH_VERSION :: 1

// An empty index of a project with that many plugins.
@(private="file")
search_open :: proc(cache:^World_Search_Cache,plugins:int) -> bool {
    world_search_destroy(cache)
    if virtual.arena_init_growing(&cache.arena)!=nil {return false}
    allocator:=virtual.arena_allocator(&cache.arena)
    cache.declarations.allocator=allocator
    cache.helpers.allocator=allocator
    error:runtime.Allocator_Error
    cache.inactive,error=make([][]Declared_Component,plugins,allocator)
    if error!=nil {world_search_destroy(cache);return false}
    return true
}

// Keeps the index in the caches of the project, for the lookups of other processes: reading the
// sources takes over a second. Without room for it they read the sources again.
@(private="file")
search_write :: proc(cache:^World_Search_Cache,path:string) {
    context.allocator=context.temp_allocator
    w:serial.Writer
    serial.writer_init(&w,1<<20)
    serial.write_u32(&w,SEARCH_VERSION)
    serial.write_u64(&w,cache.fingerprint)
    serial.write_varint(&w,u64(len(cache.declarations)))
    for line in cache.declarations {serial.write_string(&w,line)}
    serial.write_varint(&w,u64(len(cache.helpers)))
    for h in cache.helpers {serial.write_string(&w,h.line);serial.write_string(&w,h.docs)}
    for components in cache.inactive {
        serial.write_varint(&w,u64(len(components)))
        for c in components {serial.write_string(&w,c.name);serial.write_string(&w,c.description)}
    }
    if w.overflow!=0 {return}
    folder:=path[:max(strings.last_index_byte(path,'/'),0)]
    if os.make_directory_all(folder)!=nil {return}
    _=serial.file_write_atomic(path,serial.writer_bytes(&w))
}

// The index kept at path, when it is of these sources; else the cache is left empty.
@(private="file")
search_read :: proc(cache:^World_Search_Cache,path:string,key:u64,plugins:int) -> bool {
    if !search_open(cache,plugins) {return false}
    allocator:=virtual.arena_allocator(&cache.arena)
    // The strings of the index are those of the file.
    data,error:=serial.file_read(path,allocator)
    r:=serial.reader_init(data)
    if error!=.None || serial.read_u32(&r)!=SEARCH_VERSION || serial.read_u64(&r)!=key {world_search_destroy(cache);return false}
    resize(&cache.declarations,serial.read_count(&r,1))
    for &line in cache.declarations {line=serial.read_string(&r)}
    resize(&cache.helpers,serial.read_count(&r,2))
    for &h in cache.helpers {h.line=serial.read_string(&r);h.docs=serial.read_string(&r)}
    for &components in cache.inactive {
        components=make([]Declared_Component,serial.read_count(&r,2),allocator)
        for &c in components {c.name=serial.read_string(&r);c.description=serial.read_string(&r)}
    }
    if r.failed || serial.reader_remaining(&r)!=0 {world_search_destroy(cache);return false}
    cache.fingerprint,cache.ready=key,true
    return true
}

// Results borrow the index until its next refresh. Prefer hits in the name
// or documentation to hits that need a parameter or return type.
world_search :: proc(cache:^World_Search_Cache,p:^project.Project,query:string,need_types:bool,
                     allocator:=context.temp_allocator) -> (types,helpers:[]string) {
    if !search_refresh(cache,p) {return}
    declarations:=make([dynamic]string,allocator)
    procs:=make([dynamic]string,allocator)
    signatures:=make([dynamic]string,allocator)
    words:=strings.fields(query,context.temp_allocator)
    if need_types {
        for line in cache.declarations {
            for word in words {
                if base.contains_fold(line,word) {append(&declarations,line);break}
            }
        }
    }
    helpers_loop: for h in cache.helpers {
        name,_,signature:=strings.partition(h.line," :: ")
        direct:=true
        for word in words {
            if base.contains_fold(name,word) || base.contains_fold(h.docs,word) {continue}
            if !base.contains_fold(signature,word) {continue helpers_loop}
            direct=false
        }
        group:=direct ? &procs : &signatures
        append(group,h.line)
    }
    append(&procs,..signatures[:])
    MAX_HELPERS :: 32
    if len(procs)>MAX_HELPERS {
        more:=len(procs)-MAX_HELPERS
        resize(&procs,MAX_HELPERS)
        append(&procs,fmt.aprintf("... %d more. Narrow the search by name.",more,allocator=allocator))
    }
    return declarations[:],procs[:]
}

// A component the sources of a package declare, as a scene would name it.
Declared_Component :: struct {name,description:string}

// The components a scene can hold that the sources of a package folder declare, in the order of its
// files, without building it: what a plugin outside the worlds of the project would add to them. None
// for a folder that is not there.
components_declared :: proc(folder:string,allocator:=context.allocator) -> []Declared_Component {
    out:=make([dynamic]Declared_Component,allocator)
    errors:=make([dynamic]string,context.temp_allocator)
    _,files,ok:=sources_read(folder,&errors,context.temp_allocator)
    if !ok {return out[:]}
    for file in files {
        for stmt in file.decls {
            decl,is_value:=stmt.derived.(^ast.Value_Decl)
            if !is_value || len(decl.names)!=1 || len(decl.values)!=1 {continue}
            options:=attributes_read(decl.attributes[:])
            _,editor_only:=options["editor"]
            if _,component:=options["component"];!component || "life" in options || editor_only {continue}
            append(&out,Declared_Component{strings.clone(ident_name(decl.names[0]),allocator),strings.clone(options["description"],allocator)})
        }
    }
    return out[:]
}

// What the attributes of a declaration @(component) or @(storage) say of its
// type, checked: nil, with the error said, for what no world holds. editor:
// the type is of the editor.
@(private="file")
type_read :: proc(g:^Generator,file:^ast.File,pkg:^Package,decl:^ast.Value_Decl,name:string,options:map[string]string,editor:bool) -> ^Type {
    _,is_component:=options["component"]
    _,is_storage:=options["storage"]
    t:=new(Type)
    t.name,t.pkg=name,pkg
    t.file,t.value=file,decl.values[0]
    t.where_=fmt.aprintf("%s(%d)",file.fullpath,decl.pos.line)
    t.key=fmt.aprintf("%s.%s",pkg.path,name)
    t.kind=is_component?.Component:.Storage
    if is_component && is_storage {
        append(&g.errors,fmt.aprintf("%s: %s must be either a component or a storage",t.where_,name))
        return nil
    }
    switch core.declared_read(&t.declared,options,editor) {
    case "replicated":
        append(&g.errors,fmt.aprintf("%s: %s has replicated=%q: write @(component,replicated) for every end that has the entity, replicated=\"owner\" for its owner, replicated=\"others\" for the rest or replicated=\"object\" for every end of an entity it replicates by itself",t.where_,name,options["replicated"]))
        return nil
    case "life":
        choices:="transient, keep, persist, host, world_host, setting or machine"
        if is_component {choices="runtime or save"}
        if editor {choices=is_component?"runtime":"no explicit lifetime"}
        append(&g.errors,fmt.aprintf("%s: %s has life=%q: omit life or choose one quoted value (%s)",t.where_,name,options["life"],choices))
        return nil
    }
    _,t.replay_driver=options["replay_driver"]
    if t.replay_driver {
        driver:=options["replay_driver"]
        if t.place!=.Shared || !(t.by_world && driver=="" || t.shared && !t.by_world && driver=="cache") {
            append(&g.errors,fmt.aprintf("%s: %s needs @(storage,life=\"world_host\",replay_driver) or a shared cache with @(storage,life=\"host\",shared,replay_driver=\"cache\")",t.where_,name))
            return nil
        }
    }
    if t.replication!=.None && !is_component {
        append(&g.errors,fmt.aprintf("%s: %s is a storage and says replicated: the network replicates components of entities; make it a @(component,replicated), or send it as a @(net_message)",t.where_,name))
        return nil
    }
    if _,scene:=options["scene"];scene {
        append(&g.errors,fmt.aprintf("%s: %s says scene: a setting of the scene is a component on an entity of the root scene, which saves, replicates and changes while the game runs; make it a @(component), with single if the world uses one at a time",t.where_,name))
        return nil
    }
    if t.single && !is_component {
        append(&g.errors,fmt.aprintf("%s: %s says single, which is of a component the world uses one of at a time: write @(component,single)",t.where_,name))
        return nil
    }
    if t.far && !is_component {
        append(&g.errors,fmt.aprintf("%s: %s says far, which is of a component whose entity draws a far form of its own and stays when its section unloads: write @(component,far)",t.where_,name))
        return nil
    }
    if _,old:=options["events"];old {
        append(&g.errors,fmt.aprintf("%s: %s says events, which is no option: what a library reports is a field core.Events(T) of a @(storage), which its owner pushes to and never clears; take events out and make its core.Queue(T) a core.Events(T)",t.where_,name))
        return nil
    }
    if record,is_struct:=decl.values[0].derived.(^ast.Struct_Type);is_struct && is_storage {
        t.queue_only=t.queue
        for field in record.fields.list {
            call,is_call:=field.type.derived.(^ast.Call_Expr)
            wrapper:=is_call?type_key(g,file,pkg,call.expr):""
            if wrapper!="mirai:core.Queue" {t.queue_only=false}
            switch wrapper {
            case "mirai:core.Events":
                for n in field.names {append(&t.logs,ident_name(n))}
            case "mirai:core.Queue":
                for n in field.names {append(&t.queues,ident_name(n))}
            }
        }
        t.queue_only&&=len(t.queues)>0
    }
    if t.queue && (t.kind!=.Storage || len(t.logs)>0) {
        append(&g.errors,fmt.aprintf("%s: %s says queue: a storage of requests is @(storage,queue), and it holds no core.Events, which are what a library reports",t.where_,name))
        return nil
    }
    if t.kind==.Component {field_comments(&t.fields,decl.values[0])}
    for lock in strings.fields(t.lock_names) {append(&t.locks,qualified(g,file,pkg,lock))}
    if t.persist && (t.queue || len(t.logs)>0) {
        append(&g.errors,fmt.aprintf("%s: %s says persist: player progress cannot be a queue or hold events",t.where_,name))
        return nil
    }
    if is_storage {storage_hooks_read(g,t)}
    return t
}

@(private="file")
storage_hooks_read :: proc(g:^Generator,t:^Type) {
    near :: proc(a,b:string) -> bool {
        if abs(len(a)-len(b))>1 {return false}
        for i in 0..<min(len(a),len(b)) {
            if a[i]==b[i] {continue}
            if len(a)>len(b) {return a[i+1:]==b[i:]}
            if len(a)<len(b) {return a[i:]==b[i+1:]}
            return a[i+1:]==b[i+1:] ||
                   i+1<len(a) && a[i]==b[i+1] && a[i+1]==b[i] && a[i+2:]==b[i+2:]
        }
        return len(a)!=len(b)
    }
    prefix:=fmt.tprintf("%s_",snake(t.name))
    names:[Storage_Hook]string
    for hook in Storage_Hook {names[hook]=fmt.tprintf("%s%v",prefix,hook)}
    for name,d in t.pkg.names {
        literal,ok:=d.decl.values[0].derived.(^ast.Proc_Lit)
        if !ok {continue}
        // A typo in the prefix is only identifiable when the receiver names this storage.
        if !strings.has_prefix(name,prefix) {
            params:=literal.type.params
            if params==nil || len(params.list)==0 || params.list[0].type==nil {continue}
            ptr,pointer:=params.list[0].type.derived.(^ast.Pointer_Type)
            if !pointer || ident_name(ptr.elem)!=t.name {continue}
        }
        for expected in names {
            if name==expected {break}
            if !near(name,expected) {continue}
            append(&g.errors,fmt.aprintf("%s(%d): %s looks like a misspelled hook of %s: use %s or rename the helper",d.file.fullpath,d.decl.pos.line,name,t.name,expected))
            break
        }
    }
    for name,hook in names {
        d,found:=t.pkg.names[name]
        if !found {continue}
        where_:=fmt.tprintf("%s(%d): %s",d.file.fullpath,d.decl.pos.line,name)
        copied:=t.place==.World && !t.transient
        switch {
        case hook!=.free && !copied:
            append(&g.errors,fmt.aprintf("%s needs a copied World storage. Only _free applies to %s",where_,t.name))
        case hook==.reset && (t.keep || t.setting!=.None):
            append(&g.errors,fmt.aprintf("%s cannot reset %s because it survives world_clear",where_,t.name))
        case hook==.save_prepare && (t.queue || t.setting!=.None):
            append(&g.errors,fmt.aprintf("%s needs a state storage without queue or setting",where_))
        case:
            if problem:=hook_problem(g,t,d,hook);problem!="" {
                append(&g.errors,fmt.aprintf("%s must be a public %s",where_,problem))
            } else {t.hooks[hook]=name}
        }
    }
}

// Normalize grouped parameters and imported World_Ref names before comparing signatures.
@(private="file")
hook_problem :: proc(g:^Generator,t:^Type,d:Declaration,hook:Storage_Hook) -> string {
    ptr:=fmt.tprintf("^%s",t.name)
    args:=[3]string{ptr,"",""}
    result:=""
    switch hook {
    case .copy,.copy_kept: args[1],result=ptr,"bool"
    case .swap: args[1]=ptr
    case .free,.reset:
    case .diff: args[1],args[2],result=ptr,"[]byte","string"
    case .save_prepare: args[1],result="core.World_Ref","bool"
    }
    n:=1
    for n<len(args) && args[n]!="" {n+=1}
    expected:=fmt.tprintf("proc(%s)%s",strings.join(args[:n],",",context.temp_allocator),result==""?"":fmt.tprintf(" -> %s",result))
    literal,ok:=d.decl.values[0].derived.(^ast.Proc_Lit)
    if !ok || d.decl.is_mutable || literal.body==nil || literal.type.params==nil ||
       "private" in attributes_read(d.decl.attributes[:]) {return expected}
    i:=0
    for field in literal.type.params.list {
        if field.type==nil || field.default_value!=nil {return expected}
        actual:=""
        #partial switch v in field.type.derived {
        case ^ast.Pointer_Type:
            if ident_name(v.elem)==t.name {actual=ptr}
        case ^ast.Array_Type:
            if elem:=ident_name(v.elem);v.len==nil && (elem=="byte" || elem=="u8") {actual="[]byte"}
        case ^ast.Ident,^ast.Selector_Expr:
            if type_key(g,d.file,t.pkg,field.type)=="mirai:core.World_Ref" {actual="core.World_Ref"}
        }
        for _ in 0..<max(1,len(field.names)) {
            if i>=n || actual!=args[i] {return expected}
            i+=1
        }
    }
    if i!=n {return expected}
    results:=literal.type.results
    if results==nil || len(results.list)==0 {return result==""?"":expected}
    if len(results.list)!=1 || len(results.list[0].names)>1 || ident_name(results.list[0].type)!=result || result=="" {return expected}
    return ""
}

@(private="file")
record_read :: proc(g:^Generator,file:^ast.File,pkg:^Package,decl:^ast.Value_Decl,name:string,options:map[string]string,also:bool) {
    path:=file.fullpath
    generated:=strings.has_suffix(path,RECORDS_FILE) && len(path)>len(RECORDS_FILE) && (path[len(path)-len(RECORDS_FILE)-1]=='/' || path[len(path)-len(RECORDS_FILE)-1]=='\\')
    _,is_struct:=decl.values[0].derived.(^ast.Struct_Type)
    if !generated || also || !is_struct {
        append(&g.errors,fmt.aprintf("%s(%d): %s is a @(record) in code, and a record type is declared by the columns of its .records now: the build generates its struct into %s. Make the table (records.create, or Create > Record in the content browser), give it the fields of %s as columns, and delete this struct",path,decl.pos.line,name,RECORDS_FILE,name))
        return
    }
    r:=new(Record_Type)
    r.name,r.pkg,r.where_=name,pkg,options["record"] or_else path
    r.key=fmt.aprintf("%s.%s",pkg.path,name)
    r.file,r.value=file,decl.values[0]
    for other in g.records {
        if other.name==name {
            append(&g.errors,fmt.aprintf("%s: %s is also a record type of %s: a .records names the type of its rows by its name alone, so rename the type of one of the tables",r.where_,name,other.where_))
            return
        }
    }
    g.record_by_key[r.key]=r
    append(&g.records,r)
    pkg.used=true
}

// A type a column of kind Type may hold: one the package of record types declares.
@(private="file")
Record_Code_Type :: struct {name,folder:string,pkg:^Package}

// The named types reachable through the field types of a record.
@(private="file")
record_codes :: proc(g:^Generator,editor:bool) -> []Record_Code_Type {
    out:=make([dynamic]Record_Code_Type,context.temp_allocator)
    packages:=make(map[string]^Package,context.temp_allocator)
    for pkg in g.packages {
        if editor || !pkg.editor {packages[pkg.path]=pkg}
    }
    seen:=make(map[string]bool,context.temp_allocator)
    visit :: proc(g:^Generator,packages:map[string]^Package,seen:^map[string]bool,
                  out:^[dynamic]Record_Code_Type,file:^ast.File,pkg:^Package,expr:^ast.Expr) {
        if expr==nil {return}
        key:=type_key(g,file,pkg,expr)
        if key!="" {
            if key in seen^ {return}
            seen^[key]=true
            dot:=strings.last_index_byte(key,'.')
            owner:=packages[key[:dot]]
            if owner==nil {return}
            name:=key[dot+1:]
            declared,decl,found:=decl_find(owner,name)
            if !found || decl.is_mutable || len(decl.values)!=1 {return}
            options:=attributes_read(decl.attributes[:])
            for option in ([]string{"private","component","storage","net_message","params","record","actions"}) {
                if option in options {return}
            }
            value:=decl.values[0]
            #partial switch v in value.derived {
            case ^ast.Struct_Type: if v.poly_params!=nil {return}
            case ^ast.Enum_Type,^ast.Bit_Set_Type,^ast.Distinct_Type,^ast.Array_Type:
            case: return
            }
            folder:=""
            if plugin:=project.import_plugin(owner.path);plugin!="" {
                folder=fmt.tprintf("plugins/%s",plugin)
            }
            owner.used=true
            append(out,Record_Code_Type{name,folder,owner})
            visit(g,packages,seen,out,declared,owner,value)
            return
        }
        #partial switch v in expr.derived {
        case ^ast.Struct_Type:
            if v.fields!=nil {
                for f in v.fields.list {visit(g,packages,seen,out,file,pkg,f.type)}
            }
        case ^ast.Array_Type: visit(g,packages,seen,out,file,pkg,v.elem)
        case ^ast.Distinct_Type: visit(g,packages,seen,out,file,pkg,v.type)
        case ^ast.Bit_Set_Type: visit(g,packages,seen,out,file,pkg,v.elem)
        }
    }
    for r in g.records {
        if editor || !r.pkg.editor {visit(g,packages,&seen,&out,r.file,r.pkg,r.value)}
    }
    return out[:]
}

@(private="file")
named_type_read :: proc(g:^Generator,file:^ast.File,pkg:^Package,decl:^ast.Value_Decl,name:string,options:map[string]string) {
    where_:=fmt.aprintf("%s(%d)",file.fullpath,decl.pos.line)
    _,is_names:=options["names"]
    _,is_bits:=options["name_bits"]
    // A mask may be an alias of a distinct integer of a package below the one that names its bits.
    _,distinct_type:=decl.values[0].derived.(^ast.Distinct_Type)
    #partial switch _ in decl.values[0].derived {
    case ^ast.Ident,^ast.Selector_Expr: distinct_type ||= is_bits
    }
    if !distinct_type || is_names && is_bits {
        append(&g.errors,fmt.aprintf("%s: %s says names or name_bits: @(names) marks a distinct integer whose constants have names (%s :: distinct u16), and @(name_bits=\"T\") a distinct integer whose bits are the values of T; it is one of them",where_,name,name))
        return
    }
    t:=new(Named_Type)
    t.key,t.name,t.pkg,t.where_=fmt.aprintf("%s.%s",pkg.path,name),name,pkg,where_
    t.prefix=options["names"] or_else ""
    _,t.actions=options["actions"]
    if d,is_distinct:=decl.values[0].derived.(^ast.Distinct_Type);is_distinct {t.bits=int_bits(d.type)}
    if of,bits:=options["name_bits"];bits {
        if of=="" {
            append(&g.errors,fmt.aprintf("%s: %s says name_bits without a type: write @(name_bits=\"T\") with the @(names) type whose values its bits are",where_,name))
            return
        }
        t.bits_of=qualified(g,file,pkg,of)
    }
    if t.key in g.named_types {
        append(&g.errors,fmt.aprintf("%s: %s is declared twice",where_,name))
        return
    }
    g.named_types[t.key]=t
    append(&g.named_type_list,t)
}

// A constant of a type it names, X :: T(...) or X : T : ..., for names_settle to keep if T has names.
@(private="file")
named_value_read :: proc(g:^Generator,file:^ast.File,pkg:^Package,decl:^ast.Value_Decl,name:string,options:map[string]string) {
    type:=decl.type
    if type==nil {
        call,is_call:=decl.values[0].derived.(^ast.Call_Expr)
        if !is_call || len(call.args)!=1 {return}
        type=call.expr
    }
    #partial switch _ in type.derived {
    case ^ast.Ident,^ast.Selector_Expr:
    case: return
    }
    explicit,has_name:=options["name"]
    requires:=options["name_requires"] or_else ""
    root:=slashes(strings.has_prefix(pkg.path,"project:")?g.root:g.engine_root,context.temp_allocator)
    path:=slashes(file.fullpath,context.temp_allocator)
    if strings.has_prefix(path,root) && len(path)>len(root) && path[len(root)]=='/' {path=path[len(root)+1:]}
    append(&g.named_values,Named_Value{
        type_key=qualified(g,file,pkg,expr_text(file,type)),ident=name,name=explicit,explicit=has_name,pkg=pkg,
        requires=requires!=""?qualified(g,file,pkg,requires):"",
        file=strings.clone(path),line=decl.pos.line,where_=fmt.aprintf("%s(%d)",file.fullpath,decl.pos.line),
    })
}

// An enum @(actions) :: enum u8 {Move,Jump}: its members in order, without values of their own.
@(private="file")
action_enum_read :: proc(g:^Generator,file:^ast.File,pkg:^Package,decl:^ast.Value_Decl,name:string) {
    where_:=fmt.aprintf("%s(%d)",file.fullpath,decl.pos.line)
    e,is_enum:=decl.values[0].derived.(^ast.Enum_Type)
    switch {
    case !is_enum:
        append(&g.errors,fmt.aprintf("%s: @(actions) on %s, which is not an enum: declare the actions of a library as @(actions) %s :: enum u8 {{Move,Jump}}",where_,name,name))
        return
    case pkg.editor:
        append(&g.errors,fmt.aprintf("%s: %s is @(actions) in an editor package: actions are of the game; declare them in a library or in game/",where_,name))
        return
    case e.base_type==nil || ident_name(e.base_type)!="u8":
        append(&g.errors,fmt.aprintf("%s: %s is @(actions) and its members are not u8: write %s :: enum u8 {{...}}",where_,name,name))
        return
    }
    a:=new(Action_Enum)
    a.key,a.name,a.pkg,a.file,a.where_=fmt.aprintf("%s.%s",pkg.path,name),name,pkg,file.fullpath,where_
    for field in e.fields {
        ident,plain:=field.derived.(^ast.Ident)
        if !plain {
            append(&g.errors,fmt.aprintf("%s: a member of %s has a value of its own: the generator gives the values of actions; write only the names of the members",where_,name))
            return
        }
        append(&a.members,Action_Member{ident.name,field.pos.line})
    }
    g.action_by_key[a.key]=a
    append(&g.action_enums,a)
}

// The bits of an integer type written as its name (u8, i32...); 0 for another.
@(private="file")
int_bits :: proc(expr:^ast.Expr) -> int {
    ident,is_ident:=expr.derived.(^ast.Ident)
    if !is_ident || len(ident.name)<2 || (ident.name[0]!='u' && ident.name[0]!='i') {return 0}
    bits,ok:=strconv.parse_int(ident.name[1:])
    return ok?bits:0
}

// The members of the @(actions) enums become values of the @(names,actions)
// type: each enum from the next free value on, in the order of the
// libraries (engine, active plugins, game), named in lower case.
@(private="file")
actions_settle :: proc(g:^Generator) {
    for t in g.named_type_list {
        if !t.actions {continue}
        if g.actions_type!=nil || t.bits_of!="" {
            append(&g.errors,fmt.aprintf("%s: %s says actions, and %s is already the type of the actions: one @(names,actions) distinct integer takes the members of every @(actions) enum",t.where_,t.name,g.actions_type!=nil?g.actions_type.name:t.name))
            continue
        }
        g.actions_type=t
    }
    if len(g.action_enums)==0 {return}
    t:=g.actions_type
    if t==nil {
        append(&g.errors,fmt.aprintf("%s: %s is @(actions), and no @(names,actions) type takes the values of actions: the engine declares it in engine/input",g.action_enums[0].where_,g.action_enums[0].name))
        return
    }
    limit:=t.bits>0 && t.bits<63?1<<uint(t.bits):max(int)
    for mask in g.named_type_list {
        if mask.bits_of==t.key && mask.bits>0 {limit=min(limit,mask.bits)}
    }
    total:=0
    for a in g.action_enums {
        a.base=total
        root:=slashes(strings.has_prefix(a.pkg.path,"project:")?g.root:g.engine_root,context.temp_allocator)
        path:=slashes(a.file,context.temp_allocator)
        if strings.has_prefix(path,root) && len(path)>len(root) && path[len(root)]=='/' {path=path[len(root)+1:]}
        for member,i in a.members {
            append(&g.named_values,Named_Value{
                type_key=t.key,ident=member.ident,pkg=a.pkg,file=strings.clone(path),line=member.line,
                action=a,number=total+i,where_=fmt.aprintf("%s(%d)",a.file,member.line),
            })
        }
        total+=len(a.members)
        a.pkg.used=true
    }
    t.pkg.used=true
    if total<=limit {return}
    counts:=strings.builder_make(context.temp_allocator)
    for a,i in g.action_enums {fmt.sbprintf(&counts,"%s%s.%s %d",i>0?", ":"",a.pkg.name,a.name,len(a.members))}
    append(&g.errors,fmt.aprintf("%s: the @(actions) enums declare %d actions (%s), and %s holds %d: remove the actions no longer used",g.action_enums[len(g.action_enums)-1].where_,total,strings.to_string(counts),t.name,limit))
}

// Keeps the constants whose types have names, with the name each takes:
// its @(name), or its identifier without the prefix of its type, in lower case.
@(private)
names_settle :: proc(g:^Generator) {
    actions_settle(g)
    for t in g.named_type_list {
        if t.bits_of=="" {continue}
        of,found:=g.named_types[t.bits_of]
        if !found || of.bits_of!="" {
            append(&g.errors,fmt.aprintf("%s: %s says name_bits=%q, which is not a type @(names); name the distinct integer whose values its bits are",t.where_,t.name,t.bits_of))
        }
        t.pkg.used=true
    }
    kept:=make([dynamic]Named_Value)
    for &value in g.named_values {
        t,found:=g.named_types[value.type_key]
        if !found || t.bits_of!="" {continue}
        value.type=t
        if t.actions && value.action==nil {
            append(&g.errors,fmt.aprintf("%s: %s is a constant of %s, whose values are the actions the @(actions) enums declare: make it a member of the @(actions) enum of its library (Action :: enum u8 {{...}}), which gives it its value",value.where_,value.ident,t.name))
            continue
        }
        if !value.explicit {
            ident:=value.ident
            if t.prefix!="" && strings.has_prefix(ident,t.prefix) {ident=ident[len(t.prefix):]}
            value.name=strings.to_lower(ident)
        }
        if value.name=="" {
            append(&g.errors,fmt.aprintf("%s: %s has an empty name; give it one with @(name=\"...\") or an identifier longer than the prefix %q of %s",value.where_,value.ident,t.prefix,t.name))
            continue
        }
        for other in kept {
            if other.type==t && other.name==value.name && value.action!=nil {
                append(&g.errors,fmt.aprintf("%s: %s.%s and %s.%s (%s) are both the action %q; rename one of the members",value.where_,value.action.name,value.ident,other.action.name,other.ident,other.where_,value.name))
            } else if other.type==t && other.name==value.name {
                append(&g.errors,fmt.aprintf("%s: %s and %s (%s) are both named %q in %s; give one another name with @(name=\"...\")",value.where_,value.ident,other.ident,other.where_,value.name,t.name))
            }
        }
        if value.requires!="" {
            needed,known:=g.by_key[value.requires]
            if !known || needed.kind!=.Component {
                append(&g.errors,fmt.aprintf("%s: %s says name_requires=%q, which is not a component; name the component an entity needs to take this value",value.where_,value.ident,value.requires))
                continue
            }
            value.requires_type=needed
            needed.pkg.used=true
        }
        t.pkg.used,value.pkg.used=true,true
        append(&kept,value)
    }
    // Together by type, in the order they are declared.
    slice.stable_sort_by(kept[:],proc(a,b:Named_Value) -> bool {return a.type.key<b.type.key})
    g.named_values=kept
    signal_ids_check(g)
}

@(private="file")
message_read :: proc(g:^Generator,pkg:^Package,name:string,options:map[string]string,also:bool) {
    if also {
        append(&g.errors,fmt.aprintf("%s: %s is a @(net_message) and a component or storage: a message is a structure of its own, sent once",pkg.folder,name))
        return
    }
    if pkg.editor {
        append(&g.errors,fmt.aprintf("%s: %s is a @(net_message) of the editor: messages are of the game, declared in a library or in game/",pkg.folder,name))
        return
    }
    m:=Message{name=name,pkg=pkg}
    switch options["from"] or_else "server" {
    case "<repeated>":
        append(&g.errors,fmt.aprintf("%s: %s repeats from: choose exactly one sender per @(net_message)",pkg.folder,name))
        return
    case "server":    m.from=.Server
    case "client":    m.from=.Client
    case "owner":     m.from=.Owner
    case:
        append(&g.errors,fmt.aprintf("%s: %s has from=%q: a message is sent from the \"server\" (the default), a \"client\" or the \"owner\" of the entity it is about",pkg.folder,name,options["from"]))
        return
    }
    _,m.reliable=options["reliable"]
    append(&g.messages,m)
    pkg.used=true
}

@(private="file")
bundle_read :: proc(g:^Generator,file:^ast.File,pkg:^Package,decl:^ast.Value_Decl,name:string,also:bool) {
    where_:=fmt.aprintf("%s(%d)",file.fullpath,decl.pos.line)
    record,is_struct:=decl.values[0].derived.(^ast.Struct_Type)
    switch {
    case also:
        append(&g.errors,fmt.aprintf("%s: %s is @(params) and a component, storage or message: a @(params) struct only groups parameters of steps; declare the data apart and put a field that receives it",where_,name))
        return
    case !is_struct || record.poly_params!=nil && (len(record.poly_params.list)!=1 || len(record.poly_params.list[0].names)!=1):
        append(&g.errors,fmt.aprintf("%s: @(params) on %s, which is not a struct without parameters or with one, $E:typeid, for an @(actions) enum: write @(params) %s :: struct {{...}} with a parameter of a step in each field",where_,name,name))
        return
    }
    b:=new(Bundle)
    b.generic=record.poly_params!=nil
    b.key=fmt.aprintf("%s.%s",pkg.path,name)
    b.name,b.pkg,b.file,b.record,b.where_=name,pkg,file,record,where_
    g.bundles[b.key]=b
    append(&g.bundle_list,b)
}

// The fields of every @(params), once the tables and storages are known.
@(private="file")
bundles_settle :: proc(g:^Generator) {
    for b in g.bundle_list {bundle_settle(g,b)}
}

@(private="file")
bundle_settle :: proc(g:^Generator,b:^Bundle) {
    if b.settled {return}
    if b.visiting {
        append(&g.errors,fmt.aprintf("%s: %s nests itself through @(params); remove the cycle",b.where_,b.name))
        b.valid=false
        return
    }
    b.visiting=true
    defer b.visiting,b.settled=false,true
    b.valid=true
    if b.record.fields==nil || len(b.record.fields.list)==0 {
        append(&g.errors,fmt.aprintf("%s: %s is @(params) and has no fields: give it a field for each parameter it groups, or take it out",b.where_,b.name))
        b.valid=false
        return
    }
    for field in b.record.fields.list {
        if b.generic && g.actions_type!=nil && type_key(g,b.file,b.pkg,field.type)==g.actions_type.key && len(field.names)==1 && b.base_field=="" {
            b.base_field=ident_name(field.names[0])
            continue
        }
        if inner:=bundle_of(g,b.file,b.pkg,field.type);inner!=nil {
            _,pointer:=field.type.derived.(^ast.Pointer_Type)
            call,applied:=field.type.derived.(^ast.Call_Expr)
            actions:^Action_Enum
            if inner.generic && applied && len(call.args)==1 {
                actions=g.action_by_key[type_key(g,b.file,b.pkg,call.args[0])]
            }
            if pointer || inner.pkg.editor && !b.pkg.editor || inner.generic!=(actions!=nil) ||
               applied && !inner.generic && inner.owned==nil {
                append(&g.errors,fmt.aprintf("%s: %s cannot receive %s as a nested @(params): receive it by value from a library in the same loop and supply its @(actions) enum if it is generic",b.where_,b.name,expr_text(b.file,field.type)))
                b.valid=false
                continue
            }
            bundle_settle(g,inner)
            if !inner.valid {
                b.valid=false
                continue
            }
            for n in field.names {
                for leaf in inner.fields {
                    bound:=leaf
                    path:=make([]Bundle_Field,1+len(leaf.path),context.temp_allocator)
                    path[0]={ident_name(n),inner,actions}
                    copy(path[1:],leaf.path)
                    bound.bundle,bound.path=b,path
                    append(&b.fields,bound)
                }
            }
            continue
        }
        param,ok:=param_read(g,b.file,b.pkg,field.type)
        for n in field.names {
            if !ok {
                if param.kind==.App_Part {
                    append(&g.errors,part_error(b.where_,fmt.tprintf("the field %s of %s",ident_name(n),b.name),expr_text(b.file,field.type),param))
                } else {
                    append(&g.errors,fmt.aprintf("%s: the field %s of %s is %s: no table, storage or service of the engine has that type. A @(params) struct holds parameters of steps: %s",b.where_,ident_name(n),b.name,expr_text(b.file,field.type),PARAM_FORMS))
                }
                b.valid=false
                continue
            }
            param.bundle,param.name=b,ident_name(n)
            append(&b.fields,param)
        }
    }
    if b.generic && b.base_field=="" {
        append(&g.errors,fmt.aprintf("%s: %s is a @(params) with a type parameter, which is received for an @(actions) enum: give it one field of the type of the actions (base:Action), which takes the base of that enum",b.where_,b.name))
        b.valid=false
    }
}

// The @(params) a parameter names, also through a pointer; nil for another type.
@(private="file")
bundle_of :: proc(g:^Generator,file:^ast.File,pkg:^Package,expr:^ast.Expr) -> ^Bundle {
    e:=expr
    if p,is_pointer:=e.derived.(^ast.Pointer_Type);is_pointer {e=p.elem}
    if call,is_call:=e.derived.(^ast.Call_Expr);is_call {
        e=call.expr
        // Expand Owned exactly like a two-field @(params), including when nested.
        if type_key(g,file,pkg,e)=="mirai:core.Owned" {
            if len(call.args)!=1 && len(call.args)!=2 {return nil}
            kind:=Param_Kind.Table_Write
            if len(call.args)==2 {
                access,ok:=call.args[1].derived.(^ast.Implicit_Selector_Expr)
                if !ok || access.field.name!="Read" {return nil}
                kind=.Table_Read
            }
            t:=g.by_key[type_key(g,file,pkg,call.args[0])]
            remote:=g.by_key["mirai:core.Remote"]
            if t==nil || t.kind!=.Component || remote==nil || remote.kind!=.Component {return nil}
            b:=new(Bundle)
            b^={name="Owned",pkg=remote.pkg,owned=t,settled=true,valid=true}
            append(&b.fields,Param{kind=kind,type=t,name="table",bundle=b},
                             Param{kind=.Table_Read,type=remote,name="remotes",bundle=b})
            return b
        }
    }
    return g.bundles[type_key(g,file,pkg,e)] or_else nil
}

// The key of a type named in a file: Name in its package, or alias.Name.
@(private="file")
qualified :: proc(g:^Generator,file:^ast.File,pkg:^Package,text:string) -> string {
    dot:=strings.index_byte(text,'.')
    if dot<0 {return fmt.aprintf("%s.%s",pkg.path,text)}
    path,found:=import_path(g,file,text[:dot])
    if !found {return text}
    return fmt.aprintf("%s.%s",path,text[dot+1:])
}

@(private="file")
import_path :: proc(g:^Generator,file:^ast.File,alias:string) -> (path:string,found:bool) {
    for imp in file.imports {
        full:=strings.trim(imp.relpath.text,"\"`")
        name:=imp.name.text
        if name=="" {
            cut:=max(strings.last_index_any(full,"/:"),-1)
            name=full[cut+1:]
        }
        if name!=alias {continue}
        return import_canonical(full,context.allocator),true
    }
    return "",false
}

@(private="file")
types_settle :: proc(g:^Generator) {
    used:=make(map[string]int)
    for t in g.types {used[snake(t.name)]+=1}
    lock_id:=0
    for t in g.types {
        field:=snake(t.name)
        if used[field]>1 || is_keyword(field) || field=="entities" {field=fmt.aprintf("%s_%s",t.pkg.name,field)}
        t.field=field
        if len(t.locks)>0 {
            lock_id+=1
            t.lock_id=lock_id
        }
        for lock in t.locks {
            target,found:=g.by_key[lock]
            if !found || target.kind!=.Component {
                append(&g.errors,fmt.aprintf("%s: %s locks %s, which is not a component",t.where_,t.name,lock))
            } else if !target.shared {
                append(&g.errors,fmt.aprintf("%s: %s locks %s, which is not @(component,shared): only a table with several writers has owners by entity",t.where_,t.name,target.name))
            } else if target.place!=t.place {
                append(&g.errors,fmt.aprintf("%s: %s locks %s, which is in another place of the world: a row owns rows of its own World, Shared or Editor",t.where_,t.name,target.name))
            }
        }
    }
    aliases:=make(map[string]int)
    for pkg in g.packages {
        alias:=fmt.aprintf("p_%s",pkg.name)
        if n:=aliases[pkg.name];n>0 {alias=fmt.aprintf("%s%d",alias,n)}
        aliases[pkg.name]+=1
        pkg.alias=alias
    }
}

// The @(draw) and @(ui) procedures each receive the context and the
// node, proc(ctx:^ui.Context,node:ui.Draw_Node), and is in the game binary.
@(private="file")
draws_read :: proc(g:^Generator,pkg:^Package) {
    for file in pkg.files {
        for stmt in file.decls {
            decl,is_value:=stmt.derived.(^ast.Value_Decl)
            if !is_value || len(decl.names)!=1 || len(decl.values)!=1 {continue}
            options:=attributes_read(decl.attributes[:])
            name,is_draw:=options["draw"]
            custom,build:=options["ui"]
            if !is_draw && !build {continue}
            attr:="draw"
            if build {attr,name="ui",custom}
            ident:=ident_name(decl.names[0])
            where_:=fmt.aprintf("%s(%d)",file.fullpath,decl.pos.line)
            literal,is_proc:=decl.values[0].derived.(^ast.Proc_Lit)
            FORM :: "proc(ctx:^ui.Context,node:ui.Draw_Node)"
            switch {
            case build && is_draw:
                append(&g.errors,fmt.aprintf("%s: %s must declare only one of @(draw) and @(ui)",where_,ident))
                continue
            case !is_proc:
                append(&g.errors,fmt.aprintf("%s: @(%s) on %s, which is not a procedure; it goes on a %s",where_,attr,ident,FORM))
                continue
            case name=="":
                append(&g.errors,fmt.aprintf("%s: %s has @(%s) without a name: write @(%s=\"name\")",where_,ident,attr,attr))
                continue
            case pkg.editor:
                append(&g.errors,fmt.aprintf("%s: %s is a @(%s) of an editor package: declare it in a library or in game/",where_,ident,attr))
                continue
            }
            types:=make([dynamic]^ast.Expr,context.temp_allocator)
            if literal.type.params!=nil {
                for field in literal.type.params.list {for _ in field.names {append(&types,field.type)}}
            }
            fits:=len(types)==2 && (literal.type.results==nil || len(literal.type.results.list)==0)
            if fits {
                pointer,is_pointer:=types[0].derived.(^ast.Pointer_Type)
                fits=is_pointer && type_key(g,file,pkg,pointer.elem)=="mirai:ui.Context" && type_key(g,file,pkg,types[1])=="mirai:ui.Draw_Node"
            }
            if !fits {
                append(&g.errors,fmt.aprintf("%s: %s is a @(%s) and is not a %s",where_,ident,attr,FORM))
                continue
            }
            taken:=false
            for other in g.draws {
                if other.name!=name {continue}
                append(&g.errors,fmt.aprintf("%s: %s draws %q, which %s already draws in %s; a name has one procedure",where_,ident,name,other.ident,other.where_))
                taken=true
            }
            if taken {continue}
            pkg.used=true
            append(&g.draws,Draw_Proc{build=build,name=name,ident=ident,pkg=pkg,where_=where_})
        }
    }
}

@(private="file")
steps_read :: proc(g:^Generator,pkg:^Package,selected:map[string]bool=nil) {
    phases:=PHASES
    loops:=LOOPS
    stages:=STAGES
    for file in pkg.files {
        for stmt in file.decls {
            decl,is_value:=stmt.derived.(^ast.Value_Decl)
            if !is_value || len(decl.names)!=1 || len(decl.values)!=1 {continue}
            options:=attributes_read(decl.attributes[:])
            phase_text,is_step:=options["step"]
            if !is_step {continue}
            name:=ident_name(decl.names[0])
            where_:=fmt.aprintf("%s(%d)",file.fullpath,decl.pos.line)
            if selected!=nil && fmt.tprintf("%s.%s",pkg.path,name) not_in selected {continue}
            literal,is_proc:=decl.values[0].derived.(^ast.Proc_Lit)
            if !is_proc {
                append(&g.errors,fmt.aprintf("%s: @(step) on %s, which is not a procedure",where_,name))
                continue
            }
            s:=new(Step)
            s.name,s.pkg,s.where_=name,pkg,where_
            s.file,s.line=slashes(file.fullpath,context.allocator),decl.pos.line
            s.source,s.literal=file,literal
            pkg.used=true
            s.rank=len(g.steps)
            for part in strings.fields(phase_text) {
                found:=false
                for phase,i in phases {
                    if phase==part {s.phases[i],found=true,true}
                }
                if !found {append(&g.errors,fmt.aprintf("%s: %s has the phase %q; the phases are input fixed frame late ui render release",where_,name,part))}
            }
            if s.phases[UI_PHASE] && !pkg.editor && strings.has_prefix(pkg.path,"project:") {
                append(&g.errors,fmt.aprintf("%s: %s is a step of the ui phase in a game: a game shows its interfaces as .ui documents on a UI_Screen or a World_Widget, which bind the components and storages it writes in a frame step; use Custom with @(ui=\"name\") for widgets or Draw with @(draw=\"name\") for painting",where_,name))
            }
            if loop_text,has_loops:=options["loops"];has_loops {
                for part in strings.fields(loop_text) {
                    found:=false
                    for loop,i in loops {
                        if loop==part {s.loops[i],found=true,true}
                    }
                    if !found {append(&g.errors,fmt.aprintf("%s: %s has the loop %q; the loops are game editor",where_,name,part))}
                }
            } else {
                s.loops[pkg.editor?1:0]=true
            }
            if pkg.editor && s.loops[0] {append(&g.errors,fmt.aprintf("%s: %s is in an editor package and asks for the game loop: the game has no editor code",where_,name))}
            s.stage=STAGE_DEFAULT
            if stage,has_stage:=options["stage"];has_stage {
                found:=false
                for known,i in stages {
                    if known==stage {s.stage,found=i,true}
                }
                if !found {append(&g.errors,fmt.aprintf("%s: %s has the stage %q; the stages are begin input intent apply simulate react end, and a step without one is in intent",where_,name,stage))}
            }
            if after,has_after:=options["after"];has_after {names_split(&s.after,after)}
            if before,has_before:=options["before"];has_before {names_split(&s.before,before)}
            _,s.server=options["server"]
            if _,s.prepare=options["prepare"];s.prepare && !(s.phases[FIXED_PHASE] && s.loops[0]) {
                append(&g.errors,fmt.aprintf("%s: %s has prepare, which runs a fixed step of the game with a dt of zero before the first tick: give it step=\"fixed\" and the game loop, or take prepare out",where_,name))
            }
            if order,has_order:=options["order"];has_order {
                append(&g.errors,fmt.aprintf("%s: %s has order=%s, and steps are not ordered by number: give it a stage (begin input intent apply simulate react end; intent when it names none) and order it inside the stage with after=\"step\" or before=\"step\"",where_,name,order))
            }
            if literal.type.params!=nil {params_read(g,file,pkg,where_,name,literal.type.params.list[:],&s.params)}
            if names,declared:=options["stale"];declared {stale_read(g,s,names)}
            if required:=options["requires"] or_else "";required!="" {
                for part in strings.fields(required) {
                    component:=g.by_key[qualified(g,file,pkg,part)]
                    if component==nil {
                        for param in s.params {
                            if param.type!=nil && param.type.kind==.Component &&
                               param.type.name==part {component=param.type;break}
                        }
                    }
                    has_table:=false
                    for param in s.params {
                        if component!=nil && component.kind==.Component && param.type==component {
                            has_table=true
                            break
                        }
                    }
                    if !has_table {
                        append(&g.errors,fmt.aprintf("%s: %s requires %s; receive its component table in the step",where_,name,part))
                    } else if !slice.contains(s.required[:],component) {
                        append(&s.required,component)
                    }
                }
            }
            if literal.type.results!=nil && len(literal.type.results.list)>0 {
                append(&g.errors,fmt.aprintf("%s: %s returns something; a step returns nothing",where_,name))
            }
            append(&g.steps,s)
        }
    }
}

// Binds the parameters of a procedure the generator calls, each as its
// type says, into params: the parameters a @(params) groups share their arg.
@(private="file")
params_read :: proc(g:^Generator,file:^ast.File,pkg:^Package,where_,name:string,list:[]^ast.Field,params:^[dynamic]Param) {
    defaulted:=strings.builder_make(context.temp_allocator)
    for field in list {
        if field.default_value==nil {continue}
        if field.type!=nil && expr_text(file,field.default_value)=="nil" {
            param,ok:=param_read(g,file,pkg,field.type)
            parts:=APP_PARTS
            if ok && param.kind==.App_Part && parts[param.part].key=="mirai:std/jobs.Job_System" {
                continue
            }
        }
        for n in field.names {fmt.sbprintf(&defaulted,"%s%s",strings.builder_len(defaulted)>0?", ":"",ident_name(n))}
    }
    if strings.builder_len(defaulted)>0 {
        append(&g.errors,fmt.aprintf("%s: %s gives a default to %s, and the generator binds every parameter: take the defaults out; code outside the loop runs the function with core.world_run, or passes every parameter",where_,name,strings.to_string(defaulted)))
    }
    arg:=0
    for field in list {
        // A default alone gives it no type to bind: the error above says to take it out.
        if field.type==nil {continue}
        if b:=bundle_of(g,file,pkg,field.type);b!=nil {
            if _,is_pointer:=field.type.derived.(^ast.Pointer_Type);is_pointer {
                append(&g.errors,fmt.aprintf("%s: %s receives %s, a @(params) struct, by pointer: receive it by value, %s; its fields already point at what they write",where_,name,expr_text(file,field.type),expr_text(file,field.type)[1:]))
                continue
            }
            if b.pkg.editor && !pkg.editor {
                append(&g.errors,fmt.aprintf("%s: %s receives %s, a @(params) of an editor package: the game has no editor code; declare it in a library",where_,name,b.name))
                continue
            }
            actions:^Action_Enum
            if call,is_call:=field.type.derived.(^ast.Call_Expr);b.generic {
                if is_call && len(call.args)==1 {actions=g.action_by_key[type_key(g,file,pkg,call.args[0])] or_else nil}
                if actions==nil {
                    append(&g.errors,fmt.aprintf("%s: %s receives %s: %s is received for the @(actions) enum whose actions it reads, %s(Action), and that is not one",where_,name,expr_text(file,field.type),b.name,b.name))
                    continue
                }
            } else if is_call && b.owned==nil {
                append(&g.errors,fmt.aprintf("%s: %s receives %s: %s has no type parameter; receive it as %s",where_,name,expr_text(file,field.type),b.name,b.name))
                continue
            }
            bundle_settle(g,b)
            b.pkg.used=true
            for name in field.names {
                for param in b.fields {
                    bound:=param
                    bound.arg,bound.actions=arg,actions
                    bound.root=ident_name(name)
                    for nested in bound.path {nested.bundle.pkg.used=true}
                    append(params,bound)
                }
                arg+=1
            }
            continue
        }
        param,ok:=param_read(g,file,pkg,field.type)
        param.optional_jobs=field.default_value!=nil
        for n in field.names {
            if !ok {
                if param.kind==.App_Part {
                    append(&g.errors,part_error(where_,fmt.tprintf("the parameter %s of %s",ident_name(n),name),expr_text(file,field.type),param))
                } else {
                    append(&g.errors,fmt.aprintf("%s: the parameter %s of %s is %s: no table, storage or service of the engine has that type. Mark the type with @(component) or @(storage), receive %s, or a struct marked @(params) whose fields are those",where_,ident_name(n),name,expr_text(file,field.type),PARAM_FORMS))
                }
                arg+=1
                continue
            }
            param.name,param.arg=ident_name(n),arg
            param.root=param.name
            append(params,param)
            arg+=1
        }
    }
}

@(private="file")
param_read :: proc(g:^Generator,file:^ast.File,pkg:^Package,expr:^ast.Expr) -> (param:Param,ok:bool) {
    pointer:=false
    e:=expr
    if p,is_pointer:=e.derived.(^ast.Pointer_Type);is_pointer {
        pointer=true
        e=p.elem
    }
    if call,is_call:=e.derived.(^ast.Call_Expr);is_call && len(call.args)==2 {
        // ^core.Table(T,.Read). Owned was expanded by bundle_of.
        access,is_access:=call.args[1].derived.(^ast.Implicit_Selector_Expr)
        inner,found:=g.by_key[type_key(g,file,pkg,call.args[0])]
        if !is_access || access.field.name!="Read" || type_key(g,file,pkg,call.expr)!="mirai:core.Table" || !found || inner.kind!=.Component {return}
        return {kind=.Table_Read,type=inner},pointer
    }
    if call,is_call:=e.derived.(^ast.Call_Expr);is_call && len(call.args)==1 {
        wrapper:=type_key(g,file,pkg,call.expr)
        inner_key:=type_key(g,file,pkg,call.args[0])
        if wrapper=="mirai:core.Records" {
            r,found:=g.record_by_key[inner_key]
            return {kind=.Records,record=r},found && !pointer
        }
        if wrapper=="mirai:core.Ref" && inner_key=="mirai:core.Entities" {return {kind=.Entities_Read,type=nil},!pointer}
        if wrapper=="mirai:core.Inbox" {
            storage:=g.by_key["mirai:core.Net_Messages"] or_else nil
            for m,index in g.messages {
                if fmt.tprintf("%s.%s",m.pkg.path,m.name)==inner_key {return {kind=.Inbox,type=storage,message=index},!pointer && storage!=nil}
            }
            return
        }
        inner,found:=g.by_key[inner_key]
        if !found {return}
        switch {
        case wrapper=="mirai:core.Table" && pointer && inner.kind==.Component: return {kind=.Table_Write,type=inner},true
        case wrapper=="mirai:core.Ref" && !pointer && inner.kind==.Storage: return {kind=.Storage_Ref,type=inner},true
        case wrapper=="mirai:core.Stamp" && !pointer && inner.kind==.Storage && inner.place==.World: return {kind=.Storage_Stamp,type=inner},true
        }
        return
    }
    key:=type_key(g,file,pkg,e)
    switch key {
    case "mirai:core.Commands": return {kind=.Commands,type=nil},!pointer
    case "mirai:core.World_Ref": return {kind=.World_Ref,type=nil},!pointer
    case "mirai:core.World_Read": return {kind=.World_Read},!pointer
    case "mirai:host.App": return {kind=.App,type=nil},pointer
    }
    for part,index in APP_PARTS {
        if part.key==key {return {kind=.App_Part,part=index},pointer==(part.form[0]=='^')}
    }
    t,found:=g.by_key[key]
    if !found || t.kind!=.Storage {return}
    return {kind=pointer?.Storage_Write:.Storage_Value,type=t},true
}

// A part of the application asked for in a form it is not handed out in.
@(private="file")
part_error :: proc(where_,what,written:string,param:Param) -> string {
    parts:=APP_PARTS
    form:=parts[param.part].form
    return fmt.aprintf("%s: %s is %s, and the application hands that part out as %s: receive %s",where_,what,written,form,form)
}

@(private)
type_key :: proc(g:^Generator,file:^ast.File,pkg:^Package,expr:^ast.Expr) -> string {
    #partial switch v in expr.derived {
    case ^ast.Ident:
        return fmt.aprintf("%s.%s",pkg.path,v.name)
    case ^ast.Selector_Expr:
        alias:=ident_name(v.expr)
        if path,found:=import_path(g,file,alias);found {return fmt.aprintf("%s.%s",path,v.field.name)}
    }
    return ""
}

@(private="file")
Queue_Use :: enum {Push,Drain}

@(private="file")
Queue_Proc :: struct {file:^ast.File,pkg:^Package,literal:^ast.Proc_Lit}

@(private="file")
queue_path :: proc(expr:^ast.Expr) -> string {
    if expr==nil {return ""}
    #partial switch v in expr.derived {
    case ^ast.Ident: return v.name
    case ^ast.Paren_Expr: return queue_path(v.expr)
    case ^ast.Deref_Expr: return queue_path(v.expr)
    case ^ast.Index_Expr: return queue_path(v.expr)
    case ^ast.Unary_Expr: if v.op.kind==.And {return queue_path(v.expr)}
    case ^ast.Selector_Expr:
        if root:=queue_path(v.expr);root!="" {return fmt.tprintf("%s.%s",root,v.field.name)}
    }
    return ""
}

// How the body of a step names a parameter: through the @(params) it is in.
@(private="file")
param_path :: proc(p:Param) -> string {
    path:=strings.builder_make(context.temp_allocator)
    strings.write_string(&path,p.root)
    for nested in p.path {fmt.sbprintf(&path,".%s",nested.name)}
    if p.bundle!=nil {fmt.sbprintf(&path,".%s",p.name)}
    return strings.to_string(path)
}

// The parameter of a procedure an argument binds: by its name, or by its
// position i; "" when it binds none.
@(private="file")
param_of :: proc(fn:Queue_Proc,named:string,i:int) -> string {
    if fn.literal==nil || fn.literal.type.params==nil {return ""}
    at:=0
    for field in fn.literal.type.params.list {
        for n in field.names {
            name:=ident_name(n)
            if named!=""?named==name:at==i {return name}
            at+=1
        }
    }
    return ""
}

// Follows a named queue through calls that forward it or its containing storage.
@(private="file")
queue_uses :: proc(g:^Generator,procs:map[string]Queue_Proc,seen:^map[[2]string]bool,
                   fn:Queue_Proc,path:string) -> bit_set[Queue_Use] {
    if fn.literal==nil || fn.literal.body==nil {return {}}
    Walk :: struct {
        g:^Generator,
        procs:map[string]Queue_Proc,
        seen:^map[[2]string]bool,
        fn:Queue_Proc,
        path:string,
        uses:bit_set[Queue_Use],
    }
    visit :: proc(v:^ast.Visitor,node:^ast.Node) -> ^ast.Visitor {
        if node==nil {return nil}
        w:=cast(^Walk)v.data
        call,is_call:=node.derived.(^ast.Call_Expr)
        if !is_call {return v}
        key:=type_key(w.g,w.fn.file,w.fn.pkg,call.expr)
        next:=w.procs[key]
        for expr,i in call.args {
            arg:=expr
            named:=""
            if field,ok:=arg.derived.(^ast.Field_Value);ok {
                named=ident_name(field.field)
                arg=field.value
            }
            path:=queue_path(arg)
            if path=="" {continue}
            if path==w.path {
                switch key {
                case "mirai:core.take","mirai:core.take_due","mirai:core.queue_clear":
                    w.uses+={.Drain}
                    continue
                case "mirai:core.push","mirai:core.queue_push","mirai:core.later","mirai:core.offer",
                     "mirai:core.events_push":
                    w.uses+={.Push}
                    continue
                }
            }
            if path==fmt.tprintf("%s.items",w.path) {
                switch ident_name(call.expr) {
                case "clear","pop","ordered_remove","unordered_remove","remove_range":
                    w.uses+={.Drain}
                case "append","append_elem","append_elems": w.uses+={.Push}
                }
            }
            if path!=w.path && !strings.has_prefix(w.path,fmt.tprintf("%s.",path)) {continue}
            if name:=param_of(next,named,i);name!="" {
                inner:=fmt.tprintf("%s%s",name,w.path[len(path):])
                if visit_key:=([2]string{key,inner});visit_key not_in w.seen^ {
                    w.seen^[visit_key]=true
                    w.uses+=queue_uses(w.g,w.procs,w.seen,next,inner)
                }
            }
        }
        return v
    }
    walk:=Walk{g=g,procs=procs,seen=seen,fn=fn,path=path}
    visitor:=ast.Visitor{visit=visit,data=&walk}
    ast.walk(&visitor,fn.literal.body)
    return walk.uses
}

// The procedures of every package, by key, that a walk follows into.
@(private="file")
package_procs :: proc(g:^Generator) -> map[string]Queue_Proc {
    procs:=make(map[string]Queue_Proc,context.temp_allocator)
    for pkg in g.packages {
        for file in pkg.files {
            for stmt in file.decls {
                decl,ok:=stmt.derived.(^ast.Value_Decl)
                if !ok || len(decl.names)!=1 || len(decl.values)!=1 {continue}
                if literal,is_proc:=decl.values[0].derived.(^ast.Proc_Lit);is_proc {
                    key:=fmt.tprintf("%s.%s",pkg.path,ident_name(decl.names[0]))
                    procs[key]={file,pkg,literal}
                }
            }
        }
    }
    return procs
}

// Whether a procedure makes a core.World_Ref of the core.World_Read at path,
// itself or in a procedure it hands it to.
@(private="file")
world_read_writes :: proc(g:^Generator,procs:map[string]Queue_Proc,seen:^map[[2]string]bool,
                          fn:Queue_Proc,path:string) -> bool {
    if fn.literal==nil || fn.literal.body==nil {return false}
    Walk :: struct {g:^Generator,procs:map[string]Queue_Proc,seen:^map[[2]string]bool,fn:Queue_Proc,path:string,writes:bool}
    reaches :: proc(w:^Walk,expr:^ast.Expr) -> bool {
        at:=queue_path(expr)
        return at==w.path || strings.has_prefix(at,fmt.tprintf("%s.",w.path))
    }
    visit :: proc(v:^ast.Visitor,node:^ast.Node) -> ^ast.Visitor {
        if node==nil {return nil}
        w:=cast(^Walk)v.data
        #partial switch n in node.derived {
        case ^ast.Type_Cast:
            if type_key(w.g,w.fn.file,w.fn.pkg,n.type)=="mirai:core.World_Ref" && reaches(w,n.expr) {w.writes=true}
        case ^ast.Call_Expr:
            key:=type_key(w.g,w.fn.file,w.fn.pkg,n.expr)
            next:=w.procs[key]
            for expr,i in n.args {
                arg,named:=expr,""
                if field,ok:=arg.derived.(^ast.Field_Value);ok {named,arg=ident_name(field.field),field.value}
                if key=="mirai:core.World_Ref" || key=="mirai:core.world_ref" {
                    if reaches(w,arg) {w.writes=true}
                    continue
                }
                if queue_path(arg)!=w.path {continue}
                if name:=param_of(next,named,i);name!="" {
                    if visit_key:=([2]string{key,name});visit_key not_in w.seen^ {
                        w.seen^[visit_key]=true
                        w.writes||=world_read_writes(w.g,w.procs,w.seen,next,name)
                    }
                }
            }
        }
        return v
    }
    walk:=Walk{g=g,procs=procs,seen=seen,fn=fn,path=path}
    visitor:=ast.Visitor{visit=visit,data=&walk}
    ast.walk(&visitor,fn.literal.body)
    return walk.writes
}

// A step that declares core.World_Read only reads: one that makes a
// core.World_Ref of it to write would skip the check of its writes, its
// order and the settle after it.
@(private="file")
world_read_check :: proc(g:^Generator,procs:map[string]Queue_Proc) {
    seen:=make(map[[2]string]bool,context.temp_allocator)
    for s in g.steps {
        if s.literal==nil {continue}
        for p in s.params {
            if p.kind!=.World_Read {continue}
            path:=param_path(p)
            clear(&seen)
            if world_read_writes(g,procs,&seen,{s.source,s.pkg,s.literal},path) {
                append(&g.errors,fmt.aprintf("%s: %s receives %s as core.World_Read and makes a core.World_Ref of it to write; receive core.World_Ref so that its writes are checked, ordered and settled",s.where_,s.name,path))
            }
        }
    }
}

@(private="file")
queues_check :: proc(g:^Generator,procs:map[string]Queue_Proc) {
    Access :: struct {type:^Type,step:^Step,uses:bit_set[Queue_Use]}
    accesses:=make([dynamic]Access,context.temp_allocator)
    seen:=make(map[[2]string]bool,context.temp_allocator)
    for s in g.steps {
        if s.literal==nil {continue}
        for p in s.params {
            if p.kind!=.Storage_Write || !p.type.queue || len(p.type.queues)==0 {continue}
            path:=param_path(p)
            uses:bit_set[Queue_Use]
            for field in p.type.queues {
                clear(&seen)
                uses+=queue_uses(g,procs,&seen,{s.source,s.pkg,s.literal},fmt.tprintf("%s.%s",path,field))
            }
            if uses!={} {append(&accesses,Access{p.type,s,uses})}
        }
    }
    loops:=LOOPS
    for producer in accesses {
        if .Push not_in producer.uses {continue}
        project_queue:=strings.has_prefix(producer.type.pkg.path,"project:")
        for active,loop in producer.step.loops {
            if !active {continue}
            covered,paused:=false,false
            for consumer in accesses {
                covers_loop:=consumer.step.loops[loop] ||
                    loop==1 && !project_queue && consumer.step.loops[0]
                if consumer.type!=producer.type || !covers_loop || .Drain not_in consumer.uses ||
                   consumer.step.server && !producer.step.server {
                    continue
                }
                if producer.step.phases[RELEASE_PHASE] && !consumer.step.phases[RELEASE_PHASE] ||
                   !producer.step.phases[RELEASE_PHASE] &&
                       !step_outside_fixed(consumer.step) && !consumer.step.phases[FIXED_PHASE] {
                    continue
                }
                covered=true
                paused||=step_outside_fixed(consumer.step)
            }
            if !covered {
                append(&g.errors,fmt.aprintf("%s: %s pushes to %s in the %s loop without a draining step; receive the queue in a step in that loop and take its requests",producer.step.where_,producer.step.name,producer.type.name,loops[loop]))
            } else if !paused && project_queue && step_outside_fixed(producer.step) {
                append(&g.errors,fmt.aprintf("%s: %s can push to %s while paused but only fixed steps drain it; push in fixed or drain the queue in a phase that runs while paused",producer.step.where_,producer.step.name,producer.type.name))
            }
        }
    }
}

// A mutable argument can escape through the call. If the step forwards its
// clock as well, a guard in the called procedure can protect the write.
@(private="file")
fixed_host_check :: proc(g:^Generator,s:^Step,procs:map[string]Queue_Proc) {
    if !s.phases[FIXED_PHASE] || s.literal==nil || s.literal.body==nil {return}
    Local :: struct {name:string,paths:[dynamic]string,by_ref:bool}
    Walk :: struct {
        g:^Generator,
        procs:map[string]Queue_Proc,
        fn:Queue_Proc,
        time:string,
        hosts:[]string,
        locals:[dynamic]Local,
        seen:^map[^ast.Proc_Lit]bool,
        guarded:bool,
        line:int,
    }
    // A positive guard with a return excludes replay from the rest of
    // the block. A negative guard excludes it from that branch alone.
    guards :: proc(expr:^ast.Expr,time:string,negative:bool) -> bool {
        if expr==nil || time=="" {return false}
        #partial switch v in expr.derived {
        case ^ast.Paren_Expr: return guards(v.expr,time,negative)
        case ^ast.Unary_Expr: return v.op.text=="!" && guards(v.expr,time,!negative)
        case ^ast.Binary_Expr:
            return v.op.text==(negative?"&&":"||") && (guards(v.left,time,negative) || guards(v.right,time,negative))
        }
        return !negative && queue_path(expr)==time
    }
    argument :: proc(expr:^ast.Expr) -> (arg:^ast.Expr,name:string) {
        arg=expr
        if field,ok:=expr.derived.(^ast.Field_Value);ok {arg,name=field.value,ident_name(field.field)}
        for {
            paren,ok:=arg.derived.(^ast.Paren_Expr)
            if !ok {return}
            arg=paren.expr
        }
    }
    within :: proc(path,root:string) -> bool {
        return root!="" && strings.has_prefix(path,root) && (len(path)==len(root) || path[len(root)]=='.')
    }
    // The nearest declaration shadows outer aliases, even when it holds a copy.
    paths :: proc(w:^Walk,path:string) -> ([]string,bool) {
        #reverse for local in w.locals {
            if within(path,local.name) {return local.paths[:],local.by_ref}
        }
        return w.hosts,false
    }
    // Preserve the field suffix when a struct carries a mutable pointer.
    aliases :: proc(w:^Walk,out:^[dynamic]string,to:string,expr:^ast.Expr,by_ref:=false) {
        if expr==nil {return}
        arg,_:=argument(expr)
        addr,unary:=arg.derived.(^ast.Unary_Expr)
        address:=unary && addr.op.kind==.And
        if address {arg,_=argument(addr.expr)}
        if lit,ok:=arg.derived.(^ast.Comp_Lit);ok {
            for elem in lit.elems {
                if field,named:=elem.derived.(^ast.Field_Value);named {
                    aliases(w,out,fmt.tprintf("%s.%s",to,ident_name(field.field)),field.value)
                }
            }
            return
        }
        if part,ok:=arg.derived.(^ast.Slice_Expr);ok && by_ref {arg=part.expr}
        path:=queue_path(arg)
        if path=="" {return}
        _,value:=arg.derived.(^ast.Deref_Expr)
        hosts,element:=paths(w,path)
        for host in hosts {
            if (by_ref || address) && within(path,host) {
                append(out,to)
            } else if within(host,path) && (host!=path || !value && !element) {
                append(out,fmt.tprintf("%s%s",to,host[len(path):]))
            }
        }
    }
    bind :: proc(w:^Walk,name:string,expr:^ast.Expr,by_ref:=false) {
        if name=="" || name=="_" {return}
        local:=Local{name=name,by_ref=by_ref}
        aliases(w,&local.paths,name,expr,by_ref)
        append(&w.locals,local)
    }
    visit :: proc(v:^ast.Visitor,node:^ast.Node) -> ^ast.Visitor {
        if node==nil {return nil}
        w:=cast(^Walk)v.data
        if w.line!=0 {return nil}
        #partial switch n in node.derived {
        case ^ast.Block_Stmt:
            mark:=len(w.locals)
            defer base.truncate(&w.locals,mark)
            for stmt in n.stmts {
                ast.walk(v,stmt)
                cond,ok:=stmt.derived.(^ast.If_Stmt)
                if !ok || !guards(cond.cond,w.time,false) {continue}
                if body,block:=cond.body.derived.(^ast.Block_Stmt);block && len(body.stmts)>0 {
                    if _,exits:=body.stmts[len(body.stmts)-1].derived.(^ast.Return_Stmt);exits {break}
                }
            }
            return nil
        case ^ast.If_Stmt:
            mark:=len(w.locals)
            defer base.truncate(&w.locals,mark)
            if n.init!=nil {ast.walk(v,n.init)}
            ast.walk(v,n.cond)
            live,replay:=guards(n.cond,w.time,true),guards(n.cond,w.time,false)
            w.guarded||=live || replay
            if !live {ast.walk(v,n.body)}
            if n.else_stmt!=nil && !replay {ast.walk(v,n.else_stmt)}
            return nil
        case ^ast.Value_Decl:
            for expr in n.values {ast.walk(v,expr)}
            for name,i in n.names {
                bind(w,ident_name(name),i<len(n.values)?n.values[i]:nil)
            }
            return nil
        case ^ast.Range_Stmt:
            mark:=len(w.locals)
            defer base.truncate(&w.locals,mark)
            if n.init!=nil {ast.walk(v,n.init)}
            ast.walk(v,n.expr)
            for val in n.vals {
                if val==nil {continue}
                if ref,ok:=val.derived.(^ast.Unary_Expr);ok && ref.op.kind==.And {
                    bind(w,ident_name(ref.expr),n.expr,true)
                } else {bind(w,ident_name(val),nil)}
            }
            ast.walk(v,n.body)
            return nil
        case ^ast.Binary_Expr:
            if n.op.text=="&&" && guards(n.left,w.time,true) || n.op.text=="||" && guards(n.left,w.time,false) {
                ast.walk(v,n.left)
                return nil
            }
        case ^ast.Assign_Stmt:
            for expr in n.rhs {ast.walk(v,expr)}
            for lhs,i in n.lhs {
                ast.walk(v,lhs)
                path:=queue_path(lhs)
                hosts,element:=paths(w,path)
                if name:=ident_name(lhs);name!="" && !element && n.op.text=="=" && i<len(n.rhs) {
                    bind(w,name,n.rhs[i])
                    continue
                }
                for host in hosts {
                    if within(path,host) {w.line=n.pos.line;return nil}
                }
            }
            return nil
        case ^ast.Call_Expr:
            for expr,i in n.args {
                arg,named:=argument(expr)
                suffixes:[dynamic]string
                aliases(w,&suffixes,"",arg)
                if len(suffixes)==0 {continue}
                key:=type_key(w.g,w.fn.file,w.fn.pkg,n.expr)
                if key=="mirai:core.ref" {continue}
                next:=w.procs[key]
                // Skip only a back edge. Calls elsewhere can bind a different host or clock.
                if next.literal in w.seen^ {continue}
                if next.literal!=nil && next.literal.body!=nil && w.time!="" {
                    name:=param_of(next,named,i)
                    clock_path:=""
                    for other,j in n.args {
                        clock,label:=argument(other)
                        path:=queue_path(clock)
                        if path!="" && strings.has_prefix(w.time,fmt.tprintf("%s.",path)) {
                            clock_path=fmt.tprintf("%s%s",param_of(next,label,j),w.time[len(path):])
                        }
                    }
                    if clock_path!="" && name!="" {
                        w.seen^[next.literal]=true
                        defer delete_key(w.seen,next.literal)
                        for &suffix in suffixes {suffix=fmt.tprintf("%s%s",name,suffix)}
                        inner:=Walk{g=w.g,procs=w.procs,fn=next,time=clock_path,
                            hosts=suffixes[:],seen=w.seen}
                        child:=ast.Visitor{visit=visit,data=&inner}
                        ast.walk(&child,next.literal.body)
                        if inner.guarded && inner.line==0 {w.guarded=true;continue}
                    }
                }
                w.line=n.pos.line
                return nil
            }
        }
        return v
    }
    clock:=""
    for p in s.params {
        if p.type!=nil && p.type.key=="mirai:core.Time" {
            clock=fmt.tprintf("%s%s.resimulating",param_path(p),p.kind==.Storage_Ref?".ptr":"")
        }
    }
    for p in s.params {
        if p.kind!=.Storage_Write || p.type.place!=.Shared || p.type.replay_driver {continue}
        seen:=make(map[^ast.Proc_Lit]bool,context.temp_allocator)
        seen[s.literal]=true
        data:=Walk{g=g,fn={s.source,s.pkg,s.literal},procs=procs,time=clock,hosts={param_path(p)},seen=&seen}
        visitor:=ast.Visitor{visit=visit,data=&data}
        ast.walk(&visitor,s.literal.body)
        if data.line!=0 {
            append(&g.rollback,fmt.aprintf("%s(%d): fixed step %s can write host storage %s without a replay guard: check if !time.resimulating",s.file,data.line,s.name,p.type.name))
        }
    }
}

// A cache kept in World storage is copied into every tick of a rollback and
// compared with that of the first run. What only looks at tables belongs in
// life="transient": the stamps of the tables tell it of a rollback. A step
// that also writes what goes back keeps its cursor there, to go back with it.
@(private="file")
caches_check :: proc(g:^Generator) {
    for t in g.types {
        if t.kind!=.Storage || t.place!=.World || t.transient || t.keep || t.persist || t.queue || t.setting!=.None || t.hooks[.copy]!="" || t.hooks[.diff]!="" {continue}
        record,ok:=t.value.derived.(^ast.Struct_Type)
        if !ok || record.fields==nil {continue}
        cursors,state:=0,0
        stamp,derived,list:string
        for f in record.fields.list {
            tag,_:=serial.field_tag(strings.trim(f.tag.text,"`"))
            type,lists:=f.type,false
            for {
                array:=type.derived.(^ast.Array_Type) or_break
                lists||=array.len==nil
                type=array.elem
            }
            #partial switch v in type.derived {
            case ^ast.Dynamic_Array_Type: lists=true
            case ^ast.Call_Expr:
                key:=type_key(g,t.file,t.pkg,v.expr)
                lists||=key=="mirai:core.Pool" || key=="mirai:core.Entity_Map"
            }
            name:=len(f.names)>0?ident_name(f.names[0]):""
            key:=type_key(g,t.file,t.pkg,type)
            switch {
            case key=="mirai:core.Seen" || key=="mirai:core.Shape": cursors+=1
            case .Transient in tag.flags:
                if lists {derived=name}
                switch ident_name(f.type) {case "int","u32","u64","i32","i64": stamp=name}
            case: state+=1;if lists {list=name}
            }
        }
        // What a storage that resets itself counts is for its readers, not what its lists are made from.
        if stamp!="" && derived=="" && list!="" && t.hooks[.reset]=="" {
            append(&g.errors,fmt.aprintf("%s: %s says %s is transient and %s is not: a tick run again rebuilds what follows from %s and differs from the first run; say mirai:\"transient\" in each field made from it",t.where_,t.name,stamp,list,stamp))
        }
        if cursors==0 && (stamp=="" || state>0) {continue}
        fixed,rewinds:=false,false
        for s in g.steps {
            uses,written,others:=false,false,false
            for p in s.params {
                if p.type==t {
                    uses=true
                    written||=writes(p)
                } else {others||=p.kind==.Commands || p.kind==.World_Ref || p.type!=nil && p.type.place==.World && !p.type.transient && (p.kind==.Table_Write || p.kind==.Storage_Write)}
            }
            fixed||=uses && s.phases[FIXED_PHASE]
            rewinds||=written && others
        }
        if !rewinds && (state==0 || !fixed) {
            append(&g.errors,fmt.aprintf("%s: %s is a cache %s, and every tick of a rollback copies it: declare it @(storage,life=\"transient\")",t.where_,t.name,state==0?"that holds only what it last saw":"no fixed step uses"))
        }
    }
}

@(private="file")
rules_check :: proc(g:^Generator,subset:=false) {
    procs:=package_procs(g)
    if !subset {caches_check(g)}
    queues_check(g,procs)
    world_read_check(g,procs)
    seen:=make(map[Plain_Visit]bool,context.temp_allocator)
    for t in g.types {
        clear(&seen)
        if t.by_world && "mirai:core.World_Id" not_in g.by_key {
            append(&g.errors,fmt.aprintf("%s: %s uses life=\"world_host\", and the world has no core.World_Id to know whose value a function gets",t.where_,t.name))
        }
        if t.kind==.Component {
            if field,what,fix:=plain_problem(g,t.file,t.pkg,t.value,t.name,&seen,.Component);what!="" {
                append(&g.errors,fmt.aprintf("%s: %s is %s in a component: %s",t.where_,field,what,fix))
            }
        }
        if t.kind==.Storage && t.place==.World && !t.persist {
            mode:=Plain_Mode.Managed if t.hooks[.copy]!="" && t.hooks[.free]!="" else Plain_Mode.Storage
            if field,what,fix:=plain_problem(g,t.file,t.pkg,t.value,t.name,&seen,mode);what!="" {
                append(&g.errors,fmt.aprintf("%s: %s is %s in World storage: %s",t.where_,field,what,fix))
            }
        }
        if !t.persist {continue}
        if field,what,fix:=plain_problem(g,t.file,t.pkg,t.value,"",&seen);what!="" {
            at:=field==""?t.name:fmt.aprintf("%s.%s",t.name,field)
            append(&g.errors,fmt.aprintf("%s: %s says persist and %s is %s, which the profile of the player does not keep: the profile holds plain data; %s",t.where_,t.name,at,what,fix))
        }
    }
    for r in g.records {
        clear(&seen)
        if field,what,fix:=plain_problem(g,r.file,r.pkg,r.value,"",&seen);what!="" {
            at:=field==""?r.name:fmt.aprintf("%s.%s",r.name,field)
            append(&g.errors,fmt.aprintf("%s: %s says record and %s is %s, which a table of game data does not keep: a row is plain data the game reads in every run; %s",r.where_,r.name,at,what,fix))
        }
    }
    names:=make(map[string]^Step)
    for s in g.steps {
        if other,taken:=names[s.name];taken {
            append(&g.errors,fmt.aprintf("%s: a step %s already exists in %s; names of steps are unique",s.where_,s.name,other.where_))
        }
        names[s.name]=s
    }
    stages:=STAGES
    network,has_network:=g.by_key["mirai:core.Network"]
    tick_input:=g.by_key["mirai:core.Input"]
    seats_state:=g.by_key["mirai:engine/input.Seats"]
    for s in g.steps {
        fixed_host_check(g,s,procs)
        if s.server && (!has_network || network.kind!=.Storage) {
            append(&g.errors,fmt.aprintf("%s: %s is server, and the world has no core.Network to know whether this end decides the rules",s.where_,s.name))
        }
        for list,i in ([2][]string{s.after[:],s.before[:]}) {
            word:=i==0?"after":"before"
            for name in list {
                other,found:=names[name]
                if !found {
                    if subset {continue}
                    append(&g.errors,fmt.aprintf("%s: %s runs %s %s, and no step has that name in this project; name a step of the engine or of a plugin this one depends on, or take it out of %s",s.where_,s.name,word,name,word))
                    continue
                }
                if !together(s,other) {continue}
                if i==0 && other.stage>s.stage || i==1 && other.stage<s.stage {
                    append(&g.errors,fmt.aprintf("%s: %s is in the stage %s and runs %s %s, which is in the stage %s: give %s a stage that runs %s %s, or take %s out of %s",s.where_,s.name,stages[s.stage],word,name,stages[other.stage],s.name,i==0?"at or after":"at or before",stages[other.stage],name,word))
                }
            }
        }
        for param in s.params {
            if param.type==nil {continue}
            if param.type.place==.Editor && s.loops[0] {
                append(&g.errors,fmt.aprintf("%s: %s runs in the game and receives %s, which is of the editor",s.where_,s.name,param.type.name))
            }
            if s.phases[1] && param.type.place==.Editor {
                append(&g.errors,fmt.aprintf("%s: %s runs in fixed, which a rollback runs again, and receives %s of the editor",s.where_,s.name,param.type.name))
            }
            if param.type.by_world && param.kind==.Storage_Value {
                append(&g.errors,fmt.aprintf("%s: %s receives %s, which has a value for each World, by value: receive ^%s or core.Ref(%s)",s.where_,s.name,param.type.name,param.type.name,param.type.name))
            }
            // The editor loop refills core.Input every frame; only the game loop leaves it, and the actions made of it, at the last tick.
            if s.loops[0] && step_outside_fixed(s) && (param.kind==.Storage_Value || param.kind==.Storage_Ref) {
                bundle:=param.bundle
                if len(param.path)>0 {bundle=param.path[len(param.path)-1].bundle}
                if param.type==tick_input {
                    append(&g.errors,fmt.aprintf("%s: %s runs outside fixed and receives core.Input as %s, which there holds the values of the last tick: a frame without a tick repeats its edges and misses what is new; receive core.Frame_Input, or read it in a fixed step",s.where_,s.name,param.name))
                } else if param.type==seats_state && bundle!=nil && bundle.key=="mirai:engine/input.Input_Of" {
                    append(&g.errors,fmt.aprintf("%s: %s runs outside fixed and receives the actions of the tick as %s: a frame without a tick repeats its edges and misses what is new; receive input.Frame_Input_Of(E), or read them in a fixed step",s.where_,s.name,param_text(param)))
                }
            }
        }
        // What a step writes reaches it once: in a @(params) and by itself, or
        // in two, it would be written through one and read stale through the other.
        for a,i in s.params {
            for b in s.params[i+1:] {
                if a.bundle==nil && b.bundle==nil || !same_datum(a,b) || !writes(a) && !writes(b) &&
                   !(a.kind==.Storage_Write && b.kind==.Storage_Write &&
                     (len(a.path)>0 || len(b.path)>0)) {continue}
                what:=a.type.name
                fix:="receive the two @(params) in different steps, or declare one without that field"
                if a.bundle==b.bundle && a.arg==b.arg {fix=fmt.tprintf("take %s or %s out of %s",a.name,b.name,a.bundle.name)}
                else if a.bundle==b.bundle {fix=fmt.tprintf("receive %s once",a.bundle.name)}
                else if a.bundle==nil {fix=fmt.tprintf("take its parameter %s out and use %s.%s",a.name,b.bundle.name,b.name)}
                else if b.bundle==nil {fix=fmt.tprintf("take its parameter %s out and use %s.%s",b.name,a.bundle.name,a.name)}
                append(&g.errors,fmt.aprintf("%s: %s receives %s as %s and as %s, and writes it: a step receives what it writes once; %s",s.where_,s.name,what,param_text(a),param_text(b),fix))
            }
        }
        if s.phases[RELEASE_PHASE] && !s.loops[0] {
            append(&g.errors,fmt.aprintf("%s: %s runs in release, which the application runs from the game loop when it frees a World: release what a library keeps by World in a library, with the game loop",s.where_,s.name))
        }
    }
    // A table or a storage is the state of one library, whose functions write
    // it in the order of the loop: the functions of another push to a queue
    // of it, or it says it is shared.
    loops:=LOOPS
    for loop in 0..<2 {
        owners:=make(map[^Type]^Step,context.temp_allocator)
        for s in g.steps {
            if !s.loops[loop] {continue}
            for param in s.params {
                if !writes(param) || param.type.shared {continue}
                if other,taken:=owners[param.type];taken && other.pkg!=s.pkg {
                    append(&g.errors,fmt.aprintf("%s: %s of %s and %s of %s write %s in the %s loop; a table or a storage has one writing library: %s sends a request through a @(storage,queue) of %s, which a function of %s takes and applies, or %s says shared when several libraries write it in the order of the loop",s.where_,other.name,other.pkg.name,s.name,s.pkg.name,param.type.name,loops[loop],s.name,param.type.pkg.name,param.type.pkg.name,param.type.name))
                }
                owners[param.type]=s
            }
        }
    }
    // A dedicated server runs neither ui nor render: what only those phases
    // do is for whoever watches, and the game has to decide the same without it.
    shown_writer:=make(map[^Type]^Step,context.temp_allocator)
    run_written:=make(map[^Type]bool,context.temp_allocator)
    for s in g.steps {
        if !s.loops[0] {continue}
        shown:=step_shown(s)
        if shown && s.server {
            append(&g.errors,fmt.aprintf("%s: %s is server and runs only in ui or render, which a dedicated server does not run: decide the rules in input, fixed, frame or late",s.where_,s.name))
        }
        for param in s.params {
            if shown {
                #partial switch param.kind {
                case .Table_Write:
                    if param.type.replication!=.None {
                        append(&g.errors,fmt.aprintf("%s: %s runs only in ui or render and writes %s, which is replicated: a dedicated server runs neither and would send what the scene says; write it in input, fixed, frame or late",s.where_,s.name,param.type.name))
                    }
                case .Commands:
                    append(&g.errors,fmt.aprintf("%s: %s runs only in ui or render and receives core.Commands, which creates and destroys entities, as a dedicated server would not: create them in input, fixed, frame or late; to ask only whether an entity is alive or off, receive core.Ref(core.Entities), which also leaves the tables unsettled after it",s.where_,s.name))
                }
            }
            if param.type==nil || !writes(param) {continue}
            if shown {shown_writer[param.type]=s} else {run_written[param.type]=true}
        }
    }
    for s in g.steps {
        if !s.loops[0] || step_shown(s) {continue}
        for param in s.params {
            if param.type==nil || param.type.queue || len(param.type.logs)>0 || run_written[param.type] {continue}
            writer,shown_only:=shown_writer[param.type]
            if !shown_only {continue}
            append(&g.errors,fmt.aprintf("%s: %s reads %s, which only %s writes, in ui or render: a dedicated server runs neither and there %s keeps the value it starts with; write it in input, fixed, frame or late, or read it in ui or render",s.where_,s.name,param.type.name,writer.name,param.type.name))
        }
    }
    // A cycle is reported once, also when its steps share several phases.
    reported:=make(map[string]bool,context.temp_allocator)
    early:=make(map[Early_Read]bool,context.temp_allocator)
    phases:=PHASES
    for loop in 0..<2 {
        for phase in 0..<len(PHASES) {
            o:=phase_order(g,loop,phase)
            stale_check(g,o.ordered[:],phase,&early)
            if len(o.cycle)==0 {continue}
            // Each step of the cycle waits for the next one, and the last for the first.
            links:=strings.builder_make(context.temp_allocator)
            fix:=""
            fix_kind:=Wait_Kind.Named
            for s,i in o.cycle {
                first:=o.cycle[(i+1)%len(o.cycle)]
                wait:Wait
                for known in o.waits[s] {
                    if known.first==first {wait=known}
                }
                if i>0 {strings.write_string(&links,"; ")}
                switch wait.kind {
                case .Named:
                    fmt.sbprintf(&links,"%s runs after %s by after or before",s.name,first.name)
                case .Request:
                    fmt.sbprintf(&links,"%s runs after %s, which pushes to %s, a queue %s takes",s.name,first.name,wait.datum.name,s.name)
                    if fix_kind==.Named {fix_kind=.Request;fix=fmt.tprintf("write after=\"%s\" on %s, or before=\"%s\" on %s, and what %s pushes to %s waits for the next tick",s.name,first.name,first.name,s.name,first.name,wait.datum.name)}
                case .Data:
                    fmt.sbprintf(&links,"%s runs after %s, which writes %s, which %s reads",s.name,first.name,wait.datum.name,s.name)
                    if fix_kind!=.Data {fix_kind=.Data;fix=fmt.tprintf("write before=\"%s\" on %s, or after=\"%s\" on %s, and %s reads %s as the last tick left it",first.name,s.name,s.name,first.name,s.name,wait.datum.name)}
                }
            }
            text:=strings.to_string(links)
            if reported[text] {continue}
            reported[text]=true
            if fix_kind==.Named {fix="take one of those names out of after or before"}
            else {fix=fmt.tprintf("a name wins over what the data says, so one name settles it: %s; or name another pair of the cycle",fix)}
            append(&g.errors,fmt.aprintf("%s: steps of the stage %s of %s in the %s loop wait for each other: %s. %s",o.cycle[0].where_,stages[o.cycle[0].stage],phases[phase],loops[loop],text,fix))
        }
    }
    if !subset && len(reported)==0 {
        for s in g.steps {
            for t in s.stale {
                if !early[Early_Read{s,t}] {
                    append(&g.errors,fmt.aprintf("%s: %s stale entry %s has no effect: remove it",s.where_,s.name,t.name))
                }
            }
        }
    }
}

@(private="file")
stale_read :: proc(g:^Generator,s:^Step,names:string) {
    if strings.trim_space(names)=="" {
        append(&g.errors,fmt.aprintf("%s: %s has an empty stale list that has no effect: remove it",s.where_,s.name))
        return
    }
    for name in strings.fields(names) {
        key:=qualified(g,s.source,s.pkg,name)
        found:=false
        for p in s.params {
            if p.type!=nil && param_read_only(p) && (p.type.key==key || p.type.name==name) {
                if slice.contains(s.stale[:],p.type) {
                    append(&g.errors,fmt.aprintf("%s: %s repeated stale entry %s has no effect",s.where_,s.name,name))
                } else {append(&s.stale,p.type)}
                found=true
                break
            }
        }
        if !found {append(&g.errors,fmt.aprintf("%s: %s names %s in stale but does not read it",s.where_,s.name,name))}
    }
}

@(private="file")
Early_Read :: struct {step:^Step,datum:^Type}

// A first write in this stage or earlier gives a current value. Shared data
// has no single producer, and queues and logs explicitly span invocations.
@(private="file")
stale_check :: proc(g:^Generator,ordered:[]^Step,phase:int,early:^map[Early_Read]bool) {
    first:=make(map[^Type]^Step,context.temp_allocator)
    #reverse for s in ordered {
        for p in s.params {
            if writes(p) && !p.type.shared && len(p.type.logs)==0 {first[p.type]=s}
        }
    }
    stages:=STAGES
    for s in ordered {
        for p in s.params {
            if p.kind!=.Storage_Ref && p.kind!=.Storage_Value && p.kind!=.Table_Read {continue}
            writer:=first[p.type]
            if p.type.derived && (phase==LATE_PHASE || s.stage==STAGE_DEFAULT) {continue}
            if phase==FIXED_PHASE && s.stage==STAGE_DEFAULT && p.type.kind==.Storage &&
               game_package(s.pkg) && !of_game(p.type) {continue}
            if writer==nil || writer.stage<=s.stage ||
               slice.contains(s.before[:],writer.name) || slice.contains(writer.after[:],s.name) {continue}
            // Adding an optional writer cannot require changing an upstream library.
            if !game_package(s.pkg) && s.pkg!=writer.pkg {
                if game_package(writer.pkg) {continue}
                if writer.pkg.plugin>=0 && s.pkg.plugin!=writer.pkg.plugin &&
                   !project.plugin_reaches(g.plugins,s.pkg.plugin,project.import_plugin(writer.pkg.path),false) {continue}
            }
            key:=Early_Read{s,p.type}
            if early[key] {continue}
            early[key]=true
            if slice.contains(s.stale[:],p.type) {continue}
            append(&g.errors,fmt.aprintf("%s: %s in %s reads %s before %s writes it in %s: move the reader or declare stale=\"%s\" to read the previous value",
                s.where_,s.name,stages[s.stage],p.type.name,writer.name,stages[writer.stage],p.type.name))
        }
    }
}

// Whether two steps run in a same phase of a same loop, where after and before order them.
@(private="file")
together :: proc(a,b:^Step) -> bool {
    loop:=a.loops[0] && b.loops[0] || a.loops[1] && b.loops[1]
    for on,phase in a.phases {
        if on && b.phases[phase] && loop {return true}
    }
    return false
}

// Whether a step runs in a phase of the frame, where only a tick that ran has refreshed the input of the tick.
@(private="file")
step_outside_fixed :: proc(s:^Step) -> bool {
    for on,phase in s.phases {
        if on && phase!=FIXED_PHASE && phase!=RELEASE_PHASE {return true}
    }
    return false
}

// Whether a step runs only in ui or render (release aside), which a dedicated server does not run.
@(private="file")
step_shown :: proc(s:^Step) -> bool {
    return !s.phases[0] && !s.phases[1] && !s.phases[2] && !s.phases[3] && (s.phases[4] || s.phases[5])
}

// The names of steps of after or before: separated by spaces or commas.
@(private="file")
names_split :: proc(names:^[dynamic]string,text:string) {
    rest:=text
    for part in strings.split_iterator(&rest,",") {
        for name in strings.fields(part) {append(names,name)}
    }
}

@(private="file")
same_datum :: proc(a,b:Param) -> bool {return a.type!=nil && a.type==b.type}

// A queue is pushed by many: pushing to it is not writing it.
@(private="file")
writes :: proc(p:Param) -> bool {
    return p.kind==.Table_Write || p.kind==.Storage_Write && !p.type.queue
}

@(private="file")
param_text :: proc(p:Param) -> string {
    if p.bundle!=nil {
        field:=strings.builder_make(context.temp_allocator)
        for nested in p.path {fmt.sbprintf(&field,"%s.",nested.name)}
        strings.write_string(&field,p.name)
        return fmt.tprintf("the field %s of the @(params) %s",strings.to_string(field),p.bundle.name)
    }
    return fmt.tprintf("its parameter %s",p.name)
}

// Why a step runs after another of its stage, strongest first: one names the
// other (after, before); it takes the requests the other pushes; it reads
// what the other writes.
@(private="file")
Wait_Kind :: enum u8 {Named,Request,Data}

@(private="file")
Wait :: struct {
    first:^Step,
    kind:Wait_Kind,
    datum:^Type, // Request and Data: the queue, the table or the storage
}

@(private="file")
Ordering :: struct {
    chosen,ordered,path:[dynamic]^Step,
    waits:map[^Step][dynamic]Wait, // what each step runs after, in its stage
    direct:map[^Step][dynamic]Wait, // of those, the ones no other of its waits brings
    state:map[^Step]u8,            // 1 while its waits are visited, 2 once visited, 3 once ordered
    seen:map[^Step]bool,           // of the walk of waits_for
    cycle:[]^Step,                 // steps that wait for each other, each for the next and the last for the first
}

// The steps of a stage that reach a datum no library shares.
@(private="file")
Datum_Use :: struct {
    type:^Type,
    writers,readers:[dynamic]^Step, // a queue: writers are the ones that take it and the ones that push to it
}

// The steps of a loop and phase in the order they run: stage by stage, and
// inside a stage in the order of the libraries, where what a step waits for
// runs before it. A step waits for the ones it names (its after, and the
// before that name it), for the ones that push to a queue of its library that
// it receives, and for the ones that write a table or a storage it reads. A
// wait the stronger ones answer the other way round is not one: a step that
// names the writer of what it reads to run before it, or pushes a request to
// it, reads what the last tick left. Steps that still wait for each other are
// a cycle, which only a name settles.
@(private="file")
phase_order :: proc(g:^Generator,loop,phase:int) -> (o:Ordering) {
    o.chosen=make([dynamic]^Step,context.temp_allocator)
    for s in g.steps {
        if s.loops[loop] && s.phases[phase] {append(&o.chosen,s)}
    }
    slice.sort_by(o.chosen[:],proc(a,b:^Step) -> bool {
        if a.stage!=b.stage {return a.stage<b.stage}
        return a.rank<b.rank
    })
    o.waits=make(map[^Step][dynamic]Wait,context.temp_allocator)
    o.direct=make(map[^Step][dynamic]Wait,context.temp_allocator)
    o.state=make(map[^Step]u8,context.temp_allocator)
    o.seen=make(map[^Step]bool,context.temp_allocator)
    o.ordered=make([dynamic]^Step,context.temp_allocator)
    o.path=make([dynamic]^Step,context.temp_allocator)
    for s in o.chosen {
        for name in s.after {
            for other in o.chosen {
                if other.name==name && other.stage==s.stage {wait_add(&o,s,{other,.Named,nil})}
            }
        }
        for name in s.before {
            for other in o.chosen {
                if other.name==name && other.stage==s.stage {wait_add(&o,other,{s,.Named,nil})}
            }
        }
    }
    for from:=0;from<len(o.chosen); {
        to:=from
        for to<len(o.chosen) && o.chosen[to].stage==o.chosen[from].stage {to+=1}
        stage_waits(&o,o.chosen[from:to])
        from=to
    }
    for s in o.chosen {
        if !order_visit(&o,s) {return}
    }
    // A wait another wait of the step already brings orders nothing by itself:
    // without them the order is the same however many waits say the same.
    for s in o.chosen {
        waited:=o.waits[s]
        direct:=make([dynamic]Wait,context.temp_allocator)
        for wait,i in waited {
            brought:=false
            for other,k in waited {
                if k!=i && waits_for(&o,other.first,wait.first) {brought=true}
            }
            if !brought {append(&direct,wait)}
        }
        slice.sort_by(direct[:],proc(a,b:Wait) -> bool {return a.first.rank<b.first.rank})
        o.direct[s]=direct
    }
    for s in o.chosen {order_run(&o,s)}
    return
}

// What a step waits for runs right before it, in the order of the libraries.
@(private="file")
order_run :: proc(o:^Ordering,s:^Step) {
    if o.state[s]==3 {return}
    o.state[s]=3
    for wait in o.direct[s] {order_run(o,wait.first)}
    append(&o.ordered,s)
}

// The waits the data of a stage gives: the requests, then what is read.
@(private="file")
stage_waits :: proc(o:^Ordering,stage:[]^Step) {
    uses:=make([dynamic]Datum_Use,context.temp_allocator)
    index:=make(map[^Type]int,context.temp_allocator)
    for s in stage {
        for p in s.params {
            if p.type==nil || p.type.shared {continue}
            at,known:=index[p.type]
            if !known {
                at=len(uses)
                index[p.type]=at
                append(&uses,Datum_Use{p.type,make([dynamic]^Step,context.temp_allocator),make([dynamic]^Step,context.temp_allocator)})
            }
            list:=p.kind==.Table_Write || p.kind==.Storage_Write?&uses[at].writers:&uses[at].readers
            if !slice.contains(list[:],s) {append(list,s)}
        }
    }
    found:=make([dynamic]struct{step:^Step,wait:Wait},context.temp_allocator)
    for use in uses {
        if !use.type.queue {continue}
        for taker in use.writers {
            if taker.pkg!=use.type.pkg {continue}
            for pusher in use.writers {
                if pusher.pkg!=use.type.pkg && !waits_for(o,pusher,taker) {append(&found,struct{step:^Step,wait:Wait}{taker,{pusher,.Request,use.type}})}
            }
        }
    }
    for f in found {wait_add(o,f.step,f.wait)}
    clear(&found)
    for use in uses {
        if use.type.queue {continue}
        for reader in use.readers {
            if slice.contains(use.writers[:],reader) {continue}
            for writer in use.writers {
                if !waits_for(o,writer,reader) {append(&found,struct{step:^Step,wait:Wait}{reader,{writer,.Data,use.type}})}
            }
        }
    }
    for f in found {wait_add(o,f.step,f.wait)}
}

@(private="file")
wait_add :: proc(o:^Ordering,s:^Step,wait:Wait) {
    waited:=o.waits[s]
    if waited==nil {waited=make([dynamic]Wait,context.temp_allocator)}
    for known in waited {
        if known.first==wait.first {return}
    }
    append(&waited,wait)
    o.waits[s]=waited
}

// Whether s runs after first by the waits found so far, directly or through others.
@(private="file")
waits_for :: proc(o:^Ordering,s,first:^Step) -> bool {
    visit :: proc(o:^Ordering,seen:^map[^Step]bool,s,first:^Step) -> bool {
        if s==first {return true}
        if seen[s] {return false}
        seen[s]=true
        for wait in o.waits[s] {
            if visit(o,seen,wait.first,first) {return true}
        }
        return false
    }
    if len(o.waits[s])==0 {return false}
    clear(&o.seen)
    return visit(o,&o.seen,s,first)
}

// Finds a cycle of waits, if there is one.
@(private="file")
order_visit :: proc(o:^Ordering,s:^Step) -> bool {
    switch o.state[s] {
    case 2: return true
    case 1:
        at,_:=slice.linear_search(o.path[:],s)
        o.cycle=slice.clone(o.path[at:],context.temp_allocator)
        return false
    }
    o.state[s]=1
    append(&o.path,s)
    for wait in o.waits[s] {
        if !order_visit(o,wait.first) {return false}
    }
    pop(&o.path)
    o.state[s]=2
    return true
}

// Whether a step can create or destroy entities, reach any table or change
// what is off: after it, core.settle runs on the World.
@(private="file")
step_whole :: proc(g:^Generator,s:^Step) -> bool {
    disabled,parent:=g.by_key["mirai:core.Disabled"],g.by_key["mirai:core.Parent"]
    for param in s.params {
        if param.kind==.Commands || param.kind==.World_Ref {return true}
        if param.kind==.Table_Write && (param.type==disabled || param.type==parent) {return true}
    }
    return false
}

@(private="file")
param_read_only :: proc(param:Param) -> bool {
    #partial switch param.kind {
    case .Table_Read,.Storage_Ref,.Storage_Value,.Storage_Stamp,.World_Read,.Entities_Read,.Inbox,.Records:
        return true
    }
    return false
}

@(private="file")
bundle_open :: proc(args:^strings.Builder,bundle:^Bundle,actions:^Action_Enum) {
    strings.write_string(args,ref(bundle.pkg,bundle.name))
    if bundle.owned!=nil {
        fmt.sbprintf(args,"(%s%s)",type_text(bundle.owned),bundle.fields[0].kind==.Table_Read?",.Read":"")
    }
    if actions!=nil {fmt.sbprintf(args,"(%s.%s)",actions.pkg.alias,actions.name)}
    strings.write_string(args,"{")
}

@(private="file")
bundle_close :: proc(g:^Generator,args:^strings.Builder,bundle:^Bundle,actions:^Action_Enum) {
    if bundle==nil {return}
    if actions!=nil {
        fmt.sbprintf(args,",%s=%s.%s(%d)",bundle.base_field,
            g.actions_type.pkg.alias,g.actions_type.name,actions.base)
    }
    strings.write_string(args,"}")
}

@(private="file")
world_write :: proc(g:^Generator,editor:bool) -> string {
    codes:=record_codes(g,editor)
    b:=strings.builder_make()
    w:=&b
    included :: proc(t:^Type,editor:bool) -> bool {return editor || t.place!=.Editor}
    fmt.sbprint(w,"// Generated by mirai. Do not edit.\npackage world\n\nimport gen_time \"core:time\"\n")
    imported:=make(map[string]bool,context.temp_allocator)
    for pkg in g.packages {
        if pkg.path in imported || !pkg.used || pkg.editor && !editor {continue}
        imported[pkg.path]=true
        fmt.sbprintf(w,"import %s \"%s\"\n",pkg.alias,pkg.path)
    }
    core_alias:=alias_of(g,"mirai:core")
    if core_alias=="" {
        core_alias="p_core"
        fmt.sbprint(w,"import p_core \"mirai:core\"\n")
    }
    host_alias:=alias_of(g,"mirai:host")
    if host_alias=="" {
        host_alias="p_host"
        fmt.sbprint(w,"import p_host \"mirai:host\"\n")
    }
    for t in g.types {
        if t.kind==.Storage && included(t,editor) && for_device_value(t)!="" {
            fmt.sbprint(w,"import gen_rhi \"mirai:rhi\"\n")
            break
        }
    }
    fmt.sbprint(w,"\n")

    setup,storage_index,cursors:=runner_write(g,w,editor,fmt.tprintf("%s.",core_alias),host_alias)
    if cursors[1]>0 {fmt.sbprintf(w,"Event_Cursors :: struct {{seen:[%d]u64}}\n\n",cursors[1])}

    places:=[3]core.Place{.World,.Shared,.Editor}
    struct_names:=[3]string{"World","Shared","Editor"}
    for place,pi in places {
        fmt.sbprintf(w,"%s :: struct {{\n",struct_names[pi])
        if place==.World {
            fmt.sbprintf(w,"    entities:%s.Entities,\n    storage_revisions:[%d]u64,\n",core_alias,len(storage_index)+int(cursors[1]>0))
            if cursors[1]>0 {fmt.sbprint(w,"    event_cursors:Event_Cursors,\n")}
            if cursors[0]>0 {fmt.sbprintf(w,"    frame_cursors:[%d]u64,\n",cursors[0])}
        }
        for t in g.types {
            if t.place!=place || !included(t,editor) {continue}
            if t.kind==.Component {fmt.sbprintf(w,"    %s:%s.Table(%s.%s),\n",t.field,core_alias,t.pkg.alias,t.name)}
            else if t.by_world {fmt.sbprintf(w,"    %s:%s.By_World(%s.%s),\n",t.field,core_alias,t.pkg.alias,t.name)}
            else {fmt.sbprintf(w,"    %s:%s.%s,\n",t.field,t.pkg.alias,t.name)}
        }
        if place!=.World {fmt.sbprint(w,"    _:u8,\n")}
        fmt.sbprint(w,"}\n\n")
    }

    // Who holds each lock, by id.
    fmt.sbprint(w,"@(rodata)\nLOCK_NAMES := [?]string{\"\"")
    for t in g.types {
        if t.lock_id>0 {fmt.sbprintf(w,",\"%s.%s\"",t.pkg.name,t.name)}
    }
    fmt.sbprint(w,"}\n\n")

    for t in g.types {
        if included(t,editor) {type_procs_write(w,t,fmt.tprintf("%s.",core_alias))}
    }
    fmt.sbprint(w,"\n")

    // The default bindings of each enum @(actions); the compiler asks for every member.
    for a,ai in g.action_enums {
        value:=actions_defaults_value(a) or_continue
        fmt.sbprintf(w,"action_defaults_%d :: proc(dst:rawptr) {{(cast(^[%s.%s]%s.Action_Bindings)dst)^=%s}}\n",ai,a.pkg.alias,a.name,g.actions_type.pkg.alias,value)
    }

    // What a new row of each record type starts as.
    for r in g.records {
        tag:=fmt.tprintf("%s_%s",snake(r.pkg.name),snake(r.name))
        if value,found:=record_default(r);found {fmt.sbprintf(w,"record_default_%s :: proc(dst:rawptr) {{(cast(^%s.%s)dst)^=%s}}\n",tag,r.pkg.alias,r.name,value)}
    }
    fmt.sbprint(w,"\n")

    // Two constants of a type with names have two values: the compiler knows them.
    for value,vi in g.named_values {
        if (value.pkg.editor || value.type.pkg.editor) && !editor || value.action!=nil {continue}
        for other in g.named_values[vi+1:] {
            if other.type!=value.type || (other.pkg.editor || other.type.pkg.editor) && !editor {continue}
            // By the paths the names carry, not those of this folder: the same project generates the same text in any folder.
            fmt.sbprintf(w,"#assert(%s.%s!=%s.%s,%q)\n",value.pkg.alias,value.ident,other.pkg.alias,other.ident,fmt.tprintf("%s(%d) and %s(%d) have one value of %s: give one of them another",value.file,value.line,other.file,other.line,value.type.name))
        }
    }
    fmt.sbprint(w,"\n")

    // info
    fmt.sbprintf(w,"info :: proc() -> %s.World_Info {{\n",core_alias)
    fmt.sbprintf(w,"    tables:=make([]%s.Table_Info,%d)\n",core_alias,count_kind(g,.Component,editor))
    i:=0
    for t in g.types {
        if t.kind!=.Component || !included(t,editor) {continue}
        // The last of each, flat, is found by core.world_info_index.
        locks:="nil"
        if len(t.locks)>0 {
            locks=fmt.tprintf("locks_%s",t.field)
            fmt.sbprintf(w,"    %s:=make([]%s.Lock,%d)\n",locks,core_alias,len(t.locks))
            for lock,li in t.locks {
                target:=g.by_key[lock]
                fmt.sbprintf(w,"    %s[%d]={{int(offset_of(%s,%s))-int(offset_of(%s,%s)),%d,LOCK_NAMES[:],\"%s\"}}\n",locks,li,struct_names[int(t.place)],target.field,struct_names[int(t.place)],t.field,t.lock_id,target.name)
            }
        }
        table_row(w,i,t,t.name,fmt.tprintf("offset_of(%s,%s)",struct_names[int(t.place)],t.field),t.place,false,locks)
        i+=1
    }
    fmt.sbprintf(w,"    storages:=make([]%s.Storage_Info,%d)\n",core_alias,len(storage_index)+int(cursors[1]>0))
    if cursors[1]>0 {fmt.sbprintf(w,"    storages[%d]={{name=\"Event_Cursors\",library=\"world\",type=typeid_of(Event_Cursors),info=type_info_of(Event_Cursors),offset=offset_of(World,event_cursors)}}\n",len(storage_index))}
    i=0
    for t in g.types {
        if t.kind!=.Storage || !included(t,editor) {continue}
        storage_row(w,i,t,t.name,fmt.tprintf("offset_of(%s,%s)",struct_names[int(t.place)],t.field),t.place,false)
        i+=1
    }
    fmt.sbprintf(w,"    messages:=make([]%s.Message_Info,%d)\n",core_alias,len(g.messages))
    for m,mi in g.messages {
        fmt.sbprintf(w,"    messages[%d]={{\"%s\",\"%s\",typeid_of(%s.%s),type_info_of(%s.%s),.%v,%v}}\n",mi,m.name,m.pkg.name,m.pkg.alias,m.name,m.pkg.alias,m.name,m.from,m.reliable)
    }
    named_count,bits_count:=0,0
    for value in g.named_values {
        if editor || !value.pkg.editor && !value.type.pkg.editor {named_count+=1}
    }
    for t in g.named_type_list {
        if t.bits_of!="" && (editor || !t.pkg.editor) {bits_count+=1}
    }
    fmt.sbprintf(w,"    names:=make([]%s.Name_Info,%d)\n",core_alias,named_count)
    i=0
    for value in g.named_values {
        if (value.pkg.editor || value.type.pkg.editor) && !editor {continue}
        number:=value.action!=nil?fmt.tprintf("%d",value.number):fmt.tprintf("%s.%s",value.pkg.alias,value.ident)
        fmt.sbprintf(w,"    names[%d]={{typeid_of(%s.%s),i64(%s),%q,\"%s\",%q,%d,%v,%v,%s}}\n",i,value.type.pkg.alias,value.type.name,number,value.name,value.pkg.name,value.file,value.line,value.explicit,strings.has_prefix(value.pkg.path,"project:"),value.requires_type!=nil && (editor || value.requires_type.place!=.Editor)?fmt.tprintf("typeid_of(%s.%s)",value.requires_type.pkg.alias,value.requires_type.name):"nil")
        i+=1
    }
    types_count:=0
    for t in g.named_type_list {
        if t.bits_of=="" && (editor || !t.pkg.editor) {types_count+=1}
    }
    fmt.sbprintf(w,"    named_types:=make([]%s.Named_Type_Info,%d)\n",core_alias,types_count)
    i=0
    for t in g.named_type_list {
        if t.bits_of!="" || t.pkg.editor && !editor {continue}
        limit:=fmt.tprintf("i64(1)<<uint(min(8*size_of(%s.%s),63))",t.pkg.alias,t.name)
        for mask in g.named_type_list {
            if mask.bits_of==t.key {limit=fmt.tprintf("min(%s,i64(8*size_of(%s.%s)))",limit,mask.pkg.alias,mask.name)}
        }
        fmt.sbprintf(w,"    named_types[%d]={{typeid_of(%s.%s),%q,%q,%q,%s,%v}}\n",i,t.pkg.alias,t.name,t.name,t.pkg.path,t.prefix,limit,t.actions)
        i+=1
    }
    fmt.sbprintf(w,"    name_bits:=make([]%s.Name_Bits_Info,%d)\n",core_alias,bits_count)
    i=0
    for t in g.named_type_list {
        if t.bits_of=="" || t.pkg.editor && !editor {continue}
        of:=g.named_types[t.bits_of]
        fmt.sbprintf(w,"    name_bits[%d]={{typeid_of(%s.%s),typeid_of(%s.%s)}}\n",i,t.pkg.alias,t.name,of.pkg.alias,of.name)
        i+=1
    }
    fmt.sbprintf(w,"    actions:=make([]%s.Actions_Info,%d)\n",core_alias,len(g.action_enums))
    for a,ai in g.action_enums {
        _,has_defaults:=actions_defaults_value(a)
        fmt.sbprintf(w,"    actions[%d]={{typeid_of(%s.%s),type_info_of(%s.%s),%d,\"%s\",%s}}\n",ai,a.pkg.alias,a.name,a.pkg.alias,a.name,a.base,a.pkg.name,has_defaults?fmt.tprintf("action_defaults_%d",ai):"nil")
    }
    fmt.sbprintf(w,"    records:=make([]%s.Record_Info,%d)\n",core_alias,len(g.records))
    for r,ri in g.records {
        tag:=fmt.tprintf("%s_%s",snake(r.pkg.name),snake(r.name))
        _,has_default:=record_default(r)
        game:=game_package(r.pkg)
        fmt.sbprintf(w,"    records[%d]={{\"%s\",\"%s\",typeid_of(%s.%s),type_info_of(%s.%s),typeid_of(%s.Record(%s.%s)),%s,%v}}\n",ri,r.name,r.pkg.name,r.pkg.alias,r.name,r.pkg.alias,r.name,core_alias,r.pkg.alias,r.name,has_default?fmt.tprintf("record_default_%s",tag):"nil",game)
    }
    fmt.sbprintf(w,"    record_codes:=make([]%s.Record_Code,%d)\n",core_alias,len(codes))
    for c,ci in codes {fmt.sbprintf(w,"    record_codes[%d]={{%q,%q,type_info_of(%s.%s)}}\n",ci,c.name,c.folder,c.pkg.alias,c.name)}
    fmt.sbprintf(w,"    draws:=make([]%s.Draw_Info,%d)\n",core_alias,len(g.draws))
    for d,di in g.draws {fmt.sbprintf(w,"    draws[%d]={{%q,rawptr(%s.%s),%v}}\n",di,d.name,d.pkg.alias,d.ident,d.build)}
    fmt.sbprintf(w,"    info:%s.World_Info\n",core_alias)
    fmt.sbprint(w,"    info.sizes={.World=size_of(World),.Shared=size_of(Shared),.Editor=size_of(Editor)}\n")
    fmt.sbprint(w,"    info.aligns={.World=align_of(World),.Shared=align_of(Shared),.Editor=align_of(Editor)}\n")
    fmt.sbprint(w,"    info.entities,info.revisions=offset_of(World,entities),offset_of(World,storage_revisions)\n")
    fmt.sbprint(w,"    info.tables,info.storages,info.messages=tables,storages,messages\n")
    fmt.sbprint(w,"    info.named_types,info.names,info.name_bits,info.actions=named_types,names,name_bits,actions\n")
    fmt.sbprint(w,"    info.records,info.record_codes=records,record_codes\n")
    fmt.sbprint(w,"    info.draws=draws\n")
    for query in g.queries {strings.write_string(w,query)}
    strings.write_string(w,setup)
    fmt.sbprintf(w,"    %s.world_info_index(&info)\n",core_alias)
    fmt.sbprint(w,"    return info\n}\n")
    return strings.to_string(b)
}

// The production and test worlds bind and order the same calls. Tests
// supply their own structs and may run without a host or profiling.
@(private="file")
runner_write :: proc(g:^Generator,w:^strings.Builder,editor:bool,core_alias,host_alias:string,
                     test:^Test_World=nil) -> (setup:string,storage_index:map[^Type]int,cursors:[2]int) {
    included :: proc(t:^Type,editor:bool) -> bool {return editor || t.place!=.Editor}
    // The functions as info.steps lists them: where each one adds its time.
    kept:=make([dynamic]^Step,context.temp_allocator)
    index_of:=make(map[^Step]int,context.temp_allocator)
    for s in g.steps {
        if editor || !s.pkg.editor {
            index_of[s]=len(kept)
            append(&kept,s)
        }
    }

    // Where each step that reads the occurrences of a storage left off in each
    // of its logs: for a step of fixed, which a rollback runs again, in a
    // storage copied with the World; for the others, in the World, with its
    // frame. A log a fixed step reads waits for a tick before it ages.
    reads_log :: proc(p:Param) -> bool {
        return p.type!=nil && len(p.type.logs)>0 && p.type.place==.World && (p.kind==.Storage_Ref || p.kind==.Storage_Value)
    }
    cursor_of:=make(map[[2]rawptr]int,context.temp_allocator)
    required:=make(map[[2]rawptr]int,context.temp_allocator)
    waits_tick:=make(map[^Type]bool,context.temp_allocator)
    for step in kept {
        ticks:=int(step.phases[FIXED_PHASE])
        for t in step.required {
            required[[2]rawptr{step,t}]=cursors[ticks]
            cursors[ticks]+=1
        }
        for param in step.params {
            key:=[2]rawptr{step,param.type}
            if !reads_log(param) || key in cursor_of {continue}
            cursor_of[key]=cursors[ticks]
            cursors[ticks]+=len(param.type.logs)
            if ticks==1 {waits_tick[param.type]=true}
        }
    }
    // Each storage by its index in info.storages, where its revision is.
    storage_index=make(map[^Type]int,context.temp_allocator)
    for t in g.types {
        if t.kind==.Storage && included(t,editor) {storage_index[t]=len(storage_index)}
    }
    world,shared,editor_type:="World","Shared","Editor"
    prefix:=""
    info:="app.info"
    if test!=nil {
        world,shared,editor_type=test.name,test.structs[.Shared],test.structs[.Editor]
        prefix=fmt.tprintf("test_%s_",snake(test.name))
        info="&w.made_of"
    }
    world_id:=g.by_key["mirai:core.World_Id"]

    // Each function as the loops call it, with its binding, its settle and
    // its time: the loops call these in order, and core.world_run a part of them.
    for step,si in kept {
        // The value of each arg of the step: a parameter, or a @(params) it builds.
        values:=make([dynamic]string,context.temp_allocator)
        args:=strings.builder_make(context.temp_allocator)
        binding_decls:=strings.builder_make(context.temp_allocator)
        binding:=make(map[int]int,context.temp_allocator)
        for param,pi in step.params {
            if !param_read_only(param) {continue}
            for other,i in step.params[:pi] {
                if param.kind!=other.kind || param.type!=other.type || param.record!=other.record ||
                   param.message!=other.message {continue}
                binding[i],binding[pi]=i,i
                break
            }
        }
        for param,pi in step.params {
            first:=pi==0 || step.params[pi-1].arg!=param.arg
            common:=0
            if pi>0 {
                previous:=step.params[pi-1]
                if !first {
                    for common<min(len(previous.path),len(param.path)) &&
                         previous.path[common]==param.path[common] {common+=1}
                }
                for i:=len(previous.path)-1;i>=common;i-=1 {
                    nested:=previous.path[i]
                    bundle_close(g,&args,nested.bundle,nested.actions)
                }
                if first {
                    bundle_close(g,&args,previous.bundle,previous.actions)
                    append(&values,strings.clone(strings.to_string(args),context.temp_allocator))
                    strings.builder_reset(&args)
                }
            }
            if param.bundle!=nil {
                if first {bundle_open(&args,param.bundle,param.actions)} else {strings.write_string(&args,",")}
                for nested in param.path[common:] {
                    fmt.sbprintf(&args,"%s=",nested.name)
                    bundle_open(&args,nested.bundle,nested.actions)
                }
                fmt.sbprintf(&args,"%s=",param.name)
            }
            repeated,shared:=binding[pi]
            if shared {
                fmt.sbprintf(&args,"read_%d",repeated)
                if repeated!=pi {continue}
                fmt.sbprintf(&binding_decls,"    read_%d:=",repeated)
            }
            value:=shared?&binding_decls:&args
            holder:="w"
            if param.type!=nil {
                switch param.type.place {
                case .World: holder="w"
                case .Shared: holder="s"
                case .Editor: holder="e"
                }
            }
            switch param.kind {
            case .Table_Write: fmt.sbprintf(value,"&%s.%s",holder,param.type.field)
            case .Table_Read: fmt.sbprintf(value,"%sread(&%s.%s)",core_alias,holder,param.type.field)
            case .Storage_Write:
                if param.type.by_world {fmt.sbprintf(value,"%sby_world_get(&%s.%s,w.%s)",core_alias,holder,param.type.field,world_id.field)} else {fmt.sbprintf(value,"&%s.%s",holder,param.type.field)}
            case .Storage_Ref:
                if reads_log(param) {fmt.sbprintf(value,"%sref(&view_%s)",core_alias,param.type.field)} else if param.type.by_world {fmt.sbprintf(value,"%sref(%sby_world_get(&%s.%s,w.%s))",core_alias,core_alias,holder,param.type.field,world_id.field)} else {fmt.sbprintf(value,"%sref(&%s.%s)",core_alias,holder,param.type.field)}
            case .Storage_Value:
                if reads_log(param) {fmt.sbprintf(value,"view_%s",param.type.field)} else {fmt.sbprintf(value,"%s.%s",holder,param.type.field)}
            case .Storage_Stamp: fmt.sbprintf(value,"%sStamp(%s){{&w.storage_revisions[%d]}}",core_alias,type_text(param.type),storage_index[param.type])
            case .Entities_Read: fmt.sbprintf(value,"%sref(&w.entities)",core_alias)
            case .Commands: fmt.sbprintf(value,"%scommands(w,%s)",core_alias,info)
            case .World_Ref: fmt.sbprintf(value,"%sworld_ref(w,%s)",core_alias,info)
            case .World_Read: fmt.sbprintf(value,"%sworld_read(%sworld_ref(w,%s))",core_alias,core_alias,info)
            case .App: fmt.sbprint(value,"app")
            case .App_Part:
                parts:=APP_PARTS
                part_value:=parts[param.part].value
                if test!=nil && param.optional_jobs && host_alias=="" {part_value="nil"}
                if strings.has_prefix(part_value,"host.") {fmt.sbprintf(value,"%s.%s",host_alias,part_value[5:])} else {fmt.sbprint(value,part_value)}
            case .Inbox:
                m:=g.messages[param.message]
                fmt.sbprintf(value,"%sinbox(&%s.%s,%d,%s.%s)",core_alias,holder,param.type.field,param.message,m.pkg.alias,m.name)
            case .Records:
                index,_:=slice.linear_search(g.records[:],param.record)
                fmt.sbprintf(value,"%sRecords(%s.%s){{%s.app_record_set(app,%d)}}",core_alias,param.record.pkg.alias,param.record.name,host_alias,index)
            }
            if shared {strings.write_string(value,"\n")}
        }
        if len(step.params)>0 {
            last:=step.params[len(step.params)-1]
            #reverse for nested in last.path {bundle_close(g,&args,nested.bundle,nested.actions)}
            bundle_close(g,&args,last.bundle,last.actions)
            append(&values,strings.to_string(args))
        }
        call:=fmt.tprintf("%s(%s)",ref(step.pkg,step.name),strings.join(values[:],",",context.temp_allocator))
        checks:=strings.builder_make(context.temp_allocator)
        for param in step.params {
            if param.kind!=.Table_Write {continue}
            holder:=param.type.place==.Editor?"e":"w"
            if strings.builder_len(checks)>0 {strings.write_string(&checks,",")}
            fmt.sbprintf(&checks,"%swrite_check_begin(%sraw(&%s.%s),size_of(%s))",core_alias,core_alias,holder,param.type.field,type_text(param.type))
        }
        fmt.sbprintf(w,"%scall_%s :: proc(world,shared,editor:rawptr,app_data:rawptr) {{\n",prefix,step.name)
        fmt.sbprintf(w,"    w:=cast(^%s)world\n",world)
        if shared!="" {fmt.sbprintf(w,"    s:=cast(^%s)shared\n",shared)}
        if editor_type!="" {fmt.sbprintf(w,"    e:=cast(^%s)editor\n",editor_type)}
        if host_alias!="" {fmt.sbprintf(w,"    app:=cast(^%s.App)app_data\n",host_alias)}
        // A client neither runs nor resimulates what the server or a game alone decides.
        if step.server {fmt.sbprintf(w,"    if w.%s.role==.Client {{return}}\n",g.by_key["mirai:core.Network"].field)}
        // Of a log it reads, the step is handed what came since it last ran.
        ticks:=step.phases[FIXED_PHASE]
        event_views:=make(map[^Type]bool,context.temp_allocator)
        for param in step.params {
            t:=param.type
            at,reads:=cursor_of[[2]rawptr{step,t}]
            if !reads || !reads_log(param) || t in event_views {continue}
            if ticks && len(event_views)==0 {fmt.sbprint(w,"    cursor_changed:=false\n")}
            event_views[t]=true
            fmt.sbprintf(w,"    view_%s:=w.%s\n",t.field,t.field)
            for log,li in t.logs {
                fmt.sbprintf(w,"    %s%sevents_read(&view_%s.%s,&w.%s[%d])%s\n",
                    ticks?"cursor_changed=":"",core_alias,t.field,log,
                    ticks?"event_cursors.seen":"frame_cursors",at+li,ticks?" || cursor_changed":"")
            }
        }
        if ticks && len(event_views)>0 {
            fmt.sbprintf(w,"    if cursor_changed {{w.storage_revisions[%d]+=1}}\n",len(storage_index))
        }
        // gone retains history for every reader. A step consumes its own
        // removal once, only when all of its required tables let it run.
        for t in step.required {
            holder:=t.place==.Editor?"e":"w"
            cursor:=fmt.tprintf("w.%s[%d]",ticks?"event_cursors.seen":"frame_cursors",required[[2]rawptr{step,t}])
            fmt.sbprintf(w,"    gone_%s:=%slog_end(%s.%s.gone)\n",t.field,core_alias,holder,t.field)
            fmt.sbprintf(w,"    if %scount(&%s.%s)==0 && (%s==gone_%s || len(%s.%s.gone.items)==0) {{return}}\n",core_alias,holder,t.field,cursor,t.field,holder,t.field)
        }
        for t in step.required {
            cursor:=fmt.tprintf("w.%s[%d]",ticks?"event_cursors.seen":"frame_cursors",required[[2]rawptr{step,t}])
            fmt.sbprintf(w,"    if %s!=gone_%s {{%s=gone_%s",cursor,t.field,cursor,t.field)
            if ticks {fmt.sbprintf(w,";w.storage_revisions[%d]+=1",len(storage_index))}
            fmt.sbprint(w,"}\n")
        }
        queue_checks:=strings.builder_make(context.temp_allocator)
        storage_written:=make(map[^Type]bool,context.temp_allocator)
        for param in step.params {
            t:=param.type
            if param.kind!=.Storage_Write || t.place!=.World || t.transient || t in storage_written {
                continue
            }
            storage_written[t]=true
            index:=storage_index[t]
            if !t.queue_only {
                fmt.sbprintf(w,"    w.storage_revisions[%d]+=1\n",index)
                continue
            }
            for field,i in t.queues {
                fmt.sbprintf(w,"    queued_%d_%d:=%squeue_state(&w.%s.%s)\n",
                    index,i,core_alias,t.field,field)
                fmt.sbprintf(&queue_checks,"%squeued_%d_%d!=%squeue_state(&w.%s.%s)",
                    i==0?"    if ":" || ",index,i,core_alias,t.field,field)
            }
            fmt.sbprintf(&queue_checks," {{w.storage_revisions[%d]+=1}}\n",index)
        }
        strings.write_string(w,strings.to_string(binding_decls))
        if test==nil {fmt.sbprintf(w,"    started:=gen_time.tick_now()\n    zone:=%s.profile_step_begin(app,%d)\n",host_alias,si)}
        if strings.builder_len(checks)>0 {
            fmt.sbprintf(w,"    when %sCHECK_WRITES {{checks:=[?]%sWrite_Check{{%s}}}}\n",
                core_alias,core_alias,strings.to_string(checks))
        }
        fmt.sbprintf(w,"    %s\n",call)
        if strings.builder_len(checks)>0 {
            fmt.sbprintf(w,"    when %sCHECK_WRITES {{%swrite_check_end(checks[:],%q)}}\n",
                core_alias,core_alias,step.name)
        }
        strings.write_string(w,strings.to_string(queue_checks))
        // What it adds and removes applies to the tables it could write;
        // to all of them when it can create or destroy entities, or
        // change what is disabled.
        whole:=step_whole(g,step)
        for param in step.params {
            if param.kind!=.Table_Write || whole {continue}
            holder:=param.type.place==.Editor?"e":"w"
            fmt.sbprintf(w,"    %stable_settle(&%s.%s,&w.entities)\n",core_alias,holder,param.type.field)
        }
        if whole {fmt.sbprintf(w,"    %ssettle(%s,w,%s)\n",core_alias,info,editor_type==""?"nil":"e")}
        if test==nil {
            fmt.sbprintf(w,"    %s.profile_step_end(zone)\n",host_alias)
            fmt.sbprintf(w,"    if %d<len(app.step_ns) {{app.step_ns[%d]+=u64(gen_time.tick_since(started))}}\n",si,si)
        }
        fmt.sbprint(w,"}\n\n")
    }

    // loops, and their order as info.order gives it
    phases:=PHASES
    titles:=PHASE_TITLES
    loops:=LOOPS
    bindings:=strings.builder_make(context.temp_allocator)
    for loop in 0..<(editor?2:1) {
        for phase in 0..<len(PHASES) {
            steps:=phase_order(g,loop,phase).ordered
            if len(steps)==0 {continue}
            name:=fmt.tprintf("%s%s_%s",prefix,loops[loop],phases[phase])
            slot:=fmt.tprintf("[.%s][.%s]",loop==0?"Game":"Editor",titles[phase])
            fmt.sbprintf(&bindings,"    info.loops%s,info.order%s=%s,order_%s[:]\n",slot,slot,name,name)
            fmt.sbprintf(w,"%s :: proc(world,shared,editor:rawptr,app_data:rawptr) {{\n",name)
            for step in steps {fmt.sbprintf(w,"    %scall_%s(world,shared,editor,app_data)\n",prefix,step.name)}
            fmt.sbprint(w,"}\n")
            fmt.sbprintf(w,"@(rodata) order_%s:=[%d]i32{{",name,len(steps))
            for step,k in steps {fmt.sbprintf(w,"%s%d",k>0?",":"",index_of[step])}
            fmt.sbprint(w,"}\n")
            fmt.sbprint(w,"\n")
        }
    }

    // What every reader of the logs has had a frame and a tick to read goes.
    aged:=false
    for pass in 0..<2 {
        for t in g.types {
            if len(t.logs)==0 || t.place!=.World || !included(t,editor) || waits_tick[t]!=(pass==1) {continue}
            if !aged {fmt.sbprintf(w,"%sevents_age :: proc(world:rawptr,ticked:bool) {{\n    w:=cast(^%s)world\n",prefix,world)}
            aged=true
            // An aged log is another: the copy of what changed takes its storage again.
            for log in t.logs {fmt.sbprintf(w,"    if %s%sevents_age(&w.%s.%s) {{w.storage_revisions[%d]+=1}}\n",pass==1?"ticked && ":"",core_alias,t.field,log,storage_index[t])}
        }
    }
    if aged {fmt.sbprint(w,"}\n\n")}

    // A World replaced under the readers of the frame (a rollback, a scene swapped in) leaves
    // each at most at the end of its log: they read what comes after.
    if cursors[0]>0 {
        fmt.sbprintf(w,"%sevents_rewind :: proc(world:rawptr) {{\n    w:=cast(^%s)world\n",prefix,world)
        for step in kept {
            if step.phases[FIXED_PHASE] {continue}
            for t in step.required {
                if t.place!=.World {continue}
                at:=required[[2]rawptr{step,t}]
                fmt.sbprintf(w,"    w.frame_cursors[%d]=min(w.frame_cursors[%d],%slog_end(w.%s.gone))\n",at,at,core_alias,t.field)
            }
            for param,pi in step.params {
                at,reads:=cursor_of[[2]rawptr{step,param.type}]
                if !reads || !reads_log(param) {continue}
                again:=false
                for other in step.params[:pi] {again||=other.type==param.type && reads_log(other)}
                if again {continue}
                for log,li in param.type.logs {fmt.sbprintf(w,"    w.frame_cursors[%d]=min(w.frame_cursors[%d],%slog_end(w.%s.%s.log))\n",at+li,at+li,core_alias,param.type.field,log)}
            }
        }
        fmt.sbprint(w,"}\n\n")
    }

    if test==nil {
        fmt.sbprintf(&bindings,"    info.steps=make([]%sStep_Info,%d)\n",core_alias,len(kept))
    } else {
        fmt.sbprintf(w,"@(rodata) %ssteps:=[%d]%sStep_Info{{\n",prefix,len(kept),core_alias)
        fmt.sbprintf(&bindings,"    info.steps=%ssteps[:]\n",prefix)
    }
    for s,si in kept {
        phase_set:=strings.builder_make(context.temp_allocator)
        for on,p in s.phases {
            if on {fmt.sbprintf(&phase_set,".%s,",titles[p])}
        }
        loop_set:=strings.builder_make(context.temp_allocator)
        if s.loops[0] {strings.write_string(&loop_set,".Game,")}
        if s.loops[1] {strings.write_string(&loop_set,".Editor,")}
        // Its file from the root of its side, as the named values say theirs.
        root:=slashes(strings.has_prefix(s.pkg.path,"project:")?g.root:g.engine_root,context.temp_allocator)
        file:=s.file
        if strings.has_prefix(file,root) && len(file)>len(root) && file[len(root)]=='/' {
            file=file[len(root)+1:]
        } else {
            // Outside both roots (a plugin cloned elsewhere): its package and its
            // file, which read the same on every machine, not a path of this one.
            file=fmt.tprintf("%s/%s",s.pkg.path,file[strings.last_index_byte(file,'/')+1:])
        }
        row:=fmt.tprintf("{{name=%q,library=%q,phases={{%s}},loops={{%s}},prepare=%v,call=%scall_%s,plugin=%q,game=%v,file=%q,line=%d}}",s.name,s.pkg.name,strings.to_string(phase_set),strings.to_string(loop_set),s.prepare,prefix,s.name,project.import_plugin(s.pkg.path),game_package(s.pkg),file,s.line)
        if test==nil {fmt.sbprintf(&bindings,"    info.steps[%d]=%s\n",si,row)}
        else {fmt.sbprintf(w,"    %s,\n",row)}
    }
    if test!=nil {fmt.sbprint(w,"}\n\n")}
    if aged {fmt.sbprintf(&bindings,"    info.events_age=%sevents_age\n",prefix)}
    if cursors[0]>0 {fmt.sbprintf(&bindings,"    info.events_rewind=%sevents_rewind\n",prefix)}
    setup=strings.to_string(bindings)
    return
}

// A name of a package as the file being written says it: bare in the package
// the file is of, whose alias is "".
@(private="file")
ref :: proc(pkg:^Package,name:string) -> string {
    return pkg.alias==""?strings.clone(name):fmt.aprintf("%s.%s",pkg.alias,name)
}

// The type of a table or a storage as the file being written says it; one of
// a test world that no declaration names is said through its field (key).
@(private="file")
type_text :: proc(t:^Type) -> string {return t.pkg==nil?t.key:ref(t.pkg,t.name)}

// Writes the procedures the World_Info being written calls for a type, as
// core calls them, and keeps their names in it: what gives its default, its
// default on a GPU and its storage hooks. Of a component, the
// descriptions of its fields too. c: how the file says core, with its dot.
@(private="file")
type_procs_write :: proc(w:^strings.Builder,t:^Type,c:string) {
    type:=type_text(t)
    t.default,t.for_device,t.procs="nil","nil",""
    if value,found:=default_value(t);found {
        t.default=fmt.aprintf("default_%s",t.field)
        fmt.sbprintf(w,"%s :: proc(dst:rawptr) {{(cast(^%s)dst)^=%s}}\n",t.default,type,value)
    }
    if t.kind==.Component {
        if len(t.fields)==0 {return}
        fmt.sbprintf(w,"@(rodata) fields_%s:=[%d]%sField_Description{{",t.field,len(t.fields),c)
        for field,k in t.fields {fmt.sbprintf(w,"%s{{%q,%q}}",k>0?",":"",field.name,field.text)}
        fmt.sbprint(w,"}\n")
        return
    }
    if maker:=for_device_value(t);maker!="" {
        t.for_device=fmt.aprintf("for_device_%s",t.field)
        fmt.sbprintf(w,"%s :: proc(dst:rawptr,device:rawptr) {{(cast(^%s)dst)^=%s((cast(^gen_rhi.Device_Info)device)^)}}\n",t.for_device,type,maker)
    }
    list:=strings.builder_make()
    for name,hook in t.hooks {
        if name=="" {continue}
        wrapper:=fmt.tprintf("%v_%s",hook,t.field)
        target:=ref(t.pkg,name)
        switch hook {
        case .copy,.copy_kept,.swap:
            returns:=hook!=.swap
            fmt.sbprintf(w,"%s :: proc(a,b:rawptr)%s {{%s%s(cast(^%s)a,cast(^%s)b)}}\n",wrapper,returns?" -> bool":"",returns?"return ":"",target,type,type)
        case .free,.reset:
            fmt.sbprintf(w,"%s :: proc(value:rawptr) {{%s(cast(^%s)value)}}\n",wrapper,target,type)
        case .diff:
            fmt.sbprintf(w,"%s :: proc(a,b:rawptr,buf:[]byte) -> string {{return %s(cast(^%s)a,cast(^%s)b,buf)}}\n",wrapper,target,type,type)
        case .save_prepare:
            fmt.sbprintf(w,"%s :: proc(value:rawptr,world:%sWorld_Ref) -> bool {{return %s(cast(^%s)value,world)}}\n",wrapper,c,target,type)
        }
        fmt.sbprintf(&list,"%s%v=%s",strings.builder_len(list)>0?",":"",hook,wrapper)
    }
    t.procs=strings.to_string(list)
}

// Whether a package is of the game of a project, not of the engine or a plugin.
@(private="file")
game_package :: proc(pkg:^Package) -> bool {
    return pkg!=nil && strings.has_prefix(pkg.path,"project:") && !strings.has_prefix(pkg.path,"project:plugins/")
}

// Whether the game of a project declares a type.
@(private="file")
of_game :: proc(t:^Type) -> bool {return game_package(t.pkg)}

// The row of info.tables of a table of a type, after type_procs_write: name,
// what the scene file and the API call it; offset, where it is in the struct
// of its place. named: its fields go by name, as those of a test world do:
// the file git keeps for core, written by a build of before, still compiles
// when core adds a field; the world of a game is refused until the generator
// writes it.
@(private="file")
table_row :: proc(w:^strings.Builder,index:int,t:^Type,name,offset:string,place:core.Place,game:bool,locks:string,named:=false) {
    type:=type_text(t)
    fields:=len(t.fields)>0?fmt.tprintf("fields_%s[:]",t.field):"nil"
    base:=t.pkg!=nil && t.pkg.path=="mirai:core" && t.file!=nil && !strings.has_suffix(t.file.fullpath,"_test.odin")
    NAMED :: "    tables[%d]={{name=%q,library=%q,type=typeid_of(%s),info=type_info_of(%s),offset=%s,place=.%v,shared=%v,replicated=.%v,game=%v,default=%s,description=%q,fields=%s,single=%v,far=%v,derived=%v,save=%v,was=%q,base=%v,locks=%s}}\n"
    fmt.sbprintf(w,named?NAMED:"    tables[%d]={{%q,%q,typeid_of(%s),type_info_of(%s),%s,.%v,%v,.%v,%v,%s,%q,%s,%v,%v,%v,%v,%q,%v,%s,false}}\n",index,name,t.pkg!=nil?t.pkg.name:"",type,type,offset,place,t.shared,t.replication,game || of_game(t),t.default,t.description,fields,t.single,t.far,t.derived,t.save,t.was,base,locks)
}

// The row of info.storages of a storage of a type, as table_row.
@(private="file")
storage_row :: proc(w:^strings.Builder,index:int,t:^Type,name,offset:string,place:core.Place,game:bool,named:=false) {
    type:=type_text(t)
    NAMED :: "    storages[%d]={{name=%q,library=%q,type=typeid_of(%s),info=type_info_of(%s),offset=%s,place=.%v,setting=.%v,default=%s,by_world=%v,for_device=%s,persist=%v,keep=%v,plugin=%q,game=%v,local=%v,procs={{%s}}}}\n"
    fmt.sbprintf(w,named?NAMED:"    storages[%d]={{%q,%q,typeid_of(%s),type_info_of(%s),%s,.%v,.%v,%s,%v,%s,%v,%v,%q,%v,%v,{{%s}},false}}\n",index,name,t.pkg!=nil?t.pkg.name:"",type,type,offset,place,t.setting,t.default,t.by_world,t.for_device,t.persist,t.keep,t.pkg!=nil?project.import_plugin(t.pkg.path):"",game || of_game(t),t.transient,t.procs)
}

// The file mirai writes in the folder of a package whose tests declare a
// @(test_world): their World_Info and what makes a world of them.
TEST_WORLDS_FILE :: "worlds_gen_test.odin"

// A table or a storage a test world holds.
@(private="file")
Test_Field :: struct {
    type:^Type,
    field:string,
    name:string,   // of its table or storage in the World_Info
    offset:string, // in the struct of its place
    place:core.Place,
    game:bool,
}

// A struct @(test_world) of a test file: the World of a test, declared by
// hand, whose World_Info the generator writes as it writes that of a game.
// It starts with `using world:Test_World` and each other field is a table,
// core.Table(T), an array of them or a storage, a value; a field with using
// is a group, the tables and storages a library gives the test worlds of
// others together. host and editor name the structs of what the application
// and the editor hold, where a by_world storage is a core.By_World(T). The
// tag of a field takes `mirai:"game"`, the game of a project declares it, and
// `mirai:"name=Spin"`, the name its table or storage goes by.
@(private="file")
Test_World :: struct {
    name:string,
    structs:[core.Place]string,
    fields:[dynamic]Test_Field, // tables first, then storages, each as its struct declares them
    tables:int,
    headed:bool,
    file:^ast.File,
    steps:string,
    bindings:string,
    fixed_cursors:bool,
}

// Writes TEST_WORLDS_FILE in the folder of each package a build of tests
// reads with its tests and whose tests declare a @(test_world), when its text
// changed, and removes one left where none is declared now. starts: the
// folders the build is given; the packages they import follow, those of the
// project (project_root; "" outside one) and, when the build reads the engine
// from its sources and not from its libraries, which bring no test, those of
// the engine and its plugins. errors: what no World_Info can be written of,
// with how to fix it. stamp: a file that keeps the folders the last call
// read and what they held, by the names, sizes and dates of their sources,
// with the program that read them: while they stand nothing is read again.
// reached borrows the import folders until the temp allocator resets, including on a stamp hit.
test_worlds_write :: proc(engine_root,project_root:string,starts:[]string,engine_sources:bool,stamp:string,allocator:=context.allocator,reached:^[]string=nil) -> (errors:[]string) {
    context.allocator=allocator
    // What the folders hold, with what was asked and who asks: another build of the generator may write otherwise.
    held :: proc(folders:[]string,starts:[]string,engine_sources:bool) -> u64 {
        hash:=u64(engine_sources)
        // The editor also calls this generator through a shared library,
        // whose runtime has no command-line arguments.
        if path,e:=os.get_executable_path(context.temp_allocator);e==nil {
            if program,err:=base.file_state(path);err==nil {
                hash=base.hash_combine(hash,u64(time.to_unix_nanoseconds(program.modified)))
            }
        }
        for start in starts {hash=base.hash_combine(hash,base.name_hash(start))}
        for folder in folders {
            entries,_:=base.source_list(folder,context.temp_allocator)
            slice.sort_by(entries,proc(a,b:base.Folder_Entry) -> bool {return a.name<b.name})
            for entry in entries {
                if !strings.has_suffix(entry.name,".odin") {continue}
                hash=base.hash_combine(base.hash_combine(base.hash_combine(hash,base.name_hash(entry.name)),entry.size),u64(entry.modified))
            }
        }
        return hash
    }
    if data,error:=os.read_entire_file(stamp,context.temp_allocator);error==nil {
        lines:=strings.split_lines(strings.trim_space(string(data)),context.temp_allocator)
        if len(lines)>0 {
            if saved,parsed:=strconv.parse_u64_of_base(lines[0],16);parsed && saved==held(lines[1:],starts,engine_sources) {
                if reached!=nil {reached^=lines[1:]}
                return nil
            }
        }
    }
    g:Generator
    g.by_key=make(map[string]^Type)
    g.engine_root,g.root=slashes(engine_root,allocator),slashes(project_root,allocator)
    core_package:=test_package(&g,"mirai:core")
    if core_package==nil {return g.errors[:]}
    queue:=make([dynamic]^Package)
    for start in starts {
        folder:=slashes(project.path_absolute(start,context.temp_allocator),allocator)
        path:string
        for c in ([3][2]string{{"project",g.root},{"plugins",project.path(g.engine_root,"plugins",allocator=context.temp_allocator)},{"mirai",g.engine_root}}) {
            root:=c[1]
            if root=="" || len(folder)<=len(root) || folder[len(root)]!='/' || !project.path_same(folder[:len(root)],root) {continue}
            path=fmt.aprintf("%s:%s",c[0],folder[len(root)+1:])
            break
        }
        if pkg:=test_package(&g,path);pkg!=nil && !slice.contains(queue[:],pkg) {append(&queue,pkg)}
    }
    for at:=0;at<len(queue);at+=1 {
        pkg:=queue[at]
        for file in pkg.files {
            for imp in file.imports {
                path:=import_canonical(strings.trim(imp.relpath.text,"\"`"),context.allocator)
                if !strings.has_prefix(path,"project:") && !(engine_sources && (strings.has_prefix(path,"mirai:") || strings.has_prefix(path,"plugins:"))) {continue}
                if next:=test_package(&g,path);next!=nil && !slice.contains(queue[:],next) {append(&queue,next)}
            }
        }
    }
    for pkg in queue {
        file:=project.path(pkg.folder,TEST_WORLDS_FILE,allocator=context.temp_allocator)
        worlds:=test_worlds_read(&g,pkg)
        if len(worlds)==0 {
            if base.is_file(file) {_=os.remove(file)}
            continue
        }
        if len(g.errors)>0 {continue}
        text:=test_worlds_text(&g,pkg,core_package,worlds)
        if len(g.errors)>0 {continue}
        if current,error:=os.read_entire_file(file,context.temp_allocator);error==nil && string(current)==text {continue}
        if os.write_entire_file(file,text)!=nil {append(&g.errors,fmt.aprintf("%s: could not be written",file))}
    }
    if len(g.errors)==0 {
        folders:=make([dynamic]string,context.temp_allocator)
        for pkg in g.packages {append(&folders,pkg.folder)}
        if reached!=nil {reached^=folders[:]}
        _=os.make_directory_all(stamp[:max(strings.last_index_byte(stamp,'/'),0)])
        _=os.write_entire_file(stamp,fmt.tprintf("%x\n%s\n",held(folders[:],starts,engine_sources),strings.join(folders[:],"\n",context.temp_allocator)))
    }
    return g.errors[:]
}

// The package at an import path of the engine, its plugins or the project,
// read once with its tests; nil for another, or when it does not parse.
@(private="file")
test_package :: proc(g:^Generator,path:string) -> ^Package {
    for pkg in g.packages {
        if pkg.path==path {return len(pkg.files)>0?pkg:nil}
    }
    folder:string
    switch {
    case strings.has_prefix(path,"mirai:"):                 folder=project.path(g.engine_root,path[len("mirai:"):])
    case strings.has_prefix(path,"plugins:"):               folder=project.path(g.engine_root,"plugins",path[len("plugins:"):])
    case strings.has_prefix(path,"project:") && g.root!="": folder=project.path(g.root,path[len("project:"):])
    case: return nil
    }
    pkg:=new(Package)
    pkg.path,pkg.folder=path,folder
    append(&g.packages,pkg)
    if !base.is_folder(folder) || !package_sources(g,pkg,true) {return nil}
    same:=0
    for other in g.packages {
        if other!=pkg && other.name==pkg.name {same+=1}
    }
    pkg.alias=same>0?fmt.aprintf("p_%s%d",pkg.name,same):fmt.aprintf("p_%s",pkg.name)
    return pkg
}

// The declaration of a name at the top of the files of a package.
@(private="file")
decl_find :: proc(pkg:^Package,name:string) -> (file:^ast.File,decl:^ast.Value_Decl,found:bool) {
    if pkg==nil {return}
    d,ok:=pkg.names[name]
    if !ok || d.decl.is_mutable {return}
    return d.file,d.decl,true
}

// The structs @(test_world) the test files of a package declare, each with
// its tables and storages.
@(private="file")
test_worlds_read :: proc(g:^Generator,pkg:^Package) -> []^Test_World {
    worlds:=make([dynamic]^Test_World)
    for file in pkg.files {
        for stmt in file.decls {
            decl,is_value:=stmt.derived.(^ast.Value_Decl)
            if !is_value || len(decl.names)!=1 || len(decl.values)!=1 {continue}
            options:=attributes_read(decl.attributes[:])
            if "test_world" not_in options {continue}
            tw:=new(Test_World)
            tw.name=ident_name(decl.names[0])
            tw.file,tw.steps=file,options["steps"] or_else ""
            where_:=fmt.aprintf("%s(%d): %s",file.fullpath,decl.pos.line,tw.name)
            if !strings.has_suffix(file.fullpath,"_test.odin") {
                append(&g.errors,fmt.aprintf("%s is a @(test_world) outside a test: declare it in a file _test.odin",where_))
                continue
            }
            tw.structs={.World=tw.name,.Shared=options["shared"] or_else "",.Editor=options["editor"] or_else ""}
            storages:=make([dynamic]Test_Field)
            for place in core.Place {
                if tw.structs[place]=="" {continue}
                record:^ast.Struct_Type
                if _,held,found:=decl_find(pkg,tw.structs[place]);found {record,_=held.values[0].derived.(^ast.Struct_Type)}
                if record==nil {
                    append(&g.errors,fmt.aprintf("%s: %s is not a struct at the top of a file of its package: a test world, and what it names with host and editor, are structs of tables and storages a test file declares outside its procedures",where_,tw.structs[place]))
                    continue
                }
                test_fields_read(g,tw,&storages,place,pkg,pkg,file,record)
            }
            if !tw.headed {append(&g.errors,fmt.aprintf("%s has no `using world:Test_World`: the entities and the revisions of the storages of a test world are in the header its package is given, which goes first",where_))}
            tw.tables=len(tw.fields)
            append(&tw.fields,..storages[:])
            for f,i in tw.fields {
                for other in tw.fields[:i] {
                    if other.type.key==f.type.key && other.place==f.place && other.name==f.name {append(&g.errors,fmt.aprintf("%s holds %s twice: a World has one table of a component and one value of a storage; a second of one type takes another name with the tag `mirai:\"name=Other\"`",where_,f.name))}
                }
            }
            append(&worlds,tw)
        }
    }
    return worlds[:]
}

// The fields of a struct of a place of a test world, or of a group of it.
// owner: the package of the world; pkg, file: where the struct is declared.
@(private="file")
test_fields_read :: proc(g:^Generator,tw:^Test_World,storages:^[dynamic]Test_Field,place:core.Place,owner,pkg:^Package,file:^ast.File,record:^ast.Struct_Type) {
    for field in record.fields.list {
        for n in field.names {
            name:=ident_name(n)
            if name=="_" {continue}
            where_:=fmt.aprintf("%s(%d): %s of %s",file.fullpath,field.pos.line,name,tw.name)
            if .Using in field.flags {
                key:=type_key(g,file,pkg,field.type)
                if key==fmt.tprintf("%s.Test_World",owner.path) && place==.World {
                    tw.headed=true
                    continue
                }
                dot:=max(strings.last_index_byte(key,'.'),0)
                from:=test_package(g,key[:dot])
                group_file,group,found:=decl_find(from,key[min(dot+1,len(key)):])
                group_record:^ast.Struct_Type
                if found {group_record,_=group.values[0].derived.(^ast.Struct_Type)}
                if group_record==nil {
                    append(&g.errors,fmt.aprintf("%s: a field with using is the header, `using world:Test_World` of its own package, or a group, a struct of tables and storages declared at the top of a file; %s is neither",where_,expr_text(file,field.type)))
                    continue
                }
                test_fields_read(g,tw,storages,place,owner,from,group_file,group_record)
                continue
            }
            tag,invalid:=serial.field_tag(strings.trim(field.tag.text,"`"))
            if invalid!="" {
                append(&g.errors,fmt.aprintf("%s: %s",where_,invalid))
                continue
            }
            f:=Test_Field{field=name,place=place,offset=fmt.aprintf("offset_of(%s,%s)",tw.structs[place],name),game=.Game in tag.hints}
            held,kind,by_world,count:=field.type,Kind.Storage,false,-1
            if array,is_array:=held.derived.(^ast.Array_Type);is_array && array.len!=nil {
                if call,is_call:=array.elem.derived.(^ast.Call_Expr);is_call && type_key(g,file,pkg,call.expr)=="mirai:core.Table" {
                    lit,is_lit:=array.len.derived.(^ast.Basic_Lit)
                    parsed:=false
                    if is_lit {count,parsed=strconv.parse_int(lit.tok.text)}
                    if !parsed || count<=0 {
                        append(&g.errors,fmt.aprintf("%s: an array of tables says how many as a number, as in [3]core.Table(T): each is a table of its own, named after its type and its index",where_))
                        continue
                    }
                    held=array.elem
                }
            }
            if call,is_call:=held.derived.(^ast.Call_Expr);is_call && len(call.args)>0 {
                switch type_key(g,file,pkg,call.expr) {
                case "mirai:core.Table":    held,kind=call.args[0],.Component
                case "mirai:core.By_World": held,by_world=call.args[0],true
                }
            }
            if kind==.Component && place==.Shared || by_world && place!=.Shared {
                append(&g.errors,fmt.aprintf("%s: a table goes in the World or in the struct editor names, and a core.By_World in the struct shared names",where_))
                continue
            }
            f.type=test_type_read(g,file,pkg,held,kind,where_)
            if f.type==nil {continue}
            t:=f.type
            if t.pkg==nil {
                t.name=name
                t.key=fmt.aprintf("type_of((^%s)(nil).%s%s%s)",tw.structs[place],name,count>0?"[0]":"",kind==.Component?".values[0]":"")
            } else if t.file==nil {
                t.by_world=by_world
            } else {
                switch {
                case t.kind!=kind:
                    append(&g.errors,fmt.aprintf("%s: %s is a %s: a test world holds it as %s",where_,t.name,t.kind==.Component?"@(component)":"@(storage)",t.kind==.Component?fmt.tprintf("core.Table(%s)",t.name):"a value"))
                    continue
                case kind==.Storage && t.by_world!=by_world:
                    append(&g.errors,fmt.aprintf("%s: %s is %sa world_host storage: the struct shared names holds it as %s",where_,t.name,t.by_world?"":"not ",t.by_world?fmt.tprintf("core.By_World(%s)",t.name):"a value"))
                    continue
                case kind==.Storage && (t.place==.Shared)!=(place==.Shared):
                    append(&g.errors,fmt.aprintf("%s: %s is %s: it goes in %s",where_,t.name,t.place==.Shared?"@(storage,life=\"host\")":"not @(storage,life=\"host\")",t.place==.Shared?"the struct the world names with shared":"the World, or in the struct it names with editor"))
                    continue
                }
            }
            f.name=t.name
            if tag.name!="" {f.name=tag.name}
            if kind==.Storage {
                append(storages,f)
                continue
            }
            for k in 0..<max(count,1) {
                if count>0 {
                    f.name=fmt.aprintf("%s_%d",t.name,k)
                    f.offset=fmt.aprintf("offset_of(%s,%s)+%d*size_of((^%s)(nil).%s[0])",tw.structs[place],name,k,tw.structs[place],name)
                }
                append(&tw.fields,f)
            }
        }
    }
}

// The type a field of a test world holds a table or a value of: a @(component)
// or a @(storage) of the package that declares it, read as the generator
// reads those of a game; a type a test file declares without attributes, a
// plain component or storage; or a type no declaration at the top of a file
// names (u32, [dynamic]u32), which has no package. nil, with the error said,
// for another.
@(private="file")
test_type_read :: proc(g:^Generator,file:^ast.File,pkg:^Package,expr:^ast.Expr,kind:Kind,where_:string) -> ^Type {
    key:=type_key(g,file,pkg,expr)
    if t,read:=g.by_key[key];read {return t}
    dot:=max(strings.last_index_byte(key,'.'),0)
    name:=key[min(dot+1,len(key)):]
    from:=test_package(g,key[:dot])
    declared_file,decl,found:=decl_find(from,name)
    if !found {
        if _,is_selector:=expr.derived.(^ast.Selector_Expr);is_selector {
            append(&g.errors,fmt.aprintf("%s: %s is not declared at the top of a file of a package of the engine, its plugins or the project",where_,expr_text(file,expr)))
            return nil
        }
        t:=new(Type)
        t.kind,t.default,t.for_device=kind,"nil","nil"
        return t
    }
    options:=attributes_read(decl.attributes[:])
    _,is_component:=options["component"]
    _,is_storage:=options["storage"]
    t:^Type
    switch {
    case is_component || is_storage:
        t=type_read(g,declared_file,from,decl,name,options,false)
        if t==nil {return nil}
    case type_key(g,declared_file,from,decl.values[0])!="":
        // Another name of a type: scene.Prefab_Instance is asset.Prefab_Instance.
        t=test_type_read(g,declared_file,from,decl.values[0],kind,where_)
        if t==nil || t.pkg==nil {return t}
    case strings.has_suffix(declared_file.fullpath,"_test.odin"):
        t=new(Type)
        t.name,t.pkg,t.key,t.kind=name,from,key,kind
    case:
        append(&g.errors,fmt.aprintf("%s: %s is not a @(component) or a @(storage): a test world holds what a generated one would, or a type a test file declares",where_,expr_text(file,expr)))
        return nil
    }
    g.by_key[key]=t
    return t
}

// steps="spawn move physics.solve" selects real steps in this package or
// an import. Bind only the tables and storages this test world holds.
@(private="file")
test_runner :: proc(g:^Generator,pkg:^Package,tw:^Test_World,w:^strings.Builder,c:string,
                    imported:^[dynamic]^Package) -> (cursors:[2]int) {
    r:=Generator{by_key=make(map[string]^Type),bundles=make(map[string]^Bundle)}
    append(&r.packages,pkg)
    for f in tw.fields {
        t:=new(Type)
        t^=f.type^
        t.field,t.place=f.field,f.place
        if t.key in r.by_key {
            append(&g.errors,fmt.aprintf("%s: steps need an unambiguous field for %s",tw.name,t.name))
        }
        r.by_key[t.key]=t
        append(&r.types,t)
        if t.pkg!=nil && !slice.contains(r.packages[:],t.pkg) {append(&r.packages,t.pkg)}
    }
    selected:=make(map[string]bool,context.temp_allocator)
    for name in strings.fields(tw.steps) {
        key:=qualified(g,tw.file,pkg,name)
        path:=key[:max(0,strings.last_index_byte(key,'.'))]
        from:=test_package(g,path)
        if from!=nil && !slice.contains(r.packages[:],from) {append(&r.packages,from)}
        selected[key]=true
    }
    for from in r.packages {
        for file in from.files {
            for stmt in file.decls {
                decl,ok:=stmt.derived.(^ast.Value_Decl)
                if !ok || len(decl.names)!=1 || len(decl.values)!=1 {continue}
                if "params" in attributes_read(decl.attributes[:]) {
                    bundle_read(&r,file,from,decl,ident_name(decl.names[0]),false)
                }
            }
        }
    }
    for from in r.packages {steps_read(&r,from,selected)}
    host_alias:=""
    for step in r.steps {
        delete_key(&selected,fmt.tprintf("%s.%s",step.pkg.path,step.name))
        for p in step.params {
            if p.kind==.App || p.kind==.App_Part && !p.optional_jobs {host_alias="test_host"}
        }
    }
    for key in selected {append(&r.errors,fmt.aprintf("%s: no @(step) named %s",tw.name,key))}
    if len(r.errors)==0 {rules_check(&r,subset=true)}
    if len(r.errors)>0 {append(&g.errors,..r.errors[:]);return}
    for from in r.packages {
        if from!=pkg && from.used && !slice.contains(imported^[:],from) {append(imported,from)}
    }
    if host_alias!="" {
        host:=test_package(g,"mirai:host")
        if host==nil || host==pkg {
            append(&g.errors,fmt.aprintf("%s: its steps need a host application",tw.name))
            return
        }
        if !slice.contains(imported^[:],host) {append(imported,host)}
        host_alias=host.alias
    }
    tw.bindings,_,cursors=runner_write(&r,w,true,c,host_alias,tw)
    tw.fixed_cursors=cursors[1]>0
    return
}

// The text of TEST_WORLDS_FILE of a package: the header of its test worlds,
// the World_Info of each and the procedures that make a world of one.
@(private="file")
test_worlds_text :: proc(g:^Generator,pkg,core_package:^Package,worlds:[]^Test_World) -> string {
    b:=strings.builder_make()
    w:=&b
    alias:=pkg.alias
    pkg.alias=""
    defer pkg.alias=alias
    c:=core_package==pkg?"":fmt.tprintf("%s.",core_package.alias)
    types:=make([dynamic]^Type,context.temp_allocator)
    imported:=make([dynamic]^Package,context.temp_allocator)
    if core_package!=pkg {append(&imported,core_package)}
    device,revisions:=false,0
    runners:=strings.builder_make(context.temp_allocator)
    frame,ticks:=0,0
    for tw in worlds {
        if tw.steps!="" {
            cursors:=test_runner(g,pkg,tw,&runners,c,&imported)
            frame,ticks=max(frame,cursors[0]),max(ticks,cursors[1])
        }
        revisions=max(revisions,len(tw.fields)-tw.tables+int(tw.fixed_cursors))
        for f in tw.fields {
            t:=f.type
            if t.pkg==nil || slice.contains(types[:],t) {continue}
            append(&types,t)
            t.field=fmt.aprintf("test_world_%s%s%s",t.pkg.alias,t.pkg.alias!=""?"_":"",snake(t.name))
            device||=t.kind==.Storage && for_device_value(t)!=""
            if t.pkg!=pkg && !slice.contains(imported[:],t.pkg) {append(&imported,t.pkg)}
        }
    }
    fmt.sbprintf(w,"// Generated by mirai. Do not edit.\npackage %s\n\nimport \"core:testing\"\n",pkg.name)
    for other in imported {fmt.sbprintf(w,"import %s \"%s\"\n",other.alias,other.path)}
    if device {fmt.sbprint(w,"import gen_rhi \"mirai:rhi\"\n")}
    template:=TEST_WORLDS_TEMPLATE
    template,_=strings.replace_all(template,"[N]",fmt.tprintf("[%d]",revisions),context.temp_allocator)
    header:=strings.builder_make(context.temp_allocator)
    if ticks>0 {
        fmt.sbprintf(w,"Test_Cursors :: struct {{seen:[%d]u64}}\n",ticks)
        fmt.sbprint(&header,"    event_cursors:Test_Cursors,\n")
    }
    if frame>0 {fmt.sbprintf(&header,"    frame_cursors:[%d]u64,\n",frame)}
    if strings.builder_len(header)>0 {
        template,_=strings.replace_all(template,"    made_of:",fmt.tprintf("%s    made_of:",strings.to_string(header)),context.temp_allocator)
    }
    template,_=strings.replace_all(template,"C.",c,context.temp_allocator)
    strings.write_string(w,template)
    strings.write_string(w,strings.to_string(runners))
    for t in types {type_procs_write(w,t,c)}
    for tw in worlds {
        id:=snake(tw.name)
        holders:=make([dynamic]int,context.temp_allocator)
        for f,i in tw.fields[:tw.tables] {
            if f.place==.World && len(f.type.locks)>0 {append(&holders,i)}
        }
        if len(holders)>0 {
            fmt.sbprintf(w,"@(rodata) test_world_lock_names_%s:=[?]string{{\"\"",id)
            for i in holders {fmt.sbprintf(w,",\"%s.%s\"",tw.fields[i].type.pkg.name,tw.fields[i].name)}
            fmt.sbprint(w,"}\n")
        }
        fmt.sbprintf(w,"@(private=\"file\")\ntest_info_%s :: proc(allocator:=context.allocator) -> (info:%sWorld_Info,ok:bool) {{\n    context.allocator=allocator\n",id,c)
        fmt.sbprintf(w,"    tables,tables_error:=make([]%sTable_Info,%d)\n    storages,storages_error:=make([]%sStorage_Info,%d)\n",c,tw.tables,c,len(tw.fields)-tw.tables+int(tw.fixed_cursors))
        fmt.sbprint(w,"    if tables_error!=nil || storages_error!=nil {\n        delete(tables);delete(storages)\n        return\n    }\n")
        if tw.fixed_cursors {
            fmt.sbprintf(w,"    storages[%d]={{name=\"Event_Cursors\",library=\"world\",type=typeid_of(Test_Cursors),info=type_info_of(Test_Cursors),offset=offset_of(%s,event_cursors)}}\n",len(tw.fields)-tw.tables,tw.name)
        }
        strings.write_string(w,tw.bindings)
        for f,i in tw.fields {
            if i>=tw.tables {
                storage_row(w,i-tw.tables,f.type,f.name,f.offset,f.place,f.game,true)
                continue
            }
            locks:="nil"
            if holder,holds:=slice.linear_search(holders[:],i);holds {
                // A test world holds some of the tables of a game: a lock on one it lacks owns nothing.
                targets:=make([dynamic]Test_Field,context.temp_allocator)
                for key in f.type.locks {
                    for other in tw.fields[:tw.tables] {
                        if other.place==.World && other.type.key==key {append(&targets,other)}
                    }
                }
                locks=fmt.tprintf("locks_%d",i)
                fmt.sbprintf(w,"    %s:=make([]%sLock,%d)\n",locks,c,len(targets))
                for target,li in targets {
                    fmt.sbprintf(w,"    %s[%d]={{int(%s)-int(%s),%d,test_world_lock_names_%s[:],%q}}\n",locks,li,target.offset,f.offset,holder+1,id,target.name)
                }
            }
            table_row(w,i,f.type,f.name,f.offset,f.place,f.game,locks,true)
        }
        for of in ([2]string{"size_of","align_of"}) {
            fmt.sbprintf(w,"    info.%ss={{",of[:len(of)-3])
            for place in core.Place {
                fmt.sbprintf(w,"%s.%v=%s",place==.World?"":",",place,tw.structs[place]!=""?fmt.tprintf("%s(%s)",of,tw.structs[place]):"1")
            }
            fmt.sbprint(w,"}\n")
        }
        fmt.sbprintf(w,"    info.entities,info.revisions=offset_of(%s,entities),offset_of(%s,storage_revisions)\n",tw.name,tw.name)
        fmt.sbprintf(w,"    info.tables,info.storages=tables,storages\n    %sworld_info_index(&info)\n    return info,true\n}}\n\n",c)
    }
    fmt.sbprintf(w,"// The World_Info of a @(test_world) of this package, which says of its tables\n// and storages what that of a game says: test_info_destroy frees it.\ntest_info :: proc(t:^testing.T,$W:typeid,allocator:=context.allocator,loc:=#caller_location) -> (info:%sWorld_Info,ok:bool) {{\n",c)
    for tw,i in worlds {fmt.sbprintf(w,"    %swhen W==%s {{info,ok=test_info_%s(allocator)}}\n",i>0?"else ":"",tw.name,snake(tw.name))}
    fmt.sbprintf(w,"    else {{#panic(\"test_info: W is not a @(test_world) of the tests of %s; mark its struct, at the top of a test file of this package, with @(test_world)\")}}\n",pkg.name)
    fmt.sbprint(w,"    testing.expect(t,ok,\"no memory for the World_Info of a test world\",loc=loc)\n    return\n}\n")
    return strings.to_string(b)
}

// What TEST_WORLDS_FILE gives the tests of a package besides the World_Info
// of each world; C. is core, and N the storages of the world with the most.
@(private="file")
TEST_WORLDS_TEMPLATE :: `
// What a @(test_world) starts with: its entities, the revisions of its
// storages and, in a world test_world_init made, its World_Info.
Test_World :: struct {
    entities:C.Entities,
    storage_revisions:[N]u64,
    made_of:C.World_Info,
}

// Indexes a World_Info again after the test gave it names, records or name
// bits, which its schema holds.
test_info_index :: proc(info:^C.World_Info,allocator:=context.allocator) {
    C.world_schema_destroy(info.schema)
    delete(info.tables_by_type);delete(info.storages_by_type)
    info.schema,info.tables_by_type,info.storages_by_type=nil,nil,nil
    C.world_info_index(info,allocator)
}

test_info_destroy :: proc(info:^C.World_Info,allocator:=context.allocator) {
    C.world_schema_destroy(info.schema)
    delete(info.tables_by_type);delete(info.storages_by_type)
    for table in info.tables {delete(table.locks,allocator)}
    delete(info.tables,allocator);delete(info.storages,allocator)
    info^={}
}

// Makes a world that holds its own World_Info, for a test that needs no
// application: test_world_destroy frees both. False, with the test failed,
// without memory.
test_world_init :: proc(t:^testing.T,w:^$W,allocator:=context.allocator,loc:=#caller_location) -> bool {
    w.made_of=test_info(t,W,allocator,loc) or_return
    if C.world_init(&w.made_of,.World,w,allocator) {return true}
    test_world_destroy(w,allocator)
    return testing.expect(t,false,"no memory for a test world",loc=loc)
}

test_world_destroy :: proc(w:^$W,allocator:=context.allocator) {
    if w.made_of.sizes[.World]==0 {return}
    C.world_destroy(&w.made_of,.World,w)
    test_info_destroy(&w.made_of,allocator)
}

test_world_info :: proc(w:^$W) -> ^C.World_Info {return &w.made_of}

test_world_ref :: proc(w:^$W) -> C.World_Ref {return {data=w,info=&w.made_of,place=.World}}

// The settle of a world test_world_init made: how many tables it came to.
test_world_settle :: proc(w:^$W) -> int {return C.settle(&w.made_of,w,nil)}

test_world_copy :: proc(dst,src:^$W) -> bool {return C.world_copy(&src.made_of,dst,src)}

test_world_swap :: proc(a,b:^$W) {C.world_swap(&a.made_of,a,b)}

test_world_clear :: proc(w:^$W) -> bool {return C.world_clear(&w.made_of,w)}

`

@(private="file")
alias_of :: proc(g:^Generator,path:string) -> string {
    for pkg in g.packages {
        if pkg.path==path {return pkg.alias}
    }
    return ""
}

@(private="file")
count_kind :: proc(g:^Generator,kind:Kind,editor:bool) -> (n:int) {
    for t in g.types {
        if t.kind==kind && (editor || t.place!=.Editor) {n+=1}
    }
    return
}

@(private="file")
is_keyword :: proc(name:string) -> bool {
    switch name {
    case "asm","auto_cast","bit_field","bit_set","break","case","cast","context","continue","defer","distinct","do","dynamic","else","enum","fallthrough","for","foreign","if","import","in","map","matrix","not_in","or_break","or_continue","or_else","or_return","package","proc","return","struct","switch","transmute","typeid","union","using","when","where","world","shared","editor","app","w","s","e":
        return true
    }
    return false
}

// What a component row or a storage starts as: <NAME>_DEFAULT or <name>_default() of its package.
@(private="file")
default_value :: proc(t:^Type) -> (value:string,found:bool) {
    buffer:[512]u8
    constant,maker,_:=core.default_names(t.name,buffer[:])
    switch {
    case constant in t.pkg.names: return ref(t.pkg,constant),true
    case maker in t.pkg.names:    return fmt.aprintf("%s()",ref(t.pkg,maker)),true
    }
    return "",false
}

// What a new row of a record type starts as: <NAME>_DEFAULT or <name>_default() of its package.
@(private="file")
record_default :: proc(r:^Record_Type) -> (value:string,found:bool) {
    return default_value(&Type{name=r.name,pkg=r.pkg})
}

// The default bindings of the members of an enum @(actions): <ENUM>_DEFAULTS or
// <enum>_defaults() of its package, a [E]Action_Bindings.
@(private="file")
actions_defaults_value :: proc(a:^Action_Enum) -> (value:string,found:bool) {
    buffer:[512]u8
    constant,maker,_:=core.default_names(a.name,buffer[:])
    constant,maker=fmt.tprintf("%sS",constant),fmt.tprintf("%ss",maker)
    switch {
    case constant in a.pkg.names: return fmt.aprintf("%s.%s",a.pkg.alias,constant),true
    case maker in a.pkg.names:    return fmt.aprintf("%s.%s()",a.pkg.alias,maker),true
    }
    return "",false
}

// The default of a storage on a GPU: <name>_for_device(device:rhi.Device_Info) of its package; "" without one.
@(private="file")
for_device_value :: proc(t:^Type) -> string {
    buffer:[512]u8
    _,_,maker:=core.default_names(t.name,buffer[:])
    return maker in t.pkg.names?ref(t.pkg,maker):""
}

// The options of the attributes of a declaration: name, or name="value", or name=number.
attributes_read :: proc(attributes:[]^ast.Attribute) -> map[string]string {
    options:=make(map[string]string,context.temp_allocator)
    for attribute in attributes {
        for elem in attribute.elems {
            #partial switch v in elem.derived {
            case ^ast.Ident:
                options[v.name]=""
            case ^ast.Field_Value:
                name:=ident_name(v.field)
                if name=="life" || name=="from" {
                    if name in options {options[name]="<repeated>";continue}
                    options[name]=""
                    if lit,ok:=v.value.derived.(^ast.Basic_Lit);ok && lit.tok.kind==.String {
                        options[name],_,_=strconv.unquote_string(lit.tok.text,context.temp_allocator)
                    }
                    continue
                }
                if lit,is_lit:=v.value.derived.(^ast.Basic_Lit);is_lit {
                    if name=="description" {
                        options[name],_,_=strconv.unquote_string(lit.tok.text,context.temp_allocator)
                    } else {options[name]=strings.trim(lit.tok.text,"\"`")}
                } else if neg,is_unary:=v.value.derived.(^ast.Unary_Expr);is_unary {
                    if lit,inner:=neg.expr.derived.(^ast.Basic_Lit);inner {options[name]=fmt.tprintf("%s%s",neg.op.text,lit.tok.text)}
                } else if ident,is_ident:=v.value.derived.(^ast.Ident);is_ident {
                    options[name]=ident.name
                } else {
                    options[name]=""
                }
            }
        }
    }
    return options
}

// The tag of each field of a struct, and of the structs declared inside it,
// is one std/serial reads (serial.field_tag): a tag that is not one would only
// fail when the type reaches a schema, or leave the field without what it asks.
@(private="file")
field_tags_check :: proc(g:^Generator,file:^ast.File,name:string,value:^ast.Expr) {
    record,is_struct:=value.derived.(^ast.Struct_Type)
    if !is_struct || record.fields==nil {return}
    for field in record.fields.list {
        if field.type!=nil {field_tags_check(g,file,name,field.type)}
        text:=field.tag.text
        if len(text)<2 {continue}
        if text[0]=='`' {
            text=text[1:len(text)-1]
        } else if unquoted,_,unquoted_error:=strconv.unquote_string(text,context.temp_allocator);unquoted_error==nil {
            text=unquoted
        }
        _,problem:=serial.field_tag(text)
        if problem=="" {continue}
        first:=len(field.names)>0?ident_name(field.names[0]):"_"
        append(&g.errors,fmt.aprintf("%s(%d:%d): %s.%s: %s",file.fullpath,field.tag.pos.line,field.tag.pos.column,name,first,problem))
    }
}

// The comment on the line of each field of the struct of a component: what
// component.list and the inspector show of the field.
@(private="file")
field_comments :: proc(fields:^[dynamic]core.Field_Description,value:^ast.Expr) {
    record,is_struct:=value.derived.(^ast.Struct_Type)
    if !is_struct || record.fields==nil {return}
    for field in record.fields.list {
        if field.comment==nil || len(field.comment.list)==0 {continue}
        text:=strings.builder_make()
        for token in field.comment.list {
            line:=strings.trim_space(strings.trim_prefix(token.text,"//"))
            if line=="" {continue}
            if strings.builder_len(text)>0 {strings.write_byte(&text,' ')}
            strings.write_string(&text,line)
        }
        if strings.builder_len(text)==0 {continue}
        for name in field.names {append(fields,core.Field_Description{ident_name(name),strings.to_string(text)})}
    }
}

@(private="file")
Plain_Mode :: enum {Profile,Component,Storage,Managed,Entry,Asset,Row}

@(private="file")
Plain_Visit :: struct {expr:^ast.Expr,mode:Plain_Mode}

// Components may reference entities in the same world. Profiles and game
// records outlive those handles. Unparsed packages are assumed to be plain.
@(private="file")
plain_problem :: proc(g:^Generator,file:^ast.File,pkg:^Package,expr:^ast.Expr,path:string,seen:^map[Plain_Visit]bool,mode:=Plain_Mode.Profile) -> (field,what,fix:string) {
    at_expr:=Plain_Visit{expr,mode}
    if expr==nil || seen[at_expr] {return}
    seen[at_expr]=true
    world:=mode!=.Profile && mode!=.Component
    LIST :: "give it a fixed array ([N]T) and a count"
    POINTER :: "keep the value it points at, or an id of it"
    #partial switch v in expr.derived {
    case ^ast.Dynamic_Array_Type:
        if mode==.Row || mode==.Entry {return path,"a dynamic array ([dynamic]T)","store a range into a flat world pool, or a fixed array with a count"}
        if !world {return path,"a dynamic array ([dynamic]T)",LIST}
        next:=mode==.Managed?Plain_Mode.Entry:mode==.Asset?Plain_Mode.Asset:Plain_Mode.Row
        return plain_problem(g,file,pkg,v.elem,path,seen,next)
    case ^ast.Map_Type:           return path,"a map","give it a fixed array of its pairs and a count"
    case ^ast.Union_Type:         return path,"a union","give it an enum of what it holds and the fields of each"
    case ^ast.Proc_Type: return path,"a procedure pointer",POINTER
    case ^ast.Pointer_Type,^ast.Multi_Pointer_Type:
        if world {return}
        return path,"a pointer",POINTER
    case ^ast.Array_Type:
        if v.len==nil && !world {return path,"a slice",LIST}
        if mode==.Storage || mode==.Managed {return plain_problem(g,file,pkg,v.elem,path,seen,.Row)}
        return plain_problem(g,file,pkg,v.elem,path,seen,mode)
    case ^ast.Distinct_Type: return plain_problem(g,file,pkg,v.type,path,seen,mode)
    case ^ast.Paren_Expr:    return plain_problem(g,file,pkg,v.expr,path,seen,mode)
    case ^ast.Field_Value:   return plain_problem(g,file,pkg,v.value,path,seen,mode)
    case ^ast.Call_Expr:
        // A record handle holds only the table and row ids. Its row is checked separately.
        key:=type_key(g,file,pkg,v.expr)
        if key=="mirai:core.Record" {return}
        element:=mode
        if world && (key=="mirai:core.Queue" || key=="mirai:core.Events" || key=="mirai:core.Pool" || key=="mirai:core.Entity_Map") {element=.Row}
        for arg in v.args {
            if field,what,fix=plain_problem(g,file,pkg,arg,path,seen,element);what!="" {return}
        }
        return plain_problem(g,file,pkg,v.expr,path,seen,mode)
    case ^ast.Struct_Type:
        if v.fields==nil {return}
        // Source assets have their own copy and release hooks. A catalog entry is
        // keyed by Asset_Id and can own pages, but cannot contain entity handles.
        fields:=mode
        if mode==.Entry {
            fields=.Row
            for f in v.fields.list {
                key:=type_key(g,file,pkg,f.type)
                if key=="mirai:core.Entity" || key=="mirai:std/base.Entity" {fields=.Row;break}
                if len(f.names)==1 && ident_name(f.names[0])=="id" && key=="mirai:std/base.Asset_Id" {
                    fields=.Asset
                }
            }
        }
        for f in v.fields.list {
            name:=len(f.names)>0?ident_name(f.names[0]):""
            inner:=path==""?name:fmt.aprintf("%s.%s",path,name)
            if field,what,fix=plain_problem(g,file,pkg,f.type,inner,seen,fields);what!="" {return}
        }
    case ^ast.Ident:
        if !world {switch v.name {
        case "string","cstring":      return path,"a string","make it a [N]u8 that base.text_set writes"
        case "rawptr","any","typeid": return path,"a pointer",POINTER
        }}
        if at,value,found:=type_decl(pkg,v.name);found {return plain_problem(g,at,pkg,value,path,seen,mode)}
    case ^ast.Selector_Expr:
        imported,found:=import_path(g,file,ident_name(v.expr))
        if !found {return}
        if mode==.Asset && v.field.name=="Entity" && (imported=="mirai:std/base" || imported=="mirai:core") {
            return path,"an entity in an asset catalog","keep entity state in a separate flat pool"
        }
        if mode==.Profile && v.field.name=="Entity" && (imported=="mirai:std/base" || imported=="mirai:core") {
            return path,"an Entity, which names nothing in another run","keep the Entity_Id of what it names (core.id_of)"
        }
        for other in g.packages {
            if other.path!=imported {continue}
            if at,value,ok:=type_decl(other,v.field.name);ok {return plain_problem(g,at,other,value,path,seen,mode)}
        }
    }
    return
}

// The value of the constant declaration of a name in a package.
@(private)
type_decl :: proc(pkg:^Package,name:string) -> (file:^ast.File,value:^ast.Expr,found:bool) {
    f,d,ok:=decl_find(pkg,name)
    if !ok {return}
    return f,d.values[0],true
}

@(private)
ident_name :: proc(expr:^ast.Expr) -> string {
    if ident,ok:=expr.derived.(^ast.Ident);ok {return ident.name}
    return ""
}

@(private="file")
expr_text :: proc(file:^ast.File,expr:^ast.Expr) -> string {
    if expr==nil {return ""}
    start,end:=expr.pos.offset,expr.end.offset
    if start<0 || end>len(file.src) || start>=end {return "?"}
    return file.src[start:end]
}

@(private="file")
snake :: proc(name:string) -> string {
    buffer:[256]u8
    return strings.clone(core.snake_name(name,buffer[:]))
}

// A type whose new rows start from a default: the fields its default sets,
// which a literal of it may not leave out.
@(private="file")
Defaulted :: struct {
    name,path:string,
    pkg:^Package,
    default:string,   // NAME_DEFAULT, or name_default()
    decl:string,      // the declaration that builds it, where its own literal goes
    order:[]string,   // its fields in order, for a literal without names
    set:[]string,     // what its default sets; every field for a procedure
}

// What the defaults of the world ask of the code: the defaults of the
// actions of an enum @(actions) are <ENUM>_DEFAULTS or <enum>_defaults()
// beside it, never a field of a component or storage; and a literal of a type
// whose default sets a field (NAME_DEFAULT or name_default()) names that
// field or starts from the default, since a field it leaves out is zero.
@(private="file")
defaults_check :: proc(g:^Generator) {
    defaulted:=make(map[string]^Defaulted,context.temp_allocator)
    add :: proc(g:^Generator,defaulted:^map[string]^Defaulted,name:string,pkg:^Package,file:^ast.File,value:^ast.Expr) {
        record,is_struct:=value.derived.(^ast.Struct_Type)
        if !is_struct || record.fields==nil {return}
        order:=make([dynamic]string,context.temp_allocator)
        for f in record.fields.list {
            for n in f.names {append(&order,ident_name(n))}
            array,is_array:=f.type.derived.(^ast.Array_Type)
            if !is_array || array.len==nil {continue}
            elem:=ident_name(array.elem)
            if selector,is_selector:=array.elem.derived.(^ast.Selector_Expr);is_selector {elem=selector.field.name}
            if elem!="Action_Bindings" {continue}
            enum_name:=ident_name(array.len)
            if selector,is_selector:=array.len.derived.(^ast.Selector_Expr);is_selector {enum_name=selector.field.name}
            // Indexed by an enum @(actions): its defaults. By anything else: bindings held as data.
            of_actions:=false
            for a in g.action_enums {of_actions||=a.name==enum_name}
            if !of_actions {continue}
            buffer:[512]u8
            constant,maker,_:=core.default_names(enum_name,buffer[:])
            append(&g.errors,fmt.aprintf("%s(%d): %s carries the defaults of the actions of %s, and a struct carries no defaults of actions: declare them beside the enum as %s :: proc() -> [%s]Action_Bindings (or a constant %sS), and remove the field",file.fullpath,f.pos.line,name,enum_name,fmt.tprintf("%ss",maker),enum_name,constant))
        }
        d:=new(Defaulted,context.temp_allocator)
        d.name,d.path,d.pkg,d.order=name,pkg.path,pkg,order[:]
        buffer:[512]u8
        constant,maker,_:=core.default_names(name,buffer[:])
        switch {
        case constant in pkg.names:
            d.default,d.decl=strings.clone(constant,context.temp_allocator),strings.clone(constant,context.temp_allocator)
            d.set=order[:]
            // TRANSFORM_DEFAULT :: TRANSFORM_IDENTITY is built where that one is.
            for _ in 0..<8 {
                _,built,found:=type_decl(pkg,d.decl)
                if !found {break}
                if other:=ident_name(built);other!="" {
                    d.decl=strings.clone(other,context.temp_allocator)
                    continue
                }
                if lit,is_lit:=built.derived.(^ast.Comp_Lit);is_lit {d.set=literal_fields(lit,order[:],zero=false)}
                break
            }
        case maker in pkg.names:
            // A maker takes nothing: inspect_default(s,...) of a type Inspect is something else.
            _,built,found:=type_decl(pkg,maker)
            if !found {return}
            made,is_proc:=built.derived.(^ast.Proc_Lit)
            if !is_proc || made.type.params!=nil && len(made.type.params.list)>0 {return}
            d.default,d.decl=fmt.aprintf("%s()",maker,allocator=context.temp_allocator),strings.clone(maker,context.temp_allocator)
            d.set=order[:]
        case:
            return
        }
        if len(d.set)>0 {defaulted[fmt.aprintf("%s.%s",pkg.path,name,allocator=context.temp_allocator)]=d}
    }
    for pkg in g.packages {
        for file in pkg.files {
            for stmt in file.decls {
                decl,is_value:=stmt.derived.(^ast.Value_Decl)
                if !is_value || decl.is_mutable || len(decl.names)!=1 || len(decl.values)!=1 {continue}
                add(g,&defaulted,ident_name(decl.names[0]),pkg,file,decl.values[0])
            }
        }
    }
    if len(defaulted)==0 {return}
    Walk :: struct {
        g:^Generator,
        defaulted:^map[string]^Defaulted,
        pkg:^Package,
        file:^ast.File,
        decl:string,          // the top-level declaration walked
        compared:map[^ast.Node]bool, // literals compared or read a field of, which make no value
    }
    visit :: proc(v:^ast.Visitor,node:^ast.Node) -> ^ast.Visitor {
        if node==nil {return nil}
        w:=(^Walk)(v.data)
        #partial switch n in node.derived {
        case ^ast.Binary_Expr:
            if n.op.kind==.Cmp_Eq || n.op.kind==.Not_Eq {w.compared[unwrapped(n.left)],w.compared[unwrapped(n.right)]=true,true}
        case ^ast.Selector_Expr:
            w.compared[unwrapped(n.expr)]=true
        }
        lit,is_lit:=node.derived.(^ast.Comp_Lit)
        if !is_lit || lit.type==nil || w.compared[node] {return v}
        key,alias:string
        #partial switch type in lit.type.derived {
        case ^ast.Ident:
            key=fmt.tprintf("%s.%s",w.pkg.path,type.name)
        case ^ast.Selector_Expr:
            alias=ident_name(type.expr)
            path,found:=import_path(w.g,w.file,alias)
            if !found {return v}
            key=fmt.tprintf("%s.%s",path,type.field.name)
        case:
            return v
        }
        d,found:=w.defaulted[key]
        if !found || w.pkg==d.pkg && w.decl==d.decl {return v}
        given:=literal_fields(lit,d.order)
        left:=make([dynamic]string,context.temp_allocator)
        for field in d.set {
            if !slice.contains(given,field) {append(&left,field)}
        }
        if len(left)==0 {return v}
        list:=strings.join(left[:],", ",context.temp_allocator)
        default:=alias!=""?fmt.tprintf("%s.%s",alias,d.default):d.default
        append(&w.g.errors,fmt.aprintf("%s(%d:%d): %s{{...}} leaves out %s, which %s sets, and a literal leaves a field out as zero: start from the default (value:=%s, then change fields), or name %s in the literal",w.file.fullpath,lit.pos.line,lit.pos.column,expr_text(w.file,lit.type),list,default,default,len(left)==1?"it":"them"))
        return v
    }
    for pkg in g.packages {
        for file in pkg.files {
            w:=Walk{g=g,defaulted=&defaulted,pkg=pkg,file=file,compared=make(map[^ast.Node]bool,context.temp_allocator)}
            visitor:=ast.Visitor{visit=visit,data=&w}
            for stmt in file.decls {
                w.decl=""
                if decl,is_value:=stmt.derived.(^ast.Value_Decl);is_value && len(decl.names)==1 {w.decl=ident_name(decl.names[0])}
                ast.walk(&visitor,stmt)
            }
        }
    }
}

@(private="file")
unwrapped :: proc(expr:^ast.Expr) -> ^ast.Node {
    e:=expr
    for e!=nil {
        paren,is_paren:=e.derived.(^ast.Paren_Expr)
        if !is_paren {break}
        e=paren.expr
    }
    return e
}

// The assets the code of the project names: its string literals that end in
// the extension of a kind of the engine or of an active plugin, but for text
// that only looks like one ("spawned %s.scene"), and its base.Asset_Id
// literals of two integers. The tests are not read.
@(private="file")
asset_refs_collect :: proc(g:^Generator,p:^project.Project) -> []Asset_Ref {
    extensions:=make(map[string]bool,context.temp_allocator)
    for info in asset.KINDS {extensions[info.extension]=true}
    for index in p.active {
        for &kind in p.plugins[index].manifest.asset_kinds {
            if extension:=base.text_get(kind.extension[:]);extension!="" {extensions[extension]=true}
        }
    }
    Walk :: struct {
        g:^Generator,
        refs:^[dynamic]Asset_Ref,
        file:^ast.File,
        extensions:^map[string]bool,
        shipped:bool,
        spawn:map[^ast.Node]bool,
    }
    visit :: proc(v:^ast.Visitor,node:^ast.Node) -> ^ast.Visitor {
        if node==nil {return nil}
        w:=(^Walk)(v.data)
        if call,ok:=node.derived.(^ast.Call_Expr);ok {
            selector,selected:=call.expr.derived.(^ast.Selector_Expr)
            if !selected || selector.field==nil {return v}
            name:=selector.field.name
            if name!="spawn" && node not_in w.spawn {return v}
            path,imported:=import_path(w.g,w.file,ident_name(selector.expr))
            if !imported {return v}
            if path=="core:fmt" && (name=="tprintf" || name=="aprintf") && len(call.args)>0 {
                w.spawn[unwrapped(call.args[0])]=true
            }
            if path!="mirai:engine/scene" || name!="spawn" {return v}
            for arg,i in call.args {
                value:=arg
                if named,has:=arg.derived.(^ast.Field_Value);has {
                    name:=ident_name(named.field)
                    if name!="path" && name!="prefab" {continue}
                    value=named.value
                } else if i!=1 {continue}
                w.spawn[unwrapped(value)]=true
            }
            return v
        }
        spawn:=node in w.spawn
        if comp,is_comp:=node.derived.(^ast.Comp_Lit);is_comp {
            if id,is_id:=asset_id_literal(w.g,w.file,comp);is_id {
                append(w.refs,Asset_Ref{id=id,spawn=spawn,file=slashes(w.file.fullpath,context.allocator),line=comp.pos.line,column=comp.pos.column,shipped=w.shipped})
            }
            return v
        }
        lit,is_lit:=node.derived.(^ast.Basic_Lit)
        if !is_lit || lit.tok.kind!=.String || len(lit.tok.text)<2 {return v}
        path:=lit.tok.text[1:len(lit.tok.text)-1]
        dot:=strings.last_index_byte(path,'.')
        slash:=strings.last_index_byte(path,'/')
        if !spawn {
            if dot<=slash+1 || !w.extensions[path[dot:]] || strings.contains_any(path,"{}:\\\n") {return v}
            if percent:=strings.index_byte(path,'%');percent>0 && path[percent-1]==' ' && slash<0 {return v}
        }
        append(w.refs,Asset_Ref{path=path,spawn=spawn,file=slashes(w.file.fullpath,context.allocator),line=lit.pos.line,column=lit.pos.column,shipped=w.shipped})
        return v
    }
    refs:=make([dynamic]Asset_Ref)
    spawn:=make(map[^ast.Node]bool,context.temp_allocator)
    for pkg in g.packages {
        if !strings.has_prefix(pkg.path,"project:") {continue}
        shipped:=!pkg.editor && (pkg.plugin<0 || !p.plugins[pkg.plugin].manifest.development)
        for file in pkg.files {
            w:=Walk{g,&refs,file,&extensions,shipped,spawn}
            visitor:=ast.Visitor{visit=visit,data=&w}
            for stmt in file.decls {ast.walk(&visitor,stmt)}
        }
    }
    return refs[:]
}

// The id a literal base.Asset_Id{a,b} writes, whatever the file names
// mirai:std/base: a and b integers that fit in 64 bits, not both zero. Any
// other literal writes none.
@(private="file")
asset_id_literal :: proc(g:^Generator,file:^ast.File,lit:^ast.Comp_Lit) -> (id:base.Asset_Id,ok:bool) {
    if lit.type==nil || len(lit.elems)!=2 {return}
    selector,is_selector:=lit.type.derived.(^ast.Selector_Expr)
    if !is_selector || selector.field==nil || selector.field.name!="Asset_Id" {return}
    if path,found:=import_path(g,file,ident_name(selector.expr));!found || path!="mirai:std/base" {return}
    for elem,i in lit.elems {
        number,is_number:=elem.derived.(^ast.Basic_Lit)
        if !is_number || number.tok.kind!=.Integer {return}
        id[i]=strconv.parse_u64(number.tok.text) or_return
    }
    return id,id!={}
}

// A format path cooks everything below the last complete directory before
// the first substitution. An empty prefix cannot bound the cook.
@(private)
asset_cook_root :: proc(path:string) -> string {
    percent:=strings.index_byte(path,'%')
    if percent<0 {return path}
    return path[:strings.last_index_byte(path[:percent],'/')+1]
}

// Of the paths of assets the code writes, those that name no asset of the
// folders (project.asset_folders: the project's first, then those of its
// plugins), each said where it is written, with the path
// of the asset of that name when there is one. Prefabs must exist even if
// the project has no assets folder. In allocator.
asset_refs_check :: proc(folders:[]project.Asset_Folder,refs:[]Asset_Ref,allocator:=context.allocator) -> []string {
    if len(refs)==0 {return nil}
    registry:asset.Registry
    errors:=make([dynamic]string,allocator)
    available:=len(folders)>0 && folders[0].prefix==""
    defer if available {asset.registry_destroy(&registry)}
    if available {
        asset.registry_init(&registry,folders[0].path,"",context.temp_allocator)
        for folder in folders[1:] {asset.registry_mount(&registry,folder.path,folder.prefix)}
        if error:=asset.registry_scan(&registry);error!=.None {
            append(&errors,fmt.aprintf("%s: cannot check asset paths: %s",folders[0].path,asset.error_text(error),allocator=allocator))
            return errors[:]
        }
    }
    for ref in refs {
        if ref.id!={} && !ref.spawn {continue}
        prefab:=ref.id!={} || strings.has_suffix(ref.path,asset.PREFAB_EXTENSION)
        if ref.spawn && !prefab {
            append(&errors,fmt.aprintf("%s(%d:%d): scene.spawn requires a .prefab path, got %q",ref.file,ref.line,ref.column,ref.path,allocator=allocator))
            continue
        }
        if root:=asset_cook_root(ref.path);root!=ref.path {
            if root=="" || root=="/" {
                append(&errors,fmt.aprintf("%s(%d:%d): %q needs a static folder before the first %% so the cook can include it, e.g. pets/%%s.prefab",ref.file,ref.line,ref.column,ref.path,allocator=allocator))
                continue
            }
            match:^asset.Registry_File
            for &file in registry.files {
                if file.state!=.Asset || !strings.has_prefix(file.path,root) {continue}
                if prefab && !asset.registry_prefab(&file) {continue}
                match=&file
                if !prefab || file.kind_version==asset.SCENE_VERSION {break}
            }
            if match==nil {
                append(&errors,fmt.aprintf("%s(%d:%d): %q needs a %s under %q to cook",ref.file,ref.line,ref.column,ref.path,".prefab" if prefab else "project asset",root,allocator=allocator))
            } else if prefab && match.kind_version!=asset.SCENE_VERSION {
                append(&errors,fmt.aprintf("%s(%d:%d): %q: %s",ref.file,ref.line,ref.column,
                    ref.path,asset.registry_version_problem(match),allocator=allocator))
            }
            continue
        }
        file:^asset.Registry_File
        if ref.id!={} {file,_=asset.registry_find(&registry,ref.id)}
        else {file,_=asset.registry_find_path(&registry,ref.path)}
        if file!=nil || ref.id!={} {
            if !prefab {continue}
            why:string
            if file==nil || !asset.registry_prefab(file) {
                why="scene.spawn requires the id of an existing .prefab" if ref.id!={} else
                    fmt.tprintf("%q is not a valid .prefab",ref.path)
            } else {why=asset.registry_version_problem(file)}
            if why!="" {
                append(&errors,fmt.aprintf("%s(%d:%d): %s",ref.file,ref.line,ref.column,why,
                                          allocator=allocator))
            }
            continue
        }
        if !available && !prefab {continue}
        name:=ref.path[strings.last_index_byte(ref.path,'/')+1:]
        like:=""
        for file in registry.files {
            if file.path==name || strings.has_suffix(file.path,name) && file.path[len(file.path)-len(name)-1]=='/' {like=file.path;break}
        }
        hint:=like!=""?fmt.tprintf("; the asset of that name is %q",like):""
        append(&errors,fmt.aprintf("%s(%d:%d): %q names no asset of the project or of its plugins%s: write the path of the asset from the assets folder, or create or import it",ref.file,ref.line,ref.column,ref.path,hint,allocator=allocator))
    }
    return errors[:]
}

// asset_refs_check of every path of an asset the code of the project writes,
// reading its packages alone: what a build that finds its library current
// still checks. In allocator.
asset_paths_check :: proc(p:^project.Project,allocator:=context.allocator,parsed:^Parsed=nil) -> []string {
    context.allocator=context.temp_allocator
    g:Generator
    g.parsed=parsed
    packages_find(&g,p)
    for pkg in g.packages {
        if strings.has_prefix(pkg.path,"project:") {package_sources(&g,pkg,false)}
    }
    return asset_refs_check(project.asset_folders(p),asset_refs_collect(&g,p),allocator)
}

// The fields a literal of a struct whose fields are order names: those it
// names, or the first ones when it gives values without names; without zero,
// only those it gives a value other than zero.
@(private="file")
literal_fields :: proc(lit:^ast.Comp_Lit,order:[]string,zero:=true) -> []string {
    given:=make([dynamic]string,context.temp_allocator)
    for elem,i in lit.elems {
        name,value:=i<len(order)?order[i]:"",elem
        if field,named:=elem.derived.(^ast.Field_Value);named {name,value=ident_name(field.field),field.value}
        if name!="" && (zero || !zero_literal(value)) {append(&given,name)}
    }
    return given[:]
}

// 0, false, nil, {} or a literal of only those.
@(private="file")
zero_literal :: proc(expr:^ast.Expr) -> bool {
    #partial switch v in expr.derived {
    case ^ast.Basic_Lit:
        value,ok:=strconv.parse_f64(v.tok.text)
        return ok && value==0
    case ^ast.Ident:
        return v.name=="false" || v.name=="nil"
    case ^ast.Comp_Lit:
        for elem in v.elems {
            inner:=elem
            if field,named:=elem.derived.(^ast.Field_Value);named {inner=field.value}
            if !zero_literal(inner) {return false}
        }
        return true
    }
    return false
}
