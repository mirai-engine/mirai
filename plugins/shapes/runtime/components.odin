package shapes

import "mirai:std/base"
import "mirai:std/geom"
import mm "mirai:std/math"

// Editable shapes whose source is the Shape of an entity: the scene saves only
// that source, and this library derives from it what one child entity of the
// shape shows and collides with (Shape_Part).
//
// A Solid is made of brushes in order, each added to, cut from or
// intersected with what the ones before it made: first its own polygon, when
// it has points, a polygon with holes in the local XY plane of the entity
// extruded along local Z by depth and centered on it, and then the convex
// brushes of its direct children with Shape_Brush. Without a Rigid_Body on
// the shape entity it collides as a static mesh; with one, as convex pieces of
// that body. A physics.Collider on the shape entity, of kind External, gives
// the surface and the filtering of the derived collider; of another kind it
// collides in place of the shape, and the child only draws. The child shows
// the Material_Values of the shape.
//
// corner_radius rounds the corners of the polygon in its plane, those that
// stick out and those that go in, in what it draws and in what it collides
// with. An arc takes at most half of each side it joins, and stops short of
// what else of the shape lies within its corner.
//
// A bevel rounds or cuts the front and back rims of the polygon: its caps are
// inset by bevel and the rims fall by bevel along Z, following the profile
// from the cap to the side, which may go out past the polygon on its way.
// Where a corner, an edge, a gap across the shape or the depth is smaller than
// that, the bevel there is smaller. It is drawn only: the shape collides as if
// it had none.
//
// A volume.Spline with a material is drawn the same way, on a derived child: a
// ribbon along its path that follows the ground across (ribbon.odin). It does
// not collide. What an entity with a Bend collides with is a child too, the
// mesh bent along its curve (bend.odin), which its entity draws itself.

SHAPE_POINTS :: 512
SHAPE_LOOPS :: 16
BEVEL_POINTS :: 8
BEVEL_SEGMENTS :: 16

Brush_Kind :: enum u8 {Box,Sphere,Cylinder}
// Round: a quarter of a circle, tangent to the cap and the side. Chamfer: a
// straight cut. Points: the polyline of bevel_points, which shades as one or in
// facets by smooth_angle.
Bevel_Profile :: enum u8 {Round,Chamfer,Points}

// On a direct child of a Solid shape, with core.Id: source data, saved with
// the scene. The local Transform of the entity places, turns and scales a
// primitive of one meter (a box of side 1, a sphere and a cylinder of
// diameter 1, the cylinder 1 tall along Y) in the frame of the solid, so its
// scale is the full size of the brush. It has no mesh or collider of its own.
@(component,description="A box, sphere or cylinder of one meter that its Transform places and scales in the frame of the Solid shape it is a child of, added to, cut from or intersected with what the brushes before it made.")
Shape_Brush :: struct {
    kind:Brush_Kind,
    op:geom.Boolean_Op,
}

// A brush as a build takes it: in the frame of its solid.
Brush :: struct {
    kind:Brush_Kind,
    op:geom.Boolean_Op,
    place:mm.Transform, // its local Transform
}

@(component,description="An editable solid: a polygon extruded along its local Z and the brushes of its children, added, cut and intersected in order. What it shows is made from it on a child entity.")
Shape :: struct {
    depth:f32 `mirai:"min=0,unit=m"`, // of the polygon, along local Z
    material:base.Asset_Id `mirai:"kind=.mat"`,
    edge_material:base.Asset_Id `mirai:"kind=.mat"`, // of the sides and the bevel of the polygon; none: material
    uv_scale:[2]f32 `mirai:"min=0"`, // texture repeats per meter along u and along v; 0: 1
    corner_radius:f32 `mirai:"min=0,unit=m"`, // of the corners of the polygon in its plane; 0: sharp
    smooth_angle:f32 `mirai:"angle,min=0,max=3.1416"`, // up to which two sides, or two parts of a bevel, that turn shade as one; 0: 35 degrees
    bevel:f32 `mirai:"min=0,unit=m"`, // of the polygon: how far its caps are inset and its rims fall; 0: none
    bevel_profile:Bevel_Profile,
    bevel_segments:u8 `mirai:"min=0,max=16"`, // of a Round bevel; 0: as few as keep it within BEVEL_TOLERANCE of its arc (bevel_segments_of)
    bevel_point_count:u8 `mirai:"hidden"`,
    // Of a Points bevel, from the cap (1,0) to the side (0,1), or to the last
    // of them when it is down at 1: how far in from the polygon, -1 to 1 and
    // negative out of it, and how far down from the cap, which never shrinks
    // from one to the next, in parts of bevel.
    bevel_points:[BEVEL_POINTS][2]f32 `mirai:"hidden"`,
    point_count:u16 `mirai:"hidden"`,
    loop_count:u8 `mirai:"hidden"`,
    loops:[SHAPE_LOOPS]u16 `mirai:"hidden"`,      // points of each loop, the outline first and then its holes
    points:[SHAPE_POINTS][2]f32 `mirai:"hidden"`, // local XY
}

// A square of one meter, one deep.
SHAPE_DEFAULT :: Shape{
    depth=1,uv_scale={1,1},point_count=4,loop_count=1,loops={0=4},
    points={0={-0.5,-0.5},1={0.5,-0.5},2={0.5,0.5},3={-0.5,0.5}},
}

// On the child entity that draws and collides a shape or a bent mesh, or
// draws the ribbon of a spline. It has no core.Id: a scene never saves it, and
// the step makes it again from its source.
@(component,life="runtime",description="The derived child that draws and collides the Shape or the bent mesh of its parent, or draws the ribbon of its Spline: made again from that source, never saved.")
Shape_Part :: struct {}

Stamp_Kind :: enum u8 {
    Square,Circle,Triangle,Arrow,Cross,Hexagon,Hexagram,Pentagon,Octagon,Star,Right_Triangle,
    Half_Disc,Ellipse,Lens,Drop,Heart,
}

Shape_Error :: enum u8 {
    None,
    Invalid,           // a count, a value or an index out of range
    Empty,             // nothing is left to build
    Too_Many_Points,
    Too_Many_Loops,
    Self_Intersecting, // edges cross or touch, a hole leaves the outline or meets another
    Geometry,          // the triangulation or the boolean of the brushes failed
    Out_Of_Memory,
}
