---
name: mirai-playtesting
description: "Live gameplay playtesting and game-feel QA in Mirai. Two modes: Mode 1 fast
  deterministic playtest (play.qa continuous camera-look, camera-detachment, bone-snap and
  frozen-rig monitors over active mouse_delta and combat/movement chains) and Mode 2 recorded feel
  QA (play.record with segments, ui true and scripts/playtest_video.py MP4/audio/overlay plus
  dense contact sheet reviewed by Astra 6.3 or Gemini). Use before handing any playable build or
  combat/camera/locomotion/VFX/audio change to the user."
---

# Mirai playtesting

Never certify a playable game on CPU unit tests, idle audits or isolated still frames alone.
Mirai separates playtesting into **two explicit modes**:

| Mode | Purpose | GPU / Video | Reviewer |
| --- | --- | --- | --- |
| **Mode 1 — Fast playtest** | Fast regression & feel monitors (`Camera_Frozen`, `Camera_Detached`, `Bone_Snap`, `Rig_Frozen`, `Stuck`, `Fell`, `Non_Finite`, `Problem`) | Headless or live sandbox, no video | Deterministic (`play.qa.report`) |
| **Mode 2 — Feel recording** | Continuous motion, camera smoothness, combat timing, VFX in motion, HUD, audio sync | Sandbox GPU at `Medium`, `play.record` + `scripts/playtest_video.py` | Self-review if author is Astra or Gemini; else separate reviewer (**prefer Astra 6.3**; Gemini optional for MP4+audio) |

## Map

- Continuous QA monitors: `plugins/playtest/editor/qa.odin`
- Live observation (with real `camera` pose): `plugins/playtest/editor/observe.odin`
- Segmented recording with HUD + QA hooks: `editor/api_play_record.odin`, `host/record.odin`
- Video/overlay/sheet/motion assembler: `scripts/playtest_video.py`
- Visual still QA (complementary): `.agents/skills/mirai-visual-qa/SKILL.md`

## Mode 1 — Fast playtest ("solo probar")

Use during iteration to verify controls, camera authority, movement chains and rig continuity in
seconds without recording video.

1. Start sandbox Play (`mirai session start --sandbox <project>`, `play.start`, `play.audit`).
2. Arm `play.qa.start` **before** sending inputs. Default limits already enable `camera_look`,
   `camera_distance`, `animation`, `falls`, `non_finite`, `problems` and `stuck_seconds: 3`.
   For third-person games, tighten the envelope explicitly, e.g.
   `{"camera_max_distance": 7.5, "camera_min_distance": 0.35}`.
3. Drive real **overlapping** player inputs via `play.step` / `play.observe` `segments` — never
   WASD alone:
   - Continuous `mouse_delta` turns left/right/up/down during idle, walk, sprint, slide, combat
     attacks, charge/dash, equip/unequip and build/edit.
   - Chained transitions: sprint -> slide -> jump -> land -> sprint; draw -> combo -> dash ->
     sheathe; build preview -> place -> edit -> break.
   - Verify `camera.yaw`, `camera.pitch` and `camera.distance` in `play.observe` (not only
     `player.facing`, which reads `Move_Input.look_yaw`).
4. Call `play.qa.report`. Any `Camera_Frozen`, `Camera_Detached`, `Bone_Snap`, `Problem` or
   `Non_Finite` violation is a **FAIL**. Write a repro (`repro: true`) for reproducible bugs.

## Mode 2 — Feel recording ("grabar para el feel")

Mandatory before handing a playable build to the user or after changing camera, combat,
locomotion, animations, VFX or audio.

1. In sandbox Play at `Medium`, arm `play.qa.start` first so monitors run **during** recording.
2. Call `play.record` with `ui: true`, `audio: true`, `fps: 30`, `width: 1280`, `height: 720`
   and explicit `segments` covering 5–15 seconds of continuous gameplay (movement + simultaneous
   `mouse_delta` turns + sprint/slide + combat chains + VFX + audio).
   - `play.record` steps every tick through `api_step_tick` and `run_tell_ticked`, keeping QA
     monitors active and logging `keys`, `buttons`, `mouse_delta`, `player_position` and
     `camera_distance` per frame in `manifest.json`.
3. Assemble the review bundle:
   `uv run scripts/playtest_video.py <recording-folder> --tiles 25 --max-cam-dist 7.5`
   This produces:
   - `review.mp4` — H.264 video + synchronized AAC audio + per-frame input/camera HUD strip.
   - `contact_dense.png` — 25-tile dense contact sheet with timestamps, keys and camera distance.
   - `motion_summary.json` — L1 motion peaks, visual freeze runs, central-screen overexposure
     spikes, `camera_frozen_count`, `camera_detached_count` and WAV RMS/peak/silence metrics.
4. Call `play.qa.report` and `engine.diagnostics` to confirm zero QA violations and zero
   validation errors.
5. **Review the evidence (`review.mp4` with audio, `contact_dense.png`, raw `frame_*.png`,
   `motion_summary.json` and `play.qa.report`):**
   - **If the implementing agent is Astra or Gemini:** review the evidence directly (no extra
     reviewer subagent needed). On Gemini, **always watch `review.mp4` with both `frames` and
     `audio`** (`read_file` with `VideoOptions`, 4–5 FPS) so temporal animation glitches and audio
     bugs (e.g. 60 Hz stuttering loops) are caught directly; never rely on silent stills alone.
   - **If the implementing agent is neither Astra nor Gemini:** hand Round 1 to a separate
     adversarial multimodal reviewer subagent (**prefer Astra 6.3**, `gpt-6.3-astra`, high
     reasoning, or Gemini for native `review.mp4` video+audio inspection).
6. **Reuse the same reviewer thread for Round 2+.** When using a separate reviewer, send Round 2+
   bundles to the **same reviewer thread** (`t3_thread_send` / follow-up) rather than spawning a
   new reviewer each round. Freeze scope to Round 1 findings plus regressions from the fixes, with
   a terminal two-fix-round cap (Round 1 -> Fix 1 -> Round 2 -> Fix 2 -> Round 3 terminal).

## Invariants

- **Missing evidence is `UNVERIFIED`, never `PASS`.** If a loop was not exercised with real
  `mouse_delta` and overlapping inputs, or if audio was silent (`silent_pct >= 98%`) during an
  action sequence, report `UNVERIFIED` or `FAIL`.
- **No blind Haiku-only playtesting.** Do not use a text-only or low-tier model to certify game
  feel.
- **Stop your session.** Always `play.stop` and `mirai session stop <project>` when done.
- **Verify real-time pacing separately** when checking frame drops; fixed-rate `play.record`
  masks wall-clock stutter.
