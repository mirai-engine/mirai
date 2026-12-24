package fluid_media

import "core:math"
import "core:testing"

// A pit of CO2 filled to 2.4 m under 1.6 m of air: the gas under the surface, the room's air over it, and the
// layer the surface crosses by its share. CO2 bends light more than air (n - 1 of 4.49e-4 against 2.93e-4 at 0 C).
@(test)
a_column_fills_with_its_gas_under_the_air :: proc(t:^testing.T) {
    c:Gas_Column
    gas_column_fill(&c,-2.4,4,0,293.15,0)
    testing.expect_value(t,c.gas[0],1)
    testing.expect_value(t,c.o2[0],0)
    testing.expect_value(t,c.o2[GAS_LAYERS-1],AIR_O2)
    testing.expect_value(t,gas_layer_at(c,-0.01),28) // 2.4 m of 4 is 28.8 of the 48 layers
    for data in Gas_Data {
        co2:=gas_layer_refractivity(&c,0,4.493e-4,101325,data)
        air:=gas_layer_refractivity(&c,GAS_LAYERS-1,4.493e-4,101325,data)
        testing.expectf(t,abs(co2-4.493e-4*273.15/293.15)<1e-7 && air>2.7e-4 && air<2.8e-4,"%v: CO2 %v, air %v",data,co2,air)
    }
}

// A heavy gas stays in its pit: ten minutes later the bottom is still CO2 and the top still air; the surface
// has spread by diffusion over a few layers (sqrt(2 D t) = 14 cm), not overturned.
@(test)
a_heavy_gas_stays_in_its_pit :: proc(t:^testing.T) {
    c:Gas_Column
    gas_column_fill(&c,-2.4,4,0,293.15,0)
    for _ in 0..<600*60 {gas_column_step(&c,0.0440095,1.0/60)}
    testing.expectf(t,c.gas[0]>0.999,"bottom %v",c.gas[0])
    testing.expectf(t,c.gas[GAS_LAYERS-2]<0.001,"top %v",c.gas[GAS_LAYERS-2])
    surface:=gas_layer_at(c,0)
    testing.expectf(t,c.gas[surface-3]>0.9 && c.gas[surface+3]<0.1,"around the surface %v",c.gas[surface-3:surface+4])
}

// A candle burning in the air over the pit takes O2 from its layer and gives CO2, water and heat; its warm smoke
// is lighter than the air over it, so it rises: the layers over the candle warm, those under it do not.
@(test)
a_candles_smoke_rises :: proc(t:^testing.T) {
    c:Gas_Column
    gas_column_fill(&c,-2.4,4,0,293.15,0)
    k:=gas_layer_at(c,0.5)
    for _ in 0..<60*60 {
        gas_candle_burn(&c,k,0.1,101325,CANDLE_BURN/3.6e6,1.0/60)
        gas_column_step(&c,0.0440095,1.0/60)
    }
    testing.expectf(t,c.o2[k]<AIR_O2 && c.co2[k]>AIR_CO2 && c.h2o[k]>0,"its layer: O2 %v, CO2 %v, water %v",c.o2[k],c.co2[k],c.h2o[k])
    testing.expectf(t,c.kelvin[k+3]>293.2,"over it %v K",c.kelvin[k+3])
    testing.expectf(t,abs(c.kelvin[k-3]-293.15)<0.05,"under it %v K",c.kelvin[k-3])
    testing.expectf(t,c.gas[0]>0.999,"the pit's CO2 stays %v",c.gas[0])
}

// The flame: full in air, half bright halfway down to 16.7 % of O2 (Que et al. 2020), out under it and lit again
// only back in 20 %; the simple form is lit or out at 16.7 %; off is out.
@(test)
a_flame_dims_and_dies_as_the_oxygen_falls :: proc(t:^testing.T) {
    lit:=candle_flame({},AIR_O2,.Full)
    testing.expect_value(t,lit.flame,1)
    half:=candle_flame(lit,0.5*(AIR_O2+CANDLE_OUT),.Full)
    testing.expectf(t,abs(half.flame-0.5)<1e-5,"%v",half.flame)
    out:=candle_flame(half,0.16,.Full)
    testing.expect(t,out.out && out.flame==0)
    testing.expect(t,candle_flame(out,0.19,.Full).out)
    testing.expect(t,!candle_flame(out,0.205,.Full).out)
    testing.expect_value(t,candle_flame({},0.18,.Simple).flame,1)
    testing.expect_value(t,candle_flame({},0.16,.Simple).flame,0)
    testing.expect_value(t,candle_flame({},AIR_O2,.Off).flame,0)
    testing.expect(t,candle_flame({},f32(0h7fc00000),.Full).out)
}

// Seen across the surface of a CO2 pit, the schlieren darkens: n falls by 1.45e-4 upward across it, which a ray
// 3 degrees off the horizontal crosses over 1.45e-4 / sin 3 deg of bend, 0.56 of the image by f2 / a = 200; a
// still room shows nothing.
@(test)
a_schlieren_shows_the_surface_of_a_pit :: proc(t:^testing.T) {
    c:Gas_Column
    gas_column_fill(&c,-2.4,4,0,293.15,0)
    drop:=gas_layer_refractivity(&c,GAS_LAYERS-1,4.493e-4,101325,.Simple)-gas_layer_refractivity(&c,0,4.493e-4,101325,.Simple)
    testing.expectf(t,abs(drop+1.45e-4)<0.03e-4,"n - 1 across the surface %v",drop)
    across:=f32(0.0523359562) // sin 3 degrees
    shade:=schlieren_contrast(schlieren_bend(drop/0.1,0.1/across,0),5e-3)
    testing.expectf(t,abs(shade-(1+200*drop/across))<1e-3 && shade<0.5,"%v",shade)
    testing.expect_value(t,schlieren_contrast(0),1)
    testing.expect_value(t,schlieren_contrast(-1),0)
    testing.expect_value(t,schlieren_contrast(-1e-3),0) // f2 / a = 2000 at the default 0.5 mm
}

// Ciddor 1996: standard dry air (15 C, 101325 Pa, 450 ppm of CO2) has n - 1 of 2.771e-4 at 589.3 nm, 2.924e-4 at
// 0 C (the CRC's 2.926e-4); saturated air at 20 C (2.34 kPa of vapour) bends light less than dry, its vapour
// refracting less than the air it displaces; 1 % of CO2 from a candle adds 1.5e-6.
@(test)
moist_air_refracts_as_ciddor_says :: proc(t:^testing.T) {
    standard:=ciddor_moist_air(101325,288.15,0,450)
    testing.expectf(t,abs(standard-2.7715e-4)<2e-8,"standard air %v",standard)
    stp:=ciddor_moist_air(101325,273.15,0,450)
    testing.expectf(t,abs(stp-2.924e-4)<1e-7,"at 0 C %v",stp)
    humid:=ciddor_moist_air(101325,293.15,2339/101325.0,450)
    dry:=ciddor_moist_air(101325,293.15,0,450)
    testing.expectf(t,humid<dry && dry-humid<2e-6,"dry %v, saturated %v",dry,humid)
    smoky:=ciddor_moist_air(101325,293.15,0,10450)
    testing.expectf(t,abs(smoky-dry-1.45e-6)<0.1e-6,"1 %% of CO2 adds %v",smoky-dry)
}

// Marrero & Mason 1972 table 13 at 20 C and one atmosphere: CO2 into air 0.160 cm2/s, SF6 0.094, water vapour 0.242,
// O2 (into N2) 0.202; twice as hot, CO2 diffuses 3.6 times as fast (2^1.59 e^(102.1/586.3)); at half the pressure
// twice.
@(test)
gases_diffuse_as_marrero_and_mason_say :: proc(t:^testing.T) {
    cases:=[?]struct{pair:Gas_Pair,cm2:f32}{{.CO2,0.1595},{.SF6,0.0936},{.H2O,0.2419},{.O2,0.2025}}
    for c in cases {
        D:=marrero_diffusivity(c.pair,293.15,101325)*1e4
        testing.expectf(t,abs(D-c.cm2)<0.001,"%v: %v cm2/s",c.pair,D)
    }
    hot:=marrero_diffusivity(.CO2,586.3,101325)/marrero_diffusivity(.CO2,293.15,101325)
    testing.expectf(t,abs(hot-3.583)<0.01,"twice as hot: %v",hot)
    testing.expect(t,abs(marrero_diffusivity(.CO2,293.15,50662.5)/marrero_diffusivity(.CO2,293.15,101325)-2)<1e-4)
    // The two correlations of water vapour meet at 450 K.
    testing.expect(t,abs(marrero_diffusivity(.H2O,449.99,101325)/marrero_diffusivity(.H2O,450.01,101325)-1)<1e-3)
}

// A candle of 6.75 g/h gives 72 W (Huggett's 13.1 kJ a gram of O2); its plume (Morton, Taylor & Turner) widens as
// 6/5 alpha of its height, 11 cm at a metre, and its deficiency falls as the -5/3 power of the height: 0.14 at 30
// cm over the flame (42 K warmer), held to 0.5 under 14 cm.
@(test)
a_candles_plume_rises_as_morton_taylor_and_turner_say :: proc(t:^testing.T) {
    heat:=candle_heat(CANDLE_BURN,1)
    testing.expectf(t,abs(heat-71.9)<0.5,"%v W",heat)
    testing.expect_value(t,candle_heat(CANDLE_BURN,0),0)
    F:=plume_flux(heat,101325)
    at:=plume_deficit(F,0.3,0)
    testing.expectf(t,abs(at-0.145)<0.01,"at 30 cm %v",at)
    testing.expectf(t,abs(plume_deficit(F,0.6,0)/at-math.pow(f32(2),-5.0/3))<1e-3,"-5/3 power")
    testing.expect_value(t,plume_deficit(F,0.05,0),PLUME_DEFICIT_MOST)
    b:=6.0/5.0*PLUME_ALPHA*1
    testing.expectf(t,abs(plume_deficit(F,1,b)/plume_deficit(F,1,0)-math.exp(f32(-1)))<1e-4,"its width at a metre")
    testing.expect_value(t,plume_deficit(F,0,0),0)
}

// The Papers form diffuses CO2 out of the pit's surface as the declared one at 20 C (0.160 against 0.16 cm2/s), and
// SF6, at 59 % of CO2's diffusivity, less far: after ten minutes the layer over the surface holds 15 % less of it.
@(test)
the_papers_form_diffuses_each_gas_at_its_own_rate :: proc(t:^testing.T) {
    spread :: proc(pair:Gas_Pair,data:Gas_Data) -> f32 {
        c:Gas_Column
        gas_column_fill(&c,-2.4,4,0,293.15,0)
        for _ in 0..<600*60 {gas_column_step(&c,0.146,1.0/60,pair,101325,data)}
        k:=gas_layer_at(c,0)
        return c.gas[k+1] // what has crossed into the first layer over the surface
    }
    simple,co2,sf6:=spread(.CO2,.Simple),spread(.CO2,.Papers),spread(.SF6,.Papers)
    testing.expectf(t,abs(co2/simple-1)<0.01 && sf6<0.9*co2 && sf6>0.75*co2,"declared %v, CO2 %v, SF6 %v",simple,co2,sf6)
}
