# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "pillow", "scipy", "pypng", "opencv-python-headless"]
# ///
"""Bake local MetaHumanCharacter sources into a little-endian Grounded bank."""

import argparse
import re
import struct
import subprocess
import tempfile
from pathlib import Path
from types import SimpleNamespace

import cv2
import extract_metahuman_pure as mh
import numpy as np
from metahuman_study import facial_hair, scalp_fade, study_atlas
from PIL import Image
from scipy.spatial import cKDTree
from scipy.spatial.transform import Rotation

# Use the same UE compressed buffer reader and alpha mip build as the editor.
BANK_TOOL = """
package main
import "core:os"
import "core:strconv"
import "mirai:cook/textures"
import "project:plugins/unreal/editor/kraken"
import u "project:plugins/unreal/editor/package"

main :: proc() {
    data,err:=os.read_entire_file(os.args[1],context.allocator)
    assert(err==nil)
    if len(os.args)==3 {
        buffer,e:=u.compressed_buffer(data)
        assert(e.code==.None)
        decoder,ok:=kraken.decoder_make(context.allocator)
        assert(ok==nil)
        out:=make([]u8,buffer.raw_size)
        assert(u.compressed_buffer_decode(buffer,out,&decoder).code==.None)
        assert(os.write_entire_file(os.args[2],out)==nil)
        return
    }
    width,_:=strconv.parse_int(os.args[3])
    height,_:=strconv.parse_int(os.args[4])
    built,e:=textures.build(textures.rgba8(data,width,height),
        {alpha_coverage=0.33,encoding=.Uncompressed})
    assert(e==.None)
    defer textures.built_destroy(&built)
    out:[dynamic]u8
    for level in built.mips {append(&out,..level)}
    assert(os.write_entire_file(os.args[2],out[:])==nil)
}
"""


def bank_tool(tmp):
    src = tmp / "bank.odin"
    src.write_text(BANK_TOOL)
    engine = Path(__file__).resolve().parents[3]
    exe = tmp / "bank"
    attrs = re.search(
        r'CUSTOM_ATTRIBUTES :: "([^"]+)"',
        (engine / "cook/build/world.odin").read_text(),
    )[1]
    subprocess.run(
        [
            "odin",
            "build",
            src,
            "-file",
            f"-collection:project={tmp}",
            f"-collection:mirai={engine}",
            f"-collection:kai={engine}",
            f"-custom-attribute:{attrs}",
            f"-out:{exe}",
        ],
        check=True,
    )
    return exe


def preset(raw, tool, path):
    # Face state stores its 3x30705 calibration surface in column-major cm.
    blob = path.read_bytes()
    data = tool.parent / "state"
    pca = raw / "Face/IdentityTemplate/rig_calibration_models/geo_and_bindpose.pca"
    mean = np.fromfile(pca, "<f4", 30705 * 3, offset=20).reshape(-1, 3)
    start = 0
    while (start := blob.find(bytes.fromhex("b7756362"), start)) >= 0:
        size = struct.unpack_from(">Q", blob, start + 24)[0]
        if size < 64 or start + size > len(blob):
            raise ValueError("Invalid preset payload")
        data.write_bytes(blob[start : start + size])
        start += size
        subprocess.run([tool, data, data], check=True)
        state = data.read_bytes()
        marker = struct.pack("<II", 3, len(mean))
        if state.count(marker) == 1:
            shape = np.frombuffer(state, "<f4", mean.size, state.index(marker) + 8)
            delta = shape.reshape(mean.shape) - mean
            if not np.all(np.abs(delta) < 10):
                raise ValueError("Invalid calibration offsets")
            return cKDTree(mean), delta
    raise ValueError(f"No calibrated face in {path}")


def transfer(model, xyz):
    tree, delta = model
    distance, index = tree.query(xyz, k=8)
    weights = 1 / np.maximum(distance, 1e-5) ** 2
    moved = np.einsum(
        "ij,ijk->ik", weights / weights.sum(1, keepdims=True), delta[index]
    )
    direct = distance[:, 0] < 0.025
    moved[direct] = delta[index[direct, 0]]
    return moved.astype("f")


def surface(xyz, tri):
    a, b, c = xyz[tri].transpose(1, 0, 2)
    area = np.cross(b - a, c - a)
    n = np.zeros_like(xyz)
    for corners in tri.T:
        np.add.at(n, corners, area)
    return n / np.maximum(np.linalg.norm(n, axis=1, keepdims=True), 1e-12)


def channel_names():
    paired = [
        "browDown",
        "browLateral",
        "browRaiseIn",
        "browRaiseOuter",
        "eyeBlink",
        "eyeWiden",
        "eyeSquintInner",
        "eyeCheekRaise",
        "eyeUpperLidUp",
        "eyeLowerLidUp",
        "eyeLookUp",
        "eyeLookDown",
        "eyeLookLeft",
        "eyeLookRight",
        "noseWrinkle",
        "noseNostrilDilate",
        "noseNostrilCompress",
        "noseNasolabialDeepen",
        "mouthCheekSuck",
        "mouthCheekBlow",
        "mouthUpperLipRaise",
        "mouthLowerLipDepress",
        "mouthCornerPull",
        "mouthStretch",
        "mouthDimple",
        "mouthCornerDepress",
        "mouthPressU",
        "mouthPressD",
        "mouthFunnelU",
        "mouthFunnelD",
    ]
    names = [
        "jawOpen",
        "jawLeft",
        "jawRight",
        "jawFwd",
        "jawBack",
        "mouthLeft",
        "mouthRight",
        "mouthUp",
        "mouthDown",
    ]
    names.extend(n + side for n in paired for side in "LR")
    return names


def controls(dna):
    for name in channel_names():
        levels = np.zeros(len(dna.raw))
        levels[dna.raw.index("CTRL_expressions." + name)] = 1
        yield name, mh.rig_pose(dna, levels)


def label(name):
    data = name.encode("ascii")
    if not data or len(data) >= 64:
        raise ValueError(name)
    return data.ljust(64, b"\0")


# DNA Y-up, +Z forward to Mirai Y-up, -Z forward.
FRONT = np.array([-1, 1, -1], "f")


def mesh(f, name, pos, normal, uv, tri, joints, weights, ao):
    f.write(label(name) + struct.pack("<II", len(pos), len(tri)))
    pos, normal = pos * FRONT, normal * FRONT
    padding = ((0, 0), (0, 8 - joints.shape[1]))
    joints = np.pad(joints, padding)
    weights = np.pad(weights, padding)
    frame = mh.tangents(pos, uv, normal, tri)
    # Mirai's bitangent points up the image.
    frame[:, 3] *= -1
    for array in (pos, normal, uv, frame, ao, joints, weights, tri):
        if not np.all(np.isfinite(array)):
            raise ValueError(name)
        dtype = "<u4" if array is tri else "<u2" if array is joints else "<f4"
        f.write(array.astype(dtype).tobytes())


def full_game_skeleton(body_dna, body_bind, face_dna, face_bind, face_meshes):
    unified = []
    name_to_idx = {}
    body_remap = np.arange(len(body_dna.joints), dtype="<u2")
    for bi, name in enumerate(body_dna.joints):
        parent = int(body_dna.parents[bi])
        unified.append((name, -1 if parent == bi else parent, body_bind[bi, :3]))
        name_to_idx[name] = bi
    used_face, _ = game_skeleton(face_dna, face_meshes)
    face_remap = np.zeros(len(face_dna.joints), "<u2")
    head_u = name_to_idx["head"]
    for hi in used_face:
        name = face_dna.joints[hi]
        if name in name_to_idx:
            face_remap[hi] = name_to_idx[name]
        else:
            p_hi = int(face_dna.parents[hi])
            u_parent = int(face_remap[p_hi]) if p_hi != hi else head_u
            u_idx = len(unified)
            name_to_idx[name] = u_idx
            face_remap[hi] = u_idx
            unified.append((name, u_parent, face_bind[hi, :3]))
    return unified, body_remap, face_remap


def bake_body_textures(raw, exe, folder, head_xyz, head_uv, head_lay, head_tri,
                       body_xyz, body_uv, body_lay, body_tri, include_top=True):
    tmp = exe.parent
    def dec(rel, size=(2048, 2048)):
        out = tmp / (Path(rel).stem + ".png")
        if not out.exists():
            mh.texture(raw / rel, exe, out)
        im = Image.open(out).convert("RGBA")
        if im.size != size:
            im = im.resize(size, Image.Resampling.BILINEAR)
        return np.asarray(im, dtype=np.float32)

    bc = dec("Optional/BodyTextures/T_Skin_V1_Body_BC.uasset")[..., :3]
    nrm = dec("Optional/BodyTextures/SurfaceDetail/T_Chr0005_Body_N.uasset")[..., :3]
    cav = dec("Optional/BodyTextures/SurfaceDetail/T_Chr0005_Body_Ca.uasset")[..., 0] / 255.0
    rgh = dec("Textures/T_Gray_Body_R.uasset")[..., 0] / 255.0
    uw_bc = dec("Textures/Shared/1K/T_Chr0000_Body_Underwear_BC.uasset")[..., :3]
    uw_n = dec("Textures/Shared/1K/T_Chr0000_Body_Underwear_N.uasset")[..., :3]
    uw_m = dec("Textures/Shared/1K/T_Underwear_M.uasset") / 255.0
    chest_uw_bc = dec("Textures/Shared/1K/T_Chr0000_Chest_Underwear_BC.uasset")[..., :3]
    chest_uw_n = dec("Textures/Shared/1K/T_Chr0000_Chest_Underwear_N.uasset")[..., :3]

    # Match body skin cleanly to portrait.png across the 92 shared clavicle/shoulder seam vertices
    portrait_img = Image.open(folder / "head/portrait.png").convert("RGB")
    if portrait_img.size != (2048, 2048):
        portrait_img = portrait_img.resize((2048, 2048), Image.Resampling.BILINEAR)
    portrait = np.asarray(portrait_img, dtype=np.float32)

    p_nrm_img = Image.open(folder / "head/portrait_normal.png").convert("RGB")
    if p_nrm_img.size != (2048, 2048):
        p_nrm_img = p_nrm_img.resize((2048, 2048), Image.Resampling.BILINEAR)
    p_nrm = np.asarray(p_nrm_img, dtype=np.float32)

    p_rgh_img = Image.open(folder / "head/portrait_roughness.png").convert("RGB")
    if p_rgh_img.size != (2048, 2048):
        p_rgh_img = p_rgh_img.resize((2048, 2048), Image.Resampling.BILINEAR)
    p_rgh = np.asarray(p_rgh_img, dtype=np.float32)[..., 0] / 255.0

    b_top = np.where(body_xyz[:, 1] > 122.0)[0]
    dists, h_match = cKDTree(head_xyz).query(body_xyz[b_top])
    seam_mask = dists < 0.05
    b_seam_pos = b_top[seam_mask]
    h_seam_pos = h_match[seam_mask]

    b_pos_to_uv = np.zeros((len(body_xyz), 2), dtype=np.float32)
    b_pos_to_uv[body_lay[:, 0]] = body_uv[body_lay[:, 1]]
    h_pos_to_uv = np.zeros((len(head_xyz), 2), dtype=np.float32)
    h_pos_to_uv[head_lay[:, 0]] = head_uv[head_lay[:, 1]]

    buv_s = b_pos_to_uv[b_seam_pos].copy()
    buv_s[:, 0] -= 1.0
    buv_s[:, 1] = 1.0 - buv_s[:, 1]
    huv_s = h_pos_to_uv[h_seam_pos].copy()
    huv_s[:, 1] = 1.0 - huv_s[:, 1]

    bx = np.clip((buv_s[:, 0] * 2047).astype(np.int32), 0, 2047)
    by = np.clip((buv_s[:, 1] * 2047).astype(np.int32), 0, 2047)
    hx = np.clip((huv_s[:, 0] * 2047).astype(np.int32), 0, 2047)
    hy = np.clip((huv_s[:, 1] * 2047).astype(np.int32), 0, 2047)

    # Use T_Skin_V1_Body_BC only as subtle natural skin-tone variation (no destructive high-pass mottling)
    head_med = np.median(portrait[hy, hx], axis=0)
    body_seam_med = np.maximum(np.median(bc[by, bx], axis=0), 8.0)
    bc_ratio = np.clip(bc / body_seam_med[None, None, :], 0.78, 1.24)
    toned = np.clip(head_med[None, None, :] * (1.0 + 0.38 * (bc_ratio - 1.0)), 0.0, 255.0)
    # Match median RGB exactly across the 92 seam samples, then spatially feather per-seam RGB deltas into body_albedo
    seam_fix = head_med / np.maximum(np.median(toned[by, bx], axis=0), 8.0)
    toned = np.clip(toned * seam_fix[None, None, :], 0.0, 255.0)
    seam_deltas = portrait[hy, hx] - toned[by, bx]
    # Compute smooth spatial UV correction at 256x256 and upsample cleanly to 2048x2048 (zero collar color jump!)
    grid_n = 256
    gy, gx = np.mgrid[0:grid_n, 0:grid_n]
    g_pts = np.stack([(gx + 0.5) * (2048.0 / grid_n), (gy + 0.5) * (2048.0 / grid_n)], axis=-1).reshape(-1, 2)
    b_seam_pts = np.stack([bx.astype(np.float32), by.astype(np.float32)], axis=-1)
    d_px, nn_s = cKDTree(b_seam_pts).query(g_pts, k=4)
    w_k = 1.0 / np.maximum(d_px, 1.0) ** 2
    w_k /= w_k.sum(axis=1, keepdims=True)
    local_delta = np.einsum("ij,ijk->ik", w_k, seam_deltas[nn_s])
    falloff = np.exp(-0.5 * (d_px[:, 0] / 52.0) ** 2)[:, None]
    delta_256 = (local_delta * falloff).reshape(grid_n, grid_n, 3).astype(np.float32)
    delta_2k = cv2.resize(delta_256, (2048, 2048), interpolation=cv2.INTER_LINEAR)
    toned = np.clip(toned + delta_2k, 0.0, 255.0)

    # T_Underwear_M: zero the 4 stray arm-UV dots at v < 0.08 that caused the outer strap notch!
    uw_top = uw_m[..., 0].copy()
    uw_top[:160, :] = 0.0
    uw_top = cv2.GaussianBlur(uw_top, (5, 5), 1.0)
    cloth_base = np.array([40.0, 43.0, 49.0], dtype=np.float32)[None, None, :]
    mask = np.maximum(uw_top, uw_m[..., 1]) if include_top else uw_m[..., 1]
    mask = np.clip(mask, 0.0, 1.0)[..., None]
    cloth_tint = (0.65 + 0.35 * (uw_bc / 128.0)) * cloth_base
    final_bc = toned * (1.0 - mask) + np.clip(cloth_tint, 0.0, 255.0) * mask

    final_n = nrm * (1.0 - mask) + uw_n * mask
    final_n -= 127.5
    final_n *= 127.5 / np.maximum(np.linalg.norm(final_n, axis=2, keepdims=True), 1e-6)
    final_n += 127.5

    # Match PBR roughness and AO identically across the clavicle/shoulder seam on both head and body!
    head_skin_rgh = np.clip(0.46 + 0.16 * p_rgh, 0.44, 0.62)
    seam_target_rgh = float(np.median(head_skin_rgh[hy, hx]))
    body_skin_rgh = np.clip(seam_target_rgh + 0.10 * (rgh - float(np.median(rgh[by, bx]))), 0.46, 0.62)
    final_rgh = body_skin_rgh * (1.0 - mask[..., 0]) + 0.86 * mask[..., 0]
    rgh_u8 = np.clip(final_rgh * 255.0, 0, 255).astype(np.uint8)
    ao_u8 = np.full_like(rgh_u8, 255)
    orm = np.stack([ao_u8, rgh_u8, np.zeros_like(ao_u8), np.full_like(ao_u8, 255)], axis=2)

    alpha_full = np.full((2048, 2048, 1), 255, dtype=np.uint8)
    Image.fromarray(np.concatenate([np.clip(final_bc.round(), 0, 255).astype(np.uint8), alpha_full], axis=2)).save(folder / "body_albedo.png")
    Image.fromarray(np.concatenate([np.clip(final_n.round(), 0, 255).astype(np.uint8), alpha_full], axis=2)).save(folder / "body_normal.png")
    Image.fromarray(orm).save(folder / "body_orm.png")

    # Continue the sports-top straps seamlessly over the shoulders of head_lod0_mesh using Epic's Chest_Underwear maps!
    strap_mask = np.zeros((2048, 2048), dtype=np.float32)
    if include_top:
        smooth_cb = cv2.GaussianBlur(chest_uw_bc[1840:, :, 0], (5, 5), 1.2)
        raw_band = np.clip((smooth_cb - 115.0) / 8.0, 0.0, 1.0)
        kernel = cv2.getStructuringElement(cv2.MORPH_ELLIPSE, (5, 5))
        raw_band = cv2.dilate(raw_band, kernel, iterations=1)
        raw_band[-18:, :] = raw_band[-19:-18, :]
        raw_band = cv2.GaussianBlur(raw_band, (7, 7), 1.6)
        strap_mask[1840:, :] = np.clip(raw_band, 0.0, 1.0)
    sm3 = strap_mask[..., None]
    if include_top:
        strap_tint = (0.65 + 0.35 * (chest_uw_bc / 128.0)) * cloth_base
        out_portrait = portrait * (1.0 - sm3) + np.clip(strap_tint, 0.0, 255.0) * sm3
        out_p_nrm = p_nrm * (1.0 - sm3) + chest_uw_n * sm3
        out_p_nrm -= 127.5
        out_p_nrm *= 127.5 / np.maximum(np.linalg.norm(out_p_nrm, axis=2, keepdims=True), 1e-6)
        out_p_nrm += 127.5
        Image.fromarray(np.clip(out_portrait.round(), 0, 255).astype(np.uint8)).save(folder / "head/portrait.png")
        Image.fromarray(np.clip(out_p_nrm.round(), 0, 255).astype(np.uint8)).save(folder / "head/portrait_normal.png")

    head_final_rgh = head_skin_rgh * (1.0 - strap_mask) + 0.86 * strap_mask
    head_rgh_u8 = np.clip(head_final_rgh * 255.0, 0, 255).astype(np.uint8)
    head_orm = np.stack([np.full_like(head_rgh_u8, 255), head_rgh_u8, np.zeros_like(head_rgh_u8), np.full_like(head_rgh_u8, 255)], axis=2)
    Image.fromarray(head_orm).save(folder / "head/portrait_orm.png")
def game_skeleton(dna, meshes):
    used = {dna.joints.index("head")}
    for *_, skin, targets in meshes:
        joints, _ = mh.influences(skin, np.arange(len(skin)), 8)
        used.update(map(int, np.unique(joints)))
    for j in range(len(dna.joints) - 1, -1, -1):
        if j in used:
            used.add(int(dna.parents[j]))
    remap = np.zeros(len(dna.joints), "<u2")
    remap[sorted(used)] = np.arange(len(used))
    return sorted(used), remap


def face(f, dna, meshes, model, bind, remap, head_seam_normals=None):
    parts = []
    offset = 0
    for mi, (name, xyz, uv, normal, layout, tri, skin, targets) in enumerate(meshes):
        ids, tex, _ = layout.T
        pos = xyz.copy()
        if model:
            pos += transfer(model, xyz)
        triangles = ids[tri]
        uv = uv[tex].copy()
        uv[:, 1] = 1 - uv[:, 1]
        joints, weights = mh.influences(skin, ids, 8)
        n = surface(pos, triangles)
        normal = normal.copy()
        if model:
            normal = normal + n - surface(xyz, triangles)
            normal /= np.maximum(np.linalg.norm(normal, axis=1, keepdims=True), 1e-12)
        if mi == 0 and head_seam_normals is not None:
            h_seam_idx, shared_n = head_seam_normals
            normal[h_seam_idx] = shared_n
        mesh(
            f,
            name,
            pos[ids] * 0.01,
            normal[ids],
            uv,
            tri,
            remap[joints],
            weights,
            np.ones(len(ids)),
        )
        # Evaluate the full source palette before reducing the exported skin to eight.
        full_joints, full_weights = mh.influences(skin, np.arange(len(pos)))
        full_weights = full_weights.astype(float)
        full_weights /= full_weights.sum(1, keepdims=True)
        parts.append(
            (
                pos,
                ids,
                triangles,
                targets,
                full_joints,
                full_weights,
                n,
                offset,
            )
        )
        offset += len(ids)
    inverse = np.linalg.inv(bind)
    for name, (pose, drivers) in controls(dna):
        palette = mh.global_transforms(dna, pose) @ inverse
        chunks = []
        for pos, ids, tri, targets, joints, weights, n, base in parts:
            points = pos.astype(float)
            for key, (vertices, delta) in targets.items():
                if drivers[key]:
                    points[vertices] += delta * drivers[key]
            transforms = np.einsum("vijk,vi->vjk", palette[joints, :3, :], weights)
            moved = (
                np.einsum("vij,vj->vi", transforms[:, :, :3], points * 0.01)
                + transforms[:, :, 3]
            )
            dp = moved - pos.astype(float) * 0.01
            dn = surface(moved, tri) - n
            keep = np.flatnonzero(
                ((abs(dp).max(1) > 1e-6) | (abs(dn).max(1) > 1e-4))[ids]
            )
            row = np.empty(len(keep), dtype=[("index", "<u4"), ("delta", "<f4", 6)])
            row["index"] = base + keep
            row["delta"] = np.column_stack((dp * FRONT, dn * FRONT))[ids[keep]]
            chunks.append(row)
        rows = np.concatenate(chunks)
        if (
            not len(rows)
            or not np.isfinite(rows["delta"]).all()
            or abs(rows["delta"][:, :3]).max() < 1e-5
        ):
            raise ValueError(name)
        f.write(label(name) + struct.pack("<I", len(rows)) + rows.tobytes())


def skin(raw, exe, out, character):
    out.mkdir(exist_ok=True)
    folder = mh.head_maps(raw, out, exe, character)
    facial_hair(raw, exe, folder, False, [], None)
    for suffix in ("", "_normal", "_roughness"):
        path = folder / f"portrait{suffix}.png"
        x = np.asarray(Image.open(path), dtype="f")
        y = (
            0.7 * x
            + 0.2 * cv2.GaussianBlur(x, (0, 0), 1)
            + 0.1 * cv2.GaussianBlur(x, (0, 0), 2)
        )
        if suffix == "_normal":
            y -= 127.5
            y *= 127.5 / np.maximum(np.linalg.norm(y, axis=2, keepdims=True), 1e-6)
            y += 127.5
        Image.fromarray(np.clip(y.round(), 0, 255).astype("B")).save(path)


def cards(raw, extra, out, exe, tool, styles):
    for style in mh.STYLES:
        src = raw / "Optional/Grooms/GroomAssets/Hair" / style

        def asset(suffix, style=style, src=src):
            name = f"{style}_{suffix}.uasset"
            return src / name if (src / name).exists() else extra / name

        lods = [asset(f"CardsMesh_Group0_LOD{i}") for i in range(2)]
        if not all(p.exists() for p in lods):
            print("Missing card meshes:", style, flush=True)
            continue
        binding = raw / f"Optional/Grooms/Bindings/Hair/{style}_Binding.uasset"
        if b"/GroomMesh/SKM_Groom_Head_Legacy02\0" not in binding.read_bytes():
            raise ValueError(f"Unexpected binding for {style}")
        folder = out / style
        folder.mkdir(exist_ok=True)
        mh.texture(asset("CardsAtlas_Attribute"), exe, folder / "attribute.png")
        mh.texture(asset("CardsAtlas_Tangent"), exe, folder / "tangent.png")
        study_atlas(folder)
        mask = Image.open(folder / "study/mask.png")
        buf = exe.parent / "mask"
        buf.write_bytes(mask.tobytes())
        subprocess.run(
            [tool, buf, folder / "mask.rgba8", *map(str, mask.size)], check=True
        )
        levels = []
        for path in lods:
            subprocess.run([exe, path, buf], check=True)
            v, idx = np.unique(
                np.fromfile(buf, "<f4").reshape(-1, 12), axis=0, return_inverse=True
            )
            points = v[:, [0, 2, 1, 5, 7, 6]].copy()
            points[:, :3] *= 0.01
            levels.append((points, v[:, 3:5], idx.reshape(-1, 3)))
        styles.append((style, mask.getchannel("A"), levels))


def bake(args, tmp):
    raw = args.root / "raw"
    exe = mh.decoder(tmp, args.importer)
    tool = bank_tool(tmp)
    dna = mh.DNA(raw / "Optional/Grooms/GroomMesh/MH_Groom_Head_DNA.uasset")
    face_bind_dna = mh.DNA(raw / "ArchetypeDNA/SKM_Face.dna")
    body_dna = mh.DNA(raw / "ArchetypeDNA/SKM_Body.dna")
    body_model_dna = mh.DNA(raw / "Body/IdentityTemplate/body_model.dna")
    meshes = list(dna.meshes())
    _, b_xyz, b_uv, b_nrm, b_lay, b_tri, b_skin, _ = next(body_dna.meshes())
    _, bm_xyz, bm_uv, _, bm_lay, bm_tri, _, _ = next(body_model_dna.meshes())
    bm_tuv = bm_uv[bm_lay[:, 1]][bm_tri]
    bm_body_layout = np.unique(bm_tri[(bm_tuv[:, :, 0] > 1.0).all(1)])
    _, bm_nn = cKDTree(bm_uv[bm_lay[bm_body_layout, 1]]).query(b_uv[b_lay[:, 1]])
    male_b_xyz = np.zeros_like(b_xyz)
    male_b_xyz[b_lay[:, 0]] = bm_xyz[bm_lay[bm_body_layout[bm_nn], 0]]
    # Normalize male body height into SKM_Body skeleton space (feet at Y=0, neck matching unified_bones)
    male_scale_y = float(b_xyz[:, 1].max() / max(male_b_xyz[:, 1].max(), 1.0))
    male_b_xyz = male_b_xyz * np.array([male_scale_y, male_scale_y, male_scale_y], dtype=np.float32)
    b_ids, b_tex, _ = b_lay.T
    b_uv_split = b_uv[b_tex].copy()
    b_uv_split[:, 0] -= 1.0
    b_uv_split[:, 1] = 1.0 - b_uv_split[:, 1]
    b_joints_raw, b_weights = mh.influences(b_skin, b_ids, 8)
    head = meshes[0][1]
    samples = mh.groom_samples(raw, exe, head)
    pairs = np.fromfile(samples, "<f4").reshape(-1, 2, 3)
    styles = []
    cards(raw, args.root.parent / "bioforge-mh-hair", args.out, exe, tool, styles)
    if not styles:
        raise ValueError("No complete LOD0/1 pairs")
    identities = [("Neutral", None)] + [
        (p.stem, preset(raw, tool, p))
        for p in sorted((raw / "Optional/Presets").glob("*.uasset"))
    ]
    neutral, _ = mh.rig_pose(dna, np.zeros(len(dna.raw)))
    bind = mh.global_transforms(dna, neutral)
    face_rest_bind = mh.global_transforms(
        face_bind_dna,
        {
            "rotation": Rotation.from_euler("xyz", face_bind_dna.rotations, degrees=True).as_quat(),
            "translation": face_bind_dna.translations * 0.01,
            "scale": np.ones((len(face_bind_dna.joints), 3)),
        },
    )
    body_rest_bind = mh.global_transforms(
        body_dna,
        {
            "rotation": Rotation.from_euler("xyz", body_dna.rotations, degrees=True).as_quat(),
            "translation": body_dna.translations * 0.01,
            "scale": np.ones((len(body_dna.joints), 3)),
        },
    )
    unified_bones, body_remap, remap = full_game_skeleton(
        body_dna, body_rest_bind, dna, face_rest_bind, meshes
    )
    count = len(channel_names())
    with (tmp / "bank.bin").open("wb") as f:
        f.write(
            struct.pack(
                "<4s6I",
                b"MHBF",
                2,
                len(unified_bones),
                len(meshes),
                count,
                len(styles),
                len(identities),
            )
        )
        for name, parent, b_mat3x4 in unified_bones:
            f.write(label(name) + struct.pack("<i", parent))
            f.write((b_mat3x4 * FRONT[:, None]).astype("<f4").tobytes())
        b_seam_dists, h_seam_all = cKDTree(head).query(b_xyz)
        b_seam_idx = np.where(b_seam_dists < 0.05)[0]
        h_seam_idx = h_seam_all[b_seam_idx]
        d_to_seam, nn_seam = cKDTree(b_xyz[b_seam_idx]).query(b_xyz)
        w_seam_falloff = np.clip(1.0 - d_to_seam / 14.0, 0.0, 1.0)
        w_seam_falloff = w_seam_falloff * w_seam_falloff * (3.0 - 2.0 * w_seam_falloff)
        b_tris_pos = b_ids[b_tri]
        h_tris_pos = meshes[0][4][:, 0][meshes[0][5]]

        for i, (name, model) in enumerate(identities):
            print(name, count, "DNA controls", flush=True)
            folder = args.out / name
            is_female = (name == "Neutral")
            # TS-1.3 chr 6 = clean female skin (no facial hair); chr 5 = clean male skin (no lipstick)
            char_row = 6 if is_female else 5
            skin(raw, exe, folder, char_row)
            bake_body_textures(
                raw, exe, folder,
                meshes[0][1], meshes[0][2], meshes[0][4], meshes[0][5],
                b_xyz, b_uv, b_lay, b_tri,
                include_top=is_female,
            )
            # Weld exact positions and shared C1 normals across all 92 clavicle/shoulder seam vertices!
            h_pos_def = head.copy()
            if model:
                h_pos_def += transfer(model, head)
            base_body_xyz = b_xyz if is_female else male_b_xyz
            b_pos = base_body_xyz.copy()
            seam_delta = h_pos_def[h_seam_idx] - base_body_xyz[b_seam_idx]
            b_pos += w_seam_falloff[:, None] * seam_delta[nn_seam]
            b_pos[b_seam_idx] = h_pos_def[h_seam_idx]

            h_n_cur = meshes[0][3].copy()
            if model:
                h_n_cur = h_n_cur + surface(h_pos_def, h_tris_pos) - surface(head, h_tris_pos)
                h_n_cur /= np.maximum(np.linalg.norm(h_n_cur, axis=1, keepdims=True), 1e-12)
            b_normal = surface(b_pos, b_tris_pos) if not is_female else b_nrm.copy()
            if is_female and model:
                b_normal = b_normal + surface(b_pos, b_tris_pos) - surface(b_xyz, b_tris_pos)
                b_normal /= np.maximum(np.linalg.norm(b_normal, axis=1, keepdims=True), 1e-12)
            shared_n = h_n_cur[h_seam_idx] + b_normal[b_seam_idx]
            shared_n /= np.maximum(np.linalg.norm(shared_n, axis=1, keepdims=True), 1e-12)
            b_normal[b_seam_idx] = shared_n

            f.write(label(name))
            face(f, dna, meshes, model, bind, remap, head_seam_normals=(h_seam_idx, shared_n))
            shape = h_pos_def
            fit = pairs.copy()
            if model:
                fit[:, 1] += transfer(model, fit[:, 1] * 100) * 0.01
            fit.tofile(samples)
            for style, alpha, levels in styles:
                for lod, (points, uv, tri) in enumerate(levels):
                    buf = tmp / "points"
                    points.tofile(buf)
                    subprocess.run([exe, samples, buf, buf, "bind"], check=True)
                    pos = np.fromfile(buf, "<f4").reshape(-1, 6)[:, :3]
                    normal, ao = mh.card_surface(exe, pos, uv, tri, alpha, 0.35)
                    joints = np.zeros((len(pos), 8), "<u2")
                    joints[:, 0] = remap[dna.joints.index("head")]
                    weights = np.zeros((len(pos), 8), "f")
                    weights[:, 0] = 1
                    mesh(f, style, pos, normal, uv, tri, joints, weights, ao[:, 0])
                    if lod == 0:
                        chart = SimpleNamespace(
                            meshes=lambda shape=shape: [
                                ("head", shape, meshes[0][2].copy(), *meshes[0][3:])
                            ]
                        )
                        fade = scalp_fade(chart, pos, (2048, 2048))
                        Image.fromarray((255 * fade).round().astype("B")).save(
                            folder / f"{style}.png"
                        )
                    print(style, lod, len(tri), flush=True)
            mesh(
                f,
                "body_lod0_mesh",
                b_pos[b_ids] * 0.01,
                b_normal[b_ids],
                b_uv_split,
                b_tri,
                body_remap[b_joints_raw],
                b_weights,
                np.ones(len(b_ids), dtype="f"),
            )
            print(name, "body_lod0_mesh", len(b_tri), flush=True)
    (tmp / "bank.bin").replace(args.out / "metahuman_bank.bin")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--character", type=int, default=7)
    parser.add_argument(
        "--importer", type=Path, default=Path.home() / "code/mirai-unreal"
    )
    args = parser.parse_args()
    args.out.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.out) as tmp:
        bake(args, Path(tmp))
