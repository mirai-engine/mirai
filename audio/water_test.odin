package mirai_audio

import "core:math"
import "core:testing"

@(private="file")
DB_A_NEPER :: 8.685889638065035 // 20 / ln 10

// Francois and Garrison 1982, part II, table IV: seawater at depth 0 and pH 8, dB/km, read from its page
// (three digits). Above the table's last digit the equations hold it within 0.4 %.
@(test)
water_absorbs_as_francois_and_garrison_tabulate :: proc(t:^testing.T) {
    Row :: struct {celsius,salinity,khz,db_per_km:f64}
    for r in ([?]Row{
        {0,35,2,0.122},{0,35,10,1.29},{0,35,100,23.4},{0,35,1000,515},
        {10,35,1,0.060},{10,35,10,0.963},{10,35,20,3.35},
        {20,35,0.4,0.011},{20,35,4,0.232},{20,35,16,1.63},{20,35,100,38.1},{20,35,1000,316},
        {30,30,6,0.304},{30,30,40,5.53},
    }) {
        db:=water_absorption_at({r.celsius,r.salinity,8,0},r.khz*1000)*DB_A_NEPER*1000
        testing.expectf(t,abs(db/r.db_per_km-1)<5e-3 || abs(db-r.db_per_km)<6e-4,"%v C, %v per mille, %v kHz: %v dB/km, table IV %v",r.celsius,r.salinity,r.khz,db,r.db_per_km)
    }
}

// Pure water: 25e-15 Np m^-1 Hz^-2 at 20 C, the value of the measurements Kurtze and Tamm gathered that part
// I fits; its pH does nothing, its two fits meet at 20 C, it absorbs less as it warms (Pinkerton), and past
// 60 C it holds the value there.
@(test)
fresh_water_absorbs_as_pure_water :: proc(t:^testing.T) {
    per_hz2:=water_absorption_at(WATER_FRESH,1000)/1e6
    testing.expectf(t,abs(per_hz2/25e-15-1)<0.02,"%v Np m^-1 Hz^-2 at 20 C, part I 25e-15",per_hz2)
    testing.expect_value(t,water_absorption_at({20,0,4,0},1000),water_absorption_at(WATER_FRESH,1000))
    below,above:=water_absorption_at({19.999,0,8,0},1000),water_absorption_at({20.001,0,8,0},1000)
    testing.expectf(t,abs(above/below-1)<1e-3,"%v below 20 C, %v above",below,above)
    testing.expect(t,water_absorption_at({40,0,8,0},1000)<water_absorption_at({10,0,8,0},1000),"warmer water absorbs less")
    testing.expect_value(t,water_absorption_at({90,0,8,0},1000),water_absorption_at({60,0,8,0},1000))
    // About three times the viscous absorption 2 mu w^2 / (3 rho c^3) of water at 20 C (Herzfeld and
    // Litovitz, sec. 72: alpha / alpha_class near 3).
    w:=2*math.PI*1000.0
    viscous:=2*1.0016e-3*w*w/(3*998.21*1482.35*1482.35*1482.35)
    ratio:=water_absorption_at(WATER_FRESH,1000)/viscous
    testing.expectf(t,ratio>2.5 && ratio<3.5,"%v times the viscous absorption",ratio)
}

// WATER_ABSORPTION is that of WATER_FRESH; a water the equations do not take is refused and absorbs nothing.
@(test)
fresh_water_is_what_water_absorption_holds :: proc(t:^testing.T) {
    bands,ok:=water_bands(WATER_FRESH)
    testing.expect(t,ok)
    held:=WATER_ABSORPTION
    for a,i in bands {testing.expectf(t,abs(a/held[i]-1)<1e-5,"band %d: %v, WATER_ABSORPTION %v",i,a,held[i])}
    testing.expect(t,bands[0]<bands[1] && bands[1]<bands[2])
    for hostile in ([]Water{{-5,0,8,0},{20,60,8,0},{20,35,8,-1},{math.nan_f64(),0,8,0},{20,35,math.inf_f64(1),0}}) {
        testing.expectf(t,water_absorption_at(hostile,1000)==0,"%v absorbs nothing",hostile)
        _,valid:=water_bands(hostile)
        testing.expectf(t,!valid,"%v refused",hostile)
    }
    testing.expect_value(t,water_absorption_at(WATER_FRESH,0),0)
}

// Ainslie & McColm 1998 (JASA 103:1671, eqs. 1-3) simplified Francois and Garrison, and found their formula
// within 10 % of it from 100 Hz to 1 MHz over -6 to 35 C, a pH of 7.7 to 8.3, 5 to 50 per mille and 0 to 7 km,
// each about T 10 C, 35 per mille, pH 8 and the surface, and in the four oceans of their table I. An independent
// check of ours: it holds within that 10 % (from -2 C, where ours begins).
@(test)
water_absorbs_within_ten_percent_of_ainslie_and_mccolm :: proc(t:^testing.T) {
    ainslie :: proc(w:Water,frequency:f64) -> f64 {
        T,S,z,f:=w.celsius,w.salinity,w.depth/1000,frequency/1000
        f1:=0.78*math.sqrt(S/35)*math.exp(T/26)
        f2:=42*math.exp(T/17)
        db:=0.106*f1*f*f/(f*f+f1*f1)*math.exp((w.ph-8)/0.56)+
            0.52*(1+T/43)*(S/35)*f2*f*f/(f*f+f2*f2)*math.exp(-z/6)+
            0.00049*f*f*math.exp(-(T/27+z/17))
        return db/1000/8.685889638065035
    }
    waters:[dynamic]Water
    defer delete(waters)
    for T:=-2.0;T<=35;T+=1 {append(&waters,Water{T,35,8,0})}
    for ph:=7.7;ph<=8.3001;ph+=0.1 {append(&waters,Water{10,35,ph,0})}
    for S:=5.0;S<=50;S+=5 {append(&waters,Water{10,S,8,0})}
    for z:=0.0;z<=7000;z+=500 {append(&waters,Water{10,35,8,z})}
    // Their table I: the Pacific, the Red Sea, the Arctic and the Baltic.
    append(&waters,Water{4,34,7.7,1000},Water{22,40,8.2,200},Water{-1.5,30,8.2,0},Water{4,8,7.9,0})
    for w in waters {
        for f:=100.0;f<=1e6;f*=1.25 {
            ours,theirs:=water_absorption_at(w,f),ainslie(w,f)
            testing.expectf(t,abs(ours/theirs-1)<0.10,"%v at %v Hz: ours %v Np/m, theirs %v",w,f,ours,theirs)
        }
    }
}
