package game

import "base:runtime"
import "core:fmt"
import "core:log"
import "core:mem"
import "core:testing"
import "core:time"
import "mirai:core"
import anim "plugins:animation/runtime"
import lib "mirai:std/anim"
import "mirai:std/base"
import mm "mirai:std/math"

when #config(MIRAI_BENCH,false) {
@(private="file")
grounding_bench_fixture :: proc(f:^Grounding_Fixture,t:^testing.T,bones,legs:int,mode:anim.Grounding_Mode) -> bool {
    grounding_fixture_init(f,t,.12 if legs==2 else f32(0))
    if legs==8 {grounding_spider_step_fixture(f,t);anim.playing_pose(&f.state,.Local)[0].position={-.8,-.05,0}}
    count:=len(f.state.parents)
    parents:[26]i32;targets:[26]u64;poses:[26]mm.Transform
    order,inverse:[26]int
    copy(parents[:],f.state.parents[:]);copy(targets[:],f.state.targets[:]);copy(poses[:],anim.playing_pose(&f.state,.Local)[:])
    order[0],order[1]=0,1
    for leg in 0..<legs {for joint in 0..<3 {order[2+joint*legs+leg]=2+leg*3+joint}}
    for old,i in order[:count] {inverse[old]=i}
    for old,i in order[:count] {
        parent:=parents[old]
        f.state.parents[i]=i32(inverse[parent]) if parent>=0 else -1
        f.state.targets[i]=targets[old]
        f.state.rest[i],anim.playing_pose(&f.state,.Local)[i]=poses[old],poses[old]
    }
    for bone in count..<bones {
        parent:=(bone-count)%count
        pose:=mm.Transform{{.013,f32(bone%3)*.009,-.007},mm.quat_axis_angle({0,1,0},f32(bone%5)*.03),{1.01,.97,1.02}}
        grounding_append(&f.state.parents,i32(parent));grounding_append(&f.state.targets,base.name_hash(fmt.tprintf("detail.%d",bone)))
        grounding_append(&f.state.rest,pose);grounding_state_resize(f,len(f.state.rest));anim.playing_pose(&f.state,.Local)[len(f.state.rest)-1]=pose;anim.playing_pose(&f.state,.World)[len(f.state.rest)-1]=pose
    }
    core.edit(&f.configs,f.rig).mode=mode
    lib.pose_hierarchy_prepare(f.state.parents,f.state.links) or_return
    return lib.pose_world(f.state.parents[:],anim.playing_pose(&f.state,.Local)[:],anim.playing_pose(&f.state,.World)[:])
}

@(private="file")
grounding_bench_pose_hash :: proc(pose:[]mm.Transform) -> u64 {
    result:u64=0
    for transform in pose {
        for value in transform.position {result=base.hash_combine(result,u64(transmute(u32)value))}
        for value in ([4]f32{transform.rotation.x,transform.rotation.y,transform.rotation.z,transform.rotation.w}) {result=base.hash_combine(result,u64(transmute(u32)value))}
        for value in transform.scale {result=base.hash_combine(result,u64(transmute(u32)value))}
    }
    return result
}

@(test)
bench_grounding_pose_recomposition_scaling :: proc(t:^testing.T) {
    REPEATS :: 4096
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator);defer mem.tracking_allocator_destroy(&track)
    outer:=context;context.allocator=mem.tracking_allocator(&track)
    defer context=outer
    for bones in ([3]int{8,64,256}) {
        for legs in ([2]int{2,8}) {
            if bones<2+legs*3 {continue}
            for mode in ([2]anim.Grounding_Mode{.Animated,.Procedural}) {
                if legs==8 && mode==.Animated {continue}
                f:Grounding_Fixture
                if !testing.expect(t,grounding_bench_fixture(&f,t,bones,legs,mode)) {grounding_fixture_free(&f);return}
                defer grounding_fixture_free(&f)
                source_local,source_world:[256]mm.Transform
                copy(source_local[:],anim.playing_pose(&f.state,.Local)[:]);copy(source_world[:],anim.playing_pose(&f.state,.World)[:])
                inputs:=grounding_fixture_inputs(&f)
                config,_:=core.get(&f.configs,f.state.entity)
                for _ in 0..<32 {
                    copy(anim.playing_pose(&f.state,.Local)[:],source_local[:bones]);copy(anim.playing_pose(&f.state,.World)[:],source_world[:bones])
                    if !testing.expect(t,anim.grounding_apply(&f.state,&f.cache,&config,inputs,1.0/60)) {return}
                }
                copy(anim.playing_pose(&f.state,.Local)[:],source_local[:bones]);copy(anim.playing_pose(&f.state,.World)[:],source_world[:bones])
                if !testing.expect(t,anim.grounding_apply(&f.state,&f.cache,&config,inputs,0)) {return}
                expected_local:=grounding_bench_pose_hash(anim.playing_pose(&f.state,.Local)[:])
                expected_world:=grounding_bench_pose_hash(anim.playing_pose(&f.state,.World)[:])
                allocations:=track.total_allocation_count
                best:=max(time.Duration);stable:=true;sink:f32
                saved:=context;context.allocator=runtime.nil_allocator();context.temp_allocator=runtime.nil_allocator()
                for _ in 0..<5 {
                    start:=time.tick_now()
                    for _ in 0..<REPEATS {
                        copy(anim.playing_pose(&f.state,.Local)[:],source_local[:bones]);copy(anim.playing_pose(&f.state,.World)[:],source_world[:bones])
                        stable &&=anim.grounding_apply(&f.state,&f.cache,&config,inputs,0)
                        sink+=anim.playing_pose(&f.state,.World)[bones-1].position.y
                    }
                    best=min(best,time.tick_since(start))
                }
                context=saved
                testing.expect(t,stable && f.problems.count==0)
                testing.expect_value(t,track.total_allocation_count,allocations)
                testing.expect_value(t,grounding_bench_pose_hash(anim.playing_pose(&f.state,.Local)[:]),expected_local)
                testing.expect_value(t,grounding_bench_pose_hash(anim.playing_pose(&f.state,.World)[:]),expected_world)
                log.infof("grounding: %d bones / %d legs / %v: %.2f ns/tick, local=%x world=%x check=%v",bones,legs,mode,f64(time.duration_nanoseconds(best))/REPEATS,expected_local,expected_world,sink)
            }
        }
    }
}

// The rays of a walk, each compared with those before it in its tick.
@(private="file")
Bench_Rays :: struct {
    query:core.World_Query,
    now:[256][8]f32,
    count,asked,again:int,
}

@(private="file")
bench_rays_probe :: proc(user:rawptr,origin,direction:[3]f32,length,radius:f32,ignore:core.Entity,mask:u32) -> (core.World_Hit,bool) {
    r:=(^Bench_Rays)(user)
    ray:=[8]f32{origin.x,origin.y,origin.z,direction.x,direction.y,direction.z,length,radius}
    for other in r.now[:min(r.count,len(r.now))] {if other==ray {r.again+=1;break}}
    if r.count<len(r.now) {r.now[r.count]=ray}
    r.count+=1
    r.asked+=1
    return r.query.probe(r.query.user,origin,direction,length,radius,ignore,mask)
}

// Eight legs over the step and back, or against a wall no leg clears: what the feet ask of the physics and what a
// tick costs.
@(test)
bench_grounding_over_obstacles :: proc(t:^testing.T) {
    TICKS :: 480
    Case :: struct {name:string,mode:anim.Grounding_Mode,wall:bool}
    for c in ([]Case{{"over the step",.Procedural,false},{"through a wall",.Procedural,true},{"animated over the step",.Animated,false}}) {
        f:Grounding_Fixture
        grounding_fixture_init(&f,t,0)
        defer grounding_fixture_free(&f)
        grounding_spider_step_fixture(&f,t)
        core.edit(&f.configs,f.rig).mode=c.mode
        if c.wall {grounding_box(&f.physics,t,{.65,.5,0},{.025,.5,.85})}
        config,_:=core.get(&f.configs,f.rig)
        plain:=grounding_fixture_inputs(&f)
        rays:=Bench_Rays{query=plain.ground}
        counted:=plain
        counted.ground={
            user=&rays,probe=bench_rays_probe,
            support=proc(user:rawptr,id:u64) -> (mm.Transform,bool) {q:=(^Bench_Rays)(user).query;return q.support(q.user,id)},
            solid=proc(user:rawptr,e:core.Entity) -> bool {q:=(^Bench_Rays)(user).query;return q.solid(q.user,e)},
        }
        best:=max(time.Duration)
        hash:u64
        for pass in 0..<6 {
            f.cache={}
            spent:time.Duration
            hash=0
            for tick in 0..<TICKS {
                x:=f32(tick<TICKS/2?tick:TICKS-tick)*.7/60-.6
                copy(anim.playing_pose(&f.state,.Local)[:],f.state.rest[:])
                anim.playing_pose(&f.state,.Local)[0]={{x,-.05,0},mm.quat_axis_angle({0,1,0},mm.PI*.5 if tick<TICKS/2 else -mm.PI*.5),{1,1,1}}
                lib.pose_world(f.state.parents[:],anim.playing_pose(&f.state,.Local)[:],anim.playing_pose(&f.state,.World)[:])
                rays.count=0
                inputs:=counted if pass==0 else plain
                start:=time.tick_now()
                testing.expect(t,anim.grounding_apply(&f.state,&f.cache,&config,inputs,1.0/60))
                spent+=time.tick_since(start)
                hash=base.hash_combine(hash,grounding_bench_pose_hash(anim.playing_pose(&f.state,.World)[:]))
                hash=base.hash_combine(hash,u64(f.cache.record.blocked))
            }
            if pass>0 {best=min(best,spent)}
        }
        log.infof("grounding, 8 legs %s: %.2f us/tick, %.1f rays a tick, %.2f of them asked again, hash %016x",
            c.name,time.duration_microseconds(best)/TICKS,f64(rays.asked)/TICKS,f64(rays.again)/TICKS,hash)
        testing.expect_value(t,f.problems.count,0)
    }
}
}
