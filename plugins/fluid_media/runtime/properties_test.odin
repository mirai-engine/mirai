package fluid_media

import "core:math"
import "core:testing"
import phys "plugins:physics/runtime"

// How far each model may be from the NIST points it was fitted to: the fit's own
// largest error (recorded with the fit) and the rounding of its coefficients to f32.
@(private="file")
Tolerance :: struct {density,viscosity,sound,surface_tension:f64}

@(private="file")
tolerance_of :: proc(name:string) -> Tolerance {
    switch name {
    case "water": return {1e-4,6e-3,1e-4,1e-4} // Vogel's viscosity: 0.52 % at 273 K
    case "argon": return {1e-4,1.5e-2,1.1e-2,0} // Sutherland 1.43 % and the ideal gas's sound 1.02 % at 100 K
    case "carbon_dioxide": return {2e-4,5e-3,1.3e-2,0}
    // The melts hold the published correlations exactly: the tolerance is the rounding of the tables
    // of recommended values they are checked against, to four digits.
    case "aluminium","iron","aluminium_silicon_eutectic","lead_bismuth_eutectic": return {3e-4,1e-3,3e-3,0} // sound: Blairs's relation against his table 1 at the melting point
    case "tin_lead_eutectic": return {3e-4,1e-3,1e-3,1e-4} // lines through Pandey's sound (0.05 %) and surface tension
    case "mercury": return {1e-4,3e-3,0,0}               // Vogel against Vargaftik's viscosities: 0.27 %
    case "ethanol_water_12_vol": return {1e-3,2e-3,1e-6,4e-3} // the fits to Khattab's correlations; Vatandas's eq. 2 exactly
    case "glycerol": return {1e-4,7e-3,1.5e-3,7e-3}      // Vogel against Cheng's eq. 22, linear against Vargaftik; Santos's eq. 6 against their table
    }
    return {1e-3,6e-3,1e-2,0} // the virial is truncated at B: SF6 at 5 atm is 0.065 % off
}

@(test)
each_medium_holds_the_points_of_its_source :: proc(t:^testing.T) {
    for m in TEST_MEDIA {
        tol:=tolerance_of(m.name)
        for c in m.checks {
            p:=substance_properties(m.medium,f32(c.T),f32(c.p))
            relative :: proc(got:f32,want:f64) -> f64 {return math.abs(f64(got)-want)/want}
            if c.density>0 {testing.expectf(t,relative(p.density,c.density)<=tol.density,"%s at %.2f K, %.0f Pa: density %v, NIST %v",m.name,c.T,c.p,p.density,c.density)}
            if c.viscosity>0 {testing.expectf(t,relative(p.viscosity,c.viscosity)<=tol.viscosity,"%s at %.2f K: viscosity %v, NIST %v",m.name,c.T,p.viscosity,c.viscosity)}
            if c.sound>0 {testing.expectf(t,relative(p.sound_speed,c.sound)<=tol.sound,"%s at %.2f K: sound %v, NIST %v",m.name,c.T,p.sound_speed,c.sound)}
            if c.surface_tension>0 {
                testing.expectf(t,relative(p.surface_tension,c.surface_tension)<=tol.surface_tension,"%s at %.2f K: surface tension %v, NIST %v",m.name,c.T,p.surface_tension,c.surface_tension)
            }
            testing.expectf(t,.Out_Of_Range not_in p.flags,"%s at %.2f K is inside its range",m.name,c.T)
        }
    }
}

@(test)
a_gas_or_a_melt_is_flagged_and_a_gas_has_no_surface_tension :: proc(t:^testing.T) {
    for m in TEST_MEDIA {
        p:=substance_properties(m.medium,300,101325)
        testing.expect_value(t,.Gas in p.flags,m.medium.phase==.Gas)
        testing.expect_value(t,.Melt in p.flags,m.medium.phase==.Melt)
        if m.medium.phase==.Gas {testing.expect_value(t,p.surface_tension,0)}
    }
}

// A liquid's models take no pressure; a gas's follow it, as the NIST isotherms
// of CO2 and SF6 at 300 K from 1 to 5 atm in each_medium_holds_the_points_of_its_source check.
@(test)
a_liquid_takes_no_pressure :: proc(t:^testing.T) {
    water:=TEST_MEDIA[0].medium
    testing.expect_value(t,substance_properties(water,300,2*101325).density,substance_properties(water,300,101325).density)
}

@(test)
outside_its_range_a_medium_says_so :: proc(t:^testing.T) {
    water:=TEST_MEDIA[0].medium
    testing.expect(t,.Out_Of_Range in substance_properties(water,380,101325).flags)
    testing.expect(t,.Out_Of_Range in substance_properties(water,250,101325).flags)
    testing.expect(t,.Out_Of_Range not_in substance_properties(water,300,101325).flags)
}

// The edges: no temperature or no pressure gives no gas, and nothing is NaN.
@(test)
the_edges_give_zeros_not_nans :: proc(t:^testing.T) {
    for m in TEST_MEDIA {
        for state in ([3][2]f32{{0,101325},{300,0},{-5,101325}}) {
            p:=substance_properties(m.medium,state[0],state[1])
            for v in ([4]f32{p.density,p.viscosity,p.surface_tension,p.sound_speed}) {
                testing.expectf(t,!math.is_nan(v) && !math.is_inf(v),"%s at %v: %v",m.name,state,p)
            }
        }
    }
}

// Water past its critical point has no surface; a medium of no viscosity model value is 0.
@(test)
surface_tension_ends_at_the_critical_point :: proc(t:^testing.T) {
    water:=TEST_MEDIA[0].medium
    testing.expect_value(t,substance_properties(water,647.2,101325).surface_tension,0)
    testing.expect(t,substance_properties(water,646,101325).surface_tension>0)
}

// The kinematic viscosity of water at 20 degrees: 1.0034e-6 m2/s (NIST: 1.0016e-3 Pa s / 998.21 kg/m3).
@(test)
the_kinematic_viscosity_of_water :: proc(t:^testing.T) {
    p:=substance_properties(TEST_MEDIA[0].medium,293.15,101325)
    nu:=phys.fluid_kinematic_viscosity(p)
    testing.expectf(t,math.abs(nu-1.0034e-6)<1e-8,"%v",nu)
}
