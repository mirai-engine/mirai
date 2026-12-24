package mirai_audio

import "core:math"
import "core:testing"

// At the shadow boundary the field the UTD diffracts is half the incident one, there 1 / (rho + r): the other half
// of what crosses it is the direct sound (Kouyoumjian and Pathak 1974). It is so where k L is large, the terms of the
// reflection boundary then gone: at 8 kHz, 10 m from the edge on either side, for a thin screen (n = 2) as for a
// right-angled corner (n = 1.5); at 125 Hz they still add to it.
@(test)
the_diffracted_field_is_half_the_incident_at_the_shadow_boundary :: proc(t:^testing.T) {
    for n in ([2]f64{2,1.5}) {
        k:=2*math.PI*8000/343
        rho,r,ai:=10.0,10.0,0.6
        d:=abs(utd_coefficient(n,k,rho,r,ai,ai+math.PI+1e-6))*math.sqrt(rho/(r*(rho+r)))/rho
        testing.expectf(t,abs(d*(rho+r)-0.5)<0.02,"n %v: %v of the incident",n,d*(rho+r))
        low:=abs(utd_coefficient(n,2*math.PI*125/343,rho,r,ai,ai+math.PI+1e-6))*math.sqrt(rho/(r*(rho+r)))/rho
        testing.expectf(t,low*(rho+r)>0.5,"n %v, 125 Hz: %v of the incident",n,low*(rho+r))
    }
}

// Far from both boundaries the transition function is 1 and the coefficient is Keller's geometrical one:
// -e^(-i pi/4) / (2 n sqrt(2 pi k)) times the sum of the four cotangents.
@(test)
far_from_the_boundaries_the_coefficient_is_kellers :: proc(t:^testing.T) {
    n,k:=2.0,2*math.PI*4000/343
    rho,r,ai,ad:=4.0,4.0,0.5,5.5
    cot :: proc(x:f64) -> f64 {return 1/math.tan(x)}
    keller:=abs(cot((math.PI+(ad-ai))/(2*n))+cot((math.PI-(ad-ai))/(2*n))+cot((math.PI+(ad+ai))/(2*n))+cot((math.PI-(ad+ai))/(2*n)))/(2*n*math.sqrt(2*math.PI*k))
    got:=abs(utd_coefficient(n,k,rho,r,ai,ad))
    testing.expectf(t,abs(got/keller-1)<0.03,"%v, Keller %v",got,keller)
}

// Behind a thin screen the sound is whole at the shadow boundary, the lows lose less than the highs deeper in, and
// a listener out of the shadow hears it all.
@(test)
deeper_in_the_shadow_the_highs_go_first :: proc(t:^testing.T) {
    rho,r:=f32(3),f32(2)
    at:=diffraction_bands(2,rho,r,0.6,0.6+math.PI+1e-5,rho+r,343)
    for g in at {testing.expectf(t,abs(g-1)<0.02,"at the boundary %v",at)}
    deep:=diffraction_bands(2,rho,r,0.6,0.6+math.PI+1.2,4.2,343)
    testing.expectf(t,deep[0]>deep[1] && deep[1]>deep[2] && deep[0]<1,"deep %v",deep)
    lit:=diffraction_bands(2,rho,r,0.6,2,4,343)
    testing.expect_value(t,lit,[BANDS]f32{1,1,1})
}

// Deep in the shadow of a long thin screen the edge sources of Svensson et al. give what the UTD gives, which is
// close to the exact solution there: within 1.5 dB in each band. A short edge, 0.4 m either way, lets less of the
// lows around it than a long one, its sources too few for their long waves.
@(test)
the_edge_sources_agree_with_the_utd_on_a_long_edge :: proc(t:^testing.T) {
    rho,r:=f32(3),f32(2)
    ai,ad:=f32(0.6),f32(0.6+math.PI+1.4)
    utd:=diffraction_bands(2,rho,r,ai,ad,4.5,343)
    btm:=btm_bands(2*math.PI,rho,r,ai,ad,-50,50,4.5,343)
    for b in 0..<BANDS {
        db:=20*math.log10(btm[b]/utd[b])
        testing.expectf(t,abs(db)<1.5,"band %d: BTM %v, UTD %v, %.2f dB",b,btm[b],utd[b],db)
    }
    short:=btm_bands(2*math.PI,rho,r,ai,ad,-0.4,0.4,4.5,343)
    testing.expectf(t,short[0]<btm[0],"the lows of a short edge %v, of a long one %v",short[0],btm[0])
}
