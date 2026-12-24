package physics

import "core:math/linalg"
import "mirai:core"
import scene "mirai:engine/scene"
import volume "mirai:engine/volume"
import mm "mirai:std/math"

// A force that lasts on the bodies in the Volume of its entity: a draught in
// a shaft, a lift, a magnet, a whirl. Each tick it asks apply_area for its
// volume where the entity is, once for its force and once for its
// acceleration; core.disable turns it off without losing its values. Without
// a Volume it pushes in the whole world.
@(component,description="Pushes the bodies in the Volume of its entity every tick: away from its center or the apex of a Cone, along the up of a Plane, or along a direction of the entity. A force moves a light body more than a heavy one; an acceleration moves any the same. Both rise over its blend inside the border.")
Force_Field :: struct {
    force:f32 `mirai:"unit=N"`,   // negative pulls in
    acceleration:f32 `mirai:"unit=m/s^2"`, // the same on any mass, with the force; negative pulls in
    along:[3]f32,                 // in the frame of the entity; zero: away from its center or the apex of a Cone, or along the up of a Plane
    blend:f32 `mirai:"min=0,unit=m"`, // inside the border of the Volume, where the push rises from 0
    filter:Query_Filter,
}

FORCE_FIELD_DEFAULT :: Force_Field{filter=QUERY_FILTER_DEFAULT}

@(step="fixed",stage="simulate",before="physics_prepare",stale="World_Transform")
force_fields_step :: proc(fields:^core.Table(Force_Field,.Read),volumes:^core.Table(volume.Volume,.Read),worlds:^core.Table(core.World_Transform,.Read),parents:^core.Table(core.Parent,.Read),sections:^core.Table(scene.Scene_Reference,.Read),bodies:^Body_Requests,time:core.Time) {
    if !time.playing || !(time.dt>0) {return}
    for row in 0..<core.count(fields) {
        field:=core.at(fields,row)
        if field.force==0 && field.acceleration==0 {continue}
        e:=core.entity_at(fields,row)
        area,pose,_,rules:=volume.placed({volumes,worlds,parents,sections,nil},e)
        if !rules {continue}
        along:=linalg.normalize0(field.along)
        if world,placed:=core.get(worlds,e);placed {along=mm.quat_rotate(world.rotation,along)}
        for strength,per_mass in ([2]f32{field.force,field.acceleration}) {
            if strength==0 {continue}
            apply_area(bodies,area,pose,strength,along,per_mass=per_mass==1,blend=field.blend,filter=field.filter,outline_of=e)
        }
    }
}
