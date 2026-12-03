# Spectra: how much energy each wave carries

Sources and conventions: [oceanography](oceanography.md#conventions). The random field the
spectrum feeds: [waves](ocean-waves.md#the-random-field-t-36-4243).

The code is `fluid_spectrum.odin`. `Fluid_Waves.spectrum` chooses $P$: `Phillips`, `JONSWAP`,
`TMA`, `TMA_1987`, `Pierson_Moskowitz` or `Donelan`.

## Phillips ([T] 40–41)

$$
P(\mathbf k) = A\,\frac{e^{-1/(k L_w)^2}}{k^4}\,\big|\hat{\mathbf k}\cdot\hat{\mathbf w}\big|^{p}
\,e^{-k^2\ell^2}\,\Big(\frac{L_0}{L_c}\Big)^2,\qquad L_w = \frac{U^2}{g}
$$

- **Alignment.** $p$ = `align`. [T] 40 uses 2, and [T] §4.5 uses 6.
- **Cutoff.** $\ell$ = `cutoff` (0.02 m). **[E]** [T] uses 1 m for a single 1000 m patch, which
  would erase the fine cascades.
- **Cascade factor [E].** Each mode of cascade $c$ stands for an area of $\mathbf k$ that is
  $(L_0/L_c)^2$ times that of a mode of cascade 0. The factor $(L_0/L_c)^2$ keeps the spectral
  density continuous across cascades, and makes cascade 0 exactly [T] 40.

## From a frequency spectrum to the modes of a grid

This derivation is our own; no source here gives it. The wind spectra give a frequency spectrum
$E(\omega)$ and a directional spreading $D(\theta)$ with $\int D\,d\theta = 1$. With
$d^2k = k\,dk\,d\theta$, the density in wavenumber is

$$
F(\mathbf k) = E\big(\omega(k)\big)\,D(\theta)\,\frac{d\omega}{dk}\,\frac1k,\qquad
\int F\,d^2k = \int E\,d\omega = m_0 .
$$

Each mode of a cascade of side $L_c$ stands for $\Delta k_c^2 = (2\pi/L_c)^2$, and
$\langle h^2\rangle = 2\sum P$ ([waves.md](ocean-waves.md#the-random-field-t-36-4243)). So
$\langle h^2\rangle = m_0$ requires

$$
P(\mathbf k) = \tfrac12\,F(\mathbf k)\,\Delta k_c^2\;e^{-k^2\ell^2}\;A .
$$

- **Gain.** With $A=1$ the sea is the physical one: $H_s = 4\sqrt{m_0}$.
- **Test.** A test measures $\sigma^2$ of the modes against $\int E\,d\omega$, within 5 %.
- **Erratum of [A].** The repository stores $\sqrt{2S|d\omega/dk|/k\,\Delta k^2}$ per component,
  which is 8 times the variance.

## JONSWAP ([H] 2.4.1–2.4.5)

$$
E(\omega) = \alpha g^2\omega^{-5}\exp\!\Big[-\tfrac54\Big(\frac{\omega_p}{\omega}\Big)^4\Big]
\,\gamma^{\,r},\qquad
r = \exp\!\Big[-\frac{(\omega-\omega_p)^2}{2\sigma^2\omega_p^2}\Big]
$$

$$
\tilde x = \frac{gF}{U^2},\qquad \alpha = 0.076\,\tilde x^{-0.22},\qquad
\omega_p = 2\pi\cdot3.5\,\frac gU\,\tilde x^{-0.33},\qquad
\sigma = \begin{cases}0.07 & \omega\le\omega_p\\0.09 & \omega>\omega_p\end{cases}
$$

with $\gamma$ = `peak_enhancement` (3.3) and $F$ = `fetch` (100 km).

**Where the data stop.** [H] could not follow the passage from a fetch-limited sea to a fully
developed one, whose limit is Pierson-Moskowitz. The peak of Pierson-Moskowitz,
$(4\beta/5)^{1/4}g/U_{19.5}$, meets that of [H] 2.4.3 at

$$
\tilde x_{dev} = \Big(\frac{2\pi\cdot3.5\cdot1.026}{(0.8\,\beta)^{1/4}}\Big)^{1/0.33}
\approx 1.88\times10^4 ,
$$

which is about 190 km at 10 m/s.

- **Clamp.** The code uses $\tilde x\leftarrow\min(\tilde x,\tilde x_{dev})$: the laws are fits,
  and are not carried past their data.

## Pierson-Moskowitz

Sources: [Ho] 18 and [H] 2.4.2.

$$
E(\omega) = \alpha g^2\omega^{-5}\exp\!\Big[-\beta\Big(\frac{\omega_0}{\omega}\Big)^4\Big],\qquad
\alpha = 8.1\times10^{-3},\quad \beta = 0.74,\quad \omega_0 = \frac{g}{U_{19.5}},\quad
U_{19.5} = 1.026\,U_{10}
$$

It has no fetch. The peak is at $\omega_p = (4\beta/5)^{1/4}\omega_0$, and

$$
m_0 = \frac{\alpha g^2}{4\beta\omega_0^4} ,
$$

which a test checks.

## TMA, finite depth ([B] 7, 10)

$$
E_{TMA}(\omega) = E_{JONSWAP}(\omega)\,\phi_K(\omega, D),\qquad
\phi_K = \frac{\big[k^{-3}\,dk/d\omega\big]_{D}}{\big[k^{-3}\,dk/d\omega\big]_{\infty}} =
\frac{k^{-3}\big(d\omega/dk\big)^{-1}}{2g^2\omega_g^{-5}}
$$

- **Evaluation.** $\phi_K$ is evaluated exactly with the gravity dispersion at the depth:

$$
\omega_g^2 = gk\tanh(kD),\qquad
\frac{d\omega_g}{dk} = \frac{g}{2\omega_g}\big[\tanh kD + kD\,\mathrm{sech}^2kD\big] .
$$

- **Kitaigorodskii.** [A] uses the piecewise approximation of Kitaigorodskii, taken from [Ho].
  It is within 0.02 of this.
- **Parameters.** $\alpha$ and $\omega_p$ are those of [H].
- **Depth.** TMA requires $D>0$.

### TMA of 1987 ([B2] 7, 10, table 3, all data)

$\alpha$ grows with the wavenumber of the peak at the depth:

$$
\alpha = 0.86\times10^{-2}\Big(\frac{\kappa}{10^{0.090}}\Big)^{0.49},\qquad
\kappa = \frac{k_m U^2}{g},\qquad \omega_p^2 = g k_m\tanh(k_m D)
$$

- **Solving for $k_m$.** It comes from Newton's method starting at $\omega_p^2/g$, to
  $|\Delta k|\le10^{-15}k$.
- **What [B2] leaves.** It gives no fetch law for the peak, so the one of [H] stays.
- **Parameters.** [B2] finds no dependence of $\gamma$ on $\kappa$ (51 % scatter), so $\gamma$,
  $\sigma_a$ and $\sigma_b$ stay 3.3, 0.07 and 0.09.

## Donelan ([D] 5.1–5.5)

$$
E(\omega) = \alpha g^2\omega^{-4}\omega_p^{-1}\exp\!\Big[-\Big(\frac{\omega_p}{\omega}\Big)^4\Big]
\gamma^{\,\Gamma},\qquad
\Gamma = \exp\!\Big[-\frac{(\omega-\omega_p)^2}{2\sigma^2\omega_p^2}\Big]
$$

Everything is a function of the inverse wave age $u = U/c_p$, with $c_p = g/\omega_p$ (deep
water, as in their lake):

$$
u = 11.6\,\tilde x^{-0.23}\ \text{(5.5)},\qquad \alpha = 0.006\,u^{0.55}\ \text{(5.2)},
$$

$$
\gamma = \begin{cases}1.7 & u<1\\ 1.7 + 6.0\log_{10}u & u\ge1\end{cases}\ \text{(5.3)},\qquad
\sigma = 0.08\,\big[1+4u^{-3}\big]\ \text{(5.4)} .
$$

- **Range.** $u$ is kept in $[0.83, 5]$, the range of their fits.
  0.83 is their fully developed sea, at $\tilde x\approx9.6\times10^4$.
- **Tail.** The tail is $\omega^{-4}$, not $\omega^{-5}$.
- **Test.** The modes keep the $m_0$ of (5.1) within 5 %.
- **Energy law.** (5.1) differs from their own energy law
  $\tilde\varepsilon = 0.00274\,u^{-3.3}$ (5.7) by 5.1 %; the paper says 4 %.

## Two seas ([Ho] §6.1, [A])

`distant_*` adds a second wind sea with its own wind, fetch and swell, weighted by
$s_d$ = `distant_share`:

$$
P = A\,\big(P_{sea} + s_d\,P_{distant}\big) .
$$

The energies add, and a test checks that they do.

## Wallops ([L])

Not implemented. The Wallops model takes the measured total energy, peak frequency and depth as
its inputs. None of them is driven by the wind and fetch that Mirai's sea is given. [L] also
finds its agreement only "fair" in deeper water.

## Directional spreading

The code is `spreading_shape` and `spreading_at`, and `Fluid_Waves.spreading` chooses
$D(\theta)$. Every shape integrates to 1 over $(-\pi,\pi]$. $\rho = \omega/\omega_p$.

| `spreading` | $D(\theta)$ | Source |
| --- | --- | --- |
| `Cos2` | $\frac2\pi\cos^2\theta$ if $\lvert\theta\rvert\le\pi/2$, else 0 | [H] §2.5, [Ho] 32 |
| `Mitsuyasu` | $Q(s)\lvert\cos\frac\theta2\rvert^{2s}$, $s = s_m\rho^{5}$ ($\rho\le1$), $s_m\rho^{-2.5}$ ($\rho>1$), $s_m = 11.5\,(\omega_pU/g)^{-2.5}$ | [M] 22, 28–30 |
| `Hasselmann` | $Q(s)\lvert\cos\frac\theta2\rvert^{2s}$, $s = 6.97\rho^{4.06}$ ($\rho\le1.05$), $9.77\rho^{\mu}$, $\mu = -2.33-1.45\,(U/c_m-1.17)$ | [H80] 4.6–4.7 |
| `Donelan_Banner` | $\frac{\beta}{2\tanh\beta\pi}\mathrm{sech}^2(\beta\theta)$ | [D] 9.2, [Ba] 2.9b, 3.1 |
| `Power` | $Q(p/2)\lvert\cos\theta\rvert^{p}$ ($p$ = `align`) | [T] 40 |
| `Flat` | $1/2\pi$ | [Ho] 39 |

The cos-2s is normalised exactly ([M] 28, through the duplication formula), and evaluated with
$\ln\Gamma$:

$$
Q(s) = \frac{2^{2s-1}\Gamma(s+1)^2}{\pi\,\Gamma(2s+1)} =
\frac{\Gamma(s+1)}{2\sqrt\pi\,\Gamma(s+\frac12)}
$$

**`Hasselmann`.** $c_m = g/\omega_p$, and the fit holds for $U\ge c_m$. Below it, $U/c_m = 1$ is
used.

**`Donelan_Banner`.**

$$
\beta = \begin{cases}1.24 & \rho<0.56\\ 2.61\,\rho^{1.3} & 0.56\le\rho<0.95\\
2.28\,\rho^{-1.3} & 0.95\le\rho<1.6\\
10^{-0.4+0.8393\exp[-0.567\ln(k/k_p)]} & \rho\ge1.6\end{cases}
$$

The last branch ([Ba]) is in wavenumber. $k_p$ is that of the gravity waves of $\omega_p$ at the
depth (Newton's method, as in TMA), not $\rho^2$, which holds only in deep water.

**Blend** ([Ho] 40): $D = \tau\,D_{\cos^2} + (1-\tau)\,D_{chosen}$, with $\tau$ = `spread_blend`.

### Swell ([Ho] 42–45)

$\xi$ = `swell` $\in[0,1]$ multiplies by a cos-2s that lengthens the long waves:

$$
D_{final}(\theta) = \frac{D(\theta)\,\lvert\cos\frac\theta2\rvert^{2s_\xi}}
{\int_{-\pi}^{\pi}D(\theta')\lvert\cos\frac{\theta'}2\rvert^{2s_\xi}d\theta'},\qquad
s_\xi = 16\tanh\!\Big(\frac{\omega_p}{\omega}\Big)\xi^2 .
$$

**Normalisation.**

- **On `Mitsuyasu` or `Hasselmann` alone,** the powers add ($s\leftarrow s+s_\xi$), and the
  normalisation $Q$ stays in closed form ([Ho] 44).
- **On any other spreading,** the denominator is integrated over 128 midpoints of the circle.

**Shared per ring.** That integral depends only on $|\mathbf k|$, so the modes of one ring
$n^2+m^2$ of a cascade share it (`Spectrum_Sums`).

- The output is bit-identical, and a test checks it.
- Everything else in a mode except $D(\theta)$ also depends only on $|\mathbf k|$: $E(\omega)$,
  $d\omega/dk$, the cutoff, and the spreading's parameters with their $\ln\Gamma$.
- Each ring keeps it (`Spectrum_Ring`), and
  $P(\mathbf k) = \mathrm{radial}(|\mathbf k|)\,D(\theta)$.

### Errata of [A] corrected here

- It evaluates $\frac2\pi\cos^2$ over the whole circle, so it integrates to 2.
- It mixes the coefficients of [H80] with the exponents of [M].
- Its swell uses $\tanh(\omega/\omega_p)$ instead of $\tanh(\omega_p/\omega)$, which lengthened
  the short waves.
- Its Donelan-Banner uses $2.61\rho^{1.3}$ below 0.56 as well.
