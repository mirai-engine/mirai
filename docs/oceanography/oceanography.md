# Oceanography of the water plugins

The mathematics behind Mirai's water, **as the code evaluates it**. Each formula names the file
that implements it and the source it comes from; where the code departs from its source, the text
says so. Where no source gives a formula it is marked **[E]** (an engineering decision) with the
reason. A setting that trades one method for another names its default and what each side buys.

Formulas are written as `$$...$$` blocks (GitHub renders them as display math).

## Map

| File | Covers |
| --- | --- |
| [ocean-waves.md](ocean-waves.md) | Gerstner and Fourier surfaces, the height query, dispersion, the random field, choppy waves and the Jacobian, cascades, foam, spray and unseen slope |
| [ocean-spectra.md](ocean-spectra.md) | Phillips, JONSWAP, Pierson-Moskowitz, TMA, Donelan, two seas, directional spreading and swell, and how a frequency spectrum becomes the modes of a grid |
| [ocean-optics.md](ocean-optics.md) | Exact Fresnel, sun and sky entering the water, the water volume, caustics, sun shafts and the Atlas scatter term |
| [waves.md](../../.agents/skills/mirai-world/references/waves.md) | The components and settings that choose among them, and the demo |
| [water.md](../../.agents/skills/mirai-world/references/water.md) | The water plugin: what it draws and how |

## Testbed

The water plugin brings a sea to any project from **Create > Water**, a recipe each
(`plugins/water/recipes/`):

| Recipe | Sea |
| --- | --- |
| `water_ocean` | JONSWAP of the wind over 100 km, spread as [H80] |
| `water_swell` | Ocean, plus a distant sea of 10 m/s over 500 km crossing it at a quarter share |
| `water_storm` | Ocean spread as [D] and [Ba], choppier ($\lambda = 1.6$) |
| `water_shallow_sea` | TMA over 8 m ([B]) |

- **Wind.** A sea rises under the wind of its scene: place one from **Create > Wind** and set its
  speed, which is $U$ of the spectra. Without a wind the sea is still. A storm is the Storm sea
  under a strong wind (20 m/s and more).
- **Laboratory.** The demo's (`demo/game/water_lab.odin`): **L** shows it in Play over each
  `raft_oceanography` scene, every wave method and quality setting of the water, to set while
  playing, in English and Spanish
  ([waves](../../.agents/skills/mirai-world/references/waves.md#demo)).
- **Demo.** `demo/assets/raft_oceanography/` holds the raft scenes the render check measures: the
  raft on a Gerstner sea, the JONSWAP sea, the spectral sea, the swell and the storm study.
- **Test.** `the_seas_of_the_recipes_rise_as_their_papers_say` holds each recipe to its papers
  under a wind of 10 m/s.

## Engine data flow

- **One spectrum, one generator.** $\tilde h_0$ and $\omega$ of every mode come from one CPU
  procedure (`spectrum_mode`, deterministic from the seed, the cascade and (n, m)): the GPU gets
  them uploaded, the physics evaluates the same modes.
- **Physics (CPU).** Each step, after time advances (and after a snapshot is restored), the
  physics takes the inverse FFT of the modes $|n|, |m| < 36$ of every cascade on a grid of
  $N_{cpu} = 128$: every band but the last whole. A height query inverts
  $x_0 + \lambda D(x_0) = x$ by Newton with the Jacobian ([T] 45), sampling the grids bilinearly;
  [E] Newton keeps, among the iterates where the map does not fold, the one that misses least.
- **GPU, `Geometry` stage, once a frame.** `water_ocean_spectrum.comp` writes the four complex
  fields at the frame time; `water_ocean_fft.comp` transforms rows then columns in group memory;
  `water_ocean_resolve.comp` adds $\lambda$ and writes maps A, B and C of each cascade. Their
  mip chains go to dynamic RGBA16F textures and `water_ocean_foam.comp` accumulates foam.
- **Readers.** `water_sheet.comp` moves each vertex from its rest point $x_0$ to
  $x_0 + \lambda D(x_0)$, height $h(x_0)$. The surface program `Water_Ocean` reads slopes,
  Jacobian and foam at $x_0$. `water_surface_at` in the shaders inverts the map as the physics does.
- **Reach.** [E] The fields are gaussian, so the reach of the waves is
  $6\sigma\max(1, |\lambda|)$ (`spectrum_reach`), with $\sigma^2$ the sum of $|\tilde h_0|^2$ of
  the modes: exceeded with probability ~2e-9 per point.

## Decisions and measurements

- [E] **Power across cascades.** [T] 39-40 give $P_h$ per mode for one patch, so $A$ absorbs the
  area of k a mode stands for. Cascade c multiplies by $(L_0/L_c)^2$: the spectral density is
  continuous across cascades and cascade 0 is exactly [T] 40 with $A$.
- [E] **Nyquist mode.** On a grid of N the mode $n = -N/2$ has no partner, so [T] 43 cannot keep
  h real; it is zero on the GPU grid. The CPU grid keeps $|n| < 36$ of 128 and never reaches it.
- **$A$ and $\lambda$ are not of the modes.** The modes are of $A = 1$ and every field is scaled
  by $\sqrt A$ (`Ocean_Params.gain` on the GPU); the key of the modes (`spectrum_modes_of`) leaves
  out $A$, $\lambda$ and $\sigma$, so a storm rising makes no mode and measures nothing again
  (`a_storm_rises_without_making_the_sea_again`). Measuring $\sigma$ walks every mode (~8 ms):
  the world measures it when a fluid is made or its modes change, synchronously (it feeds the
  reach, hence the bounds: world state), and keeps the last measures by modes key.
- **Foam** comes from the Jacobian of the whole map, every cascade summed ([T] 45): no cascade
  alone goes under J = 0.6 even in a storm. It is kept in a grid of the world around the camera
  (1024² texels of 0.25 m): [E] $f \leftarrow f e^{-dt/\tau} + r\max(0, b - J)\,dt$, clamped to
  [0, 1] (accumulation and bias from [A]); defaults $b$ 0.4, $r$ 20/s, $\tau$ 2.5 s (`Water`).
  Measured: Phillips at 20 m/s, A 1e-8 folds only from $\lambda \approx 2.5$; the test's storm
  (15 m/s, A 1e-7, $\lambda$ 1.6) folds about 1 %.
- [E] **Level of detail.** The mesh filters each cascade to its ring cell size. The surface
  samples its map gradients with the same anisotropic filter for the slopes and second moments.
  Their [covariance](ocean-waves.md#roughness-from-the-slope-that-is-not-drawn-e) widens and
  orients the GGX lobe. The analytic waves evaluate a Gaussian per frequency.
- **Where a texel is.** Value i of an inverse transform is the field at $x = iL/N$; texture
  readers add half a texel. The audit found the GPU half a texel behind the physics (2 m on
  cascade 0), which a texel-by-texel test could not see.
- **The eye in the water.** The renderer takes the eye to be in a solid while under the top of
  its box, which reaches over the crests. `render.frame_solid_top` gives the drawn surface over the
  eye of a view, in world space; `glass_medium` takes it into the frame's origin and only for the
  pass whose camera is that eye.
- **Grids nothing asks.** A query answers from the grids at the time of the world; each step
  takes them there before the queries while a body that is not static reaches under the highest
  crest and `SPECTRUM_NEAR` (4 m) more. A sea nobody draws or touches (a server, a world not
  shown) saves 4.4 ms a step, and the answer never hangs on what asked before
  (`the_surface_of_a_sea_does_not_hang_on_what_asked_it_before`).
- **Validation.** `spectrum_valid` bounds what finite inputs come to: no mode over
  `SPECTRUM_LOUDEST` (1e8 m²), $\lambda$ up to `SPECTRUM_CHOPPIEST` (64), the quickest mode under
  `SPECTRUM_TURNS` (2¹⁴) turns a repeat, so its phase in f32 keeps 1e-3 turn. The wind-sea laws
  hold only within their data (fetch up to a fully developed sea): the spectra clamp to it.
- **Scope.** The model Fourier is for planes; a prism or a river with it is refused. One spectral
  ocean a frame; another draws flat. Wind changes make the modes again from the same gaussians,
  so the sea changes as smoothly as the wind does.

### The physics grid, measured

`bench_spectrum_fidelity` (12 m/s, 400 places, against every mode the GPU draws summed exactly;
shares of the drawn rms):

| CPU grid | height | slope | sampling alone (h, slope) | a step |
| --- | --- | --- | --- | --- |
| 64², modes up to 31 | 0.25 | 0.36 | 0.23, 0.30 | 1.4 ms |
| 64², modes under 16 | 0.50 | 0.65 | 0.10, 0.09 | 1.4 ms |
| 128², modes under 36 | 0.07 | 0.16 | 0.07, 0.10 | 6.9 ms |
| 128², modes under 36, pruned (kept) | 0.07 | 0.16 | 0.07, 0.10 | 4.4 ms |

[E] Pruned: columns of modes all zero are not transformed (columns first, then rows), gathered
four at a time. Each Fourier fluid keeps 2 MB of grids, made with the fluid (never in a step).
`the_physics_feels_the_surface_that_is_drawn`: 0.069 of the rms height off, 0.20 at worst.

### Quality settings of the light, measured

Dev editor, RX 580, 1440 × 900, 120 frames a run, two runs a setting in alternating order. Each
spares GPU time for less of the light under the water; their defaults are the physical side.

| Setting (`Water_Settings`) | Off (default) | Cost of the physical side |
| --- | --- | --- |
| `shafts_unpatterned` | shafts carry the caustic pattern ([T] §7.2.2) | 0.5 ms of `fog light` (3.2 against 2.65) |

`caustics_sharp` replaces the sun's disc with a point sun. It also retains the full 256 × 256
receiver for the detail waves. The cost depends on the receiver as well as the disc.

Deleted as comparisons that won nothing (within the noise, 0.05 ms, and physically worse): the
sun and sky let in whole, the sun by the still surface, one caustic plane, the caustics of the
detail waves under an ocean, Schlick for glass. The glass light pass compiles without the back
while no glass in sight transmits diffusely: 26 to 11 ms over a sea, the same image.

### Against the sources

What [T], the video and repository of [A] (GarrettGunnell/Water at `1673a12`) and Mirai do:

| Aspect | [T] | [A] repo | Mirai |
| --- | --- | --- | --- |
| Spectrum | Phillips 40-41 | JONSWAP × TMA | Phillips, JONSWAP held to its data, TMA (exact $\phi_K$), TMA of 1987, Pierson-Moskowitz, Donelan |
| Spreading | $|\hat k \cdot \hat w|^p$ | cos-2s + swell, blended with cos² | cos², Mitsuyasu, Hasselmann 1980, Donelan-Banner, flat, from their papers, the swell of [Ho] |
| Dispersion | 31-33, quantized 34-35 | `tanh(kD)` for S, deep water for the phase | 31-33, one dispersion, quantized |
| Patches | one | four, one k band for all (energy doubled where they overlap) | four, disjoint bands |
| Foam | J 45 | per-frame decay (frame-rate dependent) | combined J, per-second decay, world grid |
| Height query | none | one texel of cascade 0 | Newton, least miss |

Where [T] is inconsistent with itself: (44) as printed sharpens troughs, not the peaks its text
names (the engine takes the sign of Gerstner); the sign of $\Gamma$ in (60) gives no unit vector
(the engine uses `refract`); (63)'s 41.1° is 41.4° and is the critical angle, not Brewster's.

## Sources

- **[T]** J. Tessendorf, *Simulating Ocean Water*, SIGGRAPH 2004 course notes. Cited by equation
  number: [T] 40 is the Phillips spectrum.
- **[H]** K. Hasselmann et al., *Measurements of wind-wave growth and swell decay during the
  Joint North Sea Wave Project (JONSWAP)*, Dt. Hydrogr. Z. A8(12), 1973.
- **[B]** E. Bouws, H. Günther, W. Rosenthal, C. L. Vincent, *Similarity of the wind wave
  spectrum in finite depth water. Part 1*, J. Geophys. Res. 90(C1), 1985 (TMA).
- **[B2]** E. Bouws et al., *Part 2*, Dt. Hydrogr. Z. 40, 1987.
- **[L]** P. C. Liu, *Testing parametric correlations for wind waves in the Great Lakes*,
  J. Great Lakes Res. 11(4), 1985 (Wallops).
- **[D]** M. A. Donelan, J. Hamilton, W. H. Hui, *Directional spectra of wind-generated waves*,
  Phil. Trans. R. Soc. A 315, 1985.
- **[M]** H. Mitsuyasu et al., *Observations of the directional spectrum of ocean waves using a
  cloverleaf buoy*, J. Phys. Oceanogr. 5, 1975.
- **[H80]** D. E. Hasselmann, M. Dunckel, J. A. Ewing, *Directional wave spectra observed during
  JONSWAP 1973*, J. Phys. Oceanogr. 10, 1980.
- **[Ba]** M. L. Banner, *Equilibrium spectra of wind waves*, J. Phys. Oceanogr. 20, 1990.
- **[Ho]** C. J. Horvath, *Empirical directional wave spectra for computer graphics*, DigiPro 2015.
- **[A]** Acerola, *I Tried Simulating The Entire Ocean* (video), and its repository
  GarrettGunnell/Water (MIT, © 2023 Garrett Gunnell; its FFT and JONSWAP credit
  gasgiant/FFT-Ocean, MIT, © 2020 Ivan Pensionerov). Foam accumulation, cascades and the Atlas
  term come from it (`THIRD_PARTY_NOTICES.md`); its errata that the code corrects are listed
  where they apply.

## Conventions

- $\mathbf x = (x, z)$ is the horizontal plane and $y$ points up.
- $g = 9.81\ \mathrm{m/s^2}$.
- $k = |\mathbf k|$ and $\hat{\mathbf k} = \mathbf k / k$.
- $\hat{\mathbf w}$ is the direction the wind blows toward, $U$ its speed at 10 m, and $\theta$ the
  angle between $\mathbf k$ and $\hat{\mathbf w}$.
- $\mathrm{sat}(x) = \mathrm{clamp}(x, 0, 1)$.

Every field named here (`Fluid_Waves.spectrum`, `Water_Settings.caustics_sharp`, ...) is a field
of a component or a settings record that a scene or the player sets. The surface is computed once
in Odin for the physics (`plugins/physics/runtime/sim`) and again in its Slang twins for the
renderer (`plugins/water/shaders`). Tests hold the two to the same numbers.
