# Render plugins

Engine plugins that extend the renderer through [`engine/render`][stages] ([hooks and views][ext]),
without importing `render` or `rhi`. They own no GPU resources: each frame they ask for pipelines
and per-view textures, declare what each node binds, and upload data built in world space and
shifted to `Pass.origin`. Shared includes live in `engine/render/shaders`. Their editor parts add a
[Create card][cards] and gizmos.

| Plugin | Component or setting | Renderer hooks |
| --- | --- | --- |
| `decals` | `Decal` | Projected decals (`frame_projected_decals`) |
| `deform` | `Deform` | Deformable meshes and `Geometry` stage |
| `cloth` | `Cloth`, `Cloth_Colliders` | Deform stack over the posed mesh |
| `hair_fiber` | `Hair_Fiber` (Surface program) | None |
| `monitors` | `Screen` | [Texture views][vtex] |
| `portals` | `Portal`, `Traveler` | [Nested views][nested], `Mask` stage, ray, light and probe hooks |
| `fog` | `Fog_Volume` | `Lit` stage, traced shadows, 3D history |
| `fsr`, `metalfx` | `Fsr_Settings` | [Antialiasing techniques][techniques] |
| `lens` | `Lens_Volume` | `Blended` (depth of field) and `Post` stages |

## Decals

`Decal` projects along local `+Y` onto what is inside its entity's scale box, so the surface is lit
and shadowed with it. The plugin gives the renderer the boxes in order; each view evaluates those it
sees while it shades ([materials](../../mirai-rendering/references/materials.md#decals)), so one out
of the frustum costs nothing and none takes a target.

- `writes` chooses the channels; without any, those its fields give a value to (`decal_writes`).
  `Normal` needs a `normal_map`, and `Emission` is in nits. `order` sorts them, after the scene's
  mesh decals.
- Not drawn on glass or in nested views.

## Deform

`Deform` moves a mesh on the GPU, so raster, shadows, reflections and motion vectors follow. It
needs subdivided geometry: the primitives lack vertices. The bounds grow by what each shape of
`kind` can move a vertex (`deform_reach`); `reach` says it for a custom one. Colliders stay at rest.

A custom equation is `name.comp.slang` in a project's or plugin's `shaders/`, with
`Deform.shape = "name"`:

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

`Cloth` simulates the entity's mesh, static or skinned, with XPBD on the GPU, or an explicit coarser
`Cloth.proxy`. A mesh past `CLOTH_OWN_TRIANGLES` without one is simulated as a proxy of itself, made
when the cloth is; name the mesh as its own `proxy` to simulate it whole. The entity draws level 0
at any distance, because its coarser levels know nothing of folds. Constraints use physical units,
so a sheet hangs the same with 200 vertices as with 2,000.

- **Units.** `density` in kg/m², `stretch_compliance` in m/N, `bend_compliance` in 1/(N m).
  `tether_scale` is what keeps the length: one pass per substep stretches fine triangles.
- **Bending** keeps the angle each hinge was made with, so a curved shape comes back even from
  inside out.
- **Air** pushes each triangle by its speed relative to the wind, with drag and lift.
- **Motion of the entity** reaches the cloth by `inertia_scale`; a move past `teleport_distance`
  resets it.
- **Animated pose.** Particles follow the skin of their mesh. Morph targets do not move this
  reference.
- **Maps.** `Vertex_Colors` gives a share per vertex: red `max_distance` (0 pins), green
  `backstop_distance`, blue `backstop_radius`, alpha `anim_drive`. A mesh nobody painted pins the
  band at the top of `pin_axis`.
- **Colliders.** `Cloth_Colliders` attach spheres and capsules to bones, in the space of the bone
  (`bone < 0`: the entity). Without that component, a cloth under a rig with a `Ragdoll` meets the
  capsules and spheres of its bodies (`cloth_ragdoll`); an empty one meets nothing.
- **Proxy.** `cloth.proxy.generate` writes one from the mesh an entity draws: the outer sheet,
  simplified to triangles of `edge_length`, or without it to the share of a cloth in the pools
  (`PROXY_TRIANGLES`). Vertices farther than `bind_distance` from it keep their
  skin, so a body under a skirt stays as it is.
- What cannot be simulated is a `cloth.*` [problem](../../mirai-core/references/core.md#problems)
  and stays as its mesh.

## Hair cards

`hair_fiber` ships `Hair_Fiber`, the Surface program that lights hair cards: enable the plugin and
name the program in their material. Fibers run from root to tip down v, with the roots at the top of
the image; `along_u` is for cards laid out sideways. It sets no alpha: cut cards with a `mask`
material ([alpha](../../mirai-rendering/references/materials.md#alpha)). Their movement is
[bone dynamics](../../../../docs/game/animation/bone-dynamics.md).

## Monitors

`Screen` shows a `camera` entity (with `active = false` unless it is the main view) as light emitted
by a material `slot`.

- Screens of the same camera and aspect share one view, at the highest size, cadence and quality
  asked. Off screen it drops to the smallest size and a slower cadence, still alive for reflections.
  A camera no screen names does not render.
- `interval` 0 spaces the images by how large the widest screen is seen and whether the camera moves
  (`interval_seen`); 1 is every frame.
- To light the scene for real, add a `Rect_Light` with `Light_Emission` on the same slot ([local
  lights][lights]), and keep the cover glass thin so shadow rays pass.

## Portals

`Portal` opens the entity's local unit square facing `+Z` and continues behind `exit`, turned 180
degrees around Y and without scale. `mirror = true` reflects its own plane instead: no `exit`,
travel, hole or lights.

- **Capacity.** A world has any number. A frame draws the `PORTAL_CAPACITY` that rank first: those
  its views (of every local player) look into, the nearest first, then the nearest others, whose
  rays and lights still count. The physics opens the walls nearest to a `Traveler`, never by camera,
  so a server cuts the same ones.
- **Render.** Each facing portal drawn is a [nested view][nested]. Reflections, GI and shadows cross
  one gate; lights of the exit room reach through, up to a cap.
- **Travel.** In the fixed step, before the camera, a `Traveler` that crossed from the front moves
  with its velocity ([jump][jump]). `Move_Input` turns by itself; aim of your own turns by
  `Crossing.turn`.
- **Cost.** The frame asks for `Nested_Views` only while a view, or one drawn into a texture, looks
  into a portal that may cover `NESTED_PIXELS`: asking poses every skin and lifts the far plane that
  thick water sets. Its rays and lights go on without it.
- **Streamed exit.** With `exit_section`, a `Scene_Reference`, the portal leads nowhere (whole wall,
  nothing seen, no travel) until that section is loaded and on. `preload` puts a `Streaming_Source`
  on the section and on the exit while a traveler of this end is that near, which brings a `Spatial`
  section in; one of another rule loads as the game asks. `exit` may be inside the section, and
  names none until it loads ([references][sections]), or be an anchor outside it. Without
  `exit_section`, `preload` keeps the section the exit hangs from once it is there. Pass the table
  of sections to `portal_way` when your own rays go through such portals.
- **Half crossed.** The `wall` of an active portal gets a [hole][cuts] with a rim: the one it names,
  or the only static collider whose face the opening lies whole on. A traveler in it gets a twin
  body and, on the exit side, a double of every mesh that hangs from it, posed and with its values.
- **Limits.** No glass, particles, decals or overlays through a portal, nor a portal past the
  second one looked through. Walls are flat and the hole rectangular, also for `ellipse`. A covered
  portal still costs its view.

```odin
// In a step reading `crossings: core.Ref(portals.Portal_Crossings)`, rotate custom aim state:
for c in crossings.items {
    if c.who == player { aim_dir = mm.quat_rotate(c.turn, aim_dir) }
}
```

## Fog

`Fog_Volume` is a medium in a [volume](../../mirai-gameplay/references/libraries.md#volume):
`density` in 1/m, `color`, `glow` in nits, `anisotropy`, height `falloff` and wisps whose mean is
`density`: with `variable`, or once their size or drift is edited (`fog_wisps`). The editor adds a
box `Volume` with one on an entity without a volume. An unbounded one is reported and fills nothing:
the haze of the world is the `Sky`'s. `fog_gather` keeps every volume of the frame in the order it
applies; each view takes up to 64 its frustum meets (`fog_take`): plugin media first, then by
priority and distance. With nested views it culls none. A zero-density `Replace` clears what is
below it. `sun_scale` and `ambient_scale` scale the sun and the light around for every medium in the
volume, never lamps or `glow`.

### Media from other plugins

Add them with `medium_add` before `fog_render`; [water](../../mirai-world/references/water.md) does.
`shape` is what one fills of its box (`Media_Shape`). `dry` carves the media marked `carved` with
lower priority. `sun_only` takes only sun shafts. With `glass`, the glass of the surface takes what
the medium stops of the view, by `shade` (1/m per color), and `start_distance` counts only for the
view whose eye `render.frame_eye_medium` says is under it. What sun and sky reach a cell comes from
the bodies the frame publishes
([`frame_media`](../../mirai-rendering/references/views.md#extension-hooks-and-constants)), the same
for surfaces, glass, particles and fog.

```odin
fog.medium_add(media, {
    box = water_xform, density = 0.25, color = {0.2, 0.6, 0.7}, anisotropy = 0.6,
    priority = 10, carved = true, sun_only = true, glass = true, shade = {0.3, 0.09, 0.07},
})
```

[Particle grids](../../mirai-world/references/vfx.md#volumes) join the near grid while they fit, and
`pass_media_fields_applied` tells `Blend` which to skip.

- **How it draws.** A froxel grid near ([media
  grid](../../mirai-rendering/references/settings.md#media-grid)) and slices to the sky. Only blocks
  the eye can see are lit, with history that resets on a cut or where lights, casters or sun
  changed. Rays go only to blocks the range and cone of a light with shadows reach
  (`fog_cut_reaches`). Behind what a column and its neighbors see, `Media` repeats the last seen
  slice. The result is the frame's `Media`, shared with particles, and is composited around the
  nearest layer of glass.
- **Limits.** World panels draw after it, without fog; only the nearest glass splits it; far slices
  have neither local lights nor wisps; the sun is a point; lights through portals do not reach it.

## FSR

AMD FSR 3.1 as an [antialiasing technique][techniques]. It needs a perspective camera; any other
gets the current image without history. `Fsr_Settings.sharpness` enables RCAS and
`Graphics_Settings.resolution` sets the input size. With `Graphics_Settings.frame_generation` it
interpolates frames from the image without UI ([generated frames][fg]). A pass confirms its output
(`render.pass_resolved`) only when it finished.

## MetalFX

Apple's temporal scaler, macOS only and without Xcode. Offered where the device supports it, never
the default; `MIRAI_METALFX=0` hides it. A cut, a failed frame or a change of light units resets it.
When it cannot run, the renderer shows the current image, resampled if needed.

## Meshblend

Enable `meshblend` and add `Mesh_Blend` to a mesh or its parent. One side of a contact is
enough. The default width is 0.15 m. Two positive widths use the smaller one. A disabled
marker stops inheritance, so only the other side can supply a width. The nearest authored
entity groups generated pieces, terrain chunks and batch instances to prevent internal seams.

`Mesh_Blend_Settings` controls world-space noise and its scale relative to the width.
`min_pixels` sets a target width at 1080p and `max_widen` caps the distance compensation.
The `Lit` node finds nearby groups from visibility and opaque depth, then gathers and applies
HDR color in separate dispatches over tiles near contacts. It runs before glass and temporal
resolve, skips sky and nested views, and leaves shading inputs, motion and depth unchanged.
Only visible neighbors contribute. No marker means no node or GPU buffers.

## Lens

`Lens_Volume` blends numbers by weight and toggles at half; on the entity of a camera, as a
`View_Volume` ([precedence](../../mirai-rendering/references/display.md#exposure)), it is of that
camera alone. With every effect off it costs no pass. Aperture and shutter come from the
`View_Volume` of the view; the focal length, from the field of view and `Lens.sensor` (0.024 is full
frame).

- Depth of field runs before the temporal pass, which resolves its edges; motion blur, bloom and the
  final optics run on the resolved image, before the tonemap. Sampling is the same every frame,
  because nothing resolves noise after TAA.
- Bloom has no threshold and conserves energy. There is no depth of field in orthographic views.
- **Shared blur.** A `Post` pass after `lens_render` can sample the blurred image: declare
  `lens.BLURRED` with `render.resource_declare` and bind it with `render.pass_resource`. It exists
  only while the lens has bloom.
- The last step can join the tonemap; a compatible `Post` can include `lens_color.slang`.

## Verification

- CPU: `mirai test --no-gpu plugins/meshblend/runtime`,
  `mirai test plugins/cloth/editor --no-gpu`, `mirai test plugins/lens/runtime --no-gpu`,
  `mirai test plugins/portals/runtime --no-gpu`, `mirai test cook/shaders --no-gpu`.
- GPU (`MIRAI_VALIDATION=1`): `mirai test plugins/cloth/runtime`,
  `mirai test plugins/hair_fiber/runtime`.
- Captures without validation errors in `demo`: `decals/decals.scene`, `deform/deform.scene`,
  `monitors/monitors.scene`, `portals/portals.scene`, `portals/portal_chamber.scene` ([portal
  game][game]), `portals/portal_lab.scene`, `gallery/main.scene` (mirror), `church/church.scene`
  (fog) and `lights/night.scene` (`--repeat 2`, `Lens_Volume`).

[ext]: ../../mirai-rendering/references/views.md#views-cameras-and-extensions
[stages]: ../../mirai-rendering/references/views.md#extension-stages
[cards]: ../../mirai-editor/references/extensions.md#create-cards
[vtex]: ../../mirai-rendering/references/views.md#texture-views
[lights]: ../../mirai-rendering/references/lights.md#local-lights
[jump]: ../../mirai-physics/references/engine.md
[sections]: ../../mirai-gameplay/references/libraries.md#scene-references
[cuts]: ../../mirai-physics/references/physics.md#twins-and-cuts
[nested]: ../../mirai-rendering/references/views.md#nested-views
[game]: ../../mirai-gameplay/references/demo.md#portal-game
[techniques]: ../../mirai-rendering/references/views.md#antialiasing-techniques
[fg]: ../../mirai-rendering/references/views.md#frame-generation
