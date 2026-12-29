---
name: mirai-visual-qa
description: Adversarial visual QA for Mirai game captures and ports. Run Round 1 in a fresh
  reviewer subagent (never the author) with focused zoomed crops, blind defect-first scanning and
  1:1 reference comparison, then reuse the same reviewer thread with frozen scope on Round 2+.
---

# Adversarial visual QA

## Map

- [Video references](../mirai-reference-video/SKILL.md) and
  [frame tool](../../../scripts/video_frames.py).
- [Capture](../mirai-agent-api/references/api.md#mirai-capture) and
  [image tools](../mirai-agent-api/references/image.md#comparing-images-mirai-image).

## Workflow

Run **Round 1** in a **fresh subagent** (prefer Astra 6.3 at high effort; never the author who made
the edits). Give the reviewer only the final `after` captures, the game name, the cached reference
frames (or video URL) and any known engine limits (`LIMITES-MOTOR.md`)—never the author's changelog
or source diff.

1. **Pass 1 — Blind defect scan with focused crops (before viewing references).**
   - Inspect each full capture at high resolution for real defects a player would notice.
   - Crop up to **2–3 high-risk regions per capture** into `.mirai/tmp/visual_qa/` with
     `mirai image crop`: foreground tools/hands, waterline or horizon seams, and focal props or HUD.
   - Read each crop at high resolution and list broken, unshaded, floating or stray meshes,
     severe clipping, unreadable lighting, wrong HUD banners or missing foliage/props.

2. **Pass 2 — 1:1 reference comparison (reusing cached frames).**
   - Prefer pre-extracted 1080p reference frames already on disk. Call
     [video_frames.py](../../../scripts/video_frames.py)
     ([mirai-reference-video](../mirai-reference-video/SKILL.md)) only when a core view has no
     reference yet; if YouTube returns HTTP 403 or a sign-in gate, stop retrying and note the view
     as unverified against video.
   - Compare matching views side-by-side (ignoring viewpoint/camera-angle differences) and split
     findings into:
     - **A. Broken or extraneous** (present in Mirai, absent or broken vs the original).
     - **B. Missing or degraded** (present in the original, absent or visibly worse in Mirai).

3. **Ranked verdict and gate.**
   - Tag every finding with exact screen region (`bottom-center`, `left-foreground`, `horizon`) and
     one severity:
     - `BLOCKER`: broken/unplayable frame, missing/floating mesh, severe clipping, unreadable
       crushed/washed scene, broken HUD, or GPU validation/texture error.
     - `MAJOR`: clear divergence a player notices immediately in normal play (wrong dominant
       lighting/atmosphere, missing core prop/landmark, obviously wrong scale/pose, broken shader).
     - `MINOR` (non-blocking): fine polish, subtle density/silhouette/shadow deltas, or framing
       differences vs video. List briefly without failing.
     - `ENGINE-LIMIT` (non-blocking for a port): defect caused by a known Mirai engine limitation
       recorded in `LIMITES-MOTOR.md` (report separately so the engine team fixes the root cause).
   - Emit `PASS` when zero `BLOCKER` and zero `MAJOR` findings remain (`MINOR` and `ENGINE-LIMIT`
     notes do not fail the gate); otherwise `FAIL`.

4. **Round 2+ re-verification (same reviewer, frozen scope, max 2 fix rounds).**
   - Send new captures back to the **same reviewer thread** (`t3_thread_send`); do not spawn a
     fresh reviewer from scratch on Round 2+ unless the prior thread is unavailable.
   - Verify **only** (1) that each prior `BLOCKER`/`MAJOR` is fixed and (2) that the fix caused no
     direct regressions (spot-check unchanged shots without re-cropping cleared regions).
   - Never upgrade a prior `MINOR` to `MAJOR` or open a brand-new audit on Round 2+.
   - **Hard cap:** after **2 fix rounds** without `PASS`, stop and report the remaining defects and
     root cause to the user instead of looping indefinitely.

## Invariants

- Never self-review your own visual pass; confirmation bias hides defects outside your edited area.
- Never review stale or unsettled captures—require `settling=false`, `textures_pending=0`, zero
  Vulkan/Metal validation errors, and enough render frames after teleports for PCG foliage and
  streaming to finish populating.
- Never "game" a failing capture by moving the camera/character away from a defect or adding fake
  per-shot lights to hide an engine limit; fix the root cause or log `ENGINE-LIMIT`.
- Keep all crops and reference media under git-ignored `.mirai/tmp/`.

## Verification

- Confirm the reviewer checked focused crops and available references, respected frozen scope on
  Round 2+, separated `ENGINE-LIMIT` items, and emitted a concrete `PASS`/`FAIL` verdict.
- For ports, require a clean `PASS` (or a Round 2 escalation report) before handing a playable
  build to the user.
