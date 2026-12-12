package editor

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:slice"
import "core:strings"
import "mirai:cook/author"
import "mirai:cook/build"
import "mirai:core"
import "mirai:editor/api"
import "mirai:host"
import "mirai:project"
import "mirai:std/base"

// What engine.describe says of a plugin the project finds, active or not, a
// line each. Nothing here is a list of its own: every line is read from what
// the project, its plugins and the running editor already hold.
//
//   - whether it is active and why, or what activates it: project.mirai and
//     the manifests of the plugins;
//   - the components it gives a scene, from the sources of its runtime, with
//     their rows in the open scene: an active plugin with none has nothing to
//     do;
//   - its presets, the recipes of its folder: what scene.write takes to put
//     one in a scene;
//   - what its loop functions cost per frame since the last engine.status, by
//     the plugin the world says declares each;
//   - its problems, by the code core.report gives them, "<plugin>.<cause>".
//
// None for a name that is no plugin of the project.
@(private)
api_plugin_card :: proc(server:^api.Server,name:string,allocator:runtime.Allocator) -> []string {
    s:=(^Session)(server.user)
    if s==nil || !s.has_project {return nil}
    // The sources of a plugin are parsed here: more than the scratch of a call holds.
    arena:virtual.Arena
    if virtual.arena_init_growing(&arena)!=nil {return nil}
    defer virtual.arena_destroy(&arena)
    context.temp_allocator=virtual.arena_allocator(&arena)
    p,error:=project.open(s.project_root,s.engine_root,context.temp_allocator)
    if error.code!=.None {return nil}
    at:=-1
    for &found,i in p.plugins {
        if base.text_get(found.manifest.name[:])==name {at=i;break}
    }
    if at<0 {return nil}
    plugin:=&p.plugins[at]
    active:=slice.contains(p.active,at)
    lines:=make([dynamic]string,allocator)
    parts:=project.PART_NAMES

    // The plugins it depends on that are off: what comes with it.
    missing:=make([dynamic]string,context.temp_allocator)
    needs:=make([dynamic]string,context.temp_allocator)
    for &dependency in plugin.manifest.dependencies {
        needed:=base.text_get(dependency[:])
        if needed=="" {continue}
        append(&needs,needed)
        on:=false
        for index in p.active {on|=base.text_get(p.plugins[index].manifest.name[:])==needed}
        if !on {append(&missing,needed)}
    }
    switch {
    case active:
        why:="its dependencies are active" if plugin.manifest.automatic else ""
        for index in p.active {
            for &dependency in p.plugins[index].manifest.dependencies {
                if base.text_get(dependency[:])==name {why=fmt.tprintf("%s needs it",base.text_get(p.plugins[index].manifest.name[:]))}
            }
        }
        for &entry in p.manifest.plugins {
            if base.text_get(entry[:])==name {why="project.mirai names it"}
        }
        append(&lines,fmt.aprintf("%s: active (%s)",name,why,allocator=allocator))
    case plugin.manifest.automatic:
        append(&lines,fmt.aprintf("%s: not active; it is active by itself when %s are",name,strings.join(needs[:],", ",context.temp_allocator),allocator=allocator))
    case:
        with:=len(missing)>0 ? fmt.tprintf(" with %s",strings.join(missing[:],", ",context.temp_allocator)) : ""
        append(&lines,fmt.aprintf(`%s: not active; mirai rpc project.set '{{"plugins":{{"%s":true}}}}' activates it%s and builds the editor`,name,name,with,allocator=allocator))
    }

    w:=edited_world(s)
    if !active || s.info==nil {w={}}
    components:=build.components_declared(project.path(plugin.folder,parts[.Runtime],allocator=context.temp_allocator),context.temp_allocator)
    if len(components)>0 {append(&lines,strings.clone("components (component.list gives their fields as scene.write takes them):",allocator))}
    for component in components {
        rows:=""
        if w.data!=nil {
            if table,_:=core.world_table_named(w,component.name);table!=nil {rows=fmt.tprintf(" [%d in the scene]",core.raw_count(table))}
        }
        append(&lines,fmt.aprintf("  %s%s%s%s",component.name,rows,component.description!="" ? ": " : "",component.description,allocator=allocator))
    }

    if .Recipes in plugin.manifest.parts {
        presets:=make([dynamic]string,context.temp_allocator)
        for recipe in author.recipes_read({project.path(plugin.folder,parts[.Recipes],allocator=context.temp_allocator)},context.temp_allocator) {append(&presets,recipe.name)}
        if len(presets)>0 {append(&lines,fmt.aprintf("presets (scene.write takes one as preset): %s",strings.join(presets[:],", ",context.temp_allocator),allocator=allocator))}
    }
    if !active {return lines[:]}

    if app:=s.app;app!=nil && s.info!=nil {
        st:=api_state(s)
        frames:=app.stats.frames-(st.step_frames if st!=nil else 0)
        total,most:u64
        count,costliest:=0,-1
        for &step,i in s.info.steps {
            if step.plugin!=name {continue}
            count+=1
            if i>=len(app.step_ns) {continue}
            total+=app.step_ns[i]
            if app.step_ns[i]>most {most,costliest=app.step_ns[i],i}
        }
        if count>0 && frames>0 {
            ms :: proc(ns:u64,frames:u64) -> f64 {return f64(ns)/f64(frames)/1e6}
            line:=fmt.tprintf("cost: %.3f ms per frame in its loop functions (%d) since the last engine.status",ms(total,u64(frames)),count)
            if costliest>=0 {line=fmt.tprintf("%s; the costliest is %s (%.3f ms)",line,s.info.steps[costliest].name,ms(most,u64(frames)))}
            append(&lines,fmt.aprintf("%s; its GPU passes are in gpu_timings there",line,allocator=allocator))
        }
        // Of the scene and of each game that plays, as engine.diagnostics lists them.
        prefix:=fmt.tprintf("%s.",name)
        worlds:=make([dynamic]rawptr,context.temp_allocator)
        if w.data!=nil {append(&worlds,w.data)}
        for &run in s.runs {
            if run.world!=nil {append(&worlds,run_ref(s,&run).data)}
        }
        for world in worlds {
            held:=host.app_world_storage(app,world,core.Problems)
            if held==nil {continue}
            for &problem in core.problems_list(held) {
                if code:=core.problem_code(&problem);strings.has_prefix(code,prefix) {
                    append(&lines,fmt.aprintf("problem %s (%d times): %s",code,problem.count,core.problem_text(&problem),allocator=allocator))
                }
            }
        }
    }
    return lines[:]
}
