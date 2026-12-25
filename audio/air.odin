package mirai_audio

import "core:math"

// The air as a medium of sound, by its temperature, relative humidity and pressure:
// - What it takes of a tone of each frequency over a meter: the classical absorption and the relaxation
//   of its oxygen and nitrogen. That is ISO 9613-1:1993 as Bass, Sutherland, Zuckerwar, Blackstock and
//   Hester 1995 write it (J. Acoust. Soc. Am. 97:680, eq. 2-6), with the constant 0.01275 of their
//   erratum (JASA 99:1259, 1996): within 0.04 % of their worked example (1 kHz, 20 C, 10 %, half an
//   atmosphere: 1.078 dB per 100 m). ISO 9613-1 gives it within 10 % from -20 to 50 C and within 50 % above
//   200 K; past those ranges it is an extrapolation. The molar concentration of the vapor is held to 6 %, the
//   0.06 of air_vapor: at a low pressure or above 100 C the humidity would give more than the air can hold.
// - How fast it carries it: Cramer 1993 (JASA 93:2510), eq. 15 and table III. It holds for 0 to 30 C,
//   75 to 102 kPa and a water vapor mole fraction up to 0.06, from the humidity by Giacomo's formulas of
//   its appendix (A1-A3). Out of that range it is the speed at the nearer edge times sqrt(T / T_edge),
//   as an ideal gas's.
// - How heavy it is: an ideal gas of Cramer's dry air (table I, 28.96444 g/mol with its 314 ppm of CO2) and
//   water vapor (18.01534 g/mol), the vapor's mole fraction as for the speed. With the speed, its
//   characteristic impedance rho c (Kuttruff, Room Acoustics, eq. 1.9-1.10, gives 414 kg/(m2 s) for normal
//   conditions; AIR_STANDARD's is 412.4), what a sound crossing into another medium meets (boundary_transmission).

Air :: struct {
    kelvin:f64,
    humidity:f64, // relative, percent
    pascals:f64,
}

// 20 C, 50 % and 101.325 kPa: the air of AIR_ABSORPTION and AIR_SPEED.
AIR_STANDARD :: Air{293.15,50,101325}

// What AIR_STANDARD takes of each band at its BAND_MIDDLES, nepers a meter (air_bands): what a listener in
// another medium does not take (listener_air_set).
AIR_ABSORPTION :: [BANDS]f32{0.0002577642,0.0015990583,0.041968804}
// The speed of sound of AIR_STANDARD, m/s, with 314 ppm of CO2 (air_sound_speed).
AIR_SPEED :: f32(343.9944)

@(private="file") AIR_T0 :: 293.15         // K, the reference temperature of Bass et al.
@(private="file") AIR_T01 :: 273.16        // K, the triple point of water
@(private="file") AIR_ATMOSPHERE :: 101325 // Pa
@(private="file") AIR_CO2 :: 0.000314      // the CO2 mole fraction of Cramer's standard air
@(private="file") AIR_DRY_MOLAR :: 28.96444e-3   // kg/mol of Cramer's dry air: the sum of the contributions of his table I
@(private="file") AIR_VAPOR_MOLAR :: 18.01534e-3 // kg/mol of water vapor, his table I
@(private="file") AIR_GAS_CONSTANT :: 8.314462618 // J/(mol K), exact since the SI of 2019

// Whether an air is one the models take: a temperature from 150 to 400 K, a humidity from 0 to 100 % and a
// pressure from 1 to 200 kPa.
air_valid :: proc "contextless" (air:Air) -> bool {
    return air.kelvin>=150 && air.kelvin<=400 && air.humidity>=0 && air.humidity<=100 && air.pascals>=1000 && air.pascals<=200000
}

// What air takes of a tone of frequency Hz over a meter, nepers (of its pressure amplitude); 0 for an
// air that is not valid or a frequency not above 0.
air_absorption_at :: proc "contextless" (air:Air,frequency:f64) -> f64 {
    if !air_valid(air) || !(frequency>0) {return 0}
    T,ps:=air.kelvin,air.pascals/AIR_ATMOSPHERE // ps in atmospheres
    // The molar concentration of water vapor, percent: eq. 6 with the saturation pressure of eq. 2, at most
    // 6 % (a mole fraction of 0.06, as air_vapor), which a low pressure or a heat past 100 C would exceed.
    h:=min(air.humidity*math.pow(10,-6.8346*math.pow(AIR_T01/T,1.261)+4.6151)/ps,6)
    // The relaxation frequencies of oxygen and nitrogen over the pressure, Hz per atmosphere (eq. 4, 5).
    fro:=24+4.04e4*h*(0.02+h)/(0.391+h)
    frn:=math.sqrt(AIR_T0/T)*(9+280*h*math.exp(-4.17*(math.pow(AIR_T0/T,1.0/3)-1)))
    F:=frequency/ps
    relaxation:=0.01275*math.exp(-2239.1/T)/(fro+F*F/fro)+0.1068*math.exp(-3352/T)/(frn+F*F/frn)
    return ps*F*F*(1.84e-11*math.sqrt(T/AIR_T0)+math.pow(T/AIR_T0,-2.5)*relaxation)
}

// The speed of sound of air with a CO2 mole fraction co2, m/s; 0 for an air that is not valid.
air_sound_speed :: proc "contextless" (air:Air,co2:f64=AIR_CO2) -> f64 {
    if !air_valid(air) || !(co2>=0 && co2<=0.01) {return 0}
    // Cramer's range: 0 to 30 C and 75 to 102 kPa. Past it, its edge, and the temperature as an ideal gas.
    T:=clamp(air.kelvin,273.15,303.15)
    p:=clamp(air.pascals,75000,102000)
    t:=T-273.15
    xw:=air_vapor(air.humidity,T,p)
    xc:=co2
    c:=331.5024+0.603055*t-0.000528*t*t+
        (51.471935+0.1495874*t-0.000782*t*t)*xw+
        (-1.82e-7+3.73e-8*t-2.93e-10*t*t)*p+
        (-85.20931-0.228525*t+5.91e-5*t*t)*xc+
        -2.835149*xw*xw-2.15e-13*p*p+29.179762*xc*xc+0.000486*xw*p*xc
    return c*math.sqrt(air.kelvin/T)
}

// The mole fraction of water vapor of air at a relative humidity (percent), T (K) and p (Pa) in Cramer's range
// (his appendix, A1-A3: relative humidity x enhancement x saturation pressure / p), up to 0.06.
air_vapor :: proc "contextless" (humidity,T,p:f64) -> f64 {
    t:=T-273.15
    enhancement:=1.00062+3.14e-8*p+5.6e-7*t*t
    saturation:=math.exp(1.2811805e-5*T*T-1.9509874e-2*T+34.04926034-6.3536311e3/T)
    return min(humidity/100*enhancement*saturation/p,0.06)
}

// The density of air, kg/m3, as an ideal gas of dry air and water vapor; 0 for an air that is not valid. The
// vapor's fraction is that of the edge of Cramer's range past it, as for the speed.
air_density :: proc "contextless" (air:Air) -> f64 {
    if !air_valid(air) {return 0}
    xw:=air_vapor(air.humidity,clamp(air.kelvin,273.15,303.15),clamp(air.pascals,75000,102000))
    molar:=AIR_DRY_MOLAR*(1-xw)+AIR_VAPOR_MOLAR*xw
    return air.pascals*molar/(AIR_GAS_CONSTANT*air.kelvin)
}

// What of the energy of a plane wave passes from a medium of characteristic impedance from (rho c, kg/(m2 s))
// into one of to, at normal incidence: 1 - |R|2 with R = (Z - rho c)/(Z + rho c), Kuttruff eq. 2.7-2.8, the wall
// being the second medium, whose impedance is its rho c. The same either way: air into water or water into air
// lets 0.11 % through, -29.5 dB. 1 when either is not above 0.
boundary_transmission :: proc "contextless" (from,to:f32) -> f32 {
    if !(from>0) || !(to>0) || from==to {return 1}
    a,b:=f64(from),f64(to)
    return f32(4*a*b/((a+b)*(a+b)))
}

// What air takes of each band at its BAND_MIDDLES, nepers a meter, and its speed of sound, m/s, as the
// mixer takes them (listener_air_set); false, with AIR_ABSORPTION and AIR_SPEED, for an air that is not
// valid.
air_bands :: proc "contextless" (air:Air) -> (absorption:[BANDS]f32,speed:f32,ok:bool) {
    if !air_valid(air) {return AIR_ABSORPTION,AIR_SPEED,false}
    for f,i in BAND_MIDDLES {absorption[i]=f32(air_absorption_at(air,f64(f)))}
    return absorption,f32(air_sound_speed(air)),true
}
