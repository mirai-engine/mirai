package mirai_physics

import cmath "core:math"
import "core:fmt"
import "core:slice"
import "core:testing"
import "core:time"

// A glass the tests move: a cylinder of radius R and height `rim`, filled to h, its floor at x.
@(private="file")
Glass :: struct {
    desc:Fluid_Desc,
    points:[FLUID_PATH_POINTS]Path_Point,
    count:int,
    fluid:Fluid_Handle,
}

@(private="file")
glass_make :: proc(w:^World,pairs:[][2]f32,volume,density,viscosity:f32,motion:=Fluid_Motion.Mechanical) -> (g:Glass) {
    for p,i in pairs {g.points[i].position={p.x,p.y,0}}
    g.count=len(pairs)
    g.desc={shape=.Vessel,density=density,viscosity=viscosity,volume=volume,motion=motion}
    g.fluid=fluid_create(w,g.desc,g.points[:g.count])
    return
}

@(private="file")
glass_move :: proc(w:^World,g:^Glass,x:f32) -> bool {
    g.desc.position.x=x
    return fluid_set(w,g.fluid,g.desc,g.points[:g.count])
}

@(private="file")
glass_wave :: proc(w:^World,g:Glass) -> [2]f32 {
    f,_:=fluid_read(w,g.fluid)
    return f!=nil?f.slosh:{}
}

// SLOSH_XI is the first root of the slope of J1, the 1.841 of Dodge (eq. 1.41); the mode of the surface is
// as high as the wave at the wall, flat across the wall there, and nothing on the axis or across the way it
// leans.
@(test)
the_mode_is_of_the_first_root_of_the_slope_of_j1 :: proc(t:^testing.T) {
    s:=f32(SLOSH_XI*SLOSH_XI)
    value,slope:=slosh_mode(s)
    // J1(u) = u f(u^2), so J1'(u) = f + 2 s f'(s).
    testing.expectf(t,abs(value+2*s*slope)<1e-6,"J1'(xi) = %v",value+2*s*slope)
    testing.expectf(t,abs(SLOSH_XI-1.841)<5e-4,"xi %v against Dodge's 1.841",SLOSH_XI)
    wave:=[2]f32{0.01,0}
    height,tilt:=slosh_surface(wave,{},0.1,0.1,0)
    expect_near(t,height,0.01,1e-7)
    expect_near(t,tilt.x,0,1e-5)
    height,_=slosh_surface(wave,{},0.1,0,0)
    testing.expect_value(t,height,0)
    height,_=slosh_surface(wave,{},0.1,0,0.07)
    testing.expect_value(t,height,0)
    // Down at the far wall as much as up at the near one.
    height,_=slosh_surface(wave,{},0.1,-0.1,0)
    expect_near(t,height,-0.01,1e-7)
}

// Knocked once, the liquid of a cylinder rings at the frequency of Dodge eq. 1.40, w^2 = g xi tanh(xi h/R) / R,
// and dies away by the damping ratio of his eq. 2.6a, measured by the decrement of its peaks.
@(test)
a_knocked_glass_rings_and_dies_away_as_dodge_says :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,h,g:f32=0.1,0.15,9.81
    world_set_gravity(&w,{0,-g,0})
    density,viscosity:f32=1000,0.1 // nu = 1e-4 m2/s, some 25 times water
    glass:=glass_make(&w,{{R,0},{R,0.3}},PI*R*R*h,density,viscosity)
    if !testing.expect(t,glass.fluid!={}) {return}
    dt:=f32(1.0/240)
    for _ in 0..<3 {world_step(&w,dt)}
    // A centimetre over one step, and still again.
    testing.expect(t,glass_move(&w,&glass,0.01))
    STEPS::2400
    waves:[STEPS]f32
    for i in 0..<STEPS {
        world_step(&w,dt)
        waves[i]=glass_wave(&w,glass).x
    }
    // Dodge, with his own xi.
    omega:=cmath.sqrt(f64(g)*1.841/f64(R)*cmath.tanh(1.841*f64(h)/f64(R)))
    Re1:=f64(viscosity/density)/cmath.sqrt(f64(g)*f64(R)*f64(R)*f64(R))
    x:=1.84*f64(h)/f64(R)
    gamma:=0.79*cmath.sqrt(Re1)*(1+0.318/cmath.sinh(x)*(1+(1-f64(h)/f64(R))/cmath.cosh(x)))
    // The period, from the crossings upward.
    first,last:f64=-1,-1
    crossings:=0
    for i in 1..<STEPS {
        if !(waves[i-1]<0 && waves[i]>=0) {continue}
        at:=f64(i-1)+f64(waves[i-1])/f64(waves[i-1]-waves[i])
        if first<0 {first=at}
        last=at
        crossings+=1
    }
    if !testing.expect(t,crossings>4,"it rings") {return}
    period:=(last-first)/f64(crossings-1)*f64(dt)
    damped:=omega*cmath.sqrt(1-gamma*gamma)
    testing.expectf(t,abs(period*damped/(2*PI)-1)<1e-3,"period %v s, Dodge %v s",period,2*PI/damped)
    // The decrement of the peaks of the wave over its periods: ln(a0/an)/n = 2 pi gamma / sqrt(1 - gamma^2).
    peaks:[64]f32
    count:=0
    for i in 1..<STEPS-1 {
        if waves[i]>waves[i-1] && waves[i]>=waves[i+1] && waves[i]>0 && count<len(peaks) {
            peaks[count]=waves[i]
            count+=1
        }
    }
    if !testing.expect(t,count>6,"it peaks") {return}
    n:=f64(count-2)
    measured:=cmath.ln(f64(peaks[1])/f64(peaks[count-1]))/n
    testing.expectf(t,abs(measured/(2*PI*gamma/cmath.sqrt(1-gamma*gamma))-1)<0.02,"decrement %v, Dodge %v (gamma %v)",measured,2*PI*gamma/cmath.sqrt(1-gamma*gamma),gamma)
}

// Under a gravity that leans, the liquid settles where the gravity across pushes it, as a vessel that accelerates
// the other way: the first mode takes the share 2 / (xi^2 - 1) of the tilt R gx / g of the level surface, whatever
// the depth.
@(test)
a_steady_push_tilts_the_surface_by_the_share_of_the_first_mode :: proc(t:^testing.T) {
    for h in ([]f32{0.05,0.2}) {
        w:World
        testing.expect(t,test_world(&w))
        defer world_destroy(&w)
        R,g,across:f32=0.1,9.81,0.5
        world_set_gravity(&w,{across,-g,0})
        glass:=glass_make(&w,{{R,0},{R,0.3}},PI*R*R*h,1000,2)
        for _ in 0..<1200 {world_step(&w,1.0/120)}
        share:=2/(f32(SLOSH_XI)*f32(SLOSH_XI)-1)
        wave:=glass_wave(&w,glass)
        testing.expectf(t,abs(wave.x/(share*R*across/g)-1)<1e-3 && wave.y==0,"depth %v: wave %v, the first mode of the tilt %v",h,wave,share*R*across/g)
        expect_near(t,share,0.8368,1e-4)
        // Its surface rises toward +x, and a point there feels it.
        height,normal,ok:=fluid_surface(&w,glass.fluid,0.09,0)
        testing.expect(t,ok && height>h && normal.x<0,"higher and leaning where the gravity pushes")
    }
}

// The vessel stands for the cylinder of its free surface and of the depth that holds its volume. Of a cone of 45
// degrees, its tip down, the exact first mode is phi = x z: harmonic, with no flow through the wall r = z (the
// gradient (z, 0, x) against the normal (x/r, y/r, -1)/sqrt 2 is x (z/r - 1) = 0) and, at the surface z = h,
// w^2 phi = g dphi/dz gives w^2 = g / h. The cylinder comes within 1 %.
@(test)
a_cone_sloshes_near_its_exact_frequency :: proc(t:^testing.T) {
    level,g:f32=0.15,9.81
    points:=[]Path_Point{{position={0,0,0}},{position={0.3,0.3,0}}}
    radius,depth:=slosh_cylinder(points,level,PI*level*level*level/3)
    expect_near(t,radius,level,1e-6)
    expect_near(t,depth,level/3,1e-6)
    omega,_,_:=slosh_mode_of(radius,depth,g,0)
    exact:=cmath.sqrt(f64(g)/f64(level))
    testing.expectf(t,abs(omega/exact-1)<0.01,"w %v, exact %v",omega,exact)
}

// A vessel that does not move holds still to the bit, as one whose liquid never sloshes; one that holds still
// does not slosh however it moves; and only a vessel sloshes.
@(test)
a_vessel_that_stands_holds_still :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    pairs:=[][2]f32{{0.05,0},{0.05,0.2}}
    moving:=glass_make(&w,pairs,PI*0.05*0.05*0.1,1000,0.001)
    still:=glass_make(&w,pairs,PI*0.05*0.05*0.1,1000,0.001,.Still)
    testing.expect(t,glass_move(&w,&still,1))
    testing.expect(t,glass_move(&w,&moving,1))
    for i in 0..<120 {
        world_step(&w,1.0/60)
        if i==30 {testing.expect(t,glass_move(&w,&still,1.2))}
    }
    testing.expect_value(t,glass_wave(&w,moving),[2]f32{})
    testing.expect_value(t,glass_wave(&w,still),[2]f32{})
    a,na,_:=fluid_surface(&w,moving.fluid,1.02,0.01)
    b,nb,_:=fluid_surface(&w,still.fluid,1.22,0.01)
    testing.expect(t,a==b && na==nb && na==UP,"the same level")
    testing.expect_value(t,fluid_create(&w,{shape=.Prism,density=1000,depth=1,motion=.Mechanical},{{position={0,0,0}},{position={1,0,0}},{position={0,0,1}}}),Fluid_Handle{})
}

// However hard it is shaken, the wave at the wall stays between the floor and the rim.
@(test)
the_wave_stays_in_its_vessel :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,h,rim:f32=0.05,0.08,0.1
    glass:=glass_make(&w,{{R,0},{R,rim}},PI*R*R*h,1000,0.001)
    for i in 0..<240 {
        testing.expect(t,glass_move(&w,&glass,i%2==0?0:0.2))
        world_step(&w,1.0/60)
        wave:=glass_wave(&w,glass)
        testing.expectf(t,cmath.sqrt(wave.x*wave.x+wave.y*wave.y)<=rim-h+1e-6,"step %d: wave %v",i,wave)
    }
    bounds:=fluid_bounds(&w,glass.fluid)
    expect_near(t,bounds.max.y,rim,1e-6)
}

// The sloshing is state of the world: a world put back from a copy shakes it as it did.
@(test)
the_sloshing_is_state_of_the_world :: proc(t:^testing.T) {
    w,kept:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    defer world_destroy(&kept)
    glass:=glass_make(&w,{{0.08,0},{0.08,0.3}},PI*0.08*0.08*0.12,1000,0.001)
    shake :: proc(w:^World,g:^Glass,from,to:int) {
        for i in from..<to {
            glass_move(w,g,0.02*f32(cmath.sin(f64(i)*0.2)))
            world_step(w,1.0/60)
        }
    }
    shake(&w,&glass,0,30)
    if !testing.expect(t,test_keep(&kept,&w)) {return}
    shake(&w,&glass,30,90)
    first:=glass_wave(&w,glass)
    testing.expect(t,test_restore(&w,&kept))
    shake(&w,&glass,30,90)
    testing.expect(t,first!={} && glass_wave(&w,glass)==first,"the same wave again")
}

// 64 glasses shaken, as many fluids as a world holds by default: what the step of their sloshing takes alone
// (fluid_sloshes_step), and what moving them takes (fluid_set, which finds each level again), on one thread.
@(test)
bench_sloshing :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    w:=new(World)
    defer free(w)
    if !test_world(w) {return}
    defer world_destroy(w)
    glasses:[64]Glass
    for &g,i in glasses {
        g=glass_make(w,{{0.08,0},{0.08,0.2}},PI*0.08*0.08*0.12,1000,0.001)
        g.desc.position.z=f32(i)
    }
    STEPS::2400
    sloshing,moving:[STEPS]f64
    for step in 0..<STEPS {
        lap:=time.tick_now()
        for &g,i in glasses {glass_move(w,&g,0.02*f32(cmath.sin(f64(step)*0.2+f64(i))))}
        moving[step]=time.duration_microseconds(time.tick_since(lap))
        lap=time.tick_now()
        fluid_sloshes_step(w,1.0/60)
        sloshing[step]=time.duration_microseconds(time.tick_since(lap))
    }
    slice.sort(sloshing[:])
    slice.sort(moving[:])
    fmt.printfln("BENCH 64 glasses sloshing: the step %.2f us median (%.3f us a glass, best %.2f), moving them %.2f us median",
        sloshing[STEPS/2],sloshing[STEPS/2]/64,sloshing[0],moving[STEPS/2])
    testing.expect(t,glass_wave(w,glasses[0])!={})
}

// The second mode (SLOSH_XI2, Dodge table 3.2's 5.329): the second root of the slope of J1; its wave is as high
// as wave2 at the wall, nothing on the axis and at the node where J1 crosses 0 (j1,1 = 3.8317 of R/xi2 * xi2),
// where the first mode's is not; and a glass moved by a step rings it at its frequency, w2^2 = g xi2
// tanh(xi2 h/R) / R, the first damping ratio.
@(test)
the_second_mode_rings_at_its_own_frequency :: proc(t:^testing.T) {
    s:=f32(SLOSH_XI2*SLOSH_XI2)
    value,slope:=slosh_mode(s)
    testing.expectf(t,abs(value+2*s*slope)<1e-5,"J1'(xi2) = %v",value+2*s*slope)
    testing.expectf(t,abs(SLOSH_XI2-5.329)<3e-3,"xi2 %v against Dodge's 5.329",SLOSH_XI2)
    R:=f32(0.1)
    wall,_:=slosh_surface({},{0.01,0},R,R,0)
    expect_near(t,wall,0.01,1e-6)
    node:=R*3.8317060/SLOSH_XI2
    at_node,_:=slosh_surface({},{0.01,0},R,node,0)
    testing.expectf(t,abs(at_node)<1e-6,"at the node %v: %v",node,at_node)
    first,_:=slosh_surface({0.01,0},{},R,node,0)
    testing.expectf(t,first>0.002,"the first mode there %v",first)
    // A glass 10 cm across the radius, 10 cm deep, moved once by 1 cm: count its second wave's crossings.
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    g:=glass_make(&w,[][2]f32{{R,0},{R,0.3}},PI*R*R*0.1,1000,0)
    for _ in 0..<3 {world_step(&w,1.0/240)}
    testing.expect(t,glass_move(&w,&g,0.01))
    world_step(&w,1.0/240)
    testing.expect(t,glass_move(&w,&g,0.01))
    crossings,first_at,last_at:=0,-1,-1
    was:f32
    for i in 0..<960 {
        world_step(&w,1.0/240)
        f,_:=fluid_read(&w,g.fluid)
        if i>2 && (was<0)!=(f.slosh2.x<0) {
            crossings+=1
            if first_at<0 {first_at=i}
            last_at=i
        }
        was=f.slosh2.x
    }
    omega,_,_:=slosh_mode_of(R,0.1,-w.gravity.y,0,SLOSH_XI2)
    period:=2*f64(last_at-first_at)/f64(crossings-1)/240
    testing.expectf(t,crossings>20 && abs(period*omega/(2*cmath.PI)-1)<0.02,"%v crossings, period %v s against %v",crossings,period,2*cmath.PI/omega)
}

// Dodge's rectangular tank (table 3.1), 0.4 m wide, 0.2 m deep, by hand: k = pi / 0.4 = 7.854, tanh(k h) = 0.91715,
// w = sqrt(9.81 k tanh(k h)) = 8.4065 rad/s, the slosh mass 8 a tanh(k h) / (pi^3 h) = 0.47327 of the liquid, and the
// wave at the wall 4 tanh(k h) / pi = 1.16775 times its motion; the second mode's k three times as large.
@(test)
a_box_rings_as_dodges_rectangular_tank :: proc(t:^testing.T) {
    omega,_,gain:=slosh_box_mode(0.4,0.2,9.81,0,0)
    testing.expectf(t,abs(omega/8.4065-1)<1e-4 && abs(gain/1.16775-1)<1e-4,"w %v, gain %v",omega,gain)
    testing.expectf(t,abs(slosh_box_share(0.4,0.2,0)/0.47327-1)<1e-4,"share %v",slosh_box_share(0.4,0.2,0))
    second,_,_:=slosh_box_mode(0.4,0.2,9.81,0,1)
    k2:=3*f64(PI)/0.4
    testing.expectf(t,abs(second/cmath.sqrt(9.81*k2*cmath.tanh(k2*0.2))-1)<1e-6,"second %v",second)
}

// A box under a gravity tilted across both its sides settles its first mode at the share of the tilted surface it
// takes, 8 / pi^2 of the half width times the tilt along each (the sine series of x over a side), and a point
// toward +x and +z sees its surface higher.
@(test)
a_tilted_box_settles_on_each_side :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    A,b,g:=f32(0.15),f32(0.08),f32(9.81)
    tilt:=[2]f32{0.5,0.3}
    world_set_gravity(&w,{tilt.x,-g,tilt.y})
    points:[2]Path_Point
    points[0].position,points[1].position={A,0,0},{A,0.2,0}
    fluid:=fluid_create(&w,{shape=.Vessel,density=1000,viscosity=2,volume=4*A*b*0.05,motion=.Mechanical,box=b},points[:])
    for _ in 0..<1200 {world_step(&w,1.0/120)}
    f,_:=fluid_read(&w,fluid)
    if !testing.expect(t,f!=nil) {return}
    share:=8/(f32(PI)*f32(PI))
    want:=[2]f32{share*A*tilt.x/g,share*b*tilt.y/g}
    testing.expectf(t,abs(f.slosh.x/want.x-1)<1e-3 && abs(f.slosh.y/want.y-1)<1e-3,"wave %v, the first mode of the tilt %v",f.slosh,want)
    height,normal,ok:=fluid_surface(&w,fluid,0.12,0.06)
    testing.expect(t,ok && height>0.05 && normal.x<0 && normal.z<0,"higher toward +x and +z")
}

// A box rolled 0.1 rad about its z, +x side up, under a plain gravity settles its liquid toward -x, its first mode
// at 8 / pi^2 of the half width times tan 0.1: the gravity of its own frame, g sin 0.1 across against g cos 0.1 down.
@(test)
a_rolled_box_leans_its_liquid_to_the_low_side :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    world_set_gravity(&w,{0,-9.81,0})
    A,b,tilt:=f32(0.15),f32(0.08),f32(0.1)
    points:[2]Path_Point
    points[0].position,points[1].position={A,0,0},{A,0.2,0}
    fluid:=fluid_create(&w,{shape=.Vessel,density=1000,viscosity=2,volume=4*A*b*0.05,motion=.Mechanical,box=b,tilt=tilt},points[:])
    for _ in 0..<1200 {world_step(&w,1.0/120)}
    f,_:=fluid_read(&w,fluid)
    if !testing.expect(t,f!=nil) {return}
    want:=-8/(f32(PI)*f32(PI))*A*cmath.tan(tilt)
    testing.expectf(t,abs(f.slosh.x/want-1)<1e-3 && abs(f.slosh.y)<1e-6,"wave %v, the first mode of the roll %v",f.slosh,want)
    // Round vessels and rolls of 90 degrees or more are refused.
    testing.expect(t,!fluid_desc_valid({shape=.Vessel,density=1000,volume=0.001,tilt=0.1},points[:]))
    testing.expect(t,!fluid_desc_valid({shape=.Vessel,density=1000,volume=0.001,box=b,tilt=2},points[:]))
}
