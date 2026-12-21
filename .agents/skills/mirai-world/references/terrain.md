# Current terrain

Two explicit representations (never inferred from collider): **Heightfield** (`Heightfield`, open
ground + holes) and **Volume** (`Volume`, sparse SDF blocks for caves/overhangs/digging). Both
publish immutable per-chunk meshes with painted layers and share brush intents.

## Entity, source and chunks

- A terrain entity holds `Terrain{source, revision, solid}` (no `Mesh_Renderer`). Geometry lives on
  derived child `Terrain_Chunk{owner, coord, revision, lod, depth}` entities (`depth 0` = chunk,
  `depth > 0` = `2^depth` node; no `core.Id`, unsaved) placed at `chunk_origin` for kilometer-scale
  f32 precision. Empty resident chunks keep their entity for edits.
- Children share the source's material slot and inherit owner `Material_Values` color/emission.
  `terrain_update` writes `Terrain_Chunk`, `Collider`, `Terrain_Collider`, and
  `phys.Collider_Field`, emitting new chunk `Transform`/`Parent` via `core.Commands`. Edit uses
  `Mesh_Renderer` + `Material_Values`; Play publishes both in one derived `Generated_Mesh` row
  (inspect with `include_runtime`).
- On first fixed tick of Play, each terrain pre-reserves up to `2 * Terrain_Settings.chunks` child
  slots (capped at leaf count; root shortfall reports diagnostic) so opening and current cuts
  coexist and neither camera nor job timing affects entity handles. Unused children disable
  `Terrain_Chunk`; rollback restores reattach the World's own rows.

## Joining a Volume with a Heightfield

`Terrain.ground` on a Volume references a Heightfield `Id` (`join.odin`):

- Volume box cuts virtual holes (`Join_Cut`) in Heightfield chunks/nodes without mutating its
  source (cut chunks stay LOD 0, undisplaced). Within `JOIN_BAND` interior samples, the Volume
  blends toward live Heightfield heights (`join_blend`); ground edits rebuild the strip.
- Requires identical cell size, zero relative rotation/scale, aligned XZ samples, and interior box
  (else reports `terrain.ground_{misaligned,outside,invalid,box}`).
- `joins_resident` keeps overlapping chunks resident together. `terrain.create` (`kind:"volume"`,
  `ground`) initializes aligned and filled from ground; joined chunks update on stroke confirm.

## Canonical format

Asset container Fourcc `TERR`, `terrain:Source_Info` (`source.odin`; wrong `VERSION` refused).

- **Paged grids (`grid.odin`)**: `field` (Heightfield `PAGE`x`PAGE` heights or sparse Volume
  `BLOCK`^3 f32 SDF clamped to `SDF_BAND_CELLS`, negative = solid), `weights`, and Heightfield-only
  `holes`/`paint`. Volume uses a `Tile` -> slab (`SLAB_PAGES`) directory; uniform pages store zero
  data (`grid_settle` collapses uniform blocks).
- **Storage & COW (`page_code.odin`, `shared_make`)**: `<grid>_pages` indexes independent
  `<grid>_blocks` ranges (XXH3 hashed, planar prediction + adaptive range coding; heights quantized
  to `HEIGHT_STEP` on save, exact in memory/network). Heightfields store `coarse`, `pieces`, and
  authoring edit-layer grids (`edit<n>_*`, `edit_under_pages`). World copies share pages COW;
  writers call `grid_prepare`/`grid_page_own` before mutating.

## Geometry and collision

- **Heightfield**: 1 vertex/sample, collider-matching diagonal, full-source normals; holed cells
  omit triangles/picking/collision (nodes use masked `LAYERS_HOLED_MATERIAL`). Pieces publish
  LOD chains with locked borders (`Chunk_Mesh.locked`), reading `coarse` at `>= node_lod_min`
  with `Border_Levels` stitching (urgent builds publish `bare` first, other levels in background).
- **Volume**: marching tetrahedra with exact vertex welding; far nodes extract once at node depth
  (`VOLUME_NODE_CELLS`) with full-resolution shared faces and a single nonempty level.
- **Picking**: Edit retains CPU triangles for picking; Play retains none.
- **Separate collision covers (`collision.odin`, `volume_collision.odin`)**: visual pieces never
  carry colliders. Collision covers are chosen deterministically per fixed tick solely from World
  state (`scene.Simulation_Sources`, bodies, `Terrain_Collider` rows, `Time.tick`, settings —
  independent of views/threads; outside Play editor streaming sources stand in) within
  `Terrain_Settings.collision_distance` and `Physics_Settings` budgets (overflow under body/source
  reports `terrain.collider_budget`).
  - **Heightfield cover**: `Terrain_Collider` + `Heightfield` `Collider` + geometry-less
    `host.assets_heightfield_generate`. Chunks within `GROUND_REACH` of moving bodies/sources and
    edited exact chunks turn exact synchronously (`GROUND_SLOTS`), while remaining chunks promote
    nearest-first every `GROUND_TURN` ticks (with `GROUND_AHEAD` prefetch) using `coarse` until
    exact (`pages_reclaim` evicts reloadable interior pages against `Terrain_Settings.samples`;
    unfit chunks stay coarse and report `terrain.ground_budget`).
  - **Volume cover**: `Terrain_Collider` + `Mesh` `Collider` + collision-only
    `host.assets_collision_generate` with pre-built BVH (`phys.collider_tree_give`). Moves (`Fill`,
    `Split`, `Merge`, `Rebuild`) keep full coverage: holes, splits within `GROUND_REACH`, and
    edited rebuilds wait synchronously; remaining splits run every `GROUND_TURN` ticks.
  - **Copies & rollback**: Play adopts Edit's cover (`resident_adopt`); rollback reconciles via
    `grounds_recover` and rebuilds dropped collision triangles so restored Worlds collide
    identically.

## Materials and layers

1..`LAYERS_MAX` `Terrain_Layer` entries (material, `tiling`, `height_blend`, `detile`, `variation`,
`far_tiling`, slope/height `Layer_Auto`). Each sample packs `WEIGHT_SLOTS` heaviest weights into 32
bits. Heightfields bind per-piece `Surface_Maps` (`control`, `normal`, optional `paint`, `mask`);
Volumes pack top-4 weights in `uv0`/`uv1`.

- **Ground color (`ground_color.odin`)**: visible unrotated depth-0 Heightfield chunks register
  nearest-to-view with the renderer
  ([ground color](../../mirai-rendering/references/materials.md#ground-color)); quadtree nodes and
  Volumes register none.
- **`Terrain_Layers` (`terrain_surface.slang`, `terrain_blend.slang`)**: blends top 2–3 layers via
  generated `layers_table` with biplanar projection, whiteout normals, `detile`, `variation`, and
  `far_tiling`. It reads one shown layer at a time into three slots (a fourth never shows) and
  keeps per-slot values in vectors picked by a mask, never in arrays indexed in a loop: the
  resolve stage is register bound, and those arrays go to local memory.

### Volume interior

`Source_Info.interior` defines depth strata (`wave`) plus noise `Pocket`/`Vein` layers.
`source_interior_apply` (`terrain.interior`) bakes weights from surface depth once (never evaluated
at draw time). Add paints `Brush.layer`; Carve preserves interior weights.

### Texture relief

Heightfield draw-only displacement (`displacement.odin`, `terrain_displace.comp`): LOD 0 chunks
within `displacement_distance` subdivide up to `2^displacement_detail` using base-color alpha
height (`DISPLACED_CAPACITY` cap), matching coarser neighbor borders and fading flat beside
undisplaced chunks.

## Tool

Shortcut **T** (outside Play). Modes: `Sculpt`, `Shapes`, `Paint`, `Holes` (`Terrain_Tool`).
Supports 16-bit heightmap/weightmap IO, resize/mirror, Volume mesh export/consume, additive
Heightfield edit layers (`edits.odin`) + auto-maintained **Splines** conform layer, and inspection
modes (`contours`, `contours_height`, `slope`, `layer_weights`, `selected_layer`, `chunks`).

Strokes preview on a copy (`Terrain_Focus`); Escape discards; confirm commits delta pages/blocks in
one undo step (`editor.file_set`, rebasing external changes via `steps_rebase`).

## API

Run `mirai rpc describe terrain` for `terrain.{create,edit,layer,interior,sample,heightmap,resize,
region,mirror,edit_layer}`. In Edit they run without selection as single undo steps
(`asset.slot_named` resolves layers); in Play `terrain.edit` and `terrain.layer` queue
`terrain.dig` / `request_layer` for next tick (no undo, no brush alpha).

## Editing during play

- `terrain.dig(requests, Brush, owner)` queues world-space edits consumed before physics in `Fixed`
  (auto-resolves nearest terrain if `owner` omitted; non-uniform scale -> `Scale`; errors return
  `Edit_Error` + `edit_error_fix`; unsupported brush -> `terrain.edit_kind`).
- Unified `Brush_Kind`: `Add`, `Carve`, `Raise`, `Lower`, `Smooth`, `Flatten`, `Noise`, `Paint`,
  `Erase` (Heightfield-only: `Hole`, `Fill`, `Ramp`, `Terrace`, `Erode`). Runtime edits stay in
  memory until `request_save`.
- `Terrain_Data` shares COW pages on copy/rollback (`epoch` bumps invalidate caches);
  `Terrain_Resident` (`life="world_host"`) lets Play adopt Edit's built pieces refcounted. Stable
  frames allocate nothing.

## What digging leaves

`Terrain_Digs` (per-tick event cleared by `terrain_replay`) reports center, reach, removed volume,
and per-layer cubic metres/material:

- **Dust (`dust.odin`)**: `Terrain_Dust` emits `core.Births` per material to `vfx` channels.
- **Pieces & drops (`debris.odin`)**: `Terrain_Debris` spawns rigid piece and drop prefabs per
  cubic metre removed (server/non-client only); `Debris_Owed` keeps what falls short of one.

## Ground

`ground.odin` implements `core.Ground_Queries` via `Terrain_Ground` (clearing source pointers on
copy) so foliage/navigation query terrain without importing it: returns highest hit + top-4
materials (`layers_dominant`), falling back to Heightfield coarse grid far away (`Unloaded` for
paged-out Volumes; `Empty` for holes or unconfirmed strokes). Tracks dirty boxes (`changed`) and
`unloaded` chunk runs.

## Network

`terrain` stays net-agnostic via `Terrain_Replays` / `Terrain_Replay_Events` (`network.odin`);
automatic `terrain_multiplayer` syncs edits via a per-source op journal:

- Server validates rate/seat/reach/radius (`Terrain_Net_Settings`, refusals ->
  `terrain.net_refused`), applies in order, and broadcasts region + content hash check.
- Clients predict `terrain.dig` (not layer changes); conflicts rewind (`multiplayer.rewind`); hash
  mismatches fetch authoritative `Net_Part` pages/blocks (no cross-arch bit-exactness needed).
- Late joiners request a delta base keyed by `Source.origin` file hash (or full base if mismatched).

## Jobs, publishing and residency

`chunk_build` runs in `std/jobs` (`work.odin`) over live COW sources (mutations wait for active
readers; stale jobs drop by `Data_Source.change`).

- Collision covers update in the edit's tick; non-urgent visuals publish nearest-first within
  `PUBLISH_VERTICES` and `PUBLISH_TIME`. Strokes spanning visible Heightfield pieces (including
  shared terrain edges) hold old surfaces until touching edits show together (`pieces_show`,
  crack-free).
- Urgent synchronous builds cover only uncovered Volume ground within `GROUND_REACH` of
  simulation sources/moving bodies and the initial Heightfield cut; background builds cap at
  `WORK_BACKGROUND_SHARE`. Section loads wait via `scene.Load_Waits`.
- Stats live in `Terrain_Resident.stats` (`Terrain_Phase_Stats`, `Terrain_Job_Stats`), with one
  profiler zone per main-thread phase (`terrain fixed`/`terrain visual`) and per worker job kind.

## Tree and nodes

Heightfields use a quadtree (1 root); Volumes use an octree bounded at `VOLUME_NODE_CELLS`/root
(`quad.odin`). `Terrain` is `@(component,far)` (unloaded sections keep collider-less far nodes via
`scene.Far_Kept`). Traversal opens nearest chunks within `Terrain_Settings.chunks` (root overflow
-> `terrain.chunks_full`), keeping old coverage until replacements finish.

- **Opening a Heightfield**: initial visible cut descends directly to nodes above requested chunks
  (skipping extra levels, 1 job/piece) so first ground shows quickly while finer chunks and
  LOD chains stream in the background. Each branch swaps independently when ready.
- **Streaming**: with `resident_distance > 0`, visuals and disk pages stream around
  `scene.Streaming_Sources` (edited pages spill to coded blocks on evict and reload); collision
  covers stream around `scene.Simulation_Sources`.
- Plugin read API (`core.Ref(Terrain_Data)`): `terrain_source`, `chunk_counts`/`index`/`box`,
  `terrain_height`, `source_height_held`, `terrain_change`.

## Limits in open worlds

- Caps: `SAMPLES_MAX`/axis, `CHUNKS_MAX` chunks, `VOLUME_NODE_CELLS`/Volume root.
- Heightfields cannot hold overhangs (use Volume or joined Volume; rotated/overlapping joined
  Volumes are unsupported).
- Adjacent Heightfields with matching cell/chunk/transform lattice stitch automatically
  (`adjacency.odin`: lower `Id` owns edge samples, levels differ by <= 1, brushes write both).
