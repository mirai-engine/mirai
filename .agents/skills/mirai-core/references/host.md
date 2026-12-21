# `host`: the application

`host` (layer 4) owns the application (`^host.App`) and runs generated loops via
`core.World_Info`. It imports `core`, `asset`, `audio`, `platform`, `project`, `render`, `rhi`,
`ui`, `std/*`, and never imports `engine/*` or `editor`. Steps receive only the parts they need
([parameters](generator.md#parameters)).

## The application

`app_create(App_Desc)` initializes in order only what is requested: platform (SDL3), `std/jobs`
(`threads = jobs.THREADS_AUTO`), GPU device + renderer, mixer (`audio`: `None`/`Device`/
`Memory`), assets, and project `Shared`. Modes: window, GPU-only offscreen, or no-GPU (tests,
servers). On failure it returns the `App_Error` and its cause (temporary allocator), which
`mirai edit`/`play` print to stderr and `mirai session start` shows from the session log.

- **Config:** `fixed_dt > 0` runs unpaced deterministic frames; `max_ticks_per_frame` (0 -> 8);
  `core.Simulation_Settings.tick_rate` is captured per created world; `root`, `engine_root`
  (empty in shipped builds), `options` (`project.user_folder` in player, empty in editor),
  `assets_root`, `shaders_root`, `gpu_validation`, `asset_mounts`.
- **Platform lifetime:** when `App_Desc.platform_slot` points to a caller-owned slot, the first
  `app_create` fills it using the caller's allocator. Later applications in the same window mode
  borrow that platform. Destroy each application before opening another, then call
  `platform.destroy` on the slot's value, including after a failed open. With no slot, the
  application creates and destroys its own platform.
- **Plugins:** active plugins' assets are mounted under `plugins/<name>`.
- **Clocks & control:** `app.seconds` sums frame `dt` (render clock outside Play); `app_seconds`
  is real wall clock (network). `app_exit(app, code)` ends player at frame end (first caller
  wins, [open and close](../../mirai-networking/references/multiplayer.md#opening-and-closing));
  `script_hold` pauses `--input` scripts; `app_real_time(app)` switches headless fixed-step runs
  to real-time pacing.
- **Worlds:** multiple worlds share `Shared` with independent
  [`core.Time`](core.md#core-storages). `app_world_create` allocates an initialized world +
  `core.World_Id` + `life="world_host"` attachments (`nil` on OOM); `app_world_free` runs `release`
  phase, detaches `life="world_host"`, and frees. Helpers: `app_world_id`, `app_world_of`,
  `app_world_count`, `app_world_storage`, `app_world_ref`, `app_editor_create`/`free`.
- **Atomic replace:** `app_world_replace(app, dst, src, marks) -> bool` copies into
  `app.scratch` and swaps with `dst` without allocating (`transient` stays in `dst`; `false` on
  OOM leaves `dst` intact; `app_world_scratch_free` releases scratch). With
  `core.world_copy_changed` `marks`, `core.world_restore` restores only delta—flat unchanged-
  layout tables update changed rows in place; layout-changed/pointer tables and written storages
  copy and swap whole.
- **Input & capture:** `app_input_add`; `app_capture`/`app_capture_pixels`; async PNG via
  `app_png_write_start`/`poll`/`wait`; offscreen `app_capture_world`/`app_world_draw`
  ([rendering](../../mirai-rendering/references/views.md#frame-and-views)). User folder holds
  saves and, in a shipped game, the pipeline cache
  ([project](../../mirai-projects/references/projects.md#the-project-package)).

```odin
app, err, cause := host.app_create({
    info = &info, fixed_dt = 1.0 / 60.0, root = project_dir,
})
assert(err == .None, cause)
defer host.app_destroy(app)
world := host.app_world_create(app)
defer host.app_world_free(app, world)
if host.app_frame_begin(app) {
    host.app_game_frame(app, world)
    host.app_frame_end(app)
}
```

### GPU that stops working

On [device loss](../../mirai-rendering/references/rhi.md#device-loss), frames keep ticking
without GPU calls. `app_gpu_failure` formats the cause (including recently reloaded shaders
within `GPU_FAILURE_SHADER_FRAMES`), logs once, and reports problem `gpu.failure` on the
player's world:

- Player prints and exits `PLAYER_GPU_LOST`. Editor restarts with documents and exits if it
  recurs immediately ([editor](../../mirai-editor/references/editor.md#gpu-that-stops-working)).
- Device, renderer and GPU resources are never rebuilt in-process.

## The frame

```text
app_frame_begin   platform events, resize, asset/shader watch, releases, content/font adopt
app_game_frame    game loop for one world: input, fixed ticks, frame, late, ui, render
app_editor_frame  editor loop for one world and its Editor
app_frame_end     mixer, drawing, pacing
```

`app_frame` runs begin/game/end for `app.world`. Steps run sequentially per phase in
[generator order](generator.md#order); heavy steps fan out with `std/jobs` (`jobs.OWNER`).

- **Allocations:** `app.allocator` counts what it gives (`Allocation_Counter`, an atomic add per
  allocation and resize, on any thread) and is the `context.allocator` of the frames of the
  player and the editor; `App_Stats.allocations` and `allocated_bytes` say what it gave from
  `app_frame_begin` to `app_frame_end`, the temporary allocator aside. A stable frame gives none.

- **Game loop:** accumulates `dt * (1 + Frame_Time.dilation) * Clock` (0 if paused), capped at
  `max_ticks_per_frame` (overflow counted in `ticks_dropped`), requires `core.Time` and
  `core.Frame_Time`. `ticks_steady` smooths jitter within half a tick (`Frame_Time.lag` keeps
  `alpha` smooth). An explicit step runs one tick without dilation and presents its end
  (`alpha = 1`), also on replay. UI-only redraws keep the sample. Runs `Input` once, `Fixed` per
  tick (`core.time_advance`; transient input edges/deltas clear between ticks), then `Frame`,
  `Late`, `Ui`, `Render`. `app_tick_replay` replays `Fixed` (rollback) without touching
  `Frame_Time` and sets `Problems.resimulating`.
- **Input filtering:** `Frame_Input` fills even on 0-tick frames. `game_input_blocked` and
  `game_input_excluded` apply to both `Input` and `Frame_Input`; `app_input_add` delivers once
  to next frame and once to next tick. In a player window `player_mouse_begin` releases the
  relative mouse on desktop interruptions. `app_mouse_capture` waits for a fresh click or
  the release shortcut. `App_Cursor.discard_mouse` keeps that click and movement out of game
  UI, frames and ticks while leaving the keyboard and controllers available.
- With asynchronous pipelines, local play waits for a draw with the requested material programs,
  pipelines and arriving meshes and textures in place. Finer texture levels may keep streaming.
  In a standalone run the fixed clock stops during this wait, apart from the
  [player's opening step](#the-player). UI and frame work continue.
  Libraries may only raise `Frame_Input.preparing` while finishing setup for the first tick.
  The host alone clears it before each frame and writes the device state.
  Explicit steps and network clocks keep advancing. Replays take their recorded tick counts.
  `Frame_Input.view_ready` belongs to the world on screen.
  `app_scene_replaced` resets it after a root swap. Section changes and rollback leave it alone.
  `Input.awaiting_view` travels with recorded input. A waiting frame with no tick drops its
  gameplay edges and deltas so they cannot reach a later tick. The visible UI sees the frame.
- **Editor loop:** runs all phases once with `dt = 0`, `Time.playing = false`, `alpha = 1` (Play
  worlds keep game `Time`/`Frame_Time`/`Fixed`).
- **Frame extras & views:** `^host.Frame_Extras` (`extras_*`: layers, world panels, debug lines,
  visual instances, offscreen UI/particle textures, texture views, depth probes,
  [offscreen UI](../../mirai-rendering/references/ui.md#offscreen-ui)) lasts one frame with
  fixed capacity (`dropped`). `host` reads camera/time from `core.View`/`Time`/`Frame_Time`.
  Also: `app.inspection` ([modes](../../mirai-rendering/references/settings.md#inspection-modes)),
  `app_views_set`, `app_player_rect` (`app.player_tiles`), `app.scene` viewport sub-rect.
- **Profiling (`profile.odin`):** `profile_start(app, frames, memory)` captures main/worker
  zones, renderer stats, and per-pass GPU timestamps (completed `rhi.MAX_FRAMES_IN_FLIGHT`
  submissions later). On stop it collects outstanding submissions without drawing extra frames.
  Frame roots survive overflow. `lost` counts CPU zones and `lost_passes` counts GPU details.
  `profile_origin` names the submitting step and activity of a zone. Each allocation belongs to
  its innermost zone on that thread. In a main-thread step, use `host.profile_part(app, name)`
  with a literal name for a batch of work, then `base.profile_end(zone)`. It inherits the step
  and activity, including in nested scopes. Keep worker jobs on their own rings. Live readers call
  `profile_request` each frame. Optional `memory` samples `core.world_memory` (container
  capacities, not string bytes or non-storage allocs), `base.process_memory`, and device
  memory ([`profile.*`](../../mirai-agent-api/references/methods.md#profiling)).
- **Load profiling (`load_profile.odin`):** always-on last load per kind (`load_open`,
  `load_ready`, `load_report`, `Load_Tally`, `LOAD_NO_ZONE`). Resident after first drawn frame
  with no asset/pipeline/anim/library work busy (+1 game tick if game loop ran). Player logs
  `Startup` and loads to stderr. Local control is timed separately from residency. A drawn
  game tick needs a focused drive and a body whose collision and local sections are ready.
  The player reports this once even if an intro held input beyond residency.

## The player

`player_run(info, project_folder, engine_root, args) -> code` is the `main` of shipped games and
`host.launch` (`mirai-player`). Applies `engine_root` settings layer under project settings
([settings](../../mirai-projects/references/projects.md#project-settings)) and opens window from
`project.mirai` (bad icon warns on stderr and continues).

In a window or on a shared surface, a player draws its opening view under the loading screen.
The launch request holds `Frame_Input.preparing` until the world swap. Once the scene, opening
sections and collision are prepared, an unpaused standalone game takes one fixed step with
local input still held. This lets cameras, physics volumes and other runtime providers request
their passes while the static scene's pipelines compile. The screen takes input until a complete
draw includes those requests. For streamed meshes, the player also waits for page requests
from that draw and any finer detail it reveals. A full pool that cannot grow or a limit of
`CAPTURE_LIGHT_MAX` additional draws ends this wait. A paused menu needs no step. Network clocks
keep their own pace. Later views never reopen the loading screen. Offscreen scripts keep their
normal fixed steps.

### Arguments

Defined in `PLAYER_USAGE_TEXT` (`host/player.odin`). Extra semantics:

- `--scene` accepts asset-relative path or absolute `.scene` path
  ([networked play](../../mirai-editor/references/editor.md#networked-play)).
- `--input` frames count after `app.script_hold` clears. A real-time headless client plays one
  script frame per fixed tick, including every tick of a catch-up frame.
  `--surface` implies `--attached`.
- `--players` sets 1 to 4 local seats. Standalone play, including scripted runs, defaults to one.
  Hosts with a window or shared surface also default to one. Headless servers default to none
  and a dedicated server never accepts `--players`.
- `--validation` prints last API error to stderr and exits `PLAYER_VALIDATION` (6).
- `--dedicated`: headless server—no window, renderer, mixer, `ui` or `render` phases
  ([rules](generator.md#dedicated-server)); forwarded to `multiplayer` plugin (usage error
  without it; incompatible with visual/local-player flags).

```sh
mirai-player --project demo --scene scenes/main.scene --frames 60 \
  --capture bin/frame.png --validation
```

### Plugin arguments

Unrecognized flags stay in `host.Launch`. Libraries claim them with `launch_flag`/`launch_value`;
any untaken flag after frame 1 prints usage and exits `PLAYER_USAGE` (2). Network flags live in
`multiplayer`
([open and close](../../mirai-networking/references/multiplayer.md#opening-and-closing)).

```odin
if idx, ok := host.launch_flag(&app.launch, "--port"); ok {
    if val, has_val := host.launch_value(&app.launch, idx); has_val {
        port_arg = val
    }
}
```

### Image in another process

`--surface` (`host/player_surface.odin`) renders into a shared texture ring for the parent
process (editor), reads input from stdin, mutes audio when unfocused, and exits on stdin EOF.
An attached window with `--gamepad-stdin` takes only its controller from that pipe. Both inject
the editor's controller samples from launch into local slot 0, including
UI. A full 64 KiB input buffer pauses the pipe reader until the next frame drains commands.
Ordinary windowed players read controllers from SDL.

### Exit and window

- Exit codes: `PLAYER_*` (`host/player.odin`); code 5 is reserved for library `app_exit`
  (`multiplayer.PLAYER_NET`).
- Windowed runs pace with vsync (`App.game_window` overridden by `Display_Settings`,
  [render](../../mirai-gameplay/references/libraries.md#render)); headless runs fixed steps
  until `app_real_time`.

## Project libraries

`host/library.odin` loads project dynamic libraries exporting `mirai_project_info`:

- `project_library_load(path, allocator)` copies to `<name>-live-<pid>-<random>` so
  rebuilds never lock the output. Dead PID copies are cleaned at load. `project_library_unload` is
  only safe once no `World_Info` pointers remain in use (editor keeps old libs until exit,
  [reload](../../mirai-editor/references/editor.md#build-and-reload)).
- `World`/`Shared`/`Editor` reserve `WORLD_RESERVE` virtual space; `app_worlds_migrate(app, m,
  editor)` migrates in place without moving addresses (fails atomically if reserve exceeded,
  [migration](core.md#world-reflection)).
- `host.launch`/`editor.launch` load `.mirai/editor` (exit 2 on fail) with absolute `--project`;
  player instantiates only game `World` (editor packages contribute nothing to game).

## Loaded assets

`Assets` (`^host.Assets`, `host/assets.odin`) loads by `base.Asset_Id` (0 = none) between
frames; tables reserve `Assets_Desc.capacity` (default 1M) virtual space so steady frames never
allocate.

- **Lookups:** `assets_mesh`/`assets_shape` (`ASSETS_MESH_NONE` without renderer),
  `assets_texture`, `assets_material`/`assets_material_row`, `assets_scene`, `assets_file` (any
  Fourcc, checks memory overlay then disk,
  [registry](../../mirai-assets/references/formats.md#registry),
  [container](../../mirai-assets/references/formats.md#container)).
- **Runtime textures & geometry:** `assets_texture_generate`/`release` (not unloaded/reloaded;
  release bumps `revision`; `writable` makes a
  [dynamic texture](../../mirai-rendering/references/scene.md#dynamic-textures) whose rows
  `extras_texture_write` writes in a frame), `assets_geometry` (level 0 cluster-decoded, no UV1),
  `assets_collision`, `assets_mesh_collides`, `App.collision_cache`
  ([pieces](../../mirai-assets/references/kinds.md#mesh)).
- **Job prep & budget (`assets_loading.odin`):** `assets_source`/`assets_source_open` +
  `assets_prepare` (incl. `render.mesh_ahead_make`, `assets_mesh_rigged`,
  `assets_limits(tail=true)`) + `assets_take` (no-op if loaded/changed). Active loads share
  `LOAD_FRAME_SECONDS` and `LOAD_FRAME_BYTES` (`assets_load_share`/`alone`/`whole` with
  `LOAD_WHOLE_FRAME_SECONDS`, `load_under_way`). A reserved first asset takes its turn even
  during an urgent load. A section gives back priority when the source leaves and releases its
  reservation on cancellation, before background reads finish. With `over_frames=true`,
  oversized textures (above `TEXTURE_TAIL`) and **all** prepared meshes use the upload queue.
  A mesh that fits its turn can draw in the frame that takes it. Keep its source through the copy
  ([residency](../../mirai-rendering/references/materials.md#residency-by-sampling), [several
  frames](../../mirai-rendering/references/scene.md#geometry-over-several-frames),
  `app_assets_uploading`); far meshes publish whole via `assets_mesh_publish` +
  `assets_render_geometry_rays`.
- **Arrival streaming (`assets_streaming.odin`):** with jobs + renderer (`Assets.arrive`),
  materials/meshes stream in background (`ASSET_ARRIVALS`, `assets_arrivals_settle`,
  `assets_mesh_shown`, `app_assets_arriving`) without blocking a frame; while a load is under
  way they have the whole frame (`assets_load_follow`). The renderer charges mesh copies to its
  shared upload budget. An arrival waiting for upload room lets the next go. Resume at the first
  ready arrival or level the budget missed. Direct `assets_texture`/`assets_mesh` loads whole.
  The reader joins BC planes for chains starting at or below `TEXTURE_TAIL` so their first
  upload can share staging with other textures.
- **Job release (`assets_release.odin`):** `app_assets_take`/`release`/`release_file`/
  `app_release` free prepared data in background (`app_assets_releases_step` in
  `app_frame_begin`). Reserve ownership before lending any source to the renderer. Keep it
  until the upload completes or the matching request is cancelled.
- **Mutation & mounts:** `app_asset_changed`, `assets_material_set`, `assets_reload` (keeps old
  on error), `assets_scan`/`assets_refresh`, `assets_mount`/`assets_unmount` (guest mounts,
  unwatched, never shadow shipped ids).
- **Derived material rows:** `assets_material_derive`/`values`/`overlays`/`postprocess` share
  equal rows; `assets_appearance_begin`/`end` GC unused rows; `assets_commit` uploads dirty rows
  (or whole table past `ASSETS_ROWS_DIRTY` / program / texture / unload change); base material
  edits with derived users advance `structure`.

### Generated meshes

`assets_mesh_generate(a, geom.Mesh, slots, uv1s, options)` registers an immutable runtime mesh
id (never reused; input buffers freeable on return):

- Builds the finest level of each chain and an empty end via `asset.mesh_chains_make`; jobs can
  prebuild `Mesh_Render_Geometry` via `assets_render_geometry_make`.
- CPU copies are opt-in (`collision`, `collision_mesh`, `disabled_edges`, `heightfield` matching
  [physics heightfield](../../mirai-physics/references/physics.md#geometry), `hull_points`/
  `hull_sizes` via `assets_collision_hulls`
  ([colliders](../../mirai-physics/references/engine.md#collider-fields))). Query with
  `assets_mesh_generated`, `assets_heightfield`, `assets_mesh_disabled_edges`.
- `assets_heightfield_generate` copies just the collision samples and cell data, with no
  renderer handle. Its bounds include the field origin and scale. Free it with
  `assets_mesh_release` when the last collider lets it go.
- `assets_collision_generate` copies just triangles (and their disabled edges) for a `Mesh`
  collider, with no renderer handle either (`assets_mesh_collision_only`); hostile counts,
  indices and positions are refused.
- `assets_mesh_regenerate`/`assets_texture_regenerate` give a generated id new content in place
  (same checks as generating; refused leaves it whole; `structure` advances, a texture refreshes
  the material rows); `engine/render.Procedural` keys them by name for game code.
- `assets_mesh_publish`/`assets_mesh_republish` register (or replace in place) geometry already
  encoded (far meshes, `.mesh` files of the procedural cache) with its slot materials; no
  collision.
- **Generated materials:** `assets_material_generate(a, info, parameters)` makes a material id
  and row from `asset.Material_Info` and program parameters (checked by
  `asset.material_problem`; no overlays); `assets_material_regenerate` keeps id and row
  (`assets_material_set` path); `assets_material_release` frees the row and compacts
  parameters. Generated meshes, textures and materials are never collected or reloaded.
- `assets_mesh_release` frees CPU/GPU ranges and advances `revision` and `structure` (call
  before frame sync). The `assets_structure_changes` log marks releases without collision data
  as `draw_only` so physics skips them even after the resource has left the index. RHI defers
  native destruction
  ([contract](../../mirai-rendering/references/rhi.md#rhi-contract)).

### Failures, unloading and watching

- **Failures:** recorded in `assets_errors(a)` with visible stand-ins (cube, magenta material,
  checkerboard); not retried until `assets_reload`. Without renderer, missing textures are
  ignored (dedicated servers cook without textures). Invalid binary data (including version
  errors) and failed loads of named meshes report a path or id and the cause. The first failed
  mesh takes priority. Active failures survive a full diagnostics buffer until reload or
  unload. The editor keeps running for repairs.
  The player exits with `PLAYER_SCENE` (3) before saving a capture or reporting frame timings.
  Assets still arriving do not count as failures.
- **Counters:** `revision` (reload/unload), `structure` (bounded per-asset history for instance
  resync; id-less refreshes all), `appearance` (derived row rounds).
- **Scope GC:** up to 16 `Assets_Scope`s; `world_asset_ids` (structs/arrays/slices/dynarrays,
  not pointers/maps) and `world_owned_asset_ids` (`owned` tag) feed `app_assets_mark` +
  `assets_collect` (rebuilt per world only when columns/storages change; jobs mark worlds with
  `app_assets_building`).
- **Watching & textures:** `assets_root` watched recursively (plugins/guest mounts unwatched;
  `Watch_Stats.untracked` falls back to full scan; `assets_cache` persists registry).
  Unsupported BC decodes to RGBA8/RGBA16F; array/cube sampled as 2D returns `Unsupported`
  (`assets_texture_image`); single-layer mip streaming runs via `app_textures_stream`.

## Content

`Content` (`app_content(app)`, `host/content.odin`) lazily loads `.ui`, `.anim`, `.sound`,
`.sound_set`, `.font`, `.prompts` (`.strings` lives in `host/texts.odin`). Each entry carries a
`generation` that bumps on reload.

- `content_sound_pick` selects from `.sound`/`.sound_set` (one sound, or every layer of a Layered
  set, with the entry of the set each is); `content_sound_set_info` gives a set's values for its
  curves. A sound's asset closes once the mixer has copied what it plays.
  `.ui` re-resolves images/programs on `Assets.revision`. `prompts_find` maps key/mouse to
  `Keyboard`.
- **Fonts:** `content_font` registers into `App.ui_font` (`app_ui_fonts_apply` before UI
  frames); never unloaded by `content_collect`. Missing font fails its `.ui` load.
- **Animations (`host/content_animation.odin`):** compressed via `asset.animation_compress`
  ([storage](../../mirai-std/references/anim-storage.md)) and cached under
  `App_Desc.animation_cache` (`project.ANIMATION_CACHE`), keyed by `.anim`, skeletons,
  `asset.VERSION`, `asset.ANIMATION_VERSION`, `anim.COMPRESS_VERSION` and config.
- With >= 2 workers, compression runs in a job. A running world adopts at `app_frame_begin`
  (`app_content_adopt`). During a reload the old generation stays playable. A pending first load
  returns `nil` + `content_animation_pending` and `content_animation_wait` can wait for it between
  frames. `content_animations_start` preloads data-referenced `.anim` dependencies. Before Play
  or a blocking scene load, `content_animations_pending` with `wait=true` takes those dependencies
  including recompressions ([scene](../../mirai-gameplay/references/libraries.md#scene),
  [play](../../mirai-editor/references/editor.md#play)); code-only ids load lazily and are not
  cooked.
- **Retargets (`host/content_retarget.odin`):** `content_animation_retarget(app,id,skeleton)` is
  the `.anim` played on a skeleton its clips were not made on: an animation entry under
  `asset.animation_retarget_id`, whose `id` stays the `.anim`'s. It loads like an `.anim`: the
  cooked file of that id (shipped game), else the cache, else a job (`asset.animation_retarget`
  then compression), pending until adopted. Bounded by `App_Desc.retarget_budget`, evicting those
  idle `CONTENT_RETARGET_IDLE` frames (`Content.frame`, advanced by `app_content_adopt`); failures
  carry `Content_Retarget_Fault` and never fall back to the `.anim`; `content_refresh` remakes one
  whose `content_retarget_stamp` changed.
- Replay consistency: `Frame_Record.content` pins `Content.generations` for `app_game_frame`
  `replay` and `app_tick_replay`; `content_reloaded_after` flags post-load reloads.

## Shaders at run time

Engine shaders ship in the binary; project Slang generations (`<project>/.mirai/shaders`)
compile on a background thread and swap atomically between frames
([loading in host](../../mirai-rendering/references/shaders.md#loading-in-host)). Mismatched
engine shaders stay `Stale`; failed reloads keep the running generation.

## Bridge with `ui`

- `ui_frame_split` emits screen layers, world panels, and `offscreen` `render.Ui_Texture_Draw`
  (`app_ui_texture_capture` renders/reads one standalone).
- `ui_input_camera` builds UI rays (clamped to split-screen rect; `app_views_set` caches per-
  view cameras in `App.local_cameras`).
- `app_ui_context_create` borrows the shared `App.ui_font` atlas; `app_ui_font_sync` uploads
  newly rasterized glyphs after each UI frame.

## Changing `host`

- Persistent state lives in `App`; asset loads, world creation and shader reloads are
  transactional between frames.
- Never import `engine/*` or `editor`; expose capabilities via `App` fields or `host` procs.
- `player_run` (generated `main`) and `mirai_project_info`/`core.World_Info` are binary/layout
  contracts—update generator and engine declarations together.
