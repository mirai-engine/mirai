package behavior

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:slice"
import "core:testing"
import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:engine/volume"
import "mirai:std/ai"
import mm "mirai:std/math"
import nav "plugins:navigation/runtime"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

// Counts what is asked of it and gives nothing: a tick that must not allocate runs with it.
@(private="file")
refusing_allocator :: proc(calls:^int) -> runtime.Allocator {
    return {procedure=proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
        if mode==.Query_Features || mode==.Query_Info {return nil,.Mode_Not_Implemented}
        (^int)(data)^+=1
        return nil,.Out_Of_Memory
    },data=calls}
}

// Serves the requests left in served from the allocator of the test and refuses the rest.
@(private="file")
serving_allocator :: proc(served:^int,owner:runtime.Allocator) -> runtime.Allocator {
    Serving :: struct {served:^int,owner:runtime.Allocator}
    serving:=new(Serving,context.temp_allocator)
    serving^={served,owner}
    return {procedure=proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
        serving:=(^Serving)(data)
        if mode==.Alloc || mode==.Alloc_Non_Zeroed || mode==.Resize || mode==.Resize_Non_Zeroed {
            if serving.served^<=0 {return nil,.Out_Of_Memory}
            serving.served^-=1
        }
        return serving.owner.procedure(serving.owner.data,mode,size,alignment,old_memory,old_size,loc)
    },data=serving}
}

// What the tests of this file tick: the tables and the storages of a World
// that the minds, the perception, the places and the smart objects read.
@(private)
@(test_world)
Behavior_World :: struct {
    using world:Test_World,
    mind_agents:core.Table(Mind_Agent),
    perceivers:core.Table(Perceiver),
    perceptions:core.Table(Perception),
    perceivables:core.Table(Perceivable),
    results:core.Table(Place_Result),
    objects:core.Table(Smart_Object),
    states:core.Table(Smart_State),
    worlds:core.Table(core.World_Transform),
    paths:core.Table(nav.Nav_Path),
    fars:core.Table(nav.Nav_Far),
    agents:core.Table(nav.Nav_Agent),
    characters:core.Table(phys.Character),
    patrols:core.Table(Patrol),
    splines:core.Table(volume.Spline),
    walks:core.Table(locomotion.Walk),
    swims:core.Table(locomotion.Swim),
    turns:Perceiving,
    noises:Noises,
    events:Perception_Events,
    settings:Behavior_Settings,
    requests:Place_Requests,
    uses:Smart_Uses,
    claims:Claims,
    moves:nav.Nav_Requests,
    navigation:nav.Navigation,
    physics:phys.Physics_State,
    sources:scene.Simulation_Sources,
}

// A world whose perceivers look: with what the application keeps for them.
@(private="file")
Sight_World :: struct {
    using behavior:Behavior_World,
    sight:Sight,
    problems:core.Problems,
}

@(private="file")
sight_world_destroy :: proc(f:^Sight_World) {
    sight_free(&f.sight)
    test_world_destroy(&f.behavior)
}

@(private="file")
Count_Act :: enum u8 {Count}

// The context of a mind, as the generated step of a mind makes it: Mind_World first.
@(private="file")
Counting :: struct {
    world:Mind_World,
    near,far,entered:int,
}

@(private="file")
counting_think :: proc(t:^ai.Think(Count_Act)) {ai.propose(t,.Count,1)}

// Counts its entries, near and far (what it claims lasts longer), and ends on
// its first Update.
@(private="file")
counting_act :: proc(a:^ai.Act(Count_Act)) -> ai.Status {
    c:=(^Counting)(a.user)
    if a.phase!=.Enter {return .Success}
    c.entered+=1
    if a.lease>1 {c.far+=1} else {c.near+=1}
    return .Running
}

@(private="file")
COUNTING_ACTS := [Count_Act]proc(a:^ai.Act(Count_Act)) -> ai.Status{.Count=counting_act}

// A mind registers by name when its agents tick; a name it cannot hold
// registers nothing, and the agents of a name no mind declares are a problem
// that says what to fix.
@(test)
minds_register_by_name_and_tick_their_agents :: proc(t:^testing.T) {
    minds:=new(Minds)
    defer {minds_free(minds);free(minds)}
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    a,b,lost:=core.create(&world.entities),core.create(&world.entities),core.create(&world.entities)
    core.add(&world.mind_agents,a,Mind_Agent{mind=mind_name("counter")})
    core.add(&world.mind_agents,b,Mind_Agent{mind=mind_name("counter")})
    core.add(&world.mind_agents,lost,Mind_Agent{mind=mind_name("nobody")})
    test_world_settle(&world)
    c:=Counting{world={minds=minds,agents=&world.mind_agents,time={tick=1,dt=1.0/60,playing=true}}}
    minds_tick(&c.world,"counter",&COUNTING_ACTS,counting_think)
    testing.expect_value(t,c.entered,2)
    for name in ([]string{"counter","","a name far too long for a mind"}) {mind_register(minds,name,Count_Act)}
    testing.expect(t,len(minds.entries)==1 && mind_of(minds,mind_name("counter")).actions==Count_Act && mind_of(minds,mind_name("other"))==nil)
    problems:core.Problems
    minds_unknown(core.ref(minds),core.read(&world.mind_agents),c.world.time,&problems)
    testing.expect(t,core.problem_find(&problems,lost,"behavior.mind")!=nil && core.problem_find(&problems,a,"behavior.mind")==nil)
}

// With Mind_Rows a mind registers the first time it ticks in a world and
// visits only its own rows, grouped again when an agent changes its mind: the
// row stays with its old mind until that exits what it ran.
@(test)
a_mind_visits_its_own_rows_and_follows_a_change_of_mind :: proc(t:^testing.T) {
    minds:=new(Minds)
    defer {minds_free(minds);free(minds)}
    rows:Mind_Rows
    defer mind_rows_free(&rows)
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    a,other,b:=core.create(&world.entities),core.create(&world.entities),core.create(&world.entities)
    core.add(&world.mind_agents,a,Mind_Agent{mind=mind_name("counter")})
    core.add(&world.mind_agents,other,Mind_Agent{mind=mind_name("other")})
    core.add(&world.mind_agents,b,Mind_Agent{mind=mind_name("counter")})
    test_world_settle(&world)
    row :: proc(world:^Behavior_World,e:core.Entity) -> i32 {return i32(core.row_of(&world.mind_agents,e))}
    c:=Counting{world={minds=minds,agents=&world.mind_agents,rows=&rows,time={tick=1,dt=1.0/60,playing=true}}}
    minds_tick(&c.world,"counter",&COUNTING_ACTS,counting_think)
    testing.expect_value(t,c.entered,2)
    testing.expect(t,len(minds.entries)==1 && len(rows.names)==1 && !rows.stale)
    testing.expect(t,slice.equal(rows.rows[0][:],[]i32{row(&world,a),row(&world,b)}))
    testing.expect(t,slice.equal(rows.loose[:],[]i32{row(&world,other)}))
    // Registered in this world: a tick does not register it again.
    minds_free(minds)
    core.edit(&world.mind_agents,other).mind=mind_name("counter")
    core.edit(&world.mind_agents,a).mind=mind_name("other")
    test_world_settle(&world)
    c.world.time.tick=2
    minds_tick(&c.world,"counter",&COUNTING_ACTS,counting_think)
    testing.expect_value(t,len(minds.entries),0)
    testing.expect(t,slice.equal(rows.rows[0][:],[]i32{row(&world,a),row(&world,other),row(&world,b)}))
    none:Mind_Name
    testing.expect(t,world.mind_agents.values[row(&world,a)].owner==none && rows.stale,"its old mind exited what it ran")
    test_world_settle(&world)
    c.world.time.tick=3
    minds_tick(&c.world,"counter",&COUNTING_ACTS,counting_think)
    testing.expect(t,slice.equal(rows.rows[0][:],[]i32{row(&world,other),row(&world,b)}))
    testing.expect(t,slice.equal(rows.loose[:],[]i32{row(&world,a)}) && !rows.stale)
}

// A mind decides in a world that plays, and a tick that runs again from a copy
// (a replay of the history) decides again as it did the first time; a world
// that does not play decides nothing.
@(test)
the_mind_of_an_agent_decides_again_in_a_resimulation :: proc(t:^testing.T) {
    minds:=new(Minds)
    defer {minds_free(minds);free(minds)}
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    e:=core.create(&world.entities)
    core.add(&world.mind_agents,e,Mind_Agent{mind=mind_name("hunter")})
    test_world_settle(&world)
    c:=Counting{world={minds=minds,agents=&world.mind_agents,time={tick=1,dt=1.0/60,playing=true}}}
    minds_tick(&c.world,"hunter",&COUNTING_ACTS,counting_think)
    testing.expect(t,c.entered==1)
    // It ends and enters again.
    c.world.time.tick=2
    minds_tick(&c.world,"hunter",&COUNTING_ACTS,counting_think)
    testing.expect_value(t,c.entered,2)
    kept:=world.mind_agents.values[0].state
    c.world.time={tick=3,dt=1.0/60}
    minds_tick(&c.world,"hunter",&COUNTING_ACTS,counting_think)
    testing.expect_value(t,world.mind_agents.values[0].state.ticks,kept.ticks)
    testing.expect_value(t,c.entered,2)
    c.world.time.playing=true
    minds_tick(&c.world,"hunter",&COUNTING_ACTS,counting_think)
    first,entered:=world.mind_agents.values[0].state,c.entered
    testing.expect(t,first.ticks>kept.ticks)
    core.edit_at(&world.mind_agents,0).state=kept
    c.entered=2
    c.world.time.resimulating=true
    minds_tick(&c.world,"hunter",&COUNTING_ACTS,counting_think)
    testing.expect_value(t,world.mind_agents.values[0].state.ticks,first.ticks)
    testing.expect_value(t,c.entered,entered)
}

// An agent far from the players is off with its rows, and its mind decides
// on, at the steps of what is far, holding what it claims until its next
// tick; its move actions read where navigation took it.
@(test)
the_mind_of_an_agent_far_ticks_at_the_steps_of_what_is_far :: proc(t:^testing.T) {
    minds:=new(Minds)
    defer {minds_free(minds);free(minds)}
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    near,far,dormant:=core.create(&world.entities),core.create(&world.entities),core.create(&world.entities)
    for e in ([3]core.Entity{near,far,dormant}) {
        core.add(&world.mind_agents,e,Mind_Agent{mind=mind_name("counter")})
        core.add(&world.paths,e,nav.Nav_Path{state=.Arrived,class=-1})
    }
    core.add(&world.fars,far,nav.Nav_Far{arrived=true})
    test_world_settle(&world)
    // Off: the far one as navigation leaves it, the dormant one as a section that sleeps.
    for e in ([2]core.Entity{far,dormant}) {core.disable(&world.mind_agents,e);core.disable(&world.paths,e)}
    core.disable(&world.fars,far)
    test_world_settle(&world)
    c:=Counting{world={minds=minds,agents=&world.mind_agents,paths=core.read(&world.paths),fars=core.read(&world.fars),claims=&world.claims}}
    calls:=0
    for tick in u64(0)..<60 {
        // Its ticks after the first, which registers the mind, do not allocate.
        saved:=context.allocator
        if tick>0 {context.allocator=refusing_allocator(&calls)}
        c.world.time={tick=tick,dt=1.0/60,seconds=f64(tick)/60,playing=true}
        minds_tick(&c.world,"counter",&COUNTING_ACTS,counting_think)
        context.allocator=saved
    }
    testing.expect_value(t,calls,0)
    testing.expect_value(t,c.near,60)
    testing.expect_value(t,c.far,2)
    // Its actions read its path, off as it is: navigation says it arrived.
    ctx:=ai.Mind_Context{user=&c.world,holder=u64(far),reservations=&world.claims.reservations}
    testing.expect_value(t,path_status(&ctx),ai.Status.Success)
    testing.expect_value(t,world.mind_agents.values[core.raw_row(core.raw(&world.mind_agents),dormant)].state.ticks,0)
    // What a far agent claims lasts until its next decision, half a second later.
    a:=ai.Act(Count_Act){ctx=&ctx,frame=&world.mind_agents.values[0].state.main}
    ctx.tick,ctx.lease=100,31
    testing.expect(t,ai.claim(&a,7,1,1))
    testing.expect(t,!ai.reserve_open(&world.claims.reservations,{7,1},u64(near),1,130) && ai.reserve_open(&world.claims.reservations,{7,1},u64(near),1,132))
}

@(private="file")
Hold_Act :: enum u8 {Hold}

// Counts, by the index of its entity, the decisions of each agent, the tick
// of its first and the ticks its action ran.
@(private="file")
Holding :: struct {
    world:Mind_World,
    thinks,runs:[8]int,
    first:[8]u64,
}

@(private="file")
holding_think :: proc(t:^ai.Think(Hold_Act)) {
    c,i:=(^Holding)(t.user),core.entity_index(agent(t))%len(Holding{}.thinks)
    if c.thinks[i]==0 {c.first[i]=t.tick}
    c.thinks[i]+=1
    ai.propose(t,.Hold,1)
}

// Holds a claim of its own for as long as it runs.
@(private="file")
holding_act :: proc(a:^ai.Act(Hold_Act)) -> ai.Status {
    if a.phase==.Enter && !ai.claim(a,1000+u64(core.entity_index(agent(a))),1,1) {return .Failure}
    if a.phase!=.Exit {(^Holding)(a.user).runs[core.entity_index(agent(a))%len(Holding{}.runs)]+=1}
    return .Running
}

@(private="file")
HOLDING_ACTS := [Hold_Act]proc(a:^ai.Act(Hold_Act)) -> ai.Status{.Hold=holding_act}

// An agent decides less often the farther it is from the simulation sources,
// on the ticks of its phase, while its action runs every tick: what it claims
// lasts while it runs, a copy of the world decides the same ticks, and without
// sources every agent decides every tick. A position, a source or a setting that is not a number
// stays in range, and the ticks after the first do not allocate.
@(test)
a_mind_decides_less_often_far_from_the_sources :: proc(t:^testing.T) {
    minds:=new(Minds)
    defer {minds_free(minds);free(minds)}
    world,copied:Behavior_World
    if !test_world_init(t,&world) || !test_world_init(t,&copied) {return}
    defer test_world_destroy(&world)
    defer test_world_destroy(&copied)
    nan:=f32(0h7FC00000)
    // A source at the origin; within 2 near every tick, at 4.5 near every 4, unplaced every tick.
    world.settings.think_near,world.settings.think_slowest=10,6.0/60
    world.sources.items[0]={position={0,0,0}}
    world.sources.count=1
    near,far,lost,nowhere:=placed(&world,{5,0,0}),placed(&world,{0,0,45}),placed(&world,{nan,0,0}),core.create(&world.entities)
    for e in ([]core.Entity{near,far,lost,nowhere}) {core.add(&world.mind_agents,e,Mind_Agent{mind=mind_name("holder")})}
    test_world_settle(&world)
    run :: proc(w:^Behavior_World,minds:^Minds,from,to:u64) -> (c:Holding,calls:int) {
        c.world={minds=minds,agents=&w.mind_agents,worlds=core.read(&w.worlds),claims=&w.claims,sources=core.ref(&w.sources),settings=core.ref(&w.settings)}
        for tick in from..<to {
            saved:=context.allocator
            if tick>from {context.allocator=refusing_allocator(&calls)}
            c.world.time={tick=tick,dt=1.0/60,playing=true}
            minds_tick(&c.world,"holder",&HOLDING_ACTS,holding_think)
            context.allocator=saved
        }
        return
    }
    c,calls:=run(&world,minds,1,9)
    testing.expect_value(t,calls,0)
    Want :: struct {e:core.Entity,thinks:int}
    for want in ([]Want{{near,8},{far,2},{lost,1},{nowhere,8}}) {
        i:=core.entity_index(want.e)
        testing.expectf(t,c.thinks[i]==want.thinks,"%v thinks %d times",want.e,c.thinks[i])
        testing.expectf(t,c.runs[i]==int(9-c.first[i]),"%v runs %d ticks from tick %d",want.e,c.runs[i],c.first[i])
    }
    // Its claim holds between its decisions, as its action runs: nobody else takes it.
    decided:=0
    for tick in u64(9)..<13 {
        h,_:=run(&world,minds,tick,tick+1)
        decided+=h.thinks[core.entity_index(far)]
        testing.expectf(t,!ai.reserve_open(&world.claims.reservations,{1000+u64(core.entity_index(far)),1},999,1,tick+1),"tick %d",tick)
    }
    testing.expect_value(t,decided,1)
    // A copy decides the same ticks as the world it was copied from.
    testing.expect(t,test_world_copy(&copied,&world))
    a,_:=run(&world,minds,13,40)
    b,_:=run(&copied,minds,13,40)
    testing.expect(t,a.thinks==b.thinks && len(world.mind_agents.values)==len(copied.mind_agents.values))
    for agent,row in world.mind_agents.values {testing.expectf(t,agent==copied.mind_agents.values[row],"row %d",row)}
    // Without sources, or with a near that is not a number, all decide every tick.
    for edit in 0..<2 {
        if edit==0 {world.sources.count=0} else {world.sources.count,world.settings.think_near=1,nan}
        c,_=run(&world,minds,40,44)
        for e in ([]core.Entity{near,far,lost,nowhere}) {testing.expectf(t,c.thinks[core.entity_index(e)]==4,"%d: %v",edit,e)}
    }
}

@(private="file")
Alarm_Act :: enum u8 {Idle,React}

// Counts the decisions of one agent and the tick it reacted at.
@(private="file")
Alarmed :: struct {
    world:Mind_World,
    alarm:bool,
    thinks:int,
    reacted:u64,
}

@(private="file")
alarmed_think :: proc(t:^ai.Think(Alarm_Act)) {
    c:=(^Alarmed)(t.user)
    c.thinks+=1
    ai.propose(t,.Idle,1)
    if c.alarm {ai.propose(t,.React,5)}
}

// Idles committed to 2, which only something scored above it interrupts.
@(private="file")
alarmed_act :: proc(a:^ai.Act(Alarm_Act)) -> ai.Status {
    if a.phase==.Enter && a.action==.Idle {ai.commit(a,2)}
    if a.phase==.Enter && a.action==.React {(^Alarmed)(a.user).reacted=a.tick}
    return .Running
}

@(private="file")
ALARMED_ACTS := [Alarm_Act]proc(a:^ai.Act(Alarm_Act)) -> ai.Status{.Idle=alarmed_act,.React=alarmed_act}

// A far agent that thinks once every 4 ticks thinks at the very tick it is
// woken (it noticed someone, navigation told it about its path, or the game
// woke it), interrupting its committed action for what scores higher, and at
// its own cadence again from the next tick. The ticks after the first do not
// allocate.
@(test)
a_woken_mind_thinks_at_once_whatever_its_cadence :: proc(t:^testing.T) {
    Wake_By :: enum u8 {Noticed,Navigation,Game,Nobody}
    for by in Wake_By {
        minds:=new(Minds)
        defer {minds_free(minds);free(minds)}
        world:Behavior_World
        if !test_world_init(t,&world) {return}
        defer test_world_destroy(&world)
        world.settings.think_near,world.settings.think_slowest=10,6.0/60
        world.sources.items[0]={position={0,0,0}}
        world.sources.count=1
        e:=placed(&world,{0,0,45})
        core.add(&world.mind_agents,e,Mind_Agent{mind=mind_name("alarmed")})
        test_world_settle(&world)
        woken:Mind_Woken
        defer delete(woken.bits)
        wakes:Mind_Wakes
        defer delete(wakes.queue.items)
        if !testing.expect(t,reserve(&wakes.queue.items,4)==nil) {return}
        c:=Alarmed{world={minds=minds,agents=&world.mind_agents,worlds=core.read(&world.worlds),sources=core.ref(&world.sources),settings=core.ref(&world.settings),woken=core.ref(&woken)}}
        // Its phase: its index; its period 4. The tick it is woken is not one of its own.
        due :: proc(e:core.Entity,tick:u64) -> bool {return ai.cadence_due(tick,u64(core.entity_index(e)),4)}
        at:=u64(9)
        for due(e,at-1) || due(e,at) || due(e,at+1) {at+=1}
        calls:=0
        thinks:[3]int // before, at and after the tick it is woken
        later:=0      // in the 4 ticks after those: its own cadence
        for tick in u64(1)..<at+6 {
            noticed:Perception_Events
            paths:nav.Nav_Events
            defer delete(noticed.items)
            defer delete(paths.items)
            if tick==at {
                c.alarm=true
                switch by {
                case .Noticed: core.push(&noticed.queue,Perception_Event{kind=.Noticed,perceiver=e,subject=e})
                case .Navigation: core.push(&paths.queue,nav.Nav_Event{kind=.Arrived,entity=e})
                case .Game: wake(&wakes,e)
                case .Nobody:
                }
            }
            saved:=context.allocator
            if tick>1 {context.allocator=refusing_allocator(&calls)}
            minds_wake(&woken,&wakes,core.ref(&noticed),core.ref(&paths),core.ref(&world.entities),nil)
            c.world.time={tick=tick,dt=1.0/60,playing=true}
            before:=c.thinks
            minds_tick(&c.world,"alarmed",&ALARMED_ACTS,alarmed_think)
            context.allocator=saved
            if tick>=at-1 && tick<=at+1 {thinks[tick-(at-1)]=c.thinks-before}
            if tick>at+1 {later+=c.thinks-before}
        }
        testing.expectf(t,calls==0,"%v: %d allocations",by,calls)
        testing.expectf(t,later==1,"%v: %d thinks in 4 ticks after",by,later)
        if by==.Nobody {
            testing.expectf(t,thinks=={0,0,0} && c.reacted>at+1,"%v: %v, reacted at %d",by,thinks,c.reacted)
            continue
        }
        testing.expectf(t,thinks=={0,1,0} && c.reacted==at,"%v: thinks %v, reacted at %d, woken at %d",by,thinks,c.reacted,at)
        testing.expectf(t,!mind_woken(&woken,e),"%v: the wake lasts its tick",by)
    }
}

@(private="file")
Hand_Act :: enum u8 {Hold,Other}

// What the agent's two minds did, in order: the mind (0 or 1), the action,
// the phase and the tick.
@(private="file")
Handing :: struct {
    world:Mind_World,
    log:[dynamic]Hand_Call,
}

@(private="file")
Hand_Call :: struct {mind:int,action:Hand_Act,phase:ai.Phase,cause:ai.Exit_Cause,tick:u64}

@(private="file")
hand_think :: proc(t:^ai.Think(Hand_Act)) {ai.propose(t,.Hold,1)}

@(private="file")
hand_log :: proc(a:^ai.Act(Hand_Act),mind:int) -> ai.Status {
    c:=(^Handing)(a.user)
    append(&c.log,Hand_Call{mind,a.action,a.phase,a.cause,a.tick})
    if a.phase==.Enter && !ai.claim(a,500+u64(mind),1,1) {return .Failure}
    return .Running
}

@(private="file")
FIRST_ACTS := [Hand_Act]proc(a:^ai.Act(Hand_Act)) -> ai.Status{.Hold=proc(a:^ai.Act(Hand_Act)) -> ai.Status {return hand_log(a,0)},.Other=nil}
@(private="file")
SECOND_ACTS := [Hand_Act]proc(a:^ai.Act(Hand_Act)) -> ai.Status{.Hold=proc(a:^ai.Act(Hand_Act)) -> ai.Status {return hand_log(a,1)},.Other=nil}

// An agent whose Mind_Agent.mind changes while its old mind runs an action
// (a boss that turns to its next phase): the old mind exits it (Aborted),
// releasing its claim and forgetting its state, before the new one enters
// its own action, in the same tick when the new mind ticks after the old one
// and at the next otherwise; the new one never runs the old one's action. A
// state of a mind that no longer ticks in the world is forgotten.
@(test)
a_mind_change_exits_the_old_action_before_the_new_mind_runs :: proc(t:^testing.T) {
    Case :: struct {rows,second_first:bool,enters:u64}
    cases:=[]Case{
        {rows=true,second_first=false,enters=3},
        {rows=true,second_first=true,enters=4},
        {rows=false,second_first=false,enters=3},
        {rows=false,second_first=true,enters=4},
    }
    for k in cases {
        minds:=new(Minds)
        defer {minds_free(minds);free(minds)}
        rows:Mind_Rows
        defer mind_rows_free(&rows)
        world:Behavior_World
        if !test_world_init(t,&world) {return}
        defer test_world_destroy(&world)
        e:=core.create(&world.entities)
        core.add(&world.mind_agents,e,Mind_Agent{mind=mind_name("first")})
        test_world_settle(&world)
        c:=Handing{world={minds=minds,agents=&world.mind_agents,claims=&world.claims}}
        defer delete(c.log)
        if k.rows {c.world.rows=&rows}
        for tick in u64(1)..=4 {
            if tick==3 {
                core.edit(&world.mind_agents,e).mind=mind_name("second")
                test_world_settle(&world)
            }
            c.world.time={tick=tick,dt=1.0/60,playing=true}
            if k.second_first {minds_tick(&c.world,"second",&SECOND_ACTS,hand_think)}
            minds_tick(&c.world,"first",&FIRST_ACTS,hand_think)
            if !k.second_first {minds_tick(&c.world,"second",&SECOND_ACTS,hand_think)}
        }
        want:=[]Hand_Call{
            {0,.Hold,.Enter,.Success,1},{0,.Hold,.Update,.Success,2},
            {0,.Hold,.Exit,.Aborted,3},{1,.Hold,.Enter,.Success,k.enters},
        }
        logged:=c.log[:]
        if k.enters==3 {want=want[:4]}
        got:=make([dynamic]Hand_Call,context.temp_allocator)
        for call in logged {if call.phase!=.Update || call.mind==0 {append(&got,call)}}
        testing.expectf(t,slice.equal(got[:],want),"%v: %v",k,got[:])
        agent:=world.mind_agents.values[0]
        testing.expectf(t,agent.owner==mind_name("second") && agent.state.main.reserved.target==501,"%v: %v",k,agent.owner)
        testing.expectf(t,agent.state.exited==0 && agent.state.exits_seen==0,"%v: it forgot the exits of the first mind",k)
        testing.expectf(t,ai.reserve_count(&world.claims.reservations,{500,1},4)==0,"%v: the claim of the first mind is released",k)
    }
    // An owner that does not tick in the world: forgotten without its procedures, its claim released.
    minds:=new(Minds)
    defer {minds_free(minds);free(minds)}
    rows:Mind_Rows
    defer mind_rows_free(&rows)
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    e:=core.create(&world.entities)
    core.add(&world.mind_agents,e,Mind_Agent{mind=mind_name("second"),owner=mind_name("gone")})
    test_world_settle(&world)
    if !testing.expect(t,ai.reserve_take(&world.claims.reservations,{900,1},u64(e),1,1,10)) {return}
    m:=&core.edit(&world.mind_agents,e).state
    m.main={action=2,reserved={900,1}}
    test_world_settle(&world)
    c:=Handing{world={minds=minds,agents=&world.mind_agents,claims=&world.claims,rows=&rows}}
    defer delete(c.log)
    for tick in u64(1)..=2 {
        c.world.time={tick=tick,dt=1.0/60,playing=true}
        minds_tick(&c.world,"second",&SECOND_ACTS,hand_think)
    }
    testing.expect(t,len(c.log)==1 && c.log[0]=={1,.Hold,.Enter,.Success,2},"it waits a tick for every mind to tick, then forgets")
    testing.expect(t,ai.reserve_count(&world.claims.reservations,{900,1},2)==0)
}

// A game declares as many minds as it needs: each registers and groups its
// own rows, past the 16 a fixed table held.
@(test)
twenty_minds_register_and_tick_their_own_agents :: proc(t:^testing.T) {
    MINDS :: 20
    minds:=new(Minds)
    defer {minds_free(minds);free(minds)}
    rows:Mind_Rows
    defer mind_rows_free(&rows)
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    names:[MINDS]string
    agents:[MINDS]core.Entity
    for i in 0..<MINDS {
        names[i]=fmt.tprintf("mind%d",i)
        agents[i]=core.create(&world.entities)
        core.add(&world.mind_agents,agents[i],Mind_Agent{mind=mind_name(names[i])})
    }
    test_world_settle(&world)
    c:=Counting{world={minds=minds,agents=&world.mind_agents,rows=&rows}}
    calls:=0
    for tick in u64(1)..=3 {
        saved:=context.allocator
        if tick>1 {context.allocator=refusing_allocator(&calls)}
        c.world.time={tick=tick,dt=1.0/60,playing=true}
        for name in names {minds_tick(&c.world,name,&COUNTING_ACTS,counting_think)}
        context.allocator=saved
    }
    testing.expect_value(t,calls,0)
    testing.expect_value(t,c.entered,3*MINDS) // it enters, and ends at each Update and enters again
    testing.expect(t,len(minds.entries)==MINDS && len(rows.names)==MINDS && len(rows.loose)==0)
    for name,i in names {
        slot:=mind_rows_index(&rows,mind_name(name))
        testing.expectf(t,slot==i && slice.equal(rows.rows[slot][:],[]i32{i32(core.row_of(&world.mind_agents,agents[i]))}),"%s",name)
        testing.expectf(t,mind_of(minds,mind_name(name))!=nil && world.mind_agents.values[i].owner==mind_name(name),"%s",name)
    }
}

@(private="file")
Wide_Act :: enum u8 {
    A0,A1,A2,A3,A4,A5,A6,A7,A8,A9,A10,A11,A12,A13,A14,A15,
    A16,A17,A18,A19,A20,A21,A22,A23,A24,A25,A26,A27,A28,A29,A30,Last,
}

// A mind of as many actions as ai.MIND_ACTIONS registers each by name for the editor.
@(test)
a_mind_of_many_actions_names_each :: proc(t:^testing.T) {
    minds:Minds
    defer minds_free(&minds)
    testing.expect(t,mind_register(&minds,"wide",Wide_Act))
    entry:=mind_of(&minds,mind_name("wide"))
    if !testing.expect(t,entry!=nil) {return}
    testing.expect_value(t,mind_action_name(entry,u16(Wide_Act.Last)),"Last")
    testing.expect_value(t,mind_action_name(entry,u16(Wide_Act.A16)),"A16")
}

@(private="file")
Move_Act :: enum u8 {Move}

// Walking and chasing ask navigation, read where the agent got and stop it
// when they end; a chase follows the new target when it changes.
@(test)
move_actions_ask_navigation_and_read_where_the_agent_got :: proc(t:^testing.T) {
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    e,prey,other:=core.create(&world.entities),core.create(&world.entities),core.create(&world.entities)
    core.add(&world.paths,e,nav.Nav_Path{state=.Waiting})
    test_world_settle(&world)
    w:=Mind_World{requests=&world.moves,paths=core.read(&world.paths)}
    ctx:=ai.Mind_Context{user=&w,holder=u64(e)}
    memory:[ai.MIND_WORDS]u64
    a:=ai.Act(Move_Act){ctx=&ctx,phase=.Enter,memory=memory[:]}
    last :: proc(world:^Behavior_World) -> nav.Nav_Request {return world.moves.queue.items[len(world.moves.queue.items)-1]}
    testing.expect_value(t,move_act(&a,{1,2,3}),ai.Status.Running)
    testing.expect(t,len(world.moves.queue.items)==1 && last(&world).kind==.Move_To && last(&world).point=={1,2,3})
    a.phase=.Update
    testing.expect_value(t,move_act(&a,{}),ai.Status.Running)
    core.edit(&world.paths,e).state=.Arrived
    testing.expect_value(t,move_act(&a,{}),ai.Status.Success)
    core.edit(&world.paths,e).partial=true
    testing.expect_value(t,path_status(&a),ai.Status.Failure)
    a.phase,a.cause=.Exit,.Aborted
    move_act(&a,{})
    testing.expect(t,last(&world).kind==.Stop)
    // A chase follows its target, and the other one when the target changes.
    core.edit(&world.paths,e)^={state=.Moving}
    Chase :: struct {phase:ai.Phase,target:core.Entity,status:ai.Status,asks:bool,kind:nav.Nav_Request_Kind,of:core.Entity}
    asked:=len(world.moves.queue.items)
    for c in ([]Chase{{.Enter,prey,.Running,true,.Follow,prey},{.Update,prey,.Running,false,{},{}},{.Update,other,.Running,true,.Follow,other},{.Update,core.NONE,.Failure,false,{},{}},{.Exit,other,.Success,true,.Stop,{}}}) {
        a.phase=c.phase
        testing.expect_value(t,chase_act(&a,c.target,1),c.status)
        if !c.asks {
            testing.expect_value(t,len(world.moves.queue.items),asked)
            continue
        }
        asked=len(world.moves.queue.items)
        testing.expect(t,last(&world).kind==c.kind && (c.of==core.NONE || last(&world).target==c.of))
    }
    core.edit(&world.paths,e).state=.Failed
    a.phase=.Update
    testing.expect_value(t,chase_act(&a,other,1),ai.Status.Failure)
}

// A patrol walks the points of a Spline from the one after where it is
// nearest, on to the next when it arrives or cannot get there, back and forth,
// around or once; it follows the path when it moves or is edited, stands at a
// path of one point, keeps a crossing when it is interrupted and fails with a
// problem without a path to walk. An agent without a mind walks it by itself.
@(test)
patrols_walk_the_points_of_their_spline :: proc(t:^testing.T) {
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    e,route:=core.create(&world.entities),core.create(&world.entities)
    line:=volume.Spline{count=3,points={0={position={0,0,0},width=1},1={position={0,0,-4},width=1},2={position={0,0,-8},width=1}}}
    core.add(&world.paths,e,nav.Nav_Path{})
    core.add(&world.worlds,e,core.World_Transform{transform={{5,0,3},mm.QUAT_IDENTITY,{1,1,1}}})
    core.add(&world.worlds,route,core.World_Transform{transform={{5,0,0},mm.QUAT_IDENTITY,{1,1,1}}})
    core.add(&world.splines,route,line)
    core.add(&world.patrols,e,Patrol{path=route,mode=.Back_And_Forth})
    test_world_settle(&world)
    problems:core.Problems
    w:=Mind_World{requests=&world.moves,paths=core.read(&world.paths),worlds=core.read(&world.worlds),patrols=&world.patrols,splines=core.read(&world.splines),problems=&problems}
    ctx:=ai.Mind_Context{user=&w,holder=u64(e)}
    memory:[ai.MIND_WORDS]u64
    a:=ai.Act(Move_Act){ctx=&ctx,memory=memory[:]}
    Step :: struct {name:string,phase:ai.Phase,state:nav.Nav_State,edit:proc(w:^Behavior_World,e,route:core.Entity),status:ai.Status,goal:[3]f32,asks:bool}
    move :: proc(w:^Behavior_World,e,route:core.Entity) {core.edit(&w.worlds,route).position.x=6}
    once :: proc(w:^Behavior_World,e,route:core.Entity) {core.edit(&w.patrols,e).mode=.Once}
    loop :: proc(w:^Behavior_World,e,route:core.Entity) {core.edit(&w.patrols,e).mode=.Loop}
    shorten :: proc(w:^Behavior_World,e,route:core.Entity) {core.edit(&w.splines,route).count=1}
    lost :: proc(w:^Behavior_World,e,route:core.Entity) {
        nan:=f32(0)
        core.edit(&w.splines,route).points[0].position.y=nan/nan
    }
    for c in ([]Step{
        {"from the nearest, the next",.Enter,.Idle,nil,.Running,{5,0,-4},true},
        {"walking",.Update,.Moving,nil,.Running,{},false},
        {"its path moved",.Update,.Moving,move,.Running,{6,0,-4},true},
        {"there",.Update,.Arrived,nil,.Running,{6,0,-8},true},
        {"and back",.Update,.Arrived,nil,.Running,{6,0,-4},true},
        {"one it cannot get to",.Update,.Failed,nil,.Running,{6,0,0},true},
        {"and forth again",.Update,.Arrived,nil,.Running,{6,0,-4},true},
        {"around",.Update,.Arrived,loop,.Running,{6,0,-8},true},
        {"from the last to the first",.Update,.Arrived,nil,.Running,{6,0,0},true},
        {"once to the last",.Update,.Arrived,once,.Running,{6,0,-4},true},
        {"at the end",.Update,.Arrived,nil,.Running,{6,0,-8},true},
        {"ended",.Update,.Arrived,nil,.Success,{},false},
        {"edited to one point: to it",.Update,.Arrived,shorten,.Running,{6,0,0},true},
        {"and stands there",.Update,.Arrived,loop,.Running,{},false},
        {"a point not a number",.Update,.Arrived,lost,.Failure,{},false},
    }) {
        if c.edit!=nil {c.edit(&world,e,route)}
        core.edit(&world.paths,e).state=c.state
        core.edit(&world.paths,e).goal=world.moves.queue.items[len(world.moves.queue.items)-1].point if len(world.moves.queue.items)>0 else {}
        asked:=len(world.moves.queue.items)
        a.phase=c.phase
        testing.expectf(t,patrol_act(&a)==c.status,"%s: its status",c.name)
        asks:=len(world.moves.queue.items)>asked
        testing.expectf(t,asks==c.asks && (!asks || world.moves.queue.items[asked].point==c.goal),"%s: asked %v",c.name,world.moves.queue.items[asked:])
    }
    testing.expect_value(t,problems.count,1)
    // An interrupted patrol stops the agent, but not in the middle of a crossing.
    for state in ([]nav.Nav_State{.Crossing,.Moving}) {
        core.edit(&world.paths,e).state=state
        asked:=len(world.moves.queue.items)
        a.phase,a.cause=.Exit,.Aborted
        patrol_act(&a)
        testing.expectf(t,(len(world.moves.queue.items)>asked)==(state==.Moving),"%v",state)
    }
    // Only automatic patrols request movement in the behavior step.
    core.edit(&world.splines,route)^=line
    core.edit(&world.paths,e).state=.Idle
    for automatic in ([]bool{false,true}) {
        core.edit(&world.patrols,e).automatic=automatic
        asked:=len(world.moves.queue.items)
        patrols_walk(&world.patrols,core.read(&world.paths),core.read(&world.splines),core.read(&world.worlds),&world.moves,&problems,{playing=true,dt=1.0/60})
        testing.expectf(t,(len(world.moves.queue.items)>asked)==automatic,"automatic: %v",automatic)
    }
    // Without a path it fails, as one without its Patrol.
    core.edit(&world.patrols,e)^={}

    a.phase=.Enter
    testing.expect_value(t,patrol_act(&a),ai.Status.Failure)
    core.remove(&world.patrols,e)
    test_world_settle(&world)
    testing.expect_value(t,patrol_act(&a),ai.Status.Failure)
}

// The clock at `seconds` of a run at hz ticks a second.
@(private="file")
clock_at :: proc(hz,seconds:f64) -> core.Time {return {tick=u64(seconds*hz+0.5),seconds=seconds,dt=f32(1/hz),playing=true}}

@(private="file")
sight_tick :: proc(f:^Sight_World,seconds:f64) {
    test_world_settle(f)
    perception_update(core.read(&f.perceivers),&f.perceptions,core.read(&f.perceivables),core.read(&f.worlds),core.ref(&f.settings),&f.turns,&f.sight,&f.noises,&f.events,core.ref(&f.physics),core.read(&f.fars),core.ref(&f.entities),clock_at(60,seconds),&f.problems)
    test_world_settle(f)
}

@(private="file")
placed :: proc(f:^Behavior_World,position:mm.Vec3) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.worlds,e,core.World_Transform{transform={position=position,rotation=1,scale=1}})
    return e
}

@(test)
perceivers_see_the_teams_they_notice_in_their_cone_hear_noises_and_forget :: proc(t:^testing.T) {
    f:Sight_World
    if !test_world_init(t,&f.behavior) {return}
    defer sight_world_destroy(&f)
    // A guard at the origin looking down -Z (its front), noticing team 1.
    guard:=placed(&f,{})
    watch:=PERCEIVER_DEFAULT
    watch.notices=Teams(1<<1)
    watch.forget=2
    core.add(&f.perceivers,guard,watch)
    ahead:=placed(&f,{0,0,-5})
    core.add(&f.perceivables,ahead,Perceivable{team=1,point=1})
    friend:=placed(&f,{1,0,-5})
    core.add(&f.perceivables,friend,Perceivable{team=2,point=1})
    behind:=placed(&f,{0,0,5})
    core.add(&f.perceivables,behind,Perceivable{team=1,point=1})
    sight_tick(&f,0) // gives the guard its Perception
    sight_tick(&f,0.1)
    mine:=core.edit(&f.perceptions,guard)
    testing.expect(t,mine!=nil && mine.memory.count==1 && ai.memory_find(&mine.memory,u64(ahead))!=nil)
    testing.expect(t,len(f.events.queue.items)==1 && f.events.queue.items[0].kind==.Noticed && f.events.queue.items[0].subject==ahead)
    // A noise behind it is heard; out of hearing, not.
    noise(&f.noises,{position={0,0,4},loudness=10,maker=behind})
    distant:=core.create(&f.entities)
    noise(&f.noises,{position={0,0,40},loudness=10,maker=distant})
    sight_tick(&f,0.2)
    mine=core.edit(&f.perceptions,guard)
    heard:=ai.memory_find(&mine.memory,u64(behind))
    testing.expect(t,heard!=nil && heard.senses=={.Hearing} && ai.memory_find(&mine.memory,u64(distant))==nil)
    // What it saw stays in sight a little past its range; what it did not is not noticed there.
    core.edit(&f.worlds,ahead).position={0,0,-21}
    beyond:=placed(&f,{1.5,0,-21})
    core.add(&f.perceivables,beyond,Perceivable{team=1,point=1})
    sight_tick(&f,0.3)
    mine=core.edit(&f.perceptions,guard)
    kept:=ai.memory_find(&mine.memory,u64(ahead))
    testing.expect(t,kept!=nil && kept.last==18 && .Sight in kept.senses && ai.memory_find(&mine.memory,u64(beyond))==nil)
    // What it no longer perceives is forgotten after `forget` seconds.
    core.edit(&f.worlds,ahead).position={0,0,-50}
    sight_tick(&f,1.2)
    sight_tick(&f,2.5)
    mine=core.edit(&f.perceptions,guard)
    testing.expect(t,ai.memory_find(&mine.memory,u64(behind))==nil)
    forgot:=false
    for event in f.events.queue.items {forgot|=event.kind==.Forgot && event.subject==behind}
    testing.expect(t,forgot)
}

// Within `aware` of its eyes a perceiver sees all around, not only in its cone.
@(test)
a_perceiver_sees_all_around_within_aware :: proc(t:^testing.T) {
    for c in ([]struct{aware:f32,seen:bool}{{0,false},{2,true},{0.5,false}}) {
        f:Sight_World
        if !test_world_init(t,&f.behavior) {return}
        defer sight_world_destroy(&f)
        guard:=placed(&f,{})
        watch:=PERCEIVER_DEFAULT
        watch.aware=c.aware
        core.add(&f.perceivers,guard,watch)
        behind:=placed(&f,{0,0,1})
        core.add(&f.perceivables,behind,Perceivable{point=1})
        sight_tick(&f,0)
        sight_tick(&f,0.1)
        mine:=core.edit(&f.perceptions,guard)
        testing.expectf(t,mine!=nil && (ai.memory_find(&mine.memory,u64(behind))!=nil)==c.seen,"aware %v",c.aware)
    }
}

// Asked about one subject, a perceiver says why it sees it or not: out of
// range, out of its cone or within `aware`, a team it does not notice, the
// entity a ray from its eyes hits first, or no rays to look with.
@(test)
sight_why_names_what_hides_a_subject :: proc(t:^testing.T) {
    Case :: struct {at:mm.Vec3,team:Team,reason:Sight_Reason,blocker:core.Entity}
    for rays in ([]i32{BEHAVIOR_SETTINGS_DEFAULT.rays,0}) {
        f:Sight_World
        if !test_world_init(t,&f.behavior) {return}
        defer sight_world_destroy(&f)
        if !testing.expect(t,phys.test_state_make(&f.physics)) {return}
        f.settings.rays=rays
        guard:=placed(&f,{})
        watch:=PERCEIVER_DEFAULT
        watch.notices=Teams(1<<1)
        watch.aware=2
        core.add(&f.perceivers,guard,watch)
        wall:=core.create(&f.entities)
        body,_:=phys.owned_body_create(&f.physics,{1,wall,0},{2,1.5,-4},1)
        collision:=phys.COLLISION_SETTINGS_DEFAULT
        phys.owned_shape_create(&f.physics,&collision,body,{collider=phys.collider_box({1,2,0.1}),rotation=1})
        cases:=[]Case{
            {{0,0,-5},1,.Seen,core.NONE},
            {{0,0,1},1,.Aware,core.NONE},
            {{0,0,5},1,.Out_Of_Cone,core.NONE},
            {{0,0,-30},1,.Out_Of_Range,core.NONE},
            {{1,0,-5},2,.Team,core.NONE},
            {{4,0,-8},1,.Blocked,wall},
        }
        if rays==0 {
            for &c in cases {c.reason,c.blocker=.No_Rays,core.NONE}
        }
        subjects:[6]core.Entity
        for c,i in cases {
            subjects[i]=placed(&f,c.at)
            core.add(&f.perceivables,subjects[i],Perceivable{team=c.team,point=1})
        }
        test_world_settle(&f)
        for c,i in cases {
            why:=sight_why(core.read(&f.perceivers),core.read(&f.perceptions),core.read(&f.perceivables),core.read(&f.worlds),core.read(&f.fars),core.ref(&f.settings),core.ref(&f.physics),guard,subjects[i])
            testing.expectf(t,why.reason==c.reason && why.blocker==c.blocker,"rays %v, %v: %v by %v, %v by %v expected",rays,c.at,why.reason,why.blocker,c.reason,c.blocker)
        }
        // What it says is what its turn does: it remembers those it sees, not the hidden ones.
        sight_tick(&f,0)
        sight_tick(&f,0.1)
        mine:=core.edit(&f.perceptions,guard)
        for c,i in cases {
            found:=mine!=nil && ai.memory_find(&mine.memory,u64(subjects[i]))!=nil
            testing.expectf(t,found==(c.reason==.Seen || c.reason==.Aware),"rays %v, %v: remembered %v",rays,c.at,found)
        }
    }
}

// A noise reaches the perceivers that notice its team, that of its maker's
// Perceivable or else the one given, and with no team all of them: by ear
// within their hearing, or only its listener wherever it is (a hit), without
// a ray; one of long ago is remembered as of then.
@(test)
a_noise_reaches_those_that_notice_its_team_or_only_its_listener :: proc(t:^testing.T) {
    Maker :: enum {None,Mate,Enemy,Bell}
    cases:=[?]struct{maker:Maker,team:Maybe(Team),heard:bool,what:string}{
        {.Enemy,nil,true,"the team of its maker, noticed"},
        {.Mate,nil,false,"the team of its maker, not noticed"},
        {.Mate,Team(1),false,"the team of its maker over the one given"},
        {.None,nil,true,"no maker and no team: all hear it"},
        {.Bell,nil,true,"a maker of no team and no team: all hear it"},
        {.None,Team(2),false,"the team given, not noticed"},
        {.Bell,Team(1),true,"the team given, noticed"},
    }
    watch:=PERCEIVER_DEFAULT
    watch.notices=Teams(1<<1)
    for c in cases {
        f:Sight_World
        if !test_world_init(t,&f.behavior) {return}
        defer sight_world_destroy(&f)
        f.settings.rays=0
        guard:=placed(&f,{})
        core.add(&f.perceivers,guard,watch)
        makers:[Maker]core.Entity
        for &m,kind in makers {if kind!=.None {m=core.create(&f.entities)}}
        core.add(&f.perceivables,makers[.Mate],Perceivable{team=2})
        core.add(&f.perceivables,makers[.Enemy],Perceivable{team=1})
        sight_tick(&f,0)
        noise(&f.noises,{position={0,0,4},loudness=10,maker=makers[c.maker],team=c.team})
        sight_tick(&f,1)
        mine:=core.edit(&f.perceptions,guard)
        testing.expectf(t,(ai.memory_find(&mine.memory,u64(makers[c.maker]))!=nil)==c.heard,"%s",c.what)
    }

    f:Sight_World
    if !test_world_init(t,&f.behavior) {return}
    defer sight_world_destroy(&f)
    f.settings.rays=0
    guard,near:=placed(&f,{}),placed(&f,{0,0,40})
    core.add(&f.perceivers,guard,watch)
    core.add(&f.perceivers,near,watch)
    mate,hitter:=core.create(&f.entities),core.create(&f.entities)
    core.add(&f.perceivables,mate,Perceivable{team=2})
    sight_tick(&f,0)
    noise(&f.noises,{position={0,0,39},maker=hitter,listener=guard,age=30})
    noise(&f.noises,{position={0,0,39},maker=mate,listener=guard})
    sight_tick(&f,1)
    mine,other:=core.edit(&f.perceptions,guard),core.edit(&f.perceptions,near)
    hit:=ai.memory_find(&mine.memory,u64(hitter))
    testing.expect(t,hit!=nil && hit.first==30 && hit.position=={0,0,39},"its listener perceives it, as long ago as its age")
    testing.expect(t,ai.memory_find(&other.memory,u64(hitter))==nil,"another perceiver beside it does not")
    testing.expect(t,ai.memory_find(&mine.memory,u64(mate))==nil,"its listener does not notice its team")
}

// A subject remembered and then destroyed is forgotten at once, with its
// event; its handle is not taken for the entity that reuses its slot, and a
// noise remembered without a maker stays.
@(test)
a_remembered_subject_that_is_destroyed_is_forgotten_at_once :: proc(t:^testing.T) {
    f:Sight_World
    if !test_world_init(t,&f.behavior) {return}
    defer sight_world_destroy(&f)
    guard:=placed(&f,{})
    watch:=PERCEIVER_DEFAULT
    watch.forget=100
    core.add(&f.perceivers,guard,watch)
    seen:=placed(&f,{0,0,-5})
    core.add(&f.perceivables,seen,Perceivable{point=1})
    sight_tick(&f,0)
    noise(&f.noises,{position={3,0,0},loudness=10})
    sight_tick(&f,0.1)
    mine:=core.edit(&f.perceptions,guard)
    testing.expect(t,mine!=nil && ai.memory_find(&mine.memory,u64(seen))!=nil && ai.memory_find(&mine.memory,0)!=nil)
    core.destroy(&f.entities,seen)
    test_world_settle(&f)
    again:=placed(&f,{0,0,-50})
    sight_tick(&f,0.2)
    mine=core.edit(&f.perceptions,guard)
    testing.expect(t,ai.memory_find(&mine.memory,u64(seen))==nil,"the destroyed subject is forgotten")
    testing.expect(t,ai.memory_find(&mine.memory,u64(again))==nil)
    testing.expect(t,ai.memory_find(&mine.memory,0)!=nil,"the place of a noise without a maker stays")
    forgot:=false
    for event in f.events.queue.items {forgot|=event.kind==.Forgot && event.subject==seen}
    testing.expect(t,forgot)
}

@(test)
sight_shares_its_rays_among_perceivers_in_turns :: proc(t:^testing.T) {
    f:Sight_World
    if !test_world_init(t,&f.behavior) {return}
    defer sight_world_destroy(&f)
    f.settings.rays=1
    guards:[3]core.Entity
    guard:=PERCEIVER_DEFAULT
    guard.notices=1
    for &g,i in guards {
        g=placed(&f,{f32(i)*2,0,0})
        core.add(&f.perceivers,g,guard)
    }
    target:=placed(&f,{2,0,-6})
    other:=placed(&f,{2,0,-7})
    core.add(&f.perceivables,target,Perceivable{point=1})
    core.add(&f.perceivables,other,Perceivable{point=1,team=1})
    sight_tick(&f,0)
    for tick in 1..=3 {sight_tick(&f,f64(tick)*0.1)}
    for g in guards {
        mine:=core.edit(&f.perceptions,g)
        testing.expect(t,mine!=nil && ai.memory_find(&mine.memory,u64(target))!=nil)
    }
    // An ineligible subject after the last ray cannot reserve the next turn.
    core.edit(&f.perceivables,target).team=1
    core.edit(&f.perceivables,other).team=0
    sight_tick(&f,0.4)
    for g,i in guards {
        mine:=core.edit(&f.perceptions,g)
        testing.expect(t,mine!=nil && (ai.memory_find(&mine.memory,u64(other))!=nil)==(i==0))
    }
    // Fewer rays than candidates: each perceiver goes on from where the rays
    // stopped it, so every subject in sight is looked at again within
    // ceil(candidates/rays) ticks, and none is forgotten.
    crowd:Sight_World
    if !test_world_init(t,&crowd.behavior) {return}
    defer sight_world_destroy(&crowd)
    crowd.settings.rays=3
    watchers:[2]core.Entity
    for &w,i in watchers {
        w=placed(&crowd,{f32(i)*2,0,0})
        watch:=PERCEIVER_DEFAULT
        watch.forget=8.0/60
        core.add(&crowd.perceivers,w,watch)
    }
    subjects:[8]core.Entity
    for &s,i in subjects {
        s=placed(&crowd,{f32(i)-2,0,-6})
        core.add(&crowd.perceivables,s,Perceivable{point=1})
    }
    WITHIN :: (2*8+2)/3 // ticks: ceil(candidates/rays)
    for tick in 0..=40 {
        sight_tick(&crowd,f64(tick)/60)
        if tick<=WITHIN {continue}
        for w in watchers {
            mine:=core.edit(&crowd.perceptions,w)
            for s in subjects {
                o:=ai.memory_find(&mine.memory,u64(s))
                testing.expectf(t,o!=nil && u64(tick)-o.last<=WITHIN,"tick %d: %v last looked at %v at tick %v",tick,w,s,o.last if o!=nil else 0)
            }
        }
        for event in crowd.events.queue.items {testing.expectf(t,event.kind!=.Forgot,"tick %d: %v forgot %v",tick,event.perceiver,event.subject)}
    }
}

@(test)
every_perceiver_gets_its_turn_and_forgets_only_in_it :: proc(t:^testing.T) {
    f:Sight_World
    if !test_world_init(t,&f.behavior) {return}
    defer sight_world_destroy(&f)
    f.settings.rays=1
    guards:[4]core.Entity
    for &g,i in guards {
        g=placed(&f,{f32(i)*2,0,0})
        watch:=PERCEIVER_DEFAULT
        watch.forget=1
        core.add(&f.perceivers,g,watch)
    }
    target:=placed(&f,{3,0,-6})
    core.add(&f.perceivables,target,Perceivable{point=1})
    sight_tick(&f,0)
    for tick in 1..=4 {sight_tick(&f,f64(tick)*0.1)}
    for g in guards {
        mine:=core.edit(&f.perceptions,g)
        testing.expect(t,mine!=nil && ai.memory_find(&mine.memory,u64(target))!=nil)
    }
    // Long after a subject was perceived, only the one whose turn it is forgets it.
    ghost:=u64(1<<40)
    for g in guards {ai.memory_perceive(&core.edit(&f.perceptions,g).memory,ghost,{},.Sight,1,0)}
    sight_tick(&f,5)
    forgot:=0
    for g in guards {if ai.memory_find(&core.edit(&f.perceptions,g).memory,ghost)==nil {forgot+=1}}
    testing.expect_value(t,forgot,1)
}

@(test)
places_are_answered_in_order_within_the_budget :: proc(t:^testing.T) {
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    a,b:=core.create(&world.entities),core.create(&world.entities)
    core.add(&world.worlds,a,core.World_Transform{transform={position={0,0,0},rotation=1,scale=1}})
    core.add(&world.worlds,b,core.World_Transform{transform={position={10,0,0},rotation=1,scale=1}})
    test_world_settle(&world)
    places:Places
    defer places_free(&places)
    world.settings=Behavior_Settings{queries=1}
    // Near the point (3,0,0): of a grid around the querier, the best is that point.
    q:=Place_Query{querier=a,center=.Querier,layout=.Grid,outer=4,spacing=1,keep=3}
    q.tests[0]={measure=.Distance,from=.Point,point={3,0,0},min=0,max=8,response={kind=.Linear,slope=-1,shift_y=1}}
    q.test_count=1
    place_query(&world.requests,q)
    q.querier=b
    place_query(&world.requests,q)
    problems:core.Problems
    places_run(&world.requests,&world.results,test_place_world(&world,&places,1),{},nil,&problems)
    test_world_settle(&world)
    first,_:=core.get(&world.results,a)
    second,_:=core.get(&world.results,b)
    testing.expect(t,first.status==.Found && first.request==1 && first.count==3 && first.points[0]=={3,0,0} && first.scores[0]>=first.scores[1])
    testing.expect(t,second.status==.Waiting && second.request==2)
    places_run(&world.requests,&world.results,test_place_world(&world,&places,2),{},nil,&problems)
    second,_=core.get(&world.results,b)
    testing.expect(t,second.status==.Found && linalg.distance(second.points[0],mm.Vec3{6,0,0})<1e-4)
    // Of two queries of one querier, the last one is answered and the first does not take its place.
    q.querier=a
    place_query(&world.requests,q)
    place_query(&world.requests,q)
    places_run(&world.requests,&world.results,test_place_world(&world,&places,3),{},nil,&problems)
    first,_=core.get(&world.results,a)
    testing.expect(t,first.status==.Found && first.request==4)
}

// An action picks its places at once, within the queries of the tick it
// shares with those that wait: once they are spent it waits for the next.
@(test)
an_action_picks_places_now_within_the_queries_of_the_tick :: proc(t:^testing.T) {
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    e:=core.create(&world.entities)
    core.add(&world.worlds,e,core.World_Transform{transform={rotation=1,scale=1}})
    test_world_settle(&world)
    places:Places
    defer places_free(&places)
    world.settings=Behavior_Settings{queries=1}
    problems:core.Problems
    mind:=Mind_World{claims=&world.claims,problems=&problems}
    m:ai.Mind
    ctx:=ai.Mind_Context{user=&mind,holder=u64(e)}
    act:=ai.Act(Smart_Act){ctx=&ctx,mind=&m,frame=&m.main,phase=.Update}
    q:=Place_Query{center=.Querier,layout=.Grid,outer=4,spacing=1,keep=1}
    q.tests[0]={measure=.Distance,from=.Point,point={3,0,0},min=0,max=8,response={kind=.Linear,slope=-1,shift_y=1}}
    q.test_count=1
    picked:=place_pick(&act,test_place_world(&world,&places,1),q)
    testing.expect(t,picked.status==.Found && picked.request==0 && picked.count==1 && picked.points[0]=={3,0,0})
    testing.expect_value(t,place_pick(&act,test_place_world(&world,&places,1),q).status,Place_Status.Waiting)
    q.querier=e
    place_query(&world.requests,q)
    places_run(&world.requests,&world.results,test_place_world(&world,&places,1),{},nil,&problems)
    testing.expect_value(t,len(places.waiting),1)
    places_run(&world.requests,&world.results,test_place_world(&world,&places,2),{},nil,&problems)
    test_world_settle(&world)
    answered,ready:=place_result(&world.results,e,1)
    testing.expect(t,ready && answered.points[0]==picked.points[0] && len(places.waiting)==0)
    testing.expect_value(t,place_pick(&act,test_place_world(&world,&places,2),q).status,Place_Status.Waiting)
    testing.expect_value(t,place_pick(&act,test_place_world(&world,&places,3),q).points[0],picked.points[0])
    testing.expect_value(t,problems.count,0)
}

@(private="file")
Places_Test :: struct {
    using w:Behavior_World,
    places:Places,
    problems:core.Problems,
    tick:u64, // each runs Behavior_Settings.queries
}

// What a place query of a test world reads, at a tick.
@(private="file")
test_place_world :: proc(f:^Behavior_World,places:^Places,tick:u64,index:^Smart_Index=nil) -> Place_World {
    return {
        places=places,settings=core.ref(&f.settings),worlds=core.read(&f.worlds),
        perceivers=core.read(&f.perceivers),perceptions=core.read(&f.perceptions),
        perceivables=core.read(&f.perceivables),paths=core.read(&f.paths),agents=core.read(&f.agents),
        characters=core.read(&f.characters),walks=core.read(&f.walks),swims=core.read(&f.swims),
        navigation=core.ref(&f.navigation),physics=core.ref(&f.physics),
        offers={objects=core.read(&f.objects),index=core.ref(index),states=core.read(&f.states),worlds=core.read(&f.worlds)},
        time={tick=tick},
    }
}

// A query around a target, or measured from it, finds nothing once the
// target is destroyed, and the query of a querier destroyed while it waits
// takes nothing of the budget and gets no answer.
@(test)
places_of_a_target_that_is_destroyed_are_none :: proc(t:^testing.T) {
    f:Places_Test
    if !test_world_init(t,&f.w) {return}
    defer {
        places_free(&f.places)
        test_world_destroy(&f.w)
    }
    querier,target,gone:=core.create(&f.entities),core.create(&f.entities),core.create(&f.entities)
    for e,i in ([]core.Entity{querier,target,gone}) {core.add(&f.worlds,e,core.World_Transform{transform={position={f32(i)*5,0,0},rotation=1,scale=1}})}
    test_world_settle(&f.w)
    f.settings=Behavior_Settings{queries=1}
    around:=Place_Query{querier=querier,center=.Target,target=target,layout=.Grid,outer=2,spacing=1,keep=1}
    around.tests[0]={measure=.Distance,from=.Querier,min=0,max=10,response={kind=.Linear,slope=-1,shift_y=1}}
    around.test_count=1
    from:=Place_Query{querier=querier,center=.Querier,layout=.Grid,outer=2,spacing=1,keep=1}
    from.tests[0]={measure=.Distance,from=.Target,target=target,min=0,max=10,response={kind=.Linear,slope=-1,shift_y=1}}
    from.test_count=1
    orphan:=Place_Query{querier=gone,center=.Querier,layout=.Grid,outer=2,spacing=1,keep=1}
    run :: proc(f:^Places_Test) {
        f.tick+=1
        places_run(&f.requests,&f.results,test_place_world(&f.w,&f.places,f.tick),core.ref(&f.claims),nil,&f.problems)
        test_world_settle(&f.w)
    }
    place_query(&f.requests,around)
    run(&f)
    result,_:=core.get(&f.results,querier)
    testing.expect(t,result.status==.Found && result.request==1,"around the target while it is there")
    core.destroy(&f.entities,target)
    core.destroy(&f.entities,gone)
    test_world_settle(&f.w)
    place_query(&f.requests,orphan)
    place_query(&f.requests,around)
    run(&f)
    result,_=core.get(&f.results,querier)
    testing.expectf(t,result.request==3 && result.status==.Empty,"around a target that is gone: %v",result)
    place_query(&f.requests,from)
    run(&f)
    result,_=core.get(&f.results,querier)
    testing.expectf(t,result.request==4 && result.status==.Empty,"measured from a target that is gone: %v",result)
    testing.expect_value(t,len(f.places.waiting),0)
    testing.expect_value(t,core.count(&f.results),1)
}

@(test)
the_path_of_places_walks_only_what_the_querier_walks :: proc(t:^testing.T) {
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    world.navigation.classes[0].class=nav.NAVIGATION_SETTINGS_DEFAULT.classes[0]
    world.navigation.count,world.navigation.ready=1,true
    mesh:=&world.navigation.classes[0].mesh
    testing.expect(t,ai.nav_mesh_init(mesh,{tile_width=8,climb=0.3,max_tiles=1}))
    // A square of ground whose half beyond x=4 is under deep water.
    vertices:=[]mm.Vec3{{0,0,0},{4,0,0},{8,0,0},{0,0,8},{4,0,8},{8,0,8}}
    indices:=[]u32{0,1,4,0,4,3,1,2,5,1,5,4}
    data,made:=ai.nav_tile_from_triangles({0,0},{{0,-1e6,0},{8,1e6,8}},vertices,indices)
    for &poly,i in data.polys {if i>=2 {poly.area=u8(nav.AREA_WATER)}}
    testing.expect(t,made && ai.nav_mesh_add_tile(mesh,data))
    walker,swimmer:=core.create(&world.entities),core.create(&world.entities)
    for e in ([]core.Entity{walker,swimmer}) {
        core.add(&world.agents,e,nav.NAV_AGENT_DEFAULT)
        core.add(&world.walks,e,locomotion.Walk{max_speed=4,jump_height=1})
    }
    core.add(&world.swims,swimmer,locomotion.SWIM_DEFAULT)
    test_world_settle(&world)
    places:Places
    defer places_free(&places)
    origin:=mm.Vec3{1,0,1}
    candidates:=[]mm.Vec3{{2,0,6},{6,0,2}}
    refs:[2]ai.Nav_Ref
    for c,i in candidates {
        ref,_,found:=ai.nav_find_nearest_any(mesh,c,{0.5,2,0.5})
        testing.expect(t,found)
        refs[i]=ref
    }
    measures:[2]f32
    walking:=place_filter(core.ref(&world.navigation),walker,core.read(&world.paths),core.read(&world.agents),core.read(&world.characters),core.read(&world.walks),core.read(&world.swims),core.ref(&world.physics))
    testing.expect(t,walking.excluded&(1<<u64(nav.AREA_WATER))!=0)
    // Without a Character it falls by the gravity of its place, as navigation moves it: it jumps
    // as high as its Walk does, and as far as that time in the air takes it.
    testing.expectf(t,walking.can.up==1 && walking.can.across>0,"a walker without a Character jumps %v",walking.can)
    // The first Path measure asks for the memory of its search: with it ending at each request
    // in turn the measure says so and finds no path, and with memory enough it goes through.
    owner:=context.allocator
    served,refused:=0,false
    for budget in 0..<64 {
        served=budget
        context.allocator=serving_allocator(&served,owner)
        enough:=place_paths(&places,origin,candidates,refs[:],mesh,nil,&walking,measures[:],1)
        context.allocator=owner
        if enough {break}
        refused=true
        testing.expectf(t,measures==[2]f32{PLACE_NO_PATH,PLACE_NO_PATH},"with %d requests served a refused measure found %v",budget,measures)
    }
    testing.expect(t,refused,"the search asks for memory")
    place_paths(&places,origin,candidates,refs[:],mesh,nil,&walking,measures[:],1)
    testing.expectf(t,abs(measures[0]-linalg.distance(origin,candidates[0]))<1e-3 && measures[1]==PLACE_NO_PATH,"a walker measures %v",measures)
    swimming:=place_filter(core.ref(&world.navigation),swimmer,core.read(&world.paths),core.read(&world.agents),core.read(&world.characters),core.read(&world.walks),core.read(&world.swims),core.ref(&world.physics))
    testing.expect(t,swimming.excluded&(1<<u64(nav.AREA_WATER))==0)
    place_paths(&places,origin,candidates,refs[:],mesh,nil,&swimming,measures[:],1)
    testing.expectf(t,abs(measures[0]-linalg.distance(origin,candidates[0]))<1e-3 && abs(measures[1]-linalg.distance(origin,candidates[1]))<1e-3,"a swimmer measures %v",measures)
}

// The points of the mesh around the querier are those joined to where it
// stands: an island across a gap gives none; rings in an arc are centered on
// where the center faces. Entities are candidates too, those of the query,
// the Perceivables of some teams or what the querier remembers, and the
// offers of a use of smart objects; each place found from one says which.
@(test)
places_come_from_the_mesh_joined_to_the_center_from_entities_and_from_offers :: proc(t:^testing.T) {
    f:Places_Test
    if !test_world_init(t,&f.w) {return}
    defer {
        places_free(&f.places)
        test_world_destroy(&f.w)
    }
    f.navigation.classes[0].class=nav.NAVIGATION_SETTINGS_DEFAULT.classes[0]
    f.navigation.count,f.navigation.ready=1,true
    mesh:=&f.navigation.classes[0].mesh
    testing.expect(t,ai.nav_mesh_init(mesh,{tile_width=16,climb=0.3,max_tiles=1}))
    // Ground over x in [0, 6] and an island over x in [8, 12], both across z in [0, 4].
    vertices:=[]mm.Vec3{{0,0,0},{6,0,0},{6,0,4},{0,0,4},{8,0,0},{12,0,0},{12,0,4},{8,0,4}}
    indices:=[]u32{0,2,1,0,3,2,4,6,5,4,7,6}
    data,made:=ai.nav_tile_from_triangles({0,0},{{0,-1e6,0},{16,1e6,16}},vertices,indices)
    testing.expect(t,made && ai.nav_mesh_add_tile(mesh,data))
    querier,near,far,friend:=core.create(&f.entities),core.create(&f.entities),core.create(&f.entities),core.create(&f.entities)
    spots:=[4]mm.Vec3{{5,0,2},{3,0,2},{10,0,2},{4,0,1}}
    for e,i in ([]core.Entity{querier,near,far,friend}) {
        at:=spots[i]
        core.add(&f.worlds,e,core.World_Transform{transform={position=at,rotation=1,scale=1}})
    }
    core.add(&f.perceivables,near,Perceivable{team=1})
    core.add(&f.perceivables,far,Perceivable{team=1})
    core.add(&f.perceivables,friend,Perceivable{team=2})
    test_world_settle(&f.w)
    f.settings=Behavior_Settings{queries=4}
    run :: proc(f:^Places_Test,q:Place_Query) -> Place_Result {
        index:Smart_Index
        defer smart_index_free(&index)
        if !smart_index_update(&index,core.read(&f.objects)) {return {}}
        place_query(&f.requests,q)
        f.tick+=1
        places_run(&f.requests,&f.results,test_place_world(&f.w,&f.places,f.tick,&index),core.ref(&f.claims),nil,&f.problems)
        test_world_settle(&f.w)
        result,_:=core.get(&f.results,q.querier)
        return result
    }
    // Farthest from the querier first: on the ground it stands on, never on the island.
    away:=Place_Query{querier=querier,center=.Querier,layout=.Mesh,outer=8,spacing=1,keep=8}
    away.tests[0]={measure=.Distance,from=.Querier,min=0,max=16,response={kind=.Linear,slope=1}}
    away.test_count=1
    result:=run(&f,away)
    testing.expect(t,result.status==.Found && result.count==8)
    for p in result.points[:result.count] {testing.expectf(t,p.x<=6.01 && p.y==0,"%v is on the ground the querier stands on",p)}
    testing.expect(t,linalg.distance(result.points[0],mm.Vec3{5,0,2})>4.5,"the farthest of that ground")
    // Rings in a half turn around a lookout: from its right through where it faces to its left,
    // the one point of a ring where it faces, and none when it faces straight up.
    Arc :: struct {rotation:mm.Quat,per_ring:u8,points:[]mm.Vec3}
    arcs:=[]Arc{
        {mm.quat_axis_angle({0,1,0},-mm.PI/2),3,{{2,0,0.5},{3.5,0,2},{2,0,3.5}}},
        {mm.quat_axis_angle({0,1,0},-mm.PI/2),1,{{3.5,0,2}}},
        {mm.quat_axis_angle({1,0,0},mm.PI/2),3,{}},
    }
    for arc,i in arcs {
        lookout:=core.create(&f.entities)
        core.add(&f.worlds,lookout,core.World_Transform{transform={position={2,0,2},rotation=arc.rotation,scale=1}})
        test_world_settle(&f.w)
        rings:=Place_Query{querier=querier,center=.Target,target=lookout,layout=.Rings,inner=1.5,outer=1.5,rings=1,per_ring=arc.per_ring,arc=mm.PI,keep=8}
        rings.tests[0]={measure=.Distance,from=.Target,target=lookout,min=0,max=16,response={kind=.Linear,slope=-1,shift_y=1}}
        rings.test_count=1
        result=run(&f,rings)
        testing.expectf(t,int(result.count)==len(arc.points),"arc %d: %v",i,result)
        for want in arc.points {
            found:=false
            for p in result.points[:result.count] {found||=linalg.distance(p,want)<1e-3}
            testing.expectf(t,found,"arc %d: %v is a place",i,want)
        }
    }
    // The entities given, the nearest first.
    given:=Place_Query{querier=querier,center=.Querier,layout=.Entities,keep=2}
    given.entities[0],given.entities[1]=far,near
    given.entity_count=2
    given.tests[0]={measure=.Distance,from=.Querier,min=0,max=16,response={kind=.Linear,slope=-1,shift_y=1}}
    given.test_count=1
    result=run(&f,given)
    testing.expect(t,result.count==2 && result.entities[0]==near && result.entities[1]==far)
    // The Perceivables of team 1 within 4 m: the friend is of another team, the far one too far.
    seen:=given
    seen.layout,seen.outer,seen.teams,seen.entity_count=.Perceivables,4,Teams(1<<1),0
    result=run(&f,seen)
    testing.expect(t,result.count==1 && result.entities[0]==near && linalg.distance(result.points[0],mm.Vec3{3,0,2})<1e-3)
    // Within 8 m the far one on the island is a Perceivable of team 1 too, but the querier never
    // perceived it: of what it remembers, the near one and a noise no one made, where it last
    // perceived them; not the friend, of another team.
    remembers:Perception
    ai.memory_perceive(&remembers.memory,u64(near),{4,0,1},.Sight,1,0)
    ai.memory_perceive(&remembers.memory,u64(friend),{4,0,1.5},.Sight,1,0)
    ai.memory_perceive(&remembers.memory,u64(core.NONE),{2,0,3},.Hearing,0.75,0)
    // A forged memory: past its capacity, and the far one nowhere.
    remembers.memory.items[3]={subject=u64(far),position={transmute(f32)u32(0x7fc00000),0,0},confidence=1}
    remembers.memory.count=99
    core.add(&f.perceptions,querier,remembers)
    test_world_settle(&f.w)
    seen.outer=8
    result=run(&f,seen)
    testing.expect(t,result.count==2 && result.entities[1]==far)
    seen.layout=.Remembered
    result=run(&f,seen)
    testing.expectf(t,result.count==2 && result.entities[0]==near && linalg.distance(result.points[0],mm.Vec3{4,0,1})<1e-3,"remembered: %v",result)
    testing.expectf(t,result.entities[1]==core.NONE && linalg.distance(result.points[1],mm.Vec3{2,0,3})<1e-3,"the noise: %v",result)
    // The offers of a use within 8 m: of the crate, its second offer, where its user stands; not those of another use.
    crate,box:=core.create(&f.entities),core.create(&f.entities)
    core.add(&f.worlds,crate,core.World_Transform{transform={position={1,0,2},rotation=1,scale=1}})
    core.add(&f.worlds,box,core.World_Transform{transform={position={2,0,2},rotation=1,scale=1}})
    stocked,other:Smart_Object
    stocked.offers[0]={use=2,users=1}
    stocked.offers[1]={use=1,at={0,0,1},users=1}
    other.offers[0]={use=2,users=1}
    core.add(&f.objects,crate,stocked)
    core.add(&f.objects,box,other)
    test_world_settle(&f.w)
    offered:=given
    offered.layout,offered.outer,offered.use,offered.entity_count=.Offers,8,1,0
    result=run(&f,offered)
    testing.expect(t,result.count==1 && result.entities[0]==crate && result.offers[0]==1 && linalg.distance(result.points[0],mm.Vec3{1,0,3})<1e-3)
    // Held by another at priority 0: closed to the querier at that priority, open at a higher one.
    testing.expect(t,ai.reserve_take(&f.claims.reservations,{u64(crate),2},u64(friend),1,0,10))
    result=run(&f,offered)
    testing.expect(t,result.status!=.Found,"held by another at the same priority")
    offered.priority=1
    result=run(&f,offered)
    testing.expect(t,result.status==.Found && result.entities[0]==crate,"a higher priority displaces the holder")
    testing.expect_value(t,f.problems.count,0)
}

// A ray is cast only for a candidate that the cheaper measures left above
// zero and that can still be among the kept, and the places found are those
// of measuring every test on every candidate.
@(test)
places_cast_rays_only_where_they_can_change_the_answer :: proc(t:^testing.T) {
    f:Places_Test
    if !test_world_init(t,&f.w) {return}
    defer {
        places_free(&f.places)
        test_world_destroy(&f.w)
    }
    if !testing.expect(t,phys.test_state_make(&f.physics)) {return}
    // A wall 2 m ahead of the querier hides some of the places behind it.
    querier,wall:=placed(&f.w,{}),core.create(&f.entities)
    body,_:=phys.owned_body_create(&f.physics,{1,wall,0},{0,2,-2},1)
    collision:=phys.COLLISION_SETTINGS_DEFAULT
    phys.owned_shape_create(&f.physics,&collision,body,{collider=phys.collider_box({1.2,2,0.1}),rotation=1})
    test_world_settle(&f.w)
    _,blocked:=phys.raycast(core.ref(&f.physics),{0,1.6,0},{0,-0.1,-1},4)
    testing.expect(t,blocked,"the wall blocks the way")
    falling:=ai.Response{kind=.Linear,slope=-1,shift_y=1}
    rising:=ai.Response{kind=.Linear,slope=1}
    Case :: struct {keep:u8,visible:ai.Response,fewer:bool} // fewer: rays than places near enough
    cases:=[]Case{{8,falling,false},{8,rising,false},{1,falling,true},{1,rising,true}}
    for c in cases {
        // Within 3 m of a point behind the wall, hidden from the querier or seen by it.
        q:=Place_Query{querier=querier,center=.Querier,layout=.Grid,outer=4,spacing=1,keep=c.keep}
        q.tests[0]={measure=.Visible,from=.Querier,min=0,max=1,response=c.visible}
        q.tests[1]={measure=.Distance,from=.Point,point={0,0,-4},min=0,max=3,response=falling}
        q.test_count=2
        result:Place_Result
        filter:ai.Nav_Filter
        evals,_:=place_run(&f.places,q,&result,core.read(&f.worlds),core.read(&f.perceivers),core.read(&f.perceptions),core.read(&f.perceivables),core.read(&f.paths),core.ref(&f.navigation),core.ref(&f.physics),&filter,{},core.read(&f.agents),nil)
        // Every test measured on every candidate, scored all at once.
        points:[PLACE_CANDIDATES]mm.Vec3
        count:=ai.places_grid({},4,1,points[:])
        inputs:[PLACE_CANDIDATES*2]f32
        near:=0
        for p,i in points[:count] {
            for test,k in q.tests[:2] {
                from:=mm.Transform{position=test.point,rotation=1,scale=1}
                inputs[i*2+k]=place_measure(test,from,p,querier,core.read(&f.perceivers),core.ref(&f.physics),nil)
            }
            if linalg.distance(p,mm.Vec3{0,0,-4})<3 {near+=1}
        }
        rule:=[2]ai.Consideration{{input=0,min=0,max=1,response=c.visible},{input=1,min=0,max=3,response=falling}}
        best:[PLACE_KEPT]ai.Place_Score
        kept:=ai.places_best(rule[:],inputs[:count*2],2,best[:c.keep])
        testing.expectf(t,kept>0 && int(result.count)==kept,"keep %d: %d places, %d expected",c.keep,result.count,kept)
        for b,i in best[:kept] {
            testing.expectf(t,result.points[i]==points[b.index] && result.scores[i]==b.score,"keep %d: place %d is %v %v, %v %v expected",c.keep,i,result.points[i],result.scores[i],points[b.index],b.score)
        }
        testing.expectf(t,evals<=near && (!c.fewer || evals<near),"keep %d: %d rays for %d places near enough",c.keep,evals,near)
    }
}

// Asked to explain, a query gives the same answer and every candidate with
// each test it measured: the vetoing test is the first that scored 0, and one
// a cheaper test vetoed takes no ray.
@(test)
a_query_explains_each_candidate_and_the_test_that_vetoed_it :: proc(t:^testing.T) {
    f:Places_Test
    if !test_world_init(t,&f.w) {return}
    defer {
        places_free(&f.places)
        test_world_destroy(&f.w)
    }
    if !testing.expect(t,phys.test_state_make(&f.physics)) {return}
    querier,wall:=placed(&f.w,{}),core.create(&f.entities)
    body,_:=phys.owned_body_create(&f.physics,{1,wall,0},{0,2,-2},1)
    collision:=phys.COLLISION_SETTINGS_DEFAULT
    phys.owned_shape_create(&f.physics,&collision,body,{collider=phys.collider_box({1.2,2,0.1}),rotation=1})
    test_world_settle(&f.w)
    falling:=ai.Response{kind=.Linear,slope=-1,shift_y=1}
    // Near the querier, seen by it and near a point behind the wall: two cheap tests around a ray.
    q:=Place_Query{querier=querier,center=.Querier,layout=.Grid,outer=4,spacing=1,keep=2}
    q.tests[0]={measure=.Distance,from=.Querier,min=0,max=3,response=falling}
    q.tests[1]={measure=.Visible,from=.Querier,min=0,max=1,response={kind=.Linear,slope=1}}
    q.tests[2]={measure=.Distance,from=.Point,point={0,0,-3},min=0,max=3,response=falling}
    q.test_count=3
    run :: proc(f:^Places_Test,q:Place_Query,result:^Place_Result,explain:^Place_Explain) -> int {
        filter:ai.Nav_Filter
        evals,_:=place_run(&f.places,q,result,core.read(&f.worlds),core.read(&f.perceivers),core.read(&f.perceptions),core.read(&f.perceivables),core.read(&f.paths),core.ref(&f.navigation),core.ref(&f.physics),&filter,{},core.read(&f.agents),nil,explain)
        return evals
    }
    plain,explained:Place_Result
    explain:Place_Explain
    evals:=run(&f,q,&plain,nil)
    testing.expect(t,run(&f,q,&explained,&explain)==evals && explained==plain,"explaining changes nothing of the answer")
    points:[PLACE_CANDIDATES]mm.Vec3
    testing.expectf(t,explain.count==ai.places_grid({},4,1,points[:]),"%d candidates explained",explain.count)
    first_of_two,cheap_veto,ray_veto,kept:=false,false,false,0
    for e in explain.candidates[:explain.count] {
        first:=i8(-1)
        for k in 0..<3 {if k in e.measured && e.responses[k]==0 {first=i8(k);break}}
        testing.expectf(t,e.veto==first && (e.fate==.Vetoed)==(first>=0),"%v: veto %d, the first test with response 0 is %d",e.point,e.veto,first)
        testing.expectf(t,1 in e.measured || e.fate==.Vetoed || e.fate==.Below,"%v: %v without its ray",e.point,e.fate)
        first_of_two|=e.veto==0 && 2 in e.measured && e.responses[2]==0
        cheap_veto|=e.veto==2 && 1 not_in e.measured
        ray_veto|=e.veto==1
        if e.fate==.Kept {kept+=1}
    }
    testing.expect(t,first_of_two && cheap_veto && ray_veto && kept==int(plain.count))
}

@(private="file")
Smart_Act :: enum u8 {Use}

// An offer is open to the agents of its teams with its abilities, to as many
// at once as it takes, as many times as it lasts and once its cooldown
// passed; the nearest open one is found, and one claimed is open again for
// others once its holder exits.
@(test)
smart_objects_offer_their_uses_to_whom_may_take_them :: proc(t:^testing.T) {
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    USE_AMMO :: Smart_Use(1)
    USE_TURRET :: Smart_Use(2)
    crate,far_crate,turret,a,b:=core.create(&world.entities),core.create(&world.entities),core.create(&world.entities),core.create(&world.entities),core.create(&world.entities)
    for e,i in ([]core.Entity{crate,far_crate,turret}) {
        core.add(&world.worlds,e,core.World_Transform{transform={position={f32(i)*10,0,0},rotation=1,scale=1}})
    }
    ammo:Smart_Object
    ammo.offers[0]={use=USE_AMMO,at={0,0,1},users=1,uses=2,cooldown=5,teams=Teams(1<<1)}
    core.add(&world.objects,crate,ammo)
    core.add(&world.objects,far_crate,ammo)
    gun:Smart_Object
    gun.offers[0]={use=USE_TURRET,users=1,abilities=nav.Nav_Abilities(1<<u32(nav.ABILITY_CLIMB))}
    core.add(&world.objects,turret,gun)
    test_world_settle(&world)
    smart_update(core.read(&world.objects),&world.states,&world.uses,{seconds=0})
    test_world_settle(&world)
    index:Smart_Index
    defer smart_index_free(&index)
    if !testing.expect(t,smart_index_update(&index,core.read(&world.objects))) {return}
    v:=Mind_World{objects=core.read(&world.objects),smart_index=core.ref(&index),states=core.read(&world.states),worlds=core.read(&world.worlds),claims=&world.claims,time=clock_at(60,1.0/60)}
    looks:=ai.Mind_Context{user=&v}
    red:=Smart_User{entity=a,team=1}
    blue:=Smart_User{entity=b,team=2}
    found,ok:=smart_offer(mind_smart_view(&looks),crate,USE_AMMO,red)
    testing.expect(t,ok && found.offer==0 && found.users==1 && found.at=={0,0,1})
    _,ok=smart_offer(mind_smart_view(&looks),crate,USE_AMMO,blue)
    testing.expect(t,!ok,"of another team")
    _,ok=smart_offer(mind_smart_view(&looks),turret,USE_TURRET,red)
    testing.expect(t,!ok,"without the ability")
    _,ok=smart_offer(mind_smart_view(&looks),turret,USE_TURRET,{entity=a,abilities=nav.Nav_Abilities(1<<u32(nav.ABILITY_CLIMB))})
    testing.expect(t,ok)
    nearest,near_ok:=smart_nearest(mind_smart_view(&looks),USE_AMMO,{12,0,0},20,red)
    testing.expect(t,near_ok && nearest.object==far_crate)
    _,near_ok=smart_nearest(mind_smart_view(&looks),USE_AMMO,{30,0,0},5,red)
    testing.expect(t,!near_ok,"none within the radius")
    // Claimed by one, closed to the other until the holder exits.
    m:ai.Mind
    ctx:=ai.Mind_Context{tick=1,holder=u64(a),reservations=&world.claims.reservations}
    act:=ai.Act(Smart_Act){ctx=&ctx,mind=&m,frame=&m.main}
    testing.expect(t,smart_claim(&act,found,red))
    other:=Smart_User{entity=core.create(&world.entities),team=1}
    _,ok=smart_offer(mind_smart_view(&looks),crate,USE_AMMO,other)
    testing.expect(t,!ok,"claimed")
    _,ok=smart_offer(mind_smart_view(&looks),crate,USE_AMMO,red)
    testing.expect(t,ok,"its own")
    ai.reserve_release(&world.claims.reservations,m.main.reserved,u64(a))
    _,ok=smart_offer(mind_smart_view(&looks),crate,USE_AMMO,other)
    testing.expect(t,ok)
    // Used: closed until its cooldown passes, as long at 60 as at 120 Hz; spent after its uses.
    for hz in ([]f64{60,120}) {
        core.edit(&world.states,crate)^={}
        smart_used(&world.uses,found)
        smart_update(core.read(&world.objects),&world.states,&world.uses,clock_at(hz,1))
        test_world_settle(&world)
        v.time=clock_at(hz,5.95)
        _,ok=smart_offer(mind_smart_view(&looks),crate,USE_AMMO,red)
        testing.expectf(t,!ok,"cooling down at %v Hz",hz)
        v.time=clock_at(hz,6)
        _,ok=smart_offer(mind_smart_view(&looks),crate,USE_AMMO,red)
        testing.expectf(t,ok,"cooled down at %v Hz",hz)
    }
    smart_used(&world.uses,found)
    smart_update(core.read(&world.objects),&world.states,&world.uses,clock_at(60,6))
    test_world_settle(&world)
    v.time=clock_at(60,100)
    _,ok=smart_offer(mind_smart_view(&looks),crate,USE_AMMO,red)
    testing.expect(t,!ok,"spent")
    // One that walks to a kit walks after it as it moves, and fails once it is destroyed.
    USE_HEAL :: Smart_Use(3)
    kit,walker:=placed(&world,{0,0,20}),placed(&world,{0,0,15})
    heal:Smart_Object
    heal.offers[0]={use=USE_HEAL,users=1}
    core.add(&world.objects,kit,heal)
    core.add(&world.paths,walker,nav.Nav_Path{class=-1})
    core.test_world_settle(&world)
    smart_update(core.read(&world.objects),&world.states,&world.uses,v.time)
    core.test_world_settle(&world)
    if !testing.expect(t,smart_index_update(&index,core.read(&world.objects))) {return}
    v.requests,v.paths=&world.moves,core.read(&world.paths)
    walks:ai.Mind
    memory:[ai.MIND_WORDS]u64
    walking:=ai.Mind_Context{user=&v,tick=v.time.tick,dt=v.time.dt,holder=u64(walker),reservations=&world.claims.reservations}
    act=ai.Act(Smart_Act){ctx=&walking,mind=&walks,frame=&walks.main,phase=.Enter,memory=memory[:]}
    healer:=Smart_User{entity=walker}
    asked :: proc(world:^Behavior_World) -> nav.Nav_Request {return world.moves.queue.items[len(world.moves.queue.items)-1]}
    status,taken:=offer_act(&act,USE_HEAL,healer,10,1)
    testing.expect(t,status==.Running && taken.object==kit && asked(&world).kind==.Move_To && asked(&world).point==taken.at)
    core.edit(&world.paths,walker)^={state=.Moving,goal=taken.at,class=-1}
    act.phase=.Update
    requests:=len(world.moves.queue.items)
    status,_=offer_act(&act,USE_HEAL,healer,10,1)
    testing.expect(t,status==.Running && len(world.moves.queue.items)==requests)
    core.edit(&world.worlds,kit).position={3,0,20}
    core.test_world_settle(&world)
    status,_=offer_act(&act,USE_HEAL,healer,10,1)
    testing.expect(t,status==.Running && asked(&world).kind==.Move_To && asked(&world).point==[3]f32{3,0,20},"it walks to where the kit is now")
    core.destroy(&world.entities,kit)
    core.test_world_settle(&world)
    status,_=offer_act(&act,USE_HEAL,healer,10,1)
    testing.expect_value(t,status,ai.Status.Failure)
}

// A seat turned a quarter: its user comes in by its way, stands at it and
// faces its way, all turned with the seat. A claim of a higher priority takes
// the seat from one still walking to it, which fails; never from one that sits.
@(test)
offer_act_comes_in_by_its_way_faces_it_and_yields_only_before_using :: proc(t:^testing.T) {
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    USE_SIT :: Smart_Use(1)
    seat,civilian,guard:=core.create(&world.entities),placed(&world,{6,0,0}),core.create(&world.entities)
    core.add(&world.worlds,seat,core.World_Transform{transform={rotation=mm.quat_axis_angle({0,1,0},math.PI/2),scale=1}})
    chair:Smart_Object
    chair.offers[0]={use=USE_SIT,at={0,0,1},yaw=0.25,enter={0,0,2},users=1}
    core.add(&world.objects,seat,chair)
    core.add(&world.paths,civilian,nav.Nav_Path{class=-1})
    test_world_settle(&world)
    smart_update(core.read(&world.objects),&world.states,&world.uses,{seconds=0})
    test_world_settle(&world)
    index:Smart_Index
    defer smart_index_free(&index)
    if !testing.expect(t,smart_index_update(&index,core.read(&world.objects))) {return}
    v:=Mind_World{objects=core.read(&world.objects),smart_index=core.ref(&index),states=core.read(&world.states),worlds=core.read(&world.worlds),claims=&world.claims,requests=&world.moves,paths=core.read(&world.paths),time=clock_at(60,1)}
    near :: proc(a,b:[3]f32) -> bool {return linalg.distance(mm.Vec3(a),mm.Vec3(b))<1e-4}
    asked :: proc(world:^Behavior_World) -> nav.Nav_Request {return world.moves.queue.items[len(world.moves.queue.items)-1]}
    sits:=Smart_User{entity=civilian}
    guards:=Smart_User{entity=guard,priority=1}
    looks:=ai.Mind_Context{user=&v}
    found,ok:=smart_offer(mind_smart_view(&looks),seat,USE_SIT,sits)
    testing.expectf(t,ok && near(found.at,{1,0,0}) && near(found.enter,{3,0,0}) && abs(found.yaw-(math.PI/2+0.25))<1e-4,"turned with the seat: %v",found)
    m:ai.Mind
    memory:[ai.MIND_WORDS]u64
    ctx:=ai.Mind_Context{user=&v,tick=v.time.tick,dt=v.time.dt,holder=u64(civilian),reservations=&world.claims.reservations,lease=1000}
    walk:=ai.Act(Smart_Act){ctx=&ctx,mind=&m,frame=&m.main,phase=.Enter,memory=memory[:]}
    guarding:ai.Mind
    gctx:=ai.Mind_Context{tick=v.time.tick,holder=u64(guard),reservations=&world.claims.reservations}
    takes:=ai.Act(Smart_Act){ctx=&gctx,mind=&guarding,frame=&guarding.main}
    // Walking to the way in, the seat is taken by the guard and the walk fails.
    status,_:=offer_act(&walk,USE_SIT,sits,10,1)
    testing.expect(t,status==.Running && asked(&world).kind==.Move_To && near(asked(&world).point,found.enter))
    core.edit(&world.paths,civilian)^={state=.Moving,goal=found.enter,class=-1}
    walk.phase=.Update
    status,_=offer_act(&walk,USE_SIT,sits,10,1)
    testing.expect_value(t,status,ai.Status.Running)
    _,ok=smart_offer(mind_smart_view(&looks),seat,USE_SIT,{entity=guard})
    testing.expect(t,!ok,"held by one of the same priority")
    taken,open:=smart_offer(mind_smart_view(&looks),seat,USE_SIT,guards)
    testing.expect(t,open && smart_claim(&takes,taken,guards))
    status,_=offer_act(&walk,USE_SIT,sits,10,1)
    testing.expect_value(t,status,ai.Status.Failure)
    ai.reserve_release(&world.claims.reservations,guarding.main.reserved,u64(guard))
    guarding.main={}
    m.main={}
    // Again: to the way in, then to the seat, where it faces the way of the seat and keeps it.
    walk.phase=.Enter
    for &word in memory {word=0}
    status,_=offer_act(&walk,USE_SIT,sits,10,1)
    testing.expect(t,status==.Running && near(asked(&world).point,found.enter))
    walk.phase=.Update
    core.edit(&world.paths,civilian)^={state=.Arrived,goal=found.enter,class=-1}
    status,_=offer_act(&walk,USE_SIT,sits,10,1)
    testing.expect(t,status==.Running && asked(&world).kind==.Move_To && near(asked(&world).point,found.at))
    core.edit(&world.paths,civilian)^={state=.Arrived,goal=found.at,class=-1}
    status,_=offer_act(&walk,USE_SIT,sits,10,1)
    s,c:=math.sincos(found.yaw)
    testing.expect(t,status==.Running && ai.stage(&walk)==1 && asked(&world).kind==.Look_At && near(asked(&world).point,mm.Vec3(found.at)+{-s,0,-c}))
    _,ok=smart_offer(mind_smart_view(&looks),seat,USE_SIT,guards)
    testing.expect(t,!ok && !smart_claim(&takes,taken,guards),"in use")
    ctx.tick+=60
    status,_=offer_act(&walk,USE_SIT,sits,10,1)
    testing.expect_value(t,status,ai.Status.Success)
    walk.phase,walk.cause=.Exit,.Success
    offer_act(&walk,USE_SIT,sits,10,1)
    testing.expect(t,asked(&world).kind==.Look_Along)
}

@(test)
influence_maps_follow_the_teams :: proc(t:^testing.T) {
    world:Behavior_World
    if !test_world_init(t,&world) {return}
    defer test_world_destroy(&world)
    if !testing.expect(t,phys.test_state_make(&world.physics)) {return}
    influence:Influence
    defer influence_free(&influence)
    reader:=placed(&world,{})
    core.add(&world.mind_agents,reader,Mind_Agent{mind=mind_name("reader")})
    core.add(&world.perceivers,reader,PERCEIVER_DEFAULT)
    core.add(&world.perceivables,reader,Perceivable{})
    test_world_settle(&world)
    calls:=0
    {
        context.allocator=refusing_allocator(&calls)
        influence_update(&influence,core.ref(&world.settings),core.read(&world.perceivables),
            core.read(&world.worlds),core.ref(&world.physics),{dt=1.0/60,playing=true},{})
    }
    testing.expect_value(t,calls,0)
    testing.expect(t,!ai.influence_ready(&influence.grid) && influence.sweep==0)
    world.settings.influence_enabled=true
    world.settings.influence_size,world.settings.influence_cells=32,32*32*INFLUENCE_TEAMS
    influence_update(&influence,core.ref(&world.settings),core.read(&world.perceivables),
        core.read(&world.worlds),core.ref(&world.physics),{tick=1,dt=1.0/60,playing=true},{})
    testing.expect(t,ai.influence_ready(&influence.grid) && influence.sweep>0)
    testing.expect(t,influence.grid.known[0]==1,"the enabled cover pass measured the grid")
    world.settings.influence_rays=0
    red,blue:=core.create(&world.entities),core.create(&world.entities)
    core.add(&world.perceivables,red,Perceivable{team=1})
    core.add(&world.perceivables,blue,Perceivable{team=2})
    core.add(&world.worlds,red,core.World_Transform{transform={position={-10,0,0},rotation=1,scale=1}})
    core.add(&world.worlds,blue,core.World_Transform{transform={position={10,0,0},rotation=1,scale=1}})
    test_world_settle(&world)
    for tick in 0..<20 {
        // Made on the first tick; the others do not allocate.
        saved:=context.allocator
        if tick>0 {context.allocator=refusing_allocator(&calls)}
        influence_update(&influence,core.ref(&world.settings),core.read(&world.perceivables),core.read(&world.worlds),core.ref(&world.physics),{tick=u64(tick),dt=1.0/60,playing=true},{})
        context.allocator=saved
    }
    testing.expect_value(t,calls,0)
    reds:=Teams(1<<1)
    testing.expect(t,influence_at(&influence,{-10,0,0},reds)>0.5)
    testing.expect(t,influence_at(&influence,{-10,0,0},reds)>influence_at(&influence,{-4,0,0},reds))
    testing.expect(t,influence_at(&influence,{10,0,0},reds)<0.05 && influence_at(&influence,{10,0,0},Teams(1<<2))>0.5)
    testing.expect(t,influence_at(&influence,{-10,0,0},reds|Teams(1<<2))>=influence_at(&influence,{-10,0,0},reds))
    testing.expect_value(t,cover_at(&influence,{-10,0,0},{10,0,0}),0)
    world.settings.influence_enabled=false
    influence_update(&influence,core.ref(&world.settings),core.read(&world.perceivables),core.read(&world.worlds),core.ref(&world.physics),{tick=20,dt=1.0/60,playing=true},{})
    testing.expect_value(t,influence_at(&influence,{-10,0,0},reds),0)
}

// Random crowds of perceivers and perceivables, near and far apart, on both
// sides of the origin: what each remembers after a look through the grid is
// what looking at every perceivable in the order of their table gives, with
// rays for all and with rays for a few.
@(test)
perceivers_find_by_the_grid_whom_they_would_among_every_perceivable :: proc(t:^testing.T) {
    round :: proc(t:^testing.T,seed:u64,spread:f32,rays:i32) {
        f:Sight_World
        if !test_world_init(t,&f.behavior) {return}
        defer sight_world_destroy(&f)
        f.settings.rays=rays
        rng:=mm.rng_make(seed)
        somewhere :: proc(rng:^mm.Rng,spread:f32) -> mm.Vec3 {
            return {mm.random_range(rng,-spread,spread),mm.random_range(rng,-3,3),mm.random_range(rng,-spread,spread)}
        }
        for i in 0..<70 {
            e:=core.create(&f.entities)
            pose:=mm.Transform{position=somewhere(&rng,spread),rotation=mm.quat_axis_angle({0,1,0},mm.random_range(&rng,-4,4)),scale=1}
            core.add(&f.worlds,e,core.World_Transform{transform=pose})
            if i%3!=0 {core.add(&f.perceivables,e,Perceivable{team=Team(i%4),point=mm.random_range(&rng,0,2)})}
            if i%2==0 {
                watch:=PERCEIVER_DEFAULT
                watch.sight=mm.random_range(&rng,2,70)
                watch.angle=mm.random_range(&rng,0.2,3.5)
                watch.notices=Teams(1+u32(mm.random_range(&rng,0,15)))
                core.add(&f.perceivers,e,watch)
            }
        }
        sight_tick(&f,0) // gives them their Perception
        sight_tick(&f,0.1)
        left:=int(rays)
        seen:=0
        for row in 0..<core.count(&f.perceivers) {
            e:=core.entity_at(&f.perceivers,row)
            p:=f.perceivers.values[row]
            pose:=core.edit(&f.worlds,e)
            eye:=pose.position+mm.Vec3{0,p.eyes,0}
            expected:[ai.PERCEPTION_CAPACITY]core.Entity
            count,total:=0,0
            for target in 0..<core.count(&f.perceivables) {
                if left<=0 {break}
                subject:=core.entity_at(&f.perceivables,target)
                other:=f.perceivables.values[target]
                at:=core.edit(&f.worlds,subject)
                if subject==e || u32(p.notices)&(1<<u32(other.team))==0 || !ai.sight_in_cone(eye,mm.quat_forward(pose.rotation),at.position+mm.Vec3{0,other.point,0},p.sight,p.angle) {continue}
                left-=1
                total+=1
                if count<len(expected) {expected[count]=subject;count+=1}
            }
            seen+=total
            mine:=core.edit(&f.perceptions,e)
            if !testing.expect(t,mine!=nil) {return}
            testing.expectf(t,int(mine.memory.count)==count,"seed %d: perceiver %d remembers %d of the %d it sees",seed,row,mine.memory.count,total)
            for subject in expected[:count] {testing.expectf(t,ai.memory_find(&mine.memory,u64(subject))!=nil,"seed %d: perceiver %d does not remember %v, which it sees",seed,row,subject)}
        }
        testing.expectf(t,seen>10,"seed %d: the perceivers see %d in all: the scene shows little",seed,seen)
        testing.expect_value(t,f.problems.count,0)
    }
    spreads:=[?]f32{6,25,60,150,25,60}
    for spread,i in spreads {round(t,u64(40+i),spread,1<<20 if i<4 else 45)}
}

// With nobody to look at or hear and nothing remembered, perception looks at
// no perceiver and makes no grid; with no request and none waiting, the
// places touch nothing; and the smart objects are gone through only when
// their table or that of their states changed.
@(test)
a_tick_with_nothing_to_do_goes_through_no_row :: proc(t:^testing.T) {
    f:Sight_World
    if !test_world_init(t,&f.behavior) {return}
    defer sight_world_destroy(&f)
    guard:=placed(&f,{})
    watch:=PERCEIVER_DEFAULT
    watch.forget=1
    core.add(&f.perceivers,guard,watch)
    sight_tick(&f,0)
    sight_tick(&f,0.1)
    testing.expect(t,len(f.sight.grid.items)==0 && len(f.sight.rows)==0 && f.turns.remembering==0)
    // A memory forged behind its back would be forgotten by a tick that looked at the perceiver.
    ghost:=u64(1<<40)
    ai.memory_perceive(&core.edit(&f.perceptions,guard).memory,ghost,{},.Sight,1,0)
    sight_tick(&f,50)
    testing.expect(t,ai.memory_find(&core.edit(&f.perceptions,guard).memory,ghost)!=nil && len(f.sight.grid.items)==0)
    ai.memory_remove(&core.edit(&f.perceptions,guard).memory,ghost)
    // Someone to look at, a noise or a memory: it works again, and the count of memories follows.
    target:=placed(&f,{0,0,-5})
    core.add(&f.perceivables,target,Perceivable{point=1})
    sight_tick(&f,60)
    mine:=core.edit(&f.perceptions,guard)
    testing.expect(t,ai.memory_find(&mine.memory,u64(target))!=nil && f.turns.remembering==1 && len(f.sight.grid.items)>0)
    core.remove(&f.perceivables,target)
    sight_tick(&f,60.1)
    testing.expect_value(t,f.turns.remembering,1)
    sight_tick(&f,70)
    testing.expect(t,core.edit(&f.perceptions,guard).memory.count==0 && f.turns.remembering==0)
    noise(&f.noises,{position={0,0,2},loudness=10})
    sight_tick(&f,71)
    testing.expect_value(t,f.turns.remembering,1)

    core.disable(&f.perceivers,guard)
    sight_tick(&f,72)
    testing.expect(t,!core.has(&f.perceptions,guard) && f.turns.remembering==0)
    core.enable(&f.perceivers,guard)
    sight_tick(&f,73)
    testing.expect(t,core.has(&f.perceptions,guard) && len(perceived(&f.perceptions,guard))==0)

    // No request and none waiting: no table is looked at, the results least of all.
    places:Places
    places_run(&f.requests,nil,{places=&places},{},nil,nil)

    // The objects get their state when they come; a tick after, with the tables as they were, none is gone through.
    box:=placed(&f,{})
    core.add(&f.objects,box,Smart_Object{})
    test_world_settle(&f.behavior)
    smart_update(core.read(&f.objects),&f.states,&f.uses,{seconds=0})
    test_world_settle(&f.behavior)
    testing.expect(t,core.has(&f.states,box))
    smart_update(core.read(&f.objects),&f.states,&f.uses,{seconds=1})
    test_world_settle(&f.behavior)
    shapes:=f.uses.shapes
    testing.expect(t,!core.reshaped(&f.objects,&shapes[0]) && !core.reshaped(&f.states,&shapes[1]))
    // One without its state is not looked for while the tables say nothing changed.
    other:=placed(&f,{})
    core.add(&f.objects,other,Smart_Object{})
    test_world_settle(&f.behavior)
    changed:=f.uses.shapes
    _=core.reshaped(&f.objects,&f.uses.shapes[0]) | core.reshaped(&f.states,&f.uses.shapes[1])
    smart_update(core.read(&f.objects),&f.states,&f.uses,{seconds=2})
    test_world_settle(&f.behavior)
    testing.expect(t,!core.has(&f.states,other))
    f.uses.shapes=changed
    smart_update(core.read(&f.objects),&f.states,&f.uses,{seconds=3})
    test_world_settle(&f.behavior)
    testing.expect(t,core.has(&f.states,other))
}

@(test)
visibility_tests_use_their_own_collision_layers :: proc(t:^testing.T) {
    f:Sight_World
    if !test_world_init(t,&f.behavior) {return}
    defer sight_world_destroy(&f)
    if !testing.expect(t,phys.test_state_make(&f.physics)) {return}
    clip_layer :: phys.Collision_Layers(1<<4)
    sight_layer :: phys.Collision_Layers(1<<5)
    observer:=placed(&f,{})
    target:=placed(&f,{0,0,-6})
    p:=PERCEIVER_DEFAULT
    p.sight_layers=sight_layer
    core.add(&f.perceivers,observer,p)
    core.add(&f.perceivables,target,PERCEIVABLE_DEFAULT)
    sight_tick(&f,0)
    collision:=phys.COLLISION_SETTINGS_DEFAULT
    for layer,i in ([2]phys.Collision_Layers{clip_layer,sight_layer}) {
        wall:=core.create(&f.entities)
        body,err:=phys.owned_body_create(&f.physics,{1,wall,0},{0,1.5,-2-f32(i)},1)
        if !testing.expect(t,err==.None) {return}
        collider:=phys.collider_box({1,2,0.1})
        phys.collision_custom(&collider,layer,phys.COLLISION_LAYERS_ALL)
        if !testing.expect(t,phys.owned_shape_create(&f.physics,&collision,body,{collider=collider,rotation=1})!=0) {
            return
        }
        sight_tick(&f,f64(i+1)/60)
        observations:=perceived(&f.perceptions,observer)
        testing.expect(t,(len(observations)!=0 && observations[0].last==u64(i+1))==(i==0))
        why:=sight_why(core.read(&f.perceivers),core.read(&f.perceptions),
            core.read(&f.perceivables),core.read(&f.worlds),core.read(&f.fars),
            core.ref(&f.settings),core.ref(&f.physics),observer,target)
        testing.expect(t,why.reason==(.Seen if i==0 else .Blocked))
        if i==1 {testing.expect_value(t,why.blocker,wall)}
        test:=Place_Test{measure=.Visible,from=.Querier,sight_layers=sight_layer}
        input:=place_measure(test,{rotation=1,scale=1},{0,0,-6},observer,
            &f.perceivers,core.ref(&f.physics),nil)
        testing.expect_value(t,input,f32(1-i))
    }
}

@(test)
steady_sight_reuses_its_grid_and_candidate_scratch :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    f:Sight_World
    if !test_world_init(t,&f.behavior) {return}
    defer sight_world_destroy(&f)
    observer:=placed(&f,{})
    core.add(&f.perceivers,observer,PERCEIVER_DEFAULT)
    for i in 0..<128 {
        at:=mm.Vec3{f32(i%8)-4,0,-6-f32(i/8)*0.25}
        if i>=8 {at.x+=80}
        target:=placed(&f,at)
        core.add(&f.perceivables,target,PERCEIVABLE_DEFAULT)
    }
    for tick in 1..=3 {sight_tick(&f,f64(tick)/60)}
    if !testing.expect(t,len(perceived(&f.perceptions,observer))>0) {return}
    if !testing.expect(t,reserve(&f.events.items,32)==nil) {return}
    core.edit(&f.worlds,observer).position.x=80
    test_world_settle(&f)
    allocations:=tracker.total_allocation_count
    for tick in 4..=24 {sight_tick(&f,f64(tick)/60)}
    testing.expect_value(t,tracker.total_allocation_count,allocations)
}

// The agents navigation let onto a link cross it by its offer together, as
// many as Nav_Link.capacity lets start: cross_act claims nothing, so neither
// the offer's users nor claims held by others make one of them wait.
@(test)
a_crossing_counts_its_crossers_only_by_the_link :: proc(t:^testing.T) {
    f:Behavior_World
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    use :: Smart_Use(1)
    now:=clock_at(60,1)
    walkers:=[2]core.Entity{placed(&f,{}),placed(&f,{})}
    nearby:=placed(&f,{})
    link:=placed(&f,{4,0,0})
    for walker in walkers {core.add(&f.paths,walker,nav.Nav_Path{state=.Crossing,manual=true,link_entity=link})}
    offers:Smart_Object
    for i in 0..<6 {
        offers.offers[i]={use=use,at={f32(i),0,0},users=1}
        by:=core.create(&f.entities)
        key:=smart_key({object=link,offer=i})
        if !testing.expect(t,claim_take(&f.claims,key,by,1,now)) {return}
    }
    core.add(&f.objects,link,offers)
    core.add(&f.objects,nearby,Smart_Object{offers={0={use=use}}})
    test_world_settle(&f)

    w:=Mind_World{
        objects=core.read(&f.objects),states=core.read(&f.states),worlds=core.read(&f.worlds),
        paths=core.read(&f.paths),requests=&f.moves,claims=&f.claims,time=now,
    }
    minds:[2]ai.Mind
    contexts:[2]ai.Mind_Context
    acts:[2]ai.Act(Smart_Act)
    for walker,i in walkers {
        contexts[i]={user=&w,holder=u64(walker),tick=now.tick,dt=now.dt,reservations=&f.claims.reservations}
        acts[i]={ctx=&contexts[i],mind=&minds[i],frame=&minds[i].main,phase=.Enter}
        testing.expect_value(t,cross_act(&acts[i],use,{entity=walker},0),ai.Status.Running)
        testing.expectf(t,ai.stage(&acts[i])==2,"walker %d crosses at once: stage %d",i,ai.stage(&acts[i]))
        testing.expect(t,minds[i].main.reserved=={},"it holds no claim")
    }
    skips:=0
    for asked in f.moves.queue.items {if asked.kind==.Crossing_Skip {skips+=1}}
    testing.expect_value(t,skips,2)
    // An offer closed to it (spent) makes it wait at the start.
    core.add(&f.states,link,Smart_State{used={0=1,1=1,2=1,3=1,4=1,5=1}})
    for &offer in core.edit(&f.objects,link).offers {offer.uses=1}
    test_world_settle(&f)
    minds[0]={}
    testing.expect_value(t,cross_act(&acts[0],use,{entity=walkers[0]},0),ai.Status.Running)
    testing.expect_value(t,ai.stage(&acts[0]),0)

    index:Smart_Index
    defer smart_index_free(&index)
    view:=mind_smart_view(&acts[0])
    view.index=core.ref(&index)
    if !testing.expect(t,smart_index_update(&index,view.objects)) {return}
    nearest,ok:=smart_nearest(view,use,{},20,{entity=walkers[0]})
    testing.expect(t,ok && nearest.object==nearby)
}

@(private="file")
@(step="fixed",server)
standalone_tactics :: proc(
    patrols:^core.Table(Patrol),splines:^core.Table(volume.Spline,.Read),
    worlds:^core.Table(core.World_Transform,.Read),perceptions:^core.Table(Perception,.Read),
    claims:^Claims,requests:^Place_Requests,time:core.Time,
) {
    for row in 0..<core.count(patrols) {
        actor:=core.entity_at(patrols,row)
        pose,_:=core.get(worlds,actor)
        subject,found:=perception_best(perceptions,actor,pose.position)
        if !found {continue}
        key:=attack_token(core.Entity(subject.subject))
        if !claim_renew(claims,key,actor,time) && !claim_take(claims,key,actor,1,time) {continue}
        p:=core.edit_at(patrols,row)
        spline,has:=core.get(splines,p.path)
        path,placed:=core.get(worlds,p.path)
        if !has || !placed || !patrol_advance(p,&spline) {continue}
        point,ok:=patrol_waypoint(p,&spline,path.transform)
        if !ok {continue}
        place_query(requests,{querier=actor,center=.Point,point=point,layout=.Grid,outer=1,spacing=1})
    }
}

@(test)
a_step_can_perceive_take_a_token_query_places_and_patrol_without_a_mind :: proc(t:^testing.T) {
    f:Sight_World
    if !test_world_init(t,&f.behavior) {return}
    defer sight_world_destroy(&f)
    places:Places
    defer places_free(&places)
    scout:=placed(&f,{})
    target:=placed(&f,{0,0,-6})
    rival:=placed(&f,{})
    path:=placed(&f,{2,0,0})
    core.add(&f.perceivers,scout,PERCEIVER_DEFAULT)
    core.add(&f.perceivables,target,PERCEIVABLE_DEFAULT)
    core.add(&f.patrols,scout,Patrol{path=path,mode=.Once})
    core.add(&f.splines,path,volume.Spline{count=2,points={1={position={4,0,0}}}})
    sight_tick(&f,0)
    sight_tick(&f,1)
    time:=clock_at(60,1)
    standalone_tactics(&f.patrols,core.read(&f.splines),core.read(&f.worlds),
        core.read(&f.perceptions),&f.claims,&f.requests,time)

    key:=attack_token(target)
    testing.expect(t,claim_held(&f.claims,key,scout,time))
    testing.expect(t,claim_use(&f.claims,key,scout,time))
    testing.expect(t,!claim_open(&f.claims,key,rival,1,time,1))
    time.tick+=1
    testing.expect(t,claim_renew(&f.claims,key,scout,time))
    time.tick+=1
    testing.expect(t,claim_held(&f.claims,key,scout,time))
    testing.expect(t,!claim_renew(&f.claims,key,scout,{tick=time.tick+1}))
    claim_release(&f.claims,key,scout)
    testing.expect(t,claim_take(&f.claims,key,rival,1,time))

    p,_:=core.get(&f.patrols,scout)
    testing.expect_value(t,p.next,u16(1))
    request:=f.requests.last
    _,ready:=place_result(&f.results,scout,request)
    testing.expect(t,!ready && request!=0)
    places_run(&f.requests,&f.results,test_place_world(&f.behavior,&places,time.tick),{},nil,&f.problems)
    test_world_settle(&f)
    answer,found:=place_result(&f.results,scout,request)
    testing.expect(t,found && answer.status==.Found && answer.count>0)
    testing.expect(t,abs(answer.points[0].x-6)<=1)
    testing.expect_value(t,core.count(&f.mind_agents),0)
}

// Eye y=-32. Both points land on a grid boundary after the offset, in the reverse
// of the order of their cells. Their origins alone are outside sight.
@(test)
sight_uses_the_aim_point_and_the_table_order_across_floors :: proc(t:^testing.T) {
    f:=new(Sight_World)
    defer free(f)
    if !test_world_init(t,&f.behavior) {return}
    defer sight_world_destroy(f)
    if !testing.expect(t,phys.test_state_make(&f.physics)) {return}
    f.settings.rays=1
    e:=placed(f,{-16,-72,-32})
    p:=PERCEIVER_DEFAULT
    p.sight,p.angle,p.eyes,p.notices=16,mm.PI,40,2
    core.add(&f.perceivers,e,p)
    a,b,out:=placed(f,{-16,40,-32}),placed(f,{-16,-110,-32}),placed(f,{-16,-48.01,-32})
    core.add(&f.perceivables,a,Perceivable{team=1,point=-56})
    core.add(&f.perceivables,b,Perceivable{team=1,point=62})
    core.add(&f.perceivables,out,Perceivable{team=1})
    sight_tick(f,0)
    for tick in 1..=2 {
        sight_tick(f,f64(tick)/60)
        seen:=perceived(&f.perceptions,e)
        if !testing.expect_value(t,len(seen),tick) {return}
        testing.expect_value(t,core.Entity(seen[tick-1].subject),a if tick==1 else b)
        testing.expect_value(t,seen[tick-1].last,u64(tick))
    }
    // The previous target stays in the wider cone. A new team takes effect immediately.
    core.edit(&f.worlds,b).position.y-=1
    core.edit(&f.perceivables,a).team=2
    core.edit(&f.perceivables,out).team=2
    f.settings.rays=4
    sight_tick(f,3.0/60)
    testing.expect_value(t,perceived(&f.perceptions,e)[1].last,u64(3))
    testing.expect_value(t,perceived(&f.perceptions,e)[0].last,u64(1))
    core.edit(&f.perceivers,e).notices=4
    core.edit(&f.worlds,out).position.y=-47
    sight_tick(f,4.0/60)
    seen:=perceived(&f.perceptions,e)
    if !testing.expect_value(t,len(seen),3) {return}
    testing.expect(t,seen[0].last==4 && seen[1].last==3 && seen[2].subject==u64(out))
}

@(test)
two_distant_groups_and_a_step_without_minds_read_fresh_cover :: proc(t:^testing.T) {
    w:=new(Behavior_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    if !testing.expect(t,phys.test_state_make(&w.physics)) {return}
    maps:Influence
    defer influence_free(&maps)
    center:=mm.Vec3{3000,120,-4000}
    w.settings.influence_enabled=true
    w.settings.influence_center=center
    w.settings.influence_size,w.settings.influence_cells,w.settings.influence_rays=64,64*64*INFLUENCE_TEAMS,450
    spots:=[2]mm.Vec3{center+{-39,0,1},center+{39,0,1}}
    collision:=phys.COLLISION_SETTINGS_DEFAULT
    for at,i in spots {
        source:=placed(w,at)
        core.add(&w.perceivables,source,Perceivable{team=Team(i+1)})
        ground,err:=phys.owned_body_create(&w.physics,{1,source,0},at,1)
        if !testing.expect_value(t,err,phys.Owned_Error.None) {return}
        for shape in ([2]phys.Owned_Shape{
            {position={0,-0.5,0},rotation=1,collider=phys.collider_box({8,0.5,8})},
            {position={1.25,1,0},rotation=1,collider=phys.collider_box({0.1,1,2})},
        }) {
            if !testing.expect(t,phys.owned_shape_create(&w.physics,&collision,ground,shape)!=0) {return}
        }
    }
    test_world_settle(w)
    run :: proc(w:^Behavior_World,maps:^Influence,generation:u32=1) {
        influence_update(maps,core.ref(&w.settings),core.read(&w.perceivables),core.read(&w.worlds),
            core.ref(&w.physics),{dt=1.0/60,playing=true},{changes=generation})
    }
    run(w,&maps)
    for at,i in spots {
        testing.expect_value(t,place_measure({measure=.Cover},{position=at+{5,0,0}},at,core.NONE,
            core.read(&w.perceivers),core.ref(&w.physics),&maps),f32(1))
        testing.expect(t,influence_at(&maps,at,Teams(2<<uint(i)))>0.5)
        testing.expect_value(t,cover_at(&maps,at,at-{5,0,0}),0)
    }
    core.edit_dirty_at(&w.perceivables,0).team=3
    test_world_settle(w)
    w.settings.influence_rays=0
    run(w,&maps)
    testing.expect(t,influence_at(&maps,spots[0],8)>0.5)
    for at in spots {testing.expect_value(t,cover_at(&maps,at,at+{5,0,0}),0)}
    w.settings.influence_rays=450
    run(w,&maps)
    for at in spots {testing.expect_value(t,cover_at(&maps,at,at+{5,0,0}),1)}
    for e in w.perceivables.entities {core.remove(&w.perceivables,e)}
    test_world_settle(w)
    // No sources, still a cover reader. A new scene cannot inherit any layer of the old map.
    run(w,&maps,2)
    for at in spots {
        testing.expect_value(t,influence_at(&maps,at,6),0)
        testing.expect_value(t,cover_at(&maps,at,at+{5,0,0}),0)
    }
    w.settings.influence_enabled=false
    run(w,&maps,2)
    testing.expect(t,!ai.influence_ready(&maps.grid))
    w.settings.influence_enabled=true
    w.settings.influence_center=spots[0]-{1,0,1}
    w.settings.influence_size=4
    run(w,&maps,2)
    testing.expect_value(t,cover_at(&maps,spots[0],spots[0]+{5,0,0}),1)
    testing.expect_value(t,influence_at(&maps,spots[0],6),0)
}

// The remote observer sees both active and remote subjects. A sleeping section
// contributes neither a subject nor an observer, and a local ray never sees a remote row.
@(test)
far_sight_reads_disabled_rows_only_when_the_agent_is_roaming :: proc(t:^testing.T) {
    w:=new(Crowd_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    local,remote,sleeping:=core.create(&w.entities),core.create(&w.entities),core.create(&w.entities)
    for e,i in ([3]core.Entity{local,remote,sleeping}) {
        p:=PERCEIVER_DEFAULT
        p.angle=mm.PI
        core.add(&w.observers,e,p)
        core.add(&w.targets,e,PERCEIVABLE_DEFAULT)
        core.add(&w.worlds,e,core.World_Transform{transform={position={0,0,-f32(i)*2},rotation=1,scale=1}})
        if e!=local {core.add(&w.disabled,e,core.Disabled{})}
    }
    core.add(&w.fars,remote,nav.Nav_Far{})
    core.add(&w.memories,remote,Perception{})
    test_world_settle(w)
    s:Sight
    defer sight_free(&s)
    problems:core.Problems
    for tick in ([3]u64{1,2,31}) {
        perception_update(core.read(&w.observers),&w.memories,core.read(&w.targets),
            core.read(&w.worlds),{},&w.turns,&s,&w.noises,&w.events,{},core.read(&w.fars),
            core.ref(&w.entities),{tick=tick,dt=1.0/60,playing=true},&problems)
        test_world_settle(w)
        seen:=perceived(&w.memories,remote)
        if !testing.expect_value(t,len(seen),1) {return}
        testing.expect(t,seen[0].subject==u64(local) && seen[0].last==(1 if tick==2 else tick))
        testing.expect_value(t,len(perceived(&w.memories,local)),0)
        testing.expect_value(t,len(perceived(&w.memories,sleeping)),0)
    }
    why :: proc(w:^Crowd_World,e,subject:core.Entity) -> Sight_Reason {
        return sight_why(core.read(&w.observers),core.read(&w.memories),core.read(&w.targets),
            core.read(&w.worlds),core.read(&w.fars),{},{},e,subject).reason
    }
    testing.expect_value(t,why(w,remote,local),Sight_Reason.Seen)
    testing.expect_value(t,why(w,local,remote),Sight_Reason.Unseeable)
    testing.expect_value(t,why(w,remote,sleeping),Sight_Reason.Unseeable)
    core.add(&w.fars,sleeping,nav.Nav_Far{})
    test_world_settle(w)
    testing.expect_value(t,why(w,remote,sleeping),Sight_Reason.Seen)
    core.disable(&w.targets,sleeping)
    test_world_settle(w)
    testing.expect_value(t,why(w,remote,sleeping),Sight_Reason.Unseeable)
}
