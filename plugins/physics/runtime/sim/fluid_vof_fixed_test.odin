package mirai_physics

import cmath "core:math"
import "core:fmt"
import "core:slice"
import "core:time"
import "core:testing"

// A beaker of R (m) filled to 12 cm, its volume of fluid of `cells` stepped as mode says; its grid.
@(private="file")
beaker :: proc(w:^World,radius:f32,cells:u32,mode:Vof_Mode,form:=Vof_Form.Minimal) -> (fluid:Fluid_Handle,desc:Fluid_Desc,points:[2]Path_Point,g:^Vof_Grid) {
    points[0].position,points[1].position={radius,0,0},{radius,0.2,0}
    desc={shape=.Vessel,density=1000,volume=PI*radius*radius*0.12,motion=.Vof,cells=cells,form=form,mode=mode}
    fluid=fluid_create(w,desc,points[:])
    _,index:=fluid_read(w,fluid)
    if index>=0 {g=fluid_vof(w,index)}
    return
}

// The volume of a grid (m3) and its fastest face of a cell at least half full (m/s).
@(private="file")
fixed_volume :: proc(g:^Vof_Grid) -> (volume:f64,fastest:f32) {
    for q,c in g.f {if g.solid[c]==0 {volume+=f64(q)}}
    for k in 0..<int(g.n) {
        for j in 0..<int(g.m) {
            for i in 0..<int(g.n) {
                c:=vof_cell(i,j,k)
                if g.solid[c]!=0 || g.f[c]<0.5 {continue}
                for side in 0..<6 {fastest=max(fastest,abs(vof_face_out(g,i,j,k,side)))}
            }
        }
    }
    return volume*f64(g.cell*g.cell*g.cell),fastest
}

// Still water in a beaker stepped in fixed point stays still and keeps its water, at 16, 24 and 32 cells: as the
// float Minimal does, under twice VOF_SOLVED.
@(test)
still_water_in_a_fixed_volume_of_fluid_stays_still :: proc(t:^testing.T) {
    for cells in ([]u32{16,24,32}) {
        w:=new(World)
        defer free(w)
        if !testing.expect(t,test_world(w)) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        fluid,_,_,g:=beaker(w,0.0835,cells,.Gpu_Synced)
        if !testing.expectf(t,g!=nil && g.mode==.Gpu_Synced,"%d cells: a synced grid",cells) {return}
        start,_:=fixed_volume(g)
        _,index:=fluid_read(w,fluid)
        sheet:=fluid_sheet(w,index)
        for _ in 0..<60 {vof_step(w,int(index),g,sheet,{},9.81,1.0/60)}
        end,fastest:=fixed_volume(g)
        testing.expectf(t,fastest<2*VOF_SOLVED,"%d cells: it flows at %v m/s",cells,fastest)
        testing.expectf(t,abs(end/start-1)<1e-3,"%d cells: volume %v, then %v",cells,start,end)
        testing.expectf(t,w.stats.vof_twin_steps==60 && w.stats.vof_device_steps==0,"%d cells: %d steps on the twin",cells,w.stats.vof_twin_steps)
    }
}

// Martin & Moyce's dam break (as a_dam_breaks_in_a_box_as_martin_and_moyce_measured) in fixed point: its front
// reaches Z = 2.33, 3.00 and 3.44 after Z = 1.44 within 20 % of the times they measured, and within 10 % of the
// float Minimal's; it keeps its water within 2 %.
@(test)
a_fixed_dam_breaks_as_the_float_one :: proc(t:^testing.T) {
    a,half,dx:=f32(0.1461),f32(0.292),f32(0.584)/32
    marks:=[4]f32{1.44,2.33,3.00,3.44}
    measured:=[4]f32{1.19,1.98,2.51,2.83}
    seen:[2][4]f32
    volumes:[2][2]f64
    for mode,run in ([]Vof_Mode{.Cpu,.Gpu_Synced}) {
        w:=new(World)
        defer free(w)
        if !testing.expect(t,test_world(w)) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        points:[2]Path_Point
        points[0].position,points[1].position={half,0,0},{half,0.584,0}
        desc:=Fluid_Desc{shape=.Vessel,density=998.2,volume=a*2*a*2*dx,motion=.Vof,cells=32,form=.Minimal,mode=mode,box=dx,gate=a-half}
        fluid:=fluid_create(w,desc,points[:])
        _,index:=fluid_read(w,fluid)
        g:=fluid_vof(w,index)
        if !testing.expect(t,g!=nil) {return}
        volumes[run][0],_=fixed_volume(g)
        desc.gate_open=true
        testing.expect(t,fluid_set(w,fluid,desc,points[:]))
        for step in 1..=240 {
            world_step(w,1.0/240)
            far:=f32(0)
            for i in 0..<int(g.n) {
                if c:=vof_cell(i,0,int(g.n)/2);g.solid[c]==0 && g.f[c]>=0.5 {far=max(far,f32(i+1)*g.cell)}
            }
            for m,i in marks {if seen[run][i]==0 && far/a>=m {seen[run][i]=f32(step)/240*cmath.sqrt(f32(2))*cmath.sqrt(9.81/a)}}
        }
        volumes[run][1],_=fixed_volume(g)
    }
    for i in 1..<4 {
        float,fixed,theirs:=seen[0][i]-seen[0][0],seen[1][i]-seen[1][0],measured[i]-measured[0]
        testing.expectf(t,seen[1][i]>0 && abs(fixed/theirs-1)<0.2,"Z %v reached %v after Z 1.44 (T), measured %v",marks[i],fixed,theirs)
        testing.expectf(t,abs(fixed/float-1)<0.1,"Z %v reached %v after Z 1.44 (T), %v in float",marks[i],fixed,float)
    }
    testing.expectf(t,abs(volumes[1][1]/volumes[1][0]-1)<0.02,"volume %v, then %v",volumes[1][0],volumes[1][1])
}

// A shaken synced beaker steps to the same bits with its work split among four workers as on one thread, and on a
// device that steps the job as the twin does as on the twin itself; a device that refuses a job leaves it to the
// twin. Each step is counted where it ran.
@(test)
a_fixed_volume_of_fluid_gives_the_same_bits_wherever_it_steps :: proc(t:^testing.T) {
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    Device :: struct {refuse:bool,w:^World,jobs:int}
    device :: proc(user:rawptr,job:^Vof_Device_Job) -> bool {
        d:=(^Device)(user)
        d.jobs+=1
        if d.refuse {return false}
        vof_device_twin(d.w,job)
        return true
    }
    Run :: struct {pool:bool,device:int} // 0 none, 1 one that steps, 2 one that refuses
    runs:=[]Run{{false,0},{true,0},{false,1},{true,2}}
    grids:[4]^Vof_Grid
    worlds:[4]^World
    devices:[4]Device
    defer for w in worlds {
        if w!=nil {world_destroy(w);free(w)}
    }
    for r,i in runs {
        w:=new(World)
        worlds[i]=w
        desc:=world_desc_default()
        desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=64,64,256,8
        desc.hull_capacity,desc.mesh_capacity,desc.heightfield_capacity,desc.event_capacity=8,4,2,256
        if r.pool {desc.worker_count,desc.parallel_for,desc.parallel_user=pool.workers,test_pool_parallel_for,&pool}
        if !testing.expect(t,world_init(w,desc)) {return}
        devices[i]={refuse=r.device==2,w=w}
        if r.device>0 {w.desc.vof_device,w.desc.vof_device_user=device,&devices[i]}
        world_set_gravity(w,{0,-9.81,0})
        fluid,fdesc,points,g:=beaker(w,0.08,24,.Gpu_Synced)
        grids[i]=g
        if !testing.expect(t,g!=nil) {return}
        for step in 0..<40 {
            fdesc.position.x=0.01*f32(cmath.sin(f64(step)*0.25))
            fluid_set(w,fluid,fdesc,points[:])
            fluid_sloshes_step(w,1.0/60)
        }
        stepped:=w.stats.vof_device_steps+w.stats.vof_twin_steps
        testing.expectf(t,stepped>30 && (r.device==1?w.stats.vof_device_steps==stepped:w.stats.vof_twin_steps==stepped),"%v: %d on the device, %d on the twin",r,w.stats.vof_device_steps,w.stats.vof_twin_steps)
        testing.expectf(t,r.device==0 || devices[i].jobs==stepped,"%v: the device was asked %d times",r,devices[i].jobs)
    }
    moving:=false
    for q in grids[0].u {moving||=q!=0}
    testing.expect(t,moving,"the beaker sloshes")
    for g,i in grids[1:] {
        a:=grids[0]
        testing.expectf(t,a.f==g.f && a.u==g.u && a.v==g.v && a.w==g.w && a.p==g.p,"%v: other bits than on one thread",runs[i+1])
    }
}

// bench_vof's beaker (16 cm across, 12 cm of water, shaken at about its frequency) at 16, 24 and 32 cells, on one
// thread and on four: what a step takes in float (Cpu, Minimal) and in fixed point on the CPU's twin (Gpu_Synced
// with no device), and their substeps.
@(test)
bench_vof_fixed :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    for threads in ([]int{1,4}) {for mode in ([]Vof_Mode{.Cpu,.Gpu_Synced}) {for cells in ([]u32{16,24,32}) {
        w:=new(World)
        defer free(w)
        desc:=world_desc_default()
        desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=64,64,256,8
        desc.hull_capacity,desc.mesh_capacity,desc.heightfield_capacity,desc.event_capacity=8,4,2,256
        if threads>1 {desc.worker_count,desc.parallel_for,desc.parallel_user=pool.workers,test_pool_parallel_for,&pool}
        if !world_init(w,desc) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        fluid,fdesc,points,_:=beaker(w,0.08,cells,mode)
        STEPS::240
        times:[STEPS]f64
        for step in 0..<STEPS {
            fdesc.position.x=0.01*f32(cmath.sin(f64(step)*0.25))
            fluid_set(w,fluid,fdesc,points[:])
            lap:=time.tick_now()
            fluid_sloshes_step(w,1.0/60)
            times[step]=time.duration_milliseconds(time.tick_since(lap))
        }
        slice.sort(times[:])
        fmt.printfln("BENCH volume of fluid %v %d cells across, %d threads: the step %.2f ms median (best %.2f), %.1f substeps a step",mode,cells,threads,times[STEPS/2],times[0],f64(w.stats.vof_substeps)/STEPS)
    }}}
}

// Minimal's passes until solved stop early in still water and run all VOF_ITERATIONS when asked to, in float and in
// fixed point alike, By_Mode stopping in both (All only in Gpu_View); a shaken synced beaker until solved keeps its
// water as with all passes, within 1 %.
@(test)
the_pressure_passes_stop_once_solved :: proc(t:^testing.T) {
    for mode in ([]Vof_Mode{.Cpu,.Gpu_Synced}) {for passes in Vof_Passes {
        w:=new(World)
        defer free(w)
        if !testing.expect(t,test_world(w)) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        points:[2]Path_Point
        points[0].position,points[1].position={0.0835,0,0},{0.0835,0.2,0}
        desc:=Fluid_Desc{shape=.Vessel,density=1000,volume=PI*0.0835*0.0835*0.12,motion=.Vof,cells=16,form=.Minimal,mode=mode,passes=passes}
        fluid:=fluid_create(w,desc,points[:])
        _,index:=fluid_read(w,fluid)
        g:=fluid_vof(w,index)
        if !testing.expect(t,g!=nil && g.passes==passes) {return}
        sheet:=fluid_sheet(w,index)
        for _ in 0..<20 {vof_step(w,int(index),g,sheet,{},9.81,1.0/60)}
        each:=f64(w.stats.vof_passes)/f64(max(w.stats.vof_substeps,1))
        if vof_passes(passes,mode)==.All {
            testing.expectf(t,each==VOF_ITERATIONS,"%v %v: %v passes a substep",mode,passes,each)
        } else {
            testing.expectf(t,each<5,"%v %v: still water takes %v passes a substep",mode,passes,each)
        }
        _,fastest:=fixed_volume(g)
        testing.expectf(t,fastest<2*VOF_SOLVED,"%v %v: it flows at %v m/s",mode,passes,fastest)
    }}
    testing.expect(t,vof_passes(.By_Mode,.Gpu_View)==.All && vof_passes(.By_Mode,.Gpu_Synced)==.Until_Solved && vof_passes(.All,.Cpu)==.All)
    volumes:[2]f64
    for passes,i in ([]Vof_Passes{.Until_Solved,.All}) {
        w:=new(World)
        defer free(w)
        if !testing.expect(t,test_world(w)) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        fluid,fdesc,points,g:=beaker(w,0.08,16,.Gpu_Synced)
        fdesc.passes=passes
        for step in 0..<60 {
            fdesc.position.x=0.01*f32(cmath.sin(f64(step)*0.25))
            fluid_set(w,fluid,fdesc,points[:])
            fluid_sloshes_step(w,1.0/60)
        }
        volumes[i],_=fixed_volume(g)
    }
    testing.expectf(t,abs(volumes[0]/volumes[1]-1)<0.01,"until solved %v, all passes %v",volumes[0],volumes[1])
}
