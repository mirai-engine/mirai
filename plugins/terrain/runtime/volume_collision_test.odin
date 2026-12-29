package terrain

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:testing"
import "core:thread"
import "mirai:asset"
import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"
import phys "plugins:physics/runtime"

// Holds the thread of a system with one in a wait that ends when the gate
// opens: what the terrain builds and reads in the background stays queued,
// and ends only where the main thread waits for something, in the order it
// was asked for last (jobs.wait, stalled), whatever the clock.
@(private)
Work_Gate :: struct {js:^jobs.Job_System,entered:i32,release,counter:jobs.Counter}

@(private)
work_gate_close :: proc(gate:^Work_Gate,js:^jobs.Job_System) {
    gate^={js=js,release={pending=1}}
    hold :: proc(gate:^Work_Gate,worker:int) {
        intrinsics.atomic_add(&gate.entered,1)
        jobs.wait(gate.js,worker,&gate.release)
    }
    jobs.run(js,jobs.OWNER,.Background,hold,gate,&gate.counter)
    for intrinsics.atomic_load(&gate.entered)<1 {thread.yield()}
}

@(private)
work_gate_open :: proc(gate:^Work_Gate) {
    if gate.js==nil {return}
    intrinsics.atomic_store(&gate.release.pending,0)
    intrinsics.atomic_add(&gate.js.wake_epoch,1)
    sync.futex_broadcast(&gate.js.wake_epoch)
    jobs.wait(gate.js,jobs.OWNER,&gate.counter)
    gate^={}
}

// One way of looking at a world and of running its jobs: the simulation is
// the same in all of them.
@(private="file")
Volume_Run :: struct {
    name:string,
    resident:f32, // Terrain_Settings.resident_distance
    threads:int,
    held:bool,    // the background jobs end only once the run did
    view:int,     // 0: follows the body the seat drives; 1: stays far from it, over the dig; 2: none, no viewport
    frames:bool,  // a call of the frame phase after each tick
    back:bool,    // the World goes back to VOLUME_BACK once it played every tick, and plays from it again
}

@(private="file") VOLUME_TICKS :: 260
@(private="file") VOLUME_RAYS :: 9
// After the third body is made and before the dig: playing from it again digs again.
@(private="file") VOLUME_BACK :: 60

// What a tick left for the simulation to read.
@(private="file")
Volume_Tick :: struct {
    state:u64,                 // phys.state_hash
    cover:u64,                 // of the nodes that collide, by depth and place
    colliders:int,
    under:core.Entity,         // what collides under the runner
    under_depth:int,
    rays:[VOLUME_RAYS*VOLUME_RAYS]f32, // the height each ray meets; NaN where it meets none
    runner,dropped,sleeper:[3]f32,
}

@(private="file")
volume_scene_source :: proc(t:^testing.T,root:string,id:base.Asset_Id) {
    source:Source;testing.expect(t,source_make(&source,.Volume,{129,33,129},1,16));defer source_destroy(&source)
    // Ground that is not flat: a mound and a pit by every 16 m.
    for gz:=-56;gz<=56;gz+=16 {for gx:=-56;gx<=56;gx+=16 {
        testing.expect(t,source_edit(&source,{kind=.Add,center={f32(gx)+3,-1.5,f32(gz)+5},radius=4,amount=1}).changed)
        testing.expect(t,source_edit(&source,{kind=.Carve,center={f32(gx)-5,0.5,f32(gz)-3},radius=3,amount=1}).changed)
    }}
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
}

@(private="file")
volume_scene_body :: proc(w:^Terrain_Test_World,at:[3]f32) -> core.Entity {
    e:=core.create(&w.entities)
    core.add(&w.transforms,e,core.Transform{position=at,rotation=1,scale={1,1,1}})
    core.add(&w.worlds,e,core.World_Transform{transform={position=at,rotation=1,scale=1}})
    core.add(&w.rigids,e,phys.RIGID_BODY_DYNAMIC)
    core.add(&w.colliders,e,phys.collider_sphere(0.5))
    return e
}

// The simulation of a scene over a Volume, tick by tick: a body the seat
// drives crosses the terrain fast and comes back, another stands where a dig
// opens the ground under it, a third is made later far from the first, and
// rays fall all over it.
@(private="file")
volume_scene_run :: proc(t:^testing.T,root:string,id:base.Asset_Id,run:Volume_Run,out:[]Volume_Tick) -> bool {
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    if run.threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=run.threads,allocator=runtime.heap_allocator()}))}
    defer if run.threads>0 {jobs.system_destroy(&app.jobs)}
    gate:Work_Gate
    if run.held {work_gate_close(&gate,&app.jobs)}
    worlds:[2]Terrain_Test_World
    defer for &world in worlds {terrain_test_world_free(&world)}
    for &world in worlds {if !terrain_test_world_init(t,&world) {return false}}
    w,kept:=&worlds[0],&worlds[1]
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    defer work_wait(&kept.data)
    defer work_wait(&w.data)
    defer work_gate_open(&gate)
    w.settings={bodies=256,shapes=256,contacts=256,joints=1,characters=1,hulls=1,volumes=256,heightfields=256}
    owner:=core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.terrains,owner,Terrain{source=id,solid=true})
    near,far:=[3]f32{-40,1.5,-40},[3]f32{40,1.5,40}
    dig_at:=[3]f32{24,0,-24}
    runner:=volume_scene_body(w,near)
    sleeper:=volume_scene_body(w,dig_at+{0,1.5,0})
    dropped:=core.NONE
    test_world_settle(&w.w)
    settings:=Terrain_Settings{resident_distance=run.resident}
    speed:=f32(40)
    for again in 0..<(run.back?2:1) {
    // What the resident holds is of the ticks after: the rows of the World that came back decide.
    if again==1 && !testing.expect(t,test_world_copy(&w.w,&kept.w)) {return false}
    for k in (again==1?VOLUME_BACK:0)..<len(out) {
        if run.back && again==0 && k==VOLUME_BACK && !testing.expect(t,test_world_copy(&kept.w,&w.w)) {return false}
        time:=core.Time{playing=true,tick=u64(k),dt=1.0/60}
        at,_:=core.get(&w.transforms,runner)
        // The seat drives the runner: it is a source of the simulation, and of what streams.
        w.simulation.items[0],w.simulation.count={at.position,at.position,0},1
        w.streaming.items[0],w.streaming.count={at.position,at.position,0},1
        view:=core.View{}
        if run.view<2 {
            view=core.VIEW_DEFAULT
            view.size={1280,720}
            view.position=run.view==0?at.position+{0,4,6}:dig_at+{0,12,0}
            // The view is a source of what streams while it draws, never of the simulation.
            w.streaming.items[1],w.streaming.count={view.position,view.position,0},2
        }
        w.streaming.revision+=1
        if k==40 {
            dropped=volume_scene_body(w,{43,8,-50})
            test_world_settle(&w.w)
        }
        if k==70 {dig(&w.terrain_requests,{kind=.Carve,center=dig_at,radius=5,amount=1},owner)}
        // Across and back, whatever it meets on the way.
        if k>0 {
            to:=k<len(out)/2?far:near
            way:=to.xz-at.position.xz
            length:=max(abs(way.x),abs(way.y))
            motion,_:=core.get(&w.bodies,runner)
            linear:=motion.linear
            if length>1 {
                way/=length
                linear.x,linear.z=way.x*speed*0.7071,way.y*speed*0.7071
            } else {linear.x,linear.z=0,0}
            // It stays on the ground it runs over.
            linear.y=min(linear.y,1)
            phys.set_velocity(&w.requests,runner,linear,motion.angular)
        }
        app.stats.frames+=1
        test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,settings,time,{phase=.Fixed},view,meshes=&w.collision_meshes)
        test_world_settle(&w.w)
        terrain_test_physics(w,&app,time)
        test_world_settle(&w.w)
        for e in ([3]core.Entity{runner,sleeper,dropped}) {
            if e==core.NONE {continue}
            placed,_:=core.get(&w.transforms,e)
            core.edit(&w.worlds,e).transform.position=placed.position
        }
        if run.frames {
            test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,settings,time,{phase=.Frame},view,meshes=&w.collision_meshes)
            test_world_settle(&w.w)
        }
        // What the simulation reads now.
        tick:=&out[k]
        tick^={state=phys.state_hash({&w.state})}
        for e,i in ([3]core.Entity{runner,sleeper,dropped}) {
            if e==core.NONE {continue}
            placed,_:=core.get(&w.transforms,e)
            switch i {
            case 0: tick.runner=placed.position
            case 1: tick.sleeper=placed.position
            case 2: tick.dropped=placed.position
            }
        }
        entry:=data_find(&w.data,id)
        q:=quad_of(&entry.source)
        for row in 0..<core.count(&w.colliders) {
            e:=core.entity_at(&w.colliders,row)
            index:=-1
            if piece,is_piece:=core.get(&w.chunks,e);is_piece {
                span:=1<<uint(piece.depth)
                index=quad_index3(&q,int(piece.depth),{int(piece.coord.x)/span,int(piece.coord.y)/span,int(piece.coord.z)/span})
            } else if ground,is_ground:=core.get(&w.grounds,e);is_ground {
                index=int(ground.node)
            }
            if index<0 {continue}
            tick.cover+=base.hash_mix(u64(index),0x9e3779b97f4a7c15)
            tick.colliders+=1
        }
        nan:=transmute(f32)u32(0x7fc00000)
        for j in 0..<VOLUME_RAYS {for i in 0..<VOLUME_RAYS {
            origin:=[3]f32{-56+14*f32(i)+0.37,30,-56+14*f32(j)+0.61}
            hit,ok:=phys.raycast({&w.state},origin,{0,-1,0},100)
            tick.rays[j*VOLUME_RAYS+i]=ok && piece_depth(w,hit)>=0?hit.point.y:nan
        }}
        tick.under_depth=-1
        if hit,ok:=phys.raycast({&w.state},tick.runner,{0,-1,0},100,runner);ok {
            tick.under,tick.under_depth=hit.entity,piece_depth(w,hit)
        }
    }
    }
    return testing.expect_value(t,w.problems.count,0)
}

// A Volume collides the same whoever looks at it, whatever the threads,
// whenever the jobs that build what it shows end, and when the World goes
// back to a tick and plays it again: the bodies, the rays and the nodes
// that collide are those of the first run in every tick. From
// the first one every ray over it meets ground, and the body that runs over
// it stands on a tile in every tick.
@(test)
a_volume_collides_the_same_whatever_shows_it_and_whenever_its_jobs_end :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{341,342}
    volume_scene_source(t,root,id)
    runs:=[?]Volume_Run{
        {"streamed, no thread, the view on the body",30,0,false,0,true,false},
        {"streamed, no thread, the view far over the dig",30,0,false,1,true,false},
        {"streamed, no thread, no view and no frame",30,0,false,2,false,false},
        {"streamed, 1 thread, background jobs held",30,1,true,0,true,false},
        {"streamed, 3 threads, the view on the body",30,3,false,0,true,false},
        {"streamed, 3 threads, the world goes back",30,3,false,0,true,true},
        {"whole, no thread, the view on the body",0,0,false,0,true,false},
        {"whole, no thread, the view far over the dig",0,0,false,1,true,false},
        {"whole, no thread, no view and no frame",0,0,false,2,false,false},
        {"whole, 1 thread, background jobs held",0,1,true,0,true,false},
        {"whole, no thread, the world goes back",0,0,false,0,true,true},
    }
    first:=make([]Volume_Tick,VOLUME_TICKS);defer delete(first)
    ticks:=make([]Volume_Tick,VOLUME_TICKS);defer delete(ticks)
    for run,r in runs {
        reference:=r==0 || run.resident!=runs[r-1].resident
        if !volume_scene_run(t,root,id,run,reference?first:ticks) {return}
        if reference {
            open,coarse:=0,0
            for y in first[0].rays {if y!=y {open+=1}}
            for tick in first {if tick.under_depth!=2 {coarse+=1}}
            testing.expectf(t,open==0,"%s: %d rays meet no ground in the first tick",run.name,open)
            testing.expectf(t,coarse==0,"%s: the runner stands on no tile in %d ticks",run.name,coarse)
            continue
        }
        state,cover,entity,ray_tick:=-1,-1,-1,-1
        covers,entities,depths:=0,0,0
        ray,runner:=f32(0),f32(0)
        for tick,k in ticks {
            base_tick:=first[k]
            if tick.state!=base_tick.state && state<0 {state=k}
            if tick.cover!=base_tick.cover {
                covers+=1
                if cover<0 {cover=k}
            }
            if tick.under!=base_tick.under {
                entities+=1
                if entity<0 {entity=k}
            }
            if tick.under_depth!=base_tick.under_depth {depths+=1}
            for y,i in tick.rays {
                other:=base_tick.rays[i]
                d:=y==y && other==other?abs(y-other):(y==y)!=(other==other)?f32(100):0
                if d>ray {ray,ray_tick=d,k}
            }
            for axis in 0..<3 {runner=max(runner,abs(tick.runner[axis]-base_tick.runner[axis]))}
        }
        testing.expectf(t,state<0,"%s: the simulation is another from tick %d; the runner by up to %.3f m, its ground at another depth in %d ticks",run.name,state,runner,depths)
        testing.expectf(t,covers==0,"%s: other nodes collide in %d ticks, from tick %d",run.name,covers,cover)
        testing.expectf(t,entities==0,"%s: another entity collides under the runner in %d ticks, from tick %d",run.name,entities,entity)
        testing.expectf(t,ray==0,"%s: a ray meets the ground %.3f m away at tick %d",run.name,ray,ray_tick)
    }
}

// A Volume of a section that is loaded and off fills in turns, and what the
// bodies of the section will stand on is refined before they are on. The
// tick that turns it on waits for nothing if there was time, and otherwise
// for what its bodies stand on alone: the rest goes on in turns, the same
// whatever the threads. A World that opens with it on has it all at once.
@(test)
a_volume_of_a_section_that_is_off_is_ready_to_collide_once_it_is_on :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{343,344}
    volume_scene_source(t,root,id)
    for held in ([3]int{0,6,160}) {
        covers:[2]u64
        for threads,run in ([2]int{0,3}) {
            assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
            app:=host.App{assets=&assets,allocator=context.allocator}
            if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads,allocator=runtime.heap_allocator()}))}
            defer if threads>0 {jobs.system_destroy(&app.jobs)}
            w:Terrain_Test_World
            if !terrain_test_world_init(t,&w) {return}
            defer terrain_test_world_free(&w)
            resident:Terrain_Resident;defer terrain_resident_free(&resident)
            w.settings={bodies=256,shapes=256,contacts=256,joints=1,characters=1,hulls=1,volumes=256,heightfields=256}
            section,terrain:=core.create(&w.entities),core.create(&w.entities)
            core.add(&w.transforms,section,core.TRANSFORM_IDENTITY)
            core.add(&w.references,section,scene.Scene_Reference{scene={1,2},loaded={1,2},held=held>0})
            core.add(&w.transforms,terrain,core.TRANSFORM_IDENTITY)
            core.add(&w.parents,terrain,core.Parent{entity=section})
            core.add(&w.terrains,terrain,Terrain{source=id,solid=true})
            crate:=volume_scene_body(&w,{40,2,40})
            core.add(&w.parents,crate,core.Parent{entity=section})
            test_world_settle(&w.w)
            if held>0 {
                core.add(&w.disabled,crate,core.Disabled{})
                test_world_settle(&w.w)
            }
            w.simulation.items[0],w.simulation.count={{-150,2,0},{-150,2,0},0},1
            settings:=Terrain_Settings{resident_distance=30}
            for tick in 1..=held {
                terrain_test_tick(&w,&resident,&app,{playing=true,tick=u64(tick),dt=1.0/60},settings=settings)
                if tick==1 {testing.expect(t,core.count(&w.rigids)==0 && len(resident.resting)==1 && resident.resting[0]=={40,2,40},"the crate is off")}
                if tick<GROUND_TURN {
                    testing.expect(t,core.count(&w.grounds)==0 && resident.stats.fixed.waited==0,"off, it takes its turn")
                    if threads>0 {testing.expect(t,work_busy(&w.data),"and is built ahead of it")}
                }
                work_wait(&w.data)
            }
            waited,exact:=resident.stats.fixed.waited,resident.stats.fixed.exact
            if held>0 {
                core.edit(&w.references,section).held=false
                core.remove(&w.disabled,crate)
                test_world_settle(&w.w)
            }
            terrain_test_tick(&w,&resident,&app,{playing=true,tick=u64(held)+1,dt=1.0/60},settings=settings)
            if held==160 {testing.expect_value(t,[2]u64{resident.stats.fixed.waited,resident.stats.fixed.exact},[2]u64{waited,exact})}
            hit,ok:=phys.raycast({&w.state},{40,1.4,40},{0,-1,0},100,crate)
            testing.expect(t,ok && piece_depth(&w,hit)==2,"the crate stands on a tile in its first tick")
            if held==6 {for tick in held+2..=160 {terrain_test_tick(&w,&resident,&app,{playing=true,tick=u64(tick),dt=1.0/60},settings=settings)}}
            for j in 0..<VOLUME_RAYS {for i in 0..<VOLUME_RAYS {
                at:=[3]f32{-56+14*f32(i)+0.37,30,-56+14*f32(j)+0.61}
                _,ok:=phys.raycast({&w.state},at,{0,-1,0},100)
                testing.expectf(t,ok,"%d ticks off, %d threads: no ground at %v",held,threads,at)
            }}
            for ground in w.grounds.values {covers[run]+=base.hash_mix(u64(ground.node),0x9e3779b97f4a7c15)}
            for &p in core.problems_list(&w.problems) {testing.expectf(t,false,"%s",core.problem_text(&p))}
        }
        testing.expect_value(t,covers[1],covers[0])
    }
}

// A diver crosses two Volumes side by side faster than it swims. What comes
// within the collision distance was built ahead, on both sides of the seam: with
// workers that keep up, no tick after the first half second waits for a job. When the jobs end
// decides nothing: the nodes that collide and the ground every ray meets are
// those of a world without workers in every tick.
@(test)
what_comes_within_the_collision_distance_was_built_ahead_and_no_tick_waits :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{345,346}
    volume_scene_source(t,root,id)
    TICKS :: 360
    Seen :: struct {cover:u64,rays:[7]f32}
    seen:[2][TICKS]Seen
    for threads,run in ([2]int{0,3}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=2048}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads,allocator=runtime.heap_allocator()}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer work_wait(&w.data)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        w.settings={bodies=16,shapes=512,contacts=16,joints=1,characters=1,hulls=1,volumes=512,heightfields=16}
        for x in ([2]f32{0,128}) {
            e:=core.create(&w.entities)
            place:=core.TRANSFORM_IDENTITY
            place.position.x=x
            core.add(&w.transforms,e,place)
            core.add(&w.worlds,e,core.World_Transform{transform={position=place.position,rotation=1,scale=1}})
            core.add(&w.terrains,e,Terrain{source=id,solid=true})
        }
        test_world_settle(&w.w)
        settings:=Terrain_Settings{resident_distance=48,collision_distance=24}
        SPEED :: f32(30)
        opened:u64
        ahead:=0
        for tick in 0..<TICKS {
            at:=[3]f32{-50+SPEED*f32(tick)/60,2,3}
            w.simulation.items[0],w.simulation.count={at,at+{SPEED,0,0},0},1
            terrain_test_tick(&w,&resident,&app,{playing=true,tick=u64(tick),dt=1.0/60},settings=settings)
            // The workers keep up with the ticks.
            for slot in w.data.work {if slot.kind!=.None {work_await(&w.data,w.data.jobs,&slot.counter)}}
            if tick==30 {opened=resident.stats.fixed.waited}
            ahead=max(ahead,tiles_ahead(&w.data))
            s:=&seen[run][tick]
            for ground in w.grounds.values[:core.count(&w.grounds)] {s.cover+=base.hash_u64(u64(ground.node)<<40~u64(ground.owner))}
            for &ray,k in s.rays {
                hit,ok:=phys.raycast({&w.state},{at.x-18+6*f32(k)+0.37,30,at.z+0.61},{0,-1,0},100)
                ray=ok?hit.point.y:1000
            }
            testing.expectf(t,seen[0][tick]==s^,"%d threads, tick %d: %v, without them %v",threads,tick,s^,seen[0][tick])
        }
        if threads>0 {testing.expectf(t,resident.stats.fixed.waited==opened && ahead>0,"%d ticks waited for a job, %d tiles were built ahead",resident.stats.fixed.waited-opened,ahead)}
        testing.expect(t,seen[run][0].cover!=seen[run][TICKS-1].cover && seen[run][TICKS-1].cover!=0)
        for &p in core.problems_list(&w.problems) {testing.expectf(t,false,"%s",core.problem_text(&p))}
    }
}

// A player crosses a Volume while two beasts far from it cross others, and a Volume loads beside
// the one under it. What a source or any body reaches next was built ahead, what a terrain that comes
// changes along the side goes in its turns, and nothing far holds the tick: with workers that keep up
// no tick after the first half second waits for a job, each stands on ground in every tick, and the World is that of
// one without workers.
@(test)
no_tick_waits_for_the_ground_while_bodies_move_and_a_terrain_loads_beside :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{347,348}
    volume_scene_source(t,root,id)
    TICKS :: 300
    LOADS :: 121
    seen:[2][TICKS]u64
    for threads,run in ([2]int{0,3}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=2048}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads,allocator=runtime.heap_allocator()}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer work_wait(&w.data)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        w.settings={bodies=16,shapes=1024,contacts=64,joints=1,characters=1,hulls=1,volumes=1024,heightfields=16}
        volume :: proc(w:^Terrain_Test_World,id:base.Asset_Id,x:f32) {
            e:=core.create(&w.entities)
            place:=core.TRANSFORM_IDENTITY
            place.position.x=x
            core.add(&w.transforms,e,place)
            core.add(&w.worlds,e,core.World_Transform{transform={position=place.position,rotation=1,scale=1}})
            core.add(&w.terrains,e,Terrain{source=id,solid=true})
        }
        for x in ([2]f32{0,1000}) {volume(&w,id,x)}
        beasts:=[2]core.Entity{volume_scene_body(&w,{950,4,-40}),volume_scene_body(&w,{1050,4,40})}
        test_world_settle(&w.w)
        for e in beasts {core.edit(&w.rigids,e).type=.Kinematic}
        settings:=Terrain_Settings{resident_distance=48,collision_distance=24}
        opened:u64
        for tick in 0..<TICKS {
            way:=f32(tick)/60
            at:=[3]f32{-40+15*way,2,3}
            w.simulation.items[0],w.simulation.count={at,at+{15,0,0},0},1
            for e,i in beasts {
                p:=[3]f32{i==0?950+15*way:1050-15*way,4,i==0?-40:40}
                phys.move_kinematic(&w.requests,e,p)
                core.edit(&w.worlds,e).transform.position=p
            }
            if tick==LOADS {
                volume(&w,id,128)
                test_world_settle(&w.w)
            }
            terrain_test_tick(&w,&resident,&app,{playing=true,tick=u64(tick),dt=1.0/60},settings=settings)
            // The workers keep up with the ticks.
            for slot in w.data.work {if slot.kind!=.None {work_await(&w.data,w.data.jobs,&slot.counter)}}
            testing.expect(t,tiles_ahead(&w.data)<=VOLUME_AHEAD_JOBS)
            if tick<=30 {opened=resident.stats.fixed.waited}
            if threads>0 {testing.expectf(t,resident.stats.fixed.waited==opened,"tick %d waited for %d jobs",tick,resident.stats.fixed.waited-opened)}
            s:=&seen[run][tick]
            s^=phys.state_hash({&w.state})
            for ground in w.grounds.values[:core.count(&w.grounds)] {s^+=base.hash_u64(u64(ground.node)<<40~u64(ground.owner))}
            for p in ([3][3]f32{at,core.edit(&w.worlds,beasts[0]).transform.position,core.edit(&w.worlds,beasts[1]).transform.position}) {
                _,ok:=phys.raycast({&w.state},{p.x,3,p.z},{0,-1,0},100)
                testing.expectf(t,ok,"%d threads, tick %d: no ground at %v",threads,tick,p)
            }
            testing.expectf(t,seen[0][tick]==s^,"%d threads, tick %d: another World than without them",threads,tick)
        }
        for &p in core.problems_list(&w.problems) {testing.expectf(t,false,"%s",core.problem_text(&p))}
    }
}

// Bodies jump over several Volumes at once, to more tiles than there are slots, while some slots hold
// what was built ahead of them. A tick run again finds other slots free, takes the tiles in other
// batches, and still makes their entities in the order of the straight run.
@(test)
a_rollback_makes_the_tiles_of_a_jump_in_the_order_of_the_straight_run :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{351,352}
    volume_scene_source(t,root,id)
    VOLUMES :: 8
    TICKS :: 3
    JUMP :: 1
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    testing.expect(t,jobs.system_init(&app.jobs,{threads=1,allocator=runtime.heap_allocator()}))
    defer jobs.system_destroy(&app.jobs)
    w,stage:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    if !terrain_test_world_init(t,&stage) {return}
    defer terrain_test_world_free(&stage)
    defer work_wait(&stage.data)
    defer work_wait(&w.data)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    w.settings={bodies=16,shapes=512,contacts=16,joints=1,characters=1,hulls=1,volumes=512,heightfields=16}
    ref:=test_world_ref(&w.w)
    history:core.Prediction_History
    if !testing.expect(t,core.prediction_init(&history,ref.info,TICKS)) {return}
    defer core.prediction_destroy(&history)
    bodies:[VOLUMES]core.Entity
    for &body,i in bodies {
        e:=core.create(&w.entities)
        place:=core.TRANSFORM_IDENTITY
        place.position.x=1000*f32(i)
        core.add(&w.transforms,e,place)
        core.add(&w.worlds,e,core.World_Transform{transform={position=place.position,rotation=1,scale=1}})
        core.add(&w.terrains,e,Terrain{source=id,solid=true})
        body=volume_scene_body(&w,{})
    }
    test_world_settle(&w.w)
    hashes:[TICKS]u64
    for again in 0..=TICKS {
        from:=again==0?0:again-1
        if again>0 && !testing.expect(t,core.prediction_restore(&history,from,ref,&stage.w)) {return}
        for tick in from..<TICKS {
            if again==0 {
                core.revisions_moved(w.storage_revisions[:])
                if !testing.expect(t,core.prediction_save(&history,tick,ref)) {return}
                if tick==JUMP {
                    for slot in w.data.work {if slot.kind!=.None {work_await(&w.data,w.data.jobs,&slot.counter)}}
                    testing.expect(t,tiles_ahead(&w.data)>0 && core.count(&w.grounds)==0,"tiles are built ahead of the jump")
                }
            }
            // Beside its Volume, where the tiles will be needed soon; then over it, each nearer to other tiles.
            for body,i in bodies {
                core.edit(&w.worlds,body).transform.position={1000*f32(i)+(tick<JUMP?-104:4+3*f32(i)),2,7-2*f32(i)}
            }
            test_step(&w.terrain,core.commands_of(ref),&resident,&app,&w.problems,{resident_distance=48,collision_distance=24},
                {playing=true,dt=1.0/60,resimulating=again>0,tick=u64(tick)+1},meshes=&w.collision_meshes)
            test_world_settle(&w.w)
            hash:=core.world_state_hash(&w.w,ref.info)
            if again==0 {hashes[tick]=hash} else {testing.expectf(t,hash==hashes[tick],"back to tick %d: tick %d differs",from,tick)}
        }
        testing.expectf(t,core.count(&w.grounds)>GROUND_SLOTS,"%d tiles collide",core.count(&w.grounds))
    }
    testing.expect_value(t,w.problems.count,0)
}

// What the simulation is about to touch collides in the call that finds it there; what is only within
// reach waits for its turn, also for a diver over open water in a World where nothing collides yet: that
// its tiles hold nothing is known since it opened. A dig is in its call wherever it is.
@(test)
a_tile_within_reach_waits_for_its_turn_and_one_about_to_be_touched_does_not :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{349,350}
    {
        // Ground under -80 m, of tiles of 64.
        source:Source;testing.expect(t,source_make(&source,.Volume,{65,257,65},1,32));defer source_destroy(&source)
        for z in 0..<65 {for y in 0..<257 {for x in 0..<65 {source_set(&source,{x,y,z},clamp(f32(y)-48,-4,4))}}}
        source.revision=1
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
    }
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=64}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
    core.add(&w.worlds,owner,core.World_Transform{transform={rotation=1,scale=1}})
    core.add(&w.terrains,owner,Terrain{source=id,solid=true})
    test_world_settle(&w.w)
    // The tile of the ground is from -128 to -64 m.
    Step :: struct {name:string,tick:u64,y:f32,colliders:int}
    for step in ([]Step{
        {"it opens over open water",1,100,0},{"the ground comes within reach",2,-40,0},{"it is not its turn",3,-40,0},
        {"its turn",4,-40,1},{"it goes",5,100,0},{"a jump to it",6,-60,1},
    }) {
        at:=[3]f32{0,step.y,0}
        w.simulation.items[0],w.simulation.count={at,at,0},1
        terrain_test_tick(&w,&resident,&app,{playing=true,tick=step.tick,dt=1.0/60},settings={collision_distance=32})
        testing.expectf(t,core.count(&w.grounds)==step.colliders,"%s: %d colliders",step.name,core.count(&w.grounds))
    }
    field:=w.collider_fields.values[0].mesh
    dig(&w.terrain_requests,{kind=.Carve,center={0,-80,0},radius=6,amount=1},owner)
    w.simulation.items[0]={{0,-40,0},{0,-40,0},0}
    terrain_test_tick(&w,&resident,&app,{playing=true,tick=7,dt=1.0/60},settings={collision_distance=32})
    hit,ok:=phys.raycast({&w.state},{0.3,0,0.2},{0,-1,0},200)
    testing.expectf(t,ok && abs(hit.point.y+86)<0.3 && w.collider_fields.values[0].mesh!=field,"the dig: %v",hit)
    testing.expect_value(t,w.problems.count,0)
}

// A copy of a source for a region reads there what the source reads, held
// pages and uniform parts alike, and holds the slabs over it alone.
@(test)
a_copy_of_a_region_reads_as_its_source_and_holds_no_more :: proc(t:^testing.T) {
    s:Source;testing.expect(t,source_make(&s,.Volume,{257,129,257},1,32));defer source_destroy(&s)
    for x:=-120;x<=120;x+=20 {testing.expect(t,source_edit(&s,{kind=.Add,center={f32(x),0,f32(x)},radius=9,amount=1}).changed)}
    held:=len(s.field.pages)
    for region in ([][2][3]int{{{0,40,0},{20,80,20}},{{120,50,118},{170,70,150}},{{200,0,0},{256,30,40}}}) {
        part:Source;defer source_destroy(&part)
        if !testing.expect(t,source_clone(&part,&s,region=region)) {return}
        differ:=0
        for z in region[0].z..=region[1].z {for y in region[0].y..=region[1].y {for x in region[0].x..=region[1].x {
            p:=[3]int{x,y,z}
            differ+=int(grid_value(&part.field,p)!=grid_value(&s.field,p) || grid_value(&part.weights,p)!=grid_value(&s.weights,p))
        }}}
        testing.expectf(t,differ==0 && len(part.field.pages)<=8*SLAB_PAGES && len(part.field.pages)<held,"%v: %d samples differ, %d pages of %d",region,differ,len(part.field.pages),held)
    }
}
