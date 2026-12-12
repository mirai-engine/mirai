package terrain

import "base:intrinsics"
import "base:runtime"
import "core:fmt"
import "core:sync"
import "core:testing"
import "core:thread"
import "mirai:asset"
import "mirai:core"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"
import phys "plugins:physics/runtime"

// Holds the thread of a system with one in a wait that ends when the gate
// opens: what the terrain builds and reads in the background stays queued,
// and ends only where the main thread waits for something, in the order it
// was asked for last (jobs.wait, stalled), whatever the clock.
@(private="file")
Volume_Gate :: struct {js:^jobs.Job_System,entered:i32,release,counter:jobs.Counter}

@(private="file")
volume_gate_hold :: proc(gate:^Volume_Gate,worker:int) {
    intrinsics.atomic_add(&gate.entered,1)
    jobs.wait(gate.js,worker,&gate.release)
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
    gate:=Volume_Gate{js=&app.jobs,release={pending=1}}
    if run.held {
        jobs.run(&app.jobs,jobs.OWNER,.Background,volume_gate_hold,&gate,&gate.counter)
        for intrinsics.atomic_load(&gate.entered)<1 {thread.yield()}
    }
    worlds:[2]Terrain_Test_World
    defer for &world in worlds {terrain_test_world_free(&world)}
    for &world in worlds {if !terrain_test_world_init(t,&world) {return false}}
    w,kept:=&worlds[0],&worlds[1]
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    defer work_wait(&kept.data,nil)
    defer work_wait(&w.data,nil)
    defer if run.held {
        intrinsics.atomic_store(&gate.release.pending,0)
        intrinsics.atomic_add(&app.jobs.wake_epoch,1)
        sync.futex_broadcast(&app.jobs.wake_epoch)
        jobs.wait(&app.jobs,jobs.OWNER,&gate.counter)
    }
    w.settings={bodies=256,shapes=256,contacts=256,joints=1,characters=1,hulls=1,meshes=256,heightfields=256}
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
// it stands on a chunk in every tick.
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
            for tick in first {if tick.under_depth!=0 {coarse+=1}}
            testing.expectf(t,open==0,"%s: %d rays meet no ground in the first tick",run.name,open)
            testing.expectf(t,coarse==0,"%s: the runner stands on no chunk in %d ticks",run.name,coarse)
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
