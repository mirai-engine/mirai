package anim

import "core:mem"
import "mirai:core"
import "mirai:engine/volume"
import erender "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import lib "mirai:std/anim"
import mm "mirai:std/math"

POSE_CONSTRAINTS :: 256

@(component,replicated,description="Attaches this entity to a named bone or socket in another entity's skeleton, with an additional local offset; it can blend between them and hold on another bone through a span.")
Bone_Attachment :: struct {
    rig:core.Entity,
    socket:[64]u8 `mirai:"text,names=socket"`,
    offset:mm.Transform,
    enabled:bool,
    bone:Bone_Ref `mirai:"optional"`,
    blend:f32 `mirai:"optional,min=0,max=0.2,unit=s"`, // a change of its socket, bone or offset, and the end of follow_span, blend over it from where it was; 0 cuts
    follow_span:[64]u8 `mirai:"text,optional,names=span"`, // while an action of the rig is inside a span of this name, it holds on follow_bone where it was when the span began (a scabbard on the hip)
    follow_bone:Bone_Ref `mirai:"optional"`,
}
BONE_ATTACHMENT_DEFAULT :: Bone_Attachment{offset=mm.TRANSFORM_IDENTITY,enabled=true}

// The modifiers of the pose of a .character, applied in this order after it samples: IK and look
// toward their targets, limits, grounding, the rigs and the curves of faces.
Pose_Profile :: struct {
    ik:[]IK_Constraint,
    look:[]Look_Constraint,
    limits:[]Rotation_Constraint,
    grounding:Foot_Grounding,
    twist:[]Twist_Constraint,
    dynamics:[]Bone_Dynamics,
    dynamics_colliders:[]Bone_Dynamics_Collider,
    multi_ik:[]Multi_IK_Constraint,
    spline_ik:[]Spline_IK_Constraint,
    correctives:[]Pose_Corrective,
    follow:[]Follow_Constraint,
    curve_poses:[]Curve_Pose,
}

pose_profile_check :: proc(profile:Pose_Profile) -> bool {
    if len(profile.ik)>POSE_CONSTRAINTS || len(profile.look)>POSE_CONSTRAINTS || len(profile.limits)>POSE_CONSTRAINTS {return false}
    for &value in profile.ik {
        if !profile_bone(value.root) || !profile_bone(value.joint) || !profile_bone(value.end) || !spatial_target_valid(spatial_compile(&value.target),false) || !profile_vector(value.pole) || !profile_weight(value.weight) {return false}
        if !finite(value.reach.soft_distance) || value.reach.soft_distance<0 || !finite(value.reach.max_stretch) || value.reach.max_stretch<0 {return false}
    }
    for &value in profile.look {
        if !profile_bone(value.bone) || !spatial_target_valid(spatial_compile(&value.target),false) || !profile_vector(value.forward) || !profile_vector(value.offset) || !finite(value.max_angle) || value.max_angle<0 || !profile_weight(value.weight) {return false}
        if value.use_up {_,ok:=lib.aim_at(1,value.forward,{0,0,-1},value.up,value.world_up,value.max_angle);if !ok {return false}}
    }
    for value in profile.limits {
        if !profile_bone(value.bone) || !profile_vector(value.axis) || !finite(value.max_swing) || !finite(value.min_twist) || !finite(value.max_twist) || value.min_twist>value.max_twist || !profile_weight(value.weight) {return false}
        if !profile_rotation(value.reference) {return false}
    }
    if value:=profile.grounding;len(value.legs)>0 {
        if !grounding_config_valid(value) || !profile_bone(value.body) {return false}
        for leg in value.legs {if !profile_bone(leg.hip) || !profile_bone(leg.knee) || !profile_bone(leg.foot) || !profile_bone(leg.contact_bone) {return false}}
    }
    return rig_profiles_check(profile) && curve_poses_check(profile)
}
@(private) profile_bone :: proc(value:Bone_Ref) -> bool {_,ok:=bone_ref_hash(value);return ok}
@(private) profile_weight :: proc "contextless" (value:f32) -> bool {return finite(value) && value>=0 && value<=1}
@(private) profile_vector :: proc "contextless" (value:mm.Vec3) -> bool {for number in value {if !finite(number) {return false}};return true}
@(private) profile_rotation :: proc "contextless" (value:mm.Quat) -> bool {return abs(value.x*value.x+value.y*value.y+value.z*value.z+value.w*value.w-1)<1e-3}

Modifier_Kind :: enum u8 {IK,Look,Grounding,Limit,Twist,Bone_Dynamics,Multi_IK,Spline_IK,Corrective,Follow}
MODIFIER_TARGETED :: bit_set[Modifier_Kind]{.IK,.Look,.Multi_IK,.Spline_IK,.Follow}

@(storage)
Modifier_Runtime :: struct {
    rigs:[dynamic]Modifier_Rig,
    controls:core.Pool(Modifier_Control_State),
    overrides:core.Pool(Modifier_Request),
    ik_states:core.Pool(IK_Binding),
    look_states:core.Pool(Look_Binding),
    limit_states:core.Pool(Limit_Binding),
    attachments:core.Pool(Attachment_Binding),
    grounding:core.Pool(Grounding_Binding),
    twist_states:core.Pool(Twist_Binding),
    dynamics_states:core.Pool(Dynamics_Binding),
    multi_states:core.Pool(Multi_IK_Binding),
    spline_states:core.Pool(Spline_IK_Binding),
    corrective_states:core.Pool(Corrective_Binding),
    corrective_order:core.Pool(u16),
    follow_states:core.Pool(Follow_Binding),
    curve_pose_states:core.Pool(Curve_Binding),
    collider_bones:core.Pool(i32),
    nodes:core.Pool(Dynamics_Node),
    followers:core.Pool(i32),
    backup:[dynamic]mm.Transform, // local pose while solving one Multi IK

    rows:[dynamic]i32,
    curve_full:[dynamic]lib.Pose_Accumulator,
    inputs:[8]u64 `mirai:"transient"`, // table and asset stamps used for binding
    time:f64,
    request_error:Modifier_Request_Error,
    request_error_rig:core.Entity,
}

Modifier_Rig :: struct {
    entity:core.Entity,
    asset:base.Asset_Id,
    revision:u64,
    character:i32,
    first:[len(Modifier_Kind)+1]u16,
    corrective_order_count:u16,
    dynamics_colliders:Dynamics_Colliders,
    groups:Modifier_Groups,
}

Modifier_Groups :: struct {
    controls,overrides,ik_states,look_states,limit_states,attachments,grounding:int,
    twist_states,dynamics_states,multi_states,spline_states,corrective_states:int,
    corrective_order,follow_states,curve_pose_states,collider_bones:int,
}

// Borrowed until the next change of rig bindings.
Modifier_View :: struct {
    using row:^Modifier_Rig,
    controls:[]Modifier_Control_State,
    overrides:[]Modifier_Request,
    ik_states:[]IK_Binding,
    look_states:[]Look_Binding,
    limit_states:[]Limit_Binding,
    attachments:[]Attachment_Binding,
    grounding:[]Grounding_Binding,
    twist_states:[]Twist_Binding,
    dynamics_states:[]Dynamics_Binding,
    multi_states:[]Multi_IK_Binding,
    spline_states:[]Spline_IK_Binding,
    corrective_states:[]Corrective_Binding,
    corrective_order:[]u16,
    follow_states:[]Follow_Binding,
    curve_pose_states:[]Curve_Binding,
    collider_bones:[]i32,
}

modifier_runtime_free :: proc(runtime:^Modifier_Runtime) {
    core.value_free(runtime,type_info_of(Modifier_Runtime))
    runtime^={}
}

@(private)
modifier_rig_free :: proc(runtime:^Modifier_Runtime,rig:^Modifier_Rig) {
    for &state in core.pool_items(&runtime.dynamics_states,rig.groups.dynamics_states) {
        core.pool_resize(&runtime.nodes,&state.nodes,0)
        core.pool_resize(&runtime.followers,&state.followers,0)
    }
    core.pool_resize(&runtime.controls,&rig.groups.controls,0)
    core.pool_resize(&runtime.overrides,&rig.groups.overrides,0)
    core.pool_resize(&runtime.ik_states,&rig.groups.ik_states,0)
    core.pool_resize(&runtime.look_states,&rig.groups.look_states,0)
    core.pool_resize(&runtime.limit_states,&rig.groups.limit_states,0)
    core.pool_resize(&runtime.attachments,&rig.groups.attachments,0)
    core.pool_resize(&runtime.grounding,&rig.groups.grounding,0)
    core.pool_resize(&runtime.twist_states,&rig.groups.twist_states,0)
    core.pool_resize(&runtime.dynamics_states,&rig.groups.dynamics_states,0)
    core.pool_resize(&runtime.multi_states,&rig.groups.multi_states,0)
    core.pool_resize(&runtime.spline_states,&rig.groups.spline_states,0)
    core.pool_resize(&runtime.corrective_states,&rig.groups.corrective_states,0)
    core.pool_resize(&runtime.corrective_order,&rig.groups.corrective_order,0)
    core.pool_resize(&runtime.follow_states,&rig.groups.follow_states,0)
    core.pool_resize(&runtime.curve_pose_states,&rig.groups.curve_pose_states,0)
    core.pool_resize(&runtime.collider_bones,&rig.groups.collider_bones,0)
    rig^={}
}

@(private)
modifier_view :: proc(runtime:^Modifier_Runtime,rig:^Modifier_Rig) -> Modifier_View {
    if rig==nil {return {}}
    return {
        row=rig,
        controls=core.pool_items(&runtime.controls,rig.groups.controls),
        overrides=core.pool_items(&runtime.overrides,rig.groups.overrides),
        ik_states=core.pool_items(&runtime.ik_states,rig.groups.ik_states),
        look_states=core.pool_items(&runtime.look_states,rig.groups.look_states),
        limit_states=core.pool_items(&runtime.limit_states,rig.groups.limit_states),
        attachments=core.pool_items(&runtime.attachments,rig.groups.attachments),
        grounding=core.pool_items(&runtime.grounding,rig.groups.grounding),
        twist_states=core.pool_items(&runtime.twist_states,rig.groups.twist_states),
        dynamics_states=core.pool_items(&runtime.dynamics_states,rig.groups.dynamics_states),
        multi_states=core.pool_items(&runtime.multi_states,rig.groups.multi_states),
        spline_states=core.pool_items(&runtime.spline_states,rig.groups.spline_states),
        corrective_states=core.pool_items(&runtime.corrective_states,rig.groups.corrective_states),
        corrective_order=core.pool_items(&runtime.corrective_order,rig.groups.corrective_order),
        follow_states=core.pool_items(&runtime.follow_states,rig.groups.follow_states),
        curve_pose_states=core.pool_items(&runtime.curve_pose_states,rig.groups.curve_pose_states),
        collider_bones=core.pool_items(&runtime.collider_bones,rig.groups.collider_bones),
    }
}

modifier_rig :: proc(runtime:core.Ref(Modifier_Runtime),entity:core.Entity) -> Modifier_View {
    return modifier_view(runtime.ptr,modifier_row(runtime,entity))
}

@(private)
modifier_row :: proc(runtime:core.Ref(Modifier_Runtime),entity:core.Entity) -> ^Modifier_Rig {
    if runtime.ptr==nil {return nil}
    index:=core.entity_index(entity)
    if index>=len(runtime.rows) || runtime.rows[index]<=0 {return nil}
    row:=int(runtime.rows[index])-1
    if row>=len(runtime.rigs) {return nil}
    rig:=&runtime.rigs[row]
    return rig if rig.entity==entity else nil
}

@(private)
modifier_rig_add :: proc(runtime:^Modifier_Runtime,entity:core.Entity) -> ^Modifier_Rig {
    if rig:=modifier_row(core.ref(runtime),entity);rig!=nil {return rig}
    index:=core.entity_index(entity)
    if index>=len(runtime.rows) && !program_array_resize(&runtime.rows,index+1) {return nil}
    if append(&runtime.rigs,Modifier_Rig{entity=entity})!=1 {return nil}
    runtime.rows[index]=i32(len(runtime.rigs))
    return &runtime.rigs[len(runtime.rigs)-1]
}

@(private)
modifier_rig_remove :: proc(runtime:^Modifier_Runtime,row:int) {
    rig:=&runtime.rigs[row]
    index:=core.entity_index(rig.entity)
    if runtime.rows[index]==i32(row+1) {runtime.rows[index]=0}
    modifier_rig_free(runtime,rig)
    unordered_remove(&runtime.rigs,row)
    if row<len(runtime.rigs) {runtime.rows[core.entity_index(rig.entity)]=i32(row+1)}
}

@(private)
modifier_pose :: proc(rig:Modifier_View,characters:^Character_Assets) -> ^Pose_Profile {
    if rig.row==nil || characters==nil || rig.character<=0 ||
        int(rig.character)>len(characters.contents) {return nil}
    content:=&characters.contents[rig.character-1]
    if content.valid && content.id==rig.asset && content.revision==rig.revision {
        return &content.set.pose
    }
    return nil
}

@(private)
modifier_rig_prepare :: proc(runtime:^Modifier_Runtime,rig:^Modifier_Rig,pose:Pose_Profile,
    id:base.Asset_Id,revision:u64,character:i32) -> bool {
    next:=Modifier_Rig{entity=rig.entity,asset=id,revision=revision,character=character}
    defer modifier_rig_free(runtime,&next)
    groups:=&next.groups
    count,capacity:=0,0
    for kind in Modifier_Kind {
        next.first[int(kind)]=u16(count)
        n:=modifier_count(pose,kind)
        count+=n
        #partial switch kind {
        case .Multi_IK: for &op in pose.multi_ik {capacity+=len(op.effectors)}
        case .Spline_IK: capacity+=len(SPLINE_CONTROLS)*n
        case: capacity+=n
        }
    }
    next.first[len(Modifier_Kind)]=u16(count)
    if !core.pool_resize(&runtime.controls,&groups.controls,count) ||
        !core.pool_resize(&runtime.overrides,&groups.overrides,capacity) ||
        !core.pool_resize(&runtime.ik_states,&groups.ik_states,len(pose.ik)) ||
        !core.pool_resize(&runtime.look_states,&groups.look_states,len(pose.look)) ||
        !core.pool_resize(&runtime.limit_states,&groups.limit_states,len(pose.limits)) ||
        !core.pool_resize(&runtime.grounding,&groups.grounding,modifier_count(pose,.Grounding)) ||
        !core.pool_resize(&runtime.twist_states,&groups.twist_states,len(pose.twist)) ||
        !core.pool_resize(&runtime.dynamics_states,&groups.dynamics_states,len(pose.dynamics)) ||
        !core.pool_resize(&runtime.multi_states,&groups.multi_states,len(pose.multi_ik)) ||
        !core.pool_resize(&runtime.spline_states,&groups.spline_states,len(pose.spline_ik)) ||
        !core.pool_resize(&runtime.corrective_states,&groups.corrective_states,len(pose.correctives)) ||
        !core.pool_resize(&runtime.corrective_order,&groups.corrective_order,len(pose.correctives)) ||
        !core.pool_resize(&runtime.follow_states,&groups.follow_states,len(pose.follow)) ||
        !core.pool_resize(&runtime.curve_pose_states,&groups.curve_pose_states,len(pose.curve_poses)) ||
        !core.pool_resize(&runtime.collider_bones,&groups.collider_bones,len(pose.dynamics_colliders)) {return false}
    modifier_controls_prepare(modifier_view(runtime,&next),modifier_view(runtime,rig),pose)
    next.groups.attachments,rig.groups.attachments=rig.groups.attachments,0
    modifier_rig_free(runtime,rig)
    rig^=next
    next={}
    return true
}

// Keep the bindings and restart the solvers and controls at their authored values.
@(private)
modifiers_start :: proc(runtime:^Modifier_Runtime,characters:^Character_Assets) {
    runtime.time,runtime.request_error,runtime.request_error_rig=0,.None,core.NONE
    for &row in runtime.rigs {
        rig:=modifier_view(runtime,&row)
        lod_restart(rig)
        for &binding in rig.grounding {binding.record.gait={}}
        for &a in rig.attachments {
            a.following,a.placed_ok,a.blend=false,false,0
            a.draw_previous,a.draw_current={},{}
        }
        mem.zero_slice(rig.overrides[:])
        if pose:=modifier_pose(rig,characters);pose!=nil {
            modifier_controls_prepare(rig,{},pose^)
        }
    }
}

modifier_prepare :: proc(runtime:^Modifier_Runtime,animations:^core.Table(Animation,$A),
    attachments:^core.Table(Bone_Attachment,$B),sockets:^core.Table(Attachment_Socket,$C),
    characters:^Character_Assets,
    skeletons:^Skeleton_Assets,playback:^Playback,loaded:^host.Assets,allocator:mem.Allocator,
    problems:^core.Problems) -> bool {
    if loaded==nil {return false}
    context.allocator=allocator
    revision:=assets_stamp(loaded)
    headers:=[8]u64{core.layout(animations),core.version(animations),revision,
        core.layout(attachments),core.version(attachments),playback.rigs_stamp,
        core.layout(sockets) if sockets!=nil else 0,core.version(sockets) if sockets!=nil else 0}
    if runtime.inputs==headers {return true}
    pending:=false
    if runtime.inputs[0]!=headers[0] || runtime.inputs[1]!=headers[1] || runtime.inputs[2]!=headers[2] {
        if characters==nil {return false}
        for row in 0..<core.count(animations) {
            entity:=core.entity_at(animations,row)
            id:=animation_character(loaded,core.at(animations,row))
            if id=={} {continue}
            rig:=modifier_row(core.ref(runtime),entity)
            hint:=rig.character if rig!=nil else 0
            content:=character_content(characters,loaded,allocator,id,&hint)
            if content==nil {
                error:=content_error(characters.contents[:],id)
                if hint==0 || error==.Out_Of_Memory {
                    memory_problem(problems,entity,"its .character modifiers");return false
                }
                if error==.Not_Here {pending=true;continue}
                asset_problem(problems,entity,loaded,"animation.character","Animation.asset",id,error)
                if rig!=nil && rig.asset!={} && !modifier_rig_prepare(runtime,rig,{},{},0,0) {return false}
                continue
            }
            if rig!=nil && rig.asset==id && rig.revision==content.revision {continue}
            pose:=content.set.pose
            if !has_modifiers(pose) {
                if rig!=nil && rig.asset!={} && !modifier_rig_prepare(runtime,rig,{},{},0,0) {return false}
                continue
            }
            if rig==nil {
                rig=modifier_rig_add(runtime,entity)
                if rig==nil {memory_problem(problems,entity,"its .character modifiers");return false}
            }
            if rig!=nil && !modifier_rig_prepare(runtime,rig,pose,id,content.revision,hint) {
                memory_problem(problems,entity,"its .character modifiers");return false
            }
        }
        for &rig in runtime.rigs {
            value,found:=core.get(animations,rig.entity)
            if rig.asset!={} && (!found || animation_character(loaded,value)=={}) {
                if !modifier_rig_prepare(runtime,&rig,{},{},0,0) {return false}
            }
        }
    }
    if runtime.inputs[2]!=headers[2] || runtime.inputs[3]!=headers[3] ||
        runtime.inputs[4]!=headers[4] || runtime.inputs[5]!=headers[5] ||
        runtime.inputs[6]!=headers[6] || runtime.inputs[7]!=headers[7] {
        if !modifier_attachments_prepare(runtime,attachments,sockets,skeletons,playback,loaded,
            allocator,problems) {
            memory_problem(problems,core.NONE,"the bone attachments")
            return false
        }
    }
    #reverse for &rig,row in runtime.rigs {
        if rig.asset=={} && rig.groups.attachments==0 {modifier_rig_remove(runtime,row)}
    }
    runtime.inputs=headers
    if pending {runtime.inputs[2]=0}
    return true
}

@(private)
grounding_weight :: proc(rig:Modifier_View,now:f64) -> (f32,bool) {
    weight,enabled:=modifier_weight(&modifier_states(rig,.Grounding)[0],now)
    support:=modifier_alpha(&rig.grounding[0].support,now)
    return weight*support,enabled && support>0
}

modifier_grounding :: proc(runtime:core.Ref(Modifier_Runtime),rig:Modifier_View,profile:Foot_Grounding) -> Foot_Grounding {
    config:=profile
    if runtime.ptr==nil || rig.row==nil || len(modifier_states(rig,.Grounding))==0 {return config}
    config.weight,config.enabled=grounding_weight(rig,runtime.time)
    if override:=modifier_override(rig,.Grounding,0);override!=nil {
        config.global_contact=override.weight
    }
    return config
}

modifier_profile :: proc(runtime:core.Ref(Modifier_Runtime),characters:core.Ref(Character_Assets),entity:core.Entity) -> ^Pose_Profile {
    return modifier_pose(modifier_rig(runtime,entity),characters.ptr)
}

@(private)
has_modifiers :: proc(pose:Pose_Profile) -> bool {
    return len(pose.ik)+len(pose.look)+len(pose.limits)+len(pose.grounding.legs)+
        len(pose.twist)+len(pose.dynamics)+len(pose.multi_ik)+
        len(pose.spline_ik)+len(pose.correctives)+len(pose.follow)+len(pose.curve_poses)>0
}

@(step="fixed",loops="game editor",stage="apply",stale="Attachment_Socket")
animation_prepare :: proc(animations:^core.Table(Animation,.Read),
    attachments:^core.Table(Bone_Attachment,.Read),sockets:^core.Table(Attachment_Socket,.Read),meshes:^core.Table(erender.Mesh_Renderer,.Read),
    sources:^core.Table(Pose_Source,.Read),runtime:^Modifier_Runtime,playback:^Playback,
    characters:^Character_Assets,skeletons:^Skeleton_Assets,app:^host.App,problems:^core.Problems) {
    playback.prepared=false
    if app.assets==nil {return}
    if !rigs_update(playback,meshes,sources,app.assets,attachments) {
        memory_problem(problems,core.NONE,"the list of rigs, so nothing is animated in this tick")
        return
    }
    playback.prepared=modifier_prepare(runtime,animations,attachments,sockets,characters,skeletons,playback,
        app.assets,app.allocator,problems)
}

@(params)
Animation_Sample_Tables :: struct {
    animations:^core.Table(Animation,.Read),
    synced:^core.Table(Synced_Rig,.Read),
    attachments:^core.Table(Bone_Attachment,.Read),
    progress:^core.Table(Animation_Progress,.Read),
    saved_actions:^core.Table(Action_Progress),
    played:^core.Table(Animation_Played),
    transforms:^core.Table(core.Transform),
    parents:^core.Table(core.Parent,.Read),
    hierarchy:core.Ref(core.Hierarchy),
    names:^core.Table(core.Name,.Read),
    targets:^core.Table(Animation_Target,.Read),
    remotes:^core.Table(core.Remote,.Read),
    paces:^core.Table(core.Own_Pace,.Read),
}

@(params)
Animation_Sample_Runtime :: struct {
    requests:^Animation_Requests,
    events:^Animation_Events,
    modifiers:^Modifier_Runtime,
    playback:^Playback,
    characters:^Character_Assets,
    skeletons:^Skeleton_Assets,
    actions:^Action_Runtime,
    motion:^Motion_Runtime,
    content_sources:^Source_Assets,
}

@(params)
Animation_Lod_Outputs :: struct {
    clips:^core.Table(Clip_Played),
    sockets:^core.Table(Attachment_Socket),
    shown:^core.Table(core.Pose_Target,.Read), // how far behind the replicas are
    fields:core.Ref(Field_Playback),
    zone_sets:^core.Table(Hit_Zone_Set,.Read),
}

@(params)
Animation_Sample_Lod :: struct {
    budget:Animation_Budget_Config,
    sources:core.Ref(scene.Simulation_Sources),
    outputs:Animation_Lod_Outputs,
    reads:^core.Table(Pose_Read,.Read),
    drivers:^core.Table(Camera_Bone_Driver,.Read),
    eyes:^core.Table(Viewmodel_Eye,.Read),
}

@(step="fixed",loops="game editor",stage="simulate")
animation_sample :: proc(
    tables:Animation_Sample_Tables,run:Animation_Sample_Runtime,lod:Animation_Sample_Lod,
    app:^host.App,time:core.Time,frame:core.Frame_Time,clock:core.Clock,problems:^core.Problems,
) {
    playback:=run.playback
    if !playback.prepared {playback.frame+=1;return}
    // A socket requested since preparation must already carry the prop on its first sample.
    if attaches_take(lod.outputs.sockets,run.requests,tables.attachments,tables.remotes,tables.hierarchy,time.playing,problems) {
        run.modifiers.inputs[7]=max(u64)
        playback.prepared=modifier_prepare(run.modifiers,tables.animations,tables.attachments,lod.outputs.sockets,
            run.characters,run.skeletons,playback,app.assets,app.allocator,problems)
        if !playback.prepared {playback.frame+=1;return}
    }
    modifier_take(run.modifiers,core.ref(run.characters),run.requests,problems,0)
    lod_decide(playback,run.modifiers,core.ref(run.motion),lod,tables.transforms,tables.parents,time,lod_presented(app),problems)
    animation_tick(tables.animations,tables.transforms,tables.parents,tables.hierarchy,tables.names,
        run.requests,run.events,tables.targets,playback,app,time,frame,run.skeletons,problems,
        run.characters,run.actions,run.motion,run.content_sources,tables.remotes,tables.played,
        tables.paces,clock,lod.budget,tables.progress,tables.saved_actions,tables.synced,lod.outputs.clips,lod.outputs.shown)
}

// In the snapshot of a save, which owns only the tables of this library: it reads Playback and
// writes Animation_Progress alone.
playback_save_prepare :: proc(playback:^Playback,world:core.World_Ref) -> bool {
    if playback.previewed {return true}
    progress:=core.world_table_of(world,Animation_Progress)
    animations:=core.world_table_of(world,Animation)
    return progress==nil || animations==nil || progress_write(progress,animations,playback)
}

// Where each clip is, for a saved game; an entity that lost its Animation loses it.
@(private)
progress_write :: proc(progress:^core.Table(Animation_Progress),animations:^core.Table(Animation,$A),playback:^Playback) -> bool {
    for row in 0..<core.count(progress) {
        if e:=core.entity_at(progress,row);!core.has(animations,e) {core.remove(progress,e)}
    }
    for row in 0..<core.count(animations) {
        e:=core.entity_at(animations,row)
        now,ok:=animation_progress_now(core.ref(playback),e)
        if !ok {continue}
        if at:=core.row_of(progress,e);at<0 {
            if !core.add(progress,e,now) {return false}
        } else if core.at(progress,at)!=now {
            core.edit_at(progress,at)^=now
        }
    }
    return true
}

// The modifiers of the rigs the tick posed (IK, look, grounding, dynamics), and their World poses
// in Rig_Poses. Between animation_sample and this step, ordered steps edit the local poses the
// clips gave (rig_local_pose); between this step and animation_place, the world poses the
// modifiers finished (rig_world_set): a ragdoll, a procedural reaction.
@(step="fixed",loops="game editor",stage="react",after="animation_sample animation_fields")
animation_constraints :: proc(transforms:^core.Table(core.Transform),parents:^core.Table(core.Parent,.Read),worlds:^core.Table(core.World_Transform,.Read),requests:^Animation_Requests,runtime:^Modifier_Runtime,playback:^Playback,poses:^Rig_Poses,world:core.World_Read,queries:core.Ref(core.World_Queries),time:core.Time,problems:^core.Problems,motion:^Motion_Runtime,characters:core.Ref(Character_Assets),verticals:^core.Table(core.Vertical,.Read),paces:^core.Table(core.Own_Pace,.Read),clock:core.Clock,zones:volume.Where,winds:^core.Table(volume.Wind,.Read)) {
    if !playback.prepared {return}
    modifier_take(runtime,characters,requests,problems,time.dt)
    animation_constrain(playback,finish_inputs(transforms,parents,worlds,runtime,poses,world,queries,time,problems,motion,characters,verticals,paces,clock,nil,zones,winds,nil))
}

// Takes the finished poses where they go: the entities of Bone_Attachments to their bones, the
// bound entities to their transforms and the sockets to Rig_Poses; then finishes the rigs that
// follow another or are attached to one, after it.
@(step="fixed",loops="game editor",stage="react",after="animation_constraints")
animation_place :: proc(transforms:^core.Table(core.Transform),parents:^core.Table(core.Parent,.Read),worlds:^core.Table(core.World_Transform,.Read),runtime:^Modifier_Runtime,playback:^Playback,poses:^Rig_Poses,world:core.World_Read,queries:core.Ref(core.World_Queries),time:core.Time,problems:^core.Problems,motion:^Motion_Runtime,characters:core.Ref(Character_Assets),verticals:^core.Table(core.Vertical,.Read),paces:^core.Table(core.Own_Pace,.Read),clock:core.Clock,places:^core.Places,zones:volume.Where,winds:^core.Table(volume.Wind,.Read),actions:core.Ref(Action_Runtime)) {
    if !playback.prepared || poses==nil {return}
    animation_place_poses(playback,finish_inputs(transforms,parents,worlds,runtime,poses,world,queries,time,problems,motion,characters,verticals,paces,clock,places,zones,winds,actions.ptr))
}

@(private)
finish_inputs :: proc(transforms:^core.Table(core.Transform),parents:^core.Table(core.Parent,.Read),worlds:^core.Table(core.World_Transform,.Read),runtime:^Modifier_Runtime,poses:^Rig_Poses,world:core.World_Read,queries:core.Ref(core.World_Queries),time:core.Time,problems:^core.Problems,motion:^Motion_Runtime,characters:core.Ref(Character_Assets),verticals:^core.Table(core.Vertical,.Read),paces:^core.Table(core.Own_Pace,.Read),clock:core.Clock,places:^core.Places,zones:volume.Where,winds:^core.Table(volume.Wind,.Read),actions:^Action_Runtime) -> Finish_Inputs {
    query:=core.world_query_read(world,queries)
    return {
        inputs={worlds=worlds,problems=problems,dynamics={winds,zones,query,time.seconds}},
        runtime=runtime,transforms=transforms,parents=parents,dt=time.dt,
        ground={query,core.read(transforms),parents,problems,verticals},
        motion=motion,characters=characters,paces=paces,clock=clock,places=places,poses=poses,actions=actions,
    }
}
