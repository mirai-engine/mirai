# Fluid media: what a fluid is made of

`plugins/fluid_media` (`Runtime`, `Editor`, `Assets`, `Recipes`; depends on `physics`) says what the
[Fluid](../../mirai-physics/references/physics.md#fluids) of an entity is made of, and at what
state, so the simulation, the water and the audio read real properties instead of the constants
of water. It is not the external `fluids` plugin (a grid simulation on `vfx`).

- **`Fluid_Medium`** is a row of a records table. `plugins/fluid_media/assets/fluid_medium.records`
  declares the type and holds the first media; a game adds its own tables with `rows_of`.
- **`Fluid_Substance`** (component) names a medium and gives its `temperature` (K), `pressure` (Pa)
  and, for a gas, relative `humidity` (%), which only the sound it takes reads (every gas but
  argon). Its default is 293.15 K, 101325 Pa and dry.
- **`fluids_properties`** (fixed step, stage `begin`) writes the `physics.Fluid_Properties` of
  every substance. It reruns only when the substance or the tables change. Each property comes
  from its model:
  - density, viscosity, surface tension and speed of sound;
  - what it takes of sound at the middles of the mixer's three bands (`sound_absorption`), which
    the water plugin's hearing uses ([audio](../../mirai-platform/references/audio.md));
  - the refractive index and absorption at 650/550/450 nm;
  - the emissivity of a melt;
  - flags `Gas`, `Melt`, `Out_Of_Range`. Outside the medium's `valid` range the properties are
    reported (`fluids.out_of_range`) and extrapolated, but a fitted density (`Linear`,
    `Polynomial`) is taken at the range's edge: a line or a polynomial soon goes negative.
- **No medium (or one that names no row) means no properties.** The Fluid is then the water its
  `density` says.

## In the editor

- **Details** (`substance_section`, `plugins/fluid_media/editor`): under the fields of a
  `Fluid_Substance`, what its medium is at its temperature and pressure, evaluated at each edit
  (`substance_lines`): its phase and the range its models hold for (in the tone of danger out of
  it), $$\rho$$, $$\mu$$, $$\nu$$, $$\sigma$$, the capillary length $$\sqrt{\sigma/(\rho g_0)}$$,
  $$c$$, $$n$$ at 550 nm, and the source of its row. The derived `Fluid_Properties` section shows
  the same values as the step last wrote them. Rows are edited in the records document.
- **Create > Fluids** (`recipes/`, written by `fits/recipes_scene.py`): a glass of water, a wine
  glass and a wine bottle of the wine's base, a beaker of mercury and a crucible of fused silica
  with iron at 1850 K. Each is a prefab of one entity: a `Fluid_Vessel` at real size with the mass
  that fills it to its level, a `Vessel_Glass`, a `Fluid_Substance` and a `Water`. A vessel has no
  collider of its own: what should rest in it needs walls (the gallery's are an octagon of boxes).

## The gallery

`demo/assets/fluid_gallery/fluid_gallery.scene` (`plugins/fluid_media/fits/gallery_scene.py` writes
its document; `mirai scene write` makes the scene anew from it once the old file is removed, under
the same id, which comes from its path) holds eight stations on pedestals, each a
[vessel](../../mirai-physics/references/physics.md#liquids-in-vessels) of clear glass or cast metal
(`phys.Fluid_Vessel` with a `Vessel_Glass`):

| Station | Vessel | Temperature |
| --- | --- | --- |
| water | a tank, 0.76 m across | 20 °C |
| a wine's base | a wine glass on its stem, and its bottle filled into the neck | 20 °C |
| glycerol | a tall cylinder | 20 °C |
| mercury | a beaker | 20 °C |
| SF6 | a glass tank it is poured into (a gas is not drawn) | 20 °C |
| solder, aluminium, iron | crucibles | 500 K, 1000 K, 1850 K |

Each vessel holds a mass of liquid, so its level is the physics' (mass over density). Its probes
of known density float or sink by the density of its medium. Measured in Play, the submerged share
is the ratio of densities:

| Probe | Medium | Submerged | Density ratio |
| --- | --- | --- | --- |
| oak, 650 kg/m³ | water | 64.9 % | 0.651 |
| oak | the wine's base | 65.9 % | 0.660 |
| steel, 7800 kg/m³ | mercury | 57.8 % | 0.576 |
| oak | mercury | 4.8 % | 0.048 |
| foil boat, 3 kg/m³ | SF6 | 49 % | 0.488 |
| steel | solder | 96.9 % | 0.967 |

Steel rests on the floor of the water and of the glycerol. A `Fluid_Station` label at each station
shows the live properties of its fluid (`fluid_gallery_labels`, `demo/game/fluid_gallery.odin`).

By the way in stands a **shaking table** (`Gallery_Shaker`, step `gallery_shakers`): its top slides
2 cm along x in 0.3 s, eased by a cosine (`cos_det_f64`, the same on every machine), holds 6 s and
slides back. On it, three beakers alike (8 cm in radius, filled to 12 cm) of water, glycerol and
mercury slosh (`Fluid_Motion.Mechanical`). A `Slosh_Station` label says what the physics finds of
each (`phys.fluid_slosh_mode`): one frequency for the three, since the density does not enter it,
and the seconds each takes to settle by 1/e, set by its viscosity. Live, 2.38 Hz for the three
(2.37 for the glycerol, whose damping slows it), and water settles in 21.6 s, glycerol in 0.648 s,
mercury in 63.9 s. By the model, a slide raises a wave of some 18 mm at the wall of the water.

Across the way in, a **tiers table** slides the same way under two trays of water alike (30 cm
across, 1.5 cm deep, on a dark top so the clear water shows its waves): one sloshes in its first
mode (`Mechanical`, 0.75 Hz, settles in 27 s), the other as a sheet of shallow water (`Shallow`),
whose crest runs across and climbs the wall where the first mode only tilts. A beaker of water 16 cm
across beside them moves as a volume of fluid (`Vof`, 16 cells across: 0.8 to 17 ms a step on 4
cores in release, calm to splashing;
[costs](../../mirai-physics/references/physics.md#liquids-in-vessels), [tiers](fluid-tiers.md)):
deep, where shallow water would ring too fast.

Between the two tables, a **cart on ice** (3 kg, `Rigid_Body`, on a track without friction and
with stops) carries a beaker of water 16 cm across and 8 cm deep (1.6 kg, `Mechanical`, a child of
the cart): its liquid acts back on it ([on a body](../../mirai-physics/references/physics.md)).
`Gallery_Cart` (`demo/game/fluid_gallery.odin`) sends it the other way at 0.05 m/s every 5 s;
between, the water sloshing swings its speed, live from 0.025 to 0.046 m/s around the 0.035 that
its momentum keeps, at the water's 2.33 Hz (its label). The first sending, from rest at the
first tick, does not stir the water: the vessel has no step of motion before it.

**G opens the panel** (`Gallery panel`, a `UI_Screen` of `fluid_gallery/gallery_panel.ui`, which
`plugins/fluid_media/fits/gallery_panel.py` writes; `demo/game/gallery_panel.odin`):
- **Station:** a list of the fluids picks the one it shows (`UI_Screen.entity`), its temperature and
  humidity as sliders (`Fluid_Substance.temperature`, `.humidity`, which the game sets: a binding
  alone shows the field) and the density, viscosity, speed of sound, surface tension and the sound
  taken at 0.4, 2.5 and 16 kHz that fluid_media finds there. Live, the CO₂ pit at 50 % takes
  0.00018, 0.0074 and 0.295 Np/m, against 0.0052, 0.21 and 6.5 dry.
- **Motion:** how the shaking table's beakers move (Still, first mode, shallow water, volume of
  fluid), and the form and cells of every vessel that moves as a volume of fluid
  (`Fluid_Vessel.form`, `.cells`).
- **Sound:** the depth of the highs lost (`Audio_Output.eq_depth`), the room reverb
  (`.reverb_model`), the order of the early reflections and the rays a frame (`Acoustics_Settings`).
- **Cost:** over each second of play, the wall time a step of the vessels' motion took and the
  substeps and solver steps of the volumes of fluid (`phys.fluid_costs`, `Gallery_Panel_State`).
  Live in a dev build, the three beakers and the tiers' as volumes of fluid of 16 cells, Complete,
  splashing: 101 ms a step, 12 substeps, 5.6 solver steps each; a release build is several times
  faster.

Behind them, two pits a heavy gas fills to the floor, CO₂ and SF6 at 20 °C, as CO₂ pools in a
cellar: 3 m by 7 m and 2.4 m deep, a ramp of 30° down from the front, and at the bottom a speaker
of pink noise (`pink_noise.sound`, which `plugins/fluid_media/fits/gallery_noise.py` makes: equal
power per octave, periodic over its 4 s so it loops without a seam). A visitor walks down (no gas
bears a swimmer: [`Buoyant`](../../mirai-physics/references/character.md)), and once the head is
under the gas hears it take the highs. The label of each says what its gas takes of the top band, in
dB a meter. The demo hears with `Audio_Output.eq_depth` `Deep` (its `settings.mirai`), whose EQ
takes the highs down to 72 dB under the lows; Steam Audio's stops at 24 dB
([audio](../../mirai-platform/references/audio.md)). Measured in Play, recording the mix
(`play.record`) against the noise itself, relative to the low band:

| Where | EQ | Mid band, 1.5-4 kHz | High band, 11-18 kHz |
| --- | --- | --- | --- |
| the rim, in air, 8.2 m away | `Steam_Audio` | -0.13 dB (model -0.10) | -2.8 dB (model -3.0) |
| the rim, in air, 8.2 m away | `Deep` | -0.06 dB (model -0.10) | -2.85 dB (model -3.0) |
| the bottom of the CO₂, 2.3 m away | `Steam_Audio` | -3.6 dB (model -4.0) | -21.0 dB (model -129) |
| the bottom of the CO₂, 2.3 m away | `Deep` | -4.1 dB (model -4.0) | -62.4 dB (model -129) |
| the bottom of the SF6, 1.9 m away | `Steam_Audio` | -0.8 dB (model -0.6) | -20.9 dB (model -23.6) |

With `Deep` the high band of the CO₂ stops at the 72 dB of its floor, past which nothing of it is
heard over the lows.

At either end of the hall, two rooms a visitor walks into, 6 m by 7 m and 3.5 m high with a
doorway: one of smooth concrete, one with carpet, curtains on its walls and rockwool above. A
speaker claps against the back of each (`clap.sound`, also of `gallery_noise.py`), and the
`acoustics` plugin measures each by rays (`Measured_Reverb`) and drives its reverb, a feedback delay
network in the demo (`Audio_Output.reverb_model` `Network`), which rings for the 0.19 s of the soft
room where the plate rings 0.86 s at the least; the label outside the door tells how long it rings
(`Room_Station`). The numbers are in
[acoustics](../../mirai-platform/references/acoustics.md#checked).

- **SF6 is invisible, as the real gas is.** Its tank (0.8 m across, 0.7 m high) starts with 2 cm of
  it and is poured into at 0.02 m³/s from a nozzle over its middle (`Fluid_Vessel.pour`): the gas
  moves as a sheet of shallow water under the air (`Shallow`, `ambient` 1.204 kg/m³, the air row by
  the ideal gas), rises 4 cm a second, as the pour over the area gives, and spills over the rim once
  full. The foil boat lies on the floor, rises with it and floats at the rim.
- **A gas in a pit spreads into nothing.** The pits hold their gas as a still box up to the floor;
  only a vessel's gas flows.
- **Every melt has its emissivity** (below): mercury, aluminium (the liquid's, Krishnan & Nordine)
  and iron measured or from their optical constants, the eutectics the mean of their elements by
  atoms (declared).
- **The wine's base has a red wine's colour and dry extract:** 23.1 g/L (Flores 1971: alcohol over
  extract 4.11 in 143 red wines of Mendoza), which by OIV-MA-AS2-03B table I adds a specific gravity
  of 0.00896, +8.9 kg/m³ over water and ethanol. Its viscosity is a red wine's: 1.498 mPa·s at
  20 °C, 1.1045 times the base's, from Danner et al. 2019 (Am. J. Enol. Vitic. 70:205, fig. 3a: 29
  dry Shiraz, y = 0.0439 x + 0.9707 against % vol, read from the page, here at 12 %), the same
  factor at every temperature. A glass of it is nearly black, red only where thin: 7 cm keep e⁻²⁶ of
  the red.

## Models

Each property has a model enum and its coefficients `c0..`. All are evaluated in f64 with
`std/math`'s `_det` functions and rounded once to f32. Density enters the world (buoyancy), so
every machine gets the same bits. Units are SI: T in K, p in Pa, R = 8.314462618 J/(mol K).

**Density** (kg/m³)

| Model | Formula |
| --- | --- |
| `Constant` | $$\rho = c_0$$ |
| `Linear` | $$\rho = c_0 + c_1 (T - c_2)$$ (molten metals) |
| `Polynomial` | $$\rho = \sum_{i=0}^{5} c_{2+i} x^i,\quad x = \frac{T - c_0}{c_1}$$ |
| `Rackett` (DIPPR 105) | $$\rho = \frac{c_0}{c_1^{\,1 + (1 - T/c_2)^{c_3}}}$$ |
| `Ideal_Gas` | $$\rho = \frac{p M}{R T}$$ |
| `Virial` (Kamerlingh Onnes's Leiden form, truncated at B) | $$\rho = M \rho_m,\quad Z = \frac{p}{\rho_m R T} = 1 + B \rho_m,\quad B = c_0 + \frac{c_1}{T} + \frac{c_2}{T^2}\ \mathrm{(m^3/mol)}$$, solved as $$\rho_m = \frac{2p/(RT)}{1 + \sqrt{1 + 4Bp/(RT)}}$$ |

**Dynamic viscosity** (Pa s)

| Model | Formula |
| --- | --- |
| `Constant` | $$\mu = c_0$$ |
| `Exponential` (DIPPR 101; Andrade with c2 = c3 = 0) | $$\mu = \exp\left(c_0 + \frac{c_1}{T} + c_2 \ln T + c_3 T^{c_4}\right)$$ |
| `Vogel` | $$\mu = \exp\left(c_0 + \frac{c_1}{T - c_2}\right)$$ |
| `Sutherland` | $$\mu = c_0 \left(\frac{T}{c_1}\right)^{3/2} \frac{c_1 + c_2}{T + c_2}$$ |

**Surface tension** (N/m, against its vapour or air)

| Model | Formula |
| --- | --- |
| `None` | a gas |
| `Constant` | $$\sigma = c_0$$ |
| `Critical_Power` (IAPWS R1-76 form; Guggenheim–Katayama with c2 = 0) | $$\sigma = c_0\, t^{c_1} (1 + c_2 t),\quad t = 1 - \frac{T}{T_c}$$, and 0 past T_c |
| `Linear` | $$\sigma = c_0 + c_1 (T - c_2)$$ |

**Speed of sound** (m/s)

| Model | Formula |
| --- | --- |
| `Constant` | $$c = c_0$$ |
| `Polynomial` | as density's polynomial |
| `Ideal_Gas` (Laplace) | $$c = \sqrt{\frac{\gamma R T}{M}}$$, with $$\gamma = c_0$$ |

**Sound taken** (nepers a meter of pressure amplitude, `medium_sound_absorption`)

| Model | Formula |
| --- | --- |
| `Classical` (Stokes 1845 viscous, Kirchhoff 1868 thermal; Herzfeld & Litovitz 1959 eq. 7-17) | $$\alpha = c_0 \frac{\omega^2}{2\rho c^3}\left(\tfrac43\mu + (\gamma-1)\frac{\kappa}{c_p}\right)$$, with $$\gamma - 1 = c_1$$, $$\kappa/c_p = c_2$$ |
| `Relaxing` (a gas; Kneser) | $$c_0 \mu \frac{\omega^2}{2\rho c^3}$$, $$c_0$$ = the measured ratio times $$\tfrac43 + 1/(C_v \mathrm{Pr})$$, plus $$-\operatorname{Im} k$$, $$k = \frac{\omega}{c}\sqrt{\gamma_0/\gamma(\omega)}$$ |
| `Francois_Garrison` (water) | `mixer.water_absorption_at`: salinity c0 ‰, pH c1, depth c2 m |
| `Iso_9613` (air) | `mixer.air_absorption_at` at the substance's relative humidity (no coefficients) |

- **`c0` of `Classical`** is the absorption measured at low frequency over the classical one: the
  bulk viscosity, or the rotational relaxation of a gas (1: none measured). `Relaxing` carries that
  ratio inside its $$c_0$$.
- **Kneser's relaxation:** $$C_v(\omega) = C_\infty + \frac{C_v - C_\infty}{1 + i\omega\tau}$$ and
  $$\gamma(\omega) = 1 + R/C_v(\omega)$$, exact at every $$\omega\tau$$.
  - $$C_v = c_2 R$$ at low frequency, and $$C_\infty = c_3 R$$ is what does not relax
    (translation and rotation).
  - $$1/\tau$$ (`medium_relaxation_time`) is the sum of the rates of the collisions that relax the
    gas, each as the pressure (the density: Henderson & Peselnick 1957) and as $$e^{-B(T^{-1/3} -
    293.15^{-1/3})}$$ (Landau–Teller) from 293.15 K (`RELAXING_KELVIN`): among its own molecules
    $$1/c_4$$ at 101325 Pa ($$c_4 = 0$$: none), $$B = c_6$$; with water vapor $$c_7 x + c_5 x^2$$,
    $$B = c_1$$, $$x$$ the vapor's mole fraction at the substance's humidity (`mixer.air_vapor`,
    Cramer 1993, up to 0.06).
  - **Water vapor in CO₂:** Pielemeier, Saxton & Telfair 1940 (J. Chem. Phys. 8:106, abstract, read
    from the page) found the peak per wavelength at $$f_m = 60 + 8\cdot10^4 h$$ kc/s at about 28 °C
    and 1 atm, h the vapor's fraction. The vapor adds to the rate of the collisions that relax the
    gas, so $$1/\tau$$ grows by the same 80 MHz h over the row's own dry peak (33.8 kHz at 28 °C
    from Angona's τ and Landau–Teller, against their own 60 extrapolated to dry CO₂: declared):
    $$c_7 = 8\cdot10^7/(f_{m,dry}\,c_4)$$ = 3.58e8/s with the dry slope. So $$1/\tau$$ grows by
    3.8e8/s per unit mole fraction of vapor, H&L's slope from Pielemeier (p. 249), but the dry rate
    is lower than their 2.7e5/s: 0.1 % of vapor shortens τ 3.4 times here, where Pielemeier (p. 110)
    found it halves. Under the peak the gas takes $$\omega^2\tau$$, so a wetter CO₂ takes less: the
    gallery's pit at 20 °C takes 0.0052, 0.21 and 6.5 Np/m dry at 400, 2530 and 16000 Hz, and
    0.00018, 0.0074 and 0.29 at 50 %.
  - **Water vapor in N₂:** dry N₂ does not relax in the audio bands; the vapor relaxes it at
    $$k_{30} = 5.406\cdot10^6 e^{-25.3/T^{1/3}}$$ per atm, second and unit mole fraction (Zuckerwar
    & Meredith 1982, J. Acoust. Soc. Am. 71:67, eq. 11: $$c_7$$ = 1.199e5 at 293.15 K, $$c_1$$ =
    25.3). What relaxes is its vibrational heat capacity, Einstein's at ISO 9613-1's 3352 K: 0.00175
    R at 300 K ($$c_3 = c_2 - 0.00175$$; NIST's $$C_v/R - 5/2$$ is 0.0039, its real gas). At 20 °C
    and 50 % it peaks at 221 Hz and takes 0.00031, 0.00051 and 0.0049 Np/m at 400, 2530 and 16000 Hz
    (2.8e-6, 1.1e-4 and 0.0045 dry).
  - **Water vapor in O₂:** Henderson, Clark & Lintz 1965 (J. Acoust. Soc. Am. 37:457, p. 460 and
    table I, read from the images; Monk 1969 eq. 11 quotes it): $$1/(2\pi\tau p) = 7 + 183h +
    132h^2$$ Hz/atm, h the vapor's mole fraction times 1e3, their weighted least squares over their
    data, Harris's and the Knötzels', all at about 25 °C (Tuesday & Boudart's own: 34.4h + 112h²):
    $$c_4$$ = 1/(2π 7) s, $$c_7$$ = 1.15e6/s, $$c_5$$ = 8.29e8/s. Their points reach h ≈ 6.5 (fig.
    4); held past it (50 % at 20 °C is h = 11.6) and at every temperature. What relaxes is
    Einstein's $$C_v$$ at ISO 9613-1's 2239.1 K, 0.032 R at 300 K. At 20 °C and 50 % it peaks at
    19.8 kHz and takes 2.8e-4, 0.011 and 0.28 Np/m at 400, 2530 and 16000 Hz; dry, its 7 Hz/atm
    relaxation takes 2.5e-4, 3.7e-4 and 0.0052 (the dry intercept scatters between authors:
    Henderson put it near 10 Hz/atm, p. 461).
  - **Water vapor in SF₆:** Steinfeld, Burak, Sutton & Nowak 1970 (J. Chem. Phys. 52:5421, table V,
    infrared double resonance at 300 K): pτ 11.3 µs·torr for SF₆ infinitely dilute in H₂O against
    122 in pure SF₆, and $$1/\tau = (1-x)/\tau_{SF_6} + x/\tau_{H_2O}$$. Their absolute
    times are 3-4 times below the ultrasonic ones (Breshears & Blair 1973), so the ratio is taken on
    the row's τ, at its Landau–Teller slope: $$c_7 = (122/11.3 - 1)/c_4$$ = 1.38e7/s, $$c_1 = c_6$$.
    At 20 °C and 50 % the peak moves up 11 %.
  - Its absorption per wavelength peaks at about
    $$\pi(\gamma_\infty - \gamma_0)/(2\sqrt{\gamma_0 \gamma_\infty})$$, where
    $$\omega\tau\, C_\infty/C_v = \sqrt{\gamma_0/\gamma_\infty}$$ (within 6 %).

**Derived:** kinematic viscosity $$\nu = \mu/\rho$$ (`phys.fluid_kinematic_viscosity`).

## Radiation of a melt

`plugins/fluid_media/runtime/radiation.odin` turns the normal spectral emissivity of a melt (at
650, 550 and 450 nm, linear between them and flat past them) into the emission of its
surface, in nits of linear sRGB. It integrates from 380 to 780 nm every 5 nm:

$$L = K_m \int \varepsilon(\lambda)\, B_\lambda(\lambda, T)\, \bar{\mathbf{x}}(\lambda)\, d\lambda,
\quad B_\lambda = \frac{2hc^2}{\lambda^5}\,\frac{1}{e^{hc/(\lambda k T)} - 1}$$

- **Constants and conversions:**
  - $$K_m$$ = 683.002 lm/W at 555 nm, where ȳ is 1 (the candela fixes 683 at 540 THz); the radiation
    constants are those of CODATA 2018;
  - $$\bar{\mathbf{x}}$$ is CIE 1931, by the multi-lobe fit of Wyman, Sloan and Shirley 2013
    (JCGT 2(2));
  - XYZ goes to linear sRGB by the matrix derived from the primaries and D65 white of IEC 61966-2-1
    (to 7 digits; the standard prints it to 4).
- **Reflectance:** opaque, a melt reflects $$1 - \varepsilon$$ at normal incidence (Kirchhoff).
- **Fit errors** (Wyman et al. table 2, the multi-lobe row): largest squared error 2.0e-4, 6.4e-5
  and 4.9e-4 for x̄, ȳ, z̄, mean 3.1e-5, 7.1e-6 and 1.6e-5.
- **Check:** a black body at the freezing point of platinum (2041.3 K) comes out at 60 cd/cm², the
  candela of 1948, within 2 %. Its color matches the Planckian locus (`blackbody_linear`).
- **An emissivity of 0 0 0 is unknown:** no emission, no reflectance, and the melt is drawn as a
  liquid.

## A gas in a pit, its candle and how it is seen

`plugins/fluid_media/runtime/gas.odin`: a `Gas_Column` on the entity of a gas Fluid with a box
`Volume` is that gas as `GAS_LAYERS` (48) layers from the bottom of the box to `above` metres over
its top, each the mole fractions of O2, CO2, water vapour and the column's own gas (its medium; the
rest the N2 and Ar of dry air, Cramer 1993 table I) and its own temperature. While
`Fluid_Media_Settings.candle` is `Full` or `view` is not `Off`, each fixed step (`gas_columns`):

- a layer lighter than the one over it (density by its molar mass over its temperature) mixes with
  it (convective adjustment), so warm smoke rises and a heavy gas stays down;
- species diffuse into air as Marrero & Mason 1972 correlate them (table 13, eq. 4.3-2,
  ln(pD) = ln A + s ln T − S/T: air-CO2, air-SF6, air-H2O, N2-O2), at each face's temperature and
  the column's pressure (`Gas_Data.Papers`; `Simple` takes one declared 1.6e-5 m²/s); heat diffuses
  at 2.2e-5 m²/s (air's k/(ρ cp) by USSA 1976 eq. 53); each layer cools to 293.15 K in 120 s
  (declared) and the top layer is the hall's air.

A `Gas_Candle` (`candle`, `Candle_Form`) burns stearin as Kapalo et al. 2022 eq. 1 (2 C57H110O6 +
163 O2 → 114 CO2 + 110 H2O; 6.75 g/h measured): `Full` takes the O2 of its layer and gives it CO2,
water and 13.1 kJ per gram of O2 (Huggett 1980, conclusion 2, p. 64: within 5 % for organic fuels),
72 W lit; it dims linearly from the air's O2 to 16.7 % (Que et al. 2020: the O2 at the bottom of
their cylinder when the candle went out) and goes out there until it is back in 20 %; `Simple` is
lit while the gas where it stands (the air, or a pit's gas: none) holds 16.7 % of O2; `Off`, no
flame.

Its plume (`Fluid_Media_Settings.plume`, `Drawn`) is that of Morton, Taylor & Turner 1956: Gaussian
profiles, eq. 7 with α = 0.093 (table 2, p. 13): b = (6/5)αx, g' = (2/3)U²x^(−5/3), U³ = 3F*/(2b'²),
F* = (2/π) g Q/(ρ cp T) with ρ cp T = 7/2 p. Declared: the source at the flame, all the heat in the
plume, the deficiency held to 0.5 near the flame (their small-difference assumption fails there),
drawn to 1.2 m. It is only seen: the column takes the smoke into its layer either way (`Layer`).

`schlieren.odin` draws the columns and plumes in the Post stage (`Fluid_Media_Settings.view`): along
each pixel's ray up to what it shows, light bends by $$\varepsilon = \int \nabla n\, ds$$ across it
(Settles 2001 eq. 2.4). The columns' n − 1 is Ciddor 1996's for moist air with CO2 (eqs. 1-5, the
compressibility of eq. 12; at 589.3 nm, the records' wavelength) plus the pit's gas by its records
refractivity (`Simple`: the CRC refractivities summed); a plume's is the air's less its deficiency.
`Schlieren`: $$1 + f_2\varepsilon/a$$ (eq. 3.6), f2 = 1 m, a = `knife` mm (0.5 by default), the
knife horizontal (bends across the image's vertical: a pit's surface) or vertical (across its
horizontal: a plume) by `knife_edge`; `Shadowgraph`: $$1 + g\int \nabla^2 n\, ds$$ (eq. 6.10 across
both axes; the part along the ray integrates to nothing), g = 5 m; clamped to [0, 2]. Cost on an RX
580 at 960×540: 0.57 ms with a pit filling the view; with a plume filling it, 1.36 ms drawn against
0.57 in its layer; a column step 14 µs (release).

## The media of the table and their sources

Each fit was made on 2026-12-03 against the NIST Chemistry WebBook (SRD 69; Lemmon, McLinden &
Friend), at 1 atm, by `plugins/fluid_media/fits/fit_media.py`. It downloads the tables, fits,
prints each error, and writes the rows and the test data; the columns are in
`fits/fluid_medium.columns.json`. The largest error is against the fitted points; the tests hold
each medium to these.

| Medium | Range (K) | Density | Viscosity | Sound | Surface tension |
| --- | --- | --- | --- | --- | --- |
| water | 273.16-370 | Polynomial, 0.0025 % (IAPWS-95, Wagner & Pruß 2002) | Vogel, 0.52 % (IAPWS 2008, Huber et al.) | Polynomial, 0.005 % | Critical_Power, IAPWS R1-76(2014): B 0.2358 N/m, μ 1.256, b −0.625, 0.0002 % |
| carbon_dioxide | 220-400 | Virial, 0.004 % (0.011 % at 300 K and 5 atm) | Sutherland, 0.46 % | Ideal_Gas γ 1.278, 1.27 % | none |
| sulfur_hexafluoride | 230-400 | Virial, 0.006 % (0.065 % at 300 K and 5 atm) | 0.00091 / 0.036 / 1.45 | Ideal_Gas γ 1.072, 0.12 % | none |
| argon | 100-400 | Virial, 0.006 % | Sutherland, 1.43 % (at 100 K) | Ideal_Gas γ 1.662, 1.02 % | none |
| nitrogen | 200-400 | Virial, 0.0003 % | Sutherland, 0.21 % | Ideal_Gas γ 1.400, 0.06 % | none |
| oxygen | 200-400 | Virial, 0.0004 % | Sutherland, 0.21 % | Ideal_Gas γ 1.393, 0.37 % | none |
| air (dry) | 200-400 | Ideal_Gas, M 28.9644 g/mol | Sutherland, β 1.458e-6, S 110.4 K | Ideal_Gas γ 1.4 | none |

The air row comes from the U.S. Standard Atmosphere 1976. It is not fitted to data here.

**The virial fits make physical sense.** B at 300 K is −121 cm³/mol for CO₂, −270 for SF₆, −15
for argon and −4.4 for nitrogen, the second virial coefficients of these gases. The ideal gas
alone misses SF₆ at 230 K by 2.7 %. The density series (Leiden) holds better away from 1 atm than
the pressure series Z = 1 + Bp/(RT): SF₆ at 5 atm is 0.065 % off against 0.23 %.

## Melts

These are the reference correlations of Assael et al., with their published coefficients (not fitted
here). They are checked against each paper's table of recommended values.

| Medium | Range (K) | Density (Linear) | Viscosity (Exponential) | Uncertainty, 2σ |
| --- | --- | --- | --- | --- |
| aluminium | 933.47-1190 | 2377.23 − 0.311 (T − 933.47) | log₁₀(η/mPa s) = −0.7324 + 803.49/T | 0.65 %, 13.7 % |
| iron | 1811-2480 | 7034.96 − 0.926 (T − 1811) | −0.7209 + 2694.95/T | 0.77 %, 5.7 % |
| aluminium_silicon_eutectic (12 % Si) | 860-1275 | 2603 − 0.241 T | −0.8022 + 658.34/T | 2.0 %, 7.7 % |
| lead_bismuth_eutectic (55.5 % Bi) | 400-1185 | 10922 − 1.096 T | −0.3173 + 346.95/T | 2.9 %, 14.2 % |
| tin_lead_eutectic (61.9 % Sn, solder) | 450-975 | 8472 − 0.810 T | −0.2266 + 280.69/T | 0.4 %, 12.4 % |

- **Sources:** aluminium and iron are from J. Phys. Chem. Ref. Data 35:285 (2006); the eutectics are
  from 41:033103 (2012).
- **Viscosity as DIPPR 101:** $$\ln(\eta/\mathrm{Pa\,s}) = \ln 10\,(-a_1 - 3) + \ln 10\,a_2/T$$
- **Surface tension:** Mills & Su 2006 (Int. Mater. Rev. 51:329), `Linear`:
  - aluminium: 875 − 0.18 (T − 933) mN/m, saturated with oxygen as in air (pure: 1050 − 0.25 ΔT);
  - iron: 1880 − 0.41 (T − 1811) mN/m.
- **Speed of sound:** Blairs 2007 (Int. Mater. Rev. 52:321), c = A − BT as a `Polynomial`:
  - aluminium: 5122 − 0.474 T, which gives 4680 m/s at the melting point against his measured 4690;
  - iron: 4876 − 0.499 T, which gives 3972 m/s against 3973.
- **The eutectics' surface tension and sound** (`eutectic_properties` of `fits/fit_media.py`):
  - Pb-Bi: the NEA's *LBE Handbook* (No. 7268, 2015), σ = 448.5 − 0.0799 T mN/m (eq. 2.27,
    printed p. 69, within 3 %) and c = 1855 − 0.212 T m/s (eq. 2.41, printed p. 86, within 1 %);
  - Al-Si: σ = 849.8 mN/m at 973 K, Goicoechea et al. 1992 (J. Mater. Sci. 27:5247) eq. 5,
    869 − 1.6 x at x = 12 wt % Si, with Mills & Su's slope of aluminium (their pure Al, 869,
    is Mills & Su's 868 there). Sound by Vegard's law in atomic fractions (x_Si 0.116), which
    the NEA's handbook calls a reasonable prediction for LBE: Blairs's Al with Si at its melting
    point, 3900 m/s (Hayashi et al. 2007, Int. J. Thermophys. 28:83; measured 1723-1888 K, held
    there): c = 4980 − 0.419 T;
  - Sn-Pb (solder): the measured values in Pandey & Pandey 1985 (Phys. Chem. Liq. 14:253)
    table I (p. 256) at 673, 873 and 973 K, linear in X₂ between its rows at 0.2 and 0.3 to the
    eutectic's atomic fraction of lead, 0.261 (38.1 % by mass): σ = 503.1 − 0.0200 T mN/m (exact)
    and c = 2413 − 0.218 T m/s (within 0.05 %). X₂ is read as the atomic fraction of lead: the
    text calls it an atomic concentration (p. 255) and fig. 1's axis the mole fraction, though the
    table's footnote says wt % (declared). Vegard's law in atomic fractions on Hayashi's Pb and Sn
    agrees: at X₂ 0.60 and 673/873/973 K it gives 2058/2002/1974 m/s against the table's
    2080/2030/2005, where reading X₂ as wt % would give 2148/2093/2065. Below 673 K the lines
    are extrapolated (at 500 K: 0.493 N/m, 2304 m/s). The NIST solder
    database gives 417 mN/m in air and 464 in nitrogen at T_liq + 50 °C: an oxide lowers it.
- **Emissivity** at 650, 550 and 450 nm (`melt_emissivity` of `fits/fit_media.py`, which writes it):
  - iron: 0.374, 0.397, 0.412. At 650 nm: Watanabe, Susa, Fukuyama & Nagata 2003 (Int. J.
    Thermophys. 24:473), eq. 1 with table I, liquid at its melting point; they measured 650 to 800
    nm (0.37 to 0.385). At 550 and 450 nm: 1 - R of the dielectric function of the liquid at its
    melting point, Miller 1969 (Phil. Mag. 20:1115) fig. 5, read from the page (eps1 - 1 and sigma;
    his points start at 2.09 eV, so 650 nm stays Watanabe's). The solid's slope (Touloukian & DeWitt
    1970, TPRC vol. 7, table 97) agrees at 550 nm but is 7 % higher at 450;
  - aluminium: 0.10, 0.10, 0.09, liquid at 1550 K: Krishnan & Nordine 1993 (Phys. Rev. B
    47:11780) fig. 5, the mean of their points within 25 nm of each wavelength (they scatter by
    0.01), over the solid's 0.088, 0.079, 0.076 (Palik's Handbook vol. I). At 1000 K it glows
    1.2 nits in the red: nearly a mirror;
  - the eutectics radiate the mean of their liquid elements by atomic fraction (declared; Comins
    1972 found the effective valency of liquid Cu-Sn linear in it). The elements, at 650, 550
    and 450 nm: tin 0.178, 0.173, 0.177 (Petrakian et al. 1980, Phys. Rev. B 21:3043, table II,
    261 °C); lead 0.299, 0.309, 0.319 (Hodgson 1961, Phil. Mag. 6:509, the Drude model of his
    eqs. 2-4 with his table's parameters at 567 °C, p. 515, which he says his points follow);
    bismuth 0.353, 0.367, 0.395 (Hodgson 1962, Phil. Mag. 7:229, fig. 4, his points at 505 °C, which
    fall under his curve toward the ultraviolet); silicon 0.229, 0.230, 0.220 (Kawamura et al. 2005,
    Meas. Sci. Technol. 16:386, fig. 10, from 550 nm; at 450 nm Kawamura's 550 nm level times the
    shape of Jellison & Lowndes 1987, Appl. Phys. Lett. 51:352: 1 - R of their table II polynomials
    in eV, 0.289 at 450 nm against 0.302 at 550). Solder 0.21, Pb-Bi 0.33, Al-Si 0.11; solder at 500
    K reflects 0.79 and does not glow.
  - `Fluid_Media_Settings.emissivity` `Grey` gives every melt its 550 nm emissivity at every
    wavelength (the simple form); `Spectral`, the default, the three above.

## Mercury, a wine's base, glycerol

| Medium | Range (K) | Density | Viscosity | Surface tension | Sound |
| --- | --- | --- | --- | --- | --- |
| mercury (`Melt`) | 273-573 | Polynomial fit to Vargaftik, 0.005 % | Vogel fit to Vargaftik, 0.27 % | 489 − 0.23 (T − 235) mN/m (Mills & Su; Keene A) | 1559.1 − 0.483 T (Blairs) |
| ethanol_water_12_vol | 293-323 | Polynomial, 0.07 % | Vogel, 0.08 % | Linear, 0.29 % | Vatandaş et al. 2007 eq. 2 at 12 % |
| glycerol | 291-356 | 1277 − 0.654 (T − 273.15) (Cheng eq. 24) | Vogel fit to Cheng eq. 22, 0.6 % | Linear fit to Vargaftik, 0.56 % | 1963.09 + 1.66486 T − 0.00620823 T² (Santos et al. 2023 eq. 6) |

- **Mercury.** Density and viscosity come from Vargaftik's handbook (pp. 141-142, 152-153).
  - Blairs's relation gives 1446 m/s at the melting point, against his own table 1's 1466: an
    inconsistency of the paper, kept as printed.
- **ethanol_water_12_vol** is the base of a wine: 12 % ethanol by volume at 20 °C (x₂ = 0.0405) in
  water, by the Jouyban–Acree correlations of Khattab et al. 2012 (Korean J. Chem. Eng. 29:812,
  eq. 5-7) over their measured pure liquids.
  - **Checked transcription:** the correlations reproduce their table 1's calculated rows (x₂ =
    0.033 and 0.072) within 0.23 %.
  - **Declared:** these are the correlations, not the mixtures' measurements, which they miss
    near this x₂: the surface tension by +5 % at x₂ 0.033 and 293 K (up to +11 % at 323 K), the
    viscosity by −10 % at x₂ 0.072 and 293 K (+22 % at 323 K). Danner re-anchors the viscosity at
    20 °C; its temperature slope and the surface tension keep the correlation's error.
  - **Not in it:** a wine's sugars, acids, glycerol and colour.
  - **Sound:** Vatandaş, Koç & Koç 2007 (Eur. Food Res. Technol. 225:525) eq. 2, a regression in
    the volume fractions over 10-50 °C: 1579 m/s at 20 °C. The paper labels E and W in %, but
    its coefficients only work as fractions of 1, as read here (declared). It misses pure water
    by +2.4 % (1518 m/s against 1482).
- **Glycerol.** Cheng 2008's viscosity is calibrated on Segur & Oberstar (within 3 %). Vargaftik's
  table (book p. 423) is 14-18 % higher at 40-50 °C: the sources disagree there. Volk & Kähler
  2018 (Exp. Fluids 59:75, eq. 7) refit Cheng's density as 1273 − 0.612 t; eq. 24, kept, is
  0.2 % heavier at 20 °C.
  - **Sound:** Santos, Ferreira, Ratkajec & Santos 2023 (ECNDT 2023, paper 30), eq. 6 over
    298-353 K: within 0.13 % of their table 1 (sample a, and sample b above 340 K).

## The sound each medium takes

| Medium | Model | Coefficients and their sources | 400 / 2530 / 16000 Hz at 20 °C, 1 atm (Np/m) |
| --- | --- | --- | --- |
| water | `Francois_Garrison`, fresh | Francois & Garrison 1982 | 4.1e-9 / 1.6e-7 / 6.5e-6 |
| ethanol_water_12_vol | `Classical` | 2.73 over the viscous: Storey 1952 fig. 1 at 3.97 mol %, 25 °C, plus the extract's viscous share | 4.4e-9 / 1.8e-7 / 7.0e-6 |
| air | `Iso_9613`, the substance's humidity | ISO 9613-1 (Bass et al. 1995) | 1.6e-4 / 2.8e-4 / 4.9e-3 (its humidity) |
| carbon_dioxide | `Relaxing` | τ 6.61 µs at 23 °C (Angona 1954), slope 82.8 (H&L p. 247), C∞ 5/2 R | 0.0052 / 0.21 / 6.5 |
| sulfur_hexafluoride | `Relaxing` | τ whose peaks fall where Beste 1970 heard them (tables IV and V, 5.9 %), C∞ 3 R (H&L table 54-3); 1.427 over the classical (Wu et al. 2020: rotational bulk viscosity 0.62 μ); vapor: Steinfeld et al. 1970 table V | 0.0010 / 0.041 / 1.6 |
| argon | `Relaxing`, none | classical | 3.1e-6 / 1.2e-4 / 4.9e-3 |
| nitrogen | `Relaxing`, with water vapor | 1.313 over the classical (H&L table 49-2); vapor: Zuckerwar & Meredith 1982 eq. 11 | 2.8e-6 / 1.1e-4 / 4.5e-3 dry; 3.1e-4 / 5.1e-4 / 4.9e-3 at 50 % |
| oxygen | `Relaxing`, with water vapor | 1.19 over the classical (H&L table 49-2); relaxation: Henderson, Clark & Lintz 1965 table I | 2.5e-4 / 3.7e-4 / 5.2e-3 dry; 2.8e-4 / 0.011 / 0.28 at 50 % |
| mercury | `Classical` | 1.2 (H&L table 73-1); κ 7.9 W/(m K) (Nakamura; Mills et al. 1996 table 14), cp 27.963 J/(mol K) (JANAF), at 300 K | 9.8e-10 / 3.9e-8 / 1.6e-6 |
| aluminium, iron | `Classical` | κ 91 and 33 W/(m K) (Mills et al. 1996), cp 31.751 and 46.024 J/(mol K) (JANAF), at the melting point | |
| lead_bismuth_eutectic | `Classical` | κ 9.38 W/(m K) (NEA LBE Handbook 2015 eq. 2.91), cp 148.2 J/(kg K) (eq. 2.51), at 400 K | |
| tin_lead_eutectic | `Classical` | κ 26.2 W/(m K) and cp 30.17 J/(mol K): the mean by atoms of liquid Sn (30.0, 29.7 at 232 °C) and Pb (15.4, 31.5 at 327 °C), Iida & Guthrie 2015 vol. 2 tables 17.11 and 17.6; κ an upper bound (an alloy scatters more) | |
| aluminium_silicon_eutectic | `Classical` | κ 64 W/(m K) and cp 1.19 J/(g K): Mills 2002, LM13 (4032, Al-12Si with Cu, Mg, Ni), table 1 at 573 °C; κ estimated there from its diffusivity | |
| glycerol | `Classical` | 1.78 over the viscous (H&L p. 457, Piccirelli & Litovitz: 0.5 % water, 30 MHz; table 73-1 at 50 °C) | |

- **Every gas** takes its Prandtl number and $$C_v/R$$ from the NIST tables at 300 K.
- **A liquid metal's** $$\gamma - 1 = T a^2 c^2 / c_p$$ comes from the row's own expansion $$a$$
  and speed of sound: 0.139 for mercury, 0.297 for aluminium, 0.601 for iron. Its heat conduction
  takes about four times what its viscosity does.
- **Checked:**
  - mercury against H&L tables 72-1 and 73-1: viscous 1.05 (1.0), thermal 4.1 (4.1), measured
    6.2 (6.1), in 1e-17 s²/cm;
  - CO₂'s τ against the impact and shock tubes of H&L table 52-1 at 20-760 °C, within 30 % (the
    scatter of that table);
  - SF₆'s peak of absorption per wavelength against Beste's (Acustica 23:121, table IV, −20 to
    20 °C, and his refit of Haebel's, table V, 11 to 215 °C) within 6 %, the most at −20 °C, where
    Beste finds the collisions below the Landau-Teller line; its τ against Holmes & Stott's
    0.744 µs at 20 °C (J. Phys. D 1:1331, table 5) within 5 %. The τ of dispersion (Hodkinson &
    North, O'Connor: 0.64 and 0.59 µs near 20 °C) would put the peak 11 % too high;
  - the relaxation in reals against complex arithmetic, within 1e-9.
- **Declared approximations:**
  - humidity reaches every gas but argon, and only the sound they take: their density, speed of
    sound and viscosity are the dry gas's;
  - N₂'s rate with the vapor is Zuckerwar's high-humidity slope at every humidity
    (their low-humidity one, 1.16e5, overlaps it at room temperature);
  - the wine's base absorbs what Storey measured (1952, Proc. Phys. Soc. B 65:943, fig. 1: 23.8e-17
    s²/cm at 3.97 mol % and 25 °C, measured in pixels on the page at 600 dpi), 2.91 times the Stokes
    absorption of its own viscosity, density and speed (8.17e-17; his calculated, from 1952 data, is
    9.1, giving 2.62), measured at 22.5 MHz: under the relaxation it is at least this. Tested as a
    ratio to fresh water's at 25 °C against his 23.8/21.5 = 1.107 (within 6 %). The extract's share
    of the viscosity adds only its viscous absorption: (2.91 + 0.1045)/1.1045 = 2.73 times the
    wine's viscous, held at every temperature (Storey p. 946 and H&L p. 510: the ratio depends on
    it);
  - Prandtl numbers, $$C_v$$, $$\kappa$$ and $$c_p$$ are held at one temperature;
  - CO₂ takes 1.122 times the classical part for its rotation (Lambert 1977: Z_R 2.5 at 300 K, table
    5.3; 6.91 collisions a ns at 273 K and 1 atm, table 1.1: τ_rot 0.379 ns), held at 300 K; SF₆
    takes 1.427 times it (Wu et al. 2020, J. Fluid Mech. 901:A23: a rotational bulk viscosity of
    0.62 times the shear one at 298 K), held at every temperature;
  - the gases' $$\gamma_0 = 1 + 1/c_2$$ takes NIST's $$C_v/R$$ at 300 K while their speed of sound
    takes the fitted γ (CO₂: 3.490 against the 3.60 of its 1.2778), about 10 % apart in the heat
    capacity that relaxes, so about 7-10 % in the peak absorption;
  - the sound checks of Pb-Bi and Al-Si are their rows' own formulas (no data of the source);
  - glycerol's 1.78 is held at every temperature.
- **SF₆'s largest absorption per wavelength** is 0.31 here, as Beste measured it (0.305-0.311 Np
  at −20 to 20 °C, table IV); Hodkinson & North's 0.62-0.64, twice that, are likely of the
  intensity.

**Read from the papers:**
- water's refractive index: Hale & Querry 1973, table I, 25 °C: 1.331, 1.333, 1.337;
- water's absorption: Pope & Fry 1997, table 3, 22 °C: 0.340, 0.0565 and 0.00922 1/m. The value at
  450 nm was 0.0145 before, from memory and wrong.

**Gases:** the refractive index at 589.3 nm, 0 °C and 101.325 kPa, one value for the three
channels (declared: between 450 and 650 nm n − 1 changes 1.25 % in SF₆, about 1.3 % in air and
2 % in CO₂):
- air, argon, CO₂, N₂ and O₂: the CRC Handbook's table "Index of refraction of gases" (97th ed.);
- SF₆: He et al. 2021 (Atmos. Chem. Phys. 21:14927) eq. 8, given for 288.15 K, taken to 0 °C as an
  ideal gas: 1.0007675.

**Mercury** is drawn as the mirror it is. Its emissivity at 650, 550 and 450 nm (0.219, 0.221,
0.221) is 1 − R at normal incidence, with Fresnel's $$R = ((n-1)^2 + k^2)/((n+1)^2 + k^2)$$, and n,
k from the dielectric function of Inagaki, Arakawa & Williams 1981 (Phys. Rev. B 23:5246), table II,
linear between its photon energies. That gives R = 0.78 across the visible. Cold, it does not glow.

**A red wine's colour:** Fan, Liu, Li & Zhang 2023 (Foods 12:924) give, in their table 1, the CIELAB
colour of twelve Cabernet Sauvignon wines through 1 mm (D65, 10°). Their eq. 1-8 compute it from the
transmittance at 450, 520, 570 and 630 nm. That is three equations (X, Y, Z) in four transmittances.
Taking the absorbance at 570 nm as the mean of those at 520 and 630, each wine solves exactly
(`wine_absorption` of `fit_media.py`). The median of the twelve, per mm, is A450 0.527, A520 0.581
and A630 0.161. As Napierian absorption (Beer–Lambert), added to water's, that is 371, 1048 and 1213
1/m at 650, 550 and 450 nm (650 takes 630's; 550 is linear between 520 and 570). The OIV method
(OIV-MA-AS2-07B) defines the measurement at 420, 520 and 620 nm but gives no values.

**Glycerol's refractive index:** Jakubczyk et al. 2023 (Mendeley Data), n(T, λ), the 20 °C
column, linear between its wavelengths: 1.4713, 1.4752 and 1.4817. Its absorption is not known, so
it is taken as clear.

The water plugin gives a substance's absorption to the renderer as the colour it leaves over a
length (`substance_attenuation_distance`): a metre, or for one that takes more than 1/m (the wine)
the length over which its strongest channel falls to 1/e, so that no channel rounds to 0.

DIPPR's own coefficients are a proprietary compilation. Its equation forms are used here with
coefficients fitted to public data.
