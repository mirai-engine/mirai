# UI inspector

The editor-only plugin `ui_inspector` opens `.ui` files as documents with hierarchy, live preview
and inspector. Editor, CLI and RPC edit the same ordered JSON through `cook/author`.

## Document

- A change writes indented JSON with the same asset id, checked with the game's loader before one
  history step. An invalid edit says why and nothing is written.
- Picking a widget in **Add** adds its file to `use`. Names are unique; renaming follows navigation,
  ghost and widget parameter references.
- The preview lays out as the game does, at the reference resolution, with sample values from the
  game's types. A path that does not resolve shows the field's name.
- Localized text is edited in the language of the stage; translations live in
  [texts](../../mirai-assets/references/kinds.md#texts).

### Styles

Inline changes edit the node's `look`; the first one over a named style keeps it in `extends`.
Typing a token keeps the reference and picking a color replaces it on that node. Animations, state
rules, shared styles and widget declarations are edited in JSON or by API.

## Paths

The link button of a binding lists the paths compatible with the control. A list's child starts at
its element and widget data at `@`. Bindings are checked against the loaded game.

## API

`mirai rpc describe ui` and `texts` give the schemas.

- Agents write `.ui` without opening tabs, naming nodes by name or `#row`. A write validates the
  whole document and is one undo step; an invalid one changes nothing and gives the failing path.
- `ui.inspect summary=true` and `mirai ui read --summary` keep structure, widget inputs, style
  names, bindings and events, including under `node` or `--node`. The `filtered` result is
  read-only.
- `ui.write` matches nodes by name and kind, keeping instance overrides. An omitted node is deleted
  and an omitted field returns to its default. Omitting `nodes` updates only tokens, styles and
  animations (`null` removes one).
- `key: ""` makes a `.strings` key from `text` ([texts](../../../../docs/game/ui/texts.md)).
  Removing a `use` still referenced fails.
- `ui.capture` renders offscreen with forced `states`. Pages:
  [menus](../../../../docs/game/ui/menus-settings.md#add-a-page).

## Document bar

**Edit** selects, drags and edits text in place; **Try** gives the preview live input isolated from
the editor; **Play** replays the appear animations. The bar also switches background, prompt device,
language and resolution.

## Project Settings > UI

`UI_Settings` chooses the prompt pack ([prompts](../../mirai-imports/references/imports.md#prompts))
and textures per action, which win over the pack.

## Create

**Interface** (`UI_Screen`), **Panel** and **Billboard** (`World_Widget`) make entities bound to the
chosen `.ui`.

## Verification

- `mirai test cook/author --no-gpu` and `mirai test plugins/ui_inspector/editor --no-gpu`.
- Live, in a sandbox: open `interface/menu.ui`, `capture` with `ui=true`, Edit, Try and Play,
  `ui.capture`, and undo after a patch.
