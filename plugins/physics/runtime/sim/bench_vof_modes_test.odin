#+build windows
package mirai_physics

import cmath "core:math"
import "core:fmt"
import "core:testing"
import "core:time"

// The share of each pass of a step of a volume of fluid on the CPU, by mode: Cpu (float Minimal) and the twin of
// Gpu_Synced (fixed point, no device). bench_vof's beaker (16 cm across, 12 cm of water, shaken at about its
// frequency) at 16, 24 and 32 cells on one thread, sampled with platform/sampler.odin as bench_candidates_vof is: a
// sample goes to the pass whose source lines hold the instruction that ran, or a procedure inlined into it (the
// rest is "other": the substep's bookkeeping, what the sampler cannot name). Build with -debug for the lines:
// mirai test plugins/physics/runtime/sim bench_vof_modes --no-gpu --release -debug -define:PHYSICS_BENCH=true
@(test)
bench_vof_modes :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    vof:=#load("fluid_vof.odin",string)
    fixed:=#load("fluid_vof_fixed.odin",string)
    Mode_Passes :: struct {mode:Vof_Mode,passes:[]Candidate}
    modes:=[]Mode_Passes{
        {.Cpu,{
            candidate("plan: vof_fastest","fluid_vof.odin",vof,"vof_fastest"),
            candidate("velocities: vof_predict","fluid_vof.odin",vof,"vof_predict"),
            candidate("kinds: vof_kinds","fluid_vof.odin",vof,"vof_kinds"),
            candidate("pressure: vof_relax_pressure","fluid_vof.odin",vof,"vof_relax_pressure"),
            candidate("surface: vof_surface","fluid_vof.odin",vof,"vof_surface"),
            candidate("F across: vof_flux_across","fluid_vof.odin",vof,"vof_flux_across"),
            candidate("F up: vof_flux_up","fluid_vof.odin",vof,"vof_flux_up"),
            candidate("F, a face: vof_through","fluid_vof.odin",vof,"vof_through"),
            candidate("substeps' rest: vof_substeps","fluid_vof.odin",vof,"vof_substeps"),
            candidate("settle: vof_settle","fluid_vof.odin",vof,"vof_settle"),
            candidate("settle: vof_pour","fluid_vof.odin",vof,"vof_pour"),
            candidate("settle: vof_pour_plan","fluid_vof.odin",vof,"vof_pour_plan"),
            candidate("settle: vof_walls_met","fluid_vof.odin",vof,"vof_walls_met"),
        }},
        {.Gpu_Synced,{
            candidate("plan and to fixed: vof_fixed_job","fluid_vof_fixed.odin",fixed,"vof_fixed_job"),
            candidate("plan: vof_fastest","fluid_vof.odin",vof,"vof_fastest"),
            candidate("velocities: vof_q_predict","fluid_vof_fixed.odin",fixed,"vof_q_predict"),
            candidate("pressure: vof_q_relax","fluid_vof_fixed.odin",fixed,"vof_q_relax"),
            candidate("surface: vof_q_surface","fluid_vof_fixed.odin",fixed,"vof_q_surface"),
            candidate("F: vof_q_flux","fluid_vof_fixed.odin",fixed,"vof_q_flux"),
            candidate("F, a face: vof_q_through","fluid_vof_fixed.odin",fixed,"vof_q_through"),
            candidate("twin's loops: vof_device_twin","fluid_vof_fixed.odin",fixed,"vof_device_twin"),
            candidate("back to float: vof_step_fixed","fluid_vof_fixed.odin",fixed,"vof_step_fixed"),
            candidate("settle: vof_settle","fluid_vof.odin",vof,"vof_settle"),
            candidate("settle: vof_pour","fluid_vof.odin",vof,"vof_pour"),
            candidate("settle: vof_pour_plan","fluid_vof.odin",vof,"vof_pour_plan"),
            candidate("settle: vof_walls_met","fluid_vof.odin",vof,"vof_walls_met"),
        }},
    }
    for m in modes {for c in m.passes {testing.expectf(t,c.first>0 && c.last>c.first,"%s: lines %d-%d",c.label,c.first,c.last)}}
    STEPS::120
    for m in modes {for cells in ([]u32{16,24,32}) {
        w:=new(World)
        defer free(w)
        if !testing.expect(t,candidate_vof_world(w)) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        points:[FLUID_PATH_POINTS]Path_Point
        points[0].position,points[1].position={0.08,0,0},{0.08,0.2,0}
        desc:=Fluid_Desc{shape=.Vessel,density=1000,volume=PI*0.08*0.08*0.12,motion=.Vof,cells=cells,form=.Minimal,mode=m.mode}
        fluid:=fluid_create(w,desc,points[:2])
        sampling:Candidate_Sampling
        if !testing.expect(t,candidate_start(&sampling)) {return}
        total:=f64(0)
        for step in 0..<STEPS {
            desc.position.x=0.01*f32(cmath.sin(f64(step)*0.25))
            fluid_set(w,fluid,desc,points[:2])
            lap:=time.tick_now()
            fluid_sloshes_step(w,1.0/60)
            total+=time.duration_milliseconds(time.tick_since(lap))
        }
        fmt.printfln("BENCH modes VOF %v %d cells: the step %.2f ms on average, %.1f substeps a step",m.mode,cells,total/STEPS,f64(w.stats.vof_substeps)/STEPS)
        hits:=make([]int,len(m.passes))
        defer delete(hits)
        inside:=candidate_stop(&sampling,m.passes,hits)
        named:=0
        for c,i in m.passes {
            share:=f64(hits[i])/f64(max(inside,1))
            named+=hits[i]
            fmt.printfln("  PASS %v %d %-36s %5.1f %%  %7.2f ms a step",m.mode,cells,c.label,100*share,share*total/STEPS)
        }
        fmt.printfln("  PASS %v %d %-36s %5.1f %%  of %d samples",m.mode,cells,"other",100*f64(inside-named)/f64(max(inside,1)),inside)
    }}
}
