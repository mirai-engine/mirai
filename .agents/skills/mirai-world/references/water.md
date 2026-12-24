# Water: the `water` plugin

Draws every [`Fluid`](../../mirai-physics/references/physics.md#fluids) of physics; without any it
costs nothing. Guide: [water and fog](../../../../docs/game/world/water-fog.md). Waves:
[waves](waves.md). Simulated fluids are the external plugin `fluids`
(<https://github.com/tomaszbk/mirai-fluids>).

## Appearance

- `Water` is optional: it sets color, clarity and foam. Without a `.mat` the material is derived, a
  [glass](../../mirai-rendering/references/materials.md#glass) with the program `Water_Surface`.
- **What the substance gives** (`substance_look`, from the `phys.Fluid_Properties` that
  [fluid_media](fluid-media.md) writes): a liquid takes its index of refraction at 550 nm and its
  Beer–Lambert absorption, in place of `WATER_IOR` and `Water`'s attenuation; a gas is not drawn as
  water (no surface, medium or eye under it); a melt with an emissivity is an opaque metal of
  reflectance $$1 - \varepsilon$$ (Kirchhoff), emitting the nits of its temperature. A
  `Water.material` of its own still wins.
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
- **Vessels** (`vessel.odin`, `vessels_render`): the liquid of a `phys.Fluid_Vessel` is a closed
  solid of revolution from its floor to the physics' level, rebuilt only when profile or level
  change. A `Vessel_Glass` draws the vessel as a shell of its material (clear glass of index 1.5
  without one) and thickness; the liquid lies `VESSEL_INSET` inside it, so two glasses never share a
  surface. Vessels take none of the `CAPACITY` bodies: no fog medium, caustics or sheet.
- **A vessel that sloshes** (`Mechanical`, a wave at the wall over `VESSEL_SLOSH_STILL`) draws a
  deformable copy that the Geometry stage `water_vessel_slosh` writes in each frame its wave changed
  (at most `VESSEL_SLOSHING` a frame), the twin of `phys.slosh_surface`: each vertex rises by the
  wave as much as it is high in the liquid, wall vertices slide along the wall, and the free surface
  (`VESSEL_SURFACE_RINGS` rings) tilts. For `Shallow` the wave is the sheet (`phys.fluid_shallow`,
  bilinear between cell middles). Once settled, the solid is drawn again.
- **Zones** (`zones.odin`): a `Water` with a `Volume` and no `Fluid` changes what the water there
  takes, scatters and gets of the sun, at each point by its weight. They go to `frame_media`, which
  the glass of the surface, the fog and `sun_through` read; `optics_zoned` is their CPU twin.

## What physics shows

`water_bodies` reads physics and asks `vfx` for splashes, spray, bubbles and motes, one way and
outside rollback, by channels of those names. Bodies get wet and dry with time
([wetness](../../mirai-rendering/references/materials.md#evaluation)).

## Sound

It writes [`Audio_Medium`](../../mirai-gameplay/references/libraries.md#audio) per listener, by
`Water_Acoustics`.

- **Vocal tracts:** it writes the `sound_speed` of each `audio.Vocal_Tract` from the fluid at its
  entity (the substance's, or `WATER_SOUND`; 0 in the air), which moves its
  [formants](../../mirai-platform/references/audio.md#formants-of-a-voice).
- **The medium's acoustics** are the substance's (`phys.Fluid_Properties`, or `WATER_SOUND`, fresh
  water at 20 °C): its speed of sound (delay and Doppler) and its `sound_absorption` per band (fresh
  water's is `mixer.WATER_ABSORPTION`, Francois & Garrison 1982). A substance without one takes
  Stokes's viscous absorption $$2\mu\omega^2/(3\rho c^3)$$ (`phys.fluid_sound_absorption`), a lower
  bound.
- **In a gas** (SF6 in its tank) the listener is not under water: it hears through the gas at its
  speed of sound (134 m/s in SF6), without the lowpass, the room or the snapshot.
- **The boundary:** the medium gives its impedance $$Z = \rho c$$ (`fluid_impedance`), and
  `water_hearing` names in `Audio_Medium.sources` each playing spatial source in a fluid. The engine
  scales its voice by the energy crossing at normal incidence, $$\tau = 4 Z_1 Z_2 / (Z_1 + Z_2)^2$$
  (Kuttruff, *Room Acoustics*, eq. 2.7-2.8): air (412) to fresh water (1.48e6) 0.11 %, -29.5 dB
  either way (measured live in the gallery); air to CO2 or SF6 under half a decibel. The plane
  wave's law: no angle, near field or surface waves.

### Liquid sounds

What is heard when a body falls in or moves under water are the bubbles it traps (van den Doel
2005, ACM TAP 2:534).

- **A bubble** rings as a damped sine at Minnaert's resonance (1933, Phil. Mag. 16:235, eq. 3),
  $$f = \frac{1}{2\pi r}\sqrt{3 k p / \rho}$$, k the air's adiabatic exponent (1.4029, Cramer
  1993): in water at one atmosphere $$f r = 3.29$$ m/s, 2 % under Minnaert's table I. Damping by van
  den Doel's eq. 3, $$d = 0.13/r + 0.0072\,r^{-3/2}$$; one near the surface rises,
  $$f_0 (1 + \xi d t)$$ (p. 539).
- **Banks:** `plugins/water/sounds/bubbles.py` writes a WAV per radius for water at 20 °C and one
  atmosphere, 16 radii spread logarithmically: `splash`, 0.4 to 8 mm, rising (xi = 0.1), and
  `bubbling`, 1 to 15 mm, steady. It prints the entries of a Random `.sound_set`: weight 1/r (eq. 8,
  gamma = 1), gain r^1.5 (eq. 6, alpha = 1.5). `Water_Settings` names them (`splash_sound`,
  `bubbling_sound`).
- **Playing:** `water_bodies` plays `audio.play` one-shots by the body: up to `SPLASH_RING_MOST`
  splash bubbles, one a tick (one per `SPLASH_RING_DROPS` drops), as loud as it fell in up to
  `SPLASH_LOUD`; a bubbling one each time a body under the surface leaves bubbles, up to
  `BUBBLING_LOUD`. Each at the liquid's and depth's pitch, `bubble_pitch`,
  $$\sqrt{p/p_0 \cdot \rho_0/\rho}$$: mercury takes a bubble down by 0.27, 10 m of water up by 1.40.
  A gas (`.Gas`) has none.
- **Damping per liquid:** Devin 1959 (JASA 31:1654, eq. 84): thermal (eq. 54,
  $$\phi R = R\sqrt{\omega/2D}$$), radiation ($$\omega R/c$$, eq. 78) and viscous
  ($$\delta_{vis} = 8\pi\mu f/(3\gamma p)$$, eq. 83), `bubble_damping`; the air's heat capacity from
  Cramer 1993 table I (vibrations at the 3352 and 2239.1 K of ISO 9613-1), its conductivity eq. 53
  of the U.S. Standard Atmosphere 1976 (p. 19). Q of a 1 mm bubble: 25 in water (van den Doel 29),
  20 mercury, 23 solder, 30 Al-Si eutectic, 3.6 glycerol. With the air at the melt's temperature
  (`Water_Settings.bubble_gas` `Liquid`, default; `Room` keeps 293.15 K): 17 in solder at 473 K, 16
  in Al-Si at 900 K, 11 in iron at 1811 K.
- **Three banks each:** water's; `splash_hot`/`bubbling_hot`, dying `BUBBLES_HOT_DAMPING` (2) times
  as fast; `splash_viscous`/`bubbling_viscous`, glycerol at 20 °C (1.419 Pa·s, Cheng 2008), water's
  decay plus $$\pi f \delta_{vis}$$ (8.06 times at 1 mm, `BUBBLES_VISCOUS_DAMPING`). A liquid rings
  the bank nearest geometrically to its damping ratio (`bubble_damping_ratio`, `bubble_sound`); an
  unnamed bank falls back to the hot one or water's. Declared: the pitch leaves out Devin's
  polytropic and surface tension corrections (eqs. 61, 66: 1-2 %); 16 radii a bank.
- **The rest of the damping:** `Water_Settings.bubble_ring` `Own` (default) takes the bank down by
  60 (damping/bank - 1) dB over each sound (`bubble_fall`, `Voice_Desc.fall`): every sound of a bank
  ends 60 dB down, so it dies at the liquid's rate, with no jump where the nearest bank changes.
  `Nearest` leaves the three banks as steps. Declared: that rest is the 1 mm bubble's at every
  radius.
- **Volume of fluid landings** (`phys.fluid_landings`) ring one splash bubble a tick per vessel
  where `LANDING_BUBBLE` (1 cm³) lands, as loud as it landed up to `SPLASH_LOUD` (declared: the
  grid does not resolve how many bubbles a drop traps).
- **A pour's air** (`Fluid_Landing.air`) rings one a tick while there is any, as loud as the stream
  meets the pool, shifted by `POUR_BANK_HINZE` (1 mm) over its Hinze radius (`landing_pitch`), as
  Deane & Stokes's radii scale with it (declared).
- **At the wall** of a sheet or a volume of fluid: an `Impact` (liquid by a wall moving toward it
  past a free fall across a cell) rings one splash bubble a tick; the air an overturning wave traps
  (`Pocket`: cells under half full with water over, across and under; Peregrine 2003) rings once as
  it grows. `Water_Settings.wall` (the panel switches it):

  | Form | Pocket rings at |
  | --- | --- |
  | `Topliss` (default) | The free radial mode of Topliss, Cooker & Peregrine 1992 (Coastal Engineering 1992, p. 1643): a half cylinder of radius r on the wall, its middle d over the bed and h under the surface, $$\omega^2 = -2\gamma p\,[1 + \tfrac12\lambda^2r^2] / (\rho r^2 [\ln(\tfrac12\lambda r\tan\lambda d) + \tfrac14\lambda^2r^2])$$, $$\lambda = \pi/(2(d + h))$$; their table 2 (207 to 2.1 Hz) and Witte's 83 Hz within 1 %. r, d, h from the grid (`Fluid_Landing.pocket`). |
  | `Pocket` | A hemisphere of its volume on the wall (the wall its mirror). |
  | `Impact` | No pocket: the impact alone. |
  | `Silent` | Nothing. |

  Each rings the bank shifted by its frequency over the bank's 1 mm bubble. Declared: a round
  vessel's pocket is taken as a straight wall's; one as large as its depth falls back to the
  hemisphere. The sloshing wave never breaks, so it traps no air.
- In the gallery a steel ball dropped 3 m into water rings 1325, 650, 775 and 325 Hz in the first
  half second; in mercury one bubble rings near 110 Hz for a second; the tiers table's beaker rings
  8 bubbles in bursts as it splashes to the rim.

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
- Nothing scatters in a vessel's liquid (no medium).
- **Glass in glass:** the liquid behind its vessel's wall is a deeper layer; with `Glass layers` 1
  (every preset under `Ultra`) only the wall bends what is behind it and the liquid is filtered
  forward ([layers](../../mirai-rendering/references/materials.md#glass)).
- **Meniscus** (`vessel_meniscus`): in clear glass (a `Vessel_Glass` without a material) a liquid
  that is not a melt curves at the wall: capillary length √(σ/ρg), height √2 κ⁻¹ √(1 − sin θ) (de
  Gennes, Brochard-Wyart & Quéré 2004, sec. 2.3.2, eqs. 2.1 and 2.20). Angle by Zisman's rule (p.
  21): under glass's critical 150 mN/m it spreads (0°: water, wine, glycerol); over it, mercury's
  138° (Adamson & Gast 1997, table X-2). Water rises 3.86 mm, mercury sinks 1.55 mm.
  `MENISCUS_RINGS` rings follow a plane wall's profile (eq. 2.21)
  (`a_liquid_in_clear_glass_curves_at_its_wall`). Declared: a plane wall's profile in a round
  vessel; none in a vessel narrower than twice its reach or past the rim; its volume is not taken
  from the level; a sloshing copy lifts it with the wave; crucibles have none; Zisman's rule is for
  non-polar liquids and Adamson's angle an advancing one; standard gravity.
- A bubble in another liquid is water's played at another rate: its damping scales with its pitch,
  and it keeps its amplitude. One-shots do not cross the boundary (`Audio_Medium.sources` names
  `Audio_Source`s): a bubble is heard from the air as loud as its set plays it.
