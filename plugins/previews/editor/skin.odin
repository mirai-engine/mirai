package previews_editor

import "base:runtime"
import "core:math/linalg"
import "core:slice"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:host"
import erender "mirai:engine/render"
import anim "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"
import eanim "plugins:animation/runtime"

// The finest levels of a skinned mesh, their own copy.
Skin_Geometry :: struct {
    vertices:[]asset.Vertex,
    influences:[]asset.Skin_Vertex, // of each vertex
    indices:[]u32, // the corners of the triangles, in the order asset.mesh_decode gives them
    joints:[]asset.Rig_Joint,
    skeleton:base.Asset_Id,
}

Subject_Skin :: struct {
    geometry:Skin_Geometry,
    rig:core.Entity,
    part,rig_part:int,
    parents:[]i32,
    names:[]u64,
    rest,local,world:[]mm.Transform,
    palette:[]mm.Mat4,
}

@(private)
skin_geometry_free :: proc(skin:^Skin_Geometry) {
    delete(skin.vertices);delete(skin.influences);delete(skin.indices);delete(skin.joints)
    skin^={}
}

// The skin of a mesh: false for a mesh without one.
@(private)
skin_geometry_load :: proc(skin:^Skin_Geometry,view:asset.Mesh_View)->bool {
    if len(view.skin)==0 || len(view.joints)==0 || view.info.skeleton=={} {return false}
    vertices:=make([dynamic]asset.Vertex,context.temp_allocator)
    indices:=make([dynamic]u32,context.temp_allocator)
    if !asset.mesh_decode(view.geometry,&vertices,&indices) || len(vertices)>len(view.skin) {return false}
    next:Skin_Geometry
    errors:[4]runtime.Allocator_Error
    next.vertices,errors[0]=slice.clone(vertices[:])
    // The vertices of the finest levels have the first numbers of the mesh.
    next.influences,errors[1]=slice.clone(view.skin[:len(vertices)])
    next.indices,errors[2]=slice.clone(indices[:])
    next.joints,errors[3]=slice.clone(view.joints)
    next.skeleton=view.info.skeleton
    if errors!={} {skin_geometry_free(&next);return false}
    skin_geometry_free(skin)
    skin^=next
    return true
}

// A vertex of a triangle where the palette poses it.
@(private)
skin_vertex_place :: proc(placed:^editor.Thumbnail_Vertex,skin:^Subject_Skin,index:u32) {
    vertex,influence:=skin.geometry.vertices[index],skin.geometry.influences[index]
    m:mm.Mat4
    for weight,i in influence.weights {
        if weight>0 && int(influence.joints[i])<len(skin.palette) {m+=skin.palette[influence.joints[i]]*mm.Mat4(f32(weight)/255)}
    }
    turn:=mm.Mat3(m)
    tangent,sign:=mm.tangent_unpack(vertex.tangent)
    along:=linalg.normalize0(turn*tangent)
    placed.position=(m*mm.Vec4{vertex.position.x,vertex.position.y,vertex.position.z,1}).xyz
    placed.normal=linalg.normalize0(linalg.transpose(linalg.adjugate(turn))*mm.normal_unpack(vertex.normal))
    placed.tangent={along.x,along.y,along.z,sign}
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
subject_skin_free :: proc(skin:^Subject_Skin) {
    skin_geometry_free(&skin.geometry)
    delete(skin.parents);delete(skin.names);delete(skin.rest);delete(skin.local);delete(skin.world);delete(skin.palette)
    skin^={}
}

@(private)
subject_skins_clear :: proc(sub:^Subject) {
    for &skin in sub.skins {subject_skin_free(&skin)}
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
    return true
}

// The bones of a skin at rest with what the clip of at puts over them, from root,
// and the palette that poses its vertices.
@(private)
skin_pose :: proc(skin:^Subject_Skin,at:Clip_Time,root:mm.Transform)->bool {
    for rest,i in skin.rest {
        skin.local[i]=rest
        clip_put(at,skin.names[i],&skin.local[i])
    }
    skeleton:=anim.Skeleton{parents=skin.parents,names=skin.names,rest=skin.rest}
    if !anim.skeleton_world(skeleton,skin.local,skin.world,root) {return false}
    // Thumbnail vertices are already in subject space, so mesh world and its inverse cancel.
    for joint,i in skin.geometry.joints {skin.palette[i]=mm.transform_matrix(skin.world[joint.node])*joint.inverse_bind}
    return true
}

// The skinned vertices of a skin where its triangles are, one per index.
@(private)
skin_place :: proc(skin:^Subject_Skin,vertices:[]editor.Thumbnail_Vertex)->bool {
    if len(vertices)!=len(skin.geometry.indices) {return false}
    for index,i in skin.geometry.indices {skin_vertex_place(&vertices[i],skin,index)}
    return true
}

@(private)
subject_skins_place :: proc(p:^Animation)->bool {
    sub:=&p.subject
    for &skin in sub.skins {
        if len(skin.palette)==0 || skin.rig_part<0 || skin.rig_part>=sub.part_count {return false}
        if !skin_pose(&skin,{&p.lib,sub.clip,sub.time},sub.worlds[skin.rig_part]) {return false}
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
