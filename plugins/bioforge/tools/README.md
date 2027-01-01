# BioForge reference studies

## Biomodeling

The editor evaluates the Biomodeling human at subdivision level one. The nine materials
include the study suit. The mouth is closed and this surface has no facial morph targets.
The creature evaluator keeps the source slots, vertex tint, UVs, normal strength and coverage.
The raptor has a separately shaded cornea. See the
[creature data](../editor/eval/creatures/README.md) and
[human credits](../editor/eval/bm_human/notices/README.md).

## MetaHuman cards and facial controls

This study is separate from `bioforge.create` and its fitted wardrobe. In particular,
`Sculpted_Short` in a human recipe still selects the solid short mesh. The study uses the
LOD0 card sets on their own source head.

Use a dedicated Mirai project with `animation` and `bioforge` enabled. The study writes under
`source/bioforge_study` and `assets/bioforge_study` and updates those files on repeat runs.
Start a GPU session first for the material edits. A session copy keeps the original project intact.
Use its returned project path throughout and stop the session when done.

The input folder holds `raw/` with the layout of `MetaHumanCharacter/Content` from a local
UE checkout. The required data includes the two groom binding meshes and groom head DNA,
the selected haircuts' LOD0 card meshes, binding packages and atlases, the eyebrow bake,
`Hair_M_Layered_baked.uasset` for the scalp under the longer style, the
TS-1.3-F 1024 skin model and metadata, eye, lash and tooth textures and the DCC defaults.
`--stubble` also reads the short beard and mustache bakes. The scripts read local inputs only.
The Odin texture decoder and mesh reader are those of the local `mirai-unreal` checkout.
Set `--importer` if its root differs from `~/code/mirai-unreal`.

```sh
uv run plugins/bioforge/tools/metahuman_study.py "$P" --root "$INPUT" --character 7 \
    --stubble --jaw 0.65 --control CTRL_expressions.mouthUpperLipRaiseL=0.45 \
    --control CTRL_expressions.mouthUpperLipRaiseR=0.45 \
    --control CTRL_expressions.mouthLowerLipDepressL=0.53 \
    --control CTRL_expressions.mouthLowerLipDepressR=0.53 \
    --control CTRL_expressions.mouthCornerPullL=0.39 \
    --control CTRL_expressions.mouthCornerPullR=0.34 \
    --control CTRL_expressions.eyeCheekRaiseL=0.3 \
    --control CTRL_expressions.eyeCheekRaiseR=0.35
```

Both scripts default to `Hair_S_SweptUp` and `Hair_M_Layered`. Select cuts explicitly with
repeatable `--style` options, including `--style Hair_S_Casual --style Hair_S_Messy`.
The study creates three scenes per selected cut.

- `_neutral.scene` holds the bind pose.
- `_reference.scene` holds the requested pose evaluated offline with every source influence.
- `_expression.scene` animates a four-second cycle. Compare Play at two seconds with the
  reference through the same named Camera. The controls are a diagnostic sweep.

The animated study bakes the DNA joint groups, driven blend shapes and pose-space correctives
of the chosen controls at 30 Hz. It keeps the eight largest influences per vertex for Mirai.
The brows and optional stubble use the authored tangent normal, root gradient and seed in
skin UVs. Their color, normal and roughness are baked once. The lashes use the DCC alpha.
The hair stays fixed in this head-only study.
The cards transfer from the Legacy02 binding using 100 radial basis samples. The offline
normal blend uses 35% area-weighted card normals and 65% smooth hull normals. Both tools
accept `--card-normal-blend` clamped to 0..1. Vertex visibility shares coincident corners only.
The study repacks layout 2 into the shader's roots and depth inputs at the original card UVs.
It applies `sqrt(min(2 * coverage, 1))` before filtering. The roots texture doubles as the
ray mask, with alpha coverage preserved at 0.33. Set both coverage parameters to one for
this texture. The standalone extractor retains the raw atlases.
Helmet maps have different UVs. The temporal mask follows the jitter of the view. A view
without temporal sampling uses the material cutoff. The game needs no strand solver.
The three lights in `portrait.json`, the brown pigment and the eyelid shadow strength
are art direction for this comparison. The study defaults to studio lighting. Rerun with
`--lighting dramatic` to write separate `_dramatic.scene` files with a 35 x 40 cm key.
`--scalp-fade` darkens the SweptUp scalp at fitted card contacts with a soft UV-space edge.
Run `uv run plugins/bioforge/tools/test_hair_cards_pipeline.py` for the CPU checks.

For the full 870-joint head with native targets and weights, use the standalone extractor
without `--clip` or `--reference`. This GLB exceeds Mirai's per-mesh limits. `--reference`
writes static evaluated positions and normals. `--clip` exports the curves and targets driven
by the selected inputs. Only the clip option allows `--max-influences 8`. The texture row
is independent of the reference head. These studies do not implement the complete live
RigLogic runtime or reproduce the UE material graph.

```sh
uv run plugins/bioforge/tools/extract_metahuman_pure.py --root "$INPUT" --head-only
```

## Bake the hm08 fitting model

Run from the Mirai checkout with uv and the repository's Odin compiler on PATH.
Place these two Git checkouts side by side under /tmp/bioforge-spike-a or pass their parent
directory with `--source DIR`.

| Directory | Repository | Commit |
| --- | --- | --- |
| mpfb2 | makehumancommunity/mpfb2 | 113dd36d0fc07068651ce4a9b12e9afd437e0f8e |
| anny | naver/anny | 8f35dc2df1c4062fd2fae86734f9705de50c0c2b |

```sh
uv run plugins/bioforge/tools/bake_hm08.py
uv run plugins/bioforge/tools/bake_hm08.py --verify
sha256sum plugins/bioforge/editor/data/human_hm08.bin
```

The first run needs NumPy in uv's cache or access to PyPI. The baker reads local files only.
Verification reads the saved BFHM v1 file and checks layouts using Odin's semantic export.
The expected SHA-256 is `08ac980e11fb693cb816a6d4d85ef50a8fe92d5f5b5f205544a166092280227f`.

## Data and conventions

The binary derives from CC0 MakeHuman hm08 geometry, default rig, weights and MPFB2 targets,
plus CC0 Face Units 01 targets distributed with Anny. No Blender or PyTorch runtime is needed.
The baker preserves welded skin IDs, rotates around Y, grounds the feet and flips OBJ V.
Eye and oral helpers split at UV seams. The teeth are proxy geometry.

Both archetypes use anatomical targets and a clavicle ridge on the original hm08 topology.
Traits use signed coefficients from -1 to 1 except age_adult, which runs from young (0) to
old (1). Positive gender moves toward the male reference. Expressions run from 0 to 1.
lipUpperUp combines both mouthUpperUp targets. Only skin vertices carry deltas in BFHM v1.
