# Water: the `water` plugin

`plugins/water` (`Runtime`, `Shaders`; depends on `physics`, `fog` and `vfx`) draws each
`Fluid` of [physics](../../mirai-physics/references/physics.md#fluids) as water, from the
same fluids in which bodies float (`phys.fluids_in`): one datum, one place. Without volumes it
adds no instances or passes. `water` does not depend on `fluids` (an external plugin,
<https://github.com/tomaszbk/mirai-fluids>): its `water_fluids` bridge emits the wakes of floating
bodies, draws the foam of the fluid grid over the water bodies (`water.bodies_bind`) and bends the
surface with the grid waves through `Water_Settings.surface_program`, the project setting that
names the Surface program of a water without its own material (empty or unknown:
`Water_Surface`).

## Appearance

- `Water` on the `Fluid` entity changes its appearance; without it, `WATER_DEFAULT`.
  `material` is a `.mat` like any other; without it, a glass derived with the water's IOR, the
  `Water_Surface` program and the absorption and scattering of `Water`.
- **Surface.** A [glass](../../mirai-rendering/references/materials.md#glass) solid: a sheet open
  underneath, a grid generated once (`surface_build`) that follows the camera in steps of
  `SURFACE_STEP`, with cells that double outward by rings and whose edges between levels share
  vertices. That of a plane goes on to the horizon; that of a prism (a lake of an `Outline`, a
  pool of a `Box`) ends at its loop, which `water_sheet` reads with the bodies (`Sheet.loop`): its
  vertices outside it go onto its nearest edge, so a lake sits in its basin and its walls are the
  ground or the banks around it. Water along a path (a `volume.Spline` with a `Fluid`: a river) is
  a ribbon along the curve of the points the physics follows (`phys.fluid_path`, sampled with

  `mm.path_sample`; `river.odin`), level across, made again only when they or the waters it meets
  change, ending where a water of higher priority takes it; its vertex colors carry the current
  of each sample (the speed of the points along it), which its small waves drift with. They are
  added as frame instances (`instance_add`) before `render_sync`.
- **Waves.** Those of a fluid are those of physics ([`Fluid_Waves`][waves]): `water_render` uploads
  with each body its `wave_terms`, measured from the origin of each pass at the time the frame
  shows (that of physics between its last two steps, like the poses; without Play, the
  application clock), and `water_waves.slang`, twin of `wave_point` and `wave_surface`, evaluates
  them. A prism, a plane with waves or one that a dry box crosses is drawn through a deformable copy

  of its grid (`Sheet`) that the `water_sheet` step of `Geometry` writes each frame (without waves,
  only when the grid or the boxes move): each vertex goes where the water that rests on it is, on
  the slope of the still surface, and a
  wave fades where the ring's cells measure more than a quarter of its length. Raster, rays,
  shadows and glass see the same surface in which bodies float.
- **`Water_Surface`** (`shaders/water_surface.slang`): bends the normal with the small-wave trains
  of `water.slang`, the same ones that the caustics follow.
- **Spectral ocean** (`ocean.odin`): the first plane of the frame whose `Fluid_Waves.model` is
  `Fourier` ([physics](../../mirai-physics/references/physics.md#fluids),
  [oceanography](oceanography.md)). Its modes come from `phys.spectrum_mode`, made
  on the CPU when the spectrum changes and uploaded once. In `Geometry`, before the sheets,
  `water_ocean_spectrum.comp` takes them to the time of the frame, `water_ocean_fft.comp` transforms
  rows then columns in group memory, and `water_ocean_resolve.comp` writes two maps per cascade
  (A: displacement, height and `lambda dDx/dz`; B: slopes and `lambda dDx/dx`, `lambda dDz/dz`) as
  halves into a world buffer, copied into eight dynamic RGBA16F textures.
  Foam (`water_ocean_foam.comp`) gathers where the Jacobian of the whole map (every cascade summed)
  is under `Water.foam_bias`, at `foam_rate` and fading in `foam_decay`, in a grid of the world
  around the camera (`OCEAN_FOAM_SIDE` texels of `OCEAN_FOAM_TEXEL`, texel w at w mod the side,
  cleared as it enters) copied into an R8 texture. The sheet moves each vertex by the maps (from the
  buffer, each cascade at the level of its maps as wide as the cells of its ring,
  `water_ocean_mips.comp`); the program `Water_Ocean`
  (`water_ocean_surface.slang`) reads them at the rest point (`object_position + uv0`), fades
  cascades from two to four texels a pixel and widens the lobe by the slope they leave out
  (Toksvig), and lays foam as fuzz over the glass: the steady foam of the Jacobian of the pixel,
  and where the grid holds the place (its corner in a 2 x 1 texture, the texel of the place by
  `origin_lattice`) the foam it kept over it, as `1 / J` of the place (a layer gathers on crests
  and thins between them), so near the eye folds keep the detail of the pixel. The
  stages of the light read the textures (`WATER_OCEAN_TEXTURES`) and invert the displacement as the
  physics does. One ocean a world (`OCEAN_WORLDS` worlds); another plane of the model Fourier draws
  flat. Each world keeps its modes, foam and buffers, released with it; the textures are shared.
  Every wave model and its sources: [waves](waves.md).
- **Medium.** The glass solid absorbs and scatters on every path through the water, from above, from
  below and in what it traces ([glass](../../mirai-rendering/references/materials.md#glass)). Each
  fluid also hands `fog` a medium of its box under its lowest trough (that of a plane, a box around
  the camera)
  that only gives the sun shafts (scattering `scatter_color` of the extinction, b = albedo c of
  Tessendorf §7.1), that is cut by the dry boxes of higher priority and
  that turns off the sunlight on the way down according to the water's absorption ([media from other
  plugins](../../mirai-plugins/references/render-plugins.md#media-from-other-plugins)).
- **Light under the water.** `water_light.comp`, in the `Lit` stage before the fog, takes the lit
  image of each pixel under a surface apart. Its direct light (`Direct`) goes by what the water
  lets through of a beam: `exp(-absorption · way)`, with the absorption of each color that the
  `Water` colors give (that of the medium is their mean) and the way from the point up to where
  the sunlight crossed the surface, bent by its IOR (without a sun, straight up), within the box
  of a prism. The rest (indirect, emission) goes by what it lets through of diffuse light, straight
  up at `diffuse_share` of the absorption: what the water scatters ahead (`MEDIUM_ANISOTROPY`) goes
  on down, slanted (`DIFFUSE_COSINE`). What it scattered of the sun on the way comes down around
  the beam (the diffuse through less the beam's) and lights every surface by its diffuse albedo,
  in shadow too. Over waves, the depth and the crossing are those of the surface with waves, as for
  the caustics. Shadows never see the water: this is the only place the light of a surface under
  it is absorbed.
- **Exposure under the water.** With the eye in a fluid, `water_render` gives the renderer
  (`frame_eye_medium`) what diffuse light loses from the surface down to the eye: the meter takes
  the sky as that light, so a submerged view exposes for the light down there.
- **Caustics.** `water_caustics.comp` builds each frame, in the `Lit` stage, the pattern that the
  small waves give to sunlight at a depth: the area to which each part of the surface sends the
  light, a repetition of the waves per texture. `water_light.comp` adds to the direct light
  (`Direct`) of what is under a surface the part of the pattern where its light crossed the
  surface. It reads the pattern twice, turned apart and chosen in patches narrower than a repeat,
  so the repeat of the waves does not show as a tile over a wide shallow floor. Under a spectral
  ocean whose maps are ready the pattern is one repeat of its cascade `CAUSTIC_CASCADE` (29.3 m),
  from the slopes of its map B, so the caustics follow the waves it draws; read where that cascade
  is, without the turned second reading.
  - **Depths.** The pattern has one layer at each of 1.5, 3, 6, 12 and 24 m. A point reads between
    the two around its depth, so the light focuses and spreads as [T] §7.2.1 says.
  - **Sun disc and finer waves.** Each plane is the mean over a disc: the sun's at its depth,
    d tan(r / n) wide (`render.sun_radius`), and under a spectral ocean, in quadrature, twice the
    spread the cascades finer than the pattern's give the light, d (1 - 1/n) sqrt(S / 2) with S
    their mean square slope. 13 taps once the disc passes a texel, under which the reading between
    texels already blurs as much (quality setting `caustics_sharp`: a point sun, about 0.05 ms
    spared).
  - **Ripples.** Where the sun crosses the ripples the bodies make, they tilt the normal of its
    Fresnel and focus its light ([waves](waves.md#ripples-of-bodies-iwave); quality setting
    `light_unrippled`: the light crosses an unrippled surface, about 0.6 ms of the water's light
    spared).
  - **Shafts.** The fog lights the shafts of the water by the same pattern where the sun crossed,
    at their depth (`fog.Sun_Pattern`, [T] §7.2.2; quality setting `shafts_unpatterned`: even
    shafts, about 0.5 ms of the fog's light spared), read as the floor reads it: at the strength
    `Water.caustics`, twice in patches over the detail waves (`fog_pattern.slang`, shared). A
    pattern is square (`fog.sun_pattern_usable`; another lights nothing), and a layer its local
    texture lacks scales nothing.
  - **Fresnel.** The surface lets in 1 - R of the sun at its normal where the sun crossed, none of a
    sun at or under the horizon. It lets in the hemispherical mean of 1 - R of the sky the probes
    give. The shafts take 1 - R through
    `Medium.top_ior`, which also bends the sun down them; they take each colour by its c from the
    still surface (`Medium.surface`), diffuse light by K (`Medium.diffuse_share`).
  - **Atlas.** `Water.atlas` adds to the spectral ocean the scatter term of the Atlas game, as the
    video shows it, unshadowed. It is off by default because it counts the volume's scatter
    twice.
- **Over the glass** (`water_over`, `Blend` stage, in front of the glass): the line of the surface
  over the lens where the near plane crosses it, over the waves. It only runs if the view's near
  plane can cross a surface.
- **Eye and glass.** Each frame `water_render` gives the renderer the surface over the eye of a
  plane (`render.frame_solid_top`, from `phys.fluid_at`, in the world): the glass holds that eye
  while under it, not under the crests its sheet's box reaches to; other views keep the box.
- The surface's IOR is that of its material (without `material`, the water's): the sunlight under
  the water and the caustics follow it, and they take that of the first fluid with caustics.
- The frame's bodies (`Gpu_Body`) are built in the world and each pass uploads them relative to
  its `Pass.origin` (`bodies_relative`). The small waves and the caustics pattern are read at the
  world place by adding from the origin only what is not a whole repetition of the waves
  (`water_detail_place`), which far from the center keeps precision.
- **Dry boxes.** They cut the shafts and the sun that turns off with the priority rules of
  physics. The air floor of a dry box inside a fluid is drawn as a surface of that fluid. A dry
  box of higher priority that crosses a water's surface cuts it in `water_sheet`: what stays
  inside goes down to its floor, which is the surface, and what stays within a ring and a half of
  a wall sticks to it. With the camera inside, the box is drawn as an air solid (IOR 1, no
  medium), which the glass takes as the camera's solid instead of the water: inside there is no
  water.

## What physics shows

`water_bodies` (`fixed`, after `physics_step`) reads what each awake body has under the surface at
the end of the step (`phys.fluid_bodies`) and returns nothing to the simulation nor enters a
rollback. The emitters of each channel draw their births with their effect:

- a body that enters the water faster than `SPLASH_SPEED` pushes to the `CHANNEL_SPLASHES` channel
  a splash with droplets according to its size and speed, one every `SPLASH_PAUSE` ticks;
- every `SPRAY_PAUSE` ticks `SPRAY_PROBES` places on a disc of `SPRAY_RADIUS` around the view ask
  the spectral sea its fold (`phys.fluid_fold`); where its foam is made (J under the
  `Water.foam_bias` of the sea) the crest throws spray to `CHANNEL_SPRAY`, more the further under,
  up, thrown along the direction the water folds (e-, eq. 46-47, turned to the wind) and carried by
  the wind, and `raft_oceanography/raft_spray.particle` draws it as puffs of mist. Where the map
  folds over (J < 0, where Tessendorf §4.6 puts spray) is too rare to be seen: 1.1 % of a storm sea
  at lambda 1.6, about five crests a second within `SPRAY_RADIUS`; under the bias of 0.4, 11 %;
- a body with more than `BUBBLE_UNDER` below the surface that moves faster than `BUBBLE_SPEED` (a
  swimmer, a vehicle, a sinking box) pushes to `CHANNEL_BUBBLES` bubbles behind it and below the
  surface, according to its size and speed, once every `BUBBLE_PAUSE` ticks;
- with the view under the surface, `CHANNEL_MOTES` receives every `MOTE_PAUSE` ticks particles
  suspended in the view, which the effect spreads around and leaves still where they are born.

**Wetness.** `Water_Wet` stores per body, with fixed capacity, how wet it is: what it has under
the surface while it is in the water and, on leaving, what it had falling until it dries in
`WET_SECONDS`. A body that physics no longer lists is out of the water or asleep; one asleep where
the water found it does not dry. `water_wet_render` (`render`, after `render_sync`) gives that
value with [`instance_wet_set`](../../mirai-rendering/references/views.md#extension-stages) to
the instances of the renderer (`render.instance_object`) of the body and of what hangs from it,
which the materials apply
([wetness](../../mirai-rendering/references/materials.md#evaluation)). It rebuilds
the list of those instances when the renderer's, the hierarchy or which bodies are wet change; in
between it only sends those that moved one step of `WET_LEVELS`.

## Sound

`water_hearing` (`late`, before `audio_reverb` and `audio_buses`) writes the
[`Audio_Medium`](../../mirai-gameplay/references/libraries.md#audio) from the fluid where the
listener is (`audio.listener_position`, `phys.fluid_at`), as the `Water_Acoustics` of the fluid's
entity say (`WATER_ACOUSTICS_DEFAULT` without one): under the surface of a fluid, outside a dry
box, the master loses the highs (`lowpass`) and the water reverb sounds (`reverb`), or, when the
project's `Audio_Settings` has the snapshot `UNDER_SNAPSHOT` (`"underwater"`), that snapshot
alone shapes the mix (`audio.medium_own`). `Water_Hearing` holds per listener slot whether it is
under: it goes under `surface_band` below the surface and out `surface_band` above it, and the
medium's weight fades in over `enter` and out over `exit` (`listener_hear`).

## Scene

A scene with water has the `Fluid` entity with its `Volume` (with `Water` if its appearance
changes and `Fluid_Waves` if it has waves) and, for splashes, bubbles and suspended particles, an
emitter with a `Particle_Channel` `splashes`, `bubbles`, `motes` or `spray`, as the `raft`
scenes of the demo have them. Station 23 of its physics gallery has an L-shaped pool (an
`Outline`) in its basin and a river that bends on open ground.

## Limits

- A frame draws at most `CAPACITY` fluids and dry boxes: those nearest the view by their bounds
  (`water_nearest`, ties by entity), whatever order the physics lists them in.
- A prism draws only its surface: the ground, a basin or banks around it are its walls.
- What is not the surface takes the box around a prism, not its loop: its medium and shafts, the
  caustics and the test of which water a point is in (`water_inside`), and the air of a dry one.
- Where its loop turns in, a triangle of water of at most one ring cell can remain over the notch.

- In the corner of a dry box that crosses a water a triangle of water of at most one ring cell can
  remain, inclined between the two walls.
- Far from the camera, the waves that the ring does not show fade from the drawing and not from
  physics: there what floats can depart from the drawn surface.
- The dark line of the lens is only seen with the near plane within `LENS_WIDTH` of the surface;
  which part of the lens is under the water is decided by the glass per pixel.
- From inside a dry box, what is seen outside it does not have the water medium (one solid per
  view).
- The light under the water is absorbed where it is seen, all of it along the way of the sun: a
  local light takes that way, not its own, and the probes and the other paths of GI find what is
  under the water as lit as if the water were not there. Reaching them needs a renderer hook for
  what a medium lets through toward a light, with the bodies in the frame constants.

## Verification

- `mirai test plugins/water/runtime`: the grid faces up, covers its square and shares each edge
  between levels; one splash per body that enters fast and none from a still one; the bodies carry
  to the shaders the waves measured from the pass origin; bubbles from one that moves under water
  and none from a still one; wetness rises in the water and dries in `WET_SECONDS`; the medium
  under the surface past its band and its fades (`interaction_test.odin`); what the water
  takes of the light at a depth, per color, along the bent sun and the view
  (`the_water_takes_the_light_on_its_way_down`).
- The waves in physics: `mirai test plugins/physics/runtime/sim` (`fluid_waves_test.odin`) and
  `mirai test plugins/physics/runtime the_waves_of_a_plane_are_its_own_and_the_sea_of_the_wind`.
- `mirai test render how_wet_an_instance_is_stays_with_its_identity_and_changes_no_light` and
  `mirai test engine/audio the_medium_of_each_listener_dulls_the_master_or_its_voices`.
- In the demo editor, `raft` scene, with validation: `capture` from above, at water level,
  from below and crossing the surface, and inside and outside the dry box that crosses the sea; in
  Play, a falling box splashes, what floats follows the waves, the swimmer bubbles and sees
  suspended particles under the water, and what leaves the water looks dark and shiny for a few
  seconds. `mirai render check demo --views` of the `raft_*` views.

[waves]: ../../mirai-physics/references/physics.md#fluids
