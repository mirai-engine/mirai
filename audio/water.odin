package mirai_audio

import "core:math"

// Water as a medium of sound: what it takes of a tone of each frequency over a meter, by Francois and
// Garrison 1982 (J. Acoust. Soc. Am. 72:896, part I, and 72:1879, part II, whose fig. 7 sums it up):
// - the relaxation of the boric acid and the magnesium sulfate that the salt of the sea brings, fitted to
//   measurements in the sea at -2 to 22 C, 30 to 35 per mille and down to 3500 m;
// - the absorption of pure water, about three times its viscous (classical) one, fitted to Pinkerton's
//   measurements over 0 to 60 C (part I, eq. 5 and 6): 25e-15 Np m^-1 Hz^-2 at 20 C.
// Within 0.4 % of their table IV (35 per mille, 0 to 30 C, 0.4 kHz to 1 MHz) where it has three significant
// figures. Fresh water has no salt, so
// only the pure water term; past -2 to 60 C, the terms at the nearer edge.

Water :: struct {
    celsius:f64,
    salinity:f64, // per mille: 0 fresh, 35 the open sea
    ph:f64,       // of the boric acid; fresh water has none
    depth:f64,    // m, of the pressure on the relaxations
}

// Fresh water at 20 C near the surface: the water of WATER_ABSORPTION.
WATER_FRESH :: Water{20,0,8,0}

// What WATER_FRESH takes of each band at its BAND_MIDDLES, nepers a meter (water_bands): next to the air's
// AIR_ABSORPTION, almost nothing, 6.5e-6 at 16 kHz.
WATER_ABSORPTION :: [BANDS]f32{4.054392e-09,1.6217565e-07,6.487027e-06}

@(private="file") NEPERS_DB :: 8.685889638065035 // dB a neper, 20 / ln 10

// Whether a water is one the equations take: -2 to 100 C, 0 to 50 per mille, a pH of 0 to 14 and 0 to
// 11000 m.
water_valid :: proc "contextless" (water:Water) -> bool {
    return water.celsius>=-2 && water.celsius<=100 && water.salinity>=0 && water.salinity<=50 &&
        water.ph>=0 && water.ph<=14 && water.depth>=0 && water.depth<=11000
}

// What water takes of a tone of frequency Hz over a meter, nepers (of its pressure amplitude); 0 for a
// water that is not valid or a frequency not above 0.
water_absorption_at :: proc "contextless" (water:Water,frequency:f64) -> f64 {
    if !water_valid(water) || !(frequency>0) {return 0}
    T:=clamp(water.celsius,-2,60)
    S,D:=water.salinity,water.depth
    f:=frequency/1000 // kHz, as the equations take it
    f2:=f*f
    // The pure water term, dB/km/kHz^2, and its pressure correction.
    a3:=4.937e-4-2.59e-5*T+9.11e-7*T*T-1.50e-8*T*T*T if T<=20 else 3.964e-4-1.146e-5*T+1.45e-7*T*T-6.5e-10*T*T*T
    db:=a3*(1-3.83e-5*D+4.9e-10*D*D)*f2
    if S>0 {
        c:=1412+3.21*T+1.19*S+0.0167*D // their approximate speed of sound, m/s
        theta:=273+T
        // Boric acid: relaxation frequency f1 kHz.
        a1:=8.86/c*math.pow(10,0.78*water.ph-5)
        f1:=2.8*math.sqrt(S/35)*math.pow(10,4-1245/theta)
        // Magnesium sulfate: relaxation frequency fm kHz.
        a2:=21.44*S/c*(1+0.025*T)
        p2:=1-1.37e-4*D+6.2e-9*D*D
        fm:=8.17*math.pow(10,8-1990/theta)/(1+0.0018*(S-35))
        db+=a1*f1*f2/(f2+f1*f1)+a2*p2*fm*f2/(f2+fm*fm)
    }
    return db/NEPERS_DB/1000
}

// What water takes of each band at its BAND_MIDDLES, nepers a meter; false, with WATER_ABSORPTION, for a
// water that is not valid.
water_bands :: proc "contextless" (water:Water) -> (absorption:[BANDS]f32,ok:bool) {
    if !water_valid(water) {return WATER_ABSORPTION,false}
    for f,i in BAND_MIDDLES {absorption[i]=f32(water_absorption_at(water,f64(f)))}
    return absorption,true
}
