# Water: the `water` plugin

Draws every [`Fluid`](../../mirai-physics/references/physics.md#fluids) of physics; without any it
costs nothing. Guide: [water and fog](../../../../docs/game/world/water-fog.md). Waves:
[waves](waves.md). Simulated fluids are the external plugin `fluids`
(<https://github.com/tomaszbk/mirai-fluids>).

## Appearance

- `Water` is optional: it sets color, clarity and foam. Without a `.mat` the material is derived, a
  [glass](../../mirai-rendering/references/materials.md#glass) with the program `Water_Surface`.
- **One surface:** physics evaluates the waves and the shader repeats the same terms, so what floats
  matches what is drawn. Waves too short for the grid pass to the normal, and what does not fit in a
  pixel, to the roughness.
- **Rivers** are a `Spline` with a `Fluid` and carry their current. Basins draw no walls: the ground
  does.
- **Spectral ocean:** one per world draws, the first `Fourier` plane, on the GPU with the modes of
  the CPU. Out of view it stops, except the light under the water while the eye is in it.
- **Light under the water** is one: `render.frame_media` gives the engine the bodies, the caustics
  and the waves, and it refracts and dims the sun and lamps for everything
  ([hooks](../../mirai-rendering/references/views.md#extension-hooks-and-constants)). The scattering
  is of the [fog](../../mirai-plugins/references/render-plugins.md#media-from-other-plugins). Do not
  add another: it would count twice.
- **Dry rooms** (`Fluid` of zero density) cut water, fog and surface without a second mesh, also
  through windows, by the shape of their `Volume`: box, sphere, capsule or cylinder
  (`shape_interval.slang`, one for every reader).
- **Zones** (`zones.odin`): a `Water` with a `Volume` and no `Fluid` changes what the water there
  takes, scatters and gets of the sun and of the sky without probes (`ambient_scale`), at each point
  by its weight. They go to `frame_media`, which the glass of the surface, the fog, `sun_through`
  and `medium_through` read; `optics_zoned` is their CPU twin. A dry room in one keeps its light.

## What physics shows

`water_bodies` reads physics and asks `vfx` for splashes, spray, bubbles and motes, one way and
outside rollback, by channels of those names. Bodies get wet and dry with time
([wetness](../../mirai-rendering/references/materials.md#evaluation)).

## Sound

It writes [`Audio_Medium`](../../mirai-gameplay/references/libraries.md#audio) per listener, by
`Water_Acoustics`.

## Scene

A `Fluid` and a `Volume`, and `Particle_Channel` emitters for `splashes`, `bubbles`, `motes` and
`spray`. Examples in `demo/assets/raft_oceanography`.

## Limits

- Medium, caustics and the test of being inside use the box of a pool, not its outline.
- A far floater can differ from the water drawn under it, where short waves fade.
- A dry room is an authored volume: the shape of a curved window does not define it. An outline cuts
  what is drawn by its box.
- A sphere, a capsule or a leaning cylinder of water has no drawn surface.
- Portals do not count for deciding whether the ocean is seen.
