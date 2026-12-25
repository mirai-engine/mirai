package fluid_media

import "mirai:core"
import mixer "mirai:audio"
import phys "plugins:physics/runtime"

// The substances fluids are made of. A Fluid_Medium (a row of a .records
// table: fluid_medium.records declares it, with water, air and some gases) is a
// set of property models of temperature and pressure, each the form of a paper
// and fitted to a cited source. The Fluid_Substance of an entity says which
// medium its Fluid is and at what state; fluids_properties writes, from them,
// the physics.Fluid_Properties the simulation, the water and the audio read: among
// them what it takes of sound in each band of the mixer.
// The models and their sources: .agents/skills/mirai-world/references/fluid-media.md.

@(component,replicated,description="What the Fluid of this entity is made of: a medium of the fluid_medium table and its temperature and pressure, from which its density, viscosity, surface tension, speed of sound and optics follow.")
Fluid_Substance :: struct {
    medium:core.Record(Fluid_Medium),
    temperature:f32 `mirai:"min=0,unit=K"`, // 293.15 is 20 degrees Celsius
    pressure:f32 `mirai:"min=0,unit=Pa"`,    // 101325 is one atmosphere; the densities of gases take it, those of liquids do not
    humidity:f32 `mirai:"min=0,max=100,unit=%"`, // relative, of a gas: the sound air and CO2 take; 0 dry
}

FLUID_SUBSTANCE_DEFAULT :: Fluid_Substance{temperature=293.15,pressure=101325}

// How a gas whose medium relaxes (Attenuation_Model.Relaxing) takes sound: Relaxing, with Kneser's relaxation of its
// vibrational heat capacity, the full form; Classical, its viscous and thermal absorption alone, to compare with. It
// costs nothing a frame either way: the absorption is worked out again only when a substance or this changes.
Gas_Absorption :: enum u8 {Relaxing,Classical}

// How the media are heard and drawn: each a full form (the first, the default) and a cheaper or simpler one the
// player may pick.
@(storage,life="setting")
Fluid_Media_Settings :: struct {
    gas_absorption:Gas_Absorption,
    emissivity:Melt_Emissivity, // how a melt's glow and reflection go with the wavelength
    candle:Candle_Form,         // how the candles of a Gas_Column burn (gas.odin)
    view:Gas_View,              // how a Gas_Column is seen: a schlieren, a shadowgraph or not at all (schlieren.odin)
    gas_data:Gas_Data,          // a Gas_Column's diffusivities and refractivity: from the papers, or declared and summed
    plume:Candle_Plume,         // a candle's plume seen over its flame (Morton, Taylor & Turner), or only its layer's smoke
    knife:f32 `mirai:"min=0,max=10,unit=mm"`, // of the light source's image the schlieren's knife leaves, a; 0: SCHLIEREN_CUT
    knife_edge:Knife_Edge,      // which bends the schlieren takes: across the image's vertical, or its horizontal
}

// Spectral: a melt radiates its measured normal spectral emissivity at 650, 550 and 450 nm (liquid silicon's 450 nm
// by the shape of Jellison & Lowndes 1987). Grey: its 550 nm emissivity at every wavelength, as Kawamura et al. 2005
// measured silicon flat from 550 nm.
Melt_Emissivity :: enum u8 {Spectral, Grey}

// What fluids_properties last read: a substance or a table of media that
// changed since is evaluated again.
@(storage)
Fluid_Substances_Seen :: struct {
    seen:core.Seen,
    generation:u32,
    gas_absorption:Gas_Absorption, // as last read: another evaluates every substance again
    emissivity:Melt_Emissivity,
}

// The properties of each Fluid_Substance at its state, written when its
// substance or the media change: a substance whose medium names no row has no
// properties, so its Fluid is the water its density says.
@(step="fixed",loops="game editor",stage="begin")
fluids_properties :: proc(
    substances:^core.Table(Fluid_Substance,.Read),properties:^core.Table(phys.Fluid_Properties),media:core.Records(Fluid_Medium),
    held:^Fluid_Substances_Seen,settings:core.Ref(Fluid_Media_Settings),problems:^core.Problems,
) {
    absorbing:=settings.ptr.gas_absorption if settings.ptr!=nil && settings.ptr.gas_absorption<=max(Gas_Absorption) else .Relaxing
    form:=settings.ptr!=nil?settings.emissivity:.Spectral
    for row:=core.count(properties)-1;row>=0;row-=1 {
        if e:=core.entity_at(properties,row);!core.has(substances,e) {core.remove(properties,e)}
    }
    generation:=core.records_generation(media)
    c:=core.changes(substances,&held.seen)
    all:=generation!=held.generation || absorbing!=held.gas_absorption || form!=held.emissivity
    held.generation,held.gas_absorption,held.emissivity=generation,absorbing,form
    for row in 0..<core.count(substances) {
        if !all && !core.changed(substances,c,row) {continue}
        e:=core.entity_at(substances,row)
        s:=core.at(substances,row)
        medium,found:=core.record(media,s.medium,problems,e)
        if !found {
            core.remove(properties,e)
            continue
        }
        next:=substance_properties(medium,s.temperature,s.pressure,s.humidity,absorbing==.Relaxing,form)
        if at:=core.row_of(properties,e);at>=0 {
            if core.at(properties,at)!=next {core.edit_at(properties,at)^=next}
        } else {
            core.add(properties,e,next)
        }
    }
    for row in 0..<core.count(properties) {
        p:=core.at(properties,row)
        if .Out_Of_Range in p.flags {
            core.report(problems,core.entity_at(properties,row),"fluids.out_of_range","its Fluid_Substance is at %.2f K, outside the range its medium's models hold for; its properties there are extrapolated, and fitted densities taken at the edge of the range",p.temperature)
        }
    }
}

// The properties of a medium at a temperature (K), pressure (Pa) and, for a gas, relative humidity (percent); a gas
// that relaxes takes sound without its relaxation unless relaxing; a melt's emissivity as form says.
substance_properties :: proc "contextless" (m:Fluid_Medium,temperature,pressure:f32,humidity:f32=0,relaxing:=true,form:=Melt_Emissivity.Spectral) -> (p:phys.Fluid_Properties) {
    T,P,H:=f64(temperature),f64(pressure),f64(clamp(humidity,0,100))
    p.temperature=temperature
    p.density=f32(medium_density(m,T,P))
    p.viscosity=f32(medium_viscosity(m,T))
    p.surface_tension=f32(medium_surface_tension(m,T))
    p.sound_speed=f32(medium_sound_speed(m,T))
    #assert(mixer.BANDS==len(p.sound_absorption))
    for f,i in mixer.BAND_MIDDLES {p.sound_absorption[i]=f32(medium_sound_absorption(m,T,P,f64(f),H,relaxing))}
    p.refractive_index=m.refractive_index
    p.absorption=m.absorption
    if m.phase==.Melt && m.emissivity!={} {
        e:=form==.Grey?[3]f32{m.emissivity[1],m.emissivity[1],m.emissivity[1]}:m.emissivity
        p.emission=thermal_emission(e,T)
        p.reflectance=opaque_reflectance(e)
    }
    switch m.phase {
    case .Liquid:
    case .Gas: p.flags+={.Gas}
    case .Melt: p.flags+={.Melt}
    }
    if !medium_holds(m,T) {p.flags+={.Out_Of_Range}}
    return
}
