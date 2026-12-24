package fluid_media

import "core:math"
import "mirai:core"
import volume "mirai:engine/volume"
import mm "mirai:std/math"

// A heavy gas that lies in a pit, as a column of layers that carry what they are made of and their own
// temperature, and the candles that burn in it. The full form of the gas of the gallery's pits: a layer
// is the mole fractions of O2, CO2, water vapour and the column's own gas (its Fluid_Substance's medium:
// SF6, or CO2 itself), the rest the N2 and Ar of dry air, and a temperature. Each fixed step
//   - each candle that burns in it takes O2 from its layer and gives it CO2, water vapour and heat
//     (gas_candle_burn);
//   - a layer lighter than the one over it (warmer, or of lighter gas) mixes with it (convective
//     adjustment, the overturning of an unstable stratification), so a candle's hot smoke rises;
//   - species and heat diffuse between layers (gas_diffusivity, GAS_HEAT_DIFFUSIVITY);
//   - each layer cools toward the room (GAS_COOLING) and the top one is the hall's air (an open top).
// Declared: the column is one-dimensional, the same across its Volume (a box, axis-aligned): what a
// candle gives spreads over the whole of its layer at once; its plume near the flame is drawn apart, by
// Morton, Taylor & Turner 1956 (candle_plume), and only seen (schlieren.odin).

GAS_LAYERS :: 48
GAS_PRESSURE_STP :: f32(101325)
GAS_KELVIN_STP :: f32(273.15)
GAS_ROOM :: f32(293.15)

// Dry air, Cramer 1993 (JASA 93:2510) table I: mole fractions, and kg/mol of N2, O2, Ar, CO2 and water
// vapour. The rest of a layer (neither O2, CO2, vapour nor the column's gas) is N2 and Ar in the ratio of
// dry air.
AIR_O2 :: f32(0.209476)
AIR_CO2 :: f32(0.000314)
AIR_N2 :: f32(0.78084)
AIR_AR :: f32(0.00934)
MOLAR_N2 :: f32(0.0280134)
MOLAR_O2 :: f32(0.0319988)
MOLAR_AR :: f32(0.039948)
MOLAR_CO2 :: f32(0.0440095)
MOLAR_H2O :: f32(0.01801534)
@(private) MOLAR_REST :: (AIR_N2*MOLAR_N2+AIR_AR*MOLAR_AR)/(AIR_N2+AIR_AR)

// Gas_Data.Simple: n - 1 of each at 0 C, 101.325 kPa and 589.3 nm, the CRC Handbook (97th ed., Index of
// refraction of gases) as fluid_medium.records has N2 (2.990e-4), O2, Ar (2.81e-4) and CO2, and water vapour's
// declared 2.56e-4, summed by mole fraction at the layer's density (Gladstone-Dale, Settles 2001 eq. 2.1).
REFRACTIVITY_O2 :: f32(2.709e-4)
REFRACTIVITY_CO2 :: f32(4.493e-4)
REFRACTIVITY_H2O :: f32(2.56e-4)
@(private) REFRACTIVITY_REST :: (AIR_N2*2.990e-4+AIR_AR*2.81e-4)/(AIR_N2+AIR_AR)

GAS_DIFFUSIVITY :: f32(1.6e-5)      // m2/s of each species into the rest, Gas_Data.Simple (declared)
GAS_HEAT_DIFFUSIVITY :: f32(2.2e-5) // m2/s, k / (rho cp) of air at 20 C: USSA 1976 eq. 53 over 1.20 kg/m3 and 7/2 R
GAS_COOLING :: f32(120)             // s: a layer warmer than the room comes back to it by 1/e in this long (declared)

// A candle of stearin: palm stearin C57H110O6 burns as Kapalo et al. 2022 (IOP Conf. Ser. 1252:012011) eq. 1,
// 2 C57H110O6 + 163 O2 -> 114 CO2 + 110 H2O, 6.75 g/h in still air (their 130 minutes on a balance); it gives
// 13.1 kJ for each gram of O2 it takes, as conventional organic fuels do within 5 % (Huggett 1980, Fire Mater.
// 4:61, conclusion 2, p. 64): 72 W lit in air. Its flame dims as the O2 where it is falls from the air's and dies
// at CANDLE_OUT, where Que et al. 2020 (J. Chem. Educ., doi:10.1021/acs.jchemed.9b00833) found the O2 at the
// bottom of their cylinder when the candle went out, 16.7 %; how bright it is in between is declared linear.
CANDLE_MOLAR :: f32(0.89146)     // kg/mol of C57H110O6
CANDLE_O2 :: f32(81.5)           // mol of O2 a mol of it takes, of CO2 and water it gives
CANDLE_CO2 :: f32(57)
CANDLE_H2O :: f32(55)
CANDLE_HEAT :: f32(13.1e6)       // J per kg of O2
CANDLE_BURN :: f32(6.75)         // g/h
CANDLE_OUT :: f32(0.167)
CANDLE_RELIGHT :: f32(0.2)       // O2 at which one that went out is lit again (by whoever holds it: declared)

// How the candles burn: Full takes O2 from the column's layer and gives it smoke and heat, dimming as the O2
// falls; Simple is lit while the gas where it is holds CANDLE_OUT of O2 at least (the air, or a pit's gas, which
// holds none), as a light that goes out; Off, no flame.
Candle_Form :: enum u8 {Full, Simple, Off}

// How the gas is seen (the Post stage, schlieren.odin): Schlieren, the brightness of what is behind it shifted by
// the bending of light across it (Settles 2001 eq. 3.6); Shadowgraph, by how that bending spreads or gathers the
// light (eq. 6.10); Off, not at all.
Gas_View :: enum u8 {Schlieren, Shadowgraph, Off}

// What a column's gas is taken to be: Papers, each species diffusing into air as Marrero & Mason 1972 correlate it at
// the layers' temperature, and the index of refraction of moist air with its CO2 by Ciddor 1996; Simple, one
// declared diffusivity (GAS_DIFFUSIVITY) and the CRC refractivities summed.
Gas_Data :: enum u8 {Papers, Simple}

// How a candle's plume is seen: Drawn, the rising plume of a point source of heat of Morton, Taylor & Turner 1956
// over its flame, besides its smoke in its layer; Layer, only the smoke in its layer of the column.
Candle_Plume :: enum u8 {Drawn, Layer}

// The plume of a candle, Morton, Taylor & Turner 1956 (Proc. R. Soc. A 234:1): a point source of buoyancy in a
// uniform air, with profiles of velocity and density deficiency e^(-r2/b2) (eq. 5), entraining air at alpha times
// its axial velocity (eqs. 6, 7, p. 7). From the source, with b2 u g' = F* constant (F* = 2 F0 / pi, F0 = g Q /
// (rho cp T) of a heat Q):
//     b = (6/5) alpha x,  u = U x^(-1/3),  g' = (2/3) U^2 x^(-5/3),  U^3 = 3 F* / (2 b'^2)
// (eqs. 7 solved as eq. 4 for the top hat, b' = 6 alpha / 5), alpha = 0.093, the value their p = 80 fit gives
// (table 2, p. 13). The deficiency g'/g is its density's below the air's: n - 1 falls by that share (Gladstone-Dale).
// Declared: the source is at the flame (not a virtual origin under it); all of the candle's heat goes into the
// plume (it radiates part of it); near the flame the deficiency is held to PLUME_DEFICIT_MOST, where Morton et
// al.'s assumption (iii) of small density differences fails; the plume is drawn to PLUME_HEIGHT.
PLUME_ALPHA :: f32(0.093)
PLUME_HEIGHT :: f32(1.2)        // m over the flame
PLUME_DEFICIT_MOST :: f32(0.5)
STANDARD_GRAVITY :: f32(9.80665)

// W a candle of `burn` g/h gives burning at `flame`: Huggett's 13.1 kJ per gram of the O2 it takes.
candle_heat :: proc "contextless" (burn,flame:f32) -> f32 {
    wax:=max(burn,0)/3.6e6*clamp(flame,0,1) // kg/s
    return CANDLE_HEAT*wax/CANDLE_MOLAR*CANDLE_O2*MOLAR_O2
}

// F* (m4/s3) of a heat (W) into air at pressure (Pa): 2/pi g Q / (rho cp T), rho cp T = 7/2 p for air as rigid rotors.
plume_flux :: proc "contextless" (heat,pressure:f32) -> f32 {
    return 2/math.PI*STANDARD_GRAVITY*max(heat,0)/(3.5*max(pressure,1))
}

// The density deficiency g'/g of a plume of flux F* at x m over its source and r m off its axis.
plume_deficit :: proc "contextless" (flux,x,r:f32) -> f32 {
    if !(x>0) || !(flux>0) {return 0}
    b:=6.0/5.0*PLUME_ALPHA*x
    U:=mm.pow_det(3*flux/(2*(6.0/5.0*PLUME_ALPHA)*(6.0/5.0*PLUME_ALPHA)),1.0/3)
    axis:=min(2.0/3.0*U*U*mm.pow_det(x,-5.0/3)/STANDARD_GRAVITY,PLUME_DEFICIT_MOST)
    return axis*mm.exp_det(-r*r/(b*b))
}

// The diffusion coefficient (m2/s) of a trace of a gas into air at T (K) and pressure (Pa), by Marrero & Mason 1972
// (J. Phys. Chem. Ref. Data 1:3) table 13, eq. 4.3-2: ln(p D) = ln A + s ln T - S/T, p in atm, D in cm2/s (p. 35,
// read from the page). Their air rows are trace diffusion through air, by Blanc's law from N2 and O2.
//   air-CO2  A 2.70e-5, s 1.590, S 102.1 K (280-1800 K)
//   air-SF6  A 1.83e-5, s 1.576, S 121.1 K (328-1e4 K; under 328 K extrapolated)
//   air-H2O  A 0.187e-5, s 2.072 (282-450 K); A 2.75e-5, s 1.632 (450-1070 K)
//   O2: N2-O2, A 1.13e-5, s 1.724 (285-1e4 K), O2 in the air's N2
Gas_Pair :: enum u8 {O2, CO2, SF6, H2O}

marrero_diffusivity :: proc "contextless" (pair:Gas_Pair,kelvin,pressure:f32) -> f32 {
    T:=f64(max(kelvin,1))
    A,s,S:f64
    switch pair {
    case .O2:  A,s,S=1.13e-5,1.724,0
    case .CO2: A,s,S=2.70e-5,1.590,102.1
    case .SF6: A,s,S=1.83e-5,1.576,121.1
    case .H2O:
        A,s,S=0.187e-5,2.072,0
        if T>450 {A,s=2.75e-5,1.632}
    }
    atm:=f64(max(pressure,1))/101325
    return f32(A*mm.pow_det_f64(T,s)*mm.exp_det_f64(-S/T)/atm*1e-4)
}

@(component,description="A column of the gas of this entity's Fluid, from the bottom of its Volume to `above` metres over its top: layers that carry their O2, CO2, water vapour and gas and their own temperature, in which candles burn and which schlieren and shadowgraphs show.")
Gas_Column :: struct {
    above:f32 `mirai:"min=0,unit=m"`, // of the air over the gas that the column holds, up to the hall's
    bottom:f32 `mirai:"transient,readonly,unit=m"`, // y of its lowest layer's floor in the world
    height:f32 `mirai:"transient,readonly,unit=m"`,
    surface:f32 `mirai:"transient,readonly,unit=m"`, // y where its gas met the air when it was filled
    o2:[GAS_LAYERS]f32 `mirai:"transient,readonly"`,  // mole fractions of each layer, bottom first
    co2:[GAS_LAYERS]f32 `mirai:"transient,readonly"`,
    h2o:[GAS_LAYERS]f32 `mirai:"transient,readonly"`,
    gas:[GAS_LAYERS]f32 `mirai:"transient,readonly"`,
    kelvin:[GAS_LAYERS]f32 `mirai:"transient,readonly,unit=K"`,
    filled:bool `mirai:"transient,readonly"`,
}

@(component,description="A candle of stearin: it burns the O2 around it into CO2, water vapour and heat, dims as the O2 falls and goes out under 16.7 %.")
Gas_Candle :: struct {
    burn:f32 `mirai:"min=0,unit=g/h"`,                  // wax it burns in still air; 0: CANDLE_BURN
    flame:f32 `mirai:"transient,readonly,min=0,max=1"`, // how bright its flame is, 1 in air
    oxygen:f32 `mirai:"transient,readonly"`,            // mole fraction of O2 where it is
    out:bool `mirai:"transient,readonly"`,
}

// The y of the bottom of the Volume (a box) of an entity, its top and its half sizes across in x and z.
@(private)
gas_box :: proc "contextless" (place:core.World_Transform,v:volume.Volume) -> (bottom,top:f32,centre:[3]f32,across:[2]f32,ok:bool) {
    if v.shape!=.Box {return}
    half:=v.extents*[3]f32{abs(place.scale.x),abs(place.scale.y),abs(place.scale.z)}
    if !(half.y>0) {return}
    centre=place.position
    return centre.y-half.y,centre.y+half.y,centre,{half.x,half.z},true
}

// The pair of Marrero & Mason a gas medium diffuses into air as: SF6's, or CO2's for any other (declared by the
// rows' names).
@(private)
medium_pair :: proc(media:core.Records(Fluid_Medium),s:Fluid_Substance) -> Gas_Pair {
    switch core.record_name(media,s.medium) {
    case "sulfur_hexafluoride": return .SF6
    case "oxygen": return .O2
    }
    return .CO2
}

// The O2 a gas medium holds: none but air's and oxygen's (declared by their rows' names).
@(private)
medium_oxygen :: proc(media:core.Records(Fluid_Medium),s:Fluid_Substance) -> f32 {
    switch core.record_name(media,s.medium) {
    case "air": return AIR_O2
    case "oxygen": return 1
    }
    return 0
}

// The molar mass of a layer (kg/mol) of a column whose gas weighs `gas` kg/mol.
gas_layer_molar :: proc "contextless" (c:^Gas_Column,k:int,gas:f32) -> f32 {
    rest:=max(1-c.o2[k]-c.co2[k]-c.h2o[k]-c.gas[k],0)
    return c.o2[k]*MOLAR_O2+c.co2[k]*MOLAR_CO2+c.h2o[k]*MOLAR_H2O+c.gas[k]*gas+rest*MOLAR_REST
}

// n - 1 of a layer at pressure (Pa), of a column whose gas has `gas` of it at 0 C and one atmosphere (the records'
// 589.3 nm), as data takes it. Papers: its moist air by Ciddor 1996 (Appl. Opt. 35:1566), eq. 5: the refractivity
// of standard dry air with its CO2 (eqs. 1, 2: 15 C, 101325 Pa) and of standard water vapour (eq. 3: 20 C,
// 1333 Pa), each by its density there relative to its standard one (eq. 4, the BIPM 1981/91 equation with the
// compressibility of eq. 12); its own gas by the records' refractivity at its density. Ciddor's eq. 2 has a
// CO2 molecule take the place of an O2 one, as a candle's burning nearly does; he checked it to 600 ppm of CO2
// and a candle's layer holds more (declared).
gas_layer_refractivity :: proc "contextless" (c:^Gas_Column,k:int,gas,pressure:f32,data:=Gas_Data.Papers) -> f32 {
    T:=max(c.kelvin[k],1)
    own:=c.gas[k]*gas*pressure/GAS_PRESSURE_STP*GAS_KELVIN_STP/T
    if data==.Simple {
        rest:=max(1-c.o2[k]-c.co2[k]-c.h2o[k]-c.gas[k],0)
        stp:=c.o2[k]*REFRACTIVITY_O2+c.co2[k]*REFRACTIVITY_CO2+c.h2o[k]*REFRACTIVITY_H2O+rest*REFRACTIVITY_REST
        return stp*pressure/GAS_PRESSURE_STP*GAS_KELVIN_STP/T+own
    }
    moist:=f64(max(1-c.gas[k],0))
    if !(moist>1e-9) {return own}
    water:=f64(max(c.h2o[k],0))/moist
    dry:=max(moist-f64(c.h2o[k]),1e-9)
    ppm:=f64(max(c.co2[k],0))/dry*1e6
    return f32(ciddor_moist_air(f64(pressure)*moist,f64(T),water,ppm))+own
}

// Ciddor 1996 at CIDDOR_NM: n - 1 of moist air at its partial pressure p (Pa) and T (K), with a mole fraction of
// water vapour xw and ppm of CO2 in its dry part, by eq. 5 with the densities of eq. 4 (Appendix B, steps 2-10).
CIDDOR_NM :: f64(589.3)
ciddor_moist_air :: proc "contextless" (p,T,xw,ppm:f64) -> f64 {
    sigma2:=1/(CIDDOR_NM*1e-3*CIDDOR_NM*1e-3) // 1/um2
    standard_air:=(5792105/(238.0185-sigma2)+167917/(57.362-sigma2))*1e-8 // eq. 1, 450 ppm
    air:=standard_air*(1+0.534e-6*(ppm-450))                               // eq. 2
    water:=1.022*(295.235+2.6422*sigma2-0.032380*sigma2*sigma2+0.004028*sigma2*sigma2*sigma2)*1e-8 // eq. 3
    R :: 8.314510 // J/(mol K), as Ciddor
    Mw :: 0.018015
    Ma:=1e-3*(28.9635+12.011e-6*(ppm-400))
    standard_air_density:=101325*Ma/(ciddor_z(101325,288.15,0)*R*288.15)
    standard_water_density:=1333*Mw/(ciddor_z(1333,293.15,1)*R*293.15)
    z:=ciddor_z(p,T,xw)
    rho_a:=p*Ma*(1-xw)/(z*R*T)
    rho_w:=p*Mw*xw/(z*R*T)
    return rho_a/standard_air_density*air+rho_w/standard_water_density*water
}

// The compressibility of moist air, Ciddor's eq. 12 with his Appendix A's constants (the BIPM 1981/91 equation).
ciddor_z :: proc "contextless" (p,T,xw:f64) -> f64 {
    t:=T-273.15
    a:=1.58123e-6-2.9331e-8*t+1.1043e-10*t*t
    b:=(5.707e-6-2.051e-8*t)*xw
    c:=(1.9898e-4-2.376e-6*t)*xw*xw
    q:=p/T
    return 1-q*(a+b+c)+q*q*(1.83e-11-0.765e-8*xw*xw)
}

// The layers of a column filled: its gas (holding `oxygen` of O2) at `kelvin` up to `surface`, the room's air over
// it; the layer the surface crosses, by its share of each.
gas_column_fill :: proc "contextless" (c:^Gas_Column,bottom,height,surface,kelvin,oxygen:f32) {
    c.bottom,c.height,c.surface,c.filled=bottom,height,surface,true
    dz:=height/GAS_LAYERS
    for k in 0..<GAS_LAYERS {
        under:=clamp((surface-(bottom+f32(k)*dz))/dz,0,1) // share of the layer under the surface
        c.gas[k]=under*(1-oxygen)
        c.o2[k]=under*oxygen+(1-under)*AIR_O2
        c.co2[k]=(1-under)*AIR_CO2
        c.h2o[k]=0
        c.kelvin[k]=under*kelvin+(1-under)*GAS_ROOM
    }
}

// The layer of a column a height y is in; -1 outside it.
gas_layer_at :: proc "contextless" (c:Gas_Column,y:f32) -> int {
    if !c.filled || !(c.height>0) {return -1}
    k:=int(math.floor((y-c.bottom)/c.height*GAS_LAYERS))
    return k if k>=0 && k<GAS_LAYERS else -1
}

// A candle that burns `wax` kg/s in layer k of a column of cross-section `area` (m2) at pressure (Pa) for dt s:
// its O2 taken, its CO2 and water given, its heat into the layer's heat capacity (7/2 R a mole, declared).
gas_candle_burn :: proc "contextless" (c:^Gas_Column,k:int,area,pressure,wax,dt:f32) {
    if k<0 || k>=GAS_LAYERS || !(wax>0) || !(area>0) || !(dt>0) {return}
    dz:=c.height/GAS_LAYERS
    moles:=pressure*area*dz/(GAS_CONSTANT_SI*c.kelvin[k])
    n:=wax/CANDLE_MOLAR*dt
    took:=min(CANDLE_O2*n,c.o2[k]*moles)
    n=took/CANDLE_O2
    after:=moles+(CANDLE_CO2+CANDLE_H2O-CANDLE_O2)*n
    c.o2[k]=(c.o2[k]*moles-took)/after
    c.co2[k]=(c.co2[k]*moles+CANDLE_CO2*n)/after
    c.h2o[k]=(c.h2o[k]*moles+CANDLE_H2O*n)/after
    c.gas[k]=c.gas[k]*moles/after
    c.kelvin[k]+=CANDLE_HEAT*took*MOLAR_O2/(after*3.5*GAS_CONSTANT_SI)
}

GAS_CONSTANT_SI :: f32(8.314462618) // J/(mol K), CODATA 2018

// One step of a column: the layers lighter than the one over them mix with it, then species and heat diffuse,
// each layer cools toward the room and the top is the hall's air.
gas_column_step :: proc "contextless" (c:^Gas_Column,gas_molar,dt:f32,pair:=Gas_Pair.CO2,pressure:=GAS_PRESSURE_STP,data:=Gas_Data.Papers) {
    if !c.filled || !(dt>0) {return}
    dz:=c.height/GAS_LAYERS
    // Convective adjustment: up to GAS_LAYERS sweeps, each mixing every unstable pair by its moles.
    for _ in 0..<GAS_LAYERS {
        mixed:=false
        for k in 0..<GAS_LAYERS-1 {
            below:=gas_layer_molar(c,k,gas_molar)/c.kelvin[k]
            over:=gas_layer_molar(c,k+1,gas_molar)/c.kelvin[k+1]
            if below>=over*(1-1e-6) {continue}
            a,b:=1/c.kelvin[k],1/c.kelvin[k+1] // moles of each, at one pressure and thickness
            w:=a/(a+b)
            mix :: proc "contextless" (x:^[GAS_LAYERS]f32,k:int,w:f32) {m:=w*x[k]+(1-w)*x[k+1];x[k],x[k+1]=m,m}
            mix(&c.o2,k,w);mix(&c.co2,k,w);mix(&c.h2o,k,w);mix(&c.gas,k,w)
            t:=w*c.kelvin[k]+(1-w)*c.kelvin[k+1]
            c.kelvin[k],c.kelvin[k+1]=t,t
            mixed=true
        }
        if !mixed {break}
    }
    // Each face between two layers passes D dt / dz2 of their difference, D at the mean of their temperatures.
    diffuse :: proc "contextless" (x:^[GAS_LAYERS]f32,kelvin:^[GAS_LAYERS]f32,species:Gas_Pair,constant,pressure,scale:f32,data:Gas_Data) {
        before:=x^
        for k in 0..<GAS_LAYERS-1 {
            D:=constant
            if data==.Papers {D=marrero_diffusivity(species,0.5*(kelvin[k]+kelvin[k+1]),pressure)}
            flow:=min(D*scale,0.25)*(before[k+1]-before[k])
            x[k]+=flow
            x[k+1]-=flow
        }
    }
    scale:=dt/(dz*dz)
    diffuse(&c.o2,&c.kelvin,.O2,GAS_DIFFUSIVITY,pressure,scale,data)
    diffuse(&c.co2,&c.kelvin,.CO2,GAS_DIFFUSIVITY,pressure,scale,data)
    diffuse(&c.h2o,&c.kelvin,.H2O,GAS_DIFFUSIVITY,pressure,scale,data)
    diffuse(&c.gas,&c.kelvin,pair,GAS_DIFFUSIVITY,pressure,scale,data)
    diffuse(&c.kelvin,&c.kelvin,.O2,GAS_HEAT_DIFFUSIVITY,pressure,scale,.Simple)
    cool:=1-mm.exp_det(-dt/GAS_COOLING)
    for k in 0..<GAS_LAYERS {c.kelvin[k]+=(GAS_ROOM-c.kelvin[k])*cool}
    top:=GAS_LAYERS-1
    c.o2[top],c.co2[top],c.h2o[top],c.gas[top],c.kelvin[top]=AIR_O2,AIR_CO2,0,0,GAS_ROOM
}

// A candle where the mole fraction of O2 is `oxygen`, as form burns it: Full dims from the air's O2 down to
// CANDLE_OUT, where it goes out until it is back in CANDLE_RELIGHT; Simple is lit at CANDLE_OUT or more; Off is out.
candle_flame :: proc "contextless" (candle:Gas_Candle,oxygen:f32,form:Candle_Form) -> (next:Gas_Candle) {
    next=candle
    next.oxygen=oxygen
    switch form {
    case .Off: next.flame,next.out=0,true
    case .Simple:
        next.out=!(oxygen>=CANDLE_OUT)
        next.flame=0 if next.out else 1
    case .Full:
        if next.out && oxygen>=CANDLE_RELIGHT {next.out=false}
        if !(oxygen>=CANDLE_OUT) {next.out=true}
        next.flame=0 if next.out else clamp((oxygen-CANDLE_OUT)/(AIR_O2-CANDLE_OUT),0,1)
    }
    return
}

// The columns and their candles each fixed step: while a candle burns in full or the gas is seen, each Gas_Column
// fills when it first runs (or its Volume moved) and steps; each candle reads the O2 where it is, in its column
// (Full) or in the gas it stands in (Simple), and burns.
// A candle on a lift is read where the tick before left it (stale): it moves a few centimetres a second.
@(step="fixed",loops="game editor",stage="simulate",stale="World_Transform")
gas_columns :: proc(
    columns:^core.Table(Gas_Column),candles:^core.Table(Gas_Candle),substances:^core.Table(Fluid_Substance,.Read),
    volumes:^core.Table(volume.Volume,.Read),worlds:^core.Table(core.World_Transform,.Read),
    media:core.Records(Fluid_Medium),settings:core.Ref(Fluid_Media_Settings),time:core.Time,
) {
    if !time.playing || !(time.dt>0) {return}
    form:=settings.ptr!=nil?settings.candle:.Full
    view:=settings.ptr!=nil?settings.view:.Schlieren
    running:=form==.Full || view!=.Off
    data:=settings.ptr!=nil?settings.gas_data:.Papers
    dt:=f32(time.dt)
    // The candles first: each reads the O2 where it is and burns into the layer it is in.
    for row in 0..<core.count(candles) {
        e:=core.entity_at(candles,row)
        candle:=core.at(candles,row)
        place,placed:=core.get(worlds,e)
        oxygen:=AIR_O2
        column:core.Entity
        layer:=-1
        for c in 0..<core.count(columns) {
            ce:=core.entity_at(columns,c)
            box,has_box:=core.get(volumes,ce)
            at,has_at:=core.get(worlds,ce)
            s,has_s:=core.get(substances,ce)
            if !placed || !has_box || !has_at || !has_s {continue}
            bottom,top,centre,across,ok:=gas_box(at,box)
            if !ok {continue}
            p:=place.position
            if abs(p.x-centre.x)>across.x || abs(p.z-centre.z)>across.y {continue}
            gc:=core.at(columns,c)
            if form==.Full && running {
                k:=gas_layer_at(gc,p.y)
                if k>=0 {oxygen,column,layer=gc.o2[k],ce,k}
            } else if p.y>=bottom && p.y<=top {
                oxygen=medium_oxygen(media,s)
            }
            break
        }
        next:=candle_flame(candle,oxygen,form)
        if next!=candle {core.edit_at(candles,row)^=next}
        if form==.Full && layer>=0 && next.flame>0 {
            c:=core.row_of(columns,column)
            at,_:=core.get(worlds,column)
            box,_:=core.get(volumes,column)
            s,_:=core.get(substances,column)
            _,_,_,across,_:=gas_box(at,box)
            burn:=candle.burn>0?candle.burn:CANDLE_BURN
            gas_candle_burn(core.edit_at(columns,c),layer,4*across.x*across.y,s.pressure>0?s.pressure:GAS_PRESSURE_STP,burn*next.flame/3.6e6,dt)
        }
    }
    if !running {return}
    for row in 0..<core.count(columns) {
        e:=core.entity_at(columns,row)
        box,has_box:=core.get(volumes,e)
        at,has_at:=core.get(worlds,e)
        s,has_s:=core.get(substances,e)
        if !has_box || !has_at || !has_s {continue}
        bottom,top,_,_,ok:=gas_box(at,box)
        if !ok {continue}
        medium,found:=core.record_get(media,s.medium)
        if !found {continue}
        c:=core.at(columns,row)
        height:=top-bottom+max(c.above,0)
        if !c.filled || c.bottom!=bottom || c.height!=height {
            gas_column_fill(core.edit_at(columns,row),bottom,height,top,s.temperature>0?s.temperature:GAS_ROOM,medium_oxygen(media,s))
        }
        gas_column_step(core.edit_at(columns,row),medium.molar_mass,dt,medium_pair(media,s),s.pressure>0?s.pressure:GAS_PRESSURE_STP,data)
    }
}
