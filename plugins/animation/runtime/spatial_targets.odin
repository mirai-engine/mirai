package anim

import "mirai:core"
import "mirai:std/base"
import lib "mirai:std/anim"
import mm "mirai:std/math"

// Where an operation aims: a transform of the world, or one in the space of
// an entity, a bone of a rig or a socket of its skeleton. A profile names the
// kind and the bone or socket; the entity is the instance's and comes with a
// goal.
Spatial_Target_Kind :: enum u8 {World,Entity,Bone,Socket}
// position, rotation and scale: World: in the world; the others: in the
// space of what they name.
Spatial_Definition :: struct {
    kind:Spatial_Target_Kind `mirai:"optional"`,
    entity:core.Entity `mirai:"transient"`, // Entity: itself; Bone and Socket: the rig
    bone:Bone_Ref `mirai:"optional"`,
    socket:[64]u8 `mirai:"optional,text,names=socket"`,
    position:mm.Vec3 `mirai:"optional,unit=m"`,
    rotation:mm.Quat `mirai:"optional"`,
    scale:mm.Vec3 `mirai:"optional"`,
}
SPATIAL_DEFINITION_DEFAULT :: Spatial_Definition{rotation=1,scale={1,1,1}}

Spatial_Target :: struct {
    entity:core.Entity,
    name:u64,
    position:mm.Vec3,
    rotation:mm.Quat,
    scale:mm.Vec3,
    kind:Spatial_Target_Kind,
}

spatial_definition_point :: proc(position:mm.Vec3) -> Spatial_Definition {
    return {position=position,rotation=1,scale={1,1,1}}
}

spatial_compile :: proc(definition:^Spatial_Definition) -> (target:Spatial_Target) {
    target={kind=definition.kind,entity=definition.entity,position=definition.position,
        rotation=definition.rotation,scale=definition.scale}
    #partial switch definition.kind {
    case .Bone: target.name=bone_ref_hash(definition.bone)
    case .Socket:
        if blend_text_valid(definition.socket[:],false) {
            target.name=base.name_hash(base.text_get(definition.socket[:]))
        }
    }
    return
}

SPATIAL_TARGET_DEFAULT :: Spatial_Target{rotation=1,scale={1,1,1}}

spatial_world :: proc(transform:mm.Transform) -> Spatial_Target {
    target:=SPATIAL_TARGET_DEFAULT
    target.position,target.rotation,target.scale=transform.position,transform.rotation,transform.scale
    return target
}
spatial_point :: proc(position:mm.Vec3) -> Spatial_Target {return spatial_world({position=position,rotation=1,scale={1,1,1}})}
spatial_entity :: proc(entity:core.Entity,offset:mm.Transform=mm.TRANSFORM_IDENTITY) -> Spatial_Target {
    target:=spatial_world(offset)
    target.kind,target.entity=.Entity,entity
    return target
}
spatial_bone :: proc(rig:core.Entity,bone:string,offset:mm.Transform=mm.TRANSFORM_IDENTITY) -> Spatial_Target {
    target:=spatial_world(offset)
    target.kind,target.entity=.Bone,rig
    reference,valid:=bone_ref(bone)
    if valid {target.name=bone_ref_hash(reference)}
    return target
}
spatial_socket :: proc(rig:core.Entity,socket:string,offset:mm.Transform=mm.TRANSFORM_IDENTITY) -> Spatial_Target {
    target:=spatial_world(offset)
    target.kind,target.entity=.Socket,rig
    if len(socket)==0 || len(socket)>=64 {return target}
    for byte in socket {if byte==0 {return target}}
    target.name=base.name_hash(socket)
    return target
}
// Its transform: in the world, or in the space of what it names.
spatial_offset :: proc "contextless" (target:Spatial_Target) -> mm.Transform {return {target.position,target.rotation,target.scale}}

// Its bone or socket is resolved once per rig, skeleton and binding.
SPATIAL_TARGET_DEPTH :: 128
Spatial_Target_Binding :: struct {
    target:Spatial_Target,
    revision,skeleton_revision:u64,
    bone:i32,
    socket:mm.Transform,
    ready:bool,
}

@(private)
spatial_transform_valid :: proc(value:mm.Transform) -> bool {return profile_vector(value.position) && profile_vector(value.scale) && profile_rotation(value.rotation)}

// What a profile may name (instance false: its entity comes with a goal) and
// what an instance can sample (instance true: an entity is named).
spatial_target_valid :: proc(target:Spatial_Target,instance:bool=true) -> bool {
    target:=target
    if target.kind>max(Spatial_Target_Kind) || !spatial_transform_valid(spatial_offset(target)) {return false}
    if target.kind==.World {return true}
    if instance && target.entity==core.NONE {return false}
    if (target.kind==.Bone || target.kind==.Socket) && target.name==0 {return false}
    return true
}

// Whether a target of rig is in the pose of another one.
@(private)
spatial_reads_rig :: proc "contextless" (target:Spatial_Target,rig:core.Entity) -> bool {
    return (target.kind==.Bone || target.kind==.Socket) && target.entity!=core.NONE && target.entity!=rig
}

@(private)
spatial_same_reference :: proc(a,b:Spatial_Target) -> bool {
    a,b:=a,b
    if a.kind!=b.kind {return false}
    switch a.kind {
    case .World: return true
    case .Entity: return a.entity==b.entity
    case .Bone,.Socket: return a.entity==b.entity && a.name==b.name
    }
    return false
}

// Placed leaders have finished their constraints. Earlier reads and warp targets
// for the previous tick use the sampled chain.
spatial_target_sample :: proc(target:Spatial_Target,binding:^Spatial_Target_Binding,playback:^Playback,transforms:^core.Table(core.Transform,$A),parents:^core.Table(core.Parent,.Read),worlds:^core.Table(core.World_Transform,$C),frame:u64=0) -> (result:mm.Transform,ok:bool) {
    if binding==nil || !spatial_target_valid(target) {return mm.TRANSFORM_IDENTITY,false}
    switch target.kind {
    case .World,.Entity:
        result=spatial_offset(target)
        if target.kind==.Entity {
            basis,found:=constraint_world(transforms,parents,core.read(worlds),target.entity)
            if !found {return mm.TRANSFORM_IDENTITY,false}
            result=mm.transform_compose(basis,spatial_offset(target))
            if !spatial_transform_valid(result) {return mm.TRANSFORM_IDENTITY,false}
        }
        // What it last named, for an operation that keeps its place when it changes.
        binding.target=target
        binding.ready=true
        return result,true
    case .Bone,.Socket:
    }
    if playback==nil {return mm.TRANSFORM_IDENTITY,false}
    source:=constraint_playing(core.ref(playback),target.entity)
    if source==nil || source.seen!=(frame if frame!=0 else playback.frame) || len(playing_pose(source,.Sampled))!=len(playing_topology(source).parents) {return mm.TRANSFORM_IDENTITY,false}
    if !binding.ready || !spatial_same_reference(binding.target,target) || binding.revision!=source.bound || binding.skeleton_revision!=source.skeleton_revision {
        binding.ready=false
        binding.socket=mm.TRANSFORM_IDENTITY
        bone:=-1
        if target.kind==.Bone {bone=bone_find(source,target.name)}
        else {bone,binding.socket=spatial_socket_find(source,target.name)}
        if bone<0 {return mm.TRANSFORM_IDENTITY,false}
        binding.bone=i32(bone)
        binding.target=target
        binding.revision,binding.skeleton_revision,binding.ready=source.bound,source.skeleton_revision,true
    }
    if playback.frame!=0 && source.placed==playback.frame && !source.lod.skip {
        world:=playing_pose(source,.World)
        if binding.bone<0 || int(binding.bone)>=len(world) {return mm.TRANSFORM_IDENTITY,false}
        result=world[binding.bone]
    } else {
        result,ok=spatial_sampled_bone(source,binding,transforms,parents,worlds)
        if !ok {return mm.TRANSFORM_IDENTITY,false}
    }
    result=mm.transform_compose(mm.transform_compose(result,binding.socket),spatial_offset(target))
    return result,spatial_transform_valid(result)
}

@(private)
spatial_sampled_bone :: proc(source:^Playing,binding:^Spatial_Target_Binding,
    transforms:^core.Table(core.Transform,$A),parents:^core.Table(core.Parent,.Read),
    worlds:^core.Table(core.World_Transform,$C)) -> (mm.Transform,bool) {
    result:=mm.TRANSFORM_IDENTITY
    ancestry:=playing_topology(source).parents[:]
    chain:[SPATIAL_TARGET_DEPTH]i32
    count:=0
    for index:=binding.bone;index>=0;index=ancestry[index] {
        if int(index)>=len(ancestry) || ancestry[index]>=index || count>=len(chain) {
            binding.ready=false
            return mm.TRANSFORM_IDENTITY,false
        }
        chain[count]=index
        count+=1
    }
    #reverse for index in chain[:count] {
        if index==0 && source.skeleton!={} {
            actor,found:=constraint_world(transforms,parents,core.read(worlds),source.entity)
            if !found {return mm.TRANSFORM_IDENTITY,false}
            result=actor
        } else {result=mm.transform_compose(result,playing_pose(source,.Sampled)[index])}
    }
    return result,true
}

// The bone a socket of the skeleton of source is on, and its offset from it; -1 without one of
// that name.
@(private)
spatial_socket_find :: proc(source:^Playing,name:u64) -> (int,mm.Transform) {
    if source.shared_topology!=nil {
        for socket in source.shared_topology.sockets {if socket.name==name {return int(socket.bone),socket.offset}}
    }
    return -1,mm.TRANSFORM_IDENTITY
}

// Keeps a bone on a target: its position, rotation or scale. keep_world
// keeps where the bone was when the target changes, as an offset from it.
Follow_Constraint :: struct {
    name:[64]u8 `mirai:"text"`,
    bone:Bone_Ref,
    target:Spatial_Definition,
    position,rotation,scale:bool,
    keep_world:bool,
    weight:f32 `mirai:"min=0,max=1"`,
    enabled:bool,
}
FOLLOW_CONSTRAINT_DEFAULT :: Follow_Constraint{target=SPATIAL_DEFINITION_DEFAULT,position=true,rotation=true,weight=1,enabled=true}
Follow_Binding :: struct {
    using binding:Rig_Binding,
    bone:i32,
    target:Spatial_Target_Binding,
    offset:mm.Transform,
    space_ready:bool,
}

@(private)
follow_apply :: proc(state:^Playing,runtime:^Modifier_Runtime,rig:Modifier_View,pose:Pose_Profile,inputs:Constraint_Inputs,transforms:^core.Table(core.Transform),parents:^core.Table(core.Parent,$A),root_transform:mm.Transform,playback:^Playback) -> bool {
    if len(pose.follow)==0 {return true}
    if !lib.pose_world(playing_topology(state).parents[:],playing_pose(state,.Local),playing_pose(state,.World),root_transform) {pose_problem(inputs.problems,state.entity);return false}
    valid:=true
    for &config,slot in pose.follow {
        weight,enabled:=modifier_weight(&modifier_states(rig,.Follow)[slot],runtime.time)
        binding:=&rig.follow_states[slot]
        binding.diagnostic.valid=false
        if !rig_binding_current(binding,state) {
            binding.ready=false;binding.space_ready=false
            binding.bone=i32(bone_resolve(state,config.bone))
            if binding.bone<0 {rig_problem(inputs.problems,state.entity,.Follow,&config,.Bind);valid=false;continue}
            rig_binding_publish(binding,state,.Follow)
        }
        if !enabled || weight<=0 {continue}
        definition:=modifier_target(rig,.Follow,slot,&config.target)
        changed:=!binding.target.ready || !spatial_same_reference(binding.target.target,definition)
        kept:=playing_pose(state,.World)[binding.bone]
        if changed && binding.space_ready && config.keep_world {
            previous,found:=spatial_target_sample(binding.target.target,&binding.target,playback,transforms,parents,inputs.worlds)
            if !found {rig_problem(inputs.problems,state.entity,.Follow,&config,.Target);valid=false;continue}
            kept=mm.transform_compose(previous,binding.offset)
        }
        target,ok:=spatial_target_sample(definition,&binding.target,playback,transforms,parents,inputs.worlds)
        if !ok {modifier_request_rejected(runtime,state.entity,.Missing_Target);rig_problem(inputs.problems,state.entity,.Follow,&config,.Target);valid=false;continue}
        if !binding.space_ready || changed {
            binding.offset=mm.TRANSFORM_IDENTITY
            if config.keep_world {binding.offset,ok=mm.transform_relative(kept,target);if !ok {rig_problem(inputs.problems,state.entity,.Follow,&config,.Solve);valid=false;continue}}
            binding.space_ready=true
        }
        desired:=mm.transform_compose(target,binding.offset)
        original:=playing_pose(state,.World)[binding.bone]
        if !config.position {desired.position=original.position}
        if !config.rotation {desired.rotation=original.rotation}
        if !config.scale {desired.scale=original.scale}
        parent:=playing_topology(state).parents[binding.bone]
        local,relative:=mm.transform_relative(mm.transform_interpolate(original,desired,weight),playing_pose(state,.World)[parent] if parent>=0 else root_transform)
        solved:=relative
        if solved {playing_pose(state,.Local)[binding.bone]=local;solved=lib.pose_world(playing_topology(state).parents[:],playing_pose(state,.Local),playing_pose(state,.World),root_transform)}
        binding.diagnostic.valid,binding.diagnostic.reached=solved,solved
        if !solved {rig_problem(inputs.problems,state.entity,.Follow,&config,.Solve)}
        valid &&=solved
    }
    return valid
}
