# Renderer and scene (`render/`)

## Renderer

- `renderer_init(r, Renderer_Desc)` takes device, drawable size, settings, optional shader
  generation, allocator and capacities.
- Callers (`host`, editor) feed scenes via `mesh_add`, `materials_set`, `texture_add`,
  `scene_update`, `scene_light_update` and extension [passes](views.md#extension-stages), then
  submit one non-blocking command buffer per `renderer_frame(r, Frame_Desc)`
  ([views](views.md#frame-and-views), [UI](ui.md#ui-world-panels-and-debug-lines)).
- Stable scenes and UI never create GPU resources or allocate Odin memory.
- `renderer_resize` takes physical pixels, UI scale and native density separately
  ([resolution](settings.md#scene-resolution),
  [units](../../mirai-platform/references/platform.md#display-scale)). Stats:
  [statistics](frame-graph.md#statistics).

## Scene and instances

- **Incremental entry & OOM.** Instances and lights enter only via
  [partial changes](#partial-scene-changes) (full replace: `scene_update(r, 0, instances, true)`).
  `scene_update`, `scene_light_update`, `materials_set` and `materials_update` reserve first; on
  OOM they return `false`, leave the scene unchanged and set `Renderer.error`.
- **Non-invertible transforms.** Zero scale or non-finite values hide the instance
  (`INSTANCE_FLAG_COLLAPSED`) with a finite AABB and no inverse; `scene_move` with an invertible
  transform restores it unless hidden by its desc.
- **Anchor & highlight.** `Instance_Desc.anchor` subtracts origin in f64 before f32 storage
  (`engine/render.camera_carried`). `highlight` picks 0, 15 editor or 15 game styles
  ([outlines](frame-graph.md#outlines)).
- **Tables (`tables.odin`).** `Table(T)`: rows the CPU holds, taken and let go in ranges, whose
  dirty ranges go up with the frame. `values` is the pool of words of the scene: what an instance
  alone shows, slot words and runs of meshes, instances and groups of batches.

## Geometry

`render/geometry.odin`, `meshes.odin`, `cull.odin`; format:
[kinds](../../mirai-assets/references/kinds.md).

- **Chains.** A mesh is chains (body, cards, pieces of a large mesh), each a chain of levels with
  one box; a level holds, of each vertex, its place in the next one, so the cull draws a fractional
  level: its whole part the level, the rest the morph. The last level has no triangles and the one
  before contracts to its middle: what is gone shrinks, nothing pops.
- **Level of a copy** (`detail.slang`): the finest whose error spans more than
  `Settings.geometry_detail` pixels is not taken; a chain of cards a mask cuts is judged by its
  `spread` (the mean) and not its `error`; under `Settings.object_size` pixels a copy is gone.
  `Frame_Desc.detail` (`Gpu_Frame.detail_eye`) chooses it from another eye.
- **Residency.** `words` and `indices` are pools of ranges; the coarsest levels that sum
  `GEOMETRY_ROOT_BYTES` a mesh stay, finer ones load whole, one at a time, where the cull left the
  finest level a view asked of each chain (`wanted`, read back). Past `geometry_memory` the finest
  nobody asked for `GEOMETRY_KEEP` frames go; short of it, `Stats.problem`. A level that arrives
  comes down one level in `GEOMETRY_ARRIVAL` seconds (`Gpu_Chain.detail`).
- **Posed meshes** (skinned, deformed, displaced) draw one level a frame, the finest the views ask
  (`poses_levels`), whose morph their posed vertices hold already.
- **Verification.** `render/geometry_gpu_test.odin`, `asset/mesh_pieces_test.odin`.

## Partial scene changes

`render_sync` feeds only `core.changes`: swap-remove gone rows, append new, `scene_update` dirty
runs, `scene_move`, `scene_tint`, then frame visual instances.

| Call | Effect & invalidation |
| --- | --- |
| `scene_move(r, descs, transforms, anchors)` | Shifts `prev_world` (motion 1 frame, rest next). Atomic validation. |
| `scene_tint(r, descs, tints, emissions, values)` | Updates tint, emission and optional `Instance_Material_Values` in the instance's block of the index pool ([block](materials.md#material-row)), in place when its size stays. |
| `scene_update(r, first, instances, truncate)` | Replaces range, appends or truncates. Matching `(object_id, copy_owner, copy_variant)` keeps motion/extension state and its block of the pool, written over where it is; unchanged rows are no-ops. |
| `scene_light_update(r, i, light)` / `scene_light_remove(r, i)` | Adds/replaces/swap-removes light; rejects `!light_gives`. The light scale settles once a frame (`scene_lights_settle`). |
| `scene_set_environment` | Updates sun, sky, background and light units. |
| `materials_set(r, mats)` / `materials_update(r, mats, rows)` | Row `n` <- `mats[n - 1]`; uploads changed ranges (full past `MATERIAL_RANGES_MAX`); reclassifies only on class change. |

- Queries: `scene_instance_materials`, `scene_instance_placed`, `scene_instance_was(r, dst, from)`,
  `instance_revision`. Uploads send touched runs (`Scene_State.touched`).

```odin
if !render.scene_update(r, 0, instances[:], truncate = true) { return r.error }
render.scene_move(r, []u32{0}, []render.Mat4{next_xform}, []render.Vec3{anchor})
render.scene_tint(r, []u32{0}, []render.Vec3{{1, 0.8, 0.8}}, []render.Vec3{{0, 0, 0}})
render.materials_update(r, materials[:], []u32{row}) // row n reads materials[n - 1]
```

## Visual instances

- `copy_owner` / `copy_variant` separate motion histories for extra instances of one entity while
  keeping its GPU `object_id`. `uniform_color` skips vertex-color tinting (programs still read it)
  and shares resident geometry.
- **Replacement** (`host.extras_instance_add` with `replace_source = true`, `hidden = true` hides
  source too): one-frame visual substitute; leaves picking, colliders, scenes and undo untouched.
- **Posed mesh** (`engine/render` `Posed_Meshes`, `posed_set`/`posed_drop`): GPU-posed copy (skin,
  `Deform`, imprint, displaced terrain) becomes the entity's mesh; owner drops pose before removing
  the mesh.

## Instance batches

`render/batch.odin`: dense instances of one mesh without per-instance table rows, sharing cull and
G-buffer with scene instances.

- **API.** `batch_set(r, handle, world, desc, instances, colors)` (handle 0 = new; load
  transaction; descriptive error without mutating on bad mesh, non-finite values or negative
  distances; set to what it holds, `batch_holds`, it changes nothing), `batch_remove`
  (generational), `batch_count`, `batch_records`, `batch_info`, `batches_revision`, `batches_wind`,
  `batch_ray` (CPU level-0 pick).
- **Layout & world.** `Batch_Desc` (`engine/render.batch_desc`; derived rows live with the batch),
  `Batch_Instance` (`batch_instance`: f32 pos, 10-bit `quat_pack`, half-float scale; static),
  optional `batch_color(tint, wet)`. Stored in the pool of words relative to snapped `ORIGIN_STEP`
  `batch_anchor`; one row after scene instances + `BATCH_GROUP` slots/group. Shaders read all
  instances via `scene_instance` (`index < instance_count` = scene, else batch). Belongs to
  `scene_world` (`batches_build`); `meshes_clear` forgets all (`batches_epoch`).
- **Tables on change.** `batches_build` writes the row and group words of each batch queued
  (`batch_queue`: set, reserved, removed) alone; a batch keeps its slots while its groups do,
  the last row takes the place of one that goes, and only dirty row ranges upload
  (`batches_upload`). The box of all is made again only when a
  box on its side goes: one change costs the same at any number of batches. Every row is
  written again in its slots when the world shown, the origin, material classes or meshes change
  (`built = false`); the group table grows by half.
- **Filled by the GPU.** `batch_reserve(r, handle, world, desc, capacity, low, high)` takes room
  for `capacity` instances and a count word before them (`table_take`: no CPU writes, no upload;
  the same room again only takes the new box/desc; the same room, box and desc change nothing).
  Each view zeroes the counts of those drawn (`Batch_State.counts`) and runs the `Instances`
  stage before its cull; `pass_batch_target`
  binds the pool to write and gives `first`, `count`, `capacity` and `anchor`, and the cull reads
  `batch_count` (the count, up to the room; row `world_inv[2].z` = first word). No flags:
  `batch_ray` never meets them. Nested views draw what the main view wrote.
- **Cull.** Box of the batch, then copy by copy; past `fade_distance` a copy takes coarser levels
  until `cull_distance`, where it takes the one without triangles. Blended triangles are ignored.
  `Batch_Flags`: `Casts_Shadow`.
- **Verification.** `mirai test render batch_test.odin` (`--no-gpu`), `batch_fill_gpu_test.odin`,
  `geometry_gpu_test.odin`.

```odin
insts := []render.Batch_Instance{render.batch_instance({2, 0, 0}, 1, {1, 1, 1})}
colors := []u32{render.batch_color({0.9, 1.0, 0.9}, 0.2)}
desc := render.Batch_Desc{
    mesh = mesh, tint = {1, 1, 1}, flags = {.Casts_Shadow},
    fade_distance = 60, cull_distance = 80,
}
batch, err := render.batch_set(r, 0, world_key, desc, insts, colors)
```

## Meshes and textures one at a time

- `mesh_add_geometry(r, geometry, slot_words)` registers the chains of a mesh (kept compressed) with
  the material word of each slot; `mesh_add` makes one level of plain vertices.
- `mesh_remove` frees its ranges and hides the instances that show it; `meshes_clear` forgets all.
  `texture_remove` removes between frames keeping handles; update referencing materials via
  `materials_set` before the next frame.

## Dynamic textures

`render/textures_dynamic.odin`: `texture_add_dynamic(r, width, height, format, srgb, name, pixels)`
makes one level of `RGBA8` (`srgb` only here), `R8`, `RGBA16` or `RGBA16F`, of the pixels or of
zeros (a new Vulkan image is undefined). Outside streaming and the pool; sampled by
`texture_index` like any texture; `texture_remove` frees it. Two writers, no third:

- **CPU rows:** `Frame_Desc.texture_writes` (`Texture_Write{texture, texels, rows}`, rows =
  `{first, count}`, zero = all), recorded after `texture_uploads_record` and before every pass,
  through `rhi.frame_alloc`; never charged to `textures_upload_budget`, so a write always lands
  in its frame. Each is checked again at record time (`texture_write_check`: gone, not dynamic,
  rows, bytes = width * rows * texel, finite halves) and a refusal goes to `r.error`. Games use
  `host.assets_texture_generate(..., format, writable = true)` and
  `engine/render.texture_write(extras, assets, id, texels, rows)` (`host.FRAME_TEXTURE_WRITES`
  a frame, via `host.extras_texture_write`).
- **GPU rows:** an extension pass copies from one of its world buffers with
  `pass_texture_copy(pass, buffer, offset, handle, rows)` (offset a multiple of 16): foliage
  trample, vfx world textures.

Custom instanced cards that cast shadows are a `batch_set` batch of a Mask material with
`.Casts_Shadow` ([batches](#instance-batches)) whose per-instance data a dynamic texture can
carry; ribbons, trails and beams are `plugins/vfx` `.Ribbon`/`.Trail`/`.Beam`
([vfx](../../mirai-world/references/vfx.md)). There is no camera-facing batch mode nor a
GPU-filled batch that casts shadows.

## Program catalog

`render/programs.odin`: `renderer_programs` loads `catalog.json`; `program_find`,
`program_defaults`, `program_parameter_set` and `program_parameter_set_texture` populate
`Material_Desc.custom_params` or `Postprocess_Desc.params` with type/range checks.

## GPU skinning

- `skin_create(r, source, influences, joint_count, morph, part)` makes a pose of a mesh: posed
  vertices, now and before, of the level the views ask. Poses of one source share influences and
  targets (`Morph_Data`, `Skin_Part_Pose`).
- `skin_update(r, handle, palette, reset_motion, morph_weights, part)` takes bind-to-local matrices
  **with inverse bind already composed** (empty `morph_weights` keeps current). Validates lengths
  and finiteness atomically; skips if unchanged. A pose that stops equalizes once.
- `mesh_remove` frees it. [Deformables](views.md#deformable-meshes) share the posed vertices.

```odin
skin, ok := render.skin_create(r, base_mesh, influences[:], u32(len(palette)))
if ok {
    render.skin_update(r, skin, palette[:], reset_motion = false) // inverse bind composed
}
```
