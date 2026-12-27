package ragdoll

import "core:math"
import "core:math/linalg"
import "mirai:core"
import phys "plugins:physics/runtime"
import "mirai:std/base"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"

Ragdoll_Mode :: enum u8 {Animated,Simulated,Driven,Disabled}
Ragdoll_Error :: enum u8 {None,Invalid_Settings,Missing_Rig,Missing_Bone,Missing_Body,Pose_Capacity}

@(component,replicated,description="Controls skeletal rigid bodies: animated kinematics, free simulation or physical animation through joint motors.")
Ragdoll :: struct {
    mode:Ragdoll_Mode,
    weight:f32 `mirai:"min=0,max=1"`,
    hertz:f32 `mirai:"min=0,unit=Hz"`,
    damping_ratio:f32 `mirai:"min=0"`,
    max_torque:f32 `mirai:"min=0"`,
}
RAGDOLL_DEFAULT :: Ragdoll{mode=.Simulated,weight=1,hertz=5,damping_ratio=1,max_torque=100}

@(component,description="Binds a rigid body to a skeleton bone. The body offset is expressed in the bone frame; colliders use the normal physics components, and the Joint to the body of its parent bone is on the body. weight scales how far the body moves its bone, and kinematic keeps the body on the clip while the rest of its rig is Simulated or Driven.")
Ragdoll_Bone :: struct {
    rig:core.Entity,
    bone:anim.Bone_Ref,
    offset:mm.Transform,
    torque_scale:f32 `mirai:"min=0"`,            // scales Ragdoll.max_torque in Driven mode
    friction_torque:f32 `mirai:"min=0,unit=N m"`, // passive joint friction torque in Simulated mode; 0: none
    weight:f32 `mirai:"min=0,max=1"`,            // scales Ragdoll.weight for the bone this body sets; 0: the bone keeps the clip
    kinematic:bool,                              // the body follows the clip, as in Animated, while its rig is Simulated or Driven
}
RAGDOLL_BONE_DEFAULT :: Ragdoll_Bone{offset=mm.TRANSFORM_IDENTITY,torque_scale=1,weight=1}

@(component,life="runtime")
Ragdoll_State :: struct {
    binding:anim.Bone_Handle `mirai:"transient,readonly"`,
    reference:u64 `mirai:"transient"`,
    mode:Ragdoll_Mode `mirai:"transient"`,
    active:bool `mirai:"transient"`,
    has_prev:bool `mirai:"transient"`,
    prev_rotation:mm.Quat `mirai:"transient"`,
    prev_parent_rotation:mm.Quat `mirai:"transient"`,
    error:Ragdoll_Error `mirai:"transient,readonly"`,
}

@(storage)
Ragdoll_Runtime :: struct {
    pose:[dynamic]mm.Transform,                // the sampled pose of a rig in the world
    targets:[dynamic]anim.Bone_World_Target,   // the bones the bodies of a rig set
    read:[dynamic]core.Entity,                 // the rigs this plugin gave Pose_Read
}

// Dense row links are local to this world. Table stamps also advance on restore.
@(storage,life="transient")
Ragdoll_Index :: struct {
    configs:core.Shape,
    bones:core.Seen,
    rigs:[dynamic]struct {first:i32,owns_read:bool},
    next:[dynamic]i32,
}

@(private)
ragdoll_index :: proc(index:^Ragdoll_Index,configs:^core.Table(Ragdoll,.Read),
    bones:^core.Table(Ragdoll_Bone,.Read),problems:^core.Problems) -> bool {
    shape,seen:=index.configs,index.bones
    if !(core.reshaped(configs,&shape) | core.touched(bones,&seen)) {return true}
    if resize(&index.rigs,core.count(configs))!=nil ||
       resize(&index.next,core.count(bones))!=nil {
        core.report(problems,core.NONE,"ragdoll.memory",
            "out of memory to index ragdoll bodies; free memory or reduce their number")
        return false
    }
    for &rig in index.rigs {rig={first=-1}}
    // Prepend backwards so requests and overlapping pose targets retain table order.
    for row:=core.count(bones)-1;row>=0;row-=1 {
        root:=core.row_of(configs,core.view_at(bones,row).rig)
        if root<0 {continue}
        index.next[row]=index.rigs[root].first
        index.rigs[root].first=i32(row)
    }
    index.configs,index.bones=shape,seen
    return true
}

@(storage,life="setting")
Ragdoll_Settings :: struct {max_bones:int `mirai:"advanced"`}
RAGDOLL_SETTINGS_DEFAULT :: Ragdoll_Settings{max_bones=512}

ragdoll_valid :: proc(config:Ragdoll) -> bool {
    return config.mode<=.Disabled && config.weight>=0 && config.weight<=1 &&
        config.hertz>=0 && config.hertz<=max(f32) && config.damping_ratio>=0 && config.damping_ratio<=max(f32) &&
        config.max_torque>=0 && config.max_torque<=max(f32)
}

ragdoll_bone_valid :: proc(bone:Ragdoll_Bone) -> bool {
    if bone.rig==core.NONE {return false}
    if _,ok:=anim.bone_ref_hash(bone.bone);!ok {return false}
    if bone.offset.scale!=([3]f32{1,1,1}) {return false}
    if !(abs(linalg.dot(bone.offset.rotation,bone.offset.rotation)-1)<0.002) {return false}
    for p in bone.offset.position {if !(abs(p)<=max(f32)) {return false}}
    if !(bone.torque_scale>=0 && bone.torque_scale<=max(f32)) {return false}
    if !(bone.friction_torque>=0 && bone.friction_torque<=max(f32)) {return false}
    if !(bone.weight>=0 && bone.weight<=1) {return false}
    return true
}

// Transactional binding of bodies already created by a scene or prefab.
ragdoll_bind :: proc(world:core.World_Ref,rig:core.Entity,bodies:[]core.Entity,bones:[]Ragdoll_Bone,config:=RAGDOLL_DEFAULT) -> Ragdoll_Error {
    if world.data==nil || world.info==nil || world.place!=.World || len(bodies)==0 || len(bodies)!=len(bones) || !ragdoll_valid(config) {return .Invalid_Settings}
    configs:=core.world_table_of(world,Ragdoll)
    bindings:=core.world_table_of(world,Ragdoll_Bone)
    rigids:=core.world_table_of(world,phys.Rigid_Body)
    transforms:=core.world_table_of(world,core.Transform)
    if configs==nil || bindings==nil || transforms==nil || !core.has(transforms,rig) {return .Missing_Rig}
    if rigids==nil {return .Missing_Body}
    for bone,i in bones {
        value:=bone;value.rig=rig
        if !ragdoll_bone_valid(value) {return .Invalid_Settings}
        body,ok:=core.get(rigids,bodies[i])
        if !ok || body.type!=.Dynamic || !core.has(transforms,bodies[i]) {return .Missing_Body}
        for previous in bodies[:i] {if previous==bodies[i] {return .Invalid_Settings}}
    }
    core.add(configs,rig,config)
    for bone,i in bones {value:=bone;value.rig=rig;core.add(bindings,bodies[i],value)}
    return .None
}

// The anatomical Joint of a body of a ragdoll: on the body, joined to the body of its parent bone.
@(private)
bone_joint :: proc(joint_rows:^core.Table(phys.Joint,$A),body:core.Entity) -> (e:core.Entity,joint:phys.Joint,found:bool) {
    joint,found=core.get(joint_rows,body)
    return body,joint,found
}

// World angular velocity (rad/s) taking prev to curr over dt, capped to guard against animation cuts.
@(private)
bone_angular_velocity :: proc "contextless" (prev,curr:mm.Quat,dt:f32) -> [3]f32 {
    if !(dt>0) {return {}}
    dq:=curr*mm.quat_inverse(prev)
    if dq.w<0 {dq=quaternion(w=-dq.w,x=-dq.x,y=-dq.y,z=-dq.z)}
    v:=[3]f32{dq.x,dq.y,dq.z}
    s:=linalg.length(v)
    rot:=2*v if s<1e-6 else v*(2*math.atan2(s,dq.w)/s)
    w:=rot/dt
    MAX_FEEDFORWARD :: f32(50)
    if l:=linalg.length(w);l>MAX_FEEDFORWARD {w*=MAX_FEEDFORWARD/l}
    return w
}

@(private)
ragdoll_release :: proc(state:^Ragdoll_State,entity:core.Entity,bodies:^phys.Body_Requests,joints:^phys.Joint_Requests,joint_rows:^core.Table(phys.Joint,.Read)) {
    if state.active && state.mode==.Animated {phys.manipulation_end(bodies,entity)}
    if state.active && (state.mode==.Driven || state.mode==.Simulated) {
        if joint,_,found:=bone_joint(joint_rows,entity);found {phys.set_joint_drive_enabled(joints,joint,false)}
    }
    state.active=false
    state.has_prev=false
}

// Before the rigs sample: the rigs of Ragdolls that are not Disabled are posed in full in this
// tick (Pose_Read), at any distance, and the bodies follow or drive the pose they sampled.
@(step="fixed",loops="game editor",stage="simulate",before="physics_prepare animation_sample")
ragdoll_prepare :: proc(
    configs:^core.Table(Ragdoll,.Read),bones:^core.Table(Ragdoll_Bone,.Read),
    states:^core.Table(Ragdoll_State),rigids:^core.Table(phys.Rigid_Body,.Read),
    joint_rows:^core.Table(phys.Joint,.Read),transforms:^core.Table(core.Transform,.Read),
    parents:^core.Table(core.Parent,.Read),playback:core.Ref(anim.Playback),
    runtime:^Ragdoll_Runtime,index:^Ragdoll_Index,settings:core.Ref(Ragdoll_Settings),
    bodies:^phys.Body_Requests,joints:^phys.Joint_Requests,time:core.Time,
    reads:^core.Table(anim.Pose_Read),problems:^core.Problems,
) {
    if !ragdoll_index(index,configs,bones,problems) {return}
    ragdoll_reads(configs,reads,runtime,index,problems)
    for row in 0..<core.count(states) {
        entity:=core.entity_at(states,row)
        state:=core.edit_at(states,row)
        bone,exists:=core.get(bones,entity)
        if !exists || !core.has(configs,bone.rig) {ragdoll_release(state,entity,bodies,joints,joint_rows);core.remove(states,entity)}
    }
    if time.dt<=0 || !time.playing || core.count(configs)==0 {return}
    if reserve(&runtime.targets,core.count(bones))!=nil {
        core.report(problems,core.NONE,"ragdoll.memory","out of memory for the poses ragdolls give animation, for %d bones: some bodies may not move their bones; free memory",core.count(bones))
    }
    // .ptr spelled out: a field reached through using in a ternary is loaded before its nil check (see ODIN_WORKAROUNDS).
    capacity:=settings.ptr.max_bones if settings.ptr!=nil else 512
    if capacity<=0 || capacity>65536 || len(runtime.pose)<capacity && resize(&runtime.pose,capacity)!=nil {
        if capacity<=0 || capacity>65536 {
            core.report(problems,core.NONE,"ragdoll.max_bones","Ragdoll_Settings.max_bones is %d, so no ragdoll works; give it 1 to 65536",capacity)
        } else {
            core.report(problems,core.NONE,"ragdoll.memory","out of memory for the pose of %d bones (Ragdoll_Settings.max_bones), so no ragdoll works; free memory, or lower max_bones",capacity)
        }
        for row in 0..<core.count(states) {
            entity:=core.entity_at(states,row);state:=core.edit_at(states,row)
            ragdoll_release(state,entity,bodies,joints,joint_rows);state.error=.Pose_Capacity
        }
        return
    }
    for root_row in 0..<core.count(configs) {
        rig:=core.entity_at(configs,root_row)
        config:=core.at(configs,root_row)
        parent_world:=mm.TRANSFORM_IDENTITY
        if parent,ok:=core.get(parents,rig);ok && parent.entity!=core.NONE {parent_world,_=core.world_of(transforms,parents,parent.entity)}
        count,revision,sampled:=anim.animation_sample_pose(playback,rig,runtime.pose[:capacity],parent_world)
        // Its bodies wait, as they are, for the first pose of the rig.
        if !sampled && anim.animation_rig_waits(playback,rig) {continue}
        for link:=index.rigs[root_row].first;link>=0;link=index.next[link] {
            row:=int(link)
            entity:=core.entity_at(bones,row)
            bone:=core.at(bones,row)
            held,present_state:=core.get(states,entity)
            next_state:=held;state:=&next_state
            defer {
                if !present_state {core.add(states,entity,next_state)}
                else if next_state!=held {core.edit(states,entity)^=next_state}
            }
            state.error=.None
            if !ragdoll_valid(config) || !ragdoll_bone_valid(bone) {state.error=.Invalid_Settings}
            body,present:=core.get(rigids,entity)
            if !present || body.type!=.Dynamic {state.error=.Missing_Body}
            if !sampled {state.error=.Pose_Capacity if count>0 else .Missing_Rig}
            reference,_:=anim.bone_ref_hash(bone.bone)
            if state.error==.None && (state.binding.rig!=rig || state.binding.revision!=revision || state.reference!=reference) {
                binding,ok:=anim.animation_bone_bind(playback,rig,bone.bone)
                if ok {state.binding=binding;state.reference=reference} else {state.error=.Missing_Bone}
            }
            if state.error==.None && (state.binding.index<0 || int(state.binding.index)>=count) {state.error=.Missing_Bone}
            if state.error!=.None {bone_problem(problems,entity,bone,state.error,capacity)}
            if state.error!=.None || config.mode==.Disabled {ragdoll_release(state,entity,bodies,joints,joint_rows);continue}
            // A held body follows the clip whatever moves the rest of its rig: the bodies joined to it hang from it.
            mode:=config.mode
            if bone.kinematic {mode=.Animated}
            if state.active && state.mode!=mode {ragdoll_release(state,entity,bodies,joints,joint_rows)}
            target:=mm.transform_compose(runtime.pose[state.binding.index],bone.offset)
            if mode==.Animated {
                phys.manipulation_target(bodies,entity,target.position,target.rotation,follow=true)
                state.has_prev=false
            }
            if mode==.Simulated {
                if joint_entity,_,exists:=bone_joint(joint_rows,entity);exists {
                    if bone.friction_torque>0 {
                        phys.set_joint_angular_friction(joints,joint_entity,bone.friction_torque)
                    } else if state.active && state.mode==.Simulated {
                        phys.set_joint_angular_friction(joints,joint_entity,0)
                    }
                }
                state.has_prev=false
            }
            if mode==.Driven {
                if joint_entity,joint,exists:=bone_joint(joint_rows,entity);exists {
                    effective_torque:=config.max_torque*bone.torque_scale
                    if config.hertz==0 || effective_torque==0 {
                        phys.set_joint_drive_enabled(joints,joint_entity,false)
                        state.mode,state.active,state.has_prev=mode,true,false
                        continue
                    }
                    frame_b:=mm.TRANSFORM_IDENTITY
                    if joint.b!=core.NONE {
                        parent_bone,bound:=core.get(bones,joint.b)
                        if !bound || parent_bone.rig!=rig {
                            state.error=.Missing_Bone
                            core.report(problems,entity,"ragdoll.joint_target","Joint.b 0x%016x of the joint of this Driven ragdoll body is not a Ragdoll_Bone of the same rig, so it is not driven; join it to the body of its parent bone",u64(joint.b))
                            ragdoll_release(state,entity,bodies,joints,joint_rows);continue
                        }
                        if !ragdoll_bone_valid(parent_bone) {
                            state.error=.Invalid_Settings
                            bone_problem(problems,joint.b,parent_bone,.Invalid_Settings,capacity)
                            ragdoll_release(state,entity,bodies,joints,joint_rows);continue
                        }
                        parent_state,present_parent:=core.get(states,joint.b)
                        parent_binding:=parent_state.binding
                        parent_reference,_:=anim.bone_ref_hash(parent_bone.bone)
                        resolved:=present_parent && parent_binding.rig==rig && parent_binding.revision==revision && parent_state.reference==parent_reference
                        if !resolved {
                            parent_binding,resolved=anim.animation_bone_bind(playback,rig,parent_bone.bone)
                        }
                        if !resolved || parent_binding.index<0 || int(parent_binding.index)>=count {
                            state.error=.Missing_Bone
                            bone_problem(problems,joint.b,parent_bone,.Missing_Bone,capacity)
                            ragdoll_release(state,entity,bodies,joints,joint_rows);continue
                        }
                        frame_b=mm.transform_compose(runtime.pose[parent_binding.index],parent_bone.offset)
                    }
                    omega_rel:[3]f32
                    if state.has_prev && state.mode==.Driven {
                        omega_a:=bone_angular_velocity(state.prev_rotation,target.rotation,time.dt)
                        omega_b:=bone_angular_velocity(state.prev_parent_rotation,frame_b.rotation,time.dt)
                        omega_rel=omega_b-omega_a
                    }
                    state.prev_rotation,state.prev_parent_rotation,state.has_prev=target.rotation,frame_b.rotation,true
                    phys.set_joint_world_rotation(joints,joint_entity,target.rotation,frame_b.rotation,config.hertz,config.damping_ratio,effective_torque,omega_rel,true)
                }
            }
            state.mode,state.active=mode,true
        }
    }
}

// Sets the bones of the bodies of Simulated and Driven ragdolls in the finished pose of their rig,
// by Ragdoll.weight times Ragdoll_Bone.weight: after the modifiers of the rig, before what is
// attached to it is placed. The bone of a held body (Ragdoll_Bone.kinematic) keeps the clip.
@(step="fixed",loops="game editor",stage="react",after="animation_constraints",before="animation_place")
ragdoll_pose :: proc(
    configs:^core.Table(Ragdoll,.Read),bones:^core.Table(Ragdoll_Bone,.Read),
    states:^core.Table(Ragdoll_State,.Read),transforms:^core.Table(core.Transform,.Read),
    parents:^core.Table(core.Parent,.Read),playback:^anim.Playback,poses:^anim.Rig_Poses,
    runtime:^Ragdoll_Runtime,index:^Ragdoll_Index,time:core.Time,problems:^core.Problems,
) {
    if time.dt<=0 || !time.playing || !ragdoll_index(index,configs,bones,problems) {return}
    for root_row in 0..<core.count(configs) {
        rig:=core.entity_at(configs,root_row)
        config:=core.at(configs,root_row)
        if config.mode==.Animated || config.mode==.Disabled || config.weight<=0 {continue}
        clear(&runtime.targets)
        revision:u64
        for link:=index.rigs[root_row].first;link>=0;link=index.next[link] {
            row:=int(link)
            entity:=core.entity_at(bones,row)
            bone:=core.at(bones,row)
            state,exists:=core.get(states,entity)
            weight:=config.weight*bone.weight
            if !exists || !state.active || state.error!=.None || state.mode==.Animated || weight<=0 {continue}
            body,ok:=core.world_of(transforms,parents,entity)
            if !ok {
                core.report(problems,entity,"ragdoll.pose","the pose of this body was not given to animation: it or a parent of it has no Transform; give them one")
                continue
            }
            world:=body
            world.rotation=body.rotation*mm.quat_inverse(bone.offset.rotation)
            world.position=body.position-mm.quat_rotate(world.rotation,body.scale*bone.offset.position)
            revision=state.binding.revision
            append(&runtime.targets,anim.Bone_World_Target{state.binding.index,world,weight})
        }
        if len(runtime.targets)>0 {anim.rig_world_set(playback,poses,rig,revision,runtime.targets[:],problems)}
    }
}

// Keeps Pose_Read on the rig of each Ragdoll that is not Disabled, and takes it from the rigs it
// gave it whose Ragdoll is gone or Disabled. A rig that has Pose_Read from someone else keeps it.
@(private)
ragdoll_reads :: proc(
    configs:^core.Table(Ragdoll,.Read),reads:^core.Table(anim.Pose_Read),
    runtime:^Ragdoll_Runtime,index:^Ragdoll_Index,problems:^core.Problems,
) {
    kept:=0
    for rig in runtime.read {
        if row:=core.row_of(configs,rig);row>=0 && core.at(configs,row).mode!=.Disabled {
            index.rigs[row].owns_read=true
            runtime.read[kept]=rig;kept+=1
        } else {core.remove(reads,rig)}
    }
    base.truncate(&runtime.read,kept)
    for row in 0..<core.count(configs) {
        if core.at(configs,row).mode==.Disabled {continue}
        rig:=core.entity_at(configs,row)
        if index.rigs[row].owns_read {index.rigs[row].owns_read=false;continue}
        if core.has(reads,rig) {continue}
        if _,error:=append(&runtime.read,rig);error!=nil || !core.add(reads,rig,anim.Pose_Read{}) {
            if error==nil {pop(&runtime.read)}
            core.report(problems,rig,"ragdoll.memory","out of memory to pose this ragdoll in every tick: far away, its bodies may follow an older pose; free memory")
        }
    }
}

// Why a body of a ragdoll does not follow or drive its bone.
@(private)
bone_problem :: proc(problems:^core.Problems,e:core.Entity,bone:Ragdoll_Bone,error:Ragdoll_Error,capacity:int) {
    bone:=bone
    path:=base.text_get(bone.bone.path[:])
    switch error {
    case .None:
    case .Invalid_Settings:
        core.report(problems,e,"ragdoll.settings","its Ragdoll_Bone or the Ragdoll of rig 0x%016x is not valid: no rig or bone, an offset with scale or not finite, or a weight, hertz, damping or torque out of range; fix them",u64(bone.rig))
    case .Missing_Body:
        core.report(problems,e,"ragdoll.body","this Ragdoll_Bone has no dynamic Rigid_Body to move with bone '%s'; give it a Rigid_Body of type Dynamic",path)
    case .Missing_Rig:
        core.report(problems,e,"ragdoll.rig","rig 0x%016x of this Ragdoll_Bone has no animated pose: it has no Animation, or its skeleton is not bound; give the rig an Animation with a skeleton",u64(bone.rig))
    case .Missing_Bone:
        core.report(problems,e,"ragdoll.bone","bone '%s' of this Ragdoll_Bone is not in the skeleton of rig 0x%016x; name a bone of that skeleton (skeleton.inspect lists them)",path,u64(bone.rig))
    case .Pose_Capacity:
        core.report(problems,e,"ragdoll.max_bones","rig 0x%016x has more bones than Ragdoll_Settings.max_bones (%d), so this body does not follow it; raise max_bones",u64(bone.rig),capacity)
    }
}
