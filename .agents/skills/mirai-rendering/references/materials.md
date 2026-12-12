# Materials and textures

OpenPBR 1.1 model: glTF 2.0 metallic-roughness base with optional [layers](#layers-openpbr)
(coat, fuzz, specular anisotropy, diffuse transmission, subsurface), a stylized mode and an
unlit mode.

## Material row

- **Schema:** `asset.Material_Info` is the single schema; `render.Material_Desc` embeds it and
  adds resolved `textures`, `program_id`, and `custom_params`. Shaders get indices, modes, and
  defaults from the [generated schema](shaders.md#compilation).
- **GPU row (`Gpu_Material_Row`):** Layer blocks are read only when their `layers` bit is set.
  The shader writes `row` with the index used to read it; CPU leaves `row` at 0.
- Textures follow glTF channels (+Y tangent-space normals) and multiply their paired scalars.
  Row 0 is the default material; the Plane shape uses a `two_sided` default row.
- **Overlays (`overlay.frag.slang`):** Drawn over an instance's opaque base with the same mesh.
  `Alpha` covers lit; `Additive` adds light; `Multiply` filters base color unlit (independent of
  lighting and exposure).
- **Generated materials:** `host.assets_material_generate` (and `engine/render.procedural_material`)
  make rows from `Material_Info` at run time, kept in place by `assets_material_regenerate`.
- Instances may override all mesh materials with one row (`meta.y`), any slot of their mesh
  with a row of its own, tint base color, and add emission; material-less objects use row 0
  tinted.
- **Components (`engine/render`).** The mesh owns its materials, one a slot (up to
  `asset.MESH_MAX_SLOTS`). `Mesh_Renderer.material` replaces all of them (a shape shows it);
  the optional `Material_Slots.materials[slot]` replaces one slot. `slot_material` resolves a
  slot (slot's, renderer's, mesh's) and `mesh_instance` turns them into `Instance_Desc.material`
  and `slot_materials`; the cook reads both by name (`cook/far`, `cook/build/program_uses`).
- **What an instance alone shows (`Gpu_Instance.material_values`).** One optional block of the
  index pool per instance, written by `instance_own_give`: header (`INSTANCE_VALUES_HEADER`
  words: row and slot counts, fade, tint, emission), a word per slot up to the last one it
  overrides (row + 1, 0 inherits; any of the `asset.MESH_MAX_SLOTS`), then the rows it shows
  otherwise. An untinted instance with the materials of its mesh has no block (0) and costs no
  word. A batch row holds one for its `Batch_Desc.tint` and `slot_materials`. Shaders read it
  via `material_of` (slots), `instance_tint`, `instance_emission`; the CPU via `instance_own`,
  `instance_slots`. A block that finds no room in the pool is refused whole
  (`Geometry_Refused.values`, `Stats.problem`): the instance keeps what it held, and
  `render_sync` reports the world problem `render.instance_values` (`scene_values_refused`), so
  `engine.diagnostics`, `scene.audit` and `play.audit` list it beside `engine.status`
  `renderer_problem`.
- **Per-instance values (`Instance_Material_Values`, `Material_Values`, `Material_Live`):**
  `instance_material_values_hold` diffs `gpu_material` once on CPU and the block stores the
  changed row/layer/parameter words. Shaders read via `material_row`, `material_layers`,
  `material_parameters` (previews set `MIRAI_NO_INSTANCES` and skip the pool). Layer blocks stay
  populated even at weight 0 so instance overrides work.
- **Fade (`Instance_Material_Values.fade`):** Scales opacity on blended rows. Opaque/masked rows
  stay out of blend passes: raster dithers pixels via `fade_pixel_left` (bit-reversed temporal
  phase, TAA resolves smoothly), shadows use fixed thresholds, rays use direction-hashed
  `ray_fade_left`. Fade 1 is culled; fading slots are tested like masked; alpha-changing
  overrides reclassify instances (`instance_alpha`, `instance_material`).

```odin
// Override a Surface parameter, a standard field, or fade per entity (engine/render).
if live := erender.material_live(lives, entity); live != nil {
    erender.material_value(live, "progress", {0.5, 0, 0, 0}, slot = 0)
    erender.material_value(live, "roughness", {0.25, 0, 0, 0}, slot = 0)
}
// Persistent authored values (color.a drives fade; 1 - alpha -> fade):
values.color = {1, 0.8, 0.8, 0.5}
erender.material_texture(&values, base.name_hash("maps.mask"), 0, mask_tex_id)
```

## Evaluation

- Common PBR and Surface programs share `material_standard`; programs extend it with
  `mirai_surface_standard(ctx)`. Programs omitting it replace PBR values and neither load nor
  sample standard maps (`Program.standard`), while keeping `ctx.normal`, parameter textures,
  position, UV0/UV1, time, and LOD.
- **Vertex color:** Common PBR multiplies base color; programs read `ctx.vertex_color` (white if
  absent) and decide (`material_vertex_tint`). Instance tint multiplies both; `uniform_color`
  skips only the vertex-color multiply. The color of a particle is `ctx.particle_color`, never
  `vertex_color`.
- **Object space:** `material_context_instance` supplies pivot, orthogonal scaled axes, and
  bounds (`mirai_object_point` divides by squared axis lengths); previews/extensions use world
  space. Vertex color and object match across G-buffer, translucents, overlays, coverage, and
  ray hits; each batch instance is its own object.
- **Custom (`ctx.custom`):** four numbers per instance of a batch (`batch_set` `custom`,
  `Instances` lists), 4 pool words each named by `Instance.custom` (row: first instance; 0 none);
  zero for scene instances and outside instances. Vertex programs run per scene instance and do
  not get it.
- **Wet (`ctx.wet`, 0..1):** Set per instance via [`instance_wet_set`](views.md#extension-stages)
  (0 without instance or in batches). `material_wet_apply` (Lagarde "Water drop 3b") runs after
  evaluation on all non-transmissive, lit materials: darkens rough dielectrics and lowers
  roughness while keeping F0. Programs read `ctx.wet` only to add effects.
- Masked coverage reads only opacity and mask map, program or not ([alpha](#alpha)).
- Non-default F0/F90 instances are cached; the reflectance target allocates lazily and is used
  only while such a box lies in the view or a nested frustum ([G-buffer](frame-graph.md#passes)).
  A specular factor of 0 (no dielectric specular) is not such a departure: the resolve sets
  `GBUFFER_SPECULAR_NONE` in the normal target and readers take F0 = base color x metallic,
  F90 = metallic in every variant. A program departs (`Program.reflectance`) only if it names
  `specular_color` or `specular_ior`, or sets `specular_factor` to anything but a literal 0.

## BRDF

- Lambert + GGX with height-correlated Smith visibility and Schlick Fresnel (`brdf.slang`). Uses
  `|n × h|²` for `1 − (n·h)²` to avoid area-light banding at `MIN_ROUGHNESS` (higher for point
  lights).
- Dielectric `F0` derives from `IOR >= 1` (`specular_ior`) with specular color/factor; metals use
  base color. `F90` preserves specular factor (including 0).
- OpenPBR albedo scaling (`base_diffuse_share`): diffuse and diffuse transmission receive
  `1 − max(directional_albedo)` of the base specular lobe for both direct and indirect light.
- **DFG table:** Integrated at startup by `dfg.comp` into `DFG_TEXTURE` (entry 0); restores
  Kulla-Conty multiple scattering on rough metals.
- **Units:** Light irradiance is stored divided by π (specular lobe multiplies by π;
  [units](display.md#units)). Emission is luminance in nits.

## Layers (OpenPBR)

- `asset.material_layers` sets row `layers` bits; Surface programs add bits for fields written
  on `Mirai_Surface`. `unlit` and `stylized` exclude all other layers. Layers only enable the
  [layers target](frame-graph.md) while visible; they never change scene lighting mode.
- **Thin transmission:** a diffuse transmission alone on a surface of default or no reflectance
  (`instance_alpha`: `transmits`, not `layered`) needs no layers target: the resolve without it
  writes color and weight to the reflectance target and sets `GBUFFER_TRANSMISSION_THIN`;
  readers take f0 from albedo and metallic. `p.transmits` keeps the back-side passes on.
- **Stack order:** Fuzz over coat over base via albedo scaling (`shading_layers` prepares once
  for raster, `glass_shading`, `surface_shading`, GI, and studio; `shading_lobes` and
  `indirect_compose` match).

| Layer | Behavior and shader contract |
| --- | --- |
| Coat | GGX lobe with own normal, roughness, IOR; darkens base, relative IOR below (`material_specular`). |
| Fuzz | Zeltner-Burley-Chiang (2022) LTC + MaterialX adjustments; counted in diffuse filter lobe. |
| Diffuse transmission | Thin-sheet OpenPBR / `KHR_materials_diffuse_transmission`: back lit via inverted Lambert (`shading_back`, `back_irradiance`, `direct_lighting` rays). `LIGHTS_THROUGH` / `trace_through` crosses masked transmitting sheets only; GI reflects diffuse part only. |
| Anisotropy | Anisotropic GGX on MikkTSpace tangent rotated by `rotation`/map; bent normal for environment (Revie 2011), also in the probe light `contact_light.comp` gathers. |
| Subsurface | `weight`, `color` (share of `radius` per channel), `radius` (m, up to `MATERIAL_SUBSURFACE_RADIUS_MAX`); maps `subsurface` (a), `subsurface_radius` (r). Opaque G-buffer only; excludes diffuse transmission (same layer bits). See [subsurface](#subsurface). |
| Stylized | `Material_Stylized` (`enabled`, `softness`, `shade`); programs `s.stylized`, `stylized_softness`, `stylized_shade`. No specular lobe (`shading_layers`); each light by `stylized_terminator`: `saturate(cos / softness) / cos` over Lambert (1 is Lambert, toward 0 a hard edge, the lit side flat); shadows of maps and rays as they fall; `indirect_compose` and `sample_albedo` take the light around by `shade`. Layers target: softness and shade alone (8 bits each); material points keep them in the coat words. |
| Unlit | BSDF = 0 everywhere; outputs emission (nits or [relative](display.md#exposure-relative-emission)). Base color/opacity still govern coverage. |

- **Stylized focal test:** `material_stylized_takes_the_sun_whole_and_the_sky_by_its_shade`
  (row and program `Painted` of `render/testdata`, unlit alongside).
- **Zero-cost when unused:** `direct`, `contact_light` and `composite` run `unlayered`
  (`MIRAI_GBUFFER_NO_LAYERS`) when no layered instance is visible. Glass uses its `layers` variant
  of `glass_layer` only when layered glass is in view.

### Subsurface

Separable screen-space diffusion (Jimenez et al. 2015) of the opaque scene (`subsurface.comp`,
`render/subsurface.odin`):

- `direct_filter` and `composite` light a pixel with the subsurface layer by `diffuse * (1 -
  weight)` and leave in `t.subsurface[0]` the light a white Lambert reflector takes there
  (`shading_lambert`), times what the air keeps; `subsurface.comp` spreads it across then down by a
  Gaussian per channel (sigma = radius / 2, in pixels by `frame.footprint`) and adds
  `weight * diffuse * subsurface_kept * spread`: base color after the spread, texture detail sharp.
- Taps off the subsurface or across a step of distance wider than the radius stand for the center
  (edge mask; weights stay normalized, so a white furnace stays white). Rays, probes and GI read
  the unspread light of each point.
- **Zero-cost:** `Reflective_Instance.subsurface` -> `Pass.subsurface`; without it in the frustum
  (or under an inspection mode) the passes run `unscattered` (`MIRAI_NO_SUBSURFACE`), no subsurface
  pass is recorded and its targets are not made. Nested views do not turn it on.
- G-buffer: the layers target keeps the weight in the diffuse transmission slot and a 5-bit log
  radius per channel in its color slot (`subsurface_radius_code`).
- **Focal tests:** `material_subsurface_keeps_a_white_furnace`,
  `material_subsurface_spreads_light_over_the_terminator`,
  `material_subsurface_costs_nothing_while_none_is_in_sight`,
  `material_anisotropy_keeps_its_bent_reflection_with_the_probe_volume`; CPU:
  `material_problem_names_the_value_out_of_its_range` (`asset`).

## Derived graph

`surface_parse` and `surface_graph` (`cook/shaders/surface.odin`, engine-time) derive a dataflow
graph per revision for checks and `material.program.inspect`. Source is the sole truth; the
graph is never stored or edited.

- Nodes cover `ctx.*`, parameters, constants, texture reads, variable/surface writes, calls,
  control flow, and opaque `code` blocks (`switch`).
- **Stable IDs:** `Program/function/name` with `#n` from the second write
  (`Ocean/evaluate/out.base_color#2`), re-resolved to lines per revision.
- Tracks value bounds/constness/normalization/tangent provenance and `Graph_Node.type` against
  `mirai_material.slang`.

## Indirect composition

`indirect_compose(Shading, Indirect)` (`brdf.slang`) is the single indirect-light formula across
composite, overlays, glass, and studio previews.

- `indirect_lobes` (`scene.slang`) reads the probe volume once per requested lobe; specular uses
  the DFG table with multiple scattering and Lagarde-de Rousiers specular occlusion.
- Reflections are never sharp images: the probes' gloss (or the gathered sky without GI), so a
  mirror shows soft light and color, not clouds or props ([GI](gi.md#probe-volume)); sharp
  ones are portals/mirrors and a `use_background` background.
- Material ambient occlusion applies `occlusion_bounced` (Jimenez et al. 2016) to diffuse.

## Textures

- `.tex` files carry pre-built mips in final format (`cook/textures`,
  [imports](../../mirai-imports/references/imports.md#textures-cooktextures)); `host` uploads
  sampled levels via `texture_add_data`, starting at the first level `<= texture_max_size`.
- `texture_add` generates mips on CPU for runtime RGBA8 pixels; `texture_image` replaces pixels.

| Format | Use | Fallback without `Features.texture_bc` |
| --- | --- | --- |
| BC7 / BC1 | Color & alpha data / opaque data | Decoded to RGBA8 on CPU by `host` |
| BC5 / BC6H | Normals (Z rebuilt in shader) / HDR | Decoded to RGBA8 / RGBA16F on CPU |
| RGBA8 / RGBA16 / RGBA16F | Uncompressed color / data / HDR | Uploaded directly |

- **Arrays and cubes:** Uploaded whole via `texture_add_data` (`Texture_Data.layers`, `cube`),
  no streaming. The 2D texture table shows default white in their slot; materials, parameters,
  UI, decals, and sky receive `Unsupported` (`assets_texture_image`). No pass samples them yet.
- **Pool:** `texture_pool_megabytes` minus [texture view](views.md#texture-views) targets
  (`Stats.view_target_bytes`). Oversized non-streaming textures drop largest levels
  (`textures_reduced`). `host.assets_textures_reload` (called by `graphics_apply`) reloads
  affected textures smallest-to-largest when size, pool, or compression changes.
- **Filtering & table:** Shared trilinear repeat anisotropic sampler; G-buffer biases by
  `log2(render / output)` for TAA scaling. Capacity is `texture_capacity` minus
  `TEXTURE_RESERVED` (DFG + air); index is `TEXTURE_RESERVED + handle - 1`
  (`texture_index`, [table](rhi.md#bindings-and-texture-table)).

## Residency by sampling

Asset textures stream only sampled mips (`render/texture_residency.odin`,
`host/assets_streaming.odin`). Runtime/shared/extension textures keep uploaded levels.

- **Source:** `Texture_Data.source` and `level` link streamed mips back to `.tex`.
- **Feedback (`MIRAI_TEXTURE_FEEDBACK`):** G-buffer resolve (including nested views/programs),
  extension `Gbuffer`, glass layers, probes, and material points record per-texture
  atomic-min finest mip (one atomic per wave, helper lanes ignored; raster uses anisotropic
  derivatives + bias, rays use ray cones). `mirai_sample_texture_level` and `mirai_texture_size`
  pin all mips; `mirai_load_texture` skips feedback.
- **Cadence:** Runs on window frames and `Frame_Desc.streamed` offscreen frames. Programs and
  standard resolve rotate feedback every `TEXTURE_FEEDBACK_TURNS` frames (other turns run the
  `quiet` pipeline without recording). Mesh decals report it; projected decals, particles, sky,
  and UI do not.
- **Hysteresis & budget:** Promotions apply immediately; demotions wait `TEXTURE_FEEDBACK_FRAMES`
  at `TEXTURE_KEEP_LEVELS` (1.25 times) coarser, bounded by `texture_max_size` and
  `TEXTURE_TAIL`. Unseen textures keep levels until pool pressure evicts them first, then
  farthest sampled ones (`texture_targets`, `textures_reduced`, `textures_pending`).
- **Streaming transaction:** `textures_update` runs between frames when feedback/pool/textures
  change. `app_textures_stream` (`app_frame_begin`) reads up to `TEXTURE_READS` mip ranges in
  jobs ([texture ranges](../../mirai-assets/references/kinds.md#texture),
  [load budget](../../mirai-core/references/host.md#loaded-assets)) and submits via
  `texture_levels_queue` (stale `stamp` dropped; `texture_stream_stop` halts missing files).
  Read priority rises by one mip per `TEXTURE_UPLOADS` missed opportunities. Rotate the
  first upload slot after each turn, and defer rows that would exceed the remaining bytes.
  Up to `TEXTURE_UPLOADS` textures stage rows within `UPLOAD_FRAME_BYTES` (shared with
  [geometry streaming](scene.md#geometry-over-several-frames)), copy resident mips on GPU, and
  swap atomically via `texture_uploads_install` (same handle/rows). `textures_shrink` copies on
  GPU without disk reads. Section loads and `texture_add_over_frames` enter at `TEXTURE_TAIL`
  first, never showing half mips.
- Single-layer BC chains starting above `TEXTURE_TAIL` may upload in field planes staged within
  the upload budget and reassembled by compute into scratch. Smaller chains, CPU readers and
  layered textures join planes on load. Both paths preserve the encoded blocks.

## Normal maps and specular antialiasing

- **MikkTSpace (`tangent_frame_normal` in `scene.slang`):** Interpolated unnormalized normal and
  tangent with `sign * cross(normal, tangent)` (mirrored instances flip sign; back faces flip
  frame; facing uses interpolated normal, not winding, via `fragment_turned`). Runtime meshes
  can supply `Mesh_Generate_Options.tangents`. Normal map UV transform rotates/mirrors RG
  without scale (`material_map_normal`); away-facing normals clamp to the silhouette.
- **Specular AA:** Widens roughness by normal variance (Tokuyoshi-Kaplanyan). 2x2 direct-light
  points widen by block spread to prevent jitter flicker.

## Alpha

- **Mask (`mask`):** Coverage is `opacity * mask_map.a` (or `base_color` alpha if `maps.mask` is
  unset) vs `alpha_cutoff`; discarded everywhere (visibility, shadows, outlines, rays). Programs
  cannot control mask coverage: writing alpha on a masked material raises asset error `Coverage`
  (`engine.diagnostics`). Instances override masks via `maps.mask` in `Material_Values`. Only
  tested slots and fading instances pay for mask reads (`Gpu_Instance.tested`); native BLAS
  keeps tested mesh slots in separate geometry. Masked mips preserve alpha-test coverage ratio.
- **Blend (`blend`):** Drawn forward premultiplied over the lit scene; all contributions weight
  by `alpha`, with `1 - alpha` background passing through. Casts no shadows and skips G-buffer and
  bounces.
- **Additive (`additive`):** Routed as a blend everywhere (`asset.alpha_blended`,
  `material_blended`): the same forward draw, its light weighted by `alpha`, written with an
  alpha of 0 so the premultiplied target keeps the whole background (no sort dependency, one
  pipeline for both). Its coverage goes to `Targets.reactive` for TAA. Never glass: its row keeps
  no `transmission`. Previews and thumbnails show it as a blend. An unlit additive look (glows,
  magic, discs) is this mode with a program that sets `s.unlit` and writes emission (or the
  `Unlit` layer): no flag of its own. Batches (and `engine/render.Instances`) draw blended slots
  forward: each drawn batch with a forward blend (`Batch_Record.blended`, counted in
  `Batch_State.blended`) adds one entry per instance (index past the scene's, by its slot) to
  the view's sorted list (`batches_translucent` in `glass_visible`), with cull distance and
  frustum per instance; its mesh is listed for whole draws. Glass is never drawn by a batch.
- **Decal (`decal`):** Changes the surface under it before it is lit ([decals](#decals)); out of
  the visibility raster, shadow maps and rays like a blend (`material_apart`, `alpha_apart`), but
  never lit itself. Never glass. Previews and thumbnails show it as a blend.

## Decals

`render/decals.odin`, `decal_draws.comp`, `decal.vert`, `decal.frag`, `include/decal_buffer.slang`.

- **Material:** `Material_Info.decal`: `writes` (`asset.Decal_Writes`: `Color`, `Normal`,
  `Surface` = roughness + metallic + occlusion, `Emission`) and `order` (16 bits). Coverage is
  `opacity * alpha`, which a program may write as for a blend. The row keeps writes and order in
  `Gpu_Material_Volume.flags` (`MATERIAL_DECAL_SHIFT`, `MATERIAL_DECAL_ORDER_SHIFT`); an instance
  that shows another row as a decal writes `DECAL_WRITES_DEFAULT`.
- **Order:** `Scene_State.decals` is (instance, slot) of every decal slot, of the scene and of
  each instance of the batches drawn, sorted only when it changes (`decals_stale`:
  classification, instances with `INSTANCE_FLAG_DECAL` that come, go or change mesh or materials;
  the tables of the batches built again) by order, program, instance, slot: the same in every
  view, no per-instance order. A frame looks at no entry: `decal_draws.comp` culls (hidden,
  layers, fade, frustum, this frame's pyramid) and writes one indirect draw each; a run of one
  program is one multi-draw (`Scene_State.decal_runs`).
- **Draw:** after the depth pyramid, before the resolve, against `t.depth` (no write,
  `Greater_Equal`); `decal.vert` pulls clip depth toward the eye by `DECAL_SLACK` pixels of
  footprint over the facing (receivers drawn at another detail); the fragment evaluates the
  material only (`emissive` variant while the emission target exists, `quiet` constant).
- **Targets (`Targets.decal_targets`, shared by size):** `decal_color` RGBA8 sRGB, `decal_normal`
  RGBA16F (shading normal minus smooth normal), `decal_surface` RGBA8, `decal_emission` RGBA16F
  only while a decal writes emission or `frame_decal_emission` asks; all premultiplied with
  coverage in alpha, made only while the scene has a decal or the `Decal` stage is asked.
- **Apply (`decal_apply`, resolve constant `decals`):** color, surface values and emission by
  interpolation; normal = receiver shading normal flattened toward its smooth normal by coverage
  plus the decal deviation, renormalised; F0/F90 and specular antialiasing follow. Nested views do
  not apply them. Mesh decals record texture feedback; the projected ones of the plugin do not.
- **Zero cost:** no decal and no `Decal` stage: no target, no pass, the resolve without the
  constant (`a_scene_without_decals_draws_no_decal_pass_and_the_same_image`).
- **Limits:** rays, probes and glass do not see decals; surfaces of the `Gbuffer` stage (grass,
  mesh particles) take none and cover them. Far meshes leave decal slots out: past the distance
  a section shows its far mesh the surface shows without them (it pops there), and `mirai scene
  check` names each such entity.
- **Focal tests (`render`, GPU):** `a_decal_changes_only_what_it_writes_of_the_surface_under_it`,
  `a_decal_in_the_shadow_of_a_wall_takes_the_light_of_the_floor`,
  `decal_layers_compose_in_their_order_from_every_side`; CPU:
  `material_keeps_its_additive_and_decal_modes` (`asset`).

## Ray hits

- Probes and glass read base color, metallic-roughness, and emission at ray-cone LOD;
  light-gathering rays skip lamp emission ([local lights](lights.md#local-lights)).
- Hits interpolate normals/tangents for normal maps and evaluate Surface programs with explicit
  LOD. Past the first bounce surfaces are diffuse (specular added to albedo).

## Surface programs in rays and raster

Each Surface program compiles its own stages once ([programs](shaders.md#programs-and-stages)):

- **Raster (`program_graphics`, `program_stages.odin`):** `vis_resolve.frag` resolves once per
  visible program at program depth. Programs using dual UVs (`mirai_uv0`, `mirai_dual.slang`,
  `mirai_sample_texture(ctx, index, dual_uv)`) evaluate once per pixel; plain-UV/`ddx` programs
  re-evaluate discontinuous quads (`mirai_program_derivatives`). Cluster draws (glass,
  translucents, overlays, highlight) bind `SLOT_DRAW` per program; highlight runs program stages
  only for blended materials.
- **Rays (`points.odin`, `include/points.slang`):** Hits enqueue material points via wave atomic
  `points_take` and exit; `points_resolve` (`points.comp`) buckets points per program (skipped
  for 1 program), `surface_points__<Program>.comp` writes packed results, and `points_resume`
  continues (`points_rounds`). Buffer caps at `POINTS_MAX` (overflow falls back to material
  row). Used by probes, indirect reference, and glass.
- **Traversal coverage:** Masked rays test `hit_covers` / `material_mask` inline; no program
  runs in ray traversal.

```slang
//! mirai surface Rust_Reveal
//! use opaque
//! vertex reach reach
//! parameter mask_tex {"texture":true}
//! parameter progress {"default":1,"min":0,"max":1}
//! parameter reach {"default":0.5,"min":0,"max":10}
namespace Rust_Reveal {
struct Parameters { uint mask_tex; float progress; float reach; };
Mirai_Vertex vertex(Mirai_Vertex_Context ctx, Parameters p) {
    Mirai_Vertex v = mirai_vertex_default(ctx);
    v.position += ctx.normal * (p.reach * (1.0 - p.progress));
    return v;
}
Mirai_Surface evaluate(Mirai_Surface_Context ctx, Parameters p) {
    Mirai_Surface s = mirai_surface_standard(ctx);
    float m = mirai_sample_texture(ctx, p.mask_tex, mirai_uv0(ctx)).r;
    s.roughness = lerp(s.roughness, 0.9, saturate(m * p.progress));
    return s;
}
}
```

### Ground color

- **Read (`mirai_ground_color(ctx, world_position, fallback)`, `scene.slang`):** one sample of the
  base color of the terrain under a place, for what stands on it (grass, a path). `rgb` and
  coverage in `a`; `fallback` where no chunk keeps a color (no terrain, a hole, not baked yet).
- **Chunks (`ground.odin`, `engine/render.ground_chunk_set` / `ground_chunk_remove`):** a chunk is
  the instance that draws it, its square of the world (`low`, `size`) and a `revision`; all on one
  regular grid. `Settings.ground_chunks` slots (`GROUND_CHUNK_BYTES` each, made with the first
  chunk), `GROUND_TEXELS` samples a side whose texel centers are the samples, so neighbors hold the
  same along a shared edge and a read never leaves its chunk. A table texture of `GROUND_TABLE`
  chunks a side names the texture of each baked chunk (`Gpu_Frame.ground`, `ground_table`).
- **Bake (`ground_bake`, `ground_bake.comp`):** one stale chunk a frame, with the first view: a
  ray per sample straight up from under the instance, its point evaluated by the points stage at
  the footprint of a sample, base color kept premultiplied by coverage in sRGB with
  `GROUND_MIPS` levels. A chunk waits while a points pipeline is made
  (`ground_programs_ready`): points read as material rows then, which a bake would keep. Every
  chunk is baked again when the stages of programs change (`program_stages_publish`).
- **Focal tests:** `ground_chunks_take_a_slot_by_their_cell_of_one_grid`,
  `the_table_of_the_ground_names_the_baked_chunks_from_the_lowest_cell` (`--no-gpu`);
  `the_color_of_the_ground_is_baked_on_its_samples_and_read_with_a_fallback`,
  `the_color_of_the_ground_waits_for_the_pipelines_of_its_programs` (GPU).

### Detail

- `//! detail <metres>` (`abi.Program.detail`): past a pixel footprint of twice that, the
  classify (`vis_classify.frag`) gives the pixel to the base resolve of its row; between once and
  twice, in the `fade_pixel_left` pattern the TAA blends. Generation refuses it unless the
  program builds on `mirai_surface_standard`, reads no time, view or particle, gives no layers
  and no reflectance. Nested views run the program everywhere.
- **Focal tests:** `programs_with_a_detail_are_those_their_rows_stand_for` (`cook/shaders`),
  `material_program_gives_its_far_pixels_to_its_row` (GPU, `render/testdata/detailed.slang`).

### Vertex functions

- Declared via `//! vertex [reach <metres>|reach <parameter>]` and
  `Mirai_Vertex vertex(Mirai_Vertex_Context ctx, Parameters p)` (`mirai_material.slang`; test
  fixture `Pieces` in `render/testdata/pieces.slang`).
- **Single posed mesh (`displace.odin`):** `surface_vertices__<Program>.comp` writes level-0
  current/previous vertices (`Skin_State.displaced`) before `Geometry`, feeding raster, shadows,
  rays (refit BLAS/tree like [skinning](scene.md#gpu-skinning)), outlines, and motion vectors.
- **Dirty-only execution:** Runs only when transform, material parameters, instance values, or
  time (if `vertex.reads` reads time) change. Bounds grow by `reach` per axis in mesh space.
- **Sway:** a displaced pose whose programs read time sways (`Pose_Slot.sways`). Time moves it
  only while one of its instances is within `Settings.wind_distance` of an eye (0: at every
  distance); past it, it keeps its last sway (`pose_sway`). Time alone refits no BLAS/tree,
  dirties no TLAS and runs no `pose_bounds.comp`: rays meet the pose of the frame another input
  last changed (within `reach` of rest), and with a declared `reach` its cluster boxes are those
  of rest grown by `reach` (no cone), measured again only on such a change (`pose_bounds_job`).
  Timed sway without a reach, programs that read no time, skins and deformers are measured and
  traced each time they move. The rest target (`rest.comp`) covers batches alone: a pixel of a
  displaced pose sends its rays from where it is shown.
- **Skins:** Displaced in-place after skinning (current and previous frames); deformables are
  not displaced. While the pipeline builds, vertices remain at rest/previous pose.
- **Batches (programmable raster):** no pose is written; the raster places each vertex of a
  cluster by the program of its row, as the resolve does. A row whose program declares a
  function vertex (`MATERIAL_PROGRAM_VERTEX`, `_TIMED` when it reads time) makes the instance
  programmed (`batch_place`, not glass, drawn in a layer): `Gpu_Instance.prev_world[1].w` holds
  `reach * largest scale` (the reach parameter of its row, read again when it changes) and
  `world_inv[1].w` adds it to `Batch_Desc.reach`, which grows the boxes of `cull.comp`,
  `cull_clusters.comp`, the resolve rects and the sun maps. Each program of
  `Batch_State.programs` whose view and shadow stages are made takes a slot (`ready`, 1 + its
  rank by id, `VERTEX_PROGRAM_SLOTS` = 64 at most; `batch_programs_ready`), and
  `Gpu_Frame.vertex_programs` (16 `uint4`: 64 id bits and the ready count before them) tells
  every stage the slot of a program (`vertex_program_slot`, `batch_program_slot`). A program not
  made yet (or hot-edited) leaves only its own batches at rest, in raster and resolve alike.
  `cull_bins.comp` and `shadow_clusters.comp` write the slot into bits 16+ of
  `RASTER_ENTRY_BIN` (`raster_listed_word`); `raster_vertices.comp` skips entries with a slot by
  that word alone. Per round, only while slots exist, `raster_programs.comp` lists the pending
  entries of each slot (begin, count with a group histogram, offsets with per-slot indirect
  args, scatter) into `program_entries`/`shadow_program_entries` (slot rows of
  `RASTER_PROGRAM_ROW_WORDS`, then entry indices), and `raster_vertices__<Program>.comp`
  (`//! per vertex program`, variants `shadow`, `cost`, `shadow_cost`) is dispatched indirectly
  over its slot's entries alone. Frames without such programs run no extra pass.
  The resolve calls `vertex()` at the 3 corners now and, while the cluster moves (timed, or the
  vertex hook), at prev_world with `frame.time.y` for motion vectors; the parameters of the row
  are loaded once for `vertex()` and `evaluate()` (`program_parameters_hold`). `ctx` holds the world
  and object positions, pivot and transform, `vertex_color`, `uv0`, `uv1`, `custom` (per-instance
  `batch_custom`), time now and before, and `frame` (`mirai_billboard_screen`/`_axial`). A
  non-finite result keeps rest (`vertex_finite`). The vertex hook of the project
  (`//! mirai hook vertex`, wind and billboards of `foliage`) stays and moves the same cluster
  first; a program then moves its point. Limits: blended and glass rows, light tiles of the shadow
  atlas (`SHADOW_ENTRY_REST`), sun levels whose half texel exceeds the reach (`shadow_map_moves`:
  slot 0, box not grown), rays and the rest target see rest; a pixel sends its rays from where it is
  shown. A single mesh has no view in `frame` (billboards only on batches). Each program adds 2
  pipelines at startup (view, shadow) and 2 cost variants on demand.

## Program pipelines

- Startup builds all engine stages, points, vertex and batch raster (view, shadow) pipelines
  for listed programs
  (`programs_listed`, `create_pipelines`) so frame 1 and runtime spawns never fall back; those of
  features left for later (`Renderer_Desc.later`) come with the feature (`renderer_feature`).
- With a window or `--surface` (`App_Desc.shown`), `pipeline_thread` (`pipeline_thread.odin`,
  cores - 1) builds edited program pipelines (`program_stages_publish`, `programs_ask`,
  `pipelines_install`) asynchronously; until ready, stages draw material rows
  (`point_record_given`). Headless sessions/tests build synchronously.
- Thumbnails, captures, and impostors wait for pipelines (`renderer_pipelines_pending`,
  `renderer_pipelines_wait`, `host.app_pending`, `renderer_pipelines_made`). Extensions request
  program pipelines via `Stage_Pipeline_Desc.program` or `pass_gbuffer_pipeline(..., program)`;
  the plain stage and the program's are asked together, not one after the other is made.
- `renderer_pipelines_pending` counts the pipelines the last frame drew a stand-in without
  (a program as its row, a feature's passes left out, decals not applied). When the queue
  fills, visible requests without a slot count as one more pending pipeline for that frame.
  The total is then a lower bound. Each job carries the
  frame that last went without it (`Pipeline_Job.needed`, stamped by `pipeline_asked`,
  `feature_pending`, `stage_pipeline_found`): one asked ahead counts from the first frame that
  has it in view, and stops counting when the view leaves what it draws, though the threads go
  on making it, the latest needed first (`pipeline_job_next`). A variant that only spares work
  (`pipeline_of` `optional`: `quiet`, `unlayered`, `front`; `program_spared`) never counts: the
  frame draws the same image with the stage without it. One whose absence shows
  (`lacking`: the resolve `decals`) does. `renderer_pipelines_wait` waits for those that
  count; `all` for every job; `feature` for those a feature waits for. While a variant is
  asked for and not in place, or refused, `pipeline_of` finds the stage the pass takes
  meanwhile from the variant itself, without listing the stages (0.035 us a call, not 6.2).
- What is asked ahead comes from what arrived in the renderer scene, which is the entry scene
  and the sections loaded near the views, never a list of its own: programs when their first
  row arrives (`programs_ask`), glass left for later when an instance with glass arrives
  (`feature_ahead`). A feature brings the stages of the Surface programs of the rows of the
  scene it draws (`feature_programs`), not of every program of the shaders, and the decals
  bring the resolve that applies them for the targets the scene can have
  (`resolve_decals_listed`), so the first frame with the feature in place asks for nothing it
  would go without.
- With a window a frame that asks for a pipeline the device keeps across runs
  (`rhi.pipeline_desc_kept`) and would draw a stand-in without it makes it where it asks, in
  about a millisecond, and draws with it; one the driver has to compile goes to the threads,
  and the frame goes on without it. That holds for variants, programs, the features left for
  later (`feature_ask`) and the stages of extensions (`stage_pipeline`,
  `pass_gbuffer_pipeline`). A variant that only spares work always goes to the threads: the
  frame draws the same without it, so it does not stop to make one. No frame of a window makes
  a pipeline the driver compiles: with every job taken (`PIPELINE_JOBS`) a variant, a program
  or a stage is asked for again by the next frame, and a feature keeps what it listed and no
  job was free for (`features_short`, `pipeline_unlisted`) until one is.
- The tracer changes without waiting for the threads. A pipeline they still make is not one
  the device refused (`tracer_missing`, `create_pipelines`), so a change of other settings
  keeps the tracer and a change of tracer returns at once. Each job carries the tracer its
  pipeline is for (`pipeline_rays`): a feature waits for those of the tracer in use and of
  both, and one asked for the tracer the rays left is still made, behind what frames go
  without, and goes in its own place for when that tracer returns. The first frame that draws
  a feature with the other tracer asks only for what that tracer lacks of it.
- Kept pipelines measured, demo `gallery/main`, RTX 3070, window on Xvfb, 1280x720, both
  caches warm, 400 frames, another GPU load running (diagnostic times). The driver takes 0.35
  to 5.6 ms for a kept one, and 0.9 to 68 ms with `--validation`, whose layer checks every
  shader again: time a start with validation off. Before, a frame also made the kept variants
  that only spare work:

  | Made in the frame, before -> after | No validation | `--validation` |
  | --- | ---: | ---: |
  | First frame (7 -> 1 pipelines) | 8.4 -> 1.2 ms | 98.2 -> 1.5 ms |
  | The scene arrives (5 -> 1) | 3.8 -> 0.7 ms | 92.6 -> 0.9 ms |
  | The frame after (5 -> 0) | 9.7 -> 0 ms | 165.3 -> 0 ms |
  | That frame, whole | 31.3 -> 21.0 ms | 200.0 -> 32.0 ms |

  The 15 spared variants go in place one frame later (up to four with validation); the 8 of
  the glass, asked ahead, in the next frame as before (13.2 and 17.9 ms summed in the driver,
  off the frames; up to two frames more with validation, whose frames no longer stop for 150
  ms). `decals/decals` makes in its first frame the 5 pipelines it would go without (4.1 ms;
  4.8 ms before, with the 3 that only spare work), with no frame short of one: nothing there
  to ask further ahead.
- Demo, RTX 3070, player `--surface`, the pipelines of the start kept and those of the scene
  not, another GPU load running (diagnostic times), 6000 frames; before and after only what
  the scene draws was asked ahead and only what a frame goes without counted:

  | Scene, cold | Pending at control | Last frame short of a pipeline | Frames short |
  | --- | ---: | ---: | ---: |
  | `gallery/main` (glass) | 18 -> 7 | 4199 (22.8 s) -> 2231 (11.9 s) | 4198 -> 2226 |
  | `gallery/main`, walking and turning away | 18 -> 7 | 3222 (11.8 s) -> 411 (2.9 s) | 3221 -> 406 |
  | `vfx_gallery` | no control | none by 6000 (22 s) -> 3054 (13.0 s) | 5998 -> 3050 |
  | `decals` | 4 -> 4 | 492 (2.5 s) -> 192 (1.5 s) | 491 -> 188 |

  What is left is the driver: `glass_light_hw.comp` alone takes 11.0 s to compile there, and
  the particle stages 6 to 8 s each, all in the driver at once from frame 4. Turning to a
  reflective surface asks `resolve +quiet`, which spares work and leaves no frame short.
  Warm, the same scenes draw 0 to 1 frames without a pipeline and none is missing at the first
  frame with control. Cold, a game that must not show a stand-in keeps its loading screen
  while `host.app_pending` has programs or pipelines. Headless they are made where they are
  asked for, so a test or a capture never draws without one.
- Each pipeline asked for leaves a record (`pipeline_log.odin`, the last `PIPELINE_RECORDS`):
  who asked first (`Pipeline_Asker`; `Frame` with no `needed` is a variant that spares work),
  into and out of the driver, whether the driver confirmed a kept one (`rhi.pipeline_kept`),
  what the thread of the frames waited for it, when a frame first went without it and its
  first use: the first bind of a pass, which the device stamps (`rhi.pipeline_bound`) and the
  record takes when read, so one in place that no pass ran has none. Frames write nothing to
  the log unless they ask for a pipeline; `renderer_pipeline_records` and
  `pipeline_records_summary` read it for a load (`host.load_pipeline_records`,
  `profile.load` with `variants`).

## Program limits

- Particle collisions (`mirai_vfx_trace`) read vertex normal + row normal map, not program ones.
- **Focal tests (`mirai test render ...`):**
  - GPU: `material_program_shows_in_what_the_probes_find`,
    `material_program_shows_on_what_the_camera_sees`,
    `material_program_draws_as_its_rows_until_its_pipelines_are_made`,
    `material_program_pipelines_are_made_with_the_renderer`,
    `material_textures_color_the_bounced_light`,
    `material_program_moves_the_vertices_the_camera_the_rays_and_the_motion_see`,
    `gpu_a_program_moves_a_skin_after_its_skin_now_and_before`,
    `gi_reference_gives_the_light_of_a_white_furnace`
  - CPU (`--no-gpu`): `an_instance_whose_program_moves_vertices_shows_a_pose_of_its_own`,
    `a_sway_moves_with_the_time_where_the_wind_reaches_and_keeps_its_rays_and_boxes`,
    `a_batch_whose_program_moves_vertices_grows_its_boxes_and_is_placed_by_that_program`;
    `mirai test cook/shaders --no-gpu`:
    `stage_per_vertex_program_is_compiled_for_itself_and_for_each_program_that_moves_vertices`

## LOD

- LODs arrive prebuilt from import
  ([levels](../../mirai-imports/references/imports.md#levels-of-detail)) or
  `host.assets_render_geometry_make`. `mesh_add` registers 1 level; each cluster owns 1 slot.
  Culling selection: [techniques](gi.md#lighting-techniques-and-optimization).

## Material previews and thumbnails

- Material picker renders antialiased spheres inline in the UI pass (no offscreen targets).
- `renderer_thumbnail` renders offscreen orthographic views (`thumbnail_view`, optional world
  `fit` box); `renderer_preview` draws document previews (`Preview_View`, `Preview_Light`)
  inside the frame; both use `studio.slang` (`FRAME_FLAG_STUDIO`, `studio_emission`) and the
  [previews curve](display.md#display-transform) without touching scene histories.
- `renderer_thumbnail_values` reads unclamped channels (`Thumbnail_Target`) for
  `material.preview.capture`; editor caches results via `renderer_set_thumbnails`.
- **Impostors (`render/impostor.odin`):** `impostor_capture` renders hemi-octahedral frames
  (`impostor` variant of `thumbnail.frag`) from CPU mesh copies + scene materials, returns mean
  transmission (`impostor_transmission`), dilates off-thread (`impostor_dilate`), and builds
  mips (`texture_build`, `texture_add_built`). Shaders mirror `impostor_direction` /
  `impostor_axes` ([foliage](../../mirai-world/references/foliage.md#far-impostor-and-crown)).

## Glass

`transmission` enables glass (`KHR_materials_transmission`/`ior`/`volume`, `render/glass.odin`):

- **Shading & layers:** Transmissive materials draw as blend even when `opaque`; `mask` and
  `additive` ignore transmission. Uses `shading_layers` (`glass_shading`, `glass_light`) and
  `shading_through` (coat tints transmitted light without double darkening). Specular reflections
  read the probes' gloss (the gathered sky without GI).
- **Sheet vs solid:** `thickness == 0` is a two-sided non-refracting sheet. `thickness > 0`
  refracts at entry/exit. Glass traces no rays: a closed mesh is crossed as a slab (its own
  thickness when it is a 20% pane, else `thickness`, clamped by the instance box) and leaves
  parallel to the view; an open mesh uses `sheet_through` relief refraction. Both apply
  Beer-Lambert `attenuation_color`/`attenuation_distance` and `scatter_color`.
- **Refraction on screen:** the exit point is projected once, as far beyond it as the pixel
  holds the opaque scene; where that point holds something in front of the layer, the pixel
  shows its own. A sheet takes the way through its medium (absorption, scatter, blur) from the
  pixel it lands on, never from the unbent one; where that pixel lies nearer it lands again by
  that way, so a drop-off's edge moves alike on both sides, by its own depth.
- **From inside (`glass_inside.comp`):** Selects smallest `material_solid` box containing or
  within `GLASS_MEDIUM_NEAR` of the camera; back faces mark `GBUFFER_GLASS_EXIT` (Snell window +
  internal reflection). A pixel is immersed while the camera is under the top of the solid and
  its nearest layer is not a front face of the solid; the medium absorbs/scatters from eye to
  first layer or opaque depth. The top is that of the box, or the surface over an eye an
  extension gives each frame with `frame_solid_top` (object and owner of the instance, eye and top
  in the world): a sheet on waves, whose box reaches over its crests
  ([water](../../mirai-world/references/water.md)). Only a pass whose camera is at that eye
  (`SOLID_TOP_EYE`) takes it, measured from the frame's origin; other views keep the box.
- **Layers & culling:** Closest layers read a scene copy (rough glass blurs over a disc); deeper
  surfaces filter forward. Blend-only instances sit in `RAY_GLASS`. All glass passes skip when
  no transmissive instance is in frustum, and their full-screen dispatches when none passes the
  depth pyramid (`INSTANCE_FLAG_GLASS`): a blend without transmission never arms them.
- **Aerial perspective:** `glass.comp` and forward blends (`translucent.frag`) take the air between
  the eye and the layer (`aerial.slang`, `SLOT_AERIAL`) as `composite` does the opaque scene: its
  light times what the air keeps, plus what the air sends where the layer hides what is behind
  (additive blends hide nothing).
  Test: `the_air_hazes_far_glass_and_blends_as_it_hazes_what_is_opaque`.
- **Media (fog):** forward blends take the media of the view before the air (`media_over`,
  `SLOT_MEDIA`, `render.view_media`). Behind the nearest glass layer only those from it on
  (`SLOT_GLASS_DEPTH`): `fog_apply` lays those in front over it all. Test (`fog` plugin):
  `forward_blends_go_behind_the_fog`.
- **Limits:** No refraction behind layers, no caustics/dispersion, TAA uses background motion, 1
  immersed solid per view (no absorption between interior layers or on shadows/GI/particles).

```json
// Author a tinted solid glass material via `mirai rpc material.set`:
{
  "path": "materials/tinted_glass.mat",
  "values": {
    "base_color": [0.85, 0.96, 0.92], "roughness": 0.05,
    "transmission": 1.0, "ior": 1.5, "thickness": 0.2,
    "attenuation_color": [0.7, 0.95, 0.85], "attenuation_distance": 1.5
  }
}
```

### Glass in rays

- Every ray (`trace_visible` skips `RAY_GLASS`, probes, glass-behind rays, fog) ignores glass
  completely: glass never casts shadows or tints light. Use a textured light for colored
  projection.
- **Focal tests:** `material_glass_casts_no_shadow_in_rays`,
  `glass_lets_the_indirect_light_through_uncolored`.

## Limits

- No node-based material editor, virtual textures, iridescence, dispersion, or OpenPBR
  transmission outside glass. The subsurface is screen space: nothing spreads through thin parts
  lit from behind (use diffuse transmission) or past the edge of the view.
- [Residency by sampling](#residency-by-sampling) does not track `glass_inside.comp` or
  extension stages.
