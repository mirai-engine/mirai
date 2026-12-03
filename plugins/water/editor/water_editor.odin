package water_editor

import "mirai:editor"
import "mirai:ui"
import phys "plugins:physics/runtime"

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
    cards.provider.count=4
    cards.provider.cards[0]={recipe="water_ocean",group="Water",color=blue,component=phys.Fluid_Waves,drawing=swell}
    cards.provider.cards[1]={recipe="water_swell",group="Water",color=blue,drawing=swell}
    cards.provider.cards[2]={recipe="water_storm",group="Water",color=blue,drawing=swell}
    cards.provider.cards[3]={recipe="water_shallow_sea",group="Water",color=blue,drawing=swell}
    return
}
