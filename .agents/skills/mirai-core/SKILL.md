---
name: mirai-core
description: Tables, components, storages, loop steps and entities of Mirai (`core`), the world
  generator (`@(component)`, `@(storage)`, `@(step)`) and the application (`host`). Use when
  declaring data or loop functions, on a generator error, or when changing worlds, waits, game
  records, assets at run time or the player.
---

# Mirai data core

A game is a struct in memory and a list of functions that transform it
([architecture](../../../docs/ARCHITECTURE.md)).

## Map

- Entities, tables, stamps and owners: [core](references/core.md#tables).
- Finding an entity by `Id` and giving new `Id`s:
  [identity](references/core.md#persistent-identity).
- Queues, requests and events: [queues](references/core.md#queues-and-references).
- Waiting some seconds, cooldowns, countdowns and a rate that changes (`Cooldown`, `Countdown`,
  `Anchored_Clock`, `deadline`, `due`):
  [waiting](references/core.md#waiting).
- `Time`, `Frame_Time`, `Input`, `View`, `Jumps`, pause and slow motion (`Clock`) and an entity
  that keeps its pace in it (`Own_Pace`, bullet time):
  [storages](references/core.md#core-storages).
- Role of this end of a session, `Remote`, `owned`, `Motion`, `Pose_Target` and what a world opens
  to the network: [network](references/core.md#network).
- Teleporting or placing an entity without knowing who owns its `Transform` (`place`, `Places`):
  [requested places](references/core.md#requested-places).
- Rays and spheres against the world regardless of physics (`World_Queries`, `world_query_read`):
  [world queries](references/core.md#world-queries); the ground regardless of terrain
  (`Ground_Queries`, `ground_query`, the boxes where it changed or is not loaded):
  [ground](references/core.md#ground); births of effects regardless of vfx (`Births`,
  `Birth_Channel`): [births](references/core.md#births).
- Transforms and hierarchy: [transform](references/core.md#transform-and-hierarchy); children,
  subtrees, ancestors and world poses: [queries](references/core.md#queries).
- Code that does not know the game types: [reflection](references/core.md#world-reflection).
- Named values that the code declares and that the data, the API and the editor name (modes,
  actions, categories; `@(names)`, `@(name_bits)`):
  [named ids](references/core.md#named-ids).
- Game data catalogs (`.records` with their columns, `records_gen.odin`, `core.Record(T)`,
  `core.Records(T)`) and texts by key (`core.Text`, `core.Texts`):
  [game data](references/core.md#game-data).
- What a function could not do, with its entity and how to fix it:
  [problems](references/core.md#problems).
- The world of a test (`@(test_world)`, `test_info`, `test_world_init`) and what a library gives
  the tests of others: [test worlds](references/core.md#test-worlds).
- Attributes and their rules: [generator](references/generator.md#attributes).
- Parameter types of a function: [parameters](references/generator.md#parameters).
- Grouping parameters in a struct that several functions or a helper receive (`@(params)`,
  `core.Placer`): [groups](references/generator.md#parameter-groups).
- Settle and call of the functions: [generated
  functions](references/generator.md#generated-functions); in which order they run (stages, `after`,
  `before`): [order](references/generator.md#order).
- A function that only runs where the rules are decided (`server`):
  [attributes](references/generator.md#attributes).
- Application, frame, several views and profiling: [host](references/host.md#the-application); a GPU
  that stops working: [GPU failure](references/host.md#gpu-that-stops-working).
- Arguments and exit codes of the player, and how a plugin takes its own (`launch_flag`):
  [player](references/host.md#the-player).
- Meshes, materials and assets at run time: [assets](references/host.md#loaded-assets).
- Loading the library of a project: [libraries](references/host.md#project-libraries).
- Project commands and build: [projects](../mirai-projects/SKILL.md); game libraries:
  [gameplay](../mirai-gameplay/SKILL.md).

## Workflow

### Declare data and functions

1. Declare plain-data structs with `@(component)` or `@(storage)` (no pointers or dynamic
   ownership in components; optional `description="..."` metadata). Field options live in
   `mirai:"..."` tags ([tags](../mirai-assets/references/serial.md): `transient`, `local`,
   `readonly`, `hidden`, `text`, `hex`, `color`, `angle`, `unit=`, `min=`, `max=`, `precision=`,
   `bits=`, `section=`, `owned`, `generated`, `advanced`).
2. Declare nonzero defaults as `NAME_DEFAULT` or `name_default()` in the same package; any literal
   omitting a nonzero default field is a generator error
   ([initial values](references/generator.md#initial-values)).
3. Declare loop steps with `@(step="<phases>")` (no return value); parameters declare exact
   read/write access ([parameters](references/generator.md#parameters)). Group shared parameters
   in a by-value `@(params)` struct ([groups](references/generator.md#parameter-groups)). Minds
   run in a fixed `server` step calling `behavior.minds_run`
   ([minds](../mirai-world/references/behavior.md#minds)).
4. Non-`shared` tables and storages have one writing library (multiple steps ordered by
   `after`/`before`); other libraries send requests via `@(storage,queue)` (`core.Queue(T)`) and
   read results via `core.Events(T)`.
5. Create entities with foreign components via `core.Commands`
   ([commands](references/core.md#creating-with-components-of-other-libraries)) or a library
   service (`scene.spawn`, `spawn.spawn`), finishing setup with `core.commands_added` or
   `core.staged` without `world_settle`. Reserve `core.World_Ref` for type-erased engine code.
6. Order steps with `stage` (default `intent`), letting parameter data flow order within a stage;
   use `after`/`before` only for non-data edges ([order](references/generator.md#order)). Mark
   authority-only steps `server`.
7. Represent waits as target ticks (`core.Cooldown`, `core.Countdown`, or `core.later`), never
   per-tick countdowns ([waiting](references/core.md#waiting)).
8. Run `mirai generate` to check errors; inspect generated code in `<project>/.mirai/gen/` (never
   edit it).

### Change `core`, the generator or `host`

1. Update references and all consumers (`engine/*`, `editor/`, `templates/`, `demo/`) together.
2. Layout changes in `core` affect [editor
   reload](../mirai-editor/references/editor.md#build-and-reload).
3. New attributes follow [changing the generator](references/generator.md#changing-the-generator).

## Invariants

- **One coordinate convention:** right-handed, +Y up, +X right, -Z forward across all entities,
  cameras, lights, input axes and `World_Widget`s (the engine picks the shown face; games never
  add a half turn). Portals and mirrors face +Z.
- **Dense table per component, plain data only:** components hold plain copyable POD data (no
  dynamic arrays, slices, maps, pointers, unions or strings). Separate computed rows with
  `life="runtime"` and saveable runtime progress with `life="save"`. Record schemas are declared
  only by `.records` files (`records_gen.odin`), never hand-written `@(record)`.
- **Explicit access and single writer:** steps touch only their parameters (and only the app
  subsystems they need; `^host.App` is for app code itself) and run serially—fan out heavy work
  with `std/jobs`. One handle per table (`^core.Table(C)` writes, `^core.Table(C,.Read)` reads);
  reads never stamp, writes request rows (`edit`/`edit_at`/`free`/`writable`) and hold until
  settle. The generator does not detect mutable package globals: audit them manually.
- **Named stages, data-driven order:** order phases with `stage` (`order=` is an error); within a
  stage, `after`/`before` > `queue` push-before-take > write-before-read. Mark server-only steps
  `server`.
- **Deferred structural changes and disabled invisibility:** `add`/`remove`/`destroy` apply at
  step end (`pending`); store `core.Entity`, never pointers. Disabled rows stay out of
  `count`/`get`/`has`/`row_of` (use `raw_*` for inspection/serialization).
- **Two change channels:** state via `core.changes`/`touched`/`reshaped`/`added` (never walk
  stamps by hand), occurrences via cursor-read `core.Events(T)`. Waits store target ticks
  (`Cooldown`/`Countdown`/`later`), never per-tick decrements or coroutines.
- **Simulation vs frame & rollback:** `core.Time` is the sole simulation clock; `fixed` may
  replay with `Time.resimulating == true` (guard host/external writes; see
  [storage hooks](references/generator.md#storage-hooks)). `Input`/`Input_Of` outside `fixed` are
  generator errors. Frame presentation reads `life="transient"` `Frame_Time`/`Frame_Input`.
- **World data is block-copied POD.** Use `host.app_world_replace` for whole worlds and
  [prediction history](references/host.md#the-application) for corrections. Per-world sockets,
  mirrors and `Problems` use `life="world_host"`. App-wide singletons (`life="host"`) key worlds
  by `core.World_Id`, never addresses.
  Walk reflected world types via `^runtime.Type_Info`, never `typeid`.
- **Runtime failures are `core.Problems`:** report via `core.report(problems, e, "lib.cause", ...)`
  with actionable fixes; reserve storage counters for statistics.
- **Layering and safety:** never import higher layers or editor packages from runtime; never crash
  on valid input ([AGENTS.md](../../../AGENTS.md#principles)).

## Verification

- `mirai check` on touched packages (`core`, `host`, `cook/build`, `engine/<lib>`, and `demo/game`
  on contract changes).
- Focal tests (`--no-gpu` unless GPU changed):
  - `mirai test core --no-gpu` (or focal `table_test.odin`, `deadline_test.odin`, `place_test.odin`,
    `world_copy_test.odin`, `records_test.odin`).
  - `mirai test host --no-gpu` (focal `steps_test.odin`, `assets_geometry_test.odin`,
    `content_interface_test.odin`; GPU: `mirai test host gpu_failure_test.odin`).
  - `mirai test cook/build --no-gpu` (focal `stages_test.odin`, `test_worlds_test.odin`,
    `records_test.odin`), plus `mirai generate` on `templates/empty`, `templates/game`, `demo`.
- Cross-package ripples when changing contracts:
  - Hierarchy/propagation: `engine/render`, `plugins/vfx/runtime`, `plugins/animation/runtime`,
    `editor`.
  - World copy/rollback/`Id`: `engine/save`, `plugins/multiplayer/runtime`,
    `plugins/physics/runtime`, `plugins/terrain/runtime`, `plugins/destruct/runtime`, `editor`.
  - Game data (`.records`): `asset`, `cook/records`, `editor` (`api_records_test.odin`).
- Catch unstamped writes or stale edit pointers past settle: add
  `"defines": ["MIRAI_CHECK_WRITES=true"]` to the project manifest (debug only, copies tables
  every step).
