package behavior

import "core:mem"
import "core:testing"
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
    mind_states:core.Table(Mind_State),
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

CROWD_MAX :: 32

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
    last,last_seen:[CROWD_MAX]int,
    served:[2][CROWD_MAX]bool,
    wait,gap,sight_gap,wrong:int,
    stable:i64,
    trace,actions:[240]u64,
}

@(private)
crowd_think :: proc(t:^ai.Think(Crowd_Action)) {
    c:=(^Crowd)(t.user)
    w,e:=c.w,agent(t)
    i,tick:=int(core.id_of(&w.ids,e))-1,int(t.tick)
    c.gap=max(c.gap,tick-c.last[i])
    c.last[i]=tick
    at,_:=core.get(&w.worlds,e)
    if far_of(core.read(&w.fars),e) && (!nav.nav_far_decide(w.time) || at.position.y!=f32(tick/30)) {c.wrong+=1}
    seen,ok:=perception_best(core.read(&w.memories),e,at.position)
    if !ok {return}
    ai.propose(t,Crowd_Action(int(seen.position.z>0)),1)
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
    before:=c.tracker.total_allocation_count
    perception_update(core.read(&w.observers),&w.memories,core.read(&w.targets),
        core.read(&w.worlds),core.ref(&c.settings),&w.turns,&c.sight,&w.noises,&w.events,
        core.ref(&c.physics),core.read(&w.fars),core.ref(&w.entities),w.time,&c.problems,{})
    core.settle((^host.App)(app).info,w,nil)
    view:=w.events
    core.events_read(&view.queue,&c.cursor)
    minds_wake(&w.woken,&w.wakes,core.ref(&view),{},core.ref(&w.entities),&c.problems,
        core.read(&w.agents),&w.mind_states)
    core.settle((^host.App)(app).info,w,nil)
    c.world={minds=&c.minds,agents=&w.agents,mind_states=&w.mind_states,rows=&c.rows,worlds=core.read(&w.worlds),
        fars=core.read(&w.fars),woken=core.ref(&w.woken),sources=core.ref(&w.sources),
        settings=core.ref(&c.settings),problems=&c.problems,time=w.time}
    run :: proc(a:^ai.Act(Crowd_Action)) -> ai.Status {return .Running}
    acts:=[Crowd_Action]proc(a:^ai.Act(Crowd_Action))->ai.Status{.First=run,.Second=run}
    minds_run(c,"crowd",&acts,crowd_think)
    core.settle((^host.App)(app).info,w,nil)
    if (tick-1)%120>=8 {c.stable+=c.tracker.total_allocation_count-before}
    h:=u64(w.turns.next)
    rays:=0
    target:=(tick-1)/120
    for e,row in w.agents.entities {
        i:=int(core.id_of(&w.ids,e))-1
        m:=&w.mind_states.values[core.raw_row(core.raw(&w.mind_states),e)].state
        if int(m.main.action)==target+1 && !c.served[target][i] {
            c.wait=max(c.wait,tick-1-120*target)
            c.served[target][i]=true
        }
        // Saves can reorder tables and remap handles. Compare actions by persistent id.
        c.actions[tick-1]~=base.hash_mix(base.hash_mix(u64(i),u64(c.last[i])),m.main.entered<<16|u64(m.main.action))
        h=base.hash_mix(base.hash_mix(base.hash_mix(h,u64(i)),u64(c.last[i])),m.main.entered<<16|u64(m.main.action))
        for o in perceived(&w.memories,e) {
            h=base.hash_mix(base.hash_mix(h,u64(core.id_of(&w.ids,core.Entity(o.subject)))),o.last)
            if o.last==w.time.tick {
                if row<core.count(&w.agents) {rays+=1}
                c.sight_gap=max(c.sight_gap,tick-c.last_seen[i])
                c.last_seen[i]=tick
            }
        }
    }
    if rays>int(c.settings.rays) {c.wrong+=1}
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
crowd_run :: proc(t:^testing.T,p:^platform.Platform,hz:int,far,reload:bool,trace,continuous:^[240]u64) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    c:=new(Crowd)
    defer free(c)
    c.settings,c.tracker=BEHAVIOR_SETTINGS_DEFAULT,&tracker
    c.settings.rays=8 // saturate the ray budget with 32 observers
    defer {minds_free(&c.minds);mind_rows_free(&c.rows);sight_free(&c.sight)}
    if !testing.expect(t,phys.test_state_make(&c.physics)) {return}
    defer phys.physics_state_free(&c.physics)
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
    groups:=4
    for i in 0..<CROWD_MAX+2*groups {
        e:=core.create(&w.entities)
        core.add(&w.ids,e,core.Id{base.Entity_Id(i+1)})
        pose:=core.TRANSFORM_IDENTITY
        pose.position.x=3000+f32(i%groups)*64
        if i<CROWD_MAX {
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
            pose.position.z=-8 if i<CROWD_MAX+groups else 8
            core.add(&w.targets,e,Perceivable{point=1,team=1 if i<CROWD_MAX+groups else 2})
        }
        core.add(&w.transforms,e,pose)
    }
    core.settle(&info,w,nil)
    for half in 0..<2 {
        if half==1 && reload {
            writer:serial.Writer
            serial.writer_init(&writer,0,context.allocator)
            defer serial.writer_destroy(&writer)
            ref:=host.app_world_ref(&app,w)
            if !testing.expect_value(t,save.capture(ref,nil,context.allocator,&writer),save.Error.None) {return}
            if !testing.expect_value(t,save.restore(ref,&app,serial.writer_bytes(&writer)),save.Error.None) {return}
            c.cursor=0
            testing.expect_value(t,w.time.tick,u64(121))
            testing.expect_value(t,len(w.agents.entities),CROWD_MAX)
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
    for i in 0..<CROWD_MAX {
        for j in 0..<2 {if !c.served[j][i] {missed+=1}}
        c.gap=max(c.gap,240-c.last[i])
        c.sight_gap=max(c.sight_gap,240-c.last_seen[i])
    }
    testing.expect_value(t,missed,0)
    testing.expect_value(t,c.wrong,0)
    testing.expect_value(t,c.problems.count,0)
    testing.expect_value(t,c.stable,i64(0))
    testing.expect(t,c.gap<=30 && c.sight_gap<=30 && c.wait<30)
    for agent in w.mind_states.values {testing.expect_value(t,int(agent.state.main.action),2)}
    if hz==60 && !reload {trace^=c.trace} else if !reload {testing.expect(t,trace^==c.trace,"decision or sight changed with frame cadence")}
    if far {
        if !reload {continuous^=c.actions}
        else {testing.expect(t,continuous^==c.actions,"far movement and decisions diverged across a save")}
    }
}

// Local and far crowds match tick-for-tick at 60 and 30 Hz under a saturated ray
// budget with zero steady allocations, and far groups survive save/restore intact.
@(test)
crowds_receive_both_targets_at_either_frame_rate :: proc(t:^testing.T) {
    p,err:=platform.create({headless=true,fixed_dt=1.0/60,pacing=platform.Frame_Pacing{}})
    if !testing.expect_value(t,err,platform.Error.None) {return}
    defer platform.destroy(p)
    local_trace,far_trace,far_actions:[240]u64
    crowd_run(t,p,60,false,false,&local_trace,&far_actions)
    crowd_run(t,p,30,false,false,&local_trace,&far_actions)
    crowd_run(t,p,60,true,false,&far_trace,&far_actions)
    crowd_run(t,p,30,true,false,&far_trace,&far_actions)
    crowd_run(t,p,60,true,true,&far_trace,&far_actions)
}

// The memory of a crowd whose entire roster is in sight matches a full scan,
// including after the first team switches.
@(test)
far_sight_keeps_the_same_subjects_as_a_full_scan :: proc(t:^testing.T) {
    w:=new(Crowd_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    rng:=mm.rng_make(42)
    n:=40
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
        perception_update(core.read(&w.observers),&w.memories,core.read(&w.targets),
            core.read(&w.worlds),{},&w.turns,&sight,&w.noises,&w.events,{},core.read(&w.fars),
            core.ref(&w.entities),now,&problems,{})
        test_world_settle(w)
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

// Near the players, whatever the rays of a tick, what each remembers and whose turn is next are those of a scan of
// every Perceivable in table order, for narrow cones, those past a half turn and those with `aware`.
@(test)
near_sight_keeps_the_turns_and_the_subjects_of_a_full_scan :: proc(t:^testing.T) {
    N :: 150 // more than a word of marks
    Case :: struct {rays:i32,area:f32}
    for c in ([]Case{{7,30},{200,30},{100000,30},{200,120},{100000,120}}) {
        w:=new(Crowd_World)
        defer free(w)
        if !test_world_init(t,w) {return}
        defer test_world_destroy(w)
        rng:=mm.rng_make(11)
        angles:=[?]f32{0.2,1,2.5,mm.PI}
        for i in 0..<N {
            e:=core.create(&w.entities)
            at:=mm.Vec3{mm.random_range(&rng,-c.area,c.area),0,mm.random_range(&rng,-c.area,c.area)}
            turned:=mm.quat_axis_angle({0,1,0},mm.random_range(&rng,-3,3))
            core.add(&w.worlds,e,core.World_Transform{transform={position=at,rotation=turned,scale=1}})
            // Eyes and points at one height, two teams.
            core.add(&w.observers,e,Perceiver{sight=20,angle=angles[i%4],eyes=1,aware=5 if i%3==0 else 0,notices=Teams(1<<uint(i%2)),forget=0.1})
            core.add(&w.targets,e,Perceivable{point=1,team=Team(i/7%2)})
            core.add(&w.memories,e,Perception{})
        }
        test_world_settle(w)
        problems:core.Problems
        sight:Sight
        defer sight_free(&sight)
        physics:phys.Physics_State
        settings:=BEHAVIOR_SETTINGS_DEFAULT
        settings.rays=c.rays
        expected:=make([]Perception,N)
        defer delete(expected)
        turn:=0
        for tick in u64(1)..=40 {
            for &world,i in w.worlds.values {
                world.rotation=mm.quat_axis_angle({0,1,0},f32(i%5)*0.03)*world.rotation
                world.position.x+=f32(i%3-1)*0.1
            }
            now:=core.Time{tick=tick,dt=1.0/60,playing=true}
            perception_update(core.read(&w.observers),&w.memories,core.read(&w.targets),core.read(&w.worlds),core.ref(&settings),
                &w.turns,&sight,&w.noises,&w.events,core.ref(&physics),core.read(&w.fars),core.ref(&w.entities),now,&problems,{})
            test_world_settle(w)
            left:=int(c.rays)
            for k in 0..<N {
                if left<=0 {break}
                row:=(turn+k)%N
                mine,p:=&expected[row],w.observers.values[row]
                pose:=w.worlds.values[row]
                from:=mine.next
                mine.next=0
                for target in int(from)..<N {
                    if target==row || u32(p.notices)&(1<<u32(w.targets.values[target].team))==0 {continue}
                    subject,at:=u64(w.targets.entities[target]),w.worlds.values[target].position
                    keep:=f32(1)
                    if o:=ai.memory_find(&mine.memory,subject);o!=nil && .Sight in o.senses {keep=SIGHT_KEEP}
                    eye,point:=pose.position+{0,1,0},at+{0,1,0}
                    if !ai.sight_in_cone(eye,mm.quat_forward(pose.rotation),point,p.sight*keep,p.angle*keep) &&
                       !(p.aware>0 && ai.sight_in_cone(eye,{0,0,-1},point,p.aware,mm.PI)) {continue}
                    if left==0 {mine.next=u32(target);break}
                    left-=1
                    ai.memory_perceive(&mine.memory,subject,at,.Sight,1,tick)
                }
                if left<=0 {turn=row if mine.next!=0 else (row+1)%N if k+1<N else turn}
                ai.memory_forget(&mine.memory,tick,now.dt,p.forget,nil)
            }
            for p,i in w.memories.values {
                if !testing.expectf(t,p.memory==expected[i].memory && p.next==expected[i].next,"%v, tick %d, observer %d",c,tick,i) {return}
            }
            testing.expect_value(t,int(w.turns.next),turn)
        }
        testing.expect_value(t,problems.count,0)
    }
}
