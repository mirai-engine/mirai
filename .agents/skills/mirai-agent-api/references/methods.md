# Method catalog

Methods of `editor`, active plugins and `engine.describe` (`editor/api/rpc.odin`). **Live schemas
come from `mirai rpc describe <method|prefix>`** ([describe](api.md#mirai-rpc-describe)); this
catalog records only non-obvious behavior, rejections, frame waits, undo rules and examples.
Protocol and errors: [api.md](api.md).

## Server and execution

- `engine.describe`: no params returns the index (core summaries, plugin method names, active
  plugins). `methods` fetches full schemas in one call; `plugin`/`prefix` narrow summaries and
  return the schema when one matches. Unknown name, empty `prefix`, or methodless `plugin` ->
  `-32602`.
- `engine.diagnostics`: inspect after any failed capture, test or Play before retrying.
  - `since` (previous `console.serial`) returns only new output.
  - `asset_errors` flags `Duplicate_Id` (`Reassigned` vs `Unresolved` while editing) and version
    mismatches with the `mirai import` command to redo them.
  - `problems` are per world ([problems](../../mirai-core/references/core.md#problems)): compare
    `last` against a saved `serial` after advancing to verify a fix. Opening a document or starting
    Play clears its problems. Validation classification:
    [rhi](../../mirai-rendering/references/rhi.md#device).
- `engine.status`: frame CPU breakdown (`cpu`), per-pass `gpu_timings` with the `commands` each
  pass recorded, GPU plugin `counters` (2 frames behind, e.g. `vfx.particles`), viewport `ev100`,
  top-16 loop `functions`, `geometry` pool and page stats, `assets` counts, and `pending`
  (`programs`, `pipelines`, `assets` currently drawing stand-ins; wait with
  `--wait-until 'pending={"programs":0,"pipelines":0,"assets":0}'`).
  - What is drawn, 2 frames behind: `commands` of the frame (`draws`, `indirect_draws` and their
    `indirect_records`, `dispatches`, `indirect_dispatches`, `pipeline_binds`); by kind (`static`,
    `skinned`, `terrain`, `foliage`, `impostors` (crowns; impostor cards draw in foliage's own
    passes), `grass`) `tested_kinds` (instances tested, clusters and triangles the levels of those
    visible gave) against `visible_kinds`: the difference was culled; `culled_instances` and
    `occluded_instances` say why. `rastered_triangles` and `small_triangles` (and the same in
    `shadow_maps`, in texels, for the frame and in `levels` and `lights` for each level of the
    sun and each light with tiles, with their `instances` and `clusters`) count, by kind, the
    triangles the raster drew and those whose box spans under a pixel each way: detail past what the
    view shows, exact, from the raster's own test. `pipelines_compiled` since the frame before is 0
    when stable; `transient` is what the last frame took of its upload ring. Particles do not pass
    through the cull: the `particles` counter and the commands of their passes give them.
    `allocations` is what the allocator of the application gave in the last frame (count and bytes,
    the temporary allocator aside): 0 in a stable frame.
- `engine.step`: manual editor only; advances editor, game and render by fixed `dt`.
- `engine.shutdown`: stops Play and exits after replying; fails if a file dialog is open.
- `engine.gpu_lose`: simulates device loss on next submission so the editor restarts
  ([recovery](../../mirai-editor/references/editor.md#gpu-that-stops-working)).

## Editor and viewport

- `editor.inspect`: selection, tool, snap, document, camera (`fov` vertical deg), interactions,
  window, `layout.widgets` (`[x,y,w,h]` window points) and `commands` (menus/shortcuts with method,
  params and enabled/checked state). Call a command's underlying method directly with explicit
  params; test UI-only entries via `editor.input` + `capture {ui:true}`.
- Unavailable calls fail with `-32001` and reason; `engine.describe` reports always-unavailable
  methods. `editor.tool` sets gizmo mode or plugin tool; `editor.select` replaces selection (undo
  step; bad entity -> `-32602`); `editor.watch` toggles watch mode on `task`.
- Sections: `editor.section_edit` edits a `Scene_Reference` in place (Edit only; flush writes all
  edited sections); `editor.sections` returns map/cost; `editor.section_edit`,
  `editor.section_view` (`Active`, `Loaded`, `Unloaded`, `Auto`) and `editor.section_travel` wait
  until loaded (`api_sections_settle` runs the frames, also in a manual editor);
  `editor.section_preview` previews a section's `Sky`/`Sun`/box (Edit only).
- Material doc: `editor.material` opens/focuses a `.mat`, picks up to 16 `parameters` and sets
  preview `channel`; `editor.material.variants` sets up to 6 temporary `[{label,values}]` variants
  without editing the `.mat`.
- `editor.input`: manual editor only; each event runs one real-input frame and returns
  `editor.inspect`. Held keys/buttons replace previous event; `mouse_position` and `mouse_delta`
  are mutually exclusive; Mac Cmd is `Left_Super`.
- `capture` (GPU required; no document/history change): waits until `pending` clears and textures
  stream in (fails past timeout listing pending items). Adds `textures_pending`, `instances_drawn`,
  `instances_culled`, `instances_occluded` when nothing drew or textures remain, and `settling`
  when GI probes or exposure still gathered (given `frames` stopped early; `mirai capture` warns).
  - `ui:true`: full window with editor chrome (forbids `width`, `height`, `of`).
  - Without `ui`: `of` is `Auto` (`Game` if caller has Play, else `Scene`), `Game` (offscreen game
    camera + game UI), or `Scene` (viewport camera + inspection mode, no chrome/gizmos/game UI).
    `width`/`height` in `0..4096`; `region` `[x,y,w,h]` in pixels (`-32602` if out of bounds);
    `seconds` sets window clock (Edit/Scene only, not Game).
  - `debug`: overlay names drawn over offscreen single captures and filmstrips (not with `ui`).
    `play.step` shows the completed tick. In continuous Play, bounds, skeleton, match and
    collision shapes follow the drawn frame, including the first cell before a step.
    The editor draws `bounds` and `trajectory` (filmstrips only); plugins register the rest with
    a `Capture_Overlay_Provider` (`name` + `draw`): `skeleton`, `match` (query vs chosen
    trajectory and root lag of motion matching), `collision`, `contacts`, `joints`, `hitboxes`
    (open ability windows; red once they hit) and `navigation` (navmesh, links, agent paths). An
    unknown name fails `-32602` listing those the project has.
  - Filmstrip (`every`, `count`): steps caller's Play with `segments` (nothing held after) and
    packs ticked cells into one PNG (`follow` centers each cell on an entity).
  - `path`: absolute or project-relative (pre-opened before drawing; bad/folder path -> `-32602`);
    omitted writes `.mirai/captures/` and returns inline MCP image.

```json
{"path": ".mirai/tmp/walk.png", "every": 6, "count": 8, "follow": "Player",
 "debug": ["skeleton", "bounds", "collision", "trajectory", "match"],
 "segments": [{"for": 48, "keys": ["W"]}]}
```

- `render.inspect_entity` reports visibility, culling and skinning for authored and generated
  meshes. In Play, use `scene.inspect` with `world: "Game"` and `include_runtime: true` to find a
  terrain piece with a `Generated_Mesh`. Pass its entity handle to inspect the current drawing.

```json
// Params:  {"entity": "Player", "world": "Game"}  // world: "Auto"|"Scene"|"Game"
// Result:  {"entity": "0x...", "name": "Player", "has_mesh": true, "mesh": "...",
//           "visible": true, "culled_reason": "None", "lod": 0, "levels": 4,
//           "aabb_min": [...], "aabb_max": [...], "distance": 4.2,
//           "textures_pending": 0, "materials": [...], "skinned": true, "skin_updated": true}
```

- `view.viewport`: returns the cached turn viewport snapshot without recapturing.
- `editor.view_mode.list`/`set`: core modes, `collision` / `collision.<layer>`, and active plugin
  modes (case-insensitive except layer; prefab -> `-32602`; Play forces Lit).
- `camera.set` (`idempotent`): `position` != `target`, `fov` 1..170 deg (no roll), or `entity`
  (copies camera pose/FOV/`Exposure`; excludes `position`/`target`/`yaw`/`pitch`). `exposure`:
  `scene`, `camera`, or `manual` (`ev100` -10..24). While the game is viewed (Play, or paused by
  `play.step`), a camera it places shows the game in place of the game's own until Play stops,
  the user pauses or resumes, or `game: true` (alone) gives it back.

## Collision

Case-sensitive project names (`Collision_Category`, `Collision_Preset`: `default`, `trigger`,
`custom`). Discover via `physics.collision.inspect`; declare via `names.create`. Contract:
[collision model](../../mirai-physics/references/engine.md#collision-categories-and-presets).

- Masks are name lists (`["*"]` = all). Write `Collision_Settings` via `settings.set`.
- Edit entity collision via `scene.write` (`Collider.preset`, or `sensor`/`belongs`/`collides` when
  `preset:"custom"`; `Query_Filter` via `filter.block`). Presets ignore custom fields; unknown name
  fails listing valid names. `prefix` targets nested collision fields; hidden/transient/read-only
  fields are rejected.

## Animation

Plugin methods live in [animation-api.md](../../mirai-animation/references/animation-api.md). Prefer
intent (`animation.character.setup`, `animation.request`, `animation.clip.edit`), check metrics with
`animation.analyze`, preview clips with `animation.capture`, and verify real Play with `capture`
filmstrips (`debug`) + `animation.inspect` (`Match`/`Pose`) + `animation.history`.

- `animation.inspect` part `Rig` adds `lod` (`period`, `wait`, `skip`, `plain`, `skipped`,
  `waited`; omitted when everything ran) to tell why a far rig stopped posing. Part `Match` and
  each `animation.history` row add `velocity`, `lag`, `travel`, `phase`, `fade_remaining` and
  `root_delta`. `trajectory:true` (default false: token budget) adds the `trajectory` the last
  search asked for and the `candidate_trajectory` of the row it chose.

## Cinematics

`cinematics.*` reads/plays timelines; create timelines (`preset:"cinematic"`) and actors
(`Animation_Target`) with `scene.write`, and edit tracks/markers with `animation.*`. In Edit,
`cinematics.control` moves the Tracks playhead without dirtying the document; in Play it queues a
runtime command ([cinematics](../../mirai-gameplay/references/cinematics.md#editor-and-api)).

## Ragdoll

`ragdoll.setup` (`ragdoll` plugin) builds bodies, colliders, joints and `Ragdoll` from `.skeleton`
body detection in one undo step, replacing any existing ragdoll
([ragdoll](../../mirai-plugins/references/ragdoll.md#setup-by-api)).

## Cloth

`cloth.proxy.generate` (`cloth` plugin) writes a single-sheet simulation `.mesh` beside a source
mesh for `Cloth.proxy`, keeping vertex colors and skinning at the requested `edge_length`
([cloth](../../mirai-plugins/references/render-plugins.md#cloth)).

## Interfaces

`ui.*` (`ui_inspector` plugin) edits `.ui` files as undo steps, rejecting trees that fail to load.
Create via `ui.write` on a new path or `asset.create {kind:"ui"}`; render alone via `ui.capture`
([ui-inspector](../../mirai-plugins/references/ui-inspector.md#api)).

## Painting and shapes

Document viewport tools (Edit scene in front, one undo step, atomic on error):
- `paint.stroke` / `paint.clear`: world-space stroke paints vertices within `radius` across LODs
  into a new `.paint` referenced by `Painted`; hitting zero vertices -> `-32602`
  ([paint](../../mirai-plugins/references/plugins.md#paint)).
- `shapes.stamp` / `shapes.corner`: Stamp/Corners modes (`-32602` if missing outline or crossing
  edges); edit `Shape_Brush` children via `scene.*`
  ([shapes](../../mirai-world/references/shapes.md#shapes-tool)).

## Profiling

Records frame CPU zones, `std/jobs` tasks, GPU slot waits, GPU passes and measurement conditions
(last `PROFILE_CAPTURES` kept in `editor/profile.odin`).

- `profile.capture`: `advance:true` runs frames inside the call, acquires `measure.lock` up to
  `wait` ([turns](../../mirai-projects/references/build.md#turns-between-processes)), then waits
  for `pending` to clear, warms GPU clocks, and records. `advance:false` records live/stepped
  frames (fails if already recording); frames that began over `PROFILE_SETTLE_GAP` after the
  previous one, the first after the frame before the capture included (calls step them, the GPU
  idles), make it `comparable:false` with the loss `Cold`. So a manual editor's `advance:false`
  capture is never comparable. `engine.status` and `profile.frames` carry `cold:true` for such
  frames: their times are no measurement. Refuses validation, VSync or frame limits unless
  `allow_limited:true` (marks `comparable:false`); headless skips display pacing. `memory:true`
  samples world/process/GPU memory (leave off for timing). Its `conditions` carry `window` (drawable
  pixels) and `render`, what the views draw the scene at (`graphics.status` `rendered`).
- **One reading per capture** (`Profile_Reading`, `editor/profile_reading.odin`), made when the
  capture is built. `profile.summary`, `profile.frames`, `profile.compare` and the
  [Profiler](../../mirai-editor/references/panels.md#layout) all answer it, so an agent and a
  person name the same frame, cause and losses. Frames go by 0-based index in both.
  - `losses[]` (`code`, `text`): `No_Frames`, `Stopped`, `Zones_Lost`, `Passes_Lost`,
    `Resized`, `Gpu_Unmeasured` (a drawn
    frame of a device lacks GPU times), `Cold`, `Vsync`, `Frame_Limit`, `Validation`,
    `Stand_Ins`. `comparable` is true only without losses, and each `text` says how to record
    without it. `notes` keep what does not invalidate (build optimization, headless, what bounds
    the frames, spikes, few frames).
  - `frame`: `p95_ms`, `p99_ms`, `max_ms` (of `worst[0]`) and, against `budget_ms` (a parameter
    of `profile.capture` and `profile.summary`, 16.667 by default), `over_budget` and
    `longest_block` (`first`, `frames`, `ms`): the run of consecutive frames over the budget
    that took the most wall time together.
  - `time` (the mean in the summary, per frame in `profile.frames`): `wall_ms` = `work_ms` +
    `wait_ms` + `unknown_ms`. `parallel_ms` is the job time of the other threads: beside the
    wall time, no part of it, and it can exceed it.
  - `cause` (of the worst frame in the summary, per frame in `profile.frames`): `code` `Zone`
    (the main thread zone whose own time is the most over its median in the capture, with its
    `owner`), `Gpu_Wait` (slot or image), `Job_Wait` (blocked on a counter), `Pacing` or
    `Unknown` (time no zone covers), `ms`, `usual_ms`, `outlier`, `confirmed` (false for a
    hypothesis when zones were lost or nothing names the time), `evidence` and `next`, the call
    that confirms or refutes it.
    A nested zone counts in the innermost alone and the jobs of other threads in none.
  - `profile.frames` separates the job counter waits from useful work each thread did while
    helping. `job_waits` gives the interval, thread, activity and step when known. `waits` names
    the previous GPU submission and separates its slot wait from the image or presenter wait.
    `waited_frame` is its capture index, or -1 outside the recording. A pass submitted after a
    wait cannot explain it.
  - `allocation_sources` counts successful requests once, in the innermost zone. A worker
    inherits its submitter. The per-frame totals can also include unknown requests outside
    zones. A capture keeps the originating step and plugin across reloads. The summary ranks
    up to 64 zones by the bytes requested in each, across all frames.
- `profile.save` writes baselines to `.mirai/profiles/baselines` (version 5 keeps memory
  sampling, losses including transfer overflow, p99, worst frame, frames over 16.667 ms and their
  longest block). Older baselines must be recorded again. `profile.compare` takes either `base` or
  `baseline`. Record the same number of frames with the same settings, scene, device, first drawn
  camera, starting tick and startup pipeline store state. The store state describes what the device
  read at startup. It cannot certify a hit for a particular pipeline. Engine and project
  fingerprints, entity counts and worker counts are informational. Unequal lengths, different memory
  sampling, other blocking differences or losses on either side yield `comparable:false`,
  `verdict:"Invalid"`, `differences` and `losses` without deltas.
  - The verdict checks the mean, longest block and any p99 or maximum above the 60 Hz budget,
    with 3% tolerance on durations. Every change in the number of frames over budget counts.
    Improvements alone give `Saving`, including removing a hitch with a flat mean. Worsening
    alone gives `Regression`. Both give `Mixed` (no saving), neither gives `Unchanged`.
  - Repeat both runs before relying on one pair.
- `profile.load`: reports last document, Play or section load (`ready_ms`, `resident_ms`, `waits`,
  `phases`, `assets`, `slowest`, `pipelines.compiled` / `late_frames`). `control_frame` is one-based
  from load start. It requires a drawn game tick with a focused local drive, live collision
  and ready local sections. Zero means unobserved. An intro can hold control past residency.
  Match `controlled_body` to `play.player` and the load id and frame in `profile.frames`.
  `pipelines` adds what the frames lost to them: `blocked_ms` (wall time the thread of the
  frames waited for the driver, counting overlaps once). The first player load includes
  renderer startup. Use the variant asker to distinguish startup from scene requests.
  It also reports `waited`, `late` and `missing_ms` (pipelines
  that went in place after a frame needed them, and the longest), `ahead` / `ahead_idle`
  (asked ahead, and of them taken by no pass yet) and `missing_at_control` (pipelines and
  programs missing then). Check `control_frame` before interpreting a zero. A variant that only
  reduces work leaves the full pass available and does not count as missing.
  `variants:true` lists each pipeline asked for since the load began, the route after it
  included: `asker`, `feature`, `state`, `cache_hit`, `asked_ms`, `needed_ms`, `started_ms`,
  `ended_ms`, `placed_ms`, `used_ms`, `driver_ms`, `waited_ms`, `missing_frames`. Negative times
  belong to startup before the first scene opened. `used_ms` records the first command list bind.
  `missing_frames` counts up to the frame it went in place, or to the last frame drawn while it
  is still `Asked`, `Making` or `Made`; one `Refused` or `Dropped` counts none, and is not among
  `late` nor in `missing_ms`.
  Section intervals can overlap the scene.
  `asked` includes `lost` records. A headless session waits where a window draws without.
  Compare `blocked_ms` there with `late` and `missing_ms` in a window.
- `profile.cost`: counts one viewport frame by mesh and material (instances, clusters, triangles,
  opaque/translucent pixels, what the shadow maps drew); fails if viewport is occluded.
- `profile.gpu_memory`: groups all device buffers/textures/BLAS by name (`held_bytes`,
  `driver_bytes`, `outside_bytes`) without advancing a frame.
- Reading captures: limiter is `paced`, `gpu`, or `cpu`; `self_ms` excludes child zones;
  `gpu_measured:false` frames are excluded from summaries. On Metal, encoders overlap: each pass
  runs from the previous pass's end to its own last encoder's end and counts only busy GPU time
  within, so work hidden under an earlier pass reports 0 and the passes sum to `gpu_ms`. Each GPU
  pass carries the `commands` it recorded: `profile.summary` `gpu[].commands` the most a frame
  recorded in that pass.
- Breakdown of one frame (a still camera): `profile.capture` with `advance`, then
  `profile.frames`: each frame lists every GPU pass as it ran (their `ms` sum to `gpu_ms`) with its
  `commands`, their sum, and `drawn`, what the GPU counted of that same frame (`tested` and
  `visible` by kind, culled and occluded instances, `rastered_triangles`, `small_triangles`, and
  the `shadow` maps, instances, clusters, triangles and small ones) and its `allocations`;
  `profile.summary` `allocating_frames` counts the frames that allocated.
- Request `profile.frames` with `transfers:true` for per-frame bytes, copy counts, growth,
  native builds and resource events. `deferred_bytes` plus `levels_bytes` share 4 MiB per
  renderer submission. `geometry_bytes` includes deferred ranges. Pool moves and retained mips
  are device copies. `prepare_ms` covers the producer's indexed inputs and may overlap a frame.
  Pair handles with serials. `Queue_Admitted` includes the wait for space. Ready records
  installation, independent of visibility. Check `drawn` and captures for appearance.
  `lost` counts omitted events. Their sum, `lost_transfers`, invalidates a comparison when
  nonzero. Compare host zones such
  as `ray inputs` and `geometry staging` with GPU passes and submission waits separately.
- CLI benchmarks (`bench compare` and `bench flight` set `MIRAI_NO_MACHINE_SETTINGS=1` for the
  editors they open unless it is set already, `0` to read the machine's file):
  - `mirai bench compare <project> --base <ref|checkout> [--size WxH] [--scene S] [--camera
    x,y,z,tx,ty,tz]`: any project folder, inside the engine or not. Each engine measures its own
    copy, `<checkout>/.mirai/bench/<name>-<hash>`, kept between runs and brought up to date with
    the changed files only (`session_mirror`), so what is current is not rebuilt; the project is
    only read and an editor open on it does not matter. The base is `.worktrees/render-base` at
    the ref (or the checkout given), whose own tool builds its copy; a project of the engine is the
    base's own version there. `--size` (default 1920x1080) is what the views render
    ([sizes](api.md#sessions)); the table header states what each editor read back, and it fails
    when they differ or are not the size asked. Built alike, it acquires `measure.lock`,
    alternates `--pairs` captures and checks each against the first head capture. The table
    includes mean, p95, p99, worst frame, frames over budget and longest block. Read the range
    of paired differences before interpreting a median. Each editor samples memory in a separate
    frame after all pairs so querying the driver stays outside the timings.
    A busy GPU at either endpoint, incomplete CPU or GPU coverage, rejected captures, mismatches
    or missing evidence (including a build without `run`, `over_budget` or `longest_block`) cause
    exit 1. Inspect the warnings in
    `bench.md` and raw summaries in `bench.json` under `--out`. No deltas are published.
  - `mirai bench flight [project] <flight> [--limit MS]`: at the capture plan's size rendered, runs
    `tests/flights/<flight>.mirai` segments through `editor.input` + `profile.capture`, printing
    hitch/settle tables (exit 1 past `--limit`, `rhi.WATCHDOG_EXIT_CODE` on GPU hang).
    The copy draws at Native in memory so Auto cannot shrink the requested view. The optional
    `preset` is checked against each capture. `flight.json` keeps resolved
    poses, input segments, load data with pipeline variants through the route, capture conditions,
    per-frame transfers, notes, losses and GPU coverage. Lost pipeline records disqualify the run.
    The slowest frames and memory origin use zero-based positions in the full `frames` array.
    A frame's `index` and `cause.frame` belong to its capture and restart at each chunk.
    Each frame includes the Profiler cause, waits and up to 256 main-thread zones through depth 16
    taking at least 0.005 ms. `hidden_zones` counts what the query left out. Use `self_ms` to avoid
    counting nested work twice. Frame times include memory sampling. The report shows world, private
    process and GPU MiB at the first and last frame ends, their change and each column's peak across
    all frames. Finish with a still segment at the opening view. `memory.returned` requires a
    completed route and a matching first drawn camera in the last chunk after a different view was
    observed. The last still segment before moving supplies `memory.origin_frame`. Both that segment
    and the return must end with a clean capture and no pending work, including texture levels.
    The report then separates the change since that frame from initial loading. Without that pair
    the index is -1. Use `--timings-only` to repeat the same route without sampling memory. Keep
    those timings separate from flights that sampled memory. A rejected chunk makes the flight
    diagnostic only. Check the loss codes in `flight.md` and the details per chunk in `flight.json`.
    Compare only complete, matched chunks.
  - `mirai bench pipelines [project]`: cold/warm player runs checking pipeline cache hits.

## History

`history.undo` and `history.redo` act only on the caller's steps
([undo by author](../../mirai-editor/references/document.md#undo-by-author)). Fails with
`Nothing to undo`/`Nothing to redo` or when a linked-prefab step is blocked by later steps from
other authors. In a manual editor, runs one frame before replying so derived plugin state updates.

## Scene

Entity selectors and transactions: [api.md](api.md#method-conventions).

- `scene.audit`: static preflight check on the document or game world.

```json
// Params:  {"world": "Auto", "blend_ratio_warn": 0.25}  // world: "Auto"|"Document"|"Game"
// Result:  {"passed": false, "summary": {"entities": 42, "mesh_entities": 30, ...},
//           "flags": [{"severity": "Warn", "area": "Material", "code": "...",
//                      "entity": "Wall", "message": "...", "fix": "..."}]}
```

- `scene.inspect` (`read_only`): filters `entity`, `name` (`*` wildcard, case-sensitive),
  `component` (unknown -> `-32602`), `world:"Game"` (with `player` and `tick`; returns
  `playing:false` if no Play), `storages`/`storage`, `components` (`true` or list),
  `include_runtime:true`, pagination (`offset`, `limit` <= 4096). `root` returns a nested tree
  matching `scene.write` (omits default fields, un-IDed entities and sections).
  - Base fields (`Transform`, `Name`, `Id`, `Parent`, `Hidden`, `Disabled`) sit at top level
    (`enabled`, `active`, `off`, `prefab`), not inside `components` (writing them in `components`
    -> `-32602`). Runtime entities use hex handles.
- `scene.write`: unified document/game writer (`cook/author/scene_document.odin`,
  `editor/api_scene_write.odin`). Partial patch by default (matches by `id` or sibling `name`,
  `null` removes a component, `"delete":true` deletes entity or disables prefab member);
  `replace:true` declares the complete subtree under `root`.
  - Supports `preset` (recipe name; enabling a `Sun` disables the previous one), `prefab` (linked
    instance), and `copy` (deep clone with new ids). Prefab non-root members cannot reparent out of
    their instance. Returns `created: [{id, name}]`.
  - A rotation is `rotation_deg` (what the document of a scene shows) or `rotation`, the
    quaternion `[x, y, z, w]` kept to the last bit (`content.transform` writes it); never both.

```json
{"root": "Arena", "entities": [
  {"name": "Lamp", "preset": "point_light", "position": [0, 3, 0],
   "components": {"Point_Light": {"intensity": 40}}},
  {"name": "OldCrate", "delete": true}
]}
```

- `batch`: 1..256 calls in order (`editor/api/batch.odin`). `"$N"` / `"$N.path"` injects prior
  results (`"$$"` escapes literal `$`). Stops at first error (`calls[N] <method>:`, prior results
  in `data`). `transaction:true` groups scene edits into one atomic undo step (file writes remain).

```json
{"transaction": true, "calls": [
  {"method": "scene.write", "params": {"entities": [{"name": "Box", "preset": "cube"}]}},
  {"method": "scene.ground", "params": {"entities": ["$0.created[0].id"]}}
]}
```

- `scene.open`: opens a scene/prefab with empty history (omitted `path` reloads); fails as guest.
  With `Spatial` sections it runs the frames in which streaming decides and loads them
  (`api_streamed_settle`): none is left `Loading` on `Scene_Reference.streamed`'s zero, `Active`.

## Spatial queries

`scene.raycast`, `scene.bounds` and `scene.ground` query document `Mesh_Renderer` geometry (no
physics or foliage batches), including same-frame edits.

- `scene.raycast` and `scene.ground` surfaces ignore hidden/disabled entities; boxes include ghosts.
- `scene.ground` drops each entity vertically onto the highest surface below (rising at most entity
  height or `GROUND_RISE`), optionally `align`ing to surface normal, in one undo step. Fails with
  index if nothing is below or an entity descends from another in the list.

## Editor documents

- `editor.document`: `Open`, `Activate`, `Close`, `Preview_Sun` by `path` (default: active tab or
  front asset doc). Switching scenes stops Play; `Open` on unsupported asset -> `-32602`;
  `Close` drops history; `Preview_Sun` requires a prefab. `scene.open` replaces the active tab.

## Play

Play and Simulate run in-process on world copies
([Play](../../mirai-editor/references/editor.md#play)). The caller's run is its AI turn's
(`X-Mirai-Ai-Task`) or the user's outside a turn; turns never stop/pause the user's Play.

- `play.start`: flushes dirty edits, compiles changed project Odin first (build errors in
  `data.diagnostics`) and clones the world. Re-calling returns the same run unless the document
  changed. `from` (`Camera`/`Point`) fails in a turn or `simulate`. `online` needs `multiplayer`.
  Outside a turn, `online:-1` uses the Play menu's server and player choices. With Dedicated,
  explicit `players` overrides the total client count. Overrides last for this game only.
  While joined to a host's game, leave it with `play.stop` before starting a local game.
  For Dedicated, `play.network.status` reports `dedicated:true` and `Waiting` until the invitation.
  Then `run.role` is `Client` and `processes` counts only the extra visible players. Explicit
  positive `online` starts a listen server. While idle, `play.network.status` reports the
  menu's local and online player counts.
- `play.status`: also when nothing plays, `cursor` is what the pointer of the window shows, which
  no capture has: `shape` (`Hidden` while hidden), `image` (the `.tex` it shows; zero: the
  system's) and `relative`.
- `play.stop` / `play.pause`: `pause` is user Play only (`here:true` resumes from `play.seek` tick,
  discarding later history).
- `play.step`: pauses user Play or steps turn's run through real device input (`keys`, `tap_keys`,
  `mouse_buttons`, `mouse_position`, `mouse_delta`, `text`, `gamepads`, `press`, `drive`,
  `look_at`). `segments` replaces top-level `for`/input; `until` runs up to 8 `play.check`
  conditions. Duration `for` accepts ticks (`60`) or seconds (`"1.5s"`).
  `trace` samples up to four entities by `entity` (supports `*`) or `component`, a single `storage`
  or the `view`. Set `every` to the number of ticks between samples.

```json
{"segments": [{"for": 3, "keys": ["Space"]}, {"for": 30, "keys": ["W"]}],
 "until": [{"entity": "Player", "field": "world_position.1", "compare": "Above", "value": 1.2}],
 "trace": {"entity": "Player", "fields": ["world_position"], "every": 5}}
```

- `play.audit`: live health check (same result shape as `scene.audit`; adds live UI cursor-capture
  and keyboard-focus checks, NaN/stuck checks, GPU/CPU frame budget checks and the visual checks of
  the [audit gate](../../../../docs/game/testing/explore-qa.md#audit-gate)). CLI gate:
  `mirai play audit [project] [--ticks N] [--explore] [--copy]`.

```json
{"ticks": 60, "frame_ms_budget": 16.7, "blend_ratio_warn": 0.35}
```

- `play.check` (`read_only`): evaluates
  [conditions](../../../../docs/game/testing/scenario-assertions.md#scenario-assertion-reference);
  unknown name/field -> `-32602`; unmet condition -> `passed:false` with `failure`.
- `play.view` (`read_only`): active camera pose/lens/blend, `Camera_Follow`, and projected `points`
  (entity middle, not feet). `authority.kind` says who chose the camera (`Default` body camera,
  `Override`, `Activation`) with its `owner`, `order` and the playing `Camera_Modifier`s; `arm` is
  the Orbit spring arm (`desired`, `current`, `blocked` while short of desired, pulled in or
  going back out, `body_hidden`). `trace.view` and `view` conditions read the same fields.
- `play.events` (`read_only`): items of the `core.Events` fields of one storage (`Physics_Events`,
  `Ability_Events`, `Nav_Events`, `Perception_Events`, game ones) by reflection, filtered by
  `entity` (any `Entity` field). No `from`/`to`: what the log holds now (the last frame); with
  them, each frame of the history replayed, `limit` bounded (`dropped`, `next`). An unknown or
  event-less storage lists those that report events.
- Live mutations: `scene.write` with `world:"Game"` (partial patch, hex handles, teleports via
  `core.place`, spawns prefabs, atomic rollback on error; no `replace`/`kind`) and `play.push`
  (queues requests into `core.Queue` storages for the next tick).
- `play.input`: holds named seat actions for `for` ticks (rebind-safe; bad value -> `-32602`;
  networked server refuses client seat).
- `play.record` (GPU): fixed-fps 16-bit PNG or linear EXR + 32-bit float `audio.wav` +
  `manifest.json` + contact `sheet.png` (`sheet:0` disables). Ends paused.
- `play.history` & `play.seek`: inspects/rewinds non-networked run (or user's last stopped Play).
  `trace` and `verify` (detects first nondeterministic tick/field) replay without mutating current
  Play state. Verification ignores table change and layout cursors (`core.Seen`, `core.Shape`)
  in storage copies because restoring a world advances its table versions.
- `playtest` plugin: `play.observe` (compact tick/player/UI/targets snapshot; optional `step` acts
  and observes in 1 call), `play.qa.start`/`report`, `play.explore`
  ([explore-qa](../../../../docs/game/testing/explore-qa.md)).
- `play.player`, `play.ui` (window-point `rect`s; omits `World_Widget`), `play.audio` (shared
  editor mixer), `play.scenario.run` ([scenarios](../../../../docs/game/testing/scenario.md)).
- `play.audio`: per voice `state` (`Playing`, `Virtual_Budget`, `Virtual_Silent`, `Fading`,
  `Unloaded`), `effective_gain` (the gain voices are ranked by), `distance`, `transmission`;
  `listeners` (at most 4); `one_shots`, the newest of the `audio.play` ring of fixed ticks
  (`Sounds_Played`, a host storage no world copy holds) with `outcome` (`Played`,
  `Culled_Distance`, `Rejected_Mixer`, `Missing_Asset`); `deduped`, asks of a rollback tick that
  found what it played.
- `play.audit` flags `ui.node_collapsed`: a shown content node (text with text, image, button,
  field...) laid out with no width or height; containers, spacers and prompts are exempt.
- `multiplayer` plugin: `play.join` (outside turns) starts a client in the guest editor.
  Poll `play.network.status` until `run.status` is `Connected` or `phase` returns to `Idle`
  with a reason. The status method also works inside a turn. Besides the editor's network game
  (`phase`, `invite`), `run` reads the run of the call (the turn's, or the user's Play), or `player`
  N, an online client of the turn's game: `role` (`Local` without a network), `links` (`rtt_ms`,
  `jitter_ms`, `loss`), `rollbacks`, `resimulated` ticks, `recent_resimulations` and the newest 32
  `recent_corrections` (`tick`, `entity`, `field`: `Position`/`Rotation`/`Scale`/`Linear`/`Angular`
  or the component, `magnitude`, `placed`). A client diagnoses prediction; a server shows links
  only: `mirai rpc --project . play.network.status '{"player":1}' --select run`.

## Simulation

Runs the scene with editor camera and no player input
([contract](../../mirai-editor/references/editor.md#simulate)):
- `play.start {simulate:true}` fails if Play/Simulate is active, inside a turn, or with
  `players`/`online`. `play.step` rejects player input.
- `simulation.move` pushes dynamic bodies (`release` zeroes velocity; rejects characters and
  compound children); `simulation.apply` copies transforms of distinct existing entities back to
  document.
- `physics.settle` (Edit only): drops specified `Collider` entities in one undo step (`-32602` on
  un-droppable entity; `rested:false` + `reason` on tick limit).
- `physics.inspect {entity}` (Play/Simulate, read-only): only what `scene.inspect` cannot read:
  `awake`, `mass`, `inv_mass`; `contacts` per manifold (`other`, `sensor`, `normal` toward
  `other`, `points` with `separation` below 0 when overlapping and `impulse`); `joints` (`a`,
  `b`, world anchors, `separation`, `force`/`torque` of the last step vs
  `break_force`/`break_torque`, `broken`). `-32602` without a body or a running simulation.
- `abilities.inspect`: each candidate's `blocked` names exactly what fails (the status, the mode,
  `condition N`/`cost N` with the attribute's value against what it needs, the cooldown left);
  each open window's `hitbox` gives its world `center`, `rotation`, `size` and the `targets` it
  already hit.
- `nav.agent`: the `note` of a `Failed` agent or one with a partial path says why it stops short
  (no path, or a goal cut off from where it stands), then the `navigation.*` problems reported on
  it (`code: text`), such as `navigation.off_mesh` or `navigation.blocked`.

## Saves

Project saves folder ([save](../../mirai-gameplay/references/libraries.md#save)):
- `save.list`: reads headers (Edit/Play), reporting corrupt/version-mismatched slots with `error`.
- `save.delete`: queues on active Play or deletes file directly (no undo).
- `save.write` / `save.load`: require caller's Play (pushes `Save_Requests`; live Play captures
  thumbnail, paused/turn Play advances 1 tick without thumbnail). `save.load` replaces the world
  and invalidates entity handles.

## Build

- `build.start`: compiles `editor` library in background (even during Play) and hot-reloads in
  place keeping scene, Play, history and turns (restarts only when data migration cannot stay in
  place; `restarting:true`). `target:"shaders"` publishes project shaders and returns the
  `generation` folder in use, the `engine` it compiles and `settling` (probes or exposure still
  gather; a reload restarts the probes only for a changed `Ddgi_*` stage; `mirai shaders` prints
  all three); `target:"game"` builds
  shipped binary to `out` (default `.mirai/game`). One build job runs at a time.
- `build.check`: type-checks project packages without compiling/reloading.
- `build.test`: runs `@(test)`s of `package_folder` (default `game`, optional `tests` filter).
- `build.status`: current build phase, diagnostics and `game` path.
- `player.start` / `stop` / `status`: builds `play` library (or runs `shipped`) in standalone
  `mirai-player` (one at a time; blocks concurrent `build.*`).

## Project

- `project.get`: `project.mirai` fields and plugin states (`active`, `named`, `needed_by`).
- `project.set`: atomic validation before write (bad field/path, unknown/automatic plugin, or
  disabling a required dependency -> `-32602`). Returns `{building, active_plugins}`; changing
  `plugins` or `build` triggers an editor rebuild/restart.

## Prefabs

Prefabs are single-root `Prefab`-kind `.scene` assets (`asset` by path or id). Invalid id,
non-prefab scene, missing override, or non-instance entity -> `-32602`; other failures -> `-32000`
([errors](../../mirai-editor/references/prefabs.md#errors)).

- Instance operations target `root`. `prefab.list` lists top-level document instances with `stale`
  status (`prefab.refresh` updates stale ones).
- `prefab.inspect`: on `entity` derives overrides (`field`, `added`, `removed`, `turned`, `child`)
  and nested `links`; on `asset` returns `base` and variant `chain`.
- `prefab.variant.create` writes a variant without placing it; `prefab.apply {target:"Base"}`
  propagates through variant to base (`-32602` if not a variant).

## Components and assets

- `component.list`: no filter returns `{name, description}` index; `name`/`names` (up to 16) returns
  `library`, `default`, `fields` (`Color`/`Quaternion`/`Text`/`Array`, `unit:"rad"`, `read_only`,
  `opaque:true`). Derived/hidden/transient need `include_runtime:true`.
- `asset.list`: rescans registry; filters by `kind` (plugin types use extension, e.g. `particle`);
  returns `used_by`, `owner`, `prefab`, `broken`, `duplicates`, `missing`.
- `asset.import` / `asset.import_status`: imports a source from anywhere on disk into `folder` of
  the project's assets as native files, the programs of its materials into `shaders/` (blocks
  other asset writes while running). Importing again writes over the files it wrote, keeping
  their ids and what was changed in its documents. `image` overrides channel use (`color`,
  `data`, `normal`, `normal_green_down`).
- `asset.detach` (undo): clears `owner` on an import part. `asset.create` (`folder`/`scene` direct
  to disk; others undo steps). `asset.delete` (no undo, sends to trash with owned parts; rejects
  open scenes and engine/plugin assets). `asset.move` (`copy:true`
  clones with fresh ids; no undo). `asset.users` lists dependent files.
- Sound: `audio.status` (`mixer:false` headless; meters, solos and filters per bus),
  `audio.play`/`stop` (`loop`, set `parameters`), `audio.snapshot` (blend to a snapshot outside
  Play), `sound_set.inspect`/`set`
  (undo; bad `.sound` or inverted range -> `-32602`).
- Game data (`records.*`, `api_records.odin`, undo steps): `records.types`, `records.create` (type
  declaration or `rows_of`), `records.column.add`/`set`/`remove`, `records.inspect` (53-bit numeric
  `id`), `records.set`/`add`/`remove`/`move` (dotted paths patch leaf fields; `core.Record` accepts
  `{table,row}`, `row`, or `table/row`; `core.Text` takes `{key}` with `texts.set`/`texts.missing`),
  and RFC 4180 CSV `records.import`/`export`.
- Every asset edit flushes to disk at step end: use Kai by default (`mirai session start --sandbox`
  or `mirai kai sandbox`, never publishing unless asked;
  [AGENTS.md](../../../../AGENTS.md#verification)).

## Graphics and settings

- `graphics.status` (`read_only`): active graphics options/choices; `rendered` and `shown` (device
  pixels the window's views draw at and span) and `scaler` (`TAA`, a plugin's label, or empty when
  off stretches the image). Asked against effective, each with the cause when they differ:
  `antialiasing`/`scaler`/`antialiasing_note`, `ray_tracing`/`ray_tracing_active`/
  `ray_tracing_note` (also why Auto took software) and `frame_generation`/`generated`/
  `frame_generation_note` (frame limit, VSync refresh, antialiasing or no window).
- `settings.get` / `settings.set {layer, settings, graphics_preset}`: `layer` is `"project"`
  (default) or `"engine"` (`machine` sections only; project overrides win). Applies immediately and
  persists diffs; unknown section/field, bad `Input_Settings` action/binding, or out-of-range value
  -> `-32602` atomically.
- `preferences.get` / `preferences.set`: editor preferences by area (`--headless` without
  `--preferences` is in-memory only; invalid key/range -> `-32602`).
- `vfx` plugin (`particle.*`, undo steps): `particle.inspect`/`set` (new path fails if exists;
  `parameters` typed against Vfx program; bad type/range -> `-32602`), `particle.programs`,
  `particle.instance.inspect` (one call: waits the frames its GPU readback takes; `layer`; `why`
  names the first broken link or the drawing pass; `space`, positions in the world; `gpu`
  & `not_finite`), `set` (up to 16
  overrides), `revert`/`apply`, `control` (`Start`/`Stop` Play-only; `Restart`/`Pause`/`Resume`/
  `Burst`), `particle.pool.inspect`.
- Materials (`material.*`, undo steps): `material.inspect` (includes `imported` and `overrides` on
  imported mats), `material.set` (new `path` fails if exists; edits `values`, program
  `parameters`/`textures`, `overlays`), `material.instance.*` (per-entity `Material_Values` per
  `slot`; `apply` writes to `.mat` in one undo step), `material.revert` (restores imported fields;
  non-imported or bad path -> `-32602`).

## Input

`input.get` (`read_only`): declared project actions, effective `Input_Settings` entries, `changed`
list, and tap/hold durations. Write overrides via `settings.set` on `Input_Settings.actions`
([actions](../../mirai-gameplay/references/control.md#actions)).

## Material programs

Serves all domains (Surface, PostProcess, Vfx, UI, Sky) by `program` name/path or `material`:
- `material.program.check`: compiles target stages without publishing and validates
  [rules](../../mirai-rendering/references/shaders.md#check-of-a-program).
- `material.program.create`: writes `shaders/<lower>.slang`, validates `//! mirai <kind> <name>`
  (rejects collisions, non-identifiers, `pbr` -> `-32602`), then checks/writes/publishes.
- `material.program.edit`: checks first (errors -> `-32602` with diagnostics in `data`, no write),
  writes `.slang` as undo step, publishes previews -> active -> idle stages (supersedes prior
  publish; cannot change name/domain).
- `material.program.inspect` (`read_only` derived graph); `material.preview.capture` (sphere pixels
  only, NaN rendered magenta and counted in `nan_count`).

## Collaboration

[Collaboration](../../mirai-editor/references/collaboration.md): `collab.status` reports `peers`
(`playing`, `serving`, `reader`), `sessions` of the open repository others host, `host_revision`,
`role_in_repo`, `kept` (the change a guest's own edits stayed in), `nat_probe_ok`, `fetching`
incoming changed files, and `offers`/`updates`. `collab.host` and `collab.join` (`host`: a name,
name@device or hex digits of its key) return immediately.

## Project panels

`panels/<id>.mirai` ([panels](../../mirai-editor/references/panels.md#project-panels)):
- `panel.save` validates every component/setting/field/`where` target before writing (missing
  entity with existing component is allowed).
- `panel.open`/`close` do not write files; `panel.apply` writes scene fields in one undo step and
  settings to their layer (rejects Play).

## AI

`ai.*` and `finish`: [AI tasks](../../mirai-editor/references/ai-tasks.md#api-methods).
