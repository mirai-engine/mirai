package render

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:mem"
import "mirai:asset"
import "mirai:host"
import gpu "mirai:render"
import "mirai:std/base"
import "mirai:std/geom"
import "mirai:std/serial"

// The meshes, textures and materials the game code of a world makes at run
// time (host.assets_mesh_generate, host.assets_texture_generate,
// host.assets_material_generate), by a name it chooses: made the first time,
// the same one while what they are made of stays the same, made again in
// place with their id when it changes, and released with the world. A
// Mesh_Renderer, a slot or a material shows them by that id as it shows those
// of files. std/geom builds the meshes (plane_build, blade_build, tube_build,
// lathe_build...). With a cache folder (procedural_cache_set), the heavy
// ones made from inputs (procedural_mesh_cached, procedural_texture_cached)
// are read back from the .mesh and .tex files a run before wrote for the
// same inputs, without building them.
@(storage,host,by_world,shared,free="procedural_free")
Procedural :: struct {
    assets:^host.Assets, // that holds them
    held:map[u64]Procedural_Asset, // by the hash of the name
    cache:[PROCEDURAL_CACHE_BYTES]u8, // the folder of the files of the cached ones; empty: none
}

PROCEDURAL_CACHE_BYTES :: 256

Procedural_Kind :: enum u8 {Mesh,Texture,Material}

Procedural_Asset :: struct {
    id:base.Asset_Id,
    content:u64, // hash of what it was made of; 0: never the same as another
    kind:Procedural_Kind,
}

procedural_free :: proc(p:^Procedural) {
    if p.assets!=nil {
        for _,held in p.held {procedural_asset_release(p.assets,held)}
    }
    delete(p.held)
    p^={}
}

// The id of what the world made by a name; false for a name it has not made.
// It spares building what is there.
procedural_find :: proc(p:^Procedural,name:string) -> (id:base.Asset_Id,ok:bool) {
    if p==nil {return}
    held:=p.held[procedural_name(name)] or_return
    return held.id,true
}

// The mesh of a name, made of mesh with the materials of its slots and the
// options of host.assets_mesh_generate: made the first time, the one there is
// for the same content, and made again keeping its id for other content.
// False, with what there was, for a mesh the assets refuse, a name of a
// texture or without memory.
procedural_mesh :: proc(p:^Procedural,a:^host.Assets,name:string,mesh:geom.Mesh,slot_materials:[]base.Asset_Id=nil,options:=host.Mesh_Generate_Options{}) -> (id:base.Asset_Id,ok:bool) {
    if p==nil || a==nil || p.assets!=nil && p.assets!=a {return}
    key:=procedural_name(name)
    content:=procedural_mesh_hash(mesh,slot_materials,options)
    held,known:=p.held[key]
    if known {
        if held.kind!=.Mesh {return}
        if held.content==content && content!=0 {return held.id,true}
        host.assets_mesh_regenerate(a,held.id,mesh,slot_materials,nil,options) or_return
        p.held[key]={id=held.id,content=content,kind=.Mesh}
        return held.id,true
    }
    id=host.assets_mesh_generate(a,mesh,slot_materials,nil,options) or_return
    return procedural_hold(p,a,key,{id=id,content=content,kind=.Mesh})
}

// The texture of a name, of width by height RGBA8 pixels: made the first
// time, the one there is for the same pixels, and made again keeping its id
// for others. False, with what there was, for pixels that are not width by
// height, a name of a mesh or without memory. A texture whose pixels change
// every frame is a writable one of host.assets_texture_generate, written
// with texture_write.
procedural_texture :: proc(p:^Procedural,a:^host.Assets,name:string,pixels:[]u8,width,height:int,srgb:=true) -> (id:base.Asset_Id,ok:bool) {
    if p==nil || a==nil || p.assets!=nil && p.assets!=a {return}
    key:=procedural_name(name)
    shape:=[3]int{width,height,int(srgb)}
    content:=hash.fnv64a(mem.slice_to_bytes(shape[:]),hash.fnv64a(pixels))|1
    return procedural_texture_give(p,a,name,key,content,pixels,width,height,srgb)
}

// The texture of a name given pixels of that content: the one there is, made
// again in place or made.
@(private="file")
procedural_texture_give :: proc(p:^Procedural,a:^host.Assets,name:string,key,content:u64,pixels:[]u8,width,height:int,srgb:bool) -> (id:base.Asset_Id,ok:bool) {
    held,known:=p.held[key]
    if known {
        if held.kind!=.Texture {return}
        if held.content==content {return held.id,true}
        host.assets_texture_regenerate(a,held.id,pixels,width,height,srgb,name) or_return
        p.held[key]={id=held.id,content=content,kind=.Texture}
        return held.id,true
    }
    id=host.assets_texture_generate(a,pixels,width,height,srgb,name) or_return
    return procedural_hold(p,a,key,{id=id,content=content,kind=.Texture})
}

// The material of a name, of info as a .mat holds it (asset.MATERIAL_DEFAULTS
// and the fields that change), with the Surface program named program (""
// keeps info.program) and the values of its parameters
// (procedural_parameter, procedural_parameter_texture): made the first time,
// the one there is for the same values, and given the others in place,
// keeping its id and its row. Textures it names, generated ones too, show as
// in a file; Material_Values and Material_Live of an entity that shows it
// apply as to any material. False, with what there was, for values
// host.assets_material_generate refuses, a name of another kind or without
// memory.
procedural_material :: proc(p:^Procedural,a:^host.Assets,name:string,info:asset.Material_Info,parameters:[]asset.Material_Parameter=nil,program:="") -> (id:base.Asset_Id,ok:bool) {
    if p==nil || a==nil || p.assets!=nil && p.assets!=a {return}
    values:=info
    if program!="" && !base.text_set(values.program[:],program) {return}
    key:=procedural_name(name)
    content:=hash.fnv64a(mem.slice_to_bytes(parameters),hash.fnv64a(mem.ptr_to_bytes(&values)))|1
    held,known:=p.held[key]
    if known {
        if held.kind!=.Material {return}
        if held.content==content {return held.id,true}
        host.assets_material_regenerate(a,held.id,values,parameters) or_return
        p.held[key]={id=held.id,content=content,kind=.Material}
        return held.id,true
    }
    id=host.assets_material_generate(a,values,parameters) or_return
    return procedural_hold(p,a,key,{id=id,content=content,kind=.Material})
}

// A number parameter of a Surface program, of as many components as values
// (1 to 4), for procedural_material.
procedural_parameter :: proc(name:string,values:..f32) -> (parameter:asset.Material_Parameter) {
    base.text_set(parameter.name[:],name)
    parameter.kind,parameter.components=.Float,u8(clamp(len(values),1,4))
    for value,i in values[:min(len(values),4)] {parameter.value[i]=f64(value)}
    return
}

// A texture parameter of a Surface program, for procedural_material.
procedural_parameter_texture :: proc(name:string,texture:base.Asset_Id) -> (parameter:asset.Material_Parameter) {
    base.text_set(parameter.name[:],name)
    parameter.kind,parameter.components,parameter.texture=.Texture,1,texture
    return
}

// The folder where procedural_mesh_cached and procedural_texture_cached keep
// the .mesh and .tex files of what they build, made when it is missing; ""
// keeps none, and they build every time. False, with none, for a folder
// longer than PROCEDURAL_CACHE_BYTES - 1 bytes or one that cannot be made.
procedural_cache_set :: proc(p:^Procedural,folder:string) -> bool {
    if p==nil {return false}
    p.cache={}
    if folder=="" {return true}
    if len(folder)>=PROCEDURAL_CACHE_BYTES || base.make_directory_all(folder)!=nil {return false}
    base.text_set(p.cache[:],folder)
    return true
}

// What builds a mesh for procedural_mesh_cached: it fills mesh, from the
// temporary allocator, out of what data points to. False makes nothing.
Procedural_Mesh_Build :: #type proc(data:rawptr,mesh:^geom.Mesh) -> bool

// What builds a texture for procedural_texture_cached: it writes its width
// by height RGBA8 pixels, rows from the top. False makes nothing.
Procedural_Texture_Build :: #type proc(data:rawptr,pixels:[]u8,width,height:int) -> bool

// The mesh of a name built by build from data, which inputs, a hash of what
// build reads (a seed, sizes, counts), names: made the first time, the one
// there is for the same inputs, and made again keeping its id for others, as
// procedural_mesh. With a cache folder, the .mesh a run before wrote for the
// same name and inputs is read back, without building the mesh or encoding
// its clusters; one that is missing or does not read is built and written.
// It draws: no collision. False, with what there was, when build fails, for
// a mesh the assets refuse, a name of another kind or without memory.
procedural_mesh_cached :: proc(p:^Procedural,a:^host.Assets,name:string,inputs:u64,build:Procedural_Mesh_Build,data:rawptr,slot_materials:[]base.Asset_Id=nil,no_lods:=false,label:="",kind:=gpu.Draw_Kind.Static) -> (id:base.Asset_Id,ok:bool) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    if p==nil || a==nil || build==nil || p.assets!=nil && p.assets!=a || len(slot_materials)>asset.MESH_MAX_SLOTS {return}
    key:=procedural_name(name)
    shape:=[3]u64{inputs,u64(no_lods),u64(kind)}
    content:=hash.fnv64a(transmute([]u8)label,hash.fnv64a(mem.slice_to_bytes(slot_materials),hash.fnv64a(mem.slice_to_bytes(shape[:]))))|1
    held,known:=p.held[key]
    if known && (held.kind!=.Mesh || held.content==content) {return held.id,held.kind==.Mesh}
    made:host.Mesh_Render_Geometry
    host.assets_render_geometry_init(&made,a.allocator)
    defer host.assets_render_geometry_destroy(&made)
    path:=procedural_cache_path(p,key,content,asset.MESH_VERSION,"mesh")
    file:asset.Asset
    defer asset.asset_close(&file)
    if !procedural_mesh_read(a,path,len(slot_materials),&file,&made) {
        mesh:geom.Mesh
        build(data,&mesh) or_return
        if len(mesh.normals)==0 && len(mesh.positions)>0 {
            mesh.normals=make([]geom.Vec3,len(mesh.positions),context.temp_allocator)
            geom.mesh_compute_normals(mesh.positions,mesh.indices,mesh.normals)
        }
        if len(mesh.indices)<3 || len(mesh.indices)%3!=0 {return}
        host.assets_render_geometry_make(mesh,nil,len(slot_materials),&made,host.assets_limits(a),levels=!no_lods) or_return
        if path!="" {procedural_mesh_write(a,path,&made)}
    }
    if known {
        host.assets_mesh_republish(a,held.id,&made,label,slot_materials,kind) or_return
        p.held[key]={id=held.id,content=content,kind=.Mesh}
        return held.id,true
    }
    id=host.assets_mesh_publish(a,&made,label,slot_materials,kind) or_return
    return procedural_hold(p,a,key,{id=id,content=content,kind=.Mesh})
}

// The texture of a name, width by height RGBA8 pixels build writes from
// data, which inputs, a hash of what build reads, names: as
// procedural_mesh_cached, read back from the .tex of a run before for the
// same name, inputs and size without building its pixels.
procedural_texture_cached :: proc(p:^Procedural,a:^host.Assets,name:string,inputs:u64,width,height:int,build:Procedural_Texture_Build,data:rawptr,srgb:=true) -> (id:base.Asset_Id,ok:bool) {
    runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
    if p==nil || a==nil || build==nil || p.assets!=nil && p.assets!=a || width<=0 || height<=0 || width>asset.TEXTURE_MAX_SIZE || height>asset.TEXTURE_MAX_SIZE {return}
    key:=procedural_name(name)
    shape:=[4]u64{inputs,u64(width),u64(height),u64(srgb)}
    content:=hash.fnv64a(mem.slice_to_bytes(shape[:]))|1
    held,known:=p.held[key]
    if known && (held.kind!=.Texture || held.content==content) {return held.id,held.kind==.Texture}
    path:=procedural_cache_path(p,key,content,asset.TEXTURE_VERSION,"tex")
    file:asset.Asset
    defer asset.asset_close(&file)
    pixels:=procedural_texture_read(a,path,width,height,srgb,&file)
    built:[]u8
    defer delete(built,a.allocator)
    if pixels==nil {
        error:mem.Allocator_Error
        if built,error=make([]u8,width*height*4,a.allocator);error!=nil {return}
        build(data,built,width,height) or_return
        pixels=built
        if path!="" {procedural_texture_write(a,path,width,height,srgb,pixels)}
    }
    return procedural_texture_give(p,a,name,key,content,pixels,width,height,srgb)
}


// Releases what the world made by a name; false for a name it has not made.
procedural_release :: proc(p:^Procedural,name:string) -> bool {
    if p==nil || p.assets==nil {return false}
    key:=procedural_name(name)
    held:=p.held[key] or_return
    procedural_asset_release(p.assets,held)
    delete_key(&p.held,key)
    return true
}

@(private="file")
procedural_asset_release :: proc(a:^host.Assets,held:Procedural_Asset) {
    switch held.kind {
    case .Mesh:     host.assets_mesh_release(a,held.id)
    case .Texture:  host.assets_texture_release(a,held.id)
    case .Material: host.assets_material_release(a,held.id)
    }
}

// Holds what was made by a name; without memory it goes again.
@(private="file")
procedural_hold :: proc(p:^Procedural,a:^host.Assets,key:u64,held:Procedural_Asset) -> (id:base.Asset_Id,ok:bool) {
    if _,error:=map_insert(&p.held,key,held);error!=nil {
        procedural_asset_release(a,held)
        return {},false
    }
    p.assets=a
    return held.id,true
}

// The file of the cache that holds what a name makes of content, in a format
// of that version (a format that changes misses it); "" without a cache.
// From the temporary allocator.
@(private="file")
procedural_cache_path :: proc(p:^Procedural,key,content:u64,version:u32,extension:string) -> string {
    folder:=base.text_get(p.cache[:])
    if folder=="" {return ""}
    words:=[3]u64{key,content,u64(version)}
    return fmt.tprintf("%s/%016x.%s",folder,hash.fnv64a(mem.slice_to_bytes(words[:])),extension)
}

// The geometry of the .mesh at path, of slots slots, into made, read into
// file, which keeps it; false for none, or one that does not read as one.
@(private="file")
procedural_mesh_read :: proc(a:^host.Assets,path:string,slots:int,file:^asset.Asset,made:^host.Mesh_Render_Geometry) -> bool {
    if path=="" {return false}
    if asset.asset_load(file,path,a.allocator)!=.None {return false}
    view,viewed:=asset.mesh_view(file,&a.types)
    if viewed!=.None || !asset.mesh_check_indices(view) || len(view.slots)!=max(slots,1) {return false}
    made.geometry,made.slots=view.geometry,slots
    return true
}

// Writes the geometry of made as a .mesh at path, which nothing waits for:
// one that cannot be written is built again next time.
@(private="file")
procedural_mesh_write :: proc(a:^host.Assets,path:string,made:^host.Mesh_Render_Geometry) {
    slots:=make([]asset.Material_Slot,max(made.slots,1),context.temp_allocator)
    for &slot,at in slots {slot.id=u32(at)}
    doc:asset.Document
    if asset.mesh_document(&doc,&a.types,{geometry=made.geometry,slots=slots},context.temp_allocator)!=.None {return}
    defer asset.document_destroy(&doc)
    if bytes,error:=asset.document_bytes(&doc,context.temp_allocator);error==.None {serial.file_write_atomic(path,bytes)}
}

// The pixels of the .tex at path, if it is one of width by height RGBA8
// pixels, in file, which keeps them; nil otherwise.
@(private="file")
procedural_texture_read :: proc(a:^host.Assets,path:string,width,height:int,srgb:bool,file:^asset.Asset) -> []u8 {
    if path=="" {return nil}
    if asset.asset_load(file,path,a.allocator)!=.None {return nil}
    view,viewed:=asset.texture_view(file,&a.types)
    if viewed!=.None {return nil}
    info:=view.info
    if info.width!=u32(width) || info.height!=u32(height) || info.format!=.RGBA8 || info.layers!=1 || (.Srgb in info.flags)!=srgb {return nil}
    pixels:=asset.texture_mip(view,0)
    return pixels if len(pixels)==width*height*4 else nil
}

// Writes pixels as a .tex of one level at path, which nothing waits for.
@(private="file")
procedural_texture_write :: proc(a:^host.Assets,path:string,width,height:int,srgb:bool,pixels:[]u8) {
    levels:=[1][]u8{pixels}
    doc:asset.Document
    desc:=asset.Texture_Desc{width=width,height=height,format=.RGBA8,flags=srgb?{.Srgb}:{},mips=levels[:]}
    if asset.texture_document(&doc,&a.types,desc,context.temp_allocator)!=.None {return}
    defer asset.document_destroy(&doc)
    if bytes,error:=asset.document_bytes(&doc,context.temp_allocator);error==.None {serial.file_write_atomic(path,bytes)}
}

@(private="file")
procedural_name :: proc "contextless" (name:string) -> u64 {return hash.fnv64a(transmute([]u8)name)}

// What a mesh is made of, hashed: 0, never the same, while its options point
// at what the hash does not read (a heightfield, geometry made ahead).
@(private="file")
procedural_mesh_hash :: proc(mesh:geom.Mesh,slot_materials:[]base.Asset_Id,options:host.Mesh_Generate_Options) -> u64 {
    if options.heightfield!=nil || options.render_geometry!=nil || options.origins!=nil {return 0}
    h:=hash.fnv64a(mem.slice_to_bytes(mesh.positions))
    h=hash.fnv64a(mem.slice_to_bytes(mesh.normals),h)
    h=hash.fnv64a(mem.slice_to_bytes(mesh.uvs),h)
    h=hash.fnv64a(mem.slice_to_bytes(mesh.colors),h)
    h=hash.fnv64a(mem.slice_to_bytes(mesh.indices),h)
    h=hash.fnv64a(mem.slice_to_bytes(mesh.materials),h)
    h=hash.fnv64a(mem.slice_to_bytes(slot_materials),h)
    c:=options.collision_mesh
    for part in ([][]u8{mem.slice_to_bytes(c.positions),mem.slice_to_bytes(c.normals),mem.slice_to_bytes(c.uvs),mem.slice_to_bytes(c.colors),mem.slice_to_bytes(c.indices),mem.slice_to_bytes(c.materials)}) {h=hash.fnv64a(part,h)}
    h=hash.fnv64a(mem.slice_to_bytes(options.disabled_edges),h)
    h=hash.fnv64a(mem.slice_to_bytes(options.hull_points),h)
    h=hash.fnv64a(mem.slice_to_bytes(options.hull_sizes),h)
    h=hash.fnv64a(mem.slice_to_bytes(options.tangents),h)
    h=hash.fnv64a(transmute([]u8)options.label,h)
    flags:=[4]u8{u8(options.no_lods),u8(options.collision),u8(options.kind),0}
    return hash.fnv64a(flags[:],h)|1
}
