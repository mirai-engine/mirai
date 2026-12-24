package physics

import "mirai:core"
import scene "mirai:engine/scene"
import sim "plugins:physics/runtime/sim"

// Scale belongs to the shape sync. Translation and rotation go to the solver as a velocity
// after sync, including on the very tick a body is created.
@(step="fixed",stage="simulate",after="physics_prepare",before="physics_step")
physics_movers :: proc(state:^Physics_State,targets:^core.Table(scene.Mover_Target,.Read),
    playback:^core.Table(scene.Mover_State,.Read),colliders:^core.Table(Collider,.Read),
    rigids:^core.Table(Rigid_Body,.Read),transforms:^core.Table(core.Transform),
    parents:^core.Table(core.Parent,.Read),problems:^core.Problems,
) {
    // Unlocked transforms move directly, so a static collider never gets a Mover_Target.
    playing:=core.rows(playback)
    for e,mover in core.each(&playing) {
        if mover.status!=.Playing || core.has(rigids,e) {continue}
        col,has_col:=core.get(colliders,e)
        if !has_col || col.sensor || col.preset==PRESET_TRIGGER {continue}
        if core.problem_find(problems,e,"physics.mover_body")==nil {
            core.report(problems,e,"physics.mover_body",
                "add a kinematic or dynamic Rigid_Body to the Mover so its Collider carries riders")
        }
    }
    for &h,i in state.held.values {
        // Frozen, it still has to reach where its mover ended.
        if .Mover not_in h.by || .Freeze in h.by {continue}
        e:=state.held.entities[i]
        if core.has(targets,e) && core.has(rigids,e) {continue}
        if l:=link_find(state,e);l!=nil {
            mover_release(state,&h,l,e,rigids)
        } else {h.by-={.Mover}}
    }
    it:=core.rows(targets)
    for e,target in core.each(&it) {
        if !core.has(rigids,e) {continue}
        h:=held_take(state,e)
        if h==nil {
            memory_problem(problems,e,"the kinematic hold for this mover")
            continue
        }
        was:=held_kinematic(h^)
        h.by+={.Mover}
        h.pose[.Mover]=target_world(transforms,parents,e,{target.pose.position,target.pose.rotation})
        h.mover_release=target.release
        if l:=link_find(state,e);l!=nil && l.kind==.Body {
            hold_type(state,h,l,e,was,rigids)
        }
        if .Target in h.by {continue}
        if local,ok:=core.get(transforms,e);ok && local.scale!=target.pose.scale {
            core.edit(transforms,e).scale=target.pose.scale
        }
    }
}

@(private)
mover_release :: proc(state:^Physics_State,h:^Held,l:^Link,e:core.Entity,
                      rigids:^core.Table(Rigid_Body,.Read)) {
    hold_end(state,h,l,e,.Mover,rigids)
    // A door at its stop has no residual velocity to give back to a dynamic body.
    if !held_kinematic(h^) {sim.body_set_velocity(&state.world,l.body,{},{})}
    link_touch(state,l)
}

@(step="fixed",stage="react")
physics_signals :: proc(events:core.Ref(Physics_Events),bindings:^core.Table(scene.Signals,.Read),
    requests:^scene.Signal_Requests,remotes:^core.Table(core.Remote,.Read),
) {
    if core.count(bindings)==0 {return}
    for event in events.overlap_begin.items {
        if core.owned(remotes,event.collider) {scene.emit(requests,bindings,event.collider,.On_Entered)}
    }
    for event in events.overlap_end.items {
        if core.owned(remotes,event.collider) {scene.emit(requests,bindings,event.collider,.On_Exited)}
    }
}
