package mirai_physics

import cmath "core:math"
import "core:time"
import math "mirai:std/math"

// The liquid of a vessel that moves (Fluid_Motion.Mechanical): the first two antisymmetric modes of its sloshing,
// as the equivalent mechanical model puts it, a mass on a spring for each across each way of the ground (Dodge 2000,
// The New "Dynamic Behavior of Liquids in Moving Containers", SwRI, the revision of NASA SP-106, Abramson
// 1966). The vessel is the upright cylinder of the radius R of its free surface and of the depth h that holds
// its volume there, h = V / (pi R^2): of a cylinder, its own; of any other profile, an approximation that
// keeps the free surface, all a deep fill depends on (Dodge p. 61, note 10), and comes within 1 % of the exact
// frequency of a cone of 45 degrees (fluid_slosh_test.odin). Of that cylinder, with xi = SLOSH_XI:
//
//     the frequency        w^2 = g xi tanh(xi h / R) / R                          (Dodge eq. 1.40)
//     the slosh mass       m1 / m = 2 R tanh(xi h / R) / (xi (xi^2 - 1) h)       (Dodge table 3.2, Bauer 1964, d = 2R)
//     its motion           x1'' + 2 gamma w x1' + w^2 x1 = -X0''                  (Dodge eq. 3.15, no tilt)
//     the damping ratio    gamma = 0.79 sqrt(Re1) [1 + 0.318 / sinh(1.84 h/R) (1 + (1 - h/R) / cosh(1.84 h/R))],
//                          Re1 = nu / sqrt(g R^3)          (Mikishev & Dorozhkin 1961, Dodge eqs. 2.5, 2.6a)
//
// where X0 is where the vessel is and x1 where the mass is from it. The wave of the mode is
// eta(r, theta) = eta_w J1(xi r / R) / J1(xi) cos(theta), eta_w its height at the wall (Dodge eq. 1.40), and
// the liquid moves its center of mass as the model moves its mass (Dodge eqs. A.17, A.18):
// integral of x eta over the surface = pi R^3 eta_w J2(xi) / (xi J1(xi)) = pi R^3 eta_w / xi^2, since at a root
// of J1' J2 = J1 / xi, equal to V (m1 / m) x1. So eta_w = SLOSH_GAIN x1, with SLOSH_GAIN = 2 xi tanh(xi h / R) /
// (xi^2 - 1), and the wave at the wall moves as the mass does:
//
//     eta_w'' + 2 gamma w eta_w' + w^2 eta_w = -gain a
//
// a the acceleration of the vessel across, less the gravity across (a vessel under a tilted gravity sloshes as
// one that accelerates against it). Its vertical acceleration adds to g, as the frequency of a pendulum takes
// it (Dodge p. 43). The acceleration is that of the floor over the last two steps, constant over the step,
// which the step solves exactly: in the same steps on every machine, stable at any step and any damping.
//
// The second mode is the same with xi2 = SLOSH_XI2 (Dodge table 3.2: its frequency, mass and height), damped as
// the first, as Dodge does for want of a measured gamma2 (p. 50: gamma1 is the only one tests give reliably);
// its mass is about a thirtieth of the first's at h/R 1 (0.0137 against 0.432), and its wave narrower, rising
// toward the axis, where it is some 1.7 times its height at the wall (only the wall is held within the vessel).
// A carried vessel drives both at the first mode's mass height, where its body's motion is read (Dodge eq. 3.15
// has each mode's own Hn: declared).
//
// Left out, as the linear modes leave them: the modes past the second (a vessel tilted still settles to 0.84 +
// 0.07 of the tilt of the surface it would take: the shares 2 / (xi^2 - 1) of the two), a vessel that tilts (its
// liquid stays upright with it: Fluid_Vessel; a carried one's angular acceleration drives the slosh, below),
// swirl, breaking and spilling (the force the liquid puts back on a body that carries the vessel is in
// fluid_carried.odin). The wave at the wall stays within the level under it and the rim over it; the damping of
// Dodge holds while it is under about 0.1 R (p. 28), and the linear mode only while it is small.

// How the liquid in a vessel moves with it (Fluid_Desc.motion).
Fluid_Motion :: enum u32 {
    Still,      // level, whatever its vessel does
    Mechanical, // the first two modes of its sloshing, each a mass on a spring: some 400 flops a vessel a step
    Shallow,    // a sheet of shallow water over the vessel, SHALLOW_CELLS across (fluid_shallow.odin)
    Vof,        // a volume of fluid in the vessel, Fluid_Desc.cells across (fluid_vof.odin)
}

// The first root of dJ1(u)/du = 0, which Dodge gives as 1.841 (eq. 1.41): of the first antisymmetric mode of
// an upright cylinder. fluid_slosh_test.odin finds it again.
SLOSH_XI :: 1.8411838
// The second root, of the second antisymmetric mode, of J1' (Dodge eq. 1.41 gives 5.331; table 3.2 prints 5.329).
SLOSH_XI2 :: 5.3314428

@(private) SLOSH_TERMS :: 14 // of the series of J1(u)/u: its truncation under 1e-9 for u up to SLOSH_XI2; summed in f32, about 1e-7

// J1(u)/u as a power of s = u^2 and its derivative by s, by the series of J1 (NIST DLMF 10.2.2, Olver et al.):
// J1(u)/u = 1/2 sum (-1)^k (s/4)^k / (k! (k+1)!). Sums and products alone: the same bits on every machine.
slosh_mode :: proc "contextless" (s:f32) -> (value,slope:f32) {
    term:=f32(0.5)    // c_k s^k, c_k = (-1)^k / (2 4^k k! (k+1)!)
    bend:=f32(-1.0/16) // k c_k s^(k-1), from k = 1
    for k in 0..<SLOSH_TERMS {
        value+=term
        if k>0 {
            slope+=bend
            bend*=-0.25*s/(f32(k)*f32(k+2))
        }
        term*=-0.25*s/(f32(k+1)*f32(k+2))
    }
    return
}

// The height of the wave of the two modes over a point (dx, dz) from the axis of a vessel whose free surface
// has `radius`, `wave` and `wave2` the heights of each at the wall toward +x and +z, and its slope there
// (d/dx, d/dz): of each, eta = (wave . p) f(s) / (R f(xi^2)), f(s) = J1(u)/u, u = xi r / R.
slosh_surface :: proc "contextless" (wave,wave2:[2]f32,radius,dx,dz:f32) -> (height:f32,slope:[2]f32) {
    if !(radius>0) {return}
    for xi,n in ([2]f32{SLOSH_XI,SLOSH_XI2}) {
        w:=n==0?wave:wave2
        if w=={} {continue}
        squeeze:=xi*xi/(radius*radius)
        rim,_:=slosh_mode(xi*xi)
        value,change:=slosh_mode(squeeze*(dx*dx+dz*dz))
        norm:=1/(radius*rim)
        along:=w.x*dx+w.y*dz
        height+=along*value*norm
        // grad eta = (wave f(s) + (wave . p) 2 (xi/R)^2 f'(s) p) / (R f(xi^2)).
        bend:=along*2*squeeze*change
        slope+={(w.x*value+bend*dx)*norm,(w.y*value+bend*dz)*norm}
    }
    return
}

// The cylinder of the mode of a vessel of that profile filled to `level` with `volume`: the radius of its free
// surface and the depth that holds the volume under it. Zero for a surface without width.
@(private)
slosh_cylinder :: proc "contextless" (points:[]Path_Point,level,volume:f32) -> (radius,depth:f32) {
    radius,_=vessel_radius(points,level)
    if !(radius>0) || !(volume>0) {return 0,0}
    return radius,f32(f64(volume)/(cmath.PI*f64(radius)*f64(radius)))
}

// tanh of x at or over 0, by exp_det: 1 past where it rounds to 1.
@(private)
slosh_tanh :: proc "contextless" (x:f64) -> f64 {
    if x>20 {return 1}
    e:=math.exp_det_f64(-2*x)
    return (1-e)/(1+e)
}

// What a mode (xi, of the first by default) of a cylinder of that radius and depth is under gravity g (m/s2)
// for a liquid of kinematic viscosity nu (m2/s): its frequency w (rad/s), its damping ratio gamma (the first
// mode's for both) and the gain of the wave at the wall over the motion of its slosh mass. Zero frequency
// where it has none (no gravity, no width, no depth).
slosh_mode_of :: proc "contextless" (radius,depth,g,nu:f32,xi:f64=SLOSH_XI) -> (omega,gamma,gain:f64) {
    R,h:=f64(radius),f64(depth)
    if !(R>0) || !(h>0) || !(g>0) {return}
    deep:=slosh_tanh(xi*h/R)
    omega=cmath.sqrt(f64(g)*xi*deep/R)
    gain=2*xi*deep/(xi*xi-1)
    if nu>0 {
        // Dodge eq. 2.6a (Mikishev & Dorozhkin 1961), whose 1.84 is xi rounded as the correlation fitted it; past h/R of 20 its terms are
        // under 1e-15.
        x:=min(1.84*h/R,40)
        grow,fall:=math.exp_det_f64(x),math.exp_det_f64(-x)
        sinh,cosh:=0.5*(grow-fall),0.5*(grow+fall)
        // A film far shallower than wide (h/R under about 1e-17) rounds sinh to 0: it does not slosh.
        if !(sinh>0) {return 0,0,0}
        gamma=0.79*cmath.sqrt(f64(nu)/cmath.sqrt(f64(g)*R*R*R))*(1+0.318/sinh*(1+(1-h/R)/cosh))
    }
    return
}

// How a mode of frequency w and damping ratio gamma carries (u, u') over dt of free motion: u1 = uu u + uv u',
// u1' = vu u + vv u'. Exact: e^(-gamma w t) times cos and sin of the damped frequency under critical damping,
// cosh and sinh over it, each exponent at or under 0.
@(private)
slosh_carry :: proc "contextless" (omega,gamma,dt:f64) -> (uu,uv,vu,vv:f64) {
    gw:=gamma*omega
    ec,es:f64 // e^(-gamma w t) c and e^(-gamma w t) s, s the sine over the damped frequency
    if split:=1-gamma*gamma;split>1e-9 {
        wd:=omega*cmath.sqrt(split)
        sin,cos:=math.sincos_det_f64(wd*dt)
        e:=math.exp_det_f64(-gw*dt)
        ec,es=e*cos,e*sin/wd
    } else if split< -1e-9 {
        wh:=omega*cmath.sqrt(-split)
        slow,fast:=math.exp_det_f64((wh-gw)*dt),math.exp_det_f64((-wh-gw)*dt)
        ec,es=0.5*(slow+fast),0.5*(slow-fast)/wh
    } else {
        e:=math.exp_det_f64(-gw*dt)
        ec,es=e,e*dt
    }
    return ec+gw*es,es,-omega*omega*es,ec-gw*es
}

// Each vessel whose liquid sloshes, one step on, driven by the acceleration of its floor over its last two
// steps; one that has not moved and holds still (a sheet whose discharges are all under SHALLOW_QUIET) is not
// written.
@(private)
fluid_sloshes_step :: proc(w:^World,dt:f32) {
    if !(dt>0) {return}
    lap:=time.tick_now()
    defer {
        w.stats.fluid_seconds+=time.duration_seconds(time.tick_since(lap))
        w.stats.fluid_steps+=1
    }
    step:=f64(dt)
    w.vof_landings={}
    for &f,index in w.fluids[:w.fluid_high] {
        if f.generation&1==0 || f.shape!=.Vessel || f.motion==.Still {continue}
        floor:=[3]f32{f.position.x,f.position.y-f.depth,f.position.z}
        moved:=floor!=f.was || f.steps<2
        sheet:=fluid_sheet(w,i32(index))
        vof:=fluid_vof(w,i32(index))
        quiet:=vof!=nil?vof.mode!=.Gpu_View && f.pour==0 && vof_quiet(vof):sheet!=nil?f.pour==0 && shallow_quiet(sheet):f.slosh=={} && f.slosh_rate=={} && f.slosh2=={} && f.slosh2_rate=={}
        f.entrained,f.impact,f.impact_volume,f.pocket_new=0,0,0,0
        if !moved && f.was_rate=={} && quiet {
            f.poured=f.pour // a pour stopped while it stands still: its next start disturbs the stream again
            continue
        }
        vof_stamp(w,i32(index))
        // Of the floor: where it is, how fast it moves and how it accelerates, which needs two steps. A vessel a
        // body carries takes the speed of the body at its slosh mass as this step's solve left it, which holds
        // the tilting of the vessel (Dodge eq. 3.15, Hn alpha0''): the slosh then answers the acceleration the
        // step gave the body, and pulls it over the next (fluids_push_carriers). From its synced position
        // instead, two steps late, the pull would pump the body (fluid_carried.odin).
        rate:=f.steps>0?(floor-f.was)/dt:[3]f32{}
        accel:=f.steps>1?(rate-f.was_rate)/dt:[3]f32{}
        if body,_:=body_read(w,f.carrier);body!=nil && body.type==.Dynamic {
            _,_,center:=fluid_liquid(&f)
            at:=center+{0,slosh_mass_height(f.slosh_radius,f.slosh_depth),0}
            rate=body.linear_velocity+cross(body.angular_velocity,at-body.center)
            accel=f.steps>0?(rate-f.was_rate)/dt:[3]f32{}
        }
        f.was,f.was_rate,f.lift,f.steps=floor,rate,f64(accel.y),min(f.steps+1,2)
        // A box rolled by tilt about its z feels the gravity and the acceleration of its floor in its own frame:
        // turned by -tilt (a roll at rest leans its liquid as a push across would). Left out: the accelerations
        // of the roll itself, Euler's and the centripetal (declared; Dodge eq. 3.15 has the pitching term).
        pull:=w.gravity
        if f.box>0 && f.tilt!=0 {
            s,c:=math.sincos_det(f.tilt)
            turn :: #force_inline proc "contextless" (v:[3]f32,s,c:f32) -> [3]f32 {return {c*v.x+s*v.y,-s*v.x+c*v.y,v.z}}
            pull,accel=turn(pull,s,c),turn(accel,s,c)
        }
        g:=-pull.y+accel.y
        across:=[2]f32{accel.x-pull.x,accel.z-pull.z}
        if sheet!=nil {
            // A layer under a lighter fluid feels the reduced gravity g (rho - ambient) / rho, and an acceleration
            // of its vessel less by the same share, the ambient's buoyancy (Hankin & Britter 1999, eqs. 15-17).
            share:=f.density>0?(f.density-f.ambient)/f.density:0
            if share>0 {
                if vof!=nil {vof_step(w,index,vof,sheet,across*share,g*share,dt)} else {shallow_step(w,index,across*share,g*share,dt)}
            }
            continue
        }
        nu:=f.density>0?f.viscosity/f.density:0
        for xi,n in SLOSH_XIS {
            omega,gamma,gain:=slosh_mode_of(f.slosh_radius,f.slosh_depth,g,nu,xi)
            wave,rate:=slosh_state(&f,n)
            uu,uv,vu,vv:=slosh_carry(omega,gamma,step)
            for axis in 0..<2 {
                // A box rings along each of its sides at its own frequency.
                if f.box>0 {
                    omega,gamma,gain=slosh_box_mode(axis==0?2*f.slosh_radius:2*f.box,f.slosh_depth,g,nu,n)
                    uu,uv,vu,vv=slosh_carry(omega,gamma,step)
                }
                if !(omega>0) {continue}
                rest:=-gain*f64(across[axis])/(omega*omega) // where the wave settles under that acceleration
                u,v:=f64(wave[axis])-rest,f64(rate[axis])
                wave[axis],rate[axis]=f32(rest+uu*u+uv*v),f32(vu*u+vv*v)
            }
        }
        slosh_hold(&f)
    }
}

// A box sloshes as Dodge's rectangular tank (table 3.1, p. 47; Graham & Rodriguez 1952) along each of its sides,
// a the width that way and h the depth that holds the volume under its free surface, h = V / (4 R box): the
// antisymmetric mode n (0 the first) of k = (2n + 1) pi / a has
//
//     the frequency        w^2 = g / L_n = g k tanh(k h)                          (L_n of table 3.1)
//     the slosh mass       m_n / m = 8 a tanh(k h) / (pi^3 (2n + 1)^3 h)         (table 3.1)
//     its wave             eta = eta_w sin(k x) / sin(k a / 2), x from the middle
//
// and, as for the cylinder, the integral of x eta over the surface equal to V (m_n / m) x_n gives eta_w =
// 4 tanh(k h) / ((2n + 1) pi) x_n: SLOSH_GAIN's counterpart. Its damping is the cylinder's of radius a / 2
// (declared: Dodge gives Mikishev & Dorozhkin's for cylinders).
slosh_box_mode :: proc "contextless" (width,depth,g,nu:f32,n:int) -> (omega,gamma,gain:f64) {
    a,h:=f64(width),f64(depth)
    if !(a>0) || !(h>0) || !(g>0) {return}
    odd:=f64(2*n+1)
    k:=odd*cmath.PI/a
    deep:=slosh_tanh(k*h)
    omega=cmath.sqrt(f64(g)*k*deep)
    gain=4*deep/(odd*cmath.PI)
    if nu>0 {_,gamma,_=slosh_mode_of(f32(0.5*a),depth,g,nu)}
    return
}

// The share of the liquid of a box of that width (along the way it sloshes) and depth in the slosh mass of its mode
// n (0 the first): Dodge table 3.1.
slosh_box_share :: proc "contextless" (width,depth:f32,n:int) -> f64 {
    a,h:=f64(width),f64(depth)
    if !(a>0) || !(h>0) {return 0}
    odd:=f64(2*n+1)
    return 8*a*slosh_tanh(odd*cmath.PI*h/a)/(cmath.PI*cmath.PI*cmath.PI*odd*odd*odd*h)
}

// The height of the waves of a box's two modes over (dx, dz) from its middle, of half widths `half` along x and
// `box` along z, and its slope there: of each mode n and side, eta_w sin(k x) / sin(k a / 2).
slosh_surface_box :: proc "contextless" (wave,wave2:[2]f32,half,box,dx,dz:f32) -> (height:f32,slope:[2]f32) {
    if !(half>0) || !(box>0) {return}
    for n in 0..<2 {
        w:=n==0?wave:wave2
        if w=={} {continue}
        odd:=f32(2*n+1)
        sign:=f32(n==0?1:-1) // sin(k a / 2) of the mode
        kx,kz:=odd*cmath.PI/(2*half),odd*cmath.PI/(2*box)
        sx,cx:=math.sincos_det(kx*dx)
        sz,cz:=math.sincos_det(kz*dz)
        height+=sign*(w.x*sx+w.y*sz)
        slope+=sign*[2]f32{w.x*kx*cx,w.y*kz*cz}
    }
    return
}

// The modes in order, and the state of each in a fluid: its wave at the wall and its rate.
SLOSH_XIS :: [2]f64{SLOSH_XI,SLOSH_XI2}

@(private)
slosh_state :: #force_inline proc "contextless" (f:^Fluid,n:int) -> (wave,rate:^[2]f32) {
    return n==0?&f.slosh:&f.slosh2,n==0?&f.slosh_rate:&f.slosh2_rate
}

// The waves at the wall within their reach: the two together past it, each cut by the same share, without the
// part of its rate that takes it out.
@(private)
slosh_hold :: proc "contextless" (f:^Fluid) {
    size:=cmath.sqrt(f.slosh.x*f.slosh.x+f.slosh.y*f.slosh.y)+cmath.sqrt(f.slosh2.x*f.slosh2.x+f.slosh2.y*f.slosh2.y)
    if size<=f.slosh_reach {return}
    if !(size>0) || !(f.slosh_reach>0) {
        f.slosh,f.slosh_rate,f.slosh2,f.slosh2_rate={},{},{},{}
        return
    }
    for n in 0..<2 {
        wave,rate:=slosh_state(f,n)
        length:=cmath.sqrt(wave.x*wave.x+wave.y*wave.y)
        if !(length>0) {continue}
        out:=wave^/length
        wave^*=f.slosh_reach/size
        if away:=out.x*rate.x+out.y*rate.y;away>0 {rate^-=out*away}
    }
}

// The sloshing of the liquid in a vessel: the height of the wave of its first and second modes at the wall
// toward +x and +z of the world, the radius of its free surface and the height of its still level in the world.
// Zero waves for one that holds still; all zero for a handle that is gone or a fluid that is not a vessel.
fluid_slosh :: proc(w:^World,h:Fluid_Handle) -> (wave,wave2:[2]f32,radius,level:f32) {
    f,_:=fluid_read(w,h)
    if f==nil || f.shape!=.Vessel {return}
    return f.slosh,f.slosh2,f.slosh_radius,f.position.y
}

// The first mode of the liquid of a vessel that sloshes, under the gravity of the world as it stands: its
// frequency (rad/s) and its damping ratio. false for one that holds still or a handle that is gone.
fluid_slosh_mode :: proc(w:^World,h:Fluid_Handle) -> (omega,gamma:f64,ok:bool) {
    f,_:=fluid_read(w,h)
    if f==nil || f.shape!=.Vessel || f.motion!=.Mechanical {return}
    nu:=f.density>0?f.viscosity/f.density:0
    omega,gamma,_=slosh_mode_of(f.slosh_radius,f.slosh_depth,-w.gravity.y,nu)
    // Of a box, along x.
    if f.box>0 {omega,gamma,_=slosh_box_mode(2*f.slosh_radius,f.slosh_depth,-w.gravity.y,nu,0)}
    return omega,gamma,omega>0
}

// The sheet of shallow water of the vessel of a fluid slot, nil while it has none (another motion, or a level
// over its widest circle).
@(private)
fluid_sheet :: #force_inline proc "contextless" (w:^World,index:i32) -> ^Shallow_Grid {
    f:=&w.fluids[index]
    if f.motion!=.Shallow && f.motion!=.Vof || !w.shallowed || int(index)>=len(w.fluid_shallows) {return nil}
    g:=&w.fluid_shallows[index]
    return g.half>0?g:nil
}
