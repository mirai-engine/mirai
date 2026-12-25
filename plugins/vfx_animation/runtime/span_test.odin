package vfx_animation

import "core:mem"
import "core:testing"
import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:std/base"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"
import vfx "plugins:vfx/runtime"

@(private)
@(test_world)
Span_World :: struct {
    using world:Test_World,
    worlds:core.Table(core.World_Transform),
    parents:core.Table(core.Parent),
    disabled:core.Table(core.Disabled),
    animations:core.Table(anim.Animation),
    emitters:core.Table(vfx.Particle_Emitter),
    overrides:core.Table(vfx.Particle_Override),
    listeners:core.Table(vfx.Particle_Channel),
    spans:core.Table(Particle_Animation_Span),
    hierarchy:core.Hierarchy,
    births:core.Births,
    clocks:vfx.Particle_Clocks,
    requests:vfx.Particle_Requests,
    events:anim.Animation_Events,
    span_state:Particle_Span_State,
}

@(private="file")
Span_Fixture :: struct {
    using w:Span_World,
    time:core.Time,
    births_cursor:u64,
    sync:vfx.Particle_Sync,
    channels:vfx.Particle_Channels,
    sources:scene.Simulation_Sources,
    problems:core.Problems,
}

@(private="file")
@(deferred_out=span_fixture_destroy)
span_fixture :: proc(t:^testing.T) -> (f:^Span_Fixture,ok:bool) {
    f=new(Span_Fixture)
    f.time={playing=true,dt=1.0/60}
    return f,test_world_init(t,&f.w)
}

@(private="file")
span_fixture_destroy :: proc(f:^Span_Fixture,ok:bool) {
    defer free(f)
    if !ok {return}
    vfx.particle_sync_free(&f.sync)
    vfx.particle_channels_free(&f.channels)
    test_world_destroy(&f.w)
}

@(private="file")
span_fixture_tick :: proc(f:^Span_Fixture,source:=core.NONE,kind:=anim.Animation_Event_Kind.Span_Begin,
    name:="",action:="",clip:="",
) {
    test_world_settle(&f.w)
    if source!=core.NONE {
        key :: proc(text:string) -> u64 {return base.name_hash(text) if text!="" else 0}
        append(&f.events.items,anim.Animation_Event{entity=source,kind=kind,
            name=key(name),action=key(action),clip=key(clip)})
    }
    time:=f.time
    f.time.seconds+=f64(time.dt)
    vfx_animation_spans(core.read(&f.spans),core.read(&f.emitters),core.read(&f.animations),
        core.read(&f.parents),core.ref(&f.entities),core.ref(&f.events),&f.span_state,&f.requests,time)
    births:=f.births
    core.events_read(&births.queue,&f.births_cursor)
    vfx.particles_tick(&f.emitters,&f.overrides,core.read(&f.worlds),core.ref(&f.hierarchy),
        core.commands_of(test_world_ref(&f.w)),&f.clocks,&f.sync,&f.channels,&f.requests,core.ref(&births),
        core.read(&f.listeners),nil,nil,nil,{},time,{dt=time.dt,alpha=1},nil,&f.problems,core.ref(&f.sources))
    core.events_age(&f.births.queue)
    clear(&f.events.items)
}

@(private="file")
make_span_config :: proc(span:string,end_marker:string="",action:string="",source:=core.NONE,restart:=false) -> (cfg:Particle_Animation_Span) {
    cfg.source=source
    cfg.restart_on_begin=restart
    base.text_set(cfg.span[:],span)
    base.text_set(cfg.end_marker[:],end_marker)
    base.text_set(cfg.action[:],action)
    return
}

@(private="file")
span_emitter :: proc(f:^Span_Fixture,e:core.Entity,cfg:Particle_Animation_Span) {
    core.add(&f.worlds,e,core.World_Transform{mm.TRANSFORM_IDENTITY,mm.TRANSFORM_IDENTITY})
    core.add(&f.emitters,e,vfx.Particle_Emitter{loop=true})
    core.add(&f.spans,e,cfg)
}

@(test)
animation_spans_follow_sources_markers_actions_and_clips :: proc(t:^testing.T) {
    Step :: struct {
        kind:anim.Animation_Event_Kind,
        name,action,clip:string,
        source:enum {First,Second,Reparent},
        active:bool,
    }
    Case :: struct {
        hierarchy:enum {Self,Child,Explicit},
        span,end_marker,action:string,
        restart:bool,
        steps:[]Step,
    }
    for c in ([]Case{
        {.Self,"trail","","",false,{
            {.Span_Begin,"other","slash","",.First,false},
            {.Span_Begin,"trail","slash","",.First,true},
            {.Span_End,"trail","slash","",.First,false},
        }},
        {.Explicit,"trail","","heavy",true,{
            {.Span_Begin,"trail","light","",.First,false},
            {.Span_Begin,"trail","heavy","",.First,true},
            {.Interrupted,"","light","",.First,true},
            {.Interrupted,"","heavy","",.First,false},
        }},
        {.Child,"trail","","",false,{
            {.Span_Begin,"trail","combo","",.First,true},
            {.Span_Begin,"trail","combo","",.First,true},
            {.Span_End,"trail","combo","",.First,true},
            {.Span_End,"trail","combo","",.First,false},
        }},
        {.Child,"on","off","",false,{
            {.Marker,"on","swing","",.First,true},
            {.Marker,"other","swing","",.First,true},
            {.Marker,"off","swing","",.First,false},
            {.Marker,"on","swing","",.First,true},
            {.Interrupted,"","","",.First,true},
            {.Ended,"","other","",.First,true},
            {.Interrupted,"","swing","",.First,false},
            {.Marker,"on","swing","",.First,true},
            {.Ended,"","swing","",.First,false},
            {.Marker,"on","","",.First,true},
            {.Ended,"","other","",.First,true},
            {.Ended,"","","",.First,false},
        }},
        {.Child,"on","off","",false,{
            {.Marker,"on","","walk",.First,true},
            {.Ended,"","","idle",.First,true},
            {.Interrupted,"","","run",.First,true},
            {.Ended,"","","walk",.First,false},
            {.Marker,"on","","walk",.First,true},
            {.Marker,"","","",.Reparent,false},
            {.Marker,"on","","walk",.First,false},
            {.Marker,"on","","walk",.Second,true},
            {.Marker,"off","","walk",.Second,false},
        }},
    }) {
        f,ok:=span_fixture(t)
        if !ok {return}
        first:=core.create(&f.entities)
        core.add(&f.animations,first,anim.ANIMATION_DEFAULT)
        emitter,source,explicit:=first,first,core.NONE
        if c.hierarchy!=.Self {emitter=core.create(&f.entities)}
        if c.hierarchy==.Child {core.add(&f.parents,emitter,core.Parent{entity=first})}
        if c.hierarchy==.Explicit {explicit=first}
        span_emitter(f,emitter,make_span_config(c.span,c.end_marker,c.action,explicit,c.restart))
        for step,i in c.steps {
            if step.source==.Reparent {
                source=core.create(&f.entities)
                core.add(&f.animations,source,anim.ANIMATION_DEFAULT)
                core.edit(&f.parents,emitter).entity=source
                span_fixture_tick(f)
            } else {
                from:=source if step.source==.Second else first
                span_fixture_tick(f,from,step.kind,step.name,step.action,step.clip)
            }
            em,has:=core.get(&f.emitters,emitter)
            testing.expectf(t,has && em.active==step.active,"%v step %d %v",c.hierarchy,i,step)
            entry:=core.entity_map_get(&f.span_state.entries,emitter)
            testing.expectf(t,entry!=nil && entry.resolved==source,"source at %v step %d",c.hierarchy,i)
        }
        if c.restart {
            status,found:=vfx.status(&f.clocks,core.at(&f.emitters,0),emitter)
            testing.expect(t,found && status.generation>0)
        }
    }
}

@(test)
animation_span_handles_destruction_removal_and_zero_stable_allocations :: proc(t:^testing.T) {
    f,ok:=span_fixture(t)
    if !ok {return}
    rig:=core.create(&f.entities)
    core.add(&f.animations,rig,anim.ANIMATION_DEFAULT)
    emitter:=core.create(&f.entities)
    span_emitter(f,emitter,make_span_config("trail",source=rig))
    span_fixture_tick(f,rig,.Span_Begin,"trail")
    testing.expect(t,core.at(&f.emitters,0).active)
    core.destroy(&f.entities,rig)
    span_fixture_tick(f)
    testing.expect(t,!core.at(&f.emitters,0).active,"destroying the source stops its emitter")

    rig=core.create(&f.entities)
    core.add(&f.animations,rig,anim.ANIMATION_DEFAULT)
    core.edit(&f.spans,emitter).source=rig
    span_fixture_tick(f,rig,.Span_Begin,"trail")
    testing.expect(t,core.at(&f.emitters,0).active)
    core.remove(&f.spans,emitter)
    span_fixture_tick(f)
    testing.expect(t,!core.at(&f.emitters,0).active,"removing a span stops its emitter")
    testing.expect_value(t,len(f.span_state.entries.values),0)

    core.add(&f.spans,emitter,make_span_config("trail",source=rig))
    span_fixture_tick(f)
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    {
        context.allocator=mem.tracking_allocator(&tracker)
        for _ in 0..<4 {
            span_fixture_tick(f,rig,.Span_Begin,"trail")
            span_fixture_tick(f,rig,.Span_End,"trail")
        }
    }
    testing.expect_value(t,tracker.total_allocation_count,i64(0))

    span_fixture_tick(f,rig,.Span_Begin,"trail","slash")
    copied,ready:=span_fixture(t)
    if !ready {return}
    testing.expect(t,test_world_copy(&copied.w,&f.w))
    copied.time=f.time
    span_fixture_tick(copied,rig,.Span_End,"trail","slash")
    testing.expect(t,!core.at(&copied.emitters,0).active && core.at(&f.emitters,0).active)
    core.destroy(&f.entities,emitter)
    span_fixture_tick(f)
    testing.expect_value(t,len(f.span_state.entries.values),0)
    testing.expect_value(t,f.problems.count,0)
}
