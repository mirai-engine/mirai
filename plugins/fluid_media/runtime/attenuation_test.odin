package fluid_media

import "core:math"
import "core:math/cmplx"
import "core:testing"
import mixer "mirai:audio"

@(private="file")
medium_named :: proc(name:string) -> Fluid_Medium {
    for m in TEST_MEDIA {if m.name==name {return m.medium}}
    return {}
}

// Water takes what fresh water takes by Francois and Garrison, the air what ISO 9613-1 says of dry air, and each
// substance has it in its properties at the middles of the mixer's bands. Storey's 12 % vol alcohol absorbs what he
// measured (Storey 1952, fig. 1, 23.8e-17 s2/cm at 3.97 mol %, measured in pixels), checked as a ratio to fresh
// water at 25 C against his 23.8 / 21.5 = 1.107 (his own water), within 6 %. A wine's extract adds to it the
// classical share of the viscosity it adds (Danner et al. 2019 over Khattab's 1.3558 mPa s at 20 C): his
// calculated viscous 9.1 grown by as much. A check of the ratio against Francois and Garrison's pure water,
// independent of the viscosities it was read with.
@(test)
water_and_air_take_sound_as_the_audio_does :: proc(t:^testing.T) {
    water_medium,wine:=medium_named("water"),medium_named("ethanol_water_12_vol")
    extract:=medium_viscosity(wine,293.15)/1.3558e-3
    for f in mixer.BAND_MIDDLES {
        got:=medium_sound_absorption(water_medium,293.15,101325,f64(f))
        want:=mixer.water_absorption_at({293.15-273.15,0,8,0},f64(f))
        testing.expectf(t,abs(got/want-1)<1e-9,"water at %v Hz: %v Np/m, Francois and Garrison %v",f,got,want)
        fresh:=mixer.water_absorption_at({25,0,8,0},f64(f))
        ratio:=medium_sound_absorption(wine,298.15,101325,f64(f))/fresh
        storey:=(23.8+9.1*(extract-1))/21.5
        testing.expectf(t,abs(ratio/storey-1)<0.06,"wine at %v Hz: %v of water's, Storey %v",f,ratio,storey)
    }
    water:=substance_properties(medium_named("water"),293.15,101325)
    held:=mixer.WATER_ABSORPTION
    for a,i in water.sound_absorption {testing.expectf(t,abs(a/held[i]-1)<1e-5,"band %d: %v, WATER_ABSORPTION %v",i,a,held[i])}
    air:=substance_properties(medium_named("air"),293.15,101325)
    for f,i in mixer.BAND_MIDDLES {
        want:=mixer.air_absorption_at({293.15,0,101325},f64(f))
        testing.expectf(t,abs(f64(air.sound_absorption[i])/want-1)<1e-6,"air at %v Hz: %v, ISO 9613-1 %v",f,air.sound_absorption[i],want)
    }
}

// Mercury at 300 K, against Herzfeld and Litovitz 1959: table 72-1 splits its classical absorption into 1.0
// (viscous) and 4.1 (heat conduction), with no temperature given; table 73-1 measured 6.1 at 300 K, all alpha/f^2
// in 1e-17 s^2/cm. Its row holds
// the heat conduction by Nakamura's kappa and JANAF's cp, and 1.2 for what was measured over the classical.
@(test)
mercury_takes_sound_mostly_by_its_heat_conduction :: proc(t:^testing.T) {
    mercury:=medium_named("mercury")
    per :: proc(m:Fluid_Medium) -> f64 {return medium_sound_absorption(m,300,101325,1e5)/1e10*1e15} // 1e-17 s^2/cm
    viscous:=mercury
    viscous.attenuation={1,0,0,0,0,0,0,0}
    classical:=mercury
    classical.attenuation[0]=1
    v,c,measured:=per(viscous),per(classical),per(mercury)
    testing.expectf(t,abs(v/1.0-1)<0.1,"viscous %v, table 72-1 1.0",v)
    testing.expectf(t,abs((c-v)/4.1-1)<0.05,"heat conduction %v, table 72-1 4.1",c-v)
    testing.expectf(t,abs(measured/6.1-1)<0.05,"%v, table 73-1 6.1",measured)
    // Glycerol: 1.78 times its classical, viscous, absorption (H&L p. 457).
    glycerol:=medium_named("glycerol")
    T:=293.15
    w:=2*math.PI*16000.0
    rho,mu,cs:=medium_density(glycerol,T,101325),medium_viscosity(glycerol,T),medium_sound_speed(glycerol,T)
    stokes:=2*mu*w*w/(3*rho*cs*cs*cs)
    testing.expectf(t,abs(medium_sound_absorption(glycerol,T,101325,16000)/(1.78*stokes)-1)<1e-6,"glycerol: %v",medium_sound_absorption(glycerol,T,101325,16000)/stokes)
}

// Lead-bismuth eutectic at 400 K conducts its sound's heat by the NEA LBE Handbook 2015: kappa 9.383 W/(m K)
// (eq. 2.91) and cp 148.19 J/(kg K) (eq. 2.51), with gamma - 1 = T a^2 c^2 / cp from its own density and speed
// of sound; the classical heat-conduction term, w^2 (gamma - 1) kappa / (2 rho c^3 cp), over the viscous one.
@(test)
lead_bismuth_takes_sound_by_its_heat_conduction :: proc(t:^testing.T) {
    lbe:=medium_named("lead_bismuth_eutectic")
    T,p,f:=400.0,101325.0,10000.0
    viscous:=lbe
    viscous.attenuation={1,0,0,0,0,0,0,0}
    rho,c:=medium_density(lbe,T,p),medium_sound_speed(lbe,T)
    a:=-(medium_density(lbe,T+1,p)-rho)/rho // 400 K is the edge of its range
    kappa,cp:=3.284+1.617e-2*T-2.305e-6*T*T,164.8-3.94e-2*T+1.25e-5*T*T-4.56e5/(T*T)
    w:=2*math.PI*f
    heat:=w*w*(T*a*a*c*c/cp)*kappa/(2*rho*c*c*c*cp)
    got:=medium_sound_absorption(lbe,T,p,f)-medium_sound_absorption(viscous,T,p,f)
    testing.expectf(t,abs(got/heat-1)<1e-3,"heat conduction %v, NEA %v",got,heat)
    testing.expectf(t,got>medium_sound_absorption(viscous,T,p,f),"heat %v over viscous %v",got,medium_sound_absorption(viscous,T,p,f))
}

// The relaxation time of CO2 is Angona's 6.61 us at 23 C, and with temperature follows the line of the
// impact-tube and shock-tube measurements of Herzfeld and Litovitz's table 52-1 (refs. 18 and 19), within
// the 30 % those scatter by (4.5 to 12.3 us between 18 and 30 C in the same table). SF6's puts the peak of
// its absorption per wavelength where Beste heard it (Acustica 23:121, table IV, -20 to 20 C, and his refit of
// Haebel's, table V, 11 to 215 C) within 6 %, the most at -20 C, where Beste finds the collisions falling below
// the Landau-Teller line; and is Holmes and Stott's 0.744 us at 20 C (J. Phys. D 1:1331, table 5) within 5 %.
@(test)
gases_relax_in_the_times_measured :: proc(t:^testing.T) {
    co2:=medium_named("carbon_dioxide")
    testing.expectf(t,abs(medium_relaxation_time(co2,296.15,101325)/6.61e-6-1)<1e-6,"%v s",medium_relaxation_time(co2,296.15,101325))
    for r in ([?][2]f64{{20,6.95e-6},{100,3.5e-6},{250,0.9e-6},{760,0.09e-6}}) {
        tau:=medium_relaxation_time(co2,r[0]+273.15,101325)
        testing.expectf(t,abs(tau/r[1]-1)<0.3,"CO2 at %v C: %v s, table 52-1 %v",r[0],tau,r[1])
    }
    testing.expectf(t,abs(medium_relaxation_time(co2,296.15,2*101325)/3.305e-6-1)<1e-6,"twice the pressure, half the time")
    sf6:=medium_named("sulfur_hexafluoride")
    frozen:=sf6
    frozen.attenuation[4]=0
    for r in ([?][2]f64{{-20,5.87e5},{0,6.24e5},{20,6.84e5},{11,6.48e5},{52,7.86e5},{93,9.31e5},{131,10.9e5},{170,12.5e5},{215,14.5e5}}) {
        T:=r[0]+273.15
        c:=medium_sound_speed(sf6,T)
        best,at:=0.0,0.0
        for i in 0..<800 {
            f:=1e5*math.pow(1.004,f64(i))
            if l:=(medium_sound_absorption(sf6,T,101325,f)-medium_sound_absorption(frozen,T,101325,f))*c/f;l>best {best,at=l,f}
        }
        testing.expectf(t,abs(at/r[1]-1)<0.06,"SF6 at %v C: peak at %v Hz, Beste %v",r[0],at,r[1])
    }
    tau20:=medium_relaxation_time(sf6,293.15,101325)
    testing.expectf(t,abs(tau20/0.744e-6-1)<0.05,"SF6 at 20 C: %v s, Holmes and Stott 0.744 us",tau20)
    testing.expect_value(t,medium_relaxation_time(medium_named("argon"),293.15,101325),0)
    testing.expect_value(t,medium_relaxation_time(medium_named("water"),293.15,101325),0)
}

// Kneser's relaxation, written out in reals, is the wave number of complex arithmetic; its largest
// absorption per wavelength and the frequency of it are those of a relaxing modulus, pi (gamma_inf -
// gamma_0) / (2 sqrt(gamma_0 gamma_inf)) at w tau_v = sqrt(gamma_0/gamma_inf), tau_v = tau C_inf/Cv, within
// the 6 % that leaves out at the strength of SF6.
@(test)
a_gas_relaxes_as_kneser_says :: proc(t:^testing.T) {
    for name in ([]string{"carbon_dioxide","sulfur_hexafluoride"}) {
        m:=medium_named(name)
        T,p:=293.15,101325.0
        frozen:=m
        frozen.attenuation[4]=0
        k:=m.attenuation
        cv,cinf:=f64(k[2]),f64(k[3])
        c:=medium_sound_speed(m,T)
        tau:=medium_relaxation_time(m,T,p)
        g0,ginf:=1+1/cv,1+1/cinf
        for f in ([]f64{400,2529.822,16000,40000,1e6}) {
            w:=2*math.PI*f
            heat:=complex(cinf,0)+complex(cv-cinf,0)/complex(1,w*tau)
            wave:=complex(w/c,0)*cmplx.sqrt(complex(g0,0)/(1+1/heat))
            relaxed:=medium_sound_absorption(m,T,p,f)-medium_sound_absorption(frozen,T,p,f)
            testing.expectf(t,abs(relaxed/(-imag(wave))-1)<1e-9,"%s at %v Hz: %v Np/m, complex %v",name,f,relaxed,-imag(wave))
        }
        // The relaxation alone: the classical part grows as f and passes it in the MHz.
        best,at:=0.0,0.0
        for i in 0..<1200 {
            f:=1e3*math.pow(1.01,f64(i))
            if l:=(medium_sound_absorption(m,T,p,f)-medium_sound_absorption(frozen,T,p,f))*c/f;l>best {best,at=l,f}
        }
        peak:=math.PI*(ginf-g0)/(2*math.sqrt(g0*ginf))
        f_peak:=math.sqrt(g0/ginf)*cv/(cinf*2*math.PI*tau)
        testing.expectf(t,abs(best/peak-1)<0.06 && abs(at/f_peak-1)<0.06,"%s: largest alpha lambda %v at %v Hz, a relaxing modulus %v at %v",name,best,at,peak,f_peak)
    }
    // CO2 takes 6 nepers a meter at 16 kHz: its highs die within a meter, its lows (0.005 at 400 Hz) carry.
    co2:=substance_properties(medium_named("carbon_dioxide"),293.15,101325)
    testing.expectf(t,co2.sound_absorption[2]>5 && co2.sound_absorption[0]<0.01,"%v",co2.sound_absorption)
    // Gas_Absorption.Classical: the classical part alone, that of a gas that never relaxes; CO2 then carries its
    // highs as far as the air.
    for name in ([]string{"carbon_dioxide","sulfur_hexafluoride"}) {
        m:=medium_named(name)
        frozen:=m
        frozen.attenuation[4]=0
        for f in ([]f64{400,2529.822,16000}) {
            testing.expect_value(t,medium_sound_absorption(m,293.15,101325,f,0,false),medium_sound_absorption(frozen,293.15,101325,f))
        }
    }
    classical:=substance_properties(medium_named("carbon_dioxide"),293.15,101325,0,false)
    testing.expectf(t,classical.sound_absorption[2]<0.1*co2.sound_absorption[2],"classical %v, relaxing %v",classical.sound_absorption,co2.sound_absorption)
}

// A medium without a density or a speed of sound, or asked at no frequency, takes nothing.
@(test)
attenuation_refuses_what_it_cannot_take :: proc(t:^testing.T) {
    silent:=medium_named("aluminium_silicon_eutectic")
    silent.sound_model=.Constant
    silent.sound={}
    testing.expect_value(t,medium_sound_absorption(silent,1000,101325,1000),0)
    testing.expect_value(t,medium_sound_absorption(medium_named("water"),293.15,101325,0),0)
    testing.expect_value(t,medium_sound_absorption(medium_named("carbon_dioxide"),293.15,0,1000),0)
    testing.expect_value(t,medium_sound_absorption(medium_named("carbon_dioxide"),math.nan_f64(),101325,1000),0)
    testing.expect_value(t,medium_sound_absorption({},293.15,101325,1000),0)
}

// Water vapor speeds CO2's relaxation by Pielemeier, Saxton & Telfair 1940 (fm = 60 + 8e4 h kc/s): at 28 C each
// percent of vapor adds 800 kHz to the peak of its absorption per wavelength, over the dry peak of its row. So 1/tau
// grows by 3.8e8 /s per unit mole fraction of vapor, Herzfeld & Litovitz's slope from Pielemeier (p. 249), within
// 5 %. The row's dry rate is lower than their 2.7e5 /s, so 0.1 % of vapor shortens tau 3.4 times here where
// Pielemeier found it halves (p. 110): declared, and held to 3 to 4. The air takes ISO 9613-1 at
// the substance's humidity; liquids and gases without such a measurement take none of it, and a humidity that is
// not a number is taken as dry.
@(test)
humidity_relaxes_carbon_dioxide_and_dampens_the_air :: proc(t:^testing.T) {
    co2:=medium_named("carbon_dioxide")
    T,p:=301.15,101325.0
    dry:=medium_relaxation_time(co2,T,p)
    v:=f64(co2.attenuation[7])*f64(co2.attenuation[4]) // 1/tau grows v x / tau_dry: the vapor keeps the dry slope
    for humidity in ([]f64{10,30,60}) {
        x:=mixer.air_vapor(humidity,T,p)
        wet:=medium_relaxation_time(co2,T,p,humidity)
        // The peak per wavelength sits where w tau' is fixed, so it moves as 1/tau.
        peak_dry:=8e7/v
        testing.expectf(t,abs(dry/wet*peak_dry-(peak_dry+8e7*x))<1,"at %v %%: tau %v dry %v, x %v",humidity,wet,dry,x)
    }
    slope:=v/dry // 1/s per unit mole fraction of vapor
    testing.expectf(t,abs(slope/3.8e8-1)<0.05,"1/tau grows %v /s per mole fraction, H&L 3.8e8",slope)
    thousandth:=1+v*0.001
    testing.expectf(t,thousandth>3 && thousandth<4,"0.1 %% of vapor: tau / %v",thousandth)
    // The vapor carries the relaxation far over the audio bands, where it takes w^2 tau: a wetter CO2 takes less.
    wet16,dry16:=medium_sound_absorption(co2,293.15,p,16000,50),medium_sound_absorption(co2,293.15,p,16000)
    testing.expectf(t,wet16<dry16/5,"at 16 kHz: %v Np/m at 50 %%, %v dry",wet16,dry16)
    air:=medium_named("air")
    for f in mixer.BAND_MIDDLES {
        want:=mixer.air_absorption_at({293.15,50,p},f64(f))
        testing.expectf(t,abs(medium_sound_absorption(air,293.15,p,f64(f),50)/want-1)<1e-9,"air at 50 %% and %v Hz",f)
    }
    testing.expect(t,medium_sound_absorption(air,293.15,p,16000,50)!=medium_sound_absorption(air,293.15,p,16000))
    for name in ([]string{"water","argon"}) {
        m:=medium_named(name)
        testing.expectf(t,medium_sound_absorption(m,293.15,p,2000,80)==medium_sound_absorption(m,293.15,p,2000),"%s takes humidity",name)
    }
    testing.expect_value(t,medium_relaxation_time(co2,T,p,math.nan_f64()),dry)
    testing.expect_value(t,medium_relaxation_time(co2,T,p,-5),dry)
    props:=substance_properties(co2,293.15,101325,math.nan_f32())
    testing.expect(t,props.sound_absorption==substance_properties(co2,293.15,101325).sound_absorption)
}

// Water vapor relaxes N2's vibration at k30 = 5.406e6 exp(-25.3 T^(-1/3)) per atm, second and unit mole fraction
// (Zuckerwar & Meredith 1982, eq. 11, their resonant tube at 301, 343 and 387 K), exactly; dry, it does not relax.
// Its vibrational heat capacity is so small (0.00175 R) that the peak of its absorption per wavelength sits at
// 1/(2 pi tau) within 1 %: 2 pi f/p = k30 x, Zuckerwar's eqs. 10-11. Its eq. 13 holds the relaxation of N2 in air
// at 0.6025 mol % of vapor (0 C) at 116 Hz, 9 + 6.73e5 x exp(-25.3/T^(1/3)), its table V; here pure N2's at the
// same vapor, over the 78.1 % of N2 in air, within 1 %.
@(test)
humidity_relaxes_nitrogen_as_zuckerwar_measured :: proc(t:^testing.T) {
    n2:=medium_named("nitrogen")
    p:=101325.0
    testing.expect_value(t,medium_relaxation_time(n2,293.15,p),0)
    for T in ([]f64{301,343,387}) {
        x:=mixer.air_vapor(60,T,p)
        k30:=5.406e6*math.exp(-25.3*math.pow(T,-1.0/3))
        tau:=medium_relaxation_time(n2,T,p,60)
        testing.expectf(t,abs(tau*k30*x-1)<1e-5,"at %v K: tau %v, Zuckerwar %v",T,tau,1/(k30*x))
        // At one relative humidity the vapor's pressure is the same at twice the pressure: so is tau (at 301 K;
        // hotter, mixer.air_vapor holds x at its 0.06).
        if T==301 {testing.expectf(t,abs(medium_relaxation_time(n2,T,2*p,60)/tau-1)<1e-2,"twice the pressure")}
        frozen:=n2
        frozen.attenuation[7]=0
        c:=medium_sound_speed(n2,T)
        best,at:=0.0,0.0
        for i in 0..<1500 {
            f:=10*math.pow(1.005,f64(i))
            if l:=(medium_sound_absorption(n2,T,p,f,60)-medium_sound_absorption(frozen,T,p,f,60))*c/f;l>best {best,at=l,f}
        }
        testing.expectf(t,abs(at*2*math.PI*tau-1)<0.01,"at %v K: peak at %v Hz, 1/(2 pi tau) %v",T,at,1/(2*math.PI*tau))
        testing.expectf(t,best>1e-4 && best<1e-3,"at %v K: largest alpha lambda %v",T,best)
    }
    T:=273.15
    x:=0.006025
    humidity:=x/mixer.air_vapor(100,T,p)*100
    air_n2:=9+6.73e5*x*math.exp(-25.3/math.pow(T,1.0/3))-9
    pure:=1/(2*math.PI*medium_relaxation_time(n2,T,p,humidity))
    testing.expectf(t,abs(pure*0.781/air_n2-1)<0.01,"0.6025 %% vapor at 0 C: %v Hz pure, %v in air",pure,air_n2)
}

// O2 relaxes, as Henderson, Clark & Lintz 1965 measured it (table I; Monk 1969 eq. 11), at (f/p)m = 1/(2 pi tau p) =
// 7 + 183 h + 132 h^2 Hz/atm, h the vapor's mole fraction times 1e3: exactly, at every humidity; dry, at 7 Hz/atm.
// Its vibrational heat capacity is small (0.032 R) and the peak of its absorption per wavelength sits at
// 1/(2 pi tau) within 2 %.
@(test)
humidity_relaxes_oxygen_as_monk_gives_it :: proc(t:^testing.T) {
    o2:=medium_named("oxygen")
    T,p:=293.15,101325.0
    testing.expectf(t,abs(medium_relaxation_time(o2,T,p)*2*math.PI*7-1)<1e-5,"dry: %v s",medium_relaxation_time(o2,T,p))
    frozen:=o2
    frozen.attenuation[4],frozen.attenuation[5],frozen.attenuation[7]=0,0,0
    c:=medium_sound_speed(o2,T)
    for humidity in ([]f64{5,20,50,80}) {
        h:=mixer.air_vapor(humidity,T,p)*1e3
        tau:=medium_relaxation_time(o2,T,p,humidity)
        want:=7+183*h+132*h*h
        testing.expectf(t,abs(1/(2*math.PI*tau)/want-1)<1e-5,"at %v %%: %v Hz, Henderson %v",humidity,1/(2*math.PI*tau),want)
        best,at:=0.0,0.0
        for i in 0..<1500 {
            f:=100*math.pow(1.005,f64(i))
            if l:=(medium_sound_absorption(o2,T,p,f,humidity)-medium_sound_absorption(frozen,T,p,f,humidity))*c/f;l>best {best,at=l,f}
        }
        testing.expectf(t,abs(at/want-1)<0.02,"at %v %%: peak at %v Hz, Henderson %v",humidity,at,want)
    }
}

// Water vapor relaxes SF6 as Steinfeld, Burak, Sutton and Nowak 1970 measured it against SF6 itself (table V, p tau
// 11.3 against 122 us torr), by their mixing rule 1/tau = (1 - x)/tau_SF6 + x/tau_H2O: exactly, at every
// temperature (the ratio is held); at 20 C and 50 % the peak of its absorption moves up 11 %.
@(test)
humidity_relaxes_sulfur_hexafluoride_as_steinfeld_measured :: proc(t:^testing.T) {
    sf6:=medium_named("sulfur_hexafluoride")
    p:=101325.0
    for T in ([]f64{253.15,293.15,373.15}) {
        dry:=medium_relaxation_time(sf6,T,p)
        for humidity in ([]f64{20,50,90}) {
            x:=mixer.air_vapor(humidity,T,p)
            want:=1/((1-x)/dry+x/(dry*11.3/122))
            got:=medium_relaxation_time(sf6,T,p,humidity)
            testing.expectf(t,abs(got/want-1)<1e-5,"at %v K, %v %%: %v s, Steinfeld %v",T,humidity,got,want)
        }
    }
    x:=mixer.air_vapor(50,293.15,p)
    testing.expectf(t,abs(medium_relaxation_time(sf6,293.15,p)/medium_relaxation_time(sf6,293.15,p,50)-1.114)<0.005,"x %v",x)
}

// The solder and the Al-Si eutectic conduct their sound's heat too, at their melting points: the solder by the mean
// by atoms of liquid Sn (kappa 30.0 W/(m K), cp 29.7 J/(mol K)) and Pb (15.4, 31.5) of Iida and Guthrie 2015 vol. 2
// (tables 17.11 and 17.6), the Al-Si by Mills 2002's LM13 (64 W/(m K), 1.19 J/(g K), table 1); gamma - 1 from
// each row's own density and speed of sound. The heat term is the classical one, over the viscous.
@(test)
the_solder_and_the_al_si_take_sound_by_their_heat_conduction :: proc(t:^testing.T) {
    x:=(61.9/118.710)/(61.9/118.710+38.1/207.2)
    alsi:=1e-3/(0.88/26.9815385+0.12/28.085) // the row's 12.0 % Si by mass
    cases:=[?]struct{name:string,kappa,cp:f64}{
        {"tin_lead_eutectic",x*30.0+(1-x)*15.4,(x*29.7+(1-x)*31.5)},
        {"aluminium_silicon_eutectic",64,1.19e3*alsi},
    }
    for c in cases {
        m:=medium_named(c.name)
        T,p,f:=f64(m.valid[0]),101325.0,10000.0
        viscous:=m
        viscous.attenuation={1,0,0,0,0,0,0,0}
        rho,sound:=medium_density(m,T,p),medium_sound_speed(m,T)
        a:=-(medium_density(m,T+1,p)-rho)/rho
        cp:=c.cp/f64(m.molar_mass) // J/(kg K)
        w:=2*math.PI*f
        heat:=w*w*(T*a*a*sound*sound/cp)*c.kappa/(2*rho*sound*sound*sound*cp)
        got:=medium_sound_absorption(m,T,p,f)-medium_sound_absorption(viscous,T,p,f)
        testing.expectf(t,abs(got/heat-1)<1e-2,"%s: heat conduction %v, from its kappa and cp %v",c.name,got,heat)
    }
}

// CO2's rotation relaxes in Z_R = 2.5 collisions (Lambert 1977, table 5.3), its collisions 6.91 a ns at 273 K and
// 1 atm (table 1.1) going as 1 / sqrt(T): at 300 K tau_rot = 0.379 ns. Its rotational heat capacity R relaxing so,
// by the medium's own Kneser model, takes 12 % more than the classical part at 1 kHz: the ratio its row carries in
// c0 = ratio (4/3 + 1/(Cv Pr)), Pr 0.7626 (NIST at 300 K).
@(test)
carbon_dioxide_takes_more_than_classical_by_its_rotation :: proc(t:^testing.T) {
    co2:=medium_named("carbon_dioxide")
    T,p,f:=300.0,101325.0,1000.0
    tau:=2.5/(6.91e9*math.sqrt(273.15/T))
    classical,rotating:=co2,co2
    k:=co2.attenuation
    plain:=f32(4.0/3+1/(f64(k[2])*0.762595))
    classical.attenuation={plain,0,k[2],0,0,0,0,0}
    rotating.attenuation={plain,0,k[2],k[2]-1,f32(tau),0,0,0}
    want:=medium_sound_absorption(rotating,T,p,f)/medium_sound_absorption(classical,T,p,f)
    ratio:=f64(k[0]/plain)
    testing.expectf(t,abs(ratio/want-1)<1e-3 && want>1.1 && want<1.15,"its ratio %v, Lambert's rotation %v",ratio,want)
}
