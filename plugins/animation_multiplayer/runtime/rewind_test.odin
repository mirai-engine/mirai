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
            {&records},&history,context.allocator,&problems)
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
