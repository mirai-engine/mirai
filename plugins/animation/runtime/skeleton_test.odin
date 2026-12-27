package anim

import "base:runtime"
import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:platform"
import lib "mirai:std/anim"
import "mirai:std/base"
import "mirai:std/jobs"
import mm "mirai:std/math"

// What animation_constraints and animation_place read and write of the World, with the tables a test fills.
// The rows of the constraints go where the World holds them, in its Modifier_Runtime.
@(private)
@(test_world)
Rig_World :: struct {
    using world:Test_World,
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    labels:core.Table(core.Name),
    meshes:core.Table(erender.Mesh_Renderer),
    skins:core.Table(Pose_Source),
    animations:core.Table(Animation),
    targets:core.Table(Animation_Target),
    progress:core.Table(Animation_Progress),
    attachments:core.Table(Bone_Attachment),
    sockets:core.Table(Attachment_Socket),
    worlds:core.Table(core.World_Transform),
    time:core.Time,
    frame_time:core.Frame_Time,
    requests:Animation_Requests,
    events:Animation_Events,
    playback:Playback,
    modifiers:Modifier_Runtime,
    actions:Action_Runtime,
    motion:Motion_Runtime,
    played:core.Table(Animation_Played),
    remotes:core.Table(core.Remote),
    zone_sets:core.Table(Hit_Zone_Set),
    zone_poses:core.Table(Hit_Zone_Pose),
    reads:core.Table(Pose_Read),
    drivers:core.Table(Camera_Bone_Driver),
}

// A Rig_World with what the application holds for it. The World goes first:
// the loop of the host is given it.
@(private="file")
Rig_Test :: struct {
    using w:Rig_World,
    cache:Skeleton_Assets,
    characters:Character_Assets,
    sources:Source_Assets,
    problems:core.Problems,
    poses:Rig_Poses, // the World poses of its rigs, which the application keeps by world
}

@(private="file")
rig_test_init :: proc(t:^testing.T,f:^Rig_Test) -> bool {return test_world_init(t,&f.w)}

@(private="file")
rig_test_destroy :: proc(f:^Rig_Test) {
    test_world_destroy(&f.w)
    skeleton_assets_free(&f.cache);character_assets_free(&f.characters);source_assets_free(&f.sources)
    rig_poses_free(&f.poses)
}

@(private="file")
rig_test_settle :: proc(f:^Rig_Test) {
    test_world_settle(&f.w)
}

// Samples the clips of a tick, with nothing finished yet: a test edits the local poses here.
@(private="file")
rig_test_sample :: proc(f:^Rig_Test,app:^host.App,time:core.Time,frame:core.Frame_Time={}) {
    if app.assets!=nil {rigs_update(&f.playback,core.read(&f.meshes),core.read(&f.skins),app.assets,core.read(&f.attachments))}
    animation_tick(core.read(&f.animations),&f.transforms,core.read(&f.parents),{},core.read(&f.labels),&f.requests,&f.events,core.read(&f.targets),&f.playback,app,time,frame,&f.cache,&f.problems,&f.characters,&f.actions,&f.motion,&f.sources,core.read(&f.remotes),&f.played,{},core.CLOCK_DEFAULT,ANIMATION_BUDGET_CONFIG_DEFAULT,core.read(&f.progress))
    if core.count(&f.attachments)>0 {
        modifier_attachments_prepare(&f.modifiers,&f.attachments,no_sockets(),&f.cache,&f.playback,app.assets,
            app.allocator,&f.problems)
    }
}

@(private="file")
rig_test_inputs :: proc(f:^Rig_Test,time:core.Time) -> Finish_Inputs {
    return {inputs={worlds=core.read(&f.worlds),problems=&f.problems},runtime=&f.modifiers,transforms=&f.transforms,parents=core.read(&f.parents),dt=time.dt,characters=core.ref(&f.characters),poses=&f.poses,actions=&f.actions}
}

// A tick whose step between the modifiers and the places sets world bones of rig.
@(private="file")
rig_test_world_set :: proc(f:^Rig_Test,app:^host.App,time:core.Time,rig:core.Entity,revision:u64,targets:[]Bone_World_Target) -> (set:bool) {
    rig_test_sample(f,app,time)
    inputs:=rig_test_inputs(f,time)
    if !animation_constrain(&f.playback,inputs) {return false}
    set=rig_world_set(&f.playback,&f.poses,rig,revision,targets,&f.problems)
    animation_place_poses(&f.playback,inputs)
    return
}

@(private="file")
rig_test_advance :: proc(f:^Rig_Test,app:^host.App,time:core.Time,frame:core.Frame_Time={}) {
    rig_test_sample(f,app,time,frame)
    animation_finish(&f.playback,rig_test_inputs(f,time))
}

// A skeleton of three bones in a column, a mesh bound to it and a clip that turns the upper bone a quarter.
@(private="file")
rig_assets :: proc(t:^testing.T,directory:string) -> (skeleton,mesh,clips:base.Asset_Id,ok:bool) {
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    bones:=[3]asset.Skeleton_Bone{{parent=-1,translation={0,2,0},rotation=1,scale={1,1,1}},{parent=0,translation={0,-1,0},rotation=1,scale={1,1,1}},{parent=1,translation={0,-1,0},rotation=1,scale={1,1,1}}}
    paths:=[3]string{"upper","upper/lower","upper/lower/foot"}
    names:=[3]string{"upper","lower","foot"}
    for &bone,i in bones {base.text_set(bone.path[:],paths[i]);base.text_set(bone.name[:],names[i]);bone.target=base.name_hash(paths[i])}
    skeleton,mesh,clips={0x533,0x224},{0x533,0x225},{0x533,0x226}
    vertices:=[3]asset.Vertex{{position={-1,0,0},color=0xffffffff},{position={1,0,0},color=0xffffffff},{position={0,1,0},color=0xffffffff}}
    influences:[3]asset.Skin_Vertex
    for &influence in influences {influence.weights[0]=255}
    joints:=[1]asset.Rig_Joint{{node=0,inverse_bind=1}}
    turn:=[2]lib.Keyframe{{time=0,value=lib.quat_vec4(1)},{time=1,value=lib.quat_vec4(mm.quat_axis_angle({1,0,0},mm.PI*0.5))}}
    socket:=asset.Skeleton_Socket{offset=mm.TRANSFORM_IDENTITY}
    base.text_set(socket.name[:],"sole");base.text_set(socket.bone[:],"upper/lower/foot")
    belt:=asset.Skeleton_Socket{offset={{0.5,0,0},1,{1,1,1}}}
    base.text_set(belt.name[:],"belt");base.text_set(belt.bone[:],"upper")
    ok=testing.expect_value(t,asset.skeleton_save(fmt.tprintf("%s/rig.skeleton",directory),&types,{id=skeleton,bones=bones[:],sockets={socket,belt}}),asset.Error.None) &&
       testing.expect_value(t,rig_mesh_save(fmt.tprintf("%s/rig.mesh",directory),&types,{id=mesh,skeleton=skeleton,joints=joints[:]},vertices[:],{0,1,2},influences[:]),asset.Error.None) &&
       testing.expect_value(t,asset.animation_save(fmt.tprintf("%s/rig.anim",directory),&types,{id=clips,clips={{name="lift",tracks={{target="upper",property=.Rotation,keys=turn[:]}}}}}),asset.Error.None)
    return
}

@(test)
skeleton_content_follows_a_skeleton_held_in_the_memory_of_the_registry :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"held-skeleton")
    skeleton_id,_,_,saved:=rig_assets(t,directory);if !saved {return}
    assets:host.Assets;if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return};defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    skeletons:Skeleton_Assets;defer skeleton_assets_free(&skeletons)
    content:=skeleton_content(&skeletons,app.assets,app.allocator,skeleton_id)
    if !testing.expect(t,content!=nil && len(content.bones)==3) {return}
    w:Rig_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    one,two:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.transforms,one,core.TRANSFORM_IDENTITY)
    core.add(&w.transforms,two,core.TRANSFORM_IDENTITY)
    test_world_settle(&w)
    state_get(&w.playback,one)
    state_get(&w.playback,two)
    first,second:=constraint_playing(core.ref(&w.playback),one),constraint_playing(core.ref(&w.playback),two)
    if !testing.expect(t,skeleton_bind(&w.playback,first,content,nil,&w.transforms) &&
        skeleton_bind(&w.playback,second,content,nil,&w.transforms)) {return}
    testing.expect(t,raw_data(playing_topology(first).parents)==raw_data(playing_topology(second).parents) &&
        raw_data(playing_topology(first).rest)==raw_data(playing_topology(second).rest))
    clone:Playback;defer playback_free(&clone)
    if !testing.expect(t,playback_copy(&clone,&w.playback)) {return}
    copied:=constraint_playing(core.ref(&clone),one)
    testing.expect(t,playing_topology(copied)==playing_topology(first))
    testing.expect(t,len(playing_pose(copied,.World))==0,"a copy of the world has no World pose until it ticks")
    for slot in Pose_Buffer {
        if slot==.World {continue}
        testing.expect(t,raw_data(playing_pose(first,slot))!=raw_data(playing_pose(second,slot)) &&
            raw_data(playing_pose(first,slot))!=raw_data(playing_pose(copied,slot)))
    }
    path:=fmt.tprintf("%s/rig.skeleton",directory)
    disk,_:=os.read_entire_file(path,context.temp_allocator)
    bone:=asset.Skeleton_Bone{parent=-1,rotation=1,scale={1,1,1},target=base.name_hash("alone")}
    base.text_set(bone.path[:],"alone");base.text_set(bone.name[:],"alone")
    doc:asset.Document;defer asset.document_destroy(&doc)
    if !testing.expect_value(t,asset.skeleton_document(&doc,&assets.types,{id=skeleton_id,bones={bone}}),asset.Error.None) {return}
    bytes,error:=asset.document_bytes(&doc,context.temp_allocator);if !testing.expect_value(t,error,asset.Error.None) {return}
    // What an editor holds until its step is written: only the registry has it,
    // and only its revision tells.
    revision:=assets.revision
    testing.expect_value(t,asset.registry_memory_set(&assets.registry,"rig.skeleton",bytes),asset.Error.None)
    content=skeleton_content(&skeletons,app.assets,app.allocator,skeleton_id)
    testing.expect(t,content!=nil && len(content.bones)==1 && base.text_get(content.bones[0].name[:])=="alone")
    testing.expect_value(t,len(playing_topology(copied).parents),4)
    after,_:=os.read_entire_file(path,context.temp_allocator)
    testing.expect(t,assets.revision==revision && string(after)==string(disk))
    {dropped,_:=asset.registry_memory_drop(&assets.registry,"rig.skeleton");testing.expect(t,dropped)}
    content=skeleton_content(&skeletons,app.assets,app.allocator,skeleton_id)
    testing.expect(t,content!=nil && len(content.bones)==3)
}

@(test)
skeleton_discovery_preserves_logical_rigs_on_unrelated_changes_and_retries_allocation_failure :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"rig-discovery")
    _,mesh_id,_,saved:=rig_assets(t,directory);if !saved {return}
    assets:host.Assets;if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return};defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Rig_Test;if !rig_test_init(t,&w) {return};defer rig_test_destroy(&w)
    first,second,third:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.meshes,second,{mesh=mesh_id});core.add(&w.meshes,first,{mesh=mesh_id});rig_test_settle(&w)
    testing.expect(t,rigs_update(&w.playback,core.read(&w.meshes),core.read(&w.skins),app.assets))
    stamp:=w.playback.rigs_stamp;pointer:=raw_data(w.playback.rigs)
    testing.expect(t,!host.assets_loaded(&assets,mesh_id) && !host.assets_arriving(&assets,mesh_id),
        "discovering skeletons does not load geometry")
    testing.expect(t,rig_find(&w.playback,first)>=0 && rig_find(&w.playback,second)>=0 && rig_find(&w.playback,third)<0)
    assets.revision+=1;core.edit(&w.meshes,first).material={0xab,0xcd}
    saved_context:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
    testing.expect(t,rigs_update(&w.playback,core.read(&w.meshes),core.read(&w.skins),app.assets))
    context=saved_context
    testing.expect(t,w.playback.rigs_stamp==stamp && raw_data(w.playback.rigs)==pointer)
    core.add(&w.meshes,third,{mesh=mesh_id});rig_test_settle(&w)
    inputs:=w.playback.rigs_seen
    context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
    testing.expect(t,!rigs_update(&w.playback,&w.meshes,&w.skins,app.assets))
    context=saved_context
    testing.expect(t,w.playback.rigs_seen==inputs && w.playback.rigs_stamp==stamp && raw_data(w.playback.rigs)==pointer && len(w.playback.rigs)==2)
    testing.expect(t,rigs_update(&w.playback,&w.meshes,&w.skins,app.assets))
    testing.expect(t,w.playback.rigs_stamp==stamp+1 && len(w.playback.rigs)==3 && rig_find(&w.playback,third)>=0)
    testing.expect(t,rig_find(&w.playback,core.entity_make(core.entity_index(first),core.entity_generation(first)+1))<0)
}

// Play and replay see the same rig even when only the replay has the geometry at tick zero.
@(test)
a_rig_plays_from_the_first_tick_while_its_mesh_arrives :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"rig-arriving")
    skeleton_id,mesh_id,clips,saved:=rig_assets(t,directory);if !saved {return}
    assets:host.Assets;if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return};defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator};defer host.app_content_destroy(&app)
    mesh:=host.assets_mesh(&assets,mesh_id)
    if !testing.expect(t,mesh!=nil && !mesh.failed) {return}
    ready:=mesh^
    poses:[4][4]mm.Transform
    for delay in ([2]int{2,0}) {
        w:Rig_Test;if !rig_test_init(t,&w) {return};defer rig_test_destroy(&w)
        e:=core.create(&w.entities)
        core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
        core.add(&w.meshes,e,{mesh=mesh_id})
        animation:=ANIMATION_DEFAULT;animation.asset=clips
        core.add(&w.animations,e,animation)
        rig_test_settle(&w)
        if delay>0 {mesh^={arriving=true,handle=host.ASSETS_MESH_NONE}}
        testing.expect(t,rigs_update(&w.playback,core.read(&w.meshes),core.read(&w.skins),&assets))
        testing.expect(t,animation_rig_waits(core.ref(&w.playback),e),"a rig waits until it poses")
        testing.expect(t,!animation_rig_waits(core.ref(&w.playback),core.create(&w.entities)))
        stamp:=w.playback.rigs_stamp
        play_clip(&w.requests,e,"lift",fade=0,loop=false)
        for &pose,i in poses {
            if i==delay {mesh^=ready;assets.structure+=1}
            rig_test_advance(&w,&app,{tick=u64(i),dt=.25,playing=true})
            testing.expect_value(t,mesh.arriving,i<delay)
            testing.expect_value(t,w.playback.rigs_stamp,stamp)
            time,_,_,playing:=animation_progress(core.ref(&w.playback),e)
            if !testing.expect(t,playing && time==f32(i+1)*.25) {continue}
            state:=constraint_playing(core.ref(&w.playback),e)
            testing.expect(t,state.skeleton==skeleton_id &&
                !animation_rig_waits(core.ref(&w.playback),e))
            local:=playing_pose(state,.Local)
            if delay>0 {copy(pose[:],local)} else {testing.expect(t,slice.equal(pose[:],local))}
            testing.expect_value(t,len(w.events.items),2 if i==3 else 1)
        }
        testing.expect(t,len(w.events.items)==2 && w.events.items[0].kind==.Started &&
            w.events.items[1].kind==.Ended)
        testing.expect_value(t,w.problems.count,0)
    }
}

@(test)
skeleton_without_clips_evaluates_named_ik_and_pose_requests_without_bone_entities_or_stable_allocations :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"procedural-skeleton")
    _,mesh_id,_,saved:=rig_assets(t,directory)
    if !saved {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    content:host.Content
    app:=host.App{assets=&assets,allocator=context.allocator,content=&content}
    w:Rig_Test;if !rig_test_init(t,&w) {return};defer rig_test_destroy(&w)
    rig:=core.create(&w.entities)
    _=core.create(&w.entities)
    placed:=core.TRANSFORM_IDENTITY;placed.position.x=7
    core.add(&w.transforms,rig,placed);core.add(&w.meshes,rig,{mesh=mesh_id})
    leg:=IK_CONSTRAINT_DEFAULT;leg.root=bone_ref("upper");leg.joint=bone_ref("lower");leg.end=bone_ref("foot")
    leg.target=spatial_definition_point({7,0.2,0.2});leg.pole={0,1,2}
    prepared:=test_modifier_profile(&w.modifiers,&w.characters,rig,{ik={leg}})
    rig_test_settle(&w)
    for iteration in 0..<3 {
        failure:=Runtime_Allocation_Failure{owner=context.allocator,remaining=0}
        previous_context:=context
        previous_allocator:=app.allocator
        if iteration>0 {context.allocator={runtime_failure_allocator,&failure};context.temp_allocator=context.allocator;app.allocator=context.allocator}
        rig_test_advance(&w,&app,{dt=1.0/60,playing=true})
        context=previous_context;app.allocator=previous_allocator;w.cache.allocator=previous_allocator
        if iteration>0 {testing.expect_value(t,failure.calls,0)}
        pose,found:=bone_world(core.ref(&w.poses),rig,bone_ref("foot"))
        testing.expect(t,found && linalg.length(pose.position-leg.target.position)<0.001)
    }
    testing.expect_value(t,len(w.playback.rigs),1)
    testing.expect_value(t,len(w.playback.states),1)
    testing.expect_value(t,len(playing_pose(&w.playback.states[0],.Local)),4)
    testing.expect_value(t,len(w.transforms.values),1)
    testing.expect_value(t,w.entities.alive,2)
    for binding in w.playback.states[0].bindings[1:] {testing.expect_value(t,binding.entity,core.NONE)}
    state:=&w.playback.states[0]
    testing.expect_value(t,bone_resolve(state,bone_ref("upper/lower/foot")),3)
    testing.expect_value(t,bone_resolve(state,bone_ref("foot")),3)
    testing.expect_value(t,bone_resolve(state,bone_ref("missing")),-1)
    modifier_states(prepared,.IK)[0].base_enabled=false
    authored:=mm.Transform{position={0,2,0},rotation=mm.quat_axis_angle({0,1,0},0.4),scale={1,1,1}}
    // A step between the sample and the modifiers sets a bone of the local pose.
    rig_test_sample(&w,&app,{dt=1.0/60,playing=true})
    upper:=rig_bone_index(core.ref(&w.playback),rig,bone_ref("upper"))
    if local:=rig_local_pose(&w.playback,rig);testing.expect(t,upper==1 && len(local)==4) {local[upper]=authored}
    animation_finish(&w.playback,rig_test_inputs(&w,{dt=1.0/60,playing=true}))
    testing.expect_value(t,playing_pose(state,.Local)[1],authored)
    testing.expect_value(t,len(rig_local_pose(&w.playback,rig)),0)
    testing.expect_value(t,w.problems.count,0)
    bound:=state.bound
    modifier_states(prepared,.IK)[0].base_enabled=true
    // A skin follows the pose of another rig: its entity is no rig of its own.
    follower:=core.create(&w.entities)
    core.add(&w.transforms,follower,placed);core.add(&w.meshes,follower,{mesh=mesh_id});core.add(&w.skins,follower,{rig=rig})
    rig_test_settle(&w)
    rig_test_advance(&w,&app,{dt=1.0/60,playing=true})
    testing.expect(t,len(w.playback.rigs)==1 && w.playback.rigs[0].entity==rig && len(w.playback.states)==1)
    core.remove(&w.meshes,follower);core.remove(&w.skins,follower);core.remove(&w.transforms,follower)
    rig_test_settle(&w)
    for stage in 0..<7 {
        switch stage {
        case 0: core.add(&w.animations,rig,ANIMATION_DEFAULT)
        case 1: core.remove(&w.animations,rig)
        case 2: core.add(&w.animations,rig,ANIMATION_DEFAULT)
        case 3: core.remove(&w.animations,rig);core.remove(&w.meshes,rig)
        case 4: core.add(&w.meshes,rig,{mesh=mesh_id})
        case 5: core.remove(&w.transforms,rig)
        case 6: core.add(&w.transforms,rig,placed)
        }
        rig_test_settle(&w)
        rig_test_advance(&w,&app,{dt=1.0/60,playing=true})
        pose,found:=bone_world(core.ref(&w.poses),rig,bone_ref("foot"))
        if stage==3 || stage==5 {
            testing.expect(t,!found && len(w.playback.states)==0)
        } else {
            testing.expect(t,found && linalg.length(pose.position-leg.target.position)<0.001)
            if stage==4 || stage==6 {testing.expect(t,w.playback.states[0].bound>bound);bound=w.playback.states[0].bound}
        }
    }
}

// A request can reach the new world before Input. Only what Edit left on its queues and in
// its event log belongs to the preview. A snapshot taken in Play keeps the game's changes.
@(test)
first_input_keeps_game_requests_events_and_controls_through_rollback :: proc(t:^testing.T) {
    edit,game,kept:Rig_World
    for w in ([3]^Rig_World{&edit,&game,&kept}) {
        if !test_world_init(t,w) {return}
    }
    defer test_world_destroy(&edit)
    defer test_world_destroy(&game)
    defer test_world_destroy(&kept)
    cache:Character_Assets
    defer character_assets_free(&cache)
    begin :: proc(w:^Rig_World,cache:^Character_Assets,time:core.Time) {
        animation_requests_serve(&w.requests,{},nil,&w.playback,&w.actions,time,
            &w.events,&w.modifiers,core.ref(cache),&w.motion,core.read(&w.animations))
    }
    rig:=core.create(&edit.entities)
    head:=LOOK_CONSTRAINT_DEFAULT
    head.bone=bone_ref("head")
    ground:=FOOT_GROUNDING_DEFAULT
    ground.legs={GROUNDED_LEG_DEFAULT}
    prepared:=test_modifier_profile(&edit.modifiers,&cache,rig,{look={head},grounding=ground})
    prepared.grounding[0].record.initialized=true
    begin(&edit,&cache,{})
    modifier(&edit.requests,{rig=rig,kind=.Look,weight=.2,enabled=true},"head")
    modifier_take(&edit.modifiers,core.ref(&cache),&edit.requests,nil,0)
    animation_command(&edit.requests,rig,.Seek,.5)
    play_at(&edit.requests,rig,"scrub",.5,true)
    set(&edit.requests,rig,"axis",.25)
    append(&edit.motion.instances,Motion_Instance{entity=rig,warp={1,2}})
    core.events_push(&edit.events.queue,{entity=rig,kind=.Ended})
    core.events_age(&edit.events.queue)
    if !testing.expect(t,test_world_copy(&game,&edit)) {return}
    animation_command(&game.requests,rig,.Seek,.1)
    play(&game.requests,rig,"wave")
    modifier(&game.requests,{rig=rig,kind=.Look,weight=.75,enabled=true},"head")
    core.events_push(&game.events.queue,{entity=rig,kind=.Started})
    begin(&game,&cache,{playing=true})
    testing.expect_value(t,test_modifier_weight(&edit.modifiers,rig,.Look,"head"),f32(.2))
    testing.expect_value(t,test_modifier_weight(&game.modifiers,rig,.Look,"head"),head.weight)
    testing.expect(t,!modifier_view(&game.modifiers,&game.modifiers.rigs[0]).grounding[0].record.initialized)
    testing.expect(t,game.motion.instances[0].warp=={} && len(game.requests.values.items)==0)
    modifier_take(&game.modifiers,core.ref(&cache),&game.requests,nil,0)
    state:=state_get(&game.playback,rig)
    state.time,state.started=.25,true
    state.program.match.searches=7
    game.motion.instances[0].warp={3,4}
    if !testing.expect(t,test_world_copy(&kept,&game)) {return}
    state.time=0
    test_world_swap(&game,&kept)
    begin(&game,&cache,{playing=true,resimulating=true})
    state=constraint_playing(core.ref(&game.playback),rig)
    testing.expect(t,state.time==.25 && state.started && state.program.match.searches==7)
    testing.expect_value(t,test_modifier_weight(&game.modifiers,rig,.Look,"head"),f32(.75))
    testing.expect(t,game.motion.instances[0].warp=={3,4})
    testing.expect(t,len(game.events.items)==1 && game.events.items[0].kind==.Started)
    testing.expect(t,len(game.requests.timeline.items)==1 &&
        game.requests.timeline.items[0].time.?==f32(.1))
    testing.expect(t,len(game.requests.plays.items)==1 &&
        base.text_get(game.requests.plays.items[0].action[:])=="wave")
}

// The game starts from the same components with no Edit ticks, a still preview or one that
// has already chosen and advanced a clip. Geometry may arrive after those ticks.
@(test)
a_play_matches_from_its_first_tick_independently_of_preview :: proc(t:^testing.T) {
    root,found:=os.lookup_env("MIRAI_ROOT",context.temp_allocator)
    if !testing.expect(t,found) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=fmt.tprintf("%s/demo",root),capacity=512})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    mesh,mesh_ok:=asset.registry_find_path(&assets.registry,"assets/characters/mirai/output_unwrapped.mesh")
    set,set_ok:=asset.registry_find_path(&assets.registry,"assets/characters/mirai/mirai_matching.character")
    if !testing.expect(t,mesh_ok && set_ok) {return}
    Step :: struct {match:Animation_Match,feet:[2]mm.Transform,motion:Root_Delta}
    expected:[32]Step
    dt:=f32(1.0/60)
    for frames,run in ([4]int{0,1,19,32}) {
        edit,game:Rig_Test
        if !rig_test_init(t,&edit) {return}
        defer rig_test_destroy(&edit)
        if !rig_test_init(t,&game) {return}
        defer rig_test_destroy(&game)
        rig:=core.create(&edit.entities)
        core.add(&edit.transforms,rig,core.TRANSFORM_IDENTITY)
        core.add(&edit.meshes,rig,{mesh=mesh.id})
        animation:=ANIMATION_DEFAULT
        animation.asset,animation.preview=set.id,frames==32
        core.add(&edit.animations,rig,animation)
        rig_test_settle(&edit)
        for _ in 0..<frames {
            animation_requests_serve(&edit.requests,{},nil,&edit.playback,&edit.actions,{},
                &edit.events,&edit.modifiers,core.ref(&edit.characters),&edit.motion,core.read(&edit.animations))
            rig_test_advance(&edit,&app,{},{dt=dt})
        }
        if !testing.expect(t,test_world_copy(&game.w,&edit.w)) {return}
        for &want,i in expected {
            time:=core.Time{playing=true,tick=u64(i),dt=dt}
            animation_requests_serve(&game.requests,{},nil,&game.playback,&game.actions,time,
                &game.events,&game.modifiers,core.ref(&game.characters),&game.motion,core.read(&game.animations))
            wish:=mm.Vec3{0,0,-2} if i>=8 else mm.Vec3{}
            match_goal(&game.requests,{rig=rig,mode=1 if i>=8 else 0,velocity=wish,desired=wish})
            rig_test_advance(&game,&app,time)
            matched,ok:=animation_match(core.ref(&game.playback),rig)
            if !testing.expect(t,ok) {return}
            state:=constraint_playing(core.ref(&game.playback),rig)
            pose:=playing_pose(state,.Local)
            got:=Step{matched,{pose[state.body[.Foot_L]],pose[state.body[.Foot_R]]},state.motion}
            if run==0 {
                want=got
                if i==0 {testing.expect(t,matched.searches==1 && matched.clip==base.name_hash("fall"))}
            } else if !testing.expectf(t,got==want,"after %d Edit frames at tick %d: %v vs %v",
                frames,i,got.match,want.match) {break}
        }
        testing.expect(t,game.problems.count==0 && edit.problems.count==0)
        testing.expect_value(t,edit.playback.frame,u64(frames))
    }
}

@(test)
preview_plays_the_clip_in_the_editor_and_returns_to_its_start_when_it_stops :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"preview")
    _,mesh_id,clips_id,saved:=rig_assets(t,directory)
    if !saved {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    w:Rig_Test;if !rig_test_init(t,&w) {return};defer rig_test_destroy(&w)
    rig:=core.create(&w.entities)
    core.add(&w.transforms,rig,core.TRANSFORM_IDENTITY);core.add(&w.meshes,rig,{mesh=mesh_id})
    animation:=ANIMATION_DEFAULT;animation.asset=clips_id
    base.text_set(animation.clip[:],"lift");animation.fade,animation.loop=0,false
    core.add(&w.animations,rig,animation)
    rig_test_settle(&w)
    editor,preview:=core.Time{},core.Frame_Time{dt=0.25,alpha=1}
    upper:=mm.Quat(1)
    time :: proc(w:^Rig_Test,rig:core.Entity) -> f32 {clip_time,_,_,_:=animation_progress(core.ref(&w.playback),rig);return clip_time}
    for _ in 0..<2 {rig_test_advance(&w,&app,editor,preview)}
    testing.expect(t,time(&w,rig)==0 && playing_pose(&w.playback.states[0],.Local)[1].rotation==upper)
    core.edit(&w.animations,rig).preview=true
    rig_test_advance(&w,&app,editor,preview);rig_test_advance(&w,&app,editor,preview)
    testing.expect(t,abs(time(&w,rig)-0.5)<0.0001)
    testing.expect(t,abs(mm.quat_angle(playing_pose(&w.playback.states[0],.Local)[1].rotation,upper)-mm.PI*0.25)<0.001)
    core.edit(&w.animations,rig).preview=false
    rig_test_advance(&w,&app,editor,preview)
    testing.expect(t,time(&w,rig)==0 && mm.quat_angle(playing_pose(&w.playback.states[0],.Local)[1].rotation,upper)<0.0001)
    animation_requests_serve(&w.requests,{},nil,&w.playback,&w.actions,editor,
        &w.events,&w.modifiers,core.ref(&w.characters),&w.motion,core.read(&w.animations))
    for saved in ([2]bool{false,true}) {
        game:Rig_Test
        if !rig_test_init(t,&game) {return}
        defer rig_test_destroy(&game)
        if !testing.expect(t,test_world_copy(&game.w,&w.w)) {return}
        if saved {
            core.add(&game.progress,rig,{time=.75,speed=1,selection={clip=base.name_hash("lift")}})
            rig_test_settle(&game)
        }
        for i in 1..=2 {
            playing:=core.Time{dt=.25,playing=true}
            animation_requests_serve(&game.requests,{},nil,&game.playback,&game.actions,playing,
                &game.events,&game.modifiers,core.ref(&game.characters),&game.motion,core.read(&game.animations))
            rig_test_advance(&game,&app,playing)
            testing.expect_value(t,time(&game,rig),f32(.75) if saved else f32(i)*.25)
            testing.expect_value(t,animation_playing(core.ref(&game.playback),rig),!saved)
        }
        testing.expect_value(t,game.problems.count,0)
    }
    testing.expect_value(t,w.problems.count,0)
}

// The fixed tick of the game loop of the host advances the rig of the Rig_Test it runs.
@(private="file")
rig_frame_fixed :: proc(world,shared,editor,app:rawptr) {
    f:=cast(^Rig_Test)world
    rig_test_advance(f,cast(^host.App)app,f.time,f.frame_time)
}

// The clip of an .anim that compresses in a job does not play while it compresses: a frame that
// found it pending is played again from a copy of the World the same, with the clip ready.
@(test)
frames_played_again_while_a_clip_compressed_progress_as_they_did :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"replay")
    _,mesh_id,clips_id,saved:=rig_assets(t,directory)
    if !saved {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    p,error:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,error,platform.Error.None) {return}
    defer platform.destroy(p)
    info,described:=test_info(t,Rig_World)
    if !described {return}
    defer test_info_destroy(&info)
    info.loops[.Game][.Fixed]=rig_frame_fixed
    app:=host.App{assets=&assets,allocator=context.allocator,info=&info,platform=p}
    app.tick_dt,app.max_ticks=1.0/60,4
    if !testing.expect(t,jobs.system_init(&app.jobs,{threads=2})) {return}
    defer {host.app_content_destroy(&app);jobs.system_destroy(&app.jobs);delete(app.worlds)}
    // The World the run starts from, and the copy it is played again from.
    make_world :: proc(t:^testing.T,w:^Rig_Test,mesh,clips:base.Asset_Id) -> (rig:core.Entity,ok:bool) {
        if !rig_test_init(t,w) {return}
        rig=core.create(&w.entities)
        core.add(&w.transforms,rig,core.TRANSFORM_IDENTITY)
        core.add(&w.meshes,rig,{mesh=mesh})
        animation:=ANIMATION_DEFAULT;animation.asset=clips
        base.text_set(animation.clip[:],"lift");animation.fade,animation.loop=0,false
        core.add(&w.animations,rig,animation)
        rig_test_settle(w)
        return rig,true
    }
    played,replayed:Rig_Test
    rig,made:=make_world(t,&played,mesh_id,clips_id);defer rig_test_destroy(&played)
    _,remade:=make_world(t,&replayed,mesh_id,clips_id);defer rig_test_destroy(&replayed)
    if !made || !remade {return}
    time :: proc(w:^Rig_Test,rig:core.Entity) -> f32 {
        clip_time,_,_,_:=animation_progress(core.ref(&w.playback),rig)
        return clip_time
    }

    records:[4]host.Frame_Record
    times:[len(records)]f32
    for &record,i in records {
        host.app_game_frame(&app,&played,dt=f64(app.tick_dt),record=&record)
        times[i]=time(&played,rig)
        // The compression ends and is taken between frames, as an API call takes it.
        if i>0 {continue}
        testing.expect(t,host.content_animation_pending(&app,clips_id))
        testing.expect(t,host.content_animation_wait(&app,clips_id)!=nil)
    }
    testing.expect(t,times[0]==0 && times[len(times)-1]>0,"the clip plays once it is ready")
    for &record,i in records {
        host.app_game_frame(&app,&replayed,replay=&record)
        testing.expect_value(t,time(&replayed,rig),times[i])
    }
    testing.expect_value(t,played.problems.count+replayed.problems.count,0)
}

@(test)
shared_profiles_accept_multiple_goals_at_the_origin_and_evaluate_without_stable_allocations :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"profiles")
    skeleton,mesh,_,ok:=rig_assets(t,directory);if !ok {return}
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    ik:=IK_CONSTRAINT_DEFAULT;ik.root,ik.joint,ik.end=bone_ref("upper"),bone_ref("lower"),bone_ref("foot");ik.target=spatial_definition_point({.5,0,0})
    look:=LOOK_CONSTRAINT_DEFAULT;look.bone=bone_ref("foot");look.target=spatial_definition_point({0,0,1})
    id:=base.Asset_Id{0x533,0x999}
    other:=ik;base.text_set(other.name[:],"reach")
    if !test_character_save(t,directory,"rig",&types,id,{pose={ik={ik,other},look={look}}}) {return}
    app:host.App;app.allocator=context.allocator
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return};defer host.assets_destroy(&assets);app.assets=&assets
    defer host.app_content_destroy(&app)
    w:Clip_Test
    defer clip_test_destroy(&w)
    if !clip_test_init(t,&w,&app) {return}
    rig:=core.create(&w.entities)
    core.add(&w.transforms,rig,core.TRANSFORM_IDENTITY)
    core.add(&w.meshes,rig,{mesh=mesh});test_world_settle(&w.w)
    // A set without clips: its modifiers alone.
    player:=ANIMATION_DEFAULT;player.asset=id;core.add(&w.animations,rig,player);test_world_settle(&w.w)
    modifier(&w.requests,{rig=rig,kind=.Look,target=spatial_point({}),weight=1,enabled=true,goal=true},"foot")
    modifier(&w.requests,{rig=rig,kind=.IK,target=spatial_point({.75,.2,0}),weight=1,enabled=true,goal=true},"reach")
    clip_tick(&w,1.0/60)
    prepared:=modifier_rig(core.ref(&w.modifiers),rig)
    testing.expect_value(t,len(prepared.ik_states),2)
    testing.expect_value(t,len(playing_pose(&w.playback.states[0],.Local)),4)
    testing.expect_value(t,modifier_override(prepared,.Look,0).target.position,mm.Vec3{})
    testing.expect_value(t,modifier_override(prepared,.IK,1).target.position,mm.Vec3{.75,.2,0})
    testing.expect_value(t,w.problems.count,0)
    copy:Modifier_Runtime;core.value_copy(&copy,&w.modifiers,type_info_of(Modifier_Runtime));defer modifier_runtime_free(&copy)
    testing.expect(t,raw_data(modifier_rig(core.ref(&copy),rig).ik_states)!=raw_data(prepared.ik_states) && raw_data(modifier_rig(core.ref(&copy),rig).overrides)!=raw_data(prepared.overrides))
    before:=w.playback.binding_revision
    binding:=raw_data(prepared.ik_states)
    modifier(&w.requests,{rig=rig,kind=.IK,target=spatial_point({.6,.2,0}),weight=1,enabled=true,goal=true},"reach")
    saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
    clip_tick(&w,1.0/60)
    context=saved
    testing.expect_value(t,w.playback.binding_revision,before)
    testing.expect_value(t,modifier_override(prepared,.IK,1).target.position,mm.Vec3{.6,.2,0})
    testing.expect_value(t,raw_data(prepared.ik_states),binding)
    modifier(&w.requests,{rig=rig,kind=.Look,weight=.25,enabled=true,fade=.1},"foot")
    modifier(&w.requests,{rig=rig,kind=.IK,weight=1,enabled=false,fade=.1},"reach")
    saved=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
    for _ in 0..<8 {clip_tick(&w,1.0/60)}
    context=saved
    testing.expect_value(t,test_modifier_weight(&w.modifiers,rig,.IK,"foot"),f32(1))
    testing.expect_value(t,test_modifier_weight(&w.modifiers,rig,.IK,"reach"),f32(0))
    testing.expect(t,!modifier_states(prepared,.IK)[1].enabled)
    testing.expect_value(t,test_modifier_weight(&w.modifiers,rig,.Look,"foot"),f32(.25))
    testing.expect_value(t,modifier_override(prepared,.Look,0).target.position,mm.Vec3{})
    testing.expect_value(t,w.playback.binding_revision,before)
    testing.expect_value(t,raw_data(prepared.ik_states),binding)
    testing.expect_value(t,w.problems.count,0)
    testing.expect_value(t,w.playback.states[0].skeleton,skeleton)
    core.remove(&w.animations,rig);test_world_settle(&w.w)
    clip_tick(&w,1.0/60)
    testing.expect(t,modifier_rig(core.ref(&w.modifiers),rig).row==nil)
}

@(test)
final_world_poses_update_skin_and_sockets_in_the_same_tick_without_stable_allocations :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"physical-poses")
    _,mesh_id,_,saved:=rig_assets(t,directory)
    if !saved {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Rig_Test;if !rig_test_init(t,&w) {return};defer rig_test_destroy(&w)
    rig,socket:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.transforms,rig,core.from_math(mm.TRANSFORM_IDENTITY))
    core.add(&w.transforms,socket,core.from_math(mm.TRANSFORM_IDENTITY))
    core.add(&w.meshes,rig,{mesh=mesh_id})
    binding:=BONE_ATTACHMENT_DEFAULT;binding.rig=rig;binding.bone=bone_ref("foot");binding.offset.position={0,0,.25}
    core.add(&w.attachments,socket,binding)
    rig_test_settle(&w);rig_test_advance(&w,&app,{dt=1.0/60,playing=true})
    upper,upper_ok:=animation_bone_bind(core.ref(&w.playback),rig,bone_ref("upper"))
    foot,foot_ok:=animation_bone_bind(core.ref(&w.playback),rig,bone_ref("foot"))
    testing.expect(t,upper_ok && foot_ok)
    for iteration in 0..<4 {
        a:=mm.Transform{{2+f32(iteration),3,0},mm.quat_axis_angle({0,0,1},.5),{1,1,1}}
        b:=mm.Transform{{4+f32(iteration),1,0},mm.quat_axis_angle({0,1,0},.25),{1,1,1}}
        targets:=[]Bone_World_Target{{foot.index,b,1},{upper.index,a,1}}
        failure:=Runtime_Allocation_Failure{owner=context.allocator,remaining=0};previous_context:=context;previous_allocator:=app.allocator
        if iteration>0 {context.allocator={runtime_failure_allocator,&failure};context.temp_allocator=context.allocator;app.allocator=context.allocator}
        set:=rig_test_world_set(&w,&app,{dt=1.0/60,playing=true},rig,upper.revision,targets)
        context=previous_context;app.allocator=previous_allocator;w.cache.allocator=previous_allocator
        if iteration>0 {testing.expect_value(t,failure.calls,0)}
        testing.expect(t,set)
        actual_a,ok_a:=bone_world(core.ref(&w.poses),rig,bone_ref("upper"))
        actual_b,ok_b:=bone_world(core.ref(&w.poses),rig,bone_ref("foot"))
        testing.expect(t,ok_a && ok_b && linalg.length(actual_a.position-a.position)<.001 && linalg.length(actual_b.position-b.position)<.001)
        placed,_:=core.get(&w.transforms,socket)
        expected:=mm.transform_compose(b,binding.offset)
        testing.expect(t,linalg.length(placed.position-expected.position)<.001)
        sampled:[4]mm.Transform
        count,revision,ok:=animation_sample_pose(core.ref(&w.playback),rig,sampled[:])
        testing.expect(t,ok && count==4 && revision==upper.revision && linalg.length(sampled[foot.index].position-b.position)>1)
    }
    testing.expect(t,!rig_test_world_set(&w,&app,{dt=1.0/60,playing=true},rig,upper.revision+1,{{upper.index,mm.TRANSFORM_IDENTITY,1}}))
    stale_problem:=core.problem_find(&w.problems,rig,"animation.world_pose_binding")
    testing.expect(t,stale_problem!=nil && strings.contains(core.problem_text(stale_problem),"bind the bone again"),"a world pose through a stale handle is reported on its rig with the fix")
    testing.expect(t,!rig_test_world_set(&w,&app,{dt=1.0/60,playing=true},rig,upper.revision,{{upper.index,mm.Transform{},1}}))
    testing.expect(t,core.problem_find(&w.problems,rig,"animation.world_pose_target")!=nil,"a world pose that is not finite or not of unit rotation is refused")
    // Outside the window between the modifiers and the places a rig takes no world pose.
    rig_test_advance(&w,&app,{dt=1.0/60,playing=true})
    testing.expect(t,!rig_world_set(&w.playback,&w.poses,rig,upper.revision,{{upper.index,mm.TRANSFORM_IDENTITY,1}},&w.problems))
    testing.expect(t,core.problem_find(&w.problems,rig,"animation.world_pose")!=nil)
}

@(test)
partial_final_world_poses_blend_once_and_do_not_stretch_a_translated_chain :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"partial-physical-poses")
    _,mesh_id,_,saved:=rig_assets(t,directory)
    if !saved {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Rig_Test;if !rig_test_init(t,&w) {return};defer rig_test_destroy(&w)
    rig:=core.create(&w.entities)
    core.add(&w.transforms,rig,core.from_math(mm.TRANSFORM_IDENTITY))
    core.add(&w.meshes,rig,{mesh=mesh_id})
    rig_test_settle(&w);rig_test_advance(&w,&app,{dt=1.0/60,playing=true})
    parent,parent_ok:=animation_bone_bind(core.ref(&w.playback),rig,bone_ref("upper"))
    child,child_ok:=animation_bone_bind(core.ref(&w.playback),rig,bone_ref("lower"))
    if !testing.expect(t,parent_ok && child_ok) {return}
    original_parent,_:=bone_world(core.ref(&w.poses),rig,bone_ref("upper"))
    original_child,_:=bone_world(core.ref(&w.poses),rig,bone_ref("lower"))
    target_parent,target_child:=original_parent,original_child
    target_parent.position+={10,0,0};target_child.position+={10,0,0}
    for reversed in ([2]bool{false,true}) {
        targets:=[2]Bone_World_Target{{parent.index,target_parent,.5},{child.index,target_child,.5}}
        if reversed {targets[0],targets[1]=targets[1],targets[0]}
        rig_test_world_set(&w,&app,{dt=1.0/60,playing=true},rig,parent.revision,targets[:])
        a,_:=bone_world(core.ref(&w.poses),rig,bone_ref("upper"))
        b,_:=bone_world(core.ref(&w.poses),rig,bone_ref("lower"))
        testing.expect(t,linalg.length(a.position-original_parent.position-{5,0,0})<.001)
        testing.expect(t,linalg.length(b.position-original_child.position-{5,0,0})<.001)
        testing.expect(t,abs(linalg.length(b.position-a.position)-linalg.length(original_child.position-original_parent.position))<.001)
    }
    target_child.position={999,999,999}
    rig_test_world_set(&w,&app,{dt=1.0/60,playing=true},rig,parent.revision,{{parent.index,target_parent,1},{child.index,target_child,0}})
    zero,_:=bone_world(core.ref(&w.poses),rig,bone_ref("lower"))
    testing.expect(t,linalg.length(zero.position-original_child.position-{10,0,0})<.001)
    target_parent=original_parent;target_child=original_child
    turn:=mm.quat_axis_angle({0,0,1},.8)
    target_parent.rotation=turn*original_parent.rotation
    target_child.rotation=turn*original_child.rotation
    target_child.position=original_parent.position+mm.quat_rotate(turn,original_child.position-original_parent.position)
    rig_test_world_set(&w,&app,{dt=1.0/60,playing=true},rig,parent.revision,{{child.index,target_child,.5},{parent.index,target_parent,.5}})
    rotated,_:=bone_world(core.ref(&w.poses),rig,bone_ref("lower"))
    expected:=mm.transform_interpolate(original_child,target_child,.5)
    testing.expect(t,linalg.length(rotated.position-expected.position)<.001 && mm.quat_angle(rotated.rotation,expected.rotation)<.001)
}

// A figure, a mesh bound to it and two clips: still moves the pelvis, raise
// turns both upper arms. With body, its .skeleton keeps what detection finds.
@(private="file")
figure_assets :: proc(t:^testing.T,directory:string,body:bool) -> (mesh,clips:base.Asset_Id,bones:[]asset.Skeleton_Bone,ok:bool) {
    Row :: struct {name:string,parent:i32,at:[3]f32}
    rows:=[?]Row{
        {"root",-1,{}},{"pelvis",0,{0,1,0}},{"spine_01",1,{0,1.2,0}},{"neck_01",2,{0,1.5,0}},{"head",3,{0,1.6,0}},
        {"clavicle_l",2,{.05,1.45,0}},{"upperarm_l",5,{.2,1.45,0}},{"lowerarm_l",6,{.45,1.45,-.02}},{"hand_l",7,{.7,1.45,0}},
        {"clavicle_r",2,{-.05,1.45,0}},{"upperarm_r",9,{-.2,1.45,0}},{"lowerarm_r",10,{-.45,1.45,-.02}},{"hand_r",11,{-.7,1.45,0}},
        {"thigh_l",1,{.1,.95,0}},{"calf_l",13,{.1,.5,.02}},{"foot_l",14,{.1,.08,0}},{"ball_l",15,{.1,.02,.12}},
        {"thigh_r",1,{-.1,.95,0}},{"calf_r",17,{-.1,.5,.02}},{"foot_r",18,{-.1,.08,0}},{"ball_r",19,{-.1,.02,.12}},
    }
    bones=make([]asset.Skeleton_Bone,len(rows),context.temp_allocator)
    for row,i in rows {
        bone:=&bones[i]
        base.text_set(bone.name[:],row.name)
        path:=row.name if row.parent<0 else fmt.tprintf("%s/%s",base.text_get(bones[row.parent].path[:]),row.name)
        base.text_set(bone.path[:],path);bone.target=base.name_hash(path)
        bone.parent=row.parent;bone.rotation=1;bone.scale={1,1,1}
        bone.translation=row.at-(rows[row.parent].at if row.parent>=0 else {})
    }
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    skeleton:=base.Asset_Id{0x534,0x224}
    mesh,clips={0x534,0x225},{0x534,0x226}
    desc:=asset.Skeleton_Desc{id=skeleton,bones=bones}
    found:asset.Skeleton_Body
    parts:[len(lib.Body_Part)]asset.Skeleton_Body_Part
    if body {
        map_,detected:=asset.skeleton_body_detect(bones,lib.body_map_empty())
        count,written:=asset.skeleton_body_rows(bones,map_,&found,&parts)
        if !testing.expect(t,detected && written) {return}
        desc.body,desc.body_parts=&found,parts[:count]
    }
    vertices:=[3]asset.Vertex{{position={-1,0,0},color=0xffffffff},{position={1,0,0},color=0xffffffff},{position={0,1,0},color=0xffffffff}}
    influences:[3]asset.Skin_Vertex
    for &influence in influences {influence.weights[0]=255}
    joints:=[1]asset.Rig_Joint{{node=0,inverse_bind=1}}
    still:=[2]lib.Keyframe{{time=0,value={0,1,0,0}},{time=1,value={0,1,0,0}}}
    turn:=[2]lib.Keyframe{{time=0,value=lib.quat_vec4(mm.quat_axis_angle({0,0,1},.5))},{time=1,value=lib.quat_vec4(mm.quat_axis_angle({0,0,1},.5))}}
    upper_l,upper_r:=base.text_get(bones[6].path[:]),base.text_get(bones[10].path[:])
    ok=testing.expect_value(t,asset.skeleton_save(fmt.tprintf("%s/rig.skeleton",directory),&types,desc),asset.Error.None) &&
       testing.expect_value(t,rig_mesh_save(fmt.tprintf("%s/rig.mesh",directory),&types,{id=mesh,skeleton=skeleton,joints=joints[:]},vertices[:],{0,1,2},influences[:]),asset.Error.None) &&
       testing.expect_value(t,asset.animation_save(fmt.tprintf("%s/rig.anim",directory),&types,{id=clips,clips={
           {name="still",tracks={{target="root/pelvis",property=.Position,keys=still[:]}}},
           {name="raise",tracks={{target=upper_l,property=.Rotation,keys=turn[:]},{target=upper_r,property=.Rotation,keys=turn[:]}}},
       }}),asset.Error.None)
    return
}

// The bone of the rig with this name: the skeleton's index plus the entity at 0.
@(private="file")
figure_bone :: proc(bones:[]asset.Skeleton_Bone,name:string) -> int {
    for &bone,i in bones {if base.text_get(bone.name[:])==name {return i+1}}
    return -1
}

@(test)
body_labels_name_the_parts_and_regions_the_skeleton_keeps :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"body-labels")
    mesh_id,_,bones,saved:=figure_assets(t,directory,true);if !saved {return}
    assets:host.Assets;if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return};defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Rig_Test;if !rig_test_init(t,&w) {return};defer rig_test_destroy(&w)
    rig:=core.create(&w.entities)
    core.add(&w.transforms,rig,core.TRANSFORM_IDENTITY);core.add(&w.meshes,rig,{mesh=mesh_id});rig_test_settle(&w)
    rig_test_advance(&w,&app,{dt=1.0/60,playing=true})
    if !testing.expect_value(t,len(w.playback.states),1) {return}
    state:=&w.playback.states[0]
    hand,head:=figure_bone(bones,"hand_l"),figure_bone(bones,"head")
    // A part is one bone wherever one is named; a region is no bone.
    testing.expect_value(t,bone_resolve(state,bone_ref("@hand_l")),hand)
    testing.expect_value(t,bone_resolve(state,bone_ref("@knee_l")),figure_bone(bones,"calf_l"))
    testing.expect_value(t,bone_resolve(state,bone_ref("@head")),head)
    testing.expect_value(t,bone_resolve(state,bone_ref_part(.Foot_R)),figure_bone(bones,"foot_r"))
    testing.expect_value(t,bone_resolve(state,bone_ref("@upper_body")),-1)
    testing.expect_value(t,bone_resolve(state,bone_ref("@tail")),-1)
    testing.expect_value(t,bone_resolve(state,bone_ref("hand_l")),hand)
    // In a mask a region holds its bones, and wins over the part of its name; a depth fades it in
    // from where it starts, and several branches take the most each gives.
    Mask_Case :: struct {name:string,over:Layer_Over,shares:[]struct {bone:string,share:f32}}
    mask_cases:=[]Mask_Case{
        {"a region",{0={base.name_hash("@upper_body"),0,0}},{{"spine_01",1},{"head",1},{"hand_r",1},{"pelvis",0},{"thigh_l",0},{"root",0}}},
        {"a region over a depth",{0={base.name_hash("@upper_body"),3,0}},{{"spine_01",1.0/3},{"neck_01",2.0/3},{"clavicle_l",2.0/3},{"head",1},{"upperarm_l",1},{"pelvis",0}}},
        {"a region that wins over its part",{0={base.name_hash("@head"),0,0}},{{"neck_01",1},{"spine_01",0}}},
        {"a part over a depth",{0={base.name_hash("@shoulder_l"),2,0}},{{"upperarm_l",.5},{"lowerarm_l",1},{"hand_l",1},{"clavicle_l",0}}},
        {"two branches",{0={base.name_hash("@hand_l"),0,0},1={base.name_hash("@arm_r"),4,0}},{{"hand_l",1},{"lowerarm_l",0},{"clavicle_r",.25},{"hand_r",1},{"head",0}}},
        {"branches that leave some of the base",{0={base.name_hash("clavicle_l"),0,.8},1={base.name_hash("upperarm_l"),0,.15},2={base.name_hash("hand_l"),0,0},3={base.name_hash("spine_01"),2,.5}},
            {{"clavicle_l",.2},{"upperarm_l",.85},{"lowerarm_l",.85},{"hand_l",1},{"spine_01",.25},{"head",.5},{"pelvis",0}}},
        {"the whole pose",{},{{"root",1},{"pelvis",1},{"hand_l",1}}},
    }
    weights:=make([]f32,len(state.bindings),context.temp_allocator)
    for c in mask_cases {
        testing.expectf(t,layer_mask(state,c.over,weights),"%s: the rig has it",c.name)
        for want in c.shares {
            bone:=figure_bone(bones,want.bone) if want.bone!="root" else 0
            testing.expectf(t,abs(weights[bone]-want.share)<1e-6,"%s: %s takes %v of the layer, not %v",c.name,want.bone,weights[bone],want.share)
        }
    }
    testing.expect(t,!layer_mask(state,{0={base.name_hash("@tail"),0,0}},weights) && weights[hand]==0,"a branch the rig does not have moves nothing")
    // A world pose set on a part moves its bone.
    hand_bone,hand_bound:=animation_bone_bind(core.ref(&w.playback),rig,bone_ref("@hand_l"))
    testing.expect(t,hand_bound && rig_test_world_set(&w,&app,{dt=1.0/60,playing=true},rig,hand_bone.revision,{{hand_bone.index,{position={2,3,4},rotation=1,scale={1,1,1}},1}}))
    moved,posed:=bone_world(core.ref(&w.poses),rig,bone_ref("@hand_l"))
    testing.expect(t,posed && linalg.length(moved.position-mm.Vec3{2,3,4})<0.001)
    testing.expect_value(t,w.problems.count,0)
}

@(test)
skeleton_bone_find_takes_a_path_a_unique_name_or_a_part_of_the_body :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"body-find")
    _,_,bones,saved:=figure_assets(t,directory,false);if !saved {return}
    body,detected:=asset.skeleton_body_detect(bones,lib.body_map_empty());if !testing.expect(t,detected) {return}
    hand:=figure_bone(bones,"hand_l")-1
    testing.expect_value(t,skeleton_bone_find(bones,body,bone_ref(base.text_get(bones[hand].path[:]))),hand)
    testing.expect_value(t,skeleton_bone_find(bones,body,bone_ref("hand_l")),hand)
    testing.expect_value(t,skeleton_bone_find(bones,body,bone_ref("@hand_l")),hand)
    testing.expect_value(t,skeleton_bone_find(bones,body,bone_ref("@knee_r")),figure_bone(bones,"calf_r")-1)
    testing.expect_value(t,skeleton_bone_find(bones,lib.body_map_empty(),bone_ref("@hand_l")),-1)
    testing.expect_value(t,skeleton_bone_find(bones,body,bone_ref("@upper_body")),-1)
    testing.expect_value(t,skeleton_bone_find(bones,body,{}),-1)
}

@(test)
layers_play_over_a_region_of_the_body_without_stable_allocations :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"body-layer")
    mesh_id,clips_id,bones,saved:=figure_assets(t,directory,true);if !saved {return}
    set:=base.Asset_Id{0x5e7,0x1}
    {
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        if !test_action_set_save(t,directory,"figure",&types,set,clips_id,{test_stack_layer("raise",over="@arm_l")}) {return}
    }
    assets:host.Assets;if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return};defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    w:Rig_Test;if !rig_test_init(t,&w) {return};defer rig_test_destroy(&w)
    rig:=core.create(&w.entities)
    animation:=ANIMATION_DEFAULT;animation.asset=set
    base.text_set(animation.clip[:],"still");animation.fade=0
    core.add(&w.transforms,rig,core.TRANSFORM_IDENTITY);core.add(&w.meshes,rig,{mesh=mesh_id});core.add(&w.animations,rig,animation);rig_test_settle(&w)
    left,right:=figure_bone(bones,"upperarm_l"),figure_bone(bones,"upperarm_r")
    for iteration in 0..<3 {
        failure:=Runtime_Allocation_Failure{owner=context.allocator,remaining=0}
        previous_context:=context
        previous_allocator:=app.allocator
        if iteration>1 {context.allocator={runtime_failure_allocator,&failure};context.temp_allocator=context.allocator;app.allocator=context.allocator}
        rig_test_advance(&w,&app,{dt=1.0/60,playing=true})
        context=previous_context;app.allocator=previous_allocator;w.cache.allocator,w.characters.allocator=previous_allocator,previous_allocator
        if iteration>1 {testing.expect_value(t,failure.calls,0)}
        if !testing.expect_value(t,len(w.playback.states),1) {return}
        state:=&w.playback.states[0]
        testing.expect(t,abs(mm.quat_angle(playing_pose(state,.Local)[left].rotation,playing_topology(state).rest[left].rotation)-.5)<0.001)
        testing.expect(t,mm.quat_angle(playing_pose(state,.Local)[right].rotation,playing_topology(state).rest[right].rotation)<0.0001)
    }
    testing.expect_value(t,w.problems.count,0)
}

@(test)
body_labels_of_a_skeleton_without_body_say_how_to_give_it_one :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"body-missing")
    mesh_id,_,bones,saved:=figure_assets(t,directory,false);if !saved {return}
    assets:host.Assets;if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return};defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Rig_Test;if !rig_test_init(t,&w) {return};defer rig_test_destroy(&w)
    rig:=core.create(&w.entities)
    core.add(&w.transforms,rig,core.TRANSFORM_IDENTITY);core.add(&w.meshes,rig,{mesh=mesh_id});rig_test_settle(&w)
    rig_test_advance(&w,&app,{dt=1.0/60,playing=true})
    if !testing.expect_value(t,len(w.playback.states),1) {return}
    state:=&w.playback.states[0]
    testing.expect_value(t,bone_resolve(state,bone_ref("@hand_l")),-1)
    testing.expect_value(t,bone_resolve(state,bone_ref("hand_l")),figure_bone(bones,"hand_l"))
    testing.expect(t,len(playing_topology(state).regions)==0 && state.body=={})
    testing.expect_value(t,rig_bone_index(core.ref(&w.playback),rig,bone_ref("@hand_l")),-1)
    _,found:=rig_bone(core.ref(&w.poses),rig,bone_ref("@hand_l"))
    testing.expect(t,!found,"a part of a body the skeleton does not detect names no bone of its world pose")
}

// Rigs under cross-fades and layers, posed on the owner thread and in jobs of one rig and of five:
// each takes the same pose, and a tick whose rigs are bound takes no memory.
@(test)
rig_poses_do_not_depend_on_how_their_jobs_are_split :: proc(t:^testing.T) {
    RIGS :: 17
    directory:=base.test_folder(t,"pose-jobs")
    _,mesh_id,_,saved:=rig_assets(t,directory)
    if !saved {return}
    moves:=base.Asset_Id{0x533,0x227}
    sets:=[3]base.Asset_Id{{0x5e7,1},{0x5e7,2},{0x5e7,3}}
    {
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        turns:[4][2]lib.Keyframe
        for &keys,i in turns {keys={{time=0,value=lib.quat_vec4(1)},{time=1,value=lib.quat_vec4(mm.quat_axis_angle(linalg.normalize(mm.Vec3{1,f32(i),.5}),.4+f32(i)*.3))}}}
        slides:=[2][2]lib.Keyframe{{{time=0,value={0,-1,0,0}},{time=1,value={.5,-1,.25,0}}},{{time=0,value={0,2,0,0}},{time=1,value={-.25,2.5,0,0}}}}
        clips:=[?]asset.Animation_Clip_Desc{
            {name="lift",tracks={{target="upper",property=.Rotation,keys=turns[0][:]},{target="upper/lower",property=.Rotation,keys=turns[1][:]}}},
            {name="kick",tracks={{target="upper/lower/foot",property=.Rotation,keys=turns[2][:]},{target="upper/lower",property=.Position,keys=slides[0][:]}}},
            {name="sway",tracks={{target="upper",property=.Position,keys=slides[1][:]},{target="upper/lower/foot",property=.Rotation,keys=turns[3][:]},{target="upper",property=.Rotation,keys=turns[2][:]}}},
        }
        if !testing.expect_value(t,asset.animation_save(fmt.tprintf("%s/moves.anim",directory),&types,{id=moves,clips=clips[:]}),asset.Error.None) {return}
        // The layers a rig has: a kick over its lower bone, a sway added over the lift, or both.
        kick:=test_stack_layer("kick",over="lower",weight=.6)
        sway:=test_stack_layer("sway",weight=.5,mode=.Additive,reference=.25,reference_clip="lift")
        if !test_action_set_save(t,directory,"kick",&types,sets[0],moves,{kick}) || !test_action_set_save(t,directory,"sway",&types,sets[1],moves,{sway}) || !test_action_set_save(t,directory,"both",&types,sets[2],moves,{kick,sway}) {return}
    }
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    if !testing.expect(t,jobs.system_init(&app.jobs,{threads=3})) {return}
    defer {host.app_content_destroy(&app);jobs.system_destroy(&app.jobs)}
    if !testing.expect(t,host.content_animation_wait(&app,moves)!=nil) {return}

    names:=[3]string{"lift","kick","sway"}
    budgets:=[3]Animation_Budget_Config{{job_grain=max(u16)},{job_grain=1},{job_grain=5}}
    worlds:[3]Clip_Test
    defer for &w in worlds {if w.app!=nil {clip_test_destroy(&w)}}
    rigs:[RIGS]core.Entity
    for &w,k in worlds {
        if !clip_test_init(t,&w,&app) {return}
        w.budget=budgets[k]
        for i in 0..<RIGS {
            rig:=core.create(&w.entities);rigs[i]=rig
            core.add(&w.transforms,rig,core.TRANSFORM_IDENTITY)
            core.add(&w.meshes,rig,{mesh=mesh_id})
            animation:=ANIMATION_DEFAULT;animation.asset=moves;animation.weight=1-f32(i%4)*.2
            base.text_set(animation.clip[:],names[i%3]);animation.fade=.1;animation.speed=.5+f32(i)*.2
            if i%2==0 && i%5!=0 {animation.asset=sets[2]} else if i%2==0 {animation.asset=sets[0]} else if i%5!=0 {animation.asset=sets[1]}
            core.add(&w.animations,rig,animation)
        }
        test_world_settle(&w.w)
    }
    // Record the last three batches under the same tag, including the two ticks without
    // allocators. Every range writes its own worker ring, even when the owner helps.
    profile:=&app.profiler.profile
    if !testing.expect(t,base.profile_init(profile,{threads=jobs.worker_count(&app.jobs),zones_per_thread=512})) {return}
    defer base.profile_destroy(profile)
    defer jobs.system_profile_set(&app.jobs,nil)
    outer:=base.profile_begin(profile,jobs.OWNER,"test")
    base.profile_tag_set(outer,42)
    same,moved:=true,false
    for tick in 0..<10 {
        if tick==7 {
            app.profiler.rings_ready,app.profiler.requested=true,1
            jobs.system_profile_set(&app.jobs,profile)
        }
        saved:=context
        // The clip of some changes at the fourth tick, so they cross-fade; the last ticks are stable.
        if tick==4 {for &w in worlds {for rig,i in rigs {if i%4==1 {play_clip(&w.requests,rig,names[(i+1)%3],fade=.1)}}}}
        if tick>=8 {context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()}
        for &w in worlds {clip_tick(&w,1.0/60)}
        context=saved
        for rig in rigs {
            owner:=constraint_playing(core.ref(&worlds[0].playback),rig)
            if !testing.expect(t,owner!=nil && len(playing_pose(owner,.Sampled))==4) {return}
            moved||=playing_pose(owner,.Sampled)[2]!=playing_topology(owner).rest[2]
            for &w in worlds[1:] {
                other:=constraint_playing(core.ref(&w.playback),rig)
                same&&=other!=nil && slice.equal(playing_pose(other,.Sampled),playing_pose(owner,.Sampled)) && slice.equal(playing_pose(other,.Local),playing_pose(owner,.Local)) && other.motion==owner.motion
            }
        }
    }
    base.profile_end(outer)
    when base.PROFILE_COMPILED {
        samples,blends:=0,0
        for thread in 0..<jobs.worker_count(&app.jobs) {
            zones:[512]base.Profile_Zone
            count,_,lost:=base.profile_read_since(profile,thread,0,zones[:])
            testing.expect_value(t,lost,u64(0))
            for zone in zones[:count] {
                if zone.name=="animation.pose.sample" {samples+=1}
                else if zone.name=="animation.pose.blend" {blends+=1}
                else {continue}
                testing.expect(t,int(zone.thread)==thread && zone.tag==42)
            }
        }
        testing.expect_value(t,samples,3*(1+RIGS+(RIGS+4)/5))
        testing.expect_value(t,blends,samples)
    }
    testing.expect(t,same && moved,"a rig posed in a job takes the pose it takes on the owner thread")
    testing.expect(t,len(worlds[0].playback.work.jobs)==1 && len(worlds[1].playback.work.jobs)==jobs.worker_count(&app.jobs) && len(worlds[0].playback.track_maps)==1,"the rigs of one skeleton and content share one map, and only jobs take scratch of their own")
    for &w in worlds {testing.expect_value(t,w.problems.count,0)}
}

@(test)
attached_rigs_finish_after_their_host_even_when_sampled_first :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"attached-rigs")
    _,mesh_id,_,saved:=rig_assets(t,directory)
    if !saved {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Rig_Test
    if !rig_test_init(t,&w) {return}
    defer rig_test_destroy(&w)
    child,host_rig:=core.create(&w.entities),core.create(&w.entities)
    for e in ([2]core.Entity{child,host_rig}) {
        core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
        core.add(&w.meshes,e,{mesh=mesh_id})
    }
    attachment:=BONE_ATTACHMENT_DEFAULT
    attachment.rig,attachment.bone=host_rig,bone_ref("foot")
    core.add(&w.attachments,child,attachment)
    rig_test_settle(&w)
    prepare :: proc(w:^Rig_Test,app:^host.App) {
        animation_prepare(core.read(&w.animations),core.read(&w.attachments),nil,core.read(&w.meshes),
            core.read(&w.skins),&w.modifiers,&w.playback,&w.characters,&w.cache,app,&w.problems)
    }
    mesh:=host.assets_mesh(&assets,mesh_id)
    if !testing.expect(t,mesh!=nil && !mesh.failed) {return}
    mesh.arriving=true
    prepare(&w,&app)
    testing.expect(t,len(w.playback.rigs)==2 && animation_rig_waits(core.ref(&w.playback),host_rig) &&
        core.problem_find(&w.problems,child,"animation.attachment_rig")==nil)
    mesh.arriving=false
    assets.structure+=1
    for socket in ([2]bool{false,true}) {
        if socket {
            value:=core.edit(&w.attachments,child)
            value.bone={}
            base.text_set(value.socket[:],"sole")
            rig_test_settle(&w)
        }
        prepare(&w,&app)
        pose:=mm.TRANSFORM_IDENTITY
        pose.position={2,4,8} if socket else {1,3,5}
        rig_test_advance(&w,&app,{dt=.1,playing=true})
        foot,_:=animation_bone_bind(core.ref(&w.playback),host_rig,bone_ref("foot"))
        rig_test_world_set(&w,&app,{dt=.1,playing=true},host_rig,foot.revision,{{foot.index,pose,1}})
        if !testing.expect(t,len(w.playback.states)==2 &&
            w.playback.states[0].entity==child) {return}
        attached:=&w.playback.states[0]
        testing.expect_value(t,playing_pose(attached,.World)[0].position,pose.position)
    }
    testing.expect_value(t,w.problems.count,0)
}

// attach moves a Bone_Attachment to another socket of its rig, at once or over a blend that starts
// where it was and follows the bone; an empty socket takes it back to its own. A socket the skeleton
// does not have, a blend out of range and an entity without a Bone_Attachment are problems, and the
// entity stays where its Bone_Attachment says.
@(test)
attach_switches_the_socket_of_a_bone_attachment_at_once_or_over_a_blend :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"attach-switch")
    _,mesh_id,_,saved:=rig_assets(t,directory)
    if !saved {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Rig_Test
    if !rig_test_init(t,&w) {return}
    defer rig_test_destroy(&w)
    rig,held,bare:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.transforms,rig,core.TRANSFORM_IDENTITY)
    core.add(&w.meshes,rig,{mesh=mesh_id})
    core.add(&w.transforms,held,core.TRANSFORM_IDENTITY)
    attachment:=BONE_ATTACHMENT_DEFAULT
    attachment.rig=rig
    base.text_set(attachment.socket[:],"belt")
    core.add(&w.attachments,held,attachment)
    rig_test_settle(&w)
    // The upper bone is at 2 m with the belt half a metre to its side; the foot, with the sole, at 0.
    BELT,SOLE :: [3]f32{0.5,2,0},[3]f32{0,0,0}
    Step :: struct {socket:string,blend:f32,entity:core.Entity,at:[3]f32,problem:string,what:string}
    steps:=[]Step{
        {what="it rests at the socket of its Bone_Attachment",at=BELT},
        {socket="sole",what="switched at once",at=SOLE},
        {socket="sole",what="asked again, it stays",at=SOLE},
        {socket="",blend=0.2,what="back over 0.2 s: halfway after 0.1 s, from where it was",at={0.25,1,0}},
        {socket="",blend=0.2,what="and there after 0.2 s",at=BELT},
        {socket="sole",blend=0.5,what="a blend longer than 0.2 s is refused",at=BELT,problem="animation.attach"},
        {socket="nope",what="a socket the skeleton does not have leaves it at its own",at=BELT,problem="animation.attach_socket"},
        {socket="sole",entity=bare,what="an entity without a Bone_Attachment",at=BELT,problem="animation.attach"},
    }
    for s,i in steps {
        target:=s.entity if s.entity!=core.NONE else held
        animation_prepare(core.read(&w.animations),core.read(&w.attachments),core.read(&w.sockets),core.read(&w.meshes),
            core.read(&w.skins),&w.modifiers,&w.playback,&w.characters,&w.cache,&app,&w.problems)
        if i>0 {attach(&w.requests,target,s.socket,s.blend)}
        time:=core.Time{dt=.1,playing=true,tick=u64(i)}
        animation_sample(
            {core.read(&w.animations),nil,core.read(&w.attachments),core.read(&w.progress),nil,
                &w.played,&w.transforms,core.read(&w.parents),{},core.read(&w.labels),
                core.read(&w.targets),core.read(&w.remotes),{}},
            {&w.requests,&w.events,&w.modifiers,&w.playback,&w.characters,&w.cache,&w.actions,
                &w.motion,&w.sources},
            {ANIMATION_BUDGET_CONFIG_DEFAULT,{},{sockets=&w.sockets},nil,nil,nil},
            &app,time,{},core.CLOCK_DEFAULT,&w.problems)
        animation_finish(&w.playback,rig_test_inputs(&w,time))
        rig_test_settle(&w)
        placed,_:=core.get(&w.transforms,held)
        testing.expectf(t,linalg.length(placed.position-s.at)<1e-4,"%s: at %v, not %v",s.what,placed.position,s.at)
        if s.problem!="" {
            testing.expectf(t,core.problem_find(&w.problems,target,s.problem)!=nil,"%s: %s",s.what,s.problem)
        } else {
            testing.expectf(t,w.problems.count==0,"%s: %v",s.what,core.problems_list(&w.problems))
        }
        w.problems={}
    }
    testing.expect(t,core.count(&w.sockets)==1,"what was asked of an entity without a Bone_Attachment is let go")
}

// The end that decides an entity says the socket it is at (Attachment_Socket), and every other end
// takes it from there: a client asks only for what it decides or what the body it predicts holds.
@(test)
attach_is_decided_by_the_end_that_decides_the_entity_or_its_rig :: proc(t:^testing.T) {
    Case :: struct {name:string,held,body,playing,enabled,kept:bool}
    for c in ([]Case{
        {"its own",false,false,true,true,true},
        {"held by the body it predicts",true,false,true,true,true},
        {"held by the body of another",true,true,true,true,false},
        {"turned off",false,false,true,false,false},
        {"in the editor",false,false,false,true,false},
    }) {
        w:Rig_Test
        if !rig_test_init(t,&w) {return}
        defer rig_test_destroy(&w)
        body,held:=core.create(&w.entities),core.create(&w.entities)
        attachment:=BONE_ATTACHMENT_DEFAULT
        attachment.rig,attachment.enabled=body,c.enabled
        core.add(&w.attachments,held,attachment)
        if c.held {core.add(&w.remotes,held,core.Remote{})}
        if c.body {core.add(&w.remotes,body,core.Remote{})}
        rig_test_settle(&w)
        take :: proc(w:^Rig_Test,playing:bool) -> bool {
            changed:=attaches_take(&w.sockets,&w.requests,core.read(&w.attachments),core.read(&w.remotes),{},playing,&w.problems)
            rig_test_settle(w)
            return changed
        }
        attach(&w.requests,held,"",.1)
        testing.expectf(t,!take(&w,c.playing) && core.count(&w.sockets)==0,"%s: at rest already",c.name)
        attach(&w.requests,held,"hand",.1)
        attach(&w.requests,held,"hand",.1)
        testing.expect_value(t,take(&w,c.playing),c.kept)
        row,has:=core.get(&w.sockets,held)
        testing.expectf(t,has==c.kept && (!has || base.text_get(row.socket[:])=="hand" && row.blend==.1),"%s: %v",c.name,row)
        attach(&w.requests,held,"hand")
        testing.expectf(t,!take(&w,c.playing),"%s: it is there",c.name)
        testing.expect_value(t,w.problems.count,0)
        if !c.kept {continue}
        core.edit(&w.attachments,held).enabled=false
        rig_test_settle(&w)
        take(&w,c.playing)
        testing.expectf(t,core.has(&w.sockets,held)==c.held,"%s: turned off, its owner lets go of it",c.name)
    }
}

// A change of the socket of a Bone_Attachment blends over its blend from where it was. Through a
// span of an action of its rig named follow_span it holds on follow_bone where it was when the span
// began, whatever its socket says, and at the end of the span blends to its socket.
@(test)
bone_attachments_blend_a_change_of_socket_and_hold_on_a_bone_through_a_span :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"attach-follow")
    _,mesh_id,_,saved:=rig_assets(t,directory)
    if !saved {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Rig_Test
    if !rig_test_init(t,&w) {return}
    defer rig_test_destroy(&w)
    rig,held:=core.create(&w.entities),core.create(&w.entities)
    core.add(&w.transforms,rig,core.TRANSFORM_IDENTITY)
    core.add(&w.meshes,rig,{mesh=mesh_id})
    core.add(&w.transforms,held,core.TRANSFORM_IDENTITY)
    for e in ([2]core.Entity{rig,held}) {
        core.add(&w.worlds,e,{transform=mm.TRANSFORM_IDENTITY,previous=mm.TRANSFORM_IDENTITY})
    }
    draws:erender.Draw_Transforms;defer erender.draw_transforms_free(&draws)
    attachment:=BONE_ATTACHMENT_DEFAULT
    attachment.rig,attachment.blend=rig,.2
    base.text_set(attachment.socket[:],"belt")
    base.text_set(attachment.follow_span[:],"LockScabbardOnHip")
    attachment.follow_bone=bone_ref("upper")
    core.add(&w.attachments,held,attachment)
    rig_test_settle(&w)
    BELT,SOLE,HALF :: [3]f32{0.5,2,0},[3]f32{0,0,0},[3]f32{0.25,1,0}
    Step :: struct {socket:string,span:bool,at:[3]f32,what:string}
    steps:=[]Step{
        {socket="belt",at=BELT,what="it rests at its socket"},
        {socket="sole",at=HALF,what="a change of its socket is halfway after 0.1 s of its 0.2 s blend"},
        {socket="sole",at=SOLE,what="and there after 0.2 s"},
        {socket="sole",span=true,at=SOLE,what="the span begins where it is"},
        {socket="belt",span=true,at=SOLE,what="through the span it holds on the bone, whatever its socket"},
        {socket="belt",at=HALF,what="the end of the span blends it to its socket"},
        {socket="belt",at=BELT,what="and it is there after its blend"},
    }
    span:=base.name_hash("LockScabbardOnHip")
    for s,i in steps {
        if config,_:=core.get(&w.attachments,held);base.text_get(config.socket[:])!=s.socket {
            base.text_set(core.edit(&w.attachments,held).socket[:],s.socket);rig_test_settle(&w)
        }
        time:=core.Time{dt=.1,playing=true}
        animation_prepare(core.read(&w.animations),core.read(&w.attachments),nil,core.read(&w.meshes),
            core.read(&w.skins),&w.modifiers,&w.playback,&w.characters,&w.cache,&app,&w.problems)
        rig_test_sample(&w,&app,time)
        if s.span {
            if len(w.actions.rows)<=int(core.entity_index(rig)) {resize(&w.actions.rows,int(core.entity_index(rig))+1)}
            if len(w.actions.states)==0 {append(&w.actions.states,Action_State{entity=rig,plan=-1})}
            w.actions.rows[core.entity_index(rig)]=1
            active:=&w.actions.states[0]
            action_windows_size(&w.actions,active,&active.slots[0],1)
            w.actions.windows[active.slots[0].window_start].name=span
        } else if len(w.actions.windows)>0 {w.actions.windows[0].name=0}
        testing.expect_value(t,in_span(core.ref(&w.actions),rig,"LockScabbardOnHip"),s.span)
        animation_finish(&w.playback,rig_test_inputs(&w,time))
        placed,_:=core.get(&w.transforms,held)
        testing.expectf(t,linalg.length(placed.position-s.at)<1e-4,"%s: at %v, not %v",s.what,placed.position,s.at)
        from:=steps[max(i-1,0)].at
        for alpha in ([3]f32{0,.5,1}) {
            animation_draw_poses(&w.poses,core.ref(&w.playback),core.ref(&w.modifiers),
                core.read(&w.drivers),core.read(&w.attachments),core.read(&w.transforms),
                core.read(&w.parents),core.read(&w.worlds),&draws,{alpha=alpha},&w.problems,time,nil,nil,{})
            shown:=core.entity_map_get(&draws.roots,held)
            expected:=linalg.lerp(from,s.at,alpha)
            testing.expectf(t,shown!=nil && linalg.length(shown.transform.position-expected)<1e-4,
                "%s at alpha %v: expected %v",s.what,alpha,expected)
        }
        testing.expectf(t,w.problems.count==0,"%s: %v",s.what,core.problems_list(&w.problems))
    }
}

@(test)
pose_ops_compose_in_local_and_model_space_before_sockets_are_placed :: proc(t:^testing.T) {
    directory:=base.test_folder(t,"pose-ops")
    _,mesh,_,saved:=rig_assets(t,directory)
    if !saved {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=directory})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Rig_Test
    if !rig_test_init(t,&w) {return}
    defer rig_test_destroy(&w)
    rig:=core.create(&w.entities)
    model:=mm.Transform{{10,2,3},mm.quat_axis_angle({0,0,1},mm.PI/2),{2,1,1}}
    core.add(&w.transforms,rig,core.from_math(model))
    core.add(&w.meshes,rig,{mesh=mesh})
    rig_test_settle(&w)
    clock:=core.Time{dt=1.0/60,playing=true}
    rig_test_advance(&w,&app,clock)
    upper,bound:=animation_bone_bind(core.ref(&w.playback),rig,bone_ref("upper"))
    foot,foot_bound:=animation_bone_bind(core.ref(&w.playback),rig,bone_ref("foot"))
    if !testing.expect(t,bound && foot_bound) {return}
    rig_test_sample(&w,&app,clock)
    inputs:=rig_test_inputs(&w,clock)
    if !testing.expect(t,animation_constrain(&w.playback,inputs)) {return}
    ops:=[4]Pose_Op{
        {bone=upper.index,kind=.Override,space=.Model,channels={.Translation},
         translation={1,3,0},weight=1},
        {bone=upper.index,kind=.Additive,channels={.Translation},
         translation={2,0,0},weight=.5},
        {bone=foot.index,kind=.Additive,channels={.Rotation},
         rotation=mm.quat_axis_angle({0,0,1},.4),weight=1},
        {bone=foot.index,kind=.Aim,space=.Model,translation={3,1,0},
         forward=mm.FORWARD,weight=1},
    }
    state:=constraint_playing(core.ref(&w.playback),rig)
    before:=state.world[upper.index]
    invalid:=ops
    invalid[3].bone=0
    testing.expect(t,!rig_pose_ops(&w.playback,&w.poses,rig,upper.revision,invalid[:],&w.problems))
    testing.expect_value(t,state.world[upper.index],before)
    failed_alloc:=Runtime_Allocation_Failure{owner=context.allocator,remaining=0}
    prior:=context
    context.allocator={runtime_failure_allocator,&failed_alloc}
    context.temp_allocator=context.allocator
    applied:=rig_pose_ops(&w.playback,&w.poses,rig,upper.revision,ops[:],&w.problems)
    context=prior
    testing.expect(t,applied && failed_alloc.calls==0)
    animation_place_poses(&w.playback,inputs)
    upper_world,up_ok:=bone_world(core.ref(&w.poses),rig,bone_ref("upper"))
    foot_world,foot_ok:=bone_world(core.ref(&w.poses),rig,bone_ref("foot"))
    sole,sole_ok:=socket_world(core.ref(&w.poses),rig,"sole")
    testing.expect(t,up_ok && foot_ok && sole_ok)
    testing.expect(t,linalg.length(upper_world.position-mm.transform_point(model,{2,3,0}))<1e-5)
    testing.expect(t,linalg.length(foot_world.position-mm.transform_point(model,{2,1,0}))<1e-5)
    testing.expect(t,linalg.length(mm.quat_forward(foot_world.rotation)-mm.quat_rotate(model.rotation,{1,0,0}))<1e-5)
    testing.expect_value(t,sole,foot_world)
    testing.expect(t,!rig_pose_ops(&w.playback,&w.poses,rig,upper.revision,ops[:],&w.problems))
}
