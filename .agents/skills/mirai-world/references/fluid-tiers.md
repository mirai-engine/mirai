# Fluid tiers: what each mass of fluid costs and which to choose

A `Fluid` moves by one of several models, from a mass on a spring to a grid of the Euler
equations. They differ in realism and in cost by four orders of magnitude, so the choice goes by
the mass of fluid and how near the player looks at it. The models are in
[physics](../../mirai-physics/references/physics.md) (sloshing, shallow water, volume of fluid,
waves), the drawing in [water](water.md), the media in [fluid media](fluid-media.md).

## Measured

i5-7400 (4 cores), RX 580, an idle machine, release builds (2026-12-07). CPU: the physics benches
(`mirai test plugins/physics/runtime/sim <bench> --no-gpu --release -define:PHYSICS_BENCH=true`),
a step of 1/60 s. VOF: the range of the medians of two runs while it splashes, and in brackets
calm water (the best step).

| Model | Bench | One thread | Four threads |
| --- | --- | --- | --- |
| `Mechanical` | `bench_sloshing`, 64 glasses shaken | 0.14 µs a glass; moved, 1.2 µs | |
| `Shallow` 32² | `bench_shallow`, trays 30 cm, 1.5 cm deep | 0.54 ms a tray (0.19), 6.2 substeps | |
| `Vof` 16, Minimal | `bench_vof`, beaker 16 cm shaken to the rim | 20-28 ms (1.4-1.7) | 10-17 ms (0.8) |
| `Vof` 24, Minimal | | 95-98 ms (5.0-5.9) | 43-47 ms (2.4-4.3) |
| `Vof` 32, Minimal | | 219-221 ms (16-17) | 88-107 ms (11-18) |
| `Vof` 16, Complete | | 20-21 ms (1.5-1.7) | 13-17 ms (1.2-2.7) |
| `Vof` 24, Complete | | 124-127 ms (5.8-6.1) | 74-167 ms (4.2-7.7) |
| `Vof` 32, Complete | | 288-315 ms (17-20) | 169-179 ms (12-22) |
| Plane, still | `bench_waves`, 16 boxes floating | 0.07 ms | |
| Plane, Gerstner 8 | | 0.21 ms | |
| + ripples `Exact` | | 0.73 ms | |
| + ripples `Appendix` | | 0.91 ms | |
| Plane, Fourier (Phillips) | | 4.6-5.4 ms | |
| A spectrum's modes, made again | `bench_spectra`, once per change | 4-44 ms | |

By its forces past gravity (`bench_vof_forces`: the gallery's beaker of water, 16 cells, `Minimal`,
shaken as above; release, 2026-12-22, two runs, medians of a step while it splashes, other work on
the machine at low priority): `None` 18.5-18.7 ms on one thread and 8.1-8.8 ms on four; `Viscous`
26.1-26.3 and 10.8-12.1 (+40 %); `Capillary` 37.6-38.5 and 17.2-20.9 (+104 % on one thread, as it
also takes 10.4 substeps a step against 9.0, its capillary limit). At 1 cm cells the water's
capillary length (2.7 mm) is under a cell, so its surface tension is barely resolved there.

Where a VOF steps (`Vof_Mode`, the panel's "It runs on"; release, 2026-12-22, medians; the GPU
forms run `Minimal`'s method): the CPU twin of `Gpu_Synced` (`bench_vof_fixed`, bench_vof's beaker)
114 / 529 / 1423 ms a step at 16 / 24 / 32 cells on one thread, 60 / 241 / 610 on four, five
times the float `Minimal`: it only steps where no GPU does. On the RX 580 (`bench_vof_gpu`, a dam
of 64 rows): `Gpu_Synced` 17.1 / 22.1 / 31.9 ms a step of 4 substeps, the CPU waiting, of which
1.3-1.4 ms takes its fields up and back (1.27 MiB read back in 0.8 ms); `Gpu_View` 16.2 / 22.8 /
28.7 ms of GPU a frame, nothing on the CPU. Both are bound by their ~65 dispatches a substep, not
by their cells: no gain at 16 cells, 4-8x at 24-32. In every mode the pressure's relaxation is
most of the step: 53-61 % in float, 83-85 % in the twin, 89 % of the view's GPU, 94 % of the
synced kernels.

The four-thread VOF times vary up to twice between runs (how the workers are scheduled); one
thread is steady within 10 % except 16 cells.

In a scene, through `scripts/bench_compare.py fluids [--scene S]` (Play, release editor, `High`,
1440 × 900, medians of 24 frames, two runs):

| Scene | Frame (CPU) | `physics_step` | GPU |
| --- | --- | --- | --- |
| `fluid_gallery` (a VOF beaker of 16 cells, two trays, sloshing beakers, two gas pits) | 4.5-5.0 ms | 2.8-3.3 ms | 7.7 ms |
| `ocean` (the drawn ocean, no physics fluid) | 1.5 ms | 0.02 ms | 7.5 ms |
| `raft_spectral` (a Fourier sea with bodies on it) | 4.7 ms | 1.3 ms | 26.1 ms |

The gallery's other fluid functions are under 0.1 ms each (`water_bodies`, `water_hearing`,
`vessels_render`, `water_render`, `acoustics_measure` outside its rooms).

## Which to choose

| Mass | Example | Tier | Why |
| --- | --- | --- | --- |
| Under ~2 kg, many | a glass, a bottle, a cup | `Mechanical` | the first mode costs nothing; a deep fill is all it shows |
| A few kg, shallow, shaken | a tray, a basin, a bucket | `Shallow` | waves that run and reflect; for a few hero vessels |
| A deep vessel that splashes | a beaker, a pot | `Vof` 16, `Complete` | drops and overturns; `Minimal` loses water shaken hard; at most `VOF_GRIDS` (4) a world |
| A pool, a river | open water with bodies in it | Plane, Gerstner + ripples `Exact` | wakes and rings for 0.73 ms |
| A sea | the ocean | Plane, Fourier | a sea of a spectrum; watch the GPU (`Water_Settings`) |
| A heavy gas on the floor | CO2 or SF6 in a pit | `Shallow` under `ambient` | TWODEE's reduced gravity, a tray's cost |
| The air of a room | a room of gas | `Still` | only its properties (sound, light); no motion |

- **Low-end PC (4 cores):** VOF of 16 cells in either form, splashing or not; 24 only while calm;
  32 never in a frame. `Complete` buys accuracy where the liquid is deep (a tilted beaker of h/R
  1.5 within 5 % of Dodge eq. 1.40 against 8 % for `Minimal` at 32 cells), not speed.
- **Exact or Appendix ripples:** `Exact` keeps every wave of the grid at its speed; `Appendix` only
  waves a few cells long, and costs more on one thread (0.91 ms against 0.73).
- **GPU:** `Gpu_View` for a 24-32 cell vessel that is only looked at (its GPU frame, 23-29 ms on
  an RX 580, is the price); `Gpu_Synced` where the bits must match across peers and the CPU
  cannot afford 24-32 cells; both `Minimal`'s method, no forces.
- **One thread, scalar:** every tier runs the engine's scalar loops.

## What the VOF's cost is made of

- A splash forces 9 (16 cells) to 14 substeps a step: a third of a cell's crossing through the
  fastest face of any cell with liquid (Hirt & Nichols IV.F). The depth condition takes the
  liquid's maximum depth (Harlow & Welch p. 2187), which made calm steps 1.2-1.8x cheaper.
- The pressure solve is already efficient: the preconditioned conjugate gradients of `Complete`
  need about 6.5 iterations for the tolerance, where McAdams, Sifakis & Teran (2010, table 1) need
  12-13 for 1e4 with trilinear transfer. A V-cycle alone is no better than the 30 passes of
  `Minimal` at equal cost, and they report it unstable on irregular domains (pp. 4-5).
- Red-black SIMD of `Minimal`'s relaxation is bit-exact but runs at 0.65x the scalar at 32 cells:
  48 % of a row's cells are fluid, half of them of each colour. Not built.
