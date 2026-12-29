# Menus, pause and settings

The template shows `menu/main.ui` on Menu, `menu/shell.ui` on Pause and the HUD while Playing.
Graphics groups quality, display and frame pacing. Audio adjusts five mixer levels.
The optional [Multiplayer page](../networking/matches.md) uses the same Back navigation.

## Restyle

Edit `menu/theme.ui` for shared colors, slider tracks, focus, readouts, badges and buttons.
The [widgets](styles.md#widgets) live beside it.

## Add a page

Save the following patch as `controls.json`. It adds a Controls panel and a button before Quit.
The two operations succeed or fail together.

```json
[
  {"node":"Pause","insert":{"name":"Controls","kind":"Box","style":"dim","children":[
    {"name":"controls_panel","kind":"panel","heading":"Controls","width":420,"children":[
      {"name":"controls_back","kind":"button","text":"BACK","back":true}]}]}},
  {"node":"pause","before":"pause_quit","insert":{
    "name":"pause_controls","kind":"button","text":"CONTROLS","set":{"$page":"Controls"}}}
]
```

```sh
mirai ui patch menu/shell.ui controls.json
mirai ui read menu/shell.ui --node Controls
mirai ui check
```

In an open editor, `mirai rpc ui.patch asset=menu/shell.ui patch=@controls.json` applies the same
edit as one undo step.

The template declares `"state": {"page": "PauseHome"}`. Its `Switcher` reads `"bind_value": "$page"`
and shows the direct child with that name. A button with `back`, Escape or gamepad Cancel restores
the previous value and focus. If a nested `Switcher` is on its first page, the nearest enclosing
`Switcher` with history handles Back or Cancel. With no history, the screen handles Cancel.
See [page history](expressions.md#page-history).

The Play button uses `"set":{"Shell.page":"Playing"}`. The editor checks that member against
`Shell_Page`. The game decides when to pause, restart a scene or exit.

## Add an option

Bind a row to a machine setting or a field of your own `@(storage,life="setting")` type.

```json
{"name": "settings_light", "kind": "select_row", "label": "Light", "options": "Low=7|High=15",
 "bind": "Graphics_Settings.light_samples"}
{"name": "settings_aa", "kind": "select_row", "label": "Anti-aliasing",
 "options": "Off=off|TAA=taa", "bind": "Graphics_Settings.antialiasing"}
{"name": "settings_vsync", "kind": "check_row", "label": "VSync",
 "bind": "Graphics_Settings.vsync"}
{"name":"music","kind":"slider_row","label":"Music","data":"Audio_Volumes.music"}
```

`Label=Value` names what the option writes: a number, the name of a member of an enum, or text for
a text field. Omit options on an enum to list its members automatically. Explicit enum
options use member names even when values are sparse. Numeric fields take indices by default.
A boolean takes `true` or `false`. A button or radio uses a JSON boolean for a boolean field,
a member name for an enum and a number for a numeric field.
A selector shows an omitted enum member by name but never offers it as a choice. A control
[updates its bound field](expressions.md#writing-game-data) and reports `Changed`.

Pass a normalized volume once as `data`. The slider writes `@` in steps of 0.01 and the
readout formats that field as `{@:%0}`. Reset Levels sets all five channels to 1.
Direct assignments apply during pause. Button signals run on simulation ticks. Paused clicks
do not queue scene actions for resume.

## Apply settings

From a frame step, `render.graphics_preset_apply(graphics,.Medium)` applies a preset.
Write individual fields of `Graphics_Settings` or `Display_Settings` for custom values.

Presets preserve `resolution`, `dynamic_resolution`, `fog`, `frame_limit`, `vsync`, `antialiasing`
and `show_fps`. Bind `Graphics_Preset.quality` to `"options":"Low|Medium|High|Ultra"`.
`render.graphics_quality_of(graphics^)` returns Custom for unmatched settings. Low keeps shadow
maps, the smallest probe budget and one light sample. Contact effects and diffusion are off.

`resolution` sets lines up to one pixel per point. Auto (0) uses `render_scale` (High 83 %).
Explicit lines or `render.RESOLUTION_NATIVE` override it. Status, captures, Play and profiles
show the override alongside the preset, such as `Medium (Native)` or `Medium (1080p)`.
`render.graphics_views(graphics^,app.renderer)` gives the `rendered`, `shown` and `scaler`.

## Persist

The machine settings a settings page binds are kept by themselves, and a first run starts at the
preset the engine gives the machine. Choices that are the game's own go in a
`@(storage,life="persist")` struct of plain data ([core](../core/saves.md)).

## Pause

A `Modal` screen with `pause=true` stops the clock while it shows and gives it back when it hides.
The template enables pause on the Shell entity. The main menu has its own Modal screen, so the
world runs behind it. A network session keeps running even when the pause screen opens.
`scene.request_restart(scenes)` loads the scene again, which is how Quit to Menu starts over;
`scene.request(scenes,path)` loads another.

## Mouse

The engine captures the mouse while the seat with it drives a body whose look the mouse turns and
no `Modal` screen is up; a game does not call the window for it. For a free cursor, in the order
to try:

- To interact with game UI while driving a body, show a `Modal` screen.
- For a [desktop screenshot](cursor.md#screenshots), press F1 before opening the selector.
- For good, a cursor game: leave the look without a mouse binding in `Input_Settings`, or let the
  seat drive nothing (`inp.release`, `inp.drive` to take the body back): no capture happens.
- A `Menu` or `Passive` screen leaves the mouse where it is.
- Its shape, an image of the game in place of the system's, or hiding it: [cursor](cursor.md).

## Troubleshooting

- Use `@(step="frame")` to handle actions while paused. Fixed ticks stop with the clock.
- `gui.switcher_page` means a visible Switcher has no child for the active name or index. Add the
  page or bind visibility so the switcher hides in that state.
- `gui.pause_modal` means the screen requests pause without Modal input. Set input to Modal.
- In a network game the template's Quit action leaves the game.
