# Settings and inspection modes

## Settings

- `render.Settings` defines the budget of each effect; the comments of its fields say what each
  one controls. `renderer_apply_settings(r, settings)` changes it between frames and validates
  the whole request before applying: if a value is out of range it returns `false` without
  changing anything.
- `DEFAULT_SETTINGS` is the high quality; a CPU device starts with `CPU_DEVICE_SETTINGS`.
  Quality presets, frame limit and vsync belong to whoever presents (`rhi.swapchain_set_vsync`).
- Exposure belongs to each camera ([exposure](display.md#exposure)), not to the settings.
- A change starts again only what was made with the fields that changed, in every view; the rest,
  histories and exposure, stays, so a slider drag keeps them: the main targets with `resolution`
  (several window views remake theirs in their next frame; texture views draw at the size of their
  texture); the texture levels with `texture_max_size` and `texture_pool_megabytes`. The detail of
  the geometry is read each frame and recreates nothing.
- **Of the light** (`render.Settings` from `sun_side` on): the atlases and the distance of the sun,
  its penumbra, contact and colored shadows, the atlas and the least radius of the local lights that
  cast, the slices and the size of the ambient occlusion, the maps of the sky, the bounce, the
  reflections (0 the Sky, 1 what surrounds the eye, more: steps over the image), refraction and
  subsurface. What is off is not drawn; `ambient_full` and `resolution` remake targets.
- `Graphics_Settings` (`engine/render/graphics.odin`) is flat; `graphics_render_settings` gives each
  field to one of `render.Settings`. `texture_memory` and `geometry_memory` at 0 are a part of the
  device memory, and no preset touches them.

## Scene resolution

- `Settings.resolution` is a target of lines: the window views draw that fraction of the lines
  they span together, never above one pixel per point (on Retina, half the pixels of the drawable
  per axis) nor below `RENDER_SCALE_MIN`; 0, native, draws the lines they span. The cost per
  pixel does not grow with the output, and in split screen all take the same scale. TAA brings
  the image to the drawable resolution. A texture view draws it at the size of the texture.
- The UI, panels, lines and outline are drawn after TAA at the drawable resolution: a budget does
  not blur them. Textures are read with a mip bias of `log2` of the scale, which keeps their
  detail.
- Changing the size, the number of views or the target recreates their targets.
- `Graphics_Settings.resolution` is that target, 1080 lines unless chosen (0: Native), and no preset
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
(`render/inspection.odin`).

- `mode` is a `Debug_View` (`render/inspection.odin`), which `shade.comp` shows: the targets of the
  G-buffer, the emission, the surfaces unlit, the levels drawn, or the sun, the local lights, the
  ambient or what surrounds the eye on a white surface. Every mode is always available.
- An inspected view is shown without display transform nor what blends; the modes of light take the
  exposure of the view. Changing mode does not recreate targets or cut histories.
- `record` and `user`: an extension's mode, which the renderer records only in that view in the
  [`Inspect`](views.md#extension-stages) stage, over the `mode` image.
- Which modes the editor offers:
  [inspection mode](../../mirai-editor/references/panels.md#inspection-mode).
