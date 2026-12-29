---
name: mirai-visual-qa
description: Adversarial visual QA for Mirai game captures and ports. Run in a fresh reviewer
  subagent (never the author) with mandatory zoomed crops, blind defect-first scanning and 1:1
  reference video comparison via video_frames.py before declaring any visual or port pass done.
---

# Adversarial visual QA

## Map

- [Video references](../mirai-reference-video/SKILL.md) and
  [frame tool](../../../scripts/video_frames.py).
- [Capture](../mirai-agent-api/references/api.md#mirai-capture) and
  [image tools](../mirai-agent-api/references/image.md#comparing-images-mirai-image).

## Workflow

Run this review in a **fresh subagent** (prefer Astra 6.3 at high effort; never the author who made
the edits). Give the reviewer only the final `after` captures, the game name and the reference
frames or video URL—never the author's changelog or source diff.

1. **Pass 1 — Blind defect scan with mandatory crops (before viewing references).**
   - Inspect each full capture at high resolution, treating the build as guilty until proven clean.
   - Crop and zoom every critical region into `.mirai/tmp/visual_qa/` with `mirai image crop`:
     foreground tool/hands, near-camera props and waterline, mid-ground/background depth and life
     density, horizon/sky seam and HUD/menus.
   - Read every crop at high resolution and list every broken, unshaded, floating or stray mesh,
     low-poly/faceted asset near the camera, clipping, wrong/contradictory HUD banner or unnatural
     emptiness.

2. **Pass 2 — 1:1 reference comparison (fetching video frames if missing).**
   - If matching reference frames are missing or do not match the capture's viewpoint/situation,
     extract exact 1080p frames from real gameplay video with
     [mirai-reference-video](../mirai-reference-video/SKILL.md) (`video_frames.py`) into
     `.mirai/tmp/video_frames/`.
   - Compare each capture and its crops side-by-side against the reference and split findings into:
     - **A. Broken or extraneous** (present in Mirai, absent or broken vs the original).
     - **B. Missing or degraded** (present in the original, absent or visibly worse in Mirai).

3. **Ranked verdict and gate.**
   - Rank every finding as `BLOCKER`, `MAJOR` or `MINOR` with exact screen region (`bottom-center`,
     `left-foreground`, `mid-background`).
   - Emit `PASS` only when zero `BLOCKER` and zero `MAJOR` findings remain; otherwise `FAIL`.

## Invariants

- Never self-review your own visual pass; confirmation bias hides foreground defects outside your
  edited area.
- Never judge 1080p/1440p captures in bulk without zoomed crops of foreground tools, waterlines and
  mid-ground density.
- Never review stale `before` captures—always gate on the final settled `after` captures
  (`settling=false`, `textures_pending=0`, zero Vulkan/Metal validation errors).
- Keep all crops and reference media under git-ignored `.mirai/tmp/`.

## Verification

- Confirm the reviewer saw every crop and matching reference frame, produced a `PASS`/`FAIL`
  verdict and listed concrete screen regions with zero filler.
- For ports, require a clean `PASS` from this skill before handing a playable build to the user.
