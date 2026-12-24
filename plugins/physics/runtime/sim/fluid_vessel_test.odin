package mirai_physics

import "core:testing"
import cmath "core:math"

// A profile from (radius, height) pairs.
@(private="file")
profile :: proc(pairs:[][2]f32) -> (points:[FLUID_PATH_POINTS]Path_Point,count:int) {
    for p,i in pairs {points[i].position={p.x,p.y,0}}
    return points,len(pairs)
}

@(private="file")
vessel :: proc(w:^World,floor:Vec3,pairs:[][2]f32,volume:f32,density:f32=1000) -> Fluid_Handle {
    points,count:=profile(pairs)
    return fluid_create(w,{shape=.Vessel,position=floor,density=density,volume=volume},points[:count])
}

// The level of a cylinder is its volume over its section, and of a cone with its tip down, H (V/V_full)^(1/3);
// past its capacity a vessel is full to its rim. It comes back from its floor and by its volume.
@(test)
a_vessel_rises_to_the_level_that_holds_its_volume :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    r,h:f32=0.1,0.3
    full:=PI*r*r*h
    tank:=vessel(&w,{1,2,3},{{r,0},{r,h}},0.5*full)
    testing.expect(t,tank!={})
    surface,_,_:=fluid_surface(&w,tank,1,3)
    expect_near(t,surface,2+0.15,1e-6)
    desc,_:=fluid_desc(&w,tank)
    testing.expect(t,desc.position==Vec3{1,2,3} && desc.volume==0.5*full && desc.shape==.Vessel,"described from its floor and by its volume")
    // A cone, tip down: an eighth of it fills half its height.
    cone_full:=PI*r*r*0.2/3
    cone:=vessel(&w,{5,0,0},{{0,0},{r,0.2}},cone_full/8)
    surface,_,_=fluid_surface(&w,cone,5,0)
    expect_near(t,surface,0.1,1e-6)
    // More than it holds: full to its rim.
    desc.volume=2*full
    points,count:=profile({{r,0},{r,h}})
    testing.expect(t,fluid_set(&w,tank,desc,points[:count]))
    surface,_,_=fluid_surface(&w,tank,1,3)
    expect_near(t,surface,2+h,1e-6)
    bounds:=fluid_bounds(&w,tank)
    expect_near3(t,bounds.min,{1-r,2,3-r},1e-6)
    expect_near3(t,bounds.max,{1+r,2+h,3+r},1e-6)
}

// A vessel takes a profile that widens and then narrows (a bottle), with points that rise, radii at or over
// zero and some over it, and still liquid of a volume above zero; nothing else.
@(test)
a_vessel_refuses_a_profile_it_cannot_hold :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    testing.expect(t,vessel(&w,{},{{0.04,0},{0.04,0.2},{0.012,0.24},{0.012,0.3}},1e-4)!={},"a bottle")
    testing.expect_value(t,vessel(&w,{},{{0.04,0},{0.02,0.1},{0.04,0.2}},1e-4),Fluid_Handle{}) // widens again
    testing.expect_value(t,vessel(&w,{},{{0.04,0},{0.04,0}},1e-4),Fluid_Handle{})              // no height
    testing.expect_value(t,vessel(&w,{},{{0,0},{0,0.2}},1e-4),Fluid_Handle{})                  // no width
    testing.expect_value(t,vessel(&w,{},{{-0.1,0},{0.1,0.2}},1e-4),Fluid_Handle{})             // a radius under 0
    testing.expect_value(t,vessel(&w,{},{{0.1,0}},1e-4),Fluid_Handle{})                        // one point
    testing.expect_value(t,vessel(&w,{},{{0.1,0},{0.1,0.2}},0),Fluid_Handle{})                 // empty
    points,count:=profile({{0.1,0},{0.1,0.2}})
    testing.expect_value(t,fluid_create(&w,{shape=.Vessel,density=1000,volume=1e-3,current={1,0,0}},points[:count]),Fluid_Handle{})
    still:=Fluid_Desc{shape=.Vessel,density=1000,volume=1e-3}
    still.waves.ripple_cell=0.05
    testing.expect_value(t,fluid_create(&w,still,points[:count]),Fluid_Handle{})
}

// In a bottle filled into its neck, the liquid at each distance from the axis is one stretch of height: on the
// axis up to the level, out under the shoulder up to the glass over it, and past the widest nowhere.
@(test)
the_liquid_of_a_bottle_ends_under_its_shoulder :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    pairs:=[][2]f32{{0.04,0},{0.04,0.2},{0.012,0.24},{0.012,0.32}}
    // To 0.28 m: the body, the shoulder (a frustum) and 4 cm of the neck.
    shoulder:f32=PI*0.04*(0.04*0.04+0.04*0.012+0.012*0.012)/3
    volume:f32=PI*0.04*0.04*0.2+shoulder+PI*0.012*0.012*0.04
    bottle:=vessel(&w,{0,1,0},pairs,volume)
    testing.expect(t,bottle!={})
    surface,_,_:=fluid_surface(&w,bottle,0,0)
    expect_near(t,surface,1.28,1e-5)
    sample,ok:=fluid_sample(&w,{0,1.27,0})
    testing.expect(t,ok && sample.density==1000)
    expect_near(t,sample.height,1.28,1e-5)
    // 3 cm out, the shoulder narrows past it at 0.2 + (0.04-0.03)/(0.04-0.012)*0.04 m.
    sample,ok=fluid_sample(&w,{0.03,1.1,0})
    testing.expect(t,ok && sample.density==1000)
    expect_near(t,sample.height,1.2+0.01/0.028*0.04,1e-5)
    _,ok=fluid_sample(&w,{0.05,1.1,0})
    testing.expect(t,!ok,"out of the glass there is no liquid")
    testing.expect(t,fluid_holds(&w,bottle,{0,1.01,0.035}) && !fluid_holds(&w,bottle,{0,1.25,0.02}))
}

// What of a sphere is in a vessel: the walls of its inside cut a sphere wider than a narrow glass to the
// cylinder through it, (4 pi / 3)(R^3 - (R^2 - a^2)^(3/2)), here by the octagon of the same area.
@(test)
the_walls_of_a_vessel_cut_what_is_in_it :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    a,big:f32=0.1,0.15
    vessel(&w,{},{{a,0},{a,1}},PI*a*a*0.8)
    desc:=BODY_DESC_DEFAULT
    desc.position=Vec3{0,0.4,0}
    body:=body_create(&w,desc)
    shape:=SHAPE_DESC_DEFAULT
    shape.geometry,shape.density=Sphere{big},500
    shape_create(&w,body,shape)
    b,_:=body_get(&w,body)
    wet:Wet
    wet_find(&w,b,{},&wet)
    testing.expect_value(t,wet.water_count,i32(1))
    clip:=new(Clip_Scratch)
    defer free(clip)
    load:=body_load(&w,b,b.center,b.rotation,&wet,0,{},clip)
    expected:=4*PI/3*(big*big*big-cmath.pow(big*big-a*a,1.5))
    testing.expectf(t,abs(load.volume/expected-1)<0.04,"%v m3 of the sphere in the glass, %v through a cylinder",load.volume,expected)
}

// A body floats in a vessel as in any water: as much of it under the level as its density is of the liquid's.
@(test)
a_body_floats_in_a_vessel_by_its_density :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    w.gravity={0,-9.81,0}
    // A tank that widens a little, as a bucket does, filled to about 0.4 m.
    vessel(&w,{},{{0.28,0},{0.32,0.6}},0.11)
    desc:=BODY_DESC_DEFAULT
    desc.position=Vec3{0,0.55,0}
    ball:=body_create(&w,desc)
    shape:=SHAPE_DESC_DEFAULT
    shape.geometry,shape.density=Sphere{0.08},650
    shape_create(&w,ball,shape)
    for _ in 0..<900 {world_step(&w,1.0/60)}
    if !body_is_awake(&w,ball) {
        body_apply_impulse(&w,ball,{0,1e-4,0})
        world_step(&w,1.0/60)
    }
    found:[4]Fluid_Body
    count:=fluid_bodies(&w,found[:])
    testing.expect_value(t,count,1)
    if count==0 {return}
    share:=found[0].volume/found[0].whole
    testing.expectf(t,abs(share-0.65)<0.01,"%v of it under the level",share)
}
