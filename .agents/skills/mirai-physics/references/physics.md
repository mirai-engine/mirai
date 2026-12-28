# The solver

`plugins/physics/runtime/sim` (package `mirai_physics`) depends only on `std`. SI units, `+Y` up.
This page keeps what one file does not tell; each file documents its data.

## World and memory

`world_init` reserves every pool of `World_Desc`, except those of
[breakables](destruction.md#with-the-world), made with the first one. Handles are generational and 0
is null; a stale one is ignored. The order in which slots are reused is part of the state.

## Bodies and shapes

- Mass and inertia come from the density of the shapes. Creators and setters refuse non-finite
  values and change nothing.
- `body_set_transform` teleports; `body_set_kinematic_target` moves with the velocity of one step.
- `body_hold` keeps a body kinematic for whoever holds it, counted, and gives back its type when the
  last lets go.

```odin
w: phys.World
assert(phys.world_init(&w, phys.world_desc_default()))
defer phys.world_destroy(&w)
description := phys.BODY_DESC_DEFAULT
description.position = {0, 3, 0}
box := phys.body_create(&w, description)
shape := phys.SHAPE_DESC_DEFAULT
shape.geometry = phys.Box{{0.5, 0.5, 0.5}}
_ = phys.shape_create(&w, box, shape)
phys.world_step(&w, 1.0 / 60.0)
```

### Area forces

`world_apply_area` pushes at the center of mass, without torque, what an `Area` weighs. `per_mass`
makes it an acceleration.

### Geometry

- One routine serves each unordered pair of kinds; the normal goes from A to B.
- **Rounding** (`convex_radius`) shrinks the core inward: size, mass and debug draw do not change.
- **Meshes** collide only from the front, bullets included. Flat and concave inner edges are turned
  off so nothing catches on them.
- **Volumes** (`Sdf_Grid`, `sdf.odin`) hold the distances of a static surface, not its triangles:
  blocks of 16³ samples (`i16` over 4 cells each way, an eight thousandth of a cell) only where the
  surface passes, with a bit by 4³ cells it crosses. `sdf_visit` makes the triangles of the cells a
  box or its sweep meets, each split in six tetrahedra as `geom.isosurface` does. Every contact,
  ray, cast, bullet and `shapes_triangles` goes through it.
- A volume says which edges can be hit by turning around each one through the tetrahedra, by its
  samples alone. The sample it holds past its sides makes grids side by side meet as one surface.
- What digs into a volume makes another: a grid never changes, so a snapshot shares it.
- Shared geometry is freed with its last user.

### Filters

The weaker answer of the two wins (`Ignore`, `Overlap`, `Block`). An equal nonzero `group` never
collides. Friction combines by geometric mean, restitution and rolling resistance by the maximum.

### Contact rules

- `surface_speed` is a conveyor. `one_way` blocks only from its local `+Y`, while queries see it
  whole.
- `dominance`: the higher one is as if it had infinite mass against the lower.
- **Push rules** bound the force between two layers of dynamics, so crowds yield. Statics are always
  rigid.

### Twins and cuts

For portals: a cut removes contacts, rays and sweeps inside a box, but not overlaps; a twin mirrors
the shapes of a body on the other side of a plane, without mass or fluids of its own. Bullets skip
both. They are state of the world.

## Step

Characters, broad phase, narrow phase, islands and colors, substeps, restitution, bullets, ground of
the characters, events, sleep, breakables.

- **Order never depends on the workers:** pairs are sorted before making contacts, and results are
  written in order of index.
- **Soft step:** each substep solves with bias, integrates and relaxes without it. Restitution goes
  once at the end, so a deep overlap does not bounce.
- **Colors:** contacts and joints share one graph, so each color is one dispatch. They are chosen
  again every step from a mask per body (`Step.colors_used`), so they are scratch and not state.
- **Lanes:** contacts are prepared, solved and stored eight at a time, and common joints solved,
  from structs laid out as rows of eight floats (their `#assert`s keep the layout). `avx2.odin` has
  the tasks once more for processors with AVX2 (`Step.avx2`); both give the same bits, so what they
  call with lanes has to be inlined and nothing may fuse a product and a sum.
- **Narrow phase** (`narrow.odin`): a pair keeps its manifolds until a point of B moves
  `CARRY_DISTANCE` in the frame of A (less for round shapes), and shapes known to be a `gap` apart
  stay apart until they move that much. Only the rest go through `contact_update`.
- **Awake contacts** are walked in order of slot (`Step.awake_contacts`), which is memory order.
- **Broad phase:** the moved proxies enter the tree at once, and its rebuild, by the middle of the
  longest side, runs in parts that do not depend on the workers. Whatever makes a shape look again
  for pairs it already met (a filter, a type, a joint) calls `shape_moved`; `shape_grown` is only
  for a box that moved.
- **Islands** persist and are state. Kinematics are an island of their own and statics of none.
- The step walks lists of what is awake, never whole pools.

### Bullets

Fast bodies are swept against statics; what slides along a mesh without closing in on it is not
stopped. `bullet` adds dynamics and other bullets: use it for
projectiles, and for whatever has to be noticed by a trigger that moves.

### Bullets and overlaps

A thin trigger crossed in one step gives begin and end with `crossed`.

## Fluids

Volumes of water with a closed formula, part of the snapshot and drawn by
[`water`](../../mirai-world/references/water.md).

- A sea (`Plane`), a box or outline with depth (`Prism`), a sphere, capsule or cylinder turned any
  way (`Round`) or a river (`Path`). The highest priority wins. One of zero density is a dry hole in
  those below: that is how modules keep their air.
- A `Round` answers points and swimmers by its exact shape (`std/math` `Revolution`, which
  `engine/volume` shares). A body across its wall is cut by the planes that touch it nearest to the
  body, so the error grows with the size of the body over that of the volume. It takes no waves.
- One query answers for bodies, characters and the game (`fluid_sample`). Waves and their sources:
  [waves](../../mirai-world/references/waves.md).
- The fluids are found by an index (`fluid_index.odin`): a tree of those with a box, and apart those
  without end. It is derived, not state, and its order depends on the history of the world, so what
  walks it breaks ties and fills its limits by slot. A run of queries shares the terms of the waves
  through a `Wave_Memo` of its own, never one of the world: queries run in parallel.
- **Spectral sea** (`Fourier`): only for a `Plane`. One generator (`spectrum_mode`) serves the CPU
  and the GPU, and the CPU takes only the longest waves of each patch. Its grid is derived, not
  state: a query of any time gives the same whatever was asked before. The design is in
  [oceanography](../../../../docs/oceanography/oceanography.md).
- **Buoyancy** is of the exact submerged volume under a plane tangent to the wave. Shapes without
  density, static surfaces displace nothing. A floater that is not in balance does not
  sleep.

## Joints

Six axes, each free, locked or limited, with an optional drive; there are no kinds of joint, only
presets. Common combinations have a SIMD kernel. Two limited linear axes share a distance and two
angular ones a cone. `joint_set_axes` keeps the warm start when only a target changes.
`break_force` breaks it with an event.

### Tires and wheeled vehicles

`Tire_Joint` is the suspension and the friction of a wheel against the ground it is given.
`Wheeled_Vehicle` on a dynamic chassis and a `Wheel` on each child, at its suspension mount (`+Y`
up, `+X` axle, `-Z` forward), use it ([guide](../../../../docs/game/character/vehicles.md)).
`wheels_draw` draws each wheel, with what hangs from it, suspended, steered and rolling on every
end; the `Transform` of a `Wheel` stays its mount. A `Wheel` added in the editor or by the API to
what shows one starts as large as it. An `Anti_Roll_Bar` that names no wheels links every axle from
the chassis, or its own from a `Wheel`.

## Snapshot and determinism

- State is what `state_arrays`, the two trees and `World_State` hold, in structs without padding or
  pointers. New state goes there, with its counter; whoever writes a pool stamps its chunk (`*_get`
  stamps, `*_read` does not). Events, manifolds and shared geometry are not state.
- `world_state_copy` copies only the chunks that changed, so an idle step copies nothing, and it
  fails whole. `world_hash` covers everything and `world_diff` names the first field that differs.

## Queries

They write into buffers of the caller. `ray_cast_closest` and `shape_cast_*` see what blocks;
`Query_Filter` adds sensors, debris and `solid`, which skips ghosts. Starting inside gives fraction
0 and no normal.

### Static collision

`shapes_triangles` gives the static triangles of a box, from any thread, and says if they did not
fit. `static_changes` is a ring of the boxes that changed: `overflow` means to start over, also
after a copy of the state.

## Events and diagnostics

`world_events` is valid until the next step. Destroying a body outside the step gives no end event.

## Parallelism

`World_Desc.parallel_for` runs ranges, each with its own worker index, and joins them before it
returns. Without it everything runs inline.

## `std/spatial`

`Dynamic_Tree` for what moves and `Bvh` for what does not. Neither allocates to query. The copy of a
tree is by stamped chunks, as the snapshot needs. `dynamic_tree_move_all` moves many leaves and
rebuilds what is above them in parts that any thread can build.

## Debug draw

`world_debug_draw` gives lines and points without knowing the renderer, and `Debug_Draw.place` puts
them at the drawn pose for captures between ticks. Rounded shapes draw sharp and twins do not draw.

## Known limits

- Soft contacts yield under tall uneven loads.
- Cylinder edges round a little and cost more in piles.
- Meshes, heightfields and volumes do not collide with each other. No cloth, deformables or
  simulated fluids.
