# `std/geom`: geometry processing

Over plain slices, for physics, destruction and the cooking of meshes. It imports only `core:`. Each
file documents its options.

## Data and memory

- `Plane` is `dot(normal,p)==d`: the sign of `d` is the opposite of that of `math.Plane`.
- `Mesh` is a view, counterclockwise from outside. Most operations clear their output; primitives
  and `hull_append_mesh` append.
- An operation frees its temporary memory; `Slicer`, `Fracture` and workspaces reuse theirs. Without
  memory they return an error and an empty output.
- `alpha_polygon` returns a fixed-size convex fan in texel coordinates for a packed 8-bit alpha
  image. It bounds whole texels at or above the threshold (default 1) on the axes and diagonals.
  With a budget of 4 to 8 vertices it trims the largest empty corners first. An empty mask
  succeeds with zero vertices. Include filter footprints or other frames in the input if needed.

## Determinism, precision and tolerance

- The same input gives the same bytes, without fused products. What replicates is the operation and
  its seed, not the mesh.
- Predicates and volumes are in `f64`; the ports of meshoptimizer in `f32`, to give its same bytes.
- Vertices match by position, ignoring seams of attributes. `mesh_topology_is_closed` asks for a
  surface without borders, `_is_watertight` for less.

## Surface editing (`surface_edit.odin`)

Sculpts a region with its border fixed and keeps hard edges. It does not prevent a surface from
crossing itself. Input and output cannot overlap.

## Solid booleans (`boolean.odin`)

For closed solids that do not cross themselves. The result is checked: it fails with `Topology`
before giving a bad one. Unions that touch only at a point or an edge are refused.

## Scalar field surfaces (`isosurface.odin`)

What is under the level is inside. Neighbor chunks give the same vertices, also with different
detail if they say it of their faces and edges. The grid must cover one more step than the region.
Triangles come loose: join them with `mesh_weld`. `joined` adds to what the output holds.

## Convex hull (`hull.odin`)

With `max_vertices` it stays inside the whole one. Points in a plane give a flat hull without
volume, which physics takes as a mesh.

## Plane slicing (`slice.odin`)

Cuts and closes. `open_edges` counts what could not be closed.

## Voronoi fracture (`fracture.odin`)

Pieces have a stable identity by site and part. A concave one is cut until its volume is that of its
hull within 1%, or the depth ends: whoever uses it checks. The area of a bond is an upper bound.

## Primitives and triangulation

Primitives measure 1 and are centered. `polygon_boolean` snaps to a grid, so repeating a stamp does
not drift. `polygon_convex_partition` is fast enough for play.

## Simplification (`simplify.odin`)

Port of meshoptimizer: it removes vertices and moves them only with `out_positions`. Seams keep
their outline unless `Permissive`; `vertex_lock` protects a place.

- `Keep_Manifold` refuses collapses that would join parts of the surface (the link condition), so
  thin or small closed pieces do not fold flat. It can stop above the target.
- `poses` (`Simplify_Poses`) adds the error in each pose given, for a skinned mesh: sample the
  extremes of its clips, skin positions and normals, and pass its joints and weights. It needs the
  original vertices, so not `out_positions`.
- `vertex_costs` multiplies the error of a vertex, to keep a rim or a face. `position_error` stays
  the distance moved at rest.

## Clusters and DAG (`cluster.odin`, `partition.odin`, `cluster_dag.odin`)

- Groups are simplified by half with their border locked, level by level, and what does not simplify
  is left as a root.
- **What is drawn:** a cluster whose own error fits in the threshold and that of its parent does
  not. Errors grow and spheres contain each other, so any cut closes without cracks.
- A cluster never mixes submeshes.
- Loose cards and leaves are not simplified: some disappear and the rest grow
  (`cluster_islands.odin`).

## Approximate convex decomposition (`decompose.odin`)

Cuts by planes of the axes the most concave part until `concavity` or `max_hulls`.

## Tangents (`tangents.odin`)

Port of MikkTSpace, for the downward V of Mirai. It splits vertices at seams.

Not implemented: oblique planes when decomposing, and simplification by grid.
