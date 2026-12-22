# Terrain

Two kinds, never guessed: **Heightfield** (heights with holes) and **Volume** (a sparse distance
field, for caves and digging). Same layers and brushes. Guide: [terrain and
foliage](../../../../docs/game/world/terrain-foliage.md).

## Entity, source and chunks

`Terrain` names its `.terrain` and has no mesh. Chunks are derived children, never saved, placed so
that kilometers keep precision. They are reserved at the start of Play, so neither the camera nor
the jobs change the handles of other entities.

## Joining a Volume with a Heightfield

`Terrain.ground` on a Volume cuts its box out of a Heightfield and blends at the border, without
touching the source of either. They need the same cell size, no relative turn or scale, and samples
that match (`terrain.ground_*`). `terrain.create` with `kind:"volume"` and `ground` makes it right.

## Canonical format

Pages for heights and blocks for volumes. A uniform one stores nothing. Copies of a world share
pages until one writes: whoever writes calls `grid_prepare` first. Heights are rounded only when
saved.

## Geometry and collision

- What is drawn never collides. Collision is chosen each tick only from the state of the world
  (simulation sources, bodies, settings) and the terrain available locally in that tick.
- Near what moves it is exact in the same tick, and far away coarse until its turn. What does not
  fit is `terrain.collider_budget` or `terrain.ground_budget`.
- Different levels of detail share their borders, so there are no cracks.

## Materials and layers

Up to 32 layers; each sample keeps the four heaviest. Slope and height can place a layer by
themselves. `detile`, `variation` and `far_tiling` hide repetition. Near chunks give their
[color](../../mirai-rendering/references/materials.md#ground-color) to what stands on them.

`terrain_blend.slang` reads one layer at a time into vectors chosen by a mask, never into arrays
indexed in a loop: that stage is bound by registers and arrays would go to memory. A stylized
layer material turns `stylized` on for the pieces of its source (`resident_layers_override`);
softness and shade blend by weight, 1 for the other layers.

### Volume interior

Strata, pockets and veins written once into the volume by depth (`terrain.interior`). Carving shows
what was inside.

### Texture relief

Near chunks of a Heightfield can move their vertices by the height in the alpha of the base color.
Only drawn.

## Tool

Shortcut **T**: sculpt, shapes, paint and holes, with edit layers and splines that shape the ground.
Escape discards the stroke; confirming it is one step of undo.

## API

`mirai rpc describe terrain`. In Play, `terrain.edit` and `terrain.layer` are requests for the next
tick, without undo.

## Editing during play

`terrain.dig(requests,Brush,owner)` edits before physics, on the nearest terrain without an `owner`.
The brush is refused with a reason (`edit_error_fix`). It lives in memory until `request_save`.

## What digging leaves

`Terrain_Digs` says the volume taken out by layer and material. `Terrain_Dust` makes it births for
`vfx`; `Terrain_Debris` spawns pieces and drops by cubic meter, on the server, and keeps what falls
short for the next one.

## Ground

It answers `core.Ground_Queries`, so vegetation and navigation follow it without importing it. Far
away it answers from the coarse heights, and `Unloaded` for a volume that is not in memory.

## Network

`terrain_multiplayer` does it by itself: the server checks each dig (rate, reach, size), applies it
and sends the operation with the hash of the region. A client digs ahead and goes back if the server
says otherwise; a different hash brings the pages. Changes of layer are not predicted. Whoever joins
gets only what differs from the file.

The server decides movement. A client predicts against its own available collision cover.
Before a source or section is present it contributes no collider. A distant heightfield can
use coarse ground. Near a moving body the fixed step waits for the required samples within
the configured budgets. Loading can finish on different ticks on different machines.
Corrections use the client's recorded availability and the server's corrected state.

## Jobs, publishing and residency

Meshes are made in jobs, nearest first and with a budget per frame. The pieces a stroke touches
change together. Only a volume without collision near a body builds at once.

When prediction is active, `Terrain_Resident` retains one publication per prediction slot.
A replay uses that tick's loaded sources, page arrivals and evictions, section waits and draw
changes. It retains empty leaves even under a coarser cut with no draw for those leaves.
It runs edits, reserves entities and chooses collision again before physics, even
for several ticks in one frame. Saves run only on the live pass. Exercise cold starts with
`mirai play test demo terrain --rollback` and the terrain cache and collision tests.

## Tree and nodes

A quadtree, or an octree for volumes, within the number of chunks of `Terrain_Settings`. What covers
an area stays until its replacement is ready. With `resident_distance` pages stream too. An unloaded
section keeps its far nodes without collision.

## Limits in open worlds

- No overhangs in a Heightfield: join a Volume.
- Heightfields side by side with the same grid join by themselves; rotated ones do not.
- Limits are in `source.odin` (`SAMPLES_MAX`, `CHUNKS_MAX`).
