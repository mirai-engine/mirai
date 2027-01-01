---
name: mirai-porting
description: Port, remaster or remake existing games in Mirai (not for original new games; use
  mirai-gameplay and mirai-playtesting for those). Use when extracting source assets and logic,
  modernizing legacy source-engine patterns onto native Mirai systems, improving port
  visuals/lighting/performance, approximating baked or missing source data, triaging engine limits,
  or verifying port completeness before handing a build to the user.
---

# Porting and remastering games in Mirai

## Map

- [Playtesting and visual QA](../mirai-playtesting/SKILL.md) and
  [video references](../mirai-reference-video/SKILL.md).
- [Asset stylization](../mirai-asset-stylization/SKILL.md) for grounded stylized PBR conversions.
- [Importing art](../mirai-imports/SKILL.md), [UI design](../mirai-ui-design/SKILL.md),
  [gameplay](../mirai-gameplay/SKILL.md) and [Kai VCS](../mirai-kai/SKILL.md).
- [Profiling](../mirai-agent-api/references/methods.md#profiling) and
  [captures](../mirai-agent-api/references/api.md#mirai-capture).

## Workflow

1. **Define the scope and fidelity contract.**
   - State upfront whether the task is a **faithful port**, **remaster**, or **selective remake**
     (such as upgrading shared assets, UI or vehicles from a sequel while keeping the original
     identity).
   - Separate **fidelity bugs** (wrong cameras, broken materials, missing mechanics or wrong
     per-map post-process vs the original) from **optional remaster/remake upgrades**.
   - Record approved visual or UX deviations concisely so
     [mirai-playtesting](../mirai-playtesting/SKILL.md) Mode 2 visual QA does not flag intentional
     upgrades as regressions.

2. **Extract ground truth before designing or tuning.**
   - Start from latest Mirai `main`. Inspect original source code, headers, serialized assets,
     decompiled scripts and real gameplay footage
     ([mirai-reference-video](../mirai-reference-video/SKILL.md)) before tuning anything by eye.
   - Pass extracted references and source files directly to implementing agents—never replace
     ground-truth extracts with rewritten summaries.
   - **No clean-room substitutions.** If source archives, AssetBundles, Paks or game binaries
     contain the data or logic, never substitute hand-authored `.ui`, `.particle` or `.slang`
     files, invented geometry or guessed gameplay, physics or AI constants. If an extractor or
     importer (`UE5Parse`, `mirai-unreal`, `mirai-unity`, `lbp2`, `bo3`) lacks a format or
     module or drops data even with a warning, stop. Extend it and add a focal test proving the
     missing data survives import before resuming.
   - **Decompile binary logic with `zword`.** For gameplay, animation, UI or shader formulas in
     unprotected native or managed binaries, inspect and decompile the exact functions with the
     `zword` CLI or MCP. Cite each symbol or address in code comments. This includes .NET CIL
     (`Assembly-CSharp.dll`), Win64 PE (`*-Win64-Shipping.exe`, `BlackOps3.exe`) and PS3 Cell ELF
     (`EBOOT.ELF`). If anti-tamper protection such as EAC prevents decompilation, recover 100% of
     Pak assets, including shaders, VFX, UMG and tables, first. Derive each hidden C++ driver
     constant mathematically from extracted shader and data equations and verify it against
     frame-by-frame reference traces. Block the affected work if the evidence is insufficient.

3. **Modernize architecture; never carry legacy bloat.**
   - Preserve the intended player experience while implementing on Mirai's native systems instead of
     copying obsolete source-engine workarounds (for example, drop fragile legacy hacks when a
     cleaner native model covers the gameplay).
   - For non-trivial engine or architecture decisions, compare current industry solutions (reading
     actual UE5/UE6, Bevy, Lightyear or Photon Fusion designs where relevant) and pick the simplest
     modern solution that fits Mirai's data-oriented design—never copy another engine's bloat.
   - Keep small game-specific mechanics in `game/`; extract a plugin only when multiple games
     demonstrate reuse. Favor automatic engine-level optimizations over manual per-asset work.

4. **Improve where Mirai wins; approximate honestly where 100% is impossible.**
   - Do not merely clone limitations of the source era: use Mirai's modern rendering, GI/RT bounce,
     automatic batching/culling and upgraded sequel assets where they genuinely improve the game
     while preserving its artistic identity, atmosphere and per-map lighting/post-process.
   - Keep **Khronos PBR Neutral** as the default display transform; keep filmic alternatives opt-in
     and off by default.
   - Only after step 2, approximate genuinely missing data. Match baked lighting to footage
     using native Mirai lighting, GI and exposure. Mark extracted, inferred and approximated
     values in code and docs.

5. **Deterministic import and asset hygiene.**
   - Drive imports with deterministic manifests specifying coordinate conventions (`--front`),
     scale, UV orientation, color space (guard against double gamma), material slots and asset
     identity (never rely on GUID alone when sequel upgrades exist).
   - **Require a content usage guard.** Every port's `mirai content` pipeline must trace each
     extracted curve, notify span, socket, widget, shader, audio clip and table under `source/`
     or `.mirai/cooked/` to a consuming project asset or record. Fail the build with the path
     and ID of every orphan. Test by removing the last reference to an extract.
   - **Never version original extracted game assets in Kai or Git**—version only native Mirai
     assets consumed by the project. Never delete repositories or history without explicit user
     confirmation.

6. **Engine-vs-port triage (raise root causes, avoid silent workarounds).**
   - Before declaring a missing feature, writing boilerplate/workarounds or adding a
     `LIMITES-MOTOR.md` entry, verify against `mirai docs` or engine source and cite `file:line`.
   - Classify each issue as: *already supported*, *confirmed engine bug*, *unexposed parameter*,
     *genuine engine gap*, or *legacy source pattern*.
   - Log separate fields for **symptom**, **minimal repro**, **suspected cause**, **confirmed
     cause** and **owning layer**. Revalidate `LIMITES-MOTOR.md` when Mirai `main` updates.
   - Land confirmed engine fixes and CLI/DX improvements on Mirai `main` first, then update active
     ports to `latest main`.

7. **Honest completeness, performance and handoff.**
   - Track scope with a **completeness matrix** distinguishing *extracted*, *imported*,
     *instantiated*, *interactive*, *behaviorally verified* and *visually verified* across
     campaign, cinematics, logic, AI/NPCs, UI, audio, saves and multiplayer. Never call a vertical
     slice or translated-only content "100% complete".
   - Target **>=60 FPS** in live gameplay (`Medium`, validation-clean). When below target, capture
     real GPU/CPU profiles and compare against the engine demo to isolate scene cost vs renderer
     defects; never cut visible quality without stating what is lost.
   - Verify live gameplay states (day/night, active tools, collisions, HUD readability, rollback)
     and gate visuals and feel once at handoff with
     [mirai-playtesting](../mirai-playtesting/SKILL.md).
   - Provide matched before/after plates (same camera, FOV and aspect ratio), exact launch
     commands and target machine, stop all editor sessions, and never run `kai publish` unless
     asked. If a worker accumulates heavy context and starts repeating mistakes, commit and hand off
     to a fresh worker.

## Invariants

- Never hide an engine bug or missing importer feature behind silent game-side hacks.
- Never apply global exposure or post-process overrides that overwrite per-map source intent.
- Never commit original extracted source game data alongside native Mirai assets.
- Never equate passing CPU/rollback tests or extracted asset counts with playable or visual parity.

## Verification

- While iterating, run only the touched scenarios (`--no-gpu`, no `--rollback`) and changed checks.
- Once at handoff, run project checks (`mirai check`, `mirai scene check`, `mirai ui check`,
  `mirai asset verify`), CPU tests, rollback scenarios (`mirai play test <project> --rollback`),
  live `play.audit` at `Medium` with FPS profiling, and
  independent [mirai-playtesting](../mirai-playtesting/SKILL.md) review of both Mode 2 stills
  and Mode 3 feel recordings. Include a feature-by-feature completeness matrix at handoff.
  Escalate unresolved findings verbatim after two fix rounds with the same reviewer.
