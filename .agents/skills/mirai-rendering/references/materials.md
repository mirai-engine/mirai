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
- **Overlays:** up to four layers of an instance, drawn as [decals](#decals) of its own triangles.
  `Alpha` covers; `Additive` adds emission; `Multiply` filters the base color.
- Instances may override all mesh materials with one row (`meta.y`), any slot of their mesh
  with a row of its own, tint base color, and add emission; material-less objects use row 0
  tinted.
- **Components (`engine/render`).** The mesh owns its materials, one a slot (up to
  `asset.MESH_MAX_SLOTS`). `Mesh_Renderer.material` replaces all of them (a shape shows it);
  the optional `Material_Slots.materials[slot]` replaces one slot. `slot_material` resolves a
  slot (slot's, renderer's, mesh's) and `mesh_instance` turns them into `Instance_Desc.material`
  and `slot_materials`; the cook reads both by name (`cook/far`, `cook/build/program_uses`).
- **What an instance alone shows (`Gpu_Instance.material_values`).** One optional block of the
  pool of words per instance, written by `instance_own_give`: header (`INSTANCE_VALUES_HEADER`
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
  `material_parameters` (previews have no instance). Layer blocks stay
  populated even at weight 0 so instance overrides work.
- **Fade (`Instance_Material_Values.fade`):** Scales opacity on blended rows. Opaque/masked rows
  stay out of blend passes: raster dithers pixels via `fade_pixel_left` (bit-reversed temporal
  phase, TAA resolves smoothly). Fade 1 is culled; fading slots are tested like masked;
  alpha-changing overrides reclassify instances (`instance_alpha`, `instance_material`).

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
  space. Each batch instance is its own object.
- **Wet (`ctx.wet`, 0..1):** Set per instance via [`instance_wet_set`](views.md#extension-stages)
  (0 without instance or in batches). `material_wet_apply` (Lagarde "Water drop 3b") runs after
  evaluation on all non-transmissive, lit materials: darkens rough dielectrics and lowers
  roughness while keeping F0. Programs read `ctx.wet` only to add effects.
- Masked coverage reads only opacity and mask map, program or not ([alpha](#alpha)).
- Non-default F0/F90 and layers go to the `extra` target of the pixel
  ([G-buffer](frame-graph.md#g-buffer)), 0 for most of them.

## BRDF

- Lambert + GGX with height-correlated Smith visibility and Schlick Fresnel (`brdf.slang`). Uses
  `|n × h|²` for `1 − (n·h)²` to avoid area-light banding at `MIN_ROUGHNESS` (higher for point
  lights).
- Dielectric `F0` derives from `IOR >= 1` (`specular_ior`) with specular color/factor; metals use
  base color. `F90` preserves specular factor (including 0).
- OpenPBR albedo scaling (`base_diffuse_share`): diffuse and diffuse transmission receive
  `1 − max(directional_albedo)` of the base specular lobe.
- **DFG table:** Integrated at startup by `dfg.comp` into `DFG_TEXTURE` (entry 0); restores
  Kulla-Conty multiple scattering on rough metals.
- **Units:** Light irradiance is stored divided by π (specular lobe multiplies by π;
  [units](display.md#units)). Emission is luminance in nits.

## Layers (OpenPBR)

- `asset.material_layers` sets row `layers` bits; Surface programs add bits for fields written
  on `Mirai_Surface`. `unlit` and `stylized` exclude all other layers. A pixel keeps in its 128
  bits of `extra` those that fit, in the order of `gbuffer_extra_pack`.
- **Stack order:** Fuzz over coat over base via albedo scaling (`shading_layers`).

| Layer | Behavior and shader contract |
| --- | --- |
| Coat | GGX lobe with own normal, roughness, IOR; darkens base, relative IOR below (`material_specular`). |
| Fuzz | Zeltner-Burley-Chiang (2022) LTC + MaterialX adjustments; counted in diffuse filter lobe. |
| Diffuse transmission | Thin-sheet OpenPBR / `KHR_materials_diffuse_transmission`: back lit via inverted Lambert (`shading_back`). |
| Anisotropy | Anisotropic GGX on MikkTSpace tangent rotated by `rotation`/map; bent normal for environment (Revie 2011). |
| Subsurface | `weight`, `color` (share of `radius` per channel), `radius` (m, up to `MATERIAL_SUBSURFACE_RADIUS_MAX`); maps `subsurface` (a), `subsurface_radius` (r). Opaque G-buffer only; excludes diffuse transmission (same bits). Not spread until the light. |
| Stylized | `Material_Stylized` (`enabled`, `softness`, `shade`); programs `s.stylized`, `stylized_softness`, `stylized_shade`. No specular lobe (`shading_layers`); each light by `stylized_terminator`: `saturate(cos / softness) / cos` over Lambert (1 is Lambert, toward 0 a hard edge, the lit side flat); the light around by `shade`. `extra` keeps softness and shade alone (8 bits each). |
| Unlit | BSDF = 0 everywhere; outputs emission (nits or [relative](display.md#exposure-relative-emission)). Base color/opacity still govern coverage. |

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
  extension `Gbuffer` and mesh decals record per-texture
  atomic-min finest mip (one pixel of each 4x4, anisotropic derivatives + bias).
  `mirai_sample_texture_level` and `mirai_texture_size` pin all mips; `mirai_load_texture` skips
  feedback.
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
  Up to `TEXTURE_UPLOADS` textures stage rows within `UPLOAD_FRAME_BYTES`, copy resident mips on
  GPU, and swap atomically via `texture_uploads_install` (same handle/rows). `textures_shrink`
  copies on GPU without disk reads. Section loads and `texture_add_over_frames` enter at
  `TEXTURE_TAIL` first, never showing half mips.
- Single-layer BC textures may upload in field planes staged within the upload budget and
  reassembled by compute into scratch; CPU readers and layered textures join planes on load.

## Normal maps and specular antialiasing

- **MikkTSpace (`tangent_frame_normal` in `scene.slang`):** Interpolated unnormalized normal and
  tangent with `sign * cross(normal, tangent)` (mirrored instances flip sign; back faces flip
  frame; facing uses interpolated normal, not winding, via `fragment_turned`). Runtime meshes
  can supply `Mesh_Generate_Options.tangents`. Normal map UV transform rotates/mirrors RG
  without scale (`material_map_normal`); away-facing normals clamp to the silhouette.
- **Specular AA:** Widens roughness by normal variance (Tokuyoshi-Kaplanyan).

## Alpha

- **Mask (`mask`):** Coverage is `opacity * mask_map.a` (or `base_color` alpha if `maps.mask` is
  unset) vs `alpha_cutoff`; discarded everywhere (visibility, outlines). Programs
  cannot control mask coverage: writing alpha on a masked material raises asset error `Coverage`
  (`engine.diagnostics`). Instances override masks via `maps.mask` in `Material_Values`. Only
  tested slots and fading instances pay for mask reads (their class of pipeline). Masked mips
  preserve alpha-test coverage ratio.
- **Blend (`blend`):** skips the G-buffer; drawn over the lit image, the farthest first
  ([frame graph](frame-graph.md#passes)), not in nested views. A sheet (unlit, or rough without
  transmission) writes no depth.
- **Additive (`additive`):** Routed as a blend everywhere (`asset.alpha_blended`,
  `material_blended`). Never glass: its row keeps
  no `transmission`. Previews and thumbnails show it as a blend.
- **Decal (`decal`):** Changes the surface under it before it is lit ([decals](#decals)); out of
  the visibility raster like a blend (`material_apart`, `alpha_apart`), but
  never lit itself. Never glass. Previews and thumbnails show it as a blend.

## Decals

`render/decals.odin`, `entries.odin`, `entry_draws.comp`, `decal.vert`, `decal.frag`,
`include/decal_buffer.slang`.

- **Material:** `Material_Info.decal`: `writes` (`asset.Decal_Writes`: `Color`, `Normal`,
  `Surface` = roughness + metallic + occlusion, `Emission`) and `order` (16 bits). Coverage is
  `opacity * alpha`, which a program may write as for a blend. The row keeps writes and order in
  `Gpu_Material_Volume.flags` (`MATERIAL_DECAL_SHIFT`, `MATERIAL_DECAL_ORDER_SHIFT`); an instance
  that shows another row as a decal writes `DECAL_WRITES_DEFAULT`.
- **Order:** `Entries.decals` is an entry for each decal slot of each chain, of the scene and of
  each instance of the batches drawn, then the layers of the instances over every decal, sorted
  only when it changes (`entries_stale`:
  classification, instances with `INSTANCE_FLAG_DECAL` that come, go or change mesh or materials;
  the tables of the batches built again) by order, program, instance, slot: the same in every
  view, no per-instance order. A frame looks at no entry: `entry_draws.comp` culls (hidden,
  layers, fade, frustum, this frame's pyramid), chooses the level its instance draws and writes one
  indirect draw each; a run of one program is one multi-draw (`Entry_List.runs`).
- **Draw:** after the depth pyramid, before the resolve, against `t.depth` (no write,
  `Greater_Equal`); `decal.vert` pulls clip depth toward the eye by `DECAL_SLACK` pixels of
  footprint over the facing (receivers drawn at another detail), a layer by `LAYER_SLACK`; the
  fragment evaluates the material only (`emissive` variant while the emission target exists, `quiet`
  constant).
- **Targets (`Targets.decal_targets`, shared by size):** `decal_color` RGBA8 sRGB, `decal_normal`
  RGBA16F (shading normal minus smooth normal), `decal_surface` RGBA8, `decal_emission` RGBA16F
  only while a decal writes emission or `frame_decal_emission` asks, `decal_filter` while a layer
  multiplies; all premultiplied with
  coverage in alpha, made only while the scene has a decal or the `Decal` stage is asked.
- **Apply (`decal_apply`, resolve constant `decals`):** color, surface values and emission by
  interpolation; normal = receiver shading normal flattened toward its smooth normal by coverage
  plus the decal deviation, renormalised; F0/F90 and specular antialiasing follow. Nested views do
  not apply them. Mesh decals record texture feedback; the projected ones of the plugin do not.
- **Zero cost:** no decal and no `Decal` stage: no target, no pass, the resolve without the
  constant (`a_scene_without_decals_draws_no_decal_pass_and_the_same_image`).
- **Limits:** surfaces of the `Gbuffer` stage (grass,
  mesh particles) take none and cover them. Far meshes leave decal slots out: past the distance
  a section shows its far mesh the surface shows without them (it pops there), and `mirai scene
  check` names each such entity.
- **Focal tests (`render`, GPU):** `a_decal_changes_only_what_it_writes_of_the_surface_under_it`,
  `decal_layers_compose_in_their_order_from_every_side`, `overlays_gpu_order_depth_and_coverage`;
  CPU:
  `material_keeps_its_additive_and_decal_modes` (`asset`).

## Surface programs

Each Surface program compiles its own stages once ([programs](shaders.md#programs-and-stages)):

- **Raster (`program_graphics`, `program_stages.odin`):** `resolve.frag` draws the tiles that list
  the program, evaluated once a pixel with the analytic derivatives of its triangle
  (`mirai_uv0`, `mirai_dual.slang`, `mirai_sample_texture(ctx, index, dual_uv)`); a program of plain
  uvs takes theirs. Highlight runs program stages only for blended materials.
- **Coverage:** a mask is of its map alone; no program runs to cover.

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
- **Bake (`ground_bake`, `ground_bake.comp`):** one stale chunk a frame, before the views: its
  instance alone drawn from above through the cull, visibility and resolve of any view, a pixel a
  sample, base color kept premultiplied by coverage in sRGB with `GROUND_MIPS` levels. A chunk waits
  while a pipeline of its programs is made (`ground_programs_ready`). Every
  chunk is baked again when the stages of programs change (`program_stages_publish`).
- **Focal tests:** `ground_chunks_take_a_slot_by_their_cell_of_one_grid`,
  `the_table_of_the_ground_names_the_baked_chunks_from_the_lowest_cell` (`--no-gpu`);
  `the_color_of_the_ground_is_baked_on_its_samples_and_read_with_a_fallback`,
  `the_color_of_the_ground_waits_for_the_pipelines_of_its_programs` (GPU).

### Detail

- `//! detail <metres>` (`abi.Program.detail`): past a pixel footprint of twice that, the
  resolve gives the pixel to its row; between once and
  twice, in the `fade_pixel_left` pattern the TAA blends. Generation refuses it unless the
  program builds on `mirai_surface_standard`, reads no time, view or particle, gives no layers
  and no reflectance. Nested views run the program everywhere.
- **Focal tests:** `programs_with_a_detail_are_those_their_rows_stand_for` (`cook/shaders`),
  `material_program_gives_its_far_pixels_to_its_row` (GPU, `render/testdata/detailed.slang`).

### Vertex functions

- Declared via `//! vertex [reach <metres>|reach <parameter>]` and
  `Mirai_Vertex vertex(Mirai_Vertex_Context ctx, Parameters p)` (`mirai_material.slang`; test
  fixture `Pieces` in `render/testdata/pieces.slang`).
- **Single posed mesh (`displace.odin`):** `surface_vertices__<Program>.comp` writes the current and
  previous vertices of its level (`Skin_State.displaced`) before `Geometry`, feeding raster,
  outlines, and motion vectors.
- **Dirty-only execution:** Runs only when transform, material parameters, instance values, or
  time (if `vertex.reads` reads time) change. Bounds grow by `reach` per axis in mesh space.
- **Skins:** Displaced in-place after skinning (current and previous frames); deformables and
  batches are not displaced. While the pipeline builds, vertices remain at rest/previous pose.

### Program pipelines

- Startup builds all engine stages and vertex pipelines for listed programs
  (`programs_listed`, `create_pipelines`) so frame 1 and runtime spawns never fall back; those of
  features left for later (`Renderer_Desc.later`) come with the feature (`renderer_feature`).
- With a window or `--surface` (`App_Desc.shown`), `pipeline_thread` (`pipeline_thread.odin`,
  cores - 1) builds edited program pipelines (`program_stages_publish`, `programs_ask`,
  `pipelines_install`) asynchronously; until ready, stages draw material rows.
  Headless sessions/tests build synchronously.
- Thumbnails, captures, and impostors wait for pipelines (`renderer_pipelines_pending`,
  `renderer_pipelines_wait`, `host.app_pending`, `renderer_pipelines_made`). Extensions request
  program pipelines via `Stage_Pipeline_Desc.program` or `pass_gbuffer_pipeline(..., program)`.

### Program limits

- **Focal tests (`mirai test render ...`, GPU):** `material_program_shows_on_what_the_camera_sees`,
  `material_program_draws_as_its_rows_until_its_pipelines_are_made`,
  `material_program_pipelines_are_made_with_the_renderer`,
  `material_program_moves_the_vertices_the_camera_and_the_motion_see`.

## Material previews and thumbnails

- Material picker renders antialiased spheres inline in the UI pass (no offscreen targets).
- `renderer_thumbnail` renders offscreen orthographic views (`thumbnail_view`, optional world
  `fit` box); `renderer_preview` draws document previews (`Preview_View`, `Preview_Light`)
  inside the frame; both use `studio.slang` (`FRAME_FLAG_STUDIO`, `studio_emission`) and the
  [previews curve](display.md#display-transform) without touching scene histories.
- `renderer_thumbnail_values` reads unclamped channels (`Thumbnail_Target`) for
  `material.preview.capture`; editor caches results via `renderer_set_thumbnails`.
- **Impostors (`render/impostor.odin`):** `impostor_capture` renders hemi-octahedral frames
  (`thumbnail_values` of `thumbnail.frag`) from CPU mesh copies + scene materials, returns mean
  transmission (`impostor_transmission`), dilates off-thread (`impostor_dilate`), and builds
  mips (`texture_build`, `texture_add_built`). Shaders mirror `impostor_direction` /
  `impostor_axes` ([foliage](../../mirai-world/references/foliage.md#far-impostor)).

## Glass

`transmission`, `ior`, `thickness`, `attenuation_*` and `scatter_color`
(`KHR_materials_transmission`/`ior`/`volume`), in `blend.frag`: it filters the copy of the image
where its refraction (a solid, `thickness` deep) or its normal (a sheet) bends it, spread by its
roughness, reflects the image where the ray meets it, and a solid absorbs and scatters as far as
what is behind it, `thickness` at most. Sun through it: `tint.frag` (`sun_tinted`), but of a
`shadowless` instance. `Graphics_Settings.refraction` off leaves what shows through straight.

## Limits

- No node-based material editor, virtual textures, iridescence, dispersion, or OpenPBR
  transmission outside glass. The subsurface is screen space: nothing spreads through thin parts
  lit from behind (use diffuse transmission) or past the edge of the view.
- [Residency by sampling](#residency-by-sampling) does not track extension stages.
