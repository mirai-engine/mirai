# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "scipy", "pillow"]
# ///
"""Bake Epic Emil LOD0 in glTF coordinates (metres, Y up, +Z forward)."""

import argparse
import json
import shutil
import struct
import tempfile
import zipfile
from pathlib import Path

import numpy as np
from PIL import Image
from scipy.sparse import coo_matrix
from scipy.sparse.csgraph import connected_components


def glb(path):
    data = path.read_bytes()
    magic, version, size, n, kind = struct.unpack_from("<4s4I", data)
    if (magic, version, size, kind) != (b"glTF", 2, len(data), 0x4E4F534A):
        raise ValueError(path)
    doc = json.loads(data[20 : 20 + n])

    def read(i):
        a = doc["accessors"][i]
        v = doc["bufferViews"][a["bufferView"]]
        dt = np.dtype({5121: "u1", 5123: "<u2", 5125: "<u4", 5126: "<f4"}[a["componentType"]])
        d = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}[a["type"]]
        offset = 28 + n + v.get("byteOffset", 0) + a.get("byteOffset", 0)
        row = np.ndarray(
            (a["count"], d), dt, data, offset, (v.get("byteStride", d * dt.itemsize), dt.itemsize)
        )
        return row.astype("f") / np.iinfo(dt).max if a.get("normalized") else row

    (skin,) = doc["skins"]
    names = [doc["nodes"][j]["name"] for j in skin["joints"]]
    bind = read(skin["inverseBindMatrices"]).reshape(-1, 4, 4)
    (mesh,) = doc["meshes"]
    parts = []
    faces = []
    offset = 0
    for p in mesh["primitives"]:
        a = {k: read(i) for k, i in p["attributes"].items()}
        if p.get("mode", 4) != 4 or "JOINTS_2" in a:
            raise ValueError("Expected LOD0 triangles with up to eight weights")
        tri = read(p["indices"]).reshape(-1, 3).astype("<u4")
        if tri.max() >= len(a["POSITION"]):
            raise ValueError(path)
        faces.append(tri + offset)
        parts.append(a)
        offset += len(a["POSITION"])
    return names, bind, {k: np.vstack([p[k] for p in parts]) for k in parts[0]}, np.vstack(faces)


def shells(pos, tri):
    _, weld = np.unique(pos, axis=0, return_inverse=True)
    t = weld.ravel()[tri]
    graph = coo_matrix(
        (np.ones(t.size), (t.ravel(), np.roll(t, 1, axis=1).ravel())), shape=(weld.max() + 1,) * 2
    )
    count, labels = connected_components(graph, directed=False)
    return count, labels[weld.ravel()]


GROUPS = [
    "Pectoralis",
    "Deltoid_Anterior",
    "Deltoid_Lateral",
    "Deltoid_Posterior",
    "Biceps",
    "Triceps",
    "Forearm_Flexors",
    "Forearm_Extensors",
    "Latissimus_Dorsi",
    "Trapezius",
    "Upper_Back_Rotators",
    "Rectus_Abdominis",
    "Obliques",
    "Erector_Spinae",
    "Neck",
    "Gluteus",
    "Quadriceps",
    "Hamstrings",
    "Adductors",
    "Calves",
    "Tibialis",
]


def classify(points, bone, rig):
    """Compartments in Emil's reference pose. Scale distances by the thoracic spine."""
    center = points.mean(0)
    side = 1 if center[0] > rig["spine_05"][0] else -1
    suffix = "_l" if side == 1 else "_r"
    scale = (rig["neck_01"][1] - rig["spine_01"][1]) / 47
    x, y, z = (center - rig["spine_05"]) / scale
    width, height, depth = np.ptp(points, axis=0) / scale

    def limb(name):
        return rig[name + suffix]

    def relative(start, end):
        axis = end - start
        u = (center - start) @ axis / (axis @ axis)
        return u, (center - start - u * axis) / scale

    hip, knee = limb("femur"), limb("tibia")
    if bone.startswith(("femur", "tibia", "calf", "ankle")) or center[1] < hip[1]:
        if center[1] < knee[1]:
            _, offset = relative(knee, limb("ankle"))
            return "Tibialis" if offset[2] > 0 else "Calves"
        along, offset = relative(hip, knee)
        if along < 0.22 and offset[2] < 0:
            return "Gluteus"
        if side * offset[0] < -2 and offset[2] < 2:
            return "Adductors"
        return "Quadriceps" if offset[2] >= 0 else "Hamstrings"

    shoulder, elbow = limb("humerus"), limb("ulna")
    along, offset = relative(shoulder, elbow)
    if bone.startswith(("humerus", "ulna", "hand")) or along > 0.85:
        distal, radial = relative(elbow, limb("hand"))
        if distal > 0.1 and along > 0.8:
            # The palm faces the flexor compartment even with a pronated wrist.
            palm = side * np.cross(
                limb("middle_01") - limb("hand"), limb("thumb_01") - limb("pinky_metacarpal")
            )
            return "Forearm_Flexors" if radial @ palm > 0 else "Forearm_Extensors"
        if along > 0.32:
            return "Biceps" if offset[2] > 0 else "Triceps"
    dx, dy, dz = (center - shoulder) / scale
    if side * dx > -1 and abs(dy) < 9 and width < 20:
        if dz < -3:
            return "Deltoid_Posterior"
        return "Deltoid_Lateral" if side * dx > 4 else "Deltoid_Anterior"
    if bone.startswith(("neck", "head")) or y > 13:
        return "Neck"
    if height > 30:
        if z < 0:
            return "Latissimus_Dorsi" if abs(x) > 6 else "Erector_Spinae"
        return "Rectus_Abdominis" if z > 11 and abs(x) < 7 else "Obliques"
    if z > 6:
        return "Pectoralis"
    if abs(x) < 9:
        return "Erector_Spinae" if height > 22 else "Trapezius"
    if depth > 14:
        return "Obliques"  # serratus slips along the lateral ribs
    return "Upper_Back_Rotators"


VERTEX = np.dtype(
    [
        ("position", "3<f"),
        ("normal", "3<f"),
        ("tangent", "4<f"),
        ("uv", "2<f"),
        ("joints", "8<H"),
        ("weights", "8<f"),
        ("color", "4<f"),
        ("radial", "3<f"),
        ("shell", "<u4"),
    ]
)


def tag(v, tri, names, bind):
    rig = dict(zip(names, np.linalg.inv(bind)[:, 3, :3]))
    count, labels = shells(v["position"], tri)
    ends = []
    groups = {}
    for i in range(count):
        ids = np.flatnonzero(labels == i)
        part = v[ids]
        p = part["position"]
        weights = np.bincount(part["joints"].ravel(), part["weights"].ravel())
        group = classify(p, names[weights.argmax()], rig)
        groups.setdefault(group, []).append(i)
        v["color"][ids, 3] = GROUPS.index(group)
        v["shell"][ids] = i
        # Fit the local centre line in transverse slices. UV seam copies remain coincident.
        axis = np.linalg.svd(p - p.mean(0), full_matrices=False)[2][0]
        t = p @ axis
        if np.ptp(t) < 1e-6:
            raise ValueError(f"Degenerate shell {i}")
        ends.append((ids[t.argmin()], ids[t.argmax()]))
        bins = np.array_split(t.argsort(), min(12, len(t)))
        centers = np.array([p[b].mean(0) for b in bins])
        line = np.stack([np.interp(t, centers @ axis, c) for c in centers.T], axis=1)
        diff = p - line
        v["radial"][ids] = diff - np.outer(diff @ axis, axis)
    print(count, "shells", {k: len(s) for k, s in groups.items()})
    return np.array(ends, "<u4")


def bake_mesh(f, path, muscle):
    names, bind, a, tri = glb(path)
    v = np.zeros(len(a["POSITION"]), VERTEX)
    for dst, src in zip(
        ("position", "normal", "tangent", "uv"), ("POSITION", "NORMAL", "TANGENT", "TEXCOORD_0")
    ):
        v[dst] = a[src]
    for key in ("JOINTS", "WEIGHTS"):
        for i in range(2):
            v[key.lower()][:, i * 4 : i * 4 + 4] = a[f"{key}_{i}"]
    if v["joints"].max() >= len(names) or not np.allclose(v["weights"].sum(1), 1, atol=1e-5):
        raise ValueError(f"Invalid joint palette or weight sums: {path}")
    v["color"][:, :3] = np.cross(v["normal"], v["tangent"][:, :3]) * v["tangent"][:, 3:]
    ends = tag(v, tri, names, bind) if muscle else np.empty((0, 2), "<u4")
    print(
        path.name,
        len(v),
        "vertices",
        len(tri),
        "triangles, nonzero slots",
        (v["weights"] > 0).sum(0).tolist(),
    )
    f.write(struct.pack("<4I", len(names), len(v), len(tri), len(ends)))
    for name, mat in zip(names, bind):
        if len(name.encode()) >= 64:
            raise ValueError(name)
        f.write(struct.pack("<64s", name.encode()))
        f.write(mat.tobytes())
    for rows in (v, tri, ends):
        f.write(rows.tobytes())


# Run only on raw packages, in a disposable project with the null rendering backend.
EXPORT = """
import unreal
opts = unreal.GLTFExportOptions()
opts.export_uniform_scale = 0.01
opts.default_level_of_detail = 0
for src, dst in jobs:
    if src.lower().endswith('.fbx'):
        task = unreal.AssetImportTask()
        task.filename = src
        task.automated = True
        task.destination_path = '/Game/Imported'
        task.options = unreal.FbxImportUI()
        task.options.import_as_skeletal = True
        task.options.import_materials = False
        task.options.import_textures = False
        unreal.AssetToolsHelpers.get_asset_tools().import_asset_tasks([task])
        obj, = [x for x in task.get_objects() if isinstance(x, unreal.SkeletalMesh)]
    else:
        obj = unreal.load_asset(src)
    if dst.endswith('.glb'):
        assert unreal.GLTFExporter.export_to_gltf(obj, dst, opts, set())
    else:
        task = unreal.AssetExportTask()
        task.object = obj
        task.filename = dst
        task.automated = True
        task.prompt = False
        assert unreal.Exporter.run_asset_export_task(task)
"""


def export_raw(root, jobs, tmp):
    import os
    import re
    import subprocess

    cmd = os.getenv("UNREAL_EDITOR_CMD") or shutil.which("UnrealEditor-Cmd")
    if not cmd:
        cmd = next(
            (Path.home() / "UnrealEngine").glob("UE_*/Engine/Binaries/*/UnrealEditor-Cmd"), None
        )
    if not cmd:
        raise ValueError("Set UNREAL_EDITOR_CMD to export raw Emil packages or FBX")
    project = tmp / "Emil.uproject"
    project.write_text(
        json.dumps(
            {
                "FileVersion": 3,
                "Plugins": [
                    {"Name": name, "Enabled": True}
                    for name in ("PythonScriptPlugin", "GLTFExporter")
                ],
            }
        )
    )
    content = tmp / "Content"
    content.mkdir()
    paths = {}
    for file in root.rglob("*.uasset"):
        if "emil" not in str(file).lower() and file not in jobs:
            continue
        with file.open("rb") as f:
            match = re.search(rb"/Game/([a-zA-Z_0-9/-]+)\x00", f.read(4096))
        if match:
            name = match[1].decode()
            dest = content / (name + ".uasset")
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(file, dest)
            paths[file] = "/Game/" + name
    tasks = [(str(p) if p.suffix.lower() == ".fbx" else paths[p], str(d)) for p, d in jobs.items()]
    script = tmp / "export.py"
    script.write_text(f"jobs = {tasks!r}\n" + EXPORT)
    subprocess.run(
        [
            cmd,
            project,
            "-NullRHI",
            "-unattended",
            "-nosound",
            "-nop4",
            "-NoAnalytics",
            "-NoCompile",
            "-NoLiveCoding",
            f"-ExecutePythonScript={script}",
        ],
        check=True,
    )


def discover(root, tmp):
    files = [root] if root.is_file() else [p for p in root.rglob("*") if p.is_file()]
    for archive in files.copy():
        if archive.name.lower() != "artsource.zip":
            continue
        with zipfile.ZipFile(archive) as z:
            for entry in z.infolist():
                if Path(entry.filename).suffix.lower() in (".glb", ".fbx", ".tif", ".tiff", ".png"):
                    files.append(Path(z.extract(entry, tmp / "art")))
    jobs = {}
    result = []
    for role, keys in (
        ("muscles", ("muscl", "msl")),
        ("skeleton", ("skel",)),
        ("skin", ("skin", "body_mesh")),
        ("muscle_mask", ("mask",)),
        ("skel_normal", ("normal",)),
    ):
        mesh = len(result) < 3
        ext = [".glb", ".uasset", ".fbx"] if mesh else [".png", ".tif", ".tiff", ".uasset"]
        candidates = []
        for p in files:
            name, suffix = p.stem.lower(), p.suffix.lower()
            if suffix not in ext or not any(k in name for k in keys):
                continue
            if mesh and (
                name.startswith(("anim_", "m_", "mi_", "t_", "abp_", "sm_"))
                and suffix == ".uasset"
                or any(k in name for k in ("mask", "normal", "anim", "blend", "rom"))
            ):
                continue
            if not mesh and not any(
                k in name for k in (("muscl", "msl") if role == "muscle_mask" else ("skel",))
            ):
                continue
            if mesh and suffix == ".uasset":
                with p.open("rb") as f:
                    header = f.read(65536)
                if b"\x0d\0\0\0SkeletalMesh\0" not in header:
                    continue
            rank = (
                "emil" not in str(p).lower(),
                "upper" in name or "coarse" in name or "top" in name,
                "full" not in name,
                ext.index(suffix),
                len(name),
            )
            candidates.append((rank, p))
        if not candidates:
            raise ValueError(f"No Emil {role} found in {root}")
        _, src = min(candidates)
        if src.suffix.lower() in (".uasset", ".fbx"):
            dst = tmp / ("emil_" + role + ext[0])
            jobs[src] = dst
            src = dst
        result.append(src)
    if jobs:
        export_raw(root, jobs, tmp)
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, required=True)
    parser.add_argument("--out", type=Path, default=Path("/home/tzbk/code/mirai/bin/emil-anatomy"))
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.out) as work:
        tmp = Path(work).resolve()
        files = discover(args.source.resolve(), tmp)
        target = tmp / "emil_anatomy.bin"
        with target.open("wb") as f:
            f.write(struct.pack("<4sI", b"EMIL", 1))
            for i, path in enumerate(files[:3]):
                bake_mesh(f, path, i == 0)
        for src, name in zip(files[3:], ("emil_muscle_mask.png", "emil_skel_normal.png")):
            with Image.open(src) as im:
                im.save(args.out / name)
        target.replace(args.out / target.name)


if __name__ == "__main__":
    main()
