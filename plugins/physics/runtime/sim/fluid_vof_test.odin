package mirai_physics

import cmath "core:math"
import "core:fmt"
import "core:slice"
import "core:testing"
import "core:time"

@(private="file")
Glass :: struct {
    desc:Fluid_Desc,
    points:[FLUID_PATH_POINTS]Path_Point,
    count:int,
    fluid:Fluid_Handle,
}

@(private="file")
glass_make :: proc(w:^World,pairs:[][2]f32,volume:f32,cells:u32=0,form:=Vof_Form.Minimal,forces:=Vof_Forces.None,density:=f32(1000),viscosity:=f32(0),surface_tension:=f32(0)) -> (g:Glass) {
    for p,i in pairs {g.points[i].position={p.x,p.y,0}}
    g.count=len(pairs)
    g.desc={shape=.Vessel,density=density,viscosity=viscosity,surface_tension=surface_tension,volume=volume,motion=.Vof,cells=cells,form=form,forces=forces}
    g.fluid=fluid_create(w,g.desc,g.points[:g.count])
    return
}

@(private="file")
glass_grid :: proc(w:^World,g:Glass) -> ^Vof_Grid {
    _,index:=fluid_read(w,g.fluid)
    return index>=0?fluid_vof(w,index):nil
}

// The volume of the fluid of a grid, and the fastest velocity on a face of a cell at least half full: the
// liquid's, not that of a film of rounding over it.
@(private="file")
grid_volume :: proc(g:^Vof_Grid) -> (volume:f64,fastest:f32) {
    for q,c in g.f {if g.solid[c]==0 {volume+=f64(q)}}
    n,m:=int(g.n),int(g.m)
    for k in 0..<n {
        for j in 0..<m {
            for i in 0..<n {
                c:=vof_cell(i,j,k)
                if g.solid[c]!=0 || g.f[c]<0.5 {continue}
                for side in 0..<6 {fastest=max(fastest,abs(vof_face_out(g,i,j,k,side)))}
            }
        }
    }
    return volume*f64(g.cell*g.cell*g.cell),fastest
}

// Still water in a beaker stays still: its pressure holds it up against gravity, and nothing flows, in both forms,
// at 16 to 32 cells and at two radii, one whose top cell is a quarter full at 24 cells (where the face over it once
// fell free) and one nearly full at 32 (where an unsolved multigrid once grew): under twice VOF_SOLVED, where the
// pressure is taken as solved.
@(test)
still_water_in_a_volume_of_fluid_stays_still :: proc(t:^testing.T) {
    Case :: struct {form:Vof_Form,cells:u32,radius:f32}
    cases:=[]Case{
        {.Minimal,16,0.08},{.Minimal,24,0.0835},{.Minimal,32,0.0835},
        {.Complete,16,0.0835},{.Complete,24,0.0835},{.Complete,32,0.0835},{.Complete,32,0.08},
        {.Bounded,16,0.0835},{.Bounded,32,0.08},
    }
    for c in cases {
        w:=new(World)
        defer free(w)
        if !testing.expect(t,test_world(w)) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        R:=c.radius
        glass:=glass_make(w,{{R,0},{R,0.2}},PI*R*R*0.12,c.cells,c.form)
        g:=glass_grid(w,glass)
        if !testing.expectf(t,g!=nil,"%v: the beaker has a volume of fluid",c) {return}
        start,_:=grid_volume(g)
        _,index:=fluid_read(w,glass.fluid)
        sheet:=fluid_sheet(w,index)
        for _ in 0..<60 {vof_step(w,int(index),g,sheet,{},9.81,1.0/60)}
        end,fastest:=grid_volume(g)
        testing.expectf(t,fastest<2*VOF_SOLVED,"%v: it flows at %v m/s",c,fastest)
        testing.expectf(t,abs(end/start-1)<1e-3,"%v: volume %v, then %v",c,start,end)
    }
}

// Released from a tilt, the water of a deep beaker rings near Dodge's first mode with its tanh (eq. 1.40), which
// shallow water misses in a deep vessel: within 8 % on 24 cells. It keeps its volume within 2 %.
@(test)
a_deep_beaker_rings_near_dodges_frequency :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,h,g:f32=0.08,0.12,9.81
    world_set_gravity(&w,{0,-g,0})
    glass:=glass_make(&w,{{R,0},{R,0.2}},PI*R*R*h)
    grid:=glass_grid(&w,glass)
    if !testing.expect(t,grid!=nil) {return}
    // The surface tilted 4 mm at the wall.
    n,m:=int(grid.n),int(grid.m)
    for k in 0..<n {
        for j in 0..<m {
            for i in 0..<n {
                c:=vof_cell(i,j,k)
                if grid.solid[c]!=0 {continue}
                x:=-grid.half+(f32(i)+0.5)*grid.cell
                grid.f[c]=clamp((h+0.004*x/R-f32(j)*grid.cell)/grid.cell,0,1)
            }
        }
    }
    start,_:=grid_volume(grid)
    _,index:=fluid_read(&w,glass.fluid)
    sheet:=fluid_sheet(&w,index)
    dt:=f32(1.0/120)
    STEPS::300
    waves:[STEPS]f32
    for i in 0..<STEPS {
        vof_step(&w,int(index),grid,sheet,{},g,dt)
        height,_,_:=fluid_surface(&w,glass.fluid,0.85*R,0)
        waves[i]=height-h
    }
    end,_:=grid_volume(grid)
    testing.expectf(t,abs(end/start-1)<0.02,"volume %v, then %v",start,end)
    strongest,at:f64
    for step in 500..=5000 {
        f:=f64(step)*0.001
        re,im:f64
        for v,i in waves {
            s,c:=cmath.sincos(2*PI*f*f64(i)*f64(dt))
            re+=f64(v)*c
            im+=f64(v)*s
        }
        if re*re+im*im>strongest {strongest,at=re*re+im*im,f}
    }
    omega:=cmath.sqrt(f64(g)*1.841/f64(R)*cmath.tanh(1.841*f64(h)/f64(R)))
    testing.expectf(t,abs(at*2*PI/omega-1)<0.08,"rings at %v Hz, Dodge %v Hz",at,omega/(2*PI))
}

// A dam breaks on a dry floor: with the vertical accelerations shallow water leaves out, the front runs slower
// than its 2 sqrt(g h0). Over its first 9 cm (Z under 1) it still accelerates: Martin & Moyce (1952, part IV,
// p. 320) measured its most, 1.62 to 1.71, further out; here, about 1 on 24 cells.
@(test)
a_dam_break_in_a_volume_of_fluid_runs_under_long_waves :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,h0,g:f32=0.15,0.1,9.81
    glass:=glass_make(&w,{{R,0},{R,0.2}},PI*R*R*h0)
    grid:=glass_grid(&w,glass)
    if !testing.expect(t,grid!=nil) {return}
    n,m:=int(grid.n),int(grid.m)
    for k in 0..<n {for j in 0..<m {for i in 0..<n {
        c:=vof_cell(i,j,k)
        if grid.solid[c]==0 && -grid.half+(f32(i)+0.5)*grid.cell>=0 {grid.f[c]=0}
    }}}
    _,index:=fluid_read(&w,glass.fluid)
    sheet:=fluid_sheet(&w,index)
    // The front along the middle row: the far side of the last column holding more than a twentieth of h0.
    front :: proc(g:^Vof_Grid,h0:f32) -> f32 {
        k:=int(g.n)/2
        for i:=int(g.n)-1;i>=0;i-=1 {
            sum:=f32(0)
            for j in 0..<int(g.m) {
                c:=vof_cell(i,j,k)
                if g.solid[c]==0 {sum+=g.f[c]*g.cell}
            }
            if sum>0.05*h0 {return -g.half+f32(i+1)*g.cell}
        }
        return -g.half
    }
    dt:=f32(1.0/240)
    elapsed:f32
    from,to:f32=-1,-1
    from_time,to_time:f32
    for _ in 0..<480 {
        vof_step(&w,int(index),grid,sheet,{},g,dt)
        elapsed+=dt
        at:=front(grid,h0)
        if from<0 && at>=0.02 {from,from_time=at,elapsed}
        if at>=0.11 {
            to,to_time=at,elapsed
            break
        }
    }
    if !testing.expect(t,from>0 && to>0,"the front crosses the floor") {return}
    U:=(to-from)/(to_time-from_time)/cmath.sqrt(g*h0)
    testing.expectf(t,U>0.7 && U<2.0,"the front runs at %v sqrt(g h0)",U)
}

// The volume of fluid is state of the world: a world put back from a copy shakes it as it did, its fluid in the
// first chunk of the pool or past it (its grid stays in the first: its writes stamp both).
@(test)
the_volume_of_fluid_is_state_of_the_world :: proc(t:^testing.T) {
    for slot in ([]int{0,70}) {
        w,kept:=new(World),new(World)
        defer free(w)
        defer free(kept)
        desc:=world_desc_default()
        desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=64,64,256,8
        desc.hull_capacity,desc.mesh_capacity,desc.heightfield_capacity,desc.event_capacity=8,4,2,256
        desc.fluid_capacity=128
        if !testing.expect(t,world_init(w,desc)) {return}
        defer world_destroy(w)
        defer world_destroy(kept)
        // Still vessels in the slots before it.
        cup:[FLUID_PATH_POINTS]Path_Point
        cup[0].position,cup[1].position={0.02,0,0},{0.02,0.05,0}
        for _ in 0..<slot {fluid_create(w,{shape=.Vessel,density=1000,volume=PI*0.02*0.02*0.02},cup[:2])}
        glass:=glass_make(w,{{0.06,0},{0.06,0.12}},PI*0.06*0.06*0.06,16)
        _,index:=fluid_read(w,glass.fluid)
        testing.expect_value(t,int(index),slot)
        shake :: proc(w:^World,g:^Glass,from,to:int) {
            for i in from..<to {
                g.desc.position.x=0.01*f32(cmath.sin(f64(i)*0.3))
                fluid_set(w,g.fluid,g.desc,g.points[:g.count])
                world_step(w,1.0/60)
            }
        }
        shake(w,&glass,0,20)
        if !testing.expect(t,test_keep(kept,w)) {return}
        shake(w,&glass,20,50)
        // A copy on the heap: a grid is too large for the stack.
        first:=new(Vof_Grid)
        defer free(first)
        first^=glass_grid(w,glass)^
        testing.expect(t,test_restore(w,kept))
        shake(w,&glass,20,50)
        again:=glass_grid(w,glass)
        moving:=false
        for q in first.u {moving||=q!=0}
        testing.expectf(t,moving && first.f==again.f && first.u==again.u && first.p==again.p,"slot %v: the same volume of fluid again",slot)
    }
}

// A vessel taller than VOF_HEIGHT rows of the cells it asks for takes fewer, as many as reach its rim: a test tube
// 2 cm across with its rim at 15 cm, asked for 24 cells, keeps all its liquid.
@(test)
a_tall_vessel_takes_fewer_cells_and_keeps_its_liquid :: proc(t:^testing.T) {
    w:=new(World)
    defer free(w)
    if !testing.expect(t,test_world(w)) {return}
    defer world_destroy(w)
    R,level:f32=0.01,0.10
    glass:=glass_make(w,{{R,0},{R,0.15}},PI*R*R*level,24)
    grid:=glass_grid(w,glass)
    if !testing.expect(t,grid!=nil) {return}
    testing.expectf(t,grid.n<24 && grid.n>=VOF_CELLS_LEAST,"%v cells across",grid.n)
    testing.expectf(t,f32(grid.m)*grid.cell>=0.15-grid.cell,"the grid stops at %v m",f32(grid.m)*grid.cell)
    // The liquid of the grid against what its wet columns hold up to the level.
    columns:=0
    for k in 0..<int(grid.n) {for i in 0..<int(grid.n) {if grid.solid[vof_cell(i,0,k)]==0 {columns+=1}}}
    volume,_:=grid_volume(grid)
    held:=f32(volume)
    want:=f32(columns)*grid.cell*grid.cell*level
    testing.expectf(t,abs(held-want)<0.02*want,"%v m3 in the grid against %v",held,want)
}

// A fifth vessel of fluid in a world of VOF_GRIDS moves as its sheet; one that goes lets go of its grid.
@(test)
the_grids_of_volumes_of_fluid_are_few :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    glasses:[VOF_GRIDS+1]Glass
    for &g in glasses {g=glass_make(&w,{{0.05,0},{0.05,0.1}},PI*0.05*0.05*0.05,8)}
    for g in glasses[:VOF_GRIDS] {testing.expect(t,glass_grid(&w,g)!=nil)}
    testing.expect(t,glass_grid(&w,glasses[VOF_GRIDS])==nil,"no grid left")
    _,index:=fluid_read(&w,glasses[VOF_GRIDS].fluid)
    testing.expect(t,fluid_sheet(&w,index)!=nil,"it has its sheet")
    fluid_destroy(&w,glasses[0].fluid)
    again:=glass_make(&w,{{0.05,0},{0.05,0.1}},PI*0.05*0.05*0.05,8)
    testing.expect(t,glass_grid(&w,again)!=nil,"the grid let go is taken again")
}

// A beaker of 16, 24 and 32 cells, shaken at about its frequency: what a step of its volume of fluid takes, on one thread.
@(test)
bench_vof :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    for threads in ([]int{1,4}) {for form in Vof_Form {for cells in ([]u32{16,24,32}) {
        w:=new(World)
        defer free(w)
        if !vof_world(w,threads>1?&pool:nil) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        glass:=glass_make(w,{{0.08,0},{0.08,0.2}},PI*0.08*0.08*0.12,cells,form)
        STEPS::240
        times:[STEPS]f64
        for step in 0..<STEPS {
            glass.desc.position.x=0.01*f32(cmath.sin(f64(step)*0.25))
            fluid_set(w,glass.fluid,glass.desc,glass.points[:glass.count])
            lap:=time.tick_now()
            fluid_sloshes_step(w,1.0/60)
            times[step]=time.duration_milliseconds(time.tick_since(lap))
        }
        slice.sort(times[:])
        fmt.printfln("BENCH volume of fluid %v %d cells across, %d threads: the step %.2f ms median (best %.2f), %.1f substeps a step, %.1f conjugate gradients or %.1f passes a substep",form,cells,threads,times[STEPS/2],times[0],f64(w.stats.vof_substeps)/STEPS,f64(w.stats.vof_krylov)/f64(max(w.stats.vof_substeps,1)),f64(w.stats.vof_passes)/f64(max(w.stats.vof_substeps,1)))
    }}}
}

// The gallery's beaker of water (16 cells) shaken as bench_vof shakes it, by its form and its forces past gravity:
// what a step takes, on one thread and on four, how much F was cut back into [0, 1] and how its volume ends.
@(test)
bench_vof_forces :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    for threads in ([]int{1,4}) {for form in Vof_Form {for forces in Vof_Forces {
        w:=new(World)
        defer free(w)
        if !vof_world(w,threads>1?&pool:nil) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        glass:=glass_make(w,{{0.08,0},{0.08,0.2}},PI*0.08*0.08*0.12,16,form,forces,998.2,1.0016e-3,0.07275)
        STEPS::240
        times:[STEPS]f64
        for step in 0..<STEPS {
            glass.desc.position.x=0.01*f32(cmath.sin(f64(step)*0.25))
            fluid_set(w,glass.fluid,glass.desc,glass.points[:glass.count])
            lap:=time.tick_now()
            fluid_sloshes_step(w,1.0/60)
            times[step]=time.duration_milliseconds(time.tick_since(lap))
        }
        total:=f64(0)
        for x in times {total+=x}
        slice.sort(times[:])
        liquid:=f64(PI*0.08*0.08*0.12)
        end,_:=grid_volume(glass_grid(w,glass))
        fmt.printfln("BENCH volume of fluid %v, forces %v, %d threads: the step %.2f ms median (best %.2f, mean %.2f), %.1f substeps a step; %.3f %% of the liquid clipped into [0, 1] over the run, %+.3f %% of its volume after it",form,forces,threads,times[STEPS/2],times[0],total/STEPS,f64(w.stats.vof_substeps)/STEPS,100*w.stats.vof_clipped/liquid,100*(end/liquid-1))
    }}}
}

// The gallery's poured beaker (16 cells, Complete, 5 cL/s from 25 cm over its rim) for 4 s, by its pour's form: what
// a step takes on one thread, and its substeps.
@(test)
bench_vof_pour :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    for form in Pour_Form {
        w:=new(World)
        defer free(w)
        if !vof_world(w,nil) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        glass:=glass_make(w,{{0.08,0},{0.08,0.2}},PI*0.08*0.08*0.12,16,.Complete,.None,998.2,1.0016e-3,0.07275)
        glass.desc.pour,glass.desc.pour_height,glass.desc.pour_spout,glass.desc.pour_form,glass.desc.ambient=5e-5,0.45,0.01,form,1.204
        fluid_set(w,glass.fluid,glass.desc,glass.points[:glass.count])
        STEPS::240
        times:[STEPS]f64
        for step in 0..<STEPS {
            lap:=time.tick_now()
            fluid_sloshes_step(w,1.0/60)
            times[step]=time.duration_milliseconds(time.tick_since(lap))
        }
        slice.sort(times[:])
        fmt.printfln("BENCH poured volume of fluid, %v: the step %.2f ms median (best %.2f), %.1f substeps a step, %d steps unfinished",form,times[STEPS/2],times[0],f64(w.stats.vof_substeps)/STEPS,w.stats.vof_dropped)
    }
}

// A world for volumes of fluid, its work split among the workers of a pool, or on this thread without one.
@(private="file")
vof_world :: proc(w:^World,pool:^Test_Pool) -> bool {
    desc:=world_desc_default()
    desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=64,64,256,8
    desc.hull_capacity,desc.mesh_capacity,desc.heightfield_capacity,desc.event_capacity=8,4,2,256
    if pool!=nil {
        desc.worker_count=pool.workers
        desc.parallel_for=test_pool_parallel_for
        desc.parallel_user=pool
    }
    return world_init(w,desc)
}

// A shaken beaker of each form steps to the same bits with its work split among four workers as on one thread.
@(test)
the_volume_of_fluid_split_among_workers_gives_the_same_bits :: proc(t:^testing.T) {
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    for form in Vof_Form {
        a,b:=new(World),new(World)
        defer free(a)
        defer free(b)
        if !testing.expect(t,vof_world(a,nil) && vof_world(b,&pool)) {return}
        defer world_destroy(a)
        defer world_destroy(b)
        glasses:[2]Glass
        for &w,i in ([]^World{a,b}) {
            world_set_gravity(w,{0,-9.81,0})
            glasses[i]=glass_make(w,{{0.08,0},{0.08,0.2}},PI*0.08*0.08*0.12,24,form)
        }
        for step in 0..<60 {
            for w,i in ([]^World{a,b}) {
                glasses[i].desc.position.x=0.01*f32(cmath.sin(f64(step)*0.25))
                fluid_set(w,glasses[i].fluid,glasses[i].desc,glasses[i].points[:glasses[i].count])
                fluid_sloshes_step(w,1.0/60)
            }
        }
        ga,gb:=glass_grid(a,glasses[0]),glass_grid(b,glasses[1])
        if !testing.expect(t,ga!=nil && gb!=nil) {return}
        moving:=false
        for q in ga.u {moving||=q!=0}
        testing.expectf(t,moving && ga.f==gb.f && ga.u==gb.u && ga.v==gb.v && ga.w==gb.w && ga.p==gb.p,"%v: the split changed the volume of fluid",form)
    }
}

// The form Complete, its pressure by multigrid, on 32 cells: still water stays still, and a deep beaker tilted
// rings within 5 % of Dodge eq. 1.40, keeping its volume within 2 %.
@(test)
the_complete_volume_of_fluid_holds_still_and_rings_as_dodge_says :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,h,g:f32=0.08,0.12,9.81
    world_set_gravity(&w,{0,-g,0})
    glass:=glass_make(&w,{{R,0},{R,0.2}},PI*R*R*h,32,.Complete)
    grid:=glass_grid(&w,glass)
    if !testing.expect(t,grid!=nil && grid.form==.Complete) {return}
    _,index:=fluid_read(&w,glass.fluid)
    sheet:=fluid_sheet(&w,index)
    for _ in 0..<30 {vof_step(&w,int(index),grid,sheet,{},g,1.0/60)}
    _,fastest:=grid_volume(grid)
    testing.expectf(t,fastest<2*VOF_SOLVED,"still water flows at %v m/s",fastest)
    n,m:=int(grid.n),int(grid.m)
    for k in 0..<n {for j in 0..<m {for i in 0..<n {
        c:=vof_cell(i,j,k)
        if grid.solid[c]!=0 {continue}
        x:=-grid.half+(f32(i)+0.5)*grid.cell
        grid.f[c]=clamp((h+0.004*x/R-f32(j)*grid.cell)/grid.cell,0,1)
    }}}
    start,_:=grid_volume(grid)
    dt:=f32(1.0/120)
    STEPS::300
    waves:[STEPS]f32
    for i in 0..<STEPS {
        vof_step(&w,int(index),grid,sheet,{},g,dt)
        height,_,_:=fluid_surface(&w,glass.fluid,0.85*R,0)
        waves[i]=height-h
    }
    end,_:=grid_volume(grid)
    testing.expectf(t,abs(end/start-1)<0.02,"volume %v, then %v",start,end)
    strongest,at:f64
    for step in 500..=5000 {
        f:=f64(step)*0.001
        re,im:f64
        for v,i in waves {
            s,c:=cmath.sincos(2*PI*f*f64(i)*f64(dt))
            re+=f64(v)*c
            im+=f64(v)*s
        }
        if re*re+im*im>strongest {strongest,at=re*re+im*im,f}
    }
    omega:=cmath.sqrt(f64(g)*1.841/f64(R)*cmath.tanh(1.841*f64(h)/f64(R)))
    testing.expectf(t,abs(at*2*PI/omega-1)<0.05,"rings at %v Hz, Dodge %v Hz",at,omega/(2*PI))
}


// A block of water let go over the still liquid of a glass lands in it: about its volume, near the speed of a fall
// from that height, under it; still water lands nothing.
@(test)
water_that_falls_into_a_volume_of_fluid_lands :: proc(t:^testing.T) {
    R,h,g:f32=0.08,0.04,9.81
    run :: proc(t:^testing.T,R,h,g:f32,block:bool) -> (landed:f32,speed:f32,at:[2]f32,volume:f32) {
        w:World
        testing.expect(t,test_world(&w))
        defer world_destroy(&w)
        glass:=glass_make(&w,{{R,0},{R,0.2}},PI*R*R*h)
        grid:=glass_grid(&w,glass)
        if !testing.expect(t,grid!=nil) {return}
        n,m:=int(grid.n),int(grid.m)
        dx:=grid.cell
        // A block 2 cm on a side, its middle 2 cm off the axis along x and 8 cm over the floor.
        for k in 0..<n {for j in 0..<m {for i in 0..<n {
            c:=vof_cell(i,j,k)
            if grid.solid[c]!=0 {continue}
            x,y,z:=-grid.half+(f32(i)+0.5)*dx,(f32(j)+0.5)*dx,-grid.half+(f32(k)+0.5)*dx
            if block && abs(x-0.02)<0.01 && abs(z)<0.01 && abs(y-0.08)<0.01 {
                grid.f[c]=1
                volume+=dx*dx*dx
            }
        }}}
        _,index:=fluid_read(&w,glass.fluid)
        sheet:=fluid_sheet(&w,index)
        weighted:[2]f32
        for _ in 0..<40 {
            w.vof_landings={}
            vof_step(&w,int(index),grid,sheet,{},g,1.0/60)
            out:[8]Fluid_Landing
            for l in out[:fluid_landings(&w,out[:])] {
                landed+=l.volume
                speed+=l.volume*l.speed
                weighted+=l.volume*l.at.xz // the glass stands on the origin
            }
        }
        if landed>0 {at,speed=weighted/landed,speed/landed}
        return
    }
    still,_,_,_:=run(t,R,h,g,false)
    testing.expectf(t,still==0,"still water landed %v m3",still)
    landed,speed,at,volume:=run(t,R,h,g,true)
    testing.expectf(t,landed>0.5*volume && landed<1.5*volume,"landed %v m3 of a block of %v",landed,volume)
    fall:=cmath.sqrt(2*g*(0.07-h))
    testing.expectf(t,speed>0.6*fall && speed<1.3*fall,"lands at %v m/s, a free fall %v",speed,fall)
    testing.expectf(t,abs(at.x-0.02)<0.01 && abs(at.y)<0.01,"lands at %v",at)
}

// The surface of a beaker 16 cm across tilted 4 mm at the wall and let go, rung for 2.5 s: in glycerol (1.41 Pa s,
// 1261 kg/m3, nu 1.1e-3 m2/s: 70 times what Hirt & Nichols' explicit limit allows a substep at its 6.7 mm cells) its
// wave dies within the first half second, the implicit viscous term stable at any step; water with its viscosity
// rings on nearly as without (its nu is a thousandth of glycerol's), at the same frequency.
@(test)
a_viscous_volume_of_fluid_rings_down :: proc(t:^testing.T) {
    ring :: proc(t:^testing.T,forces:Vof_Forces,density,viscosity:f32) -> (late:f32,finite:bool) {
        w:World
        testing.expect(t,test_world(&w))
        defer world_destroy(&w)
        R,h,g:f32=0.08,0.12,9.81
        world_set_gravity(&w,{0,-g,0})
        glass:=glass_make(&w,{{R,0},{R,0.2}},PI*R*R*h,forces=forces,density=density,viscosity=viscosity)
        grid:=glass_grid(&w,glass)
        if !testing.expect(t,grid!=nil) {return}
        n,m:=int(grid.n),int(grid.m)
        for k in 0..<n {for j in 0..<m {for i in 0..<n {
            c:=vof_cell(i,j,k)
            if grid.solid[c]!=0 {continue}
            x:=-grid.half+(f32(i)+0.5)*grid.cell
            grid.f[c]=clamp((h+0.004*x/R-f32(j)*grid.cell)/grid.cell,0,1)
        }}}
        _,index:=fluid_read(&w,glass.fluid)
        sheet:=fluid_sheet(&w,index)
        finite=true
        for i in 0..<300 {
            vof_step(&w,int(index),grid,sheet,{},g,1.0/120)
            height,_,_:=fluid_surface(&w,glass.fluid,0.85*R,0)
            if !(abs(height)<1) {finite=false}
            if i>=200 {late=max(late,abs(height-h))}
        }
        return
    }
    still,_:=ring(t,.None,1000,0)
    water,_:=ring(t,.Viscous,998,1.0e-3)
    glycerol,finite:=ring(t,.Viscous,1261,1.41)
    testing.expectf(t,finite,"glycerol stays finite")
    testing.expectf(t,glycerol<0.2*still,"glycerol's wave after 1.7 s: %v m, inviscid %v m",glycerol,still)
    testing.expectf(t,water>0.7*still,"water's: %v m, inviscid %v m",water,still)
}

// The curvature of a ball of liquid 6 cells across (Brackbill et al. 1992, eqs. 35-37 on the mollified fraction): in
// the cells of its transition region, 2 / R within a fifth; and still water with its surface tension stays still,
// its flat surface pushed by none.
@(test)
the_continuum_surface_force_sees_a_ball_curve :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,h,g:f32=0.08,0.12,9.81
    world_set_gravity(&w,{0,-g,0})
    glass:=glass_make(&w,{{R,0},{R,0.2}},PI*R*R*h,forces=.Capillary,density=998,viscosity=1.0e-3,surface_tension=0.0728)
    grid:=glass_grid(&w,glass)
    if !testing.expect(t,grid!=nil) {return}
    n,m:=int(grid.n),int(grid.m)
    dx:=grid.cell
    // Still first.
    _,index:=fluid_read(&w,glass.fluid)
    sheet:=fluid_sheet(&w,index)
    for _ in 0..<60 {vof_step(&w,int(index),grid,sheet,{},g,1.0/60)}
    _,fastest:=grid_volume(grid)
    testing.expectf(t,fastest<2*VOF_SOLVED,"still water with surface tension moves at %v m/s",fastest)
    // A ball of radius 6 cells about the middle of the grid, its F the share of 8^3 points of each cell in it.
    radius:=6*dx
    middle:=[3]f32{0,f32(m/2)*dx,0}
    for k in 0..<n {for j in 0..<m {for i in 0..<n {
        c:=vof_cell(i,j,k)
        if grid.solid[c]!=0 {continue}
        inside:=0
        for a in 0..<8 do for b in 0..<8 do for d in 0..<8 {
            p:=[3]f32{-grid.half+(f32(i)+(f32(a)+0.5)/8)*dx,(f32(j)+(f32(b)+0.5)/8)*dx,-grid.half+(f32(k)+(f32(d)+0.5)/8)*dx}-middle
            if p.x*p.x+p.y*p.y+p.z*p.z<radius*radius {inside+=1}
        }
        grid.f[c]=f32(inside)/512
    }}}
    job:=Vof_Job{w=&w,g=grid,sc=w.vof_scratch,n=n,m=m,rows=m,dx=dx}
    vof_parallel(&job,n,1,vof_mollify)
    vof_parallel(&job,n,1,vof_normals)
    vof_parallel(&job,n,1,vof_curvature)
    sum,count:f64
    for c in 0..<VOF_C {
        q:=w.vof_scratch.x[c]
        if grid.solid[c]!=0 || q<0.2 || q>0.8 {continue}
        sum+=f64(w.vof_scratch.residual[c])
        count+=1
    }
    mean:=sum/max(count,1)
    want:=2/f64(radius)
    testing.expectf(t,count>0 && abs(mean/want-1)<0.2,"mean curvature %v 1/m over %v cells, 2/R %v",mean,count,want)
}

// Every wet column of the sheet a volume of fluid draws holds the liquid's level: still water 2 cm deep in a cup
// 8 cm across, 16 cells to the sheet's 32, after a step: each within a cell of 2 cm, those at the wall whose middle
// falls in a wall column of the grid too (they once took 0, drawn as teeth down to the bottom).
@(test)
the_sheet_of_a_volume_of_fluid_holds_its_level_at_the_wall :: proc(t:^testing.T) {
    w:World
    testing.expect(t,test_world(&w))
    defer world_destroy(&w)
    R,h,g:f32=0.04,0.02,9.81
    world_set_gravity(&w,{0,-g,0})
    glass:=glass_make(&w,{{R,0},{R,0.1}},PI*R*R*h,cells=16)
    grid:=glass_grid(&w,glass)
    if !testing.expect(t,grid!=nil) {return}
    _,index:=fluid_read(&w,glass.fluid)
    sheet:=fluid_sheet(&w,index)
    grid.u[vof_fu(8,1,8)]=0.01 // a stir, so the step is not skipped as still
    vof_step(&w,int(index),grid,sheet,{},g,1.0/60)
    worst:=f32(0)
    for c in 0..<SHALLOW_CELLS*SHALLOW_CELLS {
        if sheet.wet[c]==0 {continue}
        worst=max(worst,abs(sheet.h[c]-h))
    }
    testing.expectf(t,worst<grid.cell,"a wet column of the sheet is %v m off the level %v (a cell %v)",worst,h,grid.cell)
}

// Poured into, a volume of fluid gains what is poured; past its rim the rest spills, and no cell holds liquid over
// it. The pour starting, and each rise of it by POUR_DISTURBANCE, lands the air of one cavity over what it takes in
// steadily, as in a sheet.
@(test)
a_pour_fills_a_volume_of_fluid_and_spills_at_its_rim :: proc(t:^testing.T) {
    w:=new(World)
    defer free(w)
    if !testing.expect(t,test_world(w)) {return}
    defer world_destroy(w)
    world_set_gravity(w,{0,-9.81,0})
    R,rim:f32=0.08,0.06
    glass:=glass_make(w,{{R,0},{R,rim}},PI*R*R*0.02,16)
    g:=glass_grid(w,glass)
    if !testing.expect(t,g!=nil) {return}
    start,_:=grid_volume(g)
    air:[3]f32
    for pour,s in ([3]f32{2e-4,2e-4,3e-4}) {
        glass.desc.pour,glass.desc.pour_height=pour,0.2
        testing.expect(t,fluid_set(w,glass.fluid,glass.desc,glass.points[:glass.count]))
        g=glass_grid(w,glass)
        world_step(w,1.0/60)
        out:[4]Fluid_Landing
        for l in out[:fluid_landings(w,out[:])] {if l.kind==.Air {air[s]+=l.volume}}
    }
    testing.expectf(t,air[1]>0 && air[0]>2*air[1] && air[2]>2*air[1],"air landed each step: %v",air)
    glass.desc.pour=2e-4
    testing.expect(t,fluid_set(w,glass.fluid,glass.desc,glass.points[:glass.count]))
    g=glass_grid(w,glass)
    before,_:=grid_volume(g)
    for _ in 0..<30 {world_step(w,1.0/60)}
    filled,_:=grid_volume(g)
    testing.expectf(t,abs(f32(filled-before)/(2e-4*0.5)-1)<0.02,"poured %v m3 in half a second",filled-before)
    for _ in 0..<240 {world_step(w,1.0/60)}
    full,_:=grid_volume(g)
    // What the cells of the grid hold up to the rim: its circle of square columns is not the glass's.
    worst,holds:f32
    for k in 0..<int(g.n) {for j in 0..<int(g.m) {for i in 0..<int(g.n) {
        c:=vof_cell(i,j,k)
        if g.solid[c]!=0 {continue}
        holds+=clamp(rim/g.cell-f32(j),0,1)*g.cell*g.cell*g.cell
        if g.f[c]>VOF_EMPTY {worst=max(worst,f32(j)*g.cell+g.f[c]*g.cell-rim)}
    }}}
    testing.expectf(t,worst<=1e-6,"liquid %v m over the rim",worst)
    // Full but for the waves the pour keeps raising at the rim, as a sheet (0.9 of what it holds).
    testing.expectf(t,full>0.9*f64(holds) && full>start,"full: %v m3 of %v",full,holds)
}

// The gallery's beaker of water shaken hard for two seconds: Bounded moves F by flux-corrected transport, so next
// to nothing is cut back into [0, 1] and its volume holds within 1 %, where Minimal's unsolved pressure loses
// water and Complete still cuts some back.
@(test)
a_bounded_volume_of_fluid_keeps_its_water :: proc(t:^testing.T) {
    clipped,kept:[Vof_Form]f64
    for form in Vof_Form {
        w:=new(World)
        defer free(w)
        if !testing.expect(t,test_world(w)) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        liquid:=f64(PI*0.08*0.08*0.12)
        glass:=glass_make(w,{{0.08,0},{0.08,0.2}},f32(liquid),16,form)
        for step in 0..<120 {
            glass.desc.position.x=0.01*f32(cmath.sin(f64(step)*0.25))
            fluid_set(w,glass.fluid,glass.desc,glass.points[:glass.count])
            fluid_sloshes_step(w,1.0/60)
        }
        g:=glass_grid(w,glass)
        if !testing.expect(t,g!=nil) {return}
        end,_:=grid_volume(g)
        clipped[form],kept[form]=w.stats.vof_clipped/liquid,end/liquid
        for q,c in g.f {if g.solid[c]==0 {testing.expectf(t,q>=0 && q<=1,"%v: F %v",form,q)}}
    }
    testing.expectf(t,clipped[.Bounded]<1e-4 && abs(kept[.Bounded]-1)<0.01,"Bounded: %v cut back, %v kept",clipped[.Bounded],kept[.Bounded])
    testing.expectf(t,clipped[.Bounded]<0.1*clipped[.Complete] && clipped[.Complete]<clipped[.Minimal],"cut back: %v",clipped)
}

// Water in a glass 2 cm across, 1.25 mm cells (under its capillary length, 2.7 mm), Capillary for three seconds:
// wetting the wall (cos 0.9, 26 degrees) it climbs it, the column at the wall over the middle's, within the first
// second; not wetting it (cos -0.77, 140 degrees, within mercury's on glass) it falls away from it, slower, as only the pressure
// of the liquid moves it down (a pull up takes the free surface with it); at 90 degrees (0) it stays level.
@(test)
a_contact_angle_draws_a_meniscus :: proc(t:^testing.T) {
    rise :: proc(t:^testing.T,wetting:f32) -> f32 {
        w:=new(World)
        defer free(w)
        if !testing.expect(t,test_world(w)) {return 0}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        R:=f32(0.01)
        glass:Glass
        glass.points[0].position,glass.points[1].position={R,0,0},{R,0.02,0}
        glass.count=2
        glass.desc={shape=.Vessel,density=998.2,viscosity=1.0016e-3,surface_tension=0.07275,volume=PI*R*R*0.01,motion=.Vof,cells=16,form=.Complete,forces=.Capillary,wetting=wetting}
        glass.fluid=fluid_create(w,glass.desc,glass.points[:2])
        _,index:=fluid_read(w,glass.fluid)
        g:=fluid_vof(w,index)
        if !testing.expect(t,g!=nil) {return 0}
        sheet:=fluid_sheet(w,index)
        column :: proc(g:^Vof_Grid,i,k:int) -> f32 {
            sum:=f32(0)
            for j in 0..<int(g.m) {if c:=vof_cell(i,j,k);g.solid[c]==0 {sum+=g.f[c]}}
            return sum*g.cell
        }
        n:=int(g.n)
        wall:=0
        for wall<n && g.solid[vof_cell(wall,int(g.m)-1,n/2)]!=0 {wall+=1}
        for _ in 0..<180 {vof_step(w,int(index),g,sheet,{},9.81,1.0/60)}
        return column(g,wall,n/2)-column(g,n/2,n/2)
    }
    wet,dry,square:=rise(t,0.9),rise(t,-0.77),rise(t,0)
    testing.expectf(t,wet>0.25*1.25e-3 && dry< -0.25*1.25e-3 && abs(square)<0.1*1.25e-3,"the wall's column over the middle's: wetting %v m, not %v m, at 90 degrees %v m",wet,dry,square)
}

// Poured as a Stream, a glass takes the same volume as from a Source, but the stream pushes the water under it down,
// near the speed it meets it at (3.2 m/s from 20 cm); a Source moves it far slower.
@(test)
a_poured_stream_pushes_the_liquid :: proc(t:^testing.T) {
    run :: proc(t:^testing.T,form:Pour_Form) -> (gained:f64,down:f32) {
        w:=new(World)
        defer free(w)
        if !testing.expect(t,test_world(w)) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        glass:=glass_make(w,{{0.08,0},{0.08,0.2}},PI*0.08*0.08*0.06,16)
        glass.desc.pour,glass.desc.pour_height,glass.desc.pour_form=2e-4,0.2,form
        testing.expect(t,fluid_set(w,glass.fluid,glass.desc,glass.points[:glass.count]))
        g:=glass_grid(w,glass)
        if !testing.expect(t,g!=nil) {return}
        start,_:=grid_volume(g)
        for _ in 0..<15 {
            world_step(w,1.0/60)
            for k in int(g.n)/2-1..=int(g.n)/2 {for i in int(g.n)/2-1..=int(g.n)/2 {for j in 1..<int(g.m) {
                down=min(down,g.v[vof_fv(i,j,k)])
            }}}
        }
        end,_:=grid_volume(g)
        return end-start,down
    }
    source,slow:=run(t,.Source)
    stream,fast:=run(t,.Stream)
    testing.expectf(t,abs(stream/source-1)<0.02,"gained %v m3 as a Stream, %v from a Source",stream,source)
    testing.expectf(t,fast< -1 && fast< 3*slow,"down %v m/s as a Stream, %v from a Source",fast,slow)
}

// OpenFOAM's damBreak case (interFoam, laminar), studied for its geometry only: a tank 0.584 m wide, a column of
// water 0.1461 m wide and 0.292 m high against its -x wall, n^2 = 2, which is Martin & Moyce's (1952, part IV,
// Phil. Trans. A 244:312) table 2. As a box two cells deep with a gate, the gate lifted at rest: the front, Z = x / a
// from the back wall, is timed at T = n t sqrt(g / a). Martin & Moyce, a = 2 1/4 in, means of their runs (table 2,
// p. 317, normalized at Z = 1.44, T = 1.19): Z 2.33 at 1.98, 3.00 at 2.51, 3.44 at 2.83. Here the time from 1.44 to
// each, on 32 cells (8 across the column), Bounded, within 20 % (0.72, 1.40 and 1.69 against 0.79, 1.32 and 1.64);
// the volume within 2 % through its run up the far wall (the tank as high as OpenFOAM's, so none spills).
@(test)
a_dam_breaks_in_a_box_as_martin_and_moyce_measured :: proc(t:^testing.T) {
    w:=new(World)
    defer free(w)
    if !testing.expect(t,test_world(w)) {return}
    defer world_destroy(w)
    world_set_gravity(w,{0,-9.81,0})
    a,half,dx:=f32(0.1461),f32(0.292),f32(0.584)/32
    points:[2]Path_Point
    points[0].position,points[1].position={half,0,0},{half,0.584,0}
    desc:=Fluid_Desc{shape=.Vessel,density=998.2,volume=a*2*a*2*dx,motion=.Vof,cells=32,form=.Bounded,box=dx,gate=a-half}
    fluid:=fluid_create(w,desc,points[:])
    _,index:=fluid_read(w,fluid)
    g:=fluid_vof(w,index)
    if !testing.expect(t,g!=nil) {return}
    start,_:=grid_volume(g)
    desc.gate_open=true
    testing.expect(t,fluid_set(w,fluid,desc,points[:]))
    front :: proc(g:^Vof_Grid) -> f32 {
        far:=f32(0)
        k:=int(g.n)/2
        for i in 0..<int(g.n) {
            if c:=vof_cell(i,0,k);g.solid[c]==0 && g.f[c]>=0.5 {far=max(far,f32(i+1)*g.cell)}
        }
        return far
    }
    marks:=[4]f32{1.44,2.33,3.00,3.44}
    measured:=[4]f32{1.19,1.98,2.51,2.83}
    seen:[4]f32
    met:f32
    for step in 1..=240 {
        world_step(w,1.0/240)
        met=max(met,w.fluids[index].impact)
        z:=front(g)/a
        for m,i in marks {if seen[i]==0 && z>=m {seen[i]=f32(step)/240*cmath.sqrt(f32(2))*cmath.sqrt(9.81/a)}}
    }
    for i in 1..<4 {
        ours,theirs:=seen[i]-seen[0],measured[i]-measured[0]
        testing.expectf(t,seen[i]>0 && abs(ours/theirs-1)<0.2,"Z %v reached %v after Z 1.44 (T), measured %v",marks[i],ours,theirs)
    }
    end,_:=grid_volume(g)
    testing.expectf(t,abs(end/start-1)<0.02,"volume %v, then %v",start,end)
    // Its front meets the far wall, at about the speed of the surge, past a free fall across a cell.
    testing.expectf(t,met>0.5,"met the far wall at %v m/s",met)
}

// A pocket of air under the water against the wall of a still beaker, one cell, is trapped air (water over it,
// across from the wall and under it) that grew past a quarter of a cell: it rings once (fluid_landings, as a
// hemisphere of its volume), and not the next step it stays. Water moving at the wall faster than a free fall across
// a cell meets it; slower, it does not.
@(test)
a_wave_against_the_wall_meets_it_and_traps_air :: proc(t:^testing.T) {
    w:=new(World)
    defer free(w)
    if !testing.expect(t,test_world(w)) {return}
    defer world_destroy(w)
    world_set_gravity(w,{0,-9.81,0})
    glass:=glass_make(w,{{0.08,0},{0.08,0.2}},PI*0.08*0.08*0.12,16)
    _,index:=fluid_read(w,glass.fluid)
    g:=fluid_vof(w,index)
    if !testing.expect(t,g!=nil) {return}
    f:=&w.fluids[index]
    n:=int(g.n)
    k:=n/2
    i:=0
    for i<n && g.solid[vof_cell(i,int(g.m)-1,k)]!=0 {i+=1}
    dx:=g.cell
    vof_walls_met(w,int(index),g)
    testing.expectf(t,f.pocket==0 && f.pocket_new==0 && f.impact==0,"at rest: pocket %v, impact %v",f.pocket,f.impact)
    g.f[vof_cell(i,3,k)]=0
    vof_walls_met(w,int(index),g)
    testing.expectf(t,abs(f.pocket/(dx*dx*dx)-1)<1e-4 && f.pocket_new==f.pocket,"pocket %v of a cell %v",f.pocket,dx*dx*dx)
    out:[4]Fluid_Landing
    found:=false
    for l in out[:fluid_landings(w,out[:])] {
        if l.kind==.Pocket {found=abs(l.radius/cmath.pow(3*dx*dx*dx/(2*PI),1.0/3)-1)<1e-4}
    }
    testing.expect(t,found,"the pocket rings as its hemisphere")
    // As Topliss et al. take it: one cell of air in one wall cell is a semicircle of radius dx sqrt(2/pi), its middle
    // 3.5 cells over the floor and the rest of the 0.12 m of water over it.
    testing.expectf(t,abs(f.pocket_section/(dx*cmath.sqrt(f32(2/PI)))-1)<1e-4,"section %v",f.pocket_section)
    testing.expectf(t,abs(f.pocket_under-3.5*dx)<1e-4*dx,"d %v of %v",f.pocket_under,3.5*dx)
    testing.expectf(t,abs(f.pocket_over-(0.12-3.5*dx))<0.05*dx,"h %v of %v",f.pocket_over,0.12-3.5*dx)
    vof_walls_met(w,int(index),g)
    testing.expect_value(t,f.pocket_new,0)
    // The cell by the -x wall: its water toward it through the face across, at 1 m/s and at a tenth of a free fall.
    g.u[vof_fu(i+1,1,k)]=-1
    vof_walls_met(w,int(index),g)
    testing.expectf(t,f.impact==1 && f.impact_volume>0,"impact %v, %v m3",f.impact,f.impact_volume)
    g.u[vof_fu(i+1,1,k)]=-0.1*cmath.sqrt(2*9.81*dx)
    vof_walls_met(w,int(index),g)
    testing.expect_value(t,f.impact,0)
}

// A dam held by its gate on a grid coarser than the sheet (16 cells, the gallery's): the gate's column is a wall
// however narrow the sheet's wall of it, so the column of water stands still and meets no wall.
@(test)
a_held_dam_stands_on_a_coarse_grid :: proc(t:^testing.T) {
    w:=new(World)
    defer free(w)
    if !testing.expect(t,test_world(w)) {return}
    defer world_destroy(w)
    world_set_gravity(w,{0,-9.81,0})
    a,half:=f32(0.1461),f32(0.292)
    points:[2]Path_Point
    points[0].position,points[1].position={half,0,0},{half,0.584,0}
    fluid:=fluid_create(w,{shape=.Vessel,density=998.2,volume=a*2*a*0.1,motion=.Vof,cells=16,form=.Complete,box=0.05,gate=a-half},points[:])
    _,index:=fluid_read(w,fluid)
    g:=fluid_vof(w,index)
    if !testing.expect(t,g!=nil) {return}
    met:f32
    for _ in 0..<30 {
        world_step(w,1.0/60)
        met=max(met,w.fluids[index].impact)
    }
    _,fastest:=grid_volume(g)
    testing.expectf(t,fastest<0.05 && met==0,"it flows at %v m/s, meets a wall at %v",fastest,met)
}
