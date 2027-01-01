# /// script
# requires-python = ">=3.12"
# dependencies = ["numpy", "pillow", "scipy", "pypng", "opencv-python-headless"]
# ///
"""Offline hair study checks. Requires Odin on PATH."""

import json
import re
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import numpy as np
from PIL import Image

from extract_metahuman_pure import (
    CARD_NORMAL_BLEND,
    blend_normals,
    card_light,
    card_surface,
)
from metahuman_study import CUTOFF, ENGINE, SWEPT, install, study_atlas


class HairCards(unittest.TestCase):
    def test_coverage(self):
        # Clumps span a gradient of densities. Individual strands are subpixel at mip 4.
        rng = np.random.default_rng(7)
        density = np.linspace(0, 0.30, 512)
        raw = (rng.random((512, 512)) < density).astype("B") * 192
        raw[0, 0] = 32
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            Image.fromarray(np.stack([raw] * 4, axis=2)).save(folder / "attribute.png")
            study_atlas(folder)
            mask = Image.open(folder / "study" / "mask.png")
            self.assertEqual(mask.getchannel("A").getextrema(), (0, 255))
            self.assertEqual(mask.getpixel((0, 0))[3], 128)
            pixels = folder / "pixels"
            pixels.write_bytes(mask.tobytes())
            # Exercise the actual uncompressed mip cooker, including alpha quantization.
            source = folder / "mips.odin"
            source.write_text(f"""package main
import "core:os"
import "mirai:cook/textures"
main :: proc() {{
    pixels,err:=os.read_entire_file(os.args[1],context.allocator)
    assert(err==nil)
    built,e:=textures.build(textures.rgba8(pixels,512,512),
        {{alpha_coverage={CUTOFF},encoding=.Uncompressed}})
    assert(e==.None)
    defer textures.built_destroy(&built)
    assert(os.write_entire_file(os.args[2],built.mips[4])==nil)
    assert(os.write_entire_file(os.args[3],built.mips[5])==nil)
}}
""")
            attrs = re.search(
                r'CUSTOM_ATTRIBUTES :: "([^"]+)"',
                (ENGINE / "cook/build/world.odin").read_text(),
            )[1]
            subprocess.run(
                [
                    "odin",
                    "run",
                    source,
                    "-file",
                    f"-collection:mirai={ENGINE}",
                    f"-collection:kai={ENGINE}",
                    f"-custom-attribute:{attrs}",
                    f"-out:{folder / 'cook'}",
                    "--",
                    pixels,
                    folder / "4",
                    folder / "5",
                ],
                check=True,
            )
            for mip in (4, 5):
                alpha = np.fromfile(folder / str(mip), "B")[3::4] / 255
                n = 2**mip
                box = raw.reshape(512 // n, n, 512 // n, n).mean((1, 3)) / 255
                naive = np.sqrt(np.minimum(2 * box, 1))
                self.assertAlmostEqual(
                    (alpha >= CUTOFF).mean(), (raw > 0).mean(), delta=0.03
                )
                self.assertGreater(naive.mean() - alpha.mean(), 0.15)

    def test_geometry(self):
        xyz = np.array([[0, 0, 0], [1, 0, 0], [0, 1, 0], [0, 0, 1]], "f")
        faces = np.array([[0, 1, 2], [1, 3, 2]])
        uv = xyz[:, :2].copy()
        hull = np.tile(np.array([0.6, 0, 0.8], "f"), (4, 1))
        normal = blend_normals(xyz, faces, hull, CARD_NORMAL_BLEND)
        np.testing.assert_allclose(np.linalg.norm(normal, axis=1), 1, atol=1e-6)
        expected = 0.65 * hull[0] + 0.35 * np.array([0, 0, 1])
        np.testing.assert_allclose(
            normal[0], expected / np.linalg.norm(expected), atol=1e-6
        )
        np.testing.assert_allclose(blend_normals(xyz, faces, hull, -1), hull)
        np.testing.assert_allclose(blend_normals(xyz, faces, hull, 2)[0], [0, 0, 1])
        original = [a.copy() for a in (xyz, faces, uv)]
        with tempfile.TemporaryDirectory() as tmp, patch("subprocess.run"):
            np.ones(4, "f").tofile(Path(tmp) / "occlusion")
            normals, colors = card_surface(
                Path(tmp) / "decoder", xyz, uv, faces, Image.new("L", (1, 1)), 0.35
            )
            self.assertEqual(normals.shape, colors.shape)
            self.assertEqual(normals.shape, xyz.shape)
            self.assertEqual(normals.dtype, xyz.dtype)
        for a, b in zip(original, (xyz, faces, uv)):
            np.testing.assert_array_equal(a, b)

    def test_crevice(self):
        light = card_light(
            np.array([0, 0, 1, 2, 3, 4, 5]), [0.05, 0.15, 1, 0.95, 1, 1, 0.9]
        )
        self.assertTrue(np.all((0 <= light) & (light <= 1)))
        np.testing.assert_allclose(light[:2], 0.1)
        self.assertGreater(light[2, 0] - light[0, 0], 0.85)

    def test_install(self):
        with patch("subprocess.run") as run:
            run.return_value.stdout = (
                '{"entities":[{"id":1,"components":{"Animation":{}}}]}'
            )
            install(Path("."), Path("."), [SWEPT], {}, "dramatic")
        commands = [call.args[0] for call in run.call_args_list]
        (cook,) = [cmd for cmd in commands if "--alpha-coverage" in cmd]
        (edit,) = [
            json.loads(cmd[3]) for cmd in commands if "MetaHuman_Hair_Cards" in str(cmd)
        ]
        values = edit["values"]
        self.assertEqual(
            float(cook[cook.index("--alpha-coverage") + 1]), values["alpha_cutoff"]
        )
        self.assertEqual(
            values["maps"]["mask"]["texture"], edit["textures"]["root_uv_seed"]
        )
        for key in ("coverage_scale", "coverage_power"):
            self.assertEqual(edit["parameters"][key], 1)


if __name__ == "__main__":
    unittest.main()
