package physics

import "core:math/linalg"
import "mirai:core"
import scene "mirai:engine/scene"
import sim "plugins:physics/runtime/sim"
import mm "mirai:std/math"

// What another owner asks of the bodies (core.Pose_Target), at the start of
// the tick. A place puts the body there at once, with those velocities; a
// character takes the rotation, its up and its yaw, and no angular velocity. A
// following target makes its body head for the pose in the step as a
// kinematic body, pushing what it touches, until it no longer follows; a
// manipulation underneath holds or pulls it again then. A following character is put at
// its pose after every step (step_followed), so neither its own move nor what
// it touches takes it away from what the other owner shows. A body that was not made yet
// is made at the pose, with the velocities of its target (target_made). An
// interpolated character follows its local target in the frame of its stepped parent.
@(step="fixed",loops="game",stage="begin")
physics_pose_targets :: proc(
    state:^Physics_State,targets:^core.Table(core.Pose_Target,.Read),transforms:^core.Table(core.Transform),parents:^core.Table(core.Parent,.Read),
    rigids:^core.Table(Rigid_Body,.Read),characters:^core.Table(Character,.Read),
) {
    c:=core.changes(targets,&state.targets_seen)
    // What left the table was not kept: every follow of what no longer has a target ends.
    if c.all || len(c.gone)>0 {
        for &h,at in state.held.values {
            e:=state.held.entities[at]
            if core.has(targets,e) {continue}
            if l:=link_find(state,e);l!=nil {
                hold_end(state,&h,l,e,.Target,rigids)
                link_touch(state,l)
            }
            h.placed=0
        }
    }
    // A correction to the deck and to a walker on it can arrive in either row order.
    children:=c
    has_children:=false
    for row in core.each_changed(targets,&c) {
        e:=core.entity_at(targets,row)
        if core.has(parents,e) {
            has_children||=core.has(characters,e)
            continue
        }
        if core.has(rigids,e) || core.has(characters,e) || proxied(state,e) {
            target_take(state,e,core.at(targets,row),transforms,parents,rigids)
        }
    }
    if !has_children {return}
    for row in core.each_changed(targets,&children) {
        e:=core.entity_at(targets,row)
        if core.has(parents,e) && core.has(characters,e) {
            target_take(state,e,core.at(targets,row),transforms,parents,rigids)
        }
    }
}

@(private)
target_take :: proc(
    state:^Physics_State,e:core.Entity,target:core.Pose_Target,transforms:^core.Table(core.Transform),
    parents:^core.Table(core.Parent,.Read),rigids:^core.Table(Rigid_Body,.Read),
) {
    local:=core.edit(transforms,e)
    if local==nil {return}
    rotation:=target.rotation==0?mm.QUAT_IDENTITY:linalg.normalize(target.rotation)
    local.scale=target.scale
    l:=link_find(state,e)
    if l==nil || !state.ready || !link_made(state,l) {
        local.position,local.rotation=target.position,rotation
        return
    }
    link_touch(state,l)
    h:=held_take(state,e)
    if h==nil {return}
    if h.placed!=target.placed {
        h.placed=target.placed
        local.position,local.rotation=target.position,rotation
        pose:=target_world(transforms,parents,e,{target.position,rotation})
        target_place(state,l,pose,target.linear,target.angular,target.rest)
    }
    target_follow(state,h,l,e,target,rigids)
}

// What its section holds (scene.Section_Held on an entity that is on: a body a
// seat drives that stands where its section is not loaded, scene_holds) is placed
// and not stepped: its body or character is kinematic, at rest where it is, and
// still collides and is drawn; a place asked meanwhile moves it. Let go, it is
// dynamic again, at rest.
@(step="fixed",loops="game",stage="simulate",after="physics_prepare",before="physics_step")
physics_section_holds :: proc(state:^Physics_State,marks:^core.Table(scene.Section_Held,.Read),rigids:^core.Table(Rigid_Body,.Read)) {
    if !state.ready {return}
    for &h,at in state.held.values {
        e:=state.held.entities[at]
        if .Section not_in h.by || core.has(marks,e) {continue}
        if l:=link_find(state,e);l!=nil {
            hold_end(state,&h,l,e,.Section,rigids)
            link_touch(state,l)
        } else {h.by-={.Section}}
    }
    for row in 0..<core.count(marks) {
        e:=core.entity_at(marks,row)
        h:=held_take(state,e)
        if h==nil || .Section in h.by {continue}
        was:=held_kinematic(h^)
        h.by+={.Section}
        // A body first made in physics_step takes this hold in target_made.
        l:=link_find(state,e)
        if l==nil || !link_made(state,l) {continue}
        hold_type(state,h,l,e,was,rigids)
        link_touch(state,l)
    }
}

// A body made for an entity with a target starts as its target asks: placed
// where it was made, and heading for the pose when it follows.
@(private)
target_made :: proc(s:^Sync,l:^Link,e:core.Entity) {
    if h:=held_of(s.state,e);l.kind==.Body && h!=nil && h.by&(HOLDS_STILL+{.Mover})!={} {
        sim.body_hold(&s.state.world,l.body,true)
    }
    target,on:=core.get(s.targets,e)
    if !on {return}
    h:=held_take(s.state,e)
    if h==nil {return}
    h.placed=target.placed
    target_follow(s.state,h,l,e,target,s.rigids)
}

// A following target holds the body, or leads the character, toward its pose.
@(private)
target_follow :: proc(state:^Physics_State,h:^Held,l:^Link,e:core.Entity,target:core.Pose_Target,rigids:^core.Table(Rigid_Body,.Read)) {
    if !target.follow {
        hold_end(state,h,l,e,.Target,rigids)
        return
    }
    was:=held_kinematic(h^)
    h.by+={.Target}
    h.pose[.Target]=link_body_pose(l,{target.position,target.rotation==0?mm.QUAT_IDENTITY:linalg.normalize(target.rotation)})
    hold_type(state,h,l,e,was,rigids)
    h.linear=target.linear
}

@(private)
proxied :: proc(state:^Physics_State,e:core.Entity) -> bool {
    l:=link_find(state,e)
    return l!=nil && l.kind==.Proxy
}

// Whether the simulation made what the link stands for.
@(private)
link_made :: proc(state:^Physics_State,l:^Link) -> bool {
    #partial switch l.kind {
    case .Body,.Proxy: return sim.body_valid(&state.world,l.body)
    case .Character:   return sim.character_valid(&state.world,l.character)
    }
    return false
}

@(private)
target_world :: proc(
    transforms:^core.Table(core.Transform),parents:^core.Table(core.Parent,.Read),
    e:core.Entity,local:sim.Transform,
) -> sim.Transform {
    parent,has:=core.get(parents,e)
    if !has {return local}
    frame,_:=core.world_of(transforms,parents,parent.entity)
    return {mm.transform_point(frame,local.p),linalg.normalize(frame.rotation*local.q)}
}

@(private)
target_place :: proc(
    state:^Physics_State,l:^Link,pose:sim.Transform,linear,angular:[3]f32,rest:bool,
) {
    world:=&state.world
    state.stats.teleports+=1
    if l.kind==.Character {
        body:=sim.character_body(world,l.character)
        sim.character_set_position(world,l.character,pose.p)
        sim.character_set_rotation(world,l.character,pose.q)
        sim.body_set_linear_velocity(world,body,linear)
    } else {
        at:=link_body_pose(l,pose)
        same:=!pose_differs(sim.body_transform(world,l.body),at)
        if rest && sim.body_type(world,l.body)==.Dynamic {
            if !same || sim.body_is_awake(world,l.body) {sim.body_rest(world,l.body,at.p,at.q)}
        } else if !same || sim.body_linear_velocity(world,l.body)!=linear || sim.body_angular_velocity(world,l.body)!=angular {
            sim.body_set_transform(world,l.body,at.p,at.q)
            sim.body_set_velocity(world,l.body,linear,angular)
        }
    }
}

// Puts every character a following target leads at its pose, with its
// velocity: after the step, so what the step did to it is undone. It looks
// at what is held, not at every body.
@(private)
step_followed :: proc(s:^Sync) {
    state:=s.state
    world:=&state.world
    for h,at in state.held.values {
        e:=state.held.entities[at]
        if .Target not_in h.by || .Freeze in h.by {continue}
        l:=link_find(state,e)
        if l==nil || l.kind!=.Character || !sim.character_valid(world,l.character) {continue}
        pose:=target_world(s.transforms,s.parents,e,h.pose[.Target])
        sim.character_set_position(world,l.character,pose.p)
        sim.character_set_rotation(world,l.character,pose.q)
        sim.body_set_linear_velocity(world,sim.character_body(world,l.character),h.linear)
    }
}
