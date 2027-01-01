# Third-party notices

Mirai Engine is licensed under [Apache-2.0](LICENSE) with the following exceptions.

- The data compressor in [std/compressor/data](std/compressor/data/LICENSE) uses MPL-2.0.
- The server code in [kai/hub](kai/hub/LICENSE), [online/service](online/service/LICENSE)
  and [tools/hub](tools/hub/LICENSE) uses AGPL-3.0.

The third-party work listed below retains its own licenses.
Each entry says where it ends up:

- **game**: in the binary of a game built with Mirai;
- **editor**: in the editor and the `mirai` tool, not in a game;
- **package**: shipped as a separate program or file in the engine package
  (`mirai package engine`);
- **server**: in the Kai server `mirai-hub` (`mirai build hub`).

A game shipped with Mirai must carry the notices of the entries marked **game** that it uses. The
texts of the licenses are at the [end](#license-texts).

## Libraries

- **SDL3** (zlib, © 1997-2026 Sam Lantinga), <https://libsdl.org>. The package and portable
  games include SDL3 3.4.2 from the SDL Windows distribution or the conda-forge Linux and
  macOS builds. Games use `SDL3.dll`, `libSDL3.0.dylib` or `libSDL3.so.0`.
- **GNU libiconv 1.18** (LGPL, © Free Software Foundation), <https://www.gnu.org/software/libiconv/>.
  The package and portable Linux games include the conda-forge shared library with the license
  in `libiconv.txt`. The [source](https://ftp.gnu.org/pub/gnu/libiconv/libiconv-1.18.tar.gz)
  and [build recipe](https://github.com/conda-forge/libiconv-feedstock) are available online.
- **Zig 0.14.1** toolchain and compiler runtime (MIT, © Zig contributors), <https://ziglang.org>.
  Mirai downloads the host toolchain on the first portable build. Portable Windows games
  include Zig and **MinGW-w64** (ZPL 2.1 and individual notices) runtime notices in
  `windows-runtime.txt`, <https://www.mingw-w64.org>.
- **stb** `stb_image` and `stb_vorbis` 1.22 (MIT or public domain; © 2017 Sean Barrett),
  <https://github.com/nothings/stb>. `stb_vorbis` in `third_party/stb_vorbis`, with the decoders
  of `shared.c` that share a setup. Game.
- **FreeType 2.14.3** (FreeType License; © The FreeType Project), <https://freetype.org>. Game.
- **cgltf** (MIT; © 2018-2021 Johannes Kuhlmann), <https://github.com/jkuhlmann/cgltf>. Editor.
- **ufbx 0.23.1** (MIT or public domain; © 2020 Samuli Raivio), <https://github.com/ufbx/ufbx>.
  Editor.
- **SQLite 3.54.1** (public domain), <https://www.sqlite.org>. Editor.
- **musl 1.2.5** (MIT; © 2005-2020 Rich Felker, et al.), <https://musl.libc.org>, as Alpine's
  `musl-dev` package builds it, fetched into `.deps/linux-arm64-musl`. Server: linked statically
  by `mirai build hub --target linux_arm64`.
- **compiler-rt 17.0.6** (Apache-2.0 WITH LLVM-exception; © LLVM Project contributors),
  <https://compiler-rt.llvm.org>, its `libclang_rt.builtins-aarch64.a` as Alpine's `compiler-rt`
  package builds it, fetched into `.deps/linux-arm64-compiler-rt`. Server: linked statically by
  `mirai build hub --target linux_arm64`.
- **Odin** `base`, `core` and `vendor` (BSD-3-Clause; © 2016-2025 Ginger Bill),
  <https://odin-lang.org>. Game; the compiler, in the package.
- **Slang** (Apache-2.0 with LLVM exception; © Slang contributors), <https://shader-slang.org>.
  Package.
- **SPIRV-Tools and SPIRV-Cross** (Apache-2.0; © The Khronos Group Inc.),
  <https://github.com/KhronosGroup>. Package, from conda-forge.
- The SPIR-V tools carry the conda-forge shared runtimes for their platform. Linux uses
  [GCC 15.3](https://ftp.gnu.org/gnu/gcc/gcc-15.3.0/) libstdc++ and libgcc (GPL-3.0 with
  GCC Runtime Library Exception). macOS uses LLVM libc++ (Apache-2.0 with LLVM exception).
  Windows uses the Microsoft Visual C++ 2015-2022 runtime. Their notices are in
  `.deps/spirv-tools`.

FreeType: portions of this software are copyright © 2026 The FreeType Project
(www.freetype.org). All rights reserved. Its licenses are in `third_party/freetype/LICENSE.TXT`
and `FTL.TXT`.

Slang, the SPIR-V tools and Odin ship in the engine package with the license files of their own
folders, which include the notices of the work they carry.

## Adapted code

Parts of Mirai are rewrites in Odin or Slang of the algorithms of these projects. Their notices
are kept here and, where the license asks for it, in the header of the file.

- **BioForge** (editor) adapts the Odin human and creature generators and data in
  [Biomodeling](https://github.com/FramaLuna/biomodeling/tree/26398972906232e13594984687654f7341765254).
  See the
  [creature provenance](plugins/bioforge/editor/eval/creatures/README.md).
  The raptor iris uses `eyes/materials/brownlight_eye.png` from the
  [MakeHuman system assets](https://files.makehumancommunity.org/asset_packs/makehuman_system_assets/)
  (CC0, Data Collection AB, Joel Palmius and Jonas Hauquier).
  The MetaHuman extraction tool reads Epic's DNA, texture synthesis and groom formats from a
  local Unreal Engine checkout. It follows RigLogic's pose space deformations and
  GroomBindingBuilder's radial basis binding. The shader and face bake use the
  HairCardsAttributeCommon layouts, HairShadingCommon pigmentation and the
  MF_BakedGroomTextures channel conventions. The card normals and baked visibility use the
  techniques described by Yibing Jiang at [SIGGRAPH 2016](https://advances.realtimerendering.com/s2016/).
  `plugins/bioforge/editor/eval/ue_conformer.odin`, `ue_snap_conformer.odin`, `ue_nrr.odin` and
  `ue_pca.odin` adapt the mesh conforming, volumetric rig morph, sparse non-rigid registration and
  regional PCA algorithms of Epic Games' MetaHuman / CharacterMeshConformer plugins in pure Odin
  (editor, subject to the Unreal Engine EULA for users with licensed access; no proprietary Epic
  assets or binaries are distributed in this repository).

- **BLAKE3** (CC0 1.0, Apache-2.0, or Apache-2.0 with LLVM exceptions;
  © 2019 Jack O'Connor and Samuel Neves), <https://github.com/BLAKE3-team/BLAKE3>.
  `std/blake3`, translated from the reference implementation under CC0 1.0, with test vectors.
  Game.
- **Jujutsu `jj-lib`** (Apache-2.0; © 2020 The Jujutsu Authors), <https://github.com/jj-vcs/jj>,
  and **imara-diff** (Apache-2.0; © Pascal Kuthe), <https://github.com/pascalkuthe/imara-diff>.
  `std/diff`, the histogram line diff over interned lines and the three-way merge of its hunks,
  altered. Server and editor.
- **eco** (MIT; © 2026 The Mirai Authors), <https://github.com/mirai-engine/eco>, commit
  `b5c2487`. `transport`, its `src/transport` with its tests, altered: an endpoint or a connection
  with no memory to begin is refused, no child process inherits its sockets, a refusal carries a
  code of the application (the one addition to the wire), datagrams keep room for the extension,
  messages may be ordered, a coordinator may end a relay, and the congestion control allows for
  jitter. Game, server and editor.
- **Clay v0.14** (zlib; © 2024 Nic Barker), <https://github.com/nicbarker/clay>.
  `ui/layout_tree.odin`, altered. Game.
- **MikkTSpace** (zlib; © 2011 Morten S. Mikkelsen), <https://github.com/mmikk/MikkTSpace>.
  `std/geom/tangents.odin`, altered. Game.
- **Box2D and Box3D** (MIT; © Erin Catto), <https://github.com/erincatto/box2d>.
  `plugins/physics/runtime/sim`, the drag of `plugins/physics/runtime/step.odin` and
  `std/spatial/dynamic_tree.odin`. In `collide.odin`, the edges left out by inscribed spheres are
  an idea of Dirk Gregorius and Cairn Overturf that Box3D uses; in `ccd.odin`, so is the rule for
  what slides over a mesh. Game.
- **bbox3d** (MIT; © 2026 José García), <https://github.com/Joseluk/bbox3d>.
  The edges left out by the nearest vertex in `plugins/physics/runtime/sim/collide.odin`, and
  `dynamic_tree_collide_subtrees` and `tree_leaves_split` of `std/spatial/dynamic_tree.odin`,
  adapted. Game.
- **Jolt Physics** (MIT; © 2021 Jorrit Rouwe), <https://github.com/jrouwe/JoltPhysics>.
  `gjk.odin`, `mesh.odin` and `contact.odin` of `plugins/physics/runtime/sim`, and the scale
  checks of `plugins/physics/runtime/step.odin` and `geometry.odin`. Game.
- **Water** (MIT; © 2023 Garrett Gunnell), <https://github.com/GarrettGunnell/Water>, and
  **FFT-Ocean** (MIT; © 2020 Ivan Pensionerov), <https://github.com/gasgiant/FFT-Ocean>, which the
  first credits for its JONSWAP. The second sea of another wind of
  `plugins/physics/runtime/sim/fluid_spectrum.odin` (`Distant_Sea`). Game.
- **dj_brdf.h** (public domain, Jonathan Dupuy), <https://github.com/jdupuy/dj_brdf>.
  The five slope moments of `beckmann::lrep` and their covariance, adapted to the mipmaps of
  `plugins/water/shaders/water_ocean_columns.comp.slang` and `water_ocean_surface.slang`.
  Mirai diagonalizes the covariance for its GGX material. Game.
- **Crest** (MIT, © 2019 Wave Harmonic and contributors),
  <https://github.com/wave-harmonic/crest>. The volume entry and exit tests in
  `Shaders/Helpers/WaterVolume.hlsl` informed the analytic intersections in
  `shaders/include/solid_cuts.slang` and rejection of invalid refraction taps in
  `shaders/include/glass_pass.slang`. Game.
- **Proland** (demo BSD-3-Clause, © 2008–2015 INRIA - LJK, CNRS - Grenoble University),
  <https://github.com/davidljung/proland>. The Gaussian footprint of a mode in the ocean
  demo's `variancesShader.glsl` informed `plugins/water/shaders/water.slang`. Mirai evaluates
  each wave directly and transfers its remaining power to a directional lobe. No lookup
  table, GLSL source or data from the demo is included. Game.
- **FLIP 1.7** (BSD-3-Clause; © 2020-2025 NVIDIA CORPORATION & AFFILIATES),
  <https://github.com/NVlabs/flip>. LDR-FLIP and HDR-FLIP of `cook/image/flip.odin`: its
  constants, separated filters, colour and feature differences and exposures through ACES, and a
  magma map of 17 of the stops of its table. Editor.
- **earcut** (ISC; © 2016 Mapbox), <https://github.com/mapbox/earcut>.
  `std/geom/triangulate.odin`. Game.
- **Delaunator** (ISC; © 2021 Mapbox), <https://github.com/mapbox/delaunator>.
  `std/geom/delaunay.odin`. Game.
- **meshoptimizer 1.3** (MIT; © 2016-2026 Arseny Kapoulkine),
  <https://github.com/zeux/meshoptimizer>.
  `std/geom/simplify.odin`, `cluster.odin` (with the triangle order of
  `meshopt_optimizeMeshletLevel`), `partition.odin` and `cluster_dag.odin` (the builder of
  `demo/clusterlod.h` with the retry of its stuck groups and its limit of the error by edge
  length), and its rules for groups (error the
  largest of the children's and its own, sphere around theirs, a stuck group a root) in the groups
  of islands of `cluster_islands.odin`, plus the 16-edge / 16-vertex FIFO triangle coding concept
  (`indexcodec.cpp`) in `asset/mesh_page_code.odin`. Game. That retry where whole levels
  stop in `cook/import/levels.odin`, the vertex codec and the quaternion and exponential filters of
  `cook/import/gltf/meshopt.odin`. Editor.
- **SMOL-V** (MIT or Unlicense; © Aras Pranckevičius), <https://github.com/aras-p/smol-v>.
  The SPIR-V relative ID delta and opcode swizzle concepts in `asset/spirv.odin`. Game.
- **Lore** (MIT; © 2026 Epic Games, Inc.), <https://github.com/EpicGames/lore>.
  The streaming windows of the chunker of `store/chunk.odin`, and the reservation of a range of a
  pack under its lock, written outside it, a failed write giving its range back unless another
  was reserved after it, of `stage_write`, `reserve_locked` and `land_locked` in
  `store/pack.odin`, altered. Game.
- **Mesh2Motion** (MIT; © 2025 Scott Petrovic), <https://github.com/Mesh2Motion/mesh2motion-app>.
  The skinning solvers of `cook/rig/weights.odin`, altered. Editor.
- **ACL 2.1, Animation Compression Library** (MIT; © 2017 Nicholas Frechette),
  <https://github.com/nfrechette/acl>. The table of bit rates, the constant and default tracks,
  the rigid shells, the segments with their ranges, the blocks of animated tracks and the bit rate
  search in `std/anim/compress.odin`, the stream in `std/anim/sampled.odin`, local additive error
  measurement in `std/anim/delta.odin` and endpoint-preserving stripping and database quality tiers
  in `std/anim/database.odin`, altered. Game.
- **Motion-Matching** (MIT; © Daniel Holden), <https://github.com/orangeduck/Motion-Matching>.
  The features, their normalization by kind and the search bounded by runs of rows of
  `std/anim/matching.odin`, altered. Game, with the `animation` plugin.
- **Recast and Detour** (zlib; © 2009 Mikko Mononen),
  <https://github.com/recastnavigation/recastnavigation>. `std/ai/nav_*.odin` and the path
  following of `plugins/navigation/runtime/agents.odin`, altered. Game.
- **RVO2 Library** (Apache-2.0; © 2008 University of North Carolina at Chapel Hill),
  <https://github.com/snape/RVO2>. The obstacle lines of `std/ai/avoidance.odin`, altered. Game.
- **Steam Audio** (Apache-2.0; © 2017-2023 Valve Corporation),
  <https://github.com/ValveSoftware/steam-audio>. `audio/hrtf.odin`, `audio/binaural.odin`,
  `audio/direct.odin`, the mix per ear and the delay of a voice of `audio/mix.odin`, and the
  occlusion and transmission of `engine/audio/audio.odin`, altered. Game.
- **Audio EQ Cookbook** (W3C Software and Document License; © Robert Bristow-Johnson),
  <https://www.w3.org/TR/audio-eq-cookbook/>. The low-pass, high-pass, band-pass and peaking
  biquads of `audio/filter.odin`. Game.
- **miniaudio** (Unlicense or MIT No Attribution; © David Reid), <https://miniaud.io>. The
  delay with decay as feedback of `audio/delay.odin`, altered. Game.
- **Kira** (MIT or Apache-2.0; © Andrew Minnich), <https://github.com/tesselode/kira>. The
  parameters that glide to a value and the mappings by which they shape a sound, and the layers
  started on one clock time, of `engine/audio/layers.odin` and `asset/sound_set.odin`, altered.
  Game.
- **Godot Engine** (MIT; © 2014-present Godot Engine contributors, © 2007-2014 Juan Linietsky,
  Ariel Manzur), <https://github.com/godotengine/godot>. The Hermite resampling of
  `audio/mix.odin`, the loop points of `audio/wav.odin`, the limiter, the solo and the meters
  of `audio/bus.odin`, the steady ticks of `host/frame.odin`, the floor between two slopes of
  `plugins/physics/runtime/sim/character.odin`, the start of a process of
  `std/subprocess/subprocess_posix.odin`, the AgX of `shaders/include/display.slang` (its
  matrices and the allenwp curve, after the AgX base of Eary Chow that Blender uses, for an SDR
  display) and the cone-cone specular occlusion of `shaders/include/brdf.slang`, altered. Game.
- **Terrain3D 1.1** (MIT; © 2023-2026 Cory Petkovsek, Roope Palmroos, and Contributors),
  <https://github.com/TokisanGames/Terrain3D>. The layers of a point blended from those of the
  four texels around it of `plugins/terrain/shaders/terrain_surface.slang`, and the color and
  roughness painted over the layers of `plugins/terrain/shaders/terrain_layers.slang`, altered.
  Game, with the `terrain` plugin.
- **Odin** `core:os` (BSD-3-Clause; © 2016-2025 Ginger Bill), <https://odin-lang.org>. The start
  of a process of `std/subprocess/subprocess_posix.odin`, altered. Game.
- **taffy** (MIT; © 2018 Visly Inc., © 2026 Taffy Authors),
  <https://github.com/DioxusLabs/taffy>. The rounding to device pixels of
  `ui/layout_tree.odin`. Game.
- **ozz-animation** (MIT; © 2020 Guillaume Blanc),
  <https://github.com/guillaumeblanc/ozz-animation>. The aim at a point of `std/anim/ik.odin`.
  Game.
- **pbrt-v4** (Apache-2.0; © 1998-2020 Matt Pharr, Wenzel Jakob and Greg Humphreys),
  <https://github.com/mmp/pbrt-v4>. The watertight test of a ray and a triangle of
  `shaders/include/trace.slang` and `std/math/ray.odin`; the build of the light tree by
  the cost of its splits, with the bounds of the directions its lights shine in and the
  union of their cones, of `render/light_tree.odin`; and the bounds of those directions
  and the clamped cosine of a difference of `shaders/include/lighting.slang`. Game.
- **lightyear** (MIT or Apache-2.0; © the lightyear contributors),
  <https://github.com/cBournhonesque/lightyear>. The input delay of `net/clock.odin`. Game.
- **MaterialX** (Apache-2.0; © Contributors to the MaterialX Project),
  <https://github.com/AcademySoftwareFoundation/MaterialX>. The sheen fit of
  `shaders/include/brdf.slang`. Game.
- **Inigo Quilez, distance functions** (MIT; © Inigo Quilez),
  <https://iquilezles.org/articles/distfunctions>. The depth of a cone (`sdCappedCone`) in
  `std/math/revolution.odin`. Game.
- **Khronos PBR Neutral** (Apache-2.0; © The Khronos Group Inc.),
  <https://github.com/KhronosGroup/ToneMapping>. `shaders/include/display.slang`. Game.
- **Linearly Transformed Cosines** (BSD-2-Clause with a citation clause, its text
  [below](#ltc_code); © 2017 Eric Heitz, Jonathan Dupuy, Stephen Hill and David Neubelt),
  <https://github.com/selfshadow/ltc_code>, for the paper "Real-Time Polygonal-Light Shading
  with Linearly Transformed Cosines" (Heitz, Dupuy, Hill and Neubelt, ACM Transactions on
  Graphics 35(4), SIGGRAPH 2016, <https://eheitzresearch.wordpress.com/415-2/>). The fitted
  inverse transforms of the GGX lobe (`fit/results/ltc.js`), taken from three.js (MIT; ©
  2010-2026 three.js authors, `examples/jsm/lights/RectAreaLightTexturesLib.js`,
  <https://github.com/mrdoob/three.js>), as Bevy (MIT or Apache-2.0) also ships them in
  `crates/bevy_pbr/src/ltc/ltc.ktx2`. `render/ltc_ggx.bin`, stored as half floats, and
  `ltc_rect` of `shaders/include/lighting.slang`. Game.
- **AMD FidelityFX Super Resolution 3.1.4** (MIT; © 2024 Advanced Micro Devices, Inc.),
  <https://github.com/GPUOpen-LibrariesAndSDKs/FidelityFX-SDK>. `plugins/fsr/shaders/fsr3` (the
  upscaler, optical flow, frame interpolation and SPD headers, specialized for Mirai, with
  changes to pre-exposure, depth and motion sampling documented in `UPSTREAM.md`), the Slang ports
  `plugins/fsr/shaders/fsr3_*.slang`, and the pass sequence of `plugins/fsr/runtime/framegen.odin`,
  translated from `ffx_opticalflow.cpp`, `ffx_frameinterpolation.cpp` and `ffx_fsr3.cpp`. Game,
  with the `fsr` plugin.
- **Zstandard 1.5.7** (BSD-3-Clause; © Meta Platforms, Inc. and affiliates),
  <https://github.com/facebook/zstd>. MDC4's Huffman tables, bitstreams and histograms in
  `std/compressor/data` are modified Odin ports of the upstream entropy code (`huf_compress.c`,
  `huf_decompress.c`, `hist.c`, `bitstream.h` and `entropy_common.c`). MDC4 also uses the concepts
  of SIMD row hashing, sparse long-distance matching and repeating Huffman tables from Zstandard,
  with Mirai's own layout and search. See `std/compressor/data/LICENSE-zstd.txt`. Game.
- **XZ Utils** (0BSD) and the **LZMA SDK** (public domain). The x86-64 and ARM64 branch address
  transforms in `std/compressor/data/branch.odin` use the BCJ concept with original Odin SIMD
  scanning, operand layout and reversible translations. Game.
- **Bevy** (MIT or Apache-2.0; © the Bevy contributors), <https://github.com/bevyengine/bevy>.
  The band over which a level of the sun blends into the next, in
  `shaders/include/shadow_maps.slang` and `shaders/direct_maps.comp.slang`, the auto-exposure
  speed and transition defaults of `shaders/exposure_adapt.comp.slang`, and the sun's diffuse
  transmission shadowed by the sun's shadow maps in `shaders/direct_filter.comp.slang`,
  altered. Game.
- **Filament** (Apache-2.0; © Google LLC), <https://github.com/google/filament>. Multi-scattering
  energy compensation and anisotropic bent reflection references in `shaders/include/brdf.slang`,
  altered. Game.
- **OpenPBR Surface** (Apache-2.0; © Contributors to the OpenPBR Project),
  <https://github.com/AcademySoftwareFoundation/OpenPBR>. The surface reflectance model implemented
  in `shaders/include/brdf.slang` and `shaders/include/scene.slang`, altered. Game.
- **Tracy 0.14.2** (BSD-3-Clause; © 2017-2026 Bartosz Taudul),
  <https://github.com/wolfpld/tracy>. Wire protocol constants and records of
  `plugins/tracy/runtime/tracy_protocol.odin`, altered. Editor and game, with the `tracy` plugin.
- **LZ4** (BSD-2-Clause; © 2011-present Yann Collet), <https://github.com/lz4/lz4>. Block format
  constants and compression of `plugins/tracy/runtime/lz4.odin`, altered. Editor and game, with
  the `tracy` plugin.

The files derived from Apache-2.0 work note their adaptation here and, where applicable, in their
headers.

## Fonts and assets

- **Inter 4.1** (SIL OFL 1.1; © The Inter Project Authors), <https://rsms.me/inter>: Regular,
  Medium, SemiBold, their italics and Book (weight 360, optical size 14, instantiated from
  InterVariable with fontTools). Game, with `assets/fonts/Inter-LICENSE.txt`.
- **JetBrains Mono 2.304** (SIL OFL 1.1; © The JetBrains Mono Project Authors),
  <https://www.jetbrains.com/lp/mono>. Game, with `assets/fonts/JetBrainsMono-LICENSE.txt`.
- **Optional fonts** from [Google Fonts](https://github.com/google/fonts), SIL OFL 1.1. Game,
  with [the license](plugins/fonts/License.txt). Cinzel and Space Grotesk use static instances
  made with fontTools at weights 600 and 500.
  - **Chakra Petch SemiBold**
    Copyright 2018 The Chakra Petch Project Authors
    (https://github.com/m4rc1e/Chakra-Petch.git)
  - **Barlow Condensed SemiBold**
    Copyright 2017 The Barlow Project Authors
    (https://github.com/jpt/barlow)
  - **Cinzel SemiBold**
    Copyright 2020 The Cinzel Project Authors
    (https://github.com/NDISCOVER/Cinzel)
  - **Space Grotesk Medium**
    Copyright 2020 The Space Grotesk Project Authors
    (https://github.com/floriankarsten/space-grotesk)
  - **Silkscreen Regular**
    Copyright 2001 The Silkscreen Project Authors
    (https://github.com/googlefonts/silkscreen)
- **CIPIC HRTF Database**, the set `cipic_124` as Steam Audio ships it (free to reproduce and
  use for any purpose, keeping its notice: Copyright (c) 2001 The Regents of the University of
  California. All Rights Reserved), <https://github.com/ValveSoftware/steam-audio>.
  `audio/hrtf/cipic_124.hrtf`. Game.
- **Kenney Input Prompts 1.5A** (CC0 1.0; Kenney), <https://kenney.nl/assets/input-prompts>.
  Game, with the `prompts_kenney` plugin.
- **Mesh2Motion** human rig, its reference model and the clips `walk` and `idle-a` (CC0 1.0;
  Scott Petrovic), and the model `psx-05` (CC0 1.0; elbolilloduro), from
  <https://github.com/Mesh2Motion/mesh2motion-app>. The rig is the template of
  `cook/rig/template.odin`; editor. The files are test fixtures in
  `assets/fixtures/mesh2motion-human` (tracked in the repository, not shipped in games).
- **Mesh2Motion** fox, horse, bird, dragon, kaiju, shark, snake and spider rigs and their models
  (CC0 1.0; Scott Petrovic), from the same repository: their bones and samples of their surfaces
  are the templates of `cook/rig/animals.odin` and `cook/rig/animals/`; editor. The fox's `walk`
  clip and its `horse` variation are test fixtures in `assets/fixtures/mesh2motion-fox` (tracked
  in the repository, not shipped in games).
- **Poly Haven** HDRIs `kloofendal_48d_partly_cloudy`, `belfast_sunset` and `kloofendal_overcast`
  (CC0 1.0; Greg Zaal and Dimitrios Savva), <https://polyhaven.com/hdris>. The skies of the demo,
  in `demo/source/textures`.
- **Terrain3D 1.1** brush alphas (MIT; © 2023-2026 Cory Petkovsek, Roope Palmroos, and
  Contributors), <https://github.com/TokisanGames/Terrain3D>. Editor, with
  `plugins/terrain/editor/alphas/LICENSE`.

Content imported by a user keeps the license of its source: the license of Mirai grants no rights
over it.

## Not distributed

The editor runs these programs when the user has installed them, or downloads them on request to
the user's data folder; Mirai does not ship them, and each comes with its own terms:

- the Vulkan loader and drivers, and Metal (provided by the system);
- the ACP adapters `@agentclientprotocol/codex-acp` and `@agentclientprotocol/claude-agent-acp`
  (Apache-2.0), Codex (Apache-2.0) and Bun (MIT, with JavaScriptCore under LGPL 2);
- Claude Code and the Claude Agent SDK (proprietary, © Anthropic PBC, under Anthropic's terms);
- the Tracy profiler (BSD-3-Clause), whose protocol the development plugin `tracy` speaks.

## License texts

### MIT

> Permission is hereby granted, free of charge, to any person obtaining a copy of this software
> and associated documentation files (the "Software"), to deal in the Software without
> restriction, including without limitation the rights to use, copy, modify, merge, publish,
> distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the
> Software is furnished to do so, subject to the following conditions:
>
> The above copyright notice and this permission notice shall be included in all copies or
> substantial portions of the Software.
>
> THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING
> BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND
> NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
> DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
> OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

### zlib

> This software is provided 'as-is', without any express or implied warranty. In no event will
> the authors be held liable for any damages arising from the use of this software.
>
> Permission is granted to anyone to use this software for any purpose, including commercial
> applications, and to alter it and redistribute it freely, subject to the following
> restrictions:
>
> 1. The origin of this software must not be misrepresented; you must not claim that you wrote
>    the original software. If you use this software in a product, an acknowledgment in the
>    product documentation would be appreciated but is not required.
> 2. Altered source versions must be plainly marked as such, and must not be misrepresented as
>    being the original software.
> 3. This notice may not be removed or altered from any source distribution.

### ISC

> Permission to use, copy, modify, and/or distribute this software for any purpose with or
> without fee is hereby granted, provided that the above copyright notice and this permission
> notice appear in all copies.
>
> THE SOFTWARE IS PROVIDED "AS IS" AND THE AUTHOR DISCLAIMS ALL WARRANTIES WITH REGARD TO THIS
> SOFTWARE INCLUDING ALL IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS. IN NO EVENT SHALL THE
> AUTHOR BE LIABLE FOR ANY SPECIAL, DIRECT, INDIRECT, OR CONSEQUENTIAL DAMAGES OR ANY DAMAGES
> WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS, WHETHER IN AN ACTION OF CONTRACT,
> NEGLIGENCE OR OTHER TORTIOUS ACTION, ARISING OUT OF OR IN CONNECTION WITH THE USE OR
> PERFORMANCE OF THIS SOFTWARE.

### BSD-2-Clause

> Redistribution and use in source and binary forms, with or without modification, are
> permitted provided that the following conditions are met:
>
> 1. Redistributions of source code must retain the above copyright notice, this list of
>    conditions and the following disclaimer.
> 2. Redistributions in binary form must reproduce the above copyright notice, this list of
>    conditions and the following disclaimer in the documentation and/or other materials
>    provided with the distribution.
>
> THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS
> OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF
> MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE
> COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
> EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE
> GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
> ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
> NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED
> OF THE POSSIBILITY OF SUCH DAMAGE.

### BSD-3-Clause

> Redistribution and use in source and binary forms, with or without modification, are
> permitted provided that the following conditions are met:
>
> 1. Redistributions of source code must retain the above copyright notice, this list of
>    conditions and the following disclaimer.
> 2. Redistributions in binary form must reproduce the above copyright notice, this list of
>    conditions and the following disclaimer in the documentation and/or other materials
>    provided with the distribution.
> 3. Neither the name of the copyright holder nor the names of its contributors may be used to
>    endorse or promote products derived from this software without specific prior written
>    permission.
>
> THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND ANY EXPRESS
> OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED WARRANTIES OF
> MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE
> COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
> EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE
> GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND
> ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING
> NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED
> OF THE POSSIBILITY OF SUCH DAMAGE.

### Apache-2.0

The text is in [LICENSE](LICENSE).

### ltc_code

> Copyright (c) 2017, Eric Heitz, Jonathan Dupuy, Stephen Hill and David Neubelt.
> All rights reserved.
>
> Redistribution and use in source and binary forms, with or without
> modification, are permitted provided that the following conditions are met:
>
> * If you use (or adapt) the source code in your own work, please include a
>   reference to the paper:
>
>   Real-Time Polygonal-Light Shading with Linearly Transformed Cosines.
>   Eric Heitz, Jonathan Dupuy, Stephen Hill and David Neubelt.
>   ACM Transactions on Graphics (Proceedings of ACM SIGGRAPH 2016) 35(4), 2016.
>   Project page: https://eheitzresearch.wordpress.com/415-2/
>
> * Redistributions of source code must retain the above copyright notice, this
>   list of conditions and the following disclaimer.
>
> * Redistributions in binary form must reproduce the above copyright notice,
>   this list of conditions and the following disclaimer in the documentation
>   and/or other materials provided with the distribution.
>
> THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
> AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
> IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
> DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
> FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
> DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
> SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
> CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
> OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
> OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
