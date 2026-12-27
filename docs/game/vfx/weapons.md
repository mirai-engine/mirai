# Weapon trails, slashes and flashes

Effects that follow a blade or a character: a trail behind a sword, a slash arc, a charge cone, a
muzzle flash. The emitter is a child entity of the weapon or the character, so it moves with it.

## Sword trail

A `Ribbon` effect (`Point`, speed 0, `rate` or `rate_over_distance`) on an entity at the blade:

- `ribbon_axis` `Emitter_Up`: the ribbon is wide along the +Y of the emitter where each point was
  born, so it lies in the plane of the blade. `Camera` (the default) turns it toward the camera.
- `ribbon_tile` (m): the texture of its material repeats every this many metres from the head of
  the ribbon, so it keeps its look at any speed. 0 spans it once from head to tail.
- `scale.x` widens it.

```odin
fx:=effect.PARTICLE_DEFAULTS
fx.shape, fx.speed, fx.rate, fx.lifetime = .Point, {0, 0}, 90, {0.25, 0.25}
fx.render, fx.ribbon_axis, fx.ribbon_tile, fx.blend = .Ribbon, .Emitter_Up, 0.5, .Additive
err:=effect.particle_save("assets/particles/sword_trail.particle", &types, {id=id, info=fx})
```

Start it at the swing and stop it after: each time it starts again it begins another ribbon, so
two swings never join, and neither do the points before and after a teleport (`core.Jump`). Each
birth of a [channel](channels.md) starts a ribbon of its own.

The swing of a clip starts and stops it as data: `vfx_animation.Particle_Animation_Span` on the
emitter entity names a span of the clips of its animated parent (`span`), or two markers (`span`
and `end_marker`), and optionally the action they count for. The trail runs while the span lasts
and stops when the clip ends or is interrupted. A one-shot sound or burst at a marker is a
[cue](../audio/cues.md).

## Slash arcs and charge cones

A `Mesh` effect whose `facing` is `Emitter` keeps the turn its emitter had when each particle was
born, rolled about its front by `rotation`; `scale` stretches its mesh along each of its axes,
constant for the whole effect. A Mesh particle blends as the `alpha_mode` of its material says:
`Opaque` and `Mask` are lit surfaces (debris), `Blend` covers what is behind by its opacity, and
`Additive` adds its light without darkening anything (glowing arcs, flashes). The `blend` of the
effect is for sprites, ribbons and beams only.

A Vfx program places each mesh on its own: in `render`, `visual.orientation` (a quaternion of the
world) takes the place of `facing` and `visual.scale` stretches that particle over the `scale` of
the effect. The Surface program of a blended material fades or erodes an arc with
`ctx.particle_life` (0 to 1) and `ctx.particle_color`, masks it with the `ctx.vertex_color` of its
mesh and rims it with `ctx.view_direction`. A program with `//! births` needs `max_particles`.

## Muzzle flash light

`light` gives the particles of a layer point lights that fly with them: each takes the color of
its particle (or `light.color`) and `light.intensity` by its alpha, so `color_over_life` dims and
tints it. A short burst with a fading alpha is a flash that lights the walls around the barrel
and goes out with the sparks. `light.fraction` lights only some of the particles and
`light.max_lights` caps the layer; they cast no shadows.

```odin
// Without a range it reaches as far as its intensity shows: here 6 m.
fx.light = {color = {1, 0.7, 0.4}, intensity = 800, radius = 0.05, max_lights = 1}
```

A layer with `render = .Light` draws nothing: one particle at the barrel is one light, and its
Vfx program may give the light its own color, intensity and range (`visual.light_color`,
`light_intensity`, `light_range`, `light_radius`). At most `Particle_Settings.max_lights` (128)
lights shine at once, those of `.Light` layers first; past that, the problem `vfx.lights_over`
names how many were left out.

## Local space

With `local_space`, particles move with the emitter: a flame on a swung torch stays on it. They
take nothing more from `inherit_velocity` than what goes faster than the emitter, and their meshes
are drawn coming from where the emitter was the frame before, without smearing.

## Darkening

`blend` `Multiply` multiplies what is behind a sprite by its color (scorch puffs, shadows of
smoke). It adds no light and is not lit.

## Heat, shockwaves and spell warps

`blend` `Distort` draws no color: what is behind the sprite, ribbon or beam shows shifted by
`distortion` metres at the particle (a heat shimmer over a barrel, the ring of an impact, the warp
of a portal). The shift follows the slope of the normal map of its `material`; without a material
it follows its soft puff, so a burst of `Distort` puffs is a shockwave with no texture. Overlapping
particles add their shift and the image shows once, and what stands in front of the effect is
never smeared over what is behind it.

```odin
fx.render, fx.blend, fx.distortion, fx.size = .Billboard, .Distort, 0.08, {1.5, 2.5}
```

## Lit smoke and moving flipbooks

A lit sprite whose material has a normal map is lit by the sun at each pixel by that map, as a
surface is; one whose material has diffuse transmission glows when the sun is behind it (backlit
smoke). `flipbook_motion` names a two-channel texture of the same tiles as the flipbook (red and
green: where each texel moves by the next frame, 128 still; import it with `--vectors`): the
frames slide into each other instead of cross-fading, so a flipbook of few frames looks smooth.
`flipbook_motion_scale` scales the motion; a Surface program reads how far it is between the
frames in `ctx.particle_frame`.

## Bones and transforms

A Vfx program reads a whole skeleton with `//! resource <name> bones` (`mirai_vfx_bones_count`,
`mirai_vfx_bone`, `mirai_vfx_bone_sample`) or a single tracked entity with
`//! resource <name> transform` (`mirai_vfx_transform`, `mirai_vfx_transform_at`). Bind each
resource inline in `Particle_Emitter.bindings` (via `vfx.binding_set` or the inspector) to the rig
entity or to any entity with a transform (such as a `Bone_Attachment` on a named bone or socket).
`mirai_vfx_transform_at(ctx, res, t)` interpolates between the previous frame (`t = 0`) and current
frame (`t = 1`) along the shortest rotation arc, so `initialize` can place sub-frame blade sparks
without `delta_time`.

A resource with no binding finds its own: the rig is that of the nearest entity the emitter hangs
from, and any resource takes the only entity of its name around the emitter ("Blade Tip" is
`blade_tip`). Bind it when two could match. What finds nothing returns `valid = false`.
