# The world generator

`cook/build/world.odin` parses the packages and writes the glue that joins libraries. `mirai build`,
`edit`, `play` and `check` run it; `mirai generate <project>` runs it alone and lists every error
with its file, line and fix. Look at the result in `.mirai/gen/`, never edit it.

## Which packages it reads

In library order, which also breaks ties of the order of the steps: engine (`core`, `engine/**`),
active plugins (dependencies first, `runtime/**`), the project (`game/**`), and the editor parts
(engine, plugins, project), whose storages live in `Editor` and never reach a game build. Test
files, hidden folders and `testdata` are skipped.

## Attributes

Attributes attach to top-level `Name :: struct` and `name :: proc` declarations (unique per
package).

| Target | Attributes & semantics |
|---|---|
| Component | `@(component)` -> `core.Table(T)` per world. Options: `shared` (multi-writer), `locks="Type ..."` (owns `shared` rows), `replicated` / `="owner"` / `="others"` / `="object"` ([multiplayer](../../mirai-networking/references/multiplayer.md#what-the-game-declares)), `single` (at most 1 enabled row at index 0 by turn order; section/prefab/joined rows arrive disabled; `@(storage,scene)` rejected), `far` (stays enabled on section unload: `Terrain`, `Foliage`, [unloaded](../../mirai-gameplay/references/libraries.md#scene-references)), `life="runtime"` (runtime only), `life="save"` (runtime progress in saved games), `description="..."`. A line comment of a field is its description. |
| Storage | `@(storage)` holds one value. Options include `shared` (multiple writers), `queue` (many push, owner takes), [lifetimes and hooks](#storage-hooks), and [settings](../../mirai-projects/references/projects.md#project-settings). |
| Step | `@(step="phases")` (`input`, `fixed`, `frame`, `late`, `ui`, `render`, `release`; `release` game-only; `ui` engine/editor-only). Options: `loops="game editor"`, `stage="..."` (default `intent`), `after="..."`, `before="..."`, `requires="A B"` (each table needs active rows or unseen removals), `server` (skipped on `Client` incl. resimulation; never on queue consumers), `prepare` (of `fixed`: also runs with a dt of zero [before the first tick](host.md#before-the-first-tick)). |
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
repeated and unknown senders.

### Initial values

Creation and clearing use `NAME_DEFAULT` or `name_default()` of the package, zeros without one.
`@(actions)` enums use `<ENUM>_DEFAULTS` or `<enum>_defaults()`. Saved scenes load their saved
bytes, not the defaults.

A literal of a type with a default must name every field that default sets to nonzero, or generation
fails: start from the default (`v := phys.WALK_DEFAULT`) and change it. For intentional zeros use a
variable (`none: T`).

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

A rollback leaves `transient`, `host` and `world_host` storages as they are. Keep a small cursor
that decides when to create rows in ordinary world storage so it rewinds with them, as in
`Spline_Meshes`. A cursor that must stay live needs to watch both input and output tables.
Tag derived fields `mirai:"transient"` to omit them from the logical replay comparison. That
field tag leaves the storage copy unchanged.
Generation rejects world storage that holds only cursors, or cursors no fixed step uses, when its
steps write nothing else that rewinds: it belongs in `life="transient"`. It also rejects a
`transient` integer stamp beside a list that is not: tag what is made from it too.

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
  shipped_world/world.odin   the same without Editor or dev plugins (game build only)
  game/main.odin             entry of the shipped game: host.player_run
  editor/main.odin, play/main.odin   dynamic libraries that export mirai_project_info
```

`gen` is the `generated` collection. Fields are the `snake_case` of their type, with the package
name in front on a collision. `info()` is the [reflection](core.md#world-reflection) of the world.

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
  A step that can also run serially may declare `pool:^jobs.Job_System=nil`. Generated loops
  pass the application pool. Test worlds without an application pass nil.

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

In `fixed`, `inp.focused_body(input)` on `inp.Input_Of(Action)` returns the focused local
seat's body or `core.NONE`.

Update HUD mirrors from current simulation state in `@(step="late")` or `@(step="frame")`.
These steps run once per displayed frame, after any replayed ticks. For presentation input
use `inp.Frame_Input_Of(Action)`.

## Rules the generator checks

The messages say how to fix each. The rules a design has to know beforehand:

- One library writes a table or storage that is not `shared` or `queue`.
- `order=` does not exist: `stage` + `after`/`before`, never `after` a later stage.
- `game` and `fixed` steps do not read editor data. `ui` steps belong to the engine and the editor;
  `release` to the game.
- A by-value `@(params)` never repeats a write another parameter of the step already has.

### Dedicated server

`--dedicated` ([arguments](host.md#arguments)) skips `ui` and `render`. So in every project a `game`
step that runs only there is rejected if it is `server`, writes a `replicated` component, takes
`core.Commands`, or writes something another phase reads and no other phase writes.

## Generated functions

Each step is called with its parameters bound and its tables settled afterwards.

- `Commands`, `World_Ref`, or writing `Disabled` or `Parent`, settles every table; `^S` moves the
  revision of the storage (a queue only when its contents changed). A table `version` moves only
  when a row did.
- `context.temp_allocator` is cleared when the step returns.
- Steps run one after another; heavy work fans out inside with `^jobs.Job_System`.

### Order

Every phase has 7 stages: `begin`, `input`, `intent` (default), `apply`, `simulate`, `react`, `end`.
In `fixed`: `begin` network and pose targets, `input` seats, actions and `Move_Input`, `intent` game
logic and requests, `apply` spawns, paths and animation sampling, `simulate` locomotion, terrain,
places and the physics step, `react` destruction, contacts and what follows the bodies, `end`
transforms, particles and publishing to the network.

- **Within a stage** the order is that of the libraries, corrected by `after`/`before`, then by
  queue push before take, then by write before read. A name wins over a queue and a queue over a
  read; a cycle is an error that one name resolves.
- Name a step only for what data does not say: reading the previous tick on purpose, breaking a
  cycle, or ordering around `shared`, `Commands` or the application (`before="physics_prepare"`).
  Name only steps of the engine or of plugins you depend on.
- `stale="A B"` accepts reading `A` and `B` before their first writer of a later stage. The `intent`
  stage and the `late` phase read derived rows of the previous pass without it, and so do the
  `fixed` `intent` steps of a game with plugin and engine storages. Entries without effect are
  errors.

## Changing the generator

- A new attribute goes in `CUSTOM_ATTRIBUTES`, `type_read`, `table_row` or `storage_row` (shared by
  game and test worlds) and [attributes](#attributes), with every consumer in the same task.
- It only reads syntax: the compiler computes sizes, and type pointers come from the project
  library.
- The entry points it writes and `core.World_Info` are contracts with `host`
  ([libraries](host.md#project-libraries)).
- Verify with `mirai test cook/build`, `mirai generate` on `templates/empty`, `templates/game` and
  `demo`, then compile editor and game ([projects](../../mirai-projects/SKILL.md#verification)).
