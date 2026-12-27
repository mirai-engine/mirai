package mirai_physics

import "core:fmt"
import "core:testing"
import "core:time"
import cmath "core:math"
import "mirai:std/base"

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

// Every surface the bodies can float on (still, Gerstner, Fourier, in a depth, with a distant sea) by
// without ripples and with those of 0.5 m cells: the step of 16 boxes bobbing.
@(test)
bench_waves :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    Surface :: struct {name:string,waves:Fluid_Waves}
    surfaces:[5]Surface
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
    sea :: proc(depth:f32=0) -> (w:Fluid_Waves) {
        w.model=.Fourier
        w.spectrum={wind={12,0},amplitude=1,cutoff=0.02,repeat=200,choppiness=0.8,seed=7,fetch=1e5,peak_enhancement=3.3,depth=depth}
        return
    }
    surfaces[2]={"Fourier",sea()}
    surfaces[3]={"Fourier 20 m deep",sea(20)}
    two:=sea()
    two.spectrum.distant={wind={0,10},fetch=1e6,share=0.25,swell=1}
    surfaces[4]={"Fourier + distant sea",two}
    for surface in surfaces {
        for cell in ([?]f32{0,0.5}) {
            waves:=surface.waves
            waves.ripple_cell,waves.ripple_damping=cell,0.3
            step,alone:=bench_waves_run(waves,120,BENCH_STEPS)
            fmt.printfln("BENCH waves | %s | ripples of %.1f m | step median %.3f ms | best %.3f | grid alone %.3f ms",surface.name,cell,step.median,step.best,alone.median)
        }
    }
    // On 4 threads: the cascades of a Fourier sea take their fields in parallel.
    pool:Test_Pool
    test_pool_init(&pool,4)
    defer test_pool_destroy(&pool)
    for surface in surfaces {
        step,_:=bench_waves_run(surface.waves,120,BENCH_STEPS,&pool)
        fmt.printfln("BENCH waves 4 threads | %s | step median %.3f ms | best %.3f",surface.name,step.median,step.best)
    }
}

// The modes of the CPU grid (SPECTRUM_CASCADES x SPECTRUM_CPU^2), in deep and shallow water, with and without a
// swell: what a change of the sea costs the physics. And what measuring the modes of the GPU (fluid_put)
// takes, with the significant height 4 sigma it gives.
@(test)
bench_spectra :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    g:Spectrum_Grid
    if !spectrum_grid_make(&g,context.allocator) {return}
    defer spectrum_grid_free(&g,context.allocator)
    sea:=Fluid_Spectrum{wind={12,0},amplitude=1,cutoff=0.02,repeat=200,seed=7,fetch=1e5,peak_enhancement=3.3}
    for depth in ([?]f32{0,20}) do for swell in ([?]f32{0,0.5}) {
        s:=sea
        s.depth,s.swell=depth,swell
        modes:=max(f64)
        for _ in 0..<3 {
            lap:=time.tick_now()
            spectrum_grid_modes(&g,&s)
            modes=min(modes,time.duration_milliseconds(time.tick_since(lap)))
        }
        lap:=time.tick_now()
        sigma:=spectrum_measure(&s)
        measure:=time.duration_milliseconds(time.tick_since(lap))
        fmt.printfln("BENCH spectrum | depth %.0f m | swell %.1f | CPU modes %.2f ms | measure %.1f ms | Hs %.2f m",depth,swell,modes,measure,4*sigma)
    }
    s:=sea
    spectrum_grid_modes(&g,&s)
    best:=max(f64)
    for i in 0..<20 {
        lap:=time.tick_now()
        spectrum_grid_evaluate(&g,&s,37.3+f64(i)*0.1) // at 0 every phase is 0, and a sine of 0 is free
        best=min(best,time.duration_milliseconds(time.tick_since(lap)))
    }
    fmt.printfln("BENCH spectrum fields of a time on the CPU (any spectrum): %.3f ms",best)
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
        _,_=spectrum_surface_at(kept[:],now,&s,37.3+f64(i)*0.1,f64(i)*3.1+1200,-f64(i)*2.3-800)
        best=min(best,time.duration_milliseconds(time.tick_since(lap)))
    }
    fmt.printfln("BENCH spectrum exact surface of %v modes at a place: %.3f ms",len(kept),best)
}

// A sea of 8 waves of Gerstner with `volumes` pools in it and as many dry rooms, 12 m apart, 256 boxes that
// float among them and 4096 places asked: what the places take, what finding the waters of the bodies takes and
// what a step takes, on one thread. The hashes are of every answer and of the state after the last step: a
// change of how the fluids are found keeps both.
@(test)
bench_fluid_volumes :: proc(t:^testing.T) {
    if !PHYSICS_BENCH {return}
    PROBES :: 4096
    for volumes in ([3]int{1,64,512}) {
        w:=new(World)
        defer free(w)
        world:=world_desc_default()
        world.body_capacity,world.shape_capacity,world.contact_capacity,world.joint_capacity=512,512,2048,16
        world.fluid_capacity,world.sleep_disabled=1+2*volumes,true
        if !testing.expect(t,world_init(w,world)) {return}
        defer world_destroy(w)
        waves:Fluid_Waves
        waves.count,waves.steepness=FLUID_WAVES,0.6
        for i in 0..<FLUID_WAVES {
            angle,length:=0.4*f32(i)-1.4,60/(1+0.6*f32(i))
            waves.waves[i]={direction={cmath.cos(angle),cmath.sin(angle)},length=length,amplitude=0.012*length,
                speed=cmath.sqrt(SPECTRUM_GRAVITY*length/(2*PI)),phase=f32(i)}
        }
        testing.expect(t,fluid_create(w,{shape=.Plane,density=1025,waves=waves})!={})
        side:=int(cmath.ceil(cmath.sqrt(f32(2*volumes))))
        span:=12*f32(side)
        for i in 0..<2*volumes {
            center:=Vec3{12*f32(i%side)+6-0.5*span,0,12*f32(i/side)+6-0.5*span}
            dry:=i&1==1
            testing.expect(t,box_prism(w,center,{3,3,3},dry?0:1000,0.1*f32(i%7),dry?2:1)!={})
        }
        span=max(span,120)
        place :: proc(i,count:int,span:f32) -> [2]f32 {
            // The additive sequence of the plastic number: even over the square, the same everywhere.
            x,z:=f64(i)*0.7548776662466927,f64(i)*0.5698402909980532
            return {f32(x-cmath.floor(x)-0.5)*span,f32(z-cmath.floor(z)-0.5)*span}
        }
        for i in 0..<256 {
            at:=place(i,256,span)
            solid(w,Box{{0.4,0.3,0.5}},{at.x,0.1,at.y},500)
        }
        for _ in 0..<60 {world_step(w,1.0/60)}
        times:[3]^Bench_Times
        for &kind in times {kind=new(Bench_Times)}
        defer for kind in times {free(kind)}
        answers:u64
        for _ in 0..<BENCH_STEPS {
            lap:=time.tick_now()
            world_step(w,1.0/60)
            bench_record(times[2],time.duration_milliseconds(time.tick_since(lap)),{})
            lap=time.tick_now()
            fluids_prepare(w)
            bench_record(times[1],time.duration_milliseconds(time.tick_since(lap)),{})
        }
        samples:=make([]Fluid_Sample,PROBES)
        defer delete(samples)
        for _ in 0..<32 {
            lap:=time.tick_now()
            memo:Wave_Memo
            for i in 0..<PROBES {
                at:=place(i,PROBES,span)
                samples[i],_=fluid_sample(w,{at.x,f32(i%5)-2,at.y},&memo)
            }
            bench_record(times[0],time.duration_milliseconds(time.tick_since(lap)),{})
        }
        for s in samples {
            words:=[9]u32{transmute(u32)s.height,transmute(u32)s.normal.x,transmute(u32)s.normal.y,transmute(u32)s.normal.z,
                transmute(u32)s.current.x,transmute(u32)s.current.y,transmute(u32)s.current.z,transmute(u32)s.density,u32(base.handle_index(base.Handle(s.fluid)))}
            for word in words {answers=base.hash_u64(answers~u64(word))}
        }
        probes,prepare,step:=bench_result(times[0]),bench_result(times[1]),bench_result(times[2])
        fmt.printfln("BENCH fluid volumes | %d wet + %d dry | %d places median %.3f ms (best %.3f) | waters of 256 bodies %.3f ms (best %.3f) | step %.3f ms (best %.3f) | answers %16x state %16x",
            volumes,volumes,PROBES,probes.median,probes.best,prepare.median,prepare.best,step.median,step.best,answers,world_hash(w))
    }
}
