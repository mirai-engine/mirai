package importer

import "core:mem"
import "core:slice"
import "mirai:asset"
import "mirai:cook/cache"
import "mirai:cook/textures"
import "mirai:std/base"
import "mirai:std/jobs"

// What writing a model costs most is built apart from writing it: the
// levels and clusters of each mesh and the levels of each
// texture. Each worker builds and stages one asset at a time. What an import
// finds already written as it makes it is not built (writer_reuse).
//
// The meshes built are kept by what they are made from in the cache
// MESH_CACHE of the machine store (Import_Options.store, cook/cache), as
// textures are in theirs: building the same geometry with the same settings
// again reads it.

MESH_CACHE :: "meshes"

// The version of what builds a mesh: its file of the cache is built again
// when the writer, the format of .mesh or the key of its settings change.
MESH_CACHE_VERSION :: u64(MESH_SETTINGS_KEY)<<32|u64(IMPORTER_VERSION)<<16|u64(asset.MESH_VERSION)
@(private="file")
MESH_SETTINGS_KEY :: 3 // raise it when mesh_settings_hash hashes otherwise

Cook_Failure :: enum u8 {
    None,
    Not_Finite, // a position or texture coordinate is NaN or infinite
    Clusters,   // no memory for its clusters, or more than a .mesh holds
}

// A cooked mesh and the arena holding it.
Cooked_Mesh :: struct {
    content:u64, // mesh_content_hash of what it was built from
    failure:Cook_Failure,
    geometry:asset.Mesh_Geometry,
    collision:Mesh_Collision, // the colliders of the source, as it gives them
    arena:mem.Dynamic_Arena,
}

// A cooked texture and the arena holding it.
Cooked_Texture :: struct {
    built:textures.Built,
    error:textures.Error,
    arena:mem.Dynamic_Arena,
}

// The options a texture of an image is built with.
image_build_options :: proc(image:Imported_Image,settings:Import_Settings) -> textures.Build_Options {
    return {srgb=image.srgb,normal_map=image.normal_map,green_down=image.green_down,
        vectors=image.vectors,alpha_coverage=image.alpha_cutoff,alpha_fill=image.alpha_fill,
        keep_precision=image.keep_precision,encoding=settings.textures.? or_else .Uncompressed,
        rdo_lambda=settings.rdo_lambda,channels=image.channels,cells=image.cells}
}

// What a mesh is built with: the settings of its levels and the version of
// what builds it. What its Import_Info records as its settings.
mesh_build_hash :: proc(settings:Import_Settings) -> u64 {
    return base.hash_combine(mesh_settings_hash(settings),MESH_CACHE_VERSION)
}

// The mesh as the reader gives it: vertices, indices, skin, submeshes, morph
// targets, colliders, outlines and flags.
mesh_content_hash :: proc(mesh:^Imported_Mesh) -> u64 {
    key:=base.hash64(mem.slice_to_bytes(mesh.vertices))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.indices)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.skin)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.submeshes)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.morphs)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.morph_deltas)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.collision.colliders)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.collision.points)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.collision.indices)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.outlines.cards)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.outlines.rungs)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.outlines.vertices)))
    key=base.hash_combine(key,base.hash64(mem.slice_to_bytes(mesh.outlines.indices)))
    flags:=mesh.flags
    return base.hash_combine(key,base.hash64(mem.ptr_to_bytes(&flags)))
}

// What a mesh is made from: its content as read (mesh_content_hash) and what
// it is built with (mesh_build_hash).
mesh_cache_key :: proc(content:u64,settings:Import_Settings) -> u64 {
    return base.hash_combine(mesh_build_hash(settings),content)|1
}

// Builds the levels and clusters of a mesh, or reads them from the mesh
// cache, into the arena of cooked. options gives the cache, rebuild
// and the worker it runs on.
mesh_cook :: proc(mesh:^Imported_Mesh,settings:Import_Settings,options:Import_Options,cooked:^Cooked_Mesh,parent:mem.Allocator) {
    mem.dynamic_arena_init(&cooked.arena,parent,parent,block_size=1<<20,out_band_size=1<<20)
    allocator:=mem.dynamic_arena_allocator(&cooked.arena)
    cooked.content=mesh_content_hash(mesh)
    if !asset.vertices_finite({vertices=mesh.vertices,flags=mesh.flags}) {cooked.failure=.Not_Finite;return}
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    defer asset.types_destroy(&types)
    c:=import_cache(options)
    key:u64
    if c.store!=nil {
        key=mesh_cache_key(cooked.content,settings)
        file:asset.Asset
        if !options.rebuild && cache.load(c,MESH_CACHE,key,MESH_CACHE_VERSION,&file,allocator) {
            if view,error:=asset.mesh_view(&file,&types);error==.None {
                cooked.geometry=view.geometry
                cooked.collision={view.colliders,view.collision_points,view.collision_indices}
                return
            }
        }
    }
    levels_zone:=jobs.worker_zone_begin(options.worker,"mesh.levels")
    levels:=mesh_levels(mesh.vertices,mesh.indices,mesh.skin,mesh.submeshes,settings.lods==.Auto,context.temp_allocator,mesh.morphs,mesh.morph_deltas,mesh.outlines)
    base.profile_end(levels_zone)
    if levels.failed {cooked.failure=.Clusters;return}
    cooked.collision={slice.clone(mesh.collision.colliders,allocator),slice.clone(mesh.collision.points,allocator),slice.clone(mesh.collision.indices,allocator)}
    clusters_zone:=jobs.worker_zone_begin(options.worker,"mesh.clusters")
    clustered:=levels_geometry(levels,mesh.flags,&cooked.geometry,allocator)
    base.profile_end(clusters_zone)
    if !clustered {cooked.failure=.Clusters;return}
    if c.store!=nil {
        // The slots of the file of the cache name no material: an import names its own.
        slots:=make([]asset.Material_Slot,len(mesh.slots),context.temp_allocator)
        for slot,at in mesh.slots {slots[at].id=slot.id}
        desc:=asset.Mesh_Desc{
            id=cache.id(key,MESH_CACHE_VERSION),geometry=cooked.geometry,slots=slots,joints=mesh.joints,
            colliders=cooked.collision.colliders,collision_points=cooked.collision.points,collision_indices=cooked.collision.indices,
        }
        doc:asset.Document
        if asset.mesh_document(&doc,&types,desc,context.temp_allocator)!=.None {return}
        defer asset.document_destroy(&doc)
        if bytes,error:=asset.document_bytes(&doc);error==.None {
            _=cache.put(c,MESH_CACHE,key,MESH_CACHE_VERSION,bytes)
            mem.free_bytes(bytes)
        }
    }
}

// The caches of the store an import reads and fills.
import_cache :: proc(options:Import_Options) -> cache.Cache {
    batch:=options.cache_batch
    if batch!=nil && batch.c.store!=options.store {batch=nil}
    return {store=options.store,source=options.cache_source,batch=batch}
}

// Builds the levels of a texture, or reads them from the texture cache, into
// the arena of cooked. bytes are the encoded image, the texels of made when
// its width is not 0, or what make makes the texels of.
texture_cook :: proc(bytes:[]u8,hash:u64,made:textures.Source,build:textures.Build_Options,options:Import_Options,cooked:^Cooked_Texture,parent:mem.Allocator,make:Image_Make=nil) {
    mem.dynamic_arena_init(&cooked.arena,parent,parent,block_size=1<<20,out_band_size=1<<20)
    allocator:=mem.dynamic_arena_allocator(&cooked.arena)
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    defer asset.types_destroy(&types)
    c:=import_cache(options)
    key:=textures.cache_key_build(hash,made,build)
    if !options.rebuild {
        if built,cached:=textures.cache_read(c,key,&types,allocator);cached {cooked.built=built;return}
    }

    jobs.worker_zone(options.worker,"texture.build")
    source_zone:=jobs.worker_zone_begin(options.worker,"texture.source")
    source,error:=texture_source(bytes,made,make,options.worker)
    base.profile_end(source_zone)
    if error!=.None {cooked.error=error;return}
    defer textures.source_destroy(&source)
    cooked_set(cooked,textures.build(source,build,allocator,options.worker,options.gpu))
    if cooked.error!=.None {return}
    cache_zone:=jobs.worker_zone_begin(options.worker,"texture.cache")
    _=textures.cache_write(c,key,&types,&cooked.built)
    base.profile_end(cache_zone)
}

@(private="file")
texture_source :: proc(bytes:[]u8,made:textures.Source,make:Image_Make,worker:jobs.Worker_Ref) -> (textures.Source,textures.Error) {
    if make!=nil {
        source,ok:=make(bytes,context.temp_allocator,worker)
        return source,.None if ok else .Unsupported
    }
    if made.width>0 {
        source:=made
        source.allocator={}
        return source,.None
    }
    zone:=jobs.worker_zone_begin(worker,"image.decode")
    defer base.profile_end(zone)
    return textures.source_decode(bytes,context.temp_allocator)
}

@(private="file")
cooked_set :: proc(cooked:^Cooked_Texture,built:textures.Built,error:textures.Error) {
    cooked.built=built
    cooked.error=error
}

// The bytes a texture of an image is built from: the image file, the encoded
// image inside the source, what the format makes the texels of (Image_Make)
// or the texels the format made (made, of width above 0). In the temp
// allocator.
@(private)
image_bytes :: proc(image:Imported_Image) -> (bytes:[]u8,made:textures.Source,ok:bool) {
    if image.path!="" {
        data,error:=read_whole(image.path)
        return data,{},error==.None
    }
    if image.made.width>0 {return image.made.texels,image.made,true}
    return image.data,{},true
}
