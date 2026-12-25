package mirai_physics

import cmath "core:math"
import "core:testing"

// A cart of 1 kg on ice carries a cylinder of water 16 cm across and 8 cm deep (1.6 kg, h/R 1: 43 % of it
// sloshes in the first mode and 1.4 % in the second, Dodge table 3.2). Its mass takes the rigid rest of the liquid; pushed to 0.3 m/s, the cart and the
// slosh mass trade their momentum through the spring, which stays the same (Dodge eq. 3.4b: no force from
// outside across), and their energy does not grow from the step's lag; the cart's speed swings as the liquid
// sloshes, and keeps swinging (the water here has no viscosity). Without the liquid coupled, the cart would glide
// at 0.3 m/s.
@(test)
a_cart_carrying_water_trades_its_momentum_with_the_slosh :: proc(t:^testing.T) {
    w:World
    if !testing.expect(t,test_world(&w)) {return}
    defer world_destroy(&w)
    test_ground(&w)
    body:=BODY_DESC_DEFAULT
    body.position={0,0.05,0}
    body.sleep_disabled=true
    cart:=body_create(&w,body)
    box:=SHAPE_DESC_DEFAULT
    box.geometry=Box{{0.1,0.05,0.1}}
    box.density=250
    box.friction=0
    shape_create(&w,cart,box)
    dry:=body_mass(&w,cart)
    R,h:=f32(0.08),f32(0.08)
    profile:=[2]Path_Point{{position={R,0,0}},{position={R,0.2,0}}}
    vessel:=Fluid_Desc{shape=.Vessel,position={0,0.1,0},density=1000,volume=cmath.PI*R*R*h,motion=.Mechanical,carrier=cart}
    fluid:=fluid_create(&w,vessel,profile[:])
    if !testing.expect(t,fluid!={}) {return}
    f,_:=fluid_read(&w,fluid)
    liquid:=f.volume*f.density
    share:=slosh_mass_share(f.slosh_radius,f.slosh_depth)
    testing.expectf(t,abs(share-0.432)<0.005,"m1 / m %v",share)
    second:=slosh_mass_share(f.slosh_radius,f.slosh_depth,SLOSH_XI2)
    testing.expectf(t,abs(second-0.0137)<0.0005,"m2 / m %v",second)
    sloshing:=liquid*(share+second)
    testing.expectf(t,abs(body_mass(&w,cart)-(dry+liquid-sloshing))<1e-4,"the cart weighs %v: dry %v and the rigid %v",body_mass(&w,cart),dry,liquid-sloshing)
    ride :: proc(t:^testing.T,w:^World,cart:Body_Handle,fluid:Fluid_Handle,vessel:^Fluid_Desc,profile:[]Path_Point) {
        vessel.position=body_position(w,cart)+{0,0.05,0}
        testing.expect(t,fluid_set(w,fluid,vessel^,profile))
        world_step(w,1.0/60)
    }
    // At rest, then a push: the liquid feels it the step after.
    for _ in 0..<10 {ride(t,&w,cart,fluid,&vessel,profile[:])}
    body_set_linear_velocity(&w,cart,{0.3,0,0})
    ride(t,&w,cart,fluid,&vessel,profile[:])
    momentum :: proc(w:^World,cart:Body_Handle,fluid:Fluid_Handle,liquid:f32) -> (p,energy:f64) {
        f,_:=fluid_read(w,fluid)
        V:=f64(body_linear_velocity(w,cart).x)
        M:=f64(body_mass(w,cart))
        p,energy=M*V,0.5*M*V*V
        for xi,n in SLOSH_XIS {
            omega,_,gain:=slosh_mode_of(f.slosh_radius,f.slosh_depth,-w.gravity.y,0,xi)
            mn:=f64(liquid*slosh_mass_share(f.slosh_radius,f.slosh_depth,xi))
            wave,rate:=slosh_state(f,n)
            xn,vn:=f64(wave.x)/gain,f64(rate.x)/gain
            p+=mn*(V+vn)
            energy+=0.5*mn*(V+vn)*(V+vn)+0.5*mn*omega*omega*xn*xn
        }
        return
    }
    p0,e0:=momentum(&w,cart,fluid,liquid)
    slowest,fastest:=f32(1e9),f32(0)
    for _ in 0..<1200 {
        ride(t,&w,cart,fluid,&vessel,profile[:])
        v:=body_linear_velocity(&w,cart).x
        slowest,fastest=min(slowest,v),max(fastest,v)
        p,e:=momentum(&w,cart,fluid,liquid)
        testing.expectf(t,abs(p/p0-1)<0.005,"momentum %v against %v",p,p0)
        testing.expectf(t,e<=e0*1.002 && e>=e0*0.99,"energy %v against %v",e,e0)
    }
    testing.expectf(t,fastest-slowest>0.05,"the cart's speed swings from %v to %v",slowest,fastest)
}

// A body asleep stays asleep under the liquid it carries (making the vessel woke it, as a fluid wakes what it
// covers), and the liquid leaves its mass when no longer carried or destroyed.
@(test)
carried_liquid_wakes_nothing_and_needs_a_carrier :: proc(t:^testing.T) {
    w:World
    if !testing.expect(t,test_world(&w)) {return}
    defer world_destroy(&w)
    cart:=body_create(&w,BODY_DESC_DEFAULT)
    box:=SHAPE_DESC_DEFAULT
    box.geometry=Box{{0.1,0.05,0.1}}
    shape_create(&w,cart,box)
    profile:=[2]Path_Point{{position={0.05,0,0}},{position={0.05,0.2,0}}}
    vessel:=Fluid_Desc{shape=.Vessel,position={0,0.05,0},density=1000,volume=0.0005,motion=.Mechanical,carrier=cart}
    fluid:=fluid_create(&w,vessel,profile[:])
    body_set_awake(&w,cart,false)
    world_step(&w,1.0/60)
    testing.expect(t,!body_is_awake(&w,cart))
    before:=body_mass(&w,cart)
    vessel.carrier={}
    testing.expect(t,fluid_set(&w,fluid,vessel,profile[:]))
    testing.expectf(t,body_mass(&w,cart)<before,"the cart lets go of the liquid: %v from %v",body_mass(&w,cart),before)
    fluid_destroy(&w,fluid)
    vessel.carrier=cart
    fluid=fluid_create(&w,vessel,profile[:])
    heavy:=body_mass(&w,cart)
    fluid_destroy(&w,fluid)
    testing.expectf(t,body_mass(&w,cart)<heavy,"destroyed, the liquid leaves the cart: %v from %v",body_mass(&w,cart),heavy)
}

// A cart slower than the sleep threshold stays awake while its water sloshes, and sleeps once it settles: sent
// at 0.04 m/s with its water swinging, it keeps moving, where it slept within a second before.
@(test)
a_cart_whose_water_sloshes_stays_awake :: proc(t:^testing.T) {
    w:World
    if !testing.expect(t,test_world(&w)) {return}
    defer world_destroy(&w)
    test_ground(&w)
    on_ice:=BODY_DESC_DEFAULT
    on_ice.position={0,0.05,0}
    cart:=body_create(&w,on_ice)
    box:=SHAPE_DESC_DEFAULT
    box.geometry=Box{{0.2,0.05,0.15}}
    box.density=250
    box.friction=0
    shape_create(&w,cart,box)
    R:=f32(0.08)
    profile:=[2]Path_Point{{position={R,0,0}},{position={R,0.2,0}}}
    vessel:=Fluid_Desc{shape=.Vessel,position={0,0.1,0},density=1000,viscosity=1e-3,volume=cmath.PI*R*R*0.08,motion=.Mechanical,carrier=cart}
    fluid:=fluid_create(&w,vessel,profile[:])
    ride :: proc(t:^testing.T,w:^World,cart:Body_Handle,fluid:Fluid_Handle,vessel:^Fluid_Desc,profile:[]Path_Point) {
        vessel.position=body_position(w,cart)+{0,0.05,0}
        testing.expect(t,fluid_set(w,fluid,vessel^,profile))
        world_step(w,1.0/60)
    }
    for _ in 0..<10 {ride(t,&w,cart,fluid,&vessel,profile[:])}
    body_set_linear_velocity(&w,cart,{0.04,0,0})
    for _ in 0..<180 {ride(t,&w,cart,fluid,&vessel,profile[:])}
    testing.expect(t,body_is_awake(&w,cart),"asleep with its water swinging")
    testing.expectf(t,body_position(&w,cart).x>0.05,"the cart went %v m",body_position(&w,cart).x)
}

// Where Dodge's table 3.2 puts the masses of a cylinder (d = 2R): mn at Hn - Ln over the liquid's center, taken
// here from the table's own terms as printed, Hn = h/2 - (d/2xi)(tanh(xi h/d) - 1/sinh(2 xi h/d)) and
// Ln = d/(2 xi tanh(2 xi h/d)) (book p. 48), and at h/R 1 -0.2888 R and +0.1285 R for the two modes, read off them by
// hand; m0 under it so they keep that center; a thin film's m1 sits at its floor, -h/2.
@(test)
the_slosh_mass_sits_where_dodge_puts_it :: proc(t:^testing.T) {
    for depth in ([]f64{0.02,0.08,0.16,0.4}) {
        R,xi:=0.08,f64(SLOSH_XI)
        x:=xi*depth/R
        d:=2*R
        H1:=depth/2-d/(2*xi)*(cmath.tanh(xi*depth/d)-1/cmath.sinh(2*xi*depth/d))
        L1:=d/(2*xi*cmath.tanh(2*xi*depth/d))
        _=x
        got:=f64(slosh_mass_height(f32(R),f32(depth)))
        testing.expectf(t,abs(got-(H1-L1))<1e-6,"h/R %v: m1 at %v, the table %v",depth/R,got,H1-L1)
    }
    testing.expectf(t,abs(slosh_mass_height(1,1e-4)/1e-4+0.5)<1e-3,"a film: %v",slosh_mass_height(1,1e-4))
    testing.expectf(t,abs(slosh_mass_height(1,1)+0.2888)<1e-3,"h/R 1, mode 1: %v",slosh_mass_height(1,1))
    testing.expectf(t,abs(slosh_mass_height(1,1,SLOSH_XI2)-0.1285)<1e-3,"h/R 1, mode 2: %v",slosh_mass_height(1,1,SLOSH_XI2))
    // The cart's mass takes m0 at H0 under the center, which with m1 and m2 over it is the liquid's center.
    w:World
    if !testing.expect(t,test_world(&w)) {return}
    defer world_destroy(&w)
    cart:=body_create(&w,BODY_DESC_DEFAULT)
    R,h:=f32(0.08),f32(0.08)
    profile:=[2]Path_Point{{position={R,0,0}},{position={R,0.2,0}}}
    fluid:=fluid_create(&w,{shape=.Vessel,position={0,h,0},density=1000,volume=cmath.PI*R*R*h,motion=.Mechanical,carrier=cart},profile[:])
    f,_:=fluid_read(&w,fluid)
    rigid,at:=body_carried(&w,0,100) // a body heavy enough that its slosh masses all resist apart
    liquid,_,center:=fluid_liquid(f)
    moment:=rigid*at.y
    for xi in SLOSH_XIS {
        moment+=liquid*slosh_mass_share(f.slosh_radius,f.slosh_depth,xi)*(center.y+slosh_mass_height(f.slosh_radius,f.slosh_depth,xi))
    }
    testing.expectf(t,abs(moment/liquid-center.y)<1e-6,"m0 at %v and the slosh masses keep %v: %v",at.y,center.y,moment/liquid)
}

// Up and down the slosh mass moves with its vessel: a body that carries water and is lifted by a steady force
// rises as the body and all its liquid would, (F - (M + m1) g) / (M + m1), not as the body and m0 alone; and its
// own liquid does not drag it as still water (it did, to half that speed).
@(test)
the_slosh_mass_rides_up_and_down_with_its_vessel :: proc(t:^testing.T) {
    w:World
    if !testing.expect(t,test_world(&w)) {return}
    defer world_destroy(&w)
    desc:=BODY_DESC_DEFAULT
    desc.sleep_disabled=true
    lift:=body_create(&w,desc)
    box:=SHAPE_DESC_DEFAULT
    box.geometry=Box{{0.2,0.05,0.2}}
    box.density=500
    shape_create(&w,lift,box)
    R,h:=f32(0.08),f32(0.04)
    profile:=[2]Path_Point{{position={R,0,0}},{position={R,0.2,0}}}
    vessel:=Fluid_Desc{shape=.Vessel,position={0,0.05+h,0},density=1000,volume=cmath.PI*R*R*h,motion=.Mechanical,carrier=lift}
    fluid:=fluid_create(&w,vessel,profile[:])
    f,_:=fluid_read(&w,fluid)
    liquid,sloshing,_:=fluid_liquid(f)
    M:=body_mass(&w,lift)
    testing.expectf(t,sloshing>0.3*liquid && sloshing<0.5*M,"m1 %v of %v, the body %v",sloshing,liquid,M)
    g:=-w.gravity.y
    F:=2*(M+sloshing)*g
    for _ in 0..<60 {
        vessel.position=body_position(&w,lift)+{0,0.05+h,0}
        testing.expect(t,fluid_set(&w,fluid,vessel,profile[:]))
        body_apply_force(&w,lift,{0,F,0})
        world_step(&w,1.0/60)
    }
    want:=(F-(M+sloshing)*g)/(M+sloshing)
    got:=body_linear_velocity(&w,lift).y
    testing.expectf(t,abs(got/want-1)<0.02,"after 1 s at %v m/s, as the whole %v (the body and m0 alone %v)",got,want,(F-(M+sloshing)*g)/M)
}

// A light tray heavy with shallow water (100 g, 500 g of water, its slosh masses far over half the tray): what of
// them the lagged vertical resistance may not take is in the body's mass, so it falls free at g, not faster, and its
// slosh masses' weight is all there.
@(test)
a_light_vessel_heavy_with_liquid_falls_at_g :: proc(t:^testing.T) {
    w:World
    if !testing.expect(t,test_world(&w)) {return}
    defer world_destroy(&w)
    desc:=BODY_DESC_DEFAULT
    desc.sleep_disabled=true
    tray:=body_create(&w,desc)
    box:=SHAPE_DESC_DEFAULT
    box.geometry=Box{{0.15,0.005,0.15}}
    box.density=0.1/(0.3*0.01*0.3)
    shape_create(&w,tray,box)
    R:=f32(0.13)
    h:=f32(0.5e-3/(cmath.PI*f64(R)*f64(R)))
    profile:=[2]Path_Point{{position={R,0,0}},{position={R,0.05,0}}}
    vessel:=Fluid_Desc{shape=.Vessel,position={0,0.005+h,0},density=1000,volume=cmath.PI*R*R*h,motion=.Mechanical,carrier=tray}
    fluid:=fluid_create(&w,vessel,profile[:])
    f,_:=fluid_read(&w,fluid)
    liquid,sloshing,_:=fluid_liquid(f)
    testing.expectf(t,sloshing>liquid*0.8 && f.resisting<0.5,"slosh masses %v of %v, resisting %v",sloshing,liquid,f.resisting)
    for _ in 0..<30 {
        vessel.position=body_position(&w,tray)+{0,0.005+h,0}
        testing.expect(t,fluid_set(&w,fluid,vessel,profile[:]))
        world_step(&w,1.0/60)
    }
    g:=-w.gravity.y
    got:=body_linear_velocity(&w,tray).y
    want:=-g*0.5
    testing.expectf(t,abs(got/want-1)<0.02,"after 0.5 s falling at %v m/s, free fall %v",got,want)
}
