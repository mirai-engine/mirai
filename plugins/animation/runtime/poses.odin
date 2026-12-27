package anim

import "core:math/linalg"
import "core:mem"
import "core:slice"
import "mirai:core"
import "mirai:std/base"
import mm "mirai:std/math"

// The finished poses of the rigs of a world, in the world: each bone of a rig and each socket of
// its skeleton after the modifiers of the tick and the steps that edit them after those. Derived in
// every tick from the local poses Playback simulates (animation_constraints, animation_place), so
// a copy of the world, a rollback snapshot or a save never carries it. Gameplay, ragdolls, hit
// zones and attachments read it (bone_world, socket_world, world_slice); a step between
// animation_constraints and animation_place edits it (rig_world_set). Bone 0 of a rig is its
// entity and bone i+1 bone i of its skeleton.
@(storage,life="world_host",shared,replay_driver)
Rig_Poses :: struct {
    allocator:mem.Allocator,
    rigs:[dynamic]Rig_Pose,      // by entity
    bones:[dynamic]mm.Transform, // of every rig, rig after rig
    sockets:[dynamic]mm.Transform,
    draw_bones,draw_previous:[dynamic]mm.Transform, // scratch for presentation FK
    draw_rigs:core.Entity_Map(bool), // rigs that must draw the same pose as their attachments
    restore:u64, // Playback.restore of the states its poses were finished from
}

Rig_Pose :: struct {
    entity:core.Entity,
    first,count:i32,               // in Rig_Poses.bones
    socket_first,socket_count:i32, // in Rig_Poses.sockets
    topology:^Skeleton_Topology,   // retained: the names of its bones and sockets; nil for a rig of entities
    parent:mm.Transform,           // where the parent of its entity is, which bone 0 is below
    bound:u64,                     // Playing.bound of the bindings its bones are in
    tick:u64,                      // Playback.frame of the last tick that finished it; 0: none
    posed:bool,                    // its modifiers gave it a whole World pose in its last tick
}

rig_poses_free :: proc(poses:^Rig_Poses) {
    if poses==nil {return}
    if poses.allocator.procedure!=nil {context.allocator=poses.allocator}
    for &rig in poses.rigs {skeleton_topology_release(rig.topology)}
    delete(poses.rigs);delete(poses.bones);delete(poses.sockets)
    delete(poses.draw_bones);delete(poses.draw_previous)
    core.entity_map_destroy(&poses.draw_rigs)
    poses^={}
}

@(private)
rig_pose_find :: proc "contextless" (poses:^Rig_Poses,e:core.Entity) -> int {
    first,end:=0,len(poses.rigs)
    for first<end {
        middle:=first+(end-first)/2
        if poses.rigs[middle].entity<e {first=middle+1} else {end=middle}
    }
    return first if first<len(poses.rigs) && poses.rigs[first].entity==e else -1
}

@(private)
state_sockets :: #force_inline proc "contextless" (state:^Playing) -> int {
    return len(state.shared_topology.sockets) if state.shared_topology!=nil else 0
}

// Gives every state of playback with a pose its bones and sockets in poses, keeping the world pose
// of the rigs it had, and points the World pose of each state at its bones. It lays them out again
// only when a rig comes, goes or changes its skeleton. False when memory ran out: the states keep
// no World pose.
rig_poses_layout :: proc(poses:^Rig_Poses,playback:^Playback) -> bool {
    if poses.allocator.procedure==nil {poses.allocator=context.allocator}
    kept,count:=true,0
    for &state in playback.states {
        if state.pose_count==0 {continue}
        count+=1
        at:=rig_pose_find(poses,state.entity)
        if at<0 {kept=false;break}
        rig:=&poses.rigs[at]
        if int(rig.count)!=state.pose_count || int(rig.socket_count)!=state_sockets(&state) || rig.topology!=state.shared_topology {kept=false;break}
    }
    if !kept || count!=len(poses.rigs) {
        context.allocator=poses.allocator
        rigs,e1:=make([dynamic]Rig_Pose,0,count)
        if e1!=nil {rig_poses_unpoint(playback);return false}
        bones,sockets:=0,0
        for &state in playback.states {
            if state.pose_count==0 {continue}
            append(&rigs,Rig_Pose{entity=state.entity,count=i32(state.pose_count),socket_count=i32(state_sockets(&state)),topology=state.shared_topology})
        }
        slice.sort_by(rigs[:],proc(a,b:Rig_Pose) -> bool {return a.entity<b.entity})
        for &rig in rigs {
            rig.first,rig.socket_first=i32(bones),i32(sockets)
            bones+=int(rig.count);sockets+=int(rig.socket_count)
        }
        next_bones,e2:=make([dynamic]mm.Transform,bones)
        next_sockets,e3:=make([dynamic]mm.Transform,sockets)
        if e2!=nil || e3!=nil {delete(rigs);delete(next_bones);delete(next_sockets);rig_poses_unpoint(playback);return false}
        for &rig in rigs {
            skeleton_topology_retain(rig.topology)
            if at:=rig_pose_find(poses,rig.entity);at>=0 {
                was:=poses.rigs[at]
                if was.count==rig.count && was.topology==rig.topology {
                    copy(next_bones[rig.first:][:rig.count],poses.bones[was.first:][:was.count])
                    copy(next_sockets[rig.socket_first:][:rig.socket_count],poses.sockets[was.socket_first:][:was.socket_count])
                    rig.parent,rig.bound,rig.tick=was.parent,was.bound,was.tick
                }
            }
        }
        for &rig in poses.rigs {skeleton_topology_release(rig.topology)}
        delete(poses.rigs);delete(poses.bones);delete(poses.sockets)
        poses.rigs,poses.bones,poses.sockets=rigs,next_bones,next_sockets
    }
    for &state in playback.states {
        state.world=nil
        if state.pose_count==0 {continue}
        rig:=poses.rigs[rig_pose_find(poses,state.entity)]
        state.world=poses.bones[rig.first:][:rig.count]
    }
    return true
}

// Leaves every state of playback without a World pose: after a copy or a swap of the World, until
// rig_poses_layout points them at the poses of the world they are in.
@(private)
rig_poses_unpoint :: proc "contextless" (playback:^Playback) {
    for &state in playback.states {state.world=nil}
}

// The finished pose of rig in its last tick, in the world, with the parent of each bone (-1 for
// none) and that tick. False for an entity that is no rig posed by animation.
world_slice :: proc(poses:core.Ref(Rig_Poses),rig:core.Entity) -> (bones:[]mm.Transform,parents:[]i32,tick:u64,ok:bool) {
    if poses.ptr==nil {return}
    at:=rig_pose_find(poses.ptr,rig)
    if at<0 || poses.rigs[at].tick==0 {return}
    pose:=&poses.rigs[at]
    bones=poses.bones[pose.first:][:pose.count]
    if pose.topology!=nil && len(pose.topology.parents)==len(bones) {parents=pose.topology.parents[:]}
    return bones,parents,pose.tick,true
}

// A bone of the skeleton of rig, resolved once to read it in every tick (bone_world_at): its path,
// its name when no other bone has it, or a part of its body (@hand_l).
rig_bone :: proc(poses:core.Ref(Rig_Poses),rig:core.Entity,bone:Bone_Ref) -> (handle:Bone_Handle,ok:bool) {
    if poses.ptr==nil {return}
    at:=rig_pose_find(poses.ptr,rig)
    hash,valid:=bone_ref_hash(bone)
    if at<0 || !valid || poses.rigs[at].topology==nil {return}
    pose:=&poses.rigs[at]
    index:=topology_bone_find(&pose.topology.data,pose.topology.body,hash)
    if index<0 {return}
    return {rig,i32(index),pose.bound},true
}

// Where a bone of rig is in the world after its last tick. False for a rig not posed, a bone its
// skeleton does not have, or a handle bound before its skeleton changed.
bone_world :: proc{bone_world_named,bone_world_at}

bone_world_named :: proc(poses:core.Ref(Rig_Poses),rig:core.Entity,bone:Bone_Ref) -> (mm.Transform,bool) {
    handle,ok:=rig_bone(poses,rig,bone)
    if !ok {return mm.TRANSFORM_IDENTITY,false}
    return bone_world_at(poses,handle)
}

bone_world_at :: proc(poses:core.Ref(Rig_Poses),handle:Bone_Handle) -> (mm.Transform,bool) {
    if poses.ptr==nil {return mm.TRANSFORM_IDENTITY,false}
    at:=rig_pose_find(poses.ptr,handle.rig)
    if at<0 {return mm.TRANSFORM_IDENTITY,false}
    pose:=&poses.rigs[at]
    if pose.tick==0 || pose.bound!=handle.revision || handle.index<0 || handle.index>=pose.count {return mm.TRANSFORM_IDENTITY,false}
    return poses.bones[pose.first+handle.index],true
}

// Where the socket of that name of the skeleton of rig is in the world after its last tick, or the
// bone of that name when the skeleton has no such socket: a muzzle at the barrel, a hand grip. False
// for a rig not posed or a skeleton with neither.
socket_world :: proc(poses:core.Ref(Rig_Poses),rig:core.Entity,name:string) -> (mm.Transform,bool) {
    if name=="" {return mm.TRANSFORM_IDENTITY,false}
    hash:=base.name_hash(name)
    if world,found:=rig_point(poses,rig,hash,true);found {return world,true}
    return rig_point(poses,rig,hash,false)
}

// Where the socket (or the bone) of rig with that base.name_hash is after its last tick.
@(private)
rig_point :: proc(poses:core.Ref(Rig_Poses),rig:core.Entity,hash:u64,socket:bool) -> (mm.Transform,bool) {
    if poses.ptr==nil {return mm.TRANSFORM_IDENTITY,false}
    at:=rig_pose_find(poses.ptr,rig)
    if at<0 {return mm.TRANSFORM_IDENTITY,false}
    pose:=&poses.rigs[at]
    if pose.tick==0 || pose.topology==nil {return mm.TRANSFORM_IDENTITY,false}
    if !socket {
        index:=topology_bone_find(&pose.topology.data,pose.topology.body,hash)
        if index<0 || index>=int(pose.count) {return mm.TRANSFORM_IDENTITY,false}
        return poses.bones[int(pose.first)+index],true
    }
    if int(pose.socket_count)!=len(pose.topology.sockets) {return mm.TRANSFORM_IDENTITY,false}
    for point,i in pose.topology.sockets {
        if point.name==hash && point.bone>=0 {return poses.sockets[int(pose.socket_first)+i],true}
    }
    return mm.TRANSFORM_IDENTITY,false
}

// Where the sockets of the skeleton of a rig are after its pose of this tick.
@(private)
rig_sockets_place :: proc(poses:^Rig_Poses,state:^Playing) {
    at:=rig_pose_find(poses,state.entity)
    if at<0 || state.shared_topology==nil {return}
    pose:=&poses.rigs[at]
    world:=poses.bones[pose.first:][:pose.count]
    for socket,i in state.shared_topology.sockets[:pose.socket_count] {
        if socket.bone<0 || int(socket.bone)>=len(world) {continue}
        poses.sockets[int(pose.socket_first)+i]=mm.transform_compose(world[socket.bone],socket.offset)
    }
}

// The local pose rig sampled in this tick, for a step between animation_sample and
// animation_constraints to edit before its modifiers run (a procedural tail, a game's own layer):
// bone 0 is its entity, bone i+1 bone i of its skeleton (rig_bone_index). Asking for it tells the
// rig its pose changed in this tick. Empty for an entity not posed in this tick: one that is no
// rig, or one its level of detail left out (give it Pose_Read to pose it in every tick).
rig_local_pose :: proc(playback:^Playback,rig:core.Entity) -> []mm.Transform {
    if playback==nil {return nil}
    state:=constraint_playing(core.ref(playback),rig)
    if state==nil || state.seen!=playback.frame || state.lod.skip || state.finished==playback.frame {return nil}
    state.held=false
    state.posed[0]=0
    return playing_pose(state,.Local)
}

// The index of a bone in the poses of rig (rig_local_pose, world_slice); -1 without it.
rig_bone_index :: proc(playback:core.Ref(Playback),rig:core.Entity,bone:Bone_Ref) -> int {
    state:=constraint_playing(playback,rig)
    return bone_resolve(state,bone) if state!=nil else -1
}

// A bone a step sets in the world after the modifiers of its rig: where it goes, blended from where
// they left it by weight (0 to 1).
Bone_World_Target :: struct {bone:i32,world:mm.Transform,weight:f32}

// Sets bones of the finished pose of rig in the world, as a step between animation_constraints and
// animation_place does (the bodies of a ragdoll): the bones below them follow them, and the local
// pose skinning draws takes them. revision is the bound of the handles the bones come from
// (animation_bone_bind, rig_bone). False, with a problem of the rig, for a rig not finished in this
// tick, a stale revision, a bone it does not have or a target that is not finite.
rig_world_set :: proc(playback:^Playback,poses:^Rig_Poses,rig:core.Entity,revision:u64,targets:[]Bone_World_Target,problems:^core.Problems) -> bool {
    state,pose:=rig_pose_edit(playback,poses,rig,revision,problems)
    if state==nil {return false}
    count:=state.pose_count
    if len(playback.work.final_rows)<count && resize(&playback.work.final_rows,count)!=nil {memory_problem(problems,rig,"the world pose set on this rig");return false}
    rows:=playback.work.final_rows[:count]
    for &row in rows {row=-1}
    valid:=true
    for target,i in targets {
        if target.bone<0 || int(target.bone)>=count || !bone_world_valid(target) {valid=false;continue}
        rows[target.bone]=i32(i)
    }
    if !valid {core.report(problems,rig,"animation.world_pose_target","a bone set on its world pose is not in its skeleton, or its place is not finite, its rotation not of length 1 or its weight not 0 to 1; set bones of its skeleton with finite places")}
    parent_world:=pose.parent
    local,world:=playing_pose(state,.Local),state.world
    parents:=playing_topology(state).parents[:]
    for bone in 0..<count {
        parent:=parents[bone]
        above:=world[parent] if parent>=0 else parent_world
        if row:=rows[bone];row>=0 && targets[row].weight>0 {
            target:=targets[row]
            placed,ok:=mm.transform_relative(mm.transform_interpolate(world[bone],target.world,target.weight),above)
            if ok {local[bone]=placed} else {
                core.report(problems,rig,"animation.world_pose_parent","bone %d of its world pose could not be set: the rig or a bone above it has a scale of zero; give them a scale",bone)
            }
        }
        world[bone]=mm.transform_compose(above,local[bone])
    }
    state.held=false
    return valid
}

@(private)
rig_pose_edit :: proc(playback:^Playback,poses:^Rig_Poses,rig:core.Entity,revision:u64,
    problems:^core.Problems) -> (^Playing,^Rig_Pose) {
    if playback==nil || poses==nil {return nil,nil}
    state:=constraint_playing(core.ref(playback),rig)
    at:=rig_pose_find(poses,rig)
    if state==nil || at<0 || state.finished!=playback.frame || state.placed==playback.frame || state.lod.skip || !poses.rigs[at].posed || len(state.world)!=state.pose_count {
        core.report(problems,rig,"animation.world_pose","its world pose was set by a step that does not run between animation_constraints and animation_place, or it is no rig posed in this tick; set it in a step after=\"animation_constraints\" before=\"animation_place\", and give the rig Pose_Read")
        return nil,nil
    }
    if revision!=state.bound {
        core.report(problems,rig,"animation.world_pose_binding","its world pose was set through a bone handle bound before the skeleton of this rig changed; bind the bone again with animation_bone_bind or rig_bone")
        return nil,nil
    }
    state.posed[0]=0
    return state,&poses.rigs[at]
}

@(private)
bone_world_valid :: proc "contextless" (target:Bone_World_Target) -> bool {
    valid:=finite(target.weight) && target.weight>=0 && target.weight<=1 && abs(linalg.dot(target.world.rotation,target.world.rotation)-1)<0.002
    for value in target.world.position {valid&&=finite(value)}
    for value in target.world.scale {valid&&=finite(value)}
    return valid
}
