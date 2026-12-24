#+build windows
package mirai_physics

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import cmath "core:math"
import vmem "core:mem/virtual"
import "mirai:platform"
import win32 "core:sys/windows"

// The share of a step that its hot loops take: the thread that
// steps is sampled (platform/sampler.odin) and each sample goes to the procedure whose source lines hold the
// instruction that ran, so code inlined into another procedure still counts as its own. The share is of the time
// of fluid_sloshes_step. Build with -debug for the lines:
// mirai test plugins/physics/runtime/sim bench_candidates_vof bench_candidates_shallow --no-gpu --release -debug
//     -define:PHYSICS_BENCH=true

@(private="file") CANDIDATE_PERIOD_US :: 500
@(private="file") CANDIDATE_SAMPLES :: 200_000

// The source lines of a procedure: from `name ::` at the start of a line to the first line after it that starts
// with }, the procedures nested in it included. A sample is of a candidate when the instruction that ran is in its
// lines, or in the lines of a procedure inlined into it: each inlined frame is read (DbgHelp's inline traces),
// since the line table of a function gives inlined code the line of its outermost call. DbgHelp makes this file
// Windows only.
@(private)
Candidate :: struct {label,file:string,first,last:int}

@(private)
candidate :: proc(label,file,source,name:string) -> (c:Candidate) {
    c.label,c.file=label,file
    rest:=source
    line:=0
    for text in strings.split_lines_iterator(&rest) {
        line+=1
        if c.first==0 {
            if strings.has_prefix(text,name) && strings.has_prefix(text[len(name):]," ::") {c.first=line}
            continue
        }
        if strings.has_prefix(text,"}") {c.last=line;break}
    }
    return
}

@(private)
Candidate_Line :: struct {file:string,line:int}

@(private)
Candidate_Sampling :: struct {
    sampler:platform.Sampler,
    threads:[1]platform.Sampler_Thread,
    samples:[]platform.Stack_Sample,
}

@(private)
candidate_clock :: proc "contextless" (data:rawptr) -> i64 {return time.tick_now()._nsec}

// Samples this thread until candidate_stop.
@(private)
candidate_start :: proc(s:^Candidate_Sampling) -> bool {
    s.samples=make([]platform.Stack_Sample,CANDIDATE_SAMPLES)
    s.threads[0]={os_id=sync.current_thread_id()}
    return platform.sampler_start(&s.sampler,{threads=s.threads[:],period_us=CANDIDATE_PERIOD_US,samples=s.samples,clock=candidate_clock})
}

foreign import dbghelp "system:Dbghelp.lib"

@(private="file",default_calling_convention="system")
foreign dbghelp {
    SymAddrIncludeInlineTrace :: proc(hProcess:win32.HANDLE,Address:win32.DWORD64) -> win32.DWORD ---
    SymQueryInlineTrace :: proc(hProcess:win32.HANDLE,StartAddress:win32.DWORD64,StartContext:win32.DWORD,StartRetAddress,CurAddress:win32.DWORD64,CurContext,CurFrameIndex:^win32.DWORD) -> win32.BOOL ---
    SymGetLineFromInlineContextW :: proc(hProcess:win32.HANDLE,dwAddr:win32.DWORD64,InlineContext:win32.ULONG,qwModuleBaseAddress:win32.DWORD64,pdwDisplacement:^win32.DWORD,Line:^win32.IMAGEHLP_LINEW64) -> win32.BOOL ---
}

// The lines of the instruction at address, the innermost inlined procedure's first, then its function's.
@(private)
candidate_lines :: proc(symbols:^platform.Sampler_Symbols,address:uintptr,allocator:=context.allocator) -> []Candidate_Line {
    out:=make([dynamic]Candidate_Line,allocator)
    base :: proc(file:string) -> string {
        at:=strings.last_index_any(file,"/\\")
        return file[at+1:] if at>=0 else file
    }
    process:=symbols.native.process
    at:=win32.DWORD64(address)
    if count:=SymAddrIncludeInlineTrace(process,at);count>0 {
        inline_context,index:win32.DWORD
        if SymQueryInlineTrace(process,at,0,at,at,&inline_context,&index) {
            for i in 0..<count {
                line:win32.IMAGEHLP_LINEW64
                line.SizeOfStruct=size_of(line)
                displacement:win32.DWORD
                if !SymGetLineFromInlineContextW(process,at,inline_context+i,0,&displacement,&line) {continue}
                file:=([^]u16)(line.FileName)
                length:=0
                for file[length]!=0 {length+=1}
                name,_:=win32.utf16_to_utf8(file[:length],allocator)
                append(&out,Candidate_Line{base(name),int(line.LineNumber)})
            }
        }
    }
    if symbol,ok:=platform.sampler_symbol(symbols,address,false,allocator);ok && symbol.line>0 {
        append(&out,Candidate_Line{base(symbol.file),symbol.line})
    }
    return out[:]
}

// Stops sampling; of the samples, how many ran in each candidate, and the lines and functions that took the most
// of them (the innermost lines, to see what the candidates leave out). Every sample counts, whether or not its stack
// unwinds: a procedure without unwind data ends the unwinding at its frame, so a test by the stack (the samples
// inside a step) would leave out the samples of such procedures. The caller samples only what it measures.
@(private)
candidate_stop :: proc(s:^Candidate_Sampling,candidates:[]Candidate,hits:[]int) -> (inside:int) {
    platform.sampler_stop(&s.sampler)
    defer delete(s.samples)
    arena:vmem.Arena
    if vmem.arena_init_growing(&arena)!=nil {return}
    defer vmem.arena_destroy(&arena)
    allocator:=vmem.arena_allocator(&arena)
    symbols:platform.Sampler_Symbols
    if !platform.sampler_symbols_open(&symbols) {return}
    defer platform.sampler_symbols_close(&symbols)
    names:=make(map[uintptr]string,allocator=allocator)
    known:=make(map[uintptr][]Candidate_Line,allocator=allocator)
    lines:=make(map[Candidate_Line]int,allocator=allocator)
    procedures:=make(map[string]int,allocator=allocator) // by the function that ran, inlined code in it
    for &sample in s.samples[:s.sampler.count] {
        if sample.depth==0 {continue}
        if _,ok:=names[sample.frames[0]];!ok {
            symbol,_:=platform.sampler_symbol(&symbols,sample.frames[0],false,allocator)
            names[sample.frames[0]]=symbol.name
        }
        inside+=1
        top,ok:=known[sample.frames[0]]
        if !ok {
            top=candidate_lines(&symbols,sample.frames[0],allocator)
            known[sample.frames[0]]=top
        }
        if len(top)>0 {lines[top[0]]+=1}
        procedures[names[sample.frames[0]]]+=1
        for c,i in candidates {
            for l in top {
                if l.file==c.file && l.line>=c.first && l.line<=c.last {hits[i]+=1;break}
            }
        }
    }
    Count :: struct {at:Candidate_Line,count:int}
    most:=make([dynamic]Count,allocator=allocator)
    for at,count in lines {append(&most,Count{at,count})}
    slice.sort_by(most[:],proc(a,b:Count) -> bool {return a.count>b.count})
    for l in most[:min(len(most),12)] {fmt.printfln("    %5.1f %%  %s:%d",100*f64(l.count)/f64(max(inside,1)),l.at.file,l.at.line)}
    for name,count in procedures {if count*50>=inside {fmt.printfln("    %5.1f %%  %s, the function",100*f64(count)/f64(max(inside,1)),name)}}
    files:=make(map[string]int,allocator=allocator)
    for at,count in lines {files[at.file]+=count}
    for file,count in files {if count*50>=inside {fmt.printfln("    %5.1f %%  %s, all of it",100*f64(count)/f64(max(inside,1)),file)}}
    if s.sampler.lost>0 || s.sampler.failed>0 {fmt.printfln("    %d samples lost, %d failed",s.sampler.lost,s.sampler.failed)}
    return
}

// The best run of body, in ns, of as many as 0.3 s takes. The thread is sampled meanwhile: what share of its
// samples the sampler puts in candidates[which] checks the attribution of the shares of a step.
@(private="file")
candidate_best :: proc(data:rawptr,body:proc(data:rawptr),candidates:[]Candidate,which:int) -> f64 {
    best:=max(f64)
    sampling:Candidate_Sampling
    sampled:=candidate_start(&sampling)
    began:=time.tick_now()
    for time.duration_seconds(time.tick_since(began))<0.3 {
        lap:=time.tick_now()
        body(data)
        best=min(best,f64(time.duration_nanoseconds(time.tick_since(lap))))
    }
    if sampled {
        hits:=make([]int,len(candidates))
        defer delete(hits)
        inside:=candidate_stop(&sampling,candidates,hits)
        fmt.printfln("  alone, sampled: %.1f %% of %d samples in %s",100*f64(hits[which])/f64(max(inside,1)),inside,candidates[which].label)
    }
    return best
}

@(private)
candidate_vof_world :: proc(w:^World) -> bool {
    desc:=world_desc_default()
    desc.body_capacity,desc.shape_capacity,desc.contact_capacity,desc.joint_capacity=64,64,256,8
    desc.hull_capacity,desc.mesh_capacity,desc.heightfield_capacity,desc.event_capacity=8,4,2,256
    return world_init(w,desc)
}

// The rows a substep of g steps, as vof_step finds them: three over the highest liquid.
@(private="file")
candidate_rows :: proc(g:^Vof_Grid) -> int {
    n,m:=int(g.n),int(g.m)
    rows:=0
    for k in 0..<n {
        for j:=m-1;j>=rows;j-=1 {
            for i in 0..<n {
                c:=vof_cell(i,j,k)
                if g.solid[c]==0 && g.f[c]>VOF_EMPTY {rows=j+1;break}
            }
        }
    }
    return min(rows+3,m)
}

// The hot loops of bench_vof's beaker (16 cm across, 12 cm of water, shaken at about its frequency) on one thread:
// each form, without forces and with Capillary (water's viscosity and surface tension), on 24 and 32 cells. Then
// each candidate alone, once more, on the state the last step left: ns a call.
@(test)
bench_candidates_vof :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    forces_source:=#load("fluid_vof_forces.odin",string)
    vof_source:=#load("fluid_vof.odin",string)
    multigrid_source:=#load("fluid_vof_multigrid.odin",string)
    candidates:=[]Candidate{
        candidate("vof_mollify","fluid_vof_forces.odin",forces_source,"vof_mollify"),
        candidate("vof_relax_pressure (Minimal)","fluid_vof.odin",vof_source,"vof_relax_pressure"),
        candidate("vof_relax (Complete)","fluid_vof_multigrid.odin",multigrid_source,"vof_relax"),
        candidate("vof_operate (Complete)","fluid_vof_multigrid.odin",multigrid_source,"vof_operate"),
        candidate("vof_residual_at (Complete), inlined","fluid_vof_multigrid.odin",multigrid_source,"vof_residual_at"),
        candidate("vof_viscous (Viscous, Capillary)","fluid_vof_forces.odin",forces_source,"vof_viscous"),
    }
    for c in candidates {testing.expectf(t,c.first>0 && c.last>c.first,"%s: lines %d-%d",c.label,c.first,c.last)}
    STEPS::120
    for forces in ([]Vof_Forces{.None,.Capillary}) {for form in Vof_Form {for cells in ([]u32{24,32}) {
        w:=new(World)
        defer free(w)
        if !testing.expect(t,candidate_vof_world(w)) {return}
        defer world_destroy(w)
        world_set_gravity(w,{0,-9.81,0})
        points:[FLUID_PATH_POINTS]Path_Point
        points[0].position,points[1].position={0.08,0,0},{0.08,0.2,0}
        desc:=Fluid_Desc{shape=.Vessel,density=1000,volume=PI*0.08*0.08*0.12,motion=.Vof,cells=cells,form=form,forces=forces}
        if forces==.Capillary {desc.density,desc.viscosity,desc.surface_tension=998,1.0e-3,0.0728}
        fluid:=fluid_create(w,desc,points[:2])
        sampling:Candidate_Sampling
        if !testing.expect(t,candidate_start(&sampling)) {return}
        times:[STEPS]f64
        total:=f64(0)
        began:=time.tick_now()
        for step in 0..<STEPS {
            desc.position.x=0.01*f32(cmath.sin(f64(step)*0.25))
            fluid_set(w,fluid,desc,points[:2])
            lap:=time.tick_now()
            fluid_sloshes_step(w,1.0/60)
            times[step]=time.duration_milliseconds(time.tick_since(lap))
            total+=times[step]
        }
        wall:=time.duration_milliseconds(time.tick_since(began))
        slice.sort(times[:])
        fmt.printfln("BENCH candidates VOF %v %v %d cells: the step %.2f ms median, %.1f substeps a step, %.1f conjugate gradients or %.1f passes a substep",
            form,forces,cells,times[STEPS/2],f64(w.stats.vof_substeps)/STEPS,
            f64(w.stats.vof_krylov)/f64(max(w.stats.vof_substeps,1)),f64(w.stats.vof_passes)/f64(max(w.stats.vof_substeps,1)))
        hits:=make([]int,len(candidates))
        defer delete(hits)
        inside:=candidate_stop(&sampling,candidates,hits)
        substeps:=f64(max(w.stats.vof_substeps,1))
        // The samples cover the loop (wall); the steps took total of it.
        fmt.printfln("  the steps: %.1f %% of the loop sampled",100*total/wall)
        for c,i in candidates {
            if hits[i]==0 {continue}
            spent:=f64(hits[i])/f64(max(inside,1))*wall
            fmt.printfln("  %-40s %5.1f %% of the step (%d of %d samples), %.1f us a substep",c.label,100*spent/total,hits[i],inside,1000*spent/substeps)
        }
        // Each alone on the last state.
        _,index:=fluid_read(w,fluid)
        g:=fluid_vof(w,index)
        if !testing.expect(t,g!=nil) {continue}
        sc:=w.vof_scratch
        n,m:=int(g.n),int(g.m)
        job:=Vof_Job{w=w,g=g,sc=sc,n=n,m=m,rows=candidate_rows(g),dx=g.cell,step=1.0/600,gravity=9.81,nu=1.0e-6,tension=0.0728/998,fall=cmath.sqrt(2*9.81*g.cell)}
        fmt.printfln("  alone: %d rows, %d cells listed (%d red)",job.rows,sc.fluid,sc.reds)
        if forces==.Capillary {
            ns:=candidate_best(&job,proc(data:rawptr) {job:=(^Vof_Job)(data);vof_mollify(job,0,job.n)},candidates,0)
            fmt.printfln("  alone: vof_mollify %.1f us a call (every slab), %.2f ns a cell",ns/1000,ns/f64(n*job.rows*n))
            ns=candidate_best(&job,proc(data:rawptr) {job:=(^Vof_Job)(data);job.parity=0;vof_viscous(job,0,job.n)},candidates,5)
            fmt.printfln("  alone: vof_viscous %.1f us a call (one parity, every slab)",ns/1000)
        }
        if form==.Minimal {
            job.from,job.count=0,sc.reds
            ns:=candidate_best(&job,proc(data:rawptr) {
                job:=(^Vof_Job)(data)
                vof_relax_pressure(job,0,(job.count+VOF_GRAIN-1)/VOF_GRAIN)
            },candidates,1)
            fmt.printfln("  alone: vof_relax_pressure %.1f us a call (the red cells), %.2f ns a cell",ns/1000,ns/f64(max(sc.reds,1)))
        } else {
            top:=&w.vof_levels[0]
            cells:=top.n*top.m*top.n
            Alone :: struct {w:^World,sweep:Vof_Sweep}
            alone:=Alone{w=w,sweep={l=top,sc=sc,v=sc.d[:cells],out=sc.ad[:cells]}}
            ns:=candidate_best(&alone,proc(data:rawptr) {a:=(^Alone)(data);vof_relax(a.w,a.sweep.l,1,false)},candidates,2)
            fmt.printfln("  alone: vof_relax %.1f us a call (one red and black sweep of the finest level, %d cells), %.2f ns a cell",ns/1000,top.fluid,ns/f64(max(top.fluid,1)))
            ns=candidate_best(&alone,proc(data:rawptr) {a:=(^Alone)(data);vof_operate(&a.sweep,0,a.sweep.l.fluid)},candidates,3)
            fmt.printfln("  alone: vof_operate %.1f us a call (the finest level), %.2f ns a cell",ns/1000,ns/f64(max(top.fluid,1)))
            ns=candidate_best(&alone,proc(data:rawptr) {a:=(^Alone)(data);_=vof_residual(a.sweep.l)},candidates,4)
            fmt.printfln("  alone: vof_residual_at %.2f ns a cell (vof_residual over the finest level)",ns/f64(max(top.fluid,1)))
        }
    }}}
}

// The hot loops of bench_shallow's 8 trays (30 cm across, 1.5 cm of water, shaken), on one thread: the share of
// shallow_step, its minmod and its velocity, and a call of each from the substeps and wet cells counted.
@(test)
bench_candidates_shallow :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    source:=#load("fluid_shallow.odin",string)
    candidates:=[]Candidate{
        candidate("shallow_step, all of it","fluid_shallow.odin",source,"shallow_step"),
        candidate("shallow_minmod, inlined","fluid_shallow.odin",source,"shallow_minmod"),
        candidate("shallow_velocity, inlined","fluid_shallow.odin",source,"shallow_velocity"),
    }
    for c in candidates {testing.expectf(t,c.first>0 && c.last>c.first,"%s: lines %d-%d",c.label,c.first,c.last)}
    w:=new(World)
    defer free(w)
    if !testing.expect(t,test_world(w)) {return}
    defer world_destroy(w)
    TRAYS::8
    descs:[TRAYS]Fluid_Desc
    points:[FLUID_PATH_POINTS]Path_Point
    points[0].position,points[1].position={0.15,0,0},{0.15,0.05,0}
    fluids:[TRAYS]Fluid_Handle
    for &f,i in fluids {
        descs[i]={shape=.Vessel,density=1000,viscosity=0.001,volume=PI*0.15*0.15*0.015,motion=.Shallow}
        descs[i].position.z=f32(i)
        f=fluid_create(w,descs[i],points[:2])
    }
    STEPS::2400
    sampling:Candidate_Sampling
    if !testing.expect(t,candidate_start(&sampling)) {return}
    times:[STEPS]f64
    total:=f64(0)
    began:=time.tick_now()
    for step in 0..<STEPS {
        for &f,i in fluids {
            descs[i].position.x=0.02*f32(cmath.sin(f64(step)*0.15+f64(i)))
            fluid_set(w,f,descs[i],points[:2])
        }
        lap:=time.tick_now()
        fluid_sloshes_step(w,1.0/60)
        times[step]=time.duration_microseconds(time.tick_since(lap))
        total+=times[step]
    }
    wall:=time.duration_microseconds(time.tick_since(began))
    hits:=make([]int,len(candidates))
    defer delete(hits)
    _,index:=fluid_read(w,fluids[0])
    sheet:=fluid_sheet(w,index)
    wet:=0
    if sheet!=nil {for c in sheet.wet {if c!=0 {wet+=1}}}
    substeps:=f64(w.stats.shallow_substeps)
    slice.sort(times[:])
    fmt.printfln("BENCH candidates shallow, %d trays: the step %.1f us median (%.1f a tray), %.1f substeps a tray a step, %d wet cells a tray",
        TRAYS,times[STEPS/2],times[STEPS/2]/TRAYS,substeps/(TRAYS*STEPS),wet)
    inside:=candidate_stop(&sampling,candidates,hits)
    fmt.printfln("  the steps: %.1f %% of the loop sampled",100*total/wall)
    // A wet cell takes 6 minmods (3 quantities by 2 axes) and 8 velocities (2 at each of 4 sides) a substep.
    calls:=[]f64{TRAYS*STEPS,substeps*f64(wet)*6,substeps*f64(wet)*8}
    for c,i in candidates {
        spent:=f64(hits[i])/f64(max(inside,1))*wall
        fmt.printfln("  %-40s %5.1f %% of the step (%d of %d samples), %.2f ns a call",c.label,100*spent/total,hits[i],inside,1000*spent/calls[i])
    }
}
