package fluid_media_editor

import "core:fmt"
import "core:math"
import "mirai:core"
import "mirai:editor"
import "mirai:host"
import "mirai:std/base"
import "mirai:ui"
import media "plugins:fluid_media/runtime"
import phys "plugins:physics/runtime"

// In Details, under the fields of a Fluid_Substance: what its medium is at its temperature and pressure, as
// the simulation, the water and the audio will take it (media.substance_properties, evaluated here so it
// follows each edit of the fields at once), the range its models hold for (in the tone of danger when the
// temperature is out of it) and the source of its row. In Create > Fluids, vessels of glass that hold a
// substance (recipes/).

@(storage)
Fluid_Media_Inspector :: struct {provider:editor.Inspector_Provider}
FLUID_MEDIA_INSPECTOR_DEFAULT :: Fluid_Media_Inspector{provider={component=substance_section}}

@(storage)
Fluid_Media_Cards :: struct {provider:editor.Card_Provider}

fluid_media_cards_default :: proc() -> (cards:Fluid_Media_Cards) {
    // A glass seen from the side, its liquid at a level.
    glass:=ui.icon_drawing(
        ui.icon_part(.Line,{{-4.5,-5.5},{-3.5,5.5},{3.5,5.5},{4.5,-5.5}}),
        ui.icon_part(.Line,{{-4,0},{4,0}}),
    )
    tone:=ui.Color{120,190,220,255}
    names:=[?]string{"fluid_media_glass_of_water","fluid_media_wine_glass","fluid_media_wine_bottle","fluid_media_beaker_of_mercury","fluid_media_crucible_of_iron"}
    for name,i in names {cards.provider.cards[i]={recipe=name,group="Fluids",color=tone,component=phys.Fluid_Vessel,drawing=glass}}
    return
}

// The lines a substance shows under its fields: its phase and range, its properties, the source of its row.
// Empty for a medium that names no row.
substance_lines :: proc(medium:media.Fluid_Medium,s:media.Fluid_Substance) -> (lines:[4]string,count:int,out_of_range:bool) {
    m:=medium
    p:=media.substance_properties(m,s.temperature,s.pressure,s.humidity)
    out_of_range=!media.medium_holds(m,f64(s.temperature))
    lines[0]=fmt.tprintf("%v, its models hold from %.1f to %.1f K%s",m.phase,m.valid[0],m.valid[1],out_of_range?": out of range, the values below are its models extrapolated":"")
    nu:=phys.fluid_kinematic_viscosity(p)
    lines[1]=fmt.tprintf("rho %.6g kg/m3   mu %.4g mPa s   nu %.4g mm2/s",p.density,p.viscosity*1e3,nu*1e6)
    // The capillary length sqrt(sigma / (rho g)), at standard gravity: what a meniscus or a drop is shaped by.
    more:=fmt.tprintf("c %.5g m/s",p.sound_speed)
    if p.surface_tension>0 && p.density>0 {
        more=fmt.tprintf("sigma %.4g mN/m   capillary length %.3g mm   %s",p.surface_tension*1e3,1e3*math.sqrt(p.surface_tension/(p.density*9.80665)),more)
    }
    if p.refractive_index[1]>1 {more=fmt.tprintf("%s   n %.4f",more,p.refractive_index[1])}
    lines[2]=more
    lines[3]=fmt.tprintf("%s",base.text_get(m.source[:]))
    count=lines[3]==""?3:4
    return
}

@(private)
substance_section :: proc(c:editor.Inspector_Context) -> bool {
    if c.table==nil || c.table.type!=media.Fluid_Substance || len(c.entities)==0 {return false}
    editor.inspector_fields(c)
    s:=c.session
    substances:=core.world_table_of(c.world,media.Fluid_Substance)
    if substances==nil || len(c.entities)!=1 || s.app==nil {return true}
    substance,has:=core.get(substances,c.entities[0])
    if !has {return true}
    rows:=records(s)
    medium,found:=core.record_get(rows,substance.medium)
    ctx:=s.gui.ctx
    if !found {
        ui.text(ctx,"No medium: the Fluid is the water its density says.",ui.prose(ctx))
        return true
    }
    lines,count,out:=substance_lines(medium,substance)
    for line,i in lines[:count] {
        // Wrapped to the width of Details.
        ui.text(ctx,line,ui.prose(ctx,0,i==0 && out?ui.tone(ctx,"danger"):{}))
    }
    return true
}

@(private)
records :: proc(s:^editor.Session) -> core.Records(media.Fluid_Medium) {
    if s.app!=nil {
        if i:=core.record_of_ref(s.info,core.Record(media.Fluid_Medium));i>=0 {return {host.app_record_set(s.app,i)}}
    }
    return {}
}
