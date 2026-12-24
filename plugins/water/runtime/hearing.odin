package water

import "mirai:core"
import "mirai:std/base"
import audio "mirai:engine/audio"
import mixer "mirai:audio"
import phys "plugins:physics/runtime"
import mm "mirai:std/math"

// A listener under the surface of a fluid, out of a dry box, hears through
// the water as the Water_Acoustics of its entity say (WATER_ACOUSTICS_DEFAULT
// without one): the highs die and a small room of water rings, faded in once
// it goes under and out once it comes up, each over its own time. It goes
// under surface_band below the surface and comes out surface_band above it,
// so a head at the surface does not chatter. Each listener of a split screen
// hears through its own. A project that has a snapshot named UNDER_SNAPSHOT in
// its Audio_Settings shapes the mix under water with it instead of that
// lowpass and room (audio.medium_own), by the same fade and the share of
// listeners under.
//
// What a listener hears from a source in another medium crosses the boundary between them: a listener under
// the water hears a source in the air about 30 dB down, and one in the air a source under the water, by their
// characteristic impedances (rho c: mixer.boundary_transmission). The medium of each listener says its
// impedance, and Audio_Medium.regions each body of fluid with the box it fills, its impedance and its speed of
// sound: the sound bends and crosses at its surface (mixer.crossing_energy).

UNDER_SNAPSHOT :: "underwater"

// m: how far from the origin the bodies of fluid sounds cross into are looked for.
@(private="file") REGION_REACH :: [3]f32{1e5,1e5,1e5}

// Fresh water at 20 C, what a Fluid without the properties of a substance is: its speed of sound (m/s),
// density and viscosity (the water row of fluid_media, from NIST) and what it takes of each band
// (mixer.WATER_ABSORPTION: Francois and Garrison 1982).
WATER_SOUND :: phys.Fluid_Properties{temperature=293.15,density=998.2,viscosity=1.0016e-3,sound_speed=1482,sound_absorption=mixer.WATER_ABSORPTION}

@(component,description="How a listener under the water of the Fluid of this entity hears: what it hears through the water and how fast it goes in and out. A Fluid without it sounds as the default.")
Water_Acoustics :: struct {
    lowpass:f32 `mirai:"min=0,unit=Hz"`,     // what a listener under it hears up to, unless the settings have UNDER_SNAPSHOT; 0: no filter
    reverb:audio.Reverb,                     // the room of water that rings around it, unless the settings have UNDER_SNAPSHOT
    enter:f32 `mirai:"min=0,unit=s"`,        // the water fades in over this once it goes under; 0: at once
    exit:f32 `mirai:"min=0,unit=s"`,         // and out over this once it comes up
    surface_band:f32 `mirai:"min=0,unit=m"`, // it goes under this far below the surface and comes out this far above it
}

WATER_ACOUSTICS_DEFAULT :: Water_Acoustics{lowpass=800,reverb={room_size=0.35,damping=0.85,wet=0.7,width=0.6},enter=0.15,exit=0.5,surface_band=0.1}

// Whether each listener, by its slot, is under the water and how far its
// medium has faded in.
@(storage)
Water_Hearing :: struct {
    listeners:[audio.AUDIO_LISTENERS_MAX]Listener_Water,
}

Listener_Water :: struct {
    acoustics:Water_Acoustics, // of the water it is in or was in last
    sound:phys.Fluid_Properties, // of the substance of that water, which it hears through while it fades out
    weight:f32,                // 0 in the air to 1 under
    under:bool,
}

// The listener at height y one frame of dt later, where the fluid at it is
// sample (found: one is), whose water sounds as acoustics and whose substance
// is substance: whether it is under, past the band of the surface, and its
// medium on its fade, with the speed of sound and the absorption of the
// substance. In a gas it is not under water: it hears through the gas, at
// once (a gas has no surface to cross), with neither filter nor room.
listener_hear :: proc(l:^Listener_Water,sample:phys.Fluid_Sample,found:bool,acoustics:Water_Acoustics,y,dt:f32,substance:=WATER_SOUND) -> audio.Medium {
    gas:=found && sample.density>0 && .Gas in substance.flags
    wet:=found && sample.density>0 && !gas
    if found {l.acoustics=acoustics}
    band:=l.acoustics.surface_band
    // Out of the water, sample.height is the surface under the listener.
    if l.under {
        l.under=wet || (found && y>=sample.height && y-sample.height<band)
    } else {
        l.under=wet && sample.height-y>=band
    }
    step:=max(dt,0)
    if l.under {
        l.weight=min(l.weight+step/l.acoustics.enter,1) if l.acoustics.enter>0 else 1
    } else {
        l.weight=max(l.weight-step/l.acoustics.exit,0) if l.acoustics.exit>0 else 0
    }
    if gas {return {weight=1,sound_speed=substance.sound_speed,absorption=medium_absorption(substance),impedance=fluid_impedance(substance)}}
    if !(l.weight>0) {return {}}
    medium:=audio.Medium{lowpass=l.acoustics.lowpass,reverb=l.acoustics.reverb,weight=l.weight}
    base.text_set(medium.snapshot[:],UNDER_SNAPSHOT)
    if l.under || !(l.sound.sound_speed>0) {l.sound=substance}
    medium.sound_speed,medium.absorption,medium.impedance=l.sound.sound_speed,medium_absorption(l.sound),fluid_impedance(l.sound)
    return medium
}

// The characteristic impedance of a substance, rho c, kg/(m2 s); 0 without a density or a speed of sound.
fluid_impedance :: proc "contextless" (substance:phys.Fluid_Properties) -> f32 {
    if !(substance.density>0) || !(substance.sound_speed>0) {return 0}
    return substance.density*substance.sound_speed
}

// What a substance takes of each band of the mixer: its sound_absorption, or without one
// phys.fluid_sound_absorption at the middle of each.
medium_absorption :: proc "contextless" (substance:phys.Fluid_Properties) -> (bands:[mixer.BANDS]f32) {
    if substance.sound_absorption!={} {return substance.sound_absorption}
    for f,i in mixer.BAND_MIDDLES {bands[i]=phys.fluid_sound_absorption(substance,f)}
    return
}

@(step="late",stage="end",after="camera_view")
water_hearing :: proc(
    medium:^audio.Audio_Medium,held:^Water_Hearing,physics:core.Ref(phys.Physics_State),acoustics:^core.Table(Water_Acoustics,.Read),
    worlds:^core.Table(core.World_Transform,.Read),listeners:^core.Table(audio.Audio_Listener,.Read),view:core.Ref(core.View),frame:core.Frame_Time,
    properties:^core.Table(phys.Fluid_Properties,.Read),tracts:^core.Table(audio.Vocal_Tract),
) {
    // What fills each vocal tract: the fluid at its entity, its substance's speed of sound (fresh water without one);
    // 0 in the air.
    for row in 0..<core.count(tracts) {
        e:=core.entity_at(tracts,row)
        world,placed:=core.get(worlds,e)
        speed:f32
        if placed {
            if sample,fluid,found:=phys.fluid_at(physics,world.position);found && sample.density>0 {
                speed=WATER_SOUND.sound_speed
                if made,has:=core.get(properties,fluid);has && made.sound_speed>0 {speed=made.sound_speed}
            }
        }
        if core.at(tracts,row).sound_speed!=speed {core.edit_at(tracts,row).sound_speed=speed}
    }
    positions,count:=audio.listener_positions(worlds,listeners,view)
    next:audio.Audio_Medium
    state:Water_Hearing
    for position,i in positions[:count] {
        state.listeners[i]=held.listeners[i]
        sample,fluid,found:=phys.fluid_at(physics,position)
        sound:=WATER_ACOUSTICS_DEFAULT
        if own,has:=core.get(acoustics,fluid);has {sound=own}
        substance:=WATER_SOUND
        if made,has:=core.get(properties,fluid);has && made.sound_speed>0 {substance=made}
        next.listeners[i]=listener_hear(&state.listeners[i],sample,found,sound,position.y,frame.dt,substance)
    }
    // The bodies of fluid sounds cross into, in the order of the simulation, up to audio.AUDIO_MEDIUM_REGIONS: each
    // the box it fills up to its still surface.
    infos:[audio.AUDIO_MEDIUM_REGIONS]phys.Fluid_Info
    everywhere:=mm.Aabb{min=-REGION_REACH,max=REGION_REACH}
    found:=min(phys.fluids_in(physics,everywhere,infos[:]),len(infos))
    for info in infos[:found] {
        if info.entity==core.NONE {continue}
        substance:=WATER_SOUND
        if made,has:=core.get(properties,info.entity);has && made.sound_speed>0 {substance=made}
        if z:=fluid_impedance(substance);z>0 {
            hi:=info.bounds.max
            hi.y=min(hi.y,info.top)
            next.regions[next.count]={lo=info.bounds.min,hi=hi,impedance=z,sound_speed=substance.sound_speed}
            next.count+=1
        }
    }
    if held^!=state {held^=state}
    if medium^!=next {medium^=next}
}
