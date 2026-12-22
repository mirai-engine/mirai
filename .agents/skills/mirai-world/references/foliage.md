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
- **Stable point IDs.** A point has a stable id by its layer and its order, so lowering
  the density only removes the last ones, and the id of a removed layer is never used again. A
  module of a grammar has that of its spline, span and order.
- During prediction, PCG keeps the placements available before and after its fixed update.
  Interaction and promotion see the earlier set. Collision sees the published result. Ticks
  that use the same placements share a copy. Worker scratch stays with the live graph.
- **Taking out and promoting, never overriding.** What play or the editor removes is a
  `Pcg_Suppressed` row, which replicates, saves and undoes. To change one plant, promote it to an
  entity. There are no transforms over generated points, so nothing can be left orphan.
- **Authored points** (`pcg.points`, `pcg.absorb`) are explicit places in the `.pcg`, for ports.
  They never name a generated one.
- Where a Macro or Meso point stood, `Micro` does not grow even once it is removed: felling a tree
  does not sprout grass on the stump.
- `Pcg_Ground` is the only cache of ground, and `scene` residency the only order of work.

## Entity and looks

`Foliage` sets wind, shadows and rays of the layers that place a mesh. A prefab draws, sways
(`Foliage_Sway`) and collides as it is, so promoting one gives the same thing.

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
so Play does not make it again. Rollback runs the cell budget again against the restored
physics state. A prediction window makes mesh hull reads finish in the consuming tick.

## Play: take out, promote, mark

`foliage.hit_of` gives the instance a ray hit. `pcg.pcg_suppress_request` removes it,
`foliage.foliage_promote` makes it an entity, and `foliage.foliage_mark` tags it (burnt, wet), which
needs an `Id` on the graph. A `scene.Interactable` on the root of the prefab makes each plant one.

## Editor

`pcg.*` edits layers, density and points (`mirai rpc describe pcg`); `foliage.query` lists what
stands in a box.
