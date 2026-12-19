# Frame graph

Passes run on GPU; CPU uploads dirty data through the frame ring. Texture views record before
window views. Passes 2–15 form standard `Full`; custom [pipelines](views.md#render-pipelines) may
omit or interleave stages.

## Passes

1. **upload & air:** Dirty skinning, instances/materials/lights + [tree](lights.md#local-lights),
   `Geometry` extensions, ray refit + hw TLAS, whole-mesh indices, and
   [atmosphere](gi.md#atmosphere) tables (`air`) / per-view sky row + aerial on move.
2. **cull (phase 0):** `cull.comp`, `cull_clusters.comp`, `cull_bins.comp` (prev transform vs prev
   pyramid, cluster DAG `cut.slang`, frustum, normal cone). Bins clusters (two-sided/tested
   depth-bucketed nearest-first), activates Surface program resolves and glass dispatches.
3. **visibility & resolve:** Per-round compute (`raster_lists.slang`, up to `RASTER_ROUNDS`;
   `raster_programs.comp` + indirect `raster_vertices__<Program>.comp` for vertex programs) ->
   indexed indirect `visibility.slang` (tested uses fade + [mask map](materials.md#alpha), no
   programs) -> `vis_classify.frag` 16-bit program depth -> early-Z equal resolve once/pixel
   (`gbuffer_build.slang`; read G-buffer strictly via `include/gbuffer.slang`). Outside plain
   views, rows whose materials hold no layer but unlit resolve with the `lean` constant (no layer
   code); the others draw at `PROGRAM_ROWS_LAYERED`, the only storage writer. Reflectance/layers
   targets are allocated on first use. With a single ordinary writer, layers use sparse RGBA32
   storage. With programmed layers, all draws use one attachment. Transmission, subsurface and
   stylized payloads fit R32 when no opaque row needs a coat, fuzz or anisotropy and no extension
   requests layers. Views share the layout and retain a wider target until the world changes.
4. **occlusion & extension geometry:** Farthest reversed-Z depth pyramid -> phase 1 retest/raster
   -> rebuild pyramid (`Stats.cull_dropped` grows lists and caches peaks in `Capacity_Marks`) -> sun
   atlas (`shadow receivers`/`cull`/`lists`/`raster`, when the plan has `Direct`, so `Simulate` and
   later stages read this frame's maps via `.Shadow_Atlas`). Runs `Simulate` (1st window view, or
   texture view if textures-only), `Gbuffer`, `Mask`, and [nested](views.md#nested-views) G-buffers.
   Pre-resolve [decals](materials.md#decals) (`cluster_draws.comp`, `decal.vert`/`frag`, `Decal`
   stage) apply in resolve (`decals` constant). Post-resolve `rest.comp` writes swaying batch
   displacement (zero hook clears pixel without rebuilding triangle).
5. **direct:** Light grid, `direct_maps` (over the sun atlas drawn in step 4), SW-only
   `direct_rays`, `direct_samples`, `direct_points`, `direct_spread`, tile classes
   (`direct_classify`), `direct_filter` ([direct light](lights.md#direct-light-of-a-view)).
6. **ddgi:** First window view updates [probe volume](gi.md#probe-volume) by priority (still scenes
   update only time-reading Surface programs).
7. **contact:** [Contact occlusion](gi.md#contact-occlusion) screen horizon (+ short rays with
   `detail_rays`) + probe light.
8. **composite:** `direct + indirect_compose + emission` (or
   [inspection](settings.md#inspection-modes))
   + aerial + background [grid](#reference-grid) + `Lit` (splits behind/front around glass when
   glass is visible).
9. **overlay:** Up to 4 Surface materials/instance over opaque/masked (depth-equal, no write, out
   of BVH/TLAS).
10. **translucent:** Peels the nearest layers of glass and lit blends; draws additive blends and
    overflow (past the layers) back-to-front (additive feeds `Targets.reactive`).
11. After rear `Blend`, shade [glass](materials.md#glass) layers back-to-front. Run front
    `Lit`, integrate the eye path in `glass_inside`, then run front `Blend`. With no layers,
    `glass_inside` preserves the fog already integrated over the path. Distortion uses
    `distortion.frag` via shared `scene_copy`, feeding `Targets.reactive`.
12. **blended:** The `Blended` stage over the render-size image before the resolve (lens depth of
    field), in place, so TAA and a pipeline's own resolve (FSR) read it.
13. **taa:** Upscales to resolved size (10% moving, <= 64-frame still average, 3x3 YCoCg clamp,
    `Targets.reactive` + shadow-change marks, depth in alpha, disocclusion reset). A thick open
    sheet in the nearest glass layer reprojects at its world position and depth. Thin panes
    retain the opaque motion beneath them.
14. **exposure & HDR post:** Pre-TAA [exposure](display.md#exposure) meter (end of the last of
    `Transparency`, `Lit`, `Composite`), `Post` stage, ordered
    HDR PostProcess stack (`renderer_set_view_postprocesses` / `renderer_set_postprocesses`,
    mid-gray 0.18).
15. Exposure + [display transform](display.md#display-transform) + triangular 8-bit dither
    -> [outlines](#outlines) -> LDR PostProcess -> world panels -> debug lines ->
    [UI layers](ui.md#ui-world-panels-and-debug-lines).
16. **present:** Copy to swapchain; retains LDR for `renderer_capture`.

## Outlines

Unified editor (`Renderer.highlight`) and game (`Renderer.outlines`, `outline_level`) via
`Instance_Desc.highlight` (editor overrides game). Drawn unjittered at point resolution after
G-buffer (`mirai_outline` sees game styles only), occluded against 2x2 scene depth (`behind`
scale), filtered over conservative screen bounds into tonemap. `outline_only` draws mask only.

## Reference grid

`Environment.ground_grid` draws a procedural Y=0 plane in composite background (antialiased, depth-
limited, TAA-reprojected, zero meshes/shadows/picking); updates via `scene_set_environment` without
TLAS rebuild.

## Statistics

- `renderer_stats` reports GPU intervals (`cmd_timestamp` under `host.profile_request` /
  `rhi.timestamps_want`), cull/probe/ray counts, capacity drops, textures/memory, and
  `Stats.counters`. `renderer_gpu_submissions` / `renderer_gpu_clear` capture every submission of a
  host frame (calibrated timestamps aligned to `time.tick_now`).
- **Pass times:** Vulkan writes a timestamp after all prior commands at each mark. Metal samples
  only at encoder boundaries, so a timed frame ends the encoder and waits for the prior work at each
  mark (event signal/wait); a pass runs from the previous pass's end to its last encoder end
  (small encoders' start samples precede the wait), so passes never overlap or exceed the frame.
  Timed frames lose the overlap between passes (measured within noise on M4); overlap inside a pass
  stays and frames without timings keep all of it.
- **Commands & kinds:** RHI counts draws, indirects, dispatches, and pipeline binds per pass on CPU
  (`rhi.Pass_Commands`, zero queries). Counts split by `Draw_Kind` (`Static`, `Skinned`, `Terrain`,
  `Foliage`, `Impostor`, `Grass`): `tested_kinds` vs `visible_kinds`, plus sub-pixel
  `small_triangles` / `rastered_triangles` (and per-level `Shadow_Stats`).
- **Per-mesh/material cost (`profile.cost`):** `renderer_cost_ask` / `renderer_cost` bind the
  `cost` constant pipelines (`.Debug` feature, made on request) on the first non-cut window frame
  (visibility pixels + forward fragments); no generation compiles a stage of its own for them.
