package deform

import "core:math"
import "core:math/linalg"
import "mirai:core"
import erender "mirai:engine/render"
import "mirai:host"
import "mirai:std/base"

// Meshes deformed on the GPU: the vertices of each one are written every
// frame it moves by a compute pass, from those of its rest shape, into a mesh
// of its own that the renderer draws and traces as any other. What is drawn,
// its shadows, its reflections and its motion follow the shape. The shape is
// an equation in a stage of the shaders: those of Deform_Kind are the stage
// of this plugin, and a project or another plugin adds its own with a stage
// that includes deform.slang and defines deform_shape.

CAPACITY :: 64
SHAPE_CAPACITY :: 32

Deform_Kind :: enum u8 {
    Wave,   // a wave that travels along the axis and moves the surface along the direction: a flag, a sheet
    Sway,   // what stands along the axis leans towards the direction and swings: a plant, a mast in the wind
    Twist,  // turns around the axis, more the further along it
    Ripple, // rings that leave the axis and move the surface along it: water, a membrane
}

@(component,description="Deforms the mesh of this entity on the GPU. Its shadows and reflections follow the shape.")
Deform :: struct {
    kind:Deform_Kind,
    shape:[SHAPE_CAPACITY]u8 `mirai:"text"`, // the stage with an equation of its own, <shape>.comp.slang; empty: that of `kind`
    axis:[3]f32,      // in the space of the mesh
    direction:[3]f32, // Wave and Sway: where the surface moves to, in the space of the mesh
    amplitude:f32 `mirai:"min=0"`,         // metres; Twist: radians at the far end of the axis
    wavelength:f32 `mirai:"min=0,unit=m"`, // Wave and Ripple
    speed:f32,        // cycles a second; 0: a shape that stays
    offset:f32,       // cycles: tells apart two that would move as one
    pin:f32 `mirai:"min=0,max=1"`, // the share of the mesh, from where the axis starts, that eases in from still; Ripple: the share of its rim where the rings die
    values:[4]f32,    // what the equation of `shape` reads besides
    reach:f32 `mirai:"min=0,unit=m"`, // how far the equation of `shape` takes a vertex from where it rests, at most; 0: 1.3 times the amplitude. The shapes of `kind` know theirs (deform_reach)
}

DEFORM_DEFAULT :: Deform{kind=.Wave,axis={1,0,0},direction={0,1,0},amplitude=0.1,wavelength=1,speed=0.5,pin=0.2}

// deform.slang
@(private)
Gpu_Params :: struct {
    rest,written,count:u32,
    kind:u32,
    axis:[3]f32,
    amplitude:f32,
    direction:[3]f32,
    wavelength:f32,
    bounds_min:[3]f32,
    phase:f32,
    bounds_max:[3]f32,
    pin:f32,
    values:[4]f32,
}
#assert(size_of(Gpu_Params)==96)

@(private)
Shaped :: struct {
    entity:core.Entity,
    source:erender.Mesh_Handle,  // the shared source mesh of the entity
    pose:erender.Pose_Handle,    // live Pose_Slot (shared with skinning when composed!)
    rest_min,rest_max:[3]f32,
    params:Gpu_Params, // what it was last written with
    pipeline:erender.Pipeline, // of the stage with its equation
    made:u64,          // of the vertex buffer it was last written in
    seen:u64,
    dirty:bool,        // deform parameters changed this frame
    valid:bool,
}

// What each world deforms: a world keeps its own pose references, which go with it
// (deform_release).
@(storage,life="world_host")
Deform_Gpu :: struct {
    world:u64, // as the renderer names it: its passes write only the poses of that world
    shaped:[CAPACITY]Shaped,
    active_count:int,
    frame:u64,
}

@(private)
unit :: proc "contextless" (v,fallback:[3]f32) -> [3]f32 {
    length:=linalg.length(v)
    return length>1e-6?v/length:fallback
}

// How far a shape of Deform_Kind takes a vertex of a mesh of that box from where it rests, at most, in
// metres: what its equation in deform.comp.slang gives, whatever its phase and its pin.
@(private)
deform_reach :: proc "contextless" (kind:Deform_Kind,axis:[3]f32,amplitude:f32,low,high:[3]f32) -> f32 {
    size:=linalg.max(high-low,1e-5)
    amplitude:=abs(amplitude)
    switch kind {
    case .Wave: return 1.3*amplitude // its wave and the shorter one over it
    case .Ripple: return amplitude
    case .Sway:
        // It leans as far as the amplitude and comes down by what keeps its length.
        extent:=max(linalg.dot(linalg.abs(axis),size),1e-5)
        return linalg.length([2]f32{amplitude,amplitude*amplitude/(2*extent)})
    case .Twist:
        // The chord of the turn of its corner farthest from the axis: past half a turn, across.
        radius:f32
        for corner in 0..<4 {
            from:=0.5*size*[3]f32{1,corner&1==0?1:-1,corner&2==0?1:-1}
            radius=max(radius,linalg.length(from-axis*linalg.dot(from,axis)))
        }
        return 2*radius*math.sin(0.5*min(amplitude,math.PI))
    }
    return 0
}

// The meshes with Deform into the frame: each one drawn through its copy, the
// posed mesh of its entity (erender.Posed_Meshes), and the copies that move
// this frame written in its Geometry stage.
@(step="render",loops="game editor",before="render_sync")
deform_render :: proc(
    state:^Deform_Gpu,deforms:^core.Table(Deform,.Read),meshes:^core.Table(erender.Mesh_Renderer,.Read),worlds:^core.Table(core.World_Transform,.Read),
    parents:^core.Table(core.Parent,.Read),hidden:^core.Table(erender.Hidden,.Read),app:^host.App,time:core.Time,frame:core.Frame_Time,id:core.World_Id,poses:^erender.Posed_Meshes,
) {
    if state==nil || app.renderer==nil || app.assets==nil {return}
    state.world=erender.world_key(id)
    state.frame+=1
    state.active_count=0
    if core.count(deforms)>0 {
        seconds:=time.playing?f32(time.seconds)+frame.alpha*time.dt:f32(app.seconds)
        made:=erender.vertices_made(app.renderer)
        for row in 0..<core.count(deforms) {
            e:=core.entity_at(deforms,row)
            deform:=core.at(deforms,row)
            static,has_mesh:=core.get(meshes,e)
            if !has_mesh || !core.has(worlds,e) || erender.is_hidden(hidden,parents,e) {continue}
            source,known:=erender.mesh_handle(app.assets,static)
            if !known {continue}
            own:=base.text_get(deform.shape[:])
            // The stage with the equation of the shape, that of this plugin without a name; 0 while the shaders in use have none.
            pipeline:=erender.stage_pipeline(app.renderer,{stage=.Geometry,shader=own!=""?own:"deform",name="deform"})
            if pipeline==0 {continue}
            at:=-1
            for &shaped,i in state.shaped {
                if shaped.valid && shaped.entity==e {at=i;break}
                if !shaped.valid && at<0 {at=i}
            }
            if at<0 {continue}
            shaped:=&state.shaped[at]
            // Re-acquire if entity's source mesh changed OR if its shared Pose_Slot was replaced.
            current_pose:=erender.posed_pose(poses,e)
            if shaped.valid && (shaped.entity!=e || shaped.source!=source || (current_pose!=0 && current_pose!=shaped.pose)) {
                shaped_drop(app.renderer,poses,shaped)
            }
            fresh:=!shaped.valid
            if fresh {
                rest_min,rest_max,bounded:=erender.mesh_bounds(app.renderer,source)
                if !bounded {continue}
                pose,created:=erender.posed_acquire_deform(poses,app.renderer,e,source)
                if !created {continue}
                shaped^={entity=e,source=source,pose=pose,rest_min=rest_min,rest_max=rest_max,valid=true}
            }
            shaped.seen=state.frame
            params:=Gpu_Params{
                kind=u32(deform.kind),axis=unit(deform.axis,{0,1,0}),direction=unit(deform.direction,{1,0,0}),
                amplitude=deform.amplitude,wavelength=deform.wavelength,phase=deform.offset+deform.speed*seconds,
                bounds_min=shaped.rest_min,bounds_max=shaped.rest_max,pin=deform.pin,values=deform.values,
            }
            shaped.pipeline=pipeline
            if fresh || deform.speed!=0 || params!=shaped.params || made!=shaped.made || erender.pose_dirty(app.renderer,shaped.pose) {
                reach:=deform.reach if deform.reach>0 else deform.amplitude*1.3
                if own=="" {reach=deform_reach(deform.kind,params.axis,deform.amplitude,shaped.rest_min,shaped.rest_max)}
                bounds_min,bounds_max:=shaped.rest_min-reach,shaped.rest_max+reach
                if own=="" && deform.kind==.Twist {
                    // Nor does a turn leave the ball around the mesh.
                    center,radius:=0.5*(shaped.rest_min+shaped.rest_max),0.5*linalg.length(shaped.rest_max-shaped.rest_min)
                    bounds_min,bounds_max=linalg.max(bounds_min,center-radius),linalg.min(bounds_max,center+radius)
                }
                if erender.deformable_update(app.renderer,shaped.pose,bounds_min,bounds_max,reach) {
                    shaped.params=params
                    shaped.made=made
                    shaped.dirty=true
                }
            }
            state.active_count+=1
        }
    }
    for &shaped in state.shaped {
        if shaped.valid && shaped.seen!=state.frame {shaped_drop(app.renderer,poses,&shaped)}
    }
    if state.active_count>0 {erender.frame_node(app.renderer,{stage=.Geometry,name="deform",record=deform_record,user=state})}
}

// Releases deform from the entity's Pose_Slot (keeps the Pose_Slot alive if skinned).
@(private)
shaped_drop :: proc(renderer:^erender.Renderer,poses:^erender.Posed_Meshes,shaped:^Shaped) {
    erender.posed_release_deform(poses,renderer,shaped.entity,shaped.pose)
    shaped^={}
}

@(private)
deform_record :: proc(pass:^erender.Pass,user:rawptr) {
    state:=cast(^Deform_Gpu)user
    if pass.world!=state.world {return}
    begun:=false
    bound:=erender.Pipeline(0)
    for &shaped in state.shaped {
        if !shaped.valid || shaped.pipeline==0 {continue}
        // Run when deform parameters changed OR when an earlier writer (e.g. skinning) dirtied the Pose_Slot!
        if !shaped.dirty && !erender.pass_pose_dirty(pass,shaped.pose) {continue}
        written,input,count,_,known:=erender.pass_deformable(pass,shaped.pose)
        if !known {continue}
        if !begun {
            if !erender.pass_vertices_begin(pass,"deform") {return}
            begun=true
        }
        if bound!=shaped.pipeline {
            erender.pass_pipeline(pass,shaped.pipeline)
            bound=shaped.pipeline
        }
        job:=shaped.params
        job.rest,job.written,job.count=input,written,count
        if erender.pass_params(pass,&job,size_of(Gpu_Params)) {erender.pass_dispatch(pass,(count+63)/64)}
        shaped.dirty=false
    }
}

// The poses of a world that goes.
@(step="release")
deform_release :: proc(state:^Deform_Gpu,renderer:^erender.Renderer,poses:^erender.Posed_Meshes) {
    if state==nil {return}
    for &shaped in state.shaped {
        if shaped.valid {erender.posed_release_deform(poses,renderer,shaped.entity,shaped.pose)}
        shaped={}
    }
    state.active_count=0
}
