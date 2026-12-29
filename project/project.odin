package project

import "base:runtime"
import "core:os"
import "core:slice"
import "core:strings"
import "mirai:std/base"

// The standard layout of a project. A plugin has the same shape below its
// own folder: plugin.mirai, runtime/, editor/, shaders/ and assets/.
Folder :: enum u8 {
    Assets,    // assets, with the art sources they are imported from and their import options
    Game,      // the runtime module of the project
    Editor,    // its engine-time module
    Plugins,
    Shaders,
    Panels,    // interfaces of the editor made for the project (engine-time)
    Generated, // module roots, libraries and caches: never edited, never versioned
}
FOLDER_NAMES :: [Folder]string{
    .Assets="assets",.Game="game",.Editor="editor",
    .Plugins="plugins",.Shaders="shaders",.Panels="panels",.Generated=".mirai",
}
PART_NAMES :: [Plugin_Part]string{.Runtime="runtime",.Editor="editor",.Shaders="shaders",.Assets="assets",.Recipes="recipes",.Cook="cook"}

// Of the images, the sounds and the fonts a project imports, in lower case.
IMAGE_EXTENSIONS :: [?]string{".png",".jpg",".jpeg",".tga",".bmp",".gif",".psd",".hdr",".exr"}
SOUND_EXTENSIONS :: [?]string{".wav",".ogg"}
FONT_EXTENSIONS :: [?]string{".ttf",".otf",".ttc"}

// What build.compression names besides the default, MDC4.
COMPRESSION_NONE :: "none"

// Under the generated folder, beside the libraries of the project: the libraries of the engine's plugins it links.
PLUGIN_LIBRARIES :: "plugins/lib"
// Under the generated folder: what the machine that edits a project made from
// it and keeps so as not to make it again. Deleting them costs only time.
CACHE_FOLDER :: "cache"
REGISTRY_CACHE :: "registry"   // in it: what the registry of the assets saw
ANIMATION_CACHE :: "animations" // in it: compressed .anim libraries, by asset and inputs
COLLISION_CACHE :: "collision"  // in it: the convex pieces of meshes, by their content
FAR_CACHE :: "far"             // in it: the far meshes of scenes the editor made, by what they are made of (asset.far_key)
FAR_PREFIX :: "mirai-far"      // where the registry of a project that is not cooked mounts the far cache
CAPACITY_CACHE :: "capacities" // a file: what the lists of the renderer asked for in each scene (host/capacities.odin); a game ships the one of its project
PIPELINE_KEYS_CACHE :: "pipelines.keys" // a file: the GPU pipelines the runs of the project bound, which the renderer starts with (host/pipeline_keys.odin); a game ships the one of its project
RENDER_FEATURES_FILE :: "render_features" // a file of a shipped game, beside its manifest: the optional features of the renderer its assets draw (render/abi render_features_text), which it starts with
THUMBNAIL_FOLDER :: "thumbs"   // beside it: the views of scenes the editor took

Plugin :: struct {
    manifest:Plugin_Manifest,
    origin:Origin,
    folder:string, // absolute, with forward slashes
}

// A project as found on disk. Everything it points to is owned by it.
Project :: struct {
    allocator:runtime.Allocator,
    root:string,        // absolute, with forward slashes and no trailing one
    engine_root:string, // same; empty when there is no engine checkout
    manifest:Manifest,
    plugins:[]Plugin,   // every plugin found: the ones of the project, then the ones of the engine, each sorted by name
    active:[]int,       // into plugins: selected plugins and those they activate, dependencies first
}

// Opens the project and orders its active plugins. An engine build may also select
// every engine plugin with any of the requested parts.
open :: proc(
    root:string,engine_root:="",allocator:=context.allocator,engine_plugin_parts:Plugin_Parts={},
) -> (p:Project,error:Error) {
    p.allocator=allocator
    p.root=path_absolute(root,allocator)
    if engine_root!="" {p.engine_root=path_absolute(engine_root,allocator)}
    defer if error.code!=.None {close(&p)}
    manifest,read_error:=manifest_read(path(p.root,PROJECT_FILE,allocator=context.temp_allocator))
    p.manifest=manifest;error=read_error
    if error.code!=.None {return}
    names:=FOLDER_NAMES
    found:=make([dynamic]Plugin,allocator)
    defer if error.code!=.None {
        for plugin in found {delete(plugin.folder,allocator)}
        delete(found)
    }
    if error=plugins_discover(path(p.root,names[.Plugins],allocator=context.temp_allocator),.Project,&found,allocator);error.code!=.None {return}
    if p.engine_root!="" {
        if error=plugins_discover(path(p.engine_root,names[.Plugins],allocator=context.temp_allocator),.Engine,&found,allocator);error.code!=.None {return}
    }
    for &plugin,i in found {
        for &other in found[:i] {
            if other.manifest.name==plugin.manifest.name {
                error=error_about(.Plugin_Repeated,base.text_get(plugin.manifest.name[:]))
                return
            }
        }
    }
    wanted:=make([dynamic]string,context.temp_allocator)
    for &name in p.manifest.plugins {
        text:=base.text_get(name[:])
        if text=="" {continue}
        append(&wanted,text)
    }
    if engine_plugin_parts!={} {
        for &plugin in found {
            if plugin.origin!=.Engine || plugin.manifest.automatic ||
                plugin.manifest.parts & engine_plugin_parts=={} {continue}
            append(&wanted,base.text_get(plugin.manifest.name[:]))
        }
    }
    if compression:=base.text_get(p.manifest.build.compression[:]);compression!="" && compression!=COMPRESSION_NONE {
        error=error_about(.Compression_Invalid,compression)
        return
    }
    if p.active,error=plugins_order(found[:],wanted[:],allocator);error.code!=.None {return}
    shrink(&found)
    p.plugins=found[:]
    return
}

close :: proc(p:^Project) {
    for plugin in p.plugins {delete(plugin.folder,p.allocator)}
    delete(p.plugins,p.allocator)
    delete(p.active,p.allocator)
    delete(p.root,p.allocator)
    delete(p.engine_root,p.allocator)
    p^={}
}

plugin_find :: proc(plugins:[]Plugin,name:string) -> (index:int,found:bool) {
    for &plugin,i in plugins {
        if base.text_get(plugin.manifest.name[:])==name {return i,true}
    }
    return -1,false
}

// The plugin an import path names: plugins:<name>/...,
// project:plugins/<name>/... or, for a companion,
// project:plugins/<plugin>/plugins/<name>/...; empty for another collection.
import_plugin :: proc(path:string) -> string {
    rest:string
    switch {
    case strings.has_prefix(path,"plugins:"):         rest=path[len("plugins:"):]
    case strings.has_prefix(path,"project:plugins/"):
        rest=path[len("project:plugins/"):]
        if slash:=strings.index_byte(rest,'/');slash>=0 && strings.has_prefix(rest[slash+1:],PLUGIN_COMPANIONS+"/") {rest=rest[slash+len(PLUGIN_COMPANIONS)+2:]}
    case: return ""
    }
    if slash:=strings.index_byte(rest,'/');slash>=0 {rest=rest[:slash]}
    return rest
}

// Whether the code of plugins[from] may import the plugin named name: itself,
// a dependency or one of theirs; its tests also a test dependency and theirs.
plugin_reaches :: proc(plugins:[]Plugin,from:int,name:string,tests:bool) -> bool {
    seen,err:=make([]bool,len(plugins),context.temp_allocator)
    if err!=nil || from<0 || from>=len(plugins) {return false}
    if plugin_mark(plugins,from,seen,name) {return true}
    if !tests {return false}
    for &entry in plugins[from].manifest.test_dependencies {
        dependency:=base.text_get(entry[:])
        if dependency=="" {continue}
        index,_:=plugin_find(plugins,dependency)
        if plugin_mark(plugins,index,seen,name) {return true}
    }
    return false
}

// Mark the plugin and all its dependencies in a mask indexed by discovery order.
// With a target, stop as soon as it is reached.
plugin_mark :: proc(plugins:[]Plugin,from:int,seen:[]bool,target:="") -> bool {
    if from<0 || from>=len(plugins) || len(seen)!=len(plugins) || seen[from] {return false}
    seen[from]=true
    m:=&plugins[from].manifest
    if target!="" && base.text_get(m.name[:])==target {return true}
    for &entry in m.dependencies {
        dependency:=base.text_get(entry[:])
        if dependency=="" {continue}
        index,_:=plugin_find(plugins,dependency)
        if plugin_mark(plugins,index,seen,target) {return true}
    }
    return false
}

// Appends the plugins of a plugins/ folder, sorted by name: every folder in
// it that has a plugin.mirai and, after a plugin of the project, its
// companions. A folder that does not exist has none. A manifest has to carry
// the name of its folder and declare exactly the parts whose folders exist.
plugins_discover :: proc(folder:string,origin:Origin,out:^[dynamic]Plugin,allocator:=context.allocator) -> Error {
    return plugins_discover_in(folder,origin,origin==.Project,out,allocator)
}

@(private)
plugins_discover_in :: proc(folder:string,origin:Origin,companions:bool,out:^[dynamic]Plugin,allocator:=context.allocator) -> (result:Error) {
    if !base.is_folder(folder) {return}
    entries,read_error:=base.source_list(folder,context.temp_allocator)
    if read_error!=nil {return}
    slice.sort_by(entries,proc(a,b:base.Folder_Entry) -> bool {return a.name<b.name})
    part_names:=PART_NAMES
    for entry in entries {
        if entry.kind!=.Folder {continue}
        manifest_path:=path(folder,entry.name,PLUGIN_FILE,allocator=context.temp_allocator)
        if !base.is_file(manifest_path) {continue}
        manifest,error:=plugin_read(manifest_path)
        if error.code==.None && base.text_get(manifest.name[:])!=entry.name {
            error=error_about(.Folder_Mismatch,base.text_get(manifest.name[:]))
        }
        for part in Plugin_Part {
            if error.code!=.None {break}
            exists:=base.is_folder(path(folder,entry.name,part_names[part],allocator=context.temp_allocator))
            if exists!=(part in manifest.parts) {error=error_about(exists?.Part_Undeclared:.Part_Missing,part_names[part])}
        }
        if error.code!=.None {
            base.text_set(error.plugin[:],entry.name)
            error.origin=origin
            return error
        }
        append(out,Plugin{manifest,origin,path(folder,entry.name,allocator=allocator)})
        if companions {
            if error:=plugins_discover_in(path(folder,entry.name,PLUGIN_COMPANIONS,allocator=context.temp_allocator),origin,false,out,allocator);error.code!=.None {return error}
        }
    }
    return
}

// Opening and editing a project use the same order and engine requirements.
// An automatic plugin joins as soon as all its dependencies are active.
plugins_order :: proc(plugins:[]Plugin,wanted:[]string,allocator:=context.allocator) -> (order:[]int,error:Error) {
    Visit :: enum u8 {None,Open,Done}
    Walk :: struct {plugins:[]Plugin,state:[]Visit,order:[dynamic]int}
    visit :: proc(walk:^Walk,index:int) -> (result:Error) {
        if walk.state[index]==.Done {return}
        walk.state[index]=.Open
        plugin:=&walk.plugins[index]
        for &entry in plugin.manifest.dependencies {
            name:=base.text_get(entry[:])
            if name=="" {continue}
            dependency,found:=plugin_find(walk.plugins,name)
            error:Error
            switch {
            case !found:                            error=error_about(.Dependency_Missing,name)
            case walk.state[dependency]==.Open:     error=error_about(.Dependency_Cycle,name)
            case:
                if error=visit(walk,dependency);error.code!=.None {return error}
                continue
            }
            error.plugin,error.origin=plugin.manifest.name,plugin.origin
            return error
        }
        walk.state[index]=.Done
        append(&walk.order,index)
        return
    }
    listed,allocation:=make([dynamic]int,0,len(plugins),allocator)
    if allocation!=nil {return nil,{code=.Out_Of_Memory}}
    state,failed:=make([]Visit,len(plugins),context.temp_allocator)
    if failed!=nil {delete(listed);return nil,{code=.Out_Of_Memory}}
    walk:=Walk{plugins,state,listed}
    defer if error.code!=.None {delete(walk.order)}
    for name in wanted {
        index,found:=plugin_find(plugins,name)
        if !found {error=error_about(.Plugin_Missing,name)}
        else if plugins[index].manifest.automatic {error=error_about(.Automatic_Named,name)}
        else {error=visit(&walk,index)}
        if error.code!=.None {return}
    }
    // No second walk is needed. An integration can complete the inputs of another.
    for added:=true;added; {
        added=false
        candidates: for &plugin,i in plugins {
            if !plugin.manifest.automatic || state[i]==.Done {continue}
            for &entry in plugin.manifest.dependencies {
                name:=base.text_get(entry[:])
                if name=="" {continue}
                index,found:=plugin_find(plugins,name)
                if !found || state[index]!=.Done {continue candidates}
            }
            state[i]=.Done
            append(&walk.order,i)
            added=true
        }
    }
    for i in walk.order {
        plugin:=&plugins[i]
        if error=plugin_engine_check(&plugin.manifest);error.code!=.None {
            error.plugin,error.origin=plugin.manifest.name,plugin.origin
            return
        }
    }
    return walk.order[:],{}
}

// The parts joined with forward slashes, the only separator the manifests,
// the generated sources and the compiler share on every system.
path :: proc(parts:..string,allocator:=context.allocator) -> string {
    b:=strings.builder_make(allocator)
    for part in parts {
        if part=="" {continue}
        if strings.builder_len(b)>0 && !strings.has_suffix(strings.to_string(b),"/") {strings.write_byte(&b,'/')}
        strings.write_string(&b,part)
    }
    return strings.to_string(b)
}

EXECUTABLE_SUFFIX :: ".exe" when ODIN_OS==.Windows else ""
when ODIN_OS==.Windows {
    LIBRARY_PREFIX :: ""
    LIBRARY_SUFFIX :: ".dll"
} else when ODIN_OS==.Darwin {
    LIBRARY_PREFIX :: "lib"
    LIBRARY_SUFFIX :: ".dylib"
} else {
    LIBRARY_PREFIX :: "lib"
    LIBRARY_SUFFIX :: ".so"
}

// The file of a dynamic library on this system: mirai-engine.dll,
// libmirai-engine.so. "" without memory for it.
library_file :: proc(name:string,allocator:=context.allocator) -> string {
    file,error:=strings.concatenate({LIBRARY_PREFIX,name,LIBRARY_SUFFIX},allocator)
    if error!=nil {return ""}
    return file
}

// What each package of a library built to be taken in place (a dev library of
// the engine, a library of a plugin) exports, after its link name
// (mirai.core.__slots, plugins.physics.runtime.__slots): the table its
// exports call through, and the hash of what its slots are.
LIBRARY_SLOTS :: ".__slots"
Library_Slots :: #type proc "contextless" () -> (slots:[]rawptr,key:u64)

// What a library of a plugin exports to say which build of it it is: the hash
// of what its objects were compiled from.
LIBRARY_BUILD :: "mirai.__build"
Library_Build :: #type proc "contextless" () -> u64

// A library of the project, in .mirai: editor, which the editor loads, or
// play, which the player loads.
project_library :: proc(root,name:string,allocator:=context.allocator) -> string {
    return path(folder_path(root,.Generated,context.temp_allocator),library_file(name,context.temp_allocator),allocator=allocator)
}

// Under a project, the one mirai import makes of its engine plugins alone: its editor library has
// the prefab decorators and the types a model is written with, and none of the code of the project,
// which may not compile until its assets are imported. While its manifest is there the import loads
// that library.
import_project :: proc(root:string,allocator:=context.allocator) -> string {
    return path(folder_path(root,.Generated,context.temp_allocator),"import",allocator=allocator)
}

// Beside a library of the project (.mirai/editor.plugins), the libraries of
// plugins its last build linked, a line each: the file, the build
// (LIBRARY_BUILD) in hex, the collection and the packages, separated by
// spaces. "" without memory for it.
library_plugins_file :: proc(library:string,allocator:=context.allocator) -> string {
    cut:=strings.last_index_byte(library,'/')+1
    name:=strings.trim_suffix(strings.trim_prefix(library[cut:],LIBRARY_PREFIX),LIBRARY_SUFFIX)
    file,error:=strings.concatenate({library[:cut],name,".plugins"},allocator)
    if error!=nil {return ""}
    return file
}

// A file or folder of the caches of a project, under its generated folder.
cache_path :: proc(root:string,parts:..string,allocator:=context.allocator) -> string {
    b:=strings.builder_make(allocator)
    strings.write_string(&b,path(folder_path(root,.Generated,context.temp_allocator),CACHE_FOLDER,allocator=context.temp_allocator))
    for part in parts {
        if part=="" {continue}
        strings.write_byte(&b,'/')
        strings.write_string(&b,part)
    }
    return strings.to_string(b)
}

folder_path :: proc(root:string,folder:Folder,allocator:=context.allocator) -> string {
    names:=FOLDER_NAMES
    return path(root,names[folder],allocator=allocator)
}

// The start scene the manifest of the project at root names, relative to
// its assets folder. Empty when it names none or cannot be read.
start_scene :: proc(root:string,allocator:=context.allocator) -> string {
    m,error:=manifest_read(path(root,PROJECT_FILE,allocator=context.temp_allocator))
    if error.code!=.None {return ""}
    scene,scene_error:=strings.clone(base.text_get(m.start_scene[:]),allocator)
    if scene_error!=nil {return ""}
    return scene
}

// Whether two paths written from the same folder name the same file: without
// case on Windows and macOS, whose file systems fold it, with either slash on
// Windows, and with or without a slash at the end.
path_same :: proc(a,b:string) -> bool {
    SEPARATORS :: "/\\" when ODIN_OS==.Windows else "/"
    a,b:=strings.trim_right(a,SEPARATORS),strings.trim_right(b,SEPARATORS)
    for {
        i,j:=strings.index_any(a,SEPARATORS),strings.index_any(b,SEPARATORS)
        if (i<0)!=(j<0) {return false}
        x,y:=a[:i] if i>=0 else a,b[:j] if j>=0 else b
        when ODIN_OS==.Windows || ODIN_OS==.Darwin {
            if !strings.equal_fold(x,y) {return false}
        } else {
            if x!=y {return false}
        }
        if i<0 {return true}
        a,b=a[i+1:],b[j+1:]
    }
}

// Absolute, with forward slashes and no trailing one. "" without memory for it.
path_absolute :: proc(location:string,allocator:=context.allocator) -> string {
    absolute,error:=os.get_absolute_path(location,context.temp_allocator)
    if error!=nil {
        // What does not exist yet has no real path on Linux and macOS: it is resolved by name.
        absolute=location
        if working,working_error:=os.get_working_directory(context.temp_allocator);working_error==nil && !os.is_absolute_path(location) {
            absolute=strings.concatenate({working,"/",location},context.temp_allocator)
        }
        absolute,_=os.clean_path(absolute,context.temp_allocator)
    }
    result,_:=strings.replace_all(absolute,"\\","/",context.temp_allocator)
    for len(result)>1 && result[len(result)-1]=='/' {result=result[:len(result)-1]}
    copy,copy_error:=strings.clone(result,allocator)
    if copy_error!=nil {return ""}
    return copy
}

// The folders of the recipes Create and the preset of a document place: that
// of the engine, then the one of each active plugin that declares the part,
// in the order of p.active. A recipe is a scene of one entity, which is
// copied where it is placed; the name of its file is its name.
recipe_folders :: proc(p:^Project,allocator:=context.allocator) -> []string {
    folders:=make([dynamic]string,allocator)
    parts:=PART_NAMES
    if p.engine_root!="" {append(&folders,path(p.engine_root,parts[.Recipes],allocator=allocator))}
    for index in p.active {
        plugin:=&p.plugins[index]
        if .Recipes in plugin.manifest.parts {append(&folders,path(plugin.folder,parts[.Recipes],allocator=allocator))}
    }
    return folders[:]
}

// A folder of assets of a project, and the path its files have among the
// assets: "" for the ones of the project, plugins/<name> for those of a plugin.
Asset_Folder :: struct {path,prefix:string}

// The assets folder of the project, when it has one, and the one of each
// active plugin that declares the part, in the order of p.active.
asset_folders :: proc(p:^Project,allocator:=context.allocator) -> []Asset_Folder {
    folders:=make([dynamic]Asset_Folder,allocator)
    names:=FOLDER_NAMES
    parts:=PART_NAMES
    if own:=folder_path(p.root,.Assets,allocator);base.is_folder(own) {append(&folders,Asset_Folder{own,""})}
    for index in p.active {
        plugin:=&p.plugins[index]
        if .Assets not_in plugin.manifest.parts {continue}
        append(&folders,Asset_Folder{
            path(plugin.folder,parts[.Assets],allocator=allocator),
            path(names[.Plugins],base.text_get(plugin.manifest.name[:]),allocator=allocator),
        })
    }
    return folders[:]
}

