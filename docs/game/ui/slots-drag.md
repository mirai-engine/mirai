# Grids, slots and dragging

Players can drag items with the mouse or move them using focus. Choose a built-in operation
for ordinary moves or handle the drop in the game for custom rules.

## A grid

`"direction":"grid"` with `columns` divides the available width into equal cells. Set `gap`
between cells and use `align_x` and `align_y` to position each child inside its cell. A child
with `"col_span":2` takes two columns and one with `"row_span":2` two rows. A `List` with
`bind_items` repeats a slot per element of an array. See [the HUD example](hud-panels.md#hud).

For as many equal columns as fit, set `"auto_fit_min":100` instead of a column count. With
a gap of 10 and 320 units inside the padding, three columns fit. At 319 units the grid uses
two. A narrow grid always keeps at least one column.

`tracks` gives one size per column and `row_tracks` gives the heights of the first rows.
Either sets the direction to grid. Both accept numbers, percentages, `"fit"`, `"grow"` and
bounded growth such as `{"minmax":[80,160]}` or `{"minmax":[80,"grow"]}`. Each track
uses a slot in the frame's shared size pool.

For a fixed label and a control that fills the remaining width, give the grid two tracks.
The first child here spans both rows. Further rows fit their contents.

```json
{"name":"options","kind":"Box","width":"grow","tracks":[120,"grow"],
 "row_tracks":[32,40],"gap":8,"children":[
   {"kind":"Text","text":"Audio","row_span":2},
   {"kind":"Button","text":"Music","width":"grow"},
   {"kind":"Button","text":"Voice","width":"grow"}]}
```

### Items of several cells

`col` and `row` place a child at a cell, counted from 0; without a `row` it goes where the grid
has room, around the placed ones. A list places each item from its own data with `bind_col`,
`bind_row`, `bind_col_span` and `bind_row_span`. They take a number of the item or an expression
such as `"size.0"` or `"turned ? high : wide"`.

An inventory of 6 by 8 cells is two lists in a stack: the empty cells, which take what is dropped,
and the items over them. Both have the same columns, row height and gap, so they line up.

```json
{"name":"pack","kind":"Box","direction":"stack","width":414,"height":554,"children":[
  {"name":"cells","kind":"List","count":48,"direction":"grid","columns":6,"gap":6,"width":"grow",
   "children":[{"name":"cell","kind":"Box","width":"grow","height":64,"flags":["Drop"]}]},
  {"name":"items","kind":"List","bind_items":"Pack.items","bind_value":"Pack.count",
   "bind_key":"id","direction":"grid","columns":6,"gap":6,"width":"grow",
   "row_tracks":[64,64,64,64,64,64,64,64],"children":[
     {"name":"item","kind":"Box","width":"grow","height":"grow","flags":["Draggable"],
      "bind_col":"col","bind_row":"row","bind_col_span":"wide","bind_row_span":"high"}]}]}
```

`Dropped` on `cell` gives the item in `from_item` and the cell in `item`: its column is
`item % 6` and its row `item / 6`. The game decides whether the item fits and writes its `col` and
`row`. A cell past the last column moves left until the item fits, and a negative column or row
lets the grid choose. `mirai ui check` warns when the parent of a cell is no grid.

Use `"direction":"wrap"` with fixed or minimum child widths to move whole controls onto
another line when the panel narrows. For a stable column count use `tracks` with
`"grow"` or percentages. Check both widths with `ui.capture` and its `size` argument.

## Swap and reorder

```json
{"kind":"List","bind_items":"Bag.slots","children":[
  {"kind":"Box","name":"slot","flags":["Draggable","Drop"],"drop_mode":"Swap",
   "width":64,"height":64,"children":[{"kind":"Image","bind_image":"item.icon"}]}]}
{"kind":"Box","name":"hand","flags":["Draggable","Drop"],"drop_mode":"Swap",
 "bind_value":"Bag.equipped","width":64,"height":64}
```

A handle in a bound list carries its item by default. A box can name a specific field with
`bind_value`. The destination decides what happens. `Swap` exchanges two writable values of
the same type. `Reorder` moves a whole item within one array or slice, shifting the other
items in order. The engine checks both ends and reports `Dropped` on success or
`Drop_Refused` for an invalid move. Use the default `None` to handle the move yourself.

## Drag and drop

```json
{"name": "bag", "kind": "Box", "direction": "grid", "columns": 4, "gap": 6, "children": [
  {"name": "slot", "kind": "Box", "style": "slot", "flags": ["Drop"], "accepts": "item",
   "children": [
     {"name": "item", "kind": "Box", "style": "item", "flags": ["Draggable"], "tag": "item"}]},
  {"name": "bin", "kind": "Box", "style": "slot", "flags": ["Drop"], "accepts": "junk"}]}
```

- `Draggable` is what is dragged and `tag` what it carries. `Drop` takes what is let go over it;
  `accepts` is the one tag it takes, or any without it. `ghost` on the `Draggable` names the node
  that follows the drag instead of a copy of it (a `Collapsed` node shows only then).
- The style of a `Drop` has the state `over` while something it accepts is over it:
  [styles.md](styles.md).
- `Dragged` comes on the node dragged. `Dropped` comes on the `Drop` that accepts it, the innermost
  one, with `from` (the name of the node dragged), `from_item` (its element of a `List`) and
  `from_entity` (the entity of its interface): `gui.dropped(events,screen,"slot")` reads it.
- `Drop_Refused` comes instead on a `Drop` that does not accept the tag, with the same `from`:
  `gui.ui_event(events,screen,"bin",.Drop_Refused)`. It is why nothing moved: show it or sound it.
- A rule of the game (a full bag, a locked slot) is the game's: it reads `Dropped`, leaves its data
  as it was and says why in its own data, which the `.ui` binds.

## Mouse, gamepad and agent

All three give the same events, so the step that reads them is one.

- With a mouse, press on the `Draggable`, move and let go over the `Drop`. A draggable `Button`
  reports `Clicked` when released over itself without starting a drag.
- Keys and gamepad, on a screen that takes input (`Menu`, `Modal`): every `Drop` is a stop of the
  focus. Accept (Enter, Space, South) on a `Drop` takes the `Draggable` it holds, the arrows or the
  d-pad carry it and Accept lets it go where the focus is; Escape or East puts it back. A
  `Draggable` outside every `Drop` is a stop itself.
- Agent: `play.step` with `gamepads`, `tap_keys` or `mouse_position` and `mouse_buttons` is the
  same player ([input](../testing/scenario.md#input)); `play.ui` says where each node is and which
  one has the focus.

## Pitfalls that fail silently

- A `Draggable` and its `Drop` need names: the events carry only their hashes.
- A `Passive` screen (a HUD) drags nothing: give the screen `input` `Menu` or `Modal`.
