---
name: mirai-playtesting
description: "Live gameplay playtesting, game-feel recording and adversarial visual QA in Mirai.
  Three modes: Mode 1 fast CPU playtest (play.qa monitors over overlapping mouse_delta inputs),
  Mode 2 visual stills and reference QA (settled captures, provenance, zoomed crops, 1:1 reference
  comparison and BLOCKER/MAJOR/MINOR rubric) and Mode 3 feel recording (play.record 5-15s MP4 +
  audio + scripts/playtest_video.py contact sheet). Reviewed by Astra 6.3 at low/medium effort
  (never persistent) or Gemini. Use before handing any playable build, port, look-dev, shader,
  asset stylization or gameplay/camera/combat/VFX/audio change to the user."
---

# Mirai playtesting and visual QA

Never certify a playable game on CPU unit tests, idle audits or isolated still frames alone.
Mirai unifies playtesting and visual QA into **three explicit modes** under one reviewer policy:

| Mode | Purpose | GPU / Media | When to run |
| --- | --- | --- | --- |
| **Mode 1 — Fast playtest** | Controls, camera authority, rig continuity (`Camera_Frozen`, `Camera_Detached`, `Bone_Snap`, `Rig_Frozen`, `Stuck`, `Fell`, `Non_Finite`, `Problem`) | Headless CPU (`--no-gpu`), no video | During iteration and small targeted fixes on touched loops only |
| **Mode 2 — Visual stills** | Settled lighting, GI, shaders, materials, asset stylization, UI and 1:1 port reference parity | Sandbox GPU (`Medium`), settled PNGs + crops | Major look-dev, render/import/stylization passes or ports (no video needed) |
| **Mode 3 — Feel recording** | Continuous motion, camera smoothness, combat timing, VFX in motion, HUD and audio sync | Sandbox GPU (`Medium`), 5–15s `play.record` + `scripts/playtest_video.py` | Major milestones (first playable build, large camera/combat/locomotion/VFX/audio overhaul, or explicit QA request) |

> **Small targeted tweaks are sanity checks only.** For isolated edits on an already-verified
> game (hiding a mesh/hands, adjusting a parameter, tweaking UI text, fixing one small bug), run
> only `mirai check`, the 1–2 touched scenarios (`--no-gpu`, no `--rollback`) and at most 1 quick
> capture. Skip full suites, rollback, asset verification and recording for this check.
> It cannot yield a visual, feel or QA `PASS`. Explicit QA requests still require review.

## Map

- Continuous QA monitors: `plugins/playtest/editor/qa.odin`
- Live observation (with real `camera` pose): `plugins/playtest/editor/observe.odin`
- Segmented recording with HUD + QA hooks: `editor/api_play_record.odin`, `host/record.odin`
- Video/overlay/sheet/motion assembler: `scripts/playtest_video.py`
- Capture, image crops & video frames:
  [capture](../mirai-agent-api/references/api.md#mirai-capture),
  [image tools](../mirai-agent-api/references/image.md#comparing-images-mirai-image),
  [video references](../mirai-reference-video/SKILL.md) and
  [frame tool](../../../scripts/video_frames.py)

## Mode 1 — Fast playtest ("solo probar")

Use during iteration to verify controls, camera authority, movement chains and rig continuity in
seconds without recording video or re-running untouched suites.

1. Run only the 1–2 touched scenarios first (`mirai play test <project> <name> --no-gpu`, without
   `--rollback`). Do not re-run untouched scenarios, untouched assets or engine tests when only
   game code changed.
2. For live checks, start sandbox Play (`mirai session start --sandbox <project>`, `play.start`,
   `play.audit`) and arm `play.qa.start` **before** sending inputs. Default limits enable
   `camera_look`, `camera_distance`, `animation`, `falls`, `non_finite`, `problems` and
   `stuck_seconds: 3`. Tighten third-person bounds explicitly, e.g.
   `{"camera_max_distance": 7.5, "camera_min_distance": 0.35}`.
3. Drive real **overlapping** inputs via `play.step` / `play.observe` `segments` — never WASD
   alone: continuous `mouse_delta` turns during idle, walk, sprint, slide, attacks, dash,
   equip/unequip and UI interaction. Verify `camera.yaw`, `camera.pitch` and `camera.distance`
   (not only `player.facing`).
4. Call `play.qa.report`. Any `Camera_Frozen`, `Camera_Detached`, `Bone_Snap`, `Problem` or
   `Non_Finite` violation is a **FAIL**. Write a repro (`repro: true`) for reproducible bugs.

## Mode 2 — Visual stills and reference QA

Use for look-dev, shaders, lighting, materials, asset stylization, UI and ports when checking
still visual quality or 1:1 reference parity.

0. **Provenance pre-check (`UNVERIFIED` gate).** Require `settling=false`, `textures_pending=0`,
   zero Vulkan/Metal validation errors and (on Round 2+) matched **shot identity** (same scene,
   camera pose, FOV, location, time of day and gameplay state). Missing metadata, unsettled frames
   or drifted cameras are `UNVERIFIED` and block `PASS`. Never use `ENGINE-LIMIT` to waive
   `settling=false`. Verify matched cameras and aspect ratios on any comparison plates.
1. **Pass 1 — Blind defect scan with crops (before viewing references).** Inspect each full
   capture at high resolution, then crop 2–3 high-risk regions into `.mirai/tmp/visual_qa/` with
   `mirai image crop` (hands/tools, seams/horizons, focal props, HUD). List broken, unshaded,
   floating or stray meshes, clipping, unreadable lighting or HUD defects.
2. **Pass 2 — State-matched 1:1 comparison when references exist.** Prefer cached 1080p reference
   frames on disk; call [video_frames.py](../../../scripts/video_frames.py) only when a core view
   has no reference yet (stop retrying on HTTP 403/sign-in). Match gameplay state and respect any
   approved-deviations contract. Separate observed symptoms from inferred causes, split into:
   - **A. Broken or extraneous** (present in Mirai, absent or broken vs reference).
   - **B. Missing or degraded** (present in reference, absent or visibly worse in Mirai).
3. **Severity rubric.** Tag every finding with screen region (`bottom-center`, `left-foreground`)
   and one severity:
   - `BLOCKER`: broken/unplayable frame, missing/floating mesh, severe clipping, crushed/washed
     scene, broken HUD, distorted plate or GPU validation/texture error.
   - `MAJOR`: clear divergence noticed immediately in play (wrong lighting/atmosphere, missing
     core landmark, wrong scale/pose, broken shader).
   - `MINOR` (non-blocking): fine polish or subtle framing/density deltas.
   - `ENGINE-LIMIT` (non-blocking for a port): verified Mirai limit logged in `LIMITES-MOTOR.md`
     with `file:line` (never to excuse unsettled captures).
   - `UNVERIFIED` (blocking): missing provenance, `settling=true`, pending textures or drifted
     shot identity.
   Emit `PASS` only with zero `BLOCKER`, zero `MAJOR` and zero `UNVERIFIED` findings, and list
   explicit coverage limits.

## Mode 3 — Feel recording ("grabar para el feel")

Run **once at close** before handing a playable build to the user or after changing camera,
combat, locomotion, animations, VFX or audio.

1. In sandbox Play at `Medium`, arm `play.qa.start` first so monitors run **during** recording.
2. Call `play.record` with `ui: true`, `audio: true`, `fps: 30`, `width: 1280`, `height: 720`
   and explicit `segments` covering **5–15 seconds** of continuous gameplay (movement +
   simultaneous `mouse_delta` turns + core mechanics + VFX + audio). Use short focused clips,
   not 50-second monoliths.
3. Assemble the review bundle:
   `uv run scripts/playtest_video.py <recording-folder> --tiles 25 --max-cam-dist 7.5`
   This produces `review.mp4` (H.264 + AAC + input/camera HUD strip), `contact_dense.png`
   (25-tile contact sheet) and `motion_summary.json` (motion peaks, visual freezes, overexposure
   spikes, camera violations and WAV RMS/peak/silence metrics).
4. Call `play.qa.report` and `engine.diagnostics` to confirm zero QA violations and zero
   validation errors.

## Reviewer policy (shared by Mode 2 and Mode 3)

- **Round 1:** always spawn a fresh, independent reviewer subagent for Mode 2 or Mode 3.
  Only that reviewer may issue `PASS`. Authors never judge their edits, regardless of model.
  Use Astra 6.3 (`gpt-6.3-astra`, `low` or `medium` only) or Gemini.
- **Every round:** share only final captures with provenance, `review.mp4`, `motion_summary.json`,
  `play.qa.report`, references, `LIMITES-MOTOR.md` and any approved-deviations contract.
  Never share author changelogs, source diffs or implementation history.
- **Mode 3:** both Astra and Gemini must watch the actual `review.mp4` and listen to its audio.
  Compare matching actions 1:1 against reference videos or frames whenever available.
  Thumbnails in `contact_dense.png` and peak frames cannot establish pacing or sync.
  If video or audio cannot be inspected, report `UNVERIFIED`.
- **Zero violations in `play.qa.report` never mean visual or feel `PASS`.** Telemetry checks
  invariants such as camera bounds, bone continuity, falls and NaNs. It cannot judge visual
  fidelity, animation pacing or VFX quality.
- **Round 2+ (frozen scope, terminal 2-fix cap):** return evidence to the **same independent
  reviewer thread**
  (`t3_thread_send`), never spawn a fresh reviewer per round. Verify prior
  `BLOCKER`/`MAJOR`/`UNVERIFIED` items at the same shot identity plus direct regressions (full
  frame sweep when global lighting/exposure/shaders changed). Never upgrade `MINOR` to `MAJOR`.
  After **2 fix rounds** without `PASS`, stop and escalate the exact remaining findings unsoftened
  to the user.
- **No duplicate ceremonies:** run Mode 2 and Mode 3 only as needed for the change; do not run two
  redundant full QA cycles back-to-back on an unchanged build.

## Invariants

- **Missing evidence is `UNVERIFIED`, never `PASS`.** Silent audio (`silent_pct >= 98%`) during an
  action sequence, skipped `mouse_delta` inputs or unsettled captures fail or block `PASS`.
- **Never game captures:** do not move cameras away from defects or add per-shot fake lights to
  hide issues; fix root causes or log `ENGINE-LIMIT`.
- **Never soften an escalated `FAIL`** in a parent summary; report exact severity counts verbatim.
- **No blind Haiku-only playtesting:** do not use a text-only or low-tier model to certify feel or
  visuals.
- **Stop your session and clean temp files:** always `play.stop` and `mirai session stop <project>`
  when done; keep crops and recordings under git-ignored `.mirai/tmp/` or `bin/`.
- **Verify real-time pacing separately** when checking frame drops; fixed-rate `play.record`
  masks wall-clock stutter.
