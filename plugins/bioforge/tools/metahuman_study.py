# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "pillow", "scipy", "pypng", "opencv-python-headless"]
# ///
"""Build a native facial pose comparison from a local MetaHumanCharacter content tree."""

import argparse
import copy
import json
import subprocess
import tempfile
from pathlib import Path

import cv2
import numpy as np
from PIL import Image
from scipy.spatial import cKDTree

from extract_metahuman_pure import (
    DEFAULT_STYLES,
    DNA,
    card_options,
    decoder,
    groom_samples,
    hair,
    head,
    head_maps,
    raw_controls,
    texture,
)

ENGINE = Path(__file__).resolve().parents[3]
FOLDER = "bioforge_study"
SCALP_STYLE = "Hair_M_Layered"


SWEPT = "Hair_S_SweptUp"
CUTOFF = 0.33


def study_atlas(folder):
    # Only alpha gets coverage-preserving mips. Repack layout 2 at its own UVs
    # into the shader's roots/depth inputs, retaining its constant root V.
    coverage, depth, seed, _ = Image.open(folder / "attribute.png").split()
    alpha = coverage.point(lambda x: round(255 * min(1, 2 * x / 255) ** 0.5))
    neutral = Image.new("L", alpha.size, 128)
    mask = Image.merge("RGBA", (neutral, neutral, seed, alpha))
    study = folder / "study"
    study.mkdir(exist_ok=True)
    mask.save(study / "mask.png")
    Image.merge("RGB", (depth, depth, depth)).save(study / "depth.png")


def scalp_fade(dna, cards, size):
    # Project the contact region (within 6 mm) into the same UV chart as the skin.
    for name, xyz, uv, _, layout, tri, *_ in dna.meshes():
        if name.split("_")[0] == "head":
            distance, _ = cKDTree(cards).query(xyz * 0.01)
            ids, tex, _ = layout.T
            uv[:, 1] = 1 - uv[:, 1]
            pixels = np.rint(uv[tex] * size).astype("i")
            mask = np.zeros(size[::-1], "f")
            for face in tri[distance[ids[tri]].mean(axis=1) < 0.006]:
                cv2.fillConvexPoly(mask, pixels[face], 1)
            return cv2.GaussianBlur(mask, (0, 0), 10)
    raise ValueError("Missing head for scalp bake")


def facial_hair(raw, exe, folder, stubble, styles, fade):
    def field(name):
        return np.asarray(Image.open(folder / f"{name}.png"), dtype="f") / 255

    def save(name, pixels):
        Image.fromarray(np.clip(np.rint(pixels * 255), 0, 255).astype("B")).save(
            folder / f"{name}.png"
        )

    source = field("albedo")
    linear = np.where(
        source <= 0.04045, source / 12.92, ((source + 0.055) / 1.055) ** 2.4
    )
    size = (2048, 2048)
    linear = cv2.resize(linear, size, interpolation=cv2.INTER_CUBIC)
    normal = cv2.resize(field("normal_hf") * 2 - 1, size, interpolation=cv2.INTER_CUBIC)
    rough = cv2.resize(
        field("T_RoughnessBake")[:, :, 1], size, interpolation=cv2.INTER_CUBIC
    )

    def layer(category, style):
        path = (
            raw
            / "Optional/Grooms/GroomAssets"
            / category
            / style
            / f"{style}_baked.uasset"
        )
        atlas = texture(path, exe, folder / f"{style}_baked.png")
        # MF_BakedGroomTextures and MF_BakedGrooms_UI. RG encodes a tangent
        # normal, B the root-to-tip gradient and A the roughness seed.
        rgba = cv2.resize(np.asarray(atlas), size, interpolation=cv2.INTER_AREA)
        rgba = rgba.astype("f") / 255
        xy = rgba[:, :, :2] * 2 - 1
        z = np.sqrt(np.maximum(1 - (xy * xy).sum(2), 0))
        weight = np.minimum(5 * rgba[:, :, 2], 1)
        normal[:] += weight[:, :, None] * (np.dstack((xy, z)) - normal)
        rough[:] += weight * (0.45 + 0.30 * rgba[:, :, 3] - rough)
        linear[:] += weight[:, :, None] * (
            np.array([0.027, 0.014, 0.007], "f") - linear
        )

    def write(name):
        srgb = np.where(
            linear < 0.0031308,
            linear * 12.92,
            1.055 * np.maximum(0, linear) ** (1 / 2.4) - 0.055,
        )
        unit = normal / np.maximum(np.linalg.norm(normal, axis=2, keepdims=True), 1e-7)
        save(name, srgb)
        save(f"{name}_normal", unit * 0.5 + 0.5)
        save(
            f"{name}_roughness",
            np.dstack((np.ones_like(rough), rough, np.zeros_like(rough))),
        )

    layer("Eyebrows", "Eyebrows_M_Full")
    if stubble:
        layer("Beards", "Beard_S_Stubble")
        layer("Mustaches", "Mustache_S_Stubble")
    write("portrait")
    if fade is not None:
        original = linear.copy()
        linear *= 1 - 0.6 * fade[:, :, None]
        write("swept")
        linear = original
    if SCALP_STYLE in styles:
        layer("Hair", SCALP_STYLE)
        write("layered")


def install(project, out, styles, scalps, lighting):
    def mirai(*command, read=False):
        result = subprocess.run(
            [ENGINE / "mirai", *command, "--project", project],
            cwd=ENGINE,
            check=True,
            stdout=subprocess.PIPE if read else None,
        )
        if read:
            return json.loads(result.stdout)["entities"][0]

    def material(name, values, *, create=False, **settings):
        path = f"{FOLDER}/{name}.mat"
        key = (
            "path"
            if create and not (project / "assets" / path).exists()
            else "material"
        )
        params = {key: path, "values": values, **settings}
        mirai("rpc", "material.set", json.dumps(params), "--select", "path")
        return path

    def prefab(stem):
        return mirai("scene", "read", f"{FOLDER}/{stem}/{stem}.prefab", read=True)

    def maps(**paths):
        return {k: {"texture": f"{FOLDER}/{v}.tex"} for k, v in paths.items()}

    # The main mesh remains at source detail for comparisons. Blending during
    # import preserves all the card triangles until their coverage program is set.
    heads = ["neutral", "reference", "expression"]
    cards = [f"mh_{s.lower()}_cards" for s in styles]
    mirai(
        "import",
        "--folder",
        FOLDER,
        "--lods",
        "none",
        "--blend",
        "keep",
        *(out / f"{s}.glb" for s in heads + cards),
    )
    face = out / "head"
    skins = ["portrait", *scalps.values()]
    mirai(
        "import",
        "--folder",
        FOLDER,
        "--srgb",
        *(face / f"{prefix}.png" for prefix in skins),
    )
    mirai(
        "import",
        "--folder",
        FOLDER,
        "--normal-green-down",
        *(face / f"{prefix}_normal.png" for prefix in skins),
        face / "T_lacrimal_N.png",
    )
    mirai(
        "import",
        "--folder",
        FOLDER,
        "--data",
        face / "T_Shared_Eye_AO.png",
        *(face / f"{prefix}_roughness.png" for prefix in skins),
    )

    def skin(prefix):
        return {
            "two_sided": False,
            "roughness": 1,
            "subsurface": {"weight": 0.35, "radius": 0.004},
            "maps": maps(
                base_color=prefix,
                normal=f"{prefix}_normal",
                metallic_roughness=f"{prefix}_roughness",
            ),
        }

    materials = {
        style: material(prefix, skin(prefix), create=True)
        for style, prefix in scalps.items()
    }
    for name in heads:

        def part(label, actor=name, parameters=None, **values):
            options = {"parameters": parameters} if parameters else {}
            material(f"{actor}/{label}_lod0_mesh", values, **options)

        part("head", **skin("portrait"))
        for eye in ("eyeLeft", "eyeRight"):
            part(eye, program="BioForge_Eye", two_sided=False)
        part(
            "eyeshell",
            program="BioForge_Eye_Occlusion",
            parameters={"shadow_multiply": 0.65},
            two_sided=False,
            opacity=1,
            maps=maps(base_color="T_Shared_Eye_AO"),
        )
        part(
            "eyeEdge",
            opacity=0.015,
            roughness=0.12,
            two_sided=False,
            maps=maps(normal="T_lacrimal_N"),
        )
        # MetaHumanCharacterSkinMaterials assigns an empty material to saliva.
        part("saliva", opacity=0)
        part(
            "cartilage",
            opacity=1,
            alpha_mode="Opaque",
            two_sided=False,
            maps=maps(base_color=f"{name}/albedo"),
        )
        part("teeth", roughness=0.32, two_sided=False)
        part(
            "eyelashes",
            alpha_mode="Blend",
            opacity=1,
            two_sided=True,
            base_color=[0.022, 0.013, 0.009],
            specular_factor=0.3,
            roughness=0.59,
        )

    rig = json.loads(Path(__file__).with_name("portrait.json").read_text())
    stage = rig["studio"]
    if lighting == "dramatic":
        for entity in stage:
            change = rig["dramatic"].get(entity["name"])
            if change:
                if "scale" in change:
                    entity["scale"] = change["scale"]
                entity["components"]["Rect_Light"]["luminance"] = change["luminance"]
    suffix = "_dramatic" if lighting == "dramatic" else ""
    actors = {name: prefab(name) for name in heads}
    for style, stem in zip(styles, cards):
        directory = f"{FOLDER}/maps/{style}"
        mirai(
            "import",
            "--data",
            "--uncompressed",
            "--folder",
            directory,
            out / style / "study" / "depth.png",
            out / style / "tangent.png",
        )
        mirai(
            "import",
            "--data",
            "--uncompressed",
            "--alpha-coverage",
            str(CUTOFF),
            "--folder",
            directory,
            out / style / "study" / "mask.png",
        )
        mask = f"{directory}/mask.tex"
        material(
            f"{stem}/{style}",
            {
                "program": "MetaHuman_Hair_Cards",
                "two_sided": True,
                "alpha_mode": "Mask",
                "alpha_cutoff": CUTOFF,
                "opacity": 1,
                "maps": {"mask": {"texture": mask}},
            },
            textures={
                "attribute_map": "",
                "root_uv_seed": mask,
                "depth_ao": f"{directory}/depth.tex",
                "tangent_map": f"{directory}/tangent.tex",
            },
            parameters={
                "coverage_scale": 1.0,
                "coverage_power": 1.0,
                "melanin": 0.58,
                "redness": 0.19,
                "variation": 0.36,
                "shadow_strength": 0.7,
                "root_darkening": 0.15,
            },
        )
        groom = prefab(stem)
        groom.pop("id")
        for name, source in actors.items():
            actor = copy.deepcopy(source)
            if style in materials:
                surface = next(
                    c for c in actor["children"] if c["name"] == "head_lod0_mesh"
                )
                surface["components"]["Mesh_Renderer"]["material"] = materials[style]
            if name == "expression":
                actor["components"]["Animation"].update(
                    clip="Expression", loop=True, fade=0
                )
            scene = json.dumps({"entities": stage + [actor, groom]})
            mirai("scene", "write", f"{FOLDER}/{style}_{name}{suffix}.scene", scene)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "project", type=Path, help="dedicated Mirai project with BioForge enabled"
    )
    parser.add_argument("--root", type=Path, default=Path("/tmp/bioforge-mh-pure"))
    parser.add_argument(
        "--importer", type=Path, default=Path.home() / "code/mirai-unreal"
    )
    parser.add_argument("--character", type=int, default=7)
    parser.add_argument("--stubble", action="store_true")
    parser.add_argument("--jaw", type=float, default=0.65)
    parser.add_argument("--control", action="append", default=[], metavar="NAME=VALUE")
    card_options(parser)
    parser.add_argument(
        "--scalp-fade", action="store_true", help="darken SweptUp card roots"
    )
    parser.add_argument("--lighting", choices=("studio", "dramatic"), default="studio")
    args = parser.parse_args()
    styles = args.style or DEFAULT_STYLES
    scalps = {SCALP_STYLE: "layered"} if SCALP_STYLE in styles else {}
    project = args.project.resolve()
    raw = args.root.resolve() / "raw"
    out = project / "source" / FOLDER
    if not (project / "project.mirai").is_file():
        parser.error("expected a Mirai project")
    # material.set resolves named parameters in the running renderer's catalog.
    device = subprocess.run(
        [
            ENGINE / "mirai",
            "rpc",
            "engine.status",
            "--project",
            project,
            "--select",
            "device",
        ],
        check=False,
        cwd=ENGINE,
        stdout=subprocess.PIPE,
        text=True,
    )
    if device.returncode or not device.stdout.strip():
        parser.error(
            "start a Mirai session with a GPU to bind the eye and hair materials"
        )
    dna = DNA(raw / "Optional/Grooms/GroomMesh/MH_Groom_Head_DNA.uasset")
    levels = raw_controls(dna, args.jaw, args.control)
    if not levels.any():
        parser.error("the expression needs at least one active control")
    out.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory() as tmp:
        exe = decoder(Path(tmp), args.importer)
        dst = head_maps(raw, out, exe, args.character)
        surface = head(
            dna, dst, levels, out / "expression.glb", animate=True, max_influences=8
        )
        head(dna, dst, levels, out / "reference.glb", reference=True)
        head(dna, dst, np.zeros_like(levels), out / "neutral.glb", reference=True)
        samples = groom_samples(raw, exe, surface)
        fade = None
        for style in styles:
            cards = hair(raw, out, exe, style, samples, args.card_normal_blend)
            study_atlas(out / style)
            if style == SWEPT and args.scalp_fade:
                fade = scalp_fade(dna, cards, (2048, 2048))
                scalps[style] = "swept"
        facial_hair(raw, exe, dst, args.stubble, styles, fade)
    install(project, out, styles, scalps, args.lighting)


if __name__ == "__main__":
    main()
