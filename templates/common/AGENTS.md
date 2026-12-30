# How this game is made

This is a Mirai game project.

## Documentation

- The engine serves the documentation: the MCP tool `docs`, or `mirai docs` in a shell. It lists
  the topics and their sub-pages, each with what it holds.
- Read what the step at hand needs, with `section` for part of a topic (`mirai docs core prefabs`);
  do not sweep it in advance.
- Start from the code already here: it runs as it is and `README.md` says what each file is.
  Extend it instead of studying the engine.
- A scene (a prefab is one whose kind is Prefab, with one root) and a `.ui` are files of
  `assets/`, the source of the game: change them with
  `scene.write` (or `ui.write`) or in the editor, which write the file at once. What code
  generates (textures, sounds, meshes, tables of game data, scenes laid out by rules) comes from
  the content tool `tools/content`, built and run by `mirai content .`: `mirai docs assets
  content-tool`. No raw `odin` in the project, no scripts around `mirai rpc`, no text patches over
  assets.
- Engine sources are not the documentation. Do not read them to learn the API.

## Verify

- Write a scenario in `tests/scenarios/<name>.mirai` and run it in one call with
  `mirai play test . <name>`, instead of stepping and inspecting by hand.
- **Keep verification proportional.** For small targeted tweaks on an already-working game
  (hiding a mesh, tuning a number, changing text/color, fixing one isolated bug), run only
  `mirai check`, the 1–2 touched scenarios (`--no-gpu`, without `--rollback`) and, if visual,
  1 quick capture checked directly by yourself—never spawn an adversarial reviewer or re-run the
  full suite, `--rollback`, `mirai asset verify` or `play.record`. Never run Mirai engine tests
  when only game code changed. Reserve full suites, `--rollback`, `mirai asset verify` and full
  GPU/video QA for major milestones (first playable build, large gameplay/camera/render changes,
  or an explicit QA request).
- A route or a chase is a scenario with the drive step of `play.step` (it steers the player to a
  point), never a bot script around `mirai rpc`.
- Few turns: every turn pays for the whole context. Plan the change, make it in one edit, run
  `mirai rpc batch --file` for several calls, and verify once.
- While looking at state, read only what you need with `play.check` and `--select`.
- Give `capture` a `path`: it answers only where the image is.

## Commands

Run them from the project folder. Never talk to an editor without `--project`. On Windows, from
bash it is `mirai`; from PowerShell `mirai.cmd`; from Python `subprocess` the absolute path of
`mirai.cmd` at the engine root (a relative `./mirai.cmd` fails in `cmd`).

- `mirai rpc --project . <method> key=value... --select <fields>` calls a method; the first call
  opens a headless editor and `mirai session stop .` closes it.
- Select features in Project Settings. Dependencies and integrations follow automatically. Use
  `mirai rpc --project . project.get detail=true` only to diagnose activation.
- `mirai rpc --project . describe <method>` gives the params of a method; `component.list` with
  `name=<component>` the fields and defaults of a component.
- `mirai rpc --project . describe --search <words>` finds what does something: methods,
  components, presets, and the plugins that are off and would add it. `describe <plugin>` says
  what a plugin gives a scene, what turns it on, what it costs and its problems.
- `mirai play .` plays the game; `mirai play test .` plays every scenario.
- `mirai check` checks the types of the code of the project, from any folder inside it;
  `mirai check game` and `mirai test game` take a package relative to the folder you are in.
- `mirai build game .` builds the game fast; add `--release` for the build you ship.
- `mirai build editor .` builds the library of the editor.

## Project notes

Keep this section updated after meaningful work so future agents do not repeat investigations or
regressions. Record:
- **Current state:** working features, recent engine/plugin pins, and verified scenarios/tests.
- **Source quirks (do not "fix"):** verified quirks of the source game/engine or reference captures
  (e.g., an authentic asset scale, clip motion, or source-engine rendering bug that Mirai should
  not imitate).
- **Pitfalls & workflows:** re-import steps, companion tool repos/branches, and deliberate design
  decisions.
