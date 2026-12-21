# Optics: light at and under the surface

Sources: [T] §6–7. Conventions: [oceanography](oceanography.md#conventions). The settings of this
page are fields of `Water_Settings` unless they say otherwise. The demo's Oceanography Laboratory
shows each one.

## Exact Fresnel ([T] 61–62)

The code is `fresnel.slang`. With $\mu_i = \cos\theta_i$ and $\eta = n_2/n_1$:

$$
\sin^2\theta_t = \frac{1 - \mu_i^2}{\eta^2},\qquad \mu_t = \sqrt{1 - \sin^2\theta_t},
$$

$$
r_s = \frac{\mu_i - \eta\mu_t}{\mu_i + \eta\mu_t},\qquad
r_p = \frac{\eta\mu_i - \mu_t}{\eta\mu_i + \mu_t},\qquad R = \tfrac12(r_s^2 + r_p^2)
$$

- **Total reflection.** $R = 1$ if $\sin^2\theta_t\ge1$. Seen from below, this is Snell's window
  of $48.6°$ for $n = 1.333$.
- **Transmission.** $T = 1 - R$ ([T] 61).
- **Water at normal incidence.** The two built-in water surfaces use the same index for
  reflection and refraction. For water in air, $F_0=((1.333-1)/(1.333+1))^2$ is about 0.0204.
- **Schlick.** $F = F_0 + (F_{90} - F_0)(1 - \cos\theta)^5$ is what opaque surfaces reflect by,
  and the split-sum table of every lobe is built with it.

**Glass seen from outside** (the water's surface from above).

- **Index.** It is the one that $F_0$ comes from, the specular factor ($F_{90}$) divided out:

$$
\eta = \frac{1 + \sqrt{F_0/F_{90}}}{1 - \sqrt{F_0/F_{90}}} .
$$

- **Base reflectance.** $F_c(\mu) = F_{0,c}\,R(\mu,\eta)\big/\big(\frac{\eta-1}{\eta+1}\big)^2$.
- **Environment lobe.** $E = F(\mu_v)\,(x_{dfg} + y_{dfg})\,e$, which is exact as the lobe tends
  to a mirror; a rough lobe reflects by its facets, whose mean the split sum
  $F_0 x_{dfg} + F_{90} y_{dfg}$ holds, so $E$ goes over to it by a perceptual roughness of 0.5.
- **Transmission.** $\tau(1 - E)$. The diffuse transmission of the layers takes the same $E$.

**From inside.** $R(\mu, 1/n)$ is exact, with the material's index (the one that refracts it).

## Sun and sky entering the water

**Sun.** The refracted sun is $\mathbf t = \mathrm{refract}(-\mathbf s, \mathbf n, 1/n)$.

- **Crossing.** From a point under the water, the path climbs along $-\mathbf t$ to where it
  crosses the surface. The crossing is found by Newton's method on the displaced surface
  ([waves.md](ocean-waves.md#height-at-a-fixed-point)).
- **Slope bound [E].** The slope of the path is bounded by $\max(u_y, 0.2)$.
- **Transmission.** At the crossing,

$$
T_\odot = 1 - R(\mathbf s\cdot\mathbf n', n) ,
$$

where $\mathbf n'$ is the normal of the surface at the crossing, tilted by the ripples; a sun at or
under the horizon lets nothing in.

**Sky.** Diffuse sky light enters through the hemispherical transmittance:

$$
T_d = 2\int_0^1\big(1 - R(\mu, n)\big)\,\mu\,d\mu \approx
\frac2{16}\sum_{i=0}^{15}\big(1 - R(\mu_i, n)\big)\mu_i,\qquad \mu_i = \frac{i + 0.5}{16}
$$

- **Value.** 0.9333 for water, within $3\times10^{-4}$ of the integral.

## The water volume ([T] §7.1)

**Extinction.** $c_\lambda = -\ln\max(A_\lambda, 10^{-4})/d_A$, from `attenuation_color` and
`attenuation_distance`. A beam is attenuated by $e^{-c_\lambda s}$, where $s = z/\max(u_y, 0.2)$
is the path from the surface.

**Diffuse light.** It falls off as $e^{-c_\lambda (K/c) z}$. **[E]** $K$ is that of diffuse light
near the surface:

$$
\frac Kc = \frac{1 - \bar\sigma(1 + g)/2}{\bar\mu_d},\qquad g = 0.6,\quad \bar\mu_d = 0.8,
$$

with $\bar\sigma$ the mean albedo. [T] gives $a < K < c$, for the asymptotic $K$ of deep water.

**Scattering.** In the water's fog, $b_\lambda = \sigma_\lambda c_\lambda$, per channel
([T] §7.1). The phase function is Henyey-Greenstein with $g = 0.6$.

**Light at a submerged surface.** Before the path back to the eye,

$$
L = T_\odot (L_\odot\,e^{-c s}\,C + L_{scat})
  + \sum_i L_i\,e^{-\tau_i} + L_{indirect} + L_{emission}.
$$

$C$ is the caustic factor. Each local light $i$ has its own RGB optical depth
$\tau_i=\sum_j c_j s_{ij}$. At each point only the highest priority medium contributes.
A dry room contributes zero optical depth. A plane uses its mean level for secondary
rays to keep cached probe hits stable. The direct sunlight follows the waves.

The probe update applies absorption to both hits and sky rays. Each segment through a
portal uses its own space. The sky estimate where no probe is available uses the local
medium. The path back to the eye attenuates emission and reflected light alike. A probe
below the surface receives attenuated skylight. A smooth reflection on the air side
uses the sky visibility of the probes and the radiance of the sky in the reflected direction.

## Caustics ([T] §7.2.1)

$I\cdot A$ is constant along a beam. `water_photons.comp.slang` projects the light.
`water_caustics.comp.slang` integrates it over the solar disc.

**Landing points.** The sun is refracted through the surface: cascade 2 of the ocean, or the
detail waves. It lands on planes at $d\in\{1.5, 3, 6, 12, 24\}$ m:

$$
\mathbf L(\mathbf x) = \mathbf x + \mathbf t_{xz}\,\frac{d}{\max(-t_y, 0.2)} .
$$

**Intensity.** Each of the $256^2$ surface samples sends an equal share of the incident light.
The lookup point is the crossing of a flat refracted ray, so the stored offset subtracts the
flat ray's displacement. Each landing splits 32768 integer units among the four surrounding
texels by bilinear weight. The shares sum exactly, including across the seam of the repeat.
Folded beams add at the same receiver. For a receiver of side $N$ texels, its irradiance is

$$
I = \frac{N^2}{256^2}\frac{\sum_i w_i}{32768}.
$$

The 8 m detail repeat uses $N=64$, or 16 surface samples per receiver texel on a flat sheet.
The larger ocean repeat and the point sun use $N=256$.

**Blur.** $I$ is averaged over the sun's disc. Under the ocean, it is also averaged over the
spreading of the cascades finer than the pattern. The two add in quadrature, with
$w = d/|t_y|$ and $S$ their mean square slope:

$$
r = \sqrt{r_\odot^2 + r_f^2},\qquad r_\odot = w\tan(\theta_\odot/n),\qquad
r_f = 2w\Big(1 - \frac1n\Big)\sqrt{S/2}
$$

- **Samples.** Average 13 bilinear readings even for a disc narrower than a texel. A point sun
  (`caustics_sharp`) takes one reading. The stored intensity is capped at 6 after this average.
- **Between planes.** The pattern is interpolated in $\log_2$ of the depth. Above 1.5 m it is
  interpolated linearly from 1.
- **Applied.** As $L_\odot[1 + (P\,F_{rip} - 1)\kappa]$, with $\kappa$ = `Water.caustics`.

**Breaking the repeats [E].** Under an ocean, the pattern is one repeat of cascade 2, read where
that cascade is drawn. Under the detail waves, it repeats with their small patch, so a second
reading of it is taken turned by the angle of a 3-4-5 triangle,

$$
\mathbf u' = \begin{pmatrix}0.6 & -0.8\\ 0.8 & 0.6\end{pmatrix}\mathbf u ,
$$

whose grid meets the first every 5 repeats.

- **Choosing between readings.** In patches of period $p$ = 280 m, a smooth choice
  $c(\mathbf x)$ picks one reading or the other:

$$
c = \mathrm{smoothstep}\big(-0.6, 0.6,\ \sin(2\pi(21q_x + 9q_z)) +
\sin(2\pi(-8q_x + 20q_z))\big),\qquad \mathbf q = \mathbf x/p .
$$

- **Shared code.** Everything the sun lights under the water takes it from the same function
  (`sun_through` in `shaders/include/sun_through.slang`).

**Focus of the ripples [E].** $F_{rip} = A_{waves}/A_{both}$ is the ratio of the landing areas of
a half-cell patch: with the slopes of the waves alone, and with the waves plus the ripples.

- **Computed** by finite differences, and capped at 6.
- **To first order** it is $1/\det(I - (1 - 1/n)\,w\,\mathbf H)$, with $\mathbf H$ the Hessian of
  the ripples.
- **Switch.** `light_unrippled`.

## Sun shafts ([T] §7.2.2)

Each grid cell weights the scattering of the water by the fraction of its central ray
inside that volume, excluding the union of higher-priority dry rooms. The same ray intervals
give the optical depth of the column. The lighting samples can move within the cell without
switching a whole slice of water on or off.

The fog's beams scatter, per metre and per colour $\lambda$,

$$
b_\lambda\,E_\odot\,V\,e^{-c_\lambda\ell}\,\big(1 - R(s_y, n)\big)
\,\big(1 + (P\,F_{rip} - 1)\kappa\big)
\;\frac14\frac{1 - g^2}{(1 + g^2 - 2g\cos\psi)^{3/2}},
$$

$$
\ell = \frac{y_s - y}{u_y},\qquad \mathbf u = -\mathrm{refract}(-\mathbf s, \hat y, 1/n) .
$$

- **Terms.** $V$ is the sun's visibility, $y_s$ the still surface, and $\mathbf u$ the refracted
  sun (Snell, [T] 56–60).
- **Pattern.** $P$ is the caustic pattern where the sun crossed, at its depth. It is read the
  way the floor reads it: both readings and the same strength $\kappa$.
- **Diffuse light.** The light falling from above is attenuated by $e^{-c_\lambda (K/c)\,z}$, as
  on the floor.
- **Phase.** The Henyey-Greenstein phase uses the refracted sun,
  $\cos\psi = \mathbf e\cdot\mathbf u$.

Known approximations:

- the $1 - R$ is that of the still surface; the pattern already focuses and spreads by the real
  one;
- the shadows are those of the unrefracted sun's maps.

Quality setting: `shafts_unpatterned` sets $P = 1$, sparing about 0.5 ms of the fog's light (3.2
against 2.65 ms on an RX 580).

## The Atlas scatter term ([A], chapter 6 of the video)

This term is **off by default**. With $\mathbf h$ the half vector, $\Lambda$ the Smith-Beckmann
masking (the rational fit of Walter 2007) and $E = \pi c_\odot$:

$$
k_1 = \kappa_1 H\,\mathrm{sat}(\mathbf l\cdot{-\mathbf v})^4\big(\tfrac12 -
\tfrac12\mathbf l\cdot\mathbf n\big)^3,\quad
k_2 = \kappa_2\,\mathrm{sat}(\mathbf v\cdot\mathbf n)^2,
\quad k_3 = \kappa_3\,\mathrm{sat}(\mathbf n\cdot\mathbf l),\quad k_4 = \kappa_4
$$

$$
L = \big(1 - R(\mathbf v\cdot\mathbf n, n)\big)\Big[\frac{(k_1 + k_2)\,\mathbf C E}{1 + \Lambda}
+ k_3\,\mathbf C E + k_4\,\mathbf C_b E\Big]
$$

- **$H$.** $H = \max(h, 0)$ is the height of the wave.
- **Fresnel.** [A] uses its own Schlick where this uses the exact $R$.
- **Why off.** The term counts twice the light the volume already scatters. So $\kappa = 0$ by
  default (`Water.atlas`), and the laboratory's checkbox turns it on with the scene's own
  strengths.
