---
name: mirai-ui
description: Create and modify Mirai interfaces with the `ui` package (layout, fonts, widgets, data
  trees, animations and world panels). Use when touching `ui/` or `assets/fonts/`, and when
  building editor or game interfaces.
---

# Mirai UI

## Map

- [Game UI design](../mirai-ui-design/SKILL.md) for HUD hierarchy, art direction and visual QA.
- Package contract: [units](references/ui.md#units),
  [context and frame](references/ui.md#context-and-frame),
  [ids and layout](references/ui.md#ids-and-layout), [text](references/ui.md#text),
  [draw list](references/ui.md#draw-list), [font](references/ui.md#font),
  [interaction](references/ui.md#interaction), [widgets](references/ui.md#widgets),
  [graph](references/ui.md#graph),
  [sheet](references/ui.md#sheet), [game interfaces](references/ui.md#game-interfaces),
  [data tree](references/ui.md#data-tree), [world panels](references/ui.md#world-panels),
  [known limits](references/ui.md#known-limits).
- Source files of `ui/`:
  - Frame/layout: `context.odin`, `layout.odin`, `element.odin`, `layout_tree.odin`, `text.odin`,
    `retain.odin`.
  - Drawing/fonts: `draw.odin`, `composition.odin`, `paint.odin`, `font.odin`, `font_kerning.odin`
    (`third_party/freetype`; `shaders/ui.frag.slang` uses atlas coverage as alpha).
  - Widgets/styles: `interact.odin`, `widgets.odin`, `text_edit.odin`, `number.odin`, `popup.odin`,
    `scroll.odin`, `color.odin`, `icons.odin`, `markdown.odin`, `style.odin`, `graph.odin`,
    `graph_layout.odin`; editor-only kit and theme loader live in `editor/kit`
    (`assets/editor/theme.ui`).
  - Game & data trees: `game.odin`, `anim.odin`, `world.odin`, `prompt.odin`, `game_source.odin`,
    `tree.odin`, `tree_widgets.odin`, `tree_bind.odin`, `tree_data.odin`, `component.odin`,
    `tree_link.odin`, `tree_names.odin`, `doc_load.odin` (resolution via `host/uitree`).
  - Authoring: `cook/author/ui_json.odin`, `ui_document.odin`, `ui_patch.odin`, `ui_follow.odin`.
- Related: [game GUI](../mirai-gameplay/references/libraries.md#gui),
  [host bridge](../mirai-core/references/host.md#bridge-with-ui),
  [`ui_inspector`](../mirai-plugins/references/ui-inspector.md#document),
  [`.ui` asset format](../mirai-assets/references/kinds.md#interface).

## Workflow

1. Read `references/ui.md` and the target file before editing.
2. A new widget is a procedure taking state by parameter: call `interact`, add a `Paint` via
   `paint_add`, declare `element_leaf` or `element_open`/`element_close`, and render it in
   `paint_draw`.
3. Run `mirai test ui --no-gpu`.
4. For editor look changes, use theme tokens (`ui.tone`, `ui.metric`) and style variants in
   `assets/editor/theme.ui` (`mirai ui write assets/editor/theme.ui <doc> --project demo`), verify
   with `uv run scripts/check_ui_style.py`, and run `mirai test editor/kit --no-gpu` (inspect with
   `-define:UI_DUMP_DIR=<dir>`; update `editor/kit/reference/*.png` with
   `-define:UI_UPDATE_REFERENCES=true` only after inspecting crops).
5. Update `references/ui.md` whenever a contract changes.

## Invariants

- **Explicit context, zero global state, zero per-frame allocations.** Everything lives in
  `ui.Context` (`Context_Desc` capacities + allocator). Overflow discards whole items into
  `Stats.dropped_*`; only setup/growth/load transactions allocate (`context_init`, `context_grow`,
  `context_set_density`, `font_*` between frames, `anim_library_init`, `tree_*_init`, `tree_load`).
- **Immediate layout, single text leaf, one float model.** Layout rebuilds on first element per
  frame (`ui/layout_test.odin` locks layout/draw order). Text flows solely through `text.odin`
  (widgets never wrap text or inspect last frame's width). Floating surfaces are placed by layout,
  never by widget code. `ui.Vertex` matches the renderer layout (`#assert` in `types.odin`) without
  importing `render` or `rhi`.
- **Safe under misuse & previous-frame hits.** Pointer hits test last frame's rects; ids must be
  unique per frame (`id_derive` for sub-elements). Excess nesting/clips or mismatched scopes never
  crash (`dropped_nesting`, `dropped_clips`, `layout_errors`). `disabled_begin`/`_end` cancels
  in-progress edits.
- **Typography & single-writer font.** Editable text is US-ASCII (no IME). Display text is UTF-8 in
  `FONT_RANGES` with GPOS kerning (no CJK shaping); sizes are em with `TEXT_LINE` line boxes. Only
  the font owner mutates faces/atlas, strictly between frames.
- **Unified controls & `.ui` style files.** `editor/kit` is engine-time; game binaries ship `ui`.
  Shared controls (`button`, `checkbox`, `slider`, `number_field`, `dropdown`) take a resolved
  `look` or fall back to the sheet (editor uses `assets/editor/theme.ui`; games have no sheet).
- **Static `.ui` expansion & bindings.** Tokens, `extends`, styles, widget `use`/`params`/`slot`
  (each widget is its own `.ui`) expand at load/link (`tree_settle`, `tree_link`) into flat arrays.
  `Custom` (`@(ui)`), `Draw` (`@(draw)`) and custom icons share `Paint_Kind.Draw` via
  `Context.draw_user`. Plugin read namespaces register via `host.UI_Bind_Provider`
  ([plugin values](../../../docs/game/ui/bars-images.md#plugin-values)); writes go through
  `Bind_Host.edit` (`tree_write.odin`).

## Verification

- Core UI (CPU): `mirai test ui --no-gpu`.
- Editor kit & theme: `mirai test editor/kit --no-gpu` (widgets, theme colors/metrics, reference
  snapshots), `mirai test editor shell_test.odin --no-gpu` (real shell layout), and
  `uv run scripts/check_ui_style.py`.
- Data trees, authoring & host: `mirai test cook/uitree --no-gpu` (`.ui` validation parity),
  `mirai test cook/author ui_document_test.odin ui_files_test.odin --no-gpu`,
  `mirai test engine/gui --no-gpu`, `mirai test host content_interface_test.odin --no-gpu`,
  `mirai test plugins/ui_inspector/editor --no-gpu`.
- GPU composition: `mirai test render ui_composition_test.odin`.
- Benchmarks (on request): `mirai test editor/kit --release -define:UI_BENCHMARK=true
  -define:ODIN_TEST_THREADS=1` (panel/transcript frame, atlas rebuild, text draw, on-demand font).
