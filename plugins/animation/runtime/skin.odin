package anim

import "core:math"
import "core:math/linalg"
import "core:mem"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"
import lib "mirai:std/anim"
import mm "mirai:std/math"
import "base:runtime"
import "mirai:std/jobs"

// What the renderer deforms a mesh with: the joints and influences of its
// skin and its morph targets, for the vertices of every level. A mesh with
// targets and without a skin is posed by one joint.
Skin_Rig :: struct {
    id:base.Asset_Id,
    stamp:[2]i64,
    checked,revision:u64,
    skeleton:base.Asset_Id,
    joints:[]asset.Rig_Joint,
    reach:f32, // maximum distance of the bind box from any joint in bone space
    influences:[]erender.Skin_Influence,
    morphs:[]asset.Morph_Target,
    morph:erender.Morph_Data,
}
// A bone of the skeleton of this skinned mesh, with every bone under it, is a
// part in layers of its own: a camera that does not draw them, or that leaves
// them out of the body of its own player (render.Camera.own_hidden), draws the
// part collapsed into the bone, as a scale of zero on it would. Shadows,
// reflections and every other view draw it whole.
@(component,description="Puts a bone of this skinned mesh, with the bones under it, in layers that a camera can leave out, as the head of its own body seen from its eyes.")
Skin_Part :: struct {
    bone:Bone_Ref,
    layers:u32, // the part is in these instead of those of the mesh; 0: no part
}

Skin_Instance :: struct {
    pose:core.Entity,
    rig:u32,
    revision:u64,
    source:erender.Mesh_Handle, // the shared source mesh
    pose_handle:erender.Pose_Handle, // live Pose_Slot on the GPU (shared with post-skin deformers)
    bound:u64,
    world:[]mm.Transform,
    palette:[]mm.Mat4,
    morph_weights:[]f32,       // those the renderer has
    morph_version:u64,           // 1: the weights of the mesh; Morph_Playing.changed+2 of its composed weights; 0: none
    seen:u64,
    pose_version:u64,                 // Playing.changed+1 of the pose the palette was made of; 0: none
    alpha:f32,
    morph_alpha:f32,
    morph_dirty:bool,
    drawn,basis:mm.Transform,  // of the mesh and its rig, relative to the drawing anchor
    anchor:mm.Vec3,
    valid,reset:bool,
    copied:bool, // pose_handle acquired: a rig stays unposed until its palette leaves the bind pose
    part:int,                  // 1 + the bone of its Skin_Part; 0: none
    part_layers:u32,
    in_part:[]bool,            // by joint of the rig: it hangs from the bone of the part
    part_palette:[]mm.Mat4,    // the palette with the part collapsed into its bone
    shown:[erender.MATERIAL_VALUES_CAPACITY]Material_Shown, // the material values its rig's curves gave it
    shown_count:u8,
}

Skin_Update :: struct {slot:int,drawn,basis:mm.Transform,anchor:mm.Vec3,pose_version:u64,alpha:f32}
Skin_Draw :: struct {work,slot:int}
// One budget slot per root rig, shared by every skinned mesh following its pose.
Skin_Rig_Budget :: struct {
    seen,work_frame:u64,
    candidate:i32,
    measured:core.Entity,
    length,scale:f32,
}

// The rigs of the meshes the application loaded, by asset: one per
// application, which every world reads.
@(storage,life="host")
Skin_Runtime :: struct {
    allocator:mem.Allocator,
    rigs:[dynamic]Skin_Rig,
    rig_rows:map[base.Asset_Id]u32,
    materials:[dynamic]Material_Curves, // of the libraries the rigs play, up to MATERIAL_LIBRARIES
    uses:u64,                           // calls of animation_skin, which Material_Curves.used counts by
}

// The meshes a world deforms on the GPU, by entity: each world keeps its own.
@(storage,life="world_host")
Skin_Instances :: struct {
    allocator:mem.Allocator,
    instances:core.Entity_Map(Skin_Instance),
    work:[dynamic]Pose_Palette_Work,
    updates:[dynamic]Skin_Update,
    draws:[dynamic]Skin_Draw,
    candidates:[dynamic]Budget_Candidate,
    rig_groups:core.Entity_Map(Skin_Rig_Budget),
    workspace:Palette_Workspace,
    frame,pose_restore,morph_restore:u64,
}

// The pose of the skeleton an entity shows in the frame, in the world: the one
// its skinned mesh is drawn with in it, between the poses of two ticks, or else
// the pose of its rig, or of the rig its Pose_Source follows, at the last tick.
// Index 0 is the entity of the pose and bone i of its skeleton is at i+1;
// parents in the same order, -1 for none. tick is 0 when the pose is drawn
// interpolated between ticks (or has never finished a tick), else the playback
// tick of the uninterpolated pose. Memory of the animation, valid in the frame.
// ok false without a pose.
animation_shown_pose :: proc(playback:core.Ref(Playback),instances:core.Ref(Skin_Instances),skins:^core.Table(Pose_Source,.Read),e:core.Entity) -> (world:[]mm.Transform,parents:[]i32,tick:u64,ok:bool) {
    rig:=e
    if skins!=nil {
        if source,follows:=core.get(skins,e);follows {rig=source.rig}
    }
    pose:=constraint_playing(playback,rig)
    if pose==nil || !pose.pose_ready {return}
    world,parents=playing_pose(pose,.World),playing_topology(pose).parents[:]
    tick=pose.finished
    if instances.ptr!=nil {
        drawn:=core.entity_map_get(&instances.ptr.instances,e)
        if drawn!=nil && drawn.copied && !drawn.reset && drawn.seen==instances.ptr.frame && drawn.pose==rig && len(drawn.world)==pose.pose_count {
            world=drawn.world
            tick=0
        }
    }
    return world,parents,tick,len(world)>1 && len(world)==len(parents)
}

// Ends what an instance holds; taking it out of the map is the caller's.
@(private)
skin_instance_free :: proc(renderer:^erender.Renderer,poses:^erender.Posed_Meshes,entity:core.Entity,instance:^Skin_Instance) {
    if instance.copied {erender.posed_release_skin(poses,renderer,entity,instance.pose_handle)}
    delete(instance.world);delete(instance.palette);delete(instance.morph_weights)
    delete(instance.in_part);delete(instance.part_palette)
    // What its entity shows stays its own until the curves stop giving it.
    shown:=instance.shown
    count:=instance.shown_count
    instance^={}
    instance.shown=shown
    instance.shown_count=count
}

// Acquires or attaches skinning onto the entity's Pose_Slot.
@(private)
skin_copy :: proc(renderer:^erender.Renderer,poses:^erender.Posed_Meshes,instance:^Skin_Instance,rig:^Skin_Rig,problems:^core.Problems,entity:core.Entity) -> bool {
    pose,created:=erender.posed_acquire_skin(poses,renderer,entity,instance.source,rig.influences,u32(len(instance.palette)),rig.morph,instance.part>0)
    if !created {
        core.report(problems,entity,"animation.skin_gpu","the renderer refused to deform the mesh of this entity: its skin does not match its vertices or names joints it does not have, or memory ran out; import the mesh again, or free memory")
        return false
    }
    instance.pose_handle,instance.copied,instance.reset=pose,true,true
    return true
}

// Whether a palette leaves every vertex where the bind puts it.
@(private)
palette_at_bind :: proc(palette:[]mm.Mat4) -> bool {
    for joint in palette {
        for column in 0..<4 {
            for row in 0..<4 {
                if abs(joint[row,column]-(1 if row==column else 0))>1e-5 {return false}
            }
        }
    }
    return true
}

@(private)
skin_rig_free :: proc(rig:^Skin_Rig) {
    delete(rig.joints);delete(rig.influences);delete(rig.morphs);delete(rig.morph.ranges);delete(rig.morph.deltas)
    rig.joints,rig.influences,rig.morphs,rig.morph=nil,nil,nil,{}
}

// The meshes a World deformed go with it when it is freed.
@(step="release")
animation_skin_release :: proc(state:^Skin_Instances,renderer:^erender.Renderer,poses:^erender.Posed_Meshes) {
    if state==nil {return}
    if state.allocator.procedure!=nil {context.allocator=state.allocator}
    for &instance,i in state.instances.values {skin_instance_free(renderer,poses,state.instances.entities[i],&instance)}
    core.entity_map_clear(&state.instances)
    core.entity_map_clear(&state.rig_groups)
}

// What the rigs hold in memory.
skin_runtime_free :: proc(state:^Skin_Runtime) {
    if state.allocator.procedure!=nil {context.allocator=state.allocator}
    for &rig in state.rigs {skin_rig_free(&rig)}
    for &library in state.materials {delete(library.curves)}
    delete(state.rigs);delete(state.rig_rows);delete(state.materials)
    state^={}
}

// What the instances of a world hold in memory. Their poses go with the
// World that showed them (animation_skin_release) or with the renderer.
skin_instances_free :: proc(state:^Skin_Instances) {
    if state.allocator.procedure!=nil {context.allocator=state.allocator}
    for &instance,i in state.instances.values {skin_instance_free(nil,nil,state.instances.entities[i],&instance)}
    core.entity_map_destroy(&state.instances)
    core.entity_map_destroy(&state.rig_groups)
    delete(state.work);delete(state.updates);delete(state.draws);delete(state.candidates);palette_workspace_free(&state.workspace)
    state^={}
}

// Root rig of a pose chain (Pose_Source leaders), so every skinned mesh of one character
// shares one animation-budget decision and never updates out of phase with its own body.
@(private)
skin_budget_root :: proc(playback:core.Ref(Playback),owner:core.Entity,synced:^core.Table(Synced_Rig,.Read)=nil) -> core.Entity {
    root:=owner
    for _ in 0..<8 {
        pose:=constraint_playing(playback,root)
        if pose==nil {break}
        leader:=pose.leader
        if leader==core.NONE {
            if at:=rig_find(playback.ptr,root);at>=0 {leader=playback.rigs[at].attachment}
        }
        if leader==core.NONE && synced!=nil {
            if sync,found:=core.get(synced,root);found && sync.enabled {leader=sync.master}
        }
        if leader==core.NONE || leader==root {break}
        root=leader
    }
    return root
}

@(private)
budget_policy_merge :: proc "contextless" (a,b:Animation_Budget) -> Animation_Budget {
    period:=b.period if a.period==0 else (a.period if b.period==0 else min(a.period,b.period))
    sig:=b.significance if !finite(b.significance) else (a.significance if !finite(a.significance) else max(a.significance,b.significance))
    return {period=period,significance=sig}
}

// Gives an instance the weights of the tick the frame shows, alpha of the way from those of the tick
// before: those of the mesh until its targets are composed. Weights that did not move in the last
// tick are its own at any alpha, so once shown they stay untouched until a tick moves them. True
// when they changed.
@(private)
skin_morph_weights :: proc(instance:^Skin_Instance,rig:^Skin_Rig,morphs:^Morph_Playback,entity:core.Entity,alpha:f32) -> (morphed:bool) {
    if len(instance.morph_weights)!=len(rig.morphs) {return}
    playing:=morph_playing(morphs,entity)
    composed:=playing!=nil && playing.mesh==rig.id && playing.revision==rig.revision && len(playing.current)==len(rig.morphs) && len(playing.previous)==len(rig.morphs)
    key:=playing.changed+2 if composed else 1
    still:=!composed || playing.changed!=morphs.frame
    sample:=1 if still else alpha
    if instance.morph_version==key && instance.morph_alpha==sample {return}
    for &target,t in rig.morphs {
        value:=mm.lerp(playing.previous[t],playing.current[t],sample) if composed else target.weight
        morphed ||= value!=instance.morph_weights[t]
        instance.morph_weights[t]=value
    }
    instance.morph_version,instance.morph_alpha=key,sample
    return
}

@(private)
skin_rig_find :: proc(cache:core.Ref(Skin_Runtime),mesh:base.Asset_Id) -> u32 {
    if index,found:=cache.rig_rows[mesh];found && int(index)<len(cache.rigs) &&
        cache.rigs[index].checked!=0 {return index}
    return max(u32)
}

// The rig of a mesh, read again when its file changes; max(u32) without
// memory for it. What makes it unreadable is a problem of entity e, which
// shows the mesh: a mesh made at runtime has no rig, nor does one the
// assets loaded without a skin or morphs, whose file is not read again.
@(private)
skin_rig_load :: proc(state:^Skin_Runtime,assets:^host.Assets,allocator:runtime.Allocator,id:base.Asset_Id,problems:^core.Problems,e:core.Entity)->u32 {
    if state.rig_rows==nil {state.rig_rows=make(map[base.Asset_Id]u32,allocator)}
    index,found:=state.rig_rows[id]
    if !found {
        index=u32(len(state.rigs))
        if _,error:=append(&state.rigs,Skin_Rig{id=id});error!=nil {memory_problem(problems,e,"the skin of its mesh");return max(u32)}
        if map_insert(&state.rig_rows,id,index)==nil {pop(&state.rigs);memory_problem(problems,e,"the skin of its mesh");return max(u32)}
    }
    rig:=&state.rigs[index]
    if rig.checked==assets_stamp(assets) {return index}
    record,exists:=asset.registry_find(&assets.registry,id)
    stamp:=[2]i64{}
    if exists {stamp={record.size,record.time}}
    if found && rig.checked!=0 && rig.stamp==stamp {rig.checked=assets_stamp(assets);return index}
    loaded:Skin_Rig
    error:=asset.Error.None if host.assets_mesh_generated(assets,id) else asset.Error.Not_Found
    if exists && !host.assets_mesh_rigged(assets,id) {
        error=.None
    } else if exists {loaded,error=skin_rig_read(assets,allocator,id)}
    if error==.Out_Of_Memory {rig.checked=0;memory_problem(problems,e,"the skin of its mesh");return max(u32)}
    asset_problem(problems,e,assets,"animation.skin_mesh","Mesh_Renderer.mesh",id,error)
    skin_rig_free(rig)
    rig.skeleton,rig.joints,rig.influences,rig.morphs,rig.morph=loaded.skeleton,loaded.joints,loaded.influences,loaded.morphs,loaded.morph
    rig.reach=0
    rig.stamp,rig.checked=stamp,assets_stamp(assets);rig.revision+=1
    return index
}

@(private)
skin_rig_read :: proc(assets:^host.Assets,allocator:runtime.Allocator,id:base.Asset_Id) -> (Skin_Rig,asset.Error) {
    file:asset.Asset
    if error:=host.assets_file(assets,id,asset.KIND_MESH,&file);error!=.None {return {},error}
    defer asset.asset_close(&file)
    view,error:=asset.mesh_view(&file,&assets.types)
    if error!=.None {return {},error}
    if (len(view.skin)==0 || len(view.joints)==0) && len(view.morphs)==0 {return {},.None}
    if !asset.mesh_check_indices(view) {return {},.Corrupt}
    vertices:=len(view.vertices)
    joints,joint_error:=make([]asset.Rig_Joint,len(view.joints),allocator)
    influences,influence_error:=make([]erender.Skin_Influence,vertices,allocator)
    rig:=Skin_Rig{skeleton=view.info.skeleton,joints=joints,influences=influences}
    if joint_error!=nil || influence_error!=nil || !morph_rig_read(&rig,view,allocator) {
        context.allocator=allocator
        skin_rig_free(&rig)
        return {},.Out_Of_Memory
    }
    copy(joints,view.joints)
    // The asset accepts roundoff in the affine row; the GPU palette requires it exactly.
    for &joint in joints {
        joint.inverse_bind[3,0],joint.inverse_bind[3,1],joint.inverse_bind[3,2]=0,0,0
        joint.inverse_bind[3,3]=1
    }
    // Those of every vertex of the mesh, of every level; without a skin its targets move it by one joint.
    if len(view.skin)>0 {copy(influences,view.skin)} else {for &influence in influences {influence.weights[0]=255}}
    return rig,.None
}

// Poses the meshes with a skin or morph targets on the GPU: a rig shows its
// own pose, a mesh with Pose_Source the pose of its rig, and a mesh with
// targets and no skin its weights alone, by one joint. The copy it poses is
// the mesh the renderer draws its entity with (erender.Posed_Meshes): placed,
// tinted, hidden and outlined as any mesh of an entity. The material values
// the "@field/Material_Live" curves of a rig move are the Material_Live of its
// meshes, which only this step of the render phase writes.
@(step="render",loops="game editor",before="render_sync")
animation_skin :: proc(
    meshes:^core.Table(erender.Mesh_Renderer,.Read),skins:^core.Table(Pose_Source,.Read),parents:^core.Table(core.Parent,.Read),
    worlds:^core.Table(core.World_Transform,.Read),lives:^core.Table(erender.Material_Live),
    hidden:^core.Table(erender.Hidden,.Read),elsewhere:^core.Table(erender.Drawn_Elsewhere,.Read),
    cache:^Skin_Runtime,state:^Skin_Instances,assets:^host.Assets,renderer:^erender.Renderer,poses:^erender.Posed_Meshes,job_system:^jobs.Job_System,allocator:runtime.Allocator,time:core.Time,frame:core.Frame_Time,playback:core.Ref(Playback),
    morphs:core.Ref(Morph_Playback),problems:^core.Problems,
    policies:^core.Table(Animation_Budget,.Read),budget:^Budget_Runtime,config:Animation_Budget_Config,parts:^core.Table(Skin_Part,.Read),
    sources:core.Ref(Source_Assets),view:core.Ref(core.View),app:^host.App,draws:core.Ref(erender.Draw_Transforms),rig_poses:core.Ref(Rig_Poses),
    synced:^core.Table(Synced_Rig,.Read),locals:^core.Table(core.Transform,.Read),
    cameras:^core.Table(erender.Camera,.Read),offsets:^core.Table(erender.Draw_Offset,.Read),
    views:Skin_Views,
) {
    if state==nil || renderer==nil || assets==nil {return}
    context.allocator=allocator
    zone:=host.profile_part(app,"animation.mesh.prepare")
    defer {base.profile_end(zone)}
    state.allocator,cache.allocator=allocator,allocator
    state.frame+=1
    cache.uses+=1
    rigs:=playback.ptr.rigs[:] if playback.ptr!=nil else nil
    morphing:=morphs.ptr.states[:] if morphs.ptr!=nil else nil
    posed:=len(rigs)+core.count(skins)
    capacity:=posed+len(morphing)
    if reserve(&state.work,capacity)!=nil || reserve(&state.updates,capacity)!=nil || reserve(&state.draws,capacity)!=nil || reserve(&state.candidates,capacity)!=nil {memory_problem(problems,core.NONE,"the skinned meshes of the world, so none is drawn in this frame");return}
    clear(&state.work);clear(&state.updates);clear(&state.draws);clear(&state.candidates)
    alpha:=mm.saturate(frame.alpha)
    pose_restore:=playback.ptr.restore if playback.ptr!=nil else 0
    morph_restore:=morphs.ptr.restore if morphs.ptr!=nil else 0
    if state.pose_restore!=pose_restore || state.morph_restore!=morph_restore {
        for &instance in state.instances.values {
            instance.reset=true
            instance.morph_version=0
        }
        state.pose_restore,state.morph_restore=pose_restore,morph_restore
    }
    visibility:Skin_Visibility
    if time.playing && posed>0 {
        visibility=skin_visibility(view.ptr,app,renderer,cameras,worlds,views)
    }
    for row in 0..<capacity {
        rigid:=row>=posed
        entity,owner:core.Entity
        switch {
        case row<len(rigs): entity=rigs[row].entity;owner=entity
        case !rigid:
            entity=core.entity_at(skins,row-len(rigs));owner=core.at(skins,row-len(rigs)).rig
            // A mesh of another skeleton than its rig's is a rig that follows it, drawn above.
            if playback.ptr!=nil && rig_find(playback.ptr,entity)>=0 {continue}
        case: entity=morphing[row-posed].entity
        }
        static,has_mesh:=core.get(meshes,entity)
        if !has_mesh {continue}
        pose:^Playing
        if !rigid {
            pose=constraint_playing(playback,owner)
            if pose==nil || !pose.pose_ready {continue}
        }
        if static.mesh=={} || core.has(elsewhere,entity) || erender.is_hidden(hidden,parents,entity) {continue}
        world,placed:=core.get(worlds,entity)
        if !placed {continue}
        source:=host.assets_mesh_shown(assets,static.mesh)
        if source==nil || source.handle==host.ASSETS_MESH_NONE {continue}
        rig_index:=skin_rig_load(cache,assets,allocator,static.mesh,problems,entity)
        if rig_index==max(u32) {continue}
        rig:=&cache.rigs[rig_index]
        if rigid!=(len(rig.joints)==0) || rigid && len(rig.morphs)==0 {continue}
        if !rigid && rig.skeleton!=pose.skeleton {
            mesh_name,skeleton_name,pose_name:[base.ASSET_ID_TEXT]u8
            core.report(problems,entity,"animation.skin_skeleton","mesh %s of this entity is skinned to skeleton %s, and the pose it follows (rig 0x%016x) is of skeleton %s, so it is not drawn; give it a mesh of that skeleton, or follow a rig of its own",host.assets_name(assets,static.mesh,&mesh_name),host.assets_name(assets,rig.skeleton,&skeleton_name),u64(owner),host.assets_name(assets,pose.skeleton,&pose_name))
            continue
        }
        slot:=core.entity_map_index(&state.instances,entity)
        if slot<0 {
            // The mesh of another generation of its index goes, and the new one takes its place.
            if held:=core.entity_map_held(&state.instances,entity);held!=core.NONE {skin_instance_free(renderer,poses,held,core.entity_map_get(&state.instances,held))}
            if _,kept:=core.entity_map_put(&state.instances,entity,Skin_Instance{rig=max(u32)});!kept {memory_problem(problems,entity,"its skinned mesh");continue}
            slot=core.entity_map_index(&state.instances,entity)
        }
        instance:=&state.instances.values[slot]
        // The bone of its part, which its copy is made with or without.
        part,part_layers:=0,u32(0)
        if parts!=nil && !rigid {
            if config,has_part:=core.get(parts,entity);has_part && config.layers!=0 {
                bone:=bone_resolve(pose,config.bone)
                if bone<0 {
                    core.report(problems,entity,"animation.skin_part_bone","the Skin_Part of this entity names '%s', which the skeleton of its pose does not have, so the mesh is drawn whole; %s",base.text_get(config.bone.path[:]),bone_fix(config.bone))
                } else {part,part_layers=bone+1,config.layers}
            }
        }
        if instance.valid && instance.part!=part {skin_instance_free(renderer,poses,entity,instance);instance.rig=max(u32)}
        if instance.part_layers!=part_layers {instance.part_layers=part_layers;instance.reset=true}
        if instance.rig!=rig_index || instance.revision!=rig.revision {
            skin_instance_free(renderer,poses,entity,instance)
            instance.rig,instance.revision=rig_index,rig.revision
            instance.reset=true
        }
        instance.seen=state.frame
        if !rigid {material_curves_apply(cache,instance,lives,entity,int(source.slot_count),playback,pose,sources,app,problems)}
        bones:=len(playing_pose(pose,.Local)) if !rigid else 0
        if !instance.valid {
            world_pose,world_error:=make([]mm.Transform,bones,allocator)
            palette,palette_error:=make([]mm.Mat4,max(len(rig.joints),1),allocator)
            weights,weight_error:=make([]f32,len(rig.morphs),allocator)
            if world_error!=nil || palette_error!=nil || weight_error!=nil {delete(world_pose);delete(palette);delete(weights);memory_problem(problems,entity,"its skinned mesh");continue}
            if rigid {palette[0]=1}
            instance.source,instance.valid,instance.world,instance.palette,instance.morph_weights=source.handle,true,world_pose,palette,weights
            instance.part,instance.part_layers=part,part_layers
            if part>0 {
                in_part,in_error:=make([]bool,len(rig.joints),allocator)
                part_palette,part_error:=make([]mm.Mat4,len(rig.joints),allocator)
                if in_error!=nil || part_error!=nil {delete(in_part);delete(part_palette);skin_instance_free(renderer,poses,entity,instance);memory_problem(problems,entity,"its skinned mesh");continue}
                for joint,j in rig.joints {
                    for at:=int(joint.node)+1;at>=0 && at<len(playing_topology(pose).parents);at=int(playing_topology(pose).parents[at]) {
                        if at==part-1 {in_part[j]=true;break}
                    }
                }
                instance.in_part,instance.part_palette=in_part,part_palette
            }
            // Morphs deform from their first weights; a pose waits for a palette off the bind.
            if (rigid || len(rig.morphs)>0) && !skin_copy(renderer,poses,instance,rig,problems,entity) {skin_instance_free(renderer,poses,entity,instance);continue}
        }
        if !rigid && (instance.pose!=owner || instance.bound!=pose.bound) {
            instance.pose=owner;instance.bound=pose.bound;instance.reset=true
        }
        if len(instance.world)!=bones {skin_instance_free(renderer,poses,entity,instance);continue}
        if len(rig.morphs)>0 && skin_morph_weights(instance,rig,morphs.ptr,entity,alpha) {
            instance.morph_dirty=true
        }
        work_index:=-1
        if !rigid {
            rig_root:=skin_budget_root(playback,owner,synced)
            group_slot:=core.entity_map_index(&state.rig_groups,rig_root)
            if group_slot<0 {
                if _,kept:=core.entity_map_put(&state.rig_groups,rig_root,Skin_Rig_Budget{});!kept {memory_problem(problems,entity,"its skinned mesh");continue}
                group_slot=core.entity_map_index(&state.rig_groups,rig_root)
            }
            group:=&state.rig_groups.values[group_slot]
            if group.seen!=state.frame {group.measured=core.NONE;group.seen=state.frame}
            sample:=rig_draw_alpha(pose,playback.ptr.frame,alpha)
            owner_world,owner_placed:=core.get(worlds,owner)
            if !owner_placed {continue}
            rig_anchor,basis:=erender.mesh_draw_transform(owner_world,frame,offsets,parents,
                worlds,locals,cameras,owner,draws)
            anchor,drawn:=erender.mesh_draw_transform(world,frame,offsets,parents,
                worlds,locals,cameras,entity,draws)
            basis.position+=rig_anchor-anchor
            if skin_pose_changed(instance,pose.changed+1,sample,drawn,basis,anchor) {
                driven:=rig_poses.ptr!=nil && core.entity_map_get(&rig_poses.draw_rigs,owner)!=nil
                if visibility.enabled && !driven && len(rig.morphs)==0 && anchor=={} &&
                    (views.viewmodels==nil || core.count(views.viewmodels)==0 ||
                        core.ancestor_with(parents,views.viewmodels,entity)==core.NONE) &&
                    (offsets==nil || core.count(offsets)==0 ||
                        core.ancestor_with(parents,offsets,entity)==core.NONE) &&
                    (poses==nil || !skin_deformed(poses,entity)) {
                    frustum:=visibility.casters if static.shadows else visibility.eye
                    if skin_outside(frustum,basis,pose,group,rig,source) {
                        // Force the first visible sample through the budget and reset motion.
                        instance.reset=true
                        continue
                    }
                }
                // Factor out the mesh's rigid motion before FK, so it cannot dirty its bones.
                rigid_space:=drawn;rigid_space.scale=1
                local_basis:=mm.Transform{rotation=1,scale=basis.scale}
                if drawn!=basis {local_basis,_=mm.transform_relative(basis,rigid_space)}
                scaled:=mm.Transform{rotation=1,scale=drawn.scale}
                // A uniform scale goes with the rigid motion: rigs of any size share the FK of a pose.
                if s:=drawn.scale;drawn==basis && s.x==s.y && s.y==s.z && s.x>=1e-8 {
                    rigid_space.scale=s;local_basis.scale,scaled.scale=1,1
                }
                inverse,invertible:=mm.transform_inverse_matrix(scaled)
                rigid_space.position+=anchor
                if !invertible {
                    core.report(problems,entity,"animation.skin_scale","the skinned mesh of this entity is not drawn: it or one of its parents has a scale of zero; give them a scale")
                    continue
                }
                policy:=ANIMATION_BUDGET_DEFAULT
                if policies!=nil {
                    if value,present:=core.get(policies,rig_root);present {policy=value}
                    if owner!=rig_root {
                        if value,present:=core.get(policies,owner);present {policy=budget_policy_merge(policy,value)}
                    }
                }
                // How large its bounds show in the view of the frame: without a view, as large as it gets.
                pixels:=math.INF_F32
                if view.ptr!=nil {
                    radius:=.5*linalg.length(source.bounds_max-source.bounds_min)*max(abs(drawn.scale.x),abs(drawn.scale.y),abs(drawn.scale.z))
                    pixels=budget_pixels(view.ptr^,anchor+mm.transform_point(drawn,.5*(source.bounds_min+source.bounds_max)),radius)
                }
                force:=instance.reset || !instance.copied || !time.playing || driven
                if group.work_frame!=state.frame {
                    group.work_frame=state.frame
                    group.candidate=i32(len(state.candidates))
                    append(&state.candidates,Budget_Candidate{entity=rig_root,slot=u32(group_slot),policy=policy,pixels=pixels,force=force})
                } else {
                    candidate:=&state.candidates[group.candidate]
                    candidate.pixels=max(candidate.pixels,pixels)
                    candidate.force ||= force
                    candidate.policy=budget_policy_merge(candidate.policy,policy)
                }
                work_index=len(state.work)
                append(&state.work,Pose_Palette_Work{
                    parents=playing_topology(pose).parents[:],previous=playing_pose(pose,.Previous),
                    current=playing_pose(pose,.Local),world=instance.world,joints=rig.joints,
                    palette=instance.palette,basis=local_basis,anchor=rigid_space,
                    part=i32(instance.part),inverse=inverse,alpha=sample,bone_offset=1,
                    enabled=true,group=u32(group.candidate),posed=pose.posed,
                })
                append(&state.updates,Skin_Update{slot=slot,drawn=drawn,basis=basis,
                    anchor=anchor,pose_version=pose.changed+1,alpha=sample})
            }
        }
        append(&state.draws,Skin_Draw{work=work_index,slot=slot})
    }
    if !palette_workspace_prepare(&state.workspace,posed,allocator) {memory_problem(problems,core.NONE,"the skinned meshes of the world, so none is drawn in this frame");return}
    if budget!=nil {
        if budget_prepare(budget,len(state.rig_groups.values),problems) && budget_select(budget,state.candidates[:],state.frame,frame.dt,config,problems) {
            for &work in state.work {work.enabled=budget.selected[work.group]}
        }
    }
    base.profile_end(zone)
    zone=host.profile_part(app,"animation.mesh.palettes")
    system:=job_system if config.parallel else nil
    if !pose_palette_batch(system,state.work[:],&state.workspace,max(int(config.job_grain),1)) {
        for work,i in state.work {
            if work.enabled && !work.ok {core.report(problems,state.instances.entities[state.updates[i].slot],"animation.skin_pose","the skinned mesh of this entity is not drawn in this frame: its pose has a value that is not finite or its joints do not match its skeleton; check the pose (animation.analyze) and import the mesh again")}
        }
    }
    base.profile_end(zone)
    zone=host.profile_part(app,"animation.mesh.publish")
    for draw in state.draws {
        instance:=&state.instances.values[draw.slot]
        entity:=state.instances.entities[draw.slot]
        update:^Skin_Update
        if draw.work>=0 && state.work[draw.work].enabled {
            work:=&state.work[draw.work]
            if !work.ok {continue}
            update=&state.updates[draw.work]
            if instance.part>0 {
                bone:=work.collapsed
                collapsed:=mm.Mat4{}
                collapsed[0,3],collapsed[1,3],collapsed[2,3],collapsed[3,3]=bone.x,bone.y,bone.z,1
                for joint,j in instance.palette {instance.part_palette[j]=collapsed if instance.in_part[j] else joint}
            }
            if !instance.copied {
                if instance.part==0 && palette_at_bind(instance.palette) {
                    skin_pose_committed(instance,update^)
                    continue
                }
                if !skin_copy(renderer,poses,instance,&cache.rigs[instance.rig],problems,entity) {continue}
            }
        }
        if !instance.copied || update==nil && !instance.reset && !instance.morph_dirty {continue}
        if !erender.skin_update(renderer,instance.pose_handle,instance.palette,instance.reset,
            instance.morph_weights,{palette=instance.part_palette,layers=instance.part_layers}) {
            core.report(problems,entity,"animation.skin_gpu","the renderer refused the new pose or morph weights of the skinned mesh of this entity; check them with animation.inspect")
            continue
        }
        if update!=nil {skin_pose_committed(instance,update^)}
        instance.reset,instance.morph_dirty=false,false
    }
    #reverse for &instance,at in state.instances.values {
        if instance.seen==state.frame {continue}
        skin_instance_free(renderer,poses,state.instances.entities[at],&instance)
        core.entity_map_remove_at(&state.instances,at)
    }
    #reverse for &group,at in state.rig_groups.values {
        if group.seen==state.frame {continue}
        core.entity_map_remove_at(&state.rig_groups,at)
    }
}

@(private)
skin_pose_changed :: proc(instance:^Skin_Instance,version:u64,alpha:f32,drawn,basis:mm.Transform,anchor:mm.Vec3) -> bool {
    return instance.reset || instance.pose_version!=version || instance.alpha!=alpha ||
        instance.drawn!=drawn || instance.basis!=basis || instance.anchor!=anchor
}

@(private)
skin_pose_committed :: proc(instance:^Skin_Instance,update:Skin_Update) {
    instance.reset=false
    instance.pose_version,instance.alpha=update.pose_version,update.alpha
    instance.drawn,instance.basis,instance.anchor=update.drawn,update.basis,update.anchor
}

MATERIAL_LIVE :: "Material_Live"
MATERIAL_LIBRARIES :: 64 // libraries whose material curves Skin_Runtime keeps; past it the one used longest ago goes

// A curve "@field/Material_Live.<field>" of an animation library: a value the meshes of the rig
// that plays it show over their materials while it plays (erender.Material_Live).
Material_Curve :: struct {
    key:Curve_Output, // the curve: its target, property and slot
    node:u64,         // base.name_hash of the path of the entity it names; 0: every mesh of the rig
    parameter:u64,    // base.name_hash of the value of the material
    slot:i8,          // material slot; -1: every one
}
// The material curves of a library, found once for each generation of it. invalid: those whose
// field names no value of a material slot.
Material_Curves :: struct {id:base.Asset_Id,generation:u32,used:u64,curves:[dynamic]Material_Curve,invalid:u32}
// A material value a mesh shows for the curves of its rig.
Material_Shown :: struct {parameter:u64,slot:u8}

// The material slot and value a field of Material_Live names: "<value>" is of slot 0,
// "<slot>.<value>" of that slot and "*.<value>" of every one (slot -1). False for a slot past
// asset.MESH_MAX_SLOTS, a value with a dot or an empty part.
material_field :: proc "contextless" (field:string) -> (slot:int,parameter:string,ok:bool) {
    dot:=-1
    for i in 0..<len(field) {if field[i]=='.' {dot=i;break}}
    parameter=field[dot+1:]
    if parameter=="" || dot==0 {return}
    for i in 0..<len(parameter) {if parameter[i]=='.' {return}}
    if dot<0 {return 0,parameter,true}
    if field[:dot]=="*" {return -1,parameter,true}
    for i in 0..<dot {
        if field[i]<'0' || field[i]>'9' {return}
        slot=slot*10+int(field[i]-'0')
        if slot>=asset.MESH_MAX_SLOTS {return}
    }
    return slot,parameter,true
}

// The material curves of a library; nil for one without, or when memory ran out.
@(private)
material_curves_of :: proc(cache:^Skin_Runtime,content:^host.Content_Animation) -> ^Material_Curves {
    if content==nil || len(content.fields)==0 {return nil}
    found:^Material_Curves
    for &known in cache.materials {
        if known.id==content.id && known.generation==content.generation {known.used=cache.uses;return &known}
        if found==nil || known.used<found.used {found=&known}
    }
    if len(cache.materials)<MATERIAL_LIBRARIES {
        if append(&cache.materials,Material_Curves{})!=1 {return nil}
        found=&cache.materials[len(cache.materials)-1]
    }
    curves:=found.curves;clear(&curves)
    found^={id=content.id,generation=content.generation,used=cache.uses,curves=curves}
    for &field in content.fields {
        if base.text_get(field.component[:])!=MATERIAL_LIVE {continue}
        slot,parameter,ok:=material_field(base.text_get(field.field[:]))
        if !ok {found.invalid+=1;continue}
        curve:=Material_Curve{key={target=field.curve,property=field.property,slot=field.slot},
            node=field.node,parameter=base.name_hash(parameter),slot=i8(slot)}
        if append(&found.curves,curve)!=1 {found.id={};return nil}
    }
    return found
}

// Gives the Material_Live of entity, a mesh of the rig of pose with slots material slots, the
// values the "@field/Material_Live" curves of the rig (and of its leader) move while they play,
// and takes away those it gave that no longer play, and the component with the last of them.
@(private)
material_curves_apply :: proc(cache:^Skin_Runtime,instance:^Skin_Instance,
    lives:^core.Table(erender.Material_Live),entity:core.Entity,slots:int,playback:core.Ref(Playback),
    pose:^Playing,sources:core.Ref(Source_Assets),app:^host.App,problems:^core.Problems) {
    leader:=rig_leader(playback,pose)
    if instance.shown_count==0 && len(pose.curves)==0 && (leader==nil || len(leader.curves)==0) {return}
    shown:[erender.MATERIAL_VALUES_CAPACITY]Material_Shown
    count:=0
    live:=core.staged(lives,entity)
    fits:=true
    players:=[2]^Playing{pose,leader}
    for player in players {
        if player==nil || app==nil {continue}
        library:=material_curves_of(cache,animation_playing_content(sources,app,player))
        if library==nil {continue}
        if library.invalid>0 {
            core.report(problems,pose.entity,"animation.material_field","%d curves of the clips of this rig write a field of Material_Live that names no value of a material slot; name one as @field/Material_Live.<value>, .<slot>.<value> with a slot under %d, or .*.<value> for every slot",library.invalid,asset.MESH_MAX_SLOTS)
        }
        for &material in library.curves {
            if material.node!=0 && field_entity(player,material.node)!=entity {continue}
            at:=[2]i32{-1,-1}
            curve:=rig_curve(pose,leader,material.key,&at)
            if curve==nil || !(curve.weight>0) {continue}
            value:=curve.value/curve.weight
            if !finite(value.x) || !finite(value.y) || !finite(value.z) || !finite(value.w) {continue}
            for target in 0..<max(slots,1) {
                if material.slot>=0 && target!=int(material.slot) {continue}
                if live==nil {live=erender.material_live(lives,entity)}
                if live==nil || !erender.material_value(live,material.parameter,value,target) {fits=false;continue}
                given:=Material_Shown{material.parameter,u8(target)}
                known:=false
                for previous in shown[:count] {if previous==given {known=true;break}}
                if !known && count<len(shown) {shown[count]=given;count+=1}
            }
        }
    }
    if live!=nil {
        for given in instance.shown[:instance.shown_count] {
            playing:=false
            for now in shown[:count] {if now==given {playing=true;break}}
            if !playing {erender.material_value_drop(live,given.parameter,int(given.slot))}
        }
        if live^=={} {core.remove(lives,entity)}
    }
    instance.shown=shown
    instance.shown_count=u8(count)
    if !fits {
        core.report(problems,entity,"animation.material_values","the @field/Material_Live curves of the rig of this entity give it more than %d material values, so some are not drawn; move fewer values, or fewer slots",erender.MATERIAL_VALUES_CAPACITY)
    }
}
