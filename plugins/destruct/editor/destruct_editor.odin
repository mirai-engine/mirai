package destruct_editor

import "core:math/linalg"
import "mirai:core"
import "mirai:editor"
import erender "mirai:engine/render"
import volume "mirai:engine/volume"
import mm "mirai:std/math"
import destruct "plugins:destruct/runtime"

@(storage)
Destruct_Components :: struct {provider:editor.Component_Provider}
DESTRUCT_COMPONENTS_DEFAULT :: Destruct_Components{provider={added=strain_companion}}

STRAIN_HALF_MIN :: f32(0.05) // m: half the box of a flat mesh, across it

// A Strain_Field given to an entity without a Volume takes a box: around what the entity and what
// hangs from it show, or that of VOLUME_DEFAULT when they show nothing.
@(private)
strain_companion :: proc(s:^editor.Session,e:core.Entity,t:^core.Table_Info) {
    if t==nil || t.type!=destruct.Strain_Field {return}
    w:=editor.shown_world(s)
    if editor.entity_has(w,e,volume.Volume) {return}
    area:=volume.VOLUME_DEFAULT
    if half,shown:=shown_half(s,w,e);shown {area=volume.box(half)}
    editor.component_add(s,e,editor.component_table(s,"Volume"),&area)
}

// Half the box, centered on an entity and in its axes and scale, that holds the meshes it and what
// hangs from it show. False when they show none, or it has a scale of zero.
@(private)
shown_half :: proc(s:^editor.Session,w:core.World_Ref,e:core.Entity) -> (half:[3]f32,shown:bool) {
    if s.app==nil {return}
    placed:=editor.entity_world(w,e)
    scale:=linalg.abs(placed.scale)
    if !(min(scale.x,scale.y,scale.z)>1e-6) {return}
    pending:=make([dynamic]core.Entity,context.temp_allocator)
    append(&pending,e)
    for len(pending)>0 {
        at:=pop(&pending)
        append(&pending,..editor.entity_children(w,at))
        mesh:=editor.entity_get(w,at,erender.Mesh_Renderer) or_continue
        low,high:=editor.mesh_bounds(s.app.assets,mesh) or_continue
        child:=editor.entity_world(w,at)
        for corner in 0..<8 {
            p:=[3]f32{corner&1==0?low.x:high.x,corner&2==0?low.y:high.y,corner&4==0?low.z:high.z}
            from:=mm.quat_rotate(conj(placed.rotation),mm.transform_point(child,p)-placed.position)
            half=linalg.max(half,linalg.abs(from))
        }
        shown=true
    }
    return linalg.max(half,STRAIN_HALF_MIN)/scale,shown
}
