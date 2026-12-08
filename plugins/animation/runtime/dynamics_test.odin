package anim

import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:testing"
import "core:slice"
import "mirai:asset"
import "mirai:core"
import "mirai:engine/volume"
import lib "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"

@(private="file")
dynamics_test_config :: proc(name:string,roots:[]Bone_Ref) -> Bone_Dynamics {
    config:=BONE_DYNAMICS_DEFAULT
    base.text_set(config.name[:],name)
    config.roots=roots
    return config
}

@(test)
bone_dynamics_applies_the_cone_to_the_playing_rig :: proc(t:^testing.T) {
    Case :: struct {deg,expected_y:f32}
    for c in ([3]Case{{0,-1},{45,.70710678},{90,0}}) {
        rig:=core.entity_make(1,1)
        state:=rig_test_state(rig,2,1);defer playing_free(&state)
        config:=dynamics_test_config("tail",{bone_ref("joint1")})
        config.settings.root,config.settings.tip={},{}
        config.settings.force={0,-1e6,0}
        config.settings.cone_limit_deg=c.deg
        modifiers:Modifier_Runtime;defer modifier_runtime_free(&modifiers)
        characters:Character_Assets;defer character_assets_free(&characters)
        if !testing.expect(t,test_modifier_profile(&modifiers,&characters,rig,{dynamics={config}})!=nil) {return}
        local:=playing_pose(&state,.Local)
        for _ in 0..<2 {
            copy(local,state.rest[:])
            if !testing.expect(t,test_rigs_apply(&state,&modifiers,&characters,{},nil,nil,
                mm.TRANSFORM_IDENTITY,1.0/60)) {return}
        }
        swung:=mm.quat_rotate(local[1].rotation,{0,1,0})
        testing.expectf(t,abs(swung.y-c.expected_y)<1e-5,"deg=%.0f y=%f want %f",c.deg,swung.y,c.expected_y)
    }
}

@(test)
character_reads_dynamics_with_and_without_the_cone_field :: proc(t:^testing.T) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    root,found:=os.lookup_env("MIRAI_ROOT",context.temp_allocator)
    if !testing.expect(t,found) {return}
    for path in ([2]string{"characters/mirai/mirai_matching.character",
        "animation_gallery/rig_playground/playground_stretch.character"}) {
        file:asset.Asset
        if !testing.expect_value(t,asset.asset_load(&file,fmt.tprintf("%s/demo/assets/%s",root,path)),
            asset.Error.None) {return}
        defer asset.asset_close(&file)
        _,read:=character_view(&file,&types)
        testing.expect_value(t,read,asset.Error.None)
    }
    Settings_Without_Cone :: struct {
        root,tip:lib.Dynamics_Grade,
        gravity,force:mm.Vec3,
        world_damping_location,world_damping_rotation:f32,
        teleport_distance,dummy_bone_length,max_step:f32,
    }
    Definition_Without_Cone :: struct {
        name:[64]u8 `mirai:"text"`,
        settings:Settings_Without_Cone,
        weight:f32,
        enabled:bool,
    }
    Row_Without_Cone :: struct {definition:Definition_Without_Cone,roots,tips,excluded:u8}
    config:=dynamics_test_config("tail",{bone_ref("joint1")})
    config.settings.cone_limit_deg=90
    set:=character_set_make({})
    set.pose.dynamics={config}
    doc:asset.Document;defer asset.document_destroy(&doc)
    if !testing.expect_value(t,character_document(&doc,&types,{1,2},set),asset.Error.None) {return}
    testing.expect_value(t,doc.kind_version,u16(CHARACTER_VERSION))
    for with_cone in ([2]bool{true,false}) {
        if !with_cone {
            table,has_table:=asset.document_table(&doc,"bone_dynamics")
            if !testing.expect(t,has_table) {return}
            asset.document_table_remove(&doc,table)
            s:=config.settings
            old:=[1]Row_Without_Cone{{definition={name=config.name,weight=config.weight,enabled=true,
                settings={s.root,s.tip,s.gravity,s.force,s.world_damping_location,s.world_damping_rotation,
                    s.teleport_distance,s.dummy_bone_length,s.max_step}},roots=1}}
            _,error:=asset.document_put(&doc,&types,"bone_dynamics",old[:])
            if !testing.expect_value(t,error,asset.Error.None) {return}
        }
        bytes,error:=asset.document_bytes(&doc,context.temp_allocator)
        if !testing.expect_value(t,error,asset.Error.None) {return}
        file:asset.Asset
        if !testing.expect_value(t,asset.asset_open(&file,bytes),asset.Error.None) {return}
        defer asset.asset_close(&file)
        view,read:=character_view(&file,&types)
        if !testing.expect_value(t,read,asset.Error.None) ||
            !testing.expect_value(t,len(view.pose.dynamics),1) {return}
        settings:=config.settings
        if !with_cone {settings.cone_limit_deg=0}
        testing.expect_value(t,view.pose.dynamics[0].settings,settings)
    }
}

@(test)
bone_dynamics_binds_multiple_branch_roots_grades_and_rotates_dummy_tips :: proc(t:^testing.T) {
    rig:=core.entity_make(1,1)
    state:=rig_test_state(rig,10,.5)
    defer playing_free(&state)
    copy(state.parents[:],[]i32{-1,0,1,1,2,3,3,6,0,8,0})
    state.rest[3].position.x=.2
    state.rest[5].position.x=.2
    roots:=[2]Bone_Ref{bone_ref("joint1"),bone_ref("joint8")}
    excluded:=[1]Bone_Ref{bone_ref("joint6")}
    config:=dynamics_test_config("hair",roots[:])
    config.excluded=excluded[:]
    config.settings.gravity={}
    config.settings.force={0,0,3}
    modifiers:Modifier_Runtime;defer modifier_runtime_free(&modifiers)
    characters:Character_Assets;defer character_assets_free(&characters)
    prepared:=test_modifier_profile(&modifiers,&characters,rig,{dynamics={config}})
    if !testing.expect(t,prepared!=nil) {return}
    local,world:=playing_pose(&state,.Local),playing_pose(&state,.World)
    for _ in 0..<24 {
        copy(local,state.rest[:])
        if !testing.expect(t,test_rigs_apply(&state,&modifiers,&characters,{},nil,nil,
            mm.TRANSFORM_IDENTITY,1.0/60)) {return}
    }
    binding:=&prepared.dynamics_states[0]
    bones:=[7]i32{1,2,3,4,5,8,9}
    if !testing.expect_value(t,len(binding.nodes),len(bones)) {return}
    for &node,i in binding.nodes {testing.expect_value(t,node.bone,bones[i])}
    testing.expect(t,slice.equal(binding.followers[:],[]i32{6,7}))
    testing.expect_value(t,binding.nodes[0].grade,config.settings.root)
    testing.expect_value(t,binding.nodes[1].grade,
        lib.dynamics_grade_at(config.settings.root,config.settings.tip,.5))
    testing.expect_value(t,binding.nodes[4].grade,config.settings.tip)
    testing.expect_value(t,binding.nodes[5].grade,config.settings.root)
    for leaf in ([3]int{4,5,9}) {
        testing.expect(t,mm.quat_angle(local[leaf].rotation,state.rest[leaf].rotation)>.01)
    }
    for bone in ([3]int{6,7,10}) {testing.expect_value(t,local[bone],state.rest[bone])}
    recomposed:[11]mm.Transform
    testing.expect(t,lib.pose_world(state.parents[:],local,recomposed[:]))
    for pose,i in recomposed {
        testing.expect(t,linalg.length(pose.position-world[i].position)<1e-5)
        testing.expect(t,mm.quat_angle(pose.rotation,world[i].rotation)<1e-4)
        testing.expect_value(t,local[i].position,state.rest[i].position)
    }
}

@(test)
bone_dynamics_uses_one_animated_capsule_and_plane_for_two_entries :: proc(t:^testing.T) {
    rig:=core.entity_make(1,1)
    state:=rig_test_state(rig,5,1)
    defer playing_free(&state)
    copy(state.parents[:],[]i32{-1,0,0,2,0,4})
    state.rest[1].position={.05,.25,0}
    state.rest[2].position={}
    state.rest[4].position={0,0,.45}
    actor:=mm.Transform{{3,2,1},mm.quat_axis_angle({0,1,0},.35),{1,1,1}}
    configs:=[2]Bone_Dynamics{
        dynamics_test_config("left",{bone_ref("joint2")}),
        dynamics_test_config("right",{bone_ref("joint4")}),
    }
    for &config in configs {
        config.settings.gravity={}
        config.settings.root.radius=.02
        config.settings.tip.radius=.02
        config.settings.dummy_bone_length=0
    }
    capsule,plane:=BONE_DYNAMICS_COLLIDER_DEFAULT,BONE_DYNAMICS_COLLIDER_DEFAULT
    base.text_set(capsule.name[:],"head")
    base.text_set(plane.name[:],"face")
    capsule.bone,plane.bone=bone_ref("joint1"),bone_ref("joint1")
    capsule.kind,capsule.offset,capsule.radius,capsule.half_length=.Capsule,{-.05,.75,0},.3,.6
    capsule.rotation=mm.quat_axis_angle({1,0,0},mm.PI*.5)
    plane.kind,plane.offset=.Plane,{.07,0,0}
    plane.rotation=mm.quat_axis_angle({0,0,1},-mm.PI*.5)
    colliders:=[2]Bone_Dynamics_Collider{capsule,plane}
    modifiers:Modifier_Runtime;defer modifier_runtime_free(&modifiers)
    characters:Character_Assets;defer character_assets_free(&characters)
    prepared:=test_modifier_profile(&modifiers,&characters,rig,
        {dynamics=configs[:],dynamics_colliders=colliders[:]})
    if !testing.expect(t,prepared!=nil) {return}
    local,world:=playing_pose(&state,.Local),playing_pose(&state,.World)
    for shift in ([2]f32{0,.10}) {
        copy(local,state.rest[:])
        local[1].position.x+=shift
        if !testing.expect(t,test_rigs_apply(&state,&modifiers,&characters,{},nil,nil,actor,.01)) {
            return
        }
        for bone in ([2]int{3,5}) {
            point:=mm.transform_inverse_point(actor,world[bone].position)
            axis:=mm.Vec3{shift,1,clamp(point.z,-.6,.6)}
            testing.expectf(t,point.x>=.1399+shift && linalg.length(point-axis)>=.3199,
                "bone %d at %v clears the plane and capsule after shift %v",bone,point,shift)
            testing.expect(t,abs(linalg.length(world[bone].position-world[state.parents[bone]].position)-1)<1e-5)
        }
    }
    testing.expect(t,prepared.dynamics_colliders.valid && len(prepared.dynamics_colliders.bones)==2)
}

@(private) @(test_world)
Dynamics_World :: struct {
    using world:Test_World,
    winds:core.Table(volume.Wind),
    volumes:core.Table(volume.Volume),
    worlds:core.Table(core.World_Transform),
}

@(test)
bone_dynamics_samples_volume_wind_and_point_fluid_current_and_buoyancy :: proc(t:^testing.T) {
    w:Dynamics_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    wind:=core.create(&w.entities)
    core.add(&w.winds,wind,volume.WIND_DEFAULT)
    core.add(&w.volumes,wind,volume.box({2,2,2}))
    core.add(&w.worlds,wind,{transform=mm.TRANSFORM_IDENTITY})
    test_world_settle(&w)
    environment:=Dynamics_Environment{winds=core.read(&w.winds),time=1.2,
        zones={volumes=core.read(&w.volumes),worlds=core.read(&w.worlds)}}
    testing.expect_value(t,dynamics_medium_at(environment,{4,0,0}).wind,mm.Vec3{})
    testing.expect(t,dynamics_medium_at(environment,{0,0,0}).wind.z< -3)
    sample :: proc(user:rawptr,point:mm.Vec3) -> (core.World_Fluid,bool) {
        return {current={0,0,2},density=1200},point.x>=0
    }
    for wet in ([2]bool{false,true}) {
        rig:=core.entity_make(1,1)
        state:=rig_test_state(rig,2,1)
        defer playing_free(&state)
        state.rest[2].position={1,0,0}
        config:=dynamics_test_config("ribbon",{bone_ref("joint1")})
        modifiers:Modifier_Runtime;defer modifier_runtime_free(&modifiers)
        characters:Character_Assets;defer character_assets_free(&characters)
        prepared:=test_modifier_profile(&modifiers,&characters,rig,{dynamics={config}})
        if !testing.expect(t,prepared!=nil) {return}
        inputs:=Constraint_Inputs{dynamics=environment}
        if wet {inputs.dynamics.query.fluid=sample}
        for _ in 0..<16 {
            copy(playing_pose(&state,.Local),state.rest[:])
            testing.expect(t,test_rigs_apply(&state,&modifiers,&characters,inputs,nil,nil,
                mm.TRANSFORM_IDENTITY,1.0/60))
        }
        point:=prepared.dynamics_states[0].nodes[0].point.position
        if wet {testing.expect(t,point.y>.01 && point.z>.1)}
        else {testing.expect(t,point.y< -.01 && point.z< -.01)}
    }
}

@(test)
bone_dynamics_damps_dashes_and_turns_and_resets_after_teleport :: proc(t:^testing.T) {
    angles:[2]f32
    for damped,i in ([2]bool{false,true}) {
        rig:=core.entity_make(1,1)
        state:=rig_test_state(rig,2,1)
        defer playing_free(&state)
        config:=dynamics_test_config("tail",{bone_ref("joint1")})
        config.settings.gravity={}
        config.settings.world_damping_location=1 if damped else 0
        config.settings.world_damping_rotation=1 if damped else 0
        config.settings.teleport_distance=2
        modifiers:Modifier_Runtime;defer modifier_runtime_free(&modifiers)
        characters:Character_Assets;defer character_assets_free(&characters)
        prepared:=test_modifier_profile(&modifiers,&characters,rig,{dynamics={config}})
        if !testing.expect(t,prepared!=nil) {return}
        local,world:=playing_pose(&state,.Local),playing_pose(&state,.World)
        for frame in 0..<3 {
            copy(local,state.rest[:])
            if frame>0 {
                local[0].position={1,0,0} if frame==1 else mm.Vec3{10,0,0}
                local[0].rotation=mm.quat_axis_angle({0,0,1},.5)
            }
            testing.expect(t,test_rigs_apply(&state,&modifiers,&characters,{},nil,nil,
                mm.TRANSFORM_IDENTITY,1.0/60))
            if frame==1 {angles[i]=mm.quat_angle(local[1].rotation,mm.QUAT_IDENTITY)}
        }
        testing.expect(t,mm.quat_angle(local[1].rotation,mm.QUAT_IDENTITY)<1e-4)
        testing.expect_value(t,prepared.dynamics_states[0].nodes[0].point.position,world[2].position)
        testing.expect_value(t,prepared.dynamics_states[0].nodes[0].point.velocity,mm.Vec3{})
    }
    testing.expect(t,angles[0]>.15 && angles[1]<1e-4)
}
