# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "pillow", "scipy", "pypng", "opencv-python-headless"]
# ///
"""Offline extraction from hash-verified UE GitDependencies files under raw/.

Keep MetaHumanCharacter/Content paths below raw/. The default head preserves the
complete groom DNA rig. Pose references evaluate the same data at full precision.
The card grooms bind to Legacy02. Keep their source and transferred meshes apart.
"""

import argparse
import json
import re
import struct
import subprocess
import tempfile
from itertools import pairwise
from pathlib import Path

import cv2
import numpy as np
import png
from PIL import Image
from scipy.spatial import ConvexHull, cKDTree
from scipy.spatial.transform import Rotation

from fetch_mh_hair import STYLES as DEFAULT_STYLES

STYLES = (*DEFAULT_STYLES, "Hair_S_Casual", "Hair_S_Messy")
CARD_NORMAL_BLEND = 0.35


def card_options(parser):
    parser.add_argument(
        "--style", choices=STYLES, action="append", help="repeat for multiple cuts"
    )
    parser.add_argument("--card-normal-blend", type=float, default=CARD_NORMAL_BLEND)


BROWS = "Eyebrows_M_Full"


class DNA:
    """Big-endian RigLogicLib Private/dna/DNA.h, 2.1 and layer-indexed 2.4/2.5."""

    def number(self, width=4):
        self.pos += width
        return int.from_bytes(self.data[self.pos - width : self.pos], "big")

    def array(self, kind="H"):
        count = self.number()
        a = np.frombuffer(self.data, ">" + kind, count, self.pos)
        self.pos += a.nbytes
        return a.astype(kind, copy=False)

    def vectors(self, dim=3, kind="f"):
        return np.column_stack([self.array(kind) for _ in range(dim)])

    def strings(self):
        return [self.array("B").tobytes().decode() for _ in range(self.number())]

    def __init__(self, path):
        blob = path.read_bytes()
        self.data = memoryview(blob)[blob.index(b"DNA\0\2") :]
        self.pos = 5
        self.version = self.number(2)
        if self.version == 1:
            _, definition, behavior, _, _, _, _, self.geometry = struct.unpack_from(
                ">8I", self.data, 7
            )
        elif self.version in (4, 5):
            layers = {}
            for i in range(self.number()):
                tag, _version, offset, size = struct.unpack_from(
                    ">4sIII", self.data, 11 + 16 * i
                )
                if offset + size > len(self.data):
                    raise ValueError("Truncated DNA layer")
                layers[tag] = offset
            definition, behavior, self.geometry = (
                layers[k] for k in (b"defn", b"bhvr", b"geom")
            )
        else:
            raise ValueError("Unsupported DNA version")
        self.pos = definition
        self.lods = []
        for _ in range(4):
            mapping = self.array()
            rows = [self.array() for _ in range(self.number())]
            self.lods.append([rows[i] for i in mapping])
        self.gui, self.raw, self.joints, self.channels, self.maps, self.names = (
            self.strings() for _ in range(6)
        )
        self.pairs = self.vectors(2, "H")
        self.parents = self.array()
        self.translations = self.vectors()
        self.rotations = self.vectors()
        if self.pos != behavior:
            raise ValueError("Unexpected definition size")
        self.psds = self.number(2)
        self.conditionals = [self.array(k) for k in "HHffff"]
        self.psd = [self.array(k) for k in "HHf"]
        self.rows, self.cols = self.number(2), self.number(2)
        self.groups = [[self.array(k) for k in "HHHfH"] for _ in range(self.number())]
        self.drivers = [self.array() for _ in range(3)]
        self.animated = [self.array(k) for k in "HHHffff"]
        if self.pos != self.geometry:
            raise ValueError("Unexpected behavior size")

    def meshes(self, all_lods=False):
        self.pos = self.geometry
        for index in range(self.number()):
            end = self.number()
            if self.version != 1:
                end += self.pos
            if all_lods or index in self.lods[3][0]:
                xyz, uv, normal = self.vectors(), self.vectors(2), self.vectors()
                layout = self.vectors(3, "I")
                triangles = []
                for _ in range(self.number()):
                    face = self.array("I")
                    triangles.extend((face[0], a, b) for a, b in pairwise(face[1:]))
                self.number(2)  # maximum influences per vertex
                weights = [
                    (self.array("f"), self.array()) for _ in range(self.number())
                ]
                targets = {}
                for _ in range(self.number()):
                    delta, ids = self.vectors(), self.array("I")
                    targets[self.channels[self.number(2)]] = (ids, delta)
                if self.pos != end:
                    raise ValueError((self.names[index], self.pos, end))
                yield (
                    self.names[index],
                    xyz,
                    uv,
                    normal,
                    layout,
                    np.array(triangles),
                    weights,
                    targets,
                )
            self.pos = end


DECODER = r"""package main
import "core:fmt"
import "core:mem"
import "core:os"
import eval "mirai:plugins/bioforge/editor/eval"
import "project:plugins/unreal/editor/kraken"
import "project:plugins/unreal/editor/mesh"
import u "project:plugins/unreal/editor/package"
import tex "project:plugins/unreal/editor/texture"

main :: proc() {
    data,err:=os.read_entire_file(os.args[1],context.allocator)
    assert(err==nil)
    decoder,ok:=kraken.decoder_make(context.allocator)
    assert(ok==nil)
    if len(os.args)==4 && os.args[3]=="visibility" {
        assert(len(data)>=16)
        h:=mem.slice_data_cast([]u32,data[:16])
        n,m,w,height:=int(h[0]),int(h[1]),int(h[2]),int(h[3])
        assert(n>0 && n<=len(data)/32 && m<=len(data)/12)
        pos:=mem.slice_data_cast([]eval.V3,data[16:][:n*12])
        normals:=mem.slice_data_cast([]eval.V3,data[16+n*12:][:n*12])
        uv:=mem.slice_data_cast([]eval.V2,data[16+n*24:][:n*8])
        indices:=mem.slice_data_cast([]eval.Tri,data[16+n*32:][:m*12])
        coverage:=data[16+n*32+m*12:]
        out:=make([]f32,n)
        assert(eval.card_visibility(pos,normals,uv,indices,coverage,w,height,out))
        assert(os.write_entire_file(os.args[2],mem.slice_to_bytes(out))==nil)
        return
    }
    if len(os.args)==5 && os.args[4]=="bind" {
        samples:=mem.slice_data_cast([][2]eval.V3,data)
        assert(len(samples)==100)
        src,dst:[100]eval.V3
        offset:=samples[0][1]-samples[0][0]
        for s,i in samples {src[i],dst[i]=s[0],s[1]-offset}
        fit:eval.Rbf_Resize(100)
        assert(eval.rbf_fit(&fit,src[:],dst[:],0.01,1e-4))
        raw,read:=os.read_entire_file(os.args[2],context.allocator)
        assert(read==nil && len(raw)%size_of([2]eval.V3)==0)
        for &point in mem.slice_data_cast([][2]eval.V3,raw) {
            point[0]=offset+eval.rbf_point(&fit,point[0],&point[1])
        }
        assert(os.write_entire_file(os.args[3],raw)==nil)
        return
    }
    if len(os.args)==4 {
        output: [dynamic]u8
        for len(data)>0 {
            assert(len(data)>=8)
            size:=int((cast(^u32le)raw_data(data))^)
            count:=int((cast(^u32le)raw_data(data[4:]))^)
            assert(count<=131072)
            part:=make([]u8,count)
            assert(kraken.decode(&decoder,data[8:][:size],part)==.None)
            append(&output,..part)
            data=data[8+size:]
        }
        assert(os.write_entire_file(os.args[2],output[:])==nil)
        return
    }
    p,e:=u.package_open(data,limits=mesh.LIMITS)
    if e.code!=.None {fmt.panicf("%v",e)}
    for _,i in p.exports {
        if mesh.skeletal_mesh_is(&p,i) {
            src,r:=mesh.skeletal_read(&p,i)
            if r.code!=.None {fmt.panicf("%v",r)}
            m,d:=mesh.skeletal_decode(&p,&src,&decoder)
            if d.code!=.None {fmt.panicf("%v",d)}
            fmt.println(len(m.positions),len(m.corner_vertex))
            assert(os.write_entire_file(os.args[2],mem.slice_to_bytes(m.positions))==nil)
            assert(os.write_entire_file(fmt.tprintf("%s.idx",os.args[2]),
                                       mem.slice_to_bytes(m.corner_vertex))==nil)
            assert(os.write_entire_file(fmt.tprintf("%s.uv",os.args[2]),
                                       mem.slice_to_bytes(m.corner_uvs[0]))==nil)
            return
        }
        if mesh.static_mesh_is(&p,i) {
            src,r:=mesh.mesh_read(&p,i)
            if r.code!=.None {fmt.panicf("%v",r)}
            m,d:=mesh.mesh_decode(&p,&src,&decoder)
            if d.code!=.None {fmt.panicf("%v",d)}
            assert(m.uv_count==1)
            rows:=make([][12]f32,len(m.corner_vertex))
            for v,j in m.corner_vertex {
                a,b:=m.positions[v],m.corner_uvs[0][j]
                n,t:=m.corner_normal[j],m.corner_tangent[j]
                rows[j]={a.x,a.y,a.z,b.x,b.y,n.x,n.y,n.z,t.x,t.y,t.z,t.w}
            }
            fmt.println(len(m.positions),len(rows)/3,len(m.corner_color))
            assert(os.write_entire_file(os.args[2],mem.slice_to_bytes(rows))==nil)
            return
        }
        if _,is_tex:=tex.texture_kind(&p,i);is_tex {
            src,r:=tex.texture_read(&p,i)
            if r.code!=.None {fmt.panicf("%v",r)}
            t,d:=tex.texture_decode(&p,&src,&decoder)
            if d.code!=.None {fmt.panicf("%v",d)}
            l:=t.levels[0]
            assert(t.format==.RGBA8 || t.format==.RGBA16)
            width:=4 if t.format==.RGBA8 else 8
            fmt.println(l.width,l.height,width)
            pixels:=t.pixels[l.offset:][:l.width*l.height*width]
            assert(os.write_entire_file(os.args[2],pixels)==nil)
            return
        }
    }
    panic("no mesh or texture")
}
"""


def decoder(tmp, importer):
    engine = Path(__file__).resolve().parents[3]
    source = (engine / "cook/build/world.odin").read_text()
    attrs = re.search(r'CUSTOM_ATTRIBUTES :: "([^"]+)"', source)[1]
    (tmp / "plugins").mkdir(exist_ok=True)
    (tmp / "plugins/unreal").symlink_to(importer.resolve(), target_is_directory=True)
    main = tmp / "decode.odin"
    main.write_text(DECODER)
    exe = tmp / "decode"
    subprocess.run(
        [
            "odin",
            "build",
            main,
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


def skin_maps(archive, exe, out, character=1):
    # MetaHumanTextureSynthesisModelData.cpp Serialize: six indexed model arrays,
    # then four expression triples (albedo HF/LF, normal HF) and the cavity map.
    packed = exe.parent / "row"
    pixels = exe.parent / "pixels"
    arrays = {}
    params = json.loads(archive.with_name("ts_params.json").read_text())
    model = params["model"]
    if model["ts_version"] != "1.3-F" or not 1 <= character <= model["n_characters"]:
        raise ValueError("Expected a valid TS-1.3-F character number")
    with archive.open("rb") as stream:
        for i in range(19):
            if i < 6 and struct.unpack("<I", stream.read(4))[0] != i:
                raise ValueError("Unexpected synthesis model index")
            rows, cols, word, size = struct.unpack("<4I", stream.read(16))
            if not size:
                continue
            magic, chunk, codec, stored, raw = struct.unpack("<QQBQQ", stream.read(33))
            if (magic, chunk, codec, raw) != (0x222222229E2A83C1, 131072, 2, size):
                raise ValueError("Unexpected compressed archive header")
            blocks = [
                struct.unpack("<QQ", stream.read(16)) for _ in range(-(-size // chunk))
            ]
            end = stream.tell() + stored
            if i in (0, 1, 3, 4, 6, 7, 8, 18):
                length = size if i < 6 else cols * word
                if rows * cols * word != size:
                    raise ValueError("Inconsistent texture model dimensions")
                # Low-frequency rows can start partway through a compressed block.
                start = 0 if i < 6 else (character - 1) * length
                if start + length > size:
                    raise ValueError("Synthesis row outside the model")
                first, offset = divmod(start, chunk)
                stop = -(-(start + length) // chunk)
                stream.seek(sum(count for count, _ in blocks[:first]), 1)
                with packed.open("wb") as dst:
                    for count, decoded in blocks[first:stop]:
                        dst.write(struct.pack("<II", count, decoded))
                        dst.write(stream.read(count))
                subprocess.run([exe, packed, pixels, "chunks"], check=True)
                dtype = {1: "u1", 2: "<u2", 4: "<f4"}[word]
                arrays[i] = np.fromfile(
                    pixels, dtype, count=length // word, offset=offset
                )
            stream.seek(end)
    for i, name in ((6, "albedo_hf"), (8, "normal_hf"), (18, "cavity_hf")):
        Image.fromarray(arrays[i].reshape(1024, 1024, 3)).save(out / f"{name}.png")
    # Use the selected row's calibration point with the second UI axis centered.
    char = params["characters"][f"chr_{character:04d}"]
    x = np.float32(char["v_ui_chr_0"])
    lo, hi = np.array(params["model"]["v0_range"], np.float32)
    v0 = lo + x * (hi - lo)
    ranges = arrays[4].reshape(-1, 2)
    v1 = ranges[int(float(x) * (len(ranges) - 1))].mean()
    tone = arrays[1] + arrays[3].reshape(3, 2) @ [v0, v1]
    mean, a, b = arrays[0].reshape(3, 128, 128, 3)

    def decode(codes, limits):
        low, high = np.asarray(limits, dtype="f").reshape(2, 3)
        return low + codes.reshape(-1, 3) * (high - low) / np.iinfo(codes.dtype).max

    limits = char["colour_ranges"]
    low = decode(arrays[7], limits["LF"][0]).reshape(mean.shape)
    high = decode(arrays[6], limits["HF"]["1024"][0]).reshape(1024, 1024, 3)
    base = cv2.resize(
        mean + a * v0 + b * v1 + low, (1024, 1024), interpolation=cv2.INTER_CUBIC
    )
    # The model already works in sRGB (TextureSynthesisCore/Public/LinearModel.h).
    srgb = np.clip(base + tone + high, 0, 1)
    Image.fromarray((srgb * 255).astype("B")).save(out / "albedo.png")


def tangents(xyz, uv, normal, tri):
    # Accumulate the UV derivatives per split vertex, then orthogonalize.
    a, b, c = tri.T
    p, q = xyz[b] - xyz[a], xyz[c] - xyz[a]
    u, v = (uv[b] - uv[a]).T
    s, t = (uv[c] - uv[a]).T
    det = u * t - v * s
    scale = np.divide(1, det, out=np.zeros_like(det), where=abs(det) > 1e-12)[:, None]
    tangent, bitangent = np.zeros_like(xyz), np.zeros_like(xyz)
    for ids in (a, b, c):
        np.add.at(tangent, ids, (p * t[:, None] - q * v[:, None]) * scale)
        np.add.at(bitangent, ids, (q * u[:, None] - p * s[:, None]) * scale)
    tangent -= normal * (normal * tangent).sum(1, keepdims=True)
    missing = np.linalg.norm(tangent, axis=1) < 1e-7
    n = normal[missing]
    tangent[missing] = np.cross(n, np.eye(3)[abs(n).argmin(1)])
    tangent /= np.linalg.norm(tangent, axis=1, keepdims=True)
    sign = (np.cross(normal, tangent) * bitangent).sum(1)
    return np.column_stack((tangent, np.where(sign < 0, -1, 1))).astype("f")


def texture(path, exe, dst):
    buf = exe.parent / "pixels"
    w, h, stride = map(int, subprocess.check_output([exe, path, buf]).split())
    print(path.name, w, h, stride * 2)
    if stride == 4:
        im = Image.frombytes("RGBA", (w, h), buf.read_bytes())
        im.save(dst)
        return im
    with dst.open("wb") as f:
        png.Writer(w, h, greyscale=False, alpha=True, bitdepth=16).write(
            f, np.fromfile(buf, "<u2").reshape(h, w * 4)
        )


class GLB:
    ARRAY_BUFFER = 34962
    ELEMENT_ARRAY_BUFFER = 34963

    def __init__(self):
        self.data = bytearray()
        self.texture_ids = {}
        self.doc = {
            "asset": {"version": "2.0"},
            "scenes": [{"nodes": []}],
            "scene": 0,
            "nodes": [],
            "meshes": [],
            "materials": [],
            "accessors": [],
            "bufferViews": [],
            "images": [],
            "textures": [],
        }

    def add(self, key, row):
        rows = self.doc[key]
        rows.append(row)
        return len(rows) - 1

    def view(self, data):
        self.data.extend(bytes(-len(self.data) % 4))
        offset = len(self.data)
        self.data.extend(data)
        return self.add(
            "bufferViews", {"buffer": 0, "byteOffset": offset, "byteLength": len(data)}
        )

    def accessor(self, a, bounds=False, sparse=False, *, target=None):
        a = a.reshape(len(a), -1)
        typ = {1: "SCALAR", 2: "VEC2", 3: "VEC3", 4: "VEC4", 16: "MAT4"}[a.shape[1]]
        row = {
            "type": typ,
            "count": len(a),
            "componentType": {"f": 5126, "H": 5123, "I": 5125}[a.dtype.char],
        }
        if bounds:
            row.update(min=a.min(0).tolist(), max=a.max(0).tolist())
        if sparse:
            ids = np.flatnonzero(a.any(1))
            if len(ids):
                short = ids[-1] <= 65535
                ids = ids.astype("<u2" if short else "<u4")
                row["sparse"] = {
                    "count": len(ids),
                    "indices": {
                        "componentType": 5123 if short else 5125,
                        "bufferView": self.view(ids.tobytes()),
                    },
                    "values": {"bufferView": self.view(a[ids].tobytes())},
                }
        else:
            row["bufferView"] = self.view(a.tobytes())
            if target is not None:
                self.doc["bufferViews"][row["bufferView"]]["target"] = target
        return self.add("accessors", row)

    def texture(self, path):
        if path in self.texture_ids:
            return {"index": self.texture_ids[path]}
        image = self.add(
            "images",
            {
                "name": path.stem,
                "mimeType": "image/png",
                "bufferView": self.view(path.read_bytes()),
            },
        )
        self.texture_ids[path] = self.add("textures", {"source": image})
        return {"index": self.texture_ids[path]}

    def mesh(
        self,
        name,
        xyz,
        uv,
        normals,
        tri,
        color=None,
        normal=None,
        mode="OPAQUE",
        skin=None,
        targets=None,
        defaults=None,
        extras=None,
        colors=None,
    ):
        def vertex(data, bounds=False):
            return self.accessor(data, bounds=bounds, target=self.ARRAY_BUFFER)

        attr = {
            "POSITION": vertex(xyz, True),
            "NORMAL": vertex(normals),
            "TEXCOORD_0": vertex(uv),
        }
        pbr = {"metallicFactor": 0, "roughnessFactor": 0.55}
        material = {
            "name": name,
            "pbrMetallicRoughness": pbr,
            "doubleSided": True,
            "alphaMode": mode,
        }
        if color:
            pbr["baseColorTexture"] = self.texture(color)
        if mode == "BLEND" and not color:
            pbr["baseColorFactor"] = [1, 1, 1, 0.08]
        if normal:
            attr["TANGENT"] = vertex(tangents(xyz, uv, normals, tri))
            material["normalTexture"] = self.texture(normal)
        if extras:
            material["extras"] = extras
        if colors is not None:
            attr["COLOR_0"] = vertex(colors)
        prim = {
            "attributes": attr,
            "indices": self.accessor(
                tri.flatten().astype("<u4"), target=self.ELEMENT_ARRAY_BUFFER
            ),
            "material": self.add("materials", material),
        }
        mesh = {"name": name, "primitives": [prim]}
        node = {"name": name, "mesh": self.add("meshes", mesh)}
        if skin:
            node["skin"] = 0
            j, w = skin
            for i in range(0, w.shape[1], 4):
                attr[f"JOINTS_{i // 4}"] = vertex(j[:, i : i + 4])
                attr[f"WEIGHTS_{i // 4}"] = vertex(w[:, i : i + 4])
        if targets:
            mesh["extras"] = {"targetNames": list(targets)}
            mesh["weights"] = [defaults.get(key, 0) for key in targets]
            prim["targets"] = [
                {"POSITION": self.accessor(a, True, True)} for a in targets.values()
            ]
        self.doc["scenes"][0]["nodes"].append(self.add("nodes", node))

    def save(self, path):
        self.doc["buffers"] = [{"byteLength": len(self.data)}]
        self.data.extend(bytes(-len(self.data) % 4))
        meta = json.dumps(self.doc, separators=(",", ":"), allow_nan=False).encode()
        meta += b" " * (-len(meta) % 4)
        with path.open("wb") as f:
            f.write(
                struct.pack(
                    "<4sIII4s",
                    b"glTF",
                    2,
                    28 + len(meta) + len(self.data),
                    len(meta),
                    b"JSON",
                )
            )
            f.write(meta)
            f.write(struct.pack("<I4s", len(self.data), b"BIN\0"))
            f.write(self.data)


def groom_samples(raw, exe, target):
    """GroomBindingBuilder's global samples on matching head UVs, in metres."""
    folder = raw / "Optional/Grooms/GroomMesh"

    def read(name):
        buf = exe.parent / name
        subprocess.run([exe, folder / (name + ".uasset"), buf], check=True)
        pos = np.fromfile(buf, "<f4").reshape(-1, 3)
        indices = np.fromfile(str(buf) + ".idx", "<u4")
        uv = np.fromfile(str(buf) + ".uv", "<f4").reshape(-1, 2)
        mask = indices < len(target)
        chart = np.unique(np.column_stack((indices[mask], uv[mask])), axis=0)
        return pos[: len(target), [0, 2, 1]], chart

    source, old = read("SKM_Groom_Head_Legacy02")
    current, new = read("MH_Groom_Head")
    # These two assets split quads differently but share vertex ids across the UV seams.
    dist, match = cKDTree(old[:, 1:]).query(new[:, 1:])
    if (
        dist.max() > 2e-6
        or not np.array_equal(old[match, 0], new[:, 0])
        or len(np.unique(new[:, 0])) != len(target)
        or not np.allclose(current, target, atol=1e-4, rtol=0)
    ):
        raise ValueError("Groom head topology does not match the binding source")
    # UGroomBindingAsset::NumInterpolationPoints and FPointsSampler::FurthestPoint.
    nearest = np.full(len(source), np.inf)
    chosen = [0]
    for _ in range(99):
        nearest = np.minimum(
            nearest, np.linalg.norm(source - source[chosen[-1]], axis=1)
        )
        chosen.append(len(source) - 1 - np.argmax(nearest[::-1]))
    buf = exe.parent / "samples"
    samples = np.stack((source[chosen], target[chosen]), axis=1) * 0.01
    samples.astype("<f4").tofile(buf)
    return buf


def blend_normals(xyz, faces, hull, blend):
    if not np.isfinite(blend):
        raise ValueError("card normal blend must be finite")
    blend = min(max(blend, 0), 1)
    a, b, c = xyz[faces].transpose(1, 0, 2)
    area = np.cross(b - a, c - a)
    card = np.zeros_like(hull)
    for corners in faces.T:
        np.add.at(card, corners, area)
    length = np.linalg.norm(card, axis=1, keepdims=True)
    card = np.divide(card, length, out=hull.copy(), where=length > 1e-12)
    # Double-sided sheets can face inward. Keep the outward hemisphere.
    card[(card * hull).sum(axis=1) < 0] *= -1
    normal = (1 - blend) * hull + blend * card
    return normal / np.linalg.norm(normal, axis=1, keepdims=True)


def card_light(inverse, visibility):
    # Weld coincident corners only. Adjacent sheets can sit in different crevices.
    welded = np.bincount(inverse, visibility) / np.bincount(inverse)
    light = np.clip(welded[inverse], 0, 1).astype("<f4")
    return np.repeat(light[:, None], 3, axis=1)


def card_surface(exe, points, uv, faces, coverage, card_normal_blend):
    """Blend smooth hull and card normals, then trace the real card alpha at bake time."""
    xyz = points[:, :3]
    pos, inverse = np.unique(xyz, axis=0, return_inverse=True)
    inverse = inverse.ravel()
    hull = ConvexHull(pos)
    a, b, c = pos[hull.simplices].transpose(1, 0, 2)
    area = np.linalg.norm(np.cross(b - a, c - a), axis=1)
    planes = hull.equations.astype("<f4")
    normals = np.empty_like(pos)
    # Gradient of a smooth maximum of the supporting planes, weighted by area.
    # The 12 mm transition unifies overlapping sheets while retaining their silhouette.
    for start in range(0, len(pos), 1024):
        part = pos[start : start + 1024]
        distance = part @ planes[:, :3].T + planes[:, 3]
        w = np.exp((distance - distance.max(axis=1, keepdims=True)) / 0.012) * area
        vec = w @ planes[:, :3]
        normals[start : start + len(part)] = vec / np.linalg.norm(
            vec, axis=1, keepdims=True
        )
    normals = blend_normals(xyz, faces, normals[inverse], card_normal_blend)
    out = exe.parent / "occlusion"
    data = exe.parent / "card_surface"
    with data.open("wb") as f:
        f.write(struct.pack("<4I", len(xyz), len(faces), *coverage.size))
        for array in (xyz, normals, uv):
            f.write(array.astype("<f4").tobytes())
        f.write(faces.astype("<u4").tobytes())
        f.write(coverage.tobytes())
    subprocess.run([exe, data, out, "visibility"], check=True)
    visibility = np.fromfile(out, "<f4")
    return normals, card_light(inverse, visibility)


def hair(raw, out, exe, style, samples, card_normal_blend=CARD_NORMAL_BLEND):
    group = "Eyebrows" if style == BROWS else "Hair"
    src = raw / "Optional/Grooms/GroomAssets" / group / style
    dst = out / style
    dst.mkdir(exist_ok=True)
    maps = {
        "CardsAtlas_Tangent": "tangent",
        "CardsAtlas_Attribute": "attribute",
    }
    if group == "Hair":
        maps.update(
            {
                "ColorXYDepthGroupID": "depth_ao",
                "Roo*UVSeedCoverage": "root_uv_seed",
                "Tangent*U": "tangent_coord_u",
            }
        )
    for suffix, name in maps.items():
        (path,) = src.glob(f"{style}_{suffix}.uasset")
        im = texture(path, exe, dst / f"{name}.png")
        if name == "attribute":
            alpha = im.getchannel("R")
            alpha.save(dst / "coverage_alpha.png")
            white = Image.new("RGBA", im.size, "white")
            white.putalpha(alpha)
            white.save(dst / "mask.png")
    buf = exe.parent / "cards"
    subprocess.run(
        [exe, src / f"{style}_CardsMesh_Group0_LOD0.uasset", buf], check=True
    )
    vertices, indices = np.unique(
        np.fromfile(buf, "<f4").reshape(-1, 12), axis=0, return_inverse=True
    )
    # UE centimeters, Z up. Swapping Y/Z reverses UE's clockwise winding.
    if vertices[:, 8:].any():
        raise ValueError("Unexpected authored tangent frame")
    binding = raw / "Optional/Grooms/Bindings" / group / f"{style}_Binding.uasset"
    if b"/GroomMesh/SKM_Groom_Head_Legacy02\0" not in binding.read_bytes():
        raise ValueError(f"{style} is not authored for the Legacy02 groom head")
    points = vertices[:, [0, 2, 1, 5, 7, 6]].copy()
    points[:, :3] *= 0.01
    for suffix in ("", "_cards"):
        if suffix:
            points.astype("<f4").tofile(buf)
            subprocess.run([exe, samples, buf, buf, "bind"], check=True)
            points = np.fromfile(buf, "<f4").reshape(-1, 6)
        normals = points[:, 3:]
        colors = None
        if suffix and group == "Hair":
            normals, colors = card_surface(
                exe,
                points,
                vertices[:, 3:5],
                indices.reshape(-1, 3),
                alpha,
                card_normal_blend,
            )
        glb = GLB()
        glb.mesh(
            style,
            points[:, :3],
            vertices[:, 3:5],
            normals,
            indices.reshape(-1, 3),
            dst / "mask.png",
            # Keep the card topology through --blend keep. The material installs
            # the original coverage cutoff after import instead of cutting leaf outlines.
            mode="BLEND" if suffix else "MASK",
            extras={
                "program": "MetaHuman_Hair_Cards",
                "attribute_map": f"{style}/attribute.png",
                "tangent_map": f"{style}/tangent.png",
            },
            colors=colors,
        )
        glb.save(out / f"mh_{style.lower()}{suffix}.glb")
    return points[:, :3]


def raw_controls(dna, jaw, controls=()):
    levels = np.zeros(len(dna.raw))
    assigned = {"CTRL_expressions.jawOpen"}
    levels[dna.raw.index("CTRL_expressions.jawOpen")] = jaw
    for override in controls:
        name, separator, text = override.partition("=")
        if not separator or name not in dna.raw or name in assigned:
            raise ValueError(f"Unknown or duplicate DNA control {override!r}")
        assigned.add(name)
        levels[dna.raw.index(name)] = float(text)
    if not np.all((levels >= 0) & (levels <= 1)):
        raise ValueError("Expression weights must be in [0,1]")
    return levels


def rig_pose(dna, levels):
    # RigLogic PSDNetFactory/PSDNetImpl: the weight product and all clamped
    # inputs of a row multiply. The row is clamped once, after the product.
    offset = len(dna.raw)
    rows, columns, coefficients = dna.psd
    if (
        offset + dna.psds != dna.cols
        or np.any(columns >= offset)
        or not np.array_equal(np.unique(rows), np.arange(offset, dna.cols))
    ):
        raise ValueError("Expected raw controls followed by the complete PSD layer")
    values = np.ones(dna.cols)
    values[:offset] = levels
    np.multiply.at(values, rows, coefficients * np.clip(values[columns], 0, 1))
    values[offset:] = np.minimum(values[offset:], 1)
    out = np.zeros(dna.rows)
    for lods, inputs, outputs, matrix, _ in dna.groups:
        count = lods[0]
        if count:
            out[outputs[:count]] = (
                matrix.reshape(-1, len(inputs))[:count] @ values[inputs]
            )
    delta = out.reshape(-1, 9)
    neutral = Rotation.from_euler("xyz", dna.rotations, degrees=True)
    pose = neutral * Rotation.from_euler("xyz", delta[:, 3:6], degrees=True)
    counts, inputs, outputs = dna.drivers
    defaults = {
        dna.channels[o]: float(values[i])
        for i, o in zip(inputs[: counts[0]], outputs[: counts[0]])
    }
    return {
        "rotation": pose.as_quat(),
        "translation": (dna.translations + delta[:, :3]) * 0.01,
        "scale": 1 + delta[:, 6:],
    }, defaults


def global_transforms(dna, local):
    bind = np.tile(np.eye(4), (len(dna.joints), 1, 1))
    bind[:, :3, :3] = (
        Rotation.from_quat(local["rotation"]).as_matrix() * local["scale"][:, None]
    )
    bind[:, :3, 3] = local["translation"]
    for i, parent in enumerate(dna.parents):
        if parent > i:
            raise ValueError("Expected parent-first DNA joints")
        if parent != i:
            bind[i] = bind[parent] @ bind[i]
    return bind


def skeleton(glb, dna, local, bind):
    for i, (name, parent) in enumerate(zip(dna.joints, dna.parents)):
        glb.add("nodes", {"name": name, **{k: v[i].tolist() for k, v in local.items()}})
        if parent == i:
            glb.doc["scenes"][0]["nodes"].append(i)
        else:
            glb.doc["nodes"][parent].setdefault("children", []).append(i)
    inverse = np.linalg.inv(bind).transpose(0, 2, 1).astype("<f4")
    glb.doc["skins"] = [
        {"joints": list(range(len(bind))), "inverseBindMatrices": glb.accessor(inverse)}
    ]


def bake_reference(xyz, normals, weights, targets, defaults, palette):
    """Reference geometry at a fixed pose, retaining every nonzero DNA influence."""
    points = xyz.astype(float)
    for key, (vertices, delta) in targets.items():
        if defaults[key]:
            points[vertices] += delta * defaults[key]
    joints, factors = influences(weights, np.arange(len(points)))
    transform = np.einsum("vijk,vi->vjk", palette[joints], factors)
    linear = transform[:, :3, :3]
    moved = np.einsum("vij,vj->vi", linear, points * 0.01) + transform[:, :3, 3]
    normal = np.einsum("vji,vj->vi", np.linalg.inv(linear), normals)
    normal /= np.linalg.norm(normal, axis=1, keepdims=True)
    return (moved * 100).astype("f"), normal.astype("f")


def expression_clip(glb, dna, levels):
    # Resample the rig rather than interpolating the nonlinear correctives.
    time = np.linspace(0, 4, 121, dtype="<f4")
    amount = np.interp(time, [0, 0.5, 1.5, 2.5, 3.5, 4], [0, 0, 1, 1, 0, 0])
    poses = [rig_pose(dna, levels * v) for v in amount]
    clip = {"name": "Expression", "samplers": [], "channels": []}
    glb.doc["animations"] = [clip]
    timeline = glb.accessor(time, bounds=True)

    def curve(node, path, values):
        samples = np.asarray(values, dtype="<f4")
        if np.array_equal(samples.min(0), samples.max(0)):
            return
        if path == "weights":
            samples = samples.ravel()
        clip["channels"].append(
            {"sampler": len(clip["samplers"]), "target": {"node": node, "path": path}}
        )
        clip["samplers"].append({"input": timeline, "output": glb.accessor(samples)})

    for path in poses[0][0]:
        for i, values in enumerate(np.stack([pose[path] for pose, _ in poses], axis=1)):
            curve(i, path, values)
    for node, item in enumerate(glb.doc["nodes"]):
        if "mesh" in item:
            names = glb.doc["meshes"][item["mesh"]].get("extras", {}).get("targetNames")
            if names:
                curve(
                    node,
                    "weights",
                    [[weights[n] for n in names] for _, weights in poses],
                )


def influences(weights, ids, max_influences=0):
    limit = max(len(j) for w, j in weights)
    if max_influences > 0:
        limit = min(limit, max_influences)
    size = 4 * ((limit + 3) // 4)
    joints = np.zeros((len(weights), size), dtype="<u2")
    factors = np.zeros_like(joints, dtype="<f4")
    for i, (w, j) in enumerate(weights):
        if len(j) > limit:
            order = np.argsort(w)[::-1][:limit]
            w, j = w[order], j[order]
        joints[i, : len(j)] = j
        factors[i, : len(w)] = w / w.sum()
    joints[factors == 0] = 0
    return joints[ids], factors[ids]


def head_maps(raw, out, exe, character):
    dst = out / "head"
    dst.mkdir(exist_ok=True)
    skin_maps(
        raw / "Optional/TextureSynthesis/TS-1.3-F_UE_res-1024_nchr-153/compressed.ar",
        exe,
        dst,
        character,
    )
    for folder, names in [
        (
            "Lookdev_UHM/Eye/Textures",
            [
                "T_EyeSclera_D",
                "T_EyeSclera_N",
                "T_Iris001_01_D",
                "T_lacrimal_N",
                "T_Shared_Eye_AO",
            ],
        ),
        (
            "Lookdev_UHM/Teeth/Textures",
            ["T_Teeth_BaseColor", "T_Teeth_Normal", "T_Teeth_Masks_001"],
        ),
        ("Textures", ["T_RoughnessBake", "T_Gray_Head_D"]),
        ("Textures/Eyelashes", ["T_Eyelashes_L_Curl_Coverage"]),
    ]:
        for name in names:
            texture(raw / folder / f"{name}.uasset", exe, dst / f"{name}.png")
    for name in ("eyes_normal.png", "eyelashes_color.png"):
        (dst / name).write_bytes(
            (raw / "Optional/DCC/Defaults/Maps" / name).read_bytes()
        )
    # glTF preview of the eye. Keep both source images intact for a refractive material.
    eye = Image.open(dst / "T_EyeSclera_D.png").convert("RGB")
    iris = Image.open(dst / "T_Iris001_01_D.png").convert("RGB")
    radius = round(eye.width * 0.163)
    y, x = np.ogrid[-radius:radius, -radius:radius]
    mask = np.clip((radius - np.hypot(x, y)) * 32, 0, 255).astype("B")
    eye.paste(
        iris.resize((2 * radius, 2 * radius)),
        (eye.width // 2 - radius, eye.height // 2 - radius),
        Image.fromarray(mask),
    )
    eye.save(dst / "eye_preview.png")
    lashes = Image.open(dst / "eyelashes_color.png").convert("RGBA")
    # The DCC file carries an ICC profile. glTF derives color space from map usage.
    lashes.info.clear()
    lashes.save(dst / "lashes.png")
    return dst


def head(dna, dst, levels, path, *, reference=False, animate=False, max_influences=0):
    glb = GLB()
    pose, driven = rig_pose(dna, levels)
    neutral, zeros = rig_pose(dna, np.zeros_like(levels))
    bind = global_transforms(dna, neutral)
    if reference:
        palette = global_transforms(dna, pose) @ np.linalg.inv(bind)
    else:
        skeleton(glb, dna, neutral if animate else pose, bind)
        defaults = zeros if animate else driven
    for name, xyz, uv, normals, layout, tri, weights, targets in dna.meshes():
        part = name.split("_")[0]
        color, normal, mode = None, None, "OPAQUE"
        if part == "head":
            color, normal = dst / "albedo.png", dst / "normal_hf.png"
        elif part in ("eyeLeft", "eyeRight"):
            color, normal = dst / "eye_preview.png", dst / "eyes_normal.png"
        elif part == "teeth":
            color, normal = dst / "T_Teeth_BaseColor.png", dst / "T_Teeth_Normal.png"
        elif part == "eyelashes":
            # The authored DCC alpha includes subpixel lashes. A cutout outline
            # replaces them with a few opaque tips.
            color, mode = dst / "lashes.png", "BLEND"
        else:
            mode = "BLEND"
        ids, tex, _ = layout.T
        uv[:, 1] = 1 - uv[:, 1]
        if part == "head":
            surface = xyz
        if reference:
            xyz, normals = bake_reference(
                xyz, normals, weights, targets, driven, palette
            )
            glb.mesh(
                name, xyz[ids] * 0.01, uv[tex], normals[ids], tri, color, normal, mode
            )
            continue
        morphs = {}
        for key, (vertices, delta) in targets.items():
            if animate and not driven[key]:
                continue
            offsets = np.zeros_like(xyz)
            offsets[vertices] = delta * 0.01
            morphs[key] = offsets[ids]
        # In the groom DNA normals are in position order even across UV splits.
        glb.mesh(
            name,
            xyz[ids] * 0.01,
            uv[tex],
            normals[ids],
            tri,
            color,
            normal,
            mode,
            influences(weights, ids, max_influences),
            morphs,
            defaults,
        )
    if animate:
        expression_clip(glb, dna, levels)
    glb.save(path)
    return surface


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, default=Path("/tmp/bioforge-mh-pure"))
    parser.add_argument(
        "--importer", type=Path, default=Path.home() / "code/mirai-unreal"
    )
    parser.add_argument(
        "--jaw", type=float, default=0.65, help="jawOpen raw weight (0 to 1)"
    )
    parser.add_argument(
        "--character", type=int, default=1, help="TextureSynthesis row (1 to 153)"
    )
    parser.add_argument(
        "--control",
        action="append",
        default=[],
        metavar="NAME=VALUE",
        help="additional raw DNA control, e.g. CTRL_expressions.eyeBlinkL=1",
    )
    group = parser.add_mutually_exclusive_group()
    group.add_argument(
        "--reference",
        action="store_true",
        help="evaluate the complete pose as geometry",
    )
    group.add_argument(
        "--clip",
        action="store_true",
        help="animate the selected DNA controls and driven correctives",
    )
    parser.add_argument(
        "--max-influences",
        type=int,
        choices=(0, 8),
        default=0,
        help="limit clip skin weights for comparisons (0 keeps all)",
    )
    parser.add_argument(
        "--head-only", action="store_true", help="only extract the head GLB"
    )
    parser.add_argument(
        "--head-out", type=Path, default=None, help="custom output path for head GLB"
    )
    card_options(parser)
    args = parser.parse_args()
    if not 0 <= args.jaw <= 1:
        parser.error("--jaw must be in [0,1]")
    if args.max_influences and not args.clip:
        parser.error("--max-influences is available only with --clip")
    raw, out = args.root / "raw", args.root / "out"
    out.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=args.root) as tmp:
        exe = decoder(Path(tmp), args.importer)
        dna = DNA(raw / "Optional/Grooms/GroomMesh/MH_Groom_Head_DNA.uasset")
        levels = raw_controls(dna, args.jaw, args.control)
        if args.clip and not levels.any():
            parser.error("--clip needs at least one active control")
        dst = head_maps(raw, out, exe, args.character)
        kind = "reference" if args.reference else "clip" if args.clip else "pure"
        path = args.head_out or out / f"mh_head_{kind}.glb"
        surface = head(
            dna,
            dst,
            levels,
            path,
            reference=args.reference,
            animate=args.clip,
            max_influences=args.max_influences,
        )
        if not args.head_only:
            samples = groom_samples(raw, exe, surface)
            for style in (*(args.style or DEFAULT_STYLES), BROWS):
                hair(raw, out, exe, style, samples, args.card_normal_blend)
