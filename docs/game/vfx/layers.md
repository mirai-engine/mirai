# Particle modules and execution modes

## Standard modules

A `.particle` v19 layer can combine eight built-in behaviors without a custom program.

- Use `vortex_strength` and `vortex_pull` to swirl around local +Y, or `orbit_speed` and
  `orbit_radius` to rotate around it.
- Set `noise` and `noise_octaves` for curl turbulence and `radial_speed` for a radial burst.
- Set `ribbon_taper` and `ribbon_fade` for the tail and `velocity_align` to turn a moving sprite.
- Set `pivot` to the UV anchored at the particle on a Billboard, Velocity or Horizontal sprite.
  The default `[0.5, 0.5]` centers it. Use `[0.5, 1]` to pin the bottom edge as the sprite turns.
- Move a layer from its entity with `shape_offset`, in meters along the entity's axes. Its
  `radial_speed` still starts at the center of the shape.
- Choose `Cylinder` for columns and rings with height: `shape_size.x` is the radius,
  `shape_size.y` half the height, and a `shell` of 1 leaves only the side.
- Use `drag` and `spin_drag` for damping. Choose `Life`, `Loop`, `Clamp`, `Random_Frame` or
  `Random_Start` with `flipbook_mode`.

## Particle data in a Surface program

Sprites, ribbons, beams and blended mesh particles supply `ctx.particle_center` in the same
origin-relative world coordinates as `ctx.world_position`. Their `ctx.particle_velocity` is a
world vector in meters per second. A ribbon or beam gives its centerline at the fragment.
Mirai detects these reads automatically.

To pass a custom `float4`, write `visual.data[0] = value;` and `visual.given |= 1u;` in Vfx
`render`. Read `ctx.particle_data[0]` in Surface `evaluate`. For slots 0 through 3, the matching
bit of `ctx.particle_given` tells whether a value was supplied.

## What Mirai decides

Leave these alone unless you want something else; what you set is kept.

- `sort` `Auto` draws `Alpha` sprites back to front only where the order shows: they overlap and
  differ in color, light or texture. `On` and `Off` decide it. `Additive`, `Multiply` and `Distort`
  look the same in any order and are never sorted.
- Sprites are drawn by the convex outline of what their texture shows, over every frame of its
  flipbook, when that saves enough. There is nothing to author. A Surface program, `Horizontal`
  sprites, ribbons and beams keep their quads, and so do sprites of few pixels.
- `max_particles` 0 holds what the rate, the bursts and the lifetime need. Only a program with
  `//! births` has to say it.
- `light.range` 0 reaches as far as the intensity of each light shows (20 lux). `light.fraction` 0
  lights every particle while they fit in the world, then shares its lights between emitters.
- `Particle_Settings.capacity` 0 grows with what the emitters ask. Growing starts the particles of
  the world again, so set it if a level needs far more than 262144.

## How a layer runs

Mirai chooses a mode for each layer. A `stateless` layer computes particles from their actual
birth times and seeds. It needs no simulation slots. Rate births, scheduled bursts and
`vfx.burst` share one history. When capacity is reached the newest births win, including part
of a burst. Stopping and starting leaves the gap empty. A looping preview includes prewarm
and can seek directly when all layers are stateless.

Uniform gravity, drag, spin and orbit around an axis parallel to acceleration can run this way.
Noise follows bounded, smoothly interpolated curl paths. Local-space particles move with the
emitter. One opaque mesh can use deferred lighting and previous-age motion vectors.

A `stateful` layer tracks history for collisions, medium changes, attractors, vortex forces,
orbit across acceleration, ribbons, sub-emitters, programs, surface shapes, distance emission,
depth sorting, multiple meshes and particle lights. Lit sprites and lit blended meshes use
simulation for shadow visibility. Gravity and wind volumes matter only within the emitter's
reach and only when gravity or drag respectively is enabled. Non-silent [channels](channels.md)
use simulation and pair replayed births with those already shown.

Particles go over a mesh of `alpha_mode` `Blend` even when they are behind it. Give a pane that must
stay in front of its smoke a `transmission` over 0: glass keeps its order with them at each pixel.

Moving a world-space emitter or exceeding eight live birth windows after grouping keeps the
layer stateful until restart. Promotion carries over live births at their current ages.

The layer bar and `particle.inspect` show the asset choice. Check `mode` and `mode_reason` in
`particle.instance.inspect` or `particle.pool.inspect` for the running effect. For large
stateless layers the editor counts and audits a sample of up to 1024 instances.
