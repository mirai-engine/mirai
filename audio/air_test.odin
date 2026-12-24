package mirai_audio

import "core:math"
import "core:testing"

@(private="file")
DB_PER_NEPER :: 8.685889638065035 // 20 / ln 10

// The worked example of Bass et al. 1995: a 1 kHz tone in air at 20 C, 10 % relative humidity and half an
// atmosphere loses 1.078 dB per 100 m.
@(test)
air_absorbs_as_bass_et_al_work_it_out :: proc(t:^testing.T) {
    alpha:=air_absorption_at({293.15,10,101325.0/2},1000)
    db:=alpha*DB_PER_NEPER*100
    testing.expectf(t,abs(db/1.078-1)<1e-3,"%v dB per 100 m, Bass et al. 1.078",db)
    // A tone of no frequency, or an air out of the models, loses nothing.
    testing.expect_value(t,air_absorption_at(AIR_STANDARD,0),0)
    testing.expect_value(t,air_absorption_at({293.15,50,-1},1000),0)
    // At 5 kPa the humidity would give a vapor of 37 and 47 % of the air: held to 6 %, both take the same.
    thin:=air_absorption_at({293.15,80,5000},1000)
    testing.expectf(t,thin>0 && thin==air_absorption_at({293.15,100,5000},1000),"%v Np/m at 5 kPa",thin)
}

// ISO 9613-1:1993 table 1, dB per km at 101.325 kPa, read from its pages 5 and 9 (three digits). The table
// is computed at the exact midband frequencies 1000 x 10^(k/10) Hz, not at the preferred ones it names.
@(test)
air_absorbs_as_iso_9613_1_tabulates :: proc(t:^testing.T) {
    Row :: struct {celsius,humidity,preferred,db_per_km:f64}
    for r in ([?]Row{
        {20,50,63,0.123},{20,50,400,2.23},{20,50,1000,4.66},{20,50,4000,29.4},{20,50,8000,104},
        {20,70,1000,4.98},{20,70,4000,22.9},{20,70,8000,76.6},{20,10,1000,14.1},{20,10,8000,175},
        {-20,50,1000,9.14},{-20,50,10000,25.8},{25,50,1000,5.68},
    }) {
        exact:=1000*math.pow(10,math.round(10*math.log10(r.preferred/1000))/10)
        db:=air_absorption_at({r.celsius+273.15,r.humidity,101325},exact)*DB_PER_NEPER*1000
        testing.expectf(t,abs(db/r.db_per_km-1)<3e-3,"%v C, %v %%, %v Hz: %v dB/km, ISO %v",r.celsius,r.humidity,r.preferred,db,r.db_per_km)
    }
}

// Cramer's own figures: 331.46 m/s in dry air at 0 C and 101.325 kPa, 340.44 at 15 C; his eq. 15 is within
// 60 ppm (0.02 m/s) of the full calculation. Humid air is lighter, so faster (his fig. 1), and past his
// range the speed goes as the square root of the temperature, as an ideal gas's.
@(test)
air_carries_sound_as_cramer_computes :: proc(t:^testing.T) {
    c0:=air_sound_speed({273.15,0,101325})
    testing.expectf(t,abs(c0-331.46)<0.02,"%v m/s at 0 C, Cramer 331.46",c0)
    c15:=air_sound_speed({288.15,0,101325})
    testing.expectf(t,abs(c15-340.44)<0.02,"%v m/s at 15 C, Cramer 340.44",c15)
    testing.expect(t,air_sound_speed({293.15,100,101325})>air_sound_speed({293.15,0,101325}),"humid air is faster")
    edge:=air_sound_speed({303.15,50,101325})
    hot:=air_sound_speed({313.15,50,101325})
    testing.expectf(t,abs(hot-edge*math.sqrt(313.15/303.15))<1e-9,"%v m/s at 40 C from %v at 30 C",hot,edge)
    testing.expect_value(t,air_sound_speed({math.nan_f64(),50,101325}),0)
    testing.expect_value(t,air_sound_speed(AIR_STANDARD,-1),0)
}

// AIR_ABSORPTION and AIR_SPEED are those of AIR_STANDARD; an air the models do not take gives them back,
// refused.
@(test)
the_standard_air_is_what_the_mixer_hears_through :: proc(t:^testing.T) {
    absorption,speed,ok:=air_bands(AIR_STANDARD)
    testing.expect(t,ok)
    standard:=AIR_ABSORPTION
    for a,i in absorption {testing.expectf(t,abs(a/standard[i]-1)<1e-5,"band %d: %v, AIR_ABSORPTION %v",i,a,standard[i])}
    testing.expectf(t,abs(speed/AIR_SPEED-1)<1e-6,"%v m/s, AIR_SPEED %v",speed,AIR_SPEED)
    // Higher bands lose more: the absorption grows about as the square of the frequency.
    testing.expect(t,absorption[0]<absorption[1] && absorption[1]<absorption[2])
    for hostile in ([]Air{{-1,50,101325},{293.15,150,101325},{293.15,50,0},{math.inf_f64(1),50,101325},{293.15,math.nan_f64(),101325}}) {
        a,s,valid:=air_bands(hostile)
        testing.expectf(t,!valid && a==AIR_ABSORPTION && s==AIR_SPEED,"%v refused",hostile)
    }
}

// Air at 20 C and 50 % is 1.2 kg/m3: with its speed, a characteristic impedance within 1 % of Kuttruff's 414
// kg/(m2 s) "at normal conditions" (eq. 1.10). Dry air at 0 C and an atmosphere is heavier, and moist air lighter.
@(test)
air_weighs_what_its_impedance_needs :: proc(t:^testing.T) {
    rho:=air_density(AIR_STANDARD)
    z:=rho*air_sound_speed(AIR_STANDARD)
    testing.expectf(t,abs(z/414-1)<0.01 && abs(z/412.4-1)<1e-3,"rho c %v kg/(m2 s), Kuttruff 414 at normal conditions, this air 412.4 (rho %v)",z,rho)
    dry:=air_density({273.15,0,101325})
    testing.expectf(t,dry>rho && abs(dry/1.2923-1)<1e-3,"dry air at 0 C %v kg/m3",dry)
    testing.expect(t,air_density({293.15,100,101325})<air_density({293.15,0,101325}))
    testing.expect_value(t,air_density({293.15,50,-1}),0)
}

// Between air (414) and fresh water at 20 C (998.2 kg/m3 x 1482 m/s) a sound keeps 0.11 % of its energy, -29.5
// dB, whichever way it goes (Kuttruff eq. 2.8 with the impedance of the water as the wall's); none is lost
// between two of the same, and a medium of no impedance is taken as the same.
@(test)
a_boundary_lets_through_as_its_impedances_say :: proc(t:^testing.T) {
    water:=f32(998.2*1482)
    into:=boundary_transmission(414,water)
    db:=10*math.log10(f64(into))
    testing.expectf(t,abs(db+29.5)<0.05,"%v dB into the water",db)
    testing.expect_value(t,boundary_transmission(water,414),into)
    testing.expect_value(t,boundary_transmission(414,414),1)
    testing.expect_value(t,boundary_transmission(0,water),1)
    // Air into SF6 at 20 C (6.1 kg/m3 x 136 m/s): about half a decibel.
    sf6:=10*math.log10(f64(boundary_transmission(414,6.1*136)))
    testing.expectf(t,sf6<-0.4 && sf6>-0.7,"%v dB into SF6",sf6)
}
