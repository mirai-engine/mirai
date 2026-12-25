package mirai_physics

import "core:testing"
import cmath "core:math"
import math "mirai:std/math"

@(private="file")
ocean :: proc(w:^World,height:f32=0,density:f32=1000,current:=Vec3{}) -> Fluid_Handle {
    return fluid_create(w,{shape=.Plane,position={0,height,0},density=density,current=current})
}

// The loop of a box of half sizes half around center, turned by yaw about +Y.
box_loop :: proc(center,half:Vec3,yaw:f32=0) -> (loop:[4]Path_Point) {
    s,c:=cmath.sincos(yaw)
    for corner,i in ([4][2]f32{{-1,-1},{1,-1},{1,1},{-1,1}}) {
        x,z:=corner.x*half.x,corner.y*half.z
        loop[i].position=center+{c*x+s*z,0,c*z-s*x}
    }
    return
}

// A prism that is a box of half sizes half around center, turned by yaw about +Y.
box_prism :: proc(w:^World,center,half:Vec3,density:f32=1000,yaw:f32=0,priority:i32=0) -> Fluid_Handle {
    loop:=box_loop(center,half,yaw)
    return fluid_create(w,{shape=.Prism,position=center+{0,half.y,0},depth=2*half.y,density=density,priority=priority},loop[:])
}

@(private="file")
dry_box :: proc(w:^World,center,half:Vec3,yaw:f32=0) -> Fluid_Handle {
    return box_prism(w,center,half,0,yaw,1)
}

@(private="file")
solid :: proc(w:^World,geometry:Geometry,position:Vec3,density:f32,rotation:=QUAT_IDENTITY,locks:=Body_Flags{}) -> Body_Handle {
    desc:=BODY_DESC_DEFAULT
    desc.position,desc.rotation,desc.locks=position,rotation,locks
    body:=body_create(w,desc)
    shape:=SHAPE_DESC_DEFAULT
    shape.geometry=geometry
    shape.density=density
    shape_create(w,body,shape)
    return body
}

// What of a body is in its fluid where it is now, with the center relative to the world.
@(private="file")
submerged :: proc(w:^World,h:Body_Handle) -> (load:Fluid_Load,center:Vec3) {
    body,_:=body_get(w,h)
    wet:Wet
    wet_find(w,body,{},&wet)
    clip:=new(Clip_Scratch)
    defer free(clip)
    if wet.water_count==0 {return}
    load=body_load(w,body,body.center,body.rotation,&wet,0,{},clip)
    if wet.water_count>1 {
        other:=body_load(w,body,body.center,body.rotation,&wet,1,{},clip)
        load.volume+=other.volume
        load.moment+=other.moment
        load.area+=other.area
    }
    if load.volume>0 {center=body.center+load.moment/load.volume}
    return
}

@(test)
the_fluid_at_a_point_gives_the_surface_over_or_under_it_through_the_dry_boxes :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    sea:=fluid_create(&w,{shape=.Plane,density=1025,current={-1,0,0}})
    dry_box(&w,{0,-5,0},{2,1,2})
    pool:=box_prism(&w,{20,5,0},{2,1,2})
    testing.expect(t,sea!={} && pool!={})
    expect :: proc(t:^testing.T,w:^World,p:Vec3,height,density:f32,loc:=#caller_location) {
        sample,ok:=fluid_sample(w,p)
        testing.expect(t,ok,loc=loc)
        expect_near(t,sample.height,height,1e-5,loc)
        expect_near(t,sample.density,density,1e-5,loc)
    }
    expect(t,&w,{0,-10,0},-6,1025) // under the base the water ends at its floor
    expect(t,&w,{0,-5,0},-6,0)     // in its air the surface is the floor
    expect(t,&w,{0,-3,0},0,1025)   // over it the sea goes on to its surface
    expect(t,&w,{0,5,0},0,0)
    expect(t,&w,{20,5.5,0},6,1000) // the pool over the sea
    expect(t,&w,{20,2,0},0,0)      // between the two, the sea is the nearest under
    expect(t,&w,{20,9,0},6,0)
    sample,_:=fluid_sample(&w,{0,-1,0})
    expect_near3(t,sample.current,{-1,0,0},1e-5)
    expect_near3(t,sample.normal,UP)
    _,found:=fluid_sample(&w,{50,0,50})
    testing.expect(t,found,"the sea reaches everywhere")
    testing.expect_value(t,fluid_create(&w,{shape=.Plane,density=0}),Fluid_Handle{})
    flat:=box_loop({},{1,0,1})
    testing.expect_value(t,fluid_create(&w,{shape=.Prism,density=1000},flat[:]),Fluid_Handle{})
    testing.expect_value(t,fluid_create(&w,{shape=.Prism,depth=1,density=1000},flat[:2]),Fluid_Handle{})
    found_handles:[4]Fluid_Handle
    testing.expect_value(t,fluids_overlap(&w,{{18,-1,-1},{22,5,1}},found_handles[:]),2) // the pool and the sea under it
    fluid_destroy(&w,pool)
    testing.expect(t,!fluid_valid(&w,pool))
    testing.expect_value(t,world_stats(&w).fluids,2)
}

// Water along a path: its surface goes along the curve of its points, it ends
// at its banks and its ends, and what floats in it drifts with its current.
@(test)
water_along_a_path_holds_between_its_banks_and_carries_what_floats :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    // 40 m toward -z falling 2 m, 4 m wide and 2 m deep, at 1 m/s; then 20 m toward -x, level.
    desc:=Fluid_Desc{shape=.Path,density=1000}
    path:=[]Path_Point{{{0,2,0},4,2,1,0},{{0,0,-40},4,2,1,0},{{-20,0,-40},4,2,1,0}}
    river:=fluid_create(&w,desc,path)
    testing.expect(t,river!={})
    back,_:=fluid_desc(&w,river)
    points:[FLUID_PATH_POINTS]Path_Point
    count:=fluid_path(&w,river,&points)
    testing.expect(t,count==len(path) && points[count-1]==path[count-1] && back==desc,"its points and description come back as they were given")
    Case :: struct {p:Vec3,inside:bool,height,density:f32}
    for c in ([]Case{
        {{0,1.5,0},true,2,1000},       // at its first point the surface is at that point
        {{0,0.5,-20},true,0.89,1000},  // half way down, easing into the level stretch
        {{1.5,0.5,-20},true,0.89,1000}, // near a bank
        {{0,1.5,-20},true,0.89,0},     // over the surface
        {{4,0.5,-20},false,0,0},       // past a bank, where the curve bends out before the turn
        {{0,1,5},false,0,0},           // before its first point
        {{-25,-0.5,-40},false,0,0},    // past its last point
        {{-10,-0.5,-42},true,0,1000},  // after the turn, where the curve swings past the points, level
    }) {
        sample,ok:=fluid_sample(&w,c.p)
        testing.expectf(t,ok==c.inside,"at %v",c.p)
        if !ok {continue}
        expect_near(t,sample.height,c.height,0.05)
        expect_near(t,sample.density,c.density,1e-4)
    }
    sample,_:=fluid_sample(&w,{0,0.5,-20})
    testing.expectf(t,sample.normal.z<0 && sample.normal.y>0.99,"the surface leans down the path: %v",sample.normal)
    testing.expectf(t,sample.current.z< -0.99 && abs(sample.current.x)<0.1,"it flows down the path: %v",sample.current)
    bounds:=fluid_bounds(&w,river)
    testing.expect(t,bounds.max.y>=2 && bounds.min.y<= -2 && bounds.min.x<= -20 && bounds.max.z>=0)
    box:=solid(&w,Box{{0.4,0.4,0.4}},{0,0.8,-10},500)
    test_steps(&w,600)
    at:=body_center(&w,box)
    drift:=body_linear_velocity(&w,box)
    testing.expectf(t,at.z< -12 && drift.z< -0.5,"it drifts downstream: at %v at %v m/s",at,drift)
    height,_,_:=fluid_surface(&w,river,at.x,at.z)
    testing.expectf(t,abs(at.y-height)<0.4,"and floats on the surface at %v, %v",at,height)
    nan:=cmath.nan_f32()
    many:[FLUID_PATH_POINTS+1]Path_Point
    for &p,i in many {p={{0,0,-f32(i)},1,1,0,0}}
    for refused in ([][]Path_Point{
        {{{0,0,0},1,1,0,0}},
        {{{0,0,0},1,1,0,0},{{0,1,0},1,1,0,0}},
        {{{0,0,0},0,1,0,0},{{0,0,4},1,1,0,0}},
        {{{0,0,0},1,0,0,0},{{0,0,4},1,1,0,0}},
        {{{nan,0,0},1,1,0,0},{{0,0,4},1,1,0,0}},
        {{{0,0,0},1,1,nan,0},{{0,0,4},1,1,0,0}},
        many[:],
    }) {testing.expect_value(t,fluid_create(&w,{shape=.Path,density=1000},refused),Fluid_Handle{})}
    testing.expect_value(t,fluid_create(&w,{shape=.Path},path),Fluid_Handle{})
    testing.expect_value(t,fluid_create(&w,{shape=.Path,density=1000,current={0,0,-1}},path),Fluid_Handle{})
    for p in ([]Vec3{{nan,0,0},{0,0,nan},{max(f32),0,-max(f32)}}) {
        _,ok:=fluid_sample(&w,p)
        testing.expectf(t,!ok,"no water at %v",p)
    }
}

// A river 1 km long of eleven points over bumpy ground, fast at its middle
// point: its banks follow its curve all along however far apart its points
// are, its surface never rises from its first point to its last, and a body
// drifts faster where it is faster.
@(test)
a_long_river_never_rises_and_flows_at_the_speed_of_its_points :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    bumps:=[11]f32{0,3,-1,2,-2,1,-3,0,-4,-1,-5}
    points:[11]Path_Point
    for &p,i in points {p={{30*cmath.sin(f32(i)),bumps[i],-100*f32(i)},6,2,i==5?4:1,0}}
    river:=fluid_create(&w,{shape=.Path,density=1000},points[:])
    testing.expect(t,river!={})
    last:=max(f32)
    for k in 0..<1000 {
        at,_:=math.path_at(points[:],k/100,f32(k%100)/100)
        height,_,_:=fluid_surface(&w,river,at.position.x,at.position.z)
        testing.expectf(t,height<=last+1e-5,"the surface rises at %v: %v after %v",at.position,height,last)
        last=height
        sample,ok:=fluid_sample(&w,{at.position.x,height-0.5,at.position.z})
        testing.expectf(t,ok && sample.density==1000,"water under its surface at %v",at.position)
    }
    drift :: proc(w:^World,body:Body_Handle) -> f32 {
        v:=body_linear_velocity(w,body)
        return cmath.sqrt(v.x*v.x+v.z*v.z)
    }
    slow:=solid(&w,Box{{0.4,0.4,0.4}},{points[1].position.x,0.2,-100},500)
    fast:=solid(&w,Box{{0.4,0.4,0.4}},{points[5].position.x,-1.8,-500},500)
    test_steps(&w,240)
    testing.expectf(t,drift(&w,fast)>2.5 && drift(&w,slow)<1.5,"it drifts at %v m/s where it flows at 4, at %v where at 1",drift(&w,fast),drift(&w,slow))
}

// A body takes the water whose column holds it, not one whose box it is in:
// a box in a lake that a river winds around stays afloat, a plank across two
// pools floats level on both, and the air of a dry box over the plank keeps
// both out of it.
@(test)
a_body_floats_in_the_water_it_is_in_and_in_both_across_a_border :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    river:=fluid_create(&w,{shape=.Path,density=1000},{{{-20,0,0},4,1,1,0},{{-20,0,-40},4,1,1,0},{{20,0,-40},4,1,1,0},{{20,0,0},4,1,1,0}})
    lake:=box_prism(&w,{0,-1,-20},{8,1,8})
    left:=box_prism(&w,{-2,-1,40},{2,1,2})
    right:=box_prism(&w,{2,-1,40},{2,1,2})
    testing.expect(t,river!={} && lake!={} && left!={} && right!={})
    raft:=solid(&w,Box{{0.4,0.4,0.4}},{0,0.2,-20},500)
    plank:=solid(&w,Box{{1.5,0.1,0.5}},{0,0.1,40},500)
    test_steps(&w,600)
    at:=body_center(&w,raft)
    testing.expectf(t,abs(at.y)<0.05,"the raft floats in the lake at %v",at)
    level:=body_center(&w,plank)
    body,_:=body_get(&w,plank)
    up:=q_rotate(body.rotation,UP)
    testing.expectf(t,abs(level.y)<0.02 && up.y>0.999,"the plank floats level across the two pools at %v, up %v",level,up)
    wet,_:=submerged(&w,plank)
    testing.expectf(t,abs(wet.volume-0.3)<0.01,"half of it is in the water of the two: %v m3",wet.volume)
    dry_box(&w,{0,0,40},{2,1,1})
    dry,_:=submerged(&w,plank)
    testing.expectf(t,abs(dry.volume)<1e-5,"none of it is in either under the air: %v m3",dry.volume)
}

// Two paths whose ends meet, the second going on the way the first ends: across
// the join there is water all along.
@(test)
two_paths_whose_ends_meet_hold_water_across_the_join :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    water:=Fluid_Desc{shape=.Path,density=1000}
    up:=fluid_create(&w,water,{{{0,3,0},4,1,0,0},{{10,2,-10},4,1,0,0},{{10,1,-30},4,1,0,0}})
    down:=fluid_create(&w,water,{{{10,1,-30},4,1,0,0},{{10,0,-50},4,1,0,0}})
    testing.expect(t,up!={} && down!={})
    for x in ([]f32{8.1,9,10,11,11.9}) {
        for z in ([]f32{-29.9,-30,-30.1}) {
            sample,ok:=fluid_sample(&w,{x,0.5,z})
            testing.expectf(t,ok && sample.density==1000 && abs(sample.height-1)<0.01,"at %v, %v: %v",x,z,sample)
        }
    }
}

@(test)
boxes_and_hulls_cut_by_the_surface_keep_their_exact_volume :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    ocean(&w)
    // Any plane through the center of a box halves it.
    tilt:=q_axis_angle(normalize(Vec3{1,2,3}),0.7)
    a:=solid(&w,Box{{0.5,0.3,0.8}},{0,0,0},1000,tilt)
    load,center:=submerged(&w,a)
    expect_near(t,load.volume,0.5*8*0.5*0.3*0.8,1e-5)
    testing.expect(t,center.y<0)
    // Turned 45 degrees about Z a unit cube shows the surface its diagonal.
    b:=solid(&w,Box{{0.5,0.5,0.5}},{5,0,0},1000,q_axis_angle({0,0,1},0.25*PI))
    load,_=submerged(&w,b)
    expect_near(t,load.volume,0.5,1e-5)
    expect_near(t,load.area,cmath.SQRT_TWO,1e-4)
    // A tilted hull, against the share of a fine grid of its points under the surface.
    vertices:[8]Vec3
    for &v,i in vertices {v={i&1!=0?0.6:-0.6,i&2!=0?0.25:-0.25,i&4!=0?0.4:-0.4}}
    counts:=BOX_FACE_COUNTS
    indices:=BOX_FACE_INDICES
    hull,ok:=hull_create(&w,{vertices[:],counts[:],indices[:]})
    testing.expect(t,ok)
    turn:=q_axis_angle(normalize(Vec3{-1,3,0.5}),1.1)
    c:=solid(&w,hull,{-5,0.13,0},1000,turn)
    load,center=submerged(&w,c)
    GRID :: 64
    under:=0
    moment:Vec3
    for i in 0..<GRID {for j in 0..<GRID {for k in 0..<GRID {
        local:=Vec3{(f32(i)+0.5)/GRID*1.2-0.6,(f32(j)+0.5)/GRID*0.5-0.25,(f32(k)+0.5)/GRID*0.8-0.4}
        p:=Vec3{-5,0.13,0}+q_rotate(turn,local)
        if p.y<0 {under+=1;moment+=p}
    }}}
    volume:=1.2*0.5*0.8*f32(under)/(GRID*GRID*GRID)
    expect_near(t,load.volume,volume,0.005*volume)
    expect_near3(t,center,moment/f32(under),0.01)
}

@(test)
spheres_and_upright_capsules_submerge_in_closed_form :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    ocean(&w)
    // A cap of height 0.5 of a sphere of radius 1: pi h^2 (3r - h) / 3.
    a:=solid(&w,Sphere{1},{0,0.5,0},1000)
    load,center:=submerged(&w,a)
    expect_near(t,load.volume,PI*0.25*2.5/3,1e-5)
    expect_near(t,center.y,0.5-3*(2-0.5)*(2-0.5)/(4*(3-0.5)),1e-3) // 3 (2r - h)^2 / 4 (3r - h) under the center
    expect_near(t,load.area,PI*(1-0.25),1e-4)
    b:=solid(&w,Capsule{0.5,1},{5,0,0},1000)
    load,_=submerged(&w,b)
    expect_near(t,load.volume,0.5*(PI*0.25*2+4.0/3*PI*0.125),1e-5)
    expect_near(t,load.area,PI*0.25,1e-5)
    // Leaning, as spheres along its axis: the volume a half of it has, near enough.
    c:=solid(&w,Capsule{0.5,1},{10,0,0},1000,q_axis_angle({0,0,1},0.5*PI))
    load,_=submerged(&w,c)
    expect_near(t,load.volume,0.5*(PI*0.25*2+4.0/3*PI*0.125),1e-4)
    // A cylinder a wall of a box cuts, as a prism of its volume.
    d:=solid(&w,Cylinder{0.5,1},{20,-3,0},1000)
    dry_box(&w,{20,-3,-5},{3,3,5})
    load,_=submerged(&w,d)
    expect_near(t,load.volume,0.5*PI*0.25*2,0.01)
}

@(test)
a_box_of_half_the_density_of_water_floats_half_submerged_and_settles :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    ocean(&w)
    box:=solid(&w,Box{{0.5,0.5,0.5}},{0,0.5,0},500)
    test_steps(&w,600)
    // After ten seconds the bobbing has died down below a millimetre a second.
    fastest:f32
    for _ in 0..<60 {
        world_step(&w,1.0/60)
        fastest=max(fastest,length(body_linear_velocity(&w,box)))
    }
    testing.expectf(t,fastest<0.01,"still bobbing at %v m/s",fastest)
    submersion:=0.5-body_center(&w,box).y
    testing.expectf(t,abs(submersion-0.5)<=0.005,"submerged %v of its height",submersion)
    expect_near(t,length(body_angular_velocity(&w,box)),0,0.01)
}

@(test)
a_body_with_the_density_of_water_stays_where_it_is_let_go :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    ocean(&w,0,1000)
    box:=solid(&w,Box{{0.4,0.2,0.6}},{0,-3,0},1000,q_axis_angle({1,0,0},0.3))
    ball:=solid(&w,Sphere{0.3},{3,-2,0},1000)
    test_steps(&w,180)
    expect_near3(t,body_center(&w,box),{0,-3,0},1e-4)
    expect_near3(t,body_center(&w,ball),{3,-2,0},1e-4)
}

@(test)
a_sinking_sphere_reaches_its_terminal_velocity :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    ocean(&w,100,1000)
    r:f32=0.1
    ball:=solid(&w,Sphere{r},{0,50,0},2000)
    test_steps(&w,300)
    // (m - rho V) g = 1/2 rho Cd A v^2
    volume:=4.0/3*PI*r*r*r
    terminal:=cmath.sqrt(2*(2000-1000)*volume*9.81/(1000*CD_SPHERE*PI*r*r))
    speed:=-body_linear_velocity(&w,ball).y
    testing.expectf(t,abs(speed-terminal)<=0.02*terminal,"sinks at %v m/s, terminal %v",speed,terminal)
}

@(test)
the_current_carries_a_still_body_and_a_character_to_its_speed :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_character_world(&w))
    defer world_destroy(&w)
    current:=Vec3{1,0,0.5}
    ocean(&w,0,1000,current)
    box:=solid(&w,Box{{0.5,0.5,0.5}},{0,-5,0},1000)
    ch:=character_create(&w,CHARACTER_DESC_DEFAULT,{0,-4,10})
    move:=character_move(&w,ch)
    move.flags={.Airborne}
    move.air={}
    character_set_move(&w,ch,move)
    test_steps(&w,600)
    ride:=character_velocity(&w,ch)
    testing.expectf(t,length(Vec3{ride.x,0,ride.z}-current)<=0.05*length(current),"the character drifts at %v",ride)
    test_steps(&w,3000)
    drift:=body_linear_velocity(&w,box)
    testing.expectf(t,length(drift-current)<=0.05*length(current),"the body drifts at %v",drift)
    state:=character_state(&w,ch)
    expect_near3(t,state.fluid_velocity,current,1e-5)
}

@(test)
a_dry_box_takes_the_buoyancy_out_and_a_body_halfway_keeps_the_wet_part :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    ocean(&w,10,1000)
    dry_box(&w,{0,0,0},{2,2,2})
    inside:=solid(&w,Box{{0.5,0.5,0.5}},{0,0,0},1000)
    halfway:=solid(&w,Box{{0.5,0.5,0.5}},{2,0,0},500,locks={.Lock_Angular_X,.Lock_Angular_Y,.Lock_Angular_Z})
    wet:=solid(&w,Box{{0.5,0.5,0.5}},{0,0,6},1000)
    load,center:=submerged(&w,halfway)
    expect_near(t,load.volume,0.5,1e-5)
    expect_near(t,center.x,2.25,1e-4)
    test_steps(&w,18)
    // In the air of the base a body falls as in air; half of a body of half the density of water floats it.
    expect_near(t,body_linear_velocity(&w,inside).y,-9.81*0.3,0.01)
    expect_near(t,body_center(&w,halfway).y,0,1e-3)
    expect_near3(t,body_center(&w,wet),{0,0,6},1e-4)
}

// An L of water 2 m deep whose notch, the square from 4 to 8 on x and z, is under a hill: its loop, not its
// box, decides what is in it, and of the two walls where the loop turns in only the nearer clips.
@(test)
a_lake_is_the_loop_of_its_points_and_a_body_in_its_notch_takes_no_water :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    l:=[6]Path_Point{{position={0,0,0}},{position={8,0,0}},{position={8,0,4}},{position={4,0,4}},{position={4,0,8}},{position={0,0,8}}}
    testing.expect(t,fluid_create(&w,{shape=.Prism,depth=2,density=1000},l[:])!={})
    notch:=solid(&w,Box{{0.5,0.5,0.5}},{6,-1,6},1000)
    inside:=solid(&w,Box{{0.5,0.5,0.5}},{2,-1,2},1000)
    wall:=solid(&w,Box{{0.5,0.5,0.5}},{8,-1,2},1000)
    corner:=solid(&w,Box{{0.25,0.25,0.25}},{4.2,-1,3.7},1000)
    Case :: struct {body:Body_Handle,volume:f32}
    for c in ([?]Case{{notch,0},{inside,1},{wall,0.5},{corner,0.125}}) {
        load,_:=submerged(&w,c.body)
        expect_near(t,load.volume,c.volume,1e-5)
    }
    test_steps(&w,18)
    // In the notch a body falls as in air; one as dense as water stays where it is in the L.
    expect_near(t,body_linear_velocity(&w,notch).y,-9.81*0.3,0.01)
    expect_near3(t,body_center(&w,inside),{2,-1,2},1e-4)
}

@(test)
a_character_floats_with_its_head_out_and_knows_how_deep_its_head_is :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_character_world(&w))
    defer world_destroy(&w)
    ocean(&w)
    test_static_box(&w,{2,1,2},{4,-0.7,0}) // its top 0.3 m over the sea
    d:=CHARACTER_DESC_DEFAULT
    ch:=character_create(&w,d,{0,-4,0})
    move:=character_move(&w,ch)
    move.flags={.Airborne}
    character_set_move(&w,ch,move)
    test_steps(&w,1)
    state:=character_state(&w,ch)
    testing.expect_value(t,state.fluid,Fluid_Flags{.In_Fluid,.Underwater,.Buoyant})
    expect_near(t,state.submersion,1)
    expect_near(t,state.head_depth,-(character_position(&w,ch).y+d.height),1e-4)
    // Lighter than water, it rises by itself, slowly.
    start:=character_position(&w,ch).y
    test_steps(&w,60)
    rise:=character_velocity(&w,ch).y
    testing.expectf(t,character_position(&w,ch).y>start && rise>0 && rise<0.5,"rises at %v m/s",rise)
    // Floating, it holds its head 0.3 m out.
    move.flags={.Airborne,.Float}
    move.float_height=0.3
    character_set_move(&w,ch,move)
    test_steps(&w,600)
    state=character_state(&w,ch)
    expect_near(t,state.head_depth,-0.3,0.02)
    testing.expect_value(t,state.fluid,Fluid_Flags{.In_Fluid,.Buoyant})
    expect_near(t,character_velocity(&w,ch).y,0,0.01)
    // Climbing out toward the ledge, against the drag of the water, it lands on it.
    move.flags={.Airborne,.Drive_Vertical,.No_Gravity}
    move.air={{1.5,4.85,0},d.traction_force}
    character_set_move(&w,ch,move)
    test_steps(&w,40)
    move.flags={}
    move.air={{1.5,0,0},d.traction_force}
    move.ground={{},d.traction_force}
    character_set_move(&w,ch,move)
    test_steps(&w,120)
    state=character_state(&w,ch)
    testing.expect(t,.Standing in state.ground,"it stands on the ledge")
    expect_near(t,character_position(&w,ch).y,0.3,0.02)
    testing.expect_value(t,state.fluid,Fluid_Flags{})
    expect_near(t,state.head_depth,-(0.3+d.height),0.02)
}

// A fluid bears a character, so it can swim in it, by its density against the body's: water, ethanol and
// mercury do, a heavy gas (SF6, 6.1 kg/m3) and the air do not, though the body is in them and its head under.
// A body of no density is taken as the default one's.
@(test)
a_character_is_borne_by_a_liquid_and_never_by_a_gas :: proc(t:^testing.T) {
    Case :: struct {name:string,fluid,body:f32,buoyant:bool}
    cases:=[?]Case{
        {"water",998.2,985,true},
        {"ethanol",789.4,985,true},
        {"mercury",13546,985,true},
        {"half as dense as the body",492.5,985,true},
        {"just under half",492,985,false},
        {"sulfur hexafluoride",6.07,985,false},
        {"air",1.204,985,false},
        {"water, a body of no density",998.2,0,true},
        {"sulfur hexafluoride, a body of no density",6.07,0,false},
    }
    for c in cases {
        w:World
        testing.expect(t,test_character_world(&w))
        ocean(&w,0,c.fluid)
        d:=CHARACTER_DESC_DEFAULT
        d.density=c.body
        ch:=character_create(&w,d,{0,-4,0})
        move:=character_move(&w,ch)
        move.flags={.Airborne}
        character_set_move(&w,ch,move)
        test_steps(&w,1)
        state:=character_state(&w,ch)
        want:=Fluid_Flags{.In_Fluid,.Underwater}
        if c.buoyant {want+={.Buoyant}}
        testing.expectf(t,state.fluid==want,"%s: %v",c.name,state.fluid)
        world_destroy(&w)
    }
}

@(private="file")
fluid_scene :: proc(w:^World) -> (room:Fluid_Handle,ch:Character_Handle) {
    test_ground(w,{50,1,50})
    ocean(w,6)
    room=dry_box(w,{8,3,0},{3,4,3},0.3)
    vertices:[8]Vec3
    for &v,i in vertices {v={i&1!=0?0.7:-0.7,i&2!=0?0.2:-0.2,i&4!=0?0.5:-0.5}}
    counts:=BOX_FACE_COUNTS
    indices:=BOX_FACE_INDICES
    hull,_:=hull_create(w,{vertices[:],counts[:],indices[:]})
    for i in 0..<12 {
        position:=Vec3{f32(i%4)*2-3,7+f32(i/4)*0.8,f32(i/4)*2-2}
        solid(w,hull,position,300+f32(i)*40,q_axis_angle(normalize(Vec3{1,f32(i),2}),0.4))
    }
    solid(w,Sphere{0.3},{8,9,0},2500)
    solid(w,Capsule{0.2,0.5},{9,8,1},600,q_axis_angle({1,0,0},1))
    ch=character_create(w,CHARACTER_DESC_DEFAULT,{-6,3,0})
    move:=character_move(w,ch)
    move.flags={.Airborne,.Float}
    move.float_height=0.25
    move.air={{1,0,0.3},800}
    character_set_move(w,ch,move)
    return
}

@(test)
fluids_repeat_bit_for_bit_from_a_snapshot_and_when_resimulated :: proc(t:^testing.T) {
    a,b:World
    testing.expect(t,test_character_world(&a) && test_character_world(&b))
    defer world_destroy(&a)
    defer world_destroy(&b)
    room,_:=fluid_scene(&a)
    fluid_scene(&b)
    test_steps(&a,60)
    buffer:World
    defer world_destroy(&buffer)
    ok:=test_keep(&buffer,&a)
    testing.expect(t,ok)
    run :: proc(w:^World,room:Fluid_Handle) {
        for step in 0..<120 {
            if step==40 {
                // The room floods: its air rises off the floor.
                desc,_:=fluid_desc(w,room)
                desc.depth-=2
                loop:[FLUID_PATH_POINTS]Path_Point
                fluid_set(w,room,desc,loop[:fluid_path(w,room,&loop)])

            }
            world_step(w,1.0/60)
        }
    }
    run(&a,room)
    first:=world_hash(&a)
    testing.expect(t,test_restore(&a,&buffer))
    run(&a,room)
    testing.expect_value(t,world_hash(&a),first)
    testing.expect(t,test_restore(&b,&buffer))
    run(&b,room)
    testing.expect_value(t,world_hash(&b),first)
    // And with any number of workers.
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    c:World
    testing.expect(t,test_character_world(&c,8,&pool))
    defer world_destroy(&c)
    fluid_scene(&c)
    testing.expect(t,test_restore(&c,&buffer))
    run(&c,room)
    testing.expect_value(t,world_hash(&c),first)
}

@(test)
debug_draw_shows_fluid_boxes_and_a_grid_on_the_sea :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    lines:[4096]Debug_Line
    out:=Debug_Draw{lines=lines[:]}
    dry_box(&w,{0,0,0},{1,1,1})
    world_debug_draw(&w,&out,{.Fluids})
    testing.expect_value(t,out.line_count,12)
    testing.expect_value(t,lines[0].kind,Debug_Kind.Dry)
    ocean(&w,2)
    world_debug_draw(&w,&out,{.Fluids},{{-10,0,-10},{10,5,10}})
    testing.expect_value(t,out.line_count,12+2*(DEBUG_PLANE_LINES+1)*DEBUG_PLANE_PIECES)
    for line in lines[12:out.line_count] {
        testing.expect_value(t,line.kind,Debug_Kind.Fluid)
        expect_near(t,line.a.y,2)
    }
}

@(test)
a_fluid_made_or_changed_is_a_change_of_the_static_world :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    since,_,_:=static_changes(&w,0,nil)
    room:=dry_box(&w,{4,1,0},{2,1,2})
    boxes:[4]Aabb
    next,count,overflow:=static_changes(&w,since,boxes[:])
    testing.expect(t,!overflow && count==1)
    expect_near3(t,boxes[0].min,{2,0,-2})
    desc,_:=fluid_desc(&w,room)
    desc.position.y+=1
    loop:[FLUID_PATH_POINTS]Path_Point
    fluid_set(&w,room,desc,loop[:fluid_path(&w,room,&loop)])
    _,count,_=static_changes(&w,next,boxes[:])
    testing.expect_value(t,count,2) // where it was and where it is
}

@(test)
a_floating_body_says_how_much_of_it_is_under_the_surface :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    w.gravity={0,-9.81,0}
    ocean(&w,0)
    box:=solid(&w,Box{{0.5,0.5,0.5}},{0,2,0},500)
    for _ in 0..<600 {world_step(&w,1.0/60)}
    found:[4]Fluid_Body
    count:=fluid_bodies(&w,found[:])
    // Floating still, it may be asleep: a push wakes it, and the next step lists it.
    if count==0 {
        body_apply_impulse(&w,box,{0,0.01,0})
        world_step(&w,1.0/60)
        count=fluid_bodies(&w,found[:])
    }
    testing.expect_value(t,count,1)
    testing.expect(t,found[0].body==box)
    expect_near(t,found[0].whole,1,1e-5)
    expect_near(t,found[0].volume,0.5,0.02)
    expect_near(t,found[0].surface,0,1e-5)
}
// The drag of a body in a fluid with a viscosity (fluid_drag_factor): Stokes's law at low Reynolds numbers,
// the coefficient of the shape at high ones, and no change in a fluid of no viscosity.

@(test)
a_slow_sphere_feels_the_drag_of_stokes :: proc(t:^testing.T) {
    // A sphere of 2 cm in honey (1400 kg/m3, 10 Pa s) at 1 mm/s: Re = 2.8e-3.
    rho,mu,v,d:f32=1400,10,1e-3,0.02
    volume:=PI*d*d*d/6
    area:=PI*d*d/4
    drag:=0.5*rho*CD_SPHERE*area*fluid_drag_factor(rho,mu,v,volume)*v*v
    stokes:=3*PI*mu*d*v
    testing.expectf(t,abs(drag/stokes-1)<0.01,"drag %v N, Stokes %v N",drag,stokes)
}

@(test)
a_fast_body_keeps_the_coefficient_of_its_shape :: proc(t:^testing.T) {
    // A sphere of 20 cm in water at 1 m/s: Re = 2e5, where the shape's own coefficient holds.
    testing.expect_value(t,fluid_drag_factor(1000,1e-3,1,PI*0.008/6),1)
    // Without a viscosity, at any speed.
    testing.expect_value(t,fluid_drag_factor(1000,0,1e-4,1),1)
    testing.expect_value(t,fluid_drag_factor(1000,1e-3,0,1),1)
}

// Between them it follows the sphere's curve: at Re = 1 White's correlation gives 24 + 3 + 0.4.
@(test)
between_stokes_and_newton_the_drag_follows_the_curve_of_the_sphere :: proc(t:^testing.T) {
    rho,mu,d:f32=1000,1e-3,1e-3
    v:=mu/(rho*d) // Re = 1
    factor:=fluid_drag_factor(rho,mu,v,PI*d*d*d/6)
    expect_near(t,factor*CD_SPHERE,27.4,0.05)
}

// A steel ball sinking in honey reaches the terminal velocity where its weight less its buoyancy is the drag
// of its Reynolds number: Stokes's (rho_s - rho) g d^2 / (18 mu), less White's correction (1 % here, at
// Re = 0.05).
@(test)
a_ball_sinks_in_honey_at_the_speed_of_stokes :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    rho,mu:f32=1400,10
    honey:=fluid_create(&w,{shape=.Plane,position={0,100,0},density=rho,viscosity=mu})
    testing.expect(t,honey!={})
    r:f32=0.005
    ball:=solid(&w,Sphere{r},{0,50,0},7800)
    test_steps(&w,240)
    speed:=-body_linear_velocity(&w,ball).y
    d:=2*r
    stokes:=(7800-rho)*9.81*d*d/(18*mu)
    // The speed where weight - buoyancy = drag at that speed, by fixed point on White's Cd.
    want:=stokes
    for _ in 0..<50 {
        re:=rho*want*d/mu
        cd:=24/re+6/(1+cmath.sqrt(re))+0.4
        want=cmath.sqrt(2*(7800-rho)*9.81*(PI*d*d*d/6)/(rho*cd*PI*d*d/4))
    }
    testing.expectf(t,abs(speed-want)<=0.02*want,"sinks at %v m/s, terminal %v (Stokes %v)",speed,want,stokes)
    testing.expectf(t,abs(want/stokes-1)<0.015,"the terminal speed %v is Stokes's %v",want,stokes)
}

// The same ball in water (no viscosity given) sinks as before: its drag has the coefficient of a sphere.
@(test)
a_fluid_without_viscosity_drags_as_before :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    ocean(&w,100,1000)
    r:f32=0.1
    ball:=solid(&w,Sphere{r},{0,50,0},2000)
    test_steps(&w,300)
    volume:=4.0/3*PI*r*r*r
    terminal:=cmath.sqrt(2*(2000-1000)*volume*9.81/(1000*CD_SPHERE*PI*r*r))
    speed:=-body_linear_velocity(&w,ball).y
    testing.expectf(t,abs(speed-terminal)<=0.02*terminal,"sinks at %v m/s, terminal %v",speed,terminal)
}

// A body in a round hull under the sea feels none of it, one across its wall the half outside of it, and one
// beside it, in its box, all of it; the same in a round tank the other way about.
@(test)
a_round_hull_keeps_its_bodies_dry_and_a_round_tank_floats_them :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    ocean(&w)
    hull:=Fluid_Desc{shape=.Round,position={0,-20,0},axis={1,0,0},radius=3,half=8,caps=true,depth=6,priority=1}
    lean:=Fluid_Desc{shape=.Round,position={40,-20,0},axis=normalize(Vec3{1,1,0}),radius=4,half=3,depth=100,priority=1}
    tank:=Fluid_Desc{shape=.Round,position={0,20,0},axis=UP,radius=3,half=4,depth=8,density=1000}
    for desc in ([]Fluid_Desc{hull,lean,tank}) {testing.expect(t,fluid_create(&w,desc)!={})}
    R :: f32(0.4)
    whole:=4.0/3*f32(PI)*R*R*R
    slant:=f32(3*0.70710678)
    Case :: struct {name:string,at:Vec3,wet,slack:f32}
    for c in ([]Case{
        {"in the middle of the hull",{0,-20,0},0,0},
        {"inside its wall",{0,-20,2.5},0,0},
        {"across its wall",{0,-20,3},0.5,0.05},
        {"across its floor",{4,-23,0},0.5,0.05},
        {"beside it",{0,-20,3.5},1,1e-4},
        {"across its round end",{8+slant,-20,slant},0.5,0.05},
        {"in the corner of its box",{10.8,-20,2.8},1,1e-4},
        {"in the leaning one",{41,-19,0},0,0},
        {"across the end of the leaning one",{40+slant,-20+slant,0},0.5,0.05},
        {"past its end",{40+1.5*slant,-20+1.5*slant,0},1,1e-4},
        {"in the tank",{1,20,1},1,1e-4},
        {"at its surface",{1,24,1},0.5,1e-3},
        {"across its wall in the air",{3,20,0},0.5,0.05},
        {"in the corner of the box of the tank",{2.7,20,2.7},0,0},
    }) {
        ball:=solid(&w,Sphere{R},c.at,500)
        load,center:=submerged(&w,ball)
        testing.expectf(t,abs(load.volume/whole-c.wet)<=c.slack+1e-5,"%s: %v of it wet, not %v",c.name,load.volume/whole,c.wet)
        if c.wet==0.5 && c.at.y<0 {
            // What is wet of it is on the side away from the air.
            from:=c.at.x>20?lean:hull
            solid:=math.Revolution{center=from.position,axis=from.axis,radius=from.radius,half=from.half,caps=from.caps}
            testing.expectf(t,math.revolution_depth(solid,center)<math.revolution_depth(solid,c.at)-0.1,"%s: its wet part is at %v",c.name,center)
        }
        body_destroy(&w,ball)
    }
    // Two tanks whose boxes meet and they do not are no overlap; moved together they are.
    a:=fluid_create(&w,{shape=.Round,position={100,0,0},axis=UP,radius=3,half=1,depth=2,density=1000,priority=5})
    b:=fluid_create(&w,{shape=.Round,position={104.8,0,4.8},axis=UP,radius=3,half=1,depth=2,density=1000,priority=5})
    testing.expect(t,math.aabb_overlaps(fluid_bounds(&w,a),fluid_bounds(&w,b)) && !fluids_meet(&w,a,b))
    moved,_:=fluid_desc(&w,b)
    moved.position={103,0,3}
    testing.expect(t,fluid_set(&w,b,moved) && fluids_meet(&w,a,b))
    // What has no size, no axis or waves is refused.
    nan:=cmath.nan_f32()
    for change in 0..<7 {
        bad:=tank
        switch change {
        case 0: bad.radius=0
        case 1: bad.half=0
        case 2: bad.axis={}
        case 3: bad.depth=0
        case 4: bad.radius=nan
        case 5: bad.axis={nan,1,0}
        case 6: bad.waves.ripple_cell=0.5
        }
        testing.expectf(t,fluid_create(&w,bad)=={},"change %d is refused",change)
    }
    lines:[256]Debug_Line
    out:=Debug_Draw{lines=lines[:]}
    fluids_only:World
    testing.expect(t,test_world(&fluids_only))
    defer world_destroy(&fluids_only)
    fluid_create(&fluids_only,hull)
    world_debug_draw(&fluids_only,&out,{.Fluids})
    testing.expect(t,out.line_count>20 && out.lines_dropped==0)
    for line in lines[:out.line_count] {testing.expect(t,line.kind==.Dry && abs(math.revolution_depth({center=hull.position,axis=hull.axis,radius=3,half=8,caps=true},line.a))<1e-3)}
}

// A swimmer is in the water of a round tank between its walls and its surface, and dry in a bubble of the sea.
@(test)
a_swimmer_is_in_a_round_tank_and_dry_in_a_round_bubble :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_character_world(&w))
    defer world_destroy(&w)
    ocean(&w,-50)
    fluid_create(&w,{shape=.Round,position={0,0,0},axis=UP,radius=3,half=4,depth=8,density=1000})
    fluid_create(&w,{shape=.Round,position={0,-70,0},axis=UP,radius=4,caps=true,depth=8,priority=1})
    for c in ([]struct{name:string,feet:Vec3,submersion:f32}{
        {"in the tank",{1,-1,1},1},
        {"in the corner of its box",{2.8,-1,2.8},0},
        {"out of its surface",{0,5,0},0},
        {"in the bubble",{0,-71,0},0},
        {"under the sea beside it",{3.8,-71,3.8},1},
    }) {
        ch:=character_create(&w,CHARACTER_DESC_DEFAULT,c.feet)
        body,_:=character_get(&w,ch)
        owner,_:=body_get(&w,body.body)
        character_fluid_keep(&w,body,owner)
        testing.expectf(t,abs(body.state.submersion-c.submersion)<1e-3,"%s: %v of it under, not %v",c.name,body.state.submersion,c.submersion)
        character_destroy(&w,ch)
    }
}
