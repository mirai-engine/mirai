# Splines: roads, paths, rivers and bent meshes

A road, a path and a river are one thing: a `Spline` (`engine/volume`), a line of points that
lies on the ground. What it is comes from what its entity has, as a `Volume` is a region and
what happens in it is another component:

| It is | The entity has |
| --- | --- |
| A road, a path, a trail | `Spline` with the `material` of its surface (plugin `shapes` draws it) |
| A river, a stream | `Spline` and a `Fluid` (plugin `physics`); `water` draws it |
| A rail, a fence, a pipe, a chain | `Spline` and a [`Spline_Mesh`](#a-mesh-along-a-curve) (plugin `shapes`) |
| A route that nothing draws (a patrol) | `Spline` alone, named by the `Patrol` of who walks it ([ai](../ai.md)) |

```sh
P="mirai rpc --project ."
$P scene.write '{"entities":[
  {"name":"Road","components":{"Spline":{"material":"surfaces/cobblestone/Cobblestone.mat","count":3,
    "points":[{"position":[0,0,0],"width":3,"height":0.04},{"position":[8,0,-10],"width":3,"height":0.04},
      {"position":[0,0,-24],"width":4,"height":0.04}]}}},
  {"name":"Creek","position":[30,0,0],"components":{"Fluid":{},
    "Spline":{"count":3,"points":[{"position":[0,0,0],"width":3,"height":1,"speed":1.5},
      {"position":[6,0,-10],"width":3,"height":1,"speed":2.5},
      {"position":[0,0,-20],"width":4,"height":1.2,"speed":1}]}}}]}'
```

- `points` are in the frame of the entity; the curve goes through each of them, smooth, and ends
  at the first and the last. `count` is how many.
- The curve is automatic until the `tangent` of a point says otherwise:

  | `tangent` | The curve passes the point |
  | --- | --- |
  | `Auto` (the default) | smooth, by the points beside it; `arrive` and `leave` are not read |
  | `Aligned` | smooth, coming in by `arrive` and going out by `leave`, in one line |
  | `Broken` | with a corner: `arrive` and `leave` each go their own way |

  `arrive` and `leave` are in metres, each side with its own length; `[0,0,0]` is a sharp cusp.
  Write both: the editor keeps an `Aligned` pair in line, a scene takes what it is given.
- Between a straight and an arc of `radius` that turns `angle`, the point is `Aligned`: the straight
  takes a tangent as long as itself and the arc one of `mm.arc_tangent(angle, radius)`, up to a
  quarter turn for each segment. `mm.path_split` puts a point on a curve and leaves the curve where
  it was.
- Each point has a width (in metres from side to side), a height: how far over the ground that
  point lies, and a speed: of what goes along it there toward the last point. A road lies a few
  centimetres over it; a river is that deep and flows that fast.
- The spline lies on the ground under it (the terrain); where there is none, where its points
  are. It lies again by itself when the ground or the entity moves.
- A road follows the ground across too, and does not collide: what walks on it walks on the
  ground. Its texture runs along it in metres; the `uv_scale` of its material sets how often it
  repeats.
- A river is level across, flows along at the speed of its points (a pool slow, a rapid fast),
  and floats and drifts what falls in it: [water](water-fog.md#water). Its surface follows the
  curve between its points and never rises from the first to the last, however the ground goes:
  add a point where it must follow a dip. Give it no `material`.
- In the editor: Create has a Spline card, a selected spline shows its points, and the Corners
  mode of the Shapes tool (key K, then 2) drags, inserts (double click on the curve) and removes
  (Ctrl click) them. The one clicked last has the gizmo, to move it up too, and the ends of its
  tangents: drag one to bend the curve there and the other turns in line (`Aligned`). With Alt the
  other side stays as it is, and the corner stays `Broken` in the drags that follow. Delete on it,
  or Automatic tangents in the panel, gives both back to the curve (`Auto`). The width, height and
  `tangent` of each point are in the inspector. Through the API, `shapes.corner` does the same at
  world points.
- A `Terrain_Conform` on the entity shapes the Heightfield under it: a level bed across its width
  that follows the ground along its middle, `depth` under it (a river channel; negative raises an
  embankment), meeting the ground over `sides` and painted with the layer of its `paint`. The
  terrain follows it by itself, in a layer of its own: a road that moves gives back the ground
  where it was, and undoing the move undoes its bed.

## A mesh along a curve

A rail, a fence, a chain, a pipe or a rope is a `Spline_Mesh` (plugin `shapes`) on an entity with
a `Spline` and the `Mesh_Renderer` of the straight mesh. The mesh repeats from the first point to
the last as often as fits, stretched a little to end where the curve does, and each copy bends to
follow it. `forward` is the axis of the mesh that runs along the curve, `mesh_up` the one that goes
up and `scale` its size. The `roll` of each point (radians) turns the mesh around the curve there.

```sh
$P scene.write '{"entities":[{"name":"Rail","components":{
  "Mesh_Renderer":{"mesh":"props/rail/Rail.mesh"},"Spline_Mesh":{},
  "Spline":{"count":3,"points":[{"position":[0,1,0],"width":1},
    {"position":[0,2,-8],"width":1,"roll":0.3},{"position":[6,2,-14],"width":1}]},
  "Collider":{}}}]}'
```

- It follows the curve in the air: it does not lie on the ground as a road does.
- The bent mesh collides with a `Collider` of kind `External`, which one left in `Auto` becomes.
  Another kind that reads the mesh would collide with it straight, and says so in the problem
  `shapes.bend_collider`.
- A mesh needs edges along its length to bend: one long box stays straight.
- One `Spline_Mesh` lays up to 128 copies and a world bends up to 4096 meshes at once, each with
  vertices of its own. Past that they are drawn unbent and the problem `shapes.bend_budget` says how
  many: use a longer mesh or a larger `scale`.

## Pitfalls that fail silently

- `arrive` or `leave` on a point whose `tangent` is `Auto`, the default, changes nothing: say
  `Aligned` or `Broken` with them.
- A spline of one point, or a point without width: no road is drawn, the problem
  `shapes.invalid`; no river is made, the problem `physics.fluid_path`.
- A spline without a material, a `Fluid` or a `Spline_Mesh` draws nothing: it is a route for code.
- A spline with a material on an entity that also has a `Shape` is not drawn: the problem
  `shapes.both`.
- A spline with its entity far under or over the terrain still lies on it: the entity places
  only where it is seen from above.
