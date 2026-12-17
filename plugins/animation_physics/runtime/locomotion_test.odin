package animation_physics

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import inp "mirai:engine/input"
import "mirai:host"
import "mirai:std/base"
import anim "plugins:animation/runtime"
import mm "mirai:std/math"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

@(private="file")
Bridge_Tables :: struct {
    states:core.Table(locomotion.Locomotion_State),
    found:core.Table(phys.Character_State),
    animations:core.Table(anim.Animation),
    motions:core.Table(core.Motion),
    mantles:core.Table(locomotion.Mantle_State),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    verticals:core.Table(core.Vertical),
    characters:core.Table(phys.Character),
    rigids:core.Table(phys.Rigid_Body),
    walks:core.Table(locomotion.Walk),
}

// A matching rig of a .character played by actor, with what animation_locomotion reads of it.
@(private="file")
Bridge :: struct {
    entities:core.Entities,
    tables:^Bridge_Tables,
    assets:^host.Assets,
    app:^host.App,
    sets:anim.Character_Assets,
    playback:anim.Playback,
    motion:anim.Motion_Runtime,
    requests:anim.Animation_Requests,
    clips:[1]anim.Match_Source,
    actor:core.Entity,
}

@(private="file")
bridge_init :: proc(b:^Bridge,state:locomotion.Locomotion_State,velocity:mm.Vec3,up_frame:mm.Quat) {
    core.entities_init(&b.entities)
    b.actor=core.create(&b.entities)
    b.tables=new(Bridge_Tables)
    set_id:=base.Asset_Id{3,2}
    core.add(&b.tables.states,b.actor,state)
    core.add(&b.tables.animations,b.actor,{asset=set_id})
    core.add(&b.tables.transforms,b.actor,{rotation=up_frame,scale=1})
    core.add(&b.tables.motions,b.actor,{linear=velocity})
    core.add(&b.tables.verticals,b.actor,{frame=up_frame})
    core.table_settle(&b.tables.states,&b.entities)
    core.table_settle(&b.tables.animations,&b.entities)
    core.table_settle(&b.tables.transforms,&b.entities)
    core.table_settle(&b.tables.motions,&b.entities)
    core.table_settle(&b.tables.verticals,&b.entities)
    b.assets=new(host.Assets)
    b.assets.registry.by_id=make(map[base.Asset_Id]u32)
    b.assets.registry.by_id[set_id]=0
    append(&b.assets.registry.files,asset.Registry_File{id=set_id,kind=anim.CHARACTER_KIND,state=.Asset})
    b.app=new(host.App)
    b.app.assets=b.assets
    resize(&b.sets.contents,1)
    b.sets.contents[0].id,b.sets.contents[0].valid=set_id,true
    b.clips[0].modes=1<<u32(state.mode)
    b.sets.contents[0].set.match.clips=b.clips[:]
    resize(&b.playback.states,1)
    b.playback.states[0].entity=b.actor
    resize(&b.playback.rows,core.entity_index(b.actor)+1)
    b.playback.rows[core.entity_index(b.actor)]=1
    playing:=&b.playback.states[0]
    playing.program.matched,playing.program.ready=true,true
    playing.program.match.body={1,0,0}
    playing.program.match.speed,playing.program.match.rate=1,1
}

@(private="file")
bridge_tick :: proc(b:^Bridge) {
    clear(&b.requests.warps.items)
    clear(&b.requests.match_goals.items);clear(&b.requests.locomotion.items)
    animation_locomotion(core.read(&b.tables.states),core.read(&b.tables.found),core.read(&b.tables.animations),core.read(&b.tables.motions),
        core.read(&b.tables.mantles),core.read(&b.tables.transforms),core.read(&b.tables.parents),core.read(&b.tables.verticals),core.read(&b.tables.characters),core.read(&b.tables.rigids),
        core.read(&b.tables.walks),core.ref(&b.playback),{},&b.requests,core.ref(&b.sets),b.app)
}

@(private="file")
bridge_destroy :: proc(b:^Bridge) {
    delete(b.requests.match_goals.items);delete(b.requests.locomotion.items)
    delete(b.requests.warps.items)
    anim.motion_runtime_free(&b.motion)
    anim.playback_free(&b.playback)
    b.sets.contents[0].set.match.clips=nil
    anim.character_assets_free(&b.sets)
    delete(b.assets.registry.by_id);delete(b.assets.registry.files)
    free(b.assets);free(b.app)
    core.value_free(b.tables,type_info_of(Bridge_Tables))
    free(b.tables)
    core.entities_destroy(&b.entities)
}

// On a planet, where the up of a body is +Z of the world, a walk forward is told to the matching
// along the ground of the planet: the velocity its locomotion heads to, the acceleration of its
// Walk, where it turns at its turn_speed, and to the warping the velocity of the body across that
// up. None of it loses the part along +Y of the world, which is across its up there.
@(test)
planetary_locomotion_feeds_the_matching_across_the_up_of_its_vertical :: proc(t:^testing.T) {
    up_frame:=mm.quat_axis_angle({1,0,0},math.PI/2) // its up is +Z of the world and its front +Y
    up:=mm.quat_rotate(up_frame,mm.Vec3{0,1,0})
    testing.expect(t,linalg.length(up-{0,0,1})<1e-5)
    walk:=locomotion.WALK_DEFAULT
    state:=locomotion.Locomotion_State{mode=locomotion.MODE_WALKING,speed_scale=1}
    ground:=phys.Character_State{standing=true,walkable=true,ground_normal=up}
    asked:=inp.Move_Input{move=mm.quat_rotate(up_frame,mm.Vec3{0,0,-1})}
    given:=locomotion.move_facing(asked,0,up_frame)
    _=locomotion.locomotion_move(&state,phys.character_default(),walk,{},nil,ground,up_frame,given,0,1,2,{},-up*9.81,1.0/60)
    state.facing,state.turn_speed=mm.quat_forward(up_frame),walk.turn_speed
    testing.expectf(t,linalg.length(state.desired-mm.Vec3{0,walk.max_speed,0})<1e-4,"it heads along the planet: %v",state.desired)
    b:Bridge
    bridge_init(&b,state,{0,3,1},up_frame)
    defer bridge_destroy(&b)
    bridge_tick(&b)
    if !testing.expect(t,len(b.requests.match_goals.items)==1 && len(b.requests.locomotion.items)==1) {return}
    goal:=b.requests.match_goals.items[0]
    testing.expectf(t,goal.desired==state.desired && goal.acceleration==walk.acceleration && goal.braking==walk.braking,"%v",goal)
    testing.expectf(t,linalg.length(goal.facing-mm.Vec3{0,1,0})<1e-5 && goal.turn_rate==walk.turn_speed && goal.velocity==mm.Vec3{0,3,1},"%v",goal)
    testing.expectf(t,linalg.length(b.requests.locomotion.items[0].velocity-mm.Vec3{0,3,0})<1e-5,"across its up: %v",b.requests.locomotion.items[0].velocity)
}

// The goal of a rig is the motion of this tick, and a raw clip that is no .character gets none.
@(test)
the_bridge_uses_current_motion_and_ignores_raw_clips_even_with_previous_matching :: proc(t:^testing.T) {
    b:Bridge
    bridge_init(&b,{mode=locomotion.MODE_WALKING},{1,0,0},mm.QUAT_IDENTITY)
    defer bridge_destroy(&b)
    for raw in ([2]bool{false,true}) {
        if raw {core.edit(&b.tables.animations,b.actor).asset={3,3}}
        core.edit(&b.tables.motions,b.actor).linear={3,0,2}
        bridge_tick(&b)
        if raw {
            testing.expect(t,len(b.requests.match_goals.items)==0 && len(b.requests.locomotion.items)==0)
        } else if testing.expect(t,len(b.requests.match_goals.items)==1 && len(b.requests.locomotion.items)==1) {
            testing.expect_value(t,b.requests.match_goals.items[0].velocity,mm.Vec3{3,0,2})
            testing.expect_value(t,b.requests.locomotion.items[0].velocity,mm.Vec3{3,0,2})
        }
    }
}

// An agent of navigation without a Character, whose core.Motion navigation writes, walks in the
// matching by it: its velocity, facing where it goes, at the rates of its Walk, and its warping
// follows it; a body of the physics with the same Motion is no walker.
@(test)
a_bodyless_walker_feeds_the_matching_from_its_motion :: proc(t:^testing.T) {
    b:Bridge
    bridge_init(&b,{mode=locomotion.MODE_WALKING},{0,0.4,-3},mm.QUAT_IDENTITY)
    defer bridge_destroy(&b)
    core.remove(&b.tables.states,b.actor)
    core.add(&b.tables.walks,b.actor,locomotion.WALK_DEFAULT)
    core.table_settle(&b.tables.states,&b.entities)
    core.table_settle(&b.tables.walks,&b.entities)
    bridge_tick(&b)
    if !testing.expect(t,len(b.requests.match_goals.items)==1 && len(b.requests.locomotion.items)==1) {return}
    goal:=b.requests.match_goals.items[0]
    walk:=locomotion.WALK_DEFAULT
    testing.expectf(t,goal.rig==b.actor && goal.mode==u16(locomotion.MODE_WALKING) && goal.velocity==mm.Vec3{0,0.4,-3} && goal.desired==mm.Vec3{0,0,-3},"%v",goal)
    testing.expectf(t,goal.facing==mm.Vec3{0,0,-1} && goal.acceleration==walk.acceleration && goal.braking==walk.braking && goal.turn_rate==walk.turn_speed,"%v",goal)
    testing.expect_value(t,b.requests.locomotion.items[0].velocity,mm.Vec3{0,0,-3})
    // Standing still, it faces where it faces, and the goal stays one matching takes.
    core.edit(&b.tables.motions,b.actor).linear={}
    bridge_tick(&b)
    if testing.expect(t,len(b.requests.match_goals.items)==1) {
        still:=b.requests.match_goals.items[0]
        testing.expectf(t,still.velocity=={} && still.desired=={} && still.facing==mm.FORWARD,"%v",still)
    }
    for body in ([2]bool{false,true}) {
        if body {core.add(&b.tables.rigids,b.actor,phys.RIGID_BODY_DEFAULT)} else {core.add(&b.tables.characters,b.actor,phys.character_default())}
        core.table_settle(&b.tables.rigids,&b.entities)
        core.table_settle(&b.tables.characters,&b.entities)
        bridge_tick(&b)
        testing.expectf(t,len(b.requests.match_goals.items)==0,"a %s gets no goal from its Motion","Rigid_Body" if body else "Character without locomotion")
        core.remove(&b.tables.characters,b.actor)
        core.table_settle(&b.tables.characters,&b.entities)
    }
}

// The mode owns the frame of the request. A passenger can stand, walk, swim with the
// current and leave it while the probe still sees the deck under the feet.
@(test)
matching_and_stride_follow_motion_relative_to_the_support :: proc(t:^testing.T) {
    deck:=mm.Vec3{30,2,-6}
    landing:=mm.Vec3{-10,0,4}
    current:=mm.Vec3{-4,0,1}
    step:=mm.Vec3{0,0,-2}
    b:Bridge
    bridge_init(&b,{mode=locomotion.MODE_WALKING},deck,mm.QUAT_IDENTITY)
    defer bridge_destroy(&b)
    core.add(&b.tables.found,b.actor,{standing=true,ground_velocity=deck,fluid_velocity=current})
    core.table_settle(&b.tables.found,&b.entities)
    rise:=mm.Vec3{0,4,0}
    air:=across_up(deck,mm.QUAT_IDENTITY)+step
    Case :: struct {
        mode:locomotion.Locomotion_Mode,
        standing,wet,jumped:bool,
        motion,desired,relative:mm.Vec3,
        stride:bool,
    }
    for c in ([?]Case{
        {locomotion.MODE_WALKING,true,false,false,deck,step,{},true},
        // The jump carries the speed of the deck even when the probe loses it.
        {locomotion.MODE_FALLING,false,false,true,deck+rise,step,rise,false},
        {locomotion.MODE_FALLING,false,false,true,deck+step,air,step,false},
        // Physics has landed on another support. The wish still came from air control.
        {locomotion.MODE_WALKING,true,false,false,landing,air,{},true},
        {locomotion.MODE_WALKING,true,false,false,deck,step,{},true},
        {locomotion.MODE_CROUCHING,true,false,false,deck+step,step,step,true},
        {locomotion.MODE_WALKING,true,true,false,deck+step,step,step,true},
        {locomotion.MODE_SWIMMING,false,true,false,current+step,step,step,false},
        {locomotion.MODE_SWIMMING,false,false,false,step,step,step,false},
        {locomotion.MODE_FALLING,false,false,false,deck,step,deck,false},
    }) {
        ground:=core.edit(&b.tables.found,b.actor)
        ground.standing=c.standing
        ground.ground_velocity=deck if c.standing else {}
        if c.motion==landing {ground.ground_velocity=landing}
        ground.fluid={.In_Fluid} if c.wet else {}
        state:=core.edit(&b.tables.states,b.actor)
        state.mode,state.desired,state.jumped=c.mode,c.desired,c.jumped
        core.edit(&b.tables.motions,b.actor).linear=c.motion
        bridge_tick(&b)
        if !testing.expect(t,len(b.requests.match_goals.items)==1 && len(b.requests.locomotion.items)==1) {return}
        goal:=b.requests.match_goals.items[0]
        testing.expect_value(t,goal.mode,u16(c.mode))
        testing.expect_value(t,goal.desired,step)
        testing.expect_value(t,goal.velocity,c.relative)
        testing.expect_value(t,b.requests.locomotion.items[0].enabled,c.stride)
        testing.expect_value(t,b.requests.locomotion.items[0].velocity,across_up(c.relative,mm.QUAT_IDENTITY))
        match:=&b.playback.states[0].program.match
        match.mode,match.reference=goal.mode,goal.reference
    }
}

@(test)
mantle_targets_the_first_sample_and_releases_once_with_or_without_matching :: proc(t:^testing.T) {
    rotation:=mm.quat_axis_angle({0,1,0},.7)
    climb:=locomotion.Mantle_State{to={1,2,3}}
    Case :: struct {clips,chooser:bool}
    for c in ([?]Case{{},{clips=true},{chooser=true}}) {
        b:Bridge
        bridge_init(&b,{mode=locomotion.MODE_MANTLING},{},rotation)
        defer bridge_destroy(&b)
        b.playback.states[0].program.ready=false
        set:=&b.sets.contents[0].set
        b.sets.contents[0].checked=1
        if !c.clips {set.match.clips=nil}
        choice:=anim.CHOOSER_ROW_DEFAULT
        choice.target=.Clip
        base.text_set(choice.clip[:],"Climb")
        if c.chooser {set.chooser={choice}}
        core.add(&b.tables.mantles,b.actor,climb)
        bridge_tick(&b)
        testing.expect_value(t,len(b.requests.warps.items),0)
        windows:=[1]anim.Motion_Window{anim.MOTION_WINDOW_DEFAULT}
        base.text_set(windows[0].name[:],MANTLE_WINDOW)
        set.motion.windows=windows[:]
        defer b.sets.contents[0].set.motion.windows=nil
        bridge_tick(&b)
        if !testing.expect_value(t,len(b.requests.warps.items),1) {return}
        asked:=b.requests.warps.items[0]
        testing.expect(t,asked.rig==b.actor && asked.target.enabled &&
            asked.target.target==anim.Spatial_Target{kind=.World,position=climb.to,rotation=rotation,scale=1})
        testing.expect_value(t,len(b.requests.match_goals.items)==1,c.clips || c.chooser)
        problems:core.Problems
        if !testing.expect(t,anim.motion_prepare(&b.motion,&b.requests,core.read(&b.tables.animations),
            &b.playback,&b.sets,b.assets,context.allocator,&problems)) {return}
        testing.expect(t,problems.count==0)
        testing.expect(t,anim.motion_target_enabled(core.ref(&b.motion),b.actor,MANTLE_WINDOW))
        core.table_settle(&b.tables.mantles,&b.entities)
        switch {
        case c.clips:
            core.remove(&b.tables.mantles,b.actor)
        case c.chooser:
            other:=base.Asset_Id{5,6}
            b.assets.registry.by_id[other]=1
            append(&b.assets.registry.files,asset.Registry_File{id=other,kind=anim.CHARACTER_KIND,state=.Asset})
            append(&b.sets.contents,anim.Character_Content{id=other,valid=true})
            core.edit(&b.tables.animations,b.actor).asset=other
        case:
            core.edit(&b.tables.states,b.actor).mode=locomotion.MODE_WALKING
        }
        bridge_tick(&b)
        testing.expect_value(t,len(b.requests.warps.items),0)
        anim.motion_take_requests(&b.motion,&b.requests,&problems)
        testing.expect(t,problems.count==0)
        testing.expect(t,!anim.motion_target_enabled(core.ref(&b.motion),b.actor,MANTLE_WINDOW))
        // A game can reuse the same window for another action outside the climb.
        anim.motion_target(&b.requests,b.actor,MANTLE_WINDOW,anim.spatial_point({4,0,0}))
        anim.motion_take_requests(&b.motion,&b.requests,&problems)
        bridge_tick(&b)
        anim.motion_take_requests(&b.motion,&b.requests,&problems)
        testing.expect(t,anim.motion_target_enabled(core.ref(&b.motion),b.actor,MANTLE_WINDOW))
        testing.expect_value(t,len(b.requests.warps.items),0)
    }
}

@(test)
matching_waits_for_the_first_probe_and_obeys_the_settled_mode :: proc(t:^testing.T) {
    b:Bridge
    bridge_init(&b,{mode=locomotion.MODE_FALLING},{},mm.QUAT_IDENTITY)
    defer bridge_destroy(&b)
    core.add(&b.tables.walks,b.actor,locomotion.WALK_DEFAULT)
    core.add(&b.tables.characters,b.actor,phys.character_default())
    core.table_settle(&b.tables.walks,&b.entities)
    core.table_settle(&b.tables.characters,&b.entities)
    bridge_tick(&b)
    testing.expect_value(t,len(b.requests.match_goals.items),0)
    core.add(&b.tables.found,b.actor,{standing=true})
    core.table_settle(&b.tables.found,&b.entities)
    for mode in ([?]locomotion.Locomotion_Mode{
        locomotion.MODE_WALKING,locomotion.MODE_CROUCHING,locomotion.MODE_FALLING,
    }) {
        core.edit(&b.tables.states,b.actor).mode=mode
        bridge_tick(&b)
        if testing.expect_value(t,len(b.requests.match_goals.items),1) {
            testing.expect_value(t,b.requests.match_goals.items[0].mode,u16(mode))
        }
    }
}
