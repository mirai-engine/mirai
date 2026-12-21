package asset

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"
import "mirai:std/base"
import mm "mirai:std/math"

// The far mesh of a section (its HLOD): the static meshes of a scene, each at
// the levels an error allows and placed in the space of the scene, joined in
// one mesh of one slot with a chain of its own. It has no textures: its
// vertices keep the color, roughness, metallic and emission of what they
// cover (Surface_Vertex), as one slot lets the simplifier join what different
// materials covered.

FAR_TEXTURE_SIZE :: 64 // texels a side of the level of a texture a far mesh reads its material from, at most
// The id of the far mesh of a scene, which the cook writes beside it (cook/far).
far_mesh_id :: proc "contextless" (scene:base.Asset_Id) -> base.Asset_Id {
    SALT :: 0x6661725f6d657368 // "far_mesh"
    return {base.hash_combine(scene[0],SALT),base.hash_combine(scene[1],SALT)}
}

// What builds far meshes: a far mesh of the cache of another version is not found.
FAR_VERSION :: 2

// What the far mesh of a scene is made of, as a key of the cache of far meshes
// of a project (project.FAR_CACHE): the content of the scene and of the scenes,
// meshes, materials and textures it takes, by the registry; an asset it names
// that is not there counts too.
far_key :: proc(r:^Registry,scene:base.Asset_Id) -> u64 {
    Read :: struct {id:base.Asset_Id,hash:u64}
    reads:=make([dynamic]Read,context.temp_allocator)
    seen:=make(map[base.Asset_Id]bool,context.temp_allocator)
    pending:=make([dynamic]base.Asset_Id,context.temp_allocator)
    append(&pending,scene)
    for len(pending)>0 {
        id:=pop(&pending)
        if id=={} || id in seen {continue}
        seen[id]=true
        file,found:=registry_find(r,id)
        if !found {
            append(&reads,Read{id,0})
            continue
        }
        if !scene_kind(file.kind) && file.kind!=KIND_MESH && file.kind!=KIND_MATERIAL && file.kind!=KIND_TEXTURE {continue}
        append(&reads,Read{id,file.content_hash})
        append(&pending,..registry_dependencies(r,file))
    }
    slice.sort_by(reads[:],proc(a,b:Read) -> bool {return a.id[0]<b.id[0] || a.id[0]==b.id[0] && a.id[1]<b.id[1]})
    key:=base.hash_combine(FAR_VERSION,scene[0]~scene[1])
    for read in reads {key=base.hash_combine(base.hash_combine(key,read.id[0]~read.id[1]),read.hash)}
    return key|1
}

// The id of the far mesh of the cache made of what key says.
far_cache_id :: proc "contextless" (key:u64) -> base.Asset_Id {return {key,FAR_VERSION}}

// A level of a texture as a far mesh reads it: linear when the texture is sRGB.
Far_Texture :: struct {
    width,height:int,
    texels:[][4]f32,
}

// A map of a material, placed: uv' = linear * uv + offset, as the renderer
// composes the transform of the material and that of the map.
Far_Map :: struct {
    texture:^Far_Texture, // nil: none
    linear:[4]f32,
    offset:[2]f32,
    uv_set:u32,
}

// A material as a far mesh keeps it.
Far_Material :: struct {
    base_color:[4]f32, // linear, and its opacity
    masked:bool,       // its alpha covers: what it does not cover counts less in the mean
    cutoff:f32,        // masked: a triangle whose points cover less on average is left out (leaves of a card)
    decal:bool,        // it changes the surface under it, too finely to keep far: its triangles are left out
    roughness,metallic:f32,
    emission:[3]f32,   // nits
    base_map,metallic_roughness_map,emission_map:Far_Map,
}

// A mesh of a section: its geometry as its file holds it, where it is in the
// section, and the material of each of its slots.
Far_Part :: struct {
    geometry:Mesh_Geometry,
    placement:matrix[4,4]f32,
    materials:[MESH_MAX_SLOTS]Far_Material,
}

// The level of a texture whose larger side is FAR_TEXTURE_SIZE at most,
// decoded. In allocator; false for a level that does not decode.
far_texture :: proc(view:Texture_View,allocator:=context.allocator) -> (texture:Far_Texture,ok:bool) {
    info:=view.info
    level:=0
    width,height:=int(info.width),int(info.height)
    for level+1<len(view.mips) && max(width,height)>FAR_TEXTURE_SIZE {
        level+=1
        width,height=max(width/2,1),max(height/2,1)
    }
    texels,error:=make([][4]f32,width*height,allocator)
    if error!=nil {return}
    if !texture_level_linear(info.format,info.flags,texture_layer(view,level,0),width,height,texels) {
        delete(texels,allocator)
        return
    }
    return {width,height,texels},true
}

far_texture_destroy :: proc(texture:^Far_Texture,allocator:=context.allocator) {
    delete(texture.texels,allocator)
    texture^={}
}

// A material as a far mesh keeps it, its maps reading the textures given
// (nil for one that is not there). A relative emission is left out: it is
// an exposed value, not a light the section gives.
far_material :: proc(info:Material_Info,base,metallic_roughness,emission:^Far_Texture) -> Far_Material {
    placed :: proc(m:Material_Map,texture:^Far_Texture) -> Far_Map {
        if texture==nil {return {}}
        sine,cosine:=math.sin(m.rotation),math.cos(m.rotation)
        return {
            texture=texture,
            linear={cosine*m.scale.x,-sine*m.scale.y,sine*m.scale.x,cosine*m.scale.y},
            offset=m.offset,
            uv_set=m.uv_set,
        }
    }
    out:=Far_Material{
        base_color={info.base_color.r,info.base_color.g,info.base_color.b,info.opacity},
        masked=info.alpha_mode!=.Opaque,
        cutoff=info.alpha_cutoff if info.alpha_mode==.Mask else 0,
        decal=info.alpha_mode==.Decal,
        roughness=info.roughness,metallic=info.metallic,
    }
    if info.emission_mode==.Physical {out.emission=info.emission}
    out.base_map=placed(info.maps.base_color,base)
    out.metallic_roughness_map=placed(info.maps.metallic_roughness,metallic_roughness)
    out.emission_map=placed(info.maps.emission,emission)
    return out
}

// The texture parameter of a material program that holds its base color,
// by its name (base color, albedo, diffuse, color), as the CPU cannot run
// the program: none when no parameter says so.
far_base_parameter :: proc(parameters:[]Material_Parameter) -> base.Asset_Id {
    NAMES :: [?]string{"basecolor","base_color","albedo","diffuse","dif","color","col"}
    best,rank:=base.Asset_Id{},len(NAMES)
    for &p in parameters {
        if p.kind!=.Texture || p.texture=={} {continue}
        name:=strings.to_lower(base.text_get(p.name[:]),context.temp_allocator)
        for word,at in NAMES {
            if at<rank && strings.contains(name,word) {best,rank=p.texture,at}
        }
    }
    return best
}

// What a far mesh keeps of a point of a material.
@(private="file")
Far_Value :: struct {
    color:[4]f32, // linear base color, and the coverage it is weighed by
    roughness,metallic:f32,
    emission:[3]f32,
}

@(private="file")
far_sample :: proc "contextless" (m:Far_Map,uv,uv1:[2]f32) -> [4]f32 {
    t:=m.texture
    if t==nil || t.width<=0 || t.height<=0 {return {1,1,1,1}}
    at:=uv1 if m.uv_set==1 else uv
    p:=[2]f32{m.linear.x*at.x+m.linear.y*at.y,m.linear.z*at.x+m.linear.w*at.y}+m.offset
    p-={math.floor(p.x),math.floor(p.y)}
    if !(p.x>=0 && p.y>=0) {p={}}
    x:=clamp(int(p.x*f32(t.width)),0,t.width-1)
    y:=clamp(int(p.y*f32(t.height)),0,t.height-1)
    return t.texels[y*t.width+x]
}

@(private="file")
far_value :: proc "contextless" (m:Far_Material,v:Vertex) -> Far_Value {
    base:=m.base_color*far_sample(m.base_map,v.uv,v.uv1)*mm.rgba8_unpack(v.color)
    orm:=far_sample(m.metallic_roughness_map,v.uv,v.uv1)
    emission:=m.emission*far_sample(m.emission_map,v.uv,v.uv1).rgb
    out:=Far_Value{roughness=clamp(m.roughness*orm.g,0,1),metallic=clamp(m.metallic*orm.b,0,1),emission=emission}
    out.color={base.r,base.g,base.b,clamp(base.a,0,1) if m.masked else 1}
    return out
}

// The largest factor a placement scales a length by.
@(private="file")
placement_scale :: proc "contextless" (m:matrix[4,4]f32) -> f32 {
    x:=linalg.length([3]f32{m[0,0],m[1,0],m[2,0]})
    y:=linalg.length([3]f32{m[0,1],m[1,1],m[2,1]})
    z:=linalg.length([3]f32{m[0,2],m[1,2],m[2,2]})
    return max(x,y,z)
}

// Builds the far mesh of parts into out (in allocator): of each part, the
// coarsest levels within error (in the space of the section: a part scaled up
// takes finer ones), placed in the section, all of slot 0. Its vertices carry
// the color, roughness, metallic and emission of the material at them; a
// triangle of a masked material whose corners cover less than its cutoff on
// average is left out. False without parts, for a part that is not a mesh or
// without memory.
mesh_build_far :: proc(parts:[]Far_Part,error:f32,out:^Mesh_Geometry,allocator:=context.allocator) -> bool {
    if len(parts)==0 || !(error>=0) || !finite(error) {return false}
    scratch:=context.temp_allocator
    vertices:=make([dynamic]Vertex,scratch)
    surfaces:=make([dynamic]Surface_Vertex,scratch)
    coverage:=make([dynamic]f32,scratch)
    indices:=make([dynamic]u32,scratch)
    level_vertices:=make([dynamic]Vertex,scratch)
    level_indices:=make([dynamic]u32,scratch)
    for part in parts {
        g:=part.geometry
        if len(g.chains)==0 {return false}
        scale:=placement_scale(part.placement)
        if !(scale>0) || !finite(scale) {return false}
        local:=error/scale
        normal_matrix:=linalg.transpose(linalg.inverse(linalg.matrix3_from_matrix4(part.placement)))
        mirrored:=linalg.determinant(linalg.matrix3_from_matrix4(part.placement))<0
        for chain,c in g.chains {
            coarsest:=0
            for l,k in g.levels[chain.first_level:][:chain.level_count] {if l.error<=local {coarsest=k}}
            clear(&level_vertices);clear(&level_indices)
            if !mesh_level_decode(g,c,coarsest,&level_vertices,&level_indices) {return false}
            first:=u32(len(vertices))
            for v in level_vertices {
                material:=part.materials[v.material] if v.material<MESH_MAX_SLOTS else Far_Material{}
                value:=far_value(material,v)
                p:=part.placement*[4]f32{v.position.x,v.position.y,v.position.z,1}
                n:=normal_matrix*mm.normal_unpack(v.normal)
                length:=linalg.length(n)
                n=n/length if length>1e-20 else {0,1,0}
                packed_normal:=mm.normal_pack(n)
                _,along,_:=mm.tangent_axes(packed_normal)
                _,e1:=append(&vertices,Vertex{position=p.xyz,normal=packed_normal,tangent=mm.tangent_pack(along,1),color=mm.rgba8_pack({value.color.r,value.color.g,value.color.b,1})})
                _,e2:=append(&surfaces,Surface_Vertex{
                    material=u32(mm.unorm8_pack(value.roughness))|u32(mm.unorm8_pack(value.metallic))<<8,
                    emission=mm.rgb9e5_pack(value.emission),
                })
                _,e3:=append(&coverage,value.color.a)
                if e1!=nil || e2!=nil || e3!=nil {return false}
            }
            for t:=0;t+2<len(level_indices);t+=3 {
                a,b,d:=level_indices[t],level_indices[t+1],level_indices[t+2]
                slot:=level_vertices[a].material
                material:=part.materials[slot] if slot<MESH_MAX_SLOTS else Far_Material{}
                if material.decal || material.masked && (coverage[first+a]+coverage[first+b]+coverage[first+d])/3<material.cutoff {continue}
                if mirrored {b,d=d,b}
                if _,e:=append(&indices,first+a,first+b,first+d);e!=nil {return false}
            }
        }
    }
    if len(indices)==0 {return false}
    return mesh_chains_make({vertices=vertices[:],surfaces=surfaces[:],flags={.Has_Colors}},indices[:],true,out,allocator)
}
