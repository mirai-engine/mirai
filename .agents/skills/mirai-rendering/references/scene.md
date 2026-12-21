# Renderer and scene (`render/`)

## Renderer

`renderer_init(r, Renderer_Desc)` takes device, drawable size, settings, optional shader generation,
allocator, and capacities. Callers (`host`, editor) mutate scenes via `mesh_add`, `materials_set`,
`texture_add`, `scene_update`, `scene_light_update`, and extension
[passes](views.md#extension-stages), submitting one non-blocking command buffer per
`renderer_frame`. Stable frames never allocate Odin memory or create GPU resources.
`renderer_resize` takes physical pixels, UI scale, and native density separately
([resolution](settings.md#scene-resolution)).

## Scene and instances

- **Incremental entry & OOM:** Instances and lights enter only via
  [partial changes](#partial-scene-changes) (`scene_update(r, 0, instances, true)` for full
  replace). GI wakes only around added/removed/look-changed instances (not `highlight`).
  `scene_update`, `scene_light_update`, and `materials_*` reserve first and leave scene unchanged
  on OOM (`Renderer.error`).
- **Non-invertible transforms:** Zero scale or non-finite transforms hide the instance
  (`INSTANCE_FLAG_COLLAPSED`, finite AABB, no inverse/hw transform) until restored by `scene_move`.
- **Anchor, highlight & shadows:** `Instance_Desc.anchor` subtracts origin in f64 before f32
  storage. `highlight` selects 0, 15 editor, or 15 game styles
  ([outlines](frame-graph.md#outlines)). `shadowless` skips shadow maps/rays (`RAY_UNSHADOWED`)
  while keeping raster and surface rays.
- **Chains & pools (`.mesh` v17):** A mesh is chains of levels, the finest first and the last
  empty ([mesh](../../mirai-assets/references/kinds.md#mesh)). Registering cuts every level into
  clusters (`level_clusters`: <= `CLUSTER_TRIANGLES` triangles, <= `CLUSTER_VERTICES` vertices,
  rows in the index pool) whose vertices and triangles are words of the decoded level block in the
  vertex pool. Static and skinned meshes share one cut per chain (`cut.slang`; on the CPU
  `chain_detail_near`): the coarsest level whose error is within `Settings.geometry_detail` times
  the distance from the player (`Frame_Data.detail_eye`) to the chain's box, the same in every view
  and whichever way it looks, with vertices on the way to the next level (`block_place`) so
  transitions morph without seams. Body and cards chains share one error per level
  (`Mesh_Level.error`), whatever the material.
  Past one optical depth of the media the eye looks through (`Frame_Data.detail_footprint.zw`)
  the allowed error grows, at most twofold. `POSE_FLAG_LEVEL0` poses the finest levels alone
  (cloth, deformers). Instances drawn by themselves (glass, blends, decals, overlays, outlines)
  draw the clusters `cluster_draws.comp` lists per view and pass (`Cluster_Pick`: the cut of their
  chains, material/program/slot, cluster frustum and pyramid tests; the highlight takes the
  finest resident levels), non-indexed, `CLUSTER_DRAW_VERTICES` a cluster (`gbuffer_draw.slang`).
- **Detail camera:** `Frame_Desc.detail` overrides the eye of level selection, ray cuts and
  texture LOD without changing view visibility. Visibility raster lists grow to
  `RASTER_LIST_SHARE` (1/3) of peak demand and spill across multiple rounds.
- **Streamed levels (`render/levels.odin`):** the coarsest levels of a mesh, up to
  `GEOMETRY_ROOT_WORDS`, are its root and stay; a mesh with more is `MESH_FLAG_STREAMED` and keeps
  the compressed blocks of the rest. The cull writes the finest level any copy of each chain asks
  for and the CPU adds what batches ask; `MAX_FRAMES_IN_FLIGHT` frames later a chain coarser than
  asked loads its next finer level, up to `LEVEL_LOAD_WORDS` a frame and within
  `Settings.geometry_memory` (0: a share of the device, `geometry_memory`). A level decodes into
  the fixed staging of the loads and the next publication copies it to its range of the vertex
  pool with the row that names it; only the GPU holds that range, CPU readers decode the level
  from its compressed block (`pooled_level_block`), and a level larger than the staging stays in
  the root. Past the memory, levels no copy asked for in `LEVEL_KEEP` frames and outside traced
  ray cuts go; a chain draws no finer than what is resident (`Gpu_Chain.detail`), and a lack of
  room sets `Stats.problem`.
  `renderer_levels_settling` follows the asks through successive refinements. Call it after each
  draw, reset the tracked frame to zero on a new view and bound the wait at the caller.

## Partial scene changes

`render_sync` pushes only `core.changes` (unchanged frames touch zero rows):

| Call | Effect & invalidation |
| --- | --- |
| `scene_move(r, descs, transforms, anchors)` | Shifts `prev_world`; updates hw TLAS; refits sw TLAS (rebuilds past `TLAS_REFIT_SLACK` 1.5). Atomic validation. |
| `scene_tint(r, descs, tints, emissions, values)` | Updates tint/emission/`Instance_Material_Values` in index-pool block ([block](materials.md#material-row)); wakes nearby GI. |
| `scene_update(r, first, instances, truncate)` | Replaces/appends/truncates; matching `(object_id, copy_owner, copy_variant)` keeps motion, extension state, and pool block. Settles TLAS once; wakes GI up to 8 m. |
| `scene_light_update` / `scene_light_remove` | Adds/replaces/swap-removes light; settles units, blackout, and [light tree](lights.md#light-tree) once. |
| `scene_set_environment` | Updates sun, sky, background, and light units without rebuilding TLAS. |
| `materials_set` / `materials_update` | Row `n` <- `mats[n - 1]`; uploads dirty ranges. Reverse links from rows to instance slots and overlays queue each user once for classification or a local GI update (`material_mark`). Batches use their bounds. |

## Visual instances

- `Generated_Mesh.origin` shifts mesh placement in entity-local metres (changing origin resets
  motion history). `copy_owner`/`copy_variant` separate motion histories for extra instances of one
  entity while keeping `object_id`; `uniform_color` skips vertex tint.
- `host.extras_instance_add(replace_source = true)` substitutes visuals for one frame without
  touching picking, colliders, scenes, or undo.
- `Posed_Meshes` (`posed_set`/`posed_drop`) swaps an entity's mesh to a GPU-posed copy (skin,
  deform, imprint, displaced terrain); `Posed_Mesh.replace_source` allows new topology with the
  same material slots (drop pose before removing source).

## Instance batches

`render/batch.odin`: dense instances of one mesh sharing cull, G-buffer, and rays with scene
instances (read via `scene_instance` past `instance_count`, anchored to snapped `ORIGIN_STEP`
`batch_anchor`, scoped by `scene_world`; `meshes_clear` bumps `batches_epoch`):

- **Direct & staged updates:** `batch_set` updates immediately (load transaction; no-op when
  `batch_holds` matches; rejects non-finite/negative scales; scale 0 hides an instance while
  keeping its index/color/custom). `batch_stage` + `batch_status` + `batch_publish` prepare a
  hidden replacement while the old version draws (pass `initial = true` only when no old version
  exists; remove staged blocks on `Failed`/cancel).
- **Incremental tables:** `batches_build` updates only queued batches (`batch_queue`) and uploads
  dirty row ranges (`batches_upload`); full rebuild only on world/origin/class/mesh change.
- **GPU-filled (`batch_reserve`):** Reserves capacity + count word (zeroed per view before
  `Instances` stage; `pass_batch_target` writes instances; no ray/shadow flags; nested views draw
  what main view wrote).
- **Cull & rays:** Batch AABB -> instance AABB -> chain cut + dither fade. With
  `Batch_Desc.group_spacing`, instances tag a rank and group size (`Batch_Instance.scale[3]`);
  `shaders/include/group_lod.slang` keeps as many of each group as keep their spacing at 20 px
  from the player, at least one, growing the last in and spreading the kept over the ground of
  the rest (raster only: rays see every instance). `Batch_Flags`: `Casts_Shadow`, `Ray_Visible`,
  `Rays_Only` (requires a ray flag). HW builds native TLAS instances at rest via
  `tlas_batches.comp`.

## Meshes and textures one at a time

`mesh_add_geometry` registers encoded geometry, slot words, and ray cuts. `mesh_remove` frees
ranges without compacting, hides referencing instances, and defers BLAS destroy. `texture_remove`
removes between frames (update referencing materials via `materials_set` before next frame).

## Dynamic textures

`texture_add_dynamic` creates a texture outside streaming and the pool. It accepts `RGBA8`
(optionally sRGB), `R8`, `RGBA16` and `RGBA16F`. Sample via `texture_index` and release via
`texture_remove`. The base level takes the initial pixels. Additional mip levels start at zero.

- **CPU rows:** `Frame_Desc.texture_writes` (`engine/render.texture_write`,
  `host.assets_texture_generate` with `writable = true`) uploads via `rhi.frame_alloc` outside
  upload budget (guaranteed same frame; bad row/size/non-finite half sets `r.error`).
- A GPU pass uses `pass_texture_copy(pass, buffer, offset, handle, rows, levels)`. Supply one
  byte offset per lower mip in descending size. All offsets must be 16-byte aligned. The pass
  checks the entire chain before copying the requested base rows and the lower levels.
- **GPU in place:** with `storage = true` (`R8`, `RGBA8` without sRGB, `RGBA16F`), dispatches
  write its levels directly: `pass_texture_bind(pass, slot, handle, mip)` binds one level as a
  storage texture to write or a sampled one to read, and `pass_texture_settle(pass, handle)` after
  the last write hands it back to `texture_index` readers. The texture table admits `Sampled`
  plus `Storage` textures (`rhi.table_usage`); no buffer or copy is involved.

Shadow-casting custom instanced cards use `batch_set` with a `Mask` material + `.Casts_Shadow`
(optionally reading a dynamic texture); ribbons/trails/beams use `plugins/vfx`. No camera-facing
batch mode or shadow-casting GPU-filled batch exists.

## Geometry publication

`renderer_commit_geometry` publishes dirty pool ranges, mesh rows, and native BLASes using per-
flight/immediate staging. `render/pools.odin` grows pools with slack via GPU copy; OOM sets
`Stats.problem` and blocks same-size retries until freed. CPU mirrors reserve virtual address space
and commit on demand (`meshes_clear` decommits). Missing mandatory native BLAS cuts hide instances/
poses/batches until built; switching to HW RT stays on SW until all mandatory cuts finish
(`hardware_ray_tracing_active`, `hardware_rt_note`).

## Geometry over several frames

`render/geometry_uploads.odin`: fixed `GEOMETRY_UPLOADS` queue, zero stable-frame allocs.
`mesh_add_over_frames` refuses when full (`mesh_upload_room`; keep geometry/cuts alive while
`mesh_upload_pending`). Shares `UPLOAD_FRAME_BYTES` (4 MiB/frame) with `texture_uploads_record`
(textures capped at half while geometry waits). `geometry_uploads_install` commits whole meshes +
mandatory native cuts before passes; incomplete/failed meshes stay `INSTANCE_FLAG_COLLAPSED`;
`geometry_uploads_retire` reveals completed meshes between frames.

## Program catalog

`render/programs.odin` loads `catalog.json`; `program_find`, `program_defaults`, and
`program_parameter_set*` populate validated `Material_Desc.custom_params` /
`Postprocess_Desc.params`.

## GPU skinning

- `skin_create` registers a GPU-deformed copy (poses of one source share bind data; poses >
  `UPLOAD_FRAME_BYTES` stream over frames). `skin_update` uploads bind-to-mesh matrices **with
  inverse bind already composed** and morph weights (atomic validation; skips unchanged).
- Pre-cull compute applies morphs + skinning, saves previous positions, and refits active ray
  structures (native BLAS rebuilds every `SKIN_REBUILD_INTERVAL` refits; untraced/below-error poses
  skip refit; still poses equalize once). `Skin_Pool` uploads only dirty joint/morph rows.
  `Stats.ray_builds` (`engine.status` `detail:true` → `ray_builds`) counts the last frame's
  native operations: pose BLAS new/refit/rebuilt (`pose_blas_select`) and TLAS builds/refits.
- **Recompute tangents (`pose_recompute_tangents_set`):** Classifies vertices once per LOD on CPU:
  unshared interior vertices resolve in LDS (`pose_tangents_accum.comp`), while seam/boundary welds
  use 32-bit fixed-point atomics (`pose_tangents_resolve.comp`) across Vulkan/Metal. Runs after
  skinning, `.Geometry` deformers, and `//! vertex`, before `pose_bounds.comp` / ray refit.
  `pose_mark_external_read` keeps non-instance GPU readers (VFX surface/bones) active.
