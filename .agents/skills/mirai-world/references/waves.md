# Waves: every model of a moving water surface

Every way the engine moves a water surface, what each computes, where it lives and how it stands
against its source. **[T]** is Tessendorf, *Simulating Ocean Water*, SIGGRAPH 2004 course notes
(Gerstner §4.1 eq. 26-30, dispersion §4.2 eq. 31-35, Phillips §4.3 eq. 39-42, FFT §4.4, choppy
waves and the Jacobian §4.6 eq. 44-49, iWave §5 eq. 50, caustics §7.2.1). **[E]** is an engineering
choice of the engine that no cited source makes. How the external methods compare (the video *I
Tried Simulating The Entire Ocean* and its repository) is in
[oceanography](oceanography.md#against-the-sources).

## Overview

| Model | Where | Feeds physics | Source |
| --- | --- | --- | --- |
| [Gerstner sum](#gerstner-sum) | `sim/fluid_waves.odin`, `water_waves.slang` | yes | [T] 26-30 |
| [Wind sea](#wind-sea-pierson-moskowitz) | `fluids.odin` `fluid_waves_of` | yes (as Gerstner) | Horvath 2015 eq. 18 |
| [Spectral ocean](#spectral-ocean) | `sim/fluid_spectrum.odin`, `water/runtime/ocean.odin` | yes | [T] 31-47 |
| [Detail trains](#detail-trains-and-caustics) | `water.slang` | no (normals, caustics) | [T] 31 |
| [Demo ripples](#demo-ripples) | `demo/shaders/ocean.slang` | no (normals) | none |
| [Deform kinds](#deform-ripple-and-wave) | `plugins/deform` | no (any mesh) | none |

Bodies float on the surface `fluid_spot` gives
([physics](../../mirai-physics/references/physics.md#fluids)); the `water` plugin draws the same
surface ([water](water.md#appearance)). Only the first three move
the water bodies feel; the rest shade or deform.

## Gerstner sum

`Fluid_Waves.model = Gerstner`: up to `FLUID_WAVES` (8) trochoidal waves, `Fluid_Wave{direction,
length, amplitude, speed, phase}` and one `steepness` s in [0, 1].

- `wave_terms` (per frame or step, from an origin o): `k = 2 pi / length` along the direction,
  phase `theta0 = phase - k c t + k.o` reduced to [-pi, pi) in f64, and the sideways amplitude
  `across = A s min(1, WAVE_FOLD / sum(k A))` with `WAVE_FOLD = 0.9`.
- `wave_point` at the rest point p: `D = -sum across d^ sin(theta)`, `y = sum A cos(theta)`,
  `grad y = -sum A k sin(theta)`, Jacobian `J = I - sum across k cos(theta) d^ d^T`; normal
  `normalize(T_z x T_x)` of the displaced surface's tangents `T_x = (Jxx, dy/dx, Jzx)`,
  `T_z = (Jxz, dy/dz, Jzz)`.
- `wave_surface` inverts `p + D(p) = x` by Newton (`WAVE_ITERATIONS` = 3, stops at `|det| <= 1e-6`)
  and gives `y(p)` and the normal of the iterate that misses least (of four): the height over a
  fixed place.
- GPU: `water_waves.slang` is the twin line for line (`water_wave_point`, `water_surface_at`), fed
  the CPU's own `wave_terms` (`bodies_relative`), so phases are reduced once, in f64. The sheet
  moves each vertex forward (no inversion) and fades a wave shorter than 4 cells of its ring, so far
  away it draws fewer waves than physics feels.

Against [T]:
- Form, signs and phase are those of eq. 26-30 (`x = x0 - (k/k) A sin(k.x0 - w t + phi)`).
- `WAVE_FOLD` is [E]: [T] only says one wave loops when `k A > 1`. Capping `sum k across <= 0.9 s`
  keeps every eigenvalue of J at least 0.1, so the sum never folds.
- `w = k c` with `c = speed sqrt(g length / 2 pi)`: [T] eq. 31 exactly when `Fluid_Waves.speed` is
  1, the default. Eq. 32-35 (depth, tension, quantized loops) are not used.
- The inversion and the exact normal are [E]; [T] draws the displaced grid only.
- Tests: `sim/fluid_waves_test.odin` (inversion residual under 1 mm, buoyancy follows the surface,
  snapshot round trip). No test compares the Slang twin with the Odin one.

## Wind sea (Pierson-Moskowitz)

`fluid_waves_of` turns the component into the Gerstner waves above: the entity's own
`Wave_Train`s first, then, in the slots left, a sea of the `Wind` at the fluid. The wind U is
`|Wind|` there; nothing is made under 0.1 m/s or with `Fluid_Waves.wind <= 0`.

- Pierson-Moskowitz as Horvath 2015 eq. 18 writes it: `w_0 = g / (1.026 U)` (the wind of 19.5 m
  of that of 10 m, the world's), peak `w_p = (4 beta / 5)^(1/4) w_0 = 0.855 g / U`; bands from
  `0.8 w_p` to `4 w_p` in equal ratio r over the n slots, each of width factor
  `sqrt(r) - 1/sqrt(r)`.
- Density `S(w) = 8.1e-3 g^2 w^-5 exp(-0.74 (w_0 / w)^4)`; band amplitude
  `a = sqrt(2 S(w) w b)`; length `2 pi g / w^2` (eq. 31 inverted); direction the wind's plus a
  uniform `+-spread * 90` degrees; random phase.
- Then every amplitude is scaled so the significant height `4 sqrt(sum a^2 / 2)` is
  `4 sqrt(alpha / (4 beta)) g / w_0^2 * wind`, 0.209 (1.026 U)^2 / g.

Against [T]: [T] has no Pierson-Moskowitz spectrum (its only spectrum is Phillips, eq. 40). The
constants were first uncited, with the wind taken at 19.5 m. The spread is uniform per band,
not [T]'s `|k^.w^|^2`; amplitudes are deterministic, not the gaussians of eq. 42.

## Spectral ocean

`Fluid_Waves.model = Fourier` on a plane: a gaussian random field of the Phillips spectrum taken
to space by inverse FFT, with choppy displacement and its Jacobian. Every equation and choice,
with its number, is, as the code evaluates it, in [oceanography](oceanography.md); in short:

- Modes (`spectrum_mode`, the one generator of the CPU and the GPU): `h~0 = (xi_r + i xi_i)
  sqrt(P_h / 2)` [T] 42 with Box-Muller from a PCG stream keyed by seed, cascade and (n, m);
  `P_h = A exp(-1/(k L)^2) / k^4 |k^.w^|^p exp(-k^2 l^2)` [T] 40-41; frequency
  `w^2 = g k tanh(k D)(1 + k^2 L_s^2)` [T] 31-33, quantized to the repeat T [T] 34-35.
- Evolution `h~ = h~0 e^(i w t) + conj(h~0(-k)) e^(-i w t)` [T] 43; eight real fields (h, D,
  slopes [T] 37, derivatives of D [T] 44) in four complex transforms. D is `+i k^ h~`, the sign of
  Gerstner [T] 26: [T] 44 prints `-i`, which sharpens troughs, not the crests its text names (a
  negative `choppiness` gives the equation as printed).
- Cascades [E]: four patches (1024, 173, 29.3, 4.96 m), each keeping `|k|` from 6 steps of its own
  patch to 6 of the next finer, power scaled by `(L_0 / L_c)^2` so the density is continuous.
- GPU: 256^2 per cascade each frame (`water_ocean_*.comp`), maps A and B as halves in a world
  buffer (with box-filtered levels the sheet reads by its cell size) and RGBA16F textures.
  Physics: the modes `|n|, |m| < 36` of each cascade on 128^2 grids, taken to the time of the
  world while a body reaches the waves or by the first query of a step, sampled bilinearly; height
  by Newton on
  `x0 + lambda D(x0) = x`, keeping the unfolded iterate that misses least.
- Foam [E] (accumulation from the video, not [T]): where the Jacobian of the whole map (every
  cascade summed, [T] 45) is under `Water.foam_bias`, kept in a world grid around the camera;
  drawn from the pixel's own J where it folds now, and from the grid as `1 / J` of the place.
- Spray [E]: around the camera where foam is made (J under `Water.foam_bias`; [T] §4.6 puts
  spray where the map folds, J < 0, which alone was too rare to see) (`phys.fluid_fold`, `water`
  `spray_of`); the physics grids fold as the drawn sea does (0.19 % against 0.20 % of the sea at
  lambda 1.3, 1.04 % against 1.10 % at 1.6).
- Measured (`bench_spectrum_fidelity`): the physics differs from the drawn sea by 0.07 of its rms
  height and 0.16 of its rms slope, 4.4 ms a step (a grid of 64 strayed 0.25 and 0.36).
- Storms [E]: the modes are of A = 1 and every field scales by `sqrt(A)` (`spectrum_gain`), so A
  and lambda change (a storm rising) without making or measuring a mode again; the wind shapes
  the modes, and a change of it makes them again (milliseconds), smoothly, from the same gaussians.

### How violent a sea is

Phillips is self-similar: the height and the length of the waves both grow as `V^2`, so the
steepness of the sea (height over length) does not change with the wind; it grows as `sqrt(A)`.
More wind alone gives a larger calm sea. Measured with the spectrum of the engine (numpy, 200k
places, `p` = 2, `l` = 0.02 m):

| V m/s | A | Hs = 4 sigma | dominant wave | Hs / length | J < 0 at lambda 2 |
| --- | --- | --- | --- | --- | --- |
| 12 | 1e-8 | 1.7 m | ~83 m | 0.020 | 0 % |
| 25 | 1e-8 | 7.3 m | ~450 m | 0.016 | 0 % |
| 31 | 1e-8 | 11.6 m | ~1000 m | 0.012 | 0 % |
| 25 | 3.3e-8 | 13.3 m | ~450 m | 0.03 | 0.11 % |
| 15 | 1e-7 | 8.4 m | ~130 m | 0.065 | 3.8 % |

- A of about 3.3e-8 gives, at any wind, the height of the sea of Pierson-Moskowitz the Gerstner
  model raises (`0.209 (1.026 V)^2 / g`); more is a sea steeper than a fully developed one, as a
  sea a storm is raising is.
- A storm: wind 15-20 m/s, A 1e-7, lambda 1.3-1.6 (folds where [T] §4.6 puts breaking crests), and
  foam slower to fade. `demo/assets/raft_oceanography/raft_storm_study.scene` is that sea.
- At 31 m/s (the gale of [T] §4.5) the peak reaches the patch of 1024 m: the swell is one or two
  modes and looks regular.
- **A young sea with a fetch: `spectrum = JONSWAP`, `amplitude = 1`.** It is the sea a wind raises
  over `fetch` (Hasselmann et al. 1973), with physical heights. For example, 15 m/s over 100 km
  gives Hs 2.9 m, with a peak near 75 m. `peak_enhancement` (3.3) sharpens the peak and
  `spreading` chooses how the waves fan about the wind, each from its paper: `Cos2` (the half-plane
  cos^2 of JONSWAP), `Mitsuyasu` (1975) and `Hasselmann` (1980) cos-2s, `Donelan_Banner` sech^2,
  `Power`, `Flat`; `spread_blend` mixes `Cos2` into it and `swell` elongates the long waves (Horvath
  2015). `TMA` is the same sea in water of `depth` (Bouws et al. 1985); `TMA_1987` takes its alpha
  of the peak in that depth (Bouws et al. 1987). A fetch past the fully developed sea (about 190 km
  at 10 m/s) raises that one, as Hasselmann et al. 1973 found no data past it: the laws stay
  within their data. `Pierson_Moskowitz` is the fully developed sea itself, of no fetch.
  `Donelan` is the w^-4 sea of Donelan et al. 1985, whose alpha, gamma and sigma follow U / c_p of
  the fetch.
- **A swell from far away: `distant_share` > 0.** A second JONSWAP sea of its own wind
  (`distant_speed`, `distant_yaw`) and `distant_fetch` adds its energy, by its share of the
  amplitude, as Horvath 2015 adds two seas.
  See [spectra](ocean-spectra.md#jonswap-h-241245).

## Detail trains and caustics

`water.slang`: eight fixed trains on an 8 m lattice (`WATER_TRAIN`: turns along x and z, height 2
to 12 mm), `w = sqrt(9.81 |k|)` ([T] 31), slope `sum a k cos(k.x - w t + 1.7 i)`. Only slopes are
used: `water_surface.slang` bends the normal (two copies advected along a river's flow), and
`water_caustics.comp` refracts the sun through them onto planes 1.5, 3, 6, 12 and 24 m down. The
intensity is the inverse of the landed area (the principle of [T] §7.2.1), so the light focuses and
spreads with depth; `water_light.comp` reads between the planes around each depth. Not coupled to
the waves of physics; the lattice repeats every 8 m but the time never loops (no [T] 34-35).

## Demo ripples

`demo/shaders/ocean.slang` (`Ocean` material of the demo's ocean scene): six octaves of sines (three
for rays), frequency x1.83, weight x0.78, direction turned by the golden angle;
`phase = k.x - 1.7 sqrt(f) t`, each along its direction as [T] 26-27. Shading only (normal, crest
color and foam tint), faded by pixel footprint, the mean square slope it leaves out added to
alpha^2. An octave of slope weight w is a height of w / f, so the slope is the gradient of the
height. Against [T]: the speed constant 1.7 is not from g. (Until 30 Nov the phase was `+ w t`, the
slope was not the gradient of the height, and the variance counted twice.)

## Deform ripple and wave

`plugins/deform` kinds `Ripple` (radial `A sin(2 pi (r / length - phase))`, faded at the rim) and
`Wave` (a sine plus a 0.3 harmonic along a direction), phase `offset + speed * seconds` in cycles.
Decorative vertex motion of any mesh: no dispersion, no link to fluids.

## Ripples of bodies (iWave)

`Fluid_Waves.ripple_cell` > 0 (at least 0.05 m) on a plane or a box/outline (prism) turns on
Tessendorf's iWave ([T] §5, eq. 50-52, appendix §8), in
`plugins/physics/runtime/sim/fluid_ripples.odin`.

- **The grid.** A grid of `RIPPLE_CELLS` (64) heights stays around `ripple_follow` (or around the
  middle of the fluid). It is stepped with the world, with the damping `ripple_damping` (0.3 by
  default, as in the paper's code), by `ripple_operator`:
  - `Exact` (default): g sqrt(-laplacian) tanh(sqrt(-laplacian) D) by FFT on a grid twice as wide,
    so every wave of the grid keeps the speed of eq. 31-32 (a test holds a quarter period within
    3 %). D is the depth of a prism or of the spectrum of a plane.
  - `Appendix`: the 13 x 13 kernel of the paper's code, which misses that speed for long waves; the
    cheaper with `Float` or `Integer` (a measured tradeoff,
    [mirai-std simd](../../mirai-std/references/simd.md#results)).
- **What computes it.** `Fluid_Waves.simd` (`std/simd`,
  [mirai-std simd](../../mirai-std/references/simd.md)): `Scalar` the engine's loops; `Float`
  nvol's SIMD with the same bits; `Integer` nvol's fixed point, its own bits on every CPU, an
  approximation (a measured tradeoff). It runs the FFTs of the spectrum and of `Exact`, and the
  kernel of `Appendix`; the lab switches it ("FFT and kernel").
- **Shores.** In a prism the grid is 0 past its loop (fractional over a cell), so waves reflect off
  its shore. On a river (`Path`) it is 0 past its banks, and the current carries the heights of
  both steps before each step (semi-Lagrangian); D is the river's depth at the grid's middle.
- **What makes waves.** A body raises the water it displaces more than a step before over a ring
  outside its waterline, and obstructs a disc of half its waterline.
- **Pushed by a game.** `physics.push_ripples(requests, fluid_entity, place, radius, volume)`
  raises (or sinks) a volume over a disc, still, so its waves spread from the next step: a drop, a
  splash, a blast. A fluid without ripples, or a disc off the grid, reports a problem.
- **Felt.** `fluid_spot` adds the ripple heights and slopes to the surface. A body feels the waves
  of others at its sides, not its own, and a sleeping body wakes when the grid moves under it.
- **Drawn**, at the time of the frame (between the last two steps). The water sheet adds the
  heights and tilts its vertex normals (the Gerstner program takes those), the ocean program tilts
  its normal per pixel, and the light under the water crosses them: their slope at the crossing
  sets the Fresnel of the sun, and they focus it together with the waves of the caustic pattern.
  The light lands as the sum of both slopes sends it; the pattern (blurred by the sun and the
  finer waves) is scaled by that focus over the focus of its waves alone
  (quality setting `Water_Settings.light_unrippled`: the light crosses an unrippled surface, about
  0.6 ms of the water's light spared). The fog's shafts take the same focus from a
  texture of 128^2 over the grid, one layer a caustic depth (`fog.Sun_Pattern.local`).
- **State.** The grid is state of the world: snapshots copy it.
- **Rivers.** A river's `Fluid_Waves` gives it only ripples (its other waves report
  `physics.fluid_waves`). Its ribbon is made once, so the `Water_Surface` program tilts it per pixel
  by them (`ripple_map`, `ripple_corner`: the textures `ripples_record` writes each frame); a
  sheet's vertices take them instead.

## Demo

- `demo/assets/raft_oceanography/raft_swell.scene` is the JONSWAP sea of the raft with a
  distant swell of 10 m/s over 500 km at a quarter share, crossing it.
- The water lab is the demo's (`demo/game/water_lab.odin`,
  `demo/assets/raft_oceanography/water_lab.ui`; each `raft_oceanography` scene has one): in Play, L
  (the demo's `Action.Water_Lab`) shows a menu over the game, an entity `Water lab` whose
  `UI_Screen.entity` is the sea; one placed apart from any sea takes the first. The game writes its
  `UI_Screen` and `Hidden`, as it writes those of its other screens. It changes while playing the
  model, spectrum, spreading, blend, swell, fetch, depth, wind, choppiness and ripples (cell,
  operator) of the sea, its Atlas term and each quality setting of `Water_Settings`. A change of
  spectrum to or from Phillips sets the amplitude at its own scale (Phillips' default A, or 1). Its
  texts are the keys `water_lab.*`
  of `demo/assets/texts.strings`, in English and Spanish. Its Atlas checkbox shows
  `Water_Lab_State.atlas`; turning it on gives the scene's own strengths, or the repository's sample
  where the scene has none.
- The recipes `water_ocean`, `water_swell`, `water_storm` and `water_shallow_sea` (Create >
  Water) are seas of the model Fourier; they rise under the scene's Wind (Create > Wind):
  [testbed](oceanography.md#testbed).

## Not implemented

- The wakes and foam of floating bodies also come from the catalog plugin `fluids`
  ([water](water.md#what-physics-shows)).
- The Wallops spectrum (Liu 1985): it needs a measured energy and peak, which the wind does not
  give.
