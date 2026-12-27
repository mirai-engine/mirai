package behavior_editor

import "core:math"
import "core:math/linalg"
import "mirai:core"
import "mirai:editor"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/ai"
import mm "mirai:std/math"
import behavior "plugins:behavior/runtime"
import phys "plugins:physics/runtime"

Overlay :: enum {Perception,Objects,Targets}
OVERLAYS :: [Overlay]string{
    .Perception="behavior.perception",.Objects="behavior.smart_objects",.Targets="behavior.targets",
}

OVERLAY_LINES :: 8192 // independent budgets so a crowd cannot hide the other overlays
PERCEPTION_VIEW_ARC :: 24     // segments of a whole circle
CONE_COLOR :: mm.Vec4{1,0.85,0.3,0.9}
KEEP_COLOR :: mm.Vec4{1,0.85,0.3,0.3}
AWARE_COLOR :: mm.Vec4{0.4,0.9,1,0.8}
SEEN_COLOR :: mm.Vec4{1,0.35,0.25,1}
HEARD_COLOR :: mm.Vec4{0.5,0.6,1,1}

FREE_COLOR :: mm.Vec4{0.25,1,0.45,1}
CLAIMED_COLOR :: mm.Vec4{1,0.65,0.15,1}
OCCUPIED_COLOR :: mm.Vec4{0.45,0.65,1,1}
CLOSED_COLOR :: mm.Vec4{0.9,0.25,0.25,0.8}

@(storage)
Behavior_View :: struct {
    vertices:[dynamic]erender.Debug_Vertex,
}

behavior_view_free :: proc(v:^Behavior_View) {
    delete(v.vertices)
    v^={}
}

@(step="frame")
behavior_overlays :: proc(s:^editor.Session) {
    w:=editor.shown_world(s)
    available:=w.data!=nil && core.world_table_of(w,core.World_Transform)!=nil
    for name,kind in OVERLAYS {
        desc:=editor.View_Mode_Desc{name=name,group="Advanced",submenu="Behavior",overlay=true}
        switch kind {
        case .Perception:
            desc.label,desc.icon="Perception",.Eye
            if !available || core.world_table_of(w,behavior.Perceiver)==nil {
                desc.reason="The shown world has no Perceiver table"
            }
        case .Objects:
            desc.label,desc.icon="Smart Objects",.Layers
            if !available || core.world_table_of(w,behavior.Smart_Object)==nil {
                desc.reason="The shown world has no Smart Object table"
            }
        case .Targets:
            desc.label,desc.icon="Mind targets",.Target
            if !available || core.world_table_of(w,behavior.Mind_Agent)==nil ||
                core.world_table_of(w,behavior.Mind_State)==nil {
                desc.reason="The shown world has no mind tables"
            }
        }
        editor.view_mode_declare(s,desc)
    }
}

@(step="render",after="render_sync")
behavior_view_lines :: proc(s:^editor.Session,view:^Behavior_View,extras:^host.Frame_Extras) {
    selected:[]core.Entity
    if s.selection!=nil {selected=s.selection.entities[:]}
    combined:erender.Debug_Lines
    for name,kind in OVERLAYS {
        if !editor.view_overlay_enabled(s,name) {continue}
        w:=editor.shown_world(s)
        worlds:=core.world_table_of(w,core.World_Transform)
        if worlds==nil {return}
        if len(combined.vertices)==0 {
            if len(view.vertices)==0 && resize(&view.vertices,len(OVERLAYS)*2*OVERLAY_LINES)!=nil {return}
            combined=erender.debug_lines_make(view.vertices[:],depth_test=false)
        }
        lines:=erender.debug_lines_make(combined.vertices[combined.count:][:2*OVERLAY_LINES])
        switch kind {
        case .Perception: draw_perception(&lines,w,worlds,selected)
        case .Objects: draw_objects(&lines,w,worlds)
        case .Targets: draw_targets(&lines,w,worlds,selected)
        }
        combined.count+=lines.count
        combined.dropped+=lines.dropped
    }
    if combined.count>0 {host.extras_debug_lines_add(extras,combined)}
}

@(private)
sight_bodies :: proc(w:core.World_Ref) -> behavior.Sight_Bodies {
    // Without a table each height is that of a person (sight_height).
    return {core.read(core.world_table_of(w,phys.Collider)),core.read(core.world_table_of(w,phys.Character_State))}
}

@(private)
draw_perception :: proc(
    lines:^erender.Debug_Lines,w:core.World_Ref,worlds:^core.Table(core.World_Transform),
    selected:[]core.Entity,
) {
    perceivers:=core.world_table_of(w,behavior.Perceiver)
    perceptions:=core.world_table_of(w,behavior.Perception)
    if perceivers==nil {return}
    bodies:=sight_bodies(w)
    show:=perceivers.entities[:core.count(perceivers)]
    for e in selected {
        if core.has(perceivers,e) {show=selected;break}
    }
    for e in show {
        p,found:=core.get(perceivers,e)
        pose,placed:=core.get(worlds,e)
        if !found || !placed {continue}
        eye:=pose.position+mm.Vec3{0,behavior.sight_height(p.eyes,behavior.SIGHT_EYES,bodies,e,pose.scale.y),0}
        forward:=mm.quat_forward(pose.rotation)
        forward.y=0
        if !(linalg.length(forward)>1e-4) {forward={0,0,-1}}
        forward=linalg.normalize(forward)
        draw_cone(lines,eye,forward,p.sight,p.angle,CONE_COLOR,true)
        draw_cone(lines,eye,forward,p.sight*behavior.SIGHT_KEEP,
            p.angle*behavior.SIGHT_KEEP,KEEP_COLOR,false)
        if p.aware>0 {
            erender.debug_circle(lines,eye,{0,1,0},min(p.aware,p.sight),
                AWARE_COLOR,PERCEPTION_VIEW_ARC)
        }
        if perceptions==nil {continue}
        mine,remembers:=core.get(perceptions,e)
        if !remembers {continue}
        for o in mine.memory.items[:clamp(mine.memory.count,0,ai.PERCEPTION_CAPACITY)] {
            color:=SEEN_COLOR if .Sight in o.senses else HEARD_COLOR
            color.a=clamp(o.confidence,0.1,1)
            at:=o.position+mm.Vec3{0,0.1,0}
            erender.debug_line(lines,eye,at,color)
            erender.debug_circle(lines,at,{0,1,0},0.3,color,8)
        }
    }
}

// A cone of sight on the level of the eyes: its edges with the arc between
// them, or a circle when it sees all around.
@(private)
draw_cone :: proc(lines:^erender.Debug_Lines,eye,forward:mm.Vec3,reach,angle:f32,color:mm.Vec4,edges:bool) {
    if !(reach>0 && reach<1e6) {return}
    if angle>=math.PI {
        erender.debug_circle(lines,eye,{0,1,0},reach,color,PERCEPTION_VIEW_ARC)
        return
    }
    side:=mm.Vec3{-forward.z,0,forward.x}
    at :: proc(eye,forward,side:mm.Vec3,reach,a:f32) -> mm.Vec3 {return eye+(forward*math.cos(a)+side*math.sin(a))*reach}
    half:=angle if angle>0 else 0
    segments:=max(2,int(f32(PERCEPTION_VIEW_ARC)*half/math.PI))
    previous:=at(eye,forward,side,reach,-half)
    if edges {erender.debug_line(lines,eye,previous,color)}
    for i in 1..=segments {
        next:=at(eye,forward,side,reach,-half+2*half*f32(i)/f32(segments))
        erender.debug_line(lines,previous,next,color)
        previous=next
    }
    if edges {erender.debug_line(lines,eye,previous,color)}
}

@(private)
draw_objects :: proc(
    lines:^erender.Debug_Lines,w:core.World_Ref,worlds:^core.Table(core.World_Transform),
) {
    objects:=core.world_table_of(w,behavior.Smart_Object)
    if objects==nil {return}
    states:=core.world_table_of(w,behavior.Smart_State)
    claims:=core.world_storage_read_of(core.world_read(w),behavior.Claims).ptr
    now:core.Time
    if time:=core.world_storage_read_of(core.world_read(w),core.Time).ptr;time!=nil {now=time^}
    for e,row in objects.entities[:core.count(objects)] {
        pose,placed:=core.get(worlds,e)
        if !placed {continue}
        state:behavior.Smart_State
        if states!=nil {state,_=core.get(states,e)}
        for offer,i in objects.values[row].offers {
            if offer.use==behavior.USE_NONE {continue}
            found:=behavior.offer_found(e,i,offer,pose.transform)
            color:=FREE_COLOR
            if !behavior.offer_ready(offer,&state,i,now) {
                color=CLOSED_COLOR
            } else if claims!=nil {
                key:=behavior.smart_key(found)
                if ai.reserve_used_count(&claims.reservations,key,now.tick)>0 {
                    color=OCCUPIED_COLOR
                } else if ai.reserve_count(&claims.reservations,key,now.tick)>0 {
                    color=CLAIMED_COLOR
                }
            }
            at:=mm.Vec3(found.at)
            sine,cosine:=math.sincos(found.yaw)
            erender.debug_circle(lines,at,{0,1,0},0.35,color,PERCEPTION_VIEW_ARC)
            erender.debug_arrow(lines,at,at+{-sine,0,-cosine},color)
            if found.enter!=found.at {erender.debug_line(lines,found.enter,at,color)}
        }
    }
}

@(private)
draw_targets :: proc(
    lines:^erender.Debug_Lines,w:core.World_Ref,worlds:^core.Table(core.World_Transform),
    selected:[]core.Entity,
) {
    agents:=core.world_table_of(w,behavior.Mind_Agent)
    states:=core.world_table_of(w,behavior.Mind_State)
    if agents==nil || states==nil {return}
    show:=agents.entities[:core.count(agents)]
    for e in selected {
        if core.has(agents,e) {show=selected;break}
    }
    lift:=mm.Vec3{0,0.5,0}
    for e in show {
        if !core.has(agents,e) {continue}
        row:=core.row_of(states,e)
        pose,placed:=core.get(worlds,e)
        if !placed || row<0 {continue}
        state:=&states.values[row]
        for step in 0..<2 {
            frame:=&state.state.main if step==0 else &state.state.step
            refs:=&state.main if step==0 else &state.step
            if frame.action==0 || refs.gen!=frame.gen {continue}
            for ref in refs.entities {
                target:=ref.entity
                if target==core.NONE || target==refs.reserved {continue}
                if to,ok:=core.get(worlds,target);ok {
                    erender.debug_arrow(lines,pose.position+lift,to.position+lift,AWARE_COLOR)
                }
            }
            if refs.reserved!=core.NONE {
                if to,ok:=core.get(worlds,refs.reserved);ok {
                    erender.debug_arrow(lines,pose.position+lift,to.position+lift,CLAIMED_COLOR)
                }
            }
        }
    }
}
