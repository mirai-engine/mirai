package locomotion

import cmath "core:math"
import "core:testing"
import "mirai:core"
import input "mirai:engine/input"
import phys "plugins:physics/runtime"

@(private) STANDING :: f32(1.8) // the height of phys.collider_character

// Crouch held makes the capsule as tall as crouch_height_of and walks at crouch_speed; let go under a roof
// lower than standing it stays crouched (cramped) and stands up past the roof.
@(test)
crouching_walks_short_and_slow_and_stands_up_where_there_is_room :: proc(t:^testing.T) {
    f:=new(Loco_Test)
    defer free(f)
    if !loco_test_init(t,f,{0,0,0}) {return}
    defer loco_test_destroy(f)
    walk:=WALK_DEFAULT
    loco_test_box(f,{2,0.1,1.5},{0,1.5,-3.5}) // a roof from 1.4 to 1.6 m over z -5..-2
    loco_test_tick(f,{},30)
    testing.expect_value(t,loco_state(f).mode,MODE_WALKING)
    loco_test_tick(f,{0,0,-1},90,CROUCH)
    testing.expect_value(t,loco_state(f).mode,MODE_CROUCHING)
    testing.expectf(t,abs(height_of(f)-STANDING*CROUCH_SHARE)<1e-4,"height %v",height_of(f))
    testing.expectf(t,abs(flat_speed(f)-walk.crouch_speed)<0.05,"crouched speed %v",flat_speed(f))
    z:=loco_position(f).z
    testing.expectf(t,z<-2.5 && z>-4.5,"under the roof at z %v",z)
    loco_test_tick(f,{0,0,-1},10)
    testing.expect_value(t,loco_state(f).mode,MODE_CROUCHING)
    testing.expect(t,abs(height_of(f)-STANDING*CROUCH_SHARE)<1e-4,"the roof keeps it crouched")
    testing.expect(t,loco_found(f).standing && loco_found(f).cramped)
    loco_test_tick(f,{0,0,-1},60)
    testing.expect_value(t,loco_state(f).mode,MODE_WALKING)
    testing.expectf(t,abs(height_of(f)-STANDING)<1e-4,"past the roof it stands: %v",height_of(f))
}

// A jump held to its apex reaches jump_height, and one let go at once too, less with jump_cut.
@(test)
a_jump_held_reaches_jump_height_and_one_let_go_early_less :: proc(t:^testing.T) {
    peak :: proc(t:^testing.T,held_ticks:int,height,cut:f32) -> f32 {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0,0}) {return 0}
        defer loco_test_destroy(f)
        loco_test_tick(f,{},20)
        walk:=core.edit(&f.walks,f.e)
        walk.jump_height,walk.jump_cut=height,cut
        start:=loco_position(f).y
        top:=start
        for i in 0..<180 {
            loco_test_tick(f,{},1,JUMP if i<held_ticks else input.Action_Mask(0))
            top=max(top,loco_position(f).y)
        }
        return top-start
    }
    for height in ([?]f32{0.6,1.2,2.9}) {
        held:=peak(t,170,height,0.5)
        testing.expectf(t,abs(held-height)<0.015*height,"held it rises %v, not %v",held,height)
        tapped:=peak(t,1,height,1)
        testing.expectf(t,abs(tapped-height)<0.015*height,"without a cut a tap rises %v, not %v",tapped,height)
        cut:=peak(t,1,height,0.5)
        testing.expectf(t,cut<0.45*height,"cut to half its speed a tap rises %v of %v",cut,height)
    }
}

// A Walk that says no crouch_height crouches to a share of its own capsule, whatever its size and
// scale, above what the simulation takes; one that says it, to that, and a negative one never does.
@(test)
a_walker_crouches_to_a_share_of_its_own_capsule_unless_it_says_its_height :: proc(t:^testing.T) {
    cases:=[?]struct {name:string,radius,height,scale,step,asked,crouched:f32}{
        {"a person",0.3,1.8,1,0.3,0,1.2},
        {"a child, whom 1.2 m never crouched",0.25,1.1,1,0.2,0,1.1*CROUCH_SHARE},
        {"a giant",0.6,3.6,1,0.4,0,2.4},
        {"a person at twice its size",0.3,1.8,2,0.3,0,2.4},
        {"a stout one, down to its ends and its step",0.5,1.6,1,0.3,0,1.3},
        {"one that says its height",0.3,1.8,1,0.3,1.0,1.0},
        {"one that does not crouch",0.3,1.8,1,0.3,-1,1.8},
    }
    for c in cases {
        f:=new(Loco_Test)
        defer free(f)
        if !loco_test_init(t,f,{0,0,0}) {return}
        defer loco_test_destroy(f)
        test_world_settle(&f.w)
        core.edit(&f.colliders,f.e)^=phys.collider_character(c.radius,c.height)
        core.edit(&f.transforms,f.e).scale=c.scale
        core.edit(&f.characters,f.e).step_height=c.step
        core.edit(&f.walks,f.e).crouch_height=c.asked
        loco_test_tick(f,{},30)
        testing.expectf(t,abs(height_of(f)-c.height*c.scale)<1e-3,"%s stands %v",c.name,height_of(f))
        loco_test_tick(f,{},10,CROUCH)
        testing.expectf(t,abs(height_of(f)-c.crouched)<1e-3,"%s crouches to %v, not %v",c.name,height_of(f),c.crouched)
        testing.expectf(t,(loco_state(f).mode==MODE_CROUCHING)==(c.asked>=0),"%s: %v",c.name,loco_state(f).mode)
    }
}
