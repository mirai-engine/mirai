package editor

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:thread"
import "core:time"
import "mirai:asset"
import "mirai:core"
import "mirai:cook/build"
import cook_cache "mirai:cook/cache"
import importer "mirai:cook/import"
import "mirai:cook/import/sources"
import ka "mirai:cook/kai"
import "mirai:cook/textures"
import "mirai:host"
import vcs "mirai:kai"
import "mirai:platform"
import "mirai:project"
import "mirai:std/base"
import "mirai:std/jobs"
import "mirai:std/serial"
import "mirai:store"
import "mirai:ui"

// Import from the content browser: a source file or folder anywhere on disk
// is imported into the assets of the project or plugin
// (sources.project_import), as mirai import does, with the formats and whole
// sources of plugins too (Import_Format_Provider, Import_Source_Provider). Its
// assets are written in the folder of the browser, or for a source in the
// assets, in its own folder. Importing it again writes over the files it
// wrote, keeping their ids. The Import button of the Assets tab and File >
// Import ask for the file; a file dropped on the window is imported the same
// way.
//
// The import runs in a thread of its own, with its own job system, while the
// editor goes on; the content browser shows the dot of what works. When it
// ends, between frames, the registry looks at what it wrote, what was loaded
// of it is read again and, when it wrote
// Surface programs, the programs of the project are published, so its
// materials show. One import runs at a time, and while it does nothing else
// writes assets (import_busy). It is no edit: undo does not take it back.
//
// A guest of a live session imports into a stage outside the project
// (live_stage_copy_imported): what it writes is not scanned, loaded or
// published, and the assets that differ go to the host as one proposal
// (live_submit). An import whose source writes anything but assets (programs)
// is not proposed.

DIALOG_IMPORT :: u32(0x4d494d50)
DIALOG_AI_REFERENCE :: u32(0x4d414952)
IMPORT_MESSAGE_BYTES :: 192

@(storage)
Importer :: struct {
    imports:int,   // files imported in this session
    message:[IMPORT_MESSAGE_BYTES]u8,message_length:int, // what the last one said
    running:^Import_Job,  // the import in its thread; nil when none runs
    status:Import_Status, // of the import that runs, or of the last one
    written:[dynamic]Import_Written, // what the last one that ended wrote
    warnings:[dynamic]string,        // what the last one that ended warned of
    zones:[dynamic]importer.Zone_Total, // of the last one that ended, when it was profiled
    publishing:time.Tick, // since the last one asked for its programs to be published, while they are; zero otherwise
    profiled:bool,        // the last one was profiled: the publication it asked for is a zone too
}

// An import of a source in a thread of its own. Its memory is that of
// allocator, which any thread can call.
Import_Job :: struct {
    thread:^thread.Thread,
    source:string,
    root:string,          // the project or plugin whose assets it writes
    folder:Maybe(string), // under those assets; nil: the parent of a source inside them, else their root
    claimed:bool,         // a plugin imports the source whole
    imports:sources.Library_Imports, // what the plugins give, prepared on the thread of the editor
    // A guest's import: root is its stage, assets the assets folder of the
    // project it reads, and the thread leaves the changes to propose, or the
    // problem that keeps them from it.
    stage:Live_Stage,
    assets:string,
    staged_from:Live_Stage_Assets, // what the guest's registry held of them when the import started
    changes:[dynamic]Live_Change,
    problem:string,
    plugin_formats:[]Import_Format_Provider, // with the format.data their prepare gave
    wholes:[]Source_Importer,                // with the state their prepare gave, in imports.wholes
    store:store.Store,    // the session's, whose caches the import uses
    team_cache_close:cook_cache.Team_Cache_Close, // ends options.cache_source: what the project's team gives and takes (cook/kai.team_cache_open)
    options:importer.Import_Options,
    allocator:mem.Allocator,
    started:time.Tick,
    profiled:bool,
    profile:base.Profile, // its zones, when profiled
    // What the thread leaves once done is set.
    report:importer.Import_Report,
    error:importer.Error,
    seconds:f64,
    done:bool,
}

// What asset.import_status gives (Import_Status_Result).
Import_Status :: struct {
    importing:bool,
    ok:bool,     // the last import that ended wrote its assets
    path:[API_PATH_BYTES]u8,  // the source
    scene:[API_PATH_BYTES]u8, // the scene a source imported whole wrote
    message:[IMPORT_MESSAGE_BYTES]u8,
    seconds:f64,   // from the request until the editor took what it wrote
    unzoned:f64,   // of seconds, those no zone of the thread that imports or of the editor covers, when profiled
}

Import_Written :: struct {
    id:base.Asset_Id,
    kind:asset.Fourcc,
    kept:bool,   // its file already was what the import gives
    path:string, // under the asset folder
}

@(private)
import_say :: proc(s:^Session,format:string,args:..any) {
    text:=fmt.tprintf(format,..args)
    s.importer.message_length=copy(s.importer.message[:],text)
    notify(s,text)
}

// Why nothing else may write assets now: an import is writing them; "" when
// none is.
import_busy :: proc(s:^Session) -> string {
    if s.importer==nil || s.importer.running==nil {return ""}
    job:=s.importer.running
    return fmt.tprintf("%s is being imported and writes assets; try again when it ends (asset.import_status)",filepath.base(job.source))
}

// Where what the user imports goes: the folder the browser is in.
@(private)
import_place :: proc(s:^Session) -> Maybe(string) {
    if s.content==nil || s.content.place_length==0 {return nil}
    return string(s.content.place[:s.content.place_length])
}

// The root of the registry folder is of, the project or a plugin, and
// where the folder is under its assets; false for a folder of the editor or
// of the engine, which takes no imports.
@(private)
import_root_of :: proc(s:^Session,r:^asset.Registry,folder:string) -> (root,rest:string,ok:bool) {
    for mount in r.mounts {
        if folder!=mount.prefix && !asset_path_inside(folder,mount.prefix) {continue}
        if strings.has_prefix(mount.prefix,".") || filepath.base(mount.folder)!=project.FOLDER_NAMES[.Assets] {return}
        return filepath.dir(mount.folder),folder[min(len(mount.prefix)+1,len(folder)):],true
    }
    if s.project_root=="" {return}
    return s.project_root,folder,true
}

// Starts importing a source file or folder from anywhere on disk into the
// project or plugin whose assets contain folder; false, with the reason
// shown, when it cannot. profiled records the zones of the import
// (importer.profile_totals) for asset.import_status. The settings are the
// defaults with what is given: rig has the rig, rig_crotch and rig_neck;
// image the use of an image, else what shows it or its name says (Image_Use.Auto);
// skeleton, when not zero, the skeleton of the project the clips of a model
// play on (Import_Settings.skeleton); front where a model stands facing.
import_file :: proc(s:^Session,source:string,folder:Maybe(string)=nil,profiled:=false,rig:Maybe(importer.Import_Settings)=nil,image:Maybe(importer.Image_Use)=nil,skeleton:base.Asset_Id={},front:Maybe(importer.Front)=nil) -> bool {
    a:=s.app.assets
    if a==nil || a.registry.root=="" {
        import_say(s,"There is no asset folder to import into")
        return false
    }
    if busy:=import_busy(s);busy!="" {
        import_say(s,"%s",busy)
        return false
    }
    if importer.unsafe_path(source) || !os.exists(source) {
        import_say(s,"%s does not exist: give the path of a file or a folder on disk",source)
        return false
    }
    origin:=importer.path_key(source)
    name:=filepath.base(origin)
    place,explicit:=folder.?
    if !explicit {
        if relative,inside:=asset.registry_relative(&a.registry,origin);inside {place=content_folder_of(relative)}
    }
    root,rest,rooted:=import_root_of(s,&a.registry,place)
    if !rooted {
        import_say(s,"%s is a folder of the editor or the engine: import into a folder of the project or of a plugin",place)
        return false
    }
    // A source a plugin imports whole goes before the formats, which may read its bytes too.
    whole,claimed:=import_whole(s,origin)
    kind:=sources.Source_Kind.None if claimed else sources.source_kind(origin,import_formats(s))
    switch {
    case kind==.None && !claimed:
        import_say(s,"%s is not a file the editor imports",name)
        return false
    case rig!=nil && kind!=.Model:
        import_say(s,"%s is not a model: only a model takes a rig",name)
        return false
    case skeleton!={} && kind!=.Model:
        import_say(s,"%s is not a model: only the clips of a model go on a skeleton",name)
        return false
    case front!=nil && kind!=.Model:
        import_say(s,"%s is not a model: only a model has a front",name)
        return false
    case image!=nil && kind!=.Image:
        import_say(s,"%s is not an image: only an image imported on its own takes a use; the textures of a model take theirs from its materials",name)
        return false
    }
    guest:=live_guest(s)
    if guest && importer.path_key(root)!=importer.path_key(s.project_root) {
        import_say(s,"%s is a folder of a plugin: a guest imports into the assets of the project",place)
        return false
    }
    allocator:=runtime.heap_allocator()
    job:=new(Import_Job,allocator)
    job^={allocator=allocator,started=time.tick_now(),profiled=profiled,claimed=claimed}
    job.store=s.store
    job.source=strings.clone(origin,allocator)
    if guest {
        context.allocator=allocator
        if !live_stage_open(&job.stage,"","mirai-import-*") {
            import_say(s,"%s: no folder outside the project could be made to import it",name)
            import_job_free(job)
            return false
        }
        // The stage is the root from the start, and the folder is always given: a
        // source inside the assets is not inside the stage's.
        job.root=strings.clone(job.stage.folder,allocator)
        job.assets=project.folder_path(root,.Assets,allocator)
        job.folder=strings.clone(rest,allocator)
        // A guest's assets may have no folder: the registry mounts them from the store.
        taken,ok:=Live_Stage_Assets{},false
        if r:=files_registry(s);r!=nil {taken,ok=live_stage_assets_take(r)}
        if !ok {
            import_say(s,"%s: the assets of the session could not be read to import it",name)
            import_job_free(job)
            return false
        }
        job.staged_from=taken
    } else {
        job.root=strings.clone(root,allocator)
        if explicit {job.folder=strings.clone(rest,allocator)}
    }
    if s.store.root!="" {job.options.store=&job.store}
    chosen:=&job.options.settings
    if use,given:=image.?;given {chosen.image=use}
    if wanted,given:=rig.?;given {chosen.rig,chosen.rig_crotch,chosen.rig_neck=wanted.rig,wanted.rig_crotch,wanted.rig_neck}
    if skeleton!={} {chosen.skeleton=skeleton}
    if stated,given:=front.?;given {chosen.front=stated}
    import_plugins_prepare(s,job,kind==.Model,whole if claimed else {})
    return import_job_start(s,job,"Importing %s",name)
}

// The formats and the whole importers of the plugins job imports with, with
// what their prepare gives: models takes the formats, whole the one importer
// that claims its source.
@(private)
import_plugins_prepare :: proc(s:^Session,job:^Import_Job,models:bool,whole:Source_Importer) {
    job.imports.world=s.info
    if models {
        found:[PROVIDER_CAPACITY]Import_Format_Provider
        plugins:=found[:provided_all(s,found[:])]
        job.plugin_formats=slice.clone(plugins,job.allocator)
        formats:=make([]importer.Format,len(plugins),job.allocator)
        for &provider,i in job.plugin_formats {
            if provider.prepare!=nil {provider.format.data=provider.prepare(job.options.store,job.root,s.info,job.allocator)}
            formats[i]=provider.format
        }
        job.imports.formats=formats
    }
    if whole.run!=nil {
        job.wholes=make([]Source_Importer,1,job.allocator)
        job.wholes[0]=whole
        wholes:=make([]sources.Whole_Source,1,job.allocator)
        wholes[0]={claims=whole.claims,run=whole.run}
        if whole.prepare!=nil {wholes[0].state=whole.prepare(job.options.store,job.root,s.info,job.allocator)}
        job.imports.wholes=wholes
    }
}

// Starts the thread of job, which is the import that runs once started; it
// is freed when it cannot start, with the reason shown.
@(private)
import_job_start :: proc(s:^Session,job:^Import_Job,format:string,args:..any) -> bool {
    if job.options.gpu==nil {job.options.gpu=&s.import_gpu}
    // What the machines of the project's team built is taken, and what the import builds is given,
    // through the team's cache on its server.
    if s.kai!=nil && s.kai.state!=nil && job.options.store!=nil {
        job.options.cache_source,job.team_cache_close=ka.team_cache_open(job.options.store,job.root)
    }
    job.thread=thread.create_and_start_with_poly_data(job,import_run)
    if job.thread==nil {
        import_say(s,"%s: no thread could be started to import it",filepath.base(job.source))
        import_job_free(job)
        return false
    }
    s.importer.running=job
    s.importer.status={importing=true}
    base.text_set(s.importer.status.path[:],job.source)
    import_say(s,format,..args)
    return true
}

// The import of job, in its thread: a job system of its own cooks on the
// cores the editor leaves.
@(private)
import_run :: proc(job:^Import_Job) {
    context.allocator=job.allocator
    defer runtime.default_temp_allocator_destroy(&runtime.global_default_temp_allocator_data)
    js:jobs.Job_System
    // A core stays with the editor, which keeps drawing.
    threaded:=jobs.system_init(&js,{threads=max(os.get_processor_core_count()-2,0),allocator=job.allocator})
    defer if threaded {jobs.system_destroy(&js)}
    if threaded {job.options.worker={system=&js,worker=jobs.OWNER}}
    defer job.options.worker={}
    if job.profiled && !importer.profile_begin(&job.profile,&job.options,job.allocator) {job.profiled=false}
    staged:=job.stage.folder!=""
    registry:asset.Registry
    if staged {
        problem:="The assets of the session could not be read to stage the import"
        if live_stage_registry(&registry,job.assets,&job.staged_from,&job.store) {
            problem=live_stage_copy_imported(&job.stage,&registry,job.folder.? or_else "",filepath.base(job.source))
        }
        if problem!="" {
            asset.registry_destroy(&registry)
            job.error={.Write,strings.clone(problem,job.allocator)}
            job.seconds=time.duration_seconds(time.tick_since(job.started))
            intrinsics.atomic_store(&job.done,true)
            return
        }
        // The clips of the import find their skeletons among the assets of the project, which it only reads.
        job.options.registry=&registry
    }
    report,error:=sources.project_import(job.root,job.source,job.folder,job.options,&job.imports,job.allocator)
    job.report=report
    if error.code!=.None {job.error={error.code,strings.clone(error.message,job.allocator)}}
    if staged {
        job.options.registry=nil
        asset.registry_destroy(&registry)
        if error.code==.None {import_stage_changes(job)}
    }
    job.seconds=time.duration_seconds(time.tick_since(job.started))
    intrinsics.atomic_store(&job.done,true)
}

@(private)
import_job_free :: proc(job:^Import_Job) {
    allocator:=job.allocator
    if job.thread!=nil {thread.destroy(job.thread)}
    importer.report_destroy(&job.report)
    delete(job.source,allocator)
    delete(job.root,allocator)
    {
        context.allocator=allocator
        live_stage_changes_free(&job.changes)
        live_stage_close(&job.stage)
        live_stage_assets_free(&job.staged_from)
    }
    delete(job.assets,allocator)
    delete(job.problem,allocator)
    if folder,given:=job.folder.?;given {delete(folder,allocator)}
    for provider in job.plugin_formats {
        if provider.prepare!=nil && provider.release!=nil {provider.release(provider.format.data,allocator)}
    }
    delete(job.plugin_formats,allocator)
    delete(job.imports.formats,allocator)
    for source,i in job.wholes {
        if source.prepare!=nil && source.release!=nil {source.release(job.imports.wholes[i].state,allocator)}
    }
    delete(job.wholes,allocator)
    delete(job.imports.wholes,allocator)
    delete(job.error.message,allocator)
    if job.profiled {base.profile_destroy(&job.profile)}
    if job.team_cache_close!=nil {job.team_cache_close(job.options.cache_source)}
    free(job,allocator)
}

// Takes what an import that ended wrote, on the thread of the editor.
// Between frames.
import_poll :: proc(s:^Session) {
    job:=s.importer.running
    if job==nil || !intrinsics.atomic_load(&job.done) {return}
    thread.join(job.thread)
    s.importer.running=nil
    defer import_job_free(job)
    name:=filepath.base(job.source)
    status:=&s.importer.status
    status.importing=false
    import_written_clear(s)
    // The thread of the import ended: the editor records on its ring.
    profile:=&job.profile if job.profiled else nil
    s.importer.profiled,s.importer.publishing=job.profiled,{}
    defer {
        status.seconds=time.duration_seconds(time.tick_since(job.started))
        if job.profiled {import_zones_take(s,profile)}
    }
    if job.stage.folder!="" {
        import_stage_propose(s,job,name)
        return
    }
    a:=s.app.assets
    // What it wrote is scanned, also after a failure that wrote some.
    if a!=nil {
        registry_zone:=base.profile_begin(profile,jobs.OWNER,"editor.registry")
        host.assets_scan(a)
        base.profile_end(registry_zone)
    }
    if job.error.code!=.None {
        import_say(s,"%s: %s",name,job.error.message)
        base.text_set(status.message[:],string(s.importer.message[:s.importer.message_length]))
        return
    }
    report:=&job.report
    if a!=nil {
        materials_zone:=base.profile_begin(profile,jobs.OWNER,"editor.materials")
        for entry in report.assets {
            if entry.kind==asset.KIND_MATERIAL {material_rebase(s,entry.id)}
        }
        base.profile_end(materials_zone)
        reload_zone:=base.profile_begin(profile,jobs.OWNER,"editor.reload")
        for entry in report.assets {host.assets_reload(a,entry.id)}
        base.profile_end(reload_zone)
    }
    if len(report.programs)>0 && s.build!=nil {
        programs_zone:=base.profile_begin(profile,jobs.OWNER,"editor.programs")
        programs_publish_request(s)
        base.profile_end(programs_zone)
        s.importer.publishing=time.tick_now()
    }
    if s.content!=nil {s.content.revision+=1}
    s.importer.imports+=1
    status.ok=true
    for warning in report.warnings {append(&s.importer.warnings,strings.clone(warning))}
    scene:=""
    for entry in report.assets {
        path:=entry.path
        if a!=nil {
            if file,found:=asset.registry_find(&a.registry,entry.id);found {path=file.path}
        }
        if collab_hosting(s) {collab_file_changed(s,path)}
        if entry.id==report.root && (entry.kind==asset.KIND_PREFAB || entry.kind==asset.KIND_SCENE) {scene=path}
        append(&s.importer.written,Import_Written{id=entry.id,kind=entry.kind,kept=entry.kept,path=strings.clone(path)})
    }
    switch {
    case scene!="":
        base.text_set(status.scene[:],scene)
        import_say(s,"Imported %s: the scene %s and %d assets, %d warnings, in %.1f s",name,scene,len(report.assets)-1,len(report.warnings),job.seconds)
    case:
        import_say(s,"Imported %s: %d assets",name,len(report.assets))
    }
    base.text_set(status.message[:],string(s.importer.message[:s.importer.message_length]))
    for warning in report.warnings {log.warn(warning)}
}

// What a guest's import wrote in its stage that differs from the project, in
// its thread: assets only.
@(private)
import_stage_changes :: proc(job:^Import_Job) {
    if len(job.report.programs)>0 {
        job.problem=strings.clone("it generates programs for the shaders of the project, which a guest does not propose yet",job.allocator)
        return
    }
    changes,skipped,_,problem:=live_stage_changes(&job.stage,import_stage_asset,job.allocator)
    job.changes=changes
    switch {
    case problem!="": job.problem=strings.clone(problem,job.allocator)
    case skipped>0: job.problem=fmt.aprintf("it writes %d files outside the assets, which a guest does not propose",skipped,allocator=job.allocator)
    }
}

@(private)
import_stage_asset :: proc(path:string) -> bool {
    names:=project.FOLDER_NAMES
    return strings.has_prefix(path,names[.Assets]) && len(path)>len(names[.Assets]) && path[len(names[.Assets])]=='/'
}

// Proposes to the host what a guest's import that ended wrote; nothing of it
// reaches the assets of the project here.
@(private)
import_stage_propose :: proc(s:^Session,job:^Import_Job,name:string) {
    status:=&s.importer.status
    defer base.text_set(status.message[:],string(s.importer.message[:s.importer.message_length]))
    switch {
    case job.error.code!=.None:
        import_say(s,"%s: %s",name,job.error.message)
    case job.problem!="":
        import_say(s,"%s was not proposed to the host: %s",name,job.problem)
    case len(job.changes)==0:
        status.ok=true
        import_say(s,"Imported %s: the project already holds what it gives",name)
    case !live_guest(s):
        import_say(s,"%s was not proposed: the session ended",name)
    case:
        if why:=live_submit(s,.Import,job.changes[:]);why!="" {
            import_say(s,"%s was not proposed to the host: %s",name,why)
            return
        }
        status.ok=true
        for warning in job.report.warnings {append(&s.importer.warnings,strings.clone(warning))}
        import_say(s,"Sent %s to the host for approval (%d %s, %d %s)",name,len(job.changes),len(job.changes)==1?"asset":"assets",len(job.report.warnings),len(job.report.warnings)==1?"warning":"warnings")
    }
}

// Waits for an import that runs and lets go of what the last one wrote:
// when the editor ends.
import_end :: proc(s:^Session) {
    if job:=s.importer.running;job!=nil {
        thread.join(job.thread)
        s.importer.running=nil
        import_job_free(job)
    }
    textures.gpu_context_destroy(&s.import_gpu)
    import_written_clear(s)
    delete(s.importer.written)
    delete(s.importer.warnings)
    delete(s.importer.zones)
    s.importer.written,s.importer.warnings,s.importer.zones=nil,nil,nil
}

@(private)
import_written_clear :: proc(s:^Session) {
    for w in s.importer.written {delete(w.path)}
    clear(&s.importer.written)
    for w in s.importer.warnings {delete(w)}
    clear(&s.importer.warnings)
    for z in s.importer.zones {delete(z.name)}
    clear(&s.importer.zones)
    s.importer.status.unzoned=0
}

@(private)
import_zones_take :: proc(s:^Session,profile:^base.Profile) {
    totals,_:=importer.profile_totals(profile,context.temp_allocator)
    // The names of the zones of plugins live in their libraries, which a build replaces.
    for &t in totals {t.name=strings.clone(t.name)}
    append(&s.importer.zones,..totals)
    s.importer.status.unzoned=importer.profile_unzoned(totals,s.importer.status.seconds)
}

// A publication of programs ended: when the last import asked for it, its
// seconds are a zone of that import, after the others, on a thread of its own.
@(private)
import_programs_published :: proc(s:^Session) {
    if s.importer==nil || s.importer.publishing=={} {return}
    if s.importer.profiled {
        seconds:=time.duration_seconds(time.tick_since(s.importer.publishing))
        append(&s.importer.zones,importer.Zone_Total{name=strings.clone("programs.publish"),seconds=seconds,count=1})
    }
    s.importer.publishing={}
}

// While an import runs: the dot of what works and the source it imports.
@(private)
import_working :: proc(s:^Session) -> bool {
    if s.importer==nil {return false}
    job:=s.importer.running
    if job==nil {return false}
    ctx:=s.gui.ctx
    if ui.box(ctx,{width=ui.GROW,height=ui.fixed(ui.metric(ctx,"row")),gap=8,align_y=.Center}) {
        pulse_dot(ctx,ui.tone(ctx,"accent"),true)
        ui.label(ctx,fmt.tprintf("Importing %s",filepath.base(job.source)),ui.metric(ctx,"font_small"),ui.tone(ctx,"text"))
    }
    return true
}

// A format of models a plugin adds: its files import as those of the engine,
// in the editor and in mirai import (import_library).
Import_Format_Provider :: struct {
    format:importer.Format,
    // Before a model is imported: the options of the format for it
    // (Format.data), in allocator; nil keeps format.data. cache: the store
    // whose caches the import uses, nil for none; root: the project or plugin
    // the import is for; info: the types of its game.
    prepare:proc(cache:^store.Store,root:string,info:^core.World_Info,allocator:mem.Allocator) -> rawptr,
    release:proc(data:rawptr,allocator:mem.Allocator), // of what prepare gave, once the import ended
}

// A source a plugin imports whole with importer.Outputs, the one source of
// every asset it makes (an Unreal map: a scene and the meshes, materials and
// textures it names, the packages it reads being its inputs), in the editor
// and in mirai import (import_library). It is read where it is.
Source_Importer :: struct {
    name:string, // "Unreal maps": its filter in the file dialog and in messages, and the importer its assets record
    version:u16, // the format version its run gives importer.import_version
    extensions:[importer.FORMAT_EXTENSIONS]string, // lower case, with the dot, "" after the last
    claims:proc(path:string,head:[]u8) -> bool,    // head: up to importer.SNIFF_BYTES from the start of the file
    // Before the import starts: what run needs, in allocator; nil for
    // nothing. cache, root and info as Import_Format_Provider.prepare has them.
    prepare:proc(cache:^store.Store,root:string,info:^core.World_Info,allocator:mem.Allocator) -> rawptr,
    // In the thread of the import, with a job system of its own in
    // options.worker.
    run:sources.Whole_Run,
    release:proc(state:rawptr,allocator:mem.Allocator), // of what prepare gave, once the import ended
}
Import_Source_Provider :: struct {source:Source_Importer}

// The formats of models the editor imports: those of the engine and those of
// the plugins of the library in use.
@(private)
import_formats :: proc(s:^Session) -> []importer.Format {
    found:[PROVIDER_CAPACITY]Import_Format_Provider
    out:=make([dynamic]importer.Format,0,len(sources.FORMATS)+PROVIDER_CAPACITY,context.temp_allocator)
    append(&out,..sources.FORMATS[:])
    for provider in found[:provided_all(s,found[:])] {append(&out,provider.format)}
    return out[:]
}

// What import_library holds until its release.
@(private="file")
Import_Library_Held :: struct {
    library:host.Project_Library,
    providers:[]Import_Format_Provider,
    formats:[]importer.Format,
    importers:[]Source_Importer,
    wholes:[]sources.Whole_Source,
    allocator:mem.Allocator,
}

// The formats of models and the importers of whole sources the plugins of
// the project at root add, prepared with the store s, and the types of its
// game, from the library of its editor (sources.Library): what mirai import
// imports its sources with. From that of its engine plugins alone while the
// tool leaves it (project.import_project).
import_library :: proc(root:string,s:^store.Store,allocator:mem.Allocator) -> (imports:sources.Library_Imports) {
    alone:=project.import_project(root,context.temp_allocator)
    from:=alone if os.is_file(project.path(alone,project.PROJECT_FILE,allocator=context.temp_allocator)) else root
    return import_library_of(from,root,s,allocator)
}

@(private="file")
import_library_of :: proc(from,root:string,s:^store.Store,allocator:mem.Allocator) -> (imports:sources.Library_Imports) {
    path:=project.project_library(from,"editor",context.temp_allocator)
    if !os.is_file(path) {
        imports.problem="the project has no built editor library, where the importers of its plugins and the types of its game are: mirai build editor builds it"
        return
    }
    held:=new(Import_Library_Held,allocator)
    held.allocator=allocator
    library,error:=host.project_library_load(path)
    if error!=.None {
        imports.problem=host.library_error_text(error,path)
        return
    }
    held.library=library
    found:[PROVIDER_CAPACITY]Import_Format_Provider
    held.providers=slice.clone(found[:provided_in(&held.library.info,found[:])],allocator)
    held.formats=make([]importer.Format,len(held.providers),allocator)
    for provider,i in held.providers {
        held.formats[i]=provider.format
        if provider.prepare!=nil {held.formats[i].data=provider.prepare(s,root,&held.library.info,allocator)}
    }
    claimed:[PROVIDER_CAPACITY]Import_Source_Provider
    count:=provided_in(&held.library.info,claimed[:])
    held.importers=make([]Source_Importer,count,allocator)
    held.wholes=make([]sources.Whole_Source,count,allocator)
    for provider,i in claimed[:count] {
        held.importers[i]=provider.source
        held.wholes[i]={claims=provider.source.claims,run=provider.source.run}
        if provider.source.prepare!=nil {held.wholes[i].state=provider.source.prepare(s,root,&held.library.info,allocator)}
    }
    imports.formats=held.formats
    imports.wholes=held.wholes
    imports.world=&held.library.info
    imports.state=held
    imports.release=proc(state:rawptr) {
        held:=(^Import_Library_Held)(state)
        for provider,i in held.providers {
            if provider.prepare!=nil && provider.release!=nil {provider.release(held.formats[i].data,held.allocator)}
        }
        for source,i in held.importers {
            if source.prepare!=nil && source.release!=nil {source.release(held.wholes[i].state,held.allocator)}
        }
        host.project_library_unload(&held.library)
    }
    return
}

// import_library of the project at root with the library of its editor
// built first from its files as they are, against the binaries of the engine
// this program runs. problem: why it could not be built, and what to do.
import_library_built :: proc(root:string,s:^store.Store,allocator:mem.Allocator) -> sources.Library_Imports {
    opened,open_error:=project.open(root,project.engine_root_find("",context.temp_allocator))
    if open_error.code!=.None {
        return {problem=fmt.aprintf("the library of its editor, where the importers of its plugins are, could not be built: %s",project.error_text(root,open_error,context.temp_allocator),allocator=allocator)}
    }
    defer project.close(&opened)
    runs,_:=os.get_executable_directory(context.temp_allocator)
    job:=build.job_run({project=&opened,target=.Editor,dev=build.ENGINE_MODE_HERE==.Dev,engine=build.ENGINE_MODE_HERE,runs=runs})
    defer build.job_destroy(job)
    if result:=&job.result;result.status==.Failed {
        text:=result.text
        for d in result.diagnostics {
            if d.severity==.Error {text=fmt.tprintf("%s(%d:%d) %s",d.file,d.line,d.column,d.message);break}
        }
        if text=="" {text=fmt.tprintf("%v",result.failure)}
        return {problem=fmt.aprintf("the library of its editor, where the importers of its plugins are, could not be built (%s): fix that and run mirai build editor %s",text,root,allocator=allocator)}
    }
    return import_library_of(root,root,s,allocator)
}

// The importer of a plugin that claims source whole.
@(private)
import_whole :: proc(s:^Session,source:string) -> (whole:Source_Importer,claimed:bool) {
    if importer.unsafe_path(source) || os.is_dir(source) {return}
    buffer:[importer.SNIFF_BYTES]u8
    head,_,error:=serial.file_read_head(source,buffer[:])
    if error!=.None {return}
    found:[PROVIDER_CAPACITY]Import_Source_Provider
    for provider in found[:provided_all(s,found[:])] {
        if provider.source.claims!=nil && provider.source.run!=nil && provider.source.claims(source,head) {return provider.source,true}
    }
    return
}

// "obj;gltf;glb": the extensions of a file dialog filter.
@(private)
dialog_patterns :: proc(extensions:[]string,b:^strings.Builder) -> string {
    for extension in extensions {
        if extension=="" {continue}
        if strings.builder_len(b^)>0 {strings.write_byte(b,';')}
        strings.write_string(b,extension[1:])
    }
    return strings.to_string(b^)
}

// The dialog that asks for the file to import.
import_ask :: proc(s:^Session) {
    models:=strings.builder_make(context.temp_allocator)
    for &format in import_formats(s) {dialog_patterns(format.extensions[:],&models)}
    images,sounds,fonts:=strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator),strings.builder_make(context.temp_allocator)
    image_extensions,sound_extensions,font_extensions:=project.IMAGE_EXTENSIONS,project.SOUND_EXTENSIONS,project.FONT_EXTENSIONS
    filters:=make([dynamic]platform.Dialog_Filter,context.temp_allocator)
    append(&filters,
        platform.Dialog_Filter{"Models",strings.to_string(models)},{"Images",dialog_patterns(image_extensions[:],&images)},{"Sounds",dialog_patterns(sound_extensions[:],&sounds)},
        {"Fonts",dialog_patterns(font_extensions[:],&fonts)},{"Prompt packs","json"},
    )
    found:[PROVIDER_CAPACITY]Import_Source_Provider
    for &provider in found[:provided_all(s,found[:])] {
        patterns:=strings.builder_make(context.temp_allocator)
        append(&filters,platform.Dialog_Filter{provider.source.name,dialog_patterns(provider.source.extensions[:],&patterns)})
    }
    if !platform.dialog_show(s.app.platform,{kind=.Open_File,tag=DIALOG_IMPORT,filters=filters[:]}) {notify(s,"A file dialog is already open")}
}

// The answer of the dialog and the files dropped on the window in this frame.
@(private)
import_frame :: proc(s:^Session) {
    p:=s.app.platform
    if p==nil || s.app.assets==nil {return}
    answer:=platform.dialog_result(p)
    if answer.tag==DIALOG_IMPORT && answer.state==.Accepted {import_file(s,answer.path,folder=import_place(s))}
    if answer.tag==DIALOG_AI_REFERENCE && answer.state==.Accepted {ai_reference_add(s,answer.path)}
    for event in platform.input_events(p) {
        if drop,dropped:=event.(platform.Drop_Event);dropped {
            path:=platform.input_dropped(p,int(drop.index))
            if path=="" {continue}
            // An image dropped on the chat is a reference for the next message, not an asset.
            if ai_chat_holds(s.ai,drop.position) && ai_reference_image(path) {
                ai_reference_add(s,path)
                continue
            }
            import_file(s,path,folder=import_place(s))
        }
    }
}
