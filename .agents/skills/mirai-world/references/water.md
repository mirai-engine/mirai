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
  physics time) to `water_waves.slang` (`water_sheet` in `Geometry` displaces prisms, wavy planes,
  and dry-box cuts; fades waves shorter than 4 ring cells). `Water_Surface` (`water_surface.slang`)
  perturbs normals with `water.slang` detail trains matching caustics.
- **Spectral ocean** (`ocean.odin`): first `Fluid_Waves.model == Fourier` plane per world
  (up to `OCEAN_WORLDS`; additional Fourier planes draw flat; full math in
  [oceanography](../../../../docs/oceanography/oceanography.md) and summary in [waves](waves.md)).
  CPU `phys.spectrum_mode` uploads modes once per spectrum change. In `Geometry`:
  `water_ocean_spectrum.comp` -> `water_ocean_fft.comp` -> `water_ocean_resolve.comp` write 2
  RGBA16F maps/cascade (A: displacement, height, `lambda dDx/dz`; B: slopes, `lambda dDx/dx`,
  `lambda dDz/dz`) plus box-filtered mips (`water_ocean_mips.comp`). `water_ocean_foam.comp`
  accumulates foam where summed Jacobian `< Water.foam_bias` into a wrapping camera-centered R8
  grid (`OCEAN_FOAM_SIDE`). `Water_Ocean` (`water_ocean_surface.slang`) fades cascades at 2–4
  texels/px with Toksvig roughness widening and layers Jacobian + grid foam (`1 / J`) as fuzz.
- **Medium & underwater lighting**: glass handles above/below/traced absorption and scattering. Each
  fluid submits a `fog` medium under its lowest trough for sun shafts (`scatter_color`, cut by
  higher-priority dry boxes, [render
  plugins](../../mirai-plugins/references/render-plugins.md#media-from-other-plugins)).
  `water_light.comp` (`Lit` stage before fog) attenuates `Direct` along refracted sun path through
  the waved surface, attenuates indirect/emission vertically by `diffuse_share`, and adds forward-
  scattered sun diffuse (`MEDIUM_ANISOTROPY`/`DIFFUSE_COSINE`) — shadow maps do not see water.
  Submerged eyes report surface-to-eye diffuse loss via `frame_eye_medium` for auto-exposure.
- **Caustics, shafts, Fresnel & Atlas**: `water_caustics.comp` (`Lit`) projects detail trains (or
  spectral cascade `CAUSTIC_CASCADE` = 29.3 m) onto 5 depth layers (1.5, 3, 6, 12, 24 m), blurred
  over sun disc + finer-cascade slope variance (`Water_Settings.caustics_sharp` disables disc blur;
  `light_unrippled` skips iWave ripple refraction; `shafts_unpatterned` disables patterned fog
  shafts via `fog.Sun_Pattern`). Exact Fresnel gates sun/sky transmission (`Medium.top_ior`);
  `Water.atlas` adds unshadowed Atlas scatter (off by default: double-counts volume scatter).
- **Waterline, eye & dry boxes**: `water_over` (`Blend`) draws the lens waterline when the near
  plane crosses a surface. `frame_solid_top` tells glass the exact wave height above the eye.
  Higher-priority dry boxes cut `water_sheet` down to their floor (extended 1 mm past walls; snaps
  vertices within 1.5 cells). Inside a dry box, `frame_solid_top` limits the surrounding
  water to the floor at the eye. A second exit face would compete with the sheet there.
  The surface filters detail waves at the pixel footprint along each wave direction.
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
- Waterline appears only within `LENS_WIDTH` of near plane; inside a dry box, exterior water has no
  medium (one camera solid per view).
- Underwater absorption uses the sun path for all direct light; local lights and GI probes do not
  attenuate through water.
