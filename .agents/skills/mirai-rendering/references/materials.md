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
  (`Geometry_Refused.values`, `render.instance_values`); a name past the capacity of the entity
  reports `render.material_values`/`render.material_textures` when it is drawn. Layer blocks stay
  populated even at weight 0 so per-instance overrides work.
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
  supplies object pivot, axes and bounds for visibility shading, translucents, overlays,
  coverage and ray hits (each batch instance is its own object).
- **Custom & wet:** `ctx.custom` reads 4 floats/batch instance (`batch_set` `custom`, 0 for scene
  instances). `ctx.wet` (0..1, set via [`instance_wet_set`](views.md#extension-stages)) runs
  `material_wet_apply` (Lagarde "Water drop 3b") after evaluation on non-transmissive lit materials
  (darkens rough dielectrics, lowers roughness, preserves F0).
- **Reflectance** goes directly to lighting. Explicit readers and raster extensions use
  `specular_pack` for both F0 and F90 in the fixed surface layout.

## BRDF

- Lambert + GGX with height-correlated Smith visibility (`|n x h|^2` avoids area-light banding at
  `MIN_ROUGHNESS`) and Schlick Fresnel (`brdf.slang`). Dielectric F0 derives from `specular_ior`
  (>= 1) with specular color/factor; F90 preserves specular factor (including 0).
- OpenPBR albedo scaling (`base_diffuse_share`) weights diffuse and diffuse transmission by
  `1 - max(directional_albedo)` for direct and indirect light.
- Startup `dfg.comp` builds `DFG_TEXTURE` (entry 0) for Kulla-Conty rough-metal multiple
  scattering; `ltc_build` uploads the rectangle-light table into `LTC_TEXTURE` (entry 4). Light
  irradiance is stored divided by pi (specular multiplies by pi; [units](display.md#units));
  emission is luminance in nits.

## Layers (OpenPBR)

`asset.material_layers` sets row `layers` bits. Surface programs add bits for fields written on
`Mirai_Surface` and inherit [subsurface](#subsurface) only through the standard model. With
`//! optional layers` a program adds none: it gives those its material or entity turns on.
The row bit `Unlit` is of the material alone: an unlit material stays unlit under any program, and
a program sets `s.unlit` per point on any material.
`unlit`, `stylized` and `hair` exclude all other layers. The `unlayered` specialization skips
layer shading when no visible surface uses it.
Stack order: fuzz over coat over base via
`shading_layers` (shared by raster, glass, surface shading, GI, and studio).

| Layer | Behavior and shader contract |
| --- | --- |
| Coat | GGX lobe with own normal, roughness, IOR; darkens base, relative IOR below (`material_specular`). |
| Fuzz | Zeltner-Burley-Chiang (2022) LTC + MaterialX adjustments; counted in diffuse filter lobe. |
| Diffuse transmission | Thin-sheet OpenPBR / `KHR_materials_diffuse_transmission`: back lit via inverted Lambert (`shading_back`, `back_irradiance`, back lobe of the direct samples). `LIGHTS_THROUGH` / thin `trace_shadow` crosses masked transmitting sheets only; GI reflects diffuse part only. |
| Anisotropy | Anisotropic GGX on MikkTSpace tangent rotated by `rotation`/map; bent normal for environment (Revie 2011) and `contact.comp`. |
| Subsurface | `weight`, `color` (per-channel radius share), `radius` (m, max `MATERIAL_SUBSURFACE_RADIUS_MAX`); opaque surfaces only; mutually exclusive with diffuse transmission. See [subsurface](#subsurface). |
| Hair | Surface programs set `hair` and world-space `hair_tangent` (root to tip). Marschner R/TT/TRT uses `base_color` pigment, longitudinal `roughness`, `specular_factor` for white R, `hair_backlit` for TT and `hair_scatter` for wrapped fill and probe tint (both 0–1). `occlusion` controls ambient accessibility. |
| Stylized | `Material_Stylized` (`enabled`, `softness`, `shade`); no specular lobe; terminator `saturate(cos / softness) / cos` over Lambert; `indirect_compose` scales indirect by `shade`. |
| Unlit | BSDF = 0; outputs emission (nits or [relative](display.md#exposure-relative-emission)). Base color/opacity still govern coverage. |

### Subsurface

Separable screen-space diffusion (Jimenez et al. 2015) on opaque surfaces (`subsurface.comp`,
`render/subsurface.odin`):

- `vis_lighting.slang` shades `diffuse * (1 - weight)` and writes white Lambert irradiance
  (`shading_lambert` * aerial transmittance) to `t.subsurface[0]`, from the same light walk
  as the base lobe. Two more slices hold RGB radii and the diffuse weights. Negative irradiance
  alpha excludes sky and non-scattering pixels. `subsurface.comp` blurs
  separably by per-channel Gaussian (`sigma = radius / 2` via `frame.footprint`) and adds
  `weight * diffuse * subsurface_kept * spread` so base texture detail stays sharp.
- Edge masks replace off-subsurface or depth-discontinuous taps with center so white furnaces stay
  normalized. Rays, probes, and GI read unspread light.
- A [cinematic shot](../../mirai-gameplay/references/control.md#cameras) with a visible writer
  can use diffusion. `Graphics_Settings.subsurface` selects full taps (High), half the taps over
  the same width (Low), or no diffusion (Off). Gameplay and inspected views skip the pass and
  request no diffusion targets. Nested cameras use the parent shot settings.
- Without diffusion, opaque subsurface pixels use a normalized wrapped cosine for direct diffuse
  light. The radius and its RGB shares control how far the sun reaches past the terminator.
  Extended lights already integrate the part of the emitter above the horizon. The wrap gain
  uses the midpoint of the visible cosine interval when the light straddles it.
  Specular and indirect lobes keep their original response.
- `gpu_material_values` uses the reflected Surface program. A nonzero row weight counts for
  ordinary materials and `Program.standard`. A program starting at `mirai_surface_default` needs
  `Subsurface` in `Program.layers` to request diffusion. Reflection checks `subsurface_weight`
  outside comments and conservatively includes conditional writes.

## Derived graph

`surface_parse` / `surface_graph` (`cook/shaders/surface.odin`, engine-time) derive a dataflow
graph per revision for checks and `material.program.inspect` (source is sole truth; never stored).
Stable IDs follow `Program/function/name` (`#n` from second write) and track bounds, constness,
normalization, tangent provenance, and types against `mirai_material.slang`.

## Indirect composition

`indirect_compose(Shading, Indirect)` (`brdf.slang`) is the single indirect formula across
composite, overlays, glass, and studio previews (`indirect_lobes` reads the probe volume once per
lobe with DFG multiple scattering, Lagarde-de Rousiers specular occlusion, and `occlusion_bounced`
diffuse AO; the contact points add the [cone occlusion](gi.md#contact-occlusion)). Reflections stay
soft from DDGI probes (no mirror-sharp SSR; explicit mirrors use `plugins/portals` or
`use_background`).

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
  repeat anisotropic sampler. Visibility shading biases mip by `log2(render / output)`. The index
  is `TEXTURE_RESERVED + handle - 1` (0 = DFG, then air, then LTC;
  [table](rhi.md#bindings-and-texture-table)).

## Residency by sampling

Asset textures stream only sampled mips (`render/texture_residency.odin`,
`host/assets_streaming.odin`); runtime/shared/extension textures keep uploaded levels.

- **Feedback (`MIRAI_TEXTURE_FEEDBACK`):** visibility shading (rotating every
  `TEXTURE_FEEDBACK_TURNS` frames, quiet on off turns), forward meshes, the glass layer, probes,
  and material points write wave-atomic min mip (raster derivatives + bias, ray cones).
  `mirai_sample_texture_level`/`mirai_texture_size` pin all mips; `mirai_load_texture` skips
  feedback. UI images report the half-size gradients of their four taps once per pixel.
  Particles, sky, and UI material previews skip feedback. Only sources with multiple levels
  need feedback, including when just the last mip is resident. Readbacks stop at the last such
  handle. With none, the renderer skips recording, readback and waits for feedback.
- **Demand (`texture_demand`):** whoever binds a texture for a shader that reports nothing (sky
  images, water maps, displaced terrain, `flipbook_motion`) demands its level every frame. UI
  images demand theirs too and leave the level to their feedback. When even tails overflow, what
  the last frame demanded gives its tail up last. `engine.status` with `detail` lists
  `textures.streams` (`top`, `target`, `levels`, `shown`, `pinned`).
- **Hysteresis & streaming:** Promotions apply immediately; demotions wait
  at least `TEXTURE_FEEDBACK_FRAMES` at `TEXTURE_KEEP_LEVELS` (1.25x) coarser. With GI, allow
  a sweep at the reserved probe budget (up to 512 frames). Levels are bounded by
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
  `sign * cross(normal, tangent)` (mirrored instances flip sign). One-sided smooth normals clamp
  to the silhouette. Only materials visible from both sides turn the frame with
  `fragment_turned`. Two-sided cards with nearly
  coplanar normals keep authored direction on both faces (stable grass in wind).
- **Specular AA:** Widens roughness by normal variance (Tokuyoshi-Kaplanyan); 2x2 direct-light
  points widen by block spread to prevent jitter flicker. `vis_shade` widens base and coat
  (`fragment_widen`), each by the larger of the triangle's normal gradients and, in 8x8 tiles, the
  steps of its final normal to the pixels beside and below in its 2x2 quad (`quad_step`, quad
  shuffles under `DerivativeGroupLinearKHR`, no group memory). A step counts by the geometry alone:
  on the plane of the triangle, whose neighbor's faces the same way, of one instance and material
  (and for coat, only when both pixels carry a coat). Never gate it by the shading normals: opposite
  sides of a steep bump are the worst fireflies. Loose pixels of mixed tiles, and devices without
  [`compute_quads`](rhi.md), have only the gradients.

## Alpha

- **Mask (`mask`):** Coverage is `opacity * mask_map.a` (or `base_color.a`) vs `alpha_cutoff`,
  discarded everywhere (visibility, shadows, outlines, rays). A program that writes `s.alpha`
  (`Program.coverage`) replaces it in the view and the sun maps: its clusters take a raster bin of
  their own (`mask_program_slot`, up to `MASK_PROGRAM_SLOTS` programs in a scene; past them the mask
  map cuts), drawn by `vis_raster__<Program>_tested` and `shadow_map__<Program>_tested`
  (`program_mask.slang`). Those give it place, eye, uvs, vertex color, object and the interpolated
  normal, without the normal map or the mesh tangent. Rays, probes and selection outlines never run
  it: they cut by the mask map (or opacity alone), so give such a material a mask map that
  approximates its program where that shows. Only `Gpu_Instance.tested` slots pay for mask reads;
  native BLAS isolates tested slots.
- **Blend (`blend`):** Drawn forward, back-to-front with the additive blends on each side of the
  [glass](#glass) layer and the water, by `Translucent_Lit` (`translucent.frag` with constant
  `lit`): sun from the maps, local lights unshadowed, probes, fog and its own way through water, no
  ray. It covers what the water behind it scatters and adds that of the water in front
  (`medium_scattered`). An instance whose blends are all `unlit` materials draws with the unlit base
  stage, as additive ones; `s.unlit` of a program alone keeps the lit one. It takes no layer, scene
  copy or `glass_points`. The `Blend` stage of extensions comes after the forward blends of its
  side: smoke behind a pane of glass stays behind it, smoke behind a lit blend shows over it. Skips
  casting, visibility writes and bounces.
- **Additive (`additive`):** Forward pipeline writing alpha 0 (order-independent, feeds
  `Targets.reactive`, ignores `transmission`) that sends emission x coverage alone, unlit: the base
  `translucent.frag` has no lighting, so a program compiles no lighting for it.
  Blends that only reflect light (`blend_lost`: no emission, additive, unlit, program, medium or
  water) fade out from 4 to 2 times `instance_min_pixels` and are left out past
  `Media_Visibility.faint`, where the fog around the eye leaves 1 % of them.
  Blended batch slots enter `batches_translucent` per instance. Glass draws them individually.
  `translucency_in_frustum` also counts draw capacity and checks for diffuse back lighting.
  One program takes a single draw. Several programs reserve at most one per mesh slot.
- **Decal (`decal`):** Modifies receiver surface before lighting ([decals](#decals)); excluded from
  visibility raster, shadows, rays, and glass.

## Decals

`render/decals.odin`, `cluster_draws.comp`, `decal.vert`/`frag`, `include/decal_buffer.slang`:

- `Material_Info.decal` chooses `writes` (`Color`, `Normal`, `Surface`, `Emission`) and 16-bit
  `order`; coverage is `opacity * alpha` (program-writable).
- `Scene_State.decals` sorts `(order, program, instance, slot)` once on change (identical across
  views; each view lists the clusters of the decal slot that show, `Cluster_Pick.Decal`, into
  multi-draws per program).
- Draws against `t.depth` after the depth pyramid (`Greater_Equal`, no write, vertex bias
  `DECAL_SLACK` px). `Targets.decals` holds premultiplied color, normal and surface slices of
  `RGBA8_Srgb` (`decal_normal.slang` encodes the turn of the normal), or four of `RGBA16_Float`
  while a visible decal emits: `vis_shade.comp` has one slot for them, so they share a format.
  The first pass of a view clears them. `decal_apply` runs during visibility shading. Nested
  views skip decals.
- Without a potential writer in the camera frustum or a `Decal` stage, skip the pass and
  specialize compute shading without `decals`. The heap retains space across camera moves
  until the last corresponding writer leaves the scene.
- **Projected into a box** (`render/projected_decals.odin`): `frame_projected_decals` gives the
  boxes of a frame in order. Each view keeps those in its frustum (none: no pass) and
  `decal_tiles.comp` lists them for each 16x16 tile by its nearest and farthest depth.
  `projected_decals.slang` blends them over the mesh decals inside `vis_shade.comp`, with the
  position, normal and gradients of the triangle and no target. Rows and lists go after the bins
  in `Visibility_Shading.list`, since the stage uses 31 of its 32 slots and a vertex hook the
  other. A view draws `PROJECTED_DECALS_MAX`; the lower ones past it go
  (`Stats.projected_decals_dropped`).
- **Limits:** invisible to rays, probes, glass, and forward surfaces (impostors, mesh
  particles); omitted from far meshes (`mirai scene check` warns).

## Ray hits

Probes and glass evaluate base color, metallic-roughness, emission, normal maps, and Surface
programs at ray-cone LOD (light-gathering rays skip lamp emission; past bounce 1 surfaces are
diffuse).

## Surface programs in rays and raster

No engine stage evaluates a Surface program except `//! per surface program` stages
([programs](shaders.md#programs-and-stages)):

- **Direct visibility** uses three dispatches in `vis_bin.comp` to count, prefix and scatter.
  Each complete 8x8 tile of one program takes one word. Mixed tiles and clipped edges pack
  individual coordinates, at most one word per pixel plus five words per program. Each
  indirect dispatch of `vis_shade__<Program>.comp` owns disjoint pixels. Only texture feedback
  updates use shared atomics. The default program shades rows and sky. Without other programs
  or imported pixels, one dispatch covers the screen without allocating a list.
- `scene_active_programs_update` unions poses, row overrides, inherited normal maps, anisotropy
  and far mesh surfaces over active instances and batches. Without any of those inputs, compute
  shading can specialize `MIRAI_SIMPLE_INPUTS`. Explicit UV and tangent reads
  still follow program reflection. Batch hooks reuse moved positions when cached.
  On overflow only uncached corners reconstruct them from their rest positions.
- **Gradients** come from the triangle at the pixel and its two footprint axes. Plain UV
  samples use UV0 gradients scaled by the mip bias in compute. If both gradients vanish,
  they use the world footprint at one repeat per metre. For exact filtering after transforms,
  use `mirai_uv0(ctx)`, `mirai_uv1(ctx)` or `mirai_world_position(ctx)` and keep the dual through
  the transform, or pass explicit gradients.
- **Raster** uses per-program fragments for forward mesh particles.
  The cluster cull packs the program id, tangent and sidedness decisions
  and instance row offset into `visible_program_word`. Decode the id before indexing program
  tables. Glass, translucents, overlays, and blended highlights bind per program.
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
  sways (`Pose_Slot.sways`) pause past `Settings.deformation_distance` (`frame.cut.w`). Disabling
  ambient wind clears its motion once, including frozen poses. Other timed motion and its sun
  shadows keep the detail radius. Time-only ticks skip BLAS refit and, with declared `reach`,
  reuse the rest cluster boxes grown by that amount. With no ray, GI, nested view or sun
  shadow consumer, swaying poses outside every eye's padded side planes also pause. The
  first frame back evaluates at the current time and resets motion history.
- **Batch vertex hooks:** `raster_vertices.comp` saves moved world positions in a bounded
  stream indexed by visible cluster and local vertex. A temporal view also saves previous
  positions. Overflow and programs that can change other vertex attributes use the same
  vertex evaluation at resolve. No hook in the project means no stream.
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
- **Pipeline keys (`render/pipeline_keys.odin`, `host/pipeline_keys.odin`):** Runs record the
  device-independent keys they bound (stage, slot tracer, Surface program, constant names, or an
  extension's `Stage_Pipeline_Desc` fields; one text line each with the unix day last bound) to
  `.mirai/cache/pipelines.keys` (`project.PIPELINE_KEYS_CACHE`), merged when a load becomes
  resident, at teardown and on a quit mid-compile; keys unbound for `PIPELINE_KEY_DAYS` expire.
  `Renderer_Desc.pipeline_keys` starts with the stage variants and program raster pipelines the
  keys name (each with the stage it is drawn for), then asks the threads ahead for keyed
  extension stages and later features (not Previews/Debug; `feature_ask` adds their keyed
  variants). It asks them once every startup build is taken (`Start_Ahead`, `pipeline_ahead_ask`),
  with the tracer it makes, so they fill the cores its last compiles leave; both share
  `Pipeline_Thread.memory`. Settled on the other tracer, the features are asked again
  (`pipeline_ahead_settle`). `MIRAI_PIPELINE_KEYS_PATH` (`project.PIPELINE_KEYS_PATH_ENV`) names the
  one list a run reads and writes; a missing file starts without one. Generic stages reached only
  via `pipeline_of` (`pipeline_deferrable`) that no key holds go to `pipeline_thread` last
  (`Pipeline_Asker.Deferred`): they start only while no other job waits or compiles, unless a frame
  needs one. A pass that takes one not yet made waits; one falling back to it waits for its own
  variant (`pipeline_stand_in`). Without a valid list startup is unchanged; stale keys are skipped
  and a corrupt list is ignored with a warning.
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
- **From inside (`glass_inside`):** Picks smallest `material_solid` box containing or within
  `GLASS_MEDIUM_NEAR` of eye (`LAYER_TAG_EXIT` marks Snell window + TIR); immersed while eye is
  under box top or extension `frame_solid_top` ([water](../../mirai-world/references/water.md)).
  The extension supplies oriented cuts around the eye. The farthest exit starts the wet path,
  even with the surface outside the frustum. When a pane lies on that path, `glass.comp`
  attenuates the background behind it and `glass_inside` handles the segment in front.
  At the exit, zero transmission at maximum distance skips the reflected probe lookup.
  Local in-scattering and the refracted view still contribute. The exit filters the view by the
  transmission and base color of the material, but for a row with `Material_Desc.clear_exit`
  (`surface_exit`), which loses only what Fresnel reflects.
- **Passes of a layer (`render/water.odin`):** The nearest glass and the nearest
  [water](#water) are two layers drawn by the same passes, without a G-buffer. `layer_depth.frag`
  writes a Z and the linear depth, whose last bits say which solid the surface is of
  (`Pass.solids`: the waters, the medium and the nearest open solids of glass) and whether the view
  leaves it (`layer_tagged`); a pane or any other closed solid is `LAYER_NONE`. `layer.frag` tests
  that Z as `Equal` and lights each pixel once, forward, over a copy of the image.
- **Light of a layer:** `layer.frag` lights the sun and emission per pixel. `layer_points.frag`
  draws the material at one point of each 2x2 pixels, whose lobes widen by its derivatives, and
  `layer_light.comp` gives each point the local and extension lights, over its reflectance, and the
  probes as incoming light (`glass_probes_read`: irradiance whatever the point diffuses, specular
  with its sky share). Both are skipped while nothing gives the points light (`params.points`). Each
  pixel takes the points around it on its surface by depth (`layer_points_at`) and reflects their
  probe light by its own lobes, with the sky share along its own direction (`probe_specular`), so
  foam and crest glints stay per pixel. A coat, diffuse back transmission or no point on its surface
  reads the volume at the pixel. With sun maps and no diffuse back transmission, fronts
  use the same filtered sunlight without a ray query (`glass_mapped`).
- **Air & fog:** The glass past its layer filters and lights forward (`Glass_Filter`,
  `Translucent_Lit`), so panes that overlap still tint and reflect, without refraction. Culling the
  layer leaves the path through an enclosing medium active. Each new snapshot refreshes all levels
  the shader can read, since the coat and normal variation can widen a smooth material's lobe.
  `glass.comp` and `translucent.frag` apply aerial perspective (`SLOT_AERIAL`) and view media
  (`SLOT_MEDIA`). Fog splits at the nearest glass. Blended effects use the water path to their own
  layer, so the depth of an opaque wall cannot dim a nearer particle. With something blended in
  water (`Pass.wet_blend`), the scene copy preserves the raw background. A transient target holds
  the filtered background during blending, then the contribution of the blends. Rear distortion
  takes its own copy while the water needs the original. The refracted taps carry the effects with
  the same depth rejection as the background.
- TAA reprojects an open, absorbing sheet at its own depth using the previous view. A thin
  pane keeps the background motion. Only one solid medium can enclose the camera per view.
  Forward overflow surfaces have no screen refraction. Glass has no dispersion.

### Water

The surfaces an extension marks with `Instance_Desc.water`, open meshes of one solid glass
(`Translucent.water`), have a [layer](#glass) of their own; any other solid keeps that of the glass.
A pixel shows the nearest one alone, without overflow.

- **Order with glass:** The water goes first and the glass layer over it: `layer_shows` leaves out
  of that layer what is behind the water, so the depth of each pixel of it is of glass in front, and
  a window shows the water behind it bent and blurred. Glass behind the water is overflow of the
  pass that draws it (`Glass_Filter`, `Translucent_Lit`), tinted and lit without refraction, with
  its own way through the water (`blends_wet`). Forward blends and the `Blend` stage run before the
  layer they are behind. `water_may_cover` spares the overflow while no glass lies behind.
- Dry rooms take their part out of the wet way (`wet_path`).
- **Constants of `layer.frag` matter:** a fragment that holds the material, the read of the probe
  volume and the view from inside costs twice as much on Apple GPUs without running them. Lamps are
  in the compute pass for the same reason.
- One water shows at a pixel: a crest or a lake behind the nearest surface does not. Past
  `LAYER_SOLIDS_MAX - 1` (15) the farthest ones go to the glass layer.

### Glass in rays

Scene rays skip fully blended instances. An ordinary pane casts no shadow. The water plugin can
attenuate light over the known path of a ray with a `medium` hook. A textured light can
project a colored image.

## Limits

No node-based material editor, virtual textures, iridescence, dispersion, or non-glass OpenPBR
transmission. Subsurface is screen-space only (no thin-backlit spread; use diffuse transmission).
[Residency by sampling](#residency-by-sampling) does not track `glass.comp` or extensions.
