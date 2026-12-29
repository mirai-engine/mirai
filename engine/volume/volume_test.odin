package volume

import "core:math"
import "core:math/linalg"
import "core:testing"
import "mirai:core"
import scene "mirai:engine/scene"
import "mirai:std/base"
import mm "mirai:std/math"
import "mirai:std/spatial"

@(private)
Level :: struct {value:f32,zone:Zone}

@(private="file")
mix_level :: proc(value:^Level,by:Level,weight:f32,add:bool) {mix_linear(&value.value,by.value,weight,add)}

@(private)
@(test_world)
Fixture :: struct {
    using world:Test_World,
    volumes:core.Table(Volume),
    worlds:core.Table(core.World_Transform),
    levels:core.Table(Level),
    parents:core.Table(core.Parent),
    sections:core.Table(scene.Scene_Reference),
    splines:core.Table(Spline),
    winds:core.Table(Wind),
}

@(private="file")
place :: proc(f:^Fixture,level:f32,v:Maybe(Volume),position:[3]f32={},scale:f32=1,zone:Zone={}) -> core.Entity {
    e:=core.create(&f.entities)
    core.add(&f.levels,e,Level{level,zone})
    if v,ok:=v.?;ok {core.add(&f.volumes,e,v)}
    core.add(&f.worlds,e,core.World_Transform{transform={position=position,rotation=1,scale=scale}})
    test_world_settle(f)
    return e
}

@(private="file")
where_of :: proc(f:^Fixture) -> Where {return {core.read(&f.volumes),core.read(&f.worlds),core.read(&f.parents),core.read(&f.sections),core.read(&f.splines)}}

@(private="file")
level_at :: proc(f:^Fixture,point:[3]f32) -> f32 {
    return at(where_of(f),core.read(&f.levels),point,Level{value=1},mix_level).value
}

// The level at a point through an index, as a library that asks at many
// points: the base where no bounded volume holds it.
@(private="file")
level_indexed :: proc(f:^Fixture,ix:^Index,point:[3]f32) -> f32 {
    levels:=&f.levels
    of :: proc(levels:^core.Table(Level),row:i32) -> Level {return core.at(levels,int(row))}
    h,_:=index_hits(ix,point)
    return combine(h,Level{value=1},levels,of,mix_level).value
}

// Without a Volume the value rules the world; a box replaces it inside and
// fades over its blend; a smaller box of the same priority goes on top.
// What the shapes make, and an Unbounded volume with extents is a problem once.
@(test)
the_shapes_are_as_their_constructors_say_and_a_world_volume_with_extents_is_reported :: proc(t:^testing.T) {
    testing.expect_value(t,box({1,2,3}),Volume{shape=.Box,extents={1,2,3}})
    testing.expect_value(t,sphere(4),Volume{shape=.Sphere,extents={4,0,0}})
    testing.expect_value(t,capsule(2,3),Volume{shape=.Capsule,extents={2,3,0}})
    testing.expect_value(t,cylinder(2,3),Volume{shape=.Cylinder,extents={2,3,0}})
    testing.expect_value(t,cone(2,3),Volume{shape=.Cone,extents={2,3,0}})
    testing.expect_value(t,cone(2,3,1),Volume{shape=.Cone,extents={2,3,1}})
    testing.expect_value(t,plane(),Volume{shape=.Plane})
    testing.expect_value(t,world(),Volume{})
    f:Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    check:Volume_Check
    problems:core.Problems
    place(&f,1,box({1,1,1}))
    volumes_check(core.read(&f.volumes),core.read(&f.splines),&check,&problems)
    testing.expect_value(t,problems.count,0)
    e:=place(&f,2,Volume{extents={4,4,4}})
    volumes_check(core.read(&f.volumes),core.read(&f.splines),&check,&problems)
    volumes_check(core.read(&f.volumes),core.read(&f.splines),&check,&problems)
    testing.expect(t,problems.count==1 && core.problem_find(&problems,e,"volume.unbounded_extents")!=nil && problems.entries[0].count==1)
    // An outline holds nothing until its entity has a loop of points.
    testing.expect_value(t,outline(4),Volume{shape=.Outline,extents={0,2,0}})
    lake:=place(&f,3,outline(4))
    volumes_check(core.read(&f.volumes),core.read(&f.splines),&check,&problems)
    testing.expect(t,core.problem_find(&problems,lake,"volume.outline")!=nil,"an outline without a Spline is reported")
    core.problems_clear(&problems)
    core.add(&f.splines,lake,Spline{count=3,points={0={position={0,0,0}},1={position={1,0,0}},2={position={0,0,1}}}})
    test_world_settle(&f)
    volumes_check(core.read(&f.volumes),core.read(&f.splines),&check,&problems)
    testing.expect(t,core.problem_find(&problems,lake,"volume.outline")==nil,"an outline with a loop of points is not reported")
}

@(test)
a_box_replaces_the_level_inside_and_fades_at_its_border :: proc(t:^testing.T) {
    f:Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    testing.expect_value(t,level_at(&f,{}),1)
    place(&f,2,nil)
    testing.expect_value(t,level_at(&f,{}),2)
    place(&f,10,box({4,4,4}),zone={blend=2})
    testing.expect_value(t,level_at(&f,{}),10)
    testing.expect_value(t,level_at(&f,{3,0,0}),6)
    testing.expect_value(t,level_at(&f,{5,0,0}),2)
    place(&f,20,Volume{shape=.Box,extents={1,1,1}})
    testing.expect_value(t,level_at(&f,{}),20)
    testing.expect_value(t,level_at(&f,{1.5,0,0}),10)
}

// A bounded volume under an unbounded one of higher priority stays under it;
// one that adds goes on top of what is below.
@(test)
priority_orders_bounded_and_unbounded_and_add_sums :: proc(t:^testing.T) {
    f:Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    place(&f,5,Volume{shape=.Sphere,extents={2,0,0}})
    place(&f,3,Volume{shape=.Unbounded},zone={priority=1})
    testing.expect_value(t,level_at(&f,{}),3)
    testing.expect_value(t,level_at(&f,{10,0,0}),3)
    place(&f,4,sphere(1),scale=2,zone={priority=2,mode=.Add})
    testing.expect_value(t,level_at(&f,{1.5,0,0}),7)
    testing.expect_value(t,level_at(&f,{2.5,0,0}),3)
}

// An unbounded volume of a section rules in the box of the section, and
// nowhere while that box has no size.
@(test)
an_unbounded_volume_of_a_section_rules_in_its_box :: proc(t:^testing.T) {
    f:Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    section:=core.create(&f.entities)
    core.add(&f.worlds,section,core.World_Transform{transform={position={100,0,0},rotation=1,scale=1}})
    core.add(&f.sections,section,scene.Scene_Reference{extents={10,10,10}})
    test_world_settle(&f)
    e:=place(&f,9,world())
    core.add(&f.parents,e,core.Parent{entity=section})
    test_world_settle(&f)
    testing.expect_value(t,level_at(&f,{100,0,0}),9)
    testing.expect_value(t,level_at(&f,{0,0,0}),1)
    core.edit(&f.sections,section).extents={}
    testing.expect_value(t,level_at(&f,{100,0,0}),1)
}

// Overlapping volumes of several priorities give through the index what
// they give gathered one by one, at points inside, across borders and
// outside; a turned box is found where it is, not where its axes would be.
@(test)
the_index_finds_overlapping_volumes_by_priority_as_a_pass_over_them :: proc(t:^testing.T) {
    f:Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    ix:Index;defer index_destroy(&ix)
    place(&f,2,nil)
    place(&f,3,Volume{shape=.Unbounded},zone={priority=5,mode=.Add})
    place(&f,10,box({4,4,4}),zone={blend=2})
    place(&f,20,Volume{shape=.Box,extents={1,1,1}},position={1,0,0})
    place(&f,40,sphere(3),position={20,0,0},zone={priority=7})
    place(&f,15,capsule(2,4),position={0,30,0},zone={priority=2,blend=1})
    place(&f,25,cylinder(3,1),position={0,33,0},zone={priority=3})
    place(&f,35,cone(3,2),position={-60,0,0},zone={priority=4,blend=0.5})
    place(&f,-6,sphere(2),position={21,0,0},zone={priority=6,mode=.Add,blend=1})
    turned:=place(&f,7,box({10,1,1}),position={-30,0,0},zone={priority=1})
    core.edit(&f.worlds,turned).rotation=mm.quat_axis_angle({0,0,1},mm.PI/2)
    // A sea under y=-50, and a wall: everything beyond x=60.
    place(&f,90,plane(),position={0,-50,0},zone={blend=10,priority=8})
    wall:=place(&f,70,plane(),position={60,0,0},zone={priority=9})
    core.edit(&f.worlds,wall).rotation=mm.quat_axis_angle({0,0,1},mm.PI/2)
    changed,ok:=index_update(&ix,where_of(&f),core.read(&f.levels))
    testing.expect(t,changed && ok)
    points:=[?][3]f32{{},{0.5,0,0},{1.5,0,0},{3,0,0},{4.5,0,0},{19,0,0},{21,0,0},{22.5,0,0},{24,0,0},{-30,8,0},{-38,0,0},{100,100,100},{0,-55,0},{-500,-70,900},{61,-70,0},{0,25,0},{1.5,24.6,0},{0,33.5,2.5},{2.9,31,0},{-60,0,0},{-61.3,0,0},{-60,1.9,0},{-58,1,0}}
    for p in points {
        testing.expectf(t,level_indexed(&f,&ix,p)==level_at(&f,p),"at %v: %v indexed, %v gathered",p,level_indexed(&f,&ix,p),level_at(&f,p))
    }
    testing.expect_value(t,level_indexed(&f,&ix,{-30,8,0}),f32(10))
    testing.expect_value(t,level_indexed(&f,&ix,{-38,0,0}),f32(5))
    testing.expect_value(t,level_indexed(&f,&ix,{-60,-1,0}),f32(38))
    testing.expect_value(t,level_indexed(&f,&ix,{-500,-70,900}),f32(90))
    testing.expect_value(t,level_indexed(&f,&ix,{61,-70,0}),f32(70))
    testing.expect(t,index_bounded(&ix))
}

// The index is made again only when a volume, a value or one of their places
// changes; something else that moves leaves it as it was. Without bounded
// volumes every point gets the unbounded ones alone: the value combined once.
@(test)
the_index_is_made_again_only_when_its_volumes_change :: proc(t:^testing.T) {
    f:Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    ix:Index;defer index_destroy(&ix)
    update :: proc(f:^Fixture,ix:^Index) -> bool {
        changed,_:=index_update(ix,where_of(f),core.read(&f.levels))
        return changed
    }
    place(&f,2,nil)
    place(&f,4,Volume{shape=.Unbounded},zone={priority=1,mode=.Add})
    testing.expect(t,update(&f,&ix))
    testing.expect(t,!update(&f,&ix),"nothing changed")
    for p in ([?][3]f32{{},{1000,-50,3},{-7,7,7}}) {
        h,bounded:=index_hits(&ix,p)
        testing.expect(t,!bounded && h.count==2,"without bounded volumes a point has the unbounded ones")
    }
    testing.expect_value(t,level_indexed(&f,&ix,{5,5,5}),f32(6))

    other:=core.create(&f.entities)
    core.add(&f.worlds,other,core.World_Transform{transform={rotation=1,scale=1}})
    test_world_settle(&f)
    core.edit(&f.worlds,other).position={3,0,0}
    testing.expect(t,!update(&f,&ix),"what moves is not one of its volumes")
    zone:=place(&f,10,box({1,1,1}),zone={priority=2})
    testing.expect(t,update(&f,&ix),"a volume came")
    testing.expect_value(t,level_indexed(&f,&ix,{}),f32(10))
    core.edit(&f.worlds,zone).position={5,0,0}
    testing.expect(t,update(&f,&ix),"a volume moved")
    testing.expect_value(t,level_indexed(&f,&ix,{}),f32(6))
    testing.expect_value(t,level_indexed(&f,&ix,{5,0,0}),f32(10))
}

// The one test of what a region holds and what it meets, by shape: a point
// inside at its depth and its weight, a point outside, a box of the world that
// touches it and one that does not; turned, scaled and mirrored as its entity.
@(test)
each_shape_holds_the_points_inside_it_and_meets_the_boxes_that_touch_it :: proc(t:^testing.T) {
    quarter:=mm.quat_axis_angle({0,0,1},mm.PI/2)
    eighth:=mm.quat_axis_angle({0,0,1},mm.PI/4)
    Case :: struct {
        name:string,
        v:Volume,
        pose:mm.Transform,
        inside:[3]f32,
        depth,weight:f32, // of inside
        outside:[3]f32,
        meets,misses:spatial.Aabb,
        blend:f32,
    }
    cases:=[?]Case{
        {"a box",box({1,2,3}),{position={10,0,0},rotation=1,scale=1},{10.5,0,0},0.5,1,{11.5,0,0},{{11,-1,-1},{12,1,1}},{{11.1,-1,-1},{12,1,1}},0},
        // Along the diagonal of x and y: a box of the world beside the diagonal is in its bounds and not in it.
        {"a turned box",box({10,1,1}),{position={},rotation=eighth,scale=1},{5,5,0},1,0.5,{5,-5,0},{{5,5,-0.5},{6,6,0.5}},{{5,-6,-0.5},{6,-5,0.5}},2},
        {"a scaled box",box({1,1,1}),{position={},rotation=quarter,scale={8,1,1}},{0,7,0},1,1,{7,0,0},{{-0.5,7.5,-0.5},{0.5,9,0.5}},{{1.5,7.5,-0.5},{2,9,0.5}},0},
        {"a mirrored box",box({1,1,1}),{position={2,0,0},rotation=1,scale={-2,1,1}},{3.5,0,0},0.5,1,{4.5,0,0},{{4,0,0},{5,0.5,0.5}},{{4.1,0,0},{5,0.5,0.5}},0},
        // Its radius is scaled by the largest axis.
        {"a sphere",sphere(2),{position={},rotation=1,scale={1,3,1}},{0,0,4},2,0.5,{0,0,6.5},{{6,-1,-1},{7,1,1}},{{5,5,5},{6,6,6}},4},
        // 2 wide at y=-2 to a tip at y=2: its side is 2/sqrt(5) from its middle.
        {"a cone",cone(2,2),{position={},rotation=1,scale=1},{0,0,0},0.894427,0.447214,{1.5,0,0},{{0.9,-0.1,-0.1},{2,0.1,0.1}},{{1.1,0,-0.1},{2,1,0.1}},2},
        // Its bottom, 1 wide, is up, and its top, 3 wide, down.
        {"a mirrored cut cone",cone(1,2,3),{position={},rotation=1,scale={1,-1,1}},{2.5,-1.5,0},0.223607,0.5,{2.5,1.5,0},{{2.5,-1.9,-0.1},{4,-1,0.1}},{{2.5,0.5,-0.1},{4,2,0.1}},0.447214},
        // Along -X, tip at x=-4, as wide as its largest scale across.
        {"a turned scaled cone",cone(1,2),{position={},rotation=quarter,scale={1,2,3}},{3,0,0},1,1,{-3.5,0,1},{{3,2,-0.5},{5,3,0.5}},{{-4,1,-0.5},{-2,3,0.5}},0},
        {"a plane",plane(),{position={0,3,0},rotation=1,scale=1},{100,1,-100},2,0.5,{0,3.5,0},{{0,3,0},{1,4,1}},{{0,3.1,0},{1,4,1}},4},
        // Its up is -X: under it is +X of x=1.
        {"a turned plane",plane(),{position={1,0,0},rotation=quarter,scale=1},{3,50,0},2,1,{0,0,0},{{0,0,0},{1.5,1,1}},{{-1,0,0},{0.5,1,1}},0},
    }
    check :: proc(t:^testing.T,c:Case,outline:[]mm.Path_Point=nil) {
        testing.expectf(t,abs(depth(c.v,c.pose,c.inside,outline)-c.depth)<1e-4,"%s: %v is %v deep, not %v",c.name,c.inside,depth(c.v,c.pose,c.inside,outline),c.depth)
        testing.expectf(t,abs(weight(c.v,c.pose,c.inside,c.blend,outline)-c.weight)<1e-4,"%s: %v weighs %v, not %v",c.name,c.inside,weight(c.v,c.pose,c.inside,c.blend,outline),c.weight)
        testing.expectf(t,holds(c.v,c.pose,c.inside,outline) && !holds(c.v,c.pose,c.outside,outline) && weight(c.v,c.pose,c.outside,0,outline)==0,"%s: holds %v and not %v",c.name,c.inside,c.outside)
        testing.expectf(t,overlaps(c.v,c.pose,c.meets,outline) && !overlaps(c.v,c.pose,c.misses,outline),"%s: meets %v and not %v",c.name,c.meets,c.misses)
        testing.expectf(t,valid(c.v,c.pose,outline),"%s is valid",c.name)
        // What it holds and what it meets are in its bounds.
        b:=bounds(c.v,c.pose,outline)
        testing.expectf(t,mm.aabb_overlaps(b,{c.inside,c.inside}) && mm.aabb_overlaps(b,c.meets),"%s: its bounds %v leave out what it holds",c.name,b)
        // The shader weighs it as the processor does.
        if outline!=nil || c.v.shape==.Cone {return}
        testing.expectf(t,abs(gpu_weight(gpu_volume(c.v,c.pose,{blend=c.blend}),c.inside)-c.weight)<1e-4 && gpu_weight(gpu_volume(c.v,c.pose,{blend=c.blend}),c.outside)==0,"%s: the shader weighs %v at %v",c.name,gpu_weight(gpu_volume(c.v,c.pose,{blend=c.blend}),c.inside),c.inside)
    }
    for c in cases {check(t,c)}
    // An L whose notch is the square from 2 to 4 on x and z: the notch and a box in it are inside its
    // bounds and not in it; its height is 2.
    l:=[6]mm.Path_Point{{position={0,0,0}},{position={4,0,0}},{position={4,0,2}},{position={2,0,2}},{position={2,0,4}},{position={0,0,4}}}
    check(t,{"an outline",outline(2),{position={10,0,0},rotation=1,scale=1},{11,0,1},1,1,{13,0,3},{{13.5,-0.5,0.5},{15,0.5,1}},{{12.5,-0.5,2.5},{13.5,0.5,3.5}},1},l[:])
    check(t,{"a turned scaled outline",outline(2),{position={},rotation=mm.quat_axis_angle({0,1,0},mm.PI/2),scale={2,1,2}},{2,0,-2},1,0.5,{6,0,-6},{{7.5,-0.5,-1},{9,0.5,0}},{{5,-0.5,-7},{7,0.5,-5}},2},l[:])
    testing.expect(t,!valid(outline(2),mm.TRANSFORM_IDENTITY,l[:2]) && !valid(outline(0),mm.TRANSFORM_IDENTITY,l[:]) && !holds(outline(2),mm.TRANSFORM_IDENTITY,{1,0,1}),"an outline of two points, of no height or without its points holds nothing")
    all:=spatial.Aabb{{-5,-5,-5},{5,5,5}}
    testing.expect(t,holds(world(),mm.TRANSFORM_IDENTITY,{1e30,-1e30,0}) && overlaps(world(),mm.TRANSFORM_IDENTITY,all) && valid(world(),mm.TRANSFORM_IDENTITY))
    testing.expect_value(t,weight(world(),mm.TRANSFORM_IDENTITY,{1,2,3}),f32(1))
}

// volume.slang volume_weight, on the processor.
@(private="file")
gpu_weight :: proc(g:Gpu_Volume,p:[3]f32) -> f32 {
    if g.kind.x==0 {return 1}
    local:[3]f32
    for row,i in g.to_local {local[i]=row.x*p.x+row.y*p.y+row.z*p.z+row.w}
    d:f32
    switch g.kind.x {
    case 1: d=min(g.shape.x-abs(local.x),g.shape.y-abs(local.y),g.shape.z-abs(local.z))
    case 2: d=g.shape.x-linalg.length(local)
    case 3: d=-local.y
    case:   d=-1
    }
    if d<0 {return 0}
    return g.shape.w>0?min(d/g.shape.w,1):1
}

// A size, a pose, a point or a box that is not a number, a size below zero
// and a shape that is none hold nothing, meet nothing and are not valid; no
// value makes them crash.
@(test)
a_hostile_volume_holds_and_meets_nothing :: proc(t:^testing.T) {
    nan:=f32(0)
    nan/=nan
    inf:=max(f32)*2
    still:=mm.TRANSFORM_IDENTITY
    Case :: struct {name:string,v:Volume,pose:mm.Transform}
    cases:=[?]Case{
        {"a box of an extent that is not a number",box({nan,1,1}),still},
        {"a box of a negative extent",box({1,-1,1}),still},
        {"a sphere of a radius that is not a number",sphere(nan),still},
        {"a sphere of a negative radius",sphere(-2),still},
        {"a box at a place that is not a number",box({1,1,1}),{position={nan,0,0},rotation=1,scale=1}},
        {"a sphere at a place that is not a number",sphere(1),{position={0,nan,0},rotation=1,scale=1}},
        {"a cone of a radius that is not a number",cone(nan,1),still},
        {"a cone of a top that is not a number",cone(1,1,nan),still},
        {"a cone of a negative radius",cone(-1,1,1),still},
        {"a cone of a negative top",cone(1,1,-1),still},
        {"a cone of no radius",cone(0,1),still},
        {"a cone of no height",cone(1,0),still},
        {"a cone at a place that is not a number",cone(1,1),{position={nan,0,0},rotation=1,scale=1}},
        {"a cone of a radius without end",cone(inf,1),still},
        {"a plane at a place that is not a number",plane(),{position={0,nan,0},rotation=1,scale=1}},
        {"a box of a turn that is not a number",box({1,1,1}),{rotation=quaternion(w=nan,x=0,y=0,z=0),scale=1}},
        {"a plane of a turn that is not a number",plane(),{rotation=quaternion(w=nan,x=nan,y=nan,z=nan),scale=1}},
        {"a box of a scale that is not a number",box({1,1,1}),{rotation=1,scale={nan,1,1}}},
        {"a box of no size by a scale without end",box({0,1,1}),{rotation=1,scale={inf,1,1}}},
        {"a shape that is none",Volume{shape=Volume_Shape(200),extents={1,1,1}},still},
    }
    points:=[?][3]f32{{},{0.5,-0.5,0.25},{0,-3,0},{nan,0,0},{inf,-inf,0}}
    boxes:=[?]spatial.Aabb{{{-1,-1,-1},{1,1,1}},{{-inf,-inf,-inf},{inf,inf,inf}},{{nan,0,0},{1,1,1}},{{1,1,1},{-1,-1,-1}}}
    for c in cases {
        testing.expectf(t,!valid(c.v,c.pose),"%s is valid",c.name)
        for p in points {
            testing.expectf(t,weight(c.v,c.pose,p)==0 && !holds(c.v,c.pose,p),"%s holds %v",c.name,p)
        }
        for b in boxes {testing.expectf(t,!overlaps(c.v,c.pose,b),"%s meets %v",c.name,b)}
        _=size(c.v,c.pose)
        _=bounds(c.v,c.pose)
        _=gpu_volume(c.v,c.pose,{})
    }
    // A sound volume holds no point and meets no box that is not a number.
    for v in ([?]Volume{box({1,1,1}),sphere(1),cone(1,1),plane(),world()}) {
        testing.expect(t,v.shape==.Unbounded || !holds(v,still,{nan,nan,nan}))
        testing.expect(t,!overlaps(v,still,{{nan,0,0},{1,1,1}}) && !overlaps(v,still,{{1,1,1},{-1,-1,-1}}))
    }
    // No size is not valid either, and a blend that is not a number or below zero leaves the weight whole.
    for v in ([?]Volume{box({0,1,1}),sphere(0)}) {testing.expectf(t,!valid(v,still),"%v is valid",v)}
    for blend in ([?]f32{nan,-1}) {testing.expect_value(t,weight(box({1,1,1}),still,{},blend),f32(1))}
    // An index of hostile volumes is made, and its points are not in them.
    f:Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    ix:Index;defer index_destroy(&ix)
    for c in cases {
        e:=place(&f,50,c.v)
        core.edit(&f.worlds,e).transform=c.pose
    }
    _,ok:=index_update(&ix,where_of(&f),core.read(&f.levels))
    testing.expect(t,ok)
    for p in points[:3] {testing.expectf(t,level_indexed(&f,&ix,p)==1 && level_at(&f,p)==1,"a hostile volume rules at %v",p)}
}

// Far from the centre of the world, a volume for a shader whose places are
// relative to the origin of the renderer finds the place of a point in it as
// the world does, and the winds move with it.
@(test)
a_volume_relative_to_the_origin_keeps_where_it_is :: proc(t:^testing.T) {
    pose:=mm.Transform{position={20000.5,3,-15000.25},rotation=mm.quat_axis_angle({0,1,0},0.7),scale=1}
    g:=gpu_volume(box({2,1,3}),pose,{})
    origin:=[3]f32{20480,0,-14336}
    relative:=gpu_volume_relative(g,origin)
    local_of :: proc(g:Gpu_Volume,p:[3]f64) -> (local:[3]f64) {
        for row,i in g.to_local {local[i]=f64(row.x)*p.x+f64(row.y)*p.y+f64(row.z)*p.z+f64(row.w)}
        return
    }
    point:=[3]f64{20001.25,3.5,-15001}
    want:=local_of(g,point)
    got:=local_of(relative,point-[3]f64{f64(origin.x),f64(origin.y),f64(origin.z)})
    for axis in 0..<3 {testing.expectf(t,abs(got[axis]-want[axis])<1e-3,"axis %d: %v from the origin, %v from the world",axis,got[axis],want[axis])}
    winds:Gpu_Wind
    winds.count.x,winds.volumes[0],winds.volumes[1]=1,g,g
    moved:=gpu_wind_relative(winds,origin)
    testing.expect(t,moved.volumes[0]==relative && moved.volumes[1]==g,"the winds the frame has move, and only them")
}

// A spline samples only from 2 to SPLINE_POINTS finite points with a width; a
// sample lies on the ground under it, or where it is without ground, raised by
// its height.
@(test)
a_spline_samples_only_valid_points_and_lies_on_the_ground :: proc(t:^testing.T) {
    nan:=f32(0);nan=nan/nan
    Case :: struct {name:string,spline:Spline,samples:bool}
    bad_width,bad_point,bad_height,bad_tangent,too_many:=SPLINE_DEFAULT,SPLINE_DEFAULT,SPLINE_DEFAULT,SPLINE_DEFAULT,SPLINE_DEFAULT
    bad_width.points[1].width=0
    bad_point.points[0].position.x=nan
    bad_height.points[1].height=max(f32)
    bad_tangent.points[1].arrive.y=nan
    too_many.count=SPLINE_POINTS+1
    for c in ([]Case{
        {"two points",SPLINE_DEFAULT,true},{"none",{},false},{"one",{count=1,points={0={position={0,0,0},width=1}}},false},
        {"no width",bad_width,false},{"not a number",bad_point,false},{"too high",bad_height,false},{"a tangent not a number",bad_tangent,false},{"too many",too_many,false},
    }) {
        s:=c.spline
        out:[32]mm.Path_Point
        testing.expectf(t,(spline_sample(&s,1,out[:])>0)==c.samples,"%s",c.name)
        _,reaches:=spline_reach(&s,{scale={1,1,1},rotation=mm.QUAT_IDENTITY})
        testing.expectf(t,reaches==c.samples,"%s: its reach",c.name)
    }
    // Its reach holds every sample of its curve with its width, at any height, also where a tangent given carries it.
    curve:=Spline{count=4,points={0={position={0,0,0},width=2},1={position={6,0,-4},width=1,tangent=.Broken,leave={40,5,0}},2={position={0,0,-8},width=1},3={position={6,0,-12},width=4}}}
    turned:=mm.Transform{{10,-3,5},mm.quat_axis_angle({0,1,0},0.7),{2,1,2}}
    reach,_:=spline_reach(&curve,turned)
    out:[256]mm.Path_Point
    for p in out[:spline_sample(&curve,0.05,out[:])] {
        for side in ([2]f32{-0.5,0.5}) {
            at:=mm.transform_point(turned,p.position+{p.width*side,0,0})
            testing.expectf(t,mm.aabb_contains_point(reach,at+{0,1e6,0}) && mm.aabb_contains_point(reach,at-{0,1e6,0}),"%v is out of %v",at,reach)
        }
    }
    place:=mm.Transform{{1,2,3},mm.QUAT_IDENTITY,{1,1,1}}
    testing.expect_value(t,spline_lay({},place,{0,5,0},0.5),[3]f32{1,7.5,3})
    flat :: proc(user:rawptr,origins:[][3]f32,down:[3]f32,hits:[]core.Ground_Hit,found:[]core.Ground_Found) {
        for origin,k in origins {hits[k],found[k]={point={origin.x,-1,origin.z}},.Ground}
    }
    testing.expect_value(t,spline_lay({probe=flat},place,{0,5,0},0.5),[3]f32{1,-0.5,3})
}

// The key of the curve nearest a point of the world: along a span, at the
// ends beyond them, at each point of a turned and scaled curve, and none for
// a spline that does not sample or a point or a place that is not finite.
@(test)
a_spline_finds_where_its_curve_passes_nearest_a_point :: proc(t:^testing.T) {
    nan:=f32(0);nan=nan/nan
    moved:=mm.Transform{{10,0,0},mm.QUAT_IDENTITY,{1,1,1}}
    turned:=mm.Transform{{10,-3,5},mm.quat_axis_angle({0,1,0},0.7),{2,1,2}}
    curve:=Spline{count=4,points={0={position={0,0,0},width=2},1={position={6,0,-4},width=1},2={position={0,0,-8},width=1},3={position={6,0,-12},width=4}}}
    // Folded far out of the straight between its points, which a few straight pieces would cut.
    folded:=Spline{count=2,points={0={width=1,tangent=.Broken,leave={120,0,0}},1={position={1,0,2},width=1,tangent=.Broken,arrive={120,0,0}}}}
    on :: proc(s:^Spline,t:f32) -> [3]f32 {at,_:=mm.path_at(s.points[:s.count],0,t);return at.position}
    Case :: struct {name:string,spline:Spline,place:mm.Transform,point:[3]f32,key:f32,found:bool}
    for c in ([]Case{
        {"along",SPLINE_DEFAULT,moved,{10,5,-3},0.25,true},
        {"before the first",SPLINE_DEFAULT,moved,{10,0,4},0,true},
        {"after the last",SPLINE_DEFAULT,moved,{9,0,-30},1,true},
        {"a point of a turned curve",curve,turned,mm.transform_point(turned,curve.points[2].position)+{0,2,0},2,true},
        {"the last of a turned curve",curve,turned,mm.transform_point(turned,curve.points[3].position),3,true},
        {"the first fold",folded,turned,mm.transform_point(turned,on(&folded,0.19)),0.19,true},
        {"the way back",folded,turned,mm.transform_point(turned,on(&folded,0.55)),0.55,true},
        {"the last fold",folded,turned,mm.transform_point(turned,on(&folded,0.81)),0.81,true},
        {"one point",{count=1,points={0={width=1}}},moved,{},0,false},
        {"too many",{count=SPLINE_POINTS+1},moved,{},0,false},
        {"a point not a number",SPLINE_DEFAULT,moved,{nan,0,0},0,false},
        {"a point too far",SPLINE_DEFAULT,moved,{max(f32),max(f32),0},0,false},
        {"a place not a number",SPLINE_DEFAULT,{{nan,0,0},mm.QUAT_IDENTITY,{1,1,1}},{},0,false},
    }) {
        s:=c.spline
        key,found:=spline_nearest(&s,c.place,c.point)
        testing.expectf(t,found==c.found && (!found || abs(key-c.key)<0.01),"%s: %v %v",c.name,key,found)
    }
}

@(test)
a_pose_change_only_invalidates_the_mix_for_a_value_or_section :: proc(t:^testing.T) {
    f:Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    region:=place(&f,1,box({1,1,1}))
    section,other:=core.create(&f.entities),core.create(&f.entities)
    core.add(&f.sections,section,scene.Scene_Reference{})
    core.add(&f.worlds,section,core.World_Transform{})
    core.add(&f.worlds,other,core.World_Transform{})
    test_world_settle(&f)

    seen:core.Seen
    _=poses_changed(&f.worlds,&f.levels,&f.sections,&seen)
    testing.expect(t,!poses_changed(&f.worlds,&f.levels,&f.sections,&seen))
    core.edit(&f.worlds,other).position.x=1
    without_sections:=seen
    none:^core.Table(scene.Scene_Reference)
    testing.expect(t,!poses_changed(&f.worlds,&f.levels,none,&without_sections))
    testing.expect(t,!poses_changed(&f.worlds,&f.levels,&f.sections,&seen))
    for e in ([2]core.Entity{region,section}) {
        core.edit(&f.worlds,e).position.x=1
        testing.expect(t,poses_changed(&f.worlds,&f.levels,&f.sections,&seen))
    }
}

// A capsule and a cylinder along the up of their entity, whatever turns and
// scales it: across they take the larger of the two scales, along it its own.
@(test)
a_capsule_and_a_cylinder_hold_their_points_wherever_they_lie :: proc(t:^testing.T) {
    lying:=mm.quat_axis_angle({0,0,1},mm.PI/2) // its up along -x
    nan:=f32(0);nan=nan/nan
    Case :: struct {name:string,v:Volume,pose:mm.Transform,at:[3]f32,depth:f32}
    for c in ([]Case{
        {"the middle of a capsule",capsule(2,3),{{},1,1},{0,0,0},2},
        {"in its straight part",capsule(2,3),{{},1,1},{1.5,2.9,0},0.5},
        {"in its round end",capsule(2,3),{{},1,1},{0,4.5,0},0.5},
        {"at the tip of it",capsule(2,3),{{},1,1},{0,5,0},0},
        {"past it, off its axis",capsule(2,3),{{},1,1},{3,7,0},2-5},
        {"beside it",capsule(2,3),{{},1,1},{0,1,6},-4},
        {"a capsule without a straight part",capsule(2,0),{{},1,1},{0,1.5,0},0.5},
        {"the middle of a cylinder",cylinder(4,1),{{},1,1},{0,0,0},1},
        {"nearer to its side",cylinder(4,3),{{},1,1},{3.5,0,0},0.5},
        {"nearer to its end",cylinder(4,3),{{},1,1},{0,-2.75,1},0.25},
        {"in the corner its box holds and it does not",cylinder(4,3),{{},1,1},{3,0,3},4-4.2426405},
        {"over its end",cylinder(4,3),{{},1,1},{0,5,0},-2},
        {"lying and moved",capsule(2,3),{{10,0,0},lying,1},{14.5,0,0},0.5},
        {"lying, over it",cylinder(2,3),{{10,0,0},lying,1},{10,2.5,0},-0.5},
        {"scaled",cylinder(1,1),{{},1,{2,-3,4}},{3.5,0,0},0.5},
        {"scaled along",capsule(1,1),{{},1,{1,3,1}},{0,3.75,0},0.25},
        {"a point that is no number",cylinder(1,1),mm.TRANSFORM_IDENTITY,{nan,0,0},-max(f32)},
        {"a size that is no number",capsule(nan,1),mm.TRANSFORM_IDENTITY,{},-max(f32)},
    }) {
        d:=depth(c.v,c.pose,c.at)
        testing.expectf(t,abs(d-c.depth)<1e-4,"%s: %v deep, not %v",c.name,d,c.depth)
        testing.expect(t,holds(c.v,c.pose,c.at)==(d>=0),c.name)
        testing.expectf(t,abs(weight(c.v,c.pose,c.at,2)-clamp(d/2,0,1))<1e-5,"%s: its weight over a blend of 2",c.name)
        if c.depth==c.depth && c.depth> -1e30 {
            g:=gpu_volume(c.v,c.pose,{blend=2})
            testing.expectf(t,abs(gpu_volume_weight(g,c.at)-clamp(d/2,0,1))<1e-4,"%s: the GPU weighs it %v",c.name,gpu_volume_weight(g,c.at))
        }
    }
    for c in ([]struct{v:Volume,scale:[3]f32,ok:bool}{
        {capsule(2,3),1,true},{capsule(2,0),1,true},{capsule(0,3),1,false},{capsule(2,-1),1,false},{capsule(2,3),{0,1,0},false},
        {cylinder(2,3),1,true},{cylinder(2,0),1,false},{cylinder(2,3),{1,0,1},false},{cylinder(nan,3),1,false},{capsule(2,nan),1,false},
    }) {testing.expectf(t,valid(c.v,{{},1,c.scale})==c.ok,"%v scaled by %v",c.v,c.scale)}
    testing.expect(t,abs(size(capsule(1,2),mm.TRANSFORM_IDENTITY)-mm.PI*(4+4.0/3))<1e-4 && abs(size(cylinder(2,3),mm.TRANSFORM_IDENTITY)-mm.PI*24)<1e-3)
}

// The box of the world of a round volume holds all of it and no more, and a
// box of the world meets it when some point of that box is in it.
@(test)
round_volumes_know_their_box_and_the_boxes_they_meet :: proc(t:^testing.T) {
    rng:=base.rng_make(7)
    unit :: proc(rng:^base.Rng) -> f32 {return f32(base.rng_u32(rng)>>8)/f32(1<<23)-1}
    met,missed:=0,0
    for round in 0..<300 {
        v:=round%3==0?sphere(1.5):round%3==1?capsule(1+0.5*unit(&rng),2+unit(&rng)):cylinder(1.5+unit(&rng),1.5+unit(&rng))
        pose:=mm.Transform{{unit(&rng),unit(&rng),unit(&rng)},linalg.normalize(quaternion(x=unit(&rng),y=unit(&rng),z=unit(&rng),w=unit(&rng)+0.01)),1}
        around:=bounds(v,pose)
        reached:=spatial.Aabb{pose.position,pose.position}
        N :: 24
        for i in 0..=N {
            for k in 0..=N {
                for j in 0..=N {
                    p:=around.min+(around.max-around.min)*[3]f32{f32(i),f32(j),f32(k)}/N
                    if holds(v,pose,p) {reached={linalg.min(reached.min,p),linalg.max(reached.max,p)}}
                }
            }
        }
        step:=(around.max-around.min)/N
        for axis in 0..<3 {
            testing.expectf(t,reached.min[axis]<=around.min[axis]+6*step[axis] && reached.max[axis]>=around.max[axis]-6*step[axis],"%v: its box %v past what it holds, %v",v,around,reached)
            // A little farther out on each side it holds nothing.
            for side in ([2]f32{-1,1}) {
                for a in 0..=N {
                    for b in 0..=N {
                        p:[3]f32
                        p[axis]=(side<0?around.min[axis]:around.max[axis])+side*1e-3
                        u,w:=(axis+1)%3,(axis+2)%3
                        p[u],p[w]=around.min[u]+step[u]*f32(a),around.min[w]+step[w]*f32(b)
                        testing.expectf(t,!holds(v,pose,p),"%v out of its box at %v",v,p)
                    }
                }
            }
        }
        middle,half:=3.5*[3]f32{unit(&rng),unit(&rng),unit(&rng)},[3]f32{1.01+unit(&rng),1.01+unit(&rng),1.01+unit(&rng)}
        box:=spatial.Aabb{middle-half,middle+half}
        nearest:=-max(f32)
        for i in 0..=N {
            for j in 0..=N {
                for k in 0..=N {nearest=max(nearest,depth(v,pose,box.min+(box.max-box.min)*[3]f32{f32(i),f32(j),f32(k)}/N))}
            }
        }
        meets:=overlaps(v,pose,box)
        if nearest>=0 {testing.expectf(t,meets,"%v at %v holds a point of %v",v,pose,box)}
        // The samples of the box are this far apart at most.
        if nearest< -0.5*linalg.length(box.max-box.min)/N*1.5 {testing.expectf(t,!meets,"%v at %v is %v from %v",v,pose,-nearest,box)}
        if meets {met+=1} else {missed+=1}
    }
    testing.expectf(t,met>60 && missed>60,"%d met and %d missed",met,missed)
    // Beside the round side of a silo its box is met and it is not.
    corner:=spatial.Aabb{{3,-1,3},{4,1,4}}
    testing.expect(t,overlaps(box({4,3,4}),mm.TRANSFORM_IDENTITY,corner) && !overlaps(cylinder(4,3),mm.TRANSFORM_IDENTITY,corner) && !overlaps(capsule(4,3),mm.TRANSFORM_IDENTITY,corner))
    testing.expect(t,overlaps(cylinder(4,3),mm.TRANSFORM_IDENTITY,{{0,3,0},{1,5,1}}),"touching its end")
}

// What the shaders get of a round volume: half its box in metres, with the
// round ends of a capsule, its blend, and rows without its scale.
@(test)
round_volumes_go_to_the_shaders_by_their_box :: proc(t:^testing.T) {
    pose:=mm.Transform{{5,-2,1},mm.quat_axis_angle({1,0,0},0.7),{2,3,1}}
    for c in ([]struct{v:Volume,kind:u32,shape:[3]f32}{
        {sphere(1),2,{3,3,3}},
        {capsule(1,2),5,{2,8,2}},
        {cylinder(1,2),6,{2,6,2}},
    }) {
        g:=gpu_volume(c.v,pose,{blend=0.5,mode=.Add})
        testing.expectf(t,g.kind=={c.kind,1,0,0} && linalg.length(g.shape.xyz-c.shape)<1e-5 && g.shape.w==0.5,"%v: %v",c.v.shape,g)
        for row in g.to_local {testing.expect(t,abs(linalg.length(row.xyz)-1)<1e-5)}
        moved:=gpu_volume_relative(g,{1024,0,-2048})
        testing.expect(t,abs(gpu_volume_depth(moved,pose.position-{1024,0,-2048})-min(c.shape.x,c.shape.y))<1e-3)
    }
    // They have no cone: it weighs nothing there.
    g:=gpu_volume(cone(1,2),pose,{blend=0.5})
    testing.expect(t,g.kind.x==VOLUME_NONE && gpu_volume_weight(g,pose.position)==0)
    testing.expect_value(t,u32(VOLUME_NONE),u32(8)) // shape_interval.slang SHAPE_NONE
}

// A Wind in a shape the shaders do not weigh says so, once for all that ask for it; one in the others does not.
@(test)
a_wind_in_a_shape_the_shaders_do_not_weigh_is_reported :: proc(t:^testing.T) {
    f:Fixture
    if !test_world_init(t,&f) {return}
    defer test_world_destroy(&f)
    shapes:=[?]Volume{world(),box(1),sphere(1),capsule(1,2),cylinder(1,2),plane(),cone(1,2)}
    winds:[len(shapes)]core.Entity
    for v,i in shapes {
        winds[i]=place(&f,0,v)
        core.add(&f.winds,winds[i],WIND_DEFAULT)
    }
    test_world_settle(&f)
    problems:core.Problems
    for _ in 0..<2 {
        g:=gpu_wind(core.read(&f.winds),where_of(&f),&problems)
        testing.expect_value(t,g.count.x,u32(len(shapes)))
    }
    testing.expect_value(t,problems.count,1)
    testing.expect(t,core.problem_find(&problems,winds[len(shapes)-1],"wind.volume")!=nil)
}

// The outlines a view takes move together into its own points, and one
// without room there holds nothing.
@(test)
the_outlines_of_a_view_keep_their_points :: proc(t:^testing.T) {
    points:[24]mm.Path_Point
    for &p,i in points {
        s,c:=math.sincos(2*math.PI*f32(i)/24)
        p.position={(4+f32(i%3))*c,0,(4+f32(i%3))*s}
    }
    view:Gpu_Outlines
    for i in 0..<4 {
        own:Gpu_Outlines
        loop:=points[:i==1?23:24-i] // an odd count shifts the pairs of the next
        g:=gpu_volume(outline(4),mm.TRANSFORM_IDENTITY,{},loop,&own)
        first:=view.count.x
        gpu_volume_move(&g,&own,&view)
        if first+u32(len(loop))>VOLUME_OUTLINE_POINTS {
            testing.expect(t,g.kind.x==VOLUME_NONE && view.count.x==first && gpu_volume_depth(g,{})<0)
            continue
        }
        testing.expect(t,g.kind.z==first && g.kind.w==u32(len(loop)))
        for k in 0..<g.kind.w {
            a,b:=own.rows[k>>1],view.rows[(first+k)>>1]
            testing.expect(t,(k&1==0?a.xy:a.zw)==((first+k)&1==0?b.xy:b.zw))
        }
    }
}

// A cone from its apex opens along its forward, whatever the way, and cone_apex gives back where it opens from,
// past the end of one that is cut.
@(test)
a_cone_from_its_apex_opens_forward :: proc(t:^testing.T) {
    apex:=[3]f32{3,-2,5}
    for forward in ([?][3]f32{{0,1,0},{0,-2,0},{1,0,0},{0,0,-1},{1,2,-3}}) {
        way:=linalg.normalize(forward)
        side:=linalg.normalize(linalg.cross(way,[3]f32{0.3,0.5,0.8}))
        v,pose:=cone_from_apex(apex,forward,math.PI/6,4)
        testing.expectf(t,valid(v,pose),"%v is valid",forward)
        wide:=math.tan(f32(math.PI/6))
        for c in ([?]struct{along,across:f32,inside:bool}{{0.1,0,true},{-0.1,0,false},{3.9,0,true},{4.1,0,false},{2,1.95*wide,true},{2,2.05*wide,false},{3.9,3.8*wide,true}}) {
            testing.expectf(t,holds(v,pose,apex+way*c.along+side*c.across)==c.inside,"%v: %v",forward,c)
        }
        back,ok:=cone_apex(v,pose)
        testing.expectf(t,ok && linalg.distance(back,apex)<1e-4,"%v: its apex %v",forward,back)
    }
    nan:=f32(0)
    nan/=nan
    for c in ([?]struct{forward:[3]f32,angle,length:f32}{{{},0.5,1},{{1,0,0},0,1},{{1,0,0},-0.5,1},{{1,0,0},math.PI/2+0.1,1},{{1,0,0},nan,1},{{1,0,0},0.5,0},{{1,0,0},0.5,-1},{{1,0,0},0.5,nan},{{nan,0,0},0.5,1}}) {
        testing.expectf(t,!valid(cone_from_apex(apex,c.forward,c.angle,c.length)),"%v is not valid",c)
    }
    // 1 wide at y=1 and 3 at y=-1: it closes at y=2. Widening up it closes under it, and as wide at both nowhere.
    for c in ([?]struct{v:Volume,y:f32,ok:bool}{{cone(3,1,1),2,true},{cone(1,1,3),-2,true},{cone(0,1,2),-1,true},{cone(2,1),1,true},{cone(2,1,2),0,false},{sphere(1),0,false}}) {
        at,ok:=cone_apex(c.v,mm.TRANSFORM_IDENTITY)
        testing.expectf(t,ok==c.ok && (!ok || linalg.distance(at,[3]f32{0,c.y,0})<1e-5),"%v: %v %v",c.v,at,ok)
    }
}
