package game

import "mirai:core"
import "mirai:engine/gui"
import render "mirai:engine/render"
import inp "mirai:engine/input"
import media "plugins:fluid_media/runtime"
import phys "plugins:physics/runtime"

// The panel of the gallery of fluids: G (Action.Gallery_Panel) shows assets/fluid_gallery/gallery_panel.ui over the
// game, a screen on the entity GALLERY_PANEL. Its station list picks the fluid it shows (UI_Screen.entity, one of
// GALLERY_PANEL_FLUIDS): the temperature and humidity of its Fluid_Substance, which it sets, and the properties
// fluid_media finds there. Its motion goes to the vessels of the shaking table (the Slosh_Station of
// GALLERY_SHAKING), its form, forces, mode and cells to every vessel that moves as a volume of fluid; its sound controls bind the
// settings of the mixer and of the acoustics. Its costs are those of moving the liquids of the vessels, over GALLERY_COST_WINDOW.
// A scene without the entity has no panel and pays nothing for it.

GALLERY_PANEL :: "Gallery panel"
GALLERY_SHAKING :: "Shaking table label"
GALLERY_DAM :: "Dam break tank fluid"        // OpenFOAM's damBreak tank, a box with a gate
GALLERY_TANK :: "Rolling tank"               // sloshingTank2D's tank, rolled by its Gallery_Roller
GALLERY_TANK_FLUID :: "Rolling tank fluid"

Gallery_Gate :: enum i32 {Held, Lifted} // the dam break tank's gate: held, the column stands; lifted, the dam breaks
Gallery_Roll :: enum i32 {Still, Rolling} // the rolling tank: upright, or rolled by its Gallery_Roller
GALLERY_COST_WINDOW :: f32(1) // s of play a figure of cost is averaged over

// The fluids the station list names, in its order: entities of the gallery's scene.
GALLERY_PANEL_FLUIDS :: [?]string{
    "Water fluid","Wine base fluid","Glycerol fluid","Mercury fluid","Solder fluid","Aluminium fluid","Iron fluid",
    "Sulfur hexafluoride fluid","Carbon dioxide gas","Sulfur hexafluoride pit gas",
}

// What the panel shows and keeps: the choices it applies, and the costs of the last window.
@(storage)
Gallery_Panel_State :: struct {
    motion:phys.Fluid_Motion, // of the vessels of the shaking table
    form:phys.Vof_Form,       // of every vessel that moves as a volume of fluid
    forces:phys.Vof_Forces,   // of those: past gravity, their viscosity and surface tension
    mode:phys.Vof_Mode,       // of those: where they step, the CPU or the GPU (drawn only, or synced into the world)
    passes:phys.Vof_Passes,   // of those of the form Minimal: their pressure's passes, by mode, until solved or all 30
    cells:i32,                // across those
    pour_form:phys.Pour_Form, // of the vessels poured into: Source, or Stream with its momentum and drops
    dam_motion:phys.Fluid_Motion, // of the dam break tank
    gate:Gallery_Gate,        // of the dam break tank
    tank_motion:phys.Fluid_Motion, // of the rolling tank
    roll:Gallery_Roll,        // of the rolling tank
    ms:f32,                   // of wall time a step of the vessels' motion took, over the last window
    substeps:f32,             // of the volumes of fluid of the world, a step
    solver:f32,               // steps of their pressure's solver a substep: passes (Minimal) or conjugate gradients
    dropped:i32,              // steps a volume of fluid left unfinished in the last window
    device:f32,               // % of the steps of Gpu_Synced volumes of fluid the GPU took in the last window (the rest, the CPU's twin)
    from:phys.Fluid_Costs,    // the costs at the start of the window
    time:f32,                 // s of play into the window
    ready:bool,               // its choices were read from the scene
}

@(step="fixed",stage="react")
gallery_panel :: proc(
    screens:^core.Table(gui.UI_Screen),hidden:^core.Table(render.Hidden),names:^core.Table(core.Name,.Read),rollers:^core.Table(Gallery_Roller),
    vessels:^core.Table(phys.Fluid_Vessel),substances:^core.Table(media.Fluid_Substance),
    stations:^core.Table(Slosh_Station,.Read),physics:core.Ref(phys.Physics_State),time:core.Time,
    ui_events:core.Ref(gui.UI_Events),actions:inp.Input_Of(Action),interface:^gui.Gui,state:^Gallery_Panel_State,
) {
    panel:=core.entity_named(names,GALLERY_PANEL)
    screen,found:=core.get(screens,panel)
    if !found {return}
    shaking,_:=core.get(stations,core.entity_named(names,GALLERY_SHAKING))
    if !state.ready {
        state.ready=true
        state.cells=16
        for e in shaking.fluids {
            if v,has:=core.get(vessels,e);has {state.motion=v.motion;break}
        }
        for row in 0..<core.count(vessels) {
            if v:=core.at(vessels,row);v.motion==.Vof {state.form,state.forces,state.mode,state.passes,state.cells=v.form,v.forces,v.mode,v.passes,v.cells!=0?i32(v.cells):24;break}
        }
        for row in 0..<core.count(vessels) {
            if v:=core.at(vessels,row);v.pour>0 {state.pour_form=v.pour_form;break}
        }
        if v,has:=core.get(vessels,core.entity_named(names,GALLERY_DAM));has {state.dam_motion,state.gate=v.motion,v.gate_open?.Lifted:.Held}
        if v,has:=core.get(vessels,core.entity_named(names,GALLERY_TANK_FLUID));has {state.tank_motion=v.motion}
        if r,has:=core.get(rollers,core.entity_named(names,GALLERY_TANK));has {state.roll=r.on?.Rolling:.Still}
    }
    events:=ui_events
    if inp.pressed(actions,.Gallery_Panel) {render.set_hidden(hidden,panel,!core.has(hidden,panel))}
    _,closed:=gui.ui_event(events,panel,"close",.Clicked,time.resimulating?nil:interface)
    if gui.back(events,panel) || closed {render.set_hidden(hidden,panel,true)}

    if change,ok:=gui.ui_event(events,panel,"station",.Changed);ok {v:=change.value;
        names_of:=GALLERY_PANEL_FLUIDS
        if fluid:=core.entity_named(names,names_of[clamp(int(v),0,len(names_of)-1)]);fluid!=core.NONE {
            core.edit(screens,panel).entity=fluid
        }
    }
    if change,ok:=gui.ui_event(events,panel,"temperature",.Changed);ok {v:=change.value;
        if s:=core.edit(substances,screen.entity);s!=nil {s.temperature=f32(max(v,1))}
    }
    if change,ok:=gui.ui_event(events,panel,"humidity",.Changed);ok {v:=change.value;
        if s:=core.edit(substances,screen.entity);s!=nil {s.humidity=f32(clamp(v,0,100))}
    }
    if change,ok:=gui.ui_event(events,panel,"motion",.Changed);ok {v:=change.value;
        state.motion=phys.Fluid_Motion(clamp(int(v),0,len(phys.Fluid_Motion)-1))
        for e in shaking.fluids {
            if vessel:=core.edit(vessels,e);vessel!=nil {
                vessel.motion=state.motion
                if state.motion==.Vof {vessel.form,vessel.forces,vessel.mode,vessel.passes,vessel.cells=state.form,state.forces,state.mode,state.passes,u32(state.cells)}
            }
        }
    }
    if change,ok:=gui.ui_event(events,panel,"pour_form",.Changed);ok {v:=change.value;
        state.pour_form=phys.Pour_Form(clamp(int(v),0,len(phys.Pour_Form)-1))
        for row in 0..<core.count(vessels) {
            if core.at(vessels,row).pour>0 {core.edit_at(vessels,row).pour_form=state.pour_form}
        }
    }
    // The tanks of OpenFOAM's cases: how each moves, the dam's gate and the tank's roll.
    if change,ok:=gui.ui_event(events,panel,"dam_motion",.Changed);ok {v:=change.value;
        state.dam_motion=phys.Fluid_Motion(clamp(int(v),0,len(phys.Fluid_Motion)-1))
        if vessel:=core.edit(vessels,core.entity_named(names,GALLERY_DAM));vessel!=nil {
            vessel.motion=state.dam_motion
            if state.dam_motion==.Vof {vessel.form,vessel.forces,vessel.mode,vessel.passes,vessel.cells=state.form,state.forces,state.mode,state.passes,u32(state.cells)}
        }
    }
    if change,ok:=gui.ui_event(events,panel,"gate",.Changed);ok {v:=change.value;
        state.gate=Gallery_Gate(clamp(int(v),0,1))
        if vessel:=core.edit(vessels,core.entity_named(names,GALLERY_DAM));vessel!=nil {vessel.gate_open=state.gate==.Lifted}
    }
    if change,ok:=gui.ui_event(events,panel,"tank_motion",.Changed);ok {v:=change.value;
        state.tank_motion=phys.Fluid_Motion(clamp(int(v),0,len(phys.Fluid_Motion)-1))
        if vessel:=core.edit(vessels,core.entity_named(names,GALLERY_TANK_FLUID));vessel!=nil {
            vessel.motion=state.tank_motion
            if state.tank_motion==.Vof {vessel.form,vessel.forces,vessel.mode,vessel.passes,vessel.cells=state.form,state.forces,state.mode,state.passes,u32(state.cells)}
        }
    }
    if change,ok:=gui.ui_event(events,panel,"roll",.Changed);ok {v:=change.value;
        state.roll=Gallery_Roll(clamp(int(v),0,1))
        if roller:=core.edit(rollers,core.entity_named(names,GALLERY_TANK));roller!=nil {roller.on=state.roll==.Rolling}
    }
    vof_changed:=false
    if change,ok:=gui.ui_event(events,panel,"form",.Changed);ok {v:=change.value;
        state.form=phys.Vof_Form(clamp(int(v),0,len(phys.Vof_Form)-1))
        vof_changed=true
    }
    if change,ok:=gui.ui_event(events,panel,"forces",.Changed);ok {v:=change.value;
        state.forces=phys.Vof_Forces(clamp(int(v),0,len(phys.Vof_Forces)-1))
        vof_changed=true
    }
    if change,ok:=gui.ui_event(events,panel,"mode",.Changed);ok {v:=change.value;
        state.mode=phys.Vof_Mode(clamp(int(v),0,len(phys.Vof_Mode)-1))
        vof_changed=true
    }
    if change,ok:=gui.ui_event(events,panel,"passes",.Changed);ok {v:=change.value;
        state.passes=phys.Vof_Passes(clamp(int(v),0,len(phys.Vof_Passes)-1))
        vof_changed=true
    }
    if change,ok:=gui.ui_event(events,panel,"cells",.Changed);ok {v:=change.value;
        state.cells=i32(clamp(v,8,32))
        vof_changed=true
    }
    if vof_changed {
        for row in 0..<core.count(vessels) {
            if core.at(vessels,row).motion!=.Vof {continue}
            vessel:=core.edit_at(vessels,row)
            vessel.form,vessel.forces,vessel.mode,vessel.passes,vessel.cells=state.form,state.forces,state.mode,state.passes,u32(state.cells)
        }
    }
    if now,ok:=phys.fluid_costs(physics);ok && time.playing && time.dt>0 {gallery_costs(state,now,time.dt)}
}

// Gathers the costs of moving the vessels' liquids; at the end of each window, its averages.
gallery_costs :: proc "contextless" (state:^Gallery_Panel_State,now:phys.Fluid_Costs,dt:f32) {
    if state.time==0 {state.from=now}
    state.time+=dt
    if state.time<GALLERY_COST_WINDOW {return}
    steps:=now.steps-state.from.steps
    if steps>0 {
        substeps:=now.vof_substeps-state.from.vof_substeps
        solver:=(now.vof_krylov-state.from.vof_krylov)+(now.vof_passes-state.from.vof_passes)
        state.ms=f32((now.seconds-state.from.seconds)*1000/f64(steps))
        state.substeps=f32(substeps)/f32(steps)
        state.solver=substeps>0?f32(solver)/f32(substeps):0
        state.dropped=i32(now.vof_dropped-state.from.vof_dropped)
        synced:=(now.vof_device_steps-state.from.vof_device_steps)+(now.vof_twin_steps-state.from.vof_twin_steps)
        state.device=synced>0?100*f32(now.vof_device_steps-state.from.vof_device_steps)/f32(synced):0
    }
    state.from,state.time=now,0
}
