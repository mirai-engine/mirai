# Render plugins

Nine engine plugins extend the renderer via [`engine/render`][stages] ([hooks/views][ext]) without
importing `render` or `rhi`. They own no GPU resources: each frame requests stage pipelines,
per-view `pass_texture`s, and uploads frame data built in world space and shifted to `Pass.origin`
per pass. Shared shader includes live in `engine/render/shaders` (e.g. `nested_face.slang` +
`pass_nested_faces`). Each plugin's `Editor` part adds its Logic [Create card][cards], selection
gizmos, and `portals` adds the `nested` inspection mode.

| Plugin | Component / Setting | Renderer hooks |
| --- | --- | --- |
| `decals` | `Decal` | `Surface` stage |
| `deform` | `Deform` | Deformable meshes + `Geometry` stage |
| `cloth` | `Cloth`, `Cloth_Colliders` | `Deform_Stack` (`posed_acquire_deform`), `recompute_tangents`, `pass_skin_bones_bind`, `Geometry` stage |
| `hair_strands` | `Hair_Strands`, `Hair_Colliders` | Barycentric `Pose_Slot` scalp reads, posed ribbon `Pose_Slot` + `Geometry` stage |
| `monitors` | `Screen` | [Texture views][vtex] |
| `portals` | `Portal`, `Traveler` | [Nested views][nested], `Mask` stage, ray/light/probe hooks |
| `fog` | `Fog_Volume`, `Fog_Settings` | `Lit` stage, 3D view history textures, traced shadows |
| `fsr` | `Fsr_Settings` | Custom [pipeline][pipelines] replacing `Resolve` |
| `lens` | `Lens`, `Lens_Volume` | `Post` stage, mipped view textures |

## Decals

`Decal` projects onto what is inside its entity's scale box, along local `+Y`, the way a material
of [`Alpha_Mode.Decal`](../../mirai-rendering/references/materials.md#decals) changes a surface:
in the `Decal` stage, into the decal targets of the view, which the resolve applies before the
surface is lit (`order` low-to-high, after the mesh decals of the scene; no cap).

- `writes` (`asset.Decal_Writes`, default `Color` + `Normal`): `Color` from `color` and `texture`,
  `Normal` from `normal_map` (R->local X, G->local Z; only with one), `Surface` from `roughness`
  and `metallic` with an occlusion of 1, `Emission` from `emission` (nits; asks
  `frame_decal_emission`). Coverage is the alpha of color times image, by `fade` against the
  facing of the surface.
- `decal_box.frag` finds the surface from the depth buffer (`pass_surface_read .Depth`) and its
  normal from the depths around it; mip level from `frame.footprint` + box texels/m.
- Not drawn on nested-view pixels or glass; lit, shadowed and seen by GI as the surface under it.

## Deform

`Deform` deforms an entity's mesh on the GPU (`deform_render`: `deformable_create` + `posed_set` +
`Geometry` pass writing `render.Gpu_Posed_Vertex` via `pass_deformable`), so raster, shadows,
reflections, and motion vectors follow the shape. `speed == 0` rewrites only on parameter/VB change.
Normals come from finite differences over the rest surface. Requires subdivided geometry
(primitives `Cube`/`Plane`/`Cylinder` lack vertices); conservative bounds expand by `reach`;
colliders stay at rest.

Custom equation: add `name.comp.slang` in project/plugin `shaders/` (set `Deform.shape = "name"`):

```slang
// Example: demo/shaders/pulse.comp.slang
#include "programs/plugins/deform/deform.slang"

float3 deform_shape(float3 p, Deform_Shape shape) {
    float h = deform_height(shape, p);
    float3 r = deform_radial(shape, p);
    float len = length(r);
    if (len < 1e-5) return p;
    float wave = sin((h - shape.phase) * 6.2831853 * max(shape.values.x, 1.0));
    float held = shape.pin > 0.0 ? smoothstep(0.0, shape.pin, h) : 1.0;
    return p + (r / len) * (shape.amplitude * wave * held);
}
```

## Cloth

`Cloth` simulates any static or skinned mesh as composable GPU XPBD cloth via
`erender.posed_acquire_deform(..., recompute_tangents = true, level0_only = true)`
(`Deform_Stack`): the entity draws level 0 at any distance, since the error its coarser levels
were cut with knows nothing of folds. One path simulates the mesh of the entity or, with
`Cloth.proxy`, an explicit coarser `.mesh`; the runtime derives no geometry of its own.
`constraints.odin` welds cluster and UV seams into particles on the CPU and gives them physical
units, so a sheet hangs the same in 200 vertices as in 2,000:

- **Mass and compliance.** A particle weighs `density` (kg/m^2) times a third of the area of its
  triangles. `stretch_compliance` (m/N) and `bend_compliance` (1/(N m)) are those of the fabric:
  an edge and a hinge scale them by their share of the surface, and the solver uses
  `alpha = compliance * scale / sub_dt^2`. One pass per substep stretches fine triangles, so the
  geodesic tethers (`tether_scale`, 1 by default) are what holds the length of the cloth.
- **Bending.** Each hinge keeps the signed dihedral angle it was made with (`cloth_dihedral`,
  `atan2`), so a shape made curved comes back from inside out and a flat one resists from the
  first.
- **Air.** `cloth_aero.comp.slang` runs before each predict: every live triangle takes
  `0.5 * rho * area * ((drag - lift) * |V.n| * V + lift * |V| * (V.n) * n)` of the air relative
  to its own velocity in the world, gathered per particle over its incident triangles (no
  atomics). It also writes the live normal of each particle.
- **Motion of the entity.** The simulation is in the space of the entity. Each substep carries
  the particles through the share of the move of the entity it holds (`inertia_scale`), from the
  world transforms of this frame and the one before; a move past `teleport_distance` resets.
- **Animated pose.** Particles are posed on the GPU with the influences of their own mesh and
  `skin_joints` (`erender.skin_bones_range`, `pass_skin_bones_bind`): the cloth reads no vertex
  of the pose it writes. The influences of a proxy name the joints of the mesh by their bone
  (`Rig_Joint.node`). Morph targets do not move this reference.
- **Maps.** `Vertex_Colors` reads four per vertex, each a share of its scalar: red
  `max_distance` (0 pins), green `backstop_distance`, blue `backstop_radius`, alpha `anim_drive`.
  A mesh nobody painted, and `Auto_Top`, pin the band at the top of `pin_axis`;
  `cloth_weights_set` overrides the first map from code.
- **Colliders.** `Cloth_Colliders` attach spheres and capsules to the joints of the entity's
  mesh (`bone < 0`: to the entity), given in the space of the bone and taken through its bind
  (`erender.mesh_joint_binds`). `radius_b` tapers a capsule (0: uniform). Each substep meets
  them where the bone is then, with Coulomb `friction` against the motion of the collider.
- **Transfer.** `cloth_transfer.comp.slang` puts each bound vertex at its point of a triangle of
  the cloth plus its rest offset in the frame the interpolated particle normals give
  (`bind.odin`), so the mesh at rest is unchanged. A vertex is left to its skin when its
  particle is pinned, when the proxy triangle nearest it has no free particle, or when it is
  farther from the proxy than `bind_distance` (0: all follow): a body under a skirt stays as it
  is.
- **Proxy.** `cloth.proxy.generate` (editor part, `plugins/cloth/editor`) takes the `.mesh` an
  entity draws and `edge_length`, and writes a new `.mesh` beside it for `Cloth.proxy`: the
  outer sheet alone of a thin shell with two sides (back to back within 25 mm), simplified with
  `geom.simplify` to triangles of that edge, each vertex keeping the colors and the skin of the
  mesh.
- **Problems.** A cloth that cannot be simulated says why with `core.report` and stays as its
  mesh: `cloth.slots`, `cloth.transform` (no inverse), `cloth.topology`, `cloth.proxy`,
  `cloth.pool`. Values that are not numbers are taken as their defaults, never passed to the GPU.

## Hair Strands

`Hair_Strands` anchors procedural or authored guide strands (`hair_strands_set_guides`)
barycentrically to level-0 scalp triangles (`(primitive, bary_u, bary_v, normal_offset)` plus local
TBN rest offsets). In `.Geometry`, `hair_sim.comp` reads live deformed scalp triangles directly from
the scalp's `Pose_Slot` (`mesh_triangle_positions_posed`), runs register-resident XPBD substeps
(root lock, rest-shape restoration that pulls the same whatever the substeps, 2-hop bend, stretch,
gravity, wind, and `Hair_Colliders` via `pass_skin_bones_bind`). `render_per_guide` (1 by default,
up to 16) increases the number of drawn strands without increasing the number of simulated guides.
Each additional strand binds its own barycentric root on a nearby scalp triangle in the local
neighborhood (independent of scalp tessellation) and blends live displacements from its primary
guide and nearest neighbor (found via a spatial grid). `hair_ribbon.comp` writes stable,
view-independent cross-oriented 3D ribbons into the shared `Pose_Slot` (consistent across shadows,
reflections, mirrors, portals, and multiple viewports) using an exact cooked-vertex origin mapping.
Simulation respects scalp and ribbon pose visibility gating (`pass_pose_active`) and resets cleanly
on wake. Hair participates in deferred visibility, shadows, GI, reflections and ray tracing through
`erender.instance_add`.

Procedural roots obey `growth_min_dot` and `scalp_min_height`. The height runs from 0 at the low
end of the mesh to 1 at the high end along `growth_axis`. A triangle that crosses the cutoff
contributes only the area above it. Authored guides supply their own root positions. With no
material asset selected, the ribbon uses the two-sided `Hair_Fiber` Surface program. Its adjustable
specular lobes have different shifts along the strand and its transmission gives backlit scatter.

`Hair_Fiber` also shades authored hair cards: a material of the card mesh names the program. Its
fibers run from root to tip down v (roots at the top of the image, root darkening reads `uv0.y`),
as on the ribbons of `hair_strands` and most cards; `along_u` turns them along u (roots at the
left, `uv0.x`) for cards laid out sideways.

- The direction comes from the MikkTSpace frame: `-w * cross(vertex_normal, tangent)` down v, the
  tangent along u. Ribbons write that frame (tangent across the ribbon, `w = -1`), so halves with
  mirrored uvs, mirrored instances and ribbons shift their lobes towards the root alike. The far
  side of a two-sided sheet turns its whole frame around, as for every program.
- The program sets no alpha: a `mask` material cuts its cards by `maps.mask` or the alpha of its
  base color ([alpha](../../mirai-rendering/references/materials.md#alpha)) and is drawn by the
  `opaque` use the program declares. A material that names no program pays nothing for it.

`Hair_Colliders` are given as those of cloth: in the space of their bone of the scalp's mesh, or
of the scalp. A scalp that moves past `teleport_distance` in a frame starts its strands again.
A world has room for at most 8,192 guides, 65,536 guide points, 32,768 render strands and
2,097,152 cooked ribbon vertices. A groom that exceeds capacity or fails to build is reported
and stays inactive until its inputs change or another groom frees space.

## Monitors

`Screen` displays `camera` (an entity with `Camera`, `active = false` if not main view) on mesh
material `slot` as emitted light (`brightness` nits).

- Screens sharing `(camera, aspect)` share one **feed** at the max size/cadence/quality requested.
- `monitors_render` sets `render.material_screen` on `Material_Live` (derived row via
  `host.assets_material_derive`) and picks the coarsest mip level giving >= 1 texel/pixel (with
  shrink hysteresis). New levels render `WARM_IMAGES` frames before display so history settles;
  off-screen feeds drop to smallest level and slower cadence (kept alive for reflections/portals);
  unreferenced cameras do not render.
- To emit real scene light, pair with `Rect_Light` + `Light_Emission` on the same `slot` ([local
  lights][lights]; keep cover glass thin so shadow rays clear the rect plane).

## Portals

`Portal{exit, mirror, ellipse, layers, wall}` opens the entity's local unit square facing `+Z`
(inscribed ellipse when `ellipse = true`). Front continues behind `exit` rotated 180 deg around Y
without scale (`through_of`). `mirror = true` reflects its own plane (`reflection`), ignoring
`exit`, blocking travel, cutting no wall, and carrying no lights.

- **Render (`gpu.odin`, up to `PORTAL_CAPACITY`):** `Mask` stage assigns a [nested view][nested]
  per facing portal (fullscreen scissored ray-plane mask via `nested_face.slang` avoids near-plane
  clipping). Ray hook forwards reflections/GI/probes/shadows across one gate (`frame.portals`).
  Mirrors place a 0-roughness metal backing behind the mask for secondary reflections. Probe hook
  (`portals_probes.slang`) weights exit irradiance by opening form factor (continuous across
  plane). Light hook brings up to `PORTAL_LIGHT_CAPACITY` exit-room lights
  (`sphere_desc`/`rect_desc`) with two-segment shadows.
- **Travel (`portals.odin`):** `portals_travel` (`fixed`, before `camera_drive`) moves `Traveler`
  physics bodies/characters whose `point` crossed from front via `core.place` ([jump][jump]) +
  `phys.set_velocity`, emitting `Portal_Crossings` (characters right via `character_through`;
  owned `Move_Input` rotates automatically; custom look state rotates by `Crossing.turn`).
- **Walls & half-crossed (`collision.odin`, `doubles.odin`):** Active `wall` gets a
  [`phys.Collider_Cuts`][cuts] hole (`RIM_WIDTH` margin, depth raycast up to `WALL_DEPTH_MAX`, min
  `RIM_DEPTH_MIN`) lined by 4 `Portal_Rim` boxes (`Portal_Frame`). Straddling travelers get a
  `phys.Body_Twin` on the exit side, a behind-wall cut, and frame-instanced mesh doubles
  (`portals_doubles`). `portals_view` projects eye-crossings between ticks, setting
  `core.View.carried` (keeps history) or `core.View.cut` and easing tilt over `RIGHTING_TIME`.
- **Limits:** No glass/particles/decals/overlays or recursive portals through portals; exit does
  not scale; flat mirror/wall frames only; rectangular wall hole even for `ellipse`; one twin per
  traveler (`sim.TWIN_CAPACITY`); covered portals still cost a nested view.

```odin
// In a step reading `crossings: core.Ref(portals.Portal_Crossings)`, rotate custom aim state:
for c in crossings.items {
    if c.who == player { aim_dir = mm.quat_rotate(c.turn, aim_dir) }
}
```

## Fog

`Fog_Volume` is a [volume](../../mirai-gameplay/references/libraries.md#volume) medium (`Box`,
`Sphere`, `Plane`, or `Outline`; unbounded reports `fog.volume` and fills nothing—world haze is
`Sky` air Mie). `density` (1/m), `color` (albedo), `glow` (nits luminance per stopped meter),
`anisotropy` (Henyey-Greenstein ±0.95), height `falloff` above `base`, and `variable` wisps
(`WISP_OCTAVES`, `WISP_DRIFT`, `WISP_CHANGE`, mean = `density`, f64 `wisp_lattice` on CPU). Cap:
`CAPACITY` (16) visible volumes including plugin media (lowest world priorities drop first).
`Fog_Settings.turns`: `Every_Fourth` (default; cells with moved lights/casters/sun relight
immediately) or `Every_Frame`. The previous depth of a column limits the history taps at a
newly uncovered wall. A zero-density `Replace` volume clears lower priorities at its pose.

### Media from other plugins

Enqueue boxes into `Fog_Media` via `medium_add` before `fog_render` (used by
[water](../../mirai-world/references/water.md)): `dry` carves lower-priority `carved` media and
their sun shade; `sun_only` receives sun shafts only; `shade` (1/m of red, green and blue)
attenuates sun/ambient along the exit path (`fog_shade`), ambient by `diffuse_share` of it.
`top_ior` > 1 puts a still surface over the medium at `surface` (world y): the sun's 1 - R and the
sky's hemispherical 1 - R come off (none of a sun at or under the horizon comes in), the sun
goes down refracted (path and phase), and its path starts at that surface. `glass`: the glass of the
surface takes what it stops of the view. Its RGB optical depth up to each scattering cell
attenuates shafts, glow and local light. Dry segments anywhere along the view ray contribute
no water depth. Overlapping dry volumes cut their union out of the path once.
With a medium hook and active probes, the probe radiance already includes this absorption.

```odin
fog.medium_add(media, {
    box = water_xform, density = 0.25, color = {0.2, 0.6, 0.7}, anisotropy = 0.6,
    priority = 10, carved = true, glass = true, shade = {0.3, 0.09, 0.07},
    top_ior = 1.333, surface = 0, diffuse_share = 0.78,
})
```

- **Render (`fog_render`, `Lit` stage):** Frustum froxel grid (`GRID_PIXELS` 8 px up to
  `GRID_COLUMNS` 160 × `GRID_SLICES` 64 to `DISTANCE` 128 m, exponential `SLICE_SCALE`) +
  `FAR_SLICES` closed-form slices to `FAR_REACH` and sky. `fog_far.comp` / `fog_reach.comp` cull
  occluded cells (skipped on `Every_Frame`). `fog_light.comp` evaluates sun (maps + rays via
  `shaders/include/media.slang`), local lights (`MEDIA_LIGHT_BUDGET`), and probe ambient, blending
  temporal light history (`HISTORY`, reset on camera cut or moving shadow/light; wisps stay
  crisp). `fog_integrate.comp` writes `render.MEDIA_TEXTURE` (`render.media_grid`, shared with
  [`vfx`](../../mirai-world/references/vfx.md#volumes)). `fog_apply.comp` composites around the
  nearest glass layer (`media_seen_from`, `MEDIA_FROM_LEAST` floor); forward blends and particles
  take the same media from that layer on (`media_over`).
- **Limits:** World panels draw after without fog; only nearest glass splits fog; past
  `DISTANCE` no local lights/wisps and hard volume edges; point sun (no penumbra); portal lights
  excluded.

## FSR

AMD FSR 3.1 (`fsr3`, [antialiasing technique][techniques]): replaces `Resolve` with `Full`
pipeline passes from `shaders/fsr3` + `shaders/fsr3_*.comp.slang` (`jitter = .Upscale`, 1×1
`fsr3_exposure`, `Fsr_Settings.sharpness` enables RCAS). With `Graphics_Settings.frame_generation`
(requires `fsr3`), `runtime/framegen.odin` appends optical flow + interpolation after `Output`
reading UI-free `Ldr` into `Generated` ([frame generation][fg]). No FSR 1 or 2.2. FSR has no
quality mode or scale of its own: `Graphics_Settings.resolution` sets the size it upscales from.

## Lens

Camera optics in `Post` stage (resolved output size, pre-tonemap, zero passes when all effects
off): `Lens` on camera overrides `Lens_Volume` (blends scalars by weight, toggles at `>= 0.5`).
Aperture and shutter come from the view's `Exposure`
([exposure](../../mirai-rendering/references/display.md#exposure)); focal length derives from FOV
and `Lens.sensor` (0.024 = full frame). Deterministic sampling (no per-frame jitter after TAA).

- **Pass order (`pass_image_write`):**
  1. **DoF:** thin-lens CoC capped at `COC_MAX`, half-res bokeh (`lens_dof_bokeh`) + `DOF_TILE`
     foreground dilation; sharp pixels keep full res. No ortho DoF or shaped blades.
  2. **Motion blur:** velocity scaled by `shutter / dt`, capped at `MOTION_MAX` (tile size); sky
     uses camera turn.
  3. **Bloom:** `BLOOM_LEVELS` downsample (Karis average on mip 0) into `lens blur`, then a 3×3
     tent upsample into `lens bloom` (`BLOOM_LEVELS - 1` mips), which leaves `lens blur` whole;
     energy-conserving blend by `bloom` (no threshold).
  4. **Final:** radial `distortion` (auto-scaled to fill), `chromatic_aberration`, `cos^4`
     `vignette`. GPU timers: `lens dof`, `lens motion`, `lens bloom`, `lens`.
- **Shared blur levels.** A `Post` pass recorded after `lens_render` samples the blurred image
  (peripheral blur, glow, fringes) with `render.pass_texture_sample(pass, slot,
  lens.blurred(pass.output_width, pass.output_height))` and the level it wants: no second
  downsample. Only in a frame whose lens has bloom (false without it). It costs a second
  half-size RGBA16F chain (5.5 MB at 1080p) and takes 2 of the view's
  `EXTENSION_TEXTURE_CAPACITY` (8) textures.

## Verification

- `mirai check` touched `runtime/` and `editor/` packages; focal tests:
  - CPU: `mirai test plugins/cloth/editor --no-gpu`, `mirai test plugins/lens/runtime --no-gpu`,
    `mirai test plugins/portals/runtime --no-gpu`, `mirai test cook/shaders --no-gpu`.
  - GPU (`MIRAI_VALIDATION=1`): `mirai test plugins/cloth/runtime`,
    `mirai test plugins/hair_strands/runtime hair_gpu_test.odin`.
- Live validation-clean captures (integrator/solo) in `demo`: `decals/decals.scene`,
  `deform/deform.scene`, `monitors/monitors.scene`, `portals/portals.scene`,
  `portals/portal_chamber.scene` ([portal game][game]), `portals/portal_lab.scene`,
  `gallery/main.scene` (mirror), `church/church.scene` (hide `Haze` to isolate fog), and
  `lights/night.scene` (`--reference` / `--repeat 2` for `Lens_Volume`).

[ext]: ../../mirai-rendering/references/views.md#views-cameras-and-extensions
[stages]: ../../mirai-rendering/references/views.md#extension-stages
[cards]: ../../mirai-editor/references/extensions.md#create-cards
[vtex]: ../../mirai-rendering/references/views.md#texture-views
[lights]: ../../mirai-rendering/references/lights.md#local-lights
[jump]: ../../mirai-physics/references/engine.md
[cuts]: ../../mirai-physics/references/physics.md#twins-and-cuts
[nested]: ../../mirai-rendering/references/views.md#nested-views
[game]: ../../mirai-gameplay/references/demo.md#portal-game
[pipelines]: ../../mirai-rendering/references/views.md#render-pipelines
[techniques]: ../../mirai-rendering/references/views.md#antialiasing-techniques
[fg]: ../../mirai-rendering/references/views.md#frame-generation
