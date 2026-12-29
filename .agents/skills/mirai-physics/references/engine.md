# Plugin `physics`: the integration

`plugins/physics/runtime` (`phys "plugins:physics/runtime"`) joins the world and the solver
([physics](physics.md), [character](character.md)). Games never import `sim`. Fields and their
meaning are in `components.odin`.

Rows own **existence** (`Rigid_Body`, `Collider`, `Character`, `Joint`); the solver owns the
**pose** and locks `core.Transform`. A `Collider` without a body follows its entity.

## Components

- **`Rigid_Body`:** `mass` 0 takes that of the density of its colliders; a positive one does not
  change what it displaces, so for neutral buoyancy use 0 and match the density. The radius of a
  sphere is `Collider.size.x` by the largest scale.
- **`Character`** moves the `Capsule` `Collider` of its entity, with the feet at the `Transform`.
  Changing its size, mass or `step_height` makes it again.
- **`Character_Move`** is written each tick by whoever drives it. **`Character_State`** and
  **`core.Motion`** are outputs.
- **`Fluid`** makes its `Volume` water ([fluids](physics.md#fluids)). **`Force_Field`** pushes what
  is inside: `force` in N, or `acceleration`, the same for any mass.
- **`Joint`** joins `a` (its entity by default) and `b` (the world by default), with the frame of
  `b` taken when it is made. Its place in the hierarchy does not matter.
- Disabling a row takes the body out and keeps the components; enabling builds it at the current
  `Transform`.
- Riders of a mount (`core.Carried`) have no body until they get off.
- **`Body_Twin`** and **`Collider_Cuts`** are for portals ([twins](physics.md#twins-and-cuts)).

## `Collider` fields

- It is static unless it, or what it hangs from, has a `Rigid_Body`. There is no physical material
  asset.
- **`Auto`** uses the colliders stored with the mesh, else its triangles when static, or a convex
  decomposition when it moves. `Heightfield` and `Volume` are only static. `External` gets its shape
  from a plugin. Who owns a ground gives a `Volume` its distances ahead of the tick, from any thread
  (`collider_volume_build`, then `collider_volume_give` names them for a `Collider_Field`). A drawn
  mesh can collide as another with `Collider_Field`.
- Scale is taken in absolute value and mirrors the geometry; shear and mirrored heightfields are
  problems.
- A `group` entity turns off the collisions among its members.
- Surface, filter and rules change in place; geometry makes the shape again.

## Collision: categories and presets

Two colliders meet when each `belongs` to a category the other `collides` with; a `sensor` reports
without blocking.

- Declare `Collision_Category` and `Collision_Preset` in code
  ([named ids](../../mirai-core/references/core.md#named-ids)) and configure them in the
  `Collision_Settings` of the project. Give each kind of actor a preset, on its prefab, and never
  patch `belongs` or `collides` at run time.
- `Collision_Settings.pushes` lets pairs yield, and `surfaces` are the materials of heightfields.
- An overlap is reported to both sides. A body that crosses a thin static trigger in one tick gives
  begin and end with `crossed`; if the trigger moves, the body needs `bullet`.

## Binding and world step

- `Physics_Settings` fixes the capacities when the world is made. One left at zero is the default
  or, for a world whose rows ask for more, room for them and half again (`world_demand`). A plugin
  that makes breakables counts them in `Physics_Demand` before `physics_prepare`. Edit makes an
  outgrown simulation again; Play keeps its own. What does not fit is a problem that names the
  setting. `hulls` left at zero are 256 plus one per piece.
- **Bodies faster than their size already sweep static ones.** `bullet` adds other moving bodies and
  thin triggers, which costs a sweep a tick: it stays a choice of the author. So does
  `Collider.group`: a joint already lets its two bodies overlap, and a chain needs the rest to
  collide.
- **A tick of the clock never waits for a file or for a tree:** they are made in jobs and the body
  appears later, some per tick, statics first. A replay does wait, to be the same. An explicit step
  makes them at once. A mesh generated only to collide is built where it is asked, or ahead with
  `collider_tree_build` and `collider_tree_give`.
- **The first tick has the collision of the scene,** in Play, a player and a dedicated server:
  [`host.world_prepare`](../../mirai-core/references/host.md#before-the-first-tick) waits for it.
  `physics.settle` calls it with the steps of `physics` alone.
- `physics_prepare` opens `core.World_Queries`. `physics_step` (`simulate`) syncs the rows that
  changed, applies requests, steps, and writes back `Transform`, `core.Motion` and
  `Character_State`. In Edit it only syncs.
- An unnamed reload of assets forces a full sync. The profile zone `physics full sync` names the
  reason; look there first when a tick is slow.
- A `scene.Mover` moves its body as a kinematic one, which carries what is on it.

## Gravity

`volume.Gravity`: the unbounded one is that of the world, and bounded ones and planets change that
of the bodies inside. Ask with `gravity` or `gravity_of_entity`.

## Requests

- `^Body_Requests` takes `move_kinematic`, `set_velocity`, impulses, forces, `apply_area` and
  `strain_area`. Teleports are only `core.place`; `at_rest=true` cancels what was queued for that
  entity.
- **On the tick a body is spawned** ask as if it existed: the request waits for it a while
  (`physics.deferred_expired`, `physics.deferred_capacity`). Do not probe `body_bounds` first.
- **To drag a body** use `manipulation_target` and `manipulation_end`, which also serve tools; never
  write its pose or copy the step. `max_force` and `hertz` tune its spring.
- **To stop a body or a `Character` in time** use `body_freeze`: it goes over every other hold, and
  what it had and was given meanwhile (`Held`) is part of the state a rollback copies.
- `^Joint_Requests` changes motors, axes and drives.

## Locomotion

Optional plugin over `physics`: a `Character` with a capsule and `Walk`, `Fly` or `Swim`. Three
tiers:

- **Modes of the engine:** walk, sprint, jump, crouch, fly and swim. `Locomotion_State` says where
  it heads, for the animation: do not work it out again. A jump pressed just before landing waits
  for the ground.
- **Extra, free if unused:** `Slide` and `Mantle`, built on the same extension point a game has.
  `Slide.cancel_on_sprint` defaults on. A fresh Sprint press hands the slide back to Walk.
- **Rules of the game:** stamina, sprints with energy, ledge jumps. They are
  [abilities](../../mirai-abilities/references/abilities.md#attributes-and-effects) data and steps
  that read `Locomotion_Events` or ask `ledge_ahead`; locomotion holds no economy.

Contracts:

- **Changes of mode** are decided after the physics of the tick and each is one `Locomotion_Event`.
- **A custom mode** is the extension point. Its owner runs `before="locomotion_prepare"` and claims
  it with the whole `Character_Move` every tick (`claim_mode`). A tick without a claim gives the
  character back to its starting mode, so an owner that dies needs no cleanup. `set_mode` is for
  engine modes only.
- **Layered moves** (`add_move`) add to the velocity or replace it, gravity and ground included. The
  last override hides the ones before. They count the own time of the character unless
  `world_ticks`. When several end together the highest priority decides the finish; on a tie,
  `Zero`, then the lowest `Clamp`. An override that goes on discards it
  ([guide](../../../../docs/game/character/layered-moves.md)).
- **`launch`** is the way to throw a character. `phys.set_velocity` is for one without locomotion:
  its drive of the next tick would fight it.
- Saves keep mode, moves, slide and climb, and go on from there.

### Own pace

With `core.Own_Pace` the character steps in its own time and its velocities and forces are converted
to that of the world, so a change of pace does not jump.

### What drives it

The seat writes `Move_Input`; AI and scripts call `input.move_set`, refused while a seat drives.
`set_speed_scale`, `set_jump_scale` and `set_acceleration_scale` scale it without editing `Walk`.
`suspend_tick`, asked every tick, holds the capsule while something places it.

## Physics step outside the loop

`step_world(w,app,dt)` runs only physics, for tools and previews; `dt=0` only syncs.

## Events (`Physics_Events`)

They are of the step: read them in `react`. They name the entity of the body and that of the
collider. A bounded `Volume` with neither is a trigger.

## Queries

They take `core.Ref(Physics_State)`, are read-only, and answer empty until it is ready. Starting
inside something gives distance 0 and no normal. `raycast`, `sweep`, `overlap_*`, `closest_point`,
`body_info`, `fluid_at`. A plugin that must not know physics uses
[`core.World_Queries`](../../mirai-core/references/core.md#world-queries).

- `raycast_all` and overlaps fill a buffer and say if it was enough. `Overlap_Keep` drops results
  before they take room.
- `fluid_bodies` is only for presentation.
- `static_changes` tells navigation what moved.

## Owned bodies

A library with bodies that are not entities (the trunks of a foliage) makes them with `owned_*`
(`owned.odin`); breakables with `breakable_*`. Nobody else imports the solver.

## For networking and saves

- `core.Motion` carries the velocities and whether it is awake.
- `core.Pose_Target` imposes a pose from outside: `placed` teleports, `follow` steers. A character
  that follows is pinned.
- A proxy (`proxy_set`) makes an entity stand for a body another library owns; its owner removes it
  before destroying the body.
- `core.Simulation_Hash` compares two runs when `Sync_Check` is on.

## Editor part

Presets and `Collision_Settings` in the inspector, `physics.collision.*`, `physics.settle`, the
**Drop** tool (`P`), dragging bodies in Simulate, and the view modes `collision` and
`collision.<category>`.

## Changing these libraries

Follow the [library invariants](../SKILL.md#library-invariants). A change in the links of bodies
reaches `destruct` and `destruct_multiplayer`; one in queries, `core.World_Query`.
