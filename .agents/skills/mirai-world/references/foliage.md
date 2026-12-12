# Foliage

Plugin `foliage` (`Runtime`, `Editor`, `Shaders`; depends on `pcg` and `physics`). The rendering
and physics sink of what a `Pcg_Graph` places on the CPU (Tier 1: Macro and Meso layers): draws the
cells the graph generated via [instance batches][batches] and [impostors](#far-impostor-and-crown),
and collides with one static body per cell, without one entity per instance. Where and what is
placed (layers, paint, rules, zones, ground) is the `.pcg` source of the graph (`plugins/pcg`);
the foliage keeps no source, ground cache, scatterer or per-instance overrides.

[batches]: ../../mirai-rendering/references/scene.md#instance-batches

## Entity and looks

- An entity with `Pcg_Graph{source=.pcg}` and `Foliage` (`@(component,far)`) draws what the graph
  places, in the frame of its cells (`pcg.graph_frame`: the entity, or the world when anchored). A
  `Volume` on it bounds where the graph places. A `Foliage` without a graph reports
  `foliage.graph`.
- `Foliage{wind, flutter, shadows, rays, preset}` gives how the layers that place a **mesh** sway,
  cast shadows, are seen by rays and collide (hull `preset`). A layer that places a **prefab** draws
  its `Mesh_Renderer`s (their `shadows`), sways by the `Foliage_Sway` of its root (`prefab_sway`),
  and collides as its colliders (or the hulls of its meshes without any): promoting an instance
  spawns that same prefab, which looks, sways and collides the same.
- `looks_make` derives one `Look` per layer of the source (asset, distances, `filler`, `collides`,
  and `span`/`expected`: the stable-id range and full-cell count of its points). The cells match
  `pcg.Pcg_Generated` cells by coordinate and rebuild on their `revision`.

## Drawing

- `foliage_render` (`late`, `end`) draws 1 batch/cell/layer/prefab-part/block of at most
  `BLOCK_INSTANCES`, stored in `Foliage_Resident` (`host, by_world`, freed in `foliage_release`).
  It rebuilds only on generated cell revision, marks, bands, frame, looks, `batches_epoch` or
  asset change; stable frames prepare nothing. A layer's mesh is resident (`scene.resident`) from
  `RESIDENT_ADMIT` times its reach, so a cell is built while its mesh is still faded out there.
- **Versions**: a cell built again prepares its next version (`Cell_Next`) hidden, with
  `render.batch_stage`, nearest cell first (`Generated_Cell.near`) within `INSTANCES_A_FRAME`
  instances a frame of every part and form (mesh parts, impostors, crowns; points read count
  1/`POINTS_READ_COST`, crown vertices of a cell crown 1/`CROWN_VERTICES_COST`). One cell at a
  time is partly prepared (`Build_Work.open`, its cursor `look`/`at`/`form`); the whole ones wait
  for `render.batch_status`. `cell_show` then swaps the cell in one frame (`batch_publish` of
  every block, impostor block and cell crown with them), so two versions never mix; what the cell
  showed stays until then.
- **Kept blocks**: a block whose content, description and placement print the same
  (`batch_print`) keeps its batch, so a layer that did not change is not prepared again and one
  layer switching to its far form changes no light around the others.
- **Cancel**: a next version whose revision, marks, bands, wind zone or looks changed is let go
  with `batch_remove` (`cell_next_cancel`) and prepared again; what shows is untouched.
- **Refuse** (`cell_next_refuse`): a version is all or nothing. A block `batch_stage` refuses or
  the renderer loses (`.Failed`), a cell crown that cannot be made or shared, impostors without
  memory, or any table or scratch without memory cancel the whole version: hidden blocks and the
  crown leave, and the cell keeps what it showed, its wind zone included (`Cell_Next.zone`), with
  a `foliage.batch`, `foliage.crown` or `foliage.memory` problem. Room for every batch, impostor
  and block scratch is reserved when the version starts, so memory refuses it before any block
  is staged; after that only the renderer and the cell crown can.
- **Retry**: a refused cell gives its turn away for `Resident_Cell.wait` frames: as many as the
  version took, doubled per refusal in a row, within `REFUSED_WAIT`..`REFUSED_WAIT_MAX` (8..256
  frames) and never fewer than it took, so a cell refused forever holds `Build_Work.open` at
  most half of the frames. A change of what it is prepared from (revision, marks, bands, wind
  zone, looks) ends the wait. Measured: a block refused at frame 11 of a 200 000 point version
  frees the turn the same frame, the next cell shows at frame 12, and 300 frames hold 5 tries.
- **Cost** (dev build, Ryzen 7 9700X, 200 000 points = 300 000 instances + 20 000 impostors in
  one cell): 40 frames of at most 10 ms, where one frame took 313 ms. An instance costs 0.3
  microseconds, 0.9 with the software ray tree of its block. `Foliage_Resident_Stats` counts what
  was prepared (`instances`, `impostors`, `bytes`), `kept`, `cancelled`, `refused` and the most
  `frames` a cell took.
- **Impostors at show**: a version's impostors go to the world buffer whole in the frame it
  shows (`impostors_set`, one write of the cell's block); part of them would show two versions.
  They start only in a frame with instances left and cost it 1/`IMPOSTORS_SHOWN_COST` each, so
  that frame prepares less after them. Limit: one cell's impostors are one frame's work, 6 to 30
  ns and 32 bytes each (most when the buffer grows): 0.3 ms and 0.6 MiB for 20 000, 1.3 to 5.9
  ms and 6.1 MiB for 200 000. A buffer that changes capacity is written whole again.
- `placed_group` groups by layer and keeps the point ids in draw order (8 bytes per kept point
  per version, shared across prefab parts). `object_id` names the entity. `foliage_picked` takes
  the resident, batch handle and index within that block. It returns the visible
  `pcg.Pcg_Instance` even while the graph prepares a different set of points.
- **Filler budget**: graphics `detail` (`FOLIAGE_DETAIL`) scales distances and keeps the first
  `span*thin` point indices of each cell of a `filler` layer (`filler_kept`), dropping tail ids.
  Collision never thins.
- **Fade band**: a layer with a cull distance and no fade distance before it (0, or >= cull)
  fades from `FADE_START` of its cull distance (`fade_start`: mesh layers, impostor fade-out and
  Micro looks), never cut whole at once; `0 < fade < cull` is kept as set.
- **Density-modulated LOD**: each cell picks, once when built, a `density_band` per layer from its
  instance count over `expected`; full cells give way to impostors at `DENSITY_LOD_MIN` of the
  distances (`band_scale` on mesh fade/cull and the band's impostor row; `DENSITY_BANDS` rows per
  look).
- **Prefab parts**: shear/mirror error > `PREFAB_ERROR` reports `foliage.prefab_transform`;
  unreadable or meshless prefabs report `foliage.prefab`.

## Far: impostor and crown

Layers with `impostor_distance > 0` and `< cull_distance` (or cull 0) build a far shape (`far.odin`)
per `(asset, frame_size)` (`Kind_Key`) once `render.mesh_renderer_settled` is true. Every world of
the application that shows it holds the same one, frames and crown (`Foliage_Kinds`), so Play
makes none again; the bake job also finds the light its leaves let through:

- **Octahedral impostor**: `render.impostor_capture` renders `IMPOSTOR_GRID`² upper-hemisphere
  frames sized to match the largest instance at `impostor_distance` (`impostor_frame`). Mesh until
  built. Materials compile the `impostor` use through the `program_uses` of the `.pcg` kind.
- **Crossfade & draw**: mesh fades across `impostor_distance`..`+IMPOSTOR_BLEND`; impostor fades in
  with the complementary mask, then out by `fade_distance`/`cull_distance`. One per-world block
  buffer (`Impostor_Draw`) updates only dirty cells; two-phase Hi-Z `Gbuffer` cull
  (`foliage_impostor_cull.comp`). Row of an instance: `slot<<16 | look*DENSITY_BANDS+band`.
- **Crowns & rays**: far cells replace mesh batches with `crown_build` (`Rays_Only`); past
  `CELL_CROWN_REACH` × mesh reach, a cell merges into one `Shared_Crown`, made over frames with
  the steps of `crown_build` (`Crown_Grid`, `cell_crown_add`; `cell_crown_build` runs them at
  once).
- Unloaded sections (`scene.Far_Kept`) draw only far shapes with no physics.

## Micro scatter on the GPU

`Micro` layers (grass, pebbles, flowers) are never placed on the CPU nor collide: `micro.odin`
scatters them on the GPU through `engine/render` alone (`Foliage_Micro`, `host, by_world`, freed in
`foliage_micro_release`). Without a renderer `foliage_micro` returns before any work or memory.

- **Tiles**: a tile is a cell of the graph and a `Scatter` layer of tier `Micro` placing a `.mesh`
  (a prefab, Cascade or Grammar reports `foliage.micro`), resident (`scene.resident`) by its
  `cull_distance` × detail (`MICRO_REACH_MAX` when 0), its `Pcg_Ground` tile is read
  whole and its cell is generated; at most `MICRO_SLOTS`, nearest first. `pcg.source_reach` counts
  `Micro` layers so the ground tiles under them exist: no second ground cache.
- **Generate once**: a tile's key (`micro_tile_key`) is the graph key, its ground tile revision,
  the cell's `occupied_hash` and its candidates; only a changed key regenerates it, the nearest
  `MICRO_TILES_A_FRAME` a frame, keeping its old instances meanwhile. The CPU packet is the ground
  tile heights plus `pcg.micro_samples` (field × paint × ground rule × excluding zones × graph
  `Volume`, 0 where occupied) on `MICRO_SAMPLES`² points; `foliage_micro_gen.comp` (`Simulate`)
  writes only survivors into the slot's block with an atomic count: no readback, no dead points.
  Inputs unchanged since the last frame (`micro_inputs`) skip residency entirely.
- **Occupancy** is pre-suppression: `pcg.cell_generate` rasterizes the radii of every Macro/Meso
  point that stood (`Generated_Cell.occupied`, sources with Micro layers only), so taking a tree
  out never lets grass sprout at its stump.
- **Draw**: each look draws through one [batch the GPU fills][filled] (`render.batch_reserve`,
  `Micro_Batch`: room for what its tiles hold, grown by half when outgrown, shrunk under a
  quarter; its box the union of its tiles' boxes). In the `Instances` stage of each view the CPU
  keeps the tiles whose box it sees within the look's cull distance (`micro_box_seen`), and
  `foliage_micro_fill.comp` (a group row per tile) drops what is past the cull distance, outside
  the frustum or thinned before placing the rest whole, shrinks it between fade and cull
  (`micro_kept`: smooth, each instance starting and ending at a distance of its own within
  `MICRO_SHRINK_APART` of the band, never past the cull distance, so no ring shrinks together) and
  writes it into the batch a wave at a time. The scene's cull, two-phase occlusion, depth buckets,
  visibility raster (masked cards tested, sub-pixel clusters by software) and resolve draw it;
  wind and trampling are the vertex hook of the batches (`hook_vertex`). Micro meshes are not in
  the ray structure, cast no shadow maps and are not picked. `MICRO_COUNTERS` (`render.counters`)
  says what a frame wrote, left out for room, thinned and grew.
- **Thinning by distance** (nothing to set): past `micro_thin_onset`, where the look's mesh at its
  mean size spans `MICRO_THIN_PIXELS` pixels of the view's height, an instance is kept with the
  chance (onset/distance)² of the chance near, at least `MICRO_THIN_KEPT`, by a hash of its place
  (the same ones however the view turns); those within `MICRO_THIN_BAND` of the edge grow from
  the ground (no pop) and the kept ones widen along the ground by `rsqrt(chance)` up to
  `MICRO_THIN_WIDEN`, so distant meadows keep their cover.
- **Far geometry**: a mesh of one cluster gets coarser levels in its DAG on import
  (`geom.CLUSTER_ROOT_TRIANGLES`), so the cut sheds sub-pixel triangles of far clumps.
- **Detail**: filler layers keep `FOLIAGE_DETAIL[0]` of their candidates by hash; distances scale
  by `FOLIAGE_DETAIL[1]`.

## Wind

- `volume.Wind` bends plants about instance origin in the [vertex hook][hook]
  (`foliage_vertex.slang`, `foliage_sway.slang`): vertex color R weights bend (`sway_amount`), R×G
  weights leaf flutter (`flutter_amount`).
- **Gusts** (`foliage_gust`): two crossing waves and slow lulls over the ground, each plant up to
  a quarter cycle apart from its neighbours and swung across the wind by up to
  `FOLIAGE_GUST_ACROSS`; never more than the whole lean, so `hook_reach` holds it. Spatial phases
  go through `origin_phase` and are read in whole turns only.
- **Shape**: `foliage_bend` turns a point by `FOLIAGE_BEND_ROOT` of the lean at the ground up to
  all of it from `FOLIAGE_BEND_WHOLE` m, so blades arc and trees (and their impostors) lean whole.
  `foliage_turbulence` stirs each vertex on its own along, across and up, by `SWAY_TURBULENCE` of
  the lean (wind or trample) and its height, bounded by `turbulence_reach` (centimetres, within
  `hook_reach` and `shadow_sway`); nothing moves at or under the pivot's height.
- **Time**: the per-instance `float4` is lean (xy), flutter metres (z) and the plant's beat (w,
  `foliage_beat`, set while a wind moves it). The hook gets no time of its own: everything
  per-vertex reads whole multiples of the beat, so motion vectors use the same functions.
- **Distance**: `foliage_wind_fade` fades lean, flutter and impostor lean to none over the last
  quarter of `Settings.wind_distance` (frame `cut.z`), set by `Graphics_Settings.wind` and `detail`
  (`GRAPHICS_WIND_DISTANCE`: 30/60/120/250 m). Wind off: 0, and `foliage_wind` gives every zone a
  share of 0, so every shadow is drawn at rest.
- **Shadows**: looks that cast shadows and stand >= `SHADOW_SWAY_HEIGHT` sway their shadows in the
  levels of the sun where they sway more than their texels show (`shadow_sway`, per-cell
  `wind_zone_at`). Rays always meet foliage at rest
  ([what sways][sway]).
- **Swaying mesh entities**: `Foliage_Sway` on a `Mesh_Renderer` draws an instance of a batch via
  the same hook (`foliage_sway_render`, `Drawn_Elsewhere`), shared by those of one look and wind in
  a 64 m square (`SWAY_CELL`); a scale no instance holds (mirrored, <= 0, past a half float) gets a
  batch of its own with `Batch_Desc.basis`. On a prefab root it is also how a layer that places the
  prefab sways.
- **Trampling**: `Foliage_Bender` stamps `Foliage_Trample` around the first streaming source.

[hook]: ../../mirai-rendering/references/views.md#extension-hooks-and-constants
[filled]: ../../mirai-rendering/references/scene.md#instance-batches
[sway]: ../../mirai-rendering/references/lights.md#what-sways-in-the-maps

## Collision

- `foliage_physics` (`fixed`, after `physics_prepare pcg_update`, before `physics_places`, skipped
  while `time.resimulating`) creates one [owned static body][owned] per generated cell at its corner
  (shape user = `Placed.id`). `Foliage_Physics` copies with the world: its handles name bodies of
  the copied simulation, and a copy without it would build every body twice. The ground cache
  (`pcg.Pcg_Ground`) copies too: without it a copy re-probes the ground and places on coarse
  tiles for a few frames. `foliage.query` `physics_bytes` and `pcg.inspect`
  `ground_bytes`/`ground_total_bytes` say what each copy carries.
- **Every cell the graph keeps collides**, at any detail and whoever looks, built nearest
  `scene.Simulation_Sources` first (`PHYSICS_INSTANCES_A_TICK`/tick); cells past the budget keep
  their old bodies until built. A cell that only lost instances (suppressed) destroys their shapes
  alone (`cell_only_lost`, by `placed_hash`); any other change rebuilds the cell.
- Missing collision shapes report `foliage.collision`; full physics reports `foliage.physics`.

[owned]: ../../mirai-physics/references/engine.md#owned-bodies

## Play: take out, promote, mark

Taking out and promoting are the graph's world rows (`pcg.Pcg_Suppressed`): one mechanism for the
editor and Play, replicated, saved and rolled back. Marks (burnt, wet) are `Foliage_Marked` pages
(`MARKED_PAGE`, `replicated="object"`) keyed by the entity `Id`; `Foliage_Requests` overflow reports
`foliage.requests`, a missing `Id` `foliage.mark`.

```odin
// Harvest on a physics hit, fell a tree as an entity, or scorch nearby plants in a fixed step.
if plant, ok := foliage.hit_of(phys_state, hit); ok {
    pcg.pcg_suppress_request(suppress, plant)   // or foliage.foliage_promote(promote, plant)
}
found := make([dynamic]foliage.Foliage_Found, context.temp_allocator)
if foliage.foliage_in_sphere(&found, blast_pos, 4, data, generated, foliages, graphs, worlds) {
    for item in found {foliage.foliage_mark(requests, item.plant, {0.25, 0.2, 0.15}, 0)}
}
```

## Editor

No tool: editing is the graph's. `foliage_cells` inspection mode (Advanced → Foliage) outlines the
generated cells near the view (green: places, grey: empty). `foliage.query` (read-only) settles the
graph, then lists layers with counts and the instances in a box (layer, cell, id, place, scale).

```sh
mirai rpc foliage.query '{"entity":"Woods","min":[-10,-5,-10],"max":[30,20,10]}'
```

## Verification

- `mirai test plugins/foliage/runtime --no-gpu`: looks, filler and bands, grouping, physics diffing
  and budget, hull rocks, prefab parts and sway, picks, queries, marks, impostor rows and crowns,
  the thinning onset and the tiles a view sees. `blocks_test.odin` builds one cell of 200 000
  points (3 layers, prefabs of 3 and 2 parts, a far form) and logs frames, the longest frame and
  what was prepared and kept: within a frame's instances, shown whole, layers kept, a version let
  go, far forms and the cell crown over frames. It also refuses a block after 29 were staged
  (nothing of the version shows, the next cell takes the turn, the next revision shows whole),
  refuses each memory request of the foliage in turn, heap and frame scratch, over three
  versions of a cell (`Short_Memory`: every frame shows one version whole and leaks no block,
  crown or impostor), and measures the impostors of a version at show.
- `mirai test plugins/foliage/runtime` (GPU with validation): the wind, sway and bender tests of
  `gpu_test.odin` and `bend_test.odin`; micro generation once, drawing through the batch and
  occlusion, and the thinning (kept share, widening, growing, room) read back in
  `micro_gpu_test.odin` (`micro_test.odin`: occupancy, tile gating, headless no-op, no GPU).
- `mirai test plugins/foliage/editor -collection:plugins=<root>/plugins`.
- Live: `mirai session start demo --sandbox`, `scene.open forest/forest.scene`, `foliage.query
  entity=Woods`, and `mirai capture` of `forest` and `foliage_extreme` (its grass is a Micro
  layer) at 200+ frames; `profile.capture` shows the fill as `foliage micro`.
