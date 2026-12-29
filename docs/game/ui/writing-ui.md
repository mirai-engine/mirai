# Writing a .ui

A `.ui` is a UTF-8 JSON file with `"version": 1` and a required 32-digit hex `id`. Keep both when
editing by hand. For new assets, `ui.write`, `mirai ui write` and `asset.create` supply both.
`ui.inspect` and the visual editor use that same file. Node names are unique within a file. Add
`ui_inspector` to the `plugins` of `project.mirai` for the editor commands. New games include it.

## A working document

Save this as `screen.json` and write it. A new path creates the `.ui`.

```
mirai rpc --project . ui.write asset=ui/screen.ui document=@screen.json
```

```json
{
  "tokens": {"ink": "#3a1d4f", "cream": "#fff6e9", "round": 16},
  "styles": {
    "card": {"fill": "cream", "stroke": "ink", "border": 3, "radius": "round",
      "direction": "column", "gap": 10, "padding": 18},
    "title": {"size": 28, "color": "ink", "font": "semibold", "text_x": "center"},
    "start": {"extends": "title", "fill": "ink", "color": "cream", "radius": "round",
      "width": 200, "height": 48, "text_y": "center",
      "hover": {"fill": "#6b4a7a"},
      "focus": {"extends": "hover", "stroke": "cream", "border": 3}}
  },
  "animations": {"pulse": {"scale": [1, 1.2], "seconds": 0.6, "ease": "Quad_In_Out",
                           "loop": "Ping_Pong"}},
  "use": ["hud/stat.ui"],
  "nodes": [
    {"name": "root", "kind": "Box", "style": "card",
     "float": {"to": "Safe", "anchor": "Center", "pivot": "Center"},
     "children": [
       {"name": "start_game", "kind": "Button", "style": "start", "text": "Start",
        "events": {"shown": "pulse"}},
       {"name": "hits", "kind": "stat", "label": "Hits", "amount": "{Status.hits}"}
     ]}
  ]
}
```

`stat` is a widget, a `.ui` of its own, written first as `stat.json` and named by its file:

```json
{"styles": {"title": {"size": 18, "color": "#3a1d4f"}},
 "params": {"label": "name.text", "amount": "amount.text"},
 "nodes": [{"name": "stat", "kind": "Box", "gap": 6, "children": [
   {"name": "name", "kind": "Text", "style": "title"},
   {"name": "amount", "kind": "Text", "style": "title"}]}]}
```

```
mirai rpc --project . ui.write asset=hud/stat.ui document=@stat.json
```

A document only sees its own `styles` and those of what it lists in `use`.

- Inspect structure, bindings and actions with `mirai ui read ui/screen.ui --summary` or
  `ui.inspect summary=true`. The summary is read-only. Use `ui.patch` to edit nodes by name.
- Read it back with `mirai rpc --project . ui.inspect asset=ui/screen.ui --select document`, change
  what you want and write it again. `ui.check` says what does not resolve.
- A node is `{name, kind, text, style, children}` plus what it sets by the name of its keys. `kind`
  is a `ui.Node_Kind` (`Box`, `Text`, `Button`, [`Draw`](hud-panels.md#custom-drawing)...) or the
  file of a widget it uses: [styles.md](styles.md#widgets).
- Keys of a node: `width`, `height` (`"grow"`, `"fit"`, `"50%"` or a number for fixed),
  `direction`, `gap`, `padding` (a number, `[x, y]` or four numbers), `align_x`, `align_y`,
  `float`, `bind_value`, `bind_visible`, `bind_disabled`, `bind_items`, `bind_key`,
  `image` (`{"texture": "hud/badge.tex"}`), `events`, `flags` and the other fields of
  `ui.Tree_Node`. A style holds the common ones; a node only what differs: [styles.md](styles.md).
- Paths in `bind_*` are the data of the game: [hud-panels.md](hud-panels.md#hud). `events` by
  trigger names the animation that plays: `shown`, `hidden` or `clicked`.
- A `Text` with a `fill`, `radius` or `stroke` in its style draws them behind the text, with its
  `padding` around the text: a pill needs no parent `Box`.
- The first control of a page takes the focus when it shows; a node that must have it instead has
  `"flags": ["Focus_First"]`.

Changing a single piece: `ui.write` with `node=<name>` declares that node and what it holds, and
nothing else of the file changes; a document with only `styles` or `animations` changes those it
names. Use `mirai ui write` or `mirai ui patch` to edit bindings before building the game.
Run `mirai build editor .` and `mirai ui check` to validate them. The editor checks bindings
against the loaded game. A path starting with `@` belongs to a widget and is checked where it
is used. `ui.paths` lists choices for a binding and `ui.capture` draws one interface alone.

## Migrating an older menu

After building the project, run `mirai ui check --project .`. For numeric enum choices,
options or comparisons, look up the member in the original game declaration. Replace the
number with the name in the asset and check again. Ordinals can change when pages move
into the menu. A slider or number needs an integer or float, a checkbox needs a bool,
and an editable field needs a writable byte buffer with room for the terminator.

## Without an editor

Use [the CLI and patch examples](../assets/text-sources.md#small-edits) to read a subtree,
look up a type, search for references and edit named nodes in a `.ui` source.

## Controls

A `Button` reports `Clicked`. It can hold an icon, multiple lines or a floating badge. For a tab,
use `"set": {"$page": "Audio"}` and `"bind_selected": "$page == 'Audio'"`. Bind the `Switcher`
to `$page`. See [expressions](expressions.md).

`Checkbox`, `Slider`, `Selector`, `Dropdown`, `Radio`, `Number` and `Field` use `bind_value` and
report `Changed`. A `Field` also reports `Submitted`. A `Radio` writes its scalar `value` and shows
a mark while it matches, for example `{"kind":"Radio","bind_value":"Options.mode","value":"Auto"}`.
A `Selector` takes options separated by `|` in `text`. See
[options](menus-settings.md#add-an-option) and [events](../ui.md#events).

See [fields, vector images and standard widgets](controls.md) for selectable text, split panes,
color pickers and the reusable controls in the `ui_controls` plugin.

A node with `key` shows that key of the texts of the game in the language of the player, and its
`text` sets what the key says; `"key": ""` makes the key from the text: [texts.md](texts.md).

## Pitfalls that fail silently

- A `.ui` that does not load shows nothing: `engine.diagnostics` has `gui.asset`.
- Controls need distinct `name`s: events carry only its hash. A name the screen's `.ui` lacks is
  a problem `gui.names` the first frame a step asks for it.
