# Ripples: iWave, waves made by bodies

Sources: [T] §5, equations 50–52, and the sample code of its appendix §8. Conventions:
[oceanography](oceanography.md#conventions). The code is `fluid_ripples.odin`.

## The grid and its step

A grid of $N = 64$ heights follows a body (`ripple_follow`). Its cell is $\Delta$ =
`ripple_cell`: at least 0.05 m, and 0 turns the grid off. It is recentred by whole cells, with
toroidal storage.

The damped time step of the appendix, with $\Delta t$ the physics tick:

$$
h^{n+1} = o\,e\left[\frac{h^n(2 - \alpha\Delta t) - h^{n-1} - g\,\Delta t^2\,v^n}
{1 + \alpha\Delta t} + s\right]
$$

- $\alpha$ = `ripple_damping`: 0.3 /s, the value of [T]'s code.
- $o\in[0,1]$ is the obstruction.
- $e = \mathrm{sat}(d_{edge}/4)$ fades the waves over the last 4 cells.
- $s$ is the source, in metres.

### The fluid's own physics

A fluid whose substance gives a surface tension, a viscosity and a density
([fluid_media](../../.agents/skills/mirai-world/references/fluid-media.md)), under the gravity of
the world:

- **Gravity:** $g = |\mathbf{g}|$ of the world (`World.gravity`), not a constant. On the Moon the
  waves swing $\sqrt{9.81/1.62}$ slower.
- **Surface tension:** the capillary term of the dispersion, $\omega^2 = g k (1 + k^2 L^2) \tanh kD$
  with $L^2 = \sigma/(\rho g)$ ([T] 33). It multiplies `Exact`'s factors and `Appendix`'s kernel,
  and raises the substeps by the stiffness at $k_{max}$.
- **Viscosity:** each wave loses $2\nu k^2$ of its amplitude a second (Lamb, *Hydrodynamics*, §348).
  The step adds the term $4\nu\,\nabla^2\,\partial h/\partial t$, explicit, by a stencil of five
  cells (0 past the edge):

  $$
  h^{n+1} \mathrel{+}= 4\nu\Delta t\Delta^{-2}\big(\textstyle\sum_{4} r - 4r\big),
  \quad r = h^n - h^{n-1}
  $$

  It needs $4\nu\Delta t/\Delta^2 \le 1/4$: the step takes $\lceil 16\nu\Delta t/\Delta^2\rceil$
  substeps or more, at most `RIPPLE_VISCOUS` (32): a liquid more viscous (pitch, molten glass)
  damps at the $\nu$ those hold, which still flattens its ripples within the step.
- **Accuracy of the viscous term:** the stencil takes $k^2$ as $2(1-\cos k\Delta)/\Delta^2$, 5 %
  under at 8 cells a wave, and converges as the cells shrink. In the grid a packet of 8 cells falls
  within 3 % of Lamb's rate (`viscosity_damps_the_ripples_as_lamb_says`).
- **Without a substance** (no surface tension, no viscosity, $g$ = 9.81) every product is the one of
  before (by 1, or absent), so the bits are those of before.
- **`ripple_damping` ($\alpha$) stays** as the losses no viscosity explains: breaking and
  contamination.
- **A Fourier sea keeps $g$ = 9.81:** its spectra (JONSWAP, TMA) are fits of seas of the Earth.

## The vertical derivative

The vertical operator ([T] 50–52) is

$$
v = \sqrt{-\nabla^2}\,\tanh\!\big(\sqrt{-\nabla^2}\,D\big)\,h .
$$

It is applied by FFT on a grid of $M = 2N = 128$, with the heights in one block and
zeros around them, so that the circular convolution does not wrap:

$$
\hat v(\mathbf k) = |\mathbf k|\tanh\big(\min(|\mathbf k|D, 20)\big)\,\hat h(\mathbf k),\qquad
\mathbf k = \frac{2\pi}{M\Delta}(\tilde\imath, \tilde\jmath) .
$$

Each wave of the grid then travels at the speed of [T] 31–32. A test checks it: the quarter
period is within 3 %.

The $13\times13$ kernel of [T]'s appendix was tried and removed: it follows [T] 31 only for waves a
few cells long, and without vector lanes it cost more than the FFT (0.68 against 0.49 ms a grid on
an i5-7400).

### Stability

$g\,\Delta t^2\,k_{max} < 4$ at the smallest cell and 15 Hz:

$$
9.81\cdot\frac1{225}\cdot\frac{\sqrt2\,\pi}{0.05}\approx3.87 .
$$

A longer step (a hitch, a world stepped coarsely) is split into
$n = \lceil \Delta t\sqrt{g\,k_{max}/4}\rceil$ substeps, so the grid stays stable at any tick; the
source rises in the first. At the ticks of a game $n = 1$.

## Sources and obstruction [E]

No source gives these.

**Waterline.** A body has volume $V_w$, submerged volume $V$ and reach $R$. The relative depth
$f$ of a sphere with the same submerged fraction, $V/V_w = f^2(3 - 2f)$ (solved by bisection),
gives the waterline:

$$
r_w = 2R\sqrt{f(1-f)},\qquad r_o = \tfrac12 r_w,\qquad
o \mathrel{*}= \mathrm{clamp}\Big(\frac{d - r_o}{\Delta} + \tfrac12, 0, 1\Big) .
$$

**Displaced water.** The water displaced in the last step is raised evenly over the $n$ cells of
the ring $r_w\le d<r_w + 4\Delta$ that fall on the grid:

$$
s = \frac{V^n - V^{n-1}}{n\Delta^2} ,
$$

so the grid gains exactly that volume.

**`push_ripples`.** It raises a volume over a disc with weights $w_{ij}$,
$\delta h = w_{ij}V/(\Delta^2\sum w)$. The raise is added to both $h^n$ and $h^{n-1}$, so the
water starts at rest.

**Prisms and rivers.**

- **Prism.** $o$ is 0 past the shore, and fractional in the edge cell.
- **River.** $o$ is 0 outside the banks.
- **Advection.** In a river, the heights of both steps are advected before the step
  (semi-Lagrangian, bilinear):

$$
h(i,j)\leftarrow h\big(i - U_x\Delta t/\Delta,\ j - U_z\Delta t/\Delta\big) .
$$

## Felt and drawn

**Felt.** The physics adds the grid's bilinear height at the queried point to the surface. It
tilts the normal by the gradient of the bilinear interpolation:

$$
\mathbf n' = \mathrm{norm}\big(n_x - h_x n_y,\ n_y,\ n_z - h_z n_y\big),\qquad
h_x = \frac{(b-a)(1-f_z) + (d-c)f_z}{\Delta} .
$$

The ocean's surface program uses the same gradient.

**Drawn.** The renderer draws $h^{n-1} + \beta(h^n - h^{n-1})$, with $\beta$ the frame's fraction
between the two steps, at the same place in the world where the physics feels it.
