package portals

import "core:math"
import "core:math/linalg"
import "core:mem"
import "mirai:core"
import cam "mirai:engine/camera"
import inp "mirai:engine/input"
import erender "mirai:engine/render"
import scene "mirai:engine/scene"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"

// The portals in the renderer. Every stage of every view gets the gates of
// the scene and the lights behind them in the constants of the view, which
// the hooks of portals_hooks.slang read. Each view also gets, in its Mask
// stage, a nested view for each portal it sees: the scene from the camera of
// the view carried through the portal, drawn in the pixels of its opening.
// Just behind the face of a mirror there is a thin body that reflects: the
// views that have no nested view left for it, and what is seen in a nested
// view or along the second stretch of a ray, see the mirror through it.

// How far behind the face of a mirror its body is, so that the mask of the face covers it, and how thick.
BODY_BEHIND :: 0.002
BODY_DEPTH :: 0.01
// How tall, in pixels of a view, an opening has to be for the frame to pay for the nested views.
NESTED_PIXELS :: 16

// Two portals in one room each bring its lights: twice the lights that reach them.
PORTAL_LIGHT_CAPACITY :: 16

// portals_frame.slang
@(private)
Gpu_Gate :: struct {
    to_local:[3][4]f32,
    through:[3][4]f32,
    shape:[4]f32,
}
@(private)
Gpu_Light :: struct {
    position_range,color_intensity,direction_cone,size,axis,extra:[4]f32,
}
@(private)
Gpu_Portals :: struct {
    count,light_count:u32,
    pad:[2]u32,
    gates:[PORTAL_CAPACITY]Gpu_Gate,
    lights:[PORTAL_LIGHT_CAPACITY]Gpu_Light,
}
#assert(size_of(Gpu_Portals)==16+PORTAL_CAPACITY*112+PORTAL_LIGHT_CAPACITY*96)

@(private)
Gate :: struct {
    entity:core.Entity,
    entrance,exit:mm.Transform, // as drawn; the entrance scaled to its opening
    through,previous:mm.Mat4, // carries what is in front of the portal to behind its exit, in this frame and in the last
    plane,exit_plane:[4]f32,   // of the opening and of that of the exit, facing their fronts
    corners:[4][3]f32,
    layers:u32,
    mirror:bool,
}

@(storage,life="host")
Portals_Gpu :: struct {
    pipeline:erender.Pipeline, // of the masks, of this frame
    gates:[PORTAL_CAPACITY]Gate, // of this frame, as the gates of constants
    count:int,
    constants:Gpu_Portals,      // without the places of the gates, which each view gives them (constants_relative)
    last:[PORTAL_CAPACITY]Gate, // of the last frame
    last_count:int,
    nested:bool, // some view of this frame looks into a gate large enough in it: the views draw what is through them
}

// A light behind a gate, kept among the strongest PORTAL_LIGHT_CAPACITY.
@(private)
light_keep :: proc(state:^Portals_Gpu,weights:^[PORTAL_LIGHT_CAPACITY]f32,weight:f32,light:Gpu_Light) {
    count:=int(state.constants.light_count)
    at:=count
    for at>0 && weights[at-1]<weight {at-=1}
    if at>=PORTAL_LIGHT_CAPACITY {return}
    count=min(count+1,PORTAL_LIGHT_CAPACITY)
    for i:=count-1;i>at;i-=1 {
        weights[i]=weights[i-1]
        state.constants.lights[i]=state.constants.lights[i-1]
    }
    weights[at]=weight
    state.constants.lights[at]=light
    state.constants.light_count=u32(count)
}

// What carries the front of a gate to behind its exit: a rigid turn, or the reflection of a mirror.
@(private)
gate_through :: proc "contextless" (entrance,exit:mm.Transform,mirror:bool) -> mm.Mat4 {
    if !mirror {return mm.transform_matrix(through_of(entrance,exit))}
    normal:=mm.quat_rotate(entrance.rotation,[3]f32{0,0,1})
    return reflection({normal.x,normal.y,normal.z,-linalg.dot(normal,entrance.position)})
}

// The gate of a portal as it is drawn in the frame. False for one that leads
// nowhere, is hidden or has no size.
@(private)
gate_make :: proc(
    e:core.Entity,portal:Portal,worlds:^core.Table(core.World_Transform,.Read),sections:^core.Table(scene.Scene_Reference,.Read),
    hidden:^core.Table(erender.Hidden,.Read),parents:^core.Table(core.Parent,.Read),frame:core.Frame_Time,
) -> (gate:Gate,ok:bool) {
    world:=core.get(worlds,e) or_return
    exit_world:=world
    if !portal.mirror {exit_world=portal_exit(portal,worlds,sections) or_return}
    if erender.is_hidden(hidden,parents,e) {return}
    entrance,exit:=erender.drawn_transform(world,frame),erender.drawn_transform(exit_world,frame)
    size:=[2]f32{abs(entrance.scale.x),abs(entrance.scale.y)}
    entrance.scale={size.x,size.y,1}
    _=mm.transform_inverse_matrix(entrance) or_return
    if size.x<1e-5 || size.y<1e-5 {return}
    normal,exit_normal:=mm.quat_rotate(entrance.rotation,[3]f32{0,0,1}),mm.quat_rotate(exit.rotation,[3]f32{0,0,1})
    gate={
        entity=e,entrance=entrance,exit=exit,through=gate_through(entrance,exit,portal.mirror),layers=portal.layers,mirror=portal.mirror,
        plane={normal.x,normal.y,normal.z,-linalg.dot(normal,entrance.position)},
        exit_plane={exit_normal.x,exit_normal.y,exit_normal.z,-linalg.dot(exit_normal,exit.position)},
    }
    gate.previous=gate.through
    for &corner,i in gate.corners {
        corner=entrance.position+mm.quat_rotate(entrance.rotation,[3]f32{(i&1!=0?0.5:-0.5)*size.x,(i&2!=0?0.5:-0.5)*size.y,0})
    }
    return gate,true
}

// What a view of the frame sees of the portals: where from, its frustum relative to there, and the pixels a metre
// across covers a metre away, or at any distance in an orthographic one.
@(private)
Gate_View :: struct {eye:[3]f32,ortho:bool,frustum:mm.Frustum,pixels:f32}

@(private)
gate_view :: proc "contextless" (view:core.View) -> (v:Gate_View) {
    v.eye,v.ortho=view.position,view.projection==.Orthographic
    aspect:=view.size.x/view.size.y if view.size.x>0 && view.size.y>0 else 1
    near:=view.near if view.near>0 else 0.1
    lens:mm.Mat4
    switch view.projection {
    case .Perspective:  lens=mm.perspective_infinite(view.fov if view.fov>0 else 60*mm.RAD_PER_DEG,aspect,near)
    case .Orthographic: lens=mm.orthographic(view.height*aspect,view.height,near,view.far if view.far>near else 1e5)
    case .Custom:       lens=view.custom
    }
    // An off-center frustum: the middle of the projection moves by the shift, in halves of the view.
    if view.projection!=.Custom {for column in 0..<4 {for axis in 0..<2 {lens[axis,column]+=view.shift[axis]*lens[3,column]}}}
    v.frustum=mm.frustum_from_matrix(lens*mm.view_matrix({},view.rotation))
    v.pixels=view.size.y>0?0.5*abs(lens[1,1])*view.size.y:max(f32)
    return
}

// The view of a camera that draws into a texture, as gate_view reads it.
@(private)
texture_view :: proc "contextless" (camera:erender.Pass_Camera,rect:[4]i32) -> core.View {
    return {
        position=camera.position,rotation=mm.quat_look(camera.forward,camera.up),fov=camera.fov_y*mm.RAD_PER_DEG,near=camera.near,far=camera.far,
        size={f32(rect.z),f32(rect.w)},projection=core.View_Projection(camera.projection),height=camera.height,shift=camera.shift,custom=camera.custom,
    }
}

// Whether a view looks into a gate: its front is toward the eye and its opening in the frustum.
@(private)
gate_seen :: proc "contextless" (gate:Gate,view:Gate_View) -> bool {
    from:=gate.entrance.position-view.eye
    return (view.ortho || linalg.dot(gate.plane.xyz,from)<=0) && mm.frustum_overlaps_sphere(view.frustum,{from,0.5*linalg.length(gate.entrance.scale.xy)})
}

// Whether a view looks into a gate that may cover NESTED_PIXELS in it, however it is turned.
@(private)
gate_nested :: proc "contextless" (gate:Gate,view:Gate_View) -> bool {
    if !gate_seen(gate,view) {return false}
    away:=view.ortho?1:math.sqrt(opening_distance2(gate.entrance,view.eye))
    return linalg.length(gate.entrance.scale.xy)*view.pixels>=NESTED_PIXELS*away
}

// How a gate ranks among those of the frame: one a view looks into, its front
// toward the eye and its opening in the frustum, before those no view sees,
// which still carry rays and lights; then the nearest to an eye.
@(private)
gate_rank :: proc "contextless" (gate:Gate,views:[]Gate_View) -> (rank:Ranked) {
    rank={distance2=max(f32),behind=true}
    for view in views {
        seen:=gate_seen(gate,view)
        distance2:=opening_distance2(gate.entrance,view.eye)
        if rank.behind==!seen {rank.distance2=min(rank.distance2,distance2)} else if seen {rank.distance2,rank.behind=distance2,false}
    }
    return
}

// The portals a frame draws, those its views look into first.
@(private)
gates_ranked :: proc(
    portals:^core.Table(Portal,.Read),worlds:^core.Table(core.World_Transform,.Read),sections:^core.Table(scene.Scene_Reference,.Read),
    hidden:^core.Table(erender.Hidden,.Read),parents:^core.Table(core.Parent,.Read),frame:core.Frame_Time,views:[]Gate_View,
) -> (ranking:Ranking) {
    for row in 0..<core.count(portals) {
        gate:=gate_make(core.entity_at(portals,row),core.at(portals,row),worlds,sections,hidden,parents,frame) or_continue
        ranked:=gate_rank(gate,views)
        ranked.row=row
        ranking_add(&ranking,ranked)
    }
    return
}

// The slot of each gate, which it keeps from the last frame while it fits among
// theirs; the others take the first ones free.
@(private)
gate_slots :: proc "contextless" (entities:[]core.Entity,last:[]Gate) -> (slots:[PORTAL_CAPACITY]int) {
    taken:[PORTAL_CAPACITY]bool
    slots=-1
    for e,i in entities {
        for gate,at in last[:min(len(last),len(entities))] {
            if gate.entity==e {slots[i],taken[at]=at,true}
        }
    }
    free:=0
    for i in 0..<len(entities) {
        if slots[i]>=0 {continue}
        for taken[free] {free+=1}
        slots[i],taken[free]=free,true
    }
    return
}

// The body of a mirror.
@(private)
mirror_body :: proc(gate:Gate,ellipse:bool,material:u32,layers:^core.Table(erender.Layers,.Read),highlights:^core.Table(erender.Highlight,.Read),outlines:^core.Table(erender.Outline,.Read),parents:^core.Table(core.Parent,.Read),assets:^host.Assets,extras:^host.Frame_Extras) {
    at,size:=gate.entrance,gate.entrance.scale.xy
    // The cylinder stands along its Y: lying down, its caps are the ellipse.
    behind:=at.position-gate.plane.xyz*(BODY_BEHIND+0.5*BODY_DEPTH)
    body:=mm.Transform{behind,at.rotation,{size.x,size.y,BODY_DEPTH}}
    if ellipse {body={behind,at.rotation*mm.quat_axis_angle({1,0,0},0.5*math.PI),{size.x,BODY_DEPTH,size.y}}}
    instance,usable:=erender.mesh_instance(assets,{shape=ellipse?.Cylinder:.Cube},mm.transform_matrix(body))
    if !usable {return}
    instance.material=erender.Material_Handle(material)
    instance.object_id,instance.copy_owner=u64(gate.entity),base.name_hash("mirror")
    instance.highlight=erender.instance_outline(highlights,outlines,parents,gate.entity)
    if in_layers,exists:=core.get(layers,gate.entity);exists {instance.layers=in_layers.mask}
    erender.instance_add(extras,instance)
}

// The portals of the world into the frame: the gates of those that rank first
// for its views, the lights behind each one but the mirrors, the body of every
// mirror, and the pass that gives every view its gates and, while some view looks into one, its nested views.
@(step="render",loops="game editor",after="render_sync camera_local_views")
portals_render :: proc(
    state:^Portals_Gpu,portals:^core.Table(Portal,.Read),worlds:^core.Table(core.World_Transform,.Read),sections:^core.Table(scene.Scene_Reference,.Read),
    points:^core.Table(erender.Point_Light,.Read),spots:^core.Table(erender.Spot_Light,.Read),rects:^core.Table(erender.Rect_Light,.Read),
    layers:^core.Table(erender.Layers,.Read),highlights:^core.Table(erender.Highlight,.Read),outlines:^core.Table(erender.Outline,.Read),
    hidden:^core.Table(erender.Hidden,.Read),parents:^core.Table(core.Parent,.Read),assets:^host.Assets,renderer:^erender.Renderer,extras:^host.Frame_Extras,frame:core.Frame_Time,
    view:core.View,locals:core.Ref(cam.Local_Views),seats:core.Ref(inp.Seats),app:^host.App,
) {
    state.last=state.gates
    state.last_count=state.count
    state.count=0
    if renderer==nil || assets==nil || core.count(portals)==0 {return}
    // 0 while the shaders in use have no portals: the bodies of the mirrors reflect by themselves.
    state.pipeline=erender.stage_pipeline(renderer,{stage=.Mask,shader="portal_mask",name="portal masks"})
    state.constants={}
    surface:=host.assets_material_values(assets,0)
    surface.base_color,surface.metallic,surface.roughness={1,1,1},1,0
    material,has_material:=host.assets_material_derive(assets,surface)
    // With several players at this machine, the frame is their views.
    views:[inp.LOCAL_CAPACITY]Gate_View
    view_count:=1
    shown:=view
    if app!=nil {shown.shift+=app.scene_shift}
    views[0]=gate_view(shown)
    if locals.ptr!=nil && seats.ptr!=nil && seats.local_count>1 {
        view_count=min(seats.local_count,len(views))
        for &own,i in locals.items[:view_count] {views[i]=gate_view(own)}
    }
    for row in 0..<core.count(portals) {
        portal:=core.at(portals,row)
        if !portal.mirror || !has_material {continue}
        gate:=gate_make(core.entity_at(portals,row),portal,worlds,sections,hidden,parents,frame) or_continue
        mirror_body(gate,portal.ellipse,material,layers,highlights,outlines,parents,assets,extras)
    }
    ranking:Ranking
    if state.pipeline!=0 {ranking=gates_ranked(portals,worlds,sections,hidden,parents,frame,views[:view_count])}
    entities:[PORTAL_CAPACITY]core.Entity
    for ranked,i in ranking.items[:ranking.count] {entities[i]=core.entity_at(portals,ranked.row)}
    slots:=gate_slots(entities[:ranking.count],state.last[:state.last_count])
    exits,throughs:[PORTAL_CAPACITY]mm.Transform
    sizes:[PORTAL_CAPACITY][2]f32
    for ranked,i in ranking.items[:ranking.count] {
        portal:=core.at(portals,ranked.row)
        gate,_:=gate_make(entities[i],portal,worlds,sections,hidden,parents,frame)
        for last in state.last[:state.last_count] {if last.entity==gate.entity {gate.previous=last.through}}
        slot:=slots[i]
        state.gates[slot]=gate
        state.constants.gates[slot]={shape={portal.ellipse?1:0,0,0,0}}
        exits[slot],throughs[slot],sizes[slot]=gate.exit,through_of(gate.entrance,gate.exit),gate.entrance.scale.xy
    }
    state.count=ranking.count
    host.assets_commit(assets)
    state.constants.count=u32(state.count)
    if state.count==0 {return}

    // The lights in front of the exit of each portal, near enough to reach its opening, as they are seen from in front of the portal.
    // The shadows of the graphics: with them off, the lights behind a gate cast none either.
    sun_shadows,local_shadows:=renderer.settings.sun_shadows,renderer.settings.local_shadows
    gates:=Gate_Lights{state=state,exits=exits[:state.count],throughs=throughs[:state.count],sizes=sizes[:state.count],shadows=local_shadows}
    if sun:=erender.sunlight(renderer);sun.enabled && sun.illuminance>0 {
        sun_radius:=erender.sun_radius(renderer)
        to_sun:=sun.direction
        power:=sun.illuminance*luma(sun.color)
        for gate in 0..<state.count {
            facing:=linalg.dot(mm.quat_rotate(exits[gate].rotation,[3]f32{0,0,1}),to_sun)
            if facing<=0.02 || state.gates[gate].mirror {continue}
            seen:=mm.quat_rotate(conj(throughs[gate].rotation),to_sun)
            light_keep(state,&gates.weights,power*facing*1e3,{position_range={seen.x,seen.y,seen.z,0},color_intensity={sun.color.r,sun.color.g,sun.color.b,sun.illuminance},direction_cone={0,0,0,erender.LIGHT_POINT},axis={0,0,0,erender.light_shares(sun.indirect,sun.scattering)},extra={sun_radius,f32(gate),!sun.shadowless && sun_shadows?0:1,0}})
        }
    }
    for row in 0..<core.count(points) {
        e:=core.entity_at(points,row)
        point:=core.at(points,row)
        if world,placed:=core.get(worlds,e);placed && !erender.is_hidden(hidden,parents,e) {
            gate_lights_add(&gates,erender.point_desc(world,point),.Point)
        }
    }
    for row in 0..<core.count(spots) {
        e:=core.entity_at(spots,row)
        spot:=core.at(spots,row)
        if world,placed:=core.get(worlds,e);placed && !erender.is_hidden(hidden,parents,e) {
            gate_lights_add(&gates,erender.spot_desc(world,spot,assets),.Spot)
        }
    }
    for row in 0..<core.count(rects) {
        e:=core.entity_at(rects,row)
        if world,placed:=core.get(worlds,e);placed && !erender.is_hidden(hidden,parents,e) {
            gate_lights_add(&gates,erender.rect_desc(world,core.at(rects,row),assets),.Rect)
        }
    }
    portals_node(state,renderer,extras,views[:view_count])
}

// The pass of the portals of the frame. It asks for nested views, which cost every view of the frame, only while
// one of those views or of those drawn into a texture looks into a gate large enough in it.
@(private)
portals_node :: proc(state:^Portals_Gpu,renderer:^erender.Renderer,extras:^host.Frame_Extras,views:[]Gate_View) {
    state.nested=false
    for gate in state.gates[:state.count] {
        for view in views {state.nested||=gate_nested(gate,view)}
        for &drawn in extras.texture_views[:extras.texture_view_count] {state.nested||=gate_nested(gate,gate_view(texture_view(drawn.camera,drawn.rect)))}
    }
    uses:=[1]erender.Render_Use{{resource=.Nested_Views,access=.Write}}
    erender.frame_node(renderer,{stage=.Mask,name="portals",uses=state.nested?uses[:]:nil,record=portals_record,user=state})
}

// The constants of the portals for a view whose places are relative to
// origin, as its shaders are: each gate from where its ends are, and the
// lights behind them, but the sun, which is a direction.
@(private)
constants_relative :: proc "contextless" (state:^Portals_Gpu,origin:[3]f32) -> (c:Gpu_Portals) {
    c=state.constants
    for &gate,i in state.gates[:state.count] {
        entrance,exit:=gate.entrance,gate.exit
        entrance.position=erender.origin_point(entrance.position,origin)
        exit.position=erender.origin_point(exit.position,origin)
        to_local,_:=mm.transform_inverse_matrix(entrance)
        c.gates[i].to_local=mm.mat4_rows(to_local)
        c.gates[i].through=mm.mat4_rows(gate_through(entrance,exit,gate.mirror))
    }
    for &light in c.lights[:c.light_count] {
        if light.position_range.w>0 {light.position_range.xyz=erender.origin_point(light.position_range.xyz,origin)}
    }
    return
}

@(private)
portals_record :: proc(pass:^erender.Pass,user:rawptr) {
    state:=cast(^Portals_Gpu)user
    data:=erender.pass_extension_data(pass,"portals")
    if len(data)<size_of(Gpu_Portals) || state.pipeline==0 {return}
    constants:=constants_relative(state,pass.origin)
    mem.copy(raw_data(data),&constants,size_of(Gpu_Portals))
    if !state.nested {return}
    of :: proc(gate:^Gate,origin:[3]f32) -> (plane:[4]f32,corners:[4][3]f32,view:erender.Nested_View) {
        // The plane of the opening, relative to the origin as the eye is.
        plane=erender.origin_plane_through(gate.plane,gate.entrance.position,origin)
        return plane,gate.corners,{to_world=gate.through,previous=gate.previous,clip_plane=gate.exit_plane,layers=gate.layers,opening=gate.plane}
    }
    faces:[erender.NESTED_VIEW_CAPACITY]erender.Nested_Face
    drawn:=erender.pass_nested_faces(pass,state.gates[:state.count],of,&faces)
    if len(drawn)==0 {return}
    if !erender.pass_mask_begin(pass,"portal masks") {return}
    erender.pass_pipeline(pass,state.pipeline)
    for item in drawn {
        Params :: struct {gate,index,pad0,pad1:u32}
        params:=Params{gate=u32(item.item),index=item.index}
        erender.pass_scissor(pass,item.rect)
        if erender.pass_params(pass,&params,size_of(Params)) {erender.pass_draw(pass,3)}
    }
    erender.pass_scissor(pass,{})
    erender.pass_end(pass)
}

@(private)
luma :: proc "contextless" (color:[3]f32) -> f32 {return 0.2126*color.r+0.7152*color.g+0.0722*color.b}

// The gates of this frame, and the weights of the lights kept behind them.
@(private)
Gate_Lights :: struct {
    state:^Portals_Gpu,
    exits,throughs:[]mm.Transform,
    sizes:[][2]f32,
    weights:[PORTAL_LIGHT_CAPACITY]f32,
    shadows:bool, // the local lights of the frame cast shadows
}

@(private)
Gate_Light_Kind :: enum u8 {Point,Spot,Rect}

// A light of the world behind every gate whose opening it reaches.
@(private)
gate_lights_add :: proc(g:^Gate_Lights,light:erender.Light_Desc,kind:Gate_Light_Kind) {
    if light.intensity<=0 {return}
    power:=light.intensity*luma(light.color)
    if kind==.Rect {power*=light.size.x*light.size.y}
    for gate in 0..<len(g.exits) {
        // A mirror brings no lights: what it would cast of them is a caustic, which no glossy surface casts either.
        if g.state.gates[gate].mirror {continue}
        exit,through:=g.exits[gate],g.throughs[gate]
        local:=mm.quat_rotate(conj(exit.rotation),light.position-exit.position)
        if local.z<=0.01 {continue}
        nearest:=[3]f32{clamp(local.x,-0.5*g.sizes[gate].x,0.5*g.sizes[gate].x),clamp(local.y,-0.5*g.sizes[gate].y,0.5*g.sizes[gate].y),0}
        distance:=linalg.length(local-nearest)
        if distance>=light.range {continue}
        // A rectangle lights one side: at least one corner of the opening has to be on it.
        if kind==.Rect {
            local_dir:=mm.quat_rotate(conj(exit.rotation),light.direction)
            far_corner:=[3]f32{local_dir.x>=0?0.5*g.sizes[gate].x:-0.5*g.sizes[gate].x,local_dir.y>=0?0.5*g.sizes[gate].y:-0.5*g.sizes[gate].y,0}
            if linalg.dot(light.direction,exit.position+mm.quat_rotate(exit.rotation,far_corner)-light.position)<=0 {continue}
        }
        back:=conj(through.rotation)
        seen:=mm.quat_rotate(back,light.position-through.position)
        direction,axis:=mm.quat_rotate(back,light.direction),mm.quat_rotate(back,light.axis)
        cone:=[4]f32{0,0,0,erender.LIGHT_POINT}
        size:=[4]f32{light.radius,0.5*light.length,0,0}
        extra:=[4]f32{light.radius+0.5*light.length,f32(gate),light.shadowless || !g.shadows?1:0,0}
        switch kind {
        case .Point:
        case .Spot:
            cone={direction.x,direction.y,direction.z,math.cos(light.cone)}
            // The right of the texture it projects, turned as its direction is, and where it shines whole.
            right:[3]f32
            if light.texture!=0 {
                right=linalg.normalize(mm.quat_rotate(back,light.texture_axis))
                size.w=transmute(f32)erender.light_image(light.texture,0)
            }
            size.z=transmute(f32)erender.light_spot_bits(right,light.inner)
        case .Rect:
            cone={direction.x,direction.y,direction.z,erender.LIGHT_RECT}
            size={0,0.5*light.size.x,0.5*light.size.y,transmute(f32)erender.light_image(light.texture,light.material)}
            extra.x=0.5*linalg.length(light.size)
        }
        light_keep(g.state,&g.weights,power/(1+distance*distance),{position_range={seen.x,seen.y,seen.z,light.range},color_intensity={light.color.r,light.color.g,light.color.b,light.intensity},direction_cone=cone,size=size,axis={axis.x,axis.y,axis.z,erender.light_shares(light.indirect,light.scattering)},extra=extra})
    }
}
