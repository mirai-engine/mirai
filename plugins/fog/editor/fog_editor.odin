package fog_editor

import "mirai:core"
import "mirai:editor"
import volume "mirai:engine/volume"
import "mirai:ui"
import fog "plugins:fog/runtime"

@(storage)
Fog_Cards :: struct {provider:editor.Card_Provider}

fog_cards_default :: proc() -> (cards:Fog_Cards) {
    // Layers of mist drifting across.
    cards.provider.cards[0]={
        recipe="fog",group="Logic",color={200,214,240,255},component=fog.Fog_Volume,
        drawing=ui.icon_drawing(
            ui.icon_part(.Line,{{-6.5,-3.5},{-2.5,-4.6},{1.5,-3.5},{5.5,-4.6}}),
            ui.icon_part(.Line,{{-5.5,0.5},{-1.5,-0.6},{2.5,0.5},{6.5,-0.6}}),
            ui.icon_part(.Line,{{-6.5,4.5},{-2.5,3.4},{1.5,4.5},{5.5,3.4}}),
        ),
    }
    return
}

@(storage)
Fog_Components :: struct {provider:editor.Component_Provider}

FOG_COMPONENTS_DEFAULT :: Fog_Components{provider={added=fog_companion}}

// A Fog_Volume fills the Volume of its entity: one given to an entity without a Volume brings a box.
@(private)
fog_companion :: proc(s:^editor.Session,e:core.Entity,t:^core.Table_Info) {
    if t==nil || t.type!=fog.Fog_Volume {return}
    if _,held:=editor.entity_given(editor.editing_world(s),e,volume.Volume);held {return}
    box:=volume.VOLUME_DEFAULT
    editor.component_add(s,e,editor.component_table(s,"Volume"),&box)
}
