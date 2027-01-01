# /// script
# requires-python = ">=3.11"
# dependencies = ["pillow>=10"]
# ///
"""Run with uv against an open sandbox. Overwrites bioforge/qa_creatures in project assets.

uv run plugins/bioforge/tools/qa_creatures.py --project demo --out bin/creatures
Use --self-test to check the framing offline.
"""

import argparse
import itertools
import json
import math
import os
from pathlib import Path
import subprocess

TOOLS = Path(__file__).resolve().parent
ENGINE = TOOLS.parents[2]
MIRAI = ENGINE / ("mirai.cmd" if os.name == "nt" else "mirai")
FOLDER = "bioforge/qa_creatures"
SPECIES = ("dog", "alien", "raptor", "whale", "fish", "beetle", "crab", "snake", "trex", "mantis")
WIDTH, HEIGHT = 1440, 1080
FOV = 27
FILL = 0.88


def dot(a, b):
    return sum(x * y for x, y in zip(a, b))


def frame(low, high, yaw, pitch):
    """Fit all eight corners in perspective, including the depth of each corner."""
    a, b = map(math.radians, (yaw, pitch))
    x, z = math.sin(a), -math.cos(a)
    back = (x * math.cos(b), math.sin(b), z * math.cos(b))
    right = (z, 0, -x)
    up = (-x * math.sin(b), math.cos(b), -z * math.sin(b))
    center = [(l + h) / 2 for l, h in zip(low, high)]
    slope = math.tan(math.radians(FOV / 2)) * FILL
    distance = 0.25
    for corner in itertools.product(*zip(low, high)):
        d = [p - c for p, c in zip(corner, center)]
        half = max(abs(dot(d, up)), abs(dot(d, right)) * HEIGHT / WIDTH)
        distance = max(distance, dot(d, back) + max(0.12, half / slope))
    return dict(position=[c + distance * v for c, v in zip(center, back)], target=center)


def portrait(species, bones, scale):
    # Creature bind rotations are identity. Recover the donor's head scale from its neck.
    joints = []
    for bone in bones:
        parent = joints[bone["parent"]] if bone["parent"] >= 0 else (0, 0, 0)
        pos = [p + scale * v for p, v in zip(parent, bone["translation"])]
        joints.append(pos)
        if bone["name"] == "head":
            break
    else:
        raise ValueError(f"Missing head bone for {species}")
    plans = TOOLS.parent / "editor/eval/creatures/plans"
    head = json.loads((plans / f"{species}.json").read_text())["head"]
    skull = next(n for n in head["nodes"] if n["name"] == "skull")
    unit = math.dist(pos, parent) / math.hypot(*skull["at"])
    eyes = [d["at"] for d in head["details"] if d["kind"] == "eye"]
    focus = [0, sum(e[1] for e in eyes) / len(eyes), -sum(e[2] for e in eyes) / len(eyes)]
    target = [p + unit * d for p, d in zip(parent, focus)]
    radius = unit * max(skull["radius"][1], max(e[0] for e in eyes) * 0.85)
    return frame([v - radius for v in target], [v + radius for v in target],
                 58 if species in ("whale", "fish") else 31, 9)


def run(*args):
    result = subprocess.run([MIRAI, *args], cwd=ENGINE, text=True, stdout=subprocess.PIPE)
    if result.returncode:
        raise RuntimeError(f"mirai {args[0]} failed ({result.returncode}) {result.stdout}")
    return result.stdout


def capture(project, out):
    from PIL import Image, ImageDraw

    run("session", "status", project)
    out.mkdir(parents=True, exist_ok=True)
    studio = json.loads((TOOLS / "portrait.json").read_text())["studio"]
    stage = [entity for entity in studio if entity["name"] != "Camera"]
    cases = (*SPECIES, "dog_alien")
    sheet = Image.new("RGB", (4 * 400, math.ceil(len(cases) / 2) * 330), "#191c22")
    draw = ImageDraw.Draw(sheet)
    report = []
    for i, name in enumerate(cases):
        species = "dog" if name == "dog_alien" else name
        folder = f"{FOLDER}/{name}"
        recipe = dict(name=name, folder=folder, species=species, seed=1, detail=1)
        if name != species:
            recipe["grafts"] = {"limbs": "alien"}
        print(f"Baking {name}", flush=True)
        run("rpc", "--project", project, "bioforge.creature", json.dumps(recipe),
            "--select", "vertices,triangles,bones")
        prefix = project / "assets" / folder / name
        mesh = json.loads(run("asset", "get", prefix.with_suffix(".mesh"), "mesh"))
        bones = json.loads(run("asset", "get", prefix.with_suffix(".skeleton"), "bones"))
        low, high = mesh["bounds_min"], mesh["bounds_max"]
        # Normalize the display size so small insects clear the editor near plane.
        scale = 2 / max(h - l for l, h in zip(low, high))
        lo, hi = ([v * scale for v in bound] for bound in (low, high))
        actor = dict(name=name, prefab=f"{folder}/{name}.prefab", scale=[scale] * 3)
        center = [(l + h) / 2 for l, h in zip(lo, hi)]
        lights = []
        for light in stage:
            if "position" in light:
                x, y, z = light["position"]
                offset = [x, y - 1.45, z]
                light = dict(light, position=[c + 1.6 * v for c, v in zip(center, offset)],
                             scale=[v * 1.6 for v in light["scale"]])
            lights.append(light)
        scene = f"{folder}/studio.scene"
        run("scene", "write", scene, json.dumps(dict(entities=lights + [actor])),
            "--project", project)
        views = dict(body=frame(lo, hi, 49, 16), head=portrait(species, bones, scale))
        report.append(dict(recipe=recipe, scene=scene, bounds=[low, high], scale=scale,
                           vertices=mesh["vertex_count"], bones=len(bones), views=views))
        for j, (label, camera) in enumerate(views.items()):
            image = out / f"{name}_{label}.png"
            camera.update(file=image.name, fov=FOV)
            run("capture", "--project", project, "--scene", scene, "--strict", "--frames", "0",
                "--view", "lit", "--size", f"{WIDTH}x{HEIGHT}", "--fov", str(FOV),
                "--position", ",".join(map(str, camera["position"])),
                "--target", ",".join(map(str, camera["target"])), "--out", image)
            x, y = (i % 2 * 2 + j) * 400, i // 2 * 330
            with Image.open(image) as shot:
                sheet.paste(shot.resize((400, 300), Image.Resampling.LANCZOS), (x, y))
            draw.text((x + 10, y + 308), f"{name} / {label}", fill="white")
        sheet.save(out / "contact.png")
        (out / "summary.json").write_text(json.dumps(report, indent=2) + "\n")


def self_test():
    import unittest

    check = unittest.TestCase()
    plans = TOOLS.parent / "editor/eval/creatures/plans"
    for species in SPECIES:
        plan = json.loads((plans / f"{species}.json").read_text())
        check.assertEqual(plan["id"], species)
        skull = next(node for node in plan["head"]["nodes"] if node["name"] == "skull")
        x, y, z = skull["at"]
        bones = [dict(parent=-1, name="neck", translation=[0, 0, 0]),
                 dict(parent=0, name="head", translation=[-x, y, -z])]
        shot = portrait(species, bones, 1)
        check.assertTrue(math.isfinite(math.dist(shot["position"], shot["target"])))

    for high in ((2, .02, .2), (.1, .4, 2), (.8, 2, .5), (1, 1, 1)):
        low = (-.08, 0, -.17)
        for yaw, pitch in ((49, 16), (31, 9), (58, 9)):
            shot = frame(low, high, yaw, pitch)
            eye = shot["position"]
            f = [c - p for c, p in zip(shot["target"], eye)]
            forward = [v / math.hypot(*f) for v in f]
            x, y, z = forward
            r = math.hypot(x, z)
            right, up = (-z / r, 0, x / r), (-x * y / r, r, -z * y / r)
            peak = 0
            for corner in itertools.product(*zip(low, high)):
                ray = [c - p for c, p in zip(corner, eye)]
                depth = dot(ray, forward)
                check.assertGreater(depth, .1)
                size = depth * math.tan(math.radians(FOV / 2))
                peak = max(peak, abs(dot(ray, right)) / size * HEIGHT / WIDTH,
                           abs(dot(ray, up)) / size)
            check.assertAlmostEqual(peak, FILL)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--project", type=Path)
    parser.add_argument("--out", type=Path)
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()
    if args.self_test:
        self_test()
    elif args.project and args.out:
        capture(args.project.resolve(), args.out.resolve())
    else:
        parser.error("provide --project and --out, or --self-test")
