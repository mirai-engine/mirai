# Game libraries

Engine runtime packages under `engine/`: `scene`, `render`, `inp` (`engine/input`), `cam`
(`engine/camera`), `audio`, `gui`, `save`, `volume`. Seats/cameras/spawn: [control.md](control.md).
Animation, physics, multiplayer, spawn, cinematics, streaming and modular are optional plugins.

## `scene`

Bridges `asset.Scene` documents (`Entity_Id`, named components) and live `World` tables:

- `instantiate` creates rows (`Id` unless `transient`, `Name`, `Transform`, known components),
  migrates schema diffs by field name, fills defaults, and leaves `World_Transform` to propagation
  (`core.world_of`); rows settle on the next `settle`. `Report` counts `migrated`, `unknown`,
  `dangling`, `missing`.
- `load` / `replace` swaps atomically via a cleaned temporary `World` (`core.world_clear`),
  settled and propagated. `load_untrusted` enforces byte/entity caps, component allowlist,
  `serial.value_check`, internal entity refs, registry assets and shipped-only `Scene_Reference`.
- `spawn(spawner, path_or_id, at)` instantiates a `.prefab` (`Not_A_Prefab` -> `scene.spawn`,
  returns `NONE`) without blocking on disk: unloaded prefabs return a `Prefab_Pending` root
  (`scene.spawn_pending` once per prefab) filled by `scene_spawns` when documents arrive.
  `ready` and `Spawn_Events.ready` signal instantiation independently of uploads and body creation.
  `Spawn_Events.failed` reports failure or cancellation. Initialize with `core.commands_put`.
  Scene loads preload document and world prefab references. Use `Prefab_Preload` for code-only
  spawns. Scene changes drop stale warms (`spawns_forget`).
  Project loads resolve stale prefab overrides; cooked builds load resolved files directly.
- `capture` / `save` serializes IDed entities in depth order, preserving unknown components from
  `previous` and zeroing `transient` fields; only `saved=true` includes loaded section children
  and [runtime progress](#save).
- [Signals and movers](../../../../docs/game/core/signals.md) run in `apply` after interaction.
  `signals_dispatch` hands each receiver a cursor over the same batch. Mover outputs and physics
  overlap events wait for the next batch. A free pose goes to `Transform` and a locked one to
  `Mover_Target`. `Mover_State` saves and replicates the playback anchor.
- **Phased loading (`loading.odin`):** `scene.request` / `request_restart` push `Scene_Requests`
  (`scene_requests` emits `Scene_Results` and `scene.load` problems; startup loads `--scene` /
  `start_scene` or exits `PLAYER_SCENE`). Background workers (`LOAD_WORKERS_SHARE`) read,
  decompress, instantiate and upload under frame budget (`Scene_Loading`, `Section_Loading`,
  `Load_Waits`); `load_step(all=true)` runs synchronously.

## Scene references

`Scene_Reference` (`reference.odin`, `sections.odin`) mounts a child scene beneath an entity
without copying into the parent document (`Id` combined via `id_in`). Deleting/disabling removes
the section; removing `Scene_Reference` dismantles it in place. Singleton `Sky`/`Sun` arrive
disabled in sections and prefabs.

- **Rules & states:** `With_Document`, `Manual`, or `Spatial`; states `Active`, `Loaded` (mounted
  under `Disabled` + `Section_Held`), or `Unloaded`. `scene_sections` runs up to `SECTION_LOADS`
  concurrent loads prioritized by source containment/distance, cancels stale reads before join,
  and rejects cycles (`Cycle` + `section_path`). `Section_Views` overrides editor view only.
- **Hold & dormant (`scene_holds`, `dormant.odin`):** seats entering an unloaded section get
  `Section_Held` (kinematic hold unless `Section_Settings.wait == .Free`); a local seat held at
  spawn waits before the first controllable draw, and a failed load releases the hold with a
  problem. Unloading keeps modified/added entities as `Dormant` (`Disabled`), deletions as
  `Tombstone`, `Roaming` under root, and `@(component,far)` entities (terrain/foliage) as
  `Far_Kept` (or loads them alone via `far_load_begin`). Reloading reconciles all three before join.
- **Persistence & cross-section refs (`unresolved.odin`):** `core.Keep` survives scene replacement.
  Cross-section `Entity` fields queue in `Unresolved_References` until their target loads (prefabs
  stay dangling). Saves keep `Section_Member` rows so loaded sections persist.

### Sources and residency

`scene_sources` (`sources.odin`) builds `Streaming_Sources` from active view (`SOURCE_PREFETCH`
extrapolation unless `View.cut`), seat bodies and `Streaming_Source` entities (bumping `revision`
on `SOURCE_MOVE`; overflow -> `scene.sources`). Shared hysteresis (`box_near`, `resident`: admit
at `RESIDENT_ADMIT`, drop past `RESIDENT_KEEP`) drives sections, terrain chunks, foliage cells and
micro tiles. Simulation systems read view-independent `Simulation_Sources` (`fixed`) for
deterministic AI, navmesh and foliage collision.

## Plugin `streaming`

- `streaming_sections` (`frame`) drives `Spatial` sections from `Streaming_Sources` using a
  bounding-sphere pre-reject before exact box tests (leaving the sphere still requests unload;
  changed source checks all sections, changed box checks itself). `streaming_crossings` (`fixed`,
  after `inp.input_mounts`) reparents awake bodies across `Section_Boxes` via `core.Places` when
  scales match and never touches `core.Carried` riders. `navigation` retains tiles of inactive
  `Spatial` sections. Inspect live state via `streaming.status`.
- **HLOD far mesh (`streaming_far`, `cook/far`):** shows `Section_Proxy` + transient
  `Mesh_Renderer` while a section is inactive (warmed up to `FAR_WARMS`, held via
  `scene.section_stay`). Reacts only to changes (`Streaming_Far.index`, `Streaming_Far_Shown`).
  **Only `streaming_far` reads a far mesh (`far_warm`)**: nothing else may reference a far mesh id
  (no `Mesh_Renderer` or load list), or unload/reload notifications are bypassed (`streaming.far`
  problem). Shipped games read cooked `asset.far_mesh_id`; dev builds cache on demand in
  `project.FAR_CACHE` keyed by `asset.far_key` (static opaque/cutout meshes only; skips hidden,
  dynamic, skinned, terrain and foliage).

## Plugin `modular`

Parts that join at ports and whose air floods and drains (`plugins/modular/runtime`: `Module`,
`Port`, `Enclosure`, `modular.join`/`separate`/`seal`; game guide:
[modules](../../../../docs/game/world/modules.md)):

- `modular_join` is the sole writer of `Port`; `phys.Fluid` and `Enclosure` are `shared`.
- Hulls are computed by union-find over symmetric, unsealed, joined ports and rebuilt only when
  ports, modules or parents change.

## `render`

Component fields are discoverable via `component.list`; engine-layer invariants:

- `render_signals` switches point, spot and rect lights and explicitly targeted meshes. These
  tables are shared so gameplay can still drive their values. Reset restores the initial switch.
- **Visibility:** `Hidden` hides rendering/lighting while physics/gameplay run (`core.Disabled`
  disables everything); `Drawn_Elsewhere` delegates mesh drawing (e.g. fractured pieces,
  instances).
- **Lights:** shine `-Z` (`KHR_lights_punctual` units, `shadows` default on); `Point_Light`
  ignores entity scale, `Rect_Light` uses entity XY scale; `Sun` and `Bounce_Light` are
  `@(component,single)`.
- **Sky (`@(component,single)`, `sky.odin`):** supports image, Sky-program material
  ([sky programs](../../mirai-rendering/references/gi.md#sky-and-sun)), or atmosphere tracking the
  active `Sun`; local transitions use `render.activate` (`Environment_Requests` -> `render.activate`
  on invalid).
- **`View_Volume` (`view_volume.odin`):** per-zone exposure, tint and up to 8 post-process layers
  per split-screen `Camera.slot` (re-submitted when layers, materials or programs change/load late;
  bad material/program -> `render.postprocess`). `Exposure` on a camera overrides `View_Volume`;
  `display` picks the display transform globally from the game view
  ([display](../../mirai-rendering/references/display.md#display-transform)).
- **`Material_Values` (`shared`) & `Material_Live` (derived):** scalar/field overrides update in
  place (`values_settle`), while texture/overlay overrides derive a content-shared material row;
  `Material_Live` layers runtime overrides (`material_live`, `material_screen`) without dirtying
  scenes or undo.
- **`Instances` (`instances.odin`):** draws an entity's `Mesh_Renderer` through one GPU batch
  (`Instance_Lists`, runtime-only, never saved; `instances_draw` in `late`/`end` updates only on
  change and adds `Drawn_Elsewhere`). Scale 0 hides an instance; custom `[4]f32` reaches Surface
  programs as `ctx.custom`; `vertex`/`reach` expand batch bounds. Blended slots draw forward
  sorted per instance; transmissive glass is rejected (`render.instances_glass`).
- **Billboards & ribbons (`billboards.odin`):** stateless per-frame unlit draws in `Billboards`
  (time stop/rewind automatically match game state); see
  [billboards](../../mirai-rendering/references/ui.md#billboards-and-ribbons).
- **`Procedural` (`life="world_host",shared`):** runtime named meshes/textures/materials that
  keep their asset id across identical content and regenerate in place on change (never written as
  project assets; per-frame pixels use writable textures + `texture_write`). Optional
  `procedural_cache_set` caches `.mesh`/`.tex` by name, input hash and version (cached meshes are
  draw-only, no collision; corrupt files rebuild).
- **Sync & settings:** `camera_view` writes `core.View`; `render_sync` diffs via `core.changes`
  with `Frame_Time.alpha` interpolation (`Draw_Offset` smooths network corrections; `Highlight`
  overrides `Outline`). Plugins extend rendering via `extend.odin`. `Graphics_Settings` and
  `Display_Settings` (game window only; bad monitor -> `render.display`) are machine settings.

## `input`

Action-based input (`Input_Map`, `Actions`, `life="keep"` across loads) producing tick-rate-
independent `Action_State`:

- `input_seats` (`fixed`, `input`) evaluates devices per seat without allocating (deterministic on
  rollback); `Frame_Actions` evaluates `core.Frame_Input` for cameras/UI in `late`.
- [Input contexts](control.md#contexts) capture in stack order, apply `intent` requests in the
  same tick, and restore saved stacks before device sampling.
- `input_map_build` merges code defaults with `Input_Settings` (bad action -> world problem); call
  `input_map_compile` after manual edits.

## `audio`

Syncs mixer voices to `Audio_Source`, listeners to `Audio_Listener` (up to `AUDIO_LISTENERS_MAX`
for split screen) or `View`, and buses to `Audio_Settings` (game loop only):

- **Sources & listeners (`audio_sources`, `late`):** `voices_assign` ranks by priority and gain at
  the nearest listener (`VOICE_KEEP` hysteresis); overflow voices run virtually without stealing.
  Each spatial voice tracks its nearest listener with `LISTENER_SWITCH` (0.88) hysteresis and
  re-tests occlusion immediately on switch; multi-listener drops listener Doppler velocity. Paused
  `core.Clock` pauses world voices, not one-shots. Invalid range/NaN -> `audio.source`.
- **Layered sets (`layers.odin`):** all voices of a `Layered` set start in one mixer batch
  (`LAYER_LEAD` ahead) and succeed or go virtual together so layers stay in phase; `parameters`
  glide over the set's `glide` and shape gain/pitch/low-pass via `asset.sound_set_shape`.
- **One-shots & cues:** `Sound_Requests` (`SOUND_REQUESTS` cap; overflow -> `audio.requests`)
  drains at end of `fixed`/`late` and skips past `max_distance` of all listeners. Fixed ticks
  dedup by `(tick, by, sound)` (or `(tick, sound, place)` within `SOUND_SAME_DISTANCE`) in
  `Sounds_Played` (`life="world_host"`, never rolled back; cleared if clock rewinds) so rollback
  replays never double-trigger. `audio.Cue` / `audio.cue_play` is the shared cue path for
  animation markers and abilities ([cues](../../../../docs/game/audio/cues.md)).
- **Reverb, medium & snapshots (`snapshots.odin`):** `Audio_Reverb` zones average onto
  `reverb_bus`; `Audio_Medium` (written per listener by `water`) applies master low-pass when all
  listeners are submerged or per-voice EQ otherwise, unless `Medium.snapshot` replaces both so
  they never stack. `Audio_Mix` snapshots (`audio.snapshot_blend`, unknown -> `audio.snapshot`)
  blend additively with medium snapshots (dB/wet linear, cutoffs by octaves); game code never
  drives spatial medium snapshots manually.
- **Occlusion, buses & options:** `Audio_Occlusion` raycasts via `core.World_Query`
  (`Audio_Material.transmission`). `Audio_Settings` configures buses, filters (`audio.filter`),
  ducking and acyclic sends (`audio.send`); plugins attach bus effects via `audio.bus_effect_set`.
  Every sound streams from a mixer feed (exhaustion -> `audio.voices`). `Voices`
  (`life="world_host"`) isolates worlds; `Audio_Volumes`/`Audio_Output` are machine settings
  (`audio.output` on unplug).

## `gui`

Game `.ui` runtime over per-world `Gui` (`life="world_host",shared`, game loop only). Game guides:
[menus & settings](../../../../docs/game/ui/menus-settings.md),
[HUD & world panels](../../../../docs/game/ui/hud-panels.md),
[binding permissions](../../../../docs/game/ui/expressions.md#writing-game-data),
[cursor](../../../../docs/game/ui/cursor.md).

- `@(ui="name")` (`Custom`) and `@(draw="name")` (`Draw`) bind `proc(^ui.Context, ui.Draw_Node)`
  (missing -> `gui.draw`).
- **`UI_Screen`:** ordered overlays; `Modal` blocks seat actions, frees cursor, or enters
  `input_context`. When every root hides, the screen releases input and pause immediately while
  exit animations finish. After a rollback or load, a closed modal releases any restored
  full block or matching modal context owned by its screen entity.
- **`World_Widget`:** `preview` renders in Edit; `Mesh` renders into `Material_Live`
  (`material_screen`) while visible and raycasts mesh UVs (`render.mesh_ray`, honoring
  `depth_test`); `Interactive` takes focus when aimed.
- **Bindings & events:** component bindings track row stamps, storage bindings poll per frame;
  both commit direct edits before reporting `Changed` (host skips remote components). `UI_Events`
  delivers once via `gui_events_deliver` (or `gui_events_frame` while paused; rollback ring
  `DELIVERED_CAPACITY`).
- **Cursor:** `gui_frame_end` submits `UI_Cursor` to `host.app_cursor_game` only while the game
  owns input; `host/cursor.odin` is the sole OS cursor writer (relative mouse > editor > hidden >
  shape, reloading images only on content/density change). `gui_window_apply` requests capture
  from the host and leaves F1 to an action when bound in a standalone player.
- **Caching:** unchanged static surfaces skip rebuild (`Gui.skipped`/`kept`) until a widget
  deadline, viewport/safe-area, font, language, translation or asset changes. Problems:
  `gui.{asset,bind,action,screens,widgets,mesh,events,draw,play,request,draws,nesting,
  switcher_page}`.

## `save`

Slot saves in `<user_folder>/saves/<slot>.save` (`saves_serve`, `input`, game loop only):

- **Requests (`Save_Requests` -> `Save_Results`, bad -> `save.request`):** all save/checkpoint/
  autosave/load/delete/label requests echo their caller `tag:u64` on both success and refusal
  (`Busy`, `Invalid_Slot`/`Invalid_Label`, `Unavailable`; autosaves use 0).
- **Format, transients & hooks:** header + PNG thumbnail + `scene.capture` + borrowed ids,
  compressed (MDC3) and written atomically on a worker after waiting up to `THUMBNAIL_WAIT` frames
  for a view thumbnail. A slot with a stale compressed scene stream returns `Version` on restore
  and leaves the world intact. Entities with `core.Transient` (on or off) and their subtrees are
  excluded and never lent ids. `<snake>_save_prepare` hooks run on a partial snapshot (own
  library's tables only; unsettled worlds copy whole) to strip runtime handles/caches. Storages
  are not saved in slots — persist in components.
- **Autosave & load:** `Save_Settings` rotates `autosave 1..N` on interval, scene change or
  `Manual` section activation (server/singleplayer only, off when `Save_Game` is off). Load swaps
  atomically (`scene.replace`, restoring clock; entity handles change; client load/save ->
  `Unavailable`).
- **Runtime progress:** `@(component,life="save")` excludes live state (character/locomotion/
  mantle/slide, input contexts, animation base clip & active actions) from authored documents,
  Inspector and undo while saving and remapping entity handles in slots; animation rebinds actions
  and sections by name on the next sample after `.character` loads.
- **Profile & options:** flat `@(storage,life="persist")` storages auto-save to `profile.save` on
  rest (`save.profile`); machine settings save via `host.app_options_save` to `settings.mirai`.

## `volume`

`Volume` is the sole spatial shape (unbounded, box, sphere, plane, or closed `Spline` outline);
`Spline` (`spline.odin`) is the sole path (`spline_sample`, `spline_lay`, `spline_nearest`).
Behavior lives in sibling components (`Zone`, `Fluid`, `Force_Field`, `Strain_Field`, `Nav_*`,
`Foliage_Bender`, `Fog_Volume`, `Audio_Reverb`, `View_Volume`, `Wind`, `Gravity`):

- **Sensor:** bounded `Volume` without `Collider`/`Rigid_Body`/`Character` acts as a physics
  overlap sensor (`Physics_Events.overlap_begin`/`end`).
- **Zone blending (`volume.odin`, `shaders/include/volume.slang`):** applies matching volumes from
  lowest to highest `zone.priority` (largest first on ties), blending over `zone.blend` or adding
  (`zone.mode`). Unbounded volumes in sections clip to `Scene_Reference` bounds. `Index` speeds up
  per-tick queries (`Gravity`, `Wind`); `at` serves single-point frame queries.
- **`Wind`:** `speed` along `-Z` + `gusts` (read by foliage and particles, not physics).
- **`Gravity`:** `Down` (`-Y`) or `Center` (inverse-square outside `radius`, linear inside;
  default `GRAVITY_WORLD`), shared by physics and `vfx`.
