package behavior

import "core:fmt"
import "core:log"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:core"
import "mirai:std/base"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

when #config(MIRAI_BENCH,false) {
// Sight of a crowd whose agents turn and wander among walls. The hash covers the
// memories, the turns and the events of every tick.
@(test)
bench_sight_of_a_crowd :: proc(t:^testing.T) {
    TICKS :: 180
    Case :: struct {label:string,observers,targets:int,area,sight,angle:f32,rays:i32,teams:int}
    cases:=[]Case{
        {"spread",500,500,200,20,1.0472,256,1},
        {"spread",1000,1000,200,20,1.0472,256,1},
        {"dense",500,500,60,20,1.0472,256,1},
        {"dense",1000,1000,60,20,1.0472,256,1},
        {"narrow cones",1000,1000,120,40,0.05,4096,1},
        {"two teams, enough rays",1000,1000,200,20,1.0472,16384,2},
        {"all in reach",1000,1000,20,40,1.0472,256,1},
    }
    for c in cases {
        tracker:mem.Tracking_Allocator
        mem.tracking_allocator_init(&tracker,context.allocator)
        defer mem.tracking_allocator_destroy(&tracker)
        context.allocator=mem.tracking_allocator(&tracker)
        f:Behavior_World
        if !test_world_init(t,&f) {return}
        defer test_world_destroy(&f)
        sight:Sight
        defer sight_free(&sight)
        problems:core.Problems
        f.settings=BEHAVIOR_SETTINGS_DEFAULT
        f.settings.rays=c.rays
        if !testing.expect(t,phys.test_state_make(&f.physics)) {return}
        defer phys.physics_state_free(&f.physics)
        rng:=mm.rng_make(7)
        half:=c.area/2
        collision:=phys.COLLISION_SETTINGS_DEFAULT
        for i in 0..<16 {
            wall:=core.create(&f.entities)
            at:=mm.Vec3{mm.random_range(&rng,-half,half),1.5,mm.random_range(&rng,-half,half)}
            body,_:=phys.owned_body_create(&f.physics,{1,wall,0},at,1)
            phys.owned_shape_create(&f.physics,&collision,body,{collider=phys.collider_box({3 if i&1==0 else 0.2,2,0.2 if i&1==0 else 3}),rotation=1})
        }
        for i in 0..<max(c.observers,c.targets) {
            e:=core.create(&f.entities)
            at:=mm.Vec3{mm.random_range(&rng,-half,half),0,mm.random_range(&rng,-half,half)}
            turned:=mm.quat_axis_angle({0,1,0},mm.random_range(&rng,-3,3))
            core.add(&f.worlds,e,core.World_Transform{transform={position=at,rotation=turned,scale=1}})
            team:=i%c.teams
            if i<c.observers {
                watch:=PERCEIVER_DEFAULT
                watch.sight,watch.angle=c.sight,c.angle
                if c.teams>1 {watch.notices=Teams(1<<uint(1-team))}
                core.add(&f.perceivers,e,watch)
            }
            if i<c.targets {core.add(&f.perceivables,e,Perceivable{team=Team(team)})}
        }
        test_world_settle(&f)
        now:=core.Time{dt=1.0/60,playing=true}
        spent:=make([]f64,TICKS,context.temp_allocator)
        hash,stable:=u64(0),i64(0)
        for tick in 1..=TICKS {
            now.tick=u64(tick)
            now.seconds=f64(tick)/60
            for &w,i in f.worlds.values {
                w.rotation=bench_turn(w.rotation,0.02 if i&1==0 else -0.03)
                w.position.x+=0.02 if i&2==0 else -0.02
            }
            if tick%16==0 {noise(&f.noises,{position={0,0,0},loudness=15})}
            before:=tracker.total_allocation_count
            start:=time.tick_now()
            perception_update(core.read(&f.perceivers),&f.perceptions,core.read(&f.perceivables),core.read(&f.worlds),
                core.ref(&f.settings),&f.turns,&sight,&f.noises,&f.events,core.ref(&f.physics),core.read(&f.fars),
                core.ref(&f.entities),now,&problems,{})
            spent[tick-1]=time.duration_microseconds(time.tick_since(start))
            if tick>TICKS/2 {stable+=tracker.total_allocation_count-before}
            test_world_settle(&f)
            hash=base.hash_combine(hash,u64(f.turns.next)<<32|u64(f.turns.remembering))
            for &p in f.perceptions.values {
                hash=base.hash_combine(hash,u64(p.next)<<32|u64(p.memory.count)<<16~u64(p.memory.replaced))
                for o in p.memory.items[:p.memory.count] {
                    for v in ([6]u64{o.subject,u64(transmute(u32)o.position.x),u64(transmute(u32)o.position.z),
                        u64(transmute(u8)o.senses)<<32|u64(transmute(u32)o.confidence),o.first,o.last}) {hash=base.hash_combine(hash,v)}
                }
            }
            for event in f.events.items {
                hash=base.hash_combine(base.hash_combine(hash,u64(event.perceiver)),u64(event.subject)<<2|u64(event.kind)<<1|u64(event.sense))
            }
            core.events_age(&f.events.queue)
        }
        slice.sort(spent)
        log.infof("%s",fmt.tprintf("sight, %s, %d x %d: median %.1f us, p95 %.1f us, stable allocations %d, hash %016x",
            c.label,c.observers,c.targets,spent[TICKS/2],spent[TICKS*95/100],stable,hash))
        testing.expect_value(t,problems.count,0)
    }
}

@(private="file")
bench_turn :: proc(rotation:mm.Quat,by:f32) -> mm.Quat {return mm.quat_axis_angle({0,1,0},by)*rotation}
}
