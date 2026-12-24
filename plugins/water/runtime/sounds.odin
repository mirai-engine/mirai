package water

import "core:math"
import "core:math/linalg"
import "mirai:core"
import "mirai:std/base"
import audio "mirai:engine/audio"
import phys "plugins:physics/runtime"

// What a liquid sounds like: its bubbles. Water by itself makes hardly any sound; what is heard when a body
// falls in or moves under it are the bubbles it traps, each ringing as a damped sine at the resonance of
// Minnaert 1933 (van den Doel 2005, ACM TAP 2:534, sec. 2-3). The sounds of single bubbles are assets that
// plugins/water/sounds/bubbles.py writes from those equations, one radius each, for water at 20 C and one
// atmosphere; a .sound_set of them (Random, weighted by van den Doel's population) is what Water_Settings
// names. A bubble rings at
//     f = 1/(2 pi r) sqrt(3 k p / rho)   (Minnaert eq. 3)
// so in another liquid, or deeper, the same bubble rings sqrt(p/p0 * rho0/rho) times as high: bubble_pitch.
// Mercury takes a bubble down by 0.27; a gas has no bubbles and none of this. Presentation alone: the sounds
// are one-shot requests (audio.play) and nothing of them enters the simulation.
//
// A sound played at another pitch keeps its damping constant (1/Q), which is what a liquid changes besides the
// pitch. Its damping constant at resonance is Devin 1959's (JASA 31:1654, eq. 84), thermal (eq. 54), radiation (eq.
// 78) and viscous (eq. 83): bubble_damping. A bubble of BUBBLE_Q_RADIUS of air at room temperature has a Q of 25 in
// water (van den Doel's bank: 29), 20 in mercury, 23 in solder and 30 in the Al-Si eutectic; in glycerol its
// viscosity takes it to 3.6. With the air at the melt's own temperature (Water_Settings.bubble_gas Liquid) its
// thermal damping grows with the hot air's diffusivity: a Q of 17 in solder at 473 K, 16 in Al-Si at 900 K, 11 in
// iron at 1811 K. bubbles.py writes three banks: water's, the hot ones dying BUBBLES_HOT_DAMPING times as fast, and
// the viscous ones (glycerol at 20 C, BUBBLES_VISCOUS_DAMPING times as fast at 1 mm); a liquid rings the one nearest
// in damping geometrically (bubble_sound), of those Water_Settings names, and takes it down as fast as its own
// bubbles die (bubble_fall; Water_Settings.bubble_ring). Declared: what is left between the bank and the liquid, a
// factor under 2, is that of the bubble of BUBBLE_Q_RADIUS for every radius; the pitch leaves out Devin's polytropic
// and surface tension corrections (eqs. 61, 66: about 1 % at 1 mm in water, 2 % at 0.4 mm in mercury).
//
// A body that splashes (splash_of) rings SPLASH_RING_MOST bubbles at most, one a tick, as loud as fast as it
// fell in (the amplitude of a bubble goes as the speed of the water that closes it, van den Doel eq. 4); one
// that moves under the surface (bubbles_of) rings one bubble of the bubbling set each time it leaves bubbles.
// The liquid a volume of fluid throws and that lands back in it rings bubbles of the splash set too: one a tick in
// each vessel where LANDING_BUBBLE of it lands at least, as loud as fast as it landed, as a splash rings one a tick.
// That is declared, not measured: how many bubbles a drop traps depends on its size and speed, which the grid does
// not resolve. The air a stream poured into a vessel takes in (phys.fluid_landings: steadily past the onset of
// McKeogh & Ervine 1981, by Bin 1993 eq. 37, or in the cavity of a disturbance, Zhu, Oguz & Prosperetti 2000) rings
// one a tick whenever there is any: a plunging jet takes it in as bubbles of a millimetre or two (Bin sec. 6.1),
// thousands a second at a decilitre a second, more than a tick rings.

SPLASH_LOUD :: f32(6)       // m/s down through the surface at which a splash rings at full volume
SPLASH_RING_MOST :: 6       // bubbles one splash rings
SPLASH_RING_DROPS :: 16     // drops of a splash for each bubble it rings
SPLASH_BUBBLE_DEPTH :: f32(0.02) // m under the surface the bubbles of a splash ring
BUBBLING_LOUD :: f32(3)     // m/s of a body under the surface at which its bubbles ring at full volume
BUBBLE_PRESSURE :: f32(101325)   // Pa at which the sounds of the bubbles were written
BUBBLE_DENSITY :: f32(998.2)     // kg/m3 of the water they were written in (WATER_SOUND)
STANDARD_GRAVITY :: f32(9.80665)  // m/s2, by definition (3rd CGPM, 1901): the depth's pressure, whatever the world's gravity
LIQUID_SOUNDS_MOST :: 64    // bubbles one tick rings; more are not heard
LANDING_BUBBLE :: f32(1e-6) // m3 of liquid landing in a tick under which it rings nothing: a drop of 12 mm across
// m: the radius of the splash bank's bubble that stands for the Hinze radius of a pour's bubbles (phys.Fluid_Landing.
// radius): the bank rings shifted by POUR_BANK_HINZE / radius, as the radii of Deane & Stokes's two slopes scale with
// it. Declared: the bank keeps van den Doel's population (a^-1, 0.4 to 8 mm) in place of their a^(-3/2) and a^(-10/3).
POUR_BANK_HINZE :: f32(1e-3)
// How much faster than water's banks the bubbles of the hot and the viscous banks die, at BUBBLE_Q_RADIUS: the
// hot ones by bubbles.py's HOT factor; the viscous ones van den Doel's d plus pi f Devin's delta_vis of glycerol at
// 20 C (1.419 Pa s, 1263.9 kg/m3), 357.7 + 2526.7 against 357.7 1/s.
BUBBLES_HOT_DAMPING :: f32(2)
BUBBLES_VISCOUS_DAMPING :: f32(8.064)
BUBBLE_Q_RADIUS :: f32(1e-3) // m: the bubble whose damping chooses the bank
BUBBLE_END :: f32(60) // dB down at which a sound of the banks ends (bubbles.py QUIET)

Liquid_Sound_Kind :: enum u8 {Splash,Bubbling}

// A bubble a body rings this tick.
Liquid_Sound :: struct {
    kind:Liquid_Sound_Kind,
    by:core.Entity,
    at:[3]f32,     // where it rings, under the surface
    depth:f32,     // m under the surface
    volume:f32,    // 0 to 1
    pitch:f32,     // times the bank's own, as its bubbles are smaller or larger; 0 as 1
}

Liquid_Sounds :: struct {
    sounds:[LIQUID_SOUNDS_MOST]Liquid_Sound,
    count:int,
}

liquid_sound_add :: proc "contextless" (heard:^Liquid_Sounds,sound:Liquid_Sound) {
    if heard==nil || heard.count>=LIQUID_SOUNDS_MOST {return}
    heard.sounds[heard.count]=sound
    heard.count+=1
}

BUBBLE_GAS_EXPONENT :: f32(1.4029) // adiabatic exponent of the air in a bubble: dry air at STP, Cramer 1993 (JASA 93:2510), p. 3

// Hz at which a bubble of air of radius r (m) rings in a liquid of density (kg/m3) at pressure (Pa): Minnaert
// 1933 eq. 3 (p. 240). In water at one atmosphere f r = 3.29 m/s; his table I (p. 241) measured 3.36.
bubble_frequency :: proc "contextless" (radius,density,pressure:f32) -> f32 {
    if !(radius>0) || !(density>0) || !(pressure>0) {return 0}
    return math.sqrt(3*BUBBLE_GAS_EXPONENT*pressure/density)/(2*math.PI*radius)
}

// How much higher than the bank a bubble rings depth under the surface of a liquid of density, under an air of
// pressure (Pa): sqrt(p/p0 * rho0/rho), p the pressure at depth (Minnaert eq. 3 at the same radius and gas).
// 0 where it has no bubbles: no liquid there.
bubble_pitch :: proc "contextless" (density,depth,pressure:f32) -> f32 {
    if !(density>0) || !(pressure>0) {return 0}
    p:=pressure+density*STANDARD_GRAVITY*max(depth,0)
    return math.sqrt(p/BUBBLE_PRESSURE*BUBBLE_DENSITY/density)
}

// The set a bubble of kind rings from in a liquid whose bubbles die `damping` times as fast as water's
// (bubble_damping_ratio): the bank nearest geometrically of water's (1), the hot (BUBBLES_HOT_DAMPING) and the viscous
// (BUBBLES_VISCOUS_DAMPING), of those settings name, the hot or water's in place of one they do not; none: silent.
// With how many times as fast as water's the bubbles of that bank die.
bubble_sound :: proc "contextless" (settings:Water_Settings,kind:Liquid_Sound_Kind,damping:f32) -> (sound:base.Asset_Id,bank:f32) {
    water,hot,viscous:=settings.splash_sound,settings.hot_splash_sound,settings.viscous_splash_sound
    if kind==.Bubbling {water,hot,viscous=settings.bubbling_sound,settings.hot_bubbling_sound,settings.viscous_bubbling_sound}
    if damping>=math.sqrt(BUBBLES_HOT_DAMPING*BUBBLES_VISCOUS_DAMPING) && viscous!={} {return viscous,BUBBLES_VISCOUS_DAMPING}
    if damping>=math.sqrt(BUBBLES_HOT_DAMPING) && hot!={} {return hot,BUBBLES_HOT_DAMPING}
    return water,1
}

// dB a bubble of a bank falls over the length of its sound besides what the sound does, to die `damping` times as fast
// as water's when the bank dies `bank` times as fast: every sound of a bank ends BUBBLE_END down (bubbles.py QUIET),
// so its decay rate d goes as BUBBLE_END over its length, whatever its radius, and d damping/bank as this more.
bubble_fall :: proc "contextless" (damping,bank:f32) -> f32 {
    if !(damping>0) || !(bank>0) {return 0}
    return BUBBLE_END*(damping/bank-1)
}

// The air in a bubble. Its heat capacity: of the mole fractions of dry air of Cramer 1993 (JASA 93:2510, table I),
// N2 0.78084, O2 0.209476 and Ar 0.00934 (the rest, CO2 and traces, as N2), the rigid rotors 7/2 R and the monatomic
// 5/2 R, with Einstein's vibrations of N2 and O2 at the 3352 and 2239.1 K of ISO 9613-1. Its thermal conductivity:
// eq. 53 of the U.S. Standard Atmosphere 1976 (NASA TM-X-74335, p. 19), 2.64638e-3 T^1.5 / (T + 245.4 10^(-12/T))
// W/(m K), an empirical fit for the atmosphere (to about 1000 K), extrapolated above it (declared).
AIR_MOLAR_MASS :: 0.0289644 // kg/mol, of the same standard
GAS_CONSTANT :: 8.314462618 // J/(mol K), CODATA 2018

@(private)
air_heat_capacity :: proc "contextless" (kelvin:f64) -> f64 {
    einstein :: proc "contextless" (theta,T:f64) -> f64 {
        x:=theta/T
        if x>700 {return 0}
        e:=math.exp(x)
        return x*x*e/((e-1)*(e-1))
    }
    o2,ar:=0.209476,0.00934
    n2:=1-o2-ar
    return GAS_CONSTANT*(n2*(3.5+einstein(3352,kelvin))+o2*(3.5+einstein(2239.1,kelvin))+ar*2.5)
}

@(private)
air_conductivity :: proc "contextless" (kelvin:f64) -> f64 {
    return 2.64638e-3*math.pow(kelvin,1.5)/(kelvin+245.4*math.pow(10,-12/kelvin))
}

// The damping constant (1/Q) at resonance of a bubble of air of radius (m) at temperature (K) in a liquid of density
// (kg/m3), speed of sound (m/s) and viscosity (Pa s), under pressure (Pa): Devin 1959 eq. 84, the sum of
//     thermal, eq. 54:  [(sinh x + sin x)/(cosh x - cos x) - 1/(phi R)] / [x / (3 (gamma - 1)) + (sinh x - sin x)/(cosh x - cos x)]
//         with x = 2 phi R, phi R = R sqrt(omega / 2 D) (p. 1659) and D the diffusivity of the air, k / (rho_gas c_p);
//     radiation, eq. 78: omega R / c;
//     viscous, eq. 83:   8 pi mu f / (3 gamma p), Devin's (alpha/g)^1/2 taken as 1 (1.03 to 1.05 at 1 mm);
// at the Minnaert frequency of the air's gamma. 0 for no bubble.
bubble_damping :: proc "contextless" (radius,density,sound_speed,viscosity,pressure,kelvin:f32) -> f32 {
    if !(radius>0) || !(density>0) || !(pressure>0) || !(kelvin>0) {return 0}
    R,P,T:=f64(radius),f64(pressure),f64(kelvin)
    cp:=air_heat_capacity(T)
    gamma:=cp/(cp-GAS_CONSTANT)
    omega:=math.sqrt(3*gamma*P/f64(density))/R
    diffusivity:=air_conductivity(T)*GAS_CONSTANT*T/(P*cp) // k / (rho c_p), rho = P M / (R T), c_p per kg = cp / M
    pr:=R*math.sqrt(omega/(2*diffusivity))
    x:=2*pr
    plus,minus:=1.0,1.0 // past x = 40 both ratios are 1 to the precision of an f64
    if x<40 {
        d:=math.cosh(x)-math.cos(x)
        plus,minus=(math.sinh(x)+math.sin(x))/d,(math.sinh(x)-math.sin(x))/d
    }
    thermal:=(plus-1/pr)/(x/(3*(gamma-1))+minus)
    radiation:=omega*R/f64(sound_speed) if sound_speed>0 else 0
    viscous:=4*max(f64(viscosity),0)*omega/(3*gamma*P)
    return f32(thermal+radiation+viscous)
}

// How many times as fast as in water at 20 C and one atmosphere a bubble of BUBBLE_Q_RADIUS dies in a liquid of those
// properties under pressure (Pa), its air at the liquid's temperature or the room's as gas says. 1 for a liquid of no
// known density.
bubble_damping_ratio :: proc "contextless" (p:phys.Fluid_Properties,pressure:f32,gas:=Bubble_Gas.Liquid) -> f32 {
    W:=WATER_SOUND
    water:=bubble_damping(BUBBLE_Q_RADIUS,W.density,W.sound_speed,W.viscosity,BUBBLE_PRESSURE,W.temperature)
    kelvin:=p.temperature if gas==.Liquid && p.temperature>0 else W.temperature
    damping:=bubble_damping(BUBBLE_Q_RADIUS,p.density,p.sound_speed,p.viscosity,pressure,kelvin)
    if !(water>0) || !(damping>0) {return 1}
    return damping/water
}

// How loud the bubbles of a splash of a body falling in at `down` m/s ring, and how many, from the drops it throws.
splash_ring :: proc "contextless" (down:f32,drops:u32) -> (volume:f32,count:u8) {
    return clamp(down/SPLASH_LOUD,0,1),u8(clamp(drops/SPLASH_RING_DROPS,1,SPLASH_RING_MOST))
}

// How loud the bubble of liquid landing in a volume of fluid in a tick, of the air a pour took in, or of liquid that
// met a wall rings; 0 for none.
landing_ring :: proc "contextless" (landing:phys.Fluid_Landing) -> f32 {
    least:=landing.kind==.Liquid || landing.kind==.Impact?LANDING_BUBBLE:0
    if !(landing.volume>=least) || !(landing.volume>0) {return 0}
    // A pocket rings as loud as the wave that trapped it met the wall, at least half.
    if landing.kind==.Pocket {return clamp(max(landing.speed/SPLASH_LOUD,0.5),0,1)}
    return clamp(landing.speed/SPLASH_LOUD,0,1)
}

// How much higher than the bank the bubbles of a landing ring: those of a pour's air by its Hinze radius, as
// Water_Settings.pour Sized asks; a pocket against a wall at its free mode (Topliss) or as the bubble of its
// hemisphere's radius (Pocket), against the bank's bubble of POUR_BANK_HINZE; 1 else. In water at one atmosphere:
// liquid_sounds_play takes it to the liquid and depth, as Topliss et al.'s and Minnaert's frequencies both go as
// sqrt(gamma p / rho).
landing_pitch :: proc "contextless" (landing:phys.Fluid_Landing,pour:=Pour_Sound.Sized,wall:=Wall_Sound.Topliss) -> f32 {
    if landing.kind==.Pocket {
        p:=landing.pocket
        if wall==.Topliss {
            if f:=pocket_frequency(p[0],p[1],p[2],BUBBLE_DENSITY,BUBBLE_PRESSURE);f>0 {
                return clamp(f/bubble_frequency(POUR_BANK_HINZE,BUBBLE_DENSITY,BUBBLE_PRESSURE),1.0/64,4)
            }
        }
        if landing.radius>0 {return clamp(POUR_BANK_HINZE/landing.radius,1.0/64,4)}
        return 1
    }
    if landing.kind!=.Air || !(landing.radius>0) || pour!=.Sized {return 1}
    return clamp(POUR_BANK_HINZE/landing.radius,0.25,4)
}

// Hz of the free radial oscillation of a pocket of air trapped against a vertical wall: Topliss, Cooker & Peregrine
// 1992 (Coastal Engineering 1992, ch. 125, p. 1643), a cylinder of semicircular section of radius r on the wall, its
// middle d over the rigid bed and h under the free surface, in incompressible liquid of density rho, its air at
// pressure p:
//     w^2 = -2 gamma p [1 + (1/2) l^2 r^2] / (rho r^2 [log((1/2) l r tan(l d)) + (1/4) l^2 r^2]),  l = pi / (2 (d + h))
// from the images of the pocket in the surface (anti-phase) and the bed (in phase), summed. It gives their table 2
// (207 Hz at r 0.008, d 0.031, h 0.040 m, 2.1 Hz at a hundred times that) and the 83 Hz of Witte's tank (r 0.0155,
// d 0.05, h 0.22). 0 where the log is not negative (a pocket as large as its depth, outside the model) or unknown.
pocket_frequency :: proc "contextless" (r,d,h,density,pressure:f32) -> f32 {
    if !(r>0) || !(d>0) || !(h>0) || !(density>0) || !(pressure>0) {return 0}
    R,D,H:=f64(r),f64(d),f64(h)
    l:=math.PI/(2*(D+H))
    lr2:=l*l*R*R
    under:=math.ln(0.5*l*R*math.tan(l*D))+0.25*lr2
    if !(under<0) {return 0}
    w2:=-2*f64(BUBBLE_GAS_EXPONENT)*f64(pressure)*(1+0.5*lr2)/(f64(density)*R*R*under)
    return f32(math.sqrt(w2)/(2*math.PI))
}

// Whether a landing rings under the settings of a pour's air and of a wave against a wall (Water_Settings.pour,
// .wall): Silent stills the one; the wall's Impact form rings the impact alone, without the pocket.
landing_heard :: proc "contextless" (landing:phys.Fluid_Landing,pour:Pour_Sound,wall:Wall_Sound) -> bool {
    #partial switch landing.kind {
    case .Air: return pour!=.Silent
    case .Impact: return wall!=.Silent
    case .Pocket: return wall==.Pocket || wall==.Topliss
    }
    return true
}

// How loud the bubbles of a body moving under the surface ring.
bubbling_volume :: proc "contextless" (body:phys.Fluid_Body) -> f32 {
    return clamp(linalg.length(body.velocity)/BUBBLING_LOUD,0,1)
}

// Plays the bubbles of a tick in the liquids they ring in, with the sounds of settings; none in a gas.
liquid_sounds_play :: proc(heard:^Liquid_Sounds,settings:core.Ref(Water_Settings),atmosphere:core.Ref(audio.Audio_Atmosphere),
    physics:core.Ref(phys.Physics_State),properties:^core.Table(phys.Fluid_Properties,.Read),sounds:^audio.Sound_Requests,
) {
    if sounds==nil || settings.ptr==nil {return}
    pressure:=atmosphere.ptr!=nil && atmosphere.pressure>0?atmosphere.pressure:BUBBLE_PRESSURE
    for s in heard.sounds[:heard.count] {
        s:=s
        // A bubble deeper than the liquid (a tray shallower than its depth) rings nearer the surface: halved up to
        // three times until it is in the liquid.
        sample,fluid,found:=phys.fluid_at(physics,s.at)
        for _ in 0..<3 {
            if found && sample.density>0 {break}
            s.at.y+=0.5*s.depth
            s.depth*=0.5
            sample,fluid,found=phys.fluid_at(physics,s.at)
        }
        if !found || !(sample.density>0) {continue}
        damping:=f32(1)
        if made,has:=core.get(properties,fluid);has {
            if .Gas in made.flags {continue}
            damping=bubble_damping_ratio(made,pressure+made.density*STANDARD_GRAVITY*max(s.depth,0),settings.bubble_gas)
        }
        sound,bank:=bubble_sound(settings.ptr^,s.kind,damping)
        if sound=={} {continue}
        pitch:=bubble_pitch(sample.density,s.depth,pressure)*(s.pitch>0?s.pitch:1)
        if !(pitch>0) || !(s.volume>0) {continue}
        fall:=bubble_fall(damping,bank) if settings.bubble_ring==.Own else 0
        audio.play_id(sounds,sound,s.at,audio.BUS_EFFECTS,s.volume,pitch,s.by,fall)
    }
}
