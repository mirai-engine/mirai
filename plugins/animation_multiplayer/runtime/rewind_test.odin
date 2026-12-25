package animation_multiplayer

import "core:mem"
import "core:testing"
import "mirai:core"
import "mirai:std/base"
import anim "plugins:animation/runtime"
import multiplayer "plugins:multiplayer/runtime"

@(private)
@(test_world)
Zone_World :: struct {
    using world:Test_World,
    marked:core.Table(multiplayer.Rewind),
    parents:core.Table(core.Parent),
    worlds:core.Table(core.World_Transform),
    sets:core.Table(anim.Hit_Zone_Set),
    poses:core.Table(anim.Hit_Zone_Pose),
    jumps:core.Jumps,
}

@(test)
rays_follow_only_rewound_bones_and_never_cross_a_jump :: proc(t:^testing.T) {
    w:Zone_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    session:=multiplayer.Net_Session{mode=.Server,host_ready=true}
    session.host.history,session.desc.rewind_entities=3,2
    rewinds:multiplayer.Rewind_History
    defer multiplayer.rewind_history_free(&rewinds)
    history:Zone_History
    defer zone_history_free(&history)
    problems:core.Problems
    table:=base.Asset_Id{1,2}
    data:[1]anim.Hit_Zones
    data[0].zones[1]={shape=.Sphere,size={.25,0,0}}
    rows:=[1]core.Record_Row{{table=table,row=1}}
    index:=[1]u32{0}
    records:=core.Record_Set{size=size_of(anim.Hit_Zones),rows=rows[:],index=index[:],
        values=mem.slice_to_bytes(data[:])}
    rig,other:=core.create(&w.entities),core.create(&w.entities)
    for e in ([2]core.Entity{rig,other}) {
        core.add(&w.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
        core.add(&w.sets,e,anim.Hit_Zone_Set{zones={table,1}})
        core.add(&w.poses,e,anim.Hit_Zone_Pose{placed_bits=2})
    }
    core.add(&w.marked,rig,multiplayer.Rewind{})
    test_world_settle(&w)
    for i in 0..<4 {
        time:=core.Time{tick=u64(i+1),dt=1.0/60}
        if i==2 {core.jump(&w.jumps,rig,{rotation=1,scale=1})}
        multiplayer.rewind_mark(core.ref(&session),time,core.ref(&w.jumps),core.read(&w.marked),
            {},&rewinds,context.allocator,&problems)
        clear(&w.jumps.queue.items)
        multiplayer.rewind_record(time,core.read(&w.worlds),&rewinds)
        x:=f32(i) if i<3 else multiplayer.REWIND_TELEPORT+3
        core.edit(&w.poses,rig).placed[1]={{x,1,-5},1}
        zone_history_record(core.ref(&session),time,core.read(&w.poses),core.ref(&rewinds),
            {&records},&history,context.allocator,&problems,core.read(&w.marked),core.read(&w.parents))
    }
    for i in 0..<3 {
        past,ok:=zones_at(&history,rig,f64(i)+1.5)
        expected:=f32(.5) if i==0 else f32(i)
        testing.expect(t,ok && past.placed[1].position.x==expected)
    }
    _,found:=zones_at(&history,other,2)
    testing.expect(t,!found)
    hit,ok:=hit_zones_ray_at(core.ref(&history),core.read(&w.sets),core.read(&w.poses),
        rig,1.5,{.5,1,0},{0,0,-1},10)
    testing.expect(t,ok && hit.zone==1 && abs(hit.distance-4.75)<1e-5)
    _,met:=hit_zones_ray_at(core.ref(&history),core.read(&w.sets),core.read(&w.poses),
        rig,1,{.5,1,0},{0,0,-1},10)
    testing.expect(t,!met)
    _,thick:=hit_zones_ray_at(core.ref(&history),core.read(&w.sets),core.read(&w.poses),
        rig,1,{.5,1,0},{0,0,-1},10,.3)
    testing.expect(t,thick && problems.count==0)
    records.generation+=1
    _,changed:=hit_zones_ray_at(core.ref(&history),core.read(&w.sets),core.read(&w.poses),
        rig,1.5,{.5,1,0},{0,0,-1},10)
    testing.expect(t,!changed,"a reload cannot apply a different shape to an old placement")
}

// The rig of a modular character hangs from the entity with Rewind: its zones are remembered under
// it, a nested Rewind keeps its own, and more rigs than there is room for are a problem.
@(test)
the_zones_of_a_part_are_remembered_under_its_rewound_root :: proc(t:^testing.T) {
    w:Zone_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    session:=multiplayer.Net_Session{mode=.Server,host_ready=true}
    session.host.history,session.desc.rewind_entities=3,3
    rewinds:multiplayer.Rewind_History
    defer multiplayer.rewind_history_free(&rewinds)
    history:Zone_History
    defer zone_history_free(&history)
    problems:core.Problems
    root,body,head,nested,loose:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    core.add(&w.parents,body,core.Parent{entity=root})
    core.add(&w.parents,head,core.Parent{entity=body})
    core.add(&w.parents,nested,core.Parent{entity=root})
    for e in ([]core.Entity{root,nested}) {
        core.add(&w.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
        core.add(&w.marked,e,multiplayer.Rewind{})
    }
    for e in ([]core.Entity{body,head,nested,loose}) {core.add(&w.poses,e,anim.Hit_Zone_Pose{placed_bits=1})}
    test_world_settle(&w)
    step :: proc(w:^Zone_World,session:^multiplayer.Net_Session,tick:u64,rewinds:^multiplayer.Rewind_History,history:^Zone_History,problems:^core.Problems) {
        time:=core.Time{tick=tick,dt=1.0/60}
        multiplayer.rewind_mark(core.ref(session),time,core.ref(&w.jumps),core.read(&w.marked),{},rewinds,context.allocator,problems)
        multiplayer.rewind_record(time,core.read(&w.worlds),rewinds)
        for &pose in w.poses.values[:core.count(&w.poses)] {pose.placed[0]={{f32(tick),0,0},1}}
        zone_history_record(core.ref(session),time,core.read(&w.poses),core.ref(rewinds),{},history,
            context.allocator,problems,core.read(&w.marked),core.read(&w.parents))
    }
    for tick in u64(1)..=3 {step(&w,&session,tick,&rewinds,&history,&problems)}
    past,ok:=zones_at(&history,body,1.5)
    testing.expect(t,ok && past.root==root && past.placed[0].position.x==1.5)
    _,found:=zones_at(&history,loose,2)
    testing.expect(t,!found)
    under :: proc(history:^Zone_History,root:core.Entity) -> (rigs:[4]core.Entity) {
        at,count:=0,0
        for zones in zones_next(history,root,2.5,&at) {rigs[count]=zones.entity;count+=1}
        return
    }
    testing.expect_value(t,under(&history,root),[4]core.Entity{0=body,1=head})
    testing.expect_value(t,under(&history,nested),[4]core.Entity{0=nested})
    testing.expect_value(t,problems.count,0)
    more:=core.create(&w.entities)
    core.add(&w.parents,more,core.Parent{entity=root})
    core.add(&w.poses,more,anim.Hit_Zone_Pose{placed_bits=1})
    test_world_settle(&w)
    step(&w,&session,4,&rewinds,&history,&problems)
    testing.expect(t,core.problem_find(&problems,more,"animation.rewind")!=nil)
}
