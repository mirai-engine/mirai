package anim

import "core:math/linalg"
import "mirai:core"
import "mirai:engine/input"
import erender "mirai:engine/render"
import "mirai:host"
import mm "mirai:std/math"

@(params)
Skin_Views :: struct {
    seats:core.Ref(input.Seats),
    viewmodels:^core.Table(erender.Viewmodel,.Read),
    suns:^core.Table(erender.Sun,.Read),
    points:^core.Table(erender.Point_Light,.Read),
    spots:^core.Table(erender.Spot_Light,.Read),
    rects:^core.Table(erender.Rect_Light,.Read),
}

@(private)
Skin_Visibility :: struct {eye,casters:mm.Frustum,enabled:bool}

// Split screens, texture feeds and nested views can acquire their cameras after skinning.
// With no single known eye keep all poses. Zero planes never reject a box.
@(private)
skin_visibility :: proc(view:^core.View,app:^host.App,renderer:^erender.Renderer,
    cameras:^core.Table(erender.Camera,.Read),worlds:^core.Table(core.World_Transform,.Read),
    views:Skin_Views) -> (result:Skin_Visibility) {
    if view==nil || view.projection==.Custom || view.shift!={} || view.rotation==0 ||
        !(view.size.x>0 && view.size.y>0) || !erender.camera_fov_valid(view.fov) ||
        views.seats.ptr!=nil && views.seats.local_count>1 ||
        cameras!=nil && (core.count(cameras)>1 ||
            core.count(cameras)==1 && !core.has(cameras,view.camera)) ||
        app!=nil && (app.view_count!=0 || app.player_tile_count!=0 || app.scene_shift!={} ||
            app.detail.on || app.extras.texture_view_count!=0) ||
        renderer.frame_layout.nested {return}
    aspect:=view.size.x/view.size.y
    near:=max(view.near,.001) if view.near>0 else core.VIEW_DEFAULT.near
    far:=max(view.far,near+1)
    projection:mm.Mat4
    if view.projection==.Orthographic {
        if !(view.height>0) {return}
        projection=mm.orthographic(view.height*aspect,view.height,near,far)
    } else {
        fov:=view.fov if view.fov>0 else core.VIEW_DEFAULT.fov
        projection=mm.perspective(fov,aspect,near,far)
    }
    // Leave room for jitter at reduced rendering resolutions.
    for size,i in view.size {projection[i,i]*=size/(size+8)}
    result.eye=mm.frustum_from_matrix(projection*mm.view_matrix(view.position,view.rotation))
    if view.far<=0 {result.eye.planes[.Far]={}}
    result.enabled=true
    result.casters=result.eye
    if renderer.settings.local_shadows {
        if renderer.frame_layout.light_hooks {result.casters={};return}
        skin_include_lights(&result.casters,views.points,worlds)
        skin_include_lights(&result.casters,views.spots,worlds)
        skin_include_lights(&result.casters,views.rects,worlds)
    }
    if renderer.settings.sun_shadows && views.suns!=nil {
        // A separating plane remains valid for the entire extrusion toward the sun
        // only when moving toward it cannot leave the plane's inside half-space.
        for i in 0..<core.count(views.suns) {
            if !core.at(views.suns,i).shadows {continue}
            world,ok:=core.get(worlds,core.entity_at(views.suns,i))
            if !ok {continue}
            toward:=mm.quat_rotate(world.rotation,{0,0,1})
            for &plane in result.casters.planes {
                if linalg.dot(plane.normal,toward)<0 {plane={}}
            }
        }
    }
    return
}

// A caster lies between a receiver and its light. Expand the half-spaces once
// per frame to include the emitting surfaces, hence also every such segment.
@(private)
skin_include_lights :: proc(frustum:^mm.Frustum,lights:^core.Table($T,.Read),
    worlds:^core.Table(core.World_Transform,.Read)) {
    if lights==nil || core.count(lights)==0 {return}
    placed:=core.join(lights,worlds)
    for _,light,world in core.each_joined(&placed) {
        if !light.shadows {continue}
        radius:f32
        when T==erender.Rect_Light {radius=.5*linalg.length(world.scale.xy)}
        else {radius=light.radius+.5*light.length}
        for &plane in frustum.planes {
            plane.d=max(plane.d,radius-linalg.dot(plane.normal,world.position))
        }
    }
}

// A bind box alone misses animated limbs. Bound the distance of any vertex from
// its joint in bone space once per mesh, then bound all chains without doing FK.
// A path uses at most the sum of the offsets and the product of expanding scales.
@(private)
skin_outside :: proc(frustum:mm.Frustum,basis:mm.Transform,pose:^Playing,
    group:^Skin_Rig_Budget,rig:^Skin_Rig,source:^host.Assets_Mesh) -> bool {
    center:=basis.position
    if mm.frustum_overlaps_sphere(frustum,{center,0}) {return false}
    if rig.reach==0 {
        for joint in rig.joints {
            box:=mm.aabb_transform({source.bounds_min,source.bounds_max},joint.inverse_bind)
            limit:=linalg.max(linalg.abs(box.min),linalg.abs(box.max))
            rig.reach=max(rig.reach,linalg.length(limit))
        }
    }
    if group.measured!=pose.entity {
        group.measured=pose.entity
        group.length,group.scale=0,1
        previous:=playing_pose(pose,.Previous)
        for bone,i in playing_pose(pose,.Local) {
            if i==0 {continue}
            scale:=linalg.max(linalg.abs(bone.scale),linalg.abs(previous[i].scale))
            group.scale*=max(1,scale.x,scale.y,scale.z)
            group.length+=max(linalg.length(bone.position),linalg.length(previous[i].position))
        }
    }
    scale:=linalg.abs(basis.scale)
    radius:=(group.length+rig.reach)*group.scale*max(scale.x,scale.y,scale.z)
    return finite(radius) && !mm.frustum_overlaps_aabb(frustum,{center-radius,center+radius})
}

@(private)
skin_deformed :: proc(poses:^erender.Posed_Meshes,entity:core.Entity) -> bool {
    held:=core.entity_map_get(&poses.poses,entity)
    return held!=nil && held.deform!=0
}
