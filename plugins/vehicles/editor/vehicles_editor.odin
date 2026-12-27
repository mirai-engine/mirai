package vehicles_editor

import "core:math"
import "core:math/linalg"
import "mirai:core"
import "mirai:editor"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/geom"
import mm "mirai:std/math"
import vehicles "plugins:vehicles/runtime"

@(storage)
Vehicles_Components :: struct {provider:editor.Component_Provider}
VEHICLES_COMPONENTS_DEFAULT :: Vehicles_Components{provider={start=wheel_start}}

WHEEL_ROUNDNESS :: f32(0.9) // of the radius: how far out the box of a wheel reaches up, down, ahead and behind. An octagon does; a box does not
WHEEL_SLIM :: f32(0.9) // of the radius: the widest half of a wheel. A ball is as wide as it is tall
WHEEL_OFF_AXLE :: f32(0.05) // of the radius: how far the middle of a wheel may be from its axle

// A Wheel given to an entity that shows one starts with the radius and the half width of what it and
// what hangs from it show, when that is a wheel without a doubt.
@(private)
wheel_start :: proc(s:^editor.Session,e:core.Entity,t:^core.Table_Info,value:rawptr) {
    if t==nil || t.type!=vehicles.Wheel || s.app==nil || s.app.assets==nil {return}
    w:=editor.shown_world(s)
    axle:=editor.entity_world(w,e)
    points:=make([dynamic][3]f32,context.temp_allocator)
    pending:=make([dynamic]core.Entity,context.temp_allocator)
    append(&pending,e)
    for len(pending)>0 {
        at:=pop(&pending)
        append(&pending,..editor.entity_children(w,at))
        shown:=editor.entity_get(w,at,erender.Mesh_Renderer) or_continue
        buffer:geom.Mesh_Buffer
        geom.mesh_buffer_init(&buffer,context.temp_allocator)
        if !host.assets_geometry(s.app.assets,shown.mesh,shown.shape,&buffer) {continue}
        placed:=editor.entity_world(w,at)
        for p in buffer.positions {
            append(&points,mm.quat_rotate(conj(axle.rotation),mm.transform_point(placed,p)-axle.position))
        }
    }
    if radius,half_width,round:=wheel_measure(points[:]);round {
        wheel:=(^vehicles.Wheel)(value)
        wheel.radius,wheel.half_width=radius,half_width
    }
}

// The radius and the half width of what points, in the axes of a Wheel (metres, +X its axle), are the
// surface of. False unless it is a cylinder around the axle, slimmer than a ball.
@(private)
wheel_measure :: proc "contextless" (points:[][3]f32) -> (radius,half_width:f32,ok:bool) {
    if len(points)==0 {return}
    low,high:=points[0],points[0]
    out:f32
    for p in points {
        low,high=linalg.min(low,p),linalg.max(high,p)
        out=max(out,linalg.length2(p.yz))
    }
    radius,half_width=math.sqrt(out),0.5*(high.x-low.x)
    if !(radius>=0.01 && radius<=max(f32)) || !(half_width>0 && half_width<=WHEEL_SLIM*radius) {return 0,0,false}
    for axis in 1..=2 {
        if min(-low[axis],high[axis])<WHEEL_ROUNDNESS*radius || abs(low[axis]+high[axis])>2*WHEEL_OFF_AXLE*radius {return 0,0,false}
    }
    return radius,half_width,true
}
