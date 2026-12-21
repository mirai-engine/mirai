package editor

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:mem"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "mirai:cook/author"
import "mirai:cook/build"
import "mirai:core"
import "mirai:editor/api"
import "mirai:editor/history"
import "mirai:host"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/serial"

// Register the editor's methods without a window, GPU or port. A failed build
// must never load a stale library and present its methods as the current game.
describe_command :: proc(args:[]string,output,errors:io.Writer) -> int {
    USAGE :: "Usage: describe --project P --engine E [--sources] --params <JSON>"
    root,engine,params:string
    sources:=false
    for at:=0;at<len(args);at+=1 {
        switch {
        case args[at]=="--project" && at+1<len(args): root=args[at+1];at+=1
        case args[at]=="--engine" && at+1<len(args):  engine=args[at+1];at+=1
        case args[at]=="--params" && at+1<len(args):  params=args[at+1];at+=1
        case args[at]=="--sources":                   sources=true
        case:
            fmt.wprintfln(errors,"describe: unexpected or incomplete argument %q\n%s",args[at],USAGE)
            return 2
        }
    }
    if root=="" || engine=="" || params=="" {
        fmt.wprintln(errors,USAGE)
        return 2
    }
    root=project.path_absolute(root,context.temp_allocator)
    library:host.Project_Library
    if !sources {
        path:=project.project_library(root,"editor",context.temp_allocator)
        loaded:host.Library_Error
        library,loaded=host.project_library_load(path)
        if loaded!=.None {
            fmt.wprintln(errors,host.library_error_text(loaded,path))
            sources=true
        }
    }
    defer if !sources {host.project_library_unload(&library)}
    edits:history.Edits
    info:=&library.info
    s:=Session{info=info,edits=&edits,project_root=root,
               engine_root=project.path_absolute(engine,context.temp_allocator),has_project=true}
    local:Api
    if sources {
        fmt.wprintln(errors,"describe: project library unavailable. Showing editor methods and "+
                            "source declarations. Plugin and game methods may be missing.")
        s.api=&local
    } else {
        world,allocated:=mem.alloc(info.sizes[.Editor],max(info.aligns[.Editor],1))
        if allocated!=nil {return 1}
        s.editor_world=world
    }
    defer if s.editor_world!=nil {
        core.world_destroy(info,.Editor,s.editor_world)
        mem.free(s.editor_world)
    }
    if !sources && !core.world_init(info,.Editor,s.editor_world,context.allocator) {
        fmt.wprintln(errors,"describe: out of memory for the editor world")
        return 1
    }
    opened,problem:=api_open(&s,0,true,listen=false)
    if opened!=.None {
        fmt.wprintfln(errors,"describe: the methods could not be registered: %s",problem)
        return 1
    }
    defer api_close(&s)
    st:=api_state(&s)
    st.poll_temp=context.temp_allocator
    out:serial.Writer
    serial.writer_init(&out,1<<20,context.temp_allocator)
    err,ok:=api.method_execute(&st.server,api.method_find(&st.server,"engine.describe"),params,&out)
    if !ok {
        fmt.wprintln(errors,api.error_text(err,context.temp_allocator))
        return 1
    }
    fmt.wprintln(output,string(serial.writer_bytes(&out)))
    return 0
}

@(private)
describe_search :: proc(server:^api.Server,query:string,allocator:runtime.Allocator) -> string {
    s:=(^Session)(server.user)
    if s==nil || !s.has_project {return ""}
    arena:virtual.Arena
    if virtual.arena_init_growing(&arena)!=nil {return ""}
    defer virtual.arena_destroy(&arena)
    context.temp_allocator=virtual.arena_allocator(&arena)
    context.allocator=context.temp_allocator
    b:=strings.builder_make(allocator)
    words:=strings.fields(strings.to_lower(query,context.temp_allocator),context.temp_allocator)
    says :: proc(words:[]string,texts:..string) -> bool {
        for text in texts {
            lower:=strings.to_lower(text,context.temp_allocator)
            for word in words {
                if strings.contains(lower,word) {return true}
            }
        }
        return false
    }
    section :: proc(b:^strings.Builder,title:string,lines:[]string) {
        if len(lines)==0 {return}
        fmt.sbprintfln(b,"%s:",title)
        for line in lines {fmt.sbprintfln(b,"  %s",line)}
    }
    info:=s.info
    components:=make([dynamic]string,context.temp_allocator)
    for &t in info.tables {
        if says(words,t.name,t.description) {append(&components,t.description!="" ? fmt.tprintf("%s (%s): %s",t.name,t.library,t.description) : fmt.tprintf("%s (%s)",t.name,t.library))}
    }
    section(&b,"components (component.list gives their fields as scene.write takes them)",components[:])
    records:=make([dynamic]string,context.temp_allocator)
    for &r in info.records {
        if says(words,r.name,r.library) {append(&records,fmt.tprintf("%s (%s): mirai records read, a content tool's records_write",r.name,r.library))}
    }
    section(&b,"record types",records[:])
    names:=make([dynamic]string,context.temp_allocator)
    actions:=make([dynamic]string,context.temp_allocator)
    for &n in info.names {
        named:=core.named_type_of(info,n.type)
        type:=named.name if named!=nil else ""
        if !says(words,n.name,type) {continue}
        if named!=nil && named.actions {append(&actions,fmt.tprintf("%s (%s of %s)",n.name,type,n.library))} else {append(&names,fmt.tprintf("%s (%s of %s)",n.name,type,n.library))}
    }
    section(&b,"named values",names[:])
    section(&b,"input actions",actions[:])
    helpers:[]string
    presets:=make([dynamic]string,context.temp_allocator)
    inactive:=make([dynamic]string,context.temp_allocator)
    if opened,error:=project.open(s.project_root,s.engine_root,context.temp_allocator);error.code==.None {
        cache:=&api_state(s).search
        types,found:=build.world_search(cache,&opened,query,len(info.tables)==0)
        section(&b,"source declarations",types)
        helpers=found
        for recipe in author.recipes_read(project.recipe_folders(&opened,context.temp_allocator),context.temp_allocator) {
            if says(words,recipe.name,recipe.label) {append(&presets,fmt.tprintf("%s: scene.write takes it as preset",recipe.name))}
        }
        // What the plugins the project does not use would add, from their sources: the world has none of it.
        for &plugin,i in opened.plugins {
            if plugin.manifest.automatic || slice.contains(opened.active,i) {continue}
            name:=base.text_get(plugin.manifest.name[:])
            found:=make([dynamic]string,context.temp_allocator)
            if i<len(cache.inactive) {
                for component in cache.inactive[i] {
                    if says(words,component.name,component.description) {append(&found,component.name)}
                }
            }
            if len(found)>0 {append(&inactive,fmt.tprintf("%s: %s",name,strings.join(found[:],", ",context.temp_allocator)))} else if says(words,name) {append(&inactive,name)}
        }
    }
    section(&b,"presets",presets[:])
    section(&b,"plugins that are not active (mirai rpc describe <plugin> says what one gives and what activates it)",inactive[:])
    section(&b,"public Odin helpers",helpers)
    return strings.to_string(b)
}
