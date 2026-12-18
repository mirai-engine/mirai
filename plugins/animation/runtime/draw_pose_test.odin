package anim

import "core:math/linalg"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:std/base"
import mm "mirai:std/math"

@(test)
attachment_and_camera_sample_the_same_draw_pose_as_skinning :: proc(t:^testing.T) {
    w:Rig_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    poses:Rig_Poses;defer rig_poses_free(&poses)
    draws:erender.Draw_Transforms;defer erender.draw_transforms_free(&draws)
    rig,held,camera:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    append(&w.playback.rigs,Rig{entity=rig})
    pose:=state_get(&w.playback,rig)
    pose^=rig_test_state(rig,2,1)
    test_state_sockets(pose)
    pose.pose_ready=true
    w.playback.frame,pose.changed=2,2
    if !testing.expect(t,rig_poses_layout(&poses,&w.playback)) {return}
    before:=playing_pose(pose,.Previous)
    current:=playing_pose(pose,.Local)
    current[1].rotation=mm.quat_axis_angle({0,0,1},mm.PI/2)
    current[2].position.y=2

    attachment:=BONE_ATTACHMENT_DEFAULT
    attachment.rig,attachment.bone=rig,bone_ref("joint2")
    attachment.offset.position={.25,0,0}
    core.add(&w.attachments,held,attachment)
    driver:=CAMERA_BONE_DRIVER_DEFAULT
    driver.rig,driver.bone,driver.weight=rig,bone_ref("joint2"),.5
    driver.offset.position.y=1.6
    core.add(&w.drivers,camera,driver)
    core.add(&w.parents,camera,{entity=rig})
    for e in ([3]core.Entity{rig,held,camera}) {
        core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
        core.add(&w.worlds,e,{transform=mm.TRANSFORM_IDENTITY,previous=mm.TRANSFORM_IDENTITY})
    }
    test_world_settle(&w)
    binding:=modifier_rig_add(&w.modifiers,rig)
    attachment_add(&w.modifiers,binding,Attachment_Binding{entity=held,bone=base.name_hash("joint2"),
        offset=attachment.offset,index=-1})
    problems:core.Problems
    joints:=[1]asset.Rig_Joint{{node=1,inverse_bind=1}}
    for spawned in ([2]bool{true,false}) {
        root:=core.edit(&w.worlds,rig)
        root.transform={position={42,5,0},rotation=mm.quat_axis_angle({0,1,0},.8),scale=1}
        // A spawn has one place; the previous place of a teleport is rebased by core.Jumps.
        root.previous=root.transform
        if !spawned {root.previous.position.x-=2}
        simulated:[3]mm.Transform
        if !testing.expect(t,rig_draw_bones(pose,root.transform,1,simulated[:])) {return}
        copy(pose.world,simulated[:])
        attachments_place(pose,{problems=&problems},&w.modifiers,&w.transforms,core.read(&w.parents),
            mm.TRANSFORM_IDENTITY,.1)
        test_world_settle(&w)
        worlds:=core.read(&w.worlds);parents:=core.read(&w.parents)
        for alpha in ([3]f32{0,.5,1}) {
            frame:=core.Frame_Time{alpha=alpha}
            animation_draw_poses(&poses,core.ref(&w.playback),core.ref(&w.modifiers),
                core.read(&w.drivers),core.read(&w.attachments),core.read(&w.transforms),parents,
                worlds,&draws,frame,&problems,{playing=true},nil,nil,{})
            basis:=erender.drawn_transform(root^,frame)
            parent:=mm.transform_interpolate(before[1],current[1],alpha)
            tip:=mm.transform_interpolate(before[2],current[2],alpha)
            bone:=mm.transform_compose(mm.transform_compose(basis,parent),tip)
            expected:=mm.transform_compose(bone,attachment.offset)
            attached:=core.entity_map_get(&draws.roots,held)
            if !testing.expect(t,attached!=nil) {return}
            testing.expectf(t,linalg.length(attached.transform.position-expected.position)<1e-5 &&
                mm.quat_angle(attached.transform.rotation,expected.rotation)<1e-4,
                "alpha %v attachment: %v vs %v",alpha,attached.transform,expected)

            skinned:[3]mm.Transform
            palette:[1]mm.Mat4
            work:=Pose_Palette_Work{parents=pose.shared_topology.parents[:],current=current,
                previous=before,world=skinned[:],joints=joints[:],palette=palette[:],
                basis=basis,inverse=1,alpha=alpha,bone_offset=1,enabled=true}
            palette_work_evaluate(&work)
            testing.expect(t,work.ok && linalg.length(mm.Vec3{palette[0][0,3],palette[0][1,3],palette[0][2,3]}-bone.position)<1e-5)

            rest:=mm.TRANSFORM_IDENTITY;rest.position.y=1
            local_bone:=mm.transform_compose(parent,tip)
            delta,_:=mm.transform_relative(local_bone,rest)
            want_camera:=mm.transform_compose(basis,mm.transform_compose(driver.offset,
                mm.transform_interpolate(mm.TRANSFORM_IDENTITY,delta,driver.weight)))
            camera_world,_:=core.get(worlds,camera)
            shown:=erender.drawn_entity(camera_world,frame,parents,worlds,camera,core.ref(&draws),live=true)
            testing.expectf(t,linalg.length(shown.position-want_camera.position)<1e-5 &&
                mm.quat_angle(shown.rotation,want_camera.rotation)<1e-4,
                "alpha %v camera: %v vs %v",alpha,shown,want_camera)
        }
    }
    testing.expect_value(t,problems.count,0)
}

@(test)
a_viewmodel_keeps_its_animated_eye_on_the_live_camera_between_ticks :: proc(t:^testing.T) {
    w:Rig_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    poses:Rig_Poses;defer rig_poses_free(&poses)
    draws:erender.Draw_Transforms;defer erender.draw_transforms_free(&draws)
    hierarchy:core.Hierarchy;defer core.value_free(&hierarchy,type_info_of(core.Hierarchy))
    eyes:core.Table(Viewmodel_Eye);defer core.table_destroy(&eyes)
    cameras:core.Table(erender.Camera);defer core.table_destroy(&cameras)
    camera,root:=core.create(&w.entities),core.create(&w.entities)
    rig,hands,muzzle:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.table_append(&cameras,camera,erender.CAMERA_DEFAULT)
    eye:=VIEWMODEL_EYE_DEFAULT
    eye.rig,eye.bone,eye.offset.position=rig,bone_ref("joint2"),{.1,.02,0}
    core.table_append(&eyes,root,eye)
    core.add(&w.parents,root,{entity=camera})
    for e in ([3]core.Entity{rig,hands,muzzle}) {core.add(&w.parents,e,{entity=root})}
    for e in ([5]core.Entity{camera,root,rig,hands,muzzle}) {
        core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
        core.add(&w.worlds,e,{transform=mm.TRANSFORM_IDENTITY,previous=mm.TRANSFORM_IDENTITY})
    }
    attachment:=BONE_ATTACHMENT_DEFAULT
    attachment.rig,attachment.bone=rig,bone_ref("joint1")
    attachment.offset.position={.1,.2,-.8}
    core.add(&w.attachments,muzzle,attachment)
    test_world_settle(&w)
    if !testing.expect(t,core.hierarchy_settle(&hierarchy,&w.parents,&w.entities)) {return}
    append(&w.playback.rigs,Rig{entity=rig})
    pose:=state_get(&w.playback,rig)
    pose^=rig_test_state(rig,2,1)
    test_state_sockets(pose,{name=base.name_hash("muzzle"),bone=1,offset=attachment.offset})
    pose.pose_ready=true
    w.playback.frame,pose.changed=2,2
    if !testing.expect(t,rig_poses_layout(&poses,&w.playback)) {return}
    poses.rigs[0].tick=w.playback.frame
    playing_pose(pose,.Local)[1].rotation=mm.quat_axis_angle({0,0,1},.8)
    playing_pose(pose,.Local)[2].position.y=1.3
    binding:=modifier_rig_add(&w.modifiers,rig)
    attachment_add(&w.modifiers,binding,Attachment_Binding{entity=muzzle,
        bone=base.name_hash("joint1"),offset=attachment.offset,index=-1})
    problems:core.Problems
    if !testing.expect(t,rig_draw_bones(pose,mm.TRANSFORM_IDENTITY,1,pose.world[:])) {return}
    parents,locals,worlds:=core.read(&w.parents),core.read(&w.transforms),core.read(&w.worlds)
    attachments_place(pose,{problems=&problems},&w.modifiers,&w.transforms,parents,
        mm.TRANSFORM_IDENTITY,.1)
    // The camera driver can turn after the rig and its sockets were placed.
    fixed_camera:=mm.Transform{position={10,1.6,3},rotation=mm.quat_axis_angle({0,1,0},.6),scale=1.5}
    core.edit(&w.transforms,camera)^=core.from_math(fixed_camera)
    test_world_settle(&w)
    place :: proc(eyes:^core.Table(Viewmodel_Eye),w:^Rig_World,poses:^Rig_Poses,
        hierarchy:^core.Hierarchy,cameras:^core.Table(erender.Camera),problems:^core.Problems) {
        animation_place_viewmodel_eyes(core.read(eyes),core.ref(&w.playback),poses,&w.transforms,
            core.read(&w.parents),core.ref(hierarchy),core.read(cameras),problems)
    }
    core.edit(&eyes,root).enabled=false
    place(&eyes,&w,&poses,&hierarchy,&cameras,&problems)
    testing.expect_value(t,core.at(&w.transforms,core.row_of(locals,root)),core.TRANSFORM_IDENTITY)
    core.edit(&eyes,root).enabled=true
    testing.expect(t,core.owner_set(&w.transforms,root,1))
    locked:core.Problems
    place(&eyes,&w,&poses,&hierarchy,&cameras,&locked)
    testing.expect(t,core.problem_find(&locked,root,"animation.viewmodel_eye_owner")!=nil)
    testing.expect_value(t,core.at(&w.transforms,core.row_of(locals,root)),core.TRANSFORM_IDENTITY)
    testing.expect(t,core.owner_set(&w.transforms,root,0))
    place(&eyes,&w,&poses,&hierarchy,&cameras,&problems)
    test_world_settle(&w)
    centered,_:=core.get(locals,root)
    fixed_eye,found:=bone_world(core.ref(&poses),rig,eye.bone)
    testing.expect(t,found && linalg.length(mm.transform_point(fixed_eye,eye.offset.position)-
        fixed_camera.position)<1e-5)
    socket,ok:=socket_world(core.ref(&poses),rig,"muzzle")
    placed,_:=core.world_of(locals,parents,muzzle)
    testing.expect(t,ok && linalg.length(socket.position-placed.position)<1e-5)
    for alpha,i in ([4]f32{0,.25,.75,1}) {
        frame:=core.Frame_Time{alpha=alpha}
        live:=mm.Transform{position={16000+f32(i)*.08,1.6,3},
            rotation=mm.quat_axis_angle({0,1,0},.15*f32(i)),scale=1}
        core.edit(&w.worlds,camera).transform=live
        test_world_settle(&w)
        chosen:=erender.View_Camera{entity=camera,live=true}
        animation_draw_poses(&poses,core.ref(&w.playback),core.ref(&w.modifiers),
            core.read(&w.drivers),core.read(&w.attachments),locals,parents,worlds,
            &draws,frame,&problems,{playing=true},core.read(&cameras),nil,core.ref(&chosen))
        animation_viewmodel_eyes(core.read(&eyes),core.ref(&w.playback),&poses,locals,parents,
            worlds,core.ref(&hierarchy),core.read(&cameras),nil,&draws,frame,&problems,core.ref(&chosen))
        drawn:=core.entity_map_get(&draws.roots,muzzle)
        if !testing.expect(t,drawn!=nil && drawn.anchor==live.position) {return}
        for e in ([2]core.Entity{rig,hands}) {
            world,_:=core.get(worlds,e)
            anchor,basis:=erender.mesh_draw_transform(world,frame,
                (^core.Table(erender.Draw_Offset,.Read))(nil),parents,worlds,locals,
                core.read(&cameras),e,core.ref(&draws),core.ref(&chosen))
            bones:[3]mm.Transform
            if !testing.expect(t,rig_draw_bones(pose,basis,alpha,bones[:])) {return}
            at:=mm.transform_point(bones[2],eye.offset.position)
            testing.expectf(t,anchor==live.position && basis.rotation==live.rotation &&
                linalg.length(at)<1e-5,"alpha %v: drawn eye %v from camera",alpha,at)
            expected:=mm.transform_point(bones[1],attachment.offset.position)
            testing.expectf(t,linalg.length(expected-drawn.transform.position)<1e-5,
                "alpha %v: muzzle %v vs %v",alpha,drawn.transform.position,expected)
        }
        fixed,_:=core.get(locals,root)
        testing.expect_value(t,fixed,centered)
    }
    // An eye directly on the rig needs no attachment to request a full draw pose.
    core.entity_map_clear(&draws.roots)
    core.entity_map_clear(&poses.draw_rigs)
    direct:core.Table(Viewmodel_Eye)
    defer core.table_destroy(&direct)
    core.table_append(&direct,rig,eye)
    frame:=core.Frame_Time{alpha=.5}
    chosen:=erender.View_Camera{entity=camera,live=true}
    animation_viewmodel_eyes(core.read(&direct),core.ref(&w.playback),&poses,locals,parents,
        worlds,core.ref(&hierarchy),core.read(&cameras),nil,&draws,frame,&problems,core.ref(&chosen))
    testing.expect(t,core.entity_map_get(&poses.draw_rigs,rig)!=nil)
    carried:=core.entity_map_get(&draws.roots,rig)
    if !testing.expect(t,carried!=nil) {return}
    bones:[3]mm.Transform
    if !testing.expect(t,rig_draw_bones(pose,carried.transform,frame.alpha,bones[:])) {return}
    testing.expect(t,linalg.length(mm.transform_point(bones[2],eye.offset.position))<1e-5)
    testing.expect_value(t,problems.count,0)
}
