package cloth_ragdoll

import "core:math/linalg"
import "mirai:core"
import mm "mirai:std/math"
import anim "plugins:animation/runtime"
import cloth "plugins:cloth/runtime"
import phys "plugins:physics/runtime"
import ragdoll "plugins:ragdoll/runtime"

// A cloth on a rig with a Ragdoll meets the capsules and spheres of its bodies, on the bones they are
// bound to, while its entity has no Cloth_Colliders: a skirt that hangs around the legs the ragdoll has
// already. A cloth follows the drawn bones on the GPU, so nothing here runs but when what it is made from
// changes.

// The bone a cloth was last found with: when its rig binds its skeleton again, its row moves.
@(private)
Bound :: struct {
    bone:anim.Bone_Ref,
    handle:anim.Bone_Handle,
}

@(storage,life="world_host")
Cloth_Bodies_Seen :: struct {
    cloths,lists,ragdolls,bones,colliders,parents:core.Seen,
    bound:core.Entity_Map(Bound), // by the entity with the Cloth
    waiting:bool, // a rig has no skeleton yet
}

cloth_bodies_seen_free :: proc(seen:^Cloth_Bodies_Seen) {core.entity_map_destroy(&seen.bound)}

@(step="render",loops="game editor",before="cloth_render")
cloth_ragdoll_bodies :: proc(
    cloths:^core.Table(cloth.Cloth,.Read),lists:^core.Table(cloth.Cloth_Colliders,.Read),bodies:^cloth.Cloth_Bodies,
    ragdolls:^core.Table(ragdoll.Ragdoll,.Read),bones:^core.Table(ragdoll.Ragdoll_Bone,.Read),colliders:^core.Table(phys.Collider,.Read),
    locals:^core.Table(core.Transform,.Read),parents:^core.Table(core.Parent,.Read),
    playback:core.Ref(anim.Playback),collision:core.Ref(phys.Collision_Settings),seen:^Cloth_Bodies_Seen,problems:^core.Problems,
) {
    if bodies==nil || seen==nil {return}
    changed:=seen.waiting | core.touched(cloths,&seen.cloths) | core.touched(lists,&seen.lists) | core.touched(ragdolls,&seen.ragdolls) |
        core.touched(bones,&seen.bones) | core.touched(colliders,&seen.colliders) | core.touched(parents,&seen.parents)
    for bound in seen.bound.values {
        if changed {break}
        now,_:=anim.animation_bone_bind(playback,bound.handle.rig,bound.bone)
        changed=now!=bound.handle
    }
    if !changed {return}
    seen.waiting=false
    core.entity_map_clear(&bodies.cloths)
    core.entity_map_clear(&seen.bound)
    for row in 0..<core.count(cloths) {
        e:=core.entity_at(cloths,row)
        if core.has(lists,e) {continue}
        rig:=core.ancestor_with(parents,ragdolls,e)
        if rig==core.NONE {continue}
        placed:=core.world_of(locals,parents,e) or_continue
        found:cloth.Cloth_Body_Colliders
        bound:Bound
        for bone_row in 0..<core.count(bones) {
            bone:=core.at(bones,bone_row)
            if bone.rig!=rig {continue}
            body:=core.entity_at(bones,bone_row)
            collider:=core.get(colliders,body) or_continue
            if phys.collision_of_collider(collision.ptr,collider).sensor {continue}
            local,_:=core.world_of(locals,parents,body)
            made:=body_collider(collider,local.scale,bone.offset,placed.scale) or_continue
            handle,known:=anim.animation_bone_bind(playback,rig,bone.bone)
            if !known {seen.waiting=true;continue}
            // The first of its pose is the rig itself: no bone of the skeleton.
            if handle.index<1 {continue}
            made.bone=u32(handle.index-1)
            cloth.cloth_body_add(&found,made)
            bound={bone.bone,handle}
        }
        if found.count==0 {continue}
        _,kept:=core.entity_map_put(&bodies.cloths,e,found)
        if kept {_,kept=core.entity_map_put(&seen.bound,e,bound)}
        if !kept {core.report(problems,e,"cloth.memory","out of memory for the bodies its cloth meets; free memory")}
    }
}

// The capsule or the sphere of a body on a bone as a cloth meets it, in the metres of an entity of that
// scale: false for another shape or one without size.
@(private)
body_collider :: proc "contextless" (collider:phys.Collider,body_scale:[3]f32,offset:mm.Transform,cloth_scale:[3]f32) -> (made:cloth.Cloth_Body_Collider,ok:bool) {
    if collider.kind!=.Capsule && collider.kind!=.Sphere {return}
    size,unit:=linalg.abs(body_scale),linalg.abs(cloth_scale)
    metre:=max(unit.x,unit.y,unit.z)
    if !(metre>1e-6) {return}
    half:=[3]f32{0,collider.size.y*size.y if collider.kind==.Capsule else 0,0}
    center:=collider.center*body_scale
    made={
        anchor=offset.position,friction=collider.friction,
        kind=.Capsule if collider.kind==.Capsule else .Sphere,
        radius=collider.size.x*(max(size.x,size.z) if collider.kind==.Capsule else max(size.x,size.y,size.z))/metre,
        point_a=mm.quat_rotate(offset.rotation,center-half)/metre,
        point_b=mm.quat_rotate(offset.rotation,center+half)/metre,
    }
    return made,made.radius>0
}
