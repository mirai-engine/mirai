package build

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "mirai:asset"
import "mirai:cook/cache"
import ka "mirai:cook/kai"
import "mirai:cook/shaders"
import "mirai:project"
import "mirai:render/abi"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:store"

// The shader generation of a project: the shaders of the engine compiled
// with the Slang programs under <project>/shaders and under the shaders/ of
// each active plugin that declares them. It is published in
// project.shader_generation(root), where the runtime and the editor load it
// and see it change; its cache is <project>/.mirai/shader-cache. A project
// without programs of its own has no generation and runs the shaders the
// executable embeds.

Shaders_Status :: enum u8 {
    Running,
    None,       // neither the project nor its active plugins have Slang programs; a generation left by an earlier build was removed
    Up_To_Date, // the published generation is what these sources give
    Built,      // another generation was published
    Failed,     // message says why; what was published stands
    Cancelled,  // shaders_cancel stopped it; what was published stands
}

// Everything it points to belongs to the job.
Shaders_Result :: struct {
    status:Shaders_Status,
    output:string,       // folder of the generation
    programs:int,        // material programs of its catalog, with those of the engine
    compiled,reused:int, // stages run through the compilers, and taken from an earlier build
    seconds:f64,
    message:string,      // Failed: the tool that is missing or what a compiler answered. Otherwise the warnings
    failed:string,       // the programs and stages the generation was published without, or with their last code, and why, one a line (shaders.Result.failed)
    diagnostics:[]shaders.Diagnostic, // what the compiler said of the stage that failed (the first of failed), by its sources
    features:abi.Render_Features, // what the assets of the project draw of the optional features of the renderer (program_uses)
}

Shaders_Job :: struct {
    result:Shaders_Result,
    allocator:runtime.Allocator,
    arena:virtual.Arena,
    options:shaders.Options,
    worker:^thread.Thread,
    done:bool, // atomic
    tick:time.Tick,
    progress:shaders.Progress,
    first:string, // folder the first stages are written to; "" without them
    active:string, // folder every stage but the idle ones is written to; "" without idle stages
}

// The folders the programs of a project come from besides its own shaders/:
// the shaders/ of each active plugin that declares the part, in the order of
// p.active. own tells whether the project has Slang sources itself.
shader_sources :: proc(p:^project.Project,allocator:=context.allocator) -> (sources:[]shaders.Source,own:bool) {
    has_slang :: proc(folder:string) -> bool {
        walker:=os.walker_create(folder)
        defer os.walker_destroy(&walker)
        for info in base.source_walk(&walker) {
            if info.type==.Regular && strings.has_suffix(info.name,".slang") {return true}
        }
        return false
    }
    own=has_slang(project.folder_path(p.root,.Shaders,context.temp_allocator))
    parts:=project.PART_NAMES
    list:=make([dynamic]shaders.Source,allocator)
    for index in p.active {
        plugin:=&p.plugins[index]
        if .Shaders not_in plugin.manifest.parts {continue}
        folder:=project.path(plugin.folder,parts[.Shaders],allocator=context.temp_allocator)
        if !has_slang(folder) {continue}
        append(&list,shaders.Source{strings.clone(base.text_get(plugin.manifest.name[:]),allocator),strings.clone(folder,allocator)})
    }
    return list[:],own
}

// Only a stale generation needs a worker. Explicit first or idle stages need
// their own outputs even for a current generation. The project is
// only read here. first: stages compiled before the others (by their names
// in the manifest); once they are, shaders_first names a generation that
// loads alone with them. idle: stages compiled after the others; once every
// other one is, shaders_active names a generation that loads alone with
// them. launch: a run is launched with the output, which does not wait for
// the stages only the tools of an editor run (abi.TOOL_STAGES): they are idle
// too, and once every other stage compiles that generation is published as
// the output (shaders_published), before the whole one replaces it.
// wanted: the kinds of stages compiled although a generation for development
// leaves them for when something asks (shaders_deferred); a shipped game
// wants all (abi.DEFERRED_ALL). store_root: the store of the stages compiled
// (shaders.Options.store_root). source: the team's cache its caller keeps open
// until the job ends; without one, a generation that has to look for its stages
// opens that of the project's team.
shaders_start :: proc(
    p:^project.Project,first:[]string={},idle:[]string={},previews:[]string={},launch:=false,
    allocator:=context.allocator,backends:shaders.Backends={},wanted:abi.Deferred_Stages={},
    store_root:="",source:=cache.Source{},log:^os.File=nil,
) -> ^Shaders_Job {
    job:=new(Shaders_Job,allocator)
    job.allocator=allocator
    _=virtual.arena_init_growing(&job.arena)
    a:=virtual.arena_allocator(&job.arena)
    job.tick=time.tick_now()
    job.result.status=.Running
    finish :: proc(job:^Shaders_Job,status:Shaders_Status,message:string) -> ^Shaders_Job {
        job.result.status,job.result.message=status,message
        job.result.seconds=time.duration_seconds(time.tick_since(job.tick))
        sync.atomic_store(&job.done,true)
        return job
    }
    options,features,status,problem:=shaders_plan(p,previews,len(first)==0 && len(idle)==0,a,backends,wanted)
    job.result.output,job.result.features=options.output,features
    if status==.None {
        if os.remove_all(options.output)!=nil {return finish(job,.Failed,"the generation of an earlier build could not be removed")}
    }
    if status!=.Running {return finish(job,status,problem)}
    job.options=options
    job.options.log=log
    job.options.progress=&job.progress
    job.options.store_root=strings.clone(store_root,a)
    job.options.cache_source,job.options.team_cache=source,ka.team_cache_open
    if len(first)>0 {
        folder,error:=os.make_directory_temp("","mirai-shaders-first-*",a)
        if error!=nil {return finish(job,.Failed,"the folder of the first stages could not be made")}
        job.first=folder
        job.options.first=slice.clone(first,a)
        for &name in job.options.first {name=strings.clone(name,a)}
        job.options.first_output=folder
    }
    if len(idle)>0 {
        folder,error:=os.make_directory_temp("","mirai-shaders-active-*",a)
        if error!=nil {return finish(job,.Failed,"the folder of the stages in use could not be made")}
        job.active=folder
        job.options.active_output=folder
    }
    {
        names:=make([dynamic]string,0,len(idle)+len(abi.TOOL_STAGES),a)
        for name in idle {append(&names,strings.clone(name,a))}
        if launch {for name in abi.TOOL_STAGES {append(&names,name)}}
        job.options.idle=names[:]
        job.options.publish_active=launch
    }
    job.worker=thread.create_and_start_with_poly_data(job,shaders_work)
    if job.worker==nil {return finish(job,.Failed,"the thread of the generation could not be started")}
    return job
}

// Whether shaders_start would leave the generation of the project as it is,
// without compiling, taking a turn or writing anything.
shaders_current :: proc(p:^project.Project,previews:[]string={},wanted:abi.Deferred_Stages={}) -> bool {
    _,_,status,_:=shaders_plan(p,previews,true,context.temp_allocator,wanted=wanted)
    return status==.Up_To_Date
}

// A read-only decision shared by the unlocked currency check and the job that publishes.
@(private)
shaders_plan :: proc(p:^project.Project,previews:[]string,check_current:bool,allocator:runtime.Allocator,backends:shaders.Backends={},wanted:abi.Deferred_Stages={}) -> (
    options:shaders.Options,features:abi.Render_Features,status:Shaders_Status,problem:string,
) {
    options.backends=backends
    options.deferred=shaders_deferred(p)-wanted
    options.output=project.shader_generation(p.root,allocator)
    sources,own:=shader_sources(p,allocator)
    options.uses,features,problem=shaders_uses(p,previews,allocator)
    if problem!="" {return options,features,.Failed,problem}
    if !own && len(sources)==0 {
        manifest:=project.path(options.output,project.SHADERS_MANIFEST,allocator=context.temp_allocator)
        return options,features,.None if base.is_file(manifest) else .Up_To_Date,""
    }
    if p.engine_root=="" {return options,features,.Failed,"the root of the engine is not known"}
    options.root,options.project=strings.clone(p.engine_root,allocator),strings.clone(p.root,allocator)
    options.sources=sources
    status=.Up_To_Date if check_current && shaders.current(options) else .Running
    return
}

// What the generation of a project compiles its Surface programs for: what
// its assets draw them as (program_uses) and, for the programs named, the
// previews of the editor, which compiles them when it first shows one.
// features: what the assets draw of the optional features of the renderer.
shaders_uses :: proc(p:^project.Project,previews:[]string,allocator:=context.allocator) -> (uses:[]shaders.Program_Uses_Of,features:abi.Render_Features,problem:string) {
    drawn:[]shaders.Program_Uses_Of
    if drawn,features,problem=program_uses(p,context.temp_allocator);problem!="" {return nil,{},strings.clone(problem,allocator)}
    list:=make([dynamic]shaders.Program_Uses_Of,0,len(drawn)+len(previews),allocator)
    for each in drawn {append(&list,shaders.Program_Uses_Of{strings.clone(each.program,allocator),each.uses})}
    outer: for name in previews {
        for &each in list {if each.program==name {each.uses+={.Preview};continue outer}}
        append(&list,shaders.Program_Uses_Of{strings.clone(name,allocator),{.Preview}})
    }
    slice.sort_by(list[:],proc(a,b:shaders.Program_Uses_Of) -> bool {return a.program<b.program})
    return list[:],features,""
}

// What a generation of the project for development leaves without code
// until something asks for it (abi.Deferred_Stage): the stages of the rays
// traced by software when this machine traces them by hardware: always on
// Metal, and on Vulkan when the last runs of the project bound pipelines of
// rays traced by hardware and none traced by software
// (render/pipeline_keys.odin). Without a list of pipelines, the stages of
// both tracers are compiled.
shaders_deferred :: proc(p:^project.Project) -> (deferred:abi.Deferred_Stages) {
    when shaders.HOST_BACKEND==.Metal {return {.Software_Rays}}
    text,error:=os.read_entire_file(project.cache_path(p.root,project.PIPELINE_KEYS_CACHE,allocator=context.temp_allocator),context.temp_allocator)
    if error!=nil {return}
    hardware,software:=false,false
    rest:=string(text)
    for line in strings.split_lines_iterator(&rest) {
        fields:=strings.fields(line,context.temp_allocator)
        if len(fields)<3 || fields[1]=="extension" {continue}
        hardware||=fields[2]=="hardware"
        software||=fields[2]=="software"
    }
    if hardware && !software {deferred+={.Software_Rays}}
    return
}

@(private)
shaders_work :: proc(job:^Shaders_Job) {
    a:=virtual.arena_allocator(&job.arena)
    r:=&job.result
    defer sync.atomic_store(&job.done,true)
    defer r.seconds=time.duration_seconds(time.tick_since(job.tick))
    result:=shaders.generate(job.options,a)
    r.programs,r.compiled,r.reused=result.programs,result.compiled,result.reused
    if result.cancelled {
        r.status,r.message=.Cancelled,result.error
    } else if result.error!="" {
        r.status,r.message,r.diagnostics=.Failed,result.error,result.diagnostics
    } else {
        r.status=result.changed?.Built:.Up_To_Date
        r.message=strings.trim_space(result.warnings)
        r.failed,r.diagnostics=result.failed,result.diagnostics
    }
}

// Writes the Odin bindings of the Slang sources of a project and of its active plugins where
// shader_bindings says, from what Slang reflects of them now: a build writes them before the
// Odin that imports them compiles, while the code of the stages is compiled apart
// (shaders_start). written: the files whose text changed; problem: why one could not be.
shader_bindings_write :: proc(p:^project.Project,allocator:=context.allocator) -> (written:[]string,problem:string) {
    sources,_:=shader_sources(p,context.temp_allocator)
    targets:=shader_bindings(p,sources,context.temp_allocator)
    if len(targets)==0 {return}
    if written,problem=shaders.bindings_generate({root=p.engine_root,project=p.root,sources=sources},targets,allocator);problem!="" {
        problem=fmt.aprintf("the Odin bindings of the shaders: %s",problem,allocator=allocator)
    }
    return
}

// Where the Odin bindings of the Slang sources of a project go
// (shaders.bindings_generate): those of the project into game/shaders, those
// of each plugin of sources into the shaders/ of its runtime part, each a
// package of its own that the code beside it imports as "shaders". An owner
// without that Odin part has none.
shader_bindings :: proc(p:^project.Project,sources:[]shaders.Source,allocator:=context.allocator) -> []shaders.Bindings_Target {
    targets:=make([dynamic]shaders.Bindings_Target,allocator)
    if game:=project.folder_path(p.root,.Game,context.temp_allocator);base.is_folder(game) {
        append(&targets,shaders.Bindings_Target{folder=project.path(game,shaders.BINDINGS_FOLDER,allocator=allocator)})
    }
    parts:=project.PART_NAMES
    for source in sources {
        for index in p.active {
            plugin:=&p.plugins[index]
            if base.text_get(plugin.manifest.name[:])!=source.name {continue}
            runtime_folder:=project.path(plugin.folder,parts[.Runtime],allocator=context.temp_allocator)
            if base.is_folder(runtime_folder) {append(&targets,shaders.Bindings_Target{plugin=strings.clone(source.name,allocator),folder=project.path(runtime_folder,shaders.BINDINGS_FOLDER,allocator=allocator)})}
        }
    }
    return targets[:]
}

// The folder of the generation of the first stages once they compiled, while
// the job lasts: the catalog and those stages of this generation, the others
// as the output has them. "" before, and for a job without first stages.
shaders_first :: proc(job:^Shaders_Job) -> string {
    if job.first=="" || !sync.atomic_load(&job.progress.first) {return ""}
    return job.first
}

// The folder of the generation of every stage but the idle ones once they
// compiled, while the job lasts: the catalog and those stages of this
// generation, the idle ones as the output has them. "" before, and for a job
// without idle stages.
shaders_active :: proc(job:^Shaders_Job) -> string {
    if job.active=="" || !sync.atomic_load(&job.progress.active) {return ""}
    return job.active
}

// Whether a job started to launch a run published the generation of every
// stage but the idle ones as the output, while those still compile.
shaders_published :: proc(job:^Shaders_Job) -> bool {
    return sync.atomic_load(&job.progress.published)
}

// Stops a job that runs: no stage starts any more, the compilers that run are
// killed and it ends Cancelled. Does not block.
shaders_cancel :: proc(job:^Shaders_Job) {
    shaders.cancel(&job.progress)
}

// True once the job is over: job.result has how. Does not block.
shaders_poll :: proc(job:^Shaders_Job) -> bool {
    if !sync.atomic_load(&job.done) {return false}
    shaders_join(job)
    return true
}

// Blocks until the job is over.
shaders_wait :: proc(job:^Shaders_Job) -> ^Shaders_Result {
    shaders_join(job)
    return &job.result
}

@(private)
shaders_join :: proc(job:^Shaders_Job) {
    if job.worker==nil {return}
    thread.join(job.worker)
    thread.destroy(job.worker)
    job.worker=nil
}

// The whole generation, waiting for it.
shaders_run :: proc(p:^project.Project,allocator:=context.allocator) -> ^Shaders_Job {
    job:=shaders_start(p,allocator=allocator)
    shaders_wait(job)
    return job
}

// Waits for a generation that is running: the compilers are not interrupted.
shaders_destroy :: proc(job:^Shaders_Job) {
    if job==nil {return}
    shaders_join(job)
    if job.first!="" {_=os.remove_all(job.first)}
    if job.active!="" {_=os.remove_all(job.active)}
    virtual.arena_destroy(&job.arena)
    free(job,job.allocator)
}

// Whether a shader stage is editor/debug-only and stripped from shipped games:
// abi.TOOL_STAGES, any *_cost / cost_* stage, any thumbnail* stage other than
// runtime impostor capture (thumbnail.vert and *_impostor), and per-program
// preview UI stages (ui__<program>).
@(private)
shipped_stage_excluded :: proc(name:string,tools:map[string]bool,program_stage:bool) -> bool {
    if tools[name] {return true}
    dot:=strings.last_index_byte(name,'.')
    stem:=name[:dot] if dot>0 else name
    if strings.has_suffix(stem,"_cost") || strings.has_prefix(stem,"cost_") {return true}
    if strings.contains(stem,"thumbnail") && name!="thumbnail.vert" && !strings.has_suffix(stem,"_impostor") {return true}
    if program_stage && strings.has_prefix(stem,"ui__") {return true}
    return false
}

// What a shipped game carries of the generation of the project: the copy of
// its catalog, and its manifest and the code of this system packed
// (abi.SHADER_PACK), which it returns to write beside it. Neither the code of
// the stages only the tools of an editor run (abi.TOOL_STAGES, _cost and
// thumbnail stages), whose entries the manifest keeps without it, nor what
// they were compiled for each Surface program or extension as, which it
// leaves out. Nothing without a generation, or with one whose manifest does
// not read; not ok when the code of a stage it keeps does not read.
@(private)
shaders_copies :: proc(copies:^[dynamic]Copy,root,folder:string,a:runtime.Allocator,backend:=shaders.HOST_BACKEND) -> (manifest,pack:[]u8,ok:bool) {
    built:=project.shader_generation(root,context.temp_allocator)
    text,read_error:=os.read_entire_file(project.path(built,abi.SHADER_MANIFEST,allocator=context.temp_allocator),context.temp_allocator)
    m:abi.Shader_Manifest
    if read_error!=nil || serial.text_decode(string(text),&m,context.temp_allocator)!="" {return nil,nil,true}
    catalog:abi.Shader_Catalog
    if text,error:=os.read_entire_file(project.path(built,abi.SHADER_CATALOG,allocator=context.temp_allocator),context.temp_allocator);error==nil {
        _=serial.text_decode(string(text),&catalog,context.temp_allocator,skip_unknown=true)
    }
    // A stage of a program is <stem>__<program>[_<variant>] of <stem>[_<variant>] (render.program_stage).
    tools:=make(map[string]bool,context.temp_allocator)
    for stage in abi.TOOL_STAGES {
        tools[stage]=true
        dot:=strings.index_byte(stage,'.')
        name,suffix:=stage[:dot],stage[dot:]
        for cut:=len(name);cut>0;cut-=1 {
            if cut<len(name) && name[cut]!='_' {continue}
            for program in catalog.programs {
                if program.domain==.Surface {tools[fmt.tprintf("%s__%s%s%s",name[:cut],program.name,name[cut:],suffix)]=true}
            }
        }
    }
    for &entry in m.shaders {
        entry=shaders.shader_trim(entry,{} if shipped_stage_excluded(entry.name,tools,false) else {backend})
    }
    kept:=make([dynamic]abi.Shader_Entry,0,len(m.program_stages),context.temp_allocator)
    for entry in m.program_stages {
        if !shipped_stage_excluded(entry.name,tools,true) {append(&kept,shaders.shader_trim(entry,{backend}))}
    }
    m.program_stages=kept[:]
    kept_ext:=make([dynamic]abi.Shader_Entry,0,len(m.extensions),context.temp_allocator)
    for entry in m.extensions {
        if !shipped_stage_excluded(entry.name,tools,false) {append(&kept_ext,shaders.shader_trim(entry,{backend}))}
    }
    m.extensions=kept_ext[:]
    m.tests=nil
    // The code of every stage it keeps, in the order of the manifest, as one pack.
    sizes:=make([dynamic]int,0,len(m.shaders)+len(m.program_stages)+len(m.extensions),context.temp_allocator)
    codes:=make([dynamic]u8,context.temp_allocator)
    for group in ([3][]abi.Shader_Entry{m.shaders,m.program_stages,m.extensions}) do for entry in group {
        file:=entry.msl if backend==.Metal else entry.spv
        if file=="" {append(&sizes,0);continue}
        code,error:=os.read_entire_file(project.path(built,file,allocator=context.temp_allocator),context.temp_allocator)
        if error!=nil || len(code)==0 {return nil,nil,false}
        append(&sizes,len(code))
        append(&codes,..code)
    }
    pack=shaders.stages_pack(sizes[:],codes[:],a) or_return
    append(copies,Copy{from=project.path(built,abi.SHADER_CATALOG,allocator=a),to=project.path(folder,project.SHADERS_SHIPPED,abi.SHADER_CATALOG,allocator=a)})
    manifest,_=serial.text_encode(m,.Line,a)
    return manifest,pack,true
}
