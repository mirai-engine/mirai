package anim

import "mirai:core"
import erender "mirai:engine/render"
import lib "mirai:std/anim"
import mm "mirai:std/math"

rig_draw_alpha :: proc(pose:^Playing,tick:u64,alpha:f32) -> f32 {
    return mm.saturate(alpha) if pose.changed==tick else 1
}

rig_draw_bones :: proc(pose:^Playing,basis:mm.Transform,alpha:f32,out:[]mm.Transform) -> bool {
    return lib.pose_world(playing_topology(pose).parents[:],playing_pose(pose,.Local),out,
        basis,playing_pose(pose,.Previous),alpha,true)
}

@(private)
draw_bones_room :: proc(buffer:^[dynamic]mm.Transform,count:int) -> []mm.Transform {
    if len(buffer)<count && resize(buffer,count)!=nil {return nil}
    return buffer[:count]
}

// Aim and gameplay still read the finished tick. Only presentation reads these placements.
@(step="late",loops="game editor",stage="end",after="transforms_propagate",before="camera_blend camera_view")
animation_draw_poses :: proc(
    poses:^Rig_Poses,playback:core.Ref(Playback),modifiers:core.Ref(Modifier_Runtime),
    drivers:^core.Table(Camera_Bone_Driver,.Read),attachments:^core.Table(Bone_Attachment,.Read),
    transforms:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),
    worlds:^core.Table(core.World_Transform,.Read),draws:^erender.Draw_Transforms,
    frame:core.Frame_Time,problems:^core.Problems,time:core.Time,
    cameras:^core.Table(erender.Camera,.Read),offsets:^core.Table(erender.Draw_Offset,.Read),
    chosen:core.Ref(erender.View_Camera),
) {
    if draws==nil || poses==nil {return}
    if poses.allocator.procedure!=nil {context.allocator=poses.allocator}
    core.entity_map_clear(&draws.roots)
    core.entity_map_clear(&poses.draw_rigs)
    if playback.ptr==nil {return}
    if time.playing {
        for row in 0..<core.count(drivers) {
            e:=core.entity_at(drivers,row)
            driver:=core.at(drivers,row)
            if !driver.enabled || !(driver.weight>=0 && driver.weight<=1) ||
                !core.has(worlds,e) || core.owner(transforms,e)!=0 {continue}
            pose:=constraint_playing(playback,driver.rig)
            if pose==nil || !pose.pose_ready || pose.shared_topology==nil {continue}
            bone:=bone_resolve(pose,driver.bone)
            if bone<=0 {continue}
            bones:=draw_bones_room(&poses.draw_bones,pose.pose_count)
            if bones==nil {memory_problem(problems,e,"the draw pose of its camera rig");continue}
            alpha:=rig_draw_alpha(pose,playback.frame,frame.alpha)
            world,placed:=core.get(worlds,driver.rig)
            if !placed {continue}
            basis:=mm.Transform{rotation=1,scale=erender.drawn_transform(world,frame).scale}
            if !rig_draw_bones(pose,basis,alpha,bones) {continue}
            if delta,ok:=camera_bone_delta_of(bones,bone,pose.shared_topology);ok {
                transform:=camera_bone_transform(driver,delta)
                if _,placed:=core.entity_map_put(&draws.roots,e,{transform=transform,local=true});!placed {
                    memory_problem(problems,e,"its camera draw transform")
                } else if _,kept:=core.entity_map_put(&poses.draw_rigs,driver.rig,true);!kept {
                    memory_problem(problems,e,"its camera rig draw pose")
                }
            }
        }
    }
    if core.count(attachments)==0 {return}
    for &pose in playback.states {
        if rig_find(playback.ptr,pose.entity)<0 || !finishes_first(playback.ptr,&pose) {continue}
        attachments_draw(poses,playback.frame,&pose,modifiers,attachments,transforms,parents,
            worlds,draws,frame,problems,cameras,offsets,chosen)
    }
    // Rigs attached to another rig take the already placed draw transform of their entity.
    for follow in playback.follow_order {
        pose:=constraint_playing(playback,follow.entity)
        if pose==nil || finishes_first(playback.ptr,pose) {continue}
        attachments_draw(poses,playback.frame,pose,modifiers,attachments,transforms,parents,
            worlds,draws,frame,problems,cameras,offsets,chosen)
    }
}

@(private)
attachments_draw :: proc(
    poses:^Rig_Poses,tick:u64,pose:^Playing,modifiers:core.Ref(Modifier_Runtime),
    attachments:^core.Table(Bone_Attachment,.Read),transforms:^core.Table(core.Transform,.Read),
    parents:^core.Table(core.Parent,.Read),worlds:^core.Table(core.World_Transform,.Read),
    draws:^erender.Draw_Transforms,frame:core.Frame_Time,problems:^core.Problems,
    cameras:^core.Table(erender.Camera,.Read),offsets:^core.Table(erender.Draw_Offset,.Read),
    chosen:core.Ref(erender.View_Camera)={},
) {
    rig:=modifier_rig(modifiers,pose.entity)
    if !pose.pose_ready || rig.row==nil || len(rig.attachments)==0 {return}
    world,placed:=core.get(worlds,pose.entity)
    if !placed {return}
    bones:=draw_bones_room(&poses.draw_bones,pose.pose_count)
    if bones==nil {memory_problem(problems,pose.entity,"the draw pose of its attachments");return}
    anchor,basis:=erender.mesh_draw_transform(world,frame,offsets,parents,worlds,transforms,
        cameras,pose.entity,core.ref(draws),chosen)
    if !rig_draw_bones(pose,basis,rig_draw_alpha(pose,tick,frame.alpha),bones) {return}
    previous:[]mm.Transform
    alpha:=mm.saturate(frame.alpha)
    for &binding in rig.attachments {
        e:=binding.entity
        config,enabled:=core.get(attachments,e)
        if !enabled || !config.enabled || config.rig!=pose.entity || !core.has(worlds,e) ||
            core.owner(transforms,e)!=0 || binding.bound!=pose.bound {continue}
        before,now:=binding.draw_previous,binding.draw_current
        if !now.valid || now.bone<0 || int(now.bone)>=len(bones) {continue}
        if alpha<1 && before.valid && before.bone!=now.bone && previous==nil {
            previous=draw_bones_room(&poses.draw_previous,pose.pose_count)
            start:=frame;start.alpha=0
            if previous==nil {memory_problem(problems,e,"the prior draw pose of its attachment");return}
            _,start_basis:=erender.mesh_draw_transform(world,start,offsets,parents,worlds,
                transforms,cameras,pose.entity,core.ref(draws),chosen)
            if !rig_draw_bones(pose,start_basis,rig_draw_alpha(pose,tick,0),previous) {return}
        }
        transform:=attachment_draw_transform(before,now,bones,previous,alpha)
        if _,placed:=core.entity_map_put(&draws.roots,e,{transform=transform,anchor=anchor});!placed {
            memory_problem(problems,e,"its attachment draw transform")
        } else if _,kept:=core.entity_map_put(&poses.draw_rigs,pose.entity,true);!kept {
            memory_problem(problems,e,"its attachment rig draw pose")
        }
    }
}

@(private)
attachment_draw_transform :: proc(before,now:Attachment_Sample,bones,previous:[]mm.Transform,alpha:f32) -> mm.Transform {
    offset:=now.offset
    if alpha<1 && before.valid {
        from:=before.offset
        if before.bone!=now.bone {
            from=now.offset
            if before.bone>=0 && int(before.bone)<len(previous) && int(now.bone)<len(previous) {
                old:=mm.transform_compose(previous[before.bone],before.offset)
                if local,ok:=mm.transform_relative(old,previous[now.bone]);ok {from=local}
            }
        }
        if from!=offset {offset=mm.transform_interpolate(from,offset,alpha)}
    }
    return mm.transform_compose(bones[now.bone],offset)
}

@(component,description="Centers a camera-carried root on a bone of its rig, at the tick and between ticks.")
Viewmodel_Eye :: struct {
    rig:core.Entity,
    bone:Bone_Ref,
    offset:mm.Transform, // eye point in the bone's space
    enabled:bool,
}
VIEWMODEL_EYE_DEFAULT :: Viewmodel_Eye{offset=mm.TRANSFORM_IDENTITY,enabled=true}

@(private)
viewmodel_eye_delta :: proc(root:core.Entity,eye:Viewmodel_Eye,pose:^Playing,bones:[]mm.Transform,
    camera:mm.Vec3,transforms:^core.Table(core.Transform,$A),parents:^core.Table(core.Parent,.Read),
    problems:^core.Problems) -> (delta:mm.Vec3,ok:bool) {
    if !core.has(transforms,root) || core.owner(transforms,root)!=0 {
        core.report(problems,root,"animation.viewmodel_eye_owner",
            "give the Viewmodel_Eye root a Transform that no other component owns")
        return
    }
    bone:=bone_resolve(pose,eye.bone)
    if !core.is_under(parents,eye.rig,root) || bone<=0 || bone>=len(bones) ||
        !profile_vector(eye.offset.position) {
        core.report(problems,root,"animation.viewmodel_eye",
            "name a bone on a rig at or under the Viewmodel_Eye root and a finite eye offset")
        return
    }
    delta=camera-mm.transform_point(bones[bone],eye.offset.position)
    return delta,profile_vector(delta)
}

// A camera driver can move the whole hierarchy after animation_place. Rebase the
// finished bones and sockets too, so a query in this tick sees the new placement.
@(private)
viewmodel_pose_place :: proc(poses:^Rig_Poses,pose:^Playing,transforms:^core.Table(core.Transform),
    parents:^core.Table(core.Parent,.Read)) {
    if pose==nil || !pose.pose_ready || pose.shared_topology==nil {return}
    bones,_,_,placed:=world_slice(core.ref(poses),pose.entity)
    if !placed || len(bones)==0 {return}
    basis,ok:=core.world_of(transforms,parents,pose.entity)
    if !ok || basis==bones[0] {return}
    if basis.rotation==bones[0].rotation && basis.scale==bones[0].scale {
        delta:=basis.position-bones[0].position
        for &bone in bones {bone.position+=delta}
    } else if !rig_draw_bones(pose,basis,1,bones) {return}
    rig_sockets_place(poses,pose)
}

@(step="fixed",loops="game",stage="react",after="animation_place animation_camera_bones",before="animation_cues animation_hit_zones")
animation_place_viewmodel_eyes :: proc(
    eyes:^core.Table(Viewmodel_Eye,.Read),playback:core.Ref(Playback),poses:^Rig_Poses,
    transforms:^core.Table(core.Transform),parents:^core.Table(core.Parent,.Read),
    hierarchy:core.Ref(core.Hierarchy),cameras:^core.Table(erender.Camera,.Read),problems:^core.Problems,
) {
    for row in 0..<core.count(eyes) {
        eye:=core.at(eyes,row)
        if !eye.enabled {continue}
        root:=core.entity_at(eyes,row)
        pose:=constraint_playing(playback,eye.rig)
        if pose==nil || !pose.pose_ready || pose.shared_topology==nil {continue}
        bones,_,tick,posed:=world_slice(core.ref(poses),eye.rig)
        if !posed || tick!=playback.frame {continue}
        parent:=core.parent_of(hierarchy,root)
        camera:=core.ancestor_with(parents,cameras,parent)
        target,placed:=core.world_of(transforms,parents,camera)
        above,found:=core.world_of(transforms,parents,parent)
        if !placed || !found {
            core.report(problems,root,"animation.viewmodel_camera",
                "place the Viewmodel_Eye root under a Camera with a Transform")
            continue
        }
        viewmodel_pose_place(poses,pose,transforms,parents)
        delta,ok:=viewmodel_eye_delta(root,eye,pose,bones,target.position,transforms,parents,problems)
        if !ok {continue}
        if abs(above.scale.x)<1e-8 || abs(above.scale.y)<1e-8 || abs(above.scale.z)<1e-8 {
            core.report(problems,root,"animation.viewmodel_scale",
                "give every parent of the Viewmodel_Eye root a nonzero scale")
            continue
        }
        if delta!={} {core.free(transforms,root).position+=mm.transform_inverse_vector(above,delta)}
        for e:=root;e!=core.NONE;e=core.subtree_next(hierarchy,root,e) {
            viewmodel_pose_place(poses,constraint_playing(playback,e),transforms,parents)
        }
    }
}

// Camera-carried draws already include the fixed root. Only the residual from
// interpolation moves the drawn root and the absolute attachment draws below it.
@(step="late",loops="game editor",stage="end",after="animation_draw_poses",before="camera_blend camera_view")
animation_viewmodel_eyes :: proc(
    eyes:^core.Table(Viewmodel_Eye,.Read),playback:core.Ref(Playback),poses:^Rig_Poses,
    transforms:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),
    worlds:^core.Table(core.World_Transform,.Read),hierarchy:core.Ref(core.Hierarchy),
    cameras:^core.Table(erender.Camera,.Read),offsets:^core.Table(erender.Draw_Offset,.Read),
    draws:^erender.Draw_Transforms,frame:core.Frame_Time,problems:^core.Problems,chosen:core.Ref(erender.View_Camera),
) {
    if poses==nil || draws==nil {return}
    if poses.allocator.procedure!=nil {context.allocator=poses.allocator}
    for row in 0..<core.count(eyes) {
        eye:=core.at(eyes,row)
        if !eye.enabled {continue}
        root:=core.entity_at(eyes,row)
        pose:=constraint_playing(playback,eye.rig)
        if pose==nil || !pose.pose_ready || pose.shared_topology==nil {continue}
        anchor,shown,ok:=erender.camera_carried(frame,offsets,parents,worlds,transforms,
            cameras,root,core.ref(draws),chosen)
        origin,basis,carried:=erender.camera_carried(frame,offsets,parents,worlds,transforms,
            cameras,eye.rig,core.ref(draws),chosen)
        if !ok || !carried {
            core.report(problems,root,"animation.viewmodel_camera",
                "place the Viewmodel_Eye root and rig under a Camera without a Draw_Offset")
            continue
        }
        bones:=draw_bones_room(&poses.draw_bones,pose.pose_count)
        if bones==nil {memory_problem(problems,root,"the draw pose of its viewmodel");continue}
        if !rig_draw_bones(pose,basis,rig_draw_alpha(pose,playback.frame,frame.alpha),bones) {continue}
        delta,valid:=viewmodel_eye_delta(root,eye,pose,bones,anchor-origin,transforms,parents,problems)
        if !valid {continue}
        if _,kept:=core.entity_map_put(&poses.draw_rigs,eye.rig,true);!kept {
            memory_problem(problems,root,"its viewmodel rig draw pose")
            continue
        }
        shown.position+=delta
        if _,kept:=core.entity_map_put(&draws.roots,root,{transform=shown,anchor=anchor});!kept {
            memory_problem(problems,root,"its viewmodel draw transform")
            continue
        }
        for e:=core.subtree_next(hierarchy,root,root);e!=core.NONE;e=core.subtree_next(hierarchy,root,e) {
            if draw:=core.entity_map_get(&draws.roots,e);draw!=nil && !draw.local {
                draw.transform.position+=delta
            }
        }
    }
}
