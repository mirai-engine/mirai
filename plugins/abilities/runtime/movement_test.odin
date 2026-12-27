package abilities

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:strings"
import "core:testing"
import "mirai:core"
import inp "mirai:engine/input"
import "mirai:std/base"
import anim "plugins:animation/runtime"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

// Movement abilities written as data over physics and locomotion: what a game's economy asks of
// its characters (a sprint that spends energy, a jump off a ledge) is an Ability sheet plus, for
// what the world decides (a ledge ahead), a few lines of the game that ask the locomotion query and
// use the ability. The locomotion plugin holds no such rules. templates/game is the recipe.

@(private="file") ENERGY :: Ability_Attribute(1)
@(private="file") SPEED :: Ability_Attribute(2)
@(private="file") JUMP_ATTR :: Ability_Attribute(3)
@(private="file") ACCEL_ATTR :: Ability_Attribute(4)
@(private="file") SPRINT :: 0
@(private="file") LEDGE_JUMP :: 1
@(private="file") TABLE :: base.Asset_Id{9,9}
@(private="file") JUMP :: inp.Action_Mask(1) // Walk_Action.Jump with the actions from 0
@(private="file") FALLING :: Ability_Modes(1<<u32(locomotion.MODE_FALLING))
@(private="file") WALKING :: Ability_Modes(1<<u32(locomotion.MODE_WALKING))
@(private="file") SLIDING :: Ability_Modes(1<<u32(locomotion.MODE_SLIDING))

@(private)
@(test_world)
Movement_World :: struct {
    using world:Test_World,
    using physics:phys.Test_Physics,
    users:core.Table(Ability_User),
    states:core.Table(Ability_State),
    tracking:core.Table(Ability_Tracking),
    locals:core.Table(Ability_Local),
    loco_states:core.Table(locomotion.Locomotion_State),
    inputs:core.Table(inp.Move_Input),
    walks:core.Table(locomotion.Walk),
    flights:core.Table(locomotion.Fly),
    swims:core.Table(locomotion.Swim),
    remotes:core.Table(core.Remote),
    paces:core.Table(core.Own_Pace),
    loco_requests:locomotion.Locomotion_Requests,
    loco_events:locomotion.Locomotion_Events,
    ability_requests:Ability_Requests,
    animations:anim.Animation_Requests,
    places:core.Places,
}

@(private="file")
Movement :: struct {
    using w:Movement_World,
    using host:phys.Test_Physics_Host,
    cache:Ability_Sheets,
    checks:Ability_Attributes,
    sheets:[2]Ability,
    rows:[2]core.Record_Row,
    index:[2]u32,
    set:core.Record_Set,
    time:core.Time,
    e:core.Entity,
}

// A runner with a Walk and an Ability_User with energy and a speed attribute, and the two sheets: a
// sprint that runs 40% faster for 15 energy a second while energy lasts, and a jump off a ledge that
// needs 6 m/s and adds 8 m/s forward on top of the jump for 0.2 s; the game uses it when the ground
// falls away ahead (ledge_jump_ask).
@(private="file")
movement_init :: proc(t:^testing.T,f:^Movement,position:[3]f32) -> bool {
    if !test_world_init(t,&f.w) {return false}
    f.settings={bodies=32,shapes=32,contacts=256,joints=4,characters=4}
    f.gravity={0,-9.81,0}
    walking:=Ability_Modes(1<<u32(locomotion.MODE_WALKING))
    f.sheets[SPRINT]={duration=100,modes=walking}
    f.sheets[SPRINT].conditions[0]={attribute=ENERGY,at_least=10}
    f.sheets[SPRINT].costs[0]={attribute=ENERGY,per_second=15}
    f.sheets[SPRINT].windows[0]={from=0,to=100,modify={attribute=SPEED,more=0.4}}
    f.sheets[LEDGE_JUMP]={duration=0.2,modes=walking}
    f.sheets[LEDGE_JUMP].conditions[0]={kind=.Speed,at_least=6}
    f.sheets[LEDGE_JUMP].windows[0]={from=0,to=0.2,move={velocity={0,0,-8},mix=.Additive}}
    for i in 0..<2 {f.rows[i],f.index[i]={table=TABLE,row=core.Record_Id(i+1)},u32(i)}
    f.set={size=size_of(Ability),rows=f.rows[:],index=f.index[:],values=mem.slice_to_bytes(f.sheets[:])}
    f.e=core.create(&f.entities)
    core.add(&f.transforms,f.e,core.Transform{position,1,{1,1,1}})
    core.add(&f.colliders,f.e,phys.collider_character())
    core.add(&f.characters,f.e,phys.character_default())
    walk:=locomotion.WALK_DEFAULT
    walk.turn_speed=0
    core.add(&f.walks,f.e,walk)
    core.add(&f.inputs,f.e,inp.Move_Input{})
    user:=Ability_User{speed=SPEED}
    user.attributes[0]={attribute=ENERGY,base=30,max=30,regen=5}
    user.attributes[1]={attribute=SPEED,base=1}
    core.add(&f.users,f.e,user)
    f.time={tick=1,dt=1.0/60,playing=true}
    test_world_settle(&f.w)
    ability_rows({&f.users,&f.states,&f.tracking,&f.locals,nil},&f.checks,&f.problems,f.time)
    test_world_settle(&f.w)
    return true
}

@(private="file")
movement_destroy :: proc(f:^Movement) {
    core.value_free(&f.cache,type_info_of(Ability_Sheets))
    core.entity_map_destroy(&f.checks.entries)
    phys.test_host_destroy(&f.host)
    test_world_destroy(&f.w)
}

@(private="file")
movement_box :: proc(f:^Movement,half,position:[3]f32) {
    e:=core.create(&f.entities)
    core.add(&f.transforms,e,core.Transform{position,1,{1,1,1}})
    core.add(&f.colliders,e,phys.collider_box(half))
}

@(private="file")
movement_world :: proc(f:^Movement) -> Ability_World {
    return {time=f.time,characters=core.read(&f.characters),locomotions=core.read(&f.loco_states),grounds=core.read(&f.character_states),
        motions=core.read(&f.bodies),inputs=core.read(&f.inputs),worlds=core.read(&f.worlds),remotes=core.read(&f.remotes),paces=core.read(&f.paces),clock=core.CLOCK_DEFAULT,
        physics=core.ref(&f.state),moves=&f.loco_requests,animations=&f.animations,problems=&f.problems}
}

// Ticks of the loop: abilities, then locomotion, then physics, with the runner asked to go along
// move in the axes of its look with buttons held.
@(private="file")
movement_tick :: proc(f:^Movement,move:[3]f32,ticks:=1,buttons:=inp.Action_Mask(0)) {
    actions:=inp.Input_Of(locomotion.Walk_Action){}
    for _ in 0..<ticks {
        core.edit(&f.inputs,f.e)^={move=move,buttons=buttons}
        test_world_settle(&f.w)
        w:=movement_world(f)
        abilities_tick({&f.users,&f.states,&f.tracking,&f.locals,nil},{abilities={&f.set}},&f.cache,&f.checks,&f.ability_requests,nil,&w,physics_overlap)
        test_world_settle(&f.w)
        locomotion.locomotion_prepare(core.read(&f.characters),core.read(&f.colliders),&f.loco_states,&f.moves,core.read(&f.remotes),
            core.read(&f.walks),core.read(&f.flights),core.read(&f.swims),&f.loco_requests,f.time,&f.problems)
        test_world_settle(&f.w)
        locomotion.locomotion_step(core.read(&f.characters),core.read(&f.colliders),&f.loco_states,&f.moves,&f.inputs,core.read(&f.walks),core.read(&f.flights),core.read(&f.swims),
            core.read(&f.character_states),core.read(&f.bodies),core.read(&f.transforms),core.read(&f.parents),core.read(&f.remotes),core.ref(&f.state),
            core.ref(&f.places),core.read(&f.paces),actions,f.time,core.CLOCK_DEFAULT,&f.problems)
        test_world_settle(&f.w)
        phys.test_step(&f.physics,&f.host,f.time.dt)
        test_world_settle(&f.w)
        clear(&f.loco_events.items)
        locomotion.locomotion_settle(&f.loco_states,core.read(&f.characters),core.read(&f.walks),
            core.read(&f.swims),core.read(&f.character_states),core.read(&f.remotes),
            &f.loco_events,f.time,&f.app,&f.problems)
        test_world_settle(&f.w)
        core.time_advance(&f.time)
    }
}

// What the game does for a ledge jump (templates/game, game_ledge_jump): standing, with the ground
// falling away by 1.9 m within 1.5 m ahead along where it goes, jump uses the ability.
@(private="file")
ledge_jump_ask :: proc(f:^Movement,jumped:bool) -> (ledge:bool) {
    ground,_:=core.get(&f.character_states,f.e)
    motion,_:=core.get(&f.bodies,f.e)
    capsule,made:=phys.character_capsule(core.ref(&f.state),f.e)
    if !made || !ground.standing {return}
    ledge=locomotion.ledge_ahead(core.ref(&f.state),capsule,motion.linear-ground.ground_velocity,1.5,1.9)
    if ledge && jumped {ability_use(&f.ability_requests,f.e,{TABLE,core.Record_Id(LEDGE_JUMP+1)})}
    return
}

@(private="file")
flat_speed :: proc(f:^Movement) -> f32 {
    motion,_:=core.get(&f.bodies,f.e)
    return linalg.length(motion.linear.xz)
}

// The energy of the runner on the tick that last ran.
@(private="file")
energy :: proc(f:^Movement) -> f32 {
    user,_:=core.get(&f.users,f.e)
    state,_:=core.get(&f.states,f.e)
    return ability_base(&user,&state,0,f.time.tick-1,f.time.dt)
}

@(private="file")
running :: proc(f:^Movement) -> bool {
    state,_:=core.get(&f.states,f.e)
    return state.ability!={}
}

@(test)
initial_movement_scales_apply_once_even_with_zero_speed :: proc(t:^testing.T) {
    f:=new(Movement);defer free(f)
    if !movement_init(t,f,{0,0,40}) {return}
    defer movement_destroy(f)
    user:=core.edit(&f.users,f.e)
    user.jump,user.acceleration=JUMP_ATTR,ACCEL_ATTR
    user.attributes[2]={attribute=JUMP_ATTR,base=1.5}
    user.attributes[3]={attribute=ACCEL_ATTR,base=2}
    state:=core.edit(&f.states,f.e)
    state.bases[1],state.bases[2],state.bases[3]=0,1.5,2
    core.edit(&f.locals,f.e).values=state.bases
    test_world_settle(&f.w)
    w:=movement_world(f)
    tables:=Ability_Tables{&f.users,&f.states,&f.tracking,&f.locals,nil}
    abilities_tick(tables,{abilities={&f.set}},&f.cache,&f.checks,&f.ability_requests,nil,&w,physics_overlap)
    testing.expect_value(t,len(f.loco_requests.queue.items),3)
    test_world_settle(&f.w)
    locomotion.locomotion_prepare(core.read(&f.characters),core.read(&f.colliders),&f.loco_states,&f.moves,core.read(&f.remotes),
        core.read(&f.walks),core.read(&f.flights),core.read(&f.swims),&f.loco_requests,f.time,&f.problems)
    test_world_settle(&f.w)
    loco,ok:=core.get(&f.loco_states,f.e)
    testing.expect(t,ok && loco.speed_scale==0 && loco.jump_scale==1.5 && loco.acceleration_scale==2)
    core.time_advance(&w.time)
    abilities_tick(tables,{abilities={&f.set}},&f.cache,&f.checks,&f.ability_requests,nil,&w,physics_overlap)
    testing.expect_value(t,len(f.loco_requests.queue.items),0)
}

// A tactical sprint as data: started on the ground with at least 10 energy, its window raises the
// speed attribute by 40%, which scales the locomotion of the runner, and it spends 15 energy a
// second against a regen of 5 until energy cannot pay a tick, when it completes and the runner
// runs at its own speed again while energy comes back.
@(test)
a_tactical_sprint_is_an_ability_that_spends_energy_for_speed_and_recharges :: proc(t:^testing.T) {
    f:=new(Movement)
    defer free(f)
    if !movement_init(t,f,{0,0,40}) {return}
    defer movement_destroy(f)
    movement_box(f,{50,1,50},{0,-1,0})
    movement_tick(f,{0,0,-1},60)
    walk:=locomotion.WALK_DEFAULT
    testing.expectf(t,abs(flat_speed(f)-walk.max_speed)<0.05,"it runs at its walk: %v",flat_speed(f))
    ability_use(&f.ability_requests,f.e,{TABLE,core.Record_Id(SPRINT+1)})
    movement_tick(f,{0,0,-1},60)
    loco,_:=core.get(&f.loco_states,f.e)
    testing.expect(t,running(f),"the sprint runs")
    testing.expectf(t,abs(loco.speed_scale-1.4)<1e-4 && abs(flat_speed(f)-walk.max_speed*1.4)<0.05,"its speed attribute scales its walk: %v at %v",loco.speed_scale,flat_speed(f))
    testing.expectf(t,abs(energy(f)-(30-10))<0.5,"a second costs 15 less a regen of 5: %v",energy(f))
    movement_tick(f,{0,0,-1},150)
    testing.expect(t,!running(f),"it completes when energy cannot pay")
    loco,_=core.get(&f.loco_states,f.e)
    testing.expectf(t,loco.speed_scale==1 && abs(flat_speed(f)-walk.max_speed)<0.05,"back at its own speed: %v at %v",loco.speed_scale,flat_speed(f))
    low:=energy(f)
    ability_use(&f.ability_requests,f.e,{TABLE,core.Record_Id(SPRINT+1)})
    movement_tick(f,{0,0,-1},1)
    testing.expect(t,!running(f),"under 10 energy it does not start")
    movement_tick(f,{0,0,-1},59)
    testing.expectf(t,abs(energy(f)-low-5)<0.2,"energy comes back at its regen: %v from %v",energy(f),low)
    testing.expect_value(t,f.problems.count,0)
}

// A ledge jump: running at 6 m/s or more (a condition of the sheet) with the ground falling away
// 1.9 m within 1.5 m ahead (the game asks locomotion.ledge_ahead and uses the ability), it starts
// with the jump and its window adds 8 m/s forward on top of it. Far from the edge, or over a lower
// drop, the game does not use it and a jump is a jump.
@(test)
a_ledge_jump_is_a_game_query_that_uses_an_ability_with_a_layered_boost :: proc(t:^testing.T) {
    Case :: struct {drop:f32,ready:bool}
    for c in ([2]Case{{drop=3,ready=true},{drop=1}}) {
        f:=new(Movement)
        defer free(f)
        if !movement_init(t,f,{0,0,10}) {return}
        defer movement_destroy(f)
        movement_box(f,{5,0.5,15},{0,-0.5,0})            // its top at 0, its edge at z -15
        movement_box(f,{20,0.5,40},{0,-c.drop-0.5,-30}) // the ground under it
        core.edit(&f.walks,f.e).max_speed=7
        movement_tick(f,{},20)
        ledge:=&f.sheets[LEDGE_JUMP]
        ready_at:=f32(0)
        ready:=false
        for _ in 0..<300 {
            movement_tick(f,{0,0,-1})
            pose,_:=core.get(&f.transforms,f.e)
            w:=movement_world(f)
            user,_:=core.get(&f.users,f.e)
            local,_:=core.get(&f.locals,f.e)
            ready=condition_holds(&w,f.e,&user,&local,ledge.conditions[0]) && ledge_jump_ask(f,false)
            if pose.position.z>-10 {testing.expectf(t,!ready,"%v: no ledge far from the edge, at z %v",c,pose.position.z)}
            if ready || pose.position.z< -14.8 {ready_at=pose.position.z;break}
        }
        testing.expectf(t,ready==c.ready,"%v: ready %v at z %v",c,ready,ready_at)
        if c.ready {testing.expectf(t,ready_at< -15+1.5+0.05 && ready_at> -15+1.5-0.25,"%v: ready 1.5 m before the edge, at z %v",c,ready_at)}
        before:=flat_speed(f)
        ledge_jump_ask(f,true)
        movement_tick(f,{0,0,-1},1,JUMP)
        movement_tick(f,{0,0,-1},1)
        testing.expect_value(t,running(f),c.ready)
        motion,_:=core.get(&f.bodies,f.e)
        testing.expectf(t,abs(motion.linear.y-4.852)<0.4,"%v: it jumps as its walk does, at %v",c,motion.linear.y) // sqrt(2 g jump_height) of WALK_DEFAULT
        if c.ready {
            testing.expectf(t,abs(flat_speed(f)-(before+8))<0.3,"%v: launched at %v from %v",c,flat_speed(f),before)
        } else {
            testing.expectf(t,abs(flat_speed(f)-before)<0.2,"%v: a plain jump keeps its speed %v: %v",c,before,flat_speed(f))
        }
        testing.expect_value(t,f.problems.count,0)
    }
}

// End-to-end tactical sprint expressed in ability data:
// 115 energy, 15/s drain paused while falling, ended after 1.5 s falling, 52/s regen after a 2 s
// regen_delay, ramped 1.4x speed (0.6224 s), ramped 1.2x jump (0.7265 s), and 3x acceleration.
@(test)
a_tactical_sprint_runs_entirely_from_ability_data :: proc(t:^testing.T) {
    f:=new(Movement);defer free(f)
    if !movement_init(t,f,{0,0,40}) {return}
    defer movement_destroy(f)
    // High ledge (y=0, z in [5, 45]) and a deep floor below (-20) to test fall_grace off a cliff.
    movement_box(f,{20,1,20},{0,-1,25})
    movement_box(f,{50,1,50},{0,-21,-40})

    walking:=Ability_Modes(1<<u32(locomotion.MODE_WALKING))
    sprint:=&f.sheets[SPRINT]
    falling:=Ability_Modes(1<<u32(locomotion.MODE_FALLING))
    sprint^={duration=100,modes=walking,pause_modes=falling,end_modes=falling,end_grace=1.5}
    sprint.conditions[0]={attribute=ENERGY,at_least=10}
    sprint.costs[0]={attribute=ENERGY,per_second=15}
    sprint.windows[0]={from=0,to=100,modify={attribute=SPEED,more=0.4,ramp_in=0.6224}}
    sprint.windows[1]={from=0,to=100,modify={attribute=JUMP_ATTR,more=0.2,ramp_in=0.7265}}
    sprint.windows[2]={from=0,to=100,modify={attribute=ACCEL_ATTR,more=2.0}}

    u:=core.edit(&f.users,f.e)
    u.speed,u.jump,u.acceleration=SPEED,JUMP_ATTR,ACCEL_ATTR
    u.attributes[0]={attribute=ENERGY,base=115,max=115,regen=52,regen_delay=2.0}
    u.attributes[1]={attribute=SPEED,base=1}
    u.attributes[2]={attribute=JUMP_ATTR,base=1}
    u.attributes[3]={attribute=ACCEL_ATTR,base=1}
    core.edit(&f.states,f.e).bases={0=115,1=1,2=1,3=1}
    test_world_settle(&f.w)

    // Settle on ground and start sprint.
    movement_tick(f,{0,0,-1},30)
    ability_use(&f.ability_requests,f.e,{TABLE,core.Record_Id(SPRINT+1)})
    movement_tick(f,{0,0,-1},1)
    testing.expect(t,running(f),"tactical sprint started")
    loco,_:=core.get(&f.loco_states,f.e)
    testing.expectf(t,abs(loco.acceleration_scale-3.0)<1e-4,"3x acceleration immediate: %v",loco.acceleration_scale)

    // Mid-ramp (~0.3 s): speed and jump are strictly between 1.0 and their targets.
    movement_tick(f,{0,0,-1},18)
    loco,_=core.get(&f.loco_states,f.e)
    testing.expectf(t,loco.speed_scale>1.15 && loco.speed_scale<1.25,"mid-ramp speed_scale: %v",loco.speed_scale)
    testing.expectf(t,loco.jump_scale>1.06 && loco.jump_scale<1.12,"mid-ramp jump_scale: %v",loco.jump_scale)

    // Past both ramps (total 1.0 s): full 1.4x speed, 1.2x jump, 3x accel; ~15 energy drained with
    // zero regen fighting it because regen_delay=2.0.
    movement_tick(f,{0,0,-1},41)
    loco,_=core.get(&f.loco_states,f.e)
    walk:=locomotion.WALK_DEFAULT
    testing.expectf(t,abs(loco.speed_scale-1.4)<1e-4 && abs(flat_speed(f)-walk.max_speed*1.4)<0.05,"full speed_scale %v at %v m/s",loco.speed_scale,flat_speed(f))
    testing.expectf(t,abs(loco.jump_scale-1.2)<1e-4,"full jump_scale: %v",loco.jump_scale)
    testing.expectf(t,abs(energy(f)-(115-15))<0.5,"1 s drained 15 energy without regen: %v",energy(f))

    // Jump while sprinting: boosted apex (~1.44 * 1.2 = 1.728 m), drain pauses in the air, sprint survives landing.
    energy_before_jump:=energy(f)
    apex:f32
    air_ticks:=0
    for i in 0..<90 {
        movement_tick(f,{0,0,-1},1,JUMP if i==0 else 0)
        pose,_:=core.get(&f.transforms,f.e)
        apex=max(apex,pose.position.y)
        ground,_:=core.get(&f.character_states,f.e)
        if !ground.standing {air_ticks+=1}
        if i>10 && ground.standing {break}
    }
    testing.expect(t,running(f),"sprint survives normal jump")
    testing.expectf(t,apex>1.6 && apex<1.85,"boosted jump apex %v m (normal 1.2 m)",apex)
    testing.expect(t,air_ticks>50,"spent substantial ticks airborne")
    // Energy barely dropped (only the 1-2 ground ticks around takeoff/landing), not ~1.1s * 15 = 16.5!
    testing.expectf(t,energy_before_jump-energy(f)<1.5,"drain paused while airborne: lost %v over %d air ticks",energy_before_jump-energy(f),air_ticks)

    // Run off the ledge (z = -5) and fall past end_grace (1.5 s): sprint completes cleanly and scales reset to 1.0.
    for _ in 0..<360 {
        movement_tick(f,{0,0,-1},1)
        if !running(f) {break}
    }
    testing.expect(t,!running(f),"falling past end_grace ended tactical sprint")
    loco,_=core.get(&f.loco_states,f.e)
    testing.expectf(t,abs(loco.speed_scale-1)<1e-4 && abs(loco.jump_scale-1)<1e-4 && abs(loco.acceleration_scale-1)<1e-4,"scales reset to 1 after sprint ends: %v %v %v",loco.speed_scale,loco.jump_scale,loco.acceleration_scale)

    // Energy waits for the full 2.0 s regen_delay (counting from last ground drain before cliff) before regenerating at 52/s.
    e_after_end:=energy(f)
    movement_tick(f,{},15) // 0.25 s after end_grace (about 1.75 s since the last spend < 2.0 s)
    testing.expectf(t,abs(energy(f)-e_after_end)<1e-3,"still waiting on regen_delay: %v vs %v",energy(f),e_after_end)
    movement_tick(f,{},90) // +1.5 s: well past 2.0 s delay -> regenerates strongly at 52/s
    testing.expectf(t,energy(f)>e_after_end+30,"regen resumed at 52/s after regen_delay: %v from %v",energy(f),e_after_end)
    testing.expect_value(t,f.problems.count,0)
}

// The share of the move toward where the runner faces (Move_Forward, the cone of a Walk's sprint at
// 0.5) gates a sprint and, maintained, ends it on the tick the move leaves the cone or stops, as
// Fortnite and UE's sprints check the input: Forward_Speed at 1.5 m/s would still hold 70 degrees
// off at 5 m/s. In its pause_modes (the air) that condition on movement waits, with no per_second
// cost to pause, while a maintained attribute is still measured: energy lost in the air ends it.
@(test)
maintained_conditions_on_movement_pause_in_the_air_and_attributes_do_not :: proc(t:^testing.T) {
    f:=new(Movement)
    defer free(f)
    if !movement_init(t,f,{0,0.01,0}) {return}
    defer movement_destroy(f)
    movement_box(f,{60,1,60},{0,-1,0})
    sprint:=&f.sheets[SPRINT]
    sprint.pause_modes=FALLING
    sprint.costs={}
    sprint.conditions[0]={attribute=ENERGY,at_least=10,maintain=true}
    sprint.conditions[1]={kind=.Move_Forward,at_least=locomotion.SPRINT_FORWARD,maintain=true}
    out:[256]u8
    testing.expectf(t,ability_check(sprint,out[:])=="","pause_modes with only a maintained condition on movement is valid: %q",ability_check(sprint,out[:]))
    ahead,at_45,off_70:=[3]f32{0,0,-1},[3]f32{0.7071,0,-0.7071},[3]f32{0.9397,0,-0.342}
    Phase :: struct {name:string,move:[3]f32,buttons:inp.Action_Mask,ticks:int,use:bool,effect:f32,running:bool}
    for p in ([]Phase{
        {name="runs ahead",move=ahead,ticks=30},
        {name="starts ahead",move=ahead,ticks=1,use=true,running=true},
        {name="goes on 45 degrees off",move=at_45,ticks=20,running=true},
        {name="ends 70 degrees off at 5 m/s",move=off_70,ticks=1},
        {name="does not start 70 degrees off",move=off_70,ticks=20,use=true},
        {name="does not start sideways",move={1,0,0},ticks=20,use=true},
        {name="does not start back",move={0,0,1},ticks=20,use=true},
        {name="starts ahead again",move=ahead,ticks=20,use=true,running=true},
        {name="jumps",move=ahead,buttons=JUMP,ticks=1,running=true},
        {name="lets the move go in the air",ticks=12,running=true},
        {name="loses energy in the air",ticks=1,effect=-25},
        {name="lands",ticks=60},
        {name="gets energy back and starts ahead",move=ahead,ticks=20,use=true,effect=25,running=true},
        {name="jumps again",move=ahead,buttons=JUMP,ticks=1,running=true},
        {name="lands without a move",ticks=90},
    }) {
        if p.effect!=0 {ability_effect(&f.ability_requests,f.e,{attribute=ENERGY,amount=p.effect})}
        if p.use {ability_use(&f.ability_requests,f.e,{TABLE,core.Record_Id(SPRINT+1)})}
        movement_tick(f,p.move,p.ticks,p.buttons)
        testing.expectf(t,running(f)==p.running,"%s: running %v",p.name,running(f))
    }
    testing.expect_value(t,f.problems.count,0)
}

// Forward_Speed is signed along where the Character faces, and a bound at 0 is none: at_most -1
// is going back at 1 m/s or more. Where it faces is the yaw of its locomotion once taken, else its
// World_Transform; with neither it does not hold, while Speed needs no facing.
@(test)
forward_speed_is_signed_along_where_the_character_faces :: proc(t:^testing.T) {
    conditions:=[4]Ability_Condition{
        {kind=.Forward_Speed,at_least=1.5},
        {kind=.Forward_Speed,at_most=-1},
        {kind=.Forward_Speed,at_least=-2,at_most=2},
        {kind=.Speed,at_least=4},
    }
    holds :: proc(f:^Movement,w:^Ability_World,conditions:[4]Ability_Condition) -> (h:[4]bool) {
        user,_:=core.get(&f.users,f.e)
        local,_:=core.get(&f.locals,f.e)
        for c,i in conditions {h[i]=condition_holds(w,f.e,&user,&local,c)}
        return
    }
    Move :: struct {name:string,move:[3]f32,holds:[4]bool}
    for c in ([]Move{
        {"ahead",{0,0,-1},{true,false,false,true}},
        {"back",{0,0,1},{false,true,false,true}},
        {"sideways",{1,0,0},{false,false,true,true}},
    }) {
        f:=new(Movement)
        defer free(f)
        if !movement_init(t,f,{0,0.01,0}) {return}
        defer movement_destroy(f)
        movement_box(f,{60,1,60},{0,-1,0})
        movement_tick(f,c.move,40)
        w:=movement_world(f)
        testing.expectf(t,holds(f,&w,conditions)==c.holds,"%s: %v",c.name,holds(f,&w,conditions))
        if c.name!="ahead" {continue}
        // Running ahead (-Z), with its locomotion's yaw not taken and its World_Transform turned
        // around, it faces +Z: it goes back; with neither, it faces nowhere.
        core.edit(&f.loco_states,f.e).ready=false
        around:=core.World_Transform{}
        around.rotation=linalg.quaternion_angle_axis_f32(math.PI,{0,1,0})
        testing.expect(t,!core.has(&f.worlds,f.e) && core.add(&f.worlds,f.e,around),"the runner gets a World_Transform of its own")
        test_world_settle(&f.w)
        w=movement_world(f)
        testing.expectf(t,holds(f,&w,conditions)==[4]bool{false,true,false,true},"facing its World_Transform: %v",holds(f,&w,conditions))
        w.locomotions,w.worlds=nil,nil
        testing.expectf(t,holds(f,&w,conditions)==[4]bool{false,false,false,true},"facing nowhere: %v",holds(f,&w,conditions))
    }
}

// A maintained condition measures the values of the tick it runs, with the windows of that tick: a
// window that opens at 0.5 s and takes an attribute out of the bound ends the ability on that very
// tick, and the values of that tick are then those without the ability.
@(test)
maintained_conditions_measure_the_windows_of_their_own_tick :: proc(t:^testing.T) {
    Case :: struct {name:string,condition:Ability_Condition,more:f32}
    for c in ([]Case{
        {"raised over at_most",{attribute=SPEED,at_most=1.2,maintain=true},0.4},
        {"lowered under at_least",{attribute=SPEED,at_least=0.8,maintain=true},-0.4},
    }) {
        f:=new(Movement)
        defer free(f)
        if !movement_init(t,f,{0,0.01,0}) {return}
        defer movement_destroy(f)
        movement_box(f,{60,1,60},{0,-1,0})
        sprint:=&f.sheets[SPRINT]
        sprint^={duration=100,modes=WALKING}
        sprint.conditions[0]=c.condition
        sprint.windows[0]={from=0.5,to=100,modify={attribute=SPEED,more=c.more}}
        movement_tick(f,{},30)
        ability_use(&f.ability_requests,f.e,{TABLE,core.Record_Id(SPRINT+1)})
        movement_tick(f,{},1)
        testing.expectf(t,running(f),"%s: it starts",c.name)
        movement_tick(f,{},29)
        testing.expectf(t,running(f),"%s: it runs until the window opens",c.name)
        movement_tick(f,{},1)
        testing.expectf(t,!running(f),"%s: it ends the tick the window opens",c.name)
        local,_:=core.get(&f.locals,f.e)
        testing.expectf(t,local.values[1]==1,"%s: the values of that tick are without it: %v",c.name,local.values[1])
        testing.expect_value(t,f.problems.count,0)
    }
}

// The bounds of a condition and the modes of a sheet are checked as the step measures them: a bound
// at 0 is none, so only a signed measure takes a negative at_most; pause_modes needs something to
// pause, a per_second cost or a maintained condition on movement; a mode of cancel_modes that is
// also in modes, pause_modes or end_modes would never start, pause or wait there.
@(test)
conditions_and_modes_are_checked_as_the_step_measures_them :: proc(t:^testing.T) {
    Case :: struct {name:string,condition:Ability_Condition,modes,pause,end,cancel:Ability_Modes,wanted:string}
    for c in ([]Case{
        {name="going back",condition={kind=.Forward_Speed,at_most=-1}},
        {name="between back and ahead",condition={kind=.Forward_Speed,at_least=-2,at_most=2}},
        {name="crossed bounds",condition={kind=.Forward_Speed,at_least=2,at_most=-1},wanted="no value is both"},
        {name="an attribute under 0",condition={attribute=ENERGY,at_most=-1},wanted="never below 0"},
        {name="a speed under 0",condition={kind=.Speed,at_most=-1},wanted="forward_speed is signed"},
        {name="a share past 1",condition={kind=.Move_Forward,at_least=1.5},wanted="-1 to 1"},
        {name="a share with an attribute",condition={kind=.Move_Forward,attribute=ENERGY,at_least=0.5},wanted="names an attribute"},
        {name="maintain without an attribute",condition={maintain=true},wanted="names no attribute"},
        {name="pauses a maintained move",condition={kind=.Move_Forward,at_least=0.5,maintain=true},pause=FALLING},
        {name="pauses only a maintained attribute",condition={attribute=ENERGY,at_least=1,maintain=true},pause=FALLING,wanted="has neither"},
        {name="pauses nothing",pause=FALLING,wanted="has neither"},
        {name="cancels apart from where it ends",end=FALLING,cancel=SLIDING},
        {name="cancels where it ends",end=FALLING,cancel=FALLING|SLIDING,wanted="cancel_modes shares"},
        {name="cancels where it starts",modes=SLIDING,cancel=SLIDING,wanted="cancel_modes shares"},
    }) {
        a:=Ability{duration=1,modes=c.modes,pause_modes=c.pause,end_modes=c.end,cancel_modes=c.cancel}
        a.conditions[0]=c.condition
        out:[256]u8
        text:=ability_check(&a,out[:])
        if c.wanted=="" {
            testing.expectf(t,text=="","%s: %q",c.name,text)
        } else {
            testing.expectf(t,strings.contains(text,c.wanted),"%s: %q does not say %q",c.name,text,c.wanted)
        }
    }
}
