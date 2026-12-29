# Shapes

Plugin `shapes`: solids from a polygon with brushes, ribbons along a `volume.Spline`
([guide](../../../../docs/game/world/splines.md)) and meshes bent along a curve.

## Source and derived

- `Shape` is the only thing saved: a polygon in local XY, extruded along Z and centered, combined in
  the order of its children with its `Shape_Brush`es. A cut before anything solid does nothing
  (`shapes.first_brush`).
- Mesh and collider are of a derived child that is never saved. A source that fails keeps the
  previous mesh. Replay reattaches the cached mesh to the restored child or recreates a
  missing child. Ribbon mesh identity includes the sampled ground points.
- `corner_radius` rounds the corners of the polygon in XY where its sides turn more than 35 degrees,
  drawn and collided. An arc takes at most half of each side and stops short of what lies within its
  corner, and all of them share the room left up to `SHAPE_POINTS`. The points saved stay sharp.
- The bevel is only drawn: collision uses the prism without it. A `Round` one without
  `bevel_segments` takes as few as stay within `BEVEL_TOLERANCE` of its arc.
- `bevel_points` go from the cap (1,0) to the side (0,1) and never go back up. Across they may turn
  back and go out of the polygon, down to -1. A last point at 1 down is where the side lies, as in a
  pillow: `{0.5,0.05},{0,0.4},{-0.3,1}`.
- `smooth_angle` is the turn up to which two sides, or two parts of a `Chamfer` or `Points` bevel,
  shade as one; caps and sides stay flat and the bevel takes their normal. 0 is 35 degrees.
- `edge_material` is a second slot for the sides and the bevel of the polygon, kept among brushes.
  Without it the mesh has one.

## Static and dynamic

Without a body it collides as a mesh; with one, as convex pieces, exact if it only adds. A
`Collider` of kind `External` on the source gives filter and surface; any other kind replaces the
shape. Build the static collision tree in the same job as the geometry and give it to physics
at the world scale of the child when installing the generated mesh.

## Splines

A `Spline` with a `material` draws a ribbon over the ground, without collision, that follows it when
it changes. A `Shape` on the same entity wins (`shapes.both`).

Every reader of a curve goes through `mm.path_segment`, which gives `arrive` and `leave` of a point
whose `tangent` is `Aligned` or `Broken` and the automatic ones of one that is `Auto`: the ribbon,
the bends, the river of `physics` and the box of a segment. A river takes its tangents from above
and never rises by them; one that levelling leaves no length is a cusp, not `Auto`. The loop of an
`Outline` has no curve.

## Bends

`Spline_Mesh` repeats the mesh of its entity along its `Spline` (rails, pipes, ropes). Each copy is
a derived child with a `Bend`, one Hermite segment that the GPU bends; `pcg_shapes` makes them too.
To collide it needs a `Collider` of kind `External`: the editor makes one that is `Auto` that.

A world keeps one copy for each entity it draws bent, up to `BEND_BUDGET`; it makes room as they
come, not in frames that stay as they are. The copies of what is hidden or draws no mesh any more go
before others are asked for, so one that comes takes their room in the same frame. What it leaves
unbent it reports: `shapes.bend_budget` past the budget, `shapes.bend_memory` when the renderer
refuses the vertices.

## Editing

Operations are whole or nothing: they refuse crossings and too many points, and never simplify in
silence. Outlines go counterclockwise and holes clockwise. `Shape_Edit` applies a stroke against the
state before it, so the result does not depend on the frame rate. To dig in play use a `Volume`
terrain or `destruct`.

## Shapes tool

Shortcut **K**: stamp, corners (also of splines and outlines) and brushes. The point of a path that
is picked has a move gizmo and the ends of its tangents, shown at the control points of the curve.
Moving one makes the point `Aligned` and turns the other in line; with Alt it makes it `Broken`,
which it stays in later drags, until Automatic. One moved onto the point is a cusp and leaves the
other as it is. Each gesture is one step of undo. API: `shapes.stamp` and `shapes.corner`; brushes
are entities of the scene.
