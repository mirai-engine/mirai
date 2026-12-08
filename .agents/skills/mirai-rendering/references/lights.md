# Lights and shadows

## Local lights

- **Geometry & units:** Local lights are evenly lit spheres of `radius` (`Point_Light`,
  `Spot_Light`; 0 uses a minimum radius), capsules (their `length` along `+X` of the entity), or
  rectangles. All aim along `-Z`; points and spots never read the entity scale (`sphere_desc`),
  so a child keeps its own, while a rectangle is the unit square of its entity
  ([components](../../mirai-gameplay/references/libraries.md#render)). Color is independent of
  entity mesh tint; a smooth window zeros intensity at `range`.
- **Analytic shading:** Diffuse uses horizon-clipped sphere irradiance (Snyder; Lagarde-de
  Rousiers); specular uses nearest-point sphere approximation with energy-normalized lobe
  widening (Karis). Spots shine whole within `inner` of their half-angle `angle` and fade
  smoothly (`spot_fade`) to its edge; `inner` 1 is a hard edge. It travels in the top byte of
  `Gpu_Light.size.z` with the right of a projected texture (`light_spot_bits`).
- **Projected textures (`Spot_Light.texture`, `Rect_Light.texture`, `Light_Desc.texture`):**
  Multiplies light color across the cone (`Light_Desc.texture_axis`, +X) or rectangle face
  (overrides `Light_Emission`); point lights ignore textures. Evaluated once in
  `light_contribution` for direct, fog/media, glass, overlays, probes,
  particles, and portals (spots blur by `shading_footprint` on view surfaces; sharp elsewhere;
  grouped tree nodes treat textures as white). Stored in `Gpu_Light.size.w` with
  `GPU_LIGHT_TEXTURE` (or rectangle material row); no residency feedback
  ([residency](materials.md#residency-by-sampling)).
- **Shares (`Light_Desc.indirect`, `scattering`; `Sun_Desc`):** Packed as two halves in
  `Gpu_Light.axis.w` (`light_shares`) and averaged weighted by flux in `Light_Node.indirect` /
  `scattering`. Direct view light ignores them; 0 skips probe walks/cuts and media completely.
- **Lamps & emissives:** Shadow rays stop before the light's sphere bounds so lamp housings cast
  no self-shadow. Light-gathering rays treat emissive instances tightly enclosing a light as
  that light (`hit_on_light`) to prevent double counting. Emissives without lights bounce via GI.
- **Shadowless (`Light_Desc.shadowless`, `Sun_Desc.shadowless`):** Skips shadow maps, grid,
  cuts, and rays (`SUN_UNSHADOWED` for sun); routed to the shadowless tree.
- **CPU-known, stateless:** No light reservoirs or history — changes apply immediately. The
  lights of the scene are scene-owned on CPU, so trees, grids, and the tiles of the
  [atlas](#the-shadow-atlas) persist while they stay still. Shadow maps and the light grid skip
  lights that are off (power 0).
- **Dynamic lights (`frame_dynamic_lights`, `pass_dynamic_lights_copy`):** Up to
  `DYNAMIC_LIGHTS_MAX` (512) shadowless point lights an extension writes on the GPU each frame
  (the lights of [particles](../../mirai-world/references/vfx.md#particle-lights)), with no tree,
  no CPU copy and no slot of their own: they live in the tail of `SLOT_LIGHTS`, past
  `light_capacity`, a header (count, then the box of what they reach as order-preserving uints,
  `dynamic_light_order`) and then a `Gpu_Light` each in render units. `frame.dynamic_lights`
  gives the header, the most and the first; 0 without a request (zero cost; the `unlisted`
  constants stay). A copy in `Simulate` fills them; passes before it see those of the frame
  before (lit particles: one frame late), and `dynamic_lights_settle` empties the header when
  the last frame did not copy them in this world and origin. They light what the shadowless lights
  light (`dynamic_lights_lighting` in `shadowless_lighting`: probes, media, glass, overlays, lit
  particles), enter tile and blended-cell [lists](#lists-of-a-cell), and mark points inside
  their box as moved (`lights_moved_near`).

```odin
// Game components (engine/render) and low-level Light_Desc:
spot := erender.SPOT_LIGHT_DEFAULT
spot.intensity, spot.range, spot.radius = 8000, 25, 0.1
spot.texture = gobo_tex_id
spot.indirect, spot.scattering = 1, 0.5
spot.shadows = true // false -> shadowless tree, zero shadow cost

rect := render.Light_Desc{
    position = {0, 3, 0}, color = {1, 0.95, 0.9}, intensity = 4000, range = 15,
    direction = {0, -1, 0}, axis = {1, 0, 0}, size = {2, 1},
    indirect = 1, scattering = 1, shadowless = false,
}
```

### Capsules and rectangles

- **Capsule (`length`, `axis`):** Sphere of `radius` swept along a segment; horizon-clipped
  segment irradiance (Picott).
- **Rectangle (`size`, `direction`, `axis`):** Emits along `-Z` (`axis` = right seen from lit
  side); exact horizon-clipped polygon irradiance (Arvo). `texture` or `material` emission tints
  diffuse (distance-filtered) and specular (lobe-filtered).
- **Units:** `intensity` is candelas for spheres/capsules/spots and nits for rectangles
  ([units](display.md#units)).

### Light tree

`render/light_tree.odin`:

- `light_tree_build` partitions omni vs directed lights and splits by 4x reach class
  (`light_reach_class`), then builds via PBRT-v4 SAOH (`light_bounds_cost`). Stored in depth
  order in `SLOT_LIGHT_TREE`; `light_node_opens` guards against malformed backward links.
- Each group stores aggregate sphere bounds + min/max range (midpoint window, span in error) and
  orientation cone (Conty Estévez & Kulla 2018; `node_aims` bounds spot/rect cone variance so
  downlights never leak onto ceilings).
- **Shadowless tree (`light_tree_shadowless`):** Appended after the shadowed tree (root at
  `shadowless_lights`; empty shadowed root is `LIGHT_NODE_NONE`). Evaluated via
  `shadowless_lighting` without rays from tile [lists](#lists-of-a-cell) in `direct_filter` or
  directly in `direct_lighting` and reference.
- **Updates:** Same count and classes refit incrementally (`scene_light_update`,
  `light_tree_refit`, full rebuild above `LIGHT_REFITS_MAX` or when `light_tree_cost` exceeds
  `LIGHT_TREE_REFIT_SLACK` in `scene_lights_settle`). Structural changes bump `light_revision`
  and upload whole.

### Unshadowed light of a pixel

`local_lighting` and `lights_estimate` traverse the tree, skipping out-of-range groups:

- A group represents its children as a sphere when its bounded error (falloff/cosine curvature,
  horizon straddling, reach spread) is small relative to total light (including sun + shadowed
  light); smoothly blends between represent and open thresholds; nearby groups always open.
- Bounded to `LIGHT_WALK_MAX` nodes per walk (LIFO when budget suffices; restarts
  priority-ordered only on overflow), keeping cost constant per frame regardless of light count.

### Lists of a cell

`render/light_lists.odin`, `light_lists.comp`, `light_lists.slang`:

- Screen tiles build per-frame lists of shadowless tree entries (leaf, always-grouped, or
  maybe-open + subtree) from tile position/normal bounds so pixels sum linearly without walking.
- **Depth split:** A tile whose farthest point is `LIGHT_LIST_APART` (1.25) times its nearest or
  more is two cells split at the geometric middle of those depths, each with its own list (far
  blocks after the near ones, then a row per tile row with each split depth); a pixel takes the
  list of its side (`light_list_of_pixel`), so the edge of what stands before something far
  neither lists nor walks for lights that reach only the background. Demo `lights.scene` with
  its 1024 lights shadowless, Apple M4, High: direct pixels 31.8/34.1 ms split, 33.4/34.8 ms
  unsplit, for 0.08 ms more of lists, the same image (SSIM 1.000); no cost without listed lights.
- **Exact walk equivalence:** Pixels weight list entries with `estimate_node` / `local_node`
  against their own estimate (no tile seams). Bounds use `LIGHTS_GROUPED` conservatively
  (omitting sun/shadowed light). Overflow falls back to per-pixel walk
  (`Stats.light_lists.walked`). Lists assume `LIGHT_SHARE_ALL` (probes/media require
  share-specific estimates).
- **Dynamic lights:** After the nodes, a list holds `LIGHT_ENTRY_DYNAMIC | k` for each dynamic
  light whose sphere reaches the cell and rises over its plane (`cell_dynamic`), taken whole by
  each point; a cell they overflow walks, which sums every dynamic light inside their box.
- **Blended cells (`translucent_draws.comp`, `light_cells.slang`):** With shadowless or dynamic
  lights, per-blended-instance (or subdivided from `TRANSLUCENT_CELLS`) cells hold the shadowless
  list. For shadowed lights, forward blends read the world [light grid](#direct-light-of-a-view)
  up to `light_budget` brightest reaching lights (falling back to `light_cut` past `DIRECT_FEW`),
  shadowed by a single-tap map lookup without tracing rays (`sun_shadow_seen`,
  `light_shadow_seen` with `blended` false). Only a light no map holds at a point reaches it
  unshadowed.

### Cutoff of a point that traces its own rays

- Isolated points (glass, overlays, diffuse-transmission back faces, probes)
  use `light_cut` instead of the view grid: opens highest-need nodes (widest/brightest, spots
  first) up to budget (`light_budget`, `PROBE_LIGHT_BUDGET`, max `LIGHT_CUT_MAX`).
- Each cut group traces one ray to a child picked proportionally to reflected BRDF luminance
  (unbiased `light / probability`).
- **Lit particles ([`vfx`](../../mirai-world/references/vfx.md#passes)):** Sum omnidirectional
  unshadowed estimates of both trees.

## Shadows

- A light a map holds (the sun, and the lights that light much of the view) casts a shadow whose
  border is evenly soft: as wide in the world as the light is (`Settings.sun_radius` over
  `SHADOW_SUN_SOFT` metres, a local light's `radius`), the same near its caster and far from
  it, and never narrower than the texels of its map show. A light that traces rays (small on
  the screen) casts one that softens with the distance to its caster.
- Pixel cost scales with sample budget, not light count.

## Direct light of a view

The `direct` pass ([frame graph](frame-graph.md#passes)) distributes `direct_samples` per point:

- **Light grid (`render/light_grid.odin`, `light_grid.comp`):** World cells list reaching
  shadowed lights (alias table past `DIRECT_FEW`), rebuilt on GPU when lights change. Single
  weight formula in `light_weight.slang` (`light_weight_at`, `node_weight`).
- **Systematic spread:** 3x3 screen-pattern systematic sampling over light weights evaluates
  exact analytic shading once per chosen light times visible sample ratio.
- **Sun:** Points store sun visibility only; pixels evaluate sun BRDF with full-res normals.
  In a view with levels of the sun every point reads them without spending samples; a view
  without them (an orthographic camera) samples the sun as a light.
- **Rays & resolution (`direct_rays`, `direct_samples`):** 1 of 2x2 pixels traces full-scene
  primary rays and shares blockers with neighbors (HW ray queries trace directly).
  `direct_half_resolution` runs 1 point per 2x2 with zero temporal history (no trails).
- **Filter (`direct_points`, `direct_spread`, `direct_filter`):** Averages unshadowed local
  light over 3x3 pattern, filters visibility over blocker-derived penumbra width, then adds
  [shadowless lists](#lists-of-a-cell), [extension lights](views.md#extension-hooks-and-constants)
  (hard rays), and back-side `direct_lighting`, dropped by `DIRECT_FILTER_COMP_NO_LOCAL` without
  local lights (Small Magic, Apple M4, High: direct pixels 0.91 ms with it, 1.19 ms with a
  uniform branch in its place).
- **Diffuse sun transmission:** While the view drew sun maps (`DIRECT_FILTER_COMP_MAPPED`) and
  `Settings.detail_rays` is off (below Ultra light probes), the
  sun through a surface that lets light through takes the sun part of its points, else
  `sun_shadow_seen` on the side the sun is, with no ray: achromatic, without the color of what
  it crosses. Without sun maps it traces `trace_through`. Local lights keep their rays. Small
  Magic, Apple M4, High at 1590x900 (240 frames, twice): direct filter 2.1 ms with maps, 6.6 ms
  with rays (adapted from Bevy).
- **Sun contact shadow (`sun_contact_shadow`):** 5 full-resolution depth steps
  (`CONTACT_SHADOW_STEPS`) toward the sun within 24 pixels and at most 0.25 m, stopping once
  something hides the pixel whole. It reads the full depth, not the depth pyramid, whose
  farthest-depth texels lose the blades that ground grass.
- **Tiles (`direct_maps`, `Targets.direct_tiles`, `abi.DIRECT_TILES_*`):** While a view draws
  maps, `direct_maps` lists the 8x8 tiles with a sampled point, the 16x16 ray tiles over them and
  their 3x3 neighbours (whose blockers `direct_samples` reads) and the 64x64 spread blocks with a
  radius of a point or more plus the neighbour block within `DIRECT_SPREAD_MAX` of their border;
  rays, samples and spread run by indirect dispatch over those alone, bit-exact with all tiles
  (`Renderer.direct_every` lists every ray tile and block for the tests). `direct_maps` writes
  `direct_points` itself; `direct_points` filters only the sampled tiles, into `direct_samples`,
  and copies them back: a point the maps alone light keeps its exact, unfiltered part. A point
  without a surface leaves `direct_points.a = -1`, as the spread does.
- **Shadow maps (`render/shadow_atlas.odin`):** the [atlas](#the-shadow-atlas) of the view: the
  levels of the sun and the tiles of the lights that light much of it. `direct_maps.comp` reads
  them (`shadow_map_seen`); the other lights trace (`direct_rays`, `direct_samples`).

```slang
// Extension pass reading the shadow maps of the view:
#define SUN_SHADOW_SLOT SLOT_PASS5
#define SHADOW_DATA_SLOT SLOT_PASS6
#define MIRAI_LIGHT_MAPS
#include "shadow_maps.slang"
// Odin record callback:
//   erender.pass_surface_read(pass, 5, .Shadow_Atlas)
//   erender.pass_shadow_data(pass, 6)
float vis = sun_shadow_seen(world_pos, float3(0)); // -1 in a view without levels: trace
```

## The shadow atlas

One depth texture a view (`Shadow_Atlas`, `abi.SHADOW_ATLAS` x `SHADOW_ATLAS_HEIGHT`), every map
an ordinary view with its volume and its texel (`Gpu_Shadow_Map`). A frame keeps nothing of the
frame before but the tiles of the lights.

- **Levels of the sun (`shadow_sun_levels`):** up to `SHADOW_SUN_MAPS` squares of
  `SHADOW_SUN_SIDE` texels around the eye, the first `2 SHADOW_SUN_FIRST` metres wide and each
  twice the one before, as many as reach the scene, the camera's far plane and
  `Settings.sun_distance` (the `detail` option: 128, 512, 1024 or 2048 m, `GRAPHICS_SUN_DISTANCE`;
  0: no nearer than those). All are drawn
  again every frame from the camera and the sun alone, so a view that turns, an eye that jumps
  and a sun that turns cost what a still one costs and show nothing of the frame before. A
  level does not turn with the view and moves by whole texels of its own, which lie on the
  world (not on the origin). Along the light every level holds the scene as far as the camera
  sees; a caster nearer the sun is drawn flat at its nearest depth.
- **Picking (`sun_pick`):** a point takes the finest level whose square holds it by its distance
  from the eye across the light alone (`sun_across`), blends into the next over the outer
  `SHADOW_LEVEL_BAND` of what the level holds, and its texel-based constants grow from 1 to 2 over
  the level (`Sun_Pick.grow`) so the levels meet without a line. Past the last level the sun reaches
  a point whole, which the outer band of that level blends into: nothing stands in for the sun's
  shadow there.
- **Tiles of the lights (`shadow_light_tiles`):** a light whose sphere covers
  `SHADOW_LIGHT_SHARE` of the view (and keeps `SHADOW_LIGHT_KEEP`), up to `SHADOW_LIGHTS` of
  them, the most first, takes a tile for each face of the cube around it that it lights through
  or one along its cone (`shadow_light_maps`): six ordinary views, read across their borders
  (`shadow_beside`). A tile is a square of 1, 2, 4 or 8 cells of `SHADOW_TILE` texels
  (`shadow_tile_step`: by the pixels the sphere spans, changed only past `SHADOW_TILE_SLACK`),
  the first free square on the grid of its size (`shadow_cells_fit`) among
  `SHADOW_TILE_COLUMNS` x `SHADOW_TILE_ROWS` cells: 32 tiles of 512, or 5 cubes of them. A
  light the cells have no room for takes the largest step that fits, or waits with rays as the
  lights small on the screen do; no light gives up tiles for another, so none flickers.
- **What a tile keeps:** its casters, until the light or something in its range changes:
  `occluder_changed` and its callers add boxes to `Scene_State.shadow_stale`,
  `shadow_changes_give` hands them to the atlas of each view once a frame, and
  `shadow_light_tiles` crosses those boxes with the spheres of the lights that hold tiles; a
  light nothing touched draws nothing. An eye that leaves its cell of `SHADOW_CULL_STEP` draws
  again the tiles of the lights about a cull distance of a batch away (`shadow_culled`). A
  jump of the origin, a change of `lod_error_pixels` and a masked material that changes what
  it covers draw every tile again.
- **Cull and raster (`shadow_maps.comp`, `shadow_clusters.comp`):** by batch and map, by
  instance, by cluster, into the lists of the raster of the view (`Cull_List.Shadow_Groups`,
  `Shadow_Chunks`, `Shadow_Entries`, `raster_lists.slang`), then one draw of each raster bin
  into the squares of the atlas (`shadow_atlas_clip`). A map draws a caster that reaches its
  volume, is wider than `SHADOW_CASTER_TEXELS` of its texels (`shadow_map_unseen`,
  `batch_widest`), at the detail of its texel (`shadow_map_detail`) and, of a level of the sun,
  casts into the frustum of the view (`shadow_unseen_by_view`) and stands past the square whose
  points take the finer levels (`shadow_level_inside`, `sun_level_inner`): a caster is drawn
  into the level or two around it, not into every coarser one. Never the depth pyramid of the
  camera: a caster behind the eye or behind a hill still casts forward. A list that overflows
  drops casters that frame, counted, and grows.
- **Reading (`shadow_map_point`, `shadow_map_taps`, `shadow_map_seen`):** `SHADOW_TAPS` taps on
  a spiral of even density, turned by a fixed pattern of the screen (`shadow_spin`), over a disc
  of a radius of the world (the light's, or `sun_radius` x `SHADOW_SUN_SOFT`) taken between
  `SHADOW_SOFT_MIN` and `SHADOW_SOFT_MAX` texels; no blocker search. The point is read
  `SHADOW_NORMAL_OFFSET` texels off its surface along its normal and each tap against the plane
  of its surface (`Shadow_Taps.slope`); `direct_spread` evens the taps out over the disc.
  `Gpu_Frame.sun_maps` and `sun_map_rows` expose the levels to later passes
  (`Surface_Source.Shadow_Atlas`, `pass_shadow_data`).
- **Counts (`Shadow_Stats`, `Shadow_Map_Stats`, `shadow_maps` of `engine.status`):** maps drawn,
  instances, clusters, triangles and those narrower than a texel by `Draw_Kind`, for the frame
  and for each level and each light with tiles; `shadow cull` (by batch, instance and cluster),
  `shadow lists` (the vertices placed and the triangles kept) and `shadow raster` are its GPU
  passes.
- **Reference & limits:** `render/reference_test.odin` replaces `Direct` with unbiased
  stochastic rays. `Scene_State.occluders` / `Gpu_Frame.moved` mark `occluder_changed` on
  hit/crossed/moved-light samples so TAA and
  [`fog`](../../mirai-plugins/references/render-plugins.md) drop stale history.

## What sways in the maps

- A batch that sways (`Batch_Desc.sway`, `batches_wind`) is drawn as it sways by the levels of
  the sun whose texel is narrower than half of what it sways now (`shadow_map_moves`,
  `batch_swayed`), its boxes grown by that: they are drawn again every frame anyway. The same
  predicate gates the function vertex of its programs (`batch_programmed_reach`,
  `shadow_map_grown`): below half a texel the level draws it at rest (program slot 0). The tiles
  of the lights, which are kept, draw the instances of a batch at rest (`SHADOW_ENTRY_REST`).
- **Rest-space coherence:** Rays and probes see batches at rest. `rest.comp` writes sway offset
  of the pixels of batches only; the others keep a stale texel that the depth stored with it
  rejects (`pixel_rest` in `gbuffer.slang`, `FRAME_FLAG_SWAY`; impostors use `pass_rest_write`) so
  shadow rays, contact occlusion, reflections, probes and the tiles of the lights query from
  the rest position while the levels of the sun query the swayed position (`shadow_place`).

```sh
# Focal CPU and GPU tests for lights, trees, lists, and shadow maps:
mirai test render a_light_keeps_the_texture_it_projects_in_its_record --no-gpu
mirai test render render_sun_shadow_is_ray_traced render_many_lights_match_their_reference
```

- **Focal GPU tests (`render/render_test.odin`):** `render_sun_shadow_is_ray_traced`,
  `render_a_soft_shadow_is_as_wide_far_from_its_caster_as_near_it`,
  `render_soft_shadow_leaves_with_its_caster`, `render_a_wider_light_casts_a_softer_shadow`,
  `render_an_edge_takes_no_light_from_the_face_beyond_it`,
  `render_a_low_sun_shows_no_line_between_levels`,
  `render_the_levels_of_the_sun_are_whole_in_the_frame_the_view_or_the_sun_changes`,
  `render_a_moving_view_draws_as_much_of_the_sun_as_a_still_one`,
  `render_the_tiles_of_a_light_are_drawn_again_only_when_something_in_its_range_changed`,
  `render_a_caster_the_camera_cannot_see_shadows_what_it_can`,
  `render_a_caster_is_drawn_into_the_levels_around_it_and_shades_far_along_the_light`,
  `render_a_list_of_the_maps_without_room_grows_and_gives_what_one_with_room_gives`,
  `render_shadow_maps_follow_what_moves_in_its_frame`,
  `render_shadow_maps_follow_a_pose_in_its_frame`,
  `render_a_swaying_batch_shades_where_it_is`,
  `render_a_batch_casts_no_shadow_past_its_cull_distance`,
  `render_an_origin_jump_gives_what_whole_maps_give`,
  `render_a_light_without_shadows_lights_through_what_holds_it`,
  `render_a_mesh_without_shadows_lets_the_sun_through`,
  `render_many_lights_match_their_reference`,
  `render_lights_that_few_reach_at_a_time_are_each_lit`,
  `render_groups_of_lights_give_what_their_lights_give`,
  `lights_color_their_light_by_their_image`.
- **Focal CPU tests:** `a_light_keeps_the_texture_it_projects_in_its_record`, and of the atlas
  (`render/shadow_atlas_test.odin`):
  `the_levels_of_the_sun_lie_on_texels_of_the_world_around_the_eye`,
  `the_tiles_of_the_lights_take_their_cells_whole_and_give_them_back`,
  `the_step_of_a_tile_changes_only_past_its_slack`,
  `a_light_takes_a_map_for_each_face_it_lights_through`.
