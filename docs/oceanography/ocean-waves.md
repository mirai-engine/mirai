# Waves: the surface, its fields and its foam

Sources and conventions: [oceanography](oceanography.md#conventions). Spectra:
[spectra](ocean-spectra.md).

## The two surfaces

`Fluid_Waves.model` chooses how the surface of a water plane is made:

- `Gerstner`: a sum of 8 waves.
- `Fourier`: a random field made by an inverse FFT.

Both give the same surface to the physics and to the renderer.

### Gerstner ([T] 26–30)

The code is in `fluid_waves.odin`. Each wave $i$ has a direction $\hat{\mathbf d}_i$, a wavelength
$\lambda_i$, an amplitude $A_i$, a phase $\varphi_i$ and a crest speed $c_i$. With
$\mathbf k_i = (2\pi/\lambda_i)\,\hat{\mathbf d}_i$ and the phase

$$
\vartheta_i(\mathbf x_0, t) = \mathbf k_i \cdot \mathbf x_0 - k_i c_i t + \varphi_i ,
$$

the water that rests at $\mathbf x_0$ is at

$$
\mathbf x = \mathbf x_0 - Q\sum_i A_i\,\hat{\mathbf d}_i \sin\vartheta_i ,\qquad
y = \sum_i A_i\cos\vartheta_i ,
$$

$$
Q = s\,\min\!\Big(1,\ \frac{0.9}{\sum_i k_i A_i}\Big),\qquad s = \texttt{steepness}\in[0,1].
$$

**[E]** $Q$ is not in [T], which has $Q = 1$. With $Q\sum k_iA_i \le 0.9 < 1$ the map
$\mathbf x_0\mapsto\mathbf x$ never folds, so the surface stays a function of $\mathbf x$.

The speed is the deep-water one ([T] 31), $c_i = \sigma\sqrt{g\lambda_i/2\pi}$, with
$\sigma$ = `speed` (1). The Jacobian and the slope are the derivatives of the above:

$$
J = I - Q\sum_i A_i k_i \cos\vartheta_i\ \hat{\mathbf d}_i\hat{\mathbf d}_i^{\mathsf T},\qquad
\nabla_{\mathbf x_0} y = -\sum_i A_i \sin\vartheta_i\,\mathbf k_i .
$$

The normal is $\mathbf n \propto \mathbf T_z\times\mathbf T_x$, with
$\mathbf T_x = (J_{xx}, \partial_x y, J_{zx})$ and $\mathbf T_z = (J_{xz}, \partial_z y, J_{zz})$.

**Phase precision.** The phase is reduced in f64 from an origin that is a multiple of 256 m near
the query, so that f32 keeps its precision far from the centre of the world.

**The wind sea with Gerstner** (`fluids.odin`). The waves the user does not give (up to 8) are
bands of the Pierson-Moskowitz spectrum ([spectra.md](ocean-spectra.md#pierson-moskowitz)). They are
spaced geometrically from $0.8\,\omega_p$ to $4\,\omega_p$:

$$
\omega_i = 0.8\,\omega_p\,r^i,\quad r = 5^{1/(N-1)},\quad
\Delta\omega_i = \omega_i\big(\sqrt r - 1/\sqrt r\big),
$$

$$
a_i = \sqrt{2\,S_{PM}(\omega_i)\,\Delta\omega_i},\qquad \lambda_i = \frac{2\pi g}{\omega_i^2} .
$$

All are rescaled so that the significant height is that of the whole spectrum, times the gain
`wind`:

$$
A_i = a_i\,\frac{H_s}{4\sqrt{\sum_j a_j^2/2}},\qquad
H_s = 4\sqrt{m_0} = 4\sqrt{\frac{\alpha}{4\beta}}\,\frac{g}{\omega_0^2} .
$$

The direction of each is the wind's plus a uniform angle in $\pm\frac{\pi}{2}\,\texttt{spread}$.
**[E]** Gerstner has no directional spectrum, so the spread is uniform.

### Height at a fixed point

Both surfaces move water horizontally. The height at a fixed point $\mathbf x$ therefore needs
the inverse of $\mathbf x_0\mapsto\mathbf x_0+\mathbf D(\mathbf x_0)$. It is found by Newton's
method with the Jacobian:

$$
\mathbf p_{n+1} = \mathbf p_n - J(\mathbf p_n)^{-1}\big(\mathbf p_n + \mathbf D(\mathbf p_n) -
\mathbf x\big),\qquad \mathbf p_0 = \mathbf x .
$$

- **Gerstner:** 3 steps, stopping early if $|\det J| \le 10^{-6}$. It returns the iterate with
  the smallest error.
- **Fourier:** up to 8 steps. It stops when $|\mathbf p+\mathbf D(\mathbf p)-\mathbf x|$ falls
  below $10^{-4}$ m, or when the map folds ($\det J\le10^{-3}$).
  - **[E]** Of the iterates where the map does not fold, it returns the one with the smallest
    error.
  - If the map already folds at $\mathbf x$, it returns the height of the water resting there.

## Dispersion ([T] 31–35)

The code is `spectrum_frequency` and `spectrum_group`:

$$
\omega^2 = g k \tanh(kD)\,(1 + k^2 L^2)
$$

with $D$ = `depth` ($D=0$ means deep water, $\tanh\to1$) and $L$ = `tension` ($L=0$ means no
surface tension). Each limit is exactly [T] 31, 32 or 33. **[E]** [T] does not give the product
of the two corrections.

Its derivative, the group speed, is what turns $E(\omega)$ into $P(\mathbf k)$:

$$
\frac{d\omega}{dk} = \frac{g}{2\omega}\Big[\tanh(kD)\,(1+3k^2L^2) +
kD\,\mathrm{sech}^2(kD)\,(1+k^2L^2)\Big].
$$

**Looping.** So that the animation repeats every $T$ = `repeat` (200 s), the frequencies are
quantised ([T] 34–35):

$$
\omega_0 = \frac{2\pi}{T},\qquad \bar\omega(k) = q\,\omega_0,\quad
q = \Big\lfloor\frac{\omega(k)}{\omega_0}\Big\rfloor\in\mathbb Z .
$$

- **[E]** The phase is evaluated as $2\pi\,\mathrm{frac}(q\,s)$, with $s = \mathrm{frac}(t/T)$
  reduced in f64 on the CPU. This way the GPU, in f32, keeps the exact phase in long sessions.
- `spectrum_valid` requires the fastest mode to make fewer than $2^{14}$ turns per period, so
  that f32 keeps $10^{-3}$ of a turn.

## The random field ([T] 36, 42–43)

The code is in `fluid_spectrum.odin`. A grid of $N\times N$ covers a patch of side $L_c$:
$\mathbf k = \frac{2\pi}{L_c}(n, m)$ with $-N/2\le n,m<N/2$.

$$
h(\mathbf x, t) = \sum_{\mathbf k}\tilde h(\mathbf k, t)\,e^{i\mathbf k\cdot\mathbf x}
\qquad\text{[T] 36}
$$

$$
\tilde h_0(\mathbf k) = \frac{\xi_r + i\,\xi_i}{\sqrt 2}\sqrt{P(\mathbf k)}
\qquad\text{[T] 42}
$$

$$
\tilde h(\mathbf k,t) = \tilde h_0(\mathbf k)\,e^{i\bar\omega t} +
\tilde h_0^*(-\mathbf k)\,e^{-i\bar\omega t}\qquad\text{[T] 43}
$$

with $\xi_r,\xi_i\sim\mathcal N(0,1)$ independent (Box–Muller).

- **Seeds.** The seed of each mode is a function of (seed, cascade, $n$, $m$) alone. So every
  machine draws the same sea, and changing the wind changes the sea continuously.
- **Variance.** Since $\tilde h(-\mathbf k) = \tilde h^*(\mathbf k)$, $h$ is real and its
  variance is

$$
\langle h^2\rangle = \sum_{\mathbf k}\big[P(\mathbf k) + P(-\mathbf k)\big] =
2\sum_{\mathbf k}P(\mathbf k) .
$$

- **Gain.** The modes are generated with $A = 1$, and each field is scaled by $\sqrt A$. So a
  storm that grows (changing $A$ and $\lambda$ every frame) neither regenerates nor re-measures
  the modes.

## Displacement, Jacobian and normal ([T] 37, 44–47)

$$
\nabla h = \sum_{\mathbf k} i\,\mathbf k\,\tilde h\,e^{i\mathbf k\cdot\mathbf x}\quad\text{[T] 37},
\qquad
\mathbf D = \sum_{\mathbf k} +i\,\hat{\mathbf k}\,\tilde h\,e^{i\mathbf k\cdot\mathbf x}
\quad\text{[T] 44, with the sign of 26}
$$

The displaced point is $(\mathbf x + \lambda\mathbf D,\ h)$, with $\lambda$ = `choppiness`
(0.8).

**Sign erratum in [T] 44.** [T] prints $-i$. For $h = A\cos(\mathbf k\cdot\mathbf x)$ that gives
$\mathbf D = +\hat{\mathbf k}A\sin$, which sharpens the troughs, not the crests the text names.
With $+i$ the crests sharpen, as Gerstner's (26) do. $\lambda<0$ gives the printed sign.

The derivatives follow from $\partial_x\to ik_x$:

$$
\widetilde{\partial_xD_x} = -\frac{k_x^2}{k}\tilde h,\quad
\widetilde{\partial_zD_z} = -\frac{k_z^2}{k}\tilde h,\quad
\widetilde{\partial_zD_x} = -\frac{k_xk_z}{k}\tilde h
$$

$$
J = J_{xx}J_{zz} - J_{xz}^2,\qquad J_{xx} = 1+\lambda\,\partial_xD_x,\quad
J_{zz} = 1+\lambda\,\partial_zD_z,\quad J_{xz} = \lambda\,\partial_zD_x\qquad\text{[T] 45}
$$

$$
J_\mp = \frac{J_{xx}+J_{zz}}2 \mp \frac12\sqrt{(J_{xx}-J_{zz})^2 + 4J_{xz}^2}
\qquad\text{[T] 47}
$$

- **Folding.** Where $J<0$ the surface folds. $J_-<0$ is where folding starts, and its
  eigenvector $\mathbf e_-$ is the direction of the fold ([T] 46–49).
- **Normal.** The normal of the displaced map is $\mathbf n\propto\mathbf T_z\times\mathbf T_x$,
  with $\mathbf T_x = (J_{xx}, \partial_xh, J_{xz})$ and
  $\mathbf T_z = (J_{xz}, \partial_zh, J_{zz})$.

## Eight real fields in four complex FFTs [E]

For real fields $a, b$, $\mathcal F^{-1}(\tilde a + i\tilde b) = a + ib$. The four transforms are

$$
P_0 = \tilde h + i\tilde D_x,\quad P_1 = \tilde D_z + i\,\widetilde{\partial_xh},\quad
P_2 = \widetilde{\partial_zh} + i\,\widetilde{\partial_xD_x},\quad
P_3 = \widetilde{\partial_zD_z} + i\,\widetilde{\partial_zD_x} .
$$

The Nyquist mode $n=-N/2$ has no partner at $+N/2$, so it is zeroed. The FFT is radix-2/4: from
`std/math/fft.odin` on the CPU. On the GPU it is radix-4 (`water_ocean_line.slang`): a group takes
a line of the four transforms of a cascade at once, with its turns in a table.

## Cascades [E]

Four patches of side $L_c$ = 1024, 173, 29.3 and 4.96 m are drawn on $256^2$ grids on the GPU.
Their ratios (about 6) are not whole numbers, so their repeats do not line up. Each cascade takes
a disjoint band of $|\mathbf k|$:

$$
b_0 = 0,\qquad b_c = B\,\frac{2\pi}{L_c}\ (c\ge1),\qquad b_C = \infty,\qquad B = 6,
$$

Cascade $c$ keeps the modes with $b_c\le k<b_{c+1}$, and the surface is the sum of the cascades.
The [A] repository uses the same band in every cascade, which doubles the energy where they
overlap.

## The physics sees the same surface

The CPU builds the surface the physics reads as follows:

- **Grids.** Per cascade, in parallel, it transforms the modes with $|n|,|m|<36$ into $128^2$
  grids and samples them bilinearly. Every band but the last fits whole. Columns of all-zero
  modes are not transformed.
- **Lens under the water.** It sums the exact modes at the frame's instant. On a cascade's
  lattice, $e^{i\mathbf k\cdot\mathbf x} = e^{in\Delta k_c x}\,e^{im\Delta k_c z}$, so tables
  per axis suffice: 568 sines and cosines per query instead of one per mode.
- **Error.** Measured against the exact sum of every mode the GPU draws, the height error is
  0.069 of the rms (0.20 at the worst point).

**Reach [E].** The fields are Gaussian, so the waves reach $6\sigma\max(1,|\lambda|)$ vertically
and horizontally:

- $\mathbf D$ has the same $\sigma$ as $h$.
- A point passes that bound with probability about $2\times10^{-9}$.
- $\sigma^2 = \sum|\tilde h_0|^2$ is measured once at $A = 1$, and then
  $\sigma = \sqrt A\,\sigma_1$.

## Foam ([T] 45; accumulation from [A])

At High and Ultra detail a world grid of $512^2$ texels of 0.25 m (128 m) surrounds the camera.
World texel $w$ is stored at $w \bmod 512$. $J$ is the Jacobian of the full map (all cascades
summed) at the texel's resting point (`water_ocean_foam.comp.slang`):

$$
F \leftarrow \mathrm{sat}\Big(F\,e^{-\Delta t/\tau} + r\,\max(b - J, 0)\,\Delta t\Big),\qquad
\Delta t = \mathrm{clamp}(t - t_{prev}, 0, 0.1)\ \mathrm s
$$

with $b$ = `foam_bias` (0.4), $r$ = `foam_rate` (20 /s) and $\tau$ = `foam_decay` (2.5 s).
**[E]** [A] decays per frame, which depends on the frame rate. Here the decay is per second.

Each pixel (`water_ocean_surface.slang`) shows

$$
F_{px} = \max\Big(\mathrm{sat}\big(r\tau\max(b - J_{px}, 0)\big),\
\eta\,\mathrm{sat}\frac{F_{grid}}{\max(J_{px}, 0.25)}\Big) .
$$

- **First term.** The steady state of the equation with the pixel's own Jacobian, which gives
  sharp crests. Low and Medium detail use this term alone.
- **Second term [E].** The foam the grid kept, spread by $1/J$. A layer of foam keeps its amount
  while the surface under it stretches or shrinks, and $J$ is that change of area.
- $\eta$ fades the grid over its last 64 texels.

## Spray ([T] 46–47; threshold [E])

From the eigenvalues of $J = \begin{pmatrix}a & b\\ b & d\end{pmatrix}$ ([T] 47):

$$
J_- = \frac{a+d}2 - \sqrt{\frac{(a-d)^2}4 + b^2}
$$

$\mathbf e_-$ is its normalised eigenvector, with the sign that gives
$\mathbf e_-\cdot\hat{\mathbf w}\ge0$.

- **Probes.** Every 3 ticks, 64 points are probed on a sunflower of 30 m around the camera,
  $r_i = 30\sqrt{(i+\frac12)/64}$ m.
- **Emission.** Where $\det J < b$, the `spray` channel emits
  $\lfloor\mathrm{clamp}(24\,(b-J), 12, 60)\rfloor$ drops with velocity
  $(1.5\,e_x + 0.25\,w_x,\ 1.5,\ 1.5\,e_z + 0.25\,w_z)$ m/s.
- **Threshold.** It is the foam's. The paper's rule, $J<0$, proved too rare to be seen.

## Roughness from the slope that is not drawn [E]

At grazing incidence a pixel can cover several wavelengths in one direction and only part of
one in the other. Both screen derivatives therefore enter the surface filter.

For the Fourier surface, $s=(s_x,s_z)$ is the slope of one cascade. Map B stores its first
moments and map C stores $s_x^2,s_z^2,s_x s_z$. They use identical mip levels and sample
gradients. As in LEAN mapping, the covariance of the slopes inside the footprint is

$$
C=\sum_c w_c\left(E_c[ss^T]-E_c[s]E_c[s]^T\right).
$$

For each cascade, $w_c$ is a smoothstep from 0.5 to 2 texels along the longer pixel axis.
Below one texel, bilinear interpolation of squared slopes measures the spacing between
samples. Its variance drops to zero on the grid and imprints a checker on the sun's glint.
The mean slopes tilt the normal. Clamp negative diagonal entries from half-float rounding to
zero and $|C_{xz}|$ to $\sqrt{C_{xx} C_{zz}}$. The major eigenvector orients the GGX lobe.
Its mean squared width is $\alpha^2+\mathrm{tr}(C)$, with $\alpha$ the material roughness
squared. The two principal widths also give the material anisotropy. The conversion to GGX
is an approximation. See Jonathan Dupuy's
[linear
representation](https://github.com/jdupuy/dj_brdf/blob/94cb16a43b16c056e81947be9687eef79ec511a3/dj_brdf.h#L1979)
for the moments.

The 17 analytic waves distribute a total RMS slope of 0.048 over four bands, with a separate
heading in each direction interval. For one wave of amplitude $a$ with wave vector
$\mathbf k$ in radians per metre, project each pixel derivative into cycles per pixel,
$u_i=\mathbf k\cdot\partial_i x/(2\pi)$. A Gaussian with the variance of a unit pixel
multiplies its slope by $\exp(-2\pi^2(u_x^2+u_y^2)/12)$. A smooth taper from 1 at
$\max(|u_x|,|u_y|)=1/4$ to 0 at $1/2$ suppresses aliasing above Nyquist on either axis.
With $G$ the product of the two weights, add $(1-G^2)a^2\mathbf k\mathbf k^T/2$ to $C$.
This retains waves across the short axis of the footprint. The
[Proland ocean
demo](https://github.com/davidljung/proland/blob/34676f2047d731dc565197516df8ccc3566f8065/demo/shaders/ocean/variancesShader.glsl#L58)
tabulates a Gaussian per mode with residual $(1-G)^2$. Here the retained and missing powers sum to
one. The two orientations of the detail tile blend with normalized amplitude weights.

For each cascade, the mesh picks the mip level whose texel is as wide as its cell,
$\ell_c = \log_2(c\cdot256/L_c)$. The mips are $2\times2$ averages, read trilinearly.

## The decorative waves of the `ocean` demo

The code is `demo/shaders/ocean.slang`. It is a material with no physics: six octaves of sines
(three in ray tracing), each turned by the golden angle. Octave $i$ has frequency
$f_i = 1.83^i$ and slope weight $w_i = 0.78^i$:

$$
\phi_i = f_i\,\mathbf d_i\cdot\mathbf x - 1.7\sqrt{f_i}\,t,\qquad
h = \frac{\sum_i v_i\frac{w_i}{f_i}\sin\phi_i}{\sum w_i},\qquad
\nabla h = \frac{\sum_i v_i w_i\,\mathbf d_i\cos\phi_i}{\sum w_i}
$$

$v_i$ is the footprint fade. The roughness adds the mean square slope that is lost:

$$
\alpha'^2 = \alpha^2 + s^2\sum_i \tfrac12 w_i^2(1 - v_i^2)\Big/\Big(\sum w\Big)^2 .
$$

The 1.7 does not come from $g$.
