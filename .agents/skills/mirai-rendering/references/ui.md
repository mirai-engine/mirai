# UI, world panels and debug lines

`render/ui.odin`, `ui_offscreen.odin`, and `debug.odin`. Everything drawn over the finished image
enters via `Frame_Desc` and records in the LDR pass after tonemap + LDR PostProcess in order: world
panels, debug lines, screen layers (display colors, untouched by exposure/tonemap/PostProcess;
omitted when empty).

## Screen layers

`Frame_Desc.ui`: ordered `Ui_Layer`s (game first, editor on top) with `Ui_Vertex` (window points),
optional `shapes`, `effects`, and `draws` (scissored ranges or `Begin_Layer`/`End_Layer` groups):

- Stamp `host.ui_layer_revision(app)` on rebuild so `on_demand` rendering skips content hashing
  for unchanged static screens (pending font atlas updates still trigger composition).
- `Ui_Vertex.material` selects flat color, font atlas, thumbnails, inline material sphere, table
  image (`ui_image`), analytic `Ui_Shape` (`UI_MATERIAL_SHAPE_BIT`, `ui_shape.slang`), or
  [UI program](shaders.md#programs) (`UI_MATERIAL_PROGRAM_BIT`).
- **Font atlas:** `renderer_set_font` with unchanged size stages only the dirty rect for the next
  recorded frame — **caller pixels must stay valid until then**.

### Isolated composition

`Ui_Effect` groups draw into transparent targets and apply opacity + rounded mask once on close
(background blur captures parent target before open so children/text stay sharp; never reads a
texture while writing; malformed/overflow groups discard safely; screen-only, not world panels).

## World panels

`Frame_Desc.panels`: scene-placed `World_Panel`s (panel points, optional `billboard`, optional
single split-screen `view`, no scissors). Shared shape tables upload once across panels and screen
UI.

## Offscreen UI

- `ui_texture_add` / `ui_texture_remove` (cap `UI_TEXTURE_CAPACITY`, between-frame transaction) add
  sRGB RGBA8 table entries rendered by `Frame_Desc.ui_textures` before scene views (same
  `Ui_Surface` pass with scissors/groups/blur, visible to materials same frame; `ui_texture_capture`
  reads back).
- `Frame_Desc.effect_views`: renders `Effect`-stage extensions (e.g., `.ui` `Particles`,
  [vfx](../../mirai-world/references/vfx.md#ui-effects)) through display transform at exposure 1
  before UI draws.
- `Frame_Desc.probes` (`Depth_Probe`): async 1–2 frame linear-depth patch readback around a pixel
  (`renderer_depth_probes`, `depth_probe_hides`).
- `mesh_ray(r, mesh, transform, origin, direction)`: CPU ray hit (UV + normal) using software BVH
  or lazy `mesh_ray_prepare` (released via `mesh_ray_release`), used by mesh panels and editor
  picking. Evaluates `skin_create` poses at next-frame palette/morphs; extension deformers at rest.

## Debug lines

`Frame_Desc.debug`: caller-backed `Debug_Lines` (`debug_lines_make`, 1 px unaliased lines or
back-culled unlit triangles, never mixed; overflow counts in `dropped`). `engine/render.Arrow` is
the sole scene solid (`in_game` in Play, `selected` in editor).

## Billboards and ribbons

`engine/render/billboards.odin`: transient per-frame `billboard_add` / `ribbon_add` into
`Billboards` (`life="transient"`), blended unlit in `Blend` before TAA (respecting `Water_Depth`
and `Media` up to each fragment, including dry gaps in the water,
exposure-relative premultiplied radiance, cap `BILLBOARD_CAPACITY` / `RIBBON_POINT_CAPACITY` with
`render.billboards_capacity` on overflow; zero allocs after first frame). Shader helpers:
`mirai_billboard_screen` and `mirai_billboard_axial` (`scene.slang`; rotation not in motion
vectors).

## Depth and composition

Panels and debug lines draw post-TAA/tonemap at full drawable resolution without jitter, tested
against farthest opaque depth in a 2x2 footprint (`overlay.slang`; panels behind glass draw over
it; nested views clip at [opening](views.md#nested-views)).

## Capacities

`Renderer_Desc.{ui_vertex,ui_shape,debug_vertex}_capacity` and `ui_layer_depth` (0 = defaults;
overflows increment `Stats.*_dropped`). Isolated layers and the quarter-size backdrop blur are
made the first time a frame uses them (`ui_targets`), so UI without either costs no memory; stable
frames allocate nothing.
