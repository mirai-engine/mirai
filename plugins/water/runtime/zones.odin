package water

import "core:math/linalg"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:engine/volume"
import mm "mirai:std/math"
import phys "plugins:physics/runtime"

// Where the water of the world looks another way: a Water on an entity with a
// Volume and no Fluid. Each point of the water in it takes and scatters light
// as the zone says, by its weight there (render.Media_Zone), wherever the eye
// is: what lies behind it through the surface or from inside, the shafts, the
// light of the sun and its caustics on what is under it, the light around of the sky. A frame takes the
// render.MEDIA_ZONES nearest the view. The surface keeps the look of its Fluid.

// What a water does with light at a point.
@(private)
Optics :: struct {
    loss:[3]f32,       // 1/m it takes of each colour
    diffuse_share:f32, // of loss, what diffuse light coming down takes
    scatter:[3]f32,    // 1/m of each colour it scatters
    caustics,sun_scale,ambient_scale:f32,
}

@(private)
optics_of :: proc "contextless" (look:Water) -> Optics {
    loss:=absorption(look)
    return {loss,diffuse_share(look),loss*linalg.clamp(look.scatter_color,0,1),max(look.caustics,0),clamp(look.sun_scale,0,4),clamp(look.ambient_scale,0,4)}
}

@(private)
zone_media :: proc "contextless" (o:Optics,place:volume.Gpu_Volume) -> render.Media_Zone {
    return {volume=place,loss=o.loss,diffuse_share=o.diffuse_share,scatter=o.scatter,caustics=o.caustics,sun_scale=o.sun_scale,ambient_scale=o.ambient_scale}
}

// A water at a point of the world with the zones over it: the twin of media_zoned (sun_through.slang).
@(private)
optics_zoned :: proc "contextless" (own:Optics,zones:[]render.Media_Zone,point:[3]f32) -> Optics {
    o:=own
    for z in zones {
        w:=volume.gpu_volume_weight(z.volume,point)
        if !(w>0) {continue}
        if z.volume.kind.y!=0 {
            o.loss+=z.loss*w
            o.scatter+=z.scatter*w
            o.caustics+=z.caustics*w
            o.sun_scale*=1+(z.sun_scale-1)*w
            o.ambient_scale*=1+(z.ambient_scale-1)*w
        } else {
            o.loss+=(z.loss-o.loss)*w
            o.diffuse_share+=(z.diffuse_share-o.diffuse_share)*w
            o.scatter+=(z.scatter-o.scatter)*w
            o.caustics+=(z.caustics-o.caustics)*w
            o.sun_scale+=(z.sun_scale-o.sun_scale)*w
            o.ambient_scale+=(z.ambient_scale-o.ambient_scale)*w
        }
    }
    return o
}

// Whether some zone of the frame shows caustics, whatever the water around does.
@(private)
zones_caustic :: proc "contextless" (state:^Water_Gpu) -> bool {
    for z in state.zones[:state.zone_count] {if z.caustics>0 {return true}}
    return false
}

// The zones of the frame: the nearest to the view, in the order they apply where they meet. What the light
// kept over frames of where one changed is taken again.
@(private)
zones_place :: proc(
    state:^Water_Gpu,renderer:^render.Renderer,waters:^core.Table(Water,.Read),fluids:^core.Table(phys.Fluid,.Read),at:volume.Where,
    eye:[3]f32,problems:^core.Problems,time:core.Time,frame:core.Frame_Time,
) {
    Found :: struct {hit:volume.Hit,entity:core.Entity,distance:f32,zone:render.Media_Zone,bounds:mm.Aabb}
    found:[render.MEDIA_ZONES]Found
    count:=0
    for row in 0..<core.count(waters) {
        e:=core.entity_at(waters,row)
        if core.has(fluids,e) || !core.has(at.volumes,e) {continue}
        v,pose,_,ok:=volume.placed(at,e)
        if v.shape!=.Outline && (!ok || !volume.valid(v,pose)) {continue}
        // Its loop of points has no room among the constants of a view.
        if v.shape==.Outline {
            core.report(problems,e,"water.zone","its Water changes no water: a zone of the water fills a Volume of shape Box, Sphere, Capsule, Cylinder or Plane; give its entity one, or add a Fluid to make it a lake")
            continue
        }
        if own,_:=core.get(at.volumes,e);time.playing && own.shape!=.Unbounded {
            if world,posed:=core.get(at.worlds,e);posed {pose=render.drawn_transform(world,frame)}
        }
        look:=core.at(waters,row)
        o:=optics_of(look)
        entry:=Found{hit=volume.hit_of(row,v,pose,nil,look.zone,1),entity=e,bounds=volume.bounds(v,pose)}
        entry.zone=zone_media(o,volume.gpu_volume(v,pose,look.zone))
        entry.distance=linalg.length(linalg.max(linalg.max(entry.bounds.min-eye,eye-entry.bounds.max),[3]f32{}))
        nearer :: proc "contextless" (a,b:Found) -> bool {return a.distance<b.distance || a.distance==b.distance && a.entity<b.entity}
        i:=count
        if count<len(found) {count+=1} else if !nearer(entry,found[len(found)-1]) {continue} else {i-=1}
        for i>0 && nearer(entry,found[i-1]) {
            found[i]=found[i-1]
            i-=1
        }
        found[i]=entry
    }
    under :: proc "contextless" (a,b:Found) -> bool {
        return volume.hit_below(a.hit,b.hit) || !volume.hit_below(b.hit,a.hit) && a.entity<b.entity
    }
    for i in 1..<count {
        entry:=found[i]
        j:=i
        for j>0 && under(entry,found[j-1]) {
            found[j]=found[j-1]
            j-=1
        }
        found[j]=entry
    }
    for i in 0..<max(count,state.zone_count) {
        before:=i<state.zone_count?state.zones[i]:render.Media_Zone{}
        after:=i<count?found[i].zone:render.Media_Zone{}
        if before==after {continue}
        changed:=mm.AABB_EMPTY
        if i<state.zone_count {changed=mm.aabb_merge(changed,state.zone_bounds[i])}
        if i<count {changed=mm.aabb_merge(changed,found[i].bounds)}
        // A plane and the whole world reach everywhere.
        endless:=max(f32)*0.5
        if changed.min.x< -endless || changed.min.y< -endless || changed.min.z< -endless || changed.max.x>endless || changed.max.y>endless || changed.max.z>endless {
            render.frame_medium_changed(renderer)
        } else {render.frame_medium_changed(renderer,&changed)}
    }
    for entry,i in found[:count] {state.zones[i],state.zone_bounds[i]=entry.zone,entry.bounds}
    state.zone_count=count
}
