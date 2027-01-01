# /// script
# requires-python = ">=3.12,<3.14"
# dependencies = ["mediapipe==0.10.32", "opencv-contrib-python==4.13.0.92", "scipy==1.17.1"]
# ///
"""Unmirrored Android video to bfcap v1. Use a relaxed, front-facing neutral frame.

Times are seconds. XYZ Euler degrees and local XYZW rotations use +Y up, -Z forward.
Eye pairs are pitch and yaw in degrees. Video mode caches Google's CPU task models.
"""

import argparse
import hashlib
import json
import math
import random
from contextlib import ExitStack
from pathlib import Path
from urllib.request import urlopen

MODELS = {
    "face_landmarker": "64184e229b263107bc2b804c6625db1341ff2bb731874b0bcc2fe6544e0bc9ff",
    "pose_landmarker_lite": "59929e1d1ee95287735ddd833b19cf4ac46d29bc7afddbbf6753c459690d574a",
}


def model(name):
    folder = Path.home() / ".cache/mirai/bioforge"
    path = folder / (name + ".task")
    if path.exists() and hashlib.sha256(path.read_bytes()).hexdigest() == MODELS[name]:
        return str(path)
    kind = name.split("_")[0]
    root = "https://storage.googleapis.com/mediapipe-models"
    with urlopen(f"{root}/{kind}_landmarker/{name}/float16/1/{name}.task", timeout=60) as f:
        data = f.read()
    if hashlib.sha256(data).hexdigest() != MODELS[name]:
        raise ValueError(f"Unexpected model digest for {name}")
    folder.mkdir(parents=True, exist_ok=True)
    path.write_bytes(data)
    return str(path)


def frame(t, head, weights):
    def gaze(side, sign):
        def look(direction):
            return weights.get("eyeLook" + direction + side, 0)

        return [20 * (look("Up") - look("Down")), sign * 30 * (look("Out") - look("In"))]

    return dict(time=t, head_rot_deg=head, jaw_open=weights["jawOpen"],
                eye_look_l=gaze("Left", 1), eye_look_r=gaze("Right", -1),
                blendshapes=weights)


def demo(full):
    rng = random.Random(805)
    frames = []
    for i in range(60):
        t = i / 30
        turn = math.sin(math.pi * i / 59) ** 2

        def pulse(center, width):
            return math.exp(-0.5 * ((t - center) / width) ** 2)

        def noisy(x):
            return min(1, max(0, x + rng.gauss(0, 0.009)))

        weights = {"jawOpen": noisy(.04 + .65 * pulse(1.32, .16))}
        for side in ("Left", "Right"):
            weights["eyeBlink" + side] = noisy(.03 + .96 * pulse(.8, .041))
            weights["mouthSmile" + side] = noisy(.08 + .78 * pulse(1, .33))
            weights["mouthUpperUp" + side] = noisy(.03 + .19 * turn)
        weights["eyeLookOutLeft"] = weights["eyeLookInRight"] = noisy(.04 + .22 * turn)
        head = [v + rng.gauss(0, .22) for v in (2 + 4 * turn, -3 + 28 * turn, -4 * turn)]
        row = frame(t, head, weights)
        if full:
            a = .05 * turn
            row["body_rotations"] = {"spine_01": [0, math.sin(a), 0, math.cos(a)]}
        frames.append(row)
    return 30, frames


def solve_body(frames, poses, neutral):
    import numpy as np
    from scipy.spatial.transform import Rotation as R

    def unit(v):
        length = np.linalg.norm(v)
        if length < 1e-6:
            raise ValueError("Degenerate body landmarks")
        return v / length

    def torso(p):
        x = unit(p[12] - p[11])
        z = unit(np.cross(x, p[11] + p[12] - p[23] - p[24]))
        return R.from_matrix(np.column_stack((x, np.cross(z, x), z)))

    rest = poses[neutral]
    origin = torso(rest).inv()
    head0 = R.from_euler("xyz", frames[neutral]["head_rot_deg"], degrees=True)
    for row, p in zip(frames, poses):
        trunk = torso(p) * origin
        third = R.from_rotvec(trunk.as_rotvec() / 3)
        bones = {f"spine_0{i}": third for i in range(1, 4)}
        head = R.from_euler("xyz", row["head_rot_deg"], degrees=True)
        relative = trunk.inv() * head * head0.inv()
        bones["neck_01"] = R.from_rotvec(relative.as_rotvec() * .25)
        local = bones["neck_01"].inv() * relative * head0
        row["head_rot_deg"] = local.as_euler("xyz", degrees=True).tolist()
        for offset, side in enumerate(("_l", "_r")):
            for start, names, parent in [(11, ("upperarm", "lowerarm"), trunk),
                                         (23, ("thigh", "calf"), R.identity())]:
                for j, name in enumerate(names):
                    k = start + offset + j * 2
                    a = unit(rest[k + 2] - rest[k])
                    b = parent.inv().apply(unit(p[k + 2] - p[k]))
                    swing, _ = R.align_vectors(b, a)
                    bones[name + side] = swing
                    parent = parent * swing
        row["body_rotations"] = {k: v.as_quat().tolist() for k, v in bones.items()}


def video(path, full, neutral):
    import cv2
    import mediapipe as mp
    import numpy as np
    from mediapipe.tasks.python import vision
    from scipy.spatial.transform import Rotation as R

    def options(name):
        return dict(base_options=mp.tasks.BaseOptions(model_asset_path=model(name)),
                    running_mode=vision.RunningMode.VIDEO)

    frames, poses = [], []
    basis = np.diag([-1., 1., -1.])
    with ExitStack() as stack:
        cap = cv2.VideoCapture(str(path))
        stack.callback(cap.release)
        fps = cap.get(cv2.CAP_PROP_FPS)
        if not cap.isOpened() or not 1 <= fps <= 240:
            raise ValueError("Cannot decode video or read frame rate")
        face = stack.enter_context(vision.FaceLandmarker.create_from_options(
            vision.FaceLandmarkerOptions(**options("face_landmarker"),
                output_face_blendshapes=True, output_facial_transformation_matrixes=True)))
        if full:
            pose = stack.enter_context(vision.PoseLandmarker.create_from_options(
                vision.PoseLandmarkerOptions(**options("pose_landmarker_lite"))))
        while True:
            ok, pixels = cap.read()
            if not ok:
                break
            i = len(frames)
            if i >= 36000:
                raise ValueError("Trim capture to 36000 frames")
            image = mp.Image(image_format=mp.ImageFormat.SRGB,
                             data=cv2.cvtColor(pixels, cv2.COLOR_BGR2RGB))
            ms = round(i * 1000 / fps)
            result = face.detect_for_video(image, ms)
            if not result.face_blendshapes:
                raise ValueError(f"No face at frame {i}")
            weights = {c.category_name: c.score for c in result.face_blendshapes[0]}
            matrix = result.facial_transformation_matrixes[0][:3, :3]
            head = R.from_matrix(basis @ matrix @ basis).as_euler("xyz", degrees=True)
            frames.append(frame(i / fps, head.tolist(), weights))
            if full:
                body = pose.detect_for_video(image, ms)
                if not body.pose_world_landmarks:
                    raise ValueError(f"No pose at frame {i}")
                poses.append(np.array([[-p.x, -p.y, p.z] for p in body.pose_world_landmarks[0]]))
    if full and 0 <= neutral < len(frames):
        solve_body(frames, poses, neutral)
    return fps, frames


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("video", type=Path, nargs="?")
    source.add_argument("--synthetic-demo", action="store_true")
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--mode", choices=("face", "full"), default="face")
    parser.add_argument("--neutral-frame", type=int, default=0)
    args = parser.parse_args()
    if args.video and args.video.resolve() == args.out.resolve():
        parser.error("Choose an output path different from the video")
    full = args.mode == "full"
    try:
        fps, frames = demo(full) if args.synthetic_demo else video(
            args.video, full, args.neutral_frame)
        if len(frames) < 2 or not 0 <= args.neutral_frame < len(frames):
            parser.error("Need at least two frames and a valid neutral index")
        capture = dict(bfcap_version=1, fps=fps, source="android_mediapipe",
                       neutral_frame=args.neutral_frame, frames=frames)
        args.out.write_text(json.dumps(capture, allow_nan=False, separators=(",", ":")))
    except (ValueError, OSError, RuntimeError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
