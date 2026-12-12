package terrain

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:testing"
import "mirai:asset"
import "mirai:core"
import phys "plugins:physics/runtime"
import "mirai:host"
import "mirai:std/base"
import "mirai:std/jobs"

// Ground with relief between the points of the coarse grid: what collides
// from it is off by more than the tests allow of every sample.
@(private="file")
cover_height :: proc "contextless" (x,z:int) -> f32 {return math.sin(f32(x)*0.37)*2+math.cos(f32(z)*0.23)*3+f32((x*7+z*13)%5)*0.1}

@(private="file")
cover_source :: proc(t:^testing.T,root:string,samples,cells:int,id:base.Asset_Id,height:proc "contextless" (x,z:int) -> f32) {
    source:Source;testing.expect(t,source_make(&source,.Heightfield,{samples,1,samples},1,cells));defer source_destroy(&source)
    for z in 0..<samples {for x in 0..<samples {testing.expect(t,source_set(&source,{x,0,z},height(x,z)))}}
    source.revision=1
    types:asset.Types;asset.types_init(&types);defer asset.types_destroy(&types)
    testing.expect_value(t,source_save(&source,fmt.tprintf("%s/source.terrain",root),id,&types),asset.Error.None)
}

@(private="file")
cover_owner :: proc(w:^Terrain_Test_World,id:base.Asset_Id) -> core.Entity {
    owner:=core.create(&w.entities)
    core.add(&w.transforms,owner,core.TRANSFORM_IDENTITY)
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
        for ground in source.grounds {h=base.hash_mix(base.hash_mix(h,u64(ground.entity)),u64(ground.exact?1:0))}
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
                defer work_wait(&w.data,nil)
                defer work_wait(&kept.data,nil)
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
                // All it took for what collides goes with the terrain.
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
    for threads,r in ([2]int{0,2}) {
        assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=512}));defer host.assets_destroy(&assets)
        app:=host.App{assets=&assets,allocator=context.allocator}
        if threads>0 {testing.expect(t,jobs.system_init(&app.jobs,{threads=threads,allocator=runtime.heap_allocator()}))}
        defer if threads>0 {jobs.system_destroy(&app.jobs)}
        w:Terrain_Test_World
        if !terrain_test_world_init(t,&w) {return}
        defer terrain_test_world_free(&w)
        defer work_wait(&w.data,nil)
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
            if !testing.expectf(t,position.position.y>4.45,"%d threads, tick %d: the cube sank to %v",threads,tick,position.position.y) {break}
        }
        testing.expectf(t,abs(heights[r][len(heights[r])-1]-4.5)<0.02,"%d threads: the cube rests at %v",threads,heights[r][len(heights[r])-1])
    }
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
        if grounds_settled(&w,&resident) && !work_busy(&w.data,nil) && len(resident.sources[0].pending)==0 {break}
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
// or none. The state of the simulation, what each node collides with, where
// rays end, the handles of what collides and of what is made after it are the
// same in every tick; and every body stands on every sample under it.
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
            Run :: [128][2]u64
            runs:[len(looks)]Run
            for look,r in looks {
                assets:host.Assets;testing.expect(t,host.assets_init(&assets,{root=root,capacity=1024}));defer host.assets_destroy(&assets)
                app:=host.App{assets=&assets,allocator=context.allocator}
                testing.expect(t,jobs.system_init(&app.jobs,{threads=3,allocator=runtime.heap_allocator()}))
                defer jobs.system_destroy(&app.jobs)
                w:Terrain_Test_World
                if !terrain_test_world_init(t,&w) {return}
                defer terrain_test_world_free(&w)
                defer work_wait(&w.data,nil)
                resident:Terrain_Resident;defer terrain_resident_free(&resident)
                // Room for every chunk of the largest case, and its bodies.
                w.settings={bodies=64,shapes=256,contacts=64,joints=1,characters=1,hulls=1,meshes=64,heightfields=256}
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
                    // What collides, and the simulation over it.
                    h:=phys.state_hash({&w.state})
                    for j in 0..<9 {for i in 0..<9 {
                        at:=[3]f32{(f32(i)/8-0.5)*side*0.98,900,(f32(j)/8-0.5)*side*0.98}
                        hit,ok:=phys.raycast({&w.state},at,{0,-1,0},2000)
                        h=base.hash_mix(h,ok?u64(transmute(u32)hit.point.y)<<8|u64(piece_depth(&w,hit)+1):0)
                    }}
                    for ground in w.grounds.values[:core.count(&w.grounds)] {h=base.hash_mix(base.hash_mix(h,u64(ground.node)),u64(ground.revision)<<1|u64(ground.exact))}
                    runs[r][tick][0]=h
                    // The handles of what collides, and of what is made after it.
                    ids:=u64(core.count(&w.grounds))
                    for row in 0..<core.count(&w.grounds) {ids=base.hash_mix(ids,u64(w.grounds.entities[row]))}
                    made:=core.create(&w.entities)
                    ids=base.hash_mix(ids,u64(made))
                    core.destroy(&w.entities,made)
                    runs[r][tick][1]=ids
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
                    if !testing.expectf(t,runs[r+1][tick][1]==runs[0][tick][1],"%s, %s: tick %d gives other handles when the view %s than when it follows",c.name,path.name,tick,look.name) {break}
                }
            }
        }
    }
}
