# Room acoustics (the `acoustics` plugin)

`plugins/acoustics` measures, with rays, how long the room around each listener rings, for the
listeners in the `Volume` of a `Measured_Reverb`. It writes those times per listener in
`audio.Audio_Rooms`, and the room reverb rings for them in place of the `room_size` and `damping`
of the `Audio_Reverb` heard there, whose `wet` and `width` stay
([reverb](audio.md#reverb)). The walls its rays meet mirror the spatial sources it hears into
image sources, their early reflections ([image sources](#image-sources)). A project that places
no `Measured_Reverb` pays nothing for it, nor does a listener outside every such zone.

## Surfaces

`Acoustic_Surface` on a body says what it does to a sound that reflects off it: a
`Surface_Material` of Vorländer 2008, *Auralization*, Annex (random-incidence absorption per
octave, 125 Hz to 8 kHz, from the PTB database of Bork 2005), or `Custom` with its own absorption
per band and scattering. A body without one reflects as `Hard_Average`.

| Material | Annex row | Page |
| --- | --- | --- |
| `Hard_Average` | walls, hard surfaces average | 304 |
| `Rough_Concrete`, `Smooth_Concrete` | rough concrete; smooth unpainted concrete | 304 |
| `Glass` | single pane of glass, 3 mm | 305 |
| `Wood` | wood, 1.6 cm thick, on 4 cm wooden planks | 305 |
| `Carpet` | 9 mm tufted pile carpet on felt underlay | 306 |
| `Cotton_Curtains` | cotton curtains (0.5 kg/m²) draped to 3/4 area, about 130 mm from wall | 306 |
| `Rockwool` | rockwool 50 mm thick, 80 kg/m³ | 308 |

- **Bands.** `surface_bands` reads the octaves at the middles of the bands of the mixer in log
  frequency (400 Hz between 250 and 500, 2.53 kHz between 2 and 4 kHz); above 8 kHz the 8 kHz
  octave holds, as the tables have none higher.
- **Scattering** of every material is 0.05: below a structural length of an eighth of a wavelength
  it is "generally smaller than 0.05" (Annex, p. 311).

## Rays

`trace` (`rays.odin`) is stochastic ray tracing (Krokstad, Strøm and Sørsdal 1968) as Vorländer
2008, section 11.2, describes it:

- Rays leave the listener in directions uniform on the sphere (eq. 11.1), with energy 1 per band.
- Each wall multiplies that energy by 1 minus its absorption. The medium of the listener takes
  exp(-2 a d) along each flight: the air of `Audio_Atmosphere`, or what `Audio_Medium` says.
- A ray leaves each wall specularly or, as often as its scattering says, by Lambert's law: theta =
  arccos sqrt(z1), phi = 2 pi z2 (eqs. 11.2 to 11.4).
- A sphere of radius `detector` about the listener (eq. 11.5) sums the energy of each passage back
  through it into an echogram of 1 ms bins (11.2.3), the direct sound left out.
- A ray ends 60 dB down or after `seconds`.
- A ray that meets nothing within `ESCAPE_REACH` (1 km) has left the room.
- A ray that starts inside the listener's own body (closer than 1 mm) is traced past it. One whose
  paths stay that short `RAY_STUCK` times in a row is given up.
- Any split of the rays of a sequence (`first`, `count`, `seed`) adds up to the same echogram.

## Image sources

`images.odin`: image sources in a room of any shape (Borish 1984; Allen and Berkley 1979 treat the
rectangular room). Rays collect the planes of the walls and each image's audibility is backtraced
from the listener (Vorländer 2008, 11.3.2), not the full hybrid of rays and images of 11.4.

- **Planes**: the walls each ray of the measure meets first and second (`trace`'s `planes`), one
  plane for hits whose normals are within a cosine of 0.999 and 2 cm (`Reflectors`, at most
  `REFLECTORS_MAX` 16). Each frame a plane keeps 0.95 of its hits; one met less than once gives
  its place to a new one.
- **Images**: a source is mirrored in each plane it is in front of (eqs. 11.33, 11.34), and each of
  those in each other plane, up to `order`.
- **Audibility** (11.3.2), backtraced from the listener: the path of an image must meet each wall
  it was mirrored in where it crosses its plane (within 5 cm), and nothing but the source's own
  body on its way to it. The probe of the physics is the test of the point in the polygon: a
  doorway, an edge or a pillar in the way are found as they are built.
- **What it gives back**: each wall it meets gives R = sqrt(1 - alpha) of each band (eq. 11.37),
  alpha of its `Acoustic_Surface`.
- **Kept**: the 24 strongest (`REFLECTIONS_MAX`, by mean R over distance). An image keeps its slot
  in `audio.Audio_Reflections` while the same walls make it, so its echo glides as it moves.
- **Which sources**: the `reflected` (8) nearest of those `spatial` and `playing` within their
  `max_distance` of a listener whose room is measured, heard by the nearest. `sources` of them are
  found again each frame, a new one first (before `audio_sources`, so a source that starts is heard
  with its echoes). The mixer pays for each voice with reflections
  ([audio](audio.md#early-reflections)): the nearest are those that matter.

## Decay

`decay_of` reads T30, T20 and EDT per band as ISO 3382-1 does from an impulse response: Schroeder's
(1965) backward integration, then a line by least squares from -5 to -35 dB, from -5 to -25 dB and
from 0 to -10 dB. Rays stop, so the integral stops too and its curve bends down. Schroeder's curve
is sensitive to its upper limit (Xiang 2025, after Xiang 1995): what lies past the end is added
back as one exponential decay of the time fitted (the correction C of ISO 3382-1:2009, 5.3.3,
eq. 3), four rounds at most: they stop once a round moves
the time by no more than `DECAY_SETTLED` (1e-4) of it. `decay_time` takes T30, else T20, else EDT.
A measure reads its decay first at once, then once a sixteenth of the window has come in, one band
a frame (`decay_band`): a read of the three at once cost some 2.5 ms in the room of concrete, the
p95 of the step.

## The reverb

`engine/audio`'s `audio_reverb` gives the mixer the times of the rooms of its listeners
(`rooms_times`: their average in log time over those measured, none for one in a medium of its
own), and the room reverb of `Audio_Output.reverb_model` rings for them
([reverb](audio.md#reverb)): the network for any time from 0.1 s, the plate within its range.

## Settings and cost

`Acoustics_Settings` (`rays` a frame per listener, `window`, `detector`, `seconds`, `order` of the
image sources, `reflected` sources, `sources` found again a frame): by default 8, 512, 1 m, 2 s, 2,
8 and 2. The image sources of 2 sources a frame add 0.1 ms to the step in the room of concrete and
0.3 ms in the soft one (`order` 2 against 0, 180 frames).

| Room (gallery of fluids, i5-7400, not idle) | Mean cost of the step | p95 |
| --- | --- | --- |
| concrete, 147 m³, rings 4 s | 0.4 to 0.6 ms (was 0.56 to 0.87) | 1.9 to 2.0 ms (was 3.2 to 3.4) |
| soft (carpet, curtains, rockwool) | 0.11 ms | 0.43 to 0.47 ms |
| a listener in no measured room | none | none |

In the room of concrete a bounce costs about 1 µs, most of it the physics probe. A trace asks for
the surface of each body it meets once (`SURFACE_MEMO`), which took 0.4 µs a bounce. The step
traces on one thread. The walk of the static tree (134 shapes, height 11, built by binned surface
area) takes 224 ns of a probe, measured offline over the gallery's own leaves and 455 of its rays;
a four-wide BVH made from that tree walks them in 103 ns with the same hits, which would save some
0.06 ms a frame here: not built.

## Checked

- **Diffuse cube of 5 m** (`rays_test.odin`, absorption 0.1, 0.2, 0.3, Lambert): T30 1.289,
  0.623 and 0.399 s against Kuttruff 2000, eqs. 5.32 and 5.33, with the variance of the free paths
  of his table 5.1 (gamma² 0.342): 1.298, 0.626 and 0.401 s. All are longer than Eyring's (5.22):
  1.274, 0.602 and 0.376 s. Its free paths average 1.0090 times 4V/S (3.333 m, 5.12), as
  the Monte-Carlo of Kuttruff's table 5.1 finds them.
- **The medium**, by the term 4mV of eq. 5.23: within 1.5 %.
- **Image sources in a box** (`images_test.odin`): the rays find its six walls and nothing else;
  from a point inside, each point of the lattice of Allen and Berkley (their eqs. 6, 7) within two
  reflections is audible by exactly one order of its walls (Vorländer 2008, 11.3.3, note 52): 6
  and 18, each giving back R per wall. A doorway where a path crosses its wall, or a box on the
  path, takes that image away and no other.
- **PTB's Round Robin III, phase 3** (`ptb_test.odin`, the studio of Bork 2005, Acta Acust.
  united Ac. 91:740 and 753, its data in `testdata/ptb_studio.txt`): T30, EDT and C80 read by the
  rays fall within 2σ of the 21 programs of the round robin in every octave from 125 Hz to 4 kHz.
  From 1 to 4 kHz the rays and those programs ring 10-15 % shorter than PTB measured.
- **BRAS, room CR2** (`bras_test.odin`, Aspöck et al. 2020, doi:10.14279/depositonce-6726.3,
  CC BY-SA 4.0; the simplified model of Dijkman, Hoekstra and Hornikx 2025): T30 and EDT within
  4 JND (20 %) and C80 within 2σ of the positions, per octave from 125 Hz to 4 kHz. The rays ring
  4-16 % long: the simplified model has 4 % less surface than the one BRAS fitted by Eyring, and
  under 1 kHz the scattering is the floor of 0.05. How both rooms were built and credited:
  [the fluid gallery article](https://matualeman.ar/en/posts/fluid-gallery-for-mirai/#rooms).
- **The gallery, live** (T20 of the clap's tail, read by octaves; Sabine with the doorway of the
  room of concrete is about 4.2 s at 400 Hz):

| Room | Rays measure (400 Hz / 16 kHz) | The plate rings | The network rings |
| --- | --- | --- | --- |
| concrete | 4.07 / 0.38 s | 4.08 / 0.93 s | 4.53 / 0.52 s |
| soft | 0.19 / 0.08 s | 0.79 / 0.35 s, its edge | 0.14 / 0.11 s |

- **Early reflections, live**: the clap recorded 4.2 m from its speaker and deconvolved by its
  sound. Without image sources its first 50 ms hold only the rise of the tail, -12 dB of the direct
  sound; with them, echoes where the geometry puts them: the floor at 2.4 ms (0.83 m more of path),
  the ceiling at 5.0 ms, the side walls at 9.1 ms, then the second order. In concrete they come
  -5 to -9 dB under the direct sound, +8.7 dB in all over the first 50 ms; in the soft room the
  same delays 7 to 9 dB lower, carpet, curtains and rockwool taking them.

## The level of the tail

From the same echogram, `tail_level` (`decay.odin`): the energy of the tail at each band over the
direct sound of a source 1 m away, 4 E / (N r²) (a ray carries 1/N of the source; the detector of
radius r meets π r² / 4π d² of those straight from it), counted from `order` mean free paths on
(past the reflections its image sources give) and with the decay past the rays' time added as the
fitted time would go on. In a diffuse cube it is 16π/R, R = Sα/(1−α) the room constant of
Hopkins and Stryker 1948 as Beranek uses it (Vorländer 2008, eq. 11.19, p. 192). Kuttruff's
eq. 5.37, w_r = 4P/(cA), has no (1−α): the rays count the energy after the first reflection,
hence the (1−α). Within 5 % at α 0.05 and 0.1 and 10 % at 0.2
(`a_diffuse_cube_is_as_loud_as_its_room_constant`). It goes to `Audio_Rooms.levels`, averaged over
the listeners in log as the times are, and to the mixer (`room_levels_set`), where the network
rings at that level ([reverb](audio.md#reverb)). In the gallery's concrete room (6 × 3.5 × 7 m) it
reads 8.7, 4.96 and 0.45 at T 4.21, 2.42 and 0.39 s; Sabine's absorption for 2.42 s gives 4.85.

## Not done

- Tracing on several threads: the probe of the physics is not known to be safe.
- Edge diffraction and the head of each reflection are the `audio` package's
  ([around an edge, the head on headphones](audio.md)).

## Verification

`mirai test plugins/acoustics/runtime --no-gpu`; the reverbs and the reflections, `mirai test audio
--no-gpu` (`reverb_times_test.odin`, `reverb_network_test.odin`, `reflections_test.odin`); the
voices given them, `mirai test engine/audio --no-gpu`.
