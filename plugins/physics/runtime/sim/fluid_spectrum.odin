package mirai_physics

import "base:intrinsics"
import cmath "core:math"
import "core:mem"
import "core:sync"
import "mirai:std/base"
import math "mirai:std/math"

// The waves of a plane as a random field built in the frequency domain and
// taken to space by an inverse FFT: Tessendorf, Simulating Ocean Water (2004),
// section 4.3 to 4.6; [T] n below is his equation n. The design and the
// choices no source makes are in .agents/skills/mirai-world/references/oceanography.md.
//
// Every mode of every cascade comes from spectrum_mode, the one generator of
// the CPU and the GPU (plugins/water uploads them): the physics takes the
// inverse of the long modes of each cascade every step (SPECTRUM_CPU points
// across) and finds the surface on them as wave_surface does on Gerstner.

SPECTRUM_CASCADES :: 4
SPECTRUM_SIZE :: 256 // points across the grid of a cascade on the GPU
SPECTRUM_CPU :: 128  // points across the grids the physics evaluates
// The modes |n|, |m| < SPECTRUM_CPU_MODES of each cascade the physics keeps: every band but the last ends
// under it (SPECTRUM_BAND times the ratio of the sides, near 35.5 steps), and its shortest wave spans
// 3.6 points of the grid, which bilinear sampling follows (.agents/skills/mirai-world/references/oceanography.md).
SPECTRUM_CPU_MODES :: 36
// m: sides of the patch of each cascade, ratios near 6 and not whole, so their repeats do not line up
SPECTRUM_SIDES :: [SPECTRUM_CASCADES]f32{1024,173,29.3,4.96}
SPECTRUM_BAND :: f32(6)        // steps of the finer patch where a cascade hands its wavenumbers to the next
SPECTRUM_GRAVITY :: f32(9.81)  // m/s2, g of [T] 31
SPECTRUM_REACH :: f32(6)       // standard deviations of the field the waves are taken to reach
@(private) SPECTRUM_NEAR :: f32(4) // m over the crests where a body counts as near the waves (spectrum_wanted)
// Most whole turns of the quickest mode in a repeat: its phase q t / T, found in f32 on the GPU, keeps
// 1e-3 turn.
@(private) SPECTRUM_TURNS :: f32(1<<14)
@(private) SPECTRUM_LOUDEST :: f64(1e8) // m2: most mean square amplitude of a mode: every field stays finite in f32
@(private) SPECTRUM_CHOPPIEST :: f32(64) // most lambda: the Jacobian of the displaced map stays finite in f32
@(private) SPECTRUM_FETCH :: f32(1e7)    // m: the longest fetch, past any sea of the Earth
@(private) SPECTRUM_PEAKIEST :: f32(10)  // most gamma: past the scatter of [H] fig. 2.8
// The sea of Pierson-Moskowitz (Horvath 2015 eq. 18; [H] 2.4.2): S = alpha g^2 w^-5 exp(-beta (w_0 / w)^4), w_0 =
// g / U_19.5, the wind at 19.5 m that of 10 m (the wind of the world, of [H]) times SPECTRUM_PM_HEIGHT.
SPECTRUM_PM_ALPHA :: 8.1e-3
SPECTRUM_PM_BETA :: 0.74
SPECTRUM_PM_HEIGHT :: 1.026
@(private) SPECTRUM_ITERATIONS :: 8 // most steps of Newton from a point of the surface back to where it rests
@(private) SPECTRUM_CLOSE :: 1e-4   // m: Newton stops this close
@(private) SPECTRUM_FOLD :: 1e-3    // the least Jacobian Newton steps on: under it the surface folds over itself

Wave_Model :: enum u32 {
    Gerstner, // a sum of trochoidal waves, [T] 26-30
    Fourier,  // a gaussian random field by inverse FFT, [T] 36-45
}

// P_h(k) of [T] 39: the mean square amplitude of a mode. [H] n is equation n of Hasselmann et al. 1973
// (JONSWAP), [B] n of Bouws et al. 1985 (TMA): the sheet jonswap_tma_equations.md beside the papers.
Wave_Spectrum :: enum u32 {
    Phillips, // [T] 40, with the small-wave cutoff of [T] 41
    JONSWAP,  // [H] 2.4.1 of a wind that blew over a fetch ([H] 2.4.3-2.4.5), spread by Fluid_Spectrum.spreading
    TMA,      // JONSWAP in water of a depth: times phi_K of [B] 7, the depth of Fluid_Spectrum
    TMA_1987, // TMA whose alpha is of the peak wavenumber in the depth, kappa = k_m U^2 / g (Bouws et al. 1987)
    Pierson_Moskowitz, // the sea fully developed under its wind, of no fetch (SPECTRUM_PM_ALPHA), spread so too
    Donelan,  // Donelan et al. 1985 eq. 5.1-5.5: an w^-4 rear face, alpha, gamma and sigma of U / c_p, of a fetch
}

// D(theta) of a frequency spectrum of the wind (JONSWAP, TMA): how its energy spreads about the wind, of
// integral 1 over the circle.
Wave_Spreading :: enum u32 {
    Cos2,           // (2 / pi) cos^2 theta on the half-plane the wind blows to ([H] 2.5; Horvath 2015 eq. 32)
    Mitsuyasu,      // Q(s) cos^2s(theta / 2), s of the frequency and the wind at the peak (Mitsuyasu et al. 1975)
    Hasselmann,     // Q(s) cos^2s(theta / 2), s of the frequency and U / c at the peak (Hasselmann et al. 1980)
    Donelan_Banner, // beta / (2 tanh(beta pi)) sech^2(beta theta) (Donelan et al. 1985, past 1.6 of the peak Banner 1990)
    Power,          // |cos theta|^align of [T] 40, made of integral 1
    Flat,           // 1 / (2 pi): every direction alike (Horvath 2015 eq. 39)
}

// A field of waves of the model Fourier, in the world.
Fluid_Spectrum :: struct {
    kind:Wave_Spectrum,
    wind:[2]f32,     // m/s along x and z: the speed V and the direction w^ of [T] 40
    amplitude:f32,   // A of [T] 40, for the patch of the first cascade. The modes are of A = 1 and every
                     // field scales by sqrt(A) (spectrum_gain): A changes, as a storm rises, at no cost
    align:f32,       // the power of |k^ . w^|: 2 in [T] 40, 6 in its figure 11
    cutoff:f32,      // m: l of [T] 41, waves shorter fade
    depth:f32,       // m: D of [T] 32, the bottom under the still surface; 0 deep water
    tension:f32,     // m: L of [T] 33, the scale of surface tension; 0 none
    repeat:f32,      // s: T of [T] 34, the field repeats after it
    choppiness:f32,  // lambda of the displacement of [T] 44, with the sign of Gerstner [T] 26 (spectrum_packed):
                     // over 0 the crests sharpen; under 0 the displacement of [T] 44 as printed, which sharpens
                     // the troughs (the equation as printed)
    seed:u32,
    fetch:f32,       // m of JONSWAP and TMA: how far the wind has blown over the water ([H] 2.4.3-2.4.4)
    peak_enhancement:f32, // gamma of [H] 2.4.1: 3.3 the mean of JONSWAP ([H] 2.4.5)
    spreading:Wave_Spreading, // of JONSWAP and TMA
    swell:f32,       // 0 to 1 (Horvath 2015 6.1): the long waves elongate, as a swell from far away
    spread_blend:f32, // 0 to 1, of JONSWAP and TMA: the share of the spreading that is Cos2, the rest of
                      // `spreading` (Horvath 2015 eq. 40)
    distant:Distant_Sea, // of JONSWAP and TMA: a second sea of another wind, as the repository of the video adds
    sigma:f32,      // m: the standard deviation of the height over all the modes of the GPU (spectrum_measure);
                     // the world measures it (fluid_put): what a description gives is not read
    spread:f32,      // m: sigma at A = 1, of which sigma is sqrt(A) times; measured with it
}

// A sea of JONSWAP (or TMA) raised by a wind other than that of the world, far away or long ago: a swell
// that adds to the sea of the wind where the plane is. The repository of the video draws two spectra a
// cascade so; each is [H] 2.4.1 of its own wind and fetch, and their energies add.
Distant_Sea :: struct {
    wind:[2]f32,   // m/s along x and z of the wind that raised it, toward where its waves go; zero none
    fetch:f32,     // m that wind blew over the water
    share:f32,     // of A, its share: 1 the sea that wind raises, at A = 1
    swell:f32,     // 0 to 1, as Fluid_Spectrum.swell
}

// What spectrum_surface_at keeps of a mode at a time, the scratch its caller owns: h~ (A included), 1 / |k|, and
// where its exp(i k.x) is among the products of the tables of its cascade (table false: of its own sine).
Spectrum_Now :: struct {
    h:[2]f32,
    inverse:f32, // 0: a mode that adds nothing
    cascade:u8,
    n,m:i8,
    table:bool,
}

SPECTRUM_TABLE :: SPECTRUM_CPU_MODES-1 // the |n|, |m| the tables of spectrum_surface_at hold: those the physics keeps

// A mode of a grid: its wavenumber, h~0(k) of [T] 42, the conjugate of
// h~0(-k) that [T] 43 adds, and its quantized frequency as a whole multiple
// of 2 pi / repeat ([T] 35).
Spectrum_Mode :: struct {
    k:[2]f32,
    h0:[2]f32,
    h0_minus:[2]f32,
    q:f32,
}

@(private)
spectrum_valid :: proc "contextless" (s:Fluid_Spectrum) -> bool {
    finite1 :: proc "contextless" (v:f32) -> bool {return v-v==0}
    if s.kind>max(Wave_Spectrum) || !finite1(s.wind.x) || !finite1(s.wind.y) {return false}
    for v in ([?]f32{s.amplitude,s.align,s.cutoff,s.depth,s.tension}) {
        if !(v>=0 && v<=max(f32)) {return false}
    }
    if !(s.repeat>0 && s.repeat<=max(f32)) || !(abs(s.choppiness)<=SPECTRUM_CHOPPIEST) {return false}
    if s.kind!=.Phillips {
        // Of the wind: a fetch and a peak in the range of [H], and an energy under SPECTRUM_LOUDEST at four
        // times [H] 2.4.7 (a single mode holds at most all of it).
        if s.spreading>max(Wave_Spreading) || !(s.fetch>=1 && s.fetch<=SPECTRUM_FETCH) ||
           !(s.peak_enhancement>=1 && s.peak_enhancement<=SPECTRUM_PEAKIEST) || !(s.swell>=0 && s.swell<=1) ||
           !(s.spread_blend>=0 && s.spread_blend<=1) {return false}
        d:=s.distant
        if !finite1(d.wind.x) || !finite1(d.wind.y) || !(d.share>=0 && d.share<=max(f32)) || !(d.swell>=0 && d.swell<=1) {return false}
        if d.share>0 && !(d.fetch>=1 && d.fetch<=SPECTRUM_FETCH) {return false}
        // [H] 2.4.7: the energy of a sea of a wind U over a fetch F, 1.6e-7 x~ U^4 / g^2; of Pierson-Moskowitz
        // alpha g^2 / (4 beta w_0^4).
        energy :: proc "contextless" (s:Fluid_Spectrum,wind:[2]f32,fetch:f32) -> f64 {
            s:=s
            speed:=cmath.sqrt(f64(wind.x)*f64(wind.x)+f64(wind.y)*f64(wind.y))
            g:=f64(SPECTRUM_GRAVITY)
            if !(speed>0) {return 0}
            if s.kind==.Pierson_Moskowitz {
                w0:=g/(SPECTRUM_PM_HEIGHT*speed)
                return SPECTRUM_PM_ALPHA*g*g/(4*SPECTRUM_PM_BETA*w0*w0*w0*w0)
            }
            if s.kind==.Donelan {
                // Donelan et al. 1985 eq. 5.7: e g^2 / U^4 = 0.00274 (U / c_p)^-3.3.
                driven:=spectrum_donelan_driven(&s,speed,f64(fetch))
                return 0.00274*cmath.pow(driven,-3.3)*speed*speed*speed*speed/(g*g)
            }
            x:=g*f64(fetch)/(speed*speed)
            x=min(x,spectrum_developed())
            return 1.6e-7*x*speed*speed*speed*speed/(g*g)
        }
        loud:=4*energy(s,s.wind,s.fetch)
        if d.share>0 {loud+=4*f64(d.share)*energy(s,d.wind,d.fetch)}
        if !(f64(s.amplitude)*loud<=SPECTRUM_LOUDEST) {return false}
        s:=s
        corner:=spectrum_k(SPECTRUM_CASCADES-1,SPECTRUM_SIZE/2-1,SPECTRUM_SIZE/2-1)
        turns:=spectrum_frequency(&s,cmath.sqrt(corner.x*corner.x+corner.y*corner.y))*s.repeat/(2*cmath.PI)
        return turns<SPECTRUM_TURNS
    }
    // What the modes come to: none over SPECTRUM_LOUDEST ([T] 40 is at most A / k^4 at the least k of a
    // cascade, times the area of its modes), and the quickest (the corner of the grid of the last cascade
    // on the GPU) under SPECTRUM_TURNS turns a repeat ([T] 35).
    s:=s
    sides:=SPECTRUM_SIDES
    loudest:f64
    for c in 0..<SPECTRUM_CASCADES {
        low:=f64(c==0?2*cmath.PI/sides[0]:SPECTRUM_BAND*2*cmath.PI/sides[c])
        area:=f64(sides[0]/sides[c])
        loudest=max(loudest,area*area/(low*low*low*low))
    }
    corner:=spectrum_k(SPECTRUM_CASCADES-1,SPECTRUM_SIZE/2-1,SPECTRUM_SIZE/2-1)
    turns:=spectrum_frequency(&s,cmath.sqrt(corner.x*corner.x+corner.y*corner.y))*s.repeat/(2*cmath.PI)
    return f64(s.amplitude)*loudest<=SPECTRUM_LOUDEST && turns<SPECTRUM_TURNS
}

// sqrt(A): what the fields of the modes, which are of A = 1, are scaled by.
spectrum_gain :: #force_inline proc "contextless" (s:^Fluid_Spectrum) -> f32 {return cmath.sqrt(s.amplitude)}

// What the modes of a spectrum come from: all but A and lambda, which scale and displace their fields, and
// sigma and spread, measured of them.
spectrum_modes_of :: proc "contextless" (s:Fluid_Spectrum) -> Fluid_Spectrum {
    s:=s
    s.amplitude,s.choppiness,s.sigma,s.spread=0,0,0,0
    return s
}

// k of mode (n, m) of a cascade.
spectrum_k :: #force_inline proc "contextless" (cascade,n,m:int) -> [2]f32 {
    sides:=SPECTRUM_SIDES
    step:=2*cmath.PI/sides[cascade]
    return {f32(n)*step,f32(m)*step}
}

// Whether a cascade keeps a wavenumber: each takes |k| from SPECTRUM_BAND steps of its own patch to as
// many of the next finer one, the first from 0 and the last on, so no k is counted twice.
spectrum_keeps :: proc "contextless" (cascade:int,k:f32) -> bool {
    sides:=SPECTRUM_SIDES
    low:=cascade==0?0:SPECTRUM_BAND*2*cmath.PI/sides[cascade]
    high:=cascade==SPECTRUM_CASCADES-1?max(f32):SPECTRUM_BAND*2*cmath.PI/sides[cascade+1]
    return k>=low && k<high
}

// w(k): w^2 = g k tanh(k D) (1 + k^2 L^2), [T] 31 in deep water without tension, [T] 32 with a bottom, [T] 33
// with tension.
spectrum_frequency :: proc "contextless" (s:^Fluid_Spectrum,k:f32) -> f32 {
    shallow:=s.depth>0?cmath.tanh(k*s.depth):1
    return cmath.sqrt(SPECTRUM_GRAVITY*k*shallow*(1+k*k*s.tension*s.tension))
}

// dw/dk of spectrum_frequency: (g / 2w) [tanh(kD)(1 + 3k^2 L^2) + kD sech^2(kD)(1 + k^2 L^2)], the speed of
// a group of waves.
spectrum_group :: proc "contextless" (s:^Fluid_Spectrum,k:f32) -> f64 {
    kk,d,l:=f64(k),f64(s.depth),f64(s.tension)
    t,sech2:=1.0,0.0
    if d>0 {t=cmath.tanh(kk*d);sech2=1-t*t}
    omega:=cmath.sqrt(f64(SPECTRUM_GRAVITY)*kk*t*(1+kk*kk*l*l))
    if !(omega>0) {return 0}
    return f64(SPECTRUM_GRAVITY)/(2*omega)*(t*(1+3*kk*kk*l*l)+kk*d*sech2*(1+kk*kk*l*l))
}

// D(theta) of the spreading of a spectrum of the wind at theta from the wind, for waves of `ratio` times the
// angular frequency of its peak `peak` (rad/s), of a wind of `speed` m/s, with a swell of 0 to 1: of integral
// 1 over the circle (jonswap_tma_equations.md 1.1; [Ho] is Horvath 2015).
//   - The base: `spreading`, blended with spread_blend of Cos2 ([Ho] 40).
//   - The swell ([Ho] 42-45): times cos^2s(theta / 2) of s = 16 tanh(1 / ratio) swell^2, which elongates
//     the long waves the most, made of integral 1 again. Of a cos-2s base alone (Mitsuyasu, Hasselmann) the
//     two powers add ([Ho] 44); of any other, by the integral at SPREADING_STEPS midpoints of the circle.
// `waves` is k / k_p, of the wavenumbers in the depth: (w / w_p)^2 in deep water without tension.
spectrum_spreading :: proc "contextless" (s:^Fluid_Spectrum,theta,ratio,waves,peak,speed:f64,swell:f32) -> f64 {
    ring:=spreading_ring(s,ratio,waves,peak,speed,swell)
    return spreading_ring_at(&ring,theta)
}

// A spreading at one frequency, whatever the angle: its base, the cos-2s of the swell that elongates it, and
// the integral of their product over the circle that makes it of integral 1 (sum 0: no elongation to make so).
@(private)
Spreading_Ring :: struct {
    shape,elongate:Spreading_Shape,
    sum:f64,
    none:bool, // the elongated spreading integrates to nothing: every direction 0
}

@(private)
spreading_ring :: proc "contextless" (s:^Fluid_Spectrum,ratio,waves,peak,speed:f64,swell:f32) -> (ring:Spreading_Ring) {
    swelling:=16*cmath.tanh(1/max(ratio,1e-6))*f64(swell)*f64(swell)
    closed:=s.spread_blend<=0 && (s.spreading==.Mitsuyasu || s.spreading==.Hasselmann)
    if closed || !(swelling>0) {
        ring.shape=spreading_shape(s,ratio,waves,peak,speed,closed?swelling:0)
        return
    }
    ring.shape=spreading_shape(s,ratio,waves,peak,speed,0)
    ring.elongate=Spreading_Shape{kind=.Mitsuyasu,power=swelling,scale=cos_2s_scale(swelling)}
    for i in 0..<SPREADING_STEPS {
        t:=-cmath.PI+(f64(i)+0.5)*2*cmath.PI/SPREADING_STEPS
        ring.sum+=spreading_at(&ring.shape,t)*spreading_at(&ring.elongate,t)
    }
    ring.sum*=2*cmath.PI/SPREADING_STEPS
    ring.none=!(ring.sum>0)
    return
}

@(private)
spreading_ring_at :: proc "contextless" (ring:^Spreading_Ring,theta:f64) -> f64 {
    if ring.none {return 0}
    if ring.sum>0 {return spreading_at(&ring.shape,theta)*spreading_at(&ring.elongate,theta)/ring.sum}
    return spreading_at(&ring.shape,theta)
}

@(private) SPREADING_STEPS :: 128 // midpoints of the circle the spreading with a swell is made of integral 1 at

// A spreading at one frequency, whatever the angle: its kind, the power of a cos-2s or the beta of a sech^2,
// what makes it of integral 1, and the share of Cos2 blended in.
@(private)
Spreading_Shape :: struct {
    kind:Wave_Spreading,
    power,scale,blend:f64,
}

// Q(s) of Q(s) |cos(theta / 2)|^2s, of integral 1: 2^(2s - 1) Gamma(s + 1)^2 / (pi Gamma(2s + 1)) ([Ho] 34,
// Mitsuyasu et al. 1975 eq. 28), written Gamma(s + 1) / (2 sqrt(pi) Gamma(s + 1/2)) (the duplication formula).
@(private)
cos_2s_scale :: proc "contextless" (power:f64) -> f64 {
    top,_:=cmath.lgamma(power+1)
    bottom,_:=cmath.lgamma(power+0.5)
    return cmath.exp(top-bottom)/(2*cmath.sqrt(f64(cmath.PI)))
}

// The spreading chosen at a frequency, with `extra` added to the power of a cos-2s one.
@(private)
spreading_shape :: proc "contextless" (s:^Fluid_Spectrum,ratio,waves,peak,speed,extra:f64) -> (shape:Spreading_Shape) {
    shape.kind,shape.blend=s.spreading,f64(s.spread_blend)
    switch s.spreading {
    case .Cos2,.Flat:
    case .Mitsuyasu:
        // Mitsuyasu et al. 1975 eq. 22, 29-30: s_m = 11.5 (w_p U / g)^-2.5, by (w / w_p)^5 under the peak and
        // ^-2.5 over it.
        peaked:=11.5*cmath.pow(peak*speed/f64(SPECTRUM_GRAVITY),-2.5)
        shape.power=peaked*cmath.pow(ratio,ratio<=1?5:-2.5)+extra
    case .Hasselmann:
        // Hasselmann et al. 1980 eq. 4.6-4.7: 6.97 (f / f_m)^4.06 up to 1.05 f_m, past it 9.77 (f / f_m)^mu,
        // mu = -2.33 - 1.45 (U / c_m - 1.17), c_m = g / w_p. Fitted for U >= c_m: under it, mu of U = c_m.
        if ratio<=1.05 {shape.power=6.97*cmath.pow(ratio,4.06)} else {
            driven:=max(speed*peak/f64(SPECTRUM_GRAVITY),1)
            shape.power=9.77*cmath.pow(ratio,-2.33-1.45*(driven-1.17))
        }
        shape.power+=extra
    case .Donelan_Banner:
        // Donelan et al. 1985 eq. 9.2 (1.24 outside 0.56 to 1.6 of the peak), past 1.6 Banner 1990 eq. 2.9b,
        // which is of k / k_p; made of integral 1 over the circle (Banner 1990 eq. 3.1).
        switch {
        case ratio<0.56: shape.power=1.24
        case ratio<0.95: shape.power=2.61*cmath.pow(ratio,1.3)
        case ratio<1.6:  shape.power=2.28*cmath.pow(ratio,-1.3)
        case:            shape.power=cmath.pow(10,-0.4+0.8393*cmath.exp(-0.567*cmath.ln(max(waves,1e-6))))
        }
        shape.scale=shape.power/(2*cmath.tanh(shape.power*cmath.PI))
    case .Power:
        // |cos theta|^align, of integral 1 as cos^2a(theta / 2) of a = align / 2.
        shape.power=f64(s.align)
        shape.scale=cos_2s_scale(0.5*shape.power)
    }
    if shape.kind==.Mitsuyasu || shape.kind==.Hasselmann {shape.scale=cos_2s_scale(shape.power)}
    return
}

// A spreading at an angle from the wind.
@(private)
spreading_at :: proc "contextless" (shape:^Spreading_Shape,theta:f64) -> f64 {
    c:=cmath.cos(theta)
    cos2:=abs(theta)<=0.5*cmath.PI?2/cmath.PI*c*c:0
    chosen:f64
    switch shape.kind {
    case .Cos2:                  chosen=cos2
    case .Mitsuyasu,.Hasselmann: chosen=shape.scale*cmath.pow(abs(cmath.cos(0.5*theta)),2*shape.power)
    case .Donelan_Banner:
        sech:=1/cmath.cosh(shape.power*theta)
        chosen=shape.scale*sech*sech
    case .Power:                 chosen=shape.scale*cmath.pow(abs(c),shape.power)
    case .Flat:                  chosen=1/(2*cmath.PI)
    }
    return shape.blend*cos2+(1-shape.blend)*chosen
}

// The mean square amplitude of a mode of JONSWAP, TMA or Pierson-Moskowitz: P = F(k) dk^2 / 2, F(k) = E(w)
// D(theta) (dw/dk) / k of the frequency spectrum E (jonswap_tma_equations.md 4), so that the height has the
// variance of E; dk the step of the cascade. Times the small-wave cutoff of [T] 41. Of the wind (m/s, toward
// where it blows) that blew over a fetch (m), with a swell: the sea of the plane's or its distant sea.
// ring: where the part of the mode that depends on |k| alone is kept (Spectrum_Sums): taken when made, else made
// and left there.
spectrum_wind_sea :: proc "contextless" (s:^Fluid_Spectrum,cascade:int,k:[2]f32,number:f32,wind:[2]f32,fetch_m,swell:f32,ring:^Spectrum_Ring=nil) -> f32 {
    r:Spectrum_Ring
    if ring!=nil && ring.made {r=ring^} else {
        r=spectrum_ring(s,cascade,number,wind,fetch_m,swell)
        if ring!=nil {ring^=r}
    }
    if !(r.radial>0) {return 0}
    theta:=cmath.atan2(f64(k.y)*f64(wind.x)-f64(k.x)*f64(wind.y),f64(k.x)*f64(wind.x)+f64(k.y)*f64(wind.y))
    return f32(r.radial*spreading_ring_at(&r.spreading,theta))
}

// What a mode of the sea of a wind is at |k| = number, whatever its direction: P = radial D(theta).
@(private)
spectrum_ring :: proc "contextless" (s:^Fluid_Spectrum,cascade:int,number:f32,wind:[2]f32,fetch_m,swell:f32) -> (r:Spectrum_Ring) {
    r.made=true
    speed:=cmath.sqrt(wind.x*wind.x+wind.y*wind.y)
    if !(speed>0) {return}
    g,u,kk:=f64(SPECTRUM_GRAVITY),f64(speed),f64(number)
    omega:=f64(spectrum_frequency(s,number))
    if !(omega>0) {return}
    e,peak:f64
    if s.kind==.Pierson_Moskowitz {
        // Horvath 2015 eq. 18; its peak is at (4 beta / 5)^(1/4) w_0.
        w0:=g/(SPECTRUM_PM_HEIGHT*u)
        peak=cmath.pow(0.8*SPECTRUM_PM_BETA,0.25)*w0
        e=SPECTRUM_PM_ALPHA*g*g*cmath.pow(omega,-5)*cmath.exp(-SPECTRUM_PM_BETA*cmath.pow(w0/omega,4))
    } else if s.kind==.Donelan {
        // Donelan et al. 1985 eq. 5.1 with 5.2-5.4 of U / c_p of the fetch (5.5); c_p = g / w_p (deep water, as
        // their lake). The wind is taken along the waves at the peak (U cos theta = U).
        driven:=spectrum_donelan_driven(s,u,f64(fetch_m))
        peak=driven*g/u
        alpha:=0.006*cmath.pow(driven,0.55)                     // 5.2
        gamma:=driven<1?1.7:1.7+6.0*cmath.log10(driven)          // 5.3
        width:=0.08*(1+4/(driven*driven*driven))                // 5.4
        shape:=cmath.exp(-(omega-peak)*(omega-peak)/(2*width*width*peak*peak))
        e=alpha*g*g*cmath.pow(omega,-4)/peak*cmath.exp(-cmath.pow(peak/omega,4))*cmath.pow(gamma,shape)
    } else {
        fetch:=f64(fetch_m)/(u*u)*g                      // x~ of [H] 2.4
        fetch=min(fetch,spectrum_developed())
        alpha:=0.076*cmath.pow(fetch,-0.22)               // [H] 2.4.4
        peak=2*cmath.PI*3.5*(g/u)*cmath.pow(fetch,-0.33)  // [H] 2.4.3, of f~ = f U / g
        if s.kind==.TMA_1987 && s.depth>0 {
            // Bouws et al. 1987 eq. 7 and 10, table 3 (all the TMA data): alpha = 0.86e-2 (kappa / 10^0.090)^0.49,
            // kappa = k_m U^2 / g of the wavenumber of the peak in the depth. The paper gives no fetch law of the
            // peak, which stays [H]'s.
            alpha=0.86e-2*cmath.pow(spectrum_peak_number(s,peak)*u*u/g/cmath.pow(10,0.090),0.49)
        }
        width:=omega<=peak?0.07:0.09                      // [H] 2.4.5
        shape:=cmath.exp(-(omega-peak)*(omega-peak)/(2*width*width*peak*peak))
        e=alpha*g*g*cmath.pow(omega,-5)*cmath.exp(-1.25*cmath.pow(peak/omega,4))*cmath.pow(f64(s.peak_enhancement),shape)
        if (s.kind==.TMA || s.kind==.TMA_1987) && s.depth>0 {
            // phi_K of [B] 7: k^-3 dk/dw in the depth over the same in deep water, 2 g^2 w^-5, at the frequency of
            // gravity waves of this k (KKZ's argument is of gravity waves: no tension).
            d:=f64(s.depth)
            t:=cmath.tanh(kk*d)
            gravity:=cmath.sqrt(g*kk*t)
            group:=g/(2*gravity)*(t+kk*d*(1-t*t))
            if !(group>0) {return}
            e*=(1/(kk*kk*kk*group))/(2*g*g*cmath.pow(gravity,-5))
        }
    }
    if !(peak>0) {return}
    r.spreading=spreading_ring(s,omega/peak,kk/spectrum_peak_number(s,peak),peak,u,swell)
    sides:=SPECTRUM_SIDES
    step:=2*cmath.PI/f64(sides[cascade])
    r.radial=0.5*e*spectrum_group(s,number)/kk*cmath.exp(-kk*kk*f64(s.cutoff)*f64(s.cutoff))*step*step
    return
}

// U / c_p of a sea of Donelan et al. 1985 of a wind of `speed` m/s over `fetch` m: 11.6 x~^-0.23 (eq. 5.5), held to
// 0.83 to 5, the range of their fits (5.2-5.4). 0.83 is their sea fully developed.
spectrum_donelan_driven :: proc "contextless" (s:^Fluid_Spectrum,speed,fetch:f64) -> f64 {
    return clamp(11.6*cmath.pow(f64(SPECTRUM_GRAVITY)*fetch/(speed*speed),-0.23),0.83,5)
}

// x~ = g F / U^2 of [H] where the peak of its fetch law ([H] 2.4.3) comes to that of the sea fully developed of
// Pierson-Moskowitz, (4 beta / 5)^(1/4) g / U_19.5: about 1.9e4. [H] stops its laws there: the step from a sea
// of a fetch to one fully developed was not within its fetches, and the fully developed sea is their limit.
spectrum_developed :: proc "contextless" () -> f64 {
    developed:=cmath.pow(0.8*SPECTRUM_PM_BETA,0.25)/SPECTRUM_PM_HEIGHT
    return cmath.pow(2*cmath.PI*3.5/developed,1/0.33)
}

// k of gravity waves of the angular frequency w (rad/s) in the depth of a spectrum: w^2 = g k tanh(k D) (Newton
// from deep water), w^2 / g in deep water.
@(private)
spectrum_peak_number :: proc "contextless" (s:^Fluid_Spectrum,omega:f64) -> f64 {
    g:=f64(SPECTRUM_GRAVITY)
    k:=omega*omega/g
    if !(s.depth>0) {return k}
    d:=f64(s.depth)
    for _ in 0..<32 {
        t:=cmath.tanh(k*d)
        df:=g*(t+k*d*(1-t*t))
        if !(df>0) {break}
        change:=(g*k*t-omega*omega)/df
        k-=change
        if abs(change)<=1e-15*k {break}
    }
    return k
}

// What the modes of one |k| (one n^2 + m^2 of a cascade) of a sea of the wind share: all of P but D(theta), and
// the spreading at that frequency (its shapes and, with a swell, its integral; Horvath 2015 §6 suggests a
// table). Each is made the first time a mode asks, with the |k| of that mode: the modes of one n^2 + m^2 whose
// |k| rounds otherwise ((5, 0) and (3, 4)) take its, so the sums are part of the numbers, never left out.
Spectrum_Ring :: struct {
    made:bool,
    radial:f64, // E(w) (dw/dk) / k exp(-k^2 l^2) dk_c^2 / 2 (spectrum_wind_sea)
    spreading:Spreading_Ring,
}

Spectrum_Sums :: struct {
    rings:[]Spectrum_Ring, // seas * SPECTRUM_CASCADES * slots
    slot:[]i32,            // of each n^2 + m^2 of a grid (SPECTRUM_RINGS), its place among those a grid has; -1 none
    slots:int,
}

@(private) SPECTRUM_RINGS :: 2*(SPECTRUM_SIZE/2)*(SPECTRUM_SIZE/2)+1 // n^2 + m^2 of a mode of a grid
@(private) SPECTRUM_SEAS :: 2 // the sea of the wind of the plane, and its distant sea

// The rings of a spectrum of the wind; empty for Phillips. ok false without memory for them: the caller fails,
// as a machine without them would make other bits than its peers.
spectrum_sums_make :: proc(s:^Fluid_Spectrum,allocator:mem.Allocator) -> (sums:Spectrum_Sums,ok:bool) {
    if s.kind==.Phillips {return {},true}
    slot,failed:=make([]i32,SPECTRUM_RINGS,allocator)
    if failed!=nil {return}
    for &x in slot {x=-1}
    half:=SPECTRUM_SIZE/2
    for m in 0..=half {
        for n in 0..=half {
            at:=&slot[n*n+m*m]
            if at^<0 {at^=i32(sums.slots);sums.slots+=1}
        }
    }
    seas:=s.distant.share>0?SPECTRUM_SEAS:1
    rings,lost:=make([]Spectrum_Ring,seas*SPECTRUM_CASCADES*sums.slots,allocator)
    if lost!=nil {
        delete(slot,allocator)
        return {},false
    }
    sums.rings,sums.slot=rings,slot
    return sums,true
}

spectrum_sums_free :: proc(sums:^Spectrum_Sums,allocator:mem.Allocator) {
    delete(sums.rings,allocator)
    delete(sums.slot,allocator)
    sums^={}
}

// The ring of a sea at a wavenumber of a cascade; nil without rings.
@(private)
spectrum_ring_at :: proc "contextless" (sums:^Spectrum_Sums,sea,cascade:int,k:[2]f32) -> ^Spectrum_Ring {
    if sums==nil || len(sums.rings)==0 {return nil}
    sides:=SPECTRUM_SIDES
    step:=2*cmath.PI/sides[cascade]
    n,m:=int(cmath.round(k.x/step)),int(cmath.round(k.y/step))
    ring:=n*n+m*m
    if ring>=SPECTRUM_RINGS || sums.slot[ring]<0 {return nil}
    at:=(sea*SPECTRUM_CASCADES+cascade)*sums.slots+int(sums.slot[ring])
    if at>=len(sums.rings) {return nil}
    return &sums.rings[at]
}

// The mean square amplitude of a mode of a cascade. Of Phillips, [T] 40 times [T] 41, of the patch of the first
// cascade, and for a finer one as much more as the area of k each of its modes stands for; of JONSWAP and TMA,
// spectrum_wind_sea of the wind of the plane and of its distant sea, whose energies add.
spectrum_power :: proc "contextless" (s:^Fluid_Spectrum,cascade:int,k:[2]f32,sums:^Spectrum_Sums=nil) -> f32 {
    number:=cmath.sqrt(k.x*k.x+k.y*k.y)
    if !(number>0) || !spectrum_keeps(cascade,number) {return 0}
    if s.kind!=.Phillips {
        p:=spectrum_wind_sea(s,cascade,k,number,s.wind,s.fetch,s.swell,spectrum_ring_at(sums,0,cascade,k))
        if d:=s.distant;d.share>0 {p+=d.share*spectrum_wind_sea(s,cascade,k,number,d.wind,d.fetch,d.swell,spectrum_ring_at(sums,1,cascade,k))}
        return s.amplitude*p
    }
    speed:=cmath.sqrt(s.wind.x*s.wind.x+s.wind.y*s.wind.y)
    if !(speed>0) {return 0}
    longest:=speed*speed/SPECTRUM_GRAVITY
    along:=abs((k.x*s.wind.x+k.y*s.wind.y)/(number*speed))
    kl:=number*longest
    p:=s.amplitude*cmath.exp(-1/(kl*kl))/(number*number*number*number)*cmath.pow(along,s.align)
    p*=cmath.exp(-number*number*s.cutoff*s.cutoff)
    sides:=SPECTRUM_SIDES
    area:=sides[0]/sides[cascade]
    return p*area*area
}

// Mode (n, m) of a cascade, of A = 1 (spectrum_gain scales what it gives): the same on every grid and every
// machine for a seed. sums: those of the spectrum (spectrum_sums_make), shared by the modes made with them.
spectrum_mode :: proc "contextless" (s:^Fluid_Spectrum,cascade,n,m:int,sums:^Spectrum_Sums=nil) -> (mode:Spectrum_Mode) {
    amplitude :: proc "contextless" (s:^Fluid_Spectrum,cascade,n,m:int,k:[2]f32,sums:^Spectrum_Sums) -> [2]f32 {
        p:=spectrum_power(s,cascade,k,sums)
        if !(p>0) {return {}}
        stream:=u64(cascade)<<40|u64(u16(i16(n)))<<20|u64(u16(i16(m)))
        rng:=base.rng_make(u64(s.seed),stream)
        u:=(f64(base.rng_u32(&rng))+1)/4294967297.0
        v:=f64(base.rng_u32(&rng))/4294967296.0
        // xi_r and xi_i of [T] 42: independent standard gaussians (Box-Muller).
        r:=cmath.sqrt(-2*cmath.ln(u))
        xr,xi:=r*cmath.cos(2*cmath.PI*v),r*cmath.sin(2*cmath.PI*v)
        scale:=cmath.sqrt(f64(p)/2)
        return {f32(xr*scale),f32(xi*scale)}
    }
    unit:=s^
    unit.amplitude=1
    mode.k=spectrum_k(cascade,n,m)
    mode.h0=amplitude(&unit,cascade,n,m,mode.k,sums)
    minus:=amplitude(&unit,cascade,-n,-m,-mode.k,sums)
    mode.h0_minus={minus.x,-minus.y}
    number:=cmath.sqrt(mode.k.x*mode.k.x+mode.k.y*mode.k.y)
    step:=2*cmath.PI/s.repeat
    mode.q=cmath.floor(spectrum_frequency(s,number)/step)
    return
}

// The standard deviation of the height the modes of the GPU give: the sum of the mean of |h~(k,t)|^2, which is
// P(k) + P(-k) by [T] 42-43. The horizontal displacement has the same ([T] 44 only turns each mode). NaN
// without memory for the sums of its rings.
spectrum_measure :: proc(s:^Fluid_Spectrum,allocator:=context.allocator) -> f32 {
    sums,ok:=spectrum_sums_make(s,allocator)
    if !ok {return cmath.nan_f32()}
    defer spectrum_sums_free(&sums,allocator)
    sum:f64
    for c in 0..<SPECTRUM_CASCADES {
        for m in -SPECTRUM_SIZE/2+1..<SPECTRUM_SIZE/2 {
            for n in -SPECTRUM_SIZE/2+1..<SPECTRUM_SIZE/2 {
                k:=spectrum_k(c,n,m)
                sum+=f64(spectrum_power(s,c,k,&sums))+f64(spectrum_power(s,c,-k,&sums))
            }
        }
    }
    return f32(cmath.sqrt(sum))
}

// How far the waves of a field reach over and under the still surface, and sideways.
spectrum_reach :: proc "contextless" (s:^Fluid_Spectrum) -> f32 {
    return SPECTRUM_REACH*s.sigma*max(1,abs(s.choppiness))
}

// The phase of a mode at a time, radians: 2 pi frac(q t / T) ([T] 35), reduced in f64.
spectrum_phase :: #force_inline proc "contextless" (q:f32,turn:f64) -> f64 {
    x:=f64(q)*turn
    return 2*cmath.PI*(x-cmath.floor(x))
}

// The fields of a fluid of the model Fourier as the physics has them: of each cascade, 4 complex grids of
// SPECTRUM_CPU points across, P0..P3 of .agents/skills/mirai-world/references/ocean-waves.md. Derived from the spectrum of the
// fluid and the time of the world, outside snapshots.
@(private)
Spectrum_Grid :: struct {
    key:u64,     // of the spectrum the modes are of; 0 none
    time:f64,    // s the fields are at; NaN never taken there. Atomic while queries run (spectrum_grid_at)
    lock:sync.Mutex, // held while a query takes the fields to its time
    modes:[]Spectrum_Mode, // SPECTRUM_CASCADES * SPECTRUM_CPU^2, row by row
    fields:[]f32,          // SPECTRUM_CASCADES * 4 grids * SPECTRUM_CPU^2 complex
    column:[]f32,          // of each cascade, SPECTRUM_COLUMNS columns of SPECTRUM_CPU complex: cascades run in parallel
    fft:math.Fft_Complex,
}

@(private) SPECTRUM_GRID :: SPECTRUM_CPU*SPECTRUM_CPU
@(private) SPECTRUM_COLUMNS :: 4 // columns gathered at once: 32 bytes of each line of cache they cross

@(private)
spectrum_grid_free :: proc(g:^Spectrum_Grid,allocator:mem.Allocator) {
    delete(g.modes,allocator);delete(g.fields,allocator);delete(g.column,allocator)
    math.fft_complex_destroy(&g.fft,allocator)
    g^={}
}

@(private)
spectrum_grid_make :: proc(g:^Spectrum_Grid,allocator:mem.Allocator) -> bool {
    if g.modes!=nil {return true}
    failed:mem.Allocator_Error
    defer if failed!=nil {spectrum_grid_free(g,allocator)}
    if g.modes,failed=make([]Spectrum_Mode,SPECTRUM_CASCADES*SPECTRUM_GRID,allocator);failed!=nil {return false}
    if g.fields,failed=make([]f32,SPECTRUM_CASCADES*4*SPECTRUM_GRID*2,allocator);failed!=nil {return false}
    if g.column,failed=make([]f32,SPECTRUM_CASCADES*2*SPECTRUM_CPU*SPECTRUM_COLUMNS,allocator);failed!=nil {return false}
    if failed=math.fft_complex_init(&g.fft,SPECTRUM_CPU,allocator);failed!=nil {return false}
    return true
}

// The signed index of grid row or column i: i, or i - size past the middle.
spectrum_index :: #force_inline proc "contextless" (i,size:int) -> int {return i<size/2?i:i-size}

// The modes of the grid of a spectrum: those |n|, |m| < SPECTRUM_CPU_MODES, the rest zero. False, the grid
// untouched, without memory for the sums of its rings.
@(private)
spectrum_grid_modes :: proc(g:^Spectrum_Grid,s:^Fluid_Spectrum,allocator:=context.allocator) -> bool {
    sums,ok:=spectrum_sums_make(s,allocator)
    if !ok {return false}
    defer spectrum_sums_free(&sums,allocator)
    spectrum_grid_modes_of(g,s,&sums)
    return true
}

// The modes of the grid of a spectrum from the sums of its rings (spectrum_sums_make).
@(private)
spectrum_grid_modes_of :: proc(g:^Spectrum_Grid,s:^Fluid_Spectrum,sums:^Spectrum_Sums) {
    for c in 0..<SPECTRUM_CASCADES {
        for j in 0..<SPECTRUM_CPU {
            for i in 0..<SPECTRUM_CPU {
                n,m:=spectrum_index(i,SPECTRUM_CPU),spectrum_index(j,SPECTRUM_CPU)
                kept:=abs(n)<SPECTRUM_CPU_MODES && abs(m)<SPECTRUM_CPU_MODES
                g.modes[(c*SPECTRUM_CPU+j)*SPECTRUM_CPU+i]=kept?spectrum_mode(s,c,n,m,sums):Spectrum_Mode{k=spectrum_k(c,n,m)}
            }
        }
    }
}

// h~(k, t) of [T] 43 of a mode at turn (the time in repeats, 0 to 1).
spectrum_evolve :: #force_inline proc "contextless" (mode:Spectrum_Mode,turn:f64) -> [2]f32 {
    phase:=spectrum_phase(mode.q,turn)
    c,s:=f32(cmath.cos(phase)),f32(cmath.sin(phase))
    return {mode.h0.x*c-mode.h0.y*s+mode.h0_minus.x*c+mode.h0_minus.y*s,mode.h0.x*s+mode.h0.y*c+mode.h0_minus.y*c-mode.h0_minus.x*s}
}

// The spectra of the eight real fields of a mode at a time, two to a complex value: P0 = h + i Dx,
// P1 = Dz + i dh/dx, P2 = dh/dz + i dDx/dx, P3 = dDz/dz + i dDx/dz ([T] 37, 43, 44).
//
// D is +i (k / |k|) h~, the opposite of [T] 44 as printed (-i): for one mode h = A cos(k.x), that gives
// D = -(k / |k|) A sin(k.x), the form of Gerstner [T] 26, which moves the water toward the crests and sharpens
// them, as the text of [T] 4.6 says the displacement does; -i moves it away from them and sharpens the
// troughs (.agents/skills/mirai-world/references/oceanography.md). A negative lambda gives the printed form.
spectrum_packed :: #force_inline proc "contextless" (mode:Spectrum_Mode,turn:f64) -> (p:[4][2]f32) {
    complex_add_i :: #force_inline proc "contextless" (a,b:[2]f32) -> [2]f32 {return {a.x-b.y,a.y+b.x}} // a + i b
    h:=spectrum_evolve(mode,turn)
    k:=mode.k
    number:=cmath.sqrt(k.x*k.x+k.y*k.y)
    if !(number>0) {return}
    // +i (k / |k|) h~ (D, above), i k h~ of [T] 37, and i k of the displacement: -(k k / |k|) h~.
    dx:=[2]f32{-h.y,h.x}*(k.x/number)
    dz:=[2]f32{-h.y,h.x}*(k.y/number)
    hx:=[2]f32{-h.y,h.x}*k.x
    hz:=[2]f32{-h.y,h.x}*k.y
    p[0]=complex_add_i(h,dx)
    p[1]=complex_add_i(dz,hx)
    p[2]=complex_add_i(hz,-h*(k.x*k.x/number))
    p[3]=complex_add_i(-h*(k.y*k.y/number),-h*(k.x*k.y/number))
    return
}

// The fields of the grid at a time: the spectra of its modes, then an inverse transform of each by rows and
// by columns. Unscaled: h(x) is the sum of [T] 36.
@(private)
spectrum_grid_evaluate :: proc "contextless" (g:^Spectrum_Grid,s:^Fluid_Spectrum,time:f64) {
    for c in 0..<SPECTRUM_CASCADES {spectrum_grid_cascade(g,s,time,c)}
    intrinsics.atomic_store_explicit(cast(^u64)&g.time,transmute(u64)time,.Release)
}

// spectrum_grid_evaluate with the cascades in parallel through the jobs of the world: each has its own fields
// and columns, and the plan of the FFT is only read.
@(private)
spectrum_grid_evaluate_parallel :: proc(w:^World,g:^Spectrum_Grid,s:^Fluid_Spectrum,time:f64) {
    Job :: struct {g:^Spectrum_Grid,s:^Fluid_Spectrum,time:f64}
    job:=Job{g,s,time}
    world_parallel(w,SPECTRUM_CASCADES,1,&job,proc(data:rawptr,first,last,worker:int) {
        job:=cast(^Job)data
        for c in first..<last {spectrum_grid_cascade(job.g,job.s,job.time,c)}
    })
    intrinsics.atomic_store_explicit(cast(^u64)&g.time,transmute(u64)time,.Release)
}

// The fields of one cascade at a time (spectrum_grid_evaluate).
@(private)
spectrum_grid_cascade :: proc "contextless" (g:^Spectrum_Grid,s:^Fluid_Spectrum,time:f64,c:int) #no_bounds_check {
    turn:=time/f64(s.repeat)
    turn-=cmath.floor(turn)
    N::SPECTRUM_CPU
    column:=g.column[c*2*N*SPECTRUM_COLUMNS:][:2*N*SPECTRUM_COLUMNS]
    {
        grids:=g.fields[c*4*SPECTRUM_GRID*2:][:4*SPECTRUM_GRID*2]
        for index in 0..<SPECTRUM_GRID {
            n,m:=spectrum_index(index%N,N),spectrum_index(index/N,N)
            p:[4][2]f32
            if abs(n)<SPECTRUM_CPU_MODES && abs(m)<SPECTRUM_CPU_MODES {p=spectrum_packed(g.modes[c*SPECTRUM_GRID+index],turn)}
            for f in 0..<4 {grids[(f*SPECTRUM_GRID+index)*2],grids[(f*SPECTRUM_GRID+index)*2+1]=p[f].x,p[f].y}
        }
        for f in 0..<4 {
            grid:=grids[f*SPECTRUM_GRID*2:][:SPECTRUM_GRID*2]
            // Columns first, then rows (the transform is separable): a column of modes all zero stays zero,
            // so only the groups of columns holding kept modes are gathered and transformed, and every row
            // after.
            for first:=0;first<N;first+=SPECTRUM_COLUMNS {
                if abs(spectrum_index(first,N))>=SPECTRUM_CPU_MODES && abs(spectrum_index(first+SPECTRUM_COLUMNS-1,N))>=SPECTRUM_CPU_MODES {continue}
                for row in 0..<N {
                    for b in 0..<SPECTRUM_COLUMNS {
                        column[(b*N+row)*2],column[(b*N+row)*2+1]=grid[(row*N+first+b)*2],grid[(row*N+first+b)*2+1]
                    }
                }
                for b in 0..<SPECTRUM_COLUMNS {math.fft_complex(&g.fft,column[b*N*2:][:N*2],1)}
                for row in 0..<N {
                    for b in 0..<SPECTRUM_COLUMNS {
                        grid[(row*N+first+b)*2],grid[(row*N+first+b)*2+1]=column[(b*N+row)*2],column[(b*N+row)*2+1]
                    }
                }
            }
            for row in 0..<N {math.fft_complex(&g.fft,grid[row*N*2:][:N*2],1)}
        }
    }
}

// Takes the fields of a grid to a time unless they are there. What asks the surface does (fluid_spot), so
// its answer is that of the grids at the time of the world whatever asked before; the queries of a step
// run in parallel, and the first of a time takes the grids there.
@(private)
spectrum_grid_at :: proc "contextless" (g:^Spectrum_Grid,s:^Fluid_Spectrum,time:f64) {
    if intrinsics.atomic_load_explicit(cast(^u64)&g.time,.Acquire)==transmute(u64)time {return}
    sync.mutex_lock(&g.lock)
    if g.time!=time {spectrum_grid_evaluate(g,s,time)}
    sync.mutex_unlock(&g.lock)
}

// The key of a spectrum: the values its modes come from (spectrum_modes_of).
spectrum_key :: proc(s:Fluid_Spectrum) -> u64 {
    s:=spectrum_modes_of(s)
    return base.hash64(mem.ptr_to_bytes(&s))|1
}

// The grids of the fluids of the model Fourier: their memory and modes made again when their spectrum
// changed, and their fields taken to the time of the world ahead of the queries of the step while a body may
// reach them (spectrum_wanted); else the first query takes them there (spectrum_grid_at). allocate: what
// makes and changes fluids (fluid_create, fluid_set) and puts a world back from a copy may allocate; a step
// does not, and takes the grids as they were made. False when some grid of a spectral sea has no memory.
@(private)
fluid_spectra_refresh :: proc(w:^World,allocate:=true) -> bool {
    if w.spectra==nil {
        any:=false
        for f in w.fluids[:w.fluid_high] {any||=f.generation&1==1 && f.waves.model==.Fourier}
        if !any {return true}
        if !allocate || !fluid_spectra_room(w) {return false}
    }
    made:=true
    for &f,i in w.fluids[:w.fluid_high] {
        g:=&w.spectra[i]
        if f.generation&1==0 || f.waves.model!=.Fourier {
            g.key=0
            continue
        }
        if g.modes==nil && (!allocate || !spectrum_grid_make(g,w.allocator)) {
            made=false
            continue
        }
        key:=spectrum_key(f.waves.spectrum)
        if key!=g.key {
            if !allocate {
                made=false
                continue
            }
            if !spectrum_grid_modes(g,&f.waves.spectrum,w.allocator) {
                made=false
                continue
            }
            g.key=key
            g.time=cmath.nan_f64()
        }
        if g.time!=w.time && spectrum_wanted(w,&f) {spectrum_grid_evaluate_parallel(w,g,&f.waves.spectrum,w.time)}
    }
    return made
}

// The list of the grids of the fluids, made the first time a spectral sea needs it. False without memory.
@(private)
fluid_spectra_room :: proc(w:^World) -> bool {
    if w.spectra!=nil {return true}
    failed:mem.Allocator_Error
    w.spectra,failed=make([]Spectrum_Grid,len(w.fluids),w.allocator)
    return failed==nil
}

// The memory of the grid of the spectral sea of slot index, made before the sea is: false without it.
@(private)
fluid_spectrum_room :: proc(w:^World,index:i32) -> bool {
    return fluid_spectra_room(w) && spectrum_grid_make(&w.spectra[index],w.allocator)
}

// The grid of slot index made, with the modes of the spectral sea of d, before the fluid takes the slot or
// changes (fluid_create, fluid_set): fluid_spectra_refresh then allocates and fails at nothing. False without
// memory, the modes of the grid as they were. prior: the waves of the fluid d changes.
@(private)
fluid_spectrum_ready :: proc(w:^World,index:i32,d:Fluid_Desc,prior:^Fluid_Waves=nil) -> bool {
    waves:=waves_of(d.waves)
    if waves.model!=.Fourier {return true}
    if !fluid_spectrum_room(w,index) || !fluid_spread_ready(w,d,prior) {return false}
    g:=&w.spectra[index]
    key:=spectrum_key(waves.spectrum)
    if g.key==key {return true}
    if !spectrum_grid_modes(g,&waves.spectrum,w.allocator) {return false}
    g.key,g.time=key,cmath.nan_f64()
    return true
}

// The grids of the spectral seas of src made in the slots of dst, with their modes, before a copy of src changes
// dst: refreshed after it, dst then allocates and fails at nothing. All or none: false without memory, the
// modes of every grid of dst as they were. dst.fluids holds the slots of src (world_state_fits).
@(private)
fluid_spectra_reserve :: proc(dst,src:^World) -> bool {
    other :: proc(dst:^World,f:^Fluid,i:int) -> bool {
        return f.generation&1==1 && f.waves.model==.Fourier && dst.spectra[i].key!=spectrum_key(f.waves.spectrum)
    }
    others:=0
    for &f,i in src.fluids[:src.fluid_high] {
        if f.generation&1==0 || f.waves.model!=.Fourier {continue}
        if !fluid_spectrum_room(dst,i32(i)) {return false}
        if other(dst,&f,i) {others+=1}
    }
    if others==0 {return true}
    // The sums of the rings of every sea first: only they ask for memory.
    sums,failed:=make([]Spectrum_Sums,others,dst.allocator)
    if failed!=nil {return false}
    defer {
        for &s in sums {spectrum_sums_free(&s,dst.allocator)}
        delete(sums,dst.allocator)
    }
    k:=0
    for &f,i in src.fluids[:src.fluid_high] {
        if !other(dst,&f,i) {continue}
        ok:bool
        if sums[k],ok=spectrum_sums_make(&f.waves.spectrum,dst.allocator);!ok {return false}
        k+=1
    }
    k=0
    for &f,i in src.fluids[:src.fluid_high] {
        if !other(dst,&f,i) {continue}
        g:=&dst.spectra[i]
        spectrum_grid_modes_of(g,&f.waves.spectrum,&sums[k])
        g.key,g.time=spectrum_key(f.waves.spectrum),cmath.nan_f64()
        k+=1
    }
    return true
}

// The spreads measured last (spectrum_measure, milliseconds), by the key of their modes: a fluid changed back
// to modes it had, or another fluid of the same modes, takes the spread again without measuring. A pure
// function of the modes, the same on every machine, outside snapshots.
SPECTRUM_SPREADS :: 4
Spectrum_Spread :: struct {key:u64,spread:f32}

// False, keeping nothing, without memory to measure it.
@(private)
spectrum_spread_of :: proc(w:^World,s:Fluid_Spectrum) -> (f32,bool) {
    key:=spectrum_key(s)
    for kept in w.spreads {if kept.key==key {return kept.spread,true}}
    unit:=s
    unit.amplitude=1
    spread:=spectrum_measure(&unit,w.allocator)
    if spread!=spread {return 0,false}
    w.spreads[w.spread_next%SPECTRUM_SPREADS]={key,spread}
    w.spread_next+=1
    w.stats.spectrum_measures+=1
    return spread,true
}

// The spread a fluid put with d takes, measured before it takes its slot or changes (fluid_put then finds it
// kept): false without memory for it, and the fluid is not made or changed.
@(private)
fluid_spread_ready :: proc(w:^World,d:Fluid_Desc,prior:^Fluid_Waves=nil) -> bool {
    waves:=waves_of(d.waves)
    if waves.model!=.Fourier {return true}
    if prior!=nil && prior.model==.Fourier && spectrum_modes_of(prior.spectrum)==spectrum_modes_of(waves.spectrum) {return true}
    _,ok:=spectrum_spread_of(w,waves.spectrum)
    return ok
}

// Whether a body of the world may reach the waves of a fluid by the next step: some body that is not static
// has its lowest point (its center less its extent) under the highest crest (SPECTRUM_REACH deviations)
// and SPECTRUM_NEAR more: the grids are then taken to the time of the world before the queries of the
// step, which run in parallel, ask them; a sea no body reaches costs nothing until something asks it.
@(private)
spectrum_wanted :: proc "contextless" (w:^World,f:^Fluid) -> bool {
    top:=f.position.y+spectrum_reach(&f.waves.spectrum)+SPECTRUM_NEAR
    for &b in w.bodies[:w.body_high] {
        if b.generation&1==1 && b.type!=.Static && b.center.y-b.max_extent<top {return true}
    }
    return false
}

@(private)
fluid_spectra_free :: proc(w:^World) {
    for &g in w.spectra {spectrum_grid_free(&g,w.allocator)}
    delete(w.spectra,w.allocator)
    w.spectra=nil
}

// The eight fields at a place of the world (x and z), summed over the cascades: h, Dx, Dz, dh/dx, dh/dz,
// dDx/dx, dDz/dz, dDx/dz, each sampled bilinearly on its periodic grid, times gain (spectrum_gain).
@(private)
spectrum_fields_at :: proc "contextless" (g:^Spectrum_Grid,x,z:f64,gain:f32) -> (v:[8]f32) #no_bounds_check {
    N::SPECTRUM_CPU
    sides:=SPECTRUM_SIDES
    for c in 0..<SPECTRUM_CASCADES {
        u:=x/f64(sides[c]);u=(u-cmath.floor(u))*f64(N)
        t:=z/f64(sides[c]);t=(t-cmath.floor(t))*f64(N)
        i0,j0:=int(u)%N,int(t)%N
        i1,j1:=(i0+1)%N,(j0+1)%N
        fu,ft:=f32(u-cmath.floor(u)),f32(t-cmath.floor(t))
        grids:=g.fields[c*4*SPECTRUM_GRID*2:]
        for f in 0..<4 {
            grid:=grids[f*SPECTRUM_GRID*2:]
            for part in 0..<2 {
                a:=grid[(j0*N+i0)*2+part];b:=grid[(j0*N+i1)*2+part]
                d:=grid[(j1*N+i0)*2+part];e:=grid[(j1*N+i1)*2+part]
                v[2*f+part]+=(a*(1-fu)+b*fu)*(1-ft)+(d*(1-fu)+e*fu)*ft
            }
        }
    }
    for &field in v {field*=gain}
    return
}

// Where the water that rests at a place of the world is, as an offset from it, the normal of the surface
// there and j, how the place it reaches changes with where it rests (x and z by x and z): [T] 44-45.
@(private)
spectrum_point :: proc "contextless" (g:^Spectrum_Grid,s:^Fluid_Spectrum,x,z:f64) -> (offset:Vec3,normal:Vec3,j:matrix[2,2]f32) {
    return spectrum_point_of(spectrum_fields_at(g,x,z,spectrum_gain(s)),s.choppiness)
}

// The displacement, the normal and the Jacobian of the map x -> x + lambda D from the eight fields of a place.
@(private)
spectrum_point_of :: proc "contextless" (v:[8]f32,l:f32) -> (offset:Vec3,normal:Vec3,j:matrix[2,2]f32) {
    offset={l*v[1],v[0],l*v[2]}
    j={1+l*v[5],l*v[7],l*v[7],1+l*v[6]}
    along_x:=Vec3{j[0,0],v[3],j[1,0]}
    along_z:=Vec3{j[0,1],v[4],j[1,1]}
    n:=Vec3{along_z.y*along_x.z-along_z.z*along_x.y,along_z.z*along_x.x-along_z.x*along_x.z,along_z.x*along_x.y-along_z.y*along_x.x}
    length:=cmath.sqrt(n.x*n.x+n.y*n.y+n.z*n.z)
    normal=length>1e-20?n/length:UP
    return
}

// The eight fields at a place (x and z of the world): of a grid, or summed mode by mode.
@(private)
Spectrum_Fields :: #type proc "contextless" (data:rawptr,x,z:f64) -> [8]f32

// The height over a place of the world above the still surface, and the normal there: the place where the
// water that reaches it rests, found by Newton from it. Where the map folds at the place itself, the height of
// the water that rests there (moved by lambda D); else the iterate where the map does not fold that misses least.
@(private)
spectrum_invert :: proc "contextless" (fields:Spectrum_Fields,data:rawptr,l:f32,x,z:f64) -> (height:f32,normal:Vec3) {
    p:=[2]f64{x,z}
    offset,n,j:=spectrum_point_of(fields(data,p.x,p.y),l)
    height,normal=offset.y,n
    best:=max(f64)
    for i in 0..=SPECTRUM_ITERATIONS {
        det:=f64(j[0,0]*j[1,1]-j[0,1]*j[1,0])
        if !(det>SPECTRUM_FOLD) {break}
        miss:=[2]f64{p.x+f64(offset.x)-x,p.y+f64(offset.z)-z}
        far:=miss.x*miss.x+miss.y*miss.y
        if far<best {best,height,normal=far,offset.y,n}
        if far<SPECTRUM_CLOSE*SPECTRUM_CLOSE || i==SPECTRUM_ITERATIONS {break}
        p-={f64(j[1,1])*miss.x-f64(j[0,1])*miss.y,f64(j[0,0])*miss.y-f64(j[1,0])*miss.x}/det
        offset,n,j=spectrum_point_of(fields(data,p.x,p.y),l)
    }
    return
}

// The surface over a place on the grids of the physics.
@(private)
spectrum_surface :: proc "contextless" (g:^Spectrum_Grid,s:^Fluid_Spectrum,x,z:f64) -> (height:f32,normal:Vec3) {
    At :: struct {g:^Spectrum_Grid,gain:f32}
    at:=At{g,spectrum_gain(s)}
    grid :: proc "contextless" (data:rawptr,x,z:f64) -> [8]f32 {at:=cast(^At)data;return spectrum_fields_at(at.g,x,z,at.gain)}
    return spectrum_invert(grid,&at,s.choppiness,x,z)
}

// The fold of a spectral sea at the water that rests at a place.
Fluid_Fold :: struct {
    j:f32,          // the Jacobian of the map there ([T] 45): under 0 the surface folds over itself
    least:f32,      // J-, its least eigenvalue ([T] 46-47): under 0 the fold has begun
    across:[2]f32,  // e-, x and z: the horizontal direction the water folds along (either way)
    at:Vec3,        // where that water is
    wind:[2]f32,    // m/s of its spectrum, along x and z
    user_data:u64,  // of the fluid
}

// The least eigenvalue of the Jacobian matrix of the map (symmetric: dDx/dz = dDz/dx) and its unit
// eigenvector: J- and e- of [T] 46-47.
@(private)
fold_least :: proc "contextless" (m:matrix[2,2]f32) -> (least:f32,across:[2]f32) {
    a,b,d:=m[0,0],0.5*(m[0,1]+m[1,0]),m[1,1]
    half:=0.5*(a-d)
    r:=cmath.sqrt(half*half+b*b)
    least=0.5*(a+d)-r
    // (b, least - a) and (least - d, b) are both along e-: take the longer.
    u,v:=[2]f32{b,least-a},[2]f32{least-d,b}
    e:=u.x*u.x+u.y*u.y>=v.x*v.x+v.y*v.y?u:v
    n:=cmath.sqrt(e.x*e.x+e.y*e.y)
    across=n>1e-12?e/n:[2]f32{1,0}
    return
}

// The fold of the first plane of the model Fourier in a world at a place (x and z of the world). Takes its
// grids to the time of the world as a query does. False without such a plane or memory for its grids, or at
// a place that is not finite.
fluid_fold :: proc(w:^World,x,z:f32) -> (fold:Fluid_Fold,ok:bool) {
    if !(x-x==0) || !(z-z==0) {return}
    for &f,i in w.fluids[:w.fluid_high] {
        if f.generation&1==0 || f.waves.model!=.Fourier || f.shape!=.Plane {continue}
        if i>=len(w.spectra) || w.spectra[i].key==0 {return}
        g:=&w.spectra[i]
        spectrum_grid_at(g,&f.waves.spectrum,w.time)
        offset,_,m:=spectrum_point(g,&f.waves.spectrum,f64(x),f64(z))
        least,across:=fold_least(m)
        return {m[0,0]*m[1,1]-m[0,1]*m[1,0],least,across,Vec3{x,f.position.y,z}+offset,f.waves.spectrum.wind,f.user_data},true
    }
    return
}

// The modes of a spectrum the physics keeps that are not zero (|n|, |m| < SPECTRUM_CPU_MODES), for
// spectrum_surface_at. False when there is no memory for them.
spectrum_modes_kept :: proc(s:^Fluid_Spectrum,modes:^[dynamic]Spectrum_Mode) -> bool {
    clear(modes)
    sums,ok:=spectrum_sums_make(s,context.allocator)
    if !ok {return false}
    defer spectrum_sums_free(&sums,context.allocator)
    for c in 0..<SPECTRUM_CASCADES {
        for m in -SPECTRUM_CPU_MODES+1..<SPECTRUM_CPU_MODES {
            for n in -SPECTRUM_CPU_MODES+1..<SPECTRUM_CPU_MODES {
                mode:=spectrum_mode(s,c,n,m,&sums)
                if mode.h0=={} && mode.h0_minus=={} {continue}
                if _,failed:=append(modes,mode);failed!=nil {return false}
            }
        }
    }
    return true
}

// The surface over a place at any time, as spectrum_surface finds it on the grids of the physics at the
// time of the world, but summing the modes (spectrum_modes_kept) at each place, [T] 36, 37 and 44: what
// draws the water at the time of a frame asks it. now: scratch as long as modes (the still surface without it).
spectrum_surface_at :: proc "contextless" (modes:[]Spectrum_Mode,now:[]Spectrum_Now,s:^Fluid_Spectrum,time:f64,x,z:f64) -> (height:f32,normal:Vec3) {
    if len(now)<len(modes) {return 0,UP}
    turn:=time/f64(s.repeat)
    turn-=cmath.floor(turn)
    gain:=spectrum_gain(s)
    sides:=SPECTRUM_SIDES
    for mode,i in modes {
        at:=&now[i]
        at^={h=spectrum_evolve(mode,turn)*gain}
        k:=cmath.sqrt(mode.k.x*mode.k.x+mode.k.y*mode.k.y)
        if !(k>0) || (mode.h0=={} && mode.h0_minus=={}) {continue}
        at.inverse=1/k
        cascade:=0
        for cascade<SPECTRUM_CASCADES-1 && !spectrum_keeps(cascade,k) {cascade+=1}
        step:=2*cmath.PI/sides[cascade]
        n,m:=int(cmath.round(mode.k.x/step)),int(cmath.round(mode.k.y/step))
        at.cascade=u8(cascade)
        at.table=abs(n)<=SPECTRUM_TABLE && abs(m)<=SPECTRUM_TABLE && f32(n)*step==mode.k.x && f32(m)*step==mode.k.y
        if at.table {at.n,at.m=i8(n),i8(m)}
    }
    Sum :: struct {modes:[]Spectrum_Mode,now:[]Spectrum_Now}
    sum:=Sum{modes,now}
    summed :: proc "contextless" (data:rawptr,x,z:f64) -> (v:[8]f32) #no_bounds_check {
        sum:=cast(^Sum)data
        f:[8]f64
        // The modes lie on the lattice of their cascade, k = (n, m) 2 pi / L_c: exp(i k.x) = ex[n] ez[m], each
        // factor of its own sine and cosine, so a mode is a product, not a sine and a cosine of its own.
        R :: SPECTRUM_TABLE
        sides:=SPECTRUM_SIDES
        ex,ez:[SPECTRUM_CASCADES][2*R+1][2]f64
        for c in 0..<SPECTRUM_CASCADES {
            step:=2*cmath.PI/sides[c]
            for n in -R..=R {
                kn:=f64(f32(n)*step)
                ax,az:=kn*x,kn*z
                ex[c][n+R]={cmath.cos(ax),cmath.sin(ax)}
                ez[c][n+R]={cmath.cos(az),cmath.sin(az)}
            }
        }
        for mode,i in sum.modes {
            at:=sum.now[i]
            if !(at.inverse>0) {continue}
            kx,kz,inverse:=f64(mode.k.x),f64(mode.k.y),f64(at.inverse)
            c,s:f64
            if at.table {
                a,b:=ex[at.cascade][int(at.n)+R],ez[at.cascade][int(at.m)+R]
                c,s=a.x*b.x-a.y*b.y,a.x*b.y+a.y*b.x
            } else {
                a:=kx*x+kz*z
                c,s=cmath.cos(a),cmath.sin(a)
            }
            re,im:=f64(at.h.x)*c-f64(at.h.y)*s,f64(at.h.x)*s+f64(at.h.y)*c
            // Real parts of h~, +i k^ h~ (D, spectrum_packed), i k h~ and the derivatives of D ([T] 36, 44, 37).
            f[0]+=re;f[1]-=kx*inverse*im;f[2]-=kz*inverse*im;f[3]-=kx*im;f[4]-=kz*im
            f[5]-=kx*kx*inverse*re;f[6]-=kz*kz*inverse*re;f[7]-=kx*kz*inverse*re
        }
        for value,i in f {v[i]=f32(value)}
        return
    }
    return spectrum_invert(summed,&sum,s.choppiness,x,z)
}
