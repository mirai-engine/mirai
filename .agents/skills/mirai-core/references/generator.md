# The world generator

`cook/build/world.odin` (engine-time) parses packages with `core:odin/parser` and generates the
glue joining libraries. Run via `mirai generate <project>` (auto-run by `mirai build`, `edit`,
`play`). Compiles need `-custom-attribute:` with `build.CUSTOM_ATTRIBUTES` (the `mirai` CLI
itself uses `-ignore-unknown-attributes`).

## Which packages it reads

Scanned in library priority order (also used for tie-breaking step order):

1. Engine: `core`, `engine/**` -> `World`, `Shared`.
2. Active plugins (deps first): `plugins/<n>/runtime/**` -> `World`, `Shared`.
3. Project: `game/**` -> `World`, `Shared`.
4. Editor: engine `editor/**`, plugin `plugins/<n>/editor/**`, project `editor/**` -> `Editor`.

Skips `_test.odin`, `.`-prefixed folders, `testdata`, and packages with no attributes. Editor
packages never reach game builds.

## Attributes

Attributes attach to top-level `Name :: struct` and `name :: proc` declarations (unique per
package).

| Target | Attributes & semantics |
|---|---|
| Component | `@(component)` -> `core.Table(T)` per world. Options: `shared` (multi-writer), `locks="Type ..."` (owns `shared` rows), `replicated` / `="owner"` / `="others"` / `="object"` ([multiplayer](../../mirai-networking/references/multiplayer.md#what-the-game-declares)), `single` (at most 1 enabled row at index 0 by turn order; section/prefab/joined rows arrive disabled; `@(storage,scene)` rejected), `far` (stays enabled on section unload: `Terrain`, `Foliage`, [unloaded](../../mirai-gameplay/references/libraries.md#scene-references)), `life="runtime"` (runtime only), `life="save"` (runtime progress in saved games), `description="..."`. Field line comments populate `Table_Info.fields`. |
| Storage | `@(storage)` holds one value. Options include `shared` (multiple writers), `queue` (many push, owner takes), [lifetimes and hooks](#storage-hooks), and [settings](../../mirai-projects/references/projects.md#project-settings). |
| Step | `@(step="phases")` (`input`, `fixed`, `frame`, `late`, `ui`, `render`, `release`; `release` game-only; `ui` engine/editor-only). Options: `loops="game editor"`, `stage="..."` (default `intent`), `after="..."`, `before="..."`, `requires="A B"` (each table needs active rows or unseen removals), `server` (skipped on `Client` incl. resimulation; never on queue consumers). |
| Other | `@(net_message)` (`from`, `reliable`, [messages](../../mirai-networking/references/multiplayer.md#what-the-game-declares)), `@(draw="name")` and `@(ui="name")` (`proc(^ui.Context, ui.Draw_Node)`, `World_Info.draws`, [gui](../../mirai-gameplay/references/libraries.md#gui)), `@(params)`, `@(names)`/`@(name_bits)`/`@(name)`/`@(name_requires)`/`@(actions)` ([named ids](core.md#named-ids)), `@(record="...")` (`records_gen.odin` only, plain data, [game data](core.md#game-data)). |

```odin
@(component, replicated, description = "Health points.")
Health :: struct { current, max: f32 }
HEALTH_DEFAULT :: Health{current = 100, max = 100}

@(storage, queue)
Damage_Requests :: struct { queue: core.Queue(Damage_Event) }

@(step = "fixed", stage = "react", server, requires = "Health")
damage_apply :: proc(reqs: ^Damage_Requests, healths: ^core.Table(Health)) {
    for d in core.take(&reqs.queue) {
        if h := core.edit(healths, d.target); h != nil { h.current -= d.amount }
    }
}
```

Each `@(net_message)` has one direction. Omit `from` or write `from="server"` to send to clients.
Use `from="client"` to send to the server, or `from="owner"` for a client sending about an entity
it owns. Use separate message types for opposite directions. The generator rejects empty,
repeated and unknown senders. `core.message_direction(info)` returns `.To_Client` or `.To_Server`.

### Initial values

Generic creation and storage init/clear use package-level `NAME_DEFAULT` or `name_default()`
(uppercase or `snake_case`; zeros if absent). `@(actions)` enums use `<ENUM>_DEFAULTS` or
`<enum>_defaults()` returning `[E]Action_Bindings`. Saved scenes load saved bytes, not defaults.

- **Strict literals:** any `T{...}` / `pkg.T{...}` literal (outside its default declaration) for
  a type with a default MUST name every field that default sets nonzero, or generation fails.
  Start from the default (`v := phys.WALK_DEFAULT`) and override; use a variable (`none: T`) for
  intentional zeros. Comparisons/field reads are exempt.

### Storage hooks

A plain world storage follows its entities on copy and swap. Clearing the world resets it.
Choose at most one `life` value. Keep variable-length data in flat world pools. A row in a pool
cannot contain a dynamic array. Maps and procedure pointers cannot be stored in a world.
Use `core.Pool(T)` for packed ranges of plain values. Store a group index per owner. Borrow
the slice with `pool_items` and reacquire it after changing the size of any group.
Source catalogs with explicit copy and free hooks may own asset pages. Such entries have
`id:base.Asset_Id` and cannot contain entity handles.

| Storage | Copy and swap | Clear | Owner |
|---|---|---|---|
| Default | Yes | Reset | World |
| `life="keep"` | Yes | Keep | Run |
| `life="persist"` | Yes | Keep | Run and [player profile](../../mirai-gameplay/references/libraries.md#save) |
| `life="transient"` | No | Reset | World scratch. The application retains `World_Id` |
| `life="host"` | No | Keep | Application |
| `life="world_host"` | No | Keep | Application, one per `World_Id` |
| `life="setting"` or `life="machine"` | Yes | Keep | Project or machine |
| Editor package | No | Keep | Editor |

A profile holds plain data. It excludes queues, events, entity handles, dynamic arrays,
slices, maps, pointers, unions and strings. A `life="world_host"` value lives in
`core.By_World(S)` and can be nil outside an application. Receive it by pointer or reference.
Only a component can use `life="runtime"`, `life="save"` or `replicated`.
The `transient` field tag controls serialization independently of storage lifetime.

Components default to authored, saved rows. All three lifetimes copy in Play and rollback.
A component can hold entity handles. Its nested structs and fixed arrays must also be plain.
Generation rejects dynamic arrays, slices, maps, pointers, unions and strings in component rows.
Documents, Add Component, Duplicate and undo omit runtime and runtime-saved rows. A saved game
includes `@(component,life="save")` rows and remaps their entity handles on load.

`mirai generate` and `mirai check` warn about unguarded fixed writes to host storage, including
local aliases, references in loops, named struct fields and mutable call arguments.
Pass read-only inputs by `core.Ref` and guard writes with
`!time.resimulating`. Reserve `@(storage,life="world_host",replay_driver)` for network or rollback
state that handles replay itself, such as a journal that deduplicates repeated events.
Use `@(storage,life="host",shared,replay_driver="cache")` only for caches keyed by their inputs that
can be populated during replay with the same result. Guard eviction separately.

The generator discovers public procedures beside the storage, including in another file of
its package. Use the type's snake case, independent of any package prefix on the world field.
Generation rejects a suffix one edit or adjacent transposition away from a hook, including
`_copykept` and `_save_preapre`. It also checks the prefix when the first parameter points to
the storage. For `Nav_Cache` the optional hooks are as follows.

| Name | Signature | Purpose |
|---|---|---|
| `nav_cache_copy` | `proc(dst,src:^Nav_Cache) -> bool` | Copy into a world. Return false on allocation failure. |
| `nav_cache_copy_kept` | `proc(dst,src:^Nav_Cache) -> bool` | Copy into rollback history. Otherwise history uses the ordinary copy. |
| `nav_cache_swap` | `proc(a,b:^Nav_Cache)` | Exchange state without allocation. |
| `nav_cache_diff` | `proc(a,b:^Nav_Cache,buf:[]byte) -> string` | Explain a difference in the buffer or return an empty string. |
| `nav_cache_free` | `proc(value:^Nav_Cache)` | Release owned resources. |
| `nav_cache_reset` | `proc(value:^Nav_Cache)` | Reset a plain storage while reusing capacity. |
| `nav_cache_save_prepare` | `proc(value:^Nav_Cache,world:core.World_Ref) -> bool` | Materialize saved components. False aborts the save. |

Only `_free` applies to application, editor and transient storages. Only resettable storages
can provide `_reset`. Queues and settings cannot provide `_save_prepare`. Without hooks,
`core.value_copy` and `core.value_free` handle dynamic arrays and slices, swap exchanges bytes,
and clear frees, zeros and restores the default.

## Where the data goes

```text
.mirai/gen/
  editor_world/world.odin    package world: World, Shared, Editor, info()
  shipped_world/world.odin   game world without dev plugins (game build only)
  game/main.odin             .mirai/gen/game/main.odin — shipped entry: host.player_run
  editor/main.odin           .mirai/gen/editor/main.odin — dynamic lib: exports mirai_project_info
```

`gen` is the `generated` collection (rewritten only on diff). Fields use `snake_case` (prefixed
with package name on collision/keyword); imports alias as `p_<name>`. `info()` builds
`core.World_Info` via `core.world_info_index` ([reflection](core.md#world-reflection));
`core.world_init`/`destroy`/`copy`/`copy_changed`/`swap`/`clear` loop over `World_Info` (leaving
`Id` index synced, [identity](core.md#persistent-identity)).

## Parameters

Bound by type in any order:

- Tables: `^core.Table(C)` (write), `^core.Table(C,.Read)` (read; helpers take
  `^core.Table(C,$A)`).
- [Owned rows](core.md#network) use `core.Owned(C)` or `core.Owned(C,.Read)` by value, including
  inside `@(params)`. The generator binds the corresponding table access and a shared read of
  `core.Remote`. The same writer, ordering and settle rules apply as for the table itself.
- Storages: `^S` (write), `core.Ref(S)` (read ptr), `S` (copy for small storages),
  `core.Stamp(S)` (for `core.touched`).
- World & entities: `core.Ref(core.Entities)`, `core.Commands`
  ([commands](core.md#creating-with-components-of-other-libraries)), `core.World_Ref`,
  `core.World_Read` (read-only reflection/queries, no settle or revision bump). A step that
  makes a `core.World_Ref` of its `World_Read`, itself or in a helper it hands it to, is a
  generator error: it writes, so it receives `core.World_Ref`.
- App & data: `^host.Assets`, `^render.Renderer` (plugins via `engine/render`),
  `^host.Frame_Extras`, `^audio.Mixer` (games via `engine/audio`), `^jobs.Job_System`,
  `runtime.Allocator` / `mem.Allocator`, `^core.Texts`, `^host.App`, `core.Records(T)`,
  `core.Inbox(M)` (of `@(net_message)`, reads `core.Net_Messages`), `@(params)` by value.

### Parameter groups

`@(params)` bundles parameters into a by-value struct (expanded recursively; duplicate read-only
fields bound once; duplicate writes across loose params/groups are errors; write fields keep
single-writer rules):

```odin
@(params)
Placer :: struct {
    transforms: ^core.Table(core.Transform),
    parents:    ^core.Table(core.Parent, .Read),
    places:     ^core.Places,
    jumps:      ^core.Jumps,
}
```

- Generic `struct($E:typeid)` binds an `@(actions)` enum (`inp.Input_Of(Walk_Action)`), setting
  its `@(names,actions)` field to `E`'s base offset.

Use a group when a step needs all its fields.

- `core.Pose_Read` reads local `transforms`, `parents` and world transforms (`worlds`).
- `core.Sim_Clock` supplies `time`, `clock` and the read-only `paces` table for
  `core.own_time(sim.time, sim.clock, sim.paces, e)`.
- `scene.Signal_IO` reads `signals` and the step's `events.items` and writes `requests` for
  `scene.emit(io.requests, io.signals, e, .On_Started)` or `scene.signal`.
- In `fixed`, `inp.focused_body(input)` on `inp.Input_Of(Action)` returns the focused local
  seat's body or `core.NONE`.

Update HUD mirrors from current simulation state in `@(step="late")` or `@(step="frame")`.
These steps run once per displayed frame, after any replayed ticks. For presentation input
use `inp.Frame_Input_Of(Action)`.

## Rules the generator checks

`mirai generate` lists every error with file, line and fix:

- Unknown param type, wrong app-part form (e.g. `host.Assets` by value), defaulted param, or
  non-void step return.
- Multi-library write to non-`shared`, non-`queue` table/storage in same loop (use a `queue`).
- `queue` on non-storage or storage with `core.Events`, unknown `events` option, conflicting
  storage lifetimes, and an invalid [hook signature](#storage-hooks).
- `order=` (removed—use `stage` + `after`/`before`), unknown stage/phase/loop, missing `after`/
  `before` target, cross-stage `after` to later stage, dependency cycles, duplicate step/type
  name.
- `server` without `core.Network`; editor step in `game` loop; `game`/`fixed` step reading
  editor data, `ui` step in a game or project plugin runtime,
  `release` outside `game`.
- `locks` on non-`shared` component; invalid `@(params)` (empty, pointer param, editor bundle in
  library, duplicate write binding, bad generic); omitted nonzero default field in literal;
  `[E]Action_Bindings` inside a struct; invalid `replicated`/`net_message`/`record`; [dedicated
  server](#dedicated-server) violations.

### Dedicated server

`--dedicated` ([arguments](host.md#arguments)) skips `ui` and `render`. In every project, a
`game` step running only in `ui`/`render` (with or without `release`) is rejected if it:

- is `server`; writes a `replicated` component; takes `core.Commands`; or writes a non-`queue`,
  non-events table/storage that another phase reads and no other phase writes.

## Generated functions

Each step generates `call_<name>` (binding, settle, `app.step_ns`, profile zone
([profiling](host.md#the-frame)), `core.CHECK_WRITES` wrappers) and per-phase callers
(`game_fixed`, `editor_frame`, etc.) wired into `info.steps[i].call` and
`info.order[loop][phase]` for `core.world_run` ([reflection](core.md#world-reflection)).

- Settles each `^Table` after the step; `Commands`, `World_Ref`, `Disabled`, or `Parent`
  triggers full `core.settle` (only visits tables marked dirty via `raw_follow`—hand-built
  worlds scan all). `core.Ref(core.Entities)` triggers no settle.
- `^S` bumps storage revision before running (`queue`-only storages only when length/dropped/
  refused changes; `Events` cursors only on cursor movement; `World_Info.events_age` trims aged
  events). Table `version` moves only on actual row writes ([tables](core.md#tables)).

### Order

Every phase runs 7 fixed stages (`begin`, `input`, `intent` default, `apply`, `simulate`,
`react`, `end`). In `fixed`: `begin` (core/net start, pose targets) -> `input` (actions, seats,
`Move_Input`) -> `intent` (game logic/requests) -> `apply` (spawns, paths, anim sample) ->
`simulate` (locomotion, ragdolls, fields, terrain, places, physics step) -> `react`
(destruction, post-physics anim, contacts) -> `end` (transforms, particles, net publish).

- Use `stale="A B"` only for reads before the first writer in a later stage of the same
  phase and loop. The intent stage and late phase may read derived rows from the previous pass;
  game steps in `fixed` `intent` may also read non-game plugin/engine storages from the previous
  pass without `stale`. Shared data, logs and explicit ordering need no annotation. A library only
  accounts for writers in its own code and dependencies. A game sees all active writers. Generation
  rejects empty, duplicate and ineffective entries in a complete schedule.
- **Within a stage:** library order, respecting: (1) `after`/`before` names, (2) `queue` push
  before owner take, (3) write before read. Priority: **name > request > read** (cycles are
  errors resolved by one explicit name).
- Use `after`/`before` only for non-data edges (reading previous tick, breaking cycles,
  `shared`/`Commands`/app ordering, e.g. `before="physics_prepare"`, `net_tick_tail`). Name only
  engine or depended-plugin steps.

### What a parameter declares

- `^Table(C)` -> single writing library (unless `shared`): any of its steps, ordered by
  `after`/`before`; a shared `@(params)` keeps each signature short. `CHECK_WRITES`, settled after
  step (`Disabled`/`Parent` -> full settle). `^Table(C,.Read)` / `Ref(S)` / `S` -> read-only, no
  settle/revision.
- `^S` -> owner/queue/shared write, bumps revision. `Events` read -> per-step cursor view
  (copied with `World` for `fixed`, frame-local otherwise).
- Steps run serially; parallelize internally with `^jobs.Job_System`. `context.temp_allocator`
  clears on step return.

## Outputs

- `.mirai/gen/game/main.odin`: `os.exit(host.player_run(&info, <exe_dir>, "", os.args[1:]))`
  (shipped binary merges `settings.mirai`,
  [settings](../../mirai-projects/references/projects.md#project-settings)).
- `.mirai/gen/editor/main.odin` and `.mirai/gen/play/main.odin` (generated, never tracked `editor/`
  sources): `package mirai_project` exporting `mirai_project_info`
  ([binaries](../../mirai-projects/references/projects.md#engine-binaries),
  [host](host.md#project-libraries)). `editor` imports `generated:editor_world`, `game` imports
  `generated:shipped_world`.
- `worlds_gen_test.odin`: generated per test package with `@(test_world)` via
  `test_worlds_write` ([test worlds](core.md#test-worlds)).

## Changing the generator

- Add new attributes to `CUSTOM_ATTRIBUTES`, `type_read`, `table_row`/
  `storage_row` (shared by game and test worlds), and [attributes](#attributes); update all
  consumers together.
- Generator is syntax-only (compiler computes sizes/aligns). `info` pointers come from
  `type_info_of` inside the project library. `Table_Info.game` marks non-plugin `project:`
  types.
- Verify:

```sh
mirai test cook/build
mirai generate templates/empty && mirai generate templates/game && mirai generate demo
```

Then compile editor/game and run player
([project verification](../../mirai-projects/SKILL.md#verification)).
