package locomotion

import cmath "core:math"
import "core:math/linalg"
import "core:reflect"
import "core:strings"
import "core:testing"
import "mirai:core"
import input "mirai:engine/input"
import "mirai:engine/save"
import volume "mirai:engine/volume"
import "mirai:host"
import mm "mirai:std/math"
import "mirai:std/serial"
import phys "plugins:physics/runtime"

@(test)
walking_reaches_the_speed_of_the_locomotion_and_brakes :: proc(t:^testing.T) {
    // The acceleration of the walk decides how fast it gets there, past what the traction force of
    // the 80 kg body (3200 N, 40 m/s2) would drive: 5 m/s at 90 m/s2 takes 1/18 s, under 4 ticks.
    for acceleration in ([2]f32{30,90}) {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{},30)
        core.edit(&f.walks,f.e).acceleration=acceleration
        ticks:=int(cmath.ceil(5/(acceleration/60)-1e-3))
        loco_test_tick(f,{0,0,-1},ticks-1)
        testing.expectf(t,-loco_velocity(f).z<4.95,"at %v m/s2 it is short of 5 m/s a tick early: %v",acceleration,loco_velocity(f))
        loco_test_tick(f,{0,0,-1},1)
        testing.expectf(t,near(-loco_velocity(f).z,5,0.05),"at %v m/s2 it walks at 5 m/s in %d ticks: %v",acceleration,ticks,loco_velocity(f))
    }
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{},30)
    testing.expect_value(t,loco_state(f).mode,MODE_WALKING)
    loco_test_tick(f,{0,0,-1},10)
    // 30 m/s2 for 10 ticks; the first tick decides on the ground the step before it found.
    v:=loco_velocity(f)
    testing.expectf(t,near(v.z,-5,0.1),"velocity %v",v)
    loco_test_tick(f,{0,0,-1},50)
    v=loco_velocity(f)
    testing.expectf(t,near(v.z,-5,0.02) && abs(v.x)<0.01 && abs(v.y)<0.01,"velocity %v",v)
    // The look yaw turns the move: a quarter turn to the left makes forward point to -X.
    loco_test_tick(f,{0,0,-1},40,yaw=0.5*cmath.PI)
    v=loco_velocity(f)
    testing.expectf(t,near(v.x,-5,0.02) && abs(v.z)<0.02,"turned velocity %v",v)
    loco_test_tick(f,{},20)
    testing.expect(t,abs(loco_velocity(f).x)<0.01)
}

// Holding sprint walks forward at sprint_speed, not sideways or back; moving back loses
// backward_slowdown of the speed; a sprint slower than max_speed, a zero slowdown or a sideways
// move change nothing.
@(test)
walking_sprints_and_slows_backward :: proc(t:^testing.T) {
    Case :: struct {sprint_speed,slowdown:f32,move:[3]f32,sprinting:bool,speed:f32}
    cases:=[]Case{
        {sprint_speed=8,move={0,0,-1},sprinting=true,speed=8},
        {sprint_speed=8,move={0,0,-1},speed=5},
        {sprint_speed=3,move={0,0,-1},sprinting=true,speed=5},
        {sprint_speed=8,move={1,0,-1},sprinting=true,speed=8},
        {sprint_speed=8,move={1,0,0},sprinting=true,speed=5},
        {sprint_speed=8,slowdown=0.2,move={0,0,1},sprinting=true,speed=4},
        {slowdown=0.2,move={0,0,1},speed=4},
        {slowdown=0.2,move={1,0,0},speed=5},
        {slowdown=0.2,move={0,0,0.5},speed=4},
        {slowdown=2,move={0,0,1},speed=0},
        {slowdown=cmath.nan_f32(),move={0,0,1},speed=5},
    }
    for c in cases {
        walk:=WALK_DEFAULT
        walk.sprint_speed,walk.backward_slowdown=c.sprint_speed,c.slowdown
        got:=walk_speed(walk,{move=c.move},c.sprinting)
        testing.expectf(t,near(got,c.speed,1e-5),"%v gives %v",c,got)
    }
    // The share of the move toward the look, which sprint_forward and the Move_Forward condition of
    // abilities read: it sprints within 60 degrees of the look (SPRINT_FORWARD).
    Share :: struct {move:[3]f32,share:f32}
    for c in ([]Share{{{0,0,-1},1},{{1,0,-1},0.7071},{{0.866,0,-0.5},0.5},{{0.9397,0,-0.342},0.342},{{1,0,0},0},{{0,0,1},-1},{{},0}}) {
        got:=move_forward({move=c.move})
        testing.expectf(t,near(got,c.share,1e-3),"%v: share %v",c,got)
        testing.expectf(t,sprint_forward({move=c.move},true)==(got>=SPRINT_FORWARD),"%v: sprints %v at a share of %v",c,sprint_forward({move=c.move},true),got)
    }
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{},30)
    core.edit(&f.walks,f.e).sprint_speed=8
    loco_test_tick(f,{0,0,-1},90,SPRINT)
    v:=loco_velocity(f)
    testing.expectf(t,near(v.z,-8,0.05),"sprint velocity %v",v)
    loco_test_tick(f,{0,0,-1},60)
    v=loco_velocity(f)
    testing.expectf(t,near(v.z,-5,0.05),"after letting sprint go %v",v)
}

// A move asks for a share of the top speed of a mode, up to all of it; a velocity, for that speed up
// to the top one. What is not a number asks for nothing.
@(test)
a_move_asks_a_share_of_the_top_speed_or_a_velocity_up_to_it :: proc(t:^testing.T) {
    nan,inf:=cmath.nan_f32(),cmath.inf_f32(1)
    Case :: struct {move:[3]f32,velocity:bool,top:f32,share:[3]f32}
    cases:=[]Case{
        {move={0.5,0,0},top=4,share={0.5,0,0}},
        {move={3,0,4},top=4,share={0.6,0,0.8}},
        {move={2,0,0},velocity=true,top=4,share={0.5,0,0}},
        {move={0,0,-8},velocity=true,top=4,share={0,0,-1}},
        {move={2,0,0},velocity=true,top=0,share={}},
        {move={2,0,0},velocity=true,top=nan,share={}},
        {move={2,0,0},velocity=true,top=inf,share={}},
        {move={nan,0,0},top=4,share={}},
        {move={inf,0,0},velocity=true,top=4,share={}},
    }
    for c in cases {
        got:=move_share({move=c.move,world_velocity=c.velocity},c.top)
        testing.expectf(t,abs(got.x-c.share.x)<1e-5 && abs(got.y-c.share.y)<1e-5 && abs(got.z-c.share.z)<1e-5,"%v gives %v",c,got)
    }
}

@(test)
swimming_and_flying_pitch_the_view_move_and_keep_rise_vertical_during_a_turn :: proc(t:^testing.T) {
    // The body still faces -Z and the camera has turned to +Z and looks down 60 degrees.
    s:=cmath.sqrt(f32(0.75))
    cases:=[?]struct{move,want:[3]f32,velocity:bool,axes:input.Move_Frame}{
        {{0,1,0},{0,1,0},false,.View},
        {{0,-1,0},{0,-1,0},false,.View},
        {{1,0,0},{1,0,0},false,.View},
        {{0,0,1},{0,-s,0.5},false,.View},
        {{0,1,1},{0,1-s,0.5},false,.View},
        {{0,-1,1},linalg.normalize([3]f32{0,-1-s,0.5}),false,.View},
        {{0,1,0},{0,0.5,0},true,.View},
        {{0,1,0},{0,0.5,-s},false,.Body},
    }
    for frame in ([2]mm.Quat{1,mm.quat_axis_angle({0,0,1},0.7)}) {
        for mode in ([2]Locomotion_Mode{MODE_FLYING,MODE_SWIMMING}) {
            for c in cases {
                loco:=Locomotion_State{mode=mode,facing=mm.quat_rotate(frame,{0,0,1})}
                ground:=phys.Character_State{fluid={.In_Fluid,.Underwater},head_depth=3}
                given:=input.Move_Input{move=c.move,look_pitch=-cmath.PI/3,world_velocity=c.velocity,frame=c.axes}
                drive:=locomotion_move(&loco,phys.character_default(),nil,{speed=2},Swim{speed=2},ground,frame,given,TEST_JUMP,TEST_SPRINT,TEST_CROUCH,{},{},1.0/60)
                got:=mm.quat_rotate(conj(frame),loco.desired)/2
                testing.expectf(t,linalg.length(got-c.want)<1e-5 && drive.yaw==0,"%v %v gave %v",mode,c,got)
            }
        }
    }
}

// The body faces where the look does: -Z.
@(test)
walking_toward_plus_x_turns_the_front_of_the_body_to_plus_x_and_keeps_the_look :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    look:=f32(-0.5*cmath.PI)
    loco_test_tick(f,{0,0,-1},60,yaw=look)
    v:=loco_velocity(f)
    testing.expectf(t,near(v.x,5,0.05) && abs(v.z)<0.05,"velocity %v",v)
    pose,_:=core.get(&f.transforms,f.e)
    front:=mm.quat_forward(pose.rotation)
    testing.expectf(t,near(front.x,1,1e-4),"the body's -Z is %v",front)
    move,_:=core.get(&f.moves,f.e)
    testing.expectf(t,near(move.value.yaw,look,1e-6),"move yaw %v",move.value.yaw)
    testing.expectf(t,near(phys.look_yaw_of(mm.QUAT_IDENTITY,pose.rotation),look,1e-4),"the look taken from the body %v",phys.look_yaw_of(mm.QUAT_IDENTITY,pose.rotation))
}

// The body turns toward the look it is asked at its turn_speed, wherever it goes meanwhile.
@(test)
the_body_turns_toward_its_look_at_its_turn_speed :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{})
    testing.expect(t,near(loco_state(f).yaw,0,1e-6))
    core.edit(&f.walks,f.e).turn_speed=cmath.PI
    dt:=f32(1.0/60)
    core.edit(&f.inputs,f.e)^=input.Move_Input{move={1,0,0},look_yaw=-0.5*cmath.PI}
    test_world_settle(&f.w)
    loco_test_move(f,dt,core.CLOCK_DEFAULT)
    testing.expectf(t,near(loco_state(f).yaw,-cmath.PI*dt,1e-5),"a tick turns it pi*dt: %v",loco_state(f).yaw)
    move,_:=core.get(&f.moves,f.e)
    testing.expectf(t,near(move.value.yaw,loco_state(f).yaw,1e-6),"it faces that yaw: %v",move.value.yaw)
}

@(test)
a_jump_reaches_the_height_of_the_locomotion_once_per_press :: proc(t:^testing.T) {
    for height in ([2]f32{0.6,1.5}) {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{},30)
        core.edit(&f.walks,f.e).jump_height=height
        apex:f32
        for i in 0..<120 {
            // The button stays down: only the press jumps.
            loco_test_tick(f,{},1,JUMP)
            apex=max(apex,loco_position(f).y)
            if i==5 {testing.expect(t,loco_state(f).mode==MODE_FALLING && loco_state(f).jumped)}
        }
        testing.expectf(t,near(apex,height,0.03*height),"apex %v for a jump of %v",apex,height)
        testing.expect_value(t,loco_state(f).mode,MODE_WALKING)
    }
    // Let go while it rises, it keeps jump_cut of its speed up; with 1 the jump goes on as it was.
    for cut in ([2]f32{1,0.5}) {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{},30)
        core.edit(&f.walks,f.e).jump_cut=cut
        loco_test_tick(f,{},6,JUMP)
        speed,apex:=loco_velocity(f).y,loco_position(f).y
        want:=apex+cut*cut*speed*speed/(2*9.81)
        for _ in 0..<120 {
            loco_test_tick(f,{})
            apex=max(apex,loco_position(f).y)
        }
        testing.expectf(t,near(apex,want,0.05),"with jump_cut %v it rises to %v, want %v",cut,apex,want)
    }
}

// Placed at rest (a respawn) while it falls at 20 m/s, a walker stops where it is put and its
// locomotion starts over: no fall carried on, so it lands as from a standstill.
@(test)
a_walker_placed_at_rest_stops_and_starts_its_locomotion_over :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,60,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{},60)
    core.push(&f.requests.queue,phys.Body_Request{entity=f.e,kind=.Velocity,linear={0,-20,0}})
    loco_test_tick(f,{})
    testing.expectf(t,loco_velocity(f).y< -19.5 && loco_state(f).mode==MODE_FALLING,"it falls at %v",loco_velocity(f).y)
    turned:=mm.quat_axis_angle({0,1,0},1)
    core.place({&f.transforms,core.read(&f.parents),&f.places,nil},f.e,{0,0,0},turned,at_rest=true)
    loco_test_tick(f,{})
    if !testing.expect_value(t,len(f.jumps.queue.items),1) {return}
    testing.expect_value(t,f.jumps.queue.items[0].entity,f.e)
    v:=loco_velocity(f)
    testing.expectf(t,abs(v.y)<0.2 && abs(v.x)<0.01 && abs(v.z)<0.01,"it stops where it is put: %v",v)
    state:=loco_state(f)
    testing.expectf(t,!state.jumped && state.coyote==0 && near(state.yaw,1,1e-4),"its locomotion starts over facing the place: %v",state)
    loco_test_tick(f,{},10)
    testing.expect_value(t,loco_state(f).mode,MODE_WALKING)
}

@(test)
coyote_time_allows_a_jump_just_after_walking_off_a_ledge :: proc(t:^testing.T) {
    Case :: struct {wait:int,window:f32,jumps:bool}
    for c in ([?]Case{{0,1.0/60,true},{2,WALK_DEFAULT.coyote_time,true},{20,WALK_DEFAULT.coyote_time,false}}) {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0,-1},false) {return}
        defer loco_test_destroy(f)
        loco_test_box(f,{2,1,2},{0,-1,0})
        loco_test_tick(f,{},30)
        core.edit(&f.walks,f.e).coyote_time=c.window
        for tick:=0;tick<300 && loco_state(f).mode==MODE_WALKING;tick+=1 {loco_test_tick(f,{0,0,-1})}
        testing.expect_value(t,loco_state(f).coyote,c.window)
        loco_test_tick(f,{0,0,-1},c.wait)
        loco_test_tick(f,{0,0,-1},1,JUMP)
        loco_test_tick(f,{0,0,-1},1)
        if c.jumps {
            testing.expect(t,loco_state(f).jumped && loco_velocity(f).y>4)
        } else {
            testing.expect(t,!loco_state(f).jumped && loco_velocity(f).y< -2)
        }
    }
}

// A jump pressed in the air within jump_buffer of the landing starts on it, once: held it rises as a
// jump held from the ground, let go before landing as a tap from it (jump_cut), and a
// snapshot of the fall lands in the same jump. Earlier, or without a jump_buffer, it is lost.
@(test)
a_jump_pressed_just_before_landing_starts_on_landing :: proc(t:^testing.T) {
    // The apex of a walker over the floor from its jump, and how many jumps it made.
    rise :: proc(f:^Loco_Test,held:bool) -> (apex:f32,jumps:int) {
        was:=false
        for _ in 0..<120 {
            loco_test_tick(f,{},1,JUMP if held else 0)
            now:=loco_state(f)
            if now.jumped && !was {jumps+=1;apex=0}
            was=now.jumped
            if was {apex=max(apex,loco_position(f).y)}
        }
        return
    }
    setup :: proc(t:^testing.T,f:^Loco_Test,window:f32) -> bool {
        if !loco_test_init(t,f,{0,1,0}) {return false}
        loco_test_tick(f,{})
        walk:=core.edit(&f.walks,f.e)
        walk.jump_height,walk.jump_cut,walk.jump_buffer=1.5,0.5,window
        return true
    }
    // The tick of the fall it lands on, and the apex of a jump held and of a tap from the ground.
    lands:=0
    ground:[2]f32
    for held in 0..<2 {
        f:=new(Loco_Test)
        defer free(f)
        if !setup(t,f,0) {return}
        defer loco_test_destroy(f)
        for lands=0;lands<120 && !loco_found(f).standing;lands+=1 {loco_test_tick(f,{})}
        loco_test_tick(f,{},30)
        loco_test_tick(f,{},1,JUMP)
        for _ in 0..<60 {
            loco_test_tick(f,{},1,JUMP if held==1 else 0)
            ground[held]=max(ground[held],loco_position(f).y)
        }
    }
    testing.expectf(t,near(ground[1],1.5,0.05) && ground[0]<0.75,"from the ground: held %v, a tap %v",ground[1],ground[0])
    Case :: struct {before:int,window:f32,held:bool,jumps:int}
    for c in ([?]Case{
        {4,WALK_DEFAULT.jump_buffer,true,1},
        {4,WALK_DEFAULT.jump_buffer,false,1},
        {12,WALK_DEFAULT.jump_buffer,true,0},
        {4,0,true,0},
    }) {
        f:=new(Loco_Test)
        defer free(f)
        if !setup(t,f,c.window) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{},lands-c.before)
        loco_test_tick(f,{},1,JUMP)
        testing.expect(t,!loco_found(f).standing && !loco_state(f).jumped,"pressed in the air")
        snapshot:=new(Loco_World)
        defer free(snapshot)
        if !test_world_init(t,snapshot) {return}
        defer test_world_destroy(snapshot)
        if !testing.expect(t,test_world_copy(snapshot,&f.w)) {return}
        apex,jumps:=rise(f,c.held)
        testing.expectf(t,jumps==c.jumps,"%v: %d jumps",c,jumps)
        if c.jumps>0 {testing.expectf(t,near(apex,ground[int(c.held)],0.03),"%v: apex %v, from the ground %v",c,apex,ground[int(c.held)])}
        if !testing.expect(t,test_world_copy(&f.w,snapshot)) {return}
        again,jumps_again:=rise(f,c.held)
        testing.expectf(t,again==apex && jumps_again==jumps,"%v: replayed to %v, not %v",c,again,apex)
    }
}

// What takes a press in the air (a launch, a custom mode, a mode asked) leaves no jump for the landing.
@(test)
a_press_another_move_took_does_not_jump_on_landing :: proc(t:^testing.T) {
    Taker :: enum {Launch,Mode}
    for taker in Taker {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,1,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{},5)
        loco_test_tick(f,{},1,JUMP)
        testing.expect(t,loco_state(f).jump_buffer>0)
        switch taker {
        case .Launch: launch(&f.loco_requests,f.e,{0,1,0})
        case .Mode:   set_mode(&f.loco_requests,f.e,MODE_FALLING)
        }
        loco_test_tick(f,{})
        testing.expectf(t,loco_state(f).jump_buffer==0,"%v: %v s left",taker,loco_state(f).jump_buffer)
    }
}

@(test)
a_dash_overrides_the_locomotion_for_its_ticks_and_a_conveyor_adds_to_it :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{},30)
    add_move(&f.loco_requests,f.e,{velocity={12,0,0},ticks=12,mix=.Override,id=7})
    loco_test_tick(f,{},12)
    // 12 m/s for 12 ticks, less what it ramps up to that speed within its first tick.
    p:=loco_position(f)
    testing.expectf(t,near(p.x,2.35,0.05) && near(p.y,0,0.01),"dashed to %v",p)
    testing.expect(t,near(loco_velocity(f).x,12,0.05))
    testing.expect_value(t,loco_state(f).move_count,0)
    loco_test_tick(f,{},30)
    testing.expect(t,abs(loco_velocity(f).x)<0.05)
    testing.expect_value(t,loco_state(f).mode,MODE_WALKING)

    add_move(&f.loco_requests,f.e,{velocity={0,0,2},ticks=1000,mix=.Additive,id=9})
    loco_test_tick(f,{},30)
    testing.expect(t,near(loco_velocity(f).z,2,0.02))
    loco_test_tick(f,{0,0,-1},30)
    testing.expectf(t,near(loco_velocity(f).z,-3,0.03),"against the conveyor %v",loco_velocity(f).z)
    remove_moves(&f.loco_requests,f.e,9)
    loco_test_tick(f,{0,0,-1},30)
    testing.expect_value(t,loco_state(f).move_count,0)
    testing.expect(t,near(loco_velocity(f).z,-5,0.03))
}

@(test)
a_flying_locomotion_flies_toward_the_look_and_holds_its_height :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{},30)
    core.add(&f.flights,f.e,FLY_DEFAULT)
    set_mode(&f.loco_requests,f.e,MODE_FLYING)
    pitch:f32=30*cmath.RAD_PER_DEG
    loco_test_tick(f,{0,0,-1},60,pitch=pitch)
    v:=loco_velocity(f)
    testing.expectf(t,near(v.y,8*cmath.sin(pitch),0.02) && near(v.z,-8*cmath.cos(pitch),0.02) && abs(v.x)<0.02,"flying %v",v)
    testing.expect_value(t,loco_state(f).mode,MODE_FLYING)
    loco_test_tick(f,{},60)
    height:=loco_position(f).y
    loco_test_tick(f,{},30)
    testing.expect(t,near(loco_position(f).y,height,0.001) && height>3)
    set_mode(&f.loco_requests,f.e,MODE_FALLING)
    loco_test_tick(f,{},150)
    testing.expect(t,loco_state(f).mode==MODE_WALKING && near(loco_position(f).y,0,0.01))
}

// An Additive move that lunges faster than traction would drive the body (the root motion of a slash)
// is followed, and the locomotion does not count it as its own: when the lunge eases off and stops,
// the body stops where it went instead of sliding back.
@(test)
an_additive_lunge_is_followed_and_does_not_slide_back :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{},30)
    lunge:=[?]f32{6,12,18,21,21,18,12,8,5,3,2,1}
    fastest:f32
    for speed in lunge {
        add_move(&f.loco_requests,f.e,{velocity={0,0,-speed},ticks=1,mix=.Additive,id=5})
        loco_test_tick(f,{})
        fastest=max(fastest,-loco_velocity(f).z)
    }
    gone:=loco_position(f).z
    loco_test_tick(f,{},60)
    p:=loco_position(f)
    expected:f32
    for speed in lunge {expected+=speed/60}
    testing.expectf(t,fastest>20,"the body follows the lunge: %v m/s at most",fastest)
    testing.expectf(t,near(gone,-expected,0.15),"it went %v of the %v the lunge asked",gone,-expected)
    testing.expectf(t,p.z<=gone+0.02 && abs(loco_velocity(f).z)<0.05,"it stays where the lunge left it: %v from %v",p.z,gone)

    // Into a wall the body stops at it, and when the lunge ends it does not bounce back off it.
    wall:=p.z-1.2
    loco_test_box(f,{5,2,0.25},{0,2,wall-0.25})
    for _ in 0..<2 {
        for speed in lunge {
            add_move(&f.loco_requests,f.e,{velocity={0,0,-speed},ticks=1,mix=.Additive,id=5})
            loco_test_tick(f,{})
        }
    }
    stopped:=loco_position(f).z
    loco_test_tick(f,{},60)
    q:=loco_position(f).z
    testing.expectf(t,stopped>wall && stopped<wall+0.6,"it stops at the wall at %v: %v",wall,stopped)
    testing.expectf(t,abs(q-stopped)<0.05,"it stays at the wall: %v from %v",q,stopped)
}

// A custom mode owns the Character_Move its owner claims it with: locomotion keeps its yaw, its
// flags (no Reach_Drive added), its gravity scale over one asked of locomotion and its height over
// a crouch, and only composes its layered moves on top, without carrying them to the next tick.
@(test)
a_custom_mode_owns_its_move_and_layered_moves_compose_on_top :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{},20)
    CUSTOM :: Locomotion_Mode(16)
    set_gravity_scale(&f.loco_requests,f.e,3)
    written:=phys.Character_Move{value={air={velocity={1,0,0},force=500},yaw=1.25,flags={.Airborne,.No_Gravity},gravity_scale=2},height=1.1}
    for added,i in ([4][3]f32{{},{0,0,2},{0,0,2},{}}) {
        claim_mode(&f.loco_requests,f.e,CUSTOM,written)
        if i==1 {add_move(&f.loco_requests,f.e,{velocity=added,ticks=2,mix=.Additive,id=7})}
        loco_test_tick(f,{0,0,-1},1,CROUCH|JUMP,yaw=2)
        move,_:=core.get(&f.moves,f.e)
        testing.expect_value(t,loco_state(f).mode,CUSTOM)
        testing.expect_value(t,loco_state(f).added,added)
        testing.expect_value(t,loco_state(f).move_count,i==1?1:0)
        testing.expectf(t,move.value.yaw==1.25 && move.value.flags=={.Airborne,.No_Gravity} && move.value.gravity_scale==2 && move.height==1.1,"the owner's move stays: %v",move)
        testing.expectf(t,move.value.air.velocity==[3]f32{1,0,0}+added && move.value.air.force==500,"layered moves compose on top once: %v",move.value.air)
    }
    testing.expect(t,loco_state(f).jump_held,"the jump its owner took is not taken again by the walk")
}

// A Character starts in the first of walking (falling until it stands), swimming and flying whose
// component it has, and one without any is not moved by locomotion. A mode asked of an entity without
// its component, or a request for one that is no Character with a mode, is a problem and changes
// nothing. Its first look is where its Transform turns it, also before a World_Transform is propagated
// for it, as for a body spawned in this tick.
@(test)
a_character_starts_in_the_mode_of_its_components_and_a_mode_needs_its_component :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    flier:=loco_test_walker(f,{3,0,0})
    core.add(&f.flights,flier,FLY_DEFAULT)
    swimmer:=loco_test_walker(f,{6,0,0},walks=false)
    core.add(&f.swims,swimmer,SWIM_DEFAULT)
    bird:=loco_test_walker(f,{9,2,0},walks=false)
    core.add(&f.flights,bird,FLY_DEFAULT)
    statue:=loco_test_walker(f,{12,0,0},walks=false)
    turned:=loco_test_walker(f,{0,0,6},mm.quat_axis_angle({0,1,0},2.5))
    loco_test_tick(f,{})
    Start :: struct {e:core.Entity,mode:Locomotion_Mode}
    for start in ([?]Start{{f.e,MODE_WALKING},{flier,MODE_WALKING},{swimmer,MODE_SWIMMING},{bird,MODE_FLYING}}) {
        testing.expectf(t,core.has(&f.loco_states,start.e) && loco_state(f,start.e).mode==start.mode,"%v starts in %v, not %v",start.e,start.mode,loco_state(f,start.e).mode)
    }
    testing.expect(t,!core.has(&f.loco_states,statue) && !core.has(&f.inputs,statue) && !core.has(&f.moves,statue),"without a mode locomotion leaves it to whoever writes its Character_Move")
    testing.expect(t,core.has(&f.inputs,f.e) && core.has(&f.moves,f.e),"playing adds its Move_Input and its Character_Move")
    testing.expect(t,!core.has(&f.inputs,turned))
    testing.expect(t,near(loco_state(f,turned).yaw,2.5,1e-4))
    loco_test_tick(f,{},30)
    testing.expect_value(t,loco_state(f).mode,MODE_WALKING)
    set_mode(&f.loco_requests,f.e,MODE_FLYING)
    set_mode(&f.loco_requests,flier,MODE_FLYING)
    set_mode(&f.loco_requests,statue,MODE_FLYING)
    add_move(&f.loco_requests,statue,{velocity={1,0,0},ticks=1})
    loco_test_tick(f,{})
    testing.expect(t,loco_state(f).mode!=MODE_FLYING,"asking for flying without a Fly is refused")
    testing.expect_value(t,loco_state(f,flier).mode,MODE_FLYING)
    testing.expect(t,core.problem_find(&f.problems,f.e,"locomotion.mode_component")!=nil)
    testing.expect(t,core.problem_find(&f.problems,statue,"locomotion.mode_component")!=nil)
    testing.expect(t,core.problem_find(&f.problems,statue,"locomotion.request")!=nil)
    testing.expect(t,!core.has(&f.loco_states,statue))
}

// The game scales the gravity of a Character for a while through the locomotion: the scale holds until
// asked again, one that is not finite is a problem that changes nothing, and the authored Character
// stays as it was. Tick requests and placement scratch stay out of a save.
@(test)
a_requested_gravity_scale_holds_until_asked_again :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    scale_of :: proc(f:^Loco_Test) -> f32 {
        loco_test_tick(f,{})
        return locomotion_gravity(loco_state(f))
    }
    testing.expect_value(t,scale_of(f),f32(1))
    set_gravity_scale(&f.loco_requests,f.e,0.4)
    testing.expect_value(t,scale_of(f),f32(0.4))
    testing.expect_value(t,scale_of(f),f32(0.4))
    set_gravity_scale(&f.loco_requests,f.e,f32(cmath.inf_f32(1)))
    testing.expect_value(t,scale_of(f),f32(0.4))
    testing.expect(t,core.problem_find(&f.problems,f.e,"locomotion.request")!=nil)
    set_mode(&f.loco_requests,f.e,MODE_CROUCHING)
    set_gravity_scale(&f.loco_requests,f.e,1)
    testing.expect_value(t,scale_of(f),f32(1))
    authored,_:=core.get(&f.characters,f.e)
    testing.expect_value(t,authored.gravity_scale,phys.character_default().gravity_scale)
    for field in reflect.struct_fields_zipped(Locomotion_State) {
        scratch:=field.name=="claimed" || field.name=="suspended" ||
            field.name=="placed" || field.name=="placed_at_rest" || field.name=="placed_turn"
        tag:=string(reflect.struct_tag_get(field.tag,"mirai"))
        testing.expectf(t,strings.contains(tag,"transient")==scratch,"Locomotion_State.%s persistence",field.name)
    }
}

// The sea of a test: a plane of water, or of a fluid of that density, whose surface is at height.
@(private)
loco_test_sea :: proc(f:^Loco_Test,height:f32,density:f32=1000) {
    sea:=core.create(&f.entities)
    core.add(&f.fluids,sea,phys.Fluid{density=density})
    core.add(&f.volumes,sea,volume.plane())
    core.add(&f.transforms,sea,core.Transform{{0,height,0},1,{1,1,1}})
}

// Walks in from the shallows, swims on the surface with its head out, dives,
// comes back up and climbs out onto a ledge.
@(test)
a_swimmer_walks_in_swims_dives_surfaces_and_climbs_out_onto_a_ledge :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,5},false) {return}
    defer loco_test_destroy(f)
    loco_test_box(f,{10,1,10},{0,-1,10})       // the shallows, a metre under the sea, toward +Z
    loco_test_box(f,{10,1,10},{0,-7,-10})      // the deep, toward -Z
    loco_test_box(f,{10,3.65,2},{0,-2.35,-14}) // a ledge 0.3 m over the sea
    loco_test_sea(f,1)
    core.add(&f.swims,f.e,SWIM_DEFAULT)
    head :: proc(f:^Loco_Test) -> f32 {return loco_found(f).head_depth}
    loco_test_tick(f,{},30)
    testing.expect_value(t,loco_state(f).mode,MODE_WALKING)
    testing.expectf(t,near(head(f),1-1.8,0.02),"head %v",head(f))
    for i:=0;i<300 && loco_state(f).mode!=MODE_SWIMMING;i+=1 {loco_test_tick(f,{0,0,-1})}
    testing.expect_value(t,loco_state(f).mode,MODE_SWIMMING)
    testing.expect(t,.In_Fluid in loco_found(f).fluid)
    if testing.expect_value(t,len(f.loco_events.items),1) {
        testing.expect_value(t,f.loco_events.items[0].to,MODE_SWIMMING)
    }
    loco_test_tick(f,{},300)
    testing.expectf(t,near(head(f),-SWIM_DEFAULT.surface_offset,0.03),"on the surface the head is %v under it",head(f))
    testing.expect(t,abs(loco_velocity(f).y)<0.05)
    // Looking down and forward it dives.
    loco_test_tick(f,{0,0,-1},90,pitch=-60*cmath.RAD_PER_DEG)
    state:=loco_found(f)
    testing.expectf(t,state.head_depth>1 && .Underwater in state.fluid,"dived to %v",state.head_depth)
    // Let go, the water stops it and it rises slowly back to the surface, and floats there.
    rise:f32
    for i:=0;i<1200 && head(f)>0;i+=1 {
        loco_test_tick(f,{})
        if head(f)>0.5 {rise=max(rise,loco_velocity(f).y)}
    }
    testing.expectf(t,rise>0 && rise<0.5,"rises at %v m/s at most",rise)
    loco_test_tick(f,{},240)
    testing.expect_value(t,loco_state(f).mode,MODE_SWIMMING)
    testing.expectf(t,near(head(f),-SWIM_DEFAULT.surface_offset,0.03),"back on the surface, head %v",head(f))
    // To the ledge, and out onto it.
    for i:=0;i<600 && loco_position(f).z>-11.6;i+=1 {loco_test_tick(f,{0,0,-1})}
    loco_test_tick(f,{0,0,-1},1,JUMP)
    testing.expect_value(t,loco_state(f).mode,MODE_FALLING)
    loco_test_tick(f,{0,0,-1},40)
    loco_test_tick(f,{},80)
    state=loco_found(f)
    p:=loco_position(f)
    testing.expectf(t,loco_state(f).mode==MODE_WALKING && state.standing && near(p.y,1.3,0.02),"out at %v in mode %v",p,loco_state(f).mode)
    testing.expect_value(t,state.fluid,phys.Fluid_Flags{})
    testing.expectf(t,near(state.head_depth,-(0.3+1.8),0.02),"head %v",state.head_depth)
}

// Down a slope into a heavy gas (SF6, 6.1 kg/m3) as deep as the sea a swimmer swims in, it walks on with
// its head under: no gas bears it. Its mode goes back to walking if it swam where the fluid turns to a gas.
@(test)
a_swimmer_walks_on_into_a_heavy_gas :: proc(t:^testing.T) {
    f:Loco_Test
    if !loco_test_init(t,&f,{0,0,5},false) {return}
    defer loco_test_destroy(&f)
    loco_test_box(&f,{10,1,10},{0,-1,10})  // a metre under the surface, toward +Z
    loco_test_box(&f,{10,1,10},{0,-4,-10}) // three, toward -Z
    loco_test_sea(&f,1,6.07)
    core.add(&f.swims,f.e,SWIM_DEFAULT)
    loco_test_tick(&f,{},30)
    for _ in 0..<240 {loco_test_tick(&f,{0,0,-1})}
    state:=loco_found(&f)
    testing.expectf(t,loco_state(&f).mode==MODE_WALKING && state.standing,"mode %v",loco_state(&f).mode)
    testing.expectf(t,.Underwater in state.fluid && .Buoyant not_in state.fluid && state.depth>SWIM_DEFAULT.depth,"%v, %v m deep",state.fluid,state.depth)
}

@(test)
without_gravity_a_swimmer_on_the_surface_does_not_climb :: proc(t:^testing.T) {
    loco:=Locomotion_State{mode=MODE_SWIMMING}
    found:phys.Character_State
    found.fluid,found.head_depth,found.depth={.In_Fluid,.Buoyant},-0.25,1.55
    given:=input.Move_Input{buttons=JUMP}
    move:=locomotion_move(&loco,phys.character_default(),WALK_DEFAULT,{},SWIM_DEFAULT,found,1,given,TEST_JUMP,TEST_SPRINT,TEST_CROUCH,{},{},1.0/60)
    testing.expect_value(t,loco.mode,MODE_SWIMMING)
    testing.expect_value(t,loco.move_count,0)
    testing.expect(t,.Float in move.flags)
}

// A swimmer floats to the surface and is driven up and down only in a fluid its state says it is in. The
// state of one just made or placed says none yet: floated then, one that weighs what the water does
// would be thrown up from the deep and go on rising.
@(test)
a_swimmer_floats_and_dives_only_in_a_fluid_it_is_known_to_be_in :: proc(t:^testing.T) {
    Case :: struct {
        name:string,
        fluid:phys.Fluid_Flags,
        head_depth:f32,
        forward:bool,
        floats,dives:bool,
    }
    cases:=[?]Case{
        {"head out",{.In_Fluid},-0.25,false,true,false},
        {"head out, forward",{.In_Fluid},-0.25,true,true,false},
        {"under, still",{.In_Fluid,.Underwater},4,false,false,false},
        {"under, forward",{.In_Fluid,.Underwater},4,true,false,true},
        {"just made or placed",{},0,false,false,false},
        {"just made or placed, forward",{},0,true,false,false},
        {"out of the water",{},-max(f32),false,false,false},
        {"out of the water, forward",{},-max(f32),true,false,false},
    }
    for c in cases {
        loco:=Locomotion_State{mode=MODE_SWIMMING}
        found:phys.Character_State
        found.fluid,found.head_depth=c.fluid,c.head_depth
        given:input.Move_Input
        if c.forward {given.move={0,0,-1}}
        // No Walk: a vehicle of the water, which stays in its mode out of it.
        move:=locomotion_move(&loco,phys.character_default(),nil,{},SWIM_DEFAULT,found,1,given,TEST_JUMP,TEST_SPRINT,TEST_CROUCH,{},{},1.0/60)
        testing.expectf(t,loco.mode==MODE_SWIMMING,"%s: mode %v",c.name,loco.mode)
        testing.expectf(t,(.Float in move.flags)==c.floats && (.Drive_Vertical in move.flags)==c.dives,"%s: flags %v",c.name,move.flags)
        testing.expectf(t,c.dives || move.air.velocity.y==0,"%s: driven up at %v",c.name,move.air.velocity.y)
    }
}

// A motion of a character in a world a setup makes, where it starts.
@(private="file")
Lock_Case :: struct {
    name:string,
    setup:proc(f:^Loco_Test),
    move:[3]f32,
    buttons:input.Action_Mask,
    yaw,pitch:f32,
    launch:[3]f32,
}

@(private="file")
lock_test_ground :: proc(f:^Loco_Test) {loco_test_box(f,{50,1,50},{0,-1,0})}

@(private="file")
lock_test_place :: proc(f:^Loco_Test,at:[3]f32) {core.edit(&f.transforms,f.e).position=at}

// With Linear_Z locked nothing the step does takes a character off its plane, in any motion; without the
// lock each of them moves it along Z.
@(test)
a_character_locked_along_z_stays_in_its_plane_in_every_motion :: proc(t:^testing.T) {
    diagonal:f32=0.25*cmath.PI
    cases:=[?]Lock_Case{
        {name="walk",setup=lock_test_ground,move={1,0,-1}},
        {name="jump",setup=lock_test_ground,move={1,0,-1},buttons=JUMP},
        {name="tilted gravity",move={1,0,0},setup=proc(f:^Loco_Test) {
            lock_test_ground(f)
            f.gravity={0,-9.81,-4}
            lock_test_place(f,{0,3,0})
        }},
        {name="slope",move={1,0,-1},setup=proc(f:^Loco_Test) {
            loco_test_box(f,{20,1,20},{0,-1,0},mm.quat_axis_angle({1,0,0},-20*cmath.RAD_PER_DEG))
            lock_test_place(f,{0,0.5,0})
        }},
        {name="step and slanted wall",move={1,0,0},setup=proc(f:^Loco_Test) {
            lock_test_ground(f)
            loco_test_box(f,{1,0.1,1},{1.5,0.1,0})
            loco_test_box(f,{0.2,1,3},{4,1,0},mm.quat_axis_angle({0,1,0},0.25*cmath.PI))
        }},
        {name="push a box",move={1,0,0},setup=proc(f:^Loco_Test) {
            lock_test_ground(f)
            loco_test_box(f,{0.4,0.4,0.4},{1.2,0.4,0.3},mm.quat_axis_angle({0,1,0},0.25*cmath.PI),phys.RIGID_BODY_DYNAMIC,300)
        }},
        {name="pushed by a box",setup=proc(f:^Loco_Test) {
            lock_test_ground(f)
            box:=loco_test_box(f,{0.3,0.3,0.3},{-2,0.9,2},rigid=phys.RIGID_BODY_DYNAMIC,density=2000)
            phys.set_velocity(&f.requests,box,{6,0,-6})
        }},
        {name="launch",setup=lock_test_ground,launch={3,5,4}},
        {name="overlap",setup=proc(f:^Loco_Test) {
            lock_test_ground(f)
            loco_test_box(f,{0.5,1,0.5},{0,1,0.65})
        }},
        {name="moving platform",setup=proc(f:^Loco_Test) {
            platform:=loco_test_box(f,{3,0.25,3},{0,0.25,0},rigid=phys.RIGID_BODY_KINEMATIC)
            phys.set_velocity(&f.requests,platform,{0.5,0,1},{0,0.8,0})
            lock_test_place(f,{0.5,0.6,0.5})
        }},
        {name="fly",move={0,0,-1},yaw=diagonal,pitch=0.3,setup=proc(f:^Loco_Test) {
            lock_test_ground(f)
            core.add(&f.flights,f.e,FLY_DEFAULT)
            set_mode(&f.loco_requests,f.e,MODE_FLYING)
        }},
        {name="swim",move={0,0,-1},yaw=diagonal,pitch=-0.5,setup=proc(f:^Loco_Test) {
            loco_test_box(f,{50,1,50},{0,-9,0})
            loco_test_sea(f,1)
            lock_test_place(f,{0,-3,0})
            core.add(&f.swims,f.e,SWIM_DEFAULT)
            set_mode(&f.loco_requests,f.e,MODE_SWIMMING)
        }},
    }
    for c in cases {
        for locked in ([2]bool{false,true}) {
            f:=new(Loco_Test)
            defer free(f)
            if !loco_test_init(t,f,{0,0,0},false) {return}
            defer loco_test_destroy(f)
            test_world_settle(&f.w)
            if locked {core.edit(&f.characters,f.e).locks={.Linear_Z}}
            c.setup(f)
            test_world_settle(&f.w)
            start,_:=core.get(&f.transforms,f.e)
            off:f32
            for tick in 0..<150 {
                if tick==20 && c.launch!={} {phys.apply_impulse(&f.requests,f.e,c.launch*phys.character_default().mass)}
                loco_test_tick(f,tick<20?{}:c.move,1,tick<20?{}:c.buttons,c.yaw,c.pitch)
                off=max(off,abs(loco_position(f).z-start.position.z))
            }
            moved:=loco_position(f)-start.position
            if locked {
                testing.expectf(t,off<1e-3,"%s: locked along Z it left its plane by %v",c.name,off)
                testing.expectf(t,abs(loco_velocity(f).z)<1e-6,"%s: velocity %v",c.name,loco_velocity(f))
            } else {
                testing.expectf(t,off>0.05,"%s: without the lock it moves along Z, only %v here",c.name,off)
            }
            testing.expectf(t,abs(moved.x)+abs(moved.y)<1e3,"%s: %v",c.name,moved)
        }
    }
}

@(test)
a_place_without_rest_keeps_velocity_and_replaces_the_old_ground_and_facing :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{0,0,-1},30)
    before:=loco_velocity(f)
    testing.expect(t,loco_found(f).standing && before.z < -1)
    placer:=core.Placer{&f.transforms,core.read(&f.parents),&f.places,nil}
    turned:=mm.quat_axis_angle({0,1,0},1)
    testing.expect(t,core.place(placer,f.e,{0,8,0},turned))
    loco_test_tick(f,{})
    state:=loco_state(f)
    testing.expect(t,state.mode==MODE_FALLING && near(state.yaw,1,1e-4))
    // Without a move it starts to brake what it walked, a tick of it.
    testing.expect(t,!loco_found(f).standing && near(loco_velocity(f).z,before.z,.05+WALK_DEFAULT.air_braking/60))
}

// A place that turns the way a walker was going, as a portal's, leaves it
// going the turned way at the speed it had on the tick it takes the place.
@(test)
a_place_that_turns_carries_the_velocity_turned :: proc(t:^testing.T) {
    cases:=[]struct{name:string,yaw:f32,layered:bool}{
        {"a quarter turn",cmath.PI/2,false},
        {"a half turn",cmath.PI,false},
        {"a quarter turn with a layered move",cmath.PI/2,true},
    }
    for c in cases {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{0,0,-1},40)
        if c.layered {
            add_move(&f.loco_requests,f.e,{velocity={0,0,-3},ticks=60})
            loco_test_tick(f,{0,0,-1},10)
        }
        before:=loco_velocity(f)
        testing.expectf(t,before.z< -2,"%s: it walks at %v",c.name,before)
        turn:=mm.quat_axis_angle({0,1,0},c.yaw)
        placer:=core.Placer{&f.transforms,core.read(&f.parents),&f.places,nil}
        testing.expect(t,core.place(placer,f.e,loco_position(f)+{10,0,10},turn,turn=turn))
        loco_test_tick(f,{0,0,-1},yaw=c.yaw)
        want,got:=mm.quat_rotate(turn,before),loco_velocity(f)
        testing.expectf(t,linalg.length(got-want)<0.15,"%s: it goes at %v, not at %v",c.name,got,want)
        loco_test_tick(f,{0,0,-1},10,yaw=c.yaw)
        got=loco_velocity(f)
        testing.expectf(t,linalg.length(got-want)<0.3,"%s: ten ticks later it goes at %v, not at %v",c.name,got,want)
    }
    // Falling straight down into a floor portal whose exit stands in a wall: air velocity turns horizontal without air-control drag from stale velocity.
    {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,8,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{},30)
        before:=loco_velocity(f)
        testing.expectf(t,before.y< -4 && loco_state(f).mode==MODE_FALLING,"it falls at %v",before)
        turn:=mm.quat_axis_angle({1,0,0},cmath.PI/2)
        placer:=core.Placer{&f.transforms,core.read(&f.parents),&f.places,nil}
        testing.expect(t,core.place(placer,f.e,{0,4,0},1,turn=turn))
        loco_test_tick(f,{0,0,-1})
        got:=loco_velocity(f)
        want:=mm.quat_rotate(turn,before)
        testing.expectf(t,abs(got.z-want.z)<0.25 && abs(got.x)<0.1,"floor-to-wall exit velocity %v, want z near %v",got,want.z)
    }
}

@(test)
blocked_steering_stays_within_character_traction :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_box(f,{1,2,.15},{0,1,-.55})
    loco_test_tick(f,{},20)
    add_move(&f.loco_requests,f.e,{velocity={0,0,-6},ticks=30})
    loco_test_tick(f,{0,0,-1},20)
    move,_:=core.get(&f.moves,f.e)
    character,_:=core.get(&f.characters,f.e)
    testing.expect(t,loco_found(f).wall_normal.z>0.9)
    testing.expect(t,move.value.ground.force>0 && move.value.ground.force<=character.traction_force)
    testing.expect(t,move.value.air.force<=character.traction_force)
}

@(test)
derived_rows_follow_their_character_and_mode_owners :: proc(t:^testing.T) {
    for removed in ([3]string{"walk","character","collider"}) {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{})
        testing.expect(t,!core.has(&f.slide_states,f.e),"simple walkers have no slide row")
        core.add(&f.slides,f.e,SLIDE_DEFAULT)
        loco_test_tick(f,{})
        testing.expect(t,core.has(&f.slide_states,f.e) && core.has(&f.character_states,f.e))
        switch removed {
        case "walk": core.remove(&f.walks,f.e)
        case "character": core.remove(&f.characters,f.e)
        case "collider": core.remove(&f.colliders,f.e)
        }
        loco_test_tick(f,{})
        testing.expect(t,!core.has(&f.loco_states,f.e) && !core.has(&f.slide_states,f.e))
        // Its Move_Input is what a seat or a game wrote: locomotion leaves it.
        testing.expect(t,core.has(&f.inputs,f.e) && !core.has(&f.moves,f.e))
        testing.expect_value(t,core.has(&f.character_states,f.e),removed=="walk")
    }
}

@(test)
runtime_speed_and_suspension_leave_authored_character_and_walk_intact :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{0,0,-1},45)
    testing.expect(t,near(loco_velocity(f).z,-WALK_DEFAULT.max_speed,.05))
    set_speed_scale(&f.loco_requests,f.e,.5)
    loco_test_tick(f,{0,0,-1},30)
    testing.expect(t,near(loco_velocity(f).z,-WALK_DEFAULT.max_speed*.5,.05))
    set_speed_scale(&f.loco_requests,f.e,0)
    loco_test_tick(f,{0,0,-1},30)
    testing.expect(t,near(loco_velocity(f).z,0,.05))

    set_speed_scale(&f.loco_requests,f.e,1)
    placer:=core.Placer{&f.transforms,core.read(&f.parents),&f.places,nil}
    home:=[3]f32{0,5,0}
    testing.expect(t,core.place(placer,f.e,home,at_rest=true))
    for _ in 0..<20 {
        suspend_tick(&f.loco_requests,f.e)
        loco_test_tick(f,{0,0,-1})
    }
    testing.expect_value(t,loco_position(f),home)
    testing.expect_value(t,loco_velocity(f),[3]f32{})
    // Suspended it collides with nothing, but a ray (a bullet) still hits it; a query of a move does not.
    physics:=core.ref(&f.state)
    shot,hit:=phys.raycast(physics,home+{0,1,2},{0,0,-1},4)
    testing.expect(t,hit && shot.entity==f.e)
    moving:=phys.QUERY_FILTER_DEFAULT
    moving.solid=true
    _,blocked:=phys.raycast(physics,home+{0,1,2},{0,0,-1},4,filter=moving)
    testing.expect(t,!blocked)
    move,_:=core.get(&f.moves,f.e)
    testing.expect(t,.Ghosted in move.value.flags && move.value.ground.force==0 && move.value.air.force==0)

    loco_test_tick(f,{0,0,-1})
    move,_=core.get(&f.moves,f.e)
    testing.expect(t,!loco_state(f).suspended && .Ghosted not_in move.value.flags)
    _,blocked=phys.raycast(physics,home+{0,1,2},{0,0,-1},4,filter=moving)
    testing.expect(t,blocked)
    loco_test_tick(f,{0,0,-1},7)
    testing.expect(t,loco_velocity(f).y < -.5 && loco_velocity(f).z < -.2)
    position:=loco_position(f)
    returned,solid:=phys.raycast(physics,position+{0,1,2},{0,0,-1},4)
    testing.expect(t,solid && returned.entity==f.e)
    walk,_:=core.get(&f.walks,f.e)
    authored:=WALK_DEFAULT
    authored.turn_speed=0
    testing.expect_value(t,walk,authored)
    testing.expect(t,core.has(&f.characters,f.e) && core.has(&f.colliders,f.e))
}

@(test)
world_velocity_steers_on_spawn_tick_without_seat_input :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    e:=loco_test_walker(f,{3,0,0})
    testing.expect(t,input.move_set(&f.inputs,{},e,{move={2,0,0},look_yaw=-cmath.PI/2,world_velocity=true}))
    loco_test_tick(f,{})
    move,_:=core.get(&f.moves,e)
    testing.expect(t,move.value.ground.velocity.x>0 && near(move.value.yaw,-cmath.PI/2,1e-4))
}

// Runtime jump_scale and acceleration_scale requests scale jump velocity and acceleration without
// altering the authored Walk, survive placed.at_rest, and reject invalid numbers.
@(test)
runtime_jump_and_acceleration_scales_apply_without_editing_walk :: proc(t:^testing.T) {
    Jump_Case :: struct {scale,apex:f32,leaves_ground:bool}
    for c in ([]Jump_Case{
        {scale=1.0,apex=WALK_DEFAULT.jump_height,leaves_ground=true},
        {scale=1.2,apex=WALK_DEFAULT.jump_height*1.44,leaves_ground=true},
        {scale=0.5,apex=WALK_DEFAULT.jump_height*0.25,leaves_ground=true},
        {scale=0.0,apex=0,leaves_ground=false},
    }) {
        f:=new(Loco_Test);defer free(f)
        if !loco_test_init(t,f,{0,0,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{},30)
        set_jump_scale(&f.loco_requests,f.e,c.scale)
        apex:f32
        left:=false
        for i in 0..<140 {
            loco_test_tick(f,{},1,JUMP)
            apex=max(apex,loco_position(f).y)
            if i==5 && loco_state(f).mode==MODE_FALLING {left=true}
        }
        testing.expect_value(t,left,c.leaves_ground)
        testing.expectf(t,near(apex,c.apex,max(0.05*c.apex,0.02)),"jump_scale %v apex %v, want %v",c.scale,apex,c.apex)
        testing.expect_value(t,loco_state(f).jump_scale,c.scale)
        testing.expect_value(t,f.problems.count,0)
    }

    Accel_Case :: struct {scale:f32}
    for c in ([]Accel_Case{{scale=1.0},{scale=3.0},{scale=0.5}}) {
        f:=new(Loco_Test);defer free(f)
        if !loco_test_init(t,f,{0,0,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{},30)
        set_acceleration_scale(&f.loco_requests,f.e,c.scale)
        accel:=WALK_DEFAULT.acceleration*c.scale
        ticks:=int(cmath.ceil(WALK_DEFAULT.max_speed/(accel/60)-1e-3))
        loco_test_tick(f,{0,0,-1},ticks-1)
        testing.expectf(t,-loco_velocity(f).z<WALK_DEFAULT.max_speed-0.05,"accel_scale %v short a tick early: %v",c.scale,loco_velocity(f))
        loco_test_tick(f,{0,0,-1},1)
        testing.expectf(t,near(-loco_velocity(f).z,WALK_DEFAULT.max_speed,0.05),"accel_scale %v reaches max_speed in %d ticks: %v",c.scale,ticks,loco_velocity(f))
        braking:=WALK_DEFAULT.braking*c.scale
        state:=loco_state(f)
        testing.expectf(t,near(state.acceleration,accel,1e-3) && near(state.braking,braking,1e-3),"accel_scale %v publishes accel %v and braking %v",c.scale,state.acceleration,state.braking)
        testing.expect_value(t,f.problems.count,0)
    }

    // Invalid scales are reported and ignored; valid ones survive place(at_rest=true) and leave Walk untouched.
    f:=new(Loco_Test);defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    loco_test_tick(f,{},10)
    set_jump_scale(&f.loco_requests,f.e,1.5)
    set_acceleration_scale(&f.loco_requests,f.e,2.5)
    loco_test_tick(f,{})
    for bad in ([]f32{-1,cmath.nan_f32(),cmath.inf_f32(1),JUMP_SCALE_MAX+1}) {
        set_jump_scale(&f.loco_requests,f.e,bad)
        set_acceleration_scale(&f.loco_requests,f.e,bad)
    }
    loco_test_tick(f,{})
    testing.expect(t,core.problem_find(&f.problems,f.e,"locomotion.request")!=nil)
    testing.expect_value(t,loco_state(f).jump_scale,f32(1.5))
    testing.expect_value(t,loco_state(f).acceleration_scale,f32(2.5))
    placer:=core.Placer{&f.transforms,core.read(&f.parents),&f.places,nil}
    testing.expect(t,core.place(placer,f.e,{0,0,0},at_rest=true))
    loco_test_tick(f,{})
    testing.expect_value(t,loco_state(f).jump_scale,f32(1.5))
    testing.expect_value(t,loco_state(f).acceleration_scale,f32(2.5))
    walk,_:=core.get(&f.walks,f.e)
    authored:=WALK_DEFAULT
    authored.turn_speed=0
    testing.expect_value(t,walk,authored)
}

// One launch request throws a walker: it leaves the ground with the velocity it was given (added, or in
// place of its own with Override), keeps it across the drive of its walk and falls without a coyote
// jump, where set_mode, a layered move and a velocity of the physics took three requests that fought.
@(test)
a_launch_throws_a_walker_that_keeps_its_velocity_and_cannot_coyote_jump :: proc(t:^testing.T) {
    g:=f32(9.81)/60
    cases:=[?]struct{name:string,walk:[3]f32,velocity:[3]f32,mix:Move_Mix,after:[3]f32}{
        {"added to a walk",{0,0,-1},{6,4,0},.Additive,{6,4,-5}},
        {"in place of a walk",{0,0,-1},{6,4,0},.Override,{6,4,0}},
        {"from rest",{},{0,7,3},.Additive,{0,7,3}},
    }
    for c in cases {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,c.walk,60)
        testing.expectf(t,loco_state(f).mode==MODE_WALKING,"%s: walks",c.name)
        launch(&f.loco_requests,f.e,c.velocity,c.mix)
        // What steers the walk asks nothing more of it in the air.
        loco_test_tick(f,{})
        v:=loco_velocity(f)
        want:=c.after-{0,g,0}
        testing.expectf(t,linalg.length(v-want)<0.3,"%s: %v after the launch, not %v",c.name,v,want)
        state:=loco_state(f)
        testing.expectf(t,state.mode==MODE_FALLING && state.jumped && state.launch.ticks==0,"%s: %v",c.name,state.mode)
        loco_test_tick(f,{},1,JUMP)
        testing.expectf(t,loco_velocity(f).y<v.y,"%s: jumped in the air to %v",c.name,loco_velocity(f).y)
        testing.expectf(t,f.problems.count==0,"%s: problems",c.name)
    }
}

// In the air without a move a walker brakes at its air_braking, down to what its walk did not make: a
// launch, an impulse and the floor it jumped from keep theirs. With 0 it keeps all, whatever its control.
@(test)
a_walker_brakes_in_the_air_only_the_velocity_its_walk_made :: proc(t:^testing.T) {
    Gift :: enum {None,Launch,Impulse,Floor}
    cases:=[?]struct{name:string,braking:f32,gift:Gift,after,end:[3]f32}{
        // 12 m/s2 for a quarter of a second, then until it stops.
        {"a jump at a run",WALK_DEFAULT.air_braking,.None,{0,0,-2},{}},
        {"no braking in the air",0,.None,{0,0,-5},{0,0,-5}},
        {"a launch aside",WALK_DEFAULT.air_braking,.Launch,{6,0,-2},{6,0,0}},
        {"an impulse aside",WALK_DEFAULT.air_braking,.Impulse,{6,0,-2},{6,0,0}},
        {"a floor that moves aside",WALK_DEFAULT.air_braking,.Floor,{3,0,-2},{3,0,0}},
    }
    for c in cases {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0,0},false) {return}
        defer loco_test_destroy(f)
        floor:=loco_test_box(f,{50,1,50},{0,-1,0})
        loco_test_tick(f,{},10)
        walk:=core.edit(&f.walks,f.e)
        walk.air_braking,walk.jump_height=c.braking,4
        if c.gift==.Floor {core.edit(&f.colliders,floor).surface_speed={3,0,0}}
        loco_test_tick(f,{0,0,-1},60)
        loco_test_tick(f,{0,0,-1},2,JUMP)
        #partial switch c.gift {
        case .Launch:  launch(&f.loco_requests,f.e,{6,0,0})
        case .Impulse: phys.apply_impulse(&f.requests,f.e,[3]f32{6,0,0}*phys.character_default().mass)
        }
        loco_test_tick(f,{},15,JUMP)
        v:=loco_velocity(f);v.y=0
        testing.expectf(t,linalg.length(v-c.after)<0.45,"%s: %v a quarter of a second later, not %v",c.name,v,c.after)
        loco_test_tick(f,{},18,JUMP)
        v=loco_velocity(f);v.y=0
        testing.expectf(t,!loco_found(f).standing && linalg.length(v-c.end)<0.15,"%s: %v in the end, not %v",c.name,v,c.end)
    }
}

// Off a ramp, what it brakes in the air is its way over the ground: it rises and falls as one that brakes nothing.
@(test)
a_walker_off_a_ramp_brakes_across_and_not_up :: proc(t:^testing.T) {
    rise:[2]f32
    for braking,i in ([2]f32{0,WALK_DEFAULT.air_braking}) {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0.5,0},false) {return}
        defer loco_test_destroy(f)
        loco_test_box(f,{20,1,60},{0,-1,0},mm.quat_axis_angle({1,0,0},0.4))
        loco_test_tick(f,{},10)
        core.edit(&f.walks,f.e).air_braking=braking
        loco_test_tick(f,{0,0,-1},60)
        testing.expect(t,loco_found(f).standing && loco_velocity(f).y>0.5)
        loco_test_tick(f,{0,0,-1},2,JUMP)
        loco_test_tick(f,{},12,JUMP)
        testing.expect(t,!loco_found(f).standing)
        rise[i]=loco_velocity(f).y
    }
    testing.expectf(t,abs(rise[0]-rise[1])<0.02,"%v",rise)
}

@(test)
a_walker_settles_on_the_first_probe_and_reports_only_real_landings :: proc(t:^testing.T) {
    Case :: struct {height:f32,first:Locomotion_Mode}
    for c in ([?]Case{{0,MODE_WALKING},{2,MODE_FALLING}}) {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,c.height,0}) {return}
        defer loco_test_destroy(f)
        loco_test_tick(f,{})
        testing.expect_value(t,loco_state(f).mode,c.first)
        testing.expect_value(t,loco_found(f).standing,c.first==MODE_WALKING)
        testing.expect_value(t,len(f.loco_events.items),0)
        for tick:=2;tick<=90 && !loco_found(f).standing;tick+=1 {
            loco_test_tick(f,{})
            changes:=f.loco_events.items[:]
            if loco_found(f).standing {
                testing.expect_value(t,loco_state(f).mode,MODE_WALKING)
                if testing.expect_value(t,len(changes),1) {
                    testing.expect_value(t,changes[0],Locomotion_Event{f.e,MODE_FALLING,MODE_WALKING})
                }
            } else {
                testing.expect_value(t,loco_state(f).mode,MODE_FALLING)
                testing.expect_value(t,len(changes),0)
            }
        }
        testing.expect(t,loco_found(f).standing)
        loco_test_tick(f,{})
        testing.expect_value(t,len(f.loco_events.items),0)
        loco_test_tick(f,{},1,JUMP)
        testing.expect(t,loco_state(f).jumped && !loco_found(f).standing)
        if testing.expect_value(t,len(f.loco_events.items),1) {
            testing.expect_value(t,f.loco_events.items[0],Locomotion_Event{f.e,MODE_WALKING,MODE_FALLING})
        }
    }
}

// Every change of the mode of a Character is one Locomotion_Event from the mode it left, on the tick
// it changes and only then: its first sight is none, and the room of the log, kept for the ticks of
// a frame and the characters there are, does not grow in stable ticks.
@(test)
each_mode_change_is_one_locomotion_event_from_the_mode_it_left :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0.5,0}) {return}
    defer loco_test_destroy(f)
    events:=&f.loco_events
    Phase :: struct {name:string,ticks:int,buttons:input.Action_Mask,changes:[][2]Locomotion_Mode}
    room:=-1
    for p in ([]Phase{
        {"it lands",40,0,{{MODE_FALLING,MODE_WALKING}}},
        {"it stands",30,0,{}},
        {"crouch held",10,CROUCH,{{MODE_WALKING,MODE_CROUCHING}}},
        {"crouch let go",10,0,{{MODE_CROUCHING,MODE_WALKING}}},
        {"a jump held",90,JUMP,{{MODE_WALKING,MODE_FALLING},{MODE_FALLING,MODE_WALKING}}},
    }) {
        seen:[dynamic][2]Locomotion_Mode
        defer delete(seen)
        for _ in 0..<p.ticks {
            loco_test_tick(f,{},1,p.buttons)
            for e in events.items {
                testing.expectf(t,e.entity==f.e,"%s: an event of %v",p.name,e.entity)
                append(&seen,[2]Locomotion_Mode{e.from,e.to})
            }
            if room<0 {room=cap(events.items)}
        }
        testing.expectf(t,len(seen)==len(p.changes),"%s: %v, not %v",p.name,seen[:],p.changes)
        for change,i in p.changes {
            if i<len(seen) {testing.expectf(t,seen[i]==change,"%s: change %d is %v, not %v",p.name,i,seen[i],change)}
        }
    }
    testing.expectf(t,room>0 && cap(events.items)==room,"the log kept its room %d: %d",room,cap(events.items))
    testing.expect_value(t,events.lost,0)
    testing.expect_value(t,f.problems.count,0)
}

@(test)
layered_priority_and_finish_repeat_each_tick_after_rollback :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,5,0},false) {return}
    defer loco_test_destroy(f)
    core.add(&f.flights,f.e,Fly{speed=8})
    set_mode(&f.loco_requests,f.e,MODE_FLYING)
    add_move(&f.loco_requests,f.e,{priority=7,velocity={0,0,8},ticks=3,mix=.Override,turn=3})
    add_move(&f.loco_requests,f.e,{priority=7,velocity={6,8,0},ticks=4,mix=.Override,turn=1,
        finish_velocity=.Clamp,finish_speed=5})
    add_move(&f.loco_requests,f.e,{priority=-1,velocity={0,0,1},ticks=2,mix=.Override,turn=5,
        finish_velocity=.Zero})
    add_move(&f.loco_requests,f.e,{priority=8,velocity={0,0,1},ticks=1,turn=1})
    loco_test_tick(f,{})
    drive,_:=core.get(&f.moves,f.e)
    testing.expect_value(t,drive.value.air.velocity,[3]f32{6,8,1})
    testing.expect(t,near(loco_state(f).yaw,2.0/60,.001))
    snapshot:=new(Loco_World)
    defer free(snapshot)
    if !test_world_init(t,snapshot) {return}
    defer test_world_destroy(snapshot)
    if !testing.expect(t,test_world_copy(snapshot,&f.w)) {return}
    hash :: proc(f:^Loco_Test) -> u64 {return core.world_state_hash(&f.w,&f.made_of)}
    initial:=hash(f)
    winner:=&core.edit(&f.loco_states,f.e).moves[2]
    winner.priority+=1
    testing.expect(t,hash(f)!=initial)
    winner.priority-=1
    winner.finish_velocity=.Zero
    testing.expect(t,hash(f)!=initial)
    winner.finish_velocity=.Clamp
    winner.finish_speed+=1
    testing.expect(t,hash(f)!=initial)
    winner.finish_speed-=1
    testing.expect_value(t,hash(f),initial)
    hashes:[5]u64
    for &value,i in hashes {
        loco_test_tick(f,{})
        expected:=[3]f32{6,8,0} if i<3 else [3]f32{3,4,0}
        testing.expectf(t,linalg.length(loco_velocity(f)-expected)<.01,"tick %d: %v",i,loco_velocity(f))
        if i==0 {testing.expect_value(t,loco_state(f).finish_velocity,Finish_Velocity.Preserve)}
        value=hash(f)
    }
    if !testing.expect(t,test_world_copy(&f.w,snapshot)) {return}
    testing.expect_value(t,hash(f),initial)
    for value,i in hashes {
        loco_test_tick(f,{},resimulating=true)
        testing.expectf(t,hash(f)==value,"replayed tick %d",i)
    }
}

@(test)
a_ghost_claim_expires_and_only_unmasked_layers_can_ghost :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,5,0},false) {return}
    defer loco_test_destroy(f)
    claim_mode(&f.loco_requests,f.e,Locomotion_Mode(16),{value={flags={.Ghosted}}})
    loco_test_tick(f,{})
    drive,_:=core.get(&f.moves,f.e)
    testing.expect(t,.Ghosted in drive.value.flags)
    add_move(&f.loco_requests,f.e,{ticks=2,no_collide=true,velocity={6,0,0}})
    add_move(&f.loco_requests,f.e,{ticks=1,mix=.Override})
    loco_test_tick(f,{})
    drive,_=core.get(&f.moves,f.e)
    testing.expect(t,.Ghosted not_in drive.value.flags && loco_state(f).mode==MODE_FALLING)
    loco_test_tick(f,{})
    drive,_=core.get(&f.moves,f.e)
    testing.expect(t,.Ghosted in drive.value.flags && near(loco_position(f).x,.1,.001))
    loco_test_tick(f,{})
    testing.expect(t,near(loco_velocity(f).x,0,.001))
}

@(test)
a_world_tick_move_expires_while_slowed_or_suspended :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,5,0},false) {return}
    defer loco_test_destroy(f)
    core.add(&f.paces,f.e,core.Own_Pace{rate=.25})
    for held in ([2]bool{true,false}) {
        if held {suspend_tick(&f.loco_requests,f.e)}
        add_move(&f.loco_requests,f.e,{velocity={24,0,0},ticks=1,mix=.Override,
            no_collide=true,world_ticks=true,finish_velocity=.Zero})
        loco_test_tick(f,{})
        testing.expect_value(t,loco_state(f).move_count,u32(0))
        testing.expect(t,near(loco_position(f).x,0 if held else .1,.001))
    }
    loco_test_tick(f,{})
    move,_:=core.get(&f.moves,f.e)
    testing.expect(t,.Ghosted not_in move.value.flags && near(loco_velocity(f).x,0,.001))
}

@(test)
an_additive_ghost_keeps_the_incoming_air_velocity :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,5,0},false) {return}
    defer loco_test_destroy(f)
    launch(&f.loco_requests,f.e,{3,4,0},.Override)
    loco_test_tick(f,{})
    before:=loco_velocity(f)
    added:=[3]f32{7,-2,0}
    add_move(&f.loco_requests,f.e,{velocity=added,ticks=2,no_collide=true})
    loco_test_tick(f,{},2)
    testing.expect(t,linalg.length(loco_velocity(f)-before-added)<.001)
    loco_test_tick(f,{})
    testing.expect(t,linalg.length(loco_velocity(f)-before-f.gravity/60)<.001)
}

@(test)
ghost_layers_cross_a_wall_and_finish_identically_after_rollback :: proc(t:^testing.T) {
    Case :: struct {policy:Finish_Velocity,speed:f32,remove:bool}
    for c in ([]Case{{.Preserve,60,false},{.Zero,0,false},{.Clamp,5,false},{.Clamp,5,true}}) {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,5,0},false) {return}
        defer loco_test_destroy(f)
        loco_test_box(f,{.1,2,2},{1,5,0})
        core.add(&f.flights,f.e,Fly{speed=8})
        set_mode(&f.loco_requests,f.e,MODE_FLYING)
        add_move(&f.loco_requests,f.e,{velocity={60,0,0},ticks=4 if c.remove else 2,id=7,
            mix=.Override,no_collide=true,finish_velocity=c.policy,finish_speed=5})
        loco_test_tick(f,{})
        testing.expect(t,near(loco_position(f).x,1,.001) && near(loco_velocity(f).x,60,.001))
        testing.expect_value(t,f.state.stats.teleports,u64(0))
        testing.expect_value(t,len(f.jumps.queue.items),0)
        snapshot:=new(Loco_World)
        defer free(snapshot)
        if !test_world_init(t,snapshot) {return}
        defer test_world_destroy(snapshot)
        if !testing.expect(t,test_world_copy(snapshot,&f.w)) {return}
        hash:u64
        for replay in ([]bool{false,true}) {
            if replay && !test_world_copy(&f.w,snapshot) {testing.expect(t,false);return}
            loco_test_tick(f,{},resimulating=replay)
            drive,_:=core.get(&f.moves,f.e)
            testing.expect(t,.Ghosted in drive.value.flags && near(loco_position(f).x,2,.001))
            testing.expect(t,near(loco_velocity(f).x,60,.001))
            testing.expect(t,!loco_state(f).placed && !loco_state(f).jumped)
            testing.expect_value(t,f.state.stats.teleports,u64(0))
            // net_jumps increments the replicated Pose.jump only for queued jumps.
            testing.expect_value(t,len(f.jumps.queue.items),0)
            if c.remove {remove_moves(&f.loco_requests,f.e,7)}
            loco_test_tick(f,{},resimulating=replay)
            drive,_=core.get(&f.moves,f.e)
            testing.expectf(t,.Ghosted not_in drive.value.flags && near(loco_velocity(f).x,c.speed,.01),
                "%v: %v",c,loco_velocity(f))
            current:=core.world_state_hash(&f.w,&f.made_of)
            if replay {testing.expect_value(t,current,hash)} else {hash=current}
        }
    }
}

@(test)
a_layer_finishes_after_its_last_tick_or_on_removal :: proc(t:^testing.T) {
    Case :: struct {policy:Finish_Velocity,limit,speed:f32,remove:bool}
    for c in ([]Case{{.Preserve,0,10,false},{.Clamp,5,5,false},{.Clamp,12,10,false},
        {.Zero,0,0,false},{.Zero,0,0,true}}) {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,5,0},false) {return}
        defer loco_test_destroy(f)
        core.add(&f.flights,f.e,Fly{speed=8})
        set_mode(&f.loco_requests,f.e,MODE_FLYING)
        add_move(&f.loco_requests,f.e,{velocity={6,8,0},ticks=5 if c.remove else 2,id=7,
            mix=.Override,finish_velocity=c.policy,finish_speed=c.limit})
        loco_test_tick(f,{},2)
        testing.expectf(t,near(linalg.length(loco_velocity(f)),10,.01),"%v: full last tick",c)
        if c.remove {remove_moves(&f.loco_requests,f.e,7)}
        loco_test_tick(f,{})
        testing.expectf(t,near(linalg.length(loco_velocity(f)),c.speed,.01),"%v: %v",c,loco_velocity(f))
        testing.expect_value(t,loco_state(f).finish_velocity,Finish_Velocity.Preserve)
        // An opposing current can reverse the body. Finish the velocity it carries
        // after the current drops out, without subtracting that current twice.
        add_move(&f.loco_requests,f.e,{velocity={-6,0,0},ticks=1,mix=.Override})
        add_move(&f.loco_requests,f.e,{velocity={8,0,0},ticks=1,finish_velocity=c.policy,
            finish_speed=c.limit})
        loco_test_tick(f,{})
        testing.expect(t,near(loco_velocity(f).x,2,.01))
        loco_test_tick(f,{})
        testing.expectf(t,near(loco_velocity(f).x,-min(c.speed,6),.01),"%v: %v",c,loco_velocity(f))
        add_move(&f.loco_requests,f.e,{ticks=1,finish_velocity=.Clamp,finish_speed=-1})
        loco_test_tick(f,{})
        testing.expect(t,core.problem_find(&f.problems,f.e,"locomotion.request")!=nil)
    }
}

@(test)
only_explicit_finishes_compete_and_an_override_takes_the_whole_next_drive :: proc(t:^testing.T) {
    Case :: struct {policy:Finish_Velocity,remove,chain:bool}
    for c in ([]Case{{.Zero,false,false},{.Clamp,false,false},{.Zero,true,false},
        {.Clamp,true,false},{.Zero,false,true},{.Clamp,true,true}}) {
        f:=new(Loco_Test);defer free(f)
        if !loco_test_init(t,f,{0,5,0},false) {return}
        defer loco_test_destroy(f)
        core.add(&f.flights,f.e,Fly{speed=8})
        set_mode(&f.loco_requests,f.e,MODE_FLYING)
        loco_test_tick(f,{})
        ticks:=u32(2) if c.remove else 1
        add_move(&f.loco_requests,f.e,{velocity={10,0,0},ticks=ticks,id=1,
            mix=.Override,finish_velocity=c.policy,finish_speed=3})
        add_move(&f.loco_requests,f.e,{velocity={0,1,0},ticks=ticks,id=2,priority=8})
        loco_test_tick(f,{})
        if c.remove {
            remove_moves(&f.loco_requests,f.e,1)
            remove_moves(&f.loco_requests,f.e,2)
        }
        want:=[3]f32{3,0,0} if c.policy==.Clamp else [3]f32{}
        if c.chain {
            want={0,0,-7}
            add_move(&f.loco_requests,f.e,{velocity=want,ticks=1,mix=.Override})
        }
        loco_test_tick(f,{})
        testing.expectf(t,linalg.length(loco_velocity(f)-want)<.01,"%v: %v",c,loco_velocity(f))
        testing.expect_value(t,loco_state(f).finish_velocity,Finish_Velocity.Preserve)
    }
    for c in ([]struct{priority:i16,policy,want:Finish_Velocity}{
        {2,.Zero,.Clamp},{3,.Zero,.Zero},{3,.Clamp,.Clamp},
    }) {
        for order in ([]bool{true,false}) {
            state:Locomotion_State
            move_insert(&state,{id=1,priority=3,ticks=1,finish_velocity=.Clamp,finish_speed=4})
            move_insert(&state,{id=2,priority=c.priority,ticks=1,finish_velocity=c.policy,finish_speed=2})
            moves_remove(&state,1 if order else 2)
            moves_remove(&state,2 if order else 1)
            testing.expect_value(t,state.finish_velocity,c.want)
            if c.want==.Clamp {testing.expect_value(t,state.finish_speed,4 if c.priority==2 else 2)}
        }
    }
}

@(test)
a_saved_character_continues_its_mode_and_layers_when_physics_rebuilds :: proc(t:^testing.T) {
    for mode in ([?]Locomotion_Mode{MODE_WALKING,MODE_FALLING,MODE_SWIMMING,MODE_MANTLING,MODE_SLIDING,MODE_FLYING}) {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{},mode!=MODE_SWIMMING) {return}
        defer loco_test_destroy(f)
        core.add(&f.ids,f.e,{7})
        switch mode {
        case MODE_MANTLING:
            core.add(&f.mantles,f.e,MANTLE_DEFAULT)
            loco_test_box(f,{2,.9,.5},{0,.9,-1.3})
            loco_test_tick(f,{},30)
            loco_test_tick(f,{},1,JUMP)
            loco_test_tick(f,{},8)
        case MODE_SLIDING:
            core.add(&f.slides,f.e,SLIDE_DEFAULT)
            loco_test_tick(f,{0,0,-1},40)
            loco_test_tick(f,{0,0,-1},3,CROUCH)
        case MODE_SWIMMING:
            loco_test_sea(f,5)
            core.add(&f.swims,f.e,SWIM_DEFAULT)
            loco_test_tick(f,{0,0,-1},5)
        case MODE_FLYING:
            core.add(&f.flights,f.e,FLY_DEFAULT)
            set_mode(&f.loco_requests,f.e,mode)
            suspend_tick(&f.loco_requests,f.e)
            mount:=core.create(&f.entities)
            core.add(&f.ids,mount,{8})
            core.add(&f.mounts,mount,{rider=f.e})
        case MODE_WALKING,MODE_FALLING: loco_test_tick(f,{},20)
        }
        set_gravity_scale(&f.loco_requests,f.e,.75)
        set_speed_scale(&f.loco_requests,f.e,.5)
        // An override drives the walker airborne on its first tick.
        if mode==MODE_FALLING || mode==MODE_FLYING {
            add_move(&f.loco_requests,f.e,{velocity={7,0,0},ticks=4,id=9,priority=5,
                mix=.Override,finish_velocity=.Zero})
        }
        loco_test_tick(f,{})
        before,ground,velocity:=loco_state(f),loco_found(f),loco_velocity(f)
        climb:=mantle_state(f)
        slide,_:=core.get(&f.slide_states,f.e)
        testing.expect_value(t,before.mode,mode)
        out:serial.Writer
        serial.writer_init(&out)
        defer serial.writer_destroy(&out)
        ref:=test_world_ref(&f.w)
        if !testing.expect_value(t,save.capture(ref,nil,context.allocator,&out),save.Error.None) {return}
        loco_test_tick(f,{})
        next:=loco_state(f)
        loco_test_tick(f,{},5)
        app:=host.App{info=ref.info,allocator=context.allocator}
        defer delete(app.worlds)
        if !testing.expect_value(t,save.restore(ref,&app,serial.writer_bytes(&out)),save.Error.None) {return}
        f.e=core.entity_of(&f.entities,7)
        before.suspended,before.claimed=false,false // tick requests are not saved
        testing.expect_value(t,loco_state(f),before)
        testing.expect_value(t,loco_found(f),ground)
        testing.expect_value(t,loco_velocity(f),velocity)
        testing.expect_value(t,mantle_state(f),climb)
        saved_slide,_:=core.get(&f.slide_states,f.e)
        testing.expect_value(t,saved_slide,slide)
        loco_test_tick(f,{})
        testing.expect_value(t,loco_state(f),next)
        switch mode {
        case MODE_FALLING:
            testing.expect_value(t,loco_state(f).moves[0].ticks,u32(2))
            loco_test_tick(f,{},3)
            testing.expect(t,abs(loco_velocity(f).x)<.01)
        case MODE_MANTLING:
            testing.expect(t,mantle_state(f).time>climb.time)
            loco_test_tick(f,{},55)
            testing.expect(t,loco_found(f).standing && near(loco_position(f).y,1.8,.05))
        case MODE_FLYING:
            mount,ok:=core.get(&f.mounts,core.entity_of(&f.entities,8))
            testing.expect(t,ok && mount.rider==f.e && !loco_state(f).suspended)
            testing.expect_value(t,loco_state(f).moves[0].ticks,u32(3))
        }
    }
}
