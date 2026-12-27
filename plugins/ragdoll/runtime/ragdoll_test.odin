package ragdoll

import "core:mem"
import "core:slice"
import "core:math"
import "core:math/linalg"
import "core:strings"
import "core:testing"
import "mirai:core"
import phys "plugins:physics/runtime"
import mm "mirai:std/math"
import lib "mirai:std/anim"
import "mirai:std/base"
import "mirai:std/serial"
import anim "plugins:animation/runtime"

@(test)
physical_animation_rejects_a_stale_parent_binding_and_invalid_parent_offsets :: proc(t:^testing.T) {
    f:=new(Ragdoll_Fixture)
    defer free(f)
    if !ragdoll_fixture_init(t,f) {return}
    defer ragdoll_fixture_free(f)
    core.edit(&f.configs,f.rig).mode=.Driven
    ragdoll_fixture_step(f)
    child,_:=core.get(&f.states,f.lower)
    testing.expect(t,child.active && child.error==.None)
    core.edit(&f.bones,f.upper).bone=anim.bone_ref("missing")
    ragdoll_fixture_step(f)
    child,_=core.get(&f.states,f.lower)
    driven,_:=core.get(&f.joints,f.joint)
    testing.expect(t,!child.active && child.error==.Missing_Bone && .Disabled in driven.angular[2].drive)
    core.edit(&f.bones,f.upper).bone=anim.bone_ref("upper")
    ragdoll_fixture_step(f)
    child,_=core.get(&f.states,f.lower)
    testing.expect(t,child.active && child.error==.None)
    core.edit(&f.bones,f.upper).offset.rotation=0
    ragdoll_fixture_step(f)
    child,_=core.get(&f.states,f.lower)
    driven,_=core.get(&f.joints,f.joint)
    testing.expect(t,!child.active && child.error==.Invalid_Settings && .Disabled in driven.angular[2].drive)
}

@(private)
@(test_world)
Ragdoll_World :: struct {
    using world:Test_World,
    using physics:phys.Test_Physics,
    configs:core.Table(Ragdoll),
    bones:core.Table(Ragdoll_Bone),
    states:core.Table(Ragdoll_State),
    reads:core.Table(anim.Pose_Read),
    playback:anim.Playback,
    ragdoll:Ragdoll_Runtime,
    index:Ragdoll_Index,
}

// A rig of two bodies, one under the other, in a world without gravity.
@(private)
Ragdoll_Fixture :: struct {
    using w:Ragdoll_World,
    using host:phys.Test_Physics_Host,
    poses:anim.Rig_Poses,
    rig,upper,lower,joint:core.Entity,
}

@(private)
ragdoll_fixture_settle :: proc(f:^Ragdoll_Fixture) {test_world_settle(&f.w)}

@(private)
ragdoll_fixture_init :: proc(t:^testing.T,f:^Ragdoll_Fixture) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.whole=true
    f.rig,f.upper,f.lower=core.create(&f.entities),core.create(&f.entities),core.create(&f.entities)
    core.add(&f.transforms,f.rig,core.from_math(mm.TRANSFORM_IDENTITY))
    for entity,i in ([2]core.Entity{f.upper,f.lower}) {
        core.add(&f.transforms,entity,{{0,2-f32(i),0},1,{1,1,1}})
        core.add(&f.rigids,entity,phys.RIGID_BODY_DYNAMIC)
        collider:=phys.collider_box({.1,.4,.1});collider.group=f.rig
        core.add(&f.colliders,entity,collider)
        binding:=RAGDOLL_BONE_DEFAULT;binding.rig=f.rig;binding.bone=anim.bone_ref("upper" if i==0 else "lower")
        core.add(&f.bones,entity,binding)
    }
    // The joint of lower, on it half a meter over it, meets upper half a meter under it.
    joint:=phys.joint_fixed(f.upper);joint.b_frame,joint.b_anchor,joint.b_rotation=true,{0,-.5,0},1
    joint.a_anchor,joint.a_rotation={0,.5,0},1
    joint.angular[0]={motion=.Limited,lower=-1,upper=1}
    joint.angular[1],joint.angular[2]={motion=.Limited,lower=-1,upper=1},{motion=.Limited,lower=-1,upper=1}
    f.joint=f.lower
    core.add(&f.joints,f.joint,joint)
    config:=RAGDOLL_DEFAULT;config.mode=.Animated;config.max_torque=1000
    core.add(&f.configs,f.rig,config)
    f.settings={bodies=32,shapes=32,contacts=128,joints=8,characters=1}
    f.playback.frame=1
    state:=anim.Playing{entity=f.rig,bound=1,seen=1,pose_ready=true}
    state.parents=slice.clone([]i32{-1,0,1})
    state.targets=slice.clone([]u64{base.name_hash("actor"),base.name_hash("upper"),base.name_hash("lower")})
    state.aliases=slice.clone([]u64{base.name_hash("actor"),base.name_hash("upper"),base.name_hash("lower")})
    state.rest=slice.clone([]mm.Transform{mm.TRANSFORM_IDENTITY,mm.Transform{{0,2,0},1,{1,1,1}},mm.Transform{{0,-1,0},1,{1,1,1}}})
    if !anim.playing_pose_resize(&state,len(state.rest)) {anim.playing_free(&state);return false}
    copy(anim.playing_pose(&state,.Local),state.rest[:])
    copy(anim.playing_pose(&state,.Sampled),state.rest[:])
    state.finished=f.playback.frame
    append(&f.playback.states,state)
    resize(&f.playback.rows,core.entity_index(f.rig)+1);f.playback.rows[core.entity_index(f.rig)]=1
    ragdoll_fixture_settle(f)
    return true
}

@(private)
ragdoll_fixture_free :: proc(f:^Ragdoll_Fixture) {
    phys.test_host_destroy(&f.host)
    anim.rig_poses_free(&f.poses)
    test_world_destroy(&f.w)
}

@(private)
ragdoll_fixture_prepare :: proc(f:^Ragdoll_Fixture,time:=core.Time{dt=1.0/60,playing=true}) {
    settings:=RAGDOLL_SETTINGS_DEFAULT
    ragdoll_prepare(
        core.read(&f.configs),core.read(&f.bones),&f.states,core.read(&f.rigids),
        core.read(&f.joints),core.read(&f.transforms),core.read(&f.parents),core.ref(&f.playback),
        &f.ragdoll,&f.index,core.ref(&settings),&f.requests,&f.joint_requests,
        time,&f.reads,&f.problems,
    )
    ragdoll_fixture_settle(f)
}

@(private)
ragdoll_fixture_pose :: proc(f:^Ragdoll_Fixture,time:=core.Time{dt=1.0/60,playing=true}) {
    ragdoll_pose(
        core.read(&f.configs),core.read(&f.bones),core.read(&f.states),core.read(&f.transforms),
        core.read(&f.parents),&f.playback,&f.poses,&f.ragdoll,&f.index,time,&f.problems,
    )
}

// A tick of a rig whose animation runs as animation_constraints leaves it: its bodies take the
// pose it sampled, then set their bones in the pose it finished.
@(private)
ragdoll_fixture_step :: proc(f:^Ragdoll_Fixture,resimulating:=false) {
    core.revisions_moved(f.storage_revisions[:])
    time:=core.Time{dt=1.0/60,playing=true,resimulating=resimulating}
    ragdoll_fixture_prepare(f,time)
    phys.test_step(&f.physics,&f.host,time.dt,resimulating)
    ragdoll_fixture_settle(f)
    if anim.rig_poses_layout(&f.poses,&f.playback) && len(f.poses.rigs)==1 {
        state:=&f.playback.states[0]
        // The pose a tick finishes starts from its sample, not from what the bodies set in the last one.
        copy(anim.playing_pose(state,.Local),anim.playing_pose(state,.Sampled))
        f.poses.rigs[0].parent,f.poses.rigs[0].posed,f.poses.rigs[0].tick=mm.TRANSFORM_IDENTITY,true,f.playback.frame
        lib.pose_world(state.parents[:],anim.playing_pose(state,.Local),anim.playing_pose(state,.World))
    }
    ragdoll_fixture_pose(f,time)
}

@(test)
ragdolls_follow_current_animation_preserve_handoff_velocity_and_drive_real_joints :: proc(t:^testing.T) {
    f:=new(Ragdoll_Fixture)
    defer free(f)
    if !ragdoll_fixture_init(t,f) {return}
    defer ragdoll_fixture_free(f)
    ragdoll_fixture_step(f)
    testing.expect(t,core.has(&f.reads,f.rig),"its rig is posed in full in every tick, at any distance, from the tick it is a ragdoll")
    anim.playing_pose(&f.playback.states[0],.Sampled)[1].position.x=.1
    ragdoll_fixture_step(f)
    upper,_:=core.get(&f.transforms,f.upper)
    testing.expect(t,abs(upper.position.x-.1)<.001)
    velocity,_:=core.get(&f.bodies,f.upper)
    testing.expect(t,velocity.linear.x>5)
    core.edit(&f.configs,f.rig).mode=.Simulated
    ragdoll_fixture_step(f)
    upper,_=core.get(&f.transforms,f.upper)
    testing.expect(t,upper.position.x>.15)
    world,_,_,posed:=anim.world_slice(core.ref(&f.poses),f.rig)
    for body,i in ([2]core.Entity{f.upper,f.lower}) {
        at,_:=core.world_of(&f.transforms,core.read(&f.parents),body)
        testing.expectf(t,posed && linalg.length(world[1+i].position-at.position)<1e-4,"bone %d is where its simulated body is",1+i)
    }
    core.edit(&f.configs,f.rig).mode=.Driven
    anim.playing_pose(&f.playback.states[0],.Sampled)[2].rotation=mm.quat_axis_angle({0,0,1},.4)
    for tick in 0..<120 {ragdoll_fixture_step(f)}
    child,_:=core.get(&f.transforms,f.lower)
    upper,_=core.get(&f.transforms,f.upper)
    relative:=mm.quat_inverse(upper.rotation)*child.rotation
    testing.expect(t,mm.quat_angle(relative,anim.playing_pose(&f.playback.states[0],.Sampled)[2].rotation)<.08)
    driven,_:=core.get(&f.joints,f.joint)
    testing.expect(t,.Position in driven.angular[2].drive && driven.angular[2].motion==.Limited)
    core.edit(&f.configs,f.rig).hertz=0
    ragdoll_fixture_step(f)
    driven,_=core.get(&f.joints,f.joint)
    testing.expect(t,.Disabled in driven.angular[2].drive)
    core.edit(&f.configs,f.rig).hertz=5
    ragdoll_fixture_step(f)
    driven,_=core.get(&f.joints,f.joint)
    testing.expect(t,.Disabled not_in driven.angular[2].drive)
    core.edit(&f.configs,f.rig).mode=.Simulated
    ragdoll_fixture_step(f)
    driven,_=core.get(&f.joints,f.joint)
    testing.expect(t,.Disabled in driven.angular[2].drive)
    testing.expect_value(t,f.problems.count,0)
}

// The joint a Driven body moves is the one on it now, read each tick, never kept.
@(test)
a_driven_body_drives_the_joint_it_holds_now :: proc(t:^testing.T) {
    f:=new(Ragdoll_Fixture)
    defer free(f)
    if !ragdoll_fixture_init(t,f) {return}
    defer ragdoll_fixture_free(f)
    core.edit(&f.configs,f.rig).mode=.Driven
    ragdoll_fixture_step(f)
    first,_:=core.get(&f.joints,f.joint)
    testing.expect(t,.Position in first.angular[2].drive)
    // Without its Joint the body drives nothing; given one again, it drives that one.
    moved:=first
    moved.angular[2].drive={}
    core.remove(&f.joints,f.lower)
    ragdoll_fixture_settle(f)
    ragdoll_fixture_step(f)
    testing.expect(t,!core.has(&f.joints,f.lower))
    core.add(&f.joints,f.lower,moved)
    ragdoll_fixture_settle(f)
    ragdoll_fixture_step(f)
    now,_:=core.get(&f.joints,f.lower)
    testing.expect(t,.Position in now.angular[2].drive,"the joint the body holds now is driven")
}

@(test)
invalid_bindings_and_removed_configuration_release_kinematic_bodies :: proc(t:^testing.T) {
    f:=new(Ragdoll_Fixture)
    defer free(f)
    if !ragdoll_fixture_init(t,f) {return}
    defer ragdoll_fixture_free(f)
    ragdoll_fixture_step(f)
    core.edit(&f.bones,f.lower).bone=anim.bone_ref("missing")
    ragdoll_fixture_step(f)
    state,_:=core.get(&f.states,f.lower)
    testing.expect(t,state.error==.Missing_Bone && !state.active)
    missing:=core.problem_find(&f.problems,f.lower,"ragdoll.bone")
    testing.expect(t,missing!=nil && strings.contains(core.problem_text(missing),"bone 'missing' of this Ragdoll_Bone"),"the body names the bone it could not find")
    testing.expect(t,core.has(&f.reads,f.rig))
    core.remove(&f.configs,f.rig);ragdoll_fixture_settle(f)
    ragdoll_fixture_step(f)
    ragdoll_fixture_settle(f)
    testing.expect_value(t,core.count(&f.states),0)
    testing.expect(t,!core.has(&f.reads,f.rig),"a rig that is no ragdoll any more is posed as its distance asks again")
    testing.expect(t,!ragdoll_valid(Ragdoll{weight=2}))
    bone:=RAGDOLL_BONE_DEFAULT;bone.rig=f.rig;bone.bone=anim.bone_ref("upper");bone.offset.rotation=0
    testing.expect(t,!ragdoll_bone_valid(bone))
}

@(test)
physical_animation_uses_current_auto_frames_and_reuses_world_buffers :: proc(t:^testing.T) {
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator);defer mem.tracking_allocator_destroy(&track)
    previous_context:=context;context.allocator=mem.tracking_allocator(&track)
    defer context=previous_context
    f:=new(Ragdoll_Fixture)
    defer free(f)
    if !ragdoll_fixture_init(t,f) {return}
    defer ragdoll_fixture_free(f)
    // After the world is made: making it reads its sources into the temporary allocator.
    context.temp_allocator=context.allocator
    core.edit(&f.configs,f.rig).mode=.Driven
    core.edit(&f.joints,f.joint).b_frame=false
    turn:=mm.quat_axis_angle({0,1,0},.4)
    core.edit(&f.transforms,f.lower).rotation=turn
    anim.playing_pose(&f.playback.states[0],.Sampled)[2].rotation=turn
    ragdoll_fixture_step(f)
    joint,_:=core.get(&f.joints,f.joint)
    testing.expect(t,.Position in joint.angular[0].drive && abs(joint.angular[1].position)<.001)
    for tick in 0..<10 {ragdoll_fixture_step(f)}
    joint,_=core.get(&f.joints,f.joint)
    testing.expect(t,abs(joint.angular[0].position)<.001 && abs(joint.angular[1].position)<.001 && abs(joint.angular[2].position)<.001)
    allocations:=track.total_allocation_count
    for tick in 0..<60 {ragdoll_fixture_step(f)}
    testing.expect_value(t,track.total_allocation_count,allocations)
    testing.expect_value(t,f.problems.count,0)
}

// The bodies of a rig that has not posed yet (its mesh still arrives, or it became a rig in this
// tick) wait for its first pose; those of an entity that is no rig are a problem.
@(test)
bodies_wait_for_the_first_pose_of_their_rig :: proc(t:^testing.T) {
    f:=new(Ragdoll_Fixture)
    defer free(f)
    if !ragdoll_fixture_init(t,f) {return}
    defer ragdoll_fixture_free(f)
    f.playback.states[0].pose_ready=false
    f.playback.frame=2 // the pose it has is of no tick: none is sampled
    append(&f.playback.rigs,anim.Rig{entity=f.rig})
    ragdoll_fixture_step(f)
    testing.expect(t,core.problem_find(&f.problems,f.upper,"ragdoll.rig")==nil && core.count(&f.states)==0,"the bodies wait for the rig")
    clear(&f.playback.rigs)
    ragdoll_fixture_step(f)
    testing.expect(t,core.problem_find(&f.problems,f.upper,"ragdoll.rig")!=nil,"the bodies of an entity that is no rig are a problem")
}

@(test)
ragdoll_driven_keeps_hinges_locked_uses_feedforward_and_torque_scale :: proc(t:^testing.T) {
    // 1. Driven 1D hinge never unlocks its locked angular axes and honors per-bone torque_scale.
    {
        f:=new(Ragdoll_Fixture)
        defer free(f)
        if !ragdoll_fixture_init(t,f) {return}
        defer ragdoll_fixture_free(f)
        j:=core.edit(&f.joints,f.joint)
        j.angular[0]={motion=.Locked}
        j.angular[1]={motion=.Limited,lower=-1.2,upper=1.2}
        j.angular[2]={motion=.Locked}
        core.edit(&f.bones,f.lower).torque_scale=0.25
        core.edit(&f.configs,f.rig).mode=.Driven
        // Target rotates about Y (hinge) AND X/Z (locked off-axes).
        anim.playing_pose(&f.playback.states[0],.Sampled)[2].rotation=mm.quat_axis_angle({0,1,0},0.6)*mm.quat_axis_angle({1,0,0},0.8)*mm.quat_axis_angle({0,0,1},-0.7)
        for _ in 0..<40 {ragdoll_fixture_step(f)}
        joint_after,_:=core.get(&f.joints,f.joint)
        testing.expect_value(t,joint_after.angular[0].motion,phys.Joint_Motion.Locked)
        testing.expect_value(t,joint_after.angular[2].motion,phys.Joint_Motion.Locked)
        testing.expect_value(t,joint_after.angular[1].motion,phys.Joint_Motion.Limited)
        testing.expectf(t,abs(joint_after.angular[1].max_force-250)<1e-3,"torque_scale=0.25 should yield 250 N m, got %v",joint_after.angular[1].max_force)
        // Lower body stayed aligned with upper along locked X/Z while turning along Y.
        u_tf,_:=core.get(&f.transforms,f.upper)
        l_tf,_:=core.get(&f.transforms,f.lower)
        rel:=conj(u_tf.rotation)*l_tf.rotation
        off_tilt:=linalg.length(mm.quat_rotate(rel,{0,1,0})-[3]f32{0,1,0})
        testing.expectf(t,off_tilt<0.04,"locked hinge axes tilted by %v",off_tilt)
    }
    // 2. Angular velocity feedforward records previous frame pose and tracks a rotating target closely.
    {
        f:=new(Ragdoll_Fixture)
        defer free(f)
        if !ragdoll_fixture_init(t,f) {return}
        defer ragdoll_fixture_free(f)
        core.edit(&f.configs,f.rig).mode=.Driven
        core.edit(&f.configs,f.rig).hertz=8
        dt:=f32(1.0/60)
        for step in 1..=30 {
            target:=mm.quat_axis_angle({0,0,1},1.5*f32(step)*dt)
            anim.playing_pose(&f.playback.states[0],.Sampled)[2].rotation=target
            ragdoll_fixture_step(f)
        }
        st,_:=core.get(&f.states,f.lower)
        testing.expect(t,st.has_prev)
        u_tf,_:=core.get(&f.transforms,f.upper)
        l_tf,_:=core.get(&f.transforms,f.lower)
        target:=mm.quat_axis_angle({0,0,1},1.5*30*dt)
        rel:=conj(u_tf.rotation)*l_tf.rotation
        dot_err:=abs(linalg.dot(rel,target))
        testing.expectf(t,dot_err>0.995,"feedforward driven joint lagged behind moving target: dot=%v",dot_err)
    }
}

@(test)
ragdoll_simulated_applies_passive_friction_torque :: proc(t:^testing.T) {
    run_swing :: proc(t:^testing.T,friction:f32) -> f32 {
        f:=new(Ragdoll_Fixture)
        defer free(f)
        if !ragdoll_fixture_init(t,f) {return 0}
        defer ragdoll_fixture_free(f)
        core.edit(&f.rigids,f.upper).type=.Kinematic
        core.edit(&f.bones,f.lower).friction_torque=friction
        core.edit(&f.configs,f.rig).mode=.Simulated
        ragdoll_fixture_step(f)
        phys.apply_impulse(&f.requests,f.lower,{8,0,0})
        for _ in 0..<20 {ragdoll_fixture_step(f)}
        m,_:=core.get(&f.bodies,f.lower)
        return linalg.length(m.angular)
    }
    free_speed:=run_swing(t,0)
    damped_speed:=run_swing(t,12)
    testing.expectf(t,free_speed>0.2 && damped_speed<free_speed*0.1,"passive friction (%v rad/s) should damp free swing (%v rad/s)",damped_speed,free_speed)
}

// A body held on the clip (Ragdoll_Bone.kinematic) stays where the clip puts it while the rest of
// its rig simulates or is driven, at either end of a joint: the body joined to it hangs from it or
// is driven against it, and the bone of the held body keeps the clip.
@(test)
a_held_body_follows_the_clip_while_the_rest_of_its_rig_simulates_or_is_driven :: proc(t:^testing.T) {
    cases:=[]struct{name:string,mode:Ragdoll_Mode,lower_held:bool}{
        {"a simulated limb under a held body",.Simulated,false},
        {"a driven limb under a held body",.Driven,false},
        {"a simulated body over a held limb",.Simulated,true},
        {"a driven body over a held limb",.Driven,true},
    }
    for c in cases {
        f:=new(Ragdoll_Fixture)
        defer free(f)
        if !ragdoll_fixture_init(t,f) {return}
        defer ragdoll_fixture_free(f)
        held,free:=f.upper,f.lower
        if c.lower_held {held,free=f.lower,f.upper}
        config:=core.edit(&f.configs,f.rig);config.mode,config.hertz=c.mode,8
        core.edit(&f.bones,held).kinematic=true
        ragdoll_fixture_step(f)
        // The clip carries and turns the upper bone, the lower one with it, and the free body is pushed.
        sampled:=anim.playing_pose(&f.playback.states[0],.Sampled)
        for tick in 1..=40 {
            sampled[1].position.x=.01*f32(tick)
            sampled[1].rotation=mm.quat_axis_angle({0,0,1},.02*f32(tick))
            if tick==20 && c.mode==.Simulated {phys.apply_impulse(&f.requests,free,{0,0,6})}
            ragdoll_fixture_step(f)
        }
        clip:=[3]mm.Transform{}
        lib.pose_world(f.playback.states[0].parents[:],sampled,clip[:])
        at_held,_:=core.world_of(&f.transforms,core.read(&f.parents),held)
        at_free,_:=core.world_of(&f.transforms,core.read(&f.parents),free)
        of_held,of_free:=clip[2 if c.lower_held else 1],clip[1 if c.lower_held else 2]
        testing.expectf(t,linalg.length(at_held.position-of_held.position)<.001 && mm.quat_angle(at_held.rotation,of_held.rotation)<.001,"%s: the held body is at %v %v, the clip at %v %v",c.name,at_held.position,at_held.rotation,of_held.position,of_held.rotation)
        held_state,_:=core.get(&f.states,held)
        free_state,_:=core.get(&f.states,free)
        testing.expectf(t,held_state.active && held_state.mode==.Animated && free_state.active && free_state.mode==c.mode,"%s: the held body is %v and the free one %v",c.name,held_state.mode,free_state.mode)
        // The joint keeps the free body on the held one, wherever it went.
        upper,_:=core.world_of(&f.transforms,core.read(&f.parents),f.upper)
        lower,_:=core.world_of(&f.transforms,core.read(&f.parents),f.lower)
        apart:=linalg.length(upper.position+mm.quat_rotate(upper.rotation,{0,-.5,0})-lower.position-mm.quat_rotate(lower.rotation,{0,.5,0}))
        testing.expectf(t,apart<.03,"%s: the joint is %v m apart",c.name,apart)
        off:=linalg.length(at_free.position-of_free.position)
        joint,_:=core.get(&f.joints,f.joint)
        switch {
        case c.mode==.Simulated:
            testing.expectf(t,off>.05,"%s: the pushed body is %v m from the clip, as if it were held too",c.name,off)
        case c.lower_held:
            testing.expectf(t,.Position not_in joint.angular[2].drive || .Disabled in joint.angular[2].drive,"%s: the joint of a held body is driven",c.name)
        case:
            testing.expectf(t,.Position in joint.angular[2].drive && .Disabled not_in joint.angular[2].drive && mm.quat_angle(at_free.rotation,of_free.rotation)<.08,"%s: the driven limb is %v rad from the clip its held parent carries",c.name,mm.quat_angle(at_free.rotation,of_free.rotation))
        }
        world,_,_,posed:=anim.world_slice(core.ref(&f.poses),f.rig)
        if !testing.expectf(t,posed,"%s: the rig has no pose",c.name) {continue}
        held_bone,free_bone:=2 if c.lower_held else 1,1 if c.lower_held else 2
        if !c.lower_held {
            testing.expectf(t,world[held_bone]==clip[held_bone],"%s: the bone of the held body left the clip: %v, not %v",c.name,world[held_bone],clip[held_bone])
        }
        testing.expectf(t,linalg.length(world[free_bone].position-at_free.position)<1e-4,"%s: the bone of the free body is not where its body is",c.name)
        testing.expect_value(t,f.problems.count,0)
    }
}

// The bone of a body goes from where the clip leaves it towards its body by Ragdoll.weight times
// Ragdoll_Bone.weight, and at 0 its body does not set it.
@(test)
a_body_sets_its_bone_by_the_weight_of_its_rig_times_its_own :: proc(t:^testing.T) {
    cases:=[]struct{rig,bone:f32}{{1,1},{1,.5},{.5,.5},{.25,1},{1,0},{0,1}}
    for c in cases {
        f:=new(Ragdoll_Fixture)
        defer free(f)
        if !ragdoll_fixture_init(t,f) {return}
        defer ragdoll_fixture_free(f)
        config:=core.edit(&f.configs,f.rig);config.mode,config.weight=.Simulated,c.rig
        core.edit(&f.bones,f.upper).weight=c.bone
        ragdoll_fixture_step(f)
        phys.apply_impulse(&f.requests,f.upper,{30,0,0})
        for _ in 0..<10 {ragdoll_fixture_step(f)}
        body,_:=core.world_of(&f.transforms,core.read(&f.parents),f.upper)
        limb,_:=core.world_of(&f.transforms,core.read(&f.parents),f.lower)
        world,_,_,posed:=anim.world_slice(core.ref(&f.poses),f.rig)
        clip:=[3]f32{0,2,0}
        want:=clip+(body.position-clip)*(c.rig*c.bone)
        if !testing.expectf(t,posed && linalg.length(body.position-clip)>.05,"%v x %v: the pushed body is at %v",c.rig,c.bone,body.position) {continue}
        testing.expectf(t,linalg.length(world[1].position-want)<1e-4,"%v x %v: its bone is at %v, not %v between the clip and its body at %v",c.rig,c.bone,world[1].position,want,body.position)
        if c.rig==1 {
            testing.expectf(t,linalg.length(world[2].position-limb.position)<1e-4,"%v x %v: the bone under it, of weight 1, is not where its body is",c.rig,c.bone)
        }
        testing.expect_value(t,f.problems.count,0)
    }
}

// A body is held and let go while its rig runs: held, it takes the clip and its motor stops; let
// go, it is dynamic again and its motor drives it from that tick.
@(test)
a_body_is_held_and_let_go_while_its_rig_runs :: proc(t:^testing.T) {
    cases:=[]struct{name:string,mode:Ragdoll_Mode,lower:bool}{{"the root of a simulated rig",.Simulated,false},{"a limb of a driven rig",.Driven,true}}
    for c in cases {
        f:=new(Ragdoll_Fixture)
        defer free(f)
        if !ragdoll_fixture_init(t,f) {return}
        defer ragdoll_fixture_free(f)
        body:=f.lower if c.lower else f.upper
        core.edit(&f.configs,f.rig).mode=c.mode
        for _ in 0..<3 {ragdoll_fixture_step(f)}
        joint,_:=core.get(&f.joints,f.joint)
        testing.expectf(t,c.mode!=.Driven || .Position in joint.angular[2].drive && .Disabled not_in joint.angular[2].drive,"%s: its joint is not driven before it is held",c.name)
        sampled:=anim.playing_pose(&f.playback.states[0],.Sampled)
        sampled[1].position.x=.1
        sampled[2].rotation=mm.quat_axis_angle({0,0,1},.4)
        clip:=[3]mm.Transform{}
        lib.pose_world(f.playback.states[0].parents[:],sampled,clip[:])
        of_body:=clip[2 if c.lower else 1]
        core.edit(&f.bones,body).kinematic=true
        for _ in 0..<2 {ragdoll_fixture_step(f)}
        at,_:=core.world_of(&f.transforms,core.read(&f.parents),body)
        state,_:=core.get(&f.states,body)
        joint,_=core.get(&f.joints,f.joint)
        testing.expectf(t,state.active && state.mode==.Animated && linalg.length(at.position-of_body.position)<.001 && mm.quat_angle(at.rotation,of_body.rotation)<.001,"%s: held, it is %v at %v %v, the clip at %v %v",c.name,state.mode,at.position,at.rotation,of_body.position,of_body.rotation)
        testing.expectf(t,!c.lower || .Disabled in joint.angular[2].drive,"%s: the joint of the held body is still driven",c.name)
        core.edit(&f.bones,body).kinematic=false
        // The clip goes on without a body that is simulated; a driven one is driven after it.
        sampled[1].position.x=1
        for _ in 0..<5 {ragdoll_fixture_step(f)}
        at,_=core.world_of(&f.transforms,core.read(&f.parents),body)
        state,_=core.get(&f.states,body)
        joint,_=core.get(&f.joints,f.joint)
        testing.expectf(t,state.active && state.mode==c.mode,"%s: let go, it is %v",c.name,state.mode)
        if c.mode==.Driven {
            testing.expectf(t,.Position in joint.angular[2].drive && .Disabled not_in joint.angular[2].drive,"%s: let go, its joint is not driven",c.name)
        } else {
            testing.expectf(t,abs(at.position.x-1)>.5,"%s: let go, it still follows the clip to %v",c.name,at.position)
            world,_,_,posed:=anim.world_slice(core.ref(&f.poses),f.rig)
            testing.expectf(t,posed && linalg.length(world[1].position-at.position)<1e-4,"%s: let go, its bone is not where its body is",c.name)
        }
        testing.expect_value(t,f.problems.count,0)
    }
}

// A weight of a bone that is no number from 0 to 1 is refused: its body is let go with a problem
// that says so, and its bone keeps a finite pose.
@(test)
a_bone_weight_out_of_range_is_refused_and_its_body_let_go :: proc(t:^testing.T) {
    cases:=[]struct{weight:f32,valid:bool}{{0,true},{.5,true},{1,true},{-.001,false},{1.001,false},{math.nan_f32(),false},{math.inf_f32(1),false},{math.inf_f32(-1),false},{max(f32),false}}
    for c in cases {
        f:=new(Ragdoll_Fixture)
        defer free(f)
        if !ragdoll_fixture_init(t,f) {return}
        defer ragdoll_fixture_free(f)
        bone:=RAGDOLL_BONE_DEFAULT;bone.rig=f.rig;bone.bone=anim.bone_ref("lower");bone.weight=c.weight
        testing.expectf(t,ragdoll_bone_valid(bone)==c.valid,"a weight of %v is valid: %v",c.weight,!c.valid)
        core.edit(&f.configs,f.rig).mode=.Simulated
        ragdoll_fixture_step(f)
        core.edit(&f.bones,f.lower).weight=c.weight
        ragdoll_fixture_step(f)
        state,_:=core.get(&f.states,f.lower)
        testing.expectf(t,state.active==c.valid && (state.error==.None)==c.valid && (state.error==.Invalid_Settings)==!c.valid,"a weight of %v leaves its body active %v with %v",c.weight,state.active,state.error)
        testing.expectf(t,(core.problem_find(&f.problems,f.lower,"ragdoll.settings")!=nil)==!c.valid,"a weight of %v: the problem of its body",c.weight)
        testing.expectf(t,core.problem_find(&f.problems,f.rig,"animation.world_pose_target")==nil,"a weight of %v reached the pose of its rig",c.weight)
        other,_:=core.get(&f.states,f.upper)
        testing.expectf(t,other.active && other.error==.None,"a weight of %v of one body stopped another",c.weight)
        world,_,_,posed:=anim.world_slice(core.ref(&f.poses),f.rig)
        testing.expect(t,posed)
        for bone_world in world {for value in bone_world.position {testing.expectf(t,abs(value)<100,"a weight of %v left a bone at %v",c.weight,bone_world.position)}}
    }
}

// A Ragdoll_Bone stored before it had a weight and a hold reads with weight 1 and not held: its
// fields pair by name and the ones a file lacks start as RAGDOLL_BONE_DEFAULT has them.
@(test)
a_bone_stored_before_its_weight_and_hold_reads_with_their_defaults :: proc(t:^testing.T) {
    Before :: struct {rig:core.Entity,bone:anim.Bone_Ref,offset:mm.Transform,torque_scale:f32,friction_torque:f32}
    s:serial.Schema;serial.schema_init(&s);defer serial.schema_destroy(&s)
    before,added_before:=serial.schema_add(&s,Before)
    now,added_now:=serial.schema_add(&s,Ragdoll_Bone)
    if !testing.expect(t,added_before && added_now) {return}
    m:serial.Migration
    if !testing.expect_value(t,serial.migration_init(&m,&s,before,&s,now),serial.Schema_Error.None) {return}
    defer serial.migration_destroy(&m)
    stored:=Before{rig=core.Entity(7),bone=anim.bone_ref("lower"),offset={{0,.5,0},1,{1,1,1}},torque_scale=.25,friction_torque=3}
    default:=RAGDOLL_BONE_DEFAULT
    read:Ragdoll_Bone
    serial.value_read(&m,&read,mem.ptr_to_bytes(&stored),1,&default)
    testing.expect_value(t,read,Ragdoll_Bone{rig=stored.rig,bone=stored.bone,offset=stored.offset,torque_scale=.25,friction_torque=3,weight=1,kinematic=false})
    testing.expect(t,ragdoll_bone_valid(read))
}

@(test)
a_driven_rig_repeats_its_bodies_and_pose_after_rollback :: proc(t:^testing.T) {
    f:=new(Ragdoll_Fixture)
    defer free(f)
    if !ragdoll_fixture_init(t,f) {return}
    defer ragdoll_fixture_free(f)
    core.edit(&f.configs,f.rig).mode=.Driven
    ragdoll_fixture_step(f)
    stage:=new(Ragdoll_World)
    defer free(stage)
    if !test_world_init(t,stage) {return}
    defer test_world_destroy(stage)
    history:core.Prediction_History
    ref:=test_world_ref(&f.w)
    if !testing.expect(t,core.prediction_init(&history,ref.info,1)) {return}
    defer core.prediction_destroy(&history)
    if !testing.expect(t,core.prediction_save(&history,0,ref)) {return}
    Tick :: struct {
        transforms:[2]core.Transform,
        motions:[2]core.Motion,
        states:[2]Ragdoll_State,
        pose:[3]mm.Transform,
    }
    expected:[8]Tick
    for replay in ([2]bool{false,true}) {
        if replay {
            // Leave a different set of links in the transient storage before restoring.
            core.remove(&f.bones,f.lower)
            ragdoll_fixture_settle(f)
            ragdoll_fixture_step(f)
            if !testing.expect(t,core.prediction_restore(&history,0,ref,stage)) {return}
        }
        phys.apply_impulse(&f.requests,f.lower,{1,0,1})
        for &want,tick in expected {
            sampled:=anim.playing_pose(&f.playback.states[0],.Sampled)
            sampled[2].rotation=mm.quat_axis_angle({0,0,1},.05*f32(tick+1))
            ragdoll_fixture_step(f,replay)
            got:Tick
            for entity,i in ([2]core.Entity{f.upper,f.lower}) {
                got.transforms[i],_=core.get(&f.transforms,entity)
                got.motions[i],_=core.get(&f.bodies,entity)
                got.states[i],_=core.get(&f.states,entity)
                testing.expect(t,got.states[i].active)
            }
            copy(got.pose[:],f.playback.states[0].world)
            if replay {testing.expect_value(t,got,want)} else {want=got}
        }
        testing.expect_value(t,f.problems.count,0)
    }
}
