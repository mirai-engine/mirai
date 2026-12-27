# Footprints on the ground: the `imprint` plugin

Footprints and furrows in snow, mud and sand that move the vertices of the ground, so shadows,
reflections and GI see them.

## The field

A flat [grid of `vfx`](vfx.md#grids-and-stages) named `imprint` that follows the view. Its layer 0
is the height from rest, the compaction and the wetness, and it goes back to rest by itself. `relax`
must not pass 1 or it is unstable.

## Stamps

`Imprint_Stamp` on what steps casts a ray down each tick. `stride` 0 leaves a furrow; above 0,
alternate footprints. Without a `radius` it takes that, its `bottom` and its `reach` from the
`Collider` of its entity as it lies on the ground (`stamp_fit`); what it gives stays.

## What is drawn

- `Imprint_Ground` on the ground draws a deformable copy of its mesh, and of what hangs from it,
  inside the region: that covers terrain without knowing it. It is written every frame while stamps
  press and, with `live` in `Auto`, while the world has a flat grid `fluid`.
- `Imprint_Surface` adds fine detail and color to materials of a mesh. Terrain layers do not run
  programs, so there only the vertices move.
- **Physics does not sink.** What the grid says is presentation.

## Scene

An entity with the grid (cells of 2 to 10 cm, `follow_view`), an emitter with the program `Imprint`,
a silent channel `stamps` and a `Particle_World_Texture`; the ground with `Imprint_Ground`; the
bodies with `Imprint_Stamp`.
