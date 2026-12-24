package mirai_physics

import "mirai:std/spatial"
import "mirai:std/base"
import math "mirai:std/math"

// A region of the world that forces and impulses are applied in, as whoever asks for them describes it:
// the model has no shape of its own for it. `weight` says how much of the region a point is in, 0 outside
// it and up to 1 inside; `bounds` is a box of the world that holds it, which may have no end.
Area :: struct {
    bounds:Aabb,
    center:Vec3,   // what a radial push goes away from
    weight:proc "contextless" (user:rawptr,point:Vec3) -> f32,
    // Takes an impulse for a body or a character something keeps from moving (body_hold, character_set_held),
    // per kilogram with per_mass, at the center of mass it has let go; false when it takes none, as without it.
    held:proc(user:rawptr,body:Body_Handle,impulse:Vec3) -> bool,
    user:rawptr,
}

// A force (N) or, with `impulse`, an impulse (N s) on every dynamic body the filter sees whose center of
// mass is in the area, once per body; with `per_mass`, per kilogram of each body, the same on any mass: an
// acceleration (m/s^2) for a force, a change of velocity (m/s) for an impulse. `radial` pushes away from
// the center of the area by force.x (negative pulls in); without it the force is the vector. The weight of
// the area at the body is the share of the force it gets. count: the bodies pushed. ok is false, and nothing is pushed, for values that are not valid.
world_apply_area :: proc(w:^World,area:Area,force:Vec3,radial:=false,impulse:=false,per_mass:=false,filter:=QUERY_FILTER_DEFAULT) -> (count:int,ok:bool) {
    if w==nil || len(w.bodies)==0 || area.weight==nil {return 0,false}
    if !finite(area.center,force) {return 0,false}
    box:=area.bounds
    for axis in 0..<3 {if !(box.min[axis]>=-max(f32) && box.max[axis]<=max(f32) && box.min[axis]<=box.max[axis]) {return 0,false}}
    marks:=w.step.color_bits[:w.step.color_words]
    for &word in marks {word=0}
    query:=spatial.dynamic_tree_query(&w.trees[DYNAMIC_TREE],box)
    for _,user in spatial.tree_query_next(&query) {
        shape:=&w.shapes[user]
        body:=&w.bodies[shape.body]
        held:=impulse && area.held!=nil && body.type==.Kinematic
        if body.type!=.Dynamic && !held || query_response(w,shape,filter)==.Ignore || !math.aabb_overlaps(shape.aabb,box) {continue}
        slot:=int(shape.body)
        bit:=u64(1)<<u32(slot&63)
        if marks[slot>>6]&bit!=0 {continue}
        marks[slot>>6]|=bit
        handle:=body_handle(w,shape.body)
        center:=body_own_center(w,handle) if held else body.center
        at:=area.weight(area.user,center)
        if !(at>0) {continue}
        vector:=force
        if radial {vector=normalize(center-area.center)*force.x}
        vector*=min(at,1)
        if vector=={} {continue}
        if held {
            if area.held(area.user,handle,vector) {count+=1}
            continue
        }
        if per_mass {vector*=body.mass}
        if impulse {
            if .Character in body.flags {
                for &character,character_slot in w.characters[:w.character_high] {
                    if character.generation&1!=0 && character.body==handle {
                        character_launch(w,Character_Handle(base.handle_make(u32(character_slot),character.generation)),vector*body.inv_mass)
                        break
                    }
                }
                count+=1
                continue
            }
            body_apply_impulse(w,handle,vector)
        } else {
            body_apply_force(w,handle,vector)
        }
        count+=1
    }
    return count,true
}
