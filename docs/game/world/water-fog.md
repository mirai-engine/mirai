# Water, fog and haze

## Water

Water is a physics `Fluid` in the `Volume` of its entity ([regions](regions.md)): bodies float on
it, characters swim in it ([character](../character.md)). The `water` plugin draws every fluid as
water (add `"water"` to `plugins`; it brings `fog`). Without the plugin the fluid still simulates
and is invisible.

```sh
P="mirai rpc --project ."
$P scene.write '{"entities":[
  {"name":"Sea","position":[0,2,0],"components":{
    "Volume":{"shape":"Plane"},"Fluid":{"density":1025},"Water":{},"Fluid_Waves":{}}},
  {"name":"Breeze","components":{"Wind":{"speed":6,"gusts":0.5}}},
  {"name":"Pond","position":[30,0,10],"components":{
    "Volume":{"shape":"Box","extents":[6,1.5,4]},"Fluid":{"density":1000},"Water":{}}},
  {"name":"Lake","position":[-40,1,0],"components":{
    "Volume":{"shape":"Outline","extents":[0,2,0]},"Fluid":{"density":1000},"Water":{},
    "Spline":{"count":5,"points":[{"position":[0,0,0]},{"position":[24,0,-4]},
      {"position":[30,0,10]},{"position":[12,0,8]},{"position":[4,0,20]}]}}},
  {"name":"Creek","position":[30,0,-10],"components":{
    "Fluid":{"density":1000},"Water":{},
    "Spline":{"count":3,"points":[{"position":[0,0,0],"width":3,"height":1,"speed":1.5},
      {"position":[6,0,-10],"width":3,"height":1,"speed":2.5},
      {"position":[0,0,-20],"width":4,"height":1.2,"speed":1}]}}}]}'
```

- A `Plane` volume is every point below the height of its entity, to the horizon: a sea. An
  `Outline` volume is a lake: the water over the loop of the points of the `Spline` of its entity
  (their `x` and `z`, straight from each to the next and from the last back to the first), from
  `extents.y` under the entity to `extents.y` over it, the top being the surface. Put the points
  on the shore, under the hills around it: what is outside the loop is dry, a cave beside the lake
  too. A `Box` volume (`extents` is half its size, times the scale of the entity) is the same with
  a rectangle: a pool. Only the surface is drawn: the ground or a basin around it are its walls.
- A river is a `Fluid` on a `Spline` ([splines](splines.md)) instead of a `Volume`:
  each point lies on the ground, and its water is the `height` of the point deep over it and as
  wide as the point, level across, flowing toward the last point at the `speed` of the point; what
  floats drifts with it. Its surface never rises from the first point to the last. The `current`
  of the `Fluid` adds a flow across (`x`, to its right) and up; its `z` stays 0. It ends at its
  first and last point. A body in two waters at once, across the mouth of a river, floats in both.
  Where it runs into a lake or the sea, the one the physics takes there by the `priority` of each
  `Fluid` is drawn.
- An upright `Cylinder` volume is a round pool. A `Sphere`, a `Capsule` or a leaning `Cylinder` is
  full to its highest point: bodies float in it, but no surface is drawn. None takes `Fluid_Waves`.
- Density 1000 is fresh water, 1025 the sea; 0 is the air of a room under the sea: give its `Fluid`
  a higher `priority` than that of the water it cuts. Swimmers, the drawn water, its fog and the sun
  end at the shape of its `Volume`: a `Box`, or for a hull or a dome a `Capsule`, a `Cylinder` or a
  `Sphere`, turned as the entity is. Its `fill` floods it from its floor up. A frame draws the 8
  waters and the 16 dry rooms nearest the view.
- `Fluid_Waves` makes waves on a sea or a lake, from the `Wind` of the world (a `Wind` with no
  `Volume` blows everywhere) and its own trains; bodies float on them and swimmers ride them.
- `Water` changes the look: its `material` (a `.mat`), how it absorbs and scatters light (which
  gives its shafts) and caustics. `caustics` is their strength: 1 is what the surface makes, and
  over 1 only their bright lines grow. `caustics_size` spreads their light and shade apart: 1 in a
  pool, 2 by default, 3 or 4 on ground 15 m deep or more. `caustics_speed` is how fast they move,
  which the waves of `Fluid_Waves` do not change; a spectral ocean makes and moves its own. Through
  the API, `{}` adds it at its starting value, `water.WATER_DEFAULT`.
- Set `Water.shore_foam` to the depth in metres where you want foam against opaque ground
  and objects. The default is zero. The built-in glass surfaces measure depth along the view.
- Spectral oceans show foam on folding crests. High and Ultra Detail also keep foam trails
  around the camera. Underwater views skip the foam simulation on a single screen.
  At Low and Medium volumetric fog, Auto keeps the shafts of sunlight and the caustics on the
  seabed while omitting the caustic pattern from the shafts.
- `start_distance` of `Water` keeps what is nearer than it to a camera under the surface clear, and
  the water hides what lies past it as gradually as from the eye: a murky sea where the hands, the
  sand and the fish close by stay crisp. The light under the water and its look from above stay.
- Code: `phys.Fluid{density=1025}` with `volume.plane()` is a sea, `phys.FLUID_DEFAULT` with
  `volume.outline(depth)` and a `volume.Spline` a lake, with `volume.box(half)` a pool, and
  `phys.Fluid{priority=1}` with `volume.box(half)` a dry box.
- Regions where the same sea looks another way, a dark cave or a biome of kilometres:
  [water-zones.md](water-zones.md).

## Fog and haze

`Fog_Volume` (plugin `fog`) is a medium that dims what is behind it and shows the shafts of the
sun and lights through it, in the `Volume` of its entity, of any shape with a border (`blend`,
`priority`). Particles and smoke behind it are fogged as the scene is. The haze over the whole
world, out to the sky, is not a fog: it is the air of the `Sky` (raise its `mie` for a hazier day).
A `Fog_Volume` added to an entity without a `Volume` brings a `Box` of 10 m. One spawned by code
without it, or with a shape `Unbounded` or that the shaders do not weigh, fills nothing
(`fog.volume`).

```sh
$P scene.write '{"entities":[{"name":"Valley mist","position":[0,0,0],"components":{
  "Volume":{"shape":"Box","extents":[100,8,100]},"Fog_Volume":{"density":0.03,"falloff":0.2,
  "wisp_size":20,"drift":[0.5,0,0.2]}}}]}'
```

- `density` is per metre, about the share of light stopped by each metre; the starting value is a
  heavy fog, and haze is a fraction of it. `anisotropy` above 0 scatters forward: the sun glows
  seen through it. `falloff` thins it with height from its `density` at the bottom of its `Volume`
  (ground mist): put the bottom of the box where the mist is thickest. A `Plane` has no bottom, so
  it does not thin.
- A `wisp_size` or a `drift` of its own makes wisps and banks that drift and change by themselves;
  `density` is their mean. `variable` makes them at their starting size, and a `wisp_size` of 0
  without it, none.
- `glow` (nits) is light the fog gives off on its own: where it is thick it shows that luminance
  over the light it scatters, as a haze lit from nowhere (a magic mist, the glow of a cave).
- `sun_scale` and `ambient_scale` scale the sun and the light around (the sky, the probes) that fog
  and water scatter inside the volume, not what reaches its walls; lamps and `glow` stay. Both at 0
  keep daylight out of the fog of a cave; with a density of 0 and `Add`, they only dim.
- Each view draws the 64 volumes it sees of the highest priority and, among equals, the nearest.
- The player turns fog off with `Graphics_Settings.fog` (bind a `check_row` to it): no `Fog_Volume`
  is drawn and the view under water is clear to any distance. The light, the surface and the
  caustics of the water stay, and so does its look from above.

## Pitfalls that fail silently

- A `Plane` with the entity at the wrong height: everything below it is water, even a cellar. A
  lake in the mountains is an `Outline`, not a `Plane`.
- A `Fluid` without a `Volume`, in the whole world, or with density 0 in a `Plane`, is not made
  (`physics.fluid`); an `Outline` without a `Spline` of 3 to 64 points that close some area holds
  nothing (`volume.outline`). Two fluids that meet at the same `priority`: `physics.fluid_overlap`
  (dry boxes that meet are air either way and are no problem).
- `Fluid_Waves` on a river or a round volume makes no waves: the problem `physics.fluid_waves`.
- A river whose points have no width or no height, or sit at the same place seen from above, or
  whose `Fluid` has a `current` along it (`z`), is not made (`physics.fluid_path`).
- A fog that hides the whole view is a `density` too high: lower it before touching exposure
  ([exposure.md](exposure.md)).
