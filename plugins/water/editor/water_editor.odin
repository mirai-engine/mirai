package water_editor

import "mirai:core"
import "mirai:editor"
import volume "mirai:engine/volume"
import "mirai:ui"
import phys "plugins:physics/runtime"
import water "plugins:water/runtime"

// The seas of the Create menu, a recipe each: a sea of the spectrum of a wind over a plane, with that wind on it
// (.agents/skills/mirai-world/references/oceanography.md#testbed).
@(storage)
Water_Cards :: struct {provider:editor.Card_Provider}

water_cards_default :: proc() -> (cards:Water_Cards) {
    swell:=ui.icon_drawing(
        ui.icon_part(.Line,{{-6.5,-1},{-3.5,-3.5},{-0.5,-1},{2.5,-3.5},{5.5,-1}}),
        ui.icon_part(.Line,{{-6.5,3.5},{-3.5,1},{-0.5,3.5},{2.5,1},{5.5,3.5}}),
    )
    blue:=ui.Color{90,170,230,255}
    cards.provider.cards[0]={recipe="water_ocean",group="Water",color=blue,component=phys.Fluid_Waves,drawing=swell}
    cards.provider.cards[1]={recipe="water_swell",group="Water",color=blue,drawing=swell}
    cards.provider.cards[2]={recipe="water_storm",group="Water",color=blue,drawing=swell}
    cards.provider.cards[3]={recipe="water_shallow_sea",group="Water",color=blue,drawing=swell}
    return
}

@(storage)
Water_Components :: struct {provider:editor.Component_Provider}

WATER_COMPONENTS_DEFAULT :: Water_Components{provider={added=water_companion}}

// A Water given to an entity that is no fluid is a zone, and brings the box it fills. One with a Spline is
// left to be the river its Fluid makes of it.
@(private)
water_companion :: proc(s:^editor.Session,e:core.Entity,t:^core.Table_Info) {
    if t==nil || t.type!=water.Water {return}
    w:=editor.editing_world(s)
    if _,fluid:=editor.entity_given(w,e,phys.Fluid);fluid {return}
    if _,held:=editor.entity_given(w,e,volume.Volume);held {return}
    if _,path:=editor.entity_given(w,e,volume.Spline);path {return}
    box:=volume.VOLUME_DEFAULT
    editor.component_add(s,e,editor.component_table(s,"Volume"),&box)
}
