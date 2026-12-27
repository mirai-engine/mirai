package importer

import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:hash"
import "core:math/linalg"
import "core:mem"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "mirai:asset"
import "mirai:cook/cache"
import "mirai:cook/movie"
import "mirai:cook/textures"
import "mirai:project"
import anim "mirai:std/anim"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"
import "mirai:std/serial"

Written :: struct {
    id:base.Asset_Id,
    kind:asset.Fourcc,
    name:string,
    path:string,   // its file in the folder of the outputs
    source:string, // the source as imports name it
    bytes:int,
    detail:string, // what it holds, for a report: levels and colliders of a mesh, format and size of a texture
    kept:bool,     // its file was already what the import makes: nothing was built or written
}

Import_Report :: struct {
    assets:[dynamic]Written,
    warnings:[dynamic]string,
    programs:[dynamic]string, // the programs whose files the import changed, which the editor publishes after importing
    // The asset of each mesh, material and image of the model, by row; zero for an image that was not written.
    mesh_ids,material_ids,image_ids,skeleton_ids:[]base.Asset_Id,
    animation_id:base.Asset_Id,
    // The prefab of a model, the owner its parts name: the id of the one an
    // import of the source wrote before, else a new one, and the file it is
    // written to: in the folder of the outputs, or for Outputs the file
    // output_written takes. Zero for a model without nodes. import_source
    // writes it, with prefab_info.
    prefab:base.Asset_Id,
    prefab_path:string,
    prefab_info:asset.Import_Info,
    root:base.Asset_Id, // of an import with outputs, the asset output_root named, which the others are parts of; zero for none
    settings:Import_Settings, // what the source was imported with
    allocator:mem.Allocator,
}

report_destroy :: proc(report:^Import_Report) {
    for written in report.assets {
        delete(written.name,report.allocator)
        delete(written.path,report.allocator)
        delete(written.source,report.allocator)
        delete(written.detail,report.allocator)
    }
    for warning in report.warnings {delete(warning,report.allocator)}
    for program in report.programs {delete(program,report.allocator)}
    delete(report.assets)
    delete(report.warnings)
    delete(report.programs)
    delete(report.mesh_ids,report.allocator)
    delete(report.material_ids,report.allocator)
    delete(report.image_ids,report.allocator)
    delete(report.skeleton_ids,report.allocator)
    delete(report.prefab_path,report.allocator)
    report^={}
}

// A report whose lists live in allocator.
report_init :: proc(report:^Import_Report,allocator:=context.allocator) {
    report.allocator=allocator
    report.assets.allocator=allocator
    report.warnings.allocator=allocator
    report.programs.allocator=allocator
}

// Moves what src lists (assets, warnings and programs) to the end of dst and
// destroys src; both live in the same allocator.
report_take :: proc(dst,src:^Import_Report) {
    append(&dst.assets,..src.assets[:])
    append(&dst.warnings,..src.warnings[:])
    append(&dst.programs,..src.programs[:])
    clear(&src.assets);clear(&src.warnings);clear(&src.programs)
    report_destroy(src)
}

// A source path as imports name it: the name of its file, the same on every
// machine.
source_path :: proc(path:string,allocator:=context.temp_allocator) -> string {
    return strings.clone(filepath.base(path_key(path)),allocator)
}

@(private)
read_whole :: proc(path:string) -> ([]u8,serial.File_Error) {
    if unsafe_path(path) {return nil,.Not_Found}
    return serial.file_read(path,context.temp_allocator,limit=MAX_SOURCE_BYTES)
}

@(private)
Writer :: struct {
    options:Import_Options,
    gpu:textures.Gpu_Context,
    folder:string,               // the folder of the outputs: under Import_Options.documents
    registry:^asset.Registry,    // the assets of the root, where the clips of a document find their skeletons; nil without one
    types:asset.Types,
    report:^Import_Report,
    backups:Document_Backups,    // the files the import wrote over, given back on a failure, and those it made
    names:map[string]bool,       // files of the folder the parts took, in lower case
    path:string,                 // the source
    origin:string,               // the source as an absolute path with forward slashes
    source:string,               // the source as imports name it (source_path)
    outputs:[dynamic]Output,     // what the import gives
    paths:[dynamic]string,       // the scratch file of each of outputs
    targets:[dynamic]string,     // the file of each of outputs in the folder of the outputs
    followed:map[base.Asset_Id]string, // paths of the skeletons written, which clips follow onto
    scratch:string,              // the folder parts are written in before they move to their files
    version:u32,                 // import_version of what reads the source
    owner:base.Asset_Id,         // of the parts: the prefab of a model
    whole:bool,                  // writes a model for Outputs: its prefab and clips are parts by their names
    given:int,                   // of outputs, those a part of the same kind, name and origin is (parts_plan)
    origins:[dynamic]string,     // the origin of each of outputs (Part.origin)
    programs:map[string]u64,     // the programs of the import in the shaders of the root, by name: the hash of their text (writer_program)
    helpers:map[string]string,   // the shader files of the plugins that only import, by name: where they are (program_helpers)
    helpers_read:bool,
    rng:base.Rng,
    allocator:mem.Allocator,
    keep:mem.Allocator,          // what lives as long as the writer: the temp allocator it began in
    error:Error,
}

// The message goes to the allocator of the writer: the temp one where the
// failure happens may be the one that ran out of memory.
@(private)
writer_fail :: proc(w:^Writer,code:Error_Code,format:string,args:..any) -> bool {
    if w.error.code==.None {w.error=error_make(code,format,..args,allocator=w.allocator)}
    return false
}

// The failure of the writer, its message moved to allocator.
@(private)
writer_error :: proc(w:^Writer,allocator:mem.Allocator) -> Error {
    error:=Error{w.error.code,fmt.aprintf("%s",w.error.message,allocator=allocator)}
    delete(w.error.message,w.allocator)
    w.error.message=""
    return error
}

@(private)
writer_warn :: proc(w:^Writer,format:string,args:..any) {
    append(&w.report.warnings,fmt.aprintf(format,..args,allocator=w.allocator))
}

// Lists an output written to its file in the report.
@(private)
record :: proc(w:^Writer,output:int,name:string,detail:="",kept:=false) {
    o:=w.outputs[output]
    path:=w.targets[output]
    size:int
    if info,error:=os.stat(path,context.temp_allocator);error==nil {size=int(info.size)}
    clone,_:=strings.clone(path,w.allocator)
    named,_:=strings.clone(name,w.allocator)
    from,_:=strings.clone(w.source,w.allocator)
    described,_:=strings.clone(detail,w.allocator)
    append(&w.report.assets,Written{id=o.id,kind=o.kind,name=named,path=clone,source=from,bytes=size,detail=described,kept=kept})
    progress_written(w.options.progress)
}

@(private)
save_failed :: proc(w:^Writer,error:asset.Error,path:string) -> bool {
    return writer_fail(w,.Write,"%s could not be written: %v",path,error)
}

@(private)
import_info :: proc(source:string,name:string,index:int,size:u64,hash:u64,settings:u64,version:u32) -> asset.Import_Info {
    info:=asset.Import_Info{index=i32(index),source_size=size,source_hash=hash,importer_version=version,settings_hash=settings}
    asset.text_set(info.source[:],source)
    asset.text_set(info.name[:],name)
    asset.text_set(info.importer[:],IMPORTER_NAME)
    return info
}

// Whether the file of an output already is what the import makes, to keep
// without building it: the asset id of kind in the version it is written in
// now, with owner, made from one of expected, which records what decides its
// bytes (the image of a texture and its encoders, the mesh as read and what
// builds it). Never with rebuild. Reads the file alone: any thread, with types
// of its own.
@(private)
writer_reuse :: proc(w:^Writer,types:^asset.Types,target:string,id:base.Asset_Id,kind:asset.Fourcc,owner:base.Asset_Id,expected:..asset.Import_Info) -> bool {
    if w.options.rebuild {return false}
    known,_:=asset.kind_info(kind)
    header,recorded,imported,error:=asset.import_peek(target,types)
    return error==.None && imported && header.id==id && header.kind==kind && header.kind_version==known.version && header.owner==owner && slice.contains(expected,recorded)
}

// Writes the name of a material as the label of a slot: whole where it fits,
// else its start and a hash of all of it, which tells apart long names that
// start alike.
@(private)
slot_label_set :: proc(field:[]u8,name:string) {
    if base.text_set(field,name) {return}
    HASH_BYTES :: len("_h00000000")
    start:=name[:base.text_fit(name,len(field)-1-HASH_BYTES)]
    base.text_format(field,"%s_h%08x",start,hash.fnv32a(transmute([]u8)name))
}

// The slots of a mesh as its file stores them, naming the materials by row; in
// the temp allocator.
@(private="file")
mesh_slots :: proc(mesh:^Imported_Mesh,material_ids:[]base.Asset_Id) -> []asset.Material_Slot {
    slots:=make([]asset.Material_Slot,len(mesh.slots),context.temp_allocator)
    for slot,at in mesh.slots {
        slots[at].id=slot.id
        slot_label_set(slots[at].label[:],slot.label)
        if slot.material>=0 {slots[at].material=material_ids[slot.material]}
    }
    return slots
}

// What the Import_Info of a mesh records: as its source, the mesh as read
// (content, mesh_content_hash) with its slots, joints and skeleton, and the
// bytes of its vertices and indices as its size; as its settings, what
// builds it (mesh_build_hash).
@(private="file")
mesh_info :: proc(source:string,mesh:^Imported_Mesh,index:int,content:u64,slots:[]asset.Material_Slot,skeleton:base.Asset_Id,settings:Import_Settings,version:u32) -> asset.Import_Info {
    hash:=base.hash_combine(content,base.hash64(mem.slice_to_bytes(slots)))
    hash=base.hash_combine(hash,base.hash64(mem.slice_to_bytes(mesh.joints)))
    skeleton:=skeleton
    hash=base.hash_combine(hash,base.hash64(mem.ptr_to_bytes(&skeleton)))
    size:=u64(len(mesh.vertices)*size_of(asset.Vertex)+len(mesh.indices)*size_of(u32))
    return import_info(source,mesh.name,index,size,hash,mesh_build_hash(settings),version)
}

// What the source gives a material, its maps naming the textures of the
// images by row.
@(private)
material_given :: proc(material:^Imported_Material,image_ids:[]base.Asset_Id) -> asset.Material_Info {
    info:=material.info
    for slot in asset.Material_Map_Kind {
        if row:=material.images[slot];row>=0 {material_map(&info,slot).texture=image_ids[row]}
    }
    return info
}

// The parameters the source gives a material, their textures named by the
// images by row; in the temp allocator.
@(private)
material_given_parameters :: proc(material:^Imported_Material,image_ids:[]base.Asset_Id) -> []asset.Material_Parameter {
    parameters:=make([]asset.Material_Parameter,len(material.parameters),context.temp_allocator)
    for parameter,i in material.parameters {
        parameters[i]=parameter
        parameters[i].overlay=0
        if i<len(material.parameter_images) && material.parameter_images[i]>=0 {parameters[i].texture=image_ids[material.parameter_images[i]]}
    }
    return parameters
}

@(private)
Texture_Job :: struct {
    name,input:string,
    bytes:[]u8,       // encoded, or the texels of an image the format made
    made:textures.Source,   // of those texels; width 0 for an encoded image
    make:Image_Make,        // of an image only its format decodes
    size:u64,
    hash:u64,
    srgb,normal_map,green_down,vectors,keep_precision:bool,
    alpha_cutoff:f32,
    alpha_fill:f32,
    channels:textures.Channels,
    index:int,
    version:u32,
}

// What a texture is built from and how: two images of an import with the same
// content are one texture (parts_plan). Its bytes, the texels they are when
// the format made them, what decodes them and the build options.
@(private)
texture_content :: proc(w:^Writer,job:Texture_Job) -> u64 {
    hash:=base.hash64(transmute([]u8)path_key(job.input)) if job.input!="" else job.hash
    key:=textures.cache_key_build(hash,job.made,texture_options(w,job))
    return base.hash_combine(key,u64(uintptr(rawptr(job.make))))|1
}

@(private)
texture_options :: proc(w:^Writer,job:Texture_Job) -> textures.Build_Options {
    return image_build_options({srgb=job.srgb,normal_map=job.normal_map,green_down=job.green_down,vectors=job.vectors,alpha_cutoff=job.alpha_cutoff,alpha_fill=job.alpha_fill,keep_precision=job.keep_precision,channels=job.channels},w.options.settings)
}

// Builds one texture of source as output, or keeps its file when it already
// is that texture, and moves it to its file; false when the image cannot be
// turned into one (a warning says why) or it cannot be written (the writer
// failed).
@(private)
write_texture :: proc(w:^Writer,job:Texture_Job,output:int,owner:base.Asset_Id,source:string) -> bool {
    out:=texture_write(w,job,w.outputs[output].id,owner,w.paths[output],w.targets[output],source,w.options.worker)
    return texture_written(w,job,out,output)
}

// What building and saving a texture gave, for its writer to record.
@(private)
Texture_Write :: struct {
    kept:bool, // its file already was this texture
    format:asset.Texture_Format,
    width,height,mips:int,
    built:textures.Error,
    saved:asset.Error,
    read:serial.File_Error,
}

// Builds a texture and writes it to path as write_texture does, or finds that
// target already is it (writer_reuse), without changing w: on worker, so that
// the textures of a model are written on the job system at once.
@(private)
texture_write :: proc(w:^Writer,job:Texture_Job,id,owner:base.Asset_Id,path,target,source:string,worker:jobs.Worker_Ref) -> (out:Texture_Write) {
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch,block_size=64<<10,out_band_size=64<<10)
    defer mem.dynamic_arena_destroy(&scratch)
    context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
    job:=job
    if job.input!="" {
        job.bytes,out.read=read_whole(job.input)
        if out.read!=.None {return}
        job.size,job.hash=u64(len(job.bytes)),base.hash64(job.bytes)
    }
    import_options:=w.options
    import_options.worker=worker
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    defer asset.types_destroy(&types)
    options:=texture_options(w,job)
    info:=import_info(source,job.name,job.index,job.size,job.hash,textures.settings_hash(options),job.version)
    if writer_reuse(w,&types,target,id,asset.KIND_TEXTURE,owner,info) {
        file:asset.Asset
        if asset.asset_load(&file,target,context.temp_allocator)==.None {
            defer asset.asset_close(&file)
            if view,error:=asset.texture_view(&file,&types);error==.None {
                return {kept=true,format=view.info.format,width=int(view.info.width),height=int(view.info.height),mips=len(view.mips)}
            }
        }
    }
    cooked:Cooked_Texture
    texture_cook(job.bytes,job.hash,job.made,options,import_options,&cooked,context.allocator,job.make)
    defer mem.dynamic_arena_destroy(&cooked.arena)
    out.built=cooked.error
    if cooked.error!=.None {return}
    built:=&cooked.built
    desc:=textures.built_desc(built,id,&info)
    desc.owner=owner
    out.format,out.width,out.height,out.mips=built.format,built.width,built.height,len(built.mips)
    zone(import_options,"texture.save")
    out.saved=asset.texture_save(path,&types,desc)
    return
}

// Moves what texture_write gave to its file and records it; false, with a
// warning, for an image that does not become a texture, or with the writer
// failed.
@(private)
texture_written :: proc(w:^Writer,job:Texture_Job,out:Texture_Write,output:int) -> bool {
    switch {
    case out.read==.Not_Found:
        writer_warn(w,"image %s: the file %s does not exist",job.name,job.input)
        return false
    case out.read!=.None:
        writer_warn(w,"image %s: the file %s could not be read: %v",job.name,job.input,out.read)
        return false
    case out.built==.Too_Large:
        writer_warn(w,"image %s is not used: a side is above the %d texels a texture holds; scale it down in the source",job.name,asset.TEXTURE_MAX_SIZE)
        return false
    case out.built==.Gpu:
        return writer_fail(w,.Write,"image %s: %s",job.name,textures.GPU_ERROR)
    case out.built!=.None:
        writer_warn(w,"image %s is not used: %v",job.name,out.built)
        return false
    case out.saved!=.None:
        return writer_fail(w,.Write,"image %s could not be written to %s: %v",job.name,w.paths[output],out.saved)
    }
    if !out.kept && !writer_put(w,output,w.paths[output]) {return false}
    record(w,output,job.name,texture_detail(out.format,out.width,out.height,out.mips),kept=out.kept)
    return true
}

// The textures of parts not given already, written as write_texture writes
// them, each a job of the job system of worker: into out by row.
@(private)
textures_write :: proc(w:^Writer,texture_jobs:[]Texture_Job,parts:[]Part,source:string,out:[]Texture_Write,worker:jobs.Worker_Ref) {
    Work :: struct {w:^Writer,items:[]Texture_Job,parts:[]Part,source:string,out:[]Texture_Write,worker:jobs.Worker_Ref}
    work:=Work{w,texture_jobs,parts,source,out,worker}
    run :: proc(work:^Work,first,last:int,worker:int) {
        ref:=jobs.worker_ref_at(work.worker,worker)
        if js:=ref.system;js!=nil {context.allocator=js.allocator}
        for i in first..<last {
            part:=work.parts[i]
            if part.given {continue}
            work.out[i]=texture_write(work.w,work.items[i],part.id,part.owner,part.path,part.target,work.source,ref)
        }
    }
    if js:=worker.system;js!=nil {
        jobs.parallel_for(js,worker.worker,len(texture_jobs),1,run,&work)
    } else {
        run(&work,0,len(texture_jobs),worker.worker)
    }
}

// "BC1 512x512, 10 mips": what a texture holds.
@(private="file")
texture_detail :: proc(format:asset.Texture_Format,width,height,mips:int) -> string {
    return fmt.tprintf("%v %dx%d, %d mips",format,width,height,mips)
}

// Starts the writes of the import of the source at path (writer_source).
// folder: under the folder of the documents, where the documents of a first
// import go ("" in it).
@(private)
writer_init :: proc(w:^Writer,path,folder:string,options:Import_Options,report:^Import_Report,allocator:mem.Allocator) -> bool {
    w^={options=options,report=report,allocator=allocator,version=import_version(0)}
    w.programs.allocator,w.helpers.allocator=allocator,allocator
    if w.options.gpu==nil {w.options.gpu=&w.gpu}
    w.followed.allocator=context.temp_allocator
    // From the system: imports in one process can begin in the same tick with
    // the writer at the same address, and their new ids must still differ.
    seed:[2]u64
    crypto.rand_bytes(mem.slice_to_bytes(seed[:]))
    w.rng=base.rng_make(seed[0],seed[1])
    asset.types_init(&w.types)
    zone(options,"import.scan")
    return writer_source(w,path,folder)
}

// Writes the prefab into the same transaction as its parts. The callback
// receives the scratch path and returns a problem in the temp allocator.
Prefab_Write :: #type proc(model:^Imported_Model,report:^Import_Report,options:Import_Options,
    name,path:string) -> (entities:int,problem:string)

// Writes the meshes, materials, textures, skeletons and clips of a model as
// files of the folder of the outputs, under model.folder: <name>.mesh,
// <name>.mat and so on. Importing a source again writes over the files it
// wrote and keeps their ids (identity.odin); a document follows its file
// (documents.odin). The parts name the prefab of the model as their owner
// (Import_Report.prefab), which import_source writes. A mesh or a texture
// whose file already is what the import makes is kept as it is
// (Written.kept), unless options.rebuild. A failure gives back what this
// call wrote over and records nothing.
import_write :: proc(model:^Imported_Model,options:Import_Options={},allocator:=context.allocator,
    prefab:Prefab_Write=nil) -> (report:Import_Report,error:Error) {
    caller:=context.temp_allocator
    if error=model_basis_validate(model,caller);error.code!=.None {return}
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch,block_size=1<<20,out_band_size=1<<20)
    defer mem.dynamic_arena_destroy(&scratch)
    context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
    report_init(&report,allocator)

    w:Writer
    ok:=writer_init(&w,model.source,model.folder,options,&report,allocator)
    defer writer_close(&w)
    if ok {
        ok=model_begin(&w,model) && write_model(&w,model,prefab) && writer_finish(&w)
    }
    if !ok {
        writer_rollback(&w)
        error=writer_error(&w,caller)
        report_destroy(&report)
        return {},error
    }
    return report,{}
}

// Writes a model as parts of the import of o, with what import_write writes
// one with: its meshes, materials, textures, skeletons and clips, each
// named as the model names them, a name with '/' in that folder under the one
// of the outputs. A part of the kind and name of one o already gave is that asset,
// which is not written again. When the model has nodes, its prefab is the
// scene of its name, the owner of its meshes and skeletons: the caller writes
// it at prefab_path (cook/prefab.model_prefab) and records it
// (output_written), unless prefab_path is "" (o gave it already, or the import
// keeps it as it is). The report
// gives, in allocator, the ids by row as that of import_write and the prefab;
// what is written, the warnings and the programs of the model go to the
// report of o. The files the model was read from are inputs of the import
// (output_input). Its assets name the source of o, with its size, hash and
// version, and are made with its settings. A failure leaves in o what was
// written, for outputs_end.
output_model :: proc(o:^Outputs,model:^Imported_Model,allocator:=context.allocator) -> (report:Import_Report,error:Error) {
    caller:=context.temp_allocator
    if error=model_basis_validate(model,caller);error.code!=.None {return}
    w:=&o.w
    outputs_settle(o,true)
    if o.failure.code!=.None {
        return {},error_make(o.failure.code,"%s",o.failure.message,allocator=caller)
    }
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch,block_size=1<<20,out_band_size=1<<20)
    defer mem.dynamic_arena_destroy(&scratch)
    context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
    if !model_inputs(o,model) {
        error=writer_error(w,caller)
        w.error={}
        return {},error
    }
    for warning in model.warnings {writer_warn(w,"%s",warning)}

    written:Import_Report
    report_init(&written,w.allocator)
    written.settings=o.report.settings
    written.settings.scale=model.settings.scale
    w.report,w.whole,w.given=&written,true,len(w.outputs)
    // The source its assets name is that of o.
    m:=model^
    m.source_size,m.source_hash,m.version=o.size,o.hash,o.version
    ok:=write_model(w,&m)
    w.report,w.whole,w.given=&o.report,false,0
    output_merge(o,&written)
    defer report_destroy(&written)
    if !ok {
        error=writer_error(w,caller)
        w.error={}
        return {},error
    }
    report_init(&report,allocator)
    report.settings=written.settings
    report.mesh_ids=slice.clone(written.mesh_ids,allocator)
    report.material_ids=slice.clone(written.material_ids,allocator)
    report.image_ids=slice.clone(written.image_ids,allocator)
    report.skeleton_ids=slice.clone(written.skeleton_ids,allocator)
    report.animation_id=written.animation_id
    report.prefab,report.prefab_info=written.prefab,written.prefab_info
    report.prefab_path=strings.clone(written.prefab_path,allocator)
    return report,{}
}

// The programs of a model, written with o; false when one could not be.
@(private)
model_inputs :: proc(o:^Outputs,model:^Imported_Model) -> bool {
    for program in model.programs {writer_program(&o.w,program) or_return}
    return true
}

// Moves what a model recorded, its assets and warnings, to the report of o.
@(private)
output_merge :: proc(o:^Outputs,written:^Import_Report) {
    append(&o.report.assets,..written.assets[:])
    append(&o.report.warnings,..written.warnings[:])
    clear(&written.assets);clear(&written.warnings)
}

// What a model is written with: its settings and its warnings; and its
// programs, written first. False when one could not be.
@(private="file")
model_begin :: proc(w:^Writer,model:^Imported_Model) -> bool {
    w.report.settings=w.options.settings
    w.report.settings.scale=model.settings.scale
    for warning in model.warnings {writer_warn(w,"%s",warning)}
    w.version=model.version
    for program in model.programs {writer_program(w,program) or_return}
    return true
}

// What writing a model planned and what its build gave, from model_plan to
// model_take, in the temp allocator of the plan.
@(private)
Model_Write :: struct {
    model:^Imported_Model,
    name:string,
    chosen:Import_Settings,
    jobs:[]Texture_Job,
    parts:[]Part,
    first_material,first_skeleton,first_mesh,animation:int,
    prefab_output:int,
    reasons:[]string,             // by row of the materials
    kept_meshes:[]bool,           // by row of the meshes: its file already is the mesh
    settled:[]bool,               // by row of the meshes: given by a model before, or kept
    material_ids,skeleton_ids:[]base.Asset_Id,
    writes:[]Texture_Write,       // by row of jobs
    meshes:[]Mesh_Write,          // by row of the meshes
}

// What building and saving a mesh gave, for its writer to take.
@(private)
Mesh_Write :: struct {
    saved:asset.Error,
    failure:Cook_Failure,
    detail:string,
}

@(private="file")
write_model :: proc(w:^Writer,model:^Imported_Model,prefab:Prefab_Write=nil) -> bool {
    if w.options.settings.skeleton!={} {
        return write_clips_onto(w,model,w.source,model.name if model.name!="" else filepath.stem(w.source),w.options.settings.skeleton)
    }
    plan:Model_Write
    model_plan(w,model,&plan)
    model_build(w,&plan,w.options.worker)
    model_take(w,&plan) or_return
    if prefab!=nil && w.report.prefab_path!="" {
        zone(w.options,"prefab.save")
        output:=plan.prefab_output
        path:=w.paths[output]
        count,problem:=prefab(model,w.report,w.options,plan.name,path)
        if problem!="" {
            return writer_fail(w,.Write,"the prefab %s could not be written: %s",
                w.report.prefab_path,problem)
        }
        writer_put(w,output,path) or_return
        record(w,output,plan.name,fmt.tprintf("%d %s",count,count==1?"entity":"entities"))
    }
    return true
}

// Plans asset ids, ownership and mesh reuse on the writer's thread.
@(private)
model_plan :: proc(w:^Writer,model:^Imported_Model,plan:^Model_Write) {
    source:=w.source
    chosen:=w.options.settings
    chosen.scale=model.settings.scale
    name:=model.name if model.name!="" else filepath.stem(source)
    plan^={model=model,name=name,chosen=chosen}

    // The prefab of the model. For Outputs, a scene of its name, written to the file output_written takes.
    w.owner={}
    if len(model.nodes)>0 {
        prefab:=[1]Part{{kind=asset.KIND_PREFAB,name=name,extension=".prefab",only=!w.whole}}
        parts_plan(w,prefab[:])
        plan.prefab_output=prefab[0].output
        w.owner=prefab[0].id
        w.report.prefab,w.report.prefab_path=w.owner,strings.clone(prefab[0].path if w.whole else prefab[0].target,w.allocator)
        w.report.prefab_info=import_info(source,name,0,model.source_size,model.source_hash,0,model.version)
    }

    jobs:=make([dynamic]Texture_Job,context.temp_allocator)
    for image,i in model.images {
        job:=Texture_Job{name=image.name,input=image.path,srgb=image.srgb,normal_map=image.normal_map,green_down=image.green_down,keep_precision=image.keep_precision,alpha_cutoff=image.alpha_cutoff,alpha_fill=image.alpha_fill,channels=image.channels,index=i,version=model.version}
        if image.path!="" && !os.is_file(image.path) {
            writer_warn(w,"image %s: the file %s does not exist",image.name,image.path)
            continue
        }
        if image.path=="" {
            job.bytes,job.make=image.data,image.make
            if image.made.width>0 {job.bytes,job.made=image.made.texels,image.made}
            job.size,job.hash=u64(len(job.bytes)),base.hash64(job.bytes)
        }
        append(&jobs,job)
    }
    plan.jobs=jobs[:]
    parts:=make([dynamic]Part,context.temp_allocator)
    // For Outputs, after those of the models before: an image file apart from
    // one of theirs of the same name is another output, by an index of its own.
    after:=0
    if w.whole {
        for output in w.outputs[:w.given] {
            if output.kind==asset.KIND_TEXTURE {after=max(after,output.index+1)}
        }
    }
    for job in jobs {
        path:=model.images[job.index].path
        append(&parts,Part{kind=asset.KIND_TEXTURE,name=job.name,index=after+job.index,extension=".tex",origin=path_key(path) if path!="" else "",content=texture_content(w,job)})
    }
    plan.first_material=len(parts)
    for material,i in model.materials {append(&parts,Part{kind=asset.KIND_MATERIAL,name=material.name,index=w.options.material_index+i,extension=".mat"})}
    plan.first_skeleton=len(parts)
    for skeleton,i in model.skeletons {append(&parts,Part{kind=asset.KIND_SKELETON,name=skeleton.name,index=i,extension=".skeleton"})}
    plan.first_mesh=len(parts)
    for mesh,i in model.meshes {append(&parts,Part{kind=asset.KIND_MESH,name=mesh.name,index=i,extension=".mesh"})}
    plan.animation=len(parts)
    if len(model.animations)>0 {append(&parts,Part{kind=asset.KIND_ANIMATION,name=name,extension=".anim",only=!w.whole})}
    parts_plan(w,parts[:])
    plan.parts=parts[:]
    plan.reasons=make([]string,len(model.materials),context.temp_allocator)
    parts_own(w,model,jobs[:],parts[:],plan.first_material,plan.reasons)
    plan.material_ids=make([]base.Asset_Id,len(model.materials),context.temp_allocator)
    for &id,i in plan.material_ids {id=parts[plan.first_material+i].id}
    plan.skeleton_ids=make([]base.Asset_Id,len(model.skeletons),context.temp_allocator)
    for &id,i in plan.skeleton_ids {id=parts[plan.first_skeleton+i].id}

    // A mesh that already is what the import makes is kept, not built.
    plan.kept_meshes=make([]bool,len(model.meshes),context.temp_allocator)
    plan.settled=make([]bool,len(model.meshes),context.temp_allocator)
    if !w.options.rebuild {
        reuse_zone:=zone_begin(w.options,"import.reuse")
        defer base.profile_end(reuse_zone)
        for &mesh,i in model.meshes {
            part:=parts[plan.first_mesh+i]
            if part.given {continue}
            skeleton:base.Asset_Id
            if len(mesh.skin)>0 && mesh.skeleton>=0 && mesh.skeleton<len(model.skeletons) {skeleton=plan.skeleton_ids[mesh.skeleton]}
            info:=mesh_info(source,&mesh,i,mesh_content_hash(&mesh),mesh_slots(&mesh,plan.material_ids),skeleton,chosen,model.version)
            plan.kept_meshes[i]=writer_reuse(w,&w.types,part.target,part.id,asset.KIND_MESH,part.owner,info)
        }
    }
    for &settled,i in plan.settled {settled=parts[plan.first_mesh+i].given || plan.kept_meshes[i]}
    meshes_lookup(w.options,plan)
    plan.writes=make([]Texture_Write,len(jobs),context.temp_allocator)
    plan.meshes=make([]Mesh_Write,len(model.meshes),context.temp_allocator)
}

// Looks the mesh cache up once for the meshes of a planned model it builds,
// asking the source of the cache in one fetch for those the store lacks: the
// builds then read the store alone (mesh_build).
@(private="file")
meshes_lookup :: proc(options:Import_Options,plan:^Model_Write) {
    c:=import_cache(options)
    if c.store==nil || c.source.fetch==nil || options.rebuild {return}
    keys:=make([dynamic]u64,0,len(plan.model.meshes),context.temp_allocator)
    for &mesh,i in plan.model.meshes {
        if !plan.settled[i] {append(&keys,mesh_cache_key(mesh_content_hash(&mesh),plan.chosen))}
    }
    if len(keys)==0 {return}
    here:=make([]bool,len(keys),context.temp_allocator)
    cache.lookup(c,MESH_CACHE,keys[:],MESH_CACHE_VERSION,here)
}

// Builds the textures and the meshes of a planned model and writes them to
// their scratch files, on worker, without changing w: a job while the writer
// goes on.
@(private)
model_build :: proc(w:^Writer,plan:^Model_Write,worker:jobs.Worker_Ref) {
    options:=w.options
    textures_zone:=zone_begin(options,"texture.write")
    textures_write(w,plan.jobs,plan.parts[:len(plan.jobs)],w.source,plan.writes,worker)
    base.profile_end(textures_zone)
    Work :: struct {writer:^Writer,plan:^Model_Write,worker:jobs.Worker_Ref}
    work:=Work{w,plan,worker}
    run :: proc(work:^Work,first,last,worker:int) {
        ref:=jobs.worker_ref_at(work.worker,worker)
        if ref.system!=nil {context.allocator=ref.system.allocator}
        for i in first..<last {
            if !work.plan.settled[i] {mesh_build(work.writer,work.plan,i,ref)}
        }
    }
    if js:=worker.system;js!=nil {
        jobs.parallel_for(js,worker.worker,len(plan.meshes),1,run,&work)
    } else {
        run(&work,0,len(plan.meshes),worker.worker)
    }
}

@(private="file")
mesh_skeleton_valid :: proc(plan:^Model_Write,i:int) -> bool {
    mesh:=&plan.model.meshes[i]
    return len(mesh.skin)==0 || mesh.skeleton>=0 && mesh.skeleton<len(plan.skeleton_ids)
}

// Builds the mesh of row i of a planned model where it was not built ahead,
// and writes it to its scratch file.
@(private="file")
mesh_build :: proc(w:^Writer,plan:^Model_Write,i:int,worker:jobs.Worker_Ref) {
    if !mesh_skeleton_valid(plan,i) {return}
    mesh:=&plan.model.meshes[i]
    out:=&plan.meshes[i]
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch,block_size=64<<10,out_band_size=64<<10)
    defer mem.dynamic_arena_destroy(&scratch)
    context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
    options:=w.options
    options.worker=worker
    // meshes_lookup asked the source for every mesh: a miss now is built.
    options.cache_source.fetch=nil
    cooked:Cooked_Mesh
    mesh_cook(mesh,plan.chosen,options,&cooked,context.allocator)
    defer mem.dynamic_arena_destroy(&cooked.arena)
    out.failure=cooked.failure
    if cooked.failure!=.None {return}
    part:=plan.parts[plan.first_mesh+i]
    skeleton:base.Asset_Id
    if len(mesh.skin)>0 {skeleton=plan.skeleton_ids[mesh.skeleton]}
    slots:=mesh_slots(mesh,plan.material_ids)
    import_data:=mesh_info(w.source,mesh,i,cooked.content,slots,skeleton,plan.chosen,plan.model.version)
    collision:=cooked.collision
    desc:=asset.Mesh_Desc{
        id=part.id,owner=part.owner,geometry=cooked.geometry,slots=slots,joints=mesh.joints,skeleton=skeleton,
        colliders=collision.colliders,collision_points=collision.points,collision_indices=collision.indices,source=&import_data,
    }
    save_zone:=zone_begin(options,"mesh.save")
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    out.saved=asset.mesh_save(part.path,&types,desc)
    if out.saved==.None {
        detail:=mesh_detail(cooked.geometry.levels,collision.colliders,
                            len(collision.points),len(collision.indices))
        out.detail=strings.clone(detail,runtime.heap_allocator())
    }
    asset.types_destroy(&types)
    base.profile_end(save_zone)
}

// Moves what model_build wrote to the files of the outputs of a planned
// model, writes its materials, skeletons and clips, and records each: on the
// writer's thread, in the order of the models.
@(private)
model_take :: proc(w:^Writer,plan:^Model_Write) -> bool {
    model:=plan.model
    source,name,parts:=w.source,plan.name,plan.parts
    defer plan_meshes_destroy(plan)
    image_ids:=make([]base.Asset_Id,len(model.images),w.allocator)
    w.report.image_ids=image_ids
    for job,i in plan.jobs {
        part:=&parts[i]
        // A given one is written by an image before it, of this model or of one taken before, if at all.
        if !part.given && texture_written(w,job,plan.writes[i],part.output) {w.outputs[part.output].written=true}
        if w.error.code!=.None {return false}
        if w.outputs[part.output].written {image_ids[job.index]=part.id}
    }

    w.report.material_ids=slice.clone(plan.material_ids,w.allocator)
    for &material,i in model.materials {
        part:=&parts[plan.first_material+i]
        if part.given {continue}
        info:=material_given(&material,image_ids)
        import_data:=import_info(source,material.name,i,model.source_size,model.source_hash,0,model.version)
        parameters:=material_given_parameters(&material,image_ids)
        material_zone:=zone_begin(w.options,"material.save")
        writer_put_material(w,part.output,{id=part.id,owner=part.owner,info=info,imported=&info,parameters=parameters,imported_parameters=parameters,source=&import_data}) or_return
        record(w,part.output,material.name,fmt.tprintf("%s: %s",part.owner!={}?fmt.tprintf("part of %s",name):"of its own",plan.reasons[i]))
        base.profile_end(material_zone)
    }

    w.report.skeleton_ids=slice.clone(plan.skeleton_ids,w.allocator)
    root_bones:=make([]int,len(model.skeletons),context.temp_allocator)
    for skeleton,i in model.skeletons {
        part:=&parts[plan.first_skeleton+i]
        body:asset.Skeleton_Body
        body_parts:[len(anim.Body_Part)]asset.Skeleton_Body_Part
        count,map_:=skeleton_body(nil,skeleton.bones,&body,&body_parts)
        root_bones[i]=skeleton_root_bone(skeleton.bones,map_) if count>0 else -1
        if part.given {continue}
        import_data:=import_info(source,skeleton.name,i,model.source_size,model.source_hash,0,model.version)
        sockets:=skeleton_sockets(model,skeleton)
        if count>0 {skeleton_grips(w,model,i,map_,&sockets)}
        if error:=asset.skeleton_save(part.path,&w.types,{id=part.id,owner=part.owner,bones=skeleton.bones,sockets=sockets[:],body=&body if count>0 else nil,body_parts=body_parts[:count],source=&import_data});error!=.None {return save_failed(w,error,part.path)}
        writer_put(w,part.output,part.path) or_return
        record(w,part.output,skeleton.name,fmt.tprintf("%d bones",len(skeleton.bones)))
    }
    w.report.mesh_ids=make([]base.Asset_Id,len(model.meshes),w.allocator)
    for &mesh,i in model.meshes {
        part:=&parts[plan.first_mesh+i]
        w.report.mesh_ids[i]=part.id
        if part.given {continue}
        if !mesh_skeleton_valid(plan,i) {return writer_fail(w,.Malformed,"mesh %s has no skeleton",mesh.name)}
        if plan.kept_meshes[i] {
            kept_zone:=zone_begin(w.options,"mesh.kept")
            file:asset.Asset
            if asset.asset_load(&file,part.target)==.None {
                view,view_error:=asset.mesh_view(&file,&w.types)
                detail:=mesh_detail(view.levels,view.colliders,len(view.collision_points),len(view.collision_indices)) if view_error==.None else ""
                asset.asset_close(&file)
                if view_error==.None {
                    record(w,part.output,mesh.name,detail,kept=true)
                    base.profile_end(kept_zone)
                    continue
                }
            }
            base.profile_end(kept_zone)
            // Its file does not read: the mesh is built here.
            mesh_build(w,plan,i,w.options.worker)
        }
        out:=&plan.meshes[i]
        switch out.failure {
        case .None:
        case .Not_Finite:return writer_fail(w,.Malformed,"mesh %s has a vertex whose position or texture coordinate is not a number (NaN or infinite); fix it in the source",mesh.name)
        case .Clusters:return writer_fail(w,.Limit,"mesh %s could not be encoded in clusters: there was no memory left for it, or it is larger than a .mesh holds",mesh.name)
        }
        if out.saved!=.None {return writer_fail(w,.Write,"mesh %s could not be written to %s: %v",mesh.name,part.path,out.saved)}
        writer_put(w,part.output,part.path) or_return
        record(w,part.output,mesh.name,out.detail)
    }
    if len(model.animations)>0 && parts[plan.animation].given {w.report.animation_id=parts[plan.animation].id}
    if len(model.animations)>0 && !parts[plan.animation].given {
        part:=&parts[plan.animation]
        import_data:=import_info(source,name,0,model.source_size,model.source_hash,0,model.version)
        clips:=make([]asset.Animation_Clip_Desc,len(model.animations),context.temp_allocator)
        copy(clips,model.animations)
        for &clip in clips {
            index:int
            clip.skeleton,index=clip_skeleton(model,clip,w.report.skeleton_ids)
            if index>=0 {clip.root=clip_root(model.skeletons[index].bones,root_bones[index],clip)}
        }
        desc:=asset.Animation_Desc{id=part.id,owner=part.owner,clips=clips,source=&import_data}
        if error:=asset.animation_save(part.path,&w.types,desc);error!=.None {return save_failed(w,error,part.path)}
        writer_put(w,part.output,part.path) or_return
        w.report.animation_id=part.id
        record(w,part.output,name,fmt.tprintf("%d clips",len(model.animations)))
    }
    return true
}

// Releases the details kept by mesh_build until the writer records them.
@(private)
plan_meshes_destroy :: proc(plan:^Model_Write) {
    for &m in plan.meshes {
        delete(m.detail,runtime.heap_allocator())
        m.detail=""
    }
}

// Only the clips of a model, as an .anim of its own bound to a skeleton the project has
// (Import_Settings.skeleton): the motion of another file onto a character imported before. Each clip
// keeps the root the model's own skeleton gives it. A clip that moves no bone at all (its markers
// alone, or curves) goes on that skeleton as well: only one whose bones the skeleton lacks is
// refused.
@(private="file")
write_clips_onto :: proc(w:^Writer,model:^Imported_Model,source,name:string,skeleton:base.Asset_Id) -> bool {
    if len(model.animations)==0 {return writer_fail(w,.Malformed,"%s has no clips to put on the skeleton of Import_Settings.skeleton",source)}
    target,found:=skeleton_bones(&w.types,skeleton,w.followed,w.registry)
    if !found {
        return writer_fail(w,.Not_Found,"destination skeleton %v could not be read: import the rig into the project before binding clips with --skeleton",skeleton)
    }
    parts:=[1]Part{{kind=asset.KIND_ANIMATION,name=name,extension=".anim",only=!w.whole}}
    parts_plan(w,parts[:])
    part:=&parts[0]
    w.report.animation_id=part.id
    if part.given {return true}
    import_data:=import_info(source,name,0,model.source_size,model.source_hash,0,model.version)
    clips:=make([]asset.Animation_Clip_Desc,len(model.animations),context.temp_allocator)
    copy(clips,model.animations)
    ids:=make([]base.Asset_Id,len(model.skeletons),context.temp_allocator)
    for &id in ids {id=skeleton}
    for &clip in clips {
        index:int
        clip.skeleton,index=clip_skeleton(model,clip,ids)
        if index<0 && len(model.skeletons)>0 && !clip_moves(clip) {index=0}
        if index<0 {return writer_fail(w,.Malformed,"clip %s of %s moves no bone of a skeleton of the file, which the skeleton it goes on should share",clip.name,source)}
        clip.skeleton=skeleton
        body:asset.Skeleton_Body
        body_parts:[len(anim.Body_Part)]asset.Skeleton_Body_Part
        bones:=model.skeletons[index].bones
        if error:=clip_basis_validate(clip,bones,target);error.code!=.None {
            return writer_fail(w,error.code,"%s",error.message)
        }
        count,map_:=skeleton_body(nil,bones,&body,&body_parts)
        clip.root=clip_root(bones,skeleton_root_bone(bones,map_) if count>0 else -1,clip)
    }
    desc:=asset.Animation_Desc{id=part.id,owner=part.owner,clips=clips,source=&import_data}
    if error:=asset.animation_save(part.path,&w.types,desc);error!=.None {return save_failed(w,error,part.path)}
    writer_put(w,part.output,part.path) or_return
    w.report.animation_id=part.id
    text:[base.ASSET_ID_TEXT]u8
    record(w,part.output,name,fmt.tprintf("%d clips on skeleton %s",len(model.animations),base.asset_id_format(skeleton,text[:])))
    return true
}

// The skeleton a clip plays on: the one with the most bones its transform tracks move, and its
// index (-1: none).
@(private="file")
clip_skeleton :: proc(model:^Imported_Model,clip:asset.Animation_Clip_Desc,ids:[]base.Asset_Id) -> (id:base.Asset_Id,index:int) {
    best:=0;index=-1
    for skeleton,i in model.skeletons {
        if i>=len(ids) {break}
        moved:=0
        for track in clip.tracks {
            if track.property>.Scale {continue}
            target:=base.name_hash(track.target)
            for &bone in skeleton.bones {if bone.target==target {moved+=1;break}}
        }
        if moved>best {best,id,index=moved,ids[i],i}
    }
    return
}

// Whether a clip has a transform track: what binds it to the bones of a skeleton.
@(private="file")
clip_moves :: proc(clip:asset.Animation_Clip_Desc) -> bool {
    for track in clip.tracks {
        if track.property<=.Scale {return true}
    }
    return false
}

// The bone a skeleton carries the motion of its body on: the parent of its pelvis (the root bone of
// a mannequin-style skeleton, which a clamber or a jump start moves up and along). -1 when the pelvis is its
// top bone: its track is the bob of the body, which a root kept in place would flatten.
@(private="file")
skeleton_root_bone :: proc(bones:[]asset.Skeleton_Bone,map_:anim.Body_Map) -> int {
    pelvis:=int(map_.bones[.Pelvis])
    if pelvis<0 || pelvis>=len(bones) {return -1}
    parent:=int(bones[pelvis].parent)
    return parent if parent>=0 && parent<len(bones) else -1
}

// The root of a clip of the skeleton of bones: its root bone with translation and rotation when the
// clip moves or turns it (a clamber, a jump start), so that a character whose capsule moves the
// body plays it in place (Root_Motion_Policy.In_Place); else none. A root a person set on the clip
// in a project stays there (document_follow).
@(private="file")
clip_root :: proc(bones:[]asset.Skeleton_Bone,root:int,clip:asset.Animation_Clip_Desc) -> (value:asset.Animation_Root) {
    if root<0 {return}
    for track in clip.tracks {
        if track.property!=.Position && track.property!=.Rotation || base.name_hash(track.target)!=bones[root].target || len(track.keys)<2 {continue}
        first:=track.keys[0].value
        for key in track.keys[1:] {
            moved:=linalg.length(key.value.xyz-first.xyz)>ROOT_STILL if track.property==.Position else abs(linalg.dot(key.value,first))<1-ROOT_STILL
            if moved {
                value.bone,value.translation,value.rotation=bones[root].path,true,true
                return
            }
        }
    }
    return
}
// Least change of the position of a root bone, in its units, or of the cosine of half its turn,
// that moves it.
@(private="file")
ROOT_STILL :: 1e-4

// "12034/3008/752 triangles, 3 hulls of 87 points, 1 box": the levels and the colliders of a mesh.
@(private="file")
mesh_detail :: proc(levels:[]asset.Mesh_Level,colliders:[]asset.Collider,points,indices:int) -> string {
    b:=strings.builder_make(context.temp_allocator)
    for level,at in levels {fmt.sbprintf(&b,"%s%d",at>0?"/":"",level.triangle_count)}
    strings.write_string(&b," triangles")
    counts:[asset.Collider_Kind]int
    for collider in colliders {counts[collider.kind]+=1}
    if counts[.Mesh]>0 {fmt.sbprintf(&b,", collision mesh of %d triangles",indices/3)}
    if counts[.Hull]>0 {fmt.sbprintf(&b,", %d hull%s of %d points",counts[.Hull],counts[.Hull]>1?"s":"",points)}
    names:=[asset.Collider_Kind][2]string{.Box={"box","boxes"},.Sphere={"sphere","spheres"},.Capsule={"capsule","capsules"},.Hull={},.Mesh={}}
    for kind in ([]asset.Collider_Kind{.Box,.Sphere,.Capsule}) {
        if counts[kind]>0 {fmt.sbprintf(&b,", %d %s",counts[kind],names[kind][counts[kind]>1?1:0])}
    }
    return strings.to_string(b)
}

// Imports an image file as a texture of its own, read as options.image says
// and keeping the coverage of options.alpha_coverage. The texture is the root
// of the import: importing the file again writes over the file it wrote.
import_texture :: proc(path:string,options:Import_Options={},allocator:=context.allocator) -> (report:Import_Report,error:Error) {
    caller:=context.temp_allocator
    scratch:mem.Dynamic_Arena
    mem.dynamic_arena_init(&scratch,allocator,allocator,block_size=1<<20,out_band_size=1<<20)
    defer mem.dynamic_arena_destroy(&scratch)
    context.temp_allocator=mem.dynamic_arena_allocator(&scratch)
    report_init(&report,allocator)
    report.settings=options.settings

    w:Writer
    ok:=writer_init(&w,path,"",options,&report,allocator)
    defer writer_close(&w)
    if ok {
        data,read_error:=read_whole(path)
        if read_error!=.None {
            ok=writer_fail(&w,read_error==.Not_Found?Error_Code.Not_Found:Error_Code.Read,"%s could not be read: %v",path,read_error)
        } else {
            use:=options.image
            if use==.Data && options.textures==nil {w.options.textures=.Auto_Data}
            source:=w.source
            job:=Texture_Job{
                name=filepath.stem(path),bytes=data,size=u64(len(data)),hash=base.hash64(data),
                srgb=use==.Color,normal_map=use==.Normal || use==.Normal_Green_Down,green_down=use==.Normal_Green_Down,vectors=use==.Vectors,alpha_cutoff=options.alpha_coverage,version=import_version(0),
            }
            _,_,output:=root_take(&w,asset.KIND_TEXTURE,job.name,".tex")
            built:=write_texture(&w,job,output,{},source)
            if w.error.code!=.None {ok=false} else if !built {ok=writer_fail(&w,.Unsupported,"%s is not an image that can be decoded%s",path,movie.exr_is(data)?": "+movie.EXR_READS:"")}
            ok=ok && writer_finish(&w)
        }
    }
    if !ok {
        writer_rollback(&w)
        error=writer_error(&w,caller)
        report_destroy(&report)
        return {},error
    }
    return report,{}
}

// The sockets of a skeleton: those the source names, and one on each bone
// that a rigid node of the model hangs from.
@(private="file")
skeleton_sockets :: proc(model:^Imported_Model,skeleton:Imported_Skeleton) -> [dynamic]asset.Skeleton_Socket {
    bones:=skeleton.bones
    sockets:=make([dynamic]asset.Skeleton_Socket,context.temp_allocator)
    append(&sockets,..skeleton.sockets)
    for &bone in bones {
        used:=false
        for node,i in model.nodes {
            if node.mesh>=0 && node.mesh<len(model.meshes) && len(model.meshes[node.mesh].skin)>0 {continue}
            pure_bone:=false
            for &candidate in bones {if base.text_get(candidate.path[:])==node.path {pure_bone=true;break}}
            if _,light:=node.light.?;pure_bone && node.mesh<0 && !light {continue}
            attached:=i
            for attached>=0 {
                path:=model.nodes[attached].path
                nearest:=false
                for &candidate in bones {if base.text_get(candidate.path[:])==path {nearest=true;break}}
                if nearest {used=path==base.text_get(bone.path[:]);break}
                attached=model.nodes[attached].parent
            }
            if used {break}
        }
        if !used {continue}
        socket:=asset.Skeleton_Socket{bone=bone.path,offset=mm.TRANSFORM_IDENTITY}
        base.text_set(socket.name[:],fmt.tprintf("bone.%016x",bone.target));append(&sockets,socket)
    }
    return sockets
}

// The grip sockets of the hands of a skeleton's body (hand_grip_socket), unless the source names
// one alike. A hand it cannot measure is a warning: the import keeps the rest.
@(private="file")
skeleton_grips :: proc(w:^Writer,model:^Imported_Model,skeleton:int,map_:anim.Body_Map,sockets:^[dynamic]asset.Skeleton_Socket) {
    names:=GRIP_NAMES
    for part,side in GRIP_PARTS {
        hand:=map_.bones[part]
        if hand<0 {continue}
        name:=names[side]
        given:=false
        for &socket in sockets {if base.text_get(socket.name[:])==name {given=true;break}}
        if given {continue}
        socket,found,error:=hand_grip_socket(model,skeleton,int(hand),name)
        if error.code!=.None {writer_warn(w,"%s",error.message);continue}
        if found {append(sockets,socket)}
    }
}
