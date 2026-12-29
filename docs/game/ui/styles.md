# Styles, tokens and shared components

A [UI document](writing-ui.md) resolves styles at load time. Inspect `assets/menu/theme.ui`
or start with [complete examples](look.md). [Responsive rules](layout.md) adapt to the space.

## Tokens and styles

```json
{
  "tokens": {"accent": "#7050f0", "glass": "#ffffff1a", "text": "#f2f2f5"},
  "styles": {
    "base": {"font": "semibold", "size": 22, "color": "text", "italic": true},
    "button": {"extends": "base", "fill": "glass", "program": "Ui_Slant",
      "program_values": [0.32, 0, 0, 0], "transition": 0.08, "width": 360, "height": 56,
      "text_x": "center", "text_y": "center", "hover": {"fill": "accent"},
      "focus": {"extends": "hover", "move_x": 4}, "pressed": {"scale": 0.97},
      "disabled": {"fill": "#ffffff0d", "color": "#ffffff59"}},
    "dim": {"fill": "#0e0e10e6", "fill2": "#0e0e1040", "gradient_angle": 1.5708, "blur": 4}
  }
}
```

- `extends` inherits omitted fields from a local or imported style. Edits reach all its uses.
- Colors take `#rrggbb` or `#rrggbbaa`, sizes take numbers and both accept token names.
- `radius` rounds corners. `chamfer` cuts them at 45 degrees. Give either a length, a numeric token
  or four lengths clockwise from top left. A positive cut replaces rounding on that corner.
  The fill, stroke, shadow and pointer follow the cut. Lengths stop at half the shorter side.
- For a glow, center a colored shadow on the shape, for example
  `"shadow":{"color":"#58edff66","blur":9,"x":0,"y":0}`. Leave room around it inside a clip.
- `shadow` casts a box (`color`, `blur`, `x`, `y`). For glyphs use `text_shadow` (`color`, `x`,
  `y`). `mirai ui check` warns when a `Text` has a box shadow with transparent fills and stroke.
- `fill2` makes the fill a gradient from `fill`, downward, or toward the right with
  `"gradient_angle": 1.5708`. `"italic": true` draws the text in the italic of its font; `color2`
  takes its glyphs down to that color (gold).
- `program` colors a fill or image with up to four `program_values` (no defaults). See
  [display effects](display-effects.md). Other programs include `Ui_Slant` (`lean`), `Ui_Polygon`
  (`sides`, `turn`, e.g. 6 and 0.0833 for a flat hexagon), `Ui_Radial_Gradient` (`color`, `reach`),
  `Ui_Rays` (`count`, `turn`, `speed`, `fade`), `Ui_Shine`, `Ui_Gradient_Sweep`, `Ui_Dissolve`
  and `Ui_Radial_Wipe`. An `Image` takes `shadow`, `radius`, `stroke` and `program` as a `Box` does.
  The bar of a `Scroll` is `bar` wide: `knob` (`mark` when hovered) over `track`, with `radius`.
- States merge per field in order from `selected` through `hover`, `focus` (keys or gamepad),
  `over`, `pressed` and `disabled`. A state can inherit with `"focus":{"extends":"hover"}`.
  If `selected` sets `fill` and `color`, a later fill keeps that color. `mirai ui check` warns
  about the contrast risk. Set both colors in the later state or use a stroke for focus.
- `move_x`, `move_y` and `scale` animate with `transition`; layout and hit areas stay in place. The
  pointer follows `rotate` (radians clockwise) and `skew` (right per unit up). `layout_transition`
  takes seconds for layout changes. Set the [cursor](cursor.md) with `cursor`.
- `backdrop_blur` (8 to 24) frosts what is behind a panel with a translucent `fill`. Avoid it on
  each cell of a list: every box with it costs its own blur.
- Layout goes in a style too: `width`, `height`, `direction`, `gap`, `padding`, `align_x`,
  `align_y`, `justify` and `z_order`. A node only needs to specify what differs.
  Set `responsive` on a style or a node to match a surface or container breakpoint.
- `"wrap":"words"` wraps `Text` or `Rich_Text` to its final width and grows its height.
  `"align_y":"baseline"` on a row aligns texts of different sizes.
- `variants`: `"variants": {"gold": {"fill": "#ffd700"}}` is a look a node picks with `variant` or
  `bind_variant`. Bind a text or enum field, or an [expression](expressions.md) such as
  `"bind_variant":"Ship.hull < 0.2 ? 'danger' : 'normal'"`.
- Use `font` with `regular`, `medium`, `semibold`, `mono` (JetBrains Mono) or a
  [display face](bars-images.md#display-fonts) such as `plugins/fonts/space_grotesk.font`.
  `letter_spacing` is in em. At size 20, `0.1` adds two units per character.

## Share across files

A document that says `"use": ["menu/theme.ui"]` names the tokens and styles of that file. No file is
special. A node that takes a style of it follows the changes of that file when it loads.

## Widgets

A widget has one root. Import its file and use the filename without its extension as the kind.
For example, save this as `assets/menu/select_row.ui`.

```json
{"use": ["menu/theme.ui"],
 "params": {"label": "label", "options": "control.text", "bind": "control"},
 "nodes": [{"name": "row", "kind": "Box", "style": "row", "children": [
   {"name": "label", "kind": "Text", "style": "row_label"},
   {"name": "control", "kind": "Selector", "style": "selector"}]}]}
```

And a screen that uses it:

```json
{"use": ["menu/theme.ui", "menu/select_row.ui"],
 "nodes": [{"name": "shadows", "kind": "select_row", "label": "Shadows",
            "options": "Off|Low|Medium|High|Ultra", "bind": "Graphics_Settings.shadows"}]}
```

- In `params`, a node name picks its main input. Here `label` sets text and `control` binds
  the selection. A field name means the root field. When a child has the same name, use `.field`
  for the root or `node.field` for the child. Use `node.parameter` to forward a nested widget
  parameter. Reading returns the full target.
- A use may set node keys of the root. Of `set`, `index`, `count`, `segments`, `value`, `back`,
  `limit`, `delay`, `range`, `particle` and `draw`, a zero or empty one keeps the widget's value.
- A lone Box accepts children. Otherwise put `"slot":true` on the last container whose
  subtree ends the file. `data` supplies `@` itself, fields such as `@hp` and nested fields
  such as `@stats.hp`. Registered [plugin values](bars-images.md#plugin-values) such as
  `@ability.health` read the screen entity. Use `@.ability.health` for a local field of that name.
- In the editor, Make widget exposes named texts and bindings as parameters. Edit them on
  the root's Parameters card. Each use gets a Widget card with typed pickers. Advanced holds
  data and overrides. Values follow a parameter moved or renamed.

## Animations

```json
"animations": {"pulse": {"scale": [1, 1.2], "seconds": 0.6, "ease": "Quad_In_Out",
                         "loop": "Ping_Pong"}}
```

Animate `offset`, `scale`, `rotation`, `opacity`, `color`, `value`, `frame` or `reveal`. Use
`"events":{"shown":"pulse"}` for `shown`, `hidden` or `clicked`, or
[watch a value](feedback.md#reacting-to-a-value). For keyframes, use
`tracks` (`[{"property": "Scale", "keys": [{"time": 0, "value": [1, 1, 0, 0]}]}]`) and a
`"kind": "Sequence"` or `"Parallel"` names others in `parts`. A key is the one of a clip of an
`.anim`: `time`, `value`, `ease` (`Linear`, `Cubic_Out`, `Back_Out`, `Bounce_Out`... the eases of
the engine) and `interpolation` (`Linear`, `Step`, `Cubic`).

## Pitfalls that fail silently

- `ui.write` and `ui.check` report missing names, files, broken parameters and cyclic imports.
- A `.ui` that uses another needs that file at runtime: keep it in `assets/`.
