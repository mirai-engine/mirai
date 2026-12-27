---
name: mirai-projects
description: Mirai manifests, settings, project layout, generated world, builds, shipped game,
  cooking, caches, locks, GPU and measurement turns, worktrees, tests, CI, installed engine and
  `mirai` commands. Use when something does not compile, build or ship, or when packaging.
---

# Mirai projects and build

## Map

- Project layout, scratch cleanup, manifests and settings:
  [layout](references/projects.md#layout), [scratch](references/projects.md#scratch),
  [manifests](references/projects.md#manifests),
  [settings](references/projects.md#project-settings).
- Plugin discovery, package splits, engine binaries, plugin libraries and installed engine:
  [package](references/projects.md#the-project-package),
  [packages](references/projects.md#which-packages-go-in),
  [engine binaries](references/projects.md#engine-binaries),
  [plugin libraries](references/projects.md#plugin-libraries),
  [installed engine](references/projects.md#installed-engine).
- `cook/build` targets, flags, jobs, outputs, fingerprint and shaders:
  [targets](references/build.md#targets), [flags](references/build.md#flags-and-environment),
  [jobs](references/build.md#jobs), [outputs](references/build.md#outputs),
  [fingerprint](references/build.md#fingerprint),
  [project shaders](references/build.md#project-shaders).
- Shipping, cooking and engine-time exclusion: [shipped game](references/build.md#shipped-game),
  [dedicated server](references/build.md#dedicated-server),
  [cooking](references/build.md#asset-cooking),
  [exclusion](references/build.md#exclusion-guarantee).
- Worktrees, locks, GPU/measurement turns and Vulkan layers:
  [dependencies and worktrees](references/build.md#dependencies-and-worktrees),
  [turns](references/build.md#turns-between-processes),
  [layers](references/build.md#implicit-vulkan-layers).
- CLI, CI checks, launcher and external scripts:
  [commands](references/projects.md#commands),
  [common commands](references/projects.md#common-commands),
  [checks and tests](references/projects.md#checks-and-tests),
  [tool and machine](references/projects.md#tool-and-machine),
  [external scripts](references/projects.md#external-scripts).
- Related: [Kai VCS](../mirai-kai/SKILL.md),
  [video references](../mirai-reference-video/SKILL.md),
  [sessions/rpc/capture](../mirai-agent-api/references/api.md#sessions),
  [images](../mirai-agent-api/references/image.md#comparing-images-mirai-image),
  [templates](../mirai-gameplay/references/demo.md#templates), [core](../mirai-core/SKILL.md),
  [gameplay](../mirai-gameplay/SKILL.md), [plugins](../mirai-plugins/SKILL.md).

## Workflow

### Create and build a project

1. `mirai new` with a template; arrange code/manifests per [layout](references/projects.md#layout)
   and activate plugins per [plugins](../mirai-plugins/SKILL.md).
2. `mirai generate` to diagnose attributes; `mirai edit` or `mirai play` to build and run.
3. `mirai build game` (use `--verbose` to list excluded unreached assets; `--release` only on
   request). Literal paths, format-path prefixes before `%`, and `base.Asset_Id{a,b}` are automatic
   cook roots; list dynamic paths in `cook.mirai`.

### Measure

- Timing commands (`bench`, `render check`, `bench flight`, benchmark `mirai test`,
  `profile.capture`) acquire the measurement turn automatically; wrap external measurement tools
  with `mirai measure --`.

### Change `project` or `cook/build`

1. New manifest fields need defaults in `manifest_default` and validation in `manifest_validate` /
   `plugin_validate`.
2. New engine packages go in `ENGINE_PACKAGES` (`cook/build/engine.odin`) in the lowest layer
   containing their imports (after dependencies), and in `engine_time_packages` if engine-time.
3. Bump `DECLARE_VERSION` when `declare` output changes; keep `projects.md` and `build.md` in sync.

## Invariants

- **Strict package boundaries.** `project` imports only `std/*`. `tools/mirai` and everything it
  imports (including `*_test.odin`) never reach `render`, `host`, `platform`, `editor` or
  `engine/*` — shared structs live in `render/abi`, because the tool generates
  `render/shaders_gen.odin` and test worlds before those exist.
- **Engine-time exclusion.** Checked against compiler `-export-dependencies:json`, not just
  generated files (`engine_time_packages`). Libraries never compile `*_test.odin`; shared test
  helpers belong in public engine API.
- **Library & declaration contract.** Generic, `inline`, `deferred_*` and `any`-taking procs compile
  in callers (`decl/`), never exported across library type tables. Private procs export only when
  referenced by package declarations. Engine and project libraries share `engine_flags`, and
  engine-read `#config` defines isolate binaries in `<mode>-<hash>/`.
- **Single build & atomic publish.** Project `game/`, `editor/` and plugins compile into their own
  libraries (the project library holds only the generated world). Compiles write to `.mirai/build/`
  and atomically rename on success. `Shaders_Job` is the sole writer of
  `project.shader_generation(root)`; `host` reads via `project.shader_generation_find`.
- **Locks & turns.** Check `mirai locks` before GPU work; acquire GPU turns before `measure.lock`.
- **Canonical paths, manifests & errors.** Stored/generated paths use `/`. Manifests are flat
  schema-validated structs (unknown fields error); user-facing text comes solely from
  `project.error_text`.
- **Single test runner.** `cook/build/tests.odin` builds and runs all test executables with cwd =
  engine root and content-fingerprinted currency.
- **Installed engine (`engine.mirai`).** Ships binaries, `decl/` and non-test sources; never
  rebuilds the engine or CLI (`PACKAGE_TRACKED` / `PACKAGE_GENERATED` in
  `tools/mirai/package.odin`).

## Verification

- Batch the affected packages as in [checks and tests](references/projects.md#checks-and-tests).
  For CLI and build changes, run `mirai check cook/build tools/mirai` and
  `mirai test --no-gpu cook/build tools/mirai`. Include `project`, `cook/workspace` and
  `std/subprocess` when affected.
- End-to-end build smoke: `mirai build editor <project>`, `mirai build game <project> --out <dir>`
  (second run reports "unchanged"), and player `--no-gpu --frames 3`.
- Cache & defines: verify second `mirai build engine` is "unchanged" without waiting, body-only
  edits rebuild only their library, and `mirai doctor` resolves shared `.deps` from a worktree.
- Installed engine (when packaging changes): `mirai package engine --out <short-dir>`, unpack
  elsewhere, run `bin/mirai new` + `build editor` (no plugin rebuilds) + `edit`; lint workflow YAML
  with `actionlint`.
- Live GPU turns (when changing locks): start two sessions, confirm the second waits naming the
  first (`mirai locks`) and acquires the turn on close.
