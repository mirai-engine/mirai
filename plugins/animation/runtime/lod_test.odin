package anim

import "base:runtime"
import "core:fmt"
import "core:math/linalg"
import "core:slice"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import "mirai:std/ai"
import lib "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"

@(private="file")
LOD_DT :: f32(1.0/60)
// Where the socket of the foot of the rigs is from it.
@(private="file")
LOD_SOLE :: mm.Transform{{0,-0.25,0.5},1,{1,1,1}}

@(private)
Lod_Assets :: struct {
    app:host.App,
    mesh,other_mesh,walk,tail:base.Asset_Id,
}

// A column of three bones (upper, lower, foot) in two skeletons of the same names, a mesh bound
// to each, and a looping walk that turns the upper bone, carries it forward as root motion and
// crosses two markers a second.
@(private)
lod_assets :: proc(t:^testing.T,a:^Lod_Assets,name:string,spans:[]asset.Animation_Marker_Desc=nil) -> bool {
    directory:=base.test_folder(t,name)
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    bones:=[3]asset.Skeleton_Bone{{parent=-1,translation={0,2,0},rotation=1,scale={1,1,1}},{parent=0,translation={0,-1,0},rotation=1,scale={1,1,1}},{parent=1,translation={0,-1,0},rotation=1,scale={1,1,1}}}
    paths:=[3]string{"upper","upper/lower","upper/lower/foot"}
    names:=[3]string{"upper","lower","foot"}
    for &bone,i in bones {base.text_set(bone.path[:],paths[i]);base.text_set(bone.name[:],names[i]);bone.target=base.name_hash(paths[i])}
    skeletons:=[2]base.Asset_Id{{0x10d,1},{0x10d,2}}
    a.mesh,a.other_mesh,a.walk={0x10d,3},{0x10d,4},{0x10d,5}
    vertices:=[3]asset.Vertex{{position={-1,0,0},color=0xffffffff},{position={1,0,0},color=0xffffffff},{position={0,1,0},color=0xffffffff}}
    influences:[3]asset.Skin_Vertex
    for &influence in influences {influence.weights[0]=255}
    joints:=[1]asset.Rig_Joint{{node=0,inverse_bind=1}}
    turn:=[3]lib.Keyframe{{time=0,value=lib.quat_vec4(1)},{time=.5,value=lib.quat_vec4(mm.quat_axis_angle({1,0,0},.8))},{time=1,value=lib.quat_vec4(1)}}
    ahead:=[2]lib.Keyframe{{time=0,value={0,2,0,0}},{time=1,value={0,2,-1.5,0}}}
    markers:=[2]asset.Animation_Marker_Desc{{time=.25,name="step"},{time=.75,name="step"}}
    tracks:=[2]asset.Animation_Track_Desc{{target="upper",property=.Rotation,keys=turn[:]},{target="upper",property=.Position,keys=ahead[:]}}
    clip:=asset.Animation_Clip_Desc{name="walk",tracks=tracks[:],markers=markers[:]}
    if spans!=nil {clip.markers=spans}
    base.text_set(clip.root.bone[:],"upper");clip.root.translation=true
    sole:=asset.Skeleton_Socket{offset=LOD_SOLE}
    base.text_set(sole.name[:],"sole");base.text_set(sole.bone[:],"upper/lower/foot")
    for skeleton,i in skeletons {
        if !testing.expect_value(t,asset.skeleton_save(fmt.tprintf("%s/rig%d.skeleton",directory,i),&types,{id=skeleton,bones=bones[:],sockets={sole}}),asset.Error.None) {return false}
        mesh:=a.mesh if i==0 else a.other_mesh
        if !testing.expect_value(t,rig_mesh_save(fmt.tprintf("%s/rig%d.mesh",directory,i),&types,{id=mesh,skeleton=skeleton,joints=joints[:]},vertices[:],{0,1,2},influences[:]),asset.Error.None) {return false}
    }
    if !testing.expect_value(t,asset.animation_save(fmt.tprintf("%s/walk.anim",directory),&types,{id=a.walk,clips={clip}}),asset.Error.None) {return false}
    chain:=BONE_DYNAMICS_DEFAULT
    chain.roots,chain.tips={bone_ref("upper")},{bone_ref("foot")}
    chain.settings.force={12,0,0}
    base.text_set(chain.name[:],"tail")
    a.tail={0x10d,6}
    if !test_character_save(t,directory,"tail",&types,a.tail,
        {info={animation=a.walk},pose={dynamics={chain}}}) {return false}
    a.app={assets=new(host.Assets),allocator=context.allocator}
    if !testing.expect(t,host.assets_init(a.app.assets,{root=directory})) {return false}
    return testing.expect(t,host.content_animation_wait(&a.app,a.walk)!=nil)
}

@(private)
lod_assets_destroy :: proc(a:^Lod_Assets) {
    host.app_content_destroy(&a.app)
    if a.app.assets!=nil {host.assets_destroy(a.app.assets);free(a.app.assets)}
}

// A rig that walks at x on the ground, showing mesh; with optional bone dynamics down its column.
@(private="file")
lod_rig :: proc(f:^Clip_Test,a:^Lod_Assets,x:f32,dynamics:=false,mesh:base.Asset_Id={},animated:=true) -> core.Entity {
    rig:=core.create(&f.entities)
    place:=core.TRANSFORM_IDENTITY;place.position={x,0,0}
    core.add(&f.transforms,rig,place)
    core.add(&f.meshes,rig,{mesh=mesh if mesh!={} else a.mesh})
    animation:=ANIMATION_DEFAULT;animation.asset=a.walk;animation.root_motion=.Extract;animation.fade=0
    if dynamics {animation.asset=a.tail}
    if animated {core.add(&f.animations,rig,animation)}
    test_world_settle(&f.w)
    return rig
}

// One fixed tick of the animation, as the loop runs it: the rigs, the sample and the finish.
@(private="file")
lod_step :: proc(f:^Clip_Test,tick:u64,resimulating:=false) {
    f.time.tick,f.time.resimulating=tick,resimulating
    test_world_settle(&f.w)
    clear(&f.events.items)
    clip_tick(f,LOD_DT)
}

// Fails the test with each problem the world reported.
@(private="file")
lod_problems :: proc(t:^testing.T,f:^Clip_Test,loc:=#caller_location) {
    for &problem in core.problems_list(f.problems) {
        testing.expectf(t,false,"%s: %s",base.text_get(problem.code[:]),base.text_get(problem.text[:]),loc=loc)
    }
}

@(private="file")
lod_source :: proc(f:^Clip_Test,at:mm.Vec3) {f.simulation.items[0]={position=at,ahead=at};f.simulation.count=1}

@(private="file")
lod_markers :: proc(f:^Clip_Test,rig:core.Entity) -> (count:int) {
    for event in f.events.items {if event.entity==rig && event.kind==.Marker {count+=1}}
    return
}

// How far the foot of a rig is from where its clips put it: what its modifiers moved it.
@(private="file")
lod_foot_offset :: proc(state:^Playing) -> f32 {
    shown,sampled:[4]mm.Transform
    copy(shown[:],playing_pose(state,.Local));copy(sampled[:],playing_pose(state,.Sampled))
    shown[0],sampled[0]=mm.TRANSFORM_IDENTITY,mm.TRANSFORM_IDENTITY
    if !lib.pose_world(playing_topology(state).parents[:],shown[:],shown[:]) || !lib.pose_world(playing_topology(state).parents[:],sampled[:],sampled[:]) {return max(f32)}
    return linalg.length(shown[3].position-sampled[3].position)
}

// Near the sources a rig is posed with its modifiers in every tick; past cosmetic_distance its
// bone dynamics stop while it is still posed; past twice cadence_near it is posed only on the ticks of
// its cadence (ai.cadence_period), and its clock, markers and root motion still run every tick,
// as those of the same rig in a world without sources; a stable tick takes no memory.
@(test)
rigs_are_posed_by_their_distance_to_the_simulation_sources :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-distance") {return};defer lod_assets_destroy(a)
    Case :: struct {x:f32,period:u32,plain:bool}
    cases:=[3]Case{{x=5,period=1},{x=30,period=1,plain=true},{x=100,period=5,plain=true}}
    lodded,full:Clip_Test
    if !clip_test_init(t,&lodded,&a.app) || !clip_test_init(t,&full,&a.app) {return}
    defer {clip_test_destroy(&lodded);clip_test_destroy(&full)}
    rigs:[3]core.Entity
    for c,i in cases {rigs[i]=lod_rig(&lodded,a,c.x,dynamics=true);lod_rig(&full,a,c.x,dynamics=true)}
    lod_source(&lodded,{})
    TICKS :: 40
    posed,markers:[3]int
    last:[3][4]mm.Transform
    for tick in 0..<u64(TICKS) {
        // The last ticks are stable: they take no memory.
        saved:=context
        if tick>=TICKS-8 {context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()}
        lod_step(&lodded,tick);lod_step(&full,tick)
        context=saved
        for c,i in cases {
            state,reference:=constraint_playing(core.ref(&lodded.playback),rigs[i]),constraint_playing(core.ref(&full.playback),rigs[i])
            if !testing.expect(t,state!=nil && reference!=nil && len(playing_pose(state,.Sampled))==4) {return}
            testing.expectf(t,state.lod.period==c.period && state.lod.plain==c.plain,"rig at %.0f m, tick %d: %v",c.x,tick,state.lod)
            testing.expectf(t,state.time==reference.time && state.motion==reference.motion && state.motion.translation!={},"rig at %.0f m, tick %d: its clock and root motion run every tick",c.x,tick)
            testing.expectf(t,lod_markers(&lodded,rigs[i])==lod_markers(&full,rigs[i]),"rig at %.0f m, tick %d: its markers are crossed every tick",c.x,tick)
            markers[i]+=lod_markers(&lodded,rigs[i])
            due:=tick==0 || ai.cadence_due(tick,u64(core.entity_index(rigs[i])),u64(c.period))
            if due {
                posed[i]+=1
                testing.expectf(t,slice.equal(playing_pose(state,.Sampled)[1:],playing_pose(reference,.Sampled)[1:]),"rig at %.0f m, tick %d: posed as in full",c.x,tick)
            } else {
                testing.expectf(t,state.lod.skip && slice.equal(playing_pose(state,.Sampled)[1:],last[i][1:]),"rig at %.0f m, tick %d: keeps its last pose",c.x,tick)
            }
            copy(last[i][:],playing_pose(state,.Sampled))
            offset:=lod_foot_offset(state)
            if c.plain {testing.expectf(t,offset<1e-5,"rig at %.0f m, tick %d: its tail is off (%f)",c.x,tick,offset)} else if tick>4 {testing.expectf(t,offset>1e-3,"rig at %.0f m, tick %d: its tail swings (%f)",c.x,tick,offset)}
        }
    }
    testing.expectf(t,posed[0]==TICKS && posed[1]==TICKS && posed[2]<TICKS/3,"poses by rig: %v",posed)
    testing.expectf(t,markers[0]>0 && markers[0]==markers[2],"markers by rig: %v",markers)
    lod_problems(t,&lodded)
}

// A far rig that gameplay reads (Pose_Read, a Bone_Attachment, hit zones, a camera or eye bone) is posed with all its
// modifiers in every tick, from the tick the component is on: none waits for a tick.
@(test)
a_rig_gameplay_reads_runs_in_full_at_any_distance :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-read") {return};defer lod_assets_destroy(a)
    Read :: enum {Pose_Read,Attachment,Zones,Camera,Eye}
    for read in Read {
        f:Clip_Test
        if !clip_test_init(t,&f,&a.app) {return}
        defer clip_test_destroy(&f)
        rig:=lod_rig(&f,a,100,dynamics=true)
        lod_source(&f,{})
        if read==.Attachment {
            hitbox:=core.create(&f.entities)
            core.add(&f.transforms,hitbox,core.TRANSFORM_IDENTITY)
            attachment:=BONE_ATTACHMENT_DEFAULT;attachment.rig,attachment.bone=rig,bone_ref("foot")
            core.add(&f.attachments,hitbox,attachment)
        }
        if read==.Zones {core.add(&f.zone_sets,rig,Hit_Zone_Set{})}
        if read==.Pose_Read {core.add(&f.reads,rig,Pose_Read{})}
        if read==.Camera {
            camera:=core.create(&f.entities)
            core.add(&f.transforms,camera,core.TRANSFORM_IDENTITY)
            driver:=CAMERA_BONE_DRIVER_DEFAULT;driver.rig,driver.bone=rig,bone_ref("foot")
            core.add(&f.drivers,camera,driver)
        }
        if read==.Eye {
            eye:=VIEWMODEL_EYE_DEFAULT
            eye.rig,eye.bone=rig,bone_ref("foot")
            core.add(&f.eyes,rig,eye)
        }
        for tick in 0..<u64(20) {
            lod_step(&f,tick)
            state:=constraint_playing(core.ref(&f.playback),rig)
            if !testing.expect(t,state!=nil) {return}
            testing.expectf(t,state.lod==Rig_Lod{} && state.finished==f.playback.frame,"%v, tick %d: %v",read,tick,state.lod)
            if tick>4 {testing.expectf(t,lod_foot_offset(state)>1e-3,"%v, tick %d: its tail swings",read,tick)}
        }
        lod_problems(t,&f)
    }
}

// A far rig another one aims at (a bone or a socket of its pose) is posed without Pose_Read: in every
// tick for a motion target, whose root motion runs in every tick, also where nothing is drawn, and in
// the ticks of the rig that aims for a modifier of it.
@(test)
a_far_rig_another_one_aims_at_is_posed_for_it :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-aimed") {return};defer lod_assets_destroy(a)
    Aim :: enum {None,Motion,Motion_Off,Near_Modifier,Far_Modifier}
    for aim in Aim {
        f:Clip_Test
        if !clip_test_init(t,&f,&a.app) {return}
        defer clip_test_destroy(&f)
        aimed:=lod_rig(&f,a,100)
        aiming:=lod_rig(&f,a,101 if aim==.Far_Modifier else 5,dynamics=true)
        lod_source(&f,{})
        lod_step(&f,0)
        #partial switch aim {
        case .Motion,.Motion_Off:
            append(&f.motion.targets,Motion_Target_Entry{entity=aiming,target={target=spatial_bone(aimed,"foot"),enabled=aim==.Motion}})
        case .Near_Modifier,.Far_Modifier:
            rig:=modifier_rig(core.ref(&f.modifiers),aiming)
            if !testing.expect(t,rig.row!=nil && len(rig.overrides)>0) {return}
            rig.overrides[0]={rig=aiming,name=1,target=spatial_socket(aimed,"sole"),weight=1,enabled=true,goal=true}
        }
        inputs:=Animation_Sample_Lod{budget=f.budget,sources=core.ref(&f.simulation)}
        full,together:=0,0
        for tick in 1..<u64(31) {
            f.time.tick=tick
            lod_decide(&f.playback,&f.modifiers,core.ref(&f.motion),inputs,&f.transforms,core.read(&f.parents),f.time,true,nil)
            here,there:=lod_of(&f.playback,rig_find(&f.playback,aiming)),lod_of(&f.playback,rig_find(&f.playback,aimed))
            full+=int(!there.skip)
            together+=int(here.skip || !there.skip)
        }
        switch aim {
        case .None,.Motion_Off: testing.expectf(t,full<15,"%v: posed in %d of 30 ticks",aim,full)
        case .Motion,.Near_Modifier: testing.expectf(t,full==30,"%v: posed in %d of 30 ticks",aim,full)
        case .Far_Modifier: testing.expectf(t,full<30 && together==30,"%v: posed in %d of 30 ticks, %d with the rig that aims",aim,full,together)
        }
        lod_decide(&f.playback,&f.modifiers,core.ref(&f.motion),inputs,&f.transforms,core.read(&f.parents),f.time,false,nil)
        testing.expectf(t,lod_of(&f.playback,rig_find(&f.playback,aimed)).skip==(aim!=.Motion),"%v: where nothing is drawn",aim)
    }
}

// A rig that takes the pose of a far one (Pose_Source) is posed on the ticks of that one, whatever
// its own distance: it never misses its pose.
@(test)
a_follower_is_posed_on_the_ticks_of_its_leader :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-follow") {return};defer lod_assets_destroy(a)
    f:Clip_Test
    if !clip_test_init(t,&f,&a.app) {return}
    defer clip_test_destroy(&f)
    leader:=lod_rig(&f,a,100)
    // A finished pose of the same skeleton is shared without a rig: this one is of another.
    follower:=lod_rig(&f,a,5,mesh=a.other_mesh,animated=false)
    core.add(&f.sources,follower,{rig=leader})
    lod_source(&f,{})
    posed:=0
    for tick in 0..<u64(30) {
        lod_step(&f,tick)
        body,head:=constraint_playing(core.ref(&f.playback),leader),constraint_playing(core.ref(&f.playback),follower)
        if !testing.expect(t,body!=nil && head!=nil && head.leader==leader) {return}
        testing.expectf(t,head.lod==body.lod && head.finished==body.finished,"tick %d: %v and %v",tick,head.lod,body.lod)
        if !body.lod.skip {posed+=1}
    }
    testing.expectf(t,posed>0 && posed<30,"the leader skips some ticks (%d posed)",posed)
    testing.expectf(t,core.problem_find(f.problems,follower,"animation.follow_rig")==nil && f.problems.count==0,"%d problems",f.problems.count)
}

// Between two of its poses a rig holds the last one, carried with its entity. After every tick,
// skipped or not, Previous is the pose the tick before left, so the frames between the ticks draw
// it from there to Local, as they draw its entity: neither back and forth nor a tick ahead.
@(test)
a_rig_between_its_poses_holds_its_pose_and_moves_with_its_entity :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-hold") {return};defer lod_assets_destroy(a)
    f:Clip_Test
    if !clip_test_init(t,&f,&a.app) {return}
    defer clip_test_destroy(&f)
    rig:=lod_rig(&f,a,100)
    lod_source(&f,{})
    skipped:=0
    held:[4]mm.Transform
    for tick in 0..<u64(30) {
        core.edit(&f.transforms,rig).position.x=100+f32(tick)*.05
        lod_step(&f,tick)
        state:=constraint_playing(core.ref(&f.playback),rig)
        if !testing.expect(t,state!=nil) {return}
        if tick>0 {testing.expectf(t,slice.equal(playing_pose(state,.Previous),held[:]) && state.changed==f.playback.frame,"tick %d: Previous is the pose of the tick before",tick)}
        testing.expectf(t,playing_pose(state,.Local)[0].position.x==100+f32(tick)*.05,"tick %d: the pose is carried with its entity",tick)
        if state.lod.skip {
            skipped+=1
            testing.expectf(t,slice.equal(playing_pose(state,.Local)[1:],held[1:]),"tick %d: its bones hold",tick)
        }
        copy(held[:],playing_pose(state,.Local))
    }
    testing.expect(t,skipped>0)
}

// Rig_Poses is finished from what Playback simulates, and a rollback does not carry it. After one,
// the world pose and the sockets of a rig are those of the Local pose it went back to, from the
// tick that follows: also of a rig its level of detail leaves out of that tick, which nothing
// else poses again.
@(test)
a_rollback_leaves_a_skipped_rig_at_the_world_pose_it_went_back_to :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-rollback") {return};defer lod_assets_destroy(a)
    f:Clip_Test
    if !clip_test_init(t,&f,&a.app) {return}
    defer clip_test_destroy(&f)
    rig:=lod_rig(&f,a,100)
    lod_source(&f,{})
    // A snapshot before a tick the rig, posed before, is left out of.
    snapshot:Playback;defer playback_free(&snapshot)
    place:core.Transform
    at,found:=u64(0),false
    for tick in 0..<u64(40) {
        if !testing.expect(t,playback_copy(&snapshot,&f.playback)) {return}
        place,_=core.get(&f.transforms,rig)
        lod_step(&f,tick)
        state:=constraint_playing(core.ref(&f.playback),rig)
        if state!=nil && state.lod.skip && state.pose_ready {at,found=tick,true;break}
    }
    if !testing.expect(t,found,"no tick leaves the rig out") {return}
    // It goes on, elsewhere and through ticks that pose it.
    posed:=0
    for tick in at+1..<at+13 {
        core.edit(&f.transforms,rig).position.x+=0.25
        lod_step(&f,tick)
        if !constraint_playing(core.ref(&f.playback),rig).lod.skip {posed+=1}
    }
    later,_,_,was:=world_slice(core.ref(f.poses),rig)
    if !testing.expectf(t,was && posed>0 && later[0].position.x>place.position.x+1,"posed in %d ticks, at %v from %v",posed,later[0].position,place.position) {return}
    // Back to the snapshot, and its tick again.
    if !testing.expect(t,playback_copy(&f.playback,&snapshot)) {return}
    core.edit(&f.transforms,rig)^=place
    lod_step(&f,at,resimulating=true)
    state:=constraint_playing(core.ref(&f.playback),rig)
    if !testing.expect(t,state!=nil && state.lod.skip && state.finished!=f.playback.frame,"the tick it went back to poses the rig") {return}
    bones,_,tick,ok:=world_slice(core.ref(f.poses),rig)
    expected:[4]mm.Transform
    if !testing.expect(t,ok && len(bones)==4 && lib.pose_world(playing_topology(state).parents[:],playing_pose(state,.Local),expected[:])) {return}
    testing.expect_value(t,tick,state.finished)
    for bone,i in bones {
        testing.expectf(t,linalg.length(bone.position-expected[i].position)<1e-5 && abs(linalg.dot(bone.rotation,expected[i].rotation))>1-1e-5,"bone %d is at %v, and the pose it went back to has it at %v",i,bone.position,expected[i].position)
    }
    sole,socketed:=socket_world(core.ref(f.poses),rig,"sole")
    testing.expect(t,socketed && linalg.length(sole.position-mm.transform_compose(expected[3],LOD_SOLE).position)<1e-5,"the socket of its foot stays where the ticks it took back left it")
    lod_problems(t,&f)
}

// A rig whose bone dynamics swung near the sources, then went off far from them or were left for
// ticks it was not posed, starts them over from its pose when it is posed with them again: no
// swing carried over from a pose it did not show, while it walked on.
@(test)
a_rig_that_comes_back_near_starts_its_bone_dynamics_over :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-return") {return};defer lod_assets_destroy(a)
    // Off past cosmetic_distance, posed in every tick or on the ticks of its cadence; on, but
    // posed on the ticks of a slow cadence. away: how far the source goes.
    Case :: struct {cosmetic,slowest,away:f32}
    cases:=[3]Case{{25,.25,30},{25,.25,1000},{0,1,1000}}
    for c in cases {
        f,near:Clip_Test
        if !clip_test_init(t,&f,&a.app) || !clip_test_init(t,&near,&a.app) {return}
        defer {clip_test_destroy(&f);clip_test_destroy(&near)}
        f.budget.cosmetic_distance,f.budget.cadence_slowest=c.cosmetic,c.slowest
        near.budget=f.budget
        rig:=lod_rig(&f,a,0,dynamics=true);lod_rig(&near,a,0,dynamics=true)
        worst,steady:f32
        for tick in 0..<u64(80) {
            // It walks sideways, which swings its tail; from tick 20 to 50 the source is away.
            x:=f32(tick)*.04
            core.edit(&f.transforms,rig).position.x=x;core.edit(&near.transforms,rig).position.x=x
            lod_source(&f,{x+c.away if tick>=20 && tick<50 else x,0,0});lod_source(&near,{x,0,0})
            lod_step(&f,tick);lod_step(&near,tick)
            state,reference:=constraint_playing(core.ref(&f.playback),rig),constraint_playing(core.ref(&near.playback),rig)
            if !testing.expect(t,state!=nil && reference!=nil) {return}
            offset:=lod_foot_offset(state)
            testing.expectf(t,offset<max(f32),"%v, tick %d: a finite pose",c,tick)
            if tick>=20 && tick<50 {testing.expectf(t,(state.lod.period>1)==(c.away>40) && state.lod.plain==(c.cosmetic>0),"%v, tick %d: away: %v",c,tick,state.lod)}
            if tick>=50 {
                testing.expectf(t,state.lod==Rig_Lod{period=1},"%v, tick %d: near again: %v",c,tick,state.lod)
                worst=max(worst,offset)
            }
            steady=max(steady,lod_foot_offset(reference))
        }
        testing.expectf(t,steady>1e-3 && worst<=steady+1e-3,"%v: back near, its tail moves its foot up to %f m, and %f m always near",c,worst,steady)
        lod_problems(t,&f)
    }
}

// A world copied back to an earlier tick and run again poses its rigs, near, far and following,
// as it did: their level of detail is decided from the simulation alone.
@(test)
a_rig_resimulated_after_a_rollback_takes_the_same_poses :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-rollback") {return};defer lod_assets_destroy(a)
    f,snapshot:Clip_Test
    if !clip_test_init(t,&f,&a.app) || !clip_test_init(t,&snapshot,&a.app) {return}
    defer {clip_test_destroy(&f);clip_test_destroy(&snapshot)}
    rigs:=[3]core.Entity{lod_rig(&f,a,5,dynamics=true),lod_rig(&f,a,60,dynamics=true),lod_rig(&f,a,100)}
    lod_source(&f,{})
    for tick in 0..<u64(7) {lod_step(&f,tick)}
    if !testing.expect(t,test_world_copy(&snapshot.w,&f.w)) {return}
    TICKS :: 12
    Tick :: struct {local,sampled,previous:[3][4]mm.Transform,lod:[3]Rig_Lod,time:[3]f32,motion:[3]Root_Delta}
    run :: proc(t:^testing.T,f:^Clip_Test,a:^Lod_Assets,rigs:[3]core.Entity,resimulating:bool) -> (out:[TICKS]Tick) {
        for &tick,i in out {
            lod_step(f,7+u64(i),resimulating)
            for rig,k in rigs {
                state:=constraint_playing(core.ref(&f.playback),rig)
                if !testing.expect(t,state!=nil) {return}
                copy(tick.local[k][:],playing_pose(state,.Local));copy(tick.sampled[k][:],playing_pose(state,.Sampled));copy(tick.previous[k][:],playing_pose(state,.Previous))
                tick.lod[k],tick.time[k],tick.motion[k]=state.lod,state.time,state.motion
            }
        }
        return
    }
    played:=run(t,&f,a,rigs,false)
    if !testing.expect(t,test_world_copy(&f.w,&snapshot.w)) {return}
    replayed:=run(t,&f,a,rigs,true)
    for tick,i in played {testing.expectf(t,tick==replayed[i],"tick %d replays as it played",i)}
    skipped:=false
    for tick in played {skipped ||= tick.lod[2].skip}
    testing.expect(t,skipped,"the replay covers ticks a rig skips")
}

// Where nobody watches (a dedicated server runs no phase Ui or Render) a rig is not posed, unless
// gameplay reads it; its clock, markers and root motion run as where it is drawn.
@(test)
a_dedicated_server_poses_only_what_gameplay_reads :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-server") {return};defer lod_assets_destroy(a)
    a.app.played[0]={phases=core.Phases{.Input,.Fixed,.Frame,.Late,.Release}}
    f,drawn:Clip_Test
    if !clip_test_init(t,&f,&a.app) || !clip_test_init(t,&drawn,&a.app) {return}
    defer {clip_test_destroy(&f);clip_test_destroy(&drawn)}
    shown,read:=lod_rig(&f,a,5,dynamics=true),lod_rig(&f,a,5,dynamics=true)
    lod_rig(&drawn,a,5,dynamics=true);lod_rig(&drawn,a,5,dynamics=true)
    core.add(&f.reads,read,Pose_Read{});core.add(&drawn.reads,read,Pose_Read{})
    markers:=0
    for tick in 0..<u64(30) {
        a.app.played_count=1;lod_step(&f,tick)
        a.app.played_count=0;lod_step(&drawn,tick)
        for rig in ([2]core.Entity{shown,read}) {
            state,reference:=constraint_playing(core.ref(&f.playback),rig),constraint_playing(core.ref(&drawn.playback),rig)
            if !testing.expect(t,state!=nil && reference!=nil) {return}
            testing.expectf(t,state.time==reference.time && state.motion==reference.motion && lod_markers(&f,rig)==lod_markers(&drawn,rig),"tick %d: its clock, markers and root motion run",tick)
            if rig==read {
                testing.expectf(t,state.lod==Rig_Lod{} && slice.equal(playing_pose(state,.Local),playing_pose(reference,.Local)),"tick %d: what gameplay reads is posed in full",tick)
            } else {
                testing.expectf(t,state.lod.skip && state.lod.plain && !state.pose_ready && state.finished==0,"tick %d: what is only drawn is not posed: %v",tick,state.lod)
            }
        }
        markers+=lod_markers(&f,shown)
    }
    testing.expect(t,markers>0)
    lod_problems(t,&f)
}

// The zones of a rig follow the finished pose of its bones in every tick, and a ray meets the
// nearest one with its tags, thickened by its radius; a world without zones does no work.
@(test)
hit_zones_follow_their_bones_and_a_ray_meets_the_nearest :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-zones") {return};defer lod_assets_destroy(a)
    f:Clip_Test
    if !clip_test_init(t,&f,&a.app) {return}
    defer clip_test_destroy(&f)
    TABLE :: base.Asset_Id{0x20e,1}
    zones:[1]Hit_Zones
    zones[0].zones[0]={shape=.Sphere,size={0.3,0,0},tags={bits=1<<1}}
    base.text_set(zones[0].zones[0].bone[:],"foot")
    zones[0].zones[1]={shape=.Capsule,offset={0,-0.5,0},size={0.3,0.5,0},tags={bits=1<<2}}
    base.text_set(zones[0].zones[1].bone[:],"upper")
    rows:=[1]core.Record_Row{{table=TABLE,row=1}}
    index:=[1]u32{0}
    set:=core.Record_Set{size=size_of(Hit_Zones),rows=rows[:],index=index[:],values=slice.to_bytes(zones[:])}
    records:=core.Records(Hit_Zones){&set}
    // No zones: the step leaves its table alone.
    animation_hit_zones(core.read(&f.zone_sets),&f.zone_poses,records,core.ref(f.poses),f.problems)
    testing.expect_value(t,f.zone_poses.version,0)
    rig:=lod_rig(&f,a,0)
    core.add(&f.zone_sets,rig,Hit_Zone_Set{zones={TABLE,1}})
    lod_source(&f,{})
    for tick in 0..<u64(12) {
        lod_step(&f,tick)
        test_world_settle(&f.w)
        animation_hit_zones(core.read(&f.zone_sets),&f.zone_poses,records,core.ref(f.poses),f.problems)
        test_world_settle(&f.w)
        pose,posed:=core.get(&f.zone_poses,rig)
        if !testing.expectf(t,posed && pose.placed_bits==0b11,"tick %d: %v",tick,pose.placed_bits) {return}
        foot,_:=bone_world(core.ref(f.poses),rig,bone_ref("foot"))
        upper,_:=bone_world(core.ref(f.poses),rig,bone_ref("upper"))
        testing.expectf(t,linalg.length(pose.placed[0].position-foot.position)<1e-5,"tick %d: the foot zone is on the foot",tick)
        testing.expectf(t,linalg.length(pose.placed[1].position-(upper.position+mm.quat_rotate(upper.rotation,[3]f32{0,-0.5,0})))<1e-5,"tick %d: the upper zone is below the upper bone",tick)
        // From 5 m in front of the foot toward it: the foot zone, 0.3 m short of its center.
        hit,met:=hit_zones_ray(core.read(&f.zone_poses),core.read(&f.zone_sets),records,rig,foot.position+{0,0,5},{0,0,-1},10)
        testing.expectf(t,met && hit.zone==0 && hit.tags.bits==1<<1 && abs(hit.distance-4.7)<1e-3,"tick %d: %v",tick,hit)
        // A thick ray that passes 0.4 m beside it meets it; a thin one does not.
        _,thin:=hit_zones_ray(core.read(&f.zone_poses),core.read(&f.zone_sets),records,rig,foot.position+{0.4,0,5},{0,0,-1},10)
        _,thick:=hit_zones_ray(core.read(&f.zone_poses),core.read(&f.zone_sets),records,rig,foot.position+{0.4,0,5},{0,0,-1},10,0.2)
        testing.expectf(t,!thin && thick,"tick %d: thin %v, thick %v",tick,thin,thick)
        // Down from above: the upper zone comes first.
        above:=pose.placed[1].position+{0,5,0}
        hit,met=hit_zones_ray(core.read(&f.zone_poses),core.read(&f.zone_sets),records,rig,above,{0,-1,0},10)
        testing.expectf(t,met && hit.zone==1 && hit.tags.bits==1<<2,"tick %d: %v",tick,hit)
    }
    lod_problems(t,&f)
}

@(test)
a_second_source_returns_a_distant_rig_to_the_current_pose_on_arrival :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-return") {return};defer lod_assets_destroy(a)
    f,full:Clip_Test
    if !clip_test_init(t,&f,&a.app) || !clip_test_init(t,&full,&a.app) {return}
    defer {clip_test_destroy(&f);clip_test_destroy(&full)}
    rig:=lod_rig(&f,a,100)
    lod_rig(&full,a,100)
    lod_source(&f,{})
    f.simulation.count=2
    held,markers:=0,0
    last:[4]mm.Transform
    for tick in 0..<u64(120) {
        away:=tick>=8 && tick<71
        at:=mm.Vec3{-100,0,0} if away else {100,0,0}
        f.simulation.items[1]={position=at,ahead=at}
        lod_step(&f,tick);lod_step(&full,tick)
        state,reference:=state_get(&f.playback,rig),state_get(&full.playback,rig)
        if !testing.expect(t,state!=nil && reference!=nil) {return}
        testing.expectf(t,state.time==reference.time && state.motion==reference.motion &&
            state.body_motion==reference.body_motion && slice.equal(f.events.items[:],full.events.items[:]),
            "tick %d: clock, motion and events match full cadence",tick)
        markers+=lod_markers(&f,rig)
        pose:=playing_pose(state,.Local)
        if !away {testing.expect(t,!state.lod.skip && !state.lod.plain && state.lod.period==1)}
        if state.lod.skip {
            held+=1
            testing.expect(t,slice.equal(pose,last[:]))
        } else {
            testing.expectf(t,slice.equal(pose,playing_pose(reference,.Local)),"pose on tick %d",tick)
        }
        copy(last[:],pose)
    }
    testing.expect(t,held>40 && markers==4)
    lod_problems(t,&f)
}

// A planted foot inside a moving cabin stays on its deck even though its speed in world
// space is much higher than the speed at which a swinging foot should let go.
@(test)
a_planted_foot_follows_the_translation_and_rotation_of_a_fast_support :: proc(t:^testing.T) {
    a:=new(Lod_Assets);defer free(a);if !lod_assets(t,a,"lod-cabin") {return};defer lod_assets_destroy(a)
    f:Clip_Test;if !clip_test_init(t,&f,&a.app) {return};defer clip_test_destroy(&f)
    rig:=lod_rig(&f,a,0,animated=false)
    binding:Grounding_Binding
    leg:=GROUNDED_LEG_DEFAULT
    leg.hip,leg.knee,leg.foot=bone_ref("upper"),bone_ref("lower"),bone_ref("foot")
    leg.pole_offset={0,0,1}
    config:=FOOT_GROUNDING_DEFAULT
    config.adjust_body,config.legs=false,{leg}
    deck:=mm.TRANSFORM_IDENTITY
    inputs:=Grounding_Inputs{problems=f.problems,transforms=core.read(&f.transforms)}
    inputs.ground.user=&deck
    inputs.ground.probe=proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,
        ignore:core.Entity,mask:u32) -> (core.World_Hit,bool) {
        support:=(^mm.Transform)(user)^
        return {point={origin.x,support.position.y,origin.z},normal={0,1,0},
                support=7,support_transform=support},true
    }
    inputs.ground.support=proc(user:rawptr,id:u64) -> (mm.Transform,bool) {
        return (^mm.Transform)(user)^,id==7
    }
    for tick in 0..<u64(60) {
        deck.position={45*LOD_DT*f32(tick),3,0}
        deck.rotation=mm.quat_axis_angle({0,1,0},.03*f32(tick))
        root:=core.edit(&f.transforms,rig)
        root.position=deck.position+mm.quat_rotate(deck.rotation,{2,0,0})
        root.rotation=deck.rotation
        lod_step(&f,tick)
        state:=state_get(&f.playback,rig)
        if !testing.expect(t,grounding_apply(state,&binding,&config,inputs,LOD_DT)) {return}
        expected:=root.position+mm.Vec3{0,leg.sole_height,0}
        foot:=playing_pose(state,.World)[3].position
        testing.expectf(t,binding.record.placements[0].anchor.active &&
            linalg.length(foot-expected)<.001,"tick %d: foot %v, expected %v",tick,foot,expected)
    }
    lod_problems(t,&f)
}
