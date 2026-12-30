# Settings and inspection modes

## Settings

- `render.Settings` defines per-effect budgets; `renderer_apply_settings` validates atomically
  between frames (`false` leaves state unchanged). `DEFAULT_SETTINGS` = High; CPU devices start
  with `CPU_DEVICE_SETTINGS`. VSync/frame-limit live on presentation (`swapchain_set_vsync`);
  exposure lives on cameras/volumes ([exposure](display.md#exposure)).
- **`trace_mode` & `Graphics_Settings.ray_tracing`:** `graphics_effective`
  (`engine/render/graphics.odin`) is the single source of truth reporting effective vs requested
  tracer, antialiasing, and frame generation with cause. Switching tracer builds missing
  pipelines/structures ([BVH](gi.md#bvh-and-acceleration-structures)); Metal is hardware-only.
- **Minimal rebuild on change:** Only affected resources recreate so slider drags keep histories/
  probes — main targets on `resolution` (only these wait for device); probe volume on
  shape/`sun_shadows` (gather-only on `light_budget`/`sun_radius`); TAA on `sun_shadows`; texture
  levels on `texture_max_size`/`texture_pool_megabytes`; the shadow atlas when `sun_distance`
  (`Graphics_Settings.shadows`) changes its shape. `page_pool_bytes` recreates nothing.
- **Light probes (`Graphics_Settings.light_probes`):** Low 128x64, Medium 256x96, High 256x128
  (grid 24), Ultra 512x256 (grid 32 + `detail_rays` for contact occlusion and traced sun
  transmission). `texture_memory`/`geometry_memory` at 0 are automatic (untouched by presets):
  the page region of streamed meshes grows past its default as the views ask, up to half of the
  texture pool past its minimum, which gives up what the region holds (`page_pool_shared`).

## Scene resolution

- `Settings.resolution` targets spanned window lines (capped at 1 px/point on Retina and floored at
  `RENDER_SCALE_MIN`; `RESOLUTION_NATIVE` = full lines; `0` Auto draws `Settings.render_scale` of
  the point lines, `resolution_auto`). Texture views render at texture size; CPU devices keep 360
  lines.
- TAA resolves at 1 px/point (`Targets.resolved_width`: Post stage, HDR PostProcess, and TAA
  histories run here; tonemap scales bilinearly to drawable; frame generation uses drawable size;
  UI, panels, lines, and outlines draw at full drawable resolution). Surface textures bias mip by
  `log2(render / resolved)`.
- `Graphics_Settings.resolution` defaults to Auto (0) and is never modified by presets (presets are
  applied via `graphics_preset_apply`, never stored); chosen lines, Native included, win over the
  preset's `render_scale` (Low 50, Medium 67, High 83, Ultra 100 %). Antialiasing techniques have
  no independent scale. The editor reports explicit resolution alongside the matched preset.
- Texture side limits are 1024, 2048, 4096 and 4096 pixels from Low through Ultra.
- **Presets scale per-pixel work:** besides the render scale, Medium takes 7 light samples and
  coarse cinematic diffusion. Only High and Ultra enable contact shadows. Low keeps shadow maps
  and the smallest probe budget, with one light sample and no contact occlusion or cinematic
  diffusion. No preset changes antialiasing, resolution, dynamic resolution, frame limit or VSync.
- **Default preset by GPU class:** `graphics_settings_for_device` picks the preset of
  `graphics_gpu_index` against `GRAPHICS_GPU_INDEX_PRESETS` (Medium 25, High 60, Ultra 200):
  Apple M-series by generation and tier from the device name (M1 15, +5 per generation, Pro x1.8,
  Max x3.6, Ultra x7.2), discrete GPUs with ray queries by memory (8 GB = 100), discrete without
  them 40, integrated 15; capped at Medium without ray queries. `MIRAI_GPU_INDEX=<n>` overrides it.

- **VSync or a frame limit, never both:** VSync, the default, sets `frame_limit` to 0; a limit above
  0 turns VSync off. `graphics_pacing_settle` compares with the values before: the one that changed
  wins, and VSync wins when both turned on or files set both. A game settles each frame
  (`graphics_preset_sync`); the editor settles each value before it keeps it.

## Dynamic resolution

- `Graphics_Settings.dynamic_resolution` (on by default, no preset changes it) sets
  `Settings.frame_budget_ms` = 0.9 of a frame of the cap (`graphics_frames_shown`: frame limit or
  VSync refresh; none uncapped or under `MIRAI_DYNRES=0`) and `Settings.dynamic_least` from
  `GRAPHICS_DYNAMIC_LEAST` (Low 0.5, Medium 0.6, High 0.65, Ultra 0.75 of each target side).
  `dynamic_resolution_least` also keeps 67% of each resolved side. A larger output may go
  lower if the input still covers 1920 by 1080 pixels, matching the longer sides. The stricter
  floor wins across window views. A smaller explicit target keeps its full size. Medium at
  1440 by 900 therefore holds 965 by 603 even when over budget.
- `render/dynamic_resolution.odin`: `dynamic_resolution_next` follows `Stats.gpu_ms` (cost goes
  with the square of the scale), falls at once past the budget, rises slowly under 0.85 of it.
  A change of display refresh updates the VSync budget even with unchanged graphics settings.
  Only rendered window views with a temporal resolve follow it. Captures (`offscreen`) and
  texture views draw all of their targets. UI-only frames do not adjust the scale. The player
  reports the window's drawn extent, including the reduction.
- Targets keep their size (`Targets.full_width/height`); a frame draws the top-left
  `Targets.width/height` (`Render_Pass_Desc.area` sets viewport and scissor). Shaders read
  `Gpu_Frame.resolution` (drawn) and `Gpu_Frame.screen` (xy drawn/full share, zw the previous
  frame's drawn size): samples of screen targets go through `screen_uv`/`screen_uv_inside`
  (`scene.slang`), loads clamp to `resolution`, the HiZ test of the previous frame takes
  `screen.zw`. A new pass that samples a screen target by UV must scale it by `screen.xy`.
- Upscaler plugins read `Pass.target_width/height` (allocated), `previous_width/height` and
  `target_scale_min` (least share) next to `Pass.width/height` (drawn).

## Media grid

- `media_grid(width, height, Settings.media)` sizes the froxels of a view from its render
  resolution: a column every `pixels`, square rows, `slices` to `MEDIA_DISTANCE` plus `far_slices`,
  each clamped (`MEDIA_SIDE_MAX` 512 cells per side). Cells grow until the media fit `megabytes`
  (`media_grid_bytes`). Every consumer (fog, glass, forward blends, particles) reads the
  `Media_Grid` uniform; plugins call `stage_media_grid`.
- `Graphics_Settings.volumetric_fog` picks `GRAPHICS_FOG_CELLS`: Low 16 px 48+12 in 16 MB, Medium
  16 px 64+16 in 32 MB, High 12 px 64+32 in 64 MB, Ultra 8 px 96+32 in 128 MB. At 4K, Ultra lights
  240x135 cells (16 px, 119 MB). Medium at 67% of 1440x900 lights 185 k cells (5.4 MB), where
  every view used to light 1.54 M (45 MB).
- `Graphics_Settings.fog` (on by default, no preset changes it) off: `fog_render` takes its queue
  and draws nothing, and the water is clear to an eye under it (`Water.start_distance`). Smoke of
  `vfx`, the air of the `Sky` and the light of the water stay.

## Inspection modes

`Frame_View.inspection` (`View_Inspection`, `render/debug_views.odin`) selects `Debug_View`
(surface/light channels in composite; shadow/local-light in `debug view` pass; no display
transform, glass, overlays, or sprites; light modes apply exposure; preserves targets/histories)
plus optional extension `record`/`user` drawn in [`Inspect`](views.md#extension-stages).
`renderer_debug_view_status` reports availability/reason; pipelines compile lazily on first use.
Editor menu: [inspection mode](../../mirai-editor/references/panels.md#inspection-mode).
