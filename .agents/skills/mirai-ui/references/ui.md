# `ui` package

Layer-1 UI library (`std/base`, `std/math`, `std/serial`, `core:`, `third_party/freetype`). Knows
nothing of editor, renderer or window: host passes per-frame `Input` and consumes a draw list.
File map: [SKILL.md](../SKILL.md#map).

## Units

Layout runs in layout units; `Input.scale` maps to window points (1 in editor, `scale_to_fit` in
games), and `context_set_density` maps points to device pixels (UI content scale, not SDL
`pixel_density`; [platform](../../mirai-platform/references/platform.md#display-scale)). Input and
draw vertices/scissors use points; `widget_rect` returns layout units.

## Context and frame

- `context_init` allocates fixed capacities (`Context_Desc` `max_*` in `context.odin`), fonts,
  optional [sheet](#sheet), navigation and callbacks (`clipboard`, `draw_user`). Only
  `context_init`, `context_grow`, `context_set_density`, `anim_library_init`, `tree_init`,
  `tree_instance_init` and `tree_load` allocate; stable frames never allocate.
- `frame_begin(ctx, input)` .. `frame_end` emits draw slices valid until next `frame_begin`, plus
  `pointer_consumed`, `keyboard_consumed` and `overflow` (`ctx.stats`). `Input` holds printable
  ASCII text and `host.ui_stick` axes. Contexts are single-surface, not thread-safe. Overflowed
  clips (`max_clips`), nesting (`LAYOUT_DEPTH`), floats or mismatched begins/ends never crash:
  extras are discarded (`dropped_clips`, `dropped_elements`, `dropped_nesting`) and `frame_end`
  closes unclosed scopes (`layout_errors`).

`Stats.dropped_*` counters accumulate. `ctx.drops` names the last frame's buckets and
`ctx.growth` the subset below `CONTEXT_LIMIT`. Fixed-capacity callers need do nothing. To grow,
consume all frame slices, then call `context_grow(ctx)` before `frame_begin`. It doubles affected
capacities once per overflow, preserving previous widgets and live transitions. It returns false
inside a frame or if an allocation failed. A failed group keeps its old storage. A word cache
miss due to capacity counts in `dropped_text_words` and the text still wraps by walking the run.

`engine/gui` reports `gui.overflow` through `core.report` and rebuilds after growth, including the
draw conversion buffers. The editor also grows its context and conversion buffer before the
next build and forces a rebuild on recoverable overflow. Screen, world widget, layer, nesting and
other fixed limits still apply. Check `engine.diagnostics` for the affected bucket and remedy.

When data, size and input are unchanged, call `frame_idle(ctx, dt)` before `frame_begin`.
True advances the UI clock and reuses the previous frame. False leaves the clock for
`frame_begin` to advance. A widget can call `redraw_at(ctx, deadline)` in seconds on
`ctx.time`. The earliest request wins, including those of retained subtrees. Blinking carets
and delayed tooltips use deadlines. Animation, new input or data still requires a frame.

### Retained subtrees

`if retained(ctx, id, key) { ... }` caches drawing and hit data for floating subtrees while `key` is
unchanged and no pointer/focus/key/popup/edit/drag reaches them (ineligible if in flow, layered,
transformed, or world-panel). `engine/gui` uses this per unchanged screen.

## Ids and layout

- `id` / `id_push` / `id_derive` generate non-zero `Id`s (duplicates report `Stats.layout_errors`).
  Layout opens lazily on the first element; id/measure tables clear by generation, and `frame_end`
  indexes last frame's widget rectangles by id (`widget_rect` is O(1)). Between frames, layout
  retains only cached text measurements (`Stats.text_measured`/`text_reused`) and active
  `layout_transition` rects (`Context_Desc.max_transitions`, game nodes only).
- `Box` (`layout.odin`): `Row`/`Column`, `Grid` (equal columns or `grid_tracks_add`, `span`,
  `row_span`, `row_tracks`, `auto_fit_min`, overflow -> `Stats.dropped_tracks`), `Wrap`, `Stack`,
  `GROW`, `aspect`, `self_x`/`self_y` (`Stretch`), `align_y=.Baseline`.
- `justify` shares remaining main-axis room after growth in Row, Column and each Wrap line.
  Start preserves main-axis alignment. Center and End move the group. Space_Between, Space_Around
  and Space_Evenly distribute the extra gaps. Sibling `z_order` affects paint and pointer order
  for entire subtrees. Equal values preserve declaration order and layout always uses that order.
- Floating surfaces (`float` + `contain`/`inset`/`from`) flip/shift within surface bounds on their
  very first frame (used by all popups, menus, submenus and tooltips; clipped only by
  `clip_floats`; ordered by `LAYER_*`, `Parent` inherits parent layer).

### How it resolves

Resolved in `frame_end` (`layout_tree.odin`; `ui/layout_test.odin` locks boxes, lines and draw
order):
1. Bottom-up content sizing (clipped axes ask 0).
2. Width distribution (`percent`, weighted `GROW` smallest-first, shrink largest-first to min).
3. `aspect` heights, text line-wrapping, bottom-up height, then height distribution.
4. Layer-sorted float placement and draw-command emission.
5. Pixel rounding of edges/sizes (disabled during transitions; text sizes round up so boxes never
   clip; borders snap to whole device pixels). Text spans cache across two swapping frames.

### Text

Single layout leaf (`text.odin`) shared by `label`, `text` (`prose`), `rich_text`, `markdown`,
tooltips and controls: `text_begin` -> `text_span`/`text_link`/`text_box`/`text_space` ->
`text_end`. `FIT` asks for one line and keeps at least the widest word. For `GROW` or fixed
widths, pass `fit=false` to `text_height` or `text_end_height` to measure breaks inside long
words. `Markdown_Style.text` and `Text_Field.text` use the same `Text_Style` as `text`.
Paragraphs use the prose line height by default. A multiline field uses its line height for
layout, scrolling and picking the caret row. Fields align to the start and scroll without an
ellipsis so every character stays reachable. `Text_Style.letter_spacing` (em,
`letter_spacing` in `.ui`) is added after every character as in CSS, so a run measures the sum of
its parts; measure, wrap, ellipsis, caret hits and glyphs all take it. `label` takes `spacing` in
the same units. `Menu_Item.letter_spacing` applies to its label and the width it requests.

## Draw list

- `Vertex` matches renderer layout (`types.odin`, sRGB straight alpha). `quad_pack` / `quad_user`
  tag host quads (thumbnails, material spheres). `Draw_Command` splits on scissor/surface
  (`Begin_Layer`/`End_Layer` index `Frame.layers`).
- Screen containers emit scissor rects; `clip_push`/`clip_pop` clips triangle geometry directly
  (always used in world panels).
- `draw_polyline` joins the core and faded edges at each distinct point, with a miter limit of
  two radii. Optional `segment_colors[i]` overrides the stroke from point i to the next point.
- `draw_*` (`draw.odin`) emits analytic SDF `Shape` quads (rounded rect, ellipse, ring, border,
  shadow), `draw_text_decorated` (shadow/outline/italic/bold/underline/strike), `color2` text
  gradients, and `draw_program` (renderer UI shaders + optional masked image). Overflow drops whole
  and increments stats.
- A negative radius in `Shape_Style.radii` or `Paint.corners` cuts that corner at 45 degrees.
  `style_corners` combines `.ui` `radius` and `chamfer` clockwise from top left. A positive cut
  wins over rounding. Shadows and widget hits use the same clamped cuts as the 96-byte shape.
- Fills (`Gradient`): `Linear` at `angle` (radians from down toward right; corners take the end
  stops, CSS) or `Radial` (to the ellipse through the corners), up to `GRADIENT_STOPS` colors
  (`fill`, `fill2`, `fill3`, `fill4`) at `stops`, mixed premultiplied. Two colors along a line keep
  `SHAPE_GRADIENT_TWO`; more stops pack places in `fill` and colors in `fill2`, so `Shape` stays 96
  bytes. `gradient_color` mirrors the shader on the CPU.
- `draw_image_mask` (`SHAPE_MASK`): an image of the texture table in `Image_Mode.Alpha` or
  `Luminance` cuts the node's fill and gradient; its drop shadow is the same mask, blurred through a
  coarser mip. Nine-slices, host quads and programs draw as plain images.

The [display effects](../../../../docs/game/ui/display-effects.md) use the ordinary
`program` and four finite `program_values` slots. A programmed Box or Image reads a normalized
first slot from a numeric expression in `bind_value` or a Value animation. A Box used as a drag
source or drop target keeps its payload binding. The resolved look is local to each node copy.

### Screen composition

`Box.layer` (`Layer_Style`, `composition_begin`/`_end`) isolates subtrees in transparent surfaces
with group opacity, rounded clip and optional `backdrop_blur` (up to `COMPOSITION_DEPTH`; requires
screen or `offscreen` panel without rotation; dropped on scene world panels or `max_paints`
overflow). Floats escape parent composition.

## Font

FreeType R8 atlas per `(font, em_size * density)` (1:1 device pixels). On demand, `font_face_ask`
rounds to half a layout unit and `font_faces_add` installs requested faces between frames.
`font_ask` requests missing glyphs, `font_update` grows the atlas only between frames and
`font.revision` signals re-upload. Embedded Inter 4.1, Book (360), italics and JetBrains Mono are
the defaults (`FONT_DEFAULTS`, `FONT_FACES_EDITOR`). `std/ui_format.builtin_font` resolves
`regular`, `medium`, `semibold` and `mono` for loading and dependency scans. Display faces in the
`fonts` plugin load as ordinary `.font` assets. Missing glyphs fall back to `FONT_REGULAR`,
then `?`. Uses light auto-hinter, subpixel horizontal phases for small sizes, GPOS kerning
(`font_kerning.odin`, no ligatures), CSS line-box leading (`TEXT_LINE`, `text_leading`) and
`layout_walk` word breaking (`text_edit_lines` for carets). Glyph alpha is the R8 coverage
times text opacity on both light and dark backgrounds.

## Interaction

`interact(ctx, id, flags)` tracks `ctx.hot` (top layer, last painted, clipped), `ctx.active`
(pointer capture), `ctx.focus` (`clicked` on press or release with `release_activates`). With
`navigation`: Tab/`order`, directional arrows/gamepad, `Focus_Link`, `Focus_Group`, `nav_group`,
`unfocusable`, popup/modal layer lock, and click-outside hiding only the focus ring (editor clears
focus). Arrows prefer widgets that face the current one, then candidates in a forward cone.
Arrows allow edge overlap up to a quarter of the smaller widget's size along the travel axis.
They rank by forward gap plus twice the distance from the current center to the candidate's
cross-axis span, with center alignment breaking close ties. Wrapping starts at the opposite
group edge with the same cross-axis alignment.
`escape(ctx)` fires once if no field/popup consumed Escape/`Pad.Cancel`.

## Widgets

- `canvas` (`draw_user`), `label`/`text`, 16-grid vector `Icon`s (`icons.odin`, `icon_custom_set`
  for plugin icons; one icon per concept everywhere).
- `markdown`: streaming zero-alloc parser (headings, lists, quotes, fenced code with copy button,
  inline bold/code/links/pills via `Markdown_Style.resolve`, lazy row heights via `rows_begin`).
- `button` (`ghost`/`well`/`toggle`/`field`/`accent`; disabled draws at 40% opacity). A sheet
  resolves the variant with `widget_states`: selected, hover, navigation focus, pointer held
  and disabled. A disabled button retains its selection and takes no press or focus. Editor-only
  controls live in `editor/kit` (`kit.column_label` enforces `label_width`).
  `disabled_begin`/`_end` disables subtrees and cancels active edits.

### Text fields

`text_edit.odin`: editor first-click selects all (game field places caret); Enter/Tab/blur commit,
Escape discards; `multiline` draws visible lines only; `password` masks display; `read_only`
selects and copies but no key changes the text; single active `ctx.edit` (`TEXT_EDIT_CAPACITY`)
with per-edit undo/redo (`Primary+Z`/`Y`/`Shift+Z`) and word nav.

An editor field can set `placeholder_color` for its surface. The default is `text_faint`.
Text and number fields take text metrics and decoration from their resolved look, including
letter spacing for caret placement. Their gradient, stroke, corners and shadow come from the
same look as those of a button.

Game `Field` nodes take `multiline` and `read_only`. Shift+Enter adds a line, the wheel scrolls
the active field, and a caret move resumes reveal. The event carries up to 255 bytes. The host
commits the full buffer from the instance before refreshing it.

`selectable` on `Text` or `Rich_Text` maps the pointer to laid out pieces after wrapping. One
selection follows focus. Double-click selects a word and Primary+A/C selects all or copies the
displayed text through the host. Rich links can contain `<b>`, `<i>` and `<code>`. Markdown
parses emphasis, bold and inline code inside ordinary link labels with one target per link.

### Number fields

`number_field` (click types, drag scrubs, Escape reverts, `began`/`ended` delimit undo), `slider`,
`slider_field` (finite range), `stepper` (snaps to `step`). `kit.vector_field` and
`kit.color_field` report `changed` for the whole value and `axes` for individual edits.
Tab ends one edit and can begin another in the same frame. A fully selected number shows the
sign first. Moving the caret scrolls to it. Units stay at the right of each field. A value
that does not fit fades over the last third of an em before the unit at rest and scrolls
without fading during editing. Transform uses a narrower label column for its three axes.

### Popups and scroll

- `panel` (floating or `docked`), nested `popup.odin` (up to `POPUP_DEPTH`, auto-flipping via
  `float`, optional `Popup.search`, `dropdown` cursor navigation without stealing focus,
  `menu_button`, `TOOLTIP_DELAY` tooltips, click-outside dismissal, `modal`).
- Give `menu_header` a sized `Text_Style` for a section label. `Menu_Item.shortcut_size` controls
  both the space reserved for the shortcut and its text size.
- Up, Down and Enter in a popup search use only enabled choices across `row`, `popup_row`
  and menu items. Disabling an open picker closes its list and releases its search.
- `scroll.odin`: caller-owned offset, virtualized `list_begin`/`rows_begin`, innermost-scrollable
  wheel routing (horizontal fallback, Ctrl/Cmd+wheel `zoom`), focus auto-scroll, `Scroll.bar`.

### Graph

`graph(ctx, id, width, height, ^Graph, ^Graph_View)` (`graph.odin`) draws nodes and arrows that
the pointer pans, zooms and selects. It returns `Graph_Event` (`clicked`, `double`, `right` as
node+1). The caller keeps `Graph.nodes`/`edges` (strings live until the frame ends) and the view.
It calls `graph_changed` when they change and `graph_fit` to show all of it, however small.
`Graph_View.layout` (`graph_layout.odin`):

- `Horizontal`/`Vertical`: layers by longest path, as Graphviz dot. With `focus` (node+1) they
  count from it: users before, uses after, as Sourcetrail. Barycenter sweeps keep the order with
  the fewest crossings, nodes center on their neighbors, and cycle edges draw back as `back`.
- `Free`: forces as Obsidian's graph view; it cools to still, and a dragged node warms it again.

A graph too big to read whole first shows its focus, or the start of its layers, at a readable
zoom. Edge labels show while there are few edges, else those of the hovered node.
Switching layouts eases each node to its new place. Arranging uses `context.temp_allocator`
only when the graph or layout changes; a frame allocates nothing. The graph is a `.Scroll` widget
without content, so the wheel over it zooms and leaves any scroll area around it still.

### Sheet

Context default look loaded from a `.ui` style sheet (`context_sheet_set`, `tone`, `metric`,
`sheet_look`; editor uses `assets/editor/theme.ui` via `kit.theme_set`: stepped grays
bar -> canvas -> `panel` -> `card` -> `raised`, darker `well`, violet accent only for primary).

## Game interfaces

- Linear `Progress.segments` draws 2 to 255 whole cells (`progress_cells`: floor with a float
  margin, at least one above zero). Zero or one is continuous. An explicit node count overrides
  its style, with an explicit zero stored as one so absence can inherit.
- A use patches the `Values` group key by key (`tree_node_patch`): zero keeps the widget's value.
- `Draw_Node.radius` is `style_corners`: negative entries are chamfer legs.
- `image` (tint/9-slice/`Image.fit`/`image_frame`), `progress` (`fill_mode`; `Radial` is one
  analytic arc shape per track and fill: `arc` start and sweep in turns, round ends from its
  corners), `text` (`reveal` typewriter without reflow),
  `anchored` (safe area), `skin_look`, and style-driven game controls (`game.odin`: radio,
  selector, dropdown with `Options` `|`/`Label=Value`, slider, checkbox, button).
- **Animation (`anim.odin`):** `Anim_Library` (`std/anim` `Keyframe` + `Ease`/`Loop`), caller-owned
  `Anim_Player`/`Anim_State` (`anim_react`). Animates visuals (`Value`, `Frame`, `Reveal`,
  `animated` transform/tint), never layout size (use `layout_transition`); hover/focus states use
  style `transition`.

## Data tree

`tree_source_read` in `ui/doc_load.odin` reads UTF-8 JSON with `"version": 1`, `id` and optional
`use`, `state`, `params`, `tokens`, `styles`, `animations` and `nodes`. The host supplies path and
widget resolution at load or cook time. The editor kit reads its theme with the same loader. Cooked
trees load directly from binary tables. Each node keeps its fixed name. Its other strings, including
focus links and templates, refer to `Tree_Data.text` by byte offset and length. Linking and
expansion relocate these references before the frame loop.

Source edits live in `cook/author/ui_json.odin`. The inspector, RPC and CLI edit ordered JSON.
`author.ui_apply` handles whole documents, subtrees and patches. It validates the resulting bytes
with `uitree.read_source` and `ui_cook.validate` before a write. Game types enable binding checks.
Moving a widget parameter target keeps uses intact. Renaming or removing an input updates uses
and forwarded parameters in source.

`Widget_Tree` (`tree.odin`, `tree_data.odin`): flat preorder arrays loaded atomically via
`tree_load` (rejects OOB refs, bad preorder, NaN, invalid anims). `tree_build` emits `Tree_Event`s
and `animating`.

For live diagnosis use [play.ui](../../mirai-agent-api/references/methods.md#play) with
`detail:true` or a single expanded `node` name. Between frames, `widget_inspect` reads the
last hit area and uses the same pointer and focus tests as input. The widget keeps its clip
rectangle and text fit across retained replay. `tree_inspect` resolves the last style inputs,
including the pre-layout container query size, and evaluates bindings against the instance's
packed values and component locals. Its results borrow temporary memory and the live instance.
Keep formatting and diagnostic traversal out of the frame loop.

`mirai ui audit [project] [--sizes 1280x720,1440x900,1920x1080] [--json]` uses the same
compiled game types as `ui check`. It lays out each document on the CPU with source-language
text, built-in fonts and default binding values. It opens hidden roots and Switcher paths,
visiting each page with its ancestors selected and independent switches on their first page.
It inspects the first item of a list. Errors exit nonzero. Duplicate labels and low contrast
against known fills are warnings. Check `frames[].pages` and `checked` for coverage.

Use `mirai rpc ui.audit` during Play for actual values, visibility, fonts and the current
viewport. It inspects the last completed frame in layout units without changing pages or
advancing time. Check `problems` for GUI reports including failed bindings. `ui.audit_frame`
requires the same id scope as `tree_build`. Only call `ui.audit_sweep` on disposable offline
trees and instances because it overrides page selection and visibility.

- **Controls** commit validated changes through `Bind_Host.edit` before game event delivery.
  Keep the original offset and field index across packing. Read-only ancestors, records,
  table rows and entity hops prevent automatic edits. The host checks remote ownership.
- **Callbacks** use `Context.draw_user` with `Bind_Kind.Any`. `Custom` builds widgets in
  its own box and ID scope during layout and can return a clicked item through `node.click`.
  `Draw` paints after layout with a resolved rectangle.
- **Containers:** `Scroll`, virtualized `List` (`bind_key` preserves per-item focus/hover/
  `layout_transition` slots across reorders), container `Button` (`set` and `bind_selected` for
  tabs + `Switcher`), `Popup`, `Modal`, `Radial` (stick/arrow/pointer aim).
- A clipping `List` or a direct child of a matching `Scroll` samples up to `TREE_LIST_PROBE`
  items. Its instance caches measured widths in Row, heights in Column and the maximum height of
  each Grid or uniform Wrap row. Unvisited items start at the sample average. Row prefixes include
  gaps. Padding reserves skipped rows and a neighbour on either side supports navigation. The
  item slot follows `bind_key` across reorders. A Stack builds all its overlapping children.
- **Paths & templates (`tree_bind.odin`):** dotted paths over components/storages/arrays/`Entity`
  hops (`@` for widget `data`), resolved at `tree_instance_init` against `serial.Schema`.
  Pass the registered provider roots when linking widgets, including nested imports. Plugins
  register read namespaces via the default of a `@(storage,life="host")` whose sole field is
  `host.UI_Bind_Provider` (supplying `resolve` and `paths`); `engine/gui` caches typed reads
  outside the world and refreshes named rows on record generation changes.
  `@stats.hp` follows widget data unless `stats` is registered. Quote record leaves with spaces
  or hyphens, as in `@inventory.count.'Green Tea-II'`. The provider lists paths for the picker,
  and the offline check rejects missing or ambiguous rows when project records are available.
  `tree_values_refresh` copies only stamped/visibly-changed fields (thresholded by decimals/pixels).
  A Prompt takes either a static `action` or a text/enum `bind_action` path. Empty names collapse
  it. A positive `hold` in seconds shows progress from the same action on the active input device.
  `mirai ui check` resolves static actions after widget expansion, including Button actions shown
  by Action_Bar and literal Rich_Text prompt tags, against the project's `@(actions)` declarations.
  Supports locale numbers, times, CLDR plurals, `Localized` `.strings` keys, `Collapsed`/
  `Invisible`, action `Button`s, `Action_Bar`, `Prompt`, `Rich_Text` tags, and `ui.Game_Source`.
- **Expressions (`tree_expr.odin`):** compile predicates, displayed text, read-only values and
  template operands into a flat postfix program at instance creation. `bind_variant` accepts text
  or enum results, including `Ship.hull < 0.2 ? 'danger' : 'normal'`. Direct fields use the
  same parser and keep their typed offsets. Every operand registers its own range. The frame
  stack is bounded by parser depth. Each slot caches visibility, selection and disabled predicates.
  The same dirty ranges that invalidate formatted text invalidate dependent predicates, including
  a local write before the next node builds. Reassigned list slots lose their cached predicates.
  A zero divisor yields zero. `Bind_Host.record_type` resolves
  the row schema, `record` returns a row and stamp, and `localize` resolves `t(key)` with a stamp
  for language and table changes. Its user must outlive the instance.
- **Reactive animations:** In `events`, map `on_change`, `on_decrease` and `on_increase` to clip
  names. A direction takes precedence over the generic change. Each visible copy compares its
  numeric `bind_value` with its preceding sample, skipping initial display. Set `bind_watch` to
  watch another expression, e.g. `Ship.hull < 0.2` with `on_increase` for entering danger.
  Reactive `value` keys from 0 to 1 interpolate the displayed sample toward the new sample.
  An interrupted transition continues from its displayed value. A finished clip releases its
  overrides. Visibility and click clips retain their absolute keys.
- **Local state (`tree_state.odin`, `pages.odin`):** The tree stores scalar declarations in `states`
  and button assignments in `sets`. Linking relocates set ranges and declaration scopes.
  Each referenced `$name` has a region and preallocated values per component copy. Keyed lists
  retain those slots across moves. A `set` writes locals directly and other fields through the
  normal event commit. Compile each RHS once, accepting matching expressions and color arrays.
  A Switcher bound to `$page` restores its previous value and focus on Back or Cancel.
  At its first page the request passes to the enclosing Switcher with history. `tree_pages_focus`
  marks the first control of each page to take focus on first show (outside `List`), unless a node
  explicitly sets `Focus_First`.
- A `Field` edits `bind_value`. A `Radio` writes its scalar `value`. Use `{expr:fmt}` directly
  in `text` and translations. A table list captures each row entity at refresh. Commit through
  the host to check ownership of the captured row or the destination of an entity hop.
- **Drag (`tree_widgets.odin`):** `Draggable`/`Drop` share one route (`Context.drag`): the pointer
  drags past `DRAG_DISTANCE`; under `navigation` each `Drop` is a focus stop the pointer goes
  through, Accept takes the `Draggable` it holds (`Drag.carried`: it is where the focus is) and
  Accept lets it go; Escape/Cancel ends either. Both emit `Dragged`, `Drag_Entered`/`Drag_Left`,
  `Dropped`, or `Drop_Refused` on a `Drop` whose `accepts` is another tag. The
  `drop_mode` defaults to `None`. `tree_commit_drop` swaps same-type writable fields or
  reorders whole items in one array or slice. A refused operation moves nothing.

### Styles and variants

`Style_Patch` overrides per field; `Style_Variant` matches `(variant, states)` (named beats
wildcard, last wins; `Focused` is nav focus only). Supports `transition` (colors/shadow/move/scale)
and `layout_transition` (`Cubic_Out` rect glide, `Frame.transitioning`); rules and
transitions also carry `rotate`/`skew` (radians about the center: shape, shadow, clip and hit test
turn together), the gradient and `letter_spacing`. `tree_settle`
(`tree_names.odin`) resolves tokens/`extends`/layout inheritance at load/link time (`STYLE_KEYS`);
per-node style overrides are unnamed styles with `extends`. `mirai ui check` warns about
box shadows on transparent `Text` and state fills that keep a selected text color.
See [styles](../../../../docs/game/ui/styles.md#tokens-and-styles).

### Widget files

`Split_Pane` takes two children, row or column direction, a `min_pane` in layout units and an
optional `bind_value` ratio. `Color_Picker` binds RGBA bytes or linear floats. Game and kit use
`ui.color_picker` for the saturation/value plane and hue strip.

Image rows store `vector`. The path lives in the shared strings table. Relocate
its offset at link and flatten and triangulate once at tree load. The tree owns the geometry.
`Image.vector` accepts SVG M/L/H/V/Q/T/C/S/A/Z in either case, `view` as [w,h] or [x,y,w,h], a
stroke width and a boolean fill. Flatten to a tolerance of 1/256 of the longer view dimension. Fill
miters are computed once, then scaled by half a device pixel either side of the edge. Only paths
whose bounds including stroke can cross the view request a local clip. Parent clips still apply.

The assets-only `ui_controls` plugin mounts `tabs`, `collapsible`, `table` and `tree_view` under
`plugins/ui_controls/`. Each imports `theme.ui`. Tabs and sortable headers bind lists of
label/index records. The game orders rows and supplies visible tree rows with depth and open
state. See [controls](../../../../docs/game/ui/controls.md#reusable-widgets).

Component `.ui` files expand statically at `tree_link`/`tree_load` into flat arrays (no local
component form, no runtime virtuals; validates cycles/paths/`TREE_EXPANDED_NODES`; one component
row per referenced file stays in `use` until removed). Uses namespace child names (`menu/action`),
bind `@` to `data`, pass `params` as overrides, and insert children into `Slot`. A single
empty Box accepts children directly. A parameter can name a control for its primary input.
Use `ui.describe` to discover widgets and `ui.paths` for their binding parameters.
Run `mirai ui check` on projects you touch. Convert old numeric enum choices, options and
predicates using the original game declaration. Never infer ordinals from reordered members.

Grid accepts `tracks`, `row_tracks`, `span`, `row_span` and `auto_fit_min`. A track can use
`{"minmax":[80,"grow"]}` or a numeric upper bound. The loader flattens the two axes into
`grid_sizes` with first/count ranges in `grid_tracks`. `grid_tracks_add(ctx, []Size{...})`
copies into the frame pool. `Context_Desc.max_grid_tracks` counts individual sizes (1024 by
default). Auto-fit uses the inner width and gap and keeps at least one column.

Styles and nodes store ranges of `responsive` patches. At build time, inclusive width, height
and aspect bounds match the surface (player area or panel) or parent container. Fixed parent
sizes are immediate. Other sizes use the previous measurement and invalidate retention and idle
on change. Apply style then node in array order before state variants. A derived style inherits
the array unless it supplies one.

Use `ui.binding_accepts` for field compatibility in both the path picker and runtime.

### World markers and button signals

- `WorldMarker` takes exactly one entity or world point. `Game_Source.marker` resolves it against
  the current player view. Keep its screen live across camera and transform changes. Project in
  camera-relative coordinates and intersect the inset viewport before dividing by clip w.
  See [world markers](../../../../docs/game/ui/feedback.md#world-markers).
- A Button's `Clicked` event captures the bound target of its list item. `engine/gui` checks
  the handle and queues the [signal](../../../../docs/game/ui/feedback.md#button-signals).
  An absent binding uses the screen's bound entity. A bound null handle sends nothing.

### World panels

`world_panel` opens a 3D surface (`Frame.placements`, meter or constant screen-point sizing,
optional `Billboard`). `Input.ray` hit-tests nearest non-occluded (`depth_test`, `World_Ray.scene`)
panel when no screen widget captures pointer; `offscreen` panels render to texture
(`world_panel_aim`). `Input.center_aim` routes an unplaced scripted pointer or captured mouse
through the view center while preserving button edges. No nesting or tooltips.

## Known limits

- Clipboard goes through host callbacks; the cursor is `ctx.cursor` of the frame (a `.ui` style
  sets it with `cursor` while its node is hovered, held, or under the pointer disabled), which
  `host` resolves against the editor's and shows
  ([gui](../../mirai-gameplay/references/libraries.md#gui)).
- Texts rebuild per frame; virtualize long lists with `text_height` / `rows_begin`.
