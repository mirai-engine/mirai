package sources

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"
import "mirai:asset"
import "mirai:cook/cache"
import importer "mirai:cook/import"
import "mirai:cook/textures"
import "mirai:cook/workspace"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/jobs"
import "mirai:store"

// The command mirai import, which the import program of the engine runs: it
// imports a model (OBJ, glTF, GLB, USD, FBX, or a format a plugin of the
// project adds), an image, a sound (WAV, Ogg Vorbis), a font (TrueType,
// OpenType), a manifest of prompts (<name>.prompts.json) or a source a plugin
// of the project imports whole, from wherever it is, into native assets of a
// project (project_import): the one of --project, else the one whose assets
// hold the file. They are written under --folder of the project's assets,
// else the folder of the file under them, else the top, with the prefab of a
// model; the programs of materials go to the project's shaders. Several files
// are imported one after another in the one process, each with the options
// given and its own report: what a process makes ready (the import program,
// the plugins of the project, its team's cache) is made ready once. A file that
// fails is said and the others go on; the exit code is the worst.
// Importing a source again writes over the files it wrote, with their ids;
// one whose file already holds what the import makes is kept as it is,
// unless --rebuild. --rdo-lambda 0 encodes the blocks of textures for the
// least error and a higher lambda for smaller files. An image imported
// without --srgb, --data or --normal holds what the materials and effects of
// the project that show it read, else what its name says; its coverage and the
// frames of its flipbook come from them too, unless --alpha-coverage and
// --cells say them.
// Only models, images and sounds have settings. The caches of built meshes
// and textures are those of the store of the machine, or the one at --store,
// shared with the machines of the project's team.
// The report goes to output, one asset per line: id, kind, bytes and path,
// and under it, indented, what the asset holds; then the warnings. How far a
// long import is goes to errors while it runs, and a failure as
// "mirai import: <file>: <reason>".
// --profile adds the seconds each zone of the import took, summed over the
// threads that cooked it and on the thread that imports, and the time no zone
// of that thread covers.
// The import cooks on every core.
// Exit codes: 0 done, 1 failed, 2 misuse.

@(private="file")
IMPORT_USAGE :: "Usage: mirai import <file> [<file>...] [--uncompressed|--blocks] [--rdo-lambda L] [--srgb|--normal|--normal-green-down|--data] [--alpha-coverage C] [--cells COLUMNSxROWS] [--blend auto|keep] [--lods auto|none] [--parts auto|all|none] [--front auto|negative_z|z|x|negative_x] [--scale <meters-per-unit>] [--only <path>] [--rig source|humanoid|fox|horse|bird|dragon|kaiju|shark|snake|spider] [--rig-crotch M] [--rig-neck M] [--skeleton <id>] [--sound smallest|lossless|file] [--project <root>] [--folder <folder>] [--rebuild] [--store <folder>] [--profile] [--release]"

// What keeps the store small once an import is done (cook/kai.cache_upkeep).
Upkeep :: #type proc(s:^store.Store,engine_root:string) -> (store.Cache_Maintained,store.Error)

// library reads the formats and the importers of whole sources the plugins of
// a project add and the types of its game (in the import program of the
// engine, editor.import_library). upkeep is run on the store after the last file.
command :: proc(args:[]string,output,errors:io.Writer,library:Library=nil,team_cache:cache.Team_Cache_Open=nil,upkeep:Upkeep=nil) -> int {
    files:=make([dynamic]string,context.temp_allocator)
    options:importer.Import_Options
    root:string   // of --project
    folder:Maybe(string) // of --folder
    only:string
    profiled:bool
    store_root:string // of the store whose caches keep what imports build; "": that of the machine
    given:importer.Import_Settings
    changed:bit_set[Import_Change] // of the settings each source has
    at:=0
    value :: proc(args:[]string,at:^int) -> (string,bool) {
        at^+=1
        if at^>=len(args) {return "",false}
        return args[at^],true
    }
    for ;at<len(args);at+=1 {
        ok:=true
        switch args[at] {
        case "--project": root,ok=value(args,&at)
        case "--folder":
            path:string
            path,ok=value(args,&at)
            folder=path
        case "--only":
            only,ok=value(args,&at)
            if !ok || !only_valid(only) {
                fmt.wprintln(errors,"mirai import: --only needs a relative path inside the source, with forward slashes and no . or .. components")
                return 2
            }
        case "--scale":
            argument,found:=value(args,&at)
            scale,valid:=importer.scale_from_text(argument)
            if !found || !valid {
                fmt.wprintln(errors,"mirai import: --scale needs finite positive meters per source unit")
                return 2
            }
            given.scale=scale
        case "--skeleton":
            text:string
            if text,ok=value(args,&at);ok {
                skeleton,parsed:=base.asset_id_parse(text)
                if !parsed {fmt.wprintln(errors,"mirai import: --skeleton needs the 32-hex-digit id of a skeleton of the project (32 zeros import the model whole)");return 2}
                given.skeleton=skeleton
                changed+={.Skeleton}
            }
        case "--rdo-lambda":
            text:string
            text,ok=value(args,&at)
            if ok {
                lambda,parsed:=strconv.parse_int(text)
                if !parsed || lambda<0 || lambda>textures.RDO_LAMBDA_MAX {fmt.wprintfln(errors,"mirai import: --rdo-lambda needs an integer from 0 (the least error) to %d (the smallest files)",textures.RDO_LAMBDA_MAX);return 2}
                given.rdo_lambda=lambda if lambda>0 else -1
                changed+={.Rdo_Lambda}
            }
        case "--alpha-coverage":
            text:string
            text,ok=value(args,&at)
            if ok {
                cutoff,parsed:=strconv.parse_f64(text)
                if !parsed || !(cutoff>=0 && cutoff<=1) {fmt.wprintln(errors,"mirai import: --alpha-coverage needs the cutoff of the masked material, from 0 (none) to 1");return 2}
                given.alpha_coverage=f32(cutoff)
                changed+={.Alpha_Coverage}
            }
        case "--cells":
            text:string
            text,ok=value(args,&at)
            if ok {
                cells,parsed:=cells_from_text(text)
                if !parsed {fmt.wprintln(errors,"mirai import: --cells needs the columns and rows of the atlas, such as 8x4, or 1x1 for an image that is not one");return 2}
                given.cells=cells
                changed+={.Cells}
            }
        case "--blend":
            text:string
            text,ok=value(args,&at)
            switch text {
            case "auto": given.blend=.Auto
            case "keep": given.blend=.Keep
            case: ok=false
            }
            changed+={.Blend}
        case "--store": store_root,ok=value(args,&at)
        case "--profile": profiled=true
        case "--rebuild": options.rebuild=true
        case "--uncompressed": given.textures=.Uncompressed;changed+={.Textures}
        case "--blocks": given.textures=.Blocks;changed+={.Textures}
        case "--srgb","--normal","--normal-green-down","--vectors","--data":
            if .Image in changed {fmt.wprintln(errors,"mirai import: an image is one of --srgb, --normal, --normal-green-down, --vectors or --data; pass only one");return 2}
            switch args[at] {
            case "--srgb": given.image=.Color
            case "--normal": given.image=.Normal
            case "--normal-green-down": given.image=.Normal_Green_Down
            case "--vectors": given.image=.Vectors
            case: given.image=.Data
            }
            changed+={.Image}
        case "--sound":
            text:string
            text,ok=value(args,&at)
            switch text {
            case "smallest": given.sound=.Smallest
            case "lossless": given.sound=.Lossless
            case "file": given.sound=.File
            case: ok=false
            }
            changed+={.Sound}
        case "--lods":
            text:string
            text,ok=value(args,&at)
            switch text {
            case "auto": given.lods=.Auto
            case "none": given.lods=.None
            case: ok=false
            }
            changed+={.Lods}
        case "--parts":
            text:string
            text,ok=value(args,&at)
            switch text {
            case "auto": given.parts=.Auto
            case "all":  given.parts=.All
            case "none": given.parts=.None
            case: ok=false
            }
            changed+={.Parts}
        case "--front":
            text:string
            text,ok=value(args,&at)
            if ok {given.front,ok=importer.front_from_name(text)}
            changed+={.Front}
        case "--rig":
            text:string
            text,ok=value(args,&at)
            if ok {given.rig,ok=importer.rig_from_name(text)}
            changed+={.Rig}
        case "--rig-crotch","--rig-neck":
            flag:=args[at]
            text:string
            text,ok=value(args,&at)
            if ok {
                height,parsed:=strconv.parse_f64(text)
                if !parsed || !(height>=0) || height-height!=0 {fmt.wprintfln(errors,"mirai import: %s needs a height in meters in the model, or 0 for the one the fit finds",flag);return 2}
                if flag=="--rig-crotch" {given.rig_crotch=f32(height);changed+={.Rig_Crotch}} else {given.rig_neck=f32(height);changed+={.Rig_Neck}}
            }
        case:
            if strings.has_prefix(args[at],"-") {fmt.wprintfln(errors,"mirai import: '%s' is not an option of import; a file that starts with '-' goes as ./%s\n%s",args[at],args[at],IMPORT_USAGE);return 2}
            append(&files,args[at])
        }
        if !ok {fmt.wprintln(errors,IMPORT_USAGE);return 2}
    }
    if len(files)==0 {
        fmt.wprintln(errors,IMPORT_USAGE)
        return 2
    }
    engine:=project.engine_root_find("",context.temp_allocator)
    turn:workspace.Lock
    defer workspace.lock_release(&turn)
    if engine!="" {
        scope:=root
        if scope=="" {
            scope,_=importer.source_root(files[0],context.temp_allocator)
            if scope=="" {scope=project.path_absolute(files[0],context.temp_allocator)}
        }
        ok:bool
        turn,ok=workspace.import_lock(engine,scope,output)
        if !ok {fmt.wprintln(errors,"mirai import: could not take the import lock");return 1}
    }
    js:jobs.Job_System
    if !jobs.system_init(&js,{threads=jobs.THREADS_AUTO,allocator=runtime.heap_allocator()}) {
        fmt.wprintln(errors,"mirai import: the threads to cook on could not be started")
        return 1
    }
    defer jobs.system_destroy(&js)
    options.worker={system=&js,worker=jobs.OWNER}
    if store_root=="" {store_root=store.default_root(context.temp_allocator)}
    kept:store.Store
    if store_root!="" {
        opened:store.Error
        if kept,opened=store.open(store_root,context.temp_allocator);opened!=.None {
            fmt.wprintfln(errors,"mirai import: the store at %s could not be opened (%v): pass another with --store",store_root,opened)
            return 1
        }
        options.store=&kept
    }
    defer if upkeep!=nil && options.store!=nil {_,_=upkeep(options.store,engine)}
    gpu:textures.Gpu_Context
    defer textures.gpu_context_destroy(&gpu)
    options.gpu=&gpu
    // Every file in turn in this one process, which made ready once what each
    // needs: the threads, the store, the textures of the GPU and, of a
    // project, its plugins and its team's cache. One that fails is said and the
    // others go on.
    run:=Import_Run{
        options=options,root=root,folder=folder,only=only,given=given,changed=changed,
        profiled=profiled,
        library=library,team_cache=team_cache,output=output,errors=errors,
    }
    defer import_project_end(&run)
    code,done:=0,0
    for file in files {
        result:=import_file(&run,file)
        code=max(code,result)
        if result==0 {done+=1}
    }
    if len(files)>1 {fmt.wprintfln(output,"%d of %d files imported",done,len(files))}
    return code
}

// "8x4": the columns and rows of an atlas; {} for the one cell of 1x1.
@(private="file")
cells_from_text :: proc(text:string) -> (cells:[2]int,ok:bool) {
    cross:=strings.index_byte(text,'x')
    if cross<=0 {return}
    columns,first:=strconv.parse_int(text[:cross],10)
    rows,second:=strconv.parse_int(text[cross+1:],10)
    if !first || !second || columns<1 || rows<1 {return}
    if columns*rows>1 {cells={columns,rows}}
    return cells,true
}

// What the options of a command change of the settings a source has.
@(private="file")
Import_Change :: enum {Textures,Rdo_Lambda,Image,Alpha_Coverage,Cells,Blend,Lods,Parts,Front,Rig,Rig_Crotch,Rig_Neck,Skeleton,Sound}

// What the files of a command are imported with: its options, and of the
// project of the last file its plugins and its team's cache, which the files of one
// project share.
@(private="file")
Import_Run :: struct {
    options:importer.Import_Options,
    root:string,          // of --project; "": that of each file
    folder:Maybe(string), // of --folder
    only:string,          // of --only
    given:importer.Import_Settings,
    changed:bit_set[Import_Change],
    profiled:bool,
    library:Library,
    team_cache:cache.Team_Cache_Open,
    output,errors:io.Writer,
    project:string,       // the root the plugins and the team's cache are of; "": none
    loaded:bool,          // plugins holds those of project
    plugins:Library_Imports,
    formats:[]importer.Format, // those of the engine and of plugins
    shared:cache.Source,
    close:cache.Team_Cache_Close,
    batch:cache.Batch,    // what its files give the caches of the store, kept in few commits; begun with a store and a project
}

// Ends what the run holds of a project: its plugins, and its team's cache,
// saying what went each way.
@(private="file")
import_project_end :: proc(run:^Import_Run) {
    if run.plugins.release!=nil {run.plugins.release(run.plugins.state)}
    // Before the team's cache closes: it is told of what is kept.
    if run.batch.c.store!=nil {_=cache.batch_end(&run.batch)}
    if run.close!=nil {
        taken,published:=run.close(run.shared)
        fmt.wprintfln(run.output,"%s: kai: %d results taken from the team's cache, %d given to it.",run.project,taken,published)
    }
    delete(run.project)
    run.project,run.loaded,run.plugins,run.formats,run.shared,run.close="",false,{},nil,{},nil
}

// One file of a command, as its options say: 0 done, 1 failed, 2 misuse.
@(private="file")
import_file :: proc(run:^Import_Run,file:string) -> int {
    output,errors,options,changed,given:=run.output,run.errors,run.options,run.changed,run.given
    origin:=importer.path_key(file)
    root:=run.root
    if root=="" {root,_=importer.source_root(origin,context.temp_allocator)}
    if root=="" {
        fmt.wprintfln(errors,"mirai import: %s is in no project: give the one it is imported into with --project",file)
        return 2
    }
    root=project.path_absolute(root,context.temp_allocator)
    if root!=run.project {
        import_project_end(run)
        run.project=strings.clone(root)
        if run.team_cache!=nil {run.shared,run.close=run.team_cache(options.store,root)}
        if options.store!=nil {cache.batch_begin(&run.batch,{store=options.store,source=run.shared},runtime.heap_allocator())}
    }
    kind:=source_kind(origin)
    claimed:=false
    imports:^Library_Imports
    if (kind==.None || kind==.Model || run.only!="") && run.library!=nil {
        if !run.loaded {
            run.plugins=run.library(root,options.store,context.temp_allocator)
            run.loaded=true
            all:=make([dynamic]importer.Format,0,len(FORMATS)+len(run.plugins.formats),context.temp_allocator)
            append(&all,..FORMATS[:])
            append(&all,..run.plugins.formats)
            run.formats=all[:]
        }
        imports=&run.plugins
        kind=source_kind(origin,run.formats)
        _,claimed=whole_find(run.plugins.wholes,origin)
        if claimed {kind=.None}
    }
    if run.only!="" && !claimed {
        fmt.wprintfln(errors,"mirai import: %s: --only requires a source claimed by an import provider",file)
        return 2
    }
    if given.scale!=nil && kind!=.Model && !claimed {
        fmt.wprintfln(errors,"mirai import: %s: --scale requires a model or a source claimed by an import provider",file)
        return 2
    }
    if changed&{.Image,.Alpha_Coverage,.Cells}!={} && kind!=.Image {fmt.wprintfln(errors,"mirai import: %s: --srgb, --normal, --normal-green-down, --data, --alpha-coverage and --cells apply only to images",file);return 2}
    if changed&{.Lods,.Blend,.Parts,.Front,.Rig,.Rig_Crotch,.Rig_Neck,.Skeleton}!={} && kind!=.Model {fmt.wprintfln(errors,"mirai import: %s: --lods, --blend, --parts, --front, --skeleton and the --rig options apply only to models",file);return 2}
    if .Sound in changed && kind!=.Sound {fmt.wprintfln(errors,"mirai import: %s: --sound applies only to sounds (WAV, Ogg Vorbis)",file);return 2}
    // The heights tell the fit of a person where the body is.
    if given.rig!=.Humanoid && changed&{.Rig_Crotch,.Rig_Neck}!={} {fmt.wprintfln(errors,"mirai import: %s: --rig-crotch and --rig-neck go with --rig humanoid",file);return 2}

    // The settings the options give, over the defaults.
    chosen:importer.Import_Settings
    if .Textures in changed {chosen.textures=given.textures}
    if .Rdo_Lambda in changed {chosen.rdo_lambda=given.rdo_lambda}
    if .Image in changed {chosen.image=given.image}
    if .Alpha_Coverage in changed {chosen.alpha_coverage=given.alpha_coverage}
    if .Cells in changed {chosen.cells=given.cells}
    if .Blend in changed {chosen.blend=given.blend}
    if .Lods in changed {chosen.lods=given.lods}
    if .Parts in changed {chosen.parts=given.parts}
    if .Front in changed {chosen.front=given.front}
    chosen.scale=given.scale
    if .Rig in changed {chosen.rig=given.rig}
    if .Rig_Crotch in changed {chosen.rig_crotch=given.rig_crotch}
    if .Rig_Neck in changed {chosen.rig_neck=given.rig_neck}
    if .Skeleton in changed {chosen.skeleton=given.skeleton}
    if .Sound in changed {chosen.sound=given.sound}
    options.settings=chosen
    profile:base.Profile
    started:=time.tick_now()
    if run.profiled && !importer.profile_begin(&profile,&options) {fmt.wprintln(errors,"mirai import: no memory for --profile");return 1}
    defer if run.profiled {profile_print(&profile,started,output);base.profile_destroy(&profile)}
    progress:importer.Progress
    importer.progress_begin(&progress,errors,filepath.base(origin))
    options.progress=&progress
    if run.close!=nil {options.cache_source=run.shared}
    if options.store!=nil {options.cache_batch=&run.batch}
    report,error:=project_import(root,origin,run.folder,options,imports,only=run.only)
    if error.code!=.None {
        fmt.wprintfln(errors,"mirai import: %s: %s",file,error.message)
        return 1
    }
    defer importer.report_destroy(&report)
    written_print(output,report.assets[:])
    for warning in report.warnings {fmt.wprintfln(output,"warning: %s",warning)}
    return 0
}

// The zones of a profiled import (importer.profile_totals), each with its
// seconds summed over the threads and those on the thread that imports, and
// the wall time no zone of that thread covers.
@(private="file")
profile_print :: proc(profile:^base.Profile,started:time.Tick,output:io.Writer) {
    seconds:=time.duration_seconds(time.tick_since(started))
    totals,lost:=importer.profile_totals(profile,context.temp_allocator)
    fmt.wprintln(output,"profile (seconds summed over the threads, then on the thread that imports; a zone counts inside those that hold it):")
    for t in totals {fmt.wprintfln(output,"  %s%-24s %10.3f s %10.3f s %7d",strings.repeat("  ",t.depth,context.temp_allocator),t.name,t.seconds,t.owner,t.count)}
    fmt.wprintfln(output,"  %-24s %10.3f s","(no zone)",importer.profile_unzoned(totals,seconds))
    fmt.wprintfln(output,"  %-24s %10.3f s","(total)",seconds)
    if lost>0 {fmt.wprintfln(output,"  %d zones were lost: the rings hold %d each",lost,importer.PROFILE_ZONES)}
}

// One line per asset written (id, kind, bytes and path) with what it holds
// under it, and how many there are.
@(private="file")
written_print :: proc(output:io.Writer,assets:[]importer.Written) {
    buffer:[32]u8
    kept:=0
    for written in assets {
        info,_:=asset.kind_info(written.kind)
        fmt.wprintfln(output,"%s %-8s %d %s",base.asset_id_format(written.id,buffer[:]),info.name,written.bytes,written.path)
        if written.detail!="" {fmt.wprintfln(output,"  %s",written.detail)}
        if written.kept {kept+=1}
    }
    if kept>0 {fmt.wprintfln(output,"%d assets, %d were already up to date",len(assets),kept)} else {fmt.wprintfln(output,"%d assets",len(assets))}
}
