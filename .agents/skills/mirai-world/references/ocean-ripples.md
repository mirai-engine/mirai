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

## The vertical derivative

The vertical operator ([T] 50–52) is

$$
v = \sqrt{-\nabla^2}\,\tanh\!\big(\sqrt{-\nabla^2}\,D\big)\,h .
$$

`ripple_operator` chooses how it is applied.

### `Exact` (default)

By FFT on a grid of $M = 2N = 128$, with the heights in one block and zeros around them, so that
the circular convolution does not wrap:

$$
\hat v(\mathbf k) = |\mathbf k|\tanh\big(\min(|\mathbf k|D, 20)\big)\,\hat h(\mathbf k),\qquad
\mathbf k = \frac{2\pi}{M\Delta}(\tilde\imath, \tilde\jmath) .
$$

Each wave of the grid then travels at the speed of [T] 31–32. A test checks it: the quarter
period is within 3 %.

### `Appendix`

The $13\times13$ kernel of the appendix, in cells:

$$
G(r) = \frac{\sum_{n=0}^{999}k_n^2e^{-k_n^2}J_0(k_nr)\tanh(k_nD/\Delta)}
{\sum_{n=0}^{999}k_n^2e^{-k_n^2}},\qquad k_n = 0.01\,n,\qquad v = \frac1\Delta\,G * h .
$$

- **Normalisation.** $G(0) = 1$ in deep water. With depth it is smaller, because the appendix
  normalises by the deep-water sum.
- **$J_0$.** It comes from the midpoint rule on its integral, with 256 steps.
- **Accuracy.** It follows [T] 31 only for waves a few cells long.

### Which to choose

The two are a tradeoff, a choice of `Fluid_Waves.ripple_operator`:

- **`Exact`** (the default) is the more accurate: every wave of the grid at the speed of [T] 31.
- **`Appendix`** is cheaper with SIMD, a regular kernel for vector lanes. It holds only for waves a
  few cells long.

The `bench_waves` grid alone (i5-7400), in ms:

| Grid | Exact | Appendix |
|---|---|---|
| deep, scalar | 0.49 | 0.68 |
| TMA 20 m, scalar (factors cached by depth) | 0.48 | 0.67 |
| nvol f32 (before the cache) | 0.35 | 0.13 |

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
