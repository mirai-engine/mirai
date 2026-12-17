# Plugin `physics`: the integration

`plugins/physics/runtime` (`phys "plugins:physics/runtime"`) bridges the data world and the solver
(`plugins/physics/runtime/sim`; [physics.md](physics.md), [character.md](character.md)). Games
never import `sim`. Destruction is [destruct](engine-destruct.md); editor tools live in
`plugins/physics/editor`. Component defaults/constructors live in `components.odin` and
`engine.describe`.

Rows own **existence** (`Rigid_Body`, `Collider`, `Character`, `Joint`); `sim.World` owns **pose**
(`Rigid_Body` and `Character` lock `core.Transform`; move via requests). Lone/compound `Collider`s
follow their entity's transform.

## Components

- `Rigid_Body`: `Static`/`Kinematic`/`Dynamic`, `mass` (0 = from collider density), damping,
  `gravity_scale`, per-axis `locks`, `bullet`. A positive mass sets the total in kg without
  changing displacement. A sphere's radius is `Collider.size.x` times the largest absolute world
  scale. For neutral buoyancy use mass 0 and match collider density to fluid density.
- `Collider`: shape, surface, collision ([fields](#collider-fields)); constructors `collider_*`.
- `Character`: moves entity's `Capsule` `Collider` (feet at `Transform`, `+Y` vertical, `-Z` yaw;
  missing capsule -> `physics.character_capsule`, full -> `physics.characters`). Changing capsule
  size, `mass` or `step_height` recreates it; `up_speed`, `push_force`, `density` and filters update
  in place.
- `Character_Move` (`shared`): per-tick drive written by `locomotion` (or game mode), consumed by
  `physics_step`.
- `Character_State` & `core.Motion`: simulation outputs (support, ground normal/velocity/
  `ground_turn`, `wall_normal`, fluid state, velocity; restored on save; callers add `ground_turn`
  to yaw each tick). `core.Vertical` (`transient`) mirrors character up for cameras/gameplay.
- Disabling `Rigid_Body`/`Collider`/`Character` removes it from `sim.World` while retaining
  components and `core.Motion`; re-enabling rebuilds at current `Transform`/velocity. A body that
  stops moving (turned `.Static`, or its `Rigid_Body` or physics removed) zeroes its `core.Motion`
  and keeps the row, which navigation writes for an agent without a body.
- `Fluid` (`replicated`): `Plane`/`Box`/`Outline` `Volume` bound to solver
  [fluids](physics.md#fluids).
- `Force_Field`: submits `apply_area` each tick in `force_fields_step` across its `Volume` (`force`
  in N, `acceleration` in m/s^2 with `per_mass`, [area forces](physics.md#area-forces); non-finite
  -> `physics.request_area`).
- `Joint` & `Joint_State` (`replicated`): joins `a` (default entity) and `b` (default world) at
  `a_anchor`/`a_rotation` in `a`'s scaled frame (entity hierarchy/Transform unused); `b`'s frame
  captures on creation unless `b_frame`. Presets
  `joint_{fixed,spherical,revolute,prismatic,distance}`. Two statics stay dormant without solver
  capacity until one moves; `a == b` -> `Invalid_Bodies`.
- Riders of an `input.Mount` (`core.Carried`) and their descendants have no body/compound shape
  until dismount; `core.place` without a live body writes `Transform` directly.
- `Body_Twin` & `Collider_Cuts`: synced in `physics_twins` ([twins and
  cuts](physics.md#twins-and-cuts); errors: `physics.twin`, `physics.cuts`).

## `Collider` fields

- Static unless on a `Rigid_Body` entity or descendant; no physical material asset (surface/filter
  combining: [filters](physics.md#filters), [contact rules](physics.md#contact-rules); heightfield
  cells use `Collision_Settings.surfaces`).
- `COLLIDER_DEFAULT` uses `Default` preset; editor/API adds `Auto` on `Mesh_Renderer` entities,
  `collider_character()` with `Character`, and `collider_auto()` on placed meshes only when the
  mesh stores source colliders (`host.assets_mesh_collides`).
- `kind`: primitives, `Hull` (supports multi-piece `host.assets_collision_hulls`), `Mesh`,
  `Heightfield` (static only; compact `host.assets_heightfield` + holes/disabled borders; heights
  come from the entity's mesh or `Collider_Field{mesh}` when drawing none—`Mesh` reads
  `Collider_Field` the same way for `host.assets_collision_generate`), `External` (plugin-supplied,
  e.g. `shapes`), and `Auto` (authored mesh/hulls if stored, else static triangles or cached convex
  decomposition `asset.mesh_collision_pieces` when moving; unreadable ->
  `physics.collider_mesh_unreadable`).
- Scales by abs world scale (negative scale mirrors geometry/normals; mirrored heightfield ->
  `physics.collider_mirrored`; sheared transform -> `physics.collider_sheared`; non-finite ->
  `physics.transform`). `convex_radius` must stay within shape bounds (`physics.convex_radius`).
- Hulls share per mesh and scale signs with per-axis shape scale (rounding at unit scale uses
  `convex_radius*min(scale)`). Flat hulls collide double-sided as a mesh with zero mass.
- `group` entity suppresses self-collision (remapped across prefabs/saves/net). Surface/rule edits
  (`drag`, `surface_speed`, `one_way`, `dominance`) call `shape_set_surface` without rebuilding.

## Collision: categories and presets

Two colliders interact when each `belongs` to a category the other `collides` with (`sensor` reports
overlaps without blocking). Named ids `Collision_Category` and `Collision_Preset` (`PRESET_CUSTOM`
last) are declared in code (`core/names.odin`) and configured in project `Collision_Settings`:
- Define a category + preset per actor kind in `Collision_Settings` and assign it on prefabs
  (never patch `belongs`/`collides` at runtime). `Collision_Settings` also holds soft `pushes`
  (yielding character/category pairs) and material `surfaces` (invalid -> `physics.collision_*`).
- Filter/preset/group changes update in place (`*_set_filter`, never rebuild). `collision_off`
  disables all collisions and queries.
- Overlaps (`overlap_begin`/`end`): emitted per side for awake non-static pairs; fast bodies
  crossing static triggers emit both with `crossed` (moving triggers require `bullet`).

## Binding and world step

- Static colliders without a `Rigid_Body` attach as shapes on the world static body (`body_of` is
  none; kinematic moves/manipulations/joints promote them to an owned static body).
- `Physics_Settings` fixes capacities at world creation (`hulls`, `meshes`, `heightfields`,
  `events`, `breakables`/`pieces`/`bonds`). `Physics_State` is a shared storage with
  `physics_state_{copy,copy_kept,swap,free,diff,reset}`. Links hold only solver handles (sync reads
  row stamps and calls setters only on diff, so restored rows are no-ops); active holds live in an
  entity-indexed map walked directly by the step. `Collider_Meshes` caches XXH3-hashed mesh data
  per app.
- **Zero disk/BVH stalls on ticks:** `.mesh` reads and BVH builds run asynchronously in jobs
  (resimulation waits; bodies wait in reconciliation while load stays busy). A collision-only
  generated mesh is the exception, so that when it collides never depends on the threads: its
  maker builds the tree ahead on any thread and gives it (`collider_tree_build`,
  `collider_tree_give`, `Collider_Tree`), or the tick that names it builds it inline.
- During the opening draw of standalone play, `physics_opening` asks for the same files and
  trees at world scale after transform propagation. The fixed clock can stay stopped while
  they arrive. The first tick still owns body creation and simulation. The control sample
  checks section readiness at the solver position, including a body created on that tick.
- `physics_movers` takes `scene.Mover_Target` before sync. The shape follows scale, and the body
  holds as kinematic through the step, beneath any following network pose. A paused mover holds
  its pose. Completion, reset or removal releases the hold at rest. `physics_signals` forwards
  overlap events from the collider to its output bindings after simulation.
- `physics_prepare` creates `sim.World` and binds `World_Queries`. `physics_step` (`fixed`
  `simulate`):
  1. Syncs fluids and reserves event storage.
  2. Reconciles changed tables/assets/epoch/`Collision_Settings` (transform-only changes walk
     touched rows). Within `BODIES_PER_TICK`, only requested kinematic bodies take priority
     after removals. Static geometry precedes dynamic bodies and characters even when they
     have requests.
  3. Replays deferred requests before new `Body_Requests`, applies `Joint_Requests` and checks
     the static tree. Missing bodies still report `physics.request_body`.
  4. Feeds `Character_Move` to characters.
  5. Steps `sim.World` when `Time.playing` and writes back awake/changed `Transform`, `core.Motion`
     and `Character_State` (Editor loop only syncs `World_Transform`).
  6. Forwards `Physics_Events`.
- The first reconciliation runs even with all versions at zero. A creation waiting for geometry
  or budget already has an empty link. The next sync merges those links with newly changed rows
  in full-scan order. Deferred removals and edits to existing shapes retain the old row stamps
  and force a full retry. An unnamed asset reload or a gap in the asset log forces a full scan.
  Named changes use the retained host log. Physics sorts mesh ids once and checks only
  colliders that can use a mesh. Missing registry entries remain candidates for file removal.
  `assets_commit` only publishes material rows.
- In `physics_step`, `physics full sync` contains a `physics bodies …` zone naming the first
  reason, counted in `Physics_State.full_syncs`. `physics changed sync` includes mesh pruning,
  ordering and release, and changed bodies. `physics static tree` measures the rebuild check.
  `physics solver` runs only on positive playing ticks. Child times are included in their parent.
  `Physics_State.stats` counts entity creations and removals separately from solver insertions
  (many stationary colliders can share one body).
- Rejections emit entity problems (`physics.{bodies,shapes,geometry_budget,collider_*,world}`).
  Swapping an identical generated geometry ID preserves shapes and warm-start contacts. Inspect via
  `collider_ready` and `geometry_budget`.

## Gravity

Reads `engine/volume` `Gravity` (`gravity.odin`): unbounded downward fields form world gravity;
bounded/planetary `Center` fields update awake bodies in parallel via `sim.world_set_body_gravity`
(waking sleeping bodies when fields change). Query with `gravity` / `gravity_of_entity`. Use
`Force_Field.force` or `apply_area` for mass-dependent forces, `Force_Field.acceleration` or
`apply_area(per_mass=true)` for mass-independent ones.

## Requests

- **`Body_Requests`:** `move_kinematic`, `set_velocity`, `apply_impulse`, `apply_force`/`torque`,
  `apply_area` (volume force/impulse; `per_mass` makes it an acceleration or velocity change,
  the same on any mass; affects characters as `launch`; invalid ->
  `physics.request_area`), `strain_area` (strains breakables post-step). Teleports go solely through
  `core.place` (`physics_places`, sets `core.jump`). Invalid requests emit `physics.request_*`.
- **Spawn tick:** Use `move_kinematic` and `core.place` from tick 0 without probing `body_bounds`.
  If the creation budget or a mesh job delays the body, its first ready step takes the latest
  kinematic target. A place updates a waiting entity's Transform so the body starts there.
  A kinematic move starts from the placed pose even when the body is ready immediately.
  A valid `core.place(..., at_rest=true)` cancels that entity's queued velocities, impulses,
  forces, torques and kinematic targets, including requests from the same step and those due to
  replay on the first ready step.
- **Pending creation:** `Physics_State` holds up to `BODIES_PER_TICK` requests for up to 120
  physics steps, including across rollback. Velocities, kinematic targets and manipulation targets
  keep only the last set in order with impulses and releases. Forces and torques apply on the
  requested step, except that prefab roots retain launch forces and torques from the latest step
  that supplied them. A `Prefab_Pending` root's timeout starts at instantiation. Despawning or
  removing a link cancels its requests. Overflow reports `physics.deferred_capacity` and expiry
  reports `physics.deferred_expired` in `core.Problems`.
- **Manipulation:** `manipulation_target` pulls dynamic bodies via bounded soft spring
  (`PULL_WEIGHTS`, keeping them dynamic) or steers static/kinematic/`follow` bodies kinematically
  (`manipulation_end` restores type/velocity; operates on `manipulation_owner`, not characters).
  Tools moving bodies must use `manipulation_target`/`manipulation_end` (and previews `step_world`),
  never duplicating the step or writing poses directly. `scene.Section_Held` holds bodies kinematic
  at rest until their section loads (`physics_section_holds`).
- **`Joint_Requests`:** configures joints, motors, axes and local/world drives (`physics_step`
  writes `Joint`/`Joint_State` and converts world target rotation to frames after reconciliation;
  repeating budgets keeps warm start; errors -> `physics.joint_request`, `physics.joints`).

## Locomotion

Optional `locomotion` plugin (`Character` + capsule `Collider` + `Walk`/`Swim`/`Fly` +
`Locomotion_State`), in three tiers by nature, not by genre:
- **Tier 1 (`locomotion.odin`):** `Walk` (ground/air drive, sprint: `sprint_default` / 60 deg
  forward cone of `move_forward`, the share an ability's `Move_Forward` condition reads /
  `backward_slowdown`, coyote-time jump to the apex `jump_height` held, whose
  launch `walk_jump_speed` solves `h=v*r+v^2/(2g)` for the rise hold `jump_rise`, crouch), `Fly`,
  `Swim`, each with its `turn_speed` toward the look; speed/gravity scales, layered moves and the
  geometric queries `ledge_find` (a ledge to climb) and `ledge_ahead` (ground falling away ahead).
  `Locomotion_State` publishes what the mode heads to (`desired`, `acceleration`, `braking`,
  `facing`, `turn_speed`, world axes and time) for animation; nobody recomputes it.
- **Mode changes:** `locomotion_step` writes the drive before physics. After `physics_step` and
  before animation, `locomotion_settle` uses this tick's `Character_State` to resolve walking,
  crouching, falling and swimming. The first probe establishes the mode without an event. A
  walker spawned on the floor walks on tick one. Each subsequent change appends one
  `Locomotion_Event` (`entity`, `from`, `to`) to `Locomotion_Events` on that tick. Replicas use
  the mode the network gives. A buffered slide reads the landing on its next drive.
- **Modes (`Locomotion_Mode` named ids):** `MODE_FALLING`, `MODE_WALKING`, `MODE_FLYING`,
  `MODE_SWIMMING`, `MODE_CROUCHING` (up to `MODE_ENGINE_LAST`), switched via `set_mode` in
  `Locomotion_Requests` (missing component -> `locomotion.mode_component`), + custom modes. A custom
  mode is the extension point: its owner runs `before="locomotion_prepare"` and claims it with the
  whole `Character_Move` of every tick it drives (`claim_mode`: yaw, flags with `Reach_Drive` if
  wanted, `gravity_scale`, `height`); `locomotion_prepare` is the only writer of that move, and
  `locomotion_step` only composes layered moves and pace on top and keeps the jump/crouch edges
  current. A tick nobody claims it, where this end decides the character, it goes back to the mode
  its components start it in (falling with a `Walk`): an owner that is removed, or stops, needs no
  hand-back. `set_mode` of a custom mode and `claim_mode` of an engine one are
  `locomotion.request` problems. `set_mode(MODE_WALKING)` stands up (crouch held waits to be let
  go: `crouch_lock`); `set_mode(MODE_CROUCHING)` crouches. Locomotion never removes `Move_Input`,
  which seats, AI and games write.
- **Tier 2 (same plugin, own files, zero cost without rows):** `Slide` (`slide.odin`,
  `Slide_State`) and `Mantle` (`mantle.odin`, `Mantle_State`: `ledge_find`, the climb as a custom
  mode; root motion of the climb is an `Override` layered move from `animation_physics`, and
  `Mantle_State.to` is its warp target, with `from` for callers). Both are written only on the
  custom-mode extension point.
- **Tier 3 (game rules):** stamina, sprints with an energy bar and ledge jumps are `abilities`
  data (speed attribute -> `set_speed_scale`, `per_second` costs paused, ended and canceled by
  locomotion mode, maintained `Move_Forward` and `Speed` conditions, window moves) plus game steps
  that ask `ledge_ahead` or read `Locomotion_Events` for a cost per jump or slide
  ([abilities](../../mirai-abilities/SKILL.md)); locomotion holds no economy.
- **Fly & Swim:** 3D flight without gravity; swimming enters/exits at `Swim.depth` (`Float` at
  surface, 3D underwater with buoyancy/current, surface jump-out `Override`).
- **Layered moves (`Layered_Move`):** `add_move`/`remove_moves` (`Additive` velocity or `Override`
  replacing gravity/ground; carries animation root motion, and `turn` of the yaw, which faces the
  body instead of its look while it lasts; bad request -> `locomotion.request`). The body's velocity
  is `core.Motion.linear` (`Character_State` has no copy). Slots keep ascending `priority` and
  insertion order on ties. The last override masks earlier velocity, turn,
  [ghosting](character.md#the-body) and finish policies.
  All layers spend ticks, including masked ones. They count the character's own time unless
  `world_ticks` is set. When contributing layers end together, the highest priority explicit
  finish wins. Ties favor `Zero`, then the lowest `Clamp` speed in own-time m/s. `Preserve`
  leaves any pending finish alone. An active override discards the finish before the next drive.
  A save or rollback keeps the slot order, fractional ticks, and any finish still to apply.
- **Resuming movement.** Saves keep the mode, scales, jump and crouch edges, last
  drive, slide and climb progress. The first drive reads the saved support and water sample
  from `Character_State`. A climb already in progress continues from its saved endpoints and pose
  while physics rebuilds the capsule.
- **Launch:** `launch(requests, e, velocity, mix)` adds a velocity (or with `Override` replaces it)
  on the next tick in one request: the `Character_Move` gets the change as `launch`, its air drive
  heads there and `Airborne` keeps the ground from braking it; a walk falls with `jumped` (no
  coyote jump) and no jump held. Launches of a tick add up. `phys.set_velocity`/`apply_impulse` on
  a Character are for one without a locomotion: its drive of the next tick would fight them.

### Own pace

With `core.Own_Pace`, `locomotion_move_paced` converts velocities to own time, steps at `dt * pace`,
and rescales drives, `launch`, forces (`pace^2`) and `Character_Move.pace` back to world time
without velocity jumps on pace changes.

### What drives it

Seats write `Move_Input` via `camera_drive`; AI/scripts call `input.move_set` (a world velocity
with `world_velocity` and a look; refused while a seat drives the body, whose actions are its
`Move_Input` then). `set_speed_scale`, `set_jump_scale` and
`set_acceleration_scale` scale top speed, jump velocity and acceleration without editing `Walk`,
`Fly` or `Swim`. Use `suspend_tick` each fixed tick to hold the capsule for `core.place` animation.
While held, own-time layers pause and `world_ticks` layers keep counting down.
Actions: `move`/`look` (`engine/input`; wrong type -> `camera.seat_actions`),
`jump`/`sprint`/`crouch` (`locomotion`).

## Physics step outside the loop

`step_world(w, app, dt)` runs `physics_prepare` + `physics_step` on a `core.World_Ref` without
gameplay/network (`dt=0` reconciles only).

## Events (`Physics_Events`)

Cleared/filled each step and read in `react` stage. Names body/collider entities (`NONE` if
unowned; detached destructible -> group entity). Bounded box/sphere/outline `Volume`s without a
collider/body become static `Trigger` sensors (`zone_collider`, `zone_pieces`) emitting standard
overlaps.

## Queries

Read-only on `core.Ref(Physics_State)` (returns empty when `!ready`; starting inside returns
distance 0, zero normal): `raycast`, `raycast_all` (up to `QUERY_HIT_CAPACITY`), `sweep`,
`sweep_all`, `overlap_{sphere,box,capsule,cylinder}` (`complete` flag; an `Overlap_Keep`
predicate, told whether the body moves, drops entities before they take a result), `closest_point`,
`body_bounds`, `body_info` (pose, velocities, mass, center and inertia), `collider_raycast`,
`fluid_at`, `fluids_in`, `fluid_bodies` (presentation only),
`static_triangles` and `static_changes` (`Static_Cursor` with epoch overflow for navmesh).
`query_hits(layers, include_sensors)` or collider-specific `Query_Filter`. `physics_prepare`
publishes `core.World_Queries` for physics-agnostic plugins; `collider_debug_draw`/`collider_bounds`
draw editor wireframes.

`World_Query.probe` preserves the body in `World_Hit.entity` and the compound child in
`World_Hit.collider`. Shapes owned by a library report its entity for both fields.

`World_Query.sweep_drawn` uses the same sphere cast as the tick. At alpha below one, the first
cast bounds translation and rotation over `Propagation.moving` once for all views. This expands
only the dynamic tree search. Each candidate uses the drawn pose of its body with the local
collider offset. Static bodies and bodies without a world row keep their simulation poses.
Teleports use the previous pose already moved by `core.Jumps`. At alpha one no bound is needed.

## Owned bodies

Libraries (`foliage`) create entity-less static bodies via `owned.odin` (`Body_Owner`,
`owned_body_create`/`place`/`destroy`, `owned_shape_create`/`destroy`, shared scaled `owned_hulls`
with `Shape_Desc.scale`, hit lookup via `owned_body_of`/`owned_shape_user`, `body_info`).
Destructibles use `breakable_*` (`breakables.odin`). Offline bakes use `state_make` + `simulate`.

## For networking and saves

- `core.Motion` persists/replicates velocities and awake state (`bodies_group` only with
  `Pose_Target`).
- `core.Pose_Target` (`targets.odin`, `physics_pose_targets`): snaps `placed` poses, steers non-
  character `follow` bodies kinematically (shared hold with manipulation, target wins), and pins
  followed characters at target pose/velocity (`step_followed`).
- `core.Simulation_Hash` (when `Sync_Check.on`) compares runs. `proxies.odin` (`proxy_set`/
  `remove`) links external bodies (destructibles): a proxy stands in for the entity's own
  `Collider`/`Rigid_Body` (ending any body physics made until removed), accepts forces/manipulation/
  joints, and must be removed by its owner before destroying the body. Replicated
  `Joint`/`Joint_State` rebuild on config/frame changes while motor updates keep warm starts.

## Editor part

`plugins/physics/editor` provides inspector preset/settings UI (editing a preset field auto-converts
to `Custom` in one undo step), `physics.collision.*` and `physics.settle` RPCs (schemas via
`mirai rpc describe`), auto-colliders on Character/meshes, Simulate gizmo drag, **Drop** tool (`P`,
drops `Auto` meshes until Confirm or Cancel), selection collider wireframes, `collision` /
`collision.<category>` view modes, and fluid guides.

## Changing these libraries

Follow [library invariants](../SKILL.md#library-invariants). Sync `Physics_State`/body-link changes
with `destruct`/`destruct_multiplayer`, and query changes with `core.World_Query`.
