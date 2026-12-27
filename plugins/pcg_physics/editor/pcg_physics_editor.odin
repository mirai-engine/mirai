package pcg_physics_editor

import "core:fmt"
import "core:math/linalg"
import "mirai:core"
import "mirai:editor"
import erender "mirai:engine/render"
import pcg_physics "plugins:pcg_physics/runtime"
import phys "plugins:physics/runtime"

@(storage)
Pcg_Physics_Components :: struct {provider:editor.Component_Provider}
PCG_PHYSICS_COMPONENTS_DEFAULT :: Pcg_Physics_Components{provider={added=keep_out_companion}}

SIZE_LEAST :: f32(0.01) // m of half a side: a flat mesh still has a box

// A Pcg_Physics_Keep_Out keeps points out of the shape of a Collider: one
// given to an entity without any takes a Box around what it shows. A Collider
// it has is never changed; one whose shape keeps nothing out is said at once.
@(private)
keep_out_companion :: proc(s:^editor.Session,e:core.Entity,t:^core.Table_Info) {
    if t==nil || t.type!=pcg_physics.Pcg_Physics_Keep_Out {return}
    w:=editor.edited_world(s)
    colliders:=core.world_table_of(w,phys.Collider)
    if colliders==nil {return}
    if held,has:=core.get(colliders,e);has {
        if _,_,error:=pcg_physics.pcg_physics_keep_out_pieces(held,0);error!=.None {
            editor.notify(s,fmt.tprintf("The %v Collider of this entity keeps no points out: give it a Box, a Sphere, a Capsule or a Cylinder with a size",held.kind))
        }
        return
    }
    box:=phys.COLLIDER_DEFAULT
    box.kind=.Box
    if renderers:=core.world_table_of(w,erender.Mesh_Renderer);renderers!=nil && s.app!=nil {
        if shown,shows:=core.get(renderers,e);shows {
            if low,high,known:=editor.mesh_bounds(s.app.assets,shown);known {box=box_around(box,low,high)}
        }
    }
    editor.component_add(s,e,editor.component_table(s,"Collider"),&box)
}

@(private)
box_around :: proc "contextless" (c:phys.Collider,low,high:[3]f32) -> phys.Collider {
    c:=c
    half:=(high-low)*0.5
    for v in half {if !(v>=0 && v<=pcg_physics.SIZE_MAX) {return c}}
    c.center=(low+high)*0.5
    c.size=linalg.max(half,[3]f32{SIZE_LEAST,SIZE_LEAST,SIZE_LEAST})
    return c
}
