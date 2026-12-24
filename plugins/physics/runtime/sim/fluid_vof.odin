package mirai_physics

import cmath "core:math"
import math "mirai:std/math"
import "core:mem"
import "mirai:std/base"

// The liquid of a vessel as a volume of fluid (Fluid_Motion.Vof): the incompressible Euler equations on a MAC grid
// of cubic cells (Hirt & Nichols 1981, J. Comput. Phys. 39:201, fig. 2: u, v, w on the faces, p and the fraction of
// fluid F in the middle), `cells` across the widest circle of the vessel (Fluid_Desc.cells: VOF_CELLS_LEAST to
// VOF_CELLS) and up to its rim (at most VOF_HEIGHT), stepped as SOLA-VOF does (section IV.A):
//
// 1. the velocities moved explicitly by their advection, gravity and the push of the vessel (eq. 6), the advection
//    by eq. 9 on a uniform mesh, FUX = u (DUL + DUR + alpha sgn(u) (DUL - DUR)) / 2, with alpha 1.3 times the
//    largest Courant number of the substep (the rule of thumb of section IV.F), at most 1: donor cell;
// 2. the pressure of each cell at least half full changed until it neither draws in nor forces out fluid (section
//    IV.C), from the last step's pressures, hydrostatic when the grid is filled (the projection of Chorin 1968):
//    Minimal by Gauss-Seidel over the cells, red then black, VOF_ITERATIONS passes over-relaxed by VOF_OMEGA;
//    Complete and Bounded to a tolerance, by conjugate gradients preconditioned by multigrid (fluid_vof_multigrid.odin). A cell
//    less than half full is at the pressure of the surface, 0, which the faces toward it take at the surface
//    itself, found from F (vof_reach): the paper's interpolation of the pressure of a surface cell (section IV.C) at
//    each face. The faces from such a cell toward empty ones take what continuity asks (vof_surface);
// 3. F moved through each face by the donor-acceptor flux of eq. 11, dF = MIN(F_AD |V| + CF, F_D dx),
//    CF = MAX((1 - F_AD) |V| - (1 - F_D) dx, 0), the acceptor's F where the surface moves along its normal or the
//    acceptor or the cell upstream of the donor is empty, else the donor's (section IV.D.1); then F cut back into
//    [0, 1] (section IV.D.2, Stats.vof_clipped counts the volume that moves).
//
// Substeps of a third of the time a cell takes to cross (section IV.F), of a quarter of the time gravity takes to
// drop the liquid across a cell, sqrt(2 dx / g), since it moves the surface explicitly (a declared limit), and
// within g d dt^2 < dx^2 (Harlow & Welch 1965). Walls are the cells under the bottom of the vessel or outside its
// widest circle, and the lid over the grid: no flow through them, free slip along them. Viscosity and surface
// tension as Vof_Forces asks (fluid_vof_forces.odin): none by default, the viscous term implicitly, and the
// continuum surface force of Brackbill et al. 1992, between steps 1 and 2. The liquid in each column is the height of the sheet of the vessel
// (fluid_shallow.odin), which the queries of the surface and the drawing read: a sheet of columns, so what breaks
// off and flies is drawn under where it is. At most VOF_GRIDS vessels a world steps as a volume of fluid; another
// moves as Shallow.

// How much of the method a volume of fluid takes (Fluid_Desc.form): Minimal relaxes the pressure a fixed number of
// Gauss-Seidel passes, which leaves some of it unsolved; Complete solves it to a tolerance by conjugate gradients
// preconditioned by multigrid (fluid_vof_multigrid.odin); Bounded does too, and moves F by the flux-corrected
// transport of Zalesak 1979 (fluid_vof_bounded.odin), which keeps it in [0, 1] without cutting it back.
// bench_vof_forces, the gallery's beaker of water at 16 cells shaken 4 s: Minimal 18 ms a step, 10 % of its water
// lost to the unsolved pressure (13 % of it cut back into [0, 1]); Complete 21 ms, +0.8 % (2 %); Bounded 39 ms,
// +0.5 % (0.001 %), its films kept and so more substeps.
Vof_Form :: enum u32 {Minimal, Complete, Bounded}

// Where a volume of fluid steps (Fluid_Desc.mode): Cpu, the forms above on the jobs of the world, part of its state
// (snapshots, hashes, rollback) with the same bits on every machine. Gpu_View on the GPU in float, in the frames of
// the water plugin, drawn from there: outside the state, its grid here held at rest for the queries (vof_view).
// Gpu_Synced in fixed point (fluid_vof_fixed.odin) on a device inside the step, read back into the grid: state
// again, the same bits as its twin on the CPU, which steps it where no device does. Both Gpu modes step Minimal's
// method, whatever the form, with no Vof_Forces (declared: the forms and forces stay on the CPU).
Vof_Mode :: enum u32 {Cpu, Gpu_View, Gpu_Synced}

// How far Minimal relaxes its pressure in a substep (Fluid_Desc.passes), in every mode: Until_Solved stops after the
// pass in which no cell draws in or forces out more than VOF_SOLVED, All runs the VOF_ITERATIONS passes. The test is
// a largest value, the same whatever order its cells are in: in fixed point the device and its twin stop after the
// same pass, with the same bits. By_Mode, the default, is the faster of them as measured in each mode (vof_passes):
// All for Gpu_View, whose skipped passes keep the barrier of their indirect dispatches and whose atomics cost more
// than they save (still water 7.4-8.4 ms of GPU a frame with All against 10.8-12.7 until solved, a splash the
// same); Until_Solved for Cpu and Gpu_Synced (synced still water 13.4 -> 7.9 ms a step at 16 cells).
Vof_Passes :: enum u32 {By_Mode, Until_Solved, All}

// The passes a grid runs: its choice, or By_Mode's for its mode.
vof_passes :: proc "contextless" (passes:Vof_Passes,mode:Vof_Mode) -> Vof_Passes {
    if passes!=.By_Mode {return passes}
    return mode==.Gpu_View?.All:.Until_Solved
}

VOF_CELLS :: 32         // most cells across
VOF_CELLS_LEAST :: 8
VOF_CELLS_DEFAULT :: 24
VOF_HEIGHT :: 64        // most cells up
VOF_GRIDS :: 4

// The liquid of a volume of fluid that landed in its last step: drops and films that fell free across a cell at
// least and met the liquid under them (vof_flux_across). m3, the mean speed down, and where on average, x and z
// from the axis of the vessel.
Vof_Landing :: struct {
    volume:f32,
    speed:f32,
    at:[2]f32,
}
@(private) VOF_ITERATIONS :: 30
VOF_SOLVED :: f32(1e-5) // m/s out of a cell (its divergence times dx) under which Minimal's passes stop
@(private) VOF_OMEGA :: f32(1.7)
@(private) VOF_SUBSTEPS :: 16 // most substeps of one step; past them the rest of the step is dropped (Stats.vof_dropped)
@(private) VOF_EMPTY :: f32(1e-4) // a cell with less F is empty
@(private) VOF_QUIET :: f32(1e-5) // m/s
@(private) VOF_NEAREST :: f32(0.1)
// of a cell: the closest the surface is taken to the middle of a cell (vof_reach)

@(private) VOF_U :: (VOF_CELLS+1)*VOF_HEIGHT*VOF_CELLS
@(private) VOF_V :: VOF_CELLS*(VOF_HEIGHT+1)*VOF_CELLS
@(private) VOF_C :: VOF_CELLS*VOF_HEIGHT*VOF_CELLS

// The volume of fluid of a vessel. Plain data, copied by snapshots, hashed: no padding.
Vof_Grid :: struct {
    u:[VOF_U]f32, // m/s on the faces x = const, (i, j, k) at (n + 1) by m by n
    v:[VOF_V]f32, // on the faces y = const, n by (m + 1) by n
    w:[VOF_U]f32, // on the faces z = const, n by m by (n + 1), k slowest as u is, so a row of i is contiguous
    p:[VOF_C]f32, // Pa over the density (m2/s2) in the middle of each cell
    f:[VOF_C]f32, // the fraction of fluid of each cell
    solid:[VOF_C]u8,
    n,m:u32,      // cells across and up
    cell:f32,     // m of a side of a cell
    half:f32,     // m from the axis to an edge
    owner:u32,    // the fluid slot that has it, plus 1; 0 free
    form:Vof_Form,
    forces:Vof_Forces,
    mode:Vof_Mode,
    passes:Vof_Passes,
    made:u32,     // times a grid was made again in this place (filled at rest, a gate lifted): a copy elsewhere takes it again
}

// What a step of a grid works in, made with the grids in a world that steps: the fields of before a substep and
// which cells take part in the pressure.
@(private)
Vof_Scratch :: struct {
    u,w:[VOF_U]f32,
    v:[VOF_V]f32,
    f:[VOF_C]f32,
    kind:[VOF_C]u8, // 1 a cell at least half full, whose pressure is solved
    list:[VOF_C]i32, // those cells, the red ones (i + j + k even) first
    reds,fluid:int,
    weights:[VOF_C][6]f32, // of each such cell, how much each side moves with its pressure (0 a wall)
    total:[VOF_C]f32,
    x,r,d,ad:[VOF_C]f32, // the conjugate gradients of Complete: the solution, residual, direction and A of it
    residual:[VOF_C]f32, // of each fluid cell of a level of the multigrid, before it is summed into its coarse cell
    slabs:[VOF_CELLS]f32, // of each slab of k, the fastest velocity
    landed:[VOF_CELLS][4]f32, // of each slab of k in a substep, the liquid that landed: m3, and it times its speed, x and z
    imbalance:[VOF_C/VOF_GRAIN+1]f32, // of each block of VOF_GRAIN listed cells of a colour, the largest imbalance
    blocks:[VOF_C/VOF_BLOCK+1]f64, // of each block of VOF_BLOCK listed cells, a sum
    low:[VOF_C]f32,       // Complete's bounded transport (fluid_vof_bounded.odin): F after the low order step,
    anti:[3][VOF_C]f32,   // the antidiffusive flux of the face of each cell toward -x, -y and -z,
    into,away:[VOF_C]f32, // and of each cell the share of the antidiffusive flux that may come in and leave
}

// The work of a substep is split by the jobs of the world (world_parallel) into parts that write nothing another
// reads: slabs of k, ranges of a colour of the cells listed, blocks of VOF_BLOCK of them for sums. A sum adds its
// blocks in order, and F crosses the faces along z in two passes, of even k and of odd: so a step gives the same
// bits however the work is split, and with none.
@(private) VOF_BLOCK :: 256

@(private)
Vof_Job :: struct {
    w:^World,
    g:^Vof_Grid,
    sc:^Vof_Scratch,
    n,m,rows,from,count,parity:int,
    dx,step,alpha,gravity:f32,
    nu,tension:f32, // m2/s, the kinematic viscosity the Viscous term takes; m3/s2, sigma / rho the Capillary one does
    wetting:f32,    // cos of the contact angle the Capillary term holds at the walls
    fall:f32, // m/s down of liquid that fell free across a cell from rest, sqrt(2 g dx): over it, liquid landing lands
    push:[2]f32,
    body:proc "contextless" (job:^Vof_Job,first,last:int),
}

// Runs body over [0, count) in parts of at least `grain`, through the jobs of the world.
@(private)
vof_parallel :: proc(job:^Vof_Job,count,grain:int,body:proc "contextless" (job:^Vof_Job,first,last:int)) {
    job.body=body
    world_parallel(job.w,count,grain,job,proc(data:rawptr,first,last,worker:int) {
        job:=(^Vof_Job)(data)
        job.body(job,first,last)
    })
}

// Where a cell, a face x, a face y and a face z lie in their arrays (strides of the capacity).
@(private) vof_cell :: #force_inline proc "contextless" (i,j,k:int) -> int {return (k*VOF_HEIGHT+j)*VOF_CELLS+i}
@(private) vof_fu :: #force_inline proc "contextless" (i,j,k:int) -> int {return (k*VOF_HEIGHT+j)*(VOF_CELLS+1)+i}
@(private) vof_fv :: #force_inline proc "contextless" (i,j,k:int) -> int {return (k*(VOF_HEIGHT+1)+j)*VOF_CELLS+i}
@(private) vof_fw :: #force_inline proc "contextless" (i,j,k:int) -> int {return (k*VOF_HEIGHT+j)*VOF_CELLS+i}

// The memory of the volumes of fluid of a world: made with the first vessel that moves as one, never in a step;
// false without it, the world as it was.
@(private)
vofs_room :: proc(w:^World) -> bool {
    if w.fluid_vofs!=nil {return true}
    grids,e:=make([]Vof_Grid,VOF_GRIDS,w.allocator)
    scratch:^Vof_Scratch
    levels:^[VOF_LEVELS]Vof_Level
    fixed:^Vof_Fixed
    e1,e2,e3:=e,e,e
    if e==nil && !w.kept {
        scratch,e1=new(Vof_Scratch,w.allocator)
        levels,e2=new([VOF_LEVELS]Vof_Level,w.allocator)
        fixed,e3=new(Vof_Fixed,w.allocator)
    }
    if e!=nil || e1!=nil || e2!=nil || e3!=nil {
        delete(grids,w.allocator)
        free(scratch,w.allocator)
        free(levels,w.allocator)
        free(fixed,w.allocator)
        return false
    }
    w.fluid_vofs,w.vof_scratch,w.vof_levels,w.vof_fixed=grids,scratch,levels,fixed
    return true
}

@(private)
vofs_start :: proc(w:^World) {
    if w.vofed {return}
    // Zeroed in place: a grid is too large for a temporary on the stack.
    mem.zero_slice(w.fluid_vofs)
    w.vofed=true
    for k in 0..<base.chunks_of(int(w.fluid_high)) {stamp(w,.Fluids,i32(k*base.CHUNK))}
}

@(private)
vofs_free :: proc(w:^World) {
    delete(w.fluid_vofs,w.allocator)
    free(w.vof_scratch,w.allocator)
    free(w.vof_levels,w.allocator)
    free(w.vof_fixed,w.allocator)
    w.fluid_vofs,w.vof_scratch,w.vof_levels,w.vof_fixed=nil,nil,nil,nil
}

// The grid of the fluid of a slot, nil without one.
@(private)
fluid_vof :: #force_inline proc "contextless" (w:^World,index:i32) -> ^Vof_Grid {
    f:=&w.fluids[index]
    if f.motion!=.Vof || f.vof==0 || !w.vofed || int(f.vof)>len(w.fluid_vofs) {return nil}
    g:=&w.fluid_vofs[f.vof-1]
    return g.owner==u32(index)+1?g:nil
}

// What landed in the vessels of the last step, one entry for each kind where something did: the user data of its
// fluid, the landing and where it was in the world, on the level of the vessel. In a volume of fluid, the liquid
// it threw that fell back; in a vessel poured into, the air its stream took in (pour_stream), as volume, at the
// stream's speed, on its axis; in a sheet or a volume of fluid, the liquid that met a wall and the air a wave
// trapped against one (vessel_walls_met), on its axis. Returns how many it wrote.
fluid_landings :: proc "contextless" (w:^World,out:[]Fluid_Landing) -> (count:int) {
    for index in 0..<int(w.fluid_high) {
        if count>=len(out) {break}
        f:=&w.fluids[index]
        if f.generation&1==0 {continue}
        add :: #force_inline proc "contextless" (out:[]Fluid_Landing,count:^int,l:Fluid_Landing) {
            if count^<len(out) {out[count^]=l;count^+=1}
        }
        if f.entrained>0 {add(out,&count,{f.user_data,f.entrained,f.entrained_speed,f.position,.Air,f.entrained_radius,{}})}
        if f.impact>0 {add(out,&count,{f.user_data,f.impact_volume,f.impact,f.position,.Impact,0,{}})}
        if f.pocket_new>0 {
            // A pocket against the wall rings as the hemisphere of its volume, the wall its mirror.
            radius:=math.pow_det(3*f.pocket_new/(2*PI),1.0/3)
            add(out,&count,{f.user_data,f.pocket_new,f.impact,f.position,.Pocket,radius,{f.pocket_section,f.pocket_under,f.pocket_over}})
        }
        if count>=len(out) || !w.vofed || fluid_vof(w,i32(index))==nil {continue}
        landing:=w.vof_landings[f.vof-1]
        if !(landing.volume>0) {continue}
        add(out,&count,{f.user_data,landing.volume,landing.speed,{f.position.x+landing.at.x,f.position.y,f.position.z+landing.at.y},.Liquid,0,{}})
    }
    return
}

// What a landing is: liquid that fell back in, air a poured stream took in, liquid that met a wall, or air a wave
// trapped against one.
Landing_Kind :: enum u8 {Liquid, Air, Impact, Pocket}

Fluid_Landing :: struct {
    user_data:u64,
    volume:f32, // m3
    speed:f32,  // m/s down, on average; of an impact or a pocket, the liquid's toward the wall
    at:[3]f32,  // in the world, on the level of the vessel
    kind:Landing_Kind,
    radius:f32, // m: of a pour's air, the Hinze radius of its bubbles (pour_hinze); of a pocket, its hemisphere's; 0 unknown
    pocket:[3]f32, // of a pocket, as Topliss et al. take it: its semicircle's radius on the wall, d and h (Fluid.pocket_section, _under, _over)
}

// Gives the fluid of a slot a grid of `cells` across, filled at rest from its sheet up to its level: the grid it
// has, or a free one. A vessel whose rim is over VOF_HEIGHT rows of that many takes fewer, as many as reach it. False
// when every grid is taken or the rim is out of reach of VOF_CELLS_LEAST (the vessel then moves as its sheet does).
// A grid's chunk of the pool is that of its own index, which its writers stamp beside the fluid's (vof_stamp).
@(private)
vof_fill :: proc "contextless" (w:^World,index:i32,sheet:^Shallow_Grid,cells:u32,form:Vof_Form,forces:Vof_Forces,mode:Vof_Mode,passes:Vof_Passes,level,rim:f32) -> bool #no_bounds_check {
    gravity:=-w.gravity.y
    if !w.vofed {return false}
    f:=&w.fluids[index]
    n:=int(clamp(cells==0?VOF_CELLS_DEFAULT:cells,VOF_CELLS_LEAST,VOF_CELLS))
    if rim>0 {n=min(n,int(f32(VOF_HEIGHT)*2*sheet.half/rim))}
    if n<VOF_CELLS_LEAST {
        vof_release(w,index)
        return false
    }
    at:=-1
    if f.vof>0 && int(f.vof)<=len(w.fluid_vofs) && w.fluid_vofs[f.vof-1].owner==u32(index)+1 {at=int(f.vof)-1}
    for &g,i in w.fluid_vofs {
        if at>=0 {break}
        if g.owner==0 {at=i}
    }
    if at<0 {
        f.vof=0
        return false
    }
    g:=&w.fluid_vofs[at]
    dx:=2*sheet.half/f32(n)
    m:=clamp(int(cmath.ceil(rim/dx)),1,VOF_HEIGHT)
    made:=g.made
    mem.zero_item(g)
    g.n,g.m,g.cell,g.half,g.owner,g.form,g.forces,g.mode,g.made,g.passes=u32(n),u32(m),dx,sheet.half,u32(index)+1,form,forces,mode,made+1,passes
    f.vof=u32(at)+1
    vof_stamp(w,index)
    for k in 0..<n {
        for i in 0..<n {
            // The column of the sheet under the middle of this one.
            x,z:=-sheet.half+(f32(i)+0.5)*dx,-sheet.half+(f32(k)+0.5)*dx
            si:=clamp(int((x+sheet.half)/(2*sheet.half)*SHALLOW_CELLS),0,SHALLOW_CELLS-1)
            sk:=clamp(int((z+sheet.half)/(2*sheet.half)*SHALLOW_CELLS),0,SHALLOW_CELLS-1)
            wet:=sheet.wet[sk*SHALLOW_CELLS+si]!=0 && (f.box>0 || x*x+z*z<=sheet.half*sheet.half)
            // A closed gate walls off the whole column it stands in, however narrow the sheet's wall of it.
            if f.box>0 && f.gate!=0 && !f.gate_open && f.gate>=x-0.5*dx && f.gate<x+0.5*dx {wet=false}
            bottom:=shallow_cell_bottom(sheet,si,sk)
            // The liquid of the column as the sheet holds it: the level, or behind a gate the dam's, none in front.
            top:=sheet.h[sk*SHALLOW_CELLS+si]>0?sheet.h[sk*SHALLOW_CELLS+si]+bottom:0
            for j in 0..<m {
                c:=vof_cell(i,j,k)
                y:=(f32(j)+0.5)*dx
                if !wet || y<bottom {
                    g.solid[c]=1
                    continue
                }
                g.f[c]=clamp((top-f32(j)*dx)/dx,0,1)
                // At rest, the pressure of the column over it, which the next steps start from.
                g.p[c]=gravity*max(top-y,0)
            }
        }
    }
    return true
}

// Whether every velocity of a grid is under VOF_QUIET: then, in a vessel that stands, it is not stepped.
@(private)
vof_quiet :: proc "contextless" (g:^Vof_Grid) -> bool #no_bounds_check {
    for q in g.u {if abs(q)>VOF_QUIET {return false}}
    for q in g.v {if abs(q)>VOF_QUIET {return false}}
    for q in g.w {if abs(q)>VOF_QUIET {return false}}
    return true
}

// Lets go of the grid of the fluid of a slot.
@(private)
vof_release :: proc "contextless" (w:^World,index:i32) {
    f:=&w.fluids[index]
    if f.vof>0 && int(f.vof)<=len(w.fluid_vofs) && w.fluid_vofs[f.vof-1].owner==u32(index)+1 {
        vof_stamp(w,index)
        vof_clear(&w.fluid_vofs[f.vof-1])
    }
    f.vof=0
}

// A grid let go of: free, as it was made, but for the count of its makings.
@(private)
vof_clear :: proc "contextless" (g:^Vof_Grid) {
    made:=g.made
    mem.zero_item(g)
    g.made=made
}

// A write to the fluid of a slot and to its grid: the grids are entries of the pool of fluids of their own, 0 to
// VOF_GRIDS - 1, whose chunk is not the fluid's past the first.
@(private)
vof_stamp :: #force_inline proc "contextless" (w:^World,index:i32) {
    stamp(w,.Fluids,index)
    if v:=w.fluids[index].vof;v>0 {stamp(w,.Fluids,i32(v-1))}
}

// One step of the volume of fluid of a slot over dt, under gravity g with the vessel accelerating `push` across, as
// its mode says; then the height of the liquid of each column into its sheet.
@(private)
vof_step :: proc(w:^World,index:int,g:^Vof_Grid,sheet:^Shallow_Grid,push:[2]f32,gravity,dt:f32) #no_bounds_check {
    if w.vof_scratch==nil || !(g.cell>0) || !(gravity>0) {return}
    switch g.mode {
    case .Cpu: vof_substeps(w,index,g,push,gravity,dt)
    case .Gpu_View:
        vof_view(w,index,g,push,gravity,dt)
        return
    case .Gpu_Synced: vof_step_fixed(w,g,push,gravity,dt)
    }
    vof_settle(w,index,g,sheet,dt)
}

// The substeps of a step of a grid on the CPU, in float.
@(private)
vof_substeps :: proc(w:^World,index:int,g:^Vof_Grid,push:[2]f32,gravity,dt:f32) #no_bounds_check {
    n,m:=int(g.n),int(g.m)
    dx:=g.cell
    left:=dt
    landed:[4]f32
    // The viscosity and surface tension of the liquid, as its forces ask.
    fluid:=&w.fluids[index]
    nu,tension:f32
    if g.forces>=.Viscous && fluid.density>0 && fluid.viscosity>0 {nu=fluid.viscosity/fluid.density}
    if g.forces>=.Capillary && fluid.density>0 && fluid.surface_tension>0 {tension=fluid.surface_tension/fluid.density}
    capillary_step:=vof_capillary_step(fluid.density,fluid.surface_tension,dx) if tension>0 else max(f32)
    defer if slot:=int(w.fluids[index].vof)-1;slot>=0 && slot<VOF_GRIDS && landed[0]>0 {
        w.vof_landings[slot]={landed[0],landed[1]/landed[0],{landed[2]/landed[0],landed[3]/landed[0]}}
    }
    for _ in 0..<VOF_SUBSTEPS {
        if !(left>0) {break}
        // The rows the substep steps: up to three over the highest liquid, where an advection stencil still
        // reaches; past them every face is between two empty cells, and is zeroed as the step would.
        rows:=0
        for k in 0..<n {
            for j:=m-1;j>=rows;j-=1 {
                for i in 0..<n {
                    c:=vof_cell(i,j,k)
                    if g.solid[c]==0 && g.f[c]>VOF_EMPTY {rows=j+1;break}
                }
            }
        }
        depth:=max(rows,1) // rows up to the highest liquid: at least its deepest
        rows=min(rows+3,m)
        for k in 0..<n {
            mem.zero_slice(g.u[vof_fu(0,rows,k):vof_fu(0,m,k)])
            mem.zero_slice(g.v[vof_fv(0,rows,k):vof_fv(0,m+1,k)])
        }
        for k in 0..=n {mem.zero_slice(g.w[vof_fw(0,rows,k):vof_fw(0,m,k)])}
        // The substep: a third of a cell's crossing (IV.F: a quarter to a third) through any face of a cell with
        // liquid, a quarter of the time gravity takes to drop the liquid across a cell from rest, sqrt(2 dx / g), as
        // it moves the surface explicitly, and g d dt^2 < dx^2, d the maximum depth of the liquid (Harlow & Welch
        // 1965, p. 2187: a necessary condition, the incompressible analogue of the Courant one), taken from the
        // bottom of the grid to its highest liquid cell.
        sc:=w.vof_scratch
        job:=Vof_Job{w=w,g=g,sc=sc,n=n,m=m,rows=rows,dx=dx,gravity=gravity,push=push,fall=cmath.sqrt(2*gravity*dx),nu=nu,tension=tension,wetting=clamp(fluid.wetting,-1,1)}
        vof_parallel(&job,n,1,vof_fastest)
        fastest:=f32(0)
        for k in 0..<n {fastest=max(fastest,sc.slabs[k])}
        step:=min(left,0.25*cmath.sqrt(2*dx/gravity),dx/cmath.sqrt(gravity*f32(depth)*dx),capillary_step)
        if fastest>0 {step=min(step,dx/(3*fastest))}
        alpha:=min(1.3*fastest*step/dx,1)
        job.step,job.alpha=step,alpha
        // 1. The velocities moved by advection and the forces, at the faces between two cells that are not walls
        // with fluid on a side (eq. 6, the advection of eq. 9), each from the fields of before the substep.
        copy(sc.u[:],g.u[:])
        copy(sc.v[:],g.v[:])
        copy(sc.w[:],g.w[:])
        vof_parallel(&job,n,1,vof_predict)
        // Surface tension (Brackbill et al. 1992) and viscosity, implicit, on the advected velocities.
        if tension>0 {
            vof_parallel(&job,n,1,vof_mollify)
            vof_parallel(&job,n,1,vof_normals)
            vof_parallel(&job,n,1,vof_curvature)
            vof_parallel(&job,n,1,vof_capillary)
        }
        if nu>0 {
            copy(sc.u[:],g.u[:])
            copy(sc.v[:],g.v[:])
            copy(sc.w[:],g.w[:])
            for _ in 0..<VOF_VISCOUS_PASSES {
                for parity in 0..<2 {
                    job.parity=parity
                    vof_parallel(&job,n,1,vof_viscous)
                }
            }
        }
        // 2. The pressure of each full cell until it neither draws in nor forces out fluid; a surface cell holds
        // the pressure of the surface, 0.
        vof_parallel(&job,n,1,vof_kinds)
        sc.fluid=0
        for colour in 0..<2 {
            for k in 0..<n {
                for j in 0..<rows {
                    for i:=(colour+j+k)%2;i<n;i+=2 {
                        c:=vof_cell(i,j,k)
                        if sc.kind[c]==0 {continue}
                        sc.list[sc.fluid]=i32(c)
                        sc.fluid+=1
                    }
                }
            }
            if colour==0 {sc.reds=sc.fluid}
        }
        if g.form>=.Complete {vof_pressure_multigrid(&job)}
        // Minimal: VOF_ITERATIONS passes at most, until no cell draws in or forces out more than VOF_SOLVED. A pass
        // goes over blocks of VOF_GRAIN listed cells of a colour, each keeping its largest imbalance.
        for _ in 0..<(g.form>=.Complete?0:VOF_ITERATIONS) {
            worst:=f32(0)
            for colour in 0..<2 {
                job.from=colour==0?0:sc.reds
                cells:=(colour==0?sc.reds:sc.fluid)-job.from
                blocks:=(cells+VOF_GRAIN-1)/VOF_GRAIN
                job.count=cells
                vof_parallel(&job,blocks,1,vof_relax_pressure)
                for b in 0..<blocks {worst=max(worst,sc.imbalance[b])}
            }
            w.stats.vof_passes+=1
            if vof_passes(g.passes,g.mode)==.Until_Solved && worst<=VOF_SOLVED {break}
        }
        // The velocities toward the empty cells of a cell under half full, whose pressure is not solved.
        vof_surface(g,rows)
        // 3. F through each face by the donor-acceptor flux (eq. 11), from the F of before the substep.
        copy(sc.f[:],g.f[:])
        if g.form==.Bounded {
            // Bounded by flux-corrected transport (Zalesak 1979: fluid_vof_bounded.odin).
            vof_flux_bounded(&job)
            for k in 0..<n {landed+=sc.landed[k]}
        } else {
            vof_parallel(&job,n,1,vof_flux_across)
            for k in 0..<n {landed+=sc.landed[k]}
            for parity in 0..<2 {
                job.parity=parity
                vof_parallel(&job,n/2+1,1,vof_flux_up)
            }
        }
        // Back into [0, 1] (IV.D.2): what that takes or adds is counted.
        for &q in g.f[:] {
            if q<0 || q>1 {
                w.stats.vof_clipped+=f64(abs(q-clamp(q,0,1)))*f64(dx*dx*dx)
                q=clamp(q,0,1)
            }
        }
        left-=step
        w.stats.vof_substeps+=1
    }
    if left>0 {w.stats.vof_dropped+=1}
}

// What follows the substeps of a step: the pour, the walls met, and the liquid of each column into the sheet.
@(private)
vof_settle :: proc(w:^World,index:int,g:^Vof_Grid,sheet:^Shallow_Grid,dt:f32) #no_bounds_check {
    n:=int(g.n)
    dx:=g.cell
    vof_pour(w,index,g,dt)
    vof_walls_met(w,index,g)
    // The liquid of each column of the sheet: what the columns of the grid hold, bilinear between their middles
    // (a wall column takes the one at the middle of the sheet's column).
    column :: #force_inline proc "contextless" (g:^Vof_Grid,i,k:int) -> (sum:f32,wet:bool) {
        for j in 0..<int(g.m) {
            c:=vof_cell(i,j,k)
            if g.solid[c]==0 {sum+=g.f[c];wet=true}
        }
        return sum*g.cell,wet
    }
    N::SHALLOW_CELLS
    for sk in 0..<N {
        for si in 0..<N {
            c:=sk*N+si
            if sheet.wet[c]==0 {continue}
            x,z:=-sheet.half+(f32(si)+0.5)*2*sheet.half/N,-sheet.half+(f32(sk)+0.5)*2*sheet.half/N
            fx,fz:=(x+g.half)/dx-0.5,(z+g.half)/dx-0.5
            i0,k0:=clamp(int(cmath.floor(fx)),0,n-2),clamp(int(cmath.floor(fz)),0,n-2)
            tx,tz:=clamp(fx-f32(i0),0,1),clamp(fz-f32(k0),0,1)
            // The column of the grid under it; one in a wall (the sheet's finer columns reach past the grid's
            // circle) takes the nearest one toward the axis that holds liquid, never the 0 of the wall.
            ci,ck:=clamp(int((x+g.half)/dx),0,n-1),clamp(int((z+g.half)/dx),0,n-1)
            mine,wet:=column(g,ci,ck)
            for step:=1;!wet && step<n;step+=1 {
                share:=1-f32(step)/f32(n)
                ti:=clamp(int((x*share+g.half)/dx),0,n-1)
                tk:=clamp(int((z*share+g.half)/dx),0,n-1)
                mine,wet=column(g,ti,tk)
            }
            corner :: #force_inline proc "contextless" (g:^Vof_Grid,i,k:int,mine:f32) -> f32 {
                h,wet:=column(g,i,k)
                return wet?h:mine
            }
            h00,h10:=corner(g,i0,k0,mine),corner(g,i0+1,k0,mine)
            h01,h11:=corner(g,i0,k0+1,mine),corner(g,i0+1,k0+1,mine)
            low,high:=h00+(h10-h00)*tx,h01+(h11-h01)*tx
            sheet.h[c]=low+(high-low)*tz
            sheet.hu[c],sheet.hv[c]=0,0
        }
    }
}

// What is poured into the vessel over dt (Fluid_Desc.pour), as the sheet takes it (shallow_pour): into the columns
// within a quarter of the half width of the axis, each filling from its lowest cell with room, with no momentum
// (declared: the stream's push on the liquid is left out); then what stands over the rim spills.
@(private)
vof_pour :: proc "contextless" (w:^World,index:int,g:^Vof_Grid,dt:f32) #no_bounds_check {
    n,m:=int(g.n),int(g.m)
    dx:=g.cell
    rise,reach,speed,rim:=vof_pour_plan(w,index,g,dt)
    if rise>0 {
        for k in 0..<n {
            for i in 0..<n {
                if !vof_poured(g,i,k,reach) {continue}
                left:=rise
                for j in 0..<m {
                    c:=vof_cell(i,j,k)
                    if g.solid[c]!=0 || g.f[c]>=1 {continue}
                    add:=min(1-g.f[c],left)
                    // The stream's momentum mixed into the face under the cell: what it held, and what came at -speed.
                    if speed>0 && j>0 && g.solid[vof_cell(i,j-1,k)]==0 {
                        face:=&g.v[vof_fv(i,j,k)]
                        face^=max((face^*g.f[c]-speed*add)/(g.f[c]+add),-speed)
                    }
                    g.f[c]+=add
                    left-=add
                    if !(left>0) {break}
                }
            }
        }
    }
    for k in 0..<n {
        for j in max(int(rim/dx),0)..<m {
            for i in 0..<n {
                c:=vof_cell(i,j,k)
                if g.solid[c]==0 {g.f[c]=min(g.f[c],clamp((rim-f32(j)*dx)/dx,0,1))}
            }
        }
    }
}

// Whether a column of a grid takes the pour that reaches `reach` (m) from the axis.
@(private)
vof_poured :: #force_inline proc "contextless" (g:^Vof_Grid,i,k:int,reach:f32) -> bool {
    x,z:=-g.half+(f32(i)+0.5)*g.cell,-g.half+(f32(k)+0.5)*g.cell
    return x*x+z*z<=reach*reach && g.solid[vof_cell(i,int(g.m)-1,k)]==0
}

// What a step pours into a grid, the stream taken as it falls on the surface at the axis (pour_stream): F each
// column within `reach` (m) of the axis takes, the stream's speed (m/s; 0 for a Source) and the rim (m over the
// floor of the grid).
@(private)
vof_pour_plan :: proc "contextless" (w:^World,index:int,g:^Vof_Grid,dt:f32) -> (rise,reach,speed,rim:f32) #no_bounds_check {
    f:=&w.fluids[index]
    n,m:=int(g.n),int(g.m)
    dx:=g.cell
    // The surface over the floor at the axis: the walls under the bottom and the liquid of that column.
    surface:=f32(0)
    for j in 0..<m {
        c:=vof_cell(n/2,j,n/2)
        surface+=g.solid[c]!=0?dx:g.f[c]*dx
    }
    pour_stream(f,surface,-w.gravity.y,dt)
    // A quarter of the half width reaches the four middle columns at the fewest cells, VOF_CELLS_LEAST. A Stream
    // falls on the columns under the jet or its drops (pour_drops), at least the four about the axis, at its speed.
    reach=0.25*g.half
    if f.pour_form==.Stream && f.pour>0 {
        across,_:=pour_drops(f.pour,f.pour_spout,f.pour_height-surface,-w.gravity.y,f.density,f.viscosity,f.surface_tension,f.ambient)
        speed,_=pour_jet(f.pour,f.pour_spout,f.pour_height-surface,-w.gravity.y)
        reach=max(0.5*across,cmath.sqrt(f32(2))*dx)
    }
    if f.pour>0 {
        count:=0
        for k in 0..<n {for i in 0..<n {if vof_poured(g,i,k,reach) {count+=1}}}
        rise=f.pour*dt/(f32(max(count,1))*dx*dx*dx)
    }
    points:=fluid_points(w,i32(index))
    rim=points[len(points)-1].position.y-points[0].position.y
    return
}

// A wave against the wall of a volume of fluid (Peregrine 2003, Annu. Rev. Fluid Mech. 35:23): the liquid of the
// cells by a wall at least half full that moves toward it, through the face across from it, faster than a free
// fall across a cell, sqrt(2 g dx) (as Vof_Landing takes a landing), meets it: Fluid.impact its fastest speed and
// impact_volume their liquid. An overturning wave traps a pocket of air against the wall (sec. 6): the cells by a
// wall under half full with liquid over them, across from the wall and under them (or the floor), whose air is
// Fluid.pocket; what it grew by in the step, past a quarter of a cell, is pocket_new, which rings (fluid_landings).
// Topliss, Cooker & Peregrine 1992 take a pocket as a cylinder of semicircular section on the wall, of radius r, its
// middle d over the bed and h under the surface: its air weighs the height of each of its cells over the floor
// under it (the first solid cell down) and under the surface over it (the top of the liquid that runs up from it),
// and its section is its air over its length along the wall, a cell for each wall cell it is in (Fluid.pocket_section,
// _under, _over). The simple form takes a hemisphere of its volume on the wall (the water plugin's Wall_Sound). Prosperetti & Oguz 1993 (Annu. Rev. Fluid
// Mech. 25:577): what an impact is heard by is mostly the air it entrains, the impact itself a short pulse.
@(private)
vof_walls_met :: proc "contextless" (w:^World,index:int,g:^Vof_Grid) #no_bounds_check {
    f:=&w.fluids[index]
    n,m:=int(g.n),int(g.m)
    dx:=g.cell
    fall:=cmath.sqrt(2*max(-w.gravity.y,0)*dx)
    speed,volume,pocket:f32
    beneath,beyond:f32     // air-weighted m of its cells over the floor and under the surface
    along:[VOF_CELLS*VOF_CELLS]bool // the wall cells (i, k) it is in, so its length along the wall
    length:int
    for k in 0..<n {
        for j in 0..<m {
            for i in 0..<n {
                c:=vof_cell(i,j,k)
                if g.solid[c]!=0 {continue}
                for side in 0..<4 {
                    di,dk:=side==0?1:side==1?-1:0,side==2?1:side==3?-1:0
                    if !vof_solid(g,i+di,j,k+dk) || vof_solid(g,i-di,j,k-dk) {continue}
                    // The face across from the wall, and the liquid's speed toward the wall through it.
                    toward:f32
                    switch side {
                    case 0: toward=g.u[vof_fu(i,j,k)]
                    case 1: toward=-g.u[vof_fu(i+1,j,k)]
                    case 2: toward=g.w[vof_fw(i,j,k)]
                    case 3: toward=-g.w[vof_fw(i,j,k+1)]
                    }
                    if g.f[c]>=0.5 {
                        if toward>=fall {speed,volume=max(speed,toward),volume+g.f[c]*dx*dx*dx}
                        continue
                    }
                    over:=j+1<m && !vof_solid(g,i,j+1,k) && g.f[vof_cell(i,j+1,k)]>=0.5
                    inner:=g.f[vof_cell(i-di,j,k-dk)]>=0.5
                    under:=vof_solid(g,i,j-1,k) || g.f[vof_cell(i,j-1,k)]>=0.5
                    if over && inner && under {
                        air:=(1-g.f[c])*dx*dx*dx
                        pocket+=air
                        floor:=j-1
                        for floor>=0 && !vof_solid(g,i,floor,k) {floor-=1}
                        top:=j+1
                        for top+1<m && !vof_solid(g,i,top+1,k) && g.f[vof_cell(i,top+1,k)]>=0.5 {top+=1}
                        surface:=f32(top+1)*dx
                        if top+1<m && !vof_solid(g,i,top+1,k) {surface+=g.f[vof_cell(i,top+1,k)]*dx}
                        middle:=(f32(j)+0.5)*dx
                        beneath+=air*(middle-f32(floor+1)*dx)
                        beyond+=air*(surface-middle)
                        if at:=i*VOF_CELLS+k;i<VOF_CELLS && k<VOF_CELLS && !along[at] {along[at]=true;length+=1}
                    }
                }
            }
        }
    }
    f.impact,f.impact_volume=speed,volume
    grew:=pocket-f.pocket
    f.pocket,f.pocket_new=pocket,grew>0.25*dx*dx*dx?grew:0
    f.pocket_section,f.pocket_under,f.pocket_over=0,0,0
    if pocket>0 && length>0 {
        f.pocket_section=cmath.sqrt(2*pocket/(f32(length)*dx)/PI) // pi r2 / 2 = its air over its length
        f.pocket_under,f.pocket_over=beneath/pocket,beyond/pocket
    }
}

@(private) VOF_GRAIN :: 128 // listed cells a part of a relaxation takes at least

@(private)
vof_solid :: #force_inline proc "contextless" (g:^Vof_Grid,i,j,k:int) -> bool {
    return i<0 || j<0 || k<0 || i>=int(g.n) || j>=int(g.m) || k>=int(g.n) || g.solid[vof_cell(i,j,k)]!=0
}

@(private)
vof_full :: #force_inline proc "contextless" (g:^Vof_Grid,i,j,k:int) -> f32 {
    if vof_solid(g,i,j,k) {return 0}
    return g.f[vof_cell(i,j,k)]
}

// Of the slabs of k from first to last, the fastest velocity through a face of a cell with liquid.
@(private)
vof_fastest :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g:=job.g
    for k in first..<last {
        fastest:=f32(0)
        for j in 0..<job.rows {
            for i in 0..<job.n {
                c:=vof_cell(i,j,k)
                if g.solid[c]!=0 || g.f[c]<=VOF_EMPTY {continue}
                for side in 0..<6 {fastest=max(fastest,abs(vof_face_out(g,i,j,k,side)))}
            }
        }
        job.sc.slabs[k]=fastest
    }
}

// 1. The velocities of the slabs of k from first to last moved by advection and the forces, at the faces between
// two cells that are not walls with fluid on a side (eq. 6, the advection of eq. 9), each from the fields of
// before the substep: u and v of the slab, and w of the faces at its k.
@(private)
vof_predict :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g,sc:=job.g,job.sc
    n,m,rows:=job.n,job.m,job.rows
    dx,step,alpha,gravity,push:=job.dx,job.step,job.alpha,job.gravity,job.push
    upwind :: #force_inline proc "contextless" (speed,behind,here,ahead,alpha,dx:f32) -> f32 {
        dul,dur:=(here-behind)/dx,(ahead-here)/dx
        sgn:=speed>0?f32(1):speed<0?f32(-1):0
        return speed*(dul+dur+alpha*sgn*(dul-dur))/2
    }
    for k in first..<last {
        // u at the face between (i-1, j, k) and (i, j, k).
        for j in 0..<rows {
            for i in 1..<n {
                if vof_solid(g,i-1,j,k) || vof_solid(g,i,j,k) {continue}
                at:=vof_fu(i,j,k)
                if vof_full(g,i-1,j,k)<=VOF_EMPTY && vof_full(g,i,j,k)<=VOF_EMPTY {
                    g.u[at]=0
                    continue
                }
                u:=sc.u[at]
                // The other components at the face: the mean of the four around it.
                v:=0.25*(sc.v[vof_fv(i-1,j,k)]+sc.v[vof_fv(i-1,j+1,k)]+sc.v[vof_fv(i,j,k)]+sc.v[vof_fv(i,j+1,k)])
                ww:=0.25*(sc.w[vof_fw(i-1,j,k)]+sc.w[vof_fw(i-1,j,k+1)]+sc.w[vof_fw(i,j,k)]+sc.w[vof_fw(i,j,k+1)])
                ux:=upwind(u,sc.u[vof_fu(i-1,j,k)],u,sc.u[vof_fu(i+1,j,k)],alpha,dx)
                uy:=upwind(v,j>0?sc.u[vof_fu(i,j-1,k)]:u,u,j<m-1?sc.u[vof_fu(i,j+1,k)]:u,alpha,dx)
                uz:=upwind(ww,k>0?sc.u[vof_fu(i,j,k-1)]:u,u,k<n-1?sc.u[vof_fu(i,j,k+1)]:u,alpha,dx)
                g.u[at]=u+step*(-vof_gradient(g,vof_cell(i-1,j,k),vof_cell(i,j,k),dx)-push.x-ux-uy-uz)
            }
        }
        for j in 1..<rows {
            for i in 0..<n {
                if vof_solid(g,i,j-1,k) || vof_solid(g,i,j,k) {continue}
                at:=vof_fv(i,j,k)
                if vof_full(g,i,j-1,k)<=VOF_EMPTY && vof_full(g,i,j,k)<=VOF_EMPTY {
                    g.v[at]=0
                    continue
                }
                v:=sc.v[at]
                u:=0.25*(sc.u[vof_fu(i,j-1,k)]+sc.u[vof_fu(i+1,j-1,k)]+sc.u[vof_fu(i,j,k)]+sc.u[vof_fu(i+1,j,k)])
                ww:=0.25*(sc.w[vof_fw(i,j-1,k)]+sc.w[vof_fw(i,j-1,k+1)]+sc.w[vof_fw(i,j,k)]+sc.w[vof_fw(i,j,k+1)])
                vx:=upwind(u,i>0?sc.v[vof_fv(i-1,j,k)]:v,v,i<n-1?sc.v[vof_fv(i+1,j,k)]:v,alpha,dx)
                vy:=upwind(v,sc.v[vof_fv(i,j-1,k)],v,sc.v[vof_fv(i,j+1,k)],alpha,dx)
                vz:=upwind(ww,k>0?sc.v[vof_fv(i,j,k-1)]:v,v,k<n-1?sc.v[vof_fv(i,j,k+1)]:v,alpha,dx)
                g.v[at]=v+step*(-vof_gradient(g,vof_cell(i,j-1,k),vof_cell(i,j,k),dx)-gravity-vx-vy-vz)
            }
        }
        if k==0 {continue}
        for j in 0..<rows {
            for i in 0..<n {
                if vof_solid(g,i,j,k-1) || vof_solid(g,i,j,k) {continue}
                at:=vof_fw(i,j,k)
                if vof_full(g,i,j,k-1)<=VOF_EMPTY && vof_full(g,i,j,k)<=VOF_EMPTY {
                    g.w[at]=0
                    continue
                }
                ww:=sc.w[at]
                u:=0.25*(sc.u[vof_fu(i,j,k-1)]+sc.u[vof_fu(i+1,j,k-1)]+sc.u[vof_fu(i,j,k)]+sc.u[vof_fu(i+1,j,k)])
                v:=0.25*(sc.v[vof_fv(i,j,k-1)]+sc.v[vof_fv(i,j+1,k-1)]+sc.v[vof_fv(i,j,k)]+sc.v[vof_fv(i,j+1,k)])
                wx:=upwind(u,i>0?sc.w[vof_fw(i-1,j,k)]:ww,ww,i<n-1?sc.w[vof_fw(i+1,j,k)]:ww,alpha,dx)
                wy:=upwind(v,j>0?sc.w[vof_fw(i,j-1,k)]:ww,ww,j<m-1?sc.w[vof_fw(i,j+1,k)]:ww,alpha,dx)
                wz:=upwind(ww,sc.w[vof_fw(i,j,k-1)],ww,sc.w[vof_fw(i,j,k+1)],alpha,dx)
                g.w[at]=ww+step*(-vof_gradient(g,vof_cell(i,j,k-1),vof_cell(i,j,k),dx)-push.y-wx-wy-wz)
            }
        }
    }
}

// 2. Of the cells of the slabs of k from first to last, which take part in the pressure; a surface cell holds the
// pressure of the surface, 0. For Minimal, how much each side moves with the pressure: 1, or dx over the distance
// to the surface toward a cell under half full; F holds still through the solve.
@(private)
vof_kinds :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g,sc,dx:=job.g,job.sc,job.dx
    for k in first..<last {
        for j in 0..<job.m {
            for i in 0..<job.n {
                c:=vof_cell(i,j,k)
                sc.kind[c]=0
                if j>=job.rows {continue}
                if g.solid[c]!=0 || g.f[c]<0.5 {
                    g.p[c]=0
                    continue
                }
                sc.kind[c]=1
                if g.form>=.Complete {continue}
                sc.total[c]=0
                for d,side in VOF_SIDES {
                    ii,jj,kk:=i+d.x,j+d.y,k+d.z
                    sc.weights[c][side]=vof_solid(g,ii,jj,kk)?0:dx/vof_reach(g,c,vof_cell(ii,jj,kk),dx)
                    sc.total[c]+=sc.weights[c][side]
                }
            }
        }
    }
}

// Minimal: one relaxation of the pressure of the blocks [first, last) of VOF_GRAIN listed cells from job.from, of
// one colour (job.count of them), over-relaxed by VOF_OMEGA: the divergence through the sides that are not walls,
// which changes by sum(w) dt / dx^2 for each unit of the pressure. Each block keeps the largest it found.
@(private)
vof_relax_pressure :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g,sc,dx,step:=job.g,job.sc,job.dx,job.step
    for b in first..<last {
        worst:=f32(0)
        for at in job.from+b*VOF_GRAIN..<job.from+min((b+1)*VOF_GRAIN,job.count) {
            c:=int(sc.list[at])
            i,j,k:=c%VOF_CELLS,(c/VOF_CELLS)%VOF_HEIGHT,c/(VOF_CELLS*VOF_HEIGHT)
            ws:=&sc.weights[c]
            total:=sc.total[c]
            if total==0 {continue}
            up,um:=vof_fu(i+1,j,k),vof_fu(i,j,k)
            vp,vm:=vof_fv(i,j+1,k),vof_fv(i,j,k)
            wp,wm:=vof_fw(i,j,k+1),vof_fw(i,j,k)
            divergence:=f32(0)
            if ws[0]!=0 {divergence+=g.u[up]}
            if ws[1]!=0 {divergence-=g.u[um]}
            if ws[2]!=0 {divergence+=g.v[vp]}
            if ws[3]!=0 {divergence-=g.v[vm]}
            if ws[4]!=0 {divergence+=g.w[wp]}
            if ws[5]!=0 {divergence-=g.w[wm]}
            worst=max(worst,abs(divergence))
            change:=-VOF_OMEGA*divergence*dx/(total*step)
            g.p[c]+=change
            push:=step*change/dx
            g.u[up]+=ws[0]*push
            g.u[um]-=ws[1]*push
            g.v[vp]+=ws[2]*push
            g.v[vm]-=ws[3]*push
            g.w[wp]+=ws[4]*push
            g.w[wm]-=ws[5]*push
        }
        sc.imbalance[b]=worst
    }
}

// 3. F through each face by the donor-acceptor flux (eq. 11), from the F of before the substep (job.sc.f): the
// faces along x and y of the slabs of k from first to last, which move F only within their slab.
@(private)
vof_flux_across :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g,before:=job.g,job.sc.f[:]
    for k in first..<last {
        job.sc.landed[k]={}
        for j in 0..<job.rows {
            for i in 1..<job.n {
                if vof_solid(g,i-1,j,k) || vof_solid(g,i,j,k) {continue}
                moved:=vof_through(g,before,{i-1,j,k},{i,j,k},0,g.u[vof_fu(i,j,k)],job.step,job.dx)
                g.f[vof_cell(i-1,j,k)]-=moved
                g.f[vof_cell(i,j,k)]+=moved
            }
        }
        for j in 1..<job.rows {
            for i in 0..<job.n {
                if vof_solid(g,i,j-1,k) || vof_solid(g,i,j,k) {continue}
                speed:=g.v[vof_fv(i,j,k)]
                moved:=vof_through(g,before,{i,j-1,k},{i,j,k},1,speed,job.step,job.dx)
                g.f[vof_cell(i,j-1,k)]-=moved
                g.f[vof_cell(i,j,k)]+=moved
                // Liquid of a drop or a film (a cell under half full) that fell free into the liquid under it (a
                // cell at least half full, or one over such a cell): what a splash throws, landing. Liquid that
                // falls on a dry floor traps no air.
                if moved<0 && -speed>=job.fall && before[vof_cell(i,j,k)]<0.5 &&
                    (before[vof_cell(i,j-1,k)]>=0.5 || j>=2 && vof_old(g,before,i,j-2,k)>=0.5) {
                    volume:=-moved*job.dx*job.dx*job.dx
                    x,z:=-g.half+(f32(i)+0.5)*job.dx,-g.half+(f32(k)+0.5)*job.dx
                    job.sc.landed[k]+={volume,volume*-speed,volume*x,volume*z}
                }
            }
        }
    }
}

// The faces along z at k = 2 [first, last) + job.parity, between the slabs k - 1 and k: those of one parity share
// no cell.
@(private)
vof_flux_up :: proc "contextless" (job:^Vof_Job,first,last:int) #no_bounds_check {
    g,before:=job.g,job.sc.f[:]
    for at in first..<last {
        k:=2*at+job.parity
        if k<1 || k>=job.n {continue}
        for j in 0..<job.rows {
            for i in 0..<job.n {
                if vof_solid(g,i,j,k-1) || vof_solid(g,i,j,k) {continue}
                moved:=vof_through(g,before,{i,j,k-1},{i,j,k},2,g.w[vof_fw(i,j,k)],job.step,job.dx)
                g.f[vof_cell(i,j,k-1)]-=moved
                g.f[vof_cell(i,j,k)]+=moved
            }
        }
    }
}

@(private)
vof_old :: #force_inline proc "contextless" (g:^Vof_Grid,f:[]f32,i,j,k:int) -> f32 {
    if vof_solid(g,i,j,k) {return 0}
    return f[vof_cell(i,j,k)]
}

// The flux through a face along `axis` between the cells a (lower) and b, at the velocity `speed`.
@(private)
vof_through :: proc "contextless" (g:^Vof_Grid,f:[]f32,a,b:[3]int,axis:int,speed,step,dx:f32) -> f32 #no_bounds_check {
    if speed==0 {return 0}
    donor,acceptor:=speed>0?a:b,speed>0?b:a
    back:=donor
    back[axis]+=speed>0?-1:1
    fd,fa:=vof_old(g,f,donor.x,donor.y,donor.z),vof_old(g,f,acceptor.x,acceptor.y,acceptor.z)
    if fd<=VOF_EMPTY {return 0}
    // Between two full cells either choice gives the same: what crosses, at most the donor.
    if fd>=1 && fa>=1 {
        full:=min(abs(speed)*step,dx)/dx
        return speed>0?full:-full
    }
    // The surface moves along its normal where F changes most along the flow.
    gradient:[3]f32
    for d in 0..<3 {
        hi,lo:=donor,donor
        hi[d]+=1
        lo[d]-=1
        gradient[d]=vof_old(g,f,hi.x,hi.y,hi.z)-vof_old(g,f,lo.x,lo.y,lo.z)
    }
    along:=abs(gradient[axis])
    across:=max(abs(gradient[(axis+1)%3]),abs(gradient[(axis+2)%3]))
    use_acceptor:=along>=across || fa<=VOF_EMPTY || vof_old(g,f,back.x,back.y,back.z)<=VOF_EMPTY
    fad:=use_acceptor?fa:fd
    V:=abs(speed)*step
    cf:=max((1-fad)*V-(1-fd)*dx,0)
    flux:=min(fad*V+cf,fd*dx)/dx
    return speed>0?flux:-flux
}

@(private) VOF_SIDES :: [6][3]int{{1,0,0},{-1,0,0},{0,1,0},{0,-1,0},{0,0,1},{0,0,-1}}

// The velocities of the sides toward empty cells of each cell under half full, from D = 0 in it (Harlow & Welch
// 1965, p. 2186): with one such side, what leaves the cell's divergence 0; else, along each axis with one such
// side, the velocity of the side across from it, and with two, what the body force gave them (an isolated drop
// falls free). The faces between two such cells and the surface's pressure is a declared extension of theirs to
// cells partly full, in three dimensions.
@(private)
vof_surface :: proc "contextless" (g:^Vof_Grid,rows:int) #no_bounds_check {
    n,m:=int(g.n),rows
    for k in 0..<n {
        for j in 0..<m {
            for i in 0..<n {
                c:=vof_cell(i,j,k)
                if g.solid[c]!=0 || g.f[c]<=VOF_EMPTY || g.f[c]>=0.5 {continue}
                vacuum:[6]bool
                count:=0
                for d,side in VOF_SIDES {
                    ii,jj,kk:=i+d.x,j+d.y,k+d.z
                    if ii<0 || jj<0 || kk<0 || ii>=n || jj>=m || kk>=n {continue}
                    nb:=vof_cell(ii,jj,kk)
                    vacuum[side]=g.solid[nb]==0 && g.f[nb]<=VOF_EMPTY
                    if vacuum[side] {count+=1}
                }
                if count==0 || count==6 {continue}
                if count==1 {
                    rest:=f32(0)
                    open:=-1
                    for side in 0..<6 {
                        if vacuum[side] {open=side} else {rest+=vof_face_out(g,i,j,k,side)}
                    }
                    vof_face_push(g,i,j,k,open,-rest-vof_face_out(g,i,j,k,open))
                    continue
                }
                for axis in 0..<3 {
                    a,b:=2*axis,2*axis+1
                    if vacuum[a]==vacuum[b] {continue}
                    open,across:=vacuum[a]?a:b,vacuum[a]?b:a
                    vof_face_push(g,i,j,k,open,-vof_face_out(g,i,j,k,across)-vof_face_out(g,i,j,k,open))
                }
            }
        }
    }
}

// The distance from the middle of a cell at least half full to the surface toward a neighbour: a cell spacing
// toward one also half full, else where the liquid of both ends along that way, (F_c - 1/2 + F_n) dx, at least a
// tenth of a cell: the interpolation of the pressure of the surface of Hirt & Nichols (section IV.C) at each face.
@(private)
vof_reach :: #force_inline proc "contextless" (g:^Vof_Grid,c,nb:int,dx:f32) -> f32 {
    if g.f[nb]>=0.5 {return dx}
    return clamp((g.f[c]-0.5+g.f[nb])*dx,VOF_NEAREST*dx,dx)
}

// The pressure gradient across the face from cell a to cell b: of their pressures, or of the one at least half
// full against the surface's 0 at its distance; nothing between two under half full.
@(private)
vof_gradient :: #force_inline proc "contextless" (g:^Vof_Grid,a,b:int,dx:f32) -> f32 {
    fa,fb:=g.f[a]>=0.5,g.f[b]>=0.5
    if fa && fb {return (g.p[b]-g.p[a])/dx}
    if fa {return -g.p[a]/vof_reach(g,a,b,dx)}
    if fb {return g.p[b]/vof_reach(g,b,a,dx)}
    return 0
}

// The velocity out of a cell through one of its sides (VOF_SIDES), and a push of the velocity outward.
@(private)
vof_face_out :: #force_inline proc "contextless" (g:^Vof_Grid,i,j,k,side:int) -> f32 {
    switch side {
    case 0: return g.u[vof_fu(i+1,j,k)]
    case 1: return -g.u[vof_fu(i,j,k)]
    case 2: return g.v[vof_fv(i,j+1,k)]
    case 3: return -g.v[vof_fv(i,j,k)]
    case 4: return g.w[vof_fw(i,j,k+1)]
    }
    return -g.w[vof_fw(i,j,k)]
}

@(private)
vof_face_push :: #force_inline proc "contextless" (g:^Vof_Grid,i,j,k,side:int,out:f32) {
    switch side {
    case 0: g.u[vof_fu(i+1,j,k)]+=out
    case 1: g.u[vof_fu(i,j,k)]-=out
    case 2: g.v[vof_fv(i,j+1,k)]+=out
    case 3: g.v[vof_fv(i,j,k)]-=out
    case 4: g.w[vof_fw(i,j,k+1)]+=out
    case 5: g.w[vof_fw(i,j,k)]-=out
    }
}


VOF_DRIVES :: 8 // steps of a Gpu_View grid whose drives are kept, for a frame that comes after several

// What a step of a Gpu_View grid was driven by: what the GPU steps its copy with (water_vof.slang).
Vof_Drive :: struct {
    push:[2]f32,  // m/s2 the vessel accelerated by across, x and z
    gravity:f32,  // m/s2 down
    dt:f32,       // s
    pour:[4]f32,  // F each column within reach takes; the reach (cells from the axis); the stream's speed (cells/s); the rim (cells over the floor of the grid)
}

// The drives of the last steps of a Gpu_View grid, step s's at s % VOF_DRIVES; steps counts them all.
Vof_View :: struct {
    drives:[VOF_DRIVES]Vof_Drive,
    steps:u64,
}

// A step of a Gpu_View grid: nothing of it moves here (its grid holds as it was made, and its sheet with it, for the
// queries); what drove the step is kept for the GPU, which steps its own copy (water_vof.slang). The pour's stream is
// taken on the surface as it was made: what it disturbs and entrains still rings.
@(private)
vof_view :: proc "contextless" (w:^World,index:int,g:^Vof_Grid,push:[2]f32,gravity,dt:f32) {
    slot:=int(w.fluids[index].vof)-1
    if slot<0 || slot>=VOF_GRIDS {return}
    rise,reach,speed,rim:=vof_pour_plan(w,index,g,dt)
    v:=&w.vof_views[slot]
    v.drives[v.steps%VOF_DRIVES]={push,gravity,dt,{rise,reach/g.cell,speed/g.cell,rim/g.cell}}
    v.steps+=1
}

// The grid of a Gpu_View vessel as it was made (read only), the drives of its steps and its slot: what the GPU
// steps a copy of. False for another fluid.
fluid_vof_view :: proc(w:^World,h:Fluid_Handle) -> (g:^Vof_Grid,view:^Vof_View,slot:int,ok:bool) {
    _,index:=fluid_read(w,h)
    if index<0 {return}
    g=fluid_vof(w,index)
    if g==nil || g.mode!=.Gpu_View {return nil,nil,0,false}
    slot=int(w.fluids[index].vof)-1
    return g,&w.vof_views[slot],slot,true
}

// Of each cell of the sheet of a vessel, its floor less its still level and 1 where it is wet (0, 0 dry): what the
// liquid of a column of a volume of fluid stands on (fluid_shallow_heights). False without a sheet.
fluid_sheet_floor :: proc(w:^World,h:Fluid_Handle,out:^[SHALLOW_CELLS*SHALLOW_CELLS][2]f32) -> bool {
    f,index:=fluid_read(w,h)
    if f==nil || !w.shallowed || int(index)>=len(w.fluid_shallows) {return false}
    g:=&w.fluid_shallows[index]
    if !(g.half>0) {return false}
    N::SHALLOW_CELLS
    for k in 0..<N {
        for j in 0..<N {
            c:=k*N+j
            out[c]=g.wet[c]!=0?{shallow_cell_bottom(g,j,k)-f.depth,1}:{}
        }
    }
    return true
}
