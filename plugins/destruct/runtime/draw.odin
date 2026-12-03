package destruct

import "core:math/linalg"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import mm "mirai:std/math"

// A broken destructible is drawn piece by piece, each where its body is
// between the last two ticks, with the material slots and shadows of the
// destructible. Its Material_Values tint and fade every piece; those of the
// entity of a body that came off (Destructible_Group), the pieces of that body.
// Debris fades out over the last DEBRIS_FADE_SECONDS of its lifetime.
@(step="render",loops="game editor",before="render_sync")
destruct_draw :: proc(
    states:^core.Table(Destructible_State,.Read),meshes:^core.Table(render.Mesh_Renderer,.Read),slots:^core.Table(render.Material_Slots,.Read),
    tints:^core.Table(render.Material_Values,.Read),hidden:^core.Table(render.Hidden,.Read),
    cache:^Destruct_Cache,assets:^host.Assets,extras:^host.Frame_Extras,frame:core.Frame_Time,
) {
    if cache==nil || assets==nil {return}
    alpha:=clamp(frame.alpha,0,1)
    for row in 0..<core.count(states) {
        if !core.at(states,row).broken {continue}
        e:=core.entity_at(states,row)
        entry:=entry_find(cache,e)
        if entry==nil || core.has(hidden,e) {continue}
        static,_:=core.get(meshes,e)
        values,tinted:=core.get(tints,e)
        if !tinted {values=render.MATERIAL_VALUES_DEFAULT}
        given,_:=core.get(slots,e)
        // The last slot of the pieces is the interior: what the entity gives its own slots does not reach it.
        if entry.slots>0 {given.materials[entry.slots-1]={}}
        for b in entry.bodies {
            if b.posed==max(u64) || b.entity!=e && b.entity!=core.NONE && core.has(hidden,b.entity) {continue}
            shown:=values
            if b.entity!=e && b.entity!=core.NONE {
                if own,has:=core.get(tints,b.entity);has {shown=own}
            }
            shown.color.a*=linalg.lerp(b.fade[0],b.fade[1],alpha)
            if !(shown.color.a>0) {continue}
            pose:=mm.Transform{
                position=linalg.lerp(b.previous.p,b.current.p,alpha),
                rotation=mm.quat_nlerp(b.previous.q,b.current.q,alpha),
                scale={1,1,1},
            }
            placed:=mm.transform_matrix(pose)
            for at in entry.drawn[b.first:][:b.count] {
                if at<0 {continue}
                mesh:=entry.visuals[at].mesh
                if mesh=={} {continue}
                instance,ok:=render.mesh_instance(assets,{mesh=mesh,shadows=static.shadows},placed,shown,nil,given)
                if !ok {continue}
                instance.object_id=u64(b.entity!=core.NONE?b.entity:e)
                host.extras_instance_add(extras,instance)
            }
        }
    }
}
