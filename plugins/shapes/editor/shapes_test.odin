package shapes_editor

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:testing"
import "core:strings"
import "mirai:asset"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import "mirai:editor/history"
import "mirai:host"
import volume "mirai:engine/volume"
import phys "plugins:physics/runtime"
import shapes "plugins:shapes/runtime"
import mm "mirai:std/math"

@(private)
@(test_world)
Shapes_Test_World :: struct {
    using world:Test_World,
    ids:core.Table(core.Id),
    names:core.Table(core.Name),
    transforms:core.Table(core.Transform),
    parents:core.Table(core.Parent),
    brushes:core.Table(shapes.Shape_Brush),
    lays:core.Table(shapes.Spline_Mesh),
    shapes:core.Table(shapes.Shape),
    splines:core.Table(volume.Spline),
    volumes:core.Table(volume.Volume),
    colliders:core.Table(phys.Collider),
}

// A scene with the tables a shape entity uses, edited by a session of its own.
@(private)
Shapes_Test :: struct {
    world:Shapes_Test_World,
    ref:core.World_Ref,
    app:host.App,
    selection:history.Selection,
    edits:history.Edits,
    viewport:editor.Viewport,
    gui:editor.Editor_Ui,
    previous:asset.Scene,
    document:editor.Document,
    session:editor.Session,
}

@(private)
shapes_test_open :: proc(t:^testing.T,f:^Shapes_Test) -> bool {
    if !test_world_init(t,&f.world) {return false}
    f.ref=test_world_ref(&f.world)
    f.app={allocator=context.allocator}
    f.document={previous=&f.previous}
    history.edits_rebase(&f.edits,f.ref)
    f.session={app=&f.app,info=f.ref.info,edit_world=&f.world,headless=true,selection=&f.selection,edits=&f.edits,viewport=&f.viewport,gui=&f.gui,document=&f.document,id_state=101}
    return true
}

@(private)
shapes_test_close :: proc(f:^Shapes_Test) {
    history.edits_free(&f.edits)
    delete(f.selection.entities)
    test_world_destroy(&f.world)
}

// A shape entity with Id 7 at the origin, which the history starts with.
@(private)
shapes_test_shape :: proc(f:^Shapes_Test,shape:shapes.Shape) -> core.Entity {
    w:=&f.world
    e:=core.create(&w.entities)
    core.add(&w.ids,e,core.Id{value=7})
    core.add(&w.names,e,core.name_make("Shape"))
    core.add(&w.transforms,e,core.TRANSFORM_IDENTITY)
    core.add(&w.shapes,e,shape)
    test_world_settle(w)
    history.edits_rebase(&f.edits,f.ref)
    return e
}

// The box of the points of a shape.
@(private)
shapes_test_bounds :: proc(shape:shapes.Shape) -> (lo,hi:[2]f32) {
    shape:=shape
    lo,hi=shape.points[0],shape.points[0]
    for p in shape.points[:shape.point_count] {lo,hi={min(lo.x,p.x),min(lo.y,p.y)},{max(hi.x,p.x),max(hi.y,p.y)}}
    return
}

@(test)
a_stamp_stroke_is_one_step_that_undo_and_redo_take_back_and_forth :: proc(t:^testing.T) {
    f:=new(Shapes_Test)
    defer free(f)
    if !shapes_test_open(t,f) {return}
    defer shapes_test_close(f)
    s,w:=&f.session,&f.world
    tool:Shapes_Tool;tool_ready(&tool);defer shapes_tool_free(&tool)
    stroke:=&tool.stroke

    // A press outside every shape makes one, and the drag of two frames joins it.
    if !testing.expect(t,stroke_begin(stroke,f.ref,mm.TRANSFORM_IDENTITY,core.NONE,false,.Square,0.5,0,0.01,{},context.allocator)) {return}
    testing.expect_value(t,stroke_to(stroke,{0,0}),shapes.Shape_Error.None)
    testing.expect(t,stroke_write(s,&tool))
    test_world_settle(&f.world)
    testing.expect_value(t,stroke_to(stroke,{1.5,0}),shapes.Shape_Error.None)
    testing.expect(t,stroke_write(s,&tool))
    test_world_settle(&f.world)
    testing.expect_value(t,stroke_to(stroke,{3,0}),shapes.Shape_Error.None)
    testing.expect(t,stroke_write(s,&tool))
    stroke_end(s,&tool)
    if !testing.expect(t,history.edits_commit(&f.edits,f.ref,&f.selection)) {return}
    testing.expect_value(t,f.edits.cursor,1)
    testing.expect_value(t,w.entities.alive,1)
    if !testing.expect_value(t,len(w.shapes.values),1) {return}
    made:=w.shapes.values[0]
    lo,hi:=shapes_test_bounds(made)
    testing.expect_value(t,lo,[2]f32{-0.5,-0.5})
    testing.expect_value(t,hi,[2]f32{3.5,0.5})
    testing.expect_value(t,made.point_count,u16(4))

    testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))
    testing.expect_value(t,w.entities.alive,0)
    testing.expect_value(t,len(w.shapes.values),0)
    testing.expect(t,history.redo(&f.edits,f.ref,&f.selection))
    testing.expect_value(t,w.entities.alive,1)
    if testing.expect_value(t,len(w.shapes.values),1) {testing.expect(t,w.shapes.values[0]==made)}
}

@(test)
a_cut_that_splits_makes_a_second_shape_and_undo_restores_one :: proc(t:^testing.T) {
    f:=new(Shapes_Test)
    defer free(f)
    if !shapes_test_open(t,f) {return}
    defer shapes_test_close(f)
    s,w:=&f.session,&f.world
    bar:=shapes.SHAPE_DEFAULT
    bar.points[0],bar.points[1],bar.points[2],bar.points[3]={-2,-0.5},{2,-0.5},{2,0.5},{-2,0.5}
    e:=shapes_test_shape(f,bar)
    tool:Shapes_Tool;tool_ready(&tool);defer shapes_tool_free(&tool)
    stroke:=&tool.stroke

    if !testing.expect(t,stroke_begin(stroke,f.ref,mm.TRANSFORM_IDENTITY,core.NONE,true,.Square,0.75,0,0.01,{},context.allocator)) {return}
    testing.expect_value(t,stroke_to(stroke,{0,0}),shapes.Shape_Error.None)
    testing.expect(t,stroke_write(s,&tool))
    stroke_end(s,&tool)
    if !testing.expect(t,history.edits_commit(&f.edits,f.ref,&f.selection)) {return}
    testing.expect_value(t,f.edits.cursor,1)
    testing.expect_value(t,w.entities.alive,2)
    if !testing.expect_value(t,len(w.shapes.values),2) {return}
    // The larger piece stays the shape; each is one side of the cut.
    for shape,row in w.shapes.values {
        lo,hi:=shapes_test_bounds(shape)
        testing.expect(t,hi.x==-0.75 || lo.x==0.75)
        testing.expect_value(t,hi.x-lo.x,f32(1.25))
        testing.expect(t,core.has(&w.ids,w.shapes.entities[row]))
    }

    testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))
    testing.expect_value(t,w.entities.alive,1)
    if testing.expect_value(t,len(w.shapes.values),1) {testing.expect(t,core.at(&w.shapes,core.row_of(&w.shapes,e))==bar)}
    testing.expect(t,history.redo(&f.edits,f.ref,&f.selection))
    testing.expect_value(t,len(w.shapes.values),2)
}

@(test)
escape_puts_back_every_shape_a_cut_stroke_changed :: proc(t:^testing.T) {
    f:=new(Shapes_Test)
    defer free(f)
    if !shapes_test_open(t,f) {return}
    defer shapes_test_close(f)
    s,w:=&f.session,&f.world
    bar:=shapes.SHAPE_DEFAULT
    bar.points[0],bar.points[1],bar.points[2],bar.points[3]={-2,-0.5},{2,-0.5},{2,0.5},{-2,0.5}
    e:=shapes_test_shape(f,bar)
    tool:Shapes_Tool;tool_ready(&tool);defer shapes_tool_free(&tool)
    stroke:=&tool.stroke

    // A cut down through the bar over several frames splits it, then Escape.
    if !testing.expect(t,stroke_begin(stroke,f.ref,mm.TRANSFORM_IDENTITY,core.NONE,true,.Circle,0.25,0,0.01,{},context.allocator)) {return}
    for i in 0..=20 {
        testing.expect_value(t,stroke_to(stroke,{0.05*f32(i%3),-1.5+0.15*f32(i)}),shapes.Shape_Error.None)
        testing.expect(t,stroke_write(s,&tool))
        test_world_settle(&f.world)
    }
    testing.expect_value(t,len(w.shapes.values),2)
    stroke_cancel(s,&tool)
    test_world_settle(&f.world)
    testing.expect(t,!stroke.active)
    testing.expect_value(t,w.entities.alive,1)
    if testing.expect_value(t,len(w.shapes.values),1) {testing.expect(t,core.at(&w.shapes,core.row_of(&w.shapes,e))==bar)}
    testing.expect_value(t,f.edits.cursor,0)
}

@(test)
a_corner_drag_is_one_step_and_a_move_that_crosses_does_not_apply :: proc(t:^testing.T) {
    f:=new(Shapes_Test)
    defer free(f)
    if !shapes_test_open(t,f) {return}
    defer shapes_test_close(f)
    s,w:=&f.session,&f.world
    e:=shapes_test_shape(f,shapes.SHAPE_DEFAULT)
    drag:Corner_Drag
    corner_drag_begin(&drag,{entity=e,vertex=2},{shape=shapes.SHAPE_DEFAULT})
    testing.expect_value(t,corner_drag_move(s,&drag,{1,1,0}),shapes.Shape_Error.None)
    testing.expect_value(t,corner_drag_move(s,&drag,{-1,-0.2,0}),shapes.Shape_Error.Self_Intersecting)
    testing.expect_value(t,core.at(&w.shapes,core.row_of(&w.shapes,e)).points[2],[2]f32{1,1})
    testing.expect_value(t,corner_drag_move(s,&drag,{1.5,1,0}),shapes.Shape_Error.None)
    corner_drag_end(s,&drag)
    if !testing.expect(t,history.edits_commit(&f.edits,f.ref,&f.selection)) {return}
    testing.expect_value(t,f.edits.cursor,1)
    testing.expect_value(t,core.at(&w.shapes,core.row_of(&w.shapes,e)).points[2],[2]f32{1.5,1})

    // A removal is a step of its own.
    testing.expect_value(t,corner_edit(s,e,.Remove,0),shapes.Shape_Error.None)
    if !testing.expect(t,history.edits_commit(&f.edits,f.ref,&f.selection)) {return}
    testing.expect_value(t,f.edits.cursor,2)
    testing.expect_value(t,core.at(&w.shapes,core.row_of(&w.shapes,e)).point_count,u16(3))
    testing.expect_value(t,corner_edit(s,e,.Remove,0),shapes.Shape_Error.Invalid)
    testing.expect_value(t,f.edits.cursor,2)

    testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))
    testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))
    testing.expect(t,core.at(&w.shapes,core.row_of(&w.shapes,e))==shapes.SHAPE_DEFAULT)
}

@(test)
shapes_api_stamps_and_moves_corners_as_steps_of_undo :: proc(t:^testing.T) {
    f:=new(Shapes_Test)
    defer free(f)
    if !shapes_test_open(t,f) {return}
    defer shapes_test_close(f)
    s,w:=&f.session,&f.world
    stamp_method:=api.Method{params_id=Stamp_Params,result_id=Stamp_Result}
    corner_method:=api.Method{params_id=Corner_Params,result_id=Corner_Result}

    params:=Stamp_Params{size=0.5}
    params.points[0],params.points[1]={0,0,0},{1,0,0}
    result:Stamp_Result
    call:=api.Call{method=&stamp_method,params=&params,result=&result,raw=`{"points":[[0,0,0],[1,0,0]]}`,allocator=context.temp_allocator}
    api_stamp(s,&call)
    if !testing.expectf(t,!call.failed,"%s",call.error.message) {return}
    testing.expect_value(t,result.count,u32(1))
    testing.expect_value(t,f.edits.cursor,1)
    id:=result.ids[0]
    e:=core.entity_of(core.world_entities(f.ref),id)
    if !testing.expect(t,e!=core.NONE && core.has(&w.shapes,e)) {return}

    // A cut that touches no shape is refused and makes no step.
    away:=Stamp_Params{size=0.5,cut=true}
    away.points[0]={10,10,0}
    nothing:Stamp_Result
    refused:=api.Call{method=&stamp_method,params=&away,result=&nothing,raw=`{"points":[[10,10,0]],"cut":true}`,allocator=context.temp_allocator}
    api_stamp(s,&refused)
    testing.expect(t,refused.failed && refused.error.code==api.INVALID_PARAMS)
    testing.expect_value(t,f.edits.cursor,1)

    corner:=Corner_Params{op=.Move,at={1.5,0.5,0},to={2,1,0}};copy(corner.entity[:],fmt.tprintf("%016x",u64(id)))
    moved:Corner_Result
    move:=api.Call{method=&corner_method,params=&corner,result=&moved,raw=`{"op":"Move","at":[1.5,0.5,0],"to":[2,1,0]}`,allocator=context.temp_allocator}
    api_corner(s,&move)
    if !testing.expectf(t,!move.failed,"%s",move.error.message) {return}
    testing.expect_value(t,moved.corners,u32(4))
    testing.expect_value(t,core.at(&w.shapes,core.row_of(&w.shapes,e)).points[moved.corner],[2]f32{2,1})
    testing.expect_value(t,f.edits.cursor,2)

    // Over the opposite edge the move is refused.
    corner.at,corner.to={2,1,0},{-1,-2,0}
    crossing:=api.Call{method=&corner_method,params=&corner,result=&moved,raw=`{"op":"Move","at":[2,1,0],"to":[-1,-2,0]}`,allocator=context.temp_allocator}
    api_corner(s,&crossing)
    testing.expect(t,crossing.failed && crossing.error.code==api.INVALID_PARAMS)
    testing.expect_value(t,f.edits.cursor,2)

    testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))
    lo,hi:=shapes_test_bounds(core.at(&w.shapes,core.row_of(&w.shapes,e)))
    testing.expect_value(t,lo,[2]f32{-0.5,-0.5})
    testing.expect_value(t,hi,[2]f32{1.5,0.5})
    testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))
    testing.expect_value(t,w.entities.alive,0)
}

@(test)
a_brush_placed_on_a_surface_is_one_step_and_a_child_with_an_id :: proc(t:^testing.T) {
    f:=new(Shapes_Test)
    defer free(f)
    if !shapes_test_open(t,f) {return}
    defer shapes_test_close(f)
    s,w:=&f.session,&f.world
    solid:=shapes_test_shape(f,shapes.Shape{uv_scale={1,1}})

    // On the top of the solid, its Y up the normal: an added box rests on the surface.
    place:=brush_place_at(.Union,{0,0,0.5},{0,0,1},0.25,0)
    brush,error:=brush_place(s,place,{0,0,0.5},.Box,.Union,{},solid)
    testing.expect_value(t,error,shapes.Shape_Error.None)
    if !testing.expect(t,history.edits_commit(&f.edits,f.ref,&f.selection)) {return}
    testing.expect_value(t,f.edits.cursor,1)
    testing.expect(t,core.has(&w.ids,brush))
    parent,has_parent:=core.get(&w.parents,brush)
    testing.expect(t,has_parent && parent.entity==solid)
    value,has_brush:=core.get(&w.brushes,brush)
    testing.expect(t,has_brush && value==shapes.Shape_Brush{kind=.Box})
    local,_:=core.get(&w.transforms,brush)
    testing.expectf(t,abs(local.position.z-0.75)<1e-5 && abs(local.scale.x-0.5)<1e-5,"%v",local)
    testing.expectf(t,abs(mm.quat_rotate(local.rotation,{0,1,0}).z-1)<1e-5,"%v",local.rotation)

    // Away from every solid, a cut has nothing to cut and an add makes a Solid with the brush, in one step.
    away:=brush_place_at(.Subtract,{5,0,0},{0,0,1},0.25,0)
    _,refused:=brush_place(s,away,{5,0,0},.Sphere,.Subtract,{},core.NONE)
    testing.expect_value(t,refused,shapes.Shape_Error.Empty)
    away=brush_place_at(.Union,{5,0,0},{0,0,1},0.25,0)
    made,made_error:=brush_place(s,away,{5,0,0},.Cylinder,.Union,{},core.NONE)
    testing.expect_value(t,made_error,shapes.Shape_Error.None)
    if !testing.expect(t,history.edits_commit(&f.edits,f.ref,&f.selection)) {return}
    testing.expect_value(t,f.edits.cursor,2)
    testing.expect_value(t,w.entities.alive,4)
    made_parent,_:=core.get(&w.parents,made)
    testing.expect(t,core.has(&w.shapes,made_parent.entity))

    testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))
    testing.expect_value(t,w.entities.alive,2)
    testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))
    testing.expect_value(t,w.entities.alive,1)
    testing.expect_value(t,len(w.brushes.values),0)
}

@(test)
a_ray_meets_a_brush_primitive_where_it_enters_and_leaves :: proc(t:^testing.T) {
    Case :: struct {kind:shapes.Brush_Kind,origin,direction:[3]f32,enter,leave:f32,hit:bool}
    cases:=[]Case{
        {.Box,{-2,0,0},{1,0,0},1.5,2.5,true},
        {.Box,{-2,0.6,0},{1,0,0},0,0,false},
        {.Sphere,{0,0,-2},{0,0,1},1.5,2.5,true},
        {.Sphere,{0,0.45,-2},{0,0,1},0,0,true},
        {.Cylinder,{0,-2,0},{0,1,0},1.5,2.5,true},
        {.Cylinder,{-2,0,0},{1,0,0},1.5,2.5,true},
        {.Cylinder,{-2,0.6,0},{1,0,0},0,0,false},
        {.Box,{0,0,0},{1,0,0},-0.5,0.5,true},
    }
    for c in cases {
        enter,leave,hit:=unit_hit(c.kind,c.origin,c.direction)
        testing.expectf(t,hit==c.hit,"%v from %v: hit %v",c.kind,c.origin,hit)
        if c.hit && c.enter!=0 {testing.expectf(t,abs(enter-c.enter)<1e-5 && abs(leave-c.leave)<1e-5,"%v from %v: %v %v",c.kind,c.origin,enter,leave)}
    }
}

// The points of a Spline are edited by the one corner tool: the API takes them
// by world points from above, inserts with the width and height in proportion,
// moves them in space, lets the path cross itself and keeps two. With a
// Volume Outline they are a loop: its closing edge takes a corner, its edges
// may not cross and it keeps three.
@(test)
shapes_api_edits_the_points_of_a_spline_from_above :: proc(t:^testing.T) {
    f:=new(Shapes_Test)
    defer free(f)
    if !shapes_test_open(t,f) {return}
    defer shapes_test_close(f)
    s,w:=&f.session,&f.world
    e:=shapes_test_shape(f,{})
    core.remove(&w.shapes,e)
    path:=volume.SPLINE_DEFAULT
    path.points[1].width,path.points[1].height=5,1
    core.add(&w.splines,e,path)
    test_world_settle(w)
    history.edits_rebase(&f.edits,f.ref)
    run :: proc(s:^editor.Session,params:Corner_Params) -> (corner:u32,failed:bool) {
        method:=api.Method{params_id=Corner_Params,result_id=Corner_Result}
        params:=params
        copy(params.entity[:],"0000000000000007")
        result:Corner_Result
        call:=api.Call{method=&method,params=&params,result=&result,raw=`{"to":[0,0,0]}`,allocator=context.temp_allocator}
        api_corner(s,&call)
        return result.corner,call.failed
    }
    // Inserted from 9 m above the middle of the path.
    corner,failed:=run(s,{op=.Insert,at={0.5,9,-6}})
    spline:=core.at(&w.splines,core.row_of(&w.splines,e))
    p:=spline.points[1]
    testing.expectf(t,!failed && corner==1 && spline.count==3 && abs(p.position.x)<1e-4 && abs(p.position.z+6)<1e-4 && abs(p.width-4)<1e-4 && abs(p.height-0.525)<1e-4,"%v %v",spline.count,p)
    // Across the path: a spline may cross itself.
    _,failed=run(s,{op=.Move,at={0,0,-6},to={2,5,-14}})
    spline=core.at(&w.splines,core.row_of(&w.splines,e))
    testing.expectf(t,!failed && linalg.length(spline.points[1].position-{2,5,-14})<1e-4,"%v",spline.points[1])
    run(s,{op=.Remove,at={2,0,-14}})
    _,failed=run(s,{op=.Remove,at={0,0,0}})
    testing.expect(t,failed && core.at(&w.splines,core.row_of(&w.splines,e)).count==2,"a spline keeps two points")
    core.add(&w.volumes,e,volume.outline(2))
    core.edit(&w.splines,e)^=volume.Spline{count=4,points={0={position={-4,0,-4}},1={position={4,0,-4}},2={position={4,0,4}},3={position={-4,0,4}}}}
    test_world_settle(w)
    corner,failed=run(s,{op=.Insert,at={-4,9,0}})
    spline=core.at(&w.splines,core.row_of(&w.splines,e))
    testing.expectf(t,!failed && corner==4 && spline.count==5 && abs(spline.points[4].position.x+4)<1e-4 && abs(spline.points[4].position.z)<1e-4,"the edge from the last point to the first takes one: %v",spline)
    _,failed=run(s,{op=.Move,at={-4,0,0},to={6,0,0}})
    testing.expect(t,failed && core.at(&w.splines,core.row_of(&w.splines,e)).points[4].position.x==-4,"a loop does not cross itself")
    run(s,{op=.Remove,at={-4,0,0}})
    run(s,{op=.Remove,at={4,0,4}})
    _,failed=run(s,{op=.Remove,at={4,0,-4}})
    testing.expect(t,failed && core.at(&w.splines,core.row_of(&w.splines,e)).count==3,"a loop keeps three points")
}

// What a point of a path becomes when one of its tangents is moved: one moved
// onto the point is a cusp and leaves the other side, one moved alone breaks
// the point, and a broken one stays so, whatever moves, until Automatic.
@(test)
a_tangent_moved_keeps_what_the_point_is :: proc(t:^testing.T) {
    AT :: [3]f32{0,0,-6}
    AUTOMATIC :: [3]f32{3,0,-3} // half of the way from the point before to the one after
    Tangents :: struct {tangent:mm.Path_Tangent,arrive,leave:[3]f32}
    smooth,broken,cusp:=Tangents{.Aligned,{0,0,-3},{0,0,-6}},Tangents{.Broken,{0,3,0},{6,0,0}},Tangents{.Aligned,{0,0,-3},{}}
    for c in ([]struct{name:string,from:Tangents,op:Corner_Op,to:[3]f32,alone:bool,now:Tangents}{
        {"an automatic one out",{},.Leave,{2,0,0},false,{.Aligned,{linalg.length(AUTOMATIC),0,0},{6,0,0}}},
        {"an automatic one out alone",{},.Leave,{2,0,0},true,{.Broken,AUTOMATIC,{6,0,0}}},
        {"an automatic one onto its point",{},.Leave,{},false,{.Aligned,AUTOMATIC,{}}},
        {"out turns in",smooth,.Leave,{2,0,0},false,{.Aligned,{3,0,0},{6,0,0}}},
        {"in turns out",smooth,.Arrive,{-2,0,0},false,{.Aligned,{6,0,0},{6,0,0}}},
        {"out onto its point leaves in",smooth,.Leave,{},false,cusp},
        {"in onto its point leaves out",smooth,.Arrive,{},false,{.Aligned,{},{0,0,-6}}},
        {"too short to give a line leaves in",smooth,.Leave,{1e-30,0,0},false,{.Aligned,{0,0,-3},{3e-30,0,0}}},
        {"out of a cusp again",cusp,.Leave,{2,0,0},false,{.Aligned,{3,0,0},{6,0,0}}},
        {"in beside a cusp",cusp,.Arrive,{-2,0,0},false,{.Aligned,{6,0,0},{}}},
        {"one alone",smooth,.Leave,{0,1,0},true,{.Broken,{0,0,-3},{0,3,0}}},
        {"a broken one, not alone",broken,.Leave,{0,0,-1},false,{.Broken,{0,3,0},{0,0,-3}}},
        {"a broken one onto its point",broken,.Arrive,{},false,{.Broken,{},{6,0,0}}},
        {"a broken one given back",broken,.Automatic,{},false,{}},
    }) {
        corners:=Corners{spline=true,path={count=3,points={0={width=1},1={position=AT,width=1,tangent=c.from.tangent,arrive=c.from.arrive,leave=c.from.leave},2={position={6,0,-6},width=1}}}}
        testing.expectf(t,corner_apply(&corners,c.op,1,AT+c.to,0,c.alone)==.None,"%s",c.name)
        q:=corners.path.points[1]
        testing.expectf(t,q.tangent==c.now.tangent && linalg.length(q.arrive-c.now.arrive)<1e-5 && linalg.length(q.leave-c.now.leave)<1e-5,"%s: %v %v %v",c.name,q.tangent,q.arrive,q.leave)
        if c.op!=.Automatic {testing.expectf(t,linalg.length(corner_at(&corners,1,c.op==.Leave?.Leave:.Arrive)-AT-c.to)<1e-5,"%s: its end is where it was moved to",c.name)}
    }
}

// A path in space: a drag takes a point anywhere, and the end of a tangent of
// one bends the curve on that side, turning the other with it unless it goes
// alone; a point inserted leaves a curve with given tangents where it was, and
// Automatic gives them back. Each is one step, a press that goes nowhere none,
// and Escape puts all of it back. The ends have one side, and the loop of an
// Outline no curve.
@(test)
a_path_moves_in_space_and_bends_by_the_tangents_of_its_points :: proc(t:^testing.T) {
    f:=new(Shapes_Test)
    defer free(f)
    if !shapes_test_open(t,f) {return}
    defer shapes_test_close(f)
    s,w:=&f.session,&f.world
    e:=shapes_test_shape(f,{})
    core.remove(&w.shapes,e)
    start:=volume.Spline{count=3,points={0={position={0,0,0},width=1},1={position={0,0,-6},width=1,height=0.5},2={position={6,0,-6},width=1}}}
    core.add(&w.splines,e,start)
    place:=core.Transform{position={3,1,2},rotation=mm.quat_axis_angle({0,1,0},0.5*math.PI),scale={2,1,4}}
    core.edit(&w.transforms,e)^=place
    test_world_settle(w)
    history.edits_rebase(&f.edits,f.ref)
    path :: proc(w:^Shapes_Test_World,e:core.Entity) -> volume.Spline {return core.at(&w.splines,core.row_of(&w.splines,e))}
    commit :: proc(t:^testing.T,f:^Shapes_Test,cursor:int,what:string,loc:=#caller_location) {
        history.edits_commit(&f.edits,f.ref,&f.selection)
        testing.expectf(t,f.edits.cursor==cursor,"%s: %d steps, not %d",what,f.edits.cursor,cursor,loc=loc)
    }

    // The ray under a point of the window takes it on its own level, wherever its entity is.
    world:=editor.entity_world(f.ref,e)
    corners,_:=corners_of(f.ref,e)
    shown:=mm.transform_point(world,start.points[1].position+{1,0.5,2})
    under,hit:=corner_under(world,&corners,{entity=e,vertex=1},{origin=shown+{3,10,-2},direction={-3,-10,2}})
    testing.expectf(t,hit && linalg.length(under-{1,0,-4})<1e-4,"%v",under)

    drag:Corner_Drag
    corner_drag_begin(&drag,{entity=e,vertex=1},corners)
    testing.expect_value(t,corner_drag_move(s,&drag,{0,0,-6}),shapes.Shape_Error.None)
    testing.expect(t,!drag.opened,"a press that goes nowhere opens no step")
    testing.expect_value(t,corner_drag_move(s,&drag,{1,2,-6}),shapes.Shape_Error.None)
    testing.expect_value(t,corner_drag_move(s,&drag,{0,4,-6}),shapes.Shape_Error.None)
    corner_drag_end(s,&drag)
    commit(t,f,1,"a point dragged in space")
    testing.expect_value(t,path(w,e).points[1].position,[3]f32{0,4,-6})

    // Out of the point along +X; what comes in, automatic until now, turns in line and keeps its length.
    corners,_=corners_of(f.ref,e)
    long:=linalg.length(corner_tangent(&corners,1,.Arrive))
    corner_drag_begin(&drag,{entity=e,vertex=1,part=.Leave},corners)
    testing.expect_value(t,corner_drag_move(s,&drag,corner_at(&corners,1,.Leave)),shapes.Shape_Error.None)
    testing.expect(t,!drag.opened && path(w,e).points[1].tangent==.Auto,"and leaves an automatic tangent automatic")
    corner_drag_move(s,&drag,{1,5,-6})
    corner_drag_move(s,&drag,{2,4,-6})
    corner_drag_end(s,&drag)
    commit(t,f,2,"a tangent")
    q:=path(w,e).points[1]
    testing.expectf(t,linalg.length(q.leave-{6,0,0})<1e-4 && linalg.length(q.arrive-{long,0,0})<1e-4,"in line: %v and %v",q.arrive,q.leave)
    testing.expect_value(t,corner_edit(s,e,.Arrive,1,{0,2,-6},alone=true),shapes.Shape_Error.None)
    commit(t,f,3,"a tangent alone")
    q=path(w,e).points[1]
    testing.expectf(t,linalg.length(q.leave-{6,0,0})<1e-4 && linalg.length(q.arrive-{0,6,0})<1e-4,"alone: %v and %v",q.arrive,q.leave)
    // Another drag, without Alt, leaves the corner broken.
    corners,_=corners_of(f.ref,e)
    corner_drag_begin(&drag,{entity=e,vertex=1,part=.Leave},corners)
    corner_drag_move(s,&drag,{2,5,-6})
    corner_drag_end(s,&drag)
    commit(t,f,4,"a tangent of a broken corner")
    q=path(w,e).points[1]
    testing.expectf(t,q.tangent==.Broken && linalg.length(q.leave-{6,3,0})<1e-4 && linalg.length(q.arrive-{0,6,0})<1e-4,"broken: %v and %v",q.arrive,q.leave)
    testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))

    before:=path(w,e)
    testing.expect_value(t,corner_edit(s,e,.Insert,1,along=0.25),shapes.Shape_Error.None)
    commit(t,f,4,"an insertion")
    after:=path(w,e)
    testing.expect_value(t,after.count,u16(4))
    for k in 0..=8 {
        a,_:=mm.path_at(before.points[:3],1,0.25+0.75*f32(k)/8)
        b,_:=mm.path_at(after.points[:4],2,f32(k)/8)
        testing.expectf(t,linalg.length(a.position-b.position)<1e-4,"the curve moves from %v to %v",a.position,b.position)
    }
    testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))
    testing.expect_value(t,corner_edit(s,e,.Automatic,1),shapes.Shape_Error.None)
    commit(t,f,4,"automatic")
    q=path(w,e).points[1]
    testing.expect(t,q.tangent==.Auto && q.arrive=={} && q.leave=={} && q.position==[3]f32{0,4,-6},"the tangents go back to the curve and the point stays")
    // Without tangents one inserted takes none, on the curve.
    testing.expect_value(t,corner_edit(s,e,.Insert,1,along=0.5),shapes.Shape_Error.None)
    commit(t,f,5,"an insertion among automatic ones")
    corners,_=corners_of(f.ref,e)
    made:=corners.path.points[2]
    testing.expect(t,made.tangent==.Auto && corners.path.points[1].tangent==.Auto && made.width==1 && made.height==0.25)
    for _ in 0..<5 {testing.expect(t,history.undo(&f.edits,f.ref,&f.selection))}
    testing.expect(t,path(w,e)==start,"five steps back is the path it was")

    corners,_=corners_of(f.ref,e)
    corner_drag_begin(&drag,{entity=e,vertex=2,part=.Arrive},corners)
    corner_drag_move(s,&drag,{0,9,0})
    testing.expect(t,path(w,e).points[2].tangent==.Aligned && path(w,e).points[2].arrive!={},"the last point has what comes in")
    corner_drag_cancel(s,&drag)
    test_world_settle(w)
    testing.expect(t,path(w,e)==start,"Escape puts it back")

    // The same through the API, at world points.
    run :: proc(s:^editor.Session,params:Corner_Params) -> (failed:bool) {
        method:=api.Method{params_id=Corner_Params,result_id=Corner_Result}
        params:=params
        copy(params.entity[:],"0000000000000007")
        result:Corner_Result
        call:=api.Call{method=&method,params=&params,result=&result,raw=`{"to":[0,0,0]}`,allocator=context.temp_allocator}
        api_corner(s,&call)
        return call.failed
    }
    at,to:=mm.transform_point(world,{0,0,-6}),mm.transform_point(world,{1,1,-6})
    testing.expect(t,!run(s,{op=.Leave,at=at,to=to,alone=true}))
    q=path(w,e).points[1]
    _,_,_,arrive:=mm.path_segment(start.points[:3],0)
    testing.expectf(t,q.tangent==.Broken && linalg.length(q.leave-{3,3,0})<1e-4 && q.arrive==arrive,"%v",q)
    testing.expect(t,!run(s,{op=.Automatic,at=at}) && path(w,e)==start)
    testing.expect(t,run(s,{op=.Arrive,at=mm.transform_point(world,{}),to=to}),"nothing comes into the first point")
    core.add(&w.volumes,e,volume.outline(2))
    test_world_settle(w)
    testing.expect(t,run(s,{op=.Leave,at=at,to=to}) && path(w,e)==start,"a loop has no curve")
}

// The Auto collider of a mesh laid along a curve becomes External, whichever of the two came first, with its
// surface; a kind that was chosen stays, and so does the collider of what lies along none.
@(test)
a_mesh_along_a_curve_collides_bent :: proc(t:^testing.T) {
    for c in ([]struct{name:string,kind:phys.Collider_Kind,lay,lay_first:bool,now:phys.Collider_Kind}{
        {"laid after",.Auto,true,false,.External},{"laid before",.Auto,true,true,.External},
        {"a chosen kind",.Mesh,true,false,.Mesh},{"a chosen box",.Box,true,true,.Box},{"no curve",.Auto,false,false,.Auto},
    }) {
        f:=new(Shapes_Test)
        defer free(f)
        if !shapes_test_open(t,f) {return}
        defer shapes_test_close(f)
        s,w:=&f.session,&f.world
        e:=shapes_test_shape(f,{})
        collider:=phys.COLLIDER_DEFAULT
        collider.kind,collider.friction=c.kind,0.2
        give :: proc(s:^editor.Session,e:core.Entity,name:string,value:rawptr) {
            table:=editor.component_table(s,name)
            editor.component_add(s,e,table,value)
            curve_collider_companion(s,e,table)
        }
        lay:=shapes.SPLINE_MESH_DEFAULT
        if c.lay && c.lay_first {give(s,e,"Spline_Mesh",&lay)}
        give(s,e,"Collider",&collider)
        if c.lay && !c.lay_first {give(s,e,"Spline_Mesh",&lay)}
        test_world_settle(w)
        held,has:=core.get(&w.colliders,e)
        testing.expectf(t,has && held.kind==c.now && held.friction==0.2,"%s: %v",c.name,held.kind)
    }
}

@(test)
scene_check_reports_a_crossed_outline :: proc(t:^testing.T) {
    types:asset.Types
    asset.types_init(&types,context.temp_allocator)
    s:asset.Scene
    asset.scene_init(&s,&types,{1,1},context.temp_allocator)
    asset.scene_entity_add(&s,1,0,"Bow")
    shape:=shapes.SHAPE_DEFAULT
    shape.points[1],shape.points[2]=shape.points[2],shape.points[1]
    asset.scene_set(&s,1,"Shape",&shape)
    said:=strings.builder_make(context.temp_allocator)
    testing.expect_value(t,check_shapes(&s,nil,"level",&said),1)
    testing.expect(t,strings.contains(strings.to_string(said),"shapes.self_intersecting"))
}
