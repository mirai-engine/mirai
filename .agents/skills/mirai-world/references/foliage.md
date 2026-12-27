# Vegetation: `pcg` and `foliage`

A `Pcg_Graph` decides what grows where, from a `.pcg` and a seed; a `Foliage` on the same entity
draws and collides it ([guide](../../../../docs/game/world/terrain-foliage.md)).

## Procedural placement

`plugins/pcg` on `std/pcg` (fields, grammar, sampling). `pcg_terrain`, `pcg_physics` and
`pcg_shapes` join it with those plugins by themselves.

- **A `.pcg` is a flat list of layers.** There is no graph of nodes and no editor of one: where it
  is dense is a text expression (`std/pcg/field.odin`), and fences and facades are a text grammar
  (`grammar.odin`).
- **Tiers:** `Macro` and `Meso` are placed on the CPU, collide, and are the same on every machine:
  no fused products nor clocks, and a budget by count. `Micro` is scattered on the GPU, never
  collides and never comes back to the CPU.
- **Automatic by default.** A new layer leaves its tier, `filler`, cull and impostor distances in
  `Pcg_Layer_Params.auto`, and a new source its cell size in `Pcg_Info.cell_auto`.
  `pcg.source_resolve` (`auto.odin`) chooses them from the size of the mesh and the density at each
  edit and keeps the values in the `.pcg`, so the runtime only reads them and every machine has the
  same. A value given by hand takes its member out (0 stays never or none), and `auto` in
  `pcg.layer` gives it back. Reimporting a mesh with another size needs an edit of the layer. The
  cell size stays once a layer places an asset or a cell is painted, since ids name their cell. The
  symbols of a grammar take their length and size from their mesh the same way.
- Placement spends a fixed point and ground-sample budget per tick. A restored
  `Pcg_Selection` names immutable results. A changed ground sample, zone or suppression
  rebuilds just the affected cells, including during replay.
- A point has a stable id by its layer and its order, so lowering
  the density only removes the last ones, and the id of a removed layer is never used again. A
  module of a grammar has that of its spline, span and order.
- **Taking out and promoting, never overriding.** What play or the editor removes is a
  `Pcg_Suppressed` row, which replicates, saves and undoes. To change one plant, promote it to an
  entity. There are no transforms over generated points, so nothing can be left orphan.
- **Authored points** (`pcg.points`, `pcg.absorb`) are explicit places in the `.pcg`, for ports.
  They never name a generated one.
- Where a Macro or Meso point stood, `Micro` does not grow even once it is removed: felling a tree
  does not sprout grass on the stump.
- `Pcg_Ground` is the only cache of ground, and `scene` residency the only order of work.

## Entity and looks

`Foliage` sets wind, shadows and rays of the layers that place a mesh; what is in `automatic` leaves
out the layers too small to count at the quality (`FOLIAGE_COUNTS`). Adding one in the editor brings
a `Pcg_Graph`. A prefab draws, sways (`Foliage_Sway`) and collides as it is, so promoting one gives
the same thing.

## Drawing

- Batches per cell; a stable frame does nothing. A new version of a cell is prepared hidden and
  swapped whole; one that fails leaves the previous one, tries again later and does not stop the
  others.
- `Graphics_Settings.detail` shortens distances and thins the `filler` layers, never the collision.
  Dense cells pass sooner to impostors.

## Far: impostor and crown

A layer with an `impostor_distance` below its `cull_distance` bakes views of its mesh once per
asset, and its material must allow the use `impostor`. For rays, far cells are a simplified crown.
An unloaded section keeps only this, without physics.

## Micro scatter on the GPU

Only `Scatter` layers of a `.mesh`. A tile is generated when it arrives or changes, not per frame,
and far away it keeps fewer and wider blades. Micro plants cast no map shadows, are not in the rays
and cannot be picked.

## Wind

The vertex color says how much it bends (R) and flutters (R×G). It is a function of time, so motion
vectors match. It fades with the distance of the graphics settings; rays always see the plant at
rest. `Foliage_Bender` pushes the plants near the player.

## Collision

One static body per cell ([owned](../../mirai-physics/references/engine.md#owned-bodies)), nearest
the simulation sources first, the same for every detail and every end. It is copied with the world,
so Play does not make it again.

## Play: take out, promote, mark

`foliage.hit_of` gives the instance a ray hit. `pcg.pcg_suppress_request` removes it,
`foliage.foliage_promote` makes it an entity, and `foliage.foliage_mark` tags it (burnt, wet), which
needs an `Id` on the graph. A `scene.Interactable` on the root of the prefab makes each plant one.

## Editor

`pcg.*` edits layers, density and points (`mirai rpc describe pcg`); `foliage.query` lists what
stands in a box.
