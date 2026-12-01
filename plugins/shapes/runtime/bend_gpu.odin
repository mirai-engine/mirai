package shapes

import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"

// The meshes with a Bend drawn bent: each entity draws a deformable copy of
// its own mesh (render.deformable_create), its posed mesh, whose vertices the
// Geometry stage shapes_bend writes from those at rest. A copy is written
// when it is new, when its Bend or its mesh change and when the vertex buffer
// is made again; in between it stays as written, and costs nothing.

BEND_CAPACITY :: 256 // entities with a Bend a world draws bent at once

@(private)
Bent :: struct {
    entity:core.Entity,
    source,mesh:render.Mesh_Handle, // the mesh of the entity, and the copy the pass writes
    rest_min,rest_max:[3]f32,
    params:Bend_Gpu_Params, // what it was last written with, but its places in the vertex pool
    made:u64,               // of the vertex buffer it was last written in
    seen:u64,
    valid:bool,
}

// What each world draws bent: a world keeps its own copies, which go with it
// (shapes_bend_release).
@(storage,host,by_world)
Bend_Gpu :: struct {
    world:u64, // as the renderer names it: its passes write only the copies of that world
    bent:[BEND_CAPACITY]Bent,
    jobs:[BEND_CAPACITY]Bend_Gpu_Params, // of this frame; rest holds the row of bent until the pass is recorded
    job_count:int,
    frame:u64,
    pipeline:render.Pipeline, // of the stage of this frame; 0 while the shaders in use have none
}

// The meshes with a Bend into the frame, each through its copy, and the
// copies whose bend changed written in the Geometry stage. An entity with a
// Shape draws the Shape alone (shapes.both).
@(step="render",loops="game editor",before="render_sync")
shapes_bend_render :: proc(
    state:^Bend_Gpu,bends:^core.Table(Bend,.Read),shapes:^core.Table(Shape,.Read),meshes:^core.Table(render.Mesh_Renderer,.Read),
    worlds:^core.Table(core.World_Transform,.Read),parents:^core.Table(core.Parent,.Read),hidden:^core.Table(render.Hidden,.Read),
    app:^host.App,id:core.World_Id,poses:^render.Posed_Meshes,
) {
    if state==nil || app.renderer==nil || app.assets==nil {return}
    state.world=render.world_key(id)
    state.frame+=1
    state.job_count=0
    if core.count(bends)>0 {
        state.pipeline=render.stage_pipeline(app.renderer,{stage=.Geometry,shader="shapes_bend",name="shapes bend"})
    }
    if state.pipeline!=0 {
        made:=render.vertices_made(app.renderer)
        for row in 0..<core.count(bends) {
            e:=core.entity_at(bends,row)
            bend:=core.at(bends,row)
            static,has_mesh:=core.get(meshes,e)
            if !has_mesh || !bend_valid(bend) || core.has(shapes,e) || !core.has(worlds,e) || render.is_hidden(hidden,parents,e) {continue}
            source,known:=render.mesh_handle(app.assets,static)
            // A mesh whose geometry still goes to the GPU has no vertices to copy yet.
            if !known || render.mesh_uploading(app.renderer,source) {continue}
            bend_place_copy(state,e,bend,source,app.renderer,poses,made)
        }
    }
    for &bent in state.bent {
        if bent.valid && bent.seen!=state.frame {bent_drop(app.renderer,poses,&bent)}
    }
    if state.job_count>0 {render.frame_pass(app.renderer,.Geometry,bend_record,state)}
}

// The copy of the mesh of e, made when there is none or its mesh changed,
// and written when what bends it changed.
@(private)
bend_place_copy :: proc(state:^Bend_Gpu,e:core.Entity,bend:Bend,source:render.Mesh_Handle,renderer:^render.Renderer,poses:^render.Posed_Meshes,made:u64) {
    at:=-1
    for &bent,i in state.bent {
        if bent.valid && bent.entity==e {at=i;break}
        if !bent.valid && at<0 {at=i}
    }
    if at<0 {return}
    bent:=&state.bent[at]
    if bent.valid && bent.source!=source {bent_drop(renderer,poses,bent)}
    fresh:=!bent.valid
    if fresh {
        rest_min,rest_max,bounded:=render.mesh_bounds(renderer,source)
        if !bounded {return}
        mesh,created:=render.deformable_create(renderer,source)
        if !created {return}
        bent^={entity=e,source=source,mesh=mesh,rest_min=rest_min,rest_max=rest_max,valid=true}
    }
    bent.seen=state.frame
    params:=bend_gpu_params(bend,bent.rest_min,bent.rest_max)
    if fresh || params!=bent.params || made!=bent.made {
        low,high:=bend_bounds(bend,bent.rest_min,bent.rest_max)
        if render.deformable_update(renderer,bent.mesh,low,high) {
            bent.params=params
            bent.made=made
            params.rest=u32(at)
            state.jobs[state.job_count]=params
            state.job_count+=1
        }
    }
    if !render.posed_set(poses,e,{mesh=bent.mesh}) {bent_drop(renderer,poses,bent)}
}

// Its entity draws its own mesh again, and the copy goes.
@(private)
bent_drop :: proc(renderer:^render.Renderer,poses:^render.Posed_Meshes,bent:^Bent) {
    render.posed_drop(poses,bent.entity)
    render.mesh_remove(renderer,bent.mesh)
    bent^={}
}

@(private)
bend_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Bend_Gpu)user
    if pass.world!=state.world {return}
    if state.pipeline==0 || !render.pass_vertices_begin(pass,"shapes bend") {return}
    render.pass_pipeline(pass,state.pipeline)
    for &job in state.jobs[:state.job_count] {
        bent:=&state.bent[job.rest]
        written,rest,count,_,known:=render.pass_deformable(pass,bent.mesh)
        if !known {continue}
        job.rest,job.written,job.count=rest,written,count
        if render.pass_params(pass,&job,size_of(Bend_Gpu_Params)) {render.pass_dispatch(pass,(count+63)/64)}
    }
}

// The copies of a world that goes.
@(step="release")
shapes_bend_release :: proc(state:^Bend_Gpu,renderer:^render.Renderer) {
    if state==nil {return}
    for &bent in state.bent {
        if bent.valid && renderer!=nil {render.mesh_remove(renderer,bent.mesh)}
        bent={}
    }
    state.job_count=0
}
