package mirai_audio

import "core:math"

// How a listener in one fluid hears a source in another across the flat surface between them, both still: the share
// of the energy (p^2 / Z of each side, Z = rho c) it hears of what it would hear of the source as far away in the
// source's own fluid, R the straight distance between them. The sound bends at the surface by Snell's law
// (Medwin and Clay 1998, Fundamentals of Acoustical Oceanography, eq. 2.6.12), crosses with the pressure
// T = 2 Z2 cos t1 / (Z2 cos t1 + Z1 cos t2) of what came (eq. 2.6.11b) and spreads along its tube of rays, which
// keeps its flux S p^2 / (rho c) (3.2.4, eq. 3.2.15). A tube of solid angle sin t1 dt1 dphi of the source ends on the
// listener's side on the area r dphi dr cos t2, r = h1 tan t1 + h2 tan t2 across the surface, h1 and h2 the
// distances of the source and the listener from it: what crosses is |T|^2 R^2 sin t1 / (r cos t1 dr/dt1). Close to
// the surface and right above or under the source that is 4 Z1 Z2 / (Z1 + Z2)^2, boundary_transmission; deeper,
// the side of the faster sound spreads as if c_fast / c_slow times longer.
//
// The ray of that bent path is the field the plane-wave form hears (Medium_Crossing.Plane_Wave). It is the same
// at every band: the transmission of a plane wave between two fluids has no frequency in it.
crossing_energy :: proc "contextless" (z1,c1,z2,c2,h1,h2,across:f32) -> f32 {
    if !(z1>0) || !(z2>0) || !(c1>0) || !(c2>0) {return 1}
    a,b,n:=f64(max(h1,0)),f64(max(h2,0)),f64(c2)/f64(c1) // n: sin t2 / sin t1
    r:=f64(max(across,0))
    za,zb:=f64(z1),f64(z2)
    if !(a+b>0) {return f32(4*za*zb/((za+zb)*(za+zb)))}
    t1:=crossing_angle(a,b,n,r)
    s1,k1:=math.sin(t1),math.cos(t1)
    s2:=min(n*s1,1)
    k2:=math.sqrt(1-s2*s2)
    T:=2*zb*k1/(zb*k1+za*k2)
    // dr/dt1, with dt2/dt1 = n cos t1 / cos t2.
    slope:=a/(k1*k1)+b*n*k1/(k2*k2*k2) if k2>1e-12 else math.INF_F64
    R2:=r*r+(a+b)*(a+b)
    // sin t1 / r tends to 1 / (dr/dt1) right above or under the source.
    spread:=R2*s1/(r*k1*slope) if r>1e-9*(a+b) && s1>0 else R2/(slope*slope)
    energy:=T*T*za/zb*spread
    return f32(energy) if energy==energy else 0
}

// The angle of incidence t1 on the side of the source of the ray that crosses r meters, h1 = a and h2 = b from the
// surface, sin t2 = n sin t1: r = a tan t1 + b tan t2 grows with t1, halved to the bit. A listener farther than any
// ray reaches (a source on the surface itself, its rays bent short of the horizon) takes the steepest.
@(private="file")
crossing_angle :: proc "contextless" (a,b,n,r:f64) -> f64 {
    top:=math.PI/2 if n<=1 else math.asin(1/n)
    lo,hi:=0.0,top*(1-1e-9)
    for _ in 0..<60 {
        t:=(lo+hi)/2
        s2:=min(n*math.sin(t),1)
        reach:=a*math.tan(t)+b*s2/math.sqrt(max(1-s2*s2,1e-300))
        if reach<r {lo=t} else {hi=t}
    }
    return (lo+hi)/2
}

// The full form (Evanescent) adds what the rays past the critical angle t_c = asin(c1 / c2) (eq. 2.6.13) of a
// source on the side of the slower sound leave on the other: no ray, but a wave that runs along the surface and
// dies away from it as exp(-k2 g2 z), g2 = sqrt((c2 / c1)^2 sin^2 t1 - 1) (eq. 2.6.14), k2 = 2 pi f / c2, the
// lower the frequency the deeper. The listener hears it from the point of the surface over or under it, which the
// sound of the source meets at t1 = atan(r / h1), from as far as sqrt(h1^2 + r^2): with cos t2 = -i g2,
// |T|^2 = 4 Z2^2 cos^2 t1 / (Z2^2 cos^2 t1 + Z1^2 g2^2) of eq. 2.6.11b, and what reaches it is
// |T|^2 Z1 / Z2 exp(-2 k2 g2 h2) R^2 / (h1^2 + r^2), added to the energy of the ray at the middle of each band.
// Taking the wave of that one angle as the field there is a local plane wave, not the integral over all of them:
// a listener a few wavelengths under hears none of it, as in the integral, and one close under the surface beside a
// source in the air hears its lows.
Medium_Crossing :: enum u8 {Plane_Wave,Evanescent}

// What crosses of each band when nothing does: all.
CROSSING_WHOLE :: [BANDS]f32{1,1,1}

// The energy that crosses of each band, in the form asked (crossing_energy).
crossing_bands :: proc "contextless" (z1,c1,z2,c2,h1,h2,across:f32,form:Medium_Crossing) -> (bands:[BANDS]f32) {
    ray:=crossing_energy(z1,c1,z2,c2,h1,h2,across)
    bands={ray,ray,ray}
    if form!=.Evanescent || !(z1>0) || !(z2>0) || !(c1>0) || !(c2>0) || !(c2>c1) {return}
    a,b,r:=f64(max(h1,0)),f64(max(h2,0)),f64(max(across,0))
    n:=f64(c2)/f64(c1)
    meet:=a*a+r*r
    if !(meet>0) {return}
    s1:=r/math.sqrt(meet)
    if !(n*s1>1) {return}
    k1:=a/math.sqrt(meet)
    g2:=math.sqrt(n*n*s1*s1-1)
    za,zb:=f64(z1),f64(z2)
    T2:=4*zb*zb*k1*k1/(zb*zb*k1*k1+za*za*g2*g2)
    wave:=T2*za/zb*(r*r+(a+b)*(a+b))/meet
    for f,i in BAND_MIDDLES {
        k2:=2*math.PI*f64(f)/f64(c2)
        bands[i]+=f32(wave*math.exp(-2*k2*g2*b))
    }
    return
}

// How the voices cross between fluids: Plane_Wave by default, Evanescent with what the critical angle leaves too.
// What the mixer keeps for its user to read (mixer_crossing); it changes no voice by itself.
mixer_set_crossing :: proc(m:^Mixer,form:Medium_Crossing) -> bool {
    if form>max(Medium_Crossing) {return false}
    m.crossing=form
    return true
}

mixer_crossing :: proc(m:^Mixer) -> Medium_Crossing {return m.crossing}
