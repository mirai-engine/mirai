package anim

import "core:log"
import "core:mem"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

// The last bone animates without weights. All 63 weighted joints stay at bind so the
// full presentation step runs on CPU without acquiring a renderer pose or a device.
// mirai test --no-gpu plugins/animation/runtime skin_cpu_test.odin -define:SKIN_BENCH=true
@(test)
skin_crowd_presentation :: proc(t:^testing.T) {
    BENCH :: #config(SKIN_BENCH,false)
    COUNT :: 1000 when BENCH else 10
    FRAMES :: 100 when BENCH else 3
    BONES :: 64
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator);defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    meshes:core.Table(erender.Mesh_Renderer);defer core.table_destroy(&meshes)
    skins:core.Table(Pose_Source);defer core.table_destroy(&skins)
    worlds:core.Table(core.World_Transform);defer core.table_destroy(&worlds)
    parents:core.Table(core.Parent)
    hidden:core.Table(erender.Hidden)
    elsewhere:core.Table(erender.Drawn_Elsewhere)
    cameras:core.Table(erender.Camera)
    view:=core.VIEW_DEFAULT
    view.position={};view.size={1920,1080}
    mesh:=base.Asset_Id{1,2}
    assets:host.Assets
    assets.index=make(type_of(assets.index));defer delete(assets.index)
    assets.index[mesh]={kind=.Mesh}
    append(&assets.meshes,host.Assets_Mesh{handle=1,bounds_min=-1,bounds_max=1})
    defer delete(assets.meshes)
    cache:Skin_Runtime;defer skin_runtime_free(&cache)
    cache.rig_rows=make(map[base.Asset_Id]u32);cache.rig_rows[mesh]=0
    joints:=make([]asset.Rig_Joint,BONES-1)
    for &joint,i in joints {
        joint={node=u32(i),inverse_bind=1}
        joint.inverse_bind[1,3]=-f32(i+1)/64
    }
    append(&cache.rigs,Skin_Rig{id=mesh,checked=assets_stamp(&assets),revision=1,joints=joints})
    playback:Playback;defer playback_free(&playback)
    for i in 0..<COUNT {
        owner:=core.entity_make(2*i+1,1)
        other:=core.entity_make(2*i+2,1)
        append(&playback.rigs,Rig{entity=owner})
        pose:=state_get(&playback,owner)
        if !testing.expect(t,pose!=nil && playing_pose_resize(pose,BONES+1)) {return}
        pose.pose_ready=true
        pose.parents=make([]i32,BONES+1)
        for &bone,j in playing_pose(pose,.Local) {
            pose.parents[j]=i32(j-1)
            bone=mm.TRANSFORM_IDENTITY
            bone.position.y=1.0/64
        }
        copy(playing_pose(pose,.Previous),playing_pose(pose,.Local))
        playing_pose(pose,.Local)[BONES].rotation=mm.quat_axis_angle({1,0,0},.7)
        placement:=mm.TRANSFORM_IDENTITY
        placement.position={f32(i%10),0,-20 if i%10==0 else 20}
        for e in ([2]core.Entity{owner,other}) {
            core.table_append(&worlds,e,{transform=placement,previous=placement})
            core.table_append(&meshes,e,{mesh=mesh})
        }
        core.table_append(&skins,other,{rig=owner})
    }
    renderer:=new(erender.Renderer);defer free(renderer)
    app:=new(host.App);defer free(app)
    app.renderer=renderer
    system:jobs.Job_System
    if !testing.expect(t,jobs.system_init(&system,{threads=2})) {return}
    defer jobs.system_destroy(&system)
    problems:core.Problems
    state:Skin_Instances;defer skin_instances_free(&state)
    budget:Budget_Runtime;defer budget_runtime_free(&budget)
    {
        temp:=context.temp_allocator
        context.temp_allocator=context.allocator
        start:time.Tick
        before:=tracker.total_allocation_count
        palettes:=0
        config:=ANIMATION_BUDGET_CONFIG_DEFAULT
        when !BENCH {config.max_palette_updates=1}
        correct:=true
        for frame in 0..<FRAMES+2 {
            when !BENCH {
                view.rotation=mm.quat_axis_angle({0,1,0},mm.PI) if frame==2 else 1
                app.extras.texture_view_count=1 if frame==4 else 0
            }
            if frame==2 {before=tracker.total_allocation_count;start=time.tick_now()}
            playback.frame+=1
            for &pose in playback.states {pose.changed=playback.frame}
            animation_skin(core.read(&meshes),core.read(&skins),core.read(&parents),
                core.read(&worlds),nil,core.read(&hidden),core.read(&elsewhere),
                &cache,&state,&assets,renderer,nil,&system,context.allocator,{playing=true},
                {dt=1.0/60,alpha=f32(frame%8)/8},core.ref(&playback),{},&problems,
                nil,&budget,config,nil,{},core.ref(&view),app,
                {},{},nil,nil,core.read(&cameras),nil,{})
            if frame>=2 {palettes+=len(state.work)}
            when !BENCH {
                visible:=9 if frame==2 else 10 if frame==4 else 1
                correct &&=len(state.candidates)==visible && len(state.work)==2*visible
                shared:=0
                for work in state.work {shared+=int(work.next!=0)}
                correct &&=shared==visible
                for &instance,i in state.instances.values {
                    index:=(core.entity_index(state.instances.entities[i])-1)/2
                    shown:=frame==4 || (index==0)!=(frame==2)
                    correct &&=instance.reset==!shown
                    if !shown {continue}
                    correct &&=instance.pose_version==playback.frame+1
                    pose:=&playback.states[index]
                    direct:[BONES+1]mm.Transform
                    correct &&=rig_draw_bones(pose,mm.TRANSFORM_IDENTITY,f32(frame%8)/8,direct[:])
                    for bone,j in direct {
                        correct &&=instance.world[j]==mm.transform_compose(instance.drawn,bone)
                    }
                    for joint in instance.palette {correct &&=joint==mm.MAT4_IDENTITY}
                }
            }
        }
        elapsed:=time.tick_since(start)
        allocations:=tracker.total_allocation_count-before
        context.temp_allocator=temp
        when BENCH {
            log.infof("%d rigs x 2, 90%% behind, %d frames: %.3f ms/frame, %d palettes/frame, %d allocations",
                COUNT,FRAMES,time.duration_milliseconds(elapsed)/FRAMES,palettes/FRAMES,allocations)
        }
        testing.expect_value(t,allocations,0)
        when BENCH {testing.expect_value(t,palettes,FRAMES*(COUNT/10)*2)}
        testing.expect(t,correct)
        testing.expect_value(t,len(state.instances.values),COUNT*2)
        testing.expect_value(t,problems.count,0)
    }
}

@(test)
skin_keeps_casters_secondary_views_and_limbs_reaching_into_view :: proc(t:^testing.T) {
    view:=core.VIEW_DEFAULT
    view.position={};view.size={800,600}
    renderer:=new(erender.Renderer);defer free(renderer)
    renderer.settings.sun_shadows=true
    suns:core.Table(erender.Sun);defer core.table_destroy(&suns)
    worlds:core.Table(core.World_Transform);defer core.table_destroy(&worlds)
    cameras:core.Table(erender.Camera);defer core.table_destroy(&cameras)
    sun:=core.entity_make(1,1)
    core.table_append(&suns,sun,{shadows=true})
    core.table_append(&worlds,sun,{transform=mm.TRANSFORM_IDENTITY})
    views:=Skin_Views{suns=core.read(&suns)}
    pose:=rig_test_state(sun,2,1);defer playing_free(&pose)
    joints:=[1]asset.Rig_Joint{{node=1,inverse_bind=1}}
    rig:=Skin_Rig{joints=joints[:]}
    mesh:=host.Assets_Mesh{bounds_min=-1,bounds_max=1}
    group:Skin_Rig_Budget
    place:=mm.TRANSFORM_IDENTITY;place.position.z=20
    for projection in ([2]core.View_Projection{.Perspective,.Orthographic}) {
        view.projection,view.height=projection,12
        seen:=skin_visibility(&view,nil,renderer,nil,core.read(&worlds),views)
        testing.expect(t,seen.enabled && skin_outside(seen.eye,place,&pose,&group,&rig,&mesh))
        testing.expect(t,!skin_outside(seen.casters,place,&pose,&group,&rig,&mesh))
        playing_pose(&pose,.Previous)[1].position.z=-25
        group={}
        testing.expect(t,!skin_outside(seen.eye,place,&pose,&group,&rig,&mesh))
        playing_pose(&pose,.Previous)[1].position.z=0
        group={}
    }
    points:core.Table(erender.Point_Light);defer core.table_destroy(&points)
    lamp:=core.entity_make(4,1)
    core.table_append(&points,lamp,erender.POINT_LIGHT_DEFAULT)
    core.table_append(&worlds,lamp,{transform=place})
    renderer.settings.local_shadows=true
    lit:=skin_visibility(&view,nil,renderer,nil,core.read(&worlds),{points=core.read(&points)})
    testing.expect(t,!skin_outside(lit.casters,place,&pose,&group,&rig,&mesh))
    place.position.z+=20
    testing.expect(t,skin_outside(lit.casters,place,&pose,&group,&rig,&mesh))
    view.camera=core.entity_make(2,1)
    core.table_append(&cameras,view.camera,erender.CAMERA_DEFAULT)
    core.table_append(&cameras,core.entity_make(3,1),erender.CAMERA_DEFAULT)
    testing.expect(t,!skin_visibility(&view,nil,renderer,core.read(&cameras),nil,{}).enabled)
    renderer.frame_layout.nested=true
    testing.expect(t,!skin_visibility(&view,nil,renderer,nil,nil,{}).enabled)
}
