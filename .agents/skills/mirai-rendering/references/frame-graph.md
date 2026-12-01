# Frame graph

Passes run on the GPU; the CPU uploads what changed through the frame ring. Texture views record
before window views. Passes 2 to 10 form the standard pipelines; custom
[pipelines](views.md#render-pipelines) may interleave stages.

## Passes

1. **upload & air.** Levels of meshes that arrived ([residency](scene.md#geometry)); dirty poses,
   instances, batch rows, values, materials, lights, items and draws of the cull;
   [atmosphere](light.md#atmosphere) tables and per-view sky row / aerial on eye or sun move;
   `Geometry` extensions; one [ground color](materials.md#ground-color) bake.
2. **cull** (`cull_items`, `cull_copies`, `cull_draws`, `cull_lists`; `render/cull.odin`). An *item*
   is the copies of one slot of one chain of an instance or a batch. Items, then the copies of
   batches in chunks of 64, are tested against the planes, the size on screen, layers and the
   pyramid of the frame before; a copy seen takes its level and morph
   ([detail](scene.md#geometry)), a *pick* of its draw. Counts become starts by prefix sum, and
   only draws with copies go to the arguments of their class of pipeline
   (`draw_indexed_indirect_count`). Copies the old pyramid hides go to `cull_late` with the new one.
   Buffers grow by readback to what the views see.
3. **visibility & pyramid** (`visibility.vert/frag`). `copy + 1` and triangle in RG32, reverse Z,
   early then late; masked and faded pixels alone are tested. `hiz.comp` builds the pyramid of the
   farthest depth.
4. **decals.** While the scene has a [decal](materials.md#decals) or layers, or an extension asks
   for `Decal`: `entry_draws.comp` gives each entry its level and its draw, `decal.vert/frag` draw
   them into the decal targets, then the `Decal` stage.
5. **resolve** (`program_tiles.comp`, `resolve.vert/frag`). A tile of 8 px lists its programs; a
   program draws its tiles with one indirect draw, each pixel builds its triangle once with analytic
   derivatives (`Mirai_Dual`) and evaluates its material once. Writes the G-buffer (below), motion
   and linear depth; one pixel in sixteen reports the texture levels it samples.
6. **simulate, gbuffer, mask, nested.** `Simulate` (first window view), `Gbuffer`, `Mask` and the
   G-buffers of [nested views](views.md#nested-views).
7. **[light](light.md) & shade** (`light.odin`). Sky light at the eye, `light_tiles`, the cull and
   the maps of the sun, the sky, the local lights and what surrounds the eye, `ambient`, then
   `shade.comp` in the lists of tiles of `shade_tiles.comp` (plain, layered, sky): the light of each
   pixel over its emission and the air between, or an
   [inspection mode](settings.md#inspection-modes); `subsurface`.
8. **blend** (`blend.odin`, `blend.vert/frag`). The nearest depth of what blends, then `Lit` and
   `Blend` of extensions behind it, the copy of the image (`scene_before`: what shows through, and
   the reflections of the next frame), the surfaces the farthest first (lit by clusters, reflecting
   the image, refracting, absorbing; they write depth, motion and linear depth), `Lit` in front,
   the sheets (unlit or rough without transmission), `Blend` in front and `distortion`.
9. **taa** (`taa.comp`). Upscales to the window: 10% moving, <= 64-frame still average (4x16
   jitter), 3x3 YCoCg variance clamp, exposed weights, `Targets.reactive`, disocclusion reset.
10. **exposure, post, tonemap, UI, present.** Pre-TAA [exposure](display.md#exposure) meter, `Post`
    stage, HDR PostProcess stack, [PBR Neutral](display.md#display-transform) with 1-LSB dither,
    [outlines](#outlines), LDR stack, panels, lines, [UI](ui.md#ui-world-panels-and-debug-lines).

### G-buffer

| Target | Format | Holds |
| --- | --- | --- |
| `image` | RGBA16F | emission; `shade` adds the light |
| `albedo` | RGBA8 sRGB | base color, metallic |
| `normal` | RG16 | shading normal, octahedral |
| `surface` | RGBA8 | roughness, occlusion, normal of the triangle (octahedral) |
| `extra` | RGBA32 uint | 0 for most pixels; else f0, f90, the layer bits and their values |
| `motion`, `linear_depth` | RG16F, R32F | where the pixel was; distance along the view |
| `depth`, `visibility` | D32F, RG32 uint | reverse Z; copy + 1, triangle |

`gbuffer_output.slang` packs; only `gbuffer.slang` reads:

```slang
#define GBUFFER_ALBEDO SLOT_PASS0
#define GBUFFER_NORMAL SLOT_PASS1
#define GBUFFER_SURFACE SLOT_PASS2
#include "gbuffer.slang"

Gbuffer_Pixel g = gbuffer_read(p);
```

## Outlines

- Unified editor (`Renderer.highlight`) and game (`Renderer.outlines`, `outline_level`,
  [`Outline`](../../mirai-gameplay/references/libraries.md#render)) via `Instance_Desc.highlight`
  and `Highlight_Style`. Editor levels override and cover game styles (`instance_outline`,
  [editor shapes](../../mirai-editor/references/editor.md#figures-of-whoever-works)).
  `highlight_levels_shown` lists active levels (all game styles stay active for PostProcess masks).
- **Mask, occlusion & filter.** Drawn after G-buffer into own depth at unjittered point resolution
  (ignores `Settings.resolution`), honoring alpha cutoff; PostProcess (`mirai_outline`) sees game
  styles only. Occlusion tests 2x2 scene depth (`include/highlight.slang`), scaling by
  `Highlight_Style.behind`. Premultiplied compute filters conservative screen bound (+ radius; full
  screen if crossing camera plane) for tonemap; camera move updates bound without scene
  rebuilds. `outline_only` draws only in mask (`highlight_drawn`).

```odin
r.outlines.width = 2.5
r.outlines.colors[0] = {0.2, 0.9, 1.0, 1.0}
r.outlines.behind[0] = 0.3
inst.highlight = render.outline_level(1)
```

## Reference grid

- `Environment.ground_grid` draws a procedural Y=0 plane in composite background (antialiased
  lines, X/Z axes, quadrants, distance fade), depth-limited, blend-attenuated, TAA-reprojected,
  with no meshes/picking/bounds. `scene_set_environment` updates it.

## Statistics

- `renderer_stats` reports GPU intervals (`cmd_timestamp` under `host.profile_request` /
  `rhi.timestamps_want`, else `frame`), cull counts, capacity drops
  ([UI](ui.md#capacities)), textures/memory/compression ([materials](materials.md#textures)) and
  `Stats.counters`.
- Intervals align to `time.tick_now` (Metal encoder boundaries + CPU/GPU pair; Vulkan
  `VK_KHR_calibrated_timestamps`/EXT, else placed late at collect). `renderer_gpu_submissions` /
  `renderer_gpu_clear` (`rhi.frame_timings`) capture every submission of a host frame
  (`Stats.timings` holds only the last finished).
- **Commands.** The RHI counts on the CPU, where a command reaches the GPU (Vulkan: when a render
  pass replays), the draws, indirect draws and their records, dispatches and pipeline binds of each
  `cmd_timestamp` pass and of the whole frame, in the frame slot (`rhi.Pass_Commands`): no query,
  no readback. `Gpu_Timing.commands` splits them by pass in a frame with passes;
  `rhi.frame_commands` / `Stats.commands` give the frame's total either way.
  `Stats.pipelines_compiled` counts the pipelines compiled since the frame before that the store
  did not hold; `Stats.transient_bytes` what the last frame took of its upload ring
  (`rhi.frame_transient_bytes`).
- **Counts** (of the first window view, two frames late): `copies` in sight, `copies_drawn`,
  `draws`, `triangles_drawn`; `geometry_held`, `geometry_loading`; `Frame_Counts` of the frame in
  each kept submission.
- **Cost by mesh and material (`profile.cost`).** `renderer_cost` reads back, when asked, what the
  cull and the raster of the last view left: copies and triangles of its draws and the pixels each
  owns. No frame counts anything for it.

```odin
for sub in render.renderer_gpu_submissions(r) { _ = sub.timings }
render.renderer_gpu_clear(r)
cost, problem := render.renderer_cost(r, context.temp_allocator)
_ = cost; _ = problem
```
