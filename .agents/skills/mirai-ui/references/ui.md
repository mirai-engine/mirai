# `ui` package

Layer-1 UI library. It knows nothing of the editor, renderer or window: the host passes per-frame
`Input` and consumes a draw list. File map: [SKILL.md](../SKILL.md#map).

## Units

Layout runs in layout units; `Input.scale` maps them to window points (1 in the editor,
`scale_to_fit` in games), and `context_set_density` maps points to device pixels (UI content scale,
not SDL's `pixel_density`; [platform](../../mirai-platform/references/platform.md#display-scale)).
Input and draw vertices and scissors use points; `widget_rect` returns layout units.

## Context and frame

- `context_init` allocates fixed capacities (`Context_Desc`). `frame_begin(ctx, input)` ..
  `frame_end` emits draw slices valid until the next `frame_begin`, plus `pointer_consumed`,
  `keyboard_consumed` and `overflow`. A context is single-surface and not thread-safe.
- **Overflow.** Extras are discarded whole and unclosed scopes are closed, never a crash.
  `Stats.dropped_*` accumulate, `ctx.drops` names the last frame's buckets and `ctx.growth` those
  that can grow. To grow, consume the frame slices, then call `context_grow(ctx)` before
  `frame_begin`: it keeps widgets and live transitions, and returns false inside a frame or if an
  allocation failed. `engine/gui` reports `gui.overflow` and rebuilds after growth; the editor does
  the same. Screens, world widgets, layers and nesting keep fixed limits (`engine.diagnostics`).
- **Idle.** When data, size and input are unchanged, call `frame_idle(ctx, dt)` before
  `frame_begin`: true reuses the previous frame. A widget that must change later asks with
  `redraw_at(ctx, deadline)` in seconds of `ctx.time` (carets, tooltips). Animation, new input or
  data still needs a frame.

### Retained subtrees

`if retained(ctx, id, key) { ... }` reuses the drawing and hit data of a floating subtree while
`key` is unchanged and no pointer, focus, key, popup, edit or drag reaches it. It does not apply in
flow, layered, transformed or in a world panel. `engine/gui` uses it per unchanged screen.

## Ids and layout

- Ids are non-zero and unique per frame; duplicates count in `Stats.layout_errors`. `widget_rect`
  gives the last frame's rectangle of an id.
- `Box` (`layout.odin`): `Row`, `Column`, `Grid`, `Wrap` and `Stack`. `justify` shares the main-axis
  room left after growth; Start preserves the main-axis alignment. `z_order` changes paint and
  pointer order of whole subtrees, never layout order.
- Floating surfaces (`float` with `contain`, `inset`, `from`) flip and shift inside the surface on
  their very first frame. Every popup, menu and tooltip uses them. Only `clip_floats` clips them.

### How it resolves

Resolved in `frame_end` (`layout_tree.odin`; `ui/layout_test.odin` locks boxes, lines and order):

1. Content sizes bottom-up; a clipped axis asks for 0.
2. Widths: `percent`, then weighted `GROW` smallest first, or shrink largest first down to the
   minimum.
3. `aspect` heights, text wrapping, bottom-up heights, then height distribution.
4. Floats by layer, then draw commands.
5. Rounding to pixels, except during transitions. Text sizes round up so boxes never clip; borders
   snap to whole device pixels.

### Text

Every text (`label`, `text`, `rich_text`, `markdown`, tooltips, controls) goes through one layout
leaf (`text.odin`). `FIT` asks for one line and keeps at least the widest word. For `GROW` or fixed
widths pass `fit=false` to `text_height` or `text_end_height`, which measures breaks inside long
words. Fields scroll without an ellipsis, so every character stays reachable. `letter_spacing` is in
em and is added after every character as in CSS, so a run measures the sum of its parts.
Measured spans retain their text until the measurement ends. `text_end_height` returns their bytes
to the frame buffer, so callers can reuse a formatting buffer between spans.

## Draw list

- `Vertex` matches the renderer's layout: sRGB, straight alpha. Commands split on scissor and
  surface. Containers emit scissor rects; `clip_push`/`clip_pop` clip the geometry itself, always in
  world panels.
- `draw_*` emit analytic SDF `Shape` quads of 96 bytes. A negative radius cuts that corner at 45
  degrees, and wins over rounding when `.ui` gives both `radius` and `chamfer` (clockwise from top
  left). Shadows and hits use the same cuts.
- **Fills.** `Linear` at `angle` (radians, from down toward right; corners take the end stops as in
  CSS) or `Radial` to the ellipse through the corners, up to `GRADIENT_STOPS`, mixed premultiplied.
- `draw_image_mask` cuts the fill with an image by `Alpha` or `Luminance`; its shadow is the same
  mask. Nine-slices, host quads and programs ignore masks and draw as plain images.
- [Display effects](../../../../docs/game/ui/display-effects.md) use the ordinary `program` and four
  `program_values`. A programmed Box or Image reads its first slot, normalized, from `bind_value` or
  a Value animation; a Box used to drag or drop keeps its payload binding instead.

### Screen composition

`Box.layer` (`Layer_Style`) isolates a subtree in a transparent surface with group opacity, rounded
clip. It needs the screen or an `offscreen` panel without rotation, and is dropped on scene world
panels. Floats escape the composition of their parent. The renderer makes one target per level of
nesting, the first time a frame reaches it.

### Backdrop blur

`backdrop_blur` of `Box`, `Node_Style` and the `.ui` styles (`draw_backdrop` for a canvas) blurs
what is behind a box, under its shadow, fill, gradient, program and border. The value is the sigma
in layout units, as in CSS, up to `BACKDROP_BLUR_MAX`.

- **What it reads.** All that its surface holds so far: on the screen the finished scene and the UI
  drawn before it; in an `offscreen` panel only that panel. A panel in the scene has nothing to
  read and keeps its fill alone. Inside a composition layer it reads that layer, but the box that
  owns the layer reads what is behind it, faded by `opacity`.
- **Shape.** Corners, chamfers, scissors, clips, `rotate`, `skew` and tint apply as to a fill.
- **Cost.** Nothing while no box asks for it: no target, pass or pipeline switch. Each box costs
  three passes over its own area at a quarter of the resolution or less, and splits the UI pass, so
  put it on the panel and never on each cell of a list. `Stats.ui_backdrops` of the renderer counts
  them. The two targets add 1/8 of the memory of the window's image and stay until it resizes.

## Font

- FreeType R8 atlas per font and device size (1:1 pixels), light auto-hinter, subpixel phases for
  small sizes, GPOS kerning without ligatures, CSS line-box leading.
- Glyphs and faces are requested during a frame and installed only between frames; `font.revision`
  signals the upload. A missing glyph falls back to `FONT_REGULAR`, then `?`.
- Embedded: Inter 4.1, Book (360), italics and JetBrains Mono. `std/ui_format.builtin_font` resolves
  `regular`, `medium`, `semibold` and `mono`. The `fonts` plugin adds display faces as `.font`
  assets.

## Interaction

`interact(ctx, id, flags)` tracks `ctx.hot` (top layer, last painted, clipped), `ctx.active`
(pointer capture) and `ctx.focus`. With `navigation`, Tab, arrows and gamepad move the focus, popups
and modals lock their layer, and a click outside hides only the focus ring (the editor clears
focus). Arrows take the nearest candidate that faces the current widget, then a forward cone;
wrapping starts at the opposite edge with the same alignment. `escape(ctx)` fires once, if no field
or popup consumed Escape or `Pad.Cancel`.

## Widgets

- `canvas` (`draw_user`), `label`, `text`, 16-grid vector `Icon`s (`icon_custom_set` for plugins;
  one icon per concept everywhere) and `markdown`, a streaming parser without allocations.
- `button`: a disabled one keeps its selection and takes no press or focus.
  `disabled_begin`/`_end` disables a subtree and cancels its active edit.
- Editor-only controls live in `editor/kit` (`kit.column_label` enforces `label_width`).

### Text fields

In the editor the first click selects all; a game field places the caret. Enter, Tab and blur commit
and Escape discards. `read_only` selects and copies. One edit is active at a time (`ctx.edit`), with
its own undo. A `multiline` game `Field` adds a line with Shift+Enter. The event carries up to 255
bytes; the host commits the full buffer from the instance before refreshing it.

`selectable` on `Text` or `Rich_Text` lets the pointer select and Primary+A/C select all or copy the
displayed text. Rich links can contain `<b>`, `<i>` and `<code>`.

### Number fields

`number_field`: a click types, a drag scrubs, Escape reverts, and `began`/`ended` delimit one undo.
`slider_field` needs a finite range; `stepper` snaps to `step`. `kit.vector_field` and
`kit.color_field` report `changed` for the whole value and `axes` for individual edits. Tab can end
one edit and begin another in the same frame.

### Popups and scroll

- `popup.odin`: nested popups up to `POPUP_DEPTH`, with optional `Popup.search` whose Up, Down and
  Enter use only enabled choices. Disabling an open picker closes its list.
- `scroll.odin`: the caller owns the offset. Long lists use `list_begin`/`rows_begin`. The wheel
  goes to the innermost scrollable, and Ctrl/Cmd+wheel is `zoom`.

### Graph

`graph(ctx, id, width, height, ^Graph, ^Graph_View)` draws nodes and arrows that the pointer pans,
zooms and selects, and returns a `Graph_Event` with node+1. The caller keeps the nodes, edges and
view (strings live until the frame ends), calls `graph_changed` when they change and `graph_fit` to
show all of it. `Graph_View.layout`:

- `Horizontal`/`Vertical`: layers by longest path, as Graphviz dot. With `focus` they count from it:
  users before, uses after. Cycle edges draw back as `back`.
- `Free`: forces that cool to still; a dragged node warms them again.

A graph too big to read whole first shows its focus, or the start of its layers, at a readable zoom.
Only arranging allocates (`context.temp_allocator`). The wheel over a graph zooms and does not
scroll the area around it.

### Sheet

The context's default look, from a `.ui` style sheet (`context_sheet_set`, `tone`, `metric`,
`sheet_look`). The editor uses `assets/editor/theme.ui` through `kit.theme_set`: stepped grays
bar -> canvas -> `panel` -> `card` -> `raised`, darker `well`, violet accent only for primary.

## Game interfaces

- `Progress.segments` draws 2 to 255 whole cells, at least one above zero. Zero or one is
  continuous. An explicit node count overrides its style.
- A use patches the `Values` group key by key: zero keeps the widget's value.
- **Animation (`anim.odin`):** the caller owns `Anim_Player` and `Anim_State`. Clips animate visuals
  (`Value`, `Frame`, `Reveal`, transform, tint), never layout size: use `layout_transition` for that
  and a style `transition` for hover and focus.

## Data tree

A `.ui` file is UTF-8 JSON with `"version": 1`; `tree_source_read` reads it and the host resolves
paths and widgets at load or cook time. Cooked trees load from binary tables. `Widget_Tree` is flat
preorder arrays, loaded atomically by `tree_load`, which rejects bad references, bad preorder, NaN
and invalid clips. `tree_build` emits `Tree_Event`s.

Edits from the inspector, RPC and CLI work on the ordered JSON (`cook/author/ui_json.odin`).
`author.ui_apply` validates the resulting bytes before writing, against game bindings when the types
are available. Moving a widget parameter target keeps uses intact; renaming or removing an input
updates uses and forwarded parameters.

### Diagnosis

- [play.ui](../../mirai-agent-api/references/methods.md#play) with `detail:true` or one `node` gives
  hits, style inputs and evaluated bindings of the last frame.
- `mirai ui read FILE --summary` shows the authored structure and logic without inline visuals.
  Add `--node NAME` for a subtree. Use a full read for replacement writes.
- `mirai ui check` validates; `mirai ui audit [project] [--sizes WxH,...] [--json]` lays out each
  document on the CPU with built-in fonts and default values, visiting hidden roots and every
  Switcher page. Errors exit nonzero; duplicate labels and low contrast are warnings. It checks the
  first item of a list: see `frames[].pages` and `checked` for coverage.
- `mirai rpc ui.audit` during Play uses the actual values, fonts and viewport of the last completed
  frame, without changing pages or time. `problems` includes failed bindings.
- `ui.audit_sweep` overrides pages and visibility: only on disposable offline instances.

### Controls, lists and drag

- **Controls** commit validated changes through `Bind_Host.edit` before the game event arrives.
  Read-only ancestors, records, table rows and entity hops prevent automatic edits. The host checks
  remote ownership, also of a row captured by a table list.
- **Callbacks** (`Context.draw_user`): `Custom` builds widgets in its own box and id scope during
  layout; `Draw` paints after layout in a resolved rectangle.
- **Lists.** `bind_key` keeps focus, hover, transitions and locals per item across reorders. A
  clipping `List`, or a direct child of a matching `Scroll`, is virtualized: unvisited items start
  at the average size of a sample. A Stack builds all its children.
- **Drag.** `Draggable` and `Drop` share one route for pointer and navigation: Accept takes the
  focused `Draggable`, the focus carries it, Accept lets it go and Escape ends it. A `Drop` whose
  `accepts` is another tag emits `Drop_Refused`. `drop_mode` defaults to `None`; `tree_commit_drop`
  swaps same-type writable fields or reorders one array. A refused operation moves nothing.

### Bindings and state

- **Paths** are dotted over components, storages, arrays and `Entity` hops, with `@` for widget
  `data`, resolved when the instance is created. Plugins register read namespaces with the default
  of a `@(storage,life="host")` whose sole field is `host.UI_Bind_Provider`; pass the registered
  roots when linking widgets, nested imports included. `@stats.hp` follows widget data unless
  `stats` is registered. Quote record leaves with spaces or hyphens:
  `@inventory.count.'Green Tea-II'`. `ui.binding_accepts` decides field compatibility in the picker
  and at runtime.
- **Refresh** copies only fields whose change is visible (by decimals or pixels).
- **Expressions** compile once to a flat program and use the same parser as direct fields. Every
  operand registers its own range, so what invalidates a text also invalidates its predicates. A
  zero divisor yields zero. `Bind_Host.record_type`, `record` and `localize` resolve rows and
  `t(key)` with a stamp; their user must outlive the instance.
- **Reactive animations.** `on_change`, `on_decrease` and `on_increase` compare `bind_value`, or
  `bind_watch`, with the sample before, skipping the first display. A direction takes precedence
  over the generic change. Value keys from 0 to 1 go from the displayed sample to the new one.
- **Local state.** `states` declares scalars and buttons assign them with `sets`; each component
  copy has its own values, which keyed lists keep. A Switcher bound to `$page` returns to the
  previous page and focus on Back or Cancel; at its first page the request passes to the enclosing
  Switcher.
- **Prompt** takes a static `action` or a `bind_action`; an empty name collapses it. A positive
  `hold` in seconds shows progress on the active device. `mirai ui check` resolves static actions,
  also in `Action_Bar` and `Rich_Text` tags, against the project's `@(actions)`.

### Styles and variants

`Style_Variant` matches `(variant, states)`: a named one beats the wildcard and the last wins.
`Focused` is navigation focus only. Tokens, `extends` and layout inheritance resolve at load.
`rotate` and `skew` turn shape, shadow, clip and hits together. `mirai ui check` warns about box
shadows on transparent `Text` and state fills that keep a selected text color. See
[styles](../../../../docs/game/ui/styles.md#tokens-and-styles).

`responsive` patches match inclusive width, height and aspect bounds of the surface or the parent
container. A parent without a fixed size uses its previous measurement. They apply in array order
after the style and before state variants; a derived style inherits the array unless it gives one.

### Widget files

Component `.ui` files expand statically at link into flat arrays: no local component form and no
runtime virtuals. Child names take a namespace (`menu/action`), `@` binds to `data`, `params` are
overrides and children go into `Slot` (a single empty Box takes them directly). `ui.describe` lists
widgets and `ui.paths` their binding parameters. When converting old numeric enum choices, use the
original game declaration: never infer ordinals from reordered members.

- `Split_Pane` takes two children, a `min_pane` and an optional `bind_value` ratio. `Color_Picker`
  binds RGBA bytes or linear floats.
- `Image.vector` takes SVG path commands in either case, a `view` as [w,h] or [x,y,w,h], a stroke
  width and a fill flag. It is flattened once at load.
- Grid takes `tracks`, `row_tracks` and `auto_fit_min`; a track can be `{"minmax":[80,"grow"]}`.
  Auto-fit keeps at least one column.
- **Cells.** A child of a Grid takes `col_span` by `row_span` cells, at `col` and `row` (from 0;
  `grid_at` in Odin) or where the flow has room. The flow goes around the placed ones, which may
  overlap. Columns clamp to the grid keeping the span; rows follow `row_tracks`, then fit.
  `bind_col`, `bind_row`, `bind_col_span` and `bind_row_span` take numbers or expressions; a
  negative column or row flows. A `List` whose element says its cell builds every element.
- The assets-only `ui_controls` plugin mounts `tabs`, `collapsible`, `table` and `tree_view`. The
  game orders rows and supplies visible tree rows with depth and open state. See
  [controls](../../../../docs/game/ui/controls.md#reusable-widgets).

### World markers and button signals

- `WorldMarker` takes one entity or world point, resolved against the current player view. Keep its
  screen live across camera changes. Project in camera-relative coordinates and intersect the inset
  viewport before dividing by clip w. See
  [world markers](../../../../docs/game/ui/feedback.md#world-markers).
- A Button's `Clicked` captures the bound target of its list item. An absent binding uses the
  screen's bound entity; a bound null handle sends nothing. See
  [signals](../../../../docs/game/ui/feedback.md#button-signals).

### World panels

`world_panel` opens a surface in the scene, sized in meters or constant in screen points.
`Input.ray` hits the nearest non-occluded panel when no screen widget captures the pointer;
`offscreen` panels render to a texture. `Input.center_aim` sends an unplaced scripted pointer or a
captured mouse through the view center. No nesting or tooltips.

## Known limits

- The clipboard goes through host callbacks. The cursor is `ctx.cursor` of the frame, which `host`
  resolves against the editor's ([gui](../../mirai-gameplay/references/libraries.md#gui)).
- Texts rebuild per frame; virtualize long lists.
