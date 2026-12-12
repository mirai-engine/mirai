package behavior

import "core:fmt"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"
import "mirai:core"
import "mirai:engine/save"
import "mirai:engine/scene"
import "mirai:host"
import "mirai:platform"
import "mirai:std/ai"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/serial"
import nav "plugins:navigation/runtime"
import phys "plugins:physics/runtime"

@(private)
@(test_world)
Crowd_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    disabled:core.Table(core.Disabled),
    worlds:core.Table(core.World_Transform),
    hierarchy:core.Hierarchy,
    propagation:core.Propagation,
    jumps:core.Jumps,
    time:core.Time,
    frame:core.Frame_Time,
    agents:core.Table(Mind_Agent),
    fars:core.Table(nav.Nav_Far),
    observers:core.Table(Perceiver),
    targets:core.Table(Perceivable),
    memories:core.Table(Perception),
    turns:Perceiving,
    events:Perception_Events,
    noises:Noises,
    wakes:Mind_Wakes,
    woken:Mind_Woken,
    sources:scene.Simulation_Sources,
}

@(private)
Crowd_Action :: enum u8 {First,Second}

@(private)
Crowd :: struct {
    world:Mind_World,
    w:^Crowd_World,
    settings:Behavior_Settings,
    physics:phys.Physics_State,
    minds:Minds,
    rows:Mind_Rows,
    sight:Sight,
    problems:core.Problems,
    tracker:^mem.Tracking_Allocator,
    cursor:u64,
    last,last_seen:[1000]int,
    served:[2][1000]bool,
    wait,gap,sight_gap,burst,decided,rays,wrong:int,
    stable:i64,
    trace,actions,choices,entries,decisions:[240]u64,
    changed:[1000]int,
    ns:[240]i64,
}

@(private)
crowd_think :: proc(t:^ai.Think(Crowd_Action)) {
    c:=(^Crowd)(t.user)
    w,e:=c.w,agent(t)
    i,tick:=int(core.id_of(&w.ids,e))-1,int(t.tick)
    c.decided+=1
    c.gap=max(c.gap,tick-c.last[i])
    c.last[i]=tick
    at,_:=core.get(&w.worlds,e)
    if far_of(core.read(&w.fars),e) && (!nav.nav_far_decide(w.time) || at.position.y!=f32(tick/30)) {c.wrong+=1}
    seen,ok:=perception_best(core.read(&w.memories),e,at.position)
    if !ok {return}
    which:=int(seen.position.z>0)
    ai.propose(t,Crowd_Action(which),1)
}

@(private)
crowd_tick :: proc(world,shared,_,app:rawptr) {
    c,w:=cast(^Crowd)shared,cast(^Crowd_World)world
    tick:=int(w.time.tick)
    if tick==121 {
        for &v,i in w.targets.values {
            if v.team!=0 {core.edit_dirty_at(&w.targets,i).team=3-v.team}
        }
        core.settle((^host.App)(app).info,w,nil)
    }
    w.sources.count=1
    c.decided=0
    before:=c.tracker.total_allocation_count
    start:=time.tick_now()
    perception_update(core.read(&w.observers),&w.memories,core.read(&w.targets),
        core.read(&w.worlds),core.ref(&c.settings),&w.turns,&c.sight,&w.noises,&w.events,
        core.ref(&c.physics),core.read(&w.fars),core.ref(&w.entities),w.time,&c.problems)
    core.settle((^host.App)(app).info,w,nil)
    view:=w.events
    core.events_read(&view.queue,&c.cursor)
    minds_wake(&w.woken,&w.wakes,core.ref(&view),{},core.ref(&w.entities),&c.problems)
    c.world={minds=&c.minds,agents=&w.agents,rows=&c.rows,worlds=core.read(&w.worlds),
        fars=core.read(&w.fars),woken=core.ref(&w.woken),sources=core.ref(&w.sources),
        settings=core.ref(&c.settings),problems=&c.problems,time=w.time}
    run :: proc(a:^ai.Act(Crowd_Action)) -> ai.Status {return .Running}
    acts:=[Crowd_Action]proc(a:^ai.Act(Crowd_Action))->ai.Status{.First=run,.Second=run}
    minds_tick(&c.world,"crowd",&acts,crowd_think)
    core.settle((^host.App)(app).info,w,nil)
    c.ns[tick-1]=i64(time.tick_since(start))
    if (tick-1)%120>=8 {c.stable+=c.tracker.total_allocation_count-before}
    c.burst=max(c.burst,c.decided)
    h:=base.hash_mix(u64(w.turns.next),u64(c.decided))
    rays:=0
    target:=(tick-1)/120
    for e,row in w.agents.entities {
        i:=int(core.id_of(&w.ids,e))-1
        m:=&w.agents.values[row].state
        if int(m.main.action)==target+1 && !c.served[target][i] {
            c.wait=max(c.wait,tick-1-120*target)
            c.served[target][i]=true
            if target==1 {c.changed[i]=tick}
        }
        // Saves can reorder tables and remap handles. Compare actions by persistent id.
        c.actions[tick-1]~=base.hash_mix(base.hash_mix(u64(i),u64(c.last[i])),m.main.entered<<16|u64(m.main.action))
        c.choices[tick-1]~=base.hash_mix(u64(i),u64(m.main.action))
        c.entries[tick-1]~=base.hash_mix(u64(i),m.main.entered)
        c.decisions[tick-1]~=base.hash_mix(u64(i),u64(c.last[i]))
        h=base.hash_mix(h,u64(i))
        h=base.hash_mix(h,u64(c.last[i]))
        h=base.hash_mix(h,m.main.entered<<16|u64(m.main.action))
        for o in perceived(&w.memories,e) {
            h=base.hash_mix(h,u64(core.id_of(&w.ids,core.Entity(o.subject))))
            h=base.hash_mix(h,o.last)
            if o.last==w.time.tick {
                if row<core.count(&w.agents) {rays+=1}
                c.sight_gap=max(c.sight_gap,tick-c.last_seen[i])
                c.last_seen[i]=tick
            }
        }
    }
    if rays>int(c.settings.rays) {c.wrong+=1}
    c.rays+=rays
    c.trace[tick-1]=h
    // Movement input from the section boundary, after the current decision.
    if nav.nav_far_step(w.time) {
        for e in w.fars.entities {core.edit_dirty(&w.transforms,e).position.y+=1}
        core.settle((^host.App)(app).info,w,nil)
        core.transforms_propagate(core.read(&w.transforms),core.ref(&w.hierarchy),&w.worlds,&w.propagation,&w.jumps,{phase=.Fixed})
        core.settle((^host.App)(app).info,w,nil)
    }
}

@(private)
crowd_run :: proc(t:^testing.T,p:^platform.Platform,n,groups,hz:int,far,reload:bool,trace,continuous:^[240]u64,changes:^[1000]int) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    c:=new(Crowd)
    defer free(c)
    c.settings,c.tracker=BEHAVIOR_SETTINGS_DEFAULT,&tracker
    defer minds_free(&c.minds)
    defer mind_rows_free(&c.rows)
    defer sight_free(&c.sight)
    if !testing.expect(t,phys.test_state_make(&c.physics)) {return}
    defer phys.state_destroy(&c.physics)
    fixed:=tracker.current_memory_allocated
    info,ok:=test_info(t,Crowd_World)
    if !ok {return}
    defer test_info_destroy(&info)
    info.loops[.Game][.Fixed]=crowd_tick
    app:=host.App{info=&info,platform=p,allocator=context.allocator,shared=c,tick_dt=1.0/60,max_ticks=4}
    defer delete(app.worlds)
    w:=cast(^Crowd_World)host.app_world_create(&app)
    if !testing.expect(t,w!=nil) {return}
    defer host.app_world_free(&app,w)
    c.w,w.time.tick=w,1
    rng:=mm.rng_make(42)
    for i in 0..<n+2*groups {
        e:=core.create(&w.entities)
        core.add(&w.ids,e,core.Id{base.Entity_Id(i+1)})
        pose:=core.TRANSFORM_IDENTITY
        pose.position.x=3000+f32(i%groups)*64
        if i<n {
            pose.position.x+=mm.random_range(&rng,-3,3)
            pose.position.z=mm.random_range(&rng,-3,3)
            watch:=PERCEIVER_DEFAULT
            watch.aware,watch.notices=20,2
            core.add(&w.observers,e,watch)
            core.add(&w.agents,e,Mind_Agent{mind=mind_name("crowd")})
            core.add(&w.targets,e,PERCEIVABLE_DEFAULT)
            if far {
                core.add(&w.disabled,e,core.Disabled{})
                core.add(&w.fars,e,nav.Nav_Far{speed=2})
            }
        } else {
            pose.position.z=-8 if i<n+groups else 8
            core.add(&w.targets,e,Perceivable{point=1,team=1 if i<n+groups else 2})
        }
        core.add(&w.transforms,e,pose)
    }
    core.settle(&info,w,nil)
    for half in 0..<2 {
        if half==1 && reload {
            before:=w.turns.next
            writer:serial.Writer
            serial.writer_init(&writer,0,context.allocator)
            defer serial.writer_destroy(&writer)
            ref:=host.app_world_ref(&app,w)
            if !testing.expect_value(t,save.capture(ref,nil,context.allocator,&writer),save.Error.None) {return}
            if !testing.expect_value(t,save.restore(ref,&app,serial.writer_bytes(&writer)),save.Error.None) {return}
            when #config(BEHAVIOR_SCALE,false) {
                fmt.printf("LOAD n=%d groups=%d far=%v hz=%d cursor=%d->%d restored_memories=%d\n",
                    n,groups,far,hz,before,w.turns.next,len(w.memories.entities))
            }
            c.cursor=0
            testing.expect_value(t,w.time.tick,u64(121))
            testing.expect_value(t,len(w.agents.entities),n)
        }
        core.transforms_propagate(core.read(&w.transforms),core.ref(&w.hierarchy),&w.worlds,&w.propagation,&w.jumps,{phase=.Late})
        core.settle(&info,w,nil)
        for _ in 0..<2*hz {
            platform.frame_begin(p)
            host.app_game_frame(&app,w,dt=f64(app.tick_dt)*f64(60/hz))
            core.events_age(&w.events.queue)
        }
        testing.expect_value(t,w.time.tick,u64(1+(half+1)*120))
    }
    missed:=0
    for i in 0..<n {
        for j in 0..<2 {if !c.served[j][i] {missed+=1}}
        c.gap=max(c.gap,240-c.last[i])
        c.sight_gap=max(c.sight_gap,240-c.last_seen[i])
    }
    testing.expect_value(t,missed,0)
    testing.expect_value(t,c.wrong,0)
    testing.expect_value(t,c.problems.count,0)
    testing.expect_value(t,c.stable,i64(0))
    testing.expect(t,c.gap<=30 && c.sight_gap<=30 && c.wait<30)
    if hz==60 {trace^=c.trace} else {testing.expect(t,trace^==c.trace,"decision or sight changed with frame cadence")}
    if far {
        if !reload {continuous^=c.actions}
        else {testing.expect(t,continuous^==c.actions,"far movement and decisions diverged across a save")}
    }
    if !reload {changes^=c.changed}
    earlier,later,max_delay,first,last:=0,0,0,0,0
    for tick,i in c.changed[:n] {
        if first==0 || tick<first {first=tick}
        last=max(last,tick)
        if tick<changes[i] {earlier+=1}
        if tick>changes[i] {later+=1}
        max_delay=max(max_delay,abs(tick-changes[i]))
    }
    if n>0 {
        testing.expect(t,last<=121+(n+int(c.settings.rays)-1)/int(c.settings.rays))
        for agent in w.agents.values {testing.expect_value(t,int(agent.state.main.action),2)}
    }
    when #config(BEHAVIOR_SCALE,false) {
        fmt.printf("ENTRY n=%d groups=%d far=%v load=%v hz=%d first=%d last=%d earlier=%d later=%d max_delta=%d choices=%x entries=%x decisions=%x\n",
            n,groups,far,reload,hz,first,last,earlier,later,max_delay,base.hash64(slice.to_bytes(c.choices[:])),
            base.hash64(slice.to_bytes(c.entries[:])),base.hash64(slice.to_bytes(c.decisions[:])))
    }
    late:=0
    for ns in c.ns {if ns>1_000_000_000/60 {late+=1}}
    slice.sort(c.ns[:])
    fmt.printf("F4 n=%d groups=%d far=%v load=%v hz=%d p50/p95/p99/max_us=%d/%d/%d/%d bytes=%d peak=%d alloc=%d wait=%d gap=%d sight_gap=%d missed=%d burst=%d rays=%d over_16ms=%d actions=%x hash=%x\n",
        n,groups,far,reload,hz,c.ns[119]/1000,c.ns[227]/1000,c.ns[237]/1000,c.ns[239]/1000,
        tracker.current_memory_allocated-fixed,tracker.peak_memory_allocated-fixed,c.stable,c.wait,c.gap,c.sight_gap,missed,c.burst,c.rays,late,base.hash64(slice.to_bytes(c.actions[:])),base.hash64(slice.to_bytes(c.trace[:])))
}

@(test)
crowds_receive_both_targets_at_either_frame_rate :: proc(t:^testing.T) {
    p,err:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,err,platform.Error.None) {return}
    defer platform.destroy(p)
    sizes:=[]int{100}
    when #config(BEHAVIOR_SCALE,false) {sizes=[]int{0,100,500,1000}}
    for n in sizes {
        for groups in ([2]int{min(n,1),n/10}) {
            if groups==0 && n!=0 {continue}
            for far in ([2]bool{false,true}) {
                continuous:[240]u64
                changes:[1000]int
                for reload in ([2]bool{false,true}) {
                    trace:[240]u64
                    for hz in ([2]int{60,30}) {crowd_run(t,p,n,groups,hz,far,reload,&trace,&continuous,&changes)}
                }
            }
            if n==0 {break}
        }
    }
}

// The memory of a crowd whose entire roster is in sight, in the order a full
// scan would give. When the first team switches, the new subjects can only
// displace the old ones after those have lost some confidence.
@(test)
far_sight_keeps_the_same_subjects_as_a_full_scan :: proc(t:^testing.T) {
    w:=new(Crowd_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    rng:=mm.rng_make(42)
    n:=40
    when #config(BEHAVIOR_SCALE,false) {n=1000}
    for i in 0..<n {
        e:=core.create(&w.entities)
        at:=mm.Vec3{mm.random_range(&rng,-4,4),0,mm.random_range(&rng,-4,4)}
        core.add(&w.worlds,e,core.World_Transform{transform={position=at,rotation=1,scale=1}})
        core.add(&w.observers,e,Perceiver{sight=20,angle=mm.PI,eyes=1.6,notices=1,forget=8})
        core.add(&w.targets,e,PERCEIVABLE_DEFAULT)
        core.add(&w.memories,e,Perception{})
        core.add(&w.fars,e,nav.Nav_Far{})
        core.add(&w.disabled,e,core.Disabled{})
    }
    test_world_settle(w)
    problems:core.Problems
    sight:Sight
    defer sight_free(&sight)
    expected:=make([]ai.Perception_Memory,n)
    defer delete(expected)
    for tick in ([4]u64{1,31,61,91}) {
        if tick==61 {
            for e in w.targets.entities[:ai.PERCEPTION_CAPACITY] {
                target:=cast(^Perceivable)core.raw_edit(core.raw(&w.targets),type_info_of(Perceivable),e)
                target.team=1
            }
            test_world_settle(w)
        }
        now:=core.Time{tick=tick,dt=1.0/60,playing=true}
        start:=time.tick_now()
        perception_update(core.read(&w.observers),&w.memories,core.read(&w.targets),
            core.read(&w.worlds),{},&w.turns,&sight,&w.noises,&w.events,{},core.read(&w.fars),
            core.ref(&w.entities),now,&problems)
        test_world_settle(w)
        elapsed:=time.tick_since(start)
        when #config(BEHAVIOR_SCALE,false) {
            fmt.printf("F4 all-to-all n=%d tick=%d us=%d events=%d\n",n,tick,i64(elapsed/time.Microsecond),len(w.events.items))
        }
        for e,i in w.memories.entities {
            for subject,j in w.targets.entities {
                if e==subject || w.targets.values[j].team!=0 {continue}
                at,_:=core.get(&w.worlds,subject)
                ai.memory_perceive(&expected[i],u64(subject),at.position,.Sight,1,tick)
            }
            ai.memory_forget(&expected[i],tick,now.dt,8,nil)
            if !testing.expect(t,w.memories.values[i].memory==expected[i]) {return}
        }
    }
}
