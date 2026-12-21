# Views, cameras and extensions

## Frame and views

- **`Frame_Desc.views`:** Up to `VIEW_CAPACITY` `Frame_View` entries. Each slot owns its `Targets`,
  previous matrices, and histories; scene, geometry, materials, pipelines, and probes are shared
  (updated once/frame). One command buffer renders all views and composes LDR (`renderer_capture`
  reads it); panels/debug lines draw per view, screen UI once at end.
- **Cuts:** `Frame_Desc.camera_cut` / `renderer_camera_cut` reset histories and previous matrices
  for all views (never pipelines or probes); `Frame_View.camera_cut` resets one view.
- **Modes & outputs:**
  - `Frame_Desc.output`: copies LDR to a [shared texture](rhi.md#textures-shared-between-processes).
  - `Frame_Desc.ui_only` / `Renderer_Desc.ui_only`: UI-only mode (launcher creates only UI + Blit
    pipelines from embedded shaders — no ray self-test, DFG, scene targets, features, or variants).
  - `Frame_Desc.on_demand`: skips GPU submission (`renderer_frame` returns false, no error) for a
    settled static editor viewport (after GI/exposure settle + 16 stable frames) or UI-only
    document when scene, camera, lighting, overlays, thumbnails, and UI draw lists are unchanged;
    extensions, programmed materials, animated poses, batches, and extra views keep drawing.
  - `Frame_Desc.offscreen`: skips swapchain acquire/present and never moves/updates probes;
    all-texture-view offscreen frames skip window targets (`host.app_world_draw`).
  - `Frame_View.inspection`: [inspection modes](settings.md#inspection-modes) preserve histories.
  - `Frame_Desc.time`: world seconds (`delta_time` derived by renderer).

### Pass of a view

Each view records through an explicit `Pass` (`render/frame.odin`). Technique targets allocate
lazily. Within-frame transient targets share across same-size views, and single-stage transients
(`Transient_Stage`: decals, direct intermediates, contact rays/light, post stack) alias one
`rhi.Heap` per `(size, scale)` sized to the largest stage (`render/targets.odin`). Persistent
histories, LDR, coverage, and highlight are per view.

## Cameras and layers

- `Camera`: `Perspective`, `Orthographic`, or `Custom`, plus `shift`, `far` (0 = infinite reversed-Z
  D32), `clip_plane`, and 16-bit `layers` (0 = all).
- **Eye-relative projection:** Matrices project relative to the view eye (`view_clip*`,
  `frame.prev_eye`) for far-origin precision; off-window worlds call `renderer_origin_follow`
  before scene sync. Shaders reconstruct `view_origin(uv) + d * view_ray(uv)` (`frame.eye.w` = 1
  point / 0 ortho dir).
- **Clip plane & layers:** `clip_plane` uses `clip` vertex variants (`Features.clip_distance`).
  `Instance_Desc.layers` filters raster only (rays still see hidden layers).
- **Own body:** `Instance_Desc.owner` (`1 + slot`) lets `core.View.own` hide `own_hidden` layers
  and dither `fade` (4x4 Bayer -> TAA) while keeping shadows, reflections, and nested views whole.
  Skinned meshes with hidden parts keep a collapsed-part vertex copy
  ([skinning](scene.md#gpu-skinning)).

## Carried camera

`Frame_View.carried` / `core.View.carried` applies a rigid teleport delta to camera and visible
scene since last frame, reprojecting histories instead of cutting them (0 = none).

## Viewmodel

`engine/render.Viewmodel` under a `View_Bodies` body sets `Instance_Desc.viewmodel`: written with
no layer, `INSTANCE_UNSHADOWED`, `INSTANCE_VIEWMODEL` (no `INSTANCE_FLAG_OWNED`), and excluded from
rays/TLAS/other views so ordinary shaders never test for it.

- `viewmodels_place` overwrites its GPU row after `upload_scene` with `viewmodel_matrix * world`
  (`VIEWMODEL_SCALE` around eye, optional viewmodel FOV), maintaining its own `prev_world`
  (`Viewmodel_Instance.drawn`).
- Only its owner's window view (phase 0, never nested) runs `cull.comp` with specialization
  constant `viewmodel` over `viewmodel_list` (no layer/occlusion test) and clamps near plane to
  `VIEWMODEL_NEAR`.

## Texture views

`view_texture_add` / `view_texture_remove` register sRGB RGBA8 entries; `Frame_View.texture` renders
**before** window views and copies via `rhi.cmd_copy_texture` in the same command buffer (max 8/
frame). Targets evict after `TEXTURE_VIEW_IDLE_FRAMES` or LRU past `TEXTURE_VIEW_CAPACITY` and
count against the [texture pool](materials.md#textures). `readback = true` polls asynchronously via
`view_texture_pixels` (`view_texture_capture` blocks between frames). Reads prior-frame probes and
omits outlines, grid, UI, and backdrop.

## Nested views

`Nested_View` renders up to `NESTED_VIEW_CAPACITY` non-recursive rigid/mirror views inside masked
pixels (`Features.clip_distance` required), sharing G-buffer, histories, and lighting:

- **Encoding:** Negative linear depth + `1 + index` in R8 views target (allocated lazily when
  `FRAME_FLAG_NESTED` is set; zero cost when unused). Decode only via `depth.slang`
  (`depth_empty`/`distance`/`nested`/`same_side`) and `pixel.slang` (`pixel_at`).
- **Order:** Main G-buffer + HiZ -> `Mask` stage seals opening depth -> per nested view cull,
  masked depth, visibility + `nested` resolve.
- **Limits:** Glass, `Blend`, overlays, grid, and outlines skip nested pixels; main-view blends
  clip against sealed depth.

## Render pipelines

Views run compiled `Render_Pipeline_Desc` (`render/pipeline.odin`, `erender.pipeline`; cached by
hash up to `RENDER_PIPELINE_CAPACITY` = 16; `Standard_Pipeline` provides `Full` and `Light`;
switching cuts histories):

- **Compile rules:** Every non-optional read needs a prior writer; stages appear once; `Geometry`,
  `Composite`, and `Output` are required; `Custom` writes compute-writable resources only;
  previous-frame reads require `history`; `Depth`/`Exposure` are read-only; unread passes prune
  unless keeping `history`/`kept`; writing `Taa` without `Resolve` requires `jitter = .Upscale` or
  `.None`; post-`Output` passes write `Generated`/custom only.
- **Overrides & custom resources:** `Output` reads last written image (`Taa` replaces `Resolve`);
  custom `Direct`/`Gi` override `Direct`/`Indirect`. `Custom0..Custom47` alias memory when
  non-`history`/`kept` lifetimes are disjoint (`CUSTOM_PASS_SLOTS` = 24 via `custom_slots.slang`).
  `Reactive` is zero without `Blend` passes or additive materials.

### Antialiasing techniques

Plugins call `antialiasing_offer(renderer, name, label)` each frame and set `pipeline_main` when
`Graphics_Settings.antialiasing` matches (missing plugin/shaders fall back to TAA;
[`fsr`](../../mirai-plugins/references/render-plugins.md#fsr)).

### Frame generation

Post-`Output` `Custom` passes read pre-overlay `Ldr` and write output-sized `Generated` on
presenting window views only (never texture views, captures, or headless) when `history` is valid.
`overlays_pass` draws UI/lines/panels onto both `Ldr` and `Generated`; RHI presents via
[paced presentation](rhi.md#paced-presentation). Controlled by `Graphics_Settings.frame_generation`
(disabled by `graphics_generates` if VSync/cap drops base FPS below `FRAME_GENERATION_BASE_MIN`;
`graphics_effective` reports active state and refusal reason).

## Extension stages

Plugins access rendering strictly through `engine/render` (`extend.odin`, nil-safe headless),
requesting passes each frame in `@(step="render")` via `frame_pass(renderer, stage, record, user)`
(max `FRAME_PASS_CAPACITY` = 32, deduped). `Stage_Pass` provides dimensions, eye, unjittered
view-projection, world key, origin, frame/time/dt, glass side, texture, camera, jitter, and
history validity.

## Stages in frame order

| Stage | Scope / Parent | Role and key `pass_*` calls |
| --- | --- | --- |
| `Geometry` | 1x/frame / `Geometry` | Deformable vertices: `pass_vertices_begin`, `pass_deformable`, `pass_dispatch`. |
| `Instances` | Per view pre-cull / `Geometry` | GPU-filled batches: `pass_batch_target` + `batch_instance_write` (`batch_instance.slang`). |
| `Decal` | Per view / `Geometry` | Pre-resolve after scene decals: `pass_decal_targets`, `pass_decal_begin`, `frame_decal_emission`. |
| `Simulate` | 1st view (not `ui_only`) / `Geometry` | GPU sim with scene tables, HW rays, probes, `pass_surface_read`, `pass_dynamic_lights_copy`. |
| `Gbuffer` | Per view / `Geometry` | Custom lit geometry (`frame_gbuffer_mesh`, `pass_gbuffer_begin`/`pipeline`, `pass_depth_pyramid`, `pass_rest_write`). |
| `Mask` | Per view / `Nested` | Nested views: `pass_nested_add`/`faces`, `pass_mask_begin`..`pass_end`. |
| `Lit` | Per view (no inspect) / `Lit` | RW `rgba16f` opaque image (`pass_image_bind`), `Behind`/`Front` around glass. |
| `Blend` | Per view (no inspect) / `Transparency` | Forward blend (`pass_blend_begin`, TAA coverage) & distortion (`pass_distortion_begin`), `Behind`/`Front`. |
| `Post` | Per view (no inspect) / `Output` | Output-size resolved image (`pass_image_write` ping-pong, never in-place). |
| `Effect` | Per `effect_views` | Offscreen UI effects (`pass_blend_begin`, empty depth). |
| `Custom` | Pipeline-placed | Compute over declared `pass_resource` slots (rejected by `frame_pass`). |
| `Inspect` | `View_Inspection` | Debug `rgba16f` [0,1] overlay via `pass_image_bind` (rejected by `frame_pass`). |

## Restrictions of the `pass_*`

- `pass_params` and `pass_upload` return `false` on frame-memory exhaustion (skip draw).
- `pass_surface_read(..., .Instance)` returns `instance + 1` only when shaders declare
  `//! mirai needs instance_ids` (else 0).
- Single writers: `instance_wet_set` -> `water`; `colors_load`/`instance_colors_set` -> `paint`.
- Renderer rebinds scene tables after each stage; plugins own no GPU objects (`pass_timestamp`
  groups timings).

| Resource | API & capacity | Lifecycle & rules |
| --- | --- | --- |
| View texture | `pass_texture` / `_sample` (`EXTENSION_TEXTURE_CAPACITY` = 8/view) | 2D, 2D array, 3D, mips, `history` (`kept` false on cut/first/skip); freed after 1 idle frame. |
| View media | `MEDIA_TEXTURE`, `pass_media`, `view_media`, `media_over` | Written in `Lit` by `fog`; sampled by `Blend` and forward blends (`SLOT_MEDIA`). |
| World buffer | `pass_buffer` / `_write` / `_fill` / `_held` (64) | Persists per `world` until `buffer_release` in `release`; supports indirect args. |
| Dynamic texture | `texture_add_dynamic` / `pass_texture_copy` ([dynamic](scene.md#dynamic-textures)) | Plugin-owned; transaction to create/resize; `texture_remove` in `release`. |
| Frame rows | `pass_rows_upload` / `pass_rows` | Uploaded once per `Pass.frame` into frame memory. |
| Counters / Readbacks | `pass_counters` (16, 4x `u32`, 2-frame lag) / `pass_readback` | Async end-of-frame copy; presentation-only (never `fixed`); `readback_release`. |
| Stage pipeline | `stage_pipeline` / `pass_stage_pipeline` (64) | Request each frame (0 if uncompiled); tracing needs `//! variant hw`. |

## Extension hooks and constants

Declared in plugin/project `shaders/` (`cook/shaders/extensions.odin`; emits `extensions.slang`,
`extension_hooks.slang`, `extension_probes.slang`):

- `//! mirai frame <Struct> <name>` (no engine types; separate file from hooks; written via
  `pass_extension_data`), `//! mirai needs nested_views|instance_ids`, `//! mirai constant`, and
  `//! mirai hook ray|lights|probes|medium|vertex`. Lights aggregate. Each other hook has at
  most one provider per generation.
- A `medium` function returns RGB transmission along a known segment. Its parameters are
  `float3 origin` in pass space, unit `float3 direction`, `float reach` in metres (FLT_MAX for
  the sky), and `bool ambient` for local sky estimates where probes lack coverage. Write the
  medium data before lighting via `Mask`. The hook runs on local lights and DDGI, including
  cached hits and each side of a gate. It issues no visibility query. If transmission changes,
  call `frame_medium_changed` with the combined old and new world bounds, or omit them for a
  change everywhere. This refreshes lighting without invalidating the geometric hits.
- **Gotcha:** Every stage including `trace.slang` or `lighting.slang` must include
  `<extension_hooks.slang>` afterwards or linking fails when hooks are active.
- Contracts: `mirai_ray_gate` (max 2 segments; shadow rays crossing block), `mirai_probe_gate`,
  three-part batch vertex hook `<instance> <vertex> <reach>` (runs before per-material
  `//! vertex`, raster + swaying maps only, rays see rest; `reach(moved, height)` bounds the
  displacement the camera culls grow boxes by, capped by `Batch_Desc.reach`), and
  `mirai_extension_light_count`/`Extension_Light` (hard-ray lights in direct).

## Batches

`engine/render` exposes world-scoped [instance batches](scene.md#instance-batches) (`batch_set`,
`batch_stage`, `batch_status`, `batch_publish`, `batch_reserve`, `batch_remove`, `batches_epoch`).
Store handles in `life="world_host"` storage, free in `release`, and recreate if `batches_epoch`
changes. `batch_reserve` draws what `Instances` passes write into it (`foliage` micro scatter).

## Deformable meshes

`deformable_create(renderer, source)` clones level 0 (`mesh_remove` frees). Call `deformable_update`
with mesh-space bounds on changing frames and write `Posed_Vertex` in `Geometry`
(`pass_deformable`). Renderer copies current -> previous before `Geometry` and refits BLAS
afterwards (1 equalizing pass on stop). Monitor `vertices_made` for vertex-pool reallocation.

## Geometry for extensions

Load transactions: `mesh_triangles` (level-0 CPU copy), `texture_add`/`texture_remove`, and
`impostor_capture` ([materials](materials.md#material-previews-and-thumbnails)).

## Skinned meshes

`skin_create(renderer, source, influences, joint_count, morph={}, part=false)` registers a
GPU-skinned copy (large meshes stream while `mesh_uploading`). `skin_update` uploads bind-to-mesh
matrices (with inverse bind already composed) and morph weights; `mesh_remove` frees.
