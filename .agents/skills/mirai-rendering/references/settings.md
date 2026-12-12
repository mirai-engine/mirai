# Settings and inspection modes

## Settings

- `render.Settings` defines the budget of each effect; the comments of its fields say what each
  one controls. `renderer_apply_settings(r, settings)` changes it between frames and validates
  the whole request before applying: if a value is out of range it returns `false` without
  changing anything.
- `DEFAULT_SETTINGS` is the high quality; a CPU device starts with `CPU_DEVICE_SETTINGS`.
  Quality presets, frame limit and vsync belong to whoever presents (`rhi.swapchain_set_vsync`).
- Exposure belongs to each camera ([exposure](display.md#exposure)), not to the settings.
- `trace_mode` selects the tracer; `hardware_ray_tracing_active` says whether the hardware one is
  used and `Renderer.hardware_rt_note` why not. Changing it makes the pipelines and builds the
  structures of the other ([tracer in use](gi.md#bvh-and-acceleration-structures)); if the
  software pipelines are not made, `renderer_apply_settings` returns `false` and changes nothing.
  `Graphics_Settings.ray_tracing` (Auto, Software, Hardware; no preset changes it) sets it, and
  `graphics_effective` (`engine/render/graphics.odin`) is the one place that says what runs
  against what is asked for, with the cause: the tracer, the antialiasing and frame generation.
  The Graphics popup and `graphics.status` read it. Hardware asked of a device without ray
  queries, or while its native structures build, traces by software; Software on Metal by
  hardware.
- A change starts again only what was made with the fields that changed, in every view; the rest,
  histories, exposure and probes, stays, so a slider drag keeps them:
  - the main targets with `resolution` (several window views remake theirs in their next frame;
    texture views draw at the size of their texture); the glass targets with `glass_layers`. Only
    these wait for the device;
  - the probe volume with its shape or `sun_shadows`; its probes gather again
    everywhere, keeping the volume, with `light_budget` or `sun_radius`. With
    either, the worlds not shown lose the light they kept;
  - the histories that hold what the change alters: TAA with `sun_shadows`. The direct light keeps
    none;
  - the texture levels with `texture_max_size` and `texture_pool_megabytes`.
- `sun_distance` (metres; `Graphics_Settings.detail` sets it, `GRAPHICS_SUN_DISTANCE`) is how far
  from the eye the [levels of the sun](lights.md#the-shadow-atlas) reach: they are drawn again
  every frame, so it is read each frame and recreates nothing. Past it the sun casts no shadow.
- `page_pool_bytes` recreates nothing: it is the most the
  [pages](scene.md#scene-and-instances) region grows to, read when it grows; a region already
  past a lower value keeps its slots.
- `Graphics_Settings.light_probes` sets `probe_budget`, `probe_rays` (`GRAPHICS_PROBES`) and
  `probe_grid` (`GRAPHICS_PROBE_GRIDS`): Low 128x64, Medium 256x96, High 256x128 in a grid of 24
  (32k rays a frame, a high frame rate), Ultra 512x256 in a grid of 32 (131k), the probes of the
  Ultra preset. From Ultra (`GRAPHICS_DETAIL_RAYS`) it also sets `detail_rays`: contact occlusion
  and sun transmission trace rays ([contact](gi.md#contact-occlusion)).
- `Graphics_Settings.texture_memory` and `geometry_memory` set `texture_pool_megabytes` and
  `page_pool_bytes`; at 0 they are automatic (a part of the device memory and the renderer
  default), and no preset touches them.

## Scene resolution

- `Settings.resolution` is a target of lines: the window views draw that fraction of the lines
  they span together, never above one pixel per point (on Retina, half the pixels of the drawable
  per axis) nor below `RENDER_SCALE_MIN`; `RESOLUTION_NATIVE` draws the lines they span. 0,
  automatic (`resolution_auto`), draws the largest of `RESOLUTION_STEPS` (720, 900, 1080, 1440,
  2160) at most `RESOLUTION_AUTO_SHARE` (85%) of the lines of points they span: one step below
  the display (2160 -> 1440, 1440 -> 1080, 1080 -> 900, a 849-point Retina window -> 720), and
  720 under that, which views of fewer points draw natively. The cost per pixel does not grow
  with the output, and in split screen all take the same scale. A texture view draws it at the
  size of the texture.
- TAA resolves the image at a pixel per point (`Targets.resolved_width`, `resolved_extent`: the
  output over the pixel density, never under what is drawn), a second
  scale after the render resolution: on Retina its histories, the Post stage, the PostProcess
  effects before the tonemap and the HDR transients shade a quarter of the drawable's pixels. The
  tonemap takes the image to the drawable bilinearly. `Stage_Pass.output_width` is that size, and an
  `.Output` resource of a pipeline too, but one that the passes after the Output stage (frame
  generation) first use, which is the drawable's. Jitter phases and the mip bias follow the resolved
  size.
- The UI, panels, lines and outline are drawn after the tonemap at the drawable resolution: a
  budget does not blur them. Textures are read with a mip bias of `log2` of the scale to the
  resolved size, which keeps their detail.
- Changing the size, the number of views or the target recreates their targets.
- `Graphics_Settings.resolution` is that target, Auto (0) unless chosen, and no preset
  writes it: the quality of a preset does not change the pixels of the window. No setting stores the
  preset: what names one (a control, `graphics_preset` of `settings.set`, the code of a game) writes
  its fields with `graphics_preset_apply`, before the fields that go on top; `graphics_quality_of`
  computes the one the fields are at, and `graphics_apply` only reads.
- It is the only thing that sets the drawn size: the window's views are shown at the size they span
  (`Renderer.views_span`, the viewport in the editor), and the technique of `antialiasing` (TAA or
  one a plugin offers, such as FSR 3.1) has no scale of its own; off, the tonemap stretches the
  image bilinearly. `renderer_window_views` (also `Stats.render_width`/`render_height`) and
  `graphics_views` (with the technique's label) report both sizes when read; `graphics.status` and
  the editor's Render resolution row show them. A CPU device keeps its own 360 lines.

## Inspection modes

Each view chooses what it shows instead of its lit image with `Frame_View.inspection` (or
`Frame_Desc.inspection` in a frame without views), a `View_Inspection`
(`render/debug_views.odin`).

- `mode` is a `Debug_View`: the G-buffer and light channel ones are resolved in composite; the
  shadow and local light ones, in the `debug view` pass after composite.
- An inspected view is shown without display transform, glass, overlays or sprites. The modes of
  light take the exposure of the view, so they show under any light scale; a buffer is shown as it
  is. Changing mode does not recreate targets or cut histories.
- `record` and `user`: an extension's mode, which the renderer records only in that view in the
  [`Inspect`](views.md#extension-stages) stage, over the `mode` image.
- `renderer_debug_view_status` says whether the window views can show a mode with their last
  pipeline, settings and scene, and if not, why; a mode they cannot show stays black. Its
  pipelines are created the first time a frame uses them (`LAZY_PIPELINES`).
- Which modes the editor offers:
  [inspection mode](../../mirai-editor/references/panels.md#inspection-mode).
