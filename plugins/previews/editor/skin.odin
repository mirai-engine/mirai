package previews_editor

import "base:runtime"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:host"
import erender "mirai:engine/render"
import anim "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"
import eanim "plugins:animation/runtime"

// A skinned mesh, its own copy, and where the last sample posed each vertex
// of its finest levels.
Skin_Geometry :: struct {
    mesh:asset.Mesh_Geometry, // chains, levels, runs and level data alone
    posed:[]editor.Posed_Vertex,
    influences:[]erender.Skin_Influence,
    indices:[]u32, // into posed: the corners of the triangles, in the order asset.mesh_decode gives them
    joints:[]asset.Rig_Joint,
    skeleton:base.Asset_Id,
}

Subject_Skin :: struct {
    geometry:Skin_Geometry,
    buffers:editor.Skin_Preview,
    rig:core.Entity,
    part,rig_part:int,
    parents:[]i32,
    names:[]u64,
    rest,local,world:[]mm.Transform,
    palette:[]mm.Mat4,
}

@(private)
skin_geometry_free :: proc(skin:^Skin_Geometry) {
    asset.mesh_geometry_delete(&skin.mesh)
    delete(skin.posed);delete(skin.influences);delete(skin.indices);delete(skin.joints)
    skin^={}
}

// The skin of a mesh: false for a mesh without one.
@(private)
skin_geometry_load :: proc(skin:^Skin_Geometry,view:asset.Mesh_View)->bool {
    if len(view.skin)==0 || len(view.joints)==0 || view.info.skeleton=={} || len(view.chains)==0 {return false}
    vertices:=make([dynamic]asset.Vertex,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    if !asset.mesh_decode(view.geometry,&vertices,&indices) || len(vertices)==0 || len(vertices)>len(view.skin) {return false}
    next:Skin_Geometry
    success:=false
    defer if !success {skin_geometry_free(&next)}
    err:runtime.Allocator_Error
    next.mesh.chains,err=make([]asset.Mesh_Chain,len(view.chains));if err!=nil {return false}
    next.mesh.levels,err=make([]asset.Mesh_Level,len(view.levels));if err!=nil {return false}
    next.mesh.runs,err=make([]asset.Mesh_Run,len(view.runs));if err!=nil {return false}
    next.mesh.level_data,err=make([]u8,len(view.level_data));if err!=nil {return false}
    next.posed,err=make([]editor.Posed_Vertex,len(vertices));if err!=nil {return false}
    next.influences,err=make([]erender.Skin_Influence,len(vertices));if err!=nil {return false}
    next.indices,err=make([]u32,len(indices));if err!=nil {return false}
    next.joints,err=make([]asset.Rig_Joint,len(view.joints));if err!=nil {return false}
    copy(next.mesh.chains,view.chains);copy(next.mesh.levels,view.levels);copy(next.mesh.runs,view.runs)
    copy(next.mesh.level_data,view.level_data)
    next.mesh.flags,next.mesh.position_step=view.flags,view.position_step
    next.mesh.vertex_count,next.mesh.index_count,next.mesh.triangle_count=view.vertex_count,view.index_count,view.triangle_count
    next.mesh.bounds_min,next.mesh.bounds_max=view.bounds_min,view.bounds_max
    copy(next.influences,view.skin[:len(vertices)]);copy(next.indices,indices[:]);copy(next.joints,view.joints)
    next.skeleton=view.info.skeleton
    skin_geometry_free(skin);skin^=next;success=true
    return true
}

// A vertex of a triangle where the skin posed it.
@(private)
skin_vertex_place :: proc(placed:^editor.Thumbnail_Vertex,vertex:editor.Posed_Vertex) {
    placed.position=vertex.position
    placed.normal=mm.normal_unpack(vertex.normal)
    tangent,sign:=mm.tangent_unpack(vertex.tangent)
    placed.tangent={tangent.x,tangent.y,tangent.z,sign}
}

// The skin of a mesh of the project, read from its file.
@(private)
skin_geometry_read :: proc(skin:^Skin_Geometry,a:^host.Assets,mesh:base.Asset_Id)->bool {
    file:asset.Asset
    if host.assets_file(a,mesh,asset.KIND_MESH,&file)!=.None {return false}
    defer asset.asset_close(&file)
    view,error:=asset.mesh_view(&file,&a.types)
    return error==.None && asset.mesh_check_indices(view) && skin_geometry_load(skin,view)
}

@(private)
subject_skin_free :: proc(renderer:^erender.Renderer,skin:^Subject_Skin) {
    editor.skin_preview_destroy(renderer,&skin.buffers)
    skin_geometry_free(&skin.geometry)
    delete(skin.parents);delete(skin.names);delete(skin.rest);delete(skin.local);delete(skin.world);delete(skin.palette)
    skin^={}
}

@(private)
subject_skins_clear :: proc(sub:^Subject) {
    for &skin in sub.skins {subject_skin_free(sub.renderer,&skin)}
    clear(&sub.skins)
}

@(private)
subject_skin_ready :: proc(app:^host.App,w:core.World_Ref,skin:^Subject_Skin)->bool {
    if app.shared==nil {return false}
    cache:=core.world_storage_of(core.world_ref(app.shared,w.info,.Shared),eanim.Skeleton_Assets)
    if app.renderer==nil || cache==nil || skin.geometry.skeleton=={} {return false}
    content:=eanim.skeleton_content(cache,app.assets,app.allocator,skin.geometry.skeleton)
    if content==nil {return false}
    count:=len(content.bones)
    err:runtime.Allocator_Error
    skin.parents,err=make([]i32,count);if err!=nil {return false}
    skin.names,err=make([]u64,count);if err!=nil {return false}
    skin.rest,err=make([]mm.Transform,count);if err!=nil {return false}
    skin.local,err=make([]mm.Transform,count);if err!=nil {return false}
    skin.world,err=make([]mm.Transform,count);if err!=nil {return false}
    skin.palette,err=make([]mm.Mat4,len(skin.geometry.joints));if err!=nil {return false}
    for joint in skin.geometry.joints {if int(joint.node)>=count {return false}}
    for bone,i in content.bones {
        skin.parents[i],skin.names[i]=bone.parent,bone.target
        skin.rest[i]={position=bone.translation,rotation=bone.rotation,scale=bone.scale}
    }
    return editor.skin_preview_init(app.renderer,&skin.buffers,skin.geometry.mesh,skin.geometry.influences,u32(len(skin.palette)))
}

// The bones of a skin at rest with what the clip of at puts over them, from root, and
// its vertices skinned on the GPU into geometry.posed.
@(private)
skin_pose :: proc(renderer:^erender.Renderer,skin:^Subject_Skin,at:Clip_Time,root:mm.Transform)->bool {
    for rest,i in skin.rest {
        skin.local[i]=rest
        clip_put(at,skin.names[i],&skin.local[i])
    }
    skeleton:=anim.Skeleton{parents=skin.parents,names=skin.names,rest=skin.rest}
    if !anim.skeleton_world(skeleton,skin.local,skin.world,root) {return false}
    // Thumbnail vertices are already in subject space, so mesh world and its inverse cancel.
    for joint,i in skin.geometry.joints {skin.palette[i]=mm.transform_matrix(skin.world[joint.node])*joint.inverse_bind}
    return editor.skin_preview_sample(renderer,&skin.buffers,skin.palette,skin.geometry.posed)
}

// The skinned vertices of a skin where its triangles are, one per index.
@(private)
skin_place :: proc(skin:^Subject_Skin,vertices:[]editor.Thumbnail_Vertex)->bool {
    if len(vertices)!=len(skin.geometry.indices) {return false}
    for index,i in skin.geometry.indices {skin_vertex_place(&vertices[i],skin.geometry.posed[index])}
    return true
}

@(private)
subject_skins_place :: proc(p:^Animation)->bool {
    sub:=&p.subject
    for &skin in sub.skins {
        if skin.buffers.vertex_count==0 || skin.rig_part<0 || skin.rig_part>=sub.part_count {return false}
        if !skin_pose(sub.renderer,&skin,{&p.lib,sub.clip,sub.time},sub.worlds[skin.rig_part]) {return false}
        part:=sub.parts[skin.part]
        posed:=sub.posed[part.first:][:part.count]
        copy(posed,sub.locals[part.first:][:part.count])
        if !skin_place(&skin,posed) {return false}
    }
    return true
}

@(private)
animation_subject :: proc(scene:Scene,entity:core.Entity)->core.Entity {
    if scene.skins!=nil {
        if skin,found:=core.get(scene.skins,entity);found && skin.rig!=core.NONE {return skin.rig}
    }
    return entity
}
