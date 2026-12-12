package navigation

@(require) import "core:fmt"
@(require) import "core:log"
@(require) import "core:math/linalg"
@(require) import "core:mem"
@(require) import "core:slice"
@(require) import "core:testing"
@(require) import "core:time"
@(require) import "mirai:asset"
@(require) import "mirai:core"
@(require) import "mirai:host"
@(require) import "mirai:std/base"
@(require) import "mirai:std/jobs"
@(require) import mm "mirai:std/math"
@(require) import locomotion "plugins:locomotion/runtime"

// What the agents of a crowd cost and how long they wait, by how many they are:
//     mirai test plugins/navigation/runtime scale_bench_test.odin --no-gpu
//         -define:MIRAI_BENCH=true -define:ODIN_TEST_THREADS=1
// Each run is a floor of 120 m with five walls of two gaps, walkers without a body that
// all come in tick 1 and are asked in that tick, and asked again at SCALE_RETARGET. It goes
// on SCALE_TICKS at least, and until every request has its path or SCALE_LIMIT says none
// will. Each line it logs starts with "F4|".
BENCH :: #config(MIRAI_BENCH,false)

when BENCH {

SCALE_SEED :: u64(42)
SCALE_HALF :: f32(60)   // m, half the side of the floor
SCALE_TICKS :: 240      // at 60 Hz
SCALE_RETARGET :: 120   // tick of the second request of every agent
SCALE_LIMIT :: 3600     // ticks after which a request without its path is starved
SCALE_CLUSTERS :: 4
SCALE_WARM :: 30        // ticks after the agents come or are asked that may allocate
SCALE_SECONDS :: 40     // of the clock a run may take

Scale_Layout :: enum {Dispersed,Concentrated}

// What the agents are asked: each its own point (the queue of the searches), those of a
// cluster one point, or to follow one target a cluster (the search they share).
Scale_Ask :: enum {Own_Point,Same_Point,Follow}

// Loaded: every tile is built before the agents come. Streaming: none is, and they build
// around a source that reaches SCALE_REACH and on the way of the agents. Baked: none is
// built, and a .navmesh gives them all in the first tick.
Scale_World :: enum {Loaded,Streaming,Baked}
SCALE_REACH :: f32(30)

Scale_Case :: struct {
    name:string,
    agents:int,
    layout:Scale_Layout,
    ask:Scale_Ask,
    world:Scale_World,
    threads:int,
    ticks:int,          // at least; 0: SCALE_TICKS
    frame_ticks:int,    // fixed ticks a drawn frame runs: 1 at 60 Hz, 2 at 30 Hz; 0: no frame is paced
    reload:int,         // tick at which the world is saved and loaded; 0: never
}

Scale_Agent :: struct {
    entity:core.Entity,
    asked:int,      // tick of its request without a path yet; -1: none
    goal:[3]f32,    // where a follower expects its next path to end
    streak:int,     // ticks it has waited in a row
}

Scale_Result :: struct {
    ticks:int,
    build_ns,agents_ns:[dynamic]i64,     // by tick
    zones:[5]i64,                        // ns of corridors, search, avoid, move and far, summed
    worst_ns:i64,                        // of the slowest tick of the agents
    worst_zones:[5]i64,                  // ns of each in that tick
    zone_allocations:[5]u64,
    delays:[dynamic]int,                 // ticks from each request to its path
    superseded:int,     // still pending when the next request replaces it
    retarget_delay:int,
    retarget_zones:[5]i64,
    unserved:int,                        // requests without a path at the end
    longest_wait:int,                    // ticks an agent waited in a row, at most
    queue_peak,queue_end:int,            // agents in the queue of the searches
    waiting_peak,waiting_end:int,        // agents whose state is Waiting
    arrived,failed,moving:int,
    failed_events,replans:int,
    blocked:int,                         // problems navigation.blocked reported
    stable_allocations,stable_bytes:i64, // in the ticks past SCALE_WARM of the last change
    stable_ticks_allocating:int,
    total_allocations:i64,
    peak_bytes,agents_bytes:i64,         // of the whole world at its most, and what the agents added to it
    tiles_built:u64,
    aborted:bool,                        // it took longer than SCALE_SECONDS
    hashes:[dynamic]u64,                 // by tick: where every agent is and what it does
}

scale_result_free :: proc(r:^Scale_Result) {
    delete(r.build_ns);delete(r.agents_ns);delete(r.delays);delete(r.hashes)
}

@(private="file")
scale_next :: proc "contextless" (state:^u64) -> u64 {
    state^+=0x9e3779b97f4a7c15
    z:=state^
    z=(z~(z>>30))*0xbf58476d1ce4e5b9
    z=(z~(z>>27))*0x94d049bb133111eb
    return z~(z>>31)
}
@(private="file")
scale_unit :: proc "contextless" (state:^u64) -> f32 {return f32(scale_next(state)>>40)/f32(1<<24)}

// Whether a point of the floor is clear of the walls by a metre.
@(private="file")
scale_clear :: proc "contextless" (at:[2]f32) -> bool {
    if abs(at.x)>SCALE_HALF-2 || abs(at.y)>SCALE_HALF-2 {return false}
    for i in -2..=2 {if abs(at.x-f32(i)*20)<1.2 {return false}}
    return true
}

@(private="file")
scale_point :: proc "contextless" (state:^u64) -> [3]f32 {
    for {
        at:=[2]f32{(scale_unit(state)*2-1)*(SCALE_HALF-3),(scale_unit(state)*2-1)*(SCALE_HALF-3)}
        if scale_clear(at) {return {at.x,0,at.y}}
    }
}

@(private="file")
scale_corner :: proc "contextless" (cluster:int) -> [3]f32 {
    corners:=[4][3]f32{{-50,0,-50},{50,0,-50},{50,0,50},{-50,0,50}}
    return corners[cluster%%4]
}

// The floor and its walls: one every 20 m along z, each with two gaps of 6 m.
@(private="file")
scale_collision :: proc(f:^Nav_Test) {
    nav_test_box(f,{0,-0.5,0},{SCALE_HALF,0.5,SCALE_HALF})
    for i in -2..=2 {
        x:=f32(i)*20
        gaps:=[2]f32{-30,30} if i%%2==0 else [2]f32{-45,5}
        spans:=[3][2]f32{{-SCALE_HALF,gaps[0]-3},{gaps[0]+3,gaps[1]-3},{gaps[1]+3,SCALE_HALF}}
        for span in spans {
            nav_test_box(f,{x,1,(span[0]+span[1])*0.5},{0.3,1,(span[1]-span[0])*0.5})
        }
    }
}

@(private="file")
scale_step :: proc(f:^Nav_Test,r:^Scale_Result) {
    clear(&f.nav_events.queue.items)
    now:=core.Time{tick=f.tick,seconds=f64(f.tick)/60,dt=1.0/60,playing=true}
    f.tick+=1
    nav_test_settle(f)
    for row in 0..<core.count(&f.transforms) {
        e:=core.entity_at(&f.transforms,row)
        pose:=mm.Transform(core.at(&f.transforms,row))
        if w:=core.edit(&f.worlds,e);w!=nil {w.transform=pose} else {core.add(&f.worlds,e,core.World_Transform{transform=pose})}
    }
    nav_test_settle(f)
    began:=time.tick_now()
    navigation_build(&f.nav,&f.builds,core.ref(&f.nav_settings),core.read(&f.bakes),core.ref(&f.state),&f.build_requests,core.read(&f.bounds),core.read(&f.areas),core.read(&f.links),core.read(&f.obstacles),core.read(&f.colliders),core.read(&f.volumes),core.read(&f.splines),now,core.read(&f.transforms),core.read(&f.parents),core.ref(&f.ground),core.ref(&f.sources),core.read(&f.nav_sources),core.read(&f.paths),{data=f},core.read(&f.references),core.read(&f.worlds),core.read(&f.ids),&f.app,&f.problems,core.read(&f.agents),core.read(&f.characters),core.read(&f.walks),core.read(&f.flights),core.read(&f.swims))
    built:=time.tick_now()
    navigation_agents(core.ref(&f.nav),&f.run,core.read(&f.agents),&f.paths,&f.nav_requests,&f.nav_events,&f.inputs,core.read(&f.links),core.read(&f.seats),core.ref(&f.seat_state),core.read(&f.characters),core.read(&f.loco_states),core.read(&f.colliders),core.read(&f.walks),core.read(&f.flights),core.read(&f.swims),core.read(&f.character_states),&f.bodies,core.read(&f.worlds),core.read(&f.obstacles),core.read(&f.volumes),core.read(&f.splines),&f.loco,core.ref(&f.state),core.ref(&f.builds),&f.fars,
        &f.roamings,&f.disabled,{&f.transforms,core.read(&f.parents),&f.places,&f.jumps},&f.requests,&f.nav_crossings,core.ref(&f.sources),now,&f.app.jobs,&f.problems)
    ended:=time.tick_now()
    nav_test_settle(f)
    if r!=nil {
        append(&r.build_ns,time.duration_nanoseconds(time.tick_diff(began,built)))
        append(&r.agents_ns,time.duration_nanoseconds(time.tick_diff(built,ended)))
    }
}

// What a save keeps of the agents and a load gives back: their entities with their
// Transform, Walk and Nav_Agent. Nav_Path is derived and the meshes, the routes and the
// builds are of the application or start again with the World.
@(private="file")
scale_reload :: proc(t:^testing.T,f:^Nav_Test,agents:[]Scale_Agent,r:^Scale_Result) {
    for agent in agents {core.remove(&f.paths,agent.entity)}
    nav_test_settle(f)
    r.tiles_built+=f.nav.stats.built
    navigation_free(&f.nav)
    builds_free(&f.builds)
    f.builds={}
    agents_free(&f.run)
    f.run={}
}

@(private="file")
scale_ask :: proc(f:^Nav_Test,c:Scale_Case,agents:[]Scale_Agent,targets:[]core.Entity,state:^u64,round,tick:int) {
    per:=max(len(agents)/SCALE_CLUSTERS,1)
    if c.ask==.Follow {
        for target,i in targets {
            core.edit(&f.transforms,target).position=scale_corner(i+2+round)
        }
    }
    for &agent,i in agents {
        cluster:=min(i/per,SCALE_CLUSTERS-1)
        switch c.ask {
        case .Own_Point: nav_move_to(&f.nav_requests,agent.entity,scale_point(state))
        case .Same_Point: nav_move_to(&f.nav_requests,agent.entity,scale_corner(cluster+2+round))
        case .Follow:
            // The target moved: its followers are asked nothing more, and plan again by themselves.
            if round==0 {nav_follow(&f.nav_requests,agent.entity,targets[cluster],1)}
            agent.goal=scale_corner(cluster+2+round)
        }
        agent.asked,agent.streak=tick,0
    }
}

@(private="file")
scale_hash :: proc(f:^Nav_Test,agents:[]Scale_Agent) -> (h:u64) {
    h=0x9e3779b97f4a7c15
    for agent in agents {
        pose,_:=core.get(&f.transforms,agent.entity)
        p,_:=core.get(&f.paths,agent.entity)
        position:=transmute([3]u32)pose.position
        h=base.hash_combine(h,u64(position.x)|u64(position.y)<<32)
        h=base.hash_combine(h,u64(position.z)|u64(p.state)<<32|u64(p.partial)<<40)
    }
    return
}

scale_run :: proc(t:^testing.T,c:Scale_Case,r:^Scale_Result) -> bool {
    // What the run records is not of what it measures.
    r.build_ns=make([dynamic]i64,0,SCALE_LIMIT)
    r.agents_ns=make([dynamic]i64,0,SCALE_LIMIT)
    r.hashes=make([dynamic]u64,0,SCALE_LIMIT)
    r.delays=make([dynamic]int,0,3*max(c.agents,1))
    outer:=context.allocator
    track:mem.Tracking_Allocator
    mem.tracking_allocator_init(&track,context.allocator)
    track.bad_free_callback=mem.tracking_allocator_bad_free_callback_add_to_array
    defer mem.tracking_allocator_destroy(&track)
    context.allocator=mem.tracking_allocator(&track)

    f:=new(Nav_Test)
    defer free(f)
    if !nav_test_init(t,f,c.threads) {return false}
    defer nav_test_destroy(f)
    profile:base.Profile
    if !base.profile_init(&profile,{threads=c.threads+1,zones_per_thread=1024}) {return false}
    defer base.profile_destroy(&profile)
    jobs.system_profile_set(&f.app.jobs,&profile)
    defer jobs.system_profile_set(&f.app.jobs,nil)

    f.settings={bodies=64,shapes=64,contacts=256,joints=4,characters=8}
    f.nav_settings.builds=16
    scale_collision(f)
    assets:host.Assets
    baked:=false
    defer if baked {host.assets_destroy(&assets)}
    // Before the run, each build is waited for: the meshes settle whatever the threads.
    f.builds.lockstep=true
    switch c.world {
    case .Loaded:
        nav_test_settled(t,f)
        f.time={dt=1.0/60,playing=true}
    case .Baked:
        nav_test_settled(t,f)
        // The test keeps the folder past this run: not in what the run counts.
        root:string
        {
            context.allocator=outer
            root=base.test_folder(t,"nav-scale")
        }
        if !testing.expect(t,host.assets_init(&assets,{root=root,capacity=8})) {return false}
        baked=true
        id:=base.Asset_Id{0x6e6176,1}
        bytes,error:=bake_bytes(&f.nav,id,&assets.types,allocator=context.temp_allocator)
        testing.expect_value(t,error,asset.Error.None)
        testing.expect_value(t,asset.registry_memory_set(&assets.registry,"scene.navmesh",bytes),asset.Error.None)
        f.app.assets=&assets
        core.add(&f.bakes,core.create(&f.entities),Navigation_Bake{asset=id})
        nav_test_settle(f)
        // A world that loads the scene: nothing built, the bake named.
        navigation_free(&f.nav)
        builds_free(&f.builds)
        f.builds={}
        f.time={dt=1.0/60,playing=true}
    case .Streaming:
        f.nav_settings.resident=SCALE_REACH
        f.sources.items[0]={position={0,0,0}}
        f.sources.count=1
        f.time={dt=1.0/60,playing=true}
        // The physics takes the collision; the builds have seen nothing yet, and nothing asks for them.
        f.unasked=true
        nav_test_step(f)
    }
    f.builds.lockstep=false
    f.nav_settings.builds=4
    built_before:=f.nav.stats.built
    started:=time.tick_now()

    state:=SCALE_SEED
    agents:=make([]Scale_Agent,c.agents)
    defer delete(agents)
    for &agent in agents {agent.asked=-1}
    targets:[SCALE_CLUSTERS]core.Entity
    least:=c.ticks if c.ticks>0 else SCALE_TICKS
    world_bytes:=track.current_memory_allocated
    changed:=0
    zones_seen:u64
    zone_buffer:[512]base.Profile_Zone
    frame_began:=time.tick_now()
    for tick in 0..<SCALE_LIMIT {
        allocations_before,bytes_before:=track.total_allocation_count,track.total_memory_allocated
        if tick==1 {
            // Every agent comes in this tick.
            per:=max(len(agents)/SCALE_CLUSTERS,1)
            side:=1
            for side*side<per {side+=1}
            for &agent,i in agents {
                at:[3]f32
                switch c.layout {
                case .Dispersed: at=scale_point(&state)
                case .Concentrated:
                    cluster,slot:=min(i/per,SCALE_CLUSTERS-1),i%per
                    at=scale_corner(cluster)+{(f32(slot%side)-f32(side)*0.5)*0.8,0,(f32(slot/side)-f32(side)*0.5)*0.8}
                }
                e:=core.create(&f.entities)
                core.add(&f.transforms,e,core.Transform{at,1,{1,1,1}})
                core.add(&f.walks,e,locomotion.WALK_DEFAULT)
                core.add(&f.agents,e,NAV_AGENT_DEFAULT)
                agent={entity=e,asked=-1}
            }
            if c.ask==.Follow {
                for &target,i in targets {
                    target=core.create(&f.entities)
                    core.add(&f.transforms,target,core.Transform{scale_corner(i+2),1,{1,1,1}})
                }
            }
            nav_test_settle(f)
            scale_ask(f,c,agents,targets[:],&state,0,tick)
            changed=tick
        }
        if tick==SCALE_RETARGET {
            r.superseded+=r.unserved
            scale_ask(f,c,agents,targets[:],&state,1,tick)
            changed=tick
        }
        if c.reload>0 && tick==c.reload {
            r.superseded+=r.unserved
            scale_reload(t,f,agents,r)
            // The game asks again what it had asked: the goals are not saved.
            again:=SCALE_SEED+u64(tick)
            if c.ask==.Follow {
                for &agent,i in agents {
                    nav_follow(&f.nav_requests,agent.entity,targets[min(i/max(len(agents)/SCALE_CLUSTERS,1),SCALE_CLUSTERS-1)],1)
                    agent.asked,agent.streak=tick,0
                }
            } else {scale_ask(f,c,agents,targets[:],&again,1 if tick>=SCALE_RETARGET else 0,tick)}
            changed=tick
        }
        scale_step(f,r)
        r.ticks=tick+1
        count,next,_:=base.profile_read_since(&profile,jobs.OWNER,zones_seen,zone_buffer[:])
        zones_seen=next
        tick_zones:[5]i64
        for zone in zone_buffer[:count] {
            at:=-1
            switch zone.name {
            case "navigation.corridors": at=0
            case "navigation.search": at=1
            case "navigation.avoid": at=2
            case "navigation.move": at=3
            case "navigation.far": at=4
            }
            if at>=0 {r.zones[at]+=zone.duration;r.zone_allocations[at]+=zone.allocations;tick_zones[at]+=zone.duration}
        }
        if spent:=r.agents_ns[len(r.agents_ns)-1];spent>r.worst_ns {r.worst_ns,r.worst_zones=spent,tick_zones}
        if tick==SCALE_RETARGET {r.retarget_zones=tick_zones}
        waiting,asked:=0,0
        for &agent in agents {
            p,_:=core.get(&f.paths,agent.entity)
            if p.state==.Waiting {
                waiting+=1
                agent.streak+=1
                r.longest_wait=max(r.longest_wait,agent.streak)
            } else {
                agent.streak=0
                if agent.asked>=0 && (c.ask!=.Follow || p.goal==agent.goal) {
                    if agent.asked==SCALE_RETARGET {r.retarget_delay=max(r.retarget_delay,tick-agent.asked)}
                    append(&r.delays,tick-agent.asked)
                    agent.asked=-1
                }
            }
            if agent.asked>=0 {asked+=1}
        }
        r.waiting_peak=max(r.waiting_peak,waiting)
        r.queue_peak=max(r.queue_peak,f.run.waiting_count)
        r.waiting_end,r.queue_end,r.unserved=waiting,f.run.waiting_count,asked
        for event in f.nav_events.queue.items {if event.kind==.Failed {r.failed_events+=1}}
        append(&r.hashes,scale_hash(f,agents))
        if tick>=changed+SCALE_WARM && tick>1 {
            allocated:=track.total_allocation_count-allocations_before
            r.stable_allocations+=allocated
            r.stable_bytes+=track.total_memory_allocated-bytes_before
            if allocated>0 {r.stable_ticks_allocating+=1}
        }
        if c.frame_ticks>0 && (tick+1)%c.frame_ticks==0 {
            // What is left of the frame is drawn: the jobs of the builds go on meanwhile.
            budget:=time.Duration(c.frame_ticks)*time.Second/60
            for time.tick_since(frame_began)<budget {time.sleep(200*time.Microsecond)}
            frame_began=time.tick_now()
        }
        if tick+1>=least && tick>max(SCALE_RETARGET,c.reload) && asked==0 {break}
        if time.tick_since(started)>SCALE_SECONDS*time.Second {
            r.aborted=true
            break
        }
    }
    for agent in agents {
        p,_:=core.get(&f.paths,agent.entity)
        #partial switch p.state {
        case .Arrived,.Arrived_Partial: r.arrived+=1
        case .Failed: r.failed+=1
        case .Moving,.Crossing: r.moving+=1
        }
        if route:=agent_route(&f.run,agent.entity);route!=nil {r.replans+=int(route.replans)}
    }
    for &problem in core.problems_list(&f.problems) {
        if core.problem_code(&problem)=="navigation.blocked" {r.blocked+=1}
    }
    r.total_allocations=track.total_allocation_count
    r.peak_bytes=track.peak_memory_allocated
    r.agents_bytes=track.current_memory_allocated-world_bytes
    r.tiles_built+=f.nav.stats.built
    if c.reload==0 {r.tiles_built-=built_before}
    testing.expectf(t,len(track.bad_free_array)==0,"%s: %d invalid frees",c.name,len(track.bad_free_array))
    return true
}

@(private="file")
scale_ms :: proc(ns:i64) -> f64 {return f64(ns)/1e6}

// The value below which the given share of a sorted list lies.
@(private="file")
scale_share :: proc(sorted:[]$T,share:f64) -> T {
    if len(sorted)==0 {return {}}
    return sorted[min(int(f64(len(sorted))*share),len(sorted)-1)]
}

scale_report :: proc(c:Scale_Case,r:^Scale_Result) {
    total:[dynamic]i64
    defer delete(total)
    build,agents:i64
    for ns,i in r.agents_ns {
        append(&total,ns+r.build_ns[i])
        build+=r.build_ns[i]
        agents+=ns
    }
    worst:=0
    for ns,i in total {if ns>total[worst] {worst=i}}
    slice.sort(total[:])
    slice.sort(r.delays[:])
    ticks:=f64(max(r.ticks,1))
    log.infof("F4|%s|agents=%d|layout=%v|ask=%v|world=%v|threads=%d|frame_ticks=%d|reload=%d|ticks=%d%s",c.name,c.agents,c.layout,c.ask,c.world,c.threads,c.frame_ticks,c.reload,r.ticks,"|ABORTED by the clock" if r.aborted else "")
    log.infof("F4|%s|cpu_ms tick mean=%.3f p50=%.3f p95=%.3f p99=%.3f max=%.3f at tick %d|build mean=%.3f|agents mean=%.3f (corridors %.3f, search %.3f, avoid %.3f, move %.3f, far %.3f)|total_ms=%.1f",
        c.name,scale_ms(build+agents)/ticks,scale_ms(scale_share(total[:],0.5)),scale_ms(scale_share(total[:],0.95)),scale_ms(scale_share(total[:],0.99)),scale_ms(scale_share(total[:],1)),worst,
        scale_ms(build)/ticks,scale_ms(agents)/ticks,scale_ms(r.zones[0])/ticks,scale_ms(r.zones[1])/ticks,scale_ms(r.zones[2])/ticks,scale_ms(r.zones[3])/ticks,scale_ms(r.zones[4])/ticks,scale_ms(build+agents))
    log.infof("F4|%s|slowest_agents_tick_ms %.3f (corridors %.3f, search %.3f, avoid %.3f, move %.3f, far %.3f)",
        c.name,scale_ms(r.worst_ns),scale_ms(r.worst_zones[0]),scale_ms(r.worst_zones[1]),scale_ms(r.worst_zones[2]),scale_ms(r.worst_zones[3]),scale_ms(r.worst_zones[4]))
    log.infof("F4|%s|delay_ticks requests=%d mean=%.1f p95=%d max=%d (%.0f ms)|unserved=%d|longest_wait=%d|queue peak=%d end=%d|waiting peak=%d end=%d",
        c.name,len(r.delays),scale_mean(r.delays[:]),scale_share(r.delays[:],0.95),scale_share(r.delays[:],1),f64(scale_share(r.delays[:],1))*1000/60,r.unserved,r.longest_wait,r.queue_peak,r.queue_end,r.waiting_peak,r.waiting_end)
    log.infof("F4|%s|retarget max_ticks=%d corridors_ms=%.3f search_ms=%.3f superseded=%d",
        c.name,r.retarget_delay,scale_ms(r.retarget_zones[0]),scale_ms(r.retarget_zones[1]),r.superseded)
    log.infof("F4|%s|end arrived=%d moving=%d failed=%d|failed_events=%d blocked=%d replans=%d|tiles_built=%d",
        c.name,r.arrived,r.moving,r.failed,r.failed_events,r.blocked,r.replans,r.tiles_built)
    log.infof("F4|%s|memory peak=%.2f MiB agents=%.2f MiB|allocations total=%d stable=%d (%d bytes, %d ticks; corridors %d, search %d, avoid %d, move %d, far %d in all ticks)",
        c.name,f64(r.peak_bytes)/(1<<20),f64(r.agents_bytes)/(1<<20),r.total_allocations,r.stable_allocations,r.stable_bytes,r.stable_ticks_allocating,
        r.zone_allocations[0],r.zone_allocations[1],r.zone_allocations[2],r.zone_allocations[3],r.zone_allocations[4])
}

@(private="file")
scale_mean :: proc(values:[]int) -> f64 {
    if len(values)==0 {return 0}
    sum:=0
    for v in values {sum+=v}
    return f64(sum)/f64(len(values))
}

// The first tick two runs differ in; -1: none up to the shorter of them.
scale_diverge :: proc(a,b:^Scale_Result) -> int {
    for i in 0..<min(len(a.hashes),len(b.hashes)) {if a.hashes[i]!=b.hashes[i] {return i}}
    return -1
}

@(private="file")
scale_compare :: proc(what:string,a,b:^Scale_Result) {
    at:=scale_diverge(a,b)
    if at<0 {
        log.infof("F4|%s|determinism same by tick over %d ticks",what,min(len(a.hashes),len(b.hashes)))
    } else {
        log.infof("F4|%s|determinism DIFFERS from tick %d of %d",what,at,min(len(a.hashes),len(b.hashes)))
    }
}

SCALE_COUNTS :: [4]int{0,100,500,1000}

// A shape of crowd at each count, in a world all built: once on one thread, where the CPU
// of the tick is all of it, and once with threads, which must give the same by tick.
@(private="file")
scale_loaded :: proc(t:^testing.T,name:string,layout:Scale_Layout,ask:Scale_Ask,ticks:int) {
    for count in SCALE_COUNTS {
        c:=Scale_Case{name=fmt.tprintf("loaded.%s.%d",name,count),agents=count,layout=layout,ask=ask,world=.Loaded,ticks=ticks}
        r,threaded:Scale_Result
        if !scale_run(t,c,&r) {return}
        scale_report(c,&r)
        c.threads=4
        c.name=fmt.tprintf("loaded.%s.%d.threads4",name,count)
        if scale_run(t,c,&threaded) {
            scale_report(c,&threaded)
            scale_compare(fmt.tprintf("loaded.%s.%d threads 0 vs 4",name,count),&r,&threaded)
        }
        scale_result_free(&r);scale_result_free(&threaded)
        free_all(context.temp_allocator)
    }
}

// The queue of the searches: every agent its own point.
@(test)
bench_scale_queue_dispersed :: proc(t:^testing.T) {scale_loaded(t,"queue.dispersed",.Dispersed,.Own_Point,0)}
@(test)
bench_scale_queue_concentrated :: proc(t:^testing.T) {scale_loaded(t,"queue.concentrated",.Concentrated,.Own_Point,0)}

// Groups that go to one place by its point or by following a target.
// 10 s, for them to crowd where they arrive.
@(test)
bench_scale_group_point :: proc(t:^testing.T) {scale_loaded(t,"group.point",.Concentrated,.Same_Point,600)}
@(test)
bench_scale_group_point_dispersed :: proc(t:^testing.T) {scale_loaded(t,"group.point.dispersed",.Dispersed,.Same_Point,600)}
@(test)
bench_scale_group_follow :: proc(t:^testing.T) {scale_loaded(t,"group.follow",.Concentrated,.Follow,600)}
@(test)
bench_scale_group_follow_dispersed :: proc(t:^testing.T) {scale_loaded(t,"group.follow.dispersed",.Dispersed,.Follow,600)}

// The same after a save and a load in the middle of the run: the meshes build again, or
// come from their bake, and the game asks again. Twice: the same by tick.
@(private="file")
scale_reloaded :: proc(t:^testing.T,world:Scale_World) {
    for count in SCALE_COUNTS {
        c:=Scale_Case{name=fmt.tprintf("reload.%v.queue.dispersed.%d",world,count),agents=count,layout=.Dispersed,ask=.Own_Point,world=world,reload=180}
        r,again:Scale_Result
        if !scale_run(t,c,&r) {return}
        scale_report(c,&r)
        if scale_run(t,c,&again) {scale_compare(fmt.tprintf("%s run vs run",c.name),&r,&again)}
        scale_result_free(&r);scale_result_free(&again)
        free_all(context.temp_allocator)
    }
}
@(test)
bench_scale_reload_built :: proc(t:^testing.T) {scale_reloaded(t,.Loaded)}
@(test)
bench_scale_reload_baked :: proc(t:^testing.T) {scale_reloaded(t,.Baked)}

// Agents that come to a world with no tile built: the tiles build on their way and around
// the source, or come from the bake.
@(private="file")
scale_late :: proc(t:^testing.T,world:Scale_World) {
    for count in SCALE_COUNTS {
        c:=Scale_Case{name=fmt.tprintf("late.%v.queue.dispersed.%d",world,count),agents=count,layout=.Dispersed,ask=.Own_Point,world=world}
        r:Scale_Result
        if !scale_run(t,c,&r) {return}
        scale_report(c,&r)
        scale_result_free(&r)
        free_all(context.temp_allocator)
    }
}
@(test)
bench_scale_late_streaming :: proc(t:^testing.T) {scale_late(t,.Streaming)}
@(test)
bench_scale_late_baked :: proc(t:^testing.T) {scale_late(t,.Baked)}

// The same with the builds on other threads, paced as frames drawn at 60 and at 30 Hz.
@(private="file")
scale_paced :: proc(t:^testing.T,world:Scale_World,count:int,ask:=Scale_Ask.Own_Point) {
    name:=fmt.tprintf("late.%v.queue.dispersed.%d",world,count)
    if world==.Loaded {name=fmt.tprintf("loaded.%v.dispersed.%d",ask,count)}
    results:[2]Scale_Result
    for frame_ticks,i in ([2]int{1,2}) {
        c:=Scale_Case{name=fmt.tprintf("%s.%dhz",name,60/frame_ticks),agents=count,layout=.Dispersed,ask=ask,world=world,threads=4,frame_ticks=frame_ticks}
        if !scale_run(t,c,&results[i]) {return}
        scale_report(c,&results[i])
    }
    scale_compare(fmt.tprintf("%s 60 Hz vs 30 Hz",name),&results[0],&results[1])
    if world==.Loaded {
        testing.expect_value(t,scale_diverge(&results[0],&results[1]),-1)
        for &r in results {
            testing.expect_value(t,r.ticks,SCALE_TICKS)
            testing.expect_value(t,len(r.delays),count*2)
            testing.expect_value(t,r.failed_events+r.blocked+r.queue_end+r.unserved,0)
            testing.expect_value(t,r.stable_allocations,0)
        }
    }
    scale_result_free(&results[0]);scale_result_free(&results[1])
}
@(test)
bench_scale_paced_groups_1000 :: proc(t:^testing.T) {
    for ask in Scale_Ask {scale_paced(t,.Loaded,1000,ask)}
}
@(test)
bench_scale_paced_streaming_100 :: proc(t:^testing.T) {scale_paced(t,.Streaming,100)}
@(test)
bench_scale_paced_streaming_1000 :: proc(t:^testing.T) {scale_paced(t,.Streaming,1000)}
@(test)
bench_scale_paced_baked_1000 :: proc(t:^testing.T) {scale_paced(t,.Baked,1000)}

}
