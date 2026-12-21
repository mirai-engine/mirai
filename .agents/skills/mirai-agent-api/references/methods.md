# Method behavior and gotchas

Live parameter and result schemas come from `mirai rpc describe <method|prefix>`
([describe](api.md#mirai-rpc-describe)). This reference records only cross-cutting semantics,
defaults, waits, undo rules and rejections that schemas alone do not explain. Protocol and error
envelopes live in [api.md](api.md).

Plugin-domain methods live in their owning skills:
[animation](../../mirai-animation/references/animation-api.md),
[collision](../../mirai-physics/references/engine.md#collision-categories-and-presets),
[cinematics](../../mirai-gameplay/references/cinematics.md#editor-and-api),
[ragdoll](../../mirai-plugins/references/ragdoll.md#setup-by-api),
[cloth](../../mirai-plugins/references/render-plugins.md#cloth),
[UI](../../mirai-plugins/references/ui-inspector.md#api),
[collaboration](../../mirai-editor/references/collaboration.md),
[AI tasks](../../mirai-editor/references/ai-tasks.md#api-methods).

## Server and execution

- `engine.status` and `engine.diagnostics` take no GPU turn. Each `engine.status` resets the
  interval for loop `functions` (session probes leave it intact).
  - **Compact default:** returns top 5 `gpu_timings` and top 5 `functions`; pass `detail:true` for
    full render counter breakdowns (`tested_kinds`, `visible_kinds`, `rastered_triangles`,
    `small_triangles`, `shadow_maps`, `counters`, `cull_dropped`), all GPU passes with per-pass
    `commands`, and up to 16 loop functions.
  - With `detail:true`, `light_grid` describes the current CPU placement. Multiply the three
    `size` dimensions for total cells. Compare `placements` across steps in the same scene to
    detect repeated placement. GPU `light_lists.cells` counts cells with lists or tree walks
    two frames earlier. `walked` counts overflow cells, not the number of affected pixels.
  - Always includes `gpu_memory` (`used_mb`, `budget_mb`, `host_memory` = GPU-local resources
    spilled to system RAM). Wait for stand-ins with
    `--wait-until 'pending={"programs":0,"pipelines":0,"assets":0}'`.
  - GPU counters and culling breakdowns lag 2 frames behind; `pipelines_compiled` and `allocations`
    should be 0 in a stable frame.
- `engine.diagnostics`: inspect after any failed capture, test or Play before retrying. Pass
  `since` (previous `console.serial`) for incremental output; compare `problems[].last` against a
  saved `serial` after advancing to verify a fix. Opening a document or starting Play clears its
  problems. Invalid binary assets and failed mesh loads appear in `asset_errors` with path or id
  and cause. Scene and game captures fail while those errors remain. Editor UI captures stay
  available for diagnosis.
- `engine.step` advances a manual session by fixed `dt`. With `--no-gpu` it skips the editor loop
  and rendering. Play still runs game UI. `seconds` >= 0 first sets the window clock the renderer
  draws by (also under a paused game), so the same frames from the same seconds draw the same time.
- `engine.shutdown`: stops Play and exits after replying; fails if a file dialog is open.
- `engine.gpu_lose`: triggers device loss on next submission to test
  [recovery](../../mirai-editor/references/editor.md#gpu-that-stops-working).

## Editor and viewport

- Unavailable methods fail with `-32001` (`data.fix` names the fix). `editor.select` is an undo
  step (`-32602` on unknown entity).
- `editor.section_edit` / `section_view` / `section_travel` require the editor loop and wait until
  streamed sections load (also in manual mode). `section_edit` and `section_preview` require Edit.
- Terrain and PCG tools that need the edited world's transforms, including `foliage.query`, require
  the editor loop. In Play, `terrain.sample` reads the game world and works with `--no-gpu`.
- `editor.input` requires a manual session with GPU. Each event runs one frame. Held keys/buttons
  replace the previous event; `mouse_position` and `mouse_delta` are mutually exclusive; macOS Cmd
  is `Left_Super`.
- `view.viewport` reads the snapshot saved with an editor chat message. Outside a turn, supply
  `request` (the snapshot folder under `.mirai/ai`). Use `capture` for a fresh image.
- `capture` (GPU required; no document/history change): waits until `pending` clears and textures
  finish streaming. `ui:true` captures full window chrome (forbids `width`, `height`, `of`).
  Offscreen `debug` overlays (`bounds`, `trajectory`, plus plugin overlays such as `skeleton`,
  `match`, `collision`, `contacts`, `joints`, `hitboxes`, `navigation`) work on single captures and
  filmstrips (`every`, `count`, `follow`, `segments`). Omitted `path` writes under
  `.mirai/captures/` and returns inline MCP PNG. Filmstrips (`count` or `segments`) reject
  `_wait_until` because they advance Play.
- `render.inspect_entity`: diagnoses culling, LOD, pending textures and skinning for authored and
  generated meshes (find runtime entities via `scene.inspect` with `world:"Game"`,
  `include_runtime:true`).
- `editor.view_mode.list`/`set`: plugins declare modes each frame (run `engine.step` first in a
  fresh manual session); Play forces Lit and suppresses overlays.
- `camera.set` (`idempotent`): overrides the game camera during Play until Play stops, the user
  pauses/resumes, or `game:true` restores it.

## Painting and shapes

Document viewport tools (Edit scene in front, one atomic undo step):
- `paint.stroke` / `paint.clear`: hitting zero vertices fails `-32602`
  ([paint](../../mirai-plugins/references/plugins.md#paint)).
- `shapes.stamp` / `shapes.corner`: fails `-32602` on missing outline or crossing edges
  ([shapes](../../mirai-world/references/shapes.md#shapes-tool)).

## Profiling

`profile.capture` / `profile.summary` / `profile.frames` / `profile.compare` share one reading per
capture with the [Profiler](../../mirai-editor/references/panels.md#layout) (0-based frame indices).

- Invalid binary assets and failed mesh loads block recording. A failure during recording adds
  an `Asset_Error` loss and disqualifies the capture from comparisons, including benchmarks.
- **Compact default:** `profile.capture` and `profile.summary` default to `top=8` zones/GPU passes,
  top 5 `allocation_sources`, and always include `gpu_memory` (with `host_memory`). Pass
  `details:true` for per-pass GPU `commands` and `pressure`, the frame's `commands` and
  `command_buffers`, `traffic` and uncapped `allocation_sources`.
- **Deterministic counts (`details:true`):** `commands` counts what reached the GPU
  (`rhi.Pass_Commands`; Metal opens one more encoder per timed pass). `pressure` is the worst
  pipeline of a pass: `registers` per thread on Vulkan when the editor runs with
  `MIRAI_PIPELINE_STATISTICS=1` (`VK_KHR_pipeline_executable_properties`), `threads` =
  `maxTotalThreadsPerThreadgroup` of Metal compute pipelines (under 1024 when registers limit it);
  the folded instructions of `mirai shaders` stay the cross-backend number. `traffic` is
  analytic: each declared use of the passes of the last frame's views (`stage_contract`, custom
  `uses`) read or written once whole at the target's size, format and mips. It leaves out a
  stage's private targets (visibility, direct, contact, glass, post), the scene (vertices,
  materials, BVH, shadow maps, light lists), repeated reads, overdraw, caches, compression and
  stages that skip their work; compare it across commits and GPUs, not against hardware counters.
- **Heat:** `conditions.thermal` is the hottest macOS state seen at the start or end
  (`Unknown` elsewhere). Past `Nominal` a note says the clocks were lowered. In a paired
  comparison a missing reading matches `Unknown`. A different measured state rejects the pair.
- **Where a zone is:** a zone of a loop function gives `file` and `line` of that function in
  `profile.summary`, `profile.zone` and the `args` of the Chrome export (relative to the project
  root for the project's packages, else to the engine root); the Profiler shows them on hover and
  Tracy as the zone's source. Parts, jobs and loads give none yet.
- **`profile.gpu_memory`** reports buffers, textures and BLAS by name plus `host_memory` without
  advancing a frame. `baseline:"save"` replaces the session snapshot. `baseline:"diff"` compares
  GPU resource `bytes` and `host_bytes` with that snapshot. The CPU delta measures live tracked
  bytes when available. With `profile.capture` as the source it measures the change in allocated
  bytes per frame. The CPU diff is omitted if the sources differ or either is unavailable.
- **Measurement hygiene:** `advance:true` acquires `measure.lock` up to `wait`, waits for `pending`
  to clear, warms GPU clocks and records. `advance:false` in a manual editor is never comparable
  (`Cold` loss when inter-frame gaps exceed `PROFILE_SETTLE_GAP`). Validation, VSync or frame
  limits are refused unless `allow_limited:true` (`comparable:false`). Leave `memory:false` for
  timing comparisons.
- **Whole frames (`frame_only:true`):** that capture alone times the GPU with the one coarse
  `frame` interval (`rhi.timestamps_want(false)`), so Metal keeps the overlap that
  [pass times](../../mirai-rendering/references/frame-graph.md#statistics) give up. `gpu_ms`,
  percentiles, CPU zones, frame counts and late frames stay; per-pass times, `commands` and
  `pressure` do not, and a live Profiler panel shows whole frames meanwhile. The summary records
  `conditions.frame_only`. Comparisons require the same timing mode on both sides.
- **Comparisons (`profile.save` / `profile.compare`):** baselines live under
  `.mirai/profiles/baselines` (version 9). Losses or differences in scene, device, frame count,
  memory tracking, CPU stack sampling or whole-frame GPU timing give `comparable:false` and
  `verdict:"Invalid"`. Verdict checks mean, longest
  over-budget block, and p99/max above `budget_ms` (default 16.667 ms) with 3% duration tolerance.
  On Metal, overlapping encoders count only non-hidden busy GPU time so passes sum to `gpu_ms`;
  an encoder that starts while the previous frame still runs counts from that frame's end.
- **`profile.samples`:** `conditions.samples` records the request (off by default), independent
  of `frame_only`. A capture recorded with `samples:true` also samples the stacks of the
  threads with rings every ms (Windows and Linux x64;
  [sampling](../../mirai-platform/references/platform.md#sampling)). It answers the
  functions by self and inclusive samples and ms per frame, with file and line when the module has
  symbols, overall or for `zone` (samples inside it or a zone it holds) and `thread`. Stopping the
  threads costs time (`stopped_us` per sample says how much): compare sampled captures only with
  sampled ones. A capture begun before a reload of the code is refused: its addresses may name
  other code now. Each function has its `module`, and its `file` and `line` are where it begins;
  `threads` gives the samples of each thread, whose number `thread` takes besides main and workers;
  `clock` says whether they count CPU time (Linux) or wall time (Windows).
  With `function`, its `callers` and `callees` too: each stack with it counts once for the
  function right outside it and once for the one right inside it. `profile.export format:"Dot"
  function:` draws the call graph of the functions of the stacks with it (the 48 in the most
  stacks), instead of the zones; the Profiler shows the first callers and callees above the
  instructions of a function opened in Functions.
- **`profile.instructions`:** for one `function` of `profile.samples`, its code decoded (`std/x86`)
  with the self samples that stopped at each instruction and its line; `top` keeps the hottest in
  the order of the code. A function the compiler split (a cold part moved away) comes in
  `pieces`, each instruction with its `piece` and `offset` in it. `outside` counts samples between
  instruction starts (none expected) or in code without unwind data. It refuses a capture begun
  before a reload of the code, as `profile.samples` does. `lines` sums its samples by line of the
  source.
- **Export:** `profile.export` writes a capture as `format:"Chrome"` (trace events for Perfetto,
  `chrome://tracing` or Spall), `"Folded"` (a line `thread;outer;...;zone ns` per call path of
  zones with its self time summed over the frames, for flamegraph.pl, inferno or speedscope; of a
  capture with `samples:true`, the sampled functions under each zone, the zone keeping the time
  its samples do not explain) or `"Dot"` (the call graph of every zone with calls and ms per
  frame, hue and width by share of the frame, dotted under 8%; draw it with `dot -Tsvg`), to `path`
  or `.mirai/profiles/profile-<id>.json` (`.folded`, `.dot`). Folded and Dot leave out
  what `profile.ignore` ignores (`left_out` counts it): what an ignored zone holds hangs from the
  zone around it, and the graph's frame loses its own time.
- **Zone graph:** `profile.zone` with `depth:N` (up to 8) lists the zones around and inside one
  that many levels; each child names its `parent`.
- **`profile.ignore`:** leaves zones and parts of the main thread out of the totals, shared with
  the Profiler's *Ignore in totals* (up to 16 names). `summary`, `zone` and `compare` drop their own
  time from `share`/`total_share` and their lists and echo them in `ignored`; frame times keep it.
  `clear:true` takes all back. A sampled function named there leaves `profile.samples`: its samples
  on top (`ignored_samples`) and its row; the Profiler's Functions does the same, and its rows take
  Copy, Filter and Ignore by right click, and a zone's menu narrows them to the samples inside it.
- **`profile.load`:** `control_frame` is 1-based from load start (`0` = unobserved); headless waits
  where windowed draws without. `variants:true` lists per-pipeline compilation timing and late
  frames.
- **CLI benchmarks** (both set `MIRAI_NO_MACHINE_SETTINGS=1` unless already set):
  - `mirai bench compare <project> --base <ref|checkout> [--size WxH]`: mirrors each engine's copy
    under `.mirai/bench/`, acquires `measure.lock`, alternates paired captures at exact rendered
    `--size` (default 1920x1080), samples memory outside timings, and exits 1 on busy GPU,
    incomplete coverage or mismatched evidence. Raw reports go to `--out` (`bench.md`/`bench.json`).
    Each sample must contain named GPU passes, even when it omits `conditions.frame_only`.
    A whole-frame interval or a conflicting mode makes the comparison invalid.
  - `mirai bench flight [project] <flight> [--limit MS]`: runs `tests/flights/<flight>.mirai` at
    Native resolution; use `--timings-only` to separate timing from memory sampling. Exits 1 past
    `--limit` or `rhi.WATCHDOG_EXIT_CODE` on GPU hang.
  - `mirai bench pipelines [project]`: verifies cold vs warm pipeline cache hits.

## History

`history.undo` and `history.redo` act only on the caller's steps
([undo by author](../../mirai-editor/references/document.md#undo-by-author)). Fails when nothing is
left to undo/redo or when a linked-prefab step is blocked by later steps from other authors.
Manual sessions run one frame before replying. With `--no-gpu`, editor plugins do not run to
update derived state such as terrain revisions.

## Scene

- `scene.inspect` (`read_only`): `root` returns a nested tree matching `scene.write` (omitting
  defaults and sections). Base fields (`Transform`, `Name`, `Id`, `Parent`, `Hidden`, `Disabled`)
  sit at top level, never inside `components` (writing them in `components` -> `-32602`). In Edit,
  counts/pages include saved IDs only unless `include_runtime:true`.
- `scene.write`: partial patch by default (`null` removes a component, `"delete":true` deletes an
  entity or disables a prefab member); `replace:true` declares the full subtree under `root`.
  Provide `rotation_deg` or quaternion `rotation` (`[x,y,z,w]`), never both.
- `author.read`: reads a scene/prefab with its workspace revision and supports scene filters
  (`root`, `entity`, `name`, `component`, `summary`).
- `batch`: 1..256 calls in order; `"$N"` / `"$N.path"` injects prior results (`"$$"` escapes `$`).
  Stops on first error. `transaction:true` merges scene edits into one atomic undo step (file
  writes remain).
- `document.reload`: discards current tab and undo history on successful reload from disk.
- `scene.open` opens with empty history and fails as a collaboration guest. With the editor loop
  enabled it settles `Spatial` sections so none remain `Loading`.
- `scene.raycast` / `scene.bounds` / `scene.ground`: query document `Mesh_Renderer` geometry only
  (no physics/foliage), including same-frame edits. `scene.ground` is one atomic undo step and fails
  if an entity descends from another in the list.
- `editor.document`: `Open`, `Activate`, `Close`, `Preview_Sun` (prefab only); switching scenes
  stops Play.

## Play

Play and Simulate run in-process on world copies
([Play](../../mirai-editor/references/editor.md#play)). An AI turn's run (`X-Mirai-Ai-Task`) is
isolated from the user's Play.

- `play.start`: flushes dirty edits, compiles changed project Odin (errors in `data.diagnostics`),
  and clones the world. Re-calling returns the same run unless the document changed. Leave a host's
  networked game with `play.stop` before starting a local game.
- `play.step`: advances through real device input (`segments`, `for` as ticks or `"1.5s"`, `until`
  conditions, `trace` with `every`, `drive`/`look_at`).
- With `--no-gpu`, the game UI uses the full surface. Editor bars and panels can shift controls
  in a GPU session. Use `press` by node name or read `play.ui` in the current session.
- `play.audit` / `scene.audit` & `mirai play audit [--ticks N] [--budget-ms MS] [--explore]
  [--copy] [--preset Medium]`:
  - The CLI sets `play.preset` on the run before exploring or auditing and checks the active
    preset afterward. A borrowed game keeps that quality until changed or stopped.
  - `total_errors`, `total_warnings` and `total_info` count every finding. The 64 slots in
    `flags` prioritize errors over warnings and warnings over info. `truncated` counts omitted
    findings. Any error makes `passed` false.
  - Summary includes `gpu_ms`, `gpu_used_mb`, `gpu_budget_mb`, `host_memory` and optional
    `camera_player_distance`.
  - `play.audit` draws and times frames: like `capture`, it waits for the GPU work of other
    agents' programs before it runs (`mirai locks` names the holder). Memory other open programs
    hold still lowers `gpu_budget_mb`, so judge `render.vram_spilled` with the card to itself.
  - `Error` flags fail `passed:false`: `render.vram_spilled` (`host_memory > 0`; `Warn` at
    `>= 90%` VRAM budget), `performance.frame_over_budget` when `max(frame_ms, gpu_ms) > 2 * budget`
    (`Warn` above `budget`), `core.report` problems, non-finite transforms, missing shader programs,
    invalid binary assets or failed mesh loads (`asset.invalid`), broken/missing animations
    (`animation.character_binding`), cursor hidden over clickable UI,
    crushed/clipped frames, adapting window exposure, unseen effects, and `animation.bone_snap`.
  - `interaction.invalid_reach` warns about nonpositive reach. A valid cone pickup needs no
    collider and does not emit `interaction.look_without_collider`.
  - Key `Warn` flags include `render.placeholder_mesh`, `render.shadow_lights_many`,
    `animation.rig_frozen`, `animation.static_clip_playing`,
    `material.blend_heavy`, `material.black_dielectric`, UI layout/overlap/clip/overflow/focus
    issues, and stuck player.
- `play.scenario.run`: defaults compact (`include_step_results:false` omits passing step results
  while always returning capture paths and full failing step results). Failed scenarios attach an
  `evidence` bundle (tick, problems, recent history events, state, and `capture_path` when
  `capture_on_fail:true`).
- Check [audio cues](../../../../docs/game/testing/scenario-audio.md) with
  `audio.status` (`mixer:true`) and a `play.audio` step after the trigger. Run
  `play.scenario.run include_step_results=true` or query during an existing Play after
  `play.audit`. Match the path and tick in `one_shots` with outcome `Played`, or check
  `voices` for `Playing` and positive `effective_gain`. A passing query alone proves no cue.
  `audio.snapshot snapshot=pause` previews configured buses in Edit only. Call it without
  parameters to reset. Headless GPU sessions use dummy output.
- Network scenarios take `latency_ms`, `jitter_ms` and `loss_percent` per client link.
  Wait for a replicated seat before driving. Inspect failed `evidence.peer` and
  `recent_events`. Use `mirai play test . --packaged --clients 2 --ticks 120` to check the
  shipped server and game over UDP.
- `play.ui`: `rect` is in window points for screens (draw a window frame after an offscreen capture
  before clicking those coordinates); `node=<name>` implies `detail:true`.
- `play.history` & `play.seek`: non-networked runs (or last stopped user Play). `trace`,
  `events:true` (`max_events`) and `verify` (first nondeterministic tick/field, ignoring
  `core.Seen`/`core.Shape`) leave current Play state intact. Events record entity count changes
  and the first tick and position of each consecutive run of problem reports. `play.seek`
  includes up to 16 events at the reached tick.
- `scene.write {world:"Game"}` (partial patch, hex handles, atomic rollback) and `play.push` (queues
  into `core.Queue` storages) mutate live Play state.
- `play.record` (GPU): fixed-fps PNG/EXR + float `audio.wav` + `manifest.json` + contact sheet;
  ends paused.
- `save.write` / `save.load`: require caller's Play (`save.load` replaces the world and invalidates
  entity handles); `save.delete` has no undo.

## Simulation

Runs the scene with editor camera and no player input
([contract](../../mirai-editor/references/editor.md#simulate)):
- `play.start {simulate:true}` fails if Play/Simulate is active, inside a turn, or with
  `players`/`online`. `play.step` rejects player input in Simulate.
- `simulation.apply` copies transforms back to the document in one undo step; `physics.settle`
  requires Edit and drops `Collider` entities in one undo step.

## Prefabs

Single-root `.prefab` assets; invalid id, non-prefab scene, missing override or non-instance entity
-> `-32602`, other failures -> `-32000` ([errors](../../mirai-editor/references/prefabs.md#errors)).
Instance operations target `root`; `prefab.apply {target:"Base"}` fails `-32602` on non-variants.

## Components and assets

- `component.list`: omits fields without `name`/`names` (up to 16); derived/hidden/transient need
  `include_runtime:true`.
- `asset.list`: rescans registry; default `limit=64`, filters by `kind`, `folder`, and `name`
  (case-insensitive `*` glob), sorted by `Path`, `Size` or `Used_By`.
- `asset.import` blocks concurrent asset writes while running; re-importing preserves asset ids and
  document edits.
- `mirai records write` replaces all rows, keeping IDs for matching names. `patch` updates fields
  of existing rows. With an open editor both use `author.apply`. For targeted edits, `records.set`
  can rename a row without changing its ID. `records.add`, `records.move` and `records.remove`
  insert, reorder or delete named rows without resending the table. `records.column.*` edits
  an existing schema.
  Each table change is one undo step. `records.import` reports rejected CSV rows and commits the
  accepted rows together. `records.export` writes an external file outside undo.
- Undo rules: `asset.detach`, `material.*`, `material.program.edit`, `particle.*` and
  `sound_set.set` are undo steps; `asset.delete` (trash, rejects open scenes and engine/plugin
  assets) and `asset.move` have no undo. All asset edits flush to disk at step end — use Kai
  sandboxes by default (`mirai session start --sandbox`).
- `build.start`: hot-reloads compatible project libraries in place keeping scene, Play, history and
  turns (`restarting:true` if migration requires restart); `target:"shaders"` publishes project
  shaders; one build/player job runs at a time.
- `project.get` lists selected and available plugins. Use `detail=true` to diagnose dependencies
  and automatic integrations, or `mirai rpc describe <plugin>` for an exact name.
- `project.set` validates atomically and returns `selected_plugins` in manifest order. Changing
  `plugins` or `build` rebuilds or restarts the editor.
- `settings.set` (`"project"` default or `"engine"` for `machine` sections) applies immediately and
  validates atomically (`-32602`). `preferences.set` is in-memory only when headless without
  `--preferences`.
- `material.program.edit` / `create`: validates before writing (diagnostics in `data`); cannot
  change program name or domain.

## Project panels

`panel.save` validates filters, entity IDs and JSON values before writing `panels/<id>.mirai`
([example](../../mirai-editor/references/panels.md#project-panels)). `panel.apply` and
`panel.restore` group scene changes into one undo step per call.
