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
- The bevel is only drawn: collision uses the sharp prism.

## Static and dynamic

Without a body it collides as a mesh; with one, as convex pieces, exact if it only adds. A
`Collider` of kind `External` on the source gives filter and surface; any other kind replaces the
shape.

## Splines

A `Spline` with a `material` draws a ribbon over the ground, without collision, that follows it when
it changes. A `Shape` on the same entity wins (`shapes.both`).

## Bends

`Spline_Mesh` repeats the mesh of its entity along its `Spline` (rails, pipes, ropes). Each copy is
a derived child with a `Bend`, one Hermite segment that the GPU bends; `pcg_shapes` makes them too.
To collide it needs a `Collider` of kind `External`.

## Editing

Operations are whole or nothing: they refuse crossings and too many points, and never simplify in
silence. Outlines go counterclockwise and holes clockwise. `Shape_Edit` applies a stroke against the
state before it, so the result does not depend on the frame rate. To dig in play use a `Volume`
terrain or `destruct`.

## Shapes tool

Shortcut **K**: stamp, corners (also of splines and outlines) and brushes. Each gesture is one step
of undo. API: `shapes.stamp` and `shapes.corner`; brushes are entities of the
scene.
