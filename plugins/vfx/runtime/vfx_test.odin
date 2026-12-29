package vfx

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:testing"
import "core:time"
import "mirai:asset"
import "mirai:core"
import erender "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import wire "mirai:net"
import "mirai:std/serial"
import gpu "mirai:render"
import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"
import "plugins:vfx/runtime/effect"
import shaders "plugins:vfx/runtime/shaders"

@(private)
@(test_world)
Emitters_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    emitters:core.Table(Particle_Emitter),
    remotes:core.Table(core.Remote),
    worlds:core.Table(core.World_Transform),
    overrides:core.Table(Particle_Override),
    hidden:core.Table(erender.Hidden),
    parents:core.Table(core.Parent),
    bindings:core.Table(Particle_Bindings),
    listeners:core.Table(Particle_Channel),
    grids:core.Table(Particle_Grid),
    volumes:core.Table(Particle_Volume),
    textures:core.Table(Particle_World_Texture),
    meshes:core.Table(erender.Mesh_Renderer),
    births:core.Births,
    hierarchy:core.Hierarchy,
    clocks:Particle_Clocks,
    requests:Particle_Requests,
    settings:Particle_Settings,
    targets:core.Table(core.Pose_Target),
    network:core.Network,
}

@(private="file")
Emitters_Fixture :: struct {
    using w:Emitters_World,
    births_cursor,clock_revision:u64,
    sources:scene.Simulation_Sources,
    drawn:erender.Render_Sync,
    sync:Particle_Sync,
    channels:Particle_Channels,
    app:host.App,
    problems:core.Problems,
}

@(private="file",deferred_out=fixture_destroy)
emitters_fixture :: proc(t:^testing.T) -> (f:^Emitters_Fixture,ok:bool) {
    f=new(Emitters_Fixture)
    return f,test_world_init(t,&f.w)
}

@(private="file")
fixture_destroy :: proc(f:^Emitters_Fixture,ok:bool) {
    defer free(f)
    if !ok {return}
    particle_sync_free(&f.sync)
    particle_channels_free(&f.channels)
    test_world_destroy(&f.w)
}

@(private="file")
fixture_settle :: proc(f:^Emitters_Fixture) {test_world_settle(&f.w)}

@(private="file")
fixture_emitter :: proc(f:^Emitters_Fixture,emitter:Particle_Emitter,position:[3]f32={}) -> core.Entity {
    e:=core.create(&f.entities)
    place:=mm.TRANSFORM_IDENTITY
    place.position=position
    core.add(&f.emitters,e,emitter)
    core.add(&f.worlds,e,core.World_Transform{place,place})
    fixture_settle(f)
    return e
}

@(private="file")
fixture_impacts :: proc(f:^Emitters_Fixture) {
    e:=fixture_emitter(f,Particle_Emitter{})
    listener:Particle_Channel
    base.text_set(listener.name[:],"impacts")
    core.add(&f.listeners,e,listener)
    fixture_settle(f)
}

@(private="file")
expect_births :: proc(t:^testing.T,f:^Emitters_Fixture,name:string,expected:[]f32) {
    got:=make([]f32,len(f.sync.births),context.temp_allocator)
    for b,i in f.sync.births {got[i]=b.position.x}
    slice.sort(got)
    testing.expectf(t,slice.equal(got,expected),"%s gave %v, expected %v",name,got,expected)
}

@(private="file")
fixture_tick :: proc(f:^Emitters_Fixture,time:core.Time,frame:=FRAME) {
    births:=f.births
    core.events_read(&births.queue,&f.births_cursor)
    f.clock_revision+=1
    particles_tick(&f.emitters,&f.overrides,core.read(&f.worlds),core.ref(&f.hierarchy),core.commands_of(test_world_ref(&f.w)),&f.clocks,&f.sync,&f.channels,&f.requests,core.ref(&births),core.read(&f.listeners),core.read(&f.remotes),core.read(&f.targets),core.read(&f.parents),core.ref(&f.network),time,frame,f.app.assets,&f.problems,core.ref(&f.sources))
    core.events_age(&f.births.queue)
    fixture_settle(f)
}

@(private="file")
fixture_sync :: proc(f:^Emitters_Fixture,id:core.World_Id,time:core.Time,frame:=FRAME) {
    particles_sync(core.read(&f.emitters),core.read(&f.overrides),core.read(&f.worlds),
        core.read(&f.hidden),core.read(&f.parents),core.ref(&f.hierarchy),core.read(&f.bindings),
        core.read(&f.meshes),core.ref(&f.drawn),core.read(&f.listeners),core.read(&f.grids),
        core.read(&f.volumes),core.read(&f.textures),core.ref(&f.clocks),{&f.clock_revision},
        core.ref(&f.settings),&f.sync,&f.channels,nil,{},id,time,frame,{},&f.problems,&f.app,
        {},{},{},{},{},core.world_read(test_world_ref(&f.w)),{})
}

@(private="file")
TICK :: core.Time{playing=true,dt=1.0/60}
@(private="file")
FRAME :: core.Frame_Time{dt=1.0/60,alpha=1}

@(test)
reopening_a_scene_repeats_particle_seeds_without_reusing_handles :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    emitter:=PARTICLE_EMITTER_DEFAULT
    emitter.preset=.Fire
    play:=core.Time{playing=true,dt=0.125}
    times:=[4]core.Time{{},{},play,play}
    samples:[len(times)]struct{handle:u64,seed,inspected:u32}
    for time,i in times {
        if !testing.expect(t,test_world_clear(&f.w)) {return}
        e:=fixture_emitter(f,emitter)
        core.add(&f.ids,e,core.Id{42})
        fixture_settle(f)
        spawned:=fixture_emitter(f,emitter)
        frame:=core.Frame_Time{dt=0.125,alpha=1}
        fixture_tick(f,time,frame)
        fixture_sync(f,{0,1},time,frame)
        shown:=shown_find(&f.sync,e,0)
        if !testing.expect(t,shown!=nil && shown.desc.spec!=nil) {return}
        testing.expect_value(t,shown.desc.id,u64(e))
        other:=shown_find(&f.sync,spawned,0)
        if !testing.expect(t,other!=nil && other.desc.spec!=nil) {return}
        by_handle:=Emitter_Desc{id=u64(spawned)}
        testing.expect_value(t,other.desc.id,by_handle.id)
        testing.expect_value(t,particle_seed(&other.desc),particle_seed(&by_handle))
        row:Gpu_Emitter
        slot:=Pool_Slot{desc=shown.desc,stateless=shown.desc.stateless}
        emitter_row(&row,&slot,shown.desc.capacity)
        first,_,alive:=stateless_eval(&shown.desc,0)
        if !testing.expect(t,alive) {return}
        samples[i]={shown.desc.id,row.random.x,first.seed}
    }
    for sample,i in samples[1:] {
        testing.expect(t,samples[i].handle!=sample.handle)
        testing.expect_value(t,samples[0].seed,sample.seed)
        testing.expect_value(t,samples[0].inspected,sample.inspected)
    }
}

@(test)
new_emitters_start_at_the_current_pose_then_interpolate_motion :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    e:=fixture_emitter(f,Particle_Emitter{active=true},{8,2,-16})
    current:=mm.TRANSFORM_IDENTITY;current.position={8,2,-16}
    time,frame:=core.Time{playing=true},core.Frame_Time{dt=1.0/60}
    fixture_sync(f,{0,1},time,frame)
    testing.expect_value(t,len(f.sync.shown.values),1)
    testing.expect_value(t,f.sync.shown.values[0].transform,mm.transform_matrix(current))
    next:=current;next.position.x+=2
    core.edit(&f.worlds,e)^=core.World_Transform{next,current}
    frame.alpha=.5
    fixture_sync(f,{0,1},time,frame)
    midpoint:=current;midpoint.position.x+=1
    testing.expect_value(t,f.sync.shown.values[0].transform,mm.transform_matrix(midpoint))
}

// A burst a game asks for in a tick, and the bursts of the effect, start
// once: a rollback that runs those ticks again leaves the births it repeats
// as started, and only what comes after starts.
@(test)
a_rollback_does_not_start_the_same_burst_twice :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    e:=fixture_emitter(f,Particle_Emitter{active=true,loop=true})
    // The effect: a burst of 7 at the start of each cycle of half a second, nothing else.
    clock_of(&f.clocks,e)
    f.clocks.playing=true
    clock:=clock_find(&f.clocks,e)
    clock.resolved=emission_key({},0)
    clock.emission={duration=0.5,longest=1,tail=1}
    clock.emission.bursts[0]={count=7}
    id:=core.World_Id{0,1}
    tick :: proc(f:^Emitters_Fixture,e:core.Entity,at:int) {
        // The game asks for a burst at the tenth tick, in fixed: a rollback asks again.
        if at==10 {burst(&f.requests,e,50)}
        fixture_tick(f,TICK)
    }
    for at in 0..<5 {tick(f,e,at)}
    saved:Particle_Clocks
    defer core.value_free(&saved,type_info_of(Particle_Clocks))
    testing.expect(t,core.value_copy(&saved,&f.clocks,type_info_of(Particle_Clocks)))
    saved_emitter,_:=core.get(&f.emitters,e)
    for at in 5..<20 {tick(f,e,at)}
    fixture_sync(f,id,TICK)
    shown:=shown_find(&f.sync,e,0)
    // 0.333 s: the burst of the first cycle, 7, and the one asked, 50.
    testing.expect_value(t,shown.started,u64(57))
    // The rollback: the clocks of five ticks in, and the ticks again with the same request.
    testing.expect(t,core.value_copy(&f.clocks,&saved,type_info_of(Particle_Clocks)))
    core.edit(&f.emitters,e)^=saved_emitter
    for at in 5..<20 {tick(f,e,at)}
    clock=clock_find(&f.clocks,e)
    testing.expect_value(t,clock.burst_seq,u16(1))
    testing.expect_value(t,clock.emitted,u64(57))
    started_before:=shown_find(&f.sync,e,0).started
    spawns:=births_since(clock,&started_before)
    for s in spawns {testing.expect_value(t,s.count,u32(0))}
    fixture_sync(f,id,TICK)
    testing.expect_value(t,shown_find(&f.sync,e,0).started,u64(57))
    // The second cycle starts its burst once.
    for at in 20..<31 {tick(f,e,at)}
    clock=clock_find(&f.clocks,e)
    started:=shown_find(&f.sync,e,0).started
    fresh:=births_since(clock,&started)
    total:u32
    for s in fresh {total+=s.count}
    testing.expect_value(t,total,u32(7))
    testing.expect_value(t,fresh[0].per,u32(7))
}

@(test)
a_frame_that_sees_an_older_copy_starts_only_what_comes_after_it :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    e:=fixture_emitter(f,Particle_Emitter{active=true,loop=true})
    for _ in 0..<2 {fixture_tick(f,TICK)}
    clock:=clock_find(&f.clocks,e)
    clock.resolved=emission_key({},0)
    clock.emission={duration=1,rate=60,longest=1,tail=1}
    for _ in 0..<30 {fixture_tick(f,TICK)}
    saved:Particle_Clocks
    defer core.value_free(&saved,type_info_of(Particle_Clocks))
    testing.expect(t,core.value_copy(&saved,&f.clocks,type_info_of(Particle_Clocks)))
    first:=clock_find(&f.clocks,e).emitted
    for _ in 0..<10 {fixture_tick(f,TICK)}
    fixture_sync(f,{0,1},TICK)
    ahead:=shown_find(&f.sync,e,0).started
    testing.expect(t,ahead>first)
    testing.expect(t,core.value_copy(&f.clocks,&saved,type_info_of(Particle_Clocks)))
    f.clock_revision+=1
    fixture_sync(f,{0,1},TICK)
    testing.expect_value(t,shown_find(&f.sync,e,0).started,first)
}

// The clock of an emitter and what the renderer was told of it go when its
// emitter or its place goes, from what the tables say changed.
@(test)
the_clock_and_the_shown_of_an_emitter_that_goes_are_dropped :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    kept:=fixture_emitter(f,Particle_Emitter{active=true,loop=true})
    gone:=fixture_emitter(f,Particle_Emitter{active=true,loop=true},{1,0,0})
    unplaced:=fixture_emitter(f,Particle_Emitter{active=true,loop=true},{2,0,0})
    fixture_tick(f,TICK)
    fixture_sync(f,{0,1},TICK)
    testing.expect(t,len(f.clocks.clocks.values)==3 && len(f.sync.shown.values)==3)
    core.remove(&f.emitters,gone)
    core.remove(&f.worlds,unplaced)
    fixture_settle(f)
    fixture_tick(f,TICK)
    fixture_sync(f,{0,1},TICK)
    testing.expect(t,clock_find(&f.clocks,kept)!=nil && clock_find(&f.clocks,gone)==nil && clock_find(&f.clocks,unplaced)==nil)
    testing.expect(t,shown_find(&f.sync,kept,0)!=nil && shown_find(&f.sync,gone,0)==nil && shown_find(&f.sync,unplaced,0)==nil)
}

// A frame tells the GPU only of the emitters that changed: none when nothing
// did or an asset no effect reads went, and alone the one that moved, was
// hidden, shows another effect, got other values, started births or whose
// effect changed. The tick resolves again only the emissions whose effect or
// values changed. Frames that change nothing allocate nothing.
@(test)
a_frame_tells_only_the_emitters_that_changed :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    folder:=base.test_folder(t,"vfx-told")
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    path:=strings.concatenate({folder,"/other.particle"},context.temp_allocator)
    other:=effect.PARTICLE_DEFAULTS
    other.rate=3
    testing.expect_value(t,effect.particle_save(path,&types,{id={7,8},info=other}),asset.Error.None)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder})) {return}
    defer host.assets_destroy(&assets)
    f.app.assets=&assets
    // A mesh no effect reads, as a terrain piece is.
    positions:=[3]geom.Vec3{{0,0,0},{1,0,0},{0,1,0}}
    indices:=[3]u32{0,1,2}
    piece,made:=host.assets_mesh_generate(&assets,{positions=positions[:],indices=indices[:]})
    testing.expect(t,made)
    emitters:[5]core.Entity
    for &e,i in emitters {e=fixture_emitter(f,Particle_Emitter{active=true,loop=true},{f32(i),0,0})}
    // A simulated burst needs one upload even as its clock advances.
    core.edit(&f.emitters,emitters[4]).preset=.Smoke
    EDITOR :: core.Time{}
    frame :: proc(f:^Emitters_Fixture) {
        fixture_tick(f,EDITOR)
        fixture_sync(f,{0,1},EDITOR)
    }
    for _ in 0..<2 {frame(f)}
    // A rate no effect has: an emission resolved again loses it.
    SEEN :: f32(-1)
    for &clock in f.clocks.clocks.values {clock.emission.rate=SEEN}
    Change :: enum {None,Moved,Hidden,Retargeted,Override,Births,Released,Effect}
    cases:=[?]struct{change:Change,emitter:int}{
        {.None,-1},{.Moved,0},{.Hidden,1},{.Retargeted,2},{.Override,3},{.Births,4},{.Released,-1},{.Effect,2},{.None,-1},
    }
    for c in cases {
        e:=emitters[max(c.emitter,0)]
        switch c.change {
        case .None:
        case .Moved:
            place:=mm.TRANSFORM_IDENTITY
            place.position={5,5,5}
            core.edit(&f.worlds,e)^=core.World_Transform{place,place}
        case .Hidden: core.add(&f.hidden,e,erender.Hidden{})
        case .Retargeted: core.edit(&f.emitters,e).particle={7,8}
        case .Override:
            override:Particle_Override
            testing.expect_value(t,value_set(&override,"rate",f32(55)),Error.None)
            core.add(&f.overrides,e,override)
        case .Births: births_add(clock_of(&f.clocks,e),0,4,4,0)
        case .Released: testing.expect(t,host.assets_mesh_release(&assets,piece))
        case .Effect:
            other.rate=9
            testing.expect_value(t,effect.particle_save(path,&types,{id={7,8},info=other}),asset.Error.None)
            testing.expect(t,host.assets_reload(&assets,{7,8}))
        }
        fixture_settle(f)
        frame(f)
        told:=f.sync.told[:]
        if c.emitter<0 {
            testing.expectf(t,len(told)==0,"%v: no emitter changed and %d were told",c.change,len(told))
        } else {
            testing.expectf(t,len(told)==1 && told[0]==e,"%v: only its emitter is told, not %v",c.change,told)
        }
        resolved:=c.change==.Retargeted || c.change==.Override || c.change==.Effect
        for other in emitters {
            clock:=clock_find(&f.clocks,other)
            again:=clock.emission.rate!=SEEN
            testing.expectf(t,again==(resolved && other==e),"%v: the emission of %v is resolved again: %v",c.change,other,again)
            clock.emission.rate=SEEN
        }
    }
    // The same analytical burst only needs another row when its age changes.
    e:=emitters[3]
    births_add(clock_of(&f.clocks,e),0,4,4,0)
    frame(f)
    before:=shown_find(&f.sync,e,0).desc.spawns[0]
    fixture_sync(f,{0,1},EDITOR)
    testing.expect(t,len(f.sync.told)==0 && before.count==4)
    frame(f)
    testing.expect(t,len(f.sync.told)==1 && f.sync.told[0]==e &&
        shown_find(&f.sync,e,0).desc.spawns[0].age>before.age)
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    {
        context.allocator=mem.tracking_allocator(&tracker)
        for _ in 0..<4 {frame(f)}
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))
}

@(test)
an_effects_layers_keep_independent_clocks_and_share_resolved_values :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    folder:=base.test_folder(t,"vfx-layers")
    path:=strings.concatenate({folder,"/torch.particle"},context.temp_allocator)
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    id:=base.Asset_Id{3,7}
    flame:=effect.particle_preset(.Fire)
    // Many more layers than a few: a system of emitters is one effect.
    layers:[15]effect.Particle_Info
    for &layer,i in layers {
        layer=effect.particle_preset(.Smoke)
        layer.rate=f32(i+1)
    }
    if !testing.expect_value(t,effect.particle_save(path,&types,{id=id,info=flame,layers=layers[:]}),asset.Error.None) {
        return
    }
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder})) {return}
    defer host.assets_destroy(&assets)
    f.app.assets=&assets
    emitter:=PARTICLE_EMITTER_DEFAULT
    emitter.particle=id
    first:=fixture_emitter(f,emitter)
    second:=fixture_emitter(f,emitter)
    fixture_tick(f,TICK)
    fixture_sync(f,{0,1},TICK)
    flame_clock,smoke_clock:=clock_find(&f.clocks,first),clock_find(&f.clocks,first,1)
    if !testing.expect(t,flame_clock!=nil && smoke_clock!=nil) {return}
    testing.expect_value(t,flame_clock.emission.rate,flame.rate)
    testing.expect_value(t,smoke_clock.emission.rate,layers[0].rate)
    for layer,i in layers {
        clock,shown:=clock_find(&f.clocks,first,i+1),shown_find(&f.sync,first,i+1)
        if !testing.expectf(t,clock!=nil && shown!=nil,"layer %d has a clock and was told",i+1) {continue}
        testing.expectf(t,clock.emission.rate==layer.rate && shown.desc.info.rate==layer.rate,"layer %d emits %v",i+1,clock.emission.rate)
    }
    whole,_:=status(&f.clocks,PARTICLE_EMITTER_DEFAULT,first)
    testing.expect_value(t,whole.layers,u8(1+len(layers)))
    flame_a,flame_b:=shown_find(&f.sync,first,0),shown_find(&f.sync,second,0)
    if testing.expect(t,flame_a!=nil && flame_b!=nil) {
        testing.expect(t,flame_a.desc.spec!=nil && flame_a.desc.spec==flame_b.desc.spec)
    }
    pause(&f.requests,first)
    fixture_tick(f,TICK)
    testing.expect(t,clock_find(&f.clocks,first).paused && clock_find(&f.clocks,first,1).paused)
    testing.expect(t,!clock_find(&f.clocks,second).paused && !clock_find(&f.clocks,second,1).paused)
    core.remove(&f.emitters,first)
    fixture_settle(f)
    fixture_tick(f,TICK)
    fixture_sync(f,{0,1},TICK)
    testing.expect(t,clock_find(&f.clocks,first,1)==nil)
    testing.expect(t,core.entity_map_get(&f.sync.layers[0],first)==nil)
}

@(test)
the_edit_controls_use_the_preview_flag_and_respect_single_cycles :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    emitter:=fixture_emitter(f,Particle_Emitter{active=true,preset=.Muzzle_Flash})
    start(&f.requests,emitter)
    fixture_tick(f,{}, {dt=0.1})
    if !testing.expect(t,core.at(&f.emitters,0).preview) {return}
    for _ in 0..<6 {fixture_tick(f,{}, {dt=0.1})}
    clock:=clock_find(&f.clocks,emitter)
    testing.expect(t,clock.done && clock.emitted==7)
    stop(&f.requests,emitter)
    fixture_tick(f,{}, {dt=0.1})
    testing.expect(t,core.at(&f.emitters,0).active && !core.at(&f.emitters,0).preview)
}

// Frames of 1/8 s add up exactly.
@(private="file")
steps :: proc(e:^Emission,looping:bool,clock:^Emitter_Clock,frames:int,moved:f32=0) -> (total:u64) {
    position:[3]f32
    before:=clock.emitted
    for _ in 0..<frames {
        position.x+=moved
        emission_step(clock,e,true,looping,position,0.125)
    }
    return clock.emitted-before
}

@(private="file")
emission :: proc(info:effect.Particle_Info) -> Emission {
    copy:=info
    return emission_of(nil,&copy)
}

@(test)
emission_follows_rate_bursts_and_distance :: proc(t:^testing.T) {
    e:=emission({duration=1,rate=10,lifetime={1,1}})
    clock:Emitter_Clock
    testing.expect_value(t,steps(&e,true,&clock,8),u64(10))
    info:=effect.Particle_Info{duration=1,lifetime={1,1}}
    info.bursts[0]={count=5}
    info.bursts[1]={time=0.5,count=2,cycles=2,interval=0.25}
    e=emission(info)
    clock={}
    // 2.375 s: the first burst three times, the second in two cycles.
    testing.expect_value(t,steps(&e,true,&clock,19),u64(3*5+2*2*2))
    // A burst starts all its particles at one instant; the repeats a step reaches go in one group.
    for b in clock.births[:clock.birth_count] {testing.expect(t,b.per==b.count)}
    clock={}
    emission_step(&clock,&e,true,true,{},1)
    // (0, 1]: the first burst at 0 and 1, the second twice in between.
    testing.expect_value(t,clock.birth_count,u32(3))
    repeat:=clock.births[2]
    testing.expect(t,repeat.count==4 && repeat.per==2 && repeat.spacing==0.25 && repeat.time==0.5)
    e=emission({duration=1,rate_over_distance=2,lifetime={1,1}})
    clock={}
    // The first frame places the emitter; the nine after it travel a metre each.
    testing.expect_value(t,steps(&e,true,&clock,10,moved=1),u64(18))
}

// The CPU reads curves and gradients as particles.slang does, at their ends
// and between keys closer than it divides by.
@(test)
curves_read_on_the_cpu_as_the_shader_reads_them :: proc(t:^testing.T) {
    c:=effect.Particle_Curve{values={2,4,8,6,6,6,6,6},times={0.25,0.5,0.500002,1,1,1,1,1}}
    for point in ([][2]f32{{-1,2},{0.25,2},{0.375,3},{0.5,4},{2,6}}) {
        testing.expect_value(t,keys_at(c.times[:],c.values[:],point.x),point.y)
    }
    // Two microseconds apart, the shader ramps over ten: a tenth of the way.
    near:=keys_at(c.times[:],c.values[:],0.500001)
    testing.expectf(t,abs(near-4.4)<0.05,"between keys closer than 1e-5: %v",near)
    g:effect.Particle_Gradient
    for &key in g.colors {key={0,0,1,0}}
    g.colors[0]={1,0,0,1}
    g.times={0.5,1,1,1,1,1,1,1}
    testing.expect_value(t,keys_at(g.times[:],g.colors[:],0),[4]f32{1,0,0,1})
    testing.expect_value(t,keys_at(g.times[:],g.colors[:],0.75),[4]f32{0.5,0,0.5,0.5})
    testing.expect_value(t,keys_at(g.times[:],g.colors[:],3),[4]f32{0,0,1,0})
}

// particles.slang copies values of the plugin by hand: each is the Odin one.
@(test)
the_values_particles_slang_copies_are_those_of_the_plugin :: proc(t:^testing.T) {
    defines:=make(map[string]u64,context.temp_allocator)
    rest:=string(#load("../shaders/particles.slang"))
    testing.expect(t,strings.contains(rest,"//! mirai constant EMITTER_CAPACITY uint ../runtime/gpu.odin"))
    for line in strings.split_lines_iterator(&rest) {
        words:=strings.fields(line,context.temp_allocator)
        if len(words)<3 || words[0]!="#define" || !strings.has_suffix(words[2],"u") {continue}
        if value,ok:=strconv.parse_u64(words[2][:len(words[2])-1]);ok {defines[words[1]]=value}
    }
    expect :: proc(t:^testing.T,defines:map[string]u64,name:string,value:u64,loc:=#caller_location) {
        got,found:=defines[name]
        testing.expectf(t,found && got==value,"%s is %v in particles.slang (found: %v) and %v in the plugin",name,got,found,value,loc=loc)
    }
    Value :: struct {name:string,value:u64}
    for each in ([]Value{
        {"PARTICLE_FLAG_ACTIVE",FLAG_ACTIVE},{"PARTICLE_FLAG_RESET",FLAG_RESET},{"PARTICLE_FLAG_LOCAL",FLAG_LOCAL},{"PARTICLE_FLAG_LIT",FLAG_LIT},
        {"PARTICLE_FLAG_SORT",FLAG_SORT},{"PARTICLE_FLAG_PAUSED",FLAG_PAUSED},{"PARTICLE_FLAG_ADDITIVE",FLAG_ADDITIVE},{"PARTICLE_FLAG_RELATIVE",FLAG_RELATIVE},
        {"PARTICLE_FLAG_MOVED",FLAG_MOVED},{"PARTICLE_FLAG_BIRTHS",FLAG_BIRTHS},{"PARTICLE_FLAG_PREPARE",FLAG_PREPARE},
        {"PARTICLE_STATE_BYTES",STATE_BYTES},{"PARTICLE_SPAWNS",SPAWNS},
        {"PARTICLE_EVENT_CAPACITY",EVENT_CAPACITY},{"PARTICLE_EVENTS_AT",EVENTS_AT/4},{"PARTICLE_EVENT_WORDS",size_of(Gpu_Event)/4},
        {"PARTICLE_RESOURCES",RESOURCE_ROWS},{"PARTICLE_RESOURCE_BYTES",size_of(Gpu_Resource)},
        {"PARTICLE_STAGES",erender.PROGRAM_STAGES},{"PARTICLE_STAGE_BYTES",size_of(Gpu_Stage)},{"PARTICLE_BIRTH_BYTES",size_of(Gpu_Birth)},
    }) {expect(t,defines,each.name,each.value)}
    kinds :: proc(t:^testing.T,defines:map[string]u64,kind:typeid,prefix:string,none:bool,loc:=#caller_location) {
        for field in reflect.enum_fields_zipped(kind) {
            if !none && field.name=="None" {continue}
            expect(t,defines,strings.concatenate({prefix,strings.to_upper(field.name,context.temp_allocator)},context.temp_allocator),u64(field.value),loc)
        }
    }
    kinds(t,defines,effect.Particle_Shape,"PARTICLE_SHAPE_",true)
    kinds(t,defines,effect.Particle_Render,"PARTICLE_RENDER_",true)
    kinds(t,defines,effect.Particle_Collision,"PARTICLE_COLLISION_",false)
    kinds(t,defines,effect.Particle_Facing,"PARTICLE_FACING_",true)
    kinds(t,defines,effect.Particle_Flipbook_Mode,"PARTICLE_FLIPBOOK_",true)
    kinds(t,defines,effect.Particle_Event,"PARTICLE_EVENT_",false)
    kinds(t,defines,Resource_Kind,"PARTICLE_RESOURCE_",true)
    kinds(t,defines,Stage_Kind,"PARTICLE_STAGE_",true)
}

@(test)
emitter_modules_match_the_shader_rows_and_bound_motion :: proc(t:^testing.T) {
    #assert(size_of(Gpu_Emitter)==size_of(shaders.Particle_Emitter))
    #assert(offset_of(Gpu_Emitter,swirl)==offset_of(shaders.Particle_Emitter,swirl))
    #assert(offset_of(Gpu_Emitter,style)==offset_of(shaders.Particle_Emitter,style))
    #assert(offset_of(Gpu_Emitter,modes)==offset_of(shaders.Particle_Emitter,modes))
    info:Emitter_Info
    m:=&info.info
    m.lifetime={1,1}
    s:=Pool_Slot{fresh=true,desc={spec=&info,transform=1,previous=1}}
    row:Gpu_Emitter
    emitter_row(&row,&s,4096)
    testing.expect(t,row.swirl=={} && row.style=={} && row.modes=={})
    Case :: struct {render:effect.Particle_Render,pivot:[2]f32,packed:[4]f32}
    m.beam_end,m.beam_arc={1,2,3},4
    for c in ([?]Case{{.Billboard,effect.PARTICLE_DEFAULTS.pivot,{}},
        {.Velocity,{0,0},{1,-1,0,0}},{.Horizontal,{1,.75},{-1,.5,0,0}},
        {.Beam,{0,0},{1,2,3,4}}}) {
        m.render,m.pivot=c.render,c.pivot
        emitter_row(&row,&s,4096)
        testing.expect_value(t,row.beam,c.packed)
    }
    m.render=.Billboard
    m.vortex_strength,m.vortex_pull,m.orbit_speed,m.orbit_radius=-3,2,-4,12
    m.ribbon_taper,m.ribbon_fade,m.velocity_align,m.spin_drag=0.25,0.75,0.5,8
    m.radial_speed,m.flipbook_mode,m.noise_octaves=-20,.Random_Start,3
    emitter_row(&row,&s,4096)
    testing.expect_value(t,row.swirl,[4]f32{-3,2,-4,12})
    testing.expect_value(t,row.style,[4]f32{0.25,0.75,0.5,8})
    testing.expect_value(t,row.modes,[4]u32{3,4,transmute(u32)f32(-20),0})
    pool:Pool
    emitter_bounds(&pool,&s)
    testing.expect(t,!s.unbounded && s.bounds_min.x<=-32 && s.bounds_max.z>=32)
    vortex:=s.bounds_max.x
    m.vortex_strength,m.vortex_pull=0,0
    emitter_bounds(&pool,&s)
    testing.expect(t,s.bounds_max.x<vortex)
    m.noise=1
    previous:=s.bounds_max.x
    for octaves in 0..=3 {
        m.noise_octaves=u32(octaves)
        emitter_bounds(&pool,&s)
        testing.expect(t,s.bounds_max.x==previous if octaves==1 else s.bounds_max.x>previous)
        previous=s.bounds_max.x
    }
    m.stretch=1
    emitter_bounds(&pool,&s)
    testing.expect(t,s.bounds_max.x>previous)
    s.desc.previous[0,3]=20
    emitter_bounds(&pool,&s)
    testing.expect(t,s.unbounded)
}

@(test)
a_single_cycle_ends_when_its_last_particles_die :: proc(t:^testing.T) {
    e:=emission({duration=1,rate=10,lifetime={0.25,0.5}})
    e.bursts[0]={time=1,count=3}
    clock:Emitter_Clock
    testing.expect_value(t,steps(&e,false,&clock,8),u64(13))
    testing.expect(t,!clock.done)
    testing.expect_value(t,steps(&e,false,&clock,3),u64(0))
    testing.expect(t,!clock.done)
    // The last one, born at the end of the cycle, lives half a second.
    steps(&e,false,&clock,2)
    testing.expect(t,clock.done)
}

@(test)
a_prewarmed_emitter_starts_full :: proc(t:^testing.T) {
    info:=effect.Particle_Info{prewarm=true,duration=1,rate=20,lifetime={2,2}}
    e:=emission(info)
    clock:Emitter_Clock
    emission_step(&clock,&e,true,true,{},1.0/60)
    testing.expect(t,clock.emitted>=40)
    // Born over a whole life before the clock started.
    testing.expect(t,clock.births[0].time==-2 && clock.births[0].count==40)
    before:=clock.emitted
    emission_step(&clock,&e,true,true,{},1.0/60)
    testing.expect(t,clock.emitted-before<2)
    testing.expect(t,emitter_capacity(&info)>=40)
}

@(test)
clocks_keep_a_bounded_list_of_births_without_losing_any :: proc(t:^testing.T) {
    clock:Emitter_Clock
    clock.last=-max(f64)
    for i in 0..<20 {births_add(&clock,f64(i)*0.1,3,3,0)}
    testing.expect_value(t,clock.birth_count,u32(PARTICLE_BIRTHS))
    total:u32
    for b in clock.births[:clock.birth_count] {total+=b.count}
    testing.expect_value(t,u64(total),clock.emitted)
    testing.expect_value(t,clock.births[0].first,u64(0))
    // A renderer that started a group in part starts the rest from its next instant.
    started:=u64(clock.births[PARTICLE_BIRTHS-1].first+1)
    clock.time=2
    spawns:=births_since(&clock,&started)
    testing.expect_value(t,spawns[0].count,u32(0))
    testing.expect_value(t,started,clock.emitted)
}

@(test)
an_instance_shows_its_values_over_those_of_its_effect :: proc(t:^testing.T) {
    override:Particle_Override
    testing.expect_value(t,value_set(&override,"rate",f32(55)),Error.None)
    testing.expect_value(t,value_set(&override,"colors.1",[4]f32{1,0,0,1}),Error.None)
    testing.expect_value(t,value_set(&override,"bursts.2.count",u32(7)),Error.None)
    testing.expect_value(t,value_set(&override,"size_over_life.values.3",f32(2)),Error.None)
    // A parameter of its program is a value too, which the fields leave out.
    testing.expect_value(t,value_set(&override,"parameters.heat",f32(0.8)),Error.None)
    info:=particle_resolve(nil,{},&override)
    testing.expect_value(t,info.rate,f32(55))
    testing.expect_value(t,info.colors[1],[4]f32{1,0,0,1})
    testing.expect_value(t,info.colors[0],effect.PARTICLE_DEFAULTS.colors[0])
    testing.expect_value(t,info.bursts[2].count,u32(7))
    testing.expect_value(t,info.size_over_life.values[3],f32(2))
    testing.expect_value(t,info.lifetime,effect.PARTICLE_DEFAULTS.lifetime)
    checked:effect.Particle_Info
    testing.expect_value(t,particle_resolve_checked(nil,{},&override,&checked),Error.None)
    value_remove(&override,"rate")
    testing.expect_value(t,override.count,u32(4))
    testing.expect_value(t,particle_resolve(nil,{},&override).rate,effect.PARTICLE_DEFAULTS.rate)
    // Without a program, a parameter has nothing to give.
    program:Program
    testing.expect(t,particle_program_check(nil,&info,nil,&override,&program)!="")
}

@(test)
invalid_instance_values_say_what_to_correct :: proc(t:^testing.T) {
    resolved:=effect.PARTICLE_DEFAULTS
    resolved.size_over_life.times[1]=0.1
    joint:Particle_Override
    testing.expect_value(t,value_set(&joint,"size_over_life.times.2",f32(0.2),&resolved),Error.None)
    testing.expect_value(t,value_set(&joint,"size_over_life.times.2",f32(0.05),&resolved),Error.Invalid_Value)
    override:Particle_Override
    long:[effect.PARTICLE_NAME_BYTES]u8
    for &c in long {c='a'}
    testing.expect_value(t,value_set(&override,"rates",f32(1)),Error.Unknown_Field)
    testing.expect_value(t,value_set(&override,"parameters.",f32(1)),Error.Unknown_Field)
    testing.expect_value(t,value_set(&override,strings.concatenate({"parameters.",string(long[:])},context.temp_allocator),f32(1)),Error.Unknown_Field)
    testing.expect_value(t,value_set(&override,"rate",u32(1)),Error.Type_Mismatch)
    testing.expect_value(t,value_set(&override,"parameters.heat","hot"),Error.Type_Mismatch)
    testing.expect_value(t,value_set(&override,"parameters.heat",[5]f32{}),Error.Type_Mismatch)
    testing.expect_value(t,value_set(&override,"parameters.heat",[2]f32{1,math.nan_f32()}),Error.Invalid_Value)
    testing.expect_value(t,value_set(&override,"rate",f32(-1)),Error.Invalid_Value)
    testing.expect_value(t,value_set(&override,"rate",math.inf_f32(1)),Error.Invalid_Value)
    testing.expect_value(t,value_set(&override,"size_over_life.times.1",f32(2)),Error.Invalid_Value)
    testing.expect_value(t,value_set(&override,"material",base.Asset_Id{1,2}),Error.Effect_Field)
    testing.expect_value(t,override.count,u32(0))
    testing.expect_value(t,value_set(&override,"render",effect.Particle_Render.Mesh),Error.None)
    for path in ([?]string{"drag","shell","soft","stretch","bounce","friction","noise","gravity","intensity","inherit_velocity","duration","rate","noise_speed","collision_life","noise_frequency"}) {
        testing.expect_value(t,value_set(&override,path,f32(0.5)),Error.None)
    }
    testing.expect_value(t,value_set(&override,"attractor_strength",f32(1)),Error.Override_Capacity)
    testing.expect_value(t,value_set(&override,"parameters.heat",f32(1)),Error.Override_Capacity)
    testing.expect(t,len(error_message(.Override_Capacity))>0)
    // A hostile row: a count past the room is refused, not read past.
    override.count=PARTICLE_OVERRIDE_CAPACITY+3
    testing.expect_value(t,value_set(&override,"rate",f32(1)),Error.Invalid_Value)
}

// The parameters an instance gives come back as its program declares them:
// numbers of their kind, or a texture.
@(test)
program_parameters_of_an_instance_come_back_as_their_program_declares_them :: proc(t:^testing.T) {
    override:Particle_Override
    testing.expect_value(t,value_set(&override,"parameters.speed",f32(3)),Error.None)
    testing.expect_value(t,value_set(&override,"parameters.tint",[3]f32{1,0.5,0}),Error.None)
    testing.expect_value(t,value_set(&override,"parameters.count",u32(4)),Error.None)
    testing.expect_value(t,value_set(&override,"parameters.pattern",base.Asset_Id{7,8}),Error.None)
    testing.expect_value(t,value_set(&override,"parameters.speed",f32(5)),Error.None)
    testing.expect_value(t,override.count,u32(4))
    declared:=[?]erender.Program_Parameter{{name="speed",kind=.Float,components=1},{name="tint",kind=.Float,components=3},{name="count",kind=.Uint,components=1},{name="pattern",kind=.Texture,components=1}}
    program:=erender.Program{name="Test",parameters=declared[:]}
    Want :: struct {name:string,kind:asset.Parameter_Kind,components:u8,value:[4]f64,texture:base.Asset_Id}
    for want in ([?]Want{{"speed",.Float,1,{5,0,0,0},{}},{"tint",.Float,3,{1,0.5,0,0},{}},{"count",.Uint,1,{4,0,0,0},{}},{"pattern",.Texture,1,{},{7,8}}}) {
        at:=-1
        for name,i in override.names[:override.count] {if name==parameter_hash(want.name) {at=i}}
        parameter,ok:=value_parameter(&program,override.names[max(at,0)],override.values[max(at,0)])
        testing.expectf(t,at>=0 && ok && base.text_get(parameter.name[:])==want.name && parameter.kind==want.kind && parameter.components==want.components && parameter.value==want.value && parameter.texture==want.texture,"%s comes back as %v",want.name,parameter)
    }
    _,undeclared:=value_parameter(&program,parameter_hash("heat"),{})
    testing.expect(t,!undeclared)
}

@(test)
requests_control_an_emitter_from_the_next_step :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    e:=fixture_emitter(f,Particle_Emitter{loop=true})
    fixture_tick(f,TICK)
    clock:=clock_find(&f.clocks,e)
    testing.expect(t,clock!=nil && clock.emitted==0)
    // Start and stop set active, the field the emitter emits by.
    start(&f.requests,e)
    fixture_tick(f,TICK)
    testing.expect(t,core.at(&f.emitters,0).active)
    status_now,_:=status(&f.clocks,core.at(&f.emitters,0),e)
    testing.expect_value(t,status_now.state,Particle_State.Playing)
    pause(&f.requests,e)
    fixture_tick(f,TICK)
    paused_at:=clock_find(&f.clocks,e).time
    for _ in 0..<5 {fixture_tick(f,TICK)}
    testing.expect_value(t,clock_find(&f.clocks,e).time,paused_at)
    resume(&f.requests,e)
    burst(&f.requests,e,12)
    fixture_tick(f,TICK)
    clock=clock_find(&f.clocks,e)
    testing.expect(t,clock.time>paused_at)
    testing.expect(t,clock.emitted>=12)
    generation,emitted:=clock.generation,clock.emitted
    restart(&f.requests,e)
    fixture_tick(f,TICK)
    clock=clock_find(&f.clocks,e)
    testing.expect_value(t,clock.generation,generation+1)
    testing.expect_value(t,clock.first,emitted)
    // The renderer starts the new generation from its first birth.
    fixture_sync(f,{0,1},TICK)
    testing.expect_value(t,shown_find(&f.sync,e,0).generation,generation+1)
    stop(&f.requests,e)
    fixture_tick(f,TICK)
    testing.expect(t,!core.at(&f.emitters,0).active)
    // Nothing it started since its restart is alive.
    status_now,_=status(&f.clocks,core.at(&f.emitters,0),e)
    testing.expect_value(t,status_now.state,Particle_State.Idle)
    // An entity without an emitter is refused.
    other:=core.create(&f.entities)
    burst(&f.requests,other,3)
    fixture_tick(f,TICK)
    refused:=core.problem_find(&f.problems,other,"vfx.request")
    if testing.expect(t,refused!=nil && refused.count==1) {
        testing.expect_value(t,core.problem_text(refused),"a Burst request of Particle_Requests did nothing on this entity (Invalid_Entity): Name a live entity that has a Particle_Emitter")
    }
}

@(test)
large_sorted_effects_keep_their_requested_capacity :: proc(t:^testing.T) {
    pool:Pool
    if !testing.expect(t,pool_make(&pool,8192)) {return}
    defer pool_free(&pool)
    info:Emitter_Info
    desc:=Emitter_Desc{id=1,capacity=4096,spec=&info}
    desc.info.render,desc.info.sort=.Ribbon,.On
    if !testing.expect(t,pool_put(&pool,&desc)) {return}
    testing.expect_value(t,pool.slots[pool_slot_find(&pool,desc.id)].capacity,desc.capacity)
}

@(test)
requests_change_the_values_of_an_instance :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    e:=fixture_emitter(f,PARTICLE_EMITTER_DEFAULT)
    testing.expect_value(t,request_value(&f.requests,e,"rate",f32(80)),Error.None)
    testing.expect_value(t,request_value(&f.requests,e,"rate",f32(-1)),Error.Invalid_Value)
    testing.expect_value(t,request_value(&f.requests,e,"parameters.speed",f32(4)),Error.None)
    // Both in one step: the second finds the row the first adds.
    fixture_tick(f,TICK)
    override,has:=core.get(&f.overrides,e)
    testing.expect(t,has && override.count==2)
    // The clock follows the value of the instance from the next step.
    fixture_tick(f,TICK)
    testing.expect_value(t,clock_find(&f.clocks,e).emission.rate,f32(80))
    request_value_remove(&f.requests,e,"parameters.speed")
    fixture_tick(f,TICK)
    override,_=core.get(&f.overrides,e)
    testing.expect_value(t,override.count,u32(1))
    request_values_clear(&f.requests,e)
    fixture_tick(f,TICK)
    override,_=core.get(&f.overrides,e)
    testing.expect_value(t,override.count,u32(0))
}

// The clocks of the editor's preview go with the frames and do not reach a
// Play: the copy of the world starts its clocks over.
@(test)
a_play_starts_the_clocks_of_the_preview_over :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    e:=fixture_emitter(f,PARTICLE_EMITTER_DEFAULT)
    editor:=core.Time{playing=false,dt=0}
    for _ in 0..<5 {fixture_tick(f,editor,{dt=0.1,alpha=1})}
    testing.expect(t,clock_find(&f.clocks,e).time>0.45)
    testing.expect(t,!f.clocks.playing)
    fixture_tick(f,TICK)
    testing.expect(t,f.clocks.playing)
    testing.expect_value(t,clock_find(&f.clocks,e).time,f64(TICK.dt))
}

@(test)
done_effects_take_their_entity_with_them :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    e:=fixture_emitter(f,Particle_Emitter{active=true,destroy_when_done=true})
    fixture_tick(f,TICK)
    clock:=clock_find(&f.clocks,e)
    clock.resolved=emission_key({},0)
    clock.emission={duration=0.1,rate=30,longest=0.1,tail=0.1}
    for _ in 0..<20 {fixture_tick(f,TICK)}
    testing.expect(t,!core.alive(&f.entities,e))
}

@(test)
replaying_requests_and_culling_changes_only_clocks_and_birth_pairing :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    folder:=base.test_folder(t,"vfx-replay")
    id:=base.Asset_Id{0x766678,1}
    layers:=[2]effect.Particle_Info{layer_of("",120),layer_of("",60)}
    layers[0].max_instances=1
    if !fake_effect(t,folder,id,layers[:]) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder})) {return}
    defer host.assets_destroy(&assets)
    f.app.assets=&assets
    f.sync.shaders=7
    emitter:=Particle_Emitter{particle=id,active=true,loop=true}
    first:=fixture_emitter(f,emitter)
    second:=fixture_emitter(f,emitter,{10,0,0})
    listener:Particle_Channel
    base.text_set(listener.name[:],"impacts")
    core.add(&f.listeners,second,listener)
    fixture_settle(f)
    f.sources.count=1
    core.birth(&f.births,core.Birth{channel=core.birth_channel("warm")})
    burst(&f.requests,first,1)
    fixture_tick(f,TICK)
    testing.expect(t,clock_find(&f.clocks,second).culled)
    saved:Particle_Clocks
    if !testing.expect(t,core.value_copy(&saved,&f.clocks,type_info_of(Particle_Clocks))) {return}
    defer core.value_free(&saved,type_info_of(Particle_Clocks))
    f.sources.items[0].position={10,0,0}
    tick :: proc(f:^Emitters_Fixture,e:core.Entity,replay:bool) {
        restart(&f.requests,e)
        burst(&f.requests,e,4,1)
        core.birth(&f.births,core.Birth{channel=core.birth_channel("impacts"),by=e})
        time:=TICK
        time.tick,time.seconds,time.resimulating=1,f64(time.dt),replay
        fixture_tick(f,time)
    }
    before_request,_:=core.get(&f.emitters,second)
    tick(f,second,false)
    after_request,_:=core.get(&f.emitters,second)
    a,b,c:=clock_find(&f.clocks,first)^,clock_find(&f.clocks,second)^,clock_find(&f.clocks,second,1)^
    testing.expect(t,a.culled && !b.culled && b.time>0 && c.emitted>=4)
    channel:=f.clocks.channels[0]
    testing.expect_value(t,channel.emitted,u64(1))
    if !testing.expect(t,core.value_copy(&f.clocks,&saved,type_info_of(Particle_Clocks))) {return}
    core.edit(&f.emitters,second)^=before_request
    // A missed stamp must be read without filling the renderer cache.
    delete_key(&f.sync.effects,id)
    other:=base.Asset_Id{1,2}
    stamp:=Effect_Stamp{inputs=77,users=3}
    f.sync.effects[other]=stamp
    f.sync.effects_revision=assets.revision+1
    f.sync.births_lost=17
    before:=base.hash64(mem.ptr_to_bytes(&f.sync))
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    {
        context.allocator=mem.tracking_allocator(&tracker)
        tick(f,second,true)
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))
    testing.expect_value(t,base.hash64(mem.ptr_to_bytes(&f.sync)),before)
    testing.expect(t,len(f.sync.effects)==1 && f.sync.effects[other]==stamp)
    replayed,_:=core.get(&f.emitters,second)
    testing.expect_value(t,replayed,after_request)
    testing.expect(t,clock_find(&f.clocks,first)^==a && clock_find(&f.clocks,second)^==b)
    testing.expect(t,clock_find(&f.clocks,second,1)^==c && f.clocks.channels[0]==channel)
    testing.expect_value(t,f.channels.channels[channel.name].next,u64(1))
}

// What an effect draws with may load between a tick and its replay: the clocks read the effect
// again, and the World is the same while its emission is.
@(test)
an_asset_that_loads_before_a_replay_leaves_the_state_of_the_clocks :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    folder:=base.test_folder(t,"vfx-replay-load")
    id:=base.Asset_Id{0x766678,2}
    layers:=[1]effect.Particle_Info{layer_of("",120)}
    if !fake_effect(t,folder,id,layers[:]) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder})) {return}
    defer host.assets_destroy(&assets)
    f.app.assets=&assets
    e:=fixture_emitter(f,Particle_Emitter{particle=id,active=true,loop=true})
    fixture_settle(f)
    fixture_tick(f,TICK)
    saved:Emitters_World
    if !test_world_init(t,&saved) {return}
    defer test_world_destroy(&saved)
    if !testing.expect(t,test_world_copy(&saved,&f.w)) {return}
    time:=TICK
    time.tick,time.seconds=1,f64(time.dt)
    fixture_tick(f,time)
    read:=clock_find(&f.clocks,e).resolved
    hash:=core.world_state_hash(&f.w,test_world_info(&f.w))
    if !testing.expect(t,test_world_copy(&f.w,&saved)) {return}
    f.sync.effects[id]=Effect_Stamp{inputs=~f.sync.effects[id].inputs,users=1}
    time.resimulating=true
    fixture_tick(f,time)
    testing.expect(t,clock_find(&f.clocks,e).resolved!=read)
    testing.expect_value(t,core.world_state_hash(&f.w,test_world_info(&f.w)),hash)
}

// The births of a channel start once through a rollback: a tick run again
// that pushes a birth again does not start it twice, one only the corrected
// tick pushes starts at its place, one only the corrected run lacks is not
// started if the GPU had not started it, and the births after it keep theirs.
// A channel no emitter listens to keeps none.
@(test)
channel_births_start_once_through_a_rollback :: proc(t:^testing.T) {
    // Births of ticks 4 to 7 by slot (bit i: one at x = 10*tick+i), in the first run and in the
    // corrected one; started: the GPU started the first run before the rollback.
    Case :: struct {name:string,first,corrected:[4]u8,started:bool,expected:[]f32}
    cases:=[?]Case{
        {"the same births",{1,1,1,1},{1,1,1,1},true,nil},
        {"a birth only the corrected tick pushes",{1,1,1,1},{1,3,1,1},true,{51}},
        {"a birth the corrected tick lacks, started",{3,1,1,1},{1,1,1,1},true,nil},
        {"a birth the corrected tick lacks, not started",{3,1,1,1},{1,1,1,1},false,{40,50,60,70}},
        {"a birth only the corrected tick pushes, not started",{1,1,1,1},{1,3,1,1},false,{40,50,51,60,70}},
        {"a birth the correction moves a metre is the same",{1,1,1,1},{1,2,1,1},true,nil},
    }
    for c in cases {
        f,initialized:=emitters_fixture(t)
        if !initialized {return}
        IMPACTS,NOBODY:=core.birth_channel("impacts"),core.birth_channel("nobody")
        fixture_impacts(f)
        id:=core.World_Id{0,1}
        tick :: proc(f:^Emitters_Fixture,at:int,slots:u8,again:bool,impacts,nobody:core.Birth_Channel) {
            for i in 0..<8 {
                if slots&(1<<u8(i))!=0 {core.birth(&f.births,core.Birth{channel=impacts,position={f32(10*at+i),0,0},count=3})}
            }
            core.birth(&f.births,core.Birth{channel=nobody,count=1})
            time:=TICK
            time.tick,time.resimulating=u64(at),again
            fixture_tick(f,time)
        }
        for at in 0..<4 {tick(f,at,1,false,IMPACTS,NOBODY)}
        fixture_sync(f,id,TICK)
        saved:Particle_Clocks
        testing.expect(t,core.value_copy(&saved,&f.clocks,type_info_of(Particle_Clocks)))
        for at in 4..<8 {tick(f,at,c.first[at-4],false,IMPACTS,NOBODY)}
        testing.expect_value(t,len(f.clocks.channels),1)
        if c.started {fixture_sync(f,id,TICK)}
        testing.expect(t,core.value_copy(&f.clocks,&saved,type_info_of(Particle_Clocks)))
        core.value_free(&saved,type_info_of(Particle_Clocks))
        for at in 4..<8 {tick(f,at,c.corrected[at-4],true,IMPACTS,NOBODY)}
        fixture_sync(f,id,TICK)
        expect_births(t,f,c.name,c.expected)
        tick(f,8,1,false,IMPACTS,NOBODY)
        fixture_sync(f,id,TICK)
        testing.expectf(t,len(f.sync.births)==1 && f.sync.births[0].position.x==80,"%s: the birth after the rollback starts once at its place, not %v",c.name,f.sync.births[:])
    }
}

@(test)
a_channel_added_inside_rollback_retains_its_started_ring :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    e:=fixture_emitter(f,PARTICLE_EMITTER_DEFAULT)
    channel:=core.birth_channel("late")
    listener:Particle_Channel
    base.text_set(listener.name[:],"late")
    added :: proc(f:^Emitters_Fixture,e:core.Entity,listener:Particle_Channel,again:bool) {
        core.add(&f.listeners,e,listener)
        fixture_settle(f)
        time:=TICK
        time.tick,time.resimulating=5,again
        pushed:=[1]core.Birth{{channel=core.birth_channel("late"),by=e,count=3}}
        channels_step(&f.clocks,&f.channels,pushed[:],&f.listeners,time,&f.problems)
    }
    added(f,e,listener,false)
    channels_sync(&f.sync,&f.channels,&f.clocks,0,&f.problems)
    ring:=f.channels.channels[channel]
    if !testing.expect(t,ring!=nil && ring.started==1 && len(f.sync.births)==1) {return}
    core.remove(&f.listeners,e)
    fixture_settle(f)
    time:=TICK
    time.tick,time.resimulating=4,true
    channels_step(&f.clocks,&f.channels,nil,&f.listeners,time,&f.problems)
    testing.expect(t,len(f.clocks.channels)==0 && f.channels.channels[channel]==ring)
    added(f,e,listener,true)
    channels_sync(&f.sync,&f.channels,&f.clocks,0,&f.problems)
    testing.expect(t,len(f.sync.births)==0 && f.channels.channels[channel]==ring && ring.next==1)
    core.remove(&f.listeners,e)
    fixture_settle(f)
    channels_step(&f.clocks,&f.channels,nil,&f.listeners,TICK,&f.problems)
    testing.expect(t,channel not_in f.channels.channels)
}

// A tick run again pairs its births with those of the run it corrects by the
// entity that causes each, one to one and the nearest first; births of no
// entity pair with the nearest of none within BIRTH_SAME_DISTANCE. A paired
// birth the GPU did not start takes the corrected place; a load forgets what
// was kept. The ticks allocate nothing.
@(test)
channel_births_pair_by_what_causes_them :: proc(t:^testing.T) {
    // by: 0 none, 1 and 2 two entities.
    Pushed :: struct {by:int,x:f32}
    Case :: struct {name:string,first,corrected:[]Pushed,started,loaded:bool,expected:[]f32}
    cases:=[?]Case{
        {"two entities side by side both start",{{1,0}},{{2,0.2},{1,0}},true,false,{0.2}},
        {"another entity in the place of one starts",{{1,0}},{{2,0.2}},true,false,{0.2}},
        {"an entity corrected by 5 m is not drawn twice",{{1,0}},{{1,5}},true,false,nil},
        {"an entity corrected before it started takes the corrected place",{{1,0}},{{1,0.5}},false,false,{0.5}},
        {"an entity corrected by 5 m before it started",{{1,0}},{{1,5}},false,false,{5}},
        {"two births of one entity pair one to one",{{1,0},{1,3}},{{1,10},{1,11},{1,12}},true,false,{12}},
        {"two births of one entity pair the nearest",{{1,0},{1,0.8}},{{1,0.7},{1,-0.1}},false,false,{-0.1,0.7}},
        {"births of none pair the nearest",{{0,0},{0,0.9}},{{0,0.8},{0,0.05}},false,false,{0.05,0.8}},
        {"a birth of none farther than the distance starts",{{0,0}},{{0,1.5}},true,false,{1.5}},
        {"a birth of none is not one of an entity",{{1,0}},{{0,0}},true,false,{0}},
        {"a load forgets the births kept",{{1,0}},{{1,0}},true,true,{0}},
    }
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    for c in cases {
        f,initialized:=emitters_fixture(t)
        if !initialized {return}
        fixture_impacts(f)
        by:=[3]core.Entity{core.NONE,core.create(&f.entities),core.create(&f.entities)}
        Tick :: struct {f:^Emitters_Fixture,by:[3]core.Entity,tracker:^mem.Tracking_Allocator}
        tick :: proc(k:Tick,at:u64,pushed:[]Pushed,again:bool) {
            for p in pushed {core.birth(&k.f.births,core.Birth{channel=core.birth_channel("impacts"),by=k.by[p.by],position={p.x,0,0}})}
            time:=TICK
            time.tick,time.resimulating=at,again
            context.allocator=mem.tracking_allocator(k.tracker)
            fixture_tick(k.f,time)
        }
        // A birth to a channel nobody listens to makes the room of the log.
        core.birth(&f.births,core.Birth{channel=core.birth_channel("nobody")})
        fixture_tick(f,TICK)
        k:=Tick{f,by,&tracker}
        id:=core.World_Id{0,1}
        mem.tracking_allocator_reset(&tracker)
        saved:Particle_Clocks
        testing.expect(t,core.value_copy(&saved,&f.clocks,type_info_of(Particle_Clocks)))
        tick(k,1,c.first,false)
        if c.started {fixture_sync(f,id,TICK)}
        if c.loaded {
            tick(k,0,nil,false)
            tick(k,1,nil,false)
        }
        testing.expect(t,core.value_copy(&f.clocks,&saved,type_info_of(Particle_Clocks)))
        core.value_free(&saved,type_info_of(Particle_Clocks))
        tick(k,1,c.corrected,true)
        testing.expectf(t,tracker.total_allocation_count==0,"%s: the ticks allocated %d times",c.name,tracker.total_allocation_count)
        fixture_sync(f,id,TICK)
        expect_births(t,f,c.name,c.expected)
    }
}

// Births that find no room are reported, never dropped in silence: those past
// core.BIRTHS_CAPACITY in the log, and those a channel gives up before the
// GPU started them.
@(test)
births_without_room_are_reported :: proc(t:^testing.T) {
    Case :: struct {name:string,pushed:int,want:string}
    cases:=[?]Case{
        {"within the room of the log and of the channel",CHANNEL_BIRTHS,""},
        {"past the room of a channel",CHANNEL_BIRTHS+6,"6 births of a channel were lost"},
        {"past the room of the log",core.BIRTHS_CAPACITY+3,"3 births were lost"},
    }
    for c in cases {
        f,initialized:=emitters_fixture(t)
        if !initialized {return}
        fixture_impacts(f)
        for i in 0..<c.pushed {core.birth(&f.births,core.Birth{channel=core.birth_channel("impacts"),position={f32(i),0,0}})}
        fixture_tick(f,TICK)
        fixture_sync(f,core.World_Id{0,1},TICK)
        problem:=core.problem_find(&f.problems,core.NONE,"vfx.births")
        if c.want=="" {
            testing.expectf(t,problem==nil,"%s: a problem was reported",c.name)
        } else {
            testing.expectf(t,problem!=nil && strings.contains(base.text_get(problem.text[:]),c.want),"%s: no problem says %q",c.name,c.want)
        }
    }
}

// The textures of the world reach a view relative to its origin: the region
// of a grid far from the centre of the world, and the uv of its lowest corner,
// which the cells before it in the world turned.
@(test)
world_textures_reach_a_view_relative_to_its_origin :: proc(t:^testing.T) {
    shown:World_Textures_Frame
    shown.names[1],shown.textures[1]=world_texture_name("fluid"),5
    shown.first[1],shown.cells[1],shown.cell_size[1]={-80010,60003},{64,32},0.25
    frame:=world_frame_gpu(shown,{-20000,512,15000})
    testing.expect_value(t,frame.names,shown.names)
    testing.expect_value(t,frame.textures,shown.textures)
    testing.expect_value(t,frame.bounds[1],[4]f32{-2.5,0.75,13.5,8.75})
    // -80010 is 10 cells past a turn of 64 below zero: 54 of them; 60003 is 3 past a turn of 32.
    testing.expect_value(t,frame.starts[0].zw,[2]f32{54.0/64,3.0/32})
    testing.expect_value(t,frame.bounds[0],[4]f32{})
}

// The rows of an emitter place it relative to the origin, and keep how it turns.
@(test)
emitter_rows_are_relative_to_the_origin :: proc(t:^testing.T) {
    m:=mm.transform_matrix(mm.Transform{position={20000.5,-3,-9000.25},rotation=1,scale=2})
    rows:=rows_of(m,{19456,0,-9216})
    testing.expect_value(t,rows[0],[4]f32{2,0,0,544.5})
    testing.expect_value(t,rows[1],[4]f32{0,2,0,-3})
    testing.expect_value(t,rows[2],[4]f32{0,0,2,215.75})
}

// count particles born at once, age seconds before the end of the frame.
@(private)
test_burst :: proc(count: u32, birth: u32 = 0, age: f32 = 0) -> (spawns: [SPAWNS]Particle_Spawn) {
	spawns[0] = {count = count, per = count, birth = birth, age = age}
	return
}

// count particles one by one over dt seconds, the last one at the end of the frame.
@(private)
test_rate :: proc(count: u32, dt: f32, birth: u32 = 0) -> (spawns: [SPAWNS]Particle_Spawn) {
	spacing := dt / f32(max(count, 1))
	spawns[0] = {count = count, per = 1, birth = birth, age = spacing * f32(max(count, 1) - 1), spacing = spacing}
	return
}

@(test)
particle_ranges_join_again_when_they_return_to_the_pool :: proc(t: ^testing.T) {
	p: Pool
	p.capacity = 1000
	p.slots = make([]Pool_Slot, 8)
	p.order = make([]u16, 8)
	base.ranges_reset(&p.free, 1000, 8)
	if !testing.expect(t,base.hash_map_init(&p.by_id,8)) {return}
	defer {delete(p.slots); delete(p.order); base.ranges_free(&p.free); base.hash_map_destroy(&p.by_id)}
	a, b, c := pool_slot_take(&p, 30, 100), pool_slot_take(&p, 10, 200), pool_slot_take(&p, 20, 300)
	testing.expect_value(t, p.slots[a].offset, u32(0))
	testing.expect_value(t, p.slots[b].offset, u32(100))
	testing.expect_value(t, p.slots[c].offset, u32(300))
	testing.expect_value(t, pool_slot_find(&p, 10), b)
	testing.expect_value(t, pool_slot_find(&p, 99), -1)
	testing.expect_value(t, pool_slot_take(&p, 40, 500), -1)
	pool_slot_release(&p, b)
	testing.expect_value(t, len(p.free.free), 2)
	pool_slot_release(&p, a)
	testing.expect_value(t, len(p.free.free), 2)
	testing.expect_value(t, p.free.free[0], base.Range{0, 300})
	testing.expect_value(t, p.pool_end, u32(600))
	pool_slot_release(&p, c)
	testing.expect_value(t, len(p.free.free), 1)
	testing.expect_value(t, p.free.free[0], base.Range{0, 1000})
	testing.expect_value(t, p.slot_end, 0)
	whole := pool_slot_take(&p, 40, 1000)
	testing.expect_value(t, p.slots[whole].offset, u32(0))
	testing.expect_value(t, pool_slot_find(&p, 40), whole)
}

// Lists that come before a frame add their births: those of the first ones
// grow older, and past SPAWNS neighbours join without losing any.
@(test)
particle_births_of_lists_between_frames_join_without_losing_any :: proc(t: ^testing.T) {
	spawns: [SPAWNS]Particle_Spawn
	first := test_burst(5, 0, 0.01)
	second := test_rate(4, 0.02, 5)
	spawns_join(&spawns, first, second, 0.02)
	testing.expect_value(t, spawns[0].age, f32(0.03))
	testing.expect_value(t, spawns[1].count, u32(4))
	many: [SPAWNS]Particle_Spawn
	for &s, i in many {s = {count = 2, per = 2, birth = u32(i) * 2, age = 0.05 - f32(i) * 0.005}}
	spawns_join(&spawns, many, many, 0.1)
	total: u32
	for s in spawns {total += s.count}
	testing.expect_value(t, total, u32(32))
	for s in spawns {
		testing.expect(t, s.count > 0)
		testing.expectf(t, spawn_youngest(s) >= -1e-6 && s.age <= 0.15 + 1e-6, "a joined group spans what its births spanned: %v", s)
	}
}

// A renderer without a device whose catalog has the Vfx programs given, each
// with float parameters of those names: what the values of an instance are
// checked against. Its assets let go of it before they are destroyed.
@(private="file")
fake_programs :: proc(a:^host.Assets,programs:[]struct{name:string,parameters:[]string}) -> ^gpu.Renderer {
    r:=new(gpu.Renderer,context.temp_allocator)
    list:=make([]gpu.Program,len(programs),context.temp_allocator)
    for each,i in programs {
        parameters:=make([]gpu.Program_Parameter,len(each.parameters),context.temp_allocator)
        for name,k in each.parameters {parameters[k]={name=name,kind=.Float,components=1,offset=u16(16*k),min=-1000,max=1000}}
        list[i]={id=u32(i+1),name=each.name,domain=.Vfx,size=16*len(each.parameters),parameters=parameters}
    }
    r.programs={programs=list,loaded=true}
    a.renderer=r
    return r
}

// An effect of layers at folder, each with the program named, saved and read.
@(private="file")
fake_effect :: proc(t:^testing.T,folder:string,id:base.Asset_Id,layers:[]effect.Particle_Info) -> bool {
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    path:=strings.concatenate({folder,"/fake.particle"},context.temp_allocator)
    return testing.expect_value(t,effect.particle_save(path,&types,{id=id,info=layers[0],layers=layers[1:]}),asset.Error.None)
}

@(private="file")
layer_of :: proc(program:string,rate:f32) -> (info:effect.Particle_Info) {
    info=effect.PARTICLE_DEFAULTS
    info.rate=rate
    base.text_set(info.program[:],program)
    return
}

// A game that changes a value of an emitter every frame (a parameter it
// animates) writes it in place: once warm, no frame allocates, the row of
// the emitter goes to the GPU again and the pool keeps how it grouped its
// programs.
@(test)
an_animated_value_allocates_nothing_and_keeps_the_pool_grouped :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    folder:=base.test_folder(t,"vfx-animated")
    id:=base.Asset_Id{0x616e696d,1}
    layers:=[2]effect.Particle_Info{layer_of("Heat",10),layer_of("Heat",5)}
    if !fake_effect(t,folder,id,layers[:]) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder})) {return}
    defer host.assets_destroy(&assets)
    defer assets.renderer=nil
    fake_programs(&assets,{{"Heat",{"heat"}}})
    f.app.assets=&assets
    e:=fixture_emitter(f,Particle_Emitter{particle=id,active=true,loop=true})
    if !testing.expect(t,pool_make(&f.sync.pool,8192)) {return}
    frame :: proc(f:^Emitters_Fixture,e:core.Entity,value:f32) {
        _=request_value(&f.requests,e,"parameters.heat",value)
        _=request_value(&f.requests,e,"colors.0",[4]f32{value/10,0,0,1})
        _=request_value(&f.requests,e,"vortex_strength",-value)
        _=request_value(&f.requests,e,"flipbook_mode",effect.Particle_Flipbook_Mode.Clamp)
        fixture_tick(f,TICK)
        fixture_sync(f,{0,1},TICK)
        for layer in 0..<2 {
            if shown:=shown_find(&f.sync,e,layer);shown!=nil {pool_put(&f.sync.pool,&shown.desc)}
        }
    }
    for i in 0..<3 {frame(f,e,f32(i))}
    f.sync.pool.regroup=false
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    regrouped:=false
    {
        context.allocator=mem.tracking_allocator(&tracker)
        for i in 0..<8 {
            for &s in f.sync.pool.slots[:f.sync.pool.slot_end] {s.look_dirty,s.program_dirty=false,false}
            frame(f,e,4+f32(i))
            regrouped||=f.sync.pool.regroup
            for layer in 0..<2 {
                at:=pool_slot_find(&f.sync.pool,layer_id(e,layer))
                if !testing.expect(t,at>=0) {return}
                s:=&f.sync.pool.slots[at]
                testing.expectf(t,s.look_dirty && s.program_dirty,"layer %d writes its row and parameters again",layer)
                testing.expect_value(t,s.desc.program.parameters[0][0],4+f32(i))
            }
        }
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))
    testing.expect(t,!regrouped,"a value that changes alone does not group the pool again")
    shown:=shown_find(&f.sync,e,0)
    testing.expect(t,shown.desc.spec.owned && abs(shown.desc.info.colors[0].x-1.1)<1e-5)
    testing.expect_value(t,shown.desc.info.vortex_strength,f32(-11))
    testing.expect_value(t,shown.desc.info.flipbook_mode,effect.Particle_Flipbook_Mode.Clamp)
}

// Time that passes over an emitter that does not emit is not of its cycle: however long it waits,
// what starts it gives the bursts at 0 once. A cycle under way goes on where it stopped.
@(test)
an_emitter_that_waited_starts_its_cycle_with_the_bursts_at_zero :: proc(t:^testing.T) {
    How :: enum {Start,Run_Tree,Field}
    Case :: struct {
        name:string,
        loop:bool,
        idle:int, // ticks before it starts, of a cycle of 60
        how:How,
        asked:u32, // of a burst asked while it waits
        stopped:int, // ticks between a stop and a second start; 0: none
        seq:u16, // triggers its replicas take
    }
    for c in ([]Case{
        {"started at once",false,0,.Start,0,0,0},
        {"started within the first cycle",false,20,.Start,0,0,1},
        {"started past the first cycle",false,200,.Start,0,0,1},
        {"a loop",true,20,.Start,0,0,1},
        {"a loop, cycles later",true,200,.Start,0,0,1},
        {"by its tree",false,20,.Run_Tree,0,0,1},
        {"by its field",false,20,.Field,0,0,1},
        {"by its field, past the first cycle",false,200,.Field,0,0,1},
        {"after a burst asked while it waited",false,20,.Start,3,0,2},
        {"stopped and started within its cycle",false,20,.Start,0,5,1},
    }) {
        f,made:=emitters_fixture(t)
        if !made {return}
        e:=fixture_emitter(f,Particle_Emitter{loop=c.loop})
        clock_of(&f.clocks,e)
        f.clocks.playing=true
        clock:=clock_find(&f.clocks,e)
        clock.resolved=emission_key({},0)
        clock.emission={duration=1,longest=2,tail=2}
        clock.emission.bursts[0]={count=7}
        time:=TICK
        time.tick=1
        ticks :: proc(f:^Emitters_Fixture,time:^core.Time,count:int) {
            for _ in 0..<count {fixture_tick(f,time^);time.tick+=1}
        }
        if c.asked>0 {burst(&f.requests,e,c.asked)}
        ticks(f,&time,c.idle)
        testing.expectf(t,clock.emitted==u64(c.asked),"%s: %d births while it waits",c.name,clock.emitted)
        switch c.how {
        case .Start: start(&f.requests,e)
        case .Run_Tree: run_tree(&f.requests,e)
        case .Field: core.edit(&f.emitters,e).active=true
        }
        ticks(f,&time,3)
        // Another start of a cycle under way changes nothing.
        start(&f.requests,e)
        ticks(f,&time,3)
        if c.stopped>0 {
            stop(&f.requests,e)
            ticks(f,&time,c.stopped)
            start(&f.requests,e)
            ticks(f,&time,3)
        }
        row:=core.at(&f.emitters,0)
        testing.expectf(t,clock.emitted==u64(7+c.asked),"%s: %d births",c.name,clock.emitted)
        testing.expectf(t,row.active && row.burst_seq==c.seq,"%s: trigger %d",c.name,row.burst_seq)
    }
}

// A program that gives the births of its emitter is told to give none until
// the clock of the emitter emits: neither in a frame drawn before its first
// tick, nor while it is not active. Shaders that arrive after the clock was
// resolved resolve it again, with whether their program gives the births.
@(test)
program_births_follow_the_clock_of_their_emitter :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    folder:=base.test_folder(t,"vfx-program-births")
    id:=base.Asset_Id{0x62697274,1}
    layers:=[1]effect.Particle_Info{layer_of("Sprinkle",0)}
    layers[0].max_particles=64
    if !fake_effect(t,folder,id,layers[:]) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder})) {return}
    defer host.assets_destroy(&assets)
    defer assets.renderer=nil
    r:=fake_programs(&assets,{{"Sprinkle",{"rate"}}})
    f.app.assets=&assets
    e:=fixture_emitter(f,Particle_Emitter{particle=id,loop=true})
    limit :: proc(f:^Emitters_Fixture,e:core.Entity) -> f32 {
        fixture_sync(f,{0,1},TICK)
        return shown_find(&f.sync,e,0).desc.birth_limit
    }
    // The clock was resolved before the shaders said the program gives the births.
    fixture_tick(f,TICK)
    testing.expect(t,!clock_find(&f.clocks,e).emission.program_births)
    r.programs.programs[0].births=true
    f.app.shaders.reloads+=1
    testing.expect_value(t,limit(f,e),f32(0))
    fixture_tick(f,TICK)
    testing.expect(t,clock_find(&f.clocks,e).emission.program_births,"the shaders that came resolve the clock again")
    testing.expect_value(t,limit(f,e),f32(0))
    start(&f.requests,e)
    fixture_tick(f,TICK)
    clock:=clock_find(&f.clocks,e)
    testing.expect(t,clock.program_until==clock.time && limit(f,e)==f32(clock.time),"an emitter that emits gives births up to the time of its clock")
    // Another emitter, drawn before its first tick: it has no clock yet.
    late:=fixture_emitter(f,Particle_Emitter{particle=id,active=true,loop=true},{4,0,0})
    testing.expect(t,clock_find(&f.clocks,late)==nil)
    testing.expect_value(t,limit(f,late),f32(0))
}

// An effect whose program gives its births says how many particles live at
// once: without max_particles its program does not run, and says why.
@(test)
a_program_that_gives_births_needs_max_particles :: proc(t:^testing.T) {
    assets:=new(host.Assets,context.temp_allocator)
    r:=fake_programs(assets,{{"Sprinkle",{"rate"}},{"Heat",{"heat"}}})
    r.programs.programs[0].births=true
    Case :: struct {program:string,max_particles:u32,runs:bool}
    for c in ([]Case{{"Sprinkle",0,false},{"Sprinkle",64,true},{"Heat",0,true}}) {
        info:=layer_of(c.program,0)
        info.max_particles=c.max_particles
        program:Program
        problem:=particle_program_check(assets,&info,nil,nil,&program)
        testing.expectf(t,(problem=="")==c.runs && (program.id!=0)==c.runs,"%s with max_particles %d: %q",c.program,c.max_particles,problem)
        if !c.runs {testing.expectf(t,strings.contains(problem,"max_particles"),"it names the field to give: %q",problem)}
    }
}

// layers.N. names a layer: its fields change that layer alone. A parameter
// without it reaches every layer whose program declares it and leaves the
// others; one no program declares is a problem of the primary layer. A burst
// and the status name a layer or take all of them.
@(test)
layer_paths_change_their_layer_and_parameters_every_layer_that_declares_them :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    folder:=base.test_folder(t,"vfx-layer-paths")
    id:=base.Asset_Id{0x6c617972,1}
    layers:=[3]effect.Particle_Info{layer_of("Heat",10),layer_of("Heat",5),layer_of("Cold",2)}
    if !fake_effect(t,folder,id,layers[:]) {return}
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder})) {return}
    defer host.assets_destroy(&assets)
    defer assets.renderer=nil
    fake_programs(&assets,{{"Heat",{"heat"}},{"Cold",{"chill","heat_unused"}}})
    f.app.assets=&assets
    e:=fixture_emitter(f,Particle_Emitter{particle=id,loop=true})
    testing.expect_value(t,request_value(&f.requests,e,"layers.1.rate",f32(40)),Error.None)
    testing.expect_value(t,request_value(&f.requests,e,"parameters.heat",f32(7)),Error.None)
    testing.expect_value(t,request_value(&f.requests,e,"layers.2.parameters.chill",f32(3)),Error.None)
    for name in ([]string{"layers.32.rate","layers.x.rate","layers.01.rate","layers.100.rate","layers..rate"}) {
        testing.expectf(t,request_value(&f.requests,e,name,f32(1))==Error.Unknown_Field,"%s names no layer an effect can have",name)
    }
    fixture_tick(f,TICK)
    fixture_tick(f,TICK)
    fixture_sync(f,{0,1},TICK)
    Case :: struct {layer:int,rate:f32,parameter:f32}
    for c in ([]Case{{0,10,7},{1,40,7},{2,2,3}}) {
        clock:=clock_find(&f.clocks,e,c.layer)
        shown:=shown_find(&f.sync,e,c.layer)
        if !testing.expectf(t,clock!=nil && shown!=nil,"layer %d has a clock and was told",c.layer) {continue}
        testing.expectf(t,clock.emission.rate==c.rate && shown.desc.info.rate==c.rate,"layer %d emits %v, not %v",c.layer,c.rate,clock.emission.rate)
        testing.expectf(t,shown.desc.program.parameters[0][0]==c.parameter,"layer %d takes %v, not %v",c.layer,c.parameter,shown.desc.program.parameters[0][0])
        testing.expectf(t,base.text_get(shown.problem[:])=="","layer %d runs its program: %s",c.layer,base.text_get(shown.problem[:]))
    }
    // A layer that does not exist is refused when its request is taken.
    testing.expect_value(t,request_value(&f.requests,e,"layers.31.rate",f32(1)),Error.None)
    f.problems={}
    fixture_tick(f,TICK)
    testing.expect_value(t,f.problems.count,1)
    // A parameter no layer declares.
    testing.expect_value(t,request_value(&f.requests,e,"parameters.nothing",f32(1)),Error.None)
    fixture_tick(f,TICK)
    fixture_sync(f,{0,1},TICK)
    testing.expect(t,base.text_get(shown_find(&f.sync,e,0).problem[:])!="")
    testing.expect(t,base.text_get(shown_find(&f.sync,e,1).problem[:])=="")
    // A burst of a layer, then of all; the status of each layer and of the whole.
    burst(&f.requests,e,4,layer=1)
    fixture_tick(f,TICK)
    emitted:[3]u64
    for &n,layer in emitted {n=clock_find(&f.clocks,e,layer).emitted}
    testing.expect_value(t,emitted,[3]u64{0,4,0})
    burst(&f.requests,e,2)
    fixture_tick(f,TICK)
    whole,found:=status(&f.clocks,PARTICLE_EMITTER_DEFAULT,e)
    testing.expect(t,found && whole.layers==3 && whole.emitted==10)
    one,_:=status(&f.clocks,PARTICLE_EMITTER_DEFAULT,e,1)
    testing.expect_value(t,one.emitted,u64(6))
    _,beyond:=status(&f.clocks,PARTICLE_EMITTER_DEFAULT,e,3)
    testing.expect(t,!beyond)
}

// The box of an emitter holds every place its particles reach, from their
// speed, the gravity and the wind of the world, the motion of their entity
// and their bounces: an emitter is culled by the frustum unless its program
// moves its particles or a surface starts them.
@(test)
emitter_bounds_hold_what_forces_and_motion_reach :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        gravity,drag,inherit:f32,
        collision:effect.Particle_Collision,
        shape:effect.Particle_Shape,
        program:u32,
        offset:[3]f32,
        reach:[3]f32, // a place a particle reaches
        unbounded:bool,
    }
    LIFE,SPEED :: f32(2),f32(5)
    cases:=[]Case{
        {name="gravity",gravity=1,reach={0,SPEED*LIFE-0.5*9.81*LIFE*LIFE,0}},
        {name="gravity of the world",gravity=2,reach={0,-0.5*2*50*LIFE*LIFE,0}},
        {name="drag into the wind",drag=3,reach={50*LIFE,SPEED*LIFE,0}},
        {name="inherit",inherit=0.5,reach={0.5*60*LIFE,SPEED*LIFE,0}},
        {name="collision",collision=.World,gravity=1,reach={SPEED*LIFE,0,0}},
        {name="offset",shape=.Cylinder,offset={0,-300,400},reach={0,-300,400}},
        {name="program",program=1,unbounded=true},
        {name="surface",shape=.Surface,unbounded=true},
    }
    for c in cases {
        pool:Pool
        if !testing.expect(t,pool_make(&pool,4096)) {return}
        defer pool_free(&pool)
        pool.dt,pool.gravity_reach,pool.wind_reach=1.0/60,50,50
        info:Emitter_Info
        info.info=effect.PARTICLE_DEFAULTS
        m:=&info.info
        m.lifetime,m.speed,m.gravity,m.drag,m.inherit_velocity,m.collision,m.shape=LIFE,SPEED,c.gravity,c.drag,c.inherit,c.collision,c.shape
        m.shape_offset=c.offset
        info.program.id=c.program
        // It moved a metre along x in the frame.
        desc:=Emitter_Desc{id=1,capacity=64,spec=&info,transform=1,previous=1}
        desc.previous[0,3]=-1
        if !testing.expect(t,pool_put(&pool,&desc)) {return}
        s:=&pool.slots[pool_slot_find(&pool,1)]
        testing.expectf(t,s.unbounded==c.unbounded,"%s: unbounded %v",c.name,s.unbounded)
        if c.unbounded {continue}
        for axis in 0..<3 {
            testing.expectf(t,abs(s.bounds_min[axis])<1e30 && abs(s.bounds_max[axis])<1e30,"%s: a finite box",c.name)
            testing.expectf(t,s.bounds_min[axis]<=c.reach[axis] && c.reach[axis]<=s.bounds_max[axis] && s.bounds_min[axis]<=-c.reach[axis] && -c.reach[axis]<=s.bounds_max[axis],
                "%s: %v inside %v %v",c.name,c.reach,s.bounds_min,s.bounds_max)
        }
    }
}

// An effect that runs at most max_instances emitters keeps the nearest to
// the simulation sources; one with a cull_distance waits past it. Those
// that wait keep their clock and are not drawn; no step allocates once warm.
@(test)
emitters_past_their_cull_distance_or_max_instances_wait :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"vfx-cull")
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    crowd,far:=base.Asset_Id{0x63756c6c,1},base.Asset_Id{0x63756c6c,2}
    crowded:=effect.PARTICLE_DEFAULTS
    crowded.max_instances=2
    distant:=effect.PARTICLE_DEFAULTS
    distant.cull_distance=10
    testing.expect_value(t,effect.particle_save(strings.concatenate({folder,"/crowd.particle"},context.temp_allocator),&types,{id=crowd,info=crowded}),asset.Error.None)
    testing.expect_value(t,effect.particle_save(strings.concatenate({folder,"/far.particle"},context.temp_allocator),&types,{id=far,info=distant}),asset.Error.None)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder})) {return}
    defer host.assets_destroy(&assets)
    f.app.assets=&assets
    xs:=[4]f32{4,1,3,2}
    crowds:[4]core.Entity
    for &e,i in crowds {e=fixture_emitter(f,Particle_Emitter{particle=crowd,active=true,loop=true},{xs[i],0,0})}
    near:=fixture_emitter(f,Particle_Emitter{particle=far,active=true,loop=true},{5,0,0})
    away:=fixture_emitter(f,Particle_Emitter{particle=far,active=true,loop=true},{25,0,0})
    f.sources.count=1
    step :: proc(f:^Emitters_Fixture,source:f32) {
        f.sources.items[0].position={source,0,0}
        fixture_tick(f,TICK)
        fixture_sync(f,{0,1},TICK)
    }
    Case :: struct {source:f32,waiting:[6]bool}
    cases:=[]Case{
        {0,{true,false,true,false,false,true}},   // the two nearest of x 1 and 2; 25 is past 10
        {5,{false,true,false,true,false,true}},   // 4 and 3 now
        {20,{false,true,false,true,true,false}},  // 4 and 3 again; x 25 within 10, x 5 past it
    }
    all:=[6]core.Entity{crowds[0],crowds[1],crowds[2],crowds[3],near,away}
    expected:[6]Emitter_Clock
    for c,j in cases {
        step(f,c.source)
        for e,i in all {
            clock:=clock_find(&f.clocks,e)
            shown:=shown_find(&f.sync,e,0)
            if !testing.expect(t,clock!=nil && shown!=nil) {return}
            if j==0 {
                expected[i]=Emitter_Clock{last=-max(f64),emission=clock.emission,
                    resolved=clock.resolved,active=true,followed=true}
            }
            expected[i].culled=c.waiting[i]
            if !c.waiting[i] {
                world,_:=core.get(&f.worlds,e)
                emitter_tick(&expected[i],PARTICLE_EMITTER_DEFAULT,{},world,TICK.dt,
                    TICK,nil,nil,true)
            }
            testing.expectf(t,clock^==expected[i],"step %d, clock %d differs from serial",j,i)
            testing.expectf(t,clock.culled==c.waiting[i] && shown.culled==c.waiting[i] && shown.paused==c.waiting[i],"source at %v: emitter %d waits %v",c.source,i,clock.culled)
            s,_:=status(&f.clocks,PARTICLE_EMITTER_DEFAULT,e)
            testing.expect(t,(s.state==.Culled)==c.waiting[i])
        }
    }
    // A clock that waits stands still.
    before:=clock_find(&f.clocks,away).time
    step(f,cases[0].source)
    testing.expect_value(t,clock_find(&f.clocks,away).time,before)
    allocations:=tracker.total_allocation_count
    {
        context.temp_allocator=context.allocator
        for i in 0..<12 {
            step(f,cases[i%len(cases)].source)
            for _ in 0..<3 {fixture_sync(f,{0,1},TICK)}
        }
    }
    testing.expect_value(t,tracker.total_allocation_count,allocations)
    // A pause survives the distance gate, even when two steps precede the next draw.
    pause(&f.requests,away)
    fixture_tick(f,TICK)
    f.sources.items[0].position={}
    fixture_tick(f,TICK)
    fixture_sync(f,{0,1},TICK)
    shown:=shown_find(&f.sync,away,0)
    testing.expect(t,shown.culled && shown.paused)
    step(f,20)
    testing.expect(t,!shown.culled && shown.paused)
    resume(&f.requests,away)
    step(f,20)
    testing.expect(t,!shown.culled && !shown.paused)
}

@(test)
clock_changes_across_ticks_keep_dense_order_through_removal_and_replay :: proc(t:^testing.T) {
    f,ok:=emitters_fixture(t)
    if !ok {return}
    all:[66]core.Entity
    for &e in all {e=fixture_emitter(f,Particle_Emitter{})}
    show :: proc(f:^Emitters_Fixture) {fixture_sync(f,{0,1},TICK)}
    fixture_tick(f,TICK)
    show(f)
    pause(&f.requests,all[65])
    fixture_tick(f,TICK)
    pause(&f.requests,all[1])
    fixture_tick(f,TICK)
    show(f)
    testing.expect(t,slice.equal(f.sync.told[:],[]core.Entity{all[1],all[65]}))
    show(f)
    testing.expect(t,len(f.sync.told)==0 && len(f.sync.clock_dirty)==0)
    resume(&f.requests,all[65])
    fixture_tick(f,TICK)
    core.remove(&f.emitters,all[0])
    fixture_settle(f)
    fixture_tick(f,TICK)
    show(f)
    testing.expect(t,!shown_find(&f.sync,all[65],0).paused)
    pause(&f.requests,all[65])
    replay:=TICK
    replay.resimulating=true
    fixture_tick(f,replay)
    testing.expect(t,len(f.sync.clock_dirty)==0)
    show(f)
    testing.expect(t,shown_find(&f.sync,all[65],0).paused)
    // A named file and a mesh still need the catalog. Simple presets do not.
    core.edit(&f.emitters,all[1]).particle={1,1}
    core.edit(&f.emitters,all[2]).preset=.Debris
    fixture_settle(f)
    show(f)
    testing.expect(t,len(f.sync.again)==2 && slice.contains(f.sync.again[:],all[1]) &&
        slice.contains(f.sync.again[:],all[2]))
}

// A ribbon is a stretch of emission: births of a clock that starts to emit
// again, or whose entity jumps (core.Jump), join another one, which the GPU
// is told by group of births; groups of one ribbon join before two of two.
@(test)
ribbons_begin_again_where_emission_starts_again_or_the_emitter_jumps :: proc(t:^testing.T) {
    e:=Emission{duration=1,rate=60,longest=1,tail=1}
    clock:Emitter_Clock
    emitter:=Particle_Emitter{active=true,loop=true}
    PLAYING :: core.Time{playing=true}
    tick :: proc(clock:^Emitter_Clock,emitter:Particle_Emitter,position,before:[3]f32) {
        world:=core.World_Transform{transform={position=position,rotation=1,scale={1,1,1}},previous={position=before,rotation=1,scale={1,1,1}}}
        emitter_tick(clock,emitter,{},world,1.0/60,PLAYING,nil,nil,false)
    }
    clock.emission=e
    for i in 0..<4 {tick(&clock,emitter,{f32(i),0,0},{f32(i-1) if i>0 else 0,0,0})}
    first:=clock.segment
    testing.expect(t,first>0,"emission that starts begins a segment")
    started:u64
    slash:=births_since(&clock,&started)
    testing.expect(t,slash[0].count>0 && slash[0].ribbon==first)
    // It stops, then emits again: another ribbon.
    emitter.active=false
    for i in 4..<6 {tick(&clock,emitter,{f32(i),0,0},{f32(i-1),0,0})}
    testing.expect_value(t,clock.segment,first)
    emitter.active=true
    tick(&clock,emitter,{6,0,0},{5,0,0})
    second:=births_since(&clock,&started)
    testing.expect(t,clock.segment==first+1 && second[0].count>0 && second[0].ribbon==first+1,"emission that starts again joins another ribbon")
    // Its entity jumps: where it was before this tick is not where the clock saw it.
    tick(&clock,emitter,{50,0,0},{40,0,0})
    testing.expect_value(t,clock.segment,first+2)
    tick(&clock,emitter,{51,0,0},{50,0,0})
    testing.expect_value(t,clock.segment,first+2)
    // A full clock joins its two oldest groups of one segment.
    full:Emitter_Clock
    full.segment=1
    births_add(&full,0,1,1,0)
    full.segment=2
    for k in 1..<PARTICLE_BIRTHS {births_add(&full,f64(k),1,1,0)}
    births_add(&full,9,1,1,0)
    testing.expect(t,full.births[0].segment==1 && full.births[0].count==1,"the group of the first ribbon stays apart")
    testing.expect(t,full.births[1].segment==2 && full.births[1].count==2)
    // And so do the groups given to the GPU.
    before,after:[SPAWNS]Particle_Spawn
    for k in 0..<SPAWNS {before[k]={count=1,per=1,birth=u32(k),age=f32(SPAWNS-k),ribbon=1 if k==0 else 2}}
    after[0]={count=1,per=1,birth=SPAWNS,age=0,ribbon=2}
    joined:[SPAWNS]Particle_Spawn
    spawns_join(&joined,before,after,0)
    testing.expect(t,joined[0].ribbon==1 && joined[0].count==1,"a group of another ribbon does not join")
}

// Mesh particles blend as the alpha mode of their material says: Opaque and
// Mask go into the opaque pass, Blend and Additive over the lit scene; a Decal
// changes no surface of theirs and draws neither.
@(test)
mesh_particles_blend_as_the_alpha_mode_of_their_material :: proc(t:^testing.T) {
    folder:=base.test_folder(t,"vfx-mesh-blend")
    types:asset.Types
    asset.types_init(&types)
    defer asset.types_destroy(&types)
    modes:=[asset.Alpha_Mode]bool{.Opaque=false,.Mask=false,.Blend=true,.Additive=true,.Decal=false}
    for mode in asset.Alpha_Mode {
        info:=asset.MATERIAL_DEFAULTS
        info.alpha_mode=mode
        path:=strings.concatenate({folder,"/",reflect.enum_string(mode),".mat"},context.temp_allocator)
        testing.expect_value(t,asset.material_save(path,&types,{id={9,u64(mode)+1},info=info}),asset.Error.None)
    }
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=folder})) {return}
    defer host.assets_destroy(&assets)
    for blended,mode in modes {
        spec:Emitter_Info
        spec.info=effect.PARTICLE_DEFAULTS
        spec.info.render,spec.info.material=.Mesh,{9,u64(mode)+1}
        d,_:=emitter_desc(&spec,&assets,nil,1,0)
        testing.expectf(t,d.blended==blended,"a mesh of a material %v blends: %v",mode,d.blended)
    }
}

// A transform resource resolves the bound entity's World_Transform with previous
// frame history (previous == world on frame 1, previous == last frame's world on
// frame 2+), returns kind None when unbound or missing, and allocates nothing on
// steady frames.
@(test)
transform_resources_track_previous_frame_and_handle_unbound :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    em:=Particle_Emitter{active=true}
    target:=core.create(&f.entities)
    t0:=mm.Transform{position={1,2,3},rotation=1,scale={1,1,1}}
    core.add(&f.worlds,target,core.World_Transform{transform=t0,previous=t0})
    testing.expect(t,binding_set(&em,"blade",entity=target))
    emitter:=fixture_emitter(f,em)

    shown:Emitter_Shown
    shown.needs.resources[0]={name=base.name_hash("blade"),kind=.Transform}
    shown.needs.resources[1]={name=base.name_hash("missing"),kind=.Transform}
    no_surface:Particle_Bindings

    // Frame 1: previous equals current; unbound stays None.
    rows1:=emitter_resources(&f.sync,&shown,&em,&no_surface,emitter,nil,nil,core.read(&f.meshes),core.read(&f.worlds),{0,1},{dt=1.0/60,alpha=0.5},nil,nil,&f.problems)
    testing.expect_value(t,rows1[1].kind,Resource_Kind.Transform)
    testing.expect_value(t,rows1[1].transform,mm.transform_matrix(t0))
    testing.expect_value(t,rows1[1].previous,mm.transform_matrix(t0))
    testing.expect_value(t,rows1[2].kind,Resource_Kind.None)

    // Frame 2: interpolates with alpha and keeps frame 1 as previous.
    t1:=mm.Transform{position={5,2,3},rotation=1,scale={1,1,1}}
    core.edit(&f.worlds,target)^=core.World_Transform{transform=t1,previous=t0}
    rows2:=emitter_resources(&f.sync,&shown,&em,&no_surface,emitter,nil,nil,core.read(&f.meshes),core.read(&f.worlds),{0,1},{dt=1.0/60,alpha=0.5},nil,nil,&f.problems)
    mid:=mm.Transform{position={3,2,3},rotation=1,scale={1,1,1}}
    testing.expect_value(t,rows2[1].kind,Resource_Kind.Transform)
    testing.expect_value(t,rows2[1].transform,mm.transform_matrix(mid))
    testing.expect_value(t,rows2[1].previous,mm.transform_matrix(t0))

    // Steady frame 3: zero allocations, previous equals frame 2's drawn transform.
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    {
        context.allocator=mem.tracking_allocator(&tracker)
        rows3:=emitter_resources(&f.sync,&shown,&em,&no_surface,emitter,nil,nil,core.read(&f.meshes),core.read(&f.worlds),{0,1},{dt=1.0/60,alpha=1},nil,nil,&f.problems)
        testing.expect_value(t,rows3[1].kind,Resource_Kind.Transform)
        testing.expect_value(t,rows3[1].transform,mm.transform_matrix(t1))
        testing.expect_value(t,rows3[1].previous,rows2[1].transform)
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))

    // Target loses its transform: resource goes None and clears placed history.
    core.remove(&f.worlds,target)
    fixture_settle(f)
    rows4:=emitter_resources(&f.sync,&shown,&em,&no_surface,emitter,nil,nil,core.read(&f.meshes),core.read(&f.worlds),{0,1},{dt=1.0/60,alpha=1},nil,nil,&f.problems)
    testing.expect_value(t,rows4[1].kind,Resource_Kind.None)
    testing.expect(t,!shown.resource_placed[1])
}

// One Particle_Emitter binds multiple named resources inline without spawning
// child entities, updates/clears slots cleanly, and reports duplicate names.
@(test)
inline_multi_slot_bindings_resolve_multiple_targets_and_report_duplicates :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    a:=core.create(&f.entities)
    b:=core.create(&f.entities)
    ta:=mm.Transform{position={1,0,0},rotation=1,scale={1,1,1}}
    tb:=mm.Transform{position={0,4,0},rotation=1,scale={1,1,1}}
    core.add(&f.worlds,a,core.World_Transform{ta,ta})
    core.add(&f.worlds,b,core.World_Transform{tb,tb})
    em:=Particle_Emitter{active=true}
    testing.expect(t,binding_set(&em,"tip",entity=a))
    testing.expect(t,binding_set(&em,"base",entity=b))
    emitter:=fixture_emitter(f,em)

    shown:Emitter_Shown
    shown.needs.resources[0]={name=base.name_hash("tip"),kind=.Transform}
    shown.needs.resources[1]={name=base.name_hash("base"),kind=.Transform}
    no_surface:Particle_Bindings
    rows:=emitter_resources(&f.sync,&shown,&em,&no_surface,emitter,nil,nil,core.read(&f.meshes),core.read(&f.worlds),{0,1},{dt=1.0/60,alpha=1},nil,nil,&f.problems)
    testing.expect_value(t,rows[1].kind,Resource_Kind.Transform)
    testing.expect_value(t,rows[1].transform,mm.transform_matrix(ta))
    testing.expect_value(t,rows[2].kind,Resource_Kind.Transform)
    testing.expect_value(t,rows[2].transform,mm.transform_matrix(tb))
    testing.expect(t,core.problem_find(&f.problems,emitter,"vfx.binding")==nil)

    // Clearing one slot leaves the other intact.
    binding_clear(&em,"tip")
    rows2:=emitter_resources(&f.sync,&shown,&em,&no_surface,emitter,nil,nil,core.read(&f.meshes),core.read(&f.worlds),{0,1},{dt=1.0/60,alpha=1},nil,nil,&f.problems)
    testing.expect_value(t,rows2[1].kind,Resource_Kind.None)
    testing.expect_value(t,rows2[2].kind,Resource_Kind.Transform)

    // Duplicate resource name across two inline slots reports vfx.binding.
    base.text_set(em.bindings[3].resource[:],"base")
    em.bindings[3].entity=a
    _,_=binding_find(&em,base.name_hash("base"),emitter,&f.problems)
    testing.expect(t,core.problem_find(&f.problems,emitter,"vfx.binding")!=nil)
}

// vfx.run_tree triggers all Particle_Emitter entities under a root entity in
// one call (including nested children, inactive/paused/done emitters, without
// requiring the root itself to have a Particle_Emitter), and restart_live
// restarts active generations cleanly.
@(test)
run_tree_triggers_all_emitters_in_subtree :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}

    root:=core.create(&f.entities)
    child_a:=fixture_emitter(f,Particle_Emitter{active=false,loop=false})
    child_b:=fixture_emitter(f,Particle_Emitter{active=false,loop=true})
    grandchild:=fixture_emitter(f,Particle_Emitter{active=false,loop=false})
    unrelated:=fixture_emitter(f,Particle_Emitter{active=false,loop=false})
    core.add(&f.parents,child_a,core.Parent{entity=root})
    core.add(&f.parents,child_b,core.Parent{entity=root})
    core.add(&f.parents,grandchild,core.Parent{entity=child_a})
    fixture_settle(f)
    core.hierarchy_settle(&f.hierarchy,&f.parents,&f.entities)

    // Idle for 1 second before triggering: clocks advance past t=0 while inactive.
    for _ in 0..<60 {fixture_tick(f,TICK)}
    pause(&f.requests,child_b)
    fixture_tick(f,TICK)

    // One run_tree(root) starts child_a, child_b (unpausing it) and grandchild from t=0.
    run_tree(&f.requests,root)
    for _ in 0..<10 {fixture_tick(f,TICK)}
    for e in ([3]core.Entity{child_a,child_b,grandchild}) {
        em,_:=core.get(&f.emitters,e)
        s,ok:=status(&f.clocks,em,e)
        testing.expectf(t,ok && em.active && s.state==.Playing && s.emitted>0,"subtree emitter %v running: %v (emitted %d)",e,s.state,s.emitted)
    }
    un_em,_:=core.get(&f.emitters,unrelated)
    testing.expect(t,!un_em.active,"unrelated emitter stays inactive")
    testing.expect(t,core.problem_find(&f.problems,root,"vfx.request")==nil)

    // With restart_live=true, already-active subtree emitters bump generation cleanly.
    gen_before,_:=status(&f.clocks,Particle_Emitter{active=true},child_a)
    run_tree(&f.requests,root,restart_live=true)
    fixture_tick(f,TICK)
    gen_after,_:=status(&f.clocks,Particle_Emitter{active=true},child_a)
    testing.expect_value(t,gen_after.generation,gen_before.generation+1)

    // A subtree with no emitters reports vfx.request.
    empty:=core.create(&f.entities)
    fixture_settle(f)
    run_tree(&f.requests,empty)
    fixture_tick(f,TICK)
    testing.expect(t,core.problem_find(&f.problems,empty,"vfx.request")!=nil)
}

@(test)
each_layer_uses_history_only_when_an_input_requires_it :: proc(t:^testing.T) {
    Reason :: effect.Particle_Stateful_Reason
    Case :: struct {
        info:effect.Particle_Info,
        reason:Reason,
        gravity,wind,listener,moved,blended,overflow:bool,
    }
    for &c in ([]Case{
        {info=effect.PARTICLE_DEFAULTS},
        {info={lit=true},reason=.Lit_Shadows},
        {info={lit=true,render=.Mesh}},
        {info={lit=true,render=.Mesh},blended=true,reason=.Lit_Shadows},
        {info={render=.Mesh,meshes={0={1,2},1={1,2}}},reason=.Multi_Mesh},
        {info={vortex_strength=1},reason=.Vortex},
        {info={vortex_pull=1},reason=.Vortex},
        {info={orbit_speed=1,gravity=1}},
        {info={orbit_speed=1,acceleration={1,0,0}},reason=.Orbit_Acceleration},
        {info={gravity=1,drag=1}},
        {info={gravity=1},wind=true},
        {info={drag=1},gravity=true},
        {info={local_space=true},moved=true},
        {info={collision=.World},reason=.Collision},
        {info={medium=.Air},reason=.Medium},
        {info={medium=.Fluid},reason=.Medium},
        {info={attractor_strength=-1},reason=.Attractor},
        {info={gravity=-1},gravity=true,reason=.World_Forces},
        {info={drag=1},wind=true,reason=.World_Forces},
        {info={render=.Ribbon},reason=.Ribbon},
        {info={trigger=.Death,sub_particle={1,2}},reason=.Sub_Emitter},
        {info={trigger=.Death}},
        {info={program={0='p'}},reason=.Program},
        {info={shape=.Surface},reason=.Surface_Shape},
        {listener=true,reason=.Channel_Listener},
        {info={rate_over_distance=2},reason=.Distance_Emission},
        {moved=true,reason=.World_Space_Moving},
        {info={blend=.Alpha,sort=.On},reason=.Depth_Sort},
        {info={render=.Light},reason=.Particle_Lights},
        {info={light={intensity=1,range=2}},reason=.Particle_Lights},
        {info={light={intensity=1}},reason=.Particle_Lights}, // its range follows its intensity
        {info={light={range=2}}},
        {info={blend=.Additive,sort=.On}},
        {overflow=true,reason=.Birth_Windows},
    }) {
        fields:Gpu_Fields
        fields.fallback.xyz=GRAVITY
        fields.gravity.count.x,fields.wind.count.x=u32(c.gravity),u32(c.wind)
        spec:=Emitter_Info{info=c.info}
        desc:=Emitter_Desc{spec=&spec,transform=1,blended=c.blended}
        mode,reason:=emitter_layer_mode(&desc,&fields,c.listener,c.moved,c.overflow)
        testing.expect_value(t,reason,c.reason)
        name,why:=effect.particle_mode_names(mode,reason)
        testing.expect_value(t,name,"stateless" if c.reason==.None else "stateful")
        testing.expect_value(t,why=="",c.reason==.None)
    }
}

@(test)
automatic_mode_preserves_live_births_on_promotion_and_latches_motion :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    emitter:=PARTICLE_EMITTER_DEFAULT
    emitter.preset=.Sparks
    e:=fixture_emitter(f,emitter)
    moving:=fixture_emitter(f,emitter)
    core.edit(&f.worlds,moving).previous.position.x=4
    step :: proc(t:^testing.T,f:^Emitters_Fixture,e:core.Entity,reason:effect.Particle_Stateful_Reason) {
        fixture_tick(f,TICK)
        fixture_sync(f,{0,1},TICK)
        d:=&shown_find(&f.sync,e,0).desc
        testing.expect_value(t,d.stateful_reason,reason)
        testing.expect_value(t,d.stateless,reason==.None)
    }
    step(t,f,e,.None)
    testing.expect_value(t,shown_find(&f.sync,moving,0).desc.stateful_reason,.World_Space_Moving)
    before:=shown_find(&f.sync,e,0).desc.spawns[0]
    testing.expect_value(t,before.count,u32(36))
    core.edit(&f.worlds,e).transform.position.x=3
    step(t,f,e,.World_Space_Moving)
    carried:=shown_find(&f.sync,e,0).desc.spawns[0]
    testing.expect(t,carried.birth==before.birth && carried.count==before.count &&
        carried.age==before.age+TICK.dt)
    step(t,f,e,.World_Space_Moving)
    testing.expect(t,shown_find(&f.sync,e,0).desc.spawns=={})
    core.edit(&f.worlds,e).previous.position.x=3
    restart(&f.requests,e)
    step(t,f,e,.None)
    burst(&f.requests,e,4)
    step(t,f,e,.None)
    manual:=shown_find(&f.sync,e,0).desc.spawns[1]
    testing.expect(t,manual.count==4 && manual.birth==72 && manual.age==TICK.dt)
    step(t,f,e,.None)
    restart(&f.requests,e)
    step(t,f,e,.None)
    channel:=Particle_Channel{silent=true}
    base.text_set(channel.name[:],"smoke")
    core.add(&f.listeners,e,channel)
    fixture_settle(f)
    step(t,f,e,.None)
    core.edit(&f.listeners,e).silent=false
    step(t,f,e,.Channel_Listener)
    core.remove(&f.listeners,e)
    fixture_settle(f)
    step(t,f,e,.None)
    for _ in 0..<10 {step(t,f,e,.None)}
    stop(&f.requests,e)
    step(t,f,e,.None)
    clock:=clock_find(&f.clocks,e)
    end:=clock.last
    testing.expect(t,!clock.emitting && end<clock.time)
    for _ in 0..<130 {fixture_tick(f,TICK)}
    fixture_sync(f,{0,1},TICK)
    testing.expect(t,clock.done && clock.last==end && shown_find(&f.sync,e,0).desc.spawns=={})
}

@(test)
stateless_windows_keep_the_newest_rate_and_burst_particles :: proc(t:^testing.T) {
    info:=effect.Particle_Info{lifetime={2,2},rate=16,duration=1}
    clock:=Emitter_Clock{time=86400.000123,emission=emission(info)}
    births_add(&clock,0.0625,16*86400,1,0.0625)
    hours:=stateless_spawns_from_clock(&info,&clock)
    testing.expect(t,hours[0].count==32 && hours[0].age==f32(1.937623))
    info.max_particles=7
    capped:=stateless_spawns_from_clock(&info,&clock)
    testing.expect(t,capped[0].count==7 && capped[1].count==0 && capped[0].age==f32(0.375123))
    clock_restart(&clock)
    info.max_particles=5
    clock.time=1
    births_add(&clock,0,12,3,0.25)
    bursts:=stateless_spawns_from_clock(&info,&clock)
    testing.expect(t,bursts[0].count==5 && bursts[0].birth==u32(clock.first)+7 &&
        bursts[0].age==0.5)
    spec:=Emitter_Info{info=info}
    d:=Emitter_Desc{spec=&spec,stateless=true,spawns=bursts,transform=1}
    for age,i in ([]f32{0.5,0.5,0.25,0.25,0.25}) {
        p,_,live:=stateless_eval(&d,u32(i))
        testing.expect(t,live && p.age==age)
    }
    clock_restart(&clock)
    clock.time=1
    births_add(&clock,0.25,4,1,0.25)
    births_add(&clock,0.5,4,4,0)
    mixed:=stateless_spawns_from_clock(&info,&clock)
    testing.expect(t,mixed[0].count==2 && mixed[0].age==0.25 && mixed[1].count==3 &&
        mixed[1].birth==u32(clock.first)+5)
    clock_restart(&clock)
    info.max_particles=0
    births_add(&clock,0,10000,10000,0)
    auto:=stateless_spawns_from_clock(&info,&clock)
    testing.expect_value(t,auto[0].count,emitter_capacity(&info))
    testing.expect_value(t,auto[0].birth,u32(clock.emitted)-auto[0].count)
    clock.time=2
    testing.expect_value(t,stateless_spawns_from_clock(&info,&clock),[SPAWNS]Particle_Spawn{})
}

@(test)
rate_windows_coalesce_without_repeating_and_overflow_only_while_alive :: proc(t:^testing.T) {
    clock:=Emitter_Clock{emission={duration=1,rate=16,longest=1,tail=1}}
    started:u64
    for i in 0..<128 {
        emission_step(&clock,&clock.emission,true,true,{},0.125)
        fresh:=births_since(&clock,&started)
        testing.expect(t,clock.birth_count==1 && fresh[0].birth==u32(i*2) &&
            fresh[0].count==2 && fresh[0].age==0.0625 && fresh[1].count==0)
    }
    clock_restart(&clock)
    for i in 0..<SPAWNS*2 {
        clock.time=f64(i)
        births_add(&clock,clock.time,2,2,0)
        testing.expect(t,!clock.windows_full)
    }
    for _ in 0..<SPAWNS {births_add(&clock,clock.time,2,2,0)}
    testing.expect(t,clock.windows_full)
    clock.time+=2
    spec:=Emitter_Info{}
    d:=Emitter_Desc{spec=&spec}
    emitter_schedule(&d,&clock,nil,false,false,&started)
    testing.expect_value(t,d.stateful_reason,.Birth_Windows)
    clock_restart(&clock)
    emitter_schedule(&d,&clock,nil,false,false,&started)
    testing.expect(t,d.stateless && !clock.windows_full)
}

@(test)
start_and_run_tree_preserve_the_finishing_tail_without_births_in_the_gap :: proc(t:^testing.T) {
    for tree in ([]bool{false,true}) {
        f,initialized:=emitters_fixture(t)
        if !initialized {return}
        em:=PARTICLE_EMITTER_DEFAULT
        em.preset=.Fire
        e:=fixture_emitter(f,em)
        core.hierarchy_settle(&f.hierarchy,&f.parents,&f.entities)
        tick:=TICK
        tick.dt=0.125
        fixture_tick(f,tick)
        stop(&f.requests,e)
        fixture_tick(f,tick)
        fixture_tick(f,tick)
        if tree {run_tree(&f.requests,e)} else {start(&f.requests,e)}
        fixture_tick(f,tick)
        fixture_sync(f,{0,1},tick)
        clock:=clock_find(&f.clocks,e)
        d:=&shown_find(&f.sync,e,0).desc
        testing.expect(t,d.stateless && clock.time==0.5 && clock.emitted==12 &&
            clock.birth_count==2 && clock.births[0].segment!=clock.births[1].segment)
        testing.expect(t,d.spawns[0].count==6 && d.spawns[1].count==6 &&
            spawn_youngest(d.spawns[0])>=0.374 && d.spawns[1].age<0.125)
    }
}

@(test)
stateless_scrubbing_replays_the_same_birth_and_differentiates_its_motion :: proc(t:^testing.T) {
    spec:=Emitter_Info{info=effect.PARTICLE_DEFAULTS}
    m:=&spec.info
    m.rate,m.lifetime,m.gravity,m.drag=0,{4,4},0.25,1.5
    m.bursts[0]={count=3}
    m.speed,m.radial_speed,m.velocity={},2,{{1,0,0},{1,0,0}}
    m.spin,m.spin_drag={3,3},0.5
    m.orbit_radius,m.orbit_speed=1,2
    m.noise,m.noise_speed,m.noise_frequency,m.noise_octaves=0.75,0.25,0.4,3
    m.flipbook,m.flipbook_speed={4,2},5
    m.colors={{0.1,1,0.3,1},{1,0.3,0.2,0.5}}
    table:Curl_Table
    curl_build(&table)
    d:=Emitter_Desc{spec=&spec,id=123,transform=1,curl=&table}
    sample :: proc(d:^Emitter_Desc,at:f64) -> (Gpu_Particle,Stateless_Look,bool) {
        clock:=Emitter_Clock{emission=emission(d.info)}
        emission_step(&clock,&clock.emission,true,false,{},f32(at))
        started:u64
        emitter_schedule(d,&clock,nil,false,false,&started)
        return stateless_eval(d,1)
    }
    for shape in effect.Particle_Shape {
        if shape==.Surface {continue}
        m.shape=shape
        p,look,live:=sample(&d,0.625)
        testing.expect(t,live && p.age==0.625 && look.size>0 && look.color.a>0)
        testing.expect(t,abs(p.spin-3*math.exp(f32(-0.3125)))<1e-5)
        sample(&d,3.5)
        sample(&d,0.125)
        again,visible,_:=sample(&d,0.625)
        testing.expect(t,p==again && look==visible)
        h :: 1.0/EVAL_HZ
        earlier,_,_:=sample(&d,0.625-h)
        measured:=(p.position-earlier.position)/(p.age-earlier.age)
        testing.expectf(t,linalg.length(p.velocity-measured)<1e-5,"%v: %v vs %v",shape,p.velocity,measured)
    }
    for mode in effect.Particle_Flipbook_Mode {
        m.flipbook_mode=mode
        p,look,_:=sample(&d,1.75)
        want:=f32(0.75)
        switch mode {
        case .Clamp: want=7
        case .Life,.Random_Start: want+=f32(p.seed%8)
        case .Random_Frame: want=f32(p.seed%8)
        case .Loop:
        }
        testing.expect_value(t,look.frame,want)
    }
    m^=effect.PARTICLE_DEFAULTS
    m.rate,m.bursts[0],m.speed=0,{count=2},{}
    m.drag,m.velocity,m.acceleration=2,{{1,0,0},{1,0,0}},{0,-4,0}
    m.shape=.Point
    p,_,_:=sample(&d,1)
    decay:=math.exp(f32(-2))
    testing.expect(t,abs(p.position.x-(1-decay)*0.5)<1e-6 && abs(p.position.y+1+decay)<1e-6)
    h:=f32(1.0/EVAL_HZ)
    mean:=(math.exp(-2*(1-h))-decay)/(2*h)
    testing.expect(t,abs(p.velocity.x-mean)<1e-5 && abs(p.velocity.y+2*(1-mean))<1e-5)
}

// A cylinder fills shape_size.x around its axis and shape_size.y to each side of its center,
// or only its side with a shell of 1; shape_offset moves any shape with the axes of its entity,
// and speed and radial_speed take a particle straight out of the axis.
@(test)
stateless_cylinders_and_offsets_place_births_around_their_entity :: proc(t:^testing.T) {
    COUNT,RADIUS,HALF :: 256,f32(2),f32(3)
    spec:=Emitter_Info{info=effect.PARTICLE_DEFAULTS}
    m:=&spec.info
    m.lifetime,m.shape,m.shape_size={4,4},.Cylinder,{RADIUS,HALF,9}
    d:=Emitter_Desc{spec=&spec,id=5,stateless=true,capacity=COUNT,transform=1,spawns=test_burst(COUNT)}
    for shell in ([]f32{0,1}) {
        m.shell,m.speed,m.radial_speed=shell,{},0
        inner,low,high:=max(f32),max(f32),min(f32)
        start:[COUNT][3]f32
        for &place,i in start {
            p,_,live:=stateless_eval(&d,u32(i))
            place=p.position
            across:=linalg.length(place.xz)
            testing.expect(t,live && across<=RADIUS+1e-4 && abs(place.y)<=HALF)
            inner,low,high=min(inner,across),min(low,place.y),max(high,place.y)
        }
        testing.expect(t,inner<0.5 if shell==0 else inner>RADIUS-1e-4)
        testing.expect(t,low<-0.9*HALF && high>0.9*HALF)
        for &spawn in d.spawns {if spawn.count>0 {spawn.age=1}}
        for radial in ([]bool{false,true}) {
            m.speed,m.radial_speed={},0
            if radial {m.radial_speed=5} else {m.speed={5,5}}
            for from,i in start {
                p,_,_:=stateless_eval(&d,u32(i))
                want:=[3]f32{from.x,0,from.z}*(5/linalg.length(from.xz))
                testing.expect(t,linalg.length(p.position-from-want)<1e-3)
            }
        }
        for &spawn in d.spawns {spawn.age=0}
    }
    // The offset goes with the turn and the scale of the entity, and leaves what else a birth has.
    turn:=mm.quat_axis_angle([3]f32{0,0,1},math.PI/2)
    d.transform=mm.transform_matrix({position={1,2,3},rotation=turn,scale={2,2,2}})
    // An orbit_radius goes out from the axis of the shape, wherever the offset puts it.
    m.radial_speed,m.orbit_radius=5,1.5
    for local in ([]bool{false,true}) {
        m.local_space=local
        for shape in effect.Particle_Shape {
            m.shape,m.shape_offset=shape,{}
            before,_,_:=stateless_eval(&d,7)
            m.shape_offset={0,4,-1}
            after,_,_:=stateless_eval(&d,7)
            testing.expectf(t,linalg.length(after.position-before.position-{-8,0,-2})<1e-4,"%v: %v",shape,after.position-before.position)
            testing.expect_value(t,after.velocity,before.velocity)
        }
    }
}

@(test)
stateless_slots_share_draws_but_never_take_simulation_ranges :: proc(t:^testing.T) {
    sync:Particle_Sync
    defer particle_sync_free(&sync)
    pool:=&sync.pool
    if !testing.expect(t,pool_make(pool,32)) {return}
    spec:=Emitter_Info{info=effect.PARTICLE_DEFAULTS}
    d:=Emitter_Desc{spec=&spec,id=33,stateless=true,capacity=32,transform=1,previous=1,
        spawns=test_burst(9)}
    for _ in 0..<2 {
        testing.expect(t,pool_put(pool,&d))
        at:=pool_slot_find(pool,d.id)
        if !testing.expect(t,at>=0) {return}
        s:=&pool.slots[at]
        testing.expect(t,s.stateless && s.stateless_count==9 && s.capacity==0 && s.offset==0 && s.stride==0)
        testing.expect(t,pool.stateful_count==0 && pool.pool_end==0 && pool.attribute_free.size==0)
        testing.expect(t,len(pool.free.free)==1 && pool.free.free[0].size==32)
        testing.expect_value(t,emitter_bytes(pool,at),u64(size_of(Gpu_Emitter)))
        pool_kinds(pool)
        testing.expect(t,pool.sprites && programs_find(&sync,nil,nil))
        testing.expect_value(t,sync.pipelines.groups[0].count,u32(0))
        pool_drawn(pool)
        testing.expect(t,s.desc.spawns==d.spawns)
    }
    testing.expect(t,!pool.stateful_allocated && pool_buffer(pool,.Data).size==16)
    stateful:=d
    stateful.id,stateful.stateless,stateful.stateful_reason=34,false,.World_Forces
    testing.expect(t,pool_put(pool,&stateful) && programs_find(&sync,nil,nil))
    testing.expect(t,pool.stateful_count==1 && sync.pipelines.groups[0].count==1)
    testing.expect_value(t,pool.frame_slots[0],u32(pool_slot_find(pool,34)))
    pool_drawn(pool)
    buffers:=[Pool_Buffer]u64{}
    for b in Pool_Buffer {buffers[b]=pool_buffer(pool,b).size}
    pool_remove(pool,34)
    testing.expect(t,pool.stateful_count==0 && pool.stateful_allocated)
    for b in Pool_Buffer {testing.expect_value(t,pool_buffer(pool,b).size,buffers[b])}
    stateful.id=d.id
    testing.expect(t,pool_put(pool,&stateful) && pool.stateful_count==1 && pool.pool_end==32)
    for b in Pool_Buffer {testing.expect_value(t,pool_buffer(pool,b).size,buffers[b])}
    d.paused,d.culled=true,true
    testing.expect(t,pool_put(pool,&d) && pool.stateful_count==0 && pool.pool_end==0)
    pool_drawn(pool)
    at:=pool_slot_find(pool,d.id)
    pool.dirty={}
    pool_orphan(pool,d.id)
    slot:=&pool.slots[at]
    testing.expect(t,!slot.desc.paused && !slot.desc.culled && bits_has(&pool.dirty,at))
    pool_frame(pool,3,32,max(u64),false,true)
    testing.expect(t,slot.live && slot.desc.age==FRAME_MAX && slot.desc.spawns[0].age==FRAME_MAX)
    for _ in 0..<10 {pool_frame(pool,0.25,32,max(u64),false,true)}
    testing.expect(t,pool.order_count==0 && pool.analytical_drains==0)
}

@(test)
world_passes_survive_without_simulated_particles :: proc(t:^testing.T) {
    sync:Particle_Sync
    defer particle_sync_free(&sync)
    testing.expect(t,!world_work(&sync))
    append(&sync.grids.entries,Grid_Entry{cells={2,2,2},layers=1,has_volume=true})
    grids_place(&sync.grids,1)
    testing.expect_value(t,sync.grids.volume_cells,u32(8))
    pool:=&sync.pool
    testing.expect(t,world_work(&sync) && pool_frame(pool,0.125,32,max(u64),false,world_work(&sync)))
    testing.expect(t,pool.slots!=nil && pool.slot_end==0 && pool.stateful_count==0)
    testing.expect(t,world_buffer(&sync).size>=size_of(Gpu_Fields)+size_of(Curl_Table)+u64(sync.grids.bytes))
    clear(&sync.grids.entries)
    grids_place(&sync.grids,2)
    testing.expect_value(t,sync.grids.volume_cells,u32(0))
    pool.volume_count=1
    testing.expect(t,world_work(&sync))
    pool.volume_count=0
    sync.world_texture_count=1
    testing.expect(t,world_work(&sync))
    testing.expect(t,pool_make(pool,64) && !pool.stateful_allocated)
}

@(test)
curl_streamlines_are_bounded_curved_and_repeatable :: proc(t:^testing.T) {
    #assert(size_of(Curl_Table)==24*1024)
    sync:Particle_Sync
    spec:=Emitter_Info{info=effect.particle_preset(.Smoke)}
    spec.info.noise_speed,spec.info.stretch=1,1
    d:=Emitter_Desc{spec=&spec,transform=1,previous=1}
    started:u64
    emitter_schedule(&d,nil,&sync,false,false,&started)
    if !testing.expect(t,!d.stateless && sync.curl_ready && d.curl==&sync.curl) {return}
    again:Curl_Table
    curl_build(&again)
    testing.expect_value(t,again==sync.curl,true)
    for &path in sync.curl {
        testing.expect(t,path[0]=={} && path[CURL_STEPS-1]=={})
        for v,k in path {
            testing.expect(t,linalg.length(v)<1.0001 &&
                linalg.length(v-path[max(k-1,0)])<0.1251)
        }
    }
    a,b:=curl_sample(d.curl,22,5.5),curl_sample(d.curl,22,21.25)
    testing.expect(t,linalg.length(linalg.cross(a,b))>1e-4)
    slot:=Pool_Slot{desc=d,fresh=true}
    emitter_bounds(&sync.pool,&slot)
    row:Gpu_Emitter
    emitter_row(&row,&slot,16)
    testing.expect(t,!slot.unbounded && row.modes.w==size_of(Gpu_Fields) &&
        row.noise.y==effect.particle_curl_rate(&spec.info))
}

@(test)
analytical_motion_matches_integrated_curl_drag_orbit_and_carried_axes :: proc(t:^testing.T) {
    spec:=Emitter_Info{info={drag=1.25,orbit_speed=2,spin_drag=0.75,gravity=0.25,
        noise=0.65,noise_frequency=15,noise_octaves=3,lifetime={2,2},
        velocity={{1,2,0},{1,2,0}},spin={3,3},rotation={0.2,0.2}}}
    sync:Particle_Sync
    started:u64
    clock:=Emitter_Clock{time=0.23,emitted=33}
    births_add(&clock,0,1,1,0)
    d:=Emitter_Desc{id=7,spec=&spec,transform=1,previous=1,view=1}
    emitter_schedule(&d,&clock,&sync,false,false,&started)
    before,_,born:=stateless_eval(&d,0)
    if !testing.expect(t,born && sync.curl_ready && d.curl==&sync.curl) {return}
    stored,analytical:Gpu_Emitter
    emitter_row(&analytical,&Pool_Slot{desc=d,stateless=d.stateless},16)
    spec.info.lit=true
    emitter_schedule(&d,&clock,&sync,false,false,&started)
    emitter_row(&stored,&Pool_Slot{desc=d,stateless=d.stateless},16)
    if !testing.expect(t,!d.stateless && d.curl==&sync.curl && stored.noise==analytical.noise &&
        stored.modes==analytical.modes && stored.modes.w==size_of(Gpu_Fields)) {return}

    // Read adjacent float3s with the shader's byte stride, including the last-to-first row.
    sample :: proc(g:^Gpu_Emitter,table:^Curl_Table,seed:u32,age:f32) -> (offset:[3]f32) {
        cells:=(^[CURL_PATHS*CURL_STEPS][3]f32)(rawptr(table))
        for i in 0..<g.modes.x {
            frequency:=f32(u32(1)<<i)
            x:=math.mod(age*g.noise.y*frequency,f32(CURL_STEPS-1))
            k:=int(x)
            row:=int((seed+i)%CURL_PATHS)
            a,b:=row*CURL_STEPS+k,((row+1)%CURL_PATHS)*CURL_STEPS+k
            u:=math.lerp(cells[a],cells[a+1],x-f32(k))
            v:=math.lerp(cells[b],cells[b+1],x-f32(k))
            offset+=math.lerp(u,v,f32((seed+i)>>8)*(1.0/16777216))*(g.noise.x/frequency)
        }
        return
    }
    spawn:=d.spawns[0]
    seed:=particle_hash(particle_hash(stored.random.x*9781+spawn.birth*26699)~0x9e3779b9)
    testing.expect(t,spawn.count==1 && seed==before.seed && spawn.age==before.age)
    a,drag,spin:=stored.acceleration.xyz,stored.acceleration.w,stored.style.w
    travel,pull:=stateless_response(spawn.age,drag)
    offset:=stored.velocity_a.xyz*travel+a*pull+sample(&stored,&sync.curl,seed,spawn.age)
    promoted:=mm.quat_rotate(mm.quat_axis_angle({0,1,0},stored.swirl.z*spawn.age),offset)
    testing.expect(t,linalg.length(promoted-before.position)<1e-5)

    birth:=Gpu_Particle{position={2,0,1},velocity={1,2,0},rotation=0.2,spin=3,seed=seed}
    integrated:=birth
    h:=f32(1.0/EVAL_HZ)
    turn:=mm.quat_axis_angle({0,1,0},stored.swirl.z*h)
    first,second:=stateless_response(h,drag)
    prior:=birth.position
    for frame in 0..<EVAL_HZ {
        age:=f32(frame+1)*h
        previous:=integrated.position
        delta:=sample(&stored,&sync.curl,birth.seed,age)-sample(&stored,&sync.curl,birth.seed,age-h)
        delta=mm.quat_rotate(mm.quat_axis_angle({0,1,0},stored.swirl.z*(age-h)),delta)
        integrated.position=mm.quat_rotate(turn,previous+integrated.velocity*first+a*second+delta)
        integrated.velocity=mm.quat_rotate(turn,integrated.velocity*math.exp(-drag*h)+a*first)
        integrated.rotation+=integrated.spin*(1-math.exp(-spin*h))/spin
        integrated.spin*=math.exp(-spin*h)
        now,rotation:=stateless_position_rotation(&d,birth,age)
        testing.expectf(t,linalg.length(now-integrated.position)<1e-4 &&
            abs(rotation-integrated.rotation)<1e-4,"position and spin at %v",age)
        testing.expectf(t,linalg.length((now-prior)/h-(integrated.position-previous)/h)<1e-3,
            "velocity at %v",age)
        prior=now
    }
    spec.info={local_space=true,lifetime={2,2},acceleration={0,2,0},
        velocity={{1,0,0},{1,0,0}}}
    d.stateless=true
    d.spawns[0]={count=1,per=1,age=1}
    d.transform=mm.transform_matrix({position={4,2,0},
        rotation=mm.quat_axis_angle({0,0,1},math.PI/2),scale={2,3,0}})
    p,_,live:=stateless_eval(&d,0)
    testing.expect(t,live && linalg.length(p.position-[3]f32{4,5,0})<1e-4 &&
        linalg.length(p.velocity-[3]f32{0,4-h,0})<1e-4)
}

@(test)
replicated_emitters_consume_each_burst_or_restart_once_and_keep_local_bindings :: proc(t:^testing.T) {
    f,ok:=emitters_fixture(t)
    if !ok {return}
    _,info:=core.world_table(test_world_ref(&f.w),Particle_Emitter)
    if !testing.expect(t,info!=nil && info.replicated==.All) {return}
    schema:serial.Schema
    serial.schema_init(&schema)
    defer serial.schema_destroy(&schema)
    fragment,described:=serial.schema_add(&schema,Particle_Emitter)
    if !testing.expect(t,described) {return}
    protocol:wire.Protocol
    if !testing.expect(t,wire.protocol_init(&protocol)) {return}
    defer wire.protocol_destroy(&protocol)
    kind,registered:=wire.type_register(&protocol,"emitter",{{schema=&schema,type=fragment}})
    if !testing.expect(t,registered) {return}
    _,sealed:=wire.protocol_seal(&protocol)
    if !testing.expect(t,sealed) {return}
    link:=new(wire.Host)
    defer free(link)
    link.desc.protocol=&protocol
    words:[wire.MAX_STATE_WORDS]u32
    command:=wire.Command{kind=.Object_Updated,type=kind,words=words[:],mask=max(u64)}
    owner:=fixture_emitter(f,{particle={42,3},loop=true,preset=.Fire})
    remote:=fixture_emitter(f,{active=true,preview=true,destroy_when_done=true})
    core.add(&f.remotes,remote,core.Remote{})
    core.edit(&f.emitters,remote).bindings[0].entity=owner
    fixture_settle(f)
    for count,i in ([3]u32{7,0,13}) {
        if count==0 {restart(&f.requests,owner)} else {burst(&f.requests,owner,count,0)}
        fixture_tick(f,TICK)
        source,_:=core.get(&f.emitters,owner)
        testing.expect_value(t,source.burst_seq,u16(i+1))
        testing.expect(t,wire.object_pack(link,kind,0,&source,words[:]))
        target:=core.edit(&f.emitters,remote)
        testing.expect(t,wire.object_read(link,&command,0,target))
        testing.expect(t,target.particle==source.particle && target.loop && !target.active &&
                         target.preset==.Fire && target.burst_seq==source.burst_seq)
        testing.expect(t,target.preview && target.destroy_when_done && target.bindings[0].entity==owner)
        burst(&f.requests,remote,99)
        for _ in 0..<3 {fixture_tick(f,TICK)}
        a,b:=clock_find(&f.clocks,owner),clock_find(&f.clocks,remote)
        testing.expect_value(t,b.emitted,a.emitted)
        testing.expect_value(t,b.generation,a.generation)
        testing.expect_value(t,b.burst_seq,u16(i+1))
    }
    // An inactive non-looping emitter can already be past its cycle when Start arrives.
    target:=core.edit(&f.emitters,remote)
    target.active,target.loop=true,false
    clock:=clock_find(&f.clocks,remote)
    clock.time,clock.done=100,true
    stop(&f.requests,remote)
    fixture_tick(f,TICK)
    testing.expect(t,clock.active && !clock.done && clock.time<1)
}

// A replica plays what another end started of its emitter once, and only what is recent when it is
// seen: not what a late joiner or an entity that comes back missed. Each case is the row that
// arrives, of an emitter seen before or not.
@(test)
a_client_plays_recent_triggers_once_and_passes_over_old_ones :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        seen:bool, // its clock took trigger 4 before
        owned:bool, // the client predicts it: no core.Remote
        seq:u16,
        kind:Particle_Trigger,
        ago:u64, // ticks since the trigger, on the clock of the client
        behind:u16, // ticks it is shown behind that clock
        births:u64,
        generation:u32,
        part:bool, // it hangs from what is shown behind, and the network knows only that
    }
    for c in ([]Case{
        {"a burst as it is shown",true,false,5,.Burst,12,12,7,0,false},
        {"a burst of a part, as late as its body is shown",true,false,5,.Burst,65,12,7,0,true},
        {"a burst that waits for its state",true,false,5,.Burst,40,12,7,0,false},
        {"a restart",true,false,5,.Restart,2,2,0,1,false},
        {"the trigger it had",true,false,4,.Burst,2,2,0,0,false},
        {"one before that it had",true,false,3,.Burst,2,2,0,0,false},
        {"one that comes back past an old burst",true,false,9,.Burst,600,12,0,0,false},
        {"one that joins past an old burst",false,false,4,.Burst,600,12,0,0,false},
        {"one that joins past an old restart",false,false,4,.Restart,600,12,0,0,false},
        {"one made as it bursts",false,false,1,.Burst,12,12,7,0,false},
        {"what a client predicts, burst by the server alone",true,true,5,.Burst,12,0,7,0,false},
        {"what a client predicts, past an old burst",false,true,4,.Burst,600,0,0,0,false},
    }) {
        f,ok:=emitters_fixture(t)
        if !ok {return}
        f.network.role=.Client
        e:=fixture_emitter(f,{loop=true})
        if !c.owned {core.add(&f.remotes,e,core.Remote{})}
        shown:=e
        if c.part {
            shown=core.create(&f.entities)
            core.add(&f.parents,e,core.Parent{entity=shown})
        }
        core.add(&f.targets,shown,core.Pose_Target{behind=c.behind,rotation=1,scale=1})
        fixture_settle(f)
        time:=TICK
        time.tick=5000
        if c.seen {
            core.edit(&f.emitters,e).burst_seq=4
            fixture_settle(f)
            fixture_tick(f,time)
            testing.expectf(t,clock_find(&f.clocks,e).emitted==0,"%s: it began with births",c.name)
        }
        time.tick=6000
        row:=core.edit(&f.emitters,e)
        row.burst_seq,row.burst_kind,row.burst_count,row.burst_tick=c.seq,c.kind,7,time.tick-c.ago
        fixture_settle(f)
        for _ in 0..<3 {
            fixture_tick(f,time)
            time.tick+=1
        }
        clock:=clock_find(&f.clocks,e)
        testing.expectf(t,clock.emitted==c.births && clock.generation==c.generation && clock.burst_seq==c.seq,
            "%s: %d births, generation %d, trigger %d",c.name,clock.emitted,clock.generation,clock.burst_seq)
    }
}

// What a client predicts of its own emitter is in its clock already: the row of the server that
// confirms it plays nothing again, and one more of the server alone does.
@(test)
a_predicted_burst_is_not_repeated_by_the_server_and_leaves_room_for_its_own :: proc(t:^testing.T) {
    f,ok:=emitters_fixture(t)
    if !ok {return}
    f.network.role=.Client
    e:=fixture_emitter(f,{loop=true})
    time:=TICK
    time.tick=100
    burst(&f.requests,e,5)
    fixture_tick(f,time)
    predicted,_:=core.get(&f.emitters,e)
    testing.expect(t,predicted.burst_seq==1 && predicted.burst_kind==.Burst && predicted.burst_tick==100)
    clock:=clock_find(&f.clocks,e)
    testing.expect_value(t,clock.emitted,u64(5))
    // The state of the server for that tick, some ticks later.
    time.tick=110
    core.edit(&f.emitters,e)^=predicted
    fixture_tick(f,time)
    testing.expect_value(t,clock.emitted,u64(5))
    row:=core.edit(&f.emitters,e)
    row.burst_seq,row.burst_count,row.burst_tick=2,11,105
    fixture_tick(f,time)
    testing.expect_value(t,clock.emitted,u64(16))
    burst(&f.requests,e,1)
    fixture_tick(f,time)
    testing.expect(t,clock.emitted==17 && core.at(&f.emitters,0).burst_seq==3)
}

// A cycle without loop that is over begins again for every end by start and by run_tree, and one
// that is under way takes no trigger. Who joins after it ended sees nothing of it, and who joins
// as it begins sees it whole.
@(test)
a_finished_emitter_starts_again_on_its_replicas_but_not_for_who_joins_later :: proc(t:^testing.T) {
    for tree in ([2]bool{false,true}) {
        server,made:=emitters_fixture(t)
        if !made {return}
        client,also:=emitters_fixture(t)
        if !also {return}
        client.network.role,server.network.role=.Client,.Server
        once:=Particle_Emitter{active=true,preset=.Fire}
        source:=fixture_emitter(server,once)
        replica:=fixture_emitter(client,once)
        core.add(&client.remotes,replica,core.Remote{})
        fixture_settle(client)
        time:=TICK
        time.tick=1
        frame :: proc(server,client:^Emitters_Fixture,time:^core.Time,ticks:int) {
            for _ in 0..<ticks {
                fixture_tick(server,time^)
                core.edit_at(&client.emitters,0)^=core.at(&server.emitters,0)
                fixture_tick(client,time^)
                time.tick+=1
            }
        }
        frame(server,client,&time,5)
        testing.expect_value(t,core.at(&server.emitters,0).cycle_tick,u64(1))
        a,b:=clock_find(&server.clocks,source),clock_find(&client.clocks,replica)
        whole:=a.emitted
        if !testing.expect(t,whole>0 && b.emitted==whole) {return}
        ask :: proc(f:^Emitters_Fixture,e:core.Entity,tree:bool) {
            if tree {run_tree(&f.requests,e)} else {start(&f.requests,e)}
        }
        ask(server,source,tree)
        frame(server,client,&time,1)
        testing.expect_value(t,core.at(&server.emitters,0).burst_seq,u16(0))
        for i in 1..=3 {
            b.time,b.done=200,true
            a.time,a.done=200,true
            before:=[2]u64{a.emitted,b.emitted}
            ask(server,source,tree)
            frame(server,client,&time,5)
            row:=core.at(&server.emitters,0)
            testing.expect(t,row.burst_seq==u16(i) && row.burst_kind==.Start && row.cycle_tick==row.burst_tick)
            testing.expectf(t,a.emitted>before[0] && b.emitted-before[1]==a.emitted-before[0],
                "start %d gave %d births and %d on the replica",i,a.emitted-before[0],b.emitted-before[1])
        }
        for ago in ([2]u64{1,3600}) {
            late,joined:=emitters_fixture(t)
            if !joined {return}
            late.network.role=.Client
            row:=core.at(&server.emitters,0)
            seen:=fixture_emitter(late,row)
            core.add(&late.remotes,seen,core.Remote{})
            fixture_settle(late)
            time.tick=row.burst_tick+ago
            for _ in 0..<5 {fixture_tick(late,time);time.tick+=1}
            clock:=clock_find(&late.clocks,seen)
            testing.expectf(t,(clock.emitted>0)==(ago==1),"joined %d ticks later: %d births",ago,clock.emitted)
        }
    }
}

@(test)
bench_sleeping_emitters :: proc(t:^testing.T) {
    if !#config(EXTRACT_BENCH,false) {return}
    f,ok:=emitters_fixture(t)
    if !ok {return}
    for i in 0..<10_000 {
        e:=core.create(&f.entities)
        place:=mm.TRANSFORM_IDENTITY
        place.position.x=f32(i)
        core.add(&f.emitters,e,PARTICLE_EMITTER_DEFAULT)
        core.add(&f.worlds,e,core.World_Transform{place,place})
    }
    fixture_settle(f)
    f.sources.count=1
    tick:=core.Time{playing=true,dt=1.0/30}
    fixture_tick(f,tick)
    if !testing.expect_value(t,len(f.clocks.clocks.values),10_000) {return}
    for &clock in f.clocks.clocks.values {
        clock.emission.cull_distance=499
        clock.emission.max_instances=500
    }
    samples:[101]f64
    for i in -8..<len(samples) {
        tick.tick+=1
        tick.seconds+=f64(tick.dt)
        start:=time.tick_now()
        fixture_tick(f,tick)
        for j in 0..<4 {fixture_sync(f,{0,1},tick,{dt=1.0/120,alpha=f32(j)/4})}
        if i>=0 {samples[i]=time.duration_milliseconds(time.tick_since(start))}
    }
    sleeping:=0
    for &clock in f.clocks.clocks.values {sleeping+=int(clock.culled)}
    testing.expect_value(t,sleeping,9500)
    slice.sort(samples[:])
    fmt.printfln("BENCH 10000 emitters, 95%% culled, 30/120 Hz: %.4f ms median per 4 frames",
        samples[len(samples)/2])
}

@(test)
bench_draw_candidates :: proc(t:^testing.T) {
    if !#config(SPATIAL_CPU_BENCH,false) {return}
    pools:[20]Pool
    defer {for &p in pools {pool_free(&p)}}
    info:Emitter_Info
    for &p in pools {
        if !testing.expect(t,pool_make(&p,1024)) {return}
        for i in 0..<1000 {
            d:=Emitter_Desc{id=u64(i+1),spec=&info,capacity=1,transform=1}
            d.transform[0,3]=f32((i*37)%1000)-499.5
            d.transform[2,3]=-1-f32(i%23)
            d.previous=d.transform
            if !testing.expect(t,pool_put(&p,&d)) {return}
        }
    }
    for percent in ([?]int{5,50,100}) {
        pass:=erender.Pass{view_projection=mm.orthographic(10*f32(percent),10,0,30)}
        pass.camera.forward={0,0,-1}
        samples:[101]f64
        for i in -5..<len(samples) {
            pass.camera.position.x=f32(i%3)*0.1
            count:=0
            start:=time.tick_now()
            for &p in pools {
                count+=len(draw_list(&p,&pass,true))
                count+=len(draw_list(&p,&pass,false))
            }
            if i>=0 {samples[i]=time.duration_milliseconds(time.tick_since(start))}
            if !testing.expect_value(t,count,200*percent) {return}
        }
        slice.sort(samples[:])
        fmt.printfln("BENCH 20000 emitters %d%% visible %.4f ms",percent,samples[len(samples)/2])
    }
}

// Compare the complete lists, including ties, with direct tests in live order.
@(test)
draw_candidates_follow_bounds_views_and_swapped_slots :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    pool:Pool
    if !testing.expect(t,pool_make(&pool,1024)) {return}
    defer pool_free(&pool)
    info:[5]Emitter_Info
    info[1].info.render=.Mesh
    info[2].info.render=.Light
    info[3].info.render=.Mesh
    info[3].info.blend=.Distort
    info[4].info.local_space=true
    for i in 0..<257 {
        d:=Emitter_Desc{spec=&info[i%5],id=u64(i+1),owner=core.Entity(i+1),capacity=1,
            transform=1,mesh_extent=1,blended=i%11==1,mixed=i%7==0,culled=i%13==2,
            external_positions=i%17==1}
        if i%3==0 {d.view=1}
        d.transform[0,3],d.transform[2,3]=f32(i%37)-18,-f32(i%7)-1
        d.previous=d.transform
        if !testing.expect(t,pool_put(&pool,&d)) {return}
    }
    pass:=erender.Pass{view_projection=mm.orthographic(12,10,0,10)}
    pass.camera.forward={0,0,-1}
    before:=tracker.total_allocation_count
    for stage in 0..<8 {
        switch stage {
        case 0:
        case 1:
            pool_remove(&pool,11)
            pool_remove(&pool,2)
            pool.left_out=15
        case 2:
            d:=pool.slots[pool_slot_find(&pool,5)].desc
            d.transform[0,3]=0
            d.previous=d.transform
            testing.expect(t,pool_put(&pool,&d))
            d.id=500
            testing.expect(t,pool_put(&pool,&d))
        case 3:
            d:=pool.slots[pool_slot_find(&pool,9)].desc
            d.external_positions=true
            testing.expect(t,pool_put(&pool,&d))
        case 4: pass.origin.x=4096
        case 5: pass.camera.position.x=-4087
        case 6: pass.view_projection=mm.perspective(1.3,1.7,0.1,100)
        case 7: pass.view_projection=mm.orthographic(20000,1000,0,100)
        }
        for view in ([2]erender.Texture_Handle{0,1}) {
            for meshes in ([2]bool{true,false}) {
                expected:[EMITTER_CAPACITY]Pool_Draw
                n:=0
                origin:=pass.origin if view==0 else [3]f32{}
                frustum:=mm.frustum_from_matrix(pass.view_projection)
                for at in pool.order[:pool.order_count] {
                    s:=&pool.slots[at]
                    d:=&s.desc
                    if d.view!=view || d.culled || d.info.render==.Light {continue}
                    if pool.left_out!=core.NONE && d.owner==pool.left_out {continue}
                    mesh:=d.info.render==.Mesh
                    if meshes && (!mesh || d.blended || emitter_distorts(d)) {continue}
                    if !meshes && mesh && !d.blended && !d.mixed && !emitter_distorts(d) {continue}
                    lo:=erender.origin_point(s.bounds_min,origin)-pass.camera.position
                    hi:=erender.origin_point(s.bounds_max,origin)-pass.camera.position
                    if !s.unbounded && !mm.frustum_overlaps_aabb(frustum,{lo,hi}) {continue}
                    expected[n]={u32(at),-d.transform[2,3]}
                    n+=1
                }
                if !meshes {
                    slice.sort_by(expected[:n],proc(a,b:Pool_Draw) -> bool {
                        return a.distance>b.distance
                    })
                }
                got:=draw_list(&pool,&pass,meshes,view)
                testing.expectf(t,slice.equal(got,expected[:n]),"stage %d view %v mesh %v",
                    stage,view,meshes)
            }
        }
    }
    testing.expect_value(t,tracker.total_allocation_count,before)
}

// Without a cull_distance, an emitter that loops waits once all of it is a few
// pixels, farther the larger it is; not one whose reach is not known, that
// lights, that plays once or whose births come from a channel. A distance
// given is taken as it is, and a negative one is none.
@(test)
emitters_wait_by_themselves_where_nothing_of_them_shows :: proc(t:^testing.T) {
    puff:=effect.Particle_Info{lifetime=1,size=0.2,speed=0.2,scale=1}
    e:=emission_of(nil,&puff)
    small:=cull_distance_of(&e,1,true)
    testing.expect(t,small>=CULL_LEAST && small<1000)
    testing.expect_value(t,cull_distance_of(&e,1,false),f32(0))
    testing.expect(t,abs(cull_distance_of(&e,{1,4,1},true)-4*small)<1e-2*small)
    speck:=effect.Particle_Info{lifetime=0.1,size=0.01,scale=1}
    e=emission_of(nil,&speck)
    testing.expect_value(t,cull_distance_of(&e,1,true),CULL_LEAST)
    Case :: struct {name:string,change:proc(m:^effect.Particle_Info),distance:f32}
    for c in ([]Case{
        {"a distance",proc(m:^effect.Particle_Info) {m.cull_distance=12},12},
        {"no distance",proc(m:^effect.Particle_Info) {m.cull_distance= -1},0},
        {"a program",proc(m:^effect.Particle_Info) {m.program[0]='p'},0},
        {"a light",proc(m:^effect.Particle_Info) {m.light.intensity=10},0},
        {"a light layer",proc(m:^effect.Particle_Info) {m.render=.Light},0},
        {"a surface",proc(m:^effect.Particle_Info) {m.shape=.Surface},0},
        {"a mesh",proc(m:^effect.Particle_Info) {m.render=.Mesh},0},
        {"a sub effect",proc(m:^effect.Particle_Info) {m.trigger,m.sub_particle=.Death,{1,2}},0},
    }) {
        info:=puff
        c.change(&info)
        e=emission_of(nil,&info)
        testing.expectf(t,cull_distance_of(&e,1,true)==c.distance,"%s: %f",c.name,cull_distance_of(&e,1,true))
    }
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    f.sources.count=1
    at:=[3]f32{1e5,0,0}
    looping:=fixture_emitter(f,Particle_Emitter{active=true,loop=true},at)
    once:=fixture_emitter(f,Particle_Emitter{active=true},at)
    listening:=fixture_emitter(f,Particle_Emitter{active=true,loop=true},at)
    channel:Particle_Channel
    base.text_set(channel.name[:],"impacts")
    core.add(&f.listeners,listening,channel)
    fixture_settle(f)
    fixture_tick(f,TICK)
    testing.expect(t,clock_find(&f.clocks,looping).culled)
    testing.expect(t,!clock_find(&f.clocks,once).culled && !clock_find(&f.clocks,listening).culled)
}

// Bursts of the cycles a life spans are alive together where the effect loops.
@(test)
a_capacity_holds_the_bursts_of_every_cycle_alive :: proc(t:^testing.T) {
    info:=effect.Particle_Info{duration=0.5,lifetime=2}
    info.bursts[0]={count=100}
    e:=emission(info)
    clock:Emitter_Clock
    for _ in 0..<60*4 {emission_step(&clock,&e,true,true,{},1.0/60)}
    alive:=u32(0)
    for b in clock.births[:clock.birth_count] {if b.time>clock.time-2 {alive+=b.count}}
    testing.expect(t,alive>=400 && emitter_capacity(&info)>=alive)
    testing.expect(t,emitter_capacity(&info,false)>=100 && emitter_capacity(&info,false)<200)
}

// A resource bound to nothing is the entity of its name nearest around its
// emitter, if there is only one there.
@(test)
resources_without_a_binding_find_the_entity_of_their_name :: proc(t:^testing.T) {
    f,initialized:=emitters_fixture(t)
    if !initialized {return}
    make_child :: proc(f:^Emitters_Fixture,parent:core.Entity,name:string) -> core.Entity {
        e:=fixture_emitter(f,{})
        named:core.Name
        base.text_set(named.text[:],name)
        core.add(&f.names,e,named)
        if parent!=core.NONE {core.add(&f.parents,e,core.Parent{entity=parent})}
        return e
    }
    root:=make_child(f,core.NONE,"Root")
    far:=make_child(f,root,"Blade Tip")
    sword:=make_child(f,root,"Sword")
    emitter:=make_child(f,sword,"Blade Tip")
    near:=make_child(f,sword,"blade_tip")
    twin,other:=make_child(f,root,"Twin"),make_child(f,root,"twin")
    fixture_settle(f)
    core.hierarchy_settle(&f.hierarchy,&f.parents,&f.entities)
    find :: proc(f:^Emitters_Fixture,e:core.Entity,name:string) -> core.Entity {
        return resource_named(core.ref(&f.hierarchy),core.read(&f.names),e,base.name_hash(name))
    }
    testing.expect_value(t,find(f,emitter,"blade_tip"),near)
    testing.expect_value(t,find(f,twin,"blade_tip"),core.NONE)
    testing.expect_value(t,find(f,near,"root"),root)
    testing.expect_value(t,find(f,emitter,"twin"),core.NONE)
    testing.expect_value(t,find(f,emitter,"nothing"),core.NONE)
    testing.expect(t,far!=other)
    // One given wins over the one that would be found.
    core.edit(&f.worlds,near).transform.position={1,2,3}
    core.edit(&f.worlds,far).transform.position={4,5,6}
    shown:Emitter_Shown
    shown.needs.resources[0]={name=base.name_hash("blade_tip"),kind=.Transform}
    for given in ([2]core.Entity{core.NONE,far}) {
        em:Particle_Emitter
        if given!=core.NONE {testing.expect(t,binding_set(&em,"blade_tip",entity=given))}
        shown.resource_placed={}
        rows:=emitter_resources(&f.sync,&shown,&em,&Particle_Bindings{},emitter,nil,nil,core.read(&f.meshes),core.read(&f.worlds),{0,1},FRAME,nil,nil,&f.problems,core.ref(&f.hierarchy),core.read(&f.names))
        testing.expect_value(t,rows[1].kind,Resource_Kind.Transform)
        testing.expect_value(t,rows[1].transform[0,3],f32(1 if given==core.NONE else 4))
    }
}

// A pool whose size is left to the emitters grows to a power of two that holds
// what found no room, while the device takes it.
@(test)
a_pool_grows_for_the_emitter_that_found_no_room :: proc(t:^testing.T) {
    sync:=new(Particle_Sync)
    defer free(sync)
    defer particle_sync_free(sync)
    if !testing.expect(t,pool_make(&sync.pool,1024)) {return}
    spec:Emitter_Info
    first,shown:=Emitter_Desc{id=1,capacity=900,spec=&spec},Emitter_Shown{desc={id=2,capacity=3000,spec=&spec}}
    testing.expect(t,pool_put(&sync.pool,&first) && !pool_put(&sync.pool,&shown.desc))
    testing.expect(t,!pool_grow(sync,pool_data_bytes(2048),&shown) && sync.grown==0,"the device takes no larger one")
    testing.expect(t,pool_grow(sync,max(u64),&shown))
    testing.expect_value(t,sync.grown,u32(4096))
    testing.expect(t,pool_frame(&sync.pool,0,sync.grown,max(u64),false,true))
    testing.expect(t,pool_put(&sync.pool,&first) && pool_put(&sync.pool,&shown.desc))
    sync.pool.refused=8192
    testing.expect(t,!pool_grow(sync,max(u64),&shown),"a refused one is not asked again")
}
