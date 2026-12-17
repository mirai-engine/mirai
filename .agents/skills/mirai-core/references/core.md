# `core`: entities, tables and the world

`core` (layer 3) imports only `std/base`, `std/input`, `std/math`, `std/serial`.

## Entities

`core.Entity` (`base.Entity`) is a generational handle; `core.NONE` is zero (no entity uses
index 0). `std/serial` remaps `Entity` fields on save, load and replication.

- `destroy` bumps generation immediately (`alive` becomes false); rows clear at next `settle`,
  reusing indices in ascending order.
- `entities_clear` bumps all generations before releasing so old handles never revive across
  scene loads. `entities_*` belong to the generated world and `scene`/`save`, not loop code.

### Disabled entities

`Disabled` (`@(component,shared)` tag) disables an entity and its subtree:

- Components keep values but are invisible to `count`, `get`, `has`, `row_of`. Base `core`
  tables (`Transform`, `World_Transform`, `Parent`, `Name`, `Id`, `Disabled`) stay enabled
  (findable by `Id`, movable, reparentable).
- Own `Disabled` and effective `entity_off` are separate: enabling a parent keeps children with
  own `Disabled` or per-component `disable` off. Children born under disabled parents start off.
- `core.settle` recomputes off-state only when `Disabled` or hierarchy changes and moves rows
  in the same settle. Libraries see remove/add (no turn-on callbacks); networking keeps the
  object and disables the replica except section-disabled ones
  ([network](../../mirai-networking/references/multiplayer.md#what-the-game-declares)).

### Transient entities

`Transient` (`@(component,shared)` tag) leaves an entity and its subtree out of saved games
(projectiles, effects, previews the game makes again); scenes and prefabs still keep it
([save](../../mirai-gameplay/references/libraries.md#save)).

### Persistent identity

`Id` (`base.Entity_Id`, 0 = none) identifies entities in scenes, prefabs, saves, networking and
editor API. `Entities.ids` maps `Id` to `Entity` in O(1):

- `entity_of` reflects the last settle of `Id` (unsettled adds are not found; destroyed entities
  stop matching immediately); `id_of` reads the row.
- Index follows `Id` `changes`; `world_copy`/`world_swap` carry it (`ids_moved`). Duplicate
  `Id`s keep the first indexed until it leaves. OOM rebuilds at next settle.
- New `Id`s come from `base.entity_id_next`: `id_new` in a world (skips live settled `Id`s),
  `asset.scene_new_id` in documents.

## Tables

`core.Table(T)` stores dense parallel values, entities and stamps plus a paged entity-to-row map
(empty table = zero memory). Enabled rows occupy `0..<count(t)`; swap-remove never mixes
sections.

- **Access in type:** `^Table(T)` writes; `^Table(T,.Read)` reads (compile error on write); read
  helpers take `^Table(T,$A)`.
- **Iteration:** `it:=core.rows(t)` then `for e,v in core.each(&it)` borrows enabled rows as
  `Ref(T)`. With write access, `each_edit(&it)` returns `^T` via `edit_at` for each visited row.
  Both leave the current index in `it.row`.
- **Reads stamp nothing:** `get`, `at`, `row_of`, `has`, `view`/`view_at` (borrowed read-only
  refs valid until settle), `join` + `each_joined` (copies, in the first table's order).
- **Writes stamp rows:** `edit`, `edit_at`, `free` (on `shared` tables) return `^T`, stamp with
  a new `version` and snapshot original bytes on first request; settle restores the old stamp
  (and `version` if nothing changed) when bytes are unchanged. `edit_dirty`/`edit_dirty_at`
  skip the snapshot and compare for a writer that knows its value differs (among pending `edit`s
  of the table they are one more); `writable` stamps all enabled rows. `page_stamps` tracks max
  per `STAMP_PAGE`. Edits grow with the rows asked for; `table_edit_reserve` makes room before a
  tick that must not allocate.
- **A table is a value:** plain dynamic arrays (rows, off, turns, owners, edits), so reflection
  (`value_copy`, `value_equal`, `value_hash`, `value_free`) handles it with no case of its own.
- **Pending structural ops:** `add` (add/replace), `remove`, `disable`, `enable` queue in
  `pending` until `table_settle`, which discards dead entities and reserves all adds up front
  (OOM applies none). `peek(t,e)` reads a copy including the last pending add or remove, on
  either access. `staged` writes it (an added row is valid only until the next add). A pending
  remove hides the old row from both. `staged_has` also follows queued enable and disable.
- **Monotonic stamps & base tables:** `version` and `layout` only grow across `table_copy`/
  `table_swap` (unused edit rollbacks never reuse a published stamp). `disable` on a `base`
  table triggers `core.fail`.
- **Delta copy:** `table_copy_changed(dst, src, &mark)` copies only differently stamped rows for
  a same-origin mirror (network client history); call `copy_marks_follow` after
  `host.app_world_replace` ([replace](host.md#the-application)), or copy whole after foreign
  data.
- **New rows (`added`):** `added(t, row)` is odd stamp parity—true until the writer edits and
  settles the row (preserved across copy, rollback, disable/enable). Use it for first-tick setup
  instead of an `initialized` flag.
- **Owners (`locks`):** `@(component,locks="core.Transform")` locks that row by struct offset
  (copy-safe) while enabled. Non-owners use `free` (returns `nil` if locked). Two owners or an
  unowned write triggers `core.fail` naming both.

### What changed since the last read

Each reader keeps a `core.Seen` per table and calls `changes(t, &seen)` (advances `seen`):

- `each_changed(t, &c)` iterates rows written/added/enabled since (all rows if `c.all`, none if
  `!c.written`); `changed(t, c, row)` tests one row.
- `c.gone`: entities whose row left enabled state since last read (valid until next settle; may
  also reappear in stamped rows). `c.all`: table was copied, swapped, cleared or log overflowed
  (in-place rollback [replace](host.md#the-application) reports written rows, not `all`).
- Whole-rebuild readers use `touched(t, &seen)` (any change) or `reshaped(t, &shape)` (row-set
  change only), combinable with `|`.
- `gone` allocates on first leave (`max(2*rows, GONE_CAPACITY)`), never allocates in settle, and
  drops its oldest half when full (falling behind forces `all`).

### Per-entity maps

`core.Entity_Map(T)` holds external per-entity mirrors (voices, bodies, render handles) with
generation checks and a flat packed sparse index (owned across copies, no alloc on steady
frames):

- `entity_map_put` replaces an older generation at the same index: check `entity_map_held` first
  to release owned resources. Swap-remove invalidates stored indices/pointers.
- `entity_map_left` yields and removes entries that left a table per `changes`
  (`entity_map_prune` when nothing needs release).

```odin
c := core.changes(sources, &state.seen)
at, left := 0, Voice_Entry{}
for _ in core.entity_map_left(&state.entries, sources, c, &at, &left) {
    voice_release(left)
}
for row in core.each_changed(sources, &c) {
    e := core.entity_at(sources, row)
    if old := core.entity_map_held(&state.entries, e); old != core.NONE && old != e {
        if entry := core.entity_map_get(&state.entries, old); entry != nil {
            voice_release(entry^)
        }
    }
    _, _ = core.entity_map_put(&state.entries, e, voice_make(core.at(sources, row)))
}
```

## Creating with components of other libraries

`core.Commands` creates/destroys entities and adds/removes rows in any table at step end:

- `commands_add` adds only a row the entity lacks (existing row triggers `core.fail`);
  `commands_added` returns the pending row to finish setup; `commands_of(w)` builds from
  `World_Ref` (e.g. `scene.spawn`).
- `commands_put` initializes a missing row or overwrites a staged add in place. Like
  `commands_add`, it rejects rows that already belong to the table writer.
- The generator settles all tables after any step receiving `Commands`.

## Queues and references

- `Queue(T)` (`@(storage,queue)`): many push, one owning library calls `take` (valid until next
  `push`). Fixed-room queues use `offer`/`refuse` and owner `queue_serve` (reports drops/
  refusals once). All other non-`shared` storages have one writing library.
- A single event channel uses `using queue:core.Events(T)`. Read `events.items`, push to
  `&events.queue`. Name channels only for multiple logs, as in `broken.fractured.items`.
- `Events(T)` over `Log(T)`: owner pushes and never clears; loop readers receive `items` since
  their last read via generated cursors; outside code uses `log_since` (`whole` on trim overflow
  or foreign log). `host` ages logs at frame end (`World_Info.events_age`; `world_events_age`
  after manual `world_run`; `fixed`-read logs age only when a tick ran).
- Only two change channels exist: state (`changes`/`touched`/`added`) and cursor logs
  (`Events`).
- `Ref(S)` is a read-only storage pointer (writes through it are an unchecked bug).

Camera shakes and GUI animation plays use `core.Tick_Dedupe(256)` in their transient request
storages. At the end of each fixed tick, `core.tick_filter` checks only newly queued requests.
It remembers the highest count seen in one pass for each of the last 256 distinct tick and
request hash pairs. Two identical requests in a tick both play. Replaying that tick with three
plays only the third. GUI focus requests pass through unchanged.
Multiple ticks can accumulate before a frame takes the queue and resets `played.accepted`.
A backward tick outside replay clears the history.

## Waiting

Waits store a target tick (plain data, copied/rolled back/saved); no coroutines or `await`.
Game docs: `docs/game/core/waiting.md`.

- Typed fields of a component: `Cooldown` (`ready_at`; zero is ready: `cooldown_start`, `_ready`,
  `_remaining`) and `Countdown` (`started`, `ends`, `active`; zero is not running:
  `countdown_start`, `_stop`, `_running`, `_due` on its one end tick, `_ended`, `_elapsed`,
  `_remaining`, `_progress`).
- `deadline(time, seconds)`, `due(time, at)` (0 = due, `NEVER` = never), `elapsed(time, since)`,
  `ticks_of`, `seconds_of`. Write rows only at start and end—never count down per tick.
- `Own_Pace` entities use `own_time(time, clock, paces, e)` (accumulate per tick if pace
  varies).
- Delayed queue requests: `later(&q, time, seconds, item)` + `take_due(&q, time)` (`take`
  refuses `later` items; queues are not saved—use a component deadline if persistence is
  needed).

```odin
for row in 0..<core.count(fuses) {
    if core.added(fuses, row) {
        core.countdown_start(&core.edit_at(fuses, row).fuse, time, core.at(fuses, row).seconds)
    } else if core.countdown_due(core.at(fuses, row).fuse, time) {
        core.destroy(commands, core.entity_at(fuses, row))
    }
}
```

## Core storages

| Storage | Class | Role |
|---|---|---|
| `Time` | `life="keep"` | Sole simulation clock (`tick`, `seconds`, `dt`, `playing`, `resimulating`); `time_advance`. |
| `Clock` | `life="keep"` | `paused`, `scale` (<= `CLOCK_SCALE_MAX`) via `Clock_Requests` (`pause`/`resume`/`time_scale`); client accepts only `clock_follow` else problem `core.clock_network`. |
| `Input` | `life="keep"` | Tick input (`*_down`/`pressed`/`released`, mouse, wheel, `window_size`, `device`); queried via `key_down`/`pressed`, `mouse_*`, `axis` ([platform](../../mirai-platform/references/platform.md#input)). |
| `View` | `life="keep"` | Active camera (`Perspective`/`Orthographic`/`Custom`, `shift`, `clip_plane`, `layers`, `carried`); `view_ray`, `VIEW_DEFAULT`. |
| `Frame_Time` | `life="transient"` | Frame state (`accumulator`, `dt`, `alpha`, `phase`, `dilation` by [network client](../../mirai-networking/references/multiplayer.md#the-tick)); never copied/swapped. |
| `Frame_Input` | `shared,life="transient"` | Current frame `Input` for presentation; does not consume tick deltas/edges. |
| `World_Id` | `life="transient"` | Unique app world handle (index+gen) for `life="world_host"`/`Shared` lookup (never raw addresses); 0 outside app. |
| `Jumps` / `Hierarchy` / `Propagation` | `queue` / default / `life="transient"` | Teleport deltas (`jump`), child tree, propagation scratch. |

- **`Time.resimulating`:** true during rollback replay. Non-simulation sinks (`audio_requests`,
  `multiplayer.send`) drop output; tick inputs (including UI events,
  [gui](../../mirai-gameplay/references/libraries.md#gui)) replay identically.
- **`Own_Pace`** (`replicated` component): keeps entity running at `rate` of real time under
  slow motion (`pace_of = rate / scale`). Compensated by
  [locomotion](../../mirai-physics/references/engine.md#own-pace) and animation (`dt * pace_of`),
  not `Rigid_Body`. `rate` outside `(0, CLOCK_SCALE_MAX]` reports `core.own_pace`.
- `Simulation_Settings.tick_rate` sets fixed Hz. `Phase`: `Input, Fixed, Frame, Late, Ui,
  Render, Release`. `Loop`: `Game, Editor`.

## Network

- `core/network.odin`: `Network` (`life="keep"`: `Standalone`/`Server`/`Client`), `Remote` tag
  (entity decided by another end; cleared on role change), `owned(remotes, e)` (false on client
  replicas; `save` refuses clients), `Sync_Check`/`Simulation_Hash` (non-table sim hash for sync
  tests). Only [multiplayer](../../mirai-networking/references/multiplayer.md#authority-and-players)
  writes `Network` and `Remote`.
- Receive `core.Owned(T)` by value to edit local rows, or `core.Owned(T,.Read)` to read them.
  `core.get(view,e)` and `core.each` over `it := core.rows(view)` skip disabled rows and entities
  with `Remote`. Locked local rows remain readable. `core.edit(view,e)` returns nil for a locked
  or invisible row and `core.each_edit(&it)` skips it before requesting a write or stamp.
  Structural changes and dense indices belong to the underlying table API.
- `core/motion.odin`: `Motion` (velocities, CoM, step group; written by physics), `Vertical`
  (planet-up frame, `vertical_of`), `Pose_Target` (`placed` teleports, `follow` pushes each
  tick; unowned ones handled by `pose_targets_place` in `fixed`).

## World queries

The generator binds one runtime `world_query_open` in `World_Info`. Physics marks
`World_Queries.ready` in each simulated world. `world_query_read` takes `World_Read` and opens a
`World_Query` for cameras, rigs and interaction without importing physics. Without a provider or
a ready simulation it returns an empty query. `support` tracks moving ground.

`probe` sees the simulation tick. `World_Hit.entity` identifies the body and `collider` identifies
the entity carrying the shape. They coincide for a standalone collider.
For presentation, `sweep_drawn` returns the first blocking
fraction along a sphere's path. Share a fresh `World_Sample` across the casts of one frame, with
its `World_Transform` table, `Propagation` and `alpha`. The first cast caches the motion bound in
the sample. Discard it when the world or alpha changes.

## Ground

The generator binds terrain's `ground_query_open` in `World_Info`. Only `terrain_update` writes
the `Ground_Queries` world-box events `changed` (surface, for foliage) and `unloaded` (collision
residency, for navigation). `ground_query` takes `World_Read` and probes the highest ground along
a line (`Ground`, `None`, `Empty`, `Unloaded`). Use it during the opening step and its jobs.

## Births

`core/births.odin`: `Births` is a `@(storage,shared)` `Events` log keyed by
`birth_channel` (`base.name_hash`): any fixed step pushes with `core.birth` without knowing `vfx`,
which reads by cursor ([channels](../../mirai-world/references/vfx.md#channels)). It holds
`BIRTHS_CAPACITY` (a frame and the one before) and never grows past it. `Birth.by` is the entity
that causes a birth (`NONE` for one of the world): what a rollback pairs it by. A birth without
room or memory counts in `births.lost`, which `vfx` reports as `vfx.births`. `events_push` with a
`room` refuses instead of resetting, the rule for any `Events` many push to.

## Transform and hierarchy

- `Transform` (`shared`, local; owners declare `locks`), `World_Transform` (written only by
  `transforms_propagate`; `scene.propagate` runs it on load; use `world_of` earlier), `Parent`
  (`shared` because mounts and streaming both reparent entities).

### Requested places

`place(placer, e, position, rotation, teleport=true, at_rest=false)` via `core.Placer`
([parameter group](generator.md#parameter-groups)) writes free `Transform`s immediately or
queues into `Places` for owners (`fixed`/`simulate`, before `places_drop` which reports
`core.place`):

- `teleport=true` emits `jump` (no interpolation); `at_rest=true` zeros velocity (respawn/reset;
  default preserves velocity for portals).

### The `Hierarchy`

Child index of `Parent` in `order` order; written only by `core.settle` (read via
`core.Ref(core.Hierarchy)` or `core.world_storage_of`; reflects last settle).

- **Cycles & dead parents:** cyclic or dead `Parent` leaves entity as root (cycles log a warning
  and retry on link changes). Destroying an entity destroys its subtree at settle (reparent
  first to keep children).

### Queries

Downward via `Hierarchy` (`first_child`, `next_sibling`, `subtree_next`, zero-alloc); upward via
`Parent` (`ancestor_with`, `is_under`, capped at `HIERARCHY_DEPTH`). World poses: `world_of`,
`world_set` (preserves scale), `local_under`.

```odin
for at := root; at != core.NONE; at = core.subtree_next(h, root, at) {
    // parents before children
}
_ = core.place(placer, e, {0, 2, 0}, teleport = true, at_rest = true)
```

### Propagation

`transforms_after_simulate` opens `react` in `fixed`, before readers of `World_Transform`.
`transforms_propagate` closes `fixed` and `late` in `end`. Both compose dirty `Transform`s,
`Hierarchy.moved` (`core.Log`), and children of lost `Transform`s top-down via `std/math` TRS.
A full walk runs on unseen world/log overflow. Only the first fixed pass advances `previous`.
At tick end `Jumps` transforms it across the subtree so interpolation starts on the arrival side.

## World reflection

`core/world.odin`, `core/world_data.odin`: generated `World_Info` drives generic code via
`World_Ref{data, info, place}` (or `World_Read` for read-only reflection without settling or
bumping revisions). Walk project types via `^runtime.Type_Info` (`Table_Info.info`,
`Storage_Info.info`, `raw_*`, `value_copy`, `value_free`, `serial.schema_add_type_info`), never
`typeid`, because project types live in the dynamic library (`serial.schema_add($T)` is only for
engine-known types):

- `world_settle` settles a `World` outside loops; `world_run` runs selected library steps in
  phase order with binding, settle and temporary `Time` (`physics.step_world`,
  `anim.animation_evaluate`).
- `value_copy`/`value_free` handle dynamic arrays/slices (empty borrowed slices in storage
  `<snake>_free`).
- `raw_*` see enabled and disabled rows; `raw_touch` stamps in-place `raw_find` writes;
  `raw_drop`/`raw_put` mutate immediately without allocating (undo/cancel).
- `Storage_Info.for_device` binds `<name>_for_device(rhi.Device_Info)` GPU defaults (untyped).
- Migration ([editor reload](../../mirai-editor/references/editor.md#build-and-reload)):
  `world_migration_make` (`Move`/`Convert`/`New`, `table_map`), `place_migrate`,
  `table_values_convert`. `world_info_index` builds type indices and `World_Schema`.
- Lifecycle: `world_init`, `world_destroy`, `world_copy` (fallible), `world_swap` (zero-alloc,
  keeps `life="transient"`), `world_clear` (resets plain and transient storages,
  [lifetimes](generator.md#storage-hooks)).
- `world_copy_changed`: copies changed tables and written storages (via `<snake>_copy_kept` if
  present). Storage revisions (`core.Stamp(S)`) bump on `^S`, `world_storage*`, `Hierarchy` settle,
  copy/swap/clear. `MIRAI_CHECK_WRITES` fails on unbumped storage mutation (e.g. writing via
  `Ref`).
- `life="world_host"` values use `world_attach`/`world_detach` and `host.app_world_storage`.
- `world_state_hash(data,info)` compares settled ticks of one world layout. It includes entity
  generations, free order, enabled and disabled rows, added parity and copied storage contents.
  Copy-local stamps and cursors, host data, addresses and `mirai:"transient"` fields stay out.
  The physics solver supplies its digest in `Simulation_Hash` when `Sync_Check` is on.

## Joining one world into another

`world_union(dst, src, parent, &entities)` (`world_union.odin`) merges settled `src` into `dst`
under `parent`, remapping `Entity` fields via `World_Schema` (`NONE` if outside `src`). All-or-
nothing reservation (no alloc when room exists); `single` rows arrive disabled. `roots` joins
selected subtrees (used for `Keep`). `world_run_copy(dst, src)` copies `life="keep"` storages and
settings with `Entity` fields cleared to `NONE`.

## Named ids

`core/names.odin`: code is sole source of shared ids; data stores numbers (except actions):

- `@(names="PREFIX_") T :: distinct u16`: constants across engine/plugins/game named by
  lowercase suffix or `@(name="...")`; `@(name_requires="C")` gates inspector/use;
  `@(name_bits="T")` marks bitmasks. Duplicate names = generator error; duplicate values =
  `#assert`. Editor writes/renames in `game/names.odin` (engine/plugin values are read-only).
- `@(names,actions)` (`inp.Action`) + `@(actions)` `u8` enums (no explicit values): generator
  assigns sequential ids in library order (`World_Info.actions`, `core.actions_of`). Saved by
  name (`by_name`), networked by number; renumbering triggers migration
  ([actions](../../mirai-gameplay/references/control.md#actions)).

## Game data

`core/records.odin`: `.records` tables declare schemas
([format](../../mirai-assets/references/kinds.md#records)); build generates structs,
`NAME_DEFAULT` and enums into `records_gen.odin` (`@(record="<path>")`; `World_Info.record_codes`
for `type` columns). Non-declaring tables hold rows of another type.

- `core.Record(T)` (`Asset_Id` + `Record_Id`, zero = none); `core.Records(T)` step param reads
  all tables of `T` (read-only, app-owned, never copied on Play/rollback): `core.record`
  (reports `records.missing`), `record_get`, `records_count`, `records_at`, `record_name`,
  `records_generation` (bumps on hot-reload; failures in `host.app_records_failed`).
- `core.Text` + `^core.Texts` + `core.text(texts, key, lang)` resolve `.strings`
  ([one store](../../mirai-assets/references/kinds.md#texts), `gui.ui_language`).
- Editor edits by column schema directly; renamed columns retain `was` tags
  ([migration](../../mirai-assets/references/serial.md#stdserial)); `core.record_of_ref` maps
  `Record(T)` `typeid` to `World_Info.records`
  ([demo](../../mirai-gameplay/references/demo.md#game-data)).

```odin
if row, ok := core.record(weapons, slot.weapon, problems, e); ok {
    title, _ := core.text(texts, row.name, lang)
    if row.damage <= 0 {
        core.report(problems, e, "game.weapon", "%s has non-positive damage", title)
    }
}
```

## Problems

`core.Problems` (`@(storage,life="world_host",shared)`) records per-world runtime failures for
`engine.diagnostics` ([API](../../mirai-agent-api/references/methods.md#server-and-execution)):

- `core.report(problems, e, "library.cause", fmt, args...)` (`core.NONE` = world-level, asset
  names via `host.assets_name`). Deduplicated by `(entity, code)`: repeats bump `count` and
  `last`, keeping first message; zero-alloc, evicts oldest when full, nil-safe outside app.
- Survives `world_clear`, rollback and `app_world_replace`; Play starts clean; opening a
  document clears it. Resimulated ticks do not recount existing problems. Counters in storages
  are stats, not problems.

## `fail`

`core.fail(format, args...)` logs an invariant violation with fix guidance (aborts in
`ODIN_TEST`). Use return values for expected errors and [problems](#problems) for loop failures.

## Test worlds

Declare `@(test_world)` in `*_test.odin` (`using world: Test_World`, plus `core.Table(T)`, fixed
arrays of tables `<T>_<index>`, or storages; optional `shared="S"`, `editor="E"` with
`core.By_World(T)` for `life="world_host"`; field tags `mirai:"game"`, `mirai:"name=..."`).
Top-level, non-private types only.

- Generator writes `worlds_gen_test.odin` ([outputs](generator.md#outputs)) with package-local
  `test_world_init`/`destroy`/`settle`/`ref`/`copy` and `test_info`/`destroy`/`index` (auto-run
  by `mirai check`/`mirai test`; only `core`'s copy is tracked in git).
- Shared test fixtures embed library structs with `using` (e.g. `physics.Test_Physics`,
  `physics.test_step`). Temp folders come from `base.test_folder`.
