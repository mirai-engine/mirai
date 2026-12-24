package game

import "core:testing"
import phys "plugins:physics/runtime"

// The panel's costs are those of a whole window of play: the wall time a step of the vessels took and the work of
// their volumes of fluid, averaged over the steps of the window, and the share of the synced steps the GPU took;
// nothing until a window has passed.
@(test)
the_gallery_panel_averages_the_costs_of_a_window :: proc(t:^testing.T) {
    state:Gallery_Panel_State
    start:=phys.Fluid_Costs{steps=100,seconds=1,vof_substeps=400,vof_passes=4000}
    gallery_costs(&state,start,0.5)
    testing.expect_value(t,state.ms,0)
    // 60 steps in the second, 0.12 s of them, 240 substeps of 5 passes and 1 conjugate gradient each.
    later:=phys.Fluid_Costs{steps=160,seconds=1.12,vof_substeps=640,vof_passes=4000+1200,vof_krylov=240,vof_dropped=3,vof_device_steps=45,vof_twin_steps=15}
    gallery_costs(&state,later,0.5)
    testing.expectf(t,abs(state.ms-2)<1e-4,"%v ms a step",state.ms)
    testing.expectf(t,abs(state.substeps-4)<1e-6,"%v substeps a step",state.substeps)
    testing.expectf(t,abs(state.solver-6)<1e-6,"%v solver steps a substep",state.solver)
    testing.expect_value(t,state.dropped,3)
    testing.expectf(t,abs(state.device-75)<1e-4,"%v %% of the synced steps on the GPU",state.device)
    // The next window starts from there.
    testing.expect_value(t,state.from,later)
    testing.expect_value(t,state.time,0)
}
