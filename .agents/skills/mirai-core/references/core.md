# `core`: entities, tables and the world

`core` (layer 3) imports only `std/base`, `std/input`, `std/math`, `std/serial`. Signatures and
fields are in `core/*.odin`; this page keeps the contracts.

## Entities

`core.Entity` is a generational handle; `core.NONE` is zero. `std/serial` remaps `Entity` fields on
save, load and replication.

- `destroy` makes `alive` false at once; its rows clear at the next `settle`.
- `entities_clear` bumps every generation first, so old handles never revive across scene loads.
  `entities_*` belong to the generated world and `scene`/`save`, not to loop code.

### Disabled entities

`Disabled` turns off an entity and its subtree. Components keep their values but are invisible to
`count`, `get`, `has` and `row_of`. The base tables (`Transform`, `World_Transform`, `Parent`,
`Name`, `Id`, `Disabled`) stay enabled, so a disabled entity can be found, moved and reparented.

- Own `Disabled` and effective `entity_off` are separate: enabling a parent leaves off the children
  with their own `Disabled` or a per-component `disable`.
- Libraries see a remove or an add, with no turn-on callback. Networking keeps the object and
  disables the replica, except when its section did it
  ([network](../../mirai-networking/references/multiplayer.md#what-the-game-declares)).

### Transient entities

The `Transient` tag leaves an entity and its subtree out of saved games (projectiles, effects);
scenes and prefabs still keep it ([save](../../mirai-gameplay/references/libraries.md#save)).

### Persistent identity

`Id` identifies entities in scenes, prefabs, saves, networking and the editor API.

- `entity_of` reflects the last settle: an unsettled add is not found, a destroyed entity stops
  matching at once. Of duplicate `Id`s the first indexed wins until it leaves.
- New `Id`s come from `id_new` in a world and `asset.scene_new_id` in documents.

## Tables

`core.Table(T)` stores dense rows with their entities and stamps. Enabled rows occupy
`0..<count(t)`.

- **Access in the type:** `^Table(T)` writes, `^Table(T,.Read)` only reads (compile error on write);
  read helpers take `^Table(T,$A)`.
- **Iteration:** `it:=core.rows(t)` then `for e,v in core.each(&it)`, or `each_edit(&it)`, which
  stamps every row it visits. `it.row` is the current index. `join` + `each_joined` copies rows in
  the order of the first table.
- **Writes stamp rows:** `edit`, `edit_at`, `free` and `writable`. Settle restores the old stamp
  when the bytes did not change. `edit_dirty` skips that comparison for a writer that knows its
  value differs. Pointers and `view`s are valid until settle. `table_edit_reserve` makes room before
  a tick that must not allocate.
- **Structural operations wait:** `add`, `remove`, `disable` and `enable` queue until settle (OOM
  applies none of them). `peek` reads a copy that includes the pending add or remove; `staged`
  writes the pending row, valid only until the next add; a pending remove hides the row from both.
  `disable` on a base table fails.
- **Stamps only grow**, also across copy and swap, so a reader never confuses two versions.
- **New rows:** `added(t,row)` stays true until the writer edits and settles the row, also through
  copy, rollback and disable. Use it for first-tick setup instead of an `initialized` flag.
- **Owners:** `@(component,locks="core.Transform")` locks that row while the component is enabled.
  Others use `free`, which returns nil when locked. Two owners, or a write by one that is not the
  owner, is a `core.fail`.
- **Mirrors of one origin** use `table_copy_changed` and invalidate marks after foreign data.
  `core.Prediction_History` manages marks across a ring automatically. Reset the history on scene
  replacement. A ring can share stable layouts and keep only written rows in later slots.

### What changed since the last read

Each reader keeps a `core.Seen` per table and calls `changes(t,&seen)`:

- `each_changed` visits the rows written, added or enabled since; `changed` tests one row.
- `c.gone` lists entities whose row left, valid until the next settle; one of them may be back among
  the stamped rows. `c.all` means the table was copied, swapped or cleared, or that the reader fell
  so far behind that the log dropped entries: start over. An in-place rollback reports written rows.
- Readers that rebuild whole use `touched` (any change) or `reshaped` (only the set of rows).
  Combine several with `|`, never `||`, which would leave a cursor behind.

### Per-entity maps

`core.Entity_Map(T)` keeps mirrors outside the table (voices, bodies, render handles):

- `entity_map_put` replaces an older generation at the same index: ask `entity_map_held` first to
  release what it owned. Removal swaps, which invalidates stored indices and pointers.
- `entity_map_left` yields and removes the entries that left a table; `entity_map_prune` when
  nothing needs releasing.

```odin
c := core.changes(sources, &state.seen)
at, left := 0, Voice_Entry{}
for _ in core.entity_map_left(&state.entries, sources, c, &at, &left) {
    voice_release(left)
}
for row in core.each_changed(sources, &c) {
    // entity_map_held, then entity_map_put
}
```

## Creating with components of other libraries

`core.Commands` creates and destroys entities and adds or removes rows of any table at step end.

- `commands_add` adds only a row the entity lacks (an existing one is a `core.fail`);
  `commands_added` returns the pending row to finish it; `commands_put` also overwrites a staged
  add. None touches a row that already belongs to the writer of the table.
- The step that receives `Commands` settles every table.

## Queues and references

- `Queue(T)`: many push, one library calls `take` (valid until the next push). Queues of fixed room
  use `offer` and `queue_serve`, which reports refusals once.
- `Events(T)`: the owner pushes and never clears; each loop reader gets in `items` what is new since
  its last read. Code outside the loop uses `log_since`, whose `whole` tells of a trimmed or foreign
  log. A log read only in `fixed` ages only on frames that ran a tick, and a manual `world_run`
  needs `world_events_age`.
- One channel uses `using queue:core.Events(T)`; name channels only when a storage has several.
- There are two change channels only: state (`changes`, `touched`, `added`) and occurrences
  (`Events`).
- `Ref(S)` is a read-only pointer by convention: the compiler does not stop a write through it.
- Presentation requests that a replay must not repeat (camera shakes, GUI animations) go through
  `core.tick_filter`: equal requests of one tick all play, and a replay plays only those beyond the
  count already seen.

## Waiting

A wait stores a target tick in plain data, so it copies, rolls back and saves. There are no
coroutines, and nothing counts down per tick. How to use it: `docs/game/core/waiting.md`.

- In a component: `Cooldown` (zero is ready) and `Countdown` (zero is not running;
  `countdown_due` is true on its end tick only). Loose ticks: `deadline`, `due` (0 is due, `NEVER`
  never), `elapsed`.
- `Own_Pace` entities use `own_time`. A rate that varies during the wait is an `Anchored_Clock`,
  written only when it changes: one step calls `clock_set_rate` before the readers of the tick.
- A delayed request is `later` + `take_due`; plain `take` refuses those items. Queues are not saved:
  for a wait that must persist, use a component.

## Core storages

| Storage | Contract |
|---|---|
| `Time` | Sole simulation clock. `resimulating` is true while a rollback replays. |
| `Clock` | Pause and scale, asked through `Clock_Requests`; a network client only follows (`core.clock_network`). |
| `Input` | Input of the tick ([platform](../../mirai-platform/references/platform.md#input)). |
| `View` | Active camera. |
| `Frame_Time`, `Frame_Input` | For presentation, never copied with the world. `Frame_Input` does not consume the edges of the tick. `dilation` belongs to the [network client](../../mirai-networking/references/multiplayer.md#the-tick). |
| `World_Id` | Key of a world in application storages, instead of its address; 0 outside an application. |
| `Jumps` | Teleports of the tick, so interpolation does not cross them. |

- Outputs that are not simulation drop what a replay asks (`time.resimulating`); tick inputs, UI
  events among them, replay the same.
- `Own_Pace` keeps an entity at a rate of real time under slow motion.
  [Locomotion](../../mirai-physics/references/engine.md#own-pace) and animation compensate it,
  `Rigid_Body` does not.

## Network

- `Network` says the role of this end, `Remote` marks an entity another end decides, and
  `owned(remotes,e)` is what a step asks. Only
  [multiplayer](../../mirai-networking/references/multiplayer.md#authority-and-players) writes them.
- `core.Owned(T)` (by value, `.Read` to only read) is a view of the table that skips `Remote` and
  disabled entities. Its `edit` returns nil for a locked row, and locked rows remain readable.
  Structural changes and dense indices belong to the table.
- `Motion` carries the velocities physics wrote, `Vertical` the up of a body on a planet, and
  `Pose_Target` a pose to follow or to be placed at; `pose_targets_place` serves those no library
  owns.

## World queries

`world_query_read` opens a `World_Query` for cameras, rigs and interaction without importing
physics. Without a provider or a ready simulation it answers empty.

- `probe` sees the tick. `World_Hit.entity` is the body and `collider` the entity with the shape.
- `probe_all` gives every shape `probe` would stop at, nearest first, into the slice of the caller:
  none hides the next, so the caller checks sight. It is nil where a provider has only `probe`.
- `sweep_drawn` sees what the frame draws. Share one fresh `World_Sample` among the casts of a frame
  and drop it when the world or `alpha` changes.

## Ground

`ground_query` probes the highest ground along parallel lines (`Ground`, `None`, `Empty`,
`Unloaded`) without importing terrain. Pass lines near each other in one call, or a single one to
`ground_along`. Use it during the opening step and its jobs. `Ground_Queries` also logs
the boxes that `changed` (surface, for foliage) and `unloaded` (collision, for navigation); only
`terrain_update` writes them.

## Births

`core.birth` lets any fixed step ask for an effect by `birth_channel` without knowing `vfx`
([channels](../../mirai-world/references/vfx.md#channels)). `Birth.by` is the entity that causes it:
a rollback pairs births by it. The log never grows; what does not fit is counted and reported as
`vfx.births`. A log that many push to passes `room` to `events_push`, which refuses instead of
resetting the log.

## Transform and hierarchy

`Transform` is local and `shared` (owners declare `locks`). Propagation writes
`World_Transform` after simulation and at the end of a tick. Use `world_of` before it runs.
Structural writes settle by entity handle so sparse and full hierarchy walks agree.

### Requested places

`core.place(placer,e,position,rotation,teleport=true,at_rest=false)` writes a free `Transform` or
asks its owner. What no owner serves is reported as `core.place`. `teleport` skips interpolation;
`at_rest` zeroes the velocity (respawn), which portals keep.

### The `Hierarchy`

Child index of `Parent`, written only by settle. A cyclic or dead `Parent` leaves the entity as a
root. Destroying an entity destroys its subtree: reparent first the children to keep.

### Queries

Down with `first_child`, `next_sibling` and `subtree_next` (parents before children, no
allocation); up with `ancestor_with` and `is_under`. World poses: `world_of`, `world_set` (keeps the
scale), `local_under`.

### Propagation

`transforms_after_simulate` opens `react`, so what reads `World_Transform` there sees the tick.
`transforms_propagate` closes `fixed` and `late`. Only the first fixed pass advances `previous`, and
`Jumps` moves it with a teleport so interpolation starts on the arrival side.

## World reflection

Code that does not know the game types goes through `World_Ref{data,info,place}`, or `World_Read`
when it only reads.

- Walk project types by `^runtime.Type_Info`, never `typeid`: they live in the project library.
  `serial.schema_add($T)` is only for types the engine knows.
- `world_settle` settles outside the loops; `world_run` runs chosen steps in their order.
- `raw_*` see disabled rows. `raw_touch` stamps what `raw_find` wrote in place; `raw_drop` and
  `raw_put` act at once, for undo.
- `world_copy` can fail; `world_swap` never allocates and leaves transient storages where they were;
  `world_clear` resets plain and transient ones ([lifetimes](generator.md#storage-hooks)).
- A storage revision (`core.Stamp(S)`) moves when a step takes `^S`. `MIRAI_CHECK_WRITES` finds
  writes that moved none, as through a `Ref`.
- An [editor reload](../../mirai-editor/references/editor.md#build-and-reload) migrates in place
  with `world_migration_make`.
- `world_state_hash` compares settled ticks of one layout. It leaves out stamps, cursors, host data,
  addresses and `mirai:"transient"` fields. The solver of physics gives its digest in
  `Simulation_Hash` when `Sync_Check` is on.

## Joining one world into another

`world_union` merges a settled world under a parent, remapping `Entity` fields (`NONE` when they
point outside). It reserves everything or changes nothing. `single` rows arrive disabled.
`world_run_copy` carries the storages of the run and the settings with their entities cleared.

## Named ids

Code is the only source of shared ids; data stores numbers, except actions, which are saved by name.

- `@(names="PREFIX_") T :: distinct u16` names its constants by suffix (or `@(name="...")`);
  `@(name_requires="C")` gates one in the inspector; `@(name_bits="T")` marks a mask. A duplicate is
  an error. The editor writes only those of `game/names.odin`.
- `@(actions)` enums carry no explicit values: the generator numbers them in library order, so a
  number is never stored ([actions](../../mirai-gameplay/references/control.md#actions)).

## Game data

`.records` tables declare their schema
([format](../../mirai-assets/references/kinds.md#records)) and the build writes the structs,
defaults and enums to `records_gen.odin`.

- `core.Record(T)` is a row reference (zero is none). A step reads them with a `core.Records(T)`
  parameter: `core.record` reports `records.missing`, `record_get` stays silent. The application
  owns the tables, so Play and rollback never copy them; `records_generation` moves on a hot reload.
- `core.text(texts,key,lang)` resolves a `core.Text` of `.strings`
  ([one store](../../mirai-assets/references/kinds.md#texts)).
- Renamed columns keep their `was` tag
  ([migration](../../mirai-assets/references/serial.md#stdserial)).

## Problems

What a loop function could not do is `core.report(problems,e,"library.cause",fmt,args...)`, with
`core.NONE` for the world and how to fix it in the message. `engine.diagnostics` lists them
([API](../../mirai-agent-api/references/methods.md#server-and-execution)).

- Repeats of `(entity,code)` count and keep the first message. Reporting never allocates and is safe
  outside an application. Counters in storages are statistics, not problems.
- They survive `world_clear`, rollback and `app_world_replace`. Play starts clean and opening a
  document clears them.

## `fail`

`core.fail` logs a broken invariant with how to fix it and aborts in tests. Expected errors are
return values; failures of the loop are [problems](#problems).

## Test worlds

`@(test_world)` in a `*_test.odin` (`using world:Test_World` plus the tables and storages of the
test; top-level and not private) makes the generator write `worlds_gen_test.odin` with
`test_world_init`/`destroy`/`settle`/`ref`/`copy` and `test_info`. `mirai check` and `mirai test`
write it alone; only that of `core` is tracked.

- Options: `shared="S"`, `editor="E"`, field tags `mirai:"game"` and `mirai:"name=..."`. A
  `life="world_host"` storage is a `core.By_World(T)`.
- Libraries give the tests of others a struct to embed with `using` (`physics.Test_Physics`).
  Temporary folders come from `base.test_folder`.
