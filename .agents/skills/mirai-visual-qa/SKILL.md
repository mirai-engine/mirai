---
name: mirai-visual-qa
description: Adversarial visual QA for Mirai game captures and ports. Run Round 1 in a fresh
  reviewer subagent (never the author) with capture provenance checks, focused zoomed crops, blind
  defect-first scanning and state-matched 1:1 reference comparison, then reuse the same reviewer
  thread with frozen scope and a terminal two-fix-round cap.
---

# Adversarial visual QA

## Map

- [Porting workflow](../mirai-porting/SKILL.md) and
  [asset stylization](../mirai-asset-stylization/SKILL.md).
- [Video references](../mirai-reference-video/SKILL.md) and
  [frame tool](../../../scripts/video_frames.py).
- [Capture](../mirai-agent-api/references/api.md#mirai-capture) and
  [image tools](../mirai-agent-api/references/image.md#comparing-images-mirai-image).

## Workflow

Run **Round 1** in a **fresh subagent** (prefer Astra 6.3 at high effort; never the author who made
the edits). Give the reviewer only:

- Final `after` captures and their **capture provenance / shot identity** (scene, camera pose and
  FOV, depth or location, time of day or gameplay state, `settling`, `textures_pending`, GPU
  validation counts).
- Any user-facing before/after comparison plates to be shown to the user.
- Game name, cached reference frames (or video URL) annotated with their state/timestamp, known
  engine limits (`LIMITES-MOTOR.md`), and an optional brief **approved-deviations contract**
  listing intentional remake/upgrade choices—never the author's changelog or source diff.

0. **Pre-check — Capture validity (`UNVERIFIED` gate).**
   - Verify every capture has valid provenance (`settling=false`, `textures_pending=0`, zero
     Vulkan/Metal validation errors) and, on Round 2+, matches the prior **shot identity** (same
     camera pose, FOV, depth/location, time of day and gameplay state).
   - If metadata is missing, captures are stale or unsettled, or a re-check moved to a different
     depth/location under the same filename, tag those shots `UNVERIFIED` and refuse to clear the
     defect until valid captures arrive. Never use `ENGINE-LIMIT` to waive `settling=false`.
   - If comparison plates are provided, verify matched cameras and undistorted aspect ratios.

1. **Pass 1 — Blind defect scan with focused crops (before viewing references).**
   - Inspect each full capture at high resolution for real defects a player would notice.
   - Crop up to **2–3 high-risk regions per capture** into `.mirai/tmp/visual_qa/` with
     `mirai image crop`: foreground tools/hands, waterline or horizon seams, and focal props or HUD.
   - Read each crop at high resolution and list broken, unshaded, floating or stray meshes,
     severe clipping, unreadable lighting, wrong HUD banners or missing foliage/props.

2. **Pass 2 — State-matched 1:1 reference comparison (reusing cached frames).**
   - Prefer pre-extracted 1080p reference frames already on disk. Call
     [video_frames.py](../../../scripts/video_frames.py)
     ([mirai-reference-video](../mirai-reference-video/SKILL.md)) only when a core view has no
     reference yet; if YouTube returns HTTP 403 or a sign-in gate, stop retrying and note the view
     as unverified against video.
   - Verify the reference matches the capture's gameplay phase/state (for example, post-cutscene vs
     initial spawn, day vs night, tool active vs idle) before flagging missing props or wrong
     mechanics. Respect the approved-deviations contract so intentional remake/UI upgrades are not
     counted as regressions.
   - Separate observed visual symptoms from inferred technical causes, and split findings into:
     - **A. Broken or extraneous** (present in Mirai, absent or broken vs the original).
     - **B. Missing or degraded** (present in the original, absent or visibly worse in Mirai).

3. **Ranked verdict and gate.**
   - Tag every finding with exact screen region (`bottom-center`, `left-foreground`, `horizon`) and
     one severity:
     - `BLOCKER`: broken/unplayable frame, missing/floating mesh, severe clipping, unreadable
       crushed/washed scene, broken HUD, distorted comparison plate, or GPU validation/texture
       error.
     - `MAJOR`: clear divergence a player notices immediately in normal play (wrong dominant
       lighting/atmosphere, missing core prop/landmark, obviously wrong scale/pose, broken shader).
     - `MINOR` (non-blocking): fine polish, subtle density/silhouette/shadow deltas, or framing
       differences vs video. List briefly without failing.
     - `ENGINE-LIMIT` (non-blocking for a port): visual defect caused by a verified Mirai engine
       limitation recorded in `LIMITES-MOTOR.md` with `file:line` (report separately so the engine
       team fixes the root cause; never use to excuse unsettled captures).
     - `UNVERIFIED` (blocking): missing provenance, `settling=true`, pending textures, or drifted
       shot identity preventing confirmation of a fix.
   - Emit `PASS` only when zero `BLOCKER`, zero `MAJOR` and zero `UNVERIFIED` findings remain;
     otherwise `FAIL`. Every `PASS` must list explicit **coverage limits** (unmatched references,
     untested night/motion/audio/interaction states).

4. **Round 2+ re-verification (same reviewer, frozen scope, terminal 2-fix cap).**
   - Send new captures back to the **same reviewer thread** (`t3_thread_send`); do not spawn a
     fresh reviewer from scratch on Round 2+ unless the prior thread is unavailable.
   - Verify (1) that each prior `BLOCKER`/`MAJOR`/`UNVERIFIED` item is fixed at the **same shot
     identity** and (2) that no direct regressions occurred—including a **full-frame regression
     sweep against matched baselines** whenever global lighting, exposure, tone mapping,
     post-process, shader or camera settings changed.
   - Never upgrade a prior `MINOR` to `MAJOR` or open a brand-new audit on Round 2+.
   - **Terminal hard cap:** after **2 fix rounds** without `PASS`, stop and escalate the exact
     remaining `BLOCKER`/`MAJOR`/`UNVERIFIED` findings and root cause to the user. Never request a
     "supplemental" or 4th check to override a capped `FAIL` into `PASS` without explicit user
     authorization for a new cycle.

## Invariants

- Never self-review your own visual pass, including quick post-feedback exposure, lighting or HUD
  tweaks; confirmation bias hides defects outside your edited area.
- Never review stale, unsettled or unprovenanced captures—require `settling=false`,
  `textures_pending=0`, zero Vulkan/Metal validation errors, and enough render frames after
  teleports for PCG foliage and streaming to finish populating.
- Never "game" a failing capture by moving the camera/character away from a defect or adding fake
  per-shot lights to hide an engine limit; fix the root cause or log `ENGINE-LIMIT`.
- Never soften an escalated `FAIL` in a parent summary as "closed" or "minor details"; report the
  exact remaining severity counts and any unverified shots verbatim.
- Keep all crops and reference media under git-ignored `.mirai/tmp/`.

## Verification

- Confirm the reviewer validated capture provenance and shot identity, checked focused crops and
  state-matched references (plus comparison plates when present), respected frozen scope and the
  terminal two-fix cap, separated `ENGINE-LIMIT` and coverage limits, and emitted a concrete
  `PASS`/`FAIL` verdict.
- For ports, require a clean `PASS` (or an unsoftened Round 2 escalation report) before handing a
  playable build to the user.
