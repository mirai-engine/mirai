package water

import "core:fmt"
import "core:math"
import "core:mem"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import erender "mirai:engine/render"
import gpu "mirai:render"
import "mirai:platform"
import "mirai:rhi"
import "mirai:rhi/shared_device"
import phys "plugins:physics/runtime"

@(private="file")
ROOT :: #directory+"/../../.."

VOF_GPU_BENCH :: #config(VOF_GPU_BENCH,false)

@(private="file")
cell :: #force_inline proc "contextless" (i,j,k:int) -> int {return (k*64+j)*32+i}
@(private="file")
fu :: #force_inline proc "contextless" (i,j,k:int) -> int {return (k*64+j)*33+i}
@(private="file")
fv :: #force_inline proc "contextless" (i,j,k:int) -> int {return (k*65+j)*32+i}

// A renderer of the shared device with the water's shaders, its world 1.
@(private="file")
Vof_Fixture :: struct {
    renderer:gpu.Renderer,
    device:^rhi.Device,
    loaded:gpu.Shader_Assets,
    state:Vof_Gpu,
}

@(private="file")
vof_fixture :: proc(t:^testing.T,f:^Vof_Fixture) -> bool {
    root,_:=filepath.clean(ROOT,context.temp_allocator)
    problem:string
    f.loaded,problem=gpu.shader_assets_load(fmt.tprintf("%s/.mirai/test-shaders/water",root))
    if !testing.expect(t,problem=="",problem) {return false}
    f.device=shared_device.take_or_skip(t)
    if f.device==nil {return false}
    settings:=gpu.DEFAULT_SETTINGS
    settings.taa,settings.gi_enabled=false,false
    if !testing.expect(t,gpu.renderer_init(&f.renderer,{device=f.device,width=64,height=48,settings=settings,shaders=&f.loaded}),f.renderer.error) {return false}
    gpu.scene_world(&f.renderer,1)
    f.state.renderer,f.state.world=&f.renderer,{index=1}
    // The pipelines, once the frames have their stages.
    for _ in 0..<120 {
        if f.state.fixed_pipeline==0 {f.state.fixed_pipeline=erender.stage_pipeline(&f.renderer,{stage=.Geometry,shader="water_vof_fixed",name="vof synced"})}
        if f.state.view_pipeline==0 {f.state.view_pipeline=erender.stage_pipeline(&f.renderer,{stage=.Geometry,shader="water_vof_view",name="vof view"})}
        if f.state.fixed_pipeline!=0 && f.state.view_pipeline!=0 {break}
        if !testing.expect(t,gpu.renderer_frame(&f.renderer,{camera=vof_camera()}),f.renderer.error) {return false}
    }
    return testing.expect(t,f.state.fixed_pipeline!=0 && f.state.view_pipeline!=0,"the pipelines of water_vof")
}

@(private="file")
vof_fixture_destroy :: proc(f:^Vof_Fixture) {
    if f.device!=nil {
        rhi.device_wait_idle(f.device)
        vof_gpu_release(&f.state,&f.renderer,f.state.world)
        gpu.renderer_destroy(&f.renderer)
    }
    gpu.shader_assets_destroy(&f.loaded)
}

@(private="file")
vof_camera :: proc() -> gpu.Camera {
    return {position={0,1,2},forward={0,0,-1},up={0,1,0},fov_y=60,near=0.05,far=100,exposure=gpu.UNIT_EXPOSURE}
}

// A dam in a box of n cells across and m up, 1 cm cells: a third of it along x full to 3/4 of m, at rest under its
// own weight; the rest empty. Fixed point: Q16 F, the pressure in Q8 of cells2/s2.
@(private="file")
vof_dam :: proc(x:^phys.Vof_Fixed,n,m:int,set:int,still:=false) {
    mem.zero_item(x)
    g:=9.81/0.01 // cells/s2
    top:=3*m/4
    for k in 0..<n {
        for j in 0..<m {
            for i in 0..<n {
                if !still && i>=n/3 || j>=top {continue}
                c:=cell(i,j,k)
                x.sets[set].f[c]=phys.VOF_ONE
                x.p[c]=i32(math.round(g*(f64(top)-(f64(j)+0.5))*256))
            }
        }
    }
}

@(private="file")
vof_params :: proc(n,m:int,substep:f64) -> phys.Vof_Params {
    return {n=i32(n),m=i32(m),step=u32(math.round(substep*f64(u64(1)<<32))),alpha=19661,gravity=i32(math.round(9.81/0.01*phys.VOF_ONE))}
}

// Whether set 1 and p of two fields hold the same bits over the faces and cells of an n by m grid.
@(private="file")
vof_same :: proc(a,b:^phys.Vof_Fixed,n,m:int) -> (same:bool,first:string) {
    x,y:=&a.sets[1],&b.sets[1]
    if a.clock[phys.VOF_CLOCK_PASSES]!=b.clock[phys.VOF_CLOCK_PASSES] {return false,fmt.tprintf("passes run: %d against %d",a.clock[phys.VOF_CLOCK_PASSES],b.clock[phys.VOF_CLOCK_PASSES])}
    for k in 0..=n {
        for j in 0..=m {
            for i in 0..=n {
                if j<m && k<n && x.u[fu(i,j,k)]!=y.u[fu(i,j,k)] {return false,fmt.tprintf("u (%d, %d, %d): %d against %d",i,j,k,x.u[fu(i,j,k)],y.u[fu(i,j,k)])}
                if i<n && k<n && x.v[fv(i,j,k)]!=y.v[fv(i,j,k)] {return false,fmt.tprintf("v (%d, %d, %d): %d against %d",i,j,k,x.v[fv(i,j,k)],y.v[fv(i,j,k)])}
                if i<n && j<m && x.w[cell(i,j,k)]!=y.w[cell(i,j,k)] {return false,fmt.tprintf("w (%d, %d, %d)",i,j,k)}
                if i<n && j<m && k<n {
                    c:=cell(i,j,k)
                    if x.f[c]!=y.f[c] {return false,fmt.tprintf("F (%d, %d, %d): %d against %d",i,j,k,x.f[c],y.f[c])}
                    if a.p[c]!=b.p[c] {return false,fmt.tprintf("p (%d, %d, %d): %d against %d",i,j,k,a.p[c],b.p[c])}
                }
            }
        }
    }
    return true,""
}

// The dam breaks on the GPU in fixed point (Gpu_Synced: render.compute_now, then render.buffer_read) to the same
// bits as on the CPU's twin, step after step, at 16 and 32 cells, with an odd and an even count of substeps (so
// each set starts a step); a step run twice on the GPU gives the same bits too.
@(test)
a_synced_volume_of_fluid_steps_on_the_gpu_to_the_bits_of_its_twin :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    f:=new(Vof_Fixture)
    defer free(f)
    defer vof_fixture_destroy(f)
    if !vof_fixture(t,f) {return}
    cpu,device,again:=new(phys.Vof_Fixed),new(phys.Vof_Fixed),new(phys.Vof_Fixed)
    defer {free(cpu);free(device);free(again)}
    for run_case in 0..<4 {
        // All 30 passes, then until solved (VOF_SOLVED at 1 cm cells: 1e-5 / 0.01 * 65536, 66 in Q16).
        n,m:=run_case%2==0?16:32,48
        solved:=u32(run_case/2*66)
        vof_dam(cpu,n,m,1)
        moved:=false
        for step in 0..<12 {
            substeps:=i32(3+step%2)
            job:=phys.Vof_Device_Job{fixed=cpu,params=vof_params(n,m,1.0/(60*f64(substeps))),substeps=substeps,passes=30}
            job.params.extra[1]=solved
            job.params.from=(1+substeps)%2
            // The state is in set 1: where a step of an odd count starts, set 0, it goes first.
            if job.params.from==0 {cpu.sets[0]=cpu.sets[1]}
            device^=cpu^
            phys.vof_twin(&job)
            job.fixed=device
            if !testing.expectf(t,vof_synced_step(&f.state,&job),"%d cells, solved %d, step %d: the device took the job (%s)",n,solved,step,f.renderer.error) {return}
            same,first:=vof_same(cpu,device,n,m)
            if !testing.expectf(t,same,"%d cells, solved %d, step %d (%d substeps): %s",n,solved,step,substeps,first) {return}
            for q in cpu.sets[1].u {moved||=q!=0}
        }
        testing.expectf(t,moved,"%d cells: the dam broke",n)
    }
    // Run to run: one start, twice on the GPU.
    n,m:=24,40
    vof_dam(cpu,n,m,1)
    job:=phys.Vof_Device_Job{fixed=device,params=vof_params(n,m,1.0/180),substeps=3,passes=30}
    job.params.from=0
    cpu.sets[0]=cpu.sets[1]
    device^=cpu^
    again^=cpu^
    testing.expect(t,vof_synced_step(&f.state,&job))
    job.fixed=again
    testing.expect(t,vof_synced_step(&f.state,&job))
    same,first:=vof_same(device,again,n,m)
    testing.expectf(t,same,"two runs of one step: %s",first)
}

// The view steps its copy of the dam in float on the GPU (Gpu_View), drawn only: in 0.4 s its front runs along the
// floor within two cells of where the fixed twin's does over the same time, it keeps its water within 2 %, and the
// sheet it writes for the slosh stage holds the liquid of its columns (bilinear between their middles) less the
// still level.
@(test)
the_view_steps_its_copy_of_a_volume_of_fluid_on_the_gpu :: proc(t:^testing.T) {
    defer free_all(context.temp_allocator)
    f:=new(Vof_Fixture)
    defer free(f)
    defer vof_fixture_destroy(f)
    if !vof_fixture(t,f) {return}
    n,m:=24,40
    dx:=f32(0.01)
    // The twin, 12 substeps of each of 24 steps of 1/60 s.
    twin:=new(phys.Vof_Fixed)
    defer free(twin)
    vof_dam(twin,n,m,1)
    start_volume:=f64(0)
    for q in twin.sets[1].f {start_volume+=f64(q)}
    for _ in 0..<24 {
        job:=phys.Vof_Device_Job{fixed=twin,params=vof_params(n,m,1.0/720),substeps=12,passes=30}
        job.params.from=1
        phys.vof_twin(&job)
    }
    front :: proc(f:[]f32,n:int) -> int {
        far:=0
        for i in 0..<n {if f[cell(i,0,n/2)]>=0.5 {far=i+1}}
        return far
    }
    twin_f:=make([]f32,len(twin.sets[1].f),context.temp_allocator)
    for q,c in twin.sets[1].f {twin_f[c]=f32(q)/phys.VOF_ONE}
    // The view's copy: the dam in float, every cell of its sheet wet over a floor at the still level.
    v:=&f.state.views[0]
    rest,err:=new(Vof_Rest)
    if !testing.expect(t,err==nil) {return}
    v.rest=rest
    fixed:=new(phys.Vof_Fixed)
    defer free(fixed)
    vof_dam(fixed,n,m,0)
    for q,at in fixed.sets[0].f {rest.set.f[at]=transmute(i32)(f32(q)/phys.VOF_ONE)}
    for q,at in fixed.p {rest.p[at]=transmute(u32)(f32(q)/256)}
    v.n,v.m,v.cell,v.half,v.taken,v.fluid=i32(n),i32(m),dx,f32(n)*dx/2,true,{}
    level:=f32(3*m/4)*dx/3 // what the liquid of the dam stands at once spread over the box
    for &q in v.floor {q={-level,1}}
    for _ in 0..<24 {
        f.state.frame+=1
        v.seen,v.count=f.state.frame,1
        v.drives[0]={gravity=9.81,dt=1.0/60,pour={0,0,0,f32(m)}}
        erender.frame_node(&f.renderer,{stage=.Geometry,name="vof view",record=vof_view_record,user=&f.state})
        if !testing.expect(t,gpu.renderer_frame(&f.renderer,{camera=vof_camera()}),f.renderer.error) {return}
    }
    rhi.device_wait_idle(f.device)
    words:=make([]f32,phys.VOF_FIXED_WORDS,context.temp_allocator)
    if !testing.expect(t,erender.buffer_read(&f.renderer,f.state.world,{"vof view 0",VOF_VIEW_BYTES},0,slice.to_bytes(words))) {return}
    from:=int(transmute(u32)words[VOF_CLOCK/4])
    F:=words[from*phys.VOF_SET_WORDS+2*len(fixed.sets[0].u)+len(fixed.sets[0].v):][:phys.VOF_CELL_COUNT]
    volume:=f64(0)
    for q in F {volume+=f64(q)}
    testing.expectf(t,abs(volume*phys.VOF_ONE/start_volume-1)<0.02,"volume %v of %v",volume*phys.VOF_ONE,start_volume)
    ours,theirs:=front(F,n),front(twin_f,n)
    testing.expectf(t,ours>n/3+2 && abs(ours-theirs)<=2,"the front at %d cells, the twin's at %d",ours,theirs)
    sheet:=make([]f32,phys.SHALLOW_CELLS*phys.SHALLOW_CELLS,context.temp_allocator)
    if !testing.expect(t,erender.buffer_read(&f.renderer,f.state.world,{"vof sheet 0",VOF_SHEET_BYTES},0,slice.to_bytes(sheet))) {return}
    column :: proc(F:[]f32,i,k,m:int) -> f32 {
        sum:=f32(0)
        for j in 0..<m {sum+=F[cell(i,j,k)]}
        return sum
    }
    worst:=f32(0)
    N::phys.SHALLOW_CELLS
    for sk in 0..<N {
        for si in 0..<N {
            p:=(([2]f32{f32(si),f32(sk)})+0.5)*f32(n)/N-0.5
            i0:=[2]int{clamp(int(math.floor(p.x)),0,n-2),clamp(int(math.floor(p.y)),0,n-2)}
            tt:=[2]f32{clamp(p.x-f32(i0.x),0,1),clamp(p.y-f32(i0.y),0,1)}
            h00,h10:=column(F,i0.x,i0.y,m),column(F,i0.x+1,i0.y,m)
            h01,h11:=column(F,i0.x,i0.y+1,m),column(F,i0.x+1,i0.y+1,m)
            low,high:=h00+(h10-h00)*tt.x,h01+(h11-h01)*tt.x
            worst=max(worst,abs((low+(high-low)*tt.y)*dx-level-sheet[sk*N+si]))
        }
    }
    testing.expectf(t,worst<1e-5,"the sheet is %v m from the columns",worst)
}

// What a step of a dam takes on the GPU at 16, 24 and 32 cells, 64 up: Gpu_Synced's round trip of 4 substeps (its
// upload and kernels, render.compute_now, and the readback, render.buffer_read) and Gpu_View's kernels of a frame,
// a step of 1/60 s whose substeps its clock plans (-define:VOF_GPU_BENCH=true).
@(test)
bench_vof_gpu :: proc(t:^testing.T) {
    if !VOF_GPU_BENCH {return}
    defer free_all(context.temp_allocator)
    f:=new(Vof_Fixture)
    defer free(f)
    defer vof_fixture_destroy(f)
    if !vof_fixture(t,f) {return}
    x:=new(phys.Vof_Fixed)
    defer free(x)
    for still in ([]bool{false,true}) {for solved in ([]u32{0,66}) {for n in ([]int{16,24,32}) {
        m:=64
        vof_dam(x,n,m,1,still)
        RUNS::40
        whole,kernels,back,bare:[RUNS]f64
        for run in 0..<RUNS {
            // The round trip alone: the fields up and back, no kernel.
            empty:=phys.Vof_Device_Job{fixed=x,params=vof_params(n,m,1.0/240),passes=30}
            empty.params.from=1
            f.state.job=&empty
            lap0:=time.tick_now()
            ok0:=erender.compute_now(&f.renderer,f.state.world,vof_synced_record,&f.state,vof_synced_staging(&empty),"vof synced")
            ok0&&=erender.buffer_read(&f.renderer,f.state.world,VOF_SYNCED,phys.VOF_SET_WORDS*4,mem.byte_slice(&x.sets[1],size_of(phys.Vof_Fixed)-size_of(phys.Vof_Fixed_Set)))
            bare[run]=time.duration_milliseconds(time.tick_since(lap0))
            if !testing.expect(t,ok0) {return}
            job:=phys.Vof_Device_Job{fixed=x,params=vof_params(n,m,1.0/240),substeps=4,passes=30}
            job.params.from=1
            x.clock={}
            f.state.job=&job
            job.params.extra[1]=solved
            staging:=vof_synced_staging(&job)
            lap:=time.tick_now()
            ok:=erender.compute_now(&f.renderer,f.state.world,vof_synced_record,&f.state,staging,"vof synced")
            kernels[run]=time.duration_milliseconds(time.tick_since(lap))
            out:=mem.byte_slice(&x.sets[1],size_of(phys.Vof_Fixed)-size_of(phys.Vof_Fixed_Set))
            read:=time.tick_now()
            ok&&=erender.buffer_read(&f.renderer,f.state.world,VOF_SYNCED,phys.VOF_SET_WORDS*4,out)
            back[run]=time.duration_milliseconds(time.tick_since(read))
            whole[run]=time.duration_milliseconds(time.tick_since(lap))
            if !testing.expect(t,ok) {return}
        }
        slice.sort(whole[:]);slice.sort(kernels[:]);slice.sort(back[:]);slice.sort(bare[:])
        fmt.printfln("BENCH vof Gpu_Synced %s %d cells (%d up), %s, 4 substeps (%d passes each the last): the step %.2f ms median (upload and kernels %.2f, readback of %.2f MiB %.2f); the round trip without kernels %.2f",still?"still":"dam",n,m,solved==0?"all passes":"until solved",x.clock[phys.VOF_CLOCK_PASSES]/4,whole[RUNS/2],kernels[RUNS/2],f64(size_of(phys.Vof_Fixed)-size_of(phys.Vof_Fixed_Set))/(1<<20),back[RUNS/2],bare[RUNS/2])
        // The view: the same dam, one drive of 4 substeps a frame, timed on the GPU.
        v:=&f.state.views[0]
        if v.rest==nil {
            r,e:=new(Vof_Rest)
            if !testing.expect(t,e==nil) {return}
            v.rest=r
        }
        v.rest^={}
        for q,at in x.sets[1].f {v.rest.set.f[at]=transmute(i32)(f32(q)/phys.VOF_ONE)}
        for q,at in x.p {v.rest.p[at]=transmute(u32)(f32(q)/256)}
        v.n,v.m,v.cell,v.half,v.taken=i32(n),i32(m),0.01,f32(n)*0.005,true
        v.passes=solved==0?.All:.Until_Solved
        for &q in v.floor {q={0,1}}
        gpu_ms:[dynamic]f64
        defer delete(gpu_ms)
        rhi.timestamps_want(f.device,true)
        defer rhi.timestamps_want(f.device,false)
        for run in 0..<RUNS {
            f.state.frame+=1
            v.seen,v.count=f.state.frame,1
            v.drives[0]={gravity=9.81,dt=1.0/60,pour={0,0,0,f32(m)}}
            erender.frame_node(&f.renderer,{stage=.Geometry,name="vof view",record=vof_view_record,user=&f.state})
            if !testing.expect(t,gpu.renderer_frame(&f.renderer,{camera=vof_camera()}),f.renderer.error) {return}
            // Of a frame before, collected as this one began: every frame has the view.
            timings,_,measured:=rhi.frame_timings(f.device)
            for timing in timings {if measured && timing.name=="vof view" {append(&gpu_ms,f64(timing.ms))}}
        }
        if !testing.expect(t,len(gpu_ms)>0,"the view's pass was timed") {return}
        slice.sort(gpu_ms[:])
        // Its passes and substeps over the run, from its clock.
        rhi.device_wait_idle(f.device)
        clock:Vof_Clock
        erender.buffer_read(&f.renderer,f.state.world,{VOF_VIEW_NAMES[0],VOF_VIEW_BYTES},VOF_CLOCK,mem.ptr_to_bytes(&clock))
        fmt.printfln("BENCH vof Gpu_View %s %d cells (%d up), %s: a frame's kernels %.2f ms of GPU median of %d frames (one step of 1/60 s, its substeps planned on the GPU); %.1f passes a step, the last pass's largest %v",still?"still":"dam",n,m,solved==0?"all passes":"until solved",gpu_ms[len(gpu_ms)/2],len(gpu_ms),f64(clock.passes)/f64(RUNS),transmute(f32)clock.worst[0])
    }}}
}


// The share of each pass of the GPU modes (-define:VOF_GPU_BENCH=true), on the dam of bench_vof_gpu at 16, 24 and
// 32 cells. GPU: each kind of kernel timed apart in a frame (Vof_Gpu.timed): Gpu_View's frame of one step of 1/60 s,
// and Gpu_Synced's job of 4 substeps recorded in a frame in place of compute_now's list (the same kernels; an
// immediate list takes no timestamps). CPU: the thread that steps Gpu_Synced sampled (platform/sampler.odin) over
// compute_now and buffer_read, each sample to the innermost of the procedures named that its stack holds; DbgHelp
// may give an anonymous procedure a neighbour's name, and stacks end at frames without unwind data ("unnamed").
@(test)
bench_vof_gpu_passes :: proc(t:^testing.T) {
    if !VOF_GPU_BENCH {return}
    defer free_all(context.temp_allocator)
    f:=new(Vof_Fixture)
    defer free(f)
    defer vof_fixture_destroy(f)
    if !vof_fixture(t,f) {return}
    f.state.timed=true
    rhi.timestamps_want(f.device,true)
    defer rhi.timestamps_want(f.device,false)
    x:=new(phys.Vof_Fixed)
    defer free(x)
    FRAMES::40
    Pass_Time :: struct {name:string,ms:f64}
    // The GPU time of each named pass over the frames that were measured, a frame's mean.
    frames :: proc(t:^testing.T,f:^Vof_Fixture,record:render_record,count:int) -> (passes:[dynamic]Pass_Time,measured:int) {
        passes=make([dynamic]Pass_Time,context.temp_allocator)
        for _ in 0..<count {
            erender.frame_node(&f.renderer,{stage=.Geometry,name="vof bench",record=record,user=&f.state})
            if !testing.expect(t,gpu.renderer_frame(&f.renderer,{camera=vof_camera()}),f.renderer.error) {return}
            timings,_,ok:=rhi.frame_timings(f.device)
            if !ok {continue}
            seen:=false
            for timing in timings {
                if len(timing.name)<4 || timing.name[:4]!="vof " {continue}
                seen=true
                at:=-1
                for p,i in passes {if p.name==timing.name {at=i}}
                if at<0 {append(&passes,Pass_Time{fmt.tprint(timing.name),0});at=len(passes)-1}
                passes[at].ms+=f64(timing.ms)
            }
            if seen {measured+=1}
        }
        for &p in passes {p.ms/=f64(max(measured,1))}
        return
    }
    report :: proc(what:string,n:int,passes:[]Pass_Time) {
        total:=f64(0)
        for p in passes {total+=p.ms}
        fmt.printfln("BENCH passes %s %d cells: %.2f ms of GPU",what,n,total)
        for p in passes {fmt.printfln("  PASS %s %d %-12s %5.1f %%  %6.2f ms",what,n,p.name,100*p.ms/max(total,1e-9),p.ms)}
    }
    for solved in ([]u32{0,66}) {for n in ([]int{16,24,32}) {
        m:=64
        // Gpu_View, as bench_vof_gpu runs it.
        vof_dam(x,n,m,1)
        v:=&f.state.views[0]
        if v.rest==nil {
            r,e:=new(Vof_Rest)
            if !testing.expect(t,e==nil) {return}
            v.rest=r
        }
        v.rest^={}
        for q,at in x.sets[1].f {v.rest.set.f[at]=transmute(i32)(f32(q)/phys.VOF_ONE)}
        for q,at in x.p {v.rest.p[at]=transmute(u32)(f32(q)/256)}
        v.n,v.m,v.cell,v.half,v.taken=i32(n),i32(m),0.01,f32(n)*0.005,true
        v.passes=solved==0?.All:.Until_Solved
        for &q in v.floor {q={0,1}}
        view :: proc(pass:^erender.Pass,user:rawptr) {
            state:=cast(^Vof_Gpu)user
            state.frame+=1
            v:=&state.views[0]
            v.seen,v.count=state.frame,1
            v.drives[0]={gravity=9.81,dt=1.0/60,pour={0,0,0,64}}
            vof_view_record(pass,user)
        }
        passes,measured:=frames(t,f,view,FRAMES)
        testing.expectf(t,measured>0,"%d cells: the view was timed",n)
        report(solved==0?"Gpu_View all":"Gpu_View solved",n,passes[:])
        erender.buffer_release(&f.renderer,f.state.world,VOF_VIEW_NAMES[0])
        free(v.rest)
        v^={}
        // Gpu_Synced's kernels, 4 substeps a job.
        vof_dam(x,n,m,1)
        job:=phys.Vof_Device_Job{fixed=x,params=vof_params(n,m,1.0/240),substeps=4,passes=30}
        job.params.from=1
        job.params.extra[1]=solved
        f.state.job=&job
        passes,measured=frames(t,f,vof_synced_record,FRAMES)
        testing.expectf(t,measured>0,"%d cells: the synced kernels were timed",n)
        report(solved==0?"Gpu_Synced kernels all":"Gpu_Synced kernels solved",n,passes[:])
        // Gpu_Synced on the CPU: where the thread that waits for it spends a step.
        samples:=make([]platform.Stack_Sample,20_000)
        defer delete(samples)
        sampler:platform.Sampler
        threads:=[1]platform.Sampler_Thread{{os_id=sync.current_thread_id()}}
        clock :: proc "contextless" (data:rawptr) -> i64 {return time.tick_now()._nsec}
        sampled:=platform.sampler_start(&sampler,{threads=threads[:],period_us=250,samples=samples,clock=clock})
        RUNS::40
        total:=f64(0)
        for _ in 0..<RUNS {
            job.params.from=1
            lap:=time.tick_now()
            if !testing.expect(t,vof_synced_step(&f.state,&job)) {break}
            total+=time.duration_milliseconds(time.tick_since(lap))
        }
        if !sampled {continue}
        platform.sampler_stop(&sampler)
        symbols:platform.Sampler_Symbols
        if !platform.sampler_symbols_open(&symbols) {continue}
        defer platform.sampler_symbols_close(&symbols)
        // The innermost of these its stack holds; the order is the inner first.
        PLACES :: [?]string{"WaitForFences","vkWaitForFences","vkQueueSubmit2","vkQueueSubmit","immediate_upload_begin","buffer_read","immediate_end","vof_calls_run","vof_substeps_record","pass_buffer_write","vof_synced_record","compute_now","vof_synced_step"}
        counts:[len(PLACES)+1]int
        names:=make(map[uintptr]string,allocator=context.temp_allocator)
        tops:=make(map[string]int,allocator=context.temp_allocator)
        for &sample in samples[:sampler.count] {
            if sample.depth==0 {counts[len(PLACES)]+=1;continue}
            found:=-1
            for d in 0..<int(sample.depth) {
                address:=sample.frames[d]
                name,ok:=names[address]
                if !ok {
                    symbol,_:=platform.sampler_symbol(&symbols,address,d>0,context.temp_allocator)
                    name=symbol.name
                    names[address]=name
                }
                if d==0 {tops[name]+=1}
                for place,i in PLACES {
                    if strings.contains(name,place) {found=i;break}
                }
                if found>=0 {break}
            }
            counts[found>=0?found:len(PLACES)]+=1
        }
        all:=max(sampler.count,1)
        fmt.printfln("BENCH passes Gpu_Synced CPU %d cells, %s: %.2f ms a step of 4 substeps, %d samples",n,solved==0?"all":"solved",total/RUNS,sampler.count)
        for place,i in PLACES {
            if counts[i]>0 {fmt.printfln("  PASS Gpu_Synced CPU %d %-24s %5.1f %%  %6.2f ms",n,place,100*f64(counts[i])/f64(all),f64(counts[i])/f64(all)*total/RUNS)}
        }
        fmt.printfln("  PASS Gpu_Synced CPU %d %-24s %5.1f %%",n,"unnamed",100*f64(counts[len(PLACES)])/f64(all))
        for name,count in tops {if count*20>=all {fmt.printfln("    top %5.1f %%  %s",100*f64(count)/f64(all),name)}}
    }}
}

@(private="file")
render_record :: erender.Stage_Proc
