# Foliage

Plugin `foliage` (`Runtime`, `Editor`, `Shaders`; depends on `pcg` and `physics`): rendering and
physics sink for CPU-placed `Pcg_Graph` cells (Macro/Meso tiers) via
[instance batches][batches] plus one static body per cell. Plants are meshes at every distance: they
take the [chain levels](../../mirai-rendering/references/scene.md#scene-and-instances) of any mesh,
with no impostors, crowns, distance cut or fade of their own.
Source rules, paint, zones, and ground caches belong to `plugins/pcg`.

[batches]: ../../mirai-rendering/references/scene.md#instance-batches

## Entity and looks

- Entity with `Pcg_Graph{source=.pcg}` and `Foliage` (`@(component,far)`) draws generated cells in
  `pcg.graph_frame` (missing graph reports `foliage.graph`; optional `Volume` bounds placement).
- `Foliage{wind, flutter, shadows, rays, preset}` configures mesh layers. Prefab layers draw each
  `Mesh_Renderer`, sway via root `Foliage_Sway`, and collide via prefab colliders (or mesh hulls),
  so promoting an instance spawns an identical prefab.
- `looks_make` builds one `Look` per source layer; cells rebuild when `pcg.Pcg_Generated` cell
  `revision` changes.

## Drawing

- `foliage_render` (`late`, `end`) draws 1 batch/cell/layer/prefab-part/block (max
  `BLOCK_INSTANCES`) in `Foliage_Resident` (`life="world_host"`, freed in `foliage_release`).
  Rebuilds only on cell revision, marks, bands, frame, looks, `batches_epoch`, or asset change;
  stable frames do zero work.
- **Atomic cell versions**: `Cell_Next` stages hidden blocks nearest-first within
  `INSTANCES_A_FRAME` (one cell partly open in `Build_Work.open`), keeping unchanged blocks via
  `batch_print`, and swaps whole via `cell_show` (`batch_publish`) once ready so versions never
  mix. Input changes cancel (`cell_next_cancel`). A staging or allocation failure cancels the whole
  version atomically (`cell_next_refuse`, reporting `foliage.{batch,memory}`) and backs off
  `REFUSED_WAIT`..`REFUSED_WAIT_MAX` frames (reset on input change) so broken cells never starve
  other cells.
- `placed_group` retains draw-order point IDs so `foliage_picked(resident, batch, index)` resolves
  the visible `pcg.Pcg_Instance` even while a newer cell version prepares.
- **Interchangeable instances**: a Meso `Scatter` layer that is `filler` and does not collide
  gives its batches `Batch_Desc.group_spacing` (`Look.spacing`), and `group_scatter` groups its
  instances in Morton order. The renderer's group LOD keeps fewer of each group as their spacing
  shrinks below 20 px from the player, at least one, and spreads the kept over the ground of the
  rest. The layer `cull_distance`, `fade_distance` and `impostor_distance` of a `.pcg` have no
  effect on foliage.
- Prefab shear/mirror error > `PREFAB_ERROR` reports `foliage.prefab_transform`; unreadable or
  meshless prefabs report `foliage.prefab`.

## Micro scatter on the GPU

`Micro` layers (grass, pebbles, flowers) scatter purely on GPU via `engine/render` (`micro.odin`,
`Foliage_Micro`, `life="world_host"`; headless skips work/memory):

- **Tiles**: `Scatter` `Micro` layers placing a `.mesh` (prefabs/Cascade/Grammar report
  `foliage.micro`). Tiles near the sources whose ground tile is read and whose cell is placed stay
  resident, the nearest `MICRO_SLOTS`, sharing `Pcg_Ground` tiles via `pcg.source_reach`.
- **Generate once**: keyed by `(graph_key, ground_rev, occupied_hash, candidates)`; regenerates up
  to `MICRO_TILES_A_FRAME`/frame via `foliage_micro_gen.comp` (`Simulate`), compacting survivors
  with atomics (no readback). `Generated_Cell.occupied` pre-suppresses Macro/Meso footprints so
  felling a tree does not sprout grass at its stump.
- **Draw**: each look uses one GPU-filled [batch][filled] (`batch_reserve`, kind `Grass`);
  `foliage_micro_fill.comp` (`Instances`) culls tiles against the view and writes the instances
  as placed. A layer that does not collide sets `group_spacing` to `1/sqrt(density)`, so the same
  group LOD thins it with distance. Micro meshes skip picking.

## Wind

- `volume.Wind` drives the [vertex hook][hook] (`foliage_vertex.slang`, `foliage_sway.slang`):
  vertex color R = bend, R x G = flutter. Crossing gusts (`foliage_gust`) and turbulence stay
  bounded inside `hook_reach`/`shadow_sway`, reading whole multiples of per-instance `foliage_beat`
  so motion vectors match. The camera culls grow each instance and cluster box by
  `foliage_reach`: how far the current lean of its plant (wind within `wind_distance`, trample
  within the field) moves its highest point; `hook_reach` is the cap.
- Wind fades over the last quarter of `Settings.wind_distance` (`GRAPHICS_WIND_DISTANCE`:
  30/60/120/250 m; off = 0). Shadow casters `>= SHADOW_SWAY_HEIGHT` sway in sun cascades where
  motion exceeds texel size; rays always hit foliage at rest ([what sways][sway]).
- `Foliage_Sway` on standalone `Mesh_Renderer` entities draws via the same hook
  (`Drawn_Elsewhere`, batched per 64 m `SWAY_CELL`). `Foliage_Bender` stamps `Foliage_Trample`
  around the first streaming source.
- Outside that field, `foliage_reach` bounds view and shadow boxes by wind alone using the box
  height above the pivot and the turbulence and flutter allowance in `hook_vertex`. Beyond wind
  range too, it uses the rest box. The field can be far from the eye in another view.

[hook]: ../../mirai-rendering/references/views.md#extension-hooks-and-constants
[filled]: ../../mirai-rendering/references/scene.md#instance-batches
[sway]: ../../mirai-rendering/references/lights.md#what-sways-in-the-maps

## Collision

- `foliage_physics` (`fixed`, after `physics_prepare`/`pcg_update`, before `physics_places`,
  skipped during `time.resimulating`) creates one [owned static body][owned] per cell (shape user =
  `Placed.id`). Both `Foliage_Physics` and `pcg.Pcg_Ground` copy with the World so Play copies do
  not rebuild bodies or re-probe ground.
- Every kept cell collides regardless of detail, built nearest `scene.Simulation_Sources` first
  (`PHYSICS_INSTANCES_A_TICK`/tick). Pure suppressions destroy only removed shapes
  (`cell_only_lost`); other edits rebuild the cell. Errors report `foliage.collision` /
  `foliage.physics`.

[owned]: ../../mirai-physics/references/engine.md#owned-bodies

## Play: take out, promote, mark

- Prefab root `scene.Interactable` or `foliage_interactable_set` exposes per-plant interaction
  points resolved via `foliage_interaction_find(target, instance)`.
- Removal (`pcg.pcg_suppress_request`) and promotion (`foliage.foliage_promote`) write replicated,
  rollback-safe `pcg.Pcg_Suppressed`. Marks (`foliage.foliage_mark`, e.g., burnt/wet) store in
  replicated `Foliage_Marked` pages keyed by entity `Id` (overflow -> `foliage.requests`, missing
  `Id` -> `foliage.mark`). Hit lookup: `foliage.hit_of(phys_state, hit)`.

## Editor

Editing lives in `Pcg_Graph`. `foliage_cells` inspection mode outlines generated cells near the
view. Read-only `foliage.query` (`mirai rpc describe foliage`) settles the graph and lists layer
counts and instances in a box.
