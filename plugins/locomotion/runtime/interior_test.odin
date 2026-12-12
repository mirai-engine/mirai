package locomotion

import cmath "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:core"
import input "mirai:engine/input"
import volume "mirai:engine/volume"
import phys "plugins:physics/runtime"

// What the ticks of a walker gave at most since it was made: the speed one of them added (m/s), how far one
// of them moved it (m) and how fast it went up (m/s).
@(private="file")
Kicks :: struct {velocity,position:[3]f32,gain,moved,rise:f32}

@(private="file")
kicks_tick :: proc(f:^Loco_Test,k:^Kicks,move:[3]f32,ticks:=1,buttons:=input.Action_Mask(0),pitch:f32=0) {
    for _ in 0..<ticks {
        k.velocity,k.position=loco_velocity(f),loco_position(f)
        loco_test_tick(f,move,1,buttons,pitch=pitch)
        v,p:=loco_velocity(f),loco_position(f)
        k.gain,k.moved,k.rise=max(k.gain,linalg.length(v)-linalg.length(k.velocity)),max(k.moved,linalg.length(p-k.position)),max(k.rise,v.y)
    }
}

// A deck with a roof that moves beside a dock at DECK: a walker steps onto it, stands, walks and jumps in
// the axes of the deck as on still ground, and steps back onto the dock.
@(test)
a_walker_enters_walks_jumps_in_and_leaves_an_interior_that_moves :: proc(t:^testing.T) {
    DECK :: [3]f32{2,0,0}
    f:Loco_Test
    if !loco_test_init(t,&f,{0,0,2},false) {return}
    defer loco_test_destroy(&f)
    loco_test_box(&f,{60,1,5},{0,-1,5}) // the dock, toward +Z
    deck:=loco_test_box(&f,{60,1,4},{0,-1,-4},rigid=phys.RIGID_BODY_KINEMATIC)
    roof:=loco_test_box(&f,{60,0.25,4},{0,4,-4},rigid=phys.RIGID_BODY_KINEMATIC)
    phys.set_velocity(&f.requests,deck,DECK)
    phys.set_velocity(&f.requests,roof,DECK)
    // Where the walker is in the axes of the deck.
    local :: proc(f:^Loco_Test,deck:core.Entity) -> [3]f32 {return loco_position(f)-loco_position(f,deck)}
    k:Kicks
    loco_test_tick(&f,{},30)
    // In: across the edge the walk goes on, and the deck takes it along.
    for i:=0;i<120 && loco_position(&f).z>-2;i+=1 {kicks_tick(&f,&k,{0,0,-1})}
    kicks_tick(&f,&k,{},60)
    stood:=local(&f,deck)
    kicks_tick(&f,&k,{},60)
    testing.expectf(t,loco_state(&f).mode==MODE_WALKING && loco_found(&f).standing,"on the deck in mode %v",loco_state(&f).mode)
    testing.expectf(t,linalg.length(local(&f,deck)-stood)<0.01 && linalg.length(loco_velocity(&f)-DECK)<0.02,"it stands on the deck: moved %v at %v",local(&f,deck)-stood,loco_velocity(&f))
    // A second of walk is as far on the deck as on the dock, straight in its axes.
    kicks_tick(&f,&k,{0,0,-1},60)
    walked:=local(&f,deck)-stood
    testing.expectf(t,near(walked.z,-(WALK_DEFAULT.max_speed-WALK_DEFAULT.max_speed*WALK_DEFAULT.max_speed/(2*WALK_DEFAULT.acceleration)),0.15) && abs(walked.x)<0.02,"walked %v on the deck",walked)
    kicks_tick(&f,&k,{},30)
    // A jump goes up as high and comes down where it left the deck.
    from:=local(&f,deck)
    top:f32
    loco_test_tick(&f,{},1,JUMP)
    for i:=0;i<120 && (i<5 || !loco_found(&f).standing);i+=1 {
        loco_test_tick(&f,{})
        top=max(top,loco_position(&f).y)
    }
    landed:=local(&f,deck)-from
    testing.expectf(t,near(top,WALK_DEFAULT.jump_height,0.05) && linalg.length(landed)<0.02,"jumped to %v and landed %v from where it left",top,landed)
    // Out: on the dock it stops as on any ground.
    for i:=0;i<240 && loco_position(&f).z<2;i+=1 {kicks_tick(&f,&k,{0,0,1})}
    loco_test_tick(&f,{},60)
    testing.expectf(t,loco_found(&f).standing && linalg.length(loco_velocity(&f))<0.02,"on the dock at %v",loco_velocity(&f))
    // Across both edges no tick adds more speed than the walk does, moves it farther than it goes or lifts it.
    dt:=f32(1.0/60)
    testing.expectf(t,k.gain<=WALK_DEFAULT.acceleration*dt+0.01 && k.moved<=linalg.length(DECK+{0,0,WALK_DEFAULT.max_speed})*dt+0.002 && k.rise<0.01,"a tick gave at most %v",k)
}

// A swimmer dives from the open water to the bottom, goes into the air of a base there, walks on its floor
// and goes back out: no tick of it changes its velocity by more than its own moves and gravity do.
@(test)
a_swimmer_goes_from_the_water_to_the_bottom_into_a_dry_room_and_out_without_a_kick :: proc(t:^testing.T) {
    f:Loco_Test
    if !loco_test_init(t,&f,{0,5,0},false) {return}
    defer loco_test_destroy(&f)
    loco_test_box(&f,{30,1,30},{0,-1,0}) // the bottom, 10 m under the sea
    loco_test_sea(&f,10)
    room:=core.create(&f.entities)
    core.add(&f.fluids,room,phys.Fluid{priority=1})
    core.add(&f.volumes,room,volume.box({3,1.75,3}))
    core.add(&f.transforms,room,core.Transform{{0,1.25,-9},1,{1,1,1}})
    core.add(&f.swims,f.e,SWIM_DEFAULT)
    k:Kicks
    loco_test_tick(&f,{},30)
    testing.expect_value(t,loco_state(&f).mode,MODE_SWIMMING)
    // Down until the bottom holds it: its capsule lies on it, its feet the step it floats over the ground under it.
    step:=phys.character_default().step_height
    for i:=0;i<600 && loco_position(&f).y>-0.25;i+=1 {kicks_tick(&f,&k,{0,0,-1},pitch=-45*cmath.RAD_PER_DEG)}
    kicks_tick(&f,&k,{},30)
    testing.expectf(t,loco_state(&f).mode==MODE_SWIMMING && loco_position(&f).y>=-step-0.01 && abs(loco_velocity(&f).y)<0.1,"on the bottom at %v going %v",loco_position(&f),loco_velocity(&f))
    // Along it into the room: out of the water it stands on the floor, dry.
    for i:=0;i<900 && loco_position(&f).z>-8;i+=1 {kicks_tick(&f,&k,{0,0,-1},pitch=-10*cmath.RAD_PER_DEG)}
    kicks_tick(&f,&k,{},60)
    found:=loco_found(&f)
    testing.expectf(t,loco_state(&f).mode==MODE_WALKING && found.standing && found.fluid=={} && near(loco_position(&f).y,0,0.01),"in the room at %v in mode %v, in %v",loco_position(&f),loco_state(&f).mode,found.fluid)
    // Walking out at full speed it swims again.
    for i:=0;i<600 && loco_position(&f).z<-3;i+=1 {kicks_tick(&f,&k,{0,0,1})}
    kicks_tick(&f,&k,{},60)
    found=loco_found(&f)
    testing.expectf(t,loco_state(&f).mode==MODE_SWIMMING && found.fluid==phys.Fluid_Flags{.In_Fluid,.Underwater},"out in mode %v, in %v",loco_state(&f).mode,found.fluid)
    // Through the three no tick adds more speed than its moves do, moves it farther than it goes or throws it up.
    dt:=f32(1.0/60)
    testing.expectf(t,k.gain<=WALK_DEFAULT.acceleration*dt+0.01 && k.moved<=WALK_DEFAULT.max_speed*dt+0.002 && k.rise<0.5,"a tick gave at most %v",k)
}
