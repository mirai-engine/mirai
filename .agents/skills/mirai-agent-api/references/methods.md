# Method behavior and gotchas

`mirai rpc describe <method|prefix>` gives parameters and results
([describe](api.md#mirai-rpc-describe)). This file holds only what a schema does not say: semantics,
waits, undo and refusals. Protocol and errors: [api.md](api.md).

Methods of a domain live in its skill:
[animation](../../mirai-animation/references/animation-api.md),
[collision](../../mirai-physics/references/engine.md#collision-categories-and-presets),
[cinematics](../../mirai-gameplay/references/cinematics.md#editor-and-api),
[ragdoll](../../mirai-plugins/references/ragdoll.md#setup-by-api),
[cloth](../../mirai-plugins/references/render-plugins.md#cloth),
[UI](../../mirai-plugins/references/ui-inspector.md#api),
[collaboration](../../mirai-editor/references/collaboration.md),
[AI tasks](../../mirai-editor/references/ai-tasks.md#api-methods).

## Server and execution

- **`engine.status`** takes no GPU turn and is compact unless `detail:true`. Each call restarts the
  interval of its loop `functions`. GPU counters lag 2 frames. In a stable frame
  `pipelines_compiled` and `allocations` are 0. `gpu_memory.host_memory` is GPU memory spilled to
  system RAM.
  - Wait for stand-ins with `--wait-until 'pending={"programs":0,"pipelines":0,"assets":0}'`.
  - `light_grid` is the CPU placement and `light_lists` the GPU's, two frames earlier. `walked`
    counts overflowed cells, not pixels.
- **`engine.diagnostics`**: read it after any failed capture, test or Play, before retrying. `since`
  (the previous `console.serial`) makes it incremental. To confirm a fix, advance and compare
  `problems[].last` with the serial saved. Opening a document or starting Play clears its problems.
  While `asset_errors` remain, scene and game captures fail.
- **`engine.step`** advances a manual session by a fixed `dt`; `seconds` first sets the clock the
  renderer draws by, so the same frames draw the same time. With `--no-gpu` it skips editor loop and
  rendering, but Play still runs game UI.
- `engine.shutdown` fails while a file dialog is open. `engine.gpu_lose` tests
  [recovery](../../mirai-editor/references/editor.md#gpu-that-stops-working).

## Editor and viewport

- `editor.section_*`, and terrain and PCG tools that need the edited world (`foliage.query` too),
  need the editor loop, so not `--no-gpu`. In Play `terrain.sample` reads the game world and works
  without a GPU.
- `editor.input` needs a manual session with GPU. Each event runs one frame and its held keys
  replace the previous ones. Cmd is `Left_Super`.
- `view.viewport` returns the image saved with a chat message; use `capture` for a fresh one.
- **`capture`** changes neither document nor history and waits for programs and textures, and
  with automatic frames up to 10 s for the terrain in view, also in Edit. Its `debug` overlays
  (`bounds`, `trajectory`, `skeleton`, `match`, `collision`, `contacts`, `joints`, `hitboxes`,
  `navigation`) also work in filmstrips (`every`, `count`, `follow`, `segments`).
  Without `path` it writes in `.mirai/captures/`.
- `render.inspect_entity` explains culling, LOD, textures and skinning. Its material slots report
  the rows the renderer uses, with instance values and tint before texture sampling. Without an
  instance, it reports loaded asset values. Find runtime entities with `scene.inspect`,
  `world:"Game"` and `include_runtime:true`.
- `editor.view_mode.*`: plugins declare their modes each frame, so run `engine.step` first in a
  fresh manual session. Play forces Lit.
- `camera.set` in Play overrides the game camera until it stops, the user pauses or `game:true`.

## Painting and shapes

They need the scene in front in Edit, and each is one undo step. `paint.stroke` and `paint.clear`
fail if they touch no vertex ([paint](../../mirai-plugins/references/plugins.md#paint));
`shapes.stamp` and `shapes.corner`, on a missing outline or crossing edges
([shapes](../../mirai-world/references/shapes.md#shapes-tool)).

## Profiling

`profile.*` and the [Profiler](../../mirai-editor/references/panels.md#layout) give one reading of a
capture. Frames count from 0. Summaries are compact; `details:true` gives everything.

- **Measuring well.** `advance:true` takes `measure.lock`, waits for `pending` and for the probe
  volume to stop gathering light, warms the clocks and records. `seconds` sets the clock the frames
  start at, so water, fog and moving lights repeat; a playing game goes by its ticks. `gpu_clock`
  (needs `nvidia-smi`) and `conditions.thermal` say when the clocks were low. With `advance:false`
  a manual editor is never comparable. Validation, VSync or a frame limit are refused unless
  `allow_limited:true`, which is not comparable either. Leave `memory:false` for times. An asset
  error disqualifies the capture.
- **Whole frames** (`frame_only:true`) time the GPU with one interval. On Metal, timing each pass
  gives up the overlap between them
  ([statistics](../../mirai-rendering/references/frame-graph.md#statistics)), so use this for the
  total and pass times to find where it goes.
- **Counts** (`details:true`) are deterministic. `commands` is what reached the GPU. `traffic` is
  analytic (each declared use, once, at the target's size) and leaves out private targets, the
  scene, overdraw and caches: compare it across commits and GPUs, never with hardware counters.
  `pressure` needs `MIRAI_PIPELINE_STATISTICS=1` on Vulkan.
- **Comparing** (`profile.save`, `profile.compare`). Both sides need the same scene, device, frame
  count, timing mode, memory tracking, sampling and thermal state; if not, `comparable:false` and
  verdict `Invalid`. Overlapping Metal encoders count only the time nothing hides, so passes sum to
  `gpu_ms`.
- **Memory.** `profile.gpu_memory` names buffers, textures and BLAS without advancing a frame;
  `baseline:"save"` and `"diff"` compare two moments.
- **Stacks** (`samples:true`; Windows and Linux x64,
  [sampling](../../mirai-platform/references/platform.md#sampling)). `profile.samples` gives
  functions by self and inclusive samples, also inside a `zone` or with a function's callers and
  callees; `profile.instructions`, the hot instructions of one. Stopping threads costs time, so
  compare sampled captures only with sampled ones. `clock` says if they count CPU time (Linux) or
  wall time (Windows). A capture from before a code reload is refused, because its addresses may
  name other code. Plugins and the game are named by module and offset unless the project has
  `build.debug`.
- **`profile.ignore`** leaves zones or functions out of the shares, shared with the Profiler. Frame
  times keep them.
- **`profile.export`** writes `Chrome` (Perfetto, Spall), `Folded` (flamegraphs) or `Dot` (call
  graph).
- **`profile.load`** measures a load: `control_frame` counts from 1 and 0 means it was not seen. A
  headless editor waits where a window draws without.
- **Benchmarks,** which ignore the machine's settings:
  - `mirai bench compare <project> --base <ref|checkout> [--size WxH]` alternates paired captures of
    both engines and exits 1 on a busy GPU or evidence that does not match. Reports go to `--out`.
    Repeat `--scene` or `--camera`, or give `--preset Medium,High`, to measure several cases in one
    opening. `--save-baseline <file>` keeps what the base measured and `--baseline <file>` replaces
    it: only the head is built, but unpaired, so confirm changes of a few percent with `--base`.
  - `mirai bench flight [project] <flight> [--limit MS]` runs `tests/flights/<flight>.mirai` at
    native resolution. `--timings-only` leaves memory out.
  - `mirai bench pipelines [project]` compares a cold and a warm pipeline cache.

## History

`history.undo` and `history.redo` act on the caller's steps only
([undo by author](../../mirai-editor/references/document.md#undo-by-author)). They fail with nothing
to undo or when a step of a linked prefab is blocked by later ones of others. With `--no-gpu`
plugins do not run to update what they derive, such as terrain revisions.

## Scene

- `scene.inspect` with `root` returns the tree that `scene.write` takes. `Transform`, `Name`, `Id`,
  `Parent`, `Hidden` and `Disabled` go at the top level, never in `components`. In Edit it counts
  only saved entities unless `include_runtime:true`.
- `scene.write` patches: `null` removes a component and `"delete":true` an entity (a prefab member
  is disabled instead). `replace:true` declares the whole subtree of `root`. Give `rotation_deg` or
  `rotation` (`[x,y,z,w]`), never both.
- `batch` runs up to 256 calls in order; `"$N.path"` takes a value from an earlier result and `"$$"`
  escapes. It stops at the first error. `transaction:true` makes the scene edits one atomic undo
  step, but files already written stay.
- `scene.raycast`, `scene.bounds` and `scene.ground` see only the document's `Mesh_Renderer`s, not
  physics or foliage. `scene.ground` fails if an entity of the list hangs from another.
- `scene.open` starts with an empty history and fails as a collaboration guest. `document.reload`
  discards the undo only if it loads. Switching scenes stops Play.

## Play

Play runs on a copy of the world ([Play](../../mirai-editor/references/editor.md#play)). A turn's
run is apart from the user's.

- `play.start` saves, compiles what changed (errors in `data.diagnostics`) and starts. Calling it
  again returns the same run unless the document changed. Leave a host's game with `play.stop`
  first.
- `play.step` sends real device input (`segments`), with `until` conditions and `trace`. Editor
  panels can move game controls in a session with GPU: use `press` with a node's name.
- **`play.audit`, `scene.audit` and `mirai play audit`**:
  - Any `Error` flag makes `passed` false: spilled VRAM, a frame over twice the budget,
    `core.report` problems, transforms that are not finite, missing programs, invalid assets, broken
    animations, a cursor hidden over UI, black or burnt frames, effects nobody sees. Warnings do
    not.
  - The totals count every finding; `flags` keeps the worst and `truncated` counts the rest.
  - It waits for other agents' GPU work, but memory held by other programs still lowers the budget:
    judge `render.vram_spilled` with the card to yourself.
  - `--preset` stays set on a borrowed game until changed.
- `play.scenario.run` omits the steps that pass unless `include_step_results`. A failure attaches
  `evidence`, with an image if `capture_on_fail:true`.
- **Audio.** To check a [cue](../../../../docs/game/testing/scenario-audio.md), match path and tick
  in `one_shots` with outcome `Played`, or a voice `Playing` with positive `effective_gain`. That
  `audio.status` answers proves nothing. `audio.snapshot` previews buses in Edit; without parameters
  it resets.
- **Network scenarios** take `latency_ms`, `jitter_ms` and `loss_percent` per client. Wait for a
  replicated seat before driving. `mirai play test . --packaged --clients 2 --ticks 120` checks the
  shipped server and game over UDP.
- `play.ui` gives `rect` in window points: draw a window frame after an offscreen capture before
  clicking there.
- `play.history` and `play.seek` need a run that is not networked, or the last one stopped. `verify`
  finds the first tick and field that do not repeat, without touching the current state.
- `scene.write {world:"Game"}` and `play.push` (into `core.Queue` storages) change the live game.
- `play.record` needs a GPU and ends paused. `save.load` replaces the world, so entity handles stop
  being valid; `save.delete` has no undo.

## Simulation

`play.start {simulate:true}` runs without player input
([contract](../../mirai-editor/references/editor.md#simulate)); it fails with Play active, inside a
turn or with `players` or `online`. `simulation.apply` writes the transforms into the document in
one undo step. `physics.settle` needs `Edit`.

## Prefabs

They act on the root of an instance. Errors:
[prefabs](../../mirai-editor/references/prefabs.md#errors).

## Components and assets

- `component.list` gives fields only when asked by `name` or `names`. `asset.list` rescans the
  registry and returns 64 unless `limit`.
- `ui.inspect` with `summary=true` gives a read-only tree of bindings, actions and widget inputs.
  Use `node=NAME` to narrow it, `ui.patch` to edit, or a full read before `ui.write`.
- `asset.import` blocks other asset writes meanwhile; reimporting keeps ids and edits.
- **Undo.** Edits of materials, particles, sound sets and records are steps. `asset.delete` (to the
  Trash) and `asset.move` have none, and every edit reaches the disk when its step ends: work in a
  sandbox.
- **Records.** `mirai records write` replaces all rows, keeping the ids of the names that match;
  `patch` updates existing ones. `records.set` can rename a row without changing its id.
  `records.import` commits the good rows of a CSV and reports the rest.
- `build.start` reloads in place when it can; `target:"shaders"` publishes programs. One build runs
  at a time. `project.set` rebuilds or restarts on a change of `plugins` or `build`.
- `settings.set` writes the project's layer, or the machine's with `"engine"`. `preferences.set` is
  not saved when headless without `--preferences`.
- `material.program.edit` validates before writing, with diagnostics in `data`, and cannot change a
  program's name or domain.

## Project panels

`panel.save` validates and writes `panels/<id>.mirai`
([example](../../mirai-editor/references/panels.md#project-panels)). `panel.apply` and
`panel.restore` are one undo step each.
