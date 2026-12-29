package animation_physics

import "mirai:core"
import anim "plugins:animation/runtime"
import locomotion "plugins:locomotion/runtime"
import phys "plugins:physics/runtime"

GROUNDING_LAND_BLEND :: f32(0.1)

GROUNDING_TAKEOFF_BLEND :: f32(0.05)

// Release briefly on takeoff. Fade influence back to the authored weight without changing
// the rig's contact goals, even when a swimmer or flyer still touches the floor.
@(step="fixed",stage="simulate",after="physics_step",before="animation_sample")
animation_grounding :: proc(
    found:^core.Table(phys.Character_State,.Read),states:^core.Table(locomotion.Locomotion_State,.Read),
    animations:^core.Table(anim.Animation,.Read),modifiers:core.Ref(anim.Modifier_Runtime),
    sets:core.Ref(anim.Character_Assets),requests:^anim.Animation_Requests,
) {
    for row in 0..<core.count(found) {
        entity:=core.entity_at(found,row)
        if !core.has(animations,entity) {continue}
        profile:=anim.modifier_profile(modifiers,sets,entity)
        if profile==nil || anim.modifier_count(profile^,.Grounding)==0 {continue}
        grounded:=core.at(found,row).standing
        if state,has:=core.get(states,entity);has {
            grounded&&=state.mode!=locomotion.MODE_SWIMMING && state.mode!=locomotion.MODE_FLYING
        }
        fade:=profile.grounding.blend_time
        if fade<=0 {fade=GROUNDING_LAND_BLEND}
        if !grounded {fade=min(fade,GROUNDING_TAKEOFF_BLEND)}
        name,_,_:=anim.modifier_definition(profile,.Grounding,0)
        anim.modifier(requests,{rig=entity,kind=.Grounding,support=true,enabled=grounded,
            weight=1 if grounded else 0,fade=fade},name)
    }
}
