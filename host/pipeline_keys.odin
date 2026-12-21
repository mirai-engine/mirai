package host

import "core:log"
import "core:os"
import "core:time"
import "mirai:project"
import render "mirai:render"
import "mirai:std/serial"

// The GPU pipelines the runs of a project bound, by what they are made of
// (render/pipeline_keys.odin): the renderer makes them first when it starts,
// and leaves to its threads the generic stages none bound. They live in the
// cache of the project (project.PIPELINE_KEYS_CACHE); a game ships the one of
// its project, which its cook copies, and a shipped player keeps what it adds
// in user data, so the signed installation stays immutable. A run writes
// them when a load becomes resident and when it ends, taking in what other
// runs wrote.

// The file a run writes its keys to; "" for none. project.PIPELINE_KEYS_PATH_ENV
// names it instead, which is then the only one it reads.
@(private="file")
pipeline_keys_path :: proc(app:^App) -> string {
    if named:=os.get_env(project.PIPELINE_KEYS_PATH_ENV,context.temp_allocator);named!="" {return named}
    if app.root=="" {return ""}
    if app.engine_root=="" {
        if app.options=="" {return ""}
        return project.path(app.options,project.PIPELINE_KEYS_CACHE,allocator=context.temp_allocator)
    }
    return project.cache_path(app.root,project.PIPELINE_KEYS_CACHE,allocator=context.temp_allocator)
}

// The texts of the lists the renderer of app starts with, in the temporary
// allocator: that of the project, and for a shipped player the one it ships
// and the one it keeps. One that is no list is left out, with a warning.
@(private)
pipeline_keys_read :: proc(app:^App) -> []string {
    texts:=make([dynamic]string,context.temp_allocator)
    paths:=make([dynamic]string,context.temp_allocator)
    if app.root!="" && app.engine_root=="" && os.get_env(project.PIPELINE_KEYS_PATH_ENV,context.temp_allocator)=="" {
        append(&paths,project.cache_path(app.root,project.PIPELINE_KEYS_CACHE,allocator=context.temp_allocator))
    }
    if path:=pipeline_keys_path(app);path!="" {append(&paths,path)}
    for path in paths {
        data,error:=os.read_entire_file(path,context.temp_allocator)
        if error!=nil {continue}
        text:=string(data)
        if problem:=render.pipeline_keys_problem(text);problem!="" {
            log.warnf("%s: %s; the renderer starts without it",path,problem)
            continue
        }
        append(&texts,text)
    }
    return texts[:]
}

// The keys of the pipelines the renderer of app bound, with those of the file
// taken in, written when they change. False when it cannot be written.
pipeline_keys_write :: proc(app:^App) -> bool {
    path:=pipeline_keys_path(app)
    if path=="" || app.renderer==nil || app.renderer.device==nil {return false}
    previous:=""
    if data,error:=os.read_entire_file(path,context.temp_allocator);error==nil {previous=string(data)}
    today:=time.time_to_unix(time.now())/(24*60*60)
    text:=render.renderer_pipeline_keys(app.renderer,previous,today,context.temp_allocator)
    if text==previous {return true}
    folder:=os.dir(path)
    if os.make_directory_all(folder)!=nil && !os.is_dir(folder) {return false}
    return serial.file_write_atomic(path,transmute([]u8)text)==.None
}
