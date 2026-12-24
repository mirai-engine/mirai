# Bodies moved from code

What a step asks of the physics through `bodies:^phys.Body_Requests`, taken in the next tick. A
moving platform is in [platforms](../character/platforms-triggers.md).

## A force for one tick

A blast, a gust or a pull is a [region](regions.md) without an entity:

```odin
import "core:math"
import volume "mirai:engine/volume"
import phys "plugins:physics/runtime"

// bodies:^phys.Body_Requests. 35 m/s away from the point, fading to nothing 4 m from it.
phys.apply_area(bodies,volume.sphere(4),{position=point},35,impulse=true,per_mass=true,
               blend=4)
// 200 N along +X on what is in a box turned as `pose`.
phys.apply_area(bodies,volume.box({2,1,2}),pose,200,along={1,0,0})
// A repulsor: 12 m/s away from the muzzle on what is up to 8 m ahead, 25 degrees around.
area,at:=volume.cone_from_apex(muzzle,forward,math.to_radians(f32(25)),8)
phys.apply_area(bodies,area,at,12,impulse=true,per_mass=true)
```

- The strength is newtons; with `impulse` newton seconds. `per_mass`: the same on any mass, in
  metres per second squared, or per second with `impulse`. Negative pulls toward the center.
- Without `along` it pushes away from the center of the volume, from the apex a `Cone` opens from
  (past its end when that is cut), and along the up of a `Plane`.
- A body gets the strength times the weight of the volume where its center of mass is: 1 inside,
  rising over `blend` from the border. `filter` chooses the collision categories.
- An area request with a volume without size, or values that are not finite, does nothing: the
  problem `physics.request_area`.
- A sphere with `blend` 0 pushes with full strength up to its border; give it `blend` equal to its
  radius for a blast that fades.

## Grabbing and freezing a body

```odin
// Each tick while it is held: pulled there with at most 2000 N, following at 12 Hz.
phys.manipulation_target(bodies,crate,hand,max_force=2000,hertz=12)
phys.manipulation_end(bodies,crate) // it keeps its velocity
phys.body_freeze(bodies,crate,true) // stasis, until body_freeze(bodies,crate,false)
```

- A grabbed dynamic body still collides. Without `max_force` it is pulled with at most ten times its
  weight, and without `hertz` at 7.5 Hz: more force lifts and shoves more, a higher `hertz` follows
  closer. `follow=true` takes it as kinematic instead, without a limit.
- A frozen body or `Character` stays where it is and still collides, whatever steers it: a grab, a
  `Mover`, a pose from the network. Forces and gravity do nothing to it.
- Thawed, it goes on at the velocity it had, with every impulse it took meanwhile at once
  (`apply_impulse`, `apply_area` with `impulse`). `set_velocity` replaces both, and `core.place`
  with `at_rest` clears them.
- A rollback restores all of it. A saved game does not keep a freeze: ask for it again.
