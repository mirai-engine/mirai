package terrain

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import scene "mirai:engine/scene"
import phys "plugins:physics/runtime"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"

// Ground with relief between the points of the coarse grid: what collides
// from it is off by more than the tests allow of every sample.
@(private="file")
cover_height :: proc "contextless" (x,z:int) -> f32 {return math.sin(f32(x)*0.37)*2+math.cos(f32(z)*0.23)*3+f32((x*7+z*13)%5)*0.1}

@(private="file")
cover_source :: proc(t:^testing.T,root:string,samples,cells:int,id:base.Asset_Id,height:proc "contextless" (x,z:int) -> f32,name:="source") {
    source:Source;testing.expect(t,source_make(&source,.Heightfield,{samples,1,samples},1,cells));defer source_destroy(&source)
    for z in 0..<samples {for x in 0..<samples {testing.expect(t,source_set(&source,{x,0,z},height(x,z)))}}
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/%s.terrain",root,name),id,&types),asset.Error.None)
}

@(private="file")
cover_owner :: proc(w:^Terrain_Test_World,id:base.Asset_Id,at:=[3]f32{}) -> core.Entity {
    owner:=core.create(&w.entities)
    placed:=core.TRANSFORM_IDENTITY
    placed.position=at
    core.add(&w.transforms,owner,placed)
    core.add(&w.worlds,owner,core.World_Transform{transform={position=at,rotation=placed.rotation,scale=placed.scale}})
    core.add(&w.terrains,owner,Terrain{source=id,solid=true})
    test_world_settle(&w.w)
    return owner
}

// A body something else moves: where it is in the World is what the terrain reads.
@(private="file")
cover_body :: proc(w:^Terrain_Test_World,at:[3]f32) -> core.Entity {
    body:=core.create(&w.entities)
    placed:=core.TRANSFORM_IDENTITY
    placed.position=at
    core.add(&w.transforms,body,placed)
    core.add(&w.worlds,body,core.World_Transform{transform={position=at,rotation=placed.rotation,scale=placed.scale}})
    core.add(&w.rigids,body,phys.RIGID_BODY_KINEMATIC)
    return body
}

// Where the bodies of a crossing are at a tick, in halves of the side of the
// terrain from its centre; y in metres over the ground there.
@(private="file")
Cover_Path :: struct {
    name:string,
    bodies:int,
    ticks:int,
    at:proc "contextless" (tick,ticks,body:int) -> [3]f32,
    interior:bool, // the bodies ride something that moves: their own Transform stays where it was
}

@(private="file")
cover_paths :: proc() -> [6]Cover_Path {
    return {
        // A fast vehicle over the corners where four chunks meet.
        {name="diagonal",bodies=1,ticks=90,at=proc "contextless" (tick,ticks,body:int) -> [3]f32 {
            along:=-0.9+1.8*f32(tick)/f32(ticks)
            return {along,1,along}
        }},
        // Down onto a border between chunks from far above it.
        {name="from above",bodies=1,ticks=60,at=proc "contextless" (tick,ticks,body:int) -> [3]f32 {
            return {0,max(600*(1-f32(tick)/f32(ticks-20)),1),0.5}
        }},
        // From one corner to the other and back, at once.
        {name="teleport",bodies=1,ticks=56,at=proc "contextless" (tick,ticks,body:int) -> [3]f32 {
            return (tick/7)%2==0?{-0.8,1,-0.8}:{0.8,1,0.7}
        }},
        // Two that stood together and part.
        {name="two apart",bodies=2,ticks=80,at=proc "contextless" (tick,ticks,body:int) -> [3]f32 {
            along:=0.85*f32(tick)/f32(ticks)
            return body==0?{-along,1,-along*0.5}:{along,1,along}
        }},
        // Out and back over the same ground.
        {name="return",bodies=1,ticks=120,at=proc "contextless" (tick,ticks,body:int) -> [3]f32 {
            half:=ticks/2
            along:=-0.8+1.6*f32(tick<half?tick:ticks-tick)/f32(half)
            return {along,1,-along*0.6}
        }},
        // Inside something that moves: its own Transform never changes.
        {name="interior",bodies=1,ticks=70,interior=true,at=proc "contextless" (tick,ticks,body:int) -> [3]f32 {
            along:=-0.7+1.4*f32(tick)/f32(ticks)
            return {along,1,0.3}
        }},
    }
}

// What a tick left to collide with: which heights each node took, and where
// rays from above over the whole terrain end, the handles of the colliders
// and the state of the simulation.
@(private="file")
cover_digest :: proc(t:^testing.T,w:^Terrain_Test_World,resident:^Terrain_Resident,side:f32,name:string,tick:int) -> u64 {
    h:=phys.state_hash({&w.state})
    for &source in resident.sources {
        for ground in test_rows(&source.grounds) {h=base.hash_mix(base.hash_mix(h,u64(ground.entity)),u64(ground.exact?1:0))}
    }
    for j in 0..<9 {
        for i in 0..<9 {
            at:=[3]f32{(f32(i)/8-0.5)*side*0.98,900,(f32(j)/8-0.5)*side*0.98}
            hit,ok:=phys.raycast({&w.state},at,{0,-1,0},2000)
            // No hole in what collides, near or far, in any tick.
            testing.expectf(t,ok && piece_depth(w,hit)>=0,"%s, tick %d: nothing under (%v, %v)",name,tick,at.x,at.z)
            h=base.hash_mix(h,u64(transmute(u32)hit.point.y))
        }
    }
    return h
}

@(private="file")
Cover_Case :: struct {
    name:string,
    samples,cells:int,
    settings:Terrain_Settings,
    streamed:bool, // each body is a source it streams around
}

// Bodies that cross a Heightfield stand, in every tick, on every sample of
// the ground under them: over corners of chunks at speed, coming down from
// above, teleported, parting, returning, and carried inside something that
// moves; nothing far from them is ever without ground. What collides in each
// tick is the same whatever the threads, and the same again when the World
// goes back to a tick and plays it once more: no job, and nothing its
// resident shows, decides it. A terrain that streams does it around each of
// its sources, and lets go of all it took.
@(test)
bodies_that_cross_a_heightfield_stand_on_every_sample_whatever_the_threads_and_when_the_world_goes_back :: proc(t:^testing.T) {
    cases:=[2]Cover_Case{
        {name="whole",samples=129,cells=16},
        {name="streamed",samples=257,cells=32,settings={resident_distance=70},streamed=true},
    }
    paths:=cover_paths()
    for c,k in cases {
        root:=base.test_folder(t,fmt.tprintf("terrain-cover-%d",k))
        id:=base.Asset_Id{341,u64(342+k)}
        cover_source(t,root,c.samples,c.cells,id,cover_height)
        side:=f32(c.samples-1)
        for path in paths {
            Run :: [128]u64
            runs:[2]Run
            for threads,r in ([2]int{0,3}) {
                assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
                app:=host.App{assets=&assets,allocator=context.allocator}
                if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads,allocator=runtime.heap_allocator()}))}
                defer if threads>0 {jobs.system_destroy(&app.jobs)}
                worlds:[2]Terrain_Test_World
                defer for &world in worlds {terrain_test_world_free(&world)}
                for &world in worlds {if !terrain_test_world_init(t,&world) {return}}
                w,kept:=&worlds[0],&worlds[1]
                defer work_wait(&w.data)
                defer work_wait(&kept.data)
                resident:Terrain_Resident;defer terrain_resident_free(&resident)
                owner:=cover_owner(w,id)
                bodies:[2]core.Entity
                for b in 0..<path.bodies {bodies[b]=cover_body(w,path.at(0,path.ticks,b)*{side/2,1,side/2})}
                test_world_settle(&w.w)
                view:=core.VIEW_DEFAULT
                view.size={64,64}
                generated:=assets.stats.generated
                // One tick of the crossing: the bodies where the path has them, the terrain, the physics.
                step :: proc(t:^testing.T,w:^Terrain_Test_World,resident:^Terrain_Resident,app:^host.App,c:Cover_Case,path:Cover_Path,bodies:[2]core.Entity,view:core.View,side:f32,tick,threads:int) -> u64 {
                    view:=view
                    for b in 0..<path.bodies {
                        at:=path.at(tick,path.ticks,b)*{side/2,1,side/2}
                        x,z:=int(math.round(at.x+side/2)),int(math.round(at.z+side/2))
                        at.y+=cover_height(x,z)
                        if !path.interior {phys.move_kinematic(&w.requests,bodies[b],at)}
                        core.edit(&w.worlds,bodies[b]).transform.position=at
                        if b==0 {view.position=at+{0,3,0}}
                    }
                    test_world_settle(&w.w)
                    if c.streamed {
                        for b in 0..<path.bodies {
                            at,_:=core.get(&w.worlds,bodies[b])
                            w.streaming.items[b]={at.position,at.position,0}
                            w.simulation.items[b]=w.streaming.items[b]
                        }
                        w.streaming.count,w.simulation.count=path.bodies,path.bodies
                        w.streaming.revision+=1
                    }
                    terrain_test_tick(w,resident,app,core.Time{playing=true,dt=1.0/60,tick=u64(tick)},view,c.settings)
                    for b in 0..<path.bodies {
                        at:=path.at(tick,path.ticks,b)*{side/2,1,side/2}
                        x,z:=int(math.round(at.x+side/2)),int(math.round(at.z+side/2))
                        // Far above it nothing of the body needs the ground yet.
                        if at.y>f32(c.cells)/2 {continue}
                        hit,ok:=phys.raycast({&w.state},{f32(x)-side/2,900,f32(z)-side/2},{0,-1,0},2000)
                        testing.expectf(t,ok && piece_depth(w,hit)==0 && abs(hit.point.y-cover_height(x,z))<0.02,
                            "%s, %s, %d threads, tick %d: body %d over sample (%d, %d) at %v stands on %v (depth %d)",c.name,path.name,threads,tick,b,x,z,cover_height(x,z),hit.point.y,ok?piece_depth(w,hit):-1)
                    }
                    testing.expect_value(t,core.count(&w.grounds),core.count(&w.collider_fields))
                    return cover_digest(t,w,resident,side,path.name,tick)
                }
                back:=path.ticks/3
                for tick in 0..<path.ticks {
                    if tick==back {testing.expect(t,test_world_copy(&kept.w,&w.w))}
                    runs[r][tick]=step(t,w,&resident,&app,c,path,bodies,view,side,tick,threads)
                }
                if !testing.expect_value(t,len(resident.sources),1) {return}
                // The World goes back to a tick it played, and plays from it again.
                testing.expect(t,test_world_copy(&w.w,&kept.w))
                for tick in back..<path.ticks {
                    again:=step(t,w,&resident,&app,c,path,bodies,view,side,tick,threads)
                    if !testing.expectf(t,again==runs[r][tick],"%s, %s, %d threads: tick %d played again leaves other ground",c.name,path.name,threads,tick) {break}
                }
                // Release the last snapshot too. Its geometry survives until then.
                terrain_ground_free(&kept.terrain_ground)
                core.remove(&w.terrains,owner);test_world_settle(&w.w)
                terrain_test_tick(w,&resident,&app,core.Time{playing=true,dt=1.0/60,tick=u64(path.ticks)},view,c.settings)
                testing.expect_value(t,core.count(&w.grounds),0)
                testing.expectf(t,assets.stats.generated==generated,"%s, %s: %d generated assets stay after the terrain went",c.name,path.name,assets.stats.generated-generated)
            }
            for tick in 0..<path.ticks {
                if !testing.expectf(t,runs[0][tick]==runs[1][tick],"%s, %s: tick %d leaves other ground with threads than without",c.name,path.name,tick) {break}
            }
        }
    }
}

// A plateau that stands between the points of the coarse grid, as the cliff
// of a real terrain does: a cube set on it rests on it from the first tick,
// whatever the threads and whatever the terrain shows meanwhile.
@(test)
a_cube_on_a_plateau_the_coarse_grid_misses_rests_on_it_from_the_first_tick :: proc(t:^testing.T) {
    plateau :: proc "contextless" (x,z:int) -> f32 {return x>=65 && x<=71 && z>=65 && z<=71?4:0}
    root:=base.test_folder(t,"terrain-plateau")
    id:=base.Asset_Id{343,344}
    cover_source(t,root,257,32,id,plateau)
    heights:[2][180]f32
    contacts:[2][180]int
    for threads,r in ([2]int{0,2}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads,allocator=runtime.heap_allocator()}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer work_wait(&w.data)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        cover_owner(&w,id)
        at:=[3]f32{68-128,4.518,68-128}
        cube:=core.create(&w.entities)
        placed:=core.TRANSFORM_IDENTITY
        placed.position=at
        core.add(&w.transforms,cube,placed)
        core.add(&w.worlds,cube,core.World_Transform{transform={position=at,rotation=placed.rotation,scale=placed.scale}})
        core.add(&w.rigids,cube,phys.RIGID_BODY_DYNAMIC)
        core.add(&w.colliders,cube,phys.collider_box({0.5,0.5,0.5}))
        test_world_settle(&w.w)
        view:=core.VIEW_DEFAULT
        view.position,view.size=at+{6,3,6},{64,64}
        if r==0 {view.size={}}
        for tick in 0..<len(heights[r]) {
            terrain_test_tick(&w,&resident,&app,core.Time{playing=true,dt=1.0/60,tick=u64(tick)},view)
            if tick==0 {
                // The coarse grid has no point on the plateau: the ground it would give is 4 m under the cube.
                entry:=data_find(&w.data,id)
                if !testing.expect(t,entry!=nil) {return}
                testing.expect(t,coarse_height_between(&entry.source,68,68)<0.5,"the coarse grid sees the plateau")
                hit,ok:=phys.raycast({&w.state},at+{0,20,0},{0,-1,0},ignore=cube)
                testing.expectf(t,ok && abs(hit.point.y-4)<1e-3,"%d threads: the plateau collides in the first tick: %v",threads,hit.point)
            }
            position:=core.get(&w.transforms,cube) or_else core.TRANSFORM_IDENTITY
            heights[r][tick]=position.position.y
            info,_:=phys.body_info({&w.state},phys.body_of({&w.state},cube))
            contacts[r][tick]=int(info.contacts)
            if !testing.expectf(t,position.position.y>4.45,"%d threads, tick %d: the cube sank to %v",threads,tick,position.position.y) {break}
        }
        testing.expectf(t,abs(heights[r][len(heights[r])-1]-4.5)<0.02,"%d threads: the cube rests at %v",threads,heights[r][len(heights[r])-1])
    }
    testing.expect(t,contacts[0]==contacts[1] && contacts[0]!={},"the same contacts support the cube")
    testing.expect(t,heights[0]==heights[1],"the cube falls the same with threads as without")
}

// Once every chunk of a Heightfield holds its samples, a body that crosses
// it costs nothing more: no fixed call allocates, reads ground or writes what
// collides.
@(test)
crossing_a_heightfield_that_settled_allocates_and_reads_nothing :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain-cover-stable")
    id:=base.Asset_Id{345,346}
    cover_source(t,root,129,16,id,cover_height)
    counter:=Terrain_Test_Allocator{owner=runtime.heap_allocator()}
    context.allocator={terrain_test_allocator,&counter}
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    cover_owner(&w,id)
    body:=cover_body(&w,{-60,2,-60})
    test_world_settle(&w.w)
    view:=core.VIEW_DEFAULT
    view.position,view.size={-60,5,-60},{64,64}
    playing:=core.Time{playing=true,dt=1.0/60}
    for _ in 0..<64*GROUND_TURN+16 {
        playing.tick+=1
        terrain_test_tick(&w,&resident,&app,playing,view)
        if grounds_settled(&w,&resident) && !work_busy(&w.data) && len(resident.sources[0].pending)==0 {break}
    }
    if !testing.expect(t,grounds_settled(&w,&resident),"every chunk took its samples") {return}
    // What moves the body made its room: what is counted from here is the terrain and the physics.
    for k in 0..<4 {
        at:=[3]f32{-60+f32(k%2)*0.01,2,-60}
        phys.move_kinematic(&w.requests,body,at)
        core.edit(&w.worlds,body).transform.position=at
        test_world_settle(&w.w)
        playing.tick+=1
        terrain_test_tick(&w,&resident,&app,playing,view)
    }
    calls,fixed,generated:=counter.requests,resident.stats.fixed,assets.stats.generated
    for tick in 0..<100 {
        at:=[3]f32{-60+f32(tick)*1.2,2,-60+f32(tick)*1.2}
        phys.move_kinematic(&w.requests,body,at)
        core.edit(&w.worlds,body).transform.position=at
        test_world_settle(&w.w)
        playing.tick+=1
        terrain_test_tick(&w,&resident,&app,playing,view)
        if !testing.expectf(t,counter.requests==calls,"tick %d of the crossing allocated %d times",tick,counter.requests-calls) {break}
    }
    testing.expect_value(t,counter.requests,calls)
    testing.expect_value(t,assets.stats.generated,generated)
    after:=resident.stats.fixed
    testing.expect_value(t,[3]u64{after.exact,after.coarse,after.colliders},[3]u64{fixed.exact,fixed.coarse,fixed.colliders})
    testing.expect_value(t,after.waited,fixed.waited)
    testing.expect_value(t,w.problems.count,0)
}

// A hole cut under a body that sleeps on a Heightfield: the tick of the edit
// takes the ground from under it, and it falls; one that sleeps far from
// there goes on sleeping.
@(test)
a_hole_cut_under_a_sleeping_body_drops_it_in_that_tick_and_wakes_no_other :: proc(t:^testing.T) {
    flat :: proc "contextless" (x,z:int) -> f32 {return 0}
    root:=base.test_folder(t,"terrain-drop")
    id:=base.Asset_Id{347,348}
    cover_source(t,root,129,16,id,flat)
    assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    resident:Terrain_Resident;defer terrain_resident_free(&resident)
    owner:=cover_owner(&w,id)
    spots:=[2][3]f32{{-40.5,0.5,-40.5},{40.5,0.5,40.5}}
    cubes:[2]core.Entity
    for spot,i in spots {
        cubes[i]=core.create(&w.entities)
        placed:=core.TRANSFORM_IDENTITY
        placed.position=spot
        core.add(&w.transforms,cubes[i],placed)
        core.add(&w.worlds,cubes[i],core.World_Transform{transform={position=spot,rotation=placed.rotation,scale=placed.scale}})
        core.add(&w.rigids,cubes[i],phys.RIGID_BODY_DYNAMIC)
        core.add(&w.colliders,cubes[i],phys.collider_box({0.5,0.5,0.5}))
    }
    test_world_settle(&w.w)
    view:=core.VIEW_DEFAULT
    view.position,view.size={0,30,0},{64,64}
    playing:=core.Time{playing=true,dt=1.0/60}
    info :: proc(w:^Terrain_Test_World,e:core.Entity) -> phys.Body_Info {
        found,_:=phys.body_info({&w.state},phys.body_of({&w.state},e))
        return found
    }
    asleep:=false
    for _ in 0..<600 {
        playing.tick+=1
        terrain_test_tick(&w,&resident,&app,playing,view)
        if asleep=!info(&w,cubes[0]).awake && !info(&w,cubes[1]).awake;asleep {break}
    }
    if !testing.expect(t,asleep,"both cubes sleep on the ground") {return}
    rest:=[2]mm_position{info(&w,cubes[0]).pose.position,info(&w,cubes[1]).pose.position}
    testing.expect_value(t,dig(&w.terrain_requests,{kind=.Hole,center=spots[0]*{1,0,1},radius=1.6},owner),Edit_Error.None)
    playing.tick+=1
    terrain_test_tick(&w,&resident,&app,playing,view)
    _,ground:=phys.raycast({&w.state},spots[0]+{0,10,0},{0,-1,0},50,ignore=cubes[0])
    testing.expect(t,!ground,"the tick of the edit leaves no ground under the cube")
    for _ in 0..<30 {playing.tick+=1;terrain_test_tick(&w,&resident,&app,playing,view)}
    fallen,other:=info(&w,cubes[0]),info(&w,cubes[1])
    testing.expectf(t,fallen.pose.position.y<rest[0].y-1,"the cube over the hole fell: from %v to %v",rest[0].y,fallen.pose.position.y)
    testing.expectf(t,!other.awake && other.pose.position==rest[1],"the cube far from the hole sleeps where it was: %v, then %v",rest[1],other.pose.position)
    testing.expect_value(t,w.problems.count,0)
}

@(private="file") mm_position :: [3]f32

// Who looks at a crossing, and how its frames fall between its ticks.
@(private="file")
Cover_Look :: struct {
    name:string,
    every:int,   // ticks a frame: the view and the streaming sources are only read again then
    viewport:f32, // the side of the view; 0: none, as on a server
    at:proc "contextless" (tick:int,body:[3]f32,side:f32) -> [3]f32,
}

@(private="file")
cover_looks :: proc() -> [4]Cover_Look {
    return {
        // The camera of the player: behind the first body, a frame a tick.
        {name="follows",every=1,viewport=64,at=proc "contextless" (tick:int,body:[3]f32,side:f32) -> [3]f32 {return body+{0,3,0}}},
        // One that stays out of the terrain, far from every body.
        {name="far",every=1,viewport=64,at=proc "contextless" (tick:int,body:[3]f32,side:f32) -> [3]f32 {return {side*4,300,-side*3}}},
        // A free camera that darts over the terrain, in frames of three ticks.
        {name="free",every=3,viewport=64,at=proc "contextless" (tick:int,body:[3]f32,side:f32) -> [3]f32 {
            h:=base.hash_mix(u64(tick/3),0x9e3779b97f4a7c15)
            return {(f32(h&0xffff)/65535-0.5)*side,20+f32(h>>16&0xff),(f32(h>>24&0xffff)/65535-0.5)*side}
        }},
        // No view at all.
        {name="none",every=5,viewport=0,at=proc "contextless" (tick:int,body:[3]f32,side:f32) -> [3]f32 {return {}}},
    }
}

// What a Heightfield collides with in a tick is the same whoever looks at it
// and however the frames fall between the ticks: the camera of the player, one
// far from every body, a free one that darts about in frames of three ticks,
// or none. What each node collides with, where rays end and what touches each
// body are the same in every tick, and every body stands on every sample
// under it. So are the whole state of the simulation, which holds the handle
// of every collider, the handles of what collides and of what is made after
// it.
@(test)
what_a_heightfield_collides_with_is_the_same_whoever_looks_at_it_and_however_its_frames_fall :: proc(t:^testing.T) {
    cases:=[4]Cover_Case{
        {name="whole",samples=129,cells=16},
        {name="whole within a distance",samples=129,cells=16,settings={collision_distance=40}},
        {name="streamed",samples=257,cells=32,settings={resident_distance=70},streamed=true},
        {name="streamed within a distance",samples=257,cells=32,settings={resident_distance=70,collision_distance=90},streamed=true},
    }
    all:=cover_paths()
    paths:=[3]Cover_Path{all[0],all[2],all[3]}
    looks:=cover_looks()
    for c,k in cases {
        root:=base.test_folder(t,fmt.tprintf("terrain-looks-%d",k))
        id:=base.Asset_Id{351,u64(352+k)}
        cover_source(t,root,c.samples,c.cells,id,cover_height)
        side:=f32(c.samples-1)
        for path in paths {
            Run :: [128][3]u64
            runs:[len(looks)]Run
            for look,r in looks {
                assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
                app:=host.App{assets=&assets,allocator=context.allocator}
                testing.expect(t,jobs.system_init(&app.jobs,{threads=3,allocator=runtime.heap_allocator()}))
                defer jobs.system_destroy(&app.jobs)
                w:Terrain_Test_World
                if !terrain_test_world_init(t,&w) {return}
                defer terrain_test_world_free(&w)
                defer work_wait(&w.data)
                resident:Terrain_Resident;defer terrain_resident_free(&resident)
                // Room for every chunk of the largest case, and its bodies.
                w.settings={bodies=64,shapes=256,contacts=64,joints=1,characters=1,hulls=1,volumes=64,heightfields=256}
                cover_owner(&w,id)
                bodies:[2]core.Entity
                for b in 0..<path.bodies {bodies[b]=cover_body(&w,path.at(0,path.ticks,b)*{side/2,1,side/2})}
                test_world_settle(&w.w)
                view:=core.VIEW_DEFAULT
                view.size={look.viewport,look.viewport}
                for tick in 0..<path.ticks {
                    first:[3]f32
                    for b in 0..<path.bodies {
                        at:=path.at(tick,path.ticks,b)*{side/2,1,side/2}
                        x,z:=int(math.round(at.x+side/2)),int(math.round(at.z+side/2))
                        at.y+=cover_height(x,z)
                        phys.move_kinematic(&w.requests,bodies[b],at)
                        core.edit(&w.worlds,bodies[b]).transform.position=at
                        // What the simulation decides by distance from, read in every tick.
                        w.simulation.items[b]={at,at,0}
                        if b==0 {first=at}
                    }
                    w.simulation.count=path.bodies
                    test_world_settle(&w.w)
                    if tick%look.every==0 {app.stats.frames+=1}
                    terrain_test_tick(&w,&resident,&app,core.Time{playing=true,dt=1.0/60,tick=u64(tick)},view,c.settings)
                    for b in 0..<path.bodies {
                        at:=path.at(tick,path.ticks,b)*{side/2,1,side/2}
                        x,z:=int(math.round(at.x+side/2)),int(math.round(at.z+side/2))
                        hit,ok:=phys.raycast({&w.state},{f32(x)-side/2,900,f32(z)-side/2},{0,-1,0},2000)
                        testing.expectf(t,ok && piece_depth(&w,hit)==0 && abs(hit.point.y-cover_height(x,z))<0.02,
                            "%s, %s, %s, tick %d: body %d over sample (%d, %d) at %v stands on %v (depth %d)",c.name,path.name,look.name,tick,b,x,z,cover_height(x,z),hit.point.y,ok?piece_depth(&w,hit):-1)
                    }
                    // What collides, and what it touches.
                    h:=u64(path.bodies)
                    for b in 0..<path.bodies {
                        info,_:=phys.body_info({&w.state},phys.body_of({&w.state},bodies[b]))
                        h=base.hash_mix(base.hash_mix(h,u64(info.contacts)),u64(transmute(u32)f32(info.pose.position.y)))
                    }
                    for j in 0..<9 {for i in 0..<9 {
                        at:=[3]f32{(f32(i)/8-0.5)*side*0.98,900,(f32(j)/8-0.5)*side*0.98}
                        hit,ok:=phys.raycast({&w.state},at,{0,-1,0},2000)
                        h=base.hash_mix(h,ok?u64(transmute(u32)hit.point.y)<<8|u64(piece_depth(&w,hit)+1):0)
                    }}
                    for ground in w.grounds.values[:core.count(&w.grounds)] {h=base.hash_mix(base.hash_mix(h,u64(ground.node)),u64(ground.revision)<<1|u64(ground.exact))}
                    runs[r][tick][0]=h
                    runs[r][tick][1]=phys.state_hash({&w.state})
                    // The handles of what collides, and of what is made after it.
                    ids:=u64(core.count(&w.grounds))
                    for row in 0..<core.count(&w.grounds) {ids=base.hash_mix(ids,u64(w.grounds.entities[row]))}
                    made:=core.create(&w.entities)
                    ids=base.hash_mix(ids,u64(made))
                    core.destroy(&w.entities,made)
                    runs[r][tick][2]=ids
                    // The end of a frame: the view and what streams around it are read again.
                    if (tick+1)%look.every==0 {
                        view.position=look.at(tick,first,side)
                        w.streaming.count=0
                        if look.viewport>0 {w.streaming.items[0]={view.position,view.position+{f32(tick%7)*9,0,f32(tick%5)*-11},0};w.streaming.count=1}
                        for b in 0..<path.bodies {w.streaming.items[w.streaming.count]=w.simulation.items[b];w.streaming.count+=1}
                        w.streaming.revision+=1
                        test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,c.settings,time=core.Time{playing=true,dt=1.0/60,tick=u64(tick)},frame=core.Frame_Time{phase=.Frame,dt=f32(look.every)/60},view=view)
                        test_world_settle(&w.w)
                    }
                }
                for &problem in core.problems_list(&w.problems) {testing.expectf(t,false,"%s, %s, %s: %s",c.name,path.name,look.name,core.problem_text(&problem))}
            }
            for look,r in looks[1:] {
                for tick in 0..<path.ticks {
                    if !testing.expectf(t,runs[r+1][tick][0]==runs[0][tick][0],"%s, %s: tick %d collides with other ground when the view %s than when it follows",c.name,path.name,tick,look.name) {break}
                }
                for tick in 0..<path.ticks {
                    if !testing.expectf(t,runs[r+1][tick][1]==runs[0][tick][1],"%s, %s: tick %d leaves another simulation when the view %s than when it follows",c.name,path.name,tick,look.name) {break}
                }
                for tick in 0..<path.ticks {
                    if !testing.expectf(t,runs[r+1][tick][2]==runs[0][tick][2],"%s, %s: tick %d gives other handles when the view %s than when it follows",c.name,path.name,tick,look.name) {break}
                }
            }
        }
    }
}

// Eight Heightfields read by pages, side by side, and ten bodies that cross
// them, two of them seats of the simulation, within a budget of samples that
// does not hold every page: more chunks than there are jobs for the ground
// need every sample in the first tick, and from then on each tick takes those
// under the bodies and, in its turn, the nearest of the rest of all eight.
// Every body stands on every sample in every tick; nothing a job read ahead
// is let go unread. The budget counts pages in flight and may be too small
// to keep the pages of every visual piece. A camera near, far or absent,
// and jobs that finish at different rates, all give the same physics.
@(test)
many_paged_heightfields_share_the_turn_the_jobs_and_the_samples_of_their_ground :: proc(t:^testing.T) {
    SIDE :: 256
    TICKS :: 120
    BODIES :: 10
    root:=base.test_folder(t,"terrain-turn")
    ids:[8]base.Asset_Id
    for &id,k in ids {
        id={361,u64(362+k)}
        cover_source(t,root,SIDE+1,32,id,cover_height,fmt.tprintf("source%d",k))
    }
    place :: proc "contextless" (k:int) -> [3]f32 {return {(f32(k%4)-1.5)*SIDE,0,(f32(k/4)-0.5)*SIDE}}
    // Each body goes its own way over the eight, about 20 m/s; the odd ones, which are no seats, jump
    // to another terrain halfway.
    at :: proc "contextless" (tick,body:int) -> [3]f32 {
        h:=base.hash_mix(u64(body),0x51ed)
        from:=[2]f32{(f32(h&0xff)/255-0.5)*3.6*SIDE,(f32(h>>8&0xff)/255-0.5)*1.6*SIDE}
        if body%2==1 && tick>=TICKS/2 {from={-from.x,-from.y}}
        turn:=f32(h>>16&0xff)/255*6.2831853
        return {from.x+math.cos(turn)*f32(tick)/3,1,from.y+math.sin(turn)*f32(tick)/3}
    }
    // The height of the terrain under a point of the world, and the sample it is over.
    under :: proc "contextless" (p:[3]f32) -> (height:f32,spot:[3]f32,ok:bool) {
        for k in 0..<8 {
            local:=p-place(k)+{SIDE/2,0,SIDE/2}
            x,z:=int(math.round(local.x)),int(math.round(local.z))
            if x<1 || z<1 || x>SIDE-1 || z>SIDE-1 {continue}
            return cover_height(x,z),{f32(x),0,f32(z)}+place(k)-{SIDE/2,0,SIDE/2},true
        }
        return
    }

    Run :: [TICKS][3]u64
    reference:Run
    for budget in ([2]u32{320*1024,224*1024}) {
    settings:=Terrain_Settings{resident_distance=70,samples=budget}
    for workers,r in ([3]int{3,0,2}) {
        every:=1+2*r
        peak:=0
        measure :: proc(t:^testing.T,data:^Terrain_Data,peak:^int) {
            used:=int(data.samples)
            for slot in data.work {
                if slot.kind!=.Page {continue}
                first,last:=source_page_region(&data_find(data,slot.id).source,slot.grid,slot.index)
                size:=last-first+1
                used+=size.x*size.y*size.z
            }
            peak^=max(peak^,used)
            testing.expect_value(t,pages_room(data),int(data.settings.samples)-used)
            testing.expectf(t,used<=int(data.settings.samples),"peak %d of %d samples",peak^,data.settings.samples)
        }
        counter:=Terrain_Test_Allocator{owner=context.allocator}
        context.allocator={terrain_test_allocator,&counter}
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=2048}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if workers>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=workers,allocator=runtime.heap_allocator()}))}
        defer if workers>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer work_wait(&w.data)
        resident:Terrain_Resident;defer terrain_resident_free(&resident)
        w.settings={bodies=64,shapes=1024,contacts=64,joints=1,characters=1,hulls=1,volumes=64,heightfields=1024}
        for id,k in ids {cover_owner(&w,id,place(k))}
        bodies:[BODIES]core.Entity
        for &body,b in bodies {body=cover_body(&w,at(0,b))}
        test_world_settle(&w.w)
        view:=core.VIEW_DEFAULT
        view.size=r==1?{}:{64,64}
        if r==2 {view.position={1024,300,-768}}
        exact_before,pages_before:=0,u64(0)
        urgent_most:=0
        for tick in 0..<TICKS {
            for body,b in bodies {
                p:=at(tick,b)
                if height,_,over:=under(p);over {p.y+=height}
                phys.move_kinematic(&w.requests,body,p)
                core.edit(&w.worlds,body).transform.position=p
                if b%2==0 && b<4 {w.simulation.items[b/2]={p,p,0}}
            }
            w.simulation.count=2
            test_world_settle(&w.w)
            if tick%every==0 {app.stats.frames+=1}
            terrain_test_tick(&w,&resident,&app,core.Time{playing=true,dt=1.0/60,tick=u64(tick)},view,settings)
            h:=u64(0)
            for b in 0..<BODIES {
                height,spot,over:=under(at(tick,b))
                if !over {continue}
                hit,ok:=phys.raycast({&w.state},spot+{0,900,0},{0,-1,0},2000)
                testing.expectf(t,ok && piece_depth(&w,hit)==0 && abs(hit.point.y-height)<0.02,"run %d, tick %d: body %d at %v stands on %v (depth %d), its samples say %v",r,tick,b,spot,hit.point.y,ok?piece_depth(&w,hit):-1,height)
                h=base.hash_mix(h,ok?u64(transmute(u32)hit.point.y)<<8|u64(piece_depth(&w,hit)+1):0)
            }
            for j in 0..<8 {for i in 0..<16 {
                hit,ok:=phys.raycast({&w.state},{(f32(i)/15-0.5)*3.9*SIDE,900,(f32(j)/7-0.5)*1.9*SIDE},{0,-1,0},2000)
                h=base.hash_mix(h,ok?u64(transmute(u32)hit.point.y)<<8|u64(piece_depth(&w,hit)+1):0)
            }}
            // What collides, by terrain and node: the rows of the World go in the order their entities took.
            exact,urgent:=0,0
            for &source in resident.sources {
                for ground,i in test_rows(&source.grounds) {
                    if ground.entity==core.NONE {continue}
                    h=base.hash_mix(base.hash_mix(h,u64(source.id[1])<<32|u64(i)),u64(ground.revision)<<1|u64(ground.exact))
                    if ground.exact {exact+=1}
                }
            }
            // Either side of a shared edge must use the left owner's height,
            // even if the camera never asked for its page.
            for &source in resident.sources {
                k:=int(source.id[1]-362)
                for col in ([2]int{0,7}) {
                    if col==0 && k%4==0 || col==7 && k%4==3 {continue}
                    for row in 0..<8 {
                        if !slot_at(&source.grounds,row*8+col).exact {continue}
                        z:=row*32+16
                        at:=place(k)+{col==0?-127.75:127.75,900,f32(z)-128}
                        hit,ok:=phys.raycast({&w.state},at,{0,-1,0},2000)
                        want:=0.75*cover_height(256,z)+0.25*cover_height(col==0?1:255,z)
                        if !testing.expectf(t,ok && abs(hit.point.y-want)<0.02,"tick %d at %v: seam %v, expected %v",tick,at,hit.point.y,want) {return}
                    }
                }
            }
            ids:=u64(core.count(&w.grounds))
            for e in w.grounds.entities[:core.count(&w.grounds)] {ids=base.hash_mix(ids,u64(e))}
            next:=core.create(&w.entities)
            ids=base.hash_mix(ids,u64(next))
            core.destroy(&w.entities,next)
            sample:=[3]u64{h,phys.state_hash({&w.state}),ids}
            if budget==320*1024 && r==0 {reference[tick]=sample}
            if !testing.expectf(t,sample==reference[tick],"budget %d, run %d, tick %d: ground, physics and handles %v, expected %v",budget,r,tick,sample,reference[tick]) {break}
            pages:=resident.stats.fixed.pages
            // Of the chunks that took every sample in this tick, all but the one of the turn are under the simulation.
            urgent=max(exact-exact_before-(tick%GROUND_TURN==0?1:0),0)
            // Where nothing shows, no piece is built in the call that wants it: jobs read every page of the ground.
            if r==1 {testing.expectf(t,pages==pages_before,"tick %d: the call read %d regions of pages itself, with %d chunks under the simulation",tick,pages-pages_before,urgent)}
            exact_before,pages_before=exact,pages
            urgent_most=max(urgent_most,urgent)
            measure(t,&w.data,&peak)
            read,taken:=resident.stats.grounds.count,resident.stats.fixed.exact
            if !testing.expectf(t,read==taken,"run %d, tick %d: of %d readings of the ground the jobs made, %d went to what collides",r,tick,read,taken) {break}
            if (tick+1)%every==0 {
                if r==0 {view.position=at(tick,0)+{0,3,0}}
                w.streaming.count=0
                if r!=1 {
                    w.streaming.items[0]={view.position,view.position,0}
                    w.streaming.items[1],w.streaming.items[2]=w.simulation.items[0],w.simulation.items[1]
                    w.streaming.count=3
                }
                w.streaming.revision+=1
                test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&resident,&app,&w.problems,settings,time=core.Time{playing=true,dt=1.0/60,tick=u64(tick)},frame=core.Frame_Time{phase=.Frame,dt=f32(every)/60},view=view)
                test_world_settle(&w.w)
                measure(t,&w.data,&peak)
            }
        }
        testing.expectf(t,urgent_most>GROUND_SLOTS,"run %d: at most %d chunks under the simulation took every sample in a tick, and %d jobs read the ground",r,urgent_most,GROUND_SLOTS)
        // No new input. Once the cut and ground settle neither should restart.
        {
            stable:=0
            for tick in TICKS..<TICKS+512 {
                work_wait(&w.data)
                app.stats.frames+=1
                before:=counter.requests
                terrain_test_tick(&w,&resident,&app,core.Time{playing=true,dt=1.0/60,tick=u64(tick)},view,settings)
                measure(t,&w.data,&peak)
                idle:=!work_busy(&w.data)
                for &source in resident.sources {idle&&=len(source.pending)==0 && len(source.staged)==0}
                if idle && before==counter.requests {stable+=1} else {stable=0}
                if stable>=16 {break}
            }
            testing.expectf(t,stable==16,"budget %d, run %d: pending %v, built %d, pages %d",budget,r,resident.stats.pending,resident.stats.built,w.data.stats.pages_read)
            for &problem in core.problems_list(&w.problems) {testing.expectf(t,false,"run %d: %s",r,core.problem_text(&problem))}
        }
    }
    }
}

// Pressure does not edit a source. Both ways of taking a page announce the new ground.
// A mesh may have read a provisional sample on the shared edge while its page was out.
@(test)
a_heightfield_page_that_returns_preserves_simulation_versions_and_samples :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain-return")
    id:=base.Asset_Id{391,392}
    cover_source(t,root,257,32,id,cover_height)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=64})) {return}
    defer host.assets_destroy(&assets)
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    owner:=cover_owner(&w,id)
    resident:=Terrain_Resident{assets=&assets}
    c:=terrain_test_tables(&w)
    js:jobs.Job_System
    if !testing.expect(t,data_ready(&w.data,{}) && work_ready(&w.data,&js,context.allocator)) {return}
    entry:=data_load(&w.data,&assets,id,&w.problems,owner)
    if !testing.expect(t,entry!=nil) {return}
    at:=[3]int{96,0,96}
    index:=chunk_index(&entry.source,{3,0,3})
    before:=data_version(entry,index)
    if !testing.expect(t,ground_pages(&c,&w.data,&resident,entry,at,at,true,false,.Fixed,w.settings,&w.problems,&w.terrains)) {return}
    first:=data_version(entry,index)
    testing.expect_value(t,first,before)
    keep:=[1]Ground_Region{{entry,{},{}}}
    if !testing.expect(t,pages_reclaim(&w.data,&resident,entry,1,keep[:])) {return}
    copy:Terrain_Data
    defer terrain_data_free(&copy)
    if !testing.expect(t,terrain_data_copy(&copy,&w.data)) {return}
    for turn in 0..<3 {
        entry.ground={}
        change,version:=entry.change,data_version(entry,index)
        if turn==1 {
            ready:=ground_pages(&c,&w.data,&resident,entry,at,at,true,true,.Fixed,w.settings,&w.problems,&w.terrains)
            testing.expect(t,ready)
        } else {
            testing.expect(t,ground_pages(&c,&w.data,&resident,entry,at,at,true,false,.Fixed,w.settings,&w.problems,&w.terrains))
        }
        testing.expect(t,entry.change==change && entry.ground.count==0)
        testing.expect_value(t,data_version(entry,index),version)
        height,found:=source_value(&entry.source,at)
        testing.expect(t,found && abs(height-cover_height(at.x,at.z)-(turn==1?2:0))<0.02)
        if turn==0 {
            testing.expect(t,data_edit(&w.data,entry,{kind=.Raise,center={-32,0,-32},radius=0.4,amount=2}).changed)
            testing.expect(t,data_version(entry,index)>first)
            testing.expect(t,pages_reclaim(&w.data,&resident,entry,1,keep[:]))
        } else if turn==1 {
            if !testing.expect(t,terrain_data_copy(&w.data,&copy)) {return}
            entry=&w.data.entries[0]
            keep[0].entry=entry
        }
    }
    // The owner of the shared edge is on the left. A build on the right while
    // the left page is absent sees its own edge until the owner returns.
    seam:=[3]int{256,0,96}
    other:Source
    if !testing.expect(t,source_make(&other,.Heightfield,{257,1,257},1,32)) {return}
    defer source_destroy(&other)
    edges:=[SIDES]Edge_Read{0={s=&entry.source,offset={-256,0,0},owns=true}}
    testing.expect(t,ground_pages(&c,&w.data,&resident,entry,{255,0,96},seam,true,true,.Fixed,w.settings,&w.problems,&w.terrains))
    expected:=edge_height(&other,&edges,0,96)
    testing.expect(t,abs(expected-cover_height(256,96))<0.02)
    edge:=chunk_index(&entry.source,{7,0,3})
    old:=data_version(entry,edge)
    testing.expect(t,pages_reclaim(&w.data,&resident,entry,1,keep[:]))
    testing.expect(t,pages_reclaim(&w.data,&resident,entry,1,keep[:]))
    testing.expect_value(t,edge_height(&other,&edges,0,96),f32(0))
    testing.expect(t,ground_pages(&c,&w.data,&resident,entry,{255,0,96},seam,true,false,.Fixed,w.settings,&w.problems,&w.terrains))
    testing.expect(t,data_version(entry,edge)==old && edge_height(&other,&edges,0,96)==expected)
    testing.expect_value(t,w.problems.count,0)
    // Four full pages cannot fit even when the border and its neighbor leave.
    // The same call fails with that border cached and with an empty cache.
    w.data.settings.samples=w.data.samples+PAGE_VALUES
    core.report(&w.problems,owner,"terrain.budget","view pages do not fit")
    for _ in 0..<2 {
        testing.expect(t,!ground_pages(&c,&w.data,&resident,entry,{126,0,126},{129,0,129},true,true,.Fixed,w.settings,&w.problems,&w.terrains))
        testing.expect(t,core.problem_find(&w.problems,owner,"terrain.ground_budget")!=nil && pages_room(&w.data)>=0)
        before_leave:=source_cost(&entry.source)
        source_pages_leave(&entry.source)
        w.data.samples-=u32(before_leave-source_cost(&entry.source))
    }
}

// Camera and body page opposite corners. Correct across a wrapped ring,
// then run another live tick with the same cover and the pre-correction draws.
@(test)
a_paged_terrain_keeps_its_draws_across_a_wrapped_prediction_ring :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{901,902}
    cover_source(t,root,129,16,id,cover_height)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=256})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    w,stage:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    if !terrain_test_world_init(t,&stage) {return}
    defer terrain_test_world_free(&stage)
    resident:Terrain_Resident
    defer terrain_resident_free(&resident)
    visual:Terrain_Visual
    defer terrain_visual_free(&visual)
    cover_owner(&w,id)
    at:=[3]f32{56,2,56}
    cover_body(&w,at)
    test_world_settle(&w.w)
    view:=core.VIEW_DEFAULT
    view.position,view.size={-56,2,-56},{1280,720}
    w.streaming.items[0],w.streaming.count={view.position,view.position,0},1
    w.simulation.items[0],w.simulation.count={at,at,0},1
    w.settings={bodies=256,shapes=256,heightfields=256,volumes=256}
    settings:=Terrain_Settings{resident_distance=16}
    ref:=test_world_ref(&w.w)
    history:core.Prediction_History
    if !testing.expect(t,core.prediction_init(&history,ref.info,4)) {return}
    defer core.prediction_destroy(&history)
    hashes:[8]u64
    generations:[8]u32
    meshes:=make([dynamic]base.Asset_Id,context.temp_allocator)
    spans:=[5][2]int{{0,3},{0,3},{3,8},{6,8},{8,9}}
    for pass in 0..<5 {
        replay:=pass==1 || pass==3
        span:=spans[pass]
        start,end:=span.x,span.y
        if replay && !testing.expect(t,core.prediction_restore(&history,start%4,ref,&stage.w)) {return}
        for tick in start..<end {
            if !replay {
                host.app_content_adopt(&app)
                core.revisions_moved(w.storage_revisions[:])
                if !testing.expect(t,core.prediction_save(&history,tick%4,ref)) {return}
                if tick<8 {generations[tick]=host.content_generation(&app)}
            } else if app.content!=nil {app.content.replay=generations[tick]}
            if tick==2 {
                e:=cover_owner(&w,id,{200,0,0})
                core.edit(&w.terrains,e).solid=false
            }
            core.revisions_moved(w.storage_revisions[:])
            test_step(&w.terrain,core.commands_of(ref),&resident,&app,&w.problems,settings,
                time={playing=true,dt=1.0/60,tick=u64(tick),resimulating=replay},view=view,cold=true)
            test_world_settle(&w.w)
            if app.content!=nil {app.content.replay=nil}
            if tick>0 && !testing.expect(t,len(w.data.entries)==1 && source_paged(&w.data.entries[0].source)) {return}
            if tick==2 {testing.expect_value(t,core.at(&w.terrains,1).revision,u32(1))}
            hash:=core.world_state_hash(&w.w,ref.info)
            if replay {testing.expectf(t,hashes[tick]==hash,"paged terrain changed on tick %d",tick)} else if tick<8 {hashes[tick]=hash}
            if !replay && tick>0 && tick<8 {testing.expect(t,test_visual(&visual,&w,&app,settings,view))}
        }
        if pass==3 {
            built,epoch:=visual.resident.stats.built,visual.data.epoch
            for _ in 0..<6 {testing.expect(t,test_visual(&visual,&w,&app,settings,view))}
            testing.expect_value(t,visual.data.epoch,epoch)
            testing.expect_value(t,visual.resident.stats.built,built)
        }
        if pass==2 {
            for _ in 0..<64 {test_visual(&visual,&w,&app,settings,view)}
            for &source in visual.resident.sources {for chunk in test_rows(&source.chunks) {if chunk.visible && chunk.mesh!={} {append(&meshes,chunk.mesh)}}}
            testing.expect(t,len(meshes)>0)
        }
    }
    for mesh in meshes {testing.expect(t,host.assets_mesh_generated(&assets,mesh),"a displayed mesh was released by a correction")}
    testing.expect_value(t,w.problems.count,0)
}

// Different corrections can leave the same edit count on the same source.
// The edited corner must change and the untouched corner keeps its mesh.
@(test)
a_corrected_brush_only_replaces_the_pieces_it_changed :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain")
    id:=base.Asset_Id{901,903}
    cover_source(t,root,129,16,id,cover_height)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=512})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    visual:Terrain_Visual
    defer terrain_visual_free(&visual)
    owner:=cover_owner(&w,id)
    if !data_ready(&w.data,{}) || data_load(&w.data,&assets,id,&w.problems,owner)==nil {testing.fail(t);return}
    saved:Terrain_Data
    defer terrain_data_free(&saved)
    testing.expect(t,terrain_data_copy(&saved,&w.data))
    view:=core.VIEW_DEFAULT
    view.position,view.size={-50,15,-50},{1280,720}
    old,far:base.Asset_Id
    for amount in ([2]f32{2,4}) {
        testing.expect(t,terrain_data_copy(&w.data,&saved))
        testing.expect(t,data_edit(&w.data,&w.data.entries[0],{kind=.Raise,center={-56,0,-56},radius=2,amount=amount}).changed)
        for _ in 0..<96 {testing.expect(t,test_visual(&visual,&w,&app,view=view))}
        if !testing.expect(t,len(visual.resident.sources)==1) {return}
        chunks:=test_rows(&visual.resident.sources[0].chunks)
        if old!={} {
            testing.expect(t,chunks[0].mesh!=old)
            testing.expect_value(t,chunks[63].mesh,far)
        }
        old,far=chunks[0].mesh,chunks[63].mesh
        testing.expect(t,old!={} && far!={})
    }
}

@(test)
a_whole_head_can_replace_the_displayed_grid_without_changing_origin :: proc(t:^testing.T) {
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=base.test_folder(t,"head"),capacity=128})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    w:Terrain_Test_World
    if !terrain_test_world_init(t,&w) {return}
    defer terrain_test_world_free(&w)
    visual:Terrain_Visual
    defer terrain_visual_free(&visual)
    id:=base.Asset_Id{903,904}
    cover_owner(&w,id)
    if !testing.expect(t,data_ready(&w.data,{})) {return}
    entry:^Data_Source
    previous:base.Asset_Id
    for n,i in ([3]u32{17,17,33}) {
        head:=Head{info={samples={n,1,n},chunk_cells=16,cell=f32(i+1),layer_count=1,layers={0=LAYER_DEFAULT}}}
        values:=([^]u8)(&head)[:HEAD_BYTES]
        error:Edit_Error
        entry,error=replay_head(&w.data,entry,{kind=.Head,source=id,whole=true,values=values},context.allocator)
        if !testing.expect_value(t,error,Edit_Error.None) {return}
        for _ in 0..<12 {testing.expect(t,test_visual(&visual,&w,&app))}
        testing.expect_value(t,visual.data.entries[0].source.samples,head.info.samples)
        testing.expect_value(t,visual.data.entries[0].source.cell,head.info.cell)
        mesh:=slot_at(&visual.resident.sources[0].chunks,0).mesh
        testing.expect(t,mesh!={} && mesh!=previous,"the first piece must match the new grid")
        previous=mesh
    }
}

@(test)
a_corrected_volume_interior_changes_the_piece_fingerprint :: proc(t:^testing.T) {
    data:Terrain_Data
    defer terrain_data_free(&data)
    if !testing.expect(t,data_ready(&data,{})) {return}
    entry:^Data_Source
    content,edit:u64
    for seed in ([2]u32{7,11}) {
        head:=Head{info={kind=.Volume,samples={9,9,9},chunk_cells=8,cell=1,layer_count=1,layers={0=LAYER_DEFAULT}}}
        replay:=Replay{kind=.Head,source={5,6},whole=true,values=([^]u8)(&head)[:HEAD_BYTES]}
        error:Edit_Error
        entry,error=replay_head(&data,entry,replay,context.allocator)
        if !testing.expect_value(t,error,Edit_Error.None) {return}
        replay.whole=false
        head.info.interior={vein_count=1,veins={0={scale=1,amount=0.5,seed=seed}}}
        entry,error=replay_head(&data,entry,replay,context.allocator)
        if !testing.expect_value(t,error,Edit_Error.None) {return}
        testing.expect(t,content!=entry.content && edit!=entry.edits[0])
        content,edit=entry.content,entry.edits[0]
    }
}

@(test)
terrain_reloaded_in_play_can_replace_a_synchronous_editor_load :: proc(t:^testing.T) {
    root:=base.test_folder(t,"terrain-reload")
    id:=base.Asset_Id{911,912}
    cover_source(t,root,17,8,id,cover_height)
    assets:host.Assets
    if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=64})) {return}
    defer host.assets_destroy(&assets)
    app:=host.App{assets=&assets,allocator=context.allocator}
    defer host.app_content_destroy(&app)
    edit,play:Terrain_Test_World
    if !terrain_test_world_init(t,&edit) {return}
    defer terrain_test_world_free(&edit)
    if !terrain_test_world_init(t,&play) {return}
    defer terrain_test_world_free(&play)
    editor,game:Terrain_Resident
    defer terrain_resident_free(&editor)
    defer terrain_resident_free(&game)
    cover_owner(&edit,id)
    terrain_test_update(&edit,&editor,&app)
    test_world_copy(&play.w,&edit.w)
    terrain_test_tick(&play,&game,&app,{playing=true,dt=1.0/60})
    generation:=host.content_generation(&app)
    testing.expect(t,!host.content_reloaded_after(&app,generation))
    cover_source(t,root,33,8,id,cover_height)
    if !testing.expect(t,host.assets_refresh(&assets,{"source.terrain"})) {return}
    terrain_test_tick(&play,&game,&app,{playing=true,dt=1.0/60,tick=1})
    testing.expect(t,host.content_reloaded_after(&app,generation),"pending replacement")
    host.app_content_adopt(&app)
    terrain_test_tick(&play,&game,&app,{playing=true,dt=1.0/60,tick=2})
    testing.expect_value(t,play.data.entries[0].source.samples.x,u32(33))
    testing.expect_value(t,edit.data.entries[0].source.samples.x,u32(17))
    testing.expect(t,host.content_reloaded_after(&app,generation),"adopted replacement")
    testing.expect(t,!host.content_reloaded_after(&app,host.content_generation(&app)))
}

// What readies a World before its first tick (host.world_prepare), when no
// seat drives a body yet.
@(private="file")
Prepare_Run :: struct {
    w:^Terrain_Test_World,
    resident:Terrain_Resident,
    settings:Terrain_Settings,
    busy,passes:int, // passes that something else keeps coming, and those that ran
}

// With a collision distance a World whose simulation has no source yet is
// readied with the ground under its bodies alone, not with that of the whole
// terrain; with one, with what is within the distance of it. How many passes
// that takes changes nothing: none gives a turn.
@(test)
a_world_is_readied_with_the_ground_near_its_simulation_whatever_the_passes :: proc(t:^testing.T) {
    SIDE :: 512
    AT :: [3]f32{101,2,99}
    Case :: struct {name:string,resident:f32,character,source:bool}
    cases:=[?]Case{
        {"nobody",0,false,false},
        {"nobody, streamed",60,false,false},
        {"a character without a seat",0,true,false},
        {"a character without a seat, streamed",60,true,false},
        {"a source",0,false,true},
        {"a source, streamed",60,false,true},
    }
    root:=base.test_folder(t,"terrain-prepare")
    ids:=[2]base.Asset_Id{{921,922},{921,923}}
    cover_source(t,root,SIDE+1,16,ids[0],proc "contextless" (x,z:int) -> f32 {return 0},"heightfield")
    {
        source:Source;testing.expect(t,source_make(&source,.Volume,{SIDE+1,33,SIDE+1},1,16));defer source_destroy(&source)
        source.revision=1
        types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
        testing.expect_value(t,source_save(&source,fmt.tprintf("%s/volume.terrain",root),ids[1],&types),asset.Error.None)
    }
    for id,k in ids {for c in cases {
        name:=fmt.tprintf("%s, %s",k==0?"Heightfield":"Volume",c.name)
        covers:[2]u64
        for busy,r in ([2]int{0,3*GROUND_TURN}) {
            assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
            w:Terrain_Test_World
            if !terrain_test_world_init(t,&w) {return}
            defer terrain_test_world_free(&w)
            w.settings={bodies=16,shapes=2048,contacts=16,joints=1,characters=1,hulls=1,volumes=1024,heightfields=1024}
            run:=Prepare_Run{w=&w,settings={resident_distance=c.resident,collision_distance=40},busy=busy}
            info:=test_world_info(&w.w)
            steps:=[1]core.Step_Info{{name="terrain",library="terrain",prepare=true,call=proc(data,shared,editor,app:rawptr) {
                run,app:=cast(^Prepare_Run)shared,cast(^host.App)app
                w,time:=run.w,core.Time{playing=true}
                run.passes+=1
                host.load_report(app,.Physics,run.passes<=run.busy)
                test_step(&w.terrain,core.commands_of(test_world_ref(&w.w)),&run.resident,app,&w.problems,run.settings,time=time,meshes=&w.collision_meshes,cold=true)
                test_world_settle(&w.w)
                terrain_test_physics(w,app,time)
                test_world_settle(&w.w)
            }}}
            order:=[1]i32{0}
            info.steps=steps[:]
            info.order[.Game][.Fixed]=order[:]
            app:=host.App{info=info,shared=&run,assets=&assets,allocator=context.allocator}
            testing.expect(t,jobs.system_init(&app.jobs,{threads=3,allocator=runtime.heap_allocator()}))
            defer jobs.system_destroy(&app.jobs)
            defer host.app_content_destroy(&app)
            defer terrain_resident_free(&run.resident)
            defer work_wait(&w.data)
            cover_owner(&w,id)
            if c.character {
                e:=core.create(&w.entities)
                core.add(&w.transforms,e,core.Transform{position=AT,rotation=1,scale=1})
                core.add(&w.worlds,e,core.World_Transform{transform={position=AT,rotation=1,scale=1}})
                core.add(&w.characters,e,phys.character_default())
                core.add(&w.colliders,e,phys.collider_character())
                test_world_settle(&w.w)
            }
            if c.source {w.simulation.items[0],w.simulation.count={AT,AT,0},1}
            testing.expectf(t,host.world_prepare(&app,&w.w),"%s: %d passes",name,run.passes)
            testing.expect(t,run.passes>busy)
            entry:=data_find(&w.data,id)
            if !testing.expectf(t,entry!=nil,"%s: its source is loaded",name) {return}
            // Nothing past the distance, and every chunk under what is there.
            somebody:=c.character || c.source
            q:=quad_of(&entry.source)
            for ground in w.grounds.values[:core.count(&w.grounds)] {
                low,high:=node_box(&entry.source,&q,entry.source.coarse.ranges,int(ground.node))
                testing.expectf(t,somebody && scene.box_distance(low,high,AT)<=40*LOD_HYSTERESIS,"%s: node %d collides, %v to %v",name,ground.node,low,high)
                covers[r]=base.hash_mix(covers[r],u64(ground.node)<<1|u64(ground.exact))
            }
            hit,ok:=phys.raycast({&w.state},AT+{0,100,0},{0,-1,0},200,ignore=c.character?w.characters.entities[0]:core.NONE)
            testing.expectf(t,ok==somebody && (!ok || piece_depth(&w,hit)==(k==0?0:2)),"%s: %v under it",name,hit)
            for &problem in core.problems_list(&w.problems) {testing.expectf(t,false,"%s: %s",name,core.problem_text(&problem))}
        }
        testing.expectf(t,covers[0]==covers[1],"%s: more passes collide with something else",name)
    }}
}
