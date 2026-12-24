---
name: world
description: Author an outdoor or indoor scene in a Mirai game - terrain, foliage, water, sky, sun,
  fog, lights, exposure, and what to do when an image is too dark or too bright.
---

# Game world

A scene is entities with components: a file of `assets/` written by `mirai rpc` or the editor.

## Map

- A whole scene in one `batch` file: [whole-scene.md](assets/whole-scene.md).
- Ground, hills, paths, trees and grass: [terrain-foliage.md](world/terrain-foliage.md).
  **Use the terrain and foliage plugins for natural ground and vegetation; never build them
  from cubes, planes or hand-made meshes.**
- Sea, lakes, fog: [water-fog.md](world/water-fog.md); biomes: [zones](world/water-zones.md). Parts
  that join, a base under the sea, rooms that flood: [modules.md](world/modules.md).
- Roads, rivers and meshes along a line of points: [splines.md](world/splines.md).
- A place with a gravity, a force, water, a trigger, a cost: [regions.md](world/regions.md).
- A blast, a cone of force, a grab or a stasis of bodies from code: [bodies.md](world/bodies.md).
- Sun, sky, indoor lights: [Light](#light). Brightness of the image: [Exposure](#exposure). Its
  color on the display: [display transform](world/exposure.md#display-transform); a stylized
  game (painted shade, sky changes, haze, grading): [painted.md](world/painted.md).
- An image that is too dark or too bright, step by step: [exposure.md](world/exposure.md).
- The color, the light or a material value of one entity, from code: [look.md](world/look.md).
- Walking on it, swimming in it: [character](character.md).

## Plugins

Use `"plugins": ["spawn","terrain","foliage","water","shapes"]` in `project.mirai`.
Water activates physics, fog and VFX. List any you need independently so they stay active
if you remove water. The world skips scene components whose plugin is inactive.

## Light

A new scene starts with a `Sky` and a `Sun`. Sky luminance is in nits, the sun in lux (a clear
noon is 100000), point and spot lights in candelas, rect lights in nits.

```json
{"method":"scene.write","params":{"entities":[
 {"name":"Sky","components":{"Sky":{}}},
 {"name":"Sun","preset":"sun"},
 {"name":"Look","components":{"View_Volume":{"exposure":{"compensation":0.5}}}}]}}
```

`scene.write` is how a scene changes: it names only what it adds or changes, and an entity is
matched by its `id` or its `name`. A component starts from its defaults and takes the fields
named. The `sun` preset aims it like the editor's sun, shining toward its -Z; a `View_Volume`
without a `Volume` is the whole scene.

- Sky: `luminance` times an `image` (2:1 equirectangular HDR) or a `material` whose program is a
  Sky program (`//! mirai sky`, `kind:"sky"`), or `atmosphere=true`: the air lit by the sun, so
  turning the sun changes the day (it shows in place of the others). A painted backdrop:
  `use_background` with a `background_image` (2:1) times `background` (nits) is what the camera
  and mirrors see while the sky lights. One `Sky` and one `Sun` are on; without a `Sky`, black.
- API: `"preset":"sun"` aims a new entity like the editor's sun; `scene.write {"root":"Sky",
  "entities":[{"components":{"Sky":{"atmosphere":true}}}]}` changes only the fields
  named of the entity `root` names.
- Indoor: no window, turn the `Sun` off (`"off":["Sun"]` beside the `components` of its entity); a
  window shows the `Sky`. Light with `Point_Light`, `Spot_Light` (lit whole over the `inner` share
  of its `angle`, then fading; 1 a hard edge) and `Rect_Light` (`range` in metres, toward their -Z).
  Emission is in nits. A cave lit mostly by its bounces raises the `indirect` of its lights, or all
  of it with a `Bounce_Light`. A light in its torch turns off `shadows`, at no cost.
- Zones: a `View_Volume` or `Fog_Volume` with a `volume.box(half)` or `volume.sphere(radius)`
  applies only inside it, with its `zone.blend` metres of edge and its `zone.priority`; without a
  `Volume` it is the world's. A `Volume` with `extents` and no `shape` is the
  whole world: the problem `volume.unbounded_extents` says so.

## Exposure

Auto by default, and a sunny scene needs nothing else: it meters the light, and in the sun a shadow
in view does not brighten what is lit. A `View_Volume` sets it: for the whole world; with a
`Volume`, for a place; on the entity of a `Camera`, for what is seen through that camera. An image
too dark or too bright, step by step: [exposure.md](world/exposure.md).

## Pitfalls that fail silently

- No enabled `Sky` and `Sun` (or a `Sun` with `illuminance` 0): a black image, not an error.
- A `View_Volume` on the entity of a `Camera`: no other camera, nor the editor's view, takes it.
