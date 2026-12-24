package portals

import "core:math/linalg"
import "mirai:core"
import erender "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import mm "mirai:std/math"

// A traveler halfway through a portal is seen on both of its sides: while a
// mesh of it, or of anything that hangs from it, reaches across the plane of an
// opening, it is drawn again where the portal carries it, so the part that went
// in comes out of the exit. The copy is the mesh as it is drawn in the frame:
// where it is, posed, with what its entity gives its materials. The part of
// each copy behind its plane is inside the wall the portal is on. A mirror
// shows the whole traveler in its nested view.

// What the instance of a mesh of the world is made from.
@(params)
Drawn_Meshes :: struct {
    worlds:^core.Table(core.World_Transform,.Read),
    meshes:^core.Table(erender.Mesh_Renderer,.Read),
    generated:^core.Table(erender.Generated_Mesh,.Read),
    slots:^core.Table(erender.Material_Slots,.Read),
    values:^core.Table(erender.Material_Values,.Read),
    lives:^core.Table(erender.Material_Live,.Read),
    hidden:^core.Table(erender.Hidden,.Read),
    elsewhere:^core.Table(erender.Drawn_Elsewhere,.Read),
    layers:^core.Table(erender.Layers,.Read),
    carried:^core.Table(core.Carried,.Read),
    parents:^core.Table(core.Parent,.Read),
    locals:^core.Table(core.Transform,.Read),
    cameras:^core.Table(erender.Camera,.Read),
    offsets:^core.Table(erender.Draw_Offset,.Read),
    draws:core.Ref(erender.Draw_Transforms),
    chosen:core.Ref(erender.View_Camera),
    posed:core.Ref(erender.Posed_Meshes),
    hierarchy:core.Ref(core.Hierarchy),
}

@(step="render",loops="game editor",before="render_sync")
portals_doubles :: proc(
    portals:^core.Table(Portal,.Read),travelers:^core.Table(Traveler,.Read),sections:^core.Table(scene.Scene_Reference,.Read),
    drawn:Drawn_Meshes,assets:^host.Assets,renderer:^erender.Renderer,extras:^host.Frame_Extras,frame:core.Frame_Time,
) {
    if assets==nil || core.count(portals)==0 || core.count(travelers)==0 {return}
    nearest:=portals_nearest(portals,travelers,drawn.worlds,sections,nil)
    for ranked in nearest.items[:nearest.count] {
        e:=core.entity_at(portals,ranked.row)
        gate:=gate_make(e,core.at(portals,ranked.row),drawn.worlds,sections,drawn.hidden,drawn.parents,frame) or_continue
        for t in 0..<core.count(travelers) {
            traveler:=core.entity_at(travelers,t)
            for at:=traveler;at!=core.NONE; {
                // A traveler that hangs from another, as who drives a vehicle, is doubled by itself.
                own:=at==traveler || !core.has(travelers,at)
                if own {
                    if instance,ok:=double_make(drawn,assets,renderer,frame,at,gate);ok {host.extras_instance_add(extras,instance)}
                }
                at=core.subtree_next(drawn.hierarchy,traveler,at,own)
            }
        }
    }
}

// The copy of the mesh of an entity behind the exit of a portal, when the mesh reaches across its opening.
@(private)
double_make :: proc(d:Drawn_Meshes,assets:^host.Assets,renderer:^erender.Renderer,frame:core.Frame_Time,e:core.Entity,gate:Gate) -> (instance:erender.Instance_Desc,ok:bool) {
    origin:[3]f32
    shown:=erender.mesh_of(d.meshes,d.generated,e,origin=&origin) or_return
    world:=core.get(d.worlds,e) or_return
    if core.has(d.elsewhere,e) || erender.is_hidden(d.hidden,d.parents,e) || erender.rider_hidden(d.carried,d.parents,e) {return}
    mesh:=shown.mesh!={}?host.assets_mesh(assets,shown.mesh):host.assets_shape(assets,shown.shape)
    if mesh==nil {return}
    anchor,placed:=erender.instance_place(world,frame,d.offsets,d.parents,d.worlds,d.locals,d.cameras,e,d.draws,origin,d.chosen)
    placed[3].xyz+=anchor
    if !reaches_across(gate.entrance,placed,mesh.bounds_min,mesh.bounds_max) {return}
    live:=live_inherited(d.lives,d.parents,e,max(int(mesh.slot_count),1))
    slots,_:=core.get(d.slots,e)
    instance=erender.mesh_instance(assets,shown,gate.through*placed,erender.appearance_of(d.values,d.generated,e),&live,slots) or_return
    if d.posed.ptr!=nil {
        if pose:=core.entity_map_get(&d.posed.poses,e);pose!=nil && (pose.replace_source || pose.source==instance.mesh) &&
           erender.pose_valid(renderer,pose.pose) && erender.pose_source(renderer,pose.pose)==pose.source {
            instance.mesh,instance.pose=pose.source,pose.pose
        }
    }
    if in_layers,has_layers:=core.get(d.layers,e);has_layers {instance.layers=in_layers.mask}
    instance.object_id,instance.copy_owner,instance.copy_variant=u64(e),u64(gate.entity),1
    return instance,true
}

// Whether the box of a mesh placed by a matrix is on both sides of the plane of an opening, within its square.
@(private)
reaches_across :: proc "contextless" (entrance:mm.Transform,placed:mm.Mat4,bounds_min,bounds_max:[3]f32) -> bool {
    inverse:=conj(entrance.rotation)
    low:=[3]f32{max(f32),max(f32),max(f32)}
    high:=-low
    for i in 0..<8 {
        corner:=[4]f32{i&1!=0?bounds_max.x:bounds_min.x,i&2!=0?bounds_max.y:bounds_min.y,i&4!=0?bounds_max.z:bounds_min.z,1}
        local:=mm.quat_rotate(inverse,(placed*corner).xyz-entrance.position)
        low,high=linalg.min(low,local),linalg.max(high,local)
    }
    half:=0.5*entrance.scale.xy
    return low.z<0 && high.z>0 && high.x>=-half.x && low.x<=half.x && high.y>=-half.y && low.y<=half.y
}

// What is live on an entity, with the named values of what it hangs from, of
// every slot, under its own: as render_sync gives them to its mesh.
@(private)
live_inherited :: proc(lives:^core.Table(erender.Material_Live,.Read),parents:^core.Table(core.Parent,.Read),e:core.Entity,slots:int) -> (live:erender.Material_Live) {
    live,_=core.get(lives,e)
    if core.count(lives)==0 {return}
    at:=e
    for _ in 0..=core.HIERARCHY_DEPTH {
        parent:=core.get(parents,at) or_break
        at=parent.entity
        above:=core.get(lives,at) or_continue
        for name,i in above.names[:min(int(above.count),len(above.names))] {
            for slot in 0..<slots {
                if erender.material_value_find(&live,slot,name)<0 {erender.material_value_hashed(&live,name,above.values[i],slot)}
            }
        }
    }
    return
}
