---
name: mirai-reference-video
description: Find exact timestamps in YouTube longplays, X posts or local videos. Inspect chapters,
  make timestamped contact sheets, extract 1080p or 4K reference frames with video_frames.py and
  compare them with settled Mirai captures.
---

# Video references

## Map

- [Frame tool](../../../scripts/video_frames.py) and
  [scratch](../mirai-projects/references/projects.md#scratch).
- [Capture](../mirai-agent-api/references/api.md#mirai-capture) and
  [image comparison](../mirai-agent-api/references/image.md#comparing-images-mirai-image).

## Workflow

Run from the checkout with `uv`, `ffmpeg` and `ffprobe` on PATH. Replace `SOURCE` with a quoted URL
or local path. For a post with several videos, use the same one-based `--item` throughout.

For YouTube, put a supported JavaScript runtime (deno, node, bun or QuickJS) on PATH.
For signed-in access, use either `--cookies FILE` (Netscape format) or
`--cookies-from-browser SPEC` (for example, `firefox:work`). Keep cookies private.

1. **Locate the shot.** Read the chapter times in seconds, then inspect the labeled tiles in
   `sheet.png`. Without chapters, start with a whole-video sheet if duration is known. Narrow the
   span and repeat until the pose, camera and lighting match. Use the tile's time in the JSON
   `times` list, in reading order.

   ```sh
   uv run scripts/video_frames.py SOURCE --chapters
   uv run scripts/video_frames.py SOURCE --sheet
   uv run scripts/video_frames.py SOURCE --start 120 --end 140 --sheet 5x4
   ```

2. **Compare the shot.** Substitute the verified time for 127. Use a short span for one frame.
   Match the camera and action in Mirai, then capture at native 1080p with High or Ultra.

   ```sh
   uv run scripts/video_frames.py SOURCE --start 127 --end 127.1 --fps 10
   mirai capture demo --size 1920x1080 --preset High --frames 0 --out .mirai/tmp/video_frames/v.png
   ```

## Invariants

- Keep all media in git-ignored `.mirai/tmp/video_frames/`. Never commit it. Remote extraction
  needs a seekable stream. Use short spans for full frames and sparse sheets for longplays.
- Times include the start and exclude the end. The default sheet has 4x4 tiles. Only thumbnails
  use `--width`. Use the native PNG in `frames/` for comparison and verify its resolution.

## Verification

For reference parity sign-off, follow the independent
[reviewer policy](../mirai-playtesting/SKILL.md#reviewer-policy-shared-by-mode-2-and-mode-3).

- Require a validation-clean capture with `settling=false` and `textures_pending=0` (zero counts
  may be omitted). Check the actual size and preset.
- Compare matching regions 1:1 with `mirai image crop` and `mirai image zoom`. For a 4K source,
  match the capture resolution before judging pixel detail. Record the source, time and preset.
