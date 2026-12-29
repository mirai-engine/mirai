# Lights and shadows

## Local lights

- **Geometry & units:** Evenly lit spheres of `radius` (`Point_Light`, `Spot_Light`; 0 = min
  radius), capsules (`length` along +X), or rectangles (`size`, aim -Z). Points/spots ignore entity
  scale; rectangles are the entity's unit square
  ([components](../../mirai-gameplay/references/libraries.md#render)). Color ignores mesh tint; a
  smooth window zeros intensity at `range`.
- **Analytic shading:** Horizon-clipped sphere diffuse (Snyder; Lagarde-de Rousiers), nearest-point
  sphere and capsule specular with energy-normalized widening (Karis). Rectangles light the
  isotropic base and the coat through the GGX linearly transformed cosine (Heitz et al. 2016,
  `ltc_rect`) in opaque shading (`MIRAI_RECT_LOBES` in
  `direct_samples` and `vis_shade`). Blends, glass, particles, media and probes keep the nearest
  point. Rectangles use the 64x64 half-float table of `render/ltc_ggx.bin` in `LTC_TEXTURE`,
  with the DFG albedo and its energy for Fresnel. Spots fade
  smoothly from `inner` to `angle` (`inner == 1` hard edge, packed in `Gpu_Light.size.z`).
- **Projected textures (`Spot_Light.texture`, `Rect_Light.texture`):** Multiplies light color
  across cone (`texture_axis` +X) or rect face (overrides `Light_Emission`, whose slot is by default
  the one that emits; points ignore). Evaluated once in `light_contribution` across direct, media,
  glass, overlays, probes, particles, and portals (spots blur by `shading_footprint` on view
  surfaces; grouped tree nodes treat as white; no residency feedback).
- **Shares (`indirect`, `scattering`):** Packed in `Gpu_Light.axis.w`, flux-weighted in
  `Light_Node`; direct view light ignores them; 0 skips probes/media completely.
- **Lamps & shadowless:** Shadow rays stop before the light sphere so lamp housings do not
  self-shadow; light-gathering rays treat tightly enclosing emissives as the light (`hit_on_light`).
  `shadowless` lights skip maps, cuts and rays (`SUN_UNSHADOWED` for sun) and enter the
  shadowless tree. All local lights are CPU-owned and stateless (no reservoirs/history).
- **Dynamic lights (`frame_dynamic_lights`, `pass_dynamic_lights_copy`):** Up to
  `DYNAMIC_LIGHTS_MAX` (512) shadowless GPU point lights (e.g.,
  [particle lights](../../mirai-world/references/vfx.md#particle-lights)) appended to `SLOT_LIGHTS`
  past `light_capacity` after a count header. Zero cost when unrequested
  (`frame.dynamic_lights` == 0, from the second frame without a request); copied in `Simulate`
  (prior-frame passes see previous frame).
- **Grid of dynamic lights (`dynamic_lights.comp`, `dynamic_lights_lighting`):** After `Simulate`
  one group hashes each light into the cells its sphere meets at the level whose side
  (`DYNAMIC_LIGHT_CELL` 0.25 m x 2^level) first holds its range (<= 27 cells, once per bucket of
  `DYNAMIC_LIGHT_BUCKETS`). A point reads one bucket per occupied level, so lights far apart never
  cost the space between. Sprites, `particle_light`, media, probes, glass, back faces and list
  overflows read it. The grids follow the dynamic lights in `SLOT_LIGHTS` (from light
  `frame.dynamic_lights.w`, adding no binding): a word says which of two is this frame's; the build
  writes over the older one, so the other stays the previous frame's: `lights_moved_near` and fog
  reuse invalidate only cells a dynamic light reaches now or reached then.

### Capsules and rectangles

- **Capsule (`length`, `axis`):** Swept sphere segment, horizon-clipped irradiance (Picott).
- **Rectangle (`size`, `direction`, `axis`):** Emits along -Z (`axis` = right from lit side); exact
  horizon-clipped polygon irradiance (Arvo), tinted by `texture` or `material` emission.
- **Units:** Candelas for spheres/capsules/spots; nits for rectangles ([units](display.md#units)).

### Light tree

`render/light_tree.odin`:

- `light_tree_build` partitions omni vs directed lights and 4x reach classes, then builds PBRT-v4
  SAOH (`SLOT_LIGHT_TREE`; `light_node_opens` guards malformed links) with aggregate sphere bounds,
  min/max range, and orientation cone (Conty Estévez & Kulla 2018; `node_aims` prevents downlight
  ceiling leaks).
- **Shadowless tree (`light_tree_shadowless`):** Appended after shadowed tree (empty shadowed root
  = `LIGHT_NODE_NONE`); evaluated without rays via tile [lists](#lists-of-a-cell) or directly.
- **Reach (`light_reach`):** Nodes and grid cells take a light as far as it gives
  `LIGHT_REACH_LUX` (2.5e-4 lx), at most its range, so a dim light of huge range costs what it
  lights. The falloff keeps the range. Lights with an image keep their range. Views drop pools of
  light under `instance_min_pixels` across (`light_pool_shown`); probes and media do not.
- **Updates:** Same count/classes refit incrementally (`scene_light_update`, `light_tree_refit`,
  full rebuild past `LIGHT_REFITS_MAX` or `LIGHT_TREE_REFIT_SLACK`); structural changes bump
  `light_revision`.

### Unshadowed light of a pixel

`local_lighting` / `lights_estimate` represent a group as a sphere when bounded error is small vs
total light (blending smoothly; nearby groups always open), capped at `LIGHT_WALK_MAX` nodes
(LIFO, restarting priority-ordered only on overflow) for constant cost at any light count.

### Lists of a cell

`light_lists.slang`, `render/light_grid.odin`, `light_grid.comp`:

- Each listed lamp has a single index, in tree order. A pixel evaluates its own material,
  normal, cone, range and requested share once per lamp. When a list exceeds its capacity or
  the global word pool, the whole cell uses the bounded tree walk. `Stats.light_lists.walked`
  counts such cells. A partial list is never shaded. Opaque forward fragments, blends, overlays
  and glass points (`MIRAI_LIGHTS_EACH`) take each light of such a cell that reaches them
  by itself instead (`lights_each`): exact, one copy of the lobes and no walk of groups to
  compile, at a cost that grows with the lights that reach the point.
- Each cell of the [light grid](#direct-light-of-a-view) lists, over its box and every normal,
  the shadowless lights in `light_grid.comp` Count (one walk per cell sizes, allocates and
  writes it; Fill only builds shadowed tables and is skipped without them), only when a light
  changes (a shadowless refit restales the grid). Words live in
  `Scene_State.light_grid_lists` (R32, `LIGHT_GRID_LIST_WIDTH` across: empty and walk lists, a
  header per cell, then lists), capped at `LIGHT_GRID_WORDS_MAX`. The view supplies the same
  `frame.light_grid` and `frame.light_cells` to the sampling table and to `grid_lights(position)`.
  The first pass that needs the grid fills it. Visibility shading, glass points, forward blends,
  overlays, probe hits and fog read one list texture across views. Each lamp contributes its own
  share for bounces or scattering. `grid_lights_lighting` adds GPU lights from their own hash
  grid.
- **Forward blends (`translucent.frag`):** Lit blends and the glass past the glass layer
  (`Translucent_Lit`, constant `lit`) take up to `min(light_budget, TRANSLUCENT_LIGHTS)`
  brightest lights of the same grid unshadowed and the sun from 1 map texel, tracing no ray
  (`MIRAI_NO_SHADOW_RAYS`, no hardware variant).

### Cutoff of a point that traces its own rays

Isolated points (glass, overlays, diffuse-transmission back faces, probes) run `light_cut` up to
budget (`light_budget`, `PROBE_LIGHT_BUDGET`, max `LIGHT_CUT_MAX`), tracing 1 BRDF-importance-
sampled ray per cut group. Lit particles sum omnidirectional unshadowed estimates of both trees.

## Shadows

- Sun levels use a fixed world-space filter width bounded in level texels; local shadows soften
  with light extent and take no atlas space.
- Portal samples trace two segments (surface -> opening, transformed opening -> light); occlusion
  on either hides the sample.

## Direct light of a view

The [direct pass](frame-graph.md#passes) prepares the light grid and sampled shadow points.
Visibility shading evaluates the final direct light for the current pixel in `vis_light.slang`.

- **Sun.** Shading samples the atlas at the receiver with its final normal, including the
  sun-facing side of a transmitting leaf. A contact shadow adds five full-resolution depth
  samples over at most 24 pixels or 0.25 m. The atlas needs no intermediate light targets.
  Extensions declare `.Shadow_Atlas` and bind it with `erender.pass_resource`.
- **Grid.** World cells list reaching shadowed lights (alias table past `DIRECT_FEW`) and
  [shadowless lights](#lists-of-a-cell). The GPU rebuilds them when lights change.
  Shadowless lights use full material shading per pixel, with the same list on both sides.
- **Shadow rays.** Local shadow casters, extension lights and sun receivers outside atlas
  coverage (orthographic or nested views) require sampled points. With `detail_rays`, thin
  sheets also trace through intervening leaves. The grid bounds the work per point by
  `direct_samples`, independent of the number of lights.
- **Receivers.** A point covers 2x2 pixels at half resolution, otherwise one pixel. Each
  weighs its lights by the interpolated normal of the mesh (`vis_geometry_frame`) and its
  rays leave the geometric plane: weights by the plane light each triangle as flat. It takes
  constant row transmission, without material programs or texture lookups. Hardware traces inline in
  `direct_samples`. Software shares blockers from `direct_rays` across 2x2 points.
  Extension lights trace both segments.
- **Reconstruction.** Deterministic sampling distributes weighted lights over a 3x3
  pattern. `direct_points` filters visibility within that footprint. Each pixel applies
  its own reflectance to the gathered estimate. A movement flag in alpha travels with
  the points for temporal rejection.

## The shadow atlas

One D32 atlas per view drawing sun levels, sized to the levels `Settings.sun_distance` reaches
(`shadow_atlas_shape`: Low 6 levels 24 MiB, Medium 8 / 32 MiB, High 9 / 36 MiB, Ultra 10 / 40 MiB,
0 = all 12 / 48 MiB; each `Shadow_Map.rect.w` packs the atlas size). Sun-only, redrawn every
frame from camera + sun + this frame's depth (zero temporal state):

- **Levels (`shadow_sun_levels`):** Up to `SHADOW_SUN_MAPS` doubling squares around the eye
  reaching scene, far plane, and `Settings.sun_distance` (128/512/1024/2048 m). World-texel-snapped
  (never origin-snapped, never view-rotated); casters closer to sun flatten at near depth.
- **Picking (`sun_pick`):** Selects finest level by cross-light distance (`sun_across`), blends
  over outer `SHADOW_LEVEL_BAND` with growing bias (`Sun_Pick.grow`); past last level sun is
  unshadowed.
- **Receiver mask (`shadow_receivers.comp`, `shadow_receivers_record`):** Before the cull, marks
  per level the 16x16 squares receivers read: every depth pixel at its `sun_pick` level (+ band
  level) grown by `shadow_filter_reach`; CPU boxes of visible glass/forward blends
  (`shadow_receivers_box`); and, when a node or extension pass uses `.Shadow_Atlas` (fog,
  particles), the air along view rays: per 32 px pyramid texel, its cone to 1.25x the farthest
  depth around it, below the scene top under a sun above, as the farthest reach per turn around
  the eye. A level nobody reads draws nothing. When the boxes cover all squares of all active
  levels, skip the depth and air dispatches. They can only add squares.
- **Independent cull & raster (`shadow_maps.comp`, `shadow_clusters.comp`):** Culls by level
  volume, caster size > `shadow_caster_texels` (1 texel, 1.5-2 in coarse levels), view-frustum shadow projection
  (`shadow_unseen_by_view`), inner finer-level coverage (`sun_level_inner`) and the receiver
  mask (`shadow_received`) — never by the camera depth pyramid as an occluder (off-camera casters
  still cast shadows). `raster_vertices` also drops a placed triangle if all its candidate
  texels lie inside the finer levels with filter room to spare (`shadow_inside_inner`).
  Overflow drops casters for 1 frame
  and grows lists. Closed meshes (`MESH_FLAG_CLOSED`) without a mask draw only faces toward the
  sun (the first face a light line meets, so the depth is unchanged); open or tested ones draw
  both.
- **Reading (`sun_level_seen`).** Use 4 to 12 spiral taps rotated by screen pattern over a world
  disc (`sun_radius * SHADOW_SUN_SOFT`, clamped `SHADOW_SOFT_MIN..MAX` texels, normal + slope
  offset, no blocker search). Read `Shadow_Stats` through `engine.status` with `detail:true`
  to include `shadow_maps`.
- **Reference & motion:** `render/reference_test.odin` substitutes unbiased stochastic rays;
  `Scene_State.occluders` / `Gpu_Frame.moved` flag `occluder_changed` so TAA and `fog` drop stale
  history.

## What sways in the maps

- Swaying batches (`Batch_Desc.sway`, `batches_wind`) and vertex-program batches sway in sun
  levels whose texel is narrower than half the sway reach (`shadow_map_moves`); coarser levels draw
  at rest.
- **Rest-space coherence:** Rays and probes see batches at rest. `rest.comp` writes sway offset for
  batch pixels. The depth check rejects stale offsets. Impostors reconstruct the rest point in
  the fragment shader. Rays, contact occlusion, reflections and probes query from rest
  positions while sun maps query swayed positions.
