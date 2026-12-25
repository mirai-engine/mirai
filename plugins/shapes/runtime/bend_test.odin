package shapes

import "base:runtime"
import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:core"
import render "mirai:engine/render"
import "mirai:host"
import gpu "mirai:render"
import "mirai:std/geom"
import mm "mirai:std/math"

// A tube of radius 0.1 along Z from 1 to -1, its normals out from the axis.
@(private="file")
tube :: proc(g:^Shape_Geometry,rings:=24,around:=32) {
    shape_geometry_clear(g)
    for i in 0..<rings {
        z:=1-2*f32(i)/f32(rings-1)
        for j in 0..<around {
            angle:=2*math.PI*f32(j)/f32(around)
            out:=[3]f32{math.cos(angle),math.sin(angle),0}
            append(&g.mesh.positions,out*0.1+{0,0,z})
            append(&g.mesh.normals,out)
        }
    }
    for i in 0..<rings-1 {
        for j in 0..<around {
            a,b:=u32(i*around+j),u32((i+1)*around+j)
            c,d:=u32(i*around+(j+1)%around),u32((i+1)*around+(j+1)%around)
            append(&g.mesh.indices,a,b,c,b,d,c)
        }
    }
}

@(private="file")
TUBE_BOUNDS :: mm.Aabb{{-0.1,-0.1,-1},{0.1,0.1,1}}

@(private="file")
near :: proc(a,b:[3]f32) -> bool {return linalg.length(a-b)<1e-3}

@(test)
a_bend_lays_the_mesh_along_its_curve :: proc(t:^testing.T) {
    straight:=BEND_DEFAULT
    straight.end,straight.start_tangent,straight.end_tangent={0,0,-2},{0,0,-2},{0,0,-2}
    // A quarter of a circle of radius 2 in XZ, its tangents those of the Bézier that follows one.
    quarter:=straight
    quarter.end,quarter.start_tangent,quarter.end_tangent={2,0,-2},{0,0,-3.3137},{3.3137,0,0}
    rolled:=straight
    rolled.end_roll,rolled.scale=math.PI/2,{2,0.5}
    hanging:=straight
    hanging.end,hanging.start_tangent,hanging.end_tangent={0,-2,0},{0,-2,0},{0,-2,0}
    sideways:=straight
    sideways.forward,sideways.mesh_up=.X,.Negative_Z
    Case :: struct {name:string,bend:Bend,bounds:mm.Aabb,from,to:[3]f32}
    cases:=[]Case{
        {"straight: the back of the mesh at start",straight,TUBE_BOUNDS,{0.1,0,1},{0.1,0,0}},
        {"straight: the front at end",straight,TUBE_BOUNDS,{0,0.1,-1},{0,0.1,-2}},
        {"quarter: the back at start",quarter,TUBE_BOUNDS,{0,0,1},{0,0,0}},
        {"quarter: the front at end",quarter,TUBE_BOUNDS,{0,0,-1},{2,0,-2}},
        {"quarter: the right of the mesh along the right of the curve at its end",quarter,TUBE_BOUNDS,{0.1,0,-1},{2,0,-1.9}},
        {"rolled: the right of the mesh turned to the down of the curve, scaled",rolled,TUBE_BOUNDS,{0.1,0,-1},{0,-0.2,-2}},
        {"rolled: the up of the mesh turned to the right of the curve, scaled",rolled,TUBE_BOUNDS,{0,0.1,-1},{0.05,0,-2}},
        {"hanging: the right of the mesh along X",hanging,TUBE_BOUNDS,{0.1,0,-1},{0.1,-2,0}},
        {"forward X, up -Z: the right of the mesh is Y",sideways,{{-1,-0.1,-0.1},{1,0.1,0.1}},{-1,0.1,0},{0.1,0,0}},
        {"forward X, up -Z: its -Z goes up",sideways,{{-1,-0.1,-0.1},{1,0.1,0.1}},{1,0,-0.1},{0,0.1,-2}},
    }
    for c in cases {
        got:=bend_place(c.bend,c.bounds,c.from)
        testing.expectf(t,near(got,c.to),"%s: %v, not %v",c.name,got,c.to)
    }

    // What collides is bent where bend_place puts each point, and the box of
    // the copy the GPU writes holds every bent point, also where the bend
    // twists, stretches, hangs or turns sharply.
    twisted:=quarter
    twisted.end_roll,twisted.scale=1.2,{1.5,0.75}
    sharp:=straight
    sharp.end,sharp.start_tangent,sharp.end_tangent={0.5,0,0},{0,0,-6},{0,0,6}
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    for c in ([]Case{{name="quarter",bend=quarter},{name="twisted",bend=twisted},{name="hanging",bend=hanging},{name="sharp",bend=sharp}}) {
        tube(&g)
        rest:=g.mesh.positions[0]
        bend:=c.bend
        if !testing.expectf(t,bend_build(&bend,&g.mesh)==.None,"%s: built",c.name) {continue}
        testing.expectf(t,near(g.mesh.positions[0],bend_place(c.bend,TUBE_BOUNDS,rest)),"%s: bend_place is where the build puts a point",c.name)
        testing.expectf(t,len(g.mesh.normals)==len(g.mesh.positions),"%s: the normals of the bent faces",c.name)
        low,high:=bend_bounds(c.bend,TUBE_BOUNDS.min,TUBE_BOUNDS.max)
        outside:=0
        for p in g.mesh.positions {
            if p.x<low.x || p.y<low.y || p.z<low.z || p.x>high.x || p.y>high.y || p.z>high.z {outside+=1}
        }
        testing.expectf(t,outside==0,"%s: %d bent points out of the box %v %v",c.name,outside,low,high)
        // Not much larger than what it holds: culling keeps working.
        held_low,held_high:=geom.mesh_bounds(g.mesh.positions[:])
        testing.expectf(t,linalg.length((high-low)-(held_high-held_low))<0.5,"%s: box %v %v around %v %v",c.name,low,high,held_low,held_high)
    }

    // What the GPU bends with is the curve the CPU bends with.
    params:=bend_gpu_params(twisted,TUBE_BOUNDS.min,TUBE_BOUNDS.max)
    testing.expect(t,params.low==-1 && params.span==2,"the curve over the whole mesh along forward")
    testing.expect(t,params.forward=={0,0,-1} && params.mesh_up=={0,1,0} && params.right=={1,0,0},"the axes of the mesh")
    testing.expect(t,params.scale_right==1.5 && params.scale_up==0.75 && params.end_roll==1.2,"its roll and scale")
}

@(test)
a_bend_out_of_range_is_refused_and_a_degenerate_one_stays_finite :: proc(t:^testing.T) {
    g:Shape_Geometry
    shape_geometry_init(&g)
    defer shape_geometry_destroy(&g)
    nan:=BEND_DEFAULT
    nan.start.y=math.nan_f32()
    huge:=BEND_DEFAULT
    huge.scale.x=1e30
    along:=BEND_DEFAULT
    along.mesh_up=.Negative_Z
    unknown:=BEND_DEFAULT
    unknown.forward=Bend_Axis(9)
    mirrored:=BEND_DEFAULT
    mirrored.scale={-1,1}
    Case :: struct {name:string,bend:Bend}
    for c in ([]Case{{"NaN",nan},{"huge",huge},{"up along forward",along},{"unknown axis",unknown},{"mirrored",mirrored}}) {
        tube(&g)
        bend:=c.bend
        testing.expectf(t,bend_build(&bend,&g.mesh)==.Invalid,"%s",c.name)
    }
    shape_geometry_clear(&g)
    bend:=BEND_DEFAULT
    testing.expect(t,bend_build(&bend,&g.mesh)==.Empty)
    // A curve of no length and a mesh scaled to nothing collapse, finite.
    still:=BEND_DEFAULT
    still.end,still.start_tangent,still.end_tangent={},{},{}
    flat:=BEND_DEFAULT
    flat.scale={}
    for c in ([]Case{{"no length",still},{"scaled to nothing",flat}}) {
        tube(&g)
        bend=c.bend
        testing.expectf(t,bend_build(&bend,&g.mesh)==.None,"%s",c.name)
        finite:=true
        for p,i in g.mesh.positions {
            n:=g.mesh.normals[i]
            for v in ([6]f32{p.x,p.y,p.z,n.x,n.y,n.z}) {finite&&=v-v==0}
        }
        testing.expectf(t,finite,"%s: finite",c.name)
    }
}

@(private)
@(test_world)
Bend_Gpu_World :: struct {
    using world:Test_World,
    bends:core.Table(Bend),
    shapes:core.Table(Shape),
    meshes:core.Table(render.Mesh_Renderer),
    worlds:core.Table(core.World_Transform),
    parents:core.Table(core.Parent),
    hidden:core.Table(render.Hidden),
}

// An allocator that counts what is asked of its owner.
@(private="file")
Counted :: struct {owner:runtime.Allocator,asked:int}

@(private="file")
counted_proc :: proc(data:rawptr,mode:runtime.Allocator_Mode,size,alignment:int,old_memory:rawptr,old_size:int,loc:=#caller_location) -> ([]byte,runtime.Allocator_Error) {
    c:=(^Counted)(data)
    if mode!=.Free && mode!=.Query_Info {c.asked+=1}
    return c.owner.procedure(c.owner.data,mode,size,alignment,old_memory,old_size,loc)
}

// A world bends as many meshes as the budget holds, each entity with a copy it
// finds again and that stays its own when others go, and past it says how many
// it draws unbent. Room comes only with a copy more than there ever were: a
// frame that stays as it was asks for no memory and writes nothing, nor does it
// ask when entities of any index take turns, and what one leaves, however it
// stops being bent, another takes in the same frame.
@(test)
a_world_bends_up_to_its_budget_and_says_what_it_leaves_unbent :: proc(t:^testing.T) {
    counted:=Counted{owner=context.allocator}
    context.allocator={counted_proc,&counted}
    renderer:=new(gpu.Renderer) // without a device: what it is given stays on the CPU
    defer free(renderer)
    renderer.allocator=context.allocator
    assets:=new(host.Assets)
    defer free(assets)
    if !testing.expect(t,gpu.scene_init(renderer) && host.assets_init(assets,{root="assets",capacity=4,renderer=renderer})) {return}
    defer gpu.scene_destroy(renderer)
    defer host.assets_destroy(assets)
    corners:=[3]gpu.Mesh_Vertex{{position={0,0,0},normal={0,1,0}},{position={1,0,0},normal={0,1,0}},{position={0,0,1},normal={0,1,0}}}
    for shape in ([]render.Shape{.Cube,.Sphere}) {
        handle,added:=gpu.mesh_add(renderer,corners[:],{0,1,2})
        if !testing.expect(t,added) {return}
        assets.shapes[shape]={handle=handle,vertex_count=3,index_count=3,bounds_max={1,0,1}}
        assets.shapes_ready[shape]=true
    }
    app:=new(host.App)
    defer free(app)
    app.allocator,app.renderer,app.assets=context.allocator,renderer,assets
    w:=new(Bend_Gpu_World)
    defer free(w)
    if !test_world_init(t,w) {return}
    defer test_world_destroy(w)
    poses:render.Posed_Meshes
    defer render.posed_meshes_free(&poses)
    problems:=new(core.Problems)
    defer free(problems)
    state:=Bend_Gpu{pipeline=1}
    defer core.value_free(&state,type_info_of(Bend_Gpu))
    defer shapes_bend_release(&state,renderer,&poses)
    frame :: proc(w:^Bend_Gpu_World,state:^Bend_Gpu,app:^host.App,poses:^render.Posed_Meshes,problems:^core.Problems) {
        test_world_settle(w)
        clear(&poses.changed)
        bends_follow(state,core.read(&w.bends),core.read(&w.shapes),core.read(&w.meshes),core.read(&w.worlds),core.read(&w.parents),core.read(&w.hidden),app,poses,problems)
    }
    bend_new :: proc(w:^Bend_Gpu_World,i:int) -> core.Entity {
        e:=core.create(&w.entities)
        core.add(&w.meshes,e,render.Mesh_Renderer{shape=.Cube})
        core.add(&w.worlds,e,core.World_Transform{transform=mm.TRANSFORM_IDENTITY,previous=mm.TRANSFORM_IDENTITY})
        core.add(&w.bends,e,bend_of(i))
        return e
    }
    // One of its own for each: what tells whose copy a copy is.
    bend_of :: proc(i:int) -> Bend {
        b:=BEND_DEFAULT
        b.end.x=f32(i)
        return b
    }
    // Every entity with a Bend has one copy, posed as its mesh, of its own Bend; at most `most` have none.
    own :: proc(t:^testing.T,w:^Bend_Gpu_World,state:^Bend_Gpu,poses:^render.Posed_Meshes,most:int,what:string) {
        without:=0
        for row in 0..<core.count(&w.bends) {
            e:=core.entity_at(&w.bends,row)
            bent,posed:=core.entity_map_get(&state.bent,e),core.entity_map_get(&poses.poses,e)
            if bent==nil {
                without+=1
                testing.expectf(t,posed==nil,"%s: an entity without a copy draws one",what)
            } else if posed==nil || posed.pose!=bent.pose || bent.params.end!=core.at(&w.bends,row).end {
                testing.expectf(t,false,"%s: row %d has the copy of another",what,row)
                return
            }
        }
        testing.expectf(t,without==most && len(state.bent.values)==core.count(&w.bends)-most && len(poses.poses.values)==len(state.bent.values),"%s: %d without a copy, %d copies of %d",what,without,len(state.bent.values),core.count(&w.bends))
    }

    OVER :: 5
    entities:[BEND_BUDGET+OVER]core.Entity
    grown,room:=0,0
    for &e,i in entities {
        e=bend_new(w,i)
        // Well past the 256 a fixed array once held, one bend at a time.
        if i>=400 {continue}
        frame(w,&state,app,&poses,problems)
        testing.expect_value(t,len(state.jobs),1)
        if cap(state.jobs)!=room {grown,room=grown+1,cap(state.jobs)}
    }
    testing.expectf(t,grown<=6 && room>=400 && room<=600,"room for %d copies in %d times",room,grown)
    for e in entities[BEND_BUDGET:] {core.disable(&w.bends,e)}
    frame(w,&state,app,&poses,problems)
    own(t,w,&state,&poses,0,"at the budget")
    testing.expect(t,len(state.bent.values)==BEND_BUDGET && len(state.jobs)==BEND_BUDGET-400 && problems.count==0,"the whole budget is bent, and nothing is said")

    asked:=counted.asked
    for _ in 0..<4 {frame(w,&state,app,&poses,problems)}
    testing.expect(t,counted.asked==asked && len(state.jobs)==0,"a frame that stays as it was asks for no memory and writes nothing")
    core.edit(&w.bends,entities[300])^=bend_of(-1)
    frame(w,&state,app,&poses,problems)
    testing.expect(t,len(state.jobs)==1 && state.jobs[0].params.end.x==-1,"a Bend that changes is written, alone")
    core.edit(&w.bends,entities[300])^=bend_of(300)

    for e in entities[BEND_BUDGET:] {core.enable(&w.bends,e)}
    frame(w,&state,app,&poses,problems)
    own(t,w,&state,&poses,OVER,"past the budget")
    said:=core.problem_find(problems,core.NONE,"shapes.bend_budget")
    testing.expect(t,said!=nil && problems.count==1,"past the budget it says so, once")
    frame(w,&state,app,&poses,problems)
    testing.expect(t,said!=nil && said.count==2 && problems.count==1 && len(state.jobs)==0,"and again while it lasts, taking no copy from another")

    // Some go: those left without take their room, in the same frame, and an entity that takes the index of one
    // that went is another.
    for e in entities[:OVER] {core.destroy(&w.entities,e)}
    frame(w,&state,app,&poses,problems)
    own(t,w,&state,&poses,0,"after some went")
    testing.expect(t,said!=nil && said.count==2 && len(state.jobs)==OVER)
    core.destroy(&w.entities,entities[OVER])
    test_world_settle(w)
    again:=bend_new(w,-7)
    testing.expect(t,core.entity_index(again)==core.entity_index(entities[OVER]) && again!=entities[OVER])
    frame(w,&state,app,&poses,problems)
    own(t,w,&state,&poses,0,"another in the place of one that went")
    held:=core.entity_map_get(&state.bent,again)
    before:=held!=nil?held.pose:0
    // Another mesh takes another copy; hidden, it has none.
    core.edit(&w.meshes,again).shape=.Sphere
    frame(w,&state,app,&poses,problems)
    own(t,w,&state,&poses,0,"another mesh")
    testing.expect(t,!gpu.pose_valid(renderer,before) && len(state.jobs)==1,"the copy of the mesh before goes")
    core.add(&w.hidden,again,render.Hidden{})
    frame(w,&state,app,&poses,problems)
    testing.expect(t,core.entity_map_get(&state.bent,again)==nil && len(state.bent.values)==BEND_BUDGET-1,"hidden, it has no copy")

    // At the budget, one stops being bent and another starts, in one frame: it is bent at once, nothing is said and
    // no memory is asked for, though each that comes is the first of its page of entity indices. The first copy
    // after the world grew made room for all of them; the map of the renderer, of others, gets its own here.
    Leaves :: enum {Hidden,Mesh,World,Shape,Bend}
    comes:[Leaves]core.Entity
    for &e in comes {
        for _ in 0..<core.ROWS_PAGE {core.create(&w.entities)}
        e=core.create(&w.entities)
        core.add(&w.meshes,e,render.Mesh_Renderer{shape=.Cube})
        core.add(&w.worlds,e,core.World_Transform{transform=mm.TRANSFORM_IDENTITY,previous=mm.TRANSFORM_IDENTITY})
    }
    for _ in 0..<core.ROWS_PAGE {core.create(&w.entities)}
    bend_new(w,-8)
    frame(w,&state,app,&poses,problems)
    testing.expect(t,core.entity_map_reserve(&poses.poses,BEND_BUDGET,core.raw_indices(core.raw(&w.bends))))
    for how,i in Leaves {
        said_before,last:=said.count,comes[how]
        goes:=entities[100+i]
        switch how {
        case .Hidden: core.add(&w.hidden,goes,render.Hidden{})
        case .Mesh:   core.remove(&w.meshes,goes)
        case .World:  core.remove(&w.worlds,goes)
        case .Shape:  core.add(&w.shapes,goes,Shape{})
        case .Bend:   core.remove(&w.bends,goes)
        }
        core.add(&w.bends,last,bend_of(-9-i))
        test_world_settle(w)
        asked=counted.asked
        frame(w,&state,app,&poses,problems)
        testing.expectf(t,counted.asked==asked,"%v: it asks for memory %d times",how,counted.asked-asked)
        testing.expectf(t,said.count==said_before && problems.count==1,"%v: it says %d are unbent",how,said.count-said_before)
        testing.expectf(t,core.entity_map_get(&state.bent,goes)==nil && core.entity_map_get(&state.bent,last)!=nil && len(state.bent.values)==BEND_BUDGET && len(state.jobs)==1,"%v: the one that comes takes the room of the one that goes",how)
    }
    shapes_bend_release(&state,renderer,&poses)
    testing.expect(t,len(state.bent.values)==0 && len(poses.poses.values)==0,"a world that goes leaves no copy")
}
