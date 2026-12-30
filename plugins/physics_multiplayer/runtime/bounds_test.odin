package physics_multiplayer

import "core:math/linalg"
import "core:testing"
import "mirai:core"
import multiplayer "plugins:multiplayer/runtime"
import phys "plugins:physics/runtime"

@(private)
@(test_world)
Bounds_World :: struct {
    using world:Test_World,
    using physics:phys.Test_Physics,
    replicates:core.Table(multiplayer.Replicate),
    bounds:core.Table(multiplayer.Replicate_Bounds),
    seen:Bounds_Seen,
}

// What says no radius on the network takes that of all its body collides with, however far from its
// place; what says one, and what collides with nothing, have none of these. It follows a collider that
// grows, not a body that turns.
@(test)
what_replicates_without_a_radius_reaches_as_far_as_it_collides :: proc(t:^testing.T) {
    w:Bounds_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    h:=new(phys.Test_Physics_Host)
    defer free(h)
    defer phys.test_host_destroy(h)
    w.settings={bodies=32,shapes=32,contacts=64,joints=4,characters=4}
    tick :: proc(w:^Bounds_World,h:^phys.Test_Physics_Host,resimulating:=false) {
        test_world_settle(w)
        phys.test_step(&w.physics,h,1.0/60,resimulating)
        test_world_settle(w)
        replicate_bounds(core.read(&w.replicates),&w.bounds,core.read(&w.colliders),core.read(&w.rigids),
            core.read(&w.transforms),core.read(&w.parents),core.ref(&w.state),&w.seen)
        test_world_settle(w)
    }
    body :: proc(w:^Bounds_World,x:f32,collider:Maybe(phys.Collider),rigid:Maybe(phys.Rigid_Body),radius:f32=0) -> core.Entity {
        e:=core.create(&w.entities)
        core.add(&w.transforms,e,core.Transform{{x,0,0},1,1})
        if c,has:=collider.?;has {core.add(&w.colliders,e,c)}
        if r,has:=rigid.?;has {core.add(&w.rigids,e,r)}
        config:=multiplayer.REPLICATE_DEFAULT
        config.radius=radius
        core.add(&w.replicates,e,config)
        return e
    }
    still:=phys.RIGID_BODY_KINEMATIC
    off:=phys.collider_box({1,1,1})
    off.center={4,0,0}
    ship:=body(&w,0,phys.collider_box({3,4,12}),still)
    ball:=body(&w,100,phys.collider_sphere(2),nil)
    aside:=body(&w,200,off,still)
    walker:=body(&w,300,phys.collider_character(),nil)
    core.add(&w.characters,walker,phys.character_default())
    raft:=body(&w,400,phys.collider_box({1,1,1}),still)
    said:=body(&w,500,phys.collider_box({3,4,12}),still,radius=7)
    ghost:=body(&w,600,nil,nil)
    mast:=core.create(&w.entities)
    core.add(&w.transforms,mast,core.Transform{{0,10,0},1,1})
    core.add(&w.parents,mast,core.Parent{entity=raft})
    core.add(&w.colliders,mast,phys.collider_box({0.5,0.5,0.5}))
    tick(&w,h,true)
    saved:=new(Bounds_World)
    defer free(saved)
    if !test_world_init(t,saved) {return}
    defer test_world_destroy(saved)
    if !testing.expect(t,test_world_copy(saved,&w)) {return}
    testing.expect_value(t,saved.seen,w.seen)
    cases:=[?]struct {name:string,e:core.Entity,radius:f32}{
        {"a hull",ship,13},
        {"a ball without a body, in its box",ball,2*linalg.SQRT_THREE},
        {"one beside its place",aside,linalg.length([3]f32{5,1,1})},
        {"a person, from the feet",walker,linalg.length([3]f32{0.3,1.8,0.3})},
        {"a raft with a mast",raft,linalg.length([3]f32{1,10.5,1})},
    }
    for c in cases {
        got,has:=core.get(&w.bounds,c.e)
        // The boxes of the simulation have a margin around what they hold.
        testing.expectf(t,has && got.radius>=c.radius-0.01 && got.radius<c.radius+0.5,"%s: %v, not %v",c.name,got.radius,c.radius)
    }
    testing.expect(t,!core.has(&w.bounds,said) && !core.has(&w.bounds,ghost))
    before,_:=core.get(&w.bounds,ship)
    core.edit(&w.colliders,ball).size.x=5
    tick(&w,h,true)
    replayed,_:=core.get(&w.bounds,ball)
    testing.expect(t,replayed.radius>=5*linalg.SQRT_THREE-0.01)
    tick(&w,h)
    grown,_:=core.get(&w.bounds,ball)
    after,_:=core.get(&w.bounds,ship)
    testing.expectf(t,grown==replayed && after==before,"grown %v",grown.radius)
    core.edit(&w.replicates,ship).radius=3
    tick(&w,h)
    testing.expect(t,!core.has(&w.bounds,ship))
    testing.expect_value(t,h.problems.count,0)
}
