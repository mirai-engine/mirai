# Global illumination and tracing

## Lighting techniques and optimization

- **Unified tracing:** `shaders/include/trace.slang` exposes `trace_ray` over software BVH or
  hardware ray queries (`Hit`: `t`, `instance`, `primitive`, `bary`).
- **Indirect scaling:** Diffuse indirect = [probe volume](#probe-volume) x
  [contact occlusion](#contact-occlusion). Per-light `indirect` scales bounces;
  `scene_set_indirect` (`Bounce_Light`) scales volume/sky output at read time (probes gather
  unscaled so edits show immediately).
- **Deterministic sampling:** Probes, contact occlusion and direct light use fixed patterns with no
  per-frame random directions/lights, no screen-space GI history, no SSR/ReSTIR.

### BVH and acceleration structures

- **Software BVH (`render/bvh.odin`):** `std/spatial` SAH `bvh_build`, nearest-first compute
  traversal, early shadow exit, watertight triangle test.
- **BLAS / TLAS & ray cuts:** Persistent object-space BLAS per mesh ray cut (`ray_errors`);
  transform/material/visibility edits never rebuild BLAS. `ray_cut_always` is cut 0 (or coarsest
  root cut for streamed meshes); HW builds finer cuts on demand and drops them after `RAY_CUT_KEEP`
  idle frames (pinning traced streamed pages). Batches trace `ray_cut_always`. Ray classes separate
  `RAY_SOLID`, `RAY_SHADOW_ONLY`, `RAY_UNSHADOWED`, and `RAY_SMALL`.
  Native builds retain batch rows in the TLAS input buffer. A dispatch rewrites the span from
  the first changed batch to the last, including batches shifted by a resize. A new buffer or
  a lost membership list requires a full write.
- **Active-tracer-only:** HW RT skips software BVH/TLAS (`tlas_off`); `tracer_settle` builds only
  active tracer pipelines (`_hw` stages use inline ray queries -> Vulkan/Metal;
  [RHI](rhi.md#hardware-ray-tracing)).

### Temporal and denoising

Indirect keeps no screen-space history (only TAA does). `Scene_State.changes` wakes reached probes
for `PROBE_AWAKE`. `render/blackout.odin` warms > 50% volume flux changes over
`GI_BLACKOUT_UPDATES`.

## Contact occlusion

`pass_contact` runs two passes at the lighting rate while GI and the Indirect stage are active.
`contact_ao.comp` (timestamp `contact`) finds the horizon and rays of each point and writes
`Targets.contact_raw` (RG32 uint: normal, bent normal and hidden share), which lives in the
Indirect stage alone. `contact.comp` (`gather`) filters it and gathers the probe light. With
contact occlusion off only `contact.comp` runs, with `MIRAI_GATHER_ONLY`, and the raw target is
not made. Neither has a halo, so every lane of a group works.

Geometry comes from raster depth. `vis_geometry.slang` prefers neighbours of the same visible
triangle and uses the nearest continuous slope at edges or for extension geometry.
Horizon and rays use that plane. The probes are read around the interpolated normal of the mesh
(`vis_geometry_frame`), or a smooth low-poly mesh would show its triangles.
Static row values provide roughness, coat and transmission hints. Only anisotropic points
interpolate the visible triangle's mesh tangent and rotate it by the row's anisotropy angle.
Programs, maps and layer response run at the receiving pixel only.

- **Screen horizon (Screen and Raytraced):** At each lighting point, `contact_horizon` probes
  depth along two lines (12 taps within 0.6 m near / 6% view height), including geometry that
  casts no rays. Screen uses a 3x3 bilateral filter with nine rotations. Raytraced shares a 4x4
  window of sixteen rotations per 2x2 block, weighting the taps separately for each receiver.
  Each 8x8 group loads the 10x10 points either window reaches once, into group memory.
- **Rays (Raytraced contact occlusion):** Two 0.6 m rays attenuate through thin layers.
  Swaying triangles launch rays from their rest positions along the resting hemisphere.
  Outside the volume, rays reach the sky. Keep the darker of rays and horizon.
- **Probe light:** `contact.comp` reads diffuse/specular (and coat) probe light at the point and
  writes `Targets.contact` at points (RG32: occluded irradiance, specular, `light_pack`).
- **Specular occlusion:** The horizon bends the normal away from its highest taps. The same
  filter averages it and the occlusion. Specular and coat light keep the share of their lobe cone
  (at least `PROBE_GLOSS_ROUGHNESS` wide) inside the open cone around the bent normal, relative to
  its share in the open hemisphere (`specular_cone_occlusion`). Open ground keeps it whole.
  Creases and interiors lose the probe light that leaks past near walls. It only darkens, so it
  adds no reflection.
  `light_points.slang` interpolates the 2x2 points on the receiving plane with the direct weights
  (nearest if no point lies on it). `Indirect` runs before `World` and reads the atlases with
  the place they hold (`Ddgi_State.prev_corners`, `ddgi_hold`), so the probes of the frame before.
- **Back side and coat:** Views with thin transmission, a coat or wide layers
  (`pass_contact_layers`) also write the packed back-side irradiance and coat light into
  `Targets.contact_back` (RG32 at points). Stylized and subsurface responses alone use the
  ordinary pair. Only a tap that could raise the horizon needs to check thin transmission.
- **Small instances (<= `SMALL_INSTANCE_REACH`):** `RAY_SMALL` once they have moved since they
  came — seen by contact and direct light, skipped by `MIRAI_TRACE_PROBES` (only the first move
  wakes probes). One that never moved is `RAY_SOLID`: walls made of panels keep the sky out, but
  probes take nothing of its glow (`small_instance` in `ddgi_trace`), which its light gives. Its
  stand-in batch keeps that class (`Batch_Desc.moved`); other batches of small instances are
  always `RAY_SMALL`.

## Probe volume

`render/ddgi.odin`, `shaders/ddgi_*.comp.slang`:

- **Cascades:** `probe_cascades` doubling cascades centered one fine spacing below first window
  view's focus/eye; one distant view adds a second set in the same atlas (shared budget/hit
  cache; `ddgi_transfer.comp` preserves continuing tiles on resize; toroidal scroll). The first
  nested view of the window past the finest cascade takes it (`ddgi_request`). A camera that draws
  into a texture only borrows it, and keeps it `PROBE_FOCUS_KEEP` frames between its images. A
  point reads the set of its nearer focus, and the other until every probe around it is traced.
- **Ray passes:** `ddgi_trace` resolves materials (including Surface program resumes), finishes
  sky and back faces, and hands packed surface hits to `ddgi_light` through `Probe_Work`.
  Physical emission passes through the coat at the ray's angle, using the mesh tangent for
  mapped coat normals. Exposure-relative emission stays out of indirect lighting.
  Both reuse the selected ray dispatch. Lighting traces shadows only for hits that need new
  direct light and gathers bounces for all surface hits. `ddgi_distance` computes the normalized
  distance and its square once per ray and shares both across the probe's texels.
- **Kept hits (`Probe_Hits`):** Probes trace `probe_rays` fixed Fibonacci rays and cache hits;
  `probe_changes_list` retraces only rays crossing moved geometry, relights hits in changed light
  spheres, and re-reads bounces otherwise. Moving casters only affect paths to lamps with
  shadows. Changes to the medium still affect all lamps, including those without shadows.
  A global relight already covers all incident light changes. Only geometry changes need
  entries in the hit history for that update.
  Casters reach it through `Occluder_Changes.probe_boxes` (`PROBE_OCCLUDERS_MAX`), not the few
  boxes the shadow rays of the views read; past either room boxes join. An instance that keeps
  moving joins its earlier entries while the box stays under `PROBE_CHANGE_GROWS` times its size,
  so many movers do not push the history out (`Probe_Hits.lost` retraces whole probes).
  Time-reading Surface programs (`ctx.time`/`frame.time`),
  extension gates, and extension lights are never cached. Volume rays see swaying batches at rest.
- **Convergence & priority (`ddgi_select.comp`):** Newly marked, untraced probes go first.
  While scrolling, visible corrections at least two frames old can claim up to an eighth
  of a saturated budget. Older visible corrections take priority over younger ones.
  Warm-up splits the remaining budget between visible corrections by age and other new probes,
  preferring cells in view for forward blends. After warm-up, new cells outside the view yield
  to woken probes while the volume moves. Significant shifts wake 6 neighbors. Settled
  `PROBE_PASSING` probes back off up to `1 << PROBE_WAIT_MOST` frames.
- **Relocation & reading (`probe_cascade_read`):** Each grid marks, interpolates, and tests
  visibility at its own biased point
  `(0.12 * normal + 0.48 * toward_viewer) * min(spacing, viewer_distance)` so the visibility test
  stays inside its 8-probe cell on every cascade. Bounded cell relocation on traced updates,
  wrapped cosine, floorless Chebyshev, `probe_light_root`, back-plane rejection
  that fades in over 0.2 of the spacing (a hard cut draws a line on round things). Keep both
  weighted
  terms explicit in `probe_weighted_root` (subtractive interpolation can zero tiny weights and
  divide by zero in fog). Forward blends (`translucent.frag`) fall back to sky for untraced
  trilinear corners during warm-up/motion (buried probes get none).
- **Specular:** Gloss tile (`PROBE_GLOSS_TILE`, `PROBE_GLOSS_POWER`) gives soft reflections (never
  sharp clouds/props; explicit mirrors use `plugins/portals` or `use_background`).

## Glass in the indirect

Volume and probe-shadow rays cross glass uncolored ([glass in rays](materials.md#glass-in-rays)).

## Light of each world

`render/world_light.odin` keeps up to `Renderer_Desc.worlds` probe volumes + light scales.
`scene_world(r, world, fresh)` swaps worlds (LRU eviction), preserves returning worlds, cuts
histories, and applies exposure immediately (`world_light_forget` drops hidden worlds). New worlds,
`renderer_reset_history`, and layout changes warm over `GI_WARM_UPDATES` x `PROBE_WARM_BUDGET`;
light-scale changes rescale via `history_scale.comp`. Preview-only shader reloads keep probes
intact.

## Indirect reference

Test-only path tracer (`render/reference_test.odin`, `render/testdata/gi_reference.comp.slang`)
replacing `Indirect` with `Gi` (`Targets.gi_given`, [pipelines](views.md#render-pipelines)):
`GI_REFERENCE_PATHS` cosine paths/px/frame, Russian roulette from bounce 3 to
`GI_REFERENCE_BOUNCES`, resetting on camera/settings/scene change
([measuring GI](verification.md#measuring-gi)).

## Sky and sun

`shaders/include/scene.slang` reads enabled `Sky` (disabled = black):

- `Sky.luminance` (nits) scales gradient or equirectangular BC6H `Sky.image` (sun painted out;
  transitions blend `sky_from`/`sky_from_map`).
- **Sky programs (`render/sky_program.odin`, `//! mirai sky Name`):** `Sky.material` bakes via
  `sky_bake__<Name>.comp` into a mipped `SKY_BAKE_WIDTH` RGBA16F equirect slot (rebaked on param
  change or sun turn > `SKY_SUN_TURN` when `abi.Program.sun` is set; 2 slots blend changes; lit
  `atmosphere` still takes precedence; no per-frame `time`).
- **Helpers & background:** `sky_radiance`, `sky_irradiance`, `sky_seen`, `sun_light(position)`.
  `use_background` overrides `sky_shown`/`sky_reflected` while `Sky` keeps lighting (suppressed
  under lit atmosphere unless `background_over_air`; `background_image` without `use_background`
  reports `render.sky_background`). `View_Volume.sky_scale` of the view of the game
  (`Environment.sky_dimmed`) scales `sky_radiance` and `sky_irradiance`, probes included, and never
  `sky_seen`: each change lights the probes again.

### Atmosphere

`air.slang`, `render/air.odin`: Hillaire 2020 physical air (`Sky.atmosphere`, `AIR_EARTH`, requires
enabled `Sun`). Lazily builds unit-sun transmittance/multi-scatter (`air_frame`) and per-view sky
row (`air_view`); `Sun.illuminance` is ground-overhead; `sun_light` applies altitude transmittance +
horizon cut; `Targets.aerial` (`air_aerial.comp`) applies in composite, glass, and blends.
