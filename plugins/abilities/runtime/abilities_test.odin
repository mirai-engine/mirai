package abilities

import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:testing"
import "core:strings"
import "mirai:core"
import "mirai:host"
import inp "mirai:engine/input"
import audio "mirai:engine/audio"
import scene "mirai:engine/scene"
import "mirai:std/base"
import "mirai:std/serial"
import "mirai:engine/save"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

// A blade with Mirai's own numbers, in the shape of a melee weapon with techniques, branches,
// hitboxes, a charged dash, charges and durability.

@(private="file") RATE :: 60
@(private="file") PRIMARY :: inp.Action(0)
@(private="file") SECONDARY :: inp.Action(1)
@(private="file") HEALTH :: Ability_Attribute(1)
@(private="file") CHARGES :: Ability_Attribute(2)
@(private="file") DURABILITY :: Ability_Attribute(3)
@(private="file") STUNNED :: Ability_Status(1)
@(private="file") CHARGING :: Ability_Status(2)
@(private="file") OPENER :: Ability_Tag(1)
@(private="file") FOLLOW :: Ability_Tag(2)
@(private="file") DASH :: Ability_Tag(3)
@(private="file") DASH_ATTACK :: Ability_Tag(4)
@(private="file") REACTION :: Ability_Tag(5)
@(private="file") SLASH :: Ability_Cue(1)
@(private="file") STRENGTH :: Ability_Attribute(4)
@(private="file") IMMUNE :: Ability_Status(3)
@(private="file") POISON :: Ability_Tag(6)

@(private="file") SLASH_1 :: 0
@(private="file") SLASH_2 :: 1
@(private="file") CHARGE :: 2
@(private="file") DASH_STRIKE :: 3
@(private="file") REACT :: 4
@(private="file") SHEETS :: 5

@(private="file") ABILITY_TABLE :: base.Asset_Id{1,1}
@(private="file") KIT_TABLE :: base.Asset_Id{2,2}
@(private="file") HITBOX_TABLE :: base.Asset_Id{3,3}

@(private="file")
ref :: proc(i:int) -> core.Record(Ability) {return {ABILITY_TABLE,core.Record_Id(i+1)}}

@(private)
@(test_world)
Abilities_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    users:core.Table(Ability_User),
    states:core.Table(Ability_State),
    tracking:core.Table(Ability_Tracking),
    locals:core.Table(Ability_Local),
    wielded:core.Table(Ability_Wielded),
    sounds:audio.Sound_Requests,
    births:core.Births,
    seats:core.Table(inp.Seat),
    seat_state:inp.Seats,
    seat_runtime:inp.Seat_States,
    characters:core.Table(phys.Character),
    locomotions:core.Table(locomotion.Locomotion_State),
    worlds:core.Table(core.World_Transform),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    hierarchy:core.Hierarchy,
    propagation:core.Propagation,
    jumps:core.Jumps,
    places:core.Places,
    remotes:core.Table(core.Remote),
    paces:core.Table(core.Own_Pace),
    helds:core.Table(Ability_Held),
    tags:core.Table(scene.Tags),
    requests:Ability_Requests,
    events:Ability_Events,
    moves:locomotion.Locomotion_Requests,
    animations:anim.Animation_Requests,
    anim_events:anim.Animation_Events,
    time:core.Time,
}

@(private="file")
Fixture :: struct {
    using w:Abilities_World,
    problems:core.Problems,
    cache:Ability_Sheets,
    checks:Ability_Attributes,
    hitboxes:[3]Ability_Hitbox,
    hitbox_rows:[3]core.Record_Row,
    hitbox_set:core.Record_Set,
    aux_index:[3]u32,
    sheets:[SHEETS]Ability,
    sheet_rows:[SHEETS]core.Record_Row,
    sheet_index:[SHEETS]u32,
    sheet_set:core.Record_Set,
    kit:[1]Ability_Kit,
    kit_rows:[1]core.Record_Row,
    kit_index:[1]u32,
    kit_set:core.Record_Set,
    player,seat,dummy:core.Entity,
    down,was:[2]bool,
    held:[2]u32,
    log:[dynamic]Ability_Event,
}

@(private="file")
blade :: proc(f:^Fixture) {
    s:=&f.sheets
    s[SLASH_1]={input={action=PRIMARY,on=.Pressed},tags=Ability_Tags(tag_bit(OPENER)),blocked_by=status_bit(STUNNED),duration=0.7}
    base.text_set(s[SLASH_1].action[:],"slash_1")
    s[SLASH_1].costs[0]={attribute=DURABILITY,amount=2}
    s[SLASH_1].windows[0]={from=0.25,to=0.35,cue=SLASH,hitbox={HITBOX_TABLE,1}}
    f.hitboxes[0]={shape=.Box,center={0,1,-1.5},size={1,1,1},effect={attribute=HEALTH,amount=-35,knockback={0,4,-8},knockback_seconds=0.1}}
    s[SLASH_1].windows[1]={from=0.6,to=0.7,cancel_into=tag_bit(FOLLOW)|tag_bit(DASH)}
    s[SLASH_2]={input={action=PRIMARY,on=.Released},tags=tag_bit(FOLLOW),blocked_by=status_bit(STUNNED),duration=1}
    base.text_set(s[SLASH_2].action[:],"slash_2")
    s[SLASH_2].costs[0]={attribute=DURABILITY,amount=2}
    s[SLASH_2].windows[0]={from=0.1,to=0.16,hitbox={HITBOX_TABLE,2}}
    f.hitboxes[1]={shape=.Sphere,center={0,1,-1.2},size={1.5,0,0},effect={attribute=HEALTH,amount=-35,statuses=status_bit(STUNNED),seconds=1,use=ref(REACT)}}
    s[SLASH_2].windows[1]={from=0.9,to=1,cancel_into=tag_bit(OPENER)|tag_bit(DASH)}
    s[CHARGE]={input={action=SECONDARY,on=.Pressed},tags=tag_bit(DASH),blocked_by=status_bit(STUNNED),duration=1,hold=true,next=ref(DASH_STRIKE)}
    s[CHARGE].conditions[0]={attribute=CHARGES,at_least=1}
    s[CHARGE].windows[0]={from=0,to=1,statuses=status_bit(CHARGING),cancel_into=tag_bit(DASH_ATTACK)}
    s[DASH_STRIKE]={input={action=SECONDARY,on=.Released},tags=tag_bit(DASH_ATTACK),duration=0.4,cooldown=0.1}
    base.text_set(s[DASH_STRIKE].action[:],"dash")
    s[DASH_STRIKE].costs[0]={attribute=CHARGES,amount=1}
    s[DASH_STRIKE].costs[1]={attribute=DURABILITY,amount=10}
    s[DASH_STRIKE].windows[0]={from=0,to=0.24,move={velocity={0,0,-40},mix=.Override},hitbox={HITBOX_TABLE,3}}
    f.hitboxes[2]={shape=.Box,center={0,1,-1},size={0.5,1,1},effect={attribute=HEALTH,amount=-60}}
    s[DASH_STRIKE].windows[1]={from=0.24,to=0.4,cancel_into=tag_bit(OPENER)|tag_bit(DASH)}
    s[REACT]={tags=tag_bit(REACTION),priority=10,duration=0.5}
    f.kit[0]={buffer=0.2,interrupts=tag_bit(REACTION)}
    for i in 0..<4 {f.kit[0].abilities[i]=ref(i)}
}

@(private="file")
@(deferred_out=fixture_destroy)
fixture_make :: proc(t:^testing.T) -> ^Fixture {
    f:=new(Fixture)
    if !test_world_init(t,&f.w) {free(f);return nil}
    blade(f)
    for i in 0..<SHEETS {
        f.sheet_rows[i]={table=ABILITY_TABLE,row=core.Record_Id(i+1)}
        f.sheet_index[i]=u32(i)
    }
    f.sheet_set={size=size_of(Ability),rows=f.sheet_rows[:],index=f.sheet_index[:],values=mem.slice_to_bytes(f.sheets[:])}
    f.kit_rows[0]={table=KIT_TABLE,row=1}
    f.kit_set={size=size_of(Ability_Kit),rows=f.kit_rows[:],index=f.kit_index[:],values=mem.slice_to_bytes(f.kit[:])}
    for i in 0..<3 {
        f.aux_index[i]=u32(i)
        f.hitbox_rows[i]={table=HITBOX_TABLE,row=core.Record_Id(i+1)}
    }
    f.hitbox_set={size=size_of(Ability_Hitbox),rows=f.hitbox_rows[:],index=f.aux_index[:],values=mem.slice_to_bytes(f.hitboxes[:])}
    f.player,f.seat,f.dummy=core.create(&f.entities),core.create(&f.entities),core.create(&f.entities)
    player:=Ability_User{kit={KIT_TABLE,1}}
    player.attributes[0]={attribute=HEALTH,base=100,max=100}
    player.attributes[1]={attribute=CHARGES,base=3,max=3,regen=0.1}
    player.attributes[2]={attribute=DURABILITY,base=200,max=200}
    player.attributes[3]={attribute=STRENGTH,base=2}
    dummy:=Ability_User{}
    dummy.attributes[0]={attribute=HEALTH,base=100,max=100}
    core.add(&f.users,f.player,player)
    core.add(&f.users,f.dummy,dummy)
    core.add(&f.seats,f.seat,inp.Seat{body=f.player})
    core.add(&f.characters,f.player,phys.character_default())
    core.add(&f.characters,f.dummy,phys.character_default())
    // The player faces +X: its -Z is the world +X.
    turn:=mm.Quat(linalg.quaternion_angle_axis_f32(-math.PI/2,{0,1,0}))
    core.add(&f.worlds,f.player,core.World_Transform{transform={rotation=turn,scale=1}})
    core.add(&f.worlds,f.dummy,core.World_Transform{transform={position={1.5,0,0},rotation=1,scale=1}})
    test_world_settle(&f.w)
    inp.input_seat_index(core.ref(&f.entities),core.read(&f.seats),&f.seat_state,&f.problems)
    inp.seat_runtime_edit(&f.seat_runtime,f.seat)
    f.time={tick=1,dt=1.0/RATE,playing=true}
    ability_rows(tables_of(f),&f.checks,&f.problems,f.time)
    test_world_settle(&f.w)
    ability_room(&f.events,16*EVENT_CAPACITY,&f.problems)
    _=reserve(&f.sounds.items,audio.SOUND_REQUESTS)
    return f
}

@(private="file")
fixture_destroy :: proc(f:^Fixture) {
    if f==nil {return}
    defer free(f)
    test_world_destroy(&f.w)
    core.value_free(&f.cache,type_info_of(Ability_Sheets))
    core.entity_map_destroy(&f.checks.entries)
    delete(f.log)
}

// Touches what has a World_Transform inside the hitbox: a box in the axes of the user, or a
// sphere or capsule by its radius.
@(private="file")
test_overlap :: proc(w:^Ability_World,hitbox:^Ability_Hitbox,pose:mm.Transform,_:^core.Table(Ability_User),results:[]core.Entity) -> int {
    center,_:=hitbox_world(hitbox,pose)
    count:=0
    for row in 0..<core.count(w.worlds) {
        p:=core.at(w.worlds,row).position+{0,1,0}
        local:=mm.quat_rotate(conj(pose.rotation),p-center)
        inside:=false
        switch hitbox.shape {
        case .None,.Ray,.Self:
        case .Box: inside=abs(local.x)<=hitbox.size.x && abs(local.y)<=hitbox.size.y && abs(local.z)<=hitbox.size.z
        case .Sphere, .Capsule: inside=local.x*local.x+local.y*local.y+local.z*local.z<=hitbox.size.x*hitbox.size.x
        }
        if inside && count<len(results) {results[count]=core.entity_at(w.worlds,row);count+=1}
    }
    return count
}

@(private="file")
world_of :: proc(f:^Fixture) -> Ability_World {
    return {time=f.time,seats=core.ref(&f.seat_state),seat_states=core.ref(&f.seat_runtime),characters=core.read(&f.characters),locomotions=core.read(&f.locomotions),worlds=core.read(&f.worlds),remotes=core.read(&f.remotes),paces=core.read(&f.paces),helds=core.read(&f.helds),tags=core.read(&f.tags),clock=core.CLOCK_DEFAULT,moves=&f.moves,animations=&f.animations,anim_events=core.ref(&f.anim_events),problems=&f.problems,sounds=&f.sounds,births=&f.births}
}

@(private="file")
tables_of :: proc(f:^Fixture) -> Ability_Tables {return {&f.users,&f.states,&f.tracking,&f.locals,&f.wielded}}

@(private="file")
data_of :: proc(f:^Fixture) -> Ability_Data {
    return {{&f.sheet_set},{&f.kit_set},{&f.hitbox_set}}
}

@(private="file")
step :: proc(f:^Fixture,ticks:=1) {
    for _ in 0..<ticks {
        seat:=inp.seat_runtime_edit(&f.seat_runtime,f.seat)
        seat.actions.count=2
        for a in 0..<2 {
            st:=&seat.actions.states[a]
            st^={down=f.down[a],pressed=f.down[a] && !f.was[a],released=!f.down[a] && f.was[a]}
            if f.down[a] {f.held[a]+=1;st.held=f32(f.held[a])*f.time.dt} else {if f.was[a] {st.released_held=f32(f.held[a])*f.time.dt};f.held[a]=0}
            f.was[a]=f.down[a]
        }
        w:=world_of(f)
        from:=len(f.events.items)
        abilities_tick(tables_of(f),data_of(f),&f.cache,&f.checks,&f.requests,&f.events,&w,test_overlap)
        for e in f.events.items[from:] {append(&f.log,e)}
        core.events_age(&f.events.queue)
        clear(&f.anim_events.items)
        test_world_settle(&f.w)
        core.time_advance(&f.time)
    }
}

@(private="file")
Test_User :: struct {using setup:Ability_User,using state:Ability_State,using track:Ability_Tracking,using local:Ability_Local,now:[ATTRIBUTE_ENTRIES]f32}

// The rows of a user after the last step, with the bases its line gives on that tick (now).
@(private="file")
user :: proc(f:^Fixture,e:core.Entity) -> (u:Test_User) {
    u.setup,_=core.get(&f.users,e)
    u.state,_=core.get(&f.states,e)
    u.track,_=core.get(&f.tracking,e)
    u.local,_=core.get(&f.locals,e)
    for _,i in u.now {u.now[i]=ability_base(&u.setup,&u.state,i,f.time.tick-1,f.time.dt)}
    return
}

@(private="file")
logged :: proc(f:^Fixture,kind:Ability_Event_Kind,e:core.Entity,ability:int) -> int {
    n:=0
    for ev in f.log {if ev.kind==kind && ev.entity==e && (ability<0 || ev.ability==ref(ability)) {n+=1}}
    return n
}

@(private="file")
seconds :: proc(s:f32) -> int {return int(math.round(s*RATE))}

@(test)
attributes_are_readable_after_preparation_on_spawn_and_restore :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    f.time.tick=100
    cases:=[?]struct{saved:bool,base,rate,want:f32}{{false,0,0,90},{true,45,0,45},{true,45,6,51},{true,148,6,150},{true,0,0,0}}
    entities:[len(cases)]core.Entity
    for c,i in cases {
        e:=core.create(&f.entities)
        entities[i]=e
        user:Ability_User
        user.attributes[0]={attribute=HEALTH,base=90,max=150}
        core.add(&f.users,e,user)
        if c.saved {
            state:=Ability_State{since=f.time.tick-RATE}
            state.bases[0],state.rates[0]=c.base,c.rate
            core.add(&f.states,e,state)
        }
    }
    test_world_settle(&f.w)
    ability_rows(tables_of(f),&f.checks,&f.problems,f.time)
    test_world_settle(&f.w)
    for c,i in cases {
        user,_:=core.view(&f.users,entities[i])
        local,_:=core.view(&f.locals,entities[i])
        value,ok:=ability_value(user.ptr,local.ptr,HEALTH)
        testing.expectf(t,ok && value==c.want,"case %v: health %v, want %v",i,value,c.want)
    }
}

// A correction of the network goes back over the tick that gave a user its rows, with the table of
// the users as it was: the tick run again gives them back, and applies the wield it took.
@(test)
a_tick_run_again_gives_a_new_user_its_rows_and_its_wielder :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    stage:=new(Abilities_World)
    defer free(stage)
    if !test_world_init(t,stage) {return}
    defer test_world_destroy(stage)
    info:=test_world_info(&f.w)
    history:core.Prediction_History
    if !testing.expect(t,core.prediction_init(&history,info,1)) {return}
    defer core.prediction_destroy(&history)
    trace:=make([]u64,1+core.copy_marks_count(info),context.temp_allocator)
    run :: proc(f:^Fixture) {
        ability_rows(tables_of(f),&f.checks,&f.problems,f.time)
        test_world_settle(&f.w)
        step(f)
        // The hand-stepped fixture writes its storages without generated call wrappers.
        for &revision in f.storage_revisions {revision+=1}
    }
    run(f)
    weapon:=core.create(&f.entities)
    core.add(&f.users,weapon,Ability_User{})
    test_world_settle(&f.w)
    ability_wield(&f.requests,weapon,f.player)
    if !testing.expect(t,core.prediction_save(&history,0,test_world_ref(&f.w))) {return}
    run(f)
    held,_:=core.get(&f.wielded,weapon)
    testing.expect_value(t,held.wielder,f.player)
    straight,_:=core.world_state_hash_trace(&f.w,info,trace)
    if !testing.expect(t,core.prediction_restore(&history,0,test_world_ref(&f.w),stage)) {return}
    f.time.resimulating=true
    run(f)
    f.time.resimulating=false
    replay,first:=core.world_state_hash_trace(&f.w,info,trace)
    testing.expectf(t,straight==replay,"the tick run again differs in %s",first)
    testing.expect(t,core.has(&f.locals,weapon) && core.has(&f.wielded,weapon))
}

// Pressing starts the opener, whose hitbox hits the dummy once with damage and knockback; letting
// go inside its cancel window starts the follow-up, which interrupts it and stuns the dummy, whose
// kit-less hit reaction starts from the effect. Durability pays for each technique.
@(test)
a_blade_combo_hits_once_per_window_and_branches_only_inside_cancel_windows :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    f.down[0]=true
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
    testing.expect_value(t,logged(f,.Started,f.player,SLASH_1),1)
    testing.expect(t,len(f.animations.plays.items)==1 && base.text_get(f.animations.plays.items[0].action[:])=="slash_1")
    // Letting go too early leaves nothing: the buffer is shorter than the wait to the window.
    step(f,seconds(0.2))
    f.down[0]=false
    step(f,seconds(0.25))
    testing.expect_value(t,user(f,f.dummy).now[0],65)
    testing.expect_value(t,logged(f,.Hit,f.player,SLASH_1),1)
    knockback:=false
    for m in f.moves.queue.items {if m.entity==f.dummy && m.move.id==KNOCKBACK_ID && m.move.mix==.Override && m.move.velocity.x>7 {knockback=true}}
    testing.expect(t,knockback)
    testing.expect_value(t,logged(f,.Started,f.player,SLASH_2),0)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
    // Pressed again at 28 ticks, let go at 37, inside the window [36, 42): the release branches.
    f.down[0]=true
    step(f,9)
    f.down[0]=false
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_2))
    testing.expect_value(t,logged(f,.Interrupted,f.player,SLASH_1),1)
    // The opener's action is stopped before the follow-up plays its own: in another layer it would
    // otherwise play on.
    asked:=f.animations.plays.items[:]
    testing.expectf(t,len(asked)==3 && asked[1].stop && base.text_get(asked[1].action[:])=="slash_1" && !asked[2].stop && base.text_get(asked[2].action[:])=="slash_2","%v",asked)
    step(f,seconds(0.2))
    testing.expect_value(t,user(f,f.dummy).now[0],30)
    testing.expect(t,ability_has(user(f,f.dummy),STUNNED))
    testing.expect_value(t,user(f,f.dummy).ability,ref(REACT))
    testing.expect_value(t,user(f,f.player).now[2],196)
    // The windows of the interrupted opener closed: every begin has its end.
    testing.expect_value(t,logged(f,.Window_Begin,f.player,SLASH_1),logged(f,.Window_End,f.player,SLASH_1))
    // The follow-up runs out: completed, idle, no status of its own left.
    step(f,seconds(1))
    testing.expect_value(t,logged(f,.Completed,f.player,SLASH_2),1)
    testing.expect_value(t,user(f,f.player).ability,core.Record(Ability){})
    testing.expect_value(t,user(f,f.player).statuses,0)
    testing.expect_value(t,f.problems.count,0)
}

@(test)
cancel_stops_only_the_play_queued_by_this_ability :: proc(t:^testing.T) {
    for c in ([]struct {replace,refuse:bool}{{false,false},{true,false},{true,true}}) {
        f:=fixture_make(t)
        if f==nil {return}
        if c.refuse {f.animations.play_serial=max(u64)}
        ability_use(&f.requests,f.player,ref(SLASH_1))
        step(f)
        first:=user(f,f.player).action_serial
        testing.expect_value(t,first==0,c.refuse)
        if c.refuse {f.animations.play_serial=10}
        replacement:u64
        if c.replace {replacement=anim.play(&f.animations,f.player,"slash_1")}
        ability_cancel(&f.requests,f.player)
        step(f)
        testing.expect_value(t,user(f,f.player).action_serial,u64(0))
        // A timeline resumes the most recent play still live after the queued stop.
        resumed:=anim.play_at(&f.animations,f.player,"slash_1",0)
        testing.expect(t,resumed>first && (!c.replace || resumed==replacement))
    }
}

@(test)
cancel_stops_the_action_of_an_adopted_run_by_name :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    state:=core.edit(&f.states,f.player)
    state.ability,state.start=ref(SLASH_1),f.time.tick
    playing:=anim.play(&f.animations,f.player,"slash_1")
    step(f)
    adopted:=user(f,f.player)
    testing.expect(t,playing!=0 && adopted.run==adopted.start+1 && adopted.action_serial==0)
    ability_cancel(&f.requests,f.player)
    step(f)
    testing.expect_value(t,logged(f,.Canceled,f.player,SLASH_1),1)
    testing.expect(t,anim.play_at(&f.animations,f.player,"slash_1",0)>playing)
}

// Holding charges; letting go dashes with a layered move along where the user faces and costs a
// charge; holding the whole charge dashes by itself (next). Without charges the charge does not
// start, and the charges come back over time.
@(test)
a_charged_dash_spends_charges_and_is_blocked_without_them :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    f.down[1]=true
    step(f,seconds(0.3))
    testing.expect_value(t,user(f,f.player).ability,ref(CHARGE))
    testing.expect(t,ability_has(user(f,f.player),CHARGING))
    f.down[1]=false
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(DASH_STRIKE))
    testing.expect_value(t,logged(f,.Completed,f.player,CHARGE),1)
    testing.expect(t,!ability_has(user(f,f.player),CHARGING))
    dash:=false
    for m in f.moves.queue.items {if m.entity==f.player && m.kind==.Add_Move && m.move.id==MOVE_ID && m.move.velocity.x>39 && m.move.ticks==u32(seconds(0.24)) {dash=true}}
    testing.expect(t,dash)
    testing.expect(t,len(f.animations.plays.items)==1 && base.text_get(f.animations.plays.items[0].action[:])=="dash")
    charge_user:=user(f,f.player)
    charges,_:=ability_value(&charge_user.setup,&charge_user.local,CHARGES)
    testing.expect(t,charges>1.9 && charges<2.1)
    // Holding through the whole charge dashes when it ends.
    step(f,seconds(0.5))
    f.down[1]=true
    step(f,seconds(1)+1)
    testing.expect_value(t,logged(f,.Started,f.player,DASH_STRIKE),2)
    f.down[1]=false
    step(f,seconds(0.5))
    f.down[1]=true
    step(f,2)
    f.down[1]=false
    step(f,seconds(0.5))
    testing.expect_value(t,logged(f,.Started,f.player,DASH_STRIKE),3)
    // No charge left: the charge is blocked by its condition.
    f.down[1]=true
    step(f,2)
    testing.expect_value(t,user(f,f.player).ability,core.Record(Ability){})
    u:=user(f,f.player)
    kit:=record_sheet(data_of(f).kits,u.kit)
    w:=world_of(f)
    // What blocks it names exactly what fails: the status, the condition or the cost by its index.
    Block_Case :: struct {name:string,statuses:Ability_Statuses,edit:proc(a:^Ability),block:Ability_Block,index:int}
    cases:=[]Block_Case{
        {"no charge left",0,nil,.Condition,0},
        {"stunned",status_bit(STUNNED),nil,.Status_Blocked,int(STUNNED)},
        {"not charging",0,proc(a:^Ability) {a.requires=status_bit(CHARGING)},.Status_Missing,int(CHARGING)},
        {"the second condition",0,proc(a:^Ability) {a.conditions[1]=a.conditions[0];a.conditions[0]={attribute=DURABILITY,at_least=0}},.Condition,1},
        {"the second cost",0,proc(a:^Ability) {a.conditions={};a.costs[0]={attribute=DURABILITY,amount=0.5};a.costs[1]={attribute=CHARGES,amount=1}},.Cost,1},
        {"nothing",0,proc(a:^Ability) {a.conditions={}},.None,-1},
    }
    for c in cases {
        sheet:=f.sheets[CHARGE]
        if c.edit!=nil {c.edit(&sheet)}
        block,index:=start_block(&w,f.time.tick,f.time.dt,f.player,&u.setup,&u.local,&u.track,u.statuses|c.statuses,kit,nil,{},&sheet,ref(CHARGE))
        testing.expectf(t,block==c.block && index==c.index,"%s: %v at %d, not %v at %d",c.name,block,index,c.block,c.index)
    }
    f.down[1]=false
    step(f,seconds(10))
    f.down[1]=true
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(CHARGE))
    testing.expect_value(t,f.problems.count,0)
}

// Copying the state halfway and running both copies with the same input gives the same states
// and events: the sheet is outside the world and the rest is plain rows. Cancelling midway
// leaves no status, window or move behind.
@(test)
a_copy_of_the_state_halfway_runs_the_same_future_and_a_cancel_leaves_nothing :: proc(t:^testing.T) {
    a,b:=fixture_make(t),fixture_make(t)
    if a==nil || b==nil {return}
    a.down[1]=true
    step(a,10)
    // b takes a's world as a rollback would: tables, queues, clock and input edges.
    testing.expect(t,test_world_copy(&b.w,&a.w))
    b.down,b.was,b.held=a.down,a.was,a.held
    clear(&a.log);clear(&b.log)
    for f in ([]^Fixture{a,b}) {
        f.down[1]=false
        step(f,3)
        f.down[0]=true
        step(f,seconds(0.4))
    }
    testing.expect_value(t,len(a.log),len(b.log))
    for e,i in a.log {if i<len(b.log) {testing.expect_value(t,b.log[i],e)}}
    ua,ub:=user(a,a.player),user(b,b.player)
    testing.expect_value(t,ua,ub)
    wa,wb:=test_world_ref(&a.w),test_world_ref(&b.w)
    testing.expect_value(t,core.world_state_hash(wa.data,wa.info),core.world_state_hash(wb.data,wb.info))
    // A cancel inside the dash's move window closes it and removes its move.
    a.down={false,false}
    step(a,seconds(1))
    clear(&a.moves.queue.items)
    a.down[1]=true
    step(a,seconds(1)+3)
    testing.expect_value(t,user(a,a.player).ability,ref(DASH_STRIKE))
    ability_cancel(&a.requests,a.player)
    step(a)
    u:=user(a,a.player)
    testing.expect(t,u.ability=={} && u.statuses==0 && u.hit_count==0)
    removed:=false
    for m in a.moves.queue.items {if m.kind==.Remove_Moves && m.move.id==MOVE_ID {removed=true}}
    testing.expect(t,removed)
    testing.expect_value(t,logged(a,.Window_Begin,a.player,DASH_STRIKE),logged(a,.Window_End,a.player,DASH_STRIKE))
    // A replica derives its statuses but neither starts nor hits.
    core.add(&a.remotes,a.dummy,core.Remote{});test_world_settle(&a.w)
    ability_use(&a.requests,a.dummy,ref(REACT))
    step(a,2)
    testing.expect_value(t,user(a,a.dummy).ability,core.Record(Ability){})
}

// Sheets, kits, attributes and requests that are not valid are problems that say what to fix,
// and nothing starts from them; nothing crashes.
@(test)
invalid_sheets_and_requests_are_problems_and_never_run :: proc(t:^testing.T) {
    nan:=math.nan_f32()
    out:[512]u8
    Case :: struct {edit:proc(f:^Fixture,nan:f32),wanted:string}
    cases:=[]Case{
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].duration=nan},"duration"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].duration=0},"duration"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].input.hold=-1},"input.hold"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].input.on=Ability_Trigger(200)},"input.on"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[0].to=f.sheets[SLASH_1].duration+1},"after the duration"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[0].from=f.sheets[SLASH_1].windows[0].to},"below to"},
        {proc(f:^Fixture,nan:f32) {f.hitboxes[0].size.y=nan},"size[1]"},
        {proc(f:^Fixture,nan:f32) {f.hitboxes[0].shape=Hitbox_Shape(9)},"shape must be"},
        {proc(f:^Fixture,nan:f32) {f.hitboxes[0].effect.knockback.x=nan},"knockback"},
        {proc(f:^Fixture,nan:f32) {f.hitboxes[0].effect.knockback_seconds=0},"knockback for 0 seconds"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[1].modify={attribute=HEALTH,more=-2}},"more"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[1].move.finish_velocity=locomotion.Finish_Velocity(255)},"finish_velocity"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[1].move.finish_speed=nan},"finish_speed"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[1].move.velocity.z=nan},"move.velocity"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[5].cue=SLASH},"to is 0"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].costs[1]={attribute=ATTRIBUTE_NONE,amount=4}},"costs[1]"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].conditions[0]={attribute=HEALTH,at_least=10,at_most=5}},"conditions[0]"},
        {proc(f:^Fixture,nan:f32) {f.hitboxes[0].effect.period=nan},"period"},
        {proc(f:^Fixture,nan:f32) {f.hitboxes[0].effect.max_stacks=3},"stacks but has no tags"},
        {proc(f:^Fixture,nan:f32) {f.hitboxes[0].effect.cue=SLASH},"lasts 0 seconds"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].input.after=-0.1},"input.after"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].input.wait=Ability_Wait(7)},"input.wait"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[1].clock=Ability_Clock(5)},"clock"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[0].phase=1},"phase"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[0]={phase=nan}},"phase"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[0]={phase=-1}},"phase"},
        {proc(f:^Fixture,nan:f32) {f.sheets[SLASH_1].windows[0]={phase=1,span={0=65}}},"phase"},
    }
    for c in cases {
        f:=fixture_make(t)
        if f==nil {return}
        c.edit(f,nan)
        testing.expect(t,sheets_refresh(&f.cache,data_of(f)))
        text:=base.text_get(f.cache.abilities[SLASH_1][:])
        testing.expectf(t,text!="" && strings.contains(text,c.wanted),"%q does not say %q",text,c.wanted)
        // The check with no game running says the same of the same row.
        found:=make([dynamic]host.Record_Problem,context.temp_allocator)
        testing.expect(t,ability_data_check(data_of(f),&found))
        said:=false
        for &problem in found {said||=problem.table==ABILITY_TABLE && problem.row==f.sheet_rows[SLASH_1].name && base.text_get(problem.text[:])==text}
        testing.expectf(t,said,"%q is not among the %d of the check",text,len(found))
        f.down[0]=true
        step(f,2)
        testing.expect_value(t,user(f,f.player).ability,core.Record(Ability){})
        testing.expect(t,core.problem_find(&f.problems,f.player,"abilities.invalid")!=nil)
    }
    // A sheet no input fires is checked too, though it never runs by input.
    {
        quiet:=Ability{duration=1,input={on=.None,wait=.Running}}
        text:=ability_check(&quiet,out[:])
        testing.expectf(t,strings.contains(text,"no input fires"),"%q",text)
    }
    f:=fixture_make(t)
    if f==nil {return}
    // A kit row that is missing, a buffer that is not a number, attributes that are not numbers.
    f.kit[0].buffer=nan
    step(f)
    testing.expect(t,core.problem_find(&f.problems,f.player,"abilities.kit")!=nil)
    f.kit[0].buffer=0.2
    f.kit_set.generation+=1
    p:=core.edit(&f.users,f.player)
    p.kit={KIT_TABLE,99}
    step(f)
    testing.expect(t,core.problem_find(&f.problems,f.player,"records.missing")!=nil)
    p=core.edit(&f.users,f.player)
    p.attributes[1].regen=math.inf_f32(1)
    step(f)
    testing.expect(t,core.problem_find(&f.problems,f.player,"abilities.attributes")!=nil)
    // Requests that name nothing, stale entities, rows of no table and a full queue.
    core.later(&f.requests.queue,f.time,5,Ability_Request{kind=.Use,entity=f.dummy,ability=ref(REACT)})
    ability_use(&f.requests,core.NONE,ref(SLASH_1))
    ability_use(&f.requests,f.dummy,{})
    testing.expect_value(t,f.requests.queue.refused,2)
    ability_use(&f.requests,f.seat,ref(SLASH_1))
    ability_use(&f.requests,f.dummy,{ABILITY_TABLE,77})
    ability_effect(&f.requests,f.dummy,{attribute=HEALTH,amount=nan})
    ability_effect(&f.requests,core.Entity(0xdead_0000_0042),{attribute=HEALTH,amount=-1})
    step(f,2)
    testing.expect(t,core.problem_find(&f.problems,f.dummy,"abilities.effect")!=nil)
    testing.expect(t,core.problem_find(&f.problems,f.dummy,"records.missing")!=nil)
    testing.expect_value(t,user(f,f.dummy).now[0],100)
    testing.expect_value(t,f.requests.queue.refused,3)
    testing.expect_value(t,len(f.requests.queue.waiting),0)
    for _ in 0..=cap(f.requests.queue.items) {ability_cancel(&f.requests,f.dummy)}
    testing.expect_value(t,f.requests.queue.dropped,1)
    ability_requests_serve(&f.requests,core.read(&f.users),{},&f.problems)
    testing.expect_value(t,f.requests.queue.dropped,0)
    testing.expect(t,core.problem_find(&f.problems,core.NONE,"abilities.requests")!=nil)
    step(f)
    // A clock that does not run, or runs by no number, does nothing.
    f.time.dt=nan
    step(f)
    f.time.dt=0
    step(f)
}

// The room of the requests grows with the users, in steps none of whose ticks allocate, over what a
// game asks for on its own; a setting that names a number is that number.
@(test)
the_room_of_the_requests_follows_the_users :: proc(t:^testing.T) {
    cases:=[?]struct {asked:u32,users,room:int}{{0,0,1024},{0,38,1024},{0,39,2048},{0,89,2048},{0,1000,32768},{64,1000,64},{5000,0,5000}}
    for c in cases {testing.expectf(t,requests_room({requests=c.asked},c.users)==c.room,"%d users, asked %d: %d, not %d",c.users,c.asked,requests_room({requests=c.asked},c.users),c.room)}
    // All of them in one tick: each hits all it can, and asks all it can.
    for users in ([?]int{1,64,1000}) {testing.expect(t,requests_room({},users)>=SHOTS+users*(USER_HITS+REQUESTS_USER))}
    w:Abilities_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    requests:Ability_Requests
    defer core.value_free(&requests,type_info_of(Ability_Requests))
    problems:core.Problems
    for _ in 0..<60 {core.add(&w.users,core.create(&w.entities),Ability_User{})}
    test_world_settle(&w)
    ability_requests_serve(&requests,core.read(&w.users),{},&problems)
    testing.expect(t,cap(requests.queue.items)>=2048 && problems.count==0)
}

// After the first ticks reserve the queues, a tick of a running combo allocates nothing.
@(test)
a_stable_tick_allocates_nothing :: proc(t:^testing.T) {
    tracker:mem.Tracking_Allocator
    mem.tracking_allocator_init(&tracker,context.allocator)
    defer mem.tracking_allocator_destroy(&tracker)
    context.allocator=mem.tracking_allocator(&tracker)
    f:=fixture_make(t)
    if f==nil {return}
    reserve(&f.log,4096)
    reserve(&f.moves.queue.items,64)
    reserve(&f.animations.plays.items,64)
    reserve(&f.requests.queue.items,requests_room({},core.count(&f.users)))
    f.down[0]=true
    step(f,2)
    resize(&f.events.items,8*EVENT_CAPACITY)
    f.events.kept=len(f.events.items)
    before:=tracker.total_allocation_count
    f.down[0]=false
    step(f,seconds(0.3))
    testing.expect_value(t,tracker.total_allocation_count,before)
    testing.expect_value(t,logged(f,.Hit,f.player,SLASH_1),1)
}

// Has u an entry of the ability i in its buffer?
@(private="file")
buffered :: proc(u:Test_User,i:int) -> bool {
    for b in u.buffer {if b.ability==ref(i) {return true}}
    return false
}

// Mantis-style input rules as data. The follow-up's release counts only from after seconds into
// the opener, so the release of the opener's own press does not fire it; a release past that
// waits for the opener's cancel window however far it is (wait running), while the kit's buffer
// alone would have let it go; and a waiting input leaves with the run it waited for.
@(test)
an_input_counts_from_its_delay_and_waits_for_the_branch_of_the_running_ability :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    f.sheets[SLASH_2].input.after=0.3
    f.sheets[SLASH_2].input.wait=.Running
    started:=f.time.tick
    f.down[0]=true
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
    // Let go at 0.1 s: before after, so not even buffered.
    step(f,seconds(0.1)-1)
    f.down[0]=false
    step(f)
    testing.expect(t,!buffered(user(f,f.player),SLASH_2))
    // Pressed again and let go at 0.32 s: buffered, and kept past the kit's 0.2 s.
    step(f,seconds(0.3)-seconds(0.1)-1)
    f.down[0]=true
    step(f,seconds(0.02))
    f.down[0]=false
    step(f)
    testing.expect(t,buffered(user(f,f.player),SLASH_2))
    step(f,seconds(0.25))
    testing.expect(t,buffered(user(f,f.player),SLASH_2))
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
    // It starts on the first tick of the opener's cancel window [0.6, 0.7).
    for user(f,f.player).ability==ref(SLASH_1) && f.time.tick<started+u64(seconds(1)) {step(f)}
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_2))
    testing.expect_value(t,user(f,f.player).start,started+u64(seconds(0.6)))
    testing.expect_value(t,logged(f,.Interrupted,f.player,SLASH_1),1)
    // Again, but the opener is cancelled before its window: the waiting release leaves with it.
    step(f,seconds(1.5))
    f.down[0]=true
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
    step(f,seconds(0.32))
    f.down[0]=false
    step(f)
    testing.expect(t,buffered(user(f,f.player),SLASH_2))
    step(f,seconds(0.25))
    ability_cancel(&f.requests,f.player)
    step(f)
    testing.expect(t,!buffered(user(f,f.player),SLASH_2))
    step(f,seconds(0.5))
    testing.expect_value(t,logged(f,.Started,f.player,SLASH_2),1)
    testing.expect_value(t,f.problems.count,0)
}

// A window on the Own clock counts the user's own time (core.Own_Pace), as the clip it follows
// plays: at half pace the charge's branch at 0.5 s opens after 1 s of the world, while its
// duration keeps the world's clock. The dash let go early waits for that branch.
@(test)
a_window_on_the_own_clock_follows_the_pace_of_the_user :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    c:=&f.sheets[CHARGE]
    c.hold,c.duration=false,2
    c.windows[0]={from=0,to=2,statuses=status_bit(CHARGING)}
    c.windows[1]={from=0.5,to=10,clock=.Own,cancel_into=tag_bit(DASH_ATTACK),cue=SLASH}
    d:=&f.sheets[DASH_STRIKE]
    d.requires=status_bit(CHARGING)
    d.input.wait=.Running
    core.add(&f.paces,f.player,core.Own_Pace{rate=0.5});test_world_settle(&f.w)
    started:=f.time.tick
    f.down[1]=true
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(CHARGE))
    step(f,seconds(0.1))
    f.down[1]=false
    step(f)
    testing.expect(t,buffered(user(f,f.player),DASH_STRIKE))
    // At 0.6 s of the world the charge has lived 0.3 s of its own: no branch yet.
    step(f,seconds(0.6)-seconds(0.1)-2)
    u:=user(f,f.player)
    testing.expect_value(t,u.ability,ref(CHARGE))
    testing.expect(t,abs(u.own-0.5*f32(f.time.tick-1-u.start))<1e-3)
    // The branch opens at 0.5 s of its own: 60 ticks of the world at half pace.
    for user(f,f.player).ability==ref(CHARGE) && f.time.tick<started+u64(seconds(3)) {step(f)}
    testing.expect_value(t,user(f,f.player).ability,ref(DASH_STRIKE))
    testing.expect_value(t,user(f,f.player).start,started+u64(seconds(1)))
    begins:=0
    for e in f.log {if e.kind==.Window_Begin && e.ability==ref(CHARGE) && e.window==1 {begins+=1}}
    testing.expect_value(t,begins,1)
    // Its windows closed with it, the open one on its own clock too.
    testing.expect_value(t,logged(f,.Window_Begin,f.player,CHARGE),logged(f,.Window_End,f.player,CHARGE))
    // Pressed and let go while stunned (the charge cannot start): the dash requires the charge's
    // status, so nothing starts.
    step(f,seconds(1))
    ability_effect(&f.requests,f.player,{statuses=status_bit(STUNNED),seconds=0.5})
    step(f)
    f.down[1]=true
    step(f,2)
    f.down[1]=false
    step(f,seconds(0.2))
    testing.expect_value(t,user(f,f.player).ability,core.Record(Ability){})
    testing.expect_value(t,logged(f,.Started,f.player,DASH_STRIKE),1)
    step(f,seconds(0.5))
    // Held through the whole charge: its next dashes at its end, in the charging status the
    // charge had on its last tick.
    started=f.time.tick
    f.down[1]=true
    step(f)
    for user(f,f.player).ability==ref(CHARGE) && f.time.tick<started+u64(seconds(3)) {step(f)}
    testing.expect_value(t,user(f,f.player).ability,ref(DASH_STRIKE))
    testing.expect_value(t,user(f,f.player).start,started+u64(seconds(2)))
    f.down[1]=false
    step(f,seconds(1))
    // A request waits as its input would (wait running): asked for early, it starts at the branch.
    // Secondary stays held, so only the request asks for the dash.
    started=f.time.tick
    f.down[1]=true
    step(f,seconds(0.1))
    ability_use(&f.requests,f.player,ref(DASH_STRIKE))
    for user(f,f.player).ability==ref(CHARGE) && f.time.tick<started+u64(seconds(3)) {step(f)}
    testing.expect_value(t,user(f,f.player).ability,ref(DASH_STRIKE))
    testing.expect_value(t,user(f,f.player).start,started+u64(seconds(1)))
    testing.expect_value(t,f.problems.count,0)
}

// A lasting effect takes its amount every period and counts once per stack while applied again
// with the same tags; a cleanse by tag ends it, a target in a status that blocks an effect takes
// nothing from it, and an amount scaled by an attribute of the source takes its value.
@(test)
lasting_effects_stack_by_tags_end_by_cleanse_and_skip_blocked_targets :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    health :: proc(f:^Fixture) -> f32 {return user(f,f.dummy).now[0]}
    poison:=Ability_Effect{attribute=HEALTH,amount=-1,period=0.5,seconds=2,tags=tag_bit(POISON),max_stacks=3,cue=SLASH}
    ability_effect(&f.requests,f.dummy,poison,f.player)
    step(f)
    testing.expect_value(t,logged(f,.Effect_Begin,f.dummy,-1),1)
    step(f,29)
    testing.expect_value(t,health(f),100)
    step(f)
    testing.expect_value(t,health(f),99)
    ability_effect(&f.requests,f.dummy,poison,f.player)
    step(f,30)
    testing.expect_value(t,health(f),97)
    testing.expect_value(t,logged(f,.Effect_Begin,f.dummy,-1),1)
    ability_effect(&f.requests,f.dummy,{remove=tag_bit(POISON)})
    step(f,61)
    testing.expect_value(t,health(f),97)
    testing.expect_value(t,logged(f,.Effect_End,f.dummy,-1),1)
    ability_effect(&f.requests,f.dummy,{statuses=status_bit(IMMUNE),seconds=1})
    step(f,2)
    strike:=Ability_Effect{attribute=HEALTH,amount=-10,blocked_by=status_bit(IMMUNE)}
    ability_effect(&f.requests,f.dummy,strike)
    step(f)
    testing.expect_value(t,health(f),97)
    step(f,seconds(1))
    ability_effect(&f.requests,f.dummy,strike)
    step(f)
    testing.expect_value(t,health(f),87)
    ability_effect(&f.requests,f.dummy,{attribute=HEALTH,amount=-5,scale_by=STRENGTH},f.player)
    step(f)
    testing.expect_value(t,health(f),77)
    testing.expect_value(t,f.problems.count,0)
    ability_effect(&f.requests,f.dummy,{attribute=HEALTH,amount=-5,scale_by=STRENGTH})
    step(f)
    testing.expect(t,core.problem_find(&f.problems,f.dummy,"abilities.effect")!=nil)
}

@(test)
authored_rows_and_frequently_written_state_stay_compact :: proc(t:^testing.T) {
    testing.expectf(t,size_of(Ability_User)<=192,"user setup is %d B",size_of(Ability_User))
    testing.expectf(t,size_of(Ability_State)<=112,"replicated state is %d B",size_of(Ability_State))
    // A window holds the cue it plays (audio.Cue) rather than a reference to a row of another table.
    testing.expectf(t,size_of(Ability_Window)<=184,"window is %d B",size_of(Ability_Window))
    testing.expectf(t,size_of(Ability)<=3224,"ability is %d B",size_of(Ability))
    replicated:=size_of(Ability_User)+size_of(Ability_State)+size_of(Ability_Tracking)
    testing.expectf(t,replicated<=1136,"replicated user state is %d B",replicated)
    testing.expectf(t,size_of(Ability_Local)<=456,"local user state is %d B",size_of(Ability_Local))
}

@(test)
record_generation_and_setup_edits_invalidate_validation :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    f.hitboxes[0].size.x=0
    f.down[0]=true
    step(f)
    testing.expect(t,user(f,f.player).ability=={})
    testing.expect(t,f.cache.abilities[SLASH_1][0]!=0)

    // Until the loader publishes another generation the cached result stays in force.
    f.hitboxes[0].size.x=1
    ability_use(&f.requests,f.player,ref(SLASH_1))
    step(f)
    testing.expect(t,user(f,f.player).ability=={})
    f.hitbox_set.generation+=1
    ability_use(&f.requests,f.player,ref(SLASH_1))
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
    testing.expect_value(t,f.cache.abilities[SLASH_1][0],u8(0))

    ability_cancel(&f.requests,f.player)
    step(f)
    core.edit(&f.users,f.player).attributes[0].regen=math.nan_f32()
    test_world_settle(&f.w)
    ability_use(&f.requests,f.player,ref(SLASH_1))
    step(f)
    testing.expect(t,user(f,f.player).ability=={})
    core.edit(&f.users,f.player).attributes[0].regen=0
    test_world_settle(&f.w)
    ability_use(&f.requests,f.player,ref(SLASH_1))
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
}

@(test)
kit_dispatch_respects_held_release_and_blocked_actions :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    f.kit[0].abilities={}
    f.kit[0].abilities[0]=ref(SLASH_1)
    f.sheets[SLASH_1].input={action=SECONDARY,on=.Held,hold=0.1}
    inp.seat_runtime_edit(&f.seat_runtime,f.seat).blocked=inp.action_bit(SECONDARY)
    f.down[1]=true
    step(f,seconds(0.2))
    testing.expect(t,user(f,f.player).ability=={})
    inp.seat_runtime_edit(&f.seat_runtime,f.seat).blocked=0
    f.down[1]=false
    step(f)
    f.down[1]=true
    step(f,seconds(0.05))
    testing.expect(t,user(f,f.player).ability=={})
    step(f,seconds(0.1))
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
    ability_cancel(&f.requests,f.player)
    step(f)
    testing.expect(t,user(f,f.player).ability=={})
    f.sheets[SLASH_1].input.on=.Released
    f.sheet_set.generation+=1
    f.down[1]=false
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))

    // The top action bit must survive mask construction and rearming.
    bit:=inp.action_bit(63)
    seat:inp.Seat_State
    seat.actions.count=64
    seat.actions.states[63].pressed=true
    cache:Kit_Cache
    cache.actions[.Pressed]=bit
    testing.expect_value(t,kit_inputs(&cache,&seat),bit)
    seat.rearm=bit
    testing.expect_value(t,kit_inputs(&cache,&seat),inp.Action_Mask(0))
}

// The cues of an ability play by the entity that makes them: that of a window from 0 at the
// start, that of another window when it opens, and that of the effect a hitbox applies at its
// target. A tick a rollback runs again asks them again, and the audio dedup keeps them to once.
@(test)
ability_cues_play_at_the_start_a_window_and_a_hit :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    names:=[]string{"start","swing","impact"}
    cues:[3]audio.Cue
    for name,i in names {
        cues[i].sound={u64(i+1),0}
        base.text_set(cues[i].channel[:],name)
    }
    last:=&f.sheets[SLASH_1].windows[ABILITY_WINDOWS-1]
    last^={from=0,to=0.05,on_begin=cues[0]}
    f.sheets[SLASH_1].windows[0].on_begin=cues[1]
    f.hitboxes[0].effect.on_hit=cues[2]
    f.cache.ready=false
    f.down[0]=true
    step(f)
    testing.expect_value(t,len(f.sounds.queue.items),1)
    testing.expect_value(t,len(f.births.items),1)
    step(f,seconds(0.4))
    sounds,births:=f.sounds.queue.items[:],f.births.items[:]
    if !testing.expect(t,len(sounds)==len(names) && len(births)==len(names)) {return}
    for name,i in names {
        e:=f.player if i<2 else f.dummy
        pose,_:=core.get(&f.worlds,e)
        testing.expect_value(t,sounds[i].sound,cues[i].sound)
        testing.expect(t,sounds[i].placed && sounds[i].by==e)
        testing.expect_value(t,sounds[i].at,pose.position)
        testing.expect_value(t,births[i].channel,core.birth_channel(name))
        testing.expect_value(t,births[i].position,pose.position)
    }
    core.take(&f.sounds.queue)
    clear(&f.births.items)
    ability_cancel(&f.requests,f.player)
    ability_use(&f.requests,f.player,ref(SLASH_1))
    f.time.resimulating=true
    step(f)
    testing.expect(t,len(f.sounds.queue.items)==1 && f.sounds.items[0].by==f.player,"the tick run again asks its sound again, by its entity")
    testing.expect_value(t,len(f.births.items),1)
}

// A hitbox open on the tick before also touches what the user passed through since: a dash faster
// than its hitbox is long, a swing that turns past a target between two ticks. The tick its window
// opens and a teleport (core.place) test only where the user is. Each target is hit once.
@(test)
an_open_hitbox_sweeps_between_ticks_but_not_when_it_opens_or_across_a_teleport :: proc(t:^testing.T) {
    Pose :: struct {position:[3]f32,yaw:f32,teleport:bool}
    Case :: struct {
        name:string,
        hitbox:Ability_Hitbox,
        poses:[]Pose, // of the player, one before each tick from the press on; the first is where it was before
        targets:[][3]f32,
        hits:[]int, // of each target
    }
    DASH :: f32(80.0/RATE) // m a tick at 80 m/s
    thin:=Ability_Hitbox{shape=.Box,center={0,1,0},size={0.25,1,0.25}}
    blade:=Ability_Hitbox{shape=.Box,center={0,1,-1.5},size={0.2,0.2,0.2}}
    diagonal:=[3]f32{-1.5*math.SQRT_TWO/2,0,-1.5*math.SQRT_TWO/2}
    cases:=[]Case{
        {"a dash at 80 m/s hits a thin target it passes between two ticks",thin,
         {{},{},{position={DASH,0,0}},{position={2*DASH,0,0}}},{{0.7,0,0}},{1}},
        {"several targets along the dash are each hit once",thin,
         {{},{},{position={DASH,0,0}},{position={2*DASH,0,0}},{position={3*DASH,0,0}}},{{0.7,0,0},{1.9,0,0},{3.1,0,0},{1.25,0,0}},{1,1,1,1}},
        {"the tick its window opens tests only where the user is",thin,
         {{position={-5,0,0}},{},{}},{{-2.5,0,0}},{0}},
        {"a teleport does not sweep across where the user was",thin,
         {{},{},{position={10,0,0},teleport=true},{position={10,0,0}}},{{5,0,0}},{0}},
        {"a swing hits a target on its arc between two ticks",blade,
         {{yaw=0},{yaw=0},{yaw=math.PI/2},{yaw=math.PI/2}},{diagonal},{1}},
    }
    for c in cases {
        f:=fixture_make(t)
        if f==nil {return}
        f.sheets[SLASH_1].windows[0]={from=0,to=1,hitbox={HITBOX_TABLE,1}}
        f.sheets[SLASH_1].windows[1]={}
        f.sheets[SLASH_1].duration=1
        f.hitboxes[0]=c.hitbox
        targets:=make([]core.Entity,len(c.targets));defer delete(targets)
        for p,i in c.targets {
            targets[i]=core.create(&f.entities)
            core.add(&f.transforms,targets[i],core.Transform{position=p,rotation=1,scale=1})
        }
        // Without a Character its Transform is free: placed at once, as physics places its body.
        core.remove(&f.characters,f.player)
        core.add(&f.transforms,f.player,core.Transform{rotation=1,scale=1})
        core.add(&f.transforms,f.dummy,core.Transform{position={100,0,100},rotation=1,scale=1})
        test_world_settle(&f.w)
        for pose,k in c.poses {
            // Where the tick before left the player: the propagation at the end of that tick.
            placer:=core.Placer{&f.transforms,core.read(&f.parents),&f.places,&f.jumps}
            turn:=mm.quat_axis_angle({0,1,0},pose.yaw)
            testing.expect(t,core.place(placer,f.player,pose.position,turn,teleport=pose.teleport))
            test_world_settle(&f.w)
            core.hierarchy_settle(&f.hierarchy,&f.parents,&f.entities)
            core.transforms_propagate(core.read(&f.transforms),core.ref(&f.hierarchy),&f.worlds,&f.propagation,&f.jumps,{phase=.Fixed})
            test_world_settle(&f.w)
            if k==0 {continue}
            f.down[0]=k==1
            step(f)
        }
        testing.expectf(t,user(f,f.player).ability==ref(SLASH_1),"%s: the ability runs",c.name)
        for target,i in targets {
            hits:=0
            for ev in f.log {if ev.kind==.Hit && ev.target==target {hits+=1}}
            testing.expectf(t,hits==c.hits[i],"%s: target %d at %v is hit %d times, not %d",c.name,i,c.targets[i],hits,c.hits[i])
        }
    }
}

// A window with attach holds the Ability_Held of the user at its socket while it is open: the socket
// is derived each tick from the running ability, so its end or an interrupt asks for its own
// socket again, and a replica derives the same.
@(test)
a_window_attaches_the_held_entity_while_it_is_open :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    sword:=core.create(&f.entities)
    held:=Ability_Held{entity=sword,blend=0.1}
    base.text_set(held.socket[:],"hand_r")
    core.add(&f.helds,f.player,held)
    test_world_settle(&f.w)
    f.sheets[SLASH_1].windows[0].attach=true
    asked :: proc(f:^Fixture) -> (socket:string,blend:f32,ok:bool) {
        items:=f.animations.attaches.items
        if len(items)==0 {return}
        last:=&items[len(items)-1]
        return base.text_get(last.socket[:]),last.blend,last.entity!=core.NONE
    }
    socket,blend,ok:=asked(f)
    testing.expect(t,!ok,"nothing is asked before a tick")
    f.down[0]=true
    step(f)
    socket,blend,ok=asked(f)
    testing.expect(t,ok && socket=="" && blend==0.1,"before the window it rests at its own")
    step(f,seconds(0.25)-1)
    socket,_,_=asked(f)
    testing.expectf(t,socket=="","still before the window opens: %s",socket)
    step(f)
    socket,_,_=asked(f)
    testing.expectf(t,socket=="hand_r","in the hand while the window is open: %s",socket)
    for a in f.animations.attaches.items {testing.expect(t,a.entity==sword)}
    // Interrupted while the window is open, it goes back.
    ability_cancel(&f.requests,f.player)
    step(f)
    socket,_,_=asked(f)
    testing.expectf(t,socket=="" && user(f,f.player).ability=={},"cancelled, it goes back to its own: %s",socket)

    // A replica derives the socket from the ability its owner runs.
    core.add(&f.remotes,f.player,core.Remote{})
    state:=core.edit(&f.states,f.player)
    state.ability,state.start=ref(SLASH_1),f.time.tick-u64(seconds(0.25))
    test_world_settle(&f.w)
    step(f)
    socket,_,_=asked(f)
    testing.expectf(t,socket=="hand_r","a replica in the window holds it in the hand: %s",socket)
}

// Attributes with regen_delay wait that long after the last cost or negative effect before
// positive regeneration resumes; a repeat spend resets the delay, a positive effect does not, and
// negative regen_delay is rejected as a problem.
@(test)
attribute_regen_waits_for_regen_delay_after_spend :: proc(t:^testing.T) {
    Spend :: enum {Startup_Cost,Per_Second,Negative_Effect}
    Case :: struct {spend:Spend,delay:f32}
    for c in ([]Case{
        {.Startup_Cost,0},
        {.Startup_Cost,0.5},
        {.Startup_Cost,1.5},
        {.Per_Second,0.5},
        {.Negative_Effect,0.5},
    }) {
        f:=fixture_make(t)
        if f==nil {return}
        u:=core.edit(&f.users,f.player)
        u.attributes[0]={attribute=HEALTH,base=100,max=100,regen=20,regen_delay=c.delay}
        f.sheets[SLASH_1]={duration=0.25}
        switch c.spend {
        case .Startup_Cost:
            f.sheets[SLASH_1].costs[0]={attribute=HEALTH,amount=30}
        case .Per_Second:
            f.sheets[SLASH_1].costs[0]={attribute=HEALTH,per_second=60}
        case .Negative_Effect:
        }
        test_world_settle(&f.w)
        if c.spend==.Negative_Effect {
            ability_effect(&f.requests,f.player,{attribute=HEALTH,amount=-30})
            step(f)
        } else {
            ability_use(&f.requests,f.player,ref(SLASH_1))
            step(f,seconds(0.25)+2 if c.spend==.Per_Second else 1)
        }
        spent_base:=user(f,f.player).now[0]
        testing.expectf(t,spent_base<95,"%v: spend took from base: %v",c,spent_base)
        if c.delay>0 {
            // Halfway through the delay, nothing regenerated yet.
            step(f,seconds(c.delay*0.5))
            testing.expectf(t,abs(user(f,f.player).now[0]-spent_base)<1e-4,"%v: no regen before delay: %v vs %v",c,user(f,f.player).now[0],spent_base)
            // Positive healing does not reset the delay; a negative effect does.
            ability_effect(&f.requests,f.player,{attribute=HEALTH,amount=5})
            step(f)
            healed:=user(f,f.player).now[0]
            testing.expectf(t,abs(healed-(spent_base+5))<1e-4,"%v: positive effect applies during delay: %v",c,healed)
            ability_effect(&f.requests,f.player,{attribute=HEALTH,amount=-5})
            step(f)
            // After waiting another half delay, still delayed because the negative effect reset it.
            step(f,seconds(c.delay*0.5))
            testing.expectf(t,abs(user(f,f.player).now[0]-spent_base)<1e-4,"%v: repeat spend reset delay: %v",c,user(f,f.player).now[0])
            // Wait the rest of the delay plus 0.5 s of regen (~10 restored).
            step(f,seconds(c.delay*0.5)+seconds(0.5))
            testing.expectf(t,abs(user(f,f.player).now[0]-(spent_base+10))<1.0,"%v: regen resumed after delay: %v from %v",c,user(f,f.player).now[0],spent_base)
        } else {
            step(f,seconds(0.5))
            testing.expectf(t,user(f,f.player).now[0]>spent_base+9,"%v: zero delay regenerates immediately: %v from %v",c,user(f,f.player).now[0],spent_base)
        }
        testing.expect_value(t,f.problems.count,0)
    }

    // Negative regen_delay is rejected as an attribute problem.
    f:=fixture_make(t)
    if f==nil {return}
    core.edit(&f.users,f.player).attributes[0].regen_delay=-0.1
    test_world_settle(&f.w)
    step(f)
    testing.expect(t,core.problem_find(&f.problems,f.player,"abilities.attributes")!=nil)
}

// Modifier ramp_in and ramp_out smoothly scale window and timer modifiers; invalid negative ramps
// are reported by ability_check and effect_check.
@(test)
modifier_ramps_fade_in_and_out_on_windows_and_timers :: proc(t:^testing.T) {
    Case :: struct {
        ramp_in,ramp_out:f32,
        sample_s:f32,
        want_value:f32,
    }
    // Window [0, 1.0] modifying STRENGTH (base 2) with more=1.0 (full value = 4.0).
    for c in ([]Case{
        {ramp_in=0.5,ramp_out=0,sample_s=0.0,want_value=2.0},
        {ramp_in=0.5,ramp_out=0,sample_s=0.25,want_value=3.0},
        {ramp_in=0.5,ramp_out=0,sample_s=0.5,want_value=4.0},
        {ramp_in=0,ramp_out=0.5,sample_s=0.25,want_value=4.0},
        {ramp_in=0,ramp_out=0.5,sample_s=0.75,want_value=3.0},
        {ramp_in=0.6,ramp_out=0.6,sample_s=0.5,want_value=2.0*(1+5.0/6.0)},
    }) {
        f:=fixture_make(t)
        if f==nil {return}
        f.sheets[SLASH_1]={duration=1.0}
        f.sheets[SLASH_1].windows[0]={from=0,to=1.0,modify={attribute=STRENGTH,more=1.0,ramp_in=c.ramp_in,ramp_out=c.ramp_out}}
        ability_use(&f.requests,f.player,ref(SLASH_1))
        step(f,1+seconds(c.sample_s))
        got:=user(f,f.player).values[3]
        testing.expectf(t,abs(got-c.want_value)<0.05,"%v: window value %v, want %v",c,got,c.want_value)
        testing.expect_value(t,f.problems.count,0)
    }

    // Lasting effect timer with ramp_in and ramp_out.
    f:=fixture_make(t)
    if f==nil {return}
    ability_effect(&f.requests,f.player,{seconds=1.0,modify={attribute=STRENGTH,more=1.0,ramp_in=0.4,ramp_out=0.4}})
    step(f)
    testing.expectf(t,abs(user(f,f.player).values[3]-2.0)<0.05,"timer start value: %v",user(f,f.player).values[3])
    step(f,seconds(0.2))
    testing.expectf(t,abs(user(f,f.player).values[3]-3.0)<0.1,"timer mid ramp_in: %v",user(f,f.player).values[3])
    step(f,seconds(0.3))
    testing.expectf(t,abs(user(f,f.player).values[3]-4.0)<0.05,"timer full plateau: %v",user(f,f.player).values[3])
    step(f,seconds(0.3))
    testing.expectf(t,abs(user(f,f.player).values[3]-3.0)<0.1,"timer mid ramp_out: %v",user(f,f.player).values[3])

    // Validation catches negative ramp_in/ramp_out and ramp without attribute.
    buf:[256]u8
    bad_a:=Ability{duration=1}
    bad_a.windows[0]={from=0,to=1,modify={attribute=STRENGTH,more=0.5,ramp_in=-0.1}}
    testing.expect(t,ability_check(&bad_a,buf[:])!="")
    bad_a.windows[0]={from=0,to=1,modify={ramp_out=0.2}}
    testing.expect(t,ability_check(&bad_a,buf[:])!="")
}

// A single hitbox applies different effects based on target scene.Tags (e.g. 35 damage + knockback
// to players vs 75 damage to structures/environment, default to untagged, 0 override to immune).
@(test)
hitbox_applies_per_target_class_effects_by_tags :: proc(t:^testing.T) {
    TAG_PLAYER :: scene.Tag(0)
    TAG_STRUCTURE :: scene.Tag(1)
    TAG_ENVIRONMENT :: scene.Tag(2)
    TAG_IMMUNE_CLASS :: scene.Tag(3)

    f:=fixture_make(t)
    if f==nil {return}

    // Configure hitbox 0 with per-target-class effects.
    f.sheets[SLASH_1]={duration=0.5}
    f.sheets[SLASH_1].windows[0]={from=0,to=0.2,hitbox={HITBOX_TABLE,1}}
    f.hitboxes[0]={
        shape=.Box,center={0,1,-1.5},size={2,2,2},
        effect={attribute=HEALTH,amount=-20},
        target_effects={
            0={attribute=HEALTH,amount=-35,target_tags={bits=1<<TAG_PLAYER},knockback={0,4,-8},knockback_seconds=0.1},
            1={attribute=HEALTH,amount=-75,target_tags={bits=(1<<TAG_STRUCTURE)|(1<<TAG_ENVIRONMENT)}},
            2={target_tags={bits=1<<TAG_IMMUNE_CLASS}},
        },
    }

    Target_Case :: struct {name:string,tag:scene.Tag,tagged:bool,want_health:f32,want_knockback:bool}
    cases:=[]Target_Case{
        {"player",TAG_PLAYER,true,65,true},
        {"structure",TAG_STRUCTURE,true,25,false},
        {"environment",TAG_ENVIRONMENT,true,25,false},
        {"untagged",{},false,80,false},
        {"immune_class",TAG_IMMUNE_CLASS,true,100,false},
    }
    entities:=make([]core.Entity,len(cases));defer delete(entities)
    // Move original dummy out of hitbox so only our table targets are tested.
    core.edit(&f.worlds,f.dummy).transform.position={100,0,0}
    for c,i in cases {
        e:=core.create(&f.entities)
        entities[i]=e
        u:=Ability_User{}
        u.attributes[0]={attribute=HEALTH,base=100,max=100}
        core.add(&f.users,e,u)
        core.add(&f.characters,e,phys.character_default())
        core.add(&f.worlds,e,core.World_Transform{transform={position={1.5,0,0},rotation=1,scale=1}})
        if c.tagged {
            tags:scene.Tags
            scene.tag_set(&tags,c.tag)
            core.add(&f.tags,e,tags)
        }
    }
    test_world_settle(&f.w)
    ability_rows(tables_of(f),&f.checks,&f.problems,f.time)
    test_world_settle(&f.w)

    ability_use(&f.requests,f.player,ref(SLASH_1))
    step(f,3)
    for c,i in cases {
        hp:=user(f,entities[i]).now[0]
        testing.expectf(t,abs(hp-c.want_health)<1e-3,"%s: health is %v, want %v",c.name,hp,c.want_health)
        kb:=false
        for m in f.moves.queue.items {
            if m.entity==entities[i] && m.kind==.Add_Move && m.move.id==KNOCKBACK_ID {kb=true}
        }
        testing.expectf(t,kb==c.want_knockback,"%s: knockback %v, want %v",c.name,kb,c.want_knockback)
    }

    // Standalone ability_effect with target_tags skips non-matching targets.
    ability_effect(&f.requests,entities[1],{attribute=HEALTH,amount=-10,target_tags={bits=1<<TAG_PLAYER}})
    ability_effect(&f.requests,entities[0],{attribute=HEALTH,amount=-10,target_tags={bits=1<<TAG_PLAYER}})
    step(f)
    testing.expectf(t,abs(user(f,entities[1]).now[0]-25)<1e-3,"structure ignored player-only effect")
    testing.expectf(t,abs(user(f,entities[0]).now[0]-55)<1e-3,"player took player-only effect")
    testing.expect_value(t,f.problems.count,0)

    // Validation catches target_effects entry without target_tags.
    buf:[256]u8
    bad_hb:=Ability_Hitbox{shape=.Box,size={1,1,1}}
    bad_hb.target_effects[0]={attribute=HEALTH,amount=-10}
    testing.expect(t,hitbox_check(&bad_hb,buf[:])!="")
}

// Clip-span-bound windows open on Animation_Events .Span_Begin and close on .Span_End, driving
// hitboxes, statuses, cancel windows, ramped modifiers, held attachments and layered moves.
@(test)
clip_span_bound_windows_open_and_close_on_animation_events :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}

    f.sheets[SLASH_1]={duration=1.0}
    base.text_set(f.sheets[SLASH_1].action[:],"slash_1")
    f.sheets[SLASH_1].windows[0]={
        statuses=status_bit(CHARGING),
        cancel_into=tag_bit(FOLLOW),
        hitbox={HITBOX_TABLE,1},
        modify={attribute=STRENGTH,more=1.0,ramp_in=0.2},
        move={velocity={0,0,-10},mix=.Additive},
        cue=SLASH,
        attach=true,
    }
    base.text_set(f.sheets[SLASH_1].windows[0].span[:],"active")
    f.sheets[SLASH_1].windows[1]={}
    sword:=core.create(&f.entities)
    held:=Ability_Held{entity=sword,blend=0.05}
    base.text_set(held.socket[:],"hand_r")
    core.add(&f.helds,f.player,held)
    test_world_settle(&f.w)

    // Start ability: span window is closed before .Span_Begin.
    ability_use(&f.requests,f.player,ref(SLASH_1))
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
    testing.expect(t,!ability_has(user(f,f.player).local,CHARGING),"closed before Span_Begin")
    testing.expect_value(t,logged(f,.Window_Begin,f.player,0),0)

    begin:=anim.Animation_Event{entity=f.player,kind=.Span_Begin,serial=user(f,f.player).action_serial,
        action=base.name_hash("slash_1"),name=base.name_hash("active")}
    wrong_entity,wrong_action,unnamed,wrong_span,other_play:=begin,begin,begin,begin,begin
    wrong_entity.entity,wrong_action.action,unnamed.action=f.dummy,base.name_hash("other"),0
    wrong_span.name,other_play.serial=base.name_hash("other_span"),begin.serial+1
    append(&f.anim_events.items,wrong_entity,wrong_action,unnamed,wrong_span,other_play)
    step(f)
    testing.expect(t,!ability_has(user(f,f.player).local,CHARGING),"unrelated events ignored")
    testing.expect_value(t,logged(f,.Window_Begin,f.player,0),0)

    // Matching .Span_Begin opens the window: status, hitbox, Window_Begin, move, attach, ramp_in.
    other_play.kind=.Span_End
    append(&f.anim_events.items,begin,other_play)
    step(f)
    testing.expect(t,ability_has(user(f,f.player).local,CHARGING),"status active during span")
    testing.expect_value(t,logged(f,.Window_Begin,f.player,0),1)
    testing.expect_value(t,logged(f,.Hit,f.player,0),1)
    testing.expectf(t,abs(user(f,f.player).values[3]-2.0)<0.05,"ramp_in starts at base on open tick: %v",user(f,f.player).values[3])
    last_attach:=f.animations.attaches.items[len(f.animations.attaches.items)-1]
    testing.expect_value(t,base.text_get(last_attach.socket[:]),"hand_r")
    move_added:=false
    for m in f.moves.queue.items {if m.entity==f.player && m.kind==.Add_Move && m.move.id==MOVE_ID {move_added=true}}
    testing.expect(t,move_added,"layered move added on Span_Begin")

    // Mid-ramp and full-ramp while span stays open.
    step(f,seconds(0.1))
    testing.expectf(t,abs(user(f,f.player).values[3]-3.0)<0.15,"mid ramp_in inside span: %v",user(f,f.player).values[3])
    step(f,seconds(0.1))
    testing.expectf(t,abs(user(f,f.player).values[3]-4.0)<0.05,"full ramp_in inside span: %v",user(f,f.player).values[3])

    // .Span_End closes the window and removes the layered move.
    clear(&f.moves.queue.items)
    end:=begin
    end.kind=.Span_End
    append(&f.anim_events.items,end)
    step(f)
    testing.expect(t,!ability_has(user(f,f.player).local,CHARGING),"status cleared on Span_End")
    testing.expect_value(t,logged(f,.Window_End,f.player,0),1)
    testing.expectf(t,abs(user(f,f.player).values[3]-2.0)<0.05,"modifier cleared on Span_End: %v",user(f,f.player).values[3])
    move_removed:=false
    for m in f.moves.queue.items {if m.entity==f.player && m.kind==.Remove_Moves && m.move.id==MOVE_ID {move_removed=true}}
    testing.expect(t,move_removed,"layered move removed on Span_End")

    // Re-opening, world_copy round-trip preserves span_open/span_start/regen_at/end_since,
    // and canceling before .Span_End closes cleanly.
    append(&f.anim_events.items,begin)
    step(f)
    testing.expect(t,ability_has(user(f,f.player).local,CHARGING))
    core.edit(&f.locals,f.player).end_since=7
    core.edit(&f.tracking,f.player).regen_at[0]=999
    test_world_settle(&f.w)
    snap:Abilities_World
    testing.expect(t,test_world_init(t,&snap))
    defer test_world_destroy(&snap)
    testing.expect(t,test_world_copy(&snap,&f.w))
    snap_local,_:=core.get(&snap.locals,f.player)
    snap_track,_:=core.get(&snap.tracking,f.player)
    testing.expect_value(t,snap_local.action_serial,begin.serial)
    testing.expect_value(t,snap_local.span_open,user(f,f.player).span_open)
    testing.expect_value(t,snap_local.end_since,u64(7))
    testing.expect_value(t,snap_local.span_start[0],user(f,f.player).span_start[0])
    testing.expect_value(t,snap_track.regen_at[0],u64(999))

    ability_cancel(&f.requests,f.player)
    step(f)
    testing.expect_value(t,user(f,f.player).span_open,u16(0))
    testing.expect_value(t,logged(f,.Window_End,f.player,0),2)
    testing.expect_value(t,f.problems.count,0)

    // Validation rejects span combined with from or to.
    buf:[256]u8
    bad:=Ability{duration=1}
    bad.windows[0]={from=0.1,to=0.5}
    base.text_set(bad.windows[0].span[:],"active")
    testing.expect(t,ability_check(&bad,buf[:])!="")
}

// A running ability's per_second costs take nothing while its user's Character is in one of its
// pause_modes, and it completes once the Character has been end_grace seconds in a row in one of
// its end_modes; leaving them before that starts the grace again. In one of its cancel_modes it
// completes on the tick it enters it, grace or not (a sprint that a slide ends).
@(test)
costs_pause_and_abilities_end_by_the_mode_of_the_character :: proc(t:^testing.T) {
    Phase :: struct {mode:locomotion.Locomotion_Mode,ticks:int}
    Case :: struct {phases:[3]Phase,running:bool,spent:f32}
    walking,falling,sliding:=locomotion.MODE_WALKING,locomotion.MODE_FALLING,locomotion.MODE_SLIDING
    for c in ([]Case{
        {phases={{walking,60},{},{}},running=true,spent=10},
        {phases={{falling,24},{walking,30},{falling,24}},running=true,spent=5},
        {phases={{walking,30},{falling,45},{}},running=false,spent=5},
        {phases={{walking,30},{sliding,1},{}},running=false,spent=5},
        {phases={{falling,20},{sliding,1},{}},running=false,spent=0},
    }) {
        f:=fixture_make(t)
        if f==nil {return}
        core.edit(&f.users,f.player).attributes[0]={attribute=HEALTH,base=100,max=100}
        core.add(&f.locomotions,f.player,locomotion.Locomotion_State{mode=walking})
        run:=&f.sheets[SLASH_1]
        run^={duration=100,pause_modes=Ability_Modes(1<<u32(falling)),end_modes=Ability_Modes(1<<u32(falling)),end_grace=0.5,cancel_modes=Ability_Modes(1<<u32(sliding))}
        run.costs[0]={attribute=HEALTH,per_second=10}
        test_world_settle(&f.w)
        ability_use(&f.requests,f.player,ref(SLASH_1))
        step(f)
        testing.expectf(t,user(f,f.player).ability==ref(SLASH_1),"%v: it starts",c)
        for p in c.phases {
            if p.ticks==0 {continue}
            core.edit(&f.locomotions,f.player).mode=p.mode
            test_world_settle(&f.w)
            step(f,p.ticks)
        }
        testing.expectf(t,(user(f,f.player).ability==ref(SLASH_1))==c.running,"%v: running %v",c,user(f,f.player).ability)
        testing.expectf(t,logged(f,.Completed,f.player,SLASH_1)==(0 if c.running else 1),"%v: completed %d times",c,logged(f,.Completed,f.player,SLASH_1))
        spent:=100-user(f,f.player).now[0]
        testing.expectf(t,abs(spent-c.spent)<0.4,"%v: spent %v",c,spent)
        testing.expect_value(t,f.problems.count,0)
    }
}

// A steady drain, one under regeneration and one paused in the air change the bases of the user
// every tick by the line of its Ability_State, and no replicated row of it (Ability_User,
// Ability_State, Ability_Tracking) is written on those ticks; its held weapon is asked to the hand
// once, not every tick.
@(test)
a_steady_drain_writes_no_replicated_row_per_tick :: proc(t:^testing.T) {
    Case :: struct {name:string,mode:locomotion.Locomotion_Mode,regen,delay,change:f32}
    for c in ([]Case{
        {"drain while regeneration waits",locomotion.MODE_WALKING,20,1,-10},
        {"drain under regeneration",locomotion.MODE_WALKING,4,0,-6},
        {"paused in the air",locomotion.MODE_FALLING,20,0.5,20},
    }) {
        f:=fixture_make(t)
        if f==nil {return}
        core.edit(&f.users,f.player).attributes[0]={attribute=HEALTH,base=50,max=100,regen=c.regen,regen_delay=c.delay}
        core.edit(&f.states,f.player).bases[0]=50
        core.add(&f.locomotions,f.player,locomotion.Locomotion_State{mode=c.mode})
        sword:=core.create(&f.entities)
        held:=Ability_Held{entity=sword}
        base.text_set(held.socket[:],"hand_r")
        core.add(&f.helds,f.player,held)
        run:=&f.sheets[SLASH_1]
        run^={duration=100,pause_modes=Ability_Modes(1<<u32(locomotion.MODE_FALLING))}
        run.costs[0]={attribute=HEALTH,per_second=10}
        run.windows[0]={from=0,to=100,attach=true}
        test_world_settle(&f.w)
        ability_use(&f.requests,f.player,ref(SLASH_1))
        step(f,seconds(1.5))
        testing.expectf(t,user(f,f.player).ability==ref(SLASH_1),"%s: it runs",c.name)
        stamps :: proc(f:^Fixture) -> [3]u64 {
            return {core.stamp(&f.users,core.row_of(&f.users,f.player)),core.stamp(&f.states,core.row_of(&f.states,f.player)),core.stamp(&f.tracking,core.row_of(&f.tracking,f.player))}
        }
        before,from,attaches:=stamps(f),user(f,f.player).now[0],len(f.animations.attaches.items)
        step(f,seconds(1))
        testing.expectf(t,stamps(f)==before,"%s: replicated rows written: %v from %v",c.name,stamps(f),before)
        testing.expectf(t,abs(user(f,f.player).now[0]-from-c.change)<0.2,"%s: changed by %v",c.name,user(f,f.player).now[0]-from)
        testing.expectf(t,len(f.animations.attaches.items)==attaches,"%s: the hand asked again %d times",c.name,len(f.animations.attaches.items)-attaches)
        testing.expect_value(t,f.problems.count,0)
    }
}

// A replica that gets only the replicated rows of a user (Ability_User, Ability_State,
// Ability_Tracking) derives on that tick the same statuses and current values as its owner, and a
// copy of the world taken halfway, run again with the same input, comes to the same rows, local ones
// included.
@(test)
a_replica_derives_the_local_row_and_a_rollback_runs_to_the_same_state :: proc(t:^testing.T) {
    Case :: struct {name:string,ability:int,poison:bool,ticks:int}
    sheets :: proc(f:^Fixture) {
        f.sheets[SLASH_1]={duration=10,input={action=PRIMARY,on=.Pressed}}
        f.sheets[SLASH_1].costs[0]={attribute=CHARGES,per_second=0.5}
        f.sheets[SLASH_1].windows[0]={from=0,to=10,statuses=status_bit(CHARGING),modify={attribute=STRENGTH,more=0.5,ramp_in=0.5}}
    }
    for c in ([]Case{
        {"a drain with a modifier",SLASH_1,false,20},
        {"a lasting effect with a modifier",-1,true,20},
        {"a charge in its window",CHARGE,false,20},
    }) {
        f:=fixture_make(t)
        if f==nil {return}
        sheets(f)
        test_world_settle(&f.w)
        if c.ability>=0 {f.down[0 if c.ability==SLASH_1 else 1]=true}
        if c.poison {ability_effect(&f.requests,f.player,{attribute=HEALTH,amount=-2,period=0.1,seconds=5,tags=tag_bit(POISON),statuses=status_bit(STUNNED),modify={attribute=STRENGTH,add=1}})}
        step(f,c.ticks)
        // The replica: a world with the replicated rows of the owner after its last tick, which it
        // runs as a replica.
        g:=fixture_make(t)
        if g==nil {return}
        sheets(g)
        g.time=f.time
        g.time.tick-=1
        for e in ([2]core.Entity{f.player,f.dummy}) {
            core.edit(&g.users,e)^,_=core.get(&f.users,e)
            core.edit(&g.states,e)^,_=core.get(&f.states,e)
            core.edit(&g.tracking,e)^,_=core.get(&f.tracking,e)
            core.add(&g.remotes,e,core.Remote{})
        }
        test_world_settle(&g.w)
        step(g)
        owner,replica:=user(f,f.player),user(g,f.player)
        testing.expectf(t,owner.ability!={} || c.poison,"%s: it runs",c.name)
        testing.expectf(t,owner.statuses==replica.statuses && owner.values==replica.values,"%s: the replica derives %v %v, the owner %v %v",c.name,replica.statuses,replica.values,owner.statuses,owner.values)
        // The rollback: back to a copy, the same ticks again.
        snap:Abilities_World
        testing.expect(t,test_world_init(t,&snap))
        defer test_world_destroy(&snap)
        testing.expect(t,test_world_copy(&snap,&f.w))
        snap_time,down,was,held:=f.time,f.down,f.was,f.held
        step(f,10)
        after:=user(f,f.player)
        testing.expect(t,test_world_copy(&f.w,&snap))
        f.time,f.down,f.was,f.held=snap_time,down,was,held
        step(f,10)
        again:=user(f,f.player)
        testing.expectf(t,again.state==after.state && again.track==after.track && again.local==after.local,"%s: the rollback comes to another state",c.name)
        testing.expect_value(t,f.problems.count,0)
        testing.expect_value(t,g.problems.count,0)
    }
}

@(test)
ability_bindings_follow_the_user_and_the_named_sheet :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    w:=core.world_read(test_world_ref(&f.w))
    info:=core.World_Info{
        names=[]core.Name_Info{{type=Ability_Attribute,value=i64(HEALTH),name="health"}},
        storages=[]core.Storage_Info{{place=.Shared,info=type_info_of(Ability_UI),
            default=proc(dst:rawptr) {(^Ability_UI)(dst)^=ABILITY_UI_DEFAULT}}},
    }
    base.text_set(f.sheet_rows[DASH_STRIKE].name[:],"dash")
    base.text_set(f.sheet_rows[SLASH_1].name[:],"Quick Step-II")
    f.sheets[DASH_STRIKE].cooldown=1
    core.edit(&f.users,f.player).attributes[0].max=120
    core.edit(&f.states,f.player).ability=ref(DASH_STRIKE)
    core.edit(&f.tracking,f.player).cooldowns[4]={ref(DASH_STRIKE),f.time.tick+30}
    for c in ([]struct{path:string,want:f32}{
        {"@ability.health",100},{"@ability.attr.health",100},{"@ability.charges.dash",3},
        {"@ability.max.health",120},{"@ability.cooldown_total.dash",1},
        {"@ability.cooldown_ratio.dash",0.5},{"@ability.cooldown_ratio.Quick Step-II",0},
        {"@ability.cooldown.dash",0.5},{"@ability.active.dash",1},
    }) {
        binding,ok:=host.ui_bind_resolve(&info,c.path)
        if !testing.expect(t,ok,c.path) {continue}
        value,read:=host.ui_bind_read(&binding,w,f.player,&f.sheet_set)
        got:=f32(int(value.flag)) if binding.kind==.Flag else value.number
        testing.expectf(t,read && got==c.want,"%s got %v",c.path,got)
        if c.path=="@ability.cooldown.dash" {
            f.time.tick+=30
            expired,_:=host.ui_bind_read(&binding,w,f.player,&f.sheet_set)
            testing.expect_value(t,expired.number,0)
        }
    }
    for path in ([]string{"@ability.unknown","@ability.attr.","@ability.active.x.extra","@ability.cooldown..dash"}) {
        _,ok:=host.ui_bind_resolve(&info,path)
        testing.expect(t,!ok,path)
    }
    core.edit(&f.locals,f.player).values[1]=-1
    charges,_:=host.ui_bind_resolve(&info,"@ability.charges.dash")
    value,read:=host.ui_bind_read(&charges,w,f.player,&f.sheet_set)
    testing.expect(t,read && value.number==0)
    _,read=host.ui_bind_read(&charges,w,f.dummy,&f.sheet_set)
    testing.expect(t,!read,"the dummy lacks the attributes required by dash")

    fresh:=core.create(&f.entities)
    setup,_:=core.get(&f.users,f.player)
    core.add(&f.users,fresh,setup)
    test_world_settle(&f.w)
    for c in ([]struct{path:string,want:f32}{
        {"@ability.health",100},{"@ability.max.health",120},{"@ability.charges.dash",3},
        {"@ability.cooldown.dash",0},{"@ability.cooldown_ratio.dash",0},{"@ability.active.dash",0},
    }) {
        binding,ok:=host.ui_bind_resolve(&info,c.path)
        if !testing.expect(t,ok,c.path) {continue}
        _,found:=host.ui_bind_read(&binding,w,f.seat,&f.sheet_set)
        testing.expect(t,!found,c.path)
        initial,valid:=host.ui_bind_read(&binding,w,fresh,&f.sheet_set)
        got:=f32(int(initial.flag)) if binding.kind==.Flag else initial.number
        testing.expectf(t,valid && got==c.want,"%s before preparation got %v",c.path,got)
    }
}

@(test)
attributes_before_the_first_tick_use_the_base_without_refilling_a_depleted_value :: proc(t:^testing.T) {
    w:Abilities_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    e:=core.create(&w.entities)
    u:Ability_User
    u.attributes[7]={attribute=HEALTH,base=90,max=80}
    core.add(&w.users,e,u)
    test_world_settle(&w)
    user,_:=core.view(&w.users,e)
    local,_:=core.view(&w.locals,e)
    v,ok:=ability_value(user.ptr,local.ptr,HEALTH)
    testing.expect(t,ok && v==80 && w.time.tick==0)
    depleted:Ability_Local
    v,ok=ability_value(user.ptr,&depleted,HEALTH)
    testing.expect(t,ok && v==0)
    _,ok=ability_value(user.ptr,nil,CHARGES)
    testing.expect(t,!ok)
}

@(test)
phases_compile_into_the_windows_that_open_and_allow_a_follow_up :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    source:=&f.sheets[SLASH_1]
    source.duration=0
    source.windows={
        0={phase=0.1},
        1={phase=0.1,statuses=status_bit(CHARGING)},
        2={phase=0.1},
        3={phase=0.1,cancel_into=tag_bit(FOLLOW)},
        4={from=0.1,to=0.3,attach=true},
    }
    f.down[0]=true
    step(f)
    a:=ability_sheet(&f.cache,data_of(f).abilities,SLASH_1)
    if !testing.expect(t,a!=nil && a!=source && a.duration==0 && source.duration==0) {return}
    testing.expect_value(t,f.cache.ability_spans[SLASH_1].duration[.World],0.4)
    for i in 0..<4 {
        window:=a.windows[i]
        testing.expect(t,window.clock==.World && source.windows[i].phase==0.1 && window.phase==0)
        for tick in 0..<25 {
            open:=ability_window_open(window,f.time.dt,{local=i64(tick)})
            testing.expect_value(t,open,tick/6==i)
        }
    }
    testing.expect(t,a.windows[4]==source.windows[4])
    step(f,6)
    testing.expect(t,ability_has(user(f,f.player),CHARGING))
    step(f,6)
    testing.expect(t,!ability_has(user(f,f.player),CHARGING))
    f.down[0]=false
    step(f,5)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
    step(f)
    testing.expect_value(t,user(f,f.player).ability,ref(SLASH_2))
    testing.expect_value(t,logged(f,.Interrupted,f.player,SLASH_1),1)
    source.windows[0].phase=0.2
    f.sheet_set.generation+=1
    f.time.resimulating=true
    step(f)
    testing.expect(t,f.problems.count==1 && f.cache.generation!=sheets_generation(data_of(f)))
    f.time.resimulating=false
    testing.expect(t,sheets_refresh(&f.cache,data_of(f)))
    a=ability_sheet(&f.cache,data_of(f).abilities,SLASH_1)
    testing.expect(t,a!=nil && a.duration==0 && a.windows[1].from==0.2)
    testing.expect_value(t,f.cache.ability_spans[SLASH_1].duration[.World],0.5)
}

@(test)
phase_chains_wait_for_each_clock_and_keep_absolute_windows :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    source:=&f.sheets[SLASH_1]
    source.duration=0.3
    source.windows={
        0={phase=0.1},
        1={phase=0.1,clock=.Own},
        2={phase=0.1},
        3={phase=0.1,clock=.Own,statuses=status_bit(CHARGING),
            move={velocity={0,0,-4},mix=.Override,priority=3,finish_velocity=.Clamp,finish_speed=2}},
        4={from=0.2,to=0.3,attach=true},
    }
    core.add(&f.paces,f.player,core.Own_Pace{rate=0.5})
    test_world_settle(&f.w)
    f.down[0]=true
    step(f,12)
    a:=ability_sheet(&f.cache,data_of(f).abilities,SLASH_1)
    if !testing.expect(t,a!=nil && a!=source && a.duration==0.3) {return}
    testing.expect(t,a.windows[2].from==0.1 && a.windows[3].from==0.1)
    testing.expect(t,!ability_has(user(f,f.player),CHARGING))
    step(f)
    testing.expect(t,ability_has(user(f,f.player),CHARGING))
    found:=false
    for m in f.moves.queue.items {
        if m.kind!=.Add_Move {continue}
        found=m.move.ticks==6 && m.move.priority==3 && m.move.finish_velocity==.Clamp && m.move.finish_speed==2
    }
    testing.expect(t,found)
    step(f,11)
    testing.expect(t,ability_has(user(f,f.player),CHARGING))
    step(f)
    testing.expect_value(t,logged(f,.Completed,f.player,SLASH_1),1)
    testing.expect_value(t,f.problems.count,0)
}

@(test)
world_phase_moves_follow_the_window_when_the_user_changes_pace :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    source:=&f.sheets[SLASH_1]
    source.duration=0.05
    source.windows={0={phase=0.1,move={velocity={0,0,-4},mix=.Override}}}
    core.add(&f.paces,f.player,core.Own_Pace{rate=0.5})
    test_world_settle(&f.w)
    f.down[0]=true
    loco:locomotion.Locomotion_State
    for pace,tick in ([?]f32{0.5,0.5,4,4,1,1}) {
        core.edit(&f.paces,f.player).rate=pace
        step(f)
        if tick==0 {
            a:=ability_sheet(&f.cache,data_of(f).abilities,SLASH_1)
            testing.expect(t,a!=nil && a.duration==source.duration)
            for m in f.moves.queue.items {
                if m.kind==.Add_Move {loco.moves[0],loco.move_count=m.move,1}
            }
        }
        drive:phys.Character_Drive
        locomotion.layers_apply(&loco,&drive,800,pace)
        testing.expectf(t,loco.overridden,"no drive at world tick %d",tick)
        testing.expect_value(t,user(f,f.player).ability,ref(SLASH_1))
    }
    testing.expect_value(t,loco.move_count,0)
    step(f)
    testing.expect_value(t,logged(f,.Completed,f.player,SLASH_1),1)
}

@(test)
saving_an_open_window_preserves_its_impacts_and_elapsed_own_time :: proc(t:^testing.T) {
    f:=fixture_make(t)
    if f==nil {return}
    core.add(&f.ids,f.player,{7})
    core.add(&f.ids,f.seat,{8})
    core.add(&f.ids,f.dummy,{9})
    core.add(&f.paces,f.player,core.Own_Pace{rate=0.5})
    test_world_settle(&f.w)
    f.sheets[SLASH_1].windows={0={phase=0.5,clock=.Own,hitbox={HITBOX_TABLE,1}}}
    f.sheets[SLASH_1].duration=0
    f.down[0]=true
    step(f,5)
    core.edit(&f.paces,f.player).rate=1
    step(f,2)
    testing.expect_value(t,user(f,f.dummy).now[0],65)
    testing.expect_value(t,logged(f,.Hit,f.player,SLASH_1),1)
    clear(&f.log)
    core.edit(&f.tracking,f.player).regen_at[0]=999
    before:=user(f,f.player)
    w:=test_world_ref(&f.w)
    hash:=core.world_state_hash(w.data,w.info)
    local:=core.edit(&f.locals,f.player)
    testing.expect_value(t,local.hit_count,1)
    local.own+=1
    testing.expect(t,core.world_state_hash(w.data,w.info)!=hash)
    local.own-=1
    local.hit_count=0
    testing.expect(t,core.world_state_hash(w.data,w.info)!=hash)
    local.hit_count=1
    testing.expect_value(t,core.world_state_hash(w.data,w.info),hash)
    out:serial.Writer
    serial.writer_init(&out)
    defer serial.writer_destroy(&out)
    if !testing.expect_value(t,save.capture(w,nil,context.allocator,&out),save.Error.None) {return}
    app:=host.App{info=w.info,allocator=context.allocator}
    defer delete(app.worlds)
    if !testing.expect_value(t,save.restore(w,&app,serial.writer_bytes(&out)),save.Error.None) {return}
    f.player,f.seat,f.dummy=core.entity_of(&f.entities,7),core.entity_of(&f.entities,8),core.entity_of(&f.entities,9)
    f.time.dt=1.0/RATE
    restored:=user(f,f.player)
    testing.expect_value(t,restored.state,before.state)
    testing.expect_value(t,restored.track,before.track)
    testing.expect(t,restored.own==4 && restored.hit_count==1 && restored.targets[0]==f.dummy)
    // World transforms are derived from the poses before the next tick.
    core.add(&f.worlds,f.player,core.World_Transform{transform={rotation=1,scale=1}})
    core.add(&f.worlds,f.dummy,core.World_Transform{transform={position={0,0,-1.5},rotation=1,scale=1}})
    test_world_settle(&f.w)
    ability_room(&f.events,16*EVENT_CAPACITY,&f.problems)
    step(f,2)
    testing.expect_value(t,user(f,f.player).own,6)
    testing.expect_value(t,user(f,f.dummy).now[0],65)
    testing.expect_value(t,logged(f,.Hit,f.player,SLASH_1),0)
}
