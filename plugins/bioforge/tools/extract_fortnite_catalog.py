# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "scipy", "pillow"]
# ///
"""Build BioForge's Fortnite Character_Bank (BFCH v1 & v2) from real Fortnite Paks via ue5parse,
or pack a pre-registered JSON fixture (--source) for unit tests.
"""
import argparse
import glob
import json
import struct
import subprocess
from pathlib import Path

import numpy as np
from PIL import Image
from scipy.spatial import cKDTree

DEFAULT_PAKS = Path("/home/tzbk/Games/Fortnite/FortniteGame/Content/Paks")
DEFAULT_UE5PARSE = Path("/home/tzbk/code/UE5Parse/bin/ue5parse.exe")
DEFAULT_PROFILE = Path("/home/tzbk/code/UE5Parse/profiles/fortnite.json")

CHAR2026_HEADS = [
    ("F_MED_BlinksOuter", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Female/Medium/Heads/F_MED_BlinksOuter_Head/Meshes/F_MED_BlinksOuter_Head"),
    ("F_MED_GardenTidyFur", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Female/Medium/Heads/F_MED_GardenTidyFur_Head/Meshes/F_MED_GardenTidyFur_Head"),
    ("F_MED_UnmixedMocha", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Female/Medium/Heads/F_MED_UnmixedMocha_Head/Meshes/F_MED_UnmixedMocha_Head"),
    ("M_MED_AptlyGoose", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Heads/M_MED_AptlyGoose_Head/Meshes/M_MED_AptlyGoose_Head"),
    ("M_MED_OuchBonus", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Heads/M_MED_OuchBonus_Head/Meshes/M_MED_OuchBonus_Head"),
    ("M_MED_PsychicAioli", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Heads/M_MED_PsychicAioli_Head/Meshes/M_MED_PsychicAioli_Head"),
    ("M_MED_TrapsOven", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Heads/M_MED_TrapsOven_Head/Meshes/M_MED_TrapsOven_Head"),
    ("M_MED_YachtApricot", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Heads/M_MED_YachtApricot_Head/Meshes/M_MED_YachtApricot_Head"),
    ("M_MED_ZoneOlive", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Heads/M_MED_ZoneOlive_Head/Meshes/M_MED_ZoneOlive_Head"),
]

CHAR2026_HAIRS = [
    ("F_BlinksOuter_Hair", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Female/Medium/Bodies/F_MED_BlinksOuter/Meshes/Parts/F_MED_BlinksOuter_FaceAcc", "BlinksOuter"),
    ("M_AptlyGoose_Hair", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_AptlyGoose_Hair/Meshes/Parts/M_MED_AptlyGoose_Hair_FaceAcc", "AptlyGoose"),
    ("M_PsychicAioli_Hair", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_PsychicAioli_FlumeHair/Meshes/Parts/M_MED_PsychicAioli_FlumeHair_FaceAcc", "PsychicAioli"),
    ("M_OuchBonus_Hair", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_OuchBonus/Meshes/Parts/M_MED_OuchBonus_FaceAcc", "OuchBonus"),
    ("M_TrapsOven_Hair", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_TrapsOven/Meshes/Parts/M_MED_TrapsOven_FaceAcc", "TrapsOven"),
    ("M_YachtApricot_Hair", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_YachtApricot/Meshes/Parts/M_MED_YachtApricot_FaceAcc", "YachtApricot"),
    ("M_ZoneOlive_Hair", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_ZoneOlive/Meshes/Parts/M_MED_ZoneOlive_FaceAcc", "ZoneOlive"),
]

CHAR2026_BODIES = [
    ("F_BlinksOuter_Body", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Female/Medium/Bodies/F_MED_BlinksOuter/Meshes/F_MED_BlinksOuter", "BlinksOuter"),
    ("F_UnmixedMocha_Body", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Female/Medium/Bodies/F_MED_UnmixedMocha/Meshes/F_MED_UnmixedMocha", "UnmixedMocha"),
    ("M_AptlyGoose_Body", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_AptlyGoose/Meshes/M_MED_AptlyGoose", "AptlyGoose"),
    ("M_OuchBonus_Body", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_OuchBonus/Meshes/M_MED_OuchBonus", "OuchBonus"),
    ("M_PsychicAioli_Body", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_PsychicAioli/Meshes/M_MED_PsychicAioli", "PsychicAioli"),
    ("M_YachtApricot_Body", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_YachtApricot/Meshes/M_MED_YachtApricot", "YachtApricot"),
    ("M_ZoneOlive_Body", "FortniteGame/Plugins/GameFeatures/BRCosmetics/Content/Characters/Player/Male/Medium/Bodies/M_MED_ZoneOlive/Meshes/M_MED_ZoneOlive", "ZoneOlive"),
]


def require(ok, message):
    if not ok:
        raise ValueError(message)


def encode(value):
    data = value.encode("utf8")
    require(0 < len(data) <= 4096 and b"\0" not in data, "invalid name or path")
    return struct.pack("<I", len(data)) + data


def pack(source):
    heads = np.asarray(source["heads"], dtype="<f4")
    masks = np.asarray(source["masks"], dtype="<f4")
    h, n, dim = heads.shape
    require(1 <= h <= 64 and 3 <= n <= 500000 and dim == 3, "invalid head dimensions")
    require(np.all(abs(heads) <= 100), "invalid head coordinates")
    require(masks.shape == (n, 6) and np.all(masks >= 0)
            and np.all(masks.sum(axis=1) <= 1.00001), "invalid regional partition")
    parts = source["parts"]
    kinds = ["head", "hair", "body", "eyes", "teeth", "lashes"]
    require(1 <= len(parts) <= 256 and parts[0]["kind"] == "head", "missing head")
    bones = {}
    for part in parts:
        for bone in part["bones"]:
            key = bone["name"]
            if key not in bones:
                bones[key] = bone
    require(1 <= len(bones) <= 2048, "invalid skeleton size")
    ids = {}
    version = int(source.get("version", 1))
    bank = bytearray(struct.pack("<4s5I", b"BFCH", version, h, n, len(bones), len(parts)))
    x = heads.reshape(h, -1).astype(np.float64)
    x -= x.mean(axis=0)
    values, axes = np.linalg.eigh(x @ x.T)
    axes[:, values <= max(values[-1], 1e-30) * 1e-12] = 0
    bank += heads.tobytes() + masks.tobytes() + axes[:, ::-1].astype("<f4").tobytes()
    for name, bone in bones.items():
        parent = bone["parent"]
        require((parent is None) == (not ids), f"expected one root, parents first ({name} -> {parent})")
        anchor = bone.get("anchor", -1)
        require(-1 <= anchor < n and len(bone["bind"]) == 12
                and all(abs(v) <= 100 for v in bone["bind"]), "invalid bind")
        bank += encode(name) + struct.pack("<ii12f", -1 if parent is None else ids[parent],
                                           anchor, *bone["bind"])
        ids[name] = len(ids)
    for index, part in enumerate(parts):
        kind = kinds.index(part["kind"])
        if version == 1:
            require(kind <= 2, "BFCH v1 supports only head/hair/body")
        verts, tris = part["vertices"], part["triangles"]
        v_count = len(verts["positions"]) if isinstance(verts, dict) else len(verts)
        require((kind == 0) == (index == 0), "expected one head template")
        require(3 <= v_count <= 500000 and 1 <= len(tris) <= 1000000, "invalid mesh")
        if index == 0:
            v_pos0 = np.asarray(verts["positions"], dtype="<f4") if isinstance(verts, dict) else np.float32([v["position"] for v in verts])
            require(np.allclose(heads[0], v_pos0, atol=1e-6), "template differs from first head")
        bank += struct.pack("<III", kind, v_count, len(tris))
        for field in ("name", "albedo", "normal", "orm"):
            bank += encode(part[field])
        if isinstance(verts, dict):
            # Fast numpy array path for real extracted meshes
            pos = np.asarray(verts["positions"], dtype="<f4")
            uv = np.asarray(verts["uvs"], dtype="<f4")
            j_idx = np.asarray(verts["joints"], dtype="<u2")
            w_val = np.asarray(verts["weights"], dtype="<f4")
            rec = np.empty(len(pos), dtype=[
                ("pos", "<f4", (3,)), ("uv", "<f4", (2,)),
                ("joints", "<u2", (8,)), ("weights", "<f4", (8,)),
            ])
            rec["pos"] = pos
            rec["uv"] = uv
            rec["joints"] = j_idx
            rec["weights"] = w_val
            bank += rec.tobytes()
            bank += np.asarray(tris, dtype="<u4").tobytes()
        else:
            for vertex in verts:
                skin = vertex["skin"]
                pad = 8 - len(skin)
                require(pad >= 0 and all(w >= 0 for w in skin.values())
                        and abs(sum(skin.values()) - 1) <= 1e-5, "invalid skin")
                pos, uv = vertex["position"], vertex["uv"]
                require(len(pos) == 3 and len(uv) == 2 and all(abs(v) <= 100 for v in pos)
                        and all(abs(v) <= 8 for v in uv), "invalid vertex")
                bank += struct.pack("<5f8H8f", *pos, *uv, *(ids[k] for k in skin),
                                    *([0] * pad), *skin.values(), *([0] * pad))
            for tri in tris:
                require(len(tri) == 3 and all(0 <= i < len(verts) for i in tri), "invalid face")
                bank += struct.pack("<3I", *tri)
    if version >= 2:
        head_tex = source.get("head_textures", [])
        bank += struct.pack("<I", len(head_tex))
        for ht in head_tex:
            for field in ("name", "albedo", "normal", "orm", "eye_albedo"):
                bank += encode(ht[field])
    return bank


def read_glb(path: Path):
    raw = path.read_bytes()
    magic, _, _ = struct.unpack_from("<III", raw, 0)
    require(magic == 0x46546C67, f"not a GLB: {path}")
    jlen, _ = struct.unpack_from("<II", raw, 12)
    gltf = json.loads(raw[20:20 + jlen])
    blen, _ = struct.unpack_from("<II", raw, 20 + jlen)
    blob = memoryview(raw)[28 + jlen:28 + jlen + blen]
    return gltf, blob


def read_accessor(gltf, blob, acc_idx):
    acc = gltf["accessors"][acc_idx]
    bv = gltf["bufferViews"][acc["bufferView"]]
    comp_map = {5120: (np.int8, 1), 5121: (np.uint8, 1), 5122: (np.int16, 2),
                5123: (np.uint16, 2), 5125: (np.uint32, 4), 5126: (np.float32, 4)}
    type_cols = {"SCALAR": 1, "VEC2": 2, "VEC3": 3, "VEC4": 4, "MAT4": 16}
    dt, cbytes = comp_map[acc["componentType"]]
    cols = type_cols[acc["type"]]
    item_bytes = cbytes * cols
    stride = bv.get("byteStride", item_bytes)
    off = bv.get("byteOffset", 0) + acc.get("byteOffset", 0)
    arr = np.ndarray((acc["count"], cols), dtype=dt, buffer=blob, offset=off,
                     strides=(stride, cbytes)).copy()
    if acc.get("normalized") and dt == np.uint8:
        arr = arr.astype(np.float32) / 255.0
    elif acc.get("normalized") and dt == np.uint16:
        arr = arr.astype(np.float32) / 65535.0
    return arr


def quat_to_mat3(q):
    x, y, z, w = q
    return np.array([
        [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
        [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
        [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)],
    ], dtype=np.float64)


def gltf_world_nodes(gltf):
    nodes = gltf.get("nodes", [])
    parents = [-1] * len(nodes)
    for idx, n in enumerate(nodes):
        for ch in n.get("children", []):
            parents[ch] = idx
    world = [None] * len(nodes)

    def solve(i):
        if world[i] is not None:
            return world[i]
        n = nodes[i]
        if "matrix" in n:
            m = np.array(n["matrix"], dtype=np.float64).reshape(4, 4).T
        else:
            m = np.eye(4, dtype=np.float64)
            if "rotation" in n:
                m[:3, :3] = quat_to_mat3(n["rotation"])
            if "scale" in n:
                m[:3, :3] *= np.array(n["scale"], dtype=np.float64)
            if "translation" in n:
                m[:3, 3] = n["translation"]
        if parents[i] >= 0:
            m = solve(parents[i]) @ m
        world[i] = m
        return m

    for i in range(len(nodes)):
        solve(i)
    return parents, world


# glTF (+Y up, +Z forward) -> Mirai ENGINE_SPACE (+Y up, +X right, -Z forward): 180-deg turn about +Y (det=+1).
ENGINE_FRONT = np.array([-1.0, 1.0, -1.0], dtype=np.float32)
ENGINE_BASIS4 = np.diag([-1.0, 1.0, -1.0, 1.0])


def extract_prim_skin8(gltf, blob, prim, joint_remap, to_engine_space=True):
    pos = read_accessor(gltf, blob, prim["attributes"]["POSITION"]).astype(np.float32)
    if to_engine_space:
        pos = pos * ENGINE_FRONT
    uv = np.clip(read_accessor(gltf, blob, prim["attributes"]["TEXCOORD_0"]).astype(np.float32), -7.99, 7.99)
    n = len(pos)
    j0 = read_accessor(gltf, blob, prim["attributes"]["JOINTS_0"]).astype(np.uint16)
    w0 = read_accessor(gltf, blob, prim["attributes"]["WEIGHTS_0"]).astype(np.float32)
    if w0.max() > 1.5:
        w0 /= 255.0
    if "JOINTS_1" in prim["attributes"] and "WEIGHTS_1" in prim["attributes"]:
        j1 = read_accessor(gltf, blob, prim["attributes"]["JOINTS_1"]).astype(np.uint16)
        w1 = read_accessor(gltf, blob, prim["attributes"]["WEIGHTS_1"]).astype(np.float32)
        if w1.max() > 1.5:
            w1 /= 255.0
        j8 = np.concatenate([j0, j1], axis=1)
        w8 = np.concatenate([w0, w1], axis=1)
    else:
        j8 = np.pad(j0, ((0, 0), (0, 4)))
        w8 = np.pad(w0, ((0, 0), (0, 4)))
    w8 = np.maximum(w8, 0.0)
    sums = w8.sum(axis=1, keepdims=True)
    bad = (sums[:, 0] <= 1e-6)
    w8[bad, 0] = 1.0
    sums[bad, 0] = 1.0
    w8 /= sums
    j8_mapped = joint_remap[j8]
    j8_mapped[w8 == 0] = 0
    tris = read_accessor(gltf, blob, prim["indices"]).reshape(-1, 3).astype(np.uint32)
    return pos, uv, j8_mapped, w8, tris


def compute_face_region_masks(pos: np.ndarray) -> np.ndarray:
    """6 smooth anatomical facial region weights [eyes, nose, mouth, jaw, cheeks, cranium] summing <= 1."""
    # Canonical Char2026 head bounds: x in [-0.081, 0.081], y in [1.361, 1.652], z in [-0.095, 0.089] (+Z front)
    ax = np.abs(pos[:, 0])
    y = pos[:, 1]
    z = pos[:, 2]

    def gauss(cx, cy, cz, sx, sy, sz):
        return np.exp(-0.5 * (((ax - cx) / sx) ** 2 + ((y - cy) / sy) ** 2 + ((z - cz) / sz) ** 2))

    eyes = gauss(0.032, 1.545, 0.060, 0.024, 0.018, 0.028)
    nose = gauss(0.000, 1.522, 0.078, 0.018, 0.022, 0.026)
    mouth = gauss(0.000, 1.484, 0.068, 0.026, 0.016, 0.025)
    jaw = gauss(0.035, 1.448, 0.035, 0.045, 0.028, 0.048) * (y < 1.495)
    cheeks = gauss(0.048, 1.515, 0.048, 0.026, 0.025, 0.034)
    cranium = np.clip((y - 1.565) / 0.055, 0.0, 1.0) + 0.5 * np.clip((-0.01 - z) / 0.06, 0.0, 1.0) * (y > 1.45)

    raw = np.stack([eyes, nose, mouth, jaw, cheeks, cranium], axis=1).astype(np.float32)
    neck_fade = np.clip((y - 1.415) / 0.030, 0.0, 1.0)[:, None]
    raw *= neck_fade
    s = raw.sum(axis=1, keepdims=True)
    over = s > 0.9999
    raw = np.where(over, raw / np.maximum(s, 1e-6) * 0.9999, raw)
    return raw.astype(np.float32)


def convert_srmo_to_orm(srmo_path: Path, out_path: Path, is_smr: bool = False, is_skin: bool = False):
    im = Image.open(srmo_path).convert("RGBA")
    arr = np.array(im, dtype=np.uint8)
    orm = np.empty_like(arr)
    if is_smr:
        # _S (SMR): R=Spec, G=Metallic, B=Roughness
        rgh = arr[:, :, 2].astype(np.float32)
        met = arr[:, :, 1]
    else:
        # _SRMO: R=Spec, G=Roughness, B=Metallic, A=AO
        rgh = arr[:, :, 1].astype(np.float32)
        met = arr[:, :, 2]
    ao = arr[:, :, 3] if not is_smr else np.full_like(met, 255)
    orm[:, :, 0] = ao if ao.mean() > 8 else 255
    if is_skin:
        # UE5 M_MED_Master_Head remaps skin roughness mask into grounded stylized satin-matte [0.48..0.70]
        orm[:, :, 1] = np.clip(122.0 + 0.35 * rgh, 118, 195).astype(np.uint8)
        orm[:, :, 2] = 0
    else:
        # Preserve metallic buckles/weapons while keeping non-metallic fabric/hair grounded stylized (>= 0.38)
        non_metal = met < 110
        floored = np.maximum(rgh, 98.0)
        orm[:, :, 1] = np.where(non_metal, floored, np.maximum(rgh, 45.0)).astype(np.uint8)
        orm[:, :, 2] = met
    orm[:, :, 3] = 255
    Image.fromarray(orm, mode="RGBA").save(out_path)


def compose_eye_texture(sclera_path: Path, iris_path: Path, out_path: Path):
    if out_path.is_file():
        return
    size = 512
    sclera = np.array(Image.open(sclera_path).convert("RGB").resize((size, size), Image.Resampling.BILINEAR), dtype=np.float32)
    iris = np.array(Image.open(iris_path).convert("RGB").resize((size, size), Image.Resampling.BILINEAR), dtype=np.float32)
    yy, xx = np.mgrid[0:size, 0:size]
    u = (xx + 0.5) / size
    v = (yy + 0.5) / size
    # Pupil sits at UV=(0.485, 0.495) with radius ~0.215
    cx, cy, rad = 0.485, 0.495, 0.215
    dx = (u - cx) / rad
    dy = (v - cy) / rad
    r = np.sqrt(dx * dx + dy * dy)
    iu = np.clip((dx * 0.5 + 0.5) * (size - 1), 0, size - 1).astype(np.int32)
    iv = np.clip((dy * 0.5 + 0.5) * (size - 1), 0, size - 1).astype(np.int32)
    iris_sample = iris[iv, iu]
    limbus = np.clip(1.0 - np.abs(r - 0.94) / 0.10, 0.0, 1.0) * 0.45
    alpha = np.clip((1.02 - r) / 0.08, 0.0, 1.0)[..., None]
    comp = sclera * (1.0 - alpha) + iris_sample * alpha
    comp *= (1.0 - limbus[..., None])
    out = np.concatenate([np.clip(comp, 0, 255).astype(np.uint8), np.full((size, size, 1), 255, dtype=np.uint8)], axis=2)
    Image.fromarray(out, mode="RGBA").save(out_path)


def build_lash_texture(mask_path: Path, out_path: Path):
    if out_path.is_file():
        return
    im = Image.open(mask_path).convert("RGBA")
    arr = np.array(im, dtype=np.uint8)
    mask = arr[:, :, 0]
    out = np.zeros_like(arr)
    out[:, :, 0] = 24
    out[:, :, 1] = 19
    out[:, :, 2] = 17
    out[:, :, 3] = np.clip(mask.astype(np.int32) * 2, 0, 255).astype(np.uint8)
    Image.fromarray(out, mode="RGBA").save(out_path)


def find_tex(mat_dir: Path, patterns: list[str]) -> Path | None:
    for pat in patterns:
        hits = sorted(mat_dir.glob(pat))
        if hits:
            return hits[0]
    return None


def make_flat_png(path: Path, rgba: tuple[int, int, int, int]):
    if not path.is_file():
        Image.new("RGBA", (16, 16), rgba).save(path)


def extract_real_fortnite(out_dir: Path, paks: Path, ue5parse: Path, profile: Path):
    raw_heads = out_dir / "raw/dna_heads"
    raw_parts = out_dir / "raw/char2026_parts"
    raw_mats = out_dir / "raw/char2026_mats"
    tex_out = out_dir / "textures"
    for d in (raw_heads, raw_parts, raw_mats, tex_out):
        d.mkdir(parents=True, exist_ok=True)

    missing_heads = [pkg for _, pkg in CHAR2026_HEADS if not list(raw_heads.glob(f"**/{Path(pkg).name}.glb"))]
    if missing_heads:
        subprocess.run([str(ue5parse), "mesh", *missing_heads, "--out", str(raw_heads),
                        "--profile", str(profile), "--paks", str(paks)], check=True)

    part_pkgs = [pkg for _, pkg, _ in CHAR2026_HAIRS] + [pkg for _, pkg, _ in CHAR2026_BODIES]
    missing_parts = [pkg for pkg in part_pkgs if not list(raw_parts.glob(f"**/{Path(pkg).name}.glb"))]
    if missing_parts:
        subprocess.run([str(ue5parse), "mesh", *missing_parts, "--out", str(raw_parts),
                        "--profile", str(profile), "--paks", str(paks)], check=True)

    flat_n = tex_out / "flat_normal.png"
    flat_orm = tex_out / "flat_orm.png"
    eye_orm = tex_out / "eye_orm.png"
    make_flat_png(flat_n, (128, 128, 255, 255))
    make_flat_png(flat_orm, (255, 140, 0, 255))
    make_flat_png(eye_orm, (255, 18, 0, 255))

    # Build unified parent-first bone table across canonical head + all hairs + all bodies
    all_glbs = []
    head_glbs = [sorted(raw_heads.glob(f"**/{Path(pkg).name}.glb"))[0] for _, pkg in CHAR2026_HEADS]
    hair_glbs = [(label, tag, sorted(raw_parts.glob(f"**/{Path(pkg).name}.glb"))[0]) for label, pkg, tag in CHAR2026_HAIRS]
    body_glbs = [(label, tag, sorted(raw_parts.glob(f"**/{Path(pkg).name}.glb"))[0]) for label, pkg, tag in CHAR2026_BODIES]
    all_glbs.extend(head_glbs)
    all_glbs.extend([p for _, _, p in hair_glbs])
    all_glbs.extend([p for _, _, p in body_glbs])

    bone_dict = {}  # name -> {"parent": str|None, "bind": [12 floats]}

    def register_skeleton(gltf):
        if not gltf.get("skins"):
            return
        parents, world = gltf_world_nodes(gltf)
        nodes = gltf["nodes"]
        skin_set = set(gltf["skins"][0]["joints"])
        # Walk in topological node order from roots
        visited = set()

        def add_node(ni):
            if ni in visited:
                return
            pi = parents[ni]
            p_name = None
            curr = pi
            while curr >= 0:
                cname = nodes[curr].get("name", f"node_{curr}")
                if curr in skin_set or cname in bone_dict:
                    add_node(curr)
                    p_name = cname
                    break
                curr = parents[curr]
            visited.add(ni)
            name = nodes[ni].get("name", f"node_{ni}")
            if ni not in skin_set and name not in bone_dict and name != "root":
                return
            if name not in bone_dict:
                if bone_dict and p_name is None:
                    p_name = "root"
                m4 = ENGINE_BASIS4 @ world[ni] @ ENGINE_BASIS4
                m = m4[:3, :4].reshape(-1).astype(np.float32).tolist()
                bone_dict[name] = {"name": name, "parent": p_name, "bind": m, "anchor": -1}

        # Ensure 'root' is first
        for ni, n in enumerate(nodes):
            if n.get("name") == "root":
                add_node(ni)
                break
        for ji in gltf["skins"][0]["joints"]:
            add_node(ji)

    # Register base body + base head first so core Epic hierarchy leads cleanly
    b0_gltf, _ = read_glb(body_glbs[0][2])
    register_skeleton(b0_gltf)
    h0_gltf, h0_blob = read_glb(head_glbs[0])
    register_skeleton(h0_gltf)
    for gp in all_glbs:
        g, _ = read_glb(gp)
        register_skeleton(g)

    # Topological sort bones so every parent appears strictly before child
    ordered_bones = []
    placed = set()
    while len(ordered_bones) < len(bone_dict):
        progressed = False
        for name, b in bone_dict.items():
            if name in placed:
                continue
            if b["parent"] is None or b["parent"] in placed:
                ordered_bones.append(b)
                placed.add(name)
                progressed = True
        if not progressed:
            # Attach any cycle/orphan to root
            for name, b in bone_dict.items():
                if name not in placed:
                    b["parent"] = ordered_bones[0]["name"]
                    ordered_bones.append(b)
                    placed.add(name)
                    break

    bone_id_map = {b["name"]: idx for idx, b in enumerate(ordered_bones)}

    def make_joint_remap(gltf):
        sk = gltf["skins"][0]["joints"]
        return np.array([bone_id_map[gltf["nodes"][ji].get("name", f"node_{ji}")] for ji in sk], dtype=np.uint16)

    # Canonical head = head_glbs[0] (F_MED_BlinksOuter_Head, 5470 tris, 3021 verts)
    h0_remap = make_joint_remap(h0_gltf)
    h0_prims = h0_gltf["meshes"][0]["primitives"]
    head_prim = [pr for pr in h0_prims if h0_gltf["accessors"][pr["indices"]]["count"] // 3 == 5470][0]
    base_pos_gltf, _, _, _, _ = extract_prim_skin8(h0_gltf, h0_blob, head_prim, h0_remap, to_engine_space=False)
    base_pos, base_uv, base_j8, base_w8, base_tris = extract_prim_skin8(h0_gltf, h0_blob, head_prim, h0_remap, to_engine_space=True)

    # Anchor facial bones (`FACIAL_*`) to their nearest canonical head vertex for RigMorph relocation
    head_tree = cKDTree(base_pos)
    for b in ordered_bones:
        if b["name"].startswith("FACIAL_"):
            bpos = np.array([b["bind"][3], b["bind"][7], b["bind"][11]], dtype=np.float32)
            dist, vi = head_tree.query(bpos)
            if dist < 0.12:
                b["anchor"] = int(vi)

    # Register all 9 Char2026 Male & Female Fortnite heads by exact 1/2048 UV correspondence
    registered_heads = [base_pos]
    head_tex_entries = []

    for h_name, _ in CHAR2026_HEADS:
        short = h_name.split("_", 2)[-1]  # e.g. BlinksOuter, PsychicAioli
        albedo_src = find_tex(raw_mats, [f"T_*{short}*Head*_D.png", "T_BlinksOuter_Head_D.png"])
        normal_src = find_tex(raw_mats, [f"T_*{short}*Head*_N.png", "T_BlinksOuter_Head_N.png"])
        srmo_src = find_tex(raw_mats, [f"T_*{short}*Head*_SRMO.png", f"T_*{short}*Head*_S.png"])
        orm_dst = tex_out / f"{short}_Head_ORM.png"
        if srmo_src:
            convert_srmo_to_orm(srmo_src, orm_dst, is_smr=srmo_src.name.endswith("_S.png"), is_skin=True)
        else:
            orm_dst = flat_orm

        sclera_src = find_tex(raw_mats, [f"T_*{short}*Sclera_D*.png", "T_*BlinksOuter*Sclera_D*.png"])
        iris_src = find_tex(raw_mats, [f"T_*{short}*Iris_D*.png", "T_*BlinksOuter*Iris_D*.png"])
        eye_dst = tex_out / f"{short}_Eye_D.png"
        compose_eye_texture(sclera_src, iris_src, eye_dst)

        head_tex_entries.append({
            "name": h_name,
            "albedo": str(albedo_src.resolve()),
            "normal": str((normal_src or flat_n).resolve()),
            "orm": str(orm_dst.resolve()),
            "eye_albedo": str(eye_dst.resolve()),
        })

    for gp in head_glbs[1:]:
        g, blob = read_glb(gp)
        hp = [pr for pr in g["meshes"][0]["primitives"] if g["accessors"][pr["indices"]]["count"] // 3 == 5470][0]
        pos = read_accessor(g, blob, hp["attributes"]["POSITION"]).astype(np.float32) * ENGINE_FRONT
        uv = read_accessor(g, blob, hp["attributes"]["TEXCOORD_0"]).astype(np.float32)
        _, idx = cKDTree(uv).query(base_uv)
        registered_heads.append(pos[idx])

    masks = compute_face_region_masks(base_pos_gltf)

    parts = [{
        "kind": "head",
        "name": CHAR2026_HEADS[0][0],
        "albedo": head_tex_entries[0]["albedo"],
        "normal": head_tex_entries[0]["normal"],
        "orm": head_tex_entries[0]["orm"],
        "bones": ordered_bones,
        "vertices": {"positions": base_pos, "uvs": base_uv, "joints": base_j8, "weights": base_w8},
        "triangles": base_tris,
    }]

    # Extract canonical Eyes (UDIM 0..1), Teeth (UDIM 1..2), and Eyelashes from canonical head
    for pr in h0_prims:
        mname = h0_gltf["materials"][pr["material"]]["name"]
        if "EyesTeeth" in mname or "EyeTeeth" in mname:
            epos, euv, ej8, ew8, etris = extract_prim_skin8(h0_gltf, h0_blob, pr, h0_remap)
            is_eye_v = euv[:, 0] < 1.0
            for sub_kind, vmask in (("eyes", is_eye_v), ("teeth", ~is_eye_v)):
                tmask = vmask[etris[:, 0]] & vmask[etris[:, 1]] & vmask[etris[:, 2]]
                sub_tris = etris[tmask]
                used = np.unique(sub_tris)
                remap_v = np.zeros(len(epos), dtype=np.uint32)
                remap_v[used] = np.arange(len(used), dtype=np.uint32)
                sub_uv = euv[used].copy()
                if sub_kind == "teeth":
                    sub_uv[:, 0] -= 1.0
                    t_d = find_tex(raw_mats, ["T_*BlinksOuter*Teeth_D*.png"])
                    t_n = find_tex(raw_mats, ["T_*BlinksOuter*Teeth_N*.png"])
                    t_srmo = find_tex(raw_mats, ["T_*BlinksOuter*Teeth_SRMO*.png"])
                    t_orm = tex_out / "Char2026_Teeth_ORM.png"
                    if t_srmo:
                        convert_srmo_to_orm(t_srmo, t_orm)
                    else:
                        t_orm = flat_orm
                    alb, nrm, orm = str(t_d.resolve()), str((t_n or flat_n).resolve()), str(t_orm.resolve())
                else:
                    alb = head_tex_entries[0]["eye_albedo"]
                    nrm = str(flat_n.resolve())
                    orm = str(eye_orm.resolve())
                parts.append({
                    "kind": sub_kind,
                    "name": f"Char2026_{sub_kind}",
                    "albedo": alb, "normal": nrm, "orm": orm,
                    "bones": [],
                    "vertices": {"positions": epos[used], "uvs": sub_uv, "joints": ej8[used], "weights": ew8[used]},
                    "triangles": remap_v[sub_tris],
                })
        elif "Eyelash" in mname:
            lpos, luv, lj8, lw8, ltris = extract_prim_skin8(h0_gltf, h0_blob, pr, h0_remap)
            luv_wrapped = luv - np.floor(luv)
            lash_src = find_tex(raw_mats, ["T_Eyelash_F_MedFull_Real.png", "T_*Eyelash*_D.png"])
            lash_dst = tex_out / "Char2026_Eyelashes_RGBA.png"
            build_lash_texture(lash_src, lash_dst)
            parts.append({
                "kind": "lashes",
                "name": "Char2026_lashes",
                "albedo": str(lash_dst.resolve()),
                "normal": str(flat_n.resolve()),
                "orm": str(flat_orm.resolve()),
                "bones": [],
                "vertices": {"positions": lpos, "uvs": luv_wrapped, "joints": lj8, "weights": lw8},
                "triangles": ltris,
            })

    # Real sculpted Char2026 Hair meshes (FaceAcc)
    for label, tag, gp in hair_glbs:
        g, blob = read_glb(gp)
        jremap = make_joint_remap(g)
        pr = g["meshes"][0]["primitives"][0]
        pos, uv, j8, w8, tris = extract_prim_skin8(g, blob, pr, jremap)
        alb = find_tex(raw_mats, [f"T_*{tag}*FaceAcc_D.png", "T_BlinksOuter_FaceAcc_D.png"])
        nrm = find_tex(raw_mats, [f"T_*{tag}*FaceAcc_N.png", "T_BlinksOuter_FaceAcc_N.png"])
        srmo = find_tex(raw_mats, [f"T_*{tag}*FaceAcc_SRMO.png", f"T_*{tag}*FaceAcc_S.png"])
        orm = tex_out / f"{label}_ORM.png"
        if srmo:
            convert_srmo_to_orm(srmo, orm, is_smr=srmo.name.endswith("_S.png"))
        else:
            orm = flat_orm
        parts.append({
            "kind": "hair",
            "name": label,
            "albedo": str(alb.resolve()),
            "normal": str((nrm or flat_n).resolve()),
            "orm": str(orm.resolve()),
            "bones": [],
            "vertices": {"positions": pos, "uvs": uv, "joints": j8, "weights": w8},
            "triangles": tris,
        })

    # Real Char2026 Body / Outfit meshes
    for label, tag, gp in body_glbs:
        g, blob = read_glb(gp)
        jremap = make_joint_remap(g)
        # Merge primitives using the primary body material
        p_list, uv_list, j_list, w_list, t_list = [], [], [], [], []
        v_off = 0
        for pr in g["meshes"][0]["primitives"]:
            mname = g["materials"][pr["material"]]["name"] if g.get("materials") else ""
            if "Overlay" in mname or "Outline" in mname:
                continue
            pos, uv, j8, w8, tris = extract_prim_skin8(g, blob, pr, jremap)
            p_list.append(pos)
            uv_list.append(uv)
            j_list.append(j8)
            w_list.append(w8)
            t_list.append(tris + v_off)
            v_off += len(pos)
        pos = np.concatenate(p_list, axis=0)
        uv = np.concatenate(uv_list, axis=0)
        j8 = np.concatenate(j_list, axis=0)
        w8 = np.concatenate(w_list, axis=0)
        tris = np.concatenate(t_list, axis=0)
        alb = find_tex(raw_mats, [f"T_*{tag}*Body_D.png", "T_BlinksOuter_Body_D.png"])
        nrm = find_tex(raw_mats, [f"T_*{tag}*Body_N.png", "T_BlinksOuter_Body_N.png"])
        srmo = find_tex(raw_mats, [f"T_*{tag}*Body_SRMO.png", f"T_*{tag}*Body_S.png"])
        orm = tex_out / f"{label}_ORM.png"
        if srmo:
            convert_srmo_to_orm(srmo, orm, is_smr=srmo.name.endswith("_S.png"))
        else:
            orm = flat_orm
        parts.append({
            "kind": "body",
            "name": label,
            "albedo": str(alb.resolve()),
            "normal": str((nrm or flat_n).resolve()),
            "orm": str(orm.resolve()),
            "bones": [],
            "vertices": {"positions": pos, "uvs": uv, "joints": j8, "weights": w8},
            "triangles": tris,
        })

    source = {
        "version": 2,
        "heads": np.stack(registered_heads, axis=0),
        "masks": masks,
        "parts": parts,
        "head_textures": head_tex_entries,
    }
    bank = pack(source)
    (out_dir / "fortnite_bank.bin").write_bytes(bank)
    manifest = {
        "version": 2,
        "heads": [h for h, _ in CHAR2026_HEADS],
        "head_vertices": int(len(base_pos)),
        "head_triangles": int(len(base_tris)),
        "bones": len(ordered_bones),
        "parts": [{k: p[k] for k in ("kind", "name", "albedo", "normal", "orm")} for p in parts],
    }
    (out_dir / "catalog.json").write_text(json.dumps(manifest, indent=2) + "\n")
    print(f"Packed BFCH v2: {len(CHAR2026_HEADS)} real Char2026 heads ({len(base_pos)} verts, {len(base_tris)} tris), "
          f"{len(CHAR2026_HAIRS)} sculpted hairs, {len(CHAR2026_BODIES)} outfits, {len(ordered_bones)} bones -> "
          f"{out_dir / 'fortnite_bank.bin'} ({len(bank) / (1024 * 1024):.1f} MiB)")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source", type=Path, help="Pack a pre-registered JSON fixture (unit tests)")
    parser.add_argument("--out", type=Path, default=Path("bin/fortnite-catalog"))
    parser.add_argument("--paks", type=Path, default=DEFAULT_PAKS)
    parser.add_argument("--ue5parse", type=Path, default=DEFAULT_UE5PARSE)
    parser.add_argument("--profile", type=Path, default=DEFAULT_PROFILE)
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    if args.source is not None:
        source = json.loads(args.source.read_text())
        bank = pack(source)
        (args.out / "fortnite_bank.bin").write_bytes(bank)
        manifest = dict(version=int(source.get("version", 1)), heads=len(source["heads"]),
                        vertices=len(source["masks"]),
                        parts=[{k: p[k] for k in ("kind", "name", "albedo", "normal", "orm")}
                               for p in source["parts"]])
        (args.out / "catalog.json").write_text(json.dumps(manifest, indent=2) + "\n")
    else:
        extract_real_fortnite(args.out, args.paks, args.ue5parse, args.profile)


if __name__ == "__main__":
    main()
