# Particles: the `vfx` plugin

`plugins/vfx` (`Runtime`, `Editor`, `Shaders`): GPU particle simulation, lighting, and rendering via
[`engine/render`][ext]. Editor tooling (`particle.*`, document, inspector) lives in
[vfx-editor.md](vfx-editor.md).

[ext]: ../../mirai-rendering/references/views.md#extension-stages

## Format

`plugins/vfx/runtime/effect` (`PART`, `.particle`, `PARTICLE_VERSION` 16). Stores up to
`PARTICLE_LAYERS` (32) `Particle_Info` rows in `particle`, `parameters` (`PARTICLE_MAX_PARAMETERS`/
layer, `PARTICLE_EFFECT_PARAMETERS` total), and `hidden` primary fields.

- **Standard modules**: `vortex_strength`/`vortex_pull` (local +Y), `orbit_speed`/`orbit_radius`,
  `noise` (up to 3 curl octaves, `noise_octaves`), `radial_speed`, `ribbon_fade`/`ribbon_taper`,
  `velocity_align`, `drag`/`spin_drag`, and `flipbook_mode` (`Life`, `Loop`, `Clamp`,
  `Random_Frame`, `Random_Start`).
- **Emission & motion**: constant `rate` (or program `births`), `Surface` shape (moves with skinned
  meshes), GPU `Gravity`/`Wind` [volumes][vol] (`GRAVITY` in effect views). Primary layer
  `max_instances`/`cull_distance`: [culling](#culling).
- **Renderers & blending**: `Mesh` selects from `meshes` via `mesh_weights` (or program
  `particle.mesh`; `facing`: `Tumble`, `Velocity` along `-Z` above `PARTICLE_MESH_FACING_SPEED`,
  `Emitter`; sorted meshes allow 1 mesh) and blends by material `alpha_mode` (`Blend`/`Additive`
  draw in `Blend`). `Beam` draws a camera-facing strip with optional +Y arc. `scale` (0 = 1)
  stretches quads/ribbons/beams/meshes; program `visual.scale`/`visual.orientation` override per
  particle. `blend` (`Additive`, `Alpha`, `Multiply`, `Distort`) applies to sprites/ribbons/beams;
  `effect.particle_field_applies` hides irrelevant fields in the editor.
- **Flipbook motion**: `flipbook_motion` (BC5 linear 2-channel tile velocity map, 128 = still, +x
  right, +y down) + `flipbook_motion_scale` warp adjacent frames instead of cross-fading; clamped
  half a texel inside each tile; Surface programs read `ctx.particle_frame`. `emitter_desc` waits
  for texture load; meshes ignore it.
- **Curves, paths & validation**: non-decreasing keys in `[0, 1]`, trailing zeros unused, past last
  key holds value. Dot paths (`rate`, `layers.N.rate`, `colors.1`, `bursts.0.count`) use single
  type walker `particle_walk` (`particle_value_find` is zero-alloc in 96 stack bytes; program text
  is not overridable). `particle_validate` / `particle_check` reject invalid files
  (`host.assets_document_refuse`).

[vol]: ../../mirai-gameplay/references/libraries.md#volume

## Game

- `Particle_Emitter` runs one clock per layer (`Particle_Clocks`, copied on Play/rollback). `active`
  gates Play, `preview` gates Edit, `loop` repeats, stopping lets live particles finish,
  `destroy_when_done` destroys the subtree in Play once all layers and sub-effects finish. Without
  an asset, `preset` selects `effect.particle_preset`.
- `Particle_Override` overrides fields (`rate`, `layers.1.rate`) or parameters (`parameters.heat`
  applies to every declaring layer, else reports a problem on layer 0; `layers.2.parameters.heat`
  targets one layer). Emitters with overrides own an `Emitter_Info` rewritten in place; others share
  interned rows. `pool_put` updates looks in place and only regroups (`pool.regroup`) when
  `Emitter_Structure` (program, render, blend, view, event target, material, meshes) changes —
  animated overrides allocate nothing.
- `Emitter_Clock.segment` increments on re-emit and on Play `core.Jump` (`JUMP_DISTANCE`) so
  ribbons never stitch across stops or teleports.
- `particles_tick` (`fixed`, game+editor) advances clocks (`time.dt` in Play, `frame.dt` in Edit;
  mode change restarts) and applies `Particle_Requests` (`start`, `stop`, `restart`, `pause`,
  `resume`, `burst`, `request_value*`; invalid requests report `vfx.request`). `PARTICLE_BIRTHS`
  merges oldest groups on overflow. In Edit and Play, each layer uses its emitter's persistent
  ID for repeatable births. Emitters without an ID use their entity handle. The handle always
  owns the pool slot.
- `particles_sync` (`render`, after `render_sync`) updates `Particle_Sync` (`life="world_host"`).
  Rejected `Particle_Settings.capacity` keeps the old pool and reports `vfx.capacity`. Sub-effect
  capacity reserves 1/live particle (or `TRAILS_PER_SECOND` x sub life for `Trail`).

## Particle lights

`Particle_Info.light` (`effect.Particle_Light`: `color`, `intensity`, `range`, `radius`, `fraction`,
`max_lights`, `indirect`, `scattering`) emits shadowless GPU point lights into the renderer's
[dynamic lights](../../mirai-rendering/references/lights.md#local-lights) without CPU readback;
`Particle_Render.Light` emits lights only (draws nothing).

- `particles_frame` requests `Particle_Settings.max_lights` (default `PARTICLE_LIGHTS` 128, max
  `DYNAMIC_LIGHTS_MAX` 512, 0 disables) only when live emitters have `FLAG_LIGHT` (never in effect
  views).
- `particle_simulate` mode 1 runs `light_give` after program `render` (programs may modify
  `light_color`/`intensity`/`range`/`radius`; 0 intensity/range emits none). `fraction` selects
  deterministically by seed; `max_lights` caps per emitter (`Gpu_State.lights`). Dedicated `Light`
  layers write in an earlier pass (`Program_Span.lights`) so sparks cannot starve them.
- Lights write into `Pool_Buffer.Events` at `LIGHTS_AT` and copy via `pass_dynamic_lights_copy`
  after `particle_finish` (paused frames re-emit at rest; origin shifts run `particles_shift`
  first). Overflow reports `vfx.lights_over` (`counters("particles")[2..3]`).

## Animation spans

`plugins/vfx_animation` (`dependencies: ["vfx", "animation"]`, `automatic: true`) bridges
`anim.Animation_Events` to `vfx.Particle_Requests`:

- `Particle_Animation_Span` on a `Particle_Emitter` (`source == NONE` resolves self or nearest
  `core.Parent` with `anim.Animation`). Empty `end_marker` uses refcounted
  `.Span_Begin`/`.Span_End`; non-empty pairs `.Marker` events. Optional `action` filter and
  `restart_on_begin`.
- `vfx_animation_spans` (`fixed`, `react`, after `animation_advance`, before `particles_tick`)
  applies requests same tick and stops emitters on `.Interrupted`, `.Ended`, span removal, or
  source destruction so trails never stick. One-shot cues belong to `.character`
  ([cues](../../../../docs/game/audio/cues.md)).

## Culling

Primary layer `cull_distance` and `max_instances` pause whole emitters (`Emitter_Clock.culled`) in
`particles_tick` using `scene.Simulation_Sources` (never the view, for determinism), ranked by
`(asset/preset, distance, entity)`. Culled slots hold `FLAG_PAUSED` and skip `draw_list`; `status`
returns `Culled`.

## Surfaces and resources

Per-emitter resource rows list shape surface first, then `//! resource name
surface|channel|grid|bones|transform` in declaration order.

- **Surface**: static meshes share a CPU-built level-0 area Walker alias table (rebuilt on mesh/page
  change); posed meshes build GPU CDFs per simulating frame (`particle_surface.comp`).
- **Bones**: reads the renderer's persistent GPU bone pool directly (`erender.skin_bones_range` /
  `erender.pass_skin_bones_bind`, no CPU copy); bind poses cache per `.mesh` in
  `Particle_Sync.rig_metas` and `particle_bones.comp.slang` unpacks referenced poses once/frame
  into `Gpu_Bone` (80 B).
- **Transform**: world transform of any bound entity (including `Bone_Attachment`) with previous
  frame (`mirai_vfx_transform`, `mirai_vfx_transform_at(ctx, res, t)`), zero per-frame allocs.
- **Bindings**: `Particle_Bindings` selects shape surface (default: self). Inline
  `Particle_Emitter.bindings` (`binding_set`/`binding_clear`) binds named resources (duplicate names
  report `vfx.binding`; missing targets read empty, no fallback). Unbound grids default to own
  entity's grid for the first walked grid, else world grid by name.
- **Tree trigger & medium**: `vfx.run_tree` triggers all emitters in a `core.Hierarchy` subtree.
  Active `Fluid` planes/boxes and dry boxes feed `Gpu_Fields.fluid`; `Particle_Info.medium` (`Any`,
  `Air`, `Fluid`) filters births and kills/triggers `.Collision` across fluid surfaces.
  `PARTICLE_FLAG_RESET` clears live particles and all 512 B of `PARTICLE_STATES_AT` before
  `prepare`.

## Grids and stages

- `Particle_Grid` (`name`, `cells`, `cell_size`, `layers`, `cached`, `follow_view`) wraps in whole
  cells (entering cells zeroed, outside reads 0; 2 ping-pong copies + per-step
  `mirai_vfx_grid_splat` cleared each step). Overflow, duplicate name (keeps prior owner), invalid
  values, or two emitters walking one grid report `vfx.grid`.
- `//! stage name over particles|grid [iterations N]` runs after emit and before `update` in
  declaration order (skipped for sub-effects). Particle stages bin neighbors via
  `mirai_vfx_grid_word_add`. `initialize`, `update`, and stages support `mirai_vfx_trace` (`_hw`
  variant; declare `//! use trace` when helpers trace).

## World textures

`Particle_World_Texture` on a flat-Y `Particle_Grid` exposes `layer` to Surface programs via
`#include "vfx_world_texture.slang"` (`vfx_world_texture` / `vfx_world_texture_uv`, cap
`WORLD_TEXTURES`; non-flat/overflow reports `vfx.world_texture`). Packed to half-float after steps
into a dynamic texture ([dynamic](../../mirai-rendering/references/scene.md#dynamic-textures));
views read the prior frame's steps. `follow_view` centers on the view ray intersection at entity
height clamped by `VIEW_NEAR`; leaving last writer clears once.

## Volumes

`Particle_Volume` reads density (`x`) and glow (`y`) from layer 0 of a 3D `Particle_Grid`.
A flat grid reports `vfx.volume`. For each perspective or orthographic view, `volumes_offer`
compares the particle cell size with the widest column and longest slice crossing the box.
If neither exceeds the cell size and the box fits between the clipping planes within the
near grid, `Gbuffer` offers it to [fog](../../mirai-plugins/references/render-plugins.md#fog)
via `pass_media_field`.

Without a media writer, `Simulate` lights all volumes together. Otherwise the first view needing
a local march lights that grid once for the world that frame. `Blend` skips only fields that
`Lit` applied on its side of glass. Fine grids, custom projections and surplus fields keep their
local march before sprites in half-cell steps clipped at scene and glass depth. Both paths use
`engine/render/shaders/media_field.slang` for trilinear sampling and sun self-shadowing.

## Channels

Game code pushes to `core.Births` without importing `vfx`. `Particle_Channel` listens by name (Cone
aligns to nonzero birth normal); `silent` skips auto-spawn for program reads; non-silent previews
periodically in Edit. `particles_tick` stores births in per-world host `Particle_Channels`
(`replay_driver`, `CHANNEL_BIRTHS` ring). Rollback preserves rings for one-to-one matching on
resimulation (`channel_again`: nearest same `Birth.by`, or nearest `NONE` within
`BIRTH_SAME_DISTANCE`; during resimulation `particles_tick` never mutates `Particle_Sync`). Non-
resimulated earlier ticks (save load) clear rings; evicted unstarted births report `vfx.births`.

## UI effects

`Particles` nodes in `.ui` push `gui.UI_Effects` per frame; `UI_Particles` ticks even when world
time pauses, draws only in the texture's `Effect` stage (no lighting/collision/fade), and drops
unrequested effects.

## GPU

`plugins/vfx/runtime/gpu.odin` and `plugins/vfx/shaders`.

### Automatic layer mode

- Default sprites start `Stateless` (`Smoke` preset enables lighting/sorting).
  `effect.particle_layer_static_mode` forces `Stateful` for collision, restricted `medium`,
  attractors, vortices, ribbons, sub-emitters, Vfx programs, `Surface` shapes, distance emission,
  depth sorting, particle lights, multiple meshes, lit sprites, and blended meshes needing traced
  sun shadows (opaque meshes use deferred lighting). `emitter_layer_mode` also promotes on resolved
  mesh materials, non-silent listeners, moving world-space emitters, off-axis orbit acceleration, or
  overlapping gravity/wind volumes.
- `Emitter_Clock.births` records rate/burst/prewarm windows for both modes (coalesced; > 8 live
  windows latches `birth_windows` for that generation). Promotion pre-ages live windows once into
  the new stateful range; later frames use `births_since`.
- `particle_stateless_eval` (and CPU twin `stateless_eval`) evaluate launch, exponential drag +
  uniform gravity, orbit, and spin at two ages for velocity. Noisy layers build a 24 KiB table of
  32 cyclic 64-sample curl paths once per world buffer; both modes add curl displacement delta in
  the orbit frame so drag never damps curl.
- Both modes share emitter rows and draw shaders. `FLAG_STATELESS` slots allocate zero simulation/
  attribute ranges and stay out of `frame_slots`. Simulation buffers grow lazily on first stateful
  use and persist until pool release/rebuild.

### Pools and emitters

- One pool per world (`particles_release` frees). `particles_sync` uploads only dirty/per-frame
  emitters; removed world-space emitters finish in orphaned slots. Persistent `Pool_Buffer.Emitters`
  allocates nothing in stable frames; walks iterate `pool.order` (live slots), never `0..<slot_end`.
- `emitter_bounds` computes conservative analytical bounds including bounded curl and peak
  world gravity/wind (`fields_reach`); Vfx programs, `Surface`, channel births, and event targets
  are unbounded.
- Positions are renderer-origin relative (`render/origin.odin`): `shift` pass (`Geometry`) rebases
  particles on origin moves (programs storing world positions declare `//! rebase` with
  `void rebase(float3 origin_shift, inout Attributes a)`); `FLAG_VIEW` effect views are unshifted.

### Births and steps

- Stateful emitters merge on `SPAWNS` overflow; seed is `(emitter, birth_index)`. Births store pose
  at `POSE_AT` (`DRAW_LOOK_BYTES`); `inherit_velocity` in local space takes emitter-relative
  velocity. Simulating frames clamp `dt <= FRAME_MAX` in steps `<= STEP` (up to `STEPS`) on
  window/texture views (`ui_only` defers; `paused` freezes).

### Vfx programs

- Contract: `shaders/include/mirai_vfx.slang` ([programs][vfx-domain]); built-in `Orbit`
  (`plugins/vfx/shaders/orbit.slang`). `initialize` runs after defaults, `update` before effect
  forces, `render` writes draw records (`visual.data`/`given`/`random` -> Surface program;
  `visual.scale`/`orientation` -> vertex stages at `TURN_AT`). `//! births` replaces effect births
  and requires explicit `max_particles` (`particle_program_check`).
- `particles_frame` requests shared, Vfx program, and sprite material blend pipelines in the same
  frame so compilation batches cleanly.

[vfx-domain]: ../../mirai-rendering/references/shaders.md#programs

### Passes

| Stage | Pass | Role |
| --- | --- | --- |
| `Simulate` (step) | `begin` / `emit` / `stage` / `simulate` | Init ranges; spawn step/channel/event births; program stages & grid swaps; forces, curl, drag, `World` `trace_ray`, events |
| `Simulate` (frame) | `surface` / `stage` clear / `light` / `volume light` / `finish` | Posed surface CDFs; clear entered grid cells; half-rate particle lighting before late births; light volumes (`_hw`); indirect draws & tiled sort |
| `Blend` (view) | `volumes` / `sprites` / `distortion` | Raymarch volumes; draw sorted sprites/ribbons/beams & blended `Mesh` (`particle_mesh_blend.vert`), `.Water_Depth` split; then `Distort` (`particle_distort.frag`) |
| `Effect` / `Gbuffer` | `effects` / `meshes` | UI effect views; opaque/masked `Mesh` particles |

- Surface programs on sprites/blended meshes read `ctx.particle_color`, `ctx.particle_life`,
  `render` data, and `ctx.vertex_color` (G-buffer meshes tint program output instead). Unlit
  sprites/ blended meshes use `Particle_Info.emission_mode` (`Relative` default); lit ones use their
  material's mode.
- Lit sprites/blended meshes sample half-rate center `lit` RGBE; blended meshes and sprites with a
  normal map, Surface program, or diffuse transmission shade per-fragment (`particle_shaded`) with
  `SUN_SHIFT` sun visibility and `shading_back`. `particle_light` reads near-view sun visibility
  from the view's sun maps (`sun_shadow_seen`, drawn before `Simulate`) and traces a ray only
  in views without maps. Near the view it also traces the cut of shadowed lamps against the same
  cut unshadowed (as fog does): puffs scale their lamps by that share; shaded particles keep it
  in `LAMPS_SHIFT` (3 bits) and weigh the lamps each fragment walks by it.

### Distortion

`Distort` emitters draw into the view's `rgba16f` distortion target
(`erender.pass_distortion_begin`, depth-tested), accumulating uv shift (metres at depth), depth, and
coverage. `render/distortion.odin` displaces the lit image once from `scene_copy`, rejecting
foreground pull-over and feeding TAA reactive coverage. Views without `Distort` emitters (and effect
views) allocate no target.

## Ribbons

Particles join ribbons via `flags >> RIBBON_SHIFT` (`particle_own_ribbon` or `particle.ribbon`;
channel births start their own ribbon; clock segments break across stop/start and jumps). `Trail`
emits at `TRAILS_PER_SECOND` + frame-end leader. Sorted by `(ribbon, age, slot)`, adaptively
subdivided to ~1 px cubic error; chord-length scan writes `v` tiling (`ribbon_tile`; 0 = full
length). `ribbon_axis` `Emitter_Up` widens along pose +Y, else camera-facing.

## Mesh particles

Opaque/masked meshes draw in `Gbuffer` via `particle_mesh.vert` (1 draw/mesh/program); blended and
`.Distort` meshes draw in `Blend` via `particle_mesh_blend.vert`; a streamed mesh draws its
always-resident root. Motion vectors use previous emitter pose (and re-evaluated previous age for
stateless meshes; 0 elapsed when paused).

## Verification

- CPU: `mirai test plugins/vfx/runtime/effect --no-gpu`, `mirai test plugins/vfx/runtime --no-gpu`,
  `mirai test plugins/vfx_animation/runtime --no-gpu`, `mirai test plugins/vfx/editor --no-gpu`.
- GPU (validation):
  `MIRAI_VALIDATION=1 mirai test plugins/vfx/runtime gpu_test.odin -define:ODIN_TEST_THREADS=1`.
