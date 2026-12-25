package anim

import "core:mem"
import "core:testing"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

@(private)
played_attach :: proc(t:^testing.T,w:^Played_World,shared:^Played_Host,app:^host.App) -> bool {
    w.id={generation=1}
    w.time={playing=true,dt=1.0/60}
    w.frame.phase=.Fixed
    app.info,app.shared=test_world_info(w),shared
    return testing.expect(t,core.world_init(app.info,.Shared,shared,app.allocator) &&
        core.world_attach(app.info,w,shared,app.allocator))
}

@(private)
played_tick :: proc(w:^Played_World,app:^host.App) {
    info:=test_world_info(w)
    info.loops[.Game][.Fixed](w,app.shared,nil,app)
    core.time_advance(core.world_storage_of(test_world_ref(w),core.Time))
}

@(private)
Played_Fixture :: struct {
    using w:Played_World,
    shared:Played_Host,
    using data:Lod_Assets,
    rig:core.Entity,
}

@(private)
played_fixture :: proc(t:^testing.T,f:^Played_Fixture,name:string,clock:Action_Clock=.Own,
    second_action:=false) -> bool {
    if !test_world_init(t,&f.w) || !lod_assets(t,&f.data,name,
        {{name="ledge",duration=1},{name="reach",time=.05,duration=.5}}) {return false}
    if !played_attach(t,&f.w,&f.shared,&f.app) {return false}
    character:=base.Asset_Id{3,4}
    definition:=ACTION_DEFINITION_DEFAULT
    definition.clock=clock
    base.text_set(definition.name[:],"Climb")
    base.text_set(definition.clip[:],"walk")
    definition.root_motion=.Extract
    definition.body_move,definition.no_collide=.Override,true
    definition.fade_in,definition.fade_out=0,0
    chooser:=CHOOSER_ROW_DEFAULT
    chooser.target,chooser.filters=.Clip,chooser_test_filters({"climbing",1,1})
    base.text_set(chooser.clip[:],"walk")
    window:=MOTION_WINDOW_DEFAULT
    base.text_set(window.name[:],"ledge")
    character_set:=character_set_make(f.walk)
    source:=Match_Source{loop=true,modes=1}
    base.text_set(source.clip[:],"walk")
    character_set.match.clips={source}
    character_set.chooser={chooser}
    character_set.actions.actions={definition}
    reach:=definition
    base.text_set(reach.name[:],"Reach")
    reach.speed=1.5
    if second_action {character_set.actions.actions={definition,reach}}
    character_set.motion.windows={window}
    if !test_character_save(t,f.app.assets.registry.root,"climber",&f.app.assets.types,character,character_set) ||
        !testing.expect(t,host.assets_scan(f.app.assets)) {return false}
    f.rig=core.create(&f.entities)
    core.add(&f.transforms,f.rig,core.TRANSFORM_IDENTITY)
    core.add(&f.meshes,f.rig,{mesh=f.mesh})
    animation:=ANIMATION_DEFAULT
    animation.asset,animation.root_motion=character,.Extract
    base.text_set(animation.clip[:],"walk")
    core.add(&f.animations,f.rig,animation)
    test_world_settle(&f.w)
    set(&f.requests,f.rig,"climbing",1)
    motion_target(&f.requests,f.rig,"ledge",spatial_point({4,0,0}))
    return true
}

@(private)
played_fixture_free :: proc(f:^Played_Fixture) {
    if f.app.info!=nil {core.world_destroy(f.app.info,.Shared,&f.shared)}
    test_world_destroy(&f.w)
    lod_assets_destroy(&f.data)
}

@(test)
fixed_runner_replays_an_action_chooser_and_warp_without_touching_skin :: proc(t:^testing.T) {
    f:=new(Played_Fixture)
    defer free(f)
    defer played_fixture_free(f)
    if !played_fixture(t,f,"played_replay") {return}
    w:=&f.w
    other:=core.create(&w.entities)
    root:=core.TRANSFORM_IDENTITY
    root.position.x=3
    core.add(&w.transforms,other,root)
    core.add(&w.meshes,other,{mesh=f.mesh})
    core.add(&w.animations,other,core.at(&w.animations,0))
    test_world_settle(w)
    set(&w.requests,other,"climbing",1)
    serial:=play(&w.requests,f.rig,"Climb")
    info:=test_world_info(w)
    snapshot:Played_World
    if !test_world_init(t,&snapshot) {return}
    defer test_world_destroy(&snapshot)
    if !testing.expect(t,w.time.tick==0 && test_world_copy(&snapshot,w)) {return}
    hashes:[30]u64
    samples:[30]Body_Motion
    poses:[30][2][4]mm.Transform
    for &hash,i in hashes {
        played_tick(w,&f.app)
        if !testing.expect(t,len(w.playback.states)==2) {return}
        for &state,j in w.playback.states {
            if !testing.expect(t,state.program.match.prebuilt!={} && len(state.world)==4 &&
                state.finished==w.playback.frame && state.placed==w.playback.frame) {return}
            copy(poses[i][j][:],state.world)
        }
        body,moving:=animation_body_motion(core.ref(&w.playback),f.rig)
        testing.expect(t,moving && body.no_collide && body.move==.Override &&
            body.translation==w.playback.states[0].motion.translation && body.translation.x>w.time.dt)
        samples[i]=body
        hash=core.world_state_hash(w,info)
    }
    problems:=core.by_world_get(&f.shared.problems,w.id)
    if !testing.expectf(t,problems.count==0,"%s",base.text_get(problems.entries[0].text[:])) {return}
    if !testing.expect(t,len(w.actions.states)==2 && len(w.motion.instances)>0 &&
        len(w.actions.windows)==2 && len(f.shared.skin.rigs)==1) {return}
    testing.expect(t,action_state(&w.actions,f.rig).slots[0].serial==serial)
    testing.expect(t,motion_target_enabled(core.ref(&w.motion),f.rig,"ledge"))
    testing.expect(t,w.playback.states[0].motion.translation.x>w.time.dt)
    if !testing.expect(t,test_world_copy(w,&snapshot)) {return}
    f.shared.skin.allocator={}
    before,skin:=f.shared.skin,f.shared.skin.rigs[0]
    for hash,i in hashes {
        w.time.resimulating=true
        played_tick(w,&f.app)
        w.time.resimulating=false
        testing.expect(t,mem.compare(mem.ptr_to_bytes(&before),mem.ptr_to_bytes(&f.shared.skin))==0)
        testing.expect(t,mem.compare(mem.ptr_to_bytes(&skin),mem.ptr_to_bytes(&f.shared.skin.rigs[0]))==0)
        for &state,j in w.playback.states {
            testing.expect(t,state.program.match.prebuilt=={} && state.program.match.chooser_row==0)
            for bone,k in state.world {testing.expect_value(t,bone,poses[i][j][k])}
        }
        body,moving:=animation_body_motion(core.ref(&w.playback),f.rig)
        testing.expect(t,moving && body==samples[i])
        if !testing.expectf(t,core.world_state_hash(w,info)==hash,"world diverged at tick %d",i) {return}
    }
    testing.expect(t,problems.count==0)
}

@(test)
begin_restores_the_last_finished_bone_and_socket_before_intent :: proc(t:^testing.T) {
    f:=new(Played_Fixture)
    defer free(f)
    defer played_fixture_free(f)
    if !played_fixture(t,f,"played_intent") {return}
    w:=&f.w
    poses:=core.by_world_get(&f.shared.poses,w.id)
    snapshot:Played_World
    if !test_world_init(t,&snapshot) {return}
    defer test_world_destroy(&snapshot)
    for tick in 0..<2 {
        if !testing.expect(t,test_world_copy(&snapshot,w)) {return}
        bone,had_bone:=bone_world(core.ref(poses),f.rig,bone_ref("foot"))
        sole,had_sole:=socket_world(core.ref(poses),f.rig,"sole")
        testing.expect(t,had_bone==(tick>0) && had_sole==(tick>0))
        for _ in 0..<8 {played_tick(w,&f.app)}
        future,found:=socket_world(core.ref(poses),f.rig,"sole")
        testing.expect(t,found && future!=sole)
        if !testing.expect(t,test_world_copy(w,&snapshot)) {return}
        w.time.resimulating=true
        animation_poses_sync(core.read(&w.transforms),core.read(&w.parents),&w.playback,poses,nil)
        actual,ready:=bone_world(core.ref(poses),f.rig,bone_ref("foot"))
        restored,valid:=socket_world(core.ref(poses),f.rig,"sole")
        testing.expect(t,ready==had_bone && actual==bone && valid==had_sole && restored==sole)
        played_tick(w,&f.app)
        w.time.resimulating=false
    }
}

// What restores a world gives its rows fresh stamps: an attachment binds again from them, and
// neither switches from where it was nor makes the tick another.
@(test)
a_restored_attachment_replays_the_same_tick :: proc(t:^testing.T) {
    f:=new(Played_Fixture)
    defer free(f)
    defer played_fixture_free(f)
    if !played_fixture(t,f,"played_attachment") {return}
    w:=&f.w
    held:=core.create(&w.entities)
    attachment:=BONE_ATTACHMENT_DEFAULT
    attachment.rig,attachment.bone,attachment.blend=f.rig,bone_ref("foot"),.1
    core.add(&w.transforms,held,core.TRANSFORM_IDENTITY)
    core.add(&w.attachments,held,attachment)
    test_world_settle(w)
    for _ in 0..<3 {played_tick(w,&f.app)}
    if !testing.expect(t,len(w.modifiers.attachments.values)==1 && w.modifiers.attachments.values[0].placed_ok) {return}
    info:=test_world_info(w)
    stage:Played_World
    if !test_world_init(t,&stage) {return}
    defer test_world_destroy(&stage)
    history:core.Prediction_History
    if !testing.expect(t,core.prediction_init(&history,info,1)) {return}
    defer core.prediction_destroy(&history)
    if !testing.expect(t,core.prediction_save(&history,0,test_world_ref(w))) {return}
    played_tick(w,&f.app)
    hash:=core.world_state_hash(w,info)
    if !testing.expect(t,core.prediction_restore(&history,0,test_world_ref(w),&stage)) {return}
    w.attachments.stamps[core.row_of(&w.attachments,held)]+=2
    w.time.resimulating=true
    played_tick(w,&f.app)
    w.time.resimulating=false
    testing.expect_value(t,w.modifiers.attachments.values[0].blend,f32(0))
    testing.expect_value(t,core.world_state_hash(w,info),hash)
}

// A rig far from every source is posed now and then: a restored World replays the ticks between two
// poses too. Where its bones are in Rig_Poses is of who poses the World, not of its state.
@(test)
a_restored_world_replays_the_ticks_a_far_rig_skips :: proc(t:^testing.T) {
    f:=new(Played_Fixture)
    defer free(f)
    defer played_fixture_free(f)
    if !played_fixture(t,f,"played_far") {return}
    w:=&f.w
    w.budget={parallel=true,job_grain=4,cadence_near=20,cadence_slowest=.25}
    w.simulation.items[0],w.simulation.count={position={500,0,0}},1
    info:=test_world_info(w)
    stage:Played_World
    if !test_world_init(t,&stage) {return}
    defer test_world_destroy(&stage)
    history:core.Prediction_History
    if !testing.expect(t,core.prediction_init(&history,info,1)) {return}
    defer core.prediction_destroy(&history)
    skipped:=0
    for tick in 0..<40 {
        if !testing.expect(t,core.prediction_save(&history,0,test_world_ref(w))) {return}
        played_tick(w,&f.app)
        if w.playback.states[0].lod.skip {skipped+=1}
        hash:=core.world_state_hash(w,info)
        if !testing.expect(t,core.prediction_restore(&history,0,test_world_ref(w),&stage)) {return}
        w.time.resimulating=true
        played_tick(w,&f.app)
        w.time.resimulating=false
        if !testing.expectf(t,core.world_state_hash(w,info)==hash,"world diverged at tick %d",tick) {return}
    }
    testing.expectf(t,skipped>20,"%d ticks skipped",skipped)
    hash:=core.world_state_hash(w,info)
    w.playback.states[0].world[0].position.x+=1
    testing.expect_value(t,core.world_state_hash(w,info),hash)
}

// Assets found between a tick and its replay move the revision of the registry. The world notes
// which one it last looked its rigs and programs up in, which is not of its state.
@(test)
a_registry_that_grows_replays_the_same_ticks :: proc(t:^testing.T) {
    f:=new(Played_Fixture)
    defer free(f)
    defer played_fixture_free(f)
    if !played_fixture(t,f,"played_registry") {return}
    w:=&f.w
    for _ in 0..<3 {played_tick(w,&f.app)}
    info:=test_world_info(w)
    snapshot:Played_World
    if !test_world_init(t,&snapshot) {return}
    defer test_world_destroy(&snapshot)
    if !testing.expect(t,test_world_copy(&snapshot,w)) {return}
    hashes:[3]u64
    for &hash in hashes {
        played_tick(w,&f.app)
        hash=core.world_state_hash(w,info)
    }
    registry:=&f.app.assets.registry
    revision:=registry.revision
    if !testing.expect(t,host.assets_scan(f.app.assets) && registry.revision!=revision) {return}
    if !testing.expect(t,test_world_copy(w,&snapshot)) {return}
    for hash,i in hashes {
        w.time.resimulating=true
        played_tick(w,&f.app)
        w.time.resimulating=false
        testing.expect_value(t,w.playback.rigs_registry,registry.revision)
        if !testing.expectf(t,core.world_state_hash(w,info)==hash,"world diverged at tick %d",i) {return}
    }
}
