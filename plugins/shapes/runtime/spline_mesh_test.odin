package shapes

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:core"
import render "mirai:engine/render"
import volume "mirai:engine/volume"
import "mirai:host"
import "mirai:std/base"
import mm "mirai:std/math"
import physics "plugins:physics/runtime"

@(private)
@(test_world)
Spline_Mesh_World :: struct {
    using world:Test_World,
    state:Spline_Meshes,
    lays:core.Table(Spline_Mesh),
    splines:core.Table(volume.Spline),
    pieces:core.Table(Spline_Mesh_Piece),
    bends:core.Table(Bend),
    meshes:core.Table(render.Mesh_Renderer),
    slots:core.Table(render.Material_Slots),
    tints:core.Table(render.Material_Values),
    colliders:core.Table(physics.Collider),
    parents:core.Table(core.Parent),
    transforms:core.Table(core.Transform),
    elsewhere:core.Table(render.Drawn_Elsewhere),
}

@(private="file")
bending_road :: proc() -> volume.Spline {
    return {count=3,points={0={position={0,0,0},width=1},1={position={0,2,-10},width=1,roll=1},2={position={10,2,-20},width=1}}}
}

// The pieces cover the curve end to end, each the same length of it, meet
// with one tangent and one roll, and pass through the points of the Spline.
@(test)
a_mesh_repeats_along_its_spline_as_often_as_it_fits :: proc(t:^testing.T) {
    out:[SPLINE_MESH_PIECES]Bend
    straight:=volume.SPLINE_DEFAULT // 12 m along -Z
    Case :: struct {length,scale:f32,count:int}
    for c in ([]Case{{1,1,12},{5,1,2},{30,1,1},{1,2,6},{0.001,1,SPLINE_MESH_PIECES},{0,1,0},{1,0,0},{math.nan_f32(),1,0}}) {
        lay:=SPLINE_MESH_DEFAULT
        lay.scale=c.scale
        count:=spline_mesh_bends(lay,&straight,c.length,&out)
        testing.expectf(t,count==c.count,"%v: %d pieces",c,count)
        if count>0 {testing.expectf(t,abs(out[count-1].end.z+12)<1e-3 && abs(out[0].end.z+12/f32(count))<1e-3 && out[0].scale==c.scale,"%v: %v",c,out[0])}
    }
    one:=volume.Spline{count=1,points={0={width=1}}}
    testing.expect_value(t,spline_mesh_bends(SPLINE_MESH_DEFAULT,&one,1,&out),0)

    road:=bending_road()
    count:=spline_mesh_bends(SPLINE_MESH_DEFAULT,&road,2,&out)
    if !testing.expectf(t,count>=11 && count<=13,"%d pieces",count) {return}
    testing.expect(t,out[0].start==road.points[0].position && linalg.length(out[count-1].end-road.points[2].position)<1e-3,"from the first point to the last")
    nearest,most:=max(f32),f32(0)
    for i in 0..<count {
        b:=&out[i]
        if i>0 {testing.expectf(t,b.start==out[i-1].end && b.start_tangent==out[i-1].end_tangent && b.start_roll==out[i-1].end_roll,"piece %d follows the one before",i)}
        for k in 0..=8 {nearest=min(nearest,linalg.length(hermite_point(b,f32(k)/8)-road.points[1].position))}
        most=max(most,b.start_roll)
    }
    testing.expectf(t,nearest<0.15,"%v m from the middle point",nearest)
    testing.expectf(t,most>0.8 && most<=1,"it leans as the middle point: %v",most)

    // A belt that climbs a quarter turn, with the tangents of its arc: round, and in pieces of one length.
    RADIUS :: f32(4)
    long:=mm.arc_tangent(0.5*math.PI,RADIUS)
    climb:=volume.Spline{count=2,points={0={width=1,tangent=.Broken,leave={0,0,-long}},1={position={0,RADIUS,-RADIUS},width=1,tangent=.Broken,arrive={0,long,0}}}}
    count=spline_mesh_bends(SPLINE_MESH_DEFAULT,&climb,1,&out)
    testing.expect_value(t,count,6)
    for &b in out[:max(count,0)] {
        for k in 0..=4 {
            p:=hermite_point(&b,f32(k)/4)
            testing.expectf(t,abs(linalg.length(p-{0,RADIUS,0})-RADIUS)<0.01,"%v is off the arc",p)
        }
        testing.expectf(t,abs(linalg.length(b.end-b.start)-1.044)<0.01,"a piece of %v m",linalg.length(b.end-b.start))
    }

    // Two straights that meet, and end, in cusps: the mesh keeps its section there, across the way of the curve.
    cusps:=volume.Spline{count=3,points={0={width=1,tangent=.Broken},1={position={0,0,-6},width=1,tangent=.Broken},2={position={6,0,-6},width=1,tangent=.Broken}}}
    count=spline_mesh_bends(SPLINE_MESH_DEFAULT,&cusps,1,&out)
    testing.expect_value(t,count,12)
    for &b,i in out[:max(count,0)] {
        testing.expectf(t,abs(linalg.length(b.start_tangent)-1)<1e-3 && abs(linalg.length(b.end_tangent)-1)<1e-3,"piece %d goes from %v to %v",i,b.start_tangent,b.end_tangent)
    }
}

@(test)
a_spline_mesh_keeps_one_child_per_piece_and_draws_itself_no_more :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    assets:=new(host.Assets)
    defer free(assets)
    if !testing.expect(t,host.assets_init(assets,{root="assets",capacity=4})) {return}
    defer host.assets_destroy(assets)
    w:Spline_Mesh_World
    if !test_world_init(t,&w) {return}
    defer test_world_destroy(&w)
    problems:core.Problems
    step :: proc(w:^Spline_Mesh_World,assets:^host.Assets,problems:^core.Problems) {
        test_world_settle(w)
        state:=core.world_storage_of(test_world_ref(w),Spline_Meshes)
        spline_meshes_update(state,assets,core.commands(w,test_world_info(w)),core.read(&w.lays),core.read(&w.splines),&w.pieces,&w.bends,core.read(&w.meshes),core.read(&w.slots),
            core.read(&w.tints),core.read(&w.colliders),core.read(&w.parents),core.read(&w.elsewhere),problems)
        test_world_settle(w)
    }
    e:=core.create(&w.entities)
    core.add(&w.meshes,e,render.Mesh_Renderer{shape=.Cube,shadows=true})
    core.add(&w.splines,e,volume.SPLINE_DEFAULT)
    core.add(&w.lays,e,SPLINE_MESH_DEFAULT)
    surface:=physics.COLLIDER_DEFAULT
    surface.kind=.External
    core.add(&w.colliders,e,surface)
    step(&w,assets,&problems)
    testing.expect(t,problems.count==0 && core.count(&w.pieces)==12 && core.has(&w.elsewhere,e),"a cube of a metre 12 times along 12 m, and not where the entity is")
    first:=core.entity_at(&w.pieces,0)
    collider,collides:=core.get(&w.colliders,first)
    testing.expect(t,core.has(&w.bends,first) && core.has(&w.meshes,first) && collides && collider.kind==.External)

    // The curve grows: the pieces there bend again and more come. Nothing changed: nothing is written.
    core.edit(&w.splines,e).points[1].position.z=-15
    step(&w,assets,&problems)
    b,kept:=core.get(&w.bends,first)
    testing.expect(t,kept && core.count(&w.pieces)==15 && abs(b.end.z-b.start.z+1)<1e-3)
    step(&w,assets,&problems)
    step(&w,assets,&problems)
    testing.expect(t,core.count(&w.pieces)==15 && core.alive(&w.entities,first))

    // Another material: every piece shows it. A curve with one point: no piece, and it says so.
    core.edit(&w.meshes,e).material=base.Asset_Id{1,2}
    step(&w,assets,&problems)
    testing.expect_value(t,core.count(&w.pieces),15)
    for row in 0..<core.count(&w.pieces) {
        shown,_:=core.get(&w.meshes,core.entity_at(&w.pieces,row))
        testing.expect_value(t,shown.material,base.Asset_Id{1,2})
    }
    core.edit(&w.splines,e).count=1
    step(&w,assets,&problems)
    testing.expect(t,problems.count==1 && core.count(&w.pieces)==0 && !core.has(&w.elsewhere,e))
    core.edit(&w.splines,e).count=2
    test_world_settle(&w)
    stage:Spline_Mesh_World
    if !test_world_init(t,&stage) {return}
    defer test_world_destroy(&stage)
    history:core.Prediction_History
    if !testing.expect(t,core.prediction_init(&history,test_world_info(&w),1)) {return}
    defer core.prediction_destroy(&history)
    if !testing.expect(t,core.prediction_save(&history,0,test_world_ref(&w))) {return}
    step(&w,assets,&problems)
    testing.expect(t,core.count(&w.pieces)==15 && core.has(&w.elsewhere,e))
    hash:=core.world_state_hash(&w,test_world_info(&w))
    if !testing.expect(t,core.prediction_restore(&history,0,test_world_ref(&w),&stage)) {return}
    testing.expect_value(t,core.count(&w.pieces),0)
    step(&w,assets,&problems)
    testing.expect_value(t,core.count(&w.pieces),15)
    testing.expect_value(t,core.world_state_hash(&w,test_world_info(&w)),hash)
    core.remove(&w.lays,e)
    step(&w,assets,&problems)
    testing.expect(t,core.count(&w.pieces)==0 && !core.has(&w.elsewhere,e),"without it the entity draws its own mesh")
}
