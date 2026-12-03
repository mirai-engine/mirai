package game

import "mirai:core"
import "mirai:engine/gui"
import render "mirai:engine/render"
import inp "mirai:engine/input"
import phys "plugins:physics/runtime"
import water "plugins:water/runtime"

// The oceanography lab of the demo: L (Action.Water_Lab) shows assets/raft_oceanography/water_lab.ui over the
// game, a screen on an entity named WATER_LAB whose UI_Screen.entity is the sea it shows (each raft_oceanography
// scene has one). Its controls show the Fluid_Waves and Water of the sea and the Water_Settings of the world,
// and change every method of the water to set them while playing: the surface (Gerstner, Fourier), the
// spectrum, the spreading, the swell, the ripples and their operator, the storm (the share of the wind's sea,
// choppiness), the light (each quality setting of Water_Settings, the Atlas term).
// A control is named as the field it writes. A scene without the entity has no lab and pays nothing for it. The
// game writes the screen and its Hidden here, as it writes those of its other screens.

WATER_LAB :: "Water lab"
WATER_LAB_ATLAS :: [4]f32{1,1,0.5,1} // k1 to k4 of the Atlas term, as the sample scene of its repository

// What the water lab keeps of the sea it shows: whether its Atlas term is on, which its checkbox shows, and
// the strengths that turning it on gives: those of the scene, or WATER_LAB_ATLAS where it has none.
@(storage)
Water_Lab_State :: struct {
    sea:core.Entity,
    atlas:bool,
    strengths:[4]f32,
}

@(step="fixed",stage="react")
water_lab :: proc(
    screens:^core.Table(gui.UI_Screen),hidden:^core.Table(render.Hidden),names:^core.Table(core.Name,.Read),
    waves:^core.Table(phys.Fluid_Waves),seas:^core.Table(water.Water),settings:^water.Water_Settings,
    ui_events:core.Ref(gui.UI_Events),actions:inp.Input_Of(Action),interface:^gui.Gui,state:^Water_Lab_State,
) {
    lab:=core.entity_named(names,WATER_LAB)
    screen,found:=core.get(screens,lab)
    if !found {return}
    // A lab placed apart from any sea (its recipe) shows the first one.
    if !core.has(waves,screen.entity) && core.count(waves)>0 {
        screen.entity=core.entity_at(waves,0)
        core.edit(screens,lab).entity=screen.entity
    }
    events:=ui_events
    if inp.pressed(actions,.Water_Lab) {render.set_hidden(hidden,lab,!core.has(hidden,lab))}
    if gui.back(events,lab) || gui.clicked(events,lab,"close",interface) {render.set_hidden(hidden,lab,true)}

    if sea:=core.edit(waves,screen.entity);sea!=nil {
        if v,ok:=gui.changed_value(events,lab,"model");ok {sea.model=phys.Wave_Model(clamp(int(v),0,len(phys.Wave_Model)-1))}
        if v,ok:=gui.changed_value(events,lab,"spectrum");ok {water_lab_spectrum(sea,v)}
        if v,ok:=gui.changed_value(events,lab,"spreading");ok {sea.spreading=phys.Wave_Spreading(clamp(int(v),0,len(phys.Wave_Spreading)-1))}
        if v,ok:=gui.changed_value(events,lab,"swell");ok {sea.swell=f32(clamp(v,0,1))}
        if v,ok:=gui.changed_value(events,lab,"spread_blend");ok {sea.spread_blend=f32(clamp(v,0,1))}
        if v,ok:=gui.changed_value(events,lab,"choppiness");ok {sea.choppiness=f32(clamp(v,-4,4))}
        if v,ok:=gui.changed_value(events,lab,"wind");ok {sea.wind=f32(clamp(v,0,2))}
        if v,ok:=gui.changed_value(events,lab,"depth");ok {sea.depth=f32(max(v,0))}
        if v,ok:=gui.changed_value(events,lab,"fetch");ok {sea.fetch=f32(max(v,1))}
        // Ripples: cells of 0 none, from sim.RIPPLE_FINEST on a grid; by the exact operator or the appendix's kernel.
        if v,ok:=gui.changed_value(events,lab,"ripple_cell");ok {sea.ripple_cell=v<f64(phys.RIPPLE_FINEST)?0:min(f32(v),phys.RIPPLE_COARSEST)}
        if v,ok:=gui.changed_value(events,lab,"ripple_operator");ok {sea.ripple_operator=phys.Ripple_Operator(clamp(int(v),0,len(phys.Ripple_Operator)-1))}
        // What runs the FFTs and the kernel: the engine's loops, SIMD with their bits, SIMD in fixed point.
        if v,ok:=gui.changed_value(events,lab,"simd");ok {sea.simd=phys.Wave_Simd(clamp(int(v),0,len(phys.Wave_Simd)-1))}
    }
    if sea:=core.edit(seas,screen.entity);sea!=nil {
        if state.sea!=screen.entity {
            state.sea,state.atlas,state.strengths=screen.entity,sea.atlas!={},sea.atlas!={}?sea.atlas:WATER_LAB_ATLAS
        }
        if on,ok:=gui.changed(events,lab,"atlas",interface);ok {
            state.atlas=on
            sea.atlas=on?state.strengths:{}
        }
    }
    switches:=[?]struct{name:string,field:^bool}{
        {"caustics_sharp",&settings.caustics_sharp},{"shafts_unpatterned",&settings.shafts_unpatterned},
        {"light_unrippled",&settings.light_unrippled},
    }
    for s in switches {
        if on,ok:=gui.changed(events,lab,s.name,interface);ok {s.field^=on}
    }
}

// The spectrum a control chose (its index), each at its own scale: A of Phillips is of its patch (its default);
// 1 is the sea the wind raises of the others. A change between two of the others keeps A.
water_lab_spectrum :: proc "contextless" (sea:^phys.Fluid_Waves,value:f64) {
    was:=sea.spectrum
    sea.spectrum=phys.Wave_Spectrum(clamp(int(value),0,len(phys.Wave_Spectrum)-1))
    if (was==.Phillips)!=(sea.spectrum==.Phillips) {sea.amplitude=sea.spectrum==.Phillips?phys.FLUID_WAVES_DEFAULT.amplitude:1}
}
