# Materials and textures

OpenPBR 1.1 model: glTF 2.0 metallic-roughness base with optional [layers](#layers-openpbr)
(coat, fuzz, specular anisotropy, diffuse transmission, subsurface), stylized, and unlit modes.

## Material row

- **Schema:** `asset.Material_Info` is the single schema; `render.Material_Desc` embeds it with
  resolved `textures`, `program_id`, and `custom_params`. Shaders get indices, modes, and defaults
  from [generated schema](shaders.md#compilation).
- **GPU row (`Gpu_Material_Row`):** Layer blocks load only when their `layers` bit is set. Row 0 is
  the default material (Plane shape uses a `two_sided` default row). Textures follow glTF channels
  (+Y tangent-space normals) and multiply paired scalars.
- **Overlays (`overlay.frag.slang`):** Drawn over an opaque instance with the same mesh (`Alpha`
  lit, `Additive` adds light, `Multiply` unlit filter).
- **Generated materials:** `host.assets_material_generate` / `engine/render.procedural_material`
  build runtime rows (`assets_material_regenerate` updates in place).
- **Slots & per-instance values (`engine/render`, `Gpu_Instance.material_values`):** Meshes own
  materials per slot (up to `asset.MESH_MAX_SLOTS`). `Mesh_Renderer.material` overrides all slots;
  `Material_Slots.materials[slot]` overrides one slot (`slot_material`). Untinted instances using
  mesh materials allocate zero pool words; tinted or overridden instances write one index-pool
  block (`instance_own_give`) storing slots, fade, tint, emission, and CPU-diffed
  `Instance_Material_Values` (`Material_Values`, `Material_Live` via
  `material_live`/`material_value` /`material_texture`). Pool OOM refuses atomically
  (`Geometry_Refused.values`, `render.instance_values`). Layer blocks stay populated even at weight
  0 so per-instance overrides work.
- **Fade (`Instance_Material_Values.fade`):** Scales opacity on blended rows. Opaque/masked rows
  stay out of blend passes: raster dithers (`fade_pixel_left` -> TAA), shadows use fixed thresholds,
  rays use direction-hashed `ray_fade_left`. Fade 1 culls; alpha-changing overrides reclassify
  (`instance_alpha`).

## Evaluation

- Common PBR and Surface programs share `material_standard` (`mirai_surface_standard(ctx)`).
  Programs omitting it skip standard map loads (`Program.standard`) while keeping `ctx.normal`,
  parameter textures, position, UV0/UV1, time, and LOD.
- **Vertex color & object space:** Common PBR multiplies base color by vertex color; programs read
  `ctx.vertex_color` (white if absent). Instance tint multiplies both (`uniform_color` skips vertex
  tint only). Particles pass `ctx.particle_color`, never `vertex_color`. `material_context_instance`
  supplies object pivot, axes, and bounds across G-buffer, translucents, overlays, coverage, and
  ray hits (each batch instance is its own object).
- **Custom & wet:** `ctx.custom` reads 4 floats/batch instance (`batch_set` `custom`, 0 for scene
  instances). `ctx.wet` (0..1, set via [`instance_wet_set`](views.md#extension-stages)) runs
  `material_wet_apply` (Lagarde "Water drop 3b") after evaluation on non-transmissive lit materials
  (darkens rough dielectrics, lowers roughness, preserves F0).
- **Reflectance target:** Allocated lazily only while non-default F0/F90 boxes lie in view/nested
  frustums. `specular_factor == 0` encodes via `GBUFFER_SPECULAR_NONE` without needing the target;
  a program sets `Program.reflectance` only when touching `specular_color`, `specular_ior`, or
  non-zero `specular_factor`.

## BRDF

- Lambert + GGX with height-correlated Smith visibility (`|n x h|^2` avoids area-light banding at
  `MIN_ROUGHNESS`) and Schlick Fresnel (`brdf.slang`). Dielectric F0 derives from `specular_ior`
  (>= 1) with specular color/factor; F90 preserves specular factor (including 0).
- OpenPBR albedo scaling (`base_diffuse_share`) weights diffuse and diffuse transmission by
  `1 - max(directional_albedo)` for direct and indirect light.
- Startup `dfg.comp` builds `DFG_TEXTURE` (entry 0) for Kulla-Conty rough-metal multiple
  scattering. Light irradiance is stored divided by pi (specular multiplies by pi;
  [units](display.md#units)); emission is luminance in nits.

## Layers (OpenPBR)

`asset.material_layers` sets row `layers` bits; Surface programs add bits for fields written on
`Mirai_Surface`. `unlit` and `stylized` exclude all other layers. Layers enable the
[layers target](frame-graph.md#passes) only while visible; unused views run `unlayered`
(`MIRAI_GBUFFER_NO_LAYERS`) at zero cost (glass uses its `layers` variant only when layered glass
is visible). Diffuse transmission alone with default/no reflectance uses `GBUFFER_TRANSMISSION_THIN`
in the reflectance target without a layers target. Stack order: fuzz over coat over base via
`shading_layers` (shared by raster, glass, surface shading, GI, and studio).

| Layer | Behavior and shader contract |
| --- | --- |
| Coat | GGX lobe with own normal, roughness, IOR; darkens base, relative IOR below (`material_specular`). |
| Fuzz | Zeltner-Burley-Chiang (2022) LTC + MaterialX adjustments; counted in diffuse filter lobe. |
| Diffuse transmission | Thin-sheet OpenPBR / `KHR_materials_diffuse_transmission`: back lit via inverted Lambert (`shading_back`, `back_irradiance`, `direct_lighting` rays). `LIGHTS_THROUGH` / `trace_through` crosses masked transmitting sheets only; GI reflects diffuse part only. |
| Anisotropy | Anisotropic GGX on MikkTSpace tangent rotated by `rotation`/map; bent normal for environment (Revie 2011) and `contact_light.comp`. |
| Subsurface | `weight`, `color` (per-channel radius share), `radius` (m, max `MATERIAL_SUBSURFACE_RADIUS_MAX`); opaque G-buffer only; mutually exclusive with diffuse transmission. See [subsurface](#subsurface). |
| Stylized | `Material_Stylized` (`enabled`, `softness`, `shade`); no specular lobe; terminator `saturate(cos / softness) / cos` over Lambert; `indirect_compose` scales indirect by `shade`. |
| Unlit | BSDF = 0; outputs emission (nits or [relative](display.md#exposure-relative-emission)). Base color/opacity still govern coverage. |

### Subsurface

Separable screen-space diffusion (Jimenez et al. 2015) on opaque surfaces (`subsurface.comp`,
`render/subsurface.odin`):

- `direct_filter` and `composite` shade `diffuse * (1 - weight)` and write white Lambert irradiance
  (`shading_lambert` * aerial transmittance) to `t.subsurface[0]`; `subsurface.comp` blurs
  separably by per-channel Gaussian (`sigma = radius / 2` via `frame.footprint`) and adds
  `weight * diffuse * subsurface_kept * spread` so base texture detail stays sharp.
- Edge masks replace off-subsurface or depth-discontinuous taps with center so white furnaces stay
  normalized. Rays, probes, and GI read unspread light.
- **Zero cost:** absent from frustum (or under inspection/nested views), passes run `unscattered`
  (`MIRAI_NO_SUBSURFACE`) and allocate no targets.

## Derived graph

`surface_parse` / `surface_graph` (`cook/shaders/surface.odin`, engine-time) derive a dataflow
graph per revision for checks and `material.program.inspect` (source is sole truth; never stored).
Stable IDs follow `Program/function/name` (`#n` from second write) and track bounds, constness,
normalization, tangent provenance, and types against `mirai_material.slang`.

## Indirect composition

`indirect_compose(Shading, Indirect)` (`brdf.slang`) is the single indirect formula across
composite, overlays, glass, and studio previews (`indirect_lobes` reads the probe volume once per
lobe with DFG multiple scattering, Lagarde-de Rousiers specular occlusion, and `occlusion_bounced`
diffuse AO). Reflections stay soft from DDGI probes (no mirror-sharp SSR; explicit mirrors use
`plugins/portals` or `use_background`).

## Textures

- `.tex` files store pre-built mips in final format (`cook/textures`,
  [imports](../../mirai-imports/references/imports.md#textures-cooktextures)); `host` uploads from
  the first mip `<= texture_max_size` (`texture_add_data`). Runtime RGBA8 uses `texture_add` /
  `texture_image`.
- **Formats:** BC7/BC1/BC5/BC6H decode on CPU in `host` when `Features.texture_bc` is absent;
  RGBA8/RGBA16/RGBA16F upload directly. Arrays and cubes upload whole (no streaming) and stay
  outside the 2D texture table (materials/UI/decals/sky receive `Unsupported`).
- **Pool & filtering:** Budget is `texture_pool_megabytes` minus
  [texture view](views.md#texture-views) targets (`Stats.view_target_bytes`);
  `host.assets_textures_reload` reloads smallest-to-largest on budget/size change. Shared trilinear
  repeat anisotropic sampler; G-buffer biases mip by `log2(render / output)`. Table index is
  `TEXTURE_RESERVED + handle - 1` (0 = DFG, then air; [table](rhi.md#bindings-and-texture-table)).

## Residency by sampling

Asset textures stream only sampled mips (`render/texture_residency.odin`,
`host/assets_streaming.odin`); runtime/shared/extension textures keep uploaded levels.

- **Feedback (`MIRAI_TEXTURE_FEEDBACK`):** G-buffer resolve (rotating every
  `TEXTURE_FEEDBACK_TURNS` frames, quiet on off turns), extension `Gbuffer`, glass layers, probes,
  and material points write wave-atomic min mip (raster derivatives + bias, ray cones).
  `mirai_sample_texture_level`/`mirai_texture_size` pin all mips; `mirai_load_texture` skips
  feedback. UI images report the half-size gradients of their four taps once per pixel.
  Particles, sky, and UI material previews skip feedback.
- **Hysteresis & streaming:** Promotions apply immediately; demotions wait
  `TEXTURE_FEEDBACK_FRAMES` at `TEXTURE_KEEP_LEVELS` (1.25x) coarser, bounded by
  `texture_max_size` and `TEXTURE_TAIL`. Under pool pressure, unseen textures evict first, then
  farthest sampled (`textures_shrink` copies on GPU without disk IO).
- **Transaction:** `app_textures_stream` reads up to `TEXTURE_READS` mip ranges off-thread and
  queues via `texture_levels_queue` (stale `stamp` dropped; priority rises +1 mip per
  `TEXTURE_UPLOADS` missed turns). Up to `TEXTURE_UPLOADS` textures stage within
  `UPLOAD_FRAME_BYTES` (shared with [geometry streaming](scene.md#geometry-over-several-frames))
  and swap atomically (`texture_uploads_install`). Single-layer BC chains above `TEXTURE_TAIL` may
  upload field planes and reassemble via compute.

## Normal maps and specular antialiasing

- **MikkTSpace (`tangent_frame_normal`):** Unnormalized interpolated normal/tangent with
  `sign * cross(normal, tangent)` (mirrored instances flip sign; facing uses interpolated normal via
  `fragment_turned`). Away-facing normals clamp to silhouette; two-sided cards with nearly
  coplanar normals keep authored direction on both faces (stable grass in wind).
- **Specular AA:** Widens roughness by normal variance (Tokuyoshi-Kaplanyan); 2x2 direct-light
  points widen by block spread to prevent jitter flicker.

## Alpha

- **Mask (`mask`):** Coverage is `opacity * mask_map.a` (or `base_color.a`) vs `alpha_cutoff`,
  discarded everywhere (visibility, shadows, outlines, rays). Programs cannot control mask coverage
  (writing alpha raises `Coverage` error; no visibility/shadow/ray traversal runs a program for
  coverage). Only `Gpu_Instance.tested` slots pay for mask reads; native BLAS isolates tested
  slots.
- Forward `blend` composites premultiplied color over the lit scene. It receives filtered sun
  shadows and skips casting, G-buffer writes and bounces.
- **Additive (`additive`):** Same forward blend pipeline writing alpha 0 (order-independent, feeds
  `Targets.reactive`, ignores `transmission`). Unlit glows combine `additive` with `Unlit`/emission.
  Blended batch slots enter `batches_translucent` per instance; glass never draws via batches.
- **Decal (`decal`):** Modifies receiver surface before lighting ([decals](#decals)); excluded from
  visibility raster, shadows, rays, and glass.

## Decals

`render/decals.odin`, `decal_draws.comp`, `decal.vert`/`frag`, `include/decal_buffer.slang`:

- `Material_Info.decal` chooses `writes` (`Color`, `Normal`, `Surface`, `Emission`) and 16-bit
  `order`; coverage is `opacity * alpha` (program-writable).
- `Scene_State.decals` sorts `(order, program, instance, slot)` once on change (identical across
  views; `decal_draws.comp` culls per frame into multi-draws per program).
- Draws after depth pyramid, before resolve against `t.depth` (`Greater_Equal`, no write, vertex
  bias `DECAL_SLACK` px) into premultiplied `Targets.decal_targets` (emission target lazy). Resolve
  applies via `decal_apply` (constant `decals`; skipped in nested views).
- **Zero cost:** no decals and no `Decal` stage = no targets, no pass, resolve without `decals`.
- **Limits:** invisible to rays, probes, glass, and `Gbuffer`-stage surfaces (grass, mesh
  particles); omitted from far meshes (`mirai scene check` warns).

## Ray hits

Probes and glass evaluate base color, metallic-roughness, emission, normal maps, and Surface
programs at ray-cone LOD (light-gathering rays skip lamp emission; past bounce 1 surfaces are
diffuse).

## Surface programs in rays and raster

No engine stage evaluates a Surface program except `//! per surface program` stages
([programs](shaders.md#programs-and-stages)):

- **Raster (`program_graphics`):** `vis_resolve.frag` resolves once per visible program at program
  depth (dual UVs via `mirai_uv0` evaluate once/pixel; plain `ddx` programs re-evaluate
  discontinuous quads). Glass, translucents, overlays, and blended highlights bind per program.
- **Rays (`points.odin`, `include/points.slang`):** Hits enqueue material points via `points_take`;
  `points.comp` buckets per program, `surface_points__<Program>.comp` writes packed results, and
  `points_resume` continues (`POINTS_MAX` overflow falls back to material row).

### Ground color

- `mirai_ground_color(ctx, world_position, fallback)` (`scene.slang`) samples baked terrain base
  color (`rgb` + coverage `a`; `fallback` where unbaked).
- `ground.odin` (`engine/render.ground_chunk_set`/`remove`) assigns `Settings.ground_chunks` slots
  (`GROUND_TEXELS` texel-centered edges, `GROUND_TABLE` lookup texture). `ground_bake.comp` bakes 1
  stale chunk/frame via upward rays + points stage (`GROUND_MIPS`), waiting while points pipelines
  compile (`ground_programs_ready`) and re-baking on `program_stages_publish`.

### Detail

`//! detail <metres>` hands pixels with footprint > 2x detail to the base row resolve (dither-
fading between 1x and 2x for TAA). Requires `mirai_surface_standard`, no time/view/particle reads,
and no layers/reflectance; nested views always run the program.

### Vertex functions

Declared via `//! vertex [reach <m>|<param>]` + `vertex(Mirai_Vertex_Context, Parameters)`:

- **Single posed mesh (`displace.odin`):** `surface_vertices__<Program>.comp` writes level-0
  current/previous vertices before `Geometry` (refits BLAS like [skinning](scene.md#gpu-skinning),
  runs after skinning; deformables excluded). Dirty-only on transform/param/time change. Timed
  sways (`Pose_Slot.sways`) pause past `Settings.wind_distance` and skip BLAS refit/bounds recompute
  on time-only ticks when `reach` is declared (growing rest cluster boxes by `reach`).
- **Batches (programmable raster):** No pose written. Ready programs take up to
  `VERTEX_PROGRAM_SLOTS` (64) slots (`Gpu_Frame.vertex_programs`), growing cluster/shadow boxes by
  `reach * max_scale`. `raster_programs.comp` compacts per-slot entries for indirect
  `raster_vertices__<Program>.comp` dispatches (0 extra passes when unused); resolve evaluates
  `vertex()` at 3 corners (and previous frame when moving) for motion vectors. Runs after the
  project vertex hook. Rays, rest target, glass/blends, and sun levels whose half-texel exceeds
  `reach` see rest.

## Program pipelines

- Startup builds all mandatory engine, points, vertex, and batch raster pipelines for listed
  programs so frame 1 never falls back to rows; edited programs draw as rows until ready.
- **Optional features (`abi.Render_Feature`: Previews, Debug, Glass, Decals, Nested, Distortion):**
  `Renderer_Desc.later` omits tagged features from startup (`Nested` omitted without nested views;
  `Distortion` always lazy; editor/player defer Previews, Debug, Glass, Decals; shipped games
  start with features listed in `project.RENDER_FEATURES_FILE`). `renderer_feature` compiles on
  first use (Glass/Decals ask ahead when scene instances arrive, only for programs those rows use).
  Every feature pass guards on readiness and skips cleanly on driver refusal (`r.error`).
- **Window vs headless:** Headless/readback (`now`) compiles synchronously. With a window
  (`App_Desc.shown`), startup compiles off the window thread while UI draws progress/Cancel;
  driver-cached (`rhi.pipeline_desc_kept`) pipelines that would otherwise show a stand-in build
  inline (~1 ms), while uncached compiles and work-sparing `optional` variants (`quiet`,
  `unlayered`, `front`) always go to `pipeline_thread` (never stalling window frames and never
  counting in `renderer_pipelines_pending`). Tracer switches never block on worker threads
  (`Pipeline_Job.rays`).
- `renderer_pipelines_pending` counts only stand-in-visible pipelines needed by the last frame;
  thumbnails/captures/impostors wait via `renderer_pipelines_wait`. Requests log to
  `pipeline_log.odin` (`profile.load` with `variants`).

## Program limits

Particle collisions (`mirai_vfx_trace`) read vertex normal + row normal map, not Surface programs.

## LOD

LODs arrive prebuilt from import
([levels](../../mirai-imports/references/imports.md#levels-of-detail)) or
`host.assets_render_geometry_make`; `mesh_add` registers 1 level.

## Material previews and thumbnails

- Material picker renders antialiased spheres inline in UI. `renderer_thumbnail` (orthographic) and
  `renderer_preview` use `studio.slang` and PBR Neutral without touching scene histories.
- `renderer_thumbnail_values` reads unclamped channels for `material.preview.capture`.
- **Impostors (`render/impostor.odin`):** `impostor_capture` renders hemi-octahedral frames
  (`impostor` variant), returns mean transmission, dilates off-thread, and builds mips
  ([foliage](../../mirai-world/references/foliage.md#far-impostor-and-crown)).

## Glass

`transmission` enables glass (`KHR_materials_transmission`/`ior`/`volume`, `render/glass.odin`):

- **Shading:** Draws as blend even when `opaque` (`mask`/`additive` ignore transmission); uses
  `shading_layers` and `shading_through`; reflections read probe gloss (sky without GI).
- Blend and additive materials without transmission respect `two_sided` just like opaque
  surfaces, including after mirroring an instance. The raster culls those back faces in hardware
  (`translucent_cull`: back, or front for a mirroring instance) when every material of the
  instance in that stage is one-sided (solid glass, one-sided blend), except for the solid the
  camera may be in; `fragment_blended` discards the rest.
- **Sheet vs solid:** `thickness == 0` is a two-sided non-refracting sheet; `thickness > 0`
  refracts without ray tracing (closed mesh = slab; open mesh = `sheet_through` relief refraction)
  with Beer-Lambert `attenuation_color`/`attenuation_distance` and `scatter_color`. Screen
  refraction rejects foreground leaks and crossings onto another sheet instance.
- **From inside (`glass_inside.comp`):** Picks smallest `material_solid` box containing or within
  `GLASS_MEDIUM_NEAR` of eye (`GBUFFER_GLASS_EXIT` marks Snell window + TIR); immersed while eye is
  under box top or extension `frame_solid_top` ([water](../../mirai-world/references/water.md)).
  The extension supplies oriented cuts around the eye. The farthest exit starts the wet path,
  even with the surface outside the frustum. When a pane lies on that path, `glass.comp`
  attenuates the background behind it and `glass_inside` handles the segment in front.
- **Layers, air & fog:** Closest layers sample `scene_copy` (rough glass blurs); deeper surfaces
  filter forward. Culling the layers leaves the path through an enclosing medium active.
  `glass.comp` and `translucent.frag` apply aerial perspective (`SLOT_AERIAL`) and view media
  (`SLOT_MEDIA`, split at `SLOT_GLASS_DEPTH` behind/in front of nearest glass).
- TAA reprojects an open, absorbing sheet at its own depth using the previous view. A thin
  pane keeps the background motion. Only one solid medium can enclose the camera per view.
  Forward overflow surfaces have no screen refraction. Glass has no dispersion.

### Glass in rays

`trace_visible` skips `RAY_GLASS`. An ordinary pane casts no shadow. The water plugin can
attenuate light over the known path of a ray with a `medium` hook. A textured light can
project a colored image.

## Limits

No node-based material editor, virtual textures, iridescence, dispersion, or non-glass OpenPBR
transmission. Subsurface is screen-space only (no thin-backlit spread; use diffuse transmission).
[Residency by sampling](#residency-by-sampling) does not track `glass_inside.comp` or extensions.
