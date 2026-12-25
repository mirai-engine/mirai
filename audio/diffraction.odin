package mirai_audio

import "core:math"

// The sound that bends around the edge of what hides a source, by the Uniform Theory of Diffraction as Tsingos,
// Funkhouser, Ngan and Carlbom 2001 (SIGGRAPH, 545) auralize it (their appendix A, after Kouyoumjian and Pathak 1974,
// with Kawai's 1981 approximation of the Fresnel integral): the field at the listener is the field the source
// sends to the edge, 1 / rho a meter from it, times the diffraction coefficient D (eq. 4) of a rigid wedge of exterior
// angle n pi, times A = sqrt(rho / (r (rho + r))) (eq. 3); rho from the source to the edge, r from the edge to the
// listener, the path at right angles to the edge (sin theta_i = 1).
//
// Both angles are measured in the plane across the edge from its face on the source's side: alpha_i to the source,
// alpha_d to the listener, which is in the shadow past alpha_i + pi. Alone, the diffracted field is half the
// incident one at that boundary, while the direct sound it takes over from is all of it: Tsingos et al. scale it to
// the incident field there (eq. 2) and back to the UTD's across the shadow, here linearly in the angle, so a source
// that goes behind a corner does not jump by 6 dB.
//
// What crosses of each band is the root of its mean energy over the band, against a direct sound of 1 / R at the
// straight distance R the mixer plays it at: the bent path is longer and later, which the mixer does not hear.

// The diffraction coefficient of eq. 4 at wavenumber k, sin theta_i = 1.
@(private)
utd_coefficient :: proc "contextless" (n,k,rho,r,alpha_i,alpha_d:f64) -> complex128 {
    L:=rho*r/(rho+r) // eq. 6
    term :: proc "contextless" (n,k,L,beta,sign:f64) -> complex128 {
        // cot((pi + sign beta) / 2n) F(k L a(beta)), the limit near a boundary where the cotangent blows up (after eq. 10).
        N:f64
        if sign>0 {
            N=0 if beta<=math.PI*(n-1) else 1
        } else {
            N=-1 if beta<math.PI*(1-n) else (0 if beta<=math.PI*(1+n) else 1)
        }
        a:=2*math.pow(math.cos((2*math.PI*n*N-beta)/2),2) // eq. 7
        epsilon:=math.PI+sign*beta-2*math.PI*n*N*sign
        if abs(epsilon)<1e-4 {
            s:=1.0 if epsilon>0 else -1.0
            rot:=complex(math.cos(-math.PI/4),math.sin(-math.PI/4))
            return complex(n,0)*rot*(complex(math.sqrt(2*math.PI*k*L)*s,0)-complex(2*k*L*epsilon,0)*rot)
        }
        cot:=1/math.tan((math.PI+sign*beta)/(2*n))
        return complex(cot,0)*kawai(k*L*a)
    }
    sum:=term(n,k,L,alpha_d-alpha_i,1)+term(n,k,L,alpha_d-alpha_i,-1)+term(n,k,L,alpha_d+alpha_i,1)+term(n,k,L,alpha_d+alpha_i,-1)
    lead:=-complex(math.cos(-math.PI/4),math.sin(-math.PI/4))/complex(2*n*math.sqrt(2*math.PI*k),0)
    return lead*sum
}

// Kawai's approximation of the transition function F(X) of eq. 5 (eq. 10): F tends to sqrt(pi X) e^(i pi/4) as X
// goes to 0 and to 1 as it grows, its phase pi/4 (1 - sqrt(X / (X + 1.4))).
@(private)
kawai :: proc "contextless" (X:f64) -> complex128 {
    x:=max(X,0)
    phase:=math.PI/4*(1-math.sqrt(x/(x+1.4)))
    m:=math.sqrt(math.PI*x)*(1-math.sqrt(x)/(0.7*math.sqrt(x)+1.2)) if x<0.8 else 1-0.8/((x+1.25)*(x+1.25))
    return complex(m*math.cos(phase),m*math.sin(phase))
}

// What crosses of each band of a source rho meters from an edge of exterior angle n pi, heard r meters past it, the
// source at alpha_i and the listener at alpha_d from the face of the source's side (radians), against a direct sound
// over the straight distance (rho + r at the shadow boundary): 1 there, less into the shadow; 1 out of it. speed in
// m/s.
diffraction_bands :: proc "contextless" (n,rho,r,alpha_i,alpha_d,straight,speed:f32) -> (bands:[BANDS]f32) {
    bands={1,1,1}
    if !(rho>0) || !(r>0) || !(speed>0) || !(n>1) || !(straight>0) {return}
    N,p,q,ai,ad:=f64(n),f64(rho),f64(r),f64(alpha_i),f64(alpha_d)
    edge:=ai+math.PI // the shadow boundary
    far:=N*math.PI // the face on the listener's side
    if !(ad>edge) {return}
    // The share of the way across the shadow, and the scale that meets the incident field at its boundary.
    across:=clamp((ad-edge)/max(far-edge,1e-6),0,1)
    edges:=[4]f64{20,f64(BAND_EDGES[0]),f64(BAND_EDGES[1]),20000}
    spread:=math.sqrt(p/(q*(p+q)))/p
    for b in 0..<BANDS {
        power:f64
        for k in 0..<DIFFRACTION_POINTS {
            f:=edges[b]*math.pow(edges[b+1]/edges[b],(f64(k)+0.5)/DIFFRACTION_POINTS)
            wave:=2*math.PI*f/f64(speed)
            bent:=abs(utd_coefficient(N,wave,p,q,ai,ad))*spread
            boundary:=abs(utd_coefficient(N,wave,p,q,ai,edge+1e-6))*spread
            scale:=1/((p+q)*boundary) if boundary>0 else 1
            g:=bent*(scale+(1-scale)*across)
            power+=g*g
        }
        bands[b]=f32(min(math.sqrt(power/DIFFRACTION_POINTS)*f64(straight),1))
    }
    return
}

@(private) DIFFRACTION_POINTS :: 6

// The same bending by the edge diffraction of Svensson, Fred and Vanderkooy 1999 (JASA 106:2331), the full form
// (Edge_Diffraction.Btm): the field the edge sends is a line of secondary sources along it, each heard with the
// directivity -nu beta / 4 pi (eqs. 18, 19), h(tau) = -nu / 4 pi integral of beta / (m l) delta(tau - (m + l) / c) dz,
// beta the sum of eq. 3 over the four signs, nu = pi / theta_w for a wedge of open angle theta_w, eta of eq. 16 from
// sin alpha = z / m and sin gamma = (z - z_R) / l. Exact for an infinite rigid wedge (eq. 1 is its integral), and it
// holds for a finite edge by its ends: the part of the response past an end is half (eq. 20), as the integral over
// what is left of the edge gives it. The source and the listener lie across the edge (z_S = z_R = 0); the edge runs
// from z_lo to z_hi meters about that point.
//
// It is integrated as Svensson et al. do, over the time: each of BTM_SEGMENTS pieces of the edge, finer near the
// apex where the integrand peaks (z = s sinh(v), s = BTM_APEX), spreads its amplitude over the samples of
// BTM_RATE its delays span, the first BTM_LENGTH of them after the apex's (21 ms: the parts of an edge whose paths are
// longer by more than 7 m are left out). The spectrum of that response at DIFFRACTION_POINTS frequencies of each band
// gives what crosses. As the UTD form, it is scaled to the incident field at the shadow boundary (where the exact
// field is half of it) and back across the shadow.
btm_bands :: proc "contextless" (theta_w,rho,r,alpha_i,alpha_d,z_lo,z_hi,straight,speed:f32) -> (bands:[BANDS]f32) #no_bounds_check {
    bands={1,1,1}
    if !(rho>0) || !(r>0) || !(speed>0) || !(theta_w>math.PI) || !(straight>0) || !(z_hi>z_lo) {return}
    ai,ad:=f64(alpha_i),f64(alpha_d)
    edge:=ai+math.PI
    far:=f64(theta_w)
    if !(ad>edge) {return}
    across:=clamp((ad-edge)/max(far-edge,1e-6),0,1)
    scale:=2+(1-2)*across
    nu:=math.PI/f64(theta_w)
    rs,rr,c:=f64(rho),f64(r),f64(speed)
    first:=(rs+rr)/c // the delay of the apex
    lo,hi:=math.asinh(f64(z_lo)/BTM_APEX),math.asinh(f64(z_hi)/BTM_APEX)
    dv:=(hi-lo)/BTM_SEGMENTS
    response:[BTM_LENGTH]f64
    delay :: proc "contextless" (z,rs,rr,c,first:f64) -> f64 {return (math.sqrt(rs*rs+z*z)+math.sqrt(rr*rr+z*z))/c-first}
    for k in 0..<BTM_SEGMENTS {
        v0:=lo+f64(k)*dv
        za,zb:=BTM_APEX*math.sinh(v0),BTM_APEX*math.sinh(v0+dv)
        z:=(za+zb)/2
        m,l:=math.sqrt(rs*rs+z*z),math.sqrt(rr*rr+z*z)
        ca,sa,cg,sg:=rs/m,z/m,rr/l,z/l
        eta:=math.acosh(max((1+sa*sg)/(ca*cg),1))
        beta:f64
        for sign_s in ([2]f64{1,-1}) {
            for sign_r in ([2]f64{1,-1}) {
                phi:=nu*(math.PI+sign_s*ai+sign_r*ad)
                beta+=math.sin(phi)/(math.cosh(nu*eta)-math.cos(phi))
            }
        }
        amount:=-nu/(4*math.PI)*beta/(m*l)*(zb-za)
        // Over the samples its delays span, in proportion.
        ta,tb:=delay(za,rs,rr,c,first)*BTM_RATE,delay(zb,rs,rr,c,first)*BTM_RATE
        if ta>tb {ta,tb=tb,ta}
        if !(ta<BTM_LENGTH) {continue}
        if tb-ta<1e-9 {
            response[int(ta)]+=amount
            continue
        }
        for n:=int(ta);n<=min(int(tb),BTM_LENGTH-1);n+=1 {
            overlap:=min(tb,f64(n+1))-max(ta,f64(n))
            if overlap>0 {response[n]+=amount*overlap/(tb-ta)}
        }
    }
    edges:=[4]f64{20,f64(BAND_EDGES[0]),f64(BAND_EDGES[1]),20000}
    for b in 0..<BANDS {
        power:f64
        for p in 0..<DIFFRACTION_POINTS {
            f:=edges[b]*math.pow(edges[b+1]/edges[b],(f64(p)+0.5)/DIFFRACTION_POINTS)
            step:=2*math.PI*f/BTM_RATE
            // e^(-i w n) by rotation.
            cr,ci:=math.cos(step),-math.sin(step)
            wr,wi:=1.0,0.0
            re,im:f64
            for x in response {
                re+=x*wr
                im+=x*wi
                wr,wi=wr*cr-wi*ci,wr*ci+wi*cr
            }
            g:=math.sqrt(re*re+im*im)*scale
            power+=g*g
        }
        bands[b]=f32(min(math.sqrt(power/DIFFRACTION_POINTS)*f64(straight),1))
    }
    return
}

@(private) BTM_SEGMENTS :: 2000
@(private) BTM_APEX :: 0.01 // m
@(private) BTM_RATE :: 192000.0
@(private) BTM_LENGTH :: 4096

// How the sound bends around the edge of what hides a source: by the UTD (Tsingos et al. 2001) of an infinite thin
// screen, or by the secondary sources of Svensson et al. 1999 along the edge as far as it goes (Btm); Off, not at
// all: a hidden source is heard only through what hides it.
Edge_Diffraction :: enum u8 {Utd,Btm,Off}

// How the voices of the mixer's user bend around edges: what the mixer keeps for it to read; it changes no voice
// by itself.
mixer_set_diffraction :: proc(m:^Mixer,form:Edge_Diffraction) -> bool {
    if form>max(Edge_Diffraction) {return false}
    m.diffraction=form
    return true
}

mixer_diffraction :: proc(m:^Mixer) -> Edge_Diffraction {return m.diffraction}
