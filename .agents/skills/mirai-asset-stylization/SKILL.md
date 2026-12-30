---
name: mirai-asset-stylization
description: "Stylize realistic, photogrammetric, Fab or external 3D assets and game ports into
  Mirai's grounded stylized PBR look (modern Fortnite Ch. 5/6, Astro Bot, Uncharted 4, Ghost of
  Tsushima). Use when simplifying high-frequency textures/geometry automatically with Rule #0
  fidelity, 70/20/10 detail hierarchy, shader-aware materials and controlled asset-only
  comparisons."
---

# Grounded stylized PBR asset conversion

## Map

- [Target games](../../../AGENTS.md#principles) and [porting workflow](../mirai-porting/SKILL.md).
- [Importing art](../mirai-imports/SKILL.md) and
  [material rows](../mirai-rendering/references/materials.md#material-row).
- [Visual stills QA](../mirai-playtesting/SKILL.md#mode-2--visual-stills-and-reference-qa) and
  [image comparison](../mirai-agent-api/references/image.md#comparing-images-mirai-image).

## Workflow

Follow the **Regla #0 + 70/20/10 + Asset-Only V1/V2 CLI Auto** pipeline: transform existing assets
deterministically without inventing props or hiding asset results behind relighting.

### 1. Visual target and Rule #0

- **Target look:** grounded stylized PBR—real proportions, crisp bevels catching light, clean
  medium-frequency materials, distinct roughness per material class and physically plausible GI.
- **70/20/10 detail hierarchy:** keep ~70% of surfaces visually quiet, ~20% clean medium-frequency
  structure (major folds, wood planks, seams, panels, wear) and ~10% concentrated focal accents.
- **Rule #0 (strict semantic fidelity):** invent zero props, clocks, signs, lettering, decals or
  painted bands; preserve silhouettes, pivots, attachment sockets, meaningful age/wear, narrative
  debris and broken-vs-functioning fixture states.

### 2. Inventory, repair baseline and classify assets

Before stylizing, inventory meshes, triangles, UVs, material slots, shader programs, `COLOR_0`
usage, skeletons/morphs, collisions and scene lights. Fix technical import defects **first** (alpha
blending, sRGB, normal orientation, gloss/roughness decoding, missing maps) and capture a clean
**corrected baseline** so comparisons never credit importer fixes to stylization.

| Asset class | Typical problem | Default processing |
| --- | --- | --- |
| Realistic hard-surface (Fab/kit) | Micro-noise, busy speculars | Material cleanup, selective bevels, material-class roughness |
| Photogrammetry / rigid scan | Dense triangles and surface noise | Voxel remesh, smooth, barycentric UV transfer, filtered bake |
| Old low-poly prop | Faceted edges, baked grime | Selective bevels, Weighted Normals, cautious de-lighting |
| Rigged realistic character | Pores, cloth noise, micro-wrinkles | Normal cleanup, SSS/sheen, protected-group smooth (keep rig) |
| Terrain / foliage | Noisy tiling, weak value hierarchy | Broad/medium frequency cleanup, coherent roughness |
| Hero machine / signage | Identity-defining parts and text | Preserve parts/sockets/text; repair alpha, keep weathering |
| Glass / layered / emissive | Shader-driven render semantics | Inspect shader contract before any material edit |

### 3. Material and texture pass (V1 — deterministic, shader-aware)

- **Albedo:** de-light baked illumination when present; pad UV islands (Telea/dilation) or use
  tile-safe wrapping to prevent seams. Apply bilateral or anisotropic Kuwahara filtering (run
  multiple passes when a single conservative pass stays too subtle) plus gentle medium-scale edge
  recovery. Protect readable text, logos, masks and source color families.
- **Normals:** **never** apply RGB blur or Kuwahara directly to tangent-space normal maps. Either
  filter the heightmap before normal generation, or attenuate high-frequency normal detail and
  renormalize unit vectors. Rely on Mirai's visibility-buffer Specular AA instead of over-flattening
  maps to hide renderer shimmer.
- **Shader-aware roughness and layers:** inspect how the actual material shader consumes roughness
  (for example, custom `gloss_range` or layered shaders instead of unused scalar roughness). Set
  ranges **by material class** (matte concrete/snow/rubber, satin wood/paint, controlled metal,
  glossy wet mud, cloth `fuzz`, skin `subsurface`, subtle `coat`)—never one global roughness clamp.

### 4. Geometry pass (V2 — automated headless CLI)

Run repeatable headless scripts (for example, `blender -b --python ...` plus project recook)
modifying original assets in place without manual sculpting:

- **Hard-surface / architecture:** selective planar simplification -> selective bevel -> Weighted
  Normals -> verify UVs and shading.
- **Photogrammetry / noisy rigid scans:** Voxel Remesh (starting scale ~1.5–3 cm for rocks/walls,
  ~4–6 mm for small props, tuned to viewing distance) -> corrective/Laplacian smooth -> exact
  barycentric UV transfer (`BVHTree`) -> bake curvature/AO (write `COLOR_0` only if the shader does
  not already use vertex colors for another purpose).
- **Rigged characters:** **never** Voxel Remesh or image-to-3D. Preserve 100% of bones, skin
  weights and morph targets; apply normal filtering, SSS/sheen, selective smoothing with locked
  vertex groups (eyes, mouth, fingers, seams) or rig-safe subdivision with creases.
- **Native recook:** preserve `Asset_Id`, `owner`, collisions, navmesh, scene lights and debris.
  Verify material/recook passes are **idempotent** (a second run makes zero changes).

### 5. Optional hero pass (V3) and explicit non-defaults

Use only when an identifiable hero defect justifies the extra cost: pixel-locked UV repaint
(inspect for UV bleed and semantic drift), subtle hero silhouette polish, or a separately labeled
atmosphere/relighting variant.

**Do not use as automatic defaults:**

- Image-to-3D reconstruction (e.g. Hunyuan3D)—breaks rigs, internal parts and semantic fidelity.
- Borderlands/ink black outlines or exaggerated early-cartoon proportions.
- Fixed percentage triangle-reduction targets or blanket beveling across all meshes.
- Automatic debris/clutter deletion by object name or size threshold.
- Turning on emissives or spawning lights based on material names without checking fixture state.
- Relighting, warm/cold grading or boosted intensities mixed into an asset-only comparison.

### 6. Controlled comparison and validation

Compare variants in full scene context (with surrounding terrain, foliage and characters) and in
motion:

| Variant | What changes |
| --- | --- |
| Corrected baseline | Repaired import/alpha/color only; original meshes, textures and lights |
| V1 materials only | Stylized textures and shader-aware materials under exact original lights |
| V2 materials + geometry | Automated CLI bevel/remesh/curvature + V1 under exact original lights |
| Optional atmosphere | Separate comparison listing every changed light, fog or exposure parameter |

Lock camera, FOV, resolution, exposure, time of day, lights, fog, GI and preset across shots. Gate
the final result with a fresh
[mirai-playtesting](../mirai-playtesting/SKILL.md#mode-2--visual-stills-and-reference-qa) Mode 2
reviewer to catch missing debris, lit broken fixtures, drifted material identity or shimmer.

## Invariants

- Never replace original lighting or delete scene objects to make stylization look stronger.
- Never apply RGB blur/Kuwahara directly to tangent-space normal maps or one roughness range across
  unrelated material classes.
- Never destroy rigs, pivots, attachment sockets, collisions or `Asset_Id` identity during recook.
- Never rely on bounding-box or global UV metrics alone; verify semantic fidelity visually.

## Verification

- Confirm idempotence (re-running material/recook passes yields zero changes), zero Vulkan/Metal
  validation or loader errors, clean `mirai scene check` and `mirai asset verify`, and measured
  triangle/VRAM/GPU deltas.
- Confirm controlled before/after captures (same lights and cameras, verified in motion) pass
  [mirai-playtesting](../mirai-playtesting/SKILL.md#mode-2--visual-stills-and-reference-qa) Mode 2
  with Rule #0 intact.
