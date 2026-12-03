package mirai_physics

import "core:fmt"
import "core:testing"
import "core:time"
import cmath "core:math"

// 200 hulls of 12 sides lying on their side, floating in the sea, against the same hulls lying on a floor
// with no fluid. Nothing sleeps, so both pay for every body in every step.
@(private="file")
bench_fluid_run :: proc(water:bool,pool:^Test_Pool,settle,measure:int) -> (result:Bench_Result,stats:Stats) {
    w:=new(World)
    defer free(w)
    if !test_world_threaded(w,pool,1024,8192,16) {return}
    defer world_destroy(w)
    w.desc.sleep_disabled=true
    if water {
        fluid_create(w,{shape=.Plane,density=1000})
    } else {
        test_static_box(w,{30,1,30},{0,-1.25,0})
    }
    hull,_:=test_prism(w,12,0.4,1)
    lying:=q_axis_angle({0,0,1},0.5*PI)
    for i in 0..<200 {
        desc:=BODY_DESC_DEFAULT
        desc.position,desc.rotation={f32(i%10)*2.4-12,0.2,f32(i/10)*1.0-10},lying
        body:=body_create(w,desc)
        shape:=SHAPE_DESC_DEFAULT
        shape.geometry=hull
        shape.density=400
        shape_create(w,body,shape)
    }
    for _ in 0..<settle {world_step(w,1.0/60)}
    times:=new(Bench_Times)
    defer free(times)
    for _ in 0..<measure {
        lap:=time.tick_now()
        world_step(w,1.0/60)
        bench_record(times,time.duration_milliseconds(time.tick_since(lap)),world_profile(w))
    }
    return bench_result(times),world_stats(w)
}

@(test)
bench_fluids :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    for water in ([2]bool{false,true}) {
        single,stats:=bench_fluid_run(water,nil,300,BENCH_STEPS)
        multi,_:=bench_fluid_run(water,&pool,300,BENCH_STEPS)
        fmt.printfln("BENCH 200 hulls %s: 1 thread median %.3f ms (best %.3f, mean %.3f, solve %.3f), 4 threads median %.3f (best %.3f, mean %.3f, solve %.3f); awake %v contacts %v",
            water?"floating":"on a floor",single.median,single.best,single.mean,single.stages[3],multi.median,multi.best,multi.mean,multi.stages[3],stats.awake_bodies,stats.active_contacts)
    }
}

// 16 boxes bobbing in a sea of the waves given, on one thread: what a step takes, and what the step of the
// ripples' grid alone takes (fluid_ripples.odin).
@(private="file")
bench_waves_run :: proc(waves:Fluid_Waves,settle,measure:int,pool:^Test_Pool=nil) -> (step,ripples:Bench_Result) {
    w:=new(World)
    defer free(w)
    if !test_world_threaded(w,pool,1024,8192,16) {return}
    defer world_destroy(w)
    w.desc.sleep_disabled=true
    fluid_create(w,{shape=.Plane,density=1000,waves=waves})
    for i in 0..<16 {
        desc:=BODY_DESC_DEFAULT
        desc.position={f32(i%4)*3-4.5,0.8+0.1*f32(i%3),f32(i/4)*3-4.5}
        body:=body_create(w,desc)
        shape:=SHAPE_DESC_DEFAULT
        shape.geometry=Box{{0.4,0.4,0.4}}
        shape.density=500
        shape_create(w,body,shape)
    }
    for _ in 0..<settle {world_step(w,1.0/60)}
    times,alone:=new(Bench_Times),new(Bench_Times)
    defer free(times)
    defer free(alone)
    for _ in 0..<measure {
        lap:=time.tick_now()
        world_step(w,1.0/60)
        bench_record(times,time.duration_milliseconds(time.tick_since(lap)),world_profile(w))
        // The grid's step once more, alone (it changes the state; the measure only needs its time).
        lap=time.tick_now()
        fluid_ripples_step(w,1.0/60)
        bench_record(alone,time.duration_milliseconds(time.tick_since(lap)),{})
    }
    return bench_result(times),bench_result(alone)
}

// Every surface the bodies can float on (still, Gerstner, Fourier of each spectrum, with a distant sea) by
// every way of ripples (none, Exact, Appendix of 0.5 m cells): the step of 16 boxes bobbing.
@(test)
bench_waves :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    Surface :: struct {name:string,waves:Fluid_Waves}
    surfaces:[8]Surface
    surfaces[0]={"still",{}}
    gerstner:Fluid_Waves
    gerstner.model,gerstner.count,gerstner.steepness=.Gerstner,FLUID_WAVES,0.6
    for i in 0..<FLUID_WAVES {
        angle:=0.4*f32(i)-1.4
        length:=60/(1+0.6*f32(i))
        gerstner.waves[i]={direction={cmath.cos(angle),cmath.sin(angle)},length=length,amplitude=0.012*length,
            speed=cmath.sqrt(SPECTRUM_GRAVITY*length/(2*PI)),phase=f32(i)}
    }
    surfaces[1]={"Gerstner 8",gerstner}
    sea :: proc(kind:Wave_Spectrum,spreading:Wave_Spreading) -> (w:Fluid_Waves) {
        w.model=.Fourier
        w.spectrum={kind=kind,wind={12,0},amplitude=kind==.Phillips?3.3e-8:1,align=2,cutoff=0.02,repeat=200,choppiness=0.8,seed=7,
            fetch=1e5,peak_enhancement=3.3,spreading=spreading,depth=kind==.TMA || kind==.TMA_1987?20:0}
        return
    }
    surfaces[2]={"Fourier Phillips",sea(.Phillips,.Cos2)}
    surfaces[3]={"Fourier JONSWAP",sea(.JONSWAP,.Hasselmann)}
    surfaces[4]={"Fourier TMA 20 m",sea(.TMA,.Donelan_Banner)}
    surfaces[5]={"Fourier TMA_1987 20 m",sea(.TMA_1987,.Donelan_Banner)}
    surfaces[6]={"Fourier Pierson-Moskowitz",sea(.Pierson_Moskowitz,.Mitsuyasu)}
    two:=sea(.JONSWAP,.Hasselmann)
    two.spectrum.distant={wind={0,10},fetch=1e6,share=0.25,swell=1}
    surfaces[7]={"Fourier JONSWAP + distant sea",two}
    // Each by what runs its transforms (Fluid_Waves.simd): Scalar keeps the lines of the runs before it.
    for surface in surfaces do for kind in Wave_Simd {
        for operator in 0..=len(Ripple_Operator) {
            // without ripples and without a Fourier sea nothing is transformed
            if kind!=.Scalar && operator==len(Ripple_Operator) && surface.waves.model!=.Fourier {continue}
            waves:=surface.waves
            waves.simd=kind
            name:="none"
            if operator<len(Ripple_Operator) {
                waves.ripple_cell,waves.ripple_damping,waves.ripple_operator=0.5,0.3,Ripple_Operator(operator)
                name=fmt.tprint(Ripple_Operator(operator))
            }
            step,alone:=bench_waves_run(waves,120,BENCH_STEPS)
            if kind==.Scalar {
                fmt.printfln("BENCH waves | %s | ripples %s | step median %.3f ms | best %.3f | grid alone %.3f ms",surface.name,name,step.median,step.best,alone.median)
            } else {
                fmt.printfln("BENCH waves | %s | ripples %s | simd %v | step median %.3f ms | best %.3f | grid alone %.3f ms",surface.name,name,kind,step.median,step.best,alone.median)
            }
        }
    }
    // On 4 threads: the cascades of a Fourier sea take their fields in parallel.
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    for surface in surfaces do for kind in Wave_Simd {
        if kind!=.Scalar && surface.waves.model!=.Fourier {continue}
        waves:=surface.waves
        waves.simd=kind
        step,_:=bench_waves_run(waves,120,BENCH_STEPS,&pool)
        if kind==.Scalar {
            fmt.printfln("BENCH waves 4 threads | %s | step median %.3f ms | best %.3f",surface.name,step.median,step.best)
        } else {
            fmt.printfln("BENCH waves 4 threads | %s | simd %v | step median %.3f ms | best %.3f",surface.name,kind,step.median,step.best)
        }
    }
}

// The modes of the CPU grid (SPECTRUM_CASCADES x SPECTRUM_CPU^2) of every spectrum by every spreading, swell
// and blend: what a change of the sea costs the physics. And what measuring the modes of the GPU (fluid_put)
// takes, with the significant height 4 sigma it gives.
@(test)
bench_spectra :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    g:Spectrum_Grid
    if !spectrum_grid_make(&g,context.allocator) {return}
    defer spectrum_grid_free(&g,context.allocator)
    for kind in Wave_Spectrum do for spreading in Wave_Spreading do for swell in ([?]f32{0,0.5}) do for blend in ([?]f32{0,0.4}) {
        if kind==.Phillips && (spreading!=.Cos2 || swell>0 || blend>0) {continue}
        s:=Fluid_Spectrum{kind=kind,wind={12,0},amplitude=kind==.Phillips?3.3e-8:1,align=2,cutoff=0.02,repeat=200,seed=7,fetch=1e5,
            peak_enhancement=3.3,spreading=spreading,swell=swell,spread_blend=blend,depth=kind==.TMA || kind==.TMA_1987?20:0}
        modes:=max(f64)
        for _ in 0..<3 {
            lap:=time.tick_now()
            spectrum_grid_modes(&g,&s)
            modes=min(modes,time.duration_milliseconds(time.tick_since(lap)))
        }
        lap:=time.tick_now()
        sigma:=spectrum_measure(&s)
        measure:=time.duration_milliseconds(time.tick_since(lap))
        fmt.printfln("BENCH spectrum | %v | %v | swell %.1f | blend %.1f | CPU modes %.2f ms | measure %.1f ms | Hs %.2f m",
            kind,kind==.Phillips?"(|k.w|^2)":fmt.tprint(spreading),swell,blend,modes,measure,4*sigma)
    }
    s:=Fluid_Spectrum{kind=.JONSWAP,wind={12,0},amplitude=1,align=2,cutoff=0.02,repeat=200,seed=7,fetch=1e5,peak_enhancement=3.3}
    spectrum_grid_modes(&g,&s)
    best:f64
    for kind in Wave_Simd {
        g.kind=kind
        best=max(f64)
        for i in 0..<20 {
            lap:=time.tick_now()
            spectrum_grid_evaluate(&g,&s,f64(i)*0.1)
            best=min(best,time.duration_milliseconds(time.tick_since(lap)))
        }
        if kind==.Scalar {fmt.printfln("BENCH spectrum fields of a time on the CPU (any spectrum): %.3f ms",best)}
        else {fmt.printfln("BENCH spectrum fields of a time on the CPU (any spectrum) | simd %v: %.3f ms",kind,best)}
    }
    g.kind=.Scalar
    // The exact sum of the modes the physics keeps at a place, as the water's lens asks it under the surface.
    kept:[dynamic]Spectrum_Mode
    defer delete(kept)
    s.choppiness=1.2
    s.sigma=spectrum_measure(&s)
    if !spectrum_modes_kept(&s,&kept) {return}
    now:=make([]Spectrum_Now,len(kept))
    defer delete(now)
    best=max(f64)
    for i in 0..<20 {
        lap:=time.tick_now()
        _,_=spectrum_surface_at(kept[:],now,&s,f64(i)*0.1,f64(i)*3.1+1200,-f64(i)*2.3-800)
        best=min(best,time.duration_milliseconds(time.tick_since(lap)))
    }
    fmt.printfln("BENCH spectrum exact surface of %v modes at a place: %.3f ms",len(kept),best)
}
