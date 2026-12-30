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
- **Pools & clusters (`.mesh` v6):** Immutable geometry lives in two u32 pools: vertex pool (page
  blocks + posed vertices) and index pool (clusters, page tables, levels, slot words, BLAS prim
  tables, batch instances). Instances drawn by themselves (glass, blends, decals, overlays,
  outlines) draw the clusters `cluster_draws.comp` lists per view and pass (`Cluster_Pick`: cut,
  material/program/slot, cluster frustum and pyramid tests), non-indexed, `CLUSTER_DRAW_VERTICES`
  a cluster (`gbuffer_draw.slang`). Static and skinned meshes share one DAG
  cut (`cut.slang`, `lod_error_pixels`; `POSE_FLAG_LEVEL0` locks cloth to level 0);
  `MESH_FLAG_ISLANDS` morphs foliage pop-free (rays hit level 0 at rest).
- **Detail camera & distant meshes:** `Frame_Desc.detail` overrides mesh/ray/texture LOD without
  changing view visibility. Distant meshes (`MESH_FLAG_SURFACE`) carry per-vertex surface stats
  over row 0 and stream like paged meshes. Visibility raster lists grow to `RASTER_LIST_SHARE`
  (1/3) of peak demand and spill across multiple rounds.
- **Streamed pages (`render/pages.odin`):** `MESH_FLAG_STREAMED` meshes load root pages only;
  non-root pages take whole `PAGE_UNIT_WORDS` (64 KiB) units inside 4-unit blocks of a GPU-only
  region up to `Settings.page_pool_bytes` (OOM draws root and sets `Stats.problem`). Loads decode
  into `Pages_State.staged` and publish as copies; growth moves the old region on the GPU
  (`pages_move_record`); CPU readers decode non-root pages from their blocks. Invariant: a page is
  resident iff all parent pages are resident (missing parents load topmost missing ancestor first).
  `cull_clusters` requests `child_page` by error priority; frames load up to `PAGE_LOAD_WORDS` and
  evict LRU leaves unstamped for `PAGE_KEEP` frames and outside traced ray cuts.
  `renderer_pages_settling` follows cull feedback through successive refinements. Call it after each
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
- Entities take rows in blocks of `DRAWN_BLOCK`; rows without one are hidden (`scene_absent`) and
  visual instances start at the next block, so spawns keep their index and the rows of batches.
  `instance_object` of an empty row is 0. An unchanged visual instance is not given again.

## Instance batches

`render/batch.odin`: dense instances of one mesh sharing cull, visibility, and rays with scene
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
  `Instances` stage; `pass_batch_target` writes instances; optional `Moving` allocates companion
  `previous` words read via `scene_instance<true>`; `Casts_Shadow` casts sun-map raster shadows
  bounded by `max_scale` without enrolling in RT/TLAS/CPU BVH; no ray flags; nested views draw
  what main view wrote).
- **Cull & rays:** Batch AABB -> instance AABB -> cluster cut + dither fade + `instance_min_pixels`
  (every instance but viewmodels; 2 px Low, 1.5 Medium, 1 above).
  `Batch_Flags`: `Casts_Shadow`, `Ray_Visible`, `Rays_Only` (requires a ray flag), `Moving`. HW
  builds native TLAS instances at rest via `tlas_batches.comp`.

- **Stand-ins (`render/stand_in.odin`, `stand_ins_find` of `engine/render`):** `render_sync` draws
  `Mesh_Renderer`s that stay as they are for 60 frames with a batch where 8 or more share mesh,
  materials, tint, layers and shadows in a 48 m cell. Their rows stay, hidden, at their index. Any
  change (move, values, visibility, highlight, pose, material, wetness, painted colors) gives an
  entity its own row in that frame; neither swap marks light or history as changed. An extension
  that tells pixels by row or object calls `instance_alone`. A transform the packing would put over
  1 mm (or 1/4000 of its size) off stays out, as do glass, blends, poses and vertex programs.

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
While a load owns the whole frame, `Frame_Desc.urgent_geometry` lifts the decode limit and raises
the deferred build budget. The shared byte limit and queue capacity still apply. Direct and queued
static BLAS builds share a submission limit of 262,144 triangles or 128 builds. An indivisible
larger cut runs alone. Between frames, synchronous geometry publication drains in bounded batches.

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
  skip refit; still poses equalize once). A pose traces cut 0 near the eye and coarser cuts by
  `ray_cut_distance`, as static meshes do; the nearest instance that shows it decides
  (`pose_ray_cut_follow`). The error is that of the mesh at rest, not of the bend. `Skin_Pool`
  uploads only dirty joint/morph rows. `Stats.ray_builds` (`engine.status` `detail:true` →
  `ray_builds`) counts the last frame's native operations: pose BLAS new/refit/rebuilt
  (`pose_blas_select`) and TLAS builds/refits.
- **Recompute tangents (`pose_recompute_tangents_set`):** Classifies vertices once per LOD on CPU:
  unshared interior vertices resolve in LDS (`pose_tangents_accum.comp`), while seam/boundary welds
  use 32-bit fixed-point atomics (`pose_tangents_resolve.comp`) across Vulkan/Metal. Runs after
  skinning, `.Geometry` deformers, and `//! vertex`, before `pose_bounds.comp` / ray refit.
  `pose_mark_external_read` keeps non-instance GPU readers (VFX surface/bones) active.
