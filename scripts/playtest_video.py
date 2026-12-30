#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["pillow>=10.0", "numpy>=1.26"]
# ///
"""Assemble a Mirai play.record folder into an annotated MP4, dense contact sheet,
and temporal motion/camera/audio telemetry summary for agent playtesting review.

Preserves original frame_*.png and audio.wav untouched.
"""

from __future__ import annotations

import argparse
import json
import math
import shutil
import subprocess
import sys
import tempfile
import wave
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFont


def load_font(size: int) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    for candidate in (
        "/usr/share/fonts/TTF/DejaVuSansMono.ttf",
        "/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf",
        "/usr/share/fonts/TTF/JetBrainsMono-Regular.ttf",
    ):
        if Path(candidate).is_file():
            try:
                return ImageFont.truetype(candidate, size)
            except OSError:
                pass
    return ImageFont.load_default()


def vec_yaw_pitch(fwd: list[float]) -> tuple[float, float]:
    fx, fy, fz = float(fwd[0]), float(fwd[1]), float(fwd[2])
    yaw = math.degrees(math.atan2(-fx, -fz))
    pitch = math.degrees(math.asin(max(-1.0, min(1.0, fy))))
    return yaw, pitch


def angle_between_deg(a: list[float], b: list[float]) -> float:
    dot = a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
    return math.degrees(math.acos(max(-1.0, min(1.0, dot))))


def analyze_wav(wav_path: Path) -> dict[str, float | int | bool]:
    if not wav_path.is_file():
        return {"present": False}
    raw = wav_path.read_bytes()
    # Mirai writes 32-bit float IEEE WAV (format tag 3), which stdlib wave rejects.
    # Parse RIFF chunks cleanly for both PCM16 (tag 1) and float32 (tag 3).
    if len(raw) < 44 or raw[:4] != b"RIFF" or raw[8:12] != b"WAVE":
        return {"present": True, "error": "invalid wav header"}
    pos = 12
    fmt_tag = channels = sample_rate = bits = 0
    data = b""
    while pos + 8 <= len(raw):
        cid = raw[pos : pos + 4]
        size = int.from_bytes(raw[pos + 4 : pos + 8], "little")
        body = raw[pos + 8 : pos + 8 + size]
        if cid == b"fmt " and len(body) >= 16:
            fmt_tag = int.from_bytes(body[0:2], "little")
            channels = int.from_bytes(body[2:4], "little")
            sample_rate = int.from_bytes(body[4:8], "little")
            bits = int.from_bytes(body[14:16], "little")
        elif cid == b"data":
            data = body
        pos += 8 + size + (size & 1)
    if not data or channels <= 0 or sample_rate <= 0:
        return {"present": True, "empty": True}
    if fmt_tag == 3 and bits == 32:
        samples = np.frombuffer(data, dtype="<f4")
    elif fmt_tag == 1 and bits == 16:
        samples = np.frombuffer(data, dtype="<i2").astype(np.float32) / 32768.0
    else:
        return {"present": True, "error": f"unsupported wav format tag={fmt_tag} bits={bits}"}
    if samples.size == 0:
        return {"present": True, "empty": True}
    peak = float(np.max(np.abs(samples)))
    rms = float(np.sqrt(np.mean(samples * samples)))
    peak_dbfs = 20.0 * math.log10(max(peak, 1e-9))
    rms_dbfs = 20.0 * math.log10(max(rms, 1e-9))
    frame_samples = max(sample_rate // 10, 1) * channels
    n_win = max(samples.size // frame_samples, 1)
    silent_win = 0
    for i in range(n_win):
        seg = samples[i * frame_samples : (i + 1) * frame_samples]
        if float(np.sqrt(np.mean(seg * seg))) < 1e-4:
            silent_win += 1
    return {
        "present": True,
        "sample_rate": sample_rate,
        "channels": channels,
        "duration_s": round(samples.size / (channels * sample_rate), 3),
        "peak_dbfs": round(peak_dbfs, 2),
        "rms_dbfs": round(rms_dbfs, 2),
        "silent_pct": round(100.0 * silent_win / n_win, 1),
        "clipped": peak >= 0.999,
    }


def format_frame_hud(frame: dict, alert: str) -> str:
    keys = "+".join(frame.get("keys") or []) or "-"
    btns = "+".join(frame.get("buttons") or []) or "-"
    md = frame.get("mouse_delta") or [0.0, 0.0]
    cam = frame.get("camera") or {}
    fwd = cam.get("forward") or [0.0, 0.0, -1.0]
    yaw, pitch = vec_yaw_pitch(fwd)
    dist = frame.get("camera_distance", 0.0)
    base = (
        f"t={frame.get('seconds', 0.0):.2f}s  tick={frame.get('tick', 0):04d}  "
        f"keys:[{keys}]  btn:[{btns}]  mouse:({md[0]:+.1f},{md[1]:+.1f})  "
        f"cam:{dist:.2f}m yaw:{yaw:+.0f} pitch:{pitch:+.0f}"
    )
    if alert:
        base += f"  !! {alert}"
    return base


def draw_overlay(img: Image.Image, text: str, alert: bool, font: ImageFont.ImageFont) -> Image.Image:
    out = img.convert("RGB")
    draw = ImageDraw.Draw(out, "RGBA")
    w, h = out.size
    bar_h = max(28, h // 24)
    bg = (140, 20, 20, 215) if alert else (12, 16, 24, 195)
    draw.rectangle([(0, h - bar_h), (w, h)], fill=bg)
    draw.text((10, h - bar_h + max(4, (bar_h - 16) // 2)), text, fill=(245, 248, 255, 255), font=font)
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("folder", type=Path, help="Folder produced by play.record / mirai record")
    ap.add_argument("--tiles", type=int, default=25, help="Tiles in contact_dense.png (default 25)")
    ap.add_argument("--cols", type=int, default=5, help="Columns in contact_dense.png (default 5)")
    ap.add_argument("--max-cam-dist", type=float, default=8.5, help="Alert threshold for camera distance (m)")
    ap.add_argument("--no-video", action="store_true", help="Skip review.mp4 encoding")
    args = ap.parse_args()

    folder: Path = args.folder.resolve()
    manifest_path = folder / "manifest.json"
    if not manifest_path.is_file():
        print(f"error: {manifest_path} not found", file=sys.stderr)
        return 2
    manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
    frames = manifest.get("frames") or []
    if not frames:
        print("error: manifest contains no frames", file=sys.stderr)
        return 2

    fps = int(manifest.get("fps", 30))
    font_video = load_font(15)
    font_tile = load_font(12)

    prev_small: np.ndarray | None = None
    prev_fwd: list[float] | None = None
    deltas: list[float] = []
    frozen_visual_runs: list[dict] = []
    freeze_start = -1
    camera_frozen_frames: list[int] = []
    camera_detached_frames: list[int] = []
    center_bright_spikes: list[dict] = []
    cam_dists: list[float] = []
    frame_alerts: list[str] = []

    tile_count = min(max(args.tiles, 0), len(frames))
    tile_indices = (
        sorted({round(i * (len(frames) - 1) / max(tile_count - 1, 1)) for i in range(tile_count)})
        if tile_count > 0
        else []
    )
    tile_map = {idx: pos for pos, idx in enumerate(tile_indices)}
    tile_images: list[Image.Image] = []

    with tempfile.TemporaryDirectory(prefix="mirai_playtest_vid_") as tmp_dir:
        tmp = Path(tmp_dir)
        for i, fr in enumerate(frames):
            img_path = folder / fr["file"]
            img = Image.open(img_path)
            rgb = img.convert("RGB")
            small = np.asarray(rgb.resize((160, 90), Image.Resampling.BILINEAR), dtype=np.float32) / 255.0
            l1 = 0.0
            if prev_small is not None:
                l1 = float(np.mean(np.abs(small - prev_small)))
            deltas.append(l1)
            prev_small = small

            # Central-screen brightness/VFX occlusion proxy (center 40% box)
            cy0, cy1 = 27, 63
            cx0, cx1 = 48, 112
            center = small[cy0:cy1, cx0:cx1]
            bright_frac = float(np.mean(np.max(center, axis=2) > 0.92))
            if bright_frac > 0.35:
                center_bright_spikes.append({"frame": i, "tick": fr["tick"], "bright_frac": round(bright_frac, 3)})

            # Visual freeze detection while input is held
            has_input = bool(fr.get("keys") or fr.get("buttons") or (fr.get("mouse_delta") and any(abs(v) > 0.5 for v in fr["mouse_delta"])))
            if i > 0 and has_input and l1 < 0.0015:
                if freeze_start < 0:
                    freeze_start = i
            else:
                if freeze_start >= 0 and i - freeze_start >= 3:
                    frozen_visual_runs.append({"from_frame": freeze_start, "to_frame": i - 1, "length": i - freeze_start})
                freeze_start = -1

            # Camera responsiveness & detachment
            alerts: list[str] = []
            dist = float(fr.get("camera_distance", 0.0))
            if dist > 0:
                cam_dists.append(dist)
                if dist > args.max_cam_dist:
                    camera_detached_frames.append(i)
                    alerts.append(f"CAM_DETACHED({dist:.1f}m)")
            fwd = (fr.get("camera") or {}).get("forward")
            md = fr.get("mouse_delta") or [0.0, 0.0]
            md_mag = math.hypot(float(md[0]), float(md[1]))
            if prev_fwd is not None and fwd is not None and md_mag >= 2.0:
                ang = angle_between_deg(prev_fwd, fwd)
                if ang < 0.12:
                    camera_frozen_frames.append(i)
                    alerts.append(f"CAM_FROZEN(md={md_mag:.1f})")
            prev_fwd = fwd
            alert_text = " ".join(alerts)
            frame_alerts.append(alert_text)

            hud_line = format_frame_hud(fr, alert_text)
            if not args.no_video:
                annotated = draw_overlay(rgb, hud_line, bool(alerts), font_video)
                annotated.save(tmp / f"ov_{i:06d}.png")

            if i in tile_map:
                tw, th = 426, 240
                tile = rgb.resize((tw, th), Image.Resampling.LANCZOS)
                draw = ImageDraw.Draw(tile, "RGBA")
                bg = (140, 20, 20, 220) if alerts else (10, 14, 22, 200)
                draw.rectangle([(0, 0), (tw, 22)], fill=bg)
                short_keys = "+".join(fr.get("keys") or []) or "-"
                short_btns = "+".join(fr.get("buttons") or []) or "-"
                tag = f"f{i:03d} t={fr.get('seconds',0):.2f}s [{short_keys}|{short_btns}] d={dist:.1f}m"
                if alerts:
                    tag += " !"
                draw.text((6, 4), tag, fill=(245, 248, 255, 255), font=font_tile)
                tile_images.append(tile)

        if freeze_start >= 0 and len(frames) - freeze_start >= 3:
            frozen_visual_runs.append({"from_frame": freeze_start, "to_frame": len(frames) - 1, "length": len(frames) - freeze_start})

        # Write dense contact sheet
        sheet_path = folder / "contact_dense.png"
        if tile_images:
            cols = max(1, args.cols)
            rows = math.ceil(len(tile_images) / cols)
            tw, th = tile_images[0].size
            sheet = Image.new("RGB", (cols * tw, rows * th), (16, 18, 24))
            for pos, tile in enumerate(tile_images):
                sheet.paste(tile, ((pos % cols) * tw, (pos // cols) * th))
            sheet.save(sheet_path)

        # Encode review.mp4 with synchronized audio
        mp4_path = folder / "review.mp4"
        video_ok = False
        if not args.no_video:
            ffmpeg = shutil.which("ffmpeg")
            if not ffmpeg:
                print("warning: ffmpeg not found on PATH; skipping review.mp4", file=sys.stderr)
            else:
                cmd = [
                    ffmpeg, "-y", "-loglevel", "error",
                    "-framerate", str(fps),
                    "-i", str(tmp / "ov_%06d.png"),
                ]
                wav_path = folder / "audio.wav"
                if wav_path.is_file():
                    cmd += ["-i", str(wav_path), "-c:a", "aac", "-b:a", "192k", "-shortest"]
                cmd += [
                    "-c:v", "libx264", "-pix_fmt", "yuv420p", "-crf", "20", "-movflags", "+faststart",
                    str(mp4_path),
                ]
                proc = subprocess.run(cmd, capture_output=True, text=True)
                if proc.returncode == 0:
                    video_ok = True
                else:
                    print(f"warning: ffmpeg failed: {proc.stderr.strip()}", file=sys.stderr)

    # Top motion-delta peaks (potential pops/cuts/flashes)
    peak_indices = sorted(range(1, len(deltas)), key=lambda idx: deltas[idx], reverse=True)[:8]
    motion_peaks = [
        {"frame": idx, "tick": frames[idx]["tick"], "l1_delta": round(deltas[idx], 4), "alert": frame_alerts[idx]}
        for idx in peak_indices
    ]

    summary = {
        "folder": str(folder),
        "frames": len(frames),
        "fps": fps,
        "duration_s": round(len(frames) / max(fps, 1), 3),
        "video": str(mp4_path) if video_ok else "",
        "contact_dense": str(sheet_path) if tile_images else "",
        "camera_distance_min_m": round(min(cam_dists), 3) if cam_dists else 0.0,
        "camera_distance_max_m": round(max(cam_dists), 3) if cam_dists else 0.0,
        "camera_frozen_frames": camera_frozen_frames[:32],
        "camera_frozen_count": len(camera_frozen_frames),
        "camera_detached_frames": camera_detached_frames[:32],
        "camera_detached_count": len(camera_detached_frames),
        "frozen_visual_runs": frozen_visual_runs[:16],
        "center_bright_spikes": center_bright_spikes[:16],
        "motion_peaks": motion_peaks,
        "audio": analyze_wav(folder / "audio.wav"),
    }
    summary_path = folder / "motion_summary.json"
    summary_path.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
