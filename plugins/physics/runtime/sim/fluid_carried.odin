package mirai_physics

// The liquid of a vessel that a dynamic body carries (Fluid_Desc.carrier) acts back on it as the equivalent
// mechanical model of Dodge 2000 puts it (p. 45: eq. 3.4b, -F = m0 X0'' + sum mn (X0'' + xn''), and eq. 3.5,
// its torque). The rigid part of the liquid, m0 = m - m1, moves with the body; the slosh mass m1 pulls it
// through its spring and damper, F = m1 (w^2 x1 + 2 gamma w x1') with x1 = eta_w / gain (fluid_slosh.odin), and
// weighs on it. Put together, a steady push needs the force of the whole liquid, and the slosh mass lags.
// A liquid that does not slosh as a mass on a spring (Still, Shallow, Vof) is all rigid mass.
//
// Where the masses are (Dodge table 3.2, after Bauer 1964: the pendulum model of a cylinder, d = 2R, x = xi h / R):
// the hinge Hn = h/2 - (R/xi) (tanh(x/2) - 1/sinh x) and the length Ln = R / (xi tanh x), so mn at
// Hn - Ln = h/2 - (2R/xi) tanh(x/2) over the liquid's center (coth x - csch x = tanh(x/2)), down to its floor, -h/2,
// in a film; m0 at H0 = sum mn (Hn - Ln) / m0 under it, so they keep the liquid's center. The pull acts
// at m1's height, and its weight where it has swung to: the torque of eq. 3.5 (-g sum mn xn), and through the
// acceleration of that point (fluid_sloshes_step) the tilting of the vessel, Hn alpha0'' of eq. 3.15.
//
// Up and down, the slosh masses (m1 and m2 together) move with the vessel: they weigh on the body and resist its
// vertical acceleration. Taken over the last step, -mn a_y, that lag is stable while the share it acts with stays
// under the body's mass, so it resists with at most half of it (the body's own and its rigid liquid); what of the
// slosh masses is over that goes into the body's mass instead (body_carried), at their heights, so a light vessel
// heavy with liquid still falls at g. That share then also weighs across as rigid mass (its swing still pulls).
// Across, the whole liquid in the body's mass with m1's inertia given back the same way pumped the cart's
// energy as the step behind did: m1 stays out of the mass.
//
// The slosh runs after the solve, from the speed the step left the body at (fluid_sloshes_step), and its pull
// acts over the next step. Taken as the slosh then stands, a step behind, it pumps the body: a cart carrying
// water grew 5 % in energy each swing. Taken a whole step ahead it damps the slosh in a few swings, far more
// than water does. Half a step ahead, carried free, holds the cart's momentum within 0.5 % and its energy within
// -1 % to +0.2 % over 20 s (fluid_carried_test.odin).
//
// Declared: the liquid's inertia in the body is a point at its center, which leaves out I0 (Dodge fig. 3.3) and
// the vertical spread of m0 and m1; a vessel stays upright in the world, so its tilt moves no liquid at rest.

// The share of the liquid that sloshes as the mass on the spring of a mode (xi, the first's by default),
// mn / m (Dodge table 3.2, d = 2R); 0 without a mode.
slosh_mass_share :: proc "contextless" (radius,depth:f32,xi:f64=SLOSH_XI) -> f32 {
    R,h:=f64(radius),f64(depth)
    if !(R>0) || !(h>0) {return 0}
    return f32(clamp(2*R*slosh_tanh(xi*h/R)/(xi*(xi*xi-1)*h),0,1))
}

// The height of the slosh mass of a mode (xi, the first's by default) over the center of the liquid of a
// cylinder of that radius and depth, m (Dodge table 3.2, Hn - Ln = h/2 - (2R/xi) tanh(xi h / 2R)); -h/2 for a film,
// at its floor, as Dodge puts the mass of a nearly empty tank (p. 49).
slosh_mass_height :: proc "contextless" (radius,depth:f32,xi:f64=SLOSH_XI) -> f32 {
    R,h:=f64(radius),f64(depth)
    if !(R>0) || !(h>0) {return 0}
    x:=xi*h/R
    return f32(0.5*h-2*R/xi*slosh_tanh(0.5*x))
}

// The liquid of a vessel slot: its mass, the part that sloshes as masses on springs (both modes), and its center
// in the world.
@(private)
fluid_liquid :: proc "contextless" (f:^Fluid) -> (mass,sloshing:f32,center:Vec3) {
    if f.generation&1==0 || f.shape!=.Vessel || !(f.density>0) {return}
    mass=min(f.volume,f.capacity)*f.density
    if !(mass>0) {return 0,0,{}}
    if f.motion==.Mechanical {
        for xi in SLOSH_XIS {sloshing+=mass*slosh_mass_share(f.slosh_radius,f.slosh_depth,xi)}
    }
    center={f.position.x,f.position.y-0.5*f.depth,f.position.z}
    return
}

// The liquid a body of mass own carries and its center in the world: what body_update_mass adds to it. The rigid
// part, and of the slosh masses the share over what their lagged vertical resistance may take (fluids_push_carriers):
// it records in each fluid the share of its slosh masses that resists apart.
@(private)
body_carried :: proc "contextless" (w:^World,index:i32,own:f32) -> (mass:f32,center:Vec3) {
    h:=body_handle(w,index)
    base:=max(own,0)
    for &f in w.fluids[:w.fluid_high] {
        if f.carrier!=h {continue}
        liquid,sloshing,_:=fluid_liquid(&f)
        base+=max(liquid-sloshing,0)
    }
    for &f in w.fluids[:w.fluid_high] {
        if f.carrier!=h {continue}
        liquid,sloshing,at:=fluid_liquid(&f)
        rigid:=liquid-sloshing
        f.resisting=1
        if !(rigid>0) && !(sloshing>0) {continue}
        // m0 sits under the liquid's center as m1 and m2 sit over it (Dodge table 3.2, H0).
        if sloshing>0 && rigid>0 {
            m0:=at
            for xi in SLOSH_XIS {
                m0.y-=liquid*slosh_mass_share(f.slosh_radius,f.slosh_depth,xi)*slosh_mass_height(f.slosh_radius,f.slosh_depth,xi)/rigid
            }
            center+=rigid*m0
            mass+=rigid
        } else if rigid>0 {
            center+=rigid*at
            mass+=rigid
        }
        if sloshing>0 {
            resisted:=min(sloshing,0.5*base)
            f.resisting=resisted/sloshing
            if over:=sloshing-resisted;over>0 {
                // The share over, at the slosh masses' own heights.
                for xi in SLOSH_XIS {
                    mn:=liquid*slosh_mass_share(f.slosh_radius,f.slosh_depth,xi)
                    center+=over*mn/sloshing*(at+{0,slosh_mass_height(f.slosh_radius,f.slosh_depth,xi),0})
                }
                mass+=over
            }
        }
    }
    if mass>0 {center/=mass}
    return
}

// What a fluid gives the mass of its carrier: a change of it makes the body's mass again.
@(private)
Carried_Key :: struct {
    carrier:Body_Handle,
    rigid,sloshing:f32,
}

@(private)
fluid_carried_key :: proc "contextless" (f:^Fluid) -> Carried_Key {
    liquid,sloshing,_:=fluid_liquid(f)
    return {f.carrier,liquid-sloshing,sloshing}
}

// Makes the mass of the bodies again whose carried liquid changed from before to after.
@(private)
carried_changed :: proc(w:^World,before,after:Carried_Key) {
    if before==after {return}
    for h in ([2]Body_Handle{before.carrier,after.carrier}) {
        if body,index:=body_read(w,h);body!=nil && body.type==.Dynamic {body_update_mass(w,index)}
        if before.carrier==after.carrier {break}
    }
}

// A wave at the wall (m) or its rate (m/s) under which a carried liquid is settled: it lets its body sleep.
SLOSH_STIRRING :: f32(1e-4)
SLOSH_STIRRING_RATE :: f32(1e-3)

// Each carried vessel's slosh mass pulls its body through the spring and the damper of its mode at its height,
// weighs on it where it swung and resists its vertical acceleration; each step, after the slosh. A liquid still
// sloshing keeps its body awake, as a body moving does: a cart slower than the sleep threshold would sleep with
// its water swinging. A settled one wakes nothing.
@(private)
fluids_push_carriers :: proc(w:^World,dt:f32) {
    for &f in w.fluids[:w.fluid_high] {
        if f.carrier=={} || f.motion!=.Mechanical {continue}
        body,_:=body_read(w,f.carrier)
        if body==nil || body.type!=.Dynamic {continue}
        stirring:=max(abs(f.slosh.x),abs(f.slosh.y),abs(f.slosh2.x),abs(f.slosh2.y))>SLOSH_STIRRING || max(abs(f.slosh_rate.x),abs(f.slosh_rate.y),abs(f.slosh2_rate.x),abs(f.slosh2_rate.y))>SLOSH_STIRRING_RATE
        if !stirring && .Awake not_in body.flags {continue}
        liquid,sloshing,center:=fluid_liquid(&f)
        if !(sloshing>0) {continue}
        g:=-w.gravity.y
        nu:=f.density>0?f.viscosity/f.density:0
        // Of the slosh masses, the share that resists the vertical acceleration apart (body_carried; above).
        resisting:=f.resisting if f.resisting>0 else min(1,0.5*body.mass/sloshing)
        for xi,n in SLOSH_XIS {
            mn:=liquid*slosh_mass_share(f.slosh_radius,f.slosh_depth,xi)
            if !(mn>0) {continue}
            at:=center+{0,slosh_mass_height(f.slosh_radius,f.slosh_depth,xi),0}
            // The share of it in the body's mass (body_carried) weighs there: here the share that resists apart.
            force:=resisting*mn*w.gravity
            force.y-=resisting*mn*f32(f.lift)
            omega,gamma,gain:=slosh_mode_of(f.slosh_radius,f.slosh_depth,g,nu,xi)
            swung:Vec3 // mn from its rest, xn
            if omega>0 && gain>0 {
                // The slosh half a step on, carried free: the pull of the middle of the step it acts over.
                wave,rate:=slosh_state(&f,n)
                uu,uv,vu,vv:=slosh_carry(omega,gamma,0.5*f64(dt))
                for axis in 0..<2 {
                    x0,v0:=f64(wave[axis])/gain,f64(rate[axis])/gain
                    x1,v1:=uu*x0+uv*v0,vu*x0+vv*v0
                    pull:=f32(f64(mn)*omega*(omega*x1+2*gamma*v1))
                    if axis==0 {force.x,swung.x=force.x+pull,f32(x1)} else {force.z,swung.z=force.z+pull,f32(x1)}
                }
            }
            body_apply_force_at(w,f.carrier,force,at+swung,wake=stirring)
        }
    }
}
