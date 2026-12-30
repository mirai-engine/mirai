package physics

import "mirai:core"
import sim "plugins:physics/runtime/sim"
import mm "mirai:std/math"

// A proxy is an entity that stands for a body some other library owns, as the
// groups of a broken destructible do: it can be placed and given a pose target like a
// body of its own, but the simulation never makes or ends the body. Its entity stands
// at `center` in the frame of the body, with its axes: what places the entity places the
// body that far behind it.

// Makes the entity stand for a body that exists in the simulation, at center (m, in the frame of the body).
// A body physics made for the entity's own Collider or Rigid_Body is ended: the body stands for them.
// False when the entity is a Character, when another generation of its index has a body of its own, or
// without memory.
proxy_set :: proc(state:^Physics_State,e:core.Entity,body:sim.Body_Handle,center:=[3]f32{}) -> bool {
    if !state.ready || !sim.body_valid(&state.world,body) || !sim.finite(center) {return false}
    listed:=false
    if held:=core.entity_map_held(&state.links,e);held!=core.NONE {
        l:=core.entity_map_get(&state.links,held)
        switch {
        case l.kind==.Proxy && held==e && l.body==body:
            if l.pose.p!=center {
                l.pose.p=center
                slot_stamp(state,state.link_stamps[:],link_index(state,l))
                link_touch(state,l)
            }
            return true
        case l.kind==.Proxy:
            proxy_remove(state,held)
            listed=held==e
        case l.kind==.Character || held!=e && l.kind!=.None: return false
        case l.kind!=.None:
            s:=Sync{state=state}
            link_release(&s,l)
        }
    }
    // The step brings back the rows of every proxy: who owns its body changes it without telling.
    if !listed {
        if _,err:=append(&state.proxies,e);err!=nil {return false}
    }
    if links_put(state,e,Link{kind=.Proxy,body=body,pose={p=center,q=mm.QUAT_IDENTITY}})==nil {return false}
    // Without room for the links it looks at, the step looks at every one.
    if cap(state.touched)<2*len(state.links.values) && reserve(&state.touched,4*len(state.links.values))!=nil {state.touched_all=true}
    return true
}

proxy_remove :: proc(state:^Physics_State,e:core.Entity) {
    at:=core.entity_map_index(&state.links,e)
    if at<0 || state.links.values[at].kind!=.Proxy {return}
    body:=state.links.values[at].body
    if h:=held_of(state,e);h!=nil {
        if held_kinematic(h^) && sim.body_valid(&state.world,body) {
            sim.body_set_velocity(&state.world,body,{},{})
            sim.body_hold(&state.world,body,false)
        }
        if sim.joint_valid(&state.world,h.pull) {sim.joint_destroy(&state.world,h.pull)}
        h^={}
    }
    for &joint in state.joints.values {
        if joint.a!=body && joint.b!=body {continue}
        if sim.joint_valid(&state.world,joint.joint) {sim.joint_destroy(&state.world,joint.joint)}
        joint.joint,joint.a,joint.b={},{},{}
    }
    links_remove_at(state,at)
    // The links moved, and poses_write drops the entity from the proxies.
    state.touched_all=true
}

// Where the entity of a link is when its body is at pose: a proxy's stands at its center.
@(private)
link_entity_pose :: #force_inline proc "contextless" (l:^Link,pose:sim.Transform) -> sim.Transform {
    if l.kind!=.Proxy {return pose}
    return {p=pose.p+mm.quat_rotate(pose.q,l.pose.p),q=pose.q}
}

// Where the body of a link is when its entity is at pose.
@(private)
link_body_pose :: #force_inline proc "contextless" (l:^Link,pose:sim.Transform) -> sim.Transform {
    if l.kind!=.Proxy {return pose}
    return {p=pose.p-mm.quat_rotate(pose.q,l.pose.p),q=pose.q}
}

// Where the entity of a proxy stands in the frame of its body (m); zero for any other entity.
@(private)
proxy_center :: proc(state:^Physics_State,e:core.Entity) -> [3]f32 {
    if e==core.NONE {return {}}
    l:=link_find(state,e)
    return l!=nil && l.kind==.Proxy?l.pose.p:{}
}
