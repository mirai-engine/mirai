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

Each view records through a `Pass` in `render/frame.odin`. The pipeline gives each resource its
first and last live pass. `render/targets.odin` filters unused variants and packs aligned textures
in a heap shared by views of the same dimensions and requirements. Targets with overlapping
lifetimes cannot share bytes, including uses in the same pass. A direct-light reader keeps the
intermediate alive from `Composite`, which writes it: `Direct` leaves only `Light_Points`, and a
pipeline without either has no direct light. The light a subsurface spreads lives in `Composite`.
Only a view with Transparency backs the glass layer, on its first visible draw, and the heap keeps
it. The glass and the [water](materials.md#water) each back a linear depth (`Water_Depth`, on to
Output) and share the half-size points of their light (`Glass_Points`); a view with both also backs
the nearest of the two (`layer_nearest.comp`). Histories, LDR, reactive coverage and highlight
belong to the view; the depth of the highlight mask is a transient attachment. Views share the Z of
the layers and the scene copy used by refraction and distortion.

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
`core.View.ahead` carries the body it rides, in the frames a portal took the camera and not it.

## Viewmodel

`engine/render.Viewmodel` under a `View_Bodies` body sets `Instance_Desc.viewmodel`: written with
no layer, `INSTANCE_UNSHADOWED`, `INSTANCE_VIEWMODEL` (no `INSTANCE_FLAG_OWNED`), and excluded from
rays/TLAS/other views so ordinary shaders never test for it.

- `viewmodels_place` overwrites its GPU row after `upload_scene` with `viewmodel_matrix * world`
  (`VIEWMODEL_SCALE` around eye, optional viewmodel FOV), maintaining its own `prev_world`
  (`Viewmodel_Instance.drawn`).
- Only its owner's view (phase 0, never nested) of the window, or of a frame that draws only into
  textures (`Frame_Desc.views_only`: captures of a size and recordings), runs `cull.comp` with
  specialization constant `viewmodel` over `viewmodel_list` (no layer/occlusion test) and clamps
  near plane to `VIEWMODEL_NEAR`.

## Texture views

`view_texture_add` / `view_texture_remove` register sRGB RGBA8 entries; `Frame_View.texture` renders
**before** window views and copies via `rhi.cmd_copy_texture` in the same command buffer (max 8/
frame). Targets evict after `TEXTURE_VIEW_IDLE_FRAMES` or LRU past `TEXTURE_VIEW_CAPACITY` and
count against the [texture pool](materials.md#textures). `readback = true` polls asynchronously via
`view_texture_pixels` (`view_texture_capture` blocks between frames). Reads prior-frame probes and
omits outlines, grid, UI, and backdrop.

## Nested views

`Nested_View` renders up to `NESTED_VIEW_CAPACITY` rigid/mirror views inside masked
pixels (`Features.clip_distance` required), sharing visibility, histories, and lighting:

- **Encoding** uses negative reversed Z and `1 + index` in the R8 views target. Only cameras
  with a nested view merge the signed depths into a separate R32F target. After decoding to
  metres, use `depth.slang` (`depth_empty`/`distance`/`nested`/`same_side`) and
  `pixel.slang` (`pixel_at`).
- A `Mask` node that calls `pass_nested_add` or `pass_nested_faces` declares a write to
  `Nested_Views`. Other mask nodes keep the normal pose culling and target sizes.
- `view_begin` clears `t.views` in a view with nested ones: `FRAME_FLAG_NESTED` reaches the passes
  recorded before the masks too (`shadow_receivers`), and the openings of the last frame must not.
- **Order** starts with main visibility and HiZ. The `Mask` stage seals opening depth. Each
  nested view culls, primes its masked pixels and writes visibility before depth merges.
  Contact and direct samples see the merged depth. Each camera keeps its region of the visible
  list (`visible_region`) and frame constants until its pixels are shaded. Forward draws replace
  signed depth only where they pass the main camera depth test.
- **Light** is that of the view it stands for, so nothing changes as an eye goes through: the
  triangles, materials and probes of its pixels, and maps of the sun around its own eye, drawn
  before its pixels are shaded (`nested_maps`) into one texture that nested views share.
- **One inside another:** after each view of the first level, the nodes that write `Nested_Views`
  run again from its eye and mask its depth. What they add is one more nested view of the main
  one, both transforms composed, in the room left of `NESTED_VIEW_CAPACITY`. There is no third
  level, and without an opening in sight there it costs nothing.
- **Limits:** Glass, `Blend`, overlays, grid, and outlines skip nested pixels; main-view blends
  clip against sealed depth.

## Render pipelines

The renderer compiles `Render_Pipeline_Desc` in `render/pipeline.odin`. Plugins can select
`pipeline_standard` for a secondary view. The window uses the full pipeline unless a temporal
provider registers a resolve for this frame. Changing the active pipeline cuts history.

- `stage_contract` declares the built-in stages. Compilation validates writers, prunes unused
  passes and derives lifetimes and temporal inputs from the remaining order. Previous-frame
  reads require a history. Custom resources can share memory across disjoint lifetimes.
- `view_bindings` maps physical targets to logical resources for validation and traffic reports.
  A missing declaration or a truncated access log fails validation. An extension must declare
  its bindings even when it ignores a failed bind.

### Antialiasing techniques

Offer the technique with `antialiasing_offer` each frame. When selected, register one
`resolve(renderer, desc)` with its resources, custom passes and optional frame generation.
The last pass of each chain binds and writes `Taa` or `Generated`, then calls `pass_resolved`.
Only a confirmed output can be shown. A failed resolve breaks history and uses the current
image, resampling it spatially when needed. Frame generation then skips that frame.

Native TAA owns two images and two counters. A provider that keeps its own history needs only
one output unless it reads the previous `Taa`. With resolve off, the renderer allocates neither.
For refraction, `temporal_sheet` keeps motion and depth behind glass until the nearest sheet
contributes at least half. TAA evaluates the rule in its filter. Provider inputs use the same
rule in a separate pass when they request motion or depth.

### Frame generation

Post-`Output` `Custom` passes read pre-overlay `Ldr` and write output-sized `Generated` on
presenting window views only (never texture views, captures, or headless) when `history` is valid.
`overlays_pass` draws UI/lines/panels onto both `Ldr` and `Generated`; RHI presents via
[paced presentation](rhi.md#paced-presentation). Controlled by `Graphics_Settings.frame_generation`
(disabled by `graphics_generates` if VSync/cap drops base FPS below `FRAME_GENERATION_BASE_MIN`
or the measured base FPS, `graphics_base_fps`, is under it, 90% of it while generating;
`graphics_effective` reports active state and refusal reason).

## Extension stages

Plugins access rendering strictly through `engine/render` (`extend.odin`, nil-safe headless),
requesting nodes each frame in `@(step="render")` via `frame_node(renderer, {stage, name, uses,
record, user})` (max `FRAME_NODE_CAPACITY` = 32, deduped by stage, record and user; recorded in
the order asked). `uses` (at most `RENDER_USE_CAPACITY` = 24 `Render_Use`) declares everything
the node binds; `node_uses_valid` rejects what a stage may not declare. `Stage_Pass` provides
dimensions, eye, unjittered view-projection, world key, origin, frame/time/dt, glass side,
texture, camera, jitter, history validity and the uses of the node.

A `Lit` node writing `Media` can supply `visibility(eye, user)`. Before culling, the renderer
uses its mean loss and reach to relax geometric detail by at most one extra pixel per pixel of
allowed error. A positive `opaque` distance must cover every ray. The renderer rounds it up
to a media cell boundary and limits the camera frustum only. Refraction and an enclosing
medium disable that limit. Inspections, orthographic and nested views skip the hint. Dry
rooms and clearings bound the fog estimate. Wisps alone never discard an instance.

`pass_resource(pass, slot, resource, previous, mip)` is the one binding call, over
`Render_Resource` tokens: surfaces (`Depth`, `Normal`, `Motion`,
`Opaque_Depth`, `Direct`, `Water_Depth`, `Shadow_Atlas`), the stage image (`Image`;
`Image_Next` in `Post`), `Media`, `Reactive` (R8 shading response), `Composition` (RG8 total
coverage and nearest sheet contribution for temporal providers) and
`Extension0`..`Extension31` from `resource_declare(renderer, name)` (idempotent by name,
renderer-wide: the same name is the same texture for every plugin, which is how one plugin reads
another's). `Water_Depth` is read-only. `Lit` splits at the nearest glass.
`Blend` runs behind the glass layer and the water, then in front of the nearest. A node that reads
`Water_Depth` gives the box of what it draws (`Node_Desc.box`): without one under the water no view
takes the background of the water apart. `blend_depth.slang` uses the bound layer depth and, in
`SLOT_GLASS_DEPTH`, the other layer (farther, it ends the interval; nearer, the fog starts at it)
to place each fragment in one interval. `Effect` has no glass.
`Opaque_Depth` normally aliases the reversed-Z hardware depth buffer. Bind it as
`Texture2D<float4>` and call `opaque_depth_at(source, pixel)` or `opaque_depth_uv(source, uv)`
from `scene.slang` to recover signed metres, zero for sky. Decode each texel before filtering.
`Depth` always sees the nearest opening. A blend that samples its depth attachment gets one
private copy for hardware tests, shared by all such draws in that view. When a temporal
provider needs the dominant sheet in `Depth`, that copy keeps the surface behind it available
as `Opaque_Depth` after the sheet replaces hardware Z.
A `Blend` node that declares a write of `Depth` tests against a copy of its own, made at each
`pass_blend_begin`. Its pipelines with `Stage_Pipeline_Desc.depth` then cover, pixel by pixel, what
the same pass draws behind them in any order; nothing after the pass sees that depth.
A `Lit` node can read `Visibility`. Binding it at slot n also takes n+1. The first holds
the main view's `StructuredBuffer<Visible_Cluster>` and the second its `Texture2D<uint>`.
Skip zero ids, nested views and nonpositive opaque depths before using
`visible[visibility_entry(id)].instance` from `visibility.slang`.
Bindings must match the declaration of the node, including `Media` for `pass_media`.
A node, custom pass or inspection that traces scene rays declares a read of `.Ray_Scene`.
The renderer binds the ray structures automatically. Do not call `pass_resource` for them.
`Geometry` runs before ray updates and cannot read them. Pose refits and the hardware TLAS build
wait for a frame with a consumer across all views. Raster bounds and pose motion still update.

Recording order is unchanged by uses (M1 of the render graph); they are the data a later scheduler
orders by.

Core stages declare their uses in `stage_contract` with the same tokens (`Glass` and `Change`
are core-only). In development builds (`USES_CHECKED`, `render/uses.odin`) the RHI logs each
texture a core stage binds, attaches, copies or barriers, and a texture of a token the stage does
not declare (or a target private to another stage) sets the renderer error, shown by
`engine.status` as `renderer_problem`. Not checked: buffers, the bindless texture table,
acceleration structures and node records (checked by `pass_resource`).

## Stages in frame order

| Stage | Scope / Parent | Role and key `pass_*` calls |
| --- | --- | --- |
| `Geometry` | 1x/frame / `Geometry` | Deformable vertices: `pass_vertices_begin`, `pass_deformable`, `pass_dispatch`. |
| `Instances` | Per view pre-cull / `Geometry` | GPU-filled batches: `pass_batch_target` + `batch_instance_write` (`batch_instance.slang`). |
| `Decal` | Per view / `Geometry` | Pre-resolve after scene decals: `pass_decal_targets`, `pass_decal_begin`, `frame_decal_emission`. |
| `Simulate` | 1st view (not `ui_only`) / `Geometry` | GPU sim with scene tables, HW rays, probes, surfaces via `pass_resource`, `pass_dynamic_lights_copy`. |
| `Mask` | Per view / `Nested` | Nested views: `pass_nested_add`/`faces`, `pass_mask_begin`..`pass_end`. |
| `Lit` | Per view / `Lit` | Declare `Depth` write and `Shadow_Atlas` read for opaque geometry. Use `pass_depth_pyramid`, `pass_opaque_pipeline`, `pass_opaque_begin` and `pass_end` once before glass. |
| `Lit` | Per view (no inspect) / `Lit` | RW `rgba16f` opaque image (`Image`, declared `Write`), `Behind`/`Front` around glass. |
| `Blend` | Per view (no inspect) / `Transparency` | Forward blend (`pass_blend_begin`, TAA coverage) & distortion (`pass_distortion_begin`), `Behind`/`Front`. |
| `Blended` | Per view (no inspect) / `Transparency` | Render-size image after every blend, before the resolve: RW `Image` in place (`Write`), which TAA or a pipeline's resolve reads. |
| `Post` | Per view (no inspect) / `Output` | Output-size resolved image: read `Image`, then bind `Image_Next` to write the next (ping-pong, never in-place). |
| `Effect` | Per `effect_views` | Offscreen UI effects (`pass_blend_begin`, empty depth). |
| `Custom` | Pipeline-placed | Compute over declared `pass_resource` slots (rejected by `frame_node`). |
| `Inspect` | `View_Inspection` | Debug `rgba16f` [0,1] overlay via `Image` (`View_Inspection.uses`; rejected by `frame_node`). |

## Restrictions of the `pass_*`

- Call `pass_post_finish(pass, fragment, source, values)` before binding `Image_Next`. Declare
  `Image` and `Image_Next` (write), plus `Opaque_Depth` and the extension texture `source` if read.
  The fullscreen fragment gets these inputs at `SLOT_PASS0`, `SLOT_PASS2` and `SLOT_PASS4`.
  `source` and the two vectors in `params.post` are optional. Return the same HDR pixel as the
  dispatch through `tonemap(input, pixel_position, hdr)`. On true, return from the node.
  On false, dispatch normally. Scaling, active HDR effects, inspection, wide capture or a
  pending pipeline need the intermediate image.
- A later Post normally needs that image too. A final node that only reads the image and
  optionally depth can offer `post_after`. Return a fragment that runs both pixel functions
  in order with the first node's inputs, or an empty name to decline for this world or effect.
  Only accept if the final node's record can be skipped entirely for that view.
- An opaque effect cut by a formula, without shadows, is a `Lit` node with `pass_opaque_pipeline`
  whose fragment calls `discard`, as `foliage_impostor.frag.slang` does. It writes depth; `Blend`
  never does.
- `pass_params` and `pass_upload` return `false` on frame-memory exhaustion (skip draw).
- Single writers: `instance_wet_set` -> `water`; `colors_load`/`instance_colors_set` -> `paint`.
- Renderer rebinds scene tables after each stage; plugins own no GPU objects (`pass_timestamp`
  groups timings).

| Resource | API & capacity | Lifecycle & rules |
| --- | --- | --- |
| View texture | `resource_declare` + `pass_texture_shape` (node declares it `Write`), bound by `pass_resource` (`EXTENSION_TEXTURE_CAPACITY` = 8/view) | 2D, 2D array, 3D, mips, `history` (`kept` false on cut/first/skip); freed after 1 idle frame; `pass_resource` is false while no node made it this frame. |
| View media | `Render_Resource.Media`, `pass_media`, `view_media`, `media_over` | Made in `Lit` by `fog`; sampled by `Blend` and forward blends (`SLOT_MEDIA`). |
| World buffer | `pass_buffer` / `_write` / `_fill` / `_held` (64) | Persists per `world` until `buffer_release` in `release`; supports indirect args. |
| Dynamic texture | `texture_add_dynamic` / `pass_texture_copy` ([dynamic](scene.md#dynamic-textures)) | Plugin-owned; transaction to create/resize; `texture_remove` in `release`. |
| Frame rows | `pass_rows_upload` / `pass_rows` | Uploaded once per `Pass.frame` into frame memory. |
| Counters / Readbacks | `pass_counters` (16, 4x `u32`, 2-frame lag) / `pass_readback` | Async end-of-frame copy; presentation-only (never `fixed`); `readback_release`. |
| Stage pipeline | `stage_pipeline` / `pass_stage_pipeline` (64) | Request each frame (0 if uncompiled); tracing needs `//! variant hw`. `cull` leaves out the back faces of a closed effect in a graphics stage (default: draws both). |

## Extension hooks and constants

Declared in plugin/project `shaders/` (`cook/shaders/extensions.odin`; emits `extensions.slang`,
`extension_hooks.slang`, `extension_probes.slang`):

- `//! mirai frame <Struct> <name>` (no engine types; separate file from hooks; written via
  `pass_extension_data`), `//! mirai needs nested_views`, `//! mirai constant`, and
  `//! mirai hook ray|lights|probes|vertex`. Lights aggregate. Each other hook has at
  most one provider per generation.
- **Media the light crosses** (`frame_media`, once a frame before the frame): up to `MEDIA_BODIES`
  (8) waters and `MEDIA_CUTS` (16) dry rooms in one list by priority (`Media_Body`: box rows from
  the world, still height, the `shape` it fills of its box (box, plane, cylinder, capsule; a
  sphere is a capsule in a cube), `ior` (0 a dry room that takes the water out, from its
  `air_floor` up), RGB `loss` 1/m, `diffuse_share`, and `optics`, textures of its loss and scatter
  by `x` and `z`), up to `MEDIA_ZONES` (16) zones that change what those waters take, scatter and
  get of the sun by their weight (`Media_Zone`), the sun pattern under one of them
  (`Media_Pattern`: 5 depth planes in two RGBA16F storage textures, side, strength, patches, focus
  square, `shafts_even`) and the band of the waves of one plane around the camera (`Media_Band`:
  displaced height and normal, side, reach). Shaders walk the 64-byte `places` of both with
  `media_next`; the rest of a water is in `bodies`. `sun_through` (one walk through the bodies,
  Fresnel at each surface left, pattern under the surface of its body, the band's displaced
  surface within reach of the still height, the mean surface elsewhere) lights opaques, glass,
  blends, particles, fog and dry cabins; `medium_through` takes lamps and probe rays (mean
  surface, the zones at the middle of each stretch: it is inlined dozens of times in a stage, so
  keep it small). If transmission changes, call `frame_medium_changed` with the combined old and
  new world bounds, or omit them for a change everywhere. This refreshes lighting without
  invalidating the geometric hits. The dry rooms go to `frame_solid_top` too, as the cuts of the
  drawn surface, and the sheet of a water reads the zones along the view (`solid_way`).
  A stage that declares the constant `MIRAI_MEDIA_EVEN` (water, glass, visibility shading) takes
  only the zones its view can meet (`media_zones_seen`: in the frustum or bent, mirrored or lit
  into it, with 20 m to spare) and, with none and no maps, holds no zone code. The others (probes,
  fog) take all, so turning the camera lights nothing again.
- **Gotcha:** Every stage including `trace.slang` or `lighting.slang` must include
  `<extension_hooks.slang>` afterwards or linking fails when hooks are active.
- Contracts: `mirai_ray_gate` (max 2 segments; shadow rays crossing block), `mirai_probe_gate`,
  two-part batch vertex hook (runs before per-material `//! vertex`, raster + swaying maps only,
  rays see rest), and `mirai_extension_light_count`/`Extension_Light` (hard-ray lights in direct).
- The instance part of a batch vertex hook receives `float3 pivot, float4 params, float4 custom,
  float time`. Supply static per-instance values through `instances_set` or `batch_set` custom.
  The raster shares moved positions with the resolve across rounds when the stream has room.
- A vertex hook can define `MIRAI_BATCH_REACH` as a function of pivot, batch vertex parameters,
  box top (origin-relative y) and declared growth in metres. Return a conservative displacement
  bound for this view. Instance and cluster culls can tighten the view and sun boxes, except
  where a Surface vertex program moves the input. The batch keeps its full bound.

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
