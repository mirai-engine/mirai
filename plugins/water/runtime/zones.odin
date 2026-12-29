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
// light of the sun and its caustics on what is under it, the light around of the sky. Its start_distance alone is
// of the eye: that of an eye in the zone. A frame takes the
// render.MEDIA_ZONES nearest the view, whichever way it looks: what of the light is kept over frames would
// start again with each turn of the camera. The renderer leaves those a view cannot meet out of its shading alone
// (render.media_zones_seen). The surface keeps the look of its Fluid.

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
    return {loss,diffuse_share(look),loss*linalg.clamp(look.scatter_color,0,1),max(look.caustics,0),clamp(look.sun_scale,0,4),max(look.ambient_scale,0)}
}

@(private)
zone_media :: proc "contextless" (o:Optics,place:volume.Gpu_Volume) -> render.Media_Zone {
    return {volume=place,loss=o.loss,diffuse_share=o.diffuse_share,scatter=o.scatter,caustics=o.caustics,sun_scale=o.sun_scale,ambient_scale=o.ambient_scale}
}

// Whether some zone of the frame shows caustics, whatever the water around does.
@(private)
zones_caustic :: proc "contextless" (state:^Water_Gpu) -> bool {
    for z in state.zones[:state.zone_count] {if z.caustics>0 {return true}}
    return false
}

// Water.start_distance for an eye at a point of a water of this one: that of the zones over it there, by their
// weight, as what they take of the light.
@(private)
zones_start :: proc "contextless" (state:^Water_Gpu,start:f32,at:[3]f32) -> f32 {
    start:=start
    for z,i in state.zones[:state.zone_count] {
        w:=volume.gpu_volume_weight(z.volume,at)
        start+=(z.volume.kind.y!=0?state.zone_starts[i]:state.zone_starts[i]-start)*w
    }
    return start
}

// The most zones_start gives anywhere. The fog begins there or, nearer, where the water is no longer clear to
// the eye of its view (fog.Medium.start_distance).
@(private)
zones_start_most :: proc "contextless" (state:^Water_Gpu,start:f32) -> f32 {
    start:=start
    for z,i in state.zones[:state.zone_count] {start=z.volume.kind.y!=0?start+state.zone_starts[i]:max(start,state.zone_starts[i])}
    return start
}

// The zones of the frame: the nearest to the eye and, of those as near when there are more than fit, those in
// front of it, in the order they apply where they meet. What of the light was kept over frames is taken again
// where one came, went or changed, and nowhere else.
@(private)
zones_place :: proc(
    state:^Water_Gpu,renderer:^render.Renderer,waters:^core.Table(Water,.Read),fluids:^core.Table(phys.Fluid,.Read),at:volume.Where,
    view:core.View,problems:^core.Problems,time:core.Time,frame:core.Frame_Time,
) {
    Found :: struct {hit:volume.Hit,entity:core.Entity,distance:f32,ahead:bool,zone:render.Media_Zone,bounds:mm.Aabb,start:f32}
    eye,forward:=view.position,mm.quat_forward(view.rotation)
    found:[render.MEDIA_ZONES]Found
    count:=0
    for row in 0..<core.count(waters) {
        e:=core.entity_at(waters,row)
        if core.has(fluids,e) || !core.has(at.volumes,e) {continue}
        v,pose,_,ok:=volume.placed(at,e)
        if v.shape!=.Outline && (!ok || !volume.valid(v,pose)) {continue}
        look:=core.at(waters,row)
        // Some shapes the shaders do not weigh, and the loop of points of an outline has no room among the
        // constants of a view.
        if volume.gpu_volume(v,pose,look.zone).kind.x>=volume.VOLUME_NONE {
            core.report(problems,e,"water.zone","its Water changes no water: a zone of the water fills a Volume of shape Box, Sphere, Capsule, Cylinder or Plane; give its entity one, or add a Fluid to make it a lake")
            continue
        }
        if own,_:=core.get(at.volumes,e);time.playing && own.shape!=.Unbounded {
            if world,posed:=core.get(at.worlds,e);posed {pose=render.drawn_transform(world,frame)}
        }
        entry:=Found{hit=volume.hit_of(row,v,pose,nil,look.zone,1),entity=e,bounds=volume.bounds(v,pose),start=max(look.start_distance,0)}
        entry.zone=zone_media(optics_of(look),volume.gpu_volume(v,pose,look.zone))
        entry.distance=linalg.length(linalg.max(linalg.max(entry.bounds.min-eye,eye-entry.bounds.max),[3]f32{}))
        entry.ahead=linalg.dot(linalg.max((entry.bounds.min-eye)*forward,(entry.bounds.max-eye)*forward),[3]f32{1,1,1})>0
        nearer :: proc "contextless" (a,b:Found) -> bool {
            if a.distance!=b.distance {return a.distance<b.distance}
            return a.ahead!=b.ahead?a.ahead:a.entity<b.entity
        }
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
    before,bounds,had:=state.zones,state.zone_bounds,state.zone_count
    for entry,i in found[:count] {state.zones[i],state.zone_bounds[i],state.zone_starts[i]=entry.zone,entry.bounds,entry.start}
    state.zone_count=count
    relight :: proc(renderer:^render.Renderer,some:[]render.Media_Zone,bounds:[]mm.Aabb,others:[]render.Media_Zone) {
        search: for zone,i in some {
            for other in others {if zone==other {continue search}}
            // A plane and the whole world reach everywhere.
            changed,endless:=bounds[i],max(f32)*0.5
            low,high:=min(changed.min.x,changed.min.y,changed.min.z),max(changed.max.x,changed.max.y,changed.max.z)
            if low< -endless || high>endless {render.frame_medium_changed(renderer)} else {render.frame_medium_changed(renderer,&changed)}
        }
    }
    relight(renderer,before[:had],bounds[:had],state.zones[:count])
    relight(renderer,state.zones[:count],state.zone_bounds[:count],before[:had])
}
