# Grids, slots and dragging

A grid of slots the player fills by dragging, with the mouse or without it. The interface moves
nothing by itself: it reports what was dragged where and the game writes its own data.

## A grid

`"direction": "grid"` lays the children of a node in rows of `columns` cells, all as wide or as
wide as the widest child of each column; `gap` separates them and `align_x`/`align_y` place each
child inside its cell. A child with `"span": 2` takes two columns. A `List` with `bind_items`
inside the grid repeats a slot per element of an array: [hud-panels.md](hud-panels.md#hud).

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

- Mouse: press on the `Draggable`, move and let go over the `Drop`.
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
