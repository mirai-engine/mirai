# Current terrain

Two explicit representations (never inferred from collider): **Heightfield Terrain** (`Heightfield`,
open ground + holes) and **Volumetric Terrain** (`Volume`, sparse SDF blocks for caves/overhangs/
digging). Both publish immutable per-chunk meshes with painted layers and share brush intents.

## Entity, source and chunks

A terrain entity carries `Terrain{source, revision, solid}` without `Mesh_Renderer`. Geometry lives
on derived child `Terrain_Chunk{owner, coord, revision, lod, depth}` entities (depth 0 = chunk,
depth > 0 = `2^depth` node; no `core.Id`, not saved). Each chunk sits at `chunk_origin`
(`chunk_place`) so kilometer-scale worlds keep f32 precision. Empty resident chunks retain their
entity for edits.
Children share the source's material slot and inherit owner `Material_Values` color/emission.
`terrain_update` writes `Terrain_Chunk`, `Collider`, `Terrain_Collider` and `phys.Collider_Field`.
It emits new chunk `Transform` and `Parent` via `core.Commands`. Edit uses `Mesh_Renderer`
and `Material_Values`. Play publishes both together in one derived `Generated_Mesh` row.
Inspect it with `include_runtime`.
Reloads follow the registry's `terrain_stamp`. Changing
`Terrain.source` retires old children. Local edits keep unaffected chunk entities.

On the first fixed call of Play each terrain reserves up to twice `Terrain_Settings.chunks`
children, capped at its leaf count. If even the roots exceed the budget they still get one
slot each and a diagnostic reports the shortfall. The opening and current cuts can coexist.
A branch opened later keeps its covering mesh so it can close immediately. A drawing reuses a
child by changing `Generated_Mesh.origin` relative to the child's transform. Unused children
have their `Terrain_Chunk` row off. A restore reattaches the World's own rows. Neither the
camera nor job completion chooses the next entity handle.

## Joining a Volume with a Heightfield

`Terrain.ground` on a Volume references a Heightfield `Id` (`join.odin`):
- The Volume's box cuts virtual holes (`Join_Cut`) in Heightfield chunks/nodes without mutating its
  source (cut chunks stay LOD 0, undisplaced).
- Within `JOIN_BAND` interior samples, the Volume blends toward live Heightfield heights
  (`join_blend`); ground edits rebuild the strip.
- Requires identical cell size, zero relative rotation/scale, aligned XZ samples and interior box;
  otherwise reports `terrain.ground_misaligned`, `terrain.ground_outside`, `terrain.ground_invalid`,
  or `terrain.ground_box`.
- `joins_resident` keeps overlapping chunks resident together. `terrain.create` (`kind:"volume"`,
  `ground`) initializes the Volume aligned and filled with the ground (`source_volume_ground`).
  Joined chunks skip live stroke previews and update on confirm.

## Canonical format

Asset container Fourcc `TERR`, `terrain:Source_Info` (`source.odin`; wrong `VERSION` refused).
- **Paged grids (`grid.odin`):** `field` (Heightfield `PAGE`x`PAGE` heights or sparse Volume
  `BLOCK`^3 `f32` distances clamped to `SDF_BAND_CELLS`, negative = solid), `weights`, and
  Heightfield-only `holes` and `paint`. Volume uses a `Tile` -> slab (`SLAB_PAGES`) sparse
  directory; `grid_settle` collapses uniform blocks. Uniform pages store zero data.
- **File layout & coding (`page_code.odin`):** `<grid>_pages` stores `Page_Run`s referencing
  uncompressed `<grid>_blocks` ranges (with XXH3 hash) for independent range reads. Each page uses
  planar prediction + integer adaptive range coding (heights quantized to `HEIGHT_STEP` on save;
  exact bit preservation in memory/network). Heightfields also store `coarse` and `pieces` tables
  at file front for far nodes without decoding pages, plus authoring edit-layer grids (`edit<n>_*`,
  `edit_under_pages`).
- **Copy-on-write (`shared_make`):** world copies share pages/coarse grids; writers call
  `grid_prepare` / `grid_page_own` before mutating.

## Geometry and collision

- **Heightfield:** one vertex per sample, two triangles matching collider diagonal, full-source
  normals; holed cells omit triangles/picking/collision (nodes use masked `LAYERS_HOLED_MATERIAL`).
- **Volume:** marching tetrahedra with exact vertex welding; far Volume nodes
  extract once at node depth (`VOLUME_NODE_CELLS` window) with full-resolution shared faces so
  neighbors stay crack-free, without building a cluster LOD tree.
- **LODs & stitching:** Heightfield pieces publish renderer cluster levels (chunk borders locked via
  `Chunk_Mesh.locked`), reading `coarse` at `>= node_lod_min` with `Border_Levels` stitching and
  shared boundary normals. Urgent builds publish `bare` first and add cluster levels in
  background.
- **Collision & picking:** solid terrain collides through a collision cover of its own entities,
  apart from what it shows, within `Physics_Settings` slots and
  `Terrain_Settings.collision_distance`; no piece that shows carries a collider. Heightfield
  collider cells pick dominant material for `Collision_Settings.surfaces` friction/restitution.
  In Edit, all chunks retain CPU triangles for picking; in Play none does. `chunk_build` +
  immutable `chunk_publish` serve preview and runtime.
- **Heightfield collision cover (`collision.odin`).** What a Heightfield collides with is apart
  from what it shows and is chosen in each fixed call from the World alone
  (`scene.Simulation_Sources`, bodies, `Terrain_Collider` rows, `Time.tick`, settings): no view,
  `Streaming_Sources`, frame cadence, job timing or thread count changes it. Out of Play the
  sources the editor streams around stand for the simulation sources.
  - *Which nodes* (`grounds_cover`, they cover the terrain once): every chunk of a terrain that
    does not stream, whatever `Terrain_Settings.chunks` shows there; of one that streams, the
    chunks a simulation source keeps (`scene.resident` from its `Terrain_Collider` row) or within
    `GROUND_REACH` of a body, and quadtree nodes over the rest. `collision_distance` keeps only
    what a simulation source has within it (`LOD_HYSTERESIS`) plus the ground under bodies;
    without simulation sources it filters nothing. Past the `Physics_Settings` slots
    (`grounds_room`) the ground under the simulation stays first, then the chunks nearest to a
    simulation source, then nodes; `terrain.collider_budget` reports only ground lost under a
    body or source.
  - *What each takes:* one entity with `Terrain_Collider{owner, node, revision, exact}`, a
    `Heightfield` `Collider` and a `phys.Collider_Field` naming a generated geometry-less asset
    (`host.assets_heightfield_generate`); visual Heightfield pieces carry no collider and no body
    makes a visual build urgent. Nodes above chunks resample the coarse grid over their region
    (`ground_coarse`, minus coarse holes and Volume join cuts). A chunk takes every sample, holes,
    cell materials and neighbor borders with no triangle (`chunk_ground_build`, a `Ground` job in
    `GROUND_SLOTS` reserved slots), and the coarse grid until then, so nothing is ever uncovered.
    A node takes heights at most once a call: exact takes first, the coarse grid last.
  - *When* a chunk turns exact: in the same fixed call (which waits for its jobs, `GROUND_SLOTS`
    at a time) for chunks within `GROUND_REACH` of a moving body, character or simulation source
    and for exact chunks an edit changed (a hole drops a sleeping body in that tick;
    `Data_Source.edits` counts edits per chunk and node, unlike `versions`, which page arrivals
    also bump); of the rest of *all* terrains, the nearest to a simulation source (ties by
    terrain row, then node) every `GROUND_TURN` ticks of `Time.tick`. It and the `GROUND_AHEAD`
    after it are read ahead, at most `1+GROUND_AHEAD` jobs, so urgent ground keeps the other
    slots; a reading stays for its chunk while it waits for those samples, even when another
    chunk passes it in the turn. Out of Play it is taken once read and no call waits.
  - *Pages:* each chunk reads its samples, the halo for material rules and the cells it
    needs across shared borders. Jobs read ahead when there is room. On the tick the ground is
    due, `ground_pages` completes the reads in batches, counting actual page extents including
    jobs in flight against `Terrain_Settings.samples`. Under pressure, `pages_reclaim` releases
    reloadable pages until this chunk fits, keeping the regions it already holds. It tries idle
    sources first, then waits for readers if needed. Meshes and completed colliders own their
    results. No draw publication or cluster level has to finish. If a single chunk and its
    borders cannot fit alongside the resident source data, the ground stays coarse and reports
    `terrain.ground_budget`. Interior pages leave first. Reloading one advances the ground probe
    change without invalidating unchanged meshes. Edges and Volume joins still notify meshes
    because a neighboring build may have used provisional samples while a page was absent.
  - The rows decide: `grounds_recover` reconciles the resident with `Terrain_Collider` rows after
    a World copy, rollback or foreign write (a missing mesh is read again in that call), so a
    World that goes back collides with the same nodes.
- **Volume collision cover (`volume_collision.odin`).** A Volume collides as a Heightfield does:
  apart from what it shows, chosen in each fixed call from the same inputs of the World, with
  the same nodes wanted (`volume_cover`).
  - *What each takes:* one entity with `Terrain_Collider`, a `Mesh` `Collider` and a
    `phys.Collider_Field` naming a collision-only generated asset
    (`host.assets_collision_generate`: triangles on the CPU, nothing for the renderer). A `Solid`
    job in the `GROUND_SLOTS` slots extracts them (`volume_ground_build`: a chunk every sample
    with its disabled edges, a node above them at its level; above chunks a joined band reads
    the coarse grid of its Heightfield, `Chunk_Join.coarse`) and builds their tree
    (`phys.collider_tree_build`), which the physics takes ready (`phys.collider_tree_give`): the
    shape exists in the tick that names the mesh, whatever the threads. A region without
    surface has no entity (`Ground_Piece.empty`).
  - *Moves:* a Volume has no coarse grid to stand in at once, so what collides reaches what is
    wanted by moves that each leave it covered once (`Volume_Move`: `Fill`, `Split`, `Merge`,
    `Rebuild`). The fixed call makes, waiting for their jobs: holes, with the coarsest node that
    holds no chunk the simulation stands on (rays have ground from the first tick); splits down
    to the chunks within `GROUND_REACH` of a body or simulation source (a body that reaches a
    coarse node stands on chunks in that call); and rebuilds of what collides and an edit
    changed (a carve drops a sleeping body in its tick). Of the rest the nearest to a
    simulation source, one every `GROUND_TURN` ticks, built ahead with the `GROUND_AHEAD` after
    it (its jobs hold at most `VOLUME_AHEAD_JOBS` of the shared slots, taken or not, so a due
    job of either kind finds one). Out of Play no call waits and each is made once built. A split
    without `Physics_Settings.meshes` room keeps the coarse node and reports
    `terrain.collider_budget` under the simulation.
  - *Copies:* Play adopts the cover of the edited World with its meshes (`resident_adopt`);
    after a rollback `grounds_recover` keeps the entities and the call builds again the
    triangles the resident no longer holds, so the World that goes back collides the same.
  - Cost (dev, 129x33x129 samples, chunks of 16 cells, ~960 triangles each): a chunk extracts
    in ~4.7 ms and its tree builds in ~1.0 ms on a worker (a node of ~4350 triangles: 10.6 ms +
    5.4 ms), beside ~3.6 ms for the piece that shows there. The extraction is not shared:
    neither may wait for the other, and it never runs on the main thread unless a call waits.
    A body crossing at 40 m/s with 3 threads made 4 of 259 fixed calls wait, for up to 15 jobs
    and 38.8 ms; the first call of a Volume that does not stream waited 310 ms, 66 jobs of
    what collides beside its 128 urgent pieces.
  - Cost (dev, 2041^2 samples, 64 chunks of 255 cells): a chunk reads in ~10 ms on a worker and
    holds ~327 KB (heights + cell materials), 20.9 MB when all 64 are exact; the coarse grid
    stands up to 22 m from the samples, which is why near ground is exact at once.

## Materials and layers

1..`LAYERS_MAX` `Terrain_Layer` entries (material, `tiling`, `height_blend`, `detile`, `variation`,
`far_tiling`, slope/height `Layer_Auto`). Each sample packs `WEIGHT_SLOTS` heaviest weights into 32
bits (`Weights`). Paint/Erase adjust weights proportionally (`weights_paint`); automatic rules layer
on top (`layers_vertex`).
- **Heightfield `Surface_Maps` (`surface.odin`):** per-piece `control`, `normal`, optional `paint`
  (Tint/Roughness, `paint.odin`), and `mask` (holes), sampled via `uv0`. Volumes pack top-4 piece
  weights in `uv0`/`uv1`.
- **Ground color (`ground_color.odin`, `terrain_ground_color`):** each Heightfield chunk shown
  (depth 0, terrain unrotated) is registered with the renderer
  ([ground color](../../mirai-rendering/references/materials.md#ground-color)) with its instance,
  its square of the world and a revision of its build, materials and values; given again when the
  chunk rows, the values, the place of a terrain or the instances change, or the view moves on by
  `GROUND_VIEW_STEP`. The renderer has fewer slots than a terrain has chunks: the nearest to the
  view take those of the farthest. Nodes of the quadtree and Volumes keep none
  (`the_nearest_heightfield_chunks_keep_the_color_of_their_ground`).
- **`Terrain_Layers` shader (`terrain_surface.slang`, `terrain_blend.slang`):** reads a generated
  `layers_table` texture, blends top 2-3 layers (`terrain_heaviest`, `terrain_height_blend` via
  base-color alpha), applies biplanar projection (flat ground reads top only; whiteout normals;
  `mirai_sample_texture_projected`), `detile`, `variation` and `far_tiling`. Custom source blend
  materials use the same slot.

### Volume interior

`Source_Info.interior` defines depth strata (`wave`) plus noise `Pocket`/`Vein` layers.
`source_interior_apply` (`terrain.interior`) bakes weights from surface depth once (never evaluated
at draw time). Add brushes paint `Brush.layer`; Carve preserves interior weights.

### Texture relief

Heightfield-only draw-only displacement (`displacement.odin`, `terrain_displace.comp`): nearby LOD 0
chunks within `displacement_distance` subdivide up to `2^displacement_detail` over collider
triangles (fading over `DISPLACEMENT_FADE`, capped at `DISPLACED_CAPACITY`) using base-color alpha
height. Shared borders match the coarser neighbor detail and fade flat beside undisplaced chunks.

## Tool

Shortcut `T` (outside Play). Without selection shows Terrains/Create; with selection shows mode
panel (`Sculpt`, `Shapes`, `Paint`, `Holes`; preferences stored in `Terrain_Tool`).
- **Create / IO:** Plane or Heightmap (16-bit PNG/TGA/BMP/R16/R32; `SAMPLES_MAX`); Volume starts as
  solid block in air. Supports Heightmap/Weightmap import/export, `source_resize`, `source_mirror`,
  Volume **Save surface as mesh** (`source_surface`), and **Apply and consume selected mesh**
  (`source_volume_mesh`, undo restores entity).
- **Edit layers (`edits.odin`):** additive Heightfield grids (`source_edit_layer_take`) plus an
  auto-maintained **Splines** layer (`source_conform`, `Terrain_Conform`, `terrain_follow` via
  `Edit_Follow_Provider` joined to the spline's undo step).
- **Brushes & hotkeys:** Raise/Lower/Smooth/Flatten/Set height/Terrace/Noise/Erode (`erode.odin`)/
  Thermal (Talus)/Ramp/Shapes/Paint/Tint/Roughness/Holes, slope filter, Terrain3D 16-bit alphas,
  pen pressure. Keys: digits (brush), Shift+digit (mode), `[`/`]` or `F`/`Shift+F` (size/strength),
  Ctrl (invert), Shift (Smooth), Alt (cap at press height). Ramp/Shapes stay editable via handles
  until Enter/Apply.
- **Preview & history (`terrain_history.odin`):** strokes mutate a copy (`Terrain_Focus` forces
  chunks under cursor); Escape discards without touching file/history. Confirming writes registry
  memory (`editor.file_set`) and records delta pages/blocks in one undo step (re-coding only dirty
  pages). External file changes rebase via `steps_rebase`.
- **Inspection modes (`terrain_view.odin`, `terrain_view.comp`):** `contours`, `contours_height`,
  `slope` (in `Inspect` stage over all scene geometry), `layer_weights`, `selected_layer`, `chunks`.

## API

`terrain.{create,edit,layer,interior,sample,heightmap,resize,region,mirror,edit_layer}`
(`terrain_api.odin`, `terrain_region.odin`, `terrain_edit_layers.odin`) act on named entities
without selection as single undo steps in Edit (`asset.slot_named` picks layers by material stem/
path/`default`/`#2`). During Play, `terrain.edit` and `terrain.layer` queue `terrain.dig` /
`request_layer` for the next tick (no undo, no brush alpha).

## Editing during play

- `terrain.dig(requests, Brush, owner)` queues world-space edits consumed by `terrain_update`
  before physics in `Fixed` (auto-resolves nearest terrain if `owner` omitted; non-uniform scale ->
  `Scale`; validation errors return `Edit_Error` + `edit_error_fix`; unsupported brush ->
  `terrain.edit_kind`).
- Unified `Brush_Kind` intents (`Add`, `Carve`, `Raise`, `Lower`, `Smooth`, `Flatten`, `Noise`,
  `Paint`, `Erase`; Heightfield-only: `Hole`, `Fill`, `Ramp`, `Terrace`, `Erode`). Runtime edits
  stay in memory (`request_save` saves explicitly).
- `Terrain_Data` shares COW pages on copy/rollback (`epoch` bumps invalidate caches);
  `Terrain_Resident` (`host,by_world`) isolates worlds while letting Play adopt Edit's built pieces
  and share their assets via refcounted holds (`adopt.odin`). Stable frames allocate nothing.

## What digging leaves

`Terrain_Digs` (per-tick event cleared by `terrain_replay`) reports center, reach, removed volume
and per-layer cubic meters/material:
- **Dust (`dust.odin`):** `Terrain_Dust` emits `core.Births` per material to `vfx` channels.
- **Pieces & drops:** `terrain_debris` plugin (`Terrain_Debris`, `Debris_Owed`) spawns rigid piece
  and drop prefabs per cubic meter removed (server/non-client only).

## Ground

`ground.odin` implements `core.Ground_Queries` via `Terrain_Ground` (`copy=false` view into
`Terrain_Data`) so foliage/navigation query terrain without importing it: returns highest hit and
top-4 materials (`layers_dominant`), falling back to Heightfield coarse grid far away (`Unloaded`
for paged-out Volumes; `Empty` for holes or unconfirmed strokes). Pushes world dirty boxes to
`changed` (`Ground_Marks`) and tracks `unloaded` uncollided chunk runs.

## Network

`terrain` stays net-agnostic via `Terrain_Replays` / `Terrain_Replay_Events` (`network.odin`); the
automatic `terrain_multiplayer` bridge syncs edits over an operation journal per source:
- Server validates rate/seat/reach/radius (`Terrain_Net_Settings`, client refusals ->
  `terrain.net_refused`), applies in order and broadcasts region + content hash check.
- Clients predict `terrain.dig` (not layer changes), keeping matching checks without re-applying;
  conflicting remote edits rewind (`multiplayer.rewind`); check mismatches fetch authoritative
  `Net_Part` pages/blocks (no bit-exact cross-arch requirement).
- Late joiners request a base keyed by `Source.origin` (file hash), receiving only altered pages/
  blocks since that origin (or full base if origin differs).

## Jobs, publishing and residency

`chunk_build` runs in `std/jobs` (`work.odin`) reading live COW sources (mutations wait for active
readers; stale results drop by `Data_Source.change`).
- What a terrain collides with takes an edit in its tick (collision covers) and shows it once
  rebuilt; non-urgent visuals and streamed pieces publish nearest-first within `PUBLISH_VERTICES`
  and `PUBLISH_TIME` without stalling the main thread, showing Heightfield neighbors together
  (`pieces_show`) without cracks. A stroke spanning visible pieces, including a shared edge
  between terrains, keeps their old surfaces until the touching edits can show together.
  Page arrivals alone do not group edits. Once workers finish reading the source, either phase
  can queue the cluster levels. The phase that requested a mesh still publishes it.
- Urgent synchronous builds cover only uncovered Volume ground within `GROUND_REACH` of
  `Simulation_Sources`/moving bodies (skipping spots already covered by a colliding or empty coarser
  piece) and the initial Heightfield cut. Background builds cap at `WORK_BACKGROUND_SHARE`.
- Section loads wait for `data_load_begin` via `scene.Load_Waits` so sections join ready.
- **Measuring.** `Terrain_Resident.stats` counts, per phase (`fixed`, `visual`:
  `Terrain_Phase_Stats`), the calls, the urgent builds and their rounds, the jobs the main thread
  stood waiting for (`waited`, `wait_ns`: wall time), the regions of pages read in the call, the
  results taken or left for the next call, the meshes, vertices, indices and colliders
  published, and the heights given to Heightfield ground (`exact` chunks, `coarse` pieces). Per
  kind of job (`builds`, `levels`, `pages`, `loads`, `grounds`: `Terrain_Job_Stats`) it sums
  the time queued, run and held until taken over every thread: a parallel sum, never a wait.
  `pending` is what the last call left waiting. The main thread opens one zone per call and part,
  never per piece: `terrain fixed`/`terrain visual` over `terrain take`, `sources`, `edits`,
  `choose`, `colliders`, `schedule`, `urgent` (once per round), `show`, `ground` and `commit`.
  Jobs record `terrain chunk build`, `terrain node build`, `terrain ground build`,
  `terrain render geometry`, `terrain levels`, `terrain page`, `terrain source read` and
  `terrain source pieces` on the ring of the thread that ran them, the main one when it waits.
  Opening that Heightfield in Play with a body on it costs a 353 ms first fixed call in dev: 250 ms
  the urgent visual root (`terrain node build` 58 + `terrain render geometry` 191), 80 ms
  `terrain colliders` (four chunks near the body and the first turn exact, 59 coarse) and 21 ms
  `terrain schedule`; later fixed calls take ~0.24 ms and wait for no job.

## Tree and nodes

Heightfields use a quadtree (1 root); Volumes use an octree bounded at `VOLUME_NODE_CELLS` per root
(`quad.odin`). `Terrain` is `@(component,far)`: unloaded sections keep far nodes without colliders
(`scene.Far_Kept`). Traversal opens nearest chunks within `Terrain_Settings.chunks` (root overflow
-> `terrain.chunks_full`), keeping old coverage until replacements finish.
- **Opening a Heightfield.** The first visible cut follows views, simulation sources and bodies
  present at entry down to the nodes directly above the requested chunks. Siblings cover the
  rest. Each of these nodes can read page-sized tiles at full resolution. The footprint spans
  two coarse cells on each side of a source and can cross tile and node boundaries. Where the
  piece budget and streaming reach allow the chunks, the tiles keep their heights, diagonal and
  holes. Their maps sample the original materials and normals at node spacing. Shared edges still
  follow `Piece_Border`. The first cut skips cluster levels and takes one job per piece. While
  it shows, new tiles and chunks load in the background. A point that jumps beyond prepared
  ground can see the old cut until the jobs finish. Each branch gives way independently once
  its children can show. The final chunks keep all their samples and cluster levels.
- **Streaming residency:** with `resident_distance > 0`, chunks and disk pages (`terrain_read`
  `paged=true`, `scene.resident` hysteresis) stream around `scene.Streaming_Sources`; what a
  terrain collides with streams around `scene.Simulation_Sources` instead (collision covers).
  Edited pages spill to in-memory coded blocks on evict and restore on reload.
- Plugin read API (`core.Ref(Terrain_Data)`): `terrain_source`, `chunk_counts`/`index`/`box`,
  `terrain_height`, `source_height_held`, `terrain_change`.

## Limits in open worlds

- Caps: `SAMPLES_MAX` per axis, `CHUNKS_MAX` chunks, `VOLUME_NODE_CELLS` per Volume root.
- Heightfields cannot hold overhangs (use Volume or joined Volume; rotated or overlapping joined
  Volumes are unsupported).
- Adjacent Heightfields with matching cell/chunk/transform lattice stitch automatically
  (`adjacency.odin`: lower `Id` owns edge samples, levels differ by <= 1, brushes write both).

## Verification

- Runtime CPU: `mirai test plugins/terrain/runtime` (`intent_test.odin`, `volume_tree_test.odin`,
  `edits_test.odin`, `region_test.odin`, `layers_test.odin`, `holes_test.odin`, `shading_test.odin`,
  `shape_test.odin`, `brush_options_test.odin`, `blocks_test.odin`, `page_code_test.odin`,
  `join_test.odin`, `pipeline_test.odin`, `quad_test.odin`, `quad_pipeline_test.odin`,
  `collision_test.odin`, `volume_collision_test.odin`).
- Benchmarks (`-define:TERRAIN_BENCH=true` / `-define:MIRAI_BENCH=true`): `bench_terrain_levels`,
  `bench_terrain_volume_memory`, `bench_terrain_update_while_a_brush_edits`, and
  `bench_terrain_open` (`-define:TERRAIN_LANDSCAPE=<file.terrain>`: the calls that open one
  Heightfield, their zones and counters until it settles; `-define:TERRAIN_BENCH_BODY=true` sets
  a body on its middle, `-define:TERRAIN_BENCH_PLAY=true` runs it in Play, a tick a frame).
- Network & debris: `mirai test plugins/terrain_multiplayer/runtime`,
  `mirai test plugins/terrain_debris/runtime`.
- Editor CPU: `mirai test plugins/terrain/editor`.
- Shaders & GPU: `mirai shaders check plugins/terrain/shaders/terrain_layers.slang`,
  `shared_terrain_chunks_remain_visible_after_duplicate_copy_and_preview_retirement`
  (`-define:TERRAIN_GPU=true`), and live session captures (`--sandbox`) verifying strokes, undo
  and shared sources.
