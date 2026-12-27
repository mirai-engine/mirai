# Water that changes from place to place

A sea ([water](water-fog.md)) can look another way in a region: by zones, or by maps of all of it.

## Zones

A `Water` on an entity with a `Volume` and no `Fluid` makes no water: it says how the water around
looks there, as a red kelp forest or a dark cave of the same sea. It changes what the water takes
and scatters of the light (`attenuation_color`, `attenuation_distance`, `scatter_color`), its
`caustics`, the sun left in it by `sun_scale` and, by `ambient_scale`, the light of the sky that
reaches what no GI probes light: 0 in a cave, or the sky tints its walls and the arms of the
player. `start_distance` too, for a camera in the zone: 0, its default, begins the water at the
camera even where the sea around stays clear for some metres, so repeat the value of the sea to
keep it. The surface keeps the look of its `Fluid`.

```sh
P="mirai rpc --project ."
$P scene.write '{"entities":[{"name":"Jelly caves","position":[260,-90,0],"components":{
  "Volume":{"shape":"Capsule","extents":[20,40,0]},"Water":{"attenuation_color":[0.5,0.3,0.8],
  "caustics":0,"sun_scale":0,"ambient_scale":0,"zone":{"blend":8,"priority":1}}}}]}'
```

It is of the place, not of the camera: from outside it is a colored body of water, which changes
over `zone.blend` metres inside its border. A `Water` added to an entity with no `Volume`, `Fluid`
or `Spline` brings a `Box`; for a river, name its `Fluid` or `Spline` before its `Water`. `Add` puts
what it takes and scatters over what is below. Any shape but an `Outline` (`water.zone`); the 16
nearest the view are drawn, whichever way it looks.

## Biomes of a whole sea

For regions of any outline over kilometres, give the `Water` of the `Fluid` maps seen from above.
They change its water by `x` and `z` in place of its colors, at the same cost however many regions
they hold. Zones go over them, so a cave under a biome keeps its own water.

```sh
mirai import assets/sea/biome_loss.png assets/sea/biome_scatter.png --data
$P scene.write '{"entities":[{"name":"Sea","components":{"Water":{
  "loss_map":"sea/biome_loss.tex","scatter_map":"sea/biome_scatter.tex",
  "map_bounds":[-2000,-2000,4000,4000]}}}]}'
```

- `loss_map`: `rgb` is what the water absorbs of each color, in 1/m; `a` multiplies `caustics`.
- `scatter_map`: `rgb` is what it scatters, in 1/m, never over what it absorbs; `a` multiplies the
  light of the sun in it. Without this map it scatters its `scatter_color` of what it absorbs.
- `map_bounds` (m): the lowest `x`, the lowest `z`, the size along `x` and along `z`. The first
  texel of the first row is at the lowest corner; past the border its last texels go on.
- The number a texture reads is the value, in any format: 0 to 1 in 8 bits, in steps of 0.004 1/m
  with `--data`. An image imported with `--srgb` is decoded as it is read, with finer steps near 0
  for clear water, whose losses are around 0.01 to 0.1 1/m; its `a` stays linear. An `.exr` imported
  with `--data --uncompressed`, or a texture made in code as `RGBA16F` ([look](look.md)), holds
  any value, `a` above 1 too.
- One map without the other works. Without size in `map_bounds` they cover the box of a lake or a
  pool; over a sea, which has no end, they do nothing (`water.map`).
