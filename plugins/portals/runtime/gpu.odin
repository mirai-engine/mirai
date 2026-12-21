package portals

import "core:math"
import "core:math/linalg"
import "core:mem"
import "mirai:core"
import erender "mirai:engine/render"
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

// The portals of the world into the frame: its gates, the lights behind each
// one but the mirrors, the body of each mirror, and the pass that gives every
// view its nested views.
@(step="render",loops="game editor",after="render_sync")
portals_render :: proc(
    state:^Portals_Gpu,portals:^core.Table(Portal,.Read),worlds:^core.Table(core.World_Transform,.Read),
    points:^core.Table(erender.Point_Light,.Read),spots:^core.Table(erender.Spot_Light,.Read),rects:^core.Table(erender.Rect_Light,.Read),
    layers:^core.Table(erender.Layers,.Read),highlights:^core.Table(erender.Highlight,.Read),outlines:^core.Table(erender.Outline,.Read),
    hidden:^core.Table(erender.Hidden,.Read),parents:^core.Table(core.Parent,.Read),assets:^host.Assets,renderer:^erender.Renderer,extras:^host.Frame_Extras,frame:core.Frame_Time,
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
    exits,throughs:[PORTAL_CAPACITY]mm.Transform
    sizes:[PORTAL_CAPACITY][2]f32
    for row in 0..<core.count(portals) {
        if state.count>=PORTAL_CAPACITY {break}
        e:=core.entity_at(portals,row)
        portal:=core.at(portals,row)
        mirror:=portal.mirror
        world,placed:=core.get(worlds,e)
        exit_world,has_exit:=core.get(worlds,mirror?e:portal.exit)
        if !placed || !has_exit || erender.is_hidden(hidden,parents,e) {continue}
        entrance,exit:=erender.drawn_transform(world,frame),erender.drawn_transform(exit_world,frame)
        size:=[2]f32{abs(entrance.scale.x),abs(entrance.scale.y)}
        _,invertible:=mm.transform_inverse_matrix({entrance.position,entrance.rotation,{size.x,size.y,1}})
        if size.x<1e-5 || size.y<1e-5 || !invertible {continue}
        normal:=mm.quat_rotate(entrance.rotation,[3]f32{0,0,1})
        if mirror && has_material {
            // The cylinder stands along its Y: lying down, its caps are the ellipse.
            behind:=entrance.position-normal*(BODY_BEHIND+0.5*BODY_DEPTH)
            body:=mm.Transform{behind,entrance.rotation,{size.x,size.y,BODY_DEPTH}}
            if portal.ellipse {body={behind,entrance.rotation*mm.quat_axis_angle({1,0,0},0.5*math.PI),{size.x,BODY_DEPTH,size.y}}}
            if instance,usable:=erender.mesh_instance(assets,{shape=portal.ellipse?.Cylinder:.Cube},mm.transform_matrix(body));usable {
                instance.material=erender.Material_Handle(material)
                instance.object_id,instance.copy_owner=u64(e),base.name_hash("mirror")
                instance.highlight=erender.instance_outline(highlights,outlines,parents,e)
                if in_layers,exists:=core.get(layers,e);exists {instance.layers=in_layers.mask}
                erender.instance_add(extras,instance)
            }
        }
        if state.pipeline==0 {continue}
        exit_normal:=mm.quat_rotate(exit.rotation,[3]f32{0,0,1})
        gate:=&state.gates[state.count]
        gate^={
            entity=e,entrance={entrance.position,entrance.rotation,{size.x,size.y,1}},exit=exit,through=gate_through(entrance,exit,mirror),layers=portal.layers,mirror=mirror,
            plane={normal.x,normal.y,normal.z,-linalg.dot(normal,entrance.position)},
            exit_plane={exit_normal.x,exit_normal.y,exit_normal.z,-linalg.dot(exit_normal,exit.position)},
        }
        gate.previous=gate.through
        for last in state.last[:state.last_count] {if last.entity==e {gate.previous=last.through}}
        for &corner,i in gate.corners {
            corner=entrance.position+mm.quat_rotate(entrance.rotation,[3]f32{(i&1!=0?0.5:-0.5)*size.x,(i&2!=0?0.5:-0.5)*size.y,0})
        }
        state.constants.gates[state.count]={shape={portal.ellipse?1:0,0,0,0}}
        exits[state.count],throughs[state.count],sizes[state.count]=exit,through_of(entrance,exit),size
        state.count+=1
    }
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
    erender.frame_node(renderer,{stage=.Mask,name="portals",uses={{resource=.Nested_Views,access=.Write}},record=portals_record,user=state})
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
