---
name: mirai-physics
description: Mirai physics - bodies, colliders, collision presets, joints, queries, buoyancy,
  force fields, characters that walk, jump, fly, swim, slide and mantle (`locomotion`), wheels,
  and things that break (`destruct`). Use to write gameplay with bodies or characters, or to
  change the solver.
---

# Mirai physics

Physics is a first-party plugin that a project activates. Its solver
(`plugins/physics/runtime/sim`, package `mirai_physics`, imports only `std/*`) is the model and
does not know what an entity is. The integration (`plugins/physics/runtime`) uses it on the world
tables and is the only package that imports it. The game and the other plugins, `destruct` and
`locomotion` among them, use the public API of the integration, never the solver. It shares
`core` tables with networking ([networking](../mirai-networking/SKILL.md)).

## Map

- Bodies, shapes, step, joints, queries, snapshot, debug draw →
  [bodies and shapes](references/physics.md#bodies-and-shapes), [step](references/physics.md#step),
  [joints](references/physics.md#joints), [queries](references/physics.md#queries),
  [snapshot](references/physics.md#snapshot-and-determinism) and
  [debug draw](references/physics.md#debug-draw)
- `std/spatial` → [physics.md#stdspatial](references/physics.md#stdspatial)
- Water: fluid volumes →
  [physics.md#fluids](references/physics.md#fluids); liquids in vessels →
  [physics.md#liquids-in-vessels](references/physics.md#liquids-in-vessels),
  [sloshing](references/physics.md#sloshing), [shallow water](references/physics.md#shallow-water),
  [boxes](references/physics.md#boxes), [volume of fluid](references/physics.md#volume-of-fluid);
  buoyancy, drag and the surface query → [physics.md#fluids](references/physics.md#fluids); the
  character in a fluid → [character.md#in-a-fluid](references/character.md#in-a-fluid); `Fluid`,
  `fluid_at`, `fluids_in` → [engine.md](references/engine.md#components)
- Physical character (capsule, support, `Character_Move`) →
  [data and lifecycle](references/character.md#data-and-lifecycle),
  [the body](references/character.md#the-body) and [step](references/character.md#step);
  its own vertical (walking around a planet, `core.Vertical`) →
  [character.md#the-vertical](references/character.md#the-vertical)
- Walk, jump, fly, swim, layered movements, turning toward the look, game modes (the `locomotion`
  plugin) →
  [engine.md#locomotion](references/engine.md#locomotion); at normal speed in slow motion
  (`core.Own_Pace`) → [engine.md#own-pace](references/engine.md#own-pace)
- Breakable bodies of the solver (pieces, bonds, damage in m/s, cut, state, poses, copy) and
  their facade `physics.breakable_*` → [with the world](references/destruction.md#with-the-world),
  [construction](references/destruction.md#construction),
  [damage and fields](references/destruction.md#damage-and-fields),
  [removal](references/destruction.md#removal), [cut](references/destruction.md#cut) and
  [reading and replay](references/destruction.md#reading-and-replay)
- `Rigid_Body`, `Collider`, `Character`, `Joint`, requests, queries (`character_capsule`,
  `character_landing` among them), pose targets, proxies →
  [components](references/engine.md#components),
  [collider fields](references/engine.md#collider-fields),
  [binding and world step](references/engine.md#binding-and-world-step),
  [requests](references/engine.md#requests) and [queries](references/engine.md#queries)
- Categories and presets declared in code, sensors, `Collision_Settings` and pushes →
  [collision](references/engine.md#collision-categories-and-presets)
- Solver push rules (pairs that yield) →
  [physics.md#contact-rules](references/physics.md#contact-rules)
- A body in two places and shapes cut by boxes (`Body_Twin`, `Collider_Cuts`, the portals) →
  [physics.md#twins-and-cuts](references/physics.md#twins-and-cuts)
- `Destructible` in the data world, requests, recording and playback (time rewind), reflection,
  networking → [components](references/engine-destruct.md#components),
  [configuration and setup](references/engine-destruct.md#configuration-and-setup),
  [requests and movement](references/engine-destruct.md#requests-and-movement),
  [reflection, queries and events](references/engine-destruct.md#reflection-queries-and-events)
  and [network](references/engine-destruct.md#network)
- Breaking or digging terrain (craters, debris, pieces with physics per material): not `destruct`
  → [what can be dug](../mirai-world/references/terrain.md#what-digging-leaves)
- Bodies a library makes from its own data (the cells of a foliage, what breaks), the capacities
  of the simulation, who may import the solver → [owned bodies](references/engine.md#owned-bodies)
- `core.place` on a body → [engine.md#requests](references/engine.md#requests);
  `core.World_Queries` (cameras, feet) → [engine.md#queries](references/engine.md#queries)
- Editor part (collider preset, collision settings, `physics.collision.*` API, Simulate, dropping
  objects to rest with `physics.settle` and the Drop tool, Collision view modes) →
  [engine.md#editor-part](references/engine.md#editor-part)

## Workflow

1. Find the stage: `world_step` in `sim/solver.odin` runs them in order and each has its file
   (`contact.odin` pairs, `collide.odin`, `gjk.odin` and `mesh.odin` geometry, `contact_solver.odin`
   and `joint_lanes.odin` constraints, `island.odin` sleep, `ccd.odin` bullets, `fluid*.odin`,
   `character.odin`, `breakable*.odin`, `snapshot.odin`).
2. Decide whether new data is **state** (it affects a later step: it goes in the snapshot, see
   [snapshot](references/physics.md#snapshot-and-determinism)) or **scratch**, made again every
   step.
3. Write the test next to the code (`*_test.odin`, name as a sentence) and run only the affected
   ones.
4. If the behavior changed, update the reference of the topic.

## Invariants

- **Own Odin implementation:** solver (`plugins/physics/runtime/sim`) is built from scratch in
  Odin (Jolt architecture/collision, Box2D/Box3D substepped soft-constraint solver, Chaos
  character) with zero third-party physics libraries.
- **Deterministic across worker counts:** identical state and inputs yield bit-identical results
  regardless of thread count—no address or arrival-order dependence, sorted pair creation,
  parallel element writes with serial index-ordered side effects.
- **Snapshot-complete, chunk-stamped state:** everything affecting future steps lives in
  padding-free, pointer-free state structs (`state_arrays`, trees, `World_State`, characters,
  breakables). Pool writes stamp chunks (`*_get` vs `*_read`); idle/sleeping steps copy zero
  bytes, and restore zeroes newer slots so generations repeat.
- **Zero step allocation:** `world_init` preallocates per `World_Desc` (breakable pools allocate
  lazily on first breakable); overflow returns null handle and increments `Stats`. Shared
  geometries (`hull_create`, `mesh_create`, `heightfield_create`) are allocating transactions.
- **No game rules in solver:** characters execute `Character_Move` (walking/jumping/flying live
  in `locomotion` or game code); breakables live in solver state, apply damage in m/s along bonds
  at step end, and replay deterministically via events/states without geometry.

### Library invariants

- **Existence vs pose:** rows own existence (`Rigid_Body`, `Collider`, `Character`, `Joint`);
  `sim.World` owns pose (`Rigid_Body`/`Character` lock `core.Transform`). Move via
  `Body_Requests`, teleport via `core.place`, impose external pose via `core.Pose_Target`, or
  link external bodies via proxies—never write a body's `Transform` directly.
- **Strict solver boundary:** only `plugins/physics/runtime` imports `sim` (`mirai check` rejects
  imports anywhere else, including tests/tools/games). Other plugins use the `physics` facade
  (`owned_*`, `breakable_*`, `Character_Move`); `locomotion` sits above `physics` with no
  reverse import.
- **Character facing and drive:** a `Character`'s body and look both face `-Z`, driven solely via
  `Character_Move` (from `locomotion` reading `input.Move_Input`, or a custom mode claiming it
  each tick). Collision belongs to `Collider` via named presets in `Collision_Settings`—never
  patch collider filters at runtime.
- **Rollback and diagnostics:** `physics_step` and `destruct_step` run in `fixed` and repeat on
  rollback; all simulation-affecting state lives in tables or `Physics_State`, and rejections
  report [`core.Problems`](../mirai-core/references/core.md#problems) naming the `Physics_Settings`
  fix (counters in `Physics_State.stats` are statistics only).

## Verification

- `mirai check` and focal `mirai test <pkg> [file_test.odin] --no-gpu` for touched packages:
  - Solver & spatial: `plugins/physics/runtime/sim` (`solver_test.odin`, `snapshot_test.odin`,
    `snapshot_fuzz_test.odin`, `character_test.odin`, `breakable*_test.odin`, `ccd*_test.odin`,
    `joint_test.odin`, `fluid_test.odin`, `query_test.odin`), `std/spatial`.
  - Integration & editor: `plugins/physics/runtime` (`sync_test.odin`, `collision_test.odin`,
    `joints_test.odin`, `characters_test.odin`, `breakables_test.odin`, `fluids_test.odin`,
    `planet_test.odin`), `plugins/physics/editor`.
  - Locomotion & destruct: `plugins/locomotion/runtime`, `plugins/locomotion/editor`,
    `plugins/destruct/runtime`, `plugins/destruct_multiplayer/runtime`; twins/cuts:
    `plugins/portals/runtime`; grounding: `demo/game/grounding_physics_test.odin`.
- Determinism on solver/contact/character changes: run `snapshot_test.odin`,
  `snapshot_fuzz_test.odin`, `solver_test.odin`, and `bench_test.odin` (worker-count parity).
- Live smoke (integrator/solo): `templates/game` headless run, demo `destruction` and `control`
  scenes, and [multiplayer
  verification](../mirai-networking/references/multiplayer.md#verification).
- Benchmarks (only when asked): `mirai test plugins/physics/runtime/sim --release
  -define:PHYSICS_BENCH=true` (and `std/spatial --release -define:SPATIAL_BENCH=true`); CCD
  comparison via `scripts/bench_compare.py` (`physics` scenario).
