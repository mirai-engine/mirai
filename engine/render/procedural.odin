package render

import "core:hash"
import "core:mem"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/geom"

// The meshes and textures the game code of a world makes at run time
// (host.assets_mesh_generate, host.assets_texture_generate), by a name it
// chooses: made the first time, the same one while what they are made of
// stays the same, made again in place with their id when it changes, and
// released with the world. A Mesh_Renderer or a material shows them by that
// id as it shows those of files. std/geom builds the meshes (plane_build,
// blade_build, tube_build, lathe_build...).
@(storage,host,by_world,shared,free="procedural_free")
Procedural :: struct {
    assets:^host.Assets, // that holds them
    held:map[u64]Procedural_Asset, // by the hash of the name
}

Procedural_Asset :: struct {
    id:base.Asset_Id,
    content:u64, // hash of what it was made of; 0: never the same as another
    texture:bool,
}

procedural_free :: proc(p:^Procedural) {
    if p.assets!=nil {
        for _,held in p.held {
            if held.texture {host.assets_texture_release(p.assets,held.id)} else {host.assets_mesh_release(p.assets,held.id)}
        }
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
        if held.texture {return}
        if held.content==content && content!=0 {return held.id,true}
        host.assets_mesh_regenerate(a,held.id,mesh,slot_materials,nil,options) or_return
        p.held[key]={id=held.id,content=content}
        return held.id,true
    }
    id=host.assets_mesh_generate(a,mesh,slot_materials,nil,options) or_return
    if _,error:=map_insert(&p.held,key,Procedural_Asset{id=id,content=content});error!=nil {
        host.assets_mesh_release(a,id)
        return {},false
    }
    p.assets=a
    return id,true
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
    held,known:=p.held[key]
    if known {
        if !held.texture {return}
        if held.content==content {return held.id,true}
        host.assets_texture_regenerate(a,held.id,pixels,width,height,srgb,name) or_return
        p.held[key]={id=held.id,content=content,texture=true}
        return held.id,true
    }
    id=host.assets_texture_generate(a,pixels,width,height,srgb,name) or_return
    if _,error:=map_insert(&p.held,key,Procedural_Asset{id=id,content=content,texture=true});error!=nil {
        host.assets_texture_release(a,id)
        return {},false
    }
    p.assets=a
    return id,true
}

// Releases what the world made by a name; false for a name it has not made.
procedural_release :: proc(p:^Procedural,name:string) -> bool {
    if p==nil || p.assets==nil {return false}
    key:=procedural_name(name)
    held:=p.held[key] or_return
    if held.texture {host.assets_texture_release(p.assets,held.id)} else {host.assets_mesh_release(p.assets,held.id)}
    delete_key(&p.held,key)
    return true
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
