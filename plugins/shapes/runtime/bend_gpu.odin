package shapes

import "core:mem"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"

// The meshes with a Bend drawn bent: each entity draws a deformable copy of
// its own mesh (render.deformable_create), its posed mesh, whose vertices the
// Geometry stage shapes_bend writes from those at rest. A copy is written
// when it is new, when its Bend or its mesh change and when the vertex buffer
// is made again; in between it stays as written, and costs nothing.

// Entities with a Bend a world draws bent at once: 32 whole Spline_Mesh. The
// rows of all of them take 1.4 MB; what weighs is the vertices of each copy.
// Past it an entity draws its mesh unbent, and shapes.bend_budget says so.
BEND_BUDGET :: 32*SPLINE_MESH_PIECES

@(private) BEND_ROOM :: 64 // copies the first one makes room for

@(private)
Bent :: struct {
    source:render.Mesh_Handle,
    pose:render.Pose_Handle,
    rest_min,rest_max:[3]f32,
    params:Bend_Gpu_Params, // what it was last written with, but its places in the vertex pool
    made:u64,               // of the vertex buffer it was last written in
    seen:u64,
}

@(private)
Bend_Job :: struct {pose:render.Pose_Handle,params:Bend_Gpu_Params}

// What became of the copy of an entity: the last two leave it unbent.
@(private)
Bend_Drawn :: enum u8 {Bent,Budget,Refused}

// What each world draws bent: a world keeps its own copies, which go with it
// (shapes_bend_release).
@(storage,life="world_host")
Bend_Gpu :: struct {
    world:u64, // as the renderer names it: its passes write only the copies of that world
    bent:core.Entity_Map(Bent),
    jobs:[dynamic]Bend_Job, // of this frame, at most one for each of bent, which it has room for
    bends_seen:core.Seen,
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
    app:^host.App,id:core.World_Id,poses:^render.Posed_Meshes,problems:^core.Problems,
) {
    if state==nil || app.renderer==nil || app.assets==nil {return}
    state.world=render.world_key(id)
    if core.count(bends)>0 {
        state.pipeline=render.stage_pipeline(app.renderer,{stage=.Geometry,shader="shapes_bend",name="shapes bend"})
    }
    bends_follow(state,bends,shapes,meshes,worlds,parents,hidden,app,poses,problems)
    if len(state.jobs)>0 {render.frame_node(app.renderer,{stage=.Geometry,name="shapes bend",record=bend_record,user=state})}
}

// The copies as the bends are in this frame, and the jobs that write those
// that changed. It asks for memory only for a copy more than there ever were.
@(private)
bends_follow :: proc(
    state:^Bend_Gpu,bends:^core.Table(Bend,.Read),shapes:^core.Table(Shape,.Read),meshes:^core.Table(render.Mesh_Renderer,.Read),
    worlds:^core.Table(core.World_Transform,.Read),parents:^core.Table(core.Parent,.Read),hidden:^core.Table(render.Hidden,.Read),
    app:^host.App,poses:^render.Posed_Meshes,problems:^core.Problems,
) {
    state.frame+=1
    clear(&state.jobs)
    // Those whose Bend went leave first: their room and the index of their entity may be of another now.
    c,at,left:=core.changes(bends,&state.bends_seen),0,Bent{}
    for e in core.entity_map_left(&state.bent,bends,c,&at,&left) {render.posed_release_deform(poses,app.renderer,e,left.pose)}
    drawn:[Bend_Drawn]int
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
            drawn[bend_place_copy(state,e,bend,source,app,poses,made)]+=1
        }
    }
    #reverse for bent,i in state.bent.values {
        if bent.seen==state.frame {continue}
        render.posed_release_deform(poses,app.renderer,state.bent.entities[i],bent.pose)
        core.entity_map_remove_at(&state.bent,i)
    }
    if drawn[.Budget]>0 {
        core.report(problems,core.NONE,"shapes.bend_budget","%d entities with a Bend are drawn unbent: a world bends %d meshes at once, each a copy with vertices of its own. Lay fewer pieces: raise the scale of a Spline_Mesh or give it a longer mesh, or import as one mesh what never changes its curve",drawn[.Budget],BEND_BUDGET)
    }
    if drawn[.Refused]>0 {
        core.report(problems,core.NONE,"shapes.bend_memory","%d entities with a Bend are drawn unbent: there is no memory for the vertices of their copies, or their mesh has none. Bend fewer meshes, or meshes of fewer vertices",drawn[.Refused])
    }
}

// Room for one more copy, half more than there are at a time, up to the budget.
@(private)
bend_room :: proc(state:^Bend_Gpu,allocator:mem.Allocator) -> Bend_Drawn {
    held:=len(state.bent.values)
    if held>=BEND_BUDGET {return .Budget}
    if held<cap(state.jobs) {return .Bent}
    context.allocator=allocator
    room:=min(max(held+held/2,BEND_ROOM),BEND_BUDGET)
    // The jobs last: their capacity is the room there is.
    if reserve(&state.bent.values,room)!=nil || reserve(&state.bent.entities,room)!=nil || reserve(&state.jobs,room)!=nil {return .Refused}
    return .Bent
}

// The copy of the mesh of e, made when there is none or its mesh changed,
// and written when what bends it changed.
@(private)
bend_place_copy :: proc(state:^Bend_Gpu,e:core.Entity,bend:Bend,source:render.Mesh_Handle,app:^host.App,poses:^render.Posed_Meshes,made:u64) -> Bend_Drawn {
    bent:=core.entity_map_get(&state.bent,e)
    if bent!=nil && bent.source!=source {
        render.posed_release_deform(poses,app.renderer,e,bent.pose)
        core.entity_map_remove(&state.bent,e)
        bent=nil
    }
    fresh:=bent==nil
    if fresh {
        if refused:=bend_room(state,app.allocator);refused!=.Bent {return refused}
        rest_min,rest_max,bounded:=render.mesh_bounds(app.renderer,source)
        if !bounded {return .Refused}
        pose,created:=render.posed_acquire_deform(poses,app.renderer,e,source)
        if !created {return .Refused}
        context.allocator=app.allocator
        kept:bool
        bent,kept=core.entity_map_put(&state.bent,e,Bent{source=source,pose=pose,rest_min=rest_min,rest_max=rest_max})
        if !kept {
            render.posed_release_deform(poses,app.renderer,e,pose)
            return .Refused
        }
    }
    bent.seen=state.frame
    params:=bend_gpu_params(bend,bent.rest_min,bent.rest_max)
    if fresh || params!=bent.params || made!=bent.made {
        low,high:=bend_bounds(bend,bent.rest_min,bent.rest_max)
        if render.deformable_update(app.renderer,bent.pose,low,high) {
            bent.params,bent.made=params,made
            append(&state.jobs,Bend_Job{bent.pose,params})
        }
    }
    return .Bent
}

@(private)
bend_record :: proc(pass:^render.Pass,user:rawptr) {
    state:=cast(^Bend_Gpu)user
    if pass.world!=state.world {return}
    if state.pipeline==0 || !render.pass_vertices_begin(pass,"shapes bend") {return}
    render.pass_pipeline(pass,state.pipeline)
    for &job in state.jobs {
        written,rest,count,_,known:=render.pass_deformable(pass,job.pose)
        if !known {continue}
        job.params.rest,job.params.written,job.params.count=rest,written,count
        if render.pass_params(pass,&job.params,size_of(Bend_Gpu_Params)) {render.pass_dispatch(pass,(count+63)/64)}
    }
}

// The poses of a world that goes.
@(step="release")
shapes_bend_release :: proc(state:^Bend_Gpu,renderer:^render.Renderer,poses:^render.Posed_Meshes) {
    if state==nil {return}
    for bent,i in state.bent.values {render.posed_release_deform(poses,renderer,state.bent.entities[i],bent.pose)}
    core.entity_map_clear(&state.bent)
    clear(&state.jobs)
}
