# Water: the `water` plugin

`plugins/water` (`Runtime`, `Shaders`; depends on `physics`, `fog`, `vfx`) renders every
[physics `Fluid`](../../mirai-physics/references/physics.md#fluids) (`phys.fluids_in`) as water
(one source of truth; zero passes/instances when absent). External `fluids` plugin
(<https://github.com/tomaszbk/mirai-fluids>) integrates via its `water_fluids` bridge and
`Water_Settings.surface_program` (default `Water_Surface`).

## Appearance

- `Water` overrides `WATER_DEFAULT`; without an explicit `.mat`, derives a glass material with
  water IOR, `Water_Surface`, and `Water` absorption/scattering.
- **Surface**: open-bottom [glass](../../mirai-rendering/references/materials.md#glass) grid
  (`surface_build`) snapping to camera in `SURFACE_STEP` increments with doubling rings and shared
  level edges. Planes extend to horizon; prisms clamp outer vertices to `Sheet.loop` (basin/ground
  forms walls); rivers (`volume.Spline` + `Fluid`, `river.odin`) build a level ribbon along
  `phys.fluid_path` storing current velocity in vertex color and terminating at higher-priority
  water.
- **Waves**: uploads CPU-evaluated `wave_terms` (f64 phase reduction from pass origin, interpolated
  physics time) to `water_waves.slang` (`water_sheet` in `Geometry` displaces prisms and wavy
  planes; fades waves shorter than 4 ring cells). `Water_Surface` (`water_surface.slang`)
  perturbs normals with `water.slang` detail trains. The pixel footprint along
  each wave band filters its slope. Unresolved slope covariance widens and orients the GGX
  lobe. Open water bends directional crests over a long repeat. Rivers and the caustic atlas
  keep the short periodic trains. Roughness sets the lobe width independently of normal detail.
- **Spectral ocean** (`ocean.odin`): first `Fluid_Waves.model == Fourier` plane per world
  (up to `OCEAN_WORLDS`; additional Fourier planes draw flat; full math in
  [oceanography](../../../../docs/oceanography/oceanography.md) and summary in [waves](waves.md)).
  CPU `phys.spectrum_mode` uploads modes once per spectrum change. In `Geometry` the spectrum
  and FFT passes feed `water_ocean_resolve.comp`. It writes three RGBA16F maps per cascade
  straight into level 0 of their storage textures (no buffer copies).
  A holds displacement, height and `lambda dDx/dz`. B holds slopes and the diagonal terms
  `lambda dDx/dx`, `lambda dDz/dz`. C holds their three second slope moments.
  `water_ocean_mips.comp` box-filters two levels per dispatch in place. `Water_Ocean` samples
  all five moments with the same gradients for an anisotropic lobe. `water_ocean_foam.comp`
  accumulates foam where the summed Jacobian is below `Water.foam_bias` in a wrapping
  camera-centered grid (f32 state, R8 texture written in place).
- **Ocean culling** (`band_seen`): a conservative cone around the frame view against the band
  `[top - reach, top + reach]`. Out of view, mips, foam and every plane's sheet are skipped; the
  light under the water still gets level 0 while the eye is at or under the band top and water
  is wet; otherwise no ocean pass runs. Two or more local players disable it. Foam restarts
  fresh after a frame without it. Nested views (portals) are not considered.
- Glass integrates absorption and sky scattering along the view from either side. The fluid
  supplies a [fog medium](../../mirai-plugins/references/render-plugins.md#media-from-other-plugins)
  below its troughs for sun shafts and local lights that scatter. Each frame it publishes its
  bodies, caustic pattern and band of waves through
  [`render.frame_media`](../../mirai-rendering/references/views.md#extension-hooks-and-constants)
  (`media_publish`): the engine's `sun_through` refracts, attenuates, patterns and forward-scatters
  the sun for everything it lights under the water (opaques, glass, blends, particles, fog and dry
  cabins), and `medium_through` takes lamps and probe rays through the mean surface. Emission
  travels only on the outgoing path. Submerged eyes report surface-to-eye diffuse loss via
  `frame_eye_medium` for auto-exposure.
- **Caustics, band, Fresnel & Atlas**: `water_caustics.comp` (`Simulate`, "water under") projects
  detail trains (or spectral cascade `CAUSTIC_CASCADE` = 29.3 m) onto 5 depth planes (1.5, 3, 6,
  12, 24 m; RGBA16F planes 0-3 plus one for the deepest), blurred over sun disc + finer-cascade
  slope variance (`Water_Settings.caustics_sharp` disables disc blur; `light_unrippled` skips the
  iWave ripple focus; `shafts_unpatterned` makes the fog shafts even). `water_band.comp` writes the
  displaced surface of the first plane with waves over 256² texels of 0.5 m around the camera when
  the view sees its band, so points within reach of the still surface see the real waves.
  Exact Fresnel gates sun/sky transmission; `Water.atlas` adds unshadowed Atlas scatter (off by
  default: double-counts volume scatter).
- **Waterline, eye & dry boxes**: `water_over` (`Blend`) draws the lens waterline when the near
  plane crosses a surface. `frame_solid_top` passes each water surface's wave height and
  higher-priority dry cuts (`Solid_Cuts`, extended 1 mm behind fitted walls) to glass and fog using
  each box's interpolated pose. `glass_layer.frag.slang` discards water fragments inside any dry
  cut from above or below without deforming `water_sheet` or spawning floor quads; `solid_segment`
  integrates only the wet ray segments before and behind windows or dry rooms, including open-top
  glass-bottom hulls viewed from the air.
- Pass uploads shift bodies relative to `Pass.origin` (`bodies_relative`) and wrap detail/caustics
  world coordinates (`water_detail_place`) for far-origin precision.

## What physics shows

`water_bodies` (`fixed`, after `physics_step`) reads `phys.fluid_bodies` (one-way presentation,
outside rollback) and emits to `vfx` channels:

- `CHANNEL_SPLASHES`: entry faster than `SPLASH_SPEED` (throttled by `SPLASH_PAUSE`).
- `CHANNEL_SPRAY`: probes `SPRAY_PROBES` around view every `SPRAY_PAUSE` ticks (`phys.fluid_fold`)
  where `J < Water.foam_bias` (using bias instead of `J < 0` so storm crests visibly shed mist).
- `CHANNEL_BUBBLES`: bodies > `BUBBLE_UNDER` deep moving > `BUBBLE_SPEED` (`BUBBLE_PAUSE`).
- `CHANNEL_MOTES`: suspended particles around submerged view (`MOTE_PAUSE`).
- **Wetness**: fixed-capacity `Water_Wet` tracks submersion and dries over `WET_SECONDS` (paused
  while asleep in water). `water_wet_render` (`render`, after `render_sync`) sends quantized
  `WET_LEVELS` updates via `instance_wet_set` to body and child instances
  ([wetness](../../mirai-rendering/references/materials.md#evaluation)).

## Sound

`water_hearing` (`late`, before `audio_reverb`/`audio_buses`) writes
[`Audio_Medium`](../../mirai-gameplay/references/libraries.md#audio) per listener from
`phys.fluid_at` and `Water_Acoustics` (applying `lowpass`/`reverb`, or `Audio_Settings`
`"underwater"` snapshot via `audio.medium_own`), with `surface_band` hysteresis and `enter`/`exit`
fades.

## Scene

Requires a `Fluid` + `Volume` entity (optional `Water`, `Fluid_Waves`) plus `Particle_Channel`
emitters (`splashes`, `bubbles`, `motes`, `spray`). See demo `raft_oceanography/*` scenes and
physics gallery station 23 (L-shaped `Outline` pool + river).

## Limits

- Max `CAPACITY` fluids + dry boxes per frame (nearest by bounds, deterministic entity tie-break).
- Prisms draw surfaces only (ground/basin forms walls); medium, shafts, caustics, and inside tests
  use the prism's bounding box, and concave loop notches may leave a 1-cell triangle.
- Far waves faded out of outer sheet rings remain active in physics (distant floaters may diverge).
- The lens waterline appears within `LENS_WIDTH` of the near plane. A view has one enclosing
  glass medium. Dry cuts follow authored boxes, including pitch and roll. A curved window
  mesh alone does not define the shape of the dry space.
