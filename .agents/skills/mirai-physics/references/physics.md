# The solver

`plugins/physics/runtime/sim` (package `mirai_physics`) depends only on `std`. SI units, `+Y` up.
This page keeps what one file does not tell; each file documents its data.

## World and memory

`world_init` reserves every pool of `World_Desc`, except those of
[breakables](destruction.md#with-the-world), made with the first one. Handles are generational and 0
is null; a stale one is ignored. The order in which slots are reused is part of the state.

## Bodies and shapes

- Mass and inertia come from the density of the shapes. Creators and setters refuse non-finite
  values and change nothing.
- `body_set_transform` teleports; `body_set_kinematic_target` moves with the velocity of one step.
- `body_hold` keeps a body kinematic for whoever holds it, counted, and gives back its type when the
  last lets go.

```odin
w: phys.World
assert(phys.world_init(&w, phys.world_desc_default()))
defer phys.world_destroy(&w)
description := phys.BODY_DESC_DEFAULT
description.position = {0, 3, 0}
box := phys.body_create(&w, description)
shape := phys.SHAPE_DESC_DEFAULT
shape.geometry = phys.Box{{0.5, 0.5, 0.5}}
_ = phys.shape_create(&w, box, shape)
phys.world_step(&w, 1.0 / 60.0)
```

### Area forces

`world_apply_area` pushes at the center of mass, without torque, what an `Area` weighs. `per_mass`
makes it an acceleration.

### Geometry

- One routine serves each unordered pair of kinds; the normal goes from A to B.
- **Rounding** (`convex_radius`) shrinks the core inward: size, mass and debug draw do not change.
- **Meshes** collide only from the front, bullets included. Flat and concave inner edges are turned
  off so nothing catches on them.
- Shared geometry is freed with its last user.

### Filters

The weaker answer of the two wins (`Ignore`, `Overlap`, `Block`). An equal nonzero `group` never
collides. Friction combines by geometric mean, restitution and rolling resistance by the maximum.

### Contact rules

- `surface_speed` is a conveyor. `one_way` blocks only from its local `+Y`, while queries see it
  whole.
- `dominance`: the higher one is as if it had infinite mass against the lower.
- **Push rules** bound the force between two layers of dynamics, so crowds yield. Statics are always
  rigid.

### Twins and cuts

For portals: a cut removes contacts, rays and sweeps inside a box, but not overlaps; a twin mirrors
the shapes of a body on the other side of a plane, without mass or fluids of its own. Bullets skip
both. They are state of the world.

## Step

Characters, broad phase, narrow phase, islands and colors, substeps, restitution, bullets, ground of
the characters, events, sleep, breakables.

- **Order never depends on the workers:** pairs are sorted before making contacts, and results are
  written in order of index.
- **Soft step:** each substep solves with bias, integrates and relaxes without it. Restitution goes
  once at the end, so a deep overlap does not bounce.
- **Colors:** contacts and joints share one graph, so each color is one dispatch.
- **Islands** persist and are state. Kinematics are an island of their own and statics of none.
- The step walks lists of what is awake, never whole pools.

### Bullets

Fast bodies are swept against statics. `bullet` adds dynamics and other bullets: use it for
projectiles, and for whatever has to be noticed by a trigger that moves.

### Bullets and overlaps

A thin trigger crossed in one step gives begin and end with `crossed`.

## Fluids

Volumes of water with a closed formula, part of the snapshot and drawn by
[`water`](../../mirai-world/references/water.md).

- A sea (`Plane`), a box or outline with depth (`Prism`), a sphere, capsule or cylinder turned any
  way (`Round`) or a river (`Path`). The highest priority wins. One of zero density is a dry hole in
  those below: that is how modules keep their air.
- A `Round` answers points and swimmers by its exact shape (`std/math` `Revolution`, which
  `engine/volume` shares). A body across its wall is cut by the planes that touch it nearest to the
  body, so the error grows with the size of the body over that of the volume. It takes no waves.
- One query answers for bodies, characters and the game (`fluid_sample`). Waves and their sources:
  [waves](../../mirai-world/references/waves.md).
- **Spectral sea** (`Fourier`): only for a `Plane`. One generator (`spectrum_mode`) serves the CPU
  and the GPU, and the CPU takes only the longest waves of each patch. Its grid is derived, not
  state: a query of any time gives the same whatever was asked before. The design is in
  [oceanography](../../../../docs/oceanography/oceanography.md).
- **Buoyancy** is of the exact submerged volume under a plane tangent to the wave. Shapes without
  density, meshes and heightfields displace nothing. A floater that is not in balance does not
  sleep.
- **What a fluid is made of:** `Fluid_Properties` (`@(component,derived)`): temperature, density,
  viscosity, surface tension, speed of sound, optics and the flags `Gas`, `Melt`, `Out_Of_Range`.
  Its one writer is [`fluid_media`](../../mirai-world/references/fluid-media.md); without it a
  `Fluid` is the water its `density` says.
- **Viscosity in the drag** (`fluid_drag_factor`): each shape's high-Reynolds Cd is scaled by the
  sphere's curve, $$C_d = 24/Re + 6/(1+\sqrt{Re}) + 0.4$$ (White 1991, eq. 3-225, within 10 % for
  $$0 \le Re \le 2 \times 10^5$$), relative to `CD_SPHERE` and never below 1; Re from the diameter
  of the sphere of the submerged volume. A slow sphere feels Stokes's $$3\pi\mu d v$$; viscosity 0
  keeps the bits of before.

## Liquids in vessels

A liquid in a vessel is still in its solid of revolution ([vessels](#vessels)) or moves as one of
`Fluid_Motion`'s models: [sloshing](#sloshing), [shallow water](#shallow-water) or the
[volume of fluid](#volume-of-fluid). A [box](#boxes) is a vessel with a flat floor and walls.

## Vessels

`Vessel` (`sim/fluid_vessel.odin`): still liquid in an upright solid of revolution.

- The profile is x the inner radius, y the height over the floor; it widens and then narrows, never
  widens again. It holds `Fluid_Desc.volume`.
- The level is the height whose volume, a sum of frusta $$\pi(r_0^2 t + r_0 s t^2 + s^2 t^3/3)$$,
  is it: 48 halvings in f64, the same bits everywhere. Past the capacity it is full to the rim.
- The column at a distance from the axis is one stretch (`vessel_span`): under a bottle's shoulder
  its top is the glass.
- Bodies are clipped by the floor and by the walls of an octagon of the circle's area at their
  height (`vessel_walls`), leaning as the profile does; a body on the axis of a narrow glass meets
  them all.
- The runtime's `Fluid_Vessel` (on the `Fluid`, in place of its `Volume`) gives the profile and the
  liquid's **mass**: volume is mass over the substance's density, so warmed water rises in its glass
  (20 → 80 °C, +2.7 %).
- No current, waves, ripples or tilt.

## Sloshing

`Fluid_Desc.motion` (`sim/fluid_slosh.odin`): `Still` keeps the level; `Shallow` is the
[sheet](#shallow-water); `Mechanical` (the default of `Fluid_Vessel`) gives the first two
antisymmetric modes of Dodge's equivalent mechanical model (2000, the revision of NASA SP-106): a
mass on a spring per mode, across each way of the ground.

- **The cylinder:** the vessel stands for the upright cylinder of the radius $$R$$ of its free
  surface and the depth $$h = V/\pi R^2$$. A deep fill depends only on the free surface (Dodge p.
  61); a 45° cone comes within 1 % of the exact $$\omega^2 = g/h$$.
- **The model**, $$\xi_1 = 1.8411838$$ (first root of $$J_1'$$; Dodge's 1.841, eq. 1.41):
  - frequency (eq. 1.40): $$\omega^2 = \frac{g\,\xi_1}{R}\tanh\frac{\xi_1 h}{R}$$
  - slosh mass (table 3.2, Bauer 1964): $$m_1/m = \frac{2R\tanh(\xi_1 h/R)}{\xi_1(\xi_1^2-1)h}$$
  - motion (eq. 3.15): $$\ddot x_1 + 2\gamma\omega\dot x_1 + \omega^2 x_1 = -\ddot X_0$$
  - damping (Mikishev & Dorozhkin 1961, Dodge eqs. 2.5, 2.6a), $$Re_1 = \nu/\sqrt{gR^3}$$,
    $$x = 1.84h/R$$: $$\gamma = 0.79\sqrt{Re_1}\left[1 + \frac{0.318}{\sinh x} \left(1 +
    \frac{1-h/R}{\cosh x}\right)\right]$$
- **The wave** $$\eta = \eta_w J_1(\xi_1 r/R)/J_1(\xi_1)\cos\theta$$ moves the center of mass as the
  model moves its mass (eqs. A.17–A.18): $$\eta_w = \frac{2\xi_1\tanh(\xi_1 h/R)}{\xi_1^2-1}x_1$$,
  $$\ddot\eta_w + 2\gamma\omega\dot\eta_w + \omega^2\eta_w = -\mathrm{gain}\cdot a$$, $$a$$ the
  floor's acceleration across (from its last two positions) less the gravity across. Its vertical
  acceleration adds to $$g$$.
- **The step** is exact for an acceleration constant over the step (`slosh_carry`: cos and sin, or
  cosh and sinh past critical damping, by `sincos_det_f64` and `exp_det_f64`): stable at any step
  and damping, the same bits everywhere.
- **State:** `slosh`, `slosh_rate`, `slosh2`, `slosh2_rate`, the last floor and its rate, in
  `Fluid`, hashed, carried through `fluid_set`. A scene stored before `motion` takes the default.
- **Surface:** `fluid_spot` raises it by the wave (`slosh_surface`, $$J_1(u)/u$$ by 14 terms of its
  series) and tilts its normal, so what floats rocks. The wave at the wall stays between floor and
  rim (`slosh_reach`, which the bounds take).
- **Left out:** modes past the second (a steady push settles at 0.84 + 0.07 of a level surface's
  tilt, the shares $$2/(\xi_n^2-1)$$), a tilting vessel, swirl, breaking, spilling. Dodge's damping
  holds while the wave is under about $$0.1R$$.
- `phys.fluid_slosh_mode` gives the frequency it rings at and the time to settle by 1/e.
- **Cost** (`bench_sloshing`, `-define:PHYSICS_BENCH=true`, i5-7400, one thread): 64 shaken glasses
  take 9.2 µs a step, 0.14 µs a glass; moving them (`fluid_set`, which halves for each level again)
  74 µs.

### On a body

`sim/fluid_carried.odin`: a vessel whose entity, or nearest ancestor with a body, is dynamic
(`Fluid_Desc.carrier`, `vessel_carrier`) acts back on it by Dodge eq. 3.4b (p. 45),
$$-F = m_0\ddot X_0 + \sum m_n(\ddot X_0 + \ddot x_n)$$.

- The rigid part, $$m_0 = m - m_1 - m_2$$, is mass of the body (`body_update_mass`), a point $$H_0$$
  under the liquid's center. Still, Shallow and Vof liquids are all rigid.
- Each slosh mass ($$\xi_2 = 5.3314$$, damped as the first, as Dodge does for want of a measured
  $$\gamma_2$$, p. 50) pulls through its spring and damper,
  $$m_n(\omega_n^2 x_n + 2\gamma\omega_n\dot x_n)$$, $$x_n = \eta_n/\mathrm{gain}_n$$, at
  $$H_n - L_n = h/2 - (2R/\xi_n)\tanh(\xi_n h/2R)$$ over the liquid's center (table 3.2; $$-h/2$$,
  the floor, in a film), and weighs where it swung (eq. 3.5, `fluids_push_carriers`). It is driven
  by the body's acceleration at that height, which holds a tilting vessel ($$H_n\ddot\alpha_0$$,
  eq. 3.15). Both modes are driven at the first mode's height (declared).
- Up and down, slosh masses resist the last step's acceleration with at most half the body's mass
  (its own and its rigid liquid); the rest is in the body's mass at their heights, weighing across
  as rigid, so a light vessel heavy with liquid falls at $$g$$
  (`a_light_vessel_heavy_with_liquid_falls_at_g`). All of $$m_1$$ in the mass pumped the cart.
- A liquid still sloshing (wave at the wall over `SLOSH_STIRRING`, 0.1 mm, or a rate over 1 mm/s)
  keeps its body awake; a settled one wakes nothing.
- **Coupling:** the slosh runs after the solve, from the speed the step left the body at, and the
  pull acts over the next step from the slosh carried free half a step on. A step behind pumped the
  body (+5 % a swing); a whole step ahead damped the slosh. Half a step keeps a 1 kg cart with 1.6
  kg of water on ice within 0.5 % of its momentum and -1 % to +0.2 % of its energy over 20 s
  (`fluid_carried_test.odin`).
- The body does not feel its own liquid as water it sits in (`wet_find`).
- **Declared:** the liquid's inertia in the body is a point (no $$I_0$$, fig. 3.3), and a vessel
  stays upright in the world, so its tilt moves no liquid at rest.

## Shallow water

`Fluid_Motion.Shallow` (`sim/fluid_shallow.odin`): the Saint-Venant equations on a grid of
`SHALLOW_CELLS`² (32²) across the vessel's widest circle, by the central-upwind scheme of Kurganov &
Petrova 2007 (section 3): well balanced, depth kept positive.

- **Bottom:** the inside seen from above, bilinear per cell from its corners (eqs. 3.11–3.14); cells
  past the widest circle are walls, mirrors of their wet neighbours.
- **Step:** minmod with $$\theta = 1.3$$ (eq. 3.18), $$w$$ kept over the bottom (eqs. 3.20–3.23),
  desingularized velocities (eqs. 3.24–3.25), fluxes of eq. 3.17, bottom source of eq. 3.16. Forward
  Euler in substeps of $$\Delta t \le \Delta x / 4a$$ (Theorem 3.1), at most `SHALLOW_SUBSTEPS` a
  step (`Stats.shallow_dropped` counts the rest).
- **Declared:** $$\varepsilon$$ is `SHALLOW_DRY`⁴ (0.1 mm), not the paper's $$\Delta x^4$$, as a
  vessel's cells are as large as its depth; forward Euler, not the paper's third-order Runge-Kutta,
  which needs a source we lack. No viscosity: only the scheme's dissipation settles it.
- **The vessel moves** as for `Mechanical`: its acceleration across, less gravity across, tilts the
  bottom by $$a/g$$; its vertical one adds to $$g$$. A level over the widest circle (a bottle past
  its shoulder) has no sheet and sloshes as `Mechanical`.
- **State:** `Shallow_Grid` per fluid slot in `World.fluid_shallows` (`World_State.shallowed`),
  hashed and copied, refilled at rest when the profile or volume changes. `fluid_spot` reads it
  bilinear between cell middles.
- **Checked:** a lake over a bowl stays at rest; a tilted tray at $$h/R = 0.1$$ rings within 2 % of
  Dodge eq. 1.40; a dam break's front runs at 1.5 $$\sqrt{gh_0}$$ on 32 cells (1.9 on 64), the
  theory's 2 against Martin & Moyce's measured 1.62–1.71 (1952, part IV, p. 320); volume kept.
- **Heavy gas:** under a lighter fluid (`Fluid_Desc.ambient`, the air) the sheet feels
  $$g' = g(\rho - \rho_a)/\rho$$, and its vessel's acceleration by the same share: TWODEE (Hankin &
  Britter 1999, part 1, eqs. 13-17) without entrainment, front resistance or drag, $$S_1 = 1$$. A
  tray of SF6 under air rings within 2 % of Dodge's frequency at $$g'$$.
- **Cost** (`bench_shallow`, `-define:PHYSICS_BENCH=true`, i5-7400, one thread): a shaken tray 30 cm
  across, 1.5 cm deep, 0.54 ms a 1/60 s step (6.2 substeps, about 84 ns a cell): for a few hero
  vessels; SIMD is a later item.

### Pour

`Fluid_Desc.pour` (m³/s) adds to the wet cells within a quarter of the half width each step; what
stands over the rim spills. The vessel's mass stays its component's: the sheet holds what was
poured.

- **Stream** (`pour_jet`): from a spout `pour_spout` across (0: 1 cm) at `pour_height` over the
  floor, $$v_0 = 4Q/(\pi d^2)$$, falling freely, $$v = \sqrt{v_0^2 + 2 g h}$$, narrowing, $$D =
  \sqrt{4Q/(\pi v)}$$.
- **Air when disturbed** (`pour_entrains`): an undisturbed jet takes in none (Zhu, Oguz &
  Prosperetti 2000, J. Fluid Mech. 404:151); a disturbance opens a cavity $$V = c_v Fr^{1/3} D^3$$
  (eq. 3.11, $$c_v \approx 2$$, $$Fr = v^2/(gD)$$). A pour starting or rising 15 % over a step lands
  that air (`fluid_landings`), which water rings as a splash.
- **Steady air** (`pour_aerates`): Bin 1993 (Chem. Eng. Sci. 48:3585) eq. 37,
  $$Q_A/Q = 0.04\,Fr_j^{0.28}(L_j/d_0)^{0.4}$$, $$Fr_j = V_j^2/(g d_0)$$, the fall up to $$100 d_0$$
  and to the break-up length $$17.4\,Q^{0.31}$$ (McKeogh & Ervine 1981, table 2), from their onset
  1.0 m/s (table 1). Both are their 3 % turbulent jet (declared).
- **Bubbles** (`pour_hinze`) break to the Hinze scale,
  $$a_H = 2^{-8/5}\varepsilon^{-2/5}(We_c\sigma/\rho)^{3/5}$$ (Deane & Stokes 2002, eq. 4),
  $$We_c = 3$$ (Li et al. 2025), $$\varepsilon$$ the jet's $$QV^2/2$$ over its cone of bubbles (Bin
  eq. 54 deep, McKeogh & Ervine table 3 wide; declared): 0.8 mm for the gallery's pour
  (`Fluid_Landing.radius`).
- **Into a `Vof`** (`vof_pour`): the columns within a quarter of the half width, each from its
  lowest cell with room; over the rim spills. `Fluid_Desc.pour_form`: `Source` (default) so;
  `Stream` where the stream meets the surface, its momentum mixed into the face under each cell it
  fills, across the jet or, past its break-up length, its drops (`pour_drops`): Rayleigh 1878 eq.
  18, $$\lambda = 4.508 D$$, $$d = 1.891 D$$, broken further by the air past Pilch & Erdman 1987's
  $$We_c = 12 (1 + 1.077 On^{1.6})$$ to $$We_c \sigma / (\rho_a V^2)$$ (eqs. 5, 32; declared: the
  conventional estimate, no drag).
- Measured (`bench_vof_pour`, the gallery's beaker, release, one thread): `Source` 4.3 ms a step, 2
  substeps; `Stream` 23 ms, 8.4, and 18 of 240 steps past `VOF_SUBSTEPS`.
- **Declared:** no drag of the stream; on a sheet or as `Source` it neither breaks into drops nor
  pushes the liquid.
- Tests worked by hand: `a_poured_stream_speeds_up_narrows_and_takes_in_air`,
  `a_steady_pour_takes_in_air_past_its_onset`, `a_pours_bubbles_break_to_the_hinze_scale`,
  `a_poured_stream_breaks_into_drops_past_its_length`. Others:
  `a_pour_takes_in_air_only_when_it_is_disturbed`,
  `a_pour_fills_a_volume_of_fluid_and_spills_at_its_rim`, `a_poured_stream_pushes_the_liquid`.

## Boxes

`Fluid_Desc.box`, `Fluid_Vessel.box` (`sim/fluid_vessel.odin`): a prism of its profile, `box` half
its depth along z and the profile's x half its width (chamfers are a profile).

- Volume `4 box (r0 t + s t^2/2)` a segment; sheet and volume of fluid wet within its depth; four
  walls for bodies.
- `obstacle` (from x, to x, high) is a block on its floor. `gate` is an x where a wall holds the
  liquid on the -x side at the height its volume takes there; `gate_open` lifts it (closing it again
  fills the vessel again).
- As `Mechanical` it is Dodge's rectangular tank (table 3.1), per side: `w^2 = g k tanh(k h)`,
  `k = (2n+1) pi / a`, slosh mass `8 a tanh(kh) / (pi^3 (2n+1)^3 h)`, wave at the wall
  `4 tanh(kh)/((2n+1) pi)` times the mass's motion (`slosh_box_mode`, `slosh_surface_box`).
  Declared: the damping of the cylinder of radius a/2, and it rides no body.
- `tilt` rolls it about z with its entity: the liquid feels gravity and the floor's acceleration in
  its own frame (declared: the roll's own accelerations and bodies' queries left out).
- Tests: `a_dam_breaks_in_a_box_as_martin_and_moyce_measured` (OpenFOAM damBreak's geometry, studied
  only; the front within 8 % of Martin & Moyce table 2), `a_box_rings_as_dodges_rectangular_tank`,
  `a_tilted_box_settles_on_each_side`, `a_rolled_box_leans_its_liquid_to_the_low_side`.

## Volume of fluid

`Fluid_Motion.Vof` (`sim/fluid_vof.odin`): incompressible Euler in the vessel on a MAC grid of cubic
cells (u, v, w on faces; p and the fraction F in the middle; Hirt & Nichols 1981, fig. 2),
`Fluid_Desc.cells` across (8 to `VOF_CELLS` 32, 24 by default) and up to the rim (at most
`VOF_HEIGHT` 64 rows: a taller vessel takes fewer cells; one out of reach of 8 moves as its sheet).
Stepped as SOLA-VOF (IV.A):

- **Velocities** explicit: advection, gravity and the vessel's push (eq. 6); advection by eq. 9 with
  $$\alpha$$ 1.3 times the largest Courant number (IV.F), at most 1.
- **Pressure** from the last step's (hydrostatic when filled), Chorin 1968's projection. A cell
  under half full is at the surface's pressure, 0, which full neighbours take at the surface found
  from F (`vof_reach`, the paper's IV.C). Three forms (`Fluid_Desc.form`, `Vof_Form`):

  | Form | Solve |
  | --- | --- |
  | `Minimal` | Red-black Gauss-Seidel over-relaxed by `VOF_OMEGA`, at most `VOF_ITERATIONS` passes, until no cell is off by `VOF_SOLVED` (1e-5 m/s). A splash takes all 30 and leaves some unsolved; calm water one or two. |
  | `Complete` | `sim/fluid_vof_multigrid.odin`: to `VOF_TOLERANCE` of the first residual by conjugate gradients (Hestenes & Stiefel 1952) preconditioned by one symmetric V-cycle (McAdams, Sifakis & Teran 2010, algorithm 3; Briggs et al. 2000, pp. 41-42), coarse grids the Galerkin $$R A P$$ of piecewise-constant transfer (p. 75). 2 to 8 steps; a V-cycle alone cut the error only about 0.8 a cycle at 32 cells. |
  | `Bounded` | `Complete`'s solve, and F moved by Zalesak 1979's flux-corrected transport (J. Comput. Phys. 31:335; `sim/fluid_vof_bounded.odin`): donor-acceptor high order, donor cell low order, limited by eqs. 7-13 to the bounds of eqs. 17-18 and [0, 1]; eq. 14 left out. Serial. |

  Measured (`bench_vof_forces`, the gallery's beaker at 16 cells shaken 4 s, release): `Minimal` 18
  ms a step, loses 10 % of its water (13 % of it cut back into [0, 1]); `Complete` 21 ms, +0.8 %
  (2 %); `Bounded` 39 ms, +0.5 % (0.001 %; it keeps the films the others cut: 12.7 substeps a step
  against 9). Test: `a_bounded_volume_of_fluid_keeps_its_water`.
- All sweep a list of their fluid cells, red then black, only up to three rows over the highest
  liquid, zeroing the faces above.
- **Workers:** `world_parallel` splits a substep into parts that write nothing another reads (slabs
  of k, blocks of a colour, F along z in even and odd k); sums add fixed blocks of `VOF_BLOCK` in
  order. Same bits however split, and on one thread
  (`the_volume_of_fluid_split_among_workers_gives_the_same_bits`).
- **Surface velocities** of a cell under half full toward empty cells, from $$D = 0$$ (Harlow &
  Welch 1965, p. 2186): one such side takes what continuity asks; else, per axis with one, the
  velocity across from it; two facing ones, and a lone drop, follow gravity.
- **F** through each face by the donor-acceptor flux of eq. 11 (IV.D.1), cut back into [0, 1]
  (IV.D.2; `Stats.vof_clipped`).
- **Substeps:** a third of a cell's crossing (IV.F) through any face of a cell with liquid, a
  quarter of $$\sqrt{2\Delta x/g}$$ (declared), and $$g d \Delta t^2 < \Delta x^2$$ (d the deepest
  liquid; Harlow & Welch p. 2187); at most `VOF_SUBSTEPS` (16) a step, the rest dropped
  (`Stats.vof_dropped`).
- **Forces** (`Vof_Forces`, `Fluid_Vessel.forces`, `fluid_vof_forces.odin`), after advection, before
  pressure; the gallery panel switches them. `None` (default): inviscid Euler. `Viscous`: eq. 6's
  term implicit (backward Euler, 4 red-black Gauss-Seidel passes), since the explicit limit
  $$\nu \Delta t < \Delta x^2 / 6$$ takes glycerol past 16 substeps at 2 mm cells; no slip at walls,
  no shear at the free surface. `Capillary`: that and Brackbill, Kothe & Zemach 1992's continuum
  surface force (J. Comput. Phys. 100:335), $$\sigma \kappa \nabla \tilde c$$ (eq. 33),
  $$\kappa = -\nabla \cdot \hat n$$ (eqs. 35-37), $$\tilde c$$ mollified by $$[1\,2\,1]/4$$ per
  axis, over the liquid's density; the step within eq. 61, $$\sqrt{\bar\rho \Delta
  x^3/(2\pi\sigma)}$$, $$\bar\rho = \rho/2$$. At a wall the normal is the contact angle's (eq. 53),
  $$\hat n = \hat n_w \cos\theta + \hat t_w \sin\theta$$; `Fluid_Vessel.wetting` is its cosine (1
  water on clean glass, -0.74 mercury on glass, Adamson & Gast table X-2; 0 by default, 90°). Tests:
  `a_contact_angle_draws_a_meniscus`, `a_viscous_volume_of_fluid_rings_down` (a 4 mm wave in a 16 cm
  beaker of glycerol under a fifth of the inviscid one after 1.7 s; water's over 0.7),
  `the_continuum_surface_force_sees_a_ball_curve` (curvature 2/R within a fifth).
- **Declared:** first-order advection; a static contact angle also where the line moves; capillary
  acceleration over the liquid's density, not Brackbill's mean; 4 viscous passes fall short at high
  $$\nu \Delta t / \Delta x^2$$; no shear at the free surface.
- **Landing:** liquid of a cell under half full crossing a face down at $$\sqrt{2 g \Delta x}$$ or
  more into (or over) a cell at least half full landed. `fluid_landings` gives per vessel its
  volume, mean speed and place (water's splashes), summed by slabs in order. A 2 cm block let go
  4 cm over still water lands its volume within 50 % at its free fall's speed within 40 %.
- **Component:** `Fluid_Vessel.motion` `Vof` with `.cells`, `.form` and `.mode`. `fluid_costs` gives
  a world's costs so far (steps, wall seconds, VOF substeps, solver steps, steps dropped;
  Shallow's); a reader takes the difference of two reads.
- **Surface:** each column's liquid is the height of the vessel's sheet (bilinear between columns),
  read by `fluid_spot` and the drawing; overhangs and drops draw as a column. At most `VOF_GRIDS`
  (4) vessels a world have a grid (`World.fluid_vofs`, `World_State.vofed`, 1.4 MB each, stamped
  with `vof_stamp`); another moves as its sheet. One over its widest circle lets go of its grid.
- **Checked:** still water stays still in every form at 16 to 32 cells, under twice `VOF_SOLVED`;
  a deep beaker (h/R = 1.5) tilted rings within 8 % of Dodge eq. 1.40 in `Minimal` and 5 % in
  `Complete` at 32 cells, which shallow water misses; volume within 2 %; a dam break's front at
  about 1 $$\sqrt{gh_0}$$ over its first 9 cm, still accelerating (Martin & Moyce: 1.62–1.71 at
  most).
- **Cost** (`bench_vof`, a 16 cm beaker shaken at its first mode, 1 cm, splashing to the rim;
  i5-7400, 4 cores, release; medians of a 1/60 s step while it splashes, calm water in brackets):

  | Cells | Minimal, 1 thread | Minimal, 4 | Complete, 1 thread | Complete, 4 |
  | --- | --- | --- | --- | --- |
  | 16 | 20-28 ms (1.4-1.7) | 10-17 ms (0.8) | 20-21 ms (1.5-1.7) | 13-17 ms (1.2-2.7) |
  | 24 | 95-98 ms (5.0-5.9) | 43-47 ms (2.4-4.3) | 124-127 ms (5.8-6.1) | 74-167 ms (4.2-7.7) |
  | 32 | 219-221 ms (16-17) | 88-107 ms (11-18) | 288-315 ms (17-20) | 169-179 ms (12-22) |

  A splash takes 9 (16 cells) to 14 substeps a step. A low-end PC of 4 cores: 16 cells in either
  form; 24 only while calm. The gallery's beaker has 16.

### Where it steps

`Vof_Mode` (`Fluid_Vessel.mode`, the panel's "It runs on"):

- `Cpu` (default): world state, the same bits on every machine.
- `Gpu_View`: the water plugin steps a float copy on the GPU in the Geometry stage of each frame
  (`water/runtime/vof.odin`, `water_vof.slang`) from the drives of the steps since the last frame
  (`Vof_View`: push, gravity, dt, the pour planned on the CPU by `vof_pour_plan`), and draws from
  the sheet it writes. Outside the state: no hash, no rollback. Each substep is planned on the GPU
  (an atomic max of the fastest face and highest row, a one-thread Plan, indirect dispatches), at
  most 16 a step.
- `Gpu_Synced` (`sim/fluid_vof_fixed.odin`): fixed point, stepped on a device inside the step and
  read back, the same bits as its CPU twin (`vof_device_twin`), which steps where no device does
  (`Stats.vof_device_steps`, `vof_twin_steps`).
- Both GPU modes step `Minimal`'s method with no `Vof_Forces`, and count no landings or clipped
  volume (declared).
- **Fixed point:** lengths in cells; F and velocities in Q16, pressure over density in Q8 of
  cells²/s², the substep in Q32 s; 64-bit products, rounding half away from zero. No FMA, no
  denormals, so the bits hold across vendors by construction; checked on an RX 580 (Vulkan), not
  Metal: `a_synced_volume_of_fluid_steps_on_the_gpu_to_the_bits_of_its_twin`. Velocities go into a
  second set; up to 30 red-black passes keep their largest imbalance by an atomic max; surface faces
  red then black; each cell gathers F through its six faces. The host plans a step's substeps from
  the float grid. `a_fixed_dam_breaks_as_the_float_one`: front within 10 % of `Minimal`'s and 20 %
  of Martin & Moyce.
- **The hook:** `render.compute_now` records a Geometry pass on an immediate list between frames and
  waits; `render.buffer_read` brings set 1 and p back. Physics reaches it through
  `World_Desc.vof_device`, set only while a step runs from `Vof_Device_Hook`, which the water plugin
  writes in a frame step; none on a server or inside a frame (the twin steps).
- **Passes** (`Vof_Passes`, `Fluid_Vessel.passes`, the panel's "Pressure passes"): `Until_Solved`
  stops after the pass whose largest imbalance is at most `VOF_SOLVED`; `All` runs the 30; same
  bits (`the_pressure_passes_stop_once_solved`). `By_Mode` (default, `vof_passes`): `Until_Solved`
  for `Cpu` and `Gpu_Synced`, `All` for `Gpu_View`, whose indirect dispatches keep each barrier so
  the atomic max costs more than it saves. Synced still water 13.4 / 18.7 / 24.4 -> 7.9 / 8.6 /
  9.7 ms a step (16 / 24 / 32 cells); a splash needs the 30. One dispatch of one group of 1024 was
  built and dropped: 9.6 -> 148 ms of kernels at 16 cells.
  Pass parameters go up once, each dispatch binding its own (`Vof_Calls`).
- **Cost** (i5-7400, RX 580, release, 2026-12-22, medians; `bench_vof_fixed`, `bench_vof_gpu`): a
  dam of 64 rows, 4 substeps a step synced; the twin on `bench_vof`'s beaker. Every GPU form is
  bound by its dispatches (about 65 a substep, ~10 µs each): it ties the CPU at 16 cells and wins
  4-8x at 24-32.

  | Cells | `Gpu_Synced` step | of it, up and back | `Gpu_View`, GPU a frame | twin, 1 thread / 4 |
  | --- | --- | --- | --- | --- |
  | 16 | 17.1 ms | 1.4 ms (1.27 MiB back, 0.8 ms) | 16.2 ms | 114 / 60 ms |
  | 24 | 22.1 ms | 1.4 ms | 22.8 ms | 529 / 241 ms |
  | 32 | 31.9 ms | 1.3 ms | 28.7 ms | 1423 / 610 ms |

  By pass (`bench_vof_modes`, `bench_vof_gpu_passes`, `Vof_Gpu.timed`), the relaxation dominates:
  `Cpu` 53-61 % (`vof_through` 17-19 %), the twin 83-85 %, `Gpu_View` 89 %, `Gpu_Synced`'s kernels
  94 %; on its CPU thread the fence wait is 61-79 % and recording 13-27 %.

## Joints

Six axes, each free, locked or limited, with an optional drive; there are no kinds of joint, only
presets. Common combinations have a SIMD kernel. Two limited linear axes share a distance and two
angular ones a cone. `joint_set_axes` keeps the warm start when only a target changes.
`break_force` breaks it with an event.

### Tires and wheeled vehicles

`Tire_Joint` is the suspension and the friction of a wheel against the ground it is given.
`Wheeled_Vehicle` on a dynamic chassis and a `Wheel` on each child, at its suspension mount (`+Y`
up, `+X` axle, `-Z` forward), use it ([guide](../../../../docs/game/character/vehicles.md)).
`wheels_draw` draws each wheel, with what hangs from it, suspended, steered and rolling on every
end; the `Transform` of a `Wheel` stays its mount.

## Snapshot and determinism

- State is what `state_arrays`, the two trees and `World_State` hold, in structs without padding or
  pointers. New state goes there, with its counter; whoever writes a pool stamps its chunk (`*_get`
  stamps, `*_read` does not). Events, manifolds and shared geometry are not state.
- `world_state_copy` copies only the chunks that changed, so an idle step copies nothing, and it
  fails whole. `world_hash` covers everything and `world_diff` names the first field that differs.

## Queries

They write into buffers of the caller. `ray_cast_closest` and `shape_cast_*` see what blocks;
`Query_Filter` adds sensors, debris and `solid`, which skips ghosts. Starting inside gives fraction
0 and no normal.

### Static collision

`shapes_triangles` gives the static triangles of a box, from any thread, and says if they did not
fit. `static_changes` is a ring of the boxes that changed: `overflow` means to start over, also
after a copy of the state.

## Events and diagnostics

`world_events` is valid until the next step. Destroying a body outside the step gives no end event.

## Parallelism

`World_Desc.parallel_for` runs ranges, each with its own worker index, and joins them before it
returns. Without it everything runs inline.

## `std/spatial`

`Dynamic_Tree` for what moves and `Bvh` for what does not. Neither allocates to query. The copy of a
tree is by stamped chunks, as the snapshot needs.

## Debug draw

`world_debug_draw` gives lines and points without knowing the renderer, and `Debug_Draw.place` puts
them at the drawn pose for captures between ticks. Rounded shapes draw sharp and twins do not draw.

## Known limits

- Soft contacts yield under tall uneven loads.
- Cylinder edges round a little and cost more in piles.
- Meshes and heightfields do not collide with each other. No cloth or deformables; fluids are
  simulated only inside [vessels](#liquids-in-vessels).
