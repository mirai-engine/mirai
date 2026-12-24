package fluid_media

import "core:math"
import mixer "mirai:audio"
import mm "mirai:std/math"

// The properties of a Fluid_Medium at a temperature T (K) and a pressure p
// (Pa). Each model is the form of its paper (Fluid_Medium's column
// descriptions); its coefficients come from the row. Those the world reads (density, viscosity, surface tension,
// sound speed) are evaluated in f64 with the _det functions of std/math (sqrt is IEEE-exact everywhere) and rounded
// once to f32, so every machine computes the same bits; sound absorption and thermal emission, which only audio
// and drawing read, use the platform's exp and pow.

GAS_CONSTANT :: 8.314462618 // J/(mol K), CODATA 2018 (exact since the 2019 SI)

// The density (kg/m3) of the medium at T and p. A fit (Linear, Polynomial) is taken at the edge of the range of the
// medium past it: extrapolated, a line or a polynomial soon gives nonsense (aluminium's line goes negative near
// 8600 K) and density enters the world. The forms of a law (Rackett, the gases) hold on.
medium_density :: proc "contextless" (m:Fluid_Medium,T,p:f64) -> f64 {
    c:=m.density
    fitted:=T
    if m.valid[1]>m.valid[0] {fitted=clamp(T,f64(m.valid[0]),f64(m.valid[1]))}
    switch m.density_model {
    case .Constant:
        return f64(c[0])
    case .Linear:
        return f64(c[0])+f64(c[1])*(fitted-f64(c[2]))
    case .Polynomial:
        return polynomial(c,fitted)
    case .Rackett:
        // DIPPR 105: A / B^(1 + (1 - T/C)^D)
        t:=1-T/f64(c[2])
        if !(t>0) || !(c[1]>0) {return 0}
        return f64(c[0])/mm.pow_det_f64(f64(c[1]),1+mm.pow_det_f64(t,f64(c[3])))
    case .Ideal_Gas:
        if !(T>0) {return 0}
        return p*f64(m.molar_mass)/(GAS_CONSTANT*T)
    case .Virial:
        // The Leiden form of Kamerlingh Onnes truncated at the second virial coefficient: Z = 1 + B rho_m,
        // B = c0 + c1/T + c2/T^2 (m3/mol), so B rho_m^2 + rho_m - p/(RT) = 0, solved by
        // its rationalized root (no cancellation as B goes to 0).
        if !(T>0) {return 0}
        B:=f64(c[0])+f64(c[1])/T+f64(c[2])/(T*T)
        q:=1+4*B*p/(GAS_CONSTANT*T)
        if !(q>=0) {return 0}
        return f64(m.molar_mass)*(2*p/(GAS_CONSTANT*T))/(1+math.sqrt(q))
    }
    return 0
}

// The dynamic viscosity (Pa s) of the medium at T.
medium_viscosity :: proc "contextless" (m:Fluid_Medium,T:f64) -> f64 {
    c:=m.viscosity
    if !(T>0) && m.viscosity_model!=.Constant {return 0}
    switch m.viscosity_model {
    case .Constant:
        return f64(c[0])
    case .Exponential:
        // DIPPR 101: exp(A + B/T + C ln T + D T^E)
        e:=f64(c[0])+f64(c[1])/T+f64(c[2])*mm.ln_det_f64(T)
        if c[3]!=0 {e+=f64(c[3])*mm.pow_det_f64(T,f64(c[4]))}
        return mm.exp_det_f64(e)
    case .Vogel:
        d:=T-f64(c[2])
        if !(d>0) {return 0}
        return mm.exp_det_f64(f64(c[0])+f64(c[1])/d)
    case .Sutherland:
        // mu_ref (T/T_ref)^1.5 (T_ref + S)/(T + S)
        r:=T/f64(c[1])
        return f64(c[0])*r*math.sqrt(r)*(f64(c[1])+f64(c[2]))/(T+f64(c[2]))
    }
    return 0
}

// The surface tension (N/m) of the medium at T; 0 for a gas or past its critical point.
medium_surface_tension :: proc "contextless" (m:Fluid_Medium,T:f64) -> f64 {
    c:=m.surface_tension
    switch m.surface_tension_model {
    case .None:
        return 0
    case .Constant:
        return f64(c[0])
    case .Critical_Power:
        // c0 t^c1 (1 + c2 t), t = 1 - T/Tc (IAPWS R1-76(2014) for water)
        t:=1-T/f64(m.critical_temperature)
        if !(t>0) {return 0}
        return max(f64(c[0])*mm.pow_det_f64(t,f64(c[1]))*(1+f64(c[2])*t),0)
    case .Linear:
        return max(f64(c[0])+f64(c[1])*(T-f64(c[2])),0)
    }
    return 0
}

// The speed of sound (m/s) in the medium at T.
medium_sound_speed :: proc "contextless" (m:Fluid_Medium,T:f64) -> f64 {
    c:=m.sound
    switch m.sound_model {
    case .Constant:
        return f64(c[0])
    case .Polynomial:
        return polynomial(c,T)
    case .Ideal_Gas:
        // Laplace's: sqrt(gamma R T / M)
        if !(T>0) || !(m.molar_mass>0) {return 0}
        return math.sqrt(f64(c[0])*GAS_CONSTANT*T/f64(m.molar_mass))
    }
    return 0
}

// What the medium at T and p, and a relative humidity (percent) for a gas, takes of a sound of frequency Hz, nepers
// a meter of its pressure amplitude (attenuation_model); 0 without a density or a speed of sound.
// - Classical: Stokes's (1845) viscous and Kirchhoff's (1868) thermal absorption, w^2/(2 rho c^3) (4/3 mu +
//   (gamma - 1) kappa/cp), Herzfeld & Litovitz 1959 eq. 7-17 (p. 44), times what was measured over it.
// - Relaxing: the same for a gas, plus Kneser's relaxation of its vibrational heat capacity: with
//   Cv(w) = C_inf + C'/(1 + i w tau), gamma(w) = 1 + R/Cv(w) and the wave number k = w/c sqrt(gamma_0 /
//   gamma(w)), it takes -Im k, exactly, at every w tau; water vapor shortens tau (medium_relaxation_time). Its
//   classical part is c0 mu w^2/(2 rho c^3), c0 = (4/3 + 1/(Cv Pr)) times what was measured over it.
//   Declared: gamma_0 = 1 + 1/cv takes the row's Cv/R (NIST at 300 K) while the speed of sound takes its fitted
//   gamma (CO2: 3.490 against the 3.60 of its 1.2778), about 10 % apart in the heat capacity that relaxes; and the
//   thermal term keeps the low-frequency gamma - 1 above the relaxation, where it is negligible.
// With relaxing false a Relaxing medium takes its classical part alone.
// - Francois_Garrison and Iso_9613: those of the audio (mixer.water_absorption_at, mixer.air_absorption_at, at the
//   humidity given).
medium_sound_absorption :: proc "contextless" (m:Fluid_Medium,T,p,frequency:f64,humidity:f64=0,relaxing:=true) -> f64 {
    c:=medium_sound_speed(m,T)
    rho:=medium_density(m,T,p)
    if !(c>0) || !(rho>0) || !(frequency>0) || !(T>0) {return 0}
    k:=m.attenuation
    w:=2*math.PI*frequency
    switch m.attenuation_model {
    case .Classical:
        mu:=medium_viscosity(m,T)
        return f64(k[0])*w*w/(2*rho*c*c*c)*(4.0/3*mu+f64(k[1])*f64(k[2]))
    case .Relaxing:
        cv:=f64(k[2]) // Cv/R at low frequency
        if !(cv>0) {return 0}
        alpha:=f64(k[0])*w*w/(2*rho*c*c*c)*medium_viscosity(m,T)
        relaxes:=cv-f64(k[3])
        if !relaxing {return alpha}
        if tau:=medium_relaxation_time(m,T,p,humidity);tau>0 && relaxes>0 && k[3]>0 {
            x:=w*tau
            // Cv(w)/R = a + i b; gamma(w) = 1 + 1/(a + i b) = g + i h.
            a:=f64(k[3])+relaxes/(1+x*x)
            b:=-relaxes*x/(1+x*x)
            n:=a*a+b*b
            g,h:=1+a/n,-b/n
            // q = gamma_0 / gamma(w); alpha = w/c |Im sqrt(q)| = w/c |qi| / (2 Re sqrt(q)), which does not
            // cancel as w tau goes to 0.
            gamma0:=1+1/cv
            d:=g*g+h*h
            qr,qi:=gamma0*g/d,-gamma0*h/d
            alpha+=w/c*abs(qi)/(2*math.sqrt((math.sqrt(qr*qr+qi*qi)+qr)/2))
        }
        return alpha
    case .Francois_Garrison:
        return mixer.water_absorption_at({T-273.15,f64(k[0]),f64(k[1]),f64(k[2])},frequency)
    case .Iso_9613:
        return mixer.air_absorption_at({T,humidity,p},frequency)
    }
    return 0
}

// The temperature (K) the rates of a Relaxing medium are given at.
RELAXING_KELVIN :: 293.15

// The time (s) the vibrational heat capacity of a Relaxing medium takes to follow its temperature at T and p, one
// over the rates of the collisions that relax it, each as the pressure (the density: Henderson & Peselnick 1957)
// and as exp(-B (T^(-1/3) - RELAXING_KELVIN^(-1/3))) (Landau-Teller): among its own molecules 1/c4 at 101325 Pa
// (c4 = 0: none), B = c6; with water vapor, at a relative humidity (percent), c7 x + c5 x^2, x its mole fraction
// (mixer.air_vapor, up to 0.06), B = c1 (CO2: Pielemeier, Saxton & Telfair 1940; N2: Zuckerwar & Meredith 1982;
// O2: Henderson, Clark & Lintz 1965). 0 for a medium that does not relax.
medium_relaxation_time :: proc "contextless" (m:Fluid_Medium,T,p:f64,humidity:f64=0) -> f64 {
    k:=m.attenuation
    if m.attenuation_model!=.Relaxing || !(T>0) || !(p>0) {return 0}
    d:=mm.pow_det_f64(T,-1.0/3)-mm.pow_det_f64(RELAXING_KELVIN,-1.0/3)
    rate:=0.0
    if k[4]>0 {rate=mm.exp_det_f64(-f64(k[6])*d)/f64(k[4])}
    if humidity>0 && (k[7]>0 || k[5]>0) {
        x:=mixer.air_vapor(min(humidity,100),T,p)
        rate+=(f64(k[7])*x+f64(k[5])*x*x)*mm.exp_det_f64(-f64(k[1])*d)
    }
    if !(rate>0) {return 0}
    return 101325/(p*rate)
}

// Whether T is inside the range the models of the medium hold for.
medium_holds :: proc "contextless" (m:Fluid_Medium,T:f64) -> bool {
    return T>=f64(m.valid[0]) && T<=f64(m.valid[1])
}

// sum of c[2+i] x^i, x = (T - c[0])/c[1], by Horner.
@(private)
polynomial :: proc "contextless" (c:[8]f32,T:f64) -> f64 {
    if !(c[1]!=0) {return f64(c[2])}
    x:=(T-f64(c[0]))/f64(c[1])
    sum:=f64(c[7])
    for i:=6;i>=2;i-=1 {sum=sum*x+f64(c[i])}
    return sum
}
