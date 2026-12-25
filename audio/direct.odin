package mirai_audio

import "core:math"
import mm "mirai:std/math"

// The direct sound of a spatial voice, translated from Steam Audio's direct
// effect (direct_effect.cpp, direct_simulator.cpp, air_absorption.cpp,
// directivity.cpp, eq_effect.cpp, iir.cpp): one gain and a three-band EQ from
// the distance, the air, the directivity of the source and what hides it.

// Bands of the EQ, in Hz: below 800, 800 to 8000 and above 8000.
BANDS :: 3
// Default transmission of what hides a source (Steam Audio's default
// material), low to high band: a wall lets through some lows and few highs.
TRANSMISSION_DEFAULT :: [BANDS]f32{0.1,0.05,0.03}

// How a source sends its sound around it: a dipole that is weight parts
// figure-eight and the rest omnidirectional, raised to power. Weight 0, or
// power 0, sounds the same all around; weight 0.5 with power 1 is a cardioid
// that faces -Z of the source. A talker (talker true) sends each band as a person speaking does (TALKER_DIRECTIVITY), weight and power
// left aside.
Directivity :: struct {
    weight,power:f32,
    talker:bool,
}

// A person speaking, facing -Z: Chu and Warnock 2002 (NRC IRC RR-104, 40 talkers), appendix, all subjects, the
// horizontal plane (elevation 0, the row of each azimuth in its block of nine elevations, read from the rendered
// pages 30-33): the level of speech relative to straight ahead at 0 to 180 degrees, every 15, in third octaves from
// 160 Hz to 8 kHz. Each band of the EQ is the mean energy of its third octaves (160 to 630 Hz, 800 to 6300 Hz, and
// 8 kHz for the high band, 16 kHz unmeasured), as if the speech straight ahead were flat across them. It is not:
// speech falls above some 500 Hz, so these means weigh the upper third octaves of a band more than speech does. The
// dipole of Directivity is fitted to them in dB by least squares: within 0.40, 0.97 and 0.39 dB of the table. At 180
// degrees it is 5.3, 9.1 and 18.9 dB down. Out of the horizontal plane the angle from the axis is taken as the azimuth
// (their vertical plane is not used).
TALKER_DIRECTIVITY :: [BANDS]Directivity{{weight=0.3055,power=0.6669},{weight=0.3512,power=0.9532},{weight=0.1097,power=8.6383}}

// Whether a directivity sends more one way than another: a source whose rotation counts.
directivity_on :: #force_inline proc "contextless" (d:Directivity) -> bool {return d.talker || d.weight>0 && d.power>0}

// The frequency each band stands for, Hz: what a medium's absorption is taken at for it, and the middle a
// low-pass filter is read at (lowpass_bands).
BAND_MIDDLES :: [BANDS]f32{400,2529.822,16000} // half the low edge, the geometric middle, twice the high edge
@(private) EQ_GAIN_MIN :: f32(0.0625)
@(private) EQ_GAIN_STEP :: f32(0.0115) // 0.1 dB: below what an ear tells apart
@(private) EQ_FLAT :: f32(0.944)       // -0.5 dB: a band this near unity is not heard dulled
@(private) BAND_EDGES :: [2]f32{800,8000}

// The part of each band the air, or the medium of absorption nepers a meter, lets through over distance
// meters.
air_absorption :: proc "contextless" (distance:f32,absorption:=AIR_ABSORPTION) -> (gains:[BANDS]f32) {
    d:=max(distance,0)
    for c,i in absorption {gains[i]=math.exp(-c*d)}
    return
}

// The part of each band a low-pass filter of cutoff Hz lets through, as a
// bus's (two poles), at the middle of the band: what a listener under water
// hears of a sound through its EQ, the magnitude of a second-order Butterworth
// low-pass, 1 / sqrt(1 + (f / cutoff)^4). 1 for no cutoff.
lowpass_bands :: proc "contextless" (cutoff:f32) -> (gains:[BANDS]f32) {
    gains={1,1,1}
    if !(cutoff>0) || !finite(cutoff) {return}
    for f,i in BAND_MIDDLES {
        r:=f/cutoff
        gains[i]=1/math.sqrt(1+r*r*r*r)
    }
    return
}

// The gain of each band of a source with a directivity, turned by rotation, toward a point.
directivity_bands :: proc "contextless" (d:Directivity,source:[3]f32,rotation:quaternion128,point:[3]f32) -> (gains:[BANDS]f32) {
    if !d.talker {
        g:=directivity_gain(d,source,rotation,point)
        return {g,g,g}
    }
    for b,i in TALKER_DIRECTIVITY {gains[i]=directivity_gain(b,source,rotation,point)}
    return
}

// The gain of a source with a directivity, turned by rotation, toward a point (a talker's: of its middle band).
directivity_gain :: proc "contextless" (d:Directivity,source:[3]f32,rotation:quaternion128,point:[3]f32) -> f32 {
    if d.talker {
        talker:=TALKER_DIRECTIVITY
        return directivity_gain(talker[1],source,rotation,point)
    }
    if d.weight==0 {return 1}
    to:=point-source
    length:=math.sqrt(to.x*to.x+to.y*to.y+to.z*to.z)
    if !(length>1e-6) {return 1}
    local:=mm.quat_rotate(conj(quat_unit(rotation)),to/length)
    return math.pow(abs((1-d.weight)+d.weight*-local.z),d.power)
}

@(private)
quat_unit :: proc "contextless" (q:quaternion128) -> quaternion128 {
    length:=math.sqrt(real(q)*real(q)+imag(q)*imag(q)+jmag(q)*jmag(q)+kmag(q)*kmag(q))
    if !(length>1e-6) || !finite(length) {return 1}
    return quaternion(real=real(q)/length,imag=imag(q)/length,jmag=jmag(q)/length,kmag=kmag(q)/length)
}

// DirectEffect::calculateGainAndEQ with frequency-dependent transmission:
// occlusion is how hidden the source is (0 in sight, 1 hidden) and
// transmission the part of each band what hides it lets through. The EQ is
// normalized to a peak of 1, with the rest in the gain, and floored as depth
// says.
direct_gain_eq :: proc "contextless" (attenuation:f32,directivity:[BANDS]f32,air:[BANDS]f32,occlusion:f32,transmission:[BANDS]f32,depth:=Eq_Depth.Steam_Audio) -> (gain:f32,eq:[BANDS]f32) {
    gain=attenuation
    visible:=1-clamp(occlusion,0,1)
    for i in 0..<BANDS {eq[i]=directivity[i]*air[i]*(visible+(1-visible)*clamp(transmission[i],0,1))}
    peak:=max(eq[0],eq[1],eq[2])
    if !(peak>=1.17549435e-38) {return 0,{1,1,1}}
    floors:=eq_floors(depth)
    for &g,i in eq {g=max(g/peak,floors[i])}
    gain*=peak
    return
}

// How deep the EQ of a spatial voice takes a band under its loudest, in the
// tradeoff of cost and realism of the direct sound.
// - Steam_Audio: Steam Audio's (EQEffect::normalizeGains): each band at most
//   EQ_GAIN_MIN, 24 dB, under the loudest, which its direct_effect.cpp keeps
//   "for a good EQ response", in three filters, the low shelf, the peak and
//   the high shelf. These miss the gain of each band at its middle by up to
//   1.1 dB where they spill into each other.
// - Deep: the high band down to EQ_GAIN_MIN cubed, 72 dB: what it takes past
//   24 dB goes to one or two more high shelves of 24 dB at most, the depth of
//   Steam Audio's own, and the gains of the three are corrected
//   (EQ_DEEP_ROUNDS) so that the cascade meets each band at its middle. A
//   medium that takes the highs within a meter, as CO2, is heard so. It costs
//   those filters on each channel of such a voice, and the correction each
//   time its gains move.
Eq_Depth :: enum u8 {Steam_Audio,Deep}

// The filters of the EQ of a voice at most: Deep's.
EQ_STAGES :: BANDS+2
// Rounds of Deep's correction: in the tests a third moves no band by 0.1 dB.
@(private) EQ_DEEP_ROUNDS :: 2
// The most the correction raises a filter over unity (6 dB), against what its
// neighbours take of its middle.
@(private) EQ_DEEP_BOOST :: f32(2)

// The least gain of each band under the loudest.
@(private)
eq_floors :: proc "contextless" (depth:Eq_Depth) -> [BANDS]f32 {
    if depth==.Deep {return {EQ_GAIN_MIN,EQ_GAIN_MIN,EQ_GAIN_MIN*EQ_GAIN_MIN*EQ_GAIN_MIN}}
    return EQ_GAIN_MIN
}

@(private)
Biquad_State :: struct {z1,z2:f32} // transposed direct form II

// The shelves and the peak are those of Bristow-Johnson's Audio EQ Cookbook (the shelves of Q 0.707).
@(private)
biquad_shelf :: proc "contextless" (cutoff,gain:f32,sample_rate:int,high:bool) -> Biquad {
    w0:=2*math.PI*f64(cutoff)/f64(sample_rate)
    cw,sw:=math.cos(w0),math.sin(w0)
    alpha:=sw/(2*0.707)
    a:=math.sqrt(f64(gain))
    root:=2*math.sqrt(a)*alpha
    s:=f64(1) if high else -1
    a0:=(a+1)-s*(a-1)*cw+root
    a1:=s*2*((a-1)-s*(a+1)*cw)
    a2:=(a+1)-s*(a-1)*cw-root
    b0:=a*((a+1)+s*(a-1)*cw+root)
    b1:=-s*2*a*((a-1)+s*(a+1)*cw)
    b2:=a*((a+1)+s*(a-1)*cw-root)
    return {f32(b0/a0),f32(b1/a0),f32(b2/a0),f32(a1/a0),f32(a2/a0)}
}
@(private)
biquad_peaking :: proc "contextless" (low,high,gain:f32,sample_rate:int) -> Biquad {
    center:=math.sqrt(f64(low)*f64(high))
    q_inverse:=(f64(high)-f64(low))/center
    w0:=2*math.PI*center/f64(sample_rate)
    cw,sw:=math.cos(w0),math.sin(w0)
    alpha:=sw*q_inverse/2
    a:=math.sqrt(f64(gain))
    a0:=1+alpha/a
    return {f32((1+alpha*a)/a0),f32(-2*cw/a0),f32((1-alpha*a)/a0),f32(-2*cw/a0),f32((1-alpha/a)/a0)}
}

// EQEffect::setFilterGains: a low shelf, a peak and a high shelf; Deep adds
// the high shelves of what the high band takes past EQ_GAIN_MIN and corrects
// the gains of the three for what each filter takes of the middles of the
// others. count: the filters that run, the first of filters.
@(private)
eq_filters :: proc "contextless" (gains:[BANDS]f32,sample_rate:int,depth:=Eq_Depth.Steam_Audio) -> (filters:[EQ_STAGES]Biquad,count:int) {
    edges:=BAND_EDGES
    three :: proc "contextless" (filters:^[EQ_STAGES]Biquad,gains:[BANDS]f32,edges:[2]f32,sample_rate:int) {
        filters[0]=biquad_shelf(edges[0],gains[0],sample_rate,false)
        filters[1]=biquad_peaking(edges[0],edges[1],gains[1],sample_rate)
        filters[2]=biquad_shelf(edges[1],gains[2],sample_rate,true)
    }
    count=BANDS
    if depth!=.Deep {
        three(&filters,gains,edges,sample_rate)
        return
    }
    floors:=eq_floors(.Deep)
    goal:[BANDS]f32
    for &g,i in goal {g=clamp(gains[i],floors[i],1) if gains[i]==gains[i] else 1}
    main:=goal
    for &g in main {g=max(g,EQ_GAIN_MIN)}
    if rest:=goal[2]/main[2];rest<1 {
        // As few shelves as take it with none past EQ_GAIN_MIN, sharing it evenly.
        more:=1 if rest>=EQ_GAIN_MIN else 2
        share:=math.pow(rest,1/f32(more))
        for k in 0..<more {filters[BANDS+k]=biquad_shelf(edges[1],share,sample_rate,true)}
        count+=more
    }
    for round in 0..=EQ_DEEP_ROUNDS {
        three(&filters,main,edges,sample_rate)
        if round==EQ_DEEP_ROUNDS {break}
        have:=cascade_gains(filters[:count],sample_rate)
        for &g,i in main {
            if have[i]>0 {g=clamp(g*goal[i]/have[i],EQ_GAIN_MIN,EQ_DEEP_BOOST)}
        }
    }
    return
}

// The gain of a cascade of filters at each of BAND_MIDDLES: the product of
// |H(e^jw)| of each, H = (b0 + b1 z^-1 + b2 z^-2) / (1 + a1 z^-1 + a2 z^-2).
@(private)
cascade_gains :: proc "contextless" (filters:[]Biquad,sample_rate:int) -> (gains:[BANDS]f32) {
    for f,i in BAND_MIDDLES {gains[i]=f32(cascade_gain_at(filters,2*math.PI*f64(f)/f64(sample_rate)))}
    return
}

// The magnitude of a cascade of biquads at the angular frequency w (rad a sample).
cascade_gain_at :: proc "contextless" (filters:[]Biquad,w:f64) -> f64 {
    c1,s1,c2,s2:=math.cos(w),math.sin(w),math.cos(2*w),math.sin(2*w)
    g:=f64(1)
    for b in filters {
        nr,ni:=f64(b.b0)+f64(b.b1)*c1+f64(b.b2)*c2,-(f64(b.b1)*s1+f64(b.b2)*s2)
        dr,di:=1+f64(b.a1)*c1+f64(b.a2)*c2,-(f64(b.a1)*s1+f64(b.a2)*s2)
        g*=math.sqrt((nr*nr+ni*ni)/(dr*dr+di*di))
    }
    return g
}

// IIR2Filterer::apply over a cascade, in place: its count stages (3 to
// EQ_STAGES) in one pass over the samples.
@(private)
eq_run :: proc "contextless" (filters:^[EQ_STAGES]Biquad,states:^[EQ_STAGES]Biquad_State,samples:[]f32,count:=BANDS) {
    switch count {
    case BANDS+1:eq_stages(filters,states,samples,BANDS+1)
    case EQ_STAGES:eq_stages(filters,states,samples,EQ_STAGES)
    case:eq_stages(filters,states,samples,BANDS)
    }
}

@(private)
eq_stages :: proc "contextless" (filters:^[EQ_STAGES]Biquad,states:^[EQ_STAGES]Biquad_State,samples:[]f32,$N:int) #no_bounds_check {
    #assert(N>=BANDS && N<=EQ_STAGES)
    f,s:=filters^,states^
    for &x in samples {
        #unroll for k in 0..<N {
            y:=f[k].b0*x+s[k].z1
            s[k].z1=f[k].b1*x-f[k].a1*y+s[k].z2
            s[k].z2=f[k].b2*x-f[k].a2*y
            x=y
        }
    }
    states^=s
}
