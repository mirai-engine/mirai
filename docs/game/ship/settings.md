# Settings: graphics, window, display

A **setting** is a storage of an engine library, a plugin or your game that the editor, the API
and files can set by name. A **machine setting** is a preference of whoever uses the machine and
not a design choice: graphics quality (`Graphics_Settings`), the window as the player chose it
(`Display_Settings`), the volume of each bus (`Audio_Volumes`), the sound output (`Audio_Output`),
the language and scale of interfaces (`UI_Preferences`).

## Where a value comes from

From the bottom: the default in code (graphics start at what suits the GPU); the engine file of
this machine (machine settings only, shared by every project); `settings.mirai` of the project
(any setting); in a shipped or played game, the player's options file (machine settings only). Only
a person changes the engine file and the player's options: a headless editor (every agent session)
or a game that `--frames`, `--input` or `--capture` drive keeps its changes until it ends. The
top layer that sets a field wins. A file stores only what differs from the layers below. The
machine and player files start with `"version"`: one of another version is left unread and the next
save writes it anew, with no migration. The player's options and rebinds live in the project's user
data folder (`project.user_folder`).

```json
{
  "Graphics_Settings": {"frame_limit": 0, "vsync": false, "show_fps": true},
  "Display_Settings": {"mode": "Windowed", "width": 1280, "height": 720},
  "Spawn_Settings": {"prefab": "6d6972616967616d706c617965720001"}
}
```

One section per setting, named by its type; enums by name. `Input_Settings` holds the bindings
the project or the player changed, an entry per action by its name
([actions](../character/actions-seats.md#declare)).
VSync and a frame limit exclude each other: `vsync`, on by default, sets `frame_limit` to 0, and a
limit above 0 turns `vsync` off. A file that limits the frames sets both, `"vsync": false` and
`"frame_limit": 60`: with VSync on, its limit reads as 0.
`mirai build game` writes next to the executable one `settings.mirai` that merges the machine
sections of the engine file with the project's: the shipped game reads no engine file.

## Edit them

- In an editor session: `settings.get` shows the effective values and what each file sets
  (`mirai rpc --project . describe settings.get` gives its shape).
  `settings.set {"layer":"project","settings":{"Graphics_Settings":{"vsync":true}}}` writes the
  project's file; `"layer":"engine"` takes machine sections only and writes this machine's file.
  A field the project overrides does not change under `engine`.
- Your own `@(storage,life="setting")` struct is a project setting: its type name is the section.

## The window

`project.mirai` says how the game opens:

```json
"window": {"title": "My game", "mode": "Windowed", "width": 1280, "height": 720}
```

`mode` is `Maximized`, `Fullscreen` or `Windowed` (width and height apply only to `Windowed`);
`icon` (a PNG), `identifier` (reverse domain name) and `version` are beside it. `Display_Settings`
is the player's override: `mode` `Project` (as `project.mirai` says), `Windowed`, `Maximized` or
`Fullscreen`; `width` and `height` in points, 0 for the project's; `display`, the monitor, 1 for
the first one the system lists and 0 for where the system opens it. A `display` the machine does
not have is the problem `render.display`. `--window x,y,w,h` of the player places a window for a
test ([player.md](player.md)).

## An options menu in the game

A settings screen is data: its `.ui` selectors and checkboxes bind the fields of these storages
([options](../ui/menus-settings.md#add-an-option)) and the engine keeps them. Quality, resolution
and writing them from code: [apply settings](../ui/menus-settings.md#apply-settings). Volume is a
field of `Audio_Volumes` ([audio](../audio.md)); language and interface scale are
`gui.UI_Preferences`.

## Pitfalls that fail silently

- A section named for a type that no active plugin declares is kept and ignored; a misspelled field
  is skipped when read and an error through `settings.set`.
- `settings.set` with `"layer":"engine"` changes every project on this machine.
- A fixed `Graphics_Settings` in `settings.mirai` of the project hides the machine's default for
  the GPU; the player's own options still override it. Leave quality to the player.
- A choice may not be what runs: `graphics.status` says what does and why (`ray_tracing_active`
  with `ray_tracing_note`, `scaler` with `antialiasing_note`, `generated` with
  `frame_generation_note`), as the Graphics popup does under each row. `ray_tracing` is `Auto`,
  `Software` (Vulkan) or `Hardware`; frame generation needs a frame limit or a VSync refresh
  of 120 or more, or neither, and 60 frames a second of the game's own.
- A settings file names no preset: `Graphics_Settings` holds the fields of one, which
  `graphics_preset` of `settings.set` or `render.graphics_preset_apply` write.
