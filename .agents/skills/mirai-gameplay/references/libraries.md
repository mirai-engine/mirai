# Game libraries

Contracts of `engine/scene`, `render`, `input`, `audio`, `gui`, `save` and `volume`, and of the
plugins `streaming` and `modular`. Fields are in `component.list`. Seats, cameras and spawn points:
[control.md](control.md).

## `scene`

- `instantiate` matches saved fields by name and fills the rest with defaults. Its rows settle later
  and `World_Transform` waits for propagation: use `core.world_of` before it.
- `load` and `replace` build a temporary world and swap it: a failure leaves the running one intact.
  `load_untrusted` is the door for documents of others (caps, allowed components, own references,
  known assets).
- `spawn(spawner,path or id,at)` takes only a `.prefab` and never blocks on a file. If the prefab is
  not loaded, its root is `Prefab_Pending` and fills later; `Spawn_Events.ready` tells, before
  uploads and bodies are done, and `failed` also covers a cancellation. Finish it with
  `core.commands_put`. What scenes name is loaded ahead; list with `Prefab_Preload` what only code
  spawns.
- `capture` keeps unknown components of the previous document and zeroes `transient` fields. Only a
  saved game includes loaded sections and [runtime progress](#save).
- [Signals and movers](../../../../docs/game/core/signals.md) run in `apply`, after interaction.
  Every receiver sees the same batch; what movers and overlaps emit waits for the next one.
- `scene.request`, `request_path` and `request_restart` change the scene in phases under a budget
  per frame and answer in `Scene_Results`. A startup scene that fails exits with `PLAYER_SCENE`.

## Scene references

`Scene_Reference` mounts a child scene under an entity without copying it into the parent document.
Its `Id`s combine with that of the reference. A `Sky` or `Sun` of a section or prefab arrives
disabled. A cycle is refused with its path.

- **When it loads:** `With_Document`, `Manual` or `Spatial`. `Loaded` is mounted but disabled,
  except its root `@(component,far)` entities, which get ready; `Active` runs. A frame joins one
  section and drops one at most.
- **A body that enters an unloaded section** is held still until it loads, unless
  `Section_Settings.wait` is `Free`. Each fixed tick checks the current seat and body position
  before physics. The opening view checks readiness even on frames without a tick. A failed load
  lets the body go with a problem.
- **Unloading keeps what the game changed:** modified and added entities wait disabled, deletions
  are remembered, and `@(component,far)` entities (terrain, foliage) stay to draw their far shape.
  Loading again reconciles them.
- `core.Keep` survives a change of scene. An `Entity` field that names another section waits until
  it loads; in a prefab it stays dangling.

### Sources and residency

What streams follows two storages, both with hysteresis:

- `Streaming_Sources` has the active views, the bodies of the seats and `Streaming_Source` entities,
  and moves sections, terrain chunks and foliage.
- `Simulation_Sources` does not depend on the view. Anything that decides the simulation (AI,
  navmesh, foliage collision) reads this one, or two ends would differ.

## Plugin `streaming`

- Drives `Spatial` sections from the sources and passes awake bodies between sections as they cross.
  Navigation keeps the tiles of inactive sections. `streaming.status` shows the state.
- **Far mesh:** while a section is inactive a single mesh of its static opaque parts stands for it.
  Shipped games cook it; in development it is built on demand (`cook/far`). Nothing but
  `streaming_far` may name the id of a far mesh: a `Mesh_Renderer` or a load list that did would
  hide its unloads (`streaming.far`).

## Plugin `modular`

Parts that join at ports and whose air floods and drains
([guide](../../../../docs/game/world/modules.md)). `modular_join` is the only writer of `Port`; ask
with `modular.join`, `separate` and `seal`. Hulls are the parts joined through unsealed ports and
are found again only when ports, modules or parents change.

## `render`

- `Hidden` stops drawing and lighting while physics and gameplay go on; `core.Disabled` stops
  everything; `Drawn_Elsewhere` says another library draws the mesh.
- Lights shine along `-Z` in the units of `KHR_lights_punctual`. `Point_Light` ignores the scale of
  its entity; `Rect_Light` takes its size from it. `Sun`, `Bounce_Light` and `Sky` are `single`:
  change the sky of a zone with `render.activate`.
- `View_Volume` gives each view exposure, tint and post-process layers by zone; on the entity of a
  camera it is of that camera alone. The display transform is one, of the game view
  ([display](../../mirai-rendering/references/display.md#display-transform)).
- `Material_Values` is what a scene authors over a material. `Material_Live` is what runs on top
  (`material_live`, `material_screen`), without dirtying the scene or the undo. Overriding a number
  is cheap; overriding a texture makes another material row.
- `Instances` draws one mesh many times from code, never saved. Scale 0 hides one and its `custom`
  reaches Surface programs. Transmissive glass is refused.
- `Billboards` are drawn again each frame, so they follow the time of the game
  ([billboards](../../mirai-rendering/references/ui.md#billboards-and-ribbons)).
- `Procedural` names meshes, textures and materials made at run time, which keep their id when their
  content changes. With `procedural_cache_set` they are cached; a cached mesh has no collision.
- `Draw_Offset` smooths the corrections of the network without moving the entity.
- `Graphics_Settings` and `Display_Settings` are of the machine.
- [Subsurface diffusion](../../mirai-rendering/references/materials.md#subsurface) runs only in
  cinematic views.

## `input`

`input_seats` samples the devices per seat in `fixed`, the same on a replay; `Frame_Actions` gives
the frame its own for cameras and UI. `Input_Map` joins the defaults of the code with
`Input_Settings` and a wrong action is a problem. Seats, [contexts](control.md#contexts) and chords:
[control](control.md#actions).

## `audio`

- Voices are ranked by priority and by gain at the nearest listener. The ones that do not fit go on
  without sounding and come back at their place. A paused clock pauses the voices of the world, not
  the one-shots.
- `audio.play(...,by=entity)` is how a step asks for a one-shot. A replay does not play it twice,
  but plays one only the corrected tick asks, so the game never checks `resimulating`.
  `audio.cue_play` is the same path for animation markers and abilities
  ([cues](../../../../docs/game/audio/cues.md)).
- The voices of a `Layered` set start together and go silent together, so they stay in phase.
- `Audio_Reverb` zones share one bus. `Audio_Medium` muffles underwater, for all if every listener
  is submerged, else per voice. A `Medium.snapshot` replaces both instead of adding up; the game
  does not drive that snapshot.
- A medium with a `sound_speed` carries its own speed and absorption per band, by its weight over
  the air's (`medium_air`). The air's come from the `Audio_Atmosphere` setting (20 °C, 50 %,
  101.325 kPa by default; one the models refuse -> `audio.atmosphere`). A voice heard from another
  medium (`Audio_Medium.sources`, up to `AUDIO_MEDIUM_SOURCES`) is scaled by the root of
  `mixer.boundary_transmission` (rho c of each side, Kuttruff eq. 2.7-2.8).
- `Audio_Mix` snapshots add up. `Audio_Occlusion` asks the world and `Audio_Material` says what
  passes through. Sends between buses cannot form a cycle.
- `Audio_Output.eq_depth`, a machine setting, says how deep the EQ of spatial voices goes.

## `gui`

Runs the `.ui` of the game loop. Guides: [menus](../../../../docs/game/ui/menus-settings.md),
[HUD and panels](../../../../docs/game/ui/hud-panels.md),
[writing data](../../../../docs/game/ui/expressions.md#writing-game-data),
[cursor](../../../../docs/game/ui/cursor.md).

- `@(ui="name")` and `@(draw="name")` bind Odin procedures to `Custom` and `Draw` nodes.
- **`UI_Screen`:** `Modal` blocks the actions of the seat, or enters its `input_context`. When all
  its roots hide, it gives back input and pause at once, while exit animations finish.
- **`World_Widget`:** `Mesh` puts it on the material of a mesh and points at it by its UVs;
  `Interactive` takes the focus when aimed.
- **Bindings** to components follow the stamps of the row; those to storages are read each frame. A
  write is committed before `Changed` is reported.
- **`UI_Events`** arrive once, in a tick, or per frame while paused.
- The host is the only writer of the system cursor; the game asks with `UI_Cursor`.
- A static surface is not rebuilt until something it reads changes.

## `save`

Slots in `<user_folder>/saves/<slot>.save`, served in `input` of the game loop.

- Every request (`request_save`, `request_load`, `request_delete`, labels, checkpoints) answers in
  `Save_Results` with the `tag` it was given, also when refused. Clients neither save nor load.
- A slot holds entities, not storages: what must last lives in components. Entities with
  `core.Transient` and their subtrees stay out. A slot of another version answers `Version` and
  leaves the world as it was.
- `<snake>_save_prepare` turns runtime handles into saved components. It sees only the tables of its
  own library.
- Loading replaces the whole scene, changes entity handles, restores the clock and clears the
  prediction fence from the previous timeline.
- `Save_Settings` rotates the autosaves on an interval, on a scene change or when a `Manual` section
  activates.
- **`@(component,life="save")`** is progress that saves carry but documents, the Inspector and undo
  do not (locomotion, contexts, actions under way).
- **Profile:** `@(storage,life="persist")` saves by itself to `profile.save`. Machine settings go to
  `settings.mirai` with `host.app_options_save`.

## `volume`

`Volume` is the only shape of a zone (unbounded, box, sphere, capsule, cylinder, cone, plane, or
the outline of a closed `Spline`) and `Spline` the only path. What it does is in the component
beside it: `Zone`, `Fluid`, `Force_Field`, `Fog_Volume`, `Audio_Reverb`, `View_Volume`, `Wind`,
`Gravity` and others.

- A bounded `Volume` without body or collider is a sensor: physics reports what goes in and out
  (`Physics_Events.overlap_begin`, `overlap_end`).
- Zones apply from the lowest `zone.priority` to the highest, the largest first on a tie, replacing
  or adding by `zone.mode` over `zone.blend`. One algorithm serves the CPU and
  `shaders/include/volume.slang`. An unbounded volume of a section ends at the box of the section.
- `Wind` blows along `-Z` and moves foliage and particles, not bodies. `Gravity` is `Down` or toward
  a `Center`, for physics and `vfx` alike.
