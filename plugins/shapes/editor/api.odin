package shapes_editor

import "mirai:core"
import "mirai:editor"
import "mirai:editor/api"
import shapes "plugins:shapes/runtime"
import "mirai:std/base"
import mm "mirai:std/math"

@(storage)
Shapes_Api :: struct {provider:editor.Api_Provider}

SHAPES_API_DEFAULT :: Shapes_Api{provider={register=api_register}}

STAMP_POINTS :: 256
STAMP_IDS :: 64

Stamp_Params :: struct {
    entity:editor.Api_Entity_Text `mirai:"text,entity,optional,label=A shape whose local XY at z 0 is the plane, and the first an add joins; 0: the plane z 0 of the world"`,
    points:[STAMP_POINTS][3]f32 `mirai:"unit=m,label=World points in order, taken onto the plane: the stamp swept along the path through them"`,
    kind:shapes.Stamp_Kind `mirai:"optional"`,
    size:f32 `mirai:"optional,min=0.01,max=100,unit=m,label=Half the width of the square and the radius of the circle; the other kinds reach about as far"`,
    angle:f32 `mirai:"optional,angle"`,
    cut:bool `mirai:"optional,label=Cuts the stamps out of every polygon of the plane instead of adding them to one"`,
    material:base.Asset_Id `mirai:"optional,kind=.mat,label=Of a shape the stroke makes"`,
}

Stamp_Result :: struct {
    ids:[STAMP_IDS]base.Entity_Id `mirai:"label=The shapes the stroke changed or made"`,
    count:u32 `mirai:"label=Of ids"`,
    removed:u32 `mirai:"label=Shapes the cut took away whole"`,
}

Corner_Params :: struct {
    entity:editor.Api_Entity_Text `mirai:"text,entity,label=A Shape with a polygon or a Spline"`,
    op:Corner_Op,
    at:[3]f32 `mirai:"unit=m,label=World point: the corner nearest it, seen from above for a Spline, is the one changed; a corner is inserted at the point of the nearest edge, which on a Spline is on its curve"`,
    to:[3]f32 `mirai:"optional,unit=m,label=World point where a moved corner goes, taken onto the plane of a Shape or of the loop of an Outline; for Arrive and Leave where the end of the tangent goes, a third of the tangent from its point"`,
    alone:bool `mirai:"optional,label=Of Arrive and Leave: the point becomes Broken and the tangent of the other side stays as it is, so the curve may turn sharply there; without it the other turns in line and keeps its length unless the point is Broken already, which Automatic undoes"`,
}

Corner_Result :: struct {
    id:base.Entity_Id,
    corner:u32 `mirai:"label=Index of the corner moved, inserted or removed"`,
    corners:u32 `mirai:"label=Of the shape now"`,
}

@(private)
api_register :: proc(s:^editor.Session) {
    editor.tool_entry(s,TOOL,"Shapes",.Prism,{key=.K,set=true})
    defaults:=Stamp_Params{size=SETTINGS_DEFAULT.size}
    editor.api_method_register(s,{params=type_info_of(Stamp_Params),result=type_info_of(Stamp_Result),name="shapes.stamp",summary="Sweeps a stamp (square, circle, star, heart...) along world points over the polygons of the shapes of a plane, as the Stamp mode of the Shapes tool: adding joins the area to the first shape it touches at the first point or makes one, cutting takes it out of every polygon of the plane, splitting it into shapes or deleting it. One step of undo.",defaults=&defaults,run=api_stamp})
    editor.api_method_register(s,{params=type_info_of(Corner_Params),result=type_info_of(Corner_Result),name="shapes.corner",summary="Moves, inserts or removes a corner of the polygon of a Shape or a point of a Spline at world points, as the Corners mode of the Shapes tool; a point inserted on a Spline takes the width and height in proportion. Arrive and Leave give the point of a Spline the tangent its curve comes in or goes out with (a cusp when to is the point itself), and Automatic takes both back. A change that would make the edges of a polygon cross is refused. One step of undo.",run=api_corner})
}

@(private)
api_stamp :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Stamp_Params)
    count,_:=api.params_array_count(call,"points")
    if count==0 {api.call_fail(call,api.INVALID_PARAMS,"points must list at least one world point of the stroke");return}
    w:=editor.edited_world(s)
    if core.world_table_of(w,shapes.Shape)==nil {api.call_fail(call,api.SERVER_ERROR,"The project world has no Shape: enable the shapes plugin");return}
    first:=core.NONE
    if p.entity[0]!=0 {
        named:bool
        if first,named=editor.api_call_entity(call,w,p.entity[:]);!named {return}
        if !editor.entity_has(w,first,shapes.Shape) {api.call_failf(call,api.INVALID_PARAMS,"entity %s has no Shape; give 0 for the plane z 0 of the world",base.text_get(p.entity[:]));return}
    }
    plane:=plane_of(w,first)
    stroke:Stroke
    defer stroke_free(&stroke)
    // The points of a call are meant: the path keeps every turn.
    if !stroke_begin(&stroke,w,plane,first,p.cut,p.kind,p.size,p.angle,0,p.material,context.temp_allocator) {
        api.call_fail(call,api.INVALID_PARAMS,"size must be more than 0")
        return
    }
    refused:shapes.Shape_Error
    for at in 0..<count {
        if error:=stroke_to(&stroke,local_of(plane,p.points[at]));error!=.None {refused=error}
    }
    if refused!=.None {api.call_failf(call,api.INVALID_PARAMS,"points: the stroke was refused: %s",shapes.shape_error_text(refused));return}
    if !stroke_dirty(&stroke) {api.call_fail(call,api.INVALID_PARAMS,"points: the cut touches no polygon of the plane; give points over a shape, or its id");return}
    if !editor.api_edit_begin(s,call,p.cut?"Cut":"Stamp") {return}
    written:=stroke_sync(s,&stroke)
    if !written {api.call_fail(call,api.SERVER_ERROR,"The scene refused a shape of the stroke: an entity another editor holds or a section that is not edited")}
    if !editor.api_edit_end(s,call,written) {return}
    out:=api.call_result(call,Stamp_Result)
    entities:[STAMP_IDS]core.Entity
    made,removed:=stroke_results(&stroke,entities[:])
    for e,i in entities[:min(made,STAMP_IDS)] {out.ids[i]=editor.api_entity_id(w,e)}
    out.count,out.removed=u32(min(made,STAMP_IDS)),u32(removed)
}

@(private)
api_corner :: proc(s:^editor.Session,call:^api.Call) {
    p:=api.call_params(call,Corner_Params)
    w:=editor.edited_world(s)
    e,named:=editor.api_call_entity(call,w,p.entity[:])
    if !named {return}
    corners,found:=corners_of(w,e)
    if !found {api.call_failf(call,api.INVALID_PARAMS,"entity %s has no corners: give it a Shape with a polygon or a Spline",base.text_get(p.entity[:]));return}
    tangent:=p.op==.Arrive || p.op==.Leave || p.op==.Automatic
    if tangent && !corners_path(&corners) {api.call_failf(call,api.INVALID_PARAMS,"op %v: entity %s has no curve; only the points of a Spline that is not the loop of an Outline have tangents",p.op,base.text_get(p.entity[:]));return}
    if (p.op==.Move || p.op==.Arrive || p.op==.Leave) && !editor.tool_call_given(call,"to") {api.call_failf(call,api.INVALID_PARAMS,"to: %v needs the world point to go to",p.op);return}
    t:=editor.entity_world(w,e)
    if !shapes.scale_usable(t.scale) {api.call_failf(call,api.INVALID_PARAMS,"entity %s has a scale with a zero axis",base.text_get(p.entity[:]));return}
    vertex,edge,along,at:=corner_near(&corners,mm.transform_inverse_point(t,p.at))
    index:=p.op==.Insert?edge:vertex
    if index<0 {api.call_failf(call,api.INVALID_PARAMS,"entity %s has no corners",base.text_get(p.entity[:]));return}
    if tangent && p.op!=.Automatic && !corner_has(&corners,index,p.op==.Arrive?.Arrive:.Leave) {api.call_failf(call,api.INVALID_PARAMS,"at: nothing %s point %d of the Spline, its %s",p.op==.Arrive?"comes into":"goes out of",index,p.op==.Arrive?"first":"last");return}
    if p.op!=.Insert {at=mm.transform_inverse_point(t,p.to)}
    if !editor.api_edit_begin(s,call,CORNER_LABELS[p.op]) {return}
    error:=corner_edit(s,e,p.op,index,at,along,p.alone)
    switch {
    case error==.None:
    case p.op==.Remove && error==.Invalid: api.call_fail(call,api.INVALID_PARAMS,"at: a loop keeps at least three corners, a Spline two")
    case error==.Self_Intersecting:        api.call_failf(call,api.INVALID_PARAMS,"%s: %s; give a point that keeps the loops apart",p.op==.Move?"to":"at",shapes.shape_error_text(error))
    case:                                  api.call_fail(call,api.INVALID_PARAMS,shapes.shape_error_text(error))
    }
    if !editor.api_edit_end(s,call,error==.None) {return}
    now,_:=corners_of(w,e)
    out:=api.call_result(call,Corner_Result)
    out.id,out.corners=editor.api_entity_id(w,e),u32(corner_count(&now))
    out.corner=u32(p.op==.Insert?index+1:index)
}
