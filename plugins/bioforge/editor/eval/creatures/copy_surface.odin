package creatures

import "core:strings"
import "mirai:cook/textures"
import eval "plugins:bioforge/editor/eval"

copy_map :: proc(dst:^eval.Evaluated_Texture,png:[]u8) -> Creature_Error {
    if len(png)==0 {return .None}
    image,err:=textures.image_decode(png,context.temp_allocator)
    if err==.Out_Of_Memory {return .Out_Of_Memory}
    if err!=.None {return .Invalid_Map}
    if resize(&dst.rgba8,len(image.pixels))!=nil {return .Out_Of_Memory}
    dst.width,dst.height=u32(image.width),u32(image.height)
    copy(dst.rgba8[:],image.pixels)
    return .None
}

copy_surface :: proc(a:^eval.Evaluated_Actor,m:Model) -> Creature_Error {
    if len(m.primitives)>32 {return .Invalid_Surface}
    count:=0
    for p in m.primitives {count+=len(p.indices)}
    mesh:=&a.body_mesh
    n:=len(m.positions)
    if !eval.prepare_mesh(mesh,n,count/3) || reserve(&a.body_skin_joints,n)!=nil ||
       reserve(&a.body_skin_weights,n)!=nil || reserve(&mesh.colors,len(m.colors))!=nil ||
       resize(&a.materials,len(m.primitives))!=nil {return .Out_Of_Memory}
    for pos,i in m.positions {
        joints,weights:=skin(m.joint_ids[i],m.weights[i])
        append(&a.body_skin_joints,joints)
        append(&a.body_skin_weights,weights)
        append(&mesh.positions,mirai_space(pos))
        append(&mesh.normals,mirai_space(m.normals[i]))
        uv:[2]f32
        if len(m.texcoords)>0 {uv=m.texcoords[i]}
        append(&mesh.uvs,uv)
    }
    for c in m.colors {append(&mesh.colors,[4]f32{c.r,c.g,c.b,1})}
    for p,i in m.primitives {
        append(&mesh.indices,..p.indices)
        for _ in 0..<len(p.indices)/3 {append(&mesh.materials,u32(i))}
        name,err:=strings.clone(p.name)
        if err!=nil {return .Out_Of_Memory}
        mat:=&a.materials[i]
        mat^={
            name=name,base_color=p.color.rgb,opacity=p.color.a,
            roughness=p.roughness,two_sided=p.double_sided,
            use_vertex_color=len(m.colors)>0,normal_scale=p.maps.strength,
            alpha_cutoff=p.maps.cutoff,
        }
        if p.maps.cutoff>0 {mat.alpha_mode=.Mask}
        else if p.color.a<1 {mat.alpha_mode=.Blend}
        copy_map(&mat.albedo,p.maps.albedo) or_return
        copy_map(&mat.normal,p.maps.normal) or_return
        copy_map(&mat.orm,p.maps.roughness) or_return
        // The source binds only green. Supply neutral AO and zero metalness.
        for k:=0;k<len(mat.orm.rgba8);k+=4 {
            mat.orm.rgba8[k]=255
            mat.orm.rgba8[k+2]=0
        }
    }
    return .None
}
