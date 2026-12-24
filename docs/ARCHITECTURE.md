# Mirai architecture

Mirai is a native 3D engine written in Odin, with an editor, operable by people and agents through
code and API/MCP. The general rules are in [AGENTS.md](../AGENTS.md).

## Idea

A game is an in-memory struct and a list of functions that transform it.

- **A piece of data has one owner.** What several functions read is written by one of them, once.
  The physics solver owns the pose of a body: its step writes the pose to `Transform` and the
  velocity to `Motion` once per tick, for the bodies that moved, and the renderer reads them there.
  Nobody else writes them: the game moves a body with a request.
- **A function receives exactly what it uses.** The compiler prevents touching anything else.
- **The rules are verified.** What an agent might not know becomes a type error, a build error or
  a runtime failure with a message that says how to fix it.

The public API expresses the game's data and choices with names, references and default values.
Compiled indices, caches, work buffers and scheduling belong to the implementation and are
resolved when the data is prepared. Detailed diagnostics are queried explicitly. The same surface
serves people and agents, with no second API that replicates the functionality.

## Four concepts

- **Component**: a flat struct with `@(component)`; one row per entity in a `core.Table(T)`.
  It reaches the game if it is in a library.
- **Storage**: a flat struct with `@(storage)`; one per world.
  It is the state of a library, a queue of requests (`queue`), the occurrences it reports
  (`core.Events` fields) or the loop parameters. It reaches the game if it is in a library.
- **Library**: a package with components, storages and game functions. It reaches the game.
- **Plugin**: libraries (`runtime/`) plus an `editor/` package with editor-only components,
  storages and functions. Only its libraries reach the game.

A project's game is a library (`game/`) and, for its own tools, an `editor/` package. The engine
is libraries (`engine/*`) and an editor that is the engine's editor part.

The CLI and `cook/build` pass the attributes in `build.CUSTOM_ATTRIBUTES` to Odin through
`-custom-attribute`. Manual builds need the same flag. The
[generator reference](../.agents/skills/mirai-core/references/generator.md#attributes)
lists each declaration and its options.

## The generated world

`mirai generate <project>` reads the engine's libraries, the project's and those of its active
plugins, and writes to `<project>/.mirai/gen`:

- `world` packages: `editor_world` and, for the shipped game, `shipped_world` (nothing from the
  editor nor the development plugins).
- Two root packages: `editor`, which exports `mirai_project_info` (it returns the
  `core.World_Info` of its world) for the editor and the player, and `game`, the `main` of the
  shipped game.

Each `world` has:

- `World`: the entities, one `core.Table(T)` per component and a field per storage.
  Play copies it and scenes and saves store it. Opening a document uses
  `host.app_world_replace`, which stages the copy and swaps it in without allocating.
  Client corrections and standalone rollback checks use prediction history instead.
- `Shared`: the `@(storage,life="host")` storages, belonging to the application and never copied
  (GPU state, the renderer's scene). What it keeps of each world (the network session, voices,
  interfaces, derived meshes, its problems) is `life="world_host"`: one value per world, looked up
  by `core.World_Id`, the handle the application gives it on creation and that copying or swapping
  worlds does not move. Each function receives that of its world, so several worlds in a frame do
  not step on each other, and it is released in that world's `release` phase. `World` stays plain
  data copied in blocks; sockets and pointers live outside.
- `Editor` (only in `editor_world`): the components and storages of the editor packages.
- The call of each function, the loops per phase and `info()`.
  `info()` returns the `core.World_Info`, which describes types, tables, storages, functions and
  loops for generic code (editor, scenes, network, saving) without knowing the game's types.
  With it `core` makes, frees, copies, swaps and clears any world (`core.world_init`,
  `world_destroy`, `world_copy`, `world_swap`, `world_clear`: entities, rows and derived
  storages); `world_init` and `world_copy` return `false` without memory and leave a world that
  `world_destroy` frees.

**Reflection.** The engine cannot find a project's types with `type_info_of(typeid)`: they live in
a library the project compiled.

- `core.Table_Info` and `core.Storage_Info` carry `info:^runtime.Type_Info`, taken in the library
  that declares the type.
- Every generic traversal of world data receives that pointer and not a `typeid`:
  `raw_get`, `raw_find`, `raw_value`, `raw_add`, `value_copy`, `value_free`,
  `serial.schema_add_type_info`.
- `core.world_layout_hash` summarizes sizes, offsets and fields of the whole world;
  two libraries of a project with the same hash run on the same memory.

`mirai build` compiles the project's libraries and game with the generated world.
The generated code is not edited and can be read and debugged like any other.
Each package is imported in it as `p_<declared name>` (`p_core`, `p_multiplayer`, `p_game`), so
none clashes with the world's identifiers.
The field of each type is its `snake_case` name, with the package in front if two types coincide.

**Data attributes.**

- `@(component)`: a table in `World` (in `Editor` if the package is an editor one).
- `@(component, description="...")`: optional description in the type's metadata, available in
  the inspector and the API; it does not enlarge its rows.
- `@(component, shared)`: the table admits several writers.
- `@(component, locks="core.Transform")`: owner of those rows in the entities that have it.
- `@(component, replicated)`: the network sends its values in the entities it replicates.
- `@(component, single)`: the world uses one at a time (`Sky`, `Sun`): when the table settles, the
  row that was last turned on or added stays on and the others are turned off with their values;
  the active one is row 0. Which row is on belongs to each end of a network session.
- `@(net_message)`: a struct the network sends as a message (`from="client"`, `reliable`).
- `@(storage)`: a value in `World`; a single library writes it.
- `@(storage, queue)`: a queue of requests; many functions push and the owning library takes.
- A storage reports occurrences through `core.Events(T)` fields.
- `@(storage, shared)` admits several writers in loop order.
- A plain storage is copied and swapped with the world. Opening a scene, save or document
  resets it. Choose at most one `life` value per declaration.
  - `life="keep"` preserves run state across a clear.
  - `life="persist"` also stores plain player progress in the profile. Queues and events cannot
    persist.
  - `life="transient"` resets scratch on clear and skips copy, swap and rollback. The application
    retains the world's identity until release.
- World storage may grow flat pools. Per-entity rows use ranges in `core.Pool(T)` for variable
  counts. Asset catalogs with copy and free hooks own their source pages by `Asset_Id`.
  World data excludes maps and procedure pointers.
- A component defaults to authored scene, Inspector and undo state and is saved in games.
  Every component lifetime participates in Play and rollback.
- `@(component,life="runtime")` marks runtime rows. Documents, Add Component, duplication, undo and
  ordinary saves omit them. Use `@(component,life="save")` for runtime progress a saved game
  must restore. Only saved games include these rows and remap their entity references on load.
  Both kinds can replicate. The field tag `mirai:"transient"` skips that field independently.
  Component rows hold plain data, including inside nested structs and fixed arrays.
- `@(storage,life="host")`: a value in `Shared`.
- `@(storage,life="world_host")`: a value in `Shared` for each `World`, in a `core.By_World`.
  Functions receive it like any storage (`^S`, `core.Ref(S)`) and get that of their world; the
  world receives it on creation and loses it after its `release`.
- `@(storage,life="setting")`: a project setting; its value comes from `settings.mirai` when the
  world is created and the editor shows it. With `life="machine"`, a machine setting, which the
  engine's file also stores on this machine
  ([settings](../.agents/skills/mirai-projects/references/projects.md#project-settings)). Project
  and machine settings survive clear.

**Storage hooks.** The generator looks in the declaring package for public procedures named
after the storage in snake case. For `Physics_State`, for example, `physics_state_copy` copies
the simulation and `physics_state_copy_kept` copies only what rollback history needs.
The remaining suffixes are `_swap`, `_diff`, `_free`, `_reset` and `_save_prepare`.
The generator rejects misspelled hook suffixes, checks
[signatures](../.agents/skills/mirai-core/references/generator.md#storage-hooks) and rejects hooks
that cannot run for that lifetime. Without a hook, `core` copies and frees dynamic arrays and slices
by reflection, swaps bytes, and clears by freeing and restoring defaults.

**Initial values.**

- A new row created by generic code (adding a component from the editor) starts at the constant
  `NAME_DEFAULT` or at the procedure `name_default()` that the package declares for the type; the
  generator links them in `Table_Info.default`.
- A storage starts at its own when its place is initialized.
- Without them, zeros. A saved scene reads the values it saved.

## Functions and loops

```odin
@(step="fixed", stage="react")
door_move :: proc(
    doors:^core.Table(Door), transforms:^core.Table(core.Transform),
    requests:^Door_Requests, time:core.Time,
) {...}
```

- `@(step="<phases>")`: `input`, `fixed`, `frame`, `late`, `ui`, `render`, `release`.
  Several phases separated by spaces run the function in each one.
- `@(loops="game editor")`: which loops it runs in.
  By default `game` in a library and `editor` in an editor package.
- `@(stage="react")`: the part of the phase it runs in, of a fixed order (`begin`, `input`,
  `intent`, `apply`, `simulate`, `react`, `end`); by default `intent`, the game logic. No numbers:
  between packages that do not know each other, the stage orders.
- `@(after="a b")` and `@(before="c")`: order within the stage. Position first (engine libraries,
  plugins in dependency order and the project's; files and declaration); a function runs after
  those it waits for
  ([order](../.agents/skills/mirai-core/references/generator.md#order)).
- `requires="A B"` runs the step when each named table has active rows or unseen removals.
- `stale="A B"` acknowledges reads before a later stage writes those values. Generation
  rejects redundant entries. The intent stage and late phase can read derived results from the
  previous pass without an annotation.
- `@(server)`: only where the rules are decided (a single-player game or a server); a client
  neither runs nor resimulates it.
- Parameters are bound by type:

| Parameter | Meaning |
| --- | --- |
| `^core.Table(C)` | Writes the table of component `C` |
| `^core.Table(C,.Read)` | Reads the table of `C` |
| `^S` | Writes storage `S` |
| `core.Ref(S)` | Reads storage `S` without copying it |
| `S` | Reads a copy of storage `S`; for small ones (`Time`, `Input`, `View`) |
| `core.Stamp(S)` | Asks `core.touched` whether storage `S` was written since it looked |
| `core.Inbox(M)` | Reads the messages of the `@(net_message)` type `M` that arrived for the tick |
| `core.Ref(core.Entities)` | Reads which entities are alive |
| `core.Commands` | Creates and destroys entities, with rows of any component |
| `core.World_Ref` | The whole world by reflection: scenes, saving, network, editor |
| `^host.Assets`, `^host.Frame_Extras`, `^render.Renderer`, `^audio.Mixer`, `^jobs.Job_System`, `runtime.Allocator` | A part of the application: its assets, what is added to the frame, its renderer, its mixer, its job system, its allocator |
| `^host.App` | The application itself: its worlds, its window and views, its clock, its content |

The generator rejects with a message:

- a parameter without a table or storage;
- two writers of a non-shared table;
- two libraries that write a storage that is neither `queue` nor `shared`;
- a parameter with a default value (the generator binds all of them);
- an `after` that does not exist;
- a cycle;
- a repeated function name;
- an editor function that asks for the `game` loop;
- a `fixed` function that asks for something from the editor;
- a `ui` or `render` function the game depends on
  ([dedicated server](../.agents/skills/mirai-core/references/generator.md#dedicated-server)).

**Phases.**

- The game loop runs `input`, then `fixed` zero or more times (fixed step; network rollback runs
  it again with `core.Time.resimulating` and it may only touch `World`), and then `frame`, `late`,
  `ui` and `render`. The clock of each world is its `core.Time`, which is copied with it; what
  belongs to the frame (`core.Frame_Time`, `core.Frame_Input`) uses `life="transient"` and a copy
  does not overwrite it.
- Generation and checking warn when a fixed step can write host storage during replay, including
  through local aliases and calls with a mutable pointer. Guard writes with `!time.resimulating`.
  Per-world host storages that implement replay or deduplicate its effects can declare
  `replay_driver`. A shared host cache can declare `replay_driver="cache"` when replay can fill
  it from the same inputs without changing the simulation, as with collider geometry.
- The editor loop runs the same with `fixed` once per frame and `dt` 0.
- A dedicated server (`--dedicated`) runs neither `ui` nor `render`, which belong to whoever
  watches.
- `release` belongs to no frame: it runs once, when the application frees a `World`, with the
  functions of the game loop, before destroying it.
- A tool that advances only a part of a world (a preview's physics, the animation of a copy) runs
  the functions of some libraries in a phase with `core.world_run`, with the loop's binding and
  settle; nobody binds parameters by hand.

AI uses the same steps as other game logic. A fixed server step receives a `@(params)` group
and calls `behavior.minds_run` with its name, enum-indexed actions and think procedure.
The behavior plugin registers the name for the editor.

**Between libraries.**

- A library does not write another's table or storage: it sends a request through a `queue`
  storage (the owning library takes it) and reads events from it. A table or storage that several
  write says so (`shared`) and each one receives it with `^` in its signature.
- To create an entity with components from several libraries, a function receives
  `core.Commands`: it creates and destroys entities and gives them rows they do not have
  (`core.commands_add`). `core.commands_put` also replaces a staged add, so the same call
  initializes a prefab root before or after its document loads. Read and finish staged values
  with `core.commands_added` or `core.staged`.
- `core.World_Ref` is left for code that does not know the types beforehand: loading scenes,
  saving, replicating over the network, binding an interface to a component by name and the editor
  ([reflection](../.agents/skills/mirai-core/references/core.md#world-reflection)).

## Tables

```odin
Table :: struct($T:typeid) {
    values:[dynamic]T, entities:[dynamic]core.Entity,
    stamps, rows, pending, added, version, layout, owners, locks, name,
}
```

- `values` and `entities` are parallel and dense, with the enabled rows first: traversing a
  component is traversing `0..<core.count(t)`.
- `core.get(t,e)` gives the value and whether it is on, on either access; `core.edit(t,e)` the row
  to write or `nil`. `core.has(t,e)` answers in constant time.
- **Turning off without losing data.** `core.disable(t,e)`/`core.enable(t,e)` turn a component off
  and on; `core.Disabled` turns off an entity and what hangs from it, except its identity,
  transform and hierarchy. What is off keeps its values and no loop function sees it; reflection
  (editor, scenes, network) sees everything
  ([disabled](../.agents/skills/mirai-core/references/core.md#disabled-entities)).
  `Hidden` is something else: it only stops drawing.
- **Adding and removing are applied when the function ends** (`core.add`, `core.remove`,
  `core.destroy`): no traversal or pointer is invalidated inside a function.
  Created entities have a handle right away; their components appear for the next function, and
  the same function reads and writes them where they are expected (`core.staged`),
  without settling the world in between.
- Between functions, handles are kept (`core.Entity`: index and generation), never pointers.

**How a change is detected.**

- Each write raises the table's `version` and the written row takes that value as its stamp
  (`stamps`). These write: `core.edit`, `core.edit_at`, `core.free` or `core.staged`, whose row
  keeps its stamp when it settles with the bytes it had, `core.writable` (all rows),
  `core.raw_edit` and `core.raw_touch` by reflection, and the `add` that replaces a row.
- Reading (`core.get`, `core.row_of`, `core.raw_find`, traversing `values`) does not stamp.
- `layout` rises when rows are added or removed or the whole table is replaced.
  `version` and `layout` only grow, also in a table copied over, except that the edits of a
  function that wrote nothing take `version` back; a version a reader saw is never given again.
- Whoever reads keeps what it saw in a `core.Seen` and `core.changes` gives it the rows stamped
  since then and the entities whose row stopped being enabled or was removed while off, or asks it
  to read everything if the table was replaced. It is also valid to keep the version it saw and
  reread everything if `layout` moved. `transforms_propagate` recomposes what was written and what
  hangs from it, `render_sync` moves or tints only those instances, and the editor's journal (undo
  and collaboration) compares only those rows with its single image of the edited world.
  Nothing is recomputed if nobody wrote.
- The network server publishes a replicated table when its version moved and the protocol sends
  the fields that changed against the last confirmed state.
  The index by `Id` follows its table with `core.changes`; animation uses `layout`+`version` as
  its stamp.
- A storage has no version: whoever watches it keeps a counter of its own.
- Asking for a row and leaving it unchanged makes its readers work: what only looks, reads.
- With `-define:MIRAI_CHECK_WRITES=true` the generated world checks, after each function, that it
  asked for every row that changed in the tables it receives with `^`.

## Prediction history

A correction needs the state the fixed loop can observe at tick entry. A list of replicated
entities alone misses local effects, requests, parent links, contacts and interpolated neighbours.
`core.Prediction_History` follows actual table stamps and storage revisions on one live world.
It keeps no runnable worlds. Its slots carry entity allocation order, the ID sequence, table
images or patches, and copied world storages. A unique, synchronized ID index can be retained
in place or rebuilt from the restored rows. Duplicate IDs keep their historical winner.

A client ring shares unchanged tables and storage values. For a stable flat table of at least
one stamp page, a slot can hold just the rows written since the shared image, including the
added bit. Structural changes, different owners or flags, and patches over a quarter of the
rows use an independent table. A one-slot history updates its own image in place.
Transient and host lifetimes stay live. Storage copy hooks still own specialized state.

`host.app_prediction_restore` stages allocating work before publishing any change. The fixed
loop then runs with recorded inputs and content availability. Before repeating each tick,
the client reads device input and streaming sources for placement from that tick's slot.
It restores the current frame's samples afterward. A setup step that creates rows must
rewind its decision with those rows or watch both inputs and outputs for changes. Keep
external effects behind `Time.resimulating`. The scenario checker compares logical fields
by column, including row order and enabled state, and reports the first differing type.
It checks each tick and repeats a block of three from its first snapshot. Between those
ticks it supplies the columns changed by frame and input steps. It parks the live world
during the comparison and continues that world with its change marks and frame readers intact.

### Loading during prediction

A fixed step can request asset work. Only `host.app_content_adopt` publishes completed work.
Keep an address-stable `host.Content_Job` beside the immutable result, queue it with
`host.content_submit` and test `host.content_available` before reading it. A replay sees the
recorded generation. Use `host.content_file` for a single file or give `content_submit`
its file inputs. The host publishes file stamps on adoption and copies worker inputs on a
thread-safe heap. Each cache that discards an old version marks its own replacement even
if another recipe already adopted the file. Cancel pending work before freeing its owner.
Pure computation over simulation inputs can finish within a tick, including parallel work
joined in the same call.

Terrain adopts the compressed source blocks together. Decoding and evicting pages changes
cache residency. Edits change the source. The simulation selects collision coverage from its
sources and moving bodies and keeps known empty regions and collider geometry with prediction.
Only rendering builds the game's visual cut on a separate copy-on-write view. The editor
uses chunk children for picking. Draw versions follow the edits affecting each piece.
A rollback alone changes no draw version. The placement budget renews every tick. Snapshots
retain that tick's selection and share results keyed by the actual sampled ground and masks.

An end predicts against its own adopted ground. Missing coverage provides no collider, so
a body may fall until local ground arrives or a server correction places it. The server stays
authoritative. Agreeing on a level's readiness before entering it is a separate protocol.

Section joins, drops, activation and far proxy changes can replace entities between ticks.
A change in whether a section is waiting or a newly resolved reference also affects the next
tick. These frame changes set `Frame_Time.fence` to that tick. A body crossing a section
boundary sets no fence. The fixed loop decides the hold from its corrected position before
physics, including when it creates the body. Restoring a save or resetting the
client clock clears this tick boundary. A destructive content reload independently
invalidates snapshots that used the replaced generation. For these cases the client applies
the authoritative state in the present, as it does for a tick outside history. Initial loads
of terrain, procedural placement and hulls keep the correction window open.

## Owners per entity

A `@(component, shared)` table (like `core.Transform`) admits several writers in loop order. A
component with `@(locks="core.Transform")` makes its library the owner of those rows in the
entities that have it:

- If another component already owns the same row, adding fails with an error that names both.
- The others write with `core.free(t,e)`, which returns `nil` on rows of another owner.
- The owner compares with what it wrote and warns with the entity's name if someone wrote the
  same.

## Build

The engine is compiled into dynamic libraries, one per group of layers, with declarations that
allow compiling each library and the project separately. The editor and the player load the
project's world through
`World_Info`. The distributed game is compiled from source and excludes the engine-time packages.

- Targets, collections, outputs and binary updates:
  [projects](../.agents/skills/mirai-projects/references/projects.md#engine-binaries).
- Usage commands:
  [common commands](../.agents/skills/mirai-projects/references/projects.md#common-commands).
- Reload of an open project and its relation to the layout:
  [Build and reload](../.agents/skills/mirai-editor/references/editor.md#build-and-reload).

## Errors

- Build errors are shown by the running editor, which only reloads or restarts if the build
  succeeds.
- Expected ones are return values or enums.
- What a loop function could not do (an asset that does not load, an invalid request, out of
  memory) is a problem: `core.report` stores it in the world's `core.Problems` with the entity, a
  code and a message that says how to fix it, and `engine.diagnostics` lists it
  ([problems](../.agents/skills/mirai-core/references/core.md#problems)). Statistics count what
  is not a failure.
- Rule violations (`core.fail`) are logged with names and, in a test build, stop the program.
- Bugs stop the program with the assertion that failed and where.

## Threads

- Each phase runs its functions one after another on the thread of the loop
  ([order](../.agents/skills/mirai-core/references/generator.md#order)), and a function's
  parallelism goes inside it (`std/jobs`): physics, destructible cutting and asset loading use the
  application's threads.
- Background threads (audio, network, asset loading) only talk to the world through queues that a
  loop function drains.

## Package map

Numbered layers; a package only imports lower layers.

- **0** `std/*`: standard library (base, blake3, math, serial, jobs, spatial, geom, anim, ai, input,
  subprocess, ui_format, compressor/data, diff, x86). It does not depend on the engine.
  `std/ui_format` is what the structure of a `.ui` is judged by (node kinds, override fields,
  limits), which `ui` builds and `asset` checks without importing each other.
- **1** `project`: `project.mirai` and `plugin.mirai` manifests, the layout of a project.
- **1** `store`: the machine-wide content-addressed store of objects and refs under one root.
- **2** `net`, `asset`, `ui`, `audio`, `rhi`: network transport, asset formats, UI, mixer and GPU;
  independent of each other; `asset` reads from `project` what a project's assets compress with
  and reads an asset kept in `store` by parts.
  `net` owns dual-stack routes and match tickets. The native Play transport belongs in
  `net` so shipped games can coordinate matches over Noise TCP and play directly over UDP
  without HTTP, `kai` or `cook` dependencies.
  `rhi/shared_device` is the device the GPU tests share; only tests import it, also the GPU tests of
  `rhi`, in `rhi/tests`.
- **3** `host/uitree` joins `asset` and `ui` to load source and cooked interfaces and their
  widget imports. `cook/uitree` validates trees before edits and writes binary interface tables.
  The read-only loader in `ui/doc_load.odin` resolves JSON into flat `ui.Tree_Data`. Source edits
  and JSON output belong to `cook/author/ui_json.odin` at engine time.
- **3** `render`, `platform`: hybrid renderer and SDL3. `render/abi` declares the constants the
  renderer shares with its shaders, on top of `asset` alone: `cook/shaders` imports it to write
  them for the shaders, since the tool cannot import `render`.
- **4** `core`: entities, tables, queues, owners, transforms and hierarchy, `Time`, `Input`,
  `View`, world reflection, the authority of this end (`Network`, `Remote`, `owned`), the motion
  and pose that another owner requests (`Motion`, `Pose_Target`), the requested places (`Places`,
  `place`, the only way to teleport) and world queries (`World_Queries`).
- **3** `kai/eco`: the UDP transport of a Kai connection, that of the
  [eco](https://github.com/mirai-engine/eco) application: links between X25519 keys, streams with
  flow control, datagrams, roaming and congestion control. It imports `core:` alone. `net` is the
  transport of games, with replication, and Kai cannot import it.
- **4** `kai`: [Kai](../.agents/skills/mirai-kai/SKILL.md), the version control of a project:
  commits, trees, conflicts as values, the operation log, workspaces, drivers, the device key,
  what a machine was told of its teams, and the wire to a team's server (the post-quantum Noise
  connection over TCP, prologue `kai/23`, banner `KAI0023` plus LF, or over UDP on `kai/eco`, and
  chunk transfers). Its
  formats and what later versions owe to them are in [KAI_FORMAT.md](KAI_FORMAT.md). Kai is ready
  for a repository of its own: `store`, `std/diff`, `kai`, `kai/*` and `tools/kai` import only each
  other, `std/base`, `std/blake3`, `std/jobs`, `std/subprocess`, `std/compressor/data`,
  `third_party/sqlite` and `core:`, never anything else of Mirai (`kai_imports_stay_engine_agnostic`
  enforces it). Mirai enters by three tables of procedures: `client.Host`, `hub.Extension` and
  `cli.Setup`. Only `online`, `cook/*`, `editor` and the tools import Kai. Game code never reaches
  it.
- **5** `kai/authority`: the control plane of a Kai server as small documents written back only
  while nobody else wrote them (teams, members, roles, invites and tokens as hashes, branches moved
  by compare and swap, device heads, file locks and the builds of commits), over a `Backing` with a
  device-to-principal lookup. It
  has no I/O, clock or randomness of its own and imports `kai` and `core:` alone.
- **6** `kai/remote`: the client of a team's server: a session of requests and answers, push,
  pull and fetch of history and files (with members that hold them as more sources, introduced
  by the server), branch moves, locks, watch and notes, and the teams and links a machine
  keeps. It imports `kai`, `kai/authority`, `store`, `std/*` and `core:`.
- **7** `kai/client`: what a machine does with a workspace, whatever is in it: open, commit, branch,
  merge, resolve, publish, pull, lock, back up, sandboxes, reports and the keeping of the
  machine's store. A `Host` adds what the program knows of its projects (their title and manifest,
  drivers, fields in conflict, what keeps one from being published); with none it is any folder.
- **7** `kai/hub`: the Kai server, the one authority of its teams: `kai/authority` over a folder of
  documents, each team's repositories and cache in stores of its own, the relay and the sweep.
  [Sealed MPAK files](../kai/hub/packs.odin) on Cloudflare R2, via S3 SigV4, serve large downloads
  and support trailer-only index recovery on a blank node. It has no service of the game platform:
  a `hub.Extension` adds them. Neither `kai/remote` nor the game runtime imports the hub.
- **8** `kai/cli`: the command line of Kai over `kai/client` and `kai/hub`, for `tools/kai` and
  `mirai kai`.
- **7** `online`: Mirai's game platform as a client of a Kai server: accounts, friends, releases and
  match leases, and the live transport, which carries sealed editor datagrams directly over UDP or,
  on a server with the relay enabled, through the Kai watch. Gameplay stays on direct UDP. It
  imports `kai/*`, `net`, `store` and `core:`.
- **8** `online/service`: its services, as an extension of `kai/hub`. Embedded SQLite
  (`third_party/sqlite`) stores accounts, device bindings, friends and blocks in `accounts.db`,
  and resolves the signing device to a principal for authority checks. Its
  [Play listener](../online/service/play_noise.odin) uses the native Noise transport in `net`. The
  read-only Play HTTP API returns the same join code as the host. Both transports use the same
  match service, with durable mutations and an in-memory queue of guest routes. The
  [object store](../online/service/object_store.odin) keeps releases locally or on R2, whose
  downloads get HTTP 307 to a presigned GET after an access check. Authority documents and SQLite
  need their own consistent checkpoint.
- **7** `kai/cache` (package `kai_cache`): the client of a team's build cache, keys to outputs,
  as a member or a token's bearer. After a local miss it tries authorized producers over LAN,
  then opt-in WAN, then the hosted DDC. It checks peer object integrity and rejects
  executables. `cook/kai` validates the requested asset identity and format before reuse.
  It imports `kai`, `kai/remote`, `store` and `core:`.
- **5** `host`: the application (window, device, renderer, mixer, assets, content, shaders), the
  game and editor loops and the player, which does not know the network: it leaves the arguments
  it does not read to the libraries (`Launch`).
- **6** `engine/*`: the engine libraries `scene`, `volume` (the regions of the world, the per-zone
  values in them, how they combine, and wind), `render`, `audio`, `gui`, `input` (devices,
  actions, seats, driving and `Move_Input`), `camera` (each seat's camera and the game view),
  `save`.
- **7** `cook/*`: engine-time; world generator and project build, `cook/cache` (what is built,
  stored by what makes it), textures (with GPU block encoding),
  importers, shaders,
  `cook/workspace` (a worktree's main checkout, the dependencies folder, shared cache and locks
  between processes), `cook/image` (PNG to RGBA8, difference, statistics, montage, crop, enlargement
  and pixels of captures), `cook/movie` (the files of a recording: half EXR, 16-bit PNG and WAV),
  `cook/install` (a project's plugins that come from git, and the catalog). The importers are
  `cook/import` (core, no formats), one package per format (`cook/import/obj`, `gltf`, `usd`, `fbx`,
  which reads with the C library of `third_party/ufbx`) and `cook/import/sources` (the table of
  formats and `project_import`, which writes native files into a project's assets, on top of
  `cook/prefab`). `cook/kai` is what Kai knows of Mirai, on top of `kai/client`,
  `kai/cache`, `asset`, `project`, `cook/cache` and `cook/install`: the `Host` of its projects (the
  asset merge driver, fields in conflict, plugin checkouts, the manifest) and the source of
  derived data over the team's cache. It forwards the client with that host, so the editor calls
  one package.
  `cook/author` shares scene and UI documents between the editor and CLI on top of `asset`, `ui`,
  `core`, `host` and `engine/*`. The `core` codec for `world_schema.bin` carries component layouts,
  constant defaults and a source fingerprint. Offline scene and prefab commands check source
  metadata through `cook/workspace`. The author program supplies the `cook/build` generator
  to refresh missing or stale layouts without compiling the game.
  `cook/migrate` owns the version steps for binary assets. Only `mirai migrate <project>`
  runs the pass under the workspace writer lock, replacing each outdated file once.
  The editor and offline author take the same `cook/workspace` lock. When the editor holds it,
  CLI writes go through the editor with an expected revision and one undo step. `cook/records`
  is a table of game data (`.records`) as it is edited and its rows as text, which the editor's
  `records.*` methods, `mirai records` and content tools share; `cook/content` is the writer of the
  content tool of a project (`tools/content`, built and run by `mirai content`).
- **7** `editor` and `editor/*`: engine-time; the editor, the JSON-RPC and MCP API,
  collaboration, the Kai tab, prefabs and AI, whose chat search uses the C library of
  `third_party/sqlite`.
  `editor/kit` holds the widgets only the editor and its plugins use and reads its theme, a style
  file of the kind a game's interfaces use, so `ui` is what a game contains.
- **8** `plugins/<name>`: first-party plugins, imported as `plugins:<name>/runtime` and
  `plugins:<name>/editor`. What only some games use is a plugin and adds nothing to the core, so
  physics, game networking and player spawning are plugins too. A plugin imports the layers below
  and only the plugins in the `dependencies` of its `plugin.mirai`, which the generator enforces;
  one that only joins two others is an automatic bridge and neither of them knows the other. A
  plugin extends the renderer through `engine/render`, never by importing `render`. The solver is
  its own package (`plugins:physics/runtime/sim`, without `core`), and `physics` and `multiplayer`
  understand each other only through `core` tables (`Pose_Target`, `Motion`).
  `plugins/*/plugin.mirai` lists the plugins with their parts and dependencies;
  [first-party plugins](../.agents/skills/mirai-plugins/references/plugins.md#first-party-plugins)
  says what each one does.
- **no layer** `tools/mirai`: the `mirai` CLI; `mirai --help` lists its commands.
- **no layer** `tools/kai`: the standalone `kai`, client and server over any folder
  ([standalone kai](../.agents/skills/mirai-kai/references/model.md#the-standalone-kai)).
- **no layer** `tools/hub`: `mirai-hub`, the headless server with the services of `online/service`.
  It links SQLite statically; the ARM64 cross-build uses musl. Build natively on x86-64 for OVH
  ([deployment](../.agents/skills/mirai-kai/references/server.md#deployment)).
- **no layer** `demo`, `templates`: the demo project, whose `tools/content` generates its assets,
  and the `mirai new` templates.
- **no layer** `shaders/`: the single Slang source.

The low-level packages `render`, `audio` and `std/anim`, and the `physics` solver, are declared
`mirai_render`, `mirai_audio`, `mirai_anim` and `mirai_physics` so they do not clash with the
libraries that use them; these import them with aliases (`gpu`, `mixer`, `lib`, `sim`).
