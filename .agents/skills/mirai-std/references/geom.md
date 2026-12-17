# `std/geom`: geometry processing

Layer 1 package importing only `core:` and `base:`; operates on flat slices and caller buffers for
`physics`, destruction, `asset` primitives, and mesh/collider cooking.

## Data and memory

- `Plane{normal, d}`: on plane when `dot(normal, p) == d`, front when `>` (opposite sign of `d` to
  `math.Plane`).
- `Mesh` is a CCW-outward view with optional normals/UVs/colors/materials; `Mesh_Buffer` grows and
  reuses capacity (most ops clear it; primitives and `hull_append_mesh` append; mismatched
  attribute lengths are rejected).
- Single-call ops guard `context.temp_allocator` with `DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD`
  ([jobs](jobs.md#temporary-memory)). `Slicer`, `Fracture`, and `Mesh_Surface_Workspace` reuse
  memory across calls (zero allocs once warmed).
- Tables (`Key_Map`, `Point_Set`) and hot workspaces reserve exact upper bounds before filling so
  `#no_bounds_check` stays in bounds.
- On OOM: returns `Out_Of_Memory` (or empty/`false` for `polygon_triangulate`,
  `delaunay_triangulate`, `polygon_convex_partition`, `mesh_tangents`, `mesh_weld`,
  `hull_append_mesh`, `primitives.odin`/`shapes.odin`), clears outputs, and leaves workspaces
  reusable once memory returns (`positions_weld` returns 0 and `mesh_topology` open on temp OOM).

## Determinism, precision and tolerance

- **Deterministic:** identical inputs yield byte-identical outputs (IEEE-754 `+ - * / sqrt floor`,
  `turn_sincos`, Odin `math.atan2`, index tie-breaks, no hash iteration, `base.Rng` seeds; assumes
  no FMA contraction).
- **Precision:** `f32` I/O; predicates and area/volume sums run in `f64` (meshoptimizer ports use
  `f32` to match upstream byte-for-byte).
- **Validation & tolerance:** NaN/Inf, out-of-range indices, length mismatches, or bad params
  return typed errors (`Invalid_Mesh`, `Invalid_Plane`, `No_Sites`...). Tolerances are absolute
  distances floored at `tolerance_noise(max_abs)`.
- **Position topology:** welding/topology match vertices by position, ignoring attribute seams
  (`mesh_topology_is_closed`: closed 2-manifold; `mesh_topology_is_watertight`: 1 opposite per
  half-edge).

## Surface editing (`surface_edit.odin`)

- `mesh_surface_edit` applies `Sculpt`, `Smooth`, `Flatten`, or `Drag` (explicit `rotation` around
  `center`) over the caller-supplied region + halo (`lock_boundary` freezes borders/non-manifold
  edges). Preserves indices/UVs/colors/materials; recomputes affected normals by `(position,
  original_normal)` to preserve hard seams; does not prevent self-intersections.
- `mesh_surface_refine` performs one conforming subdivision pass across seams (no flips/collapses).
- Errors (`Invalid_Mesh`, `Invalid_Brush`, `Budget_Exceeded`, `Out_Of_Memory`) clear output;
  overlapping input/output returns `Aliased_Output` untouched.

## Solid booleans (`boolean.odin`)

`mesh_boolean(a, b, op, out, settings={})` computes `Union`, `Subtract`, or `Intersect` on closed,
outward-oriented solids (cavities inverted), keeping seams and materials (subtraction caps invert
B).

- Iterative `f64` BSP (A's tree classifies B only, preventing non-planar A from splintering
  itself), position-welding, T-junction closing, opposite-face cancellation, and closed-manifold
  output check (fails with `Topology` rather than publishing bad geometry; errors `Invalid_Mesh`,
  `Invalid_Settings`, `Not_Closed`, `No_Volume`, `Capacity`, `Out_Of_Memory` clear `out`).
- Zero `Boolean_Settings` uses default tolerance and budgets. Point/edge-only unions are rejected;
  inputs must be self-intersection-free.

## Scalar field surfaces (`isosurface.odin`)

- `isosurface(g, low, high, out, isolevel=0, lod={})` extracts `[low, high)` (values `< isolevel`
  are interior) via 6-tetrahedron Kuhn cells so neighbor chunks share identical vertices and
  normals. Supports windowed grids (`first`, `extent` must cover region + 1 LOD step for gradients,
  else `Invalid_Region`; bad grid gives `Invalid_Grid`).
- `Iso_Lod` (`level <= ISO_LEVELS_MAX`, plus per-face/edge levels) produces crack-free conforming
  meshes across mixed LODs. Emits unshared triangle soups; call `mesh_weld(..., 0, ...)` for shared
  indices.

## Convex hull (`hull.odin`)

`hull_build` runs Quickhull (`max_vertices` selects farthest points so bounded hulls stay inside
the full hull). Coplanar points produce a zero-volume flat hull (`hull_is_flat`, discarded by
destruction/`mesh_decompose`, registered as mesh in physics). Coplanar faces merge into convex
polygons with SAT half-edges (twin of `e` is `e ~ 1`).

## Plane slicing (`slice.odin`)

`mesh_slice(s, mesh, plane, front, back, options={})` splits and caps closed meshes (`front` or
`back` may be `nil`). Ordered-endpoint intersection keeps seams identical; `open_edges` counts
uncapped open cuts; `Slicer.sources` maps triangles to source index or `SLICE_CAP`. Closed inputs
conserve volume within `tolerance * cap_area`.

## Voronoi fracture (`fracture.odin`)

`mesh_fracture` clips each cell into connected pieces ordered by stable `(site, chunk)` identity
(fewer sites from `sites_generate` are a prefix of more). `Fracture.connections` lists touching
pairs and shared area (upper bound on concave chunks). Each site clips the full mesh. Cells
outside the 1% hull volume tolerance split along reflex face planes up to six levels deep.
Cut faces keep their bond identity through further cuts. If the cut cannot close or the depth
limit is reached, the original cell remains subject to convexity checks by the caller.
Replicate deterministically by sending entity + plane or `Site_Desc` + seed.

## Primitives and triangulation

- `primitives.odin` (`*_build`): centered unit cube, `+Y` up, closed by position except plane.
- `shapes.odin` (`tube_build`, `lathe_build`, `extrude_build`, `blade_build`, `fan_build`,
  `blob_build`): append to `Mesh_Buffer` (closed except `blade_build`), plus `mesh_buffer_paint`,
  `mesh_buffer_place`, `mesh_buffer_flatten`.
- `polygon_triangulate` (always terminates), `delaunay_triangulate` (deduplicates, rejects
  collinear/non-finite), `polygon_convex_partition` (Hertel-Mehlhorn, real-time fast), and
  `polygon_boolean` (power-of-two `f32`-exact grid snapping so repeated stamps never drift).

## Simplification (`simplify.odin`)

Exact `f32` port of meshoptimizer 1.3 (never invents/moves vertices; indices name input vertices;
temp memory freed on return; invalid input returns `Invalid_Mesh` / `Invalid_Attributes`).

- Equal positions form wedges of one place; seams preserve outlines unless `Permissive` (except
  `Protect` in `vertex_lock`; `Lock` freezes place; `Priority` penalizes collapse).
- `Simplify_Options`: `Lock_Border`, `Sparse`, `Error_Absolute`, `Prune`, `Regularize`,
  `Regularize_Light`, `Permissive`, `Error_Clamped`. `position_error` excludes attribute error
  (used by LODs/DAG); relative to `simplify_scale` unless `Error_Absolute`.

## Clusters and DAG (`cluster.odin`, `partition.odin`, `cluster_dag.odin`)

- Ports of `meshopt_buildMeshletsFlex` (`meshlets_build`), `meshopt_computeClusterBounds`
  (`cluster_bounds`), `meshopt_partitionClusters` (`clusters_partition`, down-weighting sibling
  clusters and Morton-linking small loose pieces), and `meshopt_optimizeMeshletLevel`
  (`meshlet_optimize`).
- `cluster_dag_build`: up to `CLUSTER_MAX_TRIANGLES` (128) / `CLUSTER_MAX_VERTICES` (256), groups
  of `CLUSTER_GROUP_SIZE` simplified to half with locked group borders -> `Permissive` -> relaxed
  `Protect` if still above `CLUSTER_SIMPLIFY_STUCK` (attribute error capped by
  `CLUSTER_ERROR_EDGE_LIMIT` x longest edge). Position error covers each source vertex's distance
  to retained bounds. Stuck groups become roots with locked places above; a lone cluster over
  `CLUSTER_ROOT_TRIANGLES` (32) still simplifies into coarser levels.
- **Cut contract:** draw cluster where `own` projects within threshold and `parent` does not (`own`
  error 0 at level 0, `parent` error `max(f32)` at root; monotonic errors and nested spheres give
  crack-free cuts). Clusters never span submeshes (`Cluster_Source.ranges`; shared submesh vertex
  is `Invalid_Mesh`). `cluster_level_build` encodes level 0 alone for whole-mesh draws.
- **Islands (`cluster_islands.odin`):** Aggregate foliage/cards (`Cluster_Source.islands`,
  `island_indices`) prune instead of simplifying (`islands_reduce`: coarsen rungs, halve survivors,
  grow area up to `islands_clouds` bound, error over `ISLAND_PIXELS`, keep last island per class;
  emits transition scale/drop rank in `Cluster_Dag.made`).

## Approximate convex decomposition (`decompose.odin`)

`mesh_decompose` splits islands and recursively cuts the highest-concavity part with axis-aligned
`mesh_slice` planes until `concavity` or `max_hulls` (`DECOMPOSE_DEFAULT_*`). Closed inputs yield
closed parts; bounded hulls stay inside their part.

## Tangents (`tangents.odin`)

Odin port of `mikktspace.c` (triangles only; flips V as `1 - v` for Mirai's downward V).
`corner_tangents` outputs tangent + bitangent sign `w`; `mesh_tangents` splits vertices at
UV/mirror seams (preserving skin).

Not implemented: sloppy grid simplification, `meshopt_simplifyWithUpdate`, oblique decomposition
planes.
