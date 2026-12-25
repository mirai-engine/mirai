package shapes_editor

import "core:math"
import "core:mem"
import "core:math/linalg"
import "mirai:core"
import "mirai:editor"
import "mirai:editor/history"
import volume "mirai:engine/volume"
import "mirai:ui"
import shapes "plugins:shapes/runtime"
import mm "mirai:std/math"

// Create places a volume.Spline: a road or a path drawn with the material it
// is given, or a river with a Fluid. The Corners mode of the Shapes tool
// moves, inserts and removes its points.
@(storage)
Shapes_Cards :: struct {provider:editor.Card_Provider}

shapes_cards_default :: proc() -> (cards:Shapes_Cards) {
    cards.provider.cards[0]={
        recipe="spline",group="Logic",color={150,190,130,255},component=volume.Spline,
        drawing=ui.icon_drawing(
            ui.icon_part(.Line,{{-6.5,5.5},{-2.5,1.5},{1.5,2.5},{6.5,-5.5}}),
        ),
    }
    return
}

// The corners of an entity: the polygon of its Shape or the points of its
// volume.Spline, a loop when its Volume is an Outline (a lake), else a path,
// whose points move in space and whose curve bends by the tangents of each. A
// drag moves one, an insertion or a removal changes one; each is one step. A
// move the polygon or the loop refuses (edges that would cross) does not apply
// and the corner stays where it was last taken.

CORNER_REACH :: f32(10) // points of the window from a corner or an edge within which the pointer takes it
EDGE_PIECES :: 16       // straight pieces an edge of a path is drawn and looked for in

// Arrive and Leave move the end of a tangent of the point of a path, and
// Automatic gives both back to the curve.
Corner_Op :: enum u8 {Move,Insert,Remove,Arrive,Leave,Automatic}
@(private,rodata)
CORNER_LABELS := [Corner_Op]string{.Move="Move corner",.Insert="Insert corner",.Remove="Remove corner",.Arrive="Move tangent",.Leave="Move tangent",.Automatic="Automatic tangents"}

// What of a corner the pointer holds: itself or the end of one of its tangents.
Corner_Part :: enum u8 {Point,Arrive,Leave}

// What the corners of an entity are: the polygon of its Shape, in its local
// XY, or else the points of its Spline: a loop in its local XZ, at the top of
// its Volume, when that is an Outline, else an open path.
Corners :: struct {
    spline:bool,
    closed:bool,
    top:f32, // of the Outline, over the entity
    shape:shapes.Shape,
    path:volume.Spline,
}

Corner_Pick :: struct {
    entity:core.Entity, // NONE: none
    vertex:int,
    part:Corner_Part,
}

Corner_Drag :: struct {
    active:bool,
    opened:bool, // its step is open: a move applied
    gizmo:bool,  // held by an arrow of the gizmo, not by the corner
    using pick:Corner_Pick,
    press:[2]f32, // the pointer when it began: nothing moves before it does
    grab:[3]f32,  // from where the pointer took it to it
    corners:Corners, // as the drag leaves them
}

// What the pointer is over: a corner or else an edge, by its first corner,
// how far along it, from 0 to 1, and the place there.
Corner_Hover :: struct {
    using pick:Corner_Pick, // vertex -1: none
    edge:int, // -1: none
    along:f32,
    at:[3]f32,
}
CORNER_HOVER_NONE :: Corner_Hover{vertex=-1,edge=-1}

// The corners of an entity: those of the polygon of its Shape, else those of its Spline.
corners_of :: proc(w:core.World_Ref,e:core.Entity) -> (c:Corners,found:bool) {
    if shape,ok:=editor.entity_get(w,e,shapes.Shape);ok && shape.loop_count>0 {return {shape=shape},true}
    if path,ok:=editor.entity_get(w,e,volume.Spline);ok {
        zone,_:=editor.entity_get(w,e,volume.Volume)
        return {spline=true,closed=zone.shape==.Outline,top=zone.extents.y,path=path},true
    }
    return
}

corner_count :: proc(c:^Corners) -> int {
    return c.spline?min(int(c.path.count),volume.SPLINE_POINTS):min(int(c.shape.point_count),shapes.SHAPE_POINTS)
}

corners_path :: proc(c:^Corners) -> bool {return c.spline && !c.closed}

// Whether there is such a corner, and that side of it on a path: its first
// point has nothing coming in and its last nothing going out.
corner_has :: proc(c:^Corners,vertex:int,part:Corner_Part) -> bool {
    count:=corner_count(c)
    if vertex<0 || vertex>=count {return false}
    return part==.Point || corners_path(c) && (part==.Arrive?vertex>0:vertex<count-1)
}

// The tangent of a side of the point of a path, given or automatic.
@(private)
corner_tangent :: proc(c:^Corners,vertex:int,part:Corner_Part) -> [3]f32 {
    points:=c.path.points[:corner_count(c)]
    _,leave,_,_:=mm.path_segment(points,vertex)
    _,_,_,arrive:=mm.path_segment(points,vertex-1)
    return part==.Leave?leave:arrive
}

// A corner in the frame of its entity, or the end of one of its tangents: the
// control point of the curve beside it, a third of the tangent away.
corner_at :: proc(c:^Corners,vertex:int,part:Corner_Part=.Point) -> [3]f32 {
    if !c.spline {return {c.shape.points[vertex].x,c.shape.points[vertex].y,0}}
    at:=c.path.points[vertex].position
    if c.closed {return {at.x,c.top,at.z}}
    if part!=.Point {at+=corner_tangent(c,vertex,part)*(part==.Leave?1:-1)/3}
    return at
}

// How far over its place the point of a path is shown: its height over the ground.
corner_lift :: proc(c:^Corners,vertex:int) -> [3]f32 {
    return corners_path(c)?{0,c.path.points[vertex].height,0}:{}
}

// The place `along` of the way along an edge, on the curve of a path;
// shown: where it is drawn, over it by its height.
edge_at :: proc(c:^Corners,edge:[2]int,along:f32,shown:=false) -> [3]f32 {
    if !corners_path(c) {return linalg.lerp(corner_at(c,edge[0]),corner_at(c,edge[1]),along)}
    p,_:=mm.path_at(c.path.points[:corner_count(c)],edge[0],along)
    return p.position+{0,shown?p.height:0,0}
}

// Writes the corners of an entity, in the step that is open.
corners_write :: proc(s:^editor.Session,w:core.World_Ref,e:core.Entity,c:^Corners) -> bool {
    if !c.spline {
        _,info:=core.world_table(w,shapes.Shape)
        return info!=nil && shape_write(s,w,info,e,&c.shape)
    }
    _,info:=core.world_table(w,volume.Spline)
    return info!=nil && editor.field_write(s,info,{e},0,mem.ptr_to_bytes(&c.path))
}

// Changes a corner. index: the corner, or for an insertion the edge by its
// first corner; at: in the frame of the entity, where it goes, on the edge for
// an insertion, or where the end of the tangent goes; along: how far along the
// edge at is. A polygon and the loop of an outline take what a Shape allows,
// in their plane. A path keeps two points; one inserted on its curve is
// automatic, or, where a tangent of its edge is given, cuts the curve and
// leaves it where it was. A tangent that is moved makes its point Aligned, and
// turns that of the other side with it, which keeps its length; alone it makes
// it Broken, which it stays until Automatic, and the other side stays as it is.
// One moved onto its point is a cusp, not an automatic one.
corner_apply :: proc(c:^Corners,op:Corner_Op,index:int,at:[3]f32={},along:f32=0,alone:=false) -> shapes.Shape_Error {
    vertex :: proc(s:^shapes.Shape,op:Corner_Op,index:int,at:[2]f32) -> shapes.Shape_Error {
        #partial switch op {
        case .Move:   return shapes.shape_vertex_move(s,index,at)
        case .Insert: return shapes.shape_vertex_insert(s,index,at)
        case .Remove: return shapes.shape_vertex_remove(s,index)
        }
        return .Invalid
    }
    if !c.spline {return vertex(&c.shape,op,index,at.xy)}
    p:=&c.path
    count:=corner_count(c)
    if op==.Insert && count>=volume.SPLINE_POINTS {return .Too_Many_Points}
    if c.closed {
        loop:=new(shapes.Shape,context.temp_allocator)
        if loop==nil {return .Invalid}
        loop.point_count,loop.loop_count,loop.loops[0]=u16(count),1,u16(count)
        for q,i in p.points[:count] {loop.points[i]=q.position.xz}
        if error:=vertex(loop,op,index,at.xz);error!=.None {return error}
    }
    finite:=at.x-at.x==0 && at.y-at.y==0 && at.z-at.z==0 && along-along==0
    if !finite || index<0 || index>=count-(op==.Insert && !c.closed?1:0) {return .Invalid}
    q:=&p.points[index]
    switch op {
    case .Move:
        q.position=c.closed?{at.x,q.position.y,at.z}:at
    case .Insert:
        a,b:=q^,p.points[(index+1)%count]
        // Never on a point there is.
        along:=clamp(along,0.01,0.99)
        if !c.closed && (a.tangent!=.Auto || b.tangent!=.Auto) {
            if mm.path_split(p.points[:count],index,along,p.points[:])==0 {return .Invalid}
        } else {
            made:mm.Path_Point
            if c.closed {
                made,_=mm.path_at({a,b},0,along)
                made.position={at.x,math.lerp(a.position.y,b.position.y,along),at.z}
            } else {made,_=mm.path_at(p.points[:count],index,along)}
            copy(p.points[index+2:count+1],p.points[index+1:count])
            p.points[index+1]=made
        }
        p.count+=1
    case .Remove:
        if count<=(c.closed?3:2) {return .Invalid}
        copy(p.points[index:count-1],p.points[index+1:count])
        p.points[count-1]={}
        p.count-=1
    case .Arrive,.Leave:
        part:=op==.Leave?Corner_Part.Leave:Corner_Part.Arrive
        if !corner_has(c,index,part) {return .Invalid}
        if q.tangent==.Auto {
            // An automatic tangent is the same on both sides of its point.
            automatic:=corner_tangent(c,index,part)
            q.tangent,q.arrive,q.leave=.Aligned,automatic,automatic
        }
        if alone {q.tangent=.Broken}
        mine,other:=&q.arrive,&q.leave
        if op==.Leave {mine,other=other,mine}
        mine^=3*(op==.Leave?at-q.position:q.position-at)
        // One of no length gives no line to turn the other into.
        if way:=linalg.normalize0(mine^);q.tangent==.Aligned && way!={} {other^=way*linalg.length(other^)}
    case .Automatic:
        if c.closed {return .Invalid}
        q.tangent,q.arrive,q.leave=.Auto,{},{}
    }
    return .None
}

corner_drag_begin :: proc(drag:^Corner_Drag,pick:Corner_Pick,c:Corners) {
    drag^={active=true,pick=pick,corners=c}
}

// Moves the corner of the drag, or the end of its tangent, to a place in the
// frame of its entity, in the step of the drag, which the first move that
// applies opens.
corner_drag_move :: proc(s:^editor.Session,drag:^Corner_Drag,to:[3]f32,alone:=false) -> shapes.Shape_Error {
    if !drag.active {return .Invalid}
    // A call of the API or an undo closed the step of the drag: it ends there.
    if drag.opened && !s.edits.open {
        drag^={}
        return .Invalid
    }
    op:=drag.part==.Arrive?Corner_Op.Arrive:drag.part==.Leave?Corner_Op.Leave:Corner_Op.Move
    // Where it is already: a press on a tangent does not make it one that is given.
    if to==corner_at(&drag.corners,drag.vertex,drag.part) {return .None}
    c:=drag.corners
    if error:=corner_apply(&c,op,drag.vertex,to,0,alone);error!=.None {return error}
    w:=editor.editing_world(s)
    if !drag.opened {
        if _,ready:=editor.edit_open(s,CORNER_LABELS[op]);!ready {return .Invalid}
        drag.opened=true
    }
    if !corners_write(s,w,drag.entity,&c) {return .Invalid}
    drag.corners=c
    return .None
}

// The drag becomes its step; without a move that applied there is none.
corner_drag_end :: proc(s:^editor.Session,drag:^Corner_Drag) {
    if drag.opened {history.edits_end(s.edits)}
    drag^={}
}

corner_drag_cancel :: proc(s:^editor.Session,drag:^Corner_Drag) {
    if drag.opened {history.edits_cancel(s.edits,editor.editing_world(s))}
    drag^={}
}

// Changes a corner of an entity (corner_apply) in the step that is open or in
// one of its own.
corner_edit :: proc(s:^editor.Session,e:core.Entity,op:Corner_Op,index:int,at:[3]f32={},along:f32=0,alone:=false) -> shapes.Shape_Error {
    w:=editor.editing_world(s)
    c,found:=corners_of(w,e)
    if !found {return .Invalid}
    if error:=corner_apply(&c,op,index,at,along,alone);error!=.None {return error}
    opened,ready:=editor.edit_open(s,CORNER_LABELS[op])
    if !ready {return .Invalid}
    written:=corners_write(s,w,e,&c)
    if opened {
        if written {history.edits_end(s.edits)} else {history.edits_cancel(s.edits,w)}
    }
    return written?.None:.Invalid
}

// Where a corner of an entity placed at t is shown in the world, or the end of one of its tangents.
corner_world :: proc(t:mm.Transform,c:^Corners,vertex:int,part:Corner_Part=.Point) -> [3]f32 {
    return mm.transform_point(t,corner_at(c,vertex,part)+corner_lift(c,vertex))
}

// Where a ray of the world takes a corner of an entity placed at t, in the
// frame of the entity: on the plane of a polygon or a loop, and on the level
// of a path where the corner, or the end of its tangent, is now.
corner_under :: proc(t:mm.Transform,c:^Corners,pick:Corner_Pick,ray:mm.Ray) -> (at:[3]f32,hit:bool) {
    if !shapes.scale_usable(t.scale) {return}
    now:=corner_at(c,pick.vertex,pick.part)
    axis:=c.spline?1:2
    origin:=mm.transform_inverse_point(t,ray.origin)-corner_lift(c,pick.vertex)
    direction:=mm.transform_inverse_vector(t,ray.direction)
    if abs(direction[axis])<1e-9 {return}
    along:=(now[axis]-origin[axis])/direction[axis]
    if along<0 {return}
    at=origin+direction*along
    at[axis]=now[axis]
    return at,true
}

// The edges of the corners, each by its first corner and the one it runs to:
// the loops of a polygon and of an outline close, an open path does not.
corner_edges :: proc(c:^Corners,out:^[dynamic][2]int) {
    count:=corner_count(c)
    if c.spline {
        for i in 0..<count-(c.closed?0:1) {append(out,[2]int{i,(i+1)%count})}
        return
    }

    first:=0
    for l in 0..<min(int(c.shape.loop_count),shapes.SHAPE_LOOPS) {
        n:=int(c.shape.loops[l])
        if first+n>count {break}
        for i in 0..<n {append(out,[2]int{first+i,first+(i+1)%n})}
        first+=n
    }
}

// The corner nearest to a place in the frame of the entity, and the edge
// nearest to it with how far along and where on it. As seen from above, or
// from the front of a polygon: how far off it is that way only tells apart
// what lies one over the other.
corner_near :: proc(c:^Corners,p:[3]f32) -> (vertex,edge:int,along:f32,at:[3]f32) {
    vertex,edge=-1,-1
    seen:=c.spline?[3]f32{1,1e-3,1}:[3]f32{1,1,1e-3}
    best:=max(f32)
    for i in 0..<corner_count(c) {
        if d:=linalg.length2((corner_at(c,i)-p)*seen);d<best {vertex,best=i,d}
    }
    best=max(f32)
    edges:=make([dynamic][2]int,context.temp_allocator)
    corner_edges(c,&edges)
    pieces:=corners_path(c)?EDGE_PIECES:1
    for e in edges {
        from:=edge_at(c,e,0)
        for k in 1..=pieces {
            to:=edge_at(c,e,f32(k)/f32(pieces))
            f:=segment_along(from*seen,to*seen,p*seen)
            q:=from+(to-from)*f
            if d:=linalg.length2((q-p)*seen);d<best {edge,along,at,best=e[0],(f32(k-1)+f)/f32(pieces),q,d}
            from=to
        }
    }
    return
}

// The end of a tangent of the corner picked, or else the corner, or else the
// edge, of an entity placed at t that is within CORNER_REACH of a point of the
// window.
corner_hover :: proc(s:^editor.Session,c:^Corners,t:mm.Transform,pick:Corner_Pick,pointer:[2]f32) -> (hover:Corner_Hover) {
    hover=CORNER_HOVER_NONE
    best:=CORNER_REACH
    if pick.entity!=core.NONE {
        for part in ([]Corner_Part{.Arrive,.Leave}) {
            if !corner_has(c,pick.vertex,part) {continue}
            screen,seen:=editor.viewport_screen(s.viewport,corner_world(t,c,pick.vertex,part))
            if d:=linalg.distance(screen,pointer);seen && d<=best {hover.vertex,hover.part,best=pick.vertex,part,d}
        }
        if hover.vertex>=0 {return}
    }
    for i in 0..<corner_count(c) {
        screen,seen:=editor.viewport_screen(s.viewport,corner_world(t,c,i))
        if d:=linalg.distance(screen,pointer);seen && d<=best {hover.vertex,best=i,d}
    }
    if hover.vertex>=0 {return}
    best=CORNER_REACH
    edges:=make([dynamic][2]int,context.temp_allocator)
    corner_edges(c,&edges)
    pieces:=corners_path(c)?EDGE_PIECES:1
    for edge in edges {
        a,seen_a:=editor.viewport_screen(s.viewport,mm.transform_point(t,edge_at(c,edge,0,true)))
        for k in 1..=pieces {
            b,seen_b:=editor.viewport_screen(s.viewport,mm.transform_point(t,edge_at(c,edge,f32(k)/f32(pieces),true)))
            f:=segment_along(a,b,pointer)
            if d:=linalg.distance(a+(b-a)*f,pointer);seen_a && seen_b && d<=best {hover.edge,hover.along,best=edge[0],(f32(k-1)+f)/f32(pieces),d;hover.at=edge_at(c,edge,hover.along)}
            a,seen_a=b,seen_b
        }
    }
    return
}

// How far along ab the point of it nearest to p is, from 0 at a to 1 at b.
@(private)
segment_along :: proc "contextless" (a,b,p:[$N]f32) -> f32 {
    ab:=b-a
    length:=linalg.dot(ab,ab)
    if !(length>0) {return 0}
    return clamp(linalg.dot(p-a,ab)/length,0,1)
}
