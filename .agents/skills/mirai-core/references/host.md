# `host`: the application

`host` (layer 4) owns the application (`^host.App`) and runs the generated loops. It never imports
`engine/*` or `editor`. Steps receive only the parts they need
([parameters](generator.md#parameters)).

## The application

`app_create(App_Desc)` opens only what is asked: window, offscreen GPU or no GPU (tests, servers).
On failure it returns the error and its cause in the temporary allocator.

- `fixed_dt > 0` runs deterministic frames without pacing; `app_real_time` returns a headless run to
  real time. `app.seconds` sums frames, `app_seconds` is the wall clock (network).
- With `App_Desc.platform_slot`, later applications of the same window mode borrow the platform of
  the first. Destroy each application before opening the next, then the platform of the slot, also
  after a failed open.
- `app_exit(app,code)` ends the player at frame end and the first caller wins
  ([open and close](../../mirai-networking/references/multiplayer.md#opening-and-closing)).
- **Worlds** share `Shared` and have their own [`Time`](core.md#core-storages). `app_world_create`
  returns nil on OOM; `app_world_free` runs the `release` phase and drops the
  `life="world_host"` values of that world.
- **`app_world_replace`** copies into a scratch world and swaps, without allocating in the swap.
  Transient storages stay in the destination, and false leaves it intact. With the `marks` of
  `core.world_copy_changed`, `core.world_restore` brings back only what differs, in place where the
  layout allows it.
- **Prediction** uses `core.prediction_init`, `core.prediction_save` at a settled tick boundary,
  `host.app_prediction_restore` on that same world and `core.prediction_destroy` at shutdown.
  A failed save invalidates the slot. A failed restore leaves the live world intact. The client
  and scenario checker share this path. Use `core.prediction_restore_input` to replay one
  plain input storage from a saved tick. A history slot cannot run a loop.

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

On [device loss](../../mirai-rendering/references/rhi.md#device-loss) frames keep ticking without
GPU calls and `gpu.failure` names the cause, with the shaders reloaded just before. Nothing of the
GPU is rebuilt in the process: the player exits with `PLAYER_GPU_LOST` and the editor [restarts with
its documents](../../mirai-editor/references/editor.md#gpu-that-stops-working).

## The frame

```text
app_frame_begin   platform events, resize, asset and shader watch, releases, content adoption
app_game_frame    game loop of one world: input, fixed ticks, frame, late, ui, render
app_editor_frame  editor loop of one world and its Editor
app_frame_end     mixer, drawing, pacing
```

- **Allocations:** a stable frame gives none. `App_Stats.allocations` counts those of the frame on
  every thread, the temporary allocator aside.
- **Game loop:** accumulates `dt * (1 + Frame_Time.dilation) * Clock` up to `max_ticks_per_frame`;
  the rest counts in `ticks_dropped`. An explicit step runs one tick and presents its end.
  `app_tick_replay` replays `Fixed` without touching `Frame_Time`.
- **Input:** `Frame_Input` fills also on frames without ticks. Edges and deltas clear between ticks,
  so each reaches one tick. The click that captures the mouse never reaches the game.
- **First view:** play waits for a draw with every requested program, pipeline, mesh and texture in
  place; finer texture levels may still stream. A standalone clock stops meanwhile, apart from the
  [opening step](#the-player); explicit steps, network clocks and replays do not. A library may only
  raise `Frame_Input.preparing` while it finishes the setup of the first tick, and the host clears
  it. A frame that waits without a tick drops its gameplay edges, so they never reach a later tick.
- **Editor loop:** runs every phase once with `dt = 0`, `Time.playing = false` and `alpha = 1`.
- **`^host.Frame_Extras`** (`extras_*`: layers, panels, debug lines,
  [offscreen UI](../../mirai-rendering/references/ui.md#offscreen-ui)) lasts one frame, with fixed
  capacity.
- **Profiling:** GPU times arrive some submissions later. A step splits its own work with
  `host.profile_part(app,name)` (a literal name) and `base.profile_end`; the jobs of workers keep
  their own rings. Loads keep the last profile of each kind
  ([`profile.*`](../../mirai-agent-api/references/methods.md#profiling)).

### Before the first tick

`world_prepare(app,world)` readies a world: it runs the `fixed` steps marked
[`prepare`](generator.md#attributes) with a dt of zero and waits for their content
(`content_barrier`) until they ask for no more and none reports itself busy (`host.load_report`).
The first tick then finds the same content whether or not it was loaded before.

- `app_game_frame` calls it before the first tick of a scene that replaced the world
  (`app_scene_replaced`): in a player with or without a renderer, a `--dedicated` server and a run
  of the editor. Play also calls it on the document it copies.
- Mark `prepare` on a step that makes what the simulation stands on, as those of `physics` and
  `terrain`, or says where that is (`scene_simulation_sources`). It must do nothing else with a dt
  of zero, and nothing by `Time.tick`: how many passes run depends on what was loaded before.
- There may be no seat with a body yet, so `scene.Simulation_Sources` can be empty: bound what a
  pass builds without it, as `terrain` does with `collision_distance` (only what is under bodies).
- A dedicated server or a player without an asynchronous opening view loads the launch scene
  whole at the head of the first frame (`scene_launch`), before the network opens. Headless
  captures and scripts then start with the scene in place. After extraction, the synchronous
  player drains pending opening geometry and large BLAS batches before the first counted draw,
  without advancing script input or simulation for the extra submissions.

## The player

`player_run(info,project_folder,engine_root,args)` is the `main` of shipped games and of
`mirai-player`.

The opening view draws under the loading screen: once the scene, its opening sections and their
collision are ready, a standalone game takes one fixed step with the local input held, so that
cameras, volumes and other providers ask for their passes while pipelines compile. The screen leaves
after a complete draw including the generated meshes of the scene. The wait for background
builds and finer mesh pages is bounded. Later views never reopen it.

### Arguments

`PLAYER_USAGE_TEXT` (`host/player.odin`) lists them. Beyond it:

- `--input` frames count once `app.script_hold` clears; a headless client in real time plays one
  script frame per fixed tick.
- `--players` sets 1 to 4 local seats, one by default. A headless server defaults to none and a
  dedicated one refuses the flag.
- `--dedicated` has no window, renderer, mixer, `ui` or `render`
  ([rules](generator.md#dedicated-server)) and needs the `multiplayer` plugin.
- `--validation` exits with `PLAYER_VALIDATION` on an API error. The exit codes are the `PLAYER_*`
  constants; 5 belongs to libraries that call `app_exit`.

```sh
mirai-player --project demo --scene scenes/main.scene --frames 60 \
  --capture bin/frame.png --validation
```

### Plugin arguments

A library claims its flags with `host.launch_flag(&app.launch,"--port")` and
`host.launch_value(&app.launch,index)`. A flag nobody took after the first frame prints the usage
and exits. The flags of the network are of `multiplayer` ([open and
close](../../mirai-networking/references/multiplayer.md#opening-and-closing)).

### Image in another process

`--surface` draws into textures shared with the parent process (the editor), reads its input from
stdin, mutes without focus and exits when stdin closes. An attached window with `--gamepad-stdin`
takes only its controller from there.

## Project libraries

`project_library_load` loads a private copy of the library that exports `mirai_project_info`, so a
rebuild never finds it locked.

- Unload one only when nothing uses its `World_Info`: the editor keeps the old ones until it exits
  ([reload](../../mirai-editor/references/editor.md#build-and-reload)).
- Worlds live in reserved virtual memory: `app_worlds_migrate` migrates in place without moving
  addresses, or fails whole when the reserve is not enough.

## Loaded assets

`^host.Assets` loads by `base.Asset_Id` (0 is none) between frames; steady frames never allocate.

- **Preparing in jobs:** `assets_source` + `assets_prepare` in a job, then `assets_take` between
  frames. Active loads share a budget of time and bytes per frame; `over_frames=true` spreads big
  textures and every prepared mesh over an upload queue. Reserve the ownership of a source before
  lending it to the renderer and keep it until the upload completes or its request is cancelled
  ([several frames](../../mirai-rendering/references/scene.md#geometry-over-several-frames)).
- **Arrival streaming:** with jobs and a renderer, materials and meshes arrive in the background
  without blocking a frame. Direct `assets_texture` and `assets_mesh` load whole.
- **Release** prepared data with `app_assets_release` and its variants, which free it in the
  background.
- **Reloads** keep the old value on error. Guest mounts are not watched and never shadow the ids of
  the game.
- **Derived material rows** share equal values; between `assets_appearance_begin` and `_end` the
  unused ones are collected.

### Generated meshes

`assets_mesh_generate` registers a runtime mesh; its id is never reused and the input buffers can be
freed on return.

- CPU copies are opt-in: ask for collision, disabled edges, heightfield or hulls
  ([colliders](../../mirai-physics/references/engine.md#collider-fields)).
  `assets_heightfield_generate` and `assets_collision_generate` make data for collision only, with
  nothing to draw. `assets_mesh_publish` takes geometry already encoded, without collision.
- `assets_mesh_regenerate`, `assets_texture_regenerate` and `assets_material_regenerate` replace the
  content under the same id; a refused one leaves it whole. Game code uses
  `engine/render.Procedural`, which names them.
- Generated assets are neither collected nor reloaded: release them with their `_release`, before
  the sync of the frame. Material parameters go through `asset.material_problem`.

### Failures, unloading and watching

- A failed asset has a visible stand-in (cube, magenta material, checkerboard) and stays in
  `assets_errors` until it is reloaded or unloaded. The editor goes on; the player exits with
  `PLAYER_SCENE` before saving a capture or a frame time. An asset that is still arriving is not a
  failure. Without a renderer missing textures are ignored: dedicated servers cook without them.
- `revision` moves on reload and unload, `structure` on what an instance has to sync again, and
  `appearance` with derived rows. A log of `structure` marks releases without collision as
  `draw_only`, so physics skips them.
- `assets_collect` frees what no marked scope names. It finds the ids in structs, arrays and slices,
  not behind pointers or maps. Storages are read at every mark: tag `mirai:"generated"` a long list
  that names only generated assets, and it is passed over.
- The assets folder of the project is watched whole; plugins and guest mounts are not. The watch has
  room for twice the files the registry lists; past it the folder is scanned once a pass.
  Unsupported BC formats decode to uncompressed, and an array or cube sampled as 2D is
  `Unsupported`.

## Content

`app_content(app)` loads `.ui`, `.anim`, `.sound`, `.sound_set`, `.font` and `.prompts` on first
use; `.strings` live in `host/texts.odin`. The `generation` of an entry moves when it reloads.

- **Animations** are compressed and cached
  ([storage](../../mirai-std/references/anim-storage.md)), in a job when there are workers. A first
  load gives nil and is pending; a reload leaves the old generation playable. What the data of a
  scene names loads ahead; an id named only in code loads when used and is not cooked.
- **Retargets** (`content_animation_retarget`) are the `.anim` played on another skeleton. They load
  like one, are evicted when idle and over budget, and on failure say why instead of playing the
  original.
- Use `host.content_file` or declare file inputs to `host.content_submit`. Read results only through
  `host.content_available` after `app_content_adopt`. Replays use the recorded generation.
  Keep the job at a stable address until its owner calls `host.content_cancel`.
- **An explicit step** loads in the tick that asks (`Content_Policy.Sync_Simulation`), both
  animations and `content_submit`, so its ticks do not depend on what was loaded before. Ask
  `content_available` after submitting instead of assuming the result is pending. What a section
  that still loads will name is asked for with `ahead`: no step waits for it until the World names
  it.
- A missing font fails the `.ui` that names it. Fonts are never unloaded.

## Shaders at run time

Engine shaders ship in the binary; those of the project compile in the background and swap between
frames ([loading](../../mirai-rendering/references/shaders.md#loading-in-host)). A failed reload
keeps the running ones, and a set made for another engine stays `Stale`.

## Bridge with `ui`

`ui_frame_split` separates screen layers, world panels and offscreen textures; `ui_input_camera`
gives the ray of the pointer inside the rectangle of its player. Contexts made with
`app_ui_context_create` share the font atlas; `app_ui_font_sync` uploads new glyphs after each UI
frame.

## Changing `host`

- State that lasts lives in `App`. Loads, worlds and shader reloads are transactions between frames.
- `player_run`, `mirai_project_info` and `core.World_Info` are binary contracts: change the
  generator and the engine together.
