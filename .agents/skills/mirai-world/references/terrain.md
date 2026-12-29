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

Both kinds also store a coarse grid, one value every 8 samples (`COARSE_LEVEL`), which a world keeps
in memory so that what is far reads no page. Its distances in a Volume have a band of their own of
32 cells (`coarse_volume.odin`): the samples stop at 4, less than its points are apart, and a
surface through them alone would come out in steps. Its weights are those of the surface beside each
point. Every value follows from the samples about it alone, so an edit leaves the grid that a new
measure would give. The chunks of a Volume are of a multiple of 8 cells.

## Geometry and collision

- What is drawn never collides. Collision is chosen each tick only from the state of the world
  (simulation sources, bodies, settings) and the locally adopted content generation.
  With `collision_distance` and no simulation source, only what is under the bodies collides. What
  has no slot in `Physics_Settings` (`heightfields`, `volumes`) is the farthest from the simulation.
  Pending ground has no collider. Prediction can fall until it loads or the server corrects it.
- A game submits visual pieces as frame instances from `Terrain_Visual`. The editor keeps
  `Terrain_Chunk` children for picking. A dedicated server builds collision alone.
- Keep compressed blocks with the adopted source. Page residency changes no simulation
  revision. Empty collision nodes are part of coverage even without collider entities.
- Near what moves a Heightfield is exact in the same tick, and far away coarse until its turn. What
  does not fit is `terrain.collider_budget` or `terrain.ground_budget`.
- A Volume collides by tiles of 64 cells (`ground_depth`), always every sample: one entity each,
  with a `Volume` collider of the distances its pieces read (`chunk_volume_window`), so tiles,
  Volumes side by side and a joined Heightfield meet. A tick waits only for the tiles a body or a
  source may touch (`VOLUME_TOUCH`), those an edit changed and the opening of the world. The rest
  comes in turns, a few at a time (`VOLUME_TAKES`), and collides with nothing until then. A dig
  gives its tiles other distances, and the navigation looks again at those tiles alone.
- Different levels of detail share their borders, so there are no cracks. Two pieces share a side
  at every sample only between chunks well within the reach of a viewer (`Resident_Source.deep`).
  Anywhere else it is at `COARSE_LEVEL`, from the coarse grid: `Border_Levels` in a Heightfield,
  `Volume_Beside` in a Volume, whose chunk widens the cells beside such a side to meet it.
- In a section that is `Loaded` and off, its terrain already collides: a Volume fills in turns,
  and the ground under its bodies turns exact before they are on. The tick that activates it
  waits only for what they stand on. Keep the terrain at the root of its scene: what hangs from an
  entity that is off is off too.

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
Only drawn. Without `displacement_detail` the cell size of each source gives it.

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
In Play a world that does not stream holds every page of its sources (`sources_hold`), so a tick run
again finds the same ground. One that streams answers by the pages it holds, which a rollback does
not restore.

## Network

`terrain_multiplayer` does it by itself: the server checks each dig (rate, reach, size), applies it
and sends the operation with the hash of the region. A client digs ahead and goes back if the server
says otherwise; a different hash brings the pages. Changes of layer are not predicted. Whoever joins
gets only what differs from the file.

## Jobs, publishing and residency

Meshes are made in jobs, nearest first and with a budget per frame. The pieces a stroke touches
change together. A game waits for what it draws only while it opens and when `View.cut` says the
view jumped: set it on a teleport. Only then is a build a job of the frame. As the player moves,
terrain that arrives where nothing shows is built in the background, the coarsest nodes first and
a few at a time (`WORK_COVERS_SHARE`), so no wait of the main thread runs one.

One order covers every terrain (`pieces_order`): what is near a viewer goes before the distant roots
of any source. Past `Terrain_Settings.samples` the pages of the farthest idle sources leave first,
and never those a piece is reading or building from (`pages_reclaim`). The builds of Volumes that
run together read at most as many samples again. A blocked piece (`piece_blocked`: no room until a
page moves, or more than the whole budget) holds back no other, nor `App.building`, which counts
whatever still comes, with a job or without.

A streamed world keeps thousands of pieces waiting, so no call looks at them all again. A page or a
piece of a streamed Volume that arrives does not choose the levels again (`levels_follow`), a piece
without a free slot is passed over, and the directory says which pieces of a Volume may hold a
surface (`Data_Source.surfaces`): nothing under the others is looked at unless edited, joined, on a
side another Volume shares or under the brush. Only what changed is made or looked at again:

- A page of a Heightfield that ends wakes the chunks whose build reads it (`pages_wake`).
- What stops reading pages names their region (`pages_let_go`), and `pages_leave` looks only there.
  Whatever brings pages no piece asked for sets `Data_Source.whole`: the next look is at all.
- A page of a Volume that comes changes no mesh: each build reads its own (`work_views_own`). Out of
  Play the source keeps those of the resident chunks (`pages_adopt`), as its ground is asked of
  them.
- Draws follow the pieces that changed (`visual_draws`). All are made again when their terrain
  moves, is edited or shows other materials (`visual_assets_changed`).
- Slots build in the buffers of their last build, within `WORK_ROOM` together.

Counters and jobs:

- `Terrain_Resident_Stats.visual` and `.fixed` count what each kind of call waited for (`waited`,
  `wait_ns`).
- A job reads its source through views of its own, never through the table of the sources. A change
  waits for the readers of that source alone (`work_wait`, `visual_follow`).
- The build of a chunk of a Volume, and a collision job that outlives its tick, read their pages
  into private copies of the region they need (`work_views_own`, `grid_part`), so no edit waits for
  them. What collides enters the world only in the tick that needs it: when its job ends decides
  nothing. A collision job reads the field alone (`Work_Slot.grids`), and a node of a Volume the
  coarse grid alone.
- An edit builds again the nodes its coarse grid reaches (`COARSE_SPREAD`), which are more than
  those over the chunks it changed: `Data_Source.spreads` tells them, `edits` what collides.
- Those copies overlap, so the pages decoded last are kept by the hash of their block (`Page_Memo`)
  and go to every job and edit that reads them again. It saves decoding and nothing else: which
  pages a world holds never depends on it, or a rollback would find another ground.
- What a Volume collides with next is built ahead (`volumes_update`): the tiles that wait for their
  turn, and those that come within reach of a source or of any body (`VOLUME_LEAD`). Results wait in
  the slots of their jobs.
- In Play the levels are chosen again once a view or a source moved a share of a chunk
  (`LOD_MOVE_CHUNK`), and at once on a `View.cut`.

## Tree and nodes

A quadtree, or an octree for volumes, up to one root, within the number of chunks of
`Terrain_Settings`. The nodes come from the coarse grid. What covers
an area stays until its replacement is ready. With `resident_distance` pages stream too; at 0 they
do once the pages of every source pass `Terrain_Settings.samples`, as far as fits, and below 0 never
(`reach.odin`, from the sources as they were loaded, the same on every end). An unloaded section
keeps its far nodes without collision: of a Volume, its root, built from memory at once.

## Limits in open worlds

- No overhangs in a Heightfield: join a Volume.
- Heightfields side by side with the same grid join by themselves; rotated ones do not.
- Volumes with the same grid, turn and scale join by themselves too, on each side with as many as
  touch it, when they stand a whole number of chunks along it from each other. Otherwise both stay
  closed there and `terrain.side_shifted` says so.
- Limits are in `source.odin` (`SAMPLES_MAX`, `CHUNKS_MAX`).
