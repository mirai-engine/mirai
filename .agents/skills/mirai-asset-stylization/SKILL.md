---
name: mirai-asset-stylization
description: "Stylize realistic, photogrammetric, Fab or external 3D assets and game ports into
  Mirai's grounded stylized PBR look (modern Fortnite Ch. 5/6, Astro Bot, Uncharted 4, Ghost of
  Tsushima). Use when simplifying high-frequency textures/geometry automatically with Rule #0
  fidelity, 70/20/10 detail hierarchy, shader-aware materials, Pose-Space QEM and controlled
  asset-only comparisons."
---

# Grounded stylized PBR asset conversion

## Map

- [Target games](../../../AGENTS.md#principles) and [porting workflow](../mirai-porting/SKILL.md).
- [Importing art](../mirai-imports/SKILL.md) and
  [material rows](../mirai-rendering/references/materials.md#material-row).
- [Visual stills QA](../mirai-playtesting/SKILL.md#mode-2--visual-stills-and-reference-qa) and
  [image comparison](../mirai-agent-api/references/image.md#comparing-images-mirai-image).

## Workflow

Follow the **Rule #0 + 70/20/10 + Asset-Only V1/V2 CLI Auto** pipeline: transform existing assets
deterministically without inventing props or hiding asset results behind relighting.

### 1. Visual target and Rule #0

- **Target look:** grounded stylized PBR—real proportions, crisp bevels and planes catching light,
  clean medium-frequency materials, distinct roughness per material class and physically plausible
  GI (Mirai PBR Neutral tonemapper; never introduce ACES).
- **70/20/10 detail hierarchy:** keep ~70% of surfaces visually quiet, ~20% clean medium-frequency
  structure (major folds, mineral ledges, wood planks, seams, panels, wear) and ~10% focal accents.
- **Rule #0 (strict semantic fidelity):** invent zero props, clocks, signs, lettering, decals or
  painted bands; preserve silhouettes, pivots, attachment sockets, meaningful age/wear, narrative
  debris and broken-vs-functioning fixture states.

### 2. Inventory, repair baseline and route by asset class

Before stylizing, inventory meshes, triangles, UVs (unique 0–1 bake vs world/triplanar tiling),
material slots, shader programs, `COLOR_0` usage, skeletons/morphs, collisions and scene lights.
Fix technical import defects **first** (virtual normal unpacking, masked foliage shadows, sRGB,
gloss/roughness decoding, missing maps) and capture a clean **corrected baseline** so comparisons
never credit importer fixes to stylization.

| Asset class | Geometry pass | Material & texture pass |
| --- | --- | --- |
| Unique-UV baked rock / rigid scan | Bilateral normal planarization + min-angle-guarded QEM (`>=25–30 deg`, `Planar Grounded`) | Coupled bilateral + deterministic despeckle + normal-pit attenuation (`2K` hero / `1K` distant); keep baked UV normal |
| World / triplanar tiling rock or cliff | `Planar Grounded` (bilateral planarization + QEM / feature-constrained cleanup) | Clean shared tiling `1K` (albedo BC7 + normal BC5) + lightweight `512` per-rock macro mask (AO/wear/strata) |
| Organic hero prop / flora / fabric | Standard attribute-aware QEM (keep organic silhouettes; never planarize) | Anisotropic Kuwahara -> Real-ESRGAN `4K` (close-up hero) or `2K` (play budget); clean 2K bilateral -> Real-ESRGAN when markings are delicate |
| Realistic hard-surface (Fab/kit) | Selective planar QEM + selective bevels + Weighted Normals | Material-class cleanup and distinct roughness ranges |
| Old low-poly prop | Selective bevels + Weighted Normals | Cautious de-lighting + clean 2K upscale from original resolution |
| Rigged character / creature | **Pose-Space / Skinning-Aware QEM** across real animation keyframes (keep 100% native weights) | Anisotropic Kuwahara -> Real-ESRGAN hero albedo (`2K`) + slope-filtered normal (`1K`/`2K`); preserve original roughness/ORM maps and scalar values verbatim (only clean micro-noise in existing maps) |
| Terrain / foliage | Preserve silhouette and wind/mask contracts | Broad/medium frequency cleanup, coherent roughness |
| Glass / layered / emissive | Preserve parts, sockets and readable text | Inspect shader contract before any material edit |

### 3. Material and texture pass (V1 — deterministic, shader-aware)

- **Match the UV architecture:** never replace a unique-UV baked rock with generic triplanar tiling
  (loses baked sculpted normals and softens detail), and never force a world/triplanar boulder into
  a stretched unique UV map (creates smeared low-LOD patches).
- **Albedo cleanup:** de-light baked illumination when present; pad UV islands (Telea/dilation) or
  use tile-safe wrapping to prevent seams. Protect readable text, logos, masks and source color
  families.
  - **Organics / hero props / cloth:** **anisotropic Kuwahara -> Real-ESRGAN** (`4K` close-up hero,
    `2K` standard play) produces crisp painterly-yet-grounded PBR surfaces without photographic
    grit. Always start upscaling from clean 2K (or original) inputs—never from a blurry 1K pass.
  - **Rocks / scanned mineral surfaces:** use **coupled bilateral filtering + deterministic
    dark-speckle removal** (morphological close/median lift) instead of Kuwahara. **Restrict
    dark-speckle lift strictly to scanned rocks/photogrammetry**—never apply it to rusted metal,
    industrial machinery, painted surfaces or aged wood, where it erases grime, rust streaks and
    Rule #0 weathering and makes worn assets look factory-new.
  - **Rusted metal / aged machinery / weathered wood:** use gentle anisotropic Kuwahara or
    tight-range bilateral filtering that groups rust and grime into readable painterly patches
    instead of erasing them, paired with separated roughness (satin painted metal vs matte rust)
    and matching roughness across overlapping wall decals so decal boundaries never pop out.
- **Normals (coupled, never raw RGB blur):** **never** apply RGB blur or Kuwahara directly to
  tangent-space normal maps. Filter/attenuate slopes in gradient/height space, attenuate micro-pits
  matching albedo despeckling, and renormalize unit vectors. Rely on Mirai's visibility-buffer
  Specular AA instead of over-flattening maps.
- **Shader-aware roughness and layers (never invent material properties):** inspect how the
  material shader consumes roughness (e.g. custom `gloss_range` or layered shaders instead of
  unused scalar roughness). **Preserve the source asset's roughness, metallic and surface finish
  deterministically**—never invent glossy vinyl, shiny visors/lenses, painted roughness masks or
  global scalar overrides that did not exist in the original material. Only modify roughness to
  clean high-frequency noise inside an existing roughness/ORM map (preserving its original mean
  and contrast per region) or to repair a proven legacy import defect (such as a broken mirror-like
  `gloss_range` floor). If a material genuinely spans mixed classes in source maps, keep its
  per-pixel map rather than collapsing it to one scalar.
- **Hero rigged character & creature textures:** run **anisotropic Kuwahara -> Real-ESRGAN** (or
  tight bilateral -> Real-ESRGAN) from clean original/2K maps with coupled slope-filtered normals
  rather than reusing blurry 1K/512 generative passes that wash out facial features, cloth seams
  and skin texture.
- **VRAM and compression physics:** at fixed BC7/BC5 resolution, VRAM stays fixed regardless of how
  clean a texture is (and zstd saves only ~10–35% on disk). Real 4x VRAM and disk reductions come
  from stepping down resolution once micro-noise is gone (`2K` hero albedos -> `1K` normals/ORM ->
  `512` hair/gloves/secondary maps, plus shared tiling pools across biome rocks and scalar
  roughness where flat).

### 4. Geometry pass (V2 — automated headless CLI)

Run repeatable headless scripts plus native recook without manual sculpting:

- **One core simplifier with class-specific guards:** attribute-aware double-precision QEM
  (preserving UV seams, paired wedges, link condition and normals) is the default simplifier across
  all asset classes, configured by asset type:
  - **Rocks & dense scans (`Planar Grounded`):** run bilateral face-normal filtering + bounded
    plane projection first, then QEM / feature-constrained cleanup enforcing minimum triangle angle
    `>=25–30 deg` (eliminating slivers and dark pinched folds) and zero UV flips; bake clean
    curvature/AO only if `COLOR_0` is unused by the shader.
  - **Organic hero props:** run attribute-aware QEM directly without planarization so rounded lobes,
    caps and rims keep smooth organic silhouettes.
  - **Hard-surface / architecture:** selective planar simplification -> selective bevel -> Weighted
    Normals -> verify UVs and shading.
- **Rigged characters (`Pose-Space / Skinning-Aware QEM`):**
  - Accumulate geometric + normal quadric error across **multiple real deformed keyframes** from
    the character's `.anim` clips (bind + extreme leg/knee/hip/elbow/shoulder bends), plus
    skinning-weight divergence weighting and link-condition manifold checks.
  - Preserve **100% of bones, morph targets and native skinning influences** (up to 8 weights; never
    truncate to 4 influences, which causes multi-millimetre deformation drift).
  - **Automatic hard-feature & circular-rim protection:** detect small connected islands, rigid
    head-attached accessories and high-curvature tight-radius cylinders/rings (eye rings, lenses,
    gas-mask filter canisters, facial teeth, buckles) and preserve them at >=95–100% resolution so
    circles never facet and thin teeth never twist normals and darken.
  - **Posed RT shadow proxy guard:** omit optional coarse bind-space ray cuts on reduced skinned
    meshes when full visible geometry is resident; coarse bind-space shadow proxies can protrude
    across posed hip/thigh bends and cast black wedges onto smooth cloth.
- **Native recook:** preserve `Asset_Id`, `owner`, collisions, navmesh, scene lights and debris.
  Verify material/recook passes are **idempotent** (a second run makes zero changes).

### 5. Explicit non-defaults and benchmarked discards

Do **not** use these methods in automatic stylization pipelines:

- **VSA (Variational Shape Approximation / planar-proxy remeshing):** introduces angular steps in
  crevices, facets organic rims and shifts UV alignment without reducing budgets.
- **Quad-Guided / curvature-aligned remeshing:** negligible visual gain once triangulated for GPU,
  worse minimum triangle angles than `Planar Grounded` and no storage savings.
- **Voxel Remesh on photogrammetric rocks or rigged characters:** turns rocks into rounded potatoes
  by erasing ledges, and destroys character skeletons/weights.
- **Synthetic procedural tiling `Detail Normal` maps** on rocks, organics or cloth: adds uniform
  orange-peel/dimpled noise (especially visible on smooth fabric hoods and stylized organic forms).
- **Kuwahara filtering on tiling rocks:** generates wavy zebra/marbled bands.
- **Unconstrained GenAI albedo-only repaints:** breaks correspondence with original normal/roughness
  maps so old photographic craters bleed through.
- **Downscaling to blurry 1K before upscaling** (`FSRCNN` or `Real-ESRGAN`): permanently destroys
  edges; upscale only from clean 2K/source maps.
- **Aggressive raw QEM on noisy scans without planarization/angle guards:** creates sliver triangles
  and pinched dark creases.
- **Truncating rigged skinning to 4 bone weights:** introduces measurable pose drift (up to >10 mm).
- **Dark-speckle lift on metal, machinery or aged wood:** erases rust streaks, grime and Rule #0
  weathering, turning worn props factory-new.
- **Tinting global `Sky Light` or interior lights during exterior atmosphere passes:** tinting
  `Sky Light` cyan/blue leaks into enclosed interiors through DDGI probes, and tinting interior
  lights red or crushing EV muddies interiors; keep `Sky Light` neutral under `PBR_Neutral` and
  style only visible sky background, distant fog and exterior lights.
- **Image-to-3D reconstruction (e.g. Hunyuan3D), Borderlands/ink outlines, blanket beveling,
  automatic debris deletion, relighting in asset-only comparisons, or activating broken fixtures.**

### 6. Controlled comparison and validation

Compare variants under identical camera, FOV, resolution, exposure, lights, fog, GI and preset
(Ultra Native, PBR Neutral):

| Variant | What changes |
| --- | --- |
| Corrected baseline | Repaired import/alpha/color only; original meshes, textures and lights |
| V1 materials only | Stylized textures and shader-aware materials under exact original lights |
| V2 materials + geometry | Automated CLI geometry + V1 under exact original lights |
| Optional atmosphere | Separate comparison listing every changed light, fog or exposure parameter |

Inspect both full silhouettes and 1:1 close-ups (plus animated joint-bend views for rigged
characters) before certifying. Gate major milestones with a fresh
[mirai-playtesting](../mirai-playtesting/SKILL.md#mode-2--visual-stills-and-reference-qa) Mode 2
reviewer to catch missing debris, faceted circular rings, darkened teeth, shadow-proxy wedges,
drifted material identity or shimmer.

## Invariants

- Never replace original lighting or delete scene objects to make stylization look stronger.
- Never invent roughness, metallic or glossy finishes that do not exist in the source material
  (keep source roughness/ORM verbatim except for noise cleanup or fixing broken legacy decoders).
- Never apply RGB blur/Kuwahara directly to tangent-space normal maps, Kuwahara to tiling rocks,
  synthetic tiling detail normals to stylized assets, or one roughness range across unrelated
  material classes.
- Never destroy rigs, native skinning weight counts, pivots, attachment sockets, collisions or
  `Asset_Id` identity during recook.
- Never rely on CPU deformation or bounding-box metrics alone; visually inspect circular facial
  features, teeth, cloth hoods and bent joints at 1:1 zoom.

## Verification

- Confirm idempotence (re-running material/recook passes yields zero changes), zero Vulkan/Metal
  validation or loader errors, clean `mirai scene check` and `mirai asset verify`, and measured
  triangle/disk/VRAM deltas (reporting unique vs shared biome pool separately when tiling).
- For rigged characters, confirm `0.000 mm` surviving-vertex drift, zero new non-manifold edges or
  duplicate faces, exact animation pose parity and clean bent-joint shadows.
- Confirm controlled before/after captures (same lights and cameras, verified in motion) pass
  [mirai-playtesting](../mirai-playtesting/SKILL.md#mode-2--visual-stills-and-reference-qa) Mode 2
  with Rule #0 intact.
