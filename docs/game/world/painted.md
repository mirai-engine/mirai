# A painted look

A stylized game keeps the lights, shadows and fog of the engine and changes how surfaces take
them, how the sky changes and how the image is graded. Nothing of it needs a `.Post` shader.

## Stylized surfaces

A material with `stylized` on reflects diffuse light alone, with no shine:

- `softness` is how wide the edge between light and shade is: 1 is the smooth falloff of a real
  surface, 0.05 a hard painted edge, and the side that faces a light is lit evenly.
- `shade` multiplies the light around it (sky and bounced light): the color and depth of its
  shadows. `[1,1,1]` keeps the light of the world; `[0.45,0.4,0.7]` is a deep violet shade.
- The shadows of the sun and the lights fall on it as on any surface; lights of spells light it.

```sh
$P material.set '{"material":"terrain/grass.mat","values":{"stylized":{"enabled":true,
  "softness":0.08,"shade":[0.55,0.5,0.8]}}}'
```

A Surface program sets `s.stylized=true`, `s.stylized_softness` and `s.stylized_shade` in its
`evaluate`; one entity changes them with `material_value` (`stylized`, `stylized_softness`,
`stylized_shade`, [look.md](look.md)). `unlit` is for what takes no light at all: it shows its
`emission` alone.

## Sky changes

A Sky program (`//! mirai sky`) draws the image of the whole sky once, when its material,
parameters or sun change: a few milliseconds, not something to do every frame.

- For a day cycle, have one game step write `^render.Environment_Scale` from the clock.
  `scale^ = {active=true, sun=0.5, sky={0.3,0.4,0.6}}` halves direct light and tints both
  skies in a blend. The atmosphere follows the sun. A separate background stays unchanged.
  Use `scale^ = {}` to restore the authored levels. Only the clock needs saving.
- With a lit atmosphere, `Sky.tint` scales the sky and its indirect light per channel.
  Use `[1,1,1]` for natural light or `[0.5,0.5,0.5]` to halve it. The direct sun and haze
  still follow the physical air.
- To blend between authored skies use `render.activate` with a duration.
- Clouds that drift: turn the entity of the `Sky` slowly; turning it draws nothing again.
- A painted backdrop that does not light the world: `use_background` with a `background_image`.
  `background_over_air` shows it over a lit atmosphere too (space, a dark interior).
- Less sky light in a cave, a ship or a windowless room: a `View_Volume` around it with `sky_scale`
  below 1, over `zone.blend`, while the view of the game is in it. The sky outside looks the same.

## Haze

A `Fog_Volume` in a `Box` as large as the level gives haze by distance without the air of an
atmosphere. `color` `[0,0,0]` scatters no light, so the haze is the flat `glow` (nits) of its
own; `falloff` thins it upwards so the sky stays clear above the horizon. Give `glow` about the
luminance of the sky at its horizon: much less shows as a dark band. A `Manual` exposure keeps its
color the same everywhere ([exposure.md](exposure.md)).

```sh
$P scene.write '{"entities":[{"name":"Haze","position":[0,0,0],"components":{
  "Volume":{"shape":"Box","extents":[2000,200,2000]},"Fog_Volume":{"density":0.02,
  "color":[0,0,0],"glow":[3600,4000,4800],"falloff":0.02}}}]}'
```

## Grading

`ColorGrade` is a built-in PostProcess program of four values: `tint` multiplies each channel (the
color of the lights), `offset` adds to it (the color of the shadows: `[-0.01,-0.01,0.02]` turns
them blue), `contrast` pulls each channel away from middle gray, and `saturation`. They are the
slope, offset, power and saturation of an ASC CDL. Make a material with it and put it in a layer of
the `View_Volume`; the `fade` of the layer shows less of it, and a layer off leaves the image as it
was. A grade that treats its shadows, midtones and highlights apart is a PostProcess program of the
project.

```sh
$P material.set '{"path":"looks/painted.mat","values":{"program":"ColorGrade"},
  "parameters":{"saturation":1.25,"contrast":[1.15,1.15,1.15],"offset":[-0.005,-0.005,0.01]}}'
$P scene.write '{"entities":[{"name":"Look","components":{"View_Volume":{
  "layers":[{"material":"looks/painted.mat","enabled":true}]}}}]}'
```

A `View_Volume` with a `Volume` grades only there (a cave, a dream), blended over `zone.blend`.

## Bloom

The glow around what is bright (the sun, a lamp, a spell) is `bloom` of the `lens` plugin, the
only bloom there is. A game from the `game` template has it; elsewhere add `"lens"` to `plugins`
and a `Lens_Volume`, which without a `Volume` is of the whole world:

```sh
$P scene.write '{"entities":[{"name":"Look","components":{
  "Lens_Volume":{"lens":{"bloom":0.04}}}}]}'
```

- `bloom` is the share of the light that spreads, with no threshold: 0.04 is soft, 0.1 a haze, 0
  none. What glows is what is bright, so raise the `emission` (nits) of a spell, not `bloom`.
- A `Lens_Volume` with a `Volume` blooms only there; without one, on the entity of a `Camera`,
  only in what that camera sees.
