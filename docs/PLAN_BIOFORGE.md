# Plan: BioForge (parametric characters, creatures and gym anatomy)

First-party plugin (`plugins/bioforge`) for Mirai that lets agents and artists create, edit, fit,
dress and bake grounded stylized humans (*Uncharted 4*, *Ghost of Tsushima*, modern *Fortnite*
Ch. 5/6), procedural creatures/hybrids and anatomical gym exercise rigs (*Blue Gym Animation*
style), without generative 3D AI, C++ runtimes or legacy formats.

Nothing below is built yet. All decisions reflect the architectural audit against Mirai's native
systems (`plugins/animation`, `asset/morph.odin`, `plugins/hair_fiber`, `plugins/cloth`,
`shaders/subsurface.comp.slang`, `cook/rig`, `mirai-unreal`).

## 1. Architecture and engine contracts

- **Single first-party plugin, `editor/` only at first (`plugins/bioforge`).** Mirai plugin parts
  are `Runtime, Editor, Shaders, Assets, Recipes, Cook` (`project/manifest.odin`). Pure evaluation
  code lives in `plugins/bioforge/editor/eval/` (never importing `mirai:editor`), and compact baked
  tables live in `plugins/bioforge/editor/data/` (never under `assets/`, so they never bloat cooked
  games). Add a `runtime/` part only if an in-game character creator is later needed.
- **Native Mirai assets as the sole source of truth.** `bioforge.bake` emits standard `.mesh`,
  `.skeleton`, `.mat`, `.tex`, `.character` and `.prefab` files. Playback runs 100% on Mirai's
  existing runtime (`@morph/`, `Curve_Pose`, `Material_Live`, `Pose_Source`, `Multi_IK`,
  `Spline_IK`, `Bone_Dynamics`, `Hair_Fiber`, `Cloth`, `subsurface.comp.slang`).
- **On-demand `.glb` interchange bridge (`editor/`).** For agents or artists authoring new clothes
  or hairstyles in Blender and re-importing via `mirai import` (implemented in Phase 3 with
  round-trip tests for weights, morphs and names).
- **Mirai GPU/mesh limits respected by design.** `asset.MESH_MAX_SLOTS = 32` (`asset/mesh.odin`)
  and `abi.INSTANCE_VALUES_MAX = 16` (`render/abi/abi.odin`). Gym anatomical muscle highlighting
  uses <=16 dynamic muscle groups per entity, or splits anatomy into 3-4 child entities (torso,
  arms, legs, head -> up to 64 independently lit muscles) / an ID-masked `Muscle_Fiber` shader.
- **Shared schema from Day 1.** Humanoids and creatures share `parts`, `sockets` and `skeleton`
  descriptors so creatures are first-class rather than bolted on.

## 2. Cherry-picked sources and explicit exclusions

| Source | Take | Exclude |
| --- | --- | --- |
| `FramaLuna/biomodeling` | Odin engine architecture, declarative recipes, mm `fit`, geometric validation, procedural creature/hybrid engine. | Do not adopt mesh blindly (audit in Phase 0: closed mouth, adults only). |
| MPFB2 + Naver Anny | Primary canonical mesh candidate (Anny derives from MakeHuman, giving age + proportions near-free); sculpt own archetypes on top. | Blender runtime/UI. |
| UE6 / MetaHuman (`ue6-main`) | Port 3 algorithms to Odin: `WrapConformer`, `MeshResizing`, `RigMorphModule`. Study `TextureSynthesis` Painter-style subtle `BakedLightingStylized` + AO/curvature stack (at low opacity, also relevant to `mirai-asset-stylization`). | RigLogic (700-800 joints), Groom strands, `HairCardGenerator`, `MLDeformer`, Fortnite-UV-locked `TextureSynthesis` baked-light output as raw PBR albedo. |
| Chaos (`ChaosFlesh`) | **0% of FEM/XPBD solver.** Only the 3-parameter muscle activation formula from `ChaosFleshComputeMuscleActivationNode.h` so isometric holds still bulge: `width = (1 / sqrt(s)) * (1 + k * activation)`. | All tetrahedral FEM/XPBD simulation, caches and soft-tissue physics. |
| Meta MHR | Facial FACS expressions only if MPFB2 expressions are insufficient. | Neural pose correctives (author 8-12 clean own pose correctives). |
| Z-Anatomy | Named bone + ~40 key superficial muscle meshes for Gym mode. | Separate BodyParts3D import (Z-Anatomy covers it). |
| SKEL | Copy anatomical joint centers and rotation limits into a static table. | Full SMPL/SKEL model. |
| GNM, MyoSuite, OpenSim, VRoid, CharMorph | None. Hand-author ~10 activation curves per gym exercise. | Everything (avoid multi-dataset registration sprawl). |

**Hard exclusions:** no generative 3D AI, no Groom individual hair strands (only Sculpted Mesh +
`Hair_Fiber` Hair Cards), no tetrahedral FEM or GPU XPBD muscle/skin-sliding simulation, no iPhone
or TrueDepth dependency (Android-only capture later).

## 3. Domain design rules

- **Hair (`Mesh` + `Hair_Fiber` Cards):** Fortnite archetypes default to sculpted hair meshes;
  grounded stylized characters use 6-8 authored hair-card hairstyles wrapped to the skull (opaque
  scalp cap, 3-4 card layers, transferred smooth normals, root-to-tip variation, thin hairline
  cards) with `Bone_Dynamics`. Same card/mesh approach applies to creature manes, fur and feathers.
- **Gym mode (*Blue Gym Animation* style):**
  - Deform internal anatomy with the same volumetric cage as the body; project any vertex within
    2-4 mm of the skin inward; verify across 10-15 extreme poses.
  - Dedicated `muscle_fiber.slang` surface shader (UV `v` running tendon -> belly -> tendon) for
    visible muscle striations, pearlescent tendons, activation glow/saturation and optional
    translucent fresnel skin overlay (or full skinless anatomical view).
  - Restrict human anatomy overlay to `Grounded` and `Heroic` adults; creatures use parametric
    inter-bone muscles, never transferred human anatomy.
- **Fortnite / external skin outfit reuse (bridge in `mirai-unreal` + `bioforge`):**
  - **`reuse` (Phase 1):** keep imported mesh, weights and skeleton; follow the body via
    `Pose_Source` (name-matched bones) and keep extra cape/hair bones with `Bone_Dynamics` (`Cloth`
    only when cloth data exists). Require explicit slot/island selection for fused skins.
  - **`refit` (Phase 3):** common rest pose -> `WrapConformer`/`MeshResizing` wrap -> weight
    transfer -> penetration fix + bake-time body triangle removal with border margin + quality
    report (max penetration, stretch, unmatched bones).

## 4. Phases

### Phase 0: Spikes and canonical mesh decision (no production API or panel)

- **Spike A (Canonical mesh):** Compare `FramaLuna/biomodeling` vs. MPFB2/Anny on topology,
  mouth/teeth/tongue, eyes, UVs, skin weights, deformation and Anny age compatibility. Hard cap:
  3 days per external source.
- **Spike B (Gym visual & shader):** Prototype `muscle_fiber.slang` (visible fibers + tendons +
  activation glow + isometric bulge formula) under translucent fresnel skin on 6 muscles; check
  rendering order, readability and frame cost in Mirai.
- **Spike C (Fortnite `reuse`):** Run `Pose_Source` reuse on a real imported Fortnite skin
  (`mirai-ports-private/Fortnite`, Jonesy), documenting matched/unmatched bones, slot/island
  boundaries and extra hair/cape bone dynamics.
- **Accepted when** we have 3 visual captures and one locked canonical topology decision.

### Phase 1: Vertical slice (human + creature-ready schema)

- Shared schema (`parts`, `sockets`, `skeleton`).
- 2 own sculpted style archetypes (`Grounded`, `Fortnite_Heroic`), adult age, 15-20 controls +
  `fit`, 20 facial expressions, PBR facial color-zone skin synthesis.
- 1 sculpted hairstyle, 1 hair-card hairstyle, 1 `reuse` outfit.
- Native Mirai bake + minimal RPC: `bioforge.describe`, `create`, `edit`, `bake`, `inspect`.
- **Accepted when** an agent creates a playable animated character in Mirai without opening Blender.

### Phase 2: Gym anatomical mode

- ~40 visible `Muscle_Fiber` muscles (<=16 dynamic groups per entity or 3-4 child entities), ~12
  skin contraction morphs, SKEL joint-limit table.
- 3 reference exercises (squat, bench press, bicep curl) with barbell/dumbbell `Multi_IK`,
  `Foot_Grounding` and baked contraction/activation curves in `.anim`.

### Phase 3: Wardrobe (`refit`) and `.glb` round-trip bridge

- `WrapConformer` + `MeshResizing` outfit refit, body-masking at bake time, quality report.
- Native glTF/GLB exporter in `editor/` with round-trip verification (weights, morphs, names).

### Phase 4: Creatures

- First 2 families: quadruped and humanoid hybrid aligned to `cook/rig`, with parametric inter-bone
  muscles, procedural fur/scales/feathers/cards and the same bake/RPC pipeline.

### Phase 5+: Editor panel, full ages, expanded FACS and Android capture

- Visual Studio panel in Mirai editor over the RPC API.
- Child/elderly range from Anny and expanded 52-72 FACS expressions.
- Standalone Android monocular curve importer emitting standard `.anim` `@morph/` tracks.
