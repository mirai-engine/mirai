# Water: the `water` plugin

Draws every [`Fluid`](../../mirai-physics/references/physics.md#fluids) of physics; without any it
costs nothing. Guide: [water and fog](../../../../docs/game/world/water-fog.md),
[zones and maps](../../../../docs/game/world/water-zones.md). Waves: [waves](waves.md).
Simulated fluids are the external plugin `fluids`
(<https://github.com/tomaszbk/mirai-fluids>).

## Appearance

- `Water` is optional: it sets color, clarity and foam. Without a `.mat` the material is derived, a
  [glass](../../mirai-rendering/references/materials.md#glass) with the program `Water_Surface`.
- The surface instances carry `water`, so the renderer draws them in their
  [own passes](../../mirai-rendering/references/materials.md#water), in order with submerged glass.
- **`Water.opacity`** is of the view that enters: it lowers the transmission of the derived glass
  and tints it, and `clear_exit` keeps the sky whole from below. At 1 the surface is no glass.
- **`Water.start_distance`** is of the view from under the surface. `water_eyes` gives it to
  `render.frame_eye_medium` for the eye of the View and of each local player (also in a dry room
  under it), from the first water in priority order over that eye, with the wave top and the dry
  cuts. The ways of the view alone read it (`media_clear`): the solid of the glass, its reflection
  from inside as part of its way, blends and particles, and the fog. The light coming down, the view
  from above and the cameras of textures and portals ignore it. A river has no medium. The
  zones over the eye change that start by their weight there (`zones_start`), as what they absorb.
  With `Graphics_Settings.fog` off it is `CLEAR_VIEW` for those eyes, whatever the water says.
- **One surface:** physics evaluates the waves and the shader repeats the same terms, so what floats
  matches what is drawn. Waves too short for the grid pass to the normal, and what does not fit in a
  pixel, to the roughness.
- **Rivers** are a `Spline` with a `Fluid` and carry their current. Basins draw no walls: the ground
  does.
- **Spectral ocean:** one per world draws, the first `Fourier` plane, on the GPU with the modes of
  the CPU. Out of view it stops, except for the single cascade that makes caustics in sunlight
  underwater.
- **Line on the lens** (`water_over`): the vertex stage finds the surface at the corners of 48 x 27
  cells of the near plane and drops those it cannot cross (`water_crosses`); pixels find it only in
  the rest. Both stages use the same wave band when available, otherwise Newton. A cell near
  a fold always draws, since Newton jumps between sheets there. The band spans 128 m. Low and
  Medium Detail use 1 m cells and the first three Fourier cascades, High and Ultra use 0.5 m
  cells and all four.
- **Light under the water** is one: `render.frame_media` gives the engine the bodies, the caustics
  and the waves, and it refracts and dims the sun and lamps for everything
  ([hooks](../../mirai-rendering/references/views.md#extension-hooks-and-constants)). The scattering
  is of the [fog](../../mirai-plugins/references/render-plugins.md#media-from-other-plugins). Do not
  add another: it would count twice.
- **Dry rooms** (`Fluid` of zero density) cut water, fog and surface without a second mesh, also
  through windows, by the shape of their `Volume`: box, sphere, capsule or cylinder
  (`shape_interval.slang`, one for every reader). They have a budget of their own, `ROOMS` (16),
  beside the `CAPACITY` (8) of the waters with waves; both take the nearest. Their order does not
  depend on the eye: a room that comes, goes or moves lights again its own bounds alone.
- **Zones** (`zones.odin`): a `Water` with a `Volume` and no `Fluid` changes what the water there
  takes, scatters and gets of the sun and of the sky without probes (`ambient_scale`), at each point
  by its weight. They go to `frame_media`, which the glass of the surface, the fog, `sun_through`
  and `medium_through` read. A dry room in one keeps its light. The 16 nearest go, by distance:
  never cull them here by the frustum, since each one that comes or goes restarts the light kept
  over frames in its bounds. The view only breaks ties of distance past 16. The renderer leaves out
  of the shading of each view, and of nothing else, those it cannot meet (`media_zones_seen`).
- **Maps** (`Water.loss_map`, `scatter_map`, `map_bounds`): the same by `x` and `z`, one read of
  each `.tex` at a point (`media_map`), under the zones. Without a size they take the box of a fluid
  that ends (`water_map_bounds`). `media_water_at` is the one place that
  puts both together; `optics_at` of `zones_test.odin` is what the tests hold the pixels to. What
  knows a water only by where it is (its glass, its fog, the eye) finds it with `media_body_at`.
  `solid_way_body`, which the sheet (`solid_way`) and the blends under it (`medium_scattered`)
  share, spaces its three stretches by the loss with the zones, and reads each halfway through what
  it sends, never by the length of the view: else distant geometry and the open water beside it read
  other places and a seam shows, or the horizon takes the color of a biome far away. Each stretch
  takes a zone by its metres of it (`media_zone_metres`), one look for each zone and no walk of the
  faces; the last, by those near its start.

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
